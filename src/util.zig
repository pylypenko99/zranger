//! Miscellaneous helpers: number/size formatting, paths, shell quoting,
//! natural sort comparison.
const std = @import("std");
const unicode = @import("unicode.zig");
const sys = @import("sys.zig");

/// printf("%.{prec}g") compatible formatting of a non-negative float.
pub fn fmtG(buf: []u8, v_in: f64, prec: u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    fmtGW(&w, v_in, prec) catch {};
    return w.buffered();
}

fn fmtGW(w: *std.Io.Writer, v_in: f64, prec_in: u8) !void {
    const prec: i32 = if (prec_in == 0) 1 else prec_in;
    var v = v_in;
    if (v < 0) {
        try w.writeByte('-');
        v = -v;
    }
    if (v == 0) return w.writeByte('0');
    var exp: i32 = @intFromFloat(@floor(std.math.log10(v)));
    // round to `prec` significant digits
    var scale = std.math.pow(f64, 10, @floatFromInt(prec - 1 - exp));
    var scaled = @round(v * scale);
    if (scaled >= std.math.pow(f64, 10, @floatFromInt(prec))) {
        exp += 1;
        scale /= 10;
        scaled = @round(v * scale);
    }
    var digits_buf: [32]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{@as(u64, @intFromFloat(scaled))}) catch return;
    if (exp < -4 or exp >= prec) {
        // scientific: d.ddd e±XX
        try w.writeByte(digits[0]);
        var frac = digits[1..];
        while (frac.len > 0 and frac[frac.len - 1] == '0') frac = frac[0 .. frac.len - 1];
        if (frac.len > 0) {
            try w.writeByte('.');
            try w.writeAll(frac);
        }
        try w.writeByte('e');
        try w.writeByte(if (exp < 0) '-' else '+');
        const ae: u32 = @intCast(if (exp < 0) -exp else exp);
        if (ae < 10) try w.writeByte('0');
        try w.print("{d}", .{ae});
        return;
    }
    // fixed notation
    const int_digits: i32 = exp + 1;
    if (int_digits <= 0) {
        try w.writeAll("0.");
        var z: i32 = 0;
        while (z < -int_digits) : (z += 1) try w.writeByte('0');
        var d = digits;
        while (d.len > 0 and d[d.len - 1] == '0') d = d[0 .. d.len - 1];
        try w.writeAll(d);
        return;
    }
    const idg: usize = @intCast(int_digits);
    if (idg >= digits.len) {
        try w.writeAll(digits);
        var z: usize = digits.len;
        while (z < idg) : (z += 1) try w.writeByte('0');
        return;
    }
    try w.writeAll(digits[0..idg]);
    var frac = digits[idg..];
    while (frac.len > 0 and frac[frac.len - 1] == '0') frac = frac[0 .. frac.len - 1];
    if (frac.len > 0) {
        try w.writeByte('.');
        try w.writeAll(frac);
    }
}

pub const SizeOpts = struct {
    binary: bool = false,
    bytes: bool = false,
    separator: []const u8 = " ",
};

/// ranger's human_readable(): "54 B", "1.5 k", "1.07 G" ...
pub fn humanReadable(buf: []u8, count: u64, opts: SizeOpts) []const u8 {
    if (count == 0) return "0";
    if (opts.bytes) return std.fmt.bufPrint(buf, "{d}", .{count}) catch "?";
    const prefixes_dec = [_][]const u8{ "B", "k", "M", "G", "T", "P" };
    const prefixes_bin = [_][]const u8{ "B", "Ki", "Mi", "Gi", "Ti", "Pi" };
    const unit: f64 = if (opts.binary) 1024 else 1000;
    var v: f64 = @floatFromInt(count);
    var ind: usize = 0;
    while (v >= unit) {
        v /= unit;
        ind += 1;
    }
    if (ind >= prefixes_dec.len) return ">9000";
    var nb: [32]u8 = undefined;
    const num = fmtG(&nb, v, if (v < 1000) 3 else 4);
    const pre = if (opts.binary) prefixes_bin[ind] else prefixes_dec[ind];
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ num, opts.separator, pre }) catch "?";
}

