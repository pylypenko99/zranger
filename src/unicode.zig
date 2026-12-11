//! UTF-8 helpers, terminal display width (wcwidth) and simple case folding.
const std = @import("std");

const Range = struct { u21, u21 };

/// Zero-width code points: combining marks, format characters, variation
/// selectors.  Sorted, non-overlapping.
const zero_width = [_]Range{
    .{ 0x0300, 0x036F }, .{ 0x0483, 0x0489 }, .{ 0x0591, 0x05BD }, .{ 0x05BF, 0x05BF },
    .{ 0x05C1, 0x05C2 }, .{ 0x05C4, 0x05C5 }, .{ 0x05C7, 0x05C7 }, .{ 0x0610, 0x061A },
    .{ 0x061C, 0x061C }, .{ 0x064B, 0x065F }, .{ 0x0670, 0x0670 }, .{ 0x06D6, 0x06DC },
    .{ 0x06DF, 0x06E4 }, .{ 0x06E7, 0x06E8 }, .{ 0x06EA, 0x06ED }, .{ 0x0711, 0x0711 },
    .{ 0x0730, 0x074A }, .{ 0x07A6, 0x07B0 }, .{ 0x07EB, 0x07F3 }, .{ 0x07FD, 0x07FD },
    .{ 0x0816, 0x0819 }, .{ 0x081B, 0x0823 }, .{ 0x0825, 0x0827 }, .{ 0x0829, 0x082D },
    .{ 0x0859, 0x085B }, .{ 0x0898, 0x089F }, .{ 0x08CA, 0x08E1 }, .{ 0x08E3, 0x0902 },
    .{ 0x093A, 0x093A }, .{ 0x093C, 0x093C }, .{ 0x0941, 0x0948 }, .{ 0x094D, 0x094D },
    .{ 0x0951, 0x0957 }, .{ 0x0962, 0x0963 }, .{ 0x0981, 0x0981 }, .{ 0x09BC, 0x09BC },
    .{ 0x09C1, 0x09C4 }, .{ 0x09CD, 0x09CD }, .{ 0x09E2, 0x09E3 }, .{ 0x09FE, 0x09FE },
    .{ 0x0A01, 0x0A02 }, .{ 0x0A3C, 0x0A3C }, .{ 0x0A41, 0x0A42 }, .{ 0x0A47, 0x0A48 },
    .{ 0x0A4B, 0x0A4D }, .{ 0x0A51, 0x0A51 }, .{ 0x0A70, 0x0A71 }, .{ 0x0A75, 0x0A75 },
    .{ 0x0A81, 0x0A82 }, .{ 0x0ABC, 0x0ABC }, .{ 0x0AC1, 0x0AC5 }, .{ 0x0AC7, 0x0AC8 },
    .{ 0x0ACD, 0x0ACD }, .{ 0x0AE2, 0x0AE3 }, .{ 0x0AFA, 0x0AFF }, .{ 0x0B01, 0x0B01 },
    .{ 0x0B3C, 0x0B3C }, .{ 0x0B3F, 0x0B3F }, .{ 0x0B41, 0x0B44 }, .{ 0x0B4D, 0x0B4D },
    .{ 0x0B55, 0x0B56 }, .{ 0x0B62, 0x0B63 }, .{ 0x0B82, 0x0B82 }, .{ 0x0BC0, 0x0BC0 },
    .{ 0x0BCD, 0x0BCD }, .{ 0x0C00, 0x0C00 }, .{ 0x0C04, 0x0C04 }, .{ 0x0C3C, 0x0C3C },
    .{ 0x0C3E, 0x0C40 }, .{ 0x0C46, 0x0C48 }, .{ 0x0C4A, 0x0C4D }, .{ 0x0C55, 0x0C56 },
    .{ 0x0C62, 0x0C63 }, .{ 0x0C81, 0x0C81 }, .{ 0x0CBC, 0x0CBC }, .{ 0x0CBF, 0x0CBF },
    .{ 0x0CC6, 0x0CC6 }, .{ 0x0CCC, 0x0CCD }, .{ 0x0CE2, 0x0CE3 }, .{ 0x0D00, 0x0D01 },
    .{ 0x0D3B, 0x0D3C }, .{ 0x0D41, 0x0D44 }, .{ 0x0D4D, 0x0D4D }, .{ 0x0D62, 0x0D63 },
    .{ 0x0D81, 0x0D81 }, .{ 0x0DCA, 0x0DCA }, .{ 0x0DD2, 0x0DD4 }, .{ 0x0DD6, 0x0DD6 },
    .{ 0x0E31, 0x0E31 }, .{ 0x0E34, 0x0E3A }, .{ 0x0E47, 0x0E4E }, .{ 0x0EB1, 0x0EB1 },
    .{ 0x0EB4, 0x0EBC }, .{ 0x0EC8, 0x0ECE }, .{ 0x0F18, 0x0F19 }, .{ 0x0F35, 0x0F35 },
    .{ 0x0F37, 0x0F37 }, .{ 0x0F39, 0x0F39 }, .{ 0x0F71, 0x0F7E }, .{ 0x0F80, 0x0F84 },
    .{ 0x0F86, 0x0F87 }, .{ 0x0F8D, 0x0FBC }, .{ 0x0FC6, 0x0FC6 }, .{ 0x102D, 0x1030 },
    .{ 0x1032, 0x1037 }, .{ 0x1039, 0x103A }, .{ 0x103D, 0x103E }, .{ 0x1058, 0x1059 },
    .{ 0x105E, 0x1060 }, .{ 0x1071, 0x1074 }, .{ 0x1082, 0x1082 }, .{ 0x1085, 0x1086 },
    .{ 0x108D, 0x108D }, .{ 0x109D, 0x109D }, .{ 0x1160, 0x11FF }, .{ 0x135D, 0x135F },
    .{ 0x1712, 0x1714 }, .{ 0x1732, 0x1733 }, .{ 0x1752, 0x1753 }, .{ 0x1772, 0x1773 },
    .{ 0x17B4, 0x17B5 }, .{ 0x17B7, 0x17BD }, .{ 0x17C6, 0x17C6 }, .{ 0x17C9, 0x17D3 },
    .{ 0x17DD, 0x17DD }, .{ 0x180B, 0x180F }, .{ 0x1885, 0x1886 }, .{ 0x18A9, 0x18A9 },
    .{ 0x1920, 0x1922 }, .{ 0x1927, 0x1928 }, .{ 0x1932, 0x1932 }, .{ 0x1939, 0x193B },
    .{ 0x1A17, 0x1A18 }, .{ 0x1A1B, 0x1A1B }, .{ 0x1A56, 0x1A56 }, .{ 0x1A58, 0x1A5E },
    .{ 0x1A60, 0x1A60 }, .{ 0x1A62, 0x1A62 }, .{ 0x1A65, 0x1A6C }, .{ 0x1A73, 0x1A7C },
    .{ 0x1A7F, 0x1A7F }, .{ 0x1AB0, 0x1ACE }, .{ 0x1B00, 0x1B03 }, .{ 0x1B34, 0x1B34 },
    .{ 0x1B36, 0x1B3A }, .{ 0x1B3C, 0x1B3C }, .{ 0x1B42, 0x1B42 }, .{ 0x1B6B, 0x1B73 },
    .{ 0x1B80, 0x1B81 }, .{ 0x1BA2, 0x1BA5 }, .{ 0x1BA8, 0x1BA9 }, .{ 0x1BAB, 0x1BAD },
    .{ 0x1BE6, 0x1BE6 }, .{ 0x1BE8, 0x1BE9 }, .{ 0x1BED, 0x1BED }, .{ 0x1BEF, 0x1BF1 },
    .{ 0x1C2C, 0x1C33 }, .{ 0x1C36, 0x1C37 }, .{ 0x1CD0, 0x1CD2 }, .{ 0x1CD4, 0x1CE0 },
    .{ 0x1CE2, 0x1CE8 }, .{ 0x1CED, 0x1CED }, .{ 0x1CF4, 0x1CF4 }, .{ 0x1CF8, 0x1CF9 },
    .{ 0x1DC0, 0x1DFF }, .{ 0x200B, 0x200F }, .{ 0x202A, 0x202E }, .{ 0x2060, 0x2064 },
    .{ 0x206A, 0x206F }, .{ 0x20D0, 0x20F0 }, .{ 0x2CEF, 0x2CF1 }, .{ 0x2D7F, 0x2D7F },
    .{ 0x2DE0, 0x2DFF }, .{ 0x302A, 0x302D }, .{ 0x3099, 0x309A }, .{ 0xA66F, 0xA672 },
    .{ 0xA674, 0xA67D }, .{ 0xA69E, 0xA69F }, .{ 0xA6F0, 0xA6F1 }, .{ 0xA802, 0xA802 },
    .{ 0xA806, 0xA806 }, .{ 0xA80B, 0xA80B }, .{ 0xA825, 0xA826 }, .{ 0xA82C, 0xA82C },
    .{ 0xA8C4, 0xA8C5 }, .{ 0xA8E0, 0xA8F1 }, .{ 0xA8FF, 0xA8FF }, .{ 0xA926, 0xA92D },
    .{ 0xA947, 0xA951 }, .{ 0xA980, 0xA982 }, .{ 0xA9B3, 0xA9B3 }, .{ 0xA9B6, 0xA9B9 },
    .{ 0xA9BC, 0xA9BD }, .{ 0xA9E5, 0xA9E5 }, .{ 0xAA29, 0xAA2E }, .{ 0xAA31, 0xAA32 },
    .{ 0xAA35, 0xAA36 }, .{ 0xAA43, 0xAA43 }, .{ 0xAA4C, 0xAA4C }, .{ 0xAA7C, 0xAA7C },
    .{ 0xAAB0, 0xAAB0 }, .{ 0xAAB2, 0xAAB4 }, .{ 0xAAB7, 0xAAB8 }, .{ 0xAABE, 0xAABF },
    .{ 0xAAC1, 0xAAC1 }, .{ 0xAAEC, 0xAAED }, .{ 0xAAF6, 0xAAF6 }, .{ 0xABE5, 0xABE5 },
    .{ 0xABE8, 0xABE8 }, .{ 0xABED, 0xABED }, .{ 0xD7B0, 0xD7FF }, .{ 0xFB1E, 0xFB1E },
    .{ 0xFE00, 0xFE0F }, .{ 0xFE20, 0xFE2F }, .{ 0xFEFF, 0xFEFF }, .{ 0xFFF9, 0xFFFB },
    .{ 0x101FD, 0x101FD }, .{ 0x102E0, 0x102E0 }, .{ 0x10376, 0x1037A }, .{ 0x10A01, 0x10A0F },
    .{ 0x10A38, 0x10A3F }, .{ 0x10AE5, 0x10AE6 }, .{ 0x10D24, 0x10D27 }, .{ 0x10EAB, 0x10EAC },
    .{ 0x10F46, 0x10F50 }, .{ 0x11001, 0x11001 }, .{ 0x11038, 0x11046 }, .{ 0x1107F, 0x11081 },
    .{ 0x110B3, 0x110B6 }, .{ 0x110B9, 0x110BA }, .{ 0x11100, 0x11102 }, .{ 0x11127, 0x1112B },
    .{ 0x1112D, 0x11134 }, .{ 0x11173, 0x11173 }, .{ 0x11180, 0x11181 }, .{ 0x111B6, 0x111BE },
    .{ 0x16AF0, 0x16AF4 }, .{ 0x16B30, 0x16B36 }, .{ 0x16F8F, 0x16F92 }, .{ 0x1BC9D, 0x1BC9E },
    .{ 0x1CF00, 0x1CF46 }, .{ 0x1D167, 0x1D169 }, .{ 0x1D173, 0x1D182 }, .{ 0x1D185, 0x1D18B },
    .{ 0x1D1AA, 0x1D1AD }, .{ 0x1D242, 0x1D244 }, .{ 0x1E000, 0x1E02A }, .{ 0x1E130, 0x1E136 },
    .{ 0x1E2EC, 0x1E2EF }, .{ 0x1E8D0, 0x1E8D6 }, .{ 0x1E944, 0x1E94A }, .{ 0xE0001, 0xE0001 },
    .{ 0xE0020, 0xE007F }, .{ 0xE0100, 0xE01EF },
};

