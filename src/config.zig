//! Settings: the same option names, types and defaults as ranger, set by name
//! at runtime (`:set`, `:setlocal`, `:setintag`), with per-path and per-tag
//! overrides resolved into an "effective" struct so that reads are plain field
//! accesses (no hash lookups like ranger's `__getattr__`).
const std = @import("std");
const regex = @import("regex.zig");
const util = @import("util.zig");

pub const ViewMode = enum { miller, multipane };
pub const Borders = enum { none, both, outline, separators };
pub const BordersMultipane = enum { None, none, both, outline, separators, @"active-pane" };
pub const ConfirmDelete = enum { multiple, always, never };
pub const ConfirmTrash = enum { like_delete, multiple, always, never };
pub const CdTabCase = enum { sensitive, insensitive, smart };
pub const LineNumbers = enum { false, absolute, relative };
pub const NestedWarning = enum { true, false, @"error" };
pub const VcsBackend = enum { enabled, disabled, local };
pub const SortKey = enum { natural, basename, size, mtime, ctime, atime, type, extension, random };
/// Image preview methods. Names of ranger's external-helper methods are accepted
/// for config compatibility and behave like `auto`.
pub const ImageMethod = enum { auto, kitty, sixel, iterm2, halfblock, w3m, ueberzug, urxvt, @"urxvt-full", terminology };

pub const Settings = struct {
    automatically_count_files: bool = true,
    autosave_bookmarks: bool = true,
    autoupdate_cumulative_size: bool = false,
    bidi_support: bool = false,
    binary_size_prefix: bool = false,
    cd_bookmarks: bool = true,
    cd_tab_case: CdTabCase = .sensitive,
    cd_tab_fuzzy: bool = false,
    clear_filters_on_dir_change: bool = false,
    collapse_preview: bool = true,
    colorscheme: []const u8 = "default",
    column_ratios: []const u16 = &.{ 1, 3, 4 },
    confirm_on_delete: ConfirmDelete = .multiple,
    confirm_on_trash: ConfirmTrash = .like_delete,
    dirname_in_tabs: bool = false,
    display_size_in_main_column: bool = true,
    display_size_in_status_bar: bool = true,
    display_free_space_in_status_bar: bool = true,
    display_tags_in_all_columns: bool = true,
    draw_borders: Borders = .none,
    draw_borders_multipane: BordersMultipane = .None,
    draw_progress_bar_in_status_bar: bool = true,
    filter_dead_tabs_on_startup: bool = false,
    flushinput: bool = true,
    freeze_files: bool = false,
    global_inode_type_filter: []const u8 = "",
    hidden_filter: []const u8 = "^\\.",
    hint_collapse_threshold: u32 = 10,
    hostname_in_titlebar: bool = true,
    size_in_bytes: bool = false,
    idle_delay: u32 = 2000,
    iterm2_font_width: u32 = 8,
    iterm2_font_height: u32 = 11,
    line_numbers: LineNumbers = .false,
    max_console_history_size: ?u32 = 50,
    max_history_size: ?u32 = 20,
    metadata_deep_search: bool = false,
    mouse_enabled: bool = true,
    nested_ranger_warning: NestedWarning = .true,
    one_indexed: bool = false,
    open_all_images: bool = true,
    padding_right: bool = true,
    preview_directories: bool = true,
    preview_files: bool = true,
    preview_images: bool = true,
    preview_images_method: ImageMethod = .auto,
    preview_max_size: u64 = 0,
    preview_script: ?[]const u8 = null,
    relative_current_zero: bool = false,
    renumber_tabs_on_tab_close: bool = false,
    save_backtick_bookmark: bool = true,
    save_console_history: bool = true,
    save_tabs_on_exit: bool = false,
    scroll_offset: u32 = 8,
    shorten_title: u32 = 3,
    show_cursor: bool = false,
    show_hidden_bookmarks: bool = true,
    show_hidden: bool = false,
    show_selection_in_titlebar: bool = true,
    sort_case_insensitive: bool = true,
    sort_directories_first: bool = true,
    sort_reverse: bool = false,
    sort: SortKey = .natural,
    sort_unicode: bool = false,
    status_bar_on_top: bool = false,
    tilde_in_titlebar: bool = false,
    unicode_ellipsis: bool = false,
    update_title: bool = false,
    update_tmux_title: bool = true,
    use_preview_script: bool = true,
    vcs_aware: bool = false,
    vcs_backend_bzr: VcsBackend = .disabled,
    vcs_backend_git: VcsBackend = .enabled,
    vcs_backend_hg: VcsBackend = .disabled,
    vcs_backend_svn: VcsBackend = .disabled,
    vcs_msg_length: u32 = 50,
    viewmode: ViewMode = .miller,
    w3m_delay: f32 = 0.02,
    w3m_offset: u32 = 0,
    wrap_plaintext_previews: bool = false,
    wrap_scroll: bool = false,
    xterm_alt_key: bool = false,
    sixel_dithering: []const u8 = "FloydSteinberg",
    // ---- zranger extensions ----
    /// Syntax highlighting in text previews (built in, no `highlight` needed).
    syntax_highlighting: bool = true,
    /// Hex dump preview for binary files without a better previewer.
    preview_hex: bool = true,
    /// Watch visible directories with inotify for instant refresh.
    watch_directories: bool = true,
    /// Number of worker threads (0 = automatic).
    worker_threads: u32 = 0,
};

