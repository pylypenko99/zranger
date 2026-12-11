//! Archive listings for previews (ranger's scope.sh uses atool/bsdtar/
//! unrar/7z for this). Implemented natively: zip (and jar/apk/docx/...),
//! tar, gzip/xz/zstd compressed tar or single files, ar and Debian packages
//! (package description plus file list).
const std = @import("std");
const sys = @import("sys.zig");
const util = @import("util.zig");
const timefmt = @import("timefmt.zig");
const unicode = @import("unicode.zig");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const Fmt = enum { zip, tar, gzip, xz, zstd, ar, sevenzip, rar, bzip2, lz4, iso };

const max_entries = 20000;
const max_decompressed: u64 = 4 << 30;

fn endsWithI(s: []const u8, suffix: []const u8) bool {
    return s.len >= suffix.len and std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

fn validTarHeader(h: []const u8) bool {
    if (h.len < 512) return false;
    if (std.mem.eql(u8, h[257..262], "ustar")) return true;
    // v7 tar: verify the checksum
    const stored = parseOctal(h[148..156]) orelse return false;
    var sum: u64 = 0;
    for (h[0..512], 0..) |c, i| sum += if (i >= 148 and i < 156) ' ' else c;
    return sum == stored and h[0] != 0;
}

pub fn detect(head: []const u8, name: []const u8) ?Fmt {
    if (std.mem.startsWith(u8, head, "PK\x03\x04") or std.mem.startsWith(u8, head, "PK\x05\x06")) return .zip;
    if (std.mem.startsWith(u8, head, "\x1f\x8b")) return .gzip;
    if (std.mem.startsWith(u8, head, "\xFD7zXZ\x00")) return .xz;
    if (std.mem.startsWith(u8, head, "\x28\xB5\x2F\xFD")) return .zstd;
    if (std.mem.startsWith(u8, head, "!<arch>\n")) return .ar;
    if (std.mem.startsWith(u8, head, "7z\xBC\xAF\x27\x1C")) return .sevenzip;
    if (std.mem.startsWith(u8, head, "Rar!\x1a\x07")) return .rar;
    if (std.mem.startsWith(u8, head, "BZh") and head.len > 3 and head[3] >= '1' and head[3] <= '9') return .bzip2;
    if (std.mem.startsWith(u8, head, "\x04\x22\x4d\x18")) return .lz4;
    if (validTarHeader(head)) return .tar;
    if (endsWithI(name, ".iso") and head.len >= 0x8006) {
        if (std.mem.eql(u8, head[0x8001..0x8006], "CD001")) return .iso;
    }
    return null;
}

fn parseOctal(f: []const u8) ?u64 {
    // GNU base-256 encoding for large values
    if (f.len > 0 and f[0] & 0x80 != 0) {
        var v: u64 = f[0] & 0x7F;
        for (f[1..]) |c| v = (v << 8) | c;
        return v;
    }
    var v: u64 = 0;
    var any = false;
    for (f) |c| {
        if (c == 0 or c == ' ') {
            if (any) break;
            continue;
        }
        if (c < '0' or c > '7') return null;
        v = v * 8 + (c - '0');
        any = true;
    }
    return v;
}

const Out = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    entries: usize = 0,
    files: usize = 0,
    total: u64 = 0,
    truncated: bool = false,

    fn print(o: *Out, comptime fmt: []const u8, args: anytype) !void {
        try o.buf.print(o.gpa, fmt, args);
    }

    fn modeStr(mode: u32, kind: u8, buf: *[10]u8) []const u8 {
        buf[0] = switch (kind) {
            'd' => 'd',
            'l' => 'l',
            'c' => 'c',
            'b' => 'b',
            'p' => 'p',
            else => '-',
        };
        const chars = "rwxrwxrwx";
        for (0..9) |i| buf[1 + i] = if (mode & (@as(u32, 0o400) >> @intCast(i)) != 0) chars[i] else '-';
        if (mode & 0o4000 != 0) buf[3] = if (buf[3] == 'x') 's' else 'S';
        if (mode & 0o2000 != 0) buf[6] = if (buf[6] == 'x') 's' else 'S';
        if (mode & 0o1000 != 0) buf[9] = if (buf[9] == 'x') 't' else 'T';
        return buf;
    }

    /// One listing line: mode, size, date, name (colored by kind).
    fn entry(o: *Out, name: []const u8, kind: u8, mode: u32, size: u64, mtime: i64, link: ?[]const u8) !void {
        o.entries += 1;
        if (kind != 'd') {
            o.files += 1;
            o.total += size;
        }
        if (o.entries > max_entries) {
            o.truncated = true;
            return;
        }
        var mb: [10]u8 = undefined;
        var sb: [32]u8 = undefined;
        const size_s = if (kind == 'd') "-" else util.humanReadable(&sb, size, .{});
        var db: [32]u8 = undefined;
        const date = if (mtime > 0) timefmt.strftime(&db, "%Y-%m-%d %H:%M", timefmt.civil(mtime)) else "                ";
        try o.print("{s} {s: >7} {s}  ", .{ modeStr(mode, kind, &mb), size_s, date });
        var nb: [1024]u8 = undefined;
        const color: []const u8 = switch (kind) {
            'd' => "\x1b[1;34m",
            'l' => "\x1b[36m",
            else => if (mode & 0o111 != 0) "\x1b[1;32m" else "",
        };
        try o.print("{s}{s}\x1b[0m", .{ color, util.sanitizeInto(&nb, name) });
        if (link) |l| try o.print(" -> {s}", .{util.sanitizeInto(&nb, l)});
        try o.buf.append(o.gpa, '\n');
    }
};

