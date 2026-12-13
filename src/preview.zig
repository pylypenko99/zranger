//! File previews, computed by worker threads and cached by path.
//!
//! Built-in previewers need no external programs: syntax highlighted text,
//! images (decoded natively), archive listings, ELF summaries and hex dumps.
//! A ranger-style preview script (scope.sh) is still supported, with the same
//! exit code protocol.
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");
const unicode = @import("unicode.zig");
const screen = @import("screen.zig");
const Style = screen.Style;
const colorscheme = @import("colorscheme.zig");
const Token = colorscheme.Token;
const loader = @import("loader.zig");
const mime = @import("mime.zig");
const image = @import("image.zig");
const highlight = @import("highlight.zig");
const archive = @import("archive.zig");
const dirmod = @import("dir.zig");
const fm_mod = @import("fm.zig");
const FM = fm_mod.FM;
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// Styled text

pub const Seg = struct {
    off: u32,
    len: u32,
    style: Style = .{},
    tok: Token = .plain,
    use_tok: bool = false,
};

pub const Line = struct {
    seg_off: u32 = 0,
    seg_len: u32 = 0,
    width: u32 = 0,
};

/// Immutable, reference counted styled text (shared between the preview
/// cache, the preview column and the pager).
pub const Text = struct {
    gpa: Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    buf: []u8 = &.{},
    segs: []Seg = &.{},
    lines: []Line = &.{},
    max_width: usize = 0,

    pub fn retain(t: *Text) *Text {
        _ = t.refs.fetchAdd(1, .monotonic);
        return t;
    }

    pub fn release(t: *Text) void {
        if (t.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = t.gpa;
        gpa.free(t.buf);
        gpa.free(t.segs);
        gpa.free(t.lines);
        gpa.destroy(t);
    }

    pub fn bytes(t: *const Text) usize {
        return t.buf.len + t.segs.len * @sizeOf(Seg) + t.lines.len * @sizeOf(Line);
    }

    /// Parses text with ANSI SGR color codes (like ranger's ansi module).
    pub fn fromAnsi(gpa: Allocator, data: []const u8, wrap: bool) !*Text {
        _ = wrap;
        var b = Builder.init(gpa);
        errdefer b.deinit();
        var st: Style = .{};
        var i: usize = 0;
        var run_start: usize = 0;
        while (i < data.len) {
            const c = data[i];
            if (c == 0x1b) {
                try b.addStyled(data[run_start..i], st);
                // CSI
                if (i + 1 < data.len and data[i + 1] == '[') {
                    var j = i + 2;
                    while (j < data.len and (data[j] < 0x40 or data[j] > 0x7e)) j += 1;
                    if (j < data.len and data[j] == 'm') applySgr(&st, data[i + 2 .. j]);
                    i = @min(j + 1, data.len);
                } else if (i + 1 < data.len and data[i + 1] == ']') {
                    // OSC: until BEL or ST
                    var j = i + 2;
                    while (j < data.len and data[j] != 0x07 and !(data[j] == 0x1b and j + 1 < data.len and data[j + 1] == '\\')) j += 1;
                    i = if (j < data.len and data[j] == 0x07) j + 1 else @min(j + 2, data.len);
                } else {
                    i = @min(i + 2, data.len);
                }
                run_start = i;
                continue;
            }
            if (c == '\n') {
                var end = i;
                if (end > run_start and data[end - 1] == '\r') end -= 1;
                try b.addStyled(data[run_start..end], st);
                try b.newline();
                i += 1;
                run_start = i;
                continue;
            }
            i += 1;
        }
        try b.addStyled(data[run_start..], st);
        return b.finish();
    }

    pub fn fromPlain(gpa: Allocator, data: []const u8) !*Text {
        var b = Builder.init(gpa);
        errdefer b.deinit();
        var it = std.mem.splitScalar(u8, data, '\n');
        var first = true;
        while (it.next()) |line_in| {
            if (!first) try b.newline();
            first = false;
            var line = line_in;
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            try b.addTok(line, .plain);
        }
        // trailing newline does not make an extra line
        if (data.len > 0 and data[data.len - 1] == '\n') b.dropEmptyLastLine();
        return b.finish();
    }
};

pub fn applySgr(st: *Style, params: []const u8) void {
    if (params.len == 0) {
        st.* = .{};
        return;
    }
    var vals: [32]u16 = undefined;
    var n: usize = 0;
    var it = std.mem.splitAny(u8, params, ";:");
    while (it.next()) |p| {
        if (n >= vals.len) break;
        vals[n] = std.fmt.parseInt(u16, p, 10) catch 0;
        n += 1;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const v = vals[i];
        switch (v) {
            0 => st.* = .{},
            1 => st.attr.bold = true,
            2 => st.attr.dim = true,
            3 => st.attr.italic = true,
            4 => st.attr.underline = true,
            5, 6 => st.attr.blink = true,
            7 => st.attr.reverse = true,
            8 => st.attr.invisible = true,
            9 => st.attr.strike = true,
            21, 22 => {
                st.attr.bold = false;
                st.attr.dim = false;
            },
            23 => st.attr.italic = false,
            24 => st.attr.underline = false,
            25 => st.attr.blink = false,
            27 => st.attr.reverse = false,
            28 => st.attr.invisible = false,
            29 => st.attr.strike = false,
            30...37 => st.fg = .{ .idx = @intCast(v - 30) },
            39 => st.fg = .default,
            40...47 => st.bg = .{ .idx = @intCast(v - 40) },
            49 => st.bg = .default,
            90...97 => st.fg = .{ .idx = @intCast(v - 90 + 8) },
            100...107 => st.bg = .{ .idx = @intCast(v - 100 + 8) },
            38, 48 => {
                const is_fg = v == 38;
                if (i + 2 < n and vals[i + 1] == 5) {
                    const col: screen.Color = .{ .idx = @intCast(@min(vals[i + 2], 255)) };
                    if (is_fg) st.fg = col else st.bg = col;
                    i += 2;
                } else if (i + 4 < n and vals[i + 1] == 2) {
                    const col: screen.Color = .{ .rgb = .{ @intCast(@min(vals[i + 2], 255)), @intCast(@min(vals[i + 3], 255)), @intCast(@min(vals[i + 4], 255)) } };
                    if (is_fg) st.fg = col else st.bg = col;
                    i += 4;
                }
            },
            else => {},
        }
    }
}

/// Accumulates styled lines (tabs expanded to 4 columns, control characters
/// made visible).
pub const Builder = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    segs: std.ArrayList(Seg) = .empty,
    lines: std.ArrayList(Line) = .empty,
    cur: Line = .{},
    col: usize = 0,
    max_width: usize = 0,
    max_lines: usize = std.math.maxInt(usize),

    pub fn init(gpa: Allocator) Builder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(b: *Builder) void {
        b.buf.deinit(b.gpa);
        b.segs.deinit(b.gpa);
        b.lines.deinit(b.gpa);
    }

    pub fn full(b: *const Builder) bool {
        return b.lines.items.len >= b.max_lines;
    }

    fn appendText(b: *Builder, text: []const u8) !void {
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (c == '\t') {
                const n = 4 - (b.col % 4);
                try b.buf.appendNTimes(b.gpa, ' ', n);
                b.col += n;
                i += 1;
                continue;
            }
            if (c < 0x20 or c == 0x7f) {
                // ranger shows control characters raw; make them visible
                try b.buf.append(b.gpa, '?');
                b.col += 1;
                i += 1;
                continue;
            }
            if (c < 0x80) {
                try b.buf.append(b.gpa, c);
                b.col += 1;
                i += 1;
                continue;
            }
            const d = unicode.decode(text, i);
            if (d.cp == 0xFFFD and !(i + 2 < text.len and text[i] == 0xEF and text[i + 1] == 0xBF and text[i + 2] == 0xBD)) {
                try b.buf.appendSlice(b.gpa, "\xEF\xBF\xBD");
            } else {
                try b.buf.appendSlice(b.gpa, text[i .. i + d.len]);
            }
            b.col += unicode.cpWidth(d.cp);
            i += d.len;
        }
    }

    pub fn addTok(b: *Builder, text: []const u8, tok: Token) !void {
        if (text.len == 0 or b.full()) return;
        const off = b.buf.items.len;
        try b.appendText(text);
        try b.pushSeg(.{ .off = @intCast(off), .len = @intCast(b.buf.items.len - off), .tok = tok, .use_tok = true });
    }

    pub fn addStyled(b: *Builder, text: []const u8, st: Style) !void {
        if (text.len == 0 or b.full()) return;
        const off = b.buf.items.len;
        try b.appendText(text);
        try b.pushSeg(.{ .off = @intCast(off), .len = @intCast(b.buf.items.len - off), .style = st });
    }

    fn pushSeg(b: *Builder, s: Seg) !void {
        // merge with the previous segment when the style is the same
        if (b.cur.seg_len > 0) {
            const last = &b.segs.items[b.segs.items.len - 1];
            if (last.off + last.len == s.off and last.use_tok == s.use_tok and
                ((s.use_tok and last.tok == s.tok) or (!s.use_tok and last.style.eql(s.style))))
            {
                last.len += s.len;
                return;
            }
        } else {
            b.cur.seg_off = @intCast(b.segs.items.len);
        }
        try b.segs.append(b.gpa, s);
        b.cur.seg_len += 1;
    }

    pub fn newline(b: *Builder) !void {
        if (b.full()) return;
        b.cur.width = @intCast(b.col);
        b.max_width = @max(b.max_width, b.col);
        if (b.cur.seg_len == 0) b.cur.seg_off = @intCast(b.segs.items.len);
        try b.lines.append(b.gpa, b.cur);
        b.cur = .{};
        b.col = 0;
    }

    fn dropEmptyLastLine(b: *Builder) void {
        // nothing: the line in progress is empty and will not be added
        _ = b;
    }

    pub fn finish(b: *Builder) !*Text {
        if ((b.cur.seg_len > 0 or b.col > 0) and !b.full()) try b.newline();
        const t = try b.gpa.create(Text);
        t.* = .{
            .gpa = b.gpa,
            .buf = try b.buf.toOwnedSlice(b.gpa),
            .segs = try b.segs.toOwnedSlice(b.gpa),
            .lines = try b.lines.toOwnedSlice(b.gpa),
            .max_width = b.max_width,
        };
        return t;
    }
};

