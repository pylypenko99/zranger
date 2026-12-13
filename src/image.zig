//! Native image decoding (no external programs or libraries).
//!
//! Supported: PNG (all color types, bit depths and interlacing), JPEG
//! (baseline and progressive, any sampling factors, gray/YCbCr/CMYK/YCCK,
//! EXIF orientation), GIF (first frame), BMP, ICO/CUR, PNM/PAM, QOI and
//! farbfeld. Decoded images are RGBA8 and downscaled to a size that is useful
//! for previews; JPEGs are decoded at reduced scale directly.
const std = @import("std");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const max_dim: u32 = 2048;
const max_pixels: u64 = 48 << 20;

var next_id = std.atomic.Value(u64).init(1);

/// Reference counted RGBA image.
pub const Image = struct {
    gpa: Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    /// Unique per decoded image (cache key for encoded output).
    id: u64,
    w: u32,
    h: u32,
    pixels: []u8,
    has_alpha: bool = false,

    pub fn create(gpa: Allocator, w: u32, h: u32) !*Image {
        if (w == 0 or h == 0) return error.Invalid;
        if (@as(u64, w) * h > max_pixels) return error.TooLarge;
        const img = try gpa.create(Image);
        errdefer gpa.destroy(img);
        img.* = .{
            .gpa = gpa,
            .id = next_id.fetchAdd(1, .monotonic),
            .w = w,
            .h = h,
            .pixels = try gpa.alloc(u8, @as(usize, w) * h * 4),
        };
        return img;
    }

    pub fn retain(img: *Image) *Image {
        _ = img.refs.fetchAdd(1, .monotonic);
        return img;
    }

    pub fn release(img: *Image) void {
        if (img.refs.fetchSub(1, .acq_rel) != 1) return;
        img.gpa.free(img.pixels);
        img.gpa.destroy(img);
    }

    fn destroy(img: *Image) void {
        img.gpa.free(img.pixels);
        img.gpa.destroy(img);
    }

    fn detectAlpha(img: *Image) void {
        var i: usize = 3;
        while (i < img.pixels.len) : (i += 4) {
            if (img.pixels[i] != 255) {
                img.has_alpha = true;
                return;
            }
        }
        img.has_alpha = false;
    }
};

pub const Format = enum { png, jpeg, gif, bmp, ico, pnm, qoi, farbfeld };

pub fn detect(head: []const u8) ?Format {
    if (std.mem.startsWith(u8, head, "\x89PNG\r\n\x1a\n")) return .png;
    if (head.len >= 3 and head[0] == 0xFF and head[1] == 0xD8 and head[2] == 0xFF) return .jpeg;
    if (std.mem.startsWith(u8, head, "GIF87a") or std.mem.startsWith(u8, head, "GIF89a")) return .gif;
    if (std.mem.startsWith(u8, head, "BM") and head.len >= 26) {
        const dib = rd32le(head[14..]);
        switch (dib) {
            12, 40, 52, 56, 64, 108, 124 => return .bmp,
            else => {},
        }
    }
    if (head.len >= 22 and head[0] == 0 and head[1] == 0 and (head[2] == 1 or head[2] == 2) and head[3] == 0) {
        const n = rd16le(head[4..]);
        const planes = rd16le(head[10..]);
        const bpp = rd16le(head[12..]);
        const off = rd32le(head[18..]);
        if (n > 0 and n <= 64 and head[9] == 0 and planes <= 1 and bpp <= 32 and off >= 6 + 16 * @as(u32, n)) return .ico;
    }
    if (std.mem.startsWith(u8, head, "qoif") and head.len >= 14) return .qoi;
    if (std.mem.startsWith(u8, head, "farbfeld") and head.len >= 16) return .farbfeld;
    if (head.len >= 4 and head[0] == 'P' and head[1] >= '1' and head[1] <= '7' and std.ascii.isWhitespace(head[2])) {
        var i: usize = 3;
        while (i < head.len and std.ascii.isWhitespace(head[i])) i += 1;
        if (i < head.len and (std.ascii.isDigit(head[i]) or head[i] == '#' or (head[1] == '7' and std.ascii.isUpper(head[i])))) return .pnm;
    }
    return null;
}

pub fn isSupported(head: []const u8) bool {
    return detect(head) != null;
}

/// Decodes the image in `fd` (positioned after `head`, which holds the first
/// bytes of the file).
pub fn decodeFile(gpa: Allocator, fd: sys.fd_t, size: u64, head: []const u8) !*Image {
    if (size > 512 << 20) return error.TooLarge;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    try data.ensureTotalCapacity(gpa, @intCast(@max(size, head.len)));
    data.appendSliceAssumeCapacity(head);
    var buf: [65536]u8 = undefined;
    while (data.items.len < 512 << 20) {
        const n = try sys.read(fd, &buf);
        if (n == 0) break;
        try data.appendSlice(gpa, buf[0..n]);
    }
    return decode(gpa, data.items);
}

pub fn decodePath(gpa: Allocator, path: []const u8) !*Image {
    const fd = try sys.openRead(path);
    defer sys.close(fd);
    const st = try sys.fstat(fd);
    return decodeFile(gpa, fd, st.size, &.{});
}

/// Decodes `data` and downscales the result to at most `max_dim` pixels.
pub fn decode(gpa: Allocator, data: []const u8) !*Image {
    const fmt = detect(data) orelse return error.Unsupported;
    const img = switch (fmt) {
        .png => try decodePng(gpa, data),
        .jpeg => try decodeJpeg(gpa, data, max_dim),
        .gif => try decodeGif(gpa, data),
        .bmp => try decodeBmp(gpa, data, false),
        .ico => try decodeIco(gpa, data),
        .pnm => try decodePnm(gpa, data),
        .qoi => try decodeQoi(gpa, data),
        .farbfeld => try decodeFarbfeld(gpa, data),
    };
    if (img.w > max_dim or img.h > max_dim) {
        const sz = fitSize(img.w, img.h, max_dim, max_dim);
        const small = resize(gpa, img, sz[0], sz[1]) catch |e| {
            img.release();
            return e;
        };
        img.release();
        return small;
    }
    return img;
}

/// Largest size with the aspect ratio of w×h that fits in mw×mh (never
/// larger than the original).
pub fn fitSize(w: u32, h: u32, mw: u32, mh: u32) [2]u32 {
    if (w <= mw and h <= mh) return .{ w, h };
    const sx = @as(f64, @floatFromInt(mw)) / @as(f64, @floatFromInt(w));
    const sy = @as(f64, @floatFromInt(mh)) / @as(f64, @floatFromInt(h));
    const s = @min(sx, sy);
    const nw: u32 = @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(w)) * s)));
    const nh: u32 = @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(h)) * s)));
    return .{ @min(nw, mw), @min(nh, mh) };
}

/// Area-averaging resize (alpha weighted); nearest neighbour when enlarging.
pub fn resize(gpa: Allocator, src: *const Image, nw: u32, nh: u32) !*Image {
    const dst = try Image.create(gpa, nw, nh);
    errdefer dst.release();
    dst.has_alpha = src.has_alpha;
    const sw: usize = src.w;
    const sh: usize = src.h;
    const xs = try gpa.alloc(u32, @as(usize, nw) + 1);
    defer gpa.free(xs);
    for (xs, 0..) |*x, i| x.* = @intCast(i * sw / nw);
    var oy: usize = 0;
    while (oy < nh) : (oy += 1) {
        const y0 = oy * sh / nh;
        const y1 = @max(y0 + 1, (oy + 1) * sh / nh);
        var ox: usize = 0;
        while (ox < nw) : (ox += 1) {
            const x0: usize = xs[ox];
            const x1: usize = @max(x0 + 1, xs[ox + 1]);
            var r: u64 = 0;
            var g: u64 = 0;
            var b: u64 = 0;
            var a: u64 = 0;
            var y = y0;
            while (y < y1) : (y += 1) {
                const row = src.pixels[(y * sw + x0) * 4 .. (y * sw + x1) * 4];
                var i: usize = 0;
                while (i < row.len) : (i += 4) {
                    const pa: u64 = row[i + 3];
                    r += @as(u64, row[i]) * pa;
                    g += @as(u64, row[i + 1]) * pa;
                    b += @as(u64, row[i + 2]) * pa;
                    a += pa;
                }
            }
            const n: u64 = (y1 - y0) * (x1 - x0);
            const o = (oy * nw + ox) * 4;
            if (a > 0) {
                dst.pixels[o] = @intCast(@min(255, (r + a / 2) / a));
                dst.pixels[o + 1] = @intCast(@min(255, (g + a / 2) / a));
                dst.pixels[o + 2] = @intCast(@min(255, (b + a / 2) / a));
            } else {
                dst.pixels[o] = 0;
                dst.pixels[o + 1] = 0;
                dst.pixels[o + 2] = 0;
            }
            dst.pixels[o + 3] = @intCast((a + n / 2) / n);
        }
    }
    return dst;
}

// ---------------------------------------------------------------------------
// PNG

fn rd32be(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

fn rd16be(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .big);
}

fn rd32le(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}