/// East Asian Wide / Fullwidth and emoji presentation code points.
const wide = [_]Range{
    .{ 0x1100, 0x115F },   .{ 0x231A, 0x231B },   .{ 0x2329, 0x232A },   .{ 0x23E9, 0x23EC },
    .{ 0x23F0, 0x23F0 },   .{ 0x23F3, 0x23F3 },   .{ 0x25FD, 0x25FE },   .{ 0x2614, 0x2615 },
    .{ 0x2648, 0x2653 },   .{ 0x267F, 0x267F },   .{ 0x2693, 0x2693 },   .{ 0x26A1, 0x26A1 },
    .{ 0x26AA, 0x26AB },   .{ 0x26BD, 0x26BE },   .{ 0x26C4, 0x26C5 },   .{ 0x26CE, 0x26CE },
    .{ 0x26D4, 0x26D4 },   .{ 0x26EA, 0x26EA },   .{ 0x26F2, 0x26F3 },   .{ 0x26F5, 0x26F5 },
    .{ 0x26FA, 0x26FA },   .{ 0x26FD, 0x26FD },   .{ 0x2705, 0x2705 },   .{ 0x270A, 0x270B },
    .{ 0x2728, 0x2728 },   .{ 0x274C, 0x274C },   .{ 0x274E, 0x274E },   .{ 0x2753, 0x2755 },
    .{ 0x2757, 0x2757 },   .{ 0x2795, 0x2797 },   .{ 0x27B0, 0x27B0 },   .{ 0x27BF, 0x27BF },
    .{ 0x2B1B, 0x2B1C },   .{ 0x2B50, 0x2B50 },   .{ 0x2B55, 0x2B55 },   .{ 0x2E80, 0x2E99 },
    .{ 0x2E9B, 0x2EF3 },   .{ 0x2F00, 0x2FD5 },   .{ 0x2FF0, 0x2FFB },   .{ 0x3000, 0x303E },
    .{ 0x3041, 0x3096 },   .{ 0x309B, 0x30FF },   .{ 0x3105, 0x312F },   .{ 0x3131, 0x318E },
    .{ 0x3190, 0x31E3 },   .{ 0x31F0, 0x321E },   .{ 0x3220, 0x3247 },   .{ 0x3250, 0x4DBF },
    .{ 0x4E00, 0xA48C },   .{ 0xA490, 0xA4C6 },   .{ 0xA960, 0xA97C },   .{ 0xAC00, 0xD7A3 },
    .{ 0xF900, 0xFAFF },   .{ 0xFE10, 0xFE19 },   .{ 0xFE30, 0xFE52 },   .{ 0xFE54, 0xFE66 },
    .{ 0xFE68, 0xFE6B },   .{ 0xFF01, 0xFF60 },   .{ 0xFFE0, 0xFFE6 },   .{ 0x16FE0, 0x16FE4 },
    .{ 0x16FF0, 0x16FF1 }, .{ 0x17000, 0x187F7 }, .{ 0x18800, 0x18CD5 }, .{ 0x18D00, 0x18D08 },
    .{ 0x1AFF0, 0x1AFFE }, .{ 0x1B000, 0x1B122 }, .{ 0x1B150, 0x1B152 }, .{ 0x1B164, 0x1B167 },
    .{ 0x1B170, 0x1B2FB }, .{ 0x1F004, 0x1F004 }, .{ 0x1F0CF, 0x1F0CF }, .{ 0x1F18E, 0x1F18E },
    .{ 0x1F191, 0x1F19A }, .{ 0x1F200, 0x1F202 }, .{ 0x1F210, 0x1F23B }, .{ 0x1F240, 0x1F248 },
    .{ 0x1F250, 0x1F251 }, .{ 0x1F260, 0x1F265 }, .{ 0x1F300, 0x1F320 }, .{ 0x1F32D, 0x1F335 },
    .{ 0x1F337, 0x1F37C }, .{ 0x1F37E, 0x1F393 }, .{ 0x1F3A0, 0x1F3CA }, .{ 0x1F3CF, 0x1F3D3 },
    .{ 0x1F3E0, 0x1F3F0 }, .{ 0x1F3F4, 0x1F3F4 }, .{ 0x1F3F8, 0x1F43E }, .{ 0x1F440, 0x1F440 },
    .{ 0x1F442, 0x1F4FC }, .{ 0x1F4FF, 0x1F53D }, .{ 0x1F54B, 0x1F54E }, .{ 0x1F550, 0x1F567 },
    .{ 0x1F57A, 0x1F57A }, .{ 0x1F595, 0x1F596 }, .{ 0x1F5A4, 0x1F5A4 }, .{ 0x1F5FB, 0x1F64F },
    .{ 0x1F680, 0x1F6C5 }, .{ 0x1F6CC, 0x1F6CC }, .{ 0x1F6D0, 0x1F6D2 }, .{ 0x1F6D5, 0x1F6D7 },
    .{ 0x1F6DC, 0x1F6DF }, .{ 0x1F6EB, 0x1F6EC }, .{ 0x1F6F4, 0x1F6FC }, .{ 0x1F7E0, 0x1F7EB },
    .{ 0x1F7F0, 0x1F7F0 }, .{ 0x1F90C, 0x1F93A }, .{ 0x1F93C, 0x1F945 }, .{ 0x1F947, 0x1F9FF },
    .{ 0x1FA70, 0x1FA7C }, .{ 0x1FA80, 0x1FA88 }, .{ 0x1FA90, 0x1FABD }, .{ 0x1FABF, 0x1FAC5 },
    .{ 0x1FACE, 0x1FADB }, .{ 0x1FAE0, 0x1FAE8 }, .{ 0x1FAF0, 0x1FAF8 }, .{ 0x20000, 0x2FFFD },
    .{ 0x30000, 0x3FFFD },
};

