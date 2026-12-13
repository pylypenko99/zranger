//! Python's posixpath functions (os.path.split, join, normpath, relpath,
//! ...) with their exact semantics: ranger's tab completion and commands are
//! written in terms of them.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Split = struct { head: []const u8, tail: []const u8 };

/// os.path.split
pub fn split(p: []const u8) Split {
    const i = if (std.mem.findScalarLast(u8, p, '/')) |s| s + 1 else 0;
    var head = p[0..i];
    const tail = p[i..];
    // strip trailing slashes from head unless it is all slashes
    if (head.len > 0 and std.mem.trim(u8, head, "/").len > 0) {
        head = std.mem.trimEnd(u8, head, "/");
    }
    return .{ .head = head, .tail = tail };
}

pub fn dirname(p: []const u8) []const u8 {
    return split(p).head;
}

pub fn basename(p: []const u8) []const u8 {
    return split(p).tail;
}

pub fn isabs(p: []const u8) bool {
    return p.len > 0 and p[0] == '/';
}

/// os.path.join(a, b)
pub fn join(gpa: Allocator, a: []const u8, b: []const u8) ![]u8 {
    if (isabs(b) or a.len == 0) return gpa.dupe(u8, b);
    if (a[a.len - 1] == '/') return std.mem.concat(gpa, u8, &.{ a, b });
    return std.mem.concat(gpa, u8, &.{ a, "/", b });
}

/// os.path.normpath
pub fn normpath(gpa: Allocator, path: []const u8) ![]u8 {
    if (path.len == 0) return gpa.dupe(u8, ".");
    var initial: usize = if (path[0] == '/') 1 else 0;
    if (initial == 1 and std.mem.startsWith(u8, path, "//") and !std.mem.startsWith(u8, path, "///")) initial = 2;
    var comps: std.ArrayList([]const u8) = .empty;
    defer comps.deinit(gpa);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (!std.mem.eql(u8, comp, "..") or (initial == 0 and comps.items.len == 0) or
            (comps.items.len > 0 and std.mem.eql(u8, comps.items[comps.items.len - 1], "..")))
        {
            try comps.append(gpa, comp);
        } else if (comps.items.len > 0) {
            _ = comps.pop();
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, '/', initial);
    for (comps.items, 0..) |c, i| {
        if (i > 0) try out.append(gpa, '/');
        try out.appendSlice(gpa, c);
    }
    if (out.items.len == 0) try out.append(gpa, '.');
    return out.toOwnedSlice(gpa);
}

/// os.path.abspath relative to `cwd`.
pub fn abspath(gpa: Allocator, cwd: []const u8, p: []const u8) ![]u8 {
    const j = try join(gpa, cwd, p);
    defer gpa.free(j);
    return normpath(gpa, j);
}

/// os.path.relpath(path, start) with the process directory `cwd`.
pub fn relpath(gpa: Allocator, cwd: []const u8, path: []const u8, start: []const u8) ![]u8 {
    const ap = try abspath(gpa, cwd, path);
    defer gpa.free(ap);
    const as = try abspath(gpa, cwd, if (start.len == 0) "." else start);
    defer gpa.free(as);
    var pl: std.ArrayList([]const u8) = .empty;
    defer pl.deinit(gpa);
    var sl: std.ArrayList([]const u8) = .empty;
    defer sl.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, ap, '/');
    while (it.next()) |c| try pl.append(gpa, c);
    it = std.mem.tokenizeScalar(u8, as, '/');
    while (it.next()) |c| try sl.append(gpa, c);
    var i: usize = 0;
    while (i < pl.items.len and i < sl.items.len and std.mem.eql(u8, pl.items[i], sl.items[i])) i += 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var first = true;
    for (0..sl.items.len - i) |_| {
        if (!first) try out.append(gpa, '/');
        first = false;
        try out.appendSlice(gpa, "..");
    }
    for (pl.items[i..]) |c| {
        if (!first) try out.append(gpa, '/');
        first = false;
        try out.appendSlice(gpa, c);
    }
    if (out.items.len == 0) try out.append(gpa, '.');
    return out.toOwnedSlice(gpa);
}

/// Python's str.islower(): at least one cased character and no upper case.
pub fn isLowerStr(s: []const u8) bool {
    const unicode = @import("unicode.zig");
    var it = unicode.Iterator{ .s = s };
    var cased = false;
    while (it.next()) |cp| {
        if (unicode.isUpper(cp)) return false;
        if (unicode.isLower(cp)) cased = true;
    }
    return cased;
}

test "posixpath" {
    const t = std.testing;
    const a = t.allocator;
    try t.expectEqualStrings("a/b", split("a/b/c").head);
    try t.expectEqualStrings("", split("a/b/").tail);
    try t.expectEqualStrings("a/b", split("a/b/").head);
    try t.expectEqualStrings("/", split("/a").head);
    try t.expectEqualStrings("//", split("//a").head);
    try t.expectEqualStrings("", split("file").head);
    const cases = [_][2][]const u8{
        .{ "", "." },          .{ "/", "/" },         .{ "//", "//" },        .{ "///", "/" },
        .{ "a//b/../c", "a/c" }, .{ "../x", "../x" }, .{ "/../x", "/x" },    .{ "a/..", "." },
        .{ "./a/./b/", "a/b" },
    };
    for (cases) |c| {
        const n = try normpath(a, c[0]);
        defer a.free(n);
        try t.expectEqualStrings(c[1], n);
    }
    const r1 = try relpath(a, "/home/u", "/home/u/a/b", "/home/u");
    defer a.free(r1);
    try t.expectEqualStrings("a/b", r1);
    const r2 = try relpath(a, "/home/u", "/etc", "/home/u/x");
    defer a.free(r2);
    try t.expectEqualStrings("../../../etc", r2);
    const r3 = try relpath(a, "/", "/x", "/x");
    defer a.free(r3);
    try t.expectEqualStrings(".", r3);
    const j = try join(a, "/a/", "b");
    defer a.free(j);
    try t.expectEqualStrings("/a/b", j);
    try t.expect(isLowerStr("abc1"));
    try t.expect(!isLowerStr("aBc"));
    try t.expect(!isLowerStr("123"));
    try t.expect(isLowerStr("привіт"));
    try t.expect(!isLowerStr("Привіт"));
}
