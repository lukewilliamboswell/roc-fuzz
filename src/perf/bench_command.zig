//! `TARGET bench [WORKLOAD...] [--time=SECONDS] [--output=DIR] [--serve [--port=N] [--no-open]]`
//!
//! Runs the executable's `Bench` workloads in this process, without
//! libFuzzer or the quality supervisor. A workload is a target whose goal
//! inventory carries the reserved kind `roc-star-bench:workload` (sized) or
//! `roc-star-bench:scenario` (one fixed case); its examples are its cases,
//! and an example's bytes are the case's size in decimal (see
//! platform/Bench.roc). Each run of a case calls the target once: Roc builds
//! the input (`setup`, not measured), then runs the body inside a
//! `Star.measure!` region labelled `roc-star-bench:run`. The host's scope
//! hooks call `regionStart` / `regionStop` here, so only that region is
//! timed, counted, sampled and allocation-profiled.
//!
//! Per case, three passes, as `profile` does, so they do not perturb each
//! other:
//!
//! 1. metrics: warm up, then repeat until there are `min_runs` runs and
//!    `min_time` has passed, or `--time` (or `max_runs`) is reached, timing
//!    every run individually (ns, instructions, cycles, allocs, alloc_bytes,
//!    peak_live_bytes, realloc_moved_bytes);
//! 2. cpu: repeat with SIGPROF sampling open only inside the region, until
//!    `cpu_samples` samples or `cpu_time` (each case gets its own share);
//! 3. allocations: one run with exact allocation stacks.
//!
//! Then, per sized workload, a log-log growth fit of each metric's median
//! against size, and of each Roc function's inclusive cost (sample share x
//! median instructions). Terminal summary first, then `bench.json`
//! ("roc-star-bench/0"), folded stacks per case, and `bench.app.html`.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("../roc_platform_abi.zig");
const quality = @import("../quality_runner.zig");
const capture = @import("capture.zig");
const sampler = @import("sampler.zig");
const alloc_profile = @import("alloc_profile.zig");
const counters = @import("counters.zig");
const model = @import("model.zig");
const assets = @import("assets.zig");
const profile_command = @import("profile_command.zig");
const stats = @import("bench_stats.zig");
const symbols = @import("symbols.zig");
const agent = @import("agent.zig");
const bench_serve = @import("bench_serve.zig");

const nowNs = profile_command.nowNs;
const io = profile_command.io;

pub const schema = "roc-star-bench/0";
pub const region_label = "roc-star-bench:run";
pub const workload_goal = "roc-star-bench:workload";
pub const scenario_goal = "roc-star-bench:scenario";
pub const reserved_prefix = "roc-star-bench:";

pub const Kind = enum { workload, scenario };

/// The bench kind a goal inventory declares, if any.
pub fn kindOf(goal_names: []const []const u8) ?Kind {
    for (goal_names) |g| {
        if (std.mem.eql(u8, g, workload_goal)) return .workload;
        if (std.mem.eql(u8, g, scenario_goal)) return .scenario;
    }
    return null;
}

pub const Host = struct {
    target_count: *const fn () u64,
    /// The member's name, copied into the allocator.
    name: *const fn (std.mem.Allocator, u64) []const u8,
    /// The member's goal inventory, copied into the allocator.
    goals: *const fn (std.mem.Allocator, u64) []const []const u8,
    examples: *const fn (std.mem.Allocator, u64) anyerror![]const quality.Example,
    held_target: *const fn () *abi.Target,
    reset: *const fn () void,
    make_input: *const fn (bytes: []const u8) abi.RocListWith(u8, false),
};

// ---------------------------------------------------------------------------
// The measured region, driven by the host's scope hooks.

/// Set while the bench command runs; the scope hooks look at nothing else.
pub var armed: bool = false;
/// Inside the measured region.
pub var measuring: bool = false;

const Pass = enum { metrics, cpu, allocs };
var pass: Pass = .metrics;
var region_id: u64 = 0;
/// Regions completed since the counter was last cleared.
var regions_done: u64 = 0;

const Run = struct {
    ns: u64 = 0,
    instructions: u64 = 0,
    cycles: u64 = 0,
    allocs: u64 = 0,
    alloc_bytes: u64 = 0,
    peak_live_bytes: u64 = 0,
    realloc_moved_bytes: u64 = 0,
};

var current: Run = .{};
var live: i64 = 0;
var peak: i64 = 0;
var hw0: counters.Reading = .{};
var t0: u64 = 0;

/// `scope_start!` returned region `id` for `label`. Reads the clocks last.
pub fn regionStart(label: []const u8, id: u64) void {
    if (!armed or measuring or !std.mem.eql(u8, label, region_label)) return;
    region_id = id;
    current = .{};
    live = 0;
    peak = 0;
    measuring = true;
    if (pass == .allocs) {
        alloc_profile.beginInput();
        alloc_profile.active = true;
    }
    if (pass == .metrics) hw0 = counters.read();
    sampler.enter();
    t0 = nowNs();
}

/// The innermost open region is `top_id` and its body has returned (the
/// host is about to box the result). Reads the clocks first.
pub fn regionStop(top_id: u64) void {
    if (!measuring or top_id != region_id) return;
    const t1 = nowNs();
    sampler.leave();
    var hw: counters.Reading = .{};
    if (pass == .metrics) hw = counters.delta(hw0, counters.read());
    alloc_profile.active = false;
    measuring = false;
    current.ns = t1 - t0;
    current.instructions = hw.instructions;
    current.cycles = hw.cycles;
    current.peak_live_bytes = @intCast(@max(peak, 0));
    regions_done += 1;
}

pub fn onAlloc(len: usize) void {
    current.allocs += 1;
    current.alloc_bytes += len;
    live += @intCast(len);
    peak = @max(peak, live);
}

pub fn onRealloc(old_len: usize, new_len: usize) void {
    current.allocs += 1;
    current.alloc_bytes += new_len;
    current.realloc_moved_bytes += @min(old_len, new_len);
    // Both blocks exist while the bytes are copied.
    live += @intCast(new_len);
    peak = @max(peak, live);
    live -= @intCast(old_len);
}

pub fn onDealloc(len: usize) void {
    live -= @intCast(len);
}

// ---------------------------------------------------------------------------
// Options

pub const Options = struct {
    names: std.ArrayList([]const u8) = .empty,
    /// Cap on the metrics pass of one case.
    max_time_s: f64 = 3.0,
    min_time_s: f64 = 0.5,
    min_runs: u64 = 10,
    max_runs: u64 = 100_000,
    /// The CPU pass of one case stops at this many samples in the region or
    /// after `cpu_time_s`.
    cpu_samples: u64 = 2000,
    cpu_time_s: f64 = 1.0,
    interval_us: u32 = 100,
    cpu: bool = true,
    allocs: bool = true,
    output: []const u8 = ".roc-star/bench",
    serve: bool = false,
    port: ?u16 = null,
    open_browser: bool = true,
    unwind: profile_command.UnwindChoice = .auto,
    source_dirs: std.ArrayList([]const u8) = .empty,
};

const fail = struct {
    fn f(comptime fmt: []const u8, args: anytype) noreturn {
        var buffer: [4096]u8 = undefined;
        writeFd(2, "roc-star bench: ");
        writeFd(2, std.fmt.bufPrint(&buffer, fmt, args) catch "error");
        writeFd(2, "\n");
        std.c._exit(2);
    }
}.f;

fn writeFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = std.c.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

fn parseSeconds(arg: []const u8, prefix: []const u8) f64 {
    const v = std.fmt.parseFloat(f64, arg[prefix.len..]) catch fail("invalid {s}{s}", .{ prefix, arg[prefix.len..] });
    if (!(v > 0)) fail("{s} must be positive", .{prefix[0 .. prefix.len - 1]});
    return v;
}

fn parse(allocator: std.mem.Allocator, argc: usize, argv: [*][*:0]u8) !Options {
    var o: Options = .{};
    var time_given = false;
    var index: usize = 2;
    while (index < argc) : (index += 1) {
        const arg = std.mem.span(argv[index]);
        if (std.mem.startsWith(u8, arg, "--time=")) {
            o.max_time_s = parseSeconds(arg, "--time=");
            time_given = true;
        } else if (std.mem.startsWith(u8, arg, "--min-time=")) {
            o.min_time_s = parseSeconds(arg, "--min-time=");
        } else if (std.mem.startsWith(u8, arg, "--min-runs=")) {
            o.min_runs = std.fmt.parseInt(u64, arg[11..], 10) catch fail("invalid --min-runs: {s}", .{arg[11..]});
            if (o.min_runs == 0) fail("--min-runs must be positive", .{});
        } else if (std.mem.startsWith(u8, arg, "--max-runs=")) {
            o.max_runs = std.fmt.parseInt(u64, arg[11..], 10) catch fail("invalid --max-runs: {s}", .{arg[11..]});
            if (o.max_runs == 0) fail("--max-runs must be positive", .{});
        } else if (std.mem.startsWith(u8, arg, "--cpu-time=")) {
            o.cpu_time_s = parseSeconds(arg, "--cpu-time=");
        } else if (std.mem.startsWith(u8, arg, "--cpu-samples=")) {
            o.cpu_samples = std.fmt.parseInt(u64, arg[14..], 10) catch fail("invalid --cpu-samples: {s}", .{arg[14..]});
        } else if (std.mem.startsWith(u8, arg, "--interval-us=")) {
            o.interval_us = std.fmt.parseInt(u32, arg[14..], 10) catch fail("invalid --interval-us: {s}", .{arg[14..]});
            if (o.interval_us == 0) fail("--interval-us must be positive", .{});
        } else if (std.mem.eql(u8, arg, "--no-cpu")) {
            o.cpu = false;
        } else if (std.mem.eql(u8, arg, "--no-allocs")) {
            o.allocs = false;
        } else if (std.mem.startsWith(u8, arg, "--output=")) {
            o.output = arg[9..];
            if (o.output.len == 0) fail("--output must not be empty", .{});
        } else if (std.mem.startsWith(u8, arg, "--source-dir=")) {
            try o.source_dirs.append(allocator, arg[13..]);
        } else if (std.mem.startsWith(u8, arg, "--unwind=")) {
            o.unwind = std.meta.stringToEnum(profile_command.UnwindChoice, arg[9..]) orelse fail("invalid --unwind: {s} (auto, frame-pointers or tables)", .{arg[9..]});
        } else if (std.mem.eql(u8, arg, "--serve")) {
            o.serve = true;
        } else if (std.mem.eql(u8, arg, "--no-open")) {
            o.open_browser = false;
        } else if (std.mem.startsWith(u8, arg, "--port=")) {
            o.port = std.fmt.parseInt(u16, arg[7..], 10) catch fail("invalid --port: {s}", .{arg[7..]});
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            try o.names.append(allocator, arg[9..]);
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printHelp();
            std.c._exit(0);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            fail("unknown bench option: {s}", .{arg});
        } else try o.names.append(allocator, arg);
    }
    // A short cap also shortens the minimum, so `--time=0.1` is quick.
    if (time_given) o.min_time_s = @min(o.min_time_s, o.max_time_s);
    return o;
}

