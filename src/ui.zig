//! The user interface: ranger's widgets (title bar, Miller columns or
//! multipane view, status bar, console, pager, task view, overlays) drawn into
//! a cell grid that is diffed against the terminal.
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");
const unicode = @import("unicode.zig");
const term = @import("term.zig");
const screen = @import("screen.zig");
const config = @import("config.zig");
const colorscheme = @import("colorscheme.zig");
const Ctx = colorscheme.Ctx;
const Style = screen.Style;
const dirmod = @import("dir.zig");
const keys = @import("keys.zig");
const fileops = @import("fileops.zig");
const preview = @import("preview.zig");
const imgview = @import("imgview.zig");
const timefmt = @import("timefmt.zig");
const Direction = @import("direction.zig").Direction;
const fm_mod = @import("fm.zig");
const FM = fm_mod.FM;
const Directory = dirmod.Directory;
const Entry = dirmod.Entry;
const commands = @import("commands.zig");
const Allocator = std.mem.Allocator;

pub const Rect = struct {
    x: usize = 0,
    y: usize = 0,
    w: usize = 0,
    h: usize = 0,

    pub fn contains(r: Rect, x: usize, y: usize) bool {
        return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
    }
};

const ColumnTarget = union(enum) {
    none,
    dir: *Directory,
    file: struct { dir: *Directory, entry: *Entry },
};

const Column = struct {
    rect: Rect = .{},
    level: i32 = 0,
    main: bool = false,
    visible: bool = true,
    /// multipane: the tab shown
    tab: ?i32 = null,
};

/// Text shown in the full-screen pager (help, logs, `p` flag output,
/// display_file).
pub const Pager = struct {
    text: ?*preview.Text = null,
    image_path: ?[]u8 = null,
    scroll_begin: usize = 0,
    startx: usize = 0,
    title: []u8 = &.{},

    fn clear(p: *Pager, gpa: Allocator) void {
        if (p.text) |t| t.release();
        p.text = null;
        if (p.image_path) |ip| gpa.free(ip);
        p.image_path = null;
        gpa.free(p.title);
        p.title = &.{};
        p.scroll_begin = 0;
        p.startx = 0;
    }

    fn lineCount(p: *const Pager) usize {
        return if (p.text) |t| t.lines.len else 0;
    }

    fn maxWidth(p: *const Pager) usize {
        return if (p.text) |t| t.max_width else 0;
    }
};

