//! Thin, allocation-free wrappers around Linux system calls.
//!
//! zranger links no libc: every interaction with the kernel goes through this
//! file, which keeps the rest of the code base free of errno handling and
//! raw pointer juggling.
const std = @import("std");
const linux = std.os.linux;

pub const fd_t = linux.fd_t;
pub const pid_t = linux.pid_t;
pub const SIG = linux.SIG;
pub const PATH_MAX = 4096;

pub const Error = error{
    AccessDenied,
    NotFound,
    Exists,
    NotDir,
    IsDir,
    NotEmpty,
    NoSpace,
    ReadOnly,
    CrossDevice,
    InvalidArgument,
    NameTooLong,
    TooManyLinks,
    Busy,
    WouldBlock,
    Interrupted,
    BadFd,
    NoMemory,
    TooManyFiles,
    Loop,
    NotSupported,
    Io,
    BrokenPipe,
    NoChild,
    NotATerminal,
    NoSuchProcess,
    Unexpected,
};

pub fn errorFromErrno(e: linux.E) Error {
    return switch (e) {
        .ACCES, .PERM => error.AccessDenied,
        .NOENT => error.NotFound,
        .EXIST => error.Exists,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .NOTEMPTY => error.NotEmpty,
        .NOSPC, .DQUOT => error.NoSpace,
        .ROFS => error.ReadOnly,
        .XDEV => error.CrossDevice,
        .INVAL => error.InvalidArgument,
        .NAMETOOLONG => error.NameTooLong,
        .MLINK => error.TooManyLinks,
        .BUSY, .TXTBSY => error.Busy,
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        .BADF => error.BadFd,
        .NOMEM => error.NoMemory,
        .MFILE, .NFILE => error.TooManyFiles,
        .LOOP => error.Loop,
        .OPNOTSUPP, .NOSYS => error.NotSupported,
        .IO => error.Io,
        .PIPE => error.BrokenPipe,
        .CHILD => error.NoChild,
        .NOTTY => error.NotATerminal,
        .SRCH => error.NoSuchProcess,
        else => error.Unexpected,
    };
}

/// Human readable message for an error, similar to strerror().
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied => "Permission denied",
        error.NotFound => "No such file or directory",
        error.Exists => "File exists",
        error.NotDir => "Not a directory",
        error.IsDir => "Is a directory",
        error.NotEmpty => "Directory not empty",
        error.NoSpace => "No space left on device",
        error.ReadOnly => "Read-only file system",
        error.CrossDevice => "Invalid cross-device link",
        error.InvalidArgument => "Invalid argument",
        error.NameTooLong => "File name too long",
        error.TooManyLinks => "Too many links",
        error.Busy => "Device or resource busy",
        error.Loop => "Too many levels of symbolic links",
        error.NotSupported => "Operation not supported",
        error.Io => "Input/output error",
        error.OutOfMemory, error.NoMemory => "Out of memory",
        error.TooManyFiles => "Too many open files",
        else => @errorName(err),
    };
}

inline fn check(r: usize) Error!usize {
    const e = linux.errno(r);
    if (e == .SUCCESS) return r;
    return errorFromErrno(e);
}

/// Retry a syscall while it fails with EINTR.
inline fn checkRetry(comptime f: anytype, args: anytype) Error!usize {
    while (true) {
        const r = @call(.auto, f, args);
        const e = linux.errno(r);
        if (e == .SUCCESS) return r;
        if (e == .INTR) continue;
        return errorFromErrno(e);
    }
}

pub const PathBuf = [PATH_MAX + 1]u8;

/// Copies `path` into `buf` and NUL-terminates it.
pub fn toZ(buf: *PathBuf, path: []const u8) Error![*:0]const u8 {
    if (path.len > PATH_MAX) return error.NameTooLong;
    if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidArgument;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf);
}

// ---------------------------------------------------------------------------
// File status

