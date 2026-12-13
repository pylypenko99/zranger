//! A small regular expression engine (Thompson NFA / Pike VM, linear time).
//!
//! Supports the subset of Python `re` syntax that ranger configurations use:
//! literals, `.`, classes `[...]` (ranges, negation, `\d\w\s`, POSIX names),
//! anchors `^ $ \b \B`, groups `(...)`, `(?:...)`, alternation `|`,
//! quantifiers `* + ? {n} {n,} {n,m}` (lazy variants accepted) and the
//! inline flag `(?i)`. Matching is UTF-8 aware.
const std = @import("std");
const unicode = @import("unicode.zig");

pub const Error = error{ InvalidPattern, OutOfMemory };

const Range = struct { lo: u21, hi: u21 };

const Class = struct {
    ranges: []const Range,
    negated: bool,
};

const Inst = union(enum) {
    char: u21,
    any_nl,
    any,
    class: u32,
    split: [2]u32,
    jmp: u32,
    bol,
    eol,
    word_b,
    not_word_b,
    match,
};

pub const Regex = struct {
    arena: std.heap.ArenaAllocator,
    prog: []Inst,
    classes: []Class,
    icase: bool,
    /// Pattern begins with ^ (enables a fast path).
    anchored: bool,
    source: []const u8,
    /// Inverts the match (scout -v; ranger builds `^(?:(?!re).)*$`, which
    /// needs lookarounds). A negated regex "matches" with an empty match at 0.
    negate: bool = false,

    pub fn compile(gpa: std.mem.Allocator, pattern: []const u8, icase_in: bool) Error!Regex {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var p: Parser = .{ .a = a, .src = pattern, .icase = icase_in };
        if (std.mem.startsWith(u8, pattern, "(?i)")) {
            p.icase = true;
            p.pos = 4;
        }
        const root = try p.parseAlt();
        if (p.pos != pattern.len) return error.InvalidPattern;
        var c: Compiler = .{ .a = a, .nodes = p.nodes.items, .icase = p.icase };
        try c.emit(root);
        try c.prog.append(a, .match);
        return .{
            .arena = arena,
            .prog = c.prog.items,
            .classes = p.classes.items,
            .icase = p.icase,
            .anchored = p.start_pos < pattern.len and pattern[p.start_pos] == '^' and !p.has_alt_top,
            .source = try a.dupe(u8, pattern),
        };
    }

    pub fn deinit(r: *Regex) void {
        r.arena.deinit();
    }

    /// An independent copy (recompiled from the source).
    pub fn clone(r: *const Regex, gpa: std.mem.Allocator) Error!Regex {
        var c = try compile(gpa, r.source, r.icase);
        c.negate = r.negate;
        return c;
    }

    pub fn isMatch(r: *const Regex, input: []const u8) bool {
        return r.find(input) != null;
    }

    pub const Match = struct { start: usize, end: usize };

    /// Leftmost match (end position is the first accepting position).
    pub fn find(r: *const Regex, input: []const u8) ?Match {
        const m = r.findRaw(input);
        if (!r.negate) return m;
        return if (m == null) .{ .start = 0, .end = 0 } else null;
    }

    fn findRaw(r: *const Regex, input: []const u8) ?Match {
        var stack_buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
        const n = r.prog.len;
        const fa = fba.allocator();
        const need = n * (4 * 2 + 8 * 2 + 4);
        var heap_mem: ?[]u8 = null;
        defer if (heap_mem) |m| std.heap.page_allocator.free(m);
        var alloc = fa;
        var heap_fba: std.heap.FixedBufferAllocator = undefined;
        if (need + 64 > stack_buf.len) {
            heap_mem = std.heap.page_allocator.alloc(u8, need + 256) catch return null;
            heap_fba = std.heap.FixedBufferAllocator.init(heap_mem.?);
            alloc = heap_fba.allocator();
        }
        var vm = Vm.init(alloc, n) catch return null;
        return vm.run(r, input);
    }
};