/// Returns an ANSI-colored listing of the archive at `path`.
pub fn list(gpa: Allocator, path: []const u8, fmt: Fmt, cancel: *const std.atomic.Value(bool)) ![]u8 {
    const fd = try sys.openRead(path);
    defer sys.close(fd);
    const st = try sys.fstat(fd);
    const data = try sys.mmapRead(fd, @intCast(st.size));
    defer sys.munmap(data);
    var o: Out = .{ .gpa = gpa };
    errdefer o.buf.deinit(gpa);
    var body: Out = .{ .gpa = gpa };
    defer body.buf.deinit(gpa);
    var sb: [32]u8 = undefined;
    var sb2: [32]u8 = undefined;
    switch (fmt) {
        .zip => {
            listZip(&body, data, cancel) catch |e| {
                if (body.entries == 0) return e;
            };
            try o.print("\x1b[1mZip archive\x1b[0m: {d} files, {s} ({s} packed)\n\n", .{ body.files, util.humanReadable(&sb, body.total, .{}), util.humanReadable(&sb2, data.len, .{}) });
        },
        .tar => {
            var in: std.Io.Reader = .fixed(data);
            listTar(&body, &in, cancel, null) catch |e| {
                if (body.entries == 0) return e;
            };
            try o.print("\x1b[1mTar archive\x1b[0m: {d} files, {s}\n\n", .{ body.files, util.humanReadable(&sb, body.total, .{}) });
        },
        .gzip, .xz, .zstd => {
            var dec = try Decomp.init(gpa, fmt, data);
            defer dec.deinit(gpa);
            const r = dec.reader();
            const label: []const u8 = switch (fmt) {
                .gzip => "gzip",
                .xz => "xz",
                else => "zstd",
            };
            const first = r.peek(512) catch r.buffered();
            if (validTarHeader(first)) {
                listTar(&body, r, cancel, null) catch |e| {
                    if (body.entries == 0) return e;
                };
                try o.print("\x1b[1mTar archive\x1b[0m ({s}): {d} files, {s} ({s} packed)\n\n", .{ label, body.files, util.humanReadable(&sb, body.total, .{}), util.humanReadable(&sb2, data.len, .{}) });
            } else {
                // a single compressed file: show the beginning of its content
                try o.print("\x1b[1m{s} compressed data\x1b[0m", .{label});
                if (fmt == .gzip) {
                    if (gzipName(data)) |orig| try o.print(", original name: {s}", .{orig});
                }
                try o.print(", {s}\n\n", .{util.humanReadable(&sb, data.len, .{})});
                var content: [64 << 10]u8 = undefined;
                const n = r.readSliceShort(&content) catch 0;
                if (unicode.looksLikeText(content[0..n])) {
                    try o.buf.appendSlice(gpa, content[0..n]);
                } else {
                    try o.print("(binary content)\n", .{});
                }
            }
        },
        .ar => {
            try listAr(gpa, &o, &body, data, cancel);
        },
        .sevenzip, .rar, .bzip2, .lz4, .iso => {
            const label: []const u8 = switch (fmt) {
                .sevenzip => "7-Zip archive",
                .rar => "RAR archive",
                .bzip2 => "bzip2 compressed data",
                .lz4 => "LZ4 compressed data",
                else => "ISO 9660 image",
            };
            try o.print("\x1b[1m{s}\x1b[0m, {s}\n", .{ label, util.humanReadable(&sb, data.len, .{}) });
            if (fmt == .iso and data.len >= 0x8000 + 72) {
                const vol = std.mem.trim(u8, data[0x8028 .. 0x8028 + 32], " \x00");
                if (vol.len > 0) try o.print("volume: {s}\n", .{vol});
            }
            if (fmt == .rar) try listRar5(&o, data);
            return o.buf.toOwnedSlice(gpa);
        },
    }
    try o.buf.appendSlice(gpa, body.buf.items);
    if (body.truncated) try o.print("\n\x1b[2m... ({d} more entries)\x1b[0m\n", .{body.entries - max_entries});
    return o.buf.toOwnedSlice(gpa);
}