fn rd16le(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i16 = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn unfilter(cur: []u8, prev: ?[]const u8, ftype: u8, bpp: usize) !void {
    switch (ftype) {
        0 => {},
        1 => {
            var i = bpp;
            while (i < cur.len) : (i += 1) cur[i] +%= cur[i - bpp];
        },
        2 => if (prev) |p| {
            for (cur, p) |*c, u| c.* +%= u;
        },
        3 => {
            for (cur, 0..) |*c, i| {
                const left: u16 = if (i >= bpp) cur[i - bpp] else 0;
                const up: u16 = if (prev) |p| p[i] else 0;
                c.* +%= @intCast((left + up) / 2);
            }
        },
        4 => {
            for (cur, 0..) |*c, i| {
                const left: u8 = if (i >= bpp) cur[i - bpp] else 0;
                const up: u8 = if (prev) |p| p[i] else 0;
                const ul: u8 = if (i >= bpp) (if (prev) |p| p[i - bpp] else 0) else 0;
                c.* +%= paeth(left, up, ul);
            }
        },
        else => return error.Invalid,
    }
}

const PngInfo = struct {
    w: u32,
    h: u32,
    depth: u8,
    ctype: u8,
    channels: usize,
    palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 }),
    trns_gray: ?u16 = null,
    trns_rgb: ?[3]u16 = null,
};

fn pngSample(row: []const u8, x: usize, depth: u8, ch: usize, c: usize) u16 {
    switch (depth) {
        8 => return row[x * ch + c],
        16 => return rd16be(row[(x * ch + c) * 2 ..]),
        else => {
            // sub-byte depths only occur with one channel
            const per: usize = 8 / @as(usize, depth);
            const byte = row[x / per];
            const shift: u3 = @intCast(8 - depth - (x % per) * depth);
            const mask: u8 = @intCast((@as(u16, 1) << @intCast(depth)) - 1);
            return (byte >> shift) & mask;
        },
    }
}

fn pngPixel(info: *const PngInfo, row: []const u8, x: usize, out: []u8) void {
    const d = info.depth;
    const ch = info.channels;
    const to8 = struct {
        fn f(v: u16, depth: u8) u8 {
            return switch (depth) {
                16 => @intCast(v >> 8),
                8 => @intCast(v),
                else => @intCast(@as(u32, v) * 255 / ((@as(u32, 1) << @intCast(depth)) - 1)),
            };
        }
    }.f;
    switch (info.ctype) {
        0 => {
            const v = pngSample(row, x, d, ch, 0);
            const g = to8(v, d);
            out[0] = g;
            out[1] = g;
            out[2] = g;
            out[3] = if (info.trns_gray != null and info.trns_gray.? == v) 0 else 255;
        },
        2 => {
            const r = pngSample(row, x, d, ch, 0);
            const g = pngSample(row, x, d, ch, 1);
            const b = pngSample(row, x, d, ch, 2);
            out[0] = to8(r, d);
            out[1] = to8(g, d);
            out[2] = to8(b, d);
            out[3] = if (info.trns_rgb) |t| (if (t[0] == r and t[1] == g and t[2] == b) 0 else 255) else 255;
        },
        3 => {
            const idx = pngSample(row, x, d, ch, 0);
            const p = info.palette[@min(idx, 255)];
            @memcpy(out[0..4], &p);
        },
        4 => {
            const g = to8(pngSample(row, x, d, ch, 0), d);
            out[0] = g;
            out[1] = g;
            out[2] = g;
            out[3] = to8(pngSample(row, x, d, ch, 1), d);
        },
        6 => {
            out[0] = to8(pngSample(row, x, d, ch, 0), d);
            out[1] = to8(pngSample(row, x, d, ch, 1), d);
            out[2] = to8(pngSample(row, x, d, ch, 2), d);
            out[3] = to8(pngSample(row, x, d, ch, 3), d);
        },
        else => unreachable,
    }
}

pub fn decodePng(gpa: Allocator, data: []const u8) !*Image {
    if (data.len < 8 + 25) return error.Invalid;
    var pos: usize = 8;
    var info: PngInfo = undefined;
    var have_hdr = false;
    var interlace: u8 = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    while (pos + 8 <= data.len) {
        const len = rd32be(data[pos..]);
        const ctype = data[pos + 4 .. pos + 8];
        pos += 8;
        if (pos + len > data.len) {
            // truncated file: use what is there
            if (std.mem.eql(u8, ctype, "IDAT")) try idat.appendSlice(gpa, data[pos..]);
            break;
        }
        const body = data[pos .. pos + len];
        pos += len + 4;
        if (std.mem.eql(u8, ctype, "IHDR")) {
            if (len < 13) return error.Invalid;
            info = .{
                .w = rd32be(body),
                .h = rd32be(body[4..]),
                .depth = body[8],
                .ctype = body[9],
                .channels = switch (body[9]) {
                    0 => 1,
                    2 => 3,
                    3 => 1,
                    4 => 2,
                    6 => 4,
                    else => return error.Invalid,
                },
            };
            interlace = body[12];
            switch (info.depth) {
                1, 2, 4 => if (info.ctype != 0 and info.ctype != 3) return error.Invalid,
                8 => {},
                16 => if (info.ctype == 3) return error.Invalid,
                else => return error.Invalid,
            }
            have_hdr = true;
        } else if (std.mem.eql(u8, ctype, "PLTE")) {
            if (!have_hdr) return error.Invalid;
            var i: usize = 0;
            while (i < 256 and i * 3 + 2 < body.len) : (i += 1) {
                info.palette[i] = .{ body[i * 3], body[i * 3 + 1], body[i * 3 + 2], 255 };
            }
        } else if (std.mem.eql(u8, ctype, "tRNS")) {
            if (!have_hdr) return error.Invalid;
            switch (info.ctype) {
                3 => for (body, 0..) |a, i| {
                    if (i < 256) info.palette[i][3] = a;
                },
                0 => if (body.len >= 2) {
                    info.trns_gray = rd16be(body);
                },
                2 => if (body.len >= 6) {
                    info.trns_rgb = .{ rd16be(body), rd16be(body[2..]), rd16be(body[4..]) };
                },
                else => {},
            }
        } else if (std.mem.eql(u8, ctype, "IDAT")) {
            try idat.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, ctype, "IEND")) break;
    }
    if (!have_hdr or idat.items.len == 0) return error.Invalid;
    const img = try Image.create(gpa, info.w, info.h);
    errdefer img.release();
    const bits_pp: usize = info.channels * info.depth;
    const bpp: usize = @max(1, bits_pp / 8);

    // Size of the decompressed stream.
    const Pass = struct { x0: u32, y0: u32, dx: u32, dy: u32 };
    const passes_adam7 = [7]Pass{
        .{ .x0 = 0, .y0 = 0, .dx = 8, .dy = 8 }, .{ .x0 = 4, .y0 = 0, .dx = 8, .dy = 8 },
        .{ .x0 = 0, .y0 = 4, .dx = 4, .dy = 8 }, .{ .x0 = 2, .y0 = 0, .dx = 4, .dy = 4 },
        .{ .x0 = 0, .y0 = 2, .dx = 2, .dy = 4 }, .{ .x0 = 1, .y0 = 0, .dx = 2, .dy = 2 },
        .{ .x0 = 0, .y0 = 1, .dx = 1, .dy = 2 },
    };
    const passes_none = [1]Pass{.{ .x0 = 0, .y0 = 0, .dx = 1, .dy = 1 }};
    const passes: []const Pass = if (interlace == 1) &passes_adam7 else &passes_none;
    var total: usize = 0;
    for (passes) |p| {
        if (p.x0 >= info.w or p.y0 >= info.h) continue;
        const pw: usize = (info.w - p.x0 + p.dx - 1) / p.dx;
        const ph: usize = (info.h - p.y0 + p.dy - 1) / p.dy;
        total += ph * (1 + (pw * bits_pp + 7) / 8);
    }
    const raw = try gpa.alloc(u8, total);
    defer gpa.free(raw);
    @memset(raw, 0);
    {
        var in: std.Io.Reader = .fixed(idat.items);
        // the decompressor keeps its history window in this buffer
        const window = try gpa.alloc(u8, flate.max_window_len);
        defer gpa.free(window);
        var dec: flate.Decompress = .init(&in, .zlib, window);
        // A truncated stream leaves the rest of the image transparent black.
        dec.reader.readSliceAll(raw) catch {};
    }
    // Unfilter and convert.
    var off: usize = 0;
    for (passes) |p| {
        if (p.x0 >= info.w or p.y0 >= info.h) continue;
        const pw: usize = (info.w - p.x0 + p.dx - 1) / p.dx;
        const ph: usize = (info.h - p.y0 + p.dy - 1) / p.dy;
        const stride = (pw * bits_pp + 7) / 8;
        var prev: ?[]const u8 = null;
        var y: usize = 0;
        while (y < ph) : (y += 1) {
            const ft = raw[off];
            const row = raw[off + 1 .. off + 1 + stride];
            off += 1 + stride;
            unfilter(row, prev, ft, bpp) catch {};
            prev = row;
            const oy = p.y0 + y * p.dy;
            var x: usize = 0;
            while (x < pw) : (x += 1) {
                const ox = p.x0 + x * p.dx;
                const o = (oy * info.w + ox) * 4;
                pngPixel(&info, row, x, img.pixels[o .. o + 4]);
            }
        }
    }
    img.detectAlpha();
    return img;
}

