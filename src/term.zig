//! Terminal control: raw mode, alternate screen, input decoding (keys, mouse,
//! bracketed paste) and capability detection for inline graphics.
const std = @import("std");
const sys = @import("sys.zig");
const unicode = @import("unicode.zig");

/// A key press. `code` is a Unicode code point or one of the `K.*` values.
pub const Key = packed struct(u32) {
    code: u21,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    _pad: u8 = 0,

    pub fn bits(k: Key) u32 {
        return @bitCast(k);
    }
    pub fn eql(a: Key, b: Key) bool {
        return a.bits() == b.bits();
    }
    pub fn char(c: u21) Key {
        return .{ .code = c };
    }
    pub fn ctrlKey(c: u21) Key {
        return .{ .code = c, .ctrl = true };
    }
    /// Printable character without modifiers (suitable for text input).
    pub fn printable(k: Key) ?u21 {
        if (k.ctrl or k.alt) return null;
        if (k.code >= K.first_special) return null;
        if (k.code < 0x20 or k.code == 0x7f) return null;
        return k.code;
    }
};

/// Special key codes (outside the Unicode range).
pub const K = struct {
    pub const first_special: u21 = 0x110000;
    pub const up: u21 = 0x110000;
    pub const down: u21 = 0x110001;
    pub const left: u21 = 0x110002;
    pub const right: u21 = 0x110003;
    pub const home: u21 = 0x110004;
    pub const end: u21 = 0x110005;
    pub const page_up: u21 = 0x110006;
    pub const page_down: u21 = 0x110007;
    pub const insert: u21 = 0x110008;
    pub const delete: u21 = 0x110009;
    pub const backspace: u21 = 0x11000A;
    pub const tab: u21 = 0x11000B;
    pub const enter: u21 = 0x11000C;
    pub const escape: u21 = 0x11000D;
    pub const back_tab: u21 = 0x11000E;
    pub const begin: u21 = 0x11000F;
    /// F1 .. F24 = f1 + 0 .. f1 + 23
    pub const f1: u21 = 0x110020;
    /// Pseudo keys used by key bindings.
    pub const any: u21 = 0x110100;
    pub const bg: u21 = 0x110101;
    pub const allow_quantifiers: u21 = 0x110102;
    pub const passive: u21 = 0x110103;
};

pub const MouseButton = enum(u8) { none = 0, left = 1, middle = 2, right = 3, wheel_up = 4, wheel_down = 5, wheel_left = 6, wheel_right = 7 };

pub const Mouse = struct {
    x: u16,
    y: u16,
    button: MouseButton,
    pressed: bool,
    released: bool,
    motion: bool,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,

    pub fn wheelDirection(m: Mouse) i32 {
        return switch (m.button) {
            .wheel_up => -1,
            .wheel_down => 1,
            else => 0,
        };
    }
};

pub const Event = union(enum) {
    key: Key,
    mouse: Mouse,
    /// Bracketed paste payload; valid until the next call to `nextEvent`.
    paste: []const u8,
    focus_in,
    focus_out,
    /// Response to a terminal query, valid until the next call.
    reply: []const u8,
};

pub const GraphicsProtocol = enum { none, halfblock, kitty, sixel, iterm2 };

pub const Caps = struct {
    truecolor: bool = false,
    colors256: bool = true,
    kitty_graphics: bool = false,
    sixel: bool = false,
    iterm2: bool = false,
    cell_w: u16 = 0,
    cell_h: u16 = 0,
    is_tmux: bool = false,
    is_linux_console: bool = false,
    term: []const u8 = "",
};