fn gzipName(data: []const u8) ?[]const u8 {
    if (data.len < 10 or data[3] & 0x08 == 0) return null;
    var p: usize = 10;
    if (data[3] & 0x04 != 0) {
        if (p + 2 > data.len) return null;
        p += 2 + std.mem.readInt(u16, data[p..][0..2], .little);
    }
    if (p >= data.len) return null;
    const end = std.mem.findScalarPos(u8, data, p, 0) orelse return null;
    if (end - p > 255) return null;
    return data[p..end];
}

/// A decompressing reader over an in-memory buffer.
const Decomp = struct {
    in: std.Io.Reader,
    window: []u8 = &.{},
    impl: union(enum) {
        gz: flate.Decompress,
        xz: std.compress.xz.Decompress,
        zst: std.compress.zstd.Decompress,
    },

    fn init(gpa: Allocator, fmt: Fmt, data: []const u8) !*Decomp {
        const d = try gpa.create(Decomp);
        errdefer gpa.destroy(d);
        d.* = .{ .in = .fixed(data), .impl = undefined };
        switch (fmt) {
            .gzip => {
                d.window = try gpa.alloc(u8, flate.max_window_len);
                d.impl = .{ .gz = .init(&d.in, .gzip, d.window) };
            },
            .xz => d.impl = .{ .xz = try .init(&d.in, gpa, &.{}) },
            else => {
                const zstd = std.compress.zstd;
                d.window = try gpa.alloc(u8, zstd.default_window_len + zstd.block_size_max);
                d.impl = .{ .zst = .init(&d.in, d.window, .{}) };
            },
        }
        return d;
    }

    fn reader(d: *Decomp) *std.Io.Reader {
        return switch (d.impl) {
            .gz => |*g| &g.reader,
            .xz => |*x| &x.reader,
            .zst => |*z| &z.reader,
        };
    }

    fn deinit(d: *Decomp, gpa: Allocator) void {
        switch (d.impl) {
            .xz => |*x| x.deinit(),
            else => {},
        }
        gpa.free(d.window);
        gpa.destroy(d);
    }
};