fn printHelp() void {
    writeFd(1,
        \\TARGET bench [WORKLOAD...] [OPTION...]
        \\  Measure the executable's Bench workloads (all of them, or those named).
        \\  Build without --fuzz (roc build --debug) for undistorted numbers.
        \\
        \\  --time=SECONDS        cap on the timed runs of one case (default 3)
        \\  --min-time=SECONDS    keep timing a case at least this long (default 0.5)
        \\  --min-runs=N          and at least this many runs (default 10)
        \\  --max-runs=N          stop timing a case after N runs (default 100000)
        \\  --cpu-time=SECONDS    CPU sampling per case (default 1; stops early at --cpu-samples)
        \\  --cpu-samples=N       samples wanted per case (default 2000)
        \\  --interval-us=N       sampling interval (default 100)
        \\  --no-cpu, --no-allocs skip the CPU sampling or allocation profile pass
        \\  --output=DIR          where bench.json, bench.app.html and folded/ go (default .roc-star/bench)
        \\  --serve               then serve the interactive report on 127.0.0.1 and open it: re-run a workload,
        \\                        try other sizes, see what changed (--port=N, --no-open: print the URL; Ctrl-C stops)
        \\  --source-dir=DIR      also look for the app's .roc files here (default: 4 levels below . and the executable's directory)
        \\  --agent               print one compact Markdown report for a coding agent (also ROC_STAR_AGENT=1)
        \\
    );
}

// ---------------------------------------------------------------------------
// Running cases

const metric_names = [_][]const u8{ "ns", "instructions", "cycles", "allocs", "alloc_bytes", "peak_live_bytes", "realloc_moved_bytes" };
const metric_count = metric_names.len;

fn metricOf(r: Run, m: usize) u64 {
    return switch (m) {
        0 => r.ns,
        1 => r.instructions,
        2 => r.cycles,
        3 => r.allocs,
        4 => r.alloc_bytes,
        5 => r.peak_live_bytes,
        6 => r.realloc_moved_bytes,
        else => unreachable,
    };
}

const Case = struct {
    label: []const u8,
    size: ?u64,
    bytes: []const u8,
    runs: u64 = 0,
    warmup_runs: u64 = 0,
    wall_ns: u64 = 0,
    values: [metric_count][]u64 = undefined,
    summary: [metric_count]stats.Summary = undefined,
    cpu_runs: u64 = 0,
    cpu_wall_ns: u64 = 0,
    cpu_samples: u64 = 0,
    cpu_outside: u64 = 0,
    cpu_incomplete: u64 = 0,
    /// Raw stack id -> samples.
    cpu_raw: std.AutoArrayHashMapUnmanaged(u32, u64) = .empty,
    /// Raw stack id -> [allocations, bytes], one run.
    alloc_raw: std.AutoArrayHashMapUnmanaged(u32, [2]u64) = .empty,
    alloc_profile_allocs: u64 = 0,
    alloc_profile_bytes: u64 = 0,
    /// Model stack id -> weight, after symbolization.
    cpu: []const [2]u64 = &.{},
    allocs: []const [2]u64 = &.{},
    alloc_bytes: []const [2]u64 = &.{},
    cpu_total: u64 = 0,
};

const Workload = struct {
    index: u64,
    name: []const u8,
    kind: Kind,
    cases: []Case,
    growth: std.ArrayList(GrowthRow) = .empty,
    functions: std.ArrayList(FunctionRow) = .empty,
    /// The same over the allocation profile's requested bytes.
    alloc_functions: std.ArrayList(FunctionRow) = .empty,
    /// `ranked`'s texts, in the same order: what bench.json and the terminal
    /// show.
    findings: std.ArrayList([]const u8) = .empty,
    /// The findings, most important first.
    ranked: std.ArrayList(Finding) = .empty,
    /// The largest case with a profile.
    largest: ?usize = null,
};

const GrowthRow = struct { metric: []const u8, fit: stats.Growth };

/// A function that carries part of a cost's growth.
const Blamed = struct {
    row: FunctionRow,
    /// Its part of the increase in cost from the smallest to the largest
    /// case, 0 to 1.
    part: f64,
    /// The line of the function where most of its cost is, in the largest case.
    line: u32,
    /// Its callers in the heaviest stack that reaches it, outermost first.
    path: []const []const u8,
};

const Severity = enum {
    /// Grows at least as n^1.5.
    major,
    /// Grows faster than linear.
    minor,
    /// No growth beyond linear, or a scenario's hot spots.
    info,
};

const Finding = struct {
    text: []const u8,
    severity: Severity,
    /// Excess over linear growth times the part of the growth the blamed
    /// functions explain: findings are ranked by it.
    score: f64,
    /// The metric that grows ("alloc_bytes", "instructions", "ns"), or ""
    /// for a scenario's hot spots.
    metric: []const u8,
    growth: ?stats.Growth,
    profile: Profile,
    blame: []const Blamed,
};

const FunctionRow = struct {
    frame: u32,
    name: []const u8,
    module: []const u8,
    kind: symbols.Kind,
    decl_line: u32,
    per_case: []f64,
    share_largest: f64,
    fit: ?stats.Growth,
};

var host: Host = undefined;
var session: *profile_command.Session = undefined;

/// One call into the target for one run of a case.
fn runOnce(index: u64, bytes: []const u8) void {
    host.reset();
    const target = host.held_target();
    const list = host.make_input(bytes);
    const before = regions_done;
    _ = profile_command.invoke(target, index, list, true);
    if (regions_done != before + 1) fail("the workload completed {d} measured regions in one run (expected exactly one); is it a Bench workload?", .{regions_done - before});
}

fn secondsNs(s: f64) u64 {
    return @intFromFloat(s * 1e9);
}

fn metricsPass(gpa: std.mem.Allocator, w: *const Workload, c: *Case, o: *const Options) void {
    pass = .metrics;
    // Warm up: at least one run, then until 50 ms or 1000 runs.
    const warm_start = nowNs();
    var warm: u64 = 0;
    while (warm < 1 or (warm < 1000 and nowNs() - warm_start < 50 * std.time.ns_per_ms)) {
        runOnce(w.index, c.bytes);
        warm += 1;
    }
    c.warmup_runs = warm;
    var series: [metric_count]std.ArrayList(u64) = undefined;
    for (&series) |*s| s.* = .empty;
    const start = nowNs();
    const min_ns = secondsNs(o.min_time_s);
    const max_ns = secondsNs(o.max_time_s);
    while (true) {
        runOnce(w.index, c.bytes);
        for (&series, 0..) |*s, m| s.append(gpa, metricOf(current, m)) catch fail("out of memory", .{});
        const n = series[0].items.len;
        const elapsed = nowNs() - start;
        if (n >= o.max_runs) break;
        if (elapsed >= max_ns) break;
        if (n >= o.min_runs and elapsed >= min_ns) break;
    }
    c.wall_ns = nowNs() - start;
    c.runs = series[0].items.len;
    const scratch = gpa.alloc(u64, c.runs) catch fail("out of memory", .{});
    defer gpa.free(scratch);
    for (&series, 0..) |*s, m| {
        c.values[m] = s.items;
        c.summary[m] = stats.summarize(s.items, scratch);
    }
}

fn cpuPass(gpa: std.mem.Allocator, raw: *capture.RawStacks, w: *const Workload, c: *Case, o: *const Options) void {
    pass = .cpu;
    const s = session;
    const expected: usize = @intCast(@min(o.cpu_samples * 2 + 1000, 2_000_000));
    const snapshot_budget = std.math.clamp(expected * 8192, @as(usize, 16 << 20), @as(usize, 1 << 30));
    sampler.install(gpa, expected, if (s.use_tables) .snapshot else .frame_pointers, snapshot_budget) catch |err| fail("cannot install sampler: {s}", .{@errorName(err)});
    const budget = secondsNs(o.cpu_time_s);
    const start = nowNs();
    sampler.start(o.interval_us, .ticker) catch |err| fail("cannot start timer: {s}", .{@errorName(err)});
    var runs: u64 = 0;
    while (true) {
        runOnce(w.index, c.bytes);
        runs += 1;
        if (@atomicLoad(u64, &sampler.stats.samples, .monotonic) >= o.cpu_samples) break;
        if (nowNs() - start >= budget) break;
    }
    sampler.stop();
    c.cpu_wall_ns = nowNs() - start;
    c.cpu_runs = runs;
    const folded = profile_command.foldSamples(s, raw, &c.cpu_raw);
    var sizes = folded.stack_sizes;
    sizes.deinit(gpa);
    c.cpu_samples = sampler.stats.samples - folded.in_boundary;
    c.cpu_outside = sampler.stats.outside;
    c.cpu_incomplete = sampler.stats.incomplete;
    sampler.release(gpa);
}

fn allocPass(gpa: std.mem.Allocator, raw: *capture.RawStacks, w: *const Workload, c: *Case) void {
    pass = .allocs;
    alloc_profile.init(gpa, raw);
    alloc_profile.unwinder = if (session.use_tables) &session.unwinder else null;
    runOnce(w.index, c.bytes);
    alloc_profile.active = false;
    alloc_profile.unwinder = null;
    for (0..alloc_profile.stackCount()) |id| {
        const ps = alloc_profile.stackAt(id);
        if (ps.allocs == 0) continue;
        c.alloc_raw.put(gpa, @intCast(id), .{ ps.allocs, ps.bytes }) catch fail("out of memory", .{});
    }
    c.alloc_profile_allocs = alloc_profile.totals.allocs;
    c.alloc_profile_bytes = alloc_profile.totals.bytes;
}

// ---------------------------------------------------------------------------
// Analysis

const FnKey = struct { name: []const u8, module: []const u8 };

fn isAnalysed(kind: symbols.Kind) bool {
    return kind == .roc or kind == .platform or kind == .builtin;
}

/// Harness frames: the platform glue every sample passes through.
fn isHarness(name: []const u8, module: []const u8) bool {
    const glue = [_][]const u8{ "Bench", "Fuzz", "Star", "Target", "main" };
    for (glue) |m| if (std.mem.eql(u8, module, m)) return true;
    _ = name;
    return false;
}

fn mergeWeights(arena: std.mem.Allocator, table: *model.Table, raw: *const capture.RawStacks, keys: []const u32, weights: []const u64) ![]const [2]u64 {
    var merged: std.AutoArrayHashMapUnmanaged(u32, u64) = .empty;
    for (keys, weights) |k, v| {
        if (v == 0) continue;
        const id = try table.stack(raw.keys.items[k]);
        const e = try merged.getOrPut(arena, id);
        if (!e.found_existing) e.value_ptr.* = 0;
        e.value_ptr.* += v;
    }
    const out = try arena.alloc([2]u64, merged.count());
    for (merged.keys(), merged.values(), 0..) |k, v, i| out[i] = .{ k, v };
    std.mem.sort([2]u64, out, {}, struct {
        fn less(_: void, x: [2]u64, y: [2]u64) bool {
            return x[0] < y[0];
        }
    }.less);
    return out;
}

fn symbolize(arena: std.mem.Allocator, table: *model.Table, raw: *const capture.RawStacks, c: *Case) !void {
    c.cpu = try mergeWeights(arena, table, raw, c.cpu_raw.keys(), c.cpu_raw.values());
    c.cpu_total = 0;
    for (c.cpu) |wt| c.cpu_total += wt[1];
    const n = c.alloc_raw.count();
    const a = try arena.alloc(u64, n);
    const b = try arena.alloc(u64, n);
    for (c.alloc_raw.values(), 0..) |v, i| {
        a[i] = v[0];
        b[i] = v[1];
    }
    c.allocs = try mergeWeights(arena, table, raw, c.alloc_raw.keys(), a);
    c.alloc_bytes = try mergeWeights(arena, table, raw, c.alloc_raw.keys(), b);
}

/// The headline cost of a case: median instructions when the counters
/// work, else median ns.
fn headline(c: *const Case) f64 {
    if (counters.available and c.summary[1].median > 0) return c.summary[1].median;
    return c.summary[0].median;
}

