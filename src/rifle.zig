//! rifle: ranger's file opener, reimplemented natively. Reads rifle.conf,
//! evaluates conditions (ext, name, match, file, directory, path, mime, has,
//! terminal, number, label, flag, X, env, else, with `!` negation) and builds
//! the shell command. MIME types come from the built-in detector instead of
//! file(1).
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");
const regex = @import("regex.zig");
const mime = @import("mime.zig");

pub const ASK_COMMAND = "ask";

const Func = enum { ext, name, match, file, directory, path, mime, has, terminal, number, label, flag, X, env, @"else" };

const Test = struct {
    negate: bool,
    func: Func,
    arg: []const u8,
    re: ?regex.Regex = null,
};

const Rule = struct {
    command: []const u8,
    tests: []Test,
};

pub const Match = struct {
    number: usize,
    command: []const u8,
    label: ?[]const u8,
    flags: []const u8,
};

pub const Resolved = struct {
    /// Full shell command (`set -- 'f1' 'f2'; action`), owned by caller.
    command: []u8,
    /// Squashed flags (owned).
    flags: []u8,
    ask: bool = false,

    pub fn deinit(r: *Resolved, gpa: std.mem.Allocator) void {
        gpa.free(r.command);
        gpa.free(r.flags);
    }

    pub fn has(r: *const Resolved, f: u8) bool {
        return std.mem.findScalar(u8, r.flags, f) != null;
    }
};

