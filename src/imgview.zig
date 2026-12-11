//! Shows images in the terminal: kitty graphics protocol, sixel, iTerm2
//! inline images, or Unicode half blocks when the terminal supports none of
//! them. Encoding happens in worker threads; results are cached per image,
//! size and protocol.
//!
//! ranger delegates this to w3mimgdisplay, ueberzug or python code that runs
//! in the UI thread; here no external program is involved.
const std = @import("std");
const image = @import("image.zig");
const term = @import("term.zig");
const screen = @import("screen.zig");
const loader = @import("loader.zig");
const sys = @import("sys.zig");
const fm_mod = @import("fm.zig");
const FM = fm_mod.FM;
const Rect = @import("ui.zig").Rect;
const Allocator = std.mem.Allocator;

pub const Protocol = term.GraphicsProtocol;

const Key = struct {
    img_id: u64,
    cols: usize,
    rows: usize,
    proto: Protocol,
    cw: u16,
    ch: u16,
    dither: bool,

    fn eql(a: Key, b: Key) bool {
        return a.img_id == b.img_id and a.cols == b.cols and a.rows == b.rows and a.proto == b.proto and
            a.cw == b.cw and a.ch == b.ch and a.dither == b.dither;
    }
};

const Half = struct { top: [4]u8, bot: [4]u8 };

const Encoded = struct {
    key: Key,
    /// Escape sequence payload (kitty: base64 of the zlib data; sixel: the
    /// complete DCS string; iTerm2: the complete OSC string).
    data: []u8 = &.{},
    /// Half-block cells (row major, `cols` × `rows`).
    cells: []Half = &.{},
    /// Pixel size of the encoded image (kitty).
    pw: u32 = 0,
    ph: u32 = 0,
    rgba: bool = false,
    /// Footprint in cells.
    cols: usize = 0,
    rows: usize = 0,
    failed: bool = false,
    kitty_id: u32 = 0,
    last_used: i64 = 0,

    fn destroy(e: *Encoded, gpa: Allocator) void {
        gpa.free(e.data);
        gpa.free(e.cells);
        gpa.destroy(e);
    }
};

const Shown = struct {
    key: Key,
    x: usize,
    y: usize,
    cols: usize,
    rows: usize,
    kitty_id: u32,
};

