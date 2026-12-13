//! ranger's FM actions (core/actions.py) as function commands: every one of
//! them can be bound to a key (`map J move down=5`), typed in the console
//! and called from `eval` as `fm.<name>(...)`. Arguments follow ranger's
//! FunctionCommand rules (see commands.FArgs).
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");
const unicode = @import("unicode.zig");
const term = @import("term.zig");
const config = @import("config.zig");
const keys = @import("keys.zig");
const regex = @import("regex.zig");
const dirmod = @import("dir.zig");
const fileops = @import("fileops.zig");
const persist = @import("persist.zig");
const commands = @import("commands.zig");
const fm_mod = @import("fm.zig");

const FM = fm_mod.FM;
const FArgs = commands.FArgs;
const Value = commands.Value;
const Action = commands.Action;
const Allocator = std.mem.Allocator;

pub const list = [_]Action{
    .{ .name = "exit", .f = exit },
    .{ .name = "reset", .f = reset },
    .{ .name = "change_mode", .f = changeMode },
    .{ .name = "set_option_from_string", .f = setOptionFromStringA },
    .{ .name = "toggle_visual_mode", .f = toggleVisualMode },
    .{ .name = "reload_cwd", .f = reloadCwd },
    .{ .name = "notify", .f = notify },
    .{ .name = "abort", .f = abort },
    .{ .name = "get_cumulative_size", .f = getCumulativeSize },
    .{ .name = "redraw_window", .f = redrawWindow },
    .{ .name = "open_console", .f = openConsole },
    .{ .name = "execute_console", .f = executeConsoleA },
    .{ .name = "source", .f = source },
    .{ .name = "execute_file", .f = executeFile },
    .{ .name = "move", .f = move },
    .{ .name = "move_parent", .f = moveParent },
    .{ .name = "select_file", .f = selectFile },
    .{ .name = "history_go", .f = historyGo },
    .{ .name = "scroll", .f = scroll },
    .{ .name = "enter_dir", .f = enterDir },
    .{ .name = "cd", .f = cd },
    .{ .name = "traverse", .f = traverse },
    .{ .name = "traverse_backwards", .f = traverseBackwards },
    .{ .name = "pager_move", .f = pagerMove },
    .{ .name = "taskview_move", .f = taskviewMove },
    .{ .name = "pause_tasks", .f = pauseTasks },
    .{ .name = "pager_close", .f = pagerClose },
    .{ .name = "taskview_open", .f = taskviewOpen },
    .{ .name = "taskview_close", .f = taskviewClose },
    .{ .name = "execute_command", .f = executeCommand },
    .{ .name = "edit_file", .f = editFile },
    .{ .name = "toggle_option", .f = toggleOptionA },
    .{ .name = "set_option", .f = setOption },
    .{ .name = "sort", .f = sort },
    .{ .name = "mark_files", .f = markFiles },
    .{ .name = "mark_in_direction", .f = markInDirection },
    .{ .name = "search_file", .f = searchFile },
    .{ .name = "search_next", .f = searchNext },
    .{ .name = "set_search_method", .f = setSearchMethod },
    .{ .name = "tag_toggle", .f = tagToggle },
    .{ .name = "tag_remove", .f = tagRemove },
    .{ .name = "tag_add", .f = tagAdd },
    .{ .name = "enter_bookmark", .f = enterBookmark },
    .{ .name = "set_bookmark", .f = setBookmark },
    .{ .name = "unset_bookmark", .f = unsetBookmark },
    .{ .name = "draw_bookmarks", .f = drawBookmarks },
    .{ .name = "hide_bookmarks", .f = hideBookmarks },
    .{ .name = "draw_possible_programs", .f = drawPossiblePrograms },
    .{ .name = "hide_console_info", .f = hideConsoleInfo },
    .{ .name = "display_command_help", .f = displayCommandHelp },
    .{ .name = "display_help", .f = displayHelpA },
    .{ .name = "display_log", .f = displayLog },
    .{ .name = "display_file", .f = displayFile },
    .{ .name = "scroll_preview", .f = scrollPreview },
    .{ .name = "tab_open", .f = tabOpen },
    .{ .name = "tab_close", .f = tabClose },
    .{ .name = "tab_restore", .f = tabRestore },
    .{ .name = "tab_move", .f = tabMove },
    .{ .name = "tab_new", .f = tabNew },
    .{ .name = "tab_shift", .f = tabShift },
    .{ .name = "tab_switch", .f = tabSwitch },
    .{ .name = "tabopen", .f = tabOpen },
    .{ .name = "tabclose", .f = tabClose },
    .{ .name = "tabrestore", .f = tabRestore },
    .{ .name = "tabmove", .f = tabMove },
    .{ .name = "tabnew", .f = tabNew },
    .{ .name = "tabshift", .f = tabShift },
    .{ .name = "tabswitch", .f = tabSwitch },
    .{ .name = "renumber_tabs", .f = renumberTabs },
    .{ .name = "dump_keybindings", .f = dumpKeybindingsA },
    .{ .name = "dump_commands", .f = dumpCommandsA },
    .{ .name = "dump_settings", .f = dumpSettingsA },
    .{ .name = "uncut", .f = uncut },
    .{ .name = "copy", .f = copy },
    .{ .name = "cut", .f = cut },
    .{ .name = "paste_symlink", .f = pasteSymlink },
    .{ .name = "paste_hardlink", .f = pasteHardlink },
    .{ .name = "paste_hardlinked_subtree", .f = pasteHardlinkedSubtree },
    .{ .name = "paste", .f = paste },
    .{ .name = "delete", .f = delete },
    .{ .name = "mkdir", .f = mkdir },
    .{ .name = "rename", .f = rename },
};

