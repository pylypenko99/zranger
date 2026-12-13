//! zranger: a console file manager with VI key bindings (a port of ranger).
//!
//! Startup follows ranger's core/main.py: options, configuration, saved
//! tabs, then the event loop. Unlike ranger's loop, which polls the
//! keyboard with a timeout and does a slice of loading work in between,
//! this one sleeps until something happens: a key, a finished background
//! job, a file operation's progress, an inotify event or a signal.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const term = @import("term.zig");
const config = @import("config.zig");
const fm_mod = @import("fm.zig");
const commands = @import("commands.zig");
const actions = @import("actions.zig");
const signals = @import("signals.zig");
const pypath = @import("pypath.zig");

const FM = fm_mod.FM;
const Allocator = std.mem.Allocator;

const prog = "zranger";
const usage = "Usage: " ++ prog ++ " [options] [path]";

const Id = enum {
    version,
    help,
    debug,
    clean,
    logfile,
    cachedir,
    confdir,
    datadir,
    copy_config,
    choosefile,
    choosefiles,
    choosedir,
    selectfile,
    show_only_dirs,
    list_unused_keys,
    list_tagged_files,
    profile,
    cmd,
};

const Opt = struct { long: []const u8, short: u8 = 0, arg: bool = false, id: Id };

const options = [_]Opt{
    .{ .long = "version", .id = .version },
    .{ .long = "help", .short = 'h', .id = .help },
    .{ .long = "debug", .short = 'd', .id = .debug },
    .{ .long = "clean", .short = 'c', .id = .clean },
    .{ .long = "logfile", .arg = true, .id = .logfile },
    .{ .long = "cachedir", .arg = true, .id = .cachedir },
    .{ .long = "confdir", .short = 'r', .arg = true, .id = .confdir },
    .{ .long = "datadir", .arg = true, .id = .datadir },
    .{ .long = "copy-config", .arg = true, .id = .copy_config },
    .{ .long = "choosefile", .arg = true, .id = .choosefile },
    .{ .long = "choosefiles", .arg = true, .id = .choosefiles },
    .{ .long = "choosedir", .arg = true, .id = .choosedir },
    .{ .long = "selectfile", .arg = true, .id = .selectfile },
    .{ .long = "show-only-dirs", .id = .show_only_dirs },
    .{ .long = "list-unused-keys", .id = .list_unused_keys },
    .{ .long = "list-tagged-files", .arg = true, .id = .list_tagged_files },
    .{ .long = "profile", .id = .profile },
    .{ .long = "cmd", .arg = true, .id = .cmd },
};

const Cli = struct {
    args: fm_mod.Args = .{},
    version: bool = false,
    help: bool = false,
    copy_config: ?[]const u8 = null,
    list_tagged: ?[]const u8 = null,
    list_unused_keys: bool = false,
    profile: bool = false,
    logfile: ?[]const u8 = null,
};

fn out(s: []const u8) void {
    sys.writeAll(1, s) catch {};
}

fn err(s: []const u8) void {
    // Keep the test runner's output clean (the args test hits errors).
    if (builtin.is_test) return;
    sys.writeAll(2, s) catch {};
}

fn errPrint(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    err(std.fmt.bufPrint(&buf, fmt, args) catch return);
}

/// optparse's error output (exit status 2).
fn usageError(comptime fmt: []const u8, args: anytype) u8 {
    err(usage ++ "\n\n" ++ prog ++ ": error: ");
    errPrint(fmt, args);
    err("\n");
    return 2;
}

const ParseResult = union(enum) { ok: Cli, exit: u8 };

