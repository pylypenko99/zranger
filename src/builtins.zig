//! ranger's commands (config/commands.py): the classes that can be typed in
//! the console or bound to keys. FM actions usable as commands (`move`,
//! `tab_new`, `paste`, ...) live in actions.zig; both lists are joined here
//! for commands.zig. Messages, flags and edge cases follow ranger.
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");
const unicode = @import("unicode.zig");
const config = @import("config.zig");
const keys = @import("keys.zig");
const regex = @import("regex.zig");
const dirmod = @import("dir.zig");
const persist = @import("persist.zig");
const colorscheme = @import("colorscheme.zig");
const commands = @import("commands.zig");
const actions_mod = @import("actions.zig");
const docs = @import("docs.zig");
const pyeval = @import("pyeval.zig");
const pypath = @import("pypath.zig");
const fm_mod = @import("fm.zig");

const FM = fm_mod.FM;
const Directory = dirmod.Directory;
const Entry = dirmod.Entry;
const Cmd = commands.Cmd;
const Spec = commands.Spec;
const TabResult = commands.TabResult;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

// ---------------------------------------------------------------------------
// tables used by commands.zig

/// FM actions with their docstrings.
pub const actions: [actions_mod.list.len]commands.Action = blk: {
    var arr = actions_mod.list;
    for (&arr) |*act| act.doc = docs.find(&docs.actions, act.name);
    break :blk arr;
};

pub const displayHelp = actions_mod.displayHelp;
pub const dumpKeybindings = actions_mod.dumpKeybindings;
pub const dumpCommands = actions_mod.dumpCommands;
pub const dumpSettings = actions_mod.dumpSettings;
pub const deletePaths = actions_mod.deletePaths;
pub const trashPaths = actions_mod.trashPaths;

const TabFn = *const fn (*Cmd, isize) anyerror!TabResult;

const Opts = struct {
    tab: ?TabFn = null,
    quick: ?*const fn (*Cmd) bool = null,
    cancel: ?*const fn (*Cmd) void = null,
    resolve_macros: bool = true,
    escape_shell: bool = false,
    allow_abbrev: bool = true,
    raw_tab: bool = false,
};

fn mk(comptime name: []const u8, exec: *const fn (*Cmd) anyerror!void, o: Opts) Spec {
    return .{
        .name = name,
        .exec = exec,
        .tab = o.tab,
        .quick = o.quick,
        .cancel = o.cancel,
        .resolve_macros = o.resolve_macros,
        .escape_shell = o.escape_shell,
        .allow_abbrev = o.allow_abbrev,
        .raw_tab = o.raw_tab,
        .doc = docs.find(&docs.classes, name),
    };
}

pub const classes = [_]Spec{
    mk("alias", alias, .{ .resolve_macros = false }),
    mk("echo", echo, .{}),
    mk("cd", cdExec, .{ .tab = cdTab }),
    mk("chain", chain, .{ .resolve_macros = false }),
    mk("shell", shell, .{ .tab = shellTab, .escape_shell = true, .raw_tab = true }),
    mk("open_with", openWith, .{ .tab = executablesTab }),
    mk("set", set, .{ .tab = setTab }),
    mk("setlocal", setInPath, .{ .tab = setTab }),
    mk("setinpath", setInPath, .{ .tab = setTab }),
    mk("setinregex", setInRegex, .{ .tab = setTab }),
    mk("setintag", setInTag, .{ .tab = setTab }),
    mk("default_linemode", defaultLinemode, .{ .tab = linemodeTab }),
    mk("quit", quit, .{}),
    mk("quit!", quitBang, .{ .allow_abbrev = false }),
    mk("quitall", quitall, .{}),
    mk("quitall!", quitallBang, .{ .allow_abbrev = false }),
    mk("terminal", terminal, .{}),
    mk("delete", deleteCmd, .{ .tab = directoryContentTab, .allow_abbrev = false, .escape_shell = true }),
    mk("trash", trashCmd, .{ .tab = directoryContentTab, .allow_abbrev = false, .escape_shell = true }),
    mk("jump_non", jumpNon, .{}),
    mk("mark_tag", markTag, .{}),
    mk("unmark_tag", unmarkTag, .{}),
    mk("console", console, .{}),
    mk("load_copy_buffer", loadCopyBuffer, .{}),
    mk("save_copy_buffer", saveCopyBuffer, .{}),
    mk("mkdir", mkdirCmd, .{ .tab = directoryContentTab }),
    mk("touch", touch, .{ .tab = directoryContentTab }),
    mk("edit", edit, .{ .tab = directoryContentTab }),
    mk("eval", evalCmd, .{ .resolve_macros = false }),
    mk("rename", renameCmd, .{ .tab = directoryContentTab }),
    mk("rename_append", renameAppend, .{}),
    mk("chmod", chmod, .{}),
    mk("bulkrename", bulkrename, .{}),
    mk("relink", relink, .{ .tab = relinkTab }),
    mk("help", help, .{}),
    mk("copymap", copymap, .{}),
    mk("copycmap", copycmap, .{}),
    mk("copypmap", copypmap, .{}),
    mk("copytmap", copytmap, .{}),
    mk("unmap", unmap, .{}),
    mk("uncmap", uncmap, .{}),
    mk("cunmap", cunmap, .{}),
    mk("unpmap", unpmap, .{}),
    mk("punmap", punmap, .{}),
    mk("untmap", untmap, .{}),
    mk("tunmap", tunmap, .{}),
    mk("map", map, .{ .resolve_macros = false }),
    mk("cmap", cmap, .{ .resolve_macros = false }),
    mk("tmap", tmap, .{ .resolve_macros = false }),
    mk("pmap", pmap, .{ .resolve_macros = false }),
    mk("scout", scout, .{ .tab = scoutTab, .quick = scoutQuick, .cancel = clearTempFilter }),
    mk("narrow", narrow, .{}),
    mk("filter_inode_type", filterInodeType, .{}),
    mk("filter_stack", filterStack, .{ .quick = filterStackQuick, .cancel = clearTempFilter }),
    mk("grep", grep, .{}),
    mk("flat", flat, .{}),
    mk("reset_previews", resetPreviews, .{}),
    mk("stage", stage, .{}),
    mk("unstage", unstage, .{}),
    mk("prompt_metadata", promptMetadata, .{}),
    mk("meta", meta, .{ .tab = metaTab }),
    mk("linemode", linemode, .{ .tab = linemodeTab }),
    mk("yank", yank, .{ .tab = yankTab }),
    mk("paste_ext", pasteExt, .{}),
};

// ---------------------------------------------------------------------------
// helpers

fn has(flags: []const u8, c: u8) bool {
    return std.mem.findScalar(u8, flags, c) != null;
}

fn isWs(c: u8) bool {
    return commands.isSpace(c);
}

/// ranger reports exceptions raised by commands as
/// "Error in line `<line>':\n  <message>".
fn errorInLine(c: *const Cmd, comptime fmt: []const u8, args: anytype) error{Reported} {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch "error";
    c.fm.notifyBad("Error in line `{s}':\n  {s}", .{ c.line, msg });
    return error.Reported;
}

/// Python's os.path.expanduser for `~` and `~/...`.
fn expandUser(c: *const Cmd, p: []const u8) ![]const u8 {
    if (p.len == 0 or p[0] != '~') return p;
    return util.expandTilde(c.a, p, c.fm.home);
}

/// Python's os.path.expandvars ($NAME and ${NAME}; unknown ones stay).
pub fn expandVars(fm: *FM, a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, s, '$') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '$' or i + 1 >= s.len) {
            try out.append(a, s[i]);
            i += 1;
            continue;
        }
        var j = i + 1;
        var name: []const u8 = "";
        var end: usize = 0;
        if (s[j] == '{') {
            const close = std.mem.findScalarPos(u8, s, j + 1, '}') orelse {
                try out.append(a, s[i]);
                i += 1;
                continue;
            };
            name = s[j + 1 .. close];
            end = close + 1;
        } else {
            while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '_')) j += 1;
            name = s[i + 1 .. j];
            end = j;
        }
        if (name.len > 0) {
            if (fm.env.get(name)) |v| {
                try out.appendSlice(a, v);
                i = end;
                continue;
            }
        }
        try out.appendSlice(a, s[i..end]);
        i = end;
        if (end == i and name.len == 0) {
            try out.append(a, s[i]);
            i += 1;
        }
    }
    return out.items;
}

fn loadedThisdir(fm: *FM) ?*Directory {
    const d = fm.thisdir();
    return if (d.content_loaded) d else null;
}

/// Full paths of the selection (ranger's thistab.get_selection()).
fn selectionPaths(c: *const Cmd) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const d = loadedThisdir(c.fm) orelse return out.items;
    const sel = try d.selection(c.a);
    for (sel) |e| try out.append(c.a, try util.join(c.a, d.path, e.name));
    return out.items;
}

/// Names (relative paths) of the selection.
fn selectionNames(c: *const Cmd) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const d = loadedThisdir(c.fm) orelse return out.items;
    const sel = try d.selection(c.a);
    for (sel) |e| try out.append(c.a, e.name);
    return out.items;
}

fn refilter(fm: *FM, d: *Directory) void {
    d.filter_dirty = true;
    fm.refilterNow(d);
}

fn clearTempFilter(c: *Cmd) void {
    const d = c.fm.thisdir();
    d.setTempFilterRegex(null);
    refilter(c.fm, d);
}

/// Entries (directories and files) of a directory, sorted (os.walk order
/// sorted, like ranger's fallbacks). Null if it cannot be read.
fn listDir(a: Allocator, path: []const u8, dirs_only: bool) ?[]const []const u8 {
    const fd = sys.openDir(path) catch return null;
    defer sys.close(fd);
    var it = sys.DirIter.init(fd);
    var out: std.ArrayList([]const u8) = .empty;
    while (it.next() catch return null) |e| {
        if (dirs_only) {
            const is_dir = switch (e.dtype) {
                sys.DT_DIR => true,
                sys.DT_LNK, sys.DT_UNKNOWN => if (sys.statAt(fd, e.name, true)) |st| st.isDir() else |_| false,
                else => false,
            };
            if (!is_dir) continue;
        }
        out.append(a, a.dupe(u8, e.name) catch return null) catch return null;
    }
    std.mem.sort([]const u8, out.items, {}, lessStr);
    return out.items;
}

fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// Linemode names in ranger's order (FileSystemObject.linemode_dict).
const linemode_names = [_][]const u8{ "filename", "metatitle", "permissions", "fileinfo", "mtime", "sizemtime", "humanreadablemtime", "sizehumanreadablemtime" };

// ---------------------------------------------------------------------------
// alias, echo, chain

fn alias(c: *Cmd) !void {
    if (c.arg(1).len == 0 or c.arg(2).len == 0) {
        c.fm.notifyBad("Syntax: alias <newcommand> <oldcommand>", .{});
        return;
    }
    const full = c.rest(2);
    const target = commands.firstWord(full);
    if (!commands.commandExists(c.fm, target)) {
        c.fm.notifyBad("alias failed: No such command: {s}", .{target});
        return;
    }
    try c.fm.cmds.setAlias(c.fm.gpa, c.arg(1), full);
}

fn echo(c: *Cmd) !void {
    c.fm.notify("{s}", .{c.rest(1)});
}

fn chain(c: *Cmd) !void {
    const r = c.rest(1);
    if (std.mem.trim(u8, r, " \t\r\n\x0b\x0c").len == 0) {
        c.fm.notifyBad("Syntax: chain <command1>; <command2>; ...", .{});
        return;
    }
    var it = std.mem.splitScalar(u8, r, ';');
    while (it.next()) |part| {
        commands.executeConsole(c.fm, std.mem.trim(u8, part, " \t\r\n\x0b\x0c"), .{});
    }
}

// ---------------------------------------------------------------------------
// cd

fn cdExec(c: *Cmd) !void {
    const fm = c.fm;
    var dest: []const u8 = undefined;
    const a1 = c.arg(1);
    if (eql(u8, a1, "-r") or eql(u8, a1, "-e")) {
        c.shift();
        var p = c.rest(1);
        if (eql(u8, a1, "-e")) p = try expandVars(fm, c.a, p);
        const abs = try pypath.abspath(c.a, fm.thistab().path, p);
        var rb: [sys.PATH_MAX]u8 = undefined;
        dest = try c.a.dupe(u8, realpathLoose(abs, &rb));
        if (sys.isFile(dest)) {
            fm.selectFile(dest);
            return;
        }
    } else dest = c.rest(1);
    if (dest.len == 0) dest = "~";
    if (eql(u8, dest, "-")) {
        fm.enterBookmark('`');
    } else {
        _ = fm.cd(dest);
    }
}

/// os.path.realpath: resolves the longest existing prefix and keeps the rest.
fn realpathLoose(abs: []const u8, buf: *[sys.PATH_MAX]u8) []const u8 {
    if (sys.realpath(abs, buf)) |r| return r else |_| {}
    var head: []const u8 = abs;
    while (true) {
        const parent = util.dirname(head);
        if (parent.len == 0 or eql(u8, parent, head)) return abs;
        if (sys.realpath(parent, buf)) |r| {
            const rest = abs[parent.len..];
            if (r.len + rest.len > buf.len) return abs;
            var tmp: [sys.PATH_MAX]u8 = undefined;
            @memcpy(tmp[0..r.len], r);
            const n = r.len;
            var out_len = n;
            const skip: usize = if (eql(u8, r, "/") and rest.len > 0 and rest[0] == '/') 1 else 0;
            @memcpy(tmp[out_len .. out_len + rest.len - skip], rest[skip..]);
            out_len += rest.len - skip;
            @memcpy(buf[0..out_len], tmp[0..out_len]);
            return buf[0..out_len];
        } else |_| {}
        head = parent;
    }
}

const CdArgs = struct { start: []const u8, dest: []const u8, dest_abs: []const u8, ends_with_sep: bool };

fn cdTabArgs(c: *Cmd) !CdArgs {
    var start: []const u8 = undefined;
    var dest: []const u8 = undefined;
    if (eql(u8, c.arg(1), "-r")) {
        start = c.start(2);
        dest = c.rest(2);
    } else {
        start = c.start(1);
        dest = c.rest(1);
    }
    var dest_exp: []const u8 = "";
    if (dest.len > 0) {
        const sp = pypath.split(try expandUser(c, dest));
        if (sp.head.len > 0) {
            dest_exp = try pypath.join(c.a, try pypath.normpath(c.a, sp.head), sp.tail);
        } else dest_exp = sp.tail;
    }
    return .{
        .start = start,
        .dest = dest_exp,
        .dest_abs = try pypath.join(c.a, c.fm.thisdir().path, dest_exp),
        .ends_with_sep = dest.len > 0 and dest[dest.len - 1] == '/',
    };
}

fn cdTabMatch(fm: *FM, a: Allocator, user: []const u8, file: []const u8) bool {
    switch (fm.cfg.eff.cd_tab_case) {
        .insensitive => {
            const u = unicode.lowerDup(a, user) catch return false;
            const f = unicode.lowerDup(a, file) catch return false;
            return std.mem.startsWith(u8, f, u);
        },
        .smart => if (pypath.isLowerStr(user)) {
            const f = unicode.lowerDup(a, file) catch return false;
            return std.mem.startsWith(u8, f, user);
        },
        .sensitive => {},
    }
    return std.mem.startsWith(u8, file, user);
}

const PathsRel = struct { paths: std.ArrayList([]const u8), rel: []const u8 };

fn cdTabFuzzy(c: *Cmd, dest: []const u8, dest_abs: []const u8) !PathsRel {
    const a = c.a;
    var tokens: std.ArrayList([]const u8) = .empty;
    var basepath: []const u8 = dest_abs;
    while (true) {
        const old = basepath;
        const sp = pypath.split(basepath);
        basepath = sp.head;
        if (eql(u8, basepath, old)) break;
        if (sys.isDir(old) and !std.mem.startsWith(u8, sp.tail, ".")) {
            basepath = old;
            break;
        }
        try tokens.append(a, sp.tail);
    }
    // _tab_fuzzy_match
    if (tokens.items.len == 0) try tokens.append(a, "");
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.append(a, basepath);
    var matches: std.ArrayList([]const u8) = .empty;
    while (true) {
        const token = tokens.pop().?;
        matches = .empty;
        for (paths.items) |p| {
            const dirs = listDirUnsorted(a, p) orelse continue;
            for (dirs) |d| {
                if (cdTabMatch(c.fm, a, token, d)) try matches.append(a, try pypath.join(a, p, d));
            }
        }
        if (tokens.items.len == 0 or matches.items.len == 0) break;
        paths = matches;
    }
    if (!pypath.isabs(dest)) {
        const rel = c.fm.thisdir().path;
        var out: std.ArrayList([]const u8) = .empty;
        for (matches.items) |m| try out.append(a, try pypath.relpath(a, rel, try pypath.join(a, basepath, m), rel));
        return .{ .paths = out, .rel = rel };
    }
    return .{ .paths = matches, .rel = "" };
}

/// Subdirectories in directory order (os.walk's dirnames).
fn listDirUnsorted(a: Allocator, path: []const u8) ?[]const []const u8 {
    const fd = sys.openDir(path) catch return null;
    defer sys.close(fd);
    var it = sys.DirIter.init(fd);
    var out: std.ArrayList([]const u8) = .empty;
    while (it.next() catch return null) |e| {
        const is_dir = switch (e.dtype) {
            sys.DT_DIR => true,
            sys.DT_LNK, sys.DT_UNKNOWN => if (sys.statAt(fd, e.name, true)) |st| st.isDir() else |_| false,
            else => false,
        };
        if (is_dir) out.append(a, a.dupe(u8, e.name) catch return null) catch return null;
    }
    return out.items;
}

fn cdTab(c: *Cmd, _: isize) !TabResult {
    const a = c.a;
    const fm = c.fm;
    const args = try cdTabArgs(c);
    var pr: PathsRel = .{ .paths = .empty, .rel = "" };
    // _tab_paths
    if (args.dest.len == 0) {
        if (listDirUnsorted(a, args.dest_abs)) |dirs| {
            try pr.paths.appendSlice(a, dirs);
            pr.rel = args.dest_abs;
        }
    } else if (args.ends_with_sep) {
        if (listDirUnsorted(a, args.dest_abs)) |dirs| {
            for (dirs) |d| try pr.paths.append(a, try pypath.join(a, args.dest, d));
        }
    } else if (fm.cfg.eff.cd_tab_fuzzy) {
        pr = try cdTabFuzzy(c, args.dest, args.dest_abs);
    } else {
        // _tab_normal
        const dest_dir = pypath.dirname(args.dest);
        const dest_base = pypath.basename(args.dest);
        if (listDirUnsorted(a, pypath.dirname(args.dest_abs))) |dirs| {
            for (dirs) |d| {
                if (cdTabMatch(fm, a, dest_base, d)) try pr.paths.append(a, try pypath.join(a, dest_dir, d));
            }
        }
    }
    std.mem.sort([]const u8, pr.paths.items, {}, lessStr);
    if (fm.cfg.eff.cd_bookmarks) {
        fm.bookmarks.updateIfOutdated();
        var marks: std.ArrayList([]const u8) = .empty;
        for (fm.bookmarks.map.values()) |bpath| {
            for (pr.paths.items) |p| {
                const prefix = try std.mem.concat(a, u8, &.{ try pypath.join(a, pr.rel, p), "/" });
                if (!std.mem.startsWith(u8, bpath, prefix)) continue;
                try marks.append(a, if (pr.rel.len > 0) try pypath.relpath(a, fm.thisdir().path, bpath, pr.rel) else bpath);
            }
        }
        try pr.paths.insertSlice(a, 0, marks.items);
    }
    if (pr.paths.items.len == 0) return .none;
    if (pr.paths.items.len == 1) return .{ .line = try std.mem.concat(a, u8, &.{ args.start, pr.paths.items[0], "/" }) };
    var out: std.ArrayList([]const u8) = .empty;
    for (pr.paths.items) |p| try out.append(a, try std.mem.concat(a, u8, &.{ args.start, p, "/" }));
    return .{ .list = out.items };
}

