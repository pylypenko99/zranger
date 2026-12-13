//! `:eval`: a small Python interpreter for ranger's eval command.
//!
//! ranger hands the argument of `eval` to Python's eval() (exec() when it is
//! not an expression) with `fm`, `cmd` (fm.execute_console), `p` (fm.notify)
//! and `quantifier` in scope. zranger has no Python, so this module
//! implements the part of the language that such one-liners use:
//!
//!   * literals (int, float, str with escapes and prefixes, f-strings),
//!     every operator, chained comparisons, `x if c else y`, `and`/`or`/`not`;
//!   * list/tuple/dict/set displays, list/dict/set comprehensions and
//!     generator arguments, subscripts and slices;
//!   * calls with positional, keyword, `*args` and `**kwargs` arguments;
//!   * statements: expressions, (augmented, chained, tuple) assignment,
//!     `del`, `assert`, `pass`, `import`/`from ... import`, and `for`, `if`/
//!     `elif`/`else` and `while` with one-line bodies, `break`, `continue`;
//!   * the common builtins and the methods of str, list, tuple and dict,
//!     str.format() and %-formatting with the format mini-language;
//!   * the objects: `fm` (all of its actions, `thisfile`, `thisdir`,
//!     `thistab`, `tabs`, `settings`, ...), `fm.ui.console`,
//!     `fm.ui.taskview`, `os`, `os.path`, `os.environ` and `ranger`.
//!
//! The interpreter evaluates while it parses. Code that must not run (the
//! other branch of `and`/`or`/`if`, loop bodies after the last iteration) is
//! parsed with evaluation switched off, and loop bodies are parsed again for
//! every iteration. Variables live for one `eval` (like in ranger, where they
//! are locals of the command's execute()).
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");
const unicode = @import("unicode.zig");
const config = @import("config.zig");
const commands = @import("commands.zig");
const actions = @import("actions.zig");
const builtins = @import("builtins.zig");
const pypath = @import("pypath.zig");
const mime = @import("mime.zig");
const fm_mod = @import("fm.zig");
const dirmod = @import("dir.zig");
const Direction = @import("direction.zig").Direction;

const FM = fm_mod.FM;
const Directory = dirmod.Directory;
const Entry = dirmod.Entry;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const E = error{ Py, Reported, Break, Continue, OutOfMemory };

/// Bounds that turn runaway code into an exception instead of a hang.
const max_steps = 5_000_000;
const max_len = 1 << 24;
const max_depth = 100;

/// Runs `code` like ranger's `eval [-q] code`.
pub fn run(fm: *FM, code: []const u8, quiet: bool, quantifier: ?u32) void {
    var arena = std.heap.ArenaAllocator.init(fm.gpa);
    defer arena.deinit();
    var vars: std.StringHashMapUnmanaged(Val) = .empty;
    var it: Interp = .{
        .fm = fm,
        .a = arena.allocator(),
        .vars = &vars,
        .quantifier = quantifier,
        .code = code,
        .quiet = quiet,
    };
    it.runTop() catch |e| switch (e) {
        error.Py => fm.notifyBad("The error `{s}` was caused by evaluating the following code: `{s}`", .{ it.err, code }),
        error.OutOfMemory => fm.notifyBad("Out of memory", .{}),
        error.Reported, error.Break, error.Continue => {},
    };
}

// ---------------------------------------------------------------------------
// Tokens

const Tok = struct {
    kind: Kind,
    /// Name or operator text; the decoded value of a string literal.
    s: []const u8 = "",
    int: i64 = 0,
    float: f64 = 0,
    fstr: bool = false,
    line: u32 = 1,

    const Kind = enum { name, int, float, str, op, nl, eof };
};

const LexError = struct { msg: []const u8 = "", line: u32 = 1 };

const ops3 = [_][]const u8{ "**=", "//=", ">>=", "<<=", "..." };
const ops2 = [_][]const u8{ "**", "//", "==", "!=", "<=", ">=", "<<", ">>", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "@=", "->", ":=" };
const aug_ops = [_][]const u8{ "+=", "-=", "*=", "/=", "//=", "%=", "**=", ">>=", "<<=", "&=", "|=", "^=", "@=" };

const keywords = std.StaticStringMap(void).initComptime(.{
    .{"False"},  .{"None"},   .{"True"},     .{"and"},    .{"as"},     .{"assert"}, .{"async"},
    .{"await"},  .{"break"},  .{"class"},    .{"continue"}, .{"def"},  .{"del"},    .{"elif"},
    .{"else"},   .{"except"}, .{"finally"},  .{"for"},    .{"from"},   .{"global"}, .{"if"},
    .{"import"}, .{"in"},     .{"is"},       .{"lambda"}, .{"nonlocal"}, .{"not"}, .{"or"},
    .{"pass"},   .{"raise"},  .{"return"},   .{"try"},    .{"while"},  .{"with"},   .{"yield"},
});

fn matchOp(s: []const u8) ?[]const u8 {
    for (ops3) |o| if (std.mem.startsWith(u8, s, o)) return s[0..3];
    for (ops2) |o| if (std.mem.startsWith(u8, s, o)) return s[0..2];
    if (std.mem.findScalar(u8, "+-*/%()[]{},:.;=<>&|^~@", s[0]) != null) return s[0..1];
    return null;
}

fn isAugOp(s: []const u8) bool {
    for (aug_ops) |o| if (eql(u8, s, o)) return true;
    return false;
}

fn opens(s: []const u8) bool {
    return s.len == 1 and (s[0] == '(' or s[0] == '[' or s[0] == '{');
}

fn closes(s: []const u8) bool {
    return s.len == 1 and (s[0] == ')' or s[0] == ']' or s[0] == '}');
}

fn isStrPrefix(w: []const u8) bool {
    if (w.len == 0 or w.len > 2) return false;
    var r = false;
    var b = false;
    var f = false;
    var u = false;
    for (w) |ch| switch (std.ascii.toLower(ch)) {
        'r' => {
            if (r) return false;
            r = true;
        },
        'b' => {
            if (b) return false;
            b = true;
        },
        'f' => {
            if (f) return false;
            f = true;
        },
        'u' => {
            if (u) return false;
            u = true;
        },
        else => return false,
    };
    return !(u and w.len > 1) and !(b and f);
}

fn lex(a: Allocator, src: []const u8, le: *LexError) E![]Tok {
    var out: std.ArrayList(Tok) = .empty;
    var i: usize = 0;
    var depth: usize = 0;
    var line: u32 = 1;
    while (i < src.len) {
        const c = src[i];
        switch (c) {
            ' ', '\t', 0x0c => {
                i += 1;
                continue;
            },
            '#' => {
                while (i < src.len and src[i] != '\n') i += 1;
                continue;
            },
            '\\' => {
                var j = i + 1;
                if (j < src.len and src[j] == '\r') j += 1;
                if (j < src.len and src[j] == '\n') {
                    i = j + 1;
                    line += 1;
                    continue;
                }
                le.* = .{ .msg = "unexpected character after line continuation character", .line = line };
                return error.Py;
            },
            '\n', '\r' => {
                const tok_line = line;
                if (c == '\n') line += 1;
                i += 1;
                if (depth == 0 and out.items.len > 0 and out.items[out.items.len - 1].kind != .nl)
                    try out.append(a, .{ .kind = .nl, .line = tok_line });
                continue;
            },
            else => {},
        }
        if (std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80) {
            const st = i;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_' or src[i] >= 0x80)) i += 1;
            const word = src[st..i];
            if (i < src.len and (src[i] == '\'' or src[i] == '"') and isStrPrefix(word)) {
                try out.append(a, try lexString(a, src, &i, &line, word, le));
            } else try out.append(a, .{ .kind = .name, .s = word, .line = line });
            continue;
        }
        if (std.ascii.isDigit(c) or (c == '.' and i + 1 < src.len and std.ascii.isDigit(src[i + 1]))) {
            var t = try lexNumber(a, src, &i, le, line);
            t.line = line;
            try out.append(a, t);
            continue;
        }
        if (c == '\'' or c == '"') {
            try out.append(a, try lexString(a, src, &i, &line, "", le));
            continue;
        }
        const op = matchOp(src[i..]) orelse {
            const d = unicode.decode(src, i);
            const n: usize = @max(1, d.len);
            le.* = .{
                .msg = try std.fmt.allocPrint(a, "invalid character '{s}' (U+{X:0>4})", .{ src[i..@min(src.len, i + n)], @as(u32, d.cp) }),
                .line = line,
            };
            return error.Py;
        };
        if (opens(op)) depth += 1 else if (closes(op)) depth -|= 1;
        try out.append(a, .{ .kind = .op, .s = op, .line = line });
        i += op.len;
    }
    if (out.items.len > 0 and out.items[out.items.len - 1].kind == .nl) out.items.len -= 1;
    try out.append(a, .{ .kind = .eof, .line = line });
    return out.items;
}

fn appendCp(a: Allocator, out: *std.ArrayList(u8), cp_in: u32) !void {
    const cp: u21 = if (cp_in > 0x10FFFF or (cp_in >= 0xD800 and cp_in <= 0xDFFF)) 0xFFFD else @intCast(cp_in);
    var b: [4]u8 = undefined;
    try out.appendSlice(a, unicode.encode(cp, &b));
}

fn lexString(a: Allocator, src: []const u8, ip: *usize, line: *u32, prefix: []const u8, le: *LexError) E!Tok {
    var raw = false;
    var fstr = false;
    for (prefix) |p| switch (std.ascii.toLower(p)) {
        'r' => raw = true,
        'f' => fstr = true,
        else => {},
    };
    const start_line = line.*;
    var i = ip.*;
    const q = src[i];
    const triple = i + 2 < src.len and src[i + 1] == q and src[i + 2] == q;
    i += if (triple) 3 else 1;
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        if (i >= src.len or (!triple and (src[i] == '\n' or src[i] == '\r'))) {
            le.* = .{
                .msg = if (triple) "unterminated triple-quoted string literal" else "unterminated string literal",
                .line = start_line,
            };
            return error.Py;
        }
        const c = src[i];
        if (c == q) {
            if (!triple) {
                i += 1;
                break;
            }
            if (i + 2 < src.len and src[i + 1] == q and src[i + 2] == q) {
                i += 3;
                break;
            }
        }
        if (c == '\n') line.* += 1;
        if (c == '\\' and i + 1 < src.len) {
            const n = src[i + 1];
            if (raw) {
                try out.appendSlice(a, src[i .. i + 2]);
                if (n == '\n') line.* += 1;
                i += 2;
                continue;
            }
            i += 2;
            switch (n) {
                '\n' => line.* += 1,
                '\\', '\'', '"' => try out.append(a, n),
                'n' => try out.append(a, '\n'),
                't' => try out.append(a, '\t'),
                'r' => try out.append(a, '\r'),
                'a' => try out.append(a, 7),
                'b' => try out.append(a, 8),
                'f' => try out.append(a, 12),
                'v' => try out.append(a, 11),
                '0'...'7' => {
                    var v: u32 = n - '0';
                    var k: usize = 0;
                    while (k < 2 and i < src.len and src[i] >= '0' and src[i] <= '7') : (k += 1) {
                        v = v * 8 + (src[i] - '0');
                        i += 1;
                    }
                    try appendCp(a, &out, v);
                },
                'x', 'u', 'U' => {
                    const nd: usize = switch (n) {
                        'x' => 2,
                        'u' => 4,
                        else => 8,
                    };
                    const v = if (i + nd <= src.len) std.fmt.parseInt(u32, src[i .. i + nd], 16) catch null else null;
                    if (v == null) {
                        le.* = .{ .msg = try std.fmt.allocPrint(a, "(unicode error) truncated \\{c} escape", .{n}), .line = line.* };
                        return error.Py;
                    }
                    i += nd;
                    try appendCp(a, &out, v.?);
                },
                else => {
                    try out.append(a, '\\');
                    try out.append(a, n);
                },
            }
            continue;
        }
        try out.append(a, c);
        i += 1;
    }
    ip.* = i;
    return .{ .kind = .str, .s = out.items, .fstr = fstr, .line = start_line };
}

fn lexNumber(a: Allocator, src: []const u8, ip: *usize, le: *LexError, line: u32) E!Tok {
    var i = ip.*;
    const st = i;
    if (src[i] == '0' and i + 1 < src.len and std.mem.findScalar(u8, "xXoObB", src[i + 1]) != null) {
        const base: u8 = switch (std.ascii.toLower(src[i + 1])) {
            'x' => 16,
            'o' => 8,
            else => 2,
        };
        i += 2;
        var digits: std.ArrayList(u8) = .empty;
        while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) : (i += 1) {
            if (src[i] != '_') try digits.append(a, src[i]);
        }
        ip.* = i;
        const v = std.fmt.parseInt(i64, digits.items, base) catch |e| {
            le.* = .{ .msg = if (e == error.Overflow) "integer literal too large" else "invalid digit in numeric literal", .line = line };
            return error.Py;
        };
        return .{ .kind = .int, .int = v };
    }
    while (i < src.len and (std.ascii.isDigit(src[i]) or src[i] == '_')) i += 1;
    var is_float = false;
    if (i < src.len and src[i] == '.') {
        is_float = true;
        i += 1;
        while (i < src.len and (std.ascii.isDigit(src[i]) or src[i] == '_')) i += 1;
    }
    if (i < src.len and (src[i] == 'e' or src[i] == 'E')) {
        var j = i + 1;
        if (j < src.len and (src[j] == '+' or src[j] == '-')) j += 1;
        if (j < src.len and std.ascii.isDigit(src[j])) {
            is_float = true;
            i = j;
            while (i < src.len and (std.ascii.isDigit(src[i]) or src[i] == '_')) i += 1;
        }
    }
    ip.* = i;
    if (i < src.len and (std.ascii.isAlphabetic(src[i]) or src[i] == '_')) {
        le.* = .{
            .msg = if (src[i] == 'j' or src[i] == 'J') "complex numbers are not supported" else "invalid decimal literal",
            .line = line,
        };
        return error.Py;
    }
    var text: std.ArrayList(u8) = .empty;
    for (src[st..i]) |ch| if (ch != '_') try text.append(a, ch);
    if (is_float) {
        const f = std.fmt.parseFloat(f64, text.items) catch {
            le.* = .{ .msg = "invalid decimal literal", .line = line };
            return error.Py;
        };
        return .{ .kind = .float, .float = f };
    }
    if (text.items.len > 1 and text.items[0] == '0' and std.mem.trimStart(u8, text.items, "0").len > 0) {
        le.* = .{ .msg = "leading zeros in decimal integer literals are not permitted", .line = line };
        return error.Py;
    }
    const v = std.fmt.parseInt(i64, text.items, 10) catch {
        le.* = .{ .msg = "integer literal too large", .line = line };
        return error.Py;
    };
    return .{ .kind = .int, .int = v };
}

// ---------------------------------------------------------------------------
// Values

const List = std.ArrayList(Val);

const Val = union(enum) {
    none,
    boolean: bool,
    int: i64,
    float: f64,
    str: []const u8,
    list: *List,
    tuple: []const Val,
    dict: *Dict,
    obj: Obj,
    builtin: Builtin,
    method: *const Method,
};

/// Insertion-ordered; dictionaries here are small.
const Dict = struct {
    keys: List = .empty,
    vals: List = .empty,

    fn find(d: *const Dict, k: Val) ?usize {
        for (d.keys.items, 0..) |x, i| if (valEql(x, k)) return i;
        return null;
    }
};

const Method = struct { self: Val, name: []const u8 };

const KV = struct { key: []const u8, val: Val };

const Obj = union(enum) {
    fm,
    ui,
    console,
    taskview,
    pager,
    settings,
    os,
    os_path,
    environ,
    ranger,
    tab: i32,
    file: *const FileInfo,
    stat: *const FileInfo,
};

/// A snapshot of a file (ranger's File and Directory objects).
const FileInfo = struct {
    path: []const u8,
    rel: []const u8,
    is_dir: bool = false,
    is_link: bool = false,
    exists: bool = true,
    marked: bool = false,
    stat_ok: bool = true,
    st: sys.Stat = .{},
    size: u64 = 0,
};

const Builtin = enum {
    len,
    str,
    int,
    float,
    bool,
    list,
    tuple,
    dict,
    set,
    print,
    range,
    sorted,
    reversed,
    min,
    max,
    abs,
    repr,
    ascii,
    sum,
    any,
    all,
    enumerate,
    zip,
    round,
    chr,
    ord,
    hex,
    oct,
    bin,
    isinstance,
    type,
    getattr,
    hasattr,
    setattr,
    callable,
    map,
    filter,
    format,
    divmod,
    pow,
};

fn isTypeBuiltin(b: Builtin) bool {
    return switch (b) {
        .str, .int, .float, .bool, .list, .tuple, .dict, .set => true,
        else => false,
    };
}

const StrM = enum { capitalize, casefold, center, count, decode, encode, endswith, find, format, index, isalnum, isalpha, isascii, isdecimal, isdigit, isidentifier, islower, isnumeric, isspace, istitle, isupper, join, ljust, lower, lstrip, partition, removeprefix, removesuffix, replace, rfind, rindex, rjust, rpartition, rsplit, rstrip, split, splitlines, startswith, strip, swapcase, title, upper, zfill };
const ListM = enum { append, clear, copy, count, extend, index, insert, pop, remove, reverse, sort };
const DictM = enum { clear, copy, get, items, keys, pop, popitem, setdefault, update, values };
const UiM = enum { redraw, redraw_window, close_pager, open_taskview, close_taskview };
const ConsoleM = enum { history_move, move, move_word, delete, delete_word, delete_rest, paste, transpose_chars, transpose_words, tab, close, execute, on_line_change, open };
const OsM = enum { getenv, putenv, unsetenv, getcwd, listdir, getpid, getuid, getgid, readlink, stat, lstat };
const PathM = enum { join, expanduser, expandvars, dirname, basename, exists, lexists, isdir, isfile, islink, isabs, abspath, realpath, normpath, relpath, split, splitext, getsize, getmtime };
const EnvM = enum { get, keys, values, items, pop, setdefault, update };
const FmAttr = enum { thisfile, thisdir, thistab, current_tab, tabs, ui, settings, copy_buffer, do_cut, home_path, mode, username, hostname, log, search_method };
const FmM = enum { confpath, datapath, cachepath, get_directory };
const FileA = enum { path, basename, relative_path, dirname, extension, basename_without_extension, is_directory, is_file, is_link, is_device, is_fifo, is_socket, exists, accessible, marked, size, realpath, mimetype, stat, user, group, permissions, files, pointer, pointed_obj, marked_items, get_selection, content_loaded };

const Num = union(enum) {
    i: i64,
    f: f64,

    fn toF(n: Num) f64 {
        return switch (n) {
            .i => |x| @floatFromInt(x),
            .f => |x| x,
        };
    }
};

fn numOf(v: Val) ?Num {
    return switch (v) {
        .boolean => |b| .{ .i = @intFromBool(b) },
        .int => |i| .{ .i = i },
        .float => |f| .{ .f = f },
        else => null,
    };
}

fn numOrder(a: Num, b: Num) std.math.Order {
    if (a == .i and b == .i) return std.math.order(a.i, b.i);
    return std.math.order(a.toF(), b.toF());
}

fn truthy(v: Val) bool {
    return switch (v) {
        .none => false,
        .boolean => |b| b,
        .int => |i| i != 0,
        .float => |f| f != 0,
        .str => |s| s.len > 0,
        .list => |l| l.items.len > 0,
        .tuple => |t| t.len > 0,
        .dict => |d| d.keys.items.len > 0,
        else => true,
    };
}

fn typeName(v: Val) []const u8 {
    return switch (v) {
        .none => "NoneType",
        .boolean => "bool",
        .int => "int",
        .float => "float",
        .str => "str",
        .list => "list",
        .tuple => "tuple",
        .dict => "dict",
        .builtin => |b| if (isTypeBuiltin(b)) "type" else "builtin_function_or_method",
        .method => "method",
        .obj => |o| switch (o) {
            .fm => "FM",
            .ui => "UI",
            .console => "Console",
            .taskview => "TaskView",
            .pager => "Pager",
            .settings => "Settings",
            .os, .os_path, .ranger => "module",
            .environ => "_Environ",
            .tab => "Tab",
            .file => |f| if (f.is_dir) "Directory" else "File",
            .stat => "stat_result",
        },
    };
}

fn seqEql(a: []const Val, b: []const Val) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!valEql(x, y)) return false;
    return true;
}

fn objEql(a: Obj, b: Obj) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .tab => |t| t == b.tab,
        .file => |f| eql(u8, f.path, b.file.path),
        .stat => |f| eql(u8, f.path, b.stat.path),
        else => true,
    };
}

/// Python's ==.
fn valEql(x: Val, y: Val) bool {
    if (numOf(x)) |a| if (numOf(y)) |b| {
        if (a == .i and b == .i) return a.i == b.i;
        return a.toF() == b.toF();
    };
    return switch (x) {
        .none => y == .none,
        .str => |s| y == .str and eql(u8, s, y.str),
        .list => |l| y == .list and seqEql(l.items, y.list.items),
        .tuple => |t| y == .tuple and seqEql(t, y.tuple),
        .dict => |d| blk: {
            if (y != .dict or d.keys.items.len != y.dict.keys.items.len) break :blk false;
            for (d.keys.items, d.vals.items) |k, v| {
                const i = y.dict.find(k) orelse break :blk false;
                if (!valEql(v, y.dict.vals.items[i])) break :blk false;
            }
            break :blk true;
        },
        .builtin => |b| y == .builtin and b == y.builtin,
        .method => |m| y == .method and m == y.method,
        .obj => |o| y == .obj and objEql(o, y.obj),
        else => false,
    };
}

/// Python's `is` (identity, approximated for immutable values).
fn valIs(x: Val, y: Val) bool {
    return switch (x) {
        .none => y == .none,
        .boolean => |b| y == .boolean and y.boolean == b,
        .int => |i| y == .int and y.int == i,
        .float => |f| y == .float and y.float == f,
        .str => |s| y == .str and s.ptr == y.str.ptr and s.len == y.str.len,
        .list => |l| y == .list and l == y.list,
        .dict => |d| y == .dict and d == y.dict,
        .tuple => |t| y == .tuple and t.ptr == y.tuple.ptr and t.len == y.tuple.len,
        .builtin => |b| y == .builtin and b == y.builtin,
        .method => |m| y == .method and m == y.method,
        .obj => |o| y == .obj and objEql(o, y.obj),
    };
}

fn cpLen(s: []const u8) usize {
    return unicode.cpCount(s);
}

fn isAscii(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

/// Byte offsets of every code point of `s`, plus s.len.
fn cpOffsets(a: Allocator, s: []const u8) ![]usize {
    var out: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        try out.append(a, i);
        i += @max(1, unicode.decode(s, i).len);
    }
    try out.append(a, s.len);
    return out.items;
}

fn isPySpace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c, 0x1c, 0x1d, 0x1e, 0x1f, 0x85, 0xa0, 0x1680, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        0x2000...0x200a => true,
        else => false,
    };
}

fn isPyDigit(cp: u21) bool {
    return cp >= '0' and cp <= '9';
}

/// Rough str.isalpha(): ASCII letters and every non-ASCII code point that
/// is not a space, a control character or common punctuation.
fn isPyAlpha(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphabetic(@intCast(cp));
    if (isPySpace(cp) or unicode.isControl(cp)) return false;
    return !(cp >= 0x2000 and cp <= 0x206f) and !(cp >= 0x3000 and cp <= 0x303f) and cp != 0xd7 and cp != 0xf7 and !(cp >= 0xa1 and cp <= 0xbf);
}

fn fmtFloatRepr(a: Allocator, f: f64) ![]const u8 {
    if (std.math.isNan(f)) return "nan";
    if (std.math.isInf(f)) return if (f > 0) "inf" else "-inf";
    var buf: [64]u8 = undefined;
    const af = @abs(f);
    if (af != 0 and (af >= 1e16 or af < 1e-4)) {
        const s = std.fmt.float.render(&buf, f, .{ .mode = .scientific }) catch return "nan";
        return pyExponent(a, s);
    }
    const s = std.fmt.float.render(&buf, f, .{ .mode = .decimal }) catch return "nan";
    if (std.mem.findScalar(u8, s, '.') == null) return std.fmt.allocPrint(a, "{s}.0", .{s});
    return a.dupe(u8, s);
}

