//! Tags and bookmarks with ranger-compatible files (`tagged`, `bookmarks`).
const std = @import("std");
const sys = @import("sys.zig");

pub const DEFAULT_TAG: u8 = '*';

fn tagAllowed(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or (c > 32 and c < 127 and !std.ascii.isAlphanumeric(c) and c != ' ');
}

pub fn bookmarkAllowed(c: u21) bool {
    return (c < 128 and std.ascii.isAlphanumeric(@intCast(c))) or c == '`' or c == '\'';
}

pub const Tags = struct {
    gpa: std.mem.Allocator,
    path: ?[]u8 = null,
    map: std.StringArrayHashMapUnmanaged(u8) = .empty,
    mtime: i64 = 0,

    pub fn deinit(t: *Tags) void {
        for (t.map.keys()) |k| t.gpa.free(k);
        t.map.deinit(t.gpa);
        if (t.path) |p| t.gpa.free(p);
    }

    pub fn load(t: *Tags, path: ?[]const u8) void {
        if (path) |p| t.path = t.gpa.dupe(u8, p) catch null;
        t.sync();
    }

    /// Re-reads the file if it changed on disk.
    pub fn sync(t: *Tags) void {
        const p = t.path orelse return;
        const st = sys.stat(p) catch return;
        if (st.mtimeStamp() == t.mtime) return;
        t.mtime = st.mtimeStamp();
        const data = sys.readFile(t.gpa, p, 64 << 20) catch return;
        defer t.gpa.free(data);
        for (t.map.keys()) |k| t.gpa.free(k);
        t.map.clearRetainingCapacity();
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            var tag: u8 = DEFAULT_TAG;
            var path_part = line;
            if (line.len > 2 and line[1] == ':') {
                if (!tagAllowed(line[0])) continue;
                tag = line[0];
                path_part = line[2..];
            }
            const key = t.gpa.dupe(u8, path_part) catch continue;
            const gop = t.map.getOrPut(t.gpa, key) catch {
                t.gpa.free(key);
                continue;
            };
            if (gop.found_existing) t.gpa.free(key);
            gop.value_ptr.* = tag;
        }
    }

    pub fn save(t: *Tags) void {
        const p = t.path orelse return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(t.gpa);
        for (t.map.keys(), t.map.values()) |k, v| {
            if (v == DEFAULT_TAG) {
                out.print(t.gpa, "{s}\n", .{k}) catch return;
            } else {
                out.print(t.gpa, "{c}:{s}\n", .{ v, k }) catch return;
            }
        }
        sys.writeFileAtomic(p, out.items) catch return;
        if (sys.stat(p)) |st| t.mtime = st.mtimeStamp() else |_| {}
    }

    pub fn get(t: *const Tags, path: []const u8) ?u8 {
        return t.map.get(path);
    }

    pub fn count(t: *const Tags) usize {
        return t.map.count();
    }

    pub fn add(t: *Tags, path: []const u8, tag: u8) void {
        if (t.map.getPtr(path)) |v| {
            v.* = tag;
            return;
        }
        const key = t.gpa.dupe(u8, path) catch return;
        t.map.put(t.gpa, key, tag) catch t.gpa.free(key);
    }

    pub fn remove(t: *Tags, path: []const u8) void {
        if (t.map.fetchOrderedRemove(path)) |kv| t.gpa.free(kv.key);
    }

    /// ranger's toggle: if all are tagged with `tag` remove, else add.
    pub fn toggle(t: *Tags, paths: []const []const u8, tag: u8) void {
        var all = true;
        for (paths) |p| {
            if (t.get(p) != tag) all = false;
        }
        for (paths) |p| {
            if (all) t.remove(p) else t.add(p, tag);
        }
    }

    /// Rewrites tags after a file was moved/renamed (also below a directory).
    pub fn updatePath(t: *Tags, old: []const u8, new: []const u8) void {
        var changed = std.ArrayList(struct { k: []const u8, v: u8 }).empty;
        defer changed.deinit(t.gpa);
        for (t.map.keys(), t.map.values()) |k, v| {
            if (std.mem.eql(u8, k, old) or (std.mem.startsWith(u8, k, old) and k.len > old.len and k[old.len] == '/')) {
                changed.append(t.gpa, .{ .k = k, .v = v }) catch return;
            }
        }
        for (changed.items) |c| {
            const new_path = std.mem.concat(t.gpa, u8, &.{ new, c.k[old.len..] }) catch continue;
            defer t.gpa.free(new_path);
            const v = c.v;
            t.remove(c.k);
            t.add(new_path, v);
        }
    }

    /// Removes tags of a path and everything below it (after deletion).
    pub fn removeTree(t: *Tags, path: []const u8) void {
        var i: usize = 0;
        while (i < t.map.count()) {
            const k = t.map.keys()[i];
            if (std.mem.startsWith(u8, k, path)) {
                const kv = t.map.fetchOrderedRemove(k).?;
                t.gpa.free(kv.key);
            } else i += 1;
        }
    }
};

