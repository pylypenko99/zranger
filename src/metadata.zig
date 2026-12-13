//! ranger's metadata manager: per-directory `.metadata.json` files holding
//! string attributes (title, authors, year, ...) of the files next to them.
//! Used by the `metatitle` linemode and the `meta` / `prompt_metadata`
//! commands. Files are re-read when they change on disk.
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");

pub const FILE_NAME = ".metadata.json";

pub const Entry = struct {
    map: std.StringArrayHashMapUnmanaged([]u8) = .empty,

    /// The value of `key`; empty values count as missing (Python falsiness).
    pub fn get(e: *const Entry, key: []const u8) ?[]const u8 {
        const v = e.map.get(key) orelse return null;
        return if (v.len == 0) null else v;
    }

    fn deinit(e: *Entry, gpa: std.mem.Allocator) void {
        for (e.map.keys(), e.map.values()) |k, v| {
            gpa.free(k);
            gpa.free(v);
        }
        e.map.deinit(gpa);
    }
};

const MetaFile = struct {
    path: []u8,
    mtime: i64 = 0,
    exists: bool = false,
    checked_ms: i64 = 0,
    /// file name (full path or basename) -> attributes, in file order
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,

    fn clear(m: *MetaFile, gpa: std.mem.Allocator) void {
        for (m.entries.keys(), m.entries.values()) |k, *v| {
            gpa.free(k);
            v.deinit(gpa);
        }
        m.entries.clearRetainingCapacity();
    }

    fn destroy(m: *MetaFile, gpa: std.mem.Allocator) void {
        m.clear(gpa);
        m.entries.deinit(gpa);
        gpa.free(m.path);
        gpa.destroy(m);
    }
};