// ---------------------------------------------------------------------------
// Paths

/// Normalizes an absolute path: collapses `//`, `.` and `..`.
pub fn normalize(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |p| {
        if (std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(gpa, p);
    }
    if (parts.items.len == 0) return gpa.dupe(u8, "/");
    var out: std.ArrayList(u8) = .empty;
    for (parts.items) |p| {
        try out.append(gpa, '/');
        try out.appendSlice(gpa, p);
    }
    return out.toOwnedSlice(gpa);
}

/// Joins `base` and `rel` (rel may be absolute) and normalizes the result.
pub fn resolve(gpa: std.mem.Allocator, base: []const u8, rel: []const u8) ![]u8 {
    if (rel.len > 0 and rel[0] == '/') return normalize(gpa, rel);
    const joined = try std.mem.concat(gpa, u8, &.{ base, "/", rel });
    defer gpa.free(joined);
    return normalize(gpa, joined);
}

/// Simple join without normalization.
pub fn join(gpa: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    if (dir.len > 0 and dir[dir.len - 1] == '/') return std.mem.concat(gpa, u8, &.{ dir, name });
    return std.mem.concat(gpa, u8, &.{ dir, "/", name });
}

pub fn joinBuf(buf: []u8, dir: []const u8, name: []const u8) ![]u8 {
    if (dir.len > 0 and dir[dir.len - 1] == '/') return std.fmt.bufPrint(buf, "{s}{s}", .{ dir, name });
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name });
}

pub fn dirname(path: []const u8) []const u8 {
    if (path.len <= 1) return "/";
    var p = path;
    while (p.len > 1 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    const idx = std.mem.findScalarLast(u8, p, '/') orelse return ".";
    if (idx == 0) return "/";
    return p[0..idx];
}

pub fn basename(path: []const u8) []const u8 {
    var p = path;
    while (p.len > 1 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    if (std.mem.eql(u8, p, "/")) return "";
    const idx = std.mem.findScalarLast(u8, p, '/') orelse return p;
    return p[idx + 1 ..];
}

/// Extension without dot, as ranger's fsobject.extension (lower case not applied).
pub fn extension(name: []const u8) []const u8 {
    const idx = std.mem.findScalarLast(u8, name, '.') orelse return "";
    if (idx == 0) return "";
    return name[idx + 1 ..];
}

/// Name without the last extension (os.path.splitext()[0]).
pub fn stem(name: []const u8) []const u8 {
    const idx = std.mem.findScalarLast(u8, name, '.') orelse return name;
    if (idx == 0) return name;
    return name[0..idx];
}

/// Expands a leading `~` or `~/`.
pub fn expandTilde(gpa: std.mem.Allocator, path: []const u8, home: []const u8) ![]u8 {
    if (std.mem.eql(u8, path, "~")) return gpa.dupe(u8, home);
    if (std.mem.startsWith(u8, path, "~/")) return std.mem.concat(gpa, u8, &.{ home, path[1..] });
    return gpa.dupe(u8, path);
}

pub fn isUnder(path: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, dir, "/")) return path.len > 1 and path[0] == '/';
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

/// ranger's get_safe_path: appends "_" or "_N" until the path is free.
pub fn safePath(gpa: std.mem.Allocator, dst: []const u8) ![]u8 {
    if (!sys.exists(dst)) return gpa.dupe(u8, dst);
    var base: []u8 = undefined;
    if (!std.mem.endsWith(u8, dst, "_")) {
        base = try std.mem.concat(gpa, u8, &.{ dst, "_" });
        if (!sys.exists(base)) return base;
    } else base = try gpa.dupe(u8, dst);
    defer gpa.free(base);
    var n: usize = 0;
    while (true) : (n += 1) {
        const candidate = try gpa.print("{s}{d}", .{ base, n });
        if (!sys.exists(candidate)) return candidate;
        gpa.free(candidate);
    }
}

/// paste_ext's make_safe_path: like safePath but keeps the extension
/// ("a.txt" -> "a_.txt" -> "a_0.txt" ...).
pub fn safePathExt(gpa: std.mem.Allocator, dst: []const u8) ![]u8 {
    if (!sys.exists(dst)) return gpa.dupe(u8, dst);
    const ext = splitExt(dst);
    var name: []const u8 = dst[0 .. dst.len - ext.len];
    var owned: ?[]u8 = null;
    defer if (owned) |o| gpa.free(o);
    if (!std.mem.endsWith(u8, name, "_")) {
        owned = try std.mem.concat(gpa, u8, &.{ name, "_" });
        name = owned.?;
        const c = try std.mem.concat(gpa, u8, &.{ name, ext });
        if (!sys.exists(c)) return c;
        gpa.free(c);
    }
    var n: usize = 0;
    while (true) : (n += 1) {
        const c = try gpa.print("{s}{d}{s}", .{ name, n, ext });
        if (!sys.exists(c)) return c;
        gpa.free(c);
    }
}

/// The extension (with the dot) as Python's os.path.splitext finds it.
pub fn splitExt(p: []const u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, p, '.') orelse return "";
    var start: usize = 0;
    if (std.mem.findScalarLast(u8, p, '/')) |sep| {
        if (dot < sep) return "";
        start = sep + 1;
    }
    var i = start;
    while (i < dot) : (i += 1) {
        if (p[i] != '.') return p[dot..];
    }
    return "";
}