pub const Images = struct {
    gpa: Allocator,
    cache: std.ArrayList(*Encoded) = .empty,
    pending: ?*EncodeJob = null,
    shown: ?Shown = null,
    out: std.ArrayList(u8) = .empty,
    next_kitty_id: u32 = 0x7a72_0001,
    tmux: bool = false,

    pub fn init(gpa: Allocator) Images {
        return .{ .gpa = gpa };
    }

    pub fn deinit(im: *Images) void {
        if (im.pending) |p| {
            p.owner = null;
            p.job.cancel();
        }
        for (im.cache.items) |e| e.destroy(im.gpa);
        im.cache.deinit(im.gpa);
        im.out.deinit(im.gpa);
    }

    fn protocolFor(fm: *FM, t: *const term.Terminal) Protocol {
        return switch (fm.cfg.eff.preview_images_method) {
            .kitty => .kitty,
            .sixel => .sixel,
            .iterm2 => .iterm2,
            .halfblock => .halfblock,
            else => t.bestProtocol(),
        };
    }

    fn lookup(im: *Images, key: Key) ?*Encoded {
        for (im.cache.items) |e| {
            if (e.key.eql(key)) {
                e.last_used = sys.monoMs();
                return e;
            }
        }
        return null;
    }

    fn insert(im: *Images, e: *Encoded) void {
        // keep a handful of encoded images
        const max = 8;
        while (im.cache.items.len >= max) {
            var oldest: usize = 0;
            for (im.cache.items, 0..) |c, i| {
                if (c.last_used < im.cache.items[oldest].last_used) oldest = i;
            }
            const o = im.cache.swapRemove(oldest);
            o.destroy(im.gpa);
        }
        e.last_used = sys.monoMs();
        im.cache.append(im.gpa, e) catch e.destroy(im.gpa);
    }

    /// Displays `img` in `r` (top left aligned). Returns false if images can
    /// not be shown, in which case the caller may draw something else.
    pub fn show(im: *Images, fm: *FM, t: *term.Terminal, scr: *screen.Screen, img: *image.Image, path: []const u8, r: Rect) bool {
        _ = path;
        if (r.w == 0 or r.h == 0) return false;
        const proto = protocolFor(fm, t);
        if (proto == .none) return false;
        im.tmux = t.caps.is_tmux;
        var cell = t.cellPixels();
        if (proto == .iterm2 and t.caps.cell_w == 0) {
            cell = .{ @intCast(@max(1, fm.cfg.eff.iterm2_font_width)), @intCast(@max(1, fm.cfg.eff.iterm2_font_height)) };
        }
        const dither = !std.ascii.eqlIgnoreCase(fm.cfg.eff.sixel_dithering, "none");
        const key: Key = .{ .img_id = img.id, .cols = r.w, .rows = r.h, .proto = proto, .cw = cell[0], .ch = cell[1], .dither = dither and proto == .sixel };
        const enc = im.lookup(key) orelse {
            const busy = if (im.pending) |p| p.key.eql(key) else false;
            if (!busy) im.startEncode(fm, img, key);
            // keep the area blank while encoding; hide a previous image
            im.hide(t, scr);
            return true;
        };
        if (enc.failed) {
            im.hide(t, scr);
            return false;
        }
        if (proto == .halfblock) {
            im.hide(t, scr);
            drawHalf(scr, enc, r);
            return true;
        }
        if (im.shown) |s| {
            if (s.key.eql(key) and s.x == r.x and s.y == r.y) return true;
        }
        im.hide(t, scr);
        im.emit(enc, r.x, r.y);
        im.shown = .{ .key = key, .x = r.x, .y = r.y, .cols = enc.cols, .rows = enc.rows, .kitty_id = enc.kitty_id };
        return true;
    }

    /// Removes the displayed image (if any).
    pub fn hide(im: *Images, t: *term.Terminal, scr: *screen.Screen) void {
        _ = t;
        const s = im.shown orelse return;
        switch (s.key.proto) {
            .kitty => im.kittyDelete(s.kitty_id),
            .sixel, .iterm2 => scr.invalidateRect(@intCast(s.x), @intCast(s.y), @intCast(s.cols), @intCast(s.rows)),
            else => {},
        }
        im.shown = null;
    }

    /// The screen was redrawn from scratch (resize, child program, overlay):
    /// whatever was displayed must be shown again.
    pub fn forget(im: *Images) void {
        const s = im.shown orelse return;
        if (s.key.proto == .kitty) im.kittyDelete(s.kitty_id);
        im.shown = null;
    }

    /// Deletes images immediately (before leaving the alternate screen).
    pub fn clearAll(im: *Images, t: *term.Terminal) void {
        im.forget();
        im.flush(t);
    }

    pub fn flush(im: *Images, t: *term.Terminal) void {
        if (im.out.items.len == 0) return;
        t.write(im.out.items);
        im.out.clearRetainingCapacity();
    }

    fn kittyDelete(im: *Images, id: u32) void {
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{id}) catch return;
        im.writeSeq(s);
    }

    /// Appends an escape sequence, wrapped for tmux passthrough if needed.
    fn writeSeq(im: *Images, s: []const u8) void {
        if (!im.tmux) {
            im.out.appendSlice(im.gpa, s) catch {};
            return;
        }
        im.out.appendSlice(im.gpa, "\x1bPtmux;") catch return;
        for (s) |c| {
            if (c == 0x1b) im.out.append(im.gpa, 0x1b) catch return;
            im.out.append(im.gpa, c) catch return;
        }
        im.out.appendSlice(im.gpa, "\x1b\\") catch {};
    }

    fn emit(im: *Images, enc: *Encoded, x: usize, y: usize) void {
        var buf: [96]u8 = undefined;
        const pos = std.fmt.bufPrint(&buf, "\x1b7\x1b[{d};{d}H", .{ y + 1, x + 1 }) catch return;
        im.out.appendSlice(im.gpa, pos) catch return;
        switch (enc.key.proto) {
            .kitty => {
                // transmit and display in chunks of 4096 base64 bytes
                const chunk = 4096;
                var off: usize = 0;
                var first = true;
                var seq: std.ArrayList(u8) = .empty;
                defer seq.deinit(im.gpa);
                while (first or off < enc.data.len) {
                    const end = @min(off + chunk, enc.data.len);
                    const more: u8 = if (end < enc.data.len) 1 else 0;
                    seq.clearRetainingCapacity();
                    if (first) {
                        seq.print(im.gpa, "\x1b_Ga=T,f={d},s={d},v={d},i={d},q=2,C=1,o=z,m={d};", .{
                            @as(u32, if (enc.rgba) 32 else 24), enc.pw, enc.ph, enc.kitty_id, more,
                        }) catch return;
                    } else {
                        seq.print(im.gpa, "\x1b_Gm={d};", .{more}) catch return;
                    }
                    seq.appendSlice(im.gpa, enc.data[off..end]) catch return;
                    seq.appendSlice(im.gpa, "\x1b\\") catch return;
                    im.writeSeq(seq.items);
                    off = end;
                    first = false;
                }
            },
            .sixel, .iterm2 => im.writeSeq(enc.data),
            else => {},
        }
        im.out.appendSlice(im.gpa, "\x1b8") catch {};
    }

    fn startEncode(im: *Images, fm: *FM, img: *image.Image, key: Key) void {
        if (im.pending) |p| {
            p.job.cancel();
            p.owner = null;
            im.pending = null;
        }
        const j = im.gpa.create(EncodeJob) catch return;
        j.* = .{
            .job = .{ .run = EncodeJob.run, .finish = EncodeJob.finish },
            .gpa = im.gpa,
            .owner = im,
            .img = img.retain(),
            .key = key,
        };
        im.pending = j;
        fm.pool.submitFront(&j.job, .high);
    }

    fn onEncoded(im: *Images, j: *EncodeJob) void {
        if (im.pending == j) im.pending = null;
        const e = im.gpa.create(Encoded) catch return;
        e.* = .{
            .key = j.key,
            .data = j.data,
            .cells = j.cells,
            .pw = j.pw,
            .ph = j.ph,
            .rgba = j.rgba,
            .cols = j.cols,
            .rows = j.rows,
            .failed = j.failed or !j.job.ran,
        };
        j.data = &.{};
        j.cells = &.{};
        if (e.key.proto == .kitty) {
            e.kitty_id = im.next_kitty_id;
            im.next_kitty_id +%= 1;
            if (im.next_kitty_id < 0x7a72_0001) im.next_kitty_id = 0x7a72_0001;
        }
        im.insert(e);
    }
};