// ---------------------------------------------------------------------------
// helpers

fn badArgs(fm: *FM, comptime func: []const u8) error{Reported} {
    fm.notifyBad("Bad arguments for " ++ func, .{});
    return error.Reported;
}

/// Python's int() of an argument (ints, floats and numeric strings).
fn intArg(fa: *const FArgs, i: ?usize, name: []const u8) ?i64 {
    return fa.int(i, name);
}

/// Keyword arguments for Direction, from **kw and/or a `dirarg` dict.
fn dirKw(fa: *const FArgs, dict_name: []const u8) !?[]const @import("direction.zig").Direction.KV {
    if (fa.get(null, dict_name)) |v| switch (v) {
        .dict => |d| return try Value.toDirection(d, fa.a),
        .none => return null,
        else => return null,
    };
    return null;
}

/// ranger's settings type parsing + set_option_from_string.
pub fn setOptionFromString(fm: *FM, name: []const u8, value: []const u8, localpath: ?[]const u8, tags: ?[]const u8) void {
    if (config.fieldIndex(name) == null) {
        fm.notifyBad("The option named `{s}' does not exist", .{name});
        return;
    }
    const r = if (localpath) |lp|
        fm.cfg.setLocal(lp, name, value)
    else if (tags) |t|
        fm.cfg.setInTag(t, name, value)
    else
        fm.cfg.set(name, value);
    r catch |e| switch (e) {
        error.NoSuchSetting => fm.notifyBad("The option named `{s}' does not exist", .{name}),
        error.InvalidValue => fm.notifyBad("Invalid value `{s}' for option `{s}'!", .{ value, name }),
        error.InvalidRegex => fm.notifyBad("Invalid regular expression `{s}' for option `{s}'!", .{ value, name }),
        error.OutOfMemory => fm.notifyBad("Out of memory", .{}),
    };
    fm.applySettingChanges();
}

pub fn toggleOption(fm: *FM, name: []const u8) void {
    fm.cfg.toggle(name) catch |e| switch (e) {
        error.NoSuchSetting => fm.notifyBad("The option named `{s}' does not exist", .{name}),
        error.InvalidValue => {}, // ranger silently ignores non-toggleable options
        else => fm.notifyBad("{s}", .{sys.describe(e)}),
    };
    fm.applySettingChanges();
}

// ---------------------------------------------------------------------------
// actions

fn exit(fm: *FM, _: *const FArgs) !void {
    fm.exit();
}

fn reset(fm: *FM, _: *const FArgs) !void {
    fm.reset();
}

fn changeMode(fm: *FM, fa: *const FArgs) !void {
    const mode = fa.str(0, "mode") orelse {
        fm.notifyBad("Syntax: change_mode <mode>", .{});
        return;
    };
    if (std.mem.eql(u8, mode, "visual")) fm.changeMode(.visual) else if (std.mem.eql(u8, mode, "normal")) fm.changeMode(.normal);
}

fn setOptionFromStringA(fm: *FM, fa: *const FArgs) !void {
    const name = fa.str(0, "option_name") orelse return badArgs(fm, "set_option_from_string");
    const value = fa.str(1, "value") orelse return badArgs(fm, "set_option_from_string");
    setOptionFromString(fm, name, value, fa.str(2, "localpath"), fa.str(3, "tags"));
}

fn toggleVisualMode(fm: *FM, fa: *const FArgs) !void {
    fm.toggleVisualMode(fa.boolean(0, "reverse", false), fa.int(1, "narg") orelse fa.narg);
}

fn reloadCwd(fm: *FM, _: *const FArgs) !void {
    fm.reloadCwd();
}

fn notify(fm: *FM, fa: *const FArgs) !void {
    var text: std.ArrayList(u8) = .empty;
    // `:notify hello world` passes several words; join them like a sentence
    if (fa.get(null, "obj")) |v| {
        try text.appendSlice(fa.a, try v.toStr(fa.a));
    } else for (fa.pos, 0..) |v, i| {
        if (i > 0) try text.append(fa.a, ' ');
        try text.appendSlice(fa.a, try v.toStr(fa.a));
    }
    const bad = fa.boolean(null, "bad", false);
    fm.notifyEx(bad, "{s}", .{text.items});
    if (fa.float(null, "duration")) |d| {
        if (fm.msg) |*m| m.until_ms = sys.monoMs() + @as(i64, @intFromFloat(@max(0, d) * 1000));
    }
}