const info = @typeInfo(Settings).@"struct";
pub const field_count = info.field_names.len;
pub const FieldMask = std.bit_set.Static(field_count);

pub fn fieldIndex(name: []const u8) ?usize {
    inline for (info.field_names, 0..) |n, i| {
        if (std.mem.eql(u8, n, name)) return i;
    }
    return null;
}

pub fn fieldIndexComptime(comptime name: []const u8) usize {
    inline for (info.field_names, 0..) |n, i| {
        if (comptime std.mem.eql(u8, n, name)) return i;
    }
    @compileError("no such setting: " ++ name);
}

pub fn names() []const [:0]const u8 {
    return info.field_names;
}

pub fn isBool(name: []const u8) bool {
    inline for (info.field_names, info.field_types) |n, T| {
        if (std.mem.eql(u8, n, name)) return T == bool;
    }
    return false;
}

/// Names of the allowed values of an enum-typed setting (for completion).
pub fn allowedValues(name: []const u8) []const []const u8 {
    inline for (info.field_names, info.field_types) |n, T| {
        if (std.mem.eql(u8, n, name)) {
            if (T == bool) return &.{ "True", "False" };
            if (@typeInfo(T) == .@"enum") {
                const fields = comptime @typeInfo(T).@"enum".field_names;
                const arr = comptime blk: {
                    var a: [fields.len][]const u8 = undefined;
                    for (fields, 0..) |f, i| a[i] = f;
                    break :blk a;
                };
                return &arr;
            }
            return &.{};
        }
    }
    return &.{};
}

pub const SetError = error{ NoSuchSetting, InvalidValue, InvalidRegex, OutOfMemory };

/// A set of overrides (for `setlocal` / `setintag`).
const Overrides = struct {
    values: Settings = .{},
    mask: FieldMask = .empty,
};

const LocalRule = struct {
    pattern: []const u8,
    re: regex.Regex,
    ov: Overrides = .{},
};

const TagRule = struct {
    tag: u21,
    ov: Overrides = .{},
};