pub const Terminal = struct {
    in_fd: sys.fd_t = 0,
    out_fd: sys.fd_t = 1,
    tty_fd: ?sys.fd_t = null,
    orig: ?sys.termios = null,
    active: bool = false,
    mouse: bool = true,
    caps: Caps = .{},
    inbuf: [8192]u8 = undefined,
    in_len: usize = 0,
    paste: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    esc_delay_ms: i32 = 25,
    rows: u16 = 24,
    cols: u16 = 80,
    title_saved: bool = false,

    pub fn init(gpa: std.mem.Allocator) Terminal {
        return .{ .gpa = gpa };
    }

    pub fn deinit(t: *Terminal) void {
        t.paste.deinit(t.gpa);
        if (t.tty_fd) |fd| sys.close(fd);
    }

    /// Chooses the input/output descriptors. When stdin/stdout are not a
    /// terminal (e.g. `zranger --choosefile=... | ...`) /dev/tty is used.
    pub fn open(t: *Terminal) !void {
        if (!sys.isatty(0) or !sys.isatty(1)) {
            const fd = try sys.open("/dev/tty", .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
            t.tty_fd = fd;
            if (!sys.isatty(0)) t.in_fd = fd;
            if (!sys.isatty(1)) t.out_fd = fd;
        }
        t.orig = try sys.tcgetattr(t.in_fd);
        t.updateSize();
    }

    pub fn updateSize(t: *Terminal) void {
        if (sys.getWinsize(t.out_fd)) |ws| {
            if (ws.rows > 0) t.rows = ws.rows;
            if (ws.cols > 0) t.cols = ws.cols;
            if (ws.xpixel > 0 and ws.ypixel > 0 and ws.cols > 0 and ws.rows > 0) {
                t.caps.cell_w = ws.xpixel / ws.cols;
                t.caps.cell_h = ws.ypixel / ws.rows;
            }
        }
    }

    pub fn write(t: *Terminal, bytes: []const u8) void {
        sys.writeAll(t.out_fd, bytes) catch {};
    }

    fn rawMode(t: *Terminal) void {
        var raw = t.orig orelse return;
        raw.iflag.IGNBRK = false;
        raw.iflag.BRKINT = false;
        raw.iflag.PARMRK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.INLCR = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.lflag.ECHO = false;
        raw.lflag.ECHONL = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.cflag.CSIZE = .CS8;
        raw.cflag.PARENB = false;
        raw.cc[@backingInt(std.os.linux.V.MIN)] = 1;
        raw.cc[@backingInt(std.os.linux.V.TIME)] = 0;
        sys.tcsetattrNow(t.in_fd, raw);
    }

    /// Switches to raw mode and the alternate screen.
    pub fn enter(t: *Terminal) void {
        if (t.active) return;
        t.rawMode();
        t.write("\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[?7l");
        if (t.mouse) t.write("\x1b[?1000h\x1b[?1006h");
        t.active = true;
    }

    /// Restores the terminal to the state it had before `enter`.
    pub fn leave(t: *Terminal) void {
        if (!t.active) return;
        t.write("\x1b[?1000l\x1b[?1002l\x1b[?1006l\x1b[?2004l\x1b[?7h\x1b[0m\x1b[?25h\x1b[?1049l");
        if (t.orig) |o| sys.tcsetattrNow(t.in_fd, o);
        t.active = false;
    }

    pub fn setMouse(t: *Terminal, on: bool) void {
        t.mouse = on;
        if (!t.active) return;
        t.write(if (on) "\x1b[?1000h\x1b[?1006h" else "\x1b[?1000l\x1b[?1006l");
    }

    pub fn setTitle(t: *Terminal, title: []const u8) void {
        var buf: [1024]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "\x1b]2;{s}\x07", .{unicode.truncate(title, 900)}) catch return;
        t.write(s);
    }

    /// Detects color depth from the environment.
    pub fn detectColors(t: *Terminal, env: *const std.process.Environ.Map) void {
        const term = env.get("TERM") orelse "";
        t.caps.term = term;
        const colorterm = env.get("COLORTERM") orelse "";
        t.caps.truecolor = std.mem.eql(u8, colorterm, "truecolor") or std.mem.eql(u8, colorterm, "24bit") or
            std.mem.find(u8, term, "direct") != null or std.mem.eql(u8, term, "xterm-kitty") or
            std.mem.eql(u8, term, "xterm-ghostty") or std.mem.eql(u8, term, "wezterm") or
            env.get("KITTY_WINDOW_ID") != null or env.get("WEZTERM_EXECUTABLE") != null;
        t.caps.is_linux_console = std.mem.eql(u8, term, "linux");
        t.caps.colors256 = !t.caps.is_linux_console and (std.mem.find(u8, term, "256") != null or t.caps.truecolor or
            std.mem.startsWith(u8, term, "xterm") or std.mem.startsWith(u8, term, "tmux") or
            std.mem.startsWith(u8, term, "screen") or std.mem.startsWith(u8, term, "rxvt") or
            std.mem.startsWith(u8, term, "foot") or std.mem.startsWith(u8, term, "alacritty"));
        t.caps.is_tmux = env.get("TMUX") != null;
        const prog = env.get("TERM_PROGRAM") orelse "";
        if (std.mem.eql(u8, prog, "iTerm.app") or std.mem.eql(u8, prog, "WezTerm") or env.get("WEZTERM_EXECUTABLE") != null)
            t.caps.iterm2 = true;
        if (std.mem.eql(u8, term, "xterm-kitty") or env.get("KITTY_WINDOW_ID") != null or
            std.mem.eql(u8, prog, "ghostty") or std.mem.eql(u8, term, "xterm-ghostty"))
            t.caps.kitty_graphics = true;
        if (std.mem.eql(u8, term, "foot") or std.mem.startsWith(u8, term, "foot-") or std.mem.eql(u8, term, "mlterm") or
            std.mem.eql(u8, term, "yaft-256color") or std.mem.eql(u8, term, "contour"))
            t.caps.sixel = true;
    }

    /// Queries the terminal for graphics support and cell size. Must be called
    /// after `enter`. Waits at most ~200 ms.
    pub fn queryGraphics(t: *Terminal) void {
        if (t.caps.is_linux_console) return;
        t.write("\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[16t\x1b[c");
        const deadline = sys.monoMs() + 200;
        var got_da = false;
        while (!got_da) {
            const now = sys.monoMs();
            if (now >= deadline) break;
            var pfd = [1]sys.pollfd{.{ .fd = t.in_fd, .events = sys.POLL.IN, .revents = 0 }};
            const n = sys.poll(&pfd, @intCast(deadline - now)) catch break;
            if (n == 0) break;
            const r = sys.read(t.in_fd, t.inbuf[t.in_len..]) catch break;
            if (r == 0) break;
            t.in_len += r;
            // Scan and remove replies, keep anything else (user keystrokes).
            var i: usize = 0;
            var keep: usize = 0;
            while (i < t.in_len) {
                if (t.inbuf[i] == 0x1b and i + 1 < t.in_len and t.inbuf[i + 1] == '_') {
                    // APC ... ST
                    const end = std.mem.findPos(u8, t.inbuf[0..t.in_len], i + 2, "\x1b\\") orelse break;
                    const body = t.inbuf[i + 2 .. end];
                    if (std.mem.startsWith(u8, body, "Gi=31") and std.mem.find(u8, body, "OK") != null) t.caps.kitty_graphics = true;
                    i = end + 2;
                    continue;
                }
                if (t.inbuf[i] == 0x1b and i + 1 < t.in_len and t.inbuf[i + 1] == '[') {
                    var j = i + 2;
                    while (j < t.in_len and (t.inbuf[j] < 0x40 or t.inbuf[j] > 0x7e)) j += 1;
                    if (j >= t.in_len) break;
                    const params = t.inbuf[i + 2 .. j];
                    const final = t.inbuf[j];
                    if (final == 'c' and params.len > 0 and params[0] == '?') {
                        got_da = true;
                        var it = std.mem.tokenizeScalar(u8, params[1..], ';');
                        while (it.next()) |p| {
                            if (std.mem.eql(u8, p, "4")) t.caps.sixel = true;
                        }
                        i = j + 1;
                        continue;
                    }
                    if (final == 't' and std.mem.startsWith(u8, params, "6;")) {
                        var it = std.mem.tokenizeScalar(u8, params[2..], ';');
                        const h = std.fmt.parseInt(u16, it.next() orelse "", 10) catch 0;
                        const w = std.fmt.parseInt(u16, it.next() orelse "", 10) catch 0;
                        if (h > 0 and w > 0) {
                            t.caps.cell_w = w;
                            t.caps.cell_h = h;
                        }
                        i = j + 1;
                        continue;
                    }
                }
                t.inbuf[keep] = t.inbuf[i];
                keep += 1;
                i += 1;
            }
            if (i < t.in_len) {
                std.mem.copyForwards(u8, t.inbuf[keep..], t.inbuf[i..t.in_len]);
                keep += t.in_len - i;
            }
            t.in_len = keep;
        }
    }

    pub fn bestProtocol(t: *const Terminal) GraphicsProtocol {
        if (t.caps.kitty_graphics) return .kitty;
        if (t.caps.iterm2) return .iterm2;
        if (t.caps.sixel) return .sixel;
        if (t.caps.is_linux_console) return .none;
        return .halfblock;
    }

    pub fn cellPixels(t: *const Terminal) [2]u16 {
        const w = if (t.caps.cell_w > 0) t.caps.cell_w else 8;
        const h = if (t.caps.cell_h > 0) t.caps.cell_h else 16;
        return .{ w, h };
    }

    /// Reads available input into the buffer. Returns false on EOF/error.
    pub fn fill(t: *Terminal) bool {
        if (t.in_len >= t.inbuf.len) return true;
        const n = sys.read(t.in_fd, t.inbuf[t.in_len..]) catch |e| switch (e) {
            error.WouldBlock => return true,
            else => return false,
        };
        if (n == 0) return false;
        t.in_len += n;
        return true;
    }

    pub fn hasPending(t: *const Terminal) bool {
        return t.in_len > 0;
    }

    fn consume(t: *Terminal, n: usize) void {
        std.mem.copyForwards(u8, t.inbuf[0 .. t.in_len - n], t.inbuf[n..t.in_len]);
        t.in_len -= n;
    }

    /// Waits briefly for more input (used to disambiguate a lone ESC).
    fn waitMore(t: *Terminal) bool {
        var pfd = [1]sys.pollfd{.{ .fd = t.in_fd, .events = sys.POLL.IN, .revents = 0 }};
        const n = sys.poll(&pfd, t.esc_delay_ms) catch return false;
        if (n == 0) return false;
        return t.fill();
    }

    /// Decodes the next event from buffered input, or null if more bytes are
    /// needed. Never blocks for longer than the ESC delay.
    pub fn nextEvent(t: *Terminal) ?Event {
        while (true) {
            if (t.in_len == 0) return null;
            const r = parse(t.inbuf[0..t.in_len]);
            switch (r) {
                .incomplete => {
                    // Either wait for the rest or flush as plain keys.
                    if (t.waitMore()) continue;
                    if (t.inbuf[0] == 0x1b) {
                        if (t.in_len == 1) {
                            t.consume(1);
                            return .{ .key = .{ .code = K.escape } };
                        }
                        // Broken sequence: emit ESC and keep the rest.
                        t.consume(1);
                        return .{ .key = .{ .code = K.escape } };
                    }
                    // Partial UTF-8: drop a byte.
                    t.consume(1);
                    continue;
                },
                .skip => |n| {
                    t.consume(n);
                    continue;
                },
                .event => |ev| {
                    switch (ev.ev) {
                        .paste_start => {
                            t.consume(ev.len);
                            t.paste.clearRetainingCapacity();
                            // Read until the end marker.
                            while (true) {
                                if (std.mem.find(u8, t.inbuf[0..t.in_len], "\x1b[201~")) |pos| {
                                    t.paste.appendSlice(t.gpa, t.inbuf[0..pos]) catch {};
                                    t.consume(pos + 6);
                                    break;
                                }
                                // keep a tail that could be a partial end marker
                                const keep = @min(t.in_len, 5);
                                t.paste.appendSlice(t.gpa, t.inbuf[0 .. t.in_len - keep]) catch {};
                                t.consume(t.in_len - keep);
                                var pfd = [1]sys.pollfd{.{ .fd = t.in_fd, .events = sys.POLL.IN, .revents = 0 }};
                                const n = sys.poll(&pfd, 500) catch break;
                                if (n == 0 or !t.fill()) {
                                    t.paste.appendSlice(t.gpa, t.inbuf[0..t.in_len]) catch {};
                                    t.in_len = 0;
                                    break;
                                }
                            }
                            return .{ .paste = t.paste.items };
                        },
                        .key => |k| {
                            t.consume(ev.len);
                            return .{ .key = k };
                        },
                        .mouse => |m| {
                            t.consume(ev.len);
                            return .{ .mouse = m };
                        },
                        .focus_in => {
                            t.consume(ev.len);
                            return .focus_in;
                        },
                        .focus_out => {
                            t.consume(ev.len);
                            return .focus_out;
                        },
                    }
                },
            }
        }
    }
};

