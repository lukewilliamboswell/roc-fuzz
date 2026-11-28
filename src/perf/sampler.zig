//! SIGPROF stack sampler for calls into Roc.
//!
//! Two clocks can drive SIGPROF. `ITIMER_PROF` delivers it after each
//! interval of process CPU time, but macOS caps its rate near 250 Hz whatever
//! interval is requested. The default `.ticker` mode instead runs one helper
//! thread that sleeps for the interval and sends SIGPROF to the profiled
//! thread with `pthread_kill`; that samples wall time on the profiled thread,
//! which is CPU time here because the workload never blocks.
//! The handler is async-signal-safe: it reads the interrupted registers from
//! the signal context and either walks frame records up to the host boundary
//! (`.frame_pointers`) or copies the raw stack between the interrupted sp and
//! the host boundary (`.snapshot`, for code without frame-pointer chains;
//! `unwind.zig` unwinds the copies after the pass). Either way it writes into
//! a buffer allocated before the timer starts, takes no lock, allocates
//! nothing and calls nothing that sets errno.

const std = @import("std");
const builtin = @import("builtin");
const capture = @import("capture.zig");

const native_arch = builtin.cpu.arch;

/// Set while the boundary function is inside `roc_star_run`.
pub var in_roc: bool = false;

pub inline fn enter() void {
    @atomicStore(bool, &in_roc, true, .release);
}

pub inline fn leave() void {
    @atomicStore(bool, &in_roc, false, .release);
}

/// One sample in `words`: a header word, then pc, lr, sp, the chain, and a
/// copy of the first stack words above sp (so a function that saves its
/// return address without setting x29 can be recovered offline).
pub const header_complete: usize = 1 << 48;
pub const header_len_mask: usize = 0xFFFF;
pub const stack_words = 32;

pub const Mode = enum { ticker, itimer };

/// What the handler records per sample.
pub const Capture = enum { frame_pointers, snapshot };

/// Snapshot record: header (copied words | truncated flag), pc, lr, sp, fp,
/// then the copied words starting at sp.
pub const snapshot_header_words = 5;
pub const header_truncated: usize = 1 << 49;
/// Largest stack copy per sample; deeper stacks keep the part nearest sp.
pub const snapshot_cap_bytes = 64 * 1024;

pub const Stats = struct {
    ticks: u64 = 0,
    samples: u64 = 0,
    outside: u64 = 0,
    other_thread: u64 = 0,
    dropped: u64 = 0,
    incomplete: u64 = 0,
    no_context: u64 = 0,
    truncated: u64 = 0,
    copied_bytes: u64 = 0,
    max_stack_bytes: u64 = 0,
};

var words: []usize = &.{};
var used: usize = 0;
var armed: bool = false;
var capture_mode: Capture = .frame_pointers;
var main_thread: std.c.pthread_t = undefined;
pub var stats: Stats = .{};

const Itimerval = extern struct { interval: std.c.timeval, value: std.c.timeval };
const itimer_prof: c_int = 2;
extern "c" fn setitimer(which: c_int, new: *const Itimerval, old: ?*Itimerval) c_int;

fn handler(_: std.c.SIG, _: *const std.c.siginfo_t, context: ?*anyopaque) callconv(.c) void {
    if (!@atomicLoad(bool, &armed, .acquire)) return;
    if (std.c.pthread_self() != main_thread) {
        stats.other_thread += 1;
        return;
    }
    if (!@atomicLoad(bool, &in_roc, .acquire)) {
        stats.outside += 1;
        return;
    }
    const regs = std.debug.cpu_context.fromPosixSignalContext(context) orelse {
        stats.no_context += 1;
        return;
    };
    var pc: usize = 0;
    var fp: usize = 0;
    var lr: usize = 0;
    var sp: usize = 0;
    switch (native_arch) {
        .aarch64 => {
            pc = regs.pc;
            fp = regs.x[29];
            lr = regs.x[30];
            sp = regs.sp;
        },
        .x86_64 => {
            pc = regs.gprs.get(.rip);
            fp = regs.gprs.get(.rbp);
            sp = regs.gprs.get(.rsp);
        },
        else => return,
    }
    if (capture_mode == .snapshot) {
        snapshotSample(pc, lr, sp, fp);
        return;
    }
    const need = 4 + capture.max_depth + stack_words;
    if (used + need > words.len) {
        stats.dropped += 1;
        return;
    }
    const slot = words[used..];
    const result = capture.walk(fp, sp, capture.boundary_fp, slot[4 .. 4 + capture.max_depth]);
    const boundary = capture.boundary_fp;
    const copied: usize = if (sp & 7 == 0 and sp < boundary) @min(stack_words, (boundary - sp) / 8) else 0;
    const source: [*]const usize = @ptrFromInt(if (copied == 0) @intFromPtr(slot.ptr) else sp);
    for (0..copied) |k| slot[4 + result.len + k] = source[k];
    slot[0] = result.len | (copied << 16) | (if (result.complete) header_complete else 0);
    slot[1] = pc;
    slot[2] = lr;
    slot[3] = sp;
    used += 4 + result.len + copied;
    stats.samples += 1;
    if (!result.complete) stats.incomplete += 1;
}