// ---------------------------------------------------------------------------
// shell, open_with, terminal

fn shell(c: *Cmd) !void {
    var flags: []const u8 = "";
    var command: []const u8 = undefined;
    const a1 = c.arg(1);
    if (a1.len > 0 and a1[0] == '-') {
        flags = a1[1..];
        command = c.rest(2);
    } else command = c.rest(1);
    if (command.len > 0) c.fm.runShell(command, FM.ShellFlags.parse(flags));
}

/// Escapes macro characters in text inserted by completion.
fn pctEsc(a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, s, '%') == null) return s;
    return std.mem.replaceOwned(u8, a, s, "%", "%%");
}

fn shellTab(c: *Cmd, _: isize) !TabResult {
    const a = c.a;
    const fm = c.fm;
    const a1 = c.arg(1);
    const command = if (a1.len > 0 and a1[0] == '-') c.rest(2) else c.rest(1);
    const start = c.line[0 .. c.line.len - command.len];
    const last_space = std.mem.findScalarLast(u8, command, ' ') orelse {
        var out: std.ArrayList([]const u8) = .empty;
        for (try fm.rifle.executableNames(a)) |prog| {
            if (std.mem.startsWith(u8, prog, command)) try out.append(a, try std.mem.concat(a, u8, &.{ start, try pctEsc(a, prog), " " }));
        }
        return .{ .list = out.items };
    };
    if (last_space == command.len - 1) {
        const names = try selectionNames(c);
        if (names.len == 1) {
            var esc: std.ArrayList(u8) = .empty;
            try util.shellEscape(a, &esc, util.basename(names[0]));
            return .{ .line = try std.mem.concat(a, u8, &.{ c.line, try pctEsc(a, esc.items), " " }) };
        }
        return .{ .line = try std.mem.concat(a, u8, &.{ c.line, "%s " }) };
    }
    const sp = std.mem.findScalarLast(u8, c.line, ' ').?;
    const before_word = c.line[0..sp];
    const start_of_word = c.line[sp + 1 ..];
    var out: std.ArrayList([]const u8) = .empty;
    if (loadedThisdir(fm)) |d| {
        for (0..d.len()) |i| {
            var esc: std.ArrayList(u8) = .empty;
            try util.shellEscape(a, &esc, d.at(i).basename());
            const e2 = try pctEsc(a, esc.items);
            if (std.mem.startsWith(u8, e2, start_of_word)) try out.append(a, try std.mem.concat(a, u8, &.{ before_word, " ", e2 }));
        }
    }
    return .{ .list = out.items };
}

const allowed_flags = "cfrtCFRT";

fn isFlags(s: []const u8) bool {
    for (s) |ch| if (!has(allowed_flags, ch)) return false;
    return true;
}

fn isDigits(s: []const u8) bool {
    for (s) |ch| if (ch < '0' or ch > '9') return false;
    return true;
}

fn isApp(s: []const u8) bool {
    return !isFlags(s) and !(s.len > 0 and isDigits(s));
}

const AppFlagsMode = struct { app: []const u8 = "", flags: []const u8 = "", mode: []const u8 = "0" };

/// open_with's _get_app_flags_mode.
fn appFlagsMode(a: Allocator, s: []const u8) !AppFlagsMode {
    var r: AppFlagsMode = .{};
    const w = try commands.splitWords(a, s);
    if (w.len == 1) {
        if (isApp(w[0])) r.app = w[0] else if (isFlags(w[0])) r.flags = w[0] else if (isDigits(w[0])) r.mode = w[0];
    } else if (w.len == 2) {
        if (isApp(w[0])) {
            r.app = w[0];
            if (isFlags(w[1])) r.flags = w[1] else if (isDigits(w[1])) r.mode = w[1];
        } else if (isFlags(w[0])) {
            r.flags = w[0];
            if (isDigits(w[1])) r.mode = w[1];
        } else if (isDigits(w[0])) {
            r.mode = w[0];
            if (isFlags(w[1])) r.flags = w[1];
        }
    } else if (w.len >= 3) {
        if (isApp(w[0])) {
            r.app = w[0];
            if (isFlags(w[1])) {
                r.flags = w[1];
                if (isDigits(w[2])) r.mode = w[2];
            } else if (isDigits(w[1])) {
                r.mode = w[1];
                if (isFlags(w[2])) r.flags = w[2];
            }
        } else if (isFlags(w[0])) {
            r.flags = w[0];
            if (isDigits(w[1])) r.mode = w[1];
        } else if (isDigits(w[0])) {
            r.mode = w[0];
            if (isFlags(w[1])) r.flags = w[1];
        }
    }
    return r;
}

fn openWith(c: *Cmd) !void {
    const afm = try appFlagsMode(c.a, c.rest(1));
    const mode = std.fmt.parseInt(usize, if (afm.mode.len == 0) "0" else afm.mode, 10) catch std.math.maxInt(usize);
    const files = try selectionPaths(c);
    if (files.len == 0) return;
    _ = c.fm.executeFile(files, .{ .mode = mode, .label = if (afm.app.len > 0) afm.app else null, .flags = afm.flags });
}

fn executablesTab(c: *Cmd, _: isize) !TabResult {
    const a = c.a;
    var progs: std.ArrayList([]const u8) = .empty;
    for (try c.fm.rifle.executableNames(a)) |p| {
        if (std.mem.startsWith(u8, p, c.rest(1))) try progs.append(a, p);
    }
    if (progs.items.len == 0) return .none;
    if (progs.items.len == 1) return .{ .line = try std.mem.concat(a, u8, &.{ c.start(1), progs.items[0] }) };
    var out: std.ArrayList([]const u8) = .empty;
    for (progs.items) |p| try out.append(a, try std.mem.concat(a, u8, &.{ c.start(1), p }));
    return .{ .list = out.items };
}

fn terminal(c: *Cmd) !void {
    const fm = c.fm;
    var command: []const u8 = fm.env.get("TERMCMD") orelse fm.env.get("TERM") orelse "";
    const words = util.shellSplit(c.a, command) catch &.{};
    if (words.len == 0 or !fm.rifle.hasExecutable(words[0])) {
        command = "x-terminal-emulator";
        if (!fm.rifle.hasExecutable(command)) command = "xterm";
    }
    fm.runShell(command, .{ .f = true });
}

// ---------------------------------------------------------------------------
// settings

fn set(c: *Cmd) !void {
    const sl = c.parseSettingLine();
    if (sl.toggle) {
        actions_mod.toggleOption(c.fm, sl.name);
    } else {
        actions_mod.setOptionFromString(c.fm, sl.name, sl.value, null, null);
    }
}

/// Shifts past the `path=`/`re=` argument of setlocal & co. Returns the
/// path or pattern as written.
fn setlocalArg(c: *Cmd, names: []const []const u8) !?[]const u8 {
    const line = c.line;
    for ([_]u8{ '"', '\'' }) |q| {
        if (quotedArg(line, names, q)) |p| return try reShift(c, p);
    }
    // ^(?:names)=(.+?)$ on arg(1)
    const a1 = c.arg(1);
    for (names) |n| {
        if (a1.len > n.len + 1 and std.mem.startsWith(u8, a1, n) and a1[n.len] == '=') {
            return try reShift(c, a1[n.len + 1 ..]);
        }
    }
    return null;
}

fn reShift(c: *Cmd, path: []const u8) ![]const u8 {
    const eq = try std.mem.concat(c.a, u8, &.{ "=", path });
    const words = try commands.splitWords(c.a, eq);
    for (words) |_| c.shift();
    return expandUser(c, path);
}

/// `^set.+?\s+(?:names)=Q(.*?[^\\])Q` (setlocal's quoted path argument).
fn quotedArg(line: []const u8, names: []const []const u8, q: u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "set")) return null;
    var k: usize = 5;
    while (k < line.len) : (k += 1) {
        if (!isWs(line[k - 1])) continue;
        if (std.mem.findScalar(u8, line[3 .. k - 1], '\n') != null) return null;
        for (names) |n| {
            const rest = line[k..];
            if (rest.len < n.len + 2 or !std.mem.startsWith(u8, rest, n) or rest[n.len] != '=' or rest[n.len + 1] != q) continue;
            const s = k + n.len + 2;
            var m = s + 1;
            while (m < line.len) : (m += 1) {
                if (line[m - 1] == '\n') break;
                if (line[m] == q and line[m - 1] != '\\') return line[s..m];
            }
        }
    }
    return null;
}

const path_args = [_][]const u8{ "path", "pattern" };
const regex_args = [_][]const u8{ "regex", "re", "pattern" };

fn setInPath(c: *Cmd) !void {
    var arg = try setlocalArg(c, &path_args);
    if (arg == null) arg = c.fm.thisdir().path;
    const pattern = try std.mem.concat(c.a, u8, &.{ try regex.escape(c.a, arg.?), "$" });
    const sl = c.parseSettingLineV1();
    actions_mod.setOptionFromString(c.fm, sl.name, sl.value, pattern, null);
}

fn setInRegex(c: *Cmd) !void {
    var arg = try setlocalArg(c, &regex_args);
    if (arg == null) arg = c.fm.thisdir().path;
    const sl = c.parseSettingLineV1();
    actions_mod.setOptionFromString(c.fm, sl.name, sl.value, arg.?, null);
}

fn setInTag(c: *Cmd) !void {
    const tags = c.arg(1);
    c.shift();
    const sl = c.parseSettingLineV1();
    actions_mod.setOptionFromString(c.fm, sl.name, sl.value, null, tags);
}