pub const Config = struct {
    gpa: std.mem.Allocator,
    /// Owns strings of string-typed settings and rule patterns.
    arena: std.heap.ArenaAllocator,
    global: Settings = .{},
    /// global + overrides for `cur_path` (what the program reads).
    eff: Settings = .{},
    locals: std.ArrayList(LocalRule) = .empty,
    tags: std.ArrayList(TagRule) = .empty,
    cur_path: []const u8 = "",
    cur_tag: ?u21 = null,
    hidden_re: ?regex.Regex = null,
    home: []const u8 = "",
    /// Set when any setting changes; consumer clears it.
    changed: FieldMask = .empty,

    pub fn init(gpa: std.mem.Allocator, home: []const u8) Config {
        var c: Config = .{ .gpa = gpa, .arena = .init(gpa), .home = home };
        c.hidden_re = regex.Regex.compile(gpa, c.global.hidden_filter, false) catch null;
        return c;
    }

    pub fn deinit(self: *Config) void {
        for (self.locals.items) |*l| l.re.deinit();
        self.locals.deinit(self.gpa);
        self.tags.deinit(self.gpa);
        if (self.hidden_re) |*r| r.deinit();
        self.arena.deinit();
    }

    fn dup(self: *Config, s: []const u8) ![]const u8 {
        return self.arena.allocator().dupe(u8, s);
    }

    /// Parses `value` for setting `name` and stores it into `target`.
    fn parseInto(self: *Config, target: *Settings, mask: ?*FieldMask, name: []const u8, value: []const u8) SetError!void {
        inline for (info.field_names, info.field_types, 0..) |n, T, idx| {
            if (std.mem.eql(u8, n, name)) {
                @field(target, n) = try self.parseValue(T, n, value);
                if (mask) |m| m.set(idx);
                return;
            }
        }
        return error.NoSuchSetting;
    }

    fn parseValue(self: *Config, comptime T: type, comptime name: []const u8, raw: []const u8) SetError!T {
        const value = std.mem.trim(u8, raw, " \t");
        if (T == bool) return util.parseBool(value) orelse error.InvalidValue;
        if (T == u32 or T == u64) return std.fmt.parseInt(T, value, 10) catch error.InvalidValue;
        if (T == ?u32) {
            if (std.ascii.eqlIgnoreCase(value, "none")) return null;
            return std.fmt.parseInt(u32, value, 10) catch error.InvalidValue;
        }
        if (T == f32) return std.fmt.parseFloat(f32, value) catch error.InvalidValue;
        if (T == []const u16) {
            // ranger: non-numeric entries become 1, fewer than two become [1,1]
            var list: std.ArrayList(u16) = .empty;
            var it = std.mem.splitAny(u8, value, ", ");
            while (it.next()) |part| {
                if (part.len == 0) continue;
                const v = std.fmt.parseInt(u16, part, 10) catch 1;
                try list.append(self.arena.allocator(), if (v == 0) 1 else v);
            }
            if (list.items.len < 2) return &.{ 1, 1 };
            return list.items;
        }
        if (T == []const u8) {
            if (comptime std.mem.eql(u8, name, "hidden_filter")) {
                var re = regex.Regex.compile(self.gpa, value, false) catch return error.InvalidRegex;
                re.deinit();
            }
            return try self.dup(value);
        }
        if (T == ?[]const u8) {
            if (value.len == 0 or std.ascii.eqlIgnoreCase(value, "none")) return null;
            return try self.dup(value);
        }
        switch (@typeInfo(T)) {
            .@"enum" => {
                if (std.meta.stringToEnum(T, value)) |v| return v;
                // case-insensitive fallback (e.g. "False" for line_numbers)
                inline for (@typeInfo(T).@"enum".field_names) |fname| {
                    if (std.ascii.eqlIgnoreCase(fname, value)) return @field(T, fname);
                }
                if (T == LineNumbers) {
                    if (util.parseBool(value)) |b| if (!b) return .false;
                }
                if (T == NestedWarning) {
                    if (util.parseBool(value)) |b| return if (b) .true else .false;
                }
                return error.InvalidValue;
            },
            else => @compileError("unsupported setting type " ++ @typeName(T)),
        }
    }

    /// `:set name=value`
    pub fn set(self: *Config, name: []const u8, value: []const u8) SetError!void {
        const idx = fieldIndex(name) orelse return error.NoSuchSetting;
        try self.parseInto(&self.global, null, name, value);
        self.changed.set(idx);
        try self.afterChange(name);
    }

    /// `:setlocal path=<regex> name=value` (pattern is already a regex).
    pub fn setLocal(self: *Config, pattern: []const u8, name: []const u8, value: []const u8) SetError!void {
        const idx = fieldIndex(name) orelse return error.NoSuchSetting;
        var rule: *LocalRule = for (self.locals.items) |*l| {
            if (std.mem.eql(u8, l.pattern, pattern)) break l;
        } else blk: {
            const re = regex.Regex.compile(self.gpa, pattern, false) catch return error.InvalidRegex;
            try self.locals.append(self.gpa, .{ .pattern = try self.dup(pattern), .re = re });
            break :blk &self.locals.items[self.locals.items.len - 1];
        };
        try self.parseInto(&rule.ov.values, &rule.ov.mask, name, value);
        self.changed.set(idx);
        try self.afterChange(name);
    }

    /// `:setintag <tags> name=value`
    pub fn setInTag(self: *Config, tags: []const u8, name: []const u8, value: []const u8) SetError!void {
        const idx = fieldIndex(name) orelse return error.NoSuchSetting;
        var it = std.unicode.Utf8View.initUnchecked(tags).iterator();
        while (it.nextCodepoint()) |tag| {
            var rule: *TagRule = for (self.tags.items) |*t| {
                if (t.tag == tag) break t;
            } else blk: {
                try self.tags.append(self.gpa, .{ .tag = tag });
                break :blk &self.tags.items[self.tags.items.len - 1];
            };
            try self.parseInto(&rule.ov.values, &rule.ov.mask, name, value);
        }
        self.changed.set(idx);
        try self.afterChange(name);
    }

    /// `:set name!` — flips booleans, cycles enumerations.
    pub fn toggle(self: *Config, name: []const u8) SetError!void {
        const idx = fieldIndex(name) orelse return error.NoSuchSetting;
        inline for (info.field_names, info.field_types) |n, T| {
            if (std.mem.eql(u8, n, name)) {
                if (T == bool) {
                    @field(self.global, n) = !@field(self.eff, n);
                } else if (@typeInfo(T) == .@"enum") {
                    const fields = comptime @typeInfo(T).@"enum".field_names;
                    const cur = @field(self.eff, n);
                    var next: T = undefined;
                    inline for (fields, 0..) |f, i| {
                        if (cur == @field(T, f)) next = @field(T, fields[(i + 1) % fields.len]);
                    }
                    @field(self.global, n) = next;
                } else return error.InvalidValue;
            }
        }
        self.changed.set(idx);
        try self.afterChange(name);
    }

    fn afterChange(self: *Config, name: []const u8) SetError!void {
        if (std.mem.eql(u8, name, "hidden_filter")) {
            if (self.hidden_re) |*r| r.deinit();
            self.hidden_re = regex.Regex.compile(self.gpa, self.global.hidden_filter, false) catch null;
        }
        self.recompute();
    }

    /// Applies overrides for path/tag into `out`.
    fn applyOverrides(self: *const Config, out: *Settings, path: []const u8, tag: ?u21) void {
        // tag rules first, then local rules (ranger checks local first and
        // returns immediately, so local rules win)
        if (tag) |t| {
            for (self.tags.items) |*rule| if (rule.tag == t) applyMask(out, &rule.ov);
        }
        if (path.len > 0) {
            var i = self.locals.items.len;
            while (i > 0) {
                i -= 1;
                const rule = &self.locals.items[i];
                if (rule.re.find(path) != null) applyMask(out, &rule.ov);
            }
        }
    }

    fn applyMask(out: *Settings, ov: *const Overrides) void {
        inline for (info.field_names, 0..) |n, i| {
            if (ov.mask.isSet(i)) @field(out, n) = @field(ov.values, n);
        }
    }

    pub fn recompute(self: *Config) void {
        self.eff = self.global;
        self.applyOverrides(&self.eff, self.cur_path, self.cur_tag);
    }

    /// Called when the current directory changes.
    pub fn setCurrentPath(self: *Config, path: []const u8, tag: ?u21) void {
        self.cur_path = path;
        self.cur_tag = tag;
        if (self.locals.items.len == 0 and self.tags.items.len == 0) return;
        const before = self.eff;
        self.recompute();
        // mark fields that changed due to local settings
        inline for (info.field_names, info.field_types, 0..) |n, T, i| {
            if (!valueEql(T, @field(before, n), @field(self.eff, n))) self.changed.set(i);
        }
    }

    /// Effective settings for a given directory (for sorting/filtering).
    pub fn forPath(self: *const Config, path: []const u8, tag: ?u21) Settings {
        var s = self.global;
        if (self.locals.items.len == 0 and self.tags.items.len == 0) return s;
        self.applyOverrides(&s, path, tag);
        return s;
    }

    pub fn hasLocalRules(self: *const Config) bool {
        return self.locals.items.len > 0 or self.tags.items.len > 0;
    }

    pub fn takeChanged(self: *Config) FieldMask {
        const c = self.changed;
        self.changed = .empty;
        return c;
    }

    /// Formats the effective value of a setting (as ranger prints it).
    pub fn format(self: *const Config, name: []const u8, buf: []u8) []const u8 {
        inline for (info.field_names, info.field_types) |n, T| {
            if (std.mem.eql(u8, n, name)) return formatValue(T, @field(self.eff, n), buf);
        }
        return "";
    }
};

