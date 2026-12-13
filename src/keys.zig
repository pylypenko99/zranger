//! Key bindings: per-context key trees (browser/console/pager/taskview) with
//! ranger's `<any>`, `<bg>` and `<allow_quantifiers>` semantics, and the key
//! buffer that resolves typed keys into commands with a numeric quantifier.
const std = @import("std");
const term = @import("term.zig");

const Key = term.Key;
const K = term.K;

pub const Context = enum { browser, console, pager, taskview };

pub const Node = struct {
    /// Leaf command (exclusive with children, like ranger's dict/str values).
    action: ?[]u8 = null,
    children: std.ArrayList(Child) = .empty,

    const Child = struct { key: u32, node: *Node };

    pub fn isLeaf(n: *const Node) bool {
        return n.action != null;
    }

    pub fn get(n: *const Node, key: u32) ?*Node {
        for (n.children.items) |c| if (c.key == key) return c.node;
        return null;
    }

    fn clear(n: *Node, gpa: std.mem.Allocator) void {
        if (n.action) |a| gpa.free(a);
        n.action = null;
        for (n.children.items) |c| c.node.destroy(gpa);
        n.children.clearRetainingCapacity();
    }

    pub fn destroy(n: *Node, gpa: std.mem.Allocator) void {
        n.clear(gpa);
        n.children.deinit(gpa);
        gpa.destroy(n);
    }

    fn clone(n: *const Node, gpa: std.mem.Allocator) !*Node {
        const c = try gpa.create(Node);
        c.* = .{};
        errdefer c.destroy(gpa);
        if (n.action) |a| c.action = try gpa.dupe(u8, a);
        for (n.children.items) |ch| {
            const sub = try ch.node.clone(gpa);
            try c.children.append(gpa, .{ .key = ch.key, .node = sub });
        }
        return c;
    }

    fn childOrCreate(n: *Node, gpa: std.mem.Allocator, key: u32) !*Node {
        if (n.get(key)) |c| return c;
        const c = try gpa.create(Node);
        c.* = .{};
        try n.children.append(gpa, .{ .key = key, .node = c });
        return c;
    }

    fn removeChild(n: *Node, gpa: std.mem.Allocator, key: u32) void {
        for (n.children.items, 0..) |c, i| {
            if (c.key == key) {
                c.node.destroy(gpa);
                _ = n.children.orderedRemove(i);
                return;
            }
        }
    }
};

pub const KeyMaps = struct {
    gpa: std.mem.Allocator,
    roots: [4]*Node,

    pub fn init(gpa: std.mem.Allocator) !KeyMaps {
        var km: KeyMaps = .{ .gpa = gpa, .roots = undefined };
        for (&km.roots) |*r| {
            r.* = try gpa.create(Node);
            r.*.* = .{};
        }
        return km;
    }

    pub fn deinit(km: *KeyMaps) void {
        for (km.roots) |r| r.destroy(km.gpa);
    }

    pub fn root(km: *const KeyMaps, ctx: Context) *Node {
        return km.roots[@backingInt(ctx)];
    }

    /// `map keys command`
    pub fn bind(km: *KeyMaps, ctx: Context, keys: []const u8, command: []const u8) !void {
        const ks = try term.parseKeys(km.gpa, keys);
        defer km.gpa.free(ks);
        if (ks.len == 0) return error.EmptyKey;
        const leaf = try km.gpa.create(Node);
        leaf.* = .{ .action = try km.gpa.dupe(u8, command) };
        try km.bindNode(ctx, ks, leaf);
    }

    fn bindNode(km: *KeyMaps, ctx: Context, ks: []const Key, leaf: *Node) !void {
        var p = km.root(ctx);
        for (ks[0 .. ks.len - 1]) |k| {
            const c = try p.childOrCreate(km.gpa, k.bits());
            if (c.isLeaf()) c.clear(km.gpa); // a dict replaces the leaf
            p = c;
        }
        const last = ks[ks.len - 1].bits();
        p.removeChild(km.gpa, last);
        try p.children.append(km.gpa, .{ .key = last, .node = leaf });
    }

    /// `unmap keys`
    pub fn unbind(km: *KeyMaps, ctx: Context, keys: []const u8) !void {
        const ks = try term.parseKeys(km.gpa, keys);
        defer km.gpa.free(ks);
        if (ks.len == 0) return;
        _ = unbindTraverse(km.gpa, km.root(ctx), ks);
    }

    fn unbindTraverse(gpa: std.mem.Allocator, p: *Node, ks: []const Key) bool {
        const c = p.get(ks[0].bits()) orelse return false;
        if (ks.len == 1) {
            p.removeChild(gpa, ks[0].bits());
            return true;
        }
        _ = unbindTraverse(gpa, c, ks[1..]);
        if (!c.isLeaf() and c.children.items.len == 0) p.removeChild(gpa, ks[0].bits());
        return true;
    }

    /// `copymap source target...`
    pub fn copy(km: *KeyMaps, ctx: Context, source: []const u8, target: []const u8) !void {
        const sk = try term.parseKeys(km.gpa, source);
        defer km.gpa.free(sk);
        const tk = try term.parseKeys(km.gpa, target);
        defer km.gpa.free(tk);
        if (sk.len == 0 or tk.len == 0) return error.EmptyKey;
        var p = km.root(ctx);
        for (sk) |k| p = p.get(k.bits()) orelse return error.KeyNotFound;
        const c = try p.clone(km.gpa);
        errdefer c.destroy(km.gpa);
        try km.bindNode(ctx, tk, c);
    }

    pub fn lookup(km: *const KeyMaps, ctx: Context, keys: []const u8) ?[]const u8 {
        const ks = term.parseKeys(km.gpa, keys) catch return null;
        defer km.gpa.free(ks);
        var p = km.root(ctx);
        for (ks) |k| p = p.get(k.bits()) orelse return null;
        return p.action;
    }

    pub const Binding = struct { keys: []u8, action: []const u8 };

    /// All bindings below `node`, with their key strings (ranger notation).
    pub fn collect(km: *const KeyMaps, node: *const Node, gpa: std.mem.Allocator, out: *std.ArrayList(Binding)) !void {
        _ = km;
        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(gpa);
        try collectRec(gpa, node, &prefix, out);
    }

    fn collectRec(gpa: std.mem.Allocator, node: *const Node, prefix: *std.ArrayList(u8), out: *std.ArrayList(Binding)) !void {
        for (node.children.items) |c| {
            const before = prefix.items.len;
            var buf: [32]u8 = undefined;
            try prefix.appendSlice(gpa, term.keyName(@bitCast(c.key), &buf));
            if (c.node.action) |a| {
                try out.append(gpa, .{ .keys = try gpa.dupe(u8, prefix.items), .action = a });
            } else {
                try collectRec(gpa, c.node, prefix, out);
            }
            prefix.shrinkRetainingCapacity(before);
        }
    }
};

