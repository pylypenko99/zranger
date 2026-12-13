//! Directory model: listing snapshots produced by worker threads, sorting,
//! filtering (hidden filter, filter stack, narrow, inode type), cursor and
//! marks. Only the UI thread touches `Directory`; workers produce `Listing`s.
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");
const unicode = @import("unicode.zig");
const mime = @import("mime.zig");
const regex = @import("regex.zig");
const config = @import("config.zig");

/// ranger's linemodes (core/linemode.py).
pub const Linemode = enum { filename, fileinfo, mtime, sizemtime, humanreadablemtime, sizehumanreadablemtime, permissions, metatitle };

pub const COUNT_UNKNOWN: i32 = -1;
pub const COUNT_ERROR: i32 = -2;

pub const Entry = struct {
    /// Path relative to the directory (just the basename unless in flat mode).
    name: []const u8,
    /// Lower-cased `name` (same slice when already lower case).
    lname: []const u8,
    /// stat() of the target for links whose target exists, lstat() otherwise.
    st: sys.Stat,
    /// Number of entries for directories (ranger's directory "size").
    count: i32 = COUNT_UNKNOWN,
    mime: mime.Flags = .{},
    is_link: bool = false,
    is_dir: bool = false,
    /// Stat (following links) succeeded.
    exists: bool = true,
    /// lstat() succeeded at all.
    stat_ok: bool = true,
    marked: bool = false,

    pub fn basename(e: *const Entry) []const u8 {
        return util.basename(e.name);
    }

    pub fn isFile(e: *const Entry) bool {
        return !e.is_dir;
    }

    pub fn isExecutable(e: *const Entry) bool {
        return e.stat_ok and (e.st.mode & 0o100) != 0;
    }

    pub fn isDevice(e: *const Entry) bool {
        return e.stat_ok and e.st.isDevice();
    }

    /// ranger's "size": file size for files, entry count for directories.
    pub fn size(e: *const Entry) u64 {
        if (e.is_dir) return if (e.count > 0) @intCast(e.count) else 0;
        return e.st.size;
    }
};

pub const SortSpec = struct {
    key: config.SortKey = .natural,
    reverse: bool = false,
    dirs_first: bool = true,
    icase: bool = true,
    seed: u64 = 0,

    pub fn fromSettings(s: *const config.Settings) SortSpec {
        return .{ .key = s.sort, .reverse = s.sort_reverse, .dirs_first = s.sort_directories_first, .icase = s.sort_case_insensitive };
    }

    pub fn eql(a: SortSpec, b: SortSpec) bool {
        return a.key == b.key and a.reverse == b.reverse and a.dirs_first == b.dirs_first and a.icase == b.icase;
    }
};

/// A snapshot of a directory's contents, built off the UI thread.
pub const Listing = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry = &.{},
    /// Directory mtime stamp at load time (max over levels in flat mode).
    mtime: i64 = 0,
    err: ?sys.Error = null,
    /// Entries whose subdirectory count is still to be computed (indices).
    pending_counts: []u32 = &.{},
    disk_usage: u64 = 0,

    pub fn destroy(self: *Listing) void {
        var a = self.arena;
        a.deinit();
    }
};

pub const LoadOptions = struct {
    flat: i32 = 0,
    count_files: bool = true,
    /// Stop counting subdirectory entries after this many ns (rest is pending).
    count_budget_ns: i64 = 25 * std.time.ns_per_ms,
    cancel: ?*const std.atomic.Value(bool) = null,
};

fn cancelled(o: *const LoadOptions) bool {
    if (o.cancel) |c| return c.load(.monotonic);
    return false;
}

/// Reads a directory (in a worker thread). Never fails: errors are recorded in
/// `Listing.err`.
pub fn loadListing(gpa: std.mem.Allocator, path: []const u8, opts: LoadOptions) !*Listing {
    // The Listing lives inside its own arena.
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const l = try a.create(Listing);
    l.* = .{ .arena = undefined };

    var list: std.ArrayList(Entry) = .empty;
    const fd = sys.openDir(path) catch |e| {
        l.err = e;
        l.arena = arena;
        return l;
    };
    defer sys.close(fd);
    if (sys.fstat(fd)) |st| l.mtime = st.mtimeStamp() else |_| {}

    if (opts.flat == 0) {
        try readLevel(a, &list, fd, "", &l.disk_usage);
    } else {
        try walkFlat(a, &list, fd, "", 0, opts.flat, &l.mtime, &l.disk_usage, &opts);
    }
    l.entries = list.items;

    // Count entries of subdirectories (ranger's lazy `size` of Directory).
    if (opts.count_files) {
        const start = sys.monoNs();
        var pending: std.ArrayList(u32) = .empty;
        for (l.entries, 0..) |*e, i| {
            if (!e.is_dir) continue;
            if (sys.monoNs() - start > opts.count_budget_ns or cancelled(&opts)) {
                try pending.append(a, @intCast(i));
                continue;
            }
            e.count = countAt(fd, e.name);
        }
        l.pending_counts = pending.items;
    }
    l.arena = arena;
    return l;
}