// ---------------------------------------------------------------------------
// tar

const Capture = struct {
    /// Entry name to capture (e.g. "control" in a .deb control archive).
    name: []const u8,
    data: ?[]u8 = null,
};

fn trimNul(s: []const u8) []const u8 {
    return s[0 .. std.mem.findScalar(u8, s, 0) orelse s.len];
}

fn listTar(o: *Out, r: *std.Io.Reader, cancel: *const std.atomic.Value(bool), capture: ?*Capture) !void {
    const gpa = o.gpa;
    var long_name: ?[]u8 = null;
    defer if (long_name) |n| gpa.free(n);
    var long_link: ?[]u8 = null;
    defer if (long_link) |n| gpa.free(n);
    var pax_path: ?[]u8 = null;
    defer if (pax_path) |n| gpa.free(n);
    var pax_size: ?u64 = null;
    var hdr: [512]u8 = undefined;
    var consumed: u64 = 0;
    while (true) {
        if (cancel.load(.monotonic)) return error.Cancelled;
        if (consumed > max_decompressed) return;
        r.readSliceAll(&hdr) catch return;
        consumed += 512;
        if (std.mem.allEqual(u8, &hdr, 0)) return;
        if (!validTarHeader(&hdr)) return error.Invalid;
        var size = parseOctal(hdr[124..136]) orelse 0;
        const typ = hdr[156];
        const padded = (size + 511) / 512 * 512;
        switch (typ) {
            'L', 'K', 'x' => {
                if (size > 1 << 20) return error.Invalid;
                const buf = try gpa.alloc(u8, @intCast(padded));
                defer gpa.free(buf);
                try r.readSliceAll(buf);
                consumed += padded;
                const content = buf[0..@intCast(size)];
                if (typ == 'L') {
                    if (long_name) |n| gpa.free(n);
                    long_name = try gpa.dupe(u8, trimNul(content));
                } else if (typ == 'K') {
                    if (long_link) |n| gpa.free(n);
                    long_link = try gpa.dupe(u8, trimNul(content));
                } else {
                    // PAX records: "<len> key=value\n"
                    var p: usize = 0;
                    while (p < content.len) {
                        const sp = std.mem.findScalarPos(u8, content, p, ' ') orelse break;
                        const len = std.fmt.parseInt(usize, content[p..sp], 10) catch break;
                        if (len == 0 or p + len > content.len) break;
                        const rec = content[sp + 1 .. p + len - 1];
                        if (std.mem.findScalar(u8, rec, '=')) |eq| {
                            const k = rec[0..eq];
                            const v = rec[eq + 1 ..];
                            if (std.mem.eql(u8, k, "path")) {
                                if (pax_path) |n| gpa.free(n);
                                pax_path = try gpa.dupe(u8, v);
                            } else if (std.mem.eql(u8, k, "linkpath")) {
                                if (long_link) |n| gpa.free(n);
                                long_link = try gpa.dupe(u8, v);
                            } else if (std.mem.eql(u8, k, "size")) {
                                pax_size = std.fmt.parseInt(u64, v, 10) catch null;
                            }
                        }
                        p += len;
                    }
                }
                continue;
            },
            'g' => {
                try r.discardAll64(padded);
                consumed += padded;
                continue;
            },
            else => {},
        }
        if (pax_size) |ps| size = ps;
        const data_padded = (size + 511) / 512 * 512;
        var name_buf: [256]u8 = undefined;
        const name: []const u8 = if (pax_path) |p| p else if (long_name) |n| n else blk: {
            const nm = trimNul(hdr[0..100]);
            const prefix = trimNul(hdr[345..500]);
            if (prefix.len > 0 and std.mem.eql(u8, hdr[257..262], "ustar")) {
                break :blk std.fmt.bufPrint(&name_buf, "{s}/{s}", .{ prefix, nm }) catch nm;
            }
            break :blk nm;
        };
        const link: []const u8 = if (long_link) |l| l else trimNul(hdr[157..257]);
        const mode: u32 = @intCast((parseOctal(hdr[100..108]) orelse 0) & 0o7777);
        const mtime: i64 = @intCast(parseOctal(hdr[136..148]) orelse 0);
        const kind: u8 = switch (typ) {
            '5' => 'd',
            '2' => 'l',
            '1' => 'h',
            '3' => 'c',
            '4' => 'b',
            '6' => 'p',
            else => if (name.len > 0 and name[name.len - 1] == '/') 'd' else '-',
        };
        var captured = false;
        if (capture) |c| {
            const base = std.mem.trimStart(u8, name, "./");
            if (c.data == null and std.mem.eql(u8, base, c.name) and size < 1 << 20) {
                const buf = try gpa.alloc(u8, @intCast(data_padded));
                defer gpa.free(buf);
                try r.readSliceAll(buf);
                c.data = try gpa.dupe(u8, buf[0..@intCast(size)]);
                captured = true;
            }
        }
        if (kind == 'h') {
            try o.entry(name, '-', mode, 0, mtime, link);
        } else {
            try o.entry(name, kind, mode, if (kind == '-') size else 0, mtime, if (kind == 'l') link else null);
        }
        if (!captured and (typ == '0' or typ == 0 or typ == '7' or (kind == '-' and typ != '1'))) {
            try r.discardAll64(data_padded);
            consumed += data_padded;
        } else if (captured) {
            consumed += data_padded;
        }
        if (long_name) |n| gpa.free(n);
        long_name = null;
        if (long_link) |n| gpa.free(n);
        long_link = null;
        if (pax_path) |n| gpa.free(n);
        pax_path = null;
        pax_size = null;
    }
}

