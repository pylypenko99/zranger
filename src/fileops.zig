//! File operations (copy, move, delete, trash, links) running in a dedicated
//! thread with progress, cancellation and priorities, shown in the task view.
//! Semantics follow ranger's shutil_generatorized (safe names "x_", "x_0",
//! merge on overwrite, copy of symlinks as links, copystat).
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");

pub const Kind = enum { copy, move, delete, trash, symlink_abs, symlink_rel, hardlink, hardlink_tree };

pub const State = enum(u8) { queued, calculating, running, done, failed, cancelled };

pub const Move = struct { old: []u8, new: []u8 };

pub const Task = struct {
    gpa: std.mem.Allocator,
    id: u32 = 0,
    kind: Kind,
    srcs: [][]u8,
    dest: []u8,
    overwrite: bool = false,
    /// paste_ext: safe names keep the extension ("name_.ext", "name_0.ext")
    keep_ext: bool = false,
    /// Set by the runner; the task waits between files while it is true.
    paused: ?*const std.atomic.Value(bool) = null,
    description: []u8 = &.{},
    /// For trash: the deletion date "YYYY-MM-DDThh:mm:ss" (local time).
    date: [19]u8 = @splat('0'),
    home_trash: []u8 = &.{},

    total: std.atomic.Value(u64) = .init(0),
    done: std.atomic.Value(u64) = .init(0),
    state: std.atomic.Value(State) = .init(.queued),
    cancel_flag: std.atomic.Value(bool) = .init(false),

    lock: sys.SpinLock = .{},
    errors: std.ArrayList([]u8) = .empty,
    moves: std.ArrayList(Move) = .empty,

    pub fn create(gpa: std.mem.Allocator, kind: Kind, srcs: []const []const u8, dest: []const u8, overwrite: bool) !*Task {
        const t = try gpa.create(Task);
        errdefer gpa.destroy(t);
        const copies = try gpa.alloc([]u8, srcs.len);
        for (srcs, 0..) |s, i| copies[i] = try gpa.dupe(u8, s);
        t.* = .{ .gpa = gpa, .kind = kind, .srcs = copies, .dest = try gpa.dupe(u8, dest), .overwrite = overwrite };
        t.description = try t.makeDescription();
        return t;
    }

    fn makeDescription(t: *Task) ![]u8 {
        const one = t.srcs.len == 1;
        const first = if (t.srcs.len > 0) t.srcs[0] else "";
        return switch (t.kind) {
            .copy => if (one) t.gpa.print("copying: {s}", .{first}) else t.gpa.print("copying files from: {s}", .{util.dirname(first)}),
            .move => if (one) t.gpa.print("moving: {s}", .{first}) else t.gpa.print("moving files from: {s}", .{util.dirname(first)}),
            .delete => if (one) t.gpa.print("deleting: {s}", .{first}) else t.gpa.print("deleting {d} files in: {s}", .{ t.srcs.len, util.dirname(first) }),
            .trash => if (one) t.gpa.print("trashing: {s}", .{first}) else t.gpa.print("trashing {d} files from: {s}", .{ t.srcs.len, util.dirname(first) }),
            .symlink_abs, .symlink_rel => t.gpa.print("linking {d} files to: {s}", .{ t.srcs.len, t.dest }),
            .hardlink, .hardlink_tree => t.gpa.print("hardlinking {d} files to: {s}", .{ t.srcs.len, t.dest }),
        };
    }

    pub fn destroy(t: *Task) void {
        const gpa = t.gpa;
        for (t.srcs) |s| gpa.free(s);
        gpa.free(t.srcs);
        gpa.free(t.dest);
        gpa.free(t.description);
        gpa.free(t.home_trash);
        for (t.errors.items) |e| gpa.free(e);
        t.errors.deinit(gpa);
        for (t.moves.items) |m| {
            gpa.free(m.old);
            gpa.free(m.new);
        }
        t.moves.deinit(gpa);
        gpa.destroy(t);
    }

    pub fn percent(t: *const Task) u8 {
        const total = t.total.load(.monotonic);
        if (total == 0) return 0;
        const done = t.done.load(.monotonic);
        return @intCast(@min(100, done * 100 / total));
    }

    pub fn cancel(t: *Task) void {
        t.cancel_flag.store(true, .monotonic);
    }

    fn cancelled(t: *const Task) bool {
        return t.cancel_flag.load(.monotonic);
    }

    fn addError(t: *Task, comptime fmt: []const u8, args: anytype) void {
        const msg = t.gpa.print(fmt, args) catch return;
        t.lock.lock();
        defer t.lock.unlock();
        t.errors.append(t.gpa, msg) catch t.gpa.free(msg);
    }

    fn addMove(t: *Task, old: []const u8, new: []const u8) void {
        const o = t.gpa.dupe(u8, old) catch return;
        const n = t.gpa.dupe(u8, new) catch {
            t.gpa.free(o);
            return;
        };
        t.lock.lock();
        defer t.lock.unlock();
        t.moves.append(t.gpa, .{ .old = o, .new = n }) catch {
            t.gpa.free(o);
            t.gpa.free(n);
        };
    }

    fn progress(t: *Task, n: u64) void {
        _ = t.done.fetchAdd(n, .monotonic);
        if (t.paused) |p| {
            while (p.load(.acquire) and !t.cancelled()) sys.sleepMs(50);
        }
    }

    fn safeName(t: *Task, base: []const u8) ![]u8 {
        return if (t.keep_ext) util.safePathExt(t.gpa, base) else util.safePath(t.gpa, base);
    }

    // ------------------------------------------------------------------
    // execution (task thread)

    fn run(t: *Task) void {
        t.state.store(.calculating, .monotonic);
        switch (t.kind) {
            .copy, .move => {
                var total: u64 = 0;
                for (t.srcs) |s| total += treeSize(s);
                t.total.store(@max(total, 1), .monotonic);
            },
            .delete, .trash => {
                var total: u64 = 0;
                if (t.kind == .delete) {
                    for (t.srcs) |s| total += treeCount(s);
                } else total = t.srcs.len;
                t.total.store(@max(total, 1), .monotonic);
            },
            else => t.total.store(@max(t.srcs.len, 1), .monotonic),
        }
        t.state.store(.running, .monotonic);
        switch (t.kind) {
            .copy => for (t.srcs) |s| {
                if (t.cancelled()) break;
                t.copyInto(s);
            },
            .move => for (t.srcs) |s| {
                if (t.cancelled()) break;
                t.moveInto(s);
            },
            .delete => for (t.srcs) |s| {
                if (t.cancelled()) break;
                t.removeTree(s);
            },
            .trash => for (t.srcs) |s| {
                if (t.cancelled()) break;
                t.trashOne(s);
                t.progress(1);
            },
            .symlink_abs, .symlink_rel => for (t.srcs) |s| {
                t.linkOne(s, true);
                t.progress(1);
            },
            .hardlink => for (t.srcs) |s| {
                t.linkOne(s, false);
                t.progress(1);
            },
            .hardlink_tree => for (t.srcs) |s| {
                var pb: sys.PathBuf = undefined;
                const dst = util.joinBuf(&pb, t.dest, util.basename(s)) catch continue;
                t.hardlinkTree(s, dst);
                t.progress(1);
            },
        }
        const final: State = if (t.cancelled()) .cancelled else if (t.errors.items.len > 0) .failed else .done;
        t.state.store(final, .release);
    }

    fn safeDest(t: *Task, base_dst: []const u8, out: *sys.PathBuf) ?[]const u8 {
        if (t.overwrite or !sys.exists(base_dst)) {
            @memcpy(out[0..base_dst.len], base_dst);
            return out[0..base_dst.len];
        }
        const p = t.safeName(base_dst) catch return null;
        defer t.gpa.free(p);
        if (p.len > out.len) return null;
        @memcpy(out[0..p.len], p);
        return out[0..p.len];
    }

    fn copyInto(t: *Task, src: []const u8) void {
        var jb: sys.PathBuf = undefined;
        const base_dst = util.joinBuf(&jb, t.dest, util.basename(src)) catch return t.addError("{s}: path too long", .{src});
        if (isSubPath(t.dest, src)) return t.addError("Cannot copy a directory '{s}' into itself", .{src});
        const lst = sys.lstat(src) catch |e| return t.addError("{s}: {s}", .{ src, sys.describe(e) });
        if (lst.isDir()) {
            var db: sys.PathBuf = undefined;
            const dst = t.copytreeDest(base_dst, &db) orelse return;
            t.copyTree(src, dst, lst);
        } else {
            var db: sys.PathBuf = undefined;
            const dst = t.safeDest(base_dst, &db) orelse return;
            t.copyOne(src, dst, lst);
        }
    }

    /// copytree's makedirs: with overwrite, merge into an existing directory.
    fn copytreeDest(t: *Task, base: []const u8, out: *sys.PathBuf) ?[]const u8 {
        if (sys.mkdir(base, 0o700)) {
            @memcpy(out[0..base.len], base);
            return out[0..base.len];
        } else |e| {
            if (e == error.Exists and t.overwrite and sys.isDir(base)) {
                @memcpy(out[0..base.len], base);
                return out[0..base.len];
            }
            if (e != error.Exists) {
                t.addError("{s}: {s}", .{ base, sys.describe(e) });
                return null;
            }
        }
        const p = t.safeName(base) catch return null;
        defer t.gpa.free(p);
        sys.mkdir(p, 0o700) catch |e| {
            t.addError("{s}: {s}", .{ p, sys.describe(e) });
            return null;
        };
        @memcpy(out[0..p.len], p);
        return out[0..p.len];
    }

    fn copyTree(t: *Task, src: []const u8, dst: []const u8, st: sys.Stat) void {
        const fd = sys.openDir(src) catch |e| return t.addError("{s}: {s}", .{ src, sys.describe(e) });
        defer sys.close(fd);
        var it = sys.DirIter.init(fd);
        while (it.next() catch null) |de| {
            if (t.cancelled()) return;
            var sb: sys.PathBuf = undefined;
            var db: sys.PathBuf = undefined;
            const s = util.joinBuf(&sb, src, de.name) catch continue;
            const d = util.joinBuf(&db, dst, de.name) catch continue;
            const lst = sys.lstat(s) catch |e| {
                t.addError("{s}: {s}", .{ s, sys.describe(e) });
                continue;
            };
            if (lst.isDir()) {
                sys.mkdir(d, 0o700) catch |e| {
                    if (!(e == error.Exists and sys.isDir(d))) {
                        t.addError("{s}: {s}", .{ d, sys.describe(e) });
                        continue;
                    }
                };
                t.copyTree(s, d, lst);
            } else {
                t.copyOne(s, d, lst);
            }
        }
        copyStat(dst, st, false);
    }

    fn copyOne(t: *Task, src: []const u8, dst: []const u8, st: sys.Stat) void {
        if (st.isLink()) {
            var lb: sys.PathBuf = undefined;
            const target = sys.readlink(src, &lb) catch |e| return t.addError("{s}: {s}", .{ src, sys.describe(e) });
            if (t.overwrite and sys.exists(dst)) sys.unlink(dst) catch {};
            sys.symlink(target, dst) catch |e| return t.addError("{s}: {s}", .{ dst, sys.describe(e) });
            return;
        }
        if (st.isFifo()) return t.addError("`{s}` is a named pipe", .{src});
        if (st.isSock() or st.isDevice()) return t.addError("`{s}` is a special file", .{src});
        const in = sys.openRead(src) catch |e| return t.addError("{s}: {s}", .{ src, sys.describe(e) });
        defer sys.close(in);
        const out = sys.open(dst, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOCTTY = true }, (st.mode & 0o777) | 0o200) catch |e| return t.addError("{s}: {s}", .{ dst, sys.describe(e) });
        defer sys.close(out);
        var use_cfr = true;
        var buf: [256 * 1024]u8 = undefined;
        while (true) {
            if (t.cancelled()) return;
            if (use_cfr) {
                const n = sys.copyFileRange(in, out, 8 * 1024 * 1024) catch {
                    use_cfr = false;
                    continue;
                };
                if (n == 0) break;
                t.progress(n);
                continue;
            }
            const n = sys.read(in, &buf) catch |e| return t.addError("{s}: {s}", .{ src, sys.describe(e) });
            if (n == 0) break;
            sys.writeAll(out, buf[0..n]) catch |e| return t.addError("{s}: {s}", .{ dst, sys.describe(e) });
            t.progress(n);
        }
        sys.fchmod(out, st.mode & 0o7777) catch {};
        copyStat(dst, st, true);
    }

    fn moveInto(t: *Task, src: []const u8) void {
        var jb: sys.PathBuf = undefined;
        const base_dst = util.joinBuf(&jb, t.dest, util.basename(src)) catch return t.addError("{s}: path too long", .{src});
        if (std.mem.eql(u8, base_dst, src)) return; // moving onto itself
        var db: sys.PathBuf = undefined;
        const dst = t.safeDest(base_dst, &db) orelse return;
        const size = treeSize(src);
        if (sys.rename(src, dst)) {
            t.progress(size);
            t.addMove(src, dst);
            return;
        } else |e| {
            if (e != error.CrossDevice and e != error.NotEmpty and e != error.Exists and e != error.IsDir and e != error.NotDir) {
                return t.addError("{s}: {s}", .{ src, sys.describe(e) });
            }
        }
        const lst = sys.lstat(src) catch |e| return t.addError("{s}: {s}", .{ src, sys.describe(e) });
        if (lst.isDir()) {
            if (isSubPath(t.dest, src)) return t.addError("Cannot move a directory '{s}' into itself '{s}'.", .{ src, t.dest });
            var cb: sys.PathBuf = undefined;
            const cdst = t.copytreeDest(dst, &cb) orelse return;
            const before = t.errors.items.len;
            t.copyTree(src, cdst, lst);
            if (t.errors.items.len == before and !t.cancelled()) {
                t.removeTreeQuiet(src);
                t.addMove(src, cdst);
            }
        } else {
            const before = t.errors.items.len;
            t.copyOne(src, dst, lst);
            if (t.errors.items.len == before and !t.cancelled()) {
                sys.unlink(src) catch |e| t.addError("{s}: {s}", .{ src, sys.describe(e) });
                t.addMove(src, dst);
            }
        }
    }

    fn removeTree(t: *Task, path: []const u8) void {
        const lst = sys.lstat(path) catch |e| return t.addError("{s}: {s}", .{ path, sys.describe(e) });
        if (lst.isDir()) {
            const fd = sys.openDir(path) catch |e| return t.addError("{s}: {s}", .{ path, sys.describe(e) });
            var it = sys.DirIter.init(fd);
            while (it.next() catch null) |de| {
                if (t.cancelled()) {
                    sys.close(fd);
                    return;
                }
                var sb: sys.PathBuf = undefined;
                const s = util.joinBuf(&sb, path, de.name) catch continue;
                t.removeTree(s);
            }
            sys.close(fd);
            sys.rmdir(path) catch |e| t.addError("{s}: {s}", .{ path, sys.describe(e) });
        } else {
            sys.unlink(path) catch |e| t.addError("{s}: {s}", .{ path, sys.describe(e) });
        }
        t.progress(1);
    }

    fn removeTreeQuiet(t: *Task, path: []const u8) void {
        const saved = t.done.load(.monotonic);
        t.removeTree(path);
        t.done.store(saved, .monotonic);
    }

    fn linkOne(t: *Task, src: []const u8, symbolic: bool) void {
        var jb: sys.PathBuf = undefined;
        const base_dst = util.joinBuf(&jb, t.dest, util.basename(src)) catch return;
        var db: sys.PathBuf = undefined;
        const dst = t.safeDest(base_dst, &db) orelse return;
        if (symbolic) {
            var rb: [sys.PATH_MAX]u8 = undefined;
            const target = if (t.kind == .symlink_rel) relativePath(&rb, t.dest, src) else src;
            if (t.overwrite and sys.exists(dst)) sys.unlink(dst) catch {};
            sys.symlink(target, dst) catch |e| t.addError("{s}: {s}", .{ dst, sys.describe(e) });
        } else {
            if (t.overwrite and sys.exists(dst)) sys.unlink(dst) catch {};
            sys.link(src, dst) catch |e| t.addError("{s}: {s}", .{ dst, sys.describe(e) });
        }
    }

    fn hardlinkTree(t: *Task, src: []const u8, dst: []const u8) void {
        const lst = sys.lstat(src) catch |e| return t.addError("{s}: {s}", .{ src, sys.describe(e) });
        if (!lst.isDir()) {
            if (t.overwrite and sys.exists(dst)) sys.unlink(dst) catch {};
            sys.link(src, dst) catch |e| t.addError("{s}: {s}", .{ dst, sys.describe(e) });
            return;
        }
        sys.mkdir(dst, lst.mode & 0o7777) catch |e| if (e != error.Exists) return t.addError("{s}: {s}", .{ dst, sys.describe(e) });
        const fd = sys.openDir(src) catch |e| return t.addError("{s}: {s}", .{ src, sys.describe(e) });
        defer sys.close(fd);
        var it = sys.DirIter.init(fd);
        while (it.next() catch null) |de| {
            var sb: sys.PathBuf = undefined;
            var db2: sys.PathBuf = undefined;
            const s = util.joinBuf(&sb, src, de.name) catch continue;
            const d = util.joinBuf(&db2, dst, de.name) catch continue;
            t.hardlinkTree(s, d);
        }
    }

    // --- FreeDesktop.org trash ---

    fn trashOne(t: *Task, path: []const u8) void {
        const lst = sys.lstat(path) catch |e| return t.addError("{s}: {s}", .{ path, sys.describe(e) });
        // home trash first, then $topdir/.Trash-$uid on the file's mount
        if (t.home_trash.len > 0) {
            if (t.trashInto(t.home_trash, path, path)) return else |e| {
                if (e != error.CrossDevice) return t.addError("{s}: {s}", .{ path, sys.describe(e) });
            }
        }
        var tb: sys.PathBuf = undefined;
        const top = mountTop(path, lst.dev, &tb);
        var trb: [sys.PATH_MAX]u8 = undefined;
        const trash_dir = std.fmt.bufPrint(&trb, "{s}{s}.Trash-{d}", .{ top, if (std.mem.endsWith(u8, top, "/")) "" else "/", sys.getuid() }) catch return;
        // the path stored in trashinfo is relative to the top directory
        const rel = if (top.len > 1 and std.mem.startsWith(u8, path, top)) std.mem.trimStart(u8, path[top.len..], "/") else path;
        t.trashInto(trash_dir, path, rel) catch |e| t.addError("{s}: {s}", .{ path, sys.describe(e) });
    }

    fn trashInto(t: *Task, trash: []const u8, path: []const u8, info_path: []const u8) sys.Error!void {
        var fb: sys.PathBuf = undefined;
        var ib: sys.PathBuf = undefined;
        const files = util.joinBuf(&fb, trash, "files") catch return error.NameTooLong;
        const infos = util.joinBuf(&ib, trash, "info") catch return error.NameTooLong;
        try sys.mkdirAll(files, 0o700);
        try sys.mkdirAll(infos, 0o700);
        const base = util.basename(path);
        var n: u32 = 0;
        while (n < 10000) : (n += 1) {
            var nb: [512]u8 = undefined;
            const name = if (n == 0) base else std.fmt.bufPrint(&nb, "{s}.{d}", .{ base, n }) catch return error.NameTooLong;
            var info_b: sys.PathBuf = undefined;
            const info_file = std.fmt.bufPrint(&info_b, "{s}/{s}.trashinfo", .{ infos, name }) catch return error.NameTooLong;
            // reserve the name atomically (O_EXCL)
            const fd = sys.open(info_file, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600) catch |e| {
                if (e == error.Exists) continue;
                return e;
            };
            var content: std.ArrayList(u8) = .empty;
            defer content.deinit(t.gpa);
            content.appendSlice(t.gpa, "[Trash Info]\nPath=") catch {};
            percentEncode(t.gpa, &content, info_path) catch {};
            content.print(t.gpa, "\nDeletionDate={s}\n", .{t.date}) catch {};
            sys.writeAll(fd, content.items) catch {};
            sys.close(fd);
            var tgt_b: sys.PathBuf = undefined;
            const target = util.joinBuf(&tgt_b, files, name) catch return error.NameTooLong;
            sys.rename(path, target) catch |e| {
                sys.unlink(info_file) catch {};
                return e;
            };
            t.addMove(path, target);
            return;
        }
        return error.Exists;
    }
};