fn drawHalf(scr: *screen.Screen, enc: *const Encoded, r: Rect) void {
    const rows = @min(enc.rows, r.h);
    const cols = @min(enc.cols, r.w);
    for (0..rows) |y| {
        for (0..cols) |x| {
            const c = enc.cells[y * enc.cols + x];
            const top = c.top[3] >= 128;
            const bot = c.bot[3] >= 128;
            if (!top and !bot) continue;
            var st: screen.Style = .{};
            var cp: u21 = 0x2580; // ▀
            if (top and bot) {
                st.fg = .{ .rgb = c.top[0..3].* };
                st.bg = .{ .rgb = c.bot[0..3].* };
            } else if (top) {
                st.fg = .{ .rgb = c.top[0..3].* };
            } else {
                cp = 0x2584; // ▄
                st.fg = .{ .rgb = c.bot[0..3].* };
            }
            _ = scr.putCp(r.x + x, r.y + y, cp, st);
        }
    }
}

// ---------------------------------------------------------------------------
// Encoding (worker threads)

const EncodeJob = struct {
    job: loader.Job,
    gpa: Allocator,
    owner: ?*Images,
    img: *image.Image,
    key: Key,
    data: []u8 = &.{},
    cells: []Half = &.{},
    pw: u32 = 0,
    ph: u32 = 0,
    rgba: bool = false,
    cols: usize = 0,
    rows: usize = 0,
    failed: bool = false,

    fn run(jb: *loader.Job) void {
        const j: *EncodeJob = @fieldParentPtr("job", jb);
        j.encode() catch {
            j.failed = true;
        };
    }

    fn finish(jb: *loader.Job, ctx: *anyopaque) void {
        _ = ctx;
        const j: *EncodeJob = @fieldParentPtr("job", jb);
        if (j.owner) |o| o.onEncoded(j);
        j.gpa.free(j.data);
        j.gpa.free(j.cells);
        j.img.release();
        j.gpa.destroy(j);
    }

    fn encode(j: *EncodeJob) !void {
        const k = j.key;
        const img = j.img;
        const cw: u32 = k.cw;
        const ch: u32 = k.ch;
        if (k.proto == .halfblock) return j.encodeHalf();
        const box_w: u32 = @intCast(k.cols * cw);
        const box_h: u32 = @intCast(k.rows * ch);
        const sz = image.fitSize(img.w, img.h, box_w, box_h);
        const scaled = if (sz[0] == img.w and sz[1] == img.h) img.retain() else try image.resize(j.gpa, img, sz[0], sz[1]);
        defer scaled.release();
        if (j.job.isCancelled()) return error.Cancelled;
        j.cols = (sz[0] + cw - 1) / cw;
        j.rows = (sz[1] + ch - 1) / ch;
        switch (k.proto) {
            .kitty => try j.encodeKitty(scaled),
            .sixel => j.data = try encodeSixel(j.gpa, scaled, k.dither, &j.job.cancelled),
            .iterm2 => try j.encodeIterm(scaled),
            else => return error.Unsupported,
        }
    }

    fn encodeKitty(j: *EncodeJob, img: *const image.Image) !void {
        const gpa = j.gpa;
        const ch: usize = if (img.has_alpha) 4 else 3;
        const n = @as(usize, img.w) * img.h;
        const raw = try gpa.alloc(u8, n * ch);
        defer gpa.free(raw);
        if (ch == 4) @memcpy(raw, img.pixels) else {
            for (0..n) |i| @memcpy(raw[i * 3 .. i * 3 + 3], img.pixels[i * 4 .. i * 4 + 3]);
        }
        var aw = try std.Io.Writer.Allocating.initCapacity(gpa, raw.len / 2 + 1024);
        defer aw.deinit();
        const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(window);
        {
            var c = try std.compress.flate.Compress.init(&aw.writer, window, .zlib, .fastest);
            try c.writer.writeAll(raw);
            try c.finish();
        }
        const z = aw.written();
        const enc = std.base64.standard.Encoder;
        const out = try gpa.alloc(u8, enc.calcSize(z.len));
        _ = enc.encode(out, z);
        j.data = out;
        j.pw = img.w;
        j.ph = img.h;
        j.rgba = ch == 4;
    }

    fn encodeIterm(j: *EncodeJob, img: *const image.Image) !void {
        const gpa = j.gpa;
        const png = try image.encodePng(gpa, img);
        defer gpa.free(png);
        const enc = std.base64.standard.Encoder;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.print(gpa, "\x1b]1337;File=inline=1;size={d};width={d};height={d};preserveAspectRatio=1:", .{ png.len, j.cols, j.rows });
        const start = out.items.len;
        try out.resize(gpa, start + enc.calcSize(png.len));
        _ = enc.encode(out.items[start..], png);
        try out.append(gpa, 0x07);
        j.data = try out.toOwnedSlice(gpa);
    }

    /// Half blocks: each cell shows two vertically stacked pixels. Unlike
    /// the pixel protocols, small images are enlarged to fill the area.
    fn encodeHalf(j: *EncodeJob) !void {
        const k = j.key;
        const img = j.img;
        const cw: f64 = @floatFromInt(k.cw);
        const chh: f64 = @floatFromInt(k.ch);
        const iw: f64 = @floatFromInt(img.w);
        const ih: f64 = @floatFromInt(img.h);
        const s = @min(@as(f64, @floatFromInt(k.cols)) * cw / iw, @as(f64, @floatFromInt(k.rows)) * chh / ih);
        var nw: u32 = @intFromFloat(@max(1, @round(iw * s / cw)));
        var nh: u32 = @intFromFloat(@max(1, @round(ih * s / (chh / 2))));
        nw = @min(nw, @as(u32, @intCast(k.cols)));
        nh = @min(nh, @as(u32, @intCast(k.rows * 2)));
        const scaled = try image.resize(j.gpa, img, nw, nh);
        defer scaled.release();
        j.cols = nw;
        j.rows = (nh + 1) / 2;
        const cells = try j.gpa.alloc(Half, j.cols * j.rows);
        for (0..j.rows) |y| {
            for (0..j.cols) |x| {
                const t = (2 * y * nw + x) * 4;
                var c: Half = .{ .top = scaled.pixels[t..][0..4].*, .bot = .{ 0, 0, 0, 0 } };
                if (2 * y + 1 < nh) {
                    const b = ((2 * y + 1) * nw + x) * 4;
                    c.bot = scaled.pixels[b..][0..4].*;
                }
                cells[y * j.cols + x] = c;
            }
        }
        j.cells = cells;
    }
};