/// optparse semantics: interspersed options, `--opt=value` or `--opt value`,
/// unique prefixes of long options, clustered short options, `--`.
fn parseArgs(a: Allocator, argv: []const [:0]const u8) !ParseResult {
    var cli: Cli = .{};
    var cmds: std.ArrayList([]const u8) = .empty;
    var paths: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    var only_paths = false;
    while (i < argv.len) : (i += 1) {
        const arg: []const u8 = argv[i];
        if (only_paths or arg.len < 2 or arg[0] != '-') {
            try paths.append(a, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            only_paths = true;
            continue;
        }
        var opt: *const Opt = undefined;
        var value: ?[]const u8 = null;
        if (arg[1] == '-') {
            const body = arg[2..];
            const eq = std.mem.findScalar(u8, body, '=');
            const name = if (eq) |e| body[0..e] else body;
            if (eq) |e| value = body[e + 1 ..];
            var found: ?*const Opt = null;
            var matches: std.ArrayList([]const u8) = .empty;
            for (&options) |*o| {
                if (std.mem.eql(u8, o.long, name)) {
                    found = o;
                    matches.clearRetainingCapacity();
                    break;
                }
                if (name.len > 0 and std.mem.startsWith(u8, o.long, name)) {
                    found = o;
                    try matches.append(a, o.long);
                }
            }
            if (found == null) return .{ .exit = usageError("no such option: --{s}", .{name}) };
            if (matches.items.len > 1) {
                var list: std.ArrayList(u8) = .empty;
                for (matches.items, 0..) |m, k| {
                    if (k > 0) try list.appendSlice(a, ", ");
                    try list.print(a, "--{s}", .{m});
                }
                return .{ .exit = usageError("ambiguous option: --{s} ({s}?)", .{ name, list.items }) };
            }
            opt = found.?;
            if (!opt.arg and value != null) return .{ .exit = usageError("--{s} option does not take a value", .{opt.long}) };
            if (opt.arg and value == null) {
                if (i + 1 >= argv.len) return .{ .exit = usageError("--{s} option requires 1 argument", .{opt.long}) };
                i += 1;
                value = argv[i];
            }
            try apply(a, &cli, &cmds, opt.id, value);
            continue;
        }
        // clustered short options: -dc, -rDIR, -r DIR
        var k: usize = 1;
        while (k < arg.len) : (k += 1) {
            const ch = arg[k];
            var found: ?*const Opt = null;
            for (&options) |*o| {
                if (o.short == ch) found = o;
            }
            const o = found orelse return .{ .exit = usageError("no such option: -{c}", .{ch}) };
            if (o.arg) {
                if (k + 1 < arg.len) {
                    value = arg[k + 1 ..];
                } else {
                    if (i + 1 >= argv.len) return .{ .exit = usageError("-{c} option requires 1 argument", .{ch}) };
                    i += 1;
                    value = argv[i];
                }
                try apply(a, &cli, &cmds, o.id, value);
                break;
            }
            try apply(a, &cli, &cmds, o.id, null);
        }
    }
    cli.args.cmds = cmds.items;
    cli.args.paths = paths.items;
    return .{ .ok = cli };
}

fn apply(a: Allocator, cli: *Cli, cmds: *std.ArrayList([]const u8), id: Id, value: ?[]const u8) !void {
    const v = value orelse "";
    switch (id) {
        .version => cli.version = true,
        .help => cli.help = true,
        .debug => cli.args.debug = true,
        .clean => cli.args.clean = true,
        .logfile => cli.logfile = v,
        .cachedir => cli.args.cachedir = v,
        .confdir => cli.args.confdir = v,
        .datadir => cli.args.datadir = v,
        .copy_config => cli.copy_config = v,
        .choosefile => cli.args.choosefile = v,
        .choosefiles => cli.args.choosefiles = v,
        .choosedir => cli.args.choosedir = v,
        .selectfile => cli.args.selectfile = v,
        .show_only_dirs => cli.args.show_only_dirs = true,
        .list_unused_keys => cli.list_unused_keys = true,
        .list_tagged_files => cli.list_tagged = v,
        .profile => cli.profile = true,
        .cmd => try cmds.append(a, v),
    }
}

fn defaultDir(a: Allocator, env: *const std.process.Environ.Map, xdg: []const u8, fallback: []const u8) ![]const u8 {
    if (env.get(xdg)) |x| {
        if (x.len > 0 and x[0] == '/') return std.fmt.allocPrint(a, "{s}/" ++ prog, .{x});
    }
    return std.fmt.allocPrint(a, "{s}/{s}/" ++ prog, .{ env.get("HOME") orelse "/", fallback });
}

fn printHelp(a: Allocator, env: *const std.process.Environ.Map) !void {
    const cache = try defaultDir(a, env, "XDG_CACHE_HOME", ".cache");
    const conf = try defaultDir(a, env, "XDG_CONFIG_HOME", ".config");
    const data = try defaultDir(a, env, "XDG_DATA_HOME", ".local/share");
    const text = try std.fmt.allocPrint(a,
        \\{s}
        \\
        \\Options:
        \\  --version             show program's version number and exit
        \\  -h, --help            show this help message and exit
        \\  -d, --debug           activate debug mode
        \\  -c, --clean           don't touch/require any config files.
        \\  --logfile=file        log file to use, '-' for stderr
        \\  --cachedir=dir        change the cache directory. ({s})
        \\  -r dir, --confdir=dir
        \\                        change the configuration directory. ({s})
        \\  --datadir=dir         change the data directory. ({s})
        \\  --copy-config=which   copy the default configs to the local config
        \\                        directory. Possible values: all, rc, rifle
        \\  --choosefile=OUTFILE  Makes zranger act like a file chooser. When opening
        \\                        a file, it will quit and write the name of the
        \\                        selected file to OUTFILE.
        \\  --choosefiles=OUTFILE
        \\                        Makes zranger act like a file chooser for multiple
        \\                        files at once. When opening a file, it will quit
        \\                        and write the name of all selected files to
        \\                        OUTFILE.
        \\  --choosedir=OUTFILE   Makes zranger act like a directory chooser. When
        \\                        zranger quits, it will write the name of the last
        \\                        visited directory to OUTFILE
        \\  --selectfile=filepath
        \\                        Open zranger with supplied file selected.
        \\  --show-only-dirs      Show only directories, no files or links
        \\  --list-unused-keys    List common keys which are not bound to any action.
        \\  --list-tagged-files=tag
        \\                        List all files which are tagged with the given
        \\                        tag, default: *
        \\  --profile             Print statistics of CPU usage on exit.
        \\  --cmd=COMMAND         Execute COMMAND after the configuration has been
        \\                        read. Use this option multiple times to run
        \\                        multiple commands.
        \\
    , .{ usage, cache, conf, data });
    out(text);
}

fn printVersion(env: *const std.process.Environ.Map) void {
    var buf: [512]u8 = undefined;
    const locale = env.get("LC_ALL") orelse env.get("LC_CTYPE") orelse env.get("LANG") orelse "C";
    out(std.fmt.bufPrint(&buf, prog ++ " version: {s}\nZig version: {s}\nLocale: {s}\n", .{
        fm_mod.version, builtin.zig_version_string, locale,
    }) catch return);
}

// ---------------------------------------------------------------------------
// one-shot modes

/// ranger's copy_config_files.
fn copyConfig(fm: *FM, which: []const u8) void {
    if (fm.args.clean) {
        err("refusing to copy config files in clean mode\n");
        return;
    }
    const known = [_][]const u8{ "all", "rc", "rifle", "commands", "commands_full", "scope" };
    var is_known = false;
    for (known) |k| {
        if (std.mem.eql(u8, k, which)) is_known = true;
    }
    if (!is_known) {
        errPrint("Unknown config file `{s}'\n", .{which});
        return;
    }
    const all = std.mem.eql(u8, which, "all");
    if (all or std.mem.eql(u8, which, "rifle")) copyOne(fm, commands.default_rifle, "rifle.conf");
    if (all or std.mem.eql(u8, which, "rc")) copyOne(fm, commands.default_rc, "rc.conf");
    if (std.mem.eql(u8, which, "commands") or std.mem.eql(u8, which, "commands_full")) {
        err("zranger has no Python commands: every command is built in.\n");
    }
    if (std.mem.eql(u8, which, "scope")) {
        err("zranger has no scope.sh: previews are built in (see `set preview_script`).\n");
    }
    err("\n> Please note that configuration files may change as zranger evolves.\n" ++
        "  It's completely up to you to keep them up to date.\n");
    const env_v = fm.env.get("RANGER_LOAD_DEFAULT_RC") orelse "TRUE";
    if (!std.ascii.eqlIgnoreCase(env_v, "FALSE")) {
        err("\n> To stop zranger from loading \x1b[1mboth\x1b[0m the default and your custom rc.conf,\n" ++
            "  please set the environment variable \x1b[1mRANGER_LOAD_DEFAULT_RC\x1b[0m to \x1b[1mFALSE\x1b[0m.\n" ++
            "  This will avoid redundant loading of commands, settings, etc...\n");
    }
}

fn copyOne(fm: *FM, content: []const u8, name: []const u8) void {
    var pb: [sys.PATH_MAX]u8 = undefined;
    const dest = fm.confPath(&pb, name);
    if (sys.exists(dest)) {
        errPrint("already exists: {s}\n", .{dest});
        return;
    }
    errPrint("creating: {s}\n", .{dest});
    sys.mkdirAll(fm.confdir, 0o777) catch {
        out("This configuration directory could not be created:\n");
        out(fm.confdir);
        out("\nTo run zranger without the need for configuration\nfiles, use the --clean option.\n");
        sys.exit(1);
    };
    sys.writeFile(dest, content) catch |e| errPrint("  ERROR: {s}: '{s}'\n", .{ sys.describe(e), dest });
}

/// --list-tagged-files
fn listTagged(fm: *FM, tags: []const u8) u8 {
    if (fm.args.clean) {
        err("Can't access tag data in clean mode\n");
        return 1;
    }
    var pb: [sys.PATH_MAX]u8 = undefined;
    const path = fm.dataPath(&pb, "tagged");
    const data = sys.readFile(fm.gpa, path, 64 << 20) catch |e| {
        errPrint("Unable to open `tagged` data file: {s}: '{s}'\n", .{ sys.describe(e), path });
        return 1;
    };
    defer fm.gpa.free(data);
    var start: usize = 0;
    while (start < data.len) {
        const end = if (std.mem.findScalarPos(u8, data, start, '\n')) |e| e + 1 else data.len;
        const line = data[start..end];
        start = end;
        if (line.len > 2 and line[1] == ':') {
            if (std.mem.findScalar(u8, tags, line[0]) != null) out(line[2..]);
        } else if (line.len > 0 and std.mem.findScalar(u8, tags, '*') != null) {
            out(line);
        }
    }
    return 0;
}

/// --list-unused-keys: special keys and printable characters with no
/// binding at the top level of the browser key map.
fn listUnusedKeys(fm: *FM) void {
    const root = fm.keymaps.root(.browser);
    const named = [_][]const u8{
        "backspace", "delete",   "insert", "cr",   "space", "esc",   "down",  "up",
        "left",      "right",    "pagedown", "pageup", "home",  "end",   "tab",   "s-tab",
    };
    var buf: [64]u8 = undefined;
    for (named) |n| {
        const k = term.parseKeyName(n) orelse continue;
        if (root.get(k.bits()) == null) out(std.fmt.bufPrint(&buf, "<{s}>\n", .{n}) catch continue);
    }
    for (named) |n| {
        var kb: [32]u8 = undefined;
        const full = std.fmt.bufPrint(&kb, "a-{s}", .{n}) catch continue;
        const k = term.parseKeyName(full) orelse continue;
        if (root.get(k.bits()) == null) out(std.fmt.bufPrint(&buf, "<{s}>\n", .{full}) catch continue);
    }
    for ("abcdefghijklmnopqrstuvwxyz0123456789") |ch| {
        const k: term.Key = .{ .code = ch, .alt = true };
        if (root.get(k.bits()) == null) out(std.fmt.bufPrint(&buf, "<a-{c}>\n", .{ch}) catch continue);
    }
    for ("abcdefghijklmnopqrstuvwxyz") |ch| {
        const k = term.Key.ctrlKey(ch);
        if (root.get(k.bits()) == null) out(std.fmt.bufPrint(&buf, "<c-{c}>\n", .{ch}) catch continue);
    }
    for (1..25) |n| {
        const k: term.Key = .{ .code = term.K.f1 + @as(u21, @intCast(n - 1)) };
        if (root.get(k.bits()) == null) out(std.fmt.bufPrint(&buf, "<f{d}>\n", .{n}) catch continue);
    }
    for (33..127) |c| {
        const k: term.Key = .{ .code = @intCast(c) };
        if (root.get(k.bits()) == null) out(std.fmt.bufPrint(&buf, "{c}\n", .{@as(u8, @intCast(c))}) catch continue);
    }
}

// ---------------------------------------------------------------------------
// start paths

/// ranger's get_paths: file:// URLs are decoded; without paths, $PWD (if
/// it exists) or the home directory.
fn getPaths(a: Allocator, fm: *FM, given: []const []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (given.len > 0) {
        for (given) |p| {
            if (std.mem.startsWith(u8, p, "file://")) {
                var rest = p["file://".len..];
                // skip the host part, drop ;params ?query #fragment
                const slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
                rest = rest[slash..];
                if (std.mem.findAny(u8, rest, ";?#")) |e| rest = rest[0..e];
                try list.append(a, try percentDecode(a, rest));
            } else try list.append(a, p);
        }
    } else {
        const pwd = fm.env.get("PWD");
        if (pwd != null and pwd.?.len > 0 and sys.exists(pwd.?)) {
            try list.append(a, pwd.?);
        } else try list.append(a, fm.home);
    }
    return list.items;
}

fn percentDecode(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            const v = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch {
                try o.append(a, s[i]);
                continue;
            };
            try o.append(a, v);
            i += 2;
        } else try o.append(a, s[i]);
    }
    return o.items;
}