fn percentEncode(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        const keep = std.ascii.isAlphanumeric(c) or c == '/' or c == '-' or c == '_' or c == '.' or c == '~';
        if (keep) try out.append(gpa, c) else try out.print(gpa, "%{X:0>2}", .{c});
    }
}

/// Finds the mount point containing `path` (walks up while st_dev stays equal).
fn mountTop(path: []const u8, dev: u64, buf: *sys.PathBuf) []const u8 {
    var cur: []const u8 = util.dirname(path);
    while (cur.len > 1) {
        const parent = util.dirname(cur);
        const st = sys.lstat(parent) catch break;
        if (st.dev != dev) break;
        cur = parent;
    }
    @memcpy(buf[0..cur.len], cur);
    return buf[0..cur.len];
}

fn isSubPath(path: []const u8, maybe_parent: []const u8) bool {
    if (std.mem.eql(u8, path, maybe_parent)) return true;
    return util.isUnder(path, maybe_parent);
}

/// Relative path from directory `from` to `to` (both absolute).
pub fn relativePath(buf: []u8, from: []const u8, to: []const u8) []const u8 {
    var fi = std.mem.tokenizeScalar(u8, from, '/');
    var ti = std.mem.tokenizeScalar(u8, to, '/');
    var fparts: [256][]const u8 = undefined;
    var tparts: [256][]const u8 = undefined;
    var fn_: usize = 0;
    var tn: usize = 0;
    while (fi.next()) |p| : (fn_ += 1) {
        if (fn_ >= fparts.len) return to;
        fparts[fn_] = p;
    }
    while (ti.next()) |p| : (tn += 1) {
        if (tn >= tparts.len) return to;
        tparts[tn] = p;
    }
    var common: usize = 0;
    while (common < fn_ and common < tn and std.mem.eql(u8, fparts[common], tparts[common])) common += 1;
    var w = std.Io.Writer.fixed(buf);
    var first = true;
    for (common..fn_) |_| {
        if (!first) w.writeByte('/') catch return to;
        w.writeAll("..") catch return to;
        first = false;
    }
    for (tparts[common..tn]) |p| {
        if (!first) w.writeByte('/') catch return to;
        w.writeAll(p) catch return to;
        first = false;
    }
    const r = w.buffered();
    return if (r.len == 0) "." else r;
}