fn setTab(c: *Cmd, _: isize) !TabResult {
    const a = c.a;
    const fm = c.fm;
    // setlocal & co.: complete the setting after the path/tag argument
    const name0 = c.spec.name;
    if (eql(u8, name0, "setlocal") or eql(u8, name0, "setinpath")) {
        _ = try setlocalArg(c, &path_args);
    } else if (eql(u8, name0, "setinregex")) {
        _ = try setlocalArg(c, &regex_args);
    } else if (eql(u8, name0, "setintag")) {
        if (c.argc() >= 3 or (c.argc() == 2 and c.line.len > 0 and isWs(c.line[c.line.len - 1]))) c.shift();
    }
    const sl = c.parseSettingLineV1();
    const fp = sl.firstpart;
    var out: std.ArrayList([]const u8) = .empty;
    if (sl.name.len == 0) {
        for (sortedSettingNames(a)) |n| try out.append(a, try std.mem.concat(a, u8, &.{ fp, n }));
        return .{ .list = out.items };
    }
    if (sl.value.len == 0 and !sl.name_complete) {
        for (sortedSettingNames(a)) |n| {
            if (std.mem.startsWith(u8, n, sl.name)) try out.append(a, try std.mem.concat(a, u8, &.{ fp, n }));
        }
        return .{ .list = out.items };
    }
    if (config.fieldIndex(sl.name) == null) return .none;
    if (sl.value.len == 0) {
        if (eql(u8, sl.name, "colorscheme")) {
            for (sortedSchemes(a)) |n| try out.append(a, try std.mem.concat(a, u8, &.{ fp, n }));
            return .{ .list = out.items };
        }
        var vb: [512]u8 = undefined;
        return .{ .line = try std.mem.concat(a, u8, &.{ fp, fm.cfg.format(sl.name, &vb) }) };
    }
    if (config.isBool(sl.name)) {
        const lv = try unicode.lowerDup(a, sl.value);
        if (std.mem.startsWith(u8, "true", lv)) return .{ .line = try std.mem.concat(a, u8, &.{ fp, "True" }) };
        if (std.mem.startsWith(u8, "false", lv)) return .{ .line = try std.mem.concat(a, u8, &.{ fp, "False" }) };
    }
    if (eql(u8, sl.name, "colorscheme")) {
        for (sortedSchemes(a)) |n| {
            if (std.mem.startsWith(u8, n, sl.value)) try out.append(a, try std.mem.concat(a, u8, &.{ fp, n }));
        }
        return .{ .list = out.items };
    }
    return .none;
}

fn sortedSettingNames(a: Allocator) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (config.names()) |n| list.append(a, n) catch return list.items;
    std.mem.sort([]const u8, list.items, {}, lessStr);
    return list.items;
}

fn sortedSchemes(a: Allocator) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (colorscheme.Scheme.names()) |n| list.append(a, n) catch return list.items;
    std.mem.sort([]const u8, list.items, {}, lessStr);
    return list.items;
}

// ---------------------------------------------------------------------------
// linemodes

fn defaultLinemode(c: *Cmd) !void {
    const fm = c.fm;
    if (c.args.len < 2) fm.notifyBad("Usage: default_linemode [path=<regexp> | tag=<tag(s)>] <linemode>", .{});
    const a1 = c.arg(1);
    var rule: commands.LinemodeRule = .{ .method = .always, .mode = null };
    errdefer {
        if (rule.re) |*r| r.deinit();
        fm.gpa.free(rule.tags);
    }
    if (std.mem.startsWith(u8, a1, "path=")) {
        rule.method = .path;
        rule.re = regex.Regex.compile(fm.gpa, a1[5..], false) catch |e| switch (e) {
            error.InvalidPattern => return errorInLine(c, "invalid regular expression: {s}", .{a1[5..]}),
            else => return e,
        };
        c.shift();
    } else if (std.mem.startsWith(u8, a1, "tag=")) {
        rule.method = .tag;
        rule.tags = try fm.gpa.dupe(u8, a1[4..]);
        c.shift();
    }
    const lmode = c.rest(1);
    rule.mode = std.meta.stringToEnum(dirmod.Linemode, lmode);
    if (rule.mode == null) {
        const all = try std.mem.join(c.a, "/", &linemode_names);
        fm.notifyBad("Invalid linemode: {s}; should be {s}", .{ lmode, all });
    }
    try fm.cmds.linemode_rules.insert(fm.gpa, 0, rule);
}

fn linemodeTab(c: *Cmd, _: isize) !TabResult {
    var out: std.ArrayList([]const u8) = .empty;
    for (linemode_names) |n| {
        if (std.mem.startsWith(u8, n, c.arg(1))) try out.append(c.a, try std.mem.concat(c.a, u8, &.{ c.arg(0), " ", n }));
    }
    return .{ .list = out.items };
}

fn linemode(c: *Cmd) !void {
    var mode = c.arg(1);
    if (eql(u8, mode, "normal")) mode = "filename";
    const lm = std.meta.stringToEnum(dirmod.Linemode, mode) orelse {
        c.fm.notifyBad("Unhandled linemode: `{s}'", .{mode});
        return;
    };
    c.fm.thisdir().linemode = lm;
}

// ---------------------------------------------------------------------------
// quitting

fn quit(c: *Cmd) !void {
    if (c.fm.tabs.count() >= 2) {
        c.fm.tabClose(null);
    } else if (c.fm.runner.count() > 0) {
        c.fm.notify("Not quitting: Tasks in progress: Use `quit!` to force quit", .{});
    } else c.fm.exit();
}

fn quitBang(c: *Cmd) !void {
    if (c.fm.tabs.count() >= 2) c.fm.tabClose(null) else c.fm.exit();
}

fn quitall(c: *Cmd) !void {
    if (c.fm.runner.count() > 0) {
        c.fm.notify("Not quitting: Tasks in progress: Use `quitall!` to force quit", .{});
    } else c.fm.exit();
}

fn quitallBang(c: *Cmd) !void {
    c.fm.exit();
}

// ---------------------------------------------------------------------------
// delete, trash

fn isDirectoryWithFiles(path: []const u8) bool {
    const st = sys.lstat(path) catch return false;
    if (!st.isDir()) return false;
    const fd = sys.openDir(path) catch return false;
    defer sys.close(fd);
    var it = sys.DirIter.init(fd);
    return (it.next() catch null) != null;
}

fn deleteCmd(c: *Cmd) !void {
    try deleteOrTrash(c, false);
}

fn trashCmd(c: *Cmd) !void {
    try deleteOrTrash(c, true);
}

fn deleteOrTrash(c: *Cmd, trash: bool) !void {
    const fm = c.fm;
    const a = c.a;
    var names: []const []const u8 = undefined;
    var paths: std.ArrayList([]const u8) = .empty;
    var many = false;
    const r = c.rest(1);
    if (r.len > 0) {
        const words = try util.shellSplit(a, r);
        if (words.len == 0) return;
        names = words;
        for (words) |w| {
            const p = try pypath.abspath(a, fm.thistab().path, w);
            if (trash and sys.lstat(p) == error.NotFound) {
                fm.notifyBad("No such file or directory: '{s}'", .{w});
                return;
            }
            try paths.append(a, p);
        }
        many = words.len > 1 or isDirectoryWithFiles(paths.items[0]);
    } else {
        const d = loadedThisdir(fm) orelse {
            fm.notifyBad("Error: no file selected for deletion!", .{});
            return;
        };
        const tf = d.current() orelse {
            fm.notifyBad("Error: no file selected for deletion!", .{});
            return;
        };
        names = try selectionNames(c);
        paths.items = @constCast(try selectionPaths(c));
        var pb: [sys.PATH_MAX]u8 = undefined;
        many = d.marked_count > 0 or isDirectoryWithFiles(d.entryPath(tf, &pb));
    }
    const s = &fm.cfg.eff;
    const confirm: config.ConfirmDelete = if (trash) switch (s.confirm_on_trash) {
        .like_delete => s.confirm_on_delete,
        .multiple => .multiple,
        .always => .always,
        .never => .never,
    } else s.confirm_on_delete;
    if (confirm != .never and (confirm != .multiple or many)) {
        const text = try std.fmt.allocPrint(a, "Confirm deletion of {d} items: {s} (y/N)", .{ names.len, try std.mem.join(a, ", ", names) });
        const payload = try std.mem.join(a, "\x00", paths.items);
        fm.console.ask(text, "nNyY", if (trash) .trash else .delete, payload);
        return;
    }
    if (trash) trashPaths(fm, paths.items) else deletePaths(fm, paths.items);
}

// ---------------------------------------------------------------------------
// selection helpers

fn jumpNon(c: *Cmd) !void {
    const pf = c.parseFlags();
    const reverse = has(pf.flags, 'r');
    const wrap = has(pf.flags, 'w');
    const d = loadedThisdir(c.fm) orelse return;
    const tf = d.current() orelse return;
    const n = d.len();
    var passed = false;
    var before: ?usize = null;
    var after: ?usize = null;
    for (0..n) |k| {
        const i = if (reverse) n - 1 - k else k;
        const e = d.at(i);
        if (e == tf) {
            passed = true;
            continue;
        }
        const non = if (!tf.is_dir) e.is_dir else !e.is_dir;
        if (passed) {
            if (non) {
                after = i;
                break;
            }
        } else if (before == null and non) before = i;
    }
    if (after) |i| {
        d.setPointer(i);
    } else if (wrap) {
        if (before) |i| d.setPointer(i);
    }
}

fn markTagImpl(c: *Cmd, do_mark: bool) !void {
    const fm = c.fm;
    const tags = try std.mem.replaceOwned(u8, c.a, c.rest(1), " ", "");
    const d = loadedThisdir(fm) orelse return;
    if (fm.tags.count() == 0 or d.len() == 0) return;
    for (0..d.len()) |i| {
        const e = d.at(i);
        var pb: [sys.PATH_MAX]u8 = undefined;
        const t = fm.tags.get(d.entryPath(e, &pb)) orelse continue;
        if (tags.len == 0 or has(tags, t)) d.setMark(e, do_mark);
    }
}

fn markTag(c: *Cmd) !void {
    try markTagImpl(c, true);
}

fn unmarkTag(c: *Cmd) !void {
    try markTagImpl(c, false);
}