/// --choosefile & co. and the directories: absolute, and writable if they
/// exist (ranger's path_init).
fn pathInit(a: Allocator, cwd: []const u8, option: []const u8, value: []const u8) ![]const u8 {
    const path = try pypath.abspath(a, cwd, value);
    if (sys.exists(path) and !sys.access(path, sys.W_OK)) {
        errPrint("--{s} is not writable: {s}\n", .{ option, path });
        sys.exit(1);
    }
    return path;
}

// ---------------------------------------------------------------------------

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const a = init.arena.allocator();
    const env = init.environ_map;
    const argv = try init.minimal.args.toSlice(a);

    var cli = switch (try parseArgs(a, argv)) {
        .ok => |c| c,
        .exit => |code| return code,
    };
    if (cli.help) {
        try printHelp(a, env);
        return 0;
    }
    if (cli.version) {
        printVersion(env);
        return 0;
    }

    var cwd_buf: [sys.PATH_MAX]u8 = undefined;
    const cwd: []const u8 = sys.getcwd(&cwd_buf) catch (env.get("PWD") orelse "/");
    var clean_cache: ?[]const u8 = null;
    if (cli.args.clean) {
        // a throwaway cache directory, removed at exit
        const tmp = env.get("TMPDIR") orelse "/tmp";
        clean_cache = try std.fmt.allocPrint(a, "{s}/" ++ prog ++ "-cache-{d}", .{ tmp, sys.getpid() });
        cli.args.cachedir = clean_cache;
    } else {
        if (cli.args.cachedir) |v| cli.args.cachedir = try pathInit(a, cwd, "cachedir", v);
        if (cli.args.confdir) |v| cli.args.confdir = try pathInit(a, cwd, "confdir", v);
        if (cli.args.datadir) |v| cli.args.datadir = try pathInit(a, cwd, "datadir", v);
    }
    if (cli.args.choosefile) |v| cli.args.choosefile = try pathInit(a, cwd, "choosefile", v);
    if (cli.args.choosefiles) |v| cli.args.choosefiles = try pathInit(a, cwd, "choosefiles", v);
    if (cli.args.choosedir) |v| cli.args.choosedir = try pathInit(a, cwd, "choosedir", v);

    const fm = try FM.create(gpa, env, cli.args);
    defer fm.destroy();
    defer if (clean_cache) |c| removeFlatDir(c);

    if (cli.logfile) |lf| {
        if (std.mem.eql(u8, lf, "-")) {
            fm.log_fd = 2;
        } else {
            fm.log_fd = sys.open(lf, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o644) catch |e| blk: {
                errPrint("Unable to open log file {s}: {s}\n", .{ lf, sys.describe(e) });
                break :blk -1;
            };
        }
    }
    defer if (fm.log_fd > 2) sys.close(fm.log_fd);

    if (cli.copy_config) |which| {
        copyConfig(fm, which);
        return 0;
    }
    if (cli.list_tagged) |tags| return listTagged(fm, tags);

    // --selectfile: start in its directory
    var given: std.ArrayList([]const u8) = .empty;
    if (cli.args.selectfile) |sf| {
        const abs = try pypath.abspath(a, cwd, sf);
        fm.args.selectfile = abs;
        try given.append(a, pypath.dirname(abs));
    }
    try given.appendSlice(a, cli.args.paths);
    const paths = try getPaths(a, fm, given.items);
    var inaccessible: std.ArrayList(u8) = .empty;
    for (paths) |p| {
        const abs = try pypath.abspath(a, cwd, p);
        if (!sys.exists(abs)) {
            if (inaccessible.items.len > 0) try inaccessible.appendSlice(a, ", ");
            try inaccessible.appendSlice(a, p);
        }
    }
    if (inaccessible.items.len > 0) {
        errPrint("Inaccessible paths: {s}\n", .{inaccessible.items});
        return 1;
    }

    // The first tab exists while the configuration is read: commands like
    // `setlocal` look at the current directory.
    {
        const first = try pypath.abspath(a, cwd, paths[0]);
        const dir = if (sys.isDir(first)) first else pypath.dirname(first);
        const tab = try fm_mod.Tab.create(gpa, dir, fm_mod.histLen(fm.cfg.eff.max_history_size));
        try fm.tabs.put(gpa, 1, tab);
        fm.current_tab = 1;
    }

    commands.loadConfig(fm);
    fm.applySettingChanges();
    if (cli.args.show_only_dirs) actions.setOptionFromString(fm, "global_inode_type_filter", "d", null, null);

    if (cli.list_unused_keys) {
        listUnusedKeys(fm);
        return 0;
    }

    if (std.mem.eql(u8, fm.username, "root")) {
        actions.setOptionFromString(fm, "preview_files", "False", null, null);
        actions.setOptionFromString(fm, "use_preview_script", "False", null, null);
    }

    // tabs: the given paths, plus the ones saved by save_tabs_on_exit
    var start_paths: std.ArrayList([]const u8) = .empty;
    for (paths) |p| try start_paths.append(a, try pypath.abspath(a, cwd, p));
    var startup_index: isize = 0;
    if (!fm.args.clean) {
        sys.mkdirAll(fm.datadir, 0o777) catch {};
        var pb: [sys.PATH_MAX]u8 = undefined;
        const tabs_path = fm.dataPath(&pb, "tabs");
        if (fm.cfg.eff.save_tabs_on_exit and cli.args.paths.len == 0 and sys.exists(tabs_path)) {
            if (sys.readFile(a, tabs_path, 16 << 20)) |data| {
                const sep = std.mem.find(u8, data, "\x00\x00");
                const head = if (sep) |s| data[0..s] else data;
                const tail = if (sep) |s| data[s + 2 ..] else "";
                const startup_path = start_paths.orderedRemove(0);
                var it = std.mem.splitScalar(u8, head, 0);
                while (it.next()) |p| try start_paths.append(a, try pypath.abspath(a, cwd, p));
                if (fm.cfg.eff.filter_dead_tabs_on_startup) {
                    var k: usize = 0;
                    while (k < start_paths.items.len) {
                        if (sys.isDir(start_paths.items[k])) k += 1 else _ = start_paths.orderedRemove(k);
                    }
                }
                var found: ?usize = null;
                for (start_paths.items, 0..) |p, k| {
                    if (std.mem.eql(u8, p, startup_path)) {
                        found = k;
                        break;
                    }
                }
                if (found) |k| startup_index = @intCast(k) else try start_paths.insert(a, 0, startup_path);
                if (tail.len > 0) sys.writeFile(tabs_path, tail) catch {} else sys.unlink(tabs_path) catch {};
            } else |_| {}
        }
    }
    if (start_paths.items.len == 0) try start_paths.append(a, try pypath.abspath(a, cwd, paths[0]));

    // ranger's FM.initialize: one tab per start path, the first one current
    if (fm.tabs.fetchSwapRemove(1)) |kv| kv.value.destroy(gpa);
    for (start_paths.items, 1..) |p, n| {
        const tab = try fm_mod.Tab.create(gpa, p, fm_mod.histLen(fm.cfg.eff.max_history_size));
        try fm.tabs.put(gpa, @intCast(n), tab);
    }
    fm.current_tab = 1;
    fm.tags.load(if (fm.args.clean) null else fm.dataPath(&cwd_buf, "tagged"));
    var bb: [sys.PATH_MAX]u8 = undefined;
    fm.bookmarks.load(if (fm.args.clean) null else fm.dataPath(&bb, "bookmarks"));
    fm.bookmarks.save_backtick = fm.cfg.eff.save_backtick_bookmark;
    commands.reloadRifle(fm);
    commands.loadConsoleHistory(fm);
    {
        const tab = fm.thistab();
        const p = try a.dupe(u8, tab.path);
        if (!fm.tabEnterDir(tab, p, true)) _ = fm.tabEnterDir(tab, fm.home, true);
    }
    fm.tabMove(startup_index);

    try signals.install();
    fm.ui.start(fm) catch {
        err("Error: Must run " ++ prog ++ " from terminal\n");
        return 1;
    };

    if (fm.args.selectfile) |sf| fm.selectFile(sf);
    if (cli.args.cmds.len > 0) {
        const p = try a.dupe(u8, fm.thistab().path);
        _ = fm.enterDir(p, true, true);
        for (cli.args.cmds) |c| commands.executeConsole(fm, c, .{});
    }
    if (fm.level > 1) {
        switch (fm.cfg.eff.nested_ranger_warning) {
            .true => fm.notify("Warning: You're in a nested ranger instance!", .{}),
            .@"error" => fm.notifyBad("WARNING: You're in a nested ranger instance!!", .{}),
            else => {},
        }
    }

    loop(fm);

    fm.shutdown();
    fm.ui.stop();
    if (cli.profile) printProfile();
    return fm.exit_code;
}

