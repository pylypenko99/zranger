//! The file manager: state shared by every part of the program and the core
//! actions of ranger (core/actions.py, core/tab.py, core/fm.py).
//!
//! Everything here runs on the UI thread. Slow work (directory listings,
//! entry counting, previews, file operations) is handed to worker threads
//! and comes back through `loader.Pool` / `fileops.Runner` completion queues.
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");
const unicode = @import("unicode.zig");
const config = @import("config.zig");
const colorscheme = @import("colorscheme.zig");
const dirmod = @import("dir.zig");
const loader = @import("loader.zig");
const fileops = @import("fileops.zig");
const keys = @import("keys.zig");
const rifle_mod = @import("rifle.zig");
const History = @import("history.zig").History;
const persist = @import("persist.zig");
const Direction = @import("direction.zig").Direction;
const watch = @import("watch.zig");
const timefmt = @import("timefmt.zig");
const users = @import("users.zig");
const Console = @import("console.zig").Console;
const regex = @import("regex.zig");
const mime = @import("mime.zig");
const ui_mod = @import("ui.zig");
const preview = @import("preview.zig");
const commands = @import("commands.zig");
const signals = @import("signals.zig");

pub const Directory = dirmod.Directory;
pub const Entry = dirmod.Entry;
const Allocator = std.mem.Allocator;

pub const version = "0.1.0";

pub const Args = struct {
    clean: bool = false,
    confdir: ?[]const u8 = null,
    datadir: ?[]const u8 = null,
    cachedir: ?[]const u8 = null,
    choosefile: ?[]const u8 = null,
    choosefiles: ?[]const u8 = null,
    choosedir: ?[]const u8 = null,
    selectfile: ?[]const u8 = null,
    show_only_dirs: bool = false,
    debug: bool = false,
    cmds: []const []const u8 = &.{},
    paths: []const []const u8 = &.{},
};

pub const Mode = enum { normal, visual };

/// What `n` searches for: a regex (scout, `/`) or plain text
/// (search_file with regexp=False).
pub const LastSearch = union(enum) {
    re: regex.Regex,
    text: []u8,

    pub fn deinit(ls: *LastSearch, gpa: Allocator) void {
        switch (ls.*) {
            .re => |*r| r.deinit(),
            .text => |t| gpa.free(t),
        }
    }

    pub fn matches(ls: *const LastSearch, name: []const u8) bool {
        return switch (ls.*) {
            .re => |*r| r.isMatch(name),
            .text => |t| std.mem.find(u8, name, t) != null,
        };
    }
};

pub const Tab = struct {
    path: []u8,
    history: History,
    last_search: ?LastSearch = null,

    pub fn setLastSearch(t: *Tab, gpa: Allocator, val: LastSearch) void {
        if (t.last_search) |*ls| ls.deinit(gpa);
        t.last_search = val;
    }

    pub fn create(gpa: Allocator, path: []const u8, max_history: ?usize) !*Tab {
        const t = try gpa.create(Tab);
        t.* = .{ .path = try gpa.dupe(u8, path), .history = .{ .maxlen = max_history, .unique = false } };
        return t;
    }

    pub fn destroy(t: *Tab, gpa: Allocator) void {
        gpa.free(t.path);
        t.history.deinit(gpa);
        if (t.last_search) |*ls| ls.deinit(gpa);
        gpa.destroy(t);
    }

    fn setPath(t: *Tab, gpa: Allocator, path: []const u8) void {
        const p = gpa.dupe(u8, path) catch return;
        gpa.free(t.path);
        t.path = p;
    }
};

pub const Message = struct {
    text: []u8,
    bad: bool,
    until_ms: i64,
};

/// A process started in the background (reaped by the main loop).
const Zombie = struct { pid: sys.pid_t };

