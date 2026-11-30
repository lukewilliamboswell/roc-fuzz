//! SIGPROF stack sampler for calls into Roc.
//!
//! Two clocks can drive SIGPROF. `ITIMER_PROF` delivers it after each
//! interval of process CPU time, but macOS caps its rate near 250 Hz whatever
//! interval is requested. The default `.ticker` mode instead runs one helper
//! thread that sleeps for the interval and sends SIGPROF to the profiled
//! thread with `pthread_kill`; that samples wall time on the profiled thread,
//! which is CPU time here because the workload never blocks.
//! The handler reads the interrupted registers from the signal context and
//! either walks frame records up to the host boundary (`.frame_pointers`) or
//! unwinds the live stack with the executable's unwind tables (`.tables`, for
//! code without frame-pointer chains; see the note on signal safety in
//! `unwind.zig`). Either way it records only return addresses, so a sample
//! costs the same whatever the stack's size, into a buffer allocated before
//! the timer starts; it takes no lock and allocates nothing.

const std = @import("std");
const builtin = @import("builtin");
const capture = @import("capture.zig");
const unwind = @import("unwind.zig");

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
pub const Capture = enum { frame_pointers, tables };

/// Table-unwound record: header (frames | complete | elided), pc, the stack's
/// size in bytes, then the return addresses innermost first.
pub const tables_header_words = 3;
pub const header_elided: usize = 1 << 50;
/// Return addresses kept per sample. A deeper stack keeps its innermost and
/// outermost halves, so its root (and the entry point) stays known.
pub const max_frames = 1024;
/// Words reserved per expected sample: room for a whole kept stack, so deep
/// recursion does not fill the buffer. The buffer is mapped lazily, so only
/// what the samples use costs memory.
pub const reserve_words_per_sample = tables_header_words + max_frames;

/// The unwinder the `.tables` handler uses, set by `install`.
var table_unwinder: ?*unwind.Unwinder = null;

