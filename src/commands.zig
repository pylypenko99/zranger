//! Command machinery: ranger's command line parsing (api/commands.py),
//! aliases, macros (`%f`, `%s`, ...), the key buffer driver, the console's
//! behaviour (execute, close, tab completion, quick commands, questions),
//! rc.conf sourcing, console history, rifle.conf loading and linemodes.
//! The commands themselves live in builtins.zig, `eval` in pyeval.zig.
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");
const unicode = @import("unicode.zig");
const term = @import("term.zig");
const config = @import("config.zig");
const keys = @import("keys.zig");
const regex = @import("regex.zig");
const dirmod = @import("dir.zig");
const timefmt = @import("timefmt.zig");
const mime = @import("mime.zig");
const fm_mod = @import("fm.zig");
const builtins = @import("builtins.zig");
const metadata = @import("metadata.zig");

const FM = fm_mod.FM;
const Directory = dirmod.Directory;
const Entry = dirmod.Entry;
const Key = term.Key;
const Allocator = std.mem.Allocator;
pub const Linemode = dirmod.Linemode;

pub const default_rc = @embedFile("data/rc.conf");
pub const default_rifle = @embedFile("data/rifle.conf");

// ---------------------------------------------------------------------------
// State kept by the file manager for the command machinery

pub const LinemodeRule = struct {
    method: enum { always, path, tag },
    re: ?regex.Regex = null,
    tags: []u8 = &.{},
    /// null when the rule names an unknown linemode (ranger keeps such rules
    /// but they never apply).
    mode: ?Linemode,
};

pub const State = struct {
    /// alias name -> full command
    aliases: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    /// `default_linemode` rules, newest first (ranger's appendleft).
    linemode_rules: std.ArrayList(LinemodeRule) = .empty,
    meta: metadata.Store = .{},
    /// Keys still to be asked for by `prompt_metadata`.
    prompt_chain: std.ArrayList([]u8) = .empty,
    /// Bumped whenever key bindings change (the key buffer may point into
    /// freed nodes afterwards).
    keymap_gen: u32 = 0,
    exec_depth: u8 = 0,
    source_depth: u8 = 0,

    pub fn deinit(s: *State, gpa: Allocator) void {
        for (s.aliases.keys(), s.aliases.values()) |k, v| {
            gpa.free(k);
            gpa.free(v);
        }
        s.aliases.deinit(gpa);
        for (s.linemode_rules.items) |*r| freeRule(gpa, r);
        s.linemode_rules.deinit(gpa);
        s.meta.deinit(gpa);
        for (s.prompt_chain.items) |k| gpa.free(k);
        s.prompt_chain.deinit(gpa);
    }

    pub fn setAlias(s: *State, gpa: Allocator, name: []const u8, full: []const u8) !void {
        const v = try gpa.dupe(u8, full);
        errdefer gpa.free(v);
        if (s.aliases.getPtr(name)) |old| {
            gpa.free(old.*);
            old.* = v;
            return;
        }
        const k = try gpa.dupe(u8, name);
        errdefer gpa.free(k);
        try s.aliases.put(gpa, k, v);
    }
};

fn freeRule(gpa: Allocator, r: *LinemodeRule) void {
    if (r.re) |*re| re.deinit();
    gpa.free(r.tags);
}

// ---------------------------------------------------------------------------
// Values: FunctionCommand arguments and `eval` results

pub const Value = union(enum) {
    none,
    boolean: bool,
    int: i64,
    float: f64,
    str: []const u8,
    dict: []const KV,
    list: []const Value,

    pub const KV = struct { key: []const u8, val: Value };

    /// FunctionCommand's conversion of a word: int, then True/False, then
    /// float, else the string itself.
    pub fn parseWord(s: []const u8) Value {
        if (parsePyInt(s)) |i| return .{ .int = i };
        if (std.mem.eql(u8, s, "True")) return .{ .boolean = true };
        if (std.mem.eql(u8, s, "False")) return .{ .boolean = false };
        if (parsePyFloat(s)) |f| return .{ .float = f };
        return .{ .str = s };
    }

    /// Python truthiness.
    pub fn truthy(v: Value) bool {
        return switch (v) {
            .none => false,
            .boolean => |b| b,
            .int => |i| i != 0,
            .float => |f| f != 0,
            .str => |s| s.len > 0,
            .dict => |d| d.len > 0,
            .list => |l| l.len > 0,
        };
    }

    pub fn asInt(v: Value) ?i64 {
        return switch (v) {
            .int => |i| i,
            .boolean => |b| @intFromBool(b),
            .float => |f| if (std.math.isFinite(f)) @intFromFloat(@trunc(f)) else null,
            .str => |s| parsePyInt(std.mem.trim(u8, s, " \t")),
            else => null,
        };
    }

    pub fn asFloat(v: Value) ?f64 {
        return switch (v) {
            .int => |i| @floatFromInt(i),
            .boolean => |b| @floatFromInt(@intFromBool(b)),
            .float => |f| f,
            .str => |s| parsePyFloat(std.mem.trim(u8, s, " \t")),
            else => null,
        };
    }

    /// Python's str(); strings are returned as they are.
    pub fn toStr(v: Value, a: Allocator) Allocator.Error![]const u8 {
        return switch (v) {
            .str => |s| s,
            .none => "None",
            .boolean => |b| if (b) "True" else "False",
            .int => |i| try std.fmt.allocPrint(a, "{d}", .{i}),
            .float => |f| blk: {
                var buf: [64]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{d}", .{f}) catch "?";
                // Python always shows a decimal point for floats
                if (std.mem.findAny(u8, s, ".eEni") == null) break :blk try std.fmt.allocPrint(a, "{s}.0", .{s});
                break :blk try a.dupe(u8, s);
            },
            .dict => |d| blk: {
                var out: std.ArrayList(u8) = .empty;
                try out.append(a, '{');
                for (d, 0..) |kv, i| {
                    if (i > 0) try out.appendSlice(a, ", ");
                    try out.print(a, "'{s}': {s}", .{ kv.key, try kv.val.repr(a) });
                }
                try out.append(a, '}');
                break :blk out.items;
            },
            .list => |l| blk: {
                var out: std.ArrayList(u8) = .empty;
                try out.append(a, '[');
                for (l, 0..) |x, i| {
                    if (i > 0) try out.appendSlice(a, ", ");
                    try out.appendSlice(a, try x.repr(a));
                }
                try out.append(a, ']');
                break :blk out.items;
            },
        };
    }

    pub fn repr(v: Value, a: Allocator) Allocator.Error![]const u8 {
        return switch (v) {
            .str => |s| try std.fmt.allocPrint(a, "'{s}'", .{s}),
            else => v.toStr(a),
        };
    }

    /// Movement keywords for Direction (`dict(to=0)` or move's **kw).
    pub fn toDirection(kvs: []const KV, a: Allocator) ![]const @import("direction.zig").Direction.KV {
        const D = @import("direction.zig").Direction;
        var out: std.ArrayList(D.KV) = .empty;
        for (kvs) |kv| try out.append(a, .{ .key = kv.key, .value = try kv.val.toStr(a) });
        return out.items;
    }
};