pub const S_IFMT: u32 = 0o170000;
pub const S_IFSOCK: u32 = 0o140000;
pub const S_IFLNK: u32 = 0o120000;
pub const S_IFREG: u32 = 0o100000;
pub const S_IFBLK: u32 = 0o060000;
pub const S_IFDIR: u32 = 0o040000;
pub const S_IFCHR: u32 = 0o020000;
pub const S_IFIFO: u32 = 0o010000;

pub const Stat = struct {
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    nlink: u32 = 0,
    size: u64 = 0,
    blocks: u64 = 0,
    ino: u64 = 0,
    dev: u64 = 0,
    rdev_major: u32 = 0,
    rdev_minor: u32 = 0,
    atime: i64 = 0,
    mtime: i64 = 0,
    ctime: i64 = 0,
    btime: i64 = 0,
    mtime_nsec: u32 = 0,
    ctime_nsec: u32 = 0,

    pub fn fmt(s: Stat) u32 {
        return s.mode & S_IFMT;
    }
    pub fn isDir(s: Stat) bool {
        return s.fmt() == S_IFDIR;
    }
    pub fn isReg(s: Stat) bool {
        return s.fmt() == S_IFREG;
    }
    pub fn isLink(s: Stat) bool {
        return s.fmt() == S_IFLNK;
    }
    pub fn isFifo(s: Stat) bool {
        return s.fmt() == S_IFIFO;
    }
    pub fn isSock(s: Stat) bool {
        return s.fmt() == S_IFSOCK;
    }
    pub fn isDevice(s: Stat) bool {
        return s.fmt() == S_IFCHR or s.fmt() == S_IFBLK;
    }
    pub fn isExec(s: Stat) bool {
        return s.mode & 0o100 != 0;
    }
    /// Nanosecond-resolution modification stamp, useful for change detection.
    pub fn mtimeStamp(s: Stat) i64 {
        return s.mtime *% 1_000_000_000 +% s.mtime_nsec;
    }
    pub fn ctimeStamp(s: Stat) i64 {
        return s.ctime *% 1_000_000_000 +% s.ctime_nsec;
    }
};

fn fromStatx(x: *const linux.Statx) Stat {
    return .{
        .mode = x.mode,
        .uid = x.uid,
        .gid = x.gid,
        .nlink = x.nlink,
        .size = x.size,
        .blocks = x.blocks,
        .ino = x.ino,
        .dev = (@as(u64, x.dev_major) << 32) | x.dev_minor,
        .rdev_major = x.rdev_major,
        .rdev_minor = x.rdev_minor,
        .atime = x.atime.sec,
        .mtime = x.mtime.sec,
        .ctime = x.ctime.sec,
        .btime = x.btime.sec,
        .mtime_nsec = x.mtime.nsec,
        .ctime_nsec = x.ctime.nsec,
    };
}

pub fn statAtZ(dirfd: fd_t, path: [*:0]const u8, follow: bool) Error!Stat {
    var stx: linux.Statx = undefined;
    const flags: u32 = (if (follow) @as(u32, 0) else @as(u32, linux.AT.SYMLINK_NOFOLLOW)) | linux.AT.NO_AUTOMOUNT;
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .GID = true, .ATIME = true, .MTIME = true, .CTIME = true, .INO = true, .SIZE = true, .BLOCKS = true, .BTIME = true };
    _ = try checkRetry(linux.statx, .{ dirfd, path, flags, mask, &stx });
    return fromStatx(&stx);
}

pub fn statAt(dirfd: fd_t, path: []const u8, follow: bool) Error!Stat {
    var buf: PathBuf = undefined;
    return statAtZ(dirfd, try toZ(&buf, path), follow);
}

pub fn stat(path: []const u8) Error!Stat {
    return statAt(linux.AT.FDCWD, path, true);
}

pub fn lstat(path: []const u8) Error!Stat {
    return statAt(linux.AT.FDCWD, path, false);
}