const Vm = struct {
    clist: ThreadList,
    nlist: ThreadList,
    seen: []u32,
    gen: u32 = 1,

    const ThreadList = struct {
        pcs: []u32,
        starts: []usize,
        len: usize = 0,
    };

    fn init(a: std.mem.Allocator, n: usize) !Vm {
        const seen = try a.alloc(u32, n);
        @memset(seen, 0);
        return .{
            .clist = .{ .pcs = try a.alloc(u32, n), .starts = try a.alloc(usize, n) },
            .nlist = .{ .pcs = try a.alloc(u32, n), .starts = try a.alloc(usize, n) },
            .seen = seen,
        };
    }

    fn isWord(cp: u21) bool {
        return (cp >= 'a' and cp <= 'z') or (cp >= 'A' and cp <= 'Z') or (cp >= '0' and cp <= '9') or cp == '_' or
            (cp >= 0xC0 and cp != 0xD7 and cp != 0xF7 and cp < 0x2000);
    }

    fn prevCp(input: []const u8, pos: usize) ?u21 {
        if (pos == 0) return null;
        var i = pos - 1;
        while (i > 0 and (input[i] & 0xC0) == 0x80) i -= 1;
        return unicode.decode(input, i).cp;
    }

    fn add(vm: *Vm, r: *const Regex, list: *ThreadList, pc: u32, start: usize, input: []const u8, pos: usize) void {
        if (vm.seen[pc] == vm.gen) return;
        vm.seen[pc] = vm.gen;
        switch (r.prog[pc]) {
            .jmp => |t| vm.add(r, list, t, start, input, pos),
            .split => |t| {
                vm.add(r, list, t[0], start, input, pos);
                vm.add(r, list, t[1], start, input, pos);
            },
            .bol => if (pos == 0) vm.add(r, list, pc + 1, start, input, pos),
            .eol => if (pos == input.len or (input[pos] == '\n' and pos + 1 == input.len)) vm.add(r, list, pc + 1, start, input, pos),
            .word_b, .not_word_b => {
                const a = if (prevCp(input, pos)) |c| isWord(c) else false;
                const b = if (pos < input.len) isWord(unicode.decode(input, pos).cp) else false;
                const at_b = a != b;
                if (at_b == (r.prog[pc] == .word_b)) vm.add(r, list, pc + 1, start, input, pos);
            },
            else => {
                list.pcs[list.len] = pc;
                list.starts[list.len] = start;
                list.len += 1;
            },
        }
    }

    fn classMatch(r: *const Regex, ci: u32, cp_in: u21) bool {
        const cls = r.classes[ci];
        var hit = false;
        for (cls.ranges) |rg| {
            if (cp_in >= rg.lo and cp_in <= rg.hi) {
                hit = true;
                break;
            }
        }
        if (!hit and r.icase) {
            const l = unicode.toLower(cp_in);
            const u = unicode.toUpper(cp_in);
            for (cls.ranges) |rg| {
                if ((l >= rg.lo and l <= rg.hi) or (u >= rg.lo and u <= rg.hi)) {
                    hit = true;
                    break;
                }
            }
        }
        return hit != cls.negated;
    }

    fn run(vm: *Vm, r: *const Regex, input: []const u8) ?Regex.Match {
        var pos: usize = 0;
        var best: ?Regex.Match = null;
        vm.clist.len = 0;
        vm.gen +%= 1;
        vm.add(r, &vm.clist, 0, 0, input, 0);
        while (true) {
            // Check for matches in the current list (leftmost-first).
            var i: usize = 0;
            while (i < vm.clist.len) : (i += 1) {
                if (r.prog[vm.clist.pcs[i]] == .match) {
                    const m: Regex.Match = .{ .start = vm.clist.starts[i], .end = pos };
                    if (best == null or m.start <= best.?.start) best = m;
                    // Threads after this one have lower priority: cut them.
                    vm.clist.len = i;
                    break;
                }
            }
            if (pos >= input.len) break;
            const d = unicode.decode(input, pos);
            const cp = d.cp;
            const cpl = if (r.icase) unicode.toLower(cp) else cp;
            const next_pos = pos + d.len;
            vm.nlist.len = 0;
            vm.gen +%= 1;
            i = 0;
            while (i < vm.clist.len) : (i += 1) {
                const pc = vm.clist.pcs[i];
                const ok = switch (r.prog[pc]) {
                    .char => |c| c == cpl,
                    .any_nl => cp != '\n',
                    .any => true,
                    .class => |ci| classMatch(r, ci, cp),
                    else => false,
                };
                if (ok) vm.add(r, &vm.nlist, pc + 1, vm.clist.starts[i], input, next_pos);
            }
            // Start a new thread at this position unless we already matched
            // or the pattern is anchored.
            if (best == null and !r.anchored) vm.add(r, &vm.nlist, 0, next_pos, input, next_pos);
            std.mem.swap(ThreadList, &vm.clist, &vm.nlist);
            pos = next_pos;
            if (vm.clist.len == 0 and (best != null or r.anchored)) break;
        }
        return best;
    }
};