/// Python's int() for a base-10 literal (sign, digits, single underscores).
pub fn parsePyInt(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var i: usize = 0;
    var neg = false;
    if (s[0] == '+' or s[0] == '-') {
        neg = s[0] == '-';
        i = 1;
    }
    if (i >= s.len) return null;
    var v: i64 = 0;
    var prev_us = true;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '_') {
            if (prev_us) return null;
            prev_us = true;
            continue;
        }
        if (c < '0' or c > '9') return null;
        prev_us = false;
        v = std.math.mul(i64, v, 10) catch return null;
        v = std.math.add(i64, v, c - '0') catch return null;
    }
    if (prev_us) return null;
    return if (neg) -v else v;
}

pub fn parsePyFloat(s: []const u8) ?f64 {
    if (s.len == 0) return null;
    // reject things Zig accepts but Python does not (hex floats)
    if (std.mem.findAny(u8, s, "xXpP") != null) return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

/// Arguments of a function command (positional and keyword, as Python passes
/// them) plus the quantifier.
pub const FArgs = struct {
    pos: []const Value = &.{},
    kw: []const Value.KV = &.{},
    narg: ?i64 = null,
    a: Allocator,

    /// The parameter at position `i` (if any) or named `name`.
    pub fn get(fa: *const FArgs, i: ?usize, name: []const u8) ?Value {
        for (fa.kw) |kv| if (std.mem.eql(u8, kv.key, name)) return kv.val;
        if (i) |idx| if (idx < fa.pos.len) return fa.pos[idx];
        return null;
    }

    pub fn str(fa: *const FArgs, i: ?usize, name: []const u8) ?[]const u8 {
        const v = fa.get(i, name) orelse return null;
        if (v == .none) return null;
        return v.toStr(fa.a) catch null;
    }

    pub fn boolean(fa: *const FArgs, i: ?usize, name: []const u8, default: bool) bool {
        const v = fa.get(i, name) orelse return default;
        return v.truthy();
    }

    pub fn optBool(fa: *const FArgs, i: ?usize, name: []const u8) ?bool {
        const v = fa.get(i, name) orelse return null;
        if (v == .none) return null;
        return v.truthy();
    }

    pub fn int(fa: *const FArgs, i: ?usize, name: []const u8) ?i64 {
        const v = fa.get(i, name) orelse return null;
        return v.asInt();
    }

    pub fn float(fa: *const FArgs, i: ?usize, name: []const u8) ?f64 {
        const v = fa.get(i, name) orelse return null;
        return v.asFloat();
    }

    /// Keyword arguments other than `skip` as Direction keywords.
    pub fn directionKw(fa: *const FArgs, skip: []const []const u8) ![]const @import("direction.zig").Direction.KV {
        var list: std.ArrayList(Value.KV) = .empty;
        outer: for (fa.kw) |kv| {
            for (skip) |s| if (std.mem.eql(u8, s, kv.key)) continue :outer;
            try list.append(fa.a, kv);
        }
        return Value.toDirection(list.items, fa.a);
    }

    pub fn nargF(fa: *const FArgs) ?f64 {
        return if (fa.narg) |n| @floatFromInt(n) else null;
    }
};

// ---------------------------------------------------------------------------
// Commands

pub const TabResult = union(enum) {
    none,
    /// Replaces the line.
    line: []const u8,
    /// Candidates to cycle through.
    list: []const []const u8,
};

pub const ActionFn = *const fn (*FM, *const FArgs) anyerror!void;

pub const Spec = struct {
    name: []const u8,
    exec: *const fn (*Cmd) anyerror!void,
    tab: ?*const fn (*Cmd, isize) anyerror!TabResult = null,
    quick: ?*const fn (*Cmd) bool = null,
    cancel: ?*const fn (*Cmd) void = null,
    resolve_macros: bool = true,
    escape_shell: bool = false,
    allow_abbrev: bool = true,
    /// The tab completion escapes `%` in the names it inserts itself.
    raw_tab: bool = false,
    /// Help text (ranger's docstring).
    doc: []const u8 = "",
    /// Set for FM actions exposed as commands (FunctionCommand).
    action: ?ActionFn = null,
};

/// An FM action (a method of ranger's Actions) usable as a command and from
/// `eval` as `fm.<name>(...)`.
pub const Action = struct {
    name: []const u8,
    f: ActionFn,
    doc: []const u8 = "",
};

fn execAction(c: *Cmd) anyerror!void {
    const fa = try c.functionArgs();
    try c.spec.action.?(c.fm, &fa);
}

const action_specs: [builtins.actions.len]Spec = blk: {
    var arr: [builtins.actions.len]Spec = undefined;
    for (builtins.actions, 0..) |act, i| {
        arr[i] = .{ .name = act.name, .exec = execAction, .doc = act.doc, .action = act.f };
    }
    break :blk arr;
};

const class_map = std.StaticStringMap(usize).initComptime(blk: {
    var kvs: [builtins.classes.len]struct { []const u8, usize } = undefined;
    for (builtins.classes, 0..) |s, i| kvs[i] = .{ s.name, i };
    break :blk kvs;
});

const action_map = std.StaticStringMap(usize).initComptime(blk: {
    var kvs: [builtins.actions.len]struct { []const u8, usize } = undefined;
    for (builtins.actions, 0..) |s, i| kvs[i] = .{ s.name, i };
    break :blk kvs;
});

/// The command class for `name` (config/commands.py classes take precedence
/// over FM actions, like ranger's command loading order).
pub fn builtinSpec(name: []const u8) ?*const Spec {
    if (class_map.get(name)) |i| return &builtins.classes[i];
    if (action_map.get(name)) |i| return &action_specs[i];
    return null;
}

pub fn actionByName(name: []const u8) ?ActionFn {
    if (action_map.get(name)) |i| return builtins.actions[i].f;
    return null;
}

/// All command names (classes, unshadowed actions and aliases), sorted.
pub fn allCommandNames(fm: *FM, a: Allocator) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (builtins.classes) |s| try list.append(a, s.name);
    for (builtins.actions) |s| {
        if (class_map.get(s.name) == null) try list.append(a, s.name);
    }
    for (fm.cmds.aliases.keys()) |k| {
        if (builtinSpec(k) == null) try list.append(a, k);
    }
    std.mem.sort([]const u8, list.items, {}, lessThanStr);
    return list.items;
}

fn lessThanStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

pub fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

/// Python's str.split() (whitespace-separated words).
pub fn splitWords(a: Allocator, line: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        while (i < line.len and isSpace(line[i])) i += 1;
        if (i >= line.len) break;
        const st = i;
        while (i < line.len and !isSpace(line[i])) i += 1;
        try out.append(a, line[st..i]);
    }
    return out.items;
}