/// Counts the entries of `dirfd/name` (including hidden ones, like os.listdir).
pub fn countAt(dirfd: sys.fd_t, name: []const u8) i32 {
    const sub = sys.openDirAt(dirfd, name) catch return COUNT_ERROR;
    defer sys.close(sub);
    var it = sys.DirIter.init(sub);
    var n: i32 = 0;
    while (it.next() catch return COUNT_ERROR) |_| n += 1;
    return n;
}

fn makeEntry(a: std.mem.Allocator, dirfd: sys.fd_t, rel: []const u8, base: []const u8, dtype: u8) !Entry {
    const name = try a.dupe(u8, rel);
    const lname = if (unicode.hasUpper(name)) try unicode.lowerDup(a, name) else name;
    var e: Entry = .{ .name = name, .lname = lname, .st = .{} };
    _ = dtype;
    if (sys.statAt(dirfd, base, false)) |lst| {
        e.st = lst;
        if (lst.isLink()) {
            e.is_link = true;
            if (sys.statAt(dirfd, base, true)) |tst| {
                e.st = tst;
            } else |_| {
                e.exists = false;
            }
        }
    } else |_| {
        e.stat_ok = false;
        e.exists = false;
    }
    e.is_dir = e.exists and e.st.isDir();
    if (!e.is_dir) e.mime = mime.classify(util.basename(name));
    return e;
}

fn readLevel(a: std.mem.Allocator, list: *std.ArrayList(Entry), fd: sys.fd_t, prefix: []const u8, disk: *u64) !void {
    var it = sys.DirIter.init(fd);
    var nb: [sys.PATH_MAX]u8 = undefined;
    while (true) {
        const de = (it.next() catch break) orelse break;
        const rel = if (prefix.len == 0) de.name else std.fmt.bufPrint(&nb, "{s}/{s}", .{ prefix, de.name }) catch continue;
        const e = try makeEntry(a, fd, rel, de.name, de.dtype);
        if (!e.is_dir) disk.* += e.st.size;
        try list.append(a, e);
    }
}

fn walkFlat(a: std.mem.Allocator, list: *std.ArrayList(Entry), fd: sys.fd_t, prefix: []const u8, depth: i32, level: i32, mtime: *i64, disk: *u64, opts: *const LoadOptions) !void {
    if (cancelled(opts)) return;
    const first = list.items.len;
    try readLevel(a, list, fd, prefix, disk);
    // ranger's walklevel: descend while depth < level (or forever with -1);
    // symlinked directories are followed only for positive levels.
    if (level != -1 and depth >= level) return;
    const last = list.items.len;
    var i = first;
    while (i < last) : (i += 1) {
        const e = list.items[i];
        if (!e.is_dir) continue;
        if (e.is_link and level <= 0) continue;
        const sub = sys.openDirAt(fd, util.basename(e.name)) catch continue;
        defer sys.close(sub);
        if (sys.fstat(sub)) |st| mtime.* = @max(mtime.*, st.mtimeStamp()) else |_| {}
        try walkFlat(a, list, sub, e.name, depth + 1, level, mtime, disk, opts);
    }
}

// ---------------------------------------------------------------------------
// Filters (ranger's filter stack)

pub const FilterKind = enum { name, mime, hash, duplicate, unique, type, @"or", @"and", not };

