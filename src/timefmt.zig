//! Local time conversion (TZif + POSIX TZ rules) and strftime-like formatting.
const std = @import("std");
const sys = @import("sys.zig");

pub const Civil = struct {
    year: i32,
    month: u8, // 1..12
    day: u8, // 1..31
    hour: u8,
    min: u8,
    sec: u8,
    wday: u8, // 0 = Sunday
    yday: u16, // 0..365
};

/// Days since 1970-01-01 -> civil date (Howard Hinnant's algorithm).
pub fn civilFromDays(days: i64) struct { y: i32, m: u8, d: u8 } {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d: u8 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{ .y = @intCast(if (m <= 2) y + 1 else y), .m = m, .d = d };
}

pub fn daysFromCivil(y_in: i32, m: u8, d: u8) i64 {
    const y: i64 = if (m <= 2) @as(i64, y_in) - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mi: i64 = m;
    const doy = @divFloor(153 * (if (mi > 2) mi - 3 else mi + 9) + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn isLeap(y: i32) bool {
    return (@mod(y, 4) == 0 and @mod(y, 100) != 0) or @mod(y, 400) == 0;
}

pub fn civil(t: i64) Civil {
    const days = @divFloor(t, 86400);
    const secs: i64 = t - days * 86400;
    const c = civilFromDays(days);
    const jan1 = daysFromCivil(c.y, 1, 1);
    return .{
        .year = c.y,
        .month = c.m,
        .day = c.d,
        .hour = @intCast(@divFloor(secs, 3600)),
        .min = @intCast(@mod(@divFloor(secs, 60), 60)),
        .sec = @intCast(@mod(secs, 60)),
        .wday = @intCast(@mod(days + 4, 7)),
        .yday = @intCast(days - jan1),
    };
}

// ---------------------------------------------------------------------------
// POSIX TZ rules, e.g. "EET-2EEST,M3.5.0/3,M10.5.0/4"

const RuleDate = union(enum) {
    julian1: u16, // Jn, 1..365, Feb 29 never counted
    julian0: u16, // n, 0..365
    mwd: struct { m: u8, w: u8, d: u8 },
};

const PosixRule = struct {
    std_offset: i32, // seconds east of UTC
    dst_offset: ?i32 = null,
    start: RuleDate = .{ .mwd = .{ .m = 3, .w = 2, .d = 0 } },
    start_time: i32 = 7200,
    end: RuleDate = .{ .mwd = .{ .m = 11, .w = 1, .d = 0 } },
    end_time: i32 = 7200,

    fn ruleDay(rd: RuleDate, year: i32) i64 {
        const jan1 = daysFromCivil(year, 1, 1);
        switch (rd) {
            .julian1 => |n| {
                var d: i64 = n - 1;
                if (isLeap(year) and n >= 60) d += 1;
                return jan1 + d;
            },
            .julian0 => |n| return jan1 + n,
            .mwd => |x| {
                const first = daysFromCivil(year, x.m, 1);
                const wd_first: i64 = @mod(first + 4, 7);
                var day = first + @mod(@as(i64, x.d) - wd_first + 7, 7);
                day += @as(i64, x.w - 1) * 7;
                // week 5 means "last"
                const mdays: i64 = switch (x.m) {
                    1, 3, 5, 7, 8, 10, 12 => 31,
                    4, 6, 9, 11 => 30,
                    else => if (isLeap(year)) 29 else 28,
                };
                while (day >= first + mdays) day -= 7;
                return day;
            },
        }
    }

    fn offsetAt(r: PosixRule, utc: i64) i32 {
        const dst = r.dst_offset orelse return r.std_offset;
        const year = civil(utc + r.std_offset).year;
        // transition times in UTC
        const start = ruleDay(r.start, year) * 86400 + r.start_time - r.std_offset;
        const end = ruleDay(r.end, year) * 86400 + r.end_time - dst;
        const in_dst = if (start < end) (utc >= start and utc < end) else !(utc >= end and utc < start);
        return if (in_dst) dst else r.std_offset;
    }
};

const RuleParser = struct {
    s: []const u8,
    i: usize = 0,

    fn name(p: *RuleParser) bool {
        if (p.i < p.s.len and p.s[p.i] == '<') {
            const end = std.mem.findScalarPos(u8, p.s, p.i, '>') orelse return false;
            p.i = end + 1;
            return true;
        }
        const st = p.i;
        while (p.i < p.s.len and std.ascii.isAlphabetic(p.s[p.i])) p.i += 1;
        return p.i - st >= 3;
    }

    fn num(p: *RuleParser) ?i32 {
        const st = p.i;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
        if (st == p.i) return null;
        return std.fmt.parseInt(i32, p.s[st..p.i], 10) catch null;
    }

    /// [+-]hh[:mm[:ss]] -> seconds
    fn time(p: *RuleParser) ?i32 {
        var sign: i32 = 1;
        if (p.i < p.s.len and (p.s[p.i] == '+' or p.s[p.i] == '-')) {
            if (p.s[p.i] == '-') sign = -1;
            p.i += 1;
        }
        const h = p.num() orelse return null;
        var t = h * 3600;
        if (p.i < p.s.len and p.s[p.i] == ':') {
            p.i += 1;
            t += (p.num() orelse 0) * 60;
            if (p.i < p.s.len and p.s[p.i] == ':') {
                p.i += 1;
                t += p.num() orelse 0;
            }
        }
        return sign * t;
    }

    fn date(p: *RuleParser) ?RuleDate {
        if (p.i >= p.s.len) return null;
        if (p.s[p.i] == 'M') {
            p.i += 1;
            const m = p.num() orelse return null;
            if (p.i >= p.s.len or p.s[p.i] != '.') return null;
            p.i += 1;
            const w = p.num() orelse return null;
            if (p.i >= p.s.len or p.s[p.i] != '.') return null;
            p.i += 1;
            const d = p.num() orelse return null;
            if (m < 1 or m > 12 or w < 1 or w > 5 or d < 0 or d > 6) return null;
            return .{ .mwd = .{ .m = @intCast(m), .w = @intCast(w), .d = @intCast(d) } };
        }
        if (p.s[p.i] == 'J') {
            p.i += 1;
            return .{ .julian1 = @intCast(p.num() orelse return null) };
        }
        return .{ .julian0 = @intCast(p.num() orelse return null) };
    }
};

fn parsePosix(s: []const u8) ?PosixRule {
    var p: RuleParser = .{ .s = s };
    if (!p.name()) return null;
    const off = p.time() orelse return null;
    var r: PosixRule = .{ .std_offset = -off };
    if (p.i >= p.s.len) return r;
    if (!p.name()) return r;
    r.dst_offset = r.std_offset + 3600;
    if (p.i < p.s.len and p.s[p.i] != ',') {
        if (p.time()) |o| r.dst_offset = -o;
    }
    if (p.i < p.s.len and p.s[p.i] == ',') {
        p.i += 1;
        r.start = p.date() orelse return r;
        if (p.i < p.s.len and p.s[p.i] == '/') {
            p.i += 1;
            r.start_time = p.time() orelse 7200;
        }
        if (p.i < p.s.len and p.s[p.i] == ',') {
            p.i += 1;
            r.end = p.date() orelse return r;
            if (p.i < p.s.len and p.s[p.i] == '/') {
                p.i += 1;
                r.end_time = p.time() orelse 7200;
            }
        }
    }
    return r;
}

// ---------------------------------------------------------------------------

pub const Zone = struct {
    transitions: []i64 = &.{},
    offsets: []i32 = &.{}, // offset after each transition
    initial_offset: i32 = 0,
    rule: ?PosixRule = null,
    gpa: ?std.mem.Allocator = null,

    pub fn deinit(z: *Zone) void {
        if (z.gpa) |g| {
            g.free(z.transitions);
            g.free(z.offsets);
        }
    }

    pub fn offsetAt(z: *const Zone, utc: i64) i32 {
        const tr = z.transitions;
        if (tr.len == 0 or utc < tr[0]) {
            if (tr.len == 0) {
                if (z.rule) |r| return r.offsetAt(utc);
            }
            return z.initial_offset;
        }
        if (utc >= tr[tr.len - 1]) {
            if (z.rule) |r| return r.offsetAt(utc);
            return z.offsets[tr.len - 1];
        }
        var lo: usize = 0;
        var hi: usize = tr.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (tr[mid] <= utc) lo = mid else hi = mid;
        }
        return z.offsets[lo];
    }

    pub fn local(z: *const Zone, utc: i64) Civil {
        return civil(utc + z.offsetAt(utc));
    }
};

fn be32(b: []const u8) i32 {
    return std.mem.readInt(i32, b[0..4], .big);
}
fn be64(b: []const u8) i64 {
    return std.mem.readInt(i64, b[0..8], .big);
}

/// Parses a TZif file (v1/v2/v3).
fn parseTzif(gpa: std.mem.Allocator, data: []const u8) !Zone {
    if (data.len < 44 or !std.mem.eql(u8, data[0..4], "TZif")) return error.Invalid;
    const version = data[4];
    var off: usize = 0;
    var time_size: usize = 4;
    const Counts = struct { isutc: usize, isstd: usize, leap: usize, time: usize, typ: usize, chars: usize };
    var c: Counts = undefined;
    const readCounts = struct {
        fn f(d: []const u8, o: usize) Counts {
            return .{
                .isutc = @intCast(be32(d[o + 20 ..])),
                .isstd = @intCast(be32(d[o + 24 ..])),
                .leap = @intCast(be32(d[o + 28 ..])),
                .time = @intCast(be32(d[o + 32 ..])),
                .typ = @intCast(be32(d[o + 36 ..])),
                .chars = @intCast(be32(d[o + 40 ..])),
            };
        }
    }.f;
    c = readCounts(data, 0);
    if (version >= '2') {
        // skip v1 block
        const v1len = 44 + c.time * 5 + c.typ * 6 + c.chars + c.leap * 8 + c.isstd + c.isutc;
        if (data.len < v1len + 44) return error.Invalid;
        off = v1len;
        c = readCounts(data, off);
        time_size = 8;
    }
    var p = off + 44;
    const need = c.time * time_size + c.time + c.typ * 6 + c.chars + c.leap * (time_size + 4) + c.isstd + c.isutc;
    if (data.len < p + need) return error.Invalid;
    const times = data[p .. p + c.time * time_size];
    p += c.time * time_size;
    const idxs = data[p .. p + c.time];
    p += c.time;
    const types = data[p .. p + c.typ * 6];
    p += c.typ * 6 + c.chars + c.leap * (time_size + 4) + c.isstd + c.isutc;
    var z: Zone = .{ .gpa = gpa };
    z.transitions = try gpa.alloc(i64, c.time);
    z.offsets = try gpa.alloc(i32, c.time);
    var i: usize = 0;
    while (i < c.time) : (i += 1) {
        z.transitions[i] = if (time_size == 8) be64(times[i * 8 ..]) else be32(times[i * 4 ..]);
        const ti = idxs[i];
        z.offsets[i] = if (ti < c.typ) be32(types[@as(usize, ti) * 6 ..]) else 0;
    }
    // initial: first non-DST type
    z.initial_offset = if (c.typ > 0) be32(types[0..]) else 0;
    var t: usize = 0;
    while (t < c.typ) : (t += 1) {
        if (types[t * 6 + 4] == 0) {
            z.initial_offset = be32(types[t * 6 ..]);
            break;
        }
    }
    if (version >= '2' and p < data.len and data[p] == '\n') {
        const end = std.mem.findScalarPos(u8, data, p + 1, '\n') orelse data.len;
        z.rule = parsePosix(data[p + 1 .. end]);
    }
    return z;
}

pub fn loadZone(gpa: std.mem.Allocator, tz_env: ?[]const u8) Zone {
    var path_buf: [512]u8 = undefined;
    var path: []const u8 = "/etc/localtime";
    if (tz_env) |tz_raw| {
        var tz = tz_raw;
        if (tz.len > 0 and tz[0] == ':') tz = tz[1..];
        if (tz.len == 0) return .{};
        if (tz[0] == '/') {
            path = tz;
        } else if (std.mem.findScalar(u8, tz, ',') == null and std.mem.findAny(u8, tz, "0123456789") == null) {
            path = std.fmt.bufPrint(&path_buf, "/usr/share/zoneinfo/{s}", .{tz}) catch "/etc/localtime";
        } else {
            if (parsePosix(tz)) |r| return .{ .rule = r };
            path = std.fmt.bufPrint(&path_buf, "/usr/share/zoneinfo/{s}", .{tz}) catch "/etc/localtime";
        }
    }
    const data = sys.readFile(gpa, path, 1 << 20) catch return .{};
    defer gpa.free(data);
    return parseTzif(gpa, data) catch .{};
}

// ---------------------------------------------------------------------------
// Formatting

const month_abbr = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const day_abbr = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };

/// Minimal strftime supporting %Y %m %d %H %M %S %b %a %e %-d %y %j %%.
pub fn strftime(buf: []u8, fmt: []const u8, c: Civil) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] != '%' or i + 1 >= fmt.len) {
            w.writeByte(fmt[i]) catch break;
            continue;
        }
        i += 1;
        var no_pad = false;
        if (fmt[i] == '-' and i + 1 < fmt.len) {
            no_pad = true;
            i += 1;
        }
        const r = switch (fmt[i]) {
            'Y' => w.print("{d}", .{c.year}),
            'y' => w.print("{d:0>2}", .{@as(u32, @intCast(@mod(c.year, 100)))}),
            'm' => if (no_pad) w.print("{d}", .{c.month}) else w.print("{d:0>2}", .{c.month}),
            'd' => if (no_pad) w.print("{d}", .{c.day}) else w.print("{d:0>2}", .{c.day}),
            'e' => w.print("{d: >2}", .{c.day}),
            'H' => if (no_pad) w.print("{d}", .{c.hour}) else w.print("{d:0>2}", .{c.hour}),
            'M' => w.print("{d:0>2}", .{c.min}),
            'S' => w.print("{d:0>2}", .{c.sec}),
            'b', 'h' => w.writeAll(month_abbr[c.month - 1]),
            'a' => w.writeAll(day_abbr[c.wday]),
            'j' => w.print("{d:0>3}", .{c.yday + 1}),
            '%' => w.writeByte('%'),
            else => w.writeByte(fmt[i]),
        };
        r catch break;
    }
    return w.buffered();
}