fn valueEql(comptime T: type, a: T, b: T) bool {
    if (T == []const u8) return std.mem.eql(u8, a, b);
    if (T == ?[]const u8) {
        if (a == null or b == null) return a == null and b == null;
        return std.mem.eql(u8, a.?, b.?);
    }
    if (T == []const u16) return std.mem.eql(u16, a, b);
    return std.meta.eql(a, b);
}

pub fn formatValue(comptime T: type, v: T, buf: []u8) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    if (T == bool) {
        w.writeAll(if (v) "True" else "False") catch {};
    } else if (T == []const u8) {
        w.writeAll(v) catch {};
    } else if (T == ?[]const u8) {
        w.writeAll(v orelse "None") catch {};
    } else if (T == ?u32) {
        if (v) |x| w.print("{d}", .{x}) catch {} else w.writeAll("None") catch {};
    } else if (T == []const u16) {
        for (v, 0..) |x, i| {
            if (i > 0) w.writeByte(',') catch {};
            w.print("{d}", .{x}) catch {};
        }
    } else if (T == f32) {
        w.print("{d}", .{v}) catch {};
    } else if (@typeInfo(T) == .@"enum") {
        w.writeAll(@tagName(v)) catch {};
    } else {
        w.print("{d}", .{v}) catch {};
    }
    return w.buffered();
}