fn abort(fm: *FM, _: *const FArgs) !void {
    fm.abort();
}

fn getCumulativeSize(fm: *FM, _: *const FArgs) !void {
    fm.getCumulativeSize();
}

fn redrawWindow(fm: *FM, _: *const FArgs) !void {
    fm.ui.redrawWindow();
}

fn openConsole(fm: *FM, fa: *const FArgs) !void {
    const string = fa.str(0, "string") orelse "";
    const prompt = fa.str(1, "prompt");
    const pos: ?usize = if (fa.int(2, "position")) |p| @intCast(@max(0, p)) else null;
    fm.openConsole(string, prompt, pos);
}

fn executeConsoleA(fm: *FM, fa: *const FArgs) !void {
    var line: std.ArrayList(u8) = .empty;
    if (fa.get(null, "string")) |v| {
        try line.appendSlice(fa.a, try v.toStr(fa.a));
    } else for (fa.pos, 0..) |v, i| {
        if (i > 0) try line.append(fa.a, ' ');
        try line.appendSlice(fa.a, try v.toStr(fa.a));
    }
    const q: ?u32 = if (fa.int(null, "quantifier")) |n| @intCast(@max(0, n)) else null;
    commands.executeConsole(fm, line.items, .{ .quantifier = q });
}

fn source(fm: *FM, fa: *const FArgs) !void {
    const name = fa.str(0, "filename") orelse return badArgs(fm, "source");
    _ = commands.sourceFile(fm, name);
}

fn executeFile(fm: *FM, fa: *const FArgs) !void {
    var files: std.ArrayList([]const u8) = .empty;
    if (fa.get(null, "files")) |v| switch (v) {
        .list => |l| for (l) |x| try files.append(fa.a, try x.toStr(fa.a)),
        else => try files.append(fa.a, try v.toStr(fa.a)),
    } else for (fa.pos) |v| try files.append(fa.a, try v.toStr(fa.a));
    if (files.items.len == 0) return badArgs(fm, "execute_file");
    for (files.items) |*f| f.* = try util.resolve(fa.a, fm.thistab().path, f.*);
    const label = fa.str(null, "label") orelse fa.str(null, "app");
    const mode: usize = @intCast(@max(0, fa.int(null, "mode") orelse 0));
    _ = fm.executeFile(files.items, .{ .mode = mode, .label = label, .flags = fa.str(null, "flags") orelse "" });
}

fn move(fm: *FM, fa: *const FArgs) !void {
    const kw = try fa.directionKw(&.{"narg"});
    fm.move(fa.nargF() orelse fa.float(null, "narg"), kw, true);
}

fn moveParent(fm: *FM, fa: *const FArgs) !void {
    const n = fa.int(0, "n") orelse return badArgs(fm, "move_parent");
    fm.moveParent(n, fa.narg);
}

fn selectFile(fm: *FM, fa: *const FArgs) !void {
    const p = fa.str(0, "path") orelse return badArgs(fm, "select_file");
    fm.selectFile(p);
}

fn historyGo(fm: *FM, fa: *const FArgs) !void {
    const rel = fa.int(0, "relative") orelse return badArgs(fm, "history_go");
    fm.historyGo(@intCast(rel));
}

fn scroll(fm: *FM, fa: *const FArgs) !void {
    const rel = fa.int(0, "relative") orelse return badArgs(fm, "scroll");
    var b: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "{d}", .{rel}) catch "0";
    fm.move(null, &.{.{ .key = "down", .value = s }}, true);
}

fn enterDir(fm: *FM, fa: *const FArgs) !void {
    const p = fa.str(0, "path") orelse return badArgs(fm, "enter_dir");
    _ = fm.enterDir(p, fa.boolean(1, "remember", false), fa.boolean(2, "history", true));
}

fn cd(fm: *FM, fa: *const FArgs) !void {
    const p = fa.str(0, "path") orelse return badArgs(fm, "cd");
    _ = fm.enterDir(p, fa.boolean(1, "remember", true), true);
}

fn traverse(fm: *FM, _: *const FArgs) !void {
    fm.traverse();
}

fn traverseBackwards(fm: *FM, _: *const FArgs) !void {
    fm.traverseBackwards();
}

fn pagerMove(fm: *FM, fa: *const FArgs) !void {
    fm.ui.pagerMove(fa.nargF() orelse fa.float(null, "narg"), try fa.directionKw(&.{"narg"}));
}

fn taskviewMove(fm: *FM, fa: *const FArgs) !void {
    fm.ui.taskviewMove(fm, fa.nargF() orelse fa.float(null, "narg"), try fa.directionKw(&.{"narg"}));
}

