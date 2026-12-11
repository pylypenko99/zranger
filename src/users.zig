//! uid/gid -> name lookup by parsing /etc/passwd and /etc/group (no NSS).
const std = @import("std");
const sys = @import("sys.zig");

pub const Db = struct {
    gpa: std.mem.Allocator,
    data_pw: []u8 = &.{},
    data_gr: []u8 = &.{},
    users: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    groups: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    homes: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn load(gpa: std.mem.Allocator) Db {
        var db: Db = .{ .gpa = gpa };
        db.data_pw = sys.readFile(gpa, "/etc/passwd", 8 << 20) catch &.{};
        db.data_gr = sys.readFile(gpa, "/etc/group", 8 << 20) catch &.{};
        parse(gpa, db.data_pw, &db.users, &db.homes);
        parse(gpa, db.data_gr, &db.groups, null);
        return db;
    }

    fn parse(gpa: std.mem.Allocator, data: []const u8, map: *std.AutoHashMapUnmanaged(u32, []const u8), homes: ?*std.StringHashMapUnmanaged([]const u8)) void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var f = std.mem.splitScalar(u8, line, ':');
            const name = f.next() orelse continue;
            _ = f.next() orelse continue;
            const id_s = f.next() orelse continue;
            const id = std.fmt.parseInt(u32, id_s, 10) catch continue;
            const gop = map.getOrPut(gpa, id) catch return;
            if (!gop.found_existing) gop.value_ptr.* = name;
            if (homes) |h| {
                _ = f.next(); // gid
                _ = f.next(); // gecos
                const home = f.next() orelse continue;
                h.put(gpa, name, home) catch {};
            }
        }
    }

    pub fn deinit(db: *Db) void {
        db.users.deinit(db.gpa);
        db.groups.deinit(db.gpa);
        db.homes.deinit(db.gpa);
        db.gpa.free(db.data_pw);
        db.gpa.free(db.data_gr);
    }

    /// Returns the user name or writes the numeric id into `buf`.
    pub fn userName(db: *const Db, uid: u32, buf: []u8) []const u8 {
        if (db.users.get(uid)) |n| return n;
        return std.fmt.bufPrint(buf, "{d}", .{uid}) catch "?";
    }

    pub fn groupName(db: *const Db, gid: u32, buf: []u8) []const u8 {
        if (db.groups.get(gid)) |n| return n;
        return std.fmt.bufPrint(buf, "{d}", .{gid}) catch "?";
    }

    pub fn homeOf(db: *const Db, name: []const u8) ?[]const u8 {
        return db.homes.get(name);
    }
};