/// "1.5e-7" -> "1.5e-07", "1e21" -> "1e+21" (Python's exponent format).
fn pyExponent(a: Allocator, s: []const u8) ![]const u8 {
    const e = std.mem.findScalar(u8, s, 'e') orelse return a.dupe(u8, s);
    var exp = s[e + 1 ..];
    var sign: u8 = '+';
    if (exp.len > 0 and (exp[0] == '-' or exp[0] == '+')) {
        sign = exp[0];
        exp = exp[1..];
    }
    return std.fmt.allocPrint(a, "{s}e{c}{s}{s}", .{ s[0..e], sign, if (exp.len < 2) "0" else "", exp });
}

/// Python's repr() of a str.
fn pyRepr(a: Allocator, s: []const u8) ![]const u8 {
    const q: u8 = if (std.mem.findScalar(u8, s, '\'') != null and std.mem.findScalar(u8, s, '"') == null) '"' else '\'';
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, q);
    var i: usize = 0;
    while (i < s.len) {
        const d = unicode.decode(s, i);
        const n: usize = @max(1, d.len);
        const cp = d.cp;
        switch (cp) {
            '\\' => try out.appendSlice(a, "\\\\"),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => {
                if (cp == q) {
                    try out.append(a, '\\');
                    try out.append(a, q);
                } else if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp < 0xa0)) {
                    try out.print(a, "\\x{x:0>2}", .{@as(u32, cp)});
                } else try out.appendSlice(a, s[i..@min(s.len, i + n)]);
            },
        }
        i += n;
    }
    try out.append(a, q);
    return out.items;
}

fn caseMap(a: Allocator, s: []const u8, comptime mode: enum { lower, upper, swap }) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = unicode.Iterator{ .s = s };
    var b: [4]u8 = undefined;
    while (it.next()) |cp| {
        const m: u21 = switch (mode) {
            .lower => unicode.toLower(cp),
            .upper => unicode.toUpper(cp),
            .swap => if (unicode.isUpper(cp)) unicode.toLower(cp) else unicode.toUpper(cp),
        };
        try out.appendSlice(a, unicode.encode(m, &b));
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// The interpreter: parsing and evaluation

const CmpOp = enum { lt, gt, eq, ne, le, ge, in, not_in, is, is_not };
const BinOp = enum { add, sub, mul, div, floordiv, mod, pow, lshift, rshift, band, bor, bxor, matmul };

fn binOpOf(s: []const u8) ?BinOp {
    const map = std.StaticStringMap(BinOp).initComptime(.{
        .{ "+", .add },      .{ "-", .sub },     .{ "*", .mul },     .{ "/", .div },
        .{ "//", .floordiv }, .{ "%", .mod },    .{ "**", .pow },    .{ "<<", .lshift },
        .{ ">>", .rshift },  .{ "&", .band },    .{ "|", .bor },     .{ "^", .bxor },
        .{ "@", .matmul },
    });
    return map.get(s);
}

fn opSymbol(op: BinOp) []const u8 {
    return switch (op) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .floordiv => "//",
        .mod => "%",
        .pow => "** or pow()",
        .lshift => "<<",
        .rshift => ">>",
        .band => "&",
        .bor => "|",
        .bxor => "^",
        .matmul => "@",
    };
}

/// Assignment targets.
const LV = union(enum) {
    /// Parsed with evaluation off.
    none,
    name: []const u8,
    attr: struct { obj: Val, name: []const u8 },
    item: struct { obj: Val, key: Val },
    tuple: []const LV,
};

const Sub = union(enum) { idx: Val, slice: [3]?Val };

const Args = struct { pos: []const Val = &.{}, kw: []const KV = &.{} };

const CompKind = enum { list, set, dict };