pub fn firstWord(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len and isSpace(line[i])) i += 1;
    const st = i;
    while (i < line.len and !isSpace(line[i])) i += 1;
    return line[st..i];
}

/// A command being executed (ranger's Command instance).
pub const Cmd = struct {
    fm: *FM,
    /// Lives as long as the command.
    a: Allocator,
    spec: *const Spec,
    line: []const u8,
    args: []const []const u8,
    shifted: usize = 0,
    quantifier: ?u32 = null,
    quickly_executed: bool = false,
    wildcards: []const Key = &.{},

    pub fn init(fm: *FM, a: Allocator, spec: *const Spec, line: []const u8, quantifier: ?u32) !Cmd {
        return .{ .fm = fm, .a = a, .spec = spec, .line = line, .args = try splitWords(a, line), .quantifier = quantifier };
    }

    /// The n-th word (after shifts).
    pub fn arg(c: *const Cmd, n: usize) []const u8 {
        const i = n + c.shifted;
        return if (i < c.args.len) c.args[i] else "";
    }

    pub fn argc(c: *const Cmd) usize {
        return c.args.len -| c.shifted;
    }

    /// Everything from word n on, keeping the original spacing.
    pub fn rest(c: *const Cmd, n: usize) []const u8 {
        var got_space = true;
        var word_count: usize = 0;
        for (c.line, 0..) |ch, i| {
            if (isSpace(ch)) {
                if (!got_space) {
                    got_space = true;
                    word_count += 1;
                }
            } else if (got_space) {
                got_space = false;
                if (word_count == n + c.shifted) return c.line[i..];
            }
        }
        return "";
    }

    /// Words 0..n joined by spaces, plus a trailing space.
    pub fn start(c: *const Cmd, n: usize) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        const words = c.args[@min(c.shifted, c.args.len)..];
        for (words[0..@min(n, words.len)], 0..) |w, i| {
            if (i > 0) out.append(c.a, ' ') catch return "";
            out.appendSlice(c.a, w) catch return "";
        }
        out.append(c.a, ' ') catch return "";
        return out.items;
    }

    pub fn shift(c: *Cmd) void {
        c.shifted += 1;
    }

    /// The line up to and including its last space.
    pub fn firstpart(c: *const Cmd) []const u8 {
        const i = std.mem.findScalarLast(u8, c.line, ' ') orelse return "";
        return c.line[0 .. i + 1];
    }

    pub const Flags = struct { flags: []const u8, rest: []const u8 };

    /// ranger's parse_flags: leading `-xyz` words, `--` ends them.
    pub fn parseFlags(c: *const Cmd) Flags {
        var flags: std.ArrayList(u8) = .empty;
        const words = splitWords(c.a, c.line) catch return .{ .flags = "", .rest = "" };
        if (words.len == 0) return .{ .flags = "", .rest = "" };
        var r = std.mem.trimStart(u8, c.line, " \t\n\r");
        r = std.mem.trimStart(u8, r[words[0].len..], " \t\n\r");
        for (words[1..]) |w| {
            if (std.mem.eql(u8, w, "--")) {
                r = std.mem.trimStart(u8, r[2..], " \t\n\r");
                break;
            } else if (w.len > 1 and w[0] == '-') {
                r = std.mem.trimStart(u8, r[w.len..], " \t\n\r");
                flags.appendSlice(c.a, w[1..]) catch {};
            } else break;
        }
        return .{ .flags = flags.items, .rest = r };
    }

    pub const SettingLine = struct { name: []const u8, value: []const u8, name_complete: bool, toggle: bool, firstpart: []const u8 };

    /// ranger's parse_setting_line on rest(1): `name=value` or `name value`.
    pub fn parseSettingLineV1(c: *const Cmd) SettingLine {
        const r = c.rest(1);
        var out: SettingLine = .{ .name = "", .value = "", .name_complete = false, .toggle = false, .firstpart = c.firstpart() };
        // ^\s*([^\s]+?)=(.*)$
        const t = std.mem.trimStart(u8, r, " \t\n\r\x0b\x0c");
        if (t.len > 1) {
            if (std.mem.findScalarPos(u8, t, 1, '=')) |eq| {
                if (std.mem.findAny(u8, t[0..eq], " \t\n\r\x0b\x0c") == null and
                    std.mem.findScalar(u8, std.mem.trimEnd(u8, t[eq..], "\n"), '\n') == null)
                {
                    out.name = t[0..eq];
                    out.value = std.mem.trimEnd(u8, t[eq + 1 ..], "\n");
                    out.name_complete = true;
                    out.firstpart = std.mem.concat(c.a, u8, &.{ c.firstpart(), out.name, "=" }) catch c.firstpart();
                    return out;
                }
            }
        }
        out.name = c.arg(1);
        out.value = c.rest(2);
        out.name_complete = std.mem.findScalar(u8, r, ' ') != null;
        return out;
    }

    /// ranger's parse_setting_line_v2: like V1, and `name!` toggles.
    pub fn parseSettingLine(c: *const Cmd) SettingLine {
        var out = c.parseSettingLineV1();
        if (out.name.len >= 2 and out.name[out.name.len - 1] == '!') {
            out.toggle = true;
            out.name = out.name[0 .. out.name.len - 1];
            out.name_complete = true;
        }
        return out;
    }

    /// FunctionCommand argument parsing.
    pub fn functionArgs(c: *const Cmd) !FArgs {
        var pos: std.ArrayList(Value) = .empty;
        var kw: std.ArrayList(Value.KV) = .empty;
        const words = c.args[@min(c.shifted + 1, c.args.len)..];
        for (words) |w| {
            if (std.mem.findScalar(u8, w, '=')) |eq| {
                try kw.append(c.a, .{ .key = w[0..eq], .val = Value.parseWord(w[eq + 1 ..]) });
            } else try pos.append(c.a, Value.parseWord(w));
        }
        return .{ .pos = pos.items, .kw = kw.items, .narg = if (c.quantifier) |q| @intCast(q) else null, .a = c.a };
    }
};

pub const ResolveError = error{ Empty, NotFound, Ambiguous, OutOfMemory };

const Resolved = struct { spec: *const Spec, line: []const u8 };

/// True if `name` is a command or an alias.
pub fn commandExists(fm: *FM, name: []const u8) bool {
    return fm.cmds.aliases.contains(name) or builtinSpec(name) != null;
}

