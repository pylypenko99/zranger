//! Console line editor (ranger's Console widget state): editing, history
//! with prefix search, word motions, kill/yank, transpose, completion cycling
//! and one-letter questions.
const std = @import("std");
const unicode = @import("unicode.zig");
const History = @import("history.zig").History;

pub const QuestionKind = enum { help, delete, trash, quit, generic };

pub const Question = struct {
    text: []u8,
    choices: []u8,
    kind: QuestionKind,
    /// Payload (e.g. the original command line to re-run on "y").
    payload: []u8 = &.{},
};

pub const Console = struct {
    gpa: std.mem.Allocator,
    visible: bool = false,
    prompt: []const u8 = ":",
    /// Owns the prompt text (callers pass temporary strings).
    prompt_buf: []u8 = &.{},
    line: std.ArrayList(u8) = .empty,
    /// Byte offset of the cursor in `line`.
    pos: usize = 0,
    copy: std.ArrayList(u8) = .empty,
    /// Persistent history (saved to disk).
    backup: History,
    /// Working history for the current session of the prompt.
    history: History,
    history_search: std.ArrayList(u8) = .empty,
    /// Completion candidates (index 0 = the original line).
    tab_list: ?std.ArrayList([]u8) = null,
    tab_index: usize = 0,
    allow_close: bool = false,
    questions: std.ArrayList(Question) = .empty,
    /// Horizontal scroll of the question text.
    qpos: usize = 0,

    pub fn init(gpa: std.mem.Allocator, max_history: ?usize) Console {
        return .{
            .gpa = gpa,
            .backup = .{ .maxlen = max_history, .unique = true },
            .history = .{ .maxlen = max_history, .unique = true },
        };
    }

    pub fn deinit(c: *Console) void {
        c.gpa.free(c.prompt_buf);
        c.line.deinit(c.gpa);
        c.copy.deinit(c.gpa);
        c.backup.deinit(c.gpa);
        c.history.deinit(c.gpa);
        c.history_search.deinit(c.gpa);
        c.clearTabs();
        for (c.questions.items) |q| c.freeQuestion(q);
        c.questions.deinit(c.gpa);
    }

    fn freeQuestion(c: *Console, q: Question) void {
        c.gpa.free(q.text);
        c.gpa.free(q.choices);
        c.gpa.free(q.payload);
    }

    pub fn text(c: *const Console) []const u8 {
        return c.line.items;
    }

    pub fn clearTabs(c: *Console) void {
        if (c.tab_list) |*l| {
            for (l.items) |s| c.gpa.free(s);
            l.deinit(c.gpa);
        }
        c.tab_list = null;
        c.tab_index = 0;
    }

    pub fn open(c: *Console, string: []const u8, prompt: ?[]const u8, position: ?usize) void {
        if (c.gpa.dupe(u8, prompt orelse ":")) |p| {
            c.gpa.free(c.prompt_buf);
            c.prompt_buf = p;
            c.prompt = p;
        } else |_| c.prompt = ":";
        c.allow_close = false;
        c.clearTabs();
        c.line.clearRetainingCapacity();
        c.line.appendSlice(c.gpa, string) catch {};
        c.pos = c.line.items.len;
        if (position) |p| c.pos = unicode.cpIndex(c.line.items, @min(unicode.cpCount(c.line.items), p));
        c.setSearch();
        c.backup.fastForward();
        c.history.deinit(c.gpa);
        c.history = c.backup.clone(c.gpa) catch .{ .maxlen = c.backup.maxlen, .unique = true };
        c.history.add(c.gpa, "") catch {};
        c.visible = true;
    }

    /// Closes the prompt, adding the line to the history.
    pub fn close(c: *Console) void {
        c.addToHistory();
        c.clearTabs();
        c.line.clearRetainingCapacity();
        c.pos = 0;
        c.visible = false;
    }

    fn setSearch(c: *Console) void {
        c.history_search.clearRetainingCapacity();
        c.history_search.appendSlice(c.gpa, c.line.items) catch {};
    }

    pub fn addToHistory(c: *Console) void {
        c.backup.fastForward();
        c.backup.add(c.gpa, c.line.items) catch {};
        c.history.deinit(c.gpa);
        c.history = c.backup.clone(c.gpa) catch .{ .maxlen = c.backup.maxlen, .unique = true };
    }

    pub fn setLine(c: *Console, s: []const u8) void {
        c.line.clearRetainingCapacity();
        c.line.appendSlice(c.gpa, s) catch {};
        c.pos = c.line.items.len;
    }

    /// Inserts typed text at the cursor.
    pub fn insert(c: *Console, s: []const u8) void {
        c.clearTabs();
        c.line.insertSlice(c.gpa, c.pos, s) catch return;
        c.pos += s.len;
        c.setSearch();
    }

    pub fn historyMove(c: *Console, n: isize) void {
        const cur = c.history.current() orelse return;
        const top = c.history.items.items[c.history.items.items.len - 1];
        if (!std.mem.eql(u8, c.line.items, cur) and !std.mem.eql(u8, c.line.items, top)) {
            c.history.modify(c.gpa, c.line.items, false) catch {};
        }
        if (c.history_search.items.len > 0) {
            _ = c.history.search(c.history_search.items, n);
        } else {
            _ = c.history.move(n);
        }
        const now = c.history.current() orelse return;
        if (!std.mem.eql(u8, c.line.items, now)) {
            const copy = c.gpa.dupe(u8, now) catch return;
            defer c.gpa.free(copy);
            c.setLine(copy);
        }
    }

    /// Cursor movement by characters: `right` relative, or absolute index
    /// (negative counts from the end, like ranger's move(right=-1, absolute=True)).
    pub fn moveChars(c: *Console, right: isize, absolute: bool) void {
        const n = unicode.cpCount(c.line.items);
        const cur = unicode.cpCount(c.line.items[0..c.pos]);
        var target: isize = undefined;
        if (absolute) {
            target = right;
            if (target < 0) target += @as(isize, @intCast(n)) + 1;
        } else {
            target = @as(isize, @intCast(cur)) + right;
        }
        target = std.math.clamp(target, 0, @as(isize, @intCast(n)));
        c.pos = unicode.cpIndex(c.line.items, @intCast(target));
    }

    /// ranger's Console.move_by_word (operates on code point indices).
    pub fn moveByWord(line: []const u8, position_cp: usize, direction: isize) usize {
        var starts: std.ArrayList(usize) = .empty;
        var buf: [1024]usize = undefined;
        var fba = std.heap.FixedBufferAllocator.init(std.mem.sliceAsBytes(&buf));
        const a = fba.allocator();
        var seen_ws = true;
        var current_word: ?usize = null;
        var inside = false;
        var i: usize = 0;
        var it = unicode.Iterator{ .s = line };
        while (it.next()) |cp| : (i += 1) {
            if (i == position_cp) {
                current_word = starts.items.len;
                if (!seen_ws) inside = true;
            }
            if (cp == ' ') {
                seen_ws = true;
            } else if (seen_ws) {
                seen_ws = false;
                starts.append(a, i) catch return position_cp;
            }
        }
        starts.append(a, i) catch return position_cp;
        var cw: isize = @intCast(current_word orelse starts.items.len);
        if (direction > 0 and inside) cw -= 1;
        if (direction < 0 and position_cp == i) cw -= 1;
        const nw = std.math.clamp(cw + direction, 0, @as(isize, @intCast(starts.items.len)) - 1);
        return starts.items[@intCast(nw)];
    }

    pub fn moveWord(c: *Console, direction: isize) void {
        const cur = unicode.cpCount(c.line.items[0..c.pos]);
        const np = moveByWord(c.line.items, cur, direction);
        c.pos = unicode.cpIndex(c.line.items, np);
    }

    /// delete(-1) = backspace, delete(0) = delete under cursor. Returns true
    /// if the console should close (backspace on an empty line).
    pub fn delete(c: *Console, mod: i32) bool {
        c.clearTabs();
        if (mod == -1 and c.pos == 0) {
            return c.line.items.len == 0;
        }
        const cur = unicode.cpCount(c.line.items[0..c.pos]);
        const n = unicode.cpCount(c.line.items);
        const left_cp: isize = @as(isize, @intCast(cur)) + mod;
        if (left_cp < 0) return false;
        const start = unicode.cpIndex(c.line.items, @intCast(left_cp));
        if (@as(usize, @intCast(left_cp)) >= n) return false;
        const end = unicode.cpIndex(c.line.items, @as(usize, @intCast(left_cp)) + 1);
        c.line.replaceRange(c.gpa, start, end - start, &.{}) catch {};
        c.pos = start;
        c.setSearch();
        return false;
    }

    fn isWordChar(cp: u21) bool {
        if (cp < 128) return std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_';
        return !unicode.isControl(cp) and cp != 0x3000 and cp != 0xA0;
    }

    pub fn deleteWord(c: *Console, backward: bool) void {
        if (c.line.items.len == 0) return;
        c.clearTabs();
        const cps = cpList(c.gpa, c.line.items) catch return;
        defer c.gpa.free(cps);
        const pos = unicode.cpCount(c.line.items[0..c.pos]);
        if (backward) {
            var i: isize = @as(isize, @intCast(pos)) - 2;
            while (i >= 0 and isWordChar(cps[@intCast(i)])) i -= 1;
            const from: usize = @intCast(i + 1);
            const b0 = unicode.cpIndex(c.line.items, from);
            c.setCopy(c.line.items[b0..c.pos]);
            c.line.replaceRange(c.gpa, b0, c.pos - b0, &.{}) catch {};
            c.pos = b0;
        } else {
            var i = pos + 1;
            while (i < cps.len and isWordChar(cps[i])) i += 1;
            const b1 = unicode.cpIndex(c.line.items, @min(i, cps.len));
            c.setCopy(c.line.items[c.pos..b1]);
            c.line.replaceRange(c.gpa, c.pos, b1 - c.pos, &.{}) catch {};
        }
        c.setSearch();
    }

    fn setCopy(c: *Console, s: []const u8) void {
        const tmp = c.gpa.dupe(u8, s) catch return;
        defer c.gpa.free(tmp);
        c.copy.clearRetainingCapacity();
        c.copy.appendSlice(c.gpa, tmp) catch {};
    }

    pub fn deleteRest(c: *Console, direction: i32) void {
        c.clearTabs();
        if (direction > 0) {
            c.setCopy(c.line.items[c.pos..]);
            c.line.shrinkRetainingCapacity(c.pos);
        } else {
            c.setCopy(c.line.items[0..c.pos]);
            c.line.replaceRange(c.gpa, 0, c.pos, &.{}) catch {};
            c.pos = 0;
        }
        c.setSearch();
    }

    pub fn paste(c: *Console) void {
        const tmp = c.gpa.dupe(u8, c.copy.items) catch return;
        defer c.gpa.free(tmp);
        c.insert(tmp);
    }

    pub fn transposeChars(c: *Console) void {
        const cps = cpList(c.gpa, c.line.items) catch return;
        defer c.gpa.free(cps);
        const pos = unicode.cpCount(c.line.items[0..c.pos]);
        if (pos == 0 or cps.len < 2) return;
        var a: usize = undefined;
        var b: usize = undefined;
        if (pos == cps.len) {
            a = pos - 2;
            b = pos - 1;
        } else {
            a = pos - 1;
            b = pos;
        }
        std.mem.swap(u21, &cps[a], &cps[b]);
        c.rebuild(cps, b + 1);
    }

    pub fn transposeWords(c: *Console) void {
        const cps = cpList(c.gpa, c.line.items) catch return;
        defer c.gpa.free(cps);
        if (cps.len == 0) return;
        var pos = unicode.cpCount(c.line.items[0..c.pos]);
        // ranger: if no word chars before the cursor, move one word right;
        // if at the last word, move one word left.
        var any_before = false;
        for (cps[0..pos]) |cp| if (isWordChar(cp)) {
            any_before = true;
        };
        if (!any_before) pos = moveByWord(c.line.items, pos, 1);
        var only_word_after = true;
        var k = pos;
        while (k < cps.len and isWordChar(cps[k])) k += 1;
        while (k < cps.len and cps[k] == ' ') k += 1;
        if (k != cps.len) only_word_after = false;
        if (only_word_after and (pos == 0 or isWordChar(cps[pos - 1]))) pos = moveByWord(c.line.items, pos, -1);
        const x_begin = moveByWord(c.line.items, pos, -1);
        var x_end = x_begin;
        while (x_end < cps.len and isWordChar(cps[x_end])) x_end += 1;
        var y_begin = pos;
        if (pos > 0 and isWordChar(cps[pos - 1])) {
            while (y_begin < cps.len and isWordChar(cps[y_begin])) y_begin += 1;
        }
        while (y_begin < cps.len and (cps[y_begin] == ' ' or cps[y_begin] == '\t')) y_begin += 1;
        var y_end = y_begin;
        while (y_end < cps.len and isWordChar(cps[y_end])) y_end += 1;
        if (!(x_begin < x_end and x_end <= y_begin and y_begin < y_end and y_end <= cps.len)) return;
        var out: std.ArrayList(u21) = .empty;
        defer out.deinit(c.gpa);
        out.appendSlice(c.gpa, cps[0..x_begin]) catch return;
        out.appendSlice(c.gpa, cps[y_begin..y_end]) catch return;
        out.appendSlice(c.gpa, cps[x_end..y_begin]) catch return;
        out.appendSlice(c.gpa, cps[x_begin..x_end]) catch return;
        out.appendSlice(c.gpa, cps[y_end..]) catch return;
        c.rebuild(out.items, y_end);
    }

    fn rebuild(c: *Console, cps: []const u21, new_pos_cp: usize) void {
        c.line.clearRetainingCapacity();
        for (cps) |cp| {
            var b: [4]u8 = undefined;
            c.line.appendSlice(c.gpa, unicode.encode(cp, &b)) catch return;
        }
        c.pos = unicode.cpIndex(c.line.items, @min(new_pos_cp, cps.len));
        c.setSearch();
    }

    /// Installs completion candidates; the original line becomes entry 0.
    pub fn setTabs(c: *Console, candidates: [][]u8) void {
        c.clearTabs();
        defer c.gpa.free(candidates);
        var l: std.ArrayList([]u8) = .empty;
        const orig = c.gpa.dupe(u8, c.line.items) catch null;
        if (orig == null or l.ensureTotalCapacity(c.gpa, candidates.len + 1) == error.OutOfMemory) {
            if (orig) |o| c.gpa.free(o);
            for (candidates) |s| c.gpa.free(s);
            return;
        }
        l.appendAssumeCapacity(orig.?);
        for (candidates) |s| l.appendAssumeCapacity(s);
        c.tab_list = l;
        c.tab_index = 0;
    }

    /// Rotates through completion candidates (ranger's deque rotation).
    pub fn rotateTabs(c: *Console, n: isize) void {
        const l = &(c.tab_list orelse return);
        const len: isize = @intCast(l.items.len);
        if (len == 0) return;
        c.tab_index = @intCast(@mod(@as(isize, @intCast(c.tab_index)) + n, len));
        const s = l.items[c.tab_index];
        c.line.clearRetainingCapacity();
        c.line.appendSlice(c.gpa, s) catch {};
        c.pos = c.line.items.len;
        c.setSearch();
    }

    // ---- questions ----

    pub fn ask(c: *Console, text_: []const u8, choices: []const u8, kind: QuestionKind, payload: []const u8) void {
        const q: Question = .{
            .text = c.gpa.dupe(u8, text_) catch return,
            .choices = c.gpa.dupe(u8, choices) catch return,
            .kind = kind,
            .payload = c.gpa.dupe(u8, payload) catch return,
        };
        c.questions.append(c.gpa, q) catch c.freeQuestion(q);
        c.qpos = 0;
    }

    pub fn hasQuestion(c: *const Console) bool {
        return c.questions.items.len > 0;
    }

    pub fn currentQuestion(c: *const Console) ?*const Question {
        if (c.questions.items.len == 0) return null;
        return &c.questions.items[0];
    }

    /// Pops the current question if `answer` is a valid choice; the caller
    /// takes ownership of the returned question (free with `freeAnswered`).
    pub fn answer(c: *Console, ans: u8) ?Question {
        const q = c.currentQuestion() orelse return null;
        if (std.mem.findScalar(u8, q.choices, ans) == null) return null;
        return c.questions.orderedRemove(0);
    }

    pub fn freeAnswered(c: *Console, q: Question) void {
        c.freeQuestion(q);
    }

    /// Horizontal offset (in code points) so the cursor stays visible.
    pub fn offset(c: *const Console, width: usize) usize {
        const wid = width -| 2;
        const whalf = wid / 2;
        const pos = unicode.cpCount(c.line.items[0..c.pos]);
        const n = unicode.cpCount(c.line.items);
        if (pos < whalf or n < wid) return 0;
        if (pos > n -| (wid - whalf)) return n -| wid;
        return pos - whalf;
    }
};