fn inTable(cp: u21, table: []const Range) bool {
    if (cp < table[0][0] or cp > table[table.len - 1][1]) return false;
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp > table[mid][1]) {
            lo = mid + 1;
        } else if (cp < table[mid][0]) {
            hi = mid;
        } else return true;
    }
    return false;
}

/// Number of terminal columns used by a code point: 0, 1 or 2.
/// Control characters report 1 because they are rendered as a placeholder.
pub fn cpWidth(cp: u21) u2 {
    if (cp < 0x300) return 1;
    if (inTable(cp, &zero_width)) return 0;
    if (cp >= 0x1100 and inTable(cp, &wide)) return 2;
    return 1;
}

pub fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7F and cp < 0xA0);
}

/// Decodes one code point at `s[i..]`. Invalid sequences decode as U+FFFD with
/// a length of 1 so that iteration always makes progress.
pub fn decode(s: []const u8, i: usize) struct { cp: u21, len: u3 } {
    const b0 = s[i];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (i + len > s.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(s[i .. i + len]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = len };
}

pub const Iterator = struct {
    s: []const u8,
    i: usize = 0,

    pub fn next(it: *Iterator) ?u21 {
        if (it.i >= it.s.len) return null;
        const d = decode(it.s, it.i);
        it.i += d.len;
        return d.cp;
    }
};

/// Display width of a UTF-8 string.
pub fn width(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x80) {
            w += 1;
            i += 1;
            continue;
        }
        const d = decode(s, i);
        w += cpWidth(d.cp);
        i += d.len;
    }
    return w;
}