fn inList(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// Finds the command for a line, expanding aliases (ranger's CommandAlias
/// rewrites the line to `full_command + rest`). With `abbrev`, a unique
/// prefix of a command name is accepted (ranger's get_command). An alias is
/// expanded at most once per lookup, so `alias ls ls -l` reaches the
/// command that was there before, as with ranger's class capture.
fn resolveCommand(fm: *FM, a: Allocator, line_in: []const u8, abbrev: bool) ResolveError!Resolved {
    var line = std.mem.trimStart(u8, line_in, " \t\n\r");
    var expanded: [16][]const u8 = undefined;
    var n_expanded: usize = 0;
    while (true) {
        const name = firstWord(line);
        if (name.len == 0) return error.Empty;
        var full_name: []const u8 = name;
        const exact = commandExists(fm, name) and !(fm.cmds.aliases.contains(name) and inList(expanded[0..n_expanded], name) and builtinSpec(name) == null);
        if (!exact) {
            if (!abbrev) return error.NotFound;
            var found: ?[]const u8 = null;
            var count: usize = 0;
            const names = try allCommandNames(fm, a);
            for (names) |cand| {
                if (!std.mem.startsWith(u8, cand, name)) continue;
                if (builtinSpec(cand)) |s| if (!s.allow_abbrev and !fm.cmds.aliases.contains(cand)) continue;
                found = cand;
                count += 1;
            }
            if (count == 0) return error.NotFound;
            if (count > 1) return error.Ambiguous;
            full_name = found.?;
        }
        if (fm.cmds.aliases.get(full_name)) |full| {
            if (!inList(expanded[0..n_expanded], full_name) and n_expanded < expanded.len) {
                expanded[n_expanded] = full_name;
                n_expanded += 1;
                const rest = line[name.len..];
                line = if (std.mem.findScalar(u8, line, ' ') != null)
                    try std.mem.concat(a, u8, &.{ full, " ", std.mem.trimStart(u8, rest, " ") })
                else
                    full;
                line = std.mem.trimStart(u8, line, " \t\n\r");
                continue;
            }
        }
        const spec = builtinSpec(full_name) orelse return error.NotFound;
        return .{ .spec = spec, .line = line };
    }
}

/// The command of the console's line (for help on it).
pub fn consoleSpec(fm: *FM, a: Allocator) ResolveError!*const Spec {
    const r = try resolveCommand(fm, a, fm.console.text(), true);
    return r.spec;
}

pub fn reportError(fm: *FM, err: anyerror) void {
    switch (err) {
        error.OutOfMemory => fm.notifyBad("Out of memory", .{}),
        error.Reported => {},
        else => fm.notifyBad("{s}", .{sys.describe(err)}),
    }
}

pub const ExecOpts = struct {
    wildcards: []const Key = &.{},
    quantifier: ?u32 = null,
};

/// ranger's execute_console: alias expansion, macro substitution, execution.
pub fn executeConsole(fm: *FM, line_in: []const u8, opts: ExecOpts) void {
    if (fm.cmds.exec_depth >= 32) {
        fm.notifyBad("Command nesting is too deep: `{s}'", .{line_in});
        return;
    }
    fm.cmds.exec_depth += 1;
    defer fm.cmds.exec_depth -= 1;
    var arena = std.heap.ArenaAllocator.init(fm.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const r = resolveCommand(fm, a, line_in, false) catch |e| {
        switch (e) {
            error.Empty => {},
            error.NotFound => fm.notifyBad("Command not found: `{s}'", .{firstWord(line_in)}),
            error.Ambiguous => fm.notifyBad("Ambiguous command", .{}),
            error.OutOfMemory => reportError(fm, e),
        }
        return;
    };
    var line = r.line;
    if (r.spec.resolve_macros and std.mem.findScalar(u8, line, '%') != null) {
        line = substituteMacros(fm, a, line, opts.wildcards, r.spec.escape_shell) catch |e| {
            if (e == error.MacroFailed) fm.notifyBad("Could not apply macros to `{s}'", .{r.line}) else reportError(fm, e);
            return;
        };
    }
    var cmd = Cmd.init(fm, a, r.spec, line, opts.quantifier) catch |e| return reportError(fm, e);
    cmd.wildcards = opts.wildcards;
    r.spec.exec(&cmd) catch |e| reportError(fm, e);
}

// ---------------------------------------------------------------------------
// Macros

const MacroError = error{ MacroFailed, OutOfMemory };

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Python string.Template(`%`).safe_substitute with ranger's macros.
pub fn substituteMacros(fm: *FM, a: Allocator, s: []const u8, wildcards: []const Key, escape: bool) MacroError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var failed = false;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c != '%') {
            try out.append(a, c);
            i += 1;
            continue;
        }
        if (i + 1 < s.len and s[i + 1] == '%') {
            try out.append(a, '%');
            i += 2;
            continue;
        }
        var j = i + 1;
        while (j < s.len and isIdent(s[j])) j += 1;
        const name = s[i + 1 .. j];
        if (name.len == 0) {
            // ranger raises an obscure error here; keep the character
            try out.append(a, '%');
            i += 1;
            continue;
        }
        var val: std.ArrayList(u8) = .empty;
        const ok = try macroValue(fm, a, name, wildcards, escape, &val);
        if (ok) |good| {
            if (!good) failed = true;
            try out.appendSlice(a, val.items);
        } else {
            try out.appendSlice(a, s[i..j]);
        }
        i = j;
    }
    if (failed) return error.MacroFailed;
    return out.items;
}

fn quoteInto(a: Allocator, out: *std.ArrayList(u8), s: []const u8, escape: bool) !void {
    if (!escape) return out.appendSlice(a, s);
    // ranger's shell_quote: always single quotes
    try out.append(a, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, ch);
    }
    try out.append(a, '\'');
}

fn listInto(a: Allocator, out: *std.ArrayList(u8), items: []const []const u8, escape: bool) !void {
    for (items, 0..) |it, k| {
        if (k > 0) try out.append(a, ' ');
        try quoteInto(a, out, it, escape);
    }
}