const Parsed = union(enum) {
    incomplete,
    skip: usize,
    event: struct { ev: RawEvent, len: usize },
};

const RawEvent = union(enum) {
    key: Key,
    mouse: Mouse,
    paste_start,
    focus_in,
    focus_out,
};

fn keyEv(k: Key, len: usize) Parsed {
    return .{ .event = .{ .ev = .{ .key = k }, .len = len } };
}

fn applyMods(k: *Key, m: u32) void {
    if (m < 2) return;
    const bits = m - 1;
    if (bits & 1 != 0) k.shift = true;
    if (bits & 2 != 0) k.alt = true;
    if (bits & 4 != 0) k.ctrl = true;
}

fn controlKey(b: u8) Key {
    return switch (b) {
        0x0d => .{ .code = K.enter },
        0x09 => .{ .code = K.tab },
        0x7f => .{ .code = K.backspace },
        0x08 => .{ .code = 'h', .ctrl = true },
        0x00 => .{ .code = ' ', .ctrl = true },
        0x1b => .{ .code = K.escape },
        0x01...0x07, 0x0a...0x0c, 0x0e...0x1a => .{ .code = @as(u21, b) + 'a' - 1, .ctrl = true },
        0x1c => .{ .code = '\\', .ctrl = true },
        0x1d => .{ .code = ']', .ctrl = true },
        0x1e => .{ .code = '^', .ctrl = true },
        0x1f => .{ .code = '_', .ctrl = true },
        else => .{ .code = b },
    };
}