// ---------------------------------------------------------------------------
// Cache

pub const Kind = enum { none, text, image };
pub const State = enum { loading, ready };

pub const Preview = struct {
    path: []u8,
    mtime: i64 = 0,
    size: u64 = 0,
    state: State = .loading,
    kind: Kind = .none,
    text: ?*Text = null,
    image: ?*image.Image = null,
    /// Size the script output was made for, and whether it depends on it.
    w: usize = 0,
    h: usize = 0,
    fixed_w: bool = true,
    fixed_h: bool = true,
    last_used: i64 = 0,
    gen: u32 = 0,
    job: ?*Job = null,

    fn setResult(p: *Preview, kind: Kind, text: ?*Text, img: ?*image.Image) void {
        if (p.text) |t| t.release();
        if (p.image) |i| i.release();
        p.kind = kind;
        p.text = text;
        p.image = img;
        p.state = .ready;
    }

    fn destroy(p: *Preview, gpa: Allocator) void {
        if (p.job) |j| j.job.cancel();
        if (p.text) |t| t.release();
        if (p.image) |i| i.release();
        gpa.free(p.path);
        gpa.destroy(p);
    }

    fn bytes(p: *const Preview) usize {
        var n: usize = 0;
        if (p.text) |t| n += t.bytes();
        if (p.image) |i| n += i.pixels.len;
        return n;
    }
};