fn headlineName() []const u8 {
    return if (counters.available) "instructions" else "ns";
}

fn analyse(arena: std.mem.Allocator, table: *model.Table, w: *Workload) !void {
    const cases = w.cases;
    const sized = w.kind == .workload and cases.len >= 3;
    const sizes = try arena.alloc(f64, cases.len);
    for (cases, 0..) |c, i| sizes[i] = @floatFromInt(c.size orelse 0);

    if (sized) {
        const values = try arena.alloc(f64, cases.len);
        for (metric_names, 0..) |m, mi| {
            if ((mi == 1 or mi == 2) and !counters.available) continue;
            for (cases, 0..) |c, i| values[i] = c.summary[mi].median;
            if (stats.fit(sizes, values)) |f| try w.growth.append(arena, .{ .metric = m, .fit = f });
        }
    }

    w.functions = try functionShares(arena, table, w, .cpu, sizes, sized);
    w.alloc_functions = try functionShares(arena, table, w, .alloc_bytes, sizes, sized);
    try findings(arena, table, w, sizes);
}

const Profile = enum { cpu, alloc_bytes };

fn caseWeights(c: *const Case, p: Profile) []const [2]u64 {
    return if (p == .cpu) c.cpu else c.alloc_bytes;
}

/// What a case costs in the profile's terms: the headline median for CPU
/// samples, the median requested bytes for the allocation profile.
fn caseCost(c: *const Case, p: Profile) f64 {
    return if (p == .cpu) headline(c) else c.summary[4].median;
}

/// Inclusive share of each Roc function in each case's profile, the share in
/// the largest case, and (sized) the growth of share x case cost. Sorted by
/// the share in the largest case; at least 1% of it, at most 40.
fn functionShares(arena: std.mem.Allocator, table: *model.Table, w: *Workload, profile: Profile, sizes: []const f64, sized: bool) !std.ArrayList(FunctionRow) {
    const cases = w.cases;
    const frames = table.frames();
    const all_stacks = table.stacks();
    var index: std.HashMapUnmanaged(FnKey, usize, struct {
        pub fn hash(_: @This(), k: FnKey) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(k.name);
            h.update(&.{0});
            h.update(k.module);
            return h.final();
        }
        pub fn eql(_: @This(), x: FnKey, y: FnKey) bool {
            return std.mem.eql(u8, x.name, y.name) and std.mem.eql(u8, x.module, y.module);
        }
    }, 80) = .empty;
    var rows: std.ArrayList(FunctionRow) = .empty;
    var seen: std.ArrayList(usize) = .empty;
    var largest: ?usize = null;
    for (cases, 0..) |*c, ci| {
        const weights = caseWeights(c, profile);
        var total: u64 = 0;
        for (weights) |wt| total += wt[1];
        if (total == 0) continue;
        // Cases are in declaration order; the largest is the biggest size.
        if (largest == null or (c.size orelse 0) >= (cases[largest.?].size orelse 0)) largest = ci;
        for (weights) |wt| {
            seen.clearRetainingCapacity();
            for (all_stacks[@intCast(wt[0])]) |fid| {
                const f = frames[fid];
                if (!isAnalysed(f.kind) or f.instrumentation or isHarness(f.name, f.module)) continue;
                const e = try index.getOrPut(arena, .{ .name = f.name, .module = f.module });
                if (!e.found_existing) {
                    e.value_ptr.* = rows.items.len;
                    const per_case = try arena.alloc(f64, cases.len);
                    @memset(per_case, 0);
                    try rows.append(arena, .{ .frame = fid, .name = f.name, .module = f.module, .kind = f.kind, .decl_line = table.declLine(f.name, f.module), .per_case = per_case, .share_largest = 0, .fit = null });
                }
                const ri = e.value_ptr.*;
                // Without an out-of-line body there is no declaration line:
                // the lowest line seen in the function stands in for it.
                if (table.declLine(f.name, f.module) == 0 and f.line != 0 and (rows.items[ri].decl_line == 0 or f.line < rows.items[ri].decl_line)) rows.items[ri].decl_line = f.line;
                if (std.mem.indexOfScalar(usize, seen.items, ri) != null) continue;
                try seen.append(arena, ri);
                rows.items[ri].per_case[ci] += @floatFromInt(wt[1]);
            }
        }
        for (rows.items) |*r| r.per_case[ci] /= @floatFromInt(total);
    }
    if (profile == .cpu) w.largest = largest;
    const costs = try arena.alloc(f64, cases.len);
    for (rows.items) |*r| {
        r.share_largest = if (largest) |l| r.per_case[l] else 0;
        if (sized) {
            for (cases, 0..) |*c, i| costs[i] = r.per_case[i] * caseCost(c, profile);
            r.fit = stats.fit(sizes, costs);
        }
    }
    std.mem.sort(FunctionRow, rows.items, {}, struct {
        fn less(_: void, a: FunctionRow, b: FunctionRow) bool {
            return a.share_largest > b.share_largest;
        }
    }.less);
    var kept: std.ArrayList(FunctionRow) = .empty;
    for (rows.items) |r| {
        if (kept.items.len == 40) break;
        if (r.share_largest < 0.01) continue;
        try kept.append(arena, r);
    }
    return kept;
}

/// A function that is the whole of every case: the workload's own `run`
/// closure and the like. It carries any growth but explains none.
fn isWrapper(r: FunctionRow) bool {
    for (r.per_case) |share| if (share > 0 and share < 0.9) return false;
    return true;
}

/// The symbolizer names a lambda `Module:LINE#hash`.
fn isLambda(name: []const u8) bool {
    return std.mem.indexOfScalar(u8, name, '#') != null and std.mem.indexOfScalar(u8, name, ':') != null;
}

/// The sources found for the frames' modules, once symbolized.
var bench_sources: ?*const model.SourceMap = null;

fn sourceText(module: []const u8) ?[]const u8 {
    const map = bench_sources orelse return null;
    return if (map.get(module)) |s| s.text else null;
}

/// The line a lambda's name `Module:LINE#hash` (or `Module:~LINE#hash`)
/// gives, 0 when none.
fn lambdaLine(name: []const u8) u32 {
    const colon = std.mem.lastIndexOfScalar(u8, name, ':') orelse return 0;
    const hash_at = std.mem.indexOfScalarPos(u8, name, colon, '#') orelse return 0;
    const digits = std.mem.trimStart(u8, name[colon + 1 .. hash_at], "~");
    return std.fmt.parseInt(u32, digits, 10) catch 0;
}

/// A closure by where it is: "the closure in turned", "the `run` closure in
/// target", from the source when it was found.
fn closureWords(arena: std.mem.Allocator, module: []const u8, line: u32) ?[]const u8 {
    const text = sourceText(module) orelse return null;
    const def = agent.enclosingDefinition(text, line) orelse return null;
    const line_text = agent.sourceLine(text, line) orelse "";
    if (agent.closureField(line_text)) |field| return std.fmt.allocPrint(arena, "the `{s}` closure in {s}", .{ field, def }) catch null;
    return std.fmt.allocPrint(arena, "the closure in {s}", .{def}) catch null;
}

fn functionLabel(arena: std.mem.Allocator, r: FunctionRow) ![]const u8 {
    if (isLambda(r.name)) {
        const hash_at = std.mem.indexOfScalar(u8, r.name, '#').?;
        const where = r.name[0..hash_at];
        if (closureWords(arena, r.module, lambdaLine(r.name))) |words| return std.fmt.allocPrint(arena, "{s} ({s})", .{ words, where });
        return std.fmt.allocPrint(arena, "the closure at {s}", .{where});
    }
    if (r.module.len == 0) return r.name;
    // Names of platform functions already carry their module.
    const qualified = std.mem.indexOfScalar(u8, r.name, '.') != null;
    if (r.decl_line != 0) return std.fmt.allocPrint(arena, "{s} ({s}:{d})", .{ r.name, r.module, r.decl_line });
    if (qualified) return r.name;
    return std.fmt.allocPrint(arena, "{s} ({s})", .{ r.name, r.module });
}

fn exponentWords(arena: std.mem.Allocator, g: stats.Growth) ![]const u8 {
    return std.fmt.allocPrint(arena, "n^{d:.1} ({s})", .{ g.exponent, g.class.words() });
}

/// The index of the innermost frame of `stack` that is the function
/// (`name`, `module`), if any.
fn innermost(frames: []const model.FrameKey, stack: []const u32, name: []const u8, module: []const u8) ?usize {
    var i = stack.len;
    while (i > 0) {
        i -= 1;
        const f = frames[stack[i]];
        if (std.mem.eql(u8, f.name, name) and std.mem.eql(u8, f.module, module)) return i;
    }
    return null;
}

/// Whether `inner` is part of `outer` in a profile: every weighted stack
/// that reaches `inner` also reaches `outer`, and either `outer` has stacks
/// of its own or (each reaching every stack of the other) `inner` is the
/// deeper of the two.
fn within(table: *const model.Table, weights: []const [2]u64, inner: FunctionRow, outer: FunctionRow) bool {
    const frames = table.frames();
    const all = table.stacks();
    var seen = false;
    var deeper = false;
    var outer_alone = false;
    for (weights) |wt| {
        if (wt[1] == 0) continue;
        const st = all[@intCast(wt[0])];
        const i = innermost(frames, st, inner.name, inner.module);
        const o = innermost(frames, st, outer.name, outer.module);
        if (i) |ii| {
            const oo = o orelse return false;
            if (!seen) {
                seen = true;
                deeper = ii > oo;
            }
        } else if (o != null) outer_alone = true;
    }
    return seen and (outer_alone or deeper);
}

/// The line of `r` that carries most of its weight in a profile.
fn hotLine(table: *const model.Table, weights: []const [2]u64, r: FunctionRow) u32 {
    const frames = table.frames();
    const all = table.stacks();
    var lines: [16][2]u64 = undefined;
    var n: usize = 0;
    for (weights) |wt| {
        const st = all[@intCast(wt[0])];
        const at = innermost(frames, st, r.name, r.module) orelse continue;
        const line: u64 = frames[st[at]].line;
        if (line == 0) continue;
        var slot: ?usize = null;
        for (lines[0..n], 0..) |l, k| {
            if (l[0] == line) slot = k;
        }
        if (slot == null and n < lines.len) {
            lines[n] = .{ line, 0 };
            slot = n;
            n += 1;
        }
        if (slot) |k| lines[k][1] += wt[1];
    }
    var best: ?[2]u64 = null;
    for (lines[0..n]) |l| if (best == null or l[1] > best.?[1]) {
        best = l;
    };
    return if (best) |b| @intCast(b[0]) else r.decl_line;
}

/// The named app and builtin functions on the heaviest stack that reaches
/// `r`, outermost first, up to but not including `r`.
fn callPath(arena: std.mem.Allocator, table: *const model.Table, weights: []const [2]u64, r: FunctionRow) ![]const []const u8 {
    const frames = table.frames();
    const all = table.stacks();
    var heaviest: ?[2]u64 = null;
    for (weights) |wt| {
        if (innermost(frames, all[@intCast(wt[0])], r.name, r.module) == null) continue;
        if (heaviest == null or wt[1] > heaviest.?[1]) heaviest = wt;
    }
    const wt = heaviest orelse return &.{};
    const st = all[@intCast(wt[0])];
    const at = innermost(frames, st, r.name, r.module).?;
    var path: std.ArrayList([]const u8) = .empty;
    for (st[0..at]) |fid| {
        const f = frames[fid];
        if (!(f.kind == .roc or f.kind == .builtin) or f.instrumentation or isHarness(f.name, f.module) or isLambda(f.name)) continue;
        const name = if (std.mem.startsWith(u8, f.name, "Builtin.")) f.name["Builtin.".len..] else f.name;
        if (path.items.len > 0 and std.mem.eql(u8, path.items[path.items.len - 1], name)) continue;
        if (std.mem.eql(u8, f.name, r.name) and std.mem.eql(u8, f.module, r.module)) continue;
        try path.append(arena, name);
    }
    return path.items;
}

