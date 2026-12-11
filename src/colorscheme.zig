//! Color schemes: ranger's context-based coloring (default, jungle, snow,
//! solarized), evaluated natively. A context is a bit set of the same keys
//! ranger uses (gui/context.py).
const std = @import("std");
const screen = @import("screen.zig");

pub const Ctx = packed struct(u128) {
    reset: bool = false,
    @"error": bool = false,
    badinfo: bool = false,
    in_browser: bool = false,
    in_statusbar: bool = false,
    in_titlebar: bool = false,
    in_console: bool = false,
    in_pager: bool = false,
    in_taskview: bool = false,
    active_pane: bool = false,
    inactive_pane: bool = false,
    directory: bool = false,
    file: bool = false,
    hostname: bool = false,
    executable: bool = false,
    media: bool = false,
    link: bool = false,
    fifo: bool = false,
    socket: bool = false,
    device: bool = false,
    video: bool = false,
    audio: bool = false,
    image: bool = false,
    document: bool = false,
    container: bool = false,
    selected: bool = false,
    empty: bool = false,
    main_column: bool = false,
    message: bool = false,
    background: bool = false,
    good: bool = false,
    bad: bool = false,
    space: bool = false,
    permissions: bool = false,
    owner: bool = false,
    group: bool = false,
    mtime: bool = false,
    nlink: bool = false,
    scroll: bool = false,
    all: bool = false,
    bot: bool = false,
    top: bool = false,
    percentage: bool = false,
    filter: bool = false,
    flat: bool = false,
    marked: bool = false,
    tagged: bool = false,
    tag_marker: bool = false,
    line_number: bool = false,
    cut: bool = false,
    copied: bool = false,
    frozen: bool = false,
    help_markup: bool = false,
    seperator: bool = false,
    key: bool = false,
    special: bool = false,
    border: bool = false,
    title: bool = false,
    text: bool = false,
    highlight: bool = false,
    bars: bool = false,
    quotes: bool = false,
    tab: bool = false,
    loaded: bool = false,
    keybuffer: bool = false,
    infostring: bool = false,
    vcsfile: bool = false,
    vcsremote: bool = false,
    vcsinfo: bool = false,
    vcscommit: bool = false,
    vcsdate: bool = false,
    vcsconflict: bool = false,
    vcschanged: bool = false,
    vcsunknown: bool = false,
    vcsignored: bool = false,
    vcsuntracked: bool = false,
    vcsstaged: bool = false,
    vcssync: bool = false,
    vcsnone: bool = false,
    vcsbehind: bool = false,
    vcsahead: bool = false,
    vcsdiverged: bool = false,
    _pad: u46 = 0,

    pub fn bits(self: Ctx) u128 {
        return @bitCast(self);
    }

    pub fn with(self: Ctx, other: Ctx) Ctx {
        return @bitCast(self.bits() | other.bits());
    }
};

/// Syntax token classes for built-in highlighting (zranger extension).
pub const Token = enum(u8) {
    plain,
    keyword,
    type,
    string,
    char,
    number,
    comment,
    preproc,
    function,
    constant,
    operator,
    punct,
    builtin,
    heading,
    emphasis,
    link,
    tag,
    attribute,
    diff_add,
    diff_del,
    diff_hunk,
    hex_offset,
    hex_null,
    hex_print,
    hex_space,
    hex_other,
    dim,
    label,
    @"error",
};

const default: i16 = -1;
const black: i16 = 0;
const red: i16 = 1;
const green: i16 = 2;
const yellow: i16 = 3;
const blue: i16 = 4;
const magenta: i16 = 5;
const cyan: i16 = 6;
const white: i16 = 7;

const A = struct {
    const normal: u8 = 0;
    const bold: u8 = 1 << 0;
    const dim: u8 = 1 << 1;
    const italic: u8 = 1 << 2;
    const underline: u8 = 1 << 3;
    const blink: u8 = 1 << 4;
    const reverse: u8 = 1 << 5;
    const invisible: u8 = 1 << 6;
};

const Raw = struct { fg: i16 = default, bg: i16 = default, attr: u8 = A.normal };

pub const Kind = enum { default, jungle, snow, solarized };