pub const Cache = struct {
    gpa: Allocator,
    map: std.StringHashMapUnmanaged(*Preview) = .empty,
    gen: u32 = 0,

    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *Cache) void {
        c.clear();
        c.map.deinit(c.gpa);
    }

    pub fn clear(c: *Cache) void {
        var it = c.map.valueIterator();
        while (it.next()) |p| {
            if (p.*.job) |j| j.owner = null;
            p.*.destroy(c.gpa);
        }
        c.map.clearRetainingCapacity();
    }

    pub fn lookup(c: *Cache, path: []const u8) ?*Preview {
        return c.map.get(path);
    }

    /// Forgets the preview of one file (ranger's update_preview). Returns
    /// false if there was none.
    pub fn remove(c: *Cache, path: []const u8) bool {
        const kv = c.map.fetchRemove(path) orelse return false;
        if (kv.value.job) |j| j.owner = null;
        kv.value.destroy(c.gpa);
        return true;
    }

    /// Returns the preview for `path`, starting a background job when it is
    /// missing or outdated. `e` (if given) provides the cached stat.
    pub fn request(c: *Cache, fm: *FM, path: []const u8, e: ?*const dirmod.Entry, cols: usize, rows: usize) ?*Preview {
        var mtime: i64 = 0;
        var size: u64 = 0;
        if (e) |en| {
            mtime = en.st.mtime;
            size = en.st.size;
        } else {
            const st = sys.stat(path) catch return null;
            mtime = st.mtime;
            size = st.size;
        }
        const now = sys.monoMs();
        if (c.map.get(path)) |p| {
            p.last_used = now;
            const stale = p.mtime != mtime or p.size != size or
                (!p.fixed_w and p.w != cols) or (!p.fixed_h and p.h != rows);
            if (stale and p.job == null) {
                p.mtime = mtime;
                p.size = size;
                c.start(fm, p, cols, rows);
            }
            return p;
        }
        c.evict();
        const p = c.gpa.create(Preview) catch return null;
        p.* = .{ .path = c.gpa.dupe(u8, path) catch {
            c.gpa.destroy(p);
            return null;
        }, .mtime = mtime, .size = size, .last_used = now };
        c.map.put(c.gpa, p.path, p) catch {
            p.destroy(c.gpa);
            return null;
        };
        c.start(fm, p, cols, rows);
        return p;
    }

    fn evict(c: *Cache) void {
        const max_entries = 96;
        const max_bytes: usize = 384 << 20;
        while (true) {
            var total: usize = 0;
            var oldest: ?*Preview = null;
            var it = c.map.valueIterator();
            while (it.next()) |pp| {
                const p = pp.*;
                total += p.bytes();
                if (p.job != null) continue;
                if (oldest == null or p.last_used < oldest.?.last_used) oldest = p;
            }
            if (c.map.count() < max_entries and total < max_bytes) return;
            const o = oldest orelse return;
            _ = c.map.remove(o.path);
            o.destroy(c.gpa);
        }
    }

    fn start(c: *Cache, fm: *FM, p: *Preview, cols: usize, rows: usize) void {
        const s = &fm.cfg.eff;
        c.gen +%= 1;
        p.gen = c.gen;
        p.state = .loading;
        p.w = cols;
        p.h = rows;
        const j = c.gpa.create(Job) catch return;
        var script: ?[]u8 = null;
        if (s.use_preview_script) {
            // Like ranger, an unset preview_script means scope.sh in the
            // config directory, if there is one; otherwise the built-in
            // previewers take ranger's bundled scope.sh's place.
            var cb: [sys.PATH_MAX]u8 = undefined;
            const configured: ?[]const u8 = s.preview_script orelse
                if (!fm.args.clean) fm.confPath(&cb, "scope.sh") else null;
            if (configured) |ps| {
                const sp = util.expandTilde(c.gpa, ps, fm.home) catch null;
                if (sp) |x| {
                    if (sys.access(x, sys.X_OK)) script = x else c.gpa.free(x);
                }
            }
        }
        j.* = .{
            .job = .{ .run = Job.run, .finish = Job.finish },
            .gpa = c.gpa,
            .owner = c,
            .gen = p.gen,
            .path = c.gpa.dupe(u8, p.path) catch {
                c.gpa.destroy(j);
                return;
            },
            .cols = cols,
            .rows = rows,
            .preview_images = s.preview_images,
            .highlight = s.syntax_highlighting,
            .hex = s.preview_hex,
            .script = script,
            .cache_dir = c.gpa.dupe(u8, fm.cachedir) catch "",
            .envp_src = fm.env,
        };
        if (script != null) j.envp = buildEnvp(c.gpa, fm.env) catch null;
        p.job = j;
        fm.pool.submit(&j.job, .high);
    }

    fn onDone(c: *Cache, j: *Job) void {
        const p = c.map.get(j.path) orelse return;
        if (p.job == j) p.job = null;
        if (p.gen != j.gen) return;
        if (!j.job.ran) {
            p.state = .ready;
            return;
        }
        p.fixed_w = j.fixed_w;
        p.fixed_h = j.fixed_h;
        p.setResult(j.kind, j.text, j.img);
        j.text = null;
        j.img = null;
    }
};