// ---------------------------------------------------------------------------
// zip

fn dosTime(date: u16, time: u16) i64 {
    const y: i32 = 1980 + @as(i32, date >> 9);
    const m: u8 = @intCast(@max(1, @min(12, (date >> 5) & 15)));
    const d: u8 = @intCast(@max(1, date & 31));
    const days = timefmt.daysFromCivil(y, m, d);
    return days * 86400 + @as(i64, time >> 11) * 3600 + @as(i64, (time >> 5) & 63) * 60 + @as(i64, time & 31) * 2;
}

fn listZip(o: *Out, data: []const u8, cancel: *const std.atomic.Value(bool)) !void {
    if (data.len < 22) return error.Invalid;
    // find the end of central directory record
    var eocd: ?usize = null;
    var i: usize = data.len - 22;
    const lim = if (data.len > 65557) data.len - 65557 else 0;
    while (true) {
        if (std.mem.eql(u8, data[i..][0..4], "PK\x05\x06")) {
            eocd = i;
            break;
        }
        if (i == lim) break;
        i -= 1;
    }
    const e = eocd orelse return error.Invalid;
    var count: u64 = std.mem.readInt(u16, data[e + 10 ..][0..2], .little);
    var cd_off: u64 = std.mem.readInt(u32, data[e + 16 ..][0..4], .little);
    // zip64
    if (e >= 20 and std.mem.eql(u8, data[e - 20 ..][0..4], "PK\x06\x07")) {
        const z64 = std.mem.readInt(u64, data[e - 20 + 8 ..][0..8], .little);
        if (z64 + 56 <= data.len and std.mem.eql(u8, data[@intCast(z64)..][0..4], "PK\x06\x06")) {
            const zp: usize = @intCast(z64);
            count = std.mem.readInt(u64, data[zp + 32 ..][0..8], .little);
            cd_off = std.mem.readInt(u64, data[zp + 48 ..][0..8], .little);
        }
    }
    var p: usize = @intCast(@min(cd_off, data.len));
    var n: u64 = 0;
    while (n < count and p + 46 <= data.len) : (n += 1) {
        if (n % 256 == 0 and cancel.load(.monotonic)) return error.Cancelled;
        if (!std.mem.eql(u8, data[p..][0..4], "PK\x01\x02")) return error.Invalid;
        const made_by = data[p + 5];
        const mtime = std.mem.readInt(u16, data[p + 12 ..][0..2], .little);
        const mdate = std.mem.readInt(u16, data[p + 14 ..][0..2], .little);
        var usize_: u64 = std.mem.readInt(u32, data[p + 24 ..][0..4], .little);
        const nlen = std.mem.readInt(u16, data[p + 28 ..][0..2], .little);
        const xlen = std.mem.readInt(u16, data[p + 30 ..][0..2], .little);
        const clen = std.mem.readInt(u16, data[p + 32 ..][0..2], .little);
        const ext = std.mem.readInt(u32, data[p + 38 ..][0..4], .little);
        if (p + 46 + nlen + xlen > data.len) return error.Invalid;
        const name = data[p + 46 .. p + 46 + nlen];
        if (usize_ == 0xFFFF_FFFF) {
            // zip64 extended information extra field
            var x = p + 46 + nlen;
            const xend = x + xlen;
            while (x + 4 <= xend) {
                const id = std.mem.readInt(u16, data[x..][0..2], .little);
                const sz = std.mem.readInt(u16, data[x + 2 ..][0..2], .little);
                if (id == 1 and sz >= 8) usize_ = std.mem.readInt(u64, data[x + 4 ..][0..8], .little);
                x += 4 + sz;
            }
        }
        var mode: u32 = if (made_by == 3) ext >> 16 else 0;
        const is_dir = (name.len > 0 and name[name.len - 1] == '/') or (mode & 0o170000) == 0o040000;
        const is_link = (mode & 0o170000) == 0o120000;
        if (mode & 0o7777 == 0) mode = if (is_dir) 0o755 else 0o644;
        try o.entry(name, if (is_dir) 'd' else if (is_link) 'l' else '-', mode & 0o7777, usize_, dosTime(mdate, mtime), null);
        p += 46 + nlen + xlen + clen;
    }
}