pub const Scheme = struct {
    kind: Kind = .default,
    /// 8 when the terminal has >= 16 colors (ranger's BRIGHT), else 0.
    bright: i16 = 8,
    cache_keys: [256]u128 = @splat(0),
    cache_vals: [256]screen.Style = undefined,
    cache_used: [256]bool = @splat(false),

    pub fn init(name: []const u8, colors16: bool) ?Scheme {
        const kind = std.meta.stringToEnum(Kind, name) orelse return null;
        return .{ .kind = kind, .bright = if (colors16) 8 else 0 };
    }

    pub fn names() []const []const u8 {
        return &.{ "default", "jungle", "snow", "solarized" };
    }

    pub fn get(self: *Scheme, ctx: Ctx) screen.Style {
        const key = ctx.bits();
        const h: u8 = @truncate((key *% 0x9E3779B97F4A7C15) >> 64 ^ key ^ (key >> 37));
        if (self.cache_used[h] and self.cache_keys[h] == key) return self.cache_vals[h];
        const raw = switch (self.kind) {
            .default => self.useDefault(ctx, blue),
            .jungle => self.useJungle(ctx),
            .snow => self.useSnow(ctx),
            .solarized => useSolarized(ctx),
        };
        const st = toStyle(raw);
        self.cache_keys[h] = key;
        self.cache_vals[h] = st;
        self.cache_used[h] = true;
        return st;
    }

    pub fn progressColor(self: *const Scheme) i16 {
        return switch (self.kind) {
            .default, .snow => blue,
            .jungle => green,
            .solarized => 33,
        };
    }

    fn useDefault(self: *const Scheme, c: Ctx, progress: i16) Raw {
        var fg: i16 = default;
        var bg: i16 = default;
        var attr: u8 = A.normal;
        const BRIGHT = self.bright;
        if (c.reset) return .{};
        if (c.in_browser) {
            attr = if (c.selected) A.reverse else A.normal;
            if (c.empty or c.@"error") bg = red;
            if (c.border) fg = default;
            if (c.media) fg = if (c.image) yellow else magenta;
            if (c.container) fg = red;
            if (c.directory) {
                attr |= A.bold;
                fg = blue + BRIGHT;
            } else if (c.executable and !(c.media or c.container or c.fifo or c.socket)) {
                attr |= A.bold;
                fg = green + BRIGHT;
            }
            if (c.socket) {
                attr |= A.bold;
                fg = magenta + BRIGHT;
            }
            if (c.fifo or c.device) {
                fg = yellow;
                if (c.device) {
                    attr |= A.bold;
                    fg += BRIGHT;
                }
            }
            if (c.link) fg = if (c.good) cyan else magenta;
            if (c.tag_marker and !c.selected) {
                attr |= A.bold;
                fg = if (fg == red or fg == magenta) white else red;
                fg += BRIGHT;
            }
            if (c.line_number and !c.selected) {
                fg = default;
                attr &= ~A.bold;
            }
            if (!c.selected and (c.cut or c.copied)) {
                attr |= A.bold;
                fg = black + BRIGHT;
                if (BRIGHT == 0) {
                    attr |= A.dim;
                    fg = white;
                }
            }
            if (c.main_column) {
                if (c.selected) attr |= A.bold;
                if (c.marked) {
                    attr |= A.bold;
                    fg = yellow;
                }
            }
            if (c.badinfo) {
                if (attr & A.reverse != 0) bg = magenta else fg = magenta;
            }
            if (c.inactive_pane) fg = cyan;
        } else if (c.in_titlebar) {
            if (c.hostname) {
                fg = if (c.bad) red else green;
            } else if (c.directory) {
                fg = blue;
            } else if (c.tab) {
                if (c.good) bg = green;
            } else if (c.link) {
                fg = cyan;
            }
            attr |= A.bold;
        } else if (c.in_statusbar) {
            if (c.permissions) {
                if (c.good) fg = cyan else if (c.bad) fg = magenta;
            }
            if (c.marked) {
                attr |= A.bold | A.reverse;
                fg = yellow + BRIGHT;
            }
            if (c.frozen) {
                attr |= A.bold | A.reverse;
                fg = cyan + BRIGHT;
            }
            if (c.message and c.bad) {
                attr |= A.bold;
                fg = red + BRIGHT;
            }
            if (c.loaded) bg = progress;
            if (c.vcsinfo) {
                fg = blue;
                attr &= ~A.bold;
            }
            if (c.vcscommit) {
                fg = yellow;
                attr &= ~A.bold;
            }
            if (c.vcsdate) {
                fg = cyan;
                attr &= ~A.bold;
            }
        }
        if (c.text and c.highlight) attr |= A.reverse;
        if (c.in_taskview) {
            if (c.title) fg = blue;
            if (c.selected) attr |= A.reverse;
            if (c.loaded) {
                if (c.selected) fg = progress else bg = progress;
            }
        }
        if (c.vcsfile and !c.selected) {
            attr &= ~A.bold;
            if (c.vcsconflict) fg = magenta else if (c.vcsuntracked) fg = cyan else if (c.vcschanged) fg = red else if (c.vcsunknown) fg = red else if (c.vcsstaged) fg = green else if (c.vcssync) fg = green else if (c.vcsignored) fg = default;
        } else if (c.vcsremote and !c.selected) {
            attr &= ~A.bold;
            if (c.vcssync or c.vcsnone) fg = green else if (c.vcsbehind) fg = red else if (c.vcsahead) fg = blue else if (c.vcsdiverged) fg = magenta else if (c.vcsunknown) fg = red;
        }
        return .{ .fg = fg, .bg = bg, .attr = attr };
    }

    fn useJungle(self: *const Scheme, c: Ctx) Raw {
        var r = self.useDefault(c, green);
        if (c.directory and !c.marked and !c.link and !c.inactive_pane) r.fg = green;
        if (c.line_number and !c.selected) {
            r.fg = green;
            r.attr &= ~A.bold;
        }
        if (c.in_titlebar and c.hostname) r.fg = if (c.bad) red else blue;
        return r;
    }

    fn useSnow(self: *const Scheme, c: Ctx) Raw {
        var fg: i16 = default;
        const bg: i16 = default;
        var attr: u8 = A.normal;
        const BRIGHT = self.bright;
        if (c.reset) {} else if (c.in_browser) {
            if (c.selected) attr = A.reverse;
            if (c.directory) {
                attr |= A.bold;
                fg += BRIGHT;
            }
            if (c.line_number and !c.selected) {
                attr |= A.bold;
                fg += BRIGHT;
            }
        } else if (c.highlight) {
            attr |= A.reverse;
        } else if (c.in_titlebar and c.tab and c.good) {
            attr |= A.reverse;
        } else if (c.in_statusbar) {
            if (c.loaded) attr |= A.reverse;
            if (c.marked) attr |= A.reverse;
        } else if (c.in_taskview) {
            if (c.selected) {
                attr |= A.bold;
                fg += BRIGHT;
            }
            if (c.loaded) attr |= A.reverse;
        }
        // default (-1) + BRIGHT would be 7 (white); ranger has the same quirk
        return .{ .fg = fg, .bg = bg, .attr = attr };
    }

    fn useSolarized(c: Ctx) Raw {
        var fg: i16 = default;
        var bg: i16 = default;
        var attr: u8 = A.normal;
        const progress: i16 = 33;
        if (c.reset) return .{};
        if (c.in_browser) {
            fg = 244;
            attr = if (c.selected) A.reverse else A.normal;
            if (c.empty or c.@"error") {
                fg = 235;
                bg = 160;
            }
            if (c.border) fg = default;
            if (c.media) fg = if (c.image) 136 else 166;
            if (c.container) fg = 61;
            if (c.directory) {
                fg = 33;
            } else if (c.executable and !(c.media or c.container or c.fifo or c.socket)) {
                fg = 64;
                attr |= A.bold;
            }
            if (c.socket or c.fifo) {
                fg = 136;
                bg = 230;
                attr |= A.bold;
            }
            if (c.device) {
                fg = 244;
                bg = 230;
                attr |= A.bold;
            }
            if (c.link) {
                fg = if (c.good) 37 else 160;
                attr |= A.bold;
                if (c.bad) bg = 235;
            }
            if (c.tag_marker and !c.selected) {
                attr |= A.bold;
                fg = if (fg == red or fg == magenta) white else red;
            }
            if (!c.selected and (c.cut or c.copied)) {
                fg = 234;
                attr |= A.bold;
            }
            if (c.main_column) {
                if (c.selected) attr |= A.bold;
                if (c.marked) {
                    attr |= A.bold;
                    bg = 237;
                }
            }
            if (c.badinfo) {
                if (attr & A.reverse != 0) bg = magenta else fg = magenta;
            }
            if (c.inactive_pane) fg = 241;
        } else if (c.in_titlebar) {
            attr |= A.bold;
            if (c.hostname) {
                fg = if (c.bad) default else 255;
                if (c.bad) bg = 166;
            } else if (c.directory) {
                fg = 33;
            } else if (c.tab) {
                fg = if (c.good) 47 else 33;
                bg = 239;
            } else if (c.link) {
                fg = cyan;
            }
        } else if (c.in_statusbar) {
            if (c.permissions) {
                if (c.good) {
                    fg = 93;
                } else if (c.bad) {
                    fg = 160;
                    bg = 235;
                }
            }
            if (c.marked) {
                attr |= A.bold | A.reverse;
                fg = 237;
                bg = 47;
            }
            if (c.message and c.bad) {
                attr |= A.bold;
                fg = 160;
                bg = 235;
            }
            if (c.loaded) bg = progress;
        }
        if (c.text and c.highlight) attr |= A.reverse;
        if (c.in_taskview) {
            if (c.title) fg = 93;
            if (c.selected) attr |= A.reverse;
            if (c.loaded) {
                if (c.selected) fg = progress else bg = progress;
            }
        }
        return .{ .fg = fg, .bg = bg, .attr = attr };
    }

    /// Style of a syntax token in previews (not part of ranger's schemes).
    pub fn token(self: *const Scheme, t: Token) screen.Style {
        if (self.kind == .snow) {
            return toStyle(switch (t) {
                .keyword, .heading, .preproc => .{ .attr = A.bold },
                .comment, .dim, .hex_null, .hex_offset => .{ .attr = A.dim },
                .string, .char, .emphasis => .{ .attr = A.italic },
                .diff_add, .diff_del => .{ .attr = A.bold },
                .@"error" => .{ .attr = A.reverse },
                else => .{},
            });
        }
        const sol = self.kind == .solarized;
        const r: Raw = switch (t) {
            .plain => .{},
            .keyword => .{ .fg = if (sol) 64 else blue + self.bright, .attr = A.bold },
            .type => .{ .fg = if (sol) 136 else cyan },
            .string, .char => .{ .fg = if (sol) 37 else green },
            .number, .constant => .{ .fg = if (sol) 125 else magenta },
            .comment => .{ .fg = if (sol) 245 else black + self.bright, .attr = A.italic },
            .preproc => .{ .fg = if (sol) 166 else yellow },
            .function => .{ .fg = if (sol) 33 else yellow + self.bright },
            .operator, .punct => .{ .fg = if (sol) 244 else default },
            .builtin => .{ .fg = if (sol) 61 else cyan + self.bright },
            .heading => .{ .fg = if (sol) 166 else magenta + self.bright, .attr = A.bold },
            .emphasis => .{ .attr = A.italic },
            .link => .{ .fg = if (sol) 33 else blue, .attr = A.underline },
            .tag => .{ .fg = if (sol) 33 else blue + self.bright },
            .attribute => .{ .fg = if (sol) 136 else yellow },
            .diff_add => .{ .fg = green },
            .diff_del => .{ .fg = red },
            .diff_hunk => .{ .fg = cyan },
            .hex_offset => .{ .fg = black + self.bright },
            .hex_null => .{ .fg = black + self.bright },
            .hex_print => .{ .fg = if (sol) 37 else cyan },
            .hex_space => .{ .fg = green },
            .hex_other => .{ .fg = yellow },
            .dim => .{ .attr = A.dim },
            .label => .{ .fg = blue, .attr = A.bold },
            .@"error" => .{ .fg = red, .attr = A.bold },
        };
        return toStyle(r);
    }
};