/// The functions that carry a cost's growth: the app functions (else the
/// builtins) that each account for at least 15% of the increase in cost
/// from the smallest to the largest case, leaving out any that holds
/// another of them, so the most specific remain; largest part first, at
/// most four. One that is the whole of every case (the workload's `run`
/// closure and the like) carries any growth but explains none, so it is
/// named only when nothing else qualifies.
fn blameSet(arena: std.mem.Allocator, table: *const model.Table, rows: []const FunctionRow, cases: []const Case, profile: Profile) ![]const Blamed {
    var first: ?usize = null;
    var last: ?usize = null;
    for (cases, 0..) |*c, i| {
        if (caseCost(c, profile) <= 0 or caseWeights(c, profile).len == 0) continue;
        if (first == null) first = i;
        last = i;
    }
    const a = first orelse return &.{};
    const b = last orelse return &.{};
    if (a == b) return &.{};
    const ca = caseCost(&cases[a], profile);
    const cb = caseCost(&cases[b], profile);
    const increase = cb - ca;
    if (increase <= 0) return &.{};
    const weights = caseWeights(&cases[b], profile);
    for ([_]bool{ false, true }) |wrappers| {
        for ([_]symbols.Kind{ .roc, .builtin }) |kind| {
            var picked: std.ArrayList(Blamed) = .empty;
            for (rows) |r| {
                if (r.kind != kind or isWrapper(r) != wrappers) continue;
                const part = (r.per_case[b] * cb - r.per_case[a] * ca) / increase;
                if (part < 0.15) continue;
                try picked.append(arena, .{ .row = r, .part = @min(part, 1), .line = 0, .path = &.{} });
            }
            if (picked.items.len == 0) continue;
            var kept: std.ArrayList(Blamed) = .empty;
            for (picked.items, 0..) |p, i| {
                const holds_another = for (picked.items, 0..) |q, j| {
                    if (i != j and within(table, weights, q.row, p.row)) break true;
                } else false;
                if (!holds_another) try kept.append(arena, p);
            }
            if (kept.items.len == 0) try kept.appendSlice(arena, picked.items);
            std.mem.sort(Blamed, kept.items, {}, struct {
                fn more(_: void, x: Blamed, y: Blamed) bool {
                    return x.part > y.part;
                }
            }.more);
            if (kept.items.len > 4) kept.shrinkRetainingCapacity(4);
            for (kept.items) |*k| {
                k.line = hotLine(table, weights, k.row);
                k.path = try callPath(arena, table, weights, k.row);
            }
            return kept.items;
        }
    }
    return &.{};
}

fn growthOf(w: *const Workload, metric: []const u8) ?stats.Growth {
    for (w.growth.items) |g| if (std.mem.eql(u8, g.metric, metric)) return g.fit;
    return null;
}

fn severityOf(g: stats.Growth) Severity {
    if (g.exponent >= 1.5) return .major;
    return switch (g.class) {
        .constant, .logarithmic, .sub_linear, .linear => .info,
        else => if (g.exponent >= 1.1) .minor else .info,
    };
}

/// The part of a growth the blamed functions explain together.
fn explained(blame: []const Blamed) f64 {
    var sum: f64 = 0;
    for (blame) |x| sum += x.part;
    return @min(sum, 1);
}

fn scoreOf(g: stats.Growth, blame: []const Blamed) f64 {
    const part = if (blame.len == 0) 0.5 else explained(blame);
    return @max(g.exponent - 1, 0) * part * std.math.clamp(g.r2, 0, 1);
}

/// "f (M:1) 50.0% and g (M:2) 49.0% of the largest case": the blamed
/// functions with their shares, and their growth when `with_growth`.
fn blameWords(arena: std.mem.Allocator, blame: []const Blamed, with_growth: bool) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (blame, 0..) |x, i| {
        if (i > 0) try text.appendSlice(arena, if (i + 1 == blame.len) " and " else ", ");
        try text.print(arena, "{s} {d:.1}%", .{ try functionLabel(arena, x.row), x.row.share_largest * 100 });
        if (with_growth) if (x.row.fit) |f| try text.print(arena, " (grows as {s})", .{try exponentWords(arena, f)});
    }
    return text.items;
}

fn findings(arena: std.mem.Allocator, table: *const model.Table, w: *Workload, sizes: []const f64) !void {
    const cases = w.cases;
    if (w.largest == null) return;
    if (w.kind == .scenario or w.cases.len < 3) {
        // Where the cost goes: the most specific functions that matter.
        var listed: std.ArrayList(Blamed) = .empty;
        var text: std.ArrayList(u8) = .empty;
        const weights = caseWeights(&cases[w.largest.?], .cpu);
        for (w.functions.items) |r| {
            if (!(r.kind == .roc or r.kind == .builtin) or isWrapper(r)) continue;
            if (listed.items.len == 3) break;
            if (listed.items.len > 0) try text.appendSlice(arena, ", ");
            try text.print(arena, "{s} {d:.1}%", .{ try functionLabel(arena, r), r.share_largest * 100 });
            try listed.append(arena, .{ .row = r, .part = r.share_largest, .line = hotLine(table, weights, r), .path = try callPath(arena, table, weights, r) });
        }
        if (listed.items.len > 0) try w.ranked.append(arena, .{
            .text = try std.fmt.allocPrint(arena, "most of the time is in {s} (inclusive share of CPU samples)", .{text.items}),
            .severity = .info,
            .score = 0,
            .metric = "",
            .growth = null,
            .profile = .cpu,
            .blame = listed.items,
        });
        return rankFindings(arena, w);
    }
    const total = growthOf(w, headlineName()) orelse return;
    const flat = severityOf(total) == .info;
    const blame = try blameSet(arena, table, w.functions.items, cases, .cpu);
    var cpu: Finding = .{ .text = "", .severity = severityOf(total), .score = scoreOf(total, blame), .metric = headlineName(), .growth = total, .profile = .cpu, .blame = blame };
    if (flat and (blame.len == 0 or blame[0].row.fit == null or blame[0].row.fit.?.exponent < total.exponent + 0.15)) {
        if (blame.len > 0) {
            cpu.text = try std.fmt.allocPrint(arena, "{s} grows as {s} and no function grows faster; the largest share of the growth is {s} ({d:.1}% of the largest case)", .{ headlineName(), try exponentWords(arena, total), try functionLabel(arena, blame[0].row), blame[0].row.share_largest * 100 });
            cpu.blame = blame[0..1];
        } else cpu.text = try std.fmt.allocPrint(arena, "{s} grows as {s}", .{ headlineName(), try exponentWords(arena, total) });
    } else if (blame.len > 0) {
        const rest = try arena.alloc(f64, cases.len);
        for (cases, 0..) |*c, i| {
            var blamed_share: f64 = 0;
            for (blame) |x| blamed_share += x.row.per_case[i];
            rest[i] = @max(1 - blamed_share, 0) * headline(c);
        }
        const rest_fit = stats.fit(sizes, rest);
        var line: std.ArrayList(u8) = .empty;
        if (blame.len == 1) {
            const p = blame[0].row;
            try line.print(arena, "{s} grows as {s} and is {d:.1}% of the largest case", .{ try functionLabel(arena, p), if (p.fit) |pf| try exponentWords(arena, pf) else "?", p.share_largest * 100 });
        } else {
            try line.print(arena, "{s} grows as {s}, carried by {s} of the largest case", .{ headlineName(), try exponentWords(arena, total), try blameWords(arena, blame, true) });
        }
        if (rest_fit) |rf| try line.print(arena, "; everything else grows as {s}", .{try exponentWords(arena, rf)});
        cpu.text = line.items;
    } else {
        cpu.text = try std.fmt.allocPrint(arena, "{s} grows as {s}; no function carries a large part of the growth", .{ headlineName(), try exponentWords(arena, total) });
    }
    try w.ranked.append(arena, cpu);
    // Allocation traffic that grows faster than the work does.
    if (growthOf(w, "alloc_bytes")) |bytes| {
        if (bytes.exponent >= 1.3 and bytes.exponent >= total.exponent + 0.3) {
            const alloc_blame = try blameSet(arena, table, w.alloc_functions.items, cases, .alloc_bytes);
            var line: std.ArrayList(u8) = .empty;
            try line.print(arena, "requested bytes grow as {s}, faster than {s} ({s})", .{ try exponentWords(arena, bytes), headlineName(), try exponentWords(arena, total) });
            if (alloc_blame.len == 1) {
                const p = alloc_blame[0].row;
                try line.print(arena, "; {s} requests {d:.1}% of them in the largest case", .{ try functionLabel(arena, p), p.share_largest * 100 });
                if (p.fit) |pf| try line.print(arena, " and grows as {s}", .{try exponentWords(arena, pf)});
            } else if (alloc_blame.len > 1) {
                try line.print(arena, "; they are requested by {s} of the largest case", .{try blameWords(arena, alloc_blame, true)});
            }
            try w.ranked.append(arena, .{ .text = line.items, .severity = severityOf(bytes), .score = scoreOf(bytes, alloc_blame), .metric = "alloc_bytes", .growth = bytes, .profile = .alloc_bytes, .blame = alloc_blame });
        }
    }
    return rankFindings(arena, w);
}

/// Order a workload's findings by how much they explain, and list their texts.
fn rankFindings(arena: std.mem.Allocator, w: *Workload) !void {
    std.mem.sort(Finding, w.ranked.items, {}, struct {
        fn more(_: void, x: Finding, y: Finding) bool {
            return x.score > y.score;
        }
    }.more);
    for (w.ranked.items) |f| try w.findings.append(arena, f.text);
}

// ---------------------------------------------------------------------------
// Output

fn human(buf: []u8, v: f64) []const u8 {
    const a = @abs(v);
    if (a >= 1e9) return std.fmt.bufPrint(buf, "{d:.2} G", .{v / 1e9}) catch "?";
    if (a >= 1e6) return std.fmt.bufPrint(buf, "{d:.2} M", .{v / 1e6}) catch "?";
    if (a >= 1e4) return std.fmt.bufPrint(buf, "{d:.1} k", .{v / 1e3}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.0}", .{v}) catch "?";
}

fn humanNs(buf: []u8, ns: f64) []const u8 {
    if (ns >= 1e9) return std.fmt.bufPrint(buf, "{d:.2} s", .{ns / 1e9}) catch "?";
    if (ns >= 1e6) return std.fmt.bufPrint(buf, "{d:.2} ms", .{ns / 1e6}) catch "?";
    if (ns >= 1e3) return std.fmt.bufPrint(buf, "{d:.2} us", .{ns / 1e3}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.0} ns", .{ns}) catch "?";
}

fn humanBytes(buf: []u8, b: f64) []const u8 {
    if (b >= 1 << 30) return std.fmt.bufPrint(buf, "{d:.1} GiB", .{b / (1 << 30)}) catch "?";
    if (b >= 1 << 20) return std.fmt.bufPrint(buf, "{d:.1} MiB", .{b / (1 << 20)}) catch "?";
    if (b >= 1 << 10) return std.fmt.bufPrint(buf, "{d:.1} KiB", .{b / (1 << 10)}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.0} B", .{b}) catch "?";
}