/// Parses one event from the start of `b`.
fn parse(b: []const u8) Parsed {
    const c = b[0];
    if (c != 0x1b) {
        if (c < 0x20 or c == 0x7f) return keyEv(controlKey(c), 1);
        if (c < 0x80) return keyEv(.{ .code = c }, 1);
        const len = std.unicode.utf8ByteSequenceLength(c) catch return .{ .skip = 1 };
        if (b.len < len) return .incomplete;
        const cp = std.unicode.utf8Decode(b[0..len]) catch return .{ .skip = 1 };
        return keyEv(.{ .code = cp }, len);
    }
    if (b.len == 1) return .incomplete;
    const c1 = b[1];
    if (c1 == '[') return parseCsi(b);
    if (c1 == 'O') {
        if (b.len < 3) return .incomplete;
        const code: ?u21 = switch (b[2]) {
            'A' => K.up,
            'B' => K.down,
            'C' => K.right,
            'D' => K.left,
            'H' => K.home,
            'F' => K.end,
            'P' => K.f1,
            'Q' => K.f1 + 1,
            'R' => K.f1 + 2,
            'S' => K.f1 + 3,
            'M' => K.enter,
            else => null,
        };
        if (code) |cd| return keyEv(.{ .code = cd }, 3);
        return .{ .skip = 3 };
    }
    if (c1 == '_' or c1 == 'P' or c1 == ']') {
        // APC / DCS / OSC: skip until ST or BEL.
        var i: usize = 2;
        while (i < b.len) : (i += 1) {
            if (b[i] == 0x07) return .{ .skip = i + 1 };
            if (b[i] == 0x1b and i + 1 < b.len and b[i + 1] == '\\') return .{ .skip = i + 2 };
        }
        return .incomplete;
    }
    // Alt + key
    if (c1 == 0x1b) {
        if (b.len >= 3 and (b[2] == '[' or b[2] == 'O')) {
            // ESC ESC [ ... : alt + special key
            const inner = parse(b[1..]);
            switch (inner) {
                .event => |ev| switch (ev.ev) {
                    .key => |k| {
                        var kk = k;
                        kk.alt = true;
                        return keyEv(kk, ev.len + 1);
                    },
                    else => return inner,
                },
                .incomplete => return .incomplete,
                .skip => |n| return .{ .skip = n + 1 },
            }
        }
        return keyEv(.{ .code = K.escape, .alt = true }, 2);
    }
    if (c1 < 0x20 or c1 == 0x7f) {
        var k = controlKey(c1);
        k.alt = true;
        return keyEv(k, 2);
    }
    if (c1 < 0x80) return keyEv(.{ .code = c1, .alt = true }, 2);
    const len = std.unicode.utf8ByteSequenceLength(c1) catch return .{ .skip = 2 };
    if (b.len < 1 + len) return .incomplete;
    const cp = std.unicode.utf8Decode(b[1 .. 1 + len]) catch return .{ .skip = 2 };
    return keyEv(.{ .code = cp, .alt = true }, 1 + len);
}