fn cpList(gpa: std.mem.Allocator, s: []const u8) ![]u21 {
    var out: std.ArrayList(u21) = .empty;
    var it = unicode.Iterator{ .s = s };
    while (it.next()) |cp| try out.append(gpa, cp);
    return out.toOwnedSlice(gpa);
}

test "console editing" {
    const gpa = std.testing.allocator;
    var c = Console.init(gpa, 50);
    defer c.deinit();
    c.open("rename foo.txt", null, null);
    c.moveWord(-1);
    try std.testing.expectEqual(@as(usize, 7), c.pos);
    c.deleteRest(1);
    try std.testing.expectEqualStrings("rename ", c.text());
    c.paste();
    try std.testing.expectEqualStrings("rename foo.txt", c.text());
    c.deleteWord(true);
    try std.testing.expectEqualStrings("rename foo.", c.text());
    try std.testing.expectEqual(@as(usize, 5), Console.moveByWord("ohai world,  this is dog", 2, 1));
    try std.testing.expectEqual(@as(usize, 21), Console.moveByWord("ohai world,  this is dog", 24, -1));
    try std.testing.expectEqual(@as(usize, 24), Console.moveByWord("ohai world,  this is dog", 24, 1));
    try std.testing.expectEqual(@as(usize, 5), Console.moveByWord("ohai world,  this is dog", 15, -2));
    try std.testing.expectEqual(@as(usize, 21), Console.moveByWord("ohai world,  this is dog", 15, 2));
    c.setLine("ab");
    c.transposeChars();
    try std.testing.expectEqualStrings("ba", c.text());
    c.close();
    c.open("", null, null);
    c.historyMove(-1);
    try std.testing.expectEqualStrings("ba", c.text());
}