// ---------------------------------------------------------------------------
// ar / deb

fn listAr(gpa: Allocator, o: *Out, body: *Out, data: []const u8, cancel: *const std.atomic.Value(bool)) !void {
    var p: usize = 8;
    var long_names: []const u8 = "";
    var control: ?[]u8 = null;
    defer if (control) |c| gpa.free(c);
    var data_tar: ?struct { off: usize, len: usize } = null;
    var members: Out = .{ .gpa = gpa };
    defer members.buf.deinit(gpa);
    var sb: [32]u8 = undefined;
    while (p + 60 <= data.len) {
        if (cancel.load(.monotonic)) return error.Cancelled;
        const h = data[p .. p + 60];
        var mname = std.mem.trimEnd(u8, h[0..16], " ");
        const size = std.fmt.parseInt(u64, std.mem.trim(u8, h[48..58], " "), 10) catch break;
        const mtime = std.fmt.parseInt(i64, std.mem.trim(u8, h[16..28], " "), 10) catch 0;
        const mode = std.fmt.parseInt(u32, std.mem.trim(u8, h[40..48], " "), 8) catch 0o644;
        var off = p + 60;
        var len: usize = @intCast(@min(size, data.len - off));
        if (std.mem.eql(u8, mname, "//")) {
            long_names = data[off .. off + len];
        } else if (std.mem.startsWith(u8, mname, "#1/")) {
            // BSD: name follows the header
            const nl = std.fmt.parseInt(usize, mname[3..], 10) catch 0;
            if (off + nl <= data.len) {
                mname = trimNul(data[off .. off + nl]);
                off += nl;
                len -|= nl;
            }
        } else if (mname.len > 1 and mname[0] == '/' and std.ascii.isDigit(mname[1])) {
            const idx = std.fmt.parseInt(usize, mname[1..], 10) catch 0;
            if (idx < long_names.len) {
                const end = std.mem.findScalarPos(u8, long_names, idx, '\n') orelse long_names.len;
                mname = std.mem.trimEnd(u8, long_names[idx..end], "/");
            }
        } else if (mname.len > 0 and mname[mname.len - 1] == '/') {
            mname = mname[0 .. mname.len - 1];
        }
        if (!std.mem.eql(u8, mname, "//") and !std.mem.eql(u8, mname, "/") and mname.len > 0) {
            try members.entry(mname, '-', mode & 0o7777, size, mtime, null);
            const member = data[off .. off + len];
            if (std.mem.startsWith(u8, mname, "control.tar")) {
                if (memberReader(gpa, member)) |dec_v| {
                    var dec = dec_v;
                    defer dec.deinit(gpa);
                    var cap: Capture = .{ .name = "control" };
                    var tmp: Out = .{ .gpa = gpa };
                    defer tmp.buf.deinit(gpa);
                    listTar(&tmp, dec.reader(), cancel, &cap) catch {};
                    control = cap.data;
                }
            } else if (std.mem.startsWith(u8, mname, "data.tar")) {
                data_tar = .{ .off = off, .len = len };
            }
        }
        p = off + len + (len & 1);
    }
    if (control != null or data_tar != null) {
        // Debian package
        try o.print("\x1b[1mDebian package\x1b[0m, {s}\n\n", .{util.humanReadable(&sb, data.len, .{})});
        if (control) |c| {
            var it = std.mem.splitScalar(u8, c, '\n');
            while (it.next()) |line| {
                if (line.len == 0) continue;
                if (line[0] != ' ' and line[0] != '\t') {
                    if (std.mem.findScalar(u8, line, ':')) |colon| {
                        try o.print("\x1b[1;33m{s}\x1b[0m{s}\n", .{ line[0 .. colon + 1], line[colon + 1 ..] });
                        continue;
                    }
                }
                try o.print("{s}\n", .{line});
            }
            try o.print("\n", .{});
        }
        if (data_tar) |dt| {
            const member = data[dt.off .. dt.off + dt.len];
            if (memberReader(gpa, member)) |dec_v| {
                var dec = dec_v;
                defer dec.deinit(gpa);
                listTar(body, dec.reader(), cancel, null) catch {};
                try o.print("\x1b[1mFiles\x1b[0m: {d}, {s}\n\n", .{ body.files, util.humanReadable(&sb, body.total, .{}) });
            }
        }
        return;
    }
    try o.print("\x1b[1mar archive\x1b[0m: {d} members, {s}\n\n", .{ members.files, util.humanReadable(&sb, members.total, .{}) });
    try body.buf.appendSlice(gpa, members.buf.items);
    body.entries = members.entries;
    body.truncated = members.truncated;
}