fn narrow(c: *Cmd) !void {
    const fm = c.fm;
    const d = fm.thisdir();
    const narrow_mode = !std.ascii.eqlIgnoreCase(c.arg(1), "false");
    if (narrow_mode and d.content_loaded and d.marked_count > 0) {
        try d.setNarrow(try selectionNames(c));
    } else d.clearNarrow();
    refilter(fm, d);
}

fn filterInodeType(c: *Cmd) !void {
    const d = c.fm.thisdir();
    const arg = c.arg(1);
    var f: [3]u8 = .{ 0, 0, 0 };
    var n: usize = 0;
    for ("dfl") |t| {
        if (has(arg, t)) {
            f[n] = t;
            n += 1;
        }
    }
    // an argument without d, f or l hides everything (like ranger)
    if (n == 0 and arg.len > 0) f[0] = arg[0];
    d.inode_filter = f;
    refilter(c.fm, d);
}

// ---------------------------------------------------------------------------
// console

fn console(c: *Cmd) !void {
    var position: ?usize = null;
    var command = c.rest(1);
    const a1 = c.arg(1);
    if (std.mem.startsWith(u8, a1, "-p")) {
        command = c.rest(2);
        if (commands.parsePyInt(std.mem.trim(u8, a1[2..], " \t"))) |p| position = @intCast(@max(0, p));
    } else if (std.mem.startsWith(u8, a1, "-s")) {
        command = c.rest(3);
        const sentinel = c.arg(2);
        if (std.mem.find(u8, command, sentinel)) |pos| {
            command = try std.mem.concat(c.a, u8, &.{ command[0..pos], command[pos + sentinel.len ..] });
            position = unicode.cpCount(command[0..pos]);
        }
    }
    c.fm.openConsole(command, null, position);
}

// ---------------------------------------------------------------------------
// copy buffer

fn copyBufferPath(c: *Cmd) ?[]const u8 {
    if (c.fm.args.clean) return null;
    return std.fmt.allocPrint(c.a, "{s}/copy_buffer", .{c.fm.datadir}) catch null;
}

fn loadCopyBuffer(c: *Cmd) !void {
    const fm = c.fm;
    const p = copyBufferPath(c) orelse {
        fm.notifyBad("Cannot open copy_buffer", .{});
        return;
    };
    const data = sys.readFile(c.a, p, 64 << 20) catch {
        fm.notifyBad("Cannot open {s}", .{p});
        return;
    };
    fm.clearCopyBuffer();
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or !sys.exists(line)) continue;
        fm.bufferAdd(try pypath.abspath(c.a, fm.thistab().path, line));
    }
}

fn saveCopyBuffer(c: *Cmd) !void {
    const fm = c.fm;
    const p = copyBufferPath(c) orelse {
        fm.notifyBad("Cannot open copy_buffer", .{});
        return;
    };
    const text = try std.mem.join(c.a, "\n", fm.copy_buffer.keys());
    sys.writeFile(p, text) catch {
        fm.notifyBad("Cannot open {s}", .{p});
    };
}

// ---------------------------------------------------------------------------
// files

fn mkdirCmd(c: *Cmd) !void {
    const fm = c.fm;
    const path = try pypath.join(c.a, fm.thisdir().path, try expandUser(c, c.rest(1)));
    if (sys.lstat(path)) |_| {
        fm.notifyBad("file/directory exists!", .{});
        return;
    } else |_| {}
    sys.mkdirAll(path, 0o777) catch |e| return errorInLine(c, "{s}: '{s}'", .{ sys.describe(e), path });
    fm.markOutdated(util.dirname(path));
}

fn touch(c: *Cmd) !void {
    const fm = c.fm;
    const fname = try pypath.join(c.a, fm.thisdir().path, try expandUser(c, c.rest(1)));
    if (sys.lstat(fname)) |_| {
        fm.notifyBad("file/directory exists!", .{});
        return;
    } else |_| {}
    const dir = pypath.dirname(fname);
    if (sys.lstat(dir)) |_| {} else |_| {
        sys.mkdirAll(dir, 0o777) catch |e| return errorInLine(c, "{s}: '{s}'", .{ sys.describe(e), dir });
    }
    const fd = sys.open(fname, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o666) catch |e|
        return errorInLine(c, "{s}: '{s}'", .{ sys.describe(e), fname });
    sys.close(fd);
    fm.markOutdated(util.dirname(fname));
}

fn edit(c: *Cmd) !void {
    if (c.arg(1).len == 0) {
        actions_mod.editFilePath(c.fm, null);
    } else actions_mod.editFilePath(c.fm, c.rest(1));
}

fn evalCmd(c: *Cmd) !void {
    var code: []const u8 = undefined;
    var quiet = false;
    if (eql(u8, c.arg(1), "-q")) {
        code = c.rest(2);
        quiet = true;
    } else code = c.rest(1);
    pyeval.run(c.fm, code, quiet, c.quantifier);
}

fn renameCmd(c: *Cmd) !void {
    const fm = c.fm;
    const new_name = c.rest(1);
    if (new_name.len == 0) {
        fm.notifyBad("Syntax: rename <newname>", .{});
        return;
    }
    const d = loadedThisdir(fm) orelse return;
    const tf = d.current() orelse return;
    if (eql(u8, new_name, tf.name)) return;
    const new_abs = try pypath.abspath(c.a, d.path, new_name);
    if (sys.access(new_abs, sys.F_OK)) {
        fm.notifyBad("Can't rename: file already exists!", .{});
        return;
    }
    const old_abs = try util.join(c.a, d.path, tf.name);
    if (fm.rename(old_abs, new_name)) {
        if (fm.bookmarks.updatePath(old_abs, new_abs)) fm.bookmarks.save();
        if (eql(u8, pypath.dirname(new_abs), d.path)) d.pointToLater(pypath.basename(new_abs));
    }
}

fn renameAppend(c: *Cmd) !void {
    const fm = c.fm;
    const pf = c.parseFlags();
    const ext_all = has(pf.flags, 'a');
    const remove = has(pf.flags, 'r');
    const d = loadedThisdir(fm) orelse return;
    const tf = d.current() orelse return;
    const a = c.a;
    var relpath = try pctEsc(a, tf.name);
    const basename = try pctEsc(a, tf.basename());
    var pb: [sys.PATH_MAX]u8 = undefined;
    const dot = std.mem.findScalar(u8, basename, '.');
    if (dot == null or dot.? == 0 or sys.isDir(d.entryPath(tf, &pb))) {
        fm.openConsole(try std.mem.concat(a, u8, &.{ "rename ", relpath }), null, null);
        return;
    }
    const pos_ext_b = if (ext_all) dot.? else std.mem.findScalarLast(u8, basename, '.').?;
    const pos_ext = unicode.cpCount(basename[0..pos_ext_b]);
    var pos = unicode.cpCount(relpath) - unicode.cpCount(basename) + pos_ext;
    if (remove) {
        relpath = try std.mem.concat(a, u8, &.{ relpath[0 .. relpath.len - basename.len], basename[pos_ext_b..] });
        pos -= pos_ext;
    }
    fm.openConsole(try std.mem.concat(a, u8, &.{ "rename ", relpath }), null, 7 + pos);
}

/// Python's int(s, 8).
fn parseOctal(s_in: []const u8) ?i64 {
    var s = std.mem.trim(u8, s_in, " \t\r\n\x0b\x0c");
    var neg = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        neg = s[0] == '-';
        s = s[1..];
    }
    if (s.len >= 2 and s[0] == '0' and (s[1] == 'o' or s[1] == 'O')) {
        s = s[2..];
        if (s.len > 0 and s[0] == '_') s = s[1..];
    }
    if (s.len == 0 or s[0] == '_' or s[s.len - 1] == '_') return null;
    var v: i64 = 0;
    var prev_us = false;
    for (s) |ch| {
        if (ch == '_') {
            if (prev_us) return null;
            prev_us = true;
            continue;
        }
        prev_us = false;
        if (ch < '0' or ch > '7') return null;
        v = std.math.mul(i64, v, 8) catch return null;
        v += ch - '0';
    }
    return if (neg) -v else v;
}

fn chmod(c: *Cmd) !void {
    const fm = c.fm;
    var mode_str = c.rest(1);
    if (mode_str.len == 0) {
        const q = c.quantifier orelse {
            fm.notifyBad("Syntax: chmod <octal number> or specify a quantifier", .{});
            return;
        };
        mode_str = try std.fmt.allocPrint(c.a, "{d}", .{q});
    }
    const mode = parseOctal(mode_str) orelse -1;
    if (mode < 0 or mode > 0o777) {
        fm.notifyBad("Need an octal number between 0 and 777!", .{});
        return;
    }
    for (try selectionPaths(c)) |p| {
        sys.chmod(p, @intCast(mode)) catch |e| fm.notify("{s}: '{s}'", .{ sys.describe(e), p });
    }
    fm.thisdir().content_outdated = true;
}

/// A new empty file in $TMPDIR (tempfile.NamedTemporaryFile).
fn makeTempFile(c: *Cmd) ![]const u8 {
    const dir = c.fm.env.get("TMPDIR") orelse "/tmp";
    const chars = "abcdefghijklmnopqrstuvwxyz0123456789_";
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        var name: [11]u8 = undefined;
        @memcpy(name[0..3], "tmp");
        for (name[3..]) |*ch| ch.* = chars[c.fm.prng.random().uintLessThan(usize, chars.len)];
        const p = try std.fmt.allocPrint(c.a, "{s}/{s}", .{ dir, &name });
        const fd = sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600) catch |e| switch (e) {
            error.Exists => continue,
            else => return e,
        };
        sys.close(fd);
        return p;
    }
    return error.Exists;
}