fn pct(s: stats.Summary) f64 {
    return if (s.median > 0) 100 * s.mad / s.median else 0;
}

const Out = struct {
    buf: std.ArrayList(u8) = .empty,
    arena: std.mem.Allocator,
    fn p(self: *Out, comptime fmt: []const u8, args: anytype) void {
        self.buf.print(self.arena, fmt, args) catch {};
    }
};

fn printWorkload(out: *Out, table: *const model.Table, w: *const Workload) void {
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    var b4: [32]u8 = undefined;
    var b5: [32]u8 = undefined;
    out.p("\n{s}  ({s}, {d} case{s})\n", .{ w.name, @tagName(w.kind), w.cases.len, if (w.cases.len == 1) "" else "s" });
    out.p("  {s:<12} {s:>7}  {s:>20}  {s:>20}  {s:>8}  {s:>10}  {s:>10}\n", .{ "case", "runs", "instructions ±MAD", "time ±MAD", "allocs", "bytes", "peak live" });
    for (w.cases) |c| {
        const s = c.summary;
        const ins = if (counters.available) std.fmt.bufPrint(&b5, "{s} ±{d:.1}%", .{ human(&b1, s[1].median), pct(s[1]) }) catch "?" else "n/a";
        var tb: [40]u8 = undefined;
        const tm = std.fmt.bufPrint(&tb, "{s} ±{d:.1}%", .{ humanNs(&b2, s[0].median), pct(s[0]) }) catch "?";
        const label = if (c.size) |n| (std.fmt.bufPrint(&b3, "{d}", .{n}) catch "?") else c.label;
        var ab: [32]u8 = undefined;
        out.p("  {s:<12} {d:>7}  {s:>20}  {s:>20}  {s:>8}  {s:>10}  {s:>10}\n", .{ label, c.runs, ins, tm, human(&ab, s[3].median), humanBytes(&b4, s[4].median), humanBytes(&b1, s[5].median) });
    }
    if (w.growth.items.len > 0) {
        out.p("  growth:", .{});
        for (w.growth.items, 0..) |g, i| {
            if (std.mem.eql(u8, g.metric, "cycles") or std.mem.eql(u8, g.metric, "realloc_moved_bytes")) continue;
            out.p("{s} {s} n^{d:.2} {s}", .{ if (i == 0) "" else ";", g.metric, g.fit.exponent, g.fit.class.words() });
        }
        out.p("\n", .{});
    }
    for (w.findings.items) |f| out.p("  finding: {s}\n", .{f});
    // Self time in the largest case: where the cycles go.
    var largest: ?*const Case = null;
    for (w.cases) |*c| if (c.cpu_total > 0) {
        largest = c;
    };
    if (largest) |c| {
        const pairs = selfTime(out.arena, table, c);
        out.p("  self time ({s}, {d} samples):", .{ c.label, c.cpu_total });
        for (pairs[0..@min(4, pairs.len)], 0..) |pr, i| {
            out.p("{s} {s} {d:.1}%", .{ if (i == 0) "" else ",", pr.name, 100 * @as(f64, @floatFromInt(pr.w)) / @as(f64, @floatFromInt(c.cpu_total)) });
        }
        out.p("\n", .{});
    }
}

const SelfPair = struct { name: []const u8, w: u64 };

/// Self time in a case's CPU profile by leaf function name, largest first.
fn selfTime(arena: std.mem.Allocator, table: *const model.Table, c: *const Case) []const SelfPair {
    const frames = table.frames();
    const stacks_ = table.stacks();
    var self: std.StringArrayHashMapUnmanaged(u64) = .empty;
    for (c.cpu) |wt| {
        const st = stacks_[@intCast(wt[0])];
        if (st.len == 0) continue;
        const e = self.getOrPut(arena, frames[st[st.len - 1]].name) catch continue;
        if (!e.found_existing) e.value_ptr.* = 0;
        e.value_ptr.* += wt[1];
    }
    var pairs: std.ArrayList(SelfPair) = .empty;
    for (self.keys(), self.values()) |k, v| pairs.append(arena, .{ .name = k, .w = v }) catch {};
    std.mem.sort(SelfPair, pairs.items, {}, struct {
        fn less(_: void, a: SelfPair, b: SelfPair) bool {
            return a.w > b.w;
        }
    }.less);
    return pairs.items;
}

fn writeSummary(j: *std.json.Stringify, s: stats.Summary, values: []const u64) !void {
    try j.beginObject();
    inline for (.{ "min", "median", "mean", "max", "stddev", "mad", "outliers" }) |name| {
        try j.objectField(name);
        try j.write(@field(s, name));
    }
    try j.objectField("values");
    try j.beginArray();
    const cap: usize = 2000;
    if (values.len <= cap) {
        for (values) |v| try j.write(v);
    } else {
        for (0..cap) |i| try j.write(values[i * values.len / cap]);
    }
    try j.endArray();
    try j.endObject();
}

fn writeProfile(j: *std.json.Stringify, unit: []const u8, interval_ns: ?u64, weights: []const [2]u64) !void {
    var total: u64 = 0;
    for (weights) |wt| total += wt[1];
    try j.beginObject();
    try j.objectField("unit");
    try j.write(unit);
    if (interval_ns) |i| {
        try j.objectField("interval_ns");
        try j.write(i);
    }
    try j.objectField("total");
    try j.write(total);
    try j.objectField("weights");
    try j.write(weights);
    try j.endObject();
}

fn writeGrowth(j: *std.json.Stringify, g: stats.Growth) !void {
    try j.objectField("exponent");
    try j.write(g.exponent);
    try j.objectField("r2");
    try j.write(g.r2);
    try j.objectField("class");
    try j.write(g.class.words());
}

fn writeFunctions(j: *std.json.Stringify, rows: []const FunctionRow) !void {
    try j.beginArray();
    for (rows) |r| {
        try j.beginObject();
        try j.objectField("frame");
        try j.write(r.frame);
        try j.objectField("name");
        try j.write(r.name);
        try j.objectField("module");
        try j.write(r.module);
        try j.objectField("decl_line");
        try j.write(r.decl_line);
        try j.objectField("share_largest");
        try j.write(r.share_largest);
        if (r.fit) |f| try writeGrowth(j, f);
        try j.objectField("per_case");
        try j.write(r.per_case);
        try j.endObject();
    }
    try j.endArray();
}

fn buildJson(arena: std.mem.Allocator, table: *model.Table, workloads: []const Workload, o: *const Options, notes: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    try j.objectField("schema");
    try j.write(schema);
    try j.objectField("executable");
    try j.write(session.executable);
    try j.objectField("debug_info");
    try j.write(table.debug_info);
    try j.objectField("instrumented");
    try j.write(session.instrumented);
    try j.objectField("headline");
    try j.write(headlineName());
    try j.objectField("settings");
    try j.write(.{ .min_runs = o.min_runs, .min_time_s = o.min_time_s, .max_time_s = o.max_time_s, .max_runs = o.max_runs, .cpu_samples = o.cpu_samples, .cpu_time_s = o.cpu_time_s, .interval_us = o.interval_us });
    try j.objectField("frames");
    try table.writeFrames(&j);
    try j.objectField("stacks");
    try j.write(table.stacks());
    try table.writeSources(arena, &j, o.source_dirs.items, session.executable);
    try j.objectField("workloads");
    try j.beginArray();
    for (workloads) |w| {
        try j.beginObject();
        try j.objectField("name");
        try j.write(w.name);
        try j.objectField("kind");
        try j.write(@tagName(w.kind));
        try j.objectField("cases");
        try j.beginArray();
        for (w.cases) |c| {
            try j.beginObject();
            try j.objectField("label");
            try j.write(c.label);
            try j.objectField("size");
            try j.write(c.size);
            try j.objectField("runs");
            try j.write(c.runs);
            try j.objectField("warmup_runs");
            try j.write(c.warmup_runs);
            try j.objectField("wall_ns");
            try j.write(c.wall_ns);
            try j.objectField("cpu_runs");
            try j.write(c.cpu_runs);
            try j.objectField("cpu_wall_ns");
            try j.write(c.cpu_wall_ns);
            try j.objectField("metrics");
            try j.beginObject();
            for (metric_names, 0..) |m, mi| {
                if ((mi == 1 or mi == 2) and !counters.available) continue;
                try j.objectField(m);
                try writeSummary(&j, c.summary[mi], c.values[mi]);
            }
            try j.endObject();
            try j.objectField("profiles");
            try j.beginObject();
            if (o.cpu) {
                try j.objectField("cpu");
                try writeProfile(&j, "samples", @as(u64, o.interval_us) * 1000, c.cpu);
            }
            if (o.allocs) {
                try j.objectField("allocs");
                try writeProfile(&j, "allocations", null, c.allocs);
                try j.objectField("alloc_bytes");
                try writeProfile(&j, "bytes", null, c.alloc_bytes);
            }
            try j.endObject();
            try j.endObject();
        }
        try j.endArray();
        if (w.kind == .workload) {
            try j.objectField("growth");
            try j.beginArray();
            for (w.growth.items) |g| {
                try j.beginObject();
                try j.objectField("metric");
                try j.write(g.metric);
                try writeGrowth(&j, g.fit);
                try j.endObject();
            }
            try j.endArray();
        }
        try j.objectField("functions");
        try writeFunctions(&j, w.functions.items);
        if (w.alloc_functions.items.len > 0) {
            try j.objectField("alloc_functions");
            try writeFunctions(&j, w.alloc_functions.items);
        }
        try j.objectField("findings");
        try j.write(w.findings.items);
        try j.endObject();
    }
    try j.endArray();
    try j.objectField("notes");
    try j.write(notes);
    try j.endObject();
    return out.toOwnedSlice();
}

fn slug(arena: std.mem.Allocator, text: []const u8) []const u8 {
    const out = arena.alloc(u8, text.len) catch return "case";
    for (text, 0..) |ch, i| out[i] = if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_') ch else '-';
    return out;
}

/// One `frame;frame;... weight` line per stack (root first), for
/// flamegraph.pl, speedscope and friends.
fn writeFolded(arena: std.mem.Allocator, table: *const model.Table, path: []const u8, weights: []const [2]u64) !void {
    var buf: std.ArrayList(u8) = .empty;
    const frames = table.frames();
    for (weights) |wt| {
        const st = table.stacks()[@intCast(wt[0])];
        for (st, 0..) |fid, i| {
            if (i > 0) try buf.append(arena, ';');
            for (frames[fid].name) |ch| try buf.append(arena, if (ch == ';' or ch == ' ' or ch == '\n') '_' else ch);
        }
        try buf.print(arena, " {d}\n", .{wt[1]});
    }
    try quality.atomicWrite(arena, path, buf.items);
}

// ---------------------------------------------------------------------------
// Agent output (see agent.zig)

fn metricWords(metric: []const u8) []const u8 {
    const names = .{
        .{ "ns", "time" },
        .{ "instructions", "instructions" },
        .{ "allocs", "allocations" },
        .{ "alloc_bytes", "requested bytes" },
        .{ "peak_live_bytes", "peak live bytes" },
    };
    inline for (names) |n| if (std.mem.eql(u8, metric, n[0])) return n[1];
    return metric;
}

fn metricIndex(metric: []const u8) usize {
    for (metric_names, 0..) |m, i| if (std.mem.eql(u8, m, metric)) return i;
    return 0;
}

/// A case's median of metric `m`, with its unit.
fn caseValue(arena: std.mem.Allocator, c: *const Case, m: usize) []const u8 {
    const v = c.summary[m].median;
    return switch (m) {
        0 => agent.fmtDuration(arena, v),
        4, 5, 6 => agent.fmtBytes(arena, v),
        else => agent.fmtCount(arena, v),
    };
}