fn snapshotSample(pc: usize, lr: usize, sp: usize, fp: usize) void {
    const boundary = capture.boundary_fp;
    if (sp & 7 != 0 or sp >= boundary) {
        stats.dropped += 1;
        return;
    }
    const stack_bytes = boundary - sp;
    const copy_bytes = @min(stack_bytes, snapshot_cap_bytes);
    const copy_words = copy_bytes / 8;
    if (used + snapshot_header_words + copy_words > words.len) {
        stats.dropped += 1;
        return;
    }
    const slot = words[used..];
    const truncated = copy_bytes < stack_bytes;
    slot[0] = copy_words | (if (truncated) header_truncated else 0);
    slot[1] = pc;
    slot[2] = lr;
    slot[3] = sp;
    slot[4] = fp;
    const source: [*]const usize = @ptrFromInt(sp);
    @memcpy(slot[snapshot_header_words..][0..copy_words], source[0..copy_words]);
    used += snapshot_header_words + copy_words;
    stats.samples += 1;
    stats.copied_bytes += copy_bytes;
    if (stack_bytes > stats.max_stack_bytes) stats.max_stack_bytes = stack_bytes;
    if (truncated) stats.truncated += 1;
}

/// Allocate room for `max_samples` and install the handler; the timer is not
/// started yet. A snapshot buffer is reserved at `snapshot_bytes` in total
/// (the C allocator maps it lazily, so untouched pages cost nothing).
pub fn install(gpa: std.mem.Allocator, max_samples: usize, requested_capture: Capture, snapshot_bytes: usize) !void {
    capture_mode = requested_capture;
    const total_words = switch (requested_capture) {
        .frame_pointers => max_samples * 96 + 4 + capture.max_depth + stack_words,
        .snapshot => snapshot_bytes / 8 + snapshot_header_words + snapshot_cap_bytes / 8,
    };
    words = try gpa.alloc(usize, total_words);
    used = 0;
    stats = .{};
    main_thread = std.c.pthread_self();
    var action: std.c.Sigaction = .{
        .handler = .{ .sigaction = &handler },
        .mask = undefined,
        .flags = std.c.SA.SIGINFO | std.c.SA.RESTART,
    };
    _ = std.c.sigemptyset(&action.mask);
    if (std.c.sigaction(.PROF, &action, null) != 0) return error.CannotInstallSignalHandler;
}

/// Free the sample buffer once its samples have been read, so a long-lived
/// process (`profile --serve`) can profile again.
pub fn release(gpa: std.mem.Allocator) void {
    if (words.len > 0) gpa.free(words);
    words = &.{};
    used = 0;
}

var mode: Mode = .ticker;
var ticker_running: bool = false;
var ticker_thread: std.c.pthread_t = undefined;
var ticker_interval_ns: u64 = 0;

const MachTimebase = extern struct { numer: u32, denom: u32 };
extern "c" fn mach_timebase_info(info: *MachTimebase) c_int;
extern "c" fn mach_absolute_time() u64;
extern "c" fn mach_wait_until(deadline: u64) c_int;