/// Reader for an (optionally compressed) tar member of an ar archive.
const MemberReader = struct {
    fixed: std.Io.Reader = undefined,
    dec: ?*Decomp = null,

    fn reader(m: *MemberReader) *std.Io.Reader {
        if (m.dec) |d| return d.reader();
        return &m.fixed;
    }

    fn deinit(m: *MemberReader, gpa: Allocator) void {
        if (m.dec) |d| d.deinit(gpa);
    }
};

fn memberReader(gpa: Allocator, member: []const u8) ?MemberReader {
    const fmt: ?Fmt = if (std.mem.startsWith(u8, member, "\x1f\x8b")) .gzip else if (std.mem.startsWith(u8, member, "\xFD7zXZ\x00")) .xz else if (std.mem.startsWith(u8, member, "\x28\xB5\x2F\xFD")) .zstd else null;
    if (fmt) |f| {
        const d = Decomp.init(gpa, f, member) catch return null;
        return .{ .dec = d };
    }
    return .{ .fixed = .fixed(member) };
}

// ---------------------------------------------------------------------------
// RAR 5 (file names only; headers are not compressed)

fn readVint(data: []const u8, p: *usize) ?u64 {
    var v: u64 = 0;
    var shift: u6 = 0;
    while (p.* < data.len) {
        const b = data[p.*];
        p.* += 1;
        v |= @as(u64, b & 0x7F) << shift;
        if (b & 0x80 == 0) return v;
        if (shift >= 56) return null;
        shift += 7;
    }
    return null;
}