fn removeFlatDir(path: []const u8) void {
    const fd = sys.openDir(path) catch return;
    var it = sys.DirIter.init(fd);
    while (it.next() catch null) |e| sys.unlinkAt(fd, e.name, false) catch {};
    sys.close(fd);
    sys.rmdir(path) catch {};
}

fn printProfile() void {
    var ru: std.os.linux.rusage = undefined;
    if (std.os.linux.getrusage(std.os.linux.rusage.SELF, &ru) != 0) return;
    var buf: [256]u8 = undefined;
    out(std.fmt.bufPrint(&buf, "user time: {d}.{d:0>3}s, system time: {d}.{d:0>3}s, max RSS: {d} KiB\n", .{
        ru.utime.sec, @divTrunc(ru.utime.usec, 1000), ru.stime.sec, @divTrunc(ru.stime.usec, 1000), ru.maxrss,
    }) catch return);
}

// ---------------------------------------------------------------------------
// event loop

fn loop(fm: *FM) void {
    const ui = &fm.ui;
    while (fm.running) {
        // results of background work
        _ = fm.pool.drain(fm);
        fm.onTasksFinished();
        if (ui.t.hasPending()) processEvents(fm);
        fm.tick();
        fm.applySettingChanges();
        if (!fm.running) break;

        ui.draw(fm);
        ui.flush();

        var fds: [5]sys.pollfd = undefined;
        var n: usize = 0;
        fds[n] = .{ .fd = ui.t.in_fd, .events = sys.POLL.IN, .revents = 0 };
        n += 1;
        for ([_]sys.fd_t{ fm.pool.wake_fd, fm.runner.wake_fd, fm.watcher.fd, signals.wake_fd }) |fd| {
            if (fd < 0) continue;
            fds[n] = .{ .fd = fd, .events = sys.POLL.IN, .revents = 0 };
            n += 1;
        }
        _ = sys.poll(fds[0..n], timeoutMs(fm)) catch {};

        const sig = signals.take();
        if (sig & signals.term != 0) break;
        if (sig & signals.cont != 0) ui.restoreAfterStop();
        if (sig & signals.winch != 0) ui.resize();
        if (sig & signals.int != 0) commands.handleKey(fm, term.Key.ctrlKey('c'));

        if (fds[0].revents & (sys.POLL.IN | sys.POLL.HUP | sys.POLL.ERR) != 0) {
            if (!ui.t.fill()) {
                // the terminal is gone (ranger exits when stdin closes)
                fm.exit();
                break;
            }
            processEvents(fm);
        }
    }
}