/// Resolves typed keys (ranger's KeyBuffer).
pub const KeyBuffer = struct {
    keys: std.ArrayList(Key) = .empty,
    wildcards: std.ArrayList(Key) = .empty,
    pointer: ?*Node = null,
    root: ?*Node = null,
    result: ?[]const u8 = null,
    quantifier: ?u32 = null,
    finished_quantifier: bool = false,
    finished: bool = false,
    parse_error: bool = false,

    pub fn deinit(kb: *KeyBuffer, gpa: std.mem.Allocator) void {
        kb.keys.deinit(gpa);
        kb.wildcards.deinit(gpa);
    }

    pub fn clear(kb: *KeyBuffer) void {
        kb.keys.clearRetainingCapacity();
        kb.wildcards.clearRetainingCapacity();
        kb.pointer = kb.root;
        kb.result = null;
        kb.quantifier = null;
        kb.finished_quantifier = false;
        kb.finished = false;
        kb.parse_error = false;
        if (kb.root) |r| {
            if (r.get(Key.char(K.allow_quantifiers).bits())) |q| {
                if (q.action) |a| {
                    if (std.mem.eql(u8, a, "false")) kb.finished_quantifier = true;
                }
            }
        }
    }

    pub fn setRoot(kb: *KeyBuffer, r: *Node) void {
        if (kb.root != r or kb.pointer == null) {
            kb.root = r;
            kb.clear();
        }
    }

    pub fn isEmpty(kb: *const KeyBuffer) bool {
        return kb.keys.items.len == 0;
    }

    pub fn add(kb: *KeyBuffer, gpa: std.mem.Allocator, key: Key) void {
        kb.keys.append(gpa, key) catch {};
        kb.result = null;
        const is_digit = !key.ctrl and !key.alt and key.code >= '0' and key.code <= '9';
        if (!kb.finished_quantifier and is_digit) {
            const q = kb.quantifier orelse 0;
            kb.quantifier = q *| 10 +| (key.code - '0');
            return;
        }
        kb.finished_quantifier = true;
        const p = kb.pointer orelse {
            kb.finished = true;
            kb.parse_error = true;
            return;
        };
        var next: ?*Node = p.get(key.bits());
        if (next == null) {
            // <any> matches every key except escape (ranger: excluded_from_anykey = [27])
            if (key.code != K.escape) {
                if (p.get(Key.char(K.any).bits())) |anyn| {
                    kb.wildcards.append(gpa, key) catch {};
                    next = anyn;
                }
            }
        }
        if (next) |n| {
            kb.pointer = n;
            if (n.action) |a| {
                kb.result = a;
                kb.finished = true;
            } else if (n.get(Key.char(K.bg).bits())) |bgn| {
                kb.result = bgn.action;
            }
        } else {
            kb.finished = true;
            kb.parse_error = true;
        }
    }

    /// The typed keys in ranger notation (shown in the title bar).
    pub fn format(kb: *const KeyBuffer, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        for (kb.keys.items) |k| term.keyNameW(k, &w) catch break;
        return w.buffered();
    }

    /// Wildcard keys as text for %any (each as its literal character).
    pub fn wildcardText(kb: *const KeyBuffer, i: usize, buf: []u8) []const u8 {
        if (i >= kb.wildcards.items.len) return "";
        const k = kb.wildcards.items[i];
        if (k.code < K.first_special and !k.ctrl and !k.alt) {
            var tmp: [4]u8 = undefined;
            const s = @import("unicode.zig").encode(k.code, &tmp);
            if (s.len <= buf.len) {
                @memcpy(buf[0..s.len], s);
                return buf[0..s.len];
            }
        }
        return term.keyName(k, buf);
    }
};