fn pauseTasks(fm: *FM, _: *const FArgs) !void {
    if (fm.runner.togglePause()) fm.notify("Paused file operations", .{}) else fm.notify("Resumed file operations", .{});
}

fn pagerClose(fm: *FM, _: *const FArgs) !void {
    if (fm.ui.pager_visible) fm.ui.closePager();
}

fn taskviewOpen(fm: *FM, _: *const FArgs) !void {
    fm.ui.openTaskview();
}

fn taskviewClose(fm: *FM, _: *const FArgs) !void {
    fm.ui.closeTaskview();
}

fn executeCommand(fm: *FM, fa: *const FArgs) !void {
    const flags = fm_mod.FM.ShellFlags.parse(fa.str(null, "flags") orelse "");
    if (fa.get(0, "cmd")) |v| switch (v) {
        .list => |l| {
            var argv: std.ArrayList([]const u8) = .empty;
            for (l) |x| try argv.append(fa.a, try x.toStr(fa.a));
            if (argv.items.len == 0) return;
            fm.runArgv(argv.items, flags, argv.items[0]);
            return;
        },
        else => {},
    };
    var line: std.ArrayList(u8) = .empty;
    for (fa.pos, 0..) |v, i| {
        if (i > 0) try line.append(fa.a, ' ');
        try line.appendSlice(fa.a, try v.toStr(fa.a));
    }
    if (fa.get(null, "cmd")) |v| try line.appendSlice(fa.a, try v.toStr(fa.a));
    if (line.items.len == 0) return badArgs(fm, "execute_command");
    fm.runShell(line.items, flags);
}

pub fn editFilePath(fm: *FM, path: ?[]const u8) void {
    var pb: [sys.PATH_MAX]u8 = undefined;
    const p = path orelse (fm.thisfilePath(&pb) orelse return);
    const exp = util.expandTilde(fm.gpa, p, fm.home) catch return;
    defer fm.gpa.free(exp);
    const abs = util.resolve(fm.gpa, fm.thistab().path, exp) catch return;
    defer fm.gpa.free(abs);
    _ = fm.executeFile(&.{abs}, .{ .label = "editor" });
}

fn editFile(fm: *FM, fa: *const FArgs) !void {
    editFilePath(fm, fa.str(0, "file"));
}

fn toggleOptionA(fm: *FM, fa: *const FArgs) !void {
    const name = fa.str(0, "string") orelse return badArgs(fm, "toggle_option");
    toggleOption(fm, name);
}

fn setOption(fm: *FM, fa: *const FArgs) !void {
    const name = fa.str(0, "optname") orelse return badArgs(fm, "set_option");
    const v = fa.get(1, "value") orelse return badArgs(fm, "set_option");
    setOptionFromString(fm, name, try v.toStr(fa.a), null, null);
}

fn sort(fm: *FM, fa: *const FArgs) !void {
    if (fa.optBool(1, "reverse")) |r| setOptionFromString(fm, "sort_reverse", if (r) "True" else "False", null, null);
    if (fa.str(0, "func")) |f| setOptionFromString(fm, "sort", f, null, null);
}

fn markFiles(fm: *FM, fa: *const FArgs) !void {
    fm.markFiles(fa.boolean(0, "all", false), fa.boolean(1, "toggle", false), fa.optBool(2, "val"), fa.optBool(3, "movedown"), fa.narg orelse fa.int(4, "narg"));
}

fn markInDirection(fm: *FM, fa: *const FArgs) !void {
    const kw = (try dirKw(fa, "dirarg")) orelse try fa.directionKw(&.{ "val", "dirarg", "narg" });
    fm.markInDirection(fa.boolean(0, "val", true), kw);
}

fn searchFile(fm: *FM, fa: *const FArgs) !void {
    const text = fa.str(0, "text") orelse return badArgs(fm, "search_file");
    _ = fm.searchFile(text, @intCast(fa.int(1, "offset") orelse 1), fa.boolean(2, "regexp", true));
}

fn searchNext(fm: *FM, fa: *const FArgs) !void {
    _ = fm.searchNext(fa.str(0, "order"), @intCast(fa.int(1, "offset") orelse 1), fa.boolean(2, "forward", true));
}

fn setSearchMethod(fm: *FM, fa: *const FArgs) !void {
    const order = fa.str(0, "order") orelse return badArgs(fm, "set_search_method");
    fm.setSearchMethod(order, fa.boolean(1, "forward", true));
}

fn tagArg(fa: *const FArgs) ?u8 {
    const t = fa.str(0, "tag") orelse return null;
    if (t.len == 0) return null;
    return t[0];
}