const NodeIdx = u32;

const Node = union(enum) {
    empty,
    char: u21,
    any,
    class: u32,
    concat: []NodeIdx,
    alt: []NodeIdx,
    repeat: struct { node: NodeIdx, min: u32, max: ?u32, greedy: bool },
    bol,
    eol,
    word_b,
    not_word_b,
};

const Parser = struct {
    a: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    start_pos: usize = 0,
    icase: bool,
    has_alt_top: bool = false,
    depth: u32 = 0,
    nodes: std.ArrayList(Node) = .empty,
    classes: std.ArrayList(Class) = .empty,

    fn add(p: *Parser, n: Node) Error!NodeIdx {
        try p.nodes.append(p.a, n);
        return @intCast(p.nodes.items.len - 1);
    }

    fn peek(p: *Parser) ?u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else null;
    }

    fn parseAlt(p: *Parser) Error!NodeIdx {
        if (p.depth == 0) p.start_pos = p.pos;
        var branches: std.ArrayList(NodeIdx) = .empty;
        try branches.append(p.a, try p.parseConcat());
        while (p.peek() == '|') {
            p.pos += 1;
            if (p.depth == 0) p.has_alt_top = true;
            try branches.append(p.a, try p.parseConcat());
        }
        if (branches.items.len == 1) return branches.items[0];
        return p.add(.{ .alt = branches.items });
    }

    fn parseConcat(p: *Parser) Error!NodeIdx {
        var items: std.ArrayList(NodeIdx) = .empty;
        while (p.peek()) |c| {
            if (c == '|' or c == ')') break;
            var atom = try p.parseAtom();
            // quantifiers
            while (p.peek()) |q| {
                var min: u32 = 0;
                var max: ?u32 = null;
                switch (q) {
                    '*' => {
                        p.pos += 1;
                    },
                    '+' => {
                        p.pos += 1;
                        min = 1;
                    },
                    '?' => {
                        p.pos += 1;
                        max = 1;
                    },
                    '{' => {
                        const save = p.pos;
                        if (p.parseBraces()) |mm| {
                            min = mm[0];
                            max = mm[1];
                        } else {
                            p.pos = save;
                            break;
                        }
                    },
                    else => break,
                }
                var greedy = true;
                if (p.peek() == '?') {
                    p.pos += 1;
                    greedy = false;
                } else if (p.peek() == '+') {
                    p.pos += 1; // possessive: treat as greedy
                }
                if (max != null and max.? < min) return error.InvalidPattern;
                if (min > 1000 or (max != null and max.? > 1000)) return error.InvalidPattern;
                atom = try p.add(.{ .repeat = .{ .node = atom, .min = min, .max = max, .greedy = greedy } });
            }
            try items.append(p.a, atom);
        }
        if (items.items.len == 0) return p.add(.empty);
        if (items.items.len == 1) return items.items[0];
        return p.add(.{ .concat = items.items });
    }

    fn parseBraces(p: *Parser) ?struct { u32, ?u32 } {
        // at '{'
        p.pos += 1;
        const s = p.pos;
        while (p.pos < p.src.len and p.src[p.pos] != '}') p.pos += 1;
        if (p.pos >= p.src.len) return null;
        const body = p.src[s..p.pos];
        p.pos += 1;
        if (std.mem.findScalar(u8, body, ',')) |comma| {
            const lo = std.fmt.parseInt(u32, body[0..comma], 10) catch if (comma == 0) 0 else return null;
            const hi_s = body[comma + 1 ..];
            const hi: ?u32 = if (hi_s.len == 0) null else (std.fmt.parseInt(u32, hi_s, 10) catch return null);
            return .{ lo, hi };
        }
        const n = std.fmt.parseInt(u32, body, 10) catch return null;
        return .{ n, n };
    }

    fn nextCp(p: *Parser) u21 {
        const d = unicode.decode(p.src, p.pos);
        p.pos += d.len;
        return d.cp;
    }

    fn lit(p: *Parser, cp: u21) Error!NodeIdx {
        return p.add(.{ .char = if (p.icase) unicode.toLower(cp) else cp });
    }

    fn parseAtom(p: *Parser) Error!NodeIdx {
        const c = p.src[p.pos];
        switch (c) {
            '(' => {
                p.pos += 1;
                if (std.mem.startsWith(u8, p.src[p.pos..], "?:")) {
                    p.pos += 2;
                } else if (std.mem.startsWith(u8, p.src[p.pos..], "?i)")) {
                    p.pos += 3;
                    p.icase = true;
                    return p.add(.empty);
                } else if (std.mem.startsWith(u8, p.src[p.pos..], "?P<")) {
                    const end = std.mem.findScalarPos(u8, p.src, p.pos, '>') orelse return error.InvalidPattern;
                    p.pos = end + 1;
                } else if (p.peek() == '?') {
                    return error.InvalidPattern; // lookarounds unsupported
                }
                p.depth += 1;
                const inner = try p.parseAlt();
                p.depth -= 1;
                if (p.peek() != ')') return error.InvalidPattern;
                p.pos += 1;
                return inner;
            },
            '[' => return p.parseClass(),
            '.' => {
                p.pos += 1;
                return p.add(.any);
            },
            '^' => {
                p.pos += 1;
                return p.add(.bol);
            },
            '$' => {
                p.pos += 1;
                return p.add(.eol);
            },
            '\\' => {
                p.pos += 1;
                if (p.pos >= p.src.len) return error.InvalidPattern;
                const e = p.src[p.pos];
                switch (e) {
                    'b' => {
                        p.pos += 1;
                        return p.add(.word_b);
                    },
                    'B' => {
                        p.pos += 1;
                        return p.add(.not_word_b);
                    },
                    'A' => {
                        p.pos += 1;
                        return p.add(.bol);
                    },
                    'Z', 'z' => {
                        p.pos += 1;
                        return p.add(.eol);
                    },
                    'd', 'D', 'w', 'W', 's', 'S' => {
                        p.pos += 1;
                        var ranges: std.ArrayList(Range) = .empty;
                        try shorthand(p.a, &ranges, std.ascii.toLower(e));
                        try p.classes.append(p.a, .{ .ranges = ranges.items, .negated = std.ascii.isUpper(e) });
                        return p.add(.{ .class = @intCast(p.classes.items.len - 1) });
                    },
                    else => return p.lit(p.escapeChar()),
                }
            },
            '*', '+', '?' => return error.InvalidPattern,
            else => return p.lit(p.nextCp()),
        }
    }

    /// After a backslash: returns the literal char for an escape.
    fn escapeChar(p: *Parser) u21 {
        const e = p.src[p.pos];
        p.pos += 1;
        return switch (e) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'f' => 0x0c,
            'v' => 0x0b,
            '0' => 0,
            'x' => blk: {
                if (p.pos + 2 <= p.src.len) {
                    if (std.fmt.parseInt(u8, p.src[p.pos .. p.pos + 2], 16)) |v| {
                        p.pos += 2;
                        break :blk v;
                    } else |_| {}
                }
                break :blk 'x';
            },
            else => blk: {
                p.pos -= 1;
                break :blk p.nextCp();
            },
        };
    }

    fn parseClass(p: *Parser) Error!NodeIdx {
        p.pos += 1; // '['
        var negated = false;
        if (p.peek() == '^') {
            negated = true;
            p.pos += 1;
        }
        var ranges: std.ArrayList(Range) = .empty;
        var first = true;
        while (true) {
            const c = p.peek() orelse return error.InvalidPattern;
            if (c == ']' and !first) {
                p.pos += 1;
                break;
            }
            first = false;
            var lo: u21 = undefined;
            if (c == '[' and std.mem.startsWith(u8, p.src[p.pos..], "[:")) {
                const end = std.mem.findPos(u8, p.src, p.pos, ":]") orelse return error.InvalidPattern;
                const name = p.src[p.pos + 2 .. end];
                p.pos = end + 2;
                try posixClass(p.a, &ranges, name);
                continue;
            }
            if (c == '\\') {
                p.pos += 1;
                const e = p.peek() orelse return error.InvalidPattern;
                if (e == 'd' or e == 'w' or e == 's') {
                    p.pos += 1;
                    try shorthand(p.a, &ranges, e);
                    continue;
                }
                if (e == 'D' or e == 'W' or e == 'S') {
                    // Negated shorthand inside a class: approximate with complement ranges.
                    p.pos += 1;
                    var tmp: std.ArrayList(Range) = .empty;
                    try shorthand(p.a, &tmp, std.ascii.toLower(e));
                    var prev: u21 = 0;
                    for (tmp.items) |r| {
                        if (r.lo > prev) try ranges.append(p.a, .{ .lo = prev, .hi = r.lo - 1 });
                        prev = r.hi + 1;
                    }
                    try ranges.append(p.a, .{ .lo = prev, .hi = 0x10FFFF });
                    continue;
                }
                lo = p.escapeChar();
            } else {
                lo = p.nextCp();
            }
            var hi = lo;
            if (p.peek() == '-' and p.pos + 1 < p.src.len and p.src[p.pos + 1] != ']') {
                p.pos += 1;
                if (p.peek() == '\\') {
                    p.pos += 1;
                    hi = p.escapeChar();
                } else hi = p.nextCp();
                if (hi < lo) return error.InvalidPattern;
            }
            try ranges.append(p.a, .{ .lo = lo, .hi = hi });
        }
        try p.classes.append(p.a, .{ .ranges = ranges.items, .negated = negated });
        return p.add(.{ .class = @intCast(p.classes.items.len - 1) });
    }
};