const Interp = struct {
    fm: *FM,
    a: Allocator,
    vars: *std.StringHashMapUnmanaged(Val),
    toks: []const Tok = &.{},
    pos: usize = 0,
    /// Parse without evaluating.
    skip: bool = false,
    err: []const u8 = "",
    depth: u32 = 0,
    loop_depth: u32 = 0,
    steps: u64 = 0,
    quantifier: ?u32 = null,
    code: []const u8 = "",
    quiet: bool = false,

    fn runTop(it: *Interp) E!void {
        it.toks = try it.lexCode(it.code);
        if (it.isExpression()) {
            it.pos = 0;
            const v = try it.testList();
            if (!it.quiet and truthy(v)) {
                const s = try it.toStr(v);
                it.fm.notify("{s}", .{s});
            }
            return;
        }
        it.pos = 0;
        try it.execStatements();
    }

    fn lexCode(it: *Interp, src: []const u8) E![]Tok {
        var le: LexError = .{};
        return lex(it.a, src, &le) catch |e| {
            if (e == error.Py) it.err = try std.fmt.allocPrint(it.a, "{s} (<string>, line {d})", .{ le.msg, le.line });
            return e;
        };
    }

    /// Whether the code is a single expression list (what eval() accepts).
    fn isExpression(it: *Interp) bool {
        it.pos = 0;
        it.skip = true;
        defer it.skip = false;
        _ = it.testList() catch return false;
        return it.peek().kind == .eof;
    }

    // ---- errors and tokens ----

    fn fail(it: *Interp, comptime fmt: []const u8, args: anytype) E {
        it.err = std.fmt.allocPrint(it.a, fmt, args) catch return error.OutOfMemory;
        return error.Py;
    }

    fn syntaxError(it: *Interp) E {
        return it.fail("invalid syntax (<string>, line {d})", .{it.peek().line});
    }

    fn tick(it: *Interp) E!void {
        it.steps += 1;
        if (it.steps > max_steps) return it.fail("the code ran for too long and was stopped", .{});
    }

    fn peek(it: *const Interp) Tok {
        return it.toks[it.pos];
    }

    fn peekAt(it: *const Interp, i: usize) Tok {
        return it.toks[@min(i, it.toks.len - 1)];
    }

    fn isOp(it: *const Interp, s: []const u8) bool {
        const t = it.toks[it.pos];
        return t.kind == .op and eql(u8, t.s, s);
    }

    fn isKw(it: *const Interp, s: []const u8) bool {
        const t = it.toks[it.pos];
        return t.kind == .name and eql(u8, t.s, s);
    }

    fn eatOp(it: *Interp, s: []const u8) bool {
        if (!it.isOp(s)) return false;
        it.pos += 1;
        return true;
    }

    fn eatKw(it: *Interp, s: []const u8) bool {
        if (!it.isKw(s)) return false;
        it.pos += 1;
        return true;
    }

    fn expectOp(it: *Interp, s: []const u8) E!void {
        if (!it.eatOp(s)) return it.syntaxError();
    }

    fn expectKw(it: *Interp, s: []const u8) E!void {
        if (!it.eatKw(s)) return it.syntaxError();
    }

    fn expectName(it: *Interp) E![]const u8 {
        const t = it.peek();
        if (t.kind != .name or keywords.has(t.s)) return it.syntaxError();
        it.pos += 1;
        return t.s;
    }

    fn atEnd(it: *const Interp) bool {
        const k = it.peek().kind;
        return k == .nl or k == .eof;
    }

    fn startsExpr(it: *const Interp) bool {
        const t = it.peek();
        return switch (t.kind) {
            .int, .float, .str => true,
            .name => !keywords.has(t.s) or eql(u8, t.s, "True") or eql(u8, t.s, "False") or
                eql(u8, t.s, "None") or eql(u8, t.s, "not") or eql(u8, t.s, "lambda"),
            .op => (t.s.len == 1 and std.mem.findScalar(u8, "([{-+~", t.s[0]) != null) or eql(u8, t.s, "..."),
            else => false,
        };
    }

    fn trailerAt(it: *const Interp, i: usize) bool {
        const t = it.peekAt(i);
        return t.kind == .op and (eql(u8, t.s, ".") or eql(u8, t.s, "[") or eql(u8, t.s, "("));
    }

    /// Parses with `f` without evaluating.
    fn skipped(it: *Interp, comptime f: fn (*Interp) E!Val) E!void {
        const saved = it.skip;
        it.skip = true;
        defer it.skip = saved;
        _ = try f(it);
    }

    // ---- statements ----

    fn execStatements(it: *Interp) E!void {
        while (true) {
            while (it.peek().kind == .nl) it.pos += 1;
            if (it.peek().kind == .eof) return;
            try it.statement();
        }
    }

    fn statement(it: *Interp) E!void {
        const t = it.peek();
        if (t.kind == .name) {
            if (eql(u8, t.s, "for")) return it.forStmt();
            if (eql(u8, t.s, "if")) return it.ifStmt();
            if (eql(u8, t.s, "while")) return it.whileStmt();
            for ([_][]const u8{ "def", "class", "try", "with", "async", "lambda" }) |kw| {
                if (eql(u8, t.s, kw)) return it.fail("'{s}' is not supported by zranger's eval (<string>, line {d})", .{ kw, t.line });
            }
        }
        try it.simpleStmts();
        if (!it.atEnd()) return it.syntaxError();
    }

    fn simpleStmts(it: *Interp) E!void {
        while (true) {
            try it.smallStmt();
            if (!it.eatOp(";")) break;
            if (it.atEnd()) break;
        }
    }

    /// The body after `:` (simple statements on the same line).
    fn suite(it: *Interp) E!void {
        if (it.atEnd()) return it.fail("expected a statement after ':' (zranger's eval supports one-line blocks) (<string>, line {d})", .{it.peek().line});
        try it.simpleStmts();
        if (!it.atEnd()) return it.syntaxError();
    }

    fn skipSuite(it: *Interp) E!void {
        const saved = it.skip;
        it.skip = true;
        defer it.skip = saved;
        try it.suite();
    }

    /// `elif`/`else` continuing a compound statement on the next line.
    fn continuation(it: *Interp, kw: []const u8) bool {
        var i = it.pos;
        while (it.toks[i].kind == .nl) i += 1;
        const t = it.toks[i];
        if (t.kind == .name and eql(u8, t.s, kw)) {
            it.pos = i;
            return true;
        }
        return false;
    }

    fn smallStmt(it: *Interp) E!void {
        const t = it.peek();
        if (t.kind == .name) {
            const w = t.s;
            if (eql(u8, w, "pass")) {
                it.pos += 1;
                return;
            }
            if (eql(u8, w, "break") or eql(u8, w, "continue")) {
                it.pos += 1;
                if (it.loop_depth == 0) return it.fail("'{s}' outside loop (<string>, line {d})", .{ w, t.line });
                if (it.skip) return;
                return if (w[0] == 'b') error.Break else error.Continue;
            }
            if (eql(u8, w, "import")) return it.importStmt();
            if (eql(u8, w, "from")) return it.fromImportStmt();
            if (eql(u8, w, "global") or eql(u8, w, "nonlocal")) {
                it.pos += 1;
                _ = try it.expectName();
                while (it.eatOp(",")) _ = try it.expectName();
                return;
            }
            if (eql(u8, w, "del")) return it.delStmt();
            if (eql(u8, w, "assert")) return it.assertStmt();
            if (eql(u8, w, "return") or eql(u8, w, "yield")) return it.fail("'{s}' outside function (<string>, line {d})", .{ w, t.line });
            if (eql(u8, w, "raise")) return it.raiseStmt();
        }
        return it.exprStmt();
    }

    fn exprStmt(it: *Interp) E!void {
        const start = it.pos;
        // `=` and augmented assignment at bracket depth 0
        var eqs: std.ArrayList(usize) = .empty;
        var aug: ?usize = null;
        var depth: usize = 0;
        var i = it.pos;
        while (true) : (i += 1) {
            const t = it.toks[i];
            if (t.kind == .eof or t.kind == .nl) break;
            if (t.kind != .op) continue;
            if (opens(t.s)) {
                depth += 1;
            } else if (closes(t.s)) {
                depth -|= 1;
            } else if (depth == 0) {
                if (eql(u8, t.s, ";")) break;
                if (eql(u8, t.s, "=")) {
                    try eqs.append(it.a, i);
                } else if (isAugOp(t.s)) {
                    aug = i;
                    break;
                }
            }
        }
        if (aug) |ap| {
            const lv = try it.target();
            if (it.pos != ap) return it.fail("'{s}' is an illegal expression for augmented assignment (<string>, line {d})", .{ "expression", it.peek().line });
            const op_s = it.toks[ap].s;
            it.pos += 1;
            const rhs = try it.testList();
            if (it.skip) return;
            const cur = try it.loadLV(lv);
            const op = binOpOf(op_s[0 .. op_s.len - 1]).?;
            // lists are extended in place (`l += x` mutates l)
            if (op == .add and cur == .list) {
                try cur.list.appendSlice(it.a, try it.iterate(rhs));
                return;
            }
            try it.storeLV(lv, try it.binop(op, cur, rhs));
            return;
        }
        if (eqs.items.len == 0) {
            _ = try it.testList();
            return;
        }
        // the value first, then the targets from left to right
        it.pos = eqs.items[eqs.items.len - 1] + 1;
        const v = try it.testList();
        const end = it.pos;
        var tstart = start;
        for (eqs.items) |e| {
            it.pos = tstart;
            const lv = try it.targetList();
            if (it.pos != e) return it.fail("cannot assign to expression (<string>, line {d})", .{it.peek().line});
            if (!it.skip) try it.storeLV(lv, v);
            tstart = e + 1;
        }
        it.pos = end;
    }

    fn targetList(it: *Interp) E!LV {
        const first = try it.target();
        if (!it.isOp(",")) return first;
        var items: std.ArrayList(LV) = .empty;
        try items.append(it.a, first);
        while (it.eatOp(",")) {
            if (it.isOp("=") or it.isKw("in") or it.atEnd() or it.isOp(")") or it.isOp("]")) break;
            try items.append(it.a, try it.target());
        }
        return if (it.skip) .none else .{ .tuple = items.items };
    }

    fn target(it: *Interp) E!LV {
        if (it.eatOp("(")) {
            const lv = try it.targetList();
            try it.expectOp(")");
            return lv;
        }
        if (it.eatOp("[")) {
            const lv = try it.targetList();
            try it.expectOp("]");
            if (lv == .tuple or lv == .none) return lv;
            const one = try it.a.alloc(LV, 1);
            one[0] = lv;
            return .{ .tuple = one };
        }
        if (it.isOp("*")) return it.fail("starred assignment targets are not supported (<string>, line {d})", .{it.peek().line});
        const t = it.peek();
        if (t.kind == .name and !keywords.has(t.s) and !it.trailerAt(it.pos + 1)) {
            it.pos += 1;
            return if (it.skip) .none else .{ .name = t.s };
        }
        if (t.kind != .name or keywords.has(t.s)) {
            if (it.startsExpr()) return it.fail("cannot assign to literal (<string>, line {d})", .{t.line});
            return it.syntaxError();
        }
        var v = try it.atom();
        while (true) {
            if (it.eatOp(".")) {
                const name = try it.expectName();
                if (!it.trailerAt(it.pos)) return if (it.skip) .none else .{ .attr = .{ .obj = v, .name = name } };
                v = if (it.skip) .none else try it.getAttr(v, name);
            } else if (it.eatOp("[")) {
                const sub = try it.subscript();
                try it.expectOp("]");
                if (!it.trailerAt(it.pos)) {
                    if (it.skip) return .none;
                    return switch (sub) {
                        .idx => |k| .{ .item = .{ .obj = v, .key = k } },
                        .slice => it.fail("slice assignment is not supported", .{}),
                    };
                }
                v = if (it.skip) .none else try it.getSub(v, sub);
            } else if (it.eatOp("(")) {
                const args = try it.callArgs();
                v = if (it.skip) .none else try it.call(v, args.pos, args.kw);
            } else return it.fail("cannot assign to function call (<string>, line {d})", .{it.peek().line});
        }
    }

    fn storeLV(it: *Interp, lv: LV, v: Val) E!void {
        switch (lv) {
            .none => {},
            .name => |n| try it.vars.put(it.a, n, v),
            .attr => |x| try it.setAttr(x.obj, x.name, v),
            .item => |x| try it.setItem(x.obj, x.key, v),
            .tuple => |ts| {
                const items = try it.iterate(v);
                if (items.len > ts.len) return it.fail("too many values to unpack (expected {d})", .{ts.len});
                if (items.len < ts.len) return it.fail("not enough values to unpack (expected {d}, got {d})", .{ ts.len, items.len });
                for (ts, items) |t, x| try it.storeLV(t, x);
            },
        }
    }

    fn loadLV(it: *Interp, lv: LV) E!Val {
        return switch (lv) {
            .none => .none,
            .name => |n| it.lookup(n),
            .attr => |x| it.getAttr(x.obj, x.name),
            .item => |x| it.getItem(x.obj, x.key),
            .tuple => it.fail("illegal expression for augmented assignment", .{}),
        };
    }

    fn delStmt(it: *Interp) E!void {
        it.pos += 1;
        const lv = try it.targetList();
        if (!it.skip) try it.deleteLV(lv);
    }

    fn deleteLV(it: *Interp, lv: LV) E!void {
        switch (lv) {
            .none => {},
            .name => |n| if (!it.vars.remove(n)) return it.fail("name '{s}' is not defined", .{n}),
            .attr => |x| return it.fail("cannot delete attribute '{s}' of '{s}' object", .{ x.name, typeName(x.obj) }),
            .item => |x| try it.delItem(x.obj, x.key),
            .tuple => |ts| for (ts) |t| try it.deleteLV(t),
        }
    }

    fn assertStmt(it: *Interp) E!void {
        it.pos += 1;
        const c = try it.test_();
        if (it.eatOp(",")) {
            if (!it.skip and !truthy(c)) {
                const msg = try it.test_();
                return it.fail("{s}", .{try it.toStr(msg)});
            }
            try it.skipped(test_);
            return;
        }
        if (!it.skip and !truthy(c)) return it.fail("AssertionError", .{});
    }

    fn raiseStmt(it: *Interp) E!void {
        it.pos += 1;
        if (it.atEnd() or it.isOp(";")) {
            if (it.skip) return;
            return it.fail("No active exception to reraise", .{});
        }
        const v = try it.test_();
        if (it.skip) return;
        return it.fail("{s}", .{try it.toStr(v)});
    }

    fn dottedName(it: *Interp) E![]const u8 {
        const first = try it.expectName();
        var end = first.ptr + first.len;
        while (it.isOp(".")) {
            it.pos += 1;
            const n = try it.expectName();
            end = n.ptr + n.len;
        }
        return first.ptr[0 .. end - first.ptr];
    }

    fn module(it: *Interp, name: []const u8) E!Val {
        if (eql(u8, name, "os")) return .{ .obj = .os };
        if (eql(u8, name, "os.path") or eql(u8, name, "posixpath")) return .{ .obj = .os_path };
        if (eql(u8, name, "ranger") or std.mem.startsWith(u8, name, "ranger.")) return .{ .obj = .ranger };
        return it.fail("No module named '{s}'", .{name});
    }

    fn importStmt(it: *Interp) E!void {
        it.pos += 1;
        while (true) {
            const name = try it.dottedName();
            if (it.eatKw("as")) {
                const as = try it.expectName();
                if (!it.skip) try it.vars.put(it.a, as, try it.module(name));
            } else if (!it.skip) {
                _ = try it.module(name);
                const top = name[0 .. std.mem.findScalar(u8, name, '.') orelse name.len];
                try it.vars.put(it.a, top, try it.module(top));
            }
            if (!it.eatOp(",")) break;
        }
    }

    fn fromImportStmt(it: *Interp) E!void {
        it.pos += 1;
        const mod_name = try it.dottedName();
        try it.expectKw("import");
        const paren = it.eatOp("(");
        while (true) {
            if (it.eatOp("*")) {
                if (!it.skip) return it.fail("'from {s} import *' is not supported", .{mod_name});
                break;
            }
            const name = try it.expectName();
            var as = name;
            if (it.eatKw("as")) as = try it.expectName();
            if (!it.skip) {
                const m = try it.module(mod_name);
                const v = it.getAttr(m, name) catch |e| {
                    if (e != error.Py) return e;
                    return it.fail("cannot import name '{s}' from '{s}'", .{ name, mod_name });
                };
                try it.vars.put(it.a, as, v);
            }
            if (!it.eatOp(",")) break;
            if (paren and it.isOp(")")) break;
        }
        if (paren) try it.expectOp(")");
    }

    fn forStmt(it: *Interp) E!void {
        it.pos += 1;
        const tpos = it.pos;
        {
            const saved = it.skip;
            it.skip = true;
            defer it.skip = saved;
            _ = try it.targetList();
        }
        try it.expectKw("in");
        const iterable = try it.testList();
        try it.expectOp(":");
        const body = it.pos;
        it.loop_depth += 1;
        defer it.loop_depth -= 1;
        var broke = false;
        if (!it.skip) {
            const items = try it.iterate(iterable);
            for (items) |x| {
                try it.tick();
                it.pos = tpos;
                const lv = try it.targetList();
                try it.storeLV(lv, x);
                it.pos = body;
                it.suite() catch |e| switch (e) {
                    error.Break => {
                        broke = true;
                        break;
                    },
                    error.Continue => continue,
                    else => return e,
                };
            }
        }
        it.pos = body;
        try it.skipSuite();
        try it.elseClause(broke);
    }

    fn elseClause(it: *Interp, broke: bool) E!void {
        if (!it.continuation("else")) return;
        it.pos += 1;
        try it.expectOp(":");
        it.loop_depth -= 1;
        defer it.loop_depth += 1;
        if (!it.skip and !broke) try it.suite() else try it.skipSuite();
    }

    fn whileStmt(it: *Interp) E!void {
        it.pos += 1;
        const cond = it.pos;
        it.loop_depth += 1;
        defer it.loop_depth -= 1;
        var broke = false;
        while (true) {
            try it.tick();
            it.pos = cond;
            const c = try it.test_();
            try it.expectOp(":");
            const body = it.pos;
            if (it.skip or !truthy(c)) {
                try it.skipSuite();
                break;
            }
            it.suite() catch |e| switch (e) {
                error.Break => {
                    broke = true;
                    it.pos = body;
                    try it.skipSuite();
                    break;
                },
                error.Continue => continue,
                else => return e,
            };
        }
        try it.elseClause(broke);
    }

    fn ifStmt(it: *Interp) E!void {
        it.pos += 1;
        var taken = false;
        while (true) {
            var c: Val = .none;
            if (taken) try it.skipped(test_) else c = try it.test_();
            try it.expectOp(":");
            if (!it.skip and !taken and truthy(c)) {
                taken = true;
                try it.suite();
            } else try it.skipSuite();
            if (it.continuation("elif")) {
                it.pos += 1;
                continue;
            }
            if (it.continuation("else")) {
                it.pos += 1;
                try it.expectOp(":");
                if (!it.skip and !taken) try it.suite() else try it.skipSuite();
            }
            return;
        }
    }

    // ---- expressions ----

    fn testList(it: *Interp) E!Val {
        const first = try it.test_();
        if (!it.isOp(",")) return first;
        var items: List = .empty;
        try items.append(it.a, first);
        while (it.eatOp(",")) {
            if (!it.startsExpr()) break;
            try items.append(it.a, try it.test_());
        }
        return if (it.skip) .none else .{ .tuple = items.items };
    }

    /// Whether a conditional expression (`x if c else y`) starts here.
    fn ternaryAhead(it: *const Interp) bool {
        var depth: usize = 0;
        var i = it.pos;
        while (i < it.toks.len) : (i += 1) {
            const t = it.toks[i];
            switch (t.kind) {
                .eof, .nl => return false,
                .op => {
                    if (opens(t.s)) {
                        depth += 1;
                    } else if (closes(t.s)) {
                        if (depth == 0) return false;
                        depth -= 1;
                    } else if (depth == 0 and (eql(u8, t.s, ",") or eql(u8, t.s, ":") or eql(u8, t.s, ";") or
                        eql(u8, t.s, "=") or isAugOp(t.s)))
                    {
                        return false;
                    }
                },
                .name => if (depth == 0) {
                    if (eql(u8, t.s, "if")) return true;
                    if (eql(u8, t.s, "for") or eql(u8, t.s, "else") or eql(u8, t.s, "lambda")) return false;
                },
                else => {},
            }
        }
        return false;
    }

    fn test_(it: *Interp) E!Val {
        if (it.isKw("lambda")) return it.fail("lambda is not supported by zranger's eval (<string>, line {d})", .{it.peek().line});
        it.depth += 1;
        defer it.depth -= 1;
        if (it.depth > max_depth) return it.fail("maximum recursion depth exceeded", .{});
        if (it.skip or !it.ternaryAhead()) {
            const v = try it.orTest();
            if (it.skip and it.eatKw("if")) {
                _ = try it.orTest();
                try it.expectKw("else");
                _ = try it.test_();
            }
            return v;
        }
        // x if c else y: c first, then only the chosen branch
        const x = it.pos;
        try it.skipped(orTest);
        try it.expectKw("if");
        const c = try it.orTest();
        try it.expectKw("else");
        if (!truthy(c)) return it.test_();
        const y = it.pos;
        it.pos = x;
        const v = try it.orTest();
        it.pos = y;
        try it.skipped(test_);
        return v;
    }

    fn orTest(it: *Interp) E!Val {
        var v = try it.andTest();
        while (it.eatKw("or")) {
            if (!it.skip and truthy(v)) {
                try it.skipped(andTest);
            } else v = try it.andTest();
        }
        return v;
    }

    fn andTest(it: *Interp) E!Val {
        var v = try it.notTest();
        while (it.eatKw("and")) {
            if (!it.skip and !truthy(v)) {
                try it.skipped(notTest);
            } else v = try it.notTest();
        }
        return v;
    }

    fn notTest(it: *Interp) E!Val {
        if (it.eatKw("not")) {
            const v = try it.notTest();
            return if (it.skip) .none else .{ .boolean = !truthy(v) };
        }
        return it.comparison();
    }

    fn cmpOp(it: *Interp) ?CmpOp {
        const t = it.peek();
        if (t.kind == .op) {
            const map = std.StaticStringMap(CmpOp).initComptime(.{
                .{ "<", .lt }, .{ ">", .gt }, .{ "==", .eq }, .{ "!=", .ne }, .{ "<=", .le }, .{ ">=", .ge },
            });
            const op = map.get(t.s) orelse return null;
            it.pos += 1;
            return op;
        }
        if (t.kind != .name) return null;
        if (eql(u8, t.s, "in")) {
            it.pos += 1;
            return .in;
        }
        if (eql(u8, t.s, "is")) {
            it.pos += 1;
            return if (it.eatKw("not")) .is_not else .is;
        }
        if (eql(u8, t.s, "not")) {
            const n = it.peekAt(it.pos + 1);
            if (n.kind == .name and eql(u8, n.s, "in")) {
                it.pos += 2;
                return .not_in;
            }
        }
        return null;
    }

    fn comparison(it: *Interp) E!Val {
        var left = try it.bitOr();
        var result: ?bool = null;
        while (it.cmpOp()) |op| {
            if (result != null and !result.?) {
                try it.skipped(bitOr);
                continue;
            }
            const right = try it.bitOr();
            result = if (it.skip) true else try it.compare(op, left, right);
            left = right;
        }
        if (result) |r| return if (it.skip) .none else .{ .boolean = r };
        return left;
    }

    fn bitOr(it: *Interp) E!Val {
        var v = try it.bitXor();
        while (it.eatOp("|")) {
            const r = try it.bitXor();
            if (!it.skip) v = try it.binop(.bor, v, r);
        }
        return v;
    }

    fn bitXor(it: *Interp) E!Val {
        var v = try it.bitAnd();
        while (it.eatOp("^")) {
            const r = try it.bitAnd();
            if (!it.skip) v = try it.binop(.bxor, v, r);
        }
        return v;
    }

    fn bitAnd(it: *Interp) E!Val {
        var v = try it.shiftExpr();
        while (it.eatOp("&")) {
            const r = try it.shiftExpr();
            if (!it.skip) v = try it.binop(.band, v, r);
        }
        return v;
    }

    fn shiftExpr(it: *Interp) E!Val {
        var v = try it.arith();
        while (it.isOp("<<") or it.isOp(">>")) {
            const op: BinOp = if (it.isOp("<<")) .lshift else .rshift;
            it.pos += 1;
            const r = try it.arith();
            if (!it.skip) v = try it.binop(op, v, r);
        }
        return v;
    }

    fn arith(it: *Interp) E!Val {
        var v = try it.term();
        while (it.isOp("+") or it.isOp("-")) {
            const op: BinOp = if (it.isOp("+")) .add else .sub;
            it.pos += 1;
            const r = try it.term();
            if (!it.skip) v = try it.binop(op, v, r);
        }
        return v;
    }

    fn term(it: *Interp) E!Val {
        var v = try it.factor();
        while (true) {
            const t = it.peek();
            if (t.kind != .op) break;
            const op: BinOp = if (eql(u8, t.s, "*")) .mul else if (eql(u8, t.s, "/")) .div else if (eql(u8, t.s, "//")) .floordiv else if (eql(u8, t.s, "%")) .mod else if (eql(u8, t.s, "@")) .matmul else break;
            it.pos += 1;
            const r = try it.factor();
            if (!it.skip) v = try it.binop(op, v, r);
        }
        return v;
    }

    fn factor(it: *Interp) E!Val {
        const t = it.peek();
        if (t.kind == .op and t.s.len == 1 and (t.s[0] == '-' or t.s[0] == '+' or t.s[0] == '~')) {
            it.pos += 1;
            const v = try it.factor();
            if (it.skip) return .none;
            return it.unary(t.s[0], v);
        }
        return it.power();
    }

    fn power(it: *Interp) E!Val {
        const base = try it.atomExpr();
        if (it.eatOp("**")) {
            const e = try it.factor();
            if (it.skip) return .none;
            return it.binop(.pow, base, e);
        }
        return base;
    }

    fn atomExpr(it: *Interp) E!Val {
        var v = try it.atom();
        while (true) {
            if (it.eatOp(".")) {
                const name = try it.expectName();
                v = if (it.skip) .none else try it.getAttr(v, name);
            } else if (it.eatOp("(")) {
                const args = try it.callArgs();
                v = if (it.skip) .none else try it.call(v, args.pos, args.kw);
            } else if (it.eatOp("[")) {
                const sub = try it.subscript();
                try it.expectOp("]");
                v = if (it.skip) .none else try it.getSub(v, sub);
            } else break;
        }
        return v;
    }

    fn atom(it: *Interp) E!Val {
        const t = it.peek();
        switch (t.kind) {
            .int => {
                it.pos += 1;
                return .{ .int = t.int };
            },
            .float => {
                it.pos += 1;
                return .{ .float = t.float };
            },
            .str => return it.strAtom(),
            .name => {
                if (eql(u8, t.s, "True") or eql(u8, t.s, "False")) {
                    it.pos += 1;
                    return .{ .boolean = t.s[0] == 'T' };
                }
                if (eql(u8, t.s, "None")) {
                    it.pos += 1;
                    return .none;
                }
                if (keywords.has(t.s)) return it.syntaxError();
                it.pos += 1;
                if (it.skip) return .none;
                return it.lookup(t.s);
            },
            .op => {
                if (eql(u8, t.s, "(")) return it.parenAtom();
                if (eql(u8, t.s, "[")) return it.listAtom();
                if (eql(u8, t.s, "{")) return it.braceAtom();
                if (eql(u8, t.s, "...")) {
                    it.pos += 1;
                    return .none;
                }
            },
            else => {},
        }
        return it.syntaxError();
    }

    fn strAtom(it: *Interp) E!Val {
        const first = it.peek();
        it.pos += 1;
        if (it.peek().kind != .str and !first.fstr) return .{ .str = first.s };
        var out: std.ArrayList(u8) = .empty;
        var t = first;
        while (true) {
            if (t.fstr) {
                if (!it.skip) try it.fstring(&out, t.s);
            } else try out.appendSlice(it.a, t.s);
            if (it.peek().kind != .str) break;
            t = it.peek();
            it.pos += 1;
        }
        return if (it.skip) .none else .{ .str = out.items };
    }

    /// Whether a comprehension starts here (`for` at depth 0 before the
    /// closing bracket).
    fn compAhead(it: *const Interp) bool {
        var depth: usize = 0;
        var i = it.pos;
        while (i < it.toks.len) : (i += 1) {
            const t = it.toks[i];
            switch (t.kind) {
                .eof, .nl => return false,
                .op => {
                    if (opens(t.s)) {
                        depth += 1;
                    } else if (closes(t.s)) {
                        if (depth == 0) return false;
                        depth -= 1;
                    } else if (depth == 0 and eql(u8, t.s, ",")) return false;
                },
                .name => if (depth == 0 and eql(u8, t.s, "for")) return true,
                else => {},
            }
        }
        return false;
    }

    fn newList(it: *Interp) E!*List {
        const l = try it.a.create(List);
        l.* = .empty;
        return l;
    }

    fn newDict(it: *Interp) E!*Dict {
        const d = try it.a.create(Dict);
        d.* = .{};
        return d;
    }

    fn checkHashable(it: *Interp, k: Val) E!void {
        switch (k) {
            .list, .dict => return it.fail("unhashable type: '{s}'", .{typeName(k)}),
            .tuple => |t| for (t) |x| try it.checkHashable(x),
            else => {},
        }
    }

    fn dictPut(it: *Interp, d: *Dict, k: Val, v: Val) E!void {
        try it.checkHashable(k);
        if (d.find(k)) |i| {
            d.vals.items[i] = v;
            return;
        }
        try d.keys.append(it.a, k);
        try d.vals.append(it.a, v);
    }

    fn uniqueList(it: *Interp, items: []const Val) E!*List {
        const l = try it.newList();
        outer: for (items) |x| {
            try it.checkHashable(x);
            for (l.items) |y| if (valEql(x, y)) continue :outer;
            try l.append(it.a, x);
        }
        return l;
    }

    fn parenAtom(it: *Interp) E!Val {
        it.pos += 1;
        if (it.eatOp(")")) return .{ .tuple = &.{} };
        if (it.compAhead()) return it.comprehension(")", .list);
        const first = try it.test_();
        if (it.eatOp(")")) return first;
        var items: List = .empty;
        try items.append(it.a, first);
        while (it.eatOp(",")) {
            if (it.isOp(")")) break;
            try items.append(it.a, try it.test_());
        }
        try it.expectOp(")");
        return if (it.skip) .none else .{ .tuple = items.items };
    }

    fn listAtom(it: *Interp) E!Val {
        it.pos += 1;
        if (it.eatOp("]")) return if (it.skip) .none else .{ .list = try it.newList() };
        if (it.compAhead()) return it.comprehension("]", .list);
        const l = try it.newList();
        while (true) {
            if (it.eatOp("*")) {
                const v = try it.orTest();
                if (!it.skip) try l.appendSlice(it.a, try it.iterate(v));
            } else {
                const v = try it.test_();
                if (!it.skip) try l.append(it.a, v);
            }
            if (!it.eatOp(",") or it.isOp("]")) break;
        }
        try it.expectOp("]");
        return if (it.skip) .none else .{ .list = l };
    }

    /// Whether a `:` comes before `for` at depth 0 (dict comprehension).
    fn colonBeforeFor(it: *const Interp) bool {
        var depth: usize = 0;
        var i = it.pos;
        while (i < it.toks.len) : (i += 1) {
            const t = it.toks[i];
            if (t.kind == .eof) return false;
            if (t.kind == .op) {
                if (opens(t.s)) depth += 1 else if (closes(t.s)) {
                    if (depth == 0) return false;
                    depth -= 1;
                } else if (depth == 0 and eql(u8, t.s, ":")) return true;
            } else if (t.kind == .name and depth == 0 and eql(u8, t.s, "for")) return false;
        }
        return false;
    }

    fn braceAtom(it: *Interp) E!Val {
        it.pos += 1;
        if (it.eatOp("}")) return if (it.skip) .none else .{ .dict = try it.newDict() };
        if (it.compAhead()) return it.comprehension("}", if (it.colonBeforeFor()) .dict else .set);
        const d = try it.newDict();
        var set_items: List = .empty;
        var is_dict = it.isOp("**") or it.colonBeforeFor();
        if (it.isOp("**")) is_dict = true;
        while (true) {
            if (is_dict) {
                if (it.eatOp("**")) {
                    const v = try it.bitOr();
                    if (!it.skip) {
                        if (v != .dict) return it.fail("'{s}' object is not a mapping", .{typeName(v)});
                        for (v.dict.keys.items, v.dict.vals.items) |k, x| try it.dictPut(d, k, x);
                    }
                } else {
                    const k = try it.test_();
                    try it.expectOp(":");
                    const v = try it.test_();
                    if (!it.skip) try it.dictPut(d, k, v);
                }
            } else {
                if (it.eatOp("*")) {
                    const v = try it.orTest();
                    if (!it.skip) try set_items.appendSlice(it.a, try it.iterate(v));
                } else {
                    const v = try it.test_();
                    if (!it.skip) try set_items.append(it.a, v);
                }
            }
            if (!it.eatOp(",") or it.isOp("}")) break;
        }
        try it.expectOp("}");
        if (it.skip) return .none;
        if (is_dict) return .{ .dict = d };
        // sets are represented by lists of unique items
        return .{ .list = try it.uniqueList(set_items.items) };
    }

    fn comprehension(it: *Interp, close: []const u8, kind: CompKind) E!Val {
        const elem = it.pos;
        {
            const saved = it.skip;
            it.skip = true;
            defer it.skip = saved;
            _ = try it.test_();
            if (kind == .dict) {
                try it.expectOp(":");
                _ = try it.test_();
            }
        }
        if (!it.isKw("for")) return it.syntaxError();
        const out = try it.newList();
        const dict: ?*Dict = if (kind == .dict) try it.newDict() else null;
        try it.compIter(elem, out, dict);
        try it.expectOp(close);
        if (it.skip) return .none;
        if (dict) |d| return .{ .dict = d };
        if (kind == .set) return .{ .list = try it.uniqueList(out.items) };
        return .{ .list = out };
    }

    fn compIter(it: *Interp, elem: usize, out: *List, dict: ?*Dict) E!void {
        if (it.eatKw("for")) {
            const tpos = it.pos;
            {
                const saved = it.skip;
                it.skip = true;
                defer it.skip = saved;
                _ = try it.targetList();
            }
            try it.expectKw("in");
            const iterable = try it.orTest();
            const rest = it.pos;
            if (!it.skip) {
                for (try it.iterate(iterable)) |x| {
                    try it.tick();
                    it.pos = tpos;
                    try it.storeLV(try it.targetList(), x);
                    it.pos = rest;
                    try it.compIter(elem, out, dict);
                }
            }
            it.pos = rest;
            const saved = it.skip;
            it.skip = true;
            defer it.skip = saved;
            return it.compIter(elem, out, dict);
        }
        if (it.eatKw("if")) {
            const c = try it.orTest();
            if (!it.skip and truthy(c)) return it.compIter(elem, out, dict);
            const saved = it.skip;
            it.skip = true;
            defer it.skip = saved;
            return it.compIter(elem, out, dict);
        }
        // the end of the clauses: one element
        if (it.skip) return;
        const end = it.pos;
        it.pos = elem;
        const v = try it.test_();
        if (dict) |d| {
            try it.expectOp(":");
            try it.dictPut(d, v, try it.test_());
        } else {
            if (out.items.len >= max_len) return it.fail("the list is too long", .{});
            try out.append(it.a, v);
        }
        it.pos = end;
    }

    fn callArgs(it: *Interp) E!Args {
        if (it.eatOp(")")) return .{};
        var pos: List = .empty;
        var kw: std.ArrayList(KV) = .empty;
        if (it.compAhead()) {
            try pos.append(it.a, try it.comprehension(")", .list));
            return .{ .pos = pos.items };
        }
        while (true) {
            if (it.eatOp("**")) {
                const d = try it.test_();
                if (!it.skip) {
                    if (d != .dict) return it.fail("argument after ** must be a mapping, not {s}", .{typeName(d)});
                    for (d.dict.keys.items, d.dict.vals.items) |k, v| {
                        if (k != .str) return it.fail("keywords must be strings", .{});
                        try kw.append(it.a, .{ .key = k.str, .val = v });
                    }
                }
            } else if (it.eatOp("*")) {
                const v = try it.test_();
                if (!it.skip) try pos.appendSlice(it.a, try it.iterate(v));
            } else if (it.peek().kind == .name and it.peekAt(it.pos + 1).kind == .op and eql(u8, it.peekAt(it.pos + 1).s, "=")) {
                const name = it.peek().s;
                it.pos += 2;
                const v = try it.test_();
                for (kw.items) |p| if (eql(u8, p.key, name)) return it.fail("keyword argument repeated: {s} (<string>, line {d})", .{ name, it.peek().line });
                try kw.append(it.a, .{ .key = name, .val = v });
            } else {
                if (kw.items.len > 0) return it.fail("positional argument follows keyword argument (<string>, line {d})", .{it.peek().line});
                try pos.append(it.a, try it.test_());
            }
            if (it.eatOp(",")) {
                if (it.eatOp(")")) break;
                continue;
            }
            try it.expectOp(")");
            break;
        }
        return .{ .pos = pos.items, .kw = kw.items };
    }

    fn subscript(it: *Interp) E!Sub {
        var parts: [3]?Val = .{ null, null, null };
        if (!it.isOp(":")) {
            const v = try it.test_();
            if (!it.isOp(":")) {
                if (!it.isOp(",")) return .{ .idx = v };
                var items: List = .empty;
                try items.append(it.a, v);
                while (it.eatOp(",")) {
                    if (it.isOp("]")) break;
                    try items.append(it.a, try it.test_());
                }
                return .{ .idx = .{ .tuple = items.items } };
            }
            parts[0] = v;
        }
        it.pos += 1;
        if (!it.isOp("]") and !it.isOp(":")) parts[1] = try it.test_();
        if (it.eatOp(":")) {
            if (!it.isOp("]")) parts[2] = try it.test_();
        }
        return .{ .slice = parts };
    }

    /// An f-string literal's text with `{expr!conv:spec}` fields.
    fn fstring(it: *Interp, out: *std.ArrayList(u8), s: []const u8) E!void {
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (c == '}') {
                if (i + 1 < s.len and s[i + 1] == '}') {
                    try out.append(it.a, '}');
                    i += 2;
                    continue;
                }
                return it.fail("f-string: single '}}' is not allowed", .{});
            }
            if (c != '{') {
                try out.append(it.a, c);
                i += 1;
                continue;
            }
            if (i + 1 < s.len and s[i + 1] == '{') {
                try out.append(it.a, '{');
                i += 2;
                continue;
            }
            // the expression ends at a top-level '!', ':' or '}'
            var j = i + 1;
            var depth: usize = 0;
            var quote: u8 = 0;
            while (j < s.len) : (j += 1) {
                const d = s[j];
                if (quote != 0) {
                    if (d == quote) quote = 0;
                    continue;
                }
                switch (d) {
                    '\'', '"' => quote = d,
                    '(', '[', '{' => depth += 1,
                    ')', ']' => depth -|= 1,
                    '}' => {
                        if (depth == 0) break;
                        depth -= 1;
                    },
                    '!' => if (depth == 0 and !(j + 1 < s.len and s[j + 1] == '=')) break,
                    ':' => if (depth == 0) break,
                    else => {},
                }
            }
            if (j >= s.len) return it.fail("f-string: expecting '}}'", .{});
            const expr = std.mem.trim(u8, s[i + 1 .. j], " ");
            if (expr.len == 0) return it.fail("f-string: empty expression not allowed", .{});
            var conv: u8 = 0;
            if (s[j] == '!') {
                if (j + 1 >= s.len) return it.fail("f-string: expecting '}}'", .{});
                conv = s[j + 1];
                j += 2;
            }
            var spec: []const u8 = "";
            if (j < s.len and s[j] == ':') {
                const st = j + 1;
                var d2: usize = 0;
                j = st;
                while (j < s.len) : (j += 1) {
                    if (s[j] == '{') d2 += 1 else if (s[j] == '}') {
                        if (d2 == 0) break;
                        d2 -= 1;
                    }
                }
                spec = s[st..@min(j, s.len)];
            }
            if (j >= s.len or s[j] != '}') return it.fail("f-string: expecting '}}'", .{});
            i = j + 1;
            var v = try it.evalSub(expr);
            switch (conv) {
                0 => {},
                's' => v = .{ .str = try it.toStr(v) },
                'r', 'a' => v = .{ .str = try it.repr(v) },
                else => return it.fail("f-string: invalid conversion character: expected 's', 'r', or 'a'", .{}),
            }
            if (std.mem.findScalar(u8, spec, '{') != null) {
                var sb: std.ArrayList(u8) = .empty;
                try it.fstring(&sb, spec);
                spec = sb.items;
            }
            try out.appendSlice(it.a, try it.formatSpec(v, spec));
        }
    }

    /// Evaluates an expression from an f-string field.
    fn evalSub(it: *Interp, src: []const u8) E!Val {
        var sub = it.*;
        sub.toks = try it.lexCode(src);
        sub.pos = 0;
        sub.skip = false;
        const v = sub.testList() catch |e| {
            it.err = sub.err;
            it.steps = sub.steps;
            return e;
        };
        it.steps = sub.steps;
        if (sub.peek().kind != .eof) return it.fail("f-string: invalid syntax", .{});
        return v;
    }

    fn lookup(it: *Interp, name: []const u8) E!Val {
        if (it.vars.get(name)) |v| return v;
        if (eql(u8, name, "fm")) return .{ .obj = .fm };
        if (eql(u8, name, "cmd")) return it.method(.{ .obj = .fm }, "execute_console");
        if (eql(u8, name, "p")) return it.method(.{ .obj = .fm }, "notify");
        if (eql(u8, name, "quantifier")) return if (it.quantifier) |q| .{ .int = q } else .none;
        if (eql(u8, name, "os")) return .{ .obj = .os };
        if (eql(u8, name, "ranger")) return .{ .obj = .ranger };
        if (eql(u8, name, "PY3")) return .{ .boolean = true };
        if (eql(u8, name, "code")) return .{ .str = it.code };
        if (eql(u8, name, "quiet")) return .{ .boolean = it.quiet };
        if (std.meta.stringToEnum(Builtin, name)) |b| return .{ .builtin = b };
        return it.fail("name '{s}' is not defined", .{name});
    }

    fn method(it: *Interp, self: Val, name: []const u8) E!Val {
        const m = try it.a.create(Method);
        m.* = .{ .self = self, .name = name };
        return .{ .method = m };
    }

    // ---- conversions ----

    fn toStr(it: *Interp, v: Val) E![]const u8 {
        return switch (v) {
            .str => |s| s,
            .none => "None",
            .boolean => |b| if (b) "True" else "False",
            .int => |i| try std.fmt.allocPrint(it.a, "{d}", .{i}),
            .float => |f| try fmtFloatRepr(it.a, f),
            .obj => |o| switch (o) {
                .file => |f| f.path,
                else => it.repr(v),
            },
            else => it.repr(v),
        };
    }

    fn repr(it: *Interp, v: Val) E![]const u8 {
        it.depth += 1;
        defer it.depth -= 1;
        if (it.depth > max_depth) return "...";
        switch (v) {
            .str => |s| return pyRepr(it.a, s),
            .list => |l| return it.seqRepr("[", "]", l.items, false),
            .tuple => |t| return it.seqRepr("(", ")", t, t.len == 1),
            .dict => |d| {
                var out: std.ArrayList(u8) = .empty;
                try out.append(it.a, '{');
                for (d.keys.items, d.vals.items, 0..) |k, x, i| {
                    if (i > 0) try out.appendSlice(it.a, ", ");
                    try out.appendSlice(it.a, try it.repr(k));
                    try out.appendSlice(it.a, ": ");
                    try out.appendSlice(it.a, try it.repr(x));
                }
                try out.append(it.a, '}');
                return out.items;
            },
            .builtin => |b| return if (isTypeBuiltin(b))
                std.fmt.allocPrint(it.a, "<class '{s}'>", .{@tagName(b)})
            else
                std.fmt.allocPrint(it.a, "<built-in function {s}>", .{@tagName(b)}),
            .method => |m| return std.fmt.allocPrint(it.a, "<bound method {s}.{s}>", .{ typeName(m.self), m.name }),
            .obj => |o| return switch (o) {
                .fm => "<ranger.core.fm.FM object>",
                .ui => "<ranger.gui.ui.UI object>",
                .console => "<ranger.gui.widgets.console.Console object>",
                .taskview => "<ranger.gui.widgets.taskview.TaskView object>",
                .pager => "<ranger.gui.widgets.pager.Pager object>",
                .settings => "<ranger.container.settings.Settings object>",
                .os => "<module 'os'>",
                .os_path => "<module 'posixpath'>",
                .ranger => "<module 'ranger'>",
                .environ => "environ({...})",
                .tab => "<ranger.core.tab.Tab object>",
                .file => |f| std.fmt.allocPrint(it.a, "<{s} {s}>", .{ if (f.is_dir) "Directory" else "File", f.path }),
                .stat => |f| std.fmt.allocPrint(it.a, "os.stat_result(st_mode={d}, st_ino={d}, st_dev={d}, st_nlink={d}, st_uid={d}, st_gid={d}, st_size={d}, st_atime={d}, st_mtime={d}, st_ctime={d})", .{
                    f.st.mode, f.st.ino, f.st.dev, f.st.nlink, f.st.uid, f.st.gid, f.st.size, f.st.atime, f.st.mtime, f.st.ctime,
                }),
            },
            else => return it.toStr(v),
        }
    }

    fn seqRepr(it: *Interp, open: []const u8, close: []const u8, items: []const Val, trailing_comma: bool) E![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(it.a, open);
        for (items, 0..) |x, i| {
            if (i > 0) try out.appendSlice(it.a, ", ");
            try out.appendSlice(it.a, try it.repr(x));
        }
        if (trailing_comma) try out.append(it.a, ',');
        try out.appendSlice(it.a, close);
        return out.items;
    }

    fn expectStr(it: *Interp, v: Val, what: []const u8) E![]const u8 {
        return switch (v) {
            .str => |s| s,
            .obj => |o| if (o == .file) o.file.path else it.fail("{s} must be str, not {s}", .{ what, typeName(v) }),
            else => it.fail("{s} must be str, not {s}", .{ what, typeName(v) }),
        };
    }

    fn intArg(it: *Interp, v: Val) E!i64 {
        return switch (v) {
            .int => |i| i,
            .boolean => |b| @intFromBool(b),
            else => it.fail("'{s}' object cannot be interpreted as an integer", .{typeName(v)}),
        };
    }

    /// Binds positional and keyword arguments to parameter names.
    fn bind(it: *Interp, fname: []const u8, args: []const Val, kw: []const KV, comptime names: []const []const u8, required: usize) E![names.len]?Val {
        var out: [names.len]?Val = @splat(null);
        if (args.len > names.len)
            return it.fail("{s}() takes at most {d} argument{s} ({d} given)", .{ fname, names.len, if (names.len == 1) "" else "s", args.len });
        for (args, 0..) |x, i| out[i] = x;
        for (kw) |p| {
            const idx = for (names, 0..) |n, i| {
                if (eql(u8, n, p.key)) break i;
            } else return it.fail("{s}() got an unexpected keyword argument '{s}'", .{ fname, p.key });
            if (out[idx] != null) return it.fail("{s}() got multiple values for argument '{s}'", .{ fname, p.key });
            out[idx] = p.val;
        }
        for (0..required) |i| if (out[i] == null)
            return it.fail("{s}() missing required argument: '{s}'", .{ fname, names[i] });
        return out;
    }

    fn noKw(it: *Interp, fname: []const u8, kw: []const KV) E!void {
        if (kw.len > 0) return it.fail("{s}() takes no keyword arguments", .{fname});
    }

    // ---- operators ----

    fn overflow(it: *Interp) E {
        return it.fail("integer overflow (zranger's eval uses 64-bit integers)", .{});
    }

    fn numBinop(it: *Interp, op: BinOp, a: Num, b: Num) E!Val {
        if (a == .i and b == .i) {
            const x = a.i;
            const y = b.i;
            switch (op) {
                .add => return .{ .int = std.math.add(i64, x, y) catch return it.overflow() },
                .sub => return .{ .int = std.math.sub(i64, x, y) catch return it.overflow() },
                .mul => return .{ .int = std.math.mul(i64, x, y) catch return it.overflow() },
                .div => {
                    if (y == 0) return it.fail("division by zero", .{});
                    return .{ .float = @as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(y)) };
                },
                .floordiv, .mod => {
                    if (y == 0) return it.fail("integer division or modulo by zero", .{});
                    if (y == -1) {
                        if (op == .mod) return .{ .int = 0 };
                        return .{ .int = std.math.negate(x) catch return it.overflow() };
                    }
                    if (op == .floordiv) return .{ .int = @divFloor(x, y) };
                    const r = @rem(x, y);
                    return .{ .int = if (r != 0 and ((r < 0) != (y < 0))) r + y else r };
                },
                .pow => {
                    if (y < 0) {
                        if (x == 0) return it.fail("0.0 cannot be raised to a negative power", .{});
                        return .{ .float = std.math.pow(f64, @floatFromInt(x), @floatFromInt(y)) };
                    }
                    return .{ .int = std.math.powi(i64, x, y) catch return it.overflow() };
                },
                .lshift => {
                    if (y < 0) return it.fail("negative shift count", .{});
                    if (x == 0) return .{ .int = 0 };
                    if (y >= 63) return it.overflow();
                    return .{ .int = std.math.shlExact(i64, x, @intCast(y)) catch return it.overflow() };
                },
                .rshift => {
                    if (y < 0) return it.fail("negative shift count", .{});
                    if (y >= 63) return .{ .int = if (x < 0) -1 else 0 };
                    return .{ .int = x >> @intCast(y) };
                },
                .band => return .{ .int = x & y },
                .bor => return .{ .int = x | y },
                .bxor => return .{ .int = x ^ y },
                .matmul => {},
            }
        } else {
            const x = a.toF();
            const y = b.toF();
            switch (op) {
                .add => return .{ .float = x + y },
                .sub => return .{ .float = x - y },
                .mul => return .{ .float = x * y },
                .div => {
                    if (y == 0) return it.fail("float division by zero", .{});
                    return .{ .float = x / y };
                },
                .floordiv => {
                    if (y == 0) return it.fail("float floor division by zero", .{});
                    return .{ .float = @floor(x / y) };
                },
                .mod => {
                    if (y == 0) return it.fail("float modulo by zero", .{});
                    const r = @rem(x, y);
                    return .{ .float = if (r != 0 and ((r < 0) != (y < 0))) r + y else r };
                },
                .pow => {
                    if (x == 0 and y < 0) return it.fail("0.0 cannot be raised to a negative power", .{});
                    if (x < 0 and y != @floor(y)) return it.fail("complex numbers are not supported", .{});
                    return .{ .float = std.math.pow(f64, x, y) };
                },
                else => {},
            }
        }
        const tn = [2][]const u8{ if (a == .i) "int" else "float", if (b == .i) "int" else "float" };
        return it.fail("unsupported operand type(s) for {s}: '{s}' and '{s}'", .{ opSymbol(op), tn[0], tn[1] });
    }

    fn repeat(it: *Interp, items: []const Val, n_in: i64) E![]Val {
        const n: usize = @intCast(@max(0, n_in));
        if (items.len > 0 and n > max_len / items.len) return it.fail("the sequence is too long", .{});
        const out = try it.a.alloc(Val, items.len * n);
        for (0..n) |k| @memcpy(out[k * items.len ..][0..items.len], items);
        return out;
    }

    fn binop(it: *Interp, op: BinOp, x: Val, y: Val) E!Val {
        if (numOf(x)) |a| if (numOf(y)) |b| return it.numBinop(op, a, b);
        switch (op) {
            .add => {
                if (x == .str and y == .str) return .{ .str = try std.mem.concat(it.a, u8, &.{ x.str, y.str }) };
                if (x == .list and y == .list) {
                    const l = try it.newList();
                    try l.appendSlice(it.a, x.list.items);
                    try l.appendSlice(it.a, y.list.items);
                    return .{ .list = l };
                }
                if (x == .tuple and y == .tuple) return .{ .tuple = try std.mem.concat(it.a, Val, &.{ x.tuple, y.tuple }) };
                if (x == .str or x == .list or x == .tuple)
                    return it.fail("can only concatenate {s} (not \"{s}\") to {s}", .{ typeName(x), typeName(y), typeName(x) });
            },
            .mul => {
                const seq, const n = if (numOf(y) != null and y != .float) .{ x, y } else .{ y, x };
                if (numOf(n) != null and n != .float) {
                    const count = numOf(n).?.i;
                    switch (seq) {
                        .str => |s| {
                            const c: usize = @intCast(@max(0, count));
                            if (s.len > 0 and c > max_len / s.len) return it.fail("the string is too long", .{});
                            const out = try it.a.alloc(u8, s.len * c);
                            for (0..c) |k| @memcpy(out[k * s.len ..][0..s.len], s);
                            return .{ .str = out };
                        },
                        .list => |l| {
                            const nl = try it.newList();
                            try nl.appendSlice(it.a, try it.repeat(l.items, count));
                            return .{ .list = nl };
                        },
                        .tuple => |t| return .{ .tuple = try it.repeat(t, count) },
                        else => {},
                    }
                }
            },
            .mod => if (x == .str) return .{ .str = try it.percentFormat(x.str, y) },
            .bor => if (x == .dict and y == .dict) {
                const d = try it.newDict();
                for (x.dict.keys.items, x.dict.vals.items) |k, v| try it.dictPut(d, k, v);
                for (y.dict.keys.items, y.dict.vals.items) |k, v| try it.dictPut(d, k, v);
                return .{ .dict = d };
            },
            else => {},
        }
        return it.fail("unsupported operand type(s) for {s}: '{s}' and '{s}'", .{ opSymbol(op), typeName(x), typeName(y) });
    }

    fn unary(it: *Interp, op: u8, v: Val) E!Val {
        switch (op) {
            '-' => switch (v) {
                .int => |i| return .{ .int = std.math.negate(i) catch return it.overflow() },
                .boolean => |b| return .{ .int = -@as(i64, @intFromBool(b)) },
                .float => |f| return .{ .float = -f },
                else => {},
            },
            '+' => switch (v) {
                .int, .float => return v,
                .boolean => |b| return .{ .int = @intFromBool(b) },
                else => {},
            },
            '~' => switch (v) {
                .int => |i| return .{ .int = ~i },
                .boolean => |b| return .{ .int = ~@as(i64, @intFromBool(b)) },
                else => {},
            },
            else => {},
        }
        return it.fail("bad operand type for unary {c}: '{s}'", .{ op, typeName(v) });
    }

    fn compare(it: *Interp, op: CmpOp, x: Val, y: Val) E!bool {
        switch (op) {
            .eq => return valEql(x, y),
            .ne => return !valEql(x, y),
            .is => return valIs(x, y),
            .is_not => return !valIs(x, y),
            .in => return it.contains(y, x),
            .not_in => return !(try it.contains(y, x)),
            else => {},
        }
        if ((x == .float and std.math.isNan(x.float)) or (y == .float and std.math.isNan(y.float))) {
            if (numOf(x) != null and numOf(y) != null) return false;
        }
        const sym = switch (op) {
            .lt => "<",
            .gt => ">",
            .le => "<=",
            else => ">=",
        };
        const o = try it.order(x, y, sym);
        return switch (op) {
            .lt => o == .lt,
            .gt => o == .gt,
            .le => o != .gt,
            else => o != .lt,
        };
    }

    fn order(it: *Interp, x: Val, y: Val, sym: []const u8) E!std.math.Order {
        if (numOf(x)) |a| if (numOf(y)) |b| return numOrder(a, b);
        if (x == .str and y == .str) return std.mem.order(u8, x.str, y.str);
        if (x == .list and y == .list) return it.seqOrder(x.list.items, y.list.items, sym);
        if (x == .tuple and y == .tuple) return it.seqOrder(x.tuple, y.tuple, sym);
        return it.fail("'{s}' not supported between instances of '{s}' and '{s}'", .{ sym, typeName(x), typeName(y) });
    }

    fn seqOrder(it: *Interp, a: []const Val, b: []const Val, sym: []const u8) E!std.math.Order {
        for (a[0..@min(a.len, b.len)], b[0..@min(a.len, b.len)]) |x, y| {
            if (!valEql(x, y)) return it.order(x, y, sym);
        }
        return std.math.order(a.len, b.len);
    }

    fn contains(it: *Interp, c: Val, x: Val) E!bool {
        switch (c) {
            .str => |s| {
                if (x != .str) return it.fail("'in <string>' requires string as left operand, not {s}", .{typeName(x)});
                return std.mem.find(u8, s, x.str) != null;
            },
            .list => |l| {
                for (l.items) |y| if (valEql(x, y)) return true;
                return false;
            },
            .tuple => |t| {
                for (t) |y| if (valEql(x, y)) return true;
                return false;
            },
            .dict => |d| {
                try it.checkHashable(x);
                return d.find(x) != null;
            },
            .obj => |o| switch (o) {
                .environ => return x == .str and envKeyOk(x.str) and it.fm.env.get(x.str) != null,
                .settings => return x == .str and config.fieldIndex(x.str) != null,
                else => {},
            },
            else => {},
        }
        return it.fail("argument of type '{s}' is not iterable", .{typeName(c)});
    }

    fn iterate(it: *Interp, v: Val) E![]const Val {
        switch (v) {
            .list => |l| return it.a.dupe(Val, l.items),
            .tuple => |t| return t,
            .dict => |d| return it.a.dupe(Val, d.keys.items),
            .str => |s| {
                var out: List = .empty;
                var i: usize = 0;
                while (i < s.len) {
                    const n: usize = @max(1, unicode.decode(s, i).len);
                    try out.append(it.a, .{ .str = s[i..@min(s.len, i + n)] });
                    i += n;
                }
                return out.items;
            },
            .obj => |o| if (o == .environ) {
                var out: List = .empty;
                for (it.fm.env.keys()) |k| try out.append(it.a, .{ .str = try it.a.dupe(u8, k) });
                return out.items;
            },
            else => {},
        }
        return it.fail("'{s}' object is not iterable", .{typeName(v)});
    }

    fn length(it: *Interp, v: Val) E!usize {
        return switch (v) {
            .str => |s| cpLen(s),
            .list => |l| l.items.len,
            .tuple => |t| t.len,
            .dict => |d| d.keys.items.len,
            .obj => |o| if (o == .environ) it.fm.env.keys().len else it.fail("object of type '{s}' has no len()", .{typeName(v)}),
            else => it.fail("object of type '{s}' has no len()", .{typeName(v)}),
        };
    }

    // ---- subscripts ----

    fn seqIndex(it: *Interp, k: Val, n: usize, what: []const u8) E!usize {
        const i: i64 = switch (k) {
            .int => |x| x,
            .boolean => |b| @intFromBool(b),
            else => return it.fail("{s} indices must be integers or slices, not {s}", .{ what, typeName(k) }),
        };
        const nn: i64 = @intCast(n);
        const j = if (i < 0) i + nn else i;
        if (j < 0 or j >= nn) return it.fail("{s} index out of range", .{what});
        return @intCast(j);
    }

    const SliceRange = struct { start: i64, stop: i64, step: i64 };

    /// CPython's PySlice_AdjustIndices.
    fn sliceRange(it: *Interp, n: usize, sl: [3]?Val) E!SliceRange {
        var step: i64 = 1;
        if (sl[2]) |s| if (s != .none) {
            step = try it.intArg(s);
        };
        if (step == 0) return it.fail("slice step cannot be zero", .{});
        const nn: i64 = @intCast(n);
        const lo: i64 = if (step < 0) -1 else 0;
        const hi: i64 = if (step < 0) nn - 1 else nn;
        var r: SliceRange = .{ .start = if (step < 0) hi else lo, .stop = if (step < 0) lo else hi, .step = step };
        inline for (.{ 0, 1 }) |k| {
            if (sl[k]) |s| if (s != .none) {
                var x = try it.intArg(s);
                if (x < 0) {
                    x += nn;
                    if (x < lo) x = lo;
                } else if (x > hi) x = hi;
                if (k == 0) r.start = x else r.stop = x;
            };
        }
        return r;
    }

    fn sliceIndices(it: *Interp, n: usize, sl: [3]?Val) E![]usize {
        const r = try it.sliceRange(n, sl);
        var out: std.ArrayList(usize) = .empty;
        var i = r.start;
        while (if (r.step > 0) i < r.stop else i > r.stop) : (i += r.step) try out.append(it.a, @intCast(i));
        return out.items;
    }

    fn getSub(it: *Interp, v: Val, sub: Sub) E!Val {
        const sl = switch (sub) {
            .idx => |k| return it.getItem(v, k),
            .slice => |s| s,
        };
        switch (v) {
            .str => |s| {
                const offs = try cpOffsets(it.a, s);
                const r = try it.sliceRange(offs.len - 1, sl);
                if (r.step == 1) {
                    if (r.stop <= r.start) return .{ .str = "" };
                    return .{ .str = s[offs[@intCast(r.start)]..offs[@intCast(r.stop)]] };
                }
                var out: std.ArrayList(u8) = .empty;
                for (try it.sliceIndices(offs.len - 1, sl)) |i| try out.appendSlice(it.a, s[offs[i]..offs[i + 1]]);
                return .{ .str = out.items };
            },
            .list => |l| {
                const nl = try it.newList();
                for (try it.sliceIndices(l.items.len, sl)) |i| try nl.append(it.a, l.items[i]);
                return .{ .list = nl };
            },
            .tuple => |t| {
                var out: List = .empty;
                for (try it.sliceIndices(t.len, sl)) |i| try out.append(it.a, t[i]);
                return .{ .tuple = out.items };
            },
            else => return it.fail("'{s}' object is not subscriptable", .{typeName(v)}),
        }
    }

    fn getItem(it: *Interp, v: Val, k: Val) E!Val {
        switch (v) {
            .str => |s| {
                const i = try it.seqIndex(k, cpLen(s), "string");
                const b = unicode.cpIndex(s, i);
                const n: usize = @max(1, unicode.decode(s, b).len);
                return .{ .str = s[b..@min(s.len, b + n)] };
            },
            .list => |l| return l.items[try it.seqIndex(k, l.items.len, "list")],
            .tuple => |t| return t[try it.seqIndex(k, t.len, "tuple")],
            .dict => |d| {
                try it.checkHashable(k);
                if (d.find(k)) |i| return d.vals.items[i];
                return it.fail("{s}", .{try it.repr(k)});
            },
            .obj => |o| switch (o) {
                .environ => {
                    const key = try it.expectStr(k, "key");
                    if (envKeyOk(key)) if (it.fm.env.get(key)) |x| return .{ .str = try it.a.dupe(u8, x) };
                    return it.fail("{s}", .{try it.repr(k)});
                },
                .settings => {
                    if (k == .str and config.fieldIndex(k.str) != null) return it.settingValue(k.str);
                    return it.fail("{s}", .{try it.repr(k)});
                },
                else => {},
            },
            else => {},
        }
        return it.fail("'{s}' object is not subscriptable", .{typeName(v)});
    }

    fn setItem(it: *Interp, v: Val, k: Val, x: Val) E!void {
        switch (v) {
            .list => |l| {
                l.items[try it.seqIndex(k, l.items.len, "list assignment")] = x;
                return;
            },
            .dict => |d| return it.dictPut(d, k, x),
            .obj => |o| switch (o) {
                .environ => return it.envPut(try it.expectStr(k, "key"), try it.expectStr(x, "value")),
                .settings => return it.setSetting(try it.expectStr(k, "setting name"), x, null, null),
                else => {},
            },
            else => {},
        }
        return it.fail("'{s}' object does not support item assignment", .{typeName(v)});
    }

    fn delItem(it: *Interp, v: Val, k: Val) E!void {
        switch (v) {
            .list => |l| {
                _ = l.orderedRemove(try it.seqIndex(k, l.items.len, "list assignment"));
                return;
            },
            .dict => |d| {
                try it.checkHashable(k);
                const i = d.find(k) orelse return it.fail("{s}", .{try it.repr(k)});
                _ = d.keys.orderedRemove(i);
                _ = d.vals.orderedRemove(i);
                return;
            },
            .obj => |o| if (o == .environ) {
                const key = try it.expectStr(k, "key");
                if (!envKeyOk(key) or !it.fm.env.orderedRemove(key)) return it.fail("{s}", .{try it.repr(k)});
                return;
            },
            else => {},
        }
        return it.fail("'{s}' object does not support item deletion", .{typeName(v)});
    }

    // ---- attributes ----

    fn getAttr(it: *Interp, v: Val, name: []const u8) E!Val {
        switch (v) {
            .str => if (std.meta.stringToEnum(StrM, name) != null) return it.method(v, name),
            .list => if (std.meta.stringToEnum(ListM, name) != null) return it.method(v, name),
            .tuple => if (eql(u8, name, "count") or eql(u8, name, "index")) return it.method(v, name),
            .dict => if (std.meta.stringToEnum(DictM, name) != null) return it.method(v, name),
            .float => |f| {
                if (eql(u8, name, "is_integer")) return it.method(v, name);
                if (eql(u8, name, "real")) return v;
                if (eql(u8, name, "imag")) return .{ .float = 0 * f };
            },
            .int, .boolean => {
                if (eql(u8, name, "real") or eql(u8, name, "numerator")) return .{ .int = numOf(v).?.i };
                if (eql(u8, name, "imag")) return .{ .int = 0 };
                if (eql(u8, name, "denominator")) return .{ .int = 1 };
            },
            .builtin => |b| {
                const ok = switch (b) {
                    .str => std.meta.stringToEnum(StrM, name) != null,
                    .list => std.meta.stringToEnum(ListM, name) != null,
                    .dict => std.meta.stringToEnum(DictM, name) != null,
                    else => false,
                };
                if (ok) return it.method(v, name);
                if (eql(u8, name, "__name__")) return .{ .str = @tagName(b) };
                if (isTypeBuiltin(b)) return it.fail("type object '{s}' has no attribute '{s}'", .{ @tagName(b), name });
            },
            .obj => |o| return it.objAttr(o, name),
            else => {},
        }
        return it.fail("'{s}' object has no attribute '{s}'", .{ typeName(v), name });
    }

    fn setAttr(it: *Interp, obj: Val, name: []const u8, v: Val) E!void {
        const fm = it.fm;
        if (obj == .obj) switch (obj.obj) {
            .settings => return it.setSetting(name, v, null, null),
            .console => {
                if (eql(u8, name, "line")) {
                    fm.console.setLine(try it.expectStr(v, "line"));
                    return;
                }
                if (eql(u8, name, "pos")) {
                    const n = std.math.clamp(try it.intArg(v), 0, @as(i64, @intCast(cpLen(fm.console.line.items))));
                    fm.console.pos = unicode.cpIndex(fm.console.line.items, @intCast(n));
                    return;
                }
                if (eql(u8, name, "copy")) {
                    const s = try it.expectStr(v, "copy");
                    fm.console.copy.clearRetainingCapacity();
                    try fm.console.copy.appendSlice(fm.gpa, s);
                    return;
                }
                if (eql(u8, name, "allow_close")) {
                    fm.console.allow_close = truthy(v);
                    return;
                }
            },
            .taskview => if (eql(u8, name, "pointer")) {
                const n = fm.runner.count();
                fm.ui.taskview_pointer = if (n == 0) 0 else @intCast(std.math.clamp(try it.intArg(v), 0, @as(i64, @intCast(n - 1))));
                return;
            },
            .fm => if (eql(u8, name, "do_cut")) {
                fm.do_cut = truthy(v);
                return;
            },
            else => {},
        };
        return it.fail("'{s}' object attribute '{s}' is read-only or does not exist", .{ typeName(obj), name });
    }

    fn objAttr(it: *Interp, o: Obj, name: []const u8) E!Val {
        const fm = it.fm;
        const self: Val = .{ .obj = o };
        switch (o) {
            .fm => return it.fmAttr(name),
            .ui => {
                if (eql(u8, name, "console")) return .{ .obj = .console };
                if (eql(u8, name, "taskview")) return .{ .obj = .taskview };
                if (eql(u8, name, "pager")) return .{ .obj = .pager };
                if (std.meta.stringToEnum(UiM, name) != null) return it.method(self, name);
            },
            .console => {
                const con = &fm.console;
                if (eql(u8, name, "line")) return .{ .str = try it.a.dupe(u8, con.line.items) };
                if (eql(u8, name, "pos")) return .{ .int = @intCast(cpLen(con.line.items[0..con.pos])) };
                if (eql(u8, name, "copy")) return .{ .str = try it.a.dupe(u8, con.copy.items) };
                if (eql(u8, name, "prompt")) return .{ .str = try it.a.dupe(u8, con.prompt) };
                if (eql(u8, name, "allow_close")) return .{ .boolean = con.allow_close };
                if (eql(u8, name, "visible")) return .{ .boolean = con.visible };
                if (std.meta.stringToEnum(ConsoleM, name) != null) return it.method(self, name);
            },
            .taskview => {
                if (eql(u8, name, "pointer")) return .{ .int = @intCast(fm.ui.taskview_pointer) };
                if (eql(u8, name, "task_move") or eql(u8, name, "task_remove")) return it.method(self, name);
            },
            .pager => if (eql(u8, name, "move")) return it.method(self, name),
            .settings => {
                if (config.fieldIndex(name) != null) return it.settingValue(name);
                if (eql(u8, name, "get") or eql(u8, name, "set")) return it.method(self, name);
            },
            .os => {
                if (eql(u8, name, "path")) return .{ .obj = .os_path };
                if (eql(u8, name, "environ")) return .{ .obj = .environ };
                if (constOf(name)) |c| return .{ .str = c };
                if (eql(u8, name, "altsep")) return .none;
                if (eql(u8, name, "name")) return .{ .str = "posix" };
                if (std.meta.stringToEnum(OsM, name) != null) return it.method(self, name);
                return it.fail("module 'os' has no attribute '{s}'", .{name});
            },
            .os_path => {
                if (constOf(name)) |c| return .{ .str = c };
                if (eql(u8, name, "altsep")) return .none;
                if (std.meta.stringToEnum(PathM, name) != null) return it.method(self, name);
                return it.fail("module 'posixpath' has no attribute '{s}'", .{name});
            },
            .environ => if (std.meta.stringToEnum(EnvM, name) != null) return it.method(self, name),
            .ranger => {
                if (eql(u8, name, "RANGERDIR")) return .{ .str = try it.rangerDir() };
                if (eql(u8, name, "__version__") or eql(u8, name, "VERSION") or eql(u8, name, "version"))
                    return .{ .str = fm_mod.version };
                if (eql(u8, name, "PY3")) return .{ .boolean = true };
                return it.fail("module 'ranger' has no attribute '{s}'", .{name});
            },
            .tab => |id| return it.tabAttr(id, name),
            .file => |f| return it.fileAttr(f, name),
            .stat => |f| return it.statAttr(f, name),
        }
        return it.fail("'{s}' object has no attribute '{s}'", .{ typeName(self), name });
    }

    fn constOf(name: []const u8) ?[]const u8 {
        const map = std.StaticStringMap([]const u8).initComptime(.{
            .{ "sep", "/" },      .{ "pathsep", ":" }, .{ "linesep", "\n" },
            .{ "curdir", "." },   .{ "pardir", ".." }, .{ "extsep", "." },  .{ "devnull", "/dev/null" },
        });
        return map.get(name);
    }

    fn rangerDir(it: *Interp) E![]const u8 {
        var buf: [sys.PATH_MAX]u8 = undefined;
        const exe = sys.readlink("/proc/self/exe", &buf) catch return it.a.dupe(u8, "/");
        return it.a.dupe(u8, pypath.dirname(exe));
    }

    fn fmAttr(it: *Interp, name: []const u8) E!Val {
        const fm = it.fm;
        if (std.meta.stringToEnum(FmAttr, name)) |at| switch (at) {
            .thisfile => {
                const d = fm.thisdir();
                const e = d.current() orelse return .none;
                return it.entryVal(d, e);
            },
            .thisdir => return it.pathVal(fm.thisdir().path),
            .thistab => return .{ .obj = .{ .tab = fm.current_tab } },
            .current_tab => return .{ .int = fm.current_tab },
            .tabs => {
                const d = try it.newDict();
                for (fm.tabs.keys()) |k| try it.dictPut(d, .{ .int = k }, .{ .obj = .{ .tab = k } });
                return .{ .dict = d };
            },
            .ui => return .{ .obj = .ui },
            .settings => return .{ .obj = .settings },
            .copy_buffer => {
                const l = try it.newList();
                for (fm.copy_buffer.keys()) |p| try l.append(it.a, try it.pathVal(p));
                return .{ .list = l };
            },
            .do_cut => return .{ .boolean = fm.do_cut },
            .home_path => return .{ .str = try it.a.dupe(u8, fm.home) },
            .mode => return .{ .str = @tagName(fm.mode) },
            .username => return .{ .str = try it.a.dupe(u8, fm.username) },
            .hostname => return .{ .str = try it.a.dupe(u8, fm.hostname) },
            .log => {
                const l = try it.newList();
                for (fm.log.items) |m| try l.append(it.a, .{ .str = try it.a.dupe(u8, m) });
                return .{ .list = l };
            },
            .search_method => return .{ .str = try it.a.dupe(u8, fm.search_method) },
        };
        if (std.meta.stringToEnum(FmM, name) != null or commands.actionByName(name) != null)
            return it.method(.{ .obj = .fm }, name);
        return it.fail("'FM' object has no attribute '{s}'", .{name});
    }

    fn entryVal(it: *Interp, d: *const Directory, e: *const Entry) E!Val {
        var buf: [sys.PATH_MAX]u8 = undefined;
        const f = try it.a.create(FileInfo);
        f.* = .{
            .path = try it.a.dupe(u8, d.entryPath(e, &buf)),
            .rel = try it.a.dupe(u8, e.name),
            .is_dir = e.is_dir,
            .is_link = e.is_link,
            .exists = e.exists,
            .marked = e.marked,
            .stat_ok = e.stat_ok,
            .st = e.st,
            .size = e.size(),
        };
        return .{ .obj = .{ .file = f } };
    }

    /// A file object for `path`, stat()ed now.
    fn pathVal(it: *Interp, path: []const u8) E!Val {
        const f = try it.a.create(FileInfo);
        const p = try it.a.dupe(u8, path);
        f.* = .{ .path = p, .rel = pypath.basename(p) };
        if (sys.lstat(p)) |lst| {
            f.st = lst;
            f.is_link = lst.fmt() == sys.S_IFLNK;
            if (f.is_link) {
                if (sys.stat(p)) |st| f.st = st else |_| f.exists = false;
            }
            f.is_dir = f.exists and f.st.isDir();
            f.size = if (f.is_dir) 0 else f.st.size;
        } else |_| {
            f.exists = false;
            f.stat_ok = false;
        }
        if (f.is_dir) if (it.fm.findDir(p)) |d| {
            f.size = d.len();
        };
        return .{ .obj = .{ .file = f } };
    }

    fn fileAttr(it: *Interp, f: *const FileInfo, name: []const u8) E!Val {
        const at = std.meta.stringToEnum(FileA, name) orelse
            return it.fail("'{s}' object has no attribute '{s}'", .{ if (f.is_dir) "Directory" else "File", name });
        const fmt = f.st.mode & sys.S_IFMT;
        switch (at) {
            .path => return .{ .str = f.path },
            .basename => return .{ .str = pypath.basename(f.path) },
            .relative_path => return .{ .str = f.rel },
            .dirname => return .{ .str = pypath.dirname(f.path) },
            .extension => {
                const b = pypath.basename(f.path);
                const dot = std.mem.findScalarLast(u8, b, '.') orelse return .none;
                return .{ .str = try caseMap(it.a, b[dot + 1 ..], .lower) };
            },
            .basename_without_extension => {
                const b = pypath.basename(f.path);
                return .{ .str = b[0 .. b.len - util.splitExt(b).len] };
            },
            .is_directory => return .{ .boolean = f.is_dir },
            .is_file => return .{ .boolean = !f.is_dir },
            .is_link => return .{ .boolean = f.is_link },
            .is_device => return .{ .boolean = f.stat_ok and (fmt == sys.S_IFCHR or fmt == sys.S_IFBLK) },
            .is_fifo => return .{ .boolean = f.stat_ok and fmt == sys.S_IFIFO },
            .is_socket => return .{ .boolean = f.stat_ok and fmt == sys.S_IFSOCK },
            .exists => return .{ .boolean = f.exists },
            .accessible => return .{ .boolean = f.stat_ok },
            .marked => return .{ .boolean = f.marked },
            .size => return .{ .int = @intCast(@min(f.size, std.math.maxInt(i64))) },
            .realpath => {
                var buf: [sys.PATH_MAX]u8 = undefined;
                const r = sys.realpath(f.path, &buf) catch return .{ .str = f.path };
                return .{ .str = try it.a.dupe(u8, r) };
            },
            .mimetype => {
                const m = mime.guessFromName(pypath.basename(f.path)) orelse return .none;
                return .{ .str = m };
            },
            .stat => return if (f.stat_ok) .{ .obj = .{ .stat = f } } else .none,
            .user => {
                var buf: [64]u8 = undefined;
                return .{ .str = try it.a.dupe(u8, it.fm.users.userName(f.st.uid, &buf)) };
            },
            .group => {
                var buf: [64]u8 = undefined;
                return .{ .str = try it.a.dupe(u8, it.fm.users.groupName(f.st.gid, &buf)) };
            },
            .permissions => {
                var buf: [10]u8 = undefined;
                buf[0] = if (f.is_dir) 'd' else if (f.is_link) 'l' else '-';
                const chars = "rwxrwxrwx";
                for (0..9) |i| buf[i + 1] = if (f.st.mode & (@as(u32, 1) << @intCast(8 - i)) != 0) chars[i] else '-';
                return .{ .str = try it.a.dupe(u8, &buf) };
            },
            .content_loaded => {
                const d = it.fm.findDir(f.path) orelse return .{ .boolean = false };
                return .{ .boolean = d.content_loaded };
            },
            .files, .marked_items, .get_selection => {
                if (at == .get_selection) return it.method(.{ .obj = .{ .file = f } }, name);
                const l = try it.newList();
                if (!f.is_dir) return it.fail("'File' object has no attribute '{s}'", .{name});
                const d = it.fm.findDir(f.path) orelse return if (at == .files) .none else .{ .list = l };
                for (0..d.len()) |i| {
                    const e = d.at(i);
                    if (at == .marked_items and !e.marked) continue;
                    try l.append(it.a, try it.entryVal(d, e));
                }
                return .{ .list = l };
            },
            .pointer => {
                const d = it.fm.findDir(f.path) orelse return .{ .int = 0 };
                return .{ .int = @intCast(d.pointer) };
            },
            .pointed_obj => {
                const d = it.fm.findDir(f.path) orelse return .none;
                const e = d.current() orelse return .none;
                return it.entryVal(d, e);
            },
        }
    }

    fn statAttr(it: *Interp, f: *const FileInfo, name: []const u8) E!Val {
        const st = f.st;
        if (eql(u8, name, "st_mode")) return .{ .int = st.mode };
        if (eql(u8, name, "st_ino")) return .{ .int = @bitCast(st.ino) };
        if (eql(u8, name, "st_dev")) return .{ .int = @bitCast(st.dev) };
        if (eql(u8, name, "st_nlink")) return .{ .int = st.nlink };
        if (eql(u8, name, "st_uid")) return .{ .int = st.uid };
        if (eql(u8, name, "st_gid")) return .{ .int = st.gid };
        if (eql(u8, name, "st_size")) return .{ .int = @intCast(@min(st.size, std.math.maxInt(i64))) };
        if (eql(u8, name, "st_atime")) return .{ .float = @floatFromInt(st.atime) };
        if (eql(u8, name, "st_mtime")) return .{ .float = @floatFromInt(st.mtime) };
        if (eql(u8, name, "st_ctime")) return .{ .float = @floatFromInt(st.ctime) };
        return it.fail("'os.stat_result' object has no attribute '{s}'", .{name});
    }

    fn tabAttr(it: *Interp, id: i32, name: []const u8) E!Val {
        const t = it.fm.tabs.get(id) orelse return it.fail("the tab {d} was closed", .{id});
        if (eql(u8, name, "path")) return .{ .str = try it.a.dupe(u8, t.path) };
        if (eql(u8, name, "thisdir")) return it.pathVal(t.path);
        if (eql(u8, name, "thisfile")) {
            const d = it.fm.findDir(t.path) orelse return .none;
            const e = d.current() orelse return .none;
            return it.entryVal(d, e);
        }
        if (eql(u8, name, "enter_dir")) return it.method(.{ .obj = .{ .tab = id } }, name);
        return it.fail("'Tab' object has no attribute '{s}'", .{name});
    }

    // ---- settings ----

    fn settingValue(it: *Interp, name: []const u8) E!Val {
        const s = it.fm.settings();
        const info = @typeInfo(config.Settings).@"struct";
        inline for (info.field_names, info.field_types) |fname, ftype| {
            if (eql(u8, fname, name)) return it.fromZig(ftype, @field(s.*, fname));
        }
        return it.fail("'{s}'", .{name});
    }

    fn fromZig(it: *Interp, comptime T: type, v: T) E!Val {
        switch (@typeInfo(T)) {
            .bool => return .{ .boolean = v },
            .int => return .{ .int = std.math.cast(i64, v) orelse std.math.maxInt(i64) },
            .float => return .{ .float = @floatCast(v) },
            .@"enum" => {
                const tag = @tagName(v);
                if (eql(u8, tag, "None")) return .none;
                return .{ .str = tag };
            },
            .optional => |o| return if (v) |x| it.fromZig(o.child, x) else .none,
            .pointer => |p| {
                if (p.child == u8) return .{ .str = try it.a.dupe(u8, v) };
                const l = try it.newList();
                for (v) |x| try l.append(it.a, try it.fromZig(p.child, x));
                return .{ .list = l };
            },
            else => @compileError("unsupported setting type " ++ @typeName(T)),
        }
    }

    fn setSetting(it: *Interp, name: []const u8, v: Val, localpath: ?[]const u8, tags: ?[]const u8) E!void {
        if (config.fieldIndex(name) == null) return it.fail("No such setting: {s}!", .{name});
        const s: []const u8 = switch (v) {
            .list => |l| try it.joinStrs(l.items, ","),
            .tuple => |t| try it.joinStrs(t, ","),
            else => try it.toStr(v),
        };
        actions.setOptionFromString(it.fm, name, s, localpath, tags);
    }

    fn joinStrs(it: *Interp, items: []const Val, sep: []const u8) E![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (items, 0..) |x, i| {
            if (i > 0) try out.appendSlice(it.a, sep);
            try out.appendSlice(it.a, try it.toStr(x));
        }
        return out.items;
    }

    // ---- environment ----

    fn envKeyOk(k: []const u8) bool {
        return std.process.Environ.Map.validateKeyForPut(k);
    }

    fn envPut(it: *Interp, k: []const u8, v: []const u8) E!void {
        if (!envKeyOk(k)) return it.fail("illegal environment variable name", .{});
        if (std.mem.findScalar(u8, v, 0) != null) return it.fail("embedded null byte", .{});
        try it.fm.env.put(k, v);
    }

    fn cwd(it: *Interp) []const u8 {
        return it.fm.thistab().path;
    }

    fn absPath(it: *Interp, p: []const u8) E![]const u8 {
        return pypath.abspath(it.a, it.cwd(), p);
    }

    // ---- calls ----

    fn call(it: *Interp, f: Val, args: []const Val, kw: []const KV) E!Val {
        try it.tick();
        return switch (f) {
            .builtin => |b| it.callBuiltin(b, args, kw),
            .method => |m| it.callMethod(m.self, m.name, args, kw),
            else => it.fail("'{s}' object is not callable", .{typeName(f)}),
        };
    }

    fn callBuiltin(it: *Interp, b: Builtin, args: []const Val, kw: []const KV) E!Val {
        const name = @tagName(b);
        switch (b) {
            .len => {
                const p = try it.bind(name, args, kw, &.{"obj"}, 1);
                return .{ .int = @intCast(try it.length(p[0].?)) };
            },
            .str => {
                const p = try it.bind(name, args, kw, &.{"object"}, 0);
                return .{ .str = if (p[0]) |x| try it.toStr(x) else "" };
            },
            .repr, .ascii => {
                const p = try it.bind(name, args, kw, &.{"obj"}, 1);
                return .{ .str = try it.repr(p[0].?) };
            },
            .int => {
                const p = try it.bind(name, args, kw, &.{ "x", "base" }, 0);
                const x = p[0] orelse return .{ .int = 0 };
                if (p[1]) |bv| {
                    const base = try it.intArg(bv);
                    const s = try it.expectStr(x, "int() argument");
                    return .{ .int = parseIntBase(s, base) orelse
                        return it.fail("invalid literal for int() with base {d}: {s}", .{ base, try it.repr(x) }) };
                }
                switch (x) {
                    .int => return x,
                    .boolean => |v| return .{ .int = @intFromBool(v) },
                    .float => |f| {
                        if (std.math.isNan(f)) return it.fail("cannot convert float NaN to integer", .{});
                        if (std.math.isInf(f)) return it.fail("cannot convert float infinity to integer", .{});
                        if (@abs(f) >= 9.2e18) return it.overflow();
                        return .{ .int = @intFromFloat(@trunc(f)) };
                    },
                    .str => |s| return .{ .int = parseIntBase(s, 10) orelse
                        return it.fail("invalid literal for int() with base 10: {s}", .{try it.repr(x)}) },
                    else => return it.fail("int() argument must be a string, a bytes-like object or a real number, not '{s}'", .{typeName(x)}),
                }
            },
            .float => {
                const p = try it.bind(name, args, kw, &.{"x"}, 0);
                const x = p[0] orelse return .{ .float = 0 };
                if (numOf(x)) |n| return .{ .float = n.toF() };
                if (x == .str) {
                    if (parseFloatPy(x.str)) |f| return .{ .float = f };
                    return it.fail("could not convert string to float: {s}", .{try it.repr(x)});
                }
                return it.fail("float() argument must be a string or a real number, not '{s}'", .{typeName(x)});
            },
            .bool => {
                const p = try it.bind(name, args, kw, &.{"x"}, 0);
                return .{ .boolean = if (p[0]) |x| truthy(x) else false };
            },
            .list, .tuple, .set => {
                const p = try it.bind(name, args, kw, &.{"iterable"}, 0);
                const items: []const Val = if (p[0]) |x| try it.iterate(x) else &.{};
                if (b == .tuple) return .{ .tuple = items };
                if (b == .set) return .{ .list = try it.uniqueList(items) };
                const l = try it.newList();
                try l.appendSlice(it.a, items);
                return .{ .list = l };
            },
            .dict => {
                if (args.len > 1) return it.fail("dict expected at most 1 argument, got {d}", .{args.len});
                const d = try it.newDict();
                if (args.len == 1) try it.dictUpdate(d, args[0]);
                for (kw) |p| try it.dictPut(d, .{ .str = p.key }, p.val);
                return .{ .dict = d };
            },
            .print => {
                var sep: []const u8 = " ";
                for (kw) |p| {
                    if (eql(u8, p.key, "sep")) {
                        if (p.val != .none) sep = try it.expectStr(p.val, "sep");
                    } else if (!eql(u8, p.key, "end") and !eql(u8, p.key, "file") and !eql(u8, p.key, "flush"))
                        return it.fail("'{s}' is an invalid keyword argument for print()", .{p.key});
                }
                it.fm.notify("{s}", .{try it.joinStrs(args, sep)});
                return .none;
            },
            .range => {
                try it.noKw(name, kw);
                if (args.len == 0 or args.len > 3) return it.fail("range expected 1 to 3 arguments, got {d}", .{args.len});
                var start: i64 = 0;
                var stop: i64 = undefined;
                var step: i64 = 1;
                if (args.len == 1) stop = try it.intArg(args[0]) else {
                    start = try it.intArg(args[0]);
                    stop = try it.intArg(args[1]);
                    if (args.len == 3) step = try it.intArg(args[2]);
                }
                if (step == 0) return it.fail("range() arg 3 must not be zero", .{});
                const span: i128 = if (step > 0) @as(i128, stop) - start else @as(i128, start) - stop;
                const astep: i128 = if (step > 0) step else -@as(i128, step);
                const n: i128 = if (span <= 0) 0 else @divFloor(span - 1, astep) + 1;
                if (n > max_len) return it.fail("the range is too long", .{});
                const l = try it.newList();
                try l.ensureTotalCapacity(it.a, @intCast(n));
                var i: i128 = 0;
                while (i < n) : (i += 1) l.appendAssumeCapacity(.{ .int = @intCast(start + i * step) });
                return .{ .list = l };
            },
            .sorted => {
                const p = try it.bind(name, args, kw, &.{ "iterable", "key", "reverse" }, 1);
                const items = try it.a.dupe(Val, try it.iterate(p[0].?));
                try it.sortVals(items, p[1], if (p[2]) |r| truthy(r) else false);
                const l = try it.newList();
                l.* = .fromOwnedSlice(items);
                return .{ .list = l };
            },
            .reversed => {
                const p = try it.bind(name, args, kw, &.{"sequence"}, 1);
                if (p[0].? == .dict) return it.fail("'dict' object is not reversible", .{});
                const items = try it.a.dupe(Val, try it.iterate(p[0].?));
                std.mem.reverse(Val, items);
                const l = try it.newList();
                l.* = .fromOwnedSlice(items);
                return .{ .list = l };
            },
            .min, .max => {
                var key: ?Val = null;
                var default: ?Val = null;
                for (kw) |p| {
                    if (eql(u8, p.key, "key")) key = p.val else if (eql(u8, p.key, "default")) default = p.val else return it.fail("'{s}' is an invalid keyword argument for {s}()", .{ p.key, name });
                }
                if (args.len == 0) return it.fail("{s} expected at least 1 argument, got 0", .{name});
                const items = if (args.len == 1) try it.iterate(args[0]) else args;
                if (items.len == 0) return default orelse it.fail("{s}() arg is an empty sequence", .{name});
                var best = items[0];
                var best_key = if (key) |k| (if (k == .none) best else try it.call(k, &.{best}, &.{})) else best;
                for (items[1..]) |x| {
                    const kx = if (key) |k| (if (k == .none) x else try it.call(k, &.{x}, &.{})) else x;
                    const o = try it.order(kx, best_key, if (b == .min) "<" else ">");
                    if ((b == .min and o == .lt) or (b == .max and o == .gt)) {
                        best = x;
                        best_key = kx;
                    }
                }
                return best;
            },
            .abs => {
                const p = try it.bind(name, args, kw, &.{"x"}, 1);
                return switch (p[0].?) {
                    .int => |i| .{ .int = if (i == std.math.minInt(i64)) return it.overflow() else @intCast(@abs(i)) },
                    .boolean => |v| .{ .int = @intFromBool(v) },
                    .float => |f| .{ .float = @abs(f) },
                    else => |x| it.fail("bad operand type for abs(): '{s}'", .{typeName(x)}),
                };
            },
            .sum => {
                const p = try it.bind(name, args, kw, &.{ "iterable", "start" }, 1);
                var acc: Val = p[1] orelse .{ .int = 0 };
                if (acc == .str) return it.fail("sum() can't sum strings [use ''.join(seq) instead]", .{});
                for (try it.iterate(p[0].?)) |x| acc = try it.binop(.add, acc, x);
                return acc;
            },
            .any, .all => {
                const p = try it.bind(name, args, kw, &.{"iterable"}, 1);
                for (try it.iterate(p[0].?)) |x| {
                    if (b == .any and truthy(x)) return .{ .boolean = true };
                    if (b == .all and !truthy(x)) return .{ .boolean = false };
                }
                return .{ .boolean = b == .all };
            },
            .enumerate => {
                const p = try it.bind(name, args, kw, &.{ "iterable", "start" }, 1);
                var i: i64 = if (p[1]) |s| try it.intArg(s) else 0;
                const l = try it.newList();
                for (try it.iterate(p[0].?)) |x| {
                    const pair = try it.a.alloc(Val, 2);
                    pair[0] = .{ .int = i };
                    pair[1] = x;
                    try l.append(it.a, .{ .tuple = pair });
                    i += 1;
                }
                return .{ .list = l };
            },
            .zip => {
                try it.noKw(name, kw);
                const seqs = try it.a.alloc([]const Val, args.len);
                var n: usize = if (args.len == 0) 0 else std.math.maxInt(usize);
                for (args, 0..) |x, i| {
                    seqs[i] = try it.iterate(x);
                    n = @min(n, seqs[i].len);
                }
                const l = try it.newList();
                for (0..n) |i| {
                    const t = try it.a.alloc(Val, args.len);
                    for (seqs, 0..) |s, j| t[j] = s[i];
                    try l.append(it.a, .{ .tuple = t });
                }
                return .{ .list = l };
            },
            .round => {
                const p = try it.bind(name, args, kw, &.{ "number", "ndigits" }, 1);
                const x = p[0].?;
                const nd: ?i64 = if (p[1]) |d| (if (d == .none) null else try it.intArg(d)) else null;
                switch (x) {
                    .int, .boolean => {
                        const i = numOf(x).?.i;
                        const d = nd orelse return .{ .int = i };
                        if (d >= 0) return .{ .int = i };
                        if (d < -18) return .{ .int = 0 };
                        const m = std.math.powi(i64, 10, @intCast(-d)) catch return .{ .int = 0 };
                        const r = roundHalfEven(@as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(m)));
                        return .{ .int = @as(i64, @intFromFloat(r)) * m };
                    },
                    .float => |f| {
                        if (nd) |d| {
                            if (!std.math.isFinite(f)) return x;
                            const m = std.math.pow(f64, 10, @floatFromInt(std.math.clamp(d, -308, 308)));
                            return .{ .float = roundHalfEven(f * m) / m };
                        }
                        if (std.math.isNan(f)) return it.fail("cannot convert float NaN to integer", .{});
                        if (std.math.isInf(f)) return it.fail("cannot convert float infinity to integer", .{});
                        const r = roundHalfEven(f);
                        if (@abs(r) >= 9.2e18) return it.overflow();
                        return .{ .int = @intFromFloat(r) };
                    },
                    else => return it.fail("type {s} doesn't define __round__ method", .{typeName(x)}),
                }
            },
            .chr => {
                const p = try it.bind(name, args, kw, &.{"i"}, 1);
                const i = try it.intArg(p[0].?);
                if (i < 0 or i > 0x10FFFF) return it.fail("chr() arg not in range(0x110000)", .{});
                var out: std.ArrayList(u8) = .empty;
                try appendCp(it.a, &out, @intCast(i));
                return .{ .str = out.items };
            },
            .ord => {
                const p = try it.bind(name, args, kw, &.{"c"}, 1);
                const s = try it.expectStr(p[0].?, "ord() argument");
                const n = cpLen(s);
                if (n != 1) return it.fail("ord() expected a character, but string of length {d} found", .{n});
                return .{ .int = unicode.decode(s, 0).cp };
            },
            .hex, .oct, .bin => {
                const p = try it.bind(name, args, kw, &.{"number"}, 1);
                const i = try it.intArg(p[0].?);
                const mag: u64 = @abs(i);
                const sign = if (i < 0) "-" else "";
                return .{ .str = switch (b) {
                    .hex => try std.fmt.allocPrint(it.a, "{s}0x{x}", .{ sign, mag }),
                    .oct => try std.fmt.allocPrint(it.a, "{s}0o{o}", .{ sign, mag }),
                    else => try std.fmt.allocPrint(it.a, "{s}0b{b}", .{ sign, mag }),
                } };
            },
            .isinstance => {
                const p = try it.bind(name, args, kw, &.{ "obj", "class_or_tuple" }, 2);
                const cls = p[1].?;
                const classes: []const Val = if (cls == .tuple) cls.tuple else &.{cls};
                for (classes) |c| {
                    if (c != .builtin or !isTypeBuiltin(c.builtin))
                        return it.fail("isinstance() arg 2 must be a type, a tuple of types, or a union", .{});
                    const x = p[0].?;
                    const match = switch (c.builtin) {
                        .str => x == .str,
                        .int => x == .int or x == .boolean,
                        .float => x == .float,
                        .bool => x == .boolean,
                        .list => x == .list,
                        .tuple => x == .tuple,
                        .dict => x == .dict,
                        else => false,
                    };
                    if (match) return .{ .boolean = true };
                }
                return .{ .boolean = false };
            },
            .type => {
                const p = try it.bind(name, args, kw, &.{"object"}, 1);
                return switch (p[0].?) {
                    .str => .{ .builtin = .str },
                    .int => .{ .builtin = .int },
                    .float => .{ .builtin = .float },
                    .boolean => .{ .builtin = .bool },
                    .list => .{ .builtin = .list },
                    .tuple => .{ .builtin = .tuple },
                    .dict => .{ .builtin = .dict },
                    else => |x| .{ .str = try std.fmt.allocPrint(it.a, "<class '{s}'>", .{typeName(x)}) },
                };
            },
            .getattr, .hasattr => {
                try it.noKw(name, kw);
                if (args.len < 2 or args.len > 3 or (b == .hasattr and args.len != 2))
                    return it.fail("{s} expected {s} arguments, got {d}", .{ name, if (b == .hasattr) "2" else "2 or 3", args.len });
                const attr = try it.expectStr(args[1], "attribute name");
                const v = it.getAttr(args[0], attr) catch |e| {
                    if (e != error.Py) return e;
                    if (b == .hasattr) return .{ .boolean = false };
                    if (args.len == 3) return args[2];
                    return e;
                };
                return if (b == .hasattr) .{ .boolean = true } else v;
            },
            .setattr => {
                const p = try it.bind(name, args, kw, &.{ "obj", "name", "value" }, 3);
                try it.setAttr(p[0].?, try it.expectStr(p[1].?, "attribute name"), p[2].?);
                return .none;
            },
            .callable => {
                const p = try it.bind(name, args, kw, &.{"obj"}, 1);
                return .{ .boolean = p[0].? == .builtin or p[0].? == .method };
            },
            .map => {
                try it.noKw(name, kw);
                if (args.len < 2) return it.fail("map() must have at least two arguments.", .{});
                const seqs = try it.a.alloc([]const Val, args.len - 1);
                var n: usize = std.math.maxInt(usize);
                for (args[1..], 0..) |x, i| {
                    seqs[i] = try it.iterate(x);
                    n = @min(n, seqs[i].len);
                }
                const l = try it.newList();
                for (0..n) |i| {
                    const call_args = try it.a.alloc(Val, seqs.len);
                    for (seqs, 0..) |s, j| call_args[j] = s[i];
                    try l.append(it.a, try it.call(args[0], call_args, &.{}));
                }
                return .{ .list = l };
            },
            .filter => {
                try it.noKw(name, kw);
                if (args.len != 2) return it.fail("filter expected 2 arguments, got {d}", .{args.len});
                const l = try it.newList();
                for (try it.iterate(args[1])) |x| {
                    const keep = if (args[0] == .none) truthy(x) else truthy(try it.call(args[0], &.{x}, &.{}));
                    if (keep) try l.append(it.a, x);
                }
                return .{ .list = l };
            },
            .format => {
                const p = try it.bind(name, args, kw, &.{ "value", "format_spec" }, 1);
                const spec = if (p[1]) |s| try it.expectStr(s, "format_spec") else "";
                return .{ .str = try it.formatSpec(p[0].?, spec) };
            },
            .divmod => {
                try it.noKw(name, kw);
                if (args.len != 2) return it.fail("divmod expected 2 arguments, got {d}", .{args.len});
                const t = try it.a.alloc(Val, 2);
                t[0] = try it.binop(.floordiv, args[0], args[1]);
                t[1] = try it.binop(.mod, args[0], args[1]);
                return .{ .tuple = t };
            },
            .pow => {
                const p = try it.bind(name, args, kw, &.{ "base", "exp", "mod" }, 2);
                if (p[2]) |m| if (m != .none) {
                    var base = try it.intArg(p[0].?);
                    var e = try it.intArg(p[1].?);
                    const md = try it.intArg(m);
                    if (md == 0) return it.fail("pow() 3rd argument cannot be 0", .{});
                    if (e < 0) return it.fail("pow() 2nd argument cannot be negative when 3rd argument specified", .{});
                    var r: i128 = 1;
                    var bb: i128 = @mod(@as(i128, base), md);
                    while (e > 0) : (e >>= 1) {
                        if (e & 1 == 1) r = @mod(r * bb, md);
                        bb = @mod(bb * bb, md);
                    }
                    base = @intCast(r);
                    return .{ .int = base };
                };
                return it.binop(.pow, p[0].?, p[1].?);
            },
        }
    }

    fn dictUpdate(it: *Interp, d: *Dict, src: Val) E!void {
        switch (src) {
            .dict => |s| for (s.keys.items, s.vals.items) |k, v| try it.dictPut(d, k, v),
            .obj => |o| if (o == .environ) {
                for (it.fm.env.keys(), it.fm.env.values()) |k, v|
                    try it.dictPut(d, .{ .str = try it.a.dupe(u8, k) }, .{ .str = try it.a.dupe(u8, v) });
            } else return it.fail("'{s}' object is not iterable", .{typeName(src)}),
            else => for (try it.iterate(src), 0..) |pair, i| {
                const kv = it.iterate(pair) catch return it.fail("cannot convert dictionary update sequence element #{d} to a sequence", .{i});
                if (kv.len != 2) return it.fail("dictionary update sequence element #{d} has length {d}; 2 is required", .{ i, kv.len });
                try it.dictPut(d, kv[0], kv[1]);
            },
        }
    }

    fn sortVals(it: *Interp, items: []Val, key: ?Val, reverse: bool) E!void {
        const keys = try it.a.alloc(Val, items.len);
        for (items, 0..) |x, i| keys[i] = if (key) |k| (if (k == .none) x else try it.call(k, &.{x}, &.{})) else x;
        const idx = try it.a.alloc(usize, items.len);
        for (idx, 0..) |*p, i| p.* = i;
        var ctx: SortCtx = .{ .it = it, .keys = keys, .reverse = reverse };
        std.mem.sort(usize, idx, &ctx, SortCtx.less);
        if (ctx.failed) return error.Py;
        const tmp = try it.a.dupe(Val, items);
        for (idx, 0..) |j, i| items[i] = tmp[j];
    }

    const SortCtx = struct {
        it: *Interp,
        keys: []const Val,
        reverse: bool,
        failed: bool = false,

        fn less(c: *SortCtx, x: usize, y: usize) bool {
            if (c.failed) return false;
            const o = c.it.order(c.keys[x], c.keys[y], "<") catch {
                c.failed = true;
                return false;
            };
            return if (c.reverse) o == .gt else o == .lt;
        }
    };

    fn callMethod(it: *Interp, self: Val, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        switch (self) {
            .str => |s| return it.strMethod(s, name, args, kw),
            .list => |l| return it.listMethod(l, name, args, kw),
            .tuple => |t| {
                const items = t;
                return it.seqCountIndex(items, name, args, kw);
            },
            .dict => |d| return it.dictMethod(d, name, args, kw),
            .float => |f| if (eql(u8, name, "is_integer")) return .{ .boolean = std.math.isFinite(f) and f == @floor(f) },
            .builtin => |b| {
                // an unbound method (str.lower): the receiver is the first argument
                if (args.len == 0) return it.fail("unbound method {s}.{s}() needs an argument", .{ @tagName(b), name });
                const recv = args[0];
                const ok = switch (b) {
                    .str => recv == .str,
                    .list => recv == .list,
                    .dict => recv == .dict,
                    else => false,
                };
                if (!ok) return it.fail("descriptor '{s}' for '{s}' objects doesn't apply to a '{s}' object", .{ name, @tagName(b), typeName(recv) });
                return it.callMethod(recv, name, args[1..], kw);
            },
            .obj => |o| return it.objMethod(o, name, args, kw),
            else => {},
        }
        return it.fail("'{s}' object has no attribute '{s}'", .{ typeName(self), name });
    }

    fn seqCountIndex(it: *Interp, items: []const Val, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        if (eql(u8, name, "count")) {
            const p = try it.bind(name, args, kw, &.{"value"}, 1);
            var n: i64 = 0;
            for (items) |x| {
                if (valEql(x, p[0].?)) n += 1;
            }
            return .{ .int = n };
        }
        if (eql(u8, name, "index")) {
            const p = try it.bind(name, args, kw, &.{ "value", "start", "stop" }, 1);
            const r = try it.sliceRange(items.len, .{ p[1], p[2], null });
            var i = r.start;
            while (i < r.stop) : (i += 1) {
                if (valEql(items[@intCast(i)], p[0].?)) return .{ .int = i };
            }
            return it.fail("{s} is not in list", .{try it.repr(p[0].?)});
        }
        return it.fail("'tuple' object has no attribute '{s}'", .{name});
    }

    fn listMethod(it: *Interp, l: *List, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        const m = std.meta.stringToEnum(ListM, name) orelse return it.fail("'list' object has no attribute '{s}'", .{name});
        switch (m) {
            .append => {
                const p = try it.bind(name, args, kw, &.{"object"}, 1);
                if (l.items.len >= max_len) return it.fail("the list is too long", .{});
                try l.append(it.a, p[0].?);
            },
            .extend => {
                const p = try it.bind(name, args, kw, &.{"iterable"}, 1);
                try l.appendSlice(it.a, try it.iterate(p[0].?));
            },
            .insert => {
                const p = try it.bind(name, args, kw, &.{ "index", "object" }, 2);
                const n: i64 = @intCast(l.items.len);
                var i = try it.intArg(p[0].?);
                if (i < 0) i = @max(0, i + n);
                try l.insert(it.a, @intCast(@min(i, n)), p[1].?);
            },
            .pop => {
                const p = try it.bind(name, args, kw, &.{"index"}, 0);
                if (l.items.len == 0) return it.fail("pop from empty list", .{});
                const i = if (p[0]) |x| try it.seqIndex(x, l.items.len, "pop") else l.items.len - 1;
                return l.orderedRemove(i);
            },
            .remove => {
                const p = try it.bind(name, args, kw, &.{"value"}, 1);
                for (l.items, 0..) |x, i| if (valEql(x, p[0].?)) {
                    _ = l.orderedRemove(i);
                    return .none;
                };
                return it.fail("list.remove(x): x not in list", .{});
            },
            .clear => l.clearRetainingCapacity(),
            .copy => {
                const nl = try it.newList();
                try nl.appendSlice(it.a, l.items);
                return .{ .list = nl };
            },
            .reverse => std.mem.reverse(Val, l.items),
            .sort => {
                if (args.len > 0) return it.fail("sort() takes no positional arguments", .{});
                const p = try it.bind(name, &.{}, kw, &.{ "key", "reverse" }, 0);
                try it.sortVals(l.items, p[0], if (p[1]) |r| truthy(r) else false);
            },
            .count, .index => return it.seqCountIndex(l.items, name, args, kw),
        }
        return .none;
    }

    fn dictMethod(it: *Interp, d: *Dict, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        const m = std.meta.stringToEnum(DictM, name) orelse return it.fail("'dict' object has no attribute '{s}'", .{name});
        switch (m) {
            .get => {
                const p = try it.bind(name, args, kw, &.{ "key", "default" }, 1);
                try it.checkHashable(p[0].?);
                if (d.find(p[0].?)) |i| return d.vals.items[i];
                return p[1] orelse .none;
            },
            .keys, .values => {
                try it.noKw(name, kw);
                const l = try it.newList();
                try l.appendSlice(it.a, if (m == .keys) d.keys.items else d.vals.items);
                return .{ .list = l };
            },
            .items => {
                const l = try it.newList();
                for (d.keys.items, d.vals.items) |k, v| {
                    const t = try it.a.alloc(Val, 2);
                    t[0] = k;
                    t[1] = v;
                    try l.append(it.a, .{ .tuple = t });
                }
                return .{ .list = l };
            },
            .pop => {
                const p = try it.bind(name, args, kw, &.{ "key", "default" }, 1);
                try it.checkHashable(p[0].?);
                const i = d.find(p[0].?) orelse return p[1] orelse it.fail("{s}", .{try it.repr(p[0].?)});
                _ = d.keys.orderedRemove(i);
                return d.vals.orderedRemove(i);
            },
            .popitem => {
                if (d.keys.items.len == 0) return it.fail("'popitem(): dictionary is empty'", .{});
                const t = try it.a.alloc(Val, 2);
                t[0] = d.keys.pop().?;
                t[1] = d.vals.pop().?;
                return .{ .tuple = t };
            },
            .setdefault => {
                const p = try it.bind(name, args, kw, &.{ "key", "default" }, 1);
                try it.checkHashable(p[0].?);
                if (d.find(p[0].?)) |i| return d.vals.items[i];
                try it.dictPut(d, p[0].?, p[1] orelse .none);
                return p[1] orelse .none;
            },
            .update => {
                if (args.len > 1) return it.fail("update expected at most 1 argument, got {d}", .{args.len});
                if (args.len == 1) try it.dictUpdate(d, args[0]);
                for (kw) |p| try it.dictPut(d, .{ .str = p.key }, p.val);
            },
            .clear => {
                d.keys.clearRetainingCapacity();
                d.vals.clearRetainingCapacity();
            },
            .copy => {
                const nd = try it.newDict();
                try nd.keys.appendSlice(it.a, d.keys.items);
                try nd.vals.appendSlice(it.a, d.vals.items);
                return .{ .dict = nd };
            },
        }
        return .none;
    }

    // ---- objects ----

    fn objMethod(it: *Interp, o: Obj, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        const fm = it.fm;
        switch (o) {
            .fm => return it.fmMethod(name, args, kw),
            .ui => if (std.meta.stringToEnum(UiM, name)) |m| {
                try it.bindNone(name, args, kw);
                return it.callAction(switch (m) {
                    .redraw, .redraw_window => "redraw_window",
                    .close_pager => "pager_close",
                    .open_taskview => "taskview_open",
                    .close_taskview => "taskview_close",
                }, &.{}, &.{});
            },
            .console => return it.consoleMethod(name, args, kw),
            .taskview => {
                if (eql(u8, name, "task_move")) {
                    const p = try it.bind(name, args, kw, &.{ "to", "i" }, 1);
                    const to = std.math.clamp(try it.intArg(p[0].?), -1, std.math.maxInt(i32));
                    const i = try it.taskIndex(p[1]);
                    if (i) |idx| fm.runner.move(idx, @intCast(to));
                    return .none;
                }
                if (eql(u8, name, "task_remove")) {
                    const p = try it.bind(name, args, kw, &.{"i"}, 0);
                    if (try it.taskIndex(p[0])) |idx| fm.runner.remove(idx);
                    return .none;
                }
            },
            .pager => if (eql(u8, name, "move")) return it.callAction("pager_move", args, kw),
            .settings => {
                if (eql(u8, name, "get")) {
                    const p = try it.bind(name, args, kw, &.{ "name", "path" }, 1);
                    const n = try it.expectStr(p[0].?, "name");
                    if (config.fieldIndex(n) == null) return it.fail("No such setting: {s}!", .{n});
                    return it.settingValue(n);
                }
                if (eql(u8, name, "set")) {
                    const p = try it.bind(name, args, kw, &.{ "name", "value", "path", "tags" }, 2);
                    const path: ?[]const u8 = if (p[2]) |x| (if (x == .none) null else try it.expectStr(x, "path")) else null;
                    const tags: ?[]const u8 = if (p[3]) |x| (if (x == .none) null else try it.joinStrs(try it.iterate(x), "")) else null;
                    try it.setSetting(try it.expectStr(p[0].?, "name"), p[1].?, path, tags);
                    return .none;
                }
            },
            .os => return it.osMethod(name, args, kw),
            .os_path => return it.pathMethod(name, args, kw),
            .environ => return it.envMethod(name, args, kw),
            .tab => |id| if (eql(u8, name, "enter_dir")) {
                const p = try it.bind(name, args, kw, &.{ "path", "history" }, 1);
                const t = fm.tabs.get(id) orelse return it.fail("the tab {d} was closed", .{id});
                const path = try it.expectStr(p[0].?, "path");
                return .{ .boolean = fm.tabEnterDir(t, path, if (p[1]) |h| truthy(h) else true) };
            },
            .file => |f| if (eql(u8, name, "get_selection")) {
                try it.bindNone(name, args, kw);
                const l = try it.newList();
                const d = fm.findDir(f.path) orelse return .{ .list = l };
                const sel = try d.selection(it.a);
                for (sel) |e| try l.append(it.a, try it.entryVal(d, e));
                return .{ .list = l };
            },
            else => {},
        }
        return it.fail("'{s}' object has no attribute '{s}'", .{ typeName(.{ .obj = o }), name });
    }

    fn bindNone(it: *Interp, name: []const u8, args: []const Val, kw: []const KV) E!void {
        try it.noKw(name, kw);
        if (args.len > 0) return it.fail("{s}() takes no arguments ({d} given)", .{ name, args.len });
    }

    fn taskIndex(it: *Interp, v: ?Val) E!?usize {
        const n = it.fm.runner.count();
        var i: i64 = @intCast(it.fm.ui.taskview_pointer);
        if (v) |x| if (x != .none) {
            i = try it.intArg(x);
        };
        if (i < 0) i += @intCast(n);
        if (i < 0 or i >= n) return null;
        return @intCast(i);
    }

    fn fmMethod(it: *Interp, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        const fm = it.fm;
        if (std.meta.stringToEnum(FmM, name)) |m| switch (m) {
            .confpath, .datapath, .cachepath => {
                try it.noKw(name, kw);
                var path: []const u8 = switch (m) {
                    .confpath => fm.confdir,
                    .datapath => fm.datadir,
                    else => fm.cachedir,
                };
                for (args) |x| path = try pypath.join(it.a, path, try it.expectStr(x, "path"));
                return .{ .str = path };
            },
            .get_directory => {
                const p = try it.bind(name, args, kw, &.{"path"}, 1);
                return it.pathVal(try it.absPath(try it.expectStr(p[0].?, "path")));
            },
        };
        return it.callAction(name, args, kw);
    }

    /// Calls an FM action (ranger's Actions method) with Python arguments.
    fn callAction(it: *Interp, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        const f = commands.actionByName(name) orelse return it.fail("'FM' object has no attribute '{s}'", .{name});
        var pos: std.ArrayList(commands.Value) = .empty;
        var kws: std.ArrayList(commands.Value.KV) = .empty;
        var narg: ?i64 = null;
        for (args) |x| try pos.append(it.a, try it.toValue(x));
        for (kw) |p| {
            if (eql(u8, p.key, "narg")) {
                narg = switch (p.val) {
                    .none => null,
                    .int => |i| i,
                    .boolean => |b| @intFromBool(b),
                    else => return it.fail("narg must be an integer, not {s}", .{typeName(p.val)}),
                };
                continue;
            }
            try kws.append(it.a, .{ .key = p.key, .val = try it.toValue(p.val) });
        }
        const fa: commands.FArgs = .{ .pos = pos.items, .kw = kws.items, .narg = narg, .a = it.a };
        f(it.fm, &fa) catch |e| switch (e) {
            error.Reported => return error.Reported,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                commands.reportError(it.fm, e);
                return error.Reported;
            },
        };
        return .none;
    }

    fn toValue(it: *Interp, v: Val) E!commands.Value {
        return switch (v) {
            .none => .none,
            .boolean => |b| .{ .boolean = b },
            .int => |i| .{ .int = i },
            .float => |f| .{ .float = f },
            .str => |s| .{ .str = s },
            .list => |l| .{ .list = try it.toValues(l.items) },
            .tuple => |t| .{ .list = try it.toValues(t) },
            .dict => |d| blk: {
                var kvs: std.ArrayList(commands.Value.KV) = .empty;
                for (d.keys.items, d.vals.items) |k, x| try kvs.append(it.a, .{ .key = try it.toStr(k), .val = try it.toValue(x) });
                break :blk .{ .dict = kvs.items };
            },
            .obj => |o| switch (o) {
                .file => |f| .{ .str = f.path },
                .tab => |id| .{ .int = id },
                else => .{ .str = try it.repr(v) },
            },
            else => .{ .str = try it.repr(v) },
        };
    }

    fn toValues(it: *Interp, items: []const Val) E![]const commands.Value {
        const out = try it.a.alloc(commands.Value, items.len);
        for (items, 0..) |x, i| out[i] = try it.toValue(x);
        return out;
    }

    fn consoleMethod(it: *Interp, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        const fm = it.fm;
        const con = &fm.console;
        const m = std.meta.stringToEnum(ConsoleM, name) orelse return it.fail("'Console' object has no attribute '{s}'", .{name});
        switch (m) {
            .history_move => {
                const p = try it.bind(name, args, kw, &.{"n"}, 1);
                con.historyMove(@intCast(std.math.clamp(try it.intArg(p[0].?), -1_000_000, 1_000_000)));
            },
            .move, .move_word => {
                if (args.len > 0) return it.fail("{s}() takes 1 positional argument but {d} were given", .{ name, args.len + 1 });
                var d: Direction = .{};
                for (kw) |p| d.setKeyword(p.key, try it.toStr(p.val));
                if (!d.hasLeft() and !d.hasRight()) return .none;
                const r: isize = @intFromFloat(std.math.clamp(d.right(), -1e9, 1e9));
                if (m == .move) {
                    con.moveChars(r, d.absolute());
                } else {
                    con.moveWord(r);
                    commands.onLineChange(fm);
                }
            },
            .delete => {
                const p = try it.bind(name, args, kw, &.{"mod"}, 1);
                const mod: i32 = @intCast(std.math.clamp(try it.intArg(p[0].?), -1_000_000, 1_000_000));
                if (con.delete(mod)) {
                    closeConsole(fm, false);
                } else commands.onLineChange(fm);
            },
            .delete_word => {
                const p = try it.bind(name, args, kw, &.{"backward"}, 0);
                con.deleteWord(if (p[0]) |b| truthy(b) else true);
                commands.onLineChange(fm);
            },
            .delete_rest => {
                const p = try it.bind(name, args, kw, &.{"direction"}, 1);
                con.deleteRest(if (try it.intArg(p[0].?) > 0) 1 else -1);
                commands.onLineChange(fm);
            },
            .paste => {
                try it.bindNone(name, args, kw);
                con.paste();
                commands.onLineChange(fm);
            },
            .transpose_chars, .transpose_words => {
                try it.bindNone(name, args, kw);
                if (m == .transpose_chars) con.transposeChars() else con.transposeWords();
                commands.onLineChange(fm);
            },
            .tab => {
                const p = try it.bind(name, args, kw, &.{"tabnum"}, 0);
                const n = if (p[0]) |x| try it.intArg(x) else 1;
                commands.consoleTab(fm, @intCast(std.math.clamp(n, -1_000_000, 1_000_000)));
            },
            .close => {
                const p = try it.bind(name, args, kw, &.{"trigger_cancel_function"}, 0);
                closeConsole(fm, if (p[0]) |x| truthy(x) else true);
            },
            .execute => {
                _ = try it.bind(name, args, kw, &.{"cmd"}, 0);
                commands.consoleExecute(fm);
            },
            .on_line_change => {
                try it.bindNone(name, args, kw);
                commands.onLineChange(fm);
            },
            .open => return it.callAction("open_console", args, kw),
        }
        return .none;
    }

    fn osMethod(it: *Interp, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        const fm = it.fm;
        const m = std.meta.stringToEnum(OsM, name) orelse return it.fail("module 'os' has no attribute '{s}'", .{name});
        switch (m) {
            .getenv => {
                const p = try it.bind(name, args, kw, &.{ "key", "default" }, 1);
                const key = try it.expectStr(p[0].?, "key");
                if (envKeyOk(key)) if (fm.env.get(key)) |v| return .{ .str = try it.a.dupe(u8, v) };
                return p[1] orelse .none;
            },
            .putenv => {
                const p = try it.bind(name, args, kw, &.{ "key", "value" }, 2);
                try it.envPut(try it.expectStr(p[0].?, "key"), try it.expectStr(p[1].?, "value"));
            },
            .unsetenv => {
                const p = try it.bind(name, args, kw, &.{"key"}, 1);
                const key = try it.expectStr(p[0].?, "key");
                if (envKeyOk(key)) _ = fm.env.orderedRemove(key);
            },
            .getcwd => {
                try it.bindNone(name, args, kw);
                return .{ .str = try it.a.dupe(u8, it.cwd()) };
            },
            .listdir => {
                const p = try it.bind(name, args, kw, &.{"path"}, 0);
                const path = try it.absPath(if (p[0]) |x| try it.expectStr(x, "path") else ".");
                const dfd = sys.openDir(path) catch |e| return it.osError(e, path);
                defer sys.close(dfd);
                var dir = sys.DirIter.init(dfd);
                const l = try it.newList();
                while (dir.next() catch |e| return it.osError(e, path)) |ent| {
                    try l.append(it.a, .{ .str = try it.a.dupe(u8, ent.name) });
                }
                return .{ .list = l };
            },
            .getpid => return .{ .int = std.os.linux.getpid() },
            .getuid => return .{ .int = std.os.linux.getuid() },
            .getgid => return .{ .int = std.os.linux.getgid() },
            .readlink => {
                const p = try it.bind(name, args, kw, &.{"path"}, 1);
                const path = try it.expectStr(p[0].?, "path");
                var buf: [sys.PATH_MAX]u8 = undefined;
                const r = sys.readlink(try it.absPath(path), &buf) catch |e| return it.osError(e, path);
                return .{ .str = try it.a.dupe(u8, r) };
            },
            .stat, .lstat => {
                const p = try it.bind(name, args, kw, &.{"path"}, 1);
                const path = try it.expectStr(p[0].?, "path");
                const abs = try it.absPath(path);
                const st = (if (m == .stat) sys.stat(abs) else sys.lstat(abs)) catch |e| return it.osError(e, path);
                const f = try it.a.create(FileInfo);
                f.* = .{ .path = abs, .rel = pypath.basename(abs), .st = st, .is_dir = st.isDir(), .size = st.size };
                return .{ .obj = .{ .stat = f } };
            },
        }
        return .none;
    }

    fn osError(it: *Interp, e: anyerror, path: []const u8) E {
        return it.fail("{s}: {s}", .{ sys.describe(e), pyRepr(it.a, path) catch path });
    }

    fn pathMethod(it: *Interp, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        const fm = it.fm;
        const m = std.meta.stringToEnum(PathM, name) orelse return it.fail("module 'posixpath' has no attribute '{s}'", .{name});
        if (m == .join) {
            try it.noKw(name, kw);
            if (args.len == 0) return it.fail("join() missing 1 required positional argument: 'a'", .{});
            var r = try it.expectStr(args[0], "join() argument");
            for (args[1..]) |x| r = try pypath.join(it.a, r, try it.expectStr(x, "join() argument"));
            return .{ .str = r };
        }
        if (m == .relpath) {
            const p = try it.bind(name, args, kw, &.{ "path", "start" }, 1);
            const path = try it.expectStr(p[0].?, "path");
            if (path.len == 0) return it.fail("no path specified", .{});
            const start = if (p[1]) |s| (if (s == .none) it.cwd() else try it.expectStr(s, "start")) else it.cwd();
            return .{ .str = try pypath.relpath(it.a, it.cwd(), path, start) };
        }
        const p = try it.bind(name, args, kw, &.{"path"}, 1);
        const s = try it.expectStr(p[0].?, "path");
        switch (m) {
            .expanduser => {
                if (s.len == 0 or s[0] != '~') return .{ .str = s };
                const end = std.mem.findScalar(u8, s, '/') orelse s.len;
                if (end == 1) return .{ .str = try util.expandTilde(it.a, s, fm.home) };
                const home = fm.users.homeOf(s[1..end]) orelse return .{ .str = s };
                return .{ .str = try std.mem.concat(it.a, u8, &.{ home, s[end..] }) };
            },
            .expandvars => return .{ .str = try builtins.expandVars(fm, it.a, s) },
            .dirname => return .{ .str = pypath.dirname(s) },
            .basename => return .{ .str = pypath.basename(s) },
            .isabs => return .{ .boolean = pypath.isabs(s) },
            .abspath => return .{ .str = try it.absPath(s) },
            .normpath => return .{ .str = try pypath.normpath(it.a, s) },
            .realpath => {
                const abs = try it.absPath(s);
                var buf: [sys.PATH_MAX]u8 = undefined;
                const r = sys.realpath(abs, &buf) catch return .{ .str = try pypath.normpath(it.a, abs) };
                return .{ .str = try it.a.dupe(u8, r) };
            },
            .split => {
                const sp = pypath.split(s);
                const t = try it.a.alloc(Val, 2);
                t[0] = .{ .str = sp.head };
                t[1] = .{ .str = sp.tail };
                return .{ .tuple = t };
            },
            .splitext => {
                const ext = util.splitExt(s);
                const t = try it.a.alloc(Val, 2);
                t[0] = .{ .str = s[0 .. s.len - ext.len] };
                t[1] = .{ .str = ext };
                return .{ .tuple = t };
            },
            .exists, .lexists, .isdir, .isfile, .islink => {
                if (s.len == 0) return .{ .boolean = false };
                const abs = try it.absPath(s);
                return .{ .boolean = switch (m) {
                    .exists => sys.exists(abs),
                    .isdir => sys.isDir(abs),
                    .isfile => sys.isFile(abs),
                    .lexists => if (sys.lstat(abs)) |_| true else |_| false,
                    else => if (sys.lstat(abs)) |st| st.fmt() == sys.S_IFLNK else |_| false,
                } };
            },
            .getsize, .getmtime => {
                const st = sys.stat(try it.absPath(s)) catch |e| return it.osError(e, s);
                if (m == .getsize) return .{ .int = @intCast(@min(st.size, std.math.maxInt(i64))) };
                return .{ .float = @as(f64, @floatFromInt(st.mtime)) + @as(f64, @floatFromInt(st.mtime_nsec)) / 1e9 };
            },
            .join, .relpath => unreachable,
        }
    }

    fn envMethod(it: *Interp, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        const env = it.fm.env;
        const m = std.meta.stringToEnum(EnvM, name) orelse return it.fail("'_Environ' object has no attribute '{s}'", .{name});
        switch (m) {
            .get, .pop, .setdefault => {
                const p = try it.bind(name, args, kw, &.{ "key", "default" }, 1);
                const key = try it.expectStr(p[0].?, "key");
                const cur: ?[]const u8 = if (envKeyOk(key)) env.get(key) else null;
                if (cur) |v| {
                    const val: Val = .{ .str = try it.a.dupe(u8, v) };
                    if (m == .pop) _ = env.orderedRemove(key);
                    return val;
                }
                if (m == .pop and p[1] == null) return it.fail("{s}", .{try it.repr(p[0].?)});
                if (m == .setdefault) {
                    const d = p[1] orelse return it.fail("str expected, not NoneType", .{});
                    try it.envPut(key, try it.expectStr(d, "value"));
                    return d;
                }
                return p[1] orelse .none;
            },
            .keys, .values, .items => {
                try it.bindNone(name, args, kw);
                const l = try it.newList();
                for (env.keys(), env.values()) |k, v| {
                    const ks: Val = .{ .str = try it.a.dupe(u8, k) };
                    const vs: Val = .{ .str = try it.a.dupe(u8, v) };
                    switch (m) {
                        .keys => try l.append(it.a, ks),
                        .values => try l.append(it.a, vs),
                        else => {
                            const t = try it.a.alloc(Val, 2);
                            t[0] = ks;
                            t[1] = vs;
                            try l.append(it.a, .{ .tuple = t });
                        },
                    }
                }
                return .{ .list = l };
            },
            .update => {
                if (args.len > 1) return it.fail("update expected at most 1 argument, got {d}", .{args.len});
                const d = try it.newDict();
                if (args.len == 1) try it.dictUpdate(d, args[0]);
                for (kw) |p| try it.dictPut(d, .{ .str = p.key }, p.val);
                for (d.keys.items, d.vals.items) |k, v| try it.envPut(try it.expectStr(k, "key"), try it.expectStr(v, "value"));
            },
        }
        return .none;
    }

    // ---- str methods ----

    fn strMethod(it: *Interp, s: []const u8, name: []const u8, args: []const Val, kw: []const KV) E!Val {
        const m = std.meta.stringToEnum(StrM, name) orelse return it.fail("'str' object has no attribute '{s}'", .{name});
        const a = it.a;
        switch (m) {
            .format => return .{ .str = try it.strFormat(s, args, kw) },
            .lower, .casefold => return .{ .str = try caseMap(a, s, .lower) },
            .upper => return .{ .str = try caseMap(a, s, .upper) },
            .swapcase => return .{ .str = try caseMap(a, s, .swap) },
            .capitalize, .title => {
                var out: std.ArrayList(u8) = .empty;
                var iter = unicode.Iterator{ .s = s };
                var first = true;
                var prev_cased = false;
                var b: [4]u8 = undefined;
                while (iter.next()) |cp| {
                    const up = if (m == .capitalize) first else !prev_cased;
                    const c = if (up) unicode.toUpper(cp) else unicode.toLower(cp);
                    try out.appendSlice(a, unicode.encode(c, &b));
                    first = false;
                    prev_cased = unicode.isUpper(cp) or unicode.isLower(cp) or (cp > 0x80 and isPyAlpha(cp));
                }
                return .{ .str = out.items };
            },
            .strip, .lstrip, .rstrip => {
                const p = try it.bind(name, args, kw, &.{"chars"}, 0);
                const chars: ?[]const u8 = if (p[0]) |c| (if (c == .none) null else try it.expectStr(c, "chars")) else null;
                return .{ .str = try stripStr(a, s, chars, m != .rstrip, m != .lstrip) };
            },
            .startswith, .endswith => {
                const p = try it.bind(name, args, kw, &.{ "prefix", "start", "end" }, 1);
                const sub = try it.strRange(s, p[1], p[2]);
                const cands: []const Val = if (p[0].? == .tuple) p[0].?.tuple else &.{p[0].?};
                for (cands) |c| {
                    const x = try it.expectStr(c, name);
                    if (if (m == .startswith) std.mem.startsWith(u8, sub, x) else std.mem.endsWith(u8, sub, x)) return .{ .boolean = true };
                }
                return .{ .boolean = false };
            },
            .replace => {
                const p = try it.bind(name, args, kw, &.{ "old", "new", "count" }, 2);
                const old = try it.expectStr(p[0].?, "replace() argument 1");
                const new = try it.expectStr(p[1].?, "replace() argument 2");
                var count: i64 = if (p[2]) |c| try it.intArg(c) else -1;
                var out: std.ArrayList(u8) = .empty;
                if (old.len == 0) {
                    const offs = try cpOffsets(a, s);
                    for (offs, 0..) |o, i| {
                        if (count != 0) {
                            try out.appendSlice(a, new);
                            count -= 1;
                        }
                        if (i + 1 < offs.len) try out.appendSlice(a, s[o..offs[i + 1]]);
                    }
                    return .{ .str = out.items };
                }
                var i: usize = 0;
                while (count != 0) : (count -= 1) {
                    const j = std.mem.findPos(u8, s, i, old) orelse break;
                    try out.appendSlice(a, s[i..j]);
                    try out.appendSlice(a, new);
                    i = j + old.len;
                    if (out.items.len > max_len) return it.fail("the string is too long", .{});
                }
                try out.appendSlice(a, s[i..]);
                return .{ .str = out.items };
            },
            .split, .rsplit => {
                const p = try it.bind(name, args, kw, &.{ "sep", "maxsplit" }, 0);
                const sep: ?[]const u8 = if (p[0]) |x| (if (x == .none) null else try it.expectStr(x, "sep")) else null;
                const maxsplit: i64 = if (p[1]) |x| try it.intArg(x) else -1;
                if (sep != null and sep.?.len == 0) return it.fail("empty separator", .{});
                const parts = try splitStr(a, s, sep, maxsplit, m == .rsplit);
                const l = try it.newList();
                for (parts) |x| try l.append(a, .{ .str = x });
                return .{ .list = l };
            },
            .splitlines => {
                const p = try it.bind(name, args, kw, &.{"keepends"}, 0);
                const keep = if (p[0]) |x| truthy(x) else false;
                const l = try it.newList();
                var i: usize = 0;
                var st: usize = 0;
                while (i < s.len) {
                    const c = s[i];
                    if (c == '\n' or c == '\r' or c == 0x0b or c == 0x0c or c == 0x1c or c == 0x1d or c == 0x1e) {
                        var e = i + 1;
                        if (c == '\r' and e < s.len and s[e] == '\n') e += 1;
                        try l.append(a, .{ .str = s[st..if (keep) e else i] });
                        i = e;
                        st = e;
                    } else i += 1;
                }
                if (st < s.len) try l.append(a, .{ .str = s[st..] });
                return .{ .list = l };
            },
            .join => {
                const p = try it.bind(name, args, kw, &.{"iterable"}, 1);
                var out: std.ArrayList(u8) = .empty;
                for (try it.iterate(p[0].?), 0..) |x, i| {
                    if (x != .str) return it.fail("sequence item {d}: expected str instance, {s} found", .{ i, typeName(x) });
                    if (i > 0) try out.appendSlice(a, s);
                    try out.appendSlice(a, x.str);
                    if (out.items.len > max_len) return it.fail("the string is too long", .{});
                }
                return .{ .str = out.items };
            },
            .find, .rfind, .index, .rindex, .count => {
                const p = try it.bind(name, args, kw, &.{ "sub", "start", "end" }, 1);
                const sub = try it.expectStr(p[0].?, "substring");
                const offs = try cpOffsets(a, s);
                const r = try it.sliceRange(offs.len - 1, .{ p[1], p[2], null });
                if (r.stop < r.start) {
                    if (m == .count) return .{ .int = 0 };
                    if (m == .index or m == .rindex) return it.fail("substring not found", .{});
                    return .{ .int = -1 };
                }
                const b0 = offs[@intCast(r.start)];
                const region = s[b0..offs[@intCast(r.stop)]];
                if (m == .count) {
                    if (sub.len == 0) return .{ .int = @intCast(cpLen(region) + 1) };
                    return .{ .int = @intCast(std.mem.count(u8, region, sub)) };
                }
                const found = if (m == .find or m == .index) std.mem.find(u8, region, sub) else std.mem.findLast(u8, region, sub);
                const j = found orelse {
                    if (m == .index or m == .rindex) return it.fail("substring not found", .{});
                    return .{ .int = -1 };
                };
                return .{ .int = @intCast(cpLen(s[0 .. b0 + j])) };
            },
            .partition, .rpartition => {
                const p = try it.bind(name, args, kw, &.{"sep"}, 1);
                const sep = try it.expectStr(p[0].?, "sep");
                if (sep.len == 0) return it.fail("empty separator", .{});
                const t = try a.alloc(Val, 3);
                const found = if (m == .partition) std.mem.find(u8, s, sep) else std.mem.findLast(u8, s, sep);
                if (found) |j| {
                    t[0] = .{ .str = s[0..j] };
                    t[1] = .{ .str = sep };
                    t[2] = .{ .str = s[j + sep.len ..] };
                } else if (m == .partition) {
                    t[0] = .{ .str = s };
                    t[1] = .{ .str = "" };
                    t[2] = .{ .str = "" };
                } else {
                    t[0] = .{ .str = "" };
                    t[1] = .{ .str = "" };
                    t[2] = .{ .str = s };
                }
                return .{ .tuple = t };
            },
            .center, .ljust, .rjust => {
                const p = try it.bind(name, args, kw, &.{ "width", "fillchar" }, 1);
                const width = try it.intArg(p[0].?);
                const fill = if (p[1]) |f| try it.expectStr(f, "fillchar") else " ";
                if (cpLen(fill) != 1) return it.fail("The fill character must be exactly one character long", .{});
                const n: i64 = @intCast(cpLen(s));
                if (width <= n) return .{ .str = s };
                const pad: usize = @intCast(@min(width - n, max_len));
                const left: usize = switch (m) {
                    .ljust => 0,
                    .rjust => pad,
                    // CPython: left = pad/2 + (pad & width & 1)
                    else => pad / 2 + (pad & @as(usize, @intCast(width & 1)) & 1),
                };
                return .{ .str = try padStr(a, s, fill, left, pad - left) };
            },
            .zfill => {
                const p = try it.bind(name, args, kw, &.{"width"}, 1);
                const width = try it.intArg(p[0].?);
                const n: i64 = @intCast(cpLen(s));
                if (width <= n) return .{ .str = s };
                const pad: usize = @intCast(@min(width - n, max_len));
                const sign_len: usize = if (s.len > 0 and (s[0] == '+' or s[0] == '-')) 1 else 0;
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(a, s[0..sign_len]);
                try out.appendNTimes(a, '0', pad);
                try out.appendSlice(a, s[sign_len..]);
                return .{ .str = out.items };
            },
            .isdigit, .isdecimal, .isnumeric, .isalpha, .isalnum, .isspace, .isascii, .isidentifier => {
                try it.bindNone(name, args, kw);
                if (m == .isascii) return .{ .boolean = isAscii(s) };
                if (s.len == 0) return .{ .boolean = false };
                var iter = unicode.Iterator{ .s = s };
                var first = true;
                while (iter.next()) |cp| {
                    const ok = switch (m) {
                        .isdigit, .isdecimal, .isnumeric => isPyDigit(cp),
                        .isalpha => isPyAlpha(cp),
                        .isalnum => isPyAlpha(cp) or isPyDigit(cp),
                        .isspace => isPySpace(cp),
                        else => cp == '_' or isPyAlpha(cp) or (!first and isPyDigit(cp)),
                    };
                    if (!ok) return .{ .boolean = false };
                    first = false;
                }
                return .{ .boolean = true };
            },
            .islower, .isupper, .istitle => {
                try it.bindNone(name, args, kw);
                var cased = false;
                var prev_cased = false;
                var iter = unicode.Iterator{ .s = s };
                while (iter.next()) |cp| {
                    const up = unicode.isUpper(cp);
                    const low = unicode.isLower(cp);
                    switch (m) {
                        .islower => if (up) return .{ .boolean = false },
                        .isupper => if (low) return .{ .boolean = false },
                        else => {
                            if (up and prev_cased) return .{ .boolean = false };
                            if (low and !prev_cased) return .{ .boolean = false };
                        },
                    }
                    if (up or low) cased = true;
                    prev_cased = up or low;
                }
                return .{ .boolean = cased };
            },
            .removeprefix => {
                const p = try it.bind(name, args, kw, &.{"prefix"}, 1);
                const x = try it.expectStr(p[0].?, "prefix");
                return .{ .str = if (std.mem.startsWith(u8, s, x)) s[x.len..] else s };
            },
            .removesuffix => {
                const p = try it.bind(name, args, kw, &.{"suffix"}, 1);
                const x = try it.expectStr(p[0].?, "suffix");
                return .{ .str = if (x.len > 0 and std.mem.endsWith(u8, s, x)) s[0 .. s.len - x.len] else s };
            },
            .encode, .decode => return .{ .str = s },
        }
    }

    /// The part of `s` between Python start/end indices (code points).
    fn strRange(it: *Interp, s: []const u8, start: ?Val, end: ?Val) E![]const u8 {
        if (start == null and end == null) return s;
        const offs = try cpOffsets(it.a, s);
        const r = try it.sliceRange(offs.len - 1, .{ start, end, null });
        if (r.stop < r.start) return s[0..0];
        return s[offs[@intCast(r.start)]..offs[@intCast(r.stop)]];
    }

    // ---- formatting ----

    const Spec = struct {
        fill: []const u8 = " ",
        @"align": u8 = 0,
        sign: u8 = '-',
        alt: bool = false,
        zero: bool = false,
        width: usize = 0,
        group: u8 = 0,
        prec: ?usize = null,
        ty: u8 = 0,
    };

    fn parseSpec(it: *Interp, s: []const u8) E!Spec {
        var sp: Spec = .{};
        var i: usize = 0;
        if (s.len > 0) {
            const n: usize = @max(1, unicode.decode(s, 0).len);
            if (n < s.len and std.mem.findScalar(u8, "<>^=", s[n]) != null) {
                sp.fill = s[0..n];
                sp.@"align" = s[n];
                i = n + 1;
            } else if (std.mem.findScalar(u8, "<>^=", s[0]) != null) {
                sp.@"align" = s[0];
                i = 1;
            }
        }
        if (i < s.len and (s[i] == '+' or s[i] == '-' or s[i] == ' ')) {
            sp.sign = s[i];
            i += 1;
        }
        if (i < s.len and s[i] == 'z') i += 1;
        if (i < s.len and s[i] == '#') {
            sp.alt = true;
            i += 1;
        }
        if (i < s.len and s[i] == '0') {
            sp.zero = true;
            i += 1;
        }
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
            sp.width = @min(sp.width * 10 + (s[i] - '0'), max_len);
        }
        if (i < s.len and (s[i] == ',' or s[i] == '_')) {
            sp.group = s[i];
            i += 1;
        }
        if (i < s.len and s[i] == '.') {
            i += 1;
            const st = i;
            var p: usize = 0;
            while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) p = @min(p * 10 + (s[i] - '0'), 1000);
            if (i == st) return it.fail("Format specifier missing precision", .{});
            sp.prec = p;
        }
        if (i < s.len) {
            sp.ty = s[i];
            i += 1;
        }
        if (i != s.len) return it.fail("Invalid format specifier '{s}'", .{s});
        return sp;
    }

    /// format(v, spec) with Python's format specification mini-language.
    fn formatSpec(it: *Interp, v: Val, spec: []const u8) E![]const u8 {
        if (spec.len == 0) return it.toStr(v);
        const sp = try it.parseSpec(spec);
        const a = it.a;
        var body: []const u8 = undefined;
        var neg = false;
        var numeric = true;
        switch (v) {
            .str => |s| {
                if (sp.ty != 0 and sp.ty != 's') return it.fail("Unknown format code '{c}' for object of type 'str'", .{sp.ty});
                if (sp.@"align" == '=') return it.fail("'=' alignment not allowed in string format specifier", .{});
                numeric = false;
                body = if (sp.prec) |p| s[0..unicode.cpIndex(s, p)] else s;
            },
            .int, .boolean => {
                const i = numOf(v).?.i;
                switch (sp.ty) {
                    0, 'd', 'n' => {
                        if (v == .boolean and sp.ty == 0 and sp.prec == null) {
                            numeric = false;
                            body = try it.toStr(v);
                        } else {
                            neg = i < 0;
                            body = try groupDigits(a, try std.fmt.allocPrint(a, "{d}", .{@abs(i)}), sp.group);
                        }
                    },
                    'b', 'o', 'x', 'X' => {
                        neg = i < 0;
                        const mag: u64 = @abs(i);
                        const digits = switch (sp.ty) {
                            'b' => try std.fmt.allocPrint(a, "{b}", .{mag}),
                            'o' => try std.fmt.allocPrint(a, "{o}", .{mag}),
                            'x' => try std.fmt.allocPrint(a, "{x}", .{mag}),
                            else => try std.fmt.allocPrint(a, "{X}", .{mag}),
                        };
                        const prefix: []const u8 = if (!sp.alt) "" else switch (sp.ty) {
                            'b' => "0b",
                            'o' => "0o",
                            'x' => "0x",
                            else => "0X",
                        };
                        body = try std.mem.concat(a, u8, &.{ prefix, digits });
                    },
                    'c' => {
                        var out: std.ArrayList(u8) = .empty;
                        if (i < 0 or i > 0x10FFFF) return it.fail("%c arg not in range(0x110000)", .{});
                        try appendCp(a, &out, @intCast(i));
                        body = out.items;
                        numeric = false;
                    },
                    'e', 'E', 'f', 'F', 'g', 'G', '%' => {
                        const f: f64 = @floatFromInt(i);
                        neg = f < 0;
                        body = try fmtFloatAbs(a, f, sp.ty, sp.prec, sp.alt, sp.group);
                    },
                    else => return it.fail("Unknown format code '{c}' for object of type 'int'", .{sp.ty}),
                }
            },
            .float => |f| {
                neg = f < 0 or (f == 0 and std.math.signbit(f));
                switch (sp.ty) {
                    0 => body = if (sp.prec) |p|
                        try fmtFloatAbs(a, f, 'r', p, sp.alt, sp.group)
                    else
                        try groupFloat(a, try fmtFloatRepr(a, @abs(f)), sp.group),
                    'e', 'E', 'f', 'F', 'g', 'G', '%', 'n' => body = try fmtFloatAbs(a, f, if (sp.ty == 'n') 'g' else sp.ty, sp.prec, sp.alt, sp.group),
                    else => return it.fail("Unknown format code '{c}' for object of type 'float'", .{sp.ty}),
                }
            },
            else => return it.fail("unsupported format string passed to {s}.__format__", .{typeName(v)}),
        }
        const sign: []const u8 = if (!numeric) "" else if (neg) "-" else switch (sp.sign) {
            '+' => "+",
            ' ' => " ",
            else => "",
        };
        const total = cpLen(sign) + cpLen(body);
        if (sp.width <= total) return std.mem.concat(a, u8, &.{ sign, body });
        const pad = sp.width - total;
        var al = sp.@"align";
        var fill = sp.fill;
        if (al == 0) {
            if (sp.zero and numeric) {
                al = '=';
                fill = "0";
            } else al = if (numeric) '>' else '<';
        }
        var out: std.ArrayList(u8) = .empty;
        switch (al) {
            '<' => {
                try out.appendSlice(a, sign);
                try out.appendSlice(a, body);
                try appendFill(a, &out, fill, pad);
            },
            '^' => {
                try appendFill(a, &out, fill, pad / 2);
                try out.appendSlice(a, sign);
                try out.appendSlice(a, body);
                try appendFill(a, &out, fill, pad - pad / 2);
            },
            '=' => {
                try out.appendSlice(a, sign);
                try appendFill(a, &out, fill, pad);
                try out.appendSlice(a, body);
            },
            else => {
                try appendFill(a, &out, fill, pad);
                try out.appendSlice(a, sign);
                try out.appendSlice(a, body);
            },
        }
        return out.items;
    }

    /// str.format().
    fn strFormat(it: *Interp, f: []const u8, args: []const Val, kw: []const KV) E![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var auto_idx: usize = 0;
        var manual: ?bool = null;
        var i: usize = 0;
        while (i < f.len) {
            const c = f[i];
            if (c == '}') {
                if (i + 1 < f.len and f[i + 1] == '}') {
                    try out.append(it.a, '}');
                    i += 2;
                    continue;
                }
                return it.fail("Single '}}' encountered in format string", .{});
            }
            if (c != '{') {
                try out.append(it.a, c);
                i += 1;
                continue;
            }
            if (i + 1 < f.len and f[i + 1] == '{') {
                try out.append(it.a, '{');
                i += 2;
                continue;
            }
            var j = i + 1;
            var depth: usize = 1;
            while (j < f.len) : (j += 1) {
                if (f[j] == '{') depth += 1 else if (f[j] == '}') {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            if (j >= f.len) return it.fail("expected '}}' before end of string", .{});
            const field = f[i + 1 .. j];
            i = j + 1;
            // field_name [!conversion] [:format_spec]
            var k: usize = 0;
            var in_br = false;
            while (k < field.len) : (k += 1) {
                const ch = field[k];
                if (ch == '[') in_br = true else if (ch == ']') in_br = false else if (!in_br and (ch == '!' or ch == ':')) break;
            }
            const fname = field[0..k];
            var conv: u8 = 0;
            if (k < field.len and field[k] == '!') {
                if (k + 1 >= field.len) return it.fail("end of string while looking for conversion specifier", .{});
                conv = field[k + 1];
                k += 2;
                if (k < field.len and field[k] != ':') return it.fail("expected ':' after conversion specifier", .{});
            }
            var spec: []const u8 = if (k < field.len and field[k] == ':') field[k + 1 ..] else "";
            var p: usize = 0;
            while (p < fname.len and fname[p] != '.' and fname[p] != '[') p += 1;
            const first = fname[0..p];
            var v: Val = undefined;
            if (first.len == 0) {
                if (manual == true) return it.fail("cannot switch from manual field specification to automatic field numbering", .{});
                manual = false;
                if (auto_idx >= args.len) return it.fail("Replacement index {d} out of range for positional args tuple", .{auto_idx});
                v = args[auto_idx];
                auto_idx += 1;
            } else if (std.fmt.parseInt(usize, first, 10)) |n| {
                if (manual == false) return it.fail("cannot switch from automatic field numbering to manual field specification", .{});
                manual = true;
                if (n >= args.len) return it.fail("Replacement index {d} out of range for positional args tuple", .{n});
                v = args[n];
            } else |_| {
                v = for (kw) |x| {
                    if (eql(u8, x.key, first)) break x.val;
                } else return it.fail("'{s}'", .{first});
            }
            var rest = fname[p..];
            while (rest.len > 0) {
                if (rest[0] == '.') {
                    var q: usize = 1;
                    while (q < rest.len and rest[q] != '.' and rest[q] != '[') q += 1;
                    v = try it.getAttr(v, rest[1..q]);
                    rest = rest[q..];
                } else if (rest[0] == '[') {
                    const close = std.mem.findScalar(u8, rest, ']') orelse return it.fail("Missing ']' in format string", .{});
                    const key = rest[1..close];
                    const kv: Val = if (std.fmt.parseInt(i64, key, 10)) |n| .{ .int = n } else |_| .{ .str = key };
                    v = try it.getItem(v, kv);
                    rest = rest[close + 1 ..];
                } else return it.fail("Only '.' or '[' may follow ']' in format field specifier", .{});
            }
            switch (conv) {
                0 => {},
                's' => v = .{ .str = try it.toStr(v) },
                'r', 'a' => v = .{ .str = try it.repr(v) },
                else => return it.fail("Unknown conversion specifier {c}", .{conv}),
            }
            if (std.mem.findScalar(u8, spec, '{') != null) spec = try it.strFormat(spec, args, kw);
            try out.appendSlice(it.a, try it.formatSpec(v, spec));
            if (out.items.len > max_len) return it.fail("the string is too long", .{});
        }
        return out.items;
    }

    /// printf-style `str % args`.
    fn percentFormat(it: *Interp, f: []const u8, arg: Val) E![]const u8 {
        const a = it.a;
        const items: []const Val = if (arg == .tuple) arg.tuple else &.{arg};
        const dict: ?*Dict = if (arg == .dict) arg.dict else null;
        var ai: usize = 0;
        var used_key = false;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < f.len) {
            if (f[i] != '%') {
                try out.append(a, f[i]);
                i += 1;
                continue;
            }
            i += 1;
            if (i >= f.len) return it.fail("incomplete format", .{});
            var val: ?Val = null;
            if (f[i] == '(') {
                const close = std.mem.findScalarPos(u8, f, i, ')') orelse return it.fail("incomplete format key", .{});
                const d = dict orelse return it.fail("format requires a mapping", .{});
                const key: Val = .{ .str = f[i + 1 .. close] };
                const idx = d.find(key) orelse return it.fail("{s}", .{try it.repr(key)});
                val = d.vals.items[idx];
                used_key = true;
                i = close + 1;
            }
            var left = false;
            var zero = false;
            var plus = false;
            var space = false;
            var alt = false;
            while (i < f.len) : (i += 1) switch (f[i]) {
                '-' => left = true,
                '0' => zero = true,
                '+' => plus = true,
                ' ' => space = true,
                '#' => alt = true,
                else => break,
            };
            var width: usize = 0;
            if (i < f.len and f[i] == '*') {
                if (ai >= items.len) return it.fail("not enough arguments for format string", .{});
                const w = try it.intArg(items[ai]);
                ai += 1;
                if (w < 0) left = true;
                width = @intCast(@min(@abs(w), max_len));
                i += 1;
            } else while (i < f.len and std.ascii.isDigit(f[i])) : (i += 1) {
                width = @min(width * 10 + (f[i] - '0'), max_len);
            }
            var prec: ?usize = null;
            if (i < f.len and f[i] == '.') {
                i += 1;
                var pr: usize = 0;
                if (i < f.len and f[i] == '*') {
                    if (ai >= items.len) return it.fail("not enough arguments for format string", .{});
                    pr = @intCast(@max(0, @min(try it.intArg(items[ai]), 1000)));
                    ai += 1;
                    i += 1;
                } else while (i < f.len and std.ascii.isDigit(f[i])) : (i += 1) {
                    pr = @min(pr * 10 + (f[i] - '0'), 1000);
                }
                prec = pr;
            }
            while (i < f.len and (f[i] == 'h' or f[i] == 'l' or f[i] == 'L')) i += 1;
            if (i >= f.len) return it.fail("incomplete format", .{});
            const ty = f[i];
            i += 1;
            if (ty == '%') {
                try out.append(a, '%');
                continue;
            }
            const v = val orelse blk: {
                if (dict != null) break :blk arg;
                if (ai >= items.len) return it.fail("not enough arguments for format string", .{});
                ai += 1;
                break :blk items[ai - 1];
            };
            var body: []const u8 = undefined;
            var neg = false;
            var numeric = true;
            switch (ty) {
                's', 'r', 'a' => {
                    numeric = false;
                    body = if (ty == 's') try it.toStr(v) else try it.repr(v);
                    if (prec) |p| body = body[0..unicode.cpIndex(body, p)];
                },
                'd', 'i', 'u', 'x', 'X', 'o' => {
                    const n: i64 = switch (v) {
                        .int => |x| x,
                        .boolean => |x| @intFromBool(x),
                        .float => |x| if (std.math.isFinite(x) and @abs(x) < 9.2e18) @intFromFloat(@trunc(x)) else return it.fail("cannot convert float to integer", .{}),
                        else => return it.fail("%{c} format: a real number is required, not {s}", .{ ty, typeName(v) }),
                    };
                    neg = n < 0;
                    const mag: u64 = @abs(n);
                    var digits = switch (ty) {
                        'x' => try std.fmt.allocPrint(a, "{x}", .{mag}),
                        'X' => try std.fmt.allocPrint(a, "{X}", .{mag}),
                        'o' => try std.fmt.allocPrint(a, "{o}", .{mag}),
                        else => try std.fmt.allocPrint(a, "{d}", .{mag}),
                    };
                    if (prec) |p| if (digits.len < p) {
                        const z = try a.alloc(u8, p - digits.len);
                        @memset(z, '0');
                        digits = try std.mem.concat(a, u8, &.{ z, digits });
                    };
                    const prefix: []const u8 = if (!alt) "" else switch (ty) {
                        'x' => "0x",
                        'X' => "0X",
                        'o' => "0o",
                        else => "",
                    };
                    body = try std.mem.concat(a, u8, &.{ prefix, digits });
                },
                'e', 'E', 'f', 'F', 'g', 'G' => {
                    const x = (numOf(v) orelse return it.fail("must be real number, not {s}", .{typeName(v)})).toF();
                    neg = x < 0 or (x == 0 and std.math.signbit(x));
                    body = try fmtFloatAbs(a, x, ty, prec, alt, 0);
                },
                'c' => {
                    numeric = false;
                    if (v == .str) {
                        if (cpLen(v.str) != 1) return it.fail("%c requires an int or a unicode character, not a string of length {d}", .{cpLen(v.str)});
                        body = v.str;
                    } else {
                        const n = try it.intArg(v);
                        if (n < 0 or n > 0x10FFFF) return it.fail("%c arg not in range(0x110000)", .{});
                        var b: std.ArrayList(u8) = .empty;
                        try appendCp(a, &b, @intCast(n));
                        body = b.items;
                    }
                },
                else => return it.fail("unsupported format character '{c}' (0x{x})", .{ ty, ty }),
            }
            const sign: []const u8 = if (!numeric) "" else if (neg) "-" else if (plus) "+" else if (space) " " else "";
            const total = cpLen(sign) + cpLen(body);
            if (width <= total) {
                try out.appendSlice(a, sign);
                try out.appendSlice(a, body);
            } else if (left) {
                try out.appendSlice(a, sign);
                try out.appendSlice(a, body);
                try out.appendNTimes(a, ' ', width - total);
            } else if (zero and numeric) {
                try out.appendSlice(a, sign);
                try out.appendNTimes(a, '0', width - total);
                try out.appendSlice(a, body);
            } else {
                try out.appendNTimes(a, ' ', width - total);
                try out.appendSlice(a, sign);
                try out.appendSlice(a, body);
            }
            if (out.items.len > max_len) return it.fail("the string is too long", .{});
        }
        if (dict == null and ai < items.len) return it.fail("not all arguments converted during string formatting", .{});
        return out.items;
    }
};