pub fn fstat(fd: fd_t) Error!Stat {
    var stx: linux.Statx = undefined;
    _ = try checkRetry(linux.statx, .{ fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &stx });
    return fromStatx(&stx);
}

pub fn exists(path: []const u8) bool {
    _ = lstat(path) catch return false;
    return true;
}

pub fn isDir(path: []const u8) bool {
    const s = stat(path) catch return false;
    return s.isDir();
}

pub fn isFile(path: []const u8) bool {
    const s = stat(path) catch return false;
    return s.isReg();
}

pub const F_OK = 0;
pub const X_OK = 1;
pub const W_OK = 2;
pub const R_OK = 4;

pub fn access(path: []const u8, mode: u32) bool {
    var buf: PathBuf = undefined;
    const p = toZ(&buf, path) catch return false;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, p, mode, 0)) == .SUCCESS;
}

pub const StatFs = struct {
    bsize: u64,
    frsize: u64,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    fstype: u64,

    pub fn freeBytes(s: StatFs) u64 {
        const unit = if (s.frsize != 0) s.frsize else s.bsize;
        return s.bavail *% unit;
    }
};

const RawStatFs = extern struct {
    f_type: isize,
    f_bsize: isize,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: isize,
    f_frsize: isize,
    f_flags: isize,
    f_spare: [4]isize,
};

pub fn statfs(path: []const u8) Error!StatFs {
    var buf: PathBuf = undefined;
    const p = try toZ(&buf, path);
    var raw: RawStatFs = undefined;
    _ = try check(linux.syscall2(.statfs, @intFromPtr(p), @intFromPtr(&raw)));
    return .{
        .bsize = @bitCast(@as(i64, raw.f_bsize)),
        .frsize = @bitCast(@as(i64, raw.f_frsize)),
        .blocks = raw.f_blocks,
        .bfree = raw.f_bfree,
        .bavail = raw.f_bavail,
        .fstype = @bitCast(@as(i64, raw.f_type)),
    };
}

// ---------------------------------------------------------------------------
// File descriptors

pub const O = linux.O;
pub const AT_FDCWD: fd_t = linux.AT.FDCWD;

pub fn openAtZ(dirfd: fd_t, path: [*:0]const u8, flags: O, mode: u32) Error!fd_t {
    var f = flags;
    f.CLOEXEC = true;
    const r = try checkRetry(linux.openat, .{ dirfd, path, f, mode });
    return @intCast(r);
}

pub fn openAt(dirfd: fd_t, path: []const u8, flags: O, mode: u32) Error!fd_t {
    var buf: PathBuf = undefined;
    return openAtZ(dirfd, try toZ(&buf, path), flags, mode);
}

pub fn open(path: []const u8, flags: O, mode: u32) Error!fd_t {
    return openAt(linux.AT.FDCWD, path, flags, mode);
}

pub fn openRead(path: []const u8) Error!fd_t {
    return open(path, .{ .ACCMODE = .RDONLY, .NOCTTY = true }, 0);
}

pub fn openDir(path: []const u8) Error!fd_t {
    return open(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
}

pub fn openDirAt(dirfd: fd_t, name: []const u8) Error!fd_t {
    return openAt(dirfd, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true }, 0);
}

pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

pub fn read(fd: fd_t, buf: []u8) Error!usize {
    return checkRetry(linux.read, .{ fd, buf.ptr, buf.len });
}

pub fn pread(fd: fd_t, buf: []u8, offset: u64) Error!usize {
    return checkRetry(linux.pread, .{ fd, buf.ptr, buf.len, @as(i64, @intCast(offset)) });
}

/// Reads until `buf` is full or EOF; returns the number of bytes read.
pub fn readAll(fd: fd_t, buf: []u8) Error!usize {
    var n: usize = 0;
    while (n < buf.len) {
        const r = try read(fd, buf[n..]);
        if (r == 0) break;
        n += r;
    }
    return n;
}