fn shorthand(a: std.mem.Allocator, ranges: *std.ArrayList(Range), e: u8) !void {
    switch (e) {
        'd' => try ranges.append(a, .{ .lo = '0', .hi = '9' }),
        'w' => {
            try ranges.append(a, .{ .lo = '0', .hi = '9' });
            try ranges.append(a, .{ .lo = 'A', .hi = 'Z' });
            try ranges.append(a, .{ .lo = '_', .hi = '_' });
            try ranges.append(a, .{ .lo = 'a', .hi = 'z' });
            try ranges.append(a, .{ .lo = 0xC0, .hi = 0xD6 });
            try ranges.append(a, .{ .lo = 0xD8, .hi = 0xF6 });
            try ranges.append(a, .{ .lo = 0xF8, .hi = 0x1FFF });
        },
        's' => {
            try ranges.append(a, .{ .lo = '\t', .hi = '\r' });
            try ranges.append(a, .{ .lo = ' ', .hi = ' ' });
            try ranges.append(a, .{ .lo = 0xA0, .hi = 0xA0 });
        },
        else => {},
    }
}

fn posixClass(a: std.mem.Allocator, ranges: *std.ArrayList(Range), name: []const u8) !void {
    if (std.mem.eql(u8, name, "alpha")) {
        try ranges.append(a, .{ .lo = 'a', .hi = 'z' });
        try ranges.append(a, .{ .lo = 'A', .hi = 'Z' });
    } else if (std.mem.eql(u8, name, "digit")) {
        try ranges.append(a, .{ .lo = '0', .hi = '9' });
    } else if (std.mem.eql(u8, name, "alnum")) {
        try ranges.append(a, .{ .lo = 'a', .hi = 'z' });
        try ranges.append(a, .{ .lo = 'A', .hi = 'Z' });
        try ranges.append(a, .{ .lo = '0', .hi = '9' });
    } else if (std.mem.eql(u8, name, "space")) {
        try shorthand(a, ranges, 's');
    } else if (std.mem.eql(u8, name, "upper")) {
        try ranges.append(a, .{ .lo = 'A', .hi = 'Z' });
    } else if (std.mem.eql(u8, name, "lower")) {
        try ranges.append(a, .{ .lo = 'a', .hi = 'z' });
    } else if (std.mem.eql(u8, name, "punct")) {
        try ranges.append(a, .{ .lo = '!', .hi = '/' });
        try ranges.append(a, .{ .lo = ':', .hi = '@' });
        try ranges.append(a, .{ .lo = '[', .hi = '`' });
        try ranges.append(a, .{ .lo = '{', .hi = '~' });
    } else if (std.mem.eql(u8, name, "xdigit")) {
        try ranges.append(a, .{ .lo = '0', .hi = '9' });
        try ranges.append(a, .{ .lo = 'a', .hi = 'f' });
        try ranges.append(a, .{ .lo = 'A', .hi = 'F' });
    } else return error.InvalidPattern;
}