fn closeConsole(fm: *FM, trigger_cancel: bool) void {
    if (fm.console.hasQuestion()) {
        commands.consoleClose(fm);
        return;
    }
    if (fm.console.visible) commands.closeCommandPrompt(fm, trigger_cancel);
}

fn appendFill(a: Allocator, out: *std.ArrayList(u8), fill: []const u8, n: usize) !void {
    for (0..n) |_| try out.appendSlice(a, fill);
}

fn padStr(a: Allocator, s: []const u8, fill: []const u8, left: usize, right: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendFill(a, &out, fill, left);
    try out.appendSlice(a, s);
    try appendFill(a, &out, fill, right);
    return out.items;
}

/// Inserts thousands separators into a string of digits.
fn groupDigits(a: Allocator, digits: []const u8, sep: u8) ![]const u8 {
    if (sep == 0 or digits.len <= 3) return digits;
    var out: std.ArrayList(u8) = .empty;
    for (digits, 0..) |d, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try out.append(a, sep);
        try out.append(a, d);
    }
    return out.items;
}

/// Groups the integer part of a formatted float.
fn groupFloat(a: Allocator, s: []const u8, sep: u8) ![]const u8 {
    if (sep == 0) return s;
    const end = std.mem.findAny(u8, s, ".eE") orelse s.len;
    if (std.mem.findNone(u8, s[0..end], "0123456789") != null) return s;
    return std.mem.concat(a, u8, &.{ try groupDigits(a, s[0..end], sep), s[end..] });
}