fn toColor(c: i16) screen.Color {
    if (c < 0) return .default;
    return .{ .idx = @intCast(@min(c, 255)) };
}

fn toStyle(r: Raw) screen.Style {
    return .{
        .fg = toColor(r.fg),
        .bg = toColor(r.bg),
        .attr = .{
            .bold = r.attr & A.bold != 0,
            .dim = r.attr & A.dim != 0,
            .italic = r.attr & A.italic != 0,
            .underline = r.attr & A.underline != 0,
            .blink = r.attr & A.blink != 0,
            .reverse = r.attr & A.reverse != 0,
            .invisible = r.attr & A.invisible != 0,
        },
    };
}

test "colorscheme" {
    var s = Scheme.init("default", true).?;
    const dir = s.get(.{ .in_browser = true, .directory = true });
    try std.testing.expect(dir.attr.bold);
    try std.testing.expectEqual(@as(u8, 12), dir.fg.idx);
    const sel = s.get(.{ .in_browser = true, .directory = true, .selected = true, .main_column = true });
    try std.testing.expect(sel.attr.reverse and sel.attr.bold);
    const host = s.get(.{ .in_titlebar = true, .hostname = true });
    try std.testing.expectEqual(@as(u8, 2), host.fg.idx);
    var j = Scheme.init("jungle", true).?;
    try std.testing.expectEqual(@as(u8, 2), j.get(.{ .in_browser = true, .directory = true }).fg.idx);
    try std.testing.expect(Scheme.init("nope", true) == null);
}