pub const Filter = struct {
    kind: FilterKind,
    re: ?regex.Regex = null,
    text: []u8 = &.{},
    /// type filter character, or digest for hash filter
    ftype: u8 = 0,
    digest: u64 = 0,
    fsize: u64 = 0,
    /// names (for duplicate/unique)
    set: std.StringHashMapUnmanaged(void) = .empty,
    subs: [2]?*Filter = .{ null, null },

    pub fn destroy(f: *Filter, gpa: std.mem.Allocator) void {
        if (f.re) |*r| r.deinit();
        gpa.free(f.text);
        var it = f.set.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        f.set.deinit(gpa);
        for (f.subs) |s| if (s) |p| p.destroy(gpa);
        gpa.destroy(f);
    }

    pub fn describe(f: *const Filter, w: *std.Io.Writer) void {
        switch (f.kind) {
            .name => w.print("<Filter: name =~ /{s}/>", .{f.text}) catch {},
            .mime => w.print("<Filter: mimetype =~ /{s}/>", .{f.text}) catch {},
            .hash => w.print("<Filter: hash {s}>", .{f.text}) catch {},
            .duplicate => w.writeAll("<Filter: duplicate>") catch {},
            .unique => w.writeAll("<Filter: unique>") catch {},
            .type => w.print("<Filter: type == '{c}'>", .{f.ftype}) catch {},
            .@"or", .@"and" => {
                w.writeAll("<Filter: ") catch {};
                f.subs[0].?.describe(w);
                w.writeAll(if (f.kind == .@"or") " or " else " and ") catch {};
                f.subs[1].?.describe(w);
                w.writeAll(">") catch {};
            },
            .not => {
                w.writeAll("<Filter: not ") catch {};
                f.subs[0].?.describe(w);
                w.writeAll(">") catch {};
            },
        }
    }
};

/// Content hash used by hash/duplicate/unique filters.
pub fn hashFile(path: []const u8) ?struct { digest: u64, size: u64 } {
    const fd = sys.openRead(path) catch return null;
    defer sys.close(fd);
    var h = std.hash.XxHash64.init(0);
    var buf: [65536]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = sys.read(fd, &buf) catch return null;
        if (n == 0) break;
        h.update(buf[0..n]);
        total += n;
    }
    return .{ .digest = h.final(), .size = total };
}

// ---------------------------------------------------------------------------