pub fn write(fd: fd_t, buf: []const u8) Error!usize {
    return checkRetry(linux.write, .{ fd, buf.ptr, buf.len });
}

pub fn writeAll(fd: fd_t, buf: []const u8) Error!void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = write(fd, buf[off..]) catch |e| switch (e) {
            error.WouldBlock => {
                var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
                _ = linux.poll(&pfd, 1, 100);
                continue;
            },
            else => return e,
        };
        off += n;
    }
}

pub fn lseek(fd: fd_t, offset: i64, whence: u32) Error!u64 {
    const r = linux.lseek(fd, offset, whence);
    const e = linux.errno(@as(usize, @truncate(r)));
    if (e != .SUCCESS) return errorFromErrno(e);
    return r;
}

/// Reads up to `max` bytes from the start of a file.
pub fn readFileHead(gpa: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    const fd = try openRead(path);
    defer close(fd);
    const st = fstat(fd) catch Stat{};
    const want: usize = if (st.isReg() and st.size > 0) @min(max, @as(usize, @intCast(@min(st.size, std.math.maxInt(usize))))) else max;
    var buf = try gpa.alloc(u8, want);
    errdefer gpa.free(buf);
    const n = try readAll(fd, buf);
    if (n < buf.len) buf = try gpa.realloc(buf, n);
    return buf;
}

/// Reads a whole (small) file into memory.
pub fn readFile(gpa: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    const fd = try openRead(path);
    defer close(fd);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var chunk: [16384]u8 = undefined;
    while (list.items.len < max) {
        const n = try read(fd, chunk[0..@min(chunk.len, max - list.items.len)]);
        if (n == 0) break;
        try list.appendSlice(gpa, chunk[0..n]);
    }
    return list.toOwnedSlice(gpa);
}

pub fn writeFile(path: []const u8, data: []const u8) Error!void {
    const fd = try open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer close(fd);
    try writeAll(fd, data);
}

/// Atomically replaces `path` with `data` (write to temp + rename).
pub fn writeFileAtomic(path: []const u8, data: []const u8) Error!void {
    var tmp_buf: [PATH_MAX]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.tmp{d}", .{ path, getpid() }) catch return error.NameTooLong;
    try writeFile(tmp, data);
    rename(tmp, path) catch |e| {
        unlink(tmp) catch {};
        return e;
    };
}

pub fn pipe() Error![2]fd_t {
    var fds: [2]fd_t = undefined;
    _ = try check(linux.pipe2(&fds, .{ .CLOEXEC = true }));
    return fds;
}

pub fn pipeNonblock() Error![2]fd_t {
    var fds: [2]fd_t = undefined;
    _ = try check(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true }));
    return fds;
}

pub fn eventfd(initial: u32, semaphore: bool, nonblock: bool) Error!fd_t {
    var flags: u32 = linux.EFD.CLOEXEC;
    if (semaphore) flags |= linux.EFD.SEMAPHORE;
    if (nonblock) flags |= linux.EFD.NONBLOCK;
    return @intCast(try check(linux.eventfd(initial, flags)));
}

pub fn eventfdSignal(fd: fd_t) void {
    const one: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&one), 8);
}

/// Blocking wait on a semaphore-mode eventfd; returns false on error.
pub fn eventfdWait(fd: fd_t) bool {
    var v: u64 = 0;
    while (true) {
        const r = linux.read(fd, std.mem.asBytes(&v), 8);
        const e = linux.errno(r);
        if (e == .SUCCESS) return true;
        if (e == .INTR) continue;
        return false;
    }
}

pub fn eventfdDrain(fd: fd_t) void {
    var v: u64 = 0;
    _ = linux.read(fd, std.mem.asBytes(&v), 8);
}

pub const pollfd = linux.pollfd;
pub const POLL = linux.POLL;