const Compiler = struct {
    a: std.mem.Allocator,
    nodes: []const Node,
    icase: bool,
    prog: std.ArrayList(Inst) = .empty,

    fn pc(c: *Compiler) u32 {
        return @intCast(c.prog.items.len);
    }

    fn put(c: *Compiler, i: Inst) Error!u32 {
        try c.prog.append(c.a, i);
        return @intCast(c.prog.items.len - 1);
    }

    fn emit(c: *Compiler, idx: NodeIdx) Error!void {
        if (c.prog.items.len > 100_000) return error.InvalidPattern;
        switch (c.nodes[idx]) {
            .empty => {},
            .char => |ch| _ = try c.put(.{ .char = ch }),
            .any => _ = try c.put(.any_nl),
            .class => |ci| _ = try c.put(.{ .class = ci }),
            .bol => _ = try c.put(.bol),
            .eol => _ = try c.put(.eol),
            .word_b => _ = try c.put(.word_b),
            .not_word_b => _ = try c.put(.not_word_b),
            .concat => |items| for (items) |it| try c.emit(it),
            .alt => |branches| {
                var jumps: std.ArrayList(u32) = .empty;
                for (branches, 0..) |br, bi| {
                    if (bi + 1 < branches.len) {
                        const split = try c.put(.{ .split = .{ 0, 0 } });
                        c.prog.items[split].split[0] = c.pc();
                        try c.emit(br);
                        try jumps.append(c.a, try c.put(.{ .jmp = 0 }));
                        c.prog.items[split].split[1] = c.pc();
                    } else {
                        try c.emit(br);
                    }
                }
                for (jumps.items) |j| c.prog.items[j] = .{ .jmp = c.pc() };
            },
            .repeat => |r| {
                var i: u32 = 0;
                while (i < r.min) : (i += 1) try c.emit(r.node);
                if (r.max) |max| {
                    // optional copies
                    var splits: std.ArrayList(u32) = .empty;
                    while (i < max) : (i += 1) {
                        const s = try c.put(.{ .split = .{ 0, 0 } });
                        try splits.append(c.a, s);
                        const body = c.pc();
                        try c.emit(r.node);
                        c.prog.items[s].split = if (r.greedy) .{ body, 0 } else .{ 0, body };
                    }
                    const end = c.pc();
                    for (splits.items) |s| {
                        if (r.greedy) c.prog.items[s].split[1] = end else c.prog.items[s].split[0] = end;
                    }
                } else {
                    // star
                    const s = try c.put(.{ .split = .{ 0, 0 } });
                    const body = c.pc();
                    try c.emit(r.node);
                    _ = try c.put(.{ .jmp = s });
                    const end = c.pc();
                    c.prog.items[s].split = if (r.greedy) .{ body, end } else .{ end, body };
                }
            },
        }
    }
};