fn bulkrename(c: *Cmd) !void {
    const fm = c.fm;
    const a = c.a;
    var flags = c.parseFlags().flags;
    if (flags.len == 0) flags = "w";
    const d = loadedThisdir(fm) orelse return;
    const filenames = try selectionNames(c);
    if (filenames.len == 0) return;

    const listpath = try makeTempFile(c);
    try sys.writeFile(listpath, try std.mem.join(a, "\n", filenames));
    _ = fm.executeFile(&.{listpath}, .{ .label = "editor" });
    const edited_list = sys.readFile(a, listpath, 64 << 20) catch "";
    sys.unlink(listpath) catch {};
    var new_names: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, edited_list, '\n');
    while (it.next()) |l| try new_names.append(a, l);
    const n = @min(filenames.len, new_names.items.len);
    var changed = false;
    for (0..n) |i| {
        if (!eql(u8, filenames[i], new_names.items[i])) changed = true;
    }
    if (!changed) {
        fm.notify("No renaming to be done!", .{});
        return;
    }

    var script: std.ArrayList(u8) = .empty;
    try script.appendSlice(a, "# This file will be executed when you close the editor.\n");
    try script.appendSlice(a, "# Please double-check everything, clear the file to abort.");
    var new_dirs: std.ArrayList([]const u8) = .empty;
    for (0..n) |i| {
        const old = filenames[i];
        const new = new_names.items[i];
        if (eql(u8, old, new)) continue;
        const base = pypath.split(new).head;
        if (base.len > 0 and !containsStr(new_dirs.items, base) and !sys.isDir(try pypath.join(a, d.path, base))) {
            try script.appendSlice(a, "\nmkdir -vp -- ");
            try util.shellEscape(a, &script, base);
            try new_dirs.append(a, base);
        }
        try script.appendSlice(a, "\nmv -vi -- ");
        try util.shellEscape(a, &script, old);
        try script.append(a, ' ');
        try util.shellEscape(a, &script, new);
    }
    try script.append(a, '\n');

    const cmdpath = try makeTempFile(c);
    defer sys.unlink(cmdpath) catch {};
    try sys.writeFile(cmdpath, script.items);
    _ = fm.executeFile(&.{cmdpath}, .{ .label = "editor" });
    const after = sys.readFile(a, cmdpath, 64 << 20) catch "";
    const script_was_edited = !eql(u8, after, script.items);
    fm.runArgv(&.{ "/bin/sh", cmdpath }, FM.ShellFlags.parse(flags), "bulkrename");
    fm.markOutdated(d.path);

    if (!script_was_edited) {
        var tags_changed = false;
        for (0..n) |i| {
            const old = filenames[i];
            const new = new_names.items[i];
            if (eql(u8, old, new)) continue;
            const oldpath = try std.mem.concat(a, u8, &.{ d.path, "/", old });
            const newpath = try std.mem.concat(a, u8, &.{ d.path, "/", new });
            if (fm.tags.get(oldpath)) |t| {
                fm.tags.remove(oldpath);
                fm.tags.add(newpath, t);
                tags_changed = true;
            }
        }
        if (tags_changed) fm.tags.save();
    } else fm.notify("files have not been retagged", .{});
}

fn containsStr(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (eql(u8, x, s)) return true;
    return false;
}

fn relink(c: *Cmd) !void {
    const fm = c.fm;
    const new_path = c.rest(1);
    const d = loadedThisdir(fm) orelse return;
    const tf = d.current() orelse return;
    if (new_path.len == 0) {
        fm.notifyBad("Syntax: relink <newpath>", .{});
        return;
    }
    if (!tf.is_link) {
        fm.notifyBad("{s} is not a symlink!", .{tf.name});
        return;
    }
    var pb: [sys.PATH_MAX]u8 = undefined;
    const path = try c.a.dupe(u8, d.entryPath(tf, &pb));
    const name = try c.a.dupe(u8, tf.name);
    var lb: [sys.PATH_MAX]u8 = undefined;
    if (sys.readlink(path, &lb)) |cur| {
        if (eql(u8, cur, new_path)) return;
    } else |_| {}
    blk: {
        sys.unlink(path) catch |e| {
            fm.notify("{s}: '{s}'", .{ sys.describe(e), path });
            break :blk;
        };
        sys.symlink(new_path, path) catch |e| fm.notify("{s}: '{s}' -> '{s}'", .{ sys.describe(e), new_path, path });
    }
    fm.reset();
    fm.thisdir().pointToLater(name);
}

fn relinkTab(c: *Cmd, n: isize) !TabResult {
    if (c.rest(1).len == 0) {
        const d = loadedThisdir(c.fm) orelse return .none;
        const tf = d.current() orelse return .none;
        var pb: [sys.PATH_MAX]u8 = undefined;
        var lb: [sys.PATH_MAX]u8 = undefined;
        const target = sys.readlink(d.entryPath(tf, &pb), &lb) catch return .none;
        return .{ .line = try std.mem.concat(c.a, u8, &.{ c.line, target }) };
    }
    return directoryContentTab(c, n);
}

/// ranger's _tab_directory_content.
fn directoryContentTab(c: *Cmd, _: isize) !TabResult {
    const fm = c.fm;
    const a = c.a;
    const cwd = fm.thisdir().path;
    var rel_dest = c.rest(1);
    if (std.mem.startsWith(u8, rel_dest, "~")) rel_dest = try expandUser(c, rel_dest);
    const abs_dest = try pypath.join(a, cwd, rel_dest);
    const abs_dirname = pypath.dirname(abs_dest);
    const rel_basename = pypath.basename(rel_dest);
    const rel_dirname = pypath.dirname(rel_dest);
    var names: std.ArrayList([]const u8) = .empty;
    const at_end = rel_dest.len == 0 or rel_dest[rel_dest.len - 1] == '/';
    const thisname: ?[]const u8 = if (fm.thisfile()) |e| e.basename() else null;
    if (at_end) {
        const key = try pypath.normpath(a, abs_dest);
        const dir = fm.findDir(key);
        if (dir != null and dir.?.content_loaded) {
            const dd = dir.?;
            for (0..dd.len()) |i| try names.append(a, dd.at(i).basename());
            rotateTo(names.items, thisname);
        } else {
            const all = listDir(a, abs_dest, false) orelse return .none;
            try names.appendSlice(a, all);
        }
    } else {
        const all = listDir(a, abs_dirname, false) orelse return .none;
        for (all) |nm| {
            if (std.mem.startsWith(u8, nm, rel_basename)) try names.append(a, nm);
        }
    }
    if (names.items.len == 0) return .none;
    if (names.items.len == 1) {
        const path = try pypath.join(a, rel_dirname, names.items[0]);
        const slash = if (sys.isDir(try pypath.join(a, cwd, path))) "/" else "";
        return .{ .line = try std.mem.concat(a, u8, &.{ c.start(1), path, slash }) };
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (names.items) |nm| try out.append(a, try std.mem.concat(a, u8, &.{ c.start(1), try pypath.join(a, rel_dirname, nm) }));
    return .{ .list = out.items };
}

fn rotateTo(names: [][]const u8, first: ?[]const u8) void {
    const f = first orelse return;
    for (names, 0..) |nm, i| {
        if (eql(u8, nm, f)) {
            std.mem.rotate([]const u8, names, i);
            return;
        }
    }
}

// ---------------------------------------------------------------------------
// help

fn help(c: *Cmd) !void {
    c.fm.console.ask("View [m]an page, [k]ey bindings, [c]ommands or [s]ettings? (press q to abort)", "mqkcs", .help, "");
}

// ---------------------------------------------------------------------------
// key bindings

fn copymapImpl(c: *Cmd, ctx: keys.Context) !void {
    const fm = c.fm;
    if (c.arg(1).len == 0 or c.arg(2).len == 0) {
        fm.notifyBad("Not enough arguments", .{});
        return;
    }
    const src = c.arg(1);
    for (c.args[@min(c.args.len, 2)..]) |target| {
        fm.keymaps.copy(ctx, src, target) catch |e| switch (e) {
            error.KeyNotFound => return errorInLine(c, "\"Tried to copy the keybinding `{s}', but it was not found.\"", .{src}),
            error.EmptyKey => {},
            else => return e,
        };
        fm.cmds.keymap_gen +%= 1;
    }
}

fn copymap(c: *Cmd) !void {
    try copymapImpl(c, .browser);
}
fn copycmap(c: *Cmd) !void {
    try copymapImpl(c, .console);
}
fn copypmap(c: *Cmd) !void {
    try copymapImpl(c, .pager);
}
fn copytmap(c: *Cmd) !void {
    try copymapImpl(c, .taskview);
}

fn unmapImpl(c: *Cmd, ctx: keys.Context) !void {
    for (c.args[@min(c.args.len, 1)..]) |k| {
        try c.fm.keymaps.unbind(ctx, k);
        c.fm.cmds.keymap_gen +%= 1;
    }
}

fn unmap(c: *Cmd) !void {
    try unmapImpl(c, .browser);
}
fn uncmap(c: *Cmd) !void {
    try unmapImpl(c, .console);
}
fn cunmap(c: *Cmd) !void {
    c.fm.notify("cunmap is deprecated in favor of uncmap!", .{});
    try unmapImpl(c, .console);
}
fn unpmap(c: *Cmd) !void {
    try unmapImpl(c, .pager);
}
fn punmap(c: *Cmd) !void {
    c.fm.notify("punmap is deprecated in favor of unpmap!", .{});
    try unmapImpl(c, .pager);
}
fn untmap(c: *Cmd) !void {
    try unmapImpl(c, .taskview);
}
fn tunmap(c: *Cmd) !void {
    c.fm.notify("tunmap is deprecated in favor of untmap!", .{});
    try unmapImpl(c, .taskview);
}

fn mapImpl(c: *Cmd, ctx: keys.Context) !void {
    const fm = c.fm;
    if (c.arg(1).len == 0 or c.arg(2).len == 0) {
        fm.notifyBad("Syntax: {s} <keysequence> <command>", .{c.spec.name});
        return;
    }
    fm.keymaps.bind(ctx, c.arg(1), c.rest(2)) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.EmptyKey => return,
    };
    fm.cmds.keymap_gen +%= 1;
}

fn map(c: *Cmd) !void {
    try mapImpl(c, .browser);
}
fn cmap(c: *Cmd) !void {
    try mapImpl(c, .console);
}
fn tmap(c: *Cmd) !void {
    try mapImpl(c, .taskview);
}
fn pmap(c: *Cmd) !void {
    try mapImpl(c, .pager);
}