/// Encodes an RGBA image as PNG (used for the iTerm2 protocol).
pub fn encodePng(gpa: Allocator, img: *const Image) ![]u8 {
    const w: usize = img.w;
    const h: usize = img.h;
    const ch: usize = if (img.has_alpha) 4 else 3;
    const stride = w * ch;
    // filtered scanlines
    const raw = try gpa.alloc(u8, h * (stride + 1));
    defer gpa.free(raw);
    const cand = try gpa.alloc(u8, stride * 5);
    defer gpa.free(cand);
    const line = try gpa.alloc(u8, stride);
    defer gpa.free(line);
    const prevline = try gpa.alloc(u8, stride);
    defer gpa.free(prevline);
    @memset(prevline, 0);
    var y: usize = 0;
    while (y < h) : (y += 1) {
        for (0..w) |x| {
            const s = img.pixels[(y * w + x) * 4 ..];
            @memcpy(line[x * ch .. x * ch + ch], s[0..ch]);
        }
        // try all filters, keep the one with the smallest sum of abs values
        var best: usize = 0;
        var best_sum: u64 = std.math.maxInt(u64);
        for (0..5) |f| {
            const out = cand[f * stride .. (f + 1) * stride];
            var sum: u64 = 0;
            for (0..stride) |i| {
                const a: u8 = if (i >= ch) line[i - ch] else 0;
                const b: u8 = if (y > 0) prevline[i] else 0;
                const c: u8 = if (i >= ch and y > 0) prevline[i - ch] else 0;
                const v: u8 = switch (f) {
                    0 => line[i],
                    1 => line[i] -% a,
                    2 => line[i] -% b,
                    3 => line[i] -% @as(u8, @intCast((@as(u16, a) + b) / 2)),
                    else => line[i] -% paeth(a, b, c),
                };
                out[i] = v;
                sum += @abs(@as(i8, @bitCast(v)));
            }
            if (sum < best_sum) {
                best_sum = sum;
                best = f;
            }
        }
        raw[y * (stride + 1)] = @intCast(best);
        @memcpy(raw[y * (stride + 1) + 1 .. (y + 1) * (stride + 1)], cand[best * stride .. (best + 1) * stride]);
        @memcpy(prevline, line);
    }
    var aw = try std.Io.Writer.Allocating.initCapacity(gpa, raw.len / 2 + 1024);
    defer aw.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    {
        var c = try flate.Compress.init(&aw.writer, window, .zlib, .level_4);
        try c.writer.writeAll(raw);
        try c.finish();
    }
    const z = aw.written();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var hdr: [13]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], img.w, .big);
    std.mem.writeInt(u32, hdr[4..8], img.h, .big);
    hdr[8] = 8;
    hdr[9] = if (img.has_alpha) 6 else 2;
    hdr[10] = 0;
    hdr[11] = 0;
    hdr[12] = 0;
    try pngChunk(gpa, &out, "IHDR", &hdr);
    try pngChunk(gpa, &out, "IDAT", z);
    try pngChunk(gpa, &out, "IEND", "");
    return out.toOwnedSlice(gpa);
}

fn pngChunk(gpa: Allocator, out: *std.ArrayList(u8), ctype: *const [4]u8, body: []const u8) !void {
    var lb: [4]u8 = undefined;
    std.mem.writeInt(u32, &lb, @intCast(body.len), .big);
    try out.appendSlice(gpa, &lb);
    try out.appendSlice(gpa, ctype);
    try out.appendSlice(gpa, body);
    var crc = std.hash.Crc32.init();
    crc.update(ctype);
    crc.update(body);
    std.mem.writeInt(u32, &lb, crc.final(), .big);
    try out.appendSlice(gpa, &lb);
}

// ---------------------------------------------------------------------------
// JPEG

const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

const Huff = struct {
    fast: [512]u16 = @splat(0xFFFF),
    maxcode: [18]i32 = @splat(-1),
    valptr: [17]i32 = @splat(0),
    mincode: [17]i32 = @splat(0),
    vals: [256]u8 = @splat(0),
    defined: bool = false,

    fn build(h: *Huff, counts: []const u8, symbols: []const u8) !void {
        h.* = .{};
        var code: i32 = 0;
        var k: usize = 0;
        for (1..17) |len| {
            const n = counts[len - 1];
            h.valptr[len] = @intCast(k);
            h.mincode[len] = code;
            for (0..n) |_| {
                if (k >= symbols.len or k >= 256) return error.Invalid;
                h.vals[k] = symbols[k];
                if (len <= 9) {
                    const shift: u4 = @intCast(9 - len);
                    const base: usize = @as(usize, @intCast(code)) << shift;
                    const cnt: usize = @as(usize, 1) << shift;
                    if (base + cnt > 512) return error.Invalid;
                    for (base..base + cnt) |f| h.fast[f] = @intCast((len << 8) | symbols[k]);
                }
                code += 1;
                k += 1;
            }
            h.maxcode[len] = if (n > 0) code - 1 else -1;
            code <<= 1;
        }
        h.defined = true;
    }
};

const Comp = struct {
    id: u8 = 0,
    h: u8 = 1,
    v: u8 = 1,
    tq: u8 = 0,
    td: u8 = 0,
    ta: u8 = 0,
    /// Blocks per line/column in the padded MCU grid.
    bw: usize = 0,
    bh: usize = 0,
    /// Blocks actually covering the component (non-interleaved scans).
    cbw: usize = 0,
    cbh: usize = 0,
    coeffs: []i16 = &.{},
    plane: []u8 = &.{},
    pw: usize = 0,
    dc_pred: i32 = 0,
};