pub const Rifle = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    rules: std.ArrayList(Rule) = .empty,
    env: *const std.process.Environ.Map,
    executables: ?std.StringHashMapUnmanaged(void) = null,
    exe_arena: std.heap.ArenaAllocator,
    // per-evaluation state (ranger keeps these on the object as well)
    cur_mime: ?[]const u8 = null,
    mime_buf: [128]u8 = undefined,
    app_flags: std.ArrayList(u8) = .empty,
    app_label: ?[]const u8 = null,
    skip: ?usize = null,
    errors: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) Rifle {
        return .{ .gpa = gpa, .arena = .init(gpa), .exe_arena = .init(gpa), .env = env };
    }

    pub fn deinit(r: *Rifle) void {
        for (r.rules.items) |rule| {
            for (rule.tests) |*t| if (t.re) |*re| re.deinit();
        }
        r.rules.deinit(r.gpa);
        r.arena.deinit();
        r.exe_arena.deinit();
        if (r.executables) |*e| e.deinit(r.gpa);
        r.app_flags.deinit(r.gpa);
        for (r.errors.items) |e| r.gpa.free(e);
        r.errors.deinit(r.gpa);
    }

    /// Replaces the rules with those in `text` (a rifle.conf).
    pub fn load(r: *Rifle, text: []const u8) !void {
        for (r.rules.items) |rule| {
            for (rule.tests) |*t| if (t.re) |*re| re.deinit();
        }
        r.rules.clearRetainingCapacity();
        _ = r.arena.reset(.retain_capacity);
        const a = r.arena.allocator();
        var lines = std.mem.splitScalar(u8, text, '\n');
        var lineno: usize = 0;
        while (lines.next()) |raw| {
            lineno += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const eq = std.mem.findScalar(u8, line, '=') orelse {
                try r.addError("rifle.conf:{d}: line without delimiter", .{lineno});
                continue;
            };
            const tests_s = line[0..eq];
            const cmd = std.mem.trim(u8, line[eq + 1 ..], " \t");
            var tests: std.ArrayList(Test) = .empty;
            var ok = true;
            var it = std.mem.splitScalar(u8, tests_s, ',');
            while (it.next()) |tpart| {
                const t = std.mem.trim(u8, tpart, " \t");
                if (t.len == 0) continue;
                const sp = std.mem.findAny(u8, t, " \t");
                var fname = if (sp) |s| t[0..s] else t;
                const arg = if (sp) |s| std.mem.trim(u8, t[s..], " \t") else "";
                var negate = false;
                if (fname.len > 0 and fname[0] == '!') {
                    negate = true;
                    fname = fname[1..];
                }
                const func = std.meta.stringToEnum(Func, fname) orelse {
                    // unknown conditions evaluate to None (false) in ranger
                    try r.addError("rifle.conf:{d}: unknown condition `{s}'", .{ lineno, fname });
                    ok = false;
                    break;
                };
                var test_: Test = .{ .negate = negate, .func = func, .arg = try a.dupe(u8, arg) };
                switch (func) {
                    .ext => {
                        const pat = try std.fmt.allocPrint(a, "^({s})$", .{arg});
                        test_.re = regex.Regex.compile(r.gpa, pat, false) catch null;
                    },
                    .name, .match, .path, .mime => test_.re = regex.Regex.compile(r.gpa, arg, false) catch null,
                    else => {},
                }
                if ((func == .ext or func == .name or func == .match or func == .path or func == .mime) and test_.re == null) {
                    try r.addError("rifle.conf:{d}: bad regular expression `{s}'", .{ lineno, arg });
                    ok = false;
                    break;
                }
                try tests.append(a, test_);
            }
            if (!ok) {
                for (tests.items) |*t| if (t.re) |*re| re.deinit();
                continue;
            }
            try r.rules.append(r.gpa, .{ .command = try a.dupe(u8, cmd), .tests = tests.items });
        }
    }

    fn addError(r: *Rifle, comptime fmt: []const u8, args: anytype) !void {
        try r.errors.append(r.gpa, try std.fmt.allocPrint(r.gpa, fmt, args));
    }

    fn loadExecutables(r: *Rifle) void {
        if (r.executables != null) return;
        var set: std.StringHashMapUnmanaged(void) = .empty;
        const a = r.exe_arena.allocator();
        const path = r.env.get("PATH") orelse "";
        var it = std.mem.splitScalar(u8, path, ':');
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            const fd = sys.openDir(dir) catch continue;
            defer sys.close(fd);
            var di = sys.DirIter.init(fd);
            while (di.next() catch null) |e| {
                if (set.contains(e.name)) continue;
                const st = sys.statAt(fd, e.name, true) catch continue;
                if (st.isDir() or st.mode & 0o111 == 0) continue;
                set.put(r.gpa, a.dupe(u8, e.name) catch continue, {}) catch {};
            }
        }
        r.executables = set;
    }

    pub fn hasExecutable(r: *Rifle, name: []const u8) bool {
        r.loadExecutables();
        return r.executables.?.contains(name);
    }

    /// Sorted names of the executables in PATH (ranger's get_executables).
    pub fn executableNames(r: *Rifle, a: std.mem.Allocator) ![]const []const u8 {
        r.loadExecutables();
        var out: std.ArrayList([]const u8) = .empty;
        var it = r.executables.?.keyIterator();
        while (it.next()) |k| try out.append(a, k.*);
        std.mem.sort([]const u8, out.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        return out.items;
    }

    /// Forgets the cached list of executables (e.g. after PATH changes).
    pub fn rescan(r: *Rifle) void {
        if (r.executables) |*e| e.deinit(r.gpa);
        r.executables = null;
        _ = r.exe_arena.reset(.free_all);
    }

    fn mimeOf(r: *Rifle, path: []const u8) ?[]const u8 {
        if (r.cur_mime) |m| return m;
        var m: []const u8 = mime.guessFromName(util.basename(path)) orelse blk: {
            var head: [4096]u8 = undefined;
            const fd = sys.openRead(path) catch break :blk "application/octet-stream";
            defer sys.close(fd);
            const n = sys.readAll(fd, &head) catch 0;
            if (sys.isDir(path)) break :blk "inode/directory";
            break :blk mime.sniff(head[0..n]);
        };
        if (m.len > r.mime_buf.len) m = m[0..r.mime_buf.len];
        @memcpy(r.mime_buf[0..m.len], m);
        r.cur_mime = r.mime_buf[0..m.len];
        return r.cur_mime;
    }

    fn evalTest(r: *Rifle, t: *const Test, files: []const []const u8, label: ?[]const u8) bool {
        const v = r.evalTest2(t, files, label);
        return if (t.negate) !v else v;
    }

    fn evalTest2(r: *Rifle, t: *const Test, files: []const []const u8, label: ?[]const u8) bool {
        if (files.len == 0) return false;
        const f0 = files[0];
        switch (t.func) {
            .ext => {
                if (!sys.isFile(f0)) return false;
                const base = util.basename(f0);
                const dot = std.mem.findScalarLast(u8, base, '.') orelse return false;
                if (dot == 0) return false; // rpartition: no head before the dot
                var lb: [256]u8 = undefined;
                const ext = base[dot + 1 ..];
                if (ext.len > lb.len) return false;
                return t.re.?.isMatch(std.ascii.lowerString(&lb, ext));
            },
            .name => return t.re.?.isMatch(util.basename(f0)),
            .match => return t.re.?.isMatch(f0),
            .file => return sys.isFile(f0),
            .directory => return sys.isDir(f0),
            .path => return t.re.?.isMatch(f0),
            .mime => {
                const m = r.mimeOf(f0) orelse return false;
                return t.re.?.isMatch(m);
            },
            .has => {
                if (t.arg.len > 0 and t.arg[0] == '$') {
                    const v = r.env.get(t.arg[1..]) orelse return false;
                    return r.hasExecutable(v);
                }
                return r.hasExecutable(t.arg);
            },
            .terminal => return sys.isatty(0) and sys.isatty(1) and sys.isatty(2),
            .number => {
                if (std.fmt.parseInt(usize, t.arg, 10)) |n| r.skip = n else |_| {}
                return true;
            },
            .label => {
                r.app_label = t.arg;
                if (label) |l| return std.mem.eql(u8, l, t.arg);
                return true;
            },
            .flag => {
                r.app_flags.clearRetainingCapacity();
                r.app_flags.appendSlice(r.gpa, t.arg) catch {};
                return true;
            },
            .X => return r.env.get("WAYLAND_DISPLAY") != null or r.env.get("DISPLAY") != null,
            .env => {
                const v = r.env.get(t.arg) orelse return false;
                return v.len > 0;
            },
            .@"else" => return true,
        }
    }

    /// All applicable commands (ranger's list_commands). Strings in the result
    /// point into the rules (label/flags are duplicated into `arena`).
    pub fn list(r: *Rifle, arena: std.mem.Allocator, files: []const []const u8, mimetype: ?[]const u8, skip_ask: bool) ![]Match {
        r.cur_mime = mimetype;
        var out: std.ArrayList(Match) = .empty;
        var count: isize = -1;
        for (r.rules.items) |rule| {
            r.skip = null;
            r.app_flags.clearRetainingCapacity();
            r.app_label = null;
            if (skip_ask and std.mem.eql(u8, rule.command, ASK_COMMAND)) {
                count += 1;
                continue;
            }
            var all = true;
            for (rule.tests) |*t| {
                if (!r.evalTest(t, files, null)) {
                    all = false;
                    break;
                }
            }
            if (!all) continue;
            if (r.skip) |s| count = @intCast(s) else count += 1;
            try out.append(arena, .{
                .number = @intCast(count),
                .command = rule.command,
                .label = if (r.app_label) |l| try arena.dupe(u8, l) else null,
                .flags = try arena.dupe(u8, r.app_flags.items),
            });
        }
        return out.toOwnedSlice(arena);
    }

    /// Picks the command like rifle.execute(): by number, or by label.
    /// Returns null (with a message in `why`) when nothing applies.
    pub fn resolve(r: *Rifle, files: []const []const u8, number: usize, label: ?[]const u8, extra_flags: []const u8, why: *[]const u8) !?Resolved {
        var arena = std.heap.ArenaAllocator.init(r.gpa);
        defer arena.deinit();
        const matches = try r.list(arena.allocator(), files, null, false);
        var found_any = false;
        for (matches) |m| {
            const hit = if (label) |l| (m.label != null and std.mem.eql(u8, l, m.label.?)) else m.number == number;
            if (!hit) {
                found_any = true;
                continue;
            }
            if (std.mem.eql(u8, m.command, ASK_COMMAND)) {
                return .{ .command = try r.gpa.dupe(u8, ""), .flags = try r.gpa.dupe(u8, ""), .ask = true };
            }
            var flags: std.ArrayList(u8) = .empty;
            defer flags.deinit(r.gpa);
            try flags.appendSlice(r.gpa, extra_flags);
            try flags.appendSlice(r.gpa, m.flags);
            return .{ .command = try buildCommand(r.gpa, files, m.command), .flags = try squashFlags(r.gpa, flags.items) };
        }
        if (label) |l| {
            if (r.hasExecutable(l)) {
                const cmd = try std.fmt.allocPrint(arena.allocator(), "{s} \"$@\"", .{l});
                return .{ .command = try buildCommand(r.gpa, files, cmd), .flags = try squashFlags(r.gpa, extra_flags) };
            }
        }
        why.* = if (found_any) (if (label != null) "Label is undefined" else "Method number is undefined.") else "No action found.";
        return null;
    }
};