/// How long to sleep: short while something is loading or a file
/// operation runs (the throbber and progress bar move), else until the
/// message expires, the next directory poll or `idle_delay`.
fn timeoutMs(fm: *FM) i32 {
    if (fm.ui.t.hasPending()) return 0;
    const now = sys.monoMs();
    var t: i64 = std.math.clamp(@as(i64, fm.cfg.eff.idle_delay), 100, 25500);
    if (fm.pool.pending() > 0 or fm.runner.count() > 0) t = @min(t, 100);
    if (fm.msg) |m| t = @min(t, @max(0, m.until_ms - now) + 1);
    t = @min(t, @max(0, 1000 - (now - fm.last_poll_ms)) + 1);
    return @intCast(@max(0, t));
}

fn processEvents(fm: *FM) void {
    const t = &fm.ui.t;
    while (fm.running) {
        const ev = t.nextEvent() orelse break;
        switch (ev) {
            .key => |k| {
                // ranger's flushinput: drop keys typed ahead
                if (fm.cfg.eff.flushinput and !fm.console.visible) t.in_len = 0;
                if (sys.monoMs() < fm.block_input_until) continue;
                if (k.eql(term.Key.ctrlKey('z')) and !fm.console.visible and
                    fm.keymaps.root(.browser).get(k.bits()) == null)
                {
                    suspendSelf(fm);
                    continue;
                }
                commands.handleKey(fm, k);
            },
            .mouse => |m| {
                if (fm.cfg.eff.flushinput and !fm.console.visible) t.in_len = 0;
                fm.ui.handleMouse(fm, m);
            },
            .paste => |p| commands.handlePaste(fm, p),
            .focus_in, .focus_out, .reply => {},
        }
    }
}