fn parseCsi(b: []const u8) Parsed {
    // ESC [ params final
    var i: usize = 2;
    if (b.len > 2 and b[2] == 'M') {
        // Legacy X10 mouse: ESC [ M b x y
        if (b.len < 6) return .incomplete;
        const cb = b[3] -% 32;
        return mouseEvent(cb, @as(u32, b[4]) -| 33, @as(u32, b[5]) -| 33, cb & 3 == 3, 6);
    }
    while (i < b.len) : (i += 1) {
        const ch = b[i];
        if (ch >= 0x40 and ch <= 0x7e) break;
    }
    if (i >= b.len) {
        if (b.len > 64) return .{ .skip = 1 };
        return .incomplete;
    }
    const final = b[i];
    const params = b[2..i];
    const len = i + 1;

    if (params.len > 0 and params[0] == '<' and (final == 'M' or final == 'm')) {
        var it = std.mem.tokenizeScalar(u8, params[1..], ';');
        const cb = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
        const x = std.fmt.parseInt(u32, it.next() orelse "1", 10) catch 1;
        const y = std.fmt.parseInt(u32, it.next() orelse "1", 10) catch 1;
        return mouseEvent(cb, x -| 1, y -| 1, final == 'm', len);
    }
    if (params.len > 0 and (params[0] == '?' or params[0] == '>' or params[0] == '=')) return .{ .skip = len };

    // Split numeric params.
    var nums = [4]u32{ 0, 0, 0, 0 };
    var nn: usize = 0;
    var it = std.mem.splitScalar(u8, params, ';');
    while (it.next()) |p| {
        if (nn >= nums.len) break;
        const main = if (std.mem.findScalar(u8, p, ':')) |colon| p[0..colon] else p;
        nums[nn] = std.fmt.parseInt(u32, main, 10) catch 0;
        nn += 1;
    }
    var k: Key = .{ .code = 0 };
    switch (final) {
        'A' => k.code = K.up,
        'B' => k.code = K.down,
        'C' => k.code = K.right,
        'D' => k.code = K.left,
        'H' => k.code = K.home,
        'F' => k.code = K.end,
        'E' => k.code = K.begin,
        'Z' => {
            k.code = K.back_tab;
            return keyEv(k, len);
        },
        'P' => k.code = K.f1,
        'Q' => k.code = K.f1 + 1,
        'R' => k.code = K.f1 + 2,
        'S' => k.code = K.f1 + 3,
        'I' => return .{ .event = .{ .ev = .focus_in, .len = len } },
        'O' => return .{ .event = .{ .ev = .focus_out, .len = len } },
        '~' => {
            switch (nums[0]) {
                1, 7 => k.code = K.home,
                2 => k.code = K.insert,
                3 => k.code = K.delete,
                4, 8 => k.code = K.end,
                5 => k.code = K.page_up,
                6 => k.code = K.page_down,
                11...15 => k.code = K.f1 + @as(u21, @intCast(nums[0] - 11)),
                17...21 => k.code = K.f1 + 5 + @as(u21, @intCast(nums[0] - 17)),
                23...26 => k.code = K.f1 + 10 + @as(u21, @intCast(nums[0] - 23)),
                28, 29 => k.code = K.f1 + 14 + @as(u21, @intCast(nums[0] - 28)),
                31...34 => k.code = K.f1 + 16 + @as(u21, @intCast(nums[0] - 31)),
                200 => return .{ .event = .{ .ev = .paste_start, .len = len } },
                201 => return .{ .skip = len },
                27 => {
                    // xterm modifyOtherKeys: CSI 27 ; mod ; code ~
                    k.code = @intCast(@min(nums[2], 0x10FFFF));
                    if (k.code == 13) k.code = K.enter;
                    if (k.code == 9) k.code = K.tab;
                    if (k.code == 27) k.code = K.escape;
                    if (k.code == 127) k.code = K.backspace;
                    applyMods(&k, nums[1]);
                    return keyEv(k, len);
                },
                else => return .{ .skip = len },
            }
            if (nn >= 2) applyMods(&k, nums[1]);
            return keyEv(k, len);
        },
        'u' => {
            // kitty keyboard protocol / fixterms: CSI code ; mod u
            k.code = switch (nums[0]) {
                13 => K.enter,
                9 => K.tab,
                27 => K.escape,
                127 => K.backspace,
                else => @intCast(@min(nums[0], 0x10FFFF)),
            };
            if (nn >= 2) applyMods(&k, nums[1]);
            if (k.ctrl and k.code >= 'A' and k.code <= 'Z') k.code += 32;
            return keyEv(k, len);
        },
        else => return .{ .skip = len },
    }
    if (nn >= 2) applyMods(&k, nums[1]);
    return keyEv(k, len);
}

