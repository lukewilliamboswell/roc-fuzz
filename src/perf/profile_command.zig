//! `TARGET profile [PATH...] [--time=SECONDS] [--iterations=N] [--output=DIR] [--interval-us=N] [--unwind=auto|frame-pointers|tables]`
//!
//! Runs in-process, without libFuzzer or the quality supervisor, over the
//! target's declared examples plus every file under the given corpus
//! directories or input files (default `.roc-star/corpus` when it exists).
//! Three separate passes keep measurements from perturbing each other:
//!
//! 1. metrics: each input once for counters, coverage and stack depth, plus
//!    repeats for time and hardware counters (minimum over the repeats; a
//!    run shorter than `batch_target_ns` is timed in batches and divided);
//! 2. cpu: the workload in a loop until the budget, sampled by SIGPROF;
//! 3. allocations: each input once with exact allocation hooks.
//!
//! Stacks come from the frame-pointer chain when Roc's generated code keeps
//! one (the `--fuzz` build) and from the image's unwind tables otherwise
//! (`unwind.zig`); `--unwind` overrides the choice.
//!
//! A crashing input ends the command (the host's normal crash path); the
//! input's name is printed first.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("../roc_platform_abi.zig");
const quality = @import("../quality_runner.zig");
const capture = @import("capture.zig");
const sampler = @import("sampler.zig");
const alloc_profile = @import("alloc_profile.zig");
const counters = @import("counters.zig");
const model = @import("model.zig");
const report = @import("report.zig");
const unwind = @import("unwind.zig");
const suite_wire = @import("../suite_wire.zig");
const bench_stats = @import("bench_stats.zig");
const serve = @import("profile_serve.zig");
const agent = @import("agent.zig");

pub const Counters = struct { allocs: u64, requested_bytes: u64 };

pub const Host = struct {
    target_name: []const u8,
    selected: u64,
    held_target: *const fn () *abi.Target,
    /// Reset per-input observation state before one run.
    reset: *const fn () void,
    make_input: *const fn (bytes: []const u8) abi.RocListWith(u8, false),
    examples: *const fn (std.mem.Allocator) anyerror![]const quality.Example,
    counters: *const fn () Counters,
    /// The target's `show` rendering of an input (as `TARGET show`); used by
    /// `profile --serve`.
    show: ?*const fn (std.mem.Allocator, []const u8) anyerror![]const u8 = null,
};

/// The input being run, for the host's crash message.
pub var current_name: ?[]const u8 = null;

const metrics_repeats = 7;
/// A run shorter than this is timed as a batch of runs (the clock ticks at
/// 41.7 ns and reading it costs about as much).
const batch_threshold_ns = 20_000;
/// Aim for batches of about this long.
const batch_target_ns = 200_000;
const max_batch = 4096;

pub const Item = struct { name: []const u8, bytes: []const u8 };

pub const UnwindChoice = enum { auto, @"frame-pointers", tables };

pub const Options = struct {
    paths: std.ArrayList([]const u8) = .empty,
    probe_inputs_only: bool = false,
    time_s: ?f64 = null,
    iterations: ?u64 = null,
    output: []const u8 = ".roc-star/profile",
    interval_us: u32 = 250,
    timer: sampler.Mode = .ticker,
    unwind: UnwindChoice = .auto,
    source_dirs: std.ArrayList([]const u8) = .empty,
    serve: bool = false,
    port: ?u16 = null,
    open_browser: bool = true,
};

pub fn io() std.Io {
    std.Io.Threaded.global_single_threaded.allocator = std.heap.c_allocator;
    return std.Io.Threaded.global_single_threaded.io();
}

fn writeFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = std.c.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    writeFd(1, std.fmt.bufPrint(&buffer, fmt, args) catch return);
}

pub fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    var buffer: [4096]u8 = undefined;
    writeFd(2, "roc-star profile: ");
    writeFd(2, std.fmt.bufPrint(&buffer, fmt, args) catch "error");
    writeFd(2, "\n");
    std.c._exit(2);
}

extern "c" fn clock_getres(clock: std.c.clockid_t, resolution: *std.c.timespec) c_int;

pub fn clockTickNs() ?f64 {
    if (builtin.os.tag == .macos) {
        if (timebase.denom == 0 and mach_timebase_info(&timebase) != 0) return null;
        return @as(f64, @floatFromInt(timebase.numer)) / @as(f64, @floatFromInt(timebase.denom));
    }
    var ts: std.c.timespec = undefined;
    if (clock_getres(.MONOTONIC, &ts) != 0) return null;
    return @floatFromInt(ts.sec * std.time.ns_per_s + ts.nsec);
}

const MachTimebase = extern struct { numer: u32, denom: u32 };
extern "c" fn mach_timebase_info(info: *MachTimebase) c_int;
extern "c" fn mach_absolute_time() u64;
var timebase: MachTimebase = .{ .numer = 0, .denom = 0 };

/// Monotonic nanoseconds. On macOS, `mach_absolute_time` (the 24 MHz tick,
/// 41.7 ns) with the timebase read once: `clock_gettime(CLOCK_MONOTONIC)`
/// has only microseconds, and `clock_gettime_nsec_np` asks for the timebase
/// on every call.
pub fn nowNs() u64 {
    if (builtin.os.tag == .macos) {
        if (timebase.denom == 0) _ = mach_timebase_info(&timebase);
        const t = mach_absolute_time();
        if (timebase.numer == timebase.denom) return t;
        return @intCast(@as(u128, t) * timebase.numer / timebase.denom);
    }
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const file = std.c.fopen(path_z.ptr, "rb") orelse return error.CannotReadFile;
    defer _ = std.c.fclose(file);
    var bytes: std.ArrayList(u8) = .empty;
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = std.c.fread(&chunk, 1, chunk.len, file);
        if (n == 0) break;
        try bytes.appendSlice(allocator, chunk[0..n]);
        if (bytes.items.len > quality.max_input_len) return error.FileTooBig;
    }
    return bytes.toOwnedSlice(allocator);
}

fn lessItem(_: void, a: Item, b: Item) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn addPath(allocator: std.mem.Allocator, items: *std.ArrayList(Item), path: []const u8) !void {
    var dir = std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => {
            try items.append(allocator, .{ .name = path, .bytes = try readFile(allocator, path) });
            return;
        },
        else => return err,
    };
    defer dir.close(io());
    const start = items.items.len;
    var iterator = dir.iterate();
    while (try iterator.next(io())) |entry| {
        if (entry.kind != .file) continue;
        const file_path = try std.fs.path.join(allocator, &.{ path, entry.name });
        const bytes = readFile(allocator, file_path) catch continue;
        try items.append(allocator, .{ .name = file_path, .bytes = bytes });
    }
    std.mem.sort(Item, items.items[start..], {}, lessItem);
}