fn listRar5(o: *Out, data: []const u8) !void {
    if (!std.mem.startsWith(u8, data, "Rar!\x1a\x07\x01\x00")) return;
    var p: usize = 8;
    var n: usize = 0;
    try o.print("\n", .{});
    while (p + 7 < data.len and n < max_entries) {
        p += 4; // crc
        const hsize = readVint(data, &p) orelse return;
        const hstart = p;
        const htype = readVint(data, &p) orelse return;
        const hflags = readVint(data, &p) orelse return;
        var extra: u64 = 0;
        var dsize: u64 = 0;
        if (hflags & 1 != 0) extra = readVint(data, &p) orelse return;
        if (hflags & 2 != 0) dsize = readVint(data, &p) orelse return;
        _ = extra;
        if (htype == 2) {
            // file header
            const fflags = readVint(data, &p) orelse return;
            const unp = readVint(data, &p) orelse return;
            _ = readVint(data, &p) orelse return; // attributes
            var mtime: i64 = 0;
            if (fflags & 2 != 0) {
                if (p + 4 > data.len) return;
                mtime = std.mem.readInt(u32, data[p..][0..4], .little);
                p += 4;
            }
            if (fflags & 4 != 0) p += 4;
            _ = readVint(data, &p) orelse return; // compression info
            _ = readVint(data, &p) orelse return; // host os
            const nl = readVint(data, &p) orelse return;
            if (p + nl > data.len) return;
            const name = data[p..@intCast(p + nl)];
            const is_dir = fflags & 1 != 0;
            try o.entry(name, if (is_dir) 'd' else '-', if (is_dir) 0o755 else 0o644, unp, mtime, null);
            n += 1;
        } else if (htype == 5) break;
        p = @intCast(hstart + hsize + dsize);
    }
}

test "tar listing" {
    const gpa = std.testing.allocator;
    var hdr: [1536]u8 = @splat(0);
    @memcpy(hdr[0..9], "hello.txt");
    @memcpy(hdr[100..107], "0000644");
    @memcpy(hdr[124..135], "00000000005");
    @memcpy(hdr[136..147], "14000000000");
    hdr[156] = '0';
    @memcpy(hdr[257..263], "ustar\x00");
    @memcpy(hdr[263..265], "00");
    @memset(hdr[148..156], ' ');
    var sum: u32 = 0;
    for (hdr[0..512]) |c| sum += c;
    _ = std.fmt.bufPrint(hdr[148..155], "{o:0>6}\x00", .{sum}) catch unreachable;
    @memcpy(hdr[512..517], "hello");
    try std.testing.expectEqual(Fmt.tar, detect(&hdr, "x.tar").?);
    var o: Out = .{ .gpa = gpa };
    defer o.buf.deinit(gpa);
    var in: std.Io.Reader = .fixed(&hdr);
    var cancel = std.atomic.Value(bool).init(false);
    try listTar(&o, &in, &cancel, null);
    try std.testing.expectEqual(@as(usize, 1), o.files);
    try std.testing.expect(std.mem.find(u8, o.buf.items, "hello.txt") != null);
    try std.testing.expect(std.mem.find(u8, o.buf.items, "-rw-r--r--") != null);
}