pub const Directory = struct {
    gpa: std.mem.Allocator,
    path: []u8,
    listing: ?*Listing = null,
    /// Sorted indices into listing.entries (ranger's files_all order).
    order: std.ArrayList(u32) = .empty,
    /// Visible (filtered) indices (ranger's `files`).
    files: std.ArrayList(u32) = .empty,
    pointer: usize = 0,
    /// Name of the pointed entry, to keep the cursor across reloads/resorts.
    pointed: std.ArrayList(u8) = .empty,
    has_pointed: bool = false,
    scroll_begin: usize = 0,

    content_loaded: bool = false,
    loading: bool = false,
    load_requested_at: i64 = 0,
    load_gen: u32 = 0,
    /// Stamp of the directory mtime when loaded.
    load_mtime: i64 = 0,
    content_outdated: bool = false,
    accessible: bool = true,
    err: ?sys.Error = null,
    last_used_ms: i64 = 0,
    last_update_ms: i64 = 0,

    sorted_with: ?SortSpec = null,
    sort_dirty: bool = true,
    filter_dirty: bool = true,

    // filters
    temp_filter: ?regex.Regex = null,
    filter_stack: std.ArrayList(*Filter) = .empty,
    narrow: ?std.StringHashMapUnmanaged(void) = null,
    inode_filter: [3]u8 = .{ 0, 0, 0 },
    flat: i32 = 0,
    /// Set by `:linemode`; null = decided per entry by `default_linemode` rules.
    linemode: ?Linemode = null,

    marked_count: usize = 0,
    cycle_list: std.ArrayList(u32) = .empty,
    cycle_pos: usize = 0,
    cumulative_size: ?u64 = null,
    disk_usage: u64 = 0,
    /// Entries whose counts are still being computed.
    counts_pending: bool = false,

    pub fn create(gpa: std.mem.Allocator, path: []const u8) !*Directory {
        const d = try gpa.create(Directory);
        d.* = .{ .gpa = gpa, .path = try gpa.dupe(u8, path) };
        return d;
    }

    pub fn destroy(d: *Directory) void {
        const gpa = d.gpa;
        if (d.listing) |l| l.destroy();
        d.order.deinit(gpa);
        d.files.deinit(gpa);
        d.pointed.deinit(gpa);
        if (d.temp_filter) |*r| r.deinit();
        for (d.filter_stack.items) |f| f.destroy(gpa);
        d.filter_stack.deinit(gpa);
        d.clearNarrow();
        d.cycle_list.deinit(gpa);
        gpa.free(d.path);
        gpa.destroy(d);
    }

    pub fn entries(d: *const Directory) []Entry {
        if (d.listing) |l| return l.entries;
        return &.{};
    }

    pub fn len(d: *const Directory) usize {
        return d.files.items.len;
    }

    pub fn empty(d: *const Directory) bool {
        return d.files.items.len == 0;
    }

    /// The entry at visible position `i`.
    pub fn at(d: *const Directory, i: usize) *Entry {
        return &d.listing.?.entries[d.files.items[i]];
    }

    pub fn current(d: *const Directory) ?*Entry {
        if (d.files.items.len == 0) return null;
        return d.at(@min(d.pointer, d.files.items.len - 1));
    }

    pub fn entryPath(d: *const Directory, e: *const Entry, buf: []u8) []const u8 {
        return util.joinBuf(buf, d.path, e.name) catch e.name;
    }

    pub fn findByName(d: *const Directory, name: []const u8) ?usize {
        for (d.files.items, 0..) |idx, i| {
            if (std.mem.eql(u8, d.listing.?.entries[idx].name, name)) return i;
        }
        return null;
    }

    fn rememberPointed(d: *Directory) void {
        if (d.current()) |e| {
            d.pointed.clearRetainingCapacity();
            d.pointed.appendSlice(d.gpa, e.name) catch return;
            d.has_pointed = true;
        }
    }

    /// Moves the cursor to visible index `i` (clamped) and remembers the name.
    pub fn setPointer(d: *Directory, i: usize) void {
        if (d.files.items.len == 0) {
            d.pointer = 0;
            return;
        }
        d.pointer = @min(i, d.files.items.len - 1);
        d.rememberPointed();
    }

    /// Moves the cursor to the entry named `name`; true if found.
    pub fn pointTo(d: *Directory, name: []const u8) bool {
        if (d.findByName(name)) |i| {
            d.setPointer(i);
            return true;
        }
        // remember the wish for when the listing arrives
        if (!d.content_loaded) {
            d.pointed.clearRetainingCapacity();
            d.pointed.appendSlice(d.gpa, name) catch {};
            d.has_pointed = true;
        }
        return false;
    }

    /// Points at `name` now if it is listed, else once it appears (after
    /// the next load; ranger sets pointed_obj to a new File).
    pub fn pointToLater(d: *Directory, name: []const u8) void {
        if (d.content_loaded) {
            if (d.findByName(name)) |i| d.pointer = i;
        }
        d.pointed.clearRetainingCapacity();
        d.pointed.appendSlice(d.gpa, name) catch return;
        d.has_pointed = true;
    }

    /// Re-finds the pointed entry by name after the list changed.
    pub fn syncPointer(d: *Directory) void {
        if (d.files.items.len == 0) {
            d.pointer = 0;
            return;
        }
        if (d.has_pointed) {
            if (d.findByName(d.pointed.items)) |i| {
                d.pointer = i;
                return;
            }
        }
        d.pointer = @min(d.pointer, d.files.items.len - 1);
        d.rememberPointed();
    }

    /// Adopts a new listing (from the loader), keeping marks and cursor.
    pub fn adopt(d: *Directory, l: *Listing, spec: SortSpec, s: *const config.Settings, hidden_re: ?*const regex.Regex) void {
        const gpa = d.gpa;
        var marked: std.StringHashMapUnmanaged(void) = .empty;
        defer marked.deinit(gpa);
        if (d.listing) |old| {
            for (old.entries) |*e| {
                if (e.marked) marked.put(gpa, e.name, {}) catch {};
            }
        }
        d.marked_count = 0;
        if (marked.count() > 0) {
            for (l.entries) |*e| {
                if (marked.contains(e.name)) {
                    e.marked = true;
                    d.marked_count += 1;
                }
            }
        }
        if (d.listing) |old| old.destroy();
        d.listing = l;
        d.err = l.err;
        d.accessible = l.err == null;
        d.load_mtime = l.mtime;
        d.disk_usage = l.disk_usage;
        d.content_loaded = true;
        d.loading = false;
        d.content_outdated = false;
        d.counts_pending = l.pending_counts.len > 0;
        d.cycle_list.clearRetainingCapacity();
        d.order.clearRetainingCapacity();
        d.order.ensureTotalCapacity(gpa, l.entries.len) catch {};
        for (0..l.entries.len) |i| d.order.append(gpa, @intCast(i)) catch {};
        d.sortWith(spec);
        d.refilter(s, hidden_re);
    }

    /// Sorts like ranger: stable sort by key, reverse, then stable directories-first.
    pub fn sortWith(d: *Directory, spec: SortSpec) void {
        const l = d.listing orelse return;
        const ents = l.entries;
        const order = d.order.items;
        const Ctx = struct {
            e: []Entry,
            spec: SortSpec,
            fn natural(c: @This(), a: u32, b: u32) bool {
                const ea = &c.e[a];
                const eb = &c.e[b];
                const na = if (c.spec.icase) ea.lname else ea.name;
                const nb = if (c.spec.icase) eb.lname else eb.name;
                return util.naturalOrder(na, nb) == .lt;
            }
            fn basename(c: @This(), a: u32, b: u32) bool {
                const ea = &c.e[a];
                const eb = &c.e[b];
                const na = if (c.spec.icase) ea.lname else ea.name;
                const nb = if (c.spec.icase) eb.lname else eb.name;
                return std.mem.order(u8, na, nb) == .lt;
            }
            fn sizeKey(e: *const Entry) u64 {
                const s = e.size();
                return if (s == 0) 1 else s;
            }
            fn bySize(c: @This(), a: u32, b: u32) bool {
                return sizeKey(&c.e[a]) > sizeKey(&c.e[b]);
            }
            fn timeKey(t: i64) i64 {
                return if (t == 0) 1 else t;
            }
            fn byMtime(c: @This(), a: u32, b: u32) bool {
                return timeKey(c.e[a].st.mtime) > timeKey(c.e[b].st.mtime);
            }
            fn byCtime(c: @This(), a: u32, b: u32) bool {
                return timeKey(c.e[a].st.ctime) > timeKey(c.e[b].st.ctime);
            }
            fn byAtime(c: @This(), a: u32, b: u32) bool {
                return timeKey(c.e[a].st.atime) > timeKey(c.e[b].st.atime);
            }
            fn mimeOf(e: *const Entry) []const u8 {
                return mime.guessFromName(e.name) orelse "";
            }
            fn byType(c: @This(), a: u32, b: u32) bool {
                return std.mem.order(u8, mimeOf(&c.e[a]), mimeOf(&c.e[b])) == .lt;
            }
            fn extOf(e: *const Entry) []const u8 {
                // ranger: everything after the last dot, lower-cased (".bashrc" -> "bashrc")
                const b = util.basename(e.lname);
                const dot = std.mem.findScalarLast(u8, b, '.') orelse return "";
                return b[dot + 1 ..];
            }
            fn byExt(c: @This(), a: u32, b: u32) bool {
                return std.mem.order(u8, extOf(&c.e[a]), extOf(&c.e[b])) == .lt;
            }
            fn dirsFirst(c: @This(), a: u32, b: u32) bool {
                return c.e[a].is_dir and !c.e[b].is_dir;
            }
        };
        const c: Ctx = .{ .e = ents, .spec = spec };
        switch (spec.key) {
            .natural => std.mem.sort(u32, order, c, Ctx.natural),
            .basename => std.mem.sort(u32, order, c, Ctx.basename),
            .size => std.mem.sort(u32, order, c, Ctx.bySize),
            .mtime => std.mem.sort(u32, order, c, Ctx.byMtime),
            .ctime => std.mem.sort(u32, order, c, Ctx.byCtime),
            .atime => std.mem.sort(u32, order, c, Ctx.byAtime),
            .type => std.mem.sort(u32, order, c, Ctx.byType),
            .extension => std.mem.sort(u32, order, c, Ctx.byExt),
            .random => {
                var prng = std.Random.DefaultPrng.init(spec.seed ^ @as(u64, @bitCast(sys.monoNs())));
                prng.random().shuffle(u32, order);
            },
        }
        if (spec.reverse) std.mem.reverse(u32, order);
        if (spec.dirs_first) std.mem.sort(u32, order, c, Ctx.dirsFirst);
        d.sorted_with = spec;
        d.sort_dirty = false;
        d.filter_dirty = true;
    }

    fn hiddenReject(name: []const u8, re: *const regex.Regex) bool {
        var it = std.mem.splitScalar(u8, name, '/');
        while (it.next()) |comp| {
            if (re.isMatch(comp)) return true;
        }
        return false;
    }

    fn acceptInode(e: *const Entry, filter: []const u8) bool {
        if (std.mem.findScalar(u8, filter, 'd') != null and e.is_dir) return true;
        if (std.mem.findScalar(u8, filter, 'f') != null and !e.is_dir and !e.is_link) return true;
        if (std.mem.findScalar(u8, filter, 'l') != null and e.is_link) return true;
        return false;
    }

    pub fn evalFilter(d: *const Directory, f: *const Filter, e: *const Entry) bool {
        return switch (f.kind) {
            .name => f.re.?.isMatch(e.name),
            .mime => if (mime.guessFromName(e.name)) |m| f.re.?.isMatch(m) else false,
            .type => switch (f.ftype) {
                'd' => e.is_dir,
                'f' => !e.is_dir and !e.is_link,
                'l' => e.is_link,
                else => true,
            },
            .hash => blk: {
                if (e.is_dir or e.st.size != f.fsize) break :blk false;
                var pb: [sys.PATH_MAX]u8 = undefined;
                const h = hashFile(d.entryPath(e, &pb)) orelse break :blk false;
                break :blk h.digest == f.digest;
            },
            .duplicate, .unique => f.set.contains(e.name),
            .@"or" => d.evalFilter(f.subs[0].?, e) or d.evalFilter(f.subs[1].?, e),
            .@"and" => d.evalFilter(f.subs[0].?, e) and d.evalFilter(f.subs[1].?, e),
            .not => !d.evalFilter(f.subs[0].?, e),
        };
    }

    pub fn inodeFilter(d: *const Directory) []const u8 {
        return std.mem.sliceTo(&d.inode_filter, 0);
    }

    /// Rebuilds the visible list (ranger's refilter()).
    pub fn refilter(d: *Directory, s: *const config.Settings, hidden_re: ?*const regex.Regex) void {
        const l = d.listing orelse return;
        d.files.clearRetainingCapacity();
        d.files.ensureTotalCapacity(d.gpa, d.order.items.len) catch {};
        const use_hidden = !s.show_hidden and s.hidden_filter.len > 0 and hidden_re != null;
        const inode = if (d.inode_filter[0] != 0) d.inodeFilter() else s.global_inode_type_filter;
        for (d.order.items) |idx| {
            const e = &l.entries[idx];
            if (use_hidden and hiddenReject(e.name, hidden_re.?)) continue;
            if (d.narrow) |n| if (!n.contains(e.name)) continue;
            if (inode.len > 0 and !acceptInode(e, inode)) continue;
            if (d.temp_filter) |*tf| if (!tf.isMatch(e.basename())) continue;
            var ok = true;
            for (d.filter_stack.items) |f| {
                if (!d.evalFilter(f, e)) {
                    ok = false;
                    break;
                }
            }
            if (!ok) continue;
            d.files.append(d.gpa, idx) catch break;
        }
        d.filter_dirty = false;
        d.cycle_list.clearRetainingCapacity();
        d.last_update_ms = sys.monoMs();
        d.syncPointer();
    }

    // ---- marks ----

    pub fn setMark(d: *Directory, e: *Entry, val: bool) void {
        if (e.marked == val) return;
        e.marked = val;
        if (val) d.marked_count += 1 else d.marked_count -|= 1;
    }

    pub fn markAll(d: *Directory, val: ?bool) void {
        for (d.files.items) |idx| {
            const e = &d.listing.?.entries[idx];
            d.setMark(e, val orelse !e.marked);
        }
    }

    pub fn unmarkEverything(d: *Directory) void {
        if (d.listing) |l| for (l.entries) |*e| {
            e.marked = false;
        };
        d.marked_count = 0;
    }

    /// Marked visible entries, or the current one if none is marked
    /// (ranger's get_selection()).
    pub fn selection(d: *const Directory, gpa: std.mem.Allocator) ![]*Entry {
        var out: std.ArrayList(*Entry) = .empty;
        if (d.marked_count > 0) {
            for (d.files.items) |idx| {
                const e = &d.listing.?.entries[idx];
                if (e.marked) try out.append(gpa, e);
            }
        }
        if (out.items.len == 0) {
            if (d.current()) |e| try out.append(gpa, e);
        }
        return out.toOwnedSlice(gpa);
    }

    // ---- filters ----

    /// Installs a compiled temporary filter (scout).
    pub fn setTempFilterRegex(d: *Directory, re: ?regex.Regex) void {
        if (d.temp_filter) |*r| r.deinit();
        d.temp_filter = re;
        d.filter_dirty = true;
    }

    /// ranger's `Directory.filter = regex` with a compiled regex (scout -p).
    pub fn setNameFilterRegex(d: *Directory, re: ?regex.Regex) !void {
        const top: ?*Filter = if (d.filter_stack.items.len > 0) d.filter_stack.items[d.filter_stack.items.len - 1] else null;
        if (top != null and top.?.kind == .name) {
            _ = d.filter_stack.pop();
            top.?.destroy(d.gpa);
        }
        d.filter_dirty = true;
        var r = re orelse return;
        const f = d.gpa.create(Filter) catch |e| {
            r.deinit();
            return e;
        };
        f.* = .{ .kind = .name, .re = r, .text = d.gpa.dupe(u8, r.source) catch &.{} };
        try d.pushFilter(f);
    }

    pub fn setTempFilter(d: *Directory, pattern: ?[]const u8, icase: bool) !void {
        if (d.temp_filter) |*r| r.deinit();
        d.temp_filter = null;
        if (pattern) |p| {
            if (p.len > 0) d.temp_filter = try regex.Regex.compile(d.gpa, p, icase);
        }
        d.filter_dirty = true;
    }

    /// ranger's `Directory.filter` setter: replace/pop the topmost name filter.
    pub fn setNameFilter(d: *Directory, pattern: ?[]const u8, icase: bool) !void {
        const top: ?*Filter = if (d.filter_stack.items.len > 0) d.filter_stack.items[d.filter_stack.items.len - 1] else null;
        const want = pattern != null and pattern.?.len > 0;
        if (top != null and top.?.kind == .name) {
            _ = d.filter_stack.pop();
            top.?.destroy(d.gpa);
        }
        if (want) try d.pushFilter(try d.newNameFilter(.name, pattern.?, icase));
        d.filter_dirty = true;
    }

    pub fn nameFilter(d: *const Directory) ?[]const u8 {
        if (d.filter_stack.items.len == 0) return null;
        const top = d.filter_stack.items[d.filter_stack.items.len - 1];
        return if (top.kind == .name) top.text else null;
    }

    pub fn newNameFilter(d: *Directory, kind: FilterKind, pattern: []const u8, icase: bool) !*Filter {
        const f = try d.gpa.create(Filter);
        errdefer d.gpa.destroy(f);
        f.* = .{ .kind = kind, .re = try regex.Regex.compile(d.gpa, pattern, icase), .text = try d.gpa.dupe(u8, pattern) };
        return f;
    }

    pub fn pushFilter(d: *Directory, f: *Filter) !void {
        try d.filter_stack.append(d.gpa, f);
        d.filter_dirty = true;
    }

    pub fn clearFilterStack(d: *Directory) void {
        for (d.filter_stack.items) |f| f.destroy(d.gpa);
        d.filter_stack.clearRetainingCapacity();
        d.filter_dirty = true;
    }

    pub fn clearNarrow(d: *Directory) void {
        if (d.narrow) |*n| {
            var it = n.keyIterator();
            while (it.next()) |k| d.gpa.free(k.*);
            n.deinit(d.gpa);
        }
        d.narrow = null;
        d.filter_dirty = true;
    }

    pub fn setNarrow(d: *Directory, names: []const []const u8) !void {
        d.clearNarrow();
        var set: std.StringHashMapUnmanaged(void) = .empty;
        for (names) |n| try set.put(d.gpa, try d.gpa.dupe(u8, n), {});
        d.narrow = set;
        d.filter_dirty = true;
    }

    /// Clears filters as `clear_filters_on_dir_change` does.
    pub fn clearFilters(d: *Directory) void {
        d.clearFilterStack();
        d.setTempFilter(null, false) catch {};
        d.inode_filter = .{ 0, 0, 0 };
        d.filter_dirty = true;
    }

    pub fn hasFilters(d: *const Directory) bool {
        return d.filter_stack.items.len > 0 or d.temp_filter != null or d.narrow != null or d.inode_filter[0] != 0;
    }

    /// Computes groups of identical files (for duplicate/unique filters).
    pub fn duplicateSets(d: *Directory, unique: bool) !std.StringHashMapUnmanaged(void) {
        const gpa = d.gpa;
        var out: std.StringHashMapUnmanaged(void) = .empty;
        const l = d.listing orelse return out;
        const Info = struct { idx: u32, digest: u64, ctime: i64 };
        var infos: std.ArrayList(Info) = .empty;
        defer infos.deinit(gpa);
        var pb: [sys.PATH_MAX]u8 = undefined;
        for (l.entries, 0..) |*e, i| {
            if (e.is_dir) continue;
            const h = hashFile(d.entryPath(e, &pb)) orelse continue;
            try infos.append(gpa, .{ .idx = @intCast(i), .digest = h.digest ^ (h.size *% 0x9E3779B97F4A7C15), .ctime = e.st.ctime });
        }
        const Cmp = struct {
            fn lt(_: void, a: Info, b: Info) bool {
                return a.digest < b.digest or (a.digest == b.digest and a.ctime < b.ctime);
            }
        };
        std.mem.sort(Info, infos.items, {}, Cmp.lt);
        var i: usize = 0;
        while (i < infos.items.len) {
            var j = i + 1;
            while (j < infos.items.len and infos.items[j].digest == infos.items[i].digest) j += 1;
            if (unique) {
                try out.put(gpa, try gpa.dupe(u8, l.entries[infos.items[i].idx].name), {});
            } else if (j - i >= 2) {
                for (infos.items[i..j]) |inf| try out.put(gpa, try gpa.dupe(u8, l.entries[inf.idx].name), {});
            }
            i = j;
        }
        return out;
    }
};