/// |f| formatted with a printf/format type: f, e, g (and upper case), %,
/// and 'r' (format() without a type but with a precision).
fn fmtFloatAbs(a: Allocator, f: f64, ty: u8, prec_in: ?usize, alt: bool, group: u8) ![]const u8 {
    const x = @abs(f);
    const upper = std.ascii.isUpper(ty);
    if (std.math.isNan(x)) return if (upper) "NAN" else "nan";
    if (std.math.isInf(x)) return if (upper) "INF" else "inf";
    var buf: [400]u8 = undefined;
    switch (ty) {
        'f', 'F', '%' => {
            const v = if (ty == '%') x * 100 else x;
            const prec = prec_in orelse 6;
            const s = std.fmt.float.render(&buf, v, .{ .mode = .decimal, .precision = prec }) catch
                return fmtFloatAbs(a, f, 'e', prec_in, alt, group);
            var r = try groupFloat(a, try a.dupe(u8, s), group);
            if (alt and prec == 0) r = try std.mem.concat(a, u8, &.{ r, "." });
            if (ty == '%') r = try std.mem.concat(a, u8, &.{ r, "%" });
            return r;
        },
        'e', 'E' => {
            const s = std.fmt.float.render(&buf, x, .{ .mode = .scientific, .precision = prec_in orelse 6 }) catch return "?";
            const r = try pyExponent(a, s);
            return if (upper) caseMap(a, r, .upper) else r;
        },
        else => {
            // 'g', 'G' and 'r': significant digits
            var p = prec_in orelse 6;
            if (p == 0) p = 1;
            if (x == 0) return if (ty == 'r') "0.0" else "0";
            const sci = std.fmt.float.render(&buf, x, .{ .mode = .scientific, .precision = p - 1 }) catch return "?";
            const e_at = std.mem.findScalar(u8, sci, 'e') orelse return a.dupe(u8, sci);
            const exp = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch 0;
            var r: []const u8 = undefined;
            if (exp < -4 or exp >= @as(i32, @intCast(@min(p, 400)))) {
                var mant = sci[0..e_at];
                if (!alt and std.mem.findScalar(u8, mant, '.') != null) mant = std.mem.trimEnd(u8, std.mem.trimEnd(u8, mant, "0"), ".");
                r = try pyExponent(a, try std.mem.concat(a, u8, &.{ mant, sci[e_at..] }));
                if (ty == 'r' and std.mem.findScalar(u8, mant, '.') == null) {
                    // format(1e20, '.3') -> '1e+20'
                }
            } else {
                const decimals: usize = @intCast(@max(0, @as(i32, @intCast(p)) - 1 - exp));
                var s = try a.dupe(u8, std.fmt.float.render(&buf, x, .{ .mode = .decimal, .precision = decimals }) catch return "?");
                if (!alt and std.mem.findScalar(u8, s, '.') != null) s = @constCast(std.mem.trimEnd(u8, std.mem.trimEnd(u8, s, "0"), "."));
                if (ty == 'r' and std.mem.findScalar(u8, s, '.') == null) s = @constCast(try std.mem.concat(a, u8, &.{ s, ".0" }));
                r = try groupFloat(a, s, group);
            }
            return if (upper) caseMap(a, r, .upper) else r;
        },
    }
}