fn sizeLabel(arena: std.mem.Allocator, c: *const Case) []const u8 {
    if (c.size) |n| return std.fmt.allocPrint(arena, "n={d}", .{n}) catch c.label;
    return c.label;
}

/// `path:line` when the module's file was found, else `module:line`.
fn location(arena: std.mem.Allocator, module: []const u8, line: u32) []const u8 {
    const path = if (bench_sources) |map| (if (map.get(module)) |s| s.path else module) else module;
    if (line == 0) return path;
    return std.fmt.allocPrint(arena, "{s}:{d}", .{ path, line }) catch path;
}

/// A blamed function's name for the agent: a closure by where it is.
fn agentName(arena: std.mem.Allocator, r: FunctionRow) []const u8 {
    if (isLambda(r.name)) {
        if (closureWords(arena, r.module, lambdaLine(r.name))) |words| return words;
        return "a closure";
    }
    return if (std.mem.startsWith(u8, r.name, "Builtin.")) r.name["Builtin.".len..] else r.name;
}

/// The declaration line and the hot line of a function, from its source.
fn agentExcerpt(doc: *agent.Doc, r: FunctionRow, hot: u32) void {
    const text = sourceText(r.module) orelse return;
    const decl = if (isLambda(r.name)) lambdaLine(r.name) else r.decl_line;
    if (decl != 0 and hot >= decl and hot - decl <= 4) {
        agent.excerpt(doc, text, decl, hot);
    } else {
        if (decl != 0) agent.excerpt(doc, text, decl, decl);
        if (hot != 0 and hot != decl) agent.excerpt(doc, text, hot, hot);
    }
}

fn sameBlame(x: []const Blamed, y: []const Blamed) bool {
    if (x.len == 0 or x.len != y.len) return false;
    for (x) |a| {
        const found = for (y) |b| {
            if (std.mem.eql(u8, a.row.name, b.row.name) and std.mem.eql(u8, a.row.module, b.row.module)) break true;
        } else false;
        if (!found) return false;
    }
    return true;
}

const Ranked = struct { w: *const Workload, f: *const Finding };

/// The bench.json an earlier run left at the same output path, if any: the
/// agent report compares against it.
fn loadPrevious(arena: std.mem.Allocator, path: []const u8) ?std.json.Value {
    const bytes = profile_command.readFile(arena, path) catch return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return null;
    if (value != .object) return null;
    const s = value.object.get("schema") orelse return null;
    if (s != .string or !std.mem.eql(u8, s.string, schema)) return null;
    return value;
}

fn jsonField(v: std.json.Value, name: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(name) else null;
}

fn jsonNumber(v: ?std.json.Value) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

fn previousWorkload(previous: std.json.Value, name: []const u8) ?std.json.Value {
    const list = jsonField(previous, "workloads") orelse return null;
    if (list != .array) return null;
    for (list.array.items) |w| {
        const n = jsonField(w, "name") orelse continue;
        if (n == .string and std.mem.eql(u8, n.string, name)) return w;
    }
    return null;
}

fn previousMedian(w: std.json.Value, label: []const u8, metric: []const u8) ?f64 {
    const cases = jsonField(w, "cases") orelse return null;
    if (cases != .array) return null;
    for (cases.array.items) |c| {
        const l = jsonField(c, "label") orelse continue;
        if (l != .string or !std.mem.eql(u8, l.string, label)) continue;
        return jsonNumber(jsonField(jsonField(jsonField(c, "metrics") orelse return null, metric) orelse return null, "median"));
    }
    return null;
}

fn previousExponent(w: std.json.Value, metric: []const u8) ?f64 {
    const growth = jsonField(w, "growth") orelse return null;
    if (growth != .array) return null;
    for (growth.array.items) |g| {
        const m = jsonField(g, "metric") orelse continue;
        if (m == .string and std.mem.eql(u8, m.string, metric)) return jsonNumber(jsonField(g, "exponent"));
    }
    return null;
}

/// "3.24 ms -> 99.1 us (32.7x less)".
fn changeWords(arena: std.mem.Allocator, m: usize, before: f64, after_case: *const Case) []const u8 {
    var shadow = after_case.*;
    shadow.summary[m].median = before;
    const was = caseValue(arena, &shadow, m);
    const now = caseValue(arena, after_case, m);
    const after = after_case.summary[m].median;
    if (before <= 0 or after <= 0) return std.fmt.allocPrint(arena, "{s} -> {s}", .{ was, now }) catch "";
    const ratio = if (after < before) before / after else after / before;
    const direction = if (after < before) "less" else "more";
    if (@abs(ratio - 1) < 0.03) return std.fmt.allocPrint(arena, "{s} -> {s} (unchanged)", .{ was, now }) catch "";
    if (ratio >= 100) return std.fmt.allocPrint(arena, "{s} -> {s} ({d:.0}x {s})", .{ was, now, ratio, direction }) catch "";
    if (ratio >= 10) return std.fmt.allocPrint(arena, "{s} -> {s} ({d:.1}x {s})", .{ was, now, ratio, direction }) catch "";
    return std.fmt.allocPrint(arena, "{s} -> {s} ({d:.2}x {s})", .{ was, now, ratio, direction }) catch "";
}

fn printChanges(doc: *agent.Doc, arena: std.mem.Allocator, workloads: []const Workload, previous: std.json.Value) void {
    doc.section("Change since the previous run");
    doc.p("compared with the bench.json the previous run left here ({s} build then)\n", .{if (jsonField(previous, "instrumented")) |x| (if (x == .bool and x.bool) "instrumented" else "plain") else "unknown"});
    for (workloads) |*w| {
        const old = previousWorkload(previous, w.name) orelse {
            doc.p("- {s}: new workload\n", .{w.name});
            continue;
        };
        const c = &w.cases[w.cases.len - 1];
        doc.p("- {s} at {s}:", .{ w.name, sizeLabel(arena, c) });
        var first = true;
        for ([_]usize{ 0, 1, 4 }) |m| {
            if (m == 1 and !counters.available) continue;
            const before = previousMedian(old, c.label, metric_names[m]) orelse continue;
            doc.p("{s} {s} {s}", .{ if (first) "" else ";", metricWords(metric_names[m]), changeWords(arena, m, before, c) });
            first = false;
        }
        if (first) doc.raw(" no matching case in the previous run");
        doc.raw("\n");
        var grew = false;
        for ([_][]const u8{ headlineName(), "alloc_bytes" }) |metric| {
            const before = previousExponent(old, metric) orelse continue;
            const now = growthOf(w, metric) orelse continue;
            if (@abs(before - now.exponent) < 0.1) continue;
            doc.p("{s}{s} n^{d:.2} -> n^{d:.2}", .{ if (grew) "; " else "  growth: ", metricWords(metric), before, now.exponent });
            grew = true;
        }
        if (grew) doc.raw("\n");
    }
}

const AgentContext = struct {
    /// The bench.json of the previous run at the same output path.
    previous: ?std.json.Value = null,
    executable: []const u8,
    /// The options given, to repeat in the commands printed.
    flags: []const []const u8,
    json_path: []const u8,
    folded_dir: []const u8,
    notes: []const []const u8,
    total_ns: u64,
};

fn benchCommand(arena: std.mem.Allocator, ctx: *const AgentContext, workload: ?[]const u8) []const u8 {
    var text: std.ArrayList(u8) = .empty;
    text.print(arena, "{s} bench", .{agent.shellWord(arena, ctx.executable)}) catch {};
    if (workload) |name| text.print(arena, " {s}", .{agent.shellWord(arena, name)}) catch {};
    for (ctx.flags) |f| text.print(arena, " {s}", .{agent.shellWord(arena, f)}) catch {};
    text.appendSlice(arena, " --agent") catch {};
    return text.items;
}