fn parse(allocator: std.mem.Allocator, argc: usize, argv: [*][*:0]u8) !Options {
    var options: Options = .{};
    var index: usize = 2;
    while (index < argc) : (index += 1) {
        const arg = std.mem.span(argv[index]);
        if (suite_wire.active() and std.mem.eql(u8, arg, "--probe-inputs-only")) {
            options.probe_inputs_only = true;
        } else if (std.mem.startsWith(u8, arg, "--time=")) {
            options.time_s = std.fmt.parseFloat(f64, arg[7..]) catch fail("invalid --time: {s}", .{arg[7..]});
        } else if (std.mem.startsWith(u8, arg, "--iterations=")) {
            options.iterations = std.fmt.parseInt(u64, arg[13..], 10) catch fail("invalid --iterations: {s}", .{arg[13..]});
        } else if (std.mem.startsWith(u8, arg, "--output=")) {
            options.output = arg[9..];
            if (options.output.len == 0) fail("--output must not be empty", .{});
        } else if (std.mem.startsWith(u8, arg, "--interval-us=")) {
            options.interval_us = std.fmt.parseInt(u32, arg[14..], 10) catch fail("invalid --interval-us: {s}", .{arg[14..]});
            if (options.interval_us == 0) fail("--interval-us must be positive", .{});
        } else if (std.mem.startsWith(u8, arg, "--source-dir=")) {
            try options.source_dirs.append(allocator, arg[13..]);
        } else if (std.mem.startsWith(u8, arg, "--unwind=")) {
            options.unwind = std.meta.stringToEnum(UnwindChoice, arg[9..]) orelse fail("invalid --unwind: {s} (auto, frame-pointers or tables)", .{arg[9..]});
        } else if (std.mem.eql(u8, arg, "--serve")) {
            options.serve = true;
        } else if (std.mem.startsWith(u8, arg, "--port=")) {
            options.port = std.fmt.parseInt(u16, arg[7..], 10) catch fail("invalid --port: {s}", .{arg[7..]});
        } else if (std.mem.eql(u8, arg, "--no-open")) {
            options.open_browser = false;
        } else if (std.mem.eql(u8, arg, "--timer=itimer")) {
            options.timer = .itimer;
        } else if (std.mem.eql(u8, arg, "--timer=ticker")) {
            options.timer = .ticker;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            writeFd(1,
                \\TARGET profile [PATH...] [OPTION...]
                \\  Profile CPU, allocations and coverage over the declared examples and the
                \\  files or directories named (default .roc-star/corpus). To measure a Bench
                \\  workload, use TARGET bench instead.
                \\
                \\  --time=SECONDS        length of the CPU sampling pass (default 5)
                \\  --iterations=N        or this many passes over the inputs
                \\  --interval-us=N       sampling interval (default 250)
                \\  --timer=ticker|itimer what drives the sampling signal (default ticker)
                \\  --unwind=auto|frame-pointers|tables  how stacks are walked (default auto)
                \\  --output=DIR          where profile.json and the reports go (default .roc-star/profile)
                \\  --source-dir=DIR      also look for the app's .roc files here
                \\  --serve [--port=N] [--no-open]  keep serving the report to profile inputs again
                \\  --agent               print one compact Markdown report for a coding agent
                \\
            );
            std.c._exit(0);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            fail("unknown profile option: {s}", .{arg});
        } else try options.paths.append(allocator, arg);
    }
    if (options.time_s == null and options.iterations == null) options.time_s = 5;
    return options;
}

// ---------------------------------------------------------------------------

var host: Host = undefined;

/// The host boundary: its frame address bounds every captured stack, and the
/// sampler counts a sample as Roc time only while this call is in progress.
///
/// With `region_only` the sampler window is left closed: the bench command
/// opens it only around its measured region (src/perf/bench_command.zig).
pub noinline fn invoke(target: *abi.Target, index: u64, list: abi.RocListWith(u8, false), region_only: bool) u8 {
    capture.boundary_fp = @frameAddress();
    if (!region_only) sampler.enter();
    const status = abi.roc_star_run(target, index, list);
    if (!region_only) sampler.leave();
    return status;
}

const Run = struct { status: u8, ns: u64, hw: counters.Reading };

fn runOnce(item: Item, measure_hw: bool) Run {
    current_name = item.name;
    host.reset();
    const target = host.held_target();
    const list = host.make_input(item.bytes);
    var hw0: counters.Reading = .{};
    if (measure_hw) hw0 = counters.read();
    const t0 = nowNs();
    const status = invoke(target, host.selected, list, false);
    const t1 = nowNs();
    var hw: counters.Reading = .{};
    if (measure_hw) hw = counters.delta(hw0, counters.read());
    current_name = null;
    return .{ .status = status, .ns = t1 - t0, .hw = hw };
}

/// The fixed cost of `read; now; now; read` around an empty interval.
pub fn calibrateCounters() void {
    counters.calibrate();
    if (!counters.available) return;
    counters.overhead = .{};
    var best: counters.Reading = .{ .instructions = std.math.maxInt(u64), .cycles = std.math.maxInt(u64) };
    for (0..200) |_| {
        const a = counters.read();
        const t0 = nowNs();
        const t1 = nowNs();
        std.mem.doNotOptimizeAway(t1 -% t0);
        const d = counters.delta(a, counters.read());
        best.instructions = @min(best.instructions, d.instructions);
        best.cycles = @min(best.cycles, d.cycles);
    }
    counters.overhead = best;
}

/// Debugging aid for checking the unwinder against an external debugger:
/// every raw CPU and allocation stack, as unslid addresses, one per line:
/// `cpu|alloc WEIGHT LEAF_OR_0 RET...` (hex).
fn dumpStacks(path: []const u8, raw: *const capture.RawStacks, cpu: std.AutoArrayHashMapUnmanaged(u32, u64), slide: usize) void {
    const path_z = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch return;
    const file = std.c.fopen(path_z.ptr, "wb") orelse return;
    defer _ = std.c.fclose(file);
    var line: [8192]u8 = undefined;
    const emit = struct {
        fn f(out: *std.c.FILE, buf: []u8, tag: []const u8, weight: u64, key: []const usize, s: usize) void {
            var w: std.Io.Writer = .fixed(buf);
            w.print("{s} {d}", .{ tag, weight }) catch return;
            for (key) |a| w.print(" {x}", .{if (a == 0) 0 else a -% s}) catch return;
            w.writeByte('\n') catch return;
            _ = std.c.fwrite(w.buffered().ptr, 1, w.buffered().len, out);
        }
    }.f;
    for (cpu.keys(), cpu.values()) |id, weight| emit(file, &line, "cpu", weight, raw.keys.items[id], slide);
    for (0..alloc_profile.stackCount()) |id| {
        const ps = alloc_profile.stackAt(id);
        if (ps.allocs > 0) emit(file, &line, "alloc", ps.allocs, raw.keys.items[id], slide);
    }
}