/// ranger's shell_escape: backslashes before shell metacharacters, or
/// single quotes when the string has characters that cannot be escaped.
pub fn shellEscape(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    var quote = false;
    while (it.nextCodepoint()) |cp| {
        if ((cp < 32 and cp != 9) or (cp >= 127 and cp < 256)) {
            quote = true;
            break;
        }
    }
    if (quote) {
        try out.append(gpa, '\'');
        for (s) |c| {
            if (c == '\'') try out.appendSlice(gpa, "'\\''") else try out.append(gpa, c);
        }
        try out.append(gpa, '\'');
        return;
    }
    for (s) |c| {
        if (std.mem.findScalar(u8, " '\"`&|;#$!()[]<>\t\\", c) != null) try out.append(gpa, '\\');
        try out.append(gpa, c);
    }
}

/// Quotes a string for /bin/sh using single quotes.
pub fn shellQuote(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var safe = s.len > 0;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "@%+=:,./-_", c) != null)) {
            safe = false;
            break;
        }
    }
    if (safe) return out.appendSlice(gpa, s);
    try out.append(gpa, '\'');
    for (s) |c| {
        if (c == '\'') {
            try out.appendSlice(gpa, "'\"'\"'");
        } else try out.append(gpa, c);
    }
    try out.append(gpa, '\'');
}

/// Splits a command line like Python's shlex.split (quotes and backslashes).
pub fn shellSplit(gpa: std.mem.Allocator, s: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |x| gpa.free(x);
        out.deinit(gpa);
    }
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(gpa);
    var in_word = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        switch (c) {
            ' ', '\t', '\n' => {
                if (in_word) {
                    try out.append(gpa, try cur.toOwnedSlice(gpa));
                    in_word = false;
                }
            },
            '\'' => {
                in_word = true;
                i += 1;
                while (i < s.len and s[i] != '\'') : (i += 1) try cur.append(gpa, s[i]);
            },
            '"' => {
                in_word = true;
                i += 1;
                while (i < s.len and s[i] != '"') : (i += 1) {
                    if (s[i] == '\\' and i + 1 < s.len and std.mem.findScalar(u8, "\\\"$`", s[i + 1]) != null) i += 1;
                    try cur.append(gpa, s[i]);
                }
            },
            '\\' => {
                in_word = true;
                if (i + 1 < s.len) {
                    i += 1;
                    try cur.append(gpa, s[i]);
                }
            },
            else => {
                in_word = true;
                try cur.append(gpa, c);
            },
        }
    }
    if (in_word) try out.append(gpa, try cur.toOwnedSlice(gpa));
    return out.toOwnedSlice(gpa);
}