/// Writes the value of macro `name`. Returns null for unknown macros, false
/// if the macro has no value (ranger's MACRO_FAIL).
fn macroValue(fm: *FM, a: Allocator, name: []const u8, wildcards: []const Key, escape: bool, out: *std.ArrayList(u8)) !?bool {
    const eql = std.mem.eql;
    // wildcards from the key binding
    if (wildcards.len > 0 and std.mem.startsWith(u8, name, "any")) {
        const rest_ = name[3..];
        var is_path = false;
        var idx_s = rest_;
        if (std.mem.startsWith(u8, rest_, "_path")) {
            is_path = true;
            idx_s = rest_[5..];
        }
        const idx: ?usize = if (idx_s.len == 0) 0 else std.fmt.parseInt(usize, idx_s, 10) catch null;
        if (idx) |k| if (k < wildcards.len) {
            var kb: [64]u8 = undefined;
            const ks = wildcardString(wildcards[k], &kb);
            if (is_path) {
                const key = unicode.decode(ks, 0).cp;
                if (ks.len > 0 and fm.bookmarks.get(key) != null) {
                    fm.bookmarks.updateIfOutdated();
                    try quoteInto(a, out, fm.bookmarks.get(key).?, escape);
                    return true;
                }
                return false;
            }
            try quoteInto(a, out, ks, escape);
            return true;
        };
    }
    if (eql(u8, name, "space")) {
        try quoteInto(a, out, " ", escape);
        return true;
    }
    if (eql(u8, name, "rangerdir")) {
        var pb: [sys.PATH_MAX]u8 = undefined;
        const exe = sys.readlink("/proc/self/exe", &pb) catch "/";
        try quoteInto(a, out, util.dirname(exe), escape);
        return true;
    }
    if (!fm.args.clean) {
        if (eql(u8, name, "confdir")) {
            try quoteInto(a, out, fm.confdir, escape);
            return true;
        }
        if (eql(u8, name, "datadir")) {
            try quoteInto(a, out, fm.datadir, escape);
            return true;
        }
    }
    if (name.len == 1) {
        const cwd = fm.thisdir();
        switch (name[0]) {
            'f' => {
                const e = fm.thisfile() orelse return false;
                try quoteInto(a, out, e.name, escape);
                return true;
            },
            'd' => {
                try quoteInto(a, out, cwd.path, escape);
                return true;
            },
            'p', 's' => {
                const sel = try dirSelection(a, cwd);
                var items: std.ArrayList([]const u8) = .empty;
                for (sel) |e| try items.append(a, if (name[0] == 'p') try util.join(a, cwd.path, e.name) else e.name);
                try listInto(a, out, items.items, escape);
                return true;
            },
            'c' => {
                try listInto(a, out, fm.copy_buffer.keys(), escape);
                return true;
            },
            't' => {
                var items: std.ArrayList([]const u8) = .empty;
                if (cwd.content_loaded) {
                    for (0..cwd.len()) |k| {
                        const e = cwd.at(k);
                        var pb: [sys.PATH_MAX]u8 = undefined;
                        if (fm.tags.get(cwd.entryPath(e, &pb)) != null) try items.append(a, e.name);
                    }
                }
                try listInto(a, out, items.items, escape);
                return true;
            },
            'D', 'F', 'P', 'S' => {
                const tab = nextTab(fm) orelse return null;
                return try tabMacro(fm, a, tab, std.ascii.toLower(name[0]), true, escape, out);
            },
            else => return null,
        }
    }
    if (name.len == 2 and name[0] >= '1' and name[0] <= '9' and std.mem.findScalar(u8, "dpsf", name[1]) != null) {
        const tab = fm.tabs.get(@intCast(name[0] - '0')) orelse return null;
        return try tabMacro(fm, a, tab, name[1], false, escape, out);
    }
    return null;
}

fn nextTab(fm: *FM) ?*fm_mod.Tab {
    // the tab after the current one in insertion order, wrapping around
    const ks = fm.tabs.keys();
    for (ks, 0..) |k, i| {
        if (k == fm.current_tab) return fm.tabs.values()[(i + 1) % ks.len];
    }
    return null;
}

fn tabMacro(fm: *FM, a: Allocator, tab: *fm_mod.Tab, which: u8, next: bool, escape: bool, out: *std.ArrayList(u8)) !?bool {
    _ = next;
    const d = fm.getDir(tab.path);
    switch (which) {
        'd' => {
            try quoteInto(a, out, d.path, escape);
            return true;
        },
        'f' => {
            if (!d.content_loaded) return false;
            const e = d.current() orelse return false;
            try quoteInto(a, out, try util.join(a, d.path, e.name), escape);
            return true;
        },
        'p', 's' => {
            const sel = try dirSelection(a, d);
            var items: std.ArrayList([]const u8) = .empty;
            for (sel) |e| try items.append(a, try util.join(a, d.path, e.name));
            try listInto(a, out, items.items, escape);
            return true;
        },
        else => return null,
    }
}

fn dirSelection(a: Allocator, d: *Directory) ![]const *Entry {
    if (!d.content_loaded) return &.{};
    return d.selection(a);
}

/// ranger's key_to_string for wildcard keys.
pub fn wildcardString(k: Key, buf: []u8) []const u8 {
    if (!k.ctrl and !k.alt and k.code < term.K.first_special and k.code > 32 and k.code != 127) {
        return unicode.encode(k.code, buf);
    }
    return term.keyName(k, buf);
}

// ---------------------------------------------------------------------------
// Keys

/// Dispatches a key press to the focused widget (console, task view, pager
/// or the browser), like ranger's UI.handle_key/press.
pub fn handleKey(fm: *FM, key: Key) void {
    fm.ui.setHint(null);
    if (fm.console.visible or fm.console.hasQuestion()) {
        if (!press(fm, .console, key)) consoleTypeKey(fm, key);
        return;
    }
    if (fm.ui.taskview_visible) {
        _ = press(fm, .taskview, key);
        return;
    }
    if (fm.ui.pager_visible) {
        _ = press(fm, .pager, key);
        return;
    }
    _ = press(fm, .browser, key);
}

/// Bracketed paste: text for the console, keys elsewhere (what a terminal
/// without bracketed paste would send to ranger).
pub fn handlePaste(fm: *FM, text: []const u8) void {
    if (fm.console.visible and !fm.console.hasQuestion()) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(fm.gpa);
        for (text) |ch| {
            buf.append(fm.gpa, if (ch == '\n' or ch == '\r' or ch == '\t') ' ' else ch) catch return;
        }
        var safe: std.ArrayList(u8) = .empty;
        defer safe.deinit(fm.gpa);
        safe.resize(fm.gpa, buf.items.len) catch return;
        const s = util.sanitizeInto(safe.items, buf.items);
        fm.console.insert(s);
        onLineChange(fm);
        return;
    }
    var it = unicode.Iterator{ .s = text };
    var n: usize = 0;
    while (it.next()) |cp| {
        if (n >= 4096) break;
        n += 1;
        const k: Key = switch (cp) {
            '\r', '\n' => .{ .code = term.K.enter },
            '\t' => .{ .code = term.K.tab },
            0x1b => .{ .code = term.K.escape },
            else => .{ .code = cp },
        };
        handleKey(fm, k);
    }
}

