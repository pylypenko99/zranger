//! ranger's History container (used for tab history and console history),
//! including its quirks, with owned strings.
const std = @import("std");

pub const History = struct {
    items: std.ArrayList([]u8) = .empty,
    index: usize = 0,
    maxlen: ?usize = null,
    unique: bool = true,

    pub fn deinit(h: *History, gpa: std.mem.Allocator) void {
        for (h.items.items) |s| gpa.free(s);
        h.items.deinit(gpa);
    }

    pub fn len(h: *const History) usize {
        return h.items.items.len;
    }

    pub fn clone(h: *const History, gpa: std.mem.Allocator) !History {
        var c: History = .{ .index = h.index, .maxlen = h.maxlen, .unique = h.unique };
        for (h.items.items) |s| try c.items.append(gpa, try gpa.dupe(u8, s));
        return c;
    }

    fn removeAt(h: *History, gpa: std.mem.Allocator, i: usize) void {
        gpa.free(h.items.orderedRemove(i));
    }

    pub fn add(h: *History, gpa: std.mem.Allocator, item: []const u8) !void {
        // ranger: if self.index < len - 2: del self.history[:self.index + 1]
        if (h.items.items.len >= 2 and h.index + 2 < h.items.items.len) {
            var n = h.index + 1;
            while (n > 0) : (n -= 1) h.removeAt(gpa, 0);
        }
        if (h.unique) {
            for (h.items.items, 0..) |s, i| {
                if (std.mem.eql(u8, s, item)) {
                    h.removeAt(gpa, i);
                    break;
                }
            }
        } else if (h.items.items.len > 0 and std.mem.eql(u8, h.items.items[h.items.items.len - 1], item)) {
            h.removeAt(gpa, h.items.items.len - 1);
        }
        if (h.maxlen) |m| {
            while (h.items.items.len > 0 and h.items.items.len > @max(m, 1) - 1) h.removeAt(gpa, 0);
        }
        try h.items.append(gpa, try gpa.dupe(u8, item));
        h.index = h.items.items.len - 1;
    }

    /// Replaces the current item (ranger's modify()).
    pub fn modify(h: *History, gpa: std.mem.Allocator, item: []const u8, unique: bool) !void {
        if (h.items.items.len > 0 and unique) {
            for (h.items.items, 0..) |s, i| {
                if (std.mem.eql(u8, s, item)) {
                    h.removeAt(gpa, i);
                    if (h.index > 0) h.index -= 1;
                    break;
                }
            }
        }
        if (h.index < h.items.items.len) {
            gpa.free(h.items.items[h.index]);
            h.items.items[h.index] = try gpa.dupe(u8, item);
        } else {
            try h.add(gpa, item);
        }
    }

    pub fn current(h: *const History) ?[]const u8 {
        if (h.items.items.len == 0) return null;
        return h.items.items[@min(h.index, h.items.items.len - 1)];
    }

    pub fn move(h: *History, n: isize) ?[]const u8 {
        if (h.items.items.len == 0) return null;
        const last: isize = @intCast(h.items.items.len - 1);
        const idx = std.math.clamp(@as(isize, @intCast(h.index)) + n, 0, last);
        h.index = @intCast(idx);
        return h.current();
    }

    /// Moves to the n-th next/previous item starting with `prefix`.
    pub fn search(h: *History, prefix: []const u8, n: isize) ?[]const u8 {
        if (n != 0 and prefix.len > 0) {
            const step: isize = if (n > 0) 1 else -1;
            var i: isize = @intCast(h.index);
            const start: usize = @intCast(@abs(n));
            var left = start;
            while (left > 0) {
                i += step;
                if (i < 0 or i >= @as(isize, @intCast(h.items.items.len))) break;
                if (std.mem.startsWith(u8, h.items.items[@intCast(i)], prefix)) left -= 1;
            }
            if (left != start) h.index = @intCast(std.math.clamp(i, 0, @as(isize, @intCast(h.items.items.len)) - 1));
        }
        return h.current();
    }

    pub fn fastForward(h: *History) void {
        h.index = if (h.items.items.len > 0) h.items.items.len - 1 else 0;
    }

    /// Replaces the past of this history with that of another (new tabs).
    pub fn rebase(h: *History, gpa: std.mem.Allocator, other: *const History) !void {
        const future_len = if (h.items.items.len == 0) 0 else h.items.items.len - h.index - 1;
        var merged: std.ArrayList([]u8) = .empty;
        errdefer merged.deinit(gpa);
        if (other.items.items.len > 0) {
            for (other.items.items[0..@min(other.index + 1, other.items.items.len)]) |s| try merged.append(gpa, try gpa.dupe(u8, s));
        }
        // keep our items from index onwards
        for (h.items.items, 0..) |s, i| {
            if (i < h.index) gpa.free(s) else try merged.append(gpa, s);
        }
        h.items.deinit(gpa);
        h.items = merged;
        if (h.maxlen) |m| {
            while (h.items.items.len > m) h.removeAt(gpa, 0);
        }
        h.index = if (h.items.items.len > future_len) h.items.items.len - future_len - 1 else 0;
    }
};

test "history" {
    const gpa = std.testing.allocator;
    var h: History = .{ .maxlen = 3, .unique = false };
    defer h.deinit(gpa);
    try h.add(gpa, "/a");
    try h.add(gpa, "/b");
    try h.add(gpa, "/c");
    try h.add(gpa, "/d");
    try std.testing.expectEqual(@as(usize, 3), h.len());
    try std.testing.expectEqualStrings("/c", h.move(-1).?);
    try std.testing.expectEqualStrings("/b", h.move(-5).?);
    try std.testing.expectEqualStrings("/d", h.move(5).?);
    var u: History = .{ .unique = true };
    defer u.deinit(gpa);
    try u.add(gpa, "ls");
    try u.add(gpa, "cd");
    try u.add(gpa, "ls");
    try std.testing.expectEqual(@as(usize, 2), u.len());
    try std.testing.expectEqualStrings("ls", u.current().?);
}