pub fn freeStrings(gpa: std.mem.Allocator, list: []const []u8) void {
    for (list) |x| gpa.free(x);
    gpa.free(list);
}

/// Replaces control characters (that would break the display) by '?'.
pub fn sanitizeInto(buf: []u8, s: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < buf.len) {
        const d = unicode.decode(s, i);
        if (unicode.isControl(d.cp) or d.cp == 0xFFFD) {
            buf[n] = '?';
            n += 1;
        } else {
            if (n + d.len > buf.len) break;
            @memcpy(buf[n .. n + d.len], s[i .. i + d.len]);
            n += d.len;
        }
        i += d.len;
    }
    return buf[0..n];
}

pub fn needsSanitize(s: []const u8) bool {
    for (s) |c| if (c < 0x20 or c == 0x7f or c >= 0x80) {
        if (c >= 0x80) {
            // check UTF-8 validity / C1 controls
            if (!std.unicode.utf8ValidateSlice(s)) return true;
            var i: usize = 0;
            while (i < s.len) {
                const d = unicode.decode(s, i);
                if (unicode.isControl(d.cp)) return true;
                i += d.len;
            }
            return false;
        }
        return true;
    };
    return false;
}

// ---------------------------------------------------------------------------
// Natural sort (ranger's basename_natural)

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// Compares two names the way ranger's natural sort does: runs of digits are
/// compared by numeric value and sort as if they were the character '0';
/// everything else compares by code point.
pub fn naturalOrder(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const da = isDigit(a[i]);
        const db = isDigit(b[j]);
        if (da and db) {
            // compare numbers by value: skip leading zeros, then length, then digits
            var ie = i;
            while (ie < a.len and isDigit(a[ie])) ie += 1;
            var je = j;
            while (je < b.len and isDigit(b[je])) je += 1;
            var ai = i;
            while (ai + 1 < ie and a[ai] == '0') ai += 1;
            var bj = j;
            while (bj + 1 < je and b[bj] == '0') bj += 1;
            const la = ie - ai;
            const lb = je - bj;
            if (la != lb) return std.math.order(la, lb);
            const o = std.mem.order(u8, a[ai..ie], b[bj..je]);
            if (o != .eq) return o;
            i = ie;
            j = je;
            continue;
        }
        const ca: u21 = if (da) '0' else unicode.decode(a, i).cp;
        const cb: u21 = if (db) '0' else unicode.decode(b, j).cp;
        if (ca != cb) return std.math.order(ca, cb);
        // equal non-digit chars
        if (da or db) {
            // one side is a number, the other the literal '0'?? cannot happen,
            // since a literal '0' is a digit; but keep the loop progressing.
            return if (da) .lt else .gt;
        }
        i += unicode.decode(a, i).len;
        j += unicode.decode(b, j).len;
    }
    return std.math.order(a.len - i, b.len - j);
}

/// Byte-wise order with UTF-8 code point semantics (same as Python str order).
pub fn cpOrder(a: []const u8, b: []const u8) std.math.Order {
    return std.mem.order(u8, a, b);
}

pub fn parseBool(s: []const u8) ?bool {
    const v = std.mem.trim(u8, s, " \t");
    if (std.ascii.eqlIgnoreCase(v, "true") or std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "yes") or std.ascii.eqlIgnoreCase(v, "on")) return true;
    if (std.ascii.eqlIgnoreCase(v, "false") or std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "no") or std.ascii.eqlIgnoreCase(v, "off")) return false;
    return null;
}