/// Returns the longest prefix of `s` whose display width is <= `max`.
pub fn truncate(s: []const u8, max: usize) []const u8 {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const d = decode(s, i);
        const cw = cpWidth(d.cp);
        if (w + cw > max) break;
        w += cw;
        i += d.len;
    }
    return s[0..i];
}

/// Returns the suffix of `s` that fits into `max` columns.
pub fn truncateLeft(s: []const u8, max: usize) []const u8 {
    const total = width(s);
    if (total <= max) return s;
    var skip = total - max;
    var i: usize = 0;
    while (i < s.len and skip > 0) {
        const d = decode(s, i);
        const cw = cpWidth(d.cp);
        i += d.len;
        if (cw >= skip) {
            skip = 0;
        } else skip -= cw;
    }
    // skip trailing zero-width marks of the dropped char
    while (i < s.len) {
        const d = decode(s, i);
        if (cpWidth(d.cp) != 0) break;
        i += d.len;
    }
    return s[i..];
}

/// Byte offset of the code point that starts at display column `col`.
pub fn byteOffsetOfColumn(s: []const u8, col: usize) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len and w < col) {
        const d = decode(s, i);
        w += cpWidth(d.cp);
        i += d.len;
    }
    return i;
}

/// Number of code points in a string.
pub fn cpCount(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) i += decode(s, i).len;
    return n;
}

