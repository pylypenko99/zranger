//! Double-buffered cell grid with a damage-tracking renderer.
//!
//! Widgets draw into the back buffer; `flush` compares it against what is
//! known to be on the terminal and emits the minimal escape sequence stream in
//! a single write, wrapped in a synchronized-update block to avoid flicker.
const std = @import("std");
const unicode = @import("unicode.zig");

pub const Color = union(enum) {
    default,
    /// 0..255 palette index (0..15 are the classic ANSI colors).
    idx: u8,
    rgb: [3]u8,

    pub fn eql(a: Color, b: Color) bool {
        return switch (a) {
            .default => b == .default,
            .idx => |i| b == .idx and b.idx == i,
            .rgb => |c| b == .rgb and std.mem.eql(u8, &c, &b.rgb),
        };
    }
};

pub const Attr = packed struct(u8) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    blink: bool = false,
    reverse: bool = false,
    invisible: bool = false,
    strike: bool = false,

    pub fn bits(a: Attr) u8 {
        return @bitCast(a);
    }
    pub fn merge(a: Attr, b: Attr) Attr {
        return @bitCast(a.bits() | b.bits());
    }
};

pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    attr: Attr = .{},

    pub const default: Style = .{};

    pub fn eql(a: Style, b: Style) bool {
        return a.fg.eql(b.fg) and a.bg.eql(b.bg) and a.attr.bits() == b.attr.bits();
    }
};

/// A single terminal cell. Holds one grapheme (base code point plus any
/// combining marks) encoded as UTF-8.
const blank_text: [15]u8 = blk: {
    var t: [15]u8 = @splat(0);
    t[0] = ' ';
    break :blk t;
};

pub const Cell = struct {
    text: [15]u8 = blank_text,
    len: u8 = 1,
    /// 1 or 2 for a normal cell, 0 for the right half of a wide character.
    width: u8 = 1,
    style: Style = .{},

    pub const blank: Cell = .{};

    pub fn slice(c: *const Cell) []const u8 {
        return c.text[0..c.len];
    }

    pub fn eql(a: *const Cell, b: *const Cell) bool {
        return a.len == b.len and a.width == b.width and a.style.eql(b.style) and
            std.mem.eql(u8, a.text[0..a.len], b.text[0..b.len]);
    }
};

pub const ColorMode = enum { mono, ansi16, ansi256, truecolor };