/// Escapes regex metacharacters in `s`.
pub fn escape(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.mem.findScalar(u8, "\\.^$|?*+()[]{}", c) != null) try out.append(gpa, '\\');
        try out.append(gpa, c);
    }
    return out.toOwnedSlice(gpa);
}

/// Converts a shell glob (`*`, `?`, `[...]`) into a regex source.
pub fn globToRegex(gpa: std.mem.Allocator, glob: []const u8, anchor: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    if (anchor) try out.append(gpa, '^');
    var i: usize = 0;
    while (i < glob.len) : (i += 1) {
        const c = glob[i];
        switch (c) {
            '*' => try out.appendSlice(gpa, ".*"),
            '?' => try out.append(gpa, '.'),
            '[' => {
                if (std.mem.findScalarPos(u8, glob, i + 1, ']')) |end| {
                    try out.append(gpa, '[');
                    var body = glob[i + 1 .. end];
                    if (body.len > 0 and body[0] == '!') {
                        try out.append(gpa, '^');
                        body = body[1..];
                    }
                    try out.appendSlice(gpa, body);
                    try out.append(gpa, ']');
                    i = end;
                } else try out.appendSlice(gpa, "\\[");
            },
            else => {
                if (std.mem.findScalar(u8, "\\.^$|+(){}", c) != null) try out.append(gpa, '\\');
                try out.append(gpa, c);
            },
        }
    }
    if (anchor) try out.append(gpa, '$');
    return out.toOwnedSlice(gpa);
}