const Jpeg = struct {
    gpa: Allocator,
    data: []const u8,
    pos: usize = 0,
    qt: [4][64]u16 = @splat(@splat(1)),
    dc: [4]Huff = @splat(.{}),
    ac: [4]Huff = @splat(.{}),
    comps: [4]Comp = @splat(.{}),
    ncomp: usize = 0,
    width: usize = 0,
    height: usize = 0,
    hmax: u8 = 1,
    vmax: u8 = 1,
    mcux: usize = 0,
    mcuy: usize = 0,
    progressive: bool = false,
    restart_interval: u16 = 0,
    adobe: ?u8 = null,
    orientation: u8 = 1,
    scale: usize = 1,
    // bit reader
    bits: u32 = 0,
    nbits: u32 = 0,
    marker_hit: bool = false,
    eobrun: u32 = 0,

    fn deinit(j: *Jpeg) void {
        for (j.comps[0..j.ncomp]) |*c| {
            j.gpa.free(c.coeffs);
            j.gpa.free(c.plane);
        }
    }

    fn byte(j: *Jpeg) !u8 {
        if (j.pos >= j.data.len) return error.Invalid;
        const b = j.data[j.pos];
        j.pos += 1;
        return b;
    }

    fn u16be(j: *Jpeg) !u16 {
        if (j.pos + 2 > j.data.len) return error.Invalid;
        const v = rd16be(j.data[j.pos..]);
        j.pos += 2;
        return v;
    }

    fn nextByte(j: *Jpeg) u8 {
        if (j.marker_hit or j.pos >= j.data.len) {
            j.marker_hit = true;
            return 0;
        }
        const b = j.data[j.pos];
        if (b == 0xFF) {
            const n = if (j.pos + 1 < j.data.len) j.data[j.pos + 1] else 0xD9;
            if (n == 0) {
                j.pos += 2;
                return 0xFF;
            }
            j.marker_hit = true;
            return 0;
        }
        j.pos += 1;
        return b;
    }

    fn fill(j: *Jpeg) void {
        while (j.nbits <= 24) {
            j.bits |= @as(u32, j.nextByte()) << @intCast(24 - j.nbits);
            j.nbits += 8;
        }
    }

    fn getBits(j: *Jpeg, n: u5) u32 {
        if (n == 0) return 0;
        if (j.nbits < n) j.fill();
        const v = j.bits >> @intCast(32 - @as(u32, n));
        j.bits <<= n;
        j.nbits -= n;
        return v;
    }

    fn getBit(j: *Jpeg) bool {
        return j.getBits(1) != 0;
    }

    fn extend(v: u32, n: u5) i32 {
        if (n == 0) return 0;
        const vi: i32 = @intCast(v);
        if (v < (@as(u32, 1) << (n - 1))) return vi - (@as(i32, 1) << n) + 1;
        return vi;
    }

    fn decodeHuff(j: *Jpeg, h: *const Huff) !u8 {
        if (j.nbits < 16) j.fill();
        const f = h.fast[j.bits >> 23];
        if (f != 0xFFFF) {
            const len: u5 = @intCast(f >> 8);
            j.bits <<= len;
            j.nbits -= len;
            return @intCast(f & 0xFF);
        }
        var len: u5 = 10;
        while (len <= 16) : (len += 1) {
            const code: i32 = @intCast(j.bits >> @intCast(32 - @as(u32, len)));
            if (code <= h.maxcode[len]) {
                const idx = h.valptr[len] + code - h.mincode[len];
                j.bits <<= len;
                j.nbits -= len;
                if (idx < 0 or idx >= 256) return error.Invalid;
                return h.vals[@intCast(idx)];
            }
        }
        return error.Invalid;
    }

    fn resetBits(j: *Jpeg) void {
        j.bits = 0;
        j.nbits = 0;
        j.marker_hit = false;
    }

    /// Handles a restart marker between MCUs.
    fn restart(j: *Jpeg) void {
        j.resetBits();
        // find RSTn
        while (j.pos + 1 < j.data.len) {
            if (j.data[j.pos] == 0xFF and j.data[j.pos + 1] >= 0xD0 and j.data[j.pos + 1] <= 0xD7) {
                j.pos += 2;
                break;
            }
            if (j.data[j.pos] == 0xFF and j.data[j.pos + 1] != 0 and j.data[j.pos + 1] != 0xFF) break;
            j.pos += 1;
        }
        for (j.comps[0..j.ncomp]) |*c| c.dc_pred = 0;
        j.eobrun = 0;
    }

    fn parseSof(j: *Jpeg, progressive: bool) !void {
        const len = try j.u16be();
        _ = len;
        const precision = try j.byte();
        if (precision != 8) return error.Unsupported;
        j.height = try j.u16be();
        j.width = try j.u16be();
        j.ncomp = try j.byte();
        if (j.width == 0 or j.height == 0) return error.Unsupported;
        if (j.ncomp != 1 and j.ncomp != 3 and j.ncomp != 4) return error.Unsupported;
        j.progressive = progressive;
        j.hmax = 1;
        j.vmax = 1;
        for (j.comps[0..j.ncomp]) |*c| {
            c.id = try j.byte();
            const hv = try j.byte();
            c.h = hv >> 4;
            c.v = hv & 15;
            c.tq = (try j.byte()) & 3;
            if (c.h == 0 or c.h > 4 or c.v == 0 or c.v > 4) return error.Invalid;
            j.hmax = @max(j.hmax, c.h);
            j.vmax = @max(j.vmax, c.v);
        }
        // reduced-scale decoding: 1, 2, 4 or 8
        j.scale = 1;
        while (j.scale < 8 and @max(j.width, j.height) / (j.scale * 2) >= 1600) j.scale *= 2;
        const out_px = (j.width / j.scale) * (j.height / j.scale);
        if (out_px > max_pixels) return error.TooLarge;
        j.mcux = (j.width + 8 * @as(usize, j.hmax) - 1) / (8 * @as(usize, j.hmax));
        j.mcuy = (j.height + 8 * @as(usize, j.vmax) - 1) / (8 * @as(usize, j.vmax));
        for (j.comps[0..j.ncomp]) |*c| {
            c.bw = j.mcux * c.h;
            c.bh = j.mcuy * c.v;
            const cw = (j.width * c.h + j.hmax - 1) / j.hmax;
            const chh = (j.height * c.v + j.vmax - 1) / j.vmax;
            c.cbw = (cw + 7) / 8;
            c.cbh = (chh + 7) / 8;
            const bs = 8 / j.scale;
            c.pw = c.bw * bs;
            c.plane = try j.gpa.alloc(u8, c.pw * c.bh * bs);
            @memset(c.plane, 0);
            if (progressive) {
                c.coeffs = try j.gpa.alloc(i16, c.bw * c.bh * 64);
                @memset(c.coeffs, 0);
            }
        }
    }

    fn parseDht(j: *Jpeg) !void {
        const len = try j.u16be();
        if (len < 2 or j.pos + len - 2 > j.data.len) return error.Invalid;
        const end = j.pos + len - 2;
        while (j.pos < end) {
            const tcth = try j.byte();
            const tc = tcth >> 4;
            const th = tcth & 3;
            if (j.pos + 16 > end) return error.Invalid;
            const counts = j.data[j.pos .. j.pos + 16];
            j.pos += 16;
            var total: usize = 0;
            for (counts) |c| total += c;
            if (j.pos + total > end) return error.Invalid;
            const syms = j.data[j.pos .. j.pos + total];
            j.pos += total;
            if (tc == 0) try j.dc[th].build(counts, syms) else try j.ac[th].build(counts, syms);
        }
    }

    fn parseDqt(j: *Jpeg) !void {
        const len = try j.u16be();
        if (len < 2) return error.Invalid;
        const end = j.pos + len - 2;
        while (j.pos < end) {
            const pt = try j.byte();
            const p = pt >> 4;
            const t = pt & 3;
            for (0..64) |k| {
                j.qt[t][k] = if (p == 0) try j.byte() else try j.u16be();
            }
        }
    }

    fn parseApp(j: *Jpeg, marker: u8) !void {
        const len = try j.u16be();
        if (len < 2 or j.pos + len - 2 > j.data.len) return error.Invalid;
        const body = j.data[j.pos .. j.pos + len - 2];
        j.pos += len - 2;
        if (marker == 0xEE and body.len >= 12 and std.mem.startsWith(u8, body, "Adobe")) {
            j.adobe = body[11];
        } else if (marker == 0xE1 and std.mem.startsWith(u8, body, "Exif\x00\x00")) {
            j.orientation = exifOrientation(body[6..]) orelse 1;
        }
    }

    /// Decodes one block into `blk` (natural order, dequantized for baseline).
    fn decodeBlockBaseline(j: *Jpeg, c: *Comp, blk: *[64]i32) !void {
        @memset(blk, 0);
        const q = &j.qt[c.tq];
        const t = try j.decodeHuff(&j.dc[c.td]);
        if (t > 16) return error.Invalid;
        const diff = extend(j.getBits(@intCast(t)), @intCast(t));
        c.dc_pred += diff;
        blk[0] = c.dc_pred * @as(i32, q[0]);
        var k: usize = 1;
        const ac = &j.ac[c.ta];
        while (k < 64) {
            const rs = try j.decodeHuff(ac);
            const r = rs >> 4;
            const s: u5 = @intCast(rs & 15);
            if (s == 0) {
                if (r == 15) {
                    k += 16;
                    continue;
                }
                break;
            }
            k += r;
            if (k > 63) break;
            blk[zigzag[k]] = extend(j.getBits(s), s) * @as(i32, q[k]);
            k += 1;
        }
    }

    fn decodeBlockProgressive(j: *Jpeg, c: *Comp, coef: []i16, ss: u8, se: u8, ah: u8, al: u8) !void {
        const al5: u5 = @intCast(al);
        if (ss == 0) {
            // DC scan
            if (ah == 0) {
                const t = try j.decodeHuff(&j.dc[c.td]);
                if (t > 16) return error.Invalid;
                const diff = extend(j.getBits(@intCast(t)), @intCast(t));
                c.dc_pred += diff;
                coef[0] = @truncate(c.dc_pred * (@as(i32, 1) << al5));
            } else {
                if (j.getBit()) coef[0] |= @as(i16, 1) << @intCast(al);
            }
            return;
        }
        const ac = &j.ac[c.ta];
        if (ah == 0) {
            if (j.eobrun > 0) {
                j.eobrun -= 1;
                return;
            }
            var k: usize = ss;
            while (k <= se) : (k += 1) {
                const rs = try j.decodeHuff(ac);
                const r = rs >> 4;
                const s: u5 = @intCast(rs & 15);
                if (s != 0) {
                    k += r;
                    if (k > 63) return error.Invalid;
                    coef[zigzag[k]] = @truncate(extend(j.getBits(s), s) * (@as(i32, 1) << al5));
                } else {
                    if (r == 15) {
                        k += 15;
                    } else {
                        j.eobrun = @as(u32, 1) << @intCast(r);
                        if (r > 0) j.eobrun += j.getBits(@intCast(r));
                        j.eobrun -= 1;
                        break;
                    }
                }
            }
            return;
        }
        // AC refinement
        const p1: i16 = @as(i16, 1) << @intCast(al);
        const m1: i16 = @as(i16, -1) *% p1;
        var k: usize = ss;
        if (j.eobrun == 0) {
            while (k <= se) : (k += 1) {
                const rs = try j.decodeHuff(ac);
                var r: i32 = rs >> 4;
                const s0 = rs & 15;
                var s: i16 = 0;
                if (s0 != 0) {
                    s = if (j.getBit()) p1 else m1;
                } else if (r != 15) {
                    j.eobrun = @as(u32, 1) << @intCast(r);
                    if (r > 0) j.eobrun += j.getBits(@intCast(r));
                    break;
                }
                while (k <= se) {
                    const z = &coef[zigzag[k]];
                    if (z.* != 0) {
                        if (j.getBit()) {
                            if ((z.* & p1) == 0) {
                                if (z.* >= 0) z.* +%= p1 else z.* +%= m1;
                            }
                        }
                    } else {
                        r -= 1;
                        if (r < 0) break;
                    }
                    k += 1;
                }
                if (s != 0 and k <= 63) coef[zigzag[k]] = s;
            }
        }
        if (j.eobrun > 0) {
            while (k <= se) : (k += 1) {
                const z = &coef[zigzag[k]];
                if (z.* != 0) {
                    if (j.getBit()) {
                        if ((z.* & p1) == 0) {
                            if (z.* >= 0) z.* +%= p1 else z.* +%= m1;
                        }
                    }
                }
            }
            j.eobrun -= 1;
        }
    }

    /// IDCT of a dequantized block into the component plane (downscaled).
    fn storeBlock(j: *Jpeg, c: *Comp, bx: usize, by: usize, blk: *[64]i32) void {
        var out: [64]u8 = undefined;
        idct(blk, &out);
        const s = j.scale;
        const bs = 8 / s;
        const x0 = bx * bs;
        const y0 = by * bs;
        if (s == 1) {
            for (0..8) |yy| @memcpy(c.plane[(y0 + yy) * c.pw + x0 ..][0..8], out[yy * 8 ..][0..8]);
            return;
        }
        for (0..bs) |yy| {
            for (0..bs) |xx| {
                var sum: u32 = 0;
                for (0..s) |dy| {
                    for (0..s) |dx| sum += out[(yy * s + dy) * 8 + xx * s + dx];
                }
                c.plane[(y0 + yy) * c.pw + x0 + xx] = @intCast(sum / @as(u32, @intCast(s * s)));
            }
        }
    }

    fn parseSos(j: *Jpeg) !void {
        const len = try j.u16be();
        _ = len;
        const ns = try j.byte();
        if (ns == 0 or ns > 4) return error.Invalid;
        var scomps: [4]*Comp = undefined;
        for (0..ns) |i| {
            const id = try j.byte();
            const t = try j.byte();
            var found: ?*Comp = null;
            for (j.comps[0..j.ncomp]) |*c| {
                if (c.id == id) found = c;
            }
            const c = found orelse return error.Invalid;
            c.td = t >> 4;
            c.ta = t & 3;
            scomps[i] = c;
        }
        const ss = try j.byte();
        const se = try j.byte();
        const a = try j.byte();
        const ah = a >> 4;
        const al = a & 15;
        if (j.ncomp == 0) return error.Invalid;
        if (se > 63 or ss > se) return error.Invalid;
        j.resetBits();
        j.eobrun = 0;
        for (j.comps[0..j.ncomp]) |*c| c.dc_pred = 0;
        var blk: [64]i32 = undefined;
        var mcu: usize = 0;
        if (ns == 1) {
            const c = scomps[0];
            for (0..c.cbh) |by| {
                for (0..c.cbw) |bx| {
                    if (j.restart_interval > 0 and mcu > 0 and mcu % j.restart_interval == 0) j.restart();
                    mcu += 1;
                    if (j.progressive) {
                        const coef = c.coeffs[(by * c.bw + bx) * 64 ..][0..64];
                        try j.decodeBlockProgressive(c, coef, ss, se, ah, al);
                    } else {
                        try j.decodeBlockBaseline(c, &blk);
                        j.storeBlock(c, bx, by, &blk);
                    }
                }
            }
        } else {
            for (0..j.mcuy) |my| {
                for (0..j.mcux) |mx| {
                    if (j.restart_interval > 0 and mcu > 0 and mcu % j.restart_interval == 0) j.restart();
                    mcu += 1;
                    for (scomps[0..ns]) |c| {
                        for (0..c.v) |v| {
                            for (0..c.h) |h| {
                                const bx = mx * c.h + h;
                                const by = my * c.v + v;
                                if (j.progressive) {
                                    const coef = c.coeffs[(by * c.bw + bx) * 64 ..][0..64];
                                    try j.decodeBlockProgressive(c, coef, ss, se, ah, al);
                                } else {
                                    try j.decodeBlockBaseline(c, &blk);
                                    j.storeBlock(c, bx, by, &blk);
                                }
                            }
                        }
                    }
                }
            }
        }
        // skip to the next marker
        while (j.pos + 1 < j.data.len) {
            if (j.data[j.pos] == 0xFF and j.data[j.pos + 1] != 0 and !(j.data[j.pos + 1] >= 0xD0 and j.data[j.pos + 1] <= 0xD7)) break;
            j.pos += 1;
        }
    }

    fn finishProgressive(j: *Jpeg) void {
        var blk: [64]i32 = undefined;
        for (j.comps[0..j.ncomp]) |*c| {
            const q = &j.qt[c.tq];
            for (0..c.bh) |by| {
                for (0..c.bw) |bx| {
                    const coef = c.coeffs[(by * c.bw + bx) * 64 ..][0..64];
                    for (0..64) |k| blk[zigzag[k]] = @as(i32, coef[zigzag[k]]) * @as(i32, q[k]);
                    j.storeBlock(c, bx, by, &blk);
                }
            }
        }
    }

    fn output(j: *Jpeg) !*Image {
        const s = j.scale;
        const w: u32 = @intCast((j.width + s - 1) / s);
        const h: u32 = @intCast((j.height + s - 1) / s);
        const img = try Image.create(j.gpa, w, h);
        const rgb_ids = j.ncomp == 3 and j.comps[0].id == 'R' and j.comps[1].id == 'G' and j.comps[2].id == 'B';
        const transform: u8 = j.adobe orelse (if (j.ncomp == 3 and !rgb_ids) 1 else 0);
        for (0..h) |y| {
            for (0..w) |x| {
                var v: [4]i32 = .{ 0, 0, 0, 0 };
                for (j.comps[0..j.ncomp], 0..) |*c, ci| {
                    const cx = x * c.h / j.hmax;
                    const cy = y * c.v / j.vmax;
                    v[ci] = c.plane[@min(cy * c.pw + cx, c.plane.len - 1)];
                }
                const o = (y * w + x) * 4;
                const px = img.pixels[o .. o + 4];
                px[3] = 255;
                switch (j.ncomp) {
                    1 => {
                        px[0] = @intCast(v[0]);
                        px[1] = px[0];
                        px[2] = px[0];
                    },
                    3 => {
                        if (transform == 0 and j.adobe != null or rgb_ids) {
                            px[0] = @intCast(v[0]);
                            px[1] = @intCast(v[1]);
                            px[2] = @intCast(v[2]);
                        } else ycc(v[0], v[1], v[2], px);
                    },
                    4 => {
                        const k = v[3];
                        if (transform == 2) {
                            ycc(v[0], v[1], v[2], px);
                            px[0] = blinn(255 - @as(i32, px[0]), k);
                            px[1] = blinn(255 - @as(i32, px[1]), k);
                            px[2] = blinn(255 - @as(i32, px[2]), k);
                        } else if (j.adobe != null) {
                            px[0] = blinn(v[0], k);
                            px[1] = blinn(v[1], k);
                            px[2] = blinn(v[2], k);
                        } else {
                            px[0] = blinn(255 - v[0], 255 - k);
                            px[1] = blinn(255 - v[1], 255 - k);
                            px[2] = blinn(255 - v[2], 255 - k);
                        }
                    },
                    else => unreachable,
                }
            }
        }
        return img;
    }
};

