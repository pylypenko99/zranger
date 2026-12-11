//! inotify-based directory watcher: visible directories refresh as soon as
//! they change, instead of ranger's periodic mtime polling on every redraw.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

pub const Watcher = struct {
    gpa: std.mem.Allocator,
    fd: sys.fd_t = -1,
    /// wd -> path (owned)
    by_wd: std.AutoHashMapUnmanaged(i32, []u8) = .empty,
    /// path -> wd
    by_path: std.StringHashMapUnmanaged(i32) = .empty,
    overflowed: bool = false,

    const MASK: u32 = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVED_FROM | linux.IN.MOVED_TO |
        linux.IN.ATTRIB | linux.IN.CLOSE_WRITE | linux.IN.MODIFY | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF |
        linux.IN.ONLYDIR | linux.IN.EXCL_UNLINK;

    pub fn init(gpa: std.mem.Allocator) Watcher {
        var w: Watcher = .{ .gpa = gpa };
        const r = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
        if (linux.errno(r) == .SUCCESS) w.fd = @intCast(r);
        return w;
    }

    pub fn deinit(w: *Watcher) void {
        var it = w.by_wd.valueIterator();
        while (it.next()) |p| w.gpa.free(p.*);
        w.by_wd.deinit(w.gpa);
        w.by_path.deinit(w.gpa);
        if (w.fd >= 0) sys.close(w.fd);
    }

    pub fn available(w: *const Watcher) bool {
        return w.fd >= 0;
    }

    pub fn isWatched(w: *const Watcher, path: []const u8) bool {
        return w.by_path.contains(path);
    }

    pub fn add(w: *Watcher, path: []const u8) void {
        if (w.fd < 0 or w.by_path.contains(path)) return;
        var pb: sys.PathBuf = undefined;
        const z = sys.toZ(&pb, path) catch return;
        const r = linux.inotify_add_watch(w.fd, z, MASK);
        if (linux.errno(r) != .SUCCESS) return;
        const wd: i32 = @intCast(r);
        if (w.by_wd.get(wd)) |old| {
            // same inode watched under another path (e.g. a symlink)
            _ = w.by_path.remove(old);
            w.gpa.free(old);
            _ = w.by_wd.remove(wd);
        }
        const owned = w.gpa.dupe(u8, path) catch return;
        w.by_wd.put(w.gpa, wd, owned) catch {
            w.gpa.free(owned);
            return;
        };
        w.by_path.put(w.gpa, owned, wd) catch {};
    }

    pub fn remove(w: *Watcher, path: []const u8) void {
        const kv = w.by_path.fetchRemove(path) orelse return;
        _ = linux.inotify_rm_watch(w.fd, kv.value);
        if (w.by_wd.fetchRemove(kv.value)) |e| w.gpa.free(e.value);
    }

    /// Keeps exactly the given set of paths watched.
    pub fn setWatched(w: *Watcher, paths: []const []const u8) void {
        if (w.fd < 0) return;
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(w.gpa);
        var it = w.by_path.keyIterator();
        outer: while (it.next()) |k| {
            for (paths) |p| if (std.mem.eql(u8, p, k.*)) continue :outer;
            stale.append(w.gpa, k.*) catch {};
        }
        for (stale.items) |p| w.remove(p);
        for (paths) |p| w.add(p);
    }

    /// Reads pending events and calls `onChange(ctx, dir_path)` once per
    /// changed directory.
    pub fn poll(w: *Watcher, ctx: anytype, comptime onChange: fn (@TypeOf(ctx), []const u8) void) void {
        if (w.fd < 0) return;
        var buf: [16384]u8 align(@alignOf(linux.inotify_event)) = undefined;
        var changed: std.ArrayList(i32) = .empty;
        defer changed.deinit(w.gpa);
        while (true) {
            const r = linux.read(w.fd, &buf, buf.len);
            if (linux.errno(r) != .SUCCESS or r == 0) break;
            var off: usize = 0;
            while (off + @sizeOf(linux.inotify_event) <= r) {
                const ev: *align(1) const linux.inotify_event = @ptrCast(&buf[off]);
                off += @sizeOf(linux.inotify_event) + ev.len;
                if (ev.mask & linux.IN.Q_OVERFLOW != 0) w.overflowed = true;
                if (ev.mask & linux.IN.IGNORED != 0) {
                    if (w.by_wd.fetchRemove(ev.wd)) |e| {
                        _ = w.by_path.remove(e.value);
                        // report once more so the directory gets reloaded
                        onChange(ctx, e.value);
                        w.gpa.free(e.value);
                    }
                    continue;
                }
                for (changed.items) |c| {
                    if (c == ev.wd) break;
                } else changed.append(w.gpa, ev.wd) catch {};
            }
        }
        for (changed.items) |wd| {
            if (w.by_wd.get(wd)) |p| onChange(ctx, p);
        }
    }
};