/// Parses an octal or symbolic chmod argument against an existing mode.
pub fn applyChmod(spec: []const u8, mode: u32) ?u32 {
    if (spec.len == 0) return null;
    if (std.fmt.parseInt(u32, spec, 8)) |v| {
        return (mode & ~@as(u32, 0o7777)) | (v & 0o7777);
    } else |_| {}
    var m = mode;
    var clauses = std.mem.splitScalar(u8, spec, ',');
    while (clauses.next()) |clause| {
        var i: usize = 0;
        var who: u32 = 0;
        while (i < clause.len and std.mem.findScalar(u8, "ugoa", clause[i]) != null) : (i += 1) {
            who |= switch (clause[i]) {
                'u' => 0o4700,
                'g' => 0o2070,
                'o' => 0o1007,
                else => 0o7777,
            };
        }
        if (who == 0) who = 0o7777; // like `a` (umask ignored)
        if (i >= clause.len) return null;
        while (i < clause.len) {
            const op = clause[i];
            if (op != '+' and op != '-' and op != '=') return null;
            i += 1;
            var perm: u32 = 0;
            while (i < clause.len and std.mem.findScalar(u8, "rwxXst", clause[i]) != null) : (i += 1) {
                perm |= switch (clause[i]) {
                    'r' => 0o444,
                    'w' => 0o222,
                    'x' => 0o111,
                    'X' => if (m & 0o40000 != 0 or m & 0o111 != 0) @as(u32, 0o111) else 0,
                    's' => 0o6000,
                    't' => 0o1000,
                    else => 0,
                };
            }
            const mask = perm & who;
            switch (op) {
                '+' => m |= mask,
                '-' => m &= ~mask,
                '=' => m = (m & ~(who & 0o7777)) | mask,
                else => {},
            }
        }
    }
    return m;
}

test "fmtG / humanReadable" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("54 B", humanReadable(&b, 54, .{}));
    try std.testing.expectEqualStrings("1.5 k", humanReadable(&b, 1500, .{}));
    try std.testing.expectEqualStrings("1.07 G", humanReadable(&b, (1 << 20) * 1023, .{}));
    try std.testing.expectEqualStrings("1023 Mi", humanReadable(&b, (1 << 20) * 1023, .{ .binary = true }));
    try std.testing.expectEqualStrings("1.46 Ki", humanReadable(&b, 1500, .{ .binary = true }));
    try std.testing.expectEqualStrings("4.1 k", humanReadable(&b, 4096, .{}));
    try std.testing.expectEqualStrings("0", humanReadable(&b, 0, .{}));
    try std.testing.expectEqualStrings("12.3", fmtG(&b, 12.34, 3));
    try std.testing.expectEqualStrings("100", fmtG(&b, 100, 3));
}

test "paths" {
    const a = std.testing.allocator;
    const n = try normalize(a, "/a/b/../c/./d//");
    defer a.free(n);
    try std.testing.expectEqualStrings("/a/c/d", n);
    try std.testing.expectEqualStrings("/a", dirname("/a/b"));
    try std.testing.expectEqualStrings("/", dirname("/a"));
    try std.testing.expectEqualStrings("b", basename("/a/b"));
    try std.testing.expectEqualStrings("gz", extension("x.tar.gz"));
    try std.testing.expectEqualStrings("", extension(".bashrc"));
}

test "natural order" {
    try std.testing.expect(naturalOrder("file2", "file10") == .lt);
    try std.testing.expect(naturalOrder("file10", "file2") == .gt);
    try std.testing.expect(naturalOrder("a", "b") == .lt);
    try std.testing.expect(naturalOrder("1abc", "abc") == .lt);
}

test "chmod" {
    try std.testing.expectEqual(@as(?u32, 0o100755), applyChmod("755", 0o100644));
    try std.testing.expectEqual(@as(?u32, 0o100744), applyChmod("u+x", 0o100644));
    try std.testing.expectEqual(@as(?u32, 0o100600), applyChmod("go-r", 0o100644));
}

test "shellSplit" {
    const a = std.testing.allocator;
    const parts = try shellSplit(a, "echo 'a b' \"c\\\"d\" e\\ f");
    defer freeStrings(a, parts);
    try std.testing.expectEqual(@as(usize, 4), parts.len);
    try std.testing.expectEqualStrings("a b", parts[1]);
    try std.testing.expectEqualStrings("c\"d", parts[2]);
    try std.testing.expectEqualStrings("e f", parts[3]);
}