pub const FM = struct {
    gpa: Allocator,
    /// Lives as long as the program (paths, names).
    arena: std.heap.ArenaAllocator,
    env: *std.process.Environ.Map,
    args: Args,

    home: []const u8 = "/",
    confdir: []const u8 = "",
    datadir: []const u8 = "",
    cachedir: []const u8 = "",
    hostname: []const u8 = "",
    username: []const u8 = "",
    uid: u32 = 0,
    /// Directory of the bundled default configs (none: they are embedded).
    level: u32 = 1,

    cfg: config.Config,
    scheme: colorscheme.Scheme = .{},
    keymaps: keys.KeyMaps,
    keybuf: keys.KeyBuffer = .{},
    rifle: rifle_mod.Rifle,
    users: users.Db,
    zone: timefmt.Zone,
    pool: *loader.Pool,
    runner: *fileops.Runner,
    watcher: watch.Watcher,
    prng: std.Random.DefaultPrng,

    dirs: std.StringHashMapUnmanaged(*Directory) = .empty,
    tabs: std.AutoArrayHashMapUnmanaged(i32, *Tab) = .empty,
    current_tab: i32 = 1,
    restorable_tabs: std.ArrayList(*Tab) = .empty,

    /// ranger's copy_buffer (set of paths, insertion ordered).
    copy_buffer: std.StringArrayHashMapUnmanaged(void) = .empty,
    do_cut: bool = false,

    tags: persist.Tags,
    bookmarks: persist.Bookmarks,

    mode: Mode = .normal,
    visual_reverse: bool = false,
    visual_pos_start: usize = 0,
    visual_cycles: i64 = 0,
    previous_selection: std.StringHashMapUnmanaged(void) = .empty,

    search_method: []const u8 = "ctime",

    /// State of the command machinery (aliases, linemode rules, metadata).
    cmds: commands.State = .{},
    /// Keys typed before this time are dropped (ranger's block_input).
    block_input_until: i64 = 0,
    /// Generation of directory loads (results of older loads are dropped).
    load_counter: u32 = 0,

    msg: ?Message = null,
    log: std.ArrayList([]u8) = .empty,
    /// --logfile: log lines are also written here.
    log_fd: sys.fd_t = -1,

    console: Console,
    ui: ui_mod.UI,
    previews: preview.Cache,

    running: bool = true,
    exit_code: u8 = 0,
    zombies: std.ArrayList(Zombie) = .empty,
    /// Directories that changed on disk and should be reloaded (by path).
    last_poll_ms: i64 = 0,
    last_gc_ms: i64 = 0,
    /// Cumulative sizes computed with get_cumulative_size (path -> bytes).
    cumulative: std.StringHashMapUnmanaged(u64) = .empty,
    /// Set by the `chain`/macro machinery: quantifier of the current key press.
    sigwinch: bool = false,

    // ------------------------------------------------------------------
    // lifetime

    pub fn create(gpa: Allocator, env: *std.process.Environ.Map, args: Args) !*FM {
        const self = try gpa.create(FM);
        errdefer gpa.destroy(self);
        const home = env.get("HOME") orelse "/";
        self.* = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .env = env,
            .args = args,
            .cfg = config.Config.init(gpa, home),
            .keymaps = try keys.KeyMaps.init(gpa),
            .rifle = rifle_mod.Rifle.init(gpa, env),
            .users = users.Db.load(gpa),
            .zone = timefmt.loadZone(gpa, env.get("TZ")),
            .pool = undefined,
            .runner = undefined,
            .watcher = watch.Watcher.init(gpa),
            .prng = std.Random.DefaultPrng.init(@bitCast(sys.realtimeNs())),
            .tags = .{ .gpa = gpa },
            .bookmarks = .{ .gpa = gpa },
            .console = Console.init(gpa, 50),
            .ui = undefined,
            .previews = undefined,
        };
        const a = self.arena.allocator();
        self.home = try a.dupe(u8, home);
        self.uid = sys.getuid();
        var nb: [256]u8 = undefined;
        self.username = try a.dupe(u8, self.users.userName(self.uid, &nb));
        const un = sys.uname();
        self.hostname = try a.dupe(u8, std.mem.sliceTo(&un.nodename, 0));

        const xdg_config = env.get("XDG_CONFIG_HOME");
        const xdg_data = env.get("XDG_DATA_HOME");
        const xdg_cache = env.get("XDG_CACHE_HOME");
        self.confdir = if (args.confdir) |c|
            try util.expandTilde(a, c, home)
        else if (xdg_config) |x| (if (x.len > 0) try std.fmt.allocPrint(a, "{s}/zranger", .{x}) else try std.fmt.allocPrint(a, "{s}/.config/zranger", .{home})) else try std.fmt.allocPrint(a, "{s}/.config/zranger", .{home});
        self.datadir = if (args.datadir) |d|
            try util.expandTilde(a, d, home)
        else if (xdg_data) |x| (if (x.len > 0) try std.fmt.allocPrint(a, "{s}/zranger", .{x}) else try std.fmt.allocPrint(a, "{s}/.local/share/zranger", .{home})) else try std.fmt.allocPrint(a, "{s}/.local/share/zranger", .{home});
        self.cachedir = if (args.cachedir) |d|
            try util.expandTilde(a, d, home)
        else if (xdg_cache) |x| (if (x.len > 0) try std.fmt.allocPrint(a, "{s}/zranger", .{x}) else try std.fmt.allocPrint(a, "{s}/.cache/zranger", .{home})) else try std.fmt.allocPrint(a, "{s}/.cache/zranger", .{home});

        const threads: usize = blk: {
            const n = sys.cpuCount();
            break :blk std.math.clamp(n, 2, 8);
        };
        self.pool = try loader.Pool.init(gpa, threads);
        self.runner = try fileops.Runner.init(gpa);
        self.ui = ui_mod.UI.init(gpa);
        self.previews = preview.Cache.init(gpa);
        self.scheme = colorscheme.Scheme.init("default", false).?;

        // RANGER_LEVEL: lets programs know they were started from a file manager.
        if (env.get("RANGER_LEVEL")) |lv| {
            self.level = (std.fmt.parseInt(u32, lv, 10) catch 0) + 1;
        }
        var lb: [16]u8 = undefined;
        try env.put("RANGER_LEVEL", try std.fmt.bufPrint(&lb, "{d}", .{self.level}));
        if (env.get("SHELL") == null) try env.put("SHELL", "sh");
        return self;
    }

    pub fn destroy(self: *FM) void {
        const gpa = self.gpa;
        self.pool.deinit(self);
        self.runner.deinit();
        self.previews.deinit();
        var it = self.dirs.valueIterator();
        while (it.next()) |d| d.*.destroy();
        self.dirs.deinit(gpa);
        for (self.tabs.values()) |t| t.destroy(gpa);
        self.tabs.deinit(gpa);
        for (self.restorable_tabs.items) |t| t.destroy(gpa);
        self.restorable_tabs.deinit(gpa);
        for (self.copy_buffer.keys()) |k| gpa.free(k);
        self.copy_buffer.deinit(gpa);
        self.clearPreviousSelection();
        self.previous_selection.deinit(gpa);
        if (self.msg) |m| gpa.free(m.text);
        for (self.log.items) |l| gpa.free(l);
        self.log.deinit(gpa);
        self.console.deinit();
        self.cmds.deinit(gpa);
        self.ui.deinit();
        self.zombies.deinit(gpa);
        var cit = self.cumulative.keyIterator();
        while (cit.next()) |k| gpa.free(k.*);
        self.cumulative.deinit(gpa);
        self.tags.deinit();
        self.bookmarks.deinit();
        self.watcher.deinit();
        self.zone.deinit();
        self.users.deinit();
        self.rifle.deinit();
        self.keybuf.deinit(gpa);
        self.keymaps.deinit();
        self.cfg.deinit();
        self.arena.deinit();
        gpa.destroy(self);
    }

    pub fn confPath(self: *FM, buf: []u8, name: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ self.confdir, name }) catch name;
    }

    pub fn dataPath(self: *FM, buf: []u8, name: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ self.datadir, name }) catch name;
    }

    pub fn settings(self: *const FM) *const config.Settings {
        return &self.cfg.eff;
    }

    // ------------------------------------------------------------------
    // messages and log

    pub fn notify(self: *FM, comptime fmt: []const u8, args: anytype) void {
        self.notifyEx(false, fmt, args);
    }

    pub fn notifyBad(self: *FM, comptime fmt: []const u8, args: anytype) void {
        self.notifyEx(true, fmt, args);
    }

    pub fn notifyEx(self: *FM, bad: bool, comptime fmt: []const u8, args: anytype) void {
        const raw = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
        defer self.gpa.free(raw);
        self.addLog(if (bad) "ERRO" else "INFO", raw);
        if (!self.ui.active) {
            // before the UI starts (rc.conf errors) ranger prints the text
            sys.writeAll(1, raw) catch {};
            sys.writeAll(1, "\n") catch {};
            return;
        }
        // the status bar shows one line: ranger joins lines with two spaces
        const n = std.mem.count(u8, raw, "\n");
        const text = self.gpa.alloc(u8, raw.len + n) catch return;
        var k: usize = 0;
        for (raw) |c| {
            if (c == '\n') {
                text[k] = ' ';
                text[k + 1] = ' ';
                k += 2;
            } else {
                text[k] = c;
                k += 1;
            }
        }
        if (self.msg) |m| self.gpa.free(m.text);
        self.msg = .{ .text = text, .bad = bad, .until_ms = sys.monoMs() + 4000 };
    }

    /// Ignores key presses for `ms` milliseconds (after a quick command
    /// moved the cursor, so that the rest of the typed keys do not leak).
    pub fn blockInput(self: *FM, ms: i64) void {
        self.block_input_until = sys.monoMs() + ms;
    }

    pub fn clearMessage(self: *FM) void {
        if (self.msg) |m| self.gpa.free(m.text);
        self.msg = null;
    }

    fn addLog(self: *FM, level: []const u8, text: []const u8) void {
        var tb: [16]u8 = undefined;
        const c = self.zone.local(sys.realtime());
        const ts = timefmt.strftime(&tb, "%H:%M:%S", c);
        const line = std.fmt.allocPrint(self.gpa, "{s} {s} Notification: {s}", .{ ts, level, text }) catch return;
        if (self.log_fd >= 0) {
            sys.writeAll(self.log_fd, line) catch {};
            sys.writeAll(self.log_fd, "\n") catch {};
        }
        if (self.log.items.len >= 1000) self.gpa.free(self.log.orderedRemove(0));
        self.log.append(self.gpa, line) catch self.gpa.free(line);
    }

    // ------------------------------------------------------------------
    // directories

    /// Returns the (possibly not yet loaded) directory object for `path`.
    pub fn getDir(self: *FM, path: []const u8) *Directory {
        if (self.dirs.get(path)) |d| return d;
        const d = Directory.create(self.gpa, path) catch @panic("out of memory");
        self.dirs.put(self.gpa, d.path, d) catch @panic("out of memory");
        return d;
    }

    pub fn findDir(self: *FM, path: []const u8) ?*Directory {
        return self.dirs.get(path);
    }

    pub fn settingsFor(self: *FM, path: []const u8) config.Settings {
        if (!self.cfg.hasLocalRules()) return self.cfg.global;
        return self.cfg.forPath(path, self.tagOf(path));
    }

    fn tagOf(self: *FM, path: []const u8) ?u21 {
        return if (self.tags.get(path)) |t| t else null;
    }

    fn hiddenRe(self: *FM) ?*const regex.Regex {
        if (self.cfg.hidden_re) |*r| return r;
        return null;
    }

    fn sortSpec(self: *FM, s: *const config.Settings) dirmod.SortSpec {
        var spec = dirmod.SortSpec.fromSettings(s);
        spec.seed = self.prng.random().int(u64);
        return spec;
    }

    const LoadJob = struct {
        job: loader.Job,
        gpa: Allocator,
        path: []u8,
        gen: u32,
        opts: dirmod.LoadOptions,
        result: ?*dirmod.Listing = null,

        fn run(j: *loader.Job) void {
            const self: *LoadJob = @fieldParentPtr("job", j);
            var o = self.opts;
            o.cancel = &self.job.cancelled;
            self.result = dirmod.loadListing(self.gpa, self.path, o) catch null;
        }

        fn finish(j: *loader.Job, ctx: *anyopaque) void {
            const self: *LoadJob = @fieldParentPtr("job", j);
            const fm: *FM = @ptrCast(@alignCast(ctx));
            fm.onListing(self);
            if (self.result) |l| l.destroy();
            self.gpa.free(self.path);
            self.gpa.destroy(self);
        }
    };

    /// Starts (re)loading a directory in the background.
    pub fn requestLoad(self: *FM, d: *Directory, prio: loader.Priority) void {
        if (d.loading) return;
        const s = self.settingsFor(d.path);
        const job = self.gpa.create(LoadJob) catch return;
        self.load_counter +%= 1;
        d.load_gen = self.load_counter;
        job.* = .{
            .job = .{ .run = LoadJob.run, .finish = LoadJob.finish },
            .gpa = self.gpa,
            .path = self.gpa.dupe(u8, d.path) catch {
                self.gpa.destroy(job);
                return;
            },
            .gen = d.load_gen,
            .opts = .{ .flat = d.flat, .count_files = s.automatically_count_files },
        };
        d.loading = true;
        d.load_requested_at = sys.monoMs();
        self.pool.submit(&job.job, prio);
    }

    fn onListing(self: *FM, job: *LoadJob) void {
        const d = self.dirs.get(job.path) orelse return;
        if (d.load_gen != job.gen) return;
        d.loading = false;
        const l = job.result orelse return;
        job.result = null;
        const s = self.settingsFor(d.path);
        d.adopt(l, self.sortSpec(&s), &s, self.hiddenRe());
        d.sorted_with = dirmod.SortSpec.fromSettings(&s);
        d.sort_dirty = false;
        if (self.args.show_only_dirs and d.inode_filter[0] == 0) {
            d.inode_filter = .{ 'd', 0, 0 };
            d.refilter(&s, self.hiddenRe());
        }
        if (l.pending_counts.len > 0) self.requestCounts(d);
        if (d == self.thisdir()) self.afterThisdirChange();
        self.ui.onDirLoaded(self, d);
    }

    const CountJob = struct {
        job: loader.Job,
        gpa: Allocator,
        path: []u8,
        gen: u32,
        names: [][]u8,
        idx: []u32,
        counts: []i32,

        fn run(j: *loader.Job) void {
            const self: *CountJob = @fieldParentPtr("job", j);
            const fd = sys.openDir(self.path) catch return;
            defer sys.close(fd);
            for (self.names, 0..) |n, i| {
                if (j.isCancelled()) return;
                self.counts[i] = dirmod.countAt(fd, n);
            }
        }

        fn finish(j: *loader.Job, ctx: *anyopaque) void {
            const self: *CountJob = @fieldParentPtr("job", j);
            const fm: *FM = @ptrCast(@alignCast(ctx));
            if (j.ran) fm.onCounts(self);
            for (self.names) |n| self.gpa.free(n);
            self.gpa.free(self.names);
            self.gpa.free(self.idx);
            self.gpa.free(self.counts);
            self.gpa.free(self.path);
            self.gpa.destroy(self);
        }
    };

    fn requestCounts(self: *FM, d: *Directory) void {
        const l = d.listing orelse return;
        const n = l.pending_counts.len;
        const job = self.gpa.create(CountJob) catch return;
        job.* = .{
            .job = .{ .run = CountJob.run, .finish = CountJob.finish },
            .gpa = self.gpa,
            .path = self.gpa.dupe(u8, d.path) catch return,
            .gen = d.load_gen,
            .names = self.gpa.alloc([]u8, n) catch return,
            .idx = self.gpa.dupe(u32, l.pending_counts) catch return,
            .counts = self.gpa.alloc(i32, n) catch return,
        };
        for (l.pending_counts, 0..) |pi, i| {
            job.names[i] = self.gpa.dupe(u8, l.entries[pi].name) catch @constCast("");
            job.counts[i] = dirmod.COUNT_UNKNOWN;
        }
        self.pool.submit(&job.job, .low);
    }

    fn onCounts(self: *FM, job: *CountJob) void {
        const d = self.dirs.get(job.path) orelse return;
        if (d.load_gen != job.gen or d.loading) return;
        const l = d.listing orelse return;
        for (job.idx, 0..) |pi, i| {
            if (pi < l.entries.len) l.entries[pi].count = job.counts[i];
        }
        d.counts_pending = false;
        const s = self.settingsFor(d.path);
        if (s.sort == .size) d.sort_dirty = true;
    }

    /// Makes sure a visible directory is loaded, sorted and filtered.
    pub fn ensureDir(self: *FM, d: *Directory, prio: loader.Priority) void {
        d.last_used_ms = sys.monoMs();
        if (!d.content_loaded) {
            self.requestLoad(d, prio);
            return;
        }
        if (d.content_outdated and !self.cfg.eff.freeze_files) self.requestLoad(d, .normal);
        if (d.sort_dirty or d.filter_dirty) {
            const s = self.settingsFor(d.path);
            if (d.sort_dirty) {
                d.sortWith(self.sortSpec(&s));
                d.sorted_with = dirmod.SortSpec.fromSettings(&s);
                d.sort_dirty = false;
                d.filter_dirty = true;
            }
            if (d.filter_dirty) d.refilter(&s, self.hiddenRe());
        }
    }

    /// Marks a directory as changed on disk (from inotify or after a file
    /// operation); it is reloaded the next time it is visible.
    pub fn markOutdated(self: *FM, path: []const u8) void {
        if (self.dirs.get(path)) |d| {
            d.content_outdated = true;
            if (d.loading) {
                // a load is in flight: make sure the result is not trusted
                d.loading = false;
            }
        }
    }

    fn onWatchChange(self: *FM, path: []const u8) void {
        self.markOutdated(path);
    }

    /// Periodic work: inotify events, mtime polling of unwatched visible
    /// directories, background process reaping, garbage collection.
    pub fn tick(self: *FM) void {
        self.watcher.poll(self, onWatchChange);
        const now = sys.monoMs();
        if (now - self.last_poll_ms >= 1000) {
            self.last_poll_ms = now;
            self.pollVisible();
            self.tags.sync();
            self.bookmarks.updateIfOutdated();
            self.reapZombies();
        }
        if (now - self.last_gc_ms >= 60_000) {
            self.last_gc_ms = now;
            self.garbageCollect(5 * 60_000);
        }
        if (self.msg) |m| {
            if (now > m.until_ms) self.clearMessage();
        }
    }

    /// Visible directories: the current one, its ancestors (pathway) and the
    /// previewed one.
    pub fn visibleDirs(self: *FM, out: *[64]*Directory) []*Directory {
        var n: usize = 0;
        const tab = self.thistab();
        var it = PathwayIter{ .path = tab.path };
        while (it.next()) |p| {
            if (n >= out.len - 2) break;
            if (self.dirs.get(p)) |d| {
                out[n] = d;
                n += 1;
            }
        }
        if (self.thisfile()) |e| {
            if (e.is_dir) {
                var pb: [sys.PATH_MAX]u8 = undefined;
                const p = self.thisdir().entryPath(e, &pb);
                if (self.dirs.get(p)) |d| {
                    out[n] = d;
                    n += 1;
                }
            }
        }
        return out[0..n];
    }

    fn pollVisible(self: *FM) void {
        if (self.cfg.eff.freeze_files) return;
        var buf: [64]*Directory = undefined;
        const vis = self.visibleDirs(&buf);
        var paths: [64][]const u8 = undefined;
        for (vis, 0..) |d, i| paths[i] = d.path;
        if (self.cfg.eff.watch_directories and self.watcher.available()) {
            self.watcher.setWatched(paths[0..vis.len]);
        }
        for (vis) |d| {
            if (!d.content_loaded or d.loading) continue;
            if (self.watcher.isWatched(d.path) and !self.watcher.overflowed) continue;
            const st = sys.stat(d.path) catch {
                d.content_outdated = true;
                continue;
            };
            if (st.mtimeStamp() != d.load_mtime) d.content_outdated = true;
        }
        if (self.watcher.overflowed) {
            self.watcher.overflowed = false;
            for (vis) |d| d.content_outdated = true;
        }
    }

    fn reapZombies(self: *FM) void {
        var i: usize = 0;
        while (i < self.zombies.items.len) {
            const z = self.zombies.items[i];
            const r = sys.waitpid(z.pid, sys.WNOHANG) catch {
                _ = self.zombies.swapRemove(i);
                continue;
            };
            if (r.pid != 0) {
                _ = self.zombies.swapRemove(i);
                continue;
            }
            i += 1;
        }
    }

    /// Drops directory objects unused for `age_ms` that no tab needs.
    pub fn garbageCollect(self: *FM, age_ms: i64) void {
        const now = sys.monoMs();
        var victims: std.ArrayList(*Directory) = .empty;
        defer victims.deinit(self.gpa);
        var it = self.dirs.valueIterator();
        outer: while (it.next()) |dp| {
            const d = dp.*;
            if (age_ms >= 0) {
                if (now - d.last_used_ms < age_ms) continue;
                if (d.loading) continue;
                if (d.marked_count > 0 or d.hasFilters() or d.flat != 0) continue;
                for (self.tabs.values()) |t| {
                    if (std.mem.eql(u8, t.path, d.path) or util.isUnder(t.path, d.path)) continue :outer;
                }
            }
            victims.append(self.gpa, d) catch break;
        }
        for (victims.items) |d| {
            _ = self.dirs.remove(d.path);
            d.destroy();
        }
    }

    /// Recomputes per-directory state after settings changed.
    pub fn applySettingChanges(self: *FM) void {
        const changed = self.cfg.takeChanged();
        if (changed.count() == 0) return;
        const F = config.fieldIndexComptime;
        const resort = changed.isSet(F("sort")) or changed.isSet(F("sort_reverse")) or
            changed.isSet(F("sort_case_insensitive")) or changed.isSet(F("sort_directories_first")) or
            changed.isSet(F("sort_unicode"));
        const refilter = changed.isSet(F("show_hidden")) or changed.isSet(F("hidden_filter")) or
            changed.isSet(F("global_inode_type_filter"));
        if (resort or refilter) {
            var it = self.dirs.valueIterator();
            while (it.next()) |d| {
                if (resort) d.*.sort_dirty = true;
                if (refilter) d.*.filter_dirty = true;
            }
        }
        if (changed.isSet(F("automatically_count_files"))) {
            var it = self.dirs.valueIterator();
            while (it.next()) |d| d.*.content_outdated = true;
        }
        if (changed.isSet(F("colorscheme"))) {
            if (colorscheme.Scheme.init(self.cfg.eff.colorscheme, !self.ui.hasBrightColors())) |sch| {
                self.scheme = sch;
            } else {
                self.notifyBad("Colorscheme {s} not found.", .{self.cfg.eff.colorscheme});
            }
        }
        if (changed.isSet(F("max_history_size"))) {
            for (self.tabs.values()) |t| t.history.maxlen = histLen(self.cfg.eff.max_history_size);
        }
        if (changed.isSet(F("max_console_history_size"))) {
            self.console.backup.maxlen = histLen(self.cfg.eff.max_console_history_size);
        }
        if (changed.isSet(F("preview_images")) or changed.isSet(F("preview_images_method")) or
            changed.isSet(F("syntax_highlighting")) or changed.isSet(F("preview_hex")) or
            changed.isSet(F("preview_script")) or changed.isSet(F("use_preview_script")) or
            changed.isSet(F("wrap_plaintext_previews")) or changed.isSet(F("preview_max_size")))
        {
            self.previews.clear();
        }
        self.ui.onSettingsChanged(self, changed);
    }

    // ------------------------------------------------------------------
    // tabs, current directory and file

    pub fn thistab(self: *FM) *Tab {
        return self.tabs.get(self.current_tab).?;
    }

    pub fn thisdir(self: *FM) *Directory {
        return self.getDir(self.thistab().path);
    }

    pub fn thisfile(self: *FM) ?*Entry {
        const d = self.thisdir();
        if (!d.content_loaded) return null;
        return d.current();
    }

    /// Full path of the current file (into `buf`).
    pub fn thisfilePath(self: *FM, buf: []u8) ?[]const u8 {
        const e = self.thisfile() orelse return null;
        return self.thisdir().entryPath(e, buf);
    }

    /// Sorted tab names (ranger's get_tab_list).
    pub fn tabList(self: *FM, buf: []i32) []i32 {
        const n = @min(buf.len, self.tabs.count());
        @memcpy(buf[0..n], self.tabs.keys()[0..n]);
        std.mem.sort(i32, buf[0..n], {}, std.sort.asc(i32));
        return buf[0..n];
    }

    /// Hook run whenever the current directory or its contents change.
    fn afterThisdirChange(self: *FM) void {
        self.cfg.setCurrentPath(self.thistab().path, self.tagOf(self.thistab().path));
        self.applySettingChanges();
    }

    /// Tab.enter_dir. Returns false if the directory could not be entered.
    pub fn tabEnterDir(self: *FM, tab: *Tab, path_in: []const u8, history: bool) bool {
        if (path_in.len == 0) return false;
        // clear filters of the directory we leave
        if (self.cfg.eff.clear_filters_on_dir_change) {
            if (self.dirs.get(tab.path)) |old| {
                old.setNameFilter(null, false) catch {};
                old.filter_dirty = true;
            }
        }
        const expanded = util.expandTilde(self.gpa, path_in, self.home) catch return false;
        defer self.gpa.free(expanded);
        const path0 = util.resolve(self.gpa, tab.path, expanded) catch return false;
        defer self.gpa.free(path0);
        var path: []const u8 = path0;
        var selectfile: ?[]const u8 = null;
        if (!sys.isDir(path)) {
            selectfile = path0;
            path = util.dirname(path0);
            if (path.len == 0) path = "/";
        }
        sys.chdir(path) catch return false;
        const previous_same = std.mem.eql(u8, tab.path, path);
        tab.setPath(self.gpa, path);
        const d = self.getDir(tab.path);
        self.ensureDir(d, .high);
        // cursor positions of the pathway: each parent points at its child
        self.assignCursorPositions(tab.path);
        if (selectfile) |sf| _ = d.pointTo(util.basename(sf));
        _ = previous_same;
        if (history) tab.history.add(self.gpa, tab.path) catch {};
        if (tab == self.thistab()) {
            self.afterThisdirChange();
            self.ui.onCd(self);
        }
        return true;
    }

    fn assignCursorPositions(self: *FM, path: []const u8) void {
        var it = PathwayIter{ .path = path };
        var prev: ?[]const u8 = null;
        while (it.next()) |p| {
            const d = self.getDir(p);
            self.ensureDir(d, .normal);
            if (prev) |pp| {
                const parent = self.getDir(pp);
                _ = parent.pointTo(util.basename(p));
            }
            prev = p;
        }
    }

    /// fm.enter_dir with CDPATH support and the ' bookmark.
    pub fn enterDir(self: *FM, path: []const u8, remember: bool, history: bool) bool {
        const old = self.gpa.dupe(u8, self.thistab().path) catch return false;
        defer self.gpa.free(old);
        var result = self.tabEnterDir(self.thistab(), path, history);
        if (!result) {
            const cdpath = self.env.get("CDPATH") orelse self.env.get("cdpath");
            if (cdpath) |cp| {
                var it = std.mem.splitScalar(u8, cp, ':');
                while (it.next()) |comp| {
                    var pb: [sys.PATH_MAX]u8 = undefined;
                    const cur = util.joinBuf(&pb, comp, path) catch continue;
                    if (sys.isDir(cur)) {
                        result = self.tabEnterDir(self.thistab(), cur, history);
                        break;
                    }
                }
            }
        }
        if (!std.mem.eql(u8, old, self.thistab().path)) {
            if (remember) self.bookmarks.set('\'', old);
            self.changeMode(.normal);
        }
        return result;
    }

    pub fn cd(self: *FM, path: []const u8) bool {
        return self.enterDir(path, true, true);
    }

    pub fn selectFile(self: *FM, path_in: []const u8) void {
        const path = std.mem.trim(u8, path_in, " \t\r\n");
        const abs = util.resolve(self.gpa, self.thistab().path, path) catch return;
        defer self.gpa.free(abs);
        const parent = util.dirname(abs);
        if (self.enterDir(if (parent.len == 0) "/" else parent, false, true)) {
            _ = self.thisdir().pointTo(util.basename(abs));
        }
    }

    pub fn historyGo(self: *FM, relative: isize) void {
        const tab = self.thistab();
        if (tab.history.len() == 0) return;
        const target = tab.history.move(relative) orelse return;
        const t = self.gpa.dupe(u8, target) catch return;
        defer self.gpa.free(t);
        _ = self.enterDir(t, false, false);
    }

    pub fn tabOpen(self: *FM, name: i32, path: ?[]const u8) void {
        const changed = name != self.current_tab;
        const previous = self.tabs.get(self.current_tab);
        self.current_tab = name;
        if (self.tabs.get(name)) |tab| {
            if (path) |p| {
                _ = self.tabEnterDir(tab, p, true);
            } else if (sys.isDir(tab.path)) {
                _ = self.tabEnterDir(tab, tab.path, false);
            } else {
                _ = self.tabEnterDir(tab, util.dirname(tab.path), false);
            }
        } else {
            const start = if (previous) |p| p.path else self.home;
            const tab = Tab.create(self.gpa, start, histLen(self.cfg.eff.max_history_size)) catch return;
            self.tabs.put(self.gpa, name, tab) catch {
                tab.destroy(self.gpa);
                return;
            };
            _ = self.tabEnterDir(tab, tab.path, false);
            if (path) |p| _ = self.tabEnterDir(tab, p, true);
            if (previous) |p| tab.history.rebase(self.gpa, &p.history) catch {};
        }
        if (changed) {
            self.changeMode(.normal);
            self.afterThisdirChange();
            self.ui.onTabChange(self);
        }
    }

    pub fn tabClose(self: *FM, name_opt: ?i32) void {
        const name = name_opt orelse self.current_tab;
        const tab = self.tabs.get(name) orelse return;
        if (name == self.current_tab) {
            var lb: [256]i32 = undefined;
            const list = self.tabList(&lb);
            const dir: isize = if (name == list[list.len - 1]) -1 else 1;
            const previous = self.current_tab;
            self.tabMove(dir);
            if (previous == self.current_tab) return; // the last tab
        }
        _ = self.tabs.orderedRemove(name);
        self.restorable_tabs.append(self.gpa, tab) catch tab.destroy(self.gpa);
        if (self.cfg.eff.renumber_tabs_on_tab_close) self.renumberTabs();
        self.ui.onTabChange(self);
    }

    pub fn renumberTabs(self: *FM) void {
        var lb: [256]i32 = undefined;
        const list = self.tabList(&lb);
        var renumbered: std.AutoArrayHashMapUnmanaged(i32, *Tab) = .empty;
        var new_current: i32 = self.current_tab;
        for (list, 1..) |name, i| {
            renumbered.put(self.gpa, @intCast(i), self.tabs.get(name).?) catch return;
            if (name == self.current_tab) new_current = @intCast(i);
        }
        self.tabs.deinit(self.gpa);
        self.tabs = renumbered;
        self.current_tab = new_current;
    }

    pub fn tabRestore(self: *FM) void {
        const tab = self.restorable_tabs.pop() orelse return;
        var name: i32 = 1;
        while (name <= @as(i32, @intCast(self.tabs.count())) + 1) : (name += 1) {
            if (!self.tabs.contains(name)) {
                self.current_tab = name;
                self.tabs.put(self.gpa, name, tab) catch return;
                _ = self.tabEnterDir(tab, tab.path, false);
                self.changeMode(.normal);
                self.afterThisdirChange();
                self.ui.onTabChange(self);
                return;
            }
        }
    }

    pub fn tabMove(self: *FM, offset: isize) void {
        var lb: [256]i32 = undefined;
        const list = self.tabList(&lb);
        const cur = std.mem.findScalar(i32, list, self.current_tab) orelse 0;
        const n: isize = @intCast(list.len);
        const idx: usize = @intCast(@mod(@as(isize, @intCast(cur)) + offset, n));
        const newtab = list[idx];
        if (newtab != self.current_tab) self.tabOpen(newtab, null);
    }

    pub fn tabNew(self: *FM, path: ?[]const u8, narg: ?i32) void {
        if (narg) |n| return self.tabOpen(n, path);
        var i: i32 = 1;
        while (self.tabs.contains(i)) i += 1;
        self.tabOpen(i, path);
    }

    pub fn tabShift(self: *FM, offset: i32, to: ?i32) void {
        const old_index = self.current_tab;
        const new_index = to orelse old_index + offset;
        if (new_index == old_index) return;
        const direction: i32 = if (new_index - old_index > 0) -1 else 1;
        const oldtab = self.tabs.get(old_index).?;
        _ = self.tabs.orderedRemove(old_index);
        self.shiftReorder(new_index, direction);
        self.tabs.put(self.gpa, new_index, oldtab) catch {};
        self.current_tab = new_index;
        self.ui.onTabChange(self);
    }

    fn shiftReorder(self: *FM, source: i32, direction: i32) void {
        if (self.tabs.get(source)) |t| {
            const target = source + direction;
            self.shiftReorder(target, direction);
            _ = self.tabs.orderedRemove(source);
            self.tabs.put(self.gpa, target, t) catch {};
        }
    }

    pub fn tabSwitch(self: *FM, path_in: []const u8, create_directory: bool) void {
        var rb: [sys.PATH_MAX]u8 = undefined;
        const abs = util.resolve(self.gpa, self.thistab().path, path_in) catch return;
        defer self.gpa.free(abs);
        const path = sys.realpath(abs, &rb) catch abs;
        var target: []const u8 = path;
        var selection: ?[]const u8 = null;
        if (!sys.exists(path)) {
            if (create_directory) {
                sys.mkdirAll(path, 0o777) catch |e| {
                    self.notifyBad("{s}", .{sys.describe(e)});
                    return;
                };
            } else {
                const parent = util.dirname(path);
                if (sys.isDir(parent)) target = parent else {
                    self.notifyBad("Unable to resolve given path.", .{});
                    return;
                }
            }
        } else if (!sys.isDir(path)) {
            selection = path;
            target = util.dirname(path);
        }
        for (self.tabs.keys(), self.tabs.values()) |name, tab| {
            if (std.mem.eql(u8, tab.path, target)) {
                self.tabOpen(name, null);
                if (selection) |s| self.selectFile(s);
                return;
            }
        }
        self.tabNew(target, null);
        if (selection) |s| self.selectFile(s);
    }

    // ------------------------------------------------------------------
    // movement

    pub fn pagesize(self: *FM) usize {
        return self.ui.browserHeight();
    }

    /// ranger's move(): `kw` are the Direction keywords.
    pub fn move(self: *FM, narg: ?f64, kw: []const Direction.KV, selection_flag: bool) void {
        var dir: Direction = .{ .cycle_v = self.cfg.eff.wrap_scroll, .one_indexed_v = self.cfg.eff.one_indexed };
        for (kw) |p| dir.setKeyword(p.key, p.value);
        if (dir.hasLeft() or dir.left() > 0) {
            var steps: f64 = dir.left();
            if (narg) |n| steps *= n;
            const st: usize = if (steps > 0) @intFromFloat(steps) else 0;
            if (st > 0) {
                var buf: [3 * 128]u8 = undefined;
                var w = std.Io.Writer.fixed(&buf);
                for (0..@min(st, 128)) |i| {
                    if (i > 0) w.writeByte('/') catch {};
                    w.writeAll("..") catch {};
                }
                _ = self.tabEnterDir(self.thistab(), w.buffered(), true);
            }
            self.changeMode(.normal);
        }
        const cwd = self.thisdir();
        if (!cwd.accessible or !cwd.content_loaded) return;
        if (dir.hasRight()) {
            const mode: usize = if (narg) |n| @intFromFloat(@max(0, n)) else 0;
            const tfile = cwd.current() orelse return;
            if (tfile.is_dir) {
                var pb: [sys.PATH_MAX]u8 = undefined;
                _ = self.tabEnterDir(self.thistab(), cwd.entryPath(tfile, &pb), true);
            } else {
                var paths = self.selectionPaths(selection_flag) catch return;
                defer paths.deinit(self.gpa);
                const r = self.executeFile(paths.items(), .{ .mode = mode });
                if (r == .ask or r == .failed) self.openConsole("open_with ", null, null);
            }
        } else if (dir.vertical() and cwd.len() > 0) {
            const pos_new = dir.move(dir.down(), narg, 0, @floatFromInt(cwd.len()), @floatFromInt(cwd.pointer), @floatFromInt(self.pagesize()), 0);
            cwd.setPointer(@intCast(@max(0, pos_new)));
            if (self.mode == .visual) self.visualUpdate(dir.move_cycles);
            if (self.ui.pager_visible and !self.ui.pager_embedded_help) self.displayFile();
        }
    }

    fn visualUpdate(self: *FM, move_cycles: i64) void {
        const cwd = self.thisdir();
        const n = cwd.len();
        if (n == 0) return;
        const pos_new = cwd.pointer;
        const pos_start = @min(self.visual_pos_start, n - 1);
        self.visual_cycles += move_cycles;
        var lo: usize = 0;
        var hi: usize = n - 1;
        if (self.visual_cycles == 0) {
            lo = @min(pos_start, pos_new);
            hi = @max(pos_start, pos_new);
        } else if (self.visual_cycles == 1) {
            if (pos_new < pos_start) {
                lo = pos_new;
                hi = pos_start;
            }
        } else if (self.visual_cycles == -1) {
            if (pos_new > pos_start) {
                lo = pos_start;
                hi = pos_new;
            }
        }
        for (0..n) |i| {
            const e = cwd.at(i);
            const in_targets = i >= lo and i <= hi;
            const was_prev = self.previous_selection.contains(e.name);
            if (self.visual_reverse) {
                if (in_targets and e.marked) cwd.setMark(e, false);
                if (!in_targets and !e.marked and was_prev) cwd.setMark(e, true);
            } else {
                if (in_targets and !e.marked) cwd.setMark(e, true);
                if (!in_targets and e.marked and !was_prev) cwd.setMark(e, false);
            }
        }
    }

    pub fn moveParent(self: *FM, n_in: i64, narg: ?i64) void {
        self.changeMode(.normal);
        var n = n_in;
        if (narg) |q| n *= q;
        const tab = self.thistab();
        const parent_path = util.dirname(tab.path);
        if (std.mem.eql(u8, tab.path, "/")) return;
        const parent = self.getDir(if (parent_path.len == 0) "/" else parent_path);
        if (!parent.content_loaded) return;
        const p: i64 = @intCast(parent.pointer);
        if (p + n < 0) n = -p;
        const idx = p + n;
        if (idx >= parent.len()) return;
        const e = parent.at(@intCast(idx));
        if (e.is_dir) {
            var pb: [sys.PATH_MAX]u8 = undefined;
            _ = self.tabEnterDir(tab, parent.entryPath(e, &pb), true);
        }
    }

    pub fn traverse(self: *FM) void {
        var guard: usize = 0;
        while (guard < 10000) : (guard += 1) {
            self.changeMode(.normal);
            const cwd = self.thisdir();
            if (!cwd.content_loaded) return;
            if (cwd.current()) |tf| {
                if (tf.is_dir) {
                    var pb: [sys.PATH_MAX]u8 = undefined;
                    _ = self.enterDir(cwd.entryPath(tf, &pb), false, true);
                    return;
                }
            }
            if (cwd.len() == 0 or cwd.pointer >= cwd.len() - 1) {
                while (true) {
                    self.move(null, &.{.{ .key = "left", .value = "1" }}, true);
                    const c = self.thisdir();
                    if (c.len() > 0 and c.pointer < c.len() - 1) break;
                    if (std.mem.eql(u8, c.path, "/")) break;
                }
                self.move(null, &.{.{ .key = "down", .value = "1" }}, true);
            } else {
                self.move(null, &.{.{ .key = "down", .value = "1" }}, true);
            }
        }
    }

    pub fn traverseBackwards(self: *FM) void {
        self.changeMode(.normal);
        if (self.thisdir().pointer == 0) {
            self.move(null, &.{.{ .key = "left", .value = "1" }}, true);
            if (self.thisdir().pointer != 0) self.traverseBackwards();
            return;
        }
        self.move(null, &.{.{ .key = "up", .value = "1" }}, true);
        var guard: usize = 0;
        while (guard < 10000) : (guard += 1) {
            const cwd = self.thisdir();
            const tf = cwd.current();
            if (tf != null and tf.?.is_dir) {
                var pb: [sys.PATH_MAX]u8 = undefined;
                const p = cwd.entryPath(tf.?, &pb);
                _ = self.enterDir(p, false, true);
                // the new directory may not be loaded yet: load synchronously
                self.loadNow(self.thisdir());
                self.move(null, &.{ .{ .key = "to", .value = "100" }, .{ .key = "percentage", .value = "true" } }, true);
            } else if (cwd.pointer == 0) {
                break;
            } else {
                self.move(null, &.{.{ .key = "up", .value = "1" }}, true);
            }
        }
    }

    /// Loads a directory on the calling thread (used where ranger's logic
    /// needs the content immediately, e.g. traverse_backwards).
    pub fn loadNow(self: *FM, d: *Directory) void {
        if (d.content_loaded and !d.content_outdated) return;
        const s = self.settingsFor(d.path);
        const l = dirmod.loadListing(self.gpa, d.path, .{ .flat = d.flat, .count_files = s.automatically_count_files }) catch return;
        d.load_gen +%= 1;
        d.loading = false;
        d.adopt(l, self.sortSpec(&s), &s, self.hiddenRe());
        d.sort_dirty = false;
        if (l.pending_counts.len > 0) self.requestCounts(d);
    }

    // ------------------------------------------------------------------
    // marks and visual mode

    pub fn changeMode(self: *FM, mode: Mode) void {
        if (mode == self.mode) return;
        switch (mode) {
            .visual => {
                const cwd = self.thisdir();
                self.visual_pos_start = cwd.pointer;
                self.visual_cycles = 0;
                self.clearPreviousSelection();
                if (cwd.listing) |l| {
                    for (l.entries) |*e| {
                        if (e.marked) {
                            const k = self.gpa.dupe(u8, e.name) catch continue;
                            self.previous_selection.put(self.gpa, k, {}) catch self.gpa.free(k);
                        }
                    }
                }
                self.mode = .visual;
                self.markFiles(false, false, !self.visual_reverse, false, null);
            },
            .normal => {
                self.clearPreviousSelection();
                self.mode = .normal;
            },
        }
    }

    fn clearPreviousSelection(self: *FM) void {
        var it = self.previous_selection.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.previous_selection.clearRetainingCapacity();
    }

    pub fn toggleVisualMode(self: *FM, reverse: bool, narg: ?i64) void {
        if (self.mode == .normal) {
            self.visual_reverse = reverse;
            if (narg) |n| {
                self.markFiles(false, false, !reverse, false, n);
            }
            self.changeMode(.visual);
        } else {
            self.changeMode(.normal);
        }
    }

    /// ranger's mark_files(all, toggle, val, movedown, narg).
    pub fn markFiles(self: *FM, all_in: bool, toggle: bool, val_in: ?bool, movedown_in: ?bool, narg: ?i64) void {
        const cwd = self.thisdir();
        if (!cwd.accessible or !cwd.content_loaded) return;
        var all = all_in;
        const movedown = movedown_in orelse !all;
        if (val_in == null and !toggle) return;
        const val = val_in orelse false;
        var n: i64 = 1;
        if (narg) |q| {
            n = q;
            all = false;
        }
        if (all) {
            if (toggle) cwd.markAll(null) else cwd.markAll(val);
            if (self.mode == .visual) self.changeMode(.normal);
        } else if (n > 0) {
            const start = cwd.pointer;
            const end = @min(start + @as(usize, @intCast(n)), cwd.len());
            var i = start;
            while (i < end) : (i += 1) {
                const e = cwd.at(i);
                cwd.setMark(e, if (toggle) !e.marked else val);
            }
        }
        if (movedown) {
            var nb: [24]u8 = undefined;
            const ns = std.fmt.bufPrint(&nb, "{d}", .{n}) catch "1";
            self.move(null, &.{.{ .key = "down", .value = ns }}, true);
        }
    }

    pub fn markInDirection(self: *FM, val: bool, kw: []const Direction.KV) void {
        const cwd = self.thisdir();
        var dir = Direction.fromKeywords(kw);
        const sel = dir.select(cwd.len(), cwd.pointer, self.ui.rows(), null, 0);
        cwd.setPointer(sel.pos);
        for (sel.start..sel.end) |i| cwd.setMark(cwd.at(i), val);
    }

    // ------------------------------------------------------------------
    // selection helpers

    pub const PathList = struct {
        arena: std.heap.ArenaAllocator,
        list: std.ArrayList([]const u8) = .empty,

        pub fn items(p: *const PathList) []const []const u8 {
            return p.list.items;
        }

        pub fn deinit(p: *PathList, gpa: Allocator) void {
            _ = gpa;
            p.arena.deinit();
        }
    };

    /// Full paths of the selection (marked files or the current one).
    pub fn selectionPaths(self: *FM, use_marks: bool) !PathList {
        var out: PathList = .{ .arena = .init(self.gpa) };
        const a = out.arena.allocator();
        const cwd = self.thisdir();
        if (!cwd.content_loaded) return out;
        if (use_marks) {
            const sel = try cwd.selection(self.gpa);
            defer self.gpa.free(sel);
            for (sel) |e| try out.list.append(a, try util.join(a, cwd.path, e.name));
        } else if (cwd.current()) |e| {
            try out.list.append(a, try util.join(a, cwd.path, e.name));
        }
        return out;
    }

    // ------------------------------------------------------------------
    // copy / cut / paste / delete

    pub const BufferMode = enum { set, add, remove, toggle };

    pub fn copy(self: *FM, mode: BufferMode, narg: ?f64, dirarg: ?[]const Direction.KV) void {
        const cwd = self.thisdir();
        if (!cwd.content_loaded) return;
        var selected: std.ArrayList([]u8) = .empty;
        defer {
            for (selected.items) |s| self.gpa.free(s);
            selected.deinit(self.gpa);
        }
        if (narg == null and dirarg == null) {
            const sel = cwd.selection(self.gpa) catch return;
            defer self.gpa.free(sel);
            for (sel) |e| selected.append(self.gpa, util.join(self.gpa, cwd.path, e.name) catch continue) catch {};
        } else {
            var dir: Direction = .{};
            var offset: usize = 0;
            if (dirarg == null) {
                dir.down_v = 1;
            } else {
                dir = Direction.fromKeywords(dirarg.?);
                offset = 1;
            }
            const sel = dir.select(cwd.len(), cwd.pointer, self.ui.rows(), narg, offset);
            cwd.setPointer(sel.pos);
            for (sel.start..sel.end) |i| {
                selected.append(self.gpa, util.join(self.gpa, cwd.path, cwd.at(i).name) catch continue) catch {};
            }
        }
        switch (mode) {
            .set => {
                self.clearCopyBuffer();
                for (selected.items) |p| self.bufferAdd(p);
            },
            .add => for (selected.items) |p| self.bufferAdd(p),
            .remove => for (selected.items) |p| self.bufferRemove(p),
            .toggle => for (selected.items) |p| {
                if (self.copy_buffer.contains(p)) self.bufferRemove(p) else self.bufferAdd(p);
            },
        }
        self.do_cut = false;
    }

    pub fn cut(self: *FM, mode: BufferMode, narg: ?f64, dirarg: ?[]const Direction.KV) void {
        self.copy(mode, narg, dirarg);
        self.do_cut = true;
    }

    pub fn uncut(self: *FM) void {
        self.clearCopyBuffer();
        self.do_cut = false;
    }

    pub fn bufferAdd(self: *FM, path: []const u8) void {
        if (self.copy_buffer.contains(path)) return;
        const k = self.gpa.dupe(u8, path) catch return;
        self.copy_buffer.put(self.gpa, k, {}) catch self.gpa.free(k);
    }

    fn bufferRemove(self: *FM, path: []const u8) void {
        if (self.copy_buffer.fetchOrderedRemove(path)) |kv| self.gpa.free(kv.key);
    }

    pub fn clearCopyBuffer(self: *FM) void {
        for (self.copy_buffer.keys()) |k| self.gpa.free(k);
        self.copy_buffer.clearRetainingCapacity();
    }

    /// ranger's paste. With `keep_ext`, conflicting names become
    /// `name_.ext`, `name_0.ext`, ... (paste_ext) instead of `name.ext_`.
    pub fn pasteEx(self: *FM, overwrite: bool, append: bool, dest_in: ?[]const u8, keep_ext: bool) void {
        const dest = dest_in orelse self.thistab().path;
        if (!sys.isDir(dest)) {
            self.notifyBad("Failed to paste. The destination is invalid.", .{});
            return;
        }
        if (self.copy_buffer.count() > 0) {
            const kind: fileops.Kind = if (self.do_cut) .move else .copy;
            const t = fileops.Task.create(self.gpa, kind, self.copy_buffer.keys(), dest, overwrite) catch return;
            t.keep_ext = keep_ext;
            if (self.do_cut) self.clearCopyBuffer();
            self.runner.add(t, append);
        }
        self.do_cut = false;
    }

    pub fn pasteLinks(self: *FM, kind: fileops.Kind) void {
        if (self.copy_buffer.count() == 0) return;
        const t = fileops.Task.create(self.gpa, kind, self.copy_buffer.keys(), self.thistab().path, false) catch return;
        self.runner.add(t, true);
    }

    /// Deletes files in the background (ranger deletes synchronously).
    pub fn delete(self: *FM, paths: []const []const u8) void {
        if (paths.len == 0) return;
        for (paths) |p| {
            self.tags.removeTree(p);
            self.bufferRemove(p);
        }
        const t = fileops.Task.create(self.gpa, .delete, paths, "", false) catch return;
        self.runner.add(t, false);
    }

    pub fn trash(self: *FM, paths: []const []const u8) void {
        if (paths.len == 0) return;
        for (paths) |p| {
            self.tags.removeTree(p);
            self.bufferRemove(p);
        }
        const t = fileops.Task.create(self.gpa, .trash, paths, "", false) catch return;
        // DeletionDate in local time
        const c = self.zone.local(sys.realtime());
        _ = timefmt.strftime(&t.date, "%Y-%m-%dT%H:%M:%S", c);
        var hb: [sys.PATH_MAX]u8 = undefined;
        const xdg = self.env.get("XDG_DATA_HOME");
        const home_trash = if (xdg != null and xdg.?.len > 0)
            std.fmt.bufPrint(&hb, "{s}/Trash", .{xdg.?}) catch ""
        else
            std.fmt.bufPrint(&hb, "{s}/.local/share/Trash", .{self.home}) catch "";
        t.home_trash = self.gpa.dupe(u8, home_trash) catch &.{};
        self.runner.add(t, false);
    }

    /// Called when the runner reports finished tasks.
    pub fn onTasksFinished(self: *FM) void {
        var done: std.ArrayList(*fileops.Task) = .empty;
        defer done.deinit(self.gpa);
        self.runner.takeFinished(&done);
        for (done.items) |t| {
            defer t.destroy();
            // tags follow moved files
            for (t.moves.items) |m| self.tags.updatePath(m.old, m.new);
            if (t.moves.items.len > 0) self.tags.save();
            for (t.errors.items) |e| self.notifyBad("{s}", .{e});
            if (t.state.load(.acquire) == .cancelled) self.notify("Aborted: {s}", .{t.description});
            // refresh the affected directories
            if (t.dest.len > 0) self.markOutdated(t.dest);
            for (t.srcs) |s| self.markOutdated(util.dirname(s));
        }
    }

    /// ranger's FM.mkdir: os.makedirs(join(thisdir, name)).
    pub fn mkdir(self: *FM, name: []const u8) void {
        const p = if (name.len > 0 and name[0] == '/')
            self.gpa.dupe(u8, name) catch return
        else
            util.join(self.gpa, self.thisdir().path, name) catch return;
        defer self.gpa.free(p);
        if (sys.lstat(p)) |_| {
            self.notifyBad("File exists: '{s}'", .{p});
            return;
        } else |_| {}
        sys.mkdirAll(p, 0o777) catch |e| {
            self.notifyBad("{s}: '{s}'", .{ sys.describe(e), p });
            return;
        };
        self.markOutdated(util.dirname(p));
    }

    /// Renames `src` to `dest` (relative to the current directory). Returns
    /// false on failure.
    pub fn rename(self: *FM, src: []const u8, dest: []const u8) bool {
        const s = util.resolve(self.gpa, self.thistab().path, src) catch return false;
        defer self.gpa.free(s);
        const d = util.resolve(self.gpa, self.thistab().path, dest) catch return false;
        defer self.gpa.free(d);
        if (std.mem.eql(u8, s, d)) return false;
        // ranger: os.makedirs(dirname(dest)) then os.renames
        const dd = util.dirname(d);
        if (dd.len > 0 and !sys.isDir(dd)) sys.mkdirAll(dd, 0o777) catch {};
        sys.rename(s, d) catch |e| {
            self.notifyBad("Failed to rename: {s}", .{sys.describe(e)});
            return false;
        };
        self.tags.updatePath(s, d);
        self.tags.save();
        if (self.copy_buffer.contains(s)) {
            self.bufferRemove(s);
            self.bufferAdd(d);
        }
        self.markOutdated(util.dirname(s));
        self.markOutdated(dd);
        return true;
    }

    // ------------------------------------------------------------------
    // tags and bookmarks

    pub fn tagToggle(self: *FM, tag: ?u8, paths_in: ?[]const []const u8, value: ?bool, movedown_in: ?bool) void {
        const t = tag orelse persist.DEFAULT_TAG;
        var owned: ?PathList = null;
        defer if (owned) |*o| o.deinit(self.gpa);
        const paths = paths_in orelse blk: {
            owned = self.selectionPaths(true) catch return;
            break :blk owned.?.items();
        };
        if (value) |v| {
            for (paths) |p| {
                if (v) self.tags.add(p, t) else self.tags.remove(p);
            }
        } else {
            self.tags.toggle(paths, t);
        }
        self.tags.save();
        const movedown = movedown_in orelse (paths.len == 1);
        if (movedown) self.move(null, &.{.{ .key = "down", .value = "1" }}, true);
    }

    pub fn enterBookmark(self: *FM, key: u21) void {
        self.bookmarks.updateIfOutdated();
        const dest = self.bookmarks.get(key) orelse return;
        if (std.mem.eql(u8, dest, self.thistab().path)) return;
        const d = self.gpa.dupe(u8, dest) catch return;
        defer self.gpa.free(d);
        const old = self.gpa.dupe(u8, self.thistab().path) catch return;
        defer self.gpa.free(old);
        if (self.enterDir(d, false, true)) self.bookmarks.set('\'', old);
    }

    pub fn setBookmark(self: *FM, key: u21, val: ?[]const u8) void {
        self.bookmarks.updateIfOutdated();
        self.bookmarks.set(key, val orelse self.thistab().path);
        self.bookmarks.save();
    }

    pub fn unsetBookmark(self: *FM, key: u21) void {
        self.bookmarks.updateIfOutdated();
        self.bookmarks.unset(key);
        self.bookmarks.save();
    }

    // ------------------------------------------------------------------
    // searching

    /// ranger's search_file: remembers the text (a case-insensitive regex
    /// unless `use_regex` is false) and jumps to the next match.
    pub fn searchFile(self: *FM, text: []const u8, offset: isize, use_regex: bool) bool {
        if (use_regex) {
            const re = regex.Regex.compile(self.gpa, text, true) catch return false;
            self.thistab().setLastSearch(self.gpa, .{ .re = re });
        } else {
            const t = self.gpa.dupe(u8, text) catch return false;
            self.thistab().setLastSearch(self.gpa, .{ .text = t });
        }
        _ = self.searchNext("search", offset, true);
        return true;
    }

    const search_orders = [_][]const u8{ "search", "tag", "size", "mimetype", "ctime", "mtime", "atime" };

    /// ranger's set_search_method (the direction is not stored).
    pub fn setSearchMethod(self: *FM, order: []const u8, forward: bool) void {
        _ = forward;
        for (search_orders) |k| {
            if (std.mem.eql(u8, k, order)) {
                self.search_method = k;
                return;
            }
        }
    }

    /// ranger's search_next: `search` and `tag` look for the next matching
    /// entry; the other orders cycle through the entries sorted by a key.
    pub fn searchNext(self: *FM, order_in: ?[]const u8, offset: isize, forward: bool) bool {
        var order = self.search_method;
        if (order_in) |o| {
            self.setSearchMethod(o, forward);
            order = o;
        }
        const cwd = self.thisdir();
        const is_search = std.mem.eql(u8, order, "search");
        if (is_search or std.mem.eql(u8, order, "tag")) {
            const ls: ?*const LastSearch = if (self.thistab().last_search) |*x| x else null;
            if (is_search and ls == null) return false;
            if (!cwd.content_loaded) return false;
            const n: isize = @intCast(cwd.len());
            var x: isize = 0;
            while (x < n - 1) : (x += 1) {
                const step = x + offset;
                const p: isize = @intCast(cwd.pointer);
                const idx: usize = @intCast(@mod(if (forward) p + step else p - step, n));
                const e = cwd.at(idx);
                const hit = if (is_search) ls.?.matches(e.basename()) else blk: {
                    var pb: [sys.PATH_MAX]u8 = undefined;
                    var rb: [sys.PATH_MAX]u8 = undefined;
                    const full = cwd.entryPath(e, &pb);
                    const real = if (e.is_link) (sys.realpath(full, &rb) catch full) else full;
                    break :blk self.tags.get(real) != null;
                };
                if (hit) {
                    cwd.setPointer(idx);
                    return true;
                }
            }
            return false;
        }
        const Key = enum { size, mimetype, ctime, mtime, atime };
        const key = std.meta.stringToEnum(Key, order) orelse return false;
        if (!cwd.content_loaded) return false;
        if (order_in != null or cwd.cycle_list.items.len == 0) {
            // a list sorted (stable) by the key; the first entry is selected
            cwd.cycle_list.clearRetainingCapacity();
            const files = cwd.files.items;
            cwd.cycle_list.appendSlice(self.gpa, files) catch return false;
            const Ctx = struct {
                d: *Directory,
                key: Key,
                fn val(c: @This(), i: u32) i128 {
                    const e = &c.d.listing.?.entries[i];
                    return switch (c.key) {
                        .size => -@as(i128, e.size()),
                        .ctime => -@as(i128, if (e.stat_ok) e.st.ctime else 0),
                        .mtime => -@as(i128, if (e.stat_ok) e.st.mtime else 0),
                        .atime => -@as(i128, if (e.stat_ok) e.st.atime else 0),
                        .mimetype => 0,
                    };
                }
                fn lt(c: @This(), a: u32, b: u32) bool {
                    if (c.key == .mimetype) {
                        const ea = &c.d.listing.?.entries[a];
                        const eb = &c.d.listing.?.entries[b];
                        const ma = mime.guessFromName(ea.name) orelse "";
                        const mb = mime.guessFromName(eb.name) orelse "";
                        return std.mem.order(u8, ma, mb) == .lt;
                    }
                    return c.val(a) < c.val(b);
                }
            };
            std.mem.sort(u32, cwd.cycle_list.items, Ctx{ .d = cwd, .key = key }, Ctx.lt);
            cwd.cycle_pos = 0;
        } else {
            const len = cwd.cycle_list.items.len;
            cwd.cycle_pos = if (forward) (cwd.cycle_pos + 1) % len else (cwd.cycle_pos + len - 1) % len;
        }
        if (cwd.cycle_list.items.len == 0) return false;
        const target = cwd.cycle_list.items[cwd.cycle_pos];
        if (std.mem.findScalar(u32, cwd.files.items, target)) |pos| cwd.setPointer(pos);
        return false;
    }

    // ------------------------------------------------------------------
    // console / pager helpers

    /// ranger's open_console (visual mode ends first).
    pub fn openConsole(self: *FM, string: []const u8, prompt: ?[]const u8, position: ?usize) void {
        self.changeMode(.normal);
        self.clearMessage();
        self.console.open(string, prompt, position);
    }

    pub fn displayFile(self: *FM) void {
        const e = self.thisfile() orelse return;
        if (e.is_dir) return;
        var pb: [sys.PATH_MAX]u8 = undefined;
        const p = self.thisdir().entryPath(e, &pb);
        self.ui.openPagerFile(self, p);
    }

    // ------------------------------------------------------------------
    // running programs

    pub const ExecResult = enum { ok, ask, failed };

    pub const ExecOpts = struct {
        mode: usize = 0,
        label: ?[]const u8 = null,
        flags: []const u8 = "",
        files_are_this: bool = false,
    };

    /// ranger's execute_file: opens files with rifle.
    pub fn executeFile(self: *FM, files_in: []const []const u8, opts: ExecOpts) ExecResult {
        if (opts.mode == 0 and opts.label == null) {
            if (self.args.choosefile != null or self.args.choosefiles != null) {
                self.writeChooseFiles();
                self.running = false;
                return .ok;
            }
        }
        var files = files_in;
        var one: [1][]const u8 = undefined;
        var pb: [sys.PATH_MAX]u8 = undefined;
        const sq = rifle_mod.squashFlags(self.gpa, opts.flags) catch return .failed;
        defer self.gpa.free(sq);
        if (std.mem.findScalar(u8, sq, 'c') != null) {
            one[0] = self.thisfilePath(&pb) orelse return .failed;
            files = &one;
        }
        if (files.len == 0) return .failed;

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const matches = self.rifle.list(a, files, null, false) catch return .failed;
        var found_any = false;
        var command: ?[]u8 = null;
        var flags: []u8 = &.{};
        for (matches) |m| {
            const hit = if (opts.label) |l| (m.label != null and std.mem.eql(u8, l, m.label.?)) else m.number == opts.mode;
            if (!hit) {
                found_any = true;
                continue;
            }
            const cmd = self.imageViewerHook(a, m.command);
            if (std.mem.eql(u8, cmd, rifle_mod.ASK_COMMAND)) return .ask;
            command = rifle_mod.buildCommand(a, files, cmd) catch return .failed;
            const all = std.mem.concat(a, u8, &.{ opts.flags, m.flags }) catch return .failed;
            flags = rifle_mod.squashFlags(a, all) catch return .failed;
            break;
        }
        if (command == null) {
            if (opts.label) |l| {
                if (self.rifle.hasExecutable(l)) {
                    const cmd = std.fmt.allocPrint(a, "{s} \"$@\"", .{l}) catch return .failed;
                    command = rifle_mod.buildCommand(a, files, cmd) catch return .failed;
                    flags = rifle_mod.squashFlags(a, opts.flags) catch return .failed;
                }
            }
        }
        const c = command orelse {
            if (found_any) {
                if (opts.label) |l| self.notifyBad("Label '{s}' is undefined", .{l}) else self.notifyBad("Method number {d} is undefined.", .{opts.mode});
            } else self.notifyBad("No action found.", .{});
            return .failed;
        };
        if (self.env.get("PAGER") == null) self.env.put("PAGER", "less") catch {};
        if (self.env.get("EDITOR") == null) self.env.put("EDITOR", self.env.get("VISUAL") orelse "vim") catch {};
        self.runRifleCommand(c, flags);
        return .ok;
    }

    /// ranger's sxiv/feh/imv/pqiv hook: open all images of the directory,
    /// starting at the current one.
    fn imageViewerHook(self: *FM, a: Allocator, command: []const u8) []const u8 {
        if (!self.cfg.eff.open_all_images) return command;
        const cwd = self.thisdir();
        if (cwd.marked_count > 0) return command;
        const viewers = [_][]const u8{ "feh ", "sxiv ", "nsxiv ", "imv ", "pqiv " };
        var which: ?[]const u8 = null;
        for (viewers) |v| {
            if (std.mem.startsWith(u8, command, v)) which = v;
        }
        const v = which orelse return command;
        if (std.mem.find(u8, command, "$@") == null) return command;
        const tf = cwd.current() orelse return command;
        var images: std.ArrayList([]const u8) = .empty;
        var cur_index: ?usize = null;
        for (0..cwd.len()) |i| {
            const e = cwd.at(i);
            if (!e.mime.image) continue;
            if (std.mem.findScalar(u8, e.name, 0) != null) continue;
            if (e == tf) cur_index = images.items.len;
            images.append(a, e.name) catch return command;
        }
        const ci = cur_index orelse return command;
        var quoted: std.ArrayList(u8) = .empty;
        for (images.items, 0..) |img, i| {
            if (i > 0) quoted.append(a, ' ') catch return command;
            util.shellQuote(a, &quoted, img) catch return command;
        }
        var new_cmd: []const u8 = command;
        if (std.mem.eql(u8, v, "sxiv ") or std.mem.eql(u8, v, "nsxiv ")) {
            const pos = std.mem.find(u8, command, "sxiv ").?;
            new_cmd = std.fmt.allocPrint(a, "{s}sxiv -n {d} {s}", .{ command[0..pos], ci + 1, command[pos + 5 ..] }) catch return command;
        } else if (std.mem.eql(u8, v, "feh ")) {
            var q: std.ArrayList(u8) = .empty;
            util.shellQuote(a, &q, tf.name) catch return command;
            new_cmd = std.fmt.allocPrint(a, "feh --start-at {s} {s}", .{ q.items, command[4..] }) catch return command;
        } else if (std.mem.eql(u8, v, "imv ")) {
            new_cmd = std.fmt.allocPrint(a, "imv -n {d} {s}", .{ ci + 1, command[4..] }) catch return command;
        } else if (std.mem.eql(u8, v, "pqiv ")) {
            new_cmd = std.fmt.allocPrint(a, "pqiv --action \"goto_file_byindex({d})\" {s}", .{ ci, command[5..] }) catch return command;
        }
        return std.fmt.allocPrint(a, "set -- {s}; {s}", .{ quoted.items, new_cmd }) catch command;
    }

    fn runRifleCommand(self: *FM, command: []const u8, flags: []const u8) void {
        const has = struct {
            fn f(fl: []const u8, c: u8) bool {
                return std.mem.findScalar(u8, fl, c) != null;
            }
        }.f;
        var argv_buf: [8][]const u8 = undefined;
        var argc: usize = 0;
        if (has(flags, 'r')) {
            for ([_][]const u8{ "sudo", "-E", "su", "root", "-mc" }) |s| {
                argv_buf[argc] = s;
                argc += 1;
            }
        } else {
            argv_buf[0] = "/bin/sh";
            argv_buf[1] = "-c";
            argc = 2;
        }
        argv_buf[argc] = command;
        argc += 1;
        var full: [12][]const u8 = undefined;
        var fc: usize = 0;
        if (has(flags, 't')) {
            if (self.env.get("DISPLAY") == null and self.env.get("WAYLAND_DISPLAY") == null) {
                self.notifyBad("Can not run with 't' flag, no display found!", .{});
                return;
            }
            const tc = rifle_mod.terminalCommand(&self.rifle) orelse {
                self.notifyBad("Can not determine terminal command. Please set $TERMCMD.", .{});
                return;
            };
            self.env.put("TERMCMD", tc.term) catch {};
            full[0] = tc.term;
            full[1] = tc.flag;
            fc = 2;
        }
        for (argv_buf[0..argc]) |s| {
            full[fc] = s;
            fc += 1;
        }
        const detach = has(flags, 'f') or has(flags, 't');
        if (detach) {
            _ = self.spawnEx(full[0..fc], .{ .detach = true });
        } else {
            const code = self.spawnEx(full[0..fc], .{ .toggle_ui = true });
            if (code) |c| {
                if (c != 0) self.notifyBad("Command '{s}' returned non-zero exit status {d}.", .{ command, c });
            }
        }
    }

    pub const ShellFlags = struct {
        f: bool = false,
        c: bool = false,
        r: bool = false,
        t: bool = false,
        w: bool = false,
        p: bool = false,
        s: bool = false,

        pub fn parse(fl: []const u8) ShellFlags {
            var out: ShellFlags = .{};
            for (fl) |ch| switch (ch) {
                'f' => out.f = true,
                'c' => out.c = true,
                'r' => out.r = true,
                't' => out.t = true,
                'w' => out.w = true,
                'p' => out.p = true,
                's' => out.s = true,
                else => {},
            };
            // uppercase letters negate
            for (fl) |ch| switch (ch) {
                'F' => out.f = false,
                'C' => out.c = false,
                'R' => out.r = false,
                'T' => out.t = false,
                'W' => out.w = false,
                'P' => out.p = false,
                'S' => out.s = false,
                else => {},
            };
            return out;
        }
    };

    /// ranger's Runner for `shell` commands (string actions run by $SHELL).
    pub fn runShell(self: *FM, action: []const u8, fl: ShellFlags) void {
        var shell: []const u8 = self.env.get("SHELL") orelse "/bin/sh";
        if (std.mem.find(u8, shell, "fish") != null or shell.len == 0) shell = "/bin/sh";
        self.runArgv(&.{ shell, "-c", action }, fl, action);
    }

    /// ranger's Runner with flags (f: fork, w: wait for enter, p: output to
    /// the pager, s: silent, r: sudo, t: new terminal) for an argv.
    pub fn runArgv(self: *FM, core: []const []const u8, fl: ShellFlags, title: []const u8) void {
        if (core.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var toggle_ui = true;
        var wait = true;
        if (fl.p) {
            toggle_ui = false;
            wait = false;
        }
        if (fl.s) toggle_ui = false;
        if (fl.f) {
            toggle_ui = false;
            wait = false;
        }
        const wait_for_enter = fl.w and !fl.p and wait;
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(a, core) catch return;
        if (fl.r) {
            if (!self.rifle.hasExecutable("sudo")) {
                self.notifyBad("Can not run with 'r' flag, sudo is not installed!", .{});
                return;
            }
            const pre: []const []const u8 = if (fl.f) &.{ "sudo", "-b" } else &.{"sudo"};
            argv.insertSlice(a, 0, pre) catch return;
            toggle_ui = true;
            wait = true;
        }
        if (fl.t) {
            if (self.env.get("DISPLAY") == null and self.env.get("WAYLAND_DISPLAY") == null) {
                self.notifyBad("Can not run with 't' flag, no display found!", .{});
                return;
            }
            const tc = rifle_mod.terminalCommand(&self.rifle) orelse {
                self.notifyBad("Can not determine terminal command. Please set $TERMCMD.", .{});
                return;
            };
            argv.insertSlice(a, 0, &.{ tc.term, "-e" }) catch return;
            toggle_ui = false;
            wait = false;
        }
        if (fl.p) {
            self.spawnCapture(argv.items, title);
            return;
        }
        if (fl.f and !fl.r) {
            _ = self.spawnEx(argv.items, .{ .detach = true, .devnull = fl.s });
            return;
        }
        _ = self.spawnEx(argv.items, .{ .toggle_ui = toggle_ui, .wait = wait, .devnull = fl.s, .press_enter = wait_for_enter });
    }

    /// Runs a program with `input` on its stdin (clipboard tools for
    /// yank). True if it exited with status 0.
    pub fn pipeTo(self: *FM, argv: []const []const u8, input: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const cargv = buildArgv(a, argv) catch return false;
        const envp = self.buildEnvp(a) catch return false;
        var path_buf: [sys.PATH_MAX]u8 = undefined;
        const exe = resolveExecutable(self.env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin", argv[0], &path_buf) orelse return false;
        const fds = sys.pipe() catch return false;
        const pid = sys.fork() catch {
            sys.close(fds[0]);
            sys.close(fds[1]);
            return false;
        };
        if (pid == 0) {
            childSetup(true);
            sys.dup2(fds[0], 0) catch {};
            sys.close(fds[0]);
            sys.close(fds[1]);
            sys.execve(exe, cargv, envp) catch {};
            sys.exit(127);
        }
        sys.close(fds[0]);
        sys.writeAll(fds[1], input) catch {};
        sys.close(fds[1]);
        while (true) {
            const r = sys.waitpid(pid, 0) catch |e| {
                if (e == error.Interrupted) continue;
                return false;
            };
            return r.exited() and r.exitCode() == 0;
        }
    }

    pub const SpawnOpts = struct {
        toggle_ui: bool = false,
        wait: bool = true,
        detach: bool = false,
        devnull: bool = false,
        press_enter: bool = false,
    };

    /// Builds a NUL-terminated argv/envp (before forking: the child must not
    /// allocate) and runs the program.
    pub fn spawnEx(self: *FM, argv: []const []const u8, opts: SpawnOpts) ?u8 {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const cargv = buildArgv(a, argv) catch return null;
        const envp = self.buildEnvp(a) catch return null;
        var path_buf: [sys.PATH_MAX]u8 = undefined;
        const exe = resolveExecutable(self.env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin", argv[0], &path_buf) orelse {
            self.notifyBad("Failed to run: {s}: command not found", .{argv[0]});
            return null;
        };

        if (opts.detach) {
            const pid = sys.fork() catch return null;
            if (pid == 0) {
                sys.setsid();
                const pid2 = sys.fork() catch sys.exit(1);
                if (pid2 == 0) {
                    childSetup(true);
                    sys.execve(exe, cargv, envp) catch {};
                    sys.exit(127);
                }
                sys.exit(0);
            }
            _ = sys.waitpid(pid, 0) catch {};
            return 0;
        }

        if (opts.toggle_ui) self.ui.suspendTerminal();
        defer if (opts.toggle_ui) self.ui.resumeTerminal();
        // the parent ignores job-control interrupts while the child runs
        signals.ignoreInterrupts();
        defer signals.restoreInterrupts();
        const pid = sys.fork() catch return null;
        if (pid == 0) {
            childSetup(opts.devnull);
            sys.execve(exe, cargv, envp) catch {};
            const msg = "zranger: exec failed\n";
            _ = sys.write(2, msg) catch {};
            sys.exit(127);
        }
        if (!opts.wait) {
            self.zombies.append(self.gpa, .{ .pid = pid }) catch {};
            return null;
        }
        var code: ?u8 = null;
        while (true) {
            const r = sys.waitpid(pid, 0) catch |e| {
                if (e == error.Interrupted) continue;
                break;
            };
            if (r.exited()) code = r.exitCode() else if (r.signaled()) code = 128;
            break;
        }
        if (opts.press_enter) {
            sys.writeAll(1, "Press ENTER to continue") catch {};
            var b: [1]u8 = undefined;
            while (true) {
                const n = sys.read(0, &b) catch break;
                if (n == 0 or b[0] == '\n' or b[0] == '\r') break;
            }
        }
        return code;
    }

    const CaptureJob = struct {
        job: loader.Job,
        gpa: Allocator,
        fd: sys.fd_t,
        pid: sys.pid_t,
        title: []u8,
        out: std.ArrayList(u8) = .empty,
        status: ?u8 = null,

        fn run(j: *loader.Job) void {
            const self: *CaptureJob = @fieldParentPtr("job", j);
            var buf: [65536]u8 = undefined;
            while (true) {
                const n = sys.read(self.fd, &buf) catch |e| {
                    if (e == error.Interrupted) continue;
                    break;
                };
                if (n == 0) break;
                if (self.out.items.len < 64 << 20) self.out.appendSlice(self.gpa, buf[0..n]) catch break;
            }
            sys.close(self.fd);
            self.fd = -1;
            if (sys.waitpid(self.pid, 0)) |r| {
                if (r.exited()) self.status = r.exitCode();
            } else |_| {}
        }

        fn finish(j: *loader.Job, ctx: *anyopaque) void {
            const self: *CaptureJob = @fieldParentPtr("job", j);
            const fm: *FM = @ptrCast(@alignCast(ctx));
            if (self.fd >= 0) sys.close(self.fd);
            fm.ui.openPagerText(fm, self.title, self.out.items, true);
            self.out.deinit(self.gpa);
            self.gpa.free(self.title);
            self.gpa.destroy(self);
        }
    };

    /// The `p` flag: output goes to the built-in pager (ranger pipes it to less).
    pub fn spawnCapture(self: *FM, argv: []const []const u8, title: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const cargv = buildArgv(a, argv) catch return;
        const envp = self.buildEnvp(a) catch return;
        var path_buf: [sys.PATH_MAX]u8 = undefined;
        const exe = resolveExecutable(self.env.get("PATH") orelse "/usr/bin:/bin", argv[0], &path_buf) orelse {
            self.notifyBad("Failed to run: {s}", .{argv[0]});
            return;
        };
        const fds = sys.pipe() catch return;
        const pid = sys.fork() catch {
            sys.close(fds[0]);
            sys.close(fds[1]);
            return;
        };
        if (pid == 0) {
            sys.close(fds[0]);
            sys.dup2(fds[1], 1) catch {};
            sys.dup2(fds[1], 2) catch {};
            sys.close(fds[1]);
            const nul = sys.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0) catch -1;
            if (nul >= 0) sys.dup2(nul, 0) catch {};
            childSetup(false);
            sys.execve(exe, cargv, envp) catch {};
            sys.exit(127);
        }
        sys.close(fds[1]);
        const job = self.gpa.create(CaptureJob) catch return;
        job.* = .{
            .job = .{ .run = CaptureJob.run, .finish = CaptureJob.finish },
            .gpa = self.gpa,
            .fd = fds[0],
            .pid = pid,
            .title = self.gpa.dupe(u8, title) catch @constCast(""),
        };
        self.pool.submit(&job.job, .normal);
    }

    fn buildEnvp(self: *FM, a: Allocator) ![*:null]const ?[*:0]const u8 {
        const keys_ = self.env.keys();
        const vals = self.env.values();
        const envp = try a.allocSentinel(?[*:0]const u8, keys_.len, null);
        for (keys_, vals, 0..) |k, v, i| {
            envp[i] = (try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ k, v }, 0)).ptr;
        }
        return envp;
    }

    pub fn writeChooseFiles(self: *FM) void {
        var pb: [sys.PATH_MAX]u8 = undefined;
        if (self.args.choosefile) |cf| {
            if (self.thisfilePath(&pb)) |p| sys.writeFile(cf, p) catch {};
        }
        if (self.args.choosefiles) |cf| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.gpa);
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(self.gpa);
            var tmp = std.heap.ArenaAllocator.init(self.gpa);
            defer tmp.deinit();
            // marked files of every directory in the tab history, then the selection
            for (self.thistab().history.items.items) |hp| {
                const d = self.dirs.get(hp) orelse continue;
                const l = d.listing orelse continue;
                for (l.entries) |*e| {
                    if (!e.marked) continue;
                    const full = util.join(tmp.allocator(), d.path, e.name) catch continue;
                    if (seen.contains(full)) continue;
                    seen.put(self.gpa, full, {}) catch {};
                    out.appendSlice(self.gpa, full) catch {};
                    out.append(self.gpa, '\n') catch {};
                }
            }
            var sel = self.selectionPaths(true) catch return;
            defer sel.deinit(self.gpa);
            for (sel.items()) |p| {
                if (seen.contains(p)) continue;
                out.appendSlice(self.gpa, p) catch {};
                out.append(self.gpa, '\n') catch {};
            }
            sys.writeFile(cf, out.items) catch {};
        }
    }

    /// Final bookkeeping before exiting (ranger's loop `finally` block).
    pub fn shutdown(self: *FM) void {
        if (self.args.choosedir) |cd_file| sys.writeFile(cd_file, self.thistab().path) catch {};
        self.bookmarks.set('\'', self.thistab().path);
        self.bookmarks.save();
        if (!self.args.clean and self.cfg.eff.save_tabs_on_exit and self.tabs.count() > 1) {
            var pb: [sys.PATH_MAX]u8 = undefined;
            const p = self.dataPath(&pb, "tabs");
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.gpa);
            const old = sys.readFile(self.gpa, p, 1 << 20) catch &.{};
            defer if (old.len > 0) self.gpa.free(old);
            out.appendSlice(self.gpa, old) catch {};
            for (self.tabs.values(), 0..) |t, i| {
                if (i > 0) out.append(self.gpa, 0) catch {};
                out.appendSlice(self.gpa, t.path) catch {};
            }
            out.appendSlice(self.gpa, "\x00\x00") catch {};
            sys.writeFile(p, out.items) catch {};
        }
        if (!self.args.clean and self.cfg.eff.save_console_history) {
            commands.saveConsoleHistory(self);
        }
    }

    pub fn exit(self: *FM) void {
        self.running = false;
    }

    /// ranger's reset: drops every directory object and preview, reloads
    /// the current directory, the metadata and rifle.conf.
    pub fn reset(self: *FM) void {
        const old = self.gpa.dupe(u8, self.thistab().path) catch return;
        defer self.gpa.free(old);
        self.previews.clear();
        self.garbageCollect(-1);
        _ = self.enterDir(old, false, true);
        self.changeMode(.normal);
        self.cmds.meta.reset(self.gpa);
        commands.reloadRifle(self);
        self.tags.sync();
    }

    /// Applies the filters of `d` right away (quick commands such as scout
    /// need the result before the next draw).
    pub fn refilterNow(self: *FM, d: *Directory) void {
        if (!d.content_loaded) return;
        const s = self.settingsFor(d.path);
        d.refilter(&s, self.hiddenRe());
    }

    pub fn reloadCwd(self: *FM) void {
        const d = self.thisdir();
        d.content_outdated = true;
        d.loading = false;
        self.requestLoad(d, .high);
    }

    pub fn abort(self: *FM) void {
        var list: std.ArrayList(*fileops.Task) = .empty;
        defer list.deinit(self.gpa);
        self.runner.snapshot(&list);
        if (list.items.len == 0) {
            self.notify("Type Q or :quit<Enter> to exit ranger", .{});
            return;
        }
        self.notify("Aborting: {s}", .{list.items[0].description});
        self.runner.remove(0);
    }

    /// Computes cumulative sizes of the selected directories in the background.
    pub fn getCumulativeSize(self: *FM) void {
        var sel = self.selectionPaths(true) catch return;
        defer sel.deinit(self.gpa);
        for (sel.items()) |p| {
            if (!sys.isDir(p)) continue;
            const job = self.gpa.create(SizeJob) catch return;
            job.* = .{
                .job = .{ .run = SizeJob.run, .finish = SizeJob.finish },
                .gpa = self.gpa,
                .path = self.gpa.dupe(u8, p) catch return,
            };
            self.pool.submit(&job.job, .normal);
        }
    }

    const SizeJob = struct {
        job: loader.Job,
        gpa: Allocator,
        path: []u8,
        size: u64 = 0,

        fn run(j: *loader.Job) void {
            const self: *SizeJob = @fieldParentPtr("job", j);
            self.size = fileops.treeSize(self.path);
        }

        fn finish(j: *loader.Job, ctx: *anyopaque) void {
            const self: *SizeJob = @fieldParentPtr("job", j);
            const fm: *FM = @ptrCast(@alignCast(ctx));
            if (j.ran) {
                if (fm.cumulative.getPtr(self.path)) |v| {
                    v.* = self.size;
                    self.gpa.free(self.path);
                } else {
                    fm.cumulative.put(fm.gpa, self.path, self.size) catch self.gpa.free(self.path);
                }
            } else self.gpa.free(self.path);
            self.gpa.destroy(self);
        }
    };
};