fn printAgent(arena: std.mem.Allocator, table: *const model.Table, workloads: []const Workload, ctx: *const AgentContext) void {
    var doc = agent.Doc.init(arena);
    var ranked: std.ArrayList(Ranked) = .empty;
    var major: usize = 0;
    var minor: usize = 0;
    var growing: usize = 0;
    for (workloads) |*w| {
        var grows = false;
        for (w.ranked.items) |*f| {
            if (f.severity == .info and f.growth != null) continue;
            ranked.append(arena, .{ .w = w, .f = f }) catch {};
            switch (f.severity) {
                .major => major += 1,
                .minor => minor += 1,
                .info => {},
            }
            if (f.severity != .info) grows = true;
        }
        if (grows) growing += 1;
    }
    std.mem.sort(Ranked, ranked.items, {}, struct {
        fn more(_: void, x: Ranked, y: Ranked) bool {
            if (x.f.score != y.f.score) return x.f.score > y.f.score;
            return @backingInt(x.f.severity) < @backingInt(y.f.severity);
        }
    }.more);

    doc.p("# roc-star bench: {s} ({d} workload{s})\n", .{ std.fs.path.basename(ctx.executable), workloads.len, if (workloads.len == 1) "" else "s" });
    if (major + minor > 0) {
        const worst = ranked.items[0];
        doc.p("verdict: {d} major and {d} minor finding{s} of super-linear growth in {d} of {d} workloads; worst: {s}: {s} grow as n^{d:.2} ({s})\n", .{
            major,                       minor,                     if (major + minor == 1) "" else "s", growing, workloads.len, worst.w.name,
            metricWords(worst.f.metric), worst.f.growth.?.exponent, worst.f.growth.?.class.words(),
        });
    } else if (ranked.items.len > 0) {
        doc.p("verdict: no super-linear growth; where the time goes is listed below\n", .{});
    } else doc.p("verdict: no super-linear growth in {d} workload{s}\n", .{ workloads.len, if (workloads.len == 1) "" else "s" });
    doc.p("build: {s}; debug info: {s}; instruction counts: {s}; measured in {d:.1} s\n", .{
        if (session.instrumented) "instrumented (--fuzz), numbers distorted" else "plain (no --fuzz)",
        if (table.debug_info) "yes" else "no",
        if (counters.available) "yes" else "no",
        @as(f64, @floatFromInt(ctx.total_ns)) / 1e9,
    });

    doc.section("Findings");
    if (ranked.items.len == 0) doc.raw("none\n");
    for (ranked.items, 1..) |item, number| {
        const w = item.w;
        const f = item.f;
        const largest = &w.cases[w.largest orelse w.cases.len - 1];
        if (f.growth) |g| {
            doc.p("### {d}. {s}: {s} grow as n^{d:.2} ({s}){s}\n", .{ number, w.name, metricWords(f.metric), g.exponent, g.class.words(), if (f.severity == .minor) " [minor]" else "" });
            const m = metricIndex(f.metric);
            const smallest = &w.cases[0];
            doc.p("- evidence: {s} {s} at {s} -> {s} at {s} (n^{d:.2}, r2 {d:.2});", .{ metricWords(f.metric), caseValue(arena, smallest, m), sizeLabel(arena, smallest), caseValue(arena, largest, m), sizeLabel(arena, largest), g.exponent, g.r2 });
            var first = true;
            for (w.growth.items) |gr| {
                if (std.mem.eql(u8, gr.metric, f.metric) or std.mem.eql(u8, gr.metric, "cycles") or std.mem.eql(u8, gr.metric, "realloc_moved_bytes")) continue;
                doc.p("{s} {s} n^{d:.2}", .{ if (first) "" else ",", metricWords(gr.metric), gr.fit.exponent });
                first = false;
            }
            doc.raw("\n");
            // What the allocation growths say about the cause.
            if (std.mem.eql(u8, f.metric, "alloc_bytes")) if (growthOf(w, "allocs")) |count_growth| {
                const per = g.exponent - count_growth.exponent;
                if (per >= 0.5) {
                    doc.p("- reading: allocations grow as n^{d:.2} but bytes per allocation as n^{d:.2}: each step allocates (copies) something whose size grows with n, such as a whole list or string\n", .{ count_growth.exponent, per });
                } else if (count_growth.exponent >= 1.5) {
                    doc.p("- reading: the number of allocations itself grows as n^{d:.2}: something allocates inside a loop nested in another\n", .{count_growth.exponent});
                }
            };
        } else {
            doc.p("### {d}. {s}: where the time goes ({s}, {d} case{s}, no growth to fit)\n", .{ number, w.name, @tagName(w.kind), w.cases.len, if (w.cases.len == 1) "" else "s" });
            doc.p("- evidence: {s} per run, {s} allocations, {s} requested at {s}\n", .{ caseValue(arena, largest, 0), caseValue(arena, largest, 3), caseValue(arena, largest, 4), sizeLabel(arena, largest) });
        }
        var earlier: ?usize = null;
        for (ranked.items[0 .. number - 1], 1..) |prev, k| {
            if (sameBlame(prev.f.blame, f.blame)) {
                earlier = k;
                break;
            }
        }
        const unit: []const u8 = if (f.profile == .cpu) "CPU samples" else "requested bytes";
        if (f.blame.len == 0) {
            doc.raw("- blamed: no function carries a large part of it; see the self time under Workloads\n");
        } else if (earlier) |k| {
            doc.p("- blamed: the same functions as finding {d} ({s}: ", .{ k, unit });
            for (f.blame, 0..) |x, i| doc.p("{s}{s} {d:.1}%", .{ if (i == 0) "" else ", ", agentName(arena, x.row), x.row.share_largest * 100 });
            doc.raw(")\n");
        } else {
            if (f.growth != null) {
                doc.p("- blamed (share of {s} at {s}; together they carry {d:.0}% of the growth):\n", .{ unit, sizeLabel(arena, largest), explained(f.blame) * 100 });
            } else doc.p("- hot functions (inclusive share of {s} at {s}):\n", .{ unit, sizeLabel(arena, largest) });
            for (f.blame) |x| {
                doc.p("  - {s} at {s}: {d:.1}%", .{ agentName(arena, x.row), location(arena, x.row.module, x.line), x.row.share_largest * 100 });
                if (f.growth != null) if (x.row.fit) |rf| doc.p(", grows as n^{d:.2}", .{rf.exponent});
                if (x.path.len > 0) {
                    doc.raw("; via ");
                    for (x.path, 0..) |name, i| doc.p("{s}{s}", .{ if (i == 0) "" else " > ", name });
                }
                doc.raw("\n");
                agentExcerpt(&doc, x.row, x.line);
            }
        }
        doc.p("- re-check: `{s}`\n", .{benchCommand(arena, ctx, w.name)});
    }

    if (ctx.previous) |previous| printChanges(&doc, arena, workloads, previous);

    doc.section("Workloads");
    for (workloads) |*w| {
        doc.p("### {s} ({s}, {d} case{s})\n", .{ w.name, @tagName(w.kind), w.cases.len, if (w.cases.len == 1) "" else "s" });
        if (w.growth.items.len > 0) {
            doc.raw("growth:");
            var first = true;
            for (w.growth.items) |g| {
                if (std.mem.eql(u8, g.metric, "cycles") or std.mem.eql(u8, g.metric, "realloc_moved_bytes")) continue;
                doc.p("{s} {s} n^{d:.2}", .{ if (first) "" else ",", metricWords(g.metric), g.fit.exponent });
                first = false;
            }
            doc.raw("\n");
        }
        // At most three cases: the smallest, one in the middle, the largest.
        var picks: [3]usize = .{ 0, w.cases.len / 2, w.cases.len - 1 };
        var n_picks: usize = 3;
        if (w.cases.len <= 3) {
            for (0..w.cases.len) |i| picks[i] = i;
            n_picks = w.cases.len;
        }
        doc.p("| case | time | {s}allocs | requested | peak live |\n|---|---:|{s}---:|---:|---:|\n", .{ if (counters.available) "instructions | " else "", if (counters.available) "---:|" else "" });
        for (picks[0..n_picks]) |i| {
            const c = &w.cases[i];
            doc.p("| {s} | {s} | ", .{ sizeLabel(arena, c), caseValue(arena, c, 0) });
            if (counters.available) doc.p("{s} | ", .{caseValue(arena, c, 1)});
            doc.p("{s} | {s} | {s} |\n", .{ caseValue(arena, c, 3), caseValue(arena, c, 4), caseValue(arena, c, 5) });
        }
        if (w.cases.len > n_picks) doc.p("({d} of {d} cases shown; all are in the JSON report)\n", .{ n_picks, w.cases.len });
        var largest: ?*const Case = null;
        for (w.cases) |*c| if (c.cpu_total > 0) {
            largest = c;
        };
        if (largest) |c| {
            const pairs = selfTime(arena, table, c);
            doc.p("self time at {s}:", .{sizeLabel(arena, c)});
            var listed: usize = 0;
            var copying = false;
            for (pairs) |pr| {
                if (listed == 3) break;
                if (std.mem.startsWith(u8, pr.name, "<unnamed")) continue;
                const name = if (std.mem.startsWith(u8, pr.name, "dev_wrappers.roc_builtins_")) pr.name["dev_wrappers.roc_builtins_".len..] else pr.name;
                doc.p("{s} {s} {d:.1}%", .{ if (listed == 0) "" else ",", name, 100 * @as(f64, @floatFromInt(pr.w)) / @as(f64, @floatFromInt(c.cpu_total)) });
                if (std.mem.eql(u8, name, "memmove") or std.mem.eql(u8, name, "memcpy")) copying = true;
                listed += 1;
            }
            doc.raw(if (copying) " (memmove/memcpy: the time is spent copying bytes)\n" else "\n");
        }
    }

    doc.section("Limits");
    var limits: usize = 0;
    if (session.instrumented) {
        doc.raw("- build: instrumented (--fuzz): coverage counters and comparison tracing inflate every number, often several-fold; rebuild with `roc build --debug` to benchmark\n");
        limits += 1;
    }
    if (!table.debug_info) {
        doc.raw("- no debug info: functions are addresses; rebuild with --debug\n");
        limits += 1;
    }
    if (!counters.available) {
        doc.raw("- hardware counters are unavailable\n");
        limits += 1;
    }
    for (workloads) |*w| {
        for (w.growth.items) |g| {
            if (std.mem.eql(u8, g.metric, "cycles") or std.mem.eql(u8, g.metric, "realloc_moved_bytes")) continue;
            if (g.fit.r2 < 0.9) {
                doc.p("- {s}: the fit of {s} is loose (r2 {d:.2}); treat n^{d:.2} as rough\n", .{ w.name, metricWords(g.metric), g.fit.r2, g.fit.exponent });
                limits += 1;
            }
        }
        if (w.kind == .workload and w.cases.len < 3) {
            doc.p("- {s}: {d} sizes are too few to fit growth (needs 3)\n", .{ w.name, w.cases.len });
            limits += 1;
        }
        for (w.cases) |*c| {
            if (c.runs < 10) {
                doc.p("- {s} / {s}: only {d} timed runs\n", .{ w.name, sizeLabel(arena, c), c.runs });
                limits += 1;
            }
            if (c.summary[0].median < 5000) {
                doc.p("- {s} / {s}: a run takes {s}; measurement overhead can affect runs this short\n", .{ w.name, sizeLabel(arena, c), agent.fmtDuration(arena, c.summary[0].median) });
                limits += 1;
                break;
            }
        }
    }
    for (ctx.notes) |n| {
        const few_samples = std.mem.startsWith(u8, n, "cpu: ") and std.mem.indexOf(u8, n, " has only ") != null;
        const incomplete = std.mem.startsWith(u8, n, "cpu: ") and std.mem.indexOf(u8, n, " stack walks stopped short ") != null;
        const mismatch = std.mem.startsWith(u8, n, "allocations: ") and std.mem.indexOf(u8, n, " saw ") != null;
        if (few_samples or incomplete or mismatch) {
            doc.p("- {s}\n", .{n});
            limits += 1;
        }
    }
    var missing: std.ArrayList(u8) = .empty;
    for (workloads) |*w| for (w.ranked.items) |f| for (f.blame) |x| {
        if (x.row.kind != .roc or sourceText(x.row.module) != null) continue;
        if (std.mem.indexOf(u8, missing.items, x.row.module) != null) continue;
        missing.print(arena, "{s}{s}", .{ if (missing.items.len == 0) "" else ", ", x.row.module }) catch {};
    };
    if (missing.items.len > 0) {
        doc.p("- no source found for {s} (searched 4 levels below the current and executable directories); pass --source-dir=DIR for excerpts\n", .{missing.items});
        limits += 1;
    }
    if (limits == 0) doc.raw("none\n");

    doc.section("Next commands");
    var app_source: ?[]const u8 = null;
    if (bench_sources) |map| for (map.values()) |s| {
        if (std.mem.startsWith(u8, s.text, "app ") or std.mem.startsWith(u8, s.text, "app[")) app_source = s.path;
    };
    if (app_source) |path| {
        const build = std.fmt.allocPrint(arena, "roc build {s} {s} --output={s}", .{ if (session.instrumented) "--fuzz" else "--debug", agent.shellWord(arena, path), agent.shellWord(arena, ctx.executable) }) catch "";
        doc.command("rebuild after a change", build);
    } else doc.p("- rebuild after a change: `roc build --debug APP.roc --output={s}`\n", .{agent.shellWord(arena, ctx.executable)});
    doc.command("re-run every workload", benchCommand(arena, ctx, null));
    doc.p("- full report: `{s}` (format {s}; per-case runs, profiles, stacks, sources); folded stacks: `{s}/`\n", .{ ctx.json_path, schema, ctx.folded_dir });
    doc.emit();
}

// ---------------------------------------------------------------------------