fn roundHalfEven(x: f64) f64 {
    const r = @round(x);
    if (@abs(x - @trunc(x)) == 0.5) return 2 * @round(x / 2);
    return r;
}

/// int(s, base): whitespace, sign, underscores, base prefixes, base 0.
fn parseIntBase(s_in: []const u8, base_in: i64) ?i64 {
    var s = std.mem.trim(u8, s_in, " \t\n\r\x0b\x0c");
    var neg = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        neg = s[0] == '-';
        s = s[1..];
    }
    var base = base_in;
    if (base != 0 and (base < 2 or base > 36)) return null;
    if (s.len >= 2 and s[0] == '0') {
        const p = std.ascii.toLower(s[1]);
        const pb: i64 = switch (p) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => 0,
        };
        if (pb != 0 and (base == 0 or base == pb)) {
            base = pb;
            s = s[2..];
            if (s.len > 0 and s[0] == '_') s = s[1..];
        }
    }
    if (base == 0) {
        if (s.len > 1 and s[0] == '0' and std.mem.trimStart(u8, s, "0_").len > 0) return null;
        base = 10;
    }
    if (s.len == 0 or s[0] == '_' or s[s.len - 1] == '_') return null;
    var v: i64 = 0;
    var prev_us = false;
    for (s) |c| {
        if (c == '_') {
            if (prev_us) return null;
            prev_us = true;
            continue;
        }
        prev_us = false;
        const d: i64 = std.fmt.charToDigit(c, @intCast(base)) catch return null;
        v = std.math.mul(i64, v, base) catch return null;
        v = std.math.add(i64, v, d) catch return null;
    }
    return if (neg) -v else v;
}