/// Byte index of the n-th code point (clamped to s.len).
pub fn cpIndex(s: []const u8, n: usize) usize {
    var i: usize = 0;
    var k: usize = 0;
    while (i < s.len and k < n) : (k += 1) i += decode(s, i).len;
    return i;
}

/// Simple lowercase mapping covering Latin, Greek, Cyrillic and Armenian.
pub fn toLower(cp: u21) u21 {
    if (cp < 0x80) {
        return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
    }
    switch (cp) {
        0xC0...0xD6, 0xD8...0xDE => return cp + 32,
        0x100...0x12F, 0x132...0x137, 0x14A...0x177, 0x1E00...0x1E95, 0x1EA0...0x1EFF => return cp | 1,
        0x130 => return 'i',
        0x139...0x148, 0x179...0x17E => return if (cp & 1 == 1) cp + 1 else cp,
        0x178 => return 0xFF,
        0x386 => return 0x3AC,
        0x388...0x38A => return cp + 37,
        0x38C => return 0x3CC,
        0x38E...0x38F => return cp + 63,
        0x391...0x3A1, 0x3A3...0x3AB => return cp + 32,
        0x400...0x40F => return cp + 80,
        0x410...0x42F => return cp + 32,
        0x460...0x481, 0x48A...0x4BF, 0x4D0...0x52F => return cp | 1,
        0x4C0 => return 0x4CF,
        0x4C1...0x4CE => return if (cp & 1 == 1) cp + 1 else cp,
        0x531...0x556 => return cp + 48,
        0x10A0...0x10C5 => return cp + 7264,
        0xFF21...0xFF3A => return cp + 32,
        else => return cp,
    }
}