fn mouseEvent(cb: u32, x: u32, y: u32, release: bool, len: usize) Parsed {
    var m: Mouse = .{
        .x = @intCast(@min(x, 65535)),
        .y = @intCast(@min(y, 65535)),
        .button = .none,
        .pressed = false,
        .released = release,
        .motion = cb & 32 != 0,
        .shift = cb & 4 != 0,
        .alt = cb & 8 != 0,
        .ctrl = cb & 16 != 0,
    };
    const base = cb & 0b11000011;
    m.button = switch (base) {
        0 => .left,
        1 => .middle,
        2 => .right,
        64 => .wheel_up,
        65 => .wheel_down,
        66 => .wheel_left,
        67 => .wheel_right,
        else => .none,
    };
    if (!release and !m.motion) m.pressed = true;
    return .{ .event = .{ .ev = .{ .mouse = m }, .len = len } };
}

// ---------------------------------------------------------------------------
// Key names (ranger keybinding syntax)

const NamedKey = struct { name: []const u8, key: Key };

const named_keys = [_]NamedKey{
    .{ .name = "cr", .key = .{ .code = K.enter } },
    .{ .name = "enter", .key = .{ .code = K.enter } },
    .{ .name = "return", .key = .{ .code = K.enter } },
    .{ .name = "space", .key = .{ .code = ' ' } },
    .{ .name = "esc", .key = .{ .code = K.escape } },
    .{ .name = "escape", .key = .{ .code = K.escape } },
    .{ .name = "down", .key = .{ .code = K.down } },
    .{ .name = "up", .key = .{ .code = K.up } },
    .{ .name = "left", .key = .{ .code = K.left } },
    .{ .name = "right", .key = .{ .code = K.right } },
    .{ .name = "pagedown", .key = .{ .code = K.page_down } },
    .{ .name = "pageup", .key = .{ .code = K.page_up } },
    .{ .name = "home", .key = .{ .code = K.home } },
    .{ .name = "end", .key = .{ .code = K.end } },
    .{ .name = "tab", .key = .{ .code = K.tab } },
    .{ .name = "s-tab", .key = .{ .code = K.back_tab } },
    .{ .name = "backtab", .key = .{ .code = K.back_tab } },
    .{ .name = "bs", .key = .{ .code = K.backspace } },
    .{ .name = "backspace", .key = .{ .code = K.backspace } },
    .{ .name = "backspace2", .key = .{ .code = K.backspace } },
    .{ .name = "delete", .key = .{ .code = K.delete } },
    .{ .name = "del", .key = .{ .code = K.delete } },
    .{ .name = "insert", .key = .{ .code = K.insert } },
    .{ .name = "lt", .key = .{ .code = '<' } },
    .{ .name = "gt", .key = .{ .code = '>' } },
    .{ .name = "nop", .key = .{ .code = K.passive } },
    .{ .name = "any", .key = .{ .code = K.any } },
    .{ .name = "bg", .key = .{ .code = K.bg } },
    .{ .name = "allow_quantifiers", .key = .{ .code = K.allow_quantifiers } },
};