pub const Stats = struct {
    ticks: u64 = 0,
    samples: u64 = 0,
    outside: u64 = 0,
    other_thread: u64 = 0,
    dropped: u64 = 0,
    incomplete: u64 = 0,
    no_context: u64 = 0,
    /// Samples deeper than `max_frames`, whose middle frames are left out.
    elided: u64 = 0,
    /// Return addresses recorded.
    frames: u64 = 0,
    max_stack_bytes: u64 = 0,
    max_depth: u64 = 0,
    /// Time spent inside the handler, in `tickerNow` units.
    handler_ticks: u64 = 0,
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
    if (capture_mode == .tables) {
        const t0 = tickerNow();
        tablesSample(pc, lr, sp, fp);
        stats.handler_ticks += tickerNow() -% t0;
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

fn tablesSample(pc: usize, lr: usize, sp: usize, fp: usize) void {
    const u = table_unwinder orelse {
        stats.dropped += 1;
        return;
    };
    const boundary = capture.boundary_fp;
    if (sp & 7 != 0 or sp >= boundary) {
        stats.incomplete += 1;
        stats.dropped += 1;
        return;
    }
    if (used + tables_header_words + max_frames > words.len) {
        stats.dropped += 1;
        return;
    }
    const slot = words[used..];
    // The boundary's own frame record is the last memory a rule may read.
    const r = u.unwind(.{ .pc = pc, .sp = sp, .fp = fp, .lr = lr }, .live(sp, boundary + 16), .interrupted, slot[tables_header_words..][0..max_frames]);
    slot[0] = r.len | (if (r.complete) header_complete else 0) | (if (r.elided > 0) header_elided else 0);
    slot[1] = pc;
    slot[2] = boundary - sp;
    used += tables_header_words + r.len;
    stats.samples += 1;
    stats.frames += r.len;
    if (!r.complete) stats.incomplete += 1;
    if (r.elided > 0) stats.elided += 1;
    stats.max_stack_bytes = @max(stats.max_stack_bytes, boundary - sp);
    stats.max_depth = @max(stats.max_depth, r.len + r.elided);
}

/// Allocate room for `max_samples` and install the handler; the timer is not
/// started yet. `.tables` needs the unwinder it will use (prepared by
/// `Unwinder.init`). The buffer is reserved for `max_samples` of average
/// depth (the C allocator maps it lazily, so untouched pages cost nothing);
/// samples that do not fit are counted as dropped.
pub fn install(gpa: std.mem.Allocator, max_samples: usize, requested_capture: Capture, unwinder: ?*unwind.Unwinder) !void {
    capture_mode = requested_capture;
    table_unwinder = unwinder;
    if (requested_capture == .tables and unwinder == null) return error.NoUnwinder;
    const total_words = switch (requested_capture) {
        .frame_pointers => max_samples * 96 + 4 + capture.max_depth + stack_words,
        .tables => @min(max_samples * reserve_words_per_sample, 64 << 20) + tables_header_words + max_frames,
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

const TimeConstraintPolicy = extern struct { period: u32, computation: u32, constraint: u32, preemptible: c_int };
const thread_time_constraint_policy: c_int = 2;
extern "c" fn mach_thread_self() u32;
extern "c" fn thread_policy_set(thread: u32, flavor: c_int, info: *anyopaque, count: u32) c_int;

/// Whether the ticker thread got real-time scheduling.
pub var ticker_realtime: bool = false;

/// Ask macOS to wake the ticker on time. A default thread's sleeps are
/// coalesced with other timers, which held the rate near 1 kHz whatever
/// interval was asked for; a time-constraint thread is woken at its
/// deadline. It computes for microseconds per period, so it costs nothing.
fn tickerRealtime(step: u64) void {
    if (!builtin.os.tag.isDarwin()) return;
    const period: u32 = @intCast(@min(step, std.math.maxInt(u32)));
    var policy: TimeConstraintPolicy = .{ .period = period, .computation = @max(1, period / 10), .constraint = period, .preemptible = 1 };
    ticker_realtime = thread_policy_set(mach_thread_self(), thread_time_constraint_policy, &policy, 4) == 0;
}

fn ticker(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    // Sleep to absolute deadlines so oversleeping does not lower the rate.
    var timebase: MachTimebase = .{ .numer = 1, .denom = 1 };
    if (builtin.os.tag.isDarwin()) _ = mach_timebase_info(&timebase);
    const step = @max(1, ticker_interval_ns * timebase.denom / timebase.numer);
    if (builtin.os.tag == .linux) {
        // Timer slack is per thread. Request 1 ns for the sampling ticker
        // without changing the measured thread's clock or scheduling.
        const linux = std.os.linux;
        _ = linux.prctl(@backingInt(linux.PR.SET_TIMERSLACK), 1, 0, 0, 0);
    }
    tickerRealtime(step);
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

/// A sample unwound by the handler from the unwind tables.
pub const Unwound = struct { pc: usize, stack_bytes: usize, frames: []const usize, complete: bool, elided: bool };

pub const UnwoundIterator = struct {
    index: usize = 0,
    pub fn next(self: *UnwoundIterator) ?Unwound {
        if (self.index >= used) return null;
        const header = words[self.index];
        const len = header & 0xFFFF_FFFF;
        const base = self.index + tables_header_words;
        const u: Unwound = .{
            .pc = words[self.index + 1],
            .stack_bytes = words[self.index + 2],
            .frames = words[base .. base + len],
            .complete = header & header_complete != 0,
            .elided = header & header_elided != 0,
        };
        self.index = base + len;
        return u;
    }
};

pub fn unwound() UnwoundIterator {
    return .{};
}

/// Seconds the handler spent, from `stats.handler_ticks`.
pub fn handlerSeconds() f64 {
    var ticks: f64 = @floatFromInt(stats.handler_ticks);
    if (builtin.os.tag.isDarwin()) {
        var timebase: MachTimebase = .{ .numer = 1, .denom = 1 };
        _ = mach_timebase_info(&timebase);
        ticks = ticks * @as(f64, @floatFromInt(timebase.numer)) / @as(f64, @floatFromInt(timebase.denom));
    }
    return ticks / 1e9;
}

test "Linux ticker samples the interrupted thread" {
    if (builtin.os.tag != .linux or native_arch != .x86_64) return error.SkipZigTest;

    var previous: std.c.Sigaction = undefined;
    try std.testing.expectEqual(0, std.c.sigaction(.PROF, null, &previous));
    defer _ = std.c.sigaction(.PROF, &previous, null);

    const boundary = capture.boundary_fp;
    capture.boundary_fp = @frameAddress();
    defer capture.boundary_fp = boundary;

    try install(std.testing.allocator, 1000, .frame_pointers, null);
    defer release(std.testing.allocator);
    try start(1000, .ticker);
    enter();
    const deadline = tickerNow() + 100 * std.time.ns_per_ms;
    while (tickerNow() < deadline) std.atomic.spinLoopHint();
    leave();
    stop();

    try std.testing.expect(stats.ticks > 0);
    try std.testing.expectEqual(0, stats.no_context);
    var it = samples();
    const sample = it.next() orelse return error.NoSamples;
    try std.testing.expect(sample.pc != 0 and sample.sp < capture.boundary_fp);
    try std.testing.expect(sample.stack.len > 0);
}

noinline fn spinBoundary(ms: u64) void {
    capture.boundary_fp = @frameAddress();
    spinMiddle(ms);
}

noinline fn spinMiddle(ms: u64) void {
    spinLeaf(ms);
    std.mem.doNotOptimizeAway(ms);
}

noinline fn spinLeaf(ms: u64) void {
    enter();
    const deadline = tickerNow() + ms * std.time.ns_per_ms;
    var x: u64 = 0;
    while (tickerNow() < deadline) x +%= 1;
    std.mem.doNotOptimizeAway(x);
    leave();
}

test "the tables handler unwinds the live stack to the boundary" {
    if (builtin.os.tag != .macos or native_arch != .aarch64) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var previous: std.c.Sigaction = undefined;
    try std.testing.expectEqual(0, std.c.sigaction(.PROF, null, &previous));
    defer _ = std.c.sigaction(.PROF, &previous, null);
    const boundary = capture.boundary_fp;
    defer capture.boundary_fp = boundary;

    var image = try capture.loadImage(gpa);
    defer gpa.free(image.function_starts);
    var u = unwind.Unwinder.init(gpa, &image, .{ 0, 0 });
    defer u.deinit();
    if (!u.hasTables()) return error.SkipZigTest;
    u.boundary_fn = u.fdeBounds(@intFromPtr(&spinBoundary)) orelse return error.SkipZigTest;
    try install(gpa, 2000, .tables, &u);
    defer release(gpa);
    try start(200, .ticker);
    spinBoundary(100);
    stop();

    try std.testing.expect(stats.samples > 10);
    var it = unwound();
    var complete: u64 = 0;
    while (it.next()) |sample| {
        if (sample.complete) complete += 1;
        try std.testing.expect(sample.stack_bytes > 0);
    }
    // A sample can land in the clock read outside the executable; nearly
    // all reach the boundary.
    try std.testing.expect(complete * 10 >= stats.samples * 9);
}