pub const Store = struct {
    files: std.StringHashMapUnmanaged(*MetaFile) = .empty,
    /// The last parse error (shown once by the caller).
    last_error: ?[]const u8 = null,

    pub fn deinit(s: *Store, gpa: std.mem.Allocator) void {
        var it = s.files.valueIterator();
        while (it.next()) |m| m.*.destroy(gpa);
        s.files.deinit(gpa);
    }

    /// Forgets everything (`:reset`).
    pub fn reset(s: *Store, gpa: std.mem.Allocator) void {
        s.deinit(gpa);
        s.files = .empty;
    }

    /// The attributes of `filename` (an absolute path), if any.
    pub fn lookup(s: *Store, gpa: std.mem.Allocator, filename: []const u8, deep: bool) ?*const Entry {
        var it = NameIter{ .base = util.dirname(filename), .deep = deep };
        var buf: [sys.PATH_MAX]u8 = undefined;
        while (it.next(&buf)) |metafile| {
            const m = s.content(gpa, metafile) orelse continue;
            if (m.entries.getPtr(filename)) |e| return e;
            if (m.entries.getPtr(util.basename(filename))) |e| return e;
        }
        return null;
    }

    /// ranger's set_metadata(filename, {key: value}); an empty value deletes
    /// the key.
    pub fn set(s: *Store, gpa: std.mem.Allocator, filename: []const u8, key: []const u8, value: []const u8, deep: bool) !void {
        var buf: [sys.PATH_MAX]u8 = undefined;
        var target: ?*MetaFile = null;
        var it = NameIter{ .base = util.dirname(filename), .deep = deep };
        var first: ?*MetaFile = null;
        while (it.next(&buf)) |metafile| {
            const m = s.content(gpa, metafile) orelse try s.slot(gpa, metafile);
            if (first == null) first = m;
            if (!deep) break;
            if (m.entries.contains(filename) or m.entries.contains(util.basename(filename))) {
                target = m;
                break;
            }
        }
        const m = target orelse first orelse return error.NotFound;
        var entry_key: []const u8 = filename;
        const entry: *Entry = if (m.entries.getPtr(filename)) |e| e else if (m.entries.getPtr(util.basename(filename))) |e| blk: {
            entry_key = util.basename(filename);
            break :blk e;
        } else blk: {
            entry_key = util.basename(filename);
            const k = try gpa.dupe(u8, entry_key);
            errdefer gpa.free(k);
            const gop = try m.entries.getOrPut(gpa, k);
            gop.value_ptr.* = .{};
            break :blk gop.value_ptr;
        };
        if (value.len == 0) {
            if (entry.map.fetchOrderedRemove(key)) |kv| {
                gpa.free(kv.key);
                gpa.free(kv.value);
            }
        } else {
            const v = try gpa.dupe(u8, value);
            errdefer gpa.free(v);
            if (entry.map.getPtr(key)) |old| {
                gpa.free(old.*);
                old.* = v;
            } else {
                const k = try gpa.dupe(u8, key);
                errdefer gpa.free(k);
                try entry.map.put(gpa, k, v);
            }
        }
        if (entry.map.count() == 0) {
            if (m.entries.fetchOrderedRemove(entry_key)) |kv| {
                var e = kv.value;
                e.deinit(gpa);
                gpa.free(kv.key);
            }
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try writeJson(gpa, &out, m);
        try sys.writeFileAtomic(m.path, out.items);
        m.exists = true;
        if (sys.stat(m.path)) |st| m.mtime = st.mtimeStamp() else |_| {}
    }

    fn slot(s: *Store, gpa: std.mem.Allocator, path: []const u8) !*MetaFile {
        if (s.files.get(path)) |m| return m;
        const m = try gpa.create(MetaFile);
        errdefer gpa.destroy(m);
        m.* = .{ .path = try gpa.dupe(u8, path) };
        errdefer gpa.free(m.path);
        try s.files.put(gpa, m.path, m);
        return m;
    }

    /// The parsed metadata file at `path` (null if it does not exist).
    fn content(s: *Store, gpa: std.mem.Allocator, path: []const u8) ?*MetaFile {
        const m = s.slot(gpa, path) catch return null;
        const now = sys.monoMs();
        if (m.checked_ms != 0 and now - m.checked_ms < 1000) return if (m.exists) m else null;
        m.checked_ms = now;
        const st = sys.stat(path) catch {
            if (m.exists) m.clear(gpa);
            m.exists = false;
            return null;
        };
        if (m.exists and st.mtimeStamp() == m.mtime) return m;
        m.clear(gpa);
        m.exists = true;
        m.mtime = st.mtimeStamp();
        const data = sys.readFile(gpa, path, 64 << 20) catch return m;
        defer gpa.free(data);
        parseInto(gpa, m, data) catch {
            s.last_error = "Failed decoding JSON file";
            m.clear(gpa);
        };
        return m;
    }
};

/// ranger's _get_metafile_names: the file's directory, then (deep search)
/// every parent up to the root.
const NameIter = struct {
    base: []const u8,
    deep: bool,
    started: bool = false,
    cur: ?[]const u8 = null,

    fn next(it: *NameIter, buf: []u8) ?[]const u8 {
        if (!it.started) {
            it.started = true;
            it.cur = it.base;
            return join(buf, it.base);
        }
        if (!it.deep) return null;
        const c = it.cur orelse return null;
        if (c.len <= 1) {
            it.cur = null;
            // ranger yields the root a second time when the base is "/"
            if (std.mem.eql(u8, c, it.base)) return join(buf, "/");
            return null;
        }
        it.cur = util.dirname(c);
        return join(buf, it.cur.?);
    }

    fn join(buf: []u8, dir: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, dir, "/")) return std.fmt.bufPrint(buf, "/" ++ FILE_NAME, .{}) catch null;
        return std.fmt.bufPrint(buf, "{s}/" ++ FILE_NAME, .{dir}) catch null;
    }
};

fn parseInto(gpa: std.mem.Allocator, m: *MetaFile, data: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, data, .{});
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidJson,
    };
    var it = root.iterator();
    while (it.next()) |kv| {
        const obj = switch (kv.value_ptr.*) {
            .object => |o| o,
            else => continue,
        };
        var entry: Entry = .{};
        errdefer entry.deinit(gpa);
        var vit = obj.iterator();
        while (vit.next()) |f| {
            var tmp: [64]u8 = undefined;
            const s: []const u8 = switch (f.value_ptr.*) {
                .string => |s| s,
                .number_string => |s| s,
                .integer => |i| std.fmt.bufPrint(&tmp, "{d}", .{i}) catch continue,
                .float => |x| std.fmt.bufPrint(&tmp, "{d}", .{x}) catch continue,
                .bool => |b| if (b) "True" else "False",
                else => continue,
            };
            const k = try gpa.dupe(u8, f.key_ptr.*);
            errdefer gpa.free(k);
            const v = try gpa.dupe(u8, s);
            errdefer gpa.free(v);
            const gop = try entry.map.getOrPut(gpa, k);
            if (gop.found_existing) {
                gpa.free(k);
                gpa.free(gop.value_ptr.*);
            }
            gop.value_ptr.* = v;
        }
        const name = try gpa.dupe(u8, kv.key_ptr.*);
        errdefer gpa.free(name);
        const gop = try m.entries.getOrPut(gpa, name);
        if (gop.found_existing) {
            gpa.free(name);
            gop.value_ptr.deinit(gpa);
        }
        gop.value_ptr.* = entry;
    }
}