// ---------------------------------------------------------------------------
// Sixel

/// Median cut palette over a 15-bit color histogram.
const Quantizer = struct {
    counts: []u32,
    sums: [][3]u64,
    bins: []u16,
    palette: [256][3]u8 = undefined,
    n: usize = 0,
    map: []u16,

    const Box = struct { lo: usize, hi: usize, count: u64, score: u64, axis: u2 };

    fn chan(bin: u16, axis: u2) u8 {
        return @intCast(switch (axis) {
            0 => (bin >> 10) & 31,
            1 => (bin >> 5) & 31,
            else => bin & 31,
        });
    }

    fn analyze(q: *const Quantizer, b: *Box) void {
        var mn: [3]u8 = .{ 31, 31, 31 };
        var mx: [3]u8 = .{ 0, 0, 0 };
        var cnt: u64 = 0;
        for (q.bins[b.lo..b.hi]) |bin| {
            inline for (0..3) |a| {
                const v = chan(bin, a);
                mn[a] = @min(mn[a], v);
                mx[a] = @max(mx[a], v);
            }
            cnt += q.counts[bin];
        }
        var axis: u2 = 0;
        var range: u8 = 0;
        inline for (0..3) |a| {
            if (mx[a] - mn[a] > range) {
                range = mx[a] - mn[a];
                axis = a;
            }
        }
        b.count = cnt;
        b.axis = axis;
        b.score = if (b.hi - b.lo < 2) 0 else @as(u64, range) * std.math.sqrt(cnt);
    }

    fn build(q: *Quantizer, gpa: Allocator, max_colors: usize) !void {
        var boxes: std.ArrayList(Box) = .empty;
        defer boxes.deinit(gpa);
        if (q.bins.len == 0) return;
        var first: Box = .{ .lo = 0, .hi = q.bins.len, .count = 0, .score = 0, .axis = 0 };
        q.analyze(&first);
        try boxes.append(gpa, first);
        while (boxes.items.len < max_colors) {
            var bi: ?usize = null;
            for (boxes.items, 0..) |b, i| {
                if (b.score > 0 and (bi == null or b.score > boxes.items[bi.?].score)) bi = i;
            }
            const i = bi orelse break;
            const b = boxes.items[i];
            const axis = b.axis;
            const Ctx = struct {
                axis: u2,
                fn lt(c: @This(), x: u16, y: u16) bool {
                    return chan(x, c.axis) < chan(y, c.axis);
                }
            };
            std.mem.sort(u16, q.bins[b.lo..b.hi], Ctx{ .axis = axis }, Ctx.lt);
            // split at the median count
            var acc: u64 = 0;
            var mid = b.lo + 1;
            for (q.bins[b.lo..b.hi], b.lo..) |bin, k| {
                acc += q.counts[bin];
                if (acc * 2 >= b.count) {
                    mid = @max(b.lo + 1, @min(k + 1, b.hi - 1));
                    break;
                }
            }
            var lo: Box = .{ .lo = b.lo, .hi = mid, .count = 0, .score = 0, .axis = 0 };
            var hi: Box = .{ .lo = mid, .hi = b.hi, .count = 0, .score = 0, .axis = 0 };
            q.analyze(&lo);
            q.analyze(&hi);
            boxes.items[i] = lo;
            try boxes.append(gpa, hi);
        }
        for (boxes.items, 0..) |b, i| {
            var s: [3]u64 = .{ 0, 0, 0 };
            var cnt: u64 = 0;
            for (q.bins[b.lo..b.hi]) |bin| {
                for (0..3) |a| s[a] += q.sums[bin][a];
                cnt += q.counts[bin];
            }
            for (0..3) |a| q.palette[i][a] = @intCast(if (cnt > 0) s[a] / cnt else 0);
        }
        q.n = boxes.items.len;
    }

    fn nearest(q: *Quantizer, r: u8, g: u8, b: u8) u8 {
        const bin: u16 = (@as(u16, r >> 3) << 10) | (@as(u16, g >> 3) << 5) | (b >> 3);
        if (q.map[bin] != 0xFFFF) return @intCast(q.map[bin]);
        var best: usize = 0;
        var bd: u32 = std.math.maxInt(u32);
        const cr: i32 = (@as(i32, r >> 3) << 3) + 4;
        const cg: i32 = (@as(i32, g >> 3) << 3) + 4;
        const cb: i32 = (@as(i32, b >> 3) << 3) + 4;
        for (q.palette[0..q.n], 0..) |p, i| {
            const dr = cr - p[0];
            const dg = cg - p[1];
            const db = cb - p[2];
            const d: u32 = @intCast(dr * dr * 2 + dg * dg * 4 + db * db * 3);
            if (d < bd) {
                bd = d;
                best = i;
            }
        }
        q.map[bin] = @intCast(best);
        return @intCast(best);
    }
};