fn blinn(x: i32, y: i32) u8 {
    const t = x * y + 128;
    return @intCast(std.math.clamp(@divTrunc(t + (t >> 8), 256), 0, 255));
}

fn ycc(y: i32, cb: i32, cr: i32, px: []u8) void {
    const yy = y << 16;
    const cbb = cb - 128;
    const crr = cr - 128;
    const r = yy + 91881 * crr;
    const g = yy - 22554 * cbb - 46802 * crr;
    const b = yy + 116130 * cbb;
    px[0] = @intCast(std.math.clamp((r + 32768) >> 16, 0, 255));
    px[1] = @intCast(std.math.clamp((g + 32768) >> 16, 0, 255));
    px[2] = @intCast(std.math.clamp((b + 32768) >> 16, 0, 255));
}

fn f2f(comptime x: f64) i32 {
    return @intFromFloat(x * 4096 + 0.5);
}

const Idct1 = struct {
    t0: i32,
    t1: i32,
    t2: i32,
    t3: i32,
    x0: i32,
    x1: i32,
    x2: i32,
    x3: i32,

    inline fn run(s0: i32, s1: i32, s2: i32, s3: i32, s4: i32, s5: i32, s6: i32, s7: i32) Idct1 {
        var p2 = s2;
        var p3 = s6;
        var p1 = (p2 + p3) * f2f(0.5411961);
        var t2 = p1 + p3 * f2f(-1.847759065);
        var t3 = p1 + p2 * f2f(0.765366865);
        p2 = s0;
        p3 = s4;
        var t0 = (p2 + p3) * 4096;
        var t1 = (p2 - p3) * 4096;
        const x0 = t0 + t3;
        const x3 = t0 - t3;
        const x1 = t1 + t2;
        const x2 = t1 - t2;
        t0 = s7;
        t1 = s5;
        t2 = s3;
        t3 = s1;
        p3 = t0 + t2;
        var p4 = t1 + t3;
        p1 = t0 + t3;
        p2 = t1 + t2;
        const p5 = (p3 + p4) * f2f(1.175875602);
        t0 = t0 * f2f(0.298631336);
        t1 = t1 * f2f(2.053119869);
        t2 = t2 * f2f(3.072711026);
        t3 = t3 * f2f(1.501321110);
        p1 = p5 + p1 * f2f(-0.899976223);
        p2 = p5 + p2 * f2f(-2.562915447);
        p3 = p3 * f2f(-1.961570560);
        p4 = p4 * f2f(-0.390180644);
        t3 += p1 + p4;
        t2 += p2 + p3;
        t1 += p2 + p4;
        t0 += p1 + p3;
        return .{ .t0 = t0, .t1 = t1, .t2 = t2, .t3 = t3, .x0 = x0, .x1 = x1, .x2 = x2, .x3 = x3 };
    }
};

fn clampU8(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// Integer IDCT (the jidctint algorithm, as in stb_image).
fn idct(d: *[64]i32, out: *[64]u8) void {
    var val: [64]i32 = undefined;
    for (0..8) |i| {
        if (d[8 + i] == 0 and d[16 + i] == 0 and d[24 + i] == 0 and d[32 + i] == 0 and
            d[40 + i] == 0 and d[48 + i] == 0 and d[56 + i] == 0)
        {
            const dc = d[i] * 4;
            inline for (0..8) |k| val[k * 8 + i] = dc;
        } else {
            var r = Idct1.run(d[i], d[8 + i], d[16 + i], d[24 + i], d[32 + i], d[40 + i], d[48 + i], d[56 + i]);
            r.x0 += 512;
            r.x1 += 512;
            r.x2 += 512;
            r.x3 += 512;
            val[i] = (r.x0 + r.t3) >> 10;
            val[56 + i] = (r.x0 - r.t3) >> 10;
            val[8 + i] = (r.x1 + r.t2) >> 10;
            val[48 + i] = (r.x1 - r.t2) >> 10;
            val[16 + i] = (r.x2 + r.t1) >> 10;
            val[40 + i] = (r.x2 - r.t1) >> 10;
            val[24 + i] = (r.x3 + r.t0) >> 10;
            val[32 + i] = (r.x3 - r.t0) >> 10;
        }
    }
    for (0..8) |i| {
        const v = val[i * 8 ..][0..8];
        var r = Idct1.run(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7]);
        const bias: i32 = 65536 + (128 << 17);
        r.x0 += bias;
        r.x1 += bias;
        r.x2 += bias;
        r.x3 += bias;
        const o = out[i * 8 ..][0..8];
        o[0] = clampU8((r.x0 + r.t3) >> 17);
        o[7] = clampU8((r.x0 - r.t3) >> 17);
        o[1] = clampU8((r.x1 + r.t2) >> 17);
        o[6] = clampU8((r.x1 - r.t2) >> 17);
        o[2] = clampU8((r.x2 + r.t1) >> 17);
        o[5] = clampU8((r.x2 - r.t1) >> 17);
        o[3] = clampU8((r.x3 + r.t0) >> 17);
        o[4] = clampU8((r.x3 - r.t0) >> 17);
    }
}