pub const Hint = struct { keys: []u8, action: []const u8 };

/// ranger's _draw_hints ordering: group by first key char; collapse groups
/// when there are many hints; sort groups by their first action.
pub fn hints(gpa: std.mem.Allocator, km: *const KeyMaps, node: *const Node, collapse_threshold: usize) ![]Hint {
    var all: std.ArrayList(KeyMaps.Binding) = .empty;
    defer all.deinit(gpa);
    try km.collect(node, gpa, &all);
    var list: std.ArrayList(Hint) = .empty;
    errdefer {
        for (list.items) |h| gpa.free(h.keys);
        list.deinit(gpa);
    }
    for (all.items) |b| {
        if (std.mem.startsWith(u8, b.action, "hint") or std.mem.startsWith(u8, b.action, "chain hint")) {
            gpa.free(b.keys);
            continue;
        }
        try list.append(gpa, .{ .keys = b.keys, .action = b.action });
    }
    const items = list.items;
    const byKey = struct {
        fn lt(_: void, a: Hint, b: Hint) bool {
            return std.mem.order(u8, a.keys, b.keys) == .lt;
        }
    }.lt;
    std.mem.sort(Hint, items, {}, byKey);
    // Group by the first character of the key string (ranger's
    // `hint[0][0]`), so "<C-x>" style keys share the '<' group.
    const Group = struct { start: usize, end: usize, collapsed: bool = false };
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(gpa);
    var i: usize = 0;
    while (i < items.len) {
        const first = firstChar(items[i].keys);
        var j = i + 1;
        while (j < items.len and std.mem.eql(u8, firstChar(items[j].keys), first)) j += 1;
        const byAction = struct {
            fn lt(_: void, a: Hint, b: Hint) bool {
                return std.mem.order(u8, a.action, b.action) == .lt;
            }
        }.lt;
        std.mem.sort(Hint, items[i..j], {}, byAction);
        try groups.append(gpa, .{ .start = i, .end = j });
        i = j;
    }
    // If there are too many hints, collapse groups into "...".
    if (items.len > collapse_threshold) {
        for (groups.items) |*g| g.collapsed = g.end - g.start > 1;
    }
    // Sort the groups by their first (displayed) action; stable, like
    // Python's sorted().
    const GroupCtx = struct {
        items: []Hint,
        fn key(c: @This(), g: Group) []const u8 {
            return if (g.collapsed) "..." else c.items[g.start].action;
        }
        fn lt(c: @This(), a: Group, b: Group) bool {
            return std.mem.order(u8, c.key(a), c.key(b)) == .lt;
        }
    };
    std.mem.sort(Group, groups.items, GroupCtx{ .items = items }, GroupCtx.lt);
    var out: std.ArrayList(Hint) = .empty;
    errdefer {
        for (out.items) |h| gpa.free(h.keys);
        out.deinit(gpa);
    }
    for (groups.items) |g| {
        if (g.collapsed) {
            const k = try gpa.dupe(u8, firstChar(items[g.start].keys));
            errdefer gpa.free(k);
            try out.append(gpa, .{ .keys = k, .action = "..." });
        } else {
            for (items[g.start..g.end]) |h| {
                const k = try gpa.dupe(u8, h.keys);
                errdefer gpa.free(k);
                try out.append(gpa, .{ .keys = k, .action = h.action });
            }
        }
    }
    for (list.items) |h| gpa.free(h.keys);
    list.deinit(gpa);
    return out.toOwnedSlice(gpa);
}