/// `set -- 'f1' 'f2'; action`
pub fn buildCommand(gpa: std.mem.Allocator, files: []const []const u8, action: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "set -- ");
    var first = true;
    for (files) |f| {
        if (std.mem.findScalar(u8, f, 0) != null) continue;
        if (!first) try out.append(gpa, ' ');
        first = false;
        try out.append(gpa, '\'');
        for (f) |c| {
            if (c == '\'') try out.appendSlice(gpa, "'\\''") else try out.append(gpa, c);
        }
        try out.append(gpa, '\'');
    }
    if (first) try out.appendSlice(gpa, "''");
    try out.appendSlice(gpa, "; ");
    try out.appendSlice(gpa, action);
    return out.toOwnedSlice(gpa);
}

/// Removes lowercase flags whose uppercase counterpart is present.
pub fn squashFlags(gpa: std.mem.Allocator, flags: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (flags) |f| {
        const lower = std.ascii.toLower(f);
        var excluded = false;
        for (flags) |g| {
            if (std.ascii.isUpper(g) and std.ascii.toLower(g) == lower) excluded = true;
        }
        if (!excluded) try out.append(gpa, f);
    }
    return out.toOwnedSlice(gpa);
}

/// Terminal emulator command for the `t` flag (ranger's logic).
pub const TermCmd = struct { term: []const u8, flag: []const u8 };