/// Parses a single `<...>` key name (without the angle brackets).
pub fn parseKeyName(name_in: []const u8) ?Key {
    var buf: [64]u8 = undefined;
    if (name_in.len == 0 or name_in.len > buf.len) return null;
    const name = std.ascii.lowerString(&buf, name_in);
    for (named_keys) |nk| if (std.mem.eql(u8, nk.name, name)) return nk.key;
    if (name.len >= 2 and name[0] == 'f') {
        const n = std.fmt.parseInt(u21, name[1..], 10) catch 0;
        if (n >= 1 and n <= 24) return .{ .code = K.f1 + n - 1 };
    }
    // Modifier prefixes: c-, a-, m-, s-
    if (name.len >= 3 and name[1] == '-') {
        const rest_orig = name_in[2..];
        var k: Key = undefined;
        if (unicode.cpCount(rest_orig) == 1) {
            const d = unicode.decode(rest_orig, 0);
            k = .{ .code = d.cp };
        } else {
            k = parseKeyName(rest_orig) orelse return null;
        }
        switch (name[0]) {
            'c' => {
                k.ctrl = true;
                if (k.code >= 'A' and k.code <= 'Z') k.code += 32;
                if (k.code == K.tab) return .{ .code = 'i', .ctrl = true };
            },
            'a', 'm' => k.alt = true,
            's' => {
                if (k.code == K.tab) return .{ .code = K.back_tab };
                k.shift = true;
            },
            else => return null,
        }
        return k;
    }
    return null;
}