pub fn run(argc: usize, argv: [*][*:0]u8, adapter: Host) noreturn {
    host = adapter;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const arena = arena_state.allocator();
    const gpa = std.heap.c_allocator;
    const o = parse(arena, argc, argv) catch |err| fail("{s}", .{@errorName(err)});

    // The workloads to run.
    var workloads: std.ArrayList(Workload) = .empty;
    const count = host.target_count();
    var any_bench = false;
    for (0..@intCast(count)) |i| {
        const index: u64 = @intCast(i);
        const kind = kindOf(host.goals(arena, index)) orelse continue;
        any_bench = true;
        const name = host.name(arena, index);
        if (o.names.items.len > 0) {
            var wanted = false;
            for (o.names.items) |n| if (std.mem.eql(u8, n, name)) {
                wanted = true;
            };
            if (!wanted) continue;
        }
        const examples = host.examples(arena, index) catch |err| fail("cannot prepare the cases of {s}: {s}", .{ name, @errorName(err) });
        const cases = arena.alloc(Case, examples.len) catch fail("out of memory", .{});
        for (examples, 0..) |e, k| {
            const size: ?u64 = if (kind == .workload) std.fmt.parseInt(u64, e.bytes, 10) catch fail("{s}: case {s} does not encode a size", .{ name, e.name }) else null;
            cases[k] = .{ .label = e.name, .size = size, .bytes = e.bytes };
        }
        if (cases.len == 0) fail("{s} declares no cases", .{name});
        workloads.append(arena, .{ .index = index, .name = name, .kind = kind, .cases = cases }) catch fail("out of memory", .{});
    }
    if (!any_bench) fail("this executable declares no Bench workloads (see Bench.workload and Bench.scenario)", .{});
    for (o.names.items) |n| {
        var found = false;
        for (workloads.items) |w| if (std.mem.eql(u8, w.name, n)) {
            found = true;
        };
        if (!found) fail("no Bench workload named {s}", .{n});
    }

    var popts: profile_command.Options = .{ .unwind = o.unwind };
    popts.source_dirs = o.source_dirs;
    session = profile_command.openSession(arena, &popts);
    profile_command.calibrateCounters();

    const tty = std.c.isatty(1) != 0 and !agent.enabled;
    var out: Out = .{ .arena = arena };
    if (!agent.enabled) {
        out.p("bench: {d} workload{s}, {s} build{s}\n", .{
            workloads.items.len,
            if (workloads.items.len == 1) "" else "s",
            if (session.instrumented) "instrumented (--fuzz)" else "plain",
            if (session.instrumented) ": NUMBERS ARE DISTORTED by coverage instrumentation and comparison tracing; rebuild without --fuzz to benchmark" else "",
        });
        writeFd(1, out.buf.items);
        out.buf.clearRetainingCapacity();
    }

    armed = true;
    var raw = capture.RawStacks.init(gpa);
    const started = nowNs();
    for (workloads.items) |*w| {
        for (w.cases) |*c| {
            if (tty) {
                var b: [256]u8 = undefined;
                writeFd(1, std.fmt.bufPrint(&b, "\r  running {s} / {s} ...\x1b[K", .{ w.name, c.label }) catch "");
            }
            bench_serve.progress("case\t{d}\t{d}\t{s}", .{ @as(usize, @intCast(c - w.cases.ptr)), w.cases.len, c.label });
            const crash_name = std.fmt.allocPrint(arena, "{s} / {s}", .{ w.name, c.label }) catch "";
            profile_command.current_name = crash_name;
            metricsPass(gpa, w, c, &o);
            if (o.cpu) cpuPass(gpa, &raw, w, c, &o);
            if (o.allocs) allocPass(gpa, &raw, w, c);
            profile_command.current_name = null;
        }
    }
    armed = false;
    if (tty) writeFd(1, "\r\x1b[K");
    const total_ns = nowNs() - started;

    const table = model.Table.create(arena, session.instrumented) catch fail("out of memory", .{});
    for (workloads.items) |*w| {
        for (w.cases) |*c| symbolize(arena, table, &raw, c) catch |err| fail("cannot symbolize: {s}", .{@errorName(err)});
    }
    // Before the analysis, which names closures by their place in the source.
    bench_sources = table.sources(arena, o.source_dirs.items, session.executable) catch null;
    for (workloads.items) |*w| analyse(arena, table, w) catch |err| fail("analysis failed: {s}", .{@errorName(err)});

    // Notes.
    var notes: std.ArrayList([]const u8) = .empty;
    notes.appendSlice(arena, table.notes.items) catch {};
    const note = struct {
        fn add(list: *std.ArrayList([]const u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
            list.append(a, std.fmt.allocPrint(a, fmt, args) catch return) catch return;
        }
    }.add;
    if (session.instrumented) {
        note(&notes, arena, "build: instrumented (--fuzz): every number here is distorted by sanitizer-coverage counters and comparison tracing (often several-fold); rebuild with roc build --debug (no --fuzz) to benchmark", .{});
    } else note(&notes, arena, "build: plain (no --fuzz): undistorted", .{});
    note(&notes, arena, "method: per case, warm-up runs (at least 1, up to 50 ms or 1000 runs), then timed runs until {d} runs and {d:.2} s, capped at {d:.2} s or {d} runs; every run is measured on its own, between the start of the Bench region and the hand-over of its result; setup is not measured", .{ o.min_runs, o.min_time_s, o.max_time_s, o.max_runs });
    if (counters.available and builtin.os.tag == .linux) {
        note(&notes, arena, "method: user-space instructions and cycles come from Linux perf events on the benchmark thread (read overhead {d} instructions / {d} cycles subtracted). Time comes from the monotonic clock", .{ counters.overhead.instructions, counters.overhead.cycles });
    } else if (counters.available) {
        note(&notes, arena, "method: instructions and cycles come from proc_pid_rusage (read overhead {d} instructions / {d} cycles subtracted); ns from the 24 MHz uptime clock (41.7 ns ticks), so runs shorter than a few microseconds are quantised", .{ counters.overhead.instructions, counters.overhead.cycles });
    } else note(&notes, arena, "method: time comes from the monotonic clock. Hardware counters are unavailable", .{});
    note(&notes, arena, "method: outliers are runs outside Tukey's fences (1.5 IQR beyond the quartiles); mad is the unscaled median absolute deviation", .{});
    if (o.cpu) note(&notes, arena, "cpu: sampled every {d} us, only inside the measured region, until {d} samples or {d:.2} s per case; stacks from {s}", .{ o.interval_us, o.cpu_samples, o.cpu_time_s, if (session.use_tables) "the executable's unwind tables" else "frame-pointer records" });
    if (o.allocs) note(&notes, arena, "allocations: profiles come from one run of each case", .{});
    if ((o.cpu or o.allocs) and !session.use_tables) note(&notes, arena, "stack walks can skip callers in code compiled without frame pointers", .{});
    note(&notes, arena, "growth: least-squares fit of log(median) against log(size); a function's cost in a case is its inclusive share of CPU samples times the case's median {s}", .{headlineName()});
    for (workloads.items) |w| for (w.cases) |c| {
        if (o.allocs and (c.alloc_profile_allocs != @as(u64, @intFromFloat(c.summary[3].median)))) note(&notes, arena, "allocations: {s} / {s}: the allocation pass saw {d} allocations, the timed runs a median of {d:.0}", .{ w.name, c.label, c.alloc_profile_allocs, c.summary[3].median });
        if (o.cpu and c.cpu_total < 200) note(&notes, arena, "cpu: {s} / {s} has only {d} samples; its shares are rough", .{ w.name, c.label, c.cpu_total });
        if (o.cpu and c.cpu_incomplete > 0) note(&notes, arena, "cpu: {s} / {s}: {d} stack walks stopped short of the host boundary", .{ w.name, c.label, c.cpu_incomplete });
    };

    const json = buildJson(arena, table, workloads.items, &o, notes.items) catch |err| fail("cannot build bench.json: {s}", .{@errorName(err)});
    std.Io.Dir.createDirPath(.cwd(), io(), o.output) catch |err| fail("cannot create {s}: {s}", .{ o.output, @errorName(err) });
    const json_path = std.fs.path.join(arena, &.{ o.output, "bench.json" }) catch fail("out of memory", .{});
    const previous = if (agent.enabled) loadPrevious(arena, json_path) else null;
    quality.atomicWrite(arena, json_path, json) catch |err| fail("cannot write {s}: {s}", .{ json_path, @errorName(err) });
    const folded_dir = std.fs.path.join(arena, &.{ o.output, "folded" }) catch fail("out of memory", .{});
    std.Io.Dir.createDirPath(.cwd(), io(), folded_dir) catch |err| fail("cannot create {s}: {s}", .{ folded_dir, @errorName(err) });
    var folded_files: usize = 0;
    for (workloads.items) |w| for (w.cases) |c| {
        const base = std.fmt.allocPrint(arena, "{s}.{s}", .{ slug(arena, w.name), slug(arena, c.label) }) catch continue;
        const Spec = struct { name: []const u8, weights: []const [2]u64, on: bool };
        const specs = [_]Spec{ .{ .name = "cpu", .weights = c.cpu, .on = o.cpu }, .{ .name = "alloc_bytes", .weights = c.alloc_bytes, .on = o.allocs } };
        for (specs) |spec| if (spec.on) {
            const path = std.fmt.allocPrint(arena, "{s}/{s}.{s}.folded", .{ folded_dir, base, spec.name }) catch continue;
            writeFolded(arena, table, path, spec.weights) catch |err| print("cannot write {s}: {s}\n", .{ path, @errorName(err) });
            folded_files += 1;
        };
    };
    const app_path = std.fs.path.join(arena, &.{ o.output, "bench.app.html" }) catch fail("out of memory", .{});
    var app_written = false;
    if (assets.embedded) {
        if (assets.offlinePage(arena, json)) |page| {
            quality.atomicWrite(arena, app_path, page) catch |err| print("report app: cannot write {s}: {s}\n", .{ app_path, @errorName(err) });
            app_written = true;
        } else |err| print("report app: {s}\n", .{@errorName(err)});
    }

    if (agent.enabled) {
        var flags: std.ArrayList([]const u8) = .empty;
        for (2..argc) |i| {
            const arg = std.mem.span(argv[i]);
            if (!std.mem.startsWith(u8, arg, "-") or std.mem.startsWith(u8, arg, "--target=") or std.mem.eql(u8, arg, "--serve") or std.mem.eql(u8, arg, "--no-open")) continue;
            flags.append(arena, arg) catch {};
        }
        printAgent(arena, table, workloads.items, &.{
            .previous = previous,
            .executable = std.mem.span(argv[0]),
            .flags = flags.items,
            .json_path = json_path,
            .folded_dir = folded_dir,
            .notes = notes.items,
            .total_ns = total_ns,
        });
        table.deinit();
        std.c._exit(0);
    }
    for (workloads.items) |*w| printWorkload(&out, table, w);
    out.p("\nmeasured in {d:.1} s; wrote {s}, {d} folded stack files in {s}", .{ @as(f64, @floatFromInt(total_ns)) / 1e9, json_path, folded_files, folded_dir });
    if (app_written) out.p(", {s}", .{app_path});
    out.p("\n", .{});
    if (!app_written and !assets.embedded) out.p("report app not embedded in this platform build: no {s}\n", .{app_path});
    writeFd(1, out.buf.items);
    table.deinit();
    if (o.serve) serveReport(arena, argc, argv, workloads.items, json, &o);
    std.c._exit(0);
}

/// `--serve`: hand this run's report to the report server, with what it
/// needs to run a workload again the same way.
fn serveReport(arena: std.mem.Allocator, argc: usize, argv: [*][*:0]u8, workloads: []const Workload, json: []const u8, o: *const Options) noreturn {
    var flags: std.ArrayList([]const u8) = .empty;
    const own = [_][]const u8{ "--serve", "--no-open", "--agent", "--port=", "--output=", "--target=", "--sizes=", "--max-size=", "--scale=" };
    for (2..argc) |i| {
        const arg = std.mem.span(argv[i]);
        if (!std.mem.startsWith(u8, arg, "-")) continue;
        const skip = for (own) |prefix| {
            if (std.mem.eql(u8, arg, prefix) or (prefix[prefix.len - 1] == '=' and std.mem.startsWith(u8, arg, prefix))) break true;
        } else false;
        if (!skip) flags.append(arena, arg) catch {};
    }
    var list: std.ArrayList(bench_serve.Workload) = .empty;
    for (workloads) |w| {
        var sizes: std.ArrayList(u64) = .empty;
        for (w.cases) |c| if (c.size) |n| sizes.append(arena, n) catch {};
        list.append(arena, .{ .name = w.name, .sized = w.kind == .workload, .sizes = sizes.items }) catch {};
    }
    bench_serve.run(.{
        .executable = session.executable,
        .target = std.fs.path.basename(session.executable),
        .instrumented = session.instrumented,
        .json = json,
        .output = o.output,
        .workloads = list.items,
        .flags = flags.items,
        .port = o.port,
        .open_browser = o.open_browser,
    });
}

const print = profile_command.print;
