//! Worker thread pool. The UI thread never blocks on the file system: it
//! submits jobs (directory listings, previews, image decoding, ...) and gets
//! completed jobs back through a queue whose eventfd is part of the main
//! poll() set.
const std = @import("std");
const sys = @import("sys.zig");

pub const Priority = enum(u2) { high = 0, normal = 1, low = 2 };

pub const Job = struct {
    /// Runs in a worker thread.
    run: *const fn (*Job) void,
    /// Runs in the UI thread after `run` (or instead of it when cancelled);
    /// must free the job.
    finish: *const fn (*Job, ctx: *anyopaque) void,
    cancelled: std.atomic.Value(bool) = .init(false),
    /// True once `run` has executed (false if it was skipped).
    ran: bool = false,
    next: ?*Job = null,

    pub fn cancel(j: *Job) void {
        j.cancelled.store(true, .monotonic);
    }

    pub fn isCancelled(j: *const Job) bool {
        return j.cancelled.load(.monotonic);
    }
};

const Fifo = struct {
    head: ?*Job = null,
    tail: ?*Job = null,
    len: usize = 0,

    fn push(q: *Fifo, j: *Job) void {
        j.next = null;
        if (q.tail) |t| t.next = j else q.head = j;
        q.tail = j;
        q.len += 1;
    }

    fn pushFront(q: *Fifo, j: *Job) void {
        j.next = q.head;
        q.head = j;
        if (q.tail == null) q.tail = j;
        q.len += 1;
    }

    fn pop(q: *Fifo) ?*Job {
        const h = q.head orelse return null;
        q.head = h.next;
        if (q.head == null) q.tail = null;
        h.next = null;
        q.len -= 1;
        return h;
    }
};

pub const Pool = struct {
    gpa: std.mem.Allocator,
    lock: sys.SpinLock = .{},
    queues: [3]Fifo = .{ .{}, .{}, .{} },
    /// Semaphore eventfd counting queued jobs (workers block on it).
    sem: sys.fd_t,
    done_lock: sys.SpinLock = .{},
    done: Fifo = .{},
    /// Non-blocking eventfd the UI thread polls for completions.
    wake_fd: sys.fd_t,
    threads: []std.Thread = &.{},
    stopping: std.atomic.Value(bool) = .init(false),
    busy: std.atomic.Value(u32) = .init(0),

    pub fn init(gpa: std.mem.Allocator, n_threads: usize) !*Pool {
        const p = try gpa.create(Pool);
        errdefer gpa.destroy(p);
        p.* = .{
            .gpa = gpa,
            .sem = try sys.eventfd(0, true, false),
            .wake_fd = try sys.eventfd(0, false, true),
        };
        const n = @max(1, n_threads);
        p.threads = try gpa.alloc(std.Thread, n);
        var started: usize = 0;
        errdefer {
            p.stopping.store(true, .release);
            for (0..started) |_| sys.eventfdSignal(p.sem);
            for (p.threads[0..started]) |t| t.join();
            gpa.free(p.threads);
        }
        while (started < n) : (started += 1) {
            p.threads[started] = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, worker, .{p});
        }
        return p;
    }

    pub fn deinit(p: *Pool, ctx: *anyopaque) void {
        p.stopping.store(true, .release);
        // cancel everything still queued
        p.lock.lock();
        for (&p.queues) |*q| {
            while (q.pop()) |j| {
                j.cancel();
                p.pushDone(j);
            }
        }
        p.lock.unlock();
        for (p.threads) |_| sys.eventfdSignal(p.sem);
        for (p.threads) |t| t.join();
        _ = p.drain(ctx);
        p.gpa.free(p.threads);
        sys.close(p.sem);
        sys.close(p.wake_fd);
        p.gpa.destroy(p);
    }

    pub fn submit(p: *Pool, j: *Job, prio: Priority) void {
        p.lock.lock();
        p.queues[@backingInt(prio)].push(j);
        p.lock.unlock();
        sys.eventfdSignal(p.sem);
    }

    /// Like submit, but jumps ahead of queued jobs of the same priority.
    pub fn submitFront(p: *Pool, j: *Job, prio: Priority) void {
        p.lock.lock();
        p.queues[@backingInt(prio)].pushFront(j);
        p.lock.unlock();
        sys.eventfdSignal(p.sem);
    }

    fn take(p: *Pool) ?*Job {
        p.lock.lock();
        defer p.lock.unlock();
        for (&p.queues) |*q| {
            if (q.pop()) |j| return j;
        }
        return null;
    }

    fn pushDone(p: *Pool, j: *Job) void {
        p.done_lock.lock();
        p.done.push(j);
        p.done_lock.unlock();
        sys.eventfdSignal(p.wake_fd);
    }

    /// Posts an object to the UI thread (used by jobs for partial results).
    pub fn post(p: *Pool, j: *Job) void {
        j.ran = true;
        p.pushDone(j);
    }

    fn worker(p: *Pool) void {
        while (true) {
            _ = sys.eventfdWait(p.sem);
            if (p.stopping.load(.acquire)) return;
            const j = p.take() orelse continue;
            if (!j.isCancelled()) {
                _ = p.busy.fetchAdd(1, .monotonic);
                j.run(j);
                j.ran = true;
                _ = p.busy.fetchSub(1, .monotonic);
            }
            p.pushDone(j);
        }
    }

    /// Calls `finish` of every completed job. Returns how many were handled.
    pub fn drain(p: *Pool, ctx: *anyopaque) usize {
        sys.eventfdDrain(p.wake_fd);
        p.done_lock.lock();
        var list = p.done;
        p.done = .{};
        p.done_lock.unlock();
        var n: usize = 0;
        while (list.pop()) |j| {
            j.finish(j, ctx);
            n += 1;
        }
        return n;
    }

    pub fn pending(p: *Pool) usize {
        p.lock.lock();
        defer p.lock.unlock();
        var n: usize = 0;
        for (p.queues) |q| n += q.len;
        return n + p.busy.load(.monotonic);
    }
};

test "pool runs jobs and returns them" {
    const gpa = std.testing.allocator;
    const T = struct {
        job: Job,
        value: u64,
        result: u64 = 0,
        fn run(j: *Job) void {
            const self: *@This() = @fieldParentPtr("job", j);
            self.result = self.value * 2;
        }
        fn finish(j: *Job, ctx: *anyopaque) void {
            const self: *@This() = @fieldParentPtr("job", j);
            const sum: *u64 = @ptrCast(@alignCast(ctx));
            sum.* += self.result;
            std.testing.allocator.destroy(self);
        }
    };
    var p = try Pool.init(gpa, 3);
    var sum: u64 = 0;
    for (0..50) |i| {
        const t = try gpa.create(T);
        t.* = .{ .job = .{ .run = T.run, .finish = T.finish }, .value = i };
        p.submit(&t.job, if (i % 2 == 0) .high else .low);
    }
    var handled: usize = 0;
    var tries: usize = 0;
    while (handled < 50 and tries < 2000) : (tries += 1) {
        var fds = [_]sys.pollfd{.{ .fd = p.wake_fd, .events = sys.POLL.IN, .revents = 0 }};
        _ = try sys.poll(&fds, 100);
        handled += p.drain(&sum);
    }
    p.deinit(&sum);
    try std.testing.expectEqual(@as(usize, 50), handled);
    try std.testing.expectEqual(@as(u64, 49 * 50), sum);
}