pub fn poll(fds: []pollfd, timeout_ms: i32) Error!usize {
    const r = linux.poll(fds.ptr, fds.len, timeout_ms);
    const e = linux.errno(r);
    if (e == .INTR) return 0;
    if (e != .SUCCESS) return errorFromErrno(e);
    return r;
}

pub fn setNonblock(fd: fd_t, on: bool) void {
    const F_GETFL = 3;
    const F_SETFL = 4;
    const nb: usize = 1 << @bitOffsetOf(O, "NONBLOCK");
    const fl = linux.fcntl(fd, F_GETFL, 0);
    if (linux.errno(fl) != .SUCCESS) return;
    _ = linux.fcntl(fd, F_SETFL, if (on) fl | nb else fl & ~nb);
}

pub fn dup2(old: fd_t, new: fd_t) Error!void {
    _ = try checkRetry(linux.dup2, .{ old, new });
}

// ---------------------------------------------------------------------------
// Directories

pub const DT_UNKNOWN = linux.DT.UNKNOWN;
pub const DT_DIR = linux.DT.DIR;
pub const DT_LNK = linux.DT.LNK;
pub const DT_REG = linux.DT.REG;

pub const DirIter = struct {
    fd: fd_t,
    buf: [32768]u8 align(8) = undefined,
    pos: usize = 0,
    end: usize = 0,

    pub const Entry = struct {
        name: []const u8,
        dtype: u8,
        ino: u64,
    };

    pub fn init(fd: fd_t) DirIter {
        return .{ .fd = fd };
    }

    /// The returned name is valid until the next call.
    pub fn next(it: *DirIter) Error!?Entry {
        while (true) {
            if (it.pos >= it.end) {
                const r = try checkRetry(linux.getdents64, .{ it.fd, &it.buf, @as(c_uint, it.buf.len) });
                if (r == 0) return null;
                it.pos = 0;
                it.end = r;
            }
            const base = it.pos;
            const d: *align(1) const linux.dirent64 = @ptrCast(&it.buf[base]);
            it.pos += d.reclen;
            const name_ptr: [*:0]const u8 = @ptrCast(&it.buf[base + @offsetOf(linux.dirent64, "name")]);
            const name = std.mem.sliceTo(name_ptr, 0);
            if (name.len == 0) continue;
            if (name[0] == '.' and (name.len == 1 or (name.len == 2 and name[1] == '.'))) continue;
            return .{ .name = name, .dtype = d.type, .ino = d.ino };
        }
    }
};

/// Counts entries in a directory (excluding . and ..). Returns error if the
/// directory cannot be opened.
pub fn countDir(path: []const u8, show_hidden: bool) Error!u32 {
    const fd = try openDir(path);
    defer close(fd);
    var it = DirIter.init(fd);
    var n: u32 = 0;
    while (try it.next()) |e| {
        if (!show_hidden and e.name[0] == '.') continue;
        n += 1;
    }
    return n;
}

pub fn mkdir(path: []const u8, mode: u32) Error!void {
    var buf: PathBuf = undefined;
    _ = try check(linux.mkdirat(linux.AT.FDCWD, try toZ(&buf, path), mode));
}

/// mkdir -p
pub fn mkdirAll(path: []const u8, mode: u32) Error!void {
    mkdir(path, mode) catch |e| switch (e) {
        error.Exists => {
            if (!isDir(path)) return error.NotDir;
            return;
        },
        error.NotFound => {
            const parent = std.fs.path.dirname(path) orelse return e;
            if (parent.len == 0 or std.mem.eql(u8, parent, path)) return e;
            try mkdirAll(parent, mode);
            mkdir(path, mode) catch |e2| switch (e2) {
                error.Exists => {},
                else => return e2,
            };
        },
        else => return e,
    };
}