fn tm(pat: []const u8, input: []const u8, icase: bool) !bool {
    var r = try Regex.compile(std.testing.allocator, pat, icase);
    defer r.deinit();
    return r.isMatch(input);
}

test "regex basics" {
    try std.testing.expect(try tm("^\\.", ".hidden", false));
    try std.testing.expect(!try tm("^\\.", "visible", false));
    try std.testing.expect(try tm("abc", "xxabcxx", false));
    try std.testing.expect(try tm("a.c$", "zzabc", false));
    try std.testing.expect(!try tm("a.c$", "abcz", false));
    try std.testing.expect(try tm("^(png|jpe?g)$", "jpeg", false));
    try std.testing.expect(try tm("^(png|jpe?g)$", "jpg", false));
    try std.testing.expect(!try tm("^(png|jpe?g)$", "jpgx", false));
    try std.testing.expect(try tm("[0-9]{3}", "ab123", false));
    try std.testing.expect(!try tm("[0-9]{3}", "ab12", false));
    try std.testing.expect(try tm("README", "readme.md", true));
    try std.testing.expect(try tm("привіт", "ПРИВІТ", true));
    try std.testing.expect(try tm("\\bfoo\\b", "a foo b", false));
    try std.testing.expect(!try tm("\\bfoo\\b", "afoob", false));
    try std.testing.expect(try tm("^text|^application/(json|xml)", "application/json", false));
    try std.testing.expect(try tm("[^a-z]", "abC", false));
    try std.testing.expect(!try tm("[^a-z]", "abc", false));
    try std.testing.expect(try tm("a.*b", "a\x00b", false) == true);
    var r = try Regex.compile(std.testing.allocator, "b+", false);
    defer r.deinit();
    const m = r.find("aabbbc").?;
    try std.testing.expectEqual(@as(usize, 2), m.start);
}

test "glob" {
    const g = try globToRegex(std.testing.allocator, "*.tar.gz", true);
    defer std.testing.allocator.free(g);
    try std.testing.expect(try tm(g, "x.tar.gz", false));
    try std.testing.expect(!try tm(g, "x.tar.gzz", false));
}