pub const UI = struct {
    gpa: Allocator,
    t: term.Terminal,
    scr: screen.Screen,
    active: bool = false,
    termsize: [2]usize = .{ 24, 80 },

    // overlays / views
    pager: Pager = .{},
    pager_visible: bool = false,
    pager_embedded_help: bool = false,
    taskview_visible: bool = false,
    taskview_pointer: usize = 0,
    taskview_scroll: usize = 0,
    draw_bookmarks: bool = false,
    draw_hints: bool = false,
    info_lines: ?[][]u8 = null,
    status_hint: ?[]u8 = null,

    // browser layout (recomputed on every draw)
    columns: [16]Column = @splat(.{}),
    n_columns: usize = 0,
    main_column: usize = 0,
    browser_rect: Rect = .{},
    is_collapsed: bool = false,
    old_collapse: bool = false,
    titlebar_parts: std.ArrayList(BarPart) = .empty,
    titlebar_arena: std.heap.ArenaAllocator,

    // preview column state
    preview_target: std.ArrayList(u8) = .empty,
    preview_scroll: usize = 0,

    images: imgview.Images,
    throbber_i: usize = 0,
    last_title: std.ArrayList(u8) = .empty,
    free_space_cache: struct { path: std.ArrayList(u8) = .empty, value: ?u64 = null, at: i64 = 0 } = .{},

    pub fn init(gpa: Allocator) UI {
        return .{
            .gpa = gpa,
            .t = term.Terminal.init(gpa),
            .scr = screen.Screen.init(gpa),
            .titlebar_arena = .init(gpa),
            .images = imgview.Images.init(gpa),
        };
    }

    pub fn deinit(ui: *UI) void {
        if (ui.active) ui.stop();
        ui.pager.clear(ui.gpa);
        ui.freeInfo();
        if (ui.status_hint) |h| ui.gpa.free(h);
        ui.titlebar_parts.deinit(ui.gpa);
        ui.titlebar_arena.deinit();
        ui.preview_target.deinit(ui.gpa);
        ui.last_title.deinit(ui.gpa);
        ui.free_space_cache.path.deinit(ui.gpa);
        ui.images.deinit();
        ui.scr.deinit();
        ui.t.deinit();
    }

    pub fn start(ui: *UI, fm: *FM) !void {
        try ui.t.open();
        ui.t.detectColors(fm.env);
        ui.t.mouse = fm.cfg.eff.mouse_enabled;
        ui.t.enter();
        ui.active = true;
        ui.t.queryGraphics();
        ui.scr.color_mode = if (ui.t.caps.truecolor) .truecolor else if (ui.t.caps.colors256) .ansi256 else .ansi16;
        ui.resize();
    }

    pub fn stop(ui: *UI) void {
        if (!ui.active) return;
        ui.images.clearAll(&ui.t);
        if (ui.t.title_saved) ui.t.write("\x1b[23;0t");
        ui.t.leave();
        ui.active = false;
    }

    /// Gives the terminal to a child program (ranger's ui.suspend()).
    pub fn suspendTerminal(ui: *UI) void {
        if (!ui.active) return;
        ui.images.clearAll(&ui.t);
        ui.t.leave();
    }

    /// Takes the terminal back after a child program exits.
    pub fn resumeTerminal(ui: *UI) void {
        if (!ui.active) return;
        ui.t.enter();
        ui.resize();
        ui.scr.invalidate();
        ui.images.forget();
    }

    /// After SIGCONT: the shell may have reset the terminal modes.
    pub fn restoreAfterStop(ui: *UI) void {
        if (!ui.active) return;
        ui.t.active = false;
        ui.t.enter();
        ui.resize();
        ui.scr.invalidate();
    }

    /// ranger's redraw_window (Ctrl-L): repaints everything.
    pub fn redrawWindow(ui: *UI) void {
        if (!ui.active) return;
        ui.resize();
        ui.scr.invalidate();
    }

    /// Puts text into the terminal's clipboard (OSC 52).
    pub fn osc52(ui: *UI, a: Allocator, text: []const u8) void {
        if (!ui.active) return;
        const enc = std.base64.standard.Encoder;
        const buf = a.alloc(u8, enc.calcSize(text.len)) catch return;
        ui.t.write("\x1b]52;c;");
        ui.t.write(enc.encode(buf, text));
        ui.t.write("\x07");
    }

    pub fn hasBrightColors(ui: *const UI) bool {
        return !ui.t.caps.is_linux_console;
    }

    pub fn colors256(ui: *const UI) bool {
        return ui.t.caps.colors256;
    }

    pub fn resize(ui: *UI) void {
        ui.t.updateSize();
        ui.termsize = .{ ui.t.rows, ui.t.cols };
        ui.scr.resize(ui.t.cols, ui.t.rows) catch {};
        ui.images.forget();
    }

    pub fn rows(ui: *const UI) usize {
        return ui.termsize[0];
    }

    pub fn cols(ui: *const UI) usize {
        return ui.termsize[1];
    }

    pub fn browserHeight(ui: *const UI) usize {
        return ui.termsize[0] -| 2;
    }

    fn freeInfo(ui: *UI) void {
        if (ui.info_lines) |lines| {
            for (lines) |l| ui.gpa.free(l);
            ui.gpa.free(lines);
        }
        ui.info_lines = null;
    }

    pub fn setInfo(ui: *UI, lines: [][]u8) void {
        ui.freeInfo();
        ui.info_lines = lines;
    }

    pub fn hideInfo(ui: *UI) void {
        ui.freeInfo();
    }

    pub fn setHint(ui: *UI, text: ?[]const u8) void {
        if (ui.status_hint) |h| ui.gpa.free(h);
        ui.status_hint = if (text) |t| ui.gpa.dupe(u8, t) catch null else null;
    }

    // ------------------------------------------------------------------
    // callbacks from the file manager

    pub fn onDirLoaded(ui: *UI, fm: *FM, d: *Directory) void {
        _ = ui;
        _ = fm;
        _ = d;
    }

    pub fn onCd(ui: *UI, fm: *FM) void {
        _ = fm;
        ui.draw_bookmarks = false;
    }

    pub fn onTabChange(ui: *UI, fm: *FM) void {
        _ = fm;
        ui.scr.invalidate();
        ui.images.forget();
    }

    pub fn onSettingsChanged(ui: *UI, fm: *FM, changed: config.FieldMask) void {
        const F = config.fieldIndexComptime;
        if (changed.isSet(F("mouse_enabled"))) ui.t.setMouse(fm.cfg.eff.mouse_enabled);
        if (changed.isSet(F("draw_borders")) or changed.isSet(F("viewmode")) or changed.isSet(F("column_ratios")) or
            changed.isSet(F("status_bar_on_top")) or changed.isSet(F("padding_right")))
        {
            ui.scr.invalidate();
            ui.images.forget();
        }
        if (changed.isSet(F("update_title")) and !fm.cfg.eff.update_title) ui.last_title.clearRetainingCapacity();
    }

    // ------------------------------------------------------------------
    // pager

    pub fn openPagerText(ui: *UI, fm: *FM, title: []const u8, text: []const u8, ansi: bool) void {
        _ = ansi;
        ui.pager.clear(ui.gpa);
        ui.pager.text = preview.Text.fromAnsi(ui.gpa, text, fm.cfg.eff.wrap_plaintext_previews) catch null;
        ui.pager.title = ui.gpa.dupe(u8, title) catch &.{};
        ui.openPager();
    }

    pub fn openPagerLines(ui: *UI, lines: []const []const u8) void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(ui.gpa);
        for (lines) |l| {
            buf.appendSlice(ui.gpa, l) catch {};
            buf.append(ui.gpa, '\n') catch {};
        }
        ui.pager.clear(ui.gpa);
        ui.pager.text = preview.Text.fromAnsi(ui.gpa, buf.items, false) catch null;
        ui.openPager();
    }

    pub fn openPagerFile(ui: *UI, fm: *FM, path: []const u8) void {
        ui.pager.clear(ui.gpa);
        const p = fm.previews.lookup(path);
        if (fm.cfg.eff.preview_images and p != null and p.?.kind == .image) {
            ui.pager.image_path = ui.gpa.dupe(u8, path) catch null;
        } else {
            const data = sys.readFileHead(ui.gpa, path, 16 << 20) catch {
                fm.notifyBad("Failed to read {s}", .{path});
                return;
            };
            defer ui.gpa.free(data);
            if (p != null and p.?.kind == .text and p.?.text != null and !unicode.looksLikeText(data[0..@min(data.len, 4096)])) {
                ui.pager.text = p.?.text.?.retain();
            } else {
                ui.pager.text = preview.Text.fromAnsi(ui.gpa, data, false) catch null;
            }
        }
        ui.openPager();
    }

    fn openPager(ui: *UI) void {
        ui.pager_visible = true;
        ui.images.forget();
        ui.scr.invalidate();
    }

    pub fn closePager(ui: *UI) void {
        ui.pager_visible = false;
        ui.pager.clear(ui.gpa);
        ui.images.forget();
        ui.scr.invalidate();
    }

    pub fn pagerMove(ui: *UI, narg: ?f64, kw: []const Direction.KV) void {
        var d = Direction.fromKeywords(kw);
        const r = ui.pagerRect();
        if (d.hasRight() or d.hasLeft()) {
            const pos = d.move(d.right(), narg, 0, @floatFromInt(ui.pager.maxWidth()), @floatFromInt(ui.pager.startx), @floatFromInt(r.w), -@as(f64, @floatFromInt(r.w)) + 1);
            ui.pager.startx = @intCast(@max(0, pos));
        }
        if (d.vertical()) {
            const pos = d.move(d.down(), narg, 0, @floatFromInt(ui.pager.lineCount()), @floatFromInt(ui.pager.scroll_begin), @floatFromInt(r.h), -@as(f64, @floatFromInt(r.h)) + 1);
            ui.pager.scroll_begin = @intCast(@max(0, pos));
        }
    }

    fn pagerRect(ui: *const UI) Rect {
        return .{ .x = 0, .y = 1, .w = ui.cols(), .h = ui.rows() -| 2 };
    }

    // ------------------------------------------------------------------
    // task view

    pub fn openTaskview(ui: *UI) void {
        ui.pager_visible = false;
        ui.taskview_visible = true;
        ui.images.forget();
        ui.scr.invalidate();
    }

    pub fn closeTaskview(ui: *UI) void {
        ui.taskview_visible = false;
        ui.scr.invalidate();
    }

    pub fn taskviewMove(ui: *UI, fm: *FM, narg: ?f64, kw: []const Direction.KV) void {
        const n = fm.runner.count();
        if (n == 0) return;
        var d = Direction.fromKeywords(kw);
        const pos = d.move(d.down(), narg, 0, @floatFromInt(n), @floatFromInt(ui.taskview_pointer), @floatFromInt(ui.rows() -| 3), 0);
        ui.taskview_pointer = @min(@as(usize, @intCast(@max(0, pos))), n - 1);
    }

    // ------------------------------------------------------------------
    // drawing

    pub fn draw(ui: *UI, fm: *FM) void {
        if (!ui.active) return;
        const s = &fm.cfg.eff;
        ui.scr.clear();
        ui.scr.resetCursor();
        const h = ui.rows();
        const w = ui.cols();
        if (h < 2 or w < 2) return;

        ui.drawTitlebar(fm, .{ .x = 0, .y = 0, .w = w, .h = 1 });
        ui.browser_rect = .{ .x = 0, .y = if (s.status_bar_on_top) 2 else 1, .w = w, .h = h -| 2 };

        const console_focus = fm.console.visible or fm.console.hasQuestion();
        if (ui.taskview_visible) {
            ui.drawTaskview(fm, .{ .x = 0, .y = 1, .w = w, .h = h -| 2 });
            ui.images.hide(&ui.t, &ui.scr);
        } else if (ui.pager_visible) {
            ui.drawPager(fm, ui.pagerRect());
        } else {
            ui.drawBrowser(fm, ui.browser_rect);
        }

        const status_y: usize = if (s.status_bar_on_top) 1 else h - 1;
        if (console_focus) {
            ui.drawConsole(fm, .{ .x = 0, .y = h - 1, .w = w, .h = 1 });
            if (s.status_bar_on_top) ui.drawStatusbar(fm, .{ .x = 0, .y = status_y, .w = w, .h = 1 });
        } else {
            ui.drawStatusbar(fm, .{ .x = 0, .y = status_y, .w = w, .h = 1 });
            if (!ui.pager_visible and !ui.taskview_visible) ui.placeBrowserCursor(fm, s.show_cursor);
        }
        ui.updateTitle(fm);
    }

    /// Sends the frame to the terminal.
    pub fn flush(ui: *UI) void {
        if (!ui.active) return;
        const out = ui.scr.render() catch return;
        ui.t.write(out);
        ui.images.flush(&ui.t);
    }

    fn style(fm: *FM, ctx: Ctx) Style {
        return fm.scheme.get(ctx);
    }

    // ---- title bar ----------------------------------------------------

    const BarPart = struct {
        text: []const u8,
        ctx: Ctx,
        fixed: bool = false,
        min_size: usize = 0,
        dir: ?[]const u8 = null,
        tab: ?i32 = null,
        width: usize = 0,
    };

    const Bar = struct {
        left: std.ArrayList(BarPart) = .empty,
        right: std.ArrayList(BarPart) = .empty,
        gap: usize = 0,
        base: Ctx,
        a: Allocator,

        fn add(b: *Bar, text: []const u8, ctx: Ctx, fixed: bool) *BarPart {
            return b.addTo(&b.left, text, ctx, fixed);
        }

        fn addRight(b: *Bar, text: []const u8, ctx: Ctx, fixed: bool) *BarPart {
            return b.addTo(&b.right, text, ctx, fixed);
        }

        fn addTo(b: *Bar, list: *std.ArrayList(BarPart), text: []const u8, ctx: Ctx, fixed: bool) *BarPart {
            const first_w: usize = if (text.len == 0) 0 else unicode.cpWidth(unicode.decode(text, 0).cp);
            list.append(b.a, .{ .text = text, .ctx = b.base.with(ctx), .fixed = fixed, .min_size = first_w, .width = unicode.width(text) }) catch {};
            return &list.items[list.items.len - 1];
        }

        fn sum(list: []const BarPart) usize {
            var n: usize = 0;
            for (list) |p| n += p.width;
            return n;
        }

        fn fixedSize(b: *const Bar) usize {
            var n: usize = 0;
            for (b.left.items) |p| n += if (p.fixed) p.width else p.min_size;
            for (b.right.items) |p| n += if (p.fixed) p.width else p.min_size;
            return n;
        }

        fn cutTo(p: *BarPart, n: usize) void {
            const target = @max(n, p.min_size);
            if (target < p.width) {
                p.text = unicode.truncate(p.text, target);
                p.width = unicode.width(p.text);
            }
        }

        fn shrinkFromTheLeft(b: *Bar, wid: usize) bool {
            if (wid < b.fixedSize()) return false;
            const total = sum(b.left.items) + sum(b.right.items);
            if (total <= wid) {
                b.gap = wid - total;
                return true;
            }
            var oversize = total - wid;
            for (b.left.items) |*p| {
                if (p.fixed) continue;
                if (oversize > p.width -| p.min_size) {
                    oversize -= p.width -| p.min_size;
                    cutTo(p, p.min_size);
                } else {
                    cutTo(p, p.width - oversize);
                    break;
                }
            }
            b.gap = 0;
            return true;
        }

        fn shrinkByRemoving(b: *Bar, wid: usize) void {
            var leftsize = sum(b.left.items);
            var rightsize = sum(b.right.items);
            if (leftsize + rightsize > wid) {
                while (b.left.items.len > 0) {
                    leftsize -= b.left.pop().?.width;
                    if (leftsize + rightsize <= wid) break;
                }
                if (leftsize + rightsize > wid) {
                    while (b.right.items.len > 0) {
                        rightsize -= b.right.orderedRemove(0).width;
                        if (leftsize + rightsize <= wid) break;
                    }
                }
            }
            b.gap = if (leftsize + rightsize < wid) wid - leftsize - rightsize else 0;
        }

        fn draw(b: *const Bar, fm: *FM, scr: *screen.Screen, r: Rect) void {
            var x = r.x;
            const end = r.x + r.w;
            for (b.left.items) |p| {
                if (x >= end) break;
                x += scr.text(x, r.y, p.text, fm.scheme.get(p.ctx), end - x);
            }
            const space_style = fm.scheme.get(b.base.with(.{ .space = true }));
            var g: usize = 0;
            while (g < b.gap and x < end) : (g += 1) {
                _ = scr.putCp(x, r.y, ' ', space_style);
                x += 1;
            }
            for (b.right.items) |p| {
                if (x >= end) break;
                x += scr.text(x, r.y, p.text, fm.scheme.get(p.ctx), end - x);
            }
        }
    };

    fn tabText(fm: *FM, a: Allocator, name: i32) []const u8 {
        if (fm.cfg.eff.dirname_in_tabs) {
            const tab = fm.tabs.get(name).?;
            const dn = util.basename(tab.path);
            const ell: []const u8 = if (fm.cfg.eff.unicode_ellipsis) "…" else "~";
            if (dn.len == 0) return std.fmt.allocPrint(a, " {d}:/", .{name}) catch " ?";
            if (unicode.cpCount(dn) > 15) {
                return std.fmt.allocPrint(a, " {d}:{s}{s}", .{ name, dn[0..unicode.cpIndex(dn, 14)], ell }) catch " ?";
            }
            return std.fmt.allocPrint(a, " {d}:{s}", .{ name, dn }) catch " ?";
        }
        return std.fmt.allocPrint(a, " {d}", .{name}) catch " ?";
    }

    fn drawTitlebar(ui: *UI, fm: *FM, r: Rect) void {
        _ = ui.titlebar_arena.reset(.retain_capacity);
        const a = ui.titlebar_arena.allocator();
        const s = &fm.cfg.eff;
        var bar: Bar = .{ .base = .{ .in_titlebar = true }, .a = a };
        if (s.hostname_in_titlebar) {
            const clr: Ctx = if (std.mem.eql(u8, fm.username, "root")) .{ .bad = true } else .{ .good = true };
            const hc = clr.with(.{ .hostname = true });
            _ = bar.add(fm.username, hc, true);
            _ = bar.add("@", hc, true);
            _ = bar.add(fm.hostname, hc, true);
            _ = bar.add(" ", hc, true);
        }
        const tab = fm.thistab();
        const path = tab.path;
        var it = fm_mod.PathwayIter{ .path = path };
        var skip_until: ?usize = null;
        if (s.tilde_in_titlebar and (std.mem.eql(u8, path, fm.home) or (std.mem.startsWith(u8, path, fm.home) and path.len > fm.home.len and path[fm.home.len] == '/'))) {
            skip_until = fm.home.len;
            const p = bar.add("~/", .{ .directory = true }, true);
            p.dir = fm.home;
        }
        while (it.next()) |comp| {
            if (skip_until) |su| {
                if (comp.len <= su) continue;
            }
            const d = fm.findDir(comp);
            const is_link = blk: {
                const st = sys.lstat(comp) catch break :blk false;
                break :blk st.isLink();
            };
            _ = d;
            const clr: Ctx = if (is_link) .{ .link = true } else .{ .directory = true };
            const base = util.basename(comp);
            const p1 = bar.add(base, clr, false);
            p1.dir = comp;
            const p2 = bar.add("/", clr, true);
            p2.dir = comp;
        }
        if (s.show_selection_in_titlebar) {
            if (fm.thisfile()) |e| _ = bar.add(e.name, .{ .file = true }, false);
        }
        // right part
        var kb: [128]u8 = undefined;
        const kbuf = a.dupe(u8, fm.keybuf.format(&kb)) catch "";
        _ = bar.addRight(" ", .{ .space = true }, true);
        _ = bar.addRight(kbuf, .{ .keybuffer = true }, true);
        _ = bar.addRight(" ", .{ .space = true }, true);
        if (fm.tabs.count() > 1) {
            var lb: [256]i32 = undefined;
            for (fm.tabList(&lb)) |name| {
                const clr: Ctx = if (name == fm.current_tab) .{ .good = true } else .{ .bad = true };
                const p = bar.addRight(tabText(fm, a, name), clr.with(.{ .tab = true }), true);
                p.tab = name;
            }
        }
        if (!bar.shrinkFromTheLeft(r.w)) bar.shrinkByRemoving(r.w);
        bar.draw(fm, &ui.scr, r);
        // keep the parts for mouse handling
        ui.titlebar_parts.clearRetainingCapacity();
        ui.titlebar_parts.appendSlice(ui.gpa, bar.left.items) catch {};
        // throbber
        const right_size = Bar.sum(bar.right.items);
        if (r.w > 2 and (fm.runner.count() > 0 or fm.pool.pending() > 0)) {
            const chars = "/-\\|";
            const c = chars[(ui.throbber_i / 2) % 4];
            ui.throbber_i +%= 1;
            const x = r.w -| right_size;
            if (x < r.w) _ = ui.scr.putCp(x, r.y, c, style(fm, .{ .in_titlebar = true, .loaded = false }));
        }
    }

    fn updateTitle(ui: *UI, fm: *FM) void {
        const s = &fm.cfg.eff;
        if (!s.update_title) return;
        var buf: [sys.PATH_MAX + 16]u8 = undefined;
        var cwd: []const u8 = fm.thistab().path;
        if (s.tilde_in_titlebar and std.mem.startsWith(u8, cwd, fm.home)) {
            cwd = std.fmt.bufPrint(&buf, "~{s}", .{cwd[fm.home.len..]}) catch cwd;
        }
        if (s.shorten_title > 0) {
            var n: usize = 0;
            var i: usize = cwd.len;
            while (i > 0) {
                i -= 1;
                if (cwd[i] == '/') {
                    n += 1;
                    if (n == s.shorten_title) {
                        if (std.mem.findScalar(u8, cwd[0..i], '/') != null) cwd = cwd[i + 1 ..];
                        break;
                    }
                }
            }
        }
        var tb: [sys.PATH_MAX + 32]u8 = undefined;
        const title = std.fmt.bufPrint(&tb, "ranger:{s}", .{cwd}) catch return;
        if (std.mem.eql(u8, title, ui.last_title.items)) return;
        ui.last_title.clearRetainingCapacity();
        ui.last_title.appendSlice(ui.gpa, title) catch {};
        ui.t.setTitle(title);
    }

    // ---- browser ------------------------------------------------------

    fn layoutColumns(ui: *UI, fm: *FM, r: Rect) void {
        const s = &fm.cfg.eff;
        ui.n_columns = 0;
        if (s.viewmode == .multipane) {
            const bt = multipaneBorders(s);
            const pad: usize = if (bt == .outline or bt == .both or bt == .@"active-pane") 1 else 0;
            const n = @min(fm.tabs.count(), ui.columns.len);
            if (n == 0) return;
            const cw: usize = (r.w -| (n - 1)) / n;
            var left: usize = r.x;
            for (fm.tabs.keys()[0..n], 0..) |name, i| {
                ui.columns[i] = .{ .rect = .{ .x = left, .y = r.y + pad, .w = @max(1, cw), .h = r.h -| (pad * 2) }, .level = 0, .main = true, .tab = name };
                if (name == fm.current_tab) ui.main_column = i;
                left += cw + 1;
            }
            ui.n_columns = n;
            return;
        }
        const ratios = s.column_ratios;
        const n = @min(ratios.len, ui.columns.len);
        if (n == 0) return;
        var rsum: f64 = 0;
        for (ratios[0..n]) |x| rsum += @floatFromInt(x);
        var fr: [16]f64 = undefined;
        for (ratios[0..n], 0..) |x, i| fr[i] = @as(f64, @floatFromInt(x)) / rsum;
        var stretch: [16]f64 = fr;
        const last_pad: f64 = if (s.padding_right) 0.1 else 0;
        if (n >= 2) {
            stretch[n - 2] = fr[n - 2] + fr[n - 1] * 1.0 - last_pad;
            stretch[n - 1] = fr[n - 1] * last_pad;
        }
        const offset: i32 = 1 - @as(i32, @intCast(n)) + 1;
        for (0..n) |i| ui.columns[i] = .{ .level = @as(i32, @intCast(i)) + offset };
        ui.main_column = if (n >= 2) n - 2 else n - 1;
        ui.columns[ui.main_column].main = true;
        ui.n_columns = n;

        const pad: usize = if (s.draw_borders == .outline or s.draw_borders == .both) 1 else 0;
        ui.is_collapsed = ui.collapse(fm, n);
        const use = if (ui.is_collapsed) stretch else fr;
        var left: usize = pad;
        const last_i = n - 1;
        const W: f64 = @floatFromInt(r.w);
        for (0..n) |i| {
            var wid: usize = @intFromFloat(use[i] * W);
            const cut_off = ui.is_collapsed and !s.padding_right;
            if (i == last_i) {
                if (!cut_off) {
                    wid = (r.w + 1) -| (left + pad);
                } else {
                    ui.columns[i].rect = .{ .x = r.x + (left -| 1), .y = r.y + pad, .w = 1, .h = r.h -| (pad * 2) };
                    ui.columns[i].visible = false;
                    continue;
                }
            }
            if (i + 1 == last_i and cut_off) {
                ui.columns[i].rect = .{ .x = r.x + left, .y = r.y + pad, .w = @max(1, r.w -| (left + pad)), .h = r.h -| (pad * 2) };
                continue;
            }
            ui.columns[i].rect = .{ .x = r.x + left, .y = r.y + pad, .w = @max(1, wid -| 1), .h = r.h -| (pad * 2) };
            left += wid;
        }
    }

    fn multipaneBorders(s: *const config.Settings) config.BordersMultipane {
        if (s.draw_borders_multipane == .None) {
            return switch (s.draw_borders) {
                .none => .none,
                .both => .both,
                .outline => .outline,
                .separators => .separators,
            };
        }
        return s.draw_borders_multipane;
    }

    /// Target of a Miller column at `level`.
    fn targetAt(fm: *FM, level: i32) ColumnTarget {
        const tab = fm.thistab();
        if (level <= 0) {
            // pathway[level - 1]
            var buf: [256][]const u8 = undefined;
            var n: usize = 0;
            var it = fm_mod.PathwayIter{ .path = tab.path };
            while (it.next()) |p| {
                if (n < buf.len) {
                    buf[n] = p;
                    n += 1;
                }
            }
            const back: usize = @intCast(-level);
            if (back >= n) return .none;
            return .{ .dir = fm.getDir(buf[n - 1 - back]) };
        }
        var d = fm.thisdir();
        var lvl: i32 = 0;
        while (lvl < level) : (lvl += 1) {
            if (!d.content_loaded) return .none;
            const e = d.current() orelse return .none;
            if (e.is_dir) {
                var pb: [sys.PATH_MAX]u8 = undefined;
                const p = d.entryPath(e, &pb);
                if (lvl + 1 == level) return .{ .dir = fm.getDir(p) };
                d = fm.getDir(p);
            } else {
                if (lvl + 1 == level) return .{ .file = .{ .dir = d, .entry = e } };
                return .none;
            }
        }
        return .{ .dir = d };
    }

    fn fileHasPreview(fm: *FM, e: *const Entry) bool {
        const s = &fm.cfg.eff;
        if (!s.preview_files) return false;
        if (!e.stat_ok) return false;
        if (e.st.isSock() or e.st.isFifo() or e.st.isDevice()) return false;
        if (s.preview_max_size > 0 and e.st.size > s.preview_max_size) return false;
        return true;
    }

    fn columnHasPreview(fm: *FM, col: *const Column) bool {
        return switch (targetAt(fm, col.level)) {
            .none => false,
            .dir => if (col.level > 0) fm.cfg.eff.preview_directories else true,
            .file => |f| fileHasPreview(fm, f.entry),
        };
    }

    fn collapse(ui: *UI, fm: *FM, n: usize) bool {
        const s = &fm.cfg.eff;
        if (!s.collapse_preview or n < 2) return false;
        const last = &ui.columns[n - 1];
        var result = !columnHasPreview(fm, last);
        if (!result) {
            switch (targetAt(fm, last.level)) {
                .file => |f| {
                    var pb: [sys.PATH_MAX]u8 = undefined;
                    const p = f.dir.entryPath(f.entry, &pb);
                    if (fm.previews.lookup(p)) |pv| {
                        if (pv.state == .ready) {
                            result = pv.kind == .none;
                        } else return ui.old_collapse;
                    } else return ui.old_collapse;
                },
                else => {},
            }
        }
        ui.old_collapse = result;
        return result;
    }

    fn drawBrowser(ui: *UI, fm: *FM, r: Rect) void {
        const s = &fm.cfg.eff;
        ui.layoutColumns(fm, r);
        var image_shown = false;
        if (s.viewmode == .multipane) {
            for (ui.columns[0..ui.n_columns]) |*col| {
                const tab = fm.tabs.get(col.tab.?) orelse continue;
                const d = fm.getDir(tab.path);
                fm.ensureDir(d, .high);
                ui.drawDirectory(fm, d, col, col.tab.? == fm.current_tab);
            }
            ui.drawBordersMultipane(fm, r);
        } else {
            for (ui.columns[0..ui.n_columns]) |*col| {
                if (!col.visible) continue;
                switch (targetAt(fm, col.level)) {
                    .none => {},
                    .dir => |d| {
                        if (col.level > 0 and !s.preview_directories) continue;
                        fm.ensureDir(d, if (col.level == 0) .high else .normal);
                        ui.drawDirectory(fm, d, col, false);
                    },
                    .file => |f| {
                        if (ui.drawFilePreview(fm, f.dir, f.entry, col)) image_shown = true;
                    },
                }
            }
            ui.drawBordersMiller(fm, r);
        }
        if (!image_shown) ui.images.hide(&ui.t, &ui.scr);
        if (ui.draw_bookmarks) {
            ui.drawBookmarks(fm, r);
        } else if (ui.draw_hints) {
            ui.drawHints(fm, r);
        } else if (ui.info_lines) |lines| {
            ui.drawInfo(r, lines);
        }
    }

    fn drawBordersMiller(ui: *UI, fm: *FM, r: Rect) void {
        const s = &fm.cfg.eff;
        if (s.draw_borders == .none or ui.n_columns == 0) return;
        const outline = s.draw_borders == .outline or s.draw_borders == .both;
        const separators = s.draw_borders == .separators or s.draw_borders == .both;
        const st = style(fm, .{ .in_browser = true, .border = true });
        var left_start: usize = 0;
        for (ui.columns[0..ui.n_columns]) |*c| {
            if (!columnHasPreview(fm, c)) left_start = (c.rect.x -| r.x) + c.rect.w else break;
        }
        var right_end: usize = r.w -| 1;
        if (s.padding_right and ui.is_collapsed) {
            const last = ui.columns[ui.n_columns - 1];
            right_end = (last.rect.x -| r.x) -| 1;
            if (right_end < left_start) right_end = r.w -| 1;
        }
        const y0 = r.y;
        const y1 = r.y + r.h -| 1;
        if (outline) {
            ui.scr.hline(r.x + left_start, y0, right_end -| left_start, 0x2500, st);
            ui.scr.hline(r.x + left_start, y1, right_end -| left_start, 0x2500, st);
            ui.scr.vline(r.x + left_start, y0 + 1, r.h -| 2, 0x2502, st);
        }
        if (separators) {
            for (ui.columns[0 .. ui.n_columns - 1]) |*c| {
                if (!columnHasPreview(fm, c)) continue;
                const x = c.rect.x + c.rect.w;
                ui.scr.vline(x, y0 + 1, r.h -| 2, 0x2502, st);
                if (outline) {
                    _ = ui.scr.putCp(x, y0, 0x252C, st);
                    _ = ui.scr.putCp(x, y1, 0x2534, st);
                } else {
                    _ = ui.scr.putCp(x, y0, 0x2502, st);
                    _ = ui.scr.putCp(x, y1, 0x2502, st);
                }
            }
        }
        if (outline) {
            ui.scr.vline(r.x + right_end, y0 + 1, r.h -| 2, 0x2502, st);
            _ = ui.scr.putCp(r.x + left_start, y0, 0x250C, st);
            _ = ui.scr.putCp(r.x + left_start, y1, 0x2514, st);
            _ = ui.scr.putCp(r.x + right_end, y0, 0x2510, st);
            _ = ui.scr.putCp(r.x + right_end, y1, 0x2518, st);
        }
    }

    fn rectangle(ui: *UI, x0: usize, y0: usize, x1: usize, y1: usize, st: Style) void {
        ui.scr.hline(x0, y0, x1 -| x0, 0x2500, st);
        ui.scr.hline(x0, y1, x1 -| x0, 0x2500, st);
        ui.scr.vline(x0, y0 + 1, y1 -| y0 -| 1, 0x2502, st);
        ui.scr.vline(x1, y0 + 1, y1 -| y0 -| 1, 0x2502, st);
        _ = ui.scr.putCp(x0, y0, 0x250C, st);
        _ = ui.scr.putCp(x0, y1, 0x2514, st);
        _ = ui.scr.putCp(x1, y0, 0x2510, st);
        _ = ui.scr.putCp(x1, y1, 0x2518, st);
    }

    fn drawBordersMultipane(ui: *UI, fm: *FM, r: Rect) void {
        const bt = multipaneBorders(&fm.cfg.eff);
        if (bt == .none or ui.n_columns == 0) return;
        const st = style(fm, .{ .in_browser = true, .border = true });
        const y1 = r.y + r.h -| 1;
        if (bt == .@"active-pane") {
            const mc = ui.columns[ui.main_column];
            const left = mc.rect.x;
            const right = @min(left + mc.rect.w, r.x + r.w -| 1);
            ui.rectangle(left, r.y, right, y1, st);
            return;
        }
        const outline = bt == .outline or bt == .both;
        const separators = bt == .separators or bt == .both;
        if (outline) ui.rectangle(r.x, r.y, r.x + r.w -| 1, y1, st);
        if (separators) {
            for (ui.columns[0 .. ui.n_columns - 1]) |c| {
                const x = c.rect.x + c.rect.w;
                ui.scr.vline(x, r.y + 1, r.h -| 2, 0x2502, st);
                _ = ui.scr.putCp(x, r.y, if (outline) 0x252C else 0x2502, st);
                _ = ui.scr.putCp(x, y1, if (outline) 0x2534 else 0x2502, st);
            }
        }
    }

    fn scrollBegin(fm: *FM, d: *Directory, height: usize) usize {
        const offset: usize = fm.cfg.eff.scroll_offset;
        const dirsize = d.len();
        const winsize = height;
        const halfwinsize = winsize / 2;
        const index = d.pointer;
        var original = d.scroll_begin;
        var guard: usize = 0;
        while (guard < 4) : (guard += 1) {
            if (dirsize < winsize) return 0;
            if (halfwinsize < offset) return @min(dirsize - winsize, index -| halfwinsize);
            if (original > dirsize - winsize) {
                d.scroll_begin = dirsize - winsize;
                original = d.scroll_begin;
                continue;
            }
            const projected: isize = @as(isize, @intCast(index)) - @as(isize, @intCast(original));
            const upper_limit: isize = @as(isize, @intCast(winsize)) - 1 - @as(isize, @intCast(offset));
            const lower_limit: isize = @intCast(offset);
            if (lower_limit < projected and projected < upper_limit) return original;
            if (projected > upper_limit) return @min(dirsize - winsize, original + @as(usize, @intCast(projected - upper_limit)));
            if (projected < upper_limit) return @intCast(@max(0, @as(isize, @intCast(original)) - (lower_limit - projected)));
            return original;
        }
        return original;
    }

    fn drawDirectory(ui: *UI, fm: *FM, d: *Directory, col: *Column, active_pane: bool) void {
        const s = &fm.cfg.eff;
        const r = col.rect;
        if (r.w == 0 or r.h == 0) return;
        var base: Ctx = .{ .in_browser = true };
        if (s.viewmode == .multipane) {
            if (active_pane) base.active_pane = true else base.inactive_pane = true;
        }
        if (!d.content_loaded) {
            _ = ui.scr.text(r.x, r.y, "...", style(fm, base), r.w);
            return;
        }
        if (col.main) base.main_column = true;
        if (!d.accessible) {
            _ = ui.scr.text(r.x, r.y, "not accessible", style(fm, base.with(.{ .@"error" = true })), r.w);
            return;
        }
        if (d.empty()) {
            _ = ui.scr.text(r.x, r.y, "empty", style(fm, base.with(.{ .empty = true })), r.w);
            return;
        }
        d.scroll_begin = scrollBegin(fm, d, r.h);
        const selected_i = d.pointer;
        const n = d.len();
        const scroll_end = d.scroll_begin + @min(r.h, n) -| 1;
        const one_off: usize = if (s.one_indexed) 1 else 0;
        var linum_len: usize = 0;
        switch (s.line_numbers) {
            .false => {},
            .relative => {
                const dtop = selected_i -| d.scroll_begin;
                const dbot = scroll_end -| selected_i;
                linum_len = digits(@max(dtop, dbot));
                if (!s.relative_current_zero) linum_len = @max(digits(selected_i + one_off), linum_len);
            },
            .absolute => linum_len = digits(scroll_end + one_off),
        }
        const size_opts: util.SizeOpts = .{ .binary = s.binary_size_prefix, .bytes = s.size_in_bytes };
        const show_tags = col.main or s.display_tags_in_all_columns;
        var line: usize = 0;
        while (line < r.h) : (line += 1) {
            const i = line + d.scroll_begin;
            if (i >= n) break;
            const e = d.at(i);
            var pb: [sys.PATH_MAX]u8 = undefined;
            const full = d.entryPath(e, &pb);
            const tag = fm.tags.get(full);
            const y = r.y + line;
            const lm = commands.linemodeOf(fm, d, e, full);

            // colors
            var ctx = base;
            if (e.mime.video) ctx.video = true;
            if (e.mime.audio) ctx.audio = true;
            if (e.mime.image) ctx.image = true;
            if (e.mime.media) ctx.media = true;
            if (e.mime.document) ctx.document = true;
            if (e.mime.container) ctx.container = true;
            if (i == selected_i) ctx.selected = true;
            if (e.marked) ctx.marked = true;
            if (tag != null) ctx.tagged = true;
            if (e.is_dir) ctx.directory = true else ctx.file = true;
            if (e.stat_ok) {
                if (e.st.mode & 0o100 != 0) ctx.executable = true;
                if (e.st.isFifo()) ctx.fifo = true;
                if (e.st.isSock()) ctx.socket = true;
                if (e.st.isDevice()) ctx.device = true;
            }
            if (fm.copy_buffer.contains(full)) {
                if (fm.do_cut) ctx.cut = true else ctx.copied = true;
            }
            if (e.is_link) {
                ctx.link = true;
                if (e.exists) ctx.good = true else ctx.bad = true;
            }

            var space: usize = r.w;
            var x = r.x;
            // line numbers
            if (s.line_numbers != .false and col.main and space > linum_len + 2) {
                var ln: usize = i;
                if (s.line_numbers == .relative) {
                    ln = if (i > selected_i) i - selected_i else selected_i - i;
                    if (!s.relative_current_zero and ln == 0) ln = selected_i + one_off;
                } else ln += one_off;
                var nb: [24]u8 = undefined;
                const txt = std.fmt.bufPrint(&nb, "{d}", .{ln}) catch "";
                const st = style(fm, ctx.with(.{ .line_number = true }));
                var pad = linum_len -| txt.len;
                while (pad > 0) : (pad -= 1) {
                    _ = ui.scr.putCp(x, y, ' ', st);
                    x += 1;
                }
                x += ui.scr.text(x, y, txt, st, linum_len);
                _ = ui.scr.putCp(x, y, ' ', style(fm, ctx));
                x += 1;
                space -= linum_len + 1;
            }
            // tag marker
            if (show_tags and r.w > 2 and space > 3) {
                var tb: [1]u8 = .{' '};
                if (tag) |t| tb[0] = t;
                _ = ui.scr.text(x, y, &tb, style(fm, ctx.with(.{ .tag_marker = true })), 1);
                x += 1;
                space -= 1;
            }
            // infostring: the linemode's, or the default (size) one in the main column
            var info_buf: [256]u8 = undefined;
            var info_out: [260]u8 = undefined;
            var info: []const u8 = "";
            if (commands.linemodeInfo(fm, lm, e, full, &info_buf, size_opts)) |data| {
                if (data.len > 0) info = std.fmt.bufPrint(&info_out, " {s}", .{data}) catch "";
                info = util.sanitizeInto(&info_buf, info);
            } else if (col.main and s.display_size_in_main_column) {
                const cum: ?u64 = if (e.is_dir) fm.cumulative.get(full) else null;
                info = dirmod.infostring(&info_buf, e, s.automatically_count_files, size_opts, cum);
                if (unicode.width(info) > space) info = "";
            }
            const info_w = unicode.width(info);
            var has_info = false;
            if (info_w > 0 and space > info_w + 2) {
                has_info = true;
                space -= info_w;
            }
            // file name
            var name_buf: [1024]u8 = undefined;
            const title = commands.linemodeTitle(fm, lm, e, full, &name_buf);
            var tbuf: [1100]u8 = undefined;
            var text: []const u8 = title;
            if (e.marked and show_tags) text = std.fmt.bufPrint(&tbuf, " {s}", .{title}) catch title;
            var safe_buf: [1100]u8 = undefined;
            text = util.sanitizeInto(&safe_buf, text);
            var disp_buf: [1200]u8 = undefined;
            const shown = ellipsize(&disp_buf, text, space, s.unicode_ellipsis);
            const st_text = style(fm, ctx);
            const used = ui.scr.text(x, y, shown, st_text, space);
            x += used;
            var rest = space - used;
            while (rest > 0) : (rest -= 1) {
                _ = ui.scr.putCp(x, y, ' ', st_text);
                x += 1;
            }
            if (has_info) {
                _ = ui.scr.text(x, y, info, style(fm, ctx.with(.{ .infostring = true })), info_w);
            }
        }
    }

    fn digits(n: usize) usize {
        var d: usize = 1;
        var v = n;
        while (v >= 10) : (v /= 10) d += 1;
        return d;
    }

    /// ranger's _draw_text_display: keeps the extension when truncating.
    pub fn ellipsize(buf: []u8, text: []const u8, space: usize, uni: bool) []const u8 {
        const ell: []const u8 = if (uni) "\u{2026}" else "~";
        const ell_w: usize = 1;
        if (unicode.width(text) <= space) return text;
        const ext = splitext(text);
        const ext_w = unicode.width(ext);
        var w = std.Io.Writer.fixed(buf);
        w.writeAll(unicode.truncate(text, @max(1, space -| ext_w -| ell_w))) catch {};
        w.writeAll(ell) catch {};
        w.writeAll(ext) catch {};
        const out = w.buffered();
        if (unicode.width(out) <= space) return out;
        // truncate again if still too long
        const keep = unicode.truncate(out, space -| ell_w);
        const m = keep.len;
        if (m + ell.len > buf.len) return keep;
        @memcpy(buf[m .. m + ell.len], ell);
        return buf[0 .. m + ell.len];
    }

    /// The extension as Python's os.path.splitext finds it.
    fn splitext(p: []const u8) []const u8 {
        const dot = std.mem.findScalarLast(u8, p, '.') orelse return "";
        var name_start: usize = 0;
        if (std.mem.findScalarLast(u8, p, '/')) |sep| {
            if (dot < sep) return "";
            name_start = sep + 1;
        }
        var i = name_start;
        while (i < dot) : (i += 1) {
            if (p[i] != '.') return p[dot..];
        }
        return "";
    }

    /// Draws a file preview; returns true if an image is displayed.
    fn drawFilePreview(ui: *UI, fm: *FM, d: *Directory, e: *Entry, col: *Column) bool {
        const r = col.rect;
        if (!fileHasPreview(fm, e)) return false;
        var pb: [sys.PATH_MAX]u8 = undefined;
        const path = d.entryPath(e, &pb);
        if (!std.mem.eql(u8, ui.preview_target.items, path)) {
            ui.preview_target.clearRetainingCapacity();
            ui.preview_target.appendSlice(ui.gpa, path) catch {};
            ui.preview_scroll = 0;
        }
        const pv = fm.previews.request(fm, path, e, r.w, r.h) orelse return false;
        if (pv.state != .ready) return false;
        switch (pv.kind) {
            .none => return false,
            .image => {
                if (pv.image) |img| {
                    return ui.images.show(fm, &ui.t, &ui.scr, img, path, r);
                }
                return false;
            },
            .text => {
                if (pv.text) |t| ui.drawText(fm, t, r, ui.preview_scroll, 0, fm.cfg.eff.wrap_plaintext_previews);
                return false;
            },
        }
    }

    /// Draws styled text lines (preview or pager).
    fn drawText(ui: *UI, fm: *FM, t: *const preview.Text, r: Rect, scroll: usize, startx: usize, wrap: bool) void {
        var y: usize = 0;
        var li = scroll;
        while (y < r.h and li < t.lines.len) : (li += 1) {
            const ln = t.lines[li];
            if (!wrap) {
                ui.drawTextLine(fm, t, ln, r.x, r.y + y, r.w, startx);
                y += 1;
            } else {
                const parts = @max(1, (ln.width + r.w -| 1) / @max(1, r.w));
                var part: usize = 0;
                while (part < parts and y < r.h) : (part += 1) {
                    ui.drawTextLine(fm, t, ln, r.x, r.y + y, r.w, startx + part * r.w);
                    y += 1;
                }
            }
        }
    }

    fn drawTextLine(ui: *UI, fm: *FM, t: *const preview.Text, ln: preview.Line, x0: usize, y: usize, w: usize, startx: usize) void {
        var col: usize = 0;
        var x = x0;
        const end = x0 + w;
        for (t.segs[ln.seg_off .. ln.seg_off + ln.seg_len]) |sg| {
            const st = if (sg.use_tok) fm.scheme.token(sg.tok) else sg.style;
            const txt = t.buf[sg.off .. sg.off + sg.len];
            var i: usize = 0;
            while (i < txt.len) {
                const dcp = unicode.decode(txt, i);
                i += dcp.len;
                const cw: usize = unicode.cpWidth(dcp.cp);
                if (col < startx) {
                    col += cw;
                    continue;
                }
                if (x + cw > end) return;
                x += ui.scr.putCp(x, y, dcp.cp, st);
                col += cw;
            }
        }
    }

    fn drawBookmarks(ui: *UI, fm: *FM, r: Rect) void {
        fm.bookmarks.updateIfOutdated();
        const items = fm.bookmarks.sorted(ui.gpa, fm.cfg.eff.show_hidden_bookmarks) catch return;
        defer ui.gpa.free(items);
        const hei = @min(r.h -| 1, items.len);
        const ystart = r.y + r.h - hei;
        const st: Style = .{};
        const ul: Style = .{ .attr = .{ .underline = true } };
        if (ystart > r.y) ui.scr.textPadded(r.x, ystart - 1, "mark  path", ul, r.w);
        for (items[0..hei], 0..) |it, i| {
            var b: [sys.PATH_MAX + 16]u8 = undefined;
            var kb: [4]u8 = undefined;
            const line = std.fmt.bufPrint(&b, " {s}   {s}", .{ unicode.encode(it.key, &kb), it.path }) catch continue;
            ui.scr.textPadded(r.x, ystart + i, line, st, r.w);
        }
    }

    fn drawInfo(ui: *UI, r: Rect, lines: []const []const u8) void {
        const hei = @min(r.h -| 1, lines.len);
        const ystart = r.y + r.h - hei;
        for (lines[0..hei], 0..) |l, i| ui.scr.textPadded(r.x, ystart + i, l, .{}, r.w);
    }

    fn drawHints(ui: *UI, fm: *FM, r: Rect) void {
        const node = fm.keybuf.pointer orelse return;
        const hs = keys.hints(ui.gpa, &fm.keymaps, node, fm.cfg.eff.hint_collapse_threshold) catch return;
        defer keys.freeHints(ui.gpa, hs);
        const hei = @min(r.h -| 1, hs.len);
        const ystart = r.y + r.h - hei;
        if (ystart > r.y) ui.scr.textPadded(r.x, ystart - 1, "key          command", .{ .attr = .{ .underline = true } }, r.w);
        for (hs[0..hei], 0..) |h, i| {
            var b: [512]u8 = undefined;
            var w = std.Io.Writer.fixed(&b);
            w.writeByte(' ') catch {};
            w.writeAll(h.keys) catch {};
            var k = unicode.width(h.keys);
            while (k < 11) : (k += 1) w.writeByte(' ') catch {};
            w.writeByte(' ') catch {};
            w.writeAll(h.action) catch {};
            ui.scr.textPadded(r.x, ystart + i, w.buffered(), .{}, r.w);
        }
    }

    fn placeBrowserCursor(ui: *UI, fm: *FM, visible: bool) void {
        if (ui.n_columns == 0) return;
        const c = ui.columns[ui.main_column];
        const d = fm.thisdir();
        if (!d.content_loaded) return;
        const y = c.rect.y + (d.pointer -| d.scroll_begin);
        ui.scr.setCursor(c.rect.x, y, visible);
    }

    // ---- status bar -------------------------------------------------------

    fn permString(e: *const Entry, buf: *[10]u8) []const u8 {
        buf[0] = if (e.is_link) 'l' else if (e.is_dir) 'd' else '-';
        const m = e.st.mode;
        const chars = "rwxrwxrwx";
        var bit: u32 = 0o400;
        for (0..9) |i| {
            buf[1 + i] = if (m & bit != 0) chars[i] else '-';
            bit >>= 1;
        }
        return buf[0..10];
    }

    fn freeSpace(ui: *UI, path: []const u8) ?u64 {
        const now = sys.monoMs();
        const c = &ui.free_space_cache;
        if (std.mem.eql(u8, c.path.items, path) and now - c.at < 2000) return c.value;
        c.path.clearRetainingCapacity();
        c.path.appendSlice(ui.gpa, path) catch {};
        c.at = now;
        c.value = if (sys.statfs(path)) |st| st.freeBytes() else |_| null;
        return c.value;
    }

    fn drawStatusbar(ui: *UI, fm: *FM, r: Rect) void {
        const s = &fm.cfg.eff;
        if (ui.status_hint) |hint| {
            // segments between '*' are highlighted
            var x = r.x;
            var highlight = true;
            var it = std.mem.splitScalar(u8, hint, '*');
            while (it.next()) |part| {
                highlight = !highlight;
                const ctx: Ctx = if (highlight) .{ .in_statusbar = true, .text = true, .highlight = true } else .{ .in_statusbar = true, .text = true };
                x += ui.scr.text(x, r.y, part, style(fm, ctx), r.w -| (x - r.x));
            }
            return;
        }
        if (fm.msg) |m| {
            const ctx: Ctx = .{ .in_statusbar = true, .message = true, .bad = m.bad, .good = !m.bad };
            ui.scr.textPadded(r.x, r.y, m.text, style(fm, ctx), r.w);
            return;
        }
        var arena = std.heap.ArenaAllocator.init(ui.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var bar: Bar = .{ .base = .{ .in_statusbar = true }, .a = a };
        const d = fm.thisdir();
        const size_opts: util.SizeOpts = .{ .binary = s.binary_size_prefix, .bytes = s.size_in_bytes, .separator = "" };
        // left part
        if (d.content_loaded) if (d.current()) |e| if (e.stat_ok) {
            var pbuf: [10]u8 = undefined;
            const perms: []const u8 = if (fm.mode != .normal) "--VISUAL--" else permString(e, &pbuf);
            const how: Ctx = if (fm.uid == e.st.uid) .{ .good = true } else .{ .bad = true };
            _ = bar.add(a.dupe(u8, perms) catch "", how.with(.{ .permissions = true }), false);
            _ = bar.add(" ", .{ .space = true }, false);
            _ = bar.add(std.fmt.allocPrint(a, "{d}", .{e.st.nlink}) catch "", .{ .nlink = true }, false);
            _ = bar.add(" ", .{ .space = true }, false);
            var ub: [64]u8 = undefined;
            _ = bar.add(a.dupe(u8, fm.users.userName(e.st.uid, &ub)) catch "", .{ .owner = true }, false);
            _ = bar.add(" ", .{ .space = true }, false);
            _ = bar.add(a.dupe(u8, fm.users.groupName(e.st.gid, &ub)) catch "", .{ .group = true }, false);
            var pb: [sys.PATH_MAX]u8 = undefined;
            const full = d.entryPath(e, &pb);
            if (e.is_link) {
                var lb: [sys.PATH_MAX]u8 = undefined;
                const dest = sys.readlink(full, &lb) catch @constCast("?");
                const how2: Ctx = if (e.exists) .{ .good = true } else .{ .bad = true };
                _ = bar.add(std.fmt.allocPrint(a, " -> {s}", .{dest}) catch "", how2.with(.{ .link = true }), false);
            } else {
                _ = bar.add(" ", .{ .space = true }, false);
                if (s.display_size_in_status_bar) {
                    var ib: [64]u8 = undefined;
                    const cum: ?u64 = if (e.is_dir) fm.cumulative.get(full) else null;
                    const info = dirmod.infostring(&ib, e, s.automatically_count_files, .{ .binary = s.binary_size_prefix, .bytes = s.size_in_bytes }, cum);
                    if (info.len > 0) {
                        var nb: [64]u8 = undefined;
                        var n: usize = 0;
                        for (info) |c| if (c != ' ') {
                            nb[n] = c;
                            n += 1;
                        };
                        _ = bar.add(a.dupe(u8, nb[0..n]) catch "", .{}, false);
                        _ = bar.add(" ", .{ .space = true }, false);
                    }
                }
                var tb: [32]u8 = undefined;
                const c = fm.zone.local(e.st.mtime);
                _ = bar.add(a.dupe(u8, timefmt.strftime(&tb, "%Y-%m-%d %H:%M", c)) catch "", .{ .mtime = true }, false);
            }
        };
        // right part
        if (d.content_loaded and d.accessible) {
            const base: Ctx = .{ .scroll = true };
            _ = bar.addRight(" ", .{ .space = true }, false);
            if (d.flat != 0) {
                _ = bar.addRight("flat=", base.with(.{ .flat = true }), false);
                _ = bar.addRight(std.fmt.allocPrint(a, "{d}", .{d.flat}) catch "", base.with(.{ .flat = true }), false);
                _ = bar.addRight(", ", .{ .space = true }, false);
            }
            if (d.narrow != null) {
                _ = bar.addRight("narrowed", .{}, false);
                _ = bar.addRight(", ", .{ .space = true }, false);
            }
            if (d.nameFilter()) |f| {
                _ = bar.addRight("f=`", base.with(.{ .filter = true }), false);
                _ = bar.addRight(a.dupe(u8, f) catch "", base.with(.{ .filter = true }), false);
                _ = bar.addRight("', ", .{ .space = true }, false);
            }
            var hb: [32]u8 = undefined;
            if (d.marked_count > 0) {
                var total: u64 = 0;
                if (d.marked_count == d.entries().len) {
                    total = d.disk_usage;
                } else {
                    for (0..d.len()) |i| {
                        const e = d.at(i);
                        if (!e.marked) continue;
                        if (e.is_dir) {
                            var pb: [sys.PATH_MAX]u8 = undefined;
                            if (fm.cumulative.get(d.entryPath(e, &pb))) |cs| total += cs;
                        } else total += e.st.size;
                    }
                }
                _ = bar.addRight(a.dupe(u8, util.humanReadable(&hb, total, size_opts)) catch "", .{}, false);
                _ = bar.addRight(std.fmt.allocPrint(a, "/{d}", .{d.marked_count}) catch "", .{}, false);
            } else {
                _ = bar.addRight(std.fmt.allocPrint(a, "{s} sum", .{util.humanReadable(&hb, d.disk_usage, size_opts)}) catch "", .{}, false);
                if (s.display_free_space_in_status_bar) {
                    if (ui.freeSpace(d.path)) |free| {
                        _ = bar.addRight(", ", .{ .space = true }, false);
                        var fb: [32]u8 = undefined;
                        _ = bar.addRight(std.fmt.allocPrint(a, "{s} free", .{util.humanReadable(&fb, free, size_opts)}) catch "", .{}, false);
                    }
                }
            }
            _ = bar.addRight("  ", .{ .space = true }, false);
            const col_h = if (ui.n_columns > 0) ui.columns[ui.main_column].rect.h else ui.browserHeight();
            if (d.marked_count > 0) {
                _ = bar.addRight("Mrk", base.with(.{ .marked = true }), false);
            } else if (d.len() > 0) {
                _ = bar.addRight(std.fmt.allocPrint(a, "{d}/{d}  ", .{ d.pointer + 1, d.len() }) catch "", base, false);
                const max_pos: isize = @as(isize, @intCast(d.len())) - @as(isize, @intCast(col_h));
                const pos: isize = @intCast(d.scroll_begin);
                if (max_pos <= 0) {
                    _ = bar.addRight("All", base.with(.{ .all = true }), false);
                } else if (pos == 0) {
                    _ = bar.addRight("Top", base.with(.{ .top = true }), false);
                } else if (pos >= max_pos) {
                    _ = bar.addRight("Bot", base.with(.{ .bot = true }), false);
                } else {
                    const pct = @divTrunc(pos * 100 + @divTrunc(max_pos, 2), max_pos);
                    _ = bar.addRight(std.fmt.allocPrint(a, "{d}%", .{pct}) catch "", base.with(.{ .percentage = true }), false);
                }
            } else {
                _ = bar.addRight("0/0  All", base.with(.{ .all = true }), false);
            }
            if (s.freeze_files) {
                _ = bar.addRight("  ", .{ .space = true }, false);
                _ = bar.addRight("FROZEN", base.with(.{ .frozen = true }), false);
            }
        }
        bar.shrinkByRemoving(r.w);
        bar.draw(fm, &ui.scr, r);
        // progress bar of file operations
        if (s.draw_progress_bar_in_status_bar) {
            var tasks: std.ArrayList(*fileops.Task) = .empty;
            defer tasks.deinit(ui.gpa);
            fm.runner.snapshot(&tasks);
            if (tasks.items.len > 0) {
                var sum: usize = 0;
                for (tasks.items) |t| sum += t.percent();
                const state = sum / tasks.items.len;
                const bw = state * r.w / 100;
                const loaded = style(fm, .{ .in_statusbar = true, .loaded = true });
                var x: usize = 0;
                while (x < bw) : (x += 1) {
                    const c = ui.scr.cellPtr(r.x + x, r.y);
                    c.style = loaded;
                }
            }
        }
    }

    // ---- console ----------------------------------------------------------

    fn drawConsole(ui: *UI, fm: *FM, r: Rect) void {
        const c = &fm.console;
        const st: Style = style(fm, .{ .in_console = true });
        ui.scr.fill(@intCast(r.x), @intCast(r.y), @intCast(r.w), 1, st);
        if (c.currentQuestion()) |q| {
            const shown = q.text[@min(q.text.len, unicode.cpIndex(q.text, c.qpos))..];
            const used = ui.scr.text(r.x, r.y, shown, st, r.w);
            ui.scr.setCursor(r.x + @min(used, r.w -| 1), r.y, true);
            return;
        }
        var x = r.x + ui.scr.text(r.x, r.y, c.prompt, st, r.w);
        const pw = unicode.width(c.prompt);
        const off = c.offset(r.w);
        const line = c.text();
        const from = unicode.cpIndex(line, off);
        _ = ui.scr.text(x, r.y, line[from..], st, r.w -| pw);
        const cur_w = unicode.width(line[from..@max(from, c.pos)]);
        x = r.x + @min(r.w -| 1, pw + cur_w);
        ui.scr.setCursor(x, r.y, true);
    }

    // ---- pager / task view ---------------------------------------------

    fn drawPager(ui: *UI, fm: *FM, r: Rect) void {
        if (ui.pager.image_path) |ip| {
            if (fm.previews.request(fm, ip, null, r.w, r.h)) |pv| {
                if (pv.state == .ready and pv.image != null) {
                    if (ui.images.show(fm, &ui.t, &ui.scr, pv.image.?, ip, r)) return;
                }
            }
            ui.images.hide(&ui.t, &ui.scr);
            return;
        }
        ui.images.hide(&ui.t, &ui.scr);
        if (ui.pager.text) |t| ui.drawText(fm, t, r, ui.pager.scroll_begin, ui.pager.startx, fm.cfg.eff.wrap_plaintext_previews and false);
    }

    fn drawTaskview(ui: *UI, fm: *FM, r: Rect) void {
        const base: Ctx = .{ .in_taskview = true };
        ui.scr.textPadded(r.x, r.y, "Task View", style(fm, base.with(.{ .title = true })), r.w);
        var tasks: std.ArrayList(*fileops.Task) = .empty;
        defer tasks.deinit(ui.gpa);
        fm.runner.snapshot(&tasks);
        if (tasks.items.len == 0) {
            if (r.h > 1) ui.scr.textPadded(r.x, r.y + 1, "No task in the queue.", style(fm, base.with(.{ .@"error" = true })), r.w);
            return;
        }
        if (ui.taskview_pointer >= tasks.items.len) ui.taskview_pointer = tasks.items.len - 1;
        const vis = r.h -| 1;
        if (ui.taskview_pointer < ui.taskview_scroll) ui.taskview_scroll = ui.taskview_pointer;
        if (ui.taskview_pointer >= ui.taskview_scroll + vis) ui.taskview_scroll = ui.taskview_pointer + 1 - vis;
        var i: usize = 0;
        while (i < vis) : (i += 1) {
            const idx = i + ui.taskview_scroll;
            if (idx >= tasks.items.len) break;
            const t = tasks.items[idx];
            var ctx = base;
            if (idx == ui.taskview_pointer) ctx.selected = true;
            var b: [1024]u8 = undefined;
            const pct = t.percent();
            const line = std.fmt.bufPrint(&b, "{d}.00% - {s}", .{ pct, t.description }) catch t.description;
            const y = r.y + 1 + i;
            ui.scr.textPadded(r.x, y, line, style(fm, ctx), r.w);
            const bw = r.w * pct / 100;
            const loaded = style(fm, ctx.with(.{ .loaded = true }));
            var x: usize = 0;
            while (x < bw) : (x += 1) ui.scr.cellPtr(r.x + x, y).style = loaded;
        }
    }

    // ------------------------------------------------------------------
    // mouse

    pub fn handleMouse(ui: *UI, fm: *FM, m: term.Mouse) void {
        if (fm.console.visible or fm.console.hasQuestion()) return;
        const x: usize = m.x;
        const y: usize = m.y;
        var wheel: i32 = m.wheelDirection();
        if (m.ctrl and wheel != 0) wheel *= 5;
        const pressed1 = m.pressed and m.button == .left;
        const pressed3 = m.pressed and m.button == .right;
        if (!(pressed1 or pressed3 or wheel != 0)) return;

        // title bar
        if (y == 0) {
            if (wheel != 0) {
                fm.tabMove(wheel);
                return;
            }
            if (!pressed1) return;
            // Tabs on the right. Like ranger, the area is hit-tested even
            // with a single (undrawn) tab.
            {
                var lb: [256]i32 = undefined;
                const list = fm.tabList(&lb);
                var pos: usize = ui.cols() -| 1;
                var i: usize = list.len;
                var tmp = std.heap.ArenaAllocator.init(ui.gpa);
                defer tmp.deinit();
                while (i > 0) {
                    i -= 1;
                    const tt = tabText(fm, tmp.allocator(), list[i]);
                    pos -|= unicode.width(tt);
                    if (x > pos) {
                        fm.tabOpen(list[i], null);
                        return;
                    }
                }
            }
            var pos: usize = 0;
            for (ui.titlebar_parts.items, 0..) |p, i| {
                pos += p.width;
                if (x < pos) {
                    if (fm.cfg.eff.hostname_in_titlebar and i <= 2) {
                        _ = fm.enterDir("~", false, true);
                    } else if (p.dir) |dp| {
                        const dd = ui.gpa.dupe(u8, dp) catch return;
                        defer ui.gpa.free(dd);
                        _ = fm.enterDir(dd, false, true);
                    }
                    return;
                }
            }
            return;
        }
        if (ui.pager_visible) {
            if (wheel != 0) {
                const n: f64 = if (m.ctrl) 1 else 3;
                var b: [32]u8 = undefined;
                const v = std.fmt.bufPrint(&b, "{d}", .{@as(f64, @floatFromInt(wheel)) * n}) catch return;
                ui.pagerMove(null, &.{.{ .key = "down", .value = v }});
            }
            return;
        }
        if (ui.taskview_visible) return;
        if (!ui.browser_rect.contains(x, y)) return;
        for (ui.columns[0..ui.n_columns]) |*col| {
            if (!col.visible or !col.rect.contains(x, y)) continue;
            if (ui.columnClick(fm, col, x, y, wheel, pressed1, pressed3)) return;
            break;
        }
        if (wheel != 0) {
            // scroll the main column
            const d = fm.thisdir();
            if (d.content_loaded and d.len() > 0) {
                var b: [16]u8 = undefined;
                const v = std.fmt.bufPrint(&b, "{d}", .{wheel}) catch return;
                fm.move(null, &.{.{ .key = "down", .value = v }}, true);
                const nb: isize = @as(isize, @intCast(d.scroll_begin)) + 3 * wheel;
                d.scroll_begin = @intCast(@max(0, nb));
            }
        }
    }

    fn columnClick(ui: *UI, fm: *FM, col: *Column, x: usize, y: usize, wheel: i32, pressed1: bool, pressed3: bool) bool {
        _ = x;
        const target: ColumnTarget = if (col.tab) |tn| blk: {
            const tab = fm.tabs.get(tn) orelse break :blk ColumnTarget.none;
            break :blk .{ .dir = fm.getDir(tab.path) };
        } else targetAt(fm, col.level);
        switch (target) {
            .none => return true,
            .dir => |d| {
                if (!d.accessible or !d.content_loaded) return true;
                const index = d.scroll_begin + (y - col.rect.y);
                if (wheel != 0) {
                    if (col.level == -1) {
                        fm.moveParent(wheel, null);
                        return true;
                    }
                    return false;
                }
                if (pressed1) {
                    if (col.tab) |tn| {
                        if (tn != fm.current_tab) fm.tabOpen(tn, null);
                    } else if (!col.main) {
                        const p = ui.gpa.dupe(u8, d.path) catch return true;
                        defer ui.gpa.free(p);
                        _ = fm.enterDir(p, false, true);
                    }
                    if (index < d.len()) {
                        var b: [24]u8 = undefined;
                        const v = std.fmt.bufPrint(&b, "{d}", .{index}) catch return true;
                        fm.move(null, &.{.{ .key = "to", .value = v }}, true);
                    }
                } else if (pressed3) {
                    if (index < d.len()) {
                        const e = d.at(index);
                        var pb: [sys.PATH_MAX]u8 = undefined;
                        const full = d.entryPath(e, &pb);
                        if (e.is_dir) {
                            const p = ui.gpa.dupe(u8, full) catch return true;
                            defer ui.gpa.free(p);
                            _ = fm.enterDir(p, true, true);
                        } else if (col.level == 0) {
                            d.setPointer(index);
                            const files = [_][]const u8{full};
                            _ = fm.executeFile(&files, .{});
                        }
                    }
                }
                return true;
            },
            .file => |f| {
                if (pressed3) {
                    var pb: [sys.PATH_MAX]u8 = undefined;
                    const files = [_][]const u8{f.dir.entryPath(f.entry, &pb)};
                    _ = fm.executeFile(&files, .{});
                } else if (wheel != 0) {
                    ui.scrollPreview(fm, wheel);
                }
                return true;
            },
        }
    }

    pub fn scrollPreview(ui: *UI, fm: *FM, lines: i64) void {
        if (ui.n_columns == 0) return;
        const col = ui.columns[ui.n_columns - 1];
        const t = targetAt(fm, col.level);
        if (t != .file) return;
        var pb: [sys.PATH_MAX]u8 = undefined;
        const path = t.file.dir.entryPath(t.file.entry, &pb);
        const pv = fm.previews.lookup(path) orelse return;
        const text = pv.text orelse return;
        const target_scroll: i64 = @as(i64, @intCast(ui.preview_scroll)) + lines;
        const max_scroll: i64 = @as(i64, @intCast(text.lines.len)) - @as(i64, @intCast(col.rect.h));
        ui.preview_scroll = @intCast(@max(0, @min(target_scroll, max_scroll)));
    }
};