fn exifOrientation(tiff: []const u8) ?u8 {
    if (tiff.len < 8) return null;
    const le = tiff[0] == 'I';
    const r16 = struct {
        fn f(b: []const u8, o: usize, little: bool) u16 {
            return if (little) rd16le(b[o..]) else rd16be(b[o..]);
        }
    }.f;
    const r32 = struct {
        fn f(b: []const u8, o: usize, little: bool) u32 {
            return if (little) rd32le(b[o..]) else rd32be(b[o..]);
        }
    }.f;
    const ifd = r32(tiff, 4, le);
    if (ifd + 2 > tiff.len) return null;
    const n = r16(tiff, ifd, le);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const e = ifd + 2 + i * 12;
        if (e + 12 > tiff.len) return null;
        if (r16(tiff, e, le) == 0x0112) {
            const v = r16(tiff, e + 8, le);
            return if (v >= 1 and v <= 8) @intCast(v) else null;
        }
    }
    return null;
}

/// Applies an EXIF orientation (1-8).
fn orient(gpa: Allocator, img: *Image, o: u8) !*Image {
    if (o <= 1 or o > 8) return img;
    const w: usize = img.w;
    const h: usize = img.h;
    const swap = o >= 5;
    const nw: u32 = if (swap) img.h else img.w;
    const nh: u32 = if (swap) img.w else img.h;
    const out = try Image.create(gpa, nw, nh);
    for (0..nh) |y| {
        for (0..nw) |x| {
            const s: [2]usize = switch (o) {
                2 => .{ w - 1 - x, y },
                3 => .{ w - 1 - x, h - 1 - y },
                4 => .{ x, h - 1 - y },
                5 => .{ y, x },
                6 => .{ y, h - 1 - x },
                7 => .{ w - 1 - y, h - 1 - x },
                else => .{ w - 1 - y, x },
            };
            const si = (s[1] * w + s[0]) * 4;
            const di = (y * nw + x) * 4;
            @memcpy(out.pixels[di .. di + 4], img.pixels[si .. si + 4]);
        }
    }
    out.has_alpha = img.has_alpha;
    img.release();
    return out;
}

/// Decodes a JPEG, at reduced scale if it is much larger than `want`.
pub fn decodeJpeg(gpa: Allocator, data: []const u8, want: u32) !*Image {
    _ = want;
    var j: Jpeg = .{ .gpa = gpa, .data = data, .pos = 2 };
    defer j.deinit();
    var have_frame = false;
    var scans: usize = 0;
    while (j.pos + 1 < data.len) {
        if (data[j.pos] != 0xFF) {
            j.pos += 1;
            continue;
        }
        const m = data[j.pos + 1];
        j.pos += 2;
        switch (m) {
            0xFF => j.pos -= 1, // fill byte
            0xD8, 0x01, 0xD0...0xD7 => {},
            0xD9 => break,
            0xC0, 0xC1 => {
                try j.parseSof(false);
                have_frame = true;
            },
            0xC2 => {
                try j.parseSof(true);
                have_frame = true;
            },
            0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => return error.Unsupported,
            0xC4 => try j.parseDht(),
            0xDB => try j.parseDqt(),
            0xDD => {
                _ = try j.u16be();
                j.restart_interval = try j.u16be();
            },
            0xDA => {
                if (!have_frame) return error.Invalid;
                j.parseSos() catch |e| {
                    // keep what was decoded so far (truncated/corrupt data)
                    if (scans == 0 and !j.progressive) return e;
                    break;
                };
                scans += 1;
            },
            0xE0...0xEF => try j.parseApp(m),
            else => {
                const len = try j.u16be();
                if (len < 2) return error.Invalid;
                j.pos += len - 2;
            },
        }
    }
    if (!have_frame or scans == 0) return error.Invalid;
    if (j.progressive) j.finishProgressive();
    const img = try j.output();
    return orient(gpa, img, j.orientation) catch |e| {
        img.release();
        return e;
    };
}

// ---------------------------------------------------------------------------
// GIF

pub fn decodeGif(gpa: Allocator, data: []const u8) !*Image {
    if (data.len < 13) return error.Invalid;
    const sw = rd16le(data[6..]);
    const sh = rd16le(data[8..]);
    const flags = data[10];
    var pos: usize = 13;
    var gct: [256][3]u8 = @splat(.{ 0, 0, 0 });
    if (flags & 0x80 != 0) {
        const n = @as(usize, 2) << @intCast(flags & 7);
        if (pos + n * 3 > data.len) return error.Invalid;
        for (0..n) |i| gct[i] = .{ data[pos + i * 3], data[pos + i * 3 + 1], data[pos + i * 3 + 2] };
        pos += n * 3;
    }
    var transparent: ?u8 = null;
    while (pos < data.len) {
        const b = data[pos];
        pos += 1;
        switch (b) {
            0x21 => {
                if (pos >= data.len) return error.Invalid;
                const label = data[pos];
                pos += 1;
                if (label == 0xF9 and pos + 5 < data.len and data[pos] >= 4) {
                    if (data[pos + 1] & 1 != 0) transparent = data[pos + 4];
                }
                // skip sub-blocks
                while (pos < data.len) {
                    const n = data[pos];
                    pos += 1 + n;
                    if (n == 0) break;
                }
            },
            0x2C => {
                if (pos + 9 > data.len) return error.Invalid;
                const fx = rd16le(data[pos..]);
                const fy = rd16le(data[pos + 2 ..]);
                const fw = rd16le(data[pos + 4 ..]);
                const fh = rd16le(data[pos + 6 ..]);
                const lf = data[pos + 8];
                pos += 9;
                var ct = gct;
                if (lf & 0x80 != 0) {
                    const n = @as(usize, 2) << @intCast(lf & 7);
                    if (pos + n * 3 > data.len) return error.Invalid;
                    for (0..n) |i| ct[i] = .{ data[pos + i * 3], data[pos + i * 3 + 1], data[pos + i * 3 + 2] };
                    pos += n * 3;
                }
                const interlaced = lf & 0x40 != 0;
                if (pos >= data.len) return error.Invalid;
                const mcs = data[pos];
                pos += 1;
                // collect sub-blocks
                var lzw: std.ArrayList(u8) = .empty;
                defer lzw.deinit(gpa);
                while (pos < data.len) {
                    const n = data[pos];
                    pos += 1;
                    if (n == 0) break;
                    try lzw.appendSlice(gpa, data[pos..@min(pos + n, data.len)]);
                    pos += n;
                }
                const W: u32 = if (sw > 0) sw else fw;
                const H: u32 = if (sh > 0) sh else fh;
                const img = try Image.create(gpa, W, H);
                errdefer img.release();
                @memset(img.pixels, 0);
                const npx = @as(usize, fw) * fh;
                const idx = try gpa.alloc(u8, npx);
                defer gpa.free(idx);
                @memset(idx, transparent orelse 0);
                lzwDecode(lzw.items, mcs, idx);
                // row order for interlaced images
                for (0..fh) |r| {
                    const y: usize = if (!interlaced) r else blk: {
                        // passes: every 8th from 0, every 8th from 4, every 4th from 2, every 2nd from 1
                        const n1 = (@as(usize, fh) + 7) / 8;
                        const n2 = (@as(usize, fh) + 3) / 8;
                        const n3 = (@as(usize, fh) + 1) / 4;
                        if (r < n1) break :blk r * 8;
                        if (r < n1 + n2) break :blk (r - n1) * 8 + 4;
                        if (r < n1 + n2 + n3) break :blk (r - n1 - n2) * 4 + 2;
                        break :blk (r - n1 - n2 - n3) * 2 + 1;
                    };
                    const dy = fy + y;
                    if (dy >= H) continue;
                    for (0..fw) |x| {
                        const dx = fx + x;
                        if (dx >= W) continue;
                        const ci = idx[r * fw + x];
                        const o = (dy * W + dx) * 4;
                        if (transparent != null and ci == transparent.?) continue;
                        img.pixels[o] = ct[ci][0];
                        img.pixels[o + 1] = ct[ci][1];
                        img.pixels[o + 2] = ct[ci][2];
                        img.pixels[o + 3] = 255;
                    }
                }
                img.detectAlpha();
                return img;
            },
            0x3B => break,
            else => return error.Invalid,
        }
    }
    return error.Invalid;
}

