//! ranger's Direction: parses movement keywords (down/up/left/right/to,
//! absolute, pages, percentage, cycle, one_indexed) and computes positions.
const std = @import("std");

pub const Direction = struct {
    down_v: ?f64 = null,
    up_v: ?f64 = null,
    right_v: ?f64 = null,
    left_v: ?f64 = null,
    absolute_v: ?bool = null,
    relative_v: ?bool = null,
    pages_v: bool = false,
    percentage_v: bool = false,
    cycle_v: bool = false,
    one_indexed_v: bool = false,
    move_cycles: i64 = 0,

    pub fn fromKeywords(kw: []const KV) Direction {
        var d: Direction = .{};
        for (kw) |p| d.setKeyword(p.key, p.value);
        return d;
    }

    pub const KV = struct { key: []const u8, value: []const u8 };

    pub fn setKeyword(d: *Direction, key: []const u8, value: []const u8) void {
        const num = parseNum(value);
        const b = parseBoolish(value);
        if (std.mem.eql(u8, key, "down")) d.down_v = num else if (std.mem.eql(u8, key, "up")) d.up_v = num else if (std.mem.eql(u8, key, "right")) d.right_v = num else if (std.mem.eql(u8, key, "left")) d.left_v = num else if (std.mem.eql(u8, key, "to")) {
            d.down_v = num;
            d.absolute_v = true;
        } else if (std.mem.eql(u8, key, "absolute")) d.absolute_v = b else if (std.mem.eql(u8, key, "relative")) d.relative_v = b else if (std.mem.eql(u8, key, "pages")) d.pages_v = b orelse false else if (std.mem.eql(u8, key, "percentage")) d.percentage_v = b orelse false else if (std.mem.eql(u8, key, "cycle")) d.cycle_v = b orelse false else if (std.mem.eql(u8, key, "one_indexed")) d.one_indexed_v = b orelse false;
    }

    fn parseNum(v: []const u8) ?f64 {
        if (std.ascii.eqlIgnoreCase(v, "true")) return 1;
        if (std.ascii.eqlIgnoreCase(v, "false")) return 0;
        return std.fmt.parseFloat(f64, v) catch null;
    }

    fn parseBoolish(v: []const u8) ?bool {
        if (std.ascii.eqlIgnoreCase(v, "true") or std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "on") or std.ascii.eqlIgnoreCase(v, "yes")) return true;
        if (std.ascii.eqlIgnoreCase(v, "false") or std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "off") or std.ascii.eqlIgnoreCase(v, "no")) return false;
        return null;
    }

    pub fn down(d: *const Direction) f64 {
        if (d.down_v) |v| return v;
        if (d.up_v) |v| return -v;
        return 0;
    }

    pub fn right(d: *const Direction) f64 {
        if (d.right_v) |v| return v;
        if (d.left_v) |v| return -v;
        return 0;
    }

    pub fn left(d: *const Direction) f64 {
        return -d.right();
    }

    pub fn hasLeft(d: *const Direction) bool {
        return d.left_v != null;
    }

    pub fn hasRight(d: *const Direction) bool {
        return d.right_v != null;
    }

    pub fn vertical(d: *const Direction) bool {
        return d.down_v != null or d.up_v != null;
    }

    pub fn absolute(d: *const Direction) bool {
        if (d.absolute_v) |a| return a;
        if (d.relative_v) |r| return !r;
        return false;
    }

    pub fn multiply(d: *Direction, n: f64) void {
        if (d.down_v) |*v| v.* *= n;
        if (d.up_v) |*v| v.* *= n;
        if (d.right_v) |*v| v.* *= n;
        if (d.left_v) |*v| v.* *= n;
    }

    /// Port of Direction.move(): returns the new position.
    pub fn move(d: *Direction, direction: f64, override: ?f64, minimum: f64, maximum: f64, current: f64, pagesize: f64, offset: f64) i64 {
        var pos = direction;
        if (override) |o| {
            if (d.absolute()) {
                pos = if (d.one_indexed_v) o - 1 else o;
            } else {
                pos *= o;
            }
        }
        if (d.pages_v) {
            pos *= pagesize;
        } else if (d.percentage_v) {
            pos *= maximum / 100.0;
        }
        if (d.absolute()) {
            if (pos < minimum) pos += maximum;
        } else {
            pos += current;
        }
        var ret: f64 = undefined;
        if (d.cycle_v) {
            const span = maximum + offset - minimum;
            if (span <= 0) return @intFromFloat(minimum);
            const cycles = @floor(pos / span);
            d.move_cycles = @intFromFloat(cycles);
            ret = minimum + (pos - cycles * span);
        } else {
            ret = @max(@min(pos, maximum + offset - 1), minimum);
        }
        if (direction < 0) return @intFromFloat(@ceil(ret));
        return @intFromFloat(@trunc(ret));
    }

    /// Port of Direction.select(): returns (new position, start, end) where
    /// [start, end) is the selected range of the list.
    pub fn select(d: *Direction, list_len: usize, current: usize, pagesize: usize, override: ?f64, offset: usize) struct { pos: usize, start: usize, end: usize } {
        const dest_i = d.move(d.down(), override, 0, @floatFromInt(list_len + 1), @floatFromInt(current), @floatFromInt(pagesize), 0);
        const dest: usize = @intCast(@max(0, dest_i));
        const lo = @min(current, dest);
        const hi = @min(@max(current, dest) + offset, list_len);
        const pos_i = @as(i64, @intCast(dest + offset)) - 1;
        return .{ .pos = @intCast(@max(0, pos_i)), .start = @min(lo, list_len), .end = hi };
    }
};

test "direction" {
    var d: Direction = .{ .pages_v = true };
    try std.testing.expectEqual(@as(i64, 3), d.move(3, null, 0, 9999, 0, 1, 0));
    try std.testing.expectEqual(@as(i64, 5), d.move(3, null, 0, 9999, 2, 1, 0));
    try std.testing.expectEqual(@as(i64, 15), d.move(3, null, 0, 9999, 0, 5, 0));
    try std.testing.expectEqual(@as(i64, 9), d.move(3, null, 0, 10, 0, 5, 0));
    try std.testing.expectEqual(@as(i64, 18), d.move(9, 2, 0, 9999, 0, 1, 0));
    var to = Direction.fromKeywords(&.{.{ .key = "to", .value = "-1" }});
    try std.testing.expectEqual(@as(i64, 9), to.move(to.down(), null, 0, 10, 4, 1, 0));
    var cyc: Direction = .{ .down_v = 1, .cycle_v = true };
    try std.testing.expectEqual(@as(i64, 0), cyc.move(1, null, 0, 10, 9, 1, 0));
    try std.testing.expectEqual(@as(i64, 1), cyc.move_cycles);
}