pub fn rmdir(path: []const u8) Error!void {
    var buf: PathBuf = undefined;
    _ = try check(linux.unlinkat(linux.AT.FDCWD, try toZ(&buf, path), linux.AT.REMOVEDIR));
}

pub fn unlink(path: []const u8) Error!void {
    var buf: PathBuf = undefined;
    _ = try check(linux.unlinkat(linux.AT.FDCWD, try toZ(&buf, path), 0));
}

pub fn unlinkAt(dirfd: fd_t, name: []const u8, is_dir: bool) Error!void {
    var buf: PathBuf = undefined;
    _ = try check(linux.unlinkat(dirfd, try toZ(&buf, name), if (is_dir) linux.AT.REMOVEDIR else 0));
}

pub fn rename(old: []const u8, new: []const u8) Error!void {
    var b1: PathBuf = undefined;
    var b2: PathBuf = undefined;
    _ = try check(linux.renameat(linux.AT.FDCWD, try toZ(&b1, old), linux.AT.FDCWD, try toZ(&b2, new)));
}

/// rename(2) that fails with error.Exists instead of overwriting.
pub fn renameNoReplace(old: []const u8, new: []const u8) Error!void {
    var b1: PathBuf = undefined;
    var b2: PathBuf = undefined;
    const o = try toZ(&b1, old);
    const n = try toZ(&b2, new);
    const r = linux.renameat2(linux.AT.FDCWD, o, linux.AT.FDCWD, n, .{ .NOREPLACE = true });
    switch (linux.errno(r)) {
        .SUCCESS => return,
        // Filesystems without RENAME_NOREPLACE support: emulate (racy).
        .INVAL, .NOSYS => {
            if (exists(new)) return error.Exists;
            return rename(old, new);
        },
        else => |e| return errorFromErrno(e),
    }
}

pub fn symlink(target: []const u8, linkpath: []const u8) Error!void {
    var b1: PathBuf = undefined;
    var b2: PathBuf = undefined;
    _ = try check(linux.symlinkat(try toZ(&b1, target), linux.AT.FDCWD, try toZ(&b2, linkpath)));
}

pub fn link(old: []const u8, new: []const u8) Error!void {
    var b1: PathBuf = undefined;
    var b2: PathBuf = undefined;
    _ = try check(linux.linkat(linux.AT.FDCWD, try toZ(&b1, old), linux.AT.FDCWD, try toZ(&b2, new), 0));
}

pub fn readlink(path: []const u8, out: []u8) Error![]u8 {
    var buf: PathBuf = undefined;
    const r = try check(linux.readlinkat(linux.AT.FDCWD, try toZ(&buf, path), out.ptr, out.len));
    return out[0..r];
}

pub fn chmod(path: []const u8, mode: u32) Error!void {
    var buf: PathBuf = undefined;
    _ = try check(linux.fchmodat(linux.AT.FDCWD, try toZ(&buf, path), mode));
}

pub fn fchmod(fd: fd_t, mode: u32) Error!void {
    _ = try check(linux.fchmod(fd, mode));
}

pub fn ftruncate(fd: fd_t, len: u64) Error!void {
    _ = try check(linux.ftruncate(fd, @intCast(len)));
}

/// Sets access and modification times (seconds + nanoseconds), not following links.
pub fn setTimes(path: []const u8, atime: i64, mtime: i64, mtime_nsec: u32, follow: bool) Error!void {
    var buf: PathBuf = undefined;
    const times = [2]linux.timespec{
        .{ .sec = @intCast(atime), .nsec = 0 },
        .{ .sec = @intCast(mtime), .nsec = @intCast(mtime_nsec) },
    };
    _ = try check(linux.utimensat(linux.AT.FDCWD, try toZ(&buf, path), &times, if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW));
}

/// Creates an empty file or updates its timestamps (like touch(1)).
pub fn touch(path: []const u8) Error!void {
    const fd = try open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .NOCTTY = true }, 0o644);
    defer close(fd);
    _ = linux.utimensat(fd, null, null, 0);
}