const Batch = struct { ns: u64, runs: usize, samples: [metrics_repeats]u64 };

/// Time `metrics_repeats` batches of K back-to-back runs of one input, K
/// chosen so a batch lasts about `batch_target_ns`, and return the fastest
/// batch's time per run. Inputs and target references are prepared before
/// each batch, and the cost of the per-run `reset` (timed alone) is taken
/// out, so a batch times only the Roc calls.
fn timeBatches(item: Item, single_ns: u64) Batch {
    const k: usize = @intCast(std.math.clamp(batch_target_ns / @max(single_ns, 50), 2, max_batch));
    const gpa = std.heap.c_allocator;
    const targets = gpa.alloc(*abi.Target, k) catch return .{ .ns = single_ns, .runs = 1, .samples = @splat(single_ns) };
    defer gpa.free(targets);
    const lists = gpa.alloc(abi.RocListWith(u8, false), k) catch return .{ .ns = single_ns, .runs = 1, .samples = @splat(single_ns) };
    defer gpa.free(lists);
    var best: u64 = std.math.maxInt(u64);
    var repeat_ns: [metrics_repeats]u64 = undefined;
    current_name = item.name;
    defer current_name = null;
    for (&repeat_ns) |*repeat| {
        for (0..k) |j| {
            targets[j] = host.held_target();
            lists[j] = host.make_input(item.bytes);
        }
        const r0 = nowNs();
        for (0..k) |_| host.reset();
        const r1 = nowNs();
        const t0 = nowNs();
        for (0..k) |j| {
            host.reset();
            _ = invoke(targets[j], host.selected, lists[j], false);
        }
        const t1 = nowNs();
        const net = (t1 - t0) -| (r1 - r0);
        repeat.* = (net + k / 2) / k;
        best = @min(best, net);
    }
    return .{ .ns = (best + k / 2) / k, .runs = k, .samples = repeat_ns };
}

fn functionStart(unwinder: *unwind.Unwinder, address: usize) ?usize {
    const bounds = unwinder.functionOf(address) orelse return null;
    return bounds[0];
}

pub const Settings = struct {
    time_s: ?f64 = 5,
    iterations: ?u64 = null,
    interval_us: u32 = 250,
    timer: sampler.Mode = .ticker,
    /// Run the CPU sampling pass (else no `cpu` profiles).
    cpu: bool = true,
    /// Run the exact allocation pass (else no allocation profiles, and
    /// `peak_live_bytes` / `realloc_moved_bytes` are 0).
    allocs: bool = true,
    /// What the workload is, for `workload.source`.
    source: []const u8 = "",
    /// Notes put before the passes' own.
    notes: []const []const u8 = &.{},
};

/// What stays fixed across profiles of one process: the image, the unwinder
/// and the choice between frame pointers and unwind tables, coverage
/// counters, and where sources are looked up.
pub const Session = struct {
    gpa: std.mem.Allocator,
    image: capture.Image,
    unwinder: unwind.Unwinder,
    unwind_choice: UnwindChoice,
    use_tables: bool,
    roc_keeps_frame_pointers: bool,
    without_records: usize,
    scan_ns: u64,
    entry_start: ?usize,
    boundary_bounds: [2]usize,
    boundary_start: ?usize,
    cov: capture.Sancov,
    instrumented: bool,
    executable: []const u8,
    source_dirs: []const []const u8,
};

pub const Result = struct { json: []u8, rows: []model.InputRow };

var session_storage: Session = undefined;

/// Set up the session once per process (before the first `profile`).
pub fn openSession(arena: std.mem.Allocator, options: *const Options) *Session {
    const gpa = std.heap.c_allocator;
    const s = &session_storage;
    s.gpa = gpa;
    s.image = capture.loadImage(gpa) catch capture.Image{};
    const image = &s.image;
    calibrateCounters();
    s.cov = capture.sancov();
    // A `--fuzz` build carries sanitizer-coverage counters; a plain build
    // has none, so it reports no edges, coverage or stack depth.
    s.instrumented = s.cov.counters.len > 0;
    // Stack capture: the frame-pointer chain when every function that saves
    // its return address builds a frame record (the walk is then exact at
    // call sites), else the unwind tables. `roc_star_run` is Roc-generated,
    // so its prologue tells whether Roc's code keeps a chain at all.
    s.unwinder = unwind.Unwinder.init(gpa, image, .{ 0, 0 });
    s.entry_start = functionStart(&s.unwinder, @intFromPtr(&abi.roc_star_run));
    const boundary = s.unwinder.functionOf(@intFromPtr(&invoke));
    s.boundary_bounds = boundary orelse .{ 0, 0 };
    s.boundary_start = if (boundary) |bounds| bounds[0] else null;
    s.unwinder.boundary_fn = s.boundary_bounds;
    s.roc_keeps_frame_pointers = if (builtin.os.tag == .macos and s.entry_start != null)
        unwind.setsFramePointer(s.entry_start.?, s.entry_start.? + 128)
    else
        true;
    const scan_start = nowNs();
    s.without_records = s.unwinder.functionsWithoutFrameRecords();
    s.scan_ns = nowNs() - scan_start;
    s.unwind_choice = options.unwind;
    const can_use_tables = s.unwinder.hasTables() and (builtin.os.tag != .linux or boundary != null);
    s.use_tables = switch (options.unwind) {
        .auto => can_use_tables and (builtin.os.tag == .linux or s.without_records > 0 or !s.roc_keeps_frame_pointers),
        .tables => true,
        .@"frame-pointers" => false,
    };
    if (s.use_tables and !can_use_tables) fail("--unwind=tables: no supported unwind tables loaded for the profiling boundary", .{});
    s.executable = std.process.executablePathAlloc(io(), arena) catch "";
    s.source_dirs = options.source_dirs.items;
    return s;
}