/// Python's json.dump(entries, indent=2) (ensure_ascii included).
fn writeJson(gpa: std.mem.Allocator, out: *std.ArrayList(u8), m: *const MetaFile) !void {
    if (m.entries.count() == 0) return out.appendSlice(gpa, "{}");
    try out.appendSlice(gpa, "{\n");
    for (m.entries.keys(), m.entries.values(), 0..) |name, e, i| {
        if (i > 0) try out.appendSlice(gpa, ",\n");
        try out.appendSlice(gpa, "  ");
        try jsonString(gpa, out, name);
        try out.appendSlice(gpa, ": ");
        if (e.map.count() == 0) {
            try out.appendSlice(gpa, "{}");
            continue;
        }
        try out.appendSlice(gpa, "{\n");
        for (e.map.keys(), e.map.values(), 0..) |k, v, j| {
            if (j > 0) try out.appendSlice(gpa, ",\n");
            try out.appendSlice(gpa, "    ");
            try jsonString(gpa, out, k);
            try out.appendSlice(gpa, ": ");
            try jsonString(gpa, out, v);
        }
        try out.appendSlice(gpa, "\n  }");
    }
    try out.appendSlice(gpa, "\n}");
}

fn jsonString(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(gpa, '"');
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x08 => try out.appendSlice(gpa, "\\b"),
            0x0c => try out.appendSlice(gpa, "\\f"),
            else => {
                if (c < 0x20 or c == 0x7f) {
                    try out.print(gpa, "\\u{x:0>4}", .{c});
                } else if (c < 0x80) {
                    try out.append(gpa, c);
                } else {
                    const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
                    const cp: u21 = if (i + n <= s.len) (std.unicode.utf8Decode(s[i .. i + n]) catch 0xfffd) else 0xfffd;
                    if (cp >= 0x10000) {
                        const v = cp - 0x10000;
                        try out.print(gpa, "\\u{x:0>4}\\u{x:0>4}", .{ 0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff) });
                    } else {
                        try out.print(gpa, "\\u{x:0>4}", .{cp});
                    }
                    i += n;
                    continue;
                }
            },
        }
        i += 1;
    }
    try out.append(gpa, '"');
}

test "metadata store" {
    const gpa = std.testing.allocator;
    var tb: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&tb, "/tmp/zr_meta_{d}", .{sys.getpid()});
    try sys.mkdirAll(root, 0o755);
    var pb: [256]u8 = undefined;
    const mf = try std.fmt.bufPrint(&pb, "{s}/" ++ FILE_NAME, .{root});
    const mfile = try gpa.dupe(u8, mf);
    defer gpa.free(mfile);
    defer {
        sys.unlink(mfile) catch {};
        sys.rmdir(root) catch {};
    }
    var fb: [256]u8 = undefined;
    const file = try std.fmt.bufPrint(&fb, "{s}/book.pdf", .{root});
    var s: Store = .{};
    defer s.deinit(gpa);
    try std.testing.expect(s.lookup(gpa, file, false) == null);
    try s.set(gpa, file, "title", "Тест \"x\"", false);
    try s.set(gpa, file, "year", "1999", false);
    const data = try sys.readFile(gpa, mfile, 1 << 20);
    defer gpa.free(data);
    try std.testing.expectEqualStrings(
        "{\n  \"book.pdf\": {\n    \"title\": \"\\u0422\\u0435\\u0441\\u0442 \\\"x\\\"\",\n    \"year\": \"1999\"\n  }\n}",
        data,
    );
    // a fresh store reads the file back
    var s2: Store = .{};
    defer s2.deinit(gpa);
    const e = s2.lookup(gpa, file, false).?;
    try std.testing.expectEqualStrings("Тест \"x\"", e.get("title").?);
    try s.set(gpa, file, "title", "", false);
    try s.set(gpa, file, "year", "", false);
    const data2 = try sys.readFile(gpa, mfile, 1 << 20);
    defer gpa.free(data2);
    try std.testing.expectEqualStrings("{}", data2);
}