fn press(fm: *FM, ctx: keys.Context, key: Key) bool {
    const kb = &fm.keybuf;
    kb.setRoot(fm.keymaps.root(ctx));
    fm.clearMessage();
    kb.add(fm.gpa, key);
    fm.ui.draw_bookmarks = false;
    fm.ui.draw_hints = !kb.finished and kb.finished_quantifier;
    if (kb.result) |res| {
        const gen = fm.cmds.keymap_gen;
        const finished = kb.finished;
        const line = fm.gpa.dupe(u8, res) catch return true;
        defer fm.gpa.free(line);
        var wild: [16]Key = undefined;
        const nw = @min(wild.len, kb.wildcards.items.len);
        @memcpy(wild[0..nw], kb.wildcards.items[0..nw]);
        const q = kb.quantifier;
        executeConsole(fm, line, .{ .wildcards = wild[0..nw], .quantifier = q });
        if (finished or fm.cmds.keymap_gen != gen) {
            kb.clear();
            fm.ui.draw_hints = false;
        }
        return true;
    } else if (kb.finished) {
        kb.clear();
        return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Console

fn consoleTypeKey(fm: *FM, key: Key) void {
    const cp = key.printable() orelse return;
    if (fm.console.hasQuestion()) {
        if (cp < 128) _ = answerQuestion(fm, @intCast(cp));
        return;
    }
    var buf: [4]u8 = undefined;
    fm.console.insert(unicode.encode(cp, &buf));
    onLineChange(fm);
}

/// Builds the command for the console line (ranger's _get_cmd).
fn consoleCmd(fm: *FM, a: Allocator, quiet: bool) ?Cmd {
    const r = resolveCommand(fm, a, fm.console.text(), true) catch |e| {
        if (!quiet) switch (e) {
            error.NotFound => fm.notifyBad("Command not found: `{s}'", .{firstWord(fm.console.text())}),
            error.Ambiguous => fm.notifyBad("Ambiguous command", .{}),
            else => {},
        };
        return null;
    };
    // the console works on the typed line (aliases are expanded)
    return Cmd.init(fm, a, r.spec, r.line, null) catch null;
}

/// Runs the command's quick() after every change of the line.
pub fn onLineChange(fm: *FM) void {
    var arena = std.heap.ArenaAllocator.init(fm.gpa);
    defer arena.deinit();
    var cmd = consoleCmd(fm, arena.allocator(), true) orelse return;
    const quick = cmd.spec.quick orelse return;
    if (quick(&cmd)) {
        cmd.quickly_executed = true;
        fm.console.allow_close = true;
        cmd.spec.exec(&cmd) catch |e| reportError(fm, e);
        if (fm.console.allow_close) closeCommandPrompt(fm, false);
    }
}

/// <Enter> in the console.
pub fn consoleExecute(fm: *FM) void {
    if (fm.console.currentQuestion()) |q| {
        if (q.choices.len >= 1) {
            _ = answerQuestion(fm, q.choices[0]);
        } else if (fm.console.answer(0)) |qq| fm.console.freeAnswered(qq);
        return;
    }
    if (!fm.console.visible) return;
    fm.console.allow_close = true;
    const line = fm.gpa.dupe(u8, fm.console.text()) catch return;
    defer fm.gpa.free(line);
    executeConsole(fm, line, .{});
    if (fm.console.allow_close and fm.console.visible) closeCommandPrompt(fm, false);
}

/// <Esc> in the console.
pub fn consoleClose(fm: *FM) void {
    if (fm.console.currentQuestion()) |q| {
        if (q.choices.len >= 2) _ = answerQuestion(fm, q.choices[1]);
        return;
    }
    if (!fm.console.visible) return;
    closeCommandPrompt(fm, true);
}

pub fn closeCommandPrompt(fm: *FM, trigger_cancel: bool) void {
    if (trigger_cancel) {
        var arena = std.heap.ArenaAllocator.init(fm.gpa);
        defer arena.deinit();
        if (consoleCmd(fm, arena.allocator(), true)) |c| {
            var cmd = c;
            if (cmd.spec.cancel) |cancel| cancel(&cmd);
        }
    }
    fm.ui.hideInfo();
    fm.console.close();
}

/// <Tab> / <S-Tab> in the console.
pub fn consoleTab(fm: *FM, n: isize) void {
    const con = &fm.console;
    if (con.tab_list == null) {
        var arena = std.heap.ArenaAllocator.init(fm.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const res = getTab(fm, a, n) catch |e| {
            reportError(fm, e);
            return;
        };
        switch (res) {
            .none => {},
            .line => |l| {
                con.setLine(l);
                onLineChange(fm);
            },
            .list => |items| {
                var owned: std.ArrayList([]u8) = .empty;
                for (items) |it| {
                    const d = fm.gpa.dupe(u8, it) catch break;
                    owned.append(fm.gpa, d) catch {
                        fm.gpa.free(d);
                        break;
                    };
                }
                const sl = owned.toOwnedSlice(fm.gpa) catch {
                    for (owned.items) |x| fm.gpa.free(x);
                    owned.deinit(fm.gpa);
                    return;
                };
                con.setTabs(sl);
            },
        }
    }
    if (con.tab_list != null) {
        con.rotateTabs(n);
        onLineChange(fm);
    }
}

fn getTab(fm: *FM, a: Allocator, n: isize) !TabResult {
    const line = fm.console.text();
    if (std.mem.findScalar(u8, line, ' ') != null) {
        var cmd = consoleCmd(fm, a, false) orelse return .none;
        const t = cmd.spec.tab orelse return .none;
        const res = try t(&cmd, n);
        if (!cmd.spec.resolve_macros or cmd.spec.raw_tab) return res;
        // names with `%` would be taken for macros when the line runs
        switch (res) {
            .none => return res,
            .line => |l| return .{ .line = try escapeInserted(a, line, l) },
            .list => |items| {
                const out = try a.alloc([]const u8, items.len);
                for (items, 0..) |it, i| out[i] = try escapeInserted(a, line, it);
                return .{ .list = out };
            },
        }
    }
    // command_generator
    var list: std.ArrayList([]const u8) = .empty;
    for (try allCommandNames(fm, a)) |name| {
        if (std.mem.startsWith(u8, name, line)) try list.append(a, try std.mem.concat(a, u8, &.{ name, " " }));
    }
    if (list.items.len == 0) return .none;
    return .{ .list = list.items };
}

/// Doubles `%` in the part of a completion that is not already typed.
fn escapeInserted(a: Allocator, line: []const u8, res: []const u8) ![]const u8 {
    var p: usize = 0;
    while (p < line.len and p < res.len and line[p] == res[p]) p += 1;
    if (std.mem.findScalar(u8, res[p..], '%') == null) return res;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, res[0..p]);
    for (res[p..]) |ch| {
        if (ch == '%') try out.append(a, '%');
        try out.append(a, ch);
    }
    return out.items;
}

/// Answers the pending question; false if `ans` is not one of its choices.
pub fn answerQuestion(fm: *FM, ans: u8) bool {
    const q = fm.console.answer(ans) orelse return false;
    defer fm.console.freeAnswered(q);
    switch (q.kind) {
        .delete, .trash => {
            if (ans != 'y' and ans != 'Y') return true;
            var arena = std.heap.ArenaAllocator.init(fm.gpa);
            defer arena.deinit();
            var paths: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, q.payload, 0);
            while (it.next()) |p| {
                if (p.len > 0) paths.append(arena.allocator(), p) catch return true;
            }
            if (q.kind == .delete) builtins.deletePaths(fm, paths.items) else builtins.trashPaths(fm, paths.items);
        },
        .help => switch (ans) {
            'm' => builtins.displayHelp(fm),
            'k' => builtins.dumpKeybindings(fm, &.{}),
            'c' => builtins.dumpCommands(fm),
            's' => builtins.dumpSettings(fm),
            else => {},
        },
        .quit, .generic => {},
    }
    return true;
}

// ---------------------------------------------------------------------------
// Configuration files

/// Executes every line of an rc.conf text (ranger's fm.source).
pub fn sourceText(fm: *FM, text: []const u8) void {
    if (fm.cmds.source_depth >= 8) {
        fm.notifyBad("source: nesting is too deep", .{});
        return;
    }
    fm.cmds.source_depth += 1;
    defer fm.cmds.source_depth -= 1;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\n");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.trim(u8, line, " \t\r\n\x0b\x0c").len == 0) continue;
        executeConsole(fm, line, .{});
    }
}