/// Splits "name=value", "name value" or "name!" (ranger's parse_setting_line_v2).
pub const SettingLine = struct { name: []const u8, value: []const u8, toggle: bool, name_complete: bool };

pub fn parseSettingLine(rest: []const u8) SettingLine {
    const r = std.mem.trimStart(u8, rest, " \t");
    var out: SettingLine = .{ .name = "", .value = "", .toggle = false, .name_complete = false };
    // ^\s*([^\s]+?)=(.*)$
    const eq = std.mem.findScalar(u8, r, '=');
    const sp = std.mem.findAny(u8, r, " \t");
    if (eq != null and (sp == null or eq.? < sp.?) and eq.? > 0) {
        out.name = r[0..eq.?];
        out.value = r[eq.? + 1 ..];
        out.name_complete = true;
    } else if (sp) |s| {
        out.name = r[0..s];
        out.value = std.mem.trimStart(u8, r[s..], " \t");
        out.name_complete = true;
    } else {
        out.name = r;
    }
    if (out.name.len >= 2 and out.name[out.name.len - 1] == '!') {
        out.toggle = true;
        out.name = out.name[0 .. out.name.len - 1];
        out.name_complete = true;
    }
    return out;
}

test "config set/get" {
    const gpa = std.testing.allocator;
    var c = Config.init(gpa, "/home/u");
    defer c.deinit();
    try c.set("show_hidden", "true");
    try std.testing.expect(c.eff.show_hidden);
    try c.set("column_ratios", "2,3,5");
    try std.testing.expectEqualSlices(u16, &.{ 2, 3, 5 }, c.eff.column_ratios);
    try c.toggle("viewmode");
    try std.testing.expectEqual(ViewMode.multipane, c.eff.viewmode);
    try c.set("sort", "mtime");
    try std.testing.expectEqual(SortKey.mtime, c.eff.sort);
    try std.testing.expectError(error.InvalidValue, c.set("sort", "bogus"));
    try std.testing.expectError(error.NoSuchSetting, c.set("bogus", "1"));
    try c.set("line_numbers", "relative");
    try c.toggle("line_numbers");
    try std.testing.expectEqual(LineNumbers.false, c.eff.line_numbers);
    try c.setLocal("/tmp$", "sort", "size");
    c.setCurrentPath("/tmp", null);
    try std.testing.expectEqual(SortKey.size, c.eff.sort);
    c.setCurrentPath("/usr", null);
    try std.testing.expectEqual(SortKey.mtime, c.eff.sort);
    try std.testing.expectEqual(SortKey.size, c.forPath("/tmp", null).sort);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("2,3,5", c.format("column_ratios", &buf));
    try std.testing.expectEqualStrings("None", c.format("preview_script", &buf));
    const sl = parseSettingLine("sort_reverse!");
    try std.testing.expect(sl.toggle);
    try std.testing.expectEqualStrings("sort_reverse", sl.name);
    const sl2 = parseSettingLine("column_ratios 1,2");
    try std.testing.expectEqualStrings("1,2", sl2.value);
}