fn buildEnvp(gpa: Allocator, env: *std.process.Environ.Map) ![*:null]const ?[*:0]const u8 {
    const ks = env.keys();
    const vs = env.values();
    const envp = try gpa.allocSentinel(?[*:0]const u8, ks.len, null);
    for (ks, vs, 0..) |k, v, i| envp[i] = (try std.fmt.allocPrintSentinel(gpa, "{s}={s}", .{ k, v }, 0)).ptr;
    return envp;
}

fn freeEnvp(gpa: Allocator, envp: [*:null]const ?[*:0]const u8) void {
    var i: usize = 0;
    while (envp[i]) |e| : (i += 1) gpa.free(std.mem.span(e));
    gpa.free(envp[0 .. i + 1]);
}

// ---------------------------------------------------------------------------
// Jobs

pub const Job = struct {
    job: loader.Job,
    gpa: Allocator,
    owner: ?*Cache,
    gen: u32,
    path: []u8,
    cols: usize,
    rows: usize,
    preview_images: bool,
    highlight: bool,
    hex: bool,
    script: ?[]u8,
    cache_dir: []const u8,
    envp_src: *std.process.Environ.Map,
    envp: ?[*:null]const ?[*:0]const u8 = null,
    // results
    kind: Kind = .none,
    text: ?*Text = null,
    img: ?*image.Image = null,
    fixed_w: bool = true,
    fixed_h: bool = true,

    fn run(jb: *loader.Job) void {
        const j: *Job = @fieldParentPtr("job", jb);
        if (j.script) |sp| {
            if (j.runScript(sp)) return;
        }
        j.builtin();
    }

    fn finish(jb: *loader.Job, ctx: *anyopaque) void {
        const j: *Job = @fieldParentPtr("job", jb);
        const fm: *FM = @ptrCast(@alignCast(ctx));
        _ = fm;
        if (j.owner) |c| c.onDone(j);
        if (j.text) |t| t.release();
        if (j.img) |i| i.release();
        if (j.script) |s| j.gpa.free(s);
        if (j.envp) |e| freeEnvp(j.gpa, e);
        if (j.cache_dir.len > 0) j.gpa.free(j.cache_dir);
        j.gpa.free(j.path);
        j.gpa.destroy(j);
    }

    fn setText(j: *Job, t: *Text) void {
        j.kind = .text;
        j.text = t;
    }

    /// Built-in previewers.
    fn builtin(j: *Job) void {
        const gpa = j.gpa;
        const st = sys.stat(j.path) catch return;
        if (st.isDir()) return;
        const fd = sys.openRead(j.path) catch {
            j.setText(Text.fromPlain(gpa, "not accessible") catch return);
            return;
        };
        defer sys.close(fd);
        var head_buf: [65536]u8 = undefined;
        const n = sys.readAll(fd, &head_buf) catch 0;
        const head = head_buf[0..n];
        if (n == 0) {
            j.setText(Text.fromPlain(gpa, "") catch return);
            return;
        }
        const name = util.basename(j.path);
        const sniffed = mime.sniff(head);
        if (j.preview_images and image.isSupported(head)) {
            if (j.job.isCancelled()) return;
            if (image.decodeFile(gpa, fd, st.size, head)) |img| {
                j.kind = .image;
                j.img = img;
                return;
            } else |_| {}
        }
        if (archive.detect(head, name)) |fmt| {
            const txt = archive.list(gpa, j.path, fmt, &j.job.cancelled) catch null;
            if (txt) |t| {
                defer gpa.free(t);
                j.setText(Text.fromAnsi(gpa, t, false) catch return);
                return;
            }
        }
        if (std.mem.startsWith(u8, head, "\x7fELF")) {
            const txt = elfInfo(gpa, head, st.size) catch null;
            if (txt) |t| {
                defer gpa.free(t);
                if (j.hex) {
                    var all: std.ArrayList(u8) = .empty;
                    defer all.deinit(gpa);
                    all.appendSlice(gpa, t) catch {};
                    all.appendSlice(gpa, "\n") catch {};
                    const ht = hexDump(gpa, head[0..@min(head.len, 4096)], 0) catch null;
                    if (ht) |h| {
                        defer gpa.free(h);
                        all.appendSlice(gpa, h) catch {};
                    }
                    j.setText(Text.fromAnsi(gpa, all.items, false) catch return);
                } else j.setText(Text.fromAnsi(gpa, t, false) catch return);
                return;
            }
        }
        const is_text = std.mem.startsWith(u8, sniffed, "text/") or std.mem.eql(u8, sniffed, "inode/x-empty") or
            std.mem.endsWith(u8, sniffed, "json") or std.mem.endsWith(u8, sniffed, "xml") or
            std.mem.eql(u8, sniffed, "image/svg+xml") or unicode.looksLikeText(head[0..@min(head.len, 8192)]);
        if (is_text) {
            // read a bounded amount of text
            const limit: usize = 2 << 20;
            var data: std.ArrayList(u8) = .empty;
            defer data.deinit(gpa);
            data.appendSlice(gpa, head) catch return;
            if (n == head_buf.len) {
                var buf: [65536]u8 = undefined;
                while (data.items.len < limit) {
                    if (j.job.isCancelled()) return;
                    const r = sys.read(fd, &buf) catch break;
                    if (r == 0) break;
                    data.appendSlice(gpa, buf[0..r]) catch break;
                }
            }
            var b = Builder.init(gpa);
            b.max_lines = 20000;
            if (j.highlight) {
                const lang = highlight.detect(name, data.items);
                highlight.render(&b, lang, data.items) catch {
                    b.deinit();
                    return;
                };
            } else {
                highlight.render(&b, .none, data.items) catch {
                    b.deinit();
                    return;
                };
            }
            j.setText(b.finish() catch {
                b.deinit();
                return;
            });
            return;
        }
        if (j.hex) {
            var info: std.ArrayList(u8) = .empty;
            defer info.deinit(gpa);
            var hb: [32]u8 = undefined;
            info.print(gpa, "\x1b[1m{s}\x1b[0m  {s}\n\n", .{ sniffed, util.humanReadable(&hb, st.size, .{}) }) catch {};
            const h = hexDump(gpa, head[0..@min(head.len, 16384)], 0) catch return;
            defer gpa.free(h);
            info.appendSlice(gpa, h) catch {};
            j.setText(Text.fromAnsi(gpa, info.items, false) catch return);
        }
    }

    /// Runs the preview script (ranger's scope.sh protocol). Returns true if
    /// the script produced a result (or explicitly asked for no preview).
    fn runScript(j: *Job, script: []const u8) bool {
        const gpa = j.gpa;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // image cache path: sha1 of the path, like ranger
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(j.path, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        sys.mkdirAll(j.cache_dir, 0o700) catch {};
        const cache_path = std.fmt.allocPrint(a, "{s}/{s}.jpg", .{ j.cache_dir, hex }) catch return false;
        var wb: [16]u8 = undefined;
        var hb: [16]u8 = undefined;
        const argv = [_][]const u8{
            script,
            j.path,
            std.fmt.bufPrint(&wb, "{d}", .{j.cols}) catch "80",
            std.fmt.bufPrint(&hb, "{d}", .{j.rows}) catch "24",
            cache_path,
            if (j.preview_images) "True" else "False",
        };
        const cargv = a.allocSentinel(?[*:0]const u8, argv.len, null) catch return false;
        for (argv, 0..) |s, i| cargv[i] = (a.dupeSentinel(u8, s, 0) catch return false).ptr;
        const envp = j.envp orelse return false;
        const fds = sys.pipe() catch return false;
        const pid = sys.fork() catch {
            sys.close(fds[0]);
            sys.close(fds[1]);
            return false;
        };
        if (pid == 0) {
            sys.close(fds[0]);
            sys.dup2(fds[1], 1) catch {};
            const nul = sys.open("/dev/null", .{ .ACCMODE = .RDWR }, 0) catch -1;
            if (nul >= 0) {
                sys.dup2(nul, 0) catch {};
                sys.dup2(nul, 2) catch {};
            }
            sys.setSignalDefault(.PIPE);
            sys.setSignalDefault(.INT);
            sys.execve(cargv[0].?, cargv, envp) catch {};
            sys.exit(127);
        }
        sys.close(fds[1]);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var buf: [65536]u8 = undefined;
        const deadline = sys.monoMs() + 30_000;
        var killed = false;
        while (true) {
            if (j.job.isCancelled() or sys.monoMs() > deadline) {
                sys.kill(pid, .KILL) catch {};
                killed = true;
                break;
            }
            var pfd = [1]sys.pollfd{.{ .fd = fds[0], .events = sys.POLL.IN, .revents = 0 }};
            const pr = sys.poll(&pfd, 200) catch break;
            if (pr == 0) continue;
            const r = sys.read(fds[0], &buf) catch break;
            if (r == 0) break;
            if (out.items.len < 8 << 20) out.appendSlice(gpa, buf[0..r]) catch break;
        }
        sys.close(fds[0]);
        const w = sys.waitpid(pid, 0) catch return false;
        if (killed) return true;
        if (!w.exited()) return false;
        const code = w.exitCode();
        switch (code) {
            0, 3, 4, 5 => {
                j.fixed_w = code == 3 or code == 5;
                j.fixed_h = code == 4 or code == 5;
                if (code == 0) {
                    j.fixed_w = false;
                    j.fixed_h = false;
                }
                j.setText(Text.fromAnsi(gpa, out.items, false) catch return true);
                return true;
            },
            1 => {
                j.kind = .none;
                return true;
            },
            2 => return false, // plain text: use the built-in text previewer
            6 => {
                if (image.decodePath(gpa, cache_path)) |img| {
                    j.kind = .image;
                    j.img = img;
                    return true;
                } else |_| return false;
            },
            7 => return false, // the file itself is an image: built-in decoder
            else => return false,
        }
    }
};

// ---------------------------------------------------------------------------
// Built-in formats

/// xxd-style hex dump with colored offsets.
pub fn hexDump(gpa: Allocator, data: []const u8, base: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var off: usize = 0;
    while (off < data.len) : (off += 16) {
        const row = data[off..@min(off + 16, data.len)];
        try out.print(gpa, "\x1b[34m{x:0>8}\x1b[0m: ", .{base + off});
        for (0..16) |i| {
            if (i < row.len) {
                const c = row[i];
                const color: []const u8 = if (c == 0) "\x1b[90m" else if (std.ascii.isPrint(c)) "\x1b[32m" else if (std.ascii.isWhitespace(c)) "\x1b[33m" else "\x1b[31m";
                try out.print(gpa, "{s}{x:0>2}\x1b[0m", .{ color, c });
            } else try out.appendSlice(gpa, "  ");
            if (i % 2 == 1) try out.append(gpa, ' ');
        }
        try out.append(gpa, ' ');
        for (row) |c| {
            if (std.ascii.isPrint(c)) {
                try out.print(gpa, "\x1b[32m{c}\x1b[0m", .{c});
            } else if (c == 0) {
                try out.appendSlice(gpa, "\x1b[90m.\x1b[0m");
            } else try out.appendSlice(gpa, "\x1b[31m.\x1b[0m");
        }
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

/// Summary of an ELF header.
pub fn elfInfo(gpa: Allocator, head: []const u8, file_size: u64) ![]u8 {
    if (head.len < 64) return error.Invalid;
    const class64 = head[4] == 2;
    const le = head[5] == 1;
    const rd16 = struct {
        fn f(b: []const u8, o: usize, little: bool) u16 {
            return if (little) std.mem.readInt(u16, b[o..][0..2], .little) else std.mem.readInt(u16, b[o..][0..2], .big);
        }
    }.f;
    const rd32 = struct {
        fn f(b: []const u8, o: usize, little: bool) u32 {
            return if (little) std.mem.readInt(u32, b[o..][0..4], .little) else std.mem.readInt(u32, b[o..][0..4], .big);
        }
    }.f;
    const rd64 = struct {
        fn f(b: []const u8, o: usize, little: bool) u64 {
            return if (little) std.mem.readInt(u64, b[o..][0..8], .little) else std.mem.readInt(u64, b[o..][0..8], .big);
        }
    }.f;
    const etype = rd16(head, 16, le);
    const machine = rd16(head, 18, le);
    const type_s: []const u8 = switch (etype) {
        1 => "relocatable",
        2 => "executable",
        3 => "shared object",
        4 => "core file",
        else => "unknown",
    };
    const mach_s: []const u8 = switch (machine) {
        3 => "Intel 80386",
        8 => "MIPS",
        20 => "PowerPC",
        21 => "PowerPC64",
        40 => "ARM",
        43 => "SPARC V9",
        50 => "IA-64",
        62 => "x86-64",
        183 => "ARM aarch64",
        243 => "RISC-V",
        247 => "eBPF",
        258 => "LoongArch",
        else => "unknown machine",
    };
    const osabi: []const u8 = switch (head[7]) {
        0 => "SYSV",
        3 => "GNU/Linux",
        9 => "FreeBSD",
        else => "other",
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var hb: [32]u8 = undefined;
    try out.print(gpa, "\x1b[1mELF {s} {s}\x1b[0m, {s}, {s}, {s}\n", .{
        if (class64) "64-bit" else "32-bit",
        if (le) "LSB" else "MSB",
        type_s,
        mach_s,
        osabi,
    });
    try out.print(gpa, "size: {s}\n", .{util.humanReadable(&hb, file_size, .{})});
    const entry: u64 = if (class64) rd64(head, 24, le) else rd32(head, 24, le);
    try out.print(gpa, "entry point: 0x{x}\n", .{entry});
    // program headers: look for an interpreter (dynamically linked or not)
    const phoff: u64 = if (class64) rd64(head, 32, le) else rd32(head, 28, le);
    const phentsize: u16 = rd16(head, if (class64) 54 else 42, le);
    const phnum: u16 = rd16(head, if (class64) 56 else 44, le);
    var interp: ?[]const u8 = null;
    var dynamic = false;
    var i: usize = 0;
    while (i < phnum) : (i += 1) {
        const o = phoff + i * phentsize;
        if (o + phentsize > head.len) break;
        const p_type = rd32(head, @intCast(o), le);
        if (p_type == 2) dynamic = true;
        if (p_type == 3) {
            const p_offset: u64 = if (class64) rd64(head, @intCast(o + 8), le) else rd32(head, @intCast(o + 4), le);
            const p_filesz: u64 = if (class64) rd64(head, @intCast(o + 32), le) else rd32(head, @intCast(o + 16), le);
            if (p_offset + p_filesz <= head.len and p_filesz > 0) interp = std.mem.sliceTo(head[@intCast(p_offset)..@intCast(p_offset + p_filesz)], 0);
        }
    }
    if (etype == 2 or etype == 3) {
        try out.print(gpa, "{s}\n", .{if (dynamic) "dynamically linked" else "statically linked"});
        if (interp) |ip| try out.print(gpa, "interpreter: {s}\n", .{ip});
    }
    return out.toOwnedSlice(gpa);
}

test "ansi text" {
    const gpa = std.testing.allocator;
    const t = try Text.fromAnsi(gpa, "a\x1b[31mred\x1b[0m\tx\nline2\n", false);
    defer t.release();
    try std.testing.expectEqual(@as(usize, 2), t.lines.len);
    try std.testing.expectEqual(@as(u32, 9), t.lines[0].width);
    try std.testing.expectEqual(@as(u32, 3), t.lines[0].seg_len);
    try std.testing.expectEqualStrings("red", t.buf[t.segs[1].off .. t.segs[1].off + t.segs[1].len]);
    try std.testing.expect(t.segs[1].style.fg.eql(.{ .idx = 1 }));
    const h = try hexDump(gpa, "AB\x00", 0);
    defer gpa.free(h);
    try std.testing.expect(std.mem.find(u8, h, "00000000") != null);
}