fn pathsArg(fm: *FM, fa: *const FArgs) !?[]const []const u8 {
    const v = fa.get(1, "paths") orelse return null;
    var out: std.ArrayList([]const u8) = .empty;
    switch (v) {
        .none => return null,
        .list => |l| for (l) |x| try out.append(fa.a, try util.resolve(fa.a, fm.thistab().path, try x.toStr(fa.a))),
        else => try out.append(fa.a, try util.resolve(fa.a, fm.thistab().path, try v.toStr(fa.a))),
    }
    return out.items;
}

fn tagToggle(fm: *FM, fa: *const FArgs) !void {
    const value: ?bool = if (fa.get(2, "value")) |v| switch (v) {
        .boolean => |b| b,
        else => null,
    } else null;
    fm.tagToggle(tagArg(fa), try pathsArg(fm, fa), value, fa.optBool(3, "movedown"));
}

fn tagRemove(fm: *FM, fa: *const FArgs) !void {
    fm.tagToggle(tagArg(fa), try pathsArg(fm, fa), false, fa.optBool(2, "movedown"));
}

fn tagAdd(fm: *FM, fa: *const FArgs) !void {
    fm.tagToggle(tagArg(fa), try pathsArg(fm, fa), true, fa.optBool(2, "movedown"));
}

fn keyArg(fm: *FM, fa: *const FArgs, comptime func: []const u8) !u21 {
    const k = fa.str(0, "key") orelse return badArgs(fm, func);
    if (k.len == 0) return badArgs(fm, func);
    return unicode.decode(k, 0).cp;
}

fn enterBookmark(fm: *FM, fa: *const FArgs) !void {
    fm.enterBookmark(try keyArg(fm, fa, "enter_bookmark"));
}

fn setBookmark(fm: *FM, fa: *const FArgs) !void {
    const key = try keyArg(fm, fa, "set_bookmark");
    if (!persist.bookmarkAllowed(key)) return;
    fm.setBookmark(key, fa.str(1, "val"));
}

fn unsetBookmark(fm: *FM, fa: *const FArgs) !void {
    fm.unsetBookmark(try keyArg(fm, fa, "unset_bookmark"));
}

fn drawBookmarks(fm: *FM, _: *const FArgs) !void {
    fm.ui.draw_bookmarks = true;
}

fn hideBookmarks(fm: *FM, _: *const FArgs) !void {
    fm.ui.draw_bookmarks = false;
}

fn drawPossiblePrograms(fm: *FM, fa: *const FArgs) !void {
    var sel = try fm.selectionPaths(true);
    defer sel.deinit(fm.gpa);
    if (sel.items().len == 0) {
        fm.ui.hideInfo();
        return;
    }
    const matches = try fm.rifle.list(fa.a, sel.items()[0..1], null, true);
    if (matches.len == 0) return;
    var digits: usize = 1;
    for (matches) |m| {
        var b: [24]u8 = undefined;
        const ns = std.fmt.bufPrint(&b, "{d}", .{m.number}) catch continue;
        digits = @max(digits, ns.len);
    }
    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |l| fm.gpa.free(l);
        lines.deinit(fm.gpa);
    }
    for (matches) |m| {
        var b: [24]u8 = undefined;
        const num = std.fmt.bufPrint(&b, "{d}", .{m.number}) catch "";
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(fm.gpa);
        try line.appendNTimes(fm.gpa, ' ', digits - num.len);
        try line.print(fm.gpa, "{s} | {s}", .{ num, m.command });
        try lines.append(fm.gpa, try line.toOwnedSlice(fm.gpa));
    }
    fm.ui.setInfo(try lines.toOwnedSlice(fm.gpa));
}

fn hideConsoleInfo(fm: *FM, _: *const FArgs) !void {
    fm.ui.hideInfo();
}

fn displayCommandHelp(fm: *FM, fa: *const FArgs) !void {
    const name = commands.firstWord(fm.console.text());
    if (name.len == 0) {
        fm.notifyBad("Command not found!", .{});
        return;
    }
    const spec = commands.consoleSpec(fm, fa.a) catch |e| {
        switch (e) {
            error.Ambiguous => fm.notifyBad("Ambiguous command", .{}),
            error.OutOfMemory => return e,
            else => fm.notifyBad("Feature not available!", .{}),
        }
        return;
    };
    // an alias is a subclass in ranger, and docstrings are not inherited
    if (spec.doc.len == 0 or fm.cmds.aliases.contains(name)) {
        fm.notifyBad("Command has no docstring. Try using python without -OO", .{});
        return;
    }
    fm.ui.openPagerText(fm, spec.name, spec.doc, false);
}

fn displayHelpA(fm: *FM, _: *const FArgs) !void {
    displayHelp(fm);
}

fn displayLog(fm: *FM, fa: *const FArgs) !void {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(fa.a, "Message Log:\n");
    if (fm.log.items.len == 0) try text.appendSlice(fa.a, "No messages!\n");
    for (fm.log.items) |l| {
        try text.appendSlice(fa.a, l);
        try text.append(fa.a, '\n');
    }
    fm.ui.openPagerText(fm, "Message Log", text.items, false);
    fm.ui.pagerMove(null, &.{ .{ .key = "to", .value = "100" }, .{ .key = "percentage", .value = "true" } });
}