// ---------------------------------------------------------------------------
// scout

/// scout's _build_regex. The caller owns the result.
fn scoutRegex(c: *Cmd, sf: Cmd.Flags) !regex.Regex {
    const gpa = c.fm.gpa;
    const a = c.a;
    const flags = sf.flags;
    var pattern = sf.rest;
    if (eql(u8, pattern, ".")) return regex.Regex.compile(gpa, "", false);
    var caret = false;
    var dollar = false;
    if (std.mem.startsWith(u8, pattern, "^")) {
        pattern = pattern[1..];
        caret = true;
    }
    if (std.mem.endsWith(u8, pattern, "$")) {
        pattern = pattern[0 .. pattern.len - 1];
        dollar = true;
    }
    var body: []const u8 = undefined;
    if (has(flags, 'r')) {
        body = pattern;
    } else if (has(flags, 'g')) {
        const e1 = try regex.escape(a, pattern);
        const e2 = try std.mem.replaceOwned(u8, a, e1, "\\*", ".*");
        body = try std.mem.replaceOwned(u8, a, e2, "\\?", ".");
    } else if (has(flags, 'l')) {
        var out: std.ArrayList(u8) = .empty;
        var it = unicode.Iterator{ .s = pattern };
        var first = true;
        var start: usize = 0;
        while (it.next()) |_| {
            const ch = pattern[start..it.i];
            start = it.i;
            if (!first) try out.appendSlice(a, ".*");
            first = false;
            try out.appendSlice(a, try regex.escape(a, ch));
        }
        body = out.items;
    } else body = try regex.escape(a, pattern);
    const src = try std.mem.concat(a, u8, &.{ if (caret) "^" else "", body, if (dollar) "$" else "" });
    const icase = has(flags, 'i') or (has(flags, 's') and pypath.isLowerStr(pattern));
    var re = regex.Regex.compile(gpa, src, icase) catch |e| switch (e) {
        error.InvalidPattern => return regex.Regex.compile(gpa, "", false),
        else => return e,
    };
    if (has(flags, 'v')) re.negate = true;
    return re;
}

/// scout's _count: 0, 1 or 2 (= more than one) matches; moves the cursor to
/// the first match when `move`.
fn scoutCount(c: *Cmd, sf: Cmd.Flags, re: *const regex.Regex, move: bool, offset: isize) usize {
    const d = loadedThisdir(c.fm) orelse return 0;
    const pattern = sf.rest;
    if (pattern.len == 0 or d.len() == 0) return 0;
    if (eql(u8, pattern, ".")) return 0;
    if (eql(u8, pattern, "..")) return 1;
    const n: isize = @intCast(d.len());
    const ptr: isize = @intCast(d.pointer);
    var count: usize = 0;
    var i: isize = offset;
    var k: isize = 0;
    while (k < n) : (k += 1) {
        const idx: usize = @intCast(@mod(ptr + offset + k, n));
        if (re.isMatch(d.at(idx).name)) {
            count += 1;
            if (move and count == 1) d.setPointer(@intCast(@mod(ptr + i, n)));
        }
        if (count > 1) return count;
        i += 1;
    }
    return count;
}

fn scout(c: *Cmd) !void {
    const fm = c.fm;
    const thisdir = fm.thisdir();
    const sf = c.parseFlags();
    const flags = sf.flags;
    const pattern = sf.rest;
    var re = try scoutRegex(c, sf);
    defer re.deinit();
    const count = scoutCount(c, sf, &re, true, 0);

    fm.thistab().setLastSearch(fm.gpa, .{ .re = try re.clone(fm.gpa) });
    fm.setSearchMethod("search", true);

    if ((has(flags, 'm') or has(flags, 'M')) and thisdir.content_loaded and thisdir.len() > 0) {
        const fi_m: isize = if (std.mem.findScalar(u8, flags, 'm')) |p| @intCast(p) else -1;
        const fi_M: isize = if (std.mem.findScalar(u8, flags, 'M')) |p| @intCast(p) else -1;
        const value = fi_m > fi_M;
        for (0..thisdir.len()) |i| {
            const e = thisdir.at(i);
            if (has(flags, 'f') or re.isMatch(e.name)) thisdir.setMark(e, value);
        }
    }
    if (has(flags, 'p')) {
        try thisdir.setNameFilterRegex(if (pattern.len > 0) try re.clone(fm.gpa) else null);
    }
    clearTempFilter(c);

    if (has(flags, 'e') or (has(flags, 'a') and count == 1)) {
        if (eql(u8, pattern, "..")) {
            _ = fm.cd(pattern);
        } else {
            fm.move(null, &.{.{ .key = "right", .value = "1" }}, true);
            if (c.quickly_executed) fm.blockInput(500);
        }
    }
    if (has(flags, 'k') and thisdir != fm.thisdir()) {
        if (pattern.len == 0) {
            fm.openConsole(c.line, null, null);
        } else fm.openConsole(c.line[0 .. c.line.len - pattern.len], null, null);
    }
    if (c.quickly_executed and thisdir != fm.thisdir() and !eql(u8, pattern, "..")) fm.blockInput(500);
}

fn scoutQuick(c: *Cmd) bool {
    const fm = c.fm;
    const sf = c.parseFlags();
    const asyoutype = has(sf.flags, 't');
    const d = fm.thisdir();
    var re = scoutRegex(c, sf) catch return false;
    defer re.deinit();
    if (has(sf.flags, 'f')) d.setTempFilterRegex(re.clone(fm.gpa) catch null);
    if (has(sf.flags, 'p') and asyoutype) d.setNameFilterRegex(re.clone(fm.gpa) catch null) catch {};
    if (has(sf.flags, 'f') or has(sf.flags, 'p')) refilter(fm, d);
    return scoutCount(c, sf, &re, asyoutype, 0) == 1 and has(sf.flags, 'a');
}

fn scoutTab(c: *Cmd, tabnum: isize) !TabResult {
    const sf = c.parseFlags();
    var re = try scoutRegex(c, sf);
    defer re.deinit();
    _ = scoutCount(c, sf, &re, true, tabnum);
    return .none;
}

// ---------------------------------------------------------------------------
// filter stack

fn filterStack(c: *Cmd) !void {
    const fm = c.fm;
    const d = fm.thisdir();
    const gpa = fm.gpa;
    const sub = c.arg(1);
    const stack = &d.filter_stack;
    if (eql(u8, sub, "add")) {
        const kind = c.arg(2);
        const r3 = c.rest(3);
        if (eql(u8, kind, "name") or eql(u8, kind, "mime")) {
            const f = d.newNameFilter(if (eql(u8, kind, "name")) .name else .mime, r3, false) catch |e| switch (e) {
                error.InvalidPattern => return errorInLine(c, "invalid regular expression: {s}", .{r3}),
                else => return e,
            };
            try d.pushFilter(f);
        } else if (eql(u8, kind, "hash")) {
            var pb: [sys.PATH_MAX]u8 = undefined;
            const fp: []const u8 = if (r3.len > 0) r3 else (fm.thisfilePath(&pb) orelse {
                fm.notifyBad("Error: No file selected for hashing!", .{});
                return;
            });
            const abs = try pypath.abspath(c.a, d.path, fp);
            const h = dirmod.hashFile(abs) orelse return errorInLine(c, "No such file or directory: '{s}'", .{abs});
            const f = try gpa.create(dirmod.Filter);
            f.* = .{ .kind = .hash, .text = try gpa.dupe(u8, fp), .digest = h.digest, .fsize = h.size };
            try d.pushFilter(f);
        } else if (eql(u8, kind, "duplicate") or eql(u8, kind, "unique")) {
            const unique = eql(u8, kind, "unique");
            const f = try gpa.create(dirmod.Filter);
            f.* = .{ .kind = if (unique) .unique else .duplicate };
            f.set = d.duplicateSets(unique) catch |e| {
                gpa.destroy(f);
                return e;
            };
            try d.pushFilter(f);
        } else if (eql(u8, kind, "type")) {
            if (r3.len != 1 or !has("dfl", r3[0])) return errorInLine(c, "'type'", .{});
            const f = try gpa.create(dirmod.Filter);
            f.* = .{ .kind = .type, .ftype = r3[0] };
            try d.pushFilter(f);
        } else if (eql(u8, kind, "or") or eql(u8, kind, "and")) {
            if (stack.items.len < 2) return errorInLine(c, "list index out of range", .{});
            const f = try gpa.create(dirmod.Filter);
            const b = stack.pop().?;
            const a_ = stack.pop().?;
            f.* = .{ .kind = if (eql(u8, kind, "or")) .@"or" else .@"and", .subs = .{ a_, b } };
            try d.pushFilter(f);
        } else if (eql(u8, kind, "not")) {
            if (stack.items.len < 1) return errorInLine(c, "pop from empty list", .{});
            const f = try gpa.create(dirmod.Filter);
            f.* = .{ .kind = .not, .subs = .{ stack.pop().?, null } };
            try d.pushFilter(f);
        } else return errorInLine(c, "'{s}'", .{kind});
    } else if (eql(u8, sub, "pop")) {
        const f = stack.pop() orelse return errorInLine(c, "pop from empty list", .{});
        f.destroy(gpa);
    } else if (eql(u8, sub, "decompose")) {
        const f = stack.pop() orelse return errorInLine(c, "pop from empty list", .{});
        switch (f.kind) {
            .@"or", .@"and", .not => {
                for (f.subs) |s| if (s) |p| try stack.append(gpa, p);
                f.subs = .{ null, null };
                f.destroy(gpa);
            },
            else => try stack.append(gpa, f),
        }
    } else if (eql(u8, sub, "clear")) {
        d.clearFilterStack();
    } else if (eql(u8, sub, "rotate")) {
        const a2 = c.arg(2);
        var k: i64 = 1;
        if (a2.len > 0) {
            k = commands.parsePyInt(std.mem.trim(u8, a2, " \t")) orelse
                return errorInLine(c, "invalid literal for int() with base 10: '{s}'", .{a2});
        } else if (c.quantifier) |q| {
            if (q != 0) k = q;
        }
        // stack[-k:] + stack[:-k]
        const n: i64 = @intCast(stack.items.len);
        const s: i64 = if (-k < 0) @max(0, n - k) else @min(-k, n);
        std.mem.rotate(*dirmod.Filter, stack.items, @intCast(s));
    } else if (eql(u8, sub, "show")) {
        var lines: std.ArrayList([]const u8) = .empty;
        try lines.append(c.a, "Filter stack: ");
        for (stack.items) |f| {
            var buf: [2048]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            f.describe(&w);
            try lines.append(c.a, try c.a.dupe(u8, w.buffered()));
        }
        fm.ui.openPagerLines(lines.items);
        fm.ui.pagerMove(null, &.{ .{ .key = "to", .value = "100" }, .{ .key = "percentage", .value = "true" } });
        return;
    } else {
        fm.notifyBad("Unknown subcommand: {s}", .{sub});
        return;
    }
    d.filter_dirty = true;
    clearTempFilter(c);
}