pub fn toUpper(cp: u21) u21 {
    if (cp < 0x80) {
        return if (cp >= 'a' and cp <= 'z') cp - 32 else cp;
    }
    switch (cp) {
        0xE0...0xF6, 0xF8...0xFE => return cp - 32,
        0xFF => return 0x178,
        0x101...0x12F, 0x133...0x137, 0x14B...0x177, 0x1E01...0x1E95, 0x1EA1...0x1EFF => return if (cp & 1 == 1) cp - 1 else cp,
        0x13A...0x148, 0x17A...0x17E => return if (cp & 1 == 0) cp - 1 else cp,
        0x3AC => return 0x386,
        0x3AD...0x3AF => return cp - 37,
        0x3CC => return 0x38C,
        0x3CD...0x3CE => return cp - 63,
        0x3B1...0x3C1, 0x3C3...0x3CB => return cp - 32,
        0x3C2 => return 0x3A3,
        0x430...0x44F => return cp - 32,
        0x450...0x45F => return cp - 80,
        0x461...0x481, 0x48B...0x4BF, 0x4D1...0x52F => return if (cp & 1 == 1) cp - 1 else cp,
        0x4CF => return 0x4C0,
        0x4C2...0x4CE => return if (cp & 1 == 0) cp - 1 else cp,
        0x561...0x586 => return cp - 48,
        0xFF41...0xFF5A => return cp - 32,
        else => return cp,
    }
}