pub const Bookmarks = struct {
    /// ranger's update_path after a rename: bookmarks of `old` and of paths
    /// below it follow. True if any changed (the caller saves).
    pub fn updatePath(b: *Bookmarks, old: []const u8, new: []const u8) bool {
        b.updateIfOutdated();
        var changed = false;
        for (b.map.values()) |*v| {
            const p = v.*;
            const below = p.len > old.len and std.mem.startsWith(u8, p, old) and p[old.len] == '/';
            if (!std.mem.eql(u8, p, old) and !below) continue;
            const np = std.mem.concat(b.gpa, u8, &.{ new, p[old.len..] }) catch continue;
            b.gpa.free(p);
            v.* = np;
            changed = true;
        }
        return changed;
    }

    gpa: std.mem.Allocator,
    path: ?[]u8 = null,
    /// key -> path; '`' is stored as '\''.
    map: std.AutoArrayHashMapUnmanaged(u21, []u8) = .empty,
    mtime: i64 = 0,
    save_backtick: bool = true,

    pub fn deinit(b: *Bookmarks) void {
        for (b.map.values()) |v| b.gpa.free(v);
        b.map.deinit(b.gpa);
        if (b.path) |p| b.gpa.free(p);
    }

    fn norm(key: u21) u21 {
        return if (key == '`') '\'' else key;
    }

    pub fn load(b: *Bookmarks, path: ?[]const u8) void {
        if (path) |p| b.path = b.gpa.dupe(u8, p) catch null;
        b.updateIfOutdated();
    }

    pub fn updateIfOutdated(b: *Bookmarks) void {
        const p = b.path orelse return;
        const st = sys.stat(p) catch return;
        if (st.mtimeStamp() == b.mtime) return;
        b.mtime = st.mtimeStamp();
        const data = sys.readFile(b.gpa, p, 16 << 20) catch return;
        defer b.gpa.free(data);
        // keep the non-persistent backtick bookmark
        var keep_tick: ?[]u8 = null;
        if (b.map.fetchSwapRemove('\'')) |kv| keep_tick = kv.value;
        for (b.map.values()) |v| b.gpa.free(v);
        b.map.clearRetainingCapacity();
        if (keep_tick) |v| b.map.put(b.gpa, '\'', v) catch b.gpa.free(v);
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (line.len < 3 or line[1] != ':') continue;
            if (!bookmarkAllowed(line[0])) continue;
            b.set(line[0], line[2..]);
        }
    }

    pub fn get(b: *const Bookmarks, key: u21) ?[]const u8 {
        return b.map.get(norm(key));
    }

    pub fn set(b: *Bookmarks, key: u21, path: []const u8) void {
        const v = b.gpa.dupe(u8, path) catch return;
        const gop = b.map.getOrPut(b.gpa, norm(key)) catch {
            b.gpa.free(v);
            return;
        };
        if (gop.found_existing) b.gpa.free(gop.value_ptr.*);
        gop.value_ptr.* = v;
    }

    pub fn unset(b: *Bookmarks, key: u21) void {
        if (b.map.fetchOrderedRemove(norm(key))) |kv| b.gpa.free(kv.value);
    }

    pub fn save(b: *Bookmarks) void {
        const p = b.path orelse return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(b.gpa);
        for (b.map.keys(), b.map.values()) |k, v| {
            if (k == '\'' and !b.save_backtick) continue;
            var kb: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(k, &kb) catch continue;
            out.print(b.gpa, "{s}:{s}\n", .{ kb[0..n], v }) catch return;
        }
        sys.writeFileAtomic(p, out.items) catch return;
        if (sys.stat(p)) |st| b.mtime = st.mtimeStamp() else |_| {}
    }

    pub const Item = struct { key: u21, path: []const u8 };

    /// Sorted (key, path) list for display (case-insensitive by key).
    pub fn sorted(b: *const Bookmarks, gpa: std.mem.Allocator, show_hidden: bool) ![]Item {
        var list: std.ArrayList(Item) = .empty;
        errdefer list.deinit(gpa);
        for (b.map.keys(), b.map.values()) |k, v| {
            if (!show_hidden and std.mem.find(u8, v, "/.") != null) continue;
            try list.append(gpa, .{ .key = k, .path = v });
        }
        const lt = struct {
            fn f(_: void, x: Item, y: Item) bool {
                const lx = if (x.key < 128) std.ascii.toLower(@intCast(x.key)) else x.key;
                const ly = if (y.key < 128) std.ascii.toLower(@intCast(y.key)) else y.key;
                return lx < ly or (lx == ly and x.key < y.key);
            }
        }.f;
        std.mem.sort(Item, list.items, {}, lt);
        return list.toOwnedSlice(gpa);
    }
};

test "tags and bookmarks" {
    const gpa = std.testing.allocator;
    var t: Tags = .{ .gpa = gpa };
    defer t.deinit();
    t.add("/a/b", '*');
    t.add("/a/b/c", 'x');
    t.updatePath("/a/b", "/z");
    try std.testing.expectEqual(@as(?u8, 'x'), t.get("/z/c"));
    try std.testing.expectEqual(@as(?u8, '*'), t.get("/z"));
    var b: Bookmarks = .{ .gpa = gpa };
    defer b.deinit();
    b.set('`', "/tmp");
    try std.testing.expectEqualStrings("/tmp", b.get('\'').?);
}