/// Iterates over the directories from "/" to `path` (ranger's pathway).
pub const PathwayIter = struct {
    path: []const u8,
    pos: usize = 0,
    done: bool = false,

    pub fn next(it: *PathwayIter) ?[]const u8 {
        if (it.done) return null;
        if (it.pos == 0) {
            it.pos = 1;
            if (it.path.len <= 1) it.done = true;
            return "/";
        }
        const rest = it.path[it.pos..];
        if (rest.len == 0) {
            it.done = true;
            return null;
        }
        const slash = std.mem.findScalar(u8, rest, '/');
        if (slash) |s| {
            const end = it.pos + s;
            it.pos = end + 1;
            if (it.pos >= it.path.len) it.done = true;
            return it.path[0..end];
        }
        it.done = true;
        return it.path;
    }
};

fn buildArgv(a: Allocator, argv: []const []const u8) ![*:null]const ?[*:0]const u8 {
    const out = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |s, i| out[i] = (try a.dupeSentinel(u8, s, 0)).ptr;
    return out;
}

/// Finds `name` in PATH (or uses it as is when it contains a slash).
pub fn histLen(v: ?u32) ?usize {
    return if (v) |x| x else null;
}

pub fn resolveExecutable(path_env: []const u8, name: []const u8, buf: *[sys.PATH_MAX]u8) ?[*:0]const u8 {
    if (std.mem.findScalar(u8, name, '/') != null) {
        if (name.len >= buf.len) return null;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        return buf[0..name.len :0].ptr;
    }
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const d = if (dir.len == 0) "." else dir;
        const full = std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ d, name }, 0) catch continue;
        if (sys.access(full, sys.X_OK) and !sys.isDir(full)) return full.ptr;
    }
    return null;
}