pub fn chdir(path: []const u8) Error!void {
    var buf: PathBuf = undefined;
    _ = try check(linux.chdir(try toZ(&buf, path)));
}

pub fn getcwd(buf: []u8) Error![]u8 {
    const r = try check(linux.getcwd(buf.ptr, buf.len));
    _ = r;
    return std.mem.sliceTo(buf, 0);
}

/// copy_file_range wrapper; returns bytes copied (0 at EOF).
pub fn copyFileRange(in: fd_t, out: fd_t, len: usize) Error!usize {
    return checkRetry(linux.copy_file_range, .{ in, null, out, null, len, 0 });
}

pub fn sendfile(out: fd_t, in: fd_t, len: usize) Error!usize {
    return checkRetry(linux.sendfile, .{ out, in, null, len });
}

/// Resolves a path to its canonical absolute form (like realpath(3)) using
/// /proc/self/fd.
pub fn realpath(path: []const u8, out: []u8) Error![]u8 {
    const fd = try open(path, .{ .ACCMODE = .RDONLY, .PATH = true }, 0);
    defer close(fd);
    var pbuf: [64]u8 = undefined;
    const p = std.fmt.bufPrint(&pbuf, "/proc/self/fd/{d}", .{fd}) catch unreachable;
    return readlink(p, out);
}

// ---------------------------------------------------------------------------
// Processes

pub fn getpid() pid_t {
    return linux.getpid();
}
pub fn getuid() u32 {
    return linux.getuid();
}
pub fn getgid() u32 {
    return linux.getgid();
}
pub fn geteuid() u32 {
    return linux.geteuid();
}

pub fn getgroups(out: []u32) []u32 {
    const r = linux.getgroups(out.len, out.ptr);
    if (linux.errno(r) != .SUCCESS) return out[0..0];
    return out[0..r];
}

pub fn fork() Error!pid_t {
    const r = try check(linux.fork());
    return @intCast(r);
}

/// Returns only on failure.
pub fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) Error!noreturn {
    return errorFromErrno(linux.errno(linux.execve(path, argv, envp)));
}

pub const WaitResult = struct {
    pid: pid_t,
    status: u32,

    pub fn exited(w: WaitResult) bool {
        return (w.status & 0x7f) == 0;
    }
    pub fn exitCode(w: WaitResult) u8 {
        return @truncate((w.status >> 8) & 0xff);
    }
    pub fn signaled(w: WaitResult) bool {
        return ((w.status & 0x7f) + 1) >> 1 > 0 and !w.exited() and (w.status & 0xff) != 0x7f;
    }
    pub fn stopped(w: WaitResult) bool {
        return (w.status & 0xff) == 0x7f;
    }
};

pub const WNOHANG = 1;
pub const WUNTRACED = 2;

pub fn waitpid(pid: pid_t, flags: u32) Error!WaitResult {
    var status: i32 = 0;
    const r = try checkRetry(linux.wait4, .{ pid, &status, flags, null });
    return .{ .pid = @intCast(r), .status = @bitCast(status) };
}

pub fn kill(pid: pid_t, sig: SIG) Error!void {
    _ = try check(linux.kill(pid, sig));
}

pub fn setsid() void {
    _ = linux.setsid();
}

pub fn setpgid(pid: pid_t, pgid: pid_t) void {
    _ = linux.setpgid(pid, pgid);
}

pub fn exit(code: u8) noreturn {
    linux.exit_group(code);
}

// ---------------------------------------------------------------------------
// Signals

pub const SignalHandler = *align(1) const fn (SIG) callconv(.c) void;

pub fn setSignalHandler(sig: SIG, handler: SignalHandler) void {
    var sa: linux.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = linux.sigemptyset(),
        .flags = linux.SA.RESTART,
    };
    _ = linux.sigaction(sig, &sa, null);
}