/// Ctrl-Z: back to the shell until `fg` (ranger gets this from curses).
fn suspendSelf(fm: *FM) void {
    fm.ui.suspendTerminal();
    sys.kill(0, .TSTP) catch {};
    fm.ui.resumeTerminal();
}

test {
    _ = parseArgs;
}

test "args" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = [_][:0]const u8{ "zranger", "-dc", "--choose=x", "--cmd=set a b", "-r", "conf", "--sel", "f", "p1", "--", "-p2" };
    const r = try parseArgs(a, &argv);
    // --choose is ambiguous
    try std.testing.expect(r == .exit);
    const argv2 = [_][:0]const u8{ "zranger", "-dc", "--choosedir=x", "--cmd=set a b", "-rconf", "--sel", "f", "p1", "--", "-p2" };
    const cli = (try parseArgs(a, &argv2)).ok;
    try std.testing.expect(cli.args.debug and cli.args.clean);
    try std.testing.expectEqualStrings("x", cli.args.choosedir.?);
    try std.testing.expectEqualStrings("conf", cli.args.confdir.?);
    try std.testing.expectEqualStrings("f", cli.args.selectfile.?);
    try std.testing.expectEqual(@as(usize, 1), cli.args.cmds.len);
    try std.testing.expectEqual(@as(usize, 2), cli.args.paths.len);
    try std.testing.expectEqualStrings("-p2", cli.args.paths[1]);
}