/// The first UTF-8 encoded character of `s` (empty for an empty string).
fn firstChar(s: []const u8) []const u8 {
    if (s.len == 0) return s;
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch 1;
    return s[0..@min(n, s.len)];
}

pub fn freeHints(gpa: std.mem.Allocator, hs: []Hint) void {
    for (hs) |h| gpa.free(h.keys);
    gpa.free(hs);
}

test "keymap bind/copy/buffer" {
    const gpa = std.testing.allocator;
    var km = try KeyMaps.init(gpa);
    defer km.deinit();
    try km.bind(.browser, "gg", "move to=0");
    try km.bind(.browser, "gh", "cd ~");
    try km.bind(.browser, "j", "move down=1");
    try km.bind(.browser, "m<any>", "set_bookmark %any");
    try km.bind(.browser, "m<bg>", "draw_bookmarks");
    try km.copy(.browser, "j", "<down>");
    try std.testing.expectEqualStrings("move down=1", km.lookup(.browser, "<down>").?);
    try km.unbind(.browser, "gh");
    try std.testing.expect(km.lookup(.browser, "gh") == null);

    var kb: KeyBuffer = .{};
    defer kb.deinit(gpa);
    kb.setRoot(km.root(.browser));
    kb.add(gpa, Key.char('1'));
    kb.add(gpa, Key.char('2'));
    kb.add(gpa, Key.char('j'));
    try std.testing.expect(kb.finished);
    try std.testing.expectEqual(@as(?u32, 12), kb.quantifier);
    try std.testing.expectEqualStrings("move down=1", kb.result.?);
    kb.clear();
    kb.add(gpa, Key.char('m'));
    try std.testing.expect(!kb.finished);
    try std.testing.expectEqualStrings("draw_bookmarks", kb.result.?);
    kb.add(gpa, Key.char('x'));
    try std.testing.expect(kb.finished);
    try std.testing.expectEqual(@as(u21, 'x'), kb.wildcards.items[0].code);
    kb.clear();
    kb.add(gpa, Key.char('z'));
    try std.testing.expect(kb.parse_error);

    // console keymap without quantifiers
    try km.bind(.console, "<allow_quantifiers>", "false");
    var kc: KeyBuffer = .{};
    defer kc.deinit(gpa);
    kc.setRoot(km.root(.console));
    kc.add(gpa, Key.char('5'));
    try std.testing.expect(kc.parse_error);

    const hs = try hints(gpa, &km, km.root(.browser).get(Key.char('g').bits()).?, 10);
    defer freeHints(gpa, hs);
    try std.testing.expectEqual(@as(usize, 1), hs.len);
    try std.testing.expectEqualStrings("g", hs[0].keys);
}

test "hints are grouped, collapsed and ordered like ranger" {
    const gpa = std.testing.allocator;
    var km = try KeyMaps.init(gpa);
    defer km.deinit();
    for ("rwx") |c| {
        const u = [_]u8{ '+', 'u', c };
        const g = [_]u8{ '+', 'g', c };
        const o = [_]u8{ '+', c };
        try km.bind(.browser, &u, "shell -f chmod u+x %s");
        try km.bind(.browser, &g, "shell -f chmod g+x %s");
        try km.bind(.browser, &o, "shell -f chmod +x %s");
    }
    try km.bind(.browser, "+X", "shell -f chmod +X %s");
    try km.bind(.browser, "+<C-a>", "hint something");
    const root = km.root(.browser);
    var plus: ?*Node = null;
    for (root.children.items) |c| {
        var b: [32]u8 = undefined;
        if (std.mem.eql(u8, term.keyName(@bitCast(c.key), &b), "+")) plus = c.node;
    }
    // 10 hints: not collapsed; groups ordered by their first action.
    {
        const hs = try hints(gpa, &km, plus.?, 10);
        defer freeHints(gpa, hs);
        try std.testing.expectEqual(@as(usize, 10), hs.len);
        try std.testing.expectEqualStrings("X", hs[0].keys);
        try std.testing.expectEqualStrings("r", hs[1].keys);
        try std.testing.expectEqualStrings("gr", hs[4].keys);
    }
    // Over the threshold: multi-entry groups become "..." and sort first.
    {
        const hs = try hints(gpa, &km, plus.?, 5);
        defer freeHints(gpa, hs);
        try std.testing.expectEqual(@as(usize, 6), hs.len);
        try std.testing.expectEqualStrings("g", hs[0].keys);
        try std.testing.expectEqualStrings("...", hs[0].action);
        try std.testing.expectEqualStrings("u", hs[1].keys);
        try std.testing.expectEqualStrings("X", hs[2].keys);
        try std.testing.expectEqualStrings("r", hs[3].keys);
    }
}