/// float(s): Python's literal forms plus inf/nan/infinity.
fn parseFloatPy(s_in: []const u8) ?f64 {
    const s = std.mem.trim(u8, s_in, " \t\n\r\x0b\x0c");
    var body = s;
    var neg = false;
    if (body.len > 0 and (body[0] == '+' or body[0] == '-')) {
        neg = body[0] == '-';
        body = body[1..];
    }
    if (std.ascii.eqlIgnoreCase(body, "inf") or std.ascii.eqlIgnoreCase(body, "infinity"))
        return if (neg) -std.math.inf(f64) else std.math.inf(f64);
    if (std.ascii.eqlIgnoreCase(body, "nan")) return std.math.nan(f64);
    if (body.len == 0 or std.mem.findNone(u8, body, "0123456789.eE+-_") != null) return null;
    if (body[0] == '_' or body[body.len - 1] == '_' or std.mem.find(u8, body, "__") != null) return null;
    var buf: [128]u8 = undefined;
    var n: usize = 0;
    for (body) |c| {
        if (c == '_') continue;
        if (n >= buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    const v = std.fmt.parseFloat(f64, buf[0..n]) catch return null;
    return if (neg) -v else v;
}

fn stripStr(a: Allocator, s: []const u8, chars: ?[]const u8, left: bool, right: bool) ![]const u8 {
    _ = a;
    var st: usize = 0;
    var end: usize = s.len;
    if (left) {
        while (st < end) {
            const d = unicode.decode(s, st);
            if (!stripMatch(d.cp, chars)) break;
            st += @max(1, d.len);
        }
    }
    if (right) {
        while (end > st) {
            var b = end - 1;
            while (b > st and (s[b] & 0xC0) == 0x80) b -= 1;
            if (!stripMatch(unicode.decode(s, b).cp, chars)) break;
            end = b;
        }
    }
    return s[st..end];
}

fn stripMatch(cp: u21, chars: ?[]const u8) bool {
    const set = chars orelse return isPySpace(cp);
    var iter = unicode.Iterator{ .s = set };
    while (iter.next()) |c| if (c == cp) return true;
    return false;
}

/// str.split()/rsplit() with or without a separator.
fn splitStr(a: Allocator, s: []const u8, sep: ?[]const u8, maxsplit: i64, from_right: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var splits: i64 = 0;
    if (sep) |p| {
        if (!from_right) {
            var i: usize = 0;
            while (maxsplit < 0 or splits < maxsplit) : (splits += 1) {
                const j = std.mem.findPos(u8, s, i, p) orelse break;
                try out.append(a, s[i..j]);
                i = j + p.len;
            }
            try out.append(a, s[i..]);
            return out.items;
        }
        var end = s.len;
        while (maxsplit < 0 or splits < maxsplit) : (splits += 1) {
            const j = std.mem.findLast(u8, s[0..end], p) orelse break;
            try out.append(a, s[j + p.len .. end]);
            end = j;
        }
        try out.append(a, s[0..end]);
        std.mem.reverse([]const u8, out.items);
        return out.items;
    }
    // whitespace runs
    if (!from_right) {
        var i: usize = 0;
        while (true) {
            while (i < s.len and isPySpace(unicode.decode(s, i).cp)) i += @max(1, unicode.decode(s, i).len);
            if (i >= s.len) break;
            if (maxsplit >= 0 and splits >= maxsplit) {
                try out.append(a, stripRight(s[i..]));
                break;
            }
            const st = i;
            while (i < s.len and !isPySpace(unicode.decode(s, i).cp)) i += @max(1, unicode.decode(s, i).len);
            try out.append(a, s[st..i]);
            splits += 1;
        }
        return out.items;
    }
    var end = s.len;
    while (true) {
        while (end > 0 and isPySpace(lastCp(s[0..end]).cp)) end -= lastCp(s[0..end]).len;
        if (end == 0) break;
        if (maxsplit >= 0 and splits >= maxsplit) {
            try out.append(a, stripLeft(s[0..end]));
            break;
        }
        const e = end;
        while (end > 0 and !isPySpace(lastCp(s[0..end]).cp)) end -= lastCp(s[0..end]).len;
        try out.append(a, s[end..e]);
        splits += 1;
    }
    std.mem.reverse([]const u8, out.items);
    return out.items;
}

fn lastCp(s: []const u8) struct { cp: u21, len: usize } {
    var b = s.len - 1;
    while (b > 0 and (s[b] & 0xC0) == 0x80) b -= 1;
    return .{ .cp = unicode.decode(s, b).cp, .len = s.len - b };
}

fn stripRight(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and isPySpace(lastCp(s[0..end]).cp)) end -= lastCp(s[0..end]).len;
    return s[0..end];
}

fn stripLeft(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and isPySpace(unicode.decode(s, i).cp)) i += @max(1, unicode.decode(s, i).len);
    return s[i..];
}