fn tickerNow() u64 {
    if (builtin.os.tag.isDarwin()) return mach_absolute_time();
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn tickerWait(deadline: u64) void {
    if (builtin.os.tag.isDarwin()) {
        _ = mach_wait_until(deadline);
    } else {
        const ts: std.c.timespec = .{
            .sec = @intCast(deadline / std.time.ns_per_s),
            .nsec = @intCast(deadline % std.time.ns_per_s),
        };
        _ = std.c.clock_nanosleep(.MONOTONIC, .{ .ABSTIME = true }, &ts, null);
    }
}

fn ticker(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    // Sleep to absolute deadlines so oversleeping does not lower the rate.
    var timebase: MachTimebase = .{ .numer = 1, .denom = 1 };
    if (builtin.os.tag.isDarwin()) _ = mach_timebase_info(&timebase);
    const step = @max(1, ticker_interval_ns * timebase.denom / timebase.numer);
    // Sleep in slices of at most 10 ms so `stop` never waits out a long
    // interval.
    const slice = @max(1, 10 * std.time.ns_per_ms * timebase.denom / timebase.numer);
    var deadline = tickerNow();
    outer: while (@atomicLoad(bool, &ticker_running, .acquire)) {
        deadline += step;
        const now = tickerNow();
        if (deadline < now) deadline = now + step;
        while (true) {
            const t = tickerNow();
            if (t >= deadline) break;
            tickerWait(@min(deadline, t + slice));
            if (!@atomicLoad(bool, &ticker_running, .acquire)) break :outer;
        }
        _ = @atomicRmw(u64, &stats.ticks, .Add, 1, .monotonic);
        _ = std.c.pthread_kill(main_thread, .PROF);
    }
    return null;
}

pub fn start(interval_us: u32, requested: Mode) !void {
    mode = requested;
    @atomicStore(bool, &armed, true, .release);
    if (mode == .ticker) {
        ticker_interval_ns = @as(u64, interval_us) * std.time.ns_per_us;
        @atomicStore(bool, &ticker_running, true, .release);
        if (std.c.pthread_create(&ticker_thread, null, &ticker, null) != .SUCCESS) return error.CannotStartTicker;
        return;
    }
    const tv: std.c.timeval = .{ .sec = @intCast(interval_us / 1_000_000), .usec = @intCast(interval_us % 1_000_000) };
    const value: Itimerval = .{ .interval = tv, .value = tv };
    if (setitimer(itimer_prof, &value, null) != 0) return error.CannotStartTimer;
}

pub fn stop() void {
    if (mode == .ticker) {
        @atomicStore(bool, &ticker_running, false, .release);
        _ = std.c.pthread_join(ticker_thread, null);
        @atomicStore(bool, &armed, false, .release);
        return;
    }
    const zero: std.c.timeval = .{ .sec = 0, .usec = 0 };
    const value: Itimerval = .{ .interval = zero, .value = zero };
    _ = setitimer(itimer_prof, &value, null);
    @atomicStore(bool, &armed, false, .release);
}

pub const Sample = struct { pc: usize, lr: usize, sp: usize, chain: []const usize, stack: []const usize, complete: bool };

pub const Iterator = struct {
    index: usize = 0,
    pub fn next(self: *Iterator) ?Sample {
        if (self.index >= used) return null;
        const header = words[self.index];
        const len = header & header_len_mask;
        const copied = (header >> 16) & 0xFFFF;
        const sample: Sample = .{
            .pc = words[self.index + 1],
            .lr = words[self.index + 2],
            .sp = words[self.index + 3],
            .chain = words[self.index + 4 .. self.index + 4 + len],
            .stack = words[self.index + 4 + len .. self.index + 4 + len + copied],
            .complete = header & header_complete != 0,
        };
        self.index += 4 + len + copied;
        return sample;
    }
};

pub fn samples() Iterator {
    return .{};
}

pub const Snapshot = struct { pc: usize, lr: usize, sp: usize, fp: usize, stack: []const usize, truncated: bool };

pub const SnapshotIterator = struct {
    index: usize = 0,
    pub fn next(self: *SnapshotIterator) ?Snapshot {
        if (self.index >= used) return null;
        const header = words[self.index];
        const copied = header & 0xFFFF_FFFF;
        const base = self.index + snapshot_header_words;
        const s: Snapshot = .{
            .pc = words[self.index + 1],
            .lr = words[self.index + 2],
            .sp = words[self.index + 3],
            .fp = words[self.index + 4],
            .stack = words[base .. base + copied],
            .truncated = header & header_truncated != 0,
        };
        self.index = base + copied;
        return s;
    }
};

pub fn snapshots() SnapshotIterator {
    return .{};
}

test "Linux ticker samples the interrupted thread" {
    if (builtin.os.tag != .linux or native_arch != .x86_64) return error.SkipZigTest;

    var previous: std.c.Sigaction = undefined;
    try std.testing.expectEqual(0, std.c.sigaction(.PROF, null, &previous));
    defer _ = std.c.sigaction(.PROF, &previous, null);

    const boundary = capture.boundary_fp;
    capture.boundary_fp = @frameAddress();
    defer capture.boundary_fp = boundary;

    try install(std.testing.allocator, 0, .snapshot, 1024 * 1024);
    defer release(std.testing.allocator);
    try start(1000, .ticker);
    enter();
    const deadline = tickerNow() + 100 * std.time.ns_per_ms;
    while (tickerNow() < deadline) std.atomic.spinLoopHint();
    leave();
    stop();

    try std.testing.expect(stats.ticks > 0);
    try std.testing.expectEqual(0, stats.no_context);
    var it = snapshots();
    const sample = it.next() orelse return error.NoSamples;
    try std.testing.expect(sample.pc != 0 and sample.sp < capture.boundary_fp);
    try std.testing.expect(sample.stack.len > 0);
}