/// Parses a key sequence like `gg`, `<C-f>`, `m<any>` into keys.
pub fn parseKeys(gpa: std.mem.Allocator, s: []const u8) ![]Key {
    var out: std.ArrayList(Key) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '<') {
            if (std.mem.findScalarPos(u8, s, i + 1, '>')) |end| {
                if (end > i + 1) {
                    if (parseKeyName(s[i + 1 .. end])) |k| {
                        try out.append(gpa, k);
                        i = end + 1;
                        continue;
                    }
                }
            }
        }
        const d = unicode.decode(s, i);
        try out.append(gpa, .{ .code = d.cp });
        i += d.len;
    }
    return out.toOwnedSlice(gpa);
}

/// Formats a key in ranger notation (e.g. `<C-f>`, `g`, `<Space>`).
pub fn keyName(k: Key, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    keyNameW(k, &w) catch {};
    return w.buffered();
}

pub fn keyNameW(k: Key, w: *std.Io.Writer) !void {
    const base: ?[]const u8 = switch (k.code) {
        K.up => "up",
        K.down => "down",
        K.left => "left",
        K.right => "right",
        K.home => "home",
        K.end => "end",
        K.page_up => "pageup",
        K.page_down => "pagedown",
        K.insert => "insert",
        K.delete => "delete",
        K.backspace => "backspace",
        K.tab => "tab",
        K.enter => "cr",
        K.escape => "esc",
        K.back_tab => "s-tab",
        K.any => "any",
        K.bg => "bg",
        ' ' => "space",
        else => null,
    };
    const has_mod = k.ctrl or k.alt or k.shift;
    if (base == null and !has_mod and k.code < K.first_special) {
        var tmp: [4]u8 = undefined;
        try w.writeAll(unicode.encode(k.code, &tmp));
        return;
    }
    try w.writeByte('<');
    if (k.ctrl) try w.writeAll("C-");
    if (k.alt) try w.writeAll("A-");
    if (k.shift) try w.writeAll("S-");
    if (base) |b| {
        try w.writeAll(b);
    } else if (k.code >= K.f1 and k.code < K.f1 + 24) {
        try w.print("F{d}", .{k.code - K.f1 + 1});
    } else {
        var tmp: [4]u8 = undefined;
        try w.writeAll(unicode.encode(k.code, &tmp));
    }
    try w.writeByte('>');
}

test "parse keys" {
    const a = std.testing.allocator;
    const ks = try parseKeys(a, "g<C-f><A-j><space>x<F5>");
    defer a.free(ks);
    try std.testing.expectEqual(@as(usize, 6), ks.len);
    try std.testing.expect(ks[1].ctrl and ks[1].code == 'f');
    try std.testing.expect(ks[2].alt and ks[2].code == 'j');
    try std.testing.expect(ks[3].code == ' ');
    try std.testing.expect(ks[5].code == K.f1 + 4);
}

test "parse input" {
    switch (parse("\x1b[1;5A")) {
        .event => |e| {
            try std.testing.expect(e.ev.key.ctrl and e.ev.key.code == K.up);
            try std.testing.expectEqual(@as(usize, 6), e.len);
        },
        else => return error.TestFailed,
    }
    switch (parse("\x1b[<0;10;5M")) {
        .event => |e| {
            try std.testing.expect(e.ev.mouse.button == .left and e.ev.mouse.x == 9 and e.ev.mouse.y == 4);
        },
        else => return error.TestFailed,
    }
    switch (parse("\x01")) {
        .event => |e| try std.testing.expect(e.ev.key.ctrl and e.ev.key.code == 'a'),
        else => return error.TestFailed,
    }
}