pub fn sourceFile(fm: *FM, path_in: []const u8) bool {
    const path = util.expandTilde(fm.gpa, path_in, fm.home) catch return false;
    defer fm.gpa.free(path);
    const data = sys.readFile(fm.gpa, path, 16 << 20) catch |e| {
        fm.notifyBad("Unable to read {s}: {s}", .{ path, sys.describe(e) });
        return false;
    };
    defer fm.gpa.free(data);
    sourceText(fm, data);
    return true;
}

fn readable(path: []const u8) bool {
    return sys.access(path, sys.R_OK) and !sys.isDir(path);
}

/// ranger's load_settings: the default rc.conf (unless
/// RANGER_LOAD_DEFAULT_RC=FALSE and a custom one exists), the system one and
/// the user's. A ranger rc.conf is used when zranger has none of its own.
pub fn loadConfig(fm: *FM) void {
    if (fm.args.clean) {
        sourceText(fm, default_rc);
        return;
    }
    var cb: [sys.PATH_MAX]u8 = undefined;
    var custom: []const u8 = fm.confPath(&cb, "rc.conf");
    var rb: [sys.PATH_MAX]u8 = undefined;
    if (!readable(custom)) {
        if (rangerConfPath(fm, &rb, "rc.conf")) |p| {
            if (readable(p)) custom = p;
        }
    }
    const system = "/etc/zranger/rc.conf";
    const custom_ok = readable(custom);
    const system_ok = readable(system);
    const env_v = fm.env.get("ZRANGER_LOAD_DEFAULT_RC") orelse fm.env.get("RANGER_LOAD_DEFAULT_RC") orelse "TRUE";
    if (!std.ascii.eqlIgnoreCase(env_v, "FALSE") or !(custom_ok or system_ok)) sourceText(fm, default_rc);
    if (system_ok) _ = sourceFile(fm, system);
    if (custom_ok) _ = sourceFile(fm, custom);
}

/// ranger's own configuration directory (for reusing an existing setup).
fn rangerConfPath(fm: *FM, buf: []u8, name: []const u8) ?[]const u8 {
    if (fm.args.confdir != null) return null;
    if (fm.env.get("XDG_CONFIG_HOME")) |x| {
        if (x.len > 0 and x[0] == '/') return std.fmt.bufPrint(buf, "{s}/ranger/{s}", .{ x, name }) catch null;
    }
    return std.fmt.bufPrint(buf, "{s}/.config/ranger/{s}", .{ fm.home, name }) catch null;
}

/// Loads rifle.conf: the user's, the system's, ranger's, or the built-in one.
pub fn reloadRifle(fm: *FM) void {
    var arena = std.heap.ArenaAllocator.init(fm.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var text: []const u8 = default_rifle;
    if (!fm.args.clean) {
        var cb: [sys.PATH_MAX]u8 = undefined;
        var rb: [sys.PATH_MAX]u8 = undefined;
        const candidates = [_]?[]const u8{ fm.confPath(&cb, "rifle.conf"), "/etc/zranger/rifle.conf", rangerConfPath(fm, &rb, "rifle.conf") };
        for (candidates) |c_opt| {
            const c = c_opt orelse continue;
            if (!readable(c)) continue;
            text = sys.readFile(a, c, 4 << 20) catch continue;
            break;
        }
    }
    fm.rifle.load(text) catch |e| {
        fm.notifyBad("Failed to load rifle.conf: {s}", .{sys.describe(e)});
        fm.rifle.load(default_rifle) catch {};
    };
}

pub fn loadConsoleHistory(fm: *FM) void {
    const m: ?usize = if (fm.cfg.eff.max_console_history_size) |v| v else null;
    fm.console.backup.maxlen = m;
    fm.console.history.maxlen = m;
    if (fm.args.clean) return;
    var pb: [sys.PATH_MAX]u8 = undefined;
    const p = fm.dataPath(&pb, "history");
    const data = sys.readFile(fm.gpa, p, 16 << 20) catch return;
    defer fm.gpa.free(data);
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (it.index == null and line.len == 0) break; // after the final newline
        fm.console.backup.add(fm.gpa, line) catch break;
    }
}

pub fn saveConsoleHistory(fm: *FM) void {
    var pb: [sys.PATH_MAX]u8 = undefined;
    const p = fm.dataPath(&pb, "history");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(fm.gpa);
    for (fm.console.backup.items.items) |line| {
        out.appendSlice(fm.gpa, line) catch return;
        out.append(fm.gpa, '\n') catch return;
    }
    sys.writeFileAtomic(p, out.items) catch |e| fm.notifyBad("Failed to write history file: {s}", .{sys.describe(e)});
}

// ---------------------------------------------------------------------------
// Linemodes

pub fn linemodeByName(name: []const u8) ?Linemode {
    if (std.mem.eql(u8, name, "normal")) return .filename;
    return std.meta.stringToEnum(Linemode, name);
}

/// The linemode of an entry: `:linemode` of its directory, else the first
/// matching `default_linemode` rule.
pub fn linemodeOf(fm: *FM, d: *const Directory, e: *const Entry, full: []const u8) Linemode {
    _ = e;
    if (d.linemode) |m| return m;
    for (fm.cmds.linemode_rules.items) |*r| {
        const m = r.mode orelse continue;
        switch (r.method) {
            .always => return m,
            .path => if (r.re) |*re| {
                if (re.isMatch(full)) return m;
            },
            .tag => if (fm.tags.get(full)) |t| {
                if (std.mem.findScalar(u8, r.tags, t) != null) return m;
            },
        }
    }
    return .filename;
}