fn lzwDecode(data: []const u8, mcs_in: u8, out: []u8) void {
    const mcs: u4 = @intCast(@min(@max(mcs_in, 2), 11));
    const clear: u16 = @as(u16, 1) << mcs;
    const eoi: u16 = clear + 1;
    var prefix: [4096]u16 = undefined;
    var suffix: [4096]u8 = undefined;
    var first: [4096]u8 = undefined;
    var lens: [4096]u16 = undefined;
    for (0..clear) |i| {
        prefix[i] = 0xFFFF;
        suffix[i] = @intCast(i & 0xFF);
        first[i] = @intCast(i & 0xFF);
        lens[i] = 1;
    }
    var code_size: u5 = @as(u5, mcs) + 1;
    var next: u16 = clear + 2;
    var prev: ?u16 = null;
    var bitbuf: u32 = 0;
    var nbits: u5 = 0;
    var pos: usize = 0;
    var o: usize = 0;
    while (o < out.len) {
        while (nbits < code_size) {
            if (pos >= data.len) return;
            bitbuf |= @as(u32, data[pos]) << nbits;
            pos += 1;
            nbits += 8;
        }
        const code: u16 = @intCast(bitbuf & ((@as(u32, 1) << code_size) - 1));
        bitbuf >>= code_size;
        nbits -= code_size;
        if (code == clear) {
            code_size = @as(u5, mcs) + 1;
            next = clear + 2;
            prev = null;
            continue;
        }
        if (code == eoi) return;
        var cur = code;
        if (prev == null) {
            if (code >= clear) return;
            out[o] = suffix[code];
            o += 1;
            prev = code;
            continue;
        }
        const p = prev.?;
        var extra: ?u8 = null;
        if (code < next) {
            if (next < 4096) {
                prefix[next] = p;
                suffix[next] = first[code];
                first[next] = first[p];
                lens[next] = lens[p] + 1;
                next += 1;
            }
        } else if (code == next and next < 4096) {
            prefix[next] = p;
            suffix[next] = first[p];
            first[next] = first[p];
            lens[next] = lens[p] + 1;
            next += 1;
        } else if (code == next) {
            cur = p;
            extra = first[p];
        } else return;
        // output string for `cur` (written backwards)
        const len: usize = lens[cur];
        const end = @min(o + len, out.len);
        var k = o + len;
        var c = cur;
        while (true) {
            k -= 1;
            if (k < end) out[k] = suffix[c];
            if (prefix[c] == 0xFFFF or k == o) break;
            c = prefix[c];
        }
        o = end;
        if (extra) |e| {
            if (o < out.len) {
                out[o] = e;
                o += 1;
            }
        }
        if (next == (@as(u16, 1) << @as(u4, @intCast(code_size))) and code_size < 12) code_size += 1;
        prev = code;
    }
}

// ---------------------------------------------------------------------------
// BMP / ICO

fn maskShift(mask: u32) struct { shift: u5, bits: u6 } {
    if (mask == 0) return .{ .shift = 0, .bits = 0 };
    const shift: u5 = @intCast(@ctz(mask));
    const bits: u6 = @intCast(@popCount(mask));
    return .{ .shift = shift, .bits = bits };
}

fn maskVal(v: u32, mask: u32) u8 {
    const ms = maskShift(mask);
    if (ms.bits == 0) return 255;
    const x = (v & mask) >> ms.shift;
    const maxv: u32 = if (ms.bits >= 32) 0xFFFF_FFFF else (@as(u32, 1) << @intCast(ms.bits)) - 1;
    return @intCast(@as(u64, x) * 255 / maxv);
}

/// `dib_only`: data starts at the DIB header (ICO entries), height doubled.
pub fn decodeBmp(gpa: Allocator, data: []const u8, dib_only: bool) !*Image {
    const base: usize = if (dib_only) 0 else 14;
    if (data.len < base + 12) return error.Invalid;
    const hsize = rd32le(data[base..]);
    var w: i64 = 0;
    var h: i64 = 0;
    var bpp: u16 = 0;
    var compression: u32 = 0;
    var ncolors: u32 = 0;
    var masks: [4]u32 = .{ 0, 0, 0, 0 };
    var pal_entry: usize = 4;
    if (hsize == 12) {
        w = rd16le(data[base + 4 ..]);
        h = @as(i16, @bitCast(rd16le(data[base + 6 ..])));
        bpp = rd16le(data[base + 10 ..]);
        pal_entry = 3;
    } else {
        if (data.len < base + 40) return error.Invalid;
        w = @as(i32, @bitCast(rd32le(data[base + 4 ..])));
        h = @as(i32, @bitCast(rd32le(data[base + 8 ..])));
        bpp = rd16le(data[base + 14 ..]);
        compression = rd32le(data[base + 16 ..]);
        ncolors = rd32le(data[base + 32 ..]);
        if (hsize >= 52 and data.len >= base + 56) {
            masks[0] = rd32le(data[base + 40 ..]);
            masks[1] = rd32le(data[base + 44 ..]);
            masks[2] = rd32le(data[base + 48 ..]);
            if (hsize >= 56) masks[3] = rd32le(data[base + 52 ..]);
        } else if (compression == 3 or compression == 6) {
            // masks follow the 40 byte header
            if (data.len < base + 40 + 12) return error.Invalid;
            masks[0] = rd32le(data[base + 40 ..]);
            masks[1] = rd32le(data[base + 44 ..]);
            masks[2] = rd32le(data[base + 48 ..]);
            if (compression == 6 and data.len >= base + 56) masks[3] = rd32le(data[base + 52 ..]);
        }
    }
    if (compression != 0 and compression != 3 and compression != 6) return error.Unsupported;
    if (dib_only) h = @divTrunc(h, 2);
    if (w <= 0 or h == 0) return error.Invalid;
    const top_down = h < 0;
    const H: u32 = @intCast(@abs(h));
    const W: u32 = @intCast(w);
    // palette
    var pal: [256][4]u8 = @splat(.{ 0, 0, 0, 255 });
    var pal_off = base + hsize;
    if (hsize == 40 and (compression == 3 or compression == 6)) pal_off += if (compression == 6) 16 else 12;
    if (bpp <= 8) {
        const n: usize = if (ncolors == 0 or ncolors > 256) @as(usize, 1) << @intCast(bpp) else ncolors;
        for (0..n) |i| {
            const o = pal_off + i * pal_entry;
            if (o + 3 > data.len) break;
            pal[i] = .{ data[o + 2], data[o + 1], data[o], 255 };
        }
    }
    const off: usize = if (dib_only) blk: {
        const n: usize = if (bpp <= 8) (if (ncolors == 0 or ncolors > 256) @as(usize, 1) << @intCast(bpp) else ncolors) else 0;
        break :blk pal_off + n * pal_entry;
    } else rd32le(data[10..]);
    if (bpp == 16 and masks[0] == 0) masks = .{ 0x7C00, 0x03E0, 0x001F, 0 };
    if (bpp == 32 and masks[0] == 0) masks = .{ 0x00FF0000, 0x0000FF00, 0x000000FF, if (dib_only) 0xFF000000 else 0 };
    const stride = ((@as(usize, W) * bpp + 31) / 32) * 4;
    const img = try Image.create(gpa, W, H);
    errdefer img.release();
    var any_alpha = false;
    for (0..H) |r| {
        const y = if (top_down) r else H - 1 - r;
        const ro = off + r * stride;
        if (ro + stride > data.len) break;
        const row = data[ro .. ro + stride];
        for (0..W) |x| {
            const o = (y * W + x) * 4;
            const px = img.pixels[o .. o + 4];
            switch (bpp) {
                1, 2, 4, 8 => {
                    const per: usize = 8 / @as(usize, bpp);
                    const byte = row[x / per];
                    const shift: u3 = @intCast(8 - bpp - (x % per) * bpp);
                    const idx = (byte >> shift) & @as(u8, @intCast((@as(u16, 1) << @intCast(bpp)) - 1));
                    @memcpy(px, &pal[idx]);
                },
                16 => {
                    const v: u32 = rd16le(row[x * 2 ..]);
                    px[0] = maskVal(v, masks[0]);
                    px[1] = maskVal(v, masks[1]);
                    px[2] = maskVal(v, masks[2]);
                    px[3] = if (masks[3] != 0) maskVal(v, masks[3]) else 255;
                },
                24 => {
                    px[0] = row[x * 3 + 2];
                    px[1] = row[x * 3 + 1];
                    px[2] = row[x * 3];
                    px[3] = 255;
                },
                32 => {
                    const v = rd32le(row[x * 4 ..]);
                    px[0] = maskVal(v, masks[0]);
                    px[1] = maskVal(v, masks[1]);
                    px[2] = maskVal(v, masks[2]);
                    px[3] = if (masks[3] != 0) maskVal(v, masks[3]) else 255;
                    if (masks[3] != 0 and px[3] != 0) any_alpha = true;
                },
                else => return error.Unsupported,
            }
        }
    }
    // 32-bit with an all-zero alpha channel means "no alpha"
    if (bpp == 32 and masks[3] != 0 and !any_alpha) {
        var i: usize = 3;
        while (i < img.pixels.len) : (i += 4) img.pixels[i] = 255;
    }
    // ICO AND mask for images without alpha
    if (dib_only and bpp < 32) {
        const mstride = ((@as(usize, W) + 31) / 32) * 4;
        const moff = off + stride * H;
        for (0..H) |r| {
            const y = H - 1 - r;
            const ro = moff + r * mstride;
            if (ro + mstride > data.len) break;
            for (0..W) |x| {
                if ((data[ro + x / 8] >> @intCast(7 - x % 8)) & 1 != 0) img.pixels[(y * W + x) * 4 + 3] = 0;
            }
        }
    }
    img.detectAlpha();
    return img;
}

pub fn decodeIco(gpa: Allocator, data: []const u8) !*Image {
    const n = rd16le(data[4..]);
    var best: ?usize = null;
    var best_area: u32 = 0;
    for (0..n) |i| {
        const e = 6 + i * 16;
        if (e + 16 > data.len) break;
        const w: u32 = if (data[e] == 0) 256 else data[e];
        const h: u32 = if (data[e + 1] == 0) 256 else data[e + 1];
        if (w * h >= best_area) {
            best_area = w * h;
            best = e;
        }
    }
    const e = best orelse return error.Invalid;
    const size = rd32le(data[e + 8 ..]);
    const off = rd32le(data[e + 12 ..]);
    if (off >= data.len) return error.Invalid;
    const body = data[off..@min(data.len, @as(usize, off) + size)];
    if (std.mem.startsWith(u8, body, "\x89PNG")) return decodePng(gpa, body);
    return decodeBmp(gpa, body, true);
}

// ---------------------------------------------------------------------------
// PNM / PAM, QOI, farbfeld

