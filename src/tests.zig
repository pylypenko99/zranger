const std = @import("std");

test {
    const modules = .{
        @import("sys.zig"),        @import("unicode.zig"),   @import("screen.zig"),
        @import("term.zig"),       @import("regex.zig"),     @import("util.zig"),
        @import("timefmt.zig"),    @import("users.zig"),     @import("mime.zig"),
        @import("config.zig"),     @import("colorscheme.zig"), @import("dir.zig"),
        @import("loader.zig"),     @import("fileops.zig"),   @import("keys.zig"),
        @import("rifle.zig"),      @import("history.zig"),   @import("persist.zig"),
        @import("direction.zig"),  @import("console.zig"),   @import("watch.zig"),
        @import("commands.zig"),   @import("actions.zig"),   @import("builtins.zig"),
        @import("pyeval.zig"),     @import("pypath.zig"),    @import("metadata.zig"),
        @import("docs.zig"),       @import("fm.zig"),        @import("ui.zig"),
        @import("preview.zig"),    @import("image.zig"),     @import("imgview.zig"),
        @import("archive.zig"),    @import("highlight.zig"), @import("signals.zig"),
        @import("main.zig"),
    };
    inline for (modules) |m| std.testing.refAllDecls(m);
}