pub fn terminalCommand(r: *Rifle) ?TermCmd {
    var term = r.env.get("TERMCMD") orelse (r.env.get("TERM") orelse return null);
    const map = [_][2][]const u8{
        .{ "xterm-256color", "xterm" },  .{ "xterm-kitty", "kitty" },     .{ "xterm-termite", "termite" },
        .{ "st-256color", "st" },        .{ "rxvt-unicode", "urxvt" },    .{ "rxvt-unicode-256color", "urxvt" },
        .{ "alacritty", "alacritty" },   .{ "foot", "foot" },             .{ "xterm-ghostty", "ghostty" },
        .{ "wezterm", "wezterm" },
    };
    for (map) |m| {
        if (std.mem.eql(u8, term, m[0])) term = m[1];
    }
    if (std.mem.eql(u8, term, "rxvt") or std.mem.eql(u8, term, "rxvt-256color")) {
        term = if (r.hasExecutable("rxvt")) "rxvt" else "urxvt";
    }
    if (!r.hasExecutable(term)) return null;
    const flag: []const u8 = if (eqlAny(term, &.{ "xfce4-terminal", "mate-terminal", "terminator" }))
        "-x"
    else if (eqlAny(term, &.{ "gnome-terminal", "kitty", "ghostty" }))
        "--"
    else if (eqlAny(term, &.{"tilda"}))
        "-c"
    else
        "-e";
    return .{ .term = term, .flag = flag };
}

fn eqlAny(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

test "rifle rules" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");
    var r = Rifle.init(gpa, &env);
    defer r.deinit();
    try r.load(
        \\# comment
        \\ext x?html?, has sh = sh -c "echo html" -- "$@"
        \\mime ^text, label editor = ${VISUAL:-$EDITOR} -- "$@"
        \\!mime ^text, label pager = less -- "$@"
        \\label foo, flag f = echo foo
        \\else = ask
    );
    try std.testing.expectEqual(@as(usize, 5), r.rules.items.len);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const files = [_][]const u8{"/etc/hostname_does_not_exist.txt"};
    const ms = try r.list(arena.allocator(), &files, null, false);
    // ext needs an existing file; mime ^text matches by name
    try std.testing.expectEqualStrings("editor", ms[0].label.?);
    var why: []const u8 = "";
    var res = (try r.resolve(&files, 0, "foo", "", &why)).?;
    defer res.deinit(gpa);
    try std.testing.expectEqualStrings("set -- '/etc/hostname_does_not_exist.txt'; echo foo", res.command);
    try std.testing.expectEqualStrings("f", res.flags);
    const sq = try squashFlags(gpa, "CabcAd");
    defer gpa.free(sq);
    try std.testing.expectEqualStrings("bd", sq);
    const bc = try buildCommand(gpa, &.{"it's"}, "x");
    defer gpa.free(bc);
    try std.testing.expectEqualStrings("set -- 'it'\\''s'; x", bc);
}