fn filterStackQuick(c: *Cmd) bool {
    if (std.mem.startsWith(u8, c.rest(1), "add name ")) {
        const fm = c.fm;
        const d = fm.thisdir();
        const re = regex.Regex.compile(fm.gpa, c.rest(3), false) catch regex.Regex.compile(fm.gpa, "", false) catch return false;
        d.setTempFilterRegex(re);
        refilter(fm, d);
    }
    return false;
}

// ---------------------------------------------------------------------------
// grep, flat, previews, version control

fn grep(c: *Cmd) !void {
    const r = c.rest(1);
    if (r.len == 0) return;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.a, &.{ "grep", "-n", "-e", r, "-r" });
    try argv.appendSlice(c.a, try selectionPaths(c));
    c.fm.runArgv(argv.items, .{ .p = true }, try std.mem.concat(c.a, u8, &.{ "grep ", r }));
}

fn flat(c: *Cmd) !void {
    const fm = c.fm;
    const level: i64 = commands.parsePyInt(std.mem.trim(u8, c.rest(1), " \t\r\n\x0b\x0c")) orelse
        (if (c.quantifier) |q| @as(i64, q) else {
            fm.notifyBad("Syntax: flat <level>", .{});
            return;
        });
    if (level < -1) fm.notifyBad("Need an integer number (-1, 0, 1, ...)", .{});
    const d = fm.thisdir();
    d.flat = std.math.cast(i32, level) orelse -1;
    fm.reloadCwd();
}

fn resetPreviews(c: *Cmd) !void {
    c.fm.previews.clear();
    c.fm.ui.images.forget();
}

/// The top of the git work tree containing `path`.
fn gitRoot(a: Allocator, path: []const u8) ?[]const u8 {
    var p: []const u8 = path;
    while (true) {
        const g = std.mem.concat(a, u8, &.{ p, if (eql(u8, p, "/")) "" else "/", ".git" }) catch return null;
        if (sys.exists(g)) return p;
        if (eql(u8, p, "/")) return null;
        p = util.dirname(p);
    }
}

fn vcsAction(c: *Cmd, comptime what: []const u8, git_args: []const []const u8) !void {
    const fm = c.fm;
    const root = if (fm.cfg.eff.vcs_aware) gitRoot(c.a, fm.thisdir().path) else null;
    const r = root orelse {
        fm.notify("Unable to " ++ what ++ " files: Not in repository", .{});
        return;
    };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.a, &.{ "git", "-C", r });
    try argv.appendSlice(c.a, git_args);
    try argv.append(c.a, "--");
    try argv.appendSlice(c.a, try selectionPaths(c));
    const code = fm.spawnEx(argv.items, .{ .devnull = true });
    if (code == null or code.? != 0) fm.notify("Unable to " ++ what ++ " files: git {s} failed", .{git_args[0]});
    fm.markOutdated(fm.thisdir().path);
}

fn stage(c: *Cmd) !void {
    try vcsAction(c, "stage", &.{ "add", "--all" });
}

fn unstage(c: *Cmd) !void {
    try vcsAction(c, "unstage", &.{"reset"});
}

// ---------------------------------------------------------------------------
// metadata

fn promptMetadata(c: *Cmd) !void {
    const fm = c.fm;
    const chain_ = &fm.cmds.prompt_chain;
    for (chain_.items) |k| fm.gpa.free(k);
    chain_.clearRetainingCapacity();
    for (c.args[@min(c.args.len, 1)..]) |k| try chain_.append(fm.gpa, try fm.gpa.dupe(u8, k));
    processMetaChain(c);
}

/// prompt_metadata's _process_command_stack: asks for the next key.
fn processMetaChain(c: *Cmd) void {
    const fm = c.fm;
    const key = fm.cmds.prompt_chain.pop() orelse return;
    defer fm.gpa.free(key);
    var pb: [sys.PATH_MAX]u8 = undefined;
    var existing: []const u8 = "";
    if (fm.thisfilePath(&pb)) |p| {
        if (fm.cmds.meta.lookup(fm.gpa, p, fm.cfg.eff.metadata_deep_search)) |m| existing = m.get(key) orelse "";
    }
    const text = std.fmt.allocPrint(c.a, "meta {s} {s}", .{ key, existing }) catch return;
    fm.openConsole(text, null, unicode.cpCount(text));
}

fn meta(c: *Cmd) !void {
    const fm = c.fm;
    const key = c.arg(1);
    const value = c.rest(2);
    for (try selectionPaths(c)) |p| {
        fm.cmds.meta.set(fm.gpa, p, key, value, fm.cfg.eff.metadata_deep_search) catch |e| {
            fm.notifyBad("Failed to write metadata: {s}", .{sys.describe(e)});
            break;
        };
    }
    processMetaChain(c);
}

fn metaTab(c: *Cmd, _: isize) !TabResult {
    const fm = c.fm;
    const a = c.a;
    var pb: [sys.PATH_MAX]u8 = undefined;
    const p = fm.thisfilePath(&pb) orelse return .{ .list = &.{} };
    const m = fm.cmds.meta.lookup(fm.gpa, p, fm.cfg.eff.metadata_deep_search) orelse return .{ .list = &.{} };
    const key = c.arg(1);
    if (m.get(key)) |v| {
        const one = try a.alloc([]const u8, 1);
        one[0] = try std.mem.concat(a, u8, &.{ c.arg(0), " ", key, " ", v });
        return .{ .list = one };
    }
    var ks: std.ArrayList([]const u8) = .empty;
    for (m.map.keys()) |k| try ks.append(a, k);
    std.mem.sort([]const u8, ks.items, {}, lessStr);
    var out: std.ArrayList([]const u8) = .empty;
    for (ks.items) |k| {
        if (std.mem.startsWith(u8, k, key)) try out.append(a, try std.mem.concat(a, u8, &.{ c.arg(0), " ", k }));
    }
    return .{ .list = out.items };
}

// ---------------------------------------------------------------------------
// yank, paste_ext

const yank_modes = [_][]const u8{ "dir", "name", "name_without_extension", "path" };

fn yank(c: *Cmd) !void {
    const fm = c.fm;
    const a = c.a;
    const mode = c.arg(1);
    if (mode.len > 0 and !containsStr(&yank_modes, mode)) return errorInLine(c, "'{s}'", .{mode});
    var items: std.ArrayList([]const u8) = .empty;
    for (try selectionPaths(c)) |p| {
        const base = util.basename(p);
        const v: []const u8 = if (mode.len == 0 or eql(u8, mode, "name"))
            base
        else if (eql(u8, mode, "name_without_extension"))
            base[0 .. base.len - util.splitExt(base).len]
        else if (eql(u8, mode, "dir"))
            util.dirname(p)
        else
            p;
        try items.append(a, v);
    }
    const text = try std.mem.join(a, "\n", items.items);
    const managers = [_][]const []const []const u8{
        &.{&.{"pbcopy"}},
        &.{ &.{"xclip"}, &.{ "xclip", "-selection", "clipboard" } },
        &.{ &.{"xsel"}, &.{ "xsel", "-b" } },
        &.{&.{"wl-copy"}},
    };
    for (managers) |cmds| {
        if (!fm.rifle.hasExecutable(cmds[0][0])) continue;
        for (cmds) |argv| _ = fm.pipeTo(argv, text);
        break;
    }
    // also through the terminal (works over ssh and without X clipboard tools)
    fm.ui.osc52(a, text);
}

fn yankTab(c: *Cmd, _: isize) !TabResult {
    var out: std.ArrayList([]const u8) = .empty;
    for (yank_modes) |m| try out.append(c.a, try std.mem.concat(c.a, u8, &.{ c.start(1), m }));
    return .{ .list = out.items };
}

fn pasteExt(c: *Cmd) !void {
    c.fm.pasteEx(false, false, null, true);
}

test "octal and app/flags/mode parsing" {
    const t = std.testing;
    try t.expectEqual(@as(?i64, 0o755), parseOctal("755"));
    try t.expectEqual(@as(?i64, 0o644), parseOctal(" 0o644 "));
    try t.expectEqual(@as(?i64, null), parseOctal("8"));
    try t.expectEqual(@as(?i64, null), parseOctal(""));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try appFlagsMode(a, "mplayer f 1");
    try t.expectEqualStrings("mplayer", r.app);
    try t.expectEqualStrings("f", r.flags);
    try t.expectEqualStrings("1", r.mode);
    r = try appFlagsMode(a, "atool 4");
    try t.expectEqualStrings("atool", r.app);
    try t.expectEqualStrings("4", r.mode);
    r = try appFlagsMode(a, "p");
    try t.expectEqualStrings("p", r.app);
    r = try appFlagsMode(a, "t");
    try t.expectEqualStrings("t", r.flags);
    try t.expectEqualStrings("", r.app);
    try t.expectEqualStrings("/a/b", quotedArg("setlocal path=\"/a/b\" x=y", &path_args, '"').?);
    try t.expectEqualStrings("my dir", quotedArg("setlocal path='my dir' x=y", &path_args, '\'').?);
    try t.expect(quotedArg("setlocal x=y", &path_args, '"') == null);
}