/// Formats ranger's infostring for an entry (" 4.1 k", " 12", "->dev", "?" ...).
pub fn infostring(buf: []u8, e: *const Entry, count_files: bool, size_opts: util.SizeOpts, cumulative: ?u64) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    if (e.is_link) w.writeAll("->") catch {};
    if (!e.stat_ok) {
        return "?";
    }
    var hb: [32]u8 = undefined;
    if (e.is_dir) {
        if (cumulative) |c| {
            w.print(" {s}", .{util.humanReadable(&hb, c, size_opts)}) catch {};
        } else if (count_files) {
            if (e.count == COUNT_ERROR) return "?";
            if (e.count >= 0) w.print(" {d}", .{e.count}) catch {};
        }
    } else if (e.st.isDevice()) {
        w.writeAll("dev") catch {};
    } else if (e.st.isFifo()) {
        w.writeAll("fifo") catch {};
    } else if (e.st.isSock()) {
        w.writeAll("sock") catch {};
    } else {
        w.print(" {s}", .{util.humanReadable(&hb, e.st.size, size_opts)}) catch {};
    }
    const out = w.buffered();
    if (std.mem.eql(u8, out, "->")) return "";
    return out;
}

test "listing, sort and filter" {
    const gpa = std.testing.allocator;
    // build a temporary tree
    var tb: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&tb, "/tmp/zr_test_{d}", .{sys.getpid()});
    try sys.mkdirAll(root, 0o755);
    defer {
        var cb: [256]u8 = undefined;
        for ([_][]const u8{ "file10", "file9", "File2", ".hidden", "sub/x", "sub/y" }) |n| {
            sys.unlink(std.fmt.bufPrint(&cb, "{s}/{s}", .{ root, n }) catch unreachable) catch {};
        }
        sys.rmdir(std.fmt.bufPrint(&cb, "{s}/sub", .{root}) catch unreachable) catch {};
        sys.rmdir(root) catch {};
    }
    var pb: [256]u8 = undefined;
    for ([_][]const u8{ "file10", "file9", "File2", ".hidden" }) |n| {
        try sys.writeFile(try std.fmt.bufPrint(&pb, "{s}/{s}", .{ root, n }), "abc");
    }
    try sys.mkdir(try std.fmt.bufPrint(&pb, "{s}/sub", .{root}), 0o755);
    try sys.writeFile(try std.fmt.bufPrint(&pb, "{s}/sub/x", .{root}), "1");
    try sys.writeFile(try std.fmt.bufPrint(&pb, "{s}/sub/y", .{root}), "1");

    const l = try loadListing(gpa, root, .{});
    var d = try Directory.create(gpa, root);
    defer d.destroy();
    var settings: config.Settings = .{};
    var hre = try regex.Regex.compile(gpa, "^\\.", false);
    defer hre.deinit();
    d.adopt(l, .{}, &settings, &hre);
    try std.testing.expectEqual(@as(usize, 4), d.len());
    try std.testing.expectEqualStrings("sub", d.at(0).name);
    try std.testing.expectEqual(@as(i32, 2), d.at(0).count);
    try std.testing.expectEqualStrings("File2", d.at(1).name);
    try std.testing.expectEqualStrings("file9", d.at(2).name);
    try std.testing.expectEqualStrings("file10", d.at(3).name);
    _ = d.pointTo("file9");
    settings.show_hidden = true;
    d.refilter(&settings, &hre);
    try std.testing.expectEqual(@as(usize, 5), d.len());
    try std.testing.expectEqualStrings("file9", d.current().?.name);
    try d.setNameFilter("10", false);
    d.refilter(&settings, &hre);
    try std.testing.expectEqual(@as(usize, 1), d.len());
    var ib: [32]u8 = undefined;
    try std.testing.expectEqualStrings(" 3 B", infostring(&ib, d.at(0), true, .{}, null));
}