pub fn encodeSixel(gpa: Allocator, img: *const image.Image, dither: bool, cancel: *const std.atomic.Value(bool)) ![]u8 {
    const w: usize = img.w;
    const h: usize = img.h;
    const transparent: u8 = 255;
    var q: Quantizer = .{
        .counts = try gpa.alloc(u32, 32768),
        .sums = try gpa.alloc([3]u64, 32768),
        .bins = &.{},
        .map = try gpa.alloc(u16, 32768),
    };
    defer {
        gpa.free(q.counts);
        gpa.free(q.sums);
        gpa.free(q.bins);
        gpa.free(q.map);
    }
    @memset(q.counts, 0);
    @memset(q.sums, .{ 0, 0, 0 });
    @memset(q.map, 0xFFFF);
    var i: usize = 0;
    while (i < img.pixels.len) : (i += 4) {
        const p = img.pixels[i..][0..4];
        if (p[3] < 128) continue;
        const bin: u16 = (@as(u16, p[0] >> 3) << 10) | (@as(u16, p[1] >> 3) << 5) | (p[2] >> 3);
        q.counts[bin] += 1;
        q.sums[bin][0] += p[0];
        q.sums[bin][1] += p[1];
        q.sums[bin][2] += p[2];
    }
    var nbins: usize = 0;
    for (q.counts) |c| {
        if (c > 0) nbins += 1;
    }
    q.bins = try gpa.alloc(u16, nbins);
    nbins = 0;
    for (q.counts, 0..) |c, b| {
        if (c > 0) {
            q.bins[nbins] = @intCast(b);
            nbins += 1;
        }
    }
    try q.build(gpa, 255);
    if (cancel.load(.monotonic)) return error.Cancelled;

    // map pixels to palette indices (Floyd-Steinberg when dithering)
    const idx = try gpa.alloc(u8, w * h);
    defer gpa.free(idx);
    if (dither and q.n > 1) {
        var err_cur = try gpa.alloc([3]i16, w + 2);
        defer gpa.free(err_cur);
        var err_next = try gpa.alloc([3]i16, w + 2);
        defer gpa.free(err_next);
        @memset(err_cur, .{ 0, 0, 0 });
        @memset(err_next, .{ 0, 0, 0 });
        for (0..h) |y| {
            for (0..w) |x| {
                const p = img.pixels[(y * w + x) * 4 ..][0..4];
                if (p[3] < 128) {
                    idx[y * w + x] = transparent;
                    continue;
                }
                var v: [3]i32 = undefined;
                for (0..3) |c| v[c] = std.math.clamp(@as(i32, p[c]) + @divTrunc(@as(i32, err_cur[x + 1][c]), 16), 0, 255);
                const ci = q.nearest(@intCast(v[0]), @intCast(v[1]), @intCast(v[2]));
                idx[y * w + x] = ci;
                for (0..3) |c| {
                    const e: i32 = v[c] - q.palette[ci][c];
                    err_cur[x + 2][c] = @intCast(std.math.clamp(@as(i32, err_cur[x + 2][c]) + e * 7, -32000, 32000));
                    err_next[x][c] = @intCast(std.math.clamp(@as(i32, err_next[x][c]) + e * 3, -32000, 32000));
                    err_next[x + 1][c] = @intCast(std.math.clamp(@as(i32, err_next[x + 1][c]) + e * 5, -32000, 32000));
                    err_next[x + 2][c] = @intCast(std.math.clamp(@as(i32, err_next[x + 2][c]) + e, -32000, 32000));
                }
            }
            std.mem.swap([][3]i16, &err_cur, &err_next);
            @memset(err_next, .{ 0, 0, 0 });
            if (cancel.load(.monotonic)) return error.Cancelled;
        }
    } else {
        for (0..w * h) |k| {
            const p = img.pixels[k * 4 ..][0..4];
            idx[k] = if (p[3] < 128) transparent else q.nearest(p[0], p[1], p[2]);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "\x1bP0;1;0q\"1;1;{d};{d}", .{ w, h });
    for (q.palette[0..q.n], 0..) |p, k| {
        try out.print(gpa, "#{d};2;{d};{d};{d}", .{ k, @as(u32, p[0]) * 100 / 255, @as(u32, p[1]) * 100 / 255, @as(u32, p[2]) * 100 / 255 });
    }
    const rows = try gpa.alloc(u8, 256 * w);
    defer gpa.free(rows);
    @memset(rows, 0);
    var used: [256]bool = @splat(false);
    var used_list: [256]u8 = undefined;
    var band: usize = 0;
    while (band * 6 < h) : (band += 1) {
        var n_used: usize = 0;
        for (0..6) |dy| {
            const y = band * 6 + dy;
            if (y >= h) break;
            for (0..w) |x| {
                const c = idx[y * w + x];
                if (c == transparent) continue;
                rows[@as(usize, c) * w + x] |= @as(u8, 1) << @intCast(dy);
                if (!used[c]) {
                    used[c] = true;
                    used_list[n_used] = c;
                    n_used += 1;
                }
            }
        }
        for (used_list[0..n_used], 0..) |c, k| {
            if (k > 0) try out.append(gpa, '$');
            try out.print(gpa, "#{d}", .{c});
            const row = rows[@as(usize, c) * w ..][0..w];
            // trailing empty columns need not be sent
            var end = w;
            while (end > 0 and row[end - 1] == 0) end -= 1;
            var x: usize = 0;
            while (x < end) {
                const v = row[x];
                var run: usize = 1;
                while (x + run < end and row[x + run] == v) run += 1;
                const chr: u8 = 63 + v;
                if (run >= 4) {
                    try out.print(gpa, "!{d}{c}", .{ run, chr });
                } else try out.appendNTimes(gpa, chr, run);
                x += run;
            }
            @memset(row, 0);
            used[c] = false;
        }
        try out.append(gpa, '-');
        if (cancel.load(.monotonic)) return error.Cancelled;
    }
    try out.appendSlice(gpa, "\x1b\\");
    return out.toOwnedSlice(gpa);
}

test "sixel encoding" {
    const gpa = std.testing.allocator;
    const img = try image.Image.create(gpa, 4, 7);
    defer img.release();
    for (0..28) |k| {
        img.pixels[k * 4 ..][0..4].* = if (k % 2 == 0) .{ 255, 0, 0, 255 } else .{ 0, 0, 255, 255 };
    }
    var cancel = std.atomic.Value(bool).init(false);
    const s = try encodeSixel(gpa, img, true, &cancel);
    defer gpa.free(s);
    try std.testing.expect(std.mem.startsWith(u8, s, "\x1bP0;1;0q\"1;1;4;7"));
    try std.testing.expect(std.mem.endsWith(u8, s, "-\x1b\\"));
    try std.testing.expect(std.mem.find(u8, s, ";2;100;0;0") != null);
}