const PnmReader = struct {
    data: []const u8,
    pos: usize,

    fn token(p: *PnmReader) ?[]const u8 {
        while (p.pos < p.data.len) {
            const c = p.data[p.pos];
            if (c == '#') {
                while (p.pos < p.data.len and p.data[p.pos] != '\n') p.pos += 1;
            } else if (std.ascii.isWhitespace(c)) {
                p.pos += 1;
            } else break;
        }
        const s = p.pos;
        while (p.pos < p.data.len and !std.ascii.isWhitespace(p.data[p.pos])) p.pos += 1;
        if (s == p.pos) return null;
        return p.data[s..p.pos];
    }

    fn int(p: *PnmReader) !u32 {
        return std.fmt.parseInt(u32, p.token() orelse return error.Invalid, 10);
    }
};

pub fn decodePnm(gpa: Allocator, data: []const u8) !*Image {
    const kind = data[1];
    var p: PnmReader = .{ .data = data, .pos = 2 };
    var w: u32 = 0;
    var h: u32 = 0;
    var maxv: u32 = 1;
    var depth: u32 = 1;
    if (kind == '7') {
        while (p.token()) |t| {
            if (std.mem.eql(u8, t, "ENDHDR")) break;
            if (std.mem.eql(u8, t, "WIDTH")) w = try p.int() else if (std.mem.eql(u8, t, "HEIGHT")) h = try p.int() else if (std.mem.eql(u8, t, "DEPTH")) depth = try p.int() else if (std.mem.eql(u8, t, "MAXVAL")) maxv = try p.int() else if (std.mem.eql(u8, t, "TUPLTYPE")) _ = p.token();
        }
        if (depth == 0 or depth > 4) return error.Unsupported;
    } else {
        w = try p.int();
        h = try p.int();
        if (kind != '1' and kind != '4') maxv = try p.int();
        depth = switch (kind) {
            '3', '6' => 3,
            else => 1,
        };
    }
    if (maxv == 0 or maxv > 65535) return error.Invalid;
    p.pos += 1; // single whitespace after the header
    const img = try Image.create(gpa, w, h);
    errdefer img.release();
    const binary = kind >= '4';
    const wide = maxv > 255;
    var bitpos: usize = 0;
    for (0..@as(usize, h)) |y| {
        if (kind == '4') bitpos = 0;
        for (0..@as(usize, w)) |x| {
            var v: [4]u32 = .{ 0, 0, 0, 255 };
            if (kind == '4') {
                const stride = (@as(usize, w) + 7) / 8;
                const bi = p.pos + y * stride + x / 8;
                const bit = if (bi < data.len) (data[bi] >> @intCast(7 - x % 8)) & 1 else 0;
                const g: u32 = if (bit == 1) 0 else 255;
                v = .{ g, g, g, 255 };
            } else if (kind == '1') {
                // ascii bitmap: digits may be packed without spaces
                while (p.pos < data.len and data[p.pos] != '0' and data[p.pos] != '1') p.pos += 1;
                const bit = if (p.pos < data.len) data[p.pos] - '0' else 0;
                p.pos += 1;
                const g: u32 = if (bit == 1) 0 else 255;
                v = .{ g, g, g, 255 };
            } else {
                for (0..depth) |c| {
                    var s: u32 = 0;
                    if (binary) {
                        if (wide) {
                            if (p.pos + 2 > data.len) break;
                            s = rd16be(data[p.pos..]);
                            p.pos += 2;
                        } else {
                            if (p.pos >= data.len) break;
                            s = data[p.pos];
                            p.pos += 1;
                        }
                    } else s = p.int() catch 0;
                    v[c] = s * 255 / maxv;
                }
                switch (depth) {
                    1 => v = .{ v[0], v[0], v[0], 255 },
                    2 => v = .{ v[0], v[0], v[0], v[1] },
                    3 => v[3] = 255,
                    else => {},
                }
            }
            const o = (y * w + x) * 4;
            for (0..4) |c| img.pixels[o + c] = @intCast(@min(v[c], 255));
        }
    }
    img.detectAlpha();
    return img;
}

pub fn decodeQoi(gpa: Allocator, data: []const u8) !*Image {
    if (data.len < 14) return error.Invalid;
    const w = rd32be(data[4..]);
    const h = rd32be(data[8..]);
    const img = try Image.create(gpa, w, h);
    errdefer img.release();
    var index: [64][4]u8 = @splat(.{ 0, 0, 0, 0 });
    var px: [4]u8 = .{ 0, 0, 0, 255 };
    var pos: usize = 14;
    var run: usize = 0;
    var o: usize = 0;
    while (o < img.pixels.len) : (o += 4) {
        if (run > 0) {
            run -= 1;
        } else if (pos < data.len) {
            const b = data[pos];
            pos += 1;
            if (b == 0xFE) {
                if (pos + 3 > data.len) break;
                px[0] = data[pos];
                px[1] = data[pos + 1];
                px[2] = data[pos + 2];
                pos += 3;
            } else if (b == 0xFF) {
                if (pos + 4 > data.len) break;
                @memcpy(&px, data[pos .. pos + 4]);
                pos += 4;
            } else switch (b >> 6) {
                0 => px = index[b & 63],
                1 => {
                    px[0] +%= (b >> 4 & 3) -% 2;
                    px[1] +%= (b >> 2 & 3) -% 2;
                    px[2] +%= (b & 3) -% 2;
                },
                2 => {
                    if (pos >= data.len) break;
                    const b2 = data[pos];
                    pos += 1;
                    const vg = (b & 63) -% 32;
                    px[0] +%= vg -% 8 +% (b2 >> 4 & 15);
                    px[1] +%= vg;
                    px[2] +%= vg -% 8 +% (b2 & 15);
                },
                else => run = b & 63,
            }
            const hidx = (@as(usize, px[0]) * 3 + @as(usize, px[1]) * 5 + @as(usize, px[2]) * 7 + @as(usize, px[3]) * 11) % 64;
            index[hidx] = px;
        }
        @memcpy(img.pixels[o .. o + 4], &px);
    }
    img.detectAlpha();
    return img;
}

pub fn decodeFarbfeld(gpa: Allocator, data: []const u8) !*Image {
    if (data.len < 16) return error.Invalid;
    const w = rd32be(data[8..]);
    const h = rd32be(data[12..]);
    const img = try Image.create(gpa, w, h);
    errdefer img.release();
    const n = @as(usize, w) * h * 4;
    for (0..n) |i| {
        const o = 16 + i * 2;
        img.pixels[i] = if (o < data.len) data[o] else 0;
    }
    img.detectAlpha();
    return img;
}

// ---------------------------------------------------------------------------
// Tests

test "png round trip and resize" {
    const gpa = std.testing.allocator;
    const img = try Image.create(gpa, 5, 3);
    defer img.release();
    for (0..15) |i| {
        img.pixels[i * 4] = @intCast(i * 10);
        img.pixels[i * 4 + 1] = @intCast(255 - i * 5);
        img.pixels[i * 4 + 2] = 7;
        img.pixels[i * 4 + 3] = if (i == 4) 0 else 255;
    }
    img.detectAlpha();
    try std.testing.expect(img.has_alpha);
    const png = try encodePng(gpa, img);
    defer gpa.free(png);
    try std.testing.expectEqual(Format.png, detect(png).?);
    const back = try decode(gpa, png);
    defer back.release();
    try std.testing.expectEqual(@as(u32, 5), back.w);
    try std.testing.expectEqualSlices(u8, img.pixels, back.pixels);
    const small = try resize(gpa, img, 2, 1);
    defer small.release();
    try std.testing.expectEqual(@as(usize, 8), small.pixels.len);
    const sz = fitSize(4000, 1000, 800, 800);
    try std.testing.expectEqual(@as(u32, 800), sz[0]);
    try std.testing.expectEqual(@as(u32, 200), sz[1]);
}

test "qoi and pnm" {
    const gpa = std.testing.allocator;
    // QOI: 2x1 image, one RGB op then a run
    const qoi = "qoif\x00\x00\x00\x02\x00\x00\x00\x01\x03\x00" ++ "\xFE\x10\x20\x30" ++ "\xC0" ++ "\x00\x00\x00\x00\x00\x00\x00\x01";
    const q = try decode(gpa, qoi);
    defer q.release();
    try std.testing.expectEqualSlices(u8, &.{ 0x10, 0x20, 0x30, 255, 0x10, 0x20, 0x30, 255 }, q.pixels);
    const pgm = try decode(gpa, "P2\n# c\n2 1\n255\n0 255\n");
    defer pgm.release();
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255, 255, 255, 255, 255 }, pgm.pixels);
}

test "gif lzw" {
    const gpa = std.testing.allocator;
    // 3x1 GIF (two colors: black, white) pixels 1,0,1
    const gif = "GIF89a\x03\x00\x01\x00\x80\x00\x00" ++ "\x00\x00\x00\xff\xff\xff" ++
        "\x2c\x00\x00\x00\x00\x03\x00\x01\x00\x00" ++ "\x02\x02\x0c\x52\x00\x3b";
    const g = try decode(gpa, gif);
    defer g.release();
    try std.testing.expectEqual(@as(u32, 3), g.w);
    try std.testing.expectEqual(@as(u8, 255), g.pixels[0]);
    try std.testing.expectEqual(@as(u8, 0), g.pixels[4]);
    try std.testing.expectEqual(@as(u8, 255), g.pixels[8]);
}

test "jpeg idct dc only" {
    var blk: [64]i32 = @splat(0);
    blk[0] = 8 * 8; // DC → value 8 above mid-gray
    var out: [64]u8 = undefined;
    idct(&blk, &out);
    try std.testing.expectEqual(@as(u8, 136), out[0]);
    try std.testing.expectEqual(@as(u8, 136), out[63]);
}