/// ranger's human_readable_time().
pub fn humanReadableTime(buf: []u8, zone: *const Zone, t: i64, now: i64) []const u8 {
    const c = zone.local(t);
    const n = zone.local(now);
    const dc = daysFromCivil(c.year, c.month, c.day);
    const dn = daysFromCivil(n.year, n.month, n.day);
    const diff = dn - dc;
    if (diff >= 365) return strftime(buf, "%-d %b %Y", c);
    if (diff >= 7) return strftime(buf, "%-d %b", c);
    if (diff >= 1) return strftime(buf, "%a", c);
    return strftime(buf, "%H:%M", c);
}

test "civil" {
    const c = civil(0);
    try std.testing.expectEqual(@as(i32, 1970), c.year);
    try std.testing.expectEqual(@as(u8, 4), c.wday);
    const c2 = civil(1700000000);
    try std.testing.expectEqual(@as(i32, 2023), c2.year);
    try std.testing.expectEqual(@as(u8, 11), c2.month);
    try std.testing.expectEqual(@as(u8, 14), c2.day);
    try std.testing.expectEqual(@as(i64, 19675), daysFromCivil(2023, 11, 14));
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("2023-11-14 22:13", strftime(&b, "%Y-%m-%d %H:%M", c2));
}

test "posix rule" {
    const r = parsePosix("EET-2EEST,M3.5.0/3,M10.5.0/4").?;
    // 2023-07-01 12:00 UTC -> summer time +3h
    try std.testing.expectEqual(@as(i32, 3 * 3600), r.offsetAt(1688212800));
    // 2023-01-15 -> winter +2h
    try std.testing.expectEqual(@as(i32, 2 * 3600), r.offsetAt(1673784000));
    const ny = parsePosix("EST5EDT,M3.2.0,M11.1.0").?;
    try std.testing.expectEqual(@as(i32, -4 * 3600), ny.offsetAt(1688212800));
}