pub const Screen = struct {
    gpa: std.mem.Allocator,
    width: u16 = 0,
    height: u16 = 0,
    back: []Cell = &.{},
    front: []Cell = &.{},
    /// When set, the next flush repaints everything.
    force_full: bool = true,
    color_mode: ColorMode = .ansi256,
    cursor_visible: bool = false,
    /// Move the (possibly hidden) cursor to cursor_x/cursor_y after a frame,
    /// like ranger does, so screen readers and terminals can follow it.
    cursor_place: bool = false,
    cursor_x: u16 = 0,
    cursor_y: u16 = 0,
    out: std.ArrayList(u8) = .empty,
    /// Raw sequences (e.g. graphics) emitted after the cell diff.
    post: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) Screen {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Screen) void {
        s.gpa.free(s.back);
        s.gpa.free(s.front);
        s.out.deinit(s.gpa);
        s.post.deinit(s.gpa);
    }

    pub fn resize(s: *Screen, w: u16, h: u16) !void {
        if (w == s.width and h == s.height and s.back.len != 0) return;
        const n = @as(usize, w) * h;
        const nb = try s.gpa.alloc(Cell, n);
        errdefer s.gpa.free(nb);
        const nf = try s.gpa.alloc(Cell, n);
        @memset(nb, Cell.blank);
        @memset(nf, Cell.blank);
        s.gpa.free(s.back);
        s.gpa.free(s.front);
        s.back = nb;
        s.front = nf;
        s.width = w;
        s.height = h;
        s.force_full = true;
    }

    pub fn clear(s: *Screen) void {
        @memset(s.back, Cell.blank);
    }

    pub fn invalidate(s: *Screen) void {
        s.force_full = true;
    }

    /// Marks a rectangle of the front buffer as unknown so it is repainted.
    pub fn invalidateRect(s: *Screen, x: u16, y: u16, w: u16, h: u16) void {
        var yy: usize = y;
        while (yy < @min(@as(usize, y) + h, s.height)) : (yy += 1) {
            var xx: usize = x;
            while (xx < @min(@as(usize, x) + w, s.width)) : (xx += 1) {
                s.front[yy * s.width + xx].len = 0xff;
            }
        }
    }

    pub inline fn cellPtr(s: *Screen, x: usize, y: usize) *Cell {
        return &s.back[y * s.width + x];
    }

    pub fn fill(s: *Screen, x: u16, y: u16, w: u16, h: u16, style: Style) void {
        var yy: usize = y;
        while (yy < @min(@as(usize, y) + h, s.height)) : (yy += 1) {
            var xx: usize = x;
            while (xx < @min(@as(usize, x) + w, s.width)) : (xx += 1) {
                const c = s.cellPtr(xx, yy);
                c.* = Cell.blank;
                c.style = style;
            }
        }
    }

    /// Writes a single code point; returns the number of columns consumed.
    pub fn putCp(s: *Screen, x: usize, y: usize, cp: u21, style: Style) usize {
        if (y >= s.height or x >= s.width) return 0;
        var w: usize = unicode.cpWidth(cp);
        var code = cp;
        if (unicode.isControl(cp)) {
            code = '?';
            w = 1;
        }
        if (w == 0) {
            // Attach the combining mark to the previous cell when possible.
            if (x > 0) {
                var px = x - 1;
                if (s.cellPtr(px, y).width == 0 and px > 0) px -= 1;
                const prev = s.cellPtr(px, y);
                var tmp: [4]u8 = undefined;
                const enc = unicode.encode(code, &tmp);
                if (prev.len + enc.len <= prev.text.len) {
                    @memcpy(prev.text[prev.len .. prev.len + enc.len], enc);
                    prev.len += @intCast(enc.len);
                }
            }
            return 0;
        }
        if (w == 2 and x + 1 >= s.width) {
            // No room for a wide char: draw a placeholder.
            const c = s.cellPtr(x, y);
            c.* = .{ .style = style };
            return 1;
        }
        const c = s.cellPtr(x, y);
        // Overwriting half of a wide char: clean the other half.
        if (c.width == 0 and x > 0) {
            const l = s.cellPtr(x - 1, y);
            l.* = .{ .style = l.style };
        }
        if (c.width == 2 and x + 1 < s.width) {
            const r = s.cellPtr(x + 1, y);
            r.* = .{ .style = r.style };
        }
        var tmp: [4]u8 = undefined;
        const enc = unicode.encode(code, &tmp);
        c.* = .{ .style = style, .width = @intCast(w), .len = @intCast(enc.len) };
        @memcpy(c.text[0..enc.len], enc);
        if (w == 2) {
            const r = s.cellPtr(x + 1, y);
            if (r.width == 2 and x + 2 < s.width) {
                const rr = s.cellPtr(x + 2, y);
                rr.* = .{ .style = rr.style };
            }
            r.* = .{ .style = style, .width = 0, .len = 0 };
        }
        return w;
    }

    /// Draws UTF-8 text clipped to `max_w` columns. Returns columns used.
    pub fn text(s: *Screen, x: usize, y: usize, str: []const u8, style: Style, max_w: usize) usize {
        if (y >= s.height) return 0;
        var col: usize = 0;
        var i: usize = 0;
        while (i < str.len) {
            const d = unicode.decode(str, i);
            const cw: usize = if (unicode.isControl(d.cp)) 1 else unicode.cpWidth(d.cp);
            if (col + cw > max_w or x + col >= s.width) break;
            if (d.cp == '\t') {
                _ = s.putCp(x + col, y, ' ', style);
                col += 1;
            } else {
                col += s.putCp(x + col, y, d.cp, style);
            }
            i += d.len;
        }
        return col;
    }

    /// Like `text` but pads with spaces up to `w` columns.
    pub fn textPadded(s: *Screen, x: usize, y: usize, str: []const u8, style: Style, w: usize) void {
        const used = s.text(x, y, str, style, w);
        var c = used;
        while (c < w and x + c < s.width) : (c += 1) _ = s.putCp(x + c, y, ' ', style);
    }

    pub fn hline(s: *Screen, x: usize, y: usize, w: usize, cp: u21, style: Style) void {
        var i: usize = 0;
        while (i < w) : (i += 1) _ = s.putCp(x + i, y, cp, style);
    }

    pub fn vline(s: *Screen, x: usize, y: usize, h: usize, cp: u21, style: Style) void {
        var i: usize = 0;
        while (i < h) : (i += 1) _ = s.putCp(x, y + i, cp, style);
    }

    /// Changes the style of an existing range of cells (like curses chgat).
    pub fn restyle(s: *Screen, x: usize, y: usize, w: usize, f: *const fn (Style) Style) void {
        if (y >= s.height) return;
        var i: usize = x;
        while (i < @min(x + w, s.width)) : (i += 1) {
            const c = s.cellPtr(i, y);
            c.style = f(c.style);
        }
    }

    pub fn setCursor(s: *Screen, x: usize, y: usize, visible: bool) void {
        s.cursor_x = @intCast(@min(x, s.width -| 1));
        s.cursor_y = @intCast(@min(y, s.height -| 1));
        s.cursor_visible = visible;
        s.cursor_place = true;
    }

    pub fn resetCursor(s: *Screen) void {
        s.cursor_visible = false;
        s.cursor_place = false;
    }

    // -- rendering ---------------------------------------------------------

    fn emitColor(s: *Screen, c: Color, is_bg: bool) !void {
        const a = s.gpa;
        switch (c) {
            .default => try s.out.appendSlice(a, if (is_bg) ";49" else ";39"),
            .idx => |i| {
                if (s.color_mode == .mono) return;
                if (i < 8) {
                    try s.out.print(a, ";{d}", .{@as(u32, i) + (if (is_bg) @as(u32, 40) else 30)});
                } else if (i < 16 and s.color_mode == .ansi16) {
                    try s.out.print(a, ";{d}", .{@as(u32, i - 8) + (if (is_bg) @as(u32, 100) else 90)});
                } else if (s.color_mode == .ansi16) {
                    const n = approx16(paletteRgb(i));
                    try s.out.print(a, ";{d}", .{@as(u32, n % 8) + (if (n >= 8) (if (is_bg) @as(u32, 100) else 90) else (if (is_bg) @as(u32, 40) else 30))});
                } else {
                    try s.out.print(a, ";{d};5;{d}", .{ @as(u32, if (is_bg) 48 else 38), i });
                }
            },
            .rgb => |rgb| {
                switch (s.color_mode) {
                    .mono => {},
                    .truecolor => try s.out.print(a, ";{d};2;{d};{d};{d}", .{ @as(u32, if (is_bg) 48 else 38), rgb[0], rgb[1], rgb[2] }),
                    .ansi256 => try s.out.print(a, ";{d};5;{d}", .{ @as(u32, if (is_bg) 48 else 38), approx256(rgb) }),
                    .ansi16 => {
                        const n = approx16(rgb);
                        try s.out.print(a, ";{d}", .{@as(u32, n % 8) + (if (n >= 8) (if (is_bg) @as(u32, 100) else 90) else (if (is_bg) @as(u32, 40) else 30))});
                    },
                }
            },
        }
    }

    fn emitStyle(s: *Screen, st: Style) !void {
        const a = s.gpa;
        try s.out.appendSlice(a, "\x1b[0");
        if (st.attr.bold) try s.out.appendSlice(a, ";1");
        if (st.attr.dim) try s.out.appendSlice(a, ";2");
        if (st.attr.italic) try s.out.appendSlice(a, ";3");
        if (st.attr.underline) try s.out.appendSlice(a, ";4");
        if (st.attr.blink) try s.out.appendSlice(a, ";5");
        if (st.attr.reverse) try s.out.appendSlice(a, ";7");
        if (st.attr.invisible) try s.out.appendSlice(a, ";8");
        if (st.attr.strike) try s.out.appendSlice(a, ";9");
        if (st.fg != .default) try s.emitColor(st.fg, false);
        if (st.bg != .default) try s.emitColor(st.bg, true);
        try s.out.append(a, 'm');
    }

    /// Renders the back buffer into `s.out` (escape sequences) and makes the
    /// front buffer match. Returns the bytes to write to the terminal.
    pub fn render(s: *Screen) ![]const u8 {
        const a = s.gpa;
        s.out.clearRetainingCapacity();
        try s.out.appendSlice(a, "\x1b[?2026h\x1b[?25l");
        if (s.force_full) {
            try s.out.appendSlice(a, "\x1b[0m\x1b[2J");
            for (s.front) |*c| c.len = 0xff; // unknown
        }
        var cur_style: ?Style = null;
        var cx: isize = -1;
        var cy: isize = -1;
        var y: usize = 0;
        while (y < s.height) : (y += 1) {
            var x: usize = 0;
            while (x < s.width) {
                const idx = y * s.width + x;
                const b = &s.back[idx];
                const f = &s.front[idx];
                if (b.width == 0) {
                    f.* = b.*;
                    x += 1;
                    continue;
                }
                var same = b.eql(f);
                // A wide char needs its continuation cell in sync too.
                if (same and b.width == 2 and x + 1 < s.width and !s.back[idx + 1].eql(&s.front[idx + 1])) same = false;
                if (same) {
                    x += 1;
                    continue;
                }
                if (cx != @as(isize, @intCast(x)) or cy != @as(isize, @intCast(y))) {
                    try s.out.print(a, "\x1b[{d};{d}H", .{ y + 1, x + 1 });
                }
                if (cur_style == null or !cur_style.?.eql(b.style)) {
                    try s.emitStyle(b.style);
                    cur_style = b.style;
                }
                if (b.len == 0) {
                    try s.out.append(a, ' ');
                } else {
                    try s.out.appendSlice(a, b.slice());
                }
                f.* = b.*;
                const w: usize = if (b.width == 2) 2 else 1;
                if (w == 2 and x + 1 < s.width) s.front[idx + 1] = s.back[idx + 1];
                x += w;
                cx = @intCast(x);
                cy = @intCast(y);
                // Writing to the last column leaves the cursor in a pending
                // wrap state on many terminals; force explicit positioning.
                if (x >= s.width) cx = -1;
            }
        }
        s.force_full = false;
        try s.out.appendSlice(a, "\x1b[0m");
        if (s.post.items.len > 0) {
            try s.out.appendSlice(a, s.post.items);
            s.post.clearRetainingCapacity();
        }
        if (s.cursor_place) {
            try s.out.print(a, "\x1b[{d};{d}H", .{ @as(u32, s.cursor_y) + 1, @as(u32, s.cursor_x) + 1 });
            if (s.cursor_visible) try s.out.appendSlice(a, "\x1b[?25h");
        }
        try s.out.appendSlice(a, "\x1b[?2026l");
        return s.out.items;
    }
};