fn copyStat(path: []const u8, st: sys.Stat, is_file: bool) void {
    _ = is_file;
    sys.chmod(path, st.mode & 0o7777) catch {};
    sys.setTimes(path, st.atime, st.mtime, st.mtime_nsec, false) catch {};
}

/// Sum of file sizes below `path` (links not followed).
pub fn treeSize(path: []const u8) u64 {
    const lst = sys.lstat(path) catch return 0;
    if (!lst.isDir()) return if (lst.isLink()) 0 else lst.size;
    var total: u64 = 0;
    const fd = sys.openDir(path) catch return 0;
    defer sys.close(fd);
    var it = sys.DirIter.init(fd);
    while (it.next() catch null) |de| {
        var sb: sys.PathBuf = undefined;
        const s = util.joinBuf(&sb, path, de.name) catch continue;
        total += treeSize(s);
    }
    return total;
}

/// Number of filesystem objects below and including `path`.
pub fn treeCount(path: []const u8) u64 {
    const lst = sys.lstat(path) catch return 1;
    if (!lst.isDir()) return 1;
    var total: u64 = 1;
    const fd = sys.openDir(path) catch return 1;
    defer sys.close(fd);
    var it = sys.DirIter.init(fd);
    while (it.next() catch null) |de| {
        var sb: sys.PathBuf = undefined;
        const s = util.joinBuf(&sb, path, de.name) catch continue;
        total += treeCount(s);
    }
    return total;
}