/// Run the passes over `workload` and build the profile document. Can be
/// called repeatedly (the serve command re-profiles subsets); everything
/// returned lives in `arena`.
pub fn profile(session: *Session, arena: std.mem.Allocator, workload: []const Item, requested: Settings) Result {
    var settings = requested;
    // Without the CPU pass the sampling loop stops before its first run.
    if (!settings.cpu) settings.iterations = 0;
    const s = session;
    const gpa = s.gpa;
    const image = &s.image;
    const unwinder = &s.unwinder;
    unwinder.stats = .{};
    const use_tables = s.use_tables;
    const roc_keeps_frame_pointers = s.roc_keeps_frame_pointers;
    const without_records = s.without_records;
    const scan_ns = s.scan_ns;
    const cov = s.cov;
    const instrumented = s.instrumented;
    var raw = capture.RawStacks.init(gpa);
    defer {
        raw.keys.deinit(gpa);
        raw.map.deinit(gpa);
        raw.arena.deinit();
    }
    const inputs_hit = arena.alloc(u32, cov.counters.len) catch fail("out of memory", .{});
    @memset(inputs_hit, 0);

    // Pass 1: metrics.
    const debug_repeats = std.c.getenv("ROC_STAR_PROFILE_DEBUG") != null;
    var rows = arena.alloc(model.InputRow, workload.len) catch fail("out of memory", .{});
    var hw_spread_max: u64 = 0;
    var hw_exact_inputs: usize = 0;
    var hw_cold_differs: usize = 0;
    var hw_cold_excess_max: u64 = 0;
    var metrics_ns: u64 = 0;
    var batched_inputs: usize = 0;
    var batch_max: usize = 0;
    for (workload, 0..) |item, i| {
        const c0 = host.counters();
        @memset(cov.counters, 0);
        capture.resetLowestStack();
        const first = runOnce(item, true);
        const lowest = capture.lowestStack();
        const c1 = host.counters();
        var edges: u64 = 0;
        for (cov.counters, 0..) |count, e| {
            if (count != 0) {
                edges += 1;
                inputs_hit[e] += 1;
            }
        }
        var best = first;
        var warm_min: u64 = std.math.maxInt(u64);
        var worst_instructions: u64 = 0;
        var ns_samples: [metrics_repeats]u64 = undefined;
        var insns_samples: [metrics_repeats]u64 = undefined;
        ns_samples[0] = first.ns;
        insns_samples[0] = first.hw.instructions;
        for (1..metrics_repeats) |repeat| {
            const again = runOnce(item, true);
            ns_samples[repeat] = again.ns;
            insns_samples[repeat] = again.hw.instructions;
            best.ns = @min(best.ns, again.ns);
            best.hw.instructions = @min(best.hw.instructions, again.hw.instructions);
            best.hw.cycles = @min(best.hw.cycles, again.hw.cycles);
            warm_min = @min(warm_min, again.hw.instructions);
            worst_instructions = @max(worst_instructions, again.hw.instructions);
            if (debug_repeats) print("repeat {s} ns={d} instructions={d} cycles={d}\n", .{ item.name, again.ns, again.hw.instructions, again.hw.cycles });
        }
        if (best.ns < batch_threshold_ns) {
            const batch = timeBatches(item, best.ns);
            best.ns = batch.ns;
            ns_samples = batch.samples;
            batched_inputs += 1;
            batch_max = @max(batch_max, batch.runs);
            if (debug_repeats) print("batch  {s} runs={d} ns={d}\n", .{ item.name, batch.runs, batch.ns });
        }
        if (debug_repeats) print("first  {s} ns={d} instructions={d} cycles={d}\n", .{ item.name, first.ns, first.hw.instructions, first.hw.cycles });
        // Repeatability over the warm repeats; the first (cold) run is
        // compared separately.
        const spread = worst_instructions - warm_min;
        hw_spread_max = @max(hw_spread_max, spread);
        if (spread == 0) hw_exact_inputs += 1;
        if (first.hw.instructions != warm_min) {
            hw_cold_differs += 1;
            hw_cold_excess_max = @max(hw_cold_excess_max, first.hw.instructions -| warm_min);
        }
        metrics_ns += best.ns;
        var stat_scratch: [metrics_repeats]u64 = undefined;
        const ns_summary = bench_stats.summarize(&ns_samples, &stat_scratch);
        const insns_summary = bench_stats.summarize(&insns_samples, &stat_scratch);
        rows[i] = .{
            .name = item.name,
            .source_kind = if (std.mem.startsWith(u8, item.name, "example/"))
                "example"
            else if (suite_wire.active() and std.mem.indexOf(u8, item.name, "/worst-witnesses/") != null)
                "worst_witness"
            else if (first.status == 0)
                "corpus_accepted"
            else
                "corpus_rejected",
            .ns_median = ns_summary.median,
            .ns_iqr = ns_summary.q3 - ns_summary.q1,
            .insns_median = if (counters.available) insns_summary.median else null,
            .size = item.bytes.len,
            .accepted = first.status == 0,
            .ns = best.ns,
            .instructions = if (counters.available) best.hw.instructions else null,
            .cycles = if (counters.available) best.hw.cycles else null,
            .allocs = c1.allocs - c0.allocs,
            .alloc_bytes = c1.requested_bytes - c0.requested_bytes,
            .peak_live_bytes = 0,
            .realloc_moved_bytes = 0,
            .stack_bytes = if (!instrumented) null else if (lowest == std.math.maxInt(usize) or lowest > capture.boundary_fp) 0 else capture.boundary_fp - lowest,
            .edges = if (instrumented) edges else null,
        };
    }
    if (!counters.available) for (rows) |*row| {
        row.instructions = null;
        row.cycles = null;
        row.insns_median = null;
    };

    // Pass 2: CPU samples.
    const interval_us = settings.interval_us;
    const expected: usize = if (settings.time_s) |t| @intFromFloat(t * 1e6 / @as(f64, @floatFromInt(interval_us)) * 1.5 + 1000) else 200_000;
    sampler.install(gpa, @min(expected, 2_000_000), if (use_tables) .tables else .frame_pointers, if (use_tables) unwinder else null) catch |err| fail("cannot install sampler: {s}", .{@errorName(err)});
    const budget_ns: ?u64 = if (settings.time_s) |t| @intFromFloat(t * 1e9) else null;
    var iterations: u64 = 0;
    var cpu_runs: u64 = 0;
    const cpu_start = nowNs();
    sampler.start(interval_us, settings.timer) catch |err| fail("cannot start timer: {s}", .{@errorName(err)});
    outer: while (true) {
        if (settings.iterations) |limit| if (iterations >= limit) break;
        for (workload) |item| {
            _ = runOnce(item, false);
            cpu_runs += 1;
            if (budget_ns) |b| if (nowNs() - cpu_start >= b) {
                iterations += 1;
                break :outer;
            };
        }
        iterations += 1;
    }
    sampler.stop();
    const cpu_wall = nowNs() - cpu_start;

    var cpu_weights: std.AutoArrayHashMapUnmanaged(u32, u64) = .empty;
    const folded = foldSamples(s, &raw, &cpu_weights);
    const rooted = folded.rooted;
    const lr_used = folded.lr_used;
    const slot_used = folded.slot_used;
    const in_trace_hooks = folded.in_trace_hooks;
    const depth_total = folded.depth_total;
    const in_boundary = folded.in_boundary;
    const cpu_unwind_stats = folded.unwind_stats;
    var stack_sizes = folded.stack_sizes;
    sampler.stats.samples -= in_boundary;
    sampler.stats.outside += in_boundary;
    const stats = sampler.stats;
    sampler.release(gpa);

    // Pass 3: exact allocations.
    alloc_profile.init(gpa, &raw);
    if (use_tables) alloc_profile.unwinder = unwinder;
    const alloc_unwind_before = unwinder.stats;
    const alloc_start = nowNs();
    // Allocations made by the host between runs (the input list) are
    // attributed to one synthetic stack: the empty key.
    var counter_allocs: u64 = 0;
    var counter_bytes: u64 = 0;
    alloc_profile.active = settings.allocs;
    if (settings.allocs) for (workload, 0..) |item, i| {
        alloc_profile.beginInput();
        const c0 = host.counters();
        _ = runOnce(item, false);
        const c1 = host.counters();
        counter_allocs += c1.allocs - c0.allocs;
        counter_bytes += c1.requested_bytes - c0.requested_bytes;
        rows[i].peak_live_bytes = alloc_profile.input_peak;
        rows[i].realloc_moved_bytes = alloc_profile.input_moved;
    };
    alloc_profile.active = false;
    alloc_profile.unwinder = null;
    const alloc_ns = nowNs() - alloc_start;
    const totals = alloc_profile.totals;

    // Profiles.
    var profiles: std.ArrayList(model.RawProfile) = .empty;
    if (settings.cpu) {
        const weights = arena.alloc([2]u64, cpu_weights.count()) catch fail("out of memory", .{});
        for (cpu_weights.keys(), cpu_weights.values(), 0..) |k, v, i| weights[i] = .{ k, v };
        profiles.append(arena, .{ .key = "cpu", .unit = "samples", .interval_ns = @as(u64, interval_us) * 1000, .weights = weights }) catch fail("out of memory", .{});
    }
    const n_stacks = alloc_profile.stackCount();
    const Field = enum { allocs, bytes, moved, peak, short };
    if (settings.allocs) inline for (.{
        .{ "allocs", "allocations", Field.allocs },
        .{ "alloc_bytes", "bytes", Field.bytes },
        .{ "realloc_moved_bytes", "bytes", Field.moved },
        .{ "peak_live_bytes", "bytes", Field.peak },
        .{ "short_lived_allocs", "allocations", Field.short },
    }) |spec| {
        var weights: std.ArrayList([2]u64) = .empty;
        for (0..n_stacks) |stack_index| {
            const ps = alloc_profile.stackAt(stack_index);
            const w: u64 = switch (spec[2]) {
                .allocs => ps.allocs,
                .bytes => ps.bytes,
                .moved => ps.moved,
                .peak => alloc_profile.liveAtPeak(stack_index),
                .short => ps.short_lived,
            };
            if (w != 0) weights.append(arena, .{ stack_index, w }) catch fail("out of memory", .{});
        }
        profiles.append(arena, .{ .key = spec[0], .unit = spec[1], .weights = weights.items }) catch fail("out of memory", .{});
    };

    // Notes.
    var notes: std.ArrayList([]const u8) = .empty;
    notes.appendSlice(arena, settings.notes) catch {};
    const note = struct {
        fn add(list: *std.ArrayList([]const u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
            list.append(a, std.fmt.allocPrint(a, fmt, args) catch return) catch return;
        }
    }.add;
    const all_signals = stats.samples + stats.outside;
    note(&notes, arena, "cpu: {d} samples in Roc over {d} runs ({d} iterations, {d:.2} s wall, interval {d} us); {d:.1}% of samples were harness time outside the Roc call", .{
        stats.samples,                                                                                                      cpu_runs, iterations, @as(f64, @floatFromInt(cpu_wall)) / 1e9, interval_us,
        if (all_signals == 0) 0 else 100.0 * @as(f64, @floatFromInt(stats.outside)) / @as(f64, @floatFromInt(all_signals)),
    });
    const expected_samples = @as(f64, @floatFromInt(cpu_wall)) / 1e3 / @as(f64, @floatFromInt(interval_us));
    note(&notes, arena, "cpu: {s} timer delivered {d} signals ({d:.0} Hz) against {d:.0} expected at the requested rate", .{ @tagName(settings.timer), all_signals, @as(f64, @floatFromInt(all_signals)) * 1e9 / @as(f64, @floatFromInt(cpu_wall)), expected_samples });
    if (use_tables) {
        std.mem.sort(u32, stack_sizes.items, {}, std.sort.asc(u32));
        const sizes = stack_sizes.items;
        const pick = struct {
            fn at(xs: []const u32, q: f64) u64 {
                if (xs.len == 0) return 0;
                return xs[@min(xs.len - 1, @as(usize, @intFromFloat(q * @as(f64, @floatFromInt(xs.len)))))];
            }
        }.at;
        const us = cpu_unwind_stats;
        if (builtin.os.tag == .linux) {
            note(&notes, arena, "unwind: stacks come from the executable's ELF .eh_frame tables, including frames without frame pointers", .{});
        } else {
            note(&notes, arena, "unwind: {s}; {d} functions save x30 without a frame record (found in {d:.1} ms), so stacks come from the executable's unwind tables{s}", .{
                if (roc_keeps_frame_pointers) "Roc's generated code keeps frame-pointer records (--fuzz build)" else "Roc's generated code keeps no frame-pointer chain (build without --fuzz)",
                without_records,
                @as(f64, @floatFromInt(scan_ns)) / 1e6,
                if (s.unwind_choice == .tables) " (--unwind=tables)" else "",
            });
        }
        note(&notes, arena, "cpu: the signal handler unwound the live stack between the interrupted sp and the host boundary (median {d} bytes, 99th percentile {d}, max {d}; deepest {d} frames, {d} samples deeper than {d} frames kept their innermost and outermost {d}; {d} dropped with the sample buffer full) in {d:.2} us per sample", .{
            pick(sizes, 0.5),                                                                                       pick(sizes, 0.99),
            if (sizes.len > 0) sizes[sizes.len - 1] else 0,                                                         stats.max_depth,
            stats.elided,                                                                                           sampler.max_frames,
            sampler.max_frames / 2,                                                                                 stats.dropped,
            if (stats.samples == 0) 0 else sampler.handlerSeconds() * 1e6 / @as(f64, @floatFromInt(stats.samples)),
        });
        note(&notes, arena, "cpu unwind: {d} return addresses recovered; rules applied: {d} epilogue emulation, {d} by prologue emulation, {d} compact FRAME, {d} compact FRAMELESS, {d} DWARF CFI, {d} assumed frame records (outside the executable or code without unwind tables); failures: {d} without a rule, {d} reads outside the stack, {d} non-increasing sp, {d} null return addresses, {d} past the boundary, {d} over {d} frames", .{
            us.frames,      us.by_source[@backingInt(unwind.Source.epilogue)], us.by_source[@backingInt(unwind.Source.prologue)], us.by_source[@backingInt(unwind.Source.compact_frame)], us.by_source[@backingInt(unwind.Source.compact_frameless)], us.by_source[@backingInt(unwind.Source.dwarf)], us.by_source[@backingInt(unwind.Source.frame_record_guess)],
            us.rule_misses, us.read_failures,                                  us.bad_sp,                                         us.zero_pc,                                             us.past_boundary,                                           us.depth_limit,                                 unwind.max_walk,
        });
        const total_unwind = unwinder.stats;
        note(&notes, arena, "allocations: stacks unwound synchronously from the unwind tables on the live stack at each allocation ({d} return addresses, {d} unwinds short of the boundary; the allocation pass took {d:.1} ms)", .{ total_unwind.frames - alloc_unwind_before.frames, totals.incomplete_stacks, @as(f64, @floatFromInt(alloc_ns)) / 1e6 });
    } else if (builtin.os.tag == .linux) {
        note(&notes, arena, "unwind: Linux uses frame-pointer stack walks, which can skip callers in code compiled without frame pointers", .{});
    } else {
        note(&notes, arena, "unwind: stacks walked along frame-pointer records ({s}; {d} functions save x30 without one); the allocation pass took {d:.1} ms", .{
            if (s.unwind_choice == .@"frame-pointers") "--unwind=frame-pointers" else "every function that saves x30 builds a record",
            without_records,
            @as(f64, @floatFromInt(alloc_ns)) / 1e6,
        });
    }
    if (stats.samples > 0) {
        const per_sample = struct {
            fn pct(x: u64, n: u64) f64 {
                return 100.0 * @as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(n));
            }
        }.pct;
        if (use_tables) {
            note(&notes, arena, "cpu: {d:.1}% of stacks rooted at the Roc entry point roc_star_run; {d:.1}% of unwinds reached the host boundary; mean depth {d:.1} addresses", .{
                per_sample(rooted, stats.samples),
                per_sample(stats.samples - stats.incomplete, stats.samples),
                @as(f64, @floatFromInt(depth_total)) / @as(f64, @floatFromInt(stats.samples)),
            });
        } else if (builtin.os.tag == .linux) {
            note(&notes, arena, "cpu: mean captured stack depth {d:.1} addresses", .{@as(f64, @floatFromInt(depth_total)) / @as(f64, @floatFromInt(stats.samples))});
        } else note(&notes, arena, "cpu: {d:.1}% of stacks rooted at the Roc entry point roc_star_run; {d:.1}% of walks reached the host boundary; link register used for {d:.1}% (frameless leaf, prologue or epilogue), saved return slot for {d:.1}% (x30 saved without a frame record); mean depth {d:.1} addresses", .{
            per_sample(rooted, stats.samples),
            per_sample(stats.samples - stats.incomplete, stats.samples),
            per_sample(lr_used, stats.samples),
            per_sample(slot_used, stats.samples),
            @as(f64, @floatFromInt(depth_total)) / @as(f64, @floatFromInt(stats.samples)),
        });
    }
    if (stats.samples > 0 and instrumented) note(&notes, arena, "cpu: {d:.1}% of samples are inside libFuzzer's comparison-tracing callbacks (__sanitizer_cov_trace_*), which the --fuzz build calls at every Roc comparison; this is instrumentation cost an uninstrumented build would not pay", .{100.0 * @as(f64, @floatFromInt(in_trace_hooks)) / @as(f64, @floatFromInt(stats.samples))});
    if (stats.dropped > 0) note(&notes, arena, "cpu: {d} samples dropped: sample buffer full", .{stats.dropped});
    if (stats.other_thread > 0) note(&notes, arena, "cpu: {d} samples landed on other threads", .{stats.other_thread});
    const matches = totals.allocs == counter_allocs and totals.bytes == counter_bytes and !totals.failed;
    note(&notes, arena, "allocations: {d} allocations ({d} reallocations), {d} bytes requested, {d} bytes moved by reallocation, {d} short-lived (freed within {d} allocations); peak live {d} bytes; {s} the host counters ({d} allocations, {d} bytes)", .{
        totals.allocs,                                totals.reallocs, totals.bytes,  totals.moved, totals.short_lived, alloc_profile.short_lived_window, alloc_profile.peakBytes(),
        if (matches) "matches" else "DOES NOT match", counter_allocs,  counter_bytes,
    });
    if (totals.incomplete_stacks > 0) note(&notes, arena, "allocations: {d} stacks did not reach the host boundary", .{totals.incomplete_stacks});
    if (counters.available) {
        var instructions: u64 = 0;
        var cycles: u64 = 0;
        for (rows) |row| {
            instructions += row.instructions orelse 0;
            cycles += row.cycles orelse 0;
        }
        note(&notes, arena, "hardware counters: one pass over the workload retires {d} instructions in {d} cycles (minimum of {d} repeats per input, read overhead {d} instructions / {d} cycles subtracted); instruction count identical across the {d} warm repeats for {d} of {d} inputs (worst spread {d}); the first, cold run differed for {d} inputs (worst excess {d})", .{
            instructions, cycles, metrics_repeats, counters.overhead.instructions, counters.overhead.cycles, metrics_repeats - 1, hw_exact_inputs, rows.len, hw_spread_max, hw_cold_differs, hw_cold_excess_max,
        });
        if (builtin.os.tag == .linux) note(&notes, arena, "hardware counters: Linux perf events count user-space execution on the profiling thread", .{});
    } else if (builtin.os.tag == .linux) note(&notes, arena, "hardware counters: Linux perf events are unavailable", .{});
    if (instrumented) {
        note(&notes, arena, "coverage: edge hits count inputs of the metrics pass that executed the edge; stack_bytes is the host boundary minus the lowest Roc frame pointer, so it excludes the deepest frame's locals", .{});
    }
    if (batched_inputs > 0) note(&notes, arena, "metrics: {d} of {d} inputs ran under {d} us, so their ns is the fastest of {d} batches of back-to-back runs divided by the batch size (up to {d} runs per batch); instructions and cycles stay per single run", .{ batched_inputs, rows.len, batch_threshold_ns / 1000, metrics_repeats, batch_max });

    // A skipped pass's notes would only report zeros.
    {
        var kept: std.ArrayList([]const u8) = .empty;
        for (notes.items, 0..) |n, i| {
            const own = i >= settings.notes.len;
            if (own and !settings.cpu and (std.mem.startsWith(u8, n, "cpu") or std.mem.startsWith(u8, n, "unwind"))) continue;
            if (own and !settings.allocs and std.mem.startsWith(u8, n, "allocations")) continue;
            kept.append(arena, n) catch {};
        }
        notes = kept;
    }

    if (std.c.getenv("ROC_STAR_PROFILE_DUMP_STACKS")) |dump_path| dumpStacks(std.mem.span(dump_path), &raw, cpu_weights, image.slide);

    const json = model.build(arena, .{
        .target = host.target_name,
        .executable = s.executable,
        .load_address = image.header,
        .raw = &raw,
        .profiles = profiles.items,
        .inputs = rows,
        .workload = .{ .inputs = workload.len, .iterations = iterations, .runs = cpu_runs, .wall_ns = cpu_wall, .source = settings.source },
        .coverage = if (instrumented) .{ .pcs = cov.pcs, .inputs_hit = inputs_hit } else null,
        .instrumented = instrumented,
        .notes = notes.items,
        .source_dirs = s.source_dirs,
    }) catch |err| fail("cannot build profile: {s}", .{@errorName(err)});
    cpu_weights.deinit(gpa);
    stack_sizes.deinit(gpa);
    last_summary = .{ .inputs = workload.len, .metrics_ns = metrics_ns, .cpu_runs = cpu_runs, .samples = stats.samples, .outside = stats.outside, .allocs = totals.allocs, .bytes = totals.bytes, .peak = alloc_profile.peakBytes(), .matches = matches };
    return .{ .json = json, .rows = rows };
}