/// Approximate RGB value of a palette color (xterm defaults).
pub fn paletteRgb(i: u8) [3]u8 {
    const base16 = [16][3]u8{
        .{ 0, 0, 0 },       .{ 205, 0, 0 },     .{ 0, 205, 0 },     .{ 205, 205, 0 },
        .{ 0, 0, 238 },     .{ 205, 0, 205 },   .{ 0, 205, 205 },   .{ 229, 229, 229 },
        .{ 127, 127, 127 }, .{ 255, 0, 0 },     .{ 0, 255, 0 },     .{ 255, 255, 0 },
        .{ 92, 92, 255 },   .{ 255, 0, 255 },   .{ 0, 255, 255 },   .{ 255, 255, 255 },
    };
    if (i < 16) return base16[i];
    if (i < 232) {
        const n = i - 16;
        const steps = [6]u8{ 0, 95, 135, 175, 215, 255 };
        return .{ steps[n / 36], steps[(n / 6) % 6], steps[n % 6] };
    }
    const g: u8 = 8 + (i - 232) * 10;
    return .{ g, g, g };
}

fn cubeIndex(v: u8) u8 {
    if (v < 48) return 0;
    if (v < 115) return 1;
    return @intCast((@as(u32, v) - 35) / 40);
}

/// Nearest xterm-256 palette entry for an RGB color.
pub fn approx256(c: [3]u8) u8 {
    const r = cubeIndex(c[0]);
    const g = cubeIndex(c[1]);
    const b = cubeIndex(c[2]);
    const cube: u8 = 16 + 36 * r + 6 * g + b;
    const cr = paletteRgb(cube);
    const avg: u32 = (@as(u32, c[0]) + c[1] + c[2]) / 3;
    const gi: u8 = if (avg > 238) 23 else if (avg < 8) 0 else @intCast((avg - 8) / 10);
    const gray: u8 = 232 + gi;
    const gr = paletteRgb(gray);
    return if (dist(c, gr) < dist(c, cr)) gray else cube;
}

fn dist(a: [3]u8, b: [3]u8) u32 {
    const dr = @as(i32, a[0]) - b[0];
    const dg = @as(i32, a[1]) - b[1];
    const db = @as(i32, a[2]) - b[2];
    return @intCast(dr * dr * 2 + dg * dg * 4 + db * db * 3);
}

pub fn approx16(c: [3]u8) u8 {
    var best: u8 = 0;
    var bd: u32 = std.math.maxInt(u32);
    var i: u8 = 0;
    while (i < 16) : (i += 1) {
        const d = dist(c, paletteRgb(i));
        if (d < bd) {
            bd = d;
            best = i;
        }
    }
    return best;
}

test "screen render" {
    var s = Screen.init(std.testing.allocator);
    defer s.deinit();
    try s.resize(10, 2);
    _ = s.text(0, 0, "hi日本", .{}, 10);
    const out = try s.render();
    try std.testing.expect(std.mem.find(u8, out, "hi日本") != null);
    // second render with no changes emits no cell data
    const out2 = try s.render();
    try std.testing.expect(std.mem.find(u8, out2, "hi") == null);
}