/// Runs tasks one after another in a dedicated thread.
pub const Runner = struct {
    gpa: std.mem.Allocator,
    lock: sys.SpinLock = .{},
    queue: std.ArrayList(*Task) = .empty,
    current: ?*Task = null,
    finished: std.ArrayList(*Task) = .empty,
    sem: sys.fd_t,
    /// polled by the UI thread: signalled when a task finishes
    wake_fd: sys.fd_t,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// ranger's loader.pause(): tasks wait between files
    paused: std.atomic.Value(bool) = .init(false),
    next_id: u32 = 1,

    pub fn init(gpa: std.mem.Allocator) !*Runner {
        const r = try gpa.create(Runner);
        r.* = .{ .gpa = gpa, .sem = try sys.eventfd(0, true, false), .wake_fd = try sys.eventfd(0, false, true) };
        r.thread = try std.Thread.spawn(.{ .stack_size = 4 << 20 }, loop, .{r});
        return r;
    }

    pub fn deinit(r: *Runner) void {
        r.lock.lock();
        if (r.current) |c| c.cancel();
        for (r.queue.items) |t| t.cancel();
        r.lock.unlock();
        r.stopping.store(true, .release);
        sys.eventfdSignal(r.sem);
        if (r.thread) |t| t.join();
        for (r.queue.items) |t| t.destroy();
        r.queue.deinit(r.gpa);
        for (r.finished.items) |t| t.destroy();
        r.finished.deinit(r.gpa);
        sys.close(r.sem);
        sys.close(r.wake_fd);
        r.gpa.destroy(r);
    }

    /// Queues a task; `append` puts it at the end, otherwise it runs next
    /// (ranger: newest task first unless `append=True`).
    pub fn add(r: *Runner, t: *Task, append: bool) void {
        r.lock.lock();
        t.id = r.next_id;
        r.next_id += 1;
        if (append) r.queue.append(r.gpa, t) catch {} else r.queue.insert(r.gpa, 0, t) catch {};
        r.lock.unlock();
        sys.eventfdSignal(r.sem);
    }

    fn loop(r: *Runner) void {
        while (true) {
            _ = sys.eventfdWait(r.sem);
            if (r.stopping.load(.acquire)) return;
            r.lock.lock();
            if (r.queue.items.len == 0) {
                r.lock.unlock();
                continue;
            }
            const t = r.queue.orderedRemove(0);
            r.current = t;
            t.paused = &r.paused;
            r.lock.unlock();
            if (!t.cancelled()) t.run() else t.state.store(.cancelled, .release);
            r.lock.lock();
            r.current = null;
            r.finished.append(r.gpa, t) catch {};
            r.lock.unlock();
            sys.eventfdSignal(r.wake_fd);
        }
    }

    /// Takes the finished tasks (caller destroys them).
    pub fn takeFinished(r: *Runner, out: *std.ArrayList(*Task)) void {
        sys.eventfdDrain(r.wake_fd);
        r.lock.lock();
        defer r.lock.unlock();
        out.appendSlice(r.gpa, r.finished.items) catch return;
        r.finished.clearRetainingCapacity();
    }

    /// Snapshot of running + queued tasks for display (valid while locked).
    pub fn snapshot(r: *Runner, out: *std.ArrayList(*Task)) void {
        r.lock.lock();
        defer r.lock.unlock();
        out.clearRetainingCapacity();
        if (r.current) |c| out.append(r.gpa, c) catch {};
        out.appendSlice(r.gpa, r.queue.items) catch {};
    }

    /// Toggles pausing; returns the new state.
    pub fn togglePause(r: *Runner) bool {
        const now = !r.paused.load(.acquire);
        r.paused.store(now, .release);
        return now;
    }

    pub fn count(r: *Runner) usize {
        r.lock.lock();
        defer r.lock.unlock();
        return r.queue.items.len + @intFromBool(r.current != null);
    }

    /// Cancels the task at display index `i` (0 = running task).
    pub fn remove(r: *Runner, i: usize) void {
        r.lock.lock();
        defer r.lock.unlock();
        var idx = i;
        if (r.current) |c| {
            if (idx == 0) {
                c.cancel();
                return;
            }
            idx -= 1;
        }
        if (idx < r.queue.items.len) {
            const t = r.queue.orderedRemove(idx);
            t.cancel();
            t.state.store(.cancelled, .release);
            r.finished.append(r.gpa, t) catch {};
            sys.eventfdSignal(r.wake_fd);
        }
    }

    /// Moves the queued task at display index `i` to position `to`
    /// (0 = next, -1 = last) (ranger's task_move).
    pub fn move(r: *Runner, i: usize, to: i32) void {
        r.lock.lock();
        defer r.lock.unlock();
        var idx = i;
        if (r.current != null) {
            if (idx == 0) return;
            idx -= 1;
        }
        if (idx >= r.queue.items.len) return;
        const t = r.queue.orderedRemove(idx);
        if (to < 0 or @as(usize, @intCast(to)) >= r.queue.items.len) {
            r.queue.append(r.gpa, t) catch {};
        } else {
            r.queue.insert(r.gpa, @intCast(to), t) catch {};
        }
    }
};