pub const Folded = struct {
    rooted: u64 = 0,
    lr_used: u64 = 0,
    slot_used: u64 = 0,
    in_trace_hooks: u64 = 0,
    depth_total: u64 = 0,
    in_boundary: u64 = 0,
    unwind_stats: unwind.Stats = .{},
    stack_sizes: std.ArrayList(u32) = .empty,
};

/// Turn the sampler's samples (frame-pointer walks or table unwinds) into
/// raw stacks interned in `raw`, adding one to `cpu_weights` per sample.
/// Samples inside the boundary function itself are counted in `in_boundary`
/// and dropped. Does not release the sampler.
pub fn foldSamples(s: *Session, raw: *capture.RawStacks, cpu_weights: *std.AutoArrayHashMapUnmanaged(u32, u64)) Folded {
    const gpa = s.gpa;
    const image = &s.image;
    const unwinder = &s.unwinder;
    const use_tables = s.use_tables;
    const entry_start = s.entry_start;
    const boundary_bounds = s.boundary_bounds;
    var rooted: u64 = 0;
    var lr_used: u64 = 0;
    var slot_used: u64 = 0;
    var in_trace_hooks: u64 = 0;
    var depth_total: u64 = 0;
    var in_boundary: u64 = 0;
    var cpu_unwind_stats: unwind.Stats = .{};
    var stack_sizes: std.ArrayList(u32) = .empty;
    const debug_samples = std.c.getenv("ROC_STAR_PROFILE_DEBUG_SAMPLES") != null;
    const boundary_start = s.boundary_start;
    if (use_tables) {
        var key: std.ArrayList(usize) = .empty;
        var it = sampler.unwound();
        while (it.next()) |smp| {
            // Inside the boundary function itself, just before or after the
            // call: harness time.
            if (smp.pc >= boundary_bounds[0] and smp.pc < boundary_bounds[1]) {
                in_boundary += 1;
                continue;
            }
            stack_sizes.append(gpa, @intCast(@min(smp.stack_bytes, std.math.maxInt(u32)))) catch {};
            key.clearRetainingCapacity();
            key.append(gpa, smp.pc) catch break;
            key.appendSlice(gpa, smp.frames) catch break;
            depth_total += key.items.len;
            if (capture.symbolName(smp.pc)) |leaf_name| {
                if (std.mem.startsWith(u8, leaf_name, "__sanitizer_cov_trace")) in_trace_hooks += 1;
            }
            const root = if (key.items.len == 1) key.items[0] else key.items[key.items.len - 1] - 1;
            if (entry_start != null and functionStart(unwinder, root) == entry_start) {
                rooted += 1;
            } else if (debug_samples) print("unrooted pc=0x{x} chain={any} complete={}\n", .{ smp.pc - image.slide, smp.frames, smp.complete });
            const id = raw.intern(key.items) catch break;
            const entry = cpu_weights.getOrPut(gpa, id) catch break;
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
        cpu_unwind_stats = unwinder.stats;
    } else {
        var key: std.ArrayList(usize) = .empty;
        var it = sampler.samples();
        while (it.next()) |sample| {
            if (sample.pc >= boundary_bounds[0] and sample.pc < boundary_bounds[1]) {
                in_boundary += 1;
                continue;
            }
            key.clearRetainingCapacity();
            key.append(gpa, sample.pc) catch break;
            const chain0: ?usize = if (sample.chain.len > 0) sample.chain[0] else null;
            const lr_fn = functionStart(unwinder, sample.lr);
            if (capture.linkRegisterIsCaller(image, sample.pc, sample.lr, chain0) and
                !(lr_fn != null and lr_fn == boundary_start))
            {
                key.append(gpa, sample.lr) catch break;
                lr_used += 1;
                // The leaf's caller may itself save x30 without a frame
                // record: undo the leaf's own stack adjustment and recover
                // the caller's return slot from the copied stack.
                if (capture.prologueAt(image, sample.pc)) |leaf| {
                    const skip_words: usize = @intCast(@divExact(-leaf.sp_off, 8));
                    if (skip_words <= sample.stack.len) {
                        if (capture.savedReturnAddress(image, sample.lr, sample.sp, sample.stack[skip_words..])) |saved| {
                            const saved_fn = functionStart(unwinder, saved -| 1);
                            if (saved != chain0 and !(saved_fn != null and saved_fn == boundary_start)) {
                                key.append(gpa, saved) catch break;
                                slot_used += 1;
                            }
                        }
                    }
                }
            } else if (capture.savedReturnAddress(image, sample.pc, sample.sp, sample.stack)) |saved| {
                const saved_fn = functionStart(unwinder, saved -| 1);
                if (saved != chain0 and !(saved_fn != null and saved_fn == boundary_start)) {
                    key.append(gpa, saved) catch break;
                    slot_used += 1;
                }
            }
            key.appendSlice(gpa, sample.chain) catch break;
            depth_total += key.items.len;
            if (capture.symbolName(sample.pc)) |leaf_name| {
                if (std.mem.startsWith(u8, leaf_name, "__sanitizer_cov_trace")) in_trace_hooks += 1;
            }
            const items_ = key.items;
            const root = if (items_.len == 1) items_[0] else items_[items_.len - 1] - 1;
            if (entry_start != null and functionStart(unwinder, root) == entry_start) {
                rooted += 1;
            } else if (debug_samples) print("unrooted pc=0x{x} lr=0x{x} chain={any} complete={}\n", .{ sample.pc - image.slide, sample.lr -% image.slide, sample.chain, sample.complete });
            const id = raw.intern(items_) catch break;
            const entry = cpu_weights.getOrPut(gpa, id) catch break;
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
    }
    return .{ .rooted = rooted, .lr_used = lr_used, .slot_used = slot_used, .in_trace_hooks = in_trace_hooks, .depth_total = depth_total, .in_boundary = in_boundary, .unwind_stats = cpu_unwind_stats, .stack_sizes = stack_sizes };
}

const Summary = struct { inputs: usize = 0, metrics_ns: u64 = 0, cpu_runs: u64 = 0, samples: u64 = 0, outside: u64 = 0, allocs: u64 = 0, bytes: u64 = 0, peak: u64 = 0, matches: bool = true };
var last_summary: Summary = .{};

/// Read the workload: the target's examples, then each path (a directory's
/// files sorted by name), else `.roc-star/corpus` when it exists.
fn loadWorkload(arena: std.mem.Allocator, options: *const Options, source: *[]const u8) []Item {
    var items: std.ArrayList(Item) = .empty;
    const examples = if (options.probe_inputs_only) &.{} else host.examples(arena) catch |err| fail("cannot prepare examples: {s}", .{@errorName(err)});
    for (examples) |example| {
        items.append(arena, .{ .name = std.fmt.allocPrint(arena, "example/{s}", .{example.name}) catch fail("out of memory", .{}), .bytes = example.bytes }) catch fail("out of memory", .{});
    }
    source.* = "examples";
    if (options.paths.items.len == 0) {
        if (addPath(arena, &items, ".roc-star/corpus")) |_| {
            source.* = ".roc-star/corpus";
        } else |_| {}
    } else {
        for (options.paths.items) |path| addPath(arena, &items, path) catch |err| fail("cannot read {s}: {s}", .{ path, @errorName(err) });
        source.* = std.mem.join(arena, " ", options.paths.items) catch "paths";
    }
    if (items.items.len == 0) {
        const message = "No saved inputs or declared examples are available for profiling.";
        if (suite_wire.active()) {
            suite_wire.emit(.profile_report, .{ .notes = &[_][]const u8{message} });
            suite_wire.emit(.verdict, @as(u8, 1));
            std.c._exit(1);
        }
        fail("no inputs: the target declares no examples and no corpus was given", .{});
    }
    return items.items;
}

pub fn run(argc: usize, argv: [*][*:0]u8, adapter: Host) noreturn {
    host = adapter;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const arena = arena_state.allocator();
    const gpa = std.heap.c_allocator;
    const options = parse(arena, argc, argv) catch |err| fail("{s}", .{@errorName(err)});

    var source: []const u8 = "";
    const workload = loadWorkload(arena, &options, &source);
    const s = openSession(arena, &options);
    const result = profile(s, arena, workload, .{
        .time_s = options.time_s,
        .iterations = options.iterations,
        .interval_us = options.interval_us,
        .timer = options.timer,
        .source = source,
    });
    const json = result.json;
    if (suite_wire.active()) {
        for (workload) |item| suite_wire.emitWitness(item.bytes, show(arena, item.bytes));
        suite_wire.emitRaw(.profile_report, json);
        std.c._exit(0);
    }

    std.Io.Dir.createDirPath(.cwd(), io(), options.output) catch |err| fail("cannot create {s}: {s}", .{ options.output, @errorName(err) });
    const path = std.fs.path.join(arena, &.{ options.output, "profile.json" }) catch fail("out of memory", .{});
    quality.atomicWrite(arena, path, json) catch |err| fail("cannot write {s}: {s}", .{ path, @errorName(err) });
    report.write(gpa, options.output, json) catch |err| print("report: {s}\n", .{@errorName(err)});
    if (agent.enabled and !options.serve) {
        var arguments: std.ArrayList([]const u8) = .empty;
        for (2..argc) |i| arguments.append(arena, std.mem.span(argv[i])) catch {};
        report.printAgentSummary(json, .{ .executable = std.mem.span(argv[0]), .arguments = arguments.items, .json_path = path, .target = host.target_name });
        std.c._exit(0);
    }
    report.printSummary(json);

    const sum = last_summary;
    print("profiled {s}: {d} inputs ({s})\n", .{ host.target_name, workload.len, source });
    print("  metrics: {d} runs; one pass takes {d} us\n", .{ workload.len * metrics_repeats, sum.metrics_ns / 1000 });
    print("  cpu: {d} runs, {d} samples in Roc, {d} outside\n", .{ sum.cpu_runs, sum.samples, sum.outside });
    print("  allocations: {d} allocations, {d} bytes, peak live {d} bytes ({s} host counters)\n", .{ sum.allocs, sum.bytes, sum.peak, if (sum.matches) "matches" else "differs from" });
    print("  wrote {s}\n", .{path});
    if (options.serve) serve.run(.{
        .session = s,
        .options = &options,
        .workload = workload,
        .source = source,
        .full = result,
    });
    std.c._exit(0);
}

// ---------------------------------------------------------------------------
// For the report server (serve.zig).

/// The target's `show` of an input, or null when the platform gave none.
pub fn show(arena: std.mem.Allocator, bytes: []const u8) ?[]const u8 {
    const f = host.show orelse return null;
    return f(arena, bytes) catch null;
}

pub fn hasShow() bool {
    return host.show != null;
}

pub fn targetName() []const u8 {
    return host.target_name;
}