pub fn isUpper(cp: u21) bool {
    return toLower(cp) != cp;
}

pub fn isLower(cp: u21) bool {
    return toUpper(cp) != cp;
}

/// Appends the lowercase form of `s` to `out`.
pub fn lowerAppend(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x80) {
            try out.append(gpa, if (b >= 'A' and b <= 'Z') b + 32 else b);
            i += 1;
            continue;
        }
        const d = decode(s, i);
        const l = toLower(d.cp);
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(l, &tmp) catch {
            try out.appendSlice(gpa, s[i .. i + d.len]);
            i += d.len;
            continue;
        };
        try out.appendSlice(gpa, tmp[0..n]);
        i += d.len;
    }
}

/// Returns a lowercase copy, or `s` itself when it contains no upper case.
pub fn lowerDup(gpa: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (!hasUpper(s)) return s;
    var out: std.ArrayList(u8) = .empty;
    try lowerAppend(gpa, &out, s);
    return out.toOwnedSlice(gpa);
}

pub fn hasUpper(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x80) {
            if (b >= 'A' and b <= 'Z') return true;
            i += 1;
            continue;
        }
        const d = decode(s, i);
        if (toLower(d.cp) != d.cp) return true;
        i += d.len;
    }
    return false;
}

pub fn encode(cp: u21, out: []u8) []u8 {
    const n = std.unicode.utf8Encode(cp, out) catch {
        out[0] = '?';
        return out[0..1];
    };
    return out[0..n];
}

/// Returns `true` if the buffer looks like valid UTF-8 text without NUL bytes.
/// A truncated multi-byte sequence at the very end is tolerated.
pub fn looksLikeText(buf: []const u8) bool {
    var i: usize = 0;
    var bad: usize = 0;
    while (i < buf.len) {
        const b = buf[i];
        if (b == 0) return false;
        if (b < 0x80) {
            if (b < 0x20 and b != '\n' and b != '\r' and b != '\t' and b != 0x0C and b != 0x1B and b != 0x08) bad += 1;
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch {
            bad += 1;
            i += 1;
            continue;
        };
        if (i + len > buf.len) break; // truncated at end
        _ = std.unicode.utf8Decode(buf[i .. i + len]) catch {
            bad += 1;
            i += 1;
            continue;
        };
        i += len;
    }
    // Allow a small fraction of junk (e.g. Latin-1 files).
    return bad * 20 <= buf.len;
}

test "width" {
    try std.testing.expectEqual(@as(usize, 5), width("hello"));
    try std.testing.expectEqual(@as(usize, 4), width("日本"));
    try std.testing.expectEqual(@as(usize, 6), width("Привіт"));
    try std.testing.expectEqual(@as(usize, 1), width("e\u{301}"));
    try std.testing.expectEqualStrings("日", truncate("日本", 3));
}

test "case" {
    try std.testing.expectEqual(@as(u21, 'а'), toLower('А'));
    try std.testing.expectEqual(@as(u21, 'ї'), toLower('Ї'));
    try std.testing.expectEqual(@as(u21, 'ґ'), toLower('Ґ'));
    try std.testing.expectEqual(@as(u21, 'є'), toLower('Є'));
    try std.testing.expectEqual(@as(u21, 'Ї'), toUpper('ї'));
    try std.testing.expect(hasUpper("aBc"));
    try std.testing.expect(!hasUpper("тест"));
}