/// The infostring of a linemode: null = use the default (size) infostring,
/// "" = none.
pub fn linemodeInfo(fm: *FM, lm: Linemode, e: *const Entry, full: []const u8, buf: []u8, size_opts: util.SizeOpts) ?[]const u8 {
    switch (lm) {
        .filename => return null,
        .permissions => return "",
        .metatitle => {
            const m = fm.cmds.meta.lookup(fm.gpa, full, fm.cfg.eff.metadata_deep_search) orelse return null;
            if (m.get("title") == null) return null; // falls back to "filename"
            const authors = m.get("authors") orelse return "";
            const end = std.mem.findScalar(u8, authors, ',') orelse authors.len;
            const n = @min(end, buf.len);
            @memcpy(buf[0..n], authors[0..n]);
            return buf[0..n];
        },
        .fileinfo => {
            if (e.is_dir) return null;
            return fileDescription(fm, e, full, buf);
        },
        .mtime, .sizemtime, .humanreadablemtime, .sizehumanreadablemtime => {
            if (!e.stat_ok) return "?";
            var w = std.Io.Writer.fixed(buf);
            if (lm == .sizemtime or lm == .sizehumanreadablemtime) {
                if (e.is_dir and fm.cumulative.get(full) == null) {
                    if (e.count >= 0) w.print("{d}", .{e.count}) catch {};
                } else {
                    var hb: [32]u8 = undefined;
                    const sz: u64 = if (e.is_dir) fm.cumulative.get(full).? else e.st.size;
                    w.writeAll(util.humanReadable(&hb, sz, size_opts)) catch {};
                }
                w.writeByte(' ') catch {};
            }
            var tb: [64]u8 = undefined;
            const t = switch (lm) {
                .mtime, .sizemtime => timefmt.strftime(&tb, "%Y-%m-%d %H:%M", fm.zone.local(e.st.mtime)),
                else => timefmt.humanReadableTime(&tb, &fm.zone, e.st.mtime, sys.realtime()),
            };
            if (lm == .sizehumanreadablemtime) {
                // "%s %11s"
                var pad = 11 -| unicode.width(t);
                while (pad > 0) : (pad -= 1) w.writeByte(' ') catch {};
            }
            w.writeAll(t) catch {};
            return w.buffered();
        },
    }
}

/// The file name part of a line in the given linemode.
pub fn linemodeTitle(fm: *FM, lm: Linemode, e: *const Entry, full: []const u8, buf: []u8) []const u8 {
    switch (lm) {
        .permissions => {
            var w = std.Io.Writer.fixed(buf);
            var pbuf: [10]u8 = undefined;
            var ub: [64]u8 = undefined;
            var gb: [64]u8 = undefined;
            const user = if (e.stat_ok) fm.users.userName(e.st.uid, &ub) else "?";
            const group = if (e.stat_ok) fm.users.groupName(e.st.gid, &gb) else "?";
            w.print("{s} {s} {s} {s}", .{ permissionString(e, &pbuf), user, group, e.name }) catch {};
            return w.buffered();
        },
        .metatitle => {
            const m = fm.cmds.meta.lookup(fm.gpa, full, fm.cfg.eff.metadata_deep_search) orelse return e.name;
            const title = m.get("title") orelse return e.name;
            var w = std.Io.Writer.fixed(buf);
            if (m.get("year")) |y| {
                if (y.len > 0) {
                    w.print("{s} - {s}", .{ y, title }) catch {};
                    return w.buffered();
                }
            }
            return title;
        },
        else => return e.name,
    }
}

/// ranger's get_permission_string.
pub fn permissionString(e: *const Entry, buf: *[10]u8) []const u8 {
    if (!e.stat_ok) {
        @memcpy(buf, "----------");
        return buf;
    }
    // ranger's get_permission_string: d, l or -, then rwx three times
    const m = e.st.mode;
    buf[0] = if (e.is_dir) 'd' else if (e.is_link) 'l' else '-';
    const chars = "rwxrwxrwx";
    var bit: u32 = 0o400;
    for (0..9) |i| {
        buf[1 + i] = if (m & bit != 0) chars[i] else '-';
        bit >>= 1;
    }
    return buf;
}

/// A short description of a file's type (the `fileinfo` linemode; ranger
/// runs `file -Lb` for every line).
fn fileDescription(fm: *FM, e: *const Entry, full: []const u8, buf: []u8) []const u8 {
    _ = fm;
    if (!e.exists) return "broken symbolic link";
    if (e.st.isFifo()) return "fifo (named pipe)";
    if (e.st.isSock()) return "socket";
    if (e.st.isDevice()) return "device";
    if (e.st.size == 0) return "empty";
    var head: [512]u8 = undefined;
    const fd = sys.openRead(full) catch return "unknown";
    defer sys.close(fd);
    const n = sys.read(fd, &head) catch 0;
    const m = mime.detect(e.name, head[0..n]);
    const len = @min(m.len, buf.len);
    @memcpy(buf[0..len], m[0..len]);
    return buf[0..len];
}

test "command line parsing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const spec = builtinSpec("shell").?;
    var c = try Cmd.init(undefined, a, spec, "shell -t ls -l", null);
    var f = c.parseFlags();
    try std.testing.expectEqualStrings("t", f.flags);
    try std.testing.expectEqualStrings("ls -l", f.rest);
    c = try Cmd.init(undefined, a, spec, "shell -f -- -q test", null);
    f = c.parseFlags();
    try std.testing.expectEqualStrings("f", f.flags);
    try std.testing.expectEqualStrings("-q test", f.rest);
    c = try Cmd.init(undefined, a, spec, "shell -foo -bar rest of the command", null);
    f = c.parseFlags();
    try std.testing.expectEqualStrings("foobar", f.flags);
    try std.testing.expectEqualStrings("rest of the command", f.rest);
    c = try Cmd.init(undefined, a, spec, "cd  /some   path ", null);
    try std.testing.expectEqualStrings("/some   path ", c.rest(1));
    try std.testing.expectEqualStrings("path ", c.rest(2));
    try std.testing.expectEqualStrings("cd /some ", c.start(2));
    c.shift();
    try std.testing.expectEqualStrings("path ", c.rest(1));
    c = try Cmd.init(undefined, a, spec, "set foo=bar", null);
    var sl = c.parseSettingLine();
    try std.testing.expectEqualStrings("foo", sl.name);
    try std.testing.expectEqualStrings("bar", sl.value);
    try std.testing.expect(sl.name_complete);
    c = try Cmd.init(undefined, a, spec, "set foo", null);
    sl = c.parseSettingLine();
    try std.testing.expect(!sl.name_complete);
    c = try Cmd.init(undefined, a, spec, "set foo ", null);
    sl = c.parseSettingLine();
    try std.testing.expect(sl.name_complete);
    c = try Cmd.init(undefined, a, spec, "set myoption myvalue", null);
    sl = c.parseSettingLine();
    try std.testing.expectEqualStrings("myoption", sl.name);
    try std.testing.expectEqualStrings("myvalue", sl.value);
    c = try Cmd.init(undefined, a, spec, "set foo!", null);
    sl = c.parseSettingLine();
    try std.testing.expect(sl.toggle);
    try std.testing.expectEqualStrings("foo", sl.name);
    c = try Cmd.init(undefined, a, spec, "move down=1 pages=True 3 x", 2);
    const fa = try c.functionArgs();
    try std.testing.expectEqual(@as(usize, 2), fa.kw.len);
    try std.testing.expectEqual(@as(i64, 1), fa.kw[0].val.int);
    try std.testing.expect(fa.kw[1].val.boolean);
    try std.testing.expectEqual(@as(i64, 3), fa.pos[0].int);
    try std.testing.expectEqualStrings("x", fa.pos[1].str);
    try std.testing.expectEqual(@as(?i64, 2), fa.narg);
    try std.testing.expectEqual(@as(?i64, -12), parsePyInt("-1_2"));
    try std.testing.expectEqual(@as(?i64, null), parsePyInt("1__2"));
    try std.testing.expect(Value.parseWord("0.5") == .float);
}