fn displayFile(fm: *FM, _: *const FArgs) !void {
    fm.displayFile();
}

fn scrollPreview(fm: *FM, fa: *const FArgs) !void {
    var lines = fa.int(0, "lines") orelse return badArgs(fm, "scroll_preview");
    if (fa.narg) |n| lines = n;
    fm.ui.scrollPreview(fm, lines);
}

fn tabName(fa: *const FArgs, i: usize, name: []const u8) ?i32 {
    const n = fa.int(i, name) orelse return null;
    return std.math.cast(i32, n);
}

fn tabOpen(fm: *FM, fa: *const FArgs) !void {
    const name = tabName(fa, 0, "name") orelse fa.narg orelse return badArgs(fm, "tab_open");
    fm.tabOpen(@intCast(name), fa.str(1, "path"));
}

fn tabClose(fm: *FM, fa: *const FArgs) !void {
    fm.tabClose(tabName(fa, 0, "name"));
}

fn tabRestore(fm: *FM, _: *const FArgs) !void {
    fm.tabRestore();
}

fn tabMove(fm: *FM, fa: *const FArgs) !void {
    if (fa.narg) |n| if (n != 0) return fm.tabOpen(@intCast(n), null);
    const offset = fa.int(0, "offset") orelse return badArgs(fm, "tab_move");
    fm.tabMove(@intCast(offset));
}

fn tabNew(fm: *FM, fa: *const FArgs) !void {
    const narg: ?i32 = if (fa.narg) |n| (if (n != 0) @intCast(n) else null) else null;
    fm.tabNew(fa.str(0, "path"), narg);
}

fn tabShift(fm: *FM, fa: *const FArgs) !void {
    fm.tabShift(@intCast(fa.int(0, "offset") orelse 0), tabName(fa, 1, "to"));
}

fn tabSwitch(fm: *FM, fa: *const FArgs) !void {
    const p = fa.str(0, "path") orelse return badArgs(fm, "tab_switch");
    fm.tabSwitch(p, fa.boolean(1, "create_directory", false));
}

fn renumberTabs(fm: *FM, _: *const FArgs) !void {
    fm.renumberTabs();
}

fn dumpKeybindingsA(fm: *FM, fa: *const FArgs) !void {
    var ctxs: std.ArrayList([]const u8) = .empty;
    for (fa.pos) |v| try ctxs.append(fa.a, try v.toStr(fa.a));
    dumpKeybindings(fm, ctxs.items);
}

fn dumpCommandsA(fm: *FM, _: *const FArgs) !void {
    dumpCommands(fm);
}

fn dumpSettingsA(fm: *FM, _: *const FArgs) !void {
    dumpSettings(fm);
}

fn uncut(fm: *FM, _: *const FArgs) !void {
    fm.uncut();
}

fn bufferMode(fm: *FM, fa: *const FArgs) !FM.BufferMode {
    const m = fa.str(0, "mode") orelse return .set;
    return std.meta.stringToEnum(FM.BufferMode, m) orelse {
        fm.notifyBad("Invalid copy mode: {s}", .{m});
        return error.Reported;
    };
}

fn copy(fm: *FM, fa: *const FArgs) !void {
    fm.copy(try bufferMode(fm, fa), fa.nargF() orelse fa.float(1, "narg"), try dirKw(fa, "dirarg"));
}

fn cut(fm: *FM, fa: *const FArgs) !void {
    fm.cut(try bufferMode(fm, fa), fa.nargF() orelse fa.float(1, "narg"), try dirKw(fa, "dirarg"));
}

fn pasteSymlink(fm: *FM, fa: *const FArgs) !void {
    fm.pasteLinks(if (fa.boolean(0, "relative", false)) .symlink_rel else .symlink_abs);
}

fn pasteHardlink(fm: *FM, _: *const FArgs) !void {
    fm.pasteLinks(.hardlink);
}

fn pasteHardlinkedSubtree(fm: *FM, _: *const FArgs) !void {
    fm.pasteLinks(.hardlink_tree);
}

fn paste(fm: *FM, fa: *const FArgs) !void {
    fm.pasteEx(fa.boolean(0, "overwrite", false), fa.boolean(1, "append", false), fa.str(2, "dest"), false);
}

fn delete(fm: *FM, fa: *const FArgs) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    if (fa.get(0, "files")) |v| switch (v) {
        .list => |l| for (l) |x| try paths.append(fa.a, try util.resolve(fa.a, fm.thistab().path, try x.toStr(fa.a))),
        .none => {},
        else => try paths.append(fa.a, try util.resolve(fa.a, fm.thistab().path, try v.toStr(fa.a))),
    };
    if (paths.items.len == 0) {
        var sel = try fm.selectionPaths(true);
        defer sel.deinit(fm.gpa);
        for (sel.items()) |p| try paths.append(fa.a, try fa.a.dupe(u8, p));
    }
    deletePaths(fm, paths.items);
}