pub fn setSignalDefault(sig: SIG) void {
    var sa: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(sig, &sa, null);
}

pub fn setSignalIgnore(sig: SIG) void {
    var sa: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(sig, &sa, null);
}

pub fn raise(sig: SIG) void {
    _ = linux.kill(linux.getpid(), sig);
}

// ---------------------------------------------------------------------------
// Terminal

pub const termios = linux.termios;

pub fn tcgetattr(fd: fd_t) Error!termios {
    return std.posix.tcgetattr(fd) catch error.NotATerminal;
}

pub fn tcsetattr(fd: fd_t, t: termios) void {
    std.posix.tcsetattr(fd, .FLUSH, t) catch {};
}

pub fn tcsetattrNow(fd: fd_t, t: termios) void {
    std.posix.tcsetattr(fd, .NOW, t) catch {};
}

pub fn isatty(fd: fd_t) bool {
    var ws: std.posix.winsize = undefined;
    return linux.errno(linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&ws))) == .SUCCESS;
}

pub const Winsize = struct { rows: u16, cols: u16, xpixel: u16, ypixel: u16 };

pub fn getWinsize(fd: fd_t) ?Winsize {
    var ws: std.posix.winsize = undefined;
    if (linux.errno(linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&ws))) != .SUCCESS) return null;
    return .{ .rows = ws.row, .cols = ws.col, .xpixel = ws.xpixel, .ypixel = ws.ypixel };
}

// ---------------------------------------------------------------------------
// Time

/// Wall-clock time in nanoseconds since the Unix epoch.
pub fn realtimeNs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1_000_000_000 + @as(i64, @intCast(ts.nsec));
}

pub fn realtime() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

/// Monotonic clock in milliseconds.
pub fn monoMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

pub fn monoNs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1_000_000_000 + @as(i64, @intCast(ts.nsec));
}

pub fn sleepMs(ms: u64) void {
    var req: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    while (true) {
        var rem: linux.timespec = undefined;
        const r = linux.nanosleep(&req, &rem);
        if (linux.errno(r) == .INTR) {
            req = rem;
            continue;
        }
        break;
    }
}

pub fn yield() void {
    _ = linux.sched_yield();
}

pub fn uname() std.posix.utsname {
    return std.posix.uname();
}

pub fn cpuCount() usize {
    return std.Thread.getCpuCount() catch 2;
}

// ---------------------------------------------------------------------------
// Simple spin lock suitable for very short critical sections between the UI
// thread and the worker threads.

pub const SpinLock = struct {
    state: std.atomic.Value(u32) = .init(0),

    pub fn lock(l: *SpinLock) void {
        var spins: u32 = 0;
        while (l.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            spins += 1;
            if (spins > 64) {
                yield();
                spins = 0;
            } else {
                std.atomic.spinLoopHint();
            }
        }
    }

    pub fn unlock(l: *SpinLock) void {
        l.state.store(0, .release);
    }
};

test "toZ rejects interior NUL" {
    var buf: PathBuf = undefined;
    try std.testing.expectError(error.InvalidArgument, toZ(&buf, "a\x00b"));
    const z = try toZ(&buf, "/tmp");
    try std.testing.expectEqualStrings("/tmp", std.mem.sliceTo(z, 0));
}

pub fn unblockAllSignals() void {
    const set = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.SETMASK, &set, null);
}

/// Maps a file read-only. Returns an empty slice for empty files.
pub fn mmapRead(fd: fd_t, len: usize) Error![]const u8 {
    if (len == 0) return &.{};
    const r = linux.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    const e = linux.errno(r);
    if (e != .SUCCESS) return errorFromErrno(e);
    const p: [*]const u8 = @ptrFromInt(r);
    return p[0..len];
}

pub fn munmap(mem: []const u8) void {
    if (mem.len == 0) return;
    _ = linux.munmap(mem.ptr, mem.len);
}