test "relative path" {
    var b: [256]u8 = undefined;
    try std.testing.expectEqualStrings("../b/c", relativePath(&b, "/x/a", "/x/b/c"));
    try std.testing.expectEqualStrings("f", relativePath(&b, "/x", "/x/f"));
}

test "copy, move, delete" {
    const gpa = std.testing.allocator;
    var rb: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/zr_ops_{d}", .{sys.getpid()});
    var pb: [256]u8 = undefined;
    try sys.mkdirAll(try std.fmt.bufPrint(&pb, "{s}/src/sub", .{root}), 0o755);
    try sys.mkdirAll(try std.fmt.bufPrint(&pb, "{s}/dst", .{root}), 0o755);
    try sys.writeFile(try std.fmt.bufPrint(&pb, "{s}/src/a.txt", .{root}), "hello");
    try sys.writeFile(try std.fmt.bufPrint(&pb, "{s}/src/sub/b.txt", .{root}), "world!");
    var src_b: [256]u8 = undefined;
    const src = try std.fmt.bufPrint(&src_b, "{s}/src", .{root});
    var dst_b: [256]u8 = undefined;
    const dst = try std.fmt.bufPrint(&dst_b, "{s}/dst", .{root});

    var t = try Task.create(gpa, .copy, &.{src}, dst, false);
    t.run();
    try std.testing.expectEqual(State.done, t.state.load(.acquire));
    try std.testing.expectEqual(@as(u64, 11), t.done.load(.monotonic));
    t.destroy();
    try std.testing.expect(sys.isFile(try std.fmt.bufPrint(&pb, "{s}/dst/src/sub/b.txt", .{root})));
    // copying again creates src_
    t = try Task.create(gpa, .copy, &.{src}, dst, false);
    t.run();
    t.destroy();
    try std.testing.expect(sys.isDir(try std.fmt.bufPrint(&pb, "{s}/dst/src_", .{root})));
    // move a file
    var a_b: [256]u8 = undefined;
    const a = try std.fmt.bufPrint(&a_b, "{s}/src/a.txt", .{root});
    t = try Task.create(gpa, .move, &.{a}, dst, false);
    t.run();
    try std.testing.expectEqual(@as(usize, 1), t.moves.items.len);
    t.destroy();
    try std.testing.expect(!sys.exists(a));
    // delete everything
    var r_b: [128]u8 = undefined;
    @memcpy(r_b[0..root.len], root);
    t = try Task.create(gpa, .delete, &.{r_b[0..root.len]}, "", false);
    t.run();
    try std.testing.expectEqual(State.done, t.state.load(.acquire));
    t.destroy();
    try std.testing.expect(!sys.exists(root));
}