fn mkdir(fm: *FM, fa: *const FArgs) !void {
    const name = fa.str(0, "name") orelse return badArgs(fm, "mkdir");
    fm.mkdir(name);
}

fn rename(fm: *FM, fa: *const FArgs) !void {
    const src = fa.str(0, "src") orelse return badArgs(fm, "rename");
    const dest = fa.str(1, "dest") orelse return badArgs(fm, "rename");
    _ = fm.rename(src, dest);
}

// ---------------------------------------------------------------------------
// deleting (shared with the `delete`/`trash` commands and their questions)

/// Short names for messages: relative to the current directory when inside it.
fn displayNames(fm: *FM, a: Allocator, paths: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const cwd = fm.thistab().path;
    for (paths, 0..) |p, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        if (util.isUnder(p, cwd)) {
            const off = if (std.mem.eql(u8, cwd, "/")) 1 else cwd.len + 1;
            try out.appendSlice(a, p[off..]);
        } else try out.appendSlice(a, p);
    }
    return out.items;
}

pub fn deletePaths(fm: *FM, paths: []const []const u8) void {
    if (paths.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(fm.gpa);
    defer arena.deinit();
    const names = displayNames(fm, arena.allocator(), paths) catch "";
    fm.notify("Deleting {s}!", .{names});
    fm.delete(paths);
}

pub fn trashPaths(fm: *FM, paths: []const []const u8) void {
    if (paths.len == 0) return;
    fm.trash(paths);
}

// ---------------------------------------------------------------------------
// dumps and help (shown in the built-in pager; ranger writes them to a
// temporary file and runs $PAGER)

pub fn dumpKeybindings(fm: *FM, contexts_in: []const []const u8) void {
    var arena = std.heap.ArenaAllocator.init(fm.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = [_][]const u8{ "browser", "console", "pager", "taskview" };
    const contexts = if (contexts_in.len == 0) all[0..] else contexts_in;
    var out: std.ArrayList(u8) = .empty;
    for (contexts) |name| {
        out.print(a, "Keybindings in `{s}'\n", .{name}) catch return;
        const ctx = std.meta.stringToEnum(keys.Context, name) orelse {
            out.appendSlice(a, "  None\n\n") catch return;
            continue;
        };
        var binds: std.ArrayList(keys.KeyMaps.Binding) = .empty;
        fm.keymaps.collect(fm.keymaps.root(ctx), a, &binds) catch return;
        for (binds.items) |b| {
            const w = unicode.width(b.keys);
            if (w < 12) out.appendNTimes(a, ' ', 12 - w) catch return;
            out.print(a, "{s} {s}\n", .{ b.keys, b.action }) catch return;
        }
        out.append(a, '\n') catch return;
    }
    fm.ui.openPagerText(fm, "Key bindings", out.items, false);
}

pub fn dumpCommands(fm: *FM) void {
    var arena = std.heap.ArenaAllocator.init(fm.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    var undocumented: std.ArrayList([]const u8) = .empty;
    const names = commands.allCommandNames(fm, a) catch return;
    for (names) |name| {
        const doc = if (fm.cmds.aliases.contains(name)) "" else if (commands.builtinSpec(name)) |sp| sp.doc else "";
        if (doc.len == 0) {
            undocumented.append(a, name) catch return;
            continue;
        }
        if (doc[0] != ':') continue;
        out.appendSlice(a, doc) catch return;
        out.appendSlice(a, "\n\n") catch return;
        out.appendNTimes(a, '-', 60) catch return;
        out.append(a, '\n') catch return;
    }
    if (undocumented.items.len > 0) {
        out.appendSlice(a, "Undocumented commands:\n\n") catch return;
        for (undocumented.items) |n| out.print(a, "    :{s}\n", .{n}) catch return;
    }
    fm.ui.openPagerText(fm, "Commands", out.items, false);
}

pub fn dumpSettings(fm: *FM) void {
    var arena = std.heap.ArenaAllocator.init(fm.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    for (config.names()) |n| names.append(a, n) catch return;
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    for (names.items) |n| {
        var vb: [512]u8 = undefined;
        var v = fm.cfg.format(n, &vb);
        var lb: [600]u8 = undefined;
        if (std.mem.eql(u8, n, "column_ratios")) {
            // Python prints the list
            var w = std.Io.Writer.fixed(&lb);
            w.writeByte('[') catch {};
            var it = std.mem.splitScalar(u8, v, ',');
            var first = true;
            while (it.next()) |part| {
                if (!first) w.writeAll(", ") catch {};
                first = false;
                w.writeAll(part) catch {};
            }
            w.writeByte(']') catch {};
            v = w.buffered();
        }
        if (n.len < 30) out.appendNTimes(a, ' ', 30 - n.len) catch return;
        out.print(a, "{s} = {s}\n", .{ n, v }) catch return;
    }
    fm.ui.openPagerText(fm, "Settings", out.items, false);
}

pub fn displayHelp(fm: *FM) void {
    fm.ui.openPagerText(fm, "zranger help", help_text, false);
    fm.ui.pager_embedded_help = false;
}

pub const help_text =
    \\ZRANGER(1)                      zranger manual                      ZRANGER(1)
    \\
    \\NAME
    \\       zranger - visual file manager (a port of ranger to Zig)
    \\
    \\SYNOPSIS
    \\       zranger [--version] [--help] [--debug] [--clean] [--confdir=directory]
    \\       [--datadir=directory] [--cachedir=directory] [--copy-config=which]
    \\       [--choosefile=target] [--choosefiles=target] [--choosedir=target]
    \\       [--selectfile=filepath] [--show-only-dirs] [--list-unused-keys]
    \\       [--list-tagged-files=tag] [--cmd=command] [path ...]
    \\
    \\DESCRIPTION
    \\       zranger is a console file manager with VI key bindings. It shows the
    \\       directory hierarchy in columns (the parent directory on the left,
    \\       the current one in the middle and a preview of the selected file or
    \\       directory on the right). It is configured exactly like ranger: the
    \\       files rc.conf, rifle.conf, bookmarks, tagged and history have the
    \\       same format and are read from ~/.config/zranger (or ~/.config/ranger
    \\       when zranger has no file of its own).
    \\
    \\       Differences to ranger: no Python is needed; directories are read,
    \\       sorted and previewed in background threads; previews of text (with
    \\       syntax highlighting), images (kitty, sixel, iTerm2 or unicode
    \\       half blocks), archives and binary files are built in; changes of
    \\       visible directories are noticed instantly (inotify); file
    \\       operations run in the background and can be paused or reordered
    \\       in the task view (w); the trash follows the freedesktop.org
    \\       specification.
    \\
    \\KEY BINDINGS
    \\       Key bindings are defined in rc.conf; ":dump_keybindings" (or "?k")
    \\       lists all of them. The most important ones:
    \\
    \\       h, j, k, l      Move left, down, up or right (right opens files)
    \\       gg, G           Go to the top/bottom of the list
    \\       J, K            Move half a page down/up
    \\       H, L            Go back/forward in the history
    \\       ], [            Move up/down in the parent directory
    \\       i               Show the file in the pager
    \\       E               Edit the file
    \\       r               Open the file with... (":open_with")
    \\       S               Open a shell in the current directory
    \\       :               Open the console;  ! / @ / s / # shell variants
    \\       /, n, N         Search (as a regular expression), next, previous
    \\       f               Find (open on unique match), zf filter
    \\       <space>         Mark the file, v invert marks, V visual mode
    \\       yy, dd, pp      Copy, cut and paste (po overwrites)
    \\       dD, dT          Delete, move to the trash
    \\       cw, a, A, I     Rename
    \\       m<key>, `<key>  Set and use bookmarks
    \\       t, ut           Tag and untag
    \\       z<key>          Toggle settings (zh hidden files, zi images ...)
    \\       o<key>          Change the sort order
    \\       gn, gc, <tab>   New tab, close tab, next tab; <a-N> open tab N
    \\       w               Task view (pause and reorder file operations)
    \\       q, Q            Quit (Q quits all tabs)
    \\
    \\COMMANDS
    \\       Every command of ranger is available. Type ":" to open the console;
    \\       <tab> completes command names, paths and settings. ":dump_commands"
    \\       (or "?c") lists all commands with their documentation.
    \\
    \\       Macros: %f (current file), %d (current directory), %s (selected
    \\       files), %p (their full paths), %t (tagged files), %c (copy buffer),
    \\       %1d..%9d, %D, %F, %S (other tabs), %space, %any, %any_path, %%.
    \\
    \\SETTINGS
    \\       ":set option=value" changes a setting, ":set option!" toggles it,
    \\       ":setlocal path=<path> option=value" sets it for one directory.
    \\       ":dump_settings" (or "?s") shows all settings with their values.
    \\       zranger adds: syntax_highlighting, preview_hex, watch_directories
    \\       and worker_threads; preview_images_method accepts auto, kitty,
    \\       sixel, iterm2 and halfblock.
    \\
    \\FILES
    \\       ~/.config/zranger/rc.conf      Commands executed at startup
    \\       ~/.config/zranger/rifle.conf   File opener rules
    \\       ~/.local/share/zranger/        bookmarks, tagged, history, tabs
    \\
    \\       "zranger --copy-config=all" writes the default configuration files.
    \\
    \\ENVIRONMENT
    \\       EDITOR, VISUAL, PAGER, SHELL, TERMCMD, XDG_CONFIG_HOME,
    \\       XDG_DATA_HOME, RANGER_LEVEL, RANGER_LOAD_DEFAULT_RC
    \\
;
