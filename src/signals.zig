//! Signal handling. Handlers only record the signal and wake the main loop
//! through an eventfd; the loop does the real work.
const std = @import("std");
const sys = @import("sys.zig");

pub const winch: u32 = 1;
pub const cont: u32 = 2;
pub const term: u32 = 4;
pub const int: u32 = 8;

var pending = std.atomic.Value(u32).init(0);
pub var wake_fd: sys.fd_t = -1;

fn handler(sig: sys.SIG) callconv(.c) void {
    const bit: u32 = switch (sig) {
        .WINCH => winch,
        .CONT => cont,
        .TERM, .HUP => term,
        .INT => int,
        else => 0,
    };
    _ = pending.fetchOr(bit, .seq_cst);
    if (wake_fd >= 0) sys.eventfdSignal(wake_fd);
}

/// Installs the handlers (SIGPIPE is ignored: a pipe reader that went away
/// is reported as a write error).
pub fn install() !void {
    wake_fd = try sys.eventfd(0, false, true);
    sys.setSignalHandler(.WINCH, handler);
    sys.setSignalHandler(.CONT, handler);
    sys.setSignalHandler(.TERM, handler);
    sys.setSignalHandler(.HUP, handler);
    sys.setSignalHandler(.INT, handler);
    sys.setSignalIgnore(.PIPE);
}

/// While a program runs in the foreground, Ctrl-C and Ctrl-\ are for it.
pub fn ignoreInterrupts() void {
    sys.setSignalIgnore(.INT);
    sys.setSignalIgnore(.QUIT);
}

pub fn restoreInterrupts() void {
    if (wake_fd >= 0) sys.setSignalHandler(.INT, handler) else sys.setSignalDefault(.INT);
    sys.setSignalDefault(.QUIT);
}

/// The signals received since the last call.
pub fn take() u32 {
    if (wake_fd >= 0) sys.eventfdDrain(wake_fd);
    return pending.swap(0, .acq_rel);
}