/// Runs in a freshly forked child: default signal dispositions, optional
/// /dev/null stdio. Must not allocate.
fn childSetup(devnull: bool) void {
    const sigs = [_]sys.SIG{ .INT, .QUIT, .TSTP, .TTIN, .TTOU, .PIPE, .CHLD, .WINCH, .TERM, .HUP, .CONT };
    for (sigs) |s| sys.setSignalDefault(s);
    sys.unblockAllSignals();
    if (devnull) {
        const r = sys.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0) catch return;
        const w = sys.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch return;
        sys.dup2(r, 0) catch {};
        sys.dup2(w, 1) catch {};
        sys.dup2(w, 2) catch {};
        if (r > 2) sys.close(r);
        if (w > 2) sys.close(w);
    }
}

test "pathway" {
    var it = PathwayIter{ .path = "/usr/local/bin" };
    try std.testing.expectEqualStrings("/", it.next().?);
    try std.testing.expectEqualStrings("/usr", it.next().?);
    try std.testing.expectEqualStrings("/usr/local", it.next().?);
    try std.testing.expectEqualStrings("/usr/local/bin", it.next().?);
    try std.testing.expect(it.next() == null);
    var r = PathwayIter{ .path = "/" };
    try std.testing.expectEqualStrings("/", r.next().?);
    try std.testing.expect(r.next() == null);
}
