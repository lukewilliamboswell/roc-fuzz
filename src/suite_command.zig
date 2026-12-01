//! Runs a suite serially and owns the only write connection to its database.
const std = @import("std");
const db = @import("report_db.zig");
const ingest = @import("suite_ingest.zig");
const wire = @import("suite_wire.zig");
const profile = @import("perf/profile_command.zig");
const serve = @import("perf/serve.zig");
const builtin = @import("builtin");
const counters = @import("perf/counters.zig");
const environment = @import("suite_environment.zig");
const quality = @import("quality_runner.zig");
const agent = @import("perf/agent.zig");

const Allocator = std.mem.Allocator;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn sysconf(name: c_int) c_long;
extern "c" fn fileno(file: *std.c.FILE) c_int;

pub const Kind = enum {
    solve,
    model_explore,
    model_mutants,
    fuzz,
    fuzz_mutants,
    profile,
    bench_workload,
    bench_scenario,

    fn filterName(self: Kind) []const u8 {
        return switch (self) {
            .model_explore, .model_mutants => "model",
            .fuzz, .fuzz_mutants => "fuzz",
            .bench_workload, .bench_scenario => "bench",
            else => @tagName(self),
        };
    }
};

pub const Host = struct {
    count: *const fn () u64,
    name: *const fn (Allocator, u64) []const u8,
    kind: *const fn (u64) Kind,
    instrumented: bool,
    mutant_count: ?*const fn (u64) u64 = null,
    mutant_name: ?*const fn (Allocator, u64, u64) []const u8 = null,
    mutant_seconds: ?*const fn (u64) u64 = null,
    paired_target: ?*const fn (Allocator, u64) []const u8 = null,
};

const Probe = struct { seq: i64, sizes: ?[]const u8 = null, witnesses: []const i64 = &.{} };

const Options = struct {
    probe: ?Probe = null,
    path: ?[:0]const u8 = null,
    name: ?[]const u8 = null,
    only: ?[]const u8 = null,
    seconds: [:0]const u8 = "60",
    fuzz_options: [24][]const u8 = undefined,
    fuzz_option_count: usize = 0,
    source_dirs: [16][]const u8 = undefined,
    source_count: usize = 0,
    sentinel: bool = false,
    shrink_findings: bool = false,
    timeout: ?u64 = null,
    serve_options: ?serve.Options = null,
    help: bool = false,
};

const Status = enum {
    verified,
    passed_bounded,
    improved,
    inconclusive,
    finding,
    @"error",

    fn exitCode(status: Status) u8 {
        return switch (status) {
            .verified, .passed_bounded, .improved => 0,
            .inconclusive, .finding => 1,
            .@"error" => 2,
        };
    }
};

const Member = struct { id: i64, host_index: u64 = 0, name: []const u8, kind: Kind };
var interrupted = false;

fn interrupt(_: std.c.SIG) callconv(.c) void {
    @atomicStore(bool, &interrupted, true, .release);
}

fn wasInterrupted() bool {
    return @atomicLoad(bool, &interrupted, .acquire);
}

fn installInterrupt() void {
    var action: std.c.Sigaction = .{ .handler = .{ .handler = &interrupt }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&action.mask);
    _ = std.c.sigaction(.INT, &action, null);
    _ = std.c.sigaction(.TERM, &action, null);
}

fn elapsed(started: u64) u64 {
    return (profile.nowNs() - started) / std.time.ns_per_ms;
}

pub fn pageSize() ?u64 {
    const page = sysconf(if (builtin.os.tag == .macos) 29 else 30);
    return if (page > 0) @intCast(page) else null;
}

fn optionValue(arg: [:0]const u8, prefix: []const u8) ?[:0]const u8 {
    return if (std.mem.startsWith(u8, arg, prefix)) arg[prefix.len..] else null;
}

fn parse(argc: usize, argv: [*][*:0]u8) !Options {
    var result: Options = .{};
    var want_serve = false;
    var server: serve.Options = .{};
    for (2..argc) |i| {
        const arg = std.mem.span(argv[i]);
        if (optionValue(arg, "--db=")) |value| {
            if (value.len == 0) return error.EmptyDatabasePath;
            result.path = value;
        } else if (optionValue(arg, "--target=")) |value| {
            if (value.len == 0 or result.name != null) return error.InvalidTarget;
            result.name = value;
        } else if (optionValue(arg, "--only=")) |value| {
            var filters = std.mem.splitScalar(u8, value, ',');
            while (filters.next()) |filter| {
                for (std.enums.values(Kind)) |kind| {
                    if (std.mem.eql(u8, filter, kind.filterName())) break;
                } else return error.InvalidDiscipline;
            }
            result.only = value;
        } else if (optionValue(arg, "--time=")) |value| {
            if (try std.fmt.parseInt(u32, value, 10) == 0) return error.UnboundedSuite;
            result.seconds = value;
        } else if (optionValue(arg, "--timeout=")) |value| {
            const seconds = try std.fmt.parseInt(u32, value, 10);
            if (seconds == 0) return error.UnboundedSuite;
            result.timeout = @as(u64, seconds) * 1000;
        } else if (optionValue(arg, "--source-dir=")) |value| {
            if (value.len == 0 or result.source_count == result.source_dirs.len) return error.InvalidSourceDirectory;
            result.source_dirs[result.source_count] = arg;
            result.source_count += 1;
        } else if (optionValue(arg, "--port=")) |value| {
            server.port = try std.fmt.parseInt(u16, value, 10);
        } else if (std.mem.eql(u8, arg, "--no-open")) {
            server.open_browser = false;
        } else if (std.mem.eql(u8, arg, "--shrink-findings")) {
            result.shrink_findings = true;
        } else if (std.mem.eql(u8, arg, "--sentinel")) {
            result.sentinel = true;
        } else if (std.mem.eql(u8, arg, "--serve")) {
            want_serve = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            result.help = true;
        } else if (isFuzzOption(arg)) {
            if (result.fuzz_option_count >= result.fuzz_options.len) return error.TooManyFuzzOptions;
            result.fuzz_options[result.fuzz_option_count] = arg;
            result.fuzz_option_count += 1;
        } else return error.UnknownSuiteOption;
    }
    if (want_serve) result.serve_options = server else if (server.port != null or !server.open_browser) return error.ExpectedServe;
    return result;
}

fn isFuzzOption(arg: []const u8) bool {
    for ([_][]const u8{ "--maximize=", "--max-growth=", "--max-", "--per-byte-floor=", "--cost-feedback=", "--runs=", "--seed=", "--memory-limit=" }) |prefix| {
        if (std.mem.startsWith(u8, arg, prefix)) return true;
    }
    return std.mem.eql(u8, arg, "--per-byte") or std.mem.eql(u8, arg, "--allow-unreached-goals");
}

pub fn run(argc: usize, argv: [*][*:0]u8, host: Host) noreturn {
    const exe = if (argc > 0) std.mem.span(argv[0]) else "TARGET";
    const options = parse(argc, argv) catch |err| failCmd("suite", exe, err);
    if (options.help) {
        profile.print(
            \\TARGET suite [--db=PATH] [--only=solve,model,fuzz,profile,bench] [--target=NAME]
            \\             [--time=SECONDS] [--timeout=SECONDS] [--serve [--port=N] [--no-open]] [--agent]
            \\
            \\Run targets in series and save evidence to a new SQLite database.
            \\--time sets the fuzz campaign duration (default 60 seconds).
            \\--timeout sets the total deadline per target.
            \\--source-dir=DIR adds a source lookup root for profiles and benchmarks.
            \\--sentinel remeasures the smallest benchmark case at the end of its sweep.
            \\--shrink-findings requests a short minimization of captured fuzz failures.
            \\--agent prints one compact Markdown repair report on stdout (also ROC_STAR_AGENT=1).
            \\
        , .{});
        std.c._exit(0);
    }
    const exit = runSuite(argc, argv, host, options) catch |err| failCmd("suite", exe, err);
    std.c._exit(exit);
}

fn writeAllFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = std.c.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

fn failCmd(cmd: []const u8, exe: []const u8, err: anyerror) noreturn {
    const name = @errorName(err);
    if (agent.enabled) {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var doc = agent.Doc.init(a);
        doc.p("# roc-star {s}: error\n", .{cmd});
        doc.p("verdict: error (exit 2): {s}\n", .{name});
        doc.p("trust: degraded ({s})\n", .{name});
        doc.raw("repair_classes: artifact_or_environment_drift\n");
        doc.section("Findings");
        doc.p("### 1. [artifact_or_environment_drift] {s}: {s}\n", .{ cmd, name });
        doc.p("- diagnosis: command failed before producing a complete report (`{s}`)\n", .{name});
        doc.section("Next commands");
        doc.command("inspect CLI usage", std.fmt.allocPrint(a, "{s} {s} --help", .{ agent.shellWord(a, exe), cmd }) catch cmd);
        doc.emit();
        std.c._exit(2);
    }
    const prefix = if (std.mem.eql(u8, cmd, "report")) "roc-star report: " else if (std.mem.eql(u8, cmd, "serve")) "roc-star serve: " else "roc-star suite: ";
    writeAllFd(2, prefix);
    writeAllFd(2, name);
    writeAllFd(2, "\n");
    std.c._exit(2);
}

fn runSuite(argc: usize, argv: [*][*:0]u8, host: Host, options: Options) !u8 {
    const gpa = std.heap.c_allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = profile.io();
    const started = profile.nowNs();
    var epoch: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &epoch) != 0) return error.CannotReadClock;
    const path = options.path orelse try std.fmt.allocPrintSentinel(a, "roc-star-{d}-{d}.sqlite", .{ epoch.sec, std.c.getpid() }, 0);
    const exe = std.process.executablePathAlloc(io, a) catch std.mem.span(argv[0]);
    if (host.count() == 0 or host.count() > 4096) return error.InvalidTargetInventory;
    var members: std.ArrayList(Member) = .empty;
    const names = try a.alloc([]const u8, @intCast(host.count()));
    const kinds = try a.alloc(Kind, names.len);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (names, kinds, 0..) |*name, *kind, i| {
        name.* = host.name(a, @intCast(i));
        kind.* = host.kind(@intCast(i));
        if (name.len == 0 or name.len > 1024) return error.InvalidTargetName;
        const entry = try seen.getOrPut(a, name.*);
        if (entry.found_existing) return error.DuplicateTargetName;
    }
    for (std.enums.values(Kind)) |kind| {
        if (options.only) |filter| {
            var words = std.mem.splitScalar(u8, filter, ',');
            while (words.next()) |word| {
                if (std.mem.eql(u8, word, kind.filterName())) break;
            } else continue;
        }
        for (names, kinds, 0..) |name, actual, host_index| {
            if (actual != (if (kind == .profile) Kind.fuzz else kind)) continue;
            if (options.name) |wanted| if (!std.mem.eql(u8, wanted, name)) continue;
            try members.append(a, .{ .id = @intCast(members.items.len + 1), .host_index = @intCast(host_index), .kind = kind, .name = name });
        }
    }
    if (members.items.len == 0) return error.NoMatchingTargets;
    var scratch_template = "/tmp/roc-star-suite-XXXXXX".*;
    const scratch = std.mem.span(mkdtemp(&scratch_template) orelse return error.CannotCreateSuiteScratch);
    defer std.Io.Dir.cwd().deleteTree(io, scratch) catch {};

    var database = try db.Database.create(path);
    var db_open = true;
    defer if (db_open) database.close();
    var command: std.ArrayList(u8) = .empty;
    for (0..argc) |i| {
        if (i != 0) try command.append(a, ' ');
        try command.appendSlice(a, std.mem.span(argv[i]));
    }
    profile.calibrateCounters();
    const linux_counter = builtin.os.tag == .linux and counters.available;
    const mac_counter = builtin.os.tag == .macos and counters.available;
    try database.run(
        \\UPDATE run_meta SET started_at_utc=strftime('%Y-%m-%dT%H:%M:%fZ','now'), status='running',
        \\command=?1, executable=?2, os=?3, arch=?4, abi=?5, instrumented=?6, page_size=?7,
        \\headline_metric=?8, counter_backend=?9, counter_scope=?10, counter_verified=?11,
        \\counter_overhead_insns=?12, clock_source=?13, clock_tick_ns=?14, realloc_always_copies=1
        \\WHERE id=1
    , .{
        command.items,                              exe,                                                        @tagName(builtin.os.tag),                                                                 @tagName(builtin.cpu.arch),                                                               @tagName(builtin.abi),
        @as(i64, @intFromBool(host.instrumented)),  if (pageSize()) |page| @as(?i64, @intCast(page)) else null, if (counters.available) "instructions" else "ns",                                         if (linux_counter) "perf_event_open" else if (mac_counter) "proc_pid_rusage" else "none", if (linux_counter) "thread_user_only" else if (mac_counter) "process_user_kernel" else "none",
        @as(i64, @intFromBool(counters.available)), @as(i64, @intCast(counters.overhead.instructions)),         if (builtin.os.tag == .macos) "mach_absolute_time" else "clock_gettime(CLOCK_MONOTONIC)", profile.clockTickNs(),
    });
    try environment.save(a, io, database);
    if (!counters.available) {
        try database.run("INSERT INTO notes(severity,code,message) VALUES ('caveat','no_pmu','Hardware counters were unavailable. Timing uses the monotonic wall clock.')", .{});
    } else if (mac_counter) {
        try database.run("INSERT INTO notes(severity,code,message) VALUES ('caveat','macos_pmu_kernel_scope','The retired-instruction count covers the whole process, including kernel page faults.')", .{});
    }
    try database.exec("BEGIN");
    for (members.items) |member| {
        try database.run("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (?1,?1,?2,?3,'pending')", .{ member.id, member.name, @tagName(member.kind) });
    }
    try database.exec("COMMIT");

    installInterrupt();
    var server: ?std.process.Child = null;
    defer if (server) |*child| child.kill(io);
    if (options.serve_options) |server_options| {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ exe, "__suite_live", path });
        if (server_options.port) |port| try args.append(a, try std.fmt.allocPrint(a, "--port={d}", .{port}));
        if (!server_options.open_browser) try args.append(a, "--no-open");
        server = try std.process.spawn(io, .{ .argv = args.items, .stdin = .ignore, .pgid = 0 });
    }

    var exit: u8 = 0;
    for (members.items) |member| {
        if (wasInterrupted()) break;
        const target_start = profile.nowNs();
        try database.run("UPDATE targets SET status='running',started_ms=?1 WHERE target_id=?2", .{ elapsed(started), member.id });
        if (!agent.enabled) profile.print("suite [{d}/{d}] {s} {s}\n", .{ member.id, members.items.len, member.kind.filterName(), member.name });
        const result = runMember(a, exe, scratch, member, &database, options, target_start, host) catch |err|
            Result{ .status = .@"error", .summary = @errorName(err) };
        try database.run(
            "UPDATE targets SET status=?1,duration_ms=?2,summary_line=coalesce(?3,summary_line,?1),trust_level=coalesce(trust_level,?4) WHERE target_id=?5",
            .{ @tagName(result.status), elapsed(target_start), result.summary, if (result.status == .@"error") "degraded" else if (result.status == .passed_bounded) "caveat" else "full", member.id },
        );
        exit = @max(exit, result.status.exitCode());
    }
    if (wasInterrupted()) exit = 130;
    try database.run("UPDATE run_meta SET status=?1,finished_at_utc=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=1", .{
        if (exit == 0) "completed" else if (exit == 130) "interrupted" else if (exit == 2) "error" else "findings",
    });
    try finishDatabase(database);
    database.close();
    db_open = false;
    if (agent.enabled) {
        var ro = try db.Database.openReadOnly(path);
        defer ro.close();
        const report_doc = try renderSuiteReport(a, ro, path, exe, .{ .command = "suite", .format = .md, .target = options.name });
        writeAllFd(1, report_doc);
    } else {
        profile.print("Suite report: {s}\n", .{path});
    }
    if (server) |*child| {
        while (!wasInterrupted()) {
            var status: c_int = 0;
            const waited = std.c.waitpid(child.id.?, &status, std.c.W.NOHANG);
            if (waited > 0) {
                child.id = null;
                if (exit == 0 and status != 0) exit = 2;
                break;
            }
            if (waited < 0 and std.posix.errno(waited) != .INTR) return error.CannotWaitForReportServer;
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 100 * std.time.ns_per_ms }, null);
        }
    }
    return exit;
}

fn finishDatabase(database: db.Database) !void {
    const started = profile.nowNs();
    while (true) {
        database.finish() catch |err| {
            if (err != error.DatabaseBusy or elapsed(started) >= 5000) return err;
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 20 * std.time.ns_per_ms }, null);
            continue;
        };
        return;
    }
}

const Result = struct { status: Status, summary: ?[]const u8 = null };

const StreamStats = struct {
    status_bits: c_int = 0,
    stopped: ?[]const u8 = null,
    truncated_frame: bool = false,
    diagnostic: ?[]const u8 = null,
    duration_ms: u64 = 0,
    record_error: ?[]const u8 = null,
};

fn spawnStreamWorker(
    a: Allocator,
    io: std.Io,
    argv: []const []const u8,
    log_path: [:0]const u8,
    started: u64,
    deadline_ms: ?u64,
    pgid_isolated: bool,
    ctx: anytype,
    comptime on_frame: fn (@TypeOf(ctx), wire.Tag, []const u8) anyerror!void,
) !StreamStats {
    const start_ns = profile.nowNs();
    const log_file = std.c.fopen(log_path.ptr, "w+b") orelse return error.CannotCreateSuiteWorkerLog;
    defer _ = std.c.fclose(log_file);
    const log_fd = fileno(log_file);
    const log_output: std.Io.File = .{ .handle = log_fd, .flags = .{ .nonblocking = false } };
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .{ .file = log_output },
        .pgid = if (pgid_isolated) 0 else null,
    });
    const group = if (pgid_isolated) -child.id.? else child.id.?;
    defer {
        _ = std.c.kill(group, .KILL);
        if (child.stdout) |file| {
            file.close(io);
            child.stdout = null;
        }
        child.kill(io);
    }
    var pending: std.ArrayList(u8) = .empty;
    const gpa = std.heap.c_allocator;
    defer pending.deinit(gpa);
    const stream = child.stdout.?.handle;
    var pipe_open = true;
    var status_bits: c_int = 0;
    var stopped: ?[]const u8 = null;
    var record_error: ?[]const u8 = null;
    var chunk: [64 * 1024]u8 = undefined;

    while (pipe_open or child.id != null) {
        if (child.id) |pid| {
            const waited = std.c.waitpid(pid, &status_bits, std.c.W.NOHANG);
            if (waited == pid) {
                child.id = null;
                _ = std.c.kill(group, .KILL);
            } else if (waited < 0 and std.posix.errno(waited) != .INTR) return error.CannotWaitForSuiteWorker;
        }
        if (child.id != null and stopped == null) {
            if (wasInterrupted()) {
                stopped = "Interrupted during execution";
            } else if (deadline_ms) |timeout| {
                if (elapsed(started) >= timeout) stopped = "Target exceeded its suite deadline";
            }
            if (stopped != null) _ = std.c.kill(group, .KILL);
        }
        var pfd: [1]std.c.pollfd = .{.{ .fd = if (pipe_open) stream else -1, .events = std.c.POLL.IN, .revents = 0 }};
        if (!pipe_open and child.id == null) break;
        const ready = std.c.poll(&pfd, 1, 100);
        if (ready < 0) {
            if (std.posix.errno(ready) == .INTR) continue;
            return error.CannotPollTelemetry;
        }
        if (ready == 0) continue;
        const n = std.c.read(stream, &chunk, chunk.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n < 0) return error.CannotReadTelemetry;
        if (n == 0) {
            pipe_open = false;
            continue;
        }
        try pending.appendSlice(gpa, chunk[0..@intCast(n)]);
        var consumed: usize = 0;
        while (pending.items.len - consumed >= wire.header_size) {
            const header = pending.items[consumed..][0..wire.header_size];
            const tag = std.enums.fromInt(wire.Tag, std.mem.readInt(u32, header[0..4], .little)) orelse return error.InvalidTelemetryTag;
            const length = std.mem.readInt(u32, header[4..8], .little);
            if (length > wire.max_payload) return error.TelemetryTooLarge;
            const end = consumed + wire.header_size + length;
            if (end > pending.items.len) break;
            on_frame(ctx, tag, pending.items[consumed + wire.header_size .. end]) catch |err| {
                record_error = try std.fmt.allocPrint(a, "Could not record {s}: {s}", .{ @tagName(tag), @errorName(err) });
                stopped = record_error;
                _ = std.c.kill(group, .KILL);
                break;
            };
            consumed = end;
        }
        if (consumed != 0) {
            std.mem.copyForwards(u8, pending.items[0..], pending.items[consumed..]);
            pending.items.len -= consumed;
        }
        if (record_error != null) break;
    }
    const bits: u32 = @bitCast(status_bits);
    const diagnostic = if (stopped == null and std.c.W.IFEXITED(bits) and std.c.W.EXITSTATUS(bits) == 0) null else workerDiagnostic(a, io, log_path, log_fd);
    return .{
        .status_bits = status_bits,
        .stopped = stopped,
        .truncated_frame = pending.items.len != 0,
        .diagnostic = diagnostic,
        .duration_ms = elapsed(start_ns),
        .record_error = record_error,
    };
}

const IngestSink = struct {
    a: Allocator,
    database: *db.Database,
    target_id: i64,
    state: ingest.State,
    saw_model_runs: bool = false,

    fn onFrame(self: *IngestSink, tag: wire.Tag, payload: []const u8) !void {
        if (tag == .model_runs) self.saw_model_runs = true;
        try self.state.record(self.database, self.target_id, tag, payload);
    }
};

fn synthesizeModelCrash(a: Allocator, database: *db.Database, state: *ingest.State, target_id: i64, health: *const quality.Health) !?[]const u8 {
    if (health.breadcrumb_length < 21 or health.breadcrumb_sequence % 2 != 0) return null;
    const count: usize = @intCast(@min(health.breadcrumb_length, health.breadcrumb.len));
    const snap = quality.parseModelSnapshot(health.breadcrumb[0..count]) orelse return null;

    const run_json = try std.json.Stringify.valueAlloc(a, .{
        .mode = "bfs_search",
        .verdict = "Crashed",
        .extent = "Counterexample",
        .max_depth_reached = snap.depth,
    }, .{});
    try state.record(database, target_id, .model_runs, run_json);

    var events: std.ArrayList([]const u8) = .empty;
    var ev_it = std.mem.splitScalar(u8, snap.trace, '\n');
    while (ev_it.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len > 0) try events.append(a, trimmed);
    }

    const rule_label = try std.fmt.allocPrint(a, "crash ({s})", .{snap.phaseName()});
    const state_json = if (snap.state.len > 0) try std.json.Stringify.valueAlloc(a, snap.state, .{}) else "\"<init>\"";
    const crashed_json = "\"<crashed>\"";
    const init_json = "\"<init>\"";
    const mid_json = "\"...\"";

    const StepPayload = struct {
        trace_id: i64 = 1,
        trace_purpose: []const u8 = "crash_trace",
        rule_name: []const u8,
        step_idx: usize,
        event_name: ?[]const u8,
        state_before_json: []const u8,
        state_after_json: []const u8,
        diff_json: []const u8 = "{}",
        enabled_events_json: []const u8 = "[]",
        disabled_events_json: []const u8 = "[]",
        rules_triggered_json: []const u8 = "[]",
    };

    const emitStep = struct {
        fn call(alloc: Allocator, db_ptr: *db.Database, st: *ingest.State, tid: i64, row: StepPayload) !void {
            const payload = try std.json.Stringify.valueAlloc(alloc, row, .{});
            try st.record(db_ptr, tid, .model_trace_steps, payload);
        }
    }.call;

    if (events.items.len == 0 and snap.event.len == 0) {
        try emitStep(a, database, state, target_id, .{
            .rule_name = rule_label,
            .step_idx = 0,
            .event_name = null,
            .state_before_json = if (snap.state.len > 0) state_json else init_json,
            .state_after_json = crashed_json,
        });
    } else if (events.items.len == 0) {
        try emitStep(a, database, state, target_id, .{
            .rule_name = rule_label,
            .step_idx = 0,
            .event_name = null,
            .state_before_json = if (snap.state.len > 0) state_json else init_json,
            .state_after_json = if (snap.state.len > 0) state_json else init_json,
        });
        try emitStep(a, database, state, target_id, .{
            .rule_name = rule_label,
            .step_idx = 1,
            .event_name = snap.event,
            .state_before_json = if (snap.state.len > 0) state_json else init_json,
            .state_after_json = crashed_json,
        });
    } else {
        try emitStep(a, database, state, target_id, .{
            .rule_name = rule_label,
            .step_idx = 0,
            .event_name = null,
            .state_before_json = init_json,
            .state_after_json = mid_json,
        });
        for (events.items, 1..) |ev, step_idx| {
            const is_last_prefix = step_idx == events.items.len;
            const after_s = if (is_last_prefix and snap.event.len == 0)
                crashed_json
            else if (is_last_prefix and snap.state.len > 0)
                state_json
            else
                mid_json;
            const before_s = if (is_last_prefix and snap.event.len == 0 and snap.state.len > 0) state_json else mid_json;
            try emitStep(a, database, state, target_id, .{
                .rule_name = rule_label,
                .step_idx = step_idx,
                .event_name = ev,
                .state_before_json = before_s,
                .state_after_json = after_s,
            });
        }
        if (snap.event.len > 0) {
            try emitStep(a, database, state, target_id, .{
                .rule_name = rule_label,
                .step_idx = events.items.len + 1,
                .event_name = snap.event,
                .state_before_json = if (snap.state.len > 0) state_json else mid_json,
                .state_after_json = crashed_json,
            });
        }
    }

    const summary = if (snap.event.len > 0)
        try std.fmt.allocPrint(a, "Crashed during {s} at depth {d} on {s}", .{ snap.phaseName(), snap.depth, snap.event })
    else
        try std.fmt.allocPrint(a, "Crashed during {s} at depth {d}", .{ snap.phaseName(), snap.depth });

    const note_json = try std.json.Stringify.valueAlloc(a, .{
        .severity = "error",
        .code = "model_crash_recovered",
        .trust_level = "full",
        .message = summary,
        .details = .{
            .phase = snap.phaseName(),
            .depth = snap.depth,
            .state = snap.state,
            .event = snap.event,
        },
    }, .{});
    try state.record(database, target_id, .worker_note, note_json);
    return summary;
}

const TraceStepSummary = struct {
    trace_id: i64,
    step_idx: i64,
    event_name: ?[]const u8 = null,
};

const MutantCapture = struct {
    a: Allocator,
    verdict: ?u8 = null,
    model_verdict: ?[]const u8 = null,
    model_extent: ?[]const u8 = null,
    model_states: ?i64 = null,
    model_steps: ?i64 = null,
    model_depth: ?i64 = null,
    blamed_rules: std.ArrayList([]const u8) = .empty,
    blamed_trace_id: ?i64 = null,
    trace_steps: std.ArrayList(TraceStepSummary) = .empty,

    fuzz_outcome: ?[]const u8 = null,
    fuzz_finding_kind: ?[]const u8 = null,
    fuzz_error_message: ?[]const u8 = null,
    fuzz_primary_rule: ?[]const u8 = null,
    fuzz_witness_sha: ?[]const u8 = null,
    fuzz_attempted: ?i64 = null,
    witnesses: std.StringHashMapUnmanaged([]const u8) = .empty,
    shown_texts: std.StringHashMapUnmanaged([]const u8) = .empty,
    last_error_note: ?[]const u8 = null,

    fn jsonStr(val: std.json.Value, key: []const u8) ?[]const u8 {
        if (val != .object) return null;
        const field = val.object.get(key) orelse return null;
        return if (field == .string) field.string else null;
    }

    fn jsonInt(val: std.json.Value, key: []const u8) ?i64 {
        if (val != .object) return null;
        const field = val.object.get(key) orelse return null;
        return switch (field) {
            .integer => field.integer,
            .number_string, .string => |t| std.fmt.parseInt(i64, t, 10) catch null,
            .bool => @intFromBool(field.bool),
            else => null,
        };
    }

    fn onFrame(self: *MutantCapture, tag: wire.Tag, payload: []const u8) !void {
        switch (tag) {
            .fuzz_witness => {
                const raw = try self.a.dupe(u8, payload);
                const hex = try self.a.dupe(u8, &std.fmt.bytesToHex(&hash(raw), .lower));
                try self.witnesses.put(self.a, hex, raw);
                return;
            },
            .profile_witness => return,
            else => {},
        }
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, self.a, payload, .{ .allocate = .alloc_always, .max_value_len = payload.len, .parse_numbers = false });
        switch (tag) {
            .verdict => {
                const v = switch (parsed) {
                    .integer => parsed.integer,
                    .number_string, .string => |t| try std.fmt.parseInt(i64, t, 10),
                    else => return error.BadVerdict,
                };
                self.verdict = std.math.cast(u8, v) orelse return error.BadVerdict;
            },
            .model_runs => {
                self.model_verdict = jsonStr(parsed, "verdict");
                self.model_extent = jsonStr(parsed, "extent");
                self.model_states = jsonInt(parsed, "total_states");
                self.model_steps = jsonInt(parsed, "total_steps");
                self.model_depth = jsonInt(parsed, "max_depth_reached");
            },
            .model_rules => {
                const name = jsonStr(parsed, "name") orelse return;
                const blamed = (jsonInt(parsed, "blamed") orelse 0) != 0;
                const verdict = jsonStr(parsed, "verdict") orelse "";
                if (blamed or std.mem.eql(u8, verdict, "violated") or std.mem.eql(u8, verdict, "unfulfilled") or std.mem.eql(u8, verdict, "unreached") or std.mem.eql(u8, verdict, "failed")) {
                    try self.blamed_rules.append(self.a, name);
                    if (self.blamed_trace_id == null) self.blamed_trace_id = jsonInt(parsed, "shortest_trace_id");
                }
            },
            .model_trace_steps => {
                const tid = jsonInt(parsed, "trace_id") orelse return;
                const step = jsonInt(parsed, "step_idx") orelse return;
                try self.trace_steps.append(self.a, .{
                    .trace_id = tid,
                    .step_idx = step,
                    .event_name = jsonStr(parsed, "event_name"),
                });
            },
            .fuzz_tick => {
                self.fuzz_attempted = jsonInt(parsed, "attempted") orelse self.fuzz_attempted;
            },
            .fuzz_witness_text => {
                const sha = jsonStr(parsed, "sha256") orelse return;
                const txt = jsonStr(parsed, "shown_text") orelse return;
                try self.shown_texts.put(self.a, sha, txt);
            },
            .fuzz_report => {
                self.fuzz_outcome = jsonStr(parsed, "outcome");
                self.fuzz_error_message = jsonStr(parsed, "error_message");
                if (parsed == .object) {
                    if (parsed.object.get("exploration")) |exp| {
                        self.fuzz_attempted = jsonInt(exp, "attempted") orelse self.fuzz_attempted;
                        if (jsonStr(exp, "finding_kind")) |fk| {
                            self.fuzz_finding_kind = fk;
                            self.fuzz_witness_sha = jsonStr(exp, "original_input_sha256");
                        }
                    }
                    if (parsed.object.get("examples")) |ex_arr| if (ex_arr == .array) {
                        for (ex_arr.array.items) |ex| {
                            const out = jsonStr(ex, "outcome") orelse "passed";
                            if (!std.mem.eql(u8, out, "passed")) {
                                self.fuzz_finding_kind = self.fuzz_finding_kind orelse jsonStr(ex, "finding_kind") orelse out;
                                self.fuzz_primary_rule = self.fuzz_primary_rule orelse jsonStr(ex, "name");
                                self.fuzz_witness_sha = self.fuzz_witness_sha orelse jsonStr(ex, "input_sha256");
                                break;
                            }
                        }
                    };
                }
            },
            .worker_note => {
                const sev = jsonStr(parsed, "severity") orelse "info";
                if (std.mem.eql(u8, sev, "error") or std.mem.eql(u8, sev, "warning")) {
                    self.last_error_note = jsonStr(parsed, "message");
                }
            },
            else => {},
        }
    }

    fn formatTraceText(self: *const MutantCapture, trace_id_opt: ?i64) !struct { len: ?i64, text: ?[]const u8 } {
        const wanted = trace_id_opt orelse if (self.trace_steps.items.len > 0) self.trace_steps.items[0].trace_id else return .{ .len = null, .text = null };
        var events: std.ArrayList([]const u8) = .empty;
        var max_step: i64 = 0;
        var any = false;
        for (self.trace_steps.items) |step| {
            if (step.trace_id != wanted) continue;
            any = true;
            if (step.step_idx > max_step) max_step = step.step_idx;
            if (step.step_idx > 0) if (step.event_name) |ev| try events.append(self.a, ev);
        }
        if (!any) return .{ .len = null, .text = null };
        if (events.items.len == 0) return .{ .len = max_step, .text = null };
        return .{
            .len = max_step,
            .text = try std.fmt.allocPrint(self.a, "[{s}]", .{try std.mem.join(self.a, ", ", events.items)}),
        };
    }
};

const MutantRow = struct {
    slot: u64,
    name: []const u8,
    outcome: []const u8,
    kill_kind: ?[]const u8 = null,
    primary_rule: ?[]const u8 = null,
    blamed_rules_json: ?[]const u8 = null,
    trace_len: ?i64 = null,
    states_visited: ?i64 = null,
    steps_checked: ?i64 = null,
    duration_ms: u64 = 0,
    phase: ?[]const u8 = null,
    witness_bytes: ?[]const u8 = null,
    witness_sha256: ?[]const u8 = null,
    witness_text: ?[]const u8 = null,
    error_message: ?[]const u8 = null,
};

fn isCrashStats(stats: StreamStats) bool {
    const bits: u32 = @bitCast(stats.status_bits);
    if (std.c.W.IFSIGNALED(bits)) return true;
    if (stats.diagnostic) |diag| {
        if (std.mem.startsWith(u8, diag, "[roc crashed]") or std.mem.startsWith(u8, diag, "[roc expect failed]")) return true;
    }
    return false;
}

fn collectMutantSeeds(a: Allocator, io: std.Io, scratch: []const u8, baseline_dir: []const u8, paired_name: []const u8) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var seen: std.AutoHashMapUnmanaged([32]u8, void) = .empty;
    const dirs = [_]?[]const u8{
        baseline_dir,
        if (paired_name.len > 0) try std.fmt.allocPrint(a, "{s}/corpus-{s}", .{ scratch, std.fmt.bytesToHex(&hash(paired_name), .lower) }) else null,
    };
    for (dirs, 0..) |dir_opt, dir_idx| {
        const dir_path = dir_opt orelse continue;
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (dir_idx == 0 and (!std.mem.startsWith(u8, entry.name, "example-") or !std.mem.endsWith(u8, entry.name, ".bin"))) continue;
            const full = try std.fs.path.join(a, &.{ dir_path, entry.name });
            const raw = std.Io.Dir.cwd().readFileAlloc(io, full, std.heap.c_allocator, .limited(quality.max_input_len)) catch continue;
            defer std.heap.c_allocator.free(raw);
            const entry_seen = try seen.getOrPut(a, hash(raw));
            if (entry_seen.found_existing) continue;
            try paths.append(a, full);
        }
    }
    return paths.items;
}

fn runModelMutants(
    a: Allocator,
    io: std.Io,
    exe: []const u8,
    scratch: []const u8,
    member: Member,
    database: *db.Database,
    options: Options,
    started: u64,
    host: Host,
) !Result {
    const count_fn = host.mutant_count orelse return .{ .status = .@"error", .summary = "Host does not provide mutant count" };
    const name_fn = host.mutant_name orelse return .{ .status = .@"error", .summary = "Host does not provide mutant names" };
    const mutant_count = count_fn(member.host_index);
    const paired_name = if (host.paired_target) |pf| pf(a, member.host_index) else "";
    const selector = try std.fmt.allocPrint(a, "--target={s}", .{member.name});

    var state: ingest.State = .{};
    defer state.deinit();

    // Step 1: baseline slot 0 must pass cleanly before auditing mutants.
    const base_health_path = try std.fmt.allocPrint(a, "{s}/mutant-{d}-0.shared", .{ scratch, member.id });
    const base_mapping = try quality.createHealth(a, base_health_path);
    defer base_mapping.unmap();
    var base_cap = MutantCapture{ .a = a };
    const base_log = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-0.log", .{ scratch, member.id }, 0);
    const base_argv = [_][]const u8{ exe, "__suite_worker", "__suite_verify", selector, "--mutant=0", try std.fmt.allocPrint(a, "--health={s}", .{base_health_path}) };
    const base_stats = try spawnStreamWorker(a, io, &base_argv, base_log, started, options.timeout, true, &base_cap, MutantCapture.onFrame);
    const base_bits: u32 = @bitCast(base_stats.status_bits);
    const base_ok = base_stats.stopped == null and !base_stats.truncated_frame and !std.c.W.IFSIGNALED(base_bits) and
        std.c.W.IFEXITED(base_bits) and (base_cap.verdict == 0 or base_cap.verdict == 4);
    const base_status_str = base_cap.model_verdict orelse base_stats.stopped orelse base_stats.diagnostic orelse if (base_ok) "Holds" else "Failed";

    if (!base_ok) {
        const sum_json = try std.json.Stringify.valueAlloc(a, .{
            .mode = "model_mutants",
            .baseline_ok = false,
            .baseline_status = base_status_str,
            .baseline_duration_ms = base_stats.duration_ms,
            .total_mutants = mutant_count,
            .killed_mutants = @as(u64, 0),
            .survived_mutants = @as(u64, 0),
            .crashed_mutants = @as(u64, 0),
            .errored_mutants = @as(u64, 0),
            .mutation_score_pct = @as(?f64, null),
            .seconds_per_mutant = @as(?u64, null),
            .paired_target_name = paired_name,
        }, .{});
        try state.record(database, member.id, .mutant_summary, sum_json);
        return .{ .status = .@"error", .summary = try std.fmt.allocPrint(a, "Baseline failed ({s}); aborted {d} mutants", .{ base_status_str, mutant_count }) };
    }

    var rows: std.ArrayList(MutantRow) = .empty;
    var killed: u64 = 0;
    var survived: u64 = 0;
    var crashed: u64 = 0;
    var errored: u64 = 0;
    var inconclusive: u64 = 0;
    var first_survivor: ?[]const u8 = null;

    var slot: u64 = 1;
    while (slot <= mutant_count) : (slot += 1) {
        if (wasInterrupted()) return .{ .status = .@"error", .summary = "Interrupted during mutant verification" };
        if (options.timeout) |timeout| if (elapsed(started) >= timeout) return .{ .status = .@"error", .summary = "Mutant suite exceeded deadline" };
        const mname = name_fn(a, member.host_index, slot);
        const hpath = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}.shared", .{ scratch, member.id, slot });
        const mapping = try quality.createHealth(a, hpath);
        defer mapping.unmap();
        var cap = MutantCapture{ .a = a };
        const mlog = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-{d}.log", .{ scratch, member.id, slot }, 0);
        const margv = [_][]const u8{
            exe,
            "__suite_worker",
            "__suite_verify",
            selector,
            try std.fmt.allocPrint(a, "--mutant={d}", .{slot}),
            try std.fmt.allocPrint(a, "--health={s}", .{hpath}),
        };
        const stats = try spawnStreamWorker(a, io, &margv, mlog, started, options.timeout, true, &cap, MutantCapture.onFrame);
        const bits: u32 = @bitCast(stats.status_bits);
        var row: MutantRow = .{ .slot = slot, .name = mname, .outcome = "Error", .duration_ms = stats.duration_ms, .phase = "model" };

        const h = mapping.health;
        const msnp = if (h.breadcrumb_length >= 21 and h.breadcrumb_sequence % 2 == 0)
            quality.parseModelSnapshot(h.breadcrumb[0..@intCast(@min(h.breadcrumb_length, h.breadcrumb.len))])
        else
            null;

        if (isCrashStats(stats) or (cap.model_verdict == null and msnp != null) or std.mem.eql(u8, cap.model_verdict orelse "", "Crashed") or std.mem.eql(u8, cap.model_verdict orelse "", "StepCrashes") or std.mem.eql(u8, cap.model_verdict orelse "", "InductiveCrashes") or std.mem.eql(u8, cap.model_verdict orelse "", "BaseCrashes")) {
            row.outcome = "KilledByCrash";
            row.kill_kind = "Crashed";
            row.error_message = stats.diagnostic;
            if (msnp) |snap| {
                row.trace_len = snap.depth;
                row.witness_text = if (snap.event.len > 0)
                    try std.fmt.allocPrint(a, "{s} (during {s}; state: {s})", .{ snap.trace, snap.event, snap.state })
                else
                    try std.fmt.allocPrint(a, "{s} (during {s})", .{ snap.trace, snap.phaseName() });
            }
            killed += 1;
            crashed += 1;
        } else if (cap.verdict == 2 or (cap.verdict == 1 and std.mem.eql(u8, cap.model_verdict orelse "", "Unreached"))) {
            row.outcome = "Killed";
            row.kill_kind = if (std.mem.eql(u8, cap.model_verdict orelse "", "Unreached")) "GoalUnreached" else cap.model_verdict orelse "Violated";
            row.primary_rule = if (cap.blamed_rules.items.len > 0) cap.blamed_rules.items[0] else null;
            if (cap.blamed_rules.items.len > 0) row.blamed_rules_json = try std.json.Stringify.valueAlloc(a, cap.blamed_rules.items, .{});
            const tr = try cap.formatTraceText(cap.blamed_trace_id);
            row.trace_len = tr.len;
            row.witness_text = tr.text;
            row.states_visited = cap.model_states;
            row.steps_checked = cap.model_steps;
            killed += 1;
        } else if (cap.verdict == 0 or cap.verdict == 4 or (cap.model_verdict != null and std.mem.eql(u8, cap.model_verdict.?, "Holds"))) {
            row.outcome = "Survived";
            row.states_visited = cap.model_states;
            row.steps_checked = cap.model_steps;
            survived += 1;
            if (first_survivor == null) first_survivor = mname;
        } else if (cap.verdict == 1) {
            row.outcome = "Inconclusive";
            row.kill_kind = cap.model_verdict;
            row.states_visited = cap.model_states;
            row.steps_checked = cap.model_steps;
            inconclusive += 1;
        } else {
            row.outcome = "Error";
            row.error_message = stats.stopped orelse stats.diagnostic orelse if (!std.c.W.IFEXITED(bits)) "Mutant worker failed" else "No mutant verdict";
            errored += 1;
        }
        try rows.append(a, row);
    }

    for (rows.items) |row| {
        const res_json = try std.json.Stringify.valueAlloc(a, .{
            .slot = row.slot,
            .name = row.name,
            .outcome = row.outcome,
            .kill_kind = row.kill_kind,
            .primary_rule = row.primary_rule,
            .blamed_rules_json = row.blamed_rules_json,
            .trace_len = row.trace_len,
            .states_visited = row.states_visited,
            .steps_checked = row.steps_checked,
            .duration_ms = row.duration_ms,
            .phase = row.phase,
            .witness_text = row.witness_text,
            .error_message = row.error_message,
        }, .{});
        try state.record(database, member.id, .mutant_result, res_json);
    }

    const score: ?f64 = if (mutant_count == 0) null else @as(f64, @floatFromInt(killed)) * 100.0 / @as(f64, @floatFromInt(mutant_count));
    const sum_json = try std.json.Stringify.valueAlloc(a, .{
        .mode = "model_mutants",
        .baseline_ok = true,
        .baseline_status = base_status_str,
        .baseline_duration_ms = base_stats.duration_ms,
        .total_mutants = mutant_count,
        .killed_mutants = killed,
        .survived_mutants = survived,
        .crashed_mutants = crashed,
        .errored_mutants = errored,
        .mutation_score_pct = score,
        .seconds_per_mutant = @as(?u64, null),
        .paired_target_name = paired_name,
    }, .{});
    try state.record(database, member.id, .mutant_summary, sum_json);

    if (mutant_count == 0) {
        const msg = "Mutant target declared zero mutants.";
        try state.record(database, member.id, .worker_note, try std.json.Stringify.valueAlloc(a, .{ .severity = "caveat", .code = "empty_mutant_inventory", .trust_level = "caveat", .message = msg }, .{}));
        return .{ .status = .inconclusive, .summary = msg };
    }
    if (survived > 0) {
        return .{ .status = .finding, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({d} survived, first {s})", .{ killed, mutant_count, survived, first_survivor.? }) };
    }
    if (errored > 0) {
        return .{ .status = .@"error", .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({d} errored)", .{ killed, mutant_count, errored }) };
    }
    if (inconclusive > 0) {
        return .{ .status = .inconclusive, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({d} inconclusive)", .{ killed, mutant_count, inconclusive }) };
    }
    return .{ .status = .verified, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed (100.0%)", .{ killed, mutant_count }) };
}

fn runFuzzMutants(
    a: Allocator,
    io: std.Io,
    exe: []const u8,
    scratch: []const u8,
    member: Member,
    database: *db.Database,
    options: Options,
    started: u64,
    host: Host,
) !Result {
    const count_fn = host.mutant_count orelse return .{ .status = .@"error", .summary = "Host does not provide mutant count" };
    const name_fn = host.mutant_name orelse return .{ .status = .@"error", .summary = "Host does not provide mutant names" };
    const mutant_count = count_fn(member.host_index);
    const seconds_per_mutant: u64 = if (host.mutant_seconds) |sf| sf(member.host_index) else 5;
    const paired_name = if (host.paired_target) |pf| pf(a, member.host_index) else "";
    const selector = try std.fmt.allocPrint(a, "--target={s}", .{member.name});

    var state: ingest.State = .{};
    defer state.deinit();

    // Step 1: baseline slot 0 check must pass before mutating.
    const base_dir = try std.fmt.allocPrint(a, "{s}/mutant-{d}-0", .{ scratch, member.id });
    const base_no_base = try std.fmt.allocPrint(a, "{s}/mutant-{d}-0-nobase.json", .{ scratch, member.id });
    var base_cap = MutantCapture{ .a = a };
    const base_log = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-0.log", .{ scratch, member.id }, 0);
    const base_argv = [_][]const u8{
        exe,
        "__suite_worker",
        "check",
        selector,
        "--mutant=0",
        try std.fmt.allocPrint(a, "--baseline={s}", .{base_no_base}),
        try std.fmt.allocPrint(a, "--report-dir={s}", .{base_dir}),
    };
    const base_stats = try spawnStreamWorker(a, io, &base_argv, base_log, started, options.timeout, true, &base_cap, MutantCapture.onFrame);
    const base_bits: u32 = @bitCast(base_stats.status_bits);
    const base_ok = base_stats.stopped == null and !base_stats.truncated_frame and !std.c.W.IFSIGNALED(base_bits) and
        std.c.W.IFEXITED(base_bits) and (base_cap.verdict == 0 or base_cap.verdict == 5);
    const base_status_str = base_cap.fuzz_outcome orelse base_stats.stopped orelse base_stats.diagnostic orelse if (base_ok) "passed" else "failed";

    if (!base_ok) {
        const sum_json = try std.json.Stringify.valueAlloc(a, .{
            .mode = "fuzz_mutants",
            .baseline_ok = false,
            .baseline_status = base_status_str,
            .baseline_duration_ms = base_stats.duration_ms,
            .total_mutants = mutant_count,
            .killed_mutants = @as(u64, 0),
            .survived_mutants = @as(u64, 0),
            .crashed_mutants = @as(u64, 0),
            .errored_mutants = @as(u64, 0),
            .mutation_score_pct = @as(?f64, null),
            .seconds_per_mutant = seconds_per_mutant,
            .paired_target_name = paired_name,
        }, .{});
        try state.record(database, member.id, .mutant_summary, sum_json);
        return .{ .status = .@"error", .summary = try std.fmt.allocPrint(a, "Baseline failed ({s}); aborted {d} mutants", .{ base_status_str, mutant_count }) };
    }

    const seeds = try collectMutantSeeds(a, io, scratch, base_dir, paired_name);
    var rows: std.ArrayList(MutantRow) = .empty;
    var killed: u64 = 0;
    var survived: u64 = 0;
    var crashed: u64 = 0;
    var errored: u64 = 0;
    var first_survivor: ?[]const u8 = null;
    var needs_fuzz_build_caveat = false;

    var slot: u64 = 1;
    while (slot <= mutant_count) : (slot += 1) {
        if (wasInterrupted()) return .{ .status = .@"error", .summary = "Interrupted during mutant fuzz verification" };
        if (options.timeout) |timeout| if (elapsed(started) >= timeout) return .{ .status = .@"error", .summary = "Mutant suite exceeded deadline" };
        const mname = name_fn(a, member.host_index, slot);
        const mstart = profile.nowNs();
        var row: MutantRow = .{ .slot = slot, .name = mname, .outcome = "Survived", .phase = "replay" };
        var is_killed = false;

        // Phase A1: check mutant's declared examples.
        const check_dir = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}-check", .{ scratch, member.id, slot });
        const no_base = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}-nobase.json", .{ scratch, member.id, slot });
        var cap = MutantCapture{ .a = a };
        const check_log = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-{d}-check.log", .{ scratch, member.id, slot }, 0);
        const check_argv = [_][]const u8{
            exe,
            "__suite_worker",
            "check",
            selector,
            try std.fmt.allocPrint(a, "--mutant={d}", .{slot}),
            try std.fmt.allocPrint(a, "--baseline={s}", .{no_base}),
            try std.fmt.allocPrint(a, "--report-dir={s}", .{check_dir}),
        };
        const check_stats = try spawnStreamWorker(a, io, &check_argv, check_log, started, options.timeout, true, &cap, MutantCapture.onFrame);
        if (isCrashStats(check_stats) or cap.verdict == 2) {
            is_killed = true;
            const crash_kill = isCrashStats(check_stats) or std.mem.eql(u8, cap.fuzz_finding_kind orelse "", "roc_crash") or std.mem.eql(u8, cap.fuzz_finding_kind orelse "", "native_crash");
            row.outcome = if (crash_kill) "KilledByCrash" else "Killed";
            row.kill_kind = cap.fuzz_finding_kind orelse if (crash_kill) "Crashed" else "Violated";
            row.primary_rule = cap.fuzz_primary_rule;
            row.error_message = check_stats.diagnostic orelse cap.fuzz_error_message;
            if (cap.fuzz_witness_sha) |sha| {
                row.witness_sha256 = sha;
                row.witness_bytes = cap.witnesses.get(sha);
                row.witness_text = cap.shown_texts.get(sha);
            }
            if (crash_kill) crashed += 1;
            killed += 1;
        } else if (verdict_err: {
            const b: u32 = @bitCast(check_stats.status_bits);
            break :verdict_err (check_stats.stopped != null or (!std.c.W.IFEXITED(b)) or cap.verdict == 3);
        }) {
            row.outcome = "Error";
            row.error_message = check_stats.stopped orelse check_stats.diagnostic orelse "Mutant check worker error";
            errored += 1;
            row.duration_ms = elapsed(mstart);
            try rows.append(a, row);
            continue;
        }

        // Phase A2: replay baseline/paired seeds not already covered by declared examples.
        if (!is_killed) {
            for (seeds, 0..) |seed_path, seed_idx| {
                if (wasInterrupted()) break;
                const r_dir = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}-r-{d}", .{ scratch, member.id, slot, seed_idx });
                var r_cap = MutantCapture{ .a = a };
                const r_log = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-{d}-r-{d}.log", .{ scratch, member.id, slot, seed_idx }, 0);
                const r_argv = [_][]const u8{
                    exe,
                    "__suite_worker",
                    "replay",
                    seed_path,
                    selector,
                    try std.fmt.allocPrint(a, "--mutant={d}", .{slot}),
                    try std.fmt.allocPrint(a, "--report-dir={s}", .{r_dir}),
                };
                const r_stats = try spawnStreamWorker(a, io, &r_argv, r_log, started, options.timeout, true, &r_cap, MutantCapture.onFrame);
                if (isCrashStats(r_stats) or r_cap.verdict == 2) {
                    is_killed = true;
                    const crash_kill = isCrashStats(r_stats) or std.mem.eql(u8, r_cap.fuzz_finding_kind orelse "", "roc_crash") or std.mem.eql(u8, r_cap.fuzz_finding_kind orelse "", "native_crash");
                    row.outcome = if (crash_kill) "KilledByCrash" else "Killed";
                    row.kill_kind = r_cap.fuzz_finding_kind orelse if (crash_kill) "Crashed" else "Violated";
                    row.error_message = r_stats.diagnostic orelse r_cap.fuzz_error_message;
                    row.steps_checked = @intCast(seed_idx + 1);
                    if (r_cap.fuzz_witness_sha) |sha| {
                        row.witness_sha256 = sha;
                        row.witness_bytes = r_cap.witnesses.get(sha);
                        row.witness_text = r_cap.shown_texts.get(sha);
                    }
                    if (row.witness_bytes == null) {
                        if (std.Io.Dir.cwd().readFileAlloc(io, seed_path, a, .limited(quality.max_input_len))) |raw| {
                            row.witness_bytes = raw;
                            row.witness_sha256 = try std.fmt.allocPrint(a, "{s}", .{&std.fmt.bytesToHex(&hash(raw), .lower)});
                        } else |_| {}
                    }
                    if (crash_kill) crashed += 1;
                    killed += 1;
                    break;
                }
            }
        }

        // Phase B: bounded exploration for surviving mutants (only when --fuzz compiled).
        if (!is_killed) {
            if (host.instrumented and seconds_per_mutant > 0) {
                row.phase = "explore";
                const exp_dir = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}-explore", .{ scratch, member.id, slot });
                const m_corpus = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}-corpus", .{ scratch, member.id, slot });
                try std.Io.Dir.cwd().createDirPath(io, m_corpus);
                for (seeds, 0..) |seed_path, seed_idx| {
                    if (std.Io.Dir.cwd().readFileAlloc(io, seed_path, a, .limited(quality.max_input_len))) |raw| {
                        const dst = try std.fmt.allocPrint(a, "{s}/seed-{d}.bin", .{ m_corpus, seed_idx });
                        try quality.atomicWrite(a, dst, raw);
                    } else |_| {}
                }
                var e_cap = MutantCapture{ .a = a };
                const e_log = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-{d}-explore.log", .{ scratch, member.id, slot }, 0);
                const e_argv = [_][]const u8{
                    exe,
                    "__suite_worker",
                    "explore",
                    m_corpus,
                    selector,
                    try std.fmt.allocPrint(a, "--mutant={d}", .{slot}),
                    try std.fmt.allocPrint(a, "--time={d}", .{seconds_per_mutant}),
                    "--seed=1",
                    try std.fmt.allocPrint(a, "--report-dir={s}", .{exp_dir}),
                };
                const e_stats = try spawnStreamWorker(a, io, &e_argv, e_log, started, options.timeout, true, &e_cap, MutantCapture.onFrame);
                row.steps_checked = e_cap.fuzz_attempted;
                if (isCrashStats(e_stats) or e_cap.verdict == 2) {
                    is_killed = true;
                    const crash_kill = isCrashStats(e_stats) or std.mem.eql(u8, e_cap.fuzz_finding_kind orelse "", "roc_crash") or std.mem.eql(u8, e_cap.fuzz_finding_kind orelse "", "native_crash");
                    row.outcome = if (crash_kill) "KilledByCrash" else "Killed";
                    row.kill_kind = e_cap.fuzz_finding_kind orelse if (crash_kill) "Crashed" else "Violated";
                    row.error_message = e_stats.diagnostic orelse e_cap.fuzz_error_message;
                    if (e_cap.fuzz_witness_sha) |sha| {
                        row.witness_sha256 = sha;
                        row.witness_bytes = e_cap.witnesses.get(sha);
                        row.witness_text = e_cap.shown_texts.get(sha);
                    }
                    if (crash_kill) crashed += 1;
                    killed += 1;
                } else {
                    row.outcome = "Survived";
                    survived += 1;
                    if (first_survivor == null) first_survivor = mname;
                }
            } else {
                row.outcome = "Survived";
                survived += 1;
                if (first_survivor == null) first_survivor = mname;
                if (!host.instrumented) needs_fuzz_build_caveat = true;
            }
        }
        row.duration_ms = elapsed(mstart);
        try rows.append(a, row);
    }

    for (rows.items) |row| {
        if (row.witness_bytes) |raw| {
            try state.record(database, member.id, .fuzz_witness, raw);
            if (row.witness_text) |txt| if (row.witness_sha256) |sha| {
                const txt_json = try std.json.Stringify.valueAlloc(a, .{ .sha256 = sha, .shown_text = txt }, .{});
                try state.record(database, member.id, .fuzz_witness_text, txt_json);
            };
        }
        const res_json = try std.json.Stringify.valueAlloc(a, .{
            .slot = row.slot,
            .name = row.name,
            .outcome = row.outcome,
            .kill_kind = row.kill_kind,
            .primary_rule = row.primary_rule,
            .steps_checked = row.steps_checked,
            .duration_ms = row.duration_ms,
            .phase = row.phase,
            .witness_sha256 = row.witness_sha256,
            .witness_text = row.witness_text,
            .error_message = row.error_message,
        }, .{});
        try state.record(database, member.id, .mutant_result, res_json);
    }

    const score: ?f64 = if (mutant_count == 0) null else @as(f64, @floatFromInt(killed)) * 100.0 / @as(f64, @floatFromInt(mutant_count));
    const sum_json = try std.json.Stringify.valueAlloc(a, .{
        .mode = "fuzz_mutants",
        .baseline_ok = true,
        .baseline_status = base_status_str,
        .baseline_duration_ms = base_stats.duration_ms,
        .total_mutants = mutant_count,
        .killed_mutants = killed,
        .survived_mutants = survived,
        .crashed_mutants = crashed,
        .errored_mutants = errored,
        .mutation_score_pct = score,
        .seconds_per_mutant = seconds_per_mutant,
        .paired_target_name = paired_name,
    }, .{});
    try state.record(database, member.id, .mutant_summary, sum_json);

    if (needs_fuzz_build_caveat) {
        try state.record(database, member.id, .worker_note, try std.json.Stringify.valueAlloc(a, .{
            .severity = "caveat",
            .code = "fuzz_build_required_for_mutant_exploration",
            .trust_level = "caveat",
            .message = "Declared examples and harvested corpus only. Build with --fuzz to explore surviving fuzz mutants.",
        }, .{}));
    }
    if (mutant_count == 0) {
        const msg = "Mutant target declared zero mutants.";
        try state.record(database, member.id, .worker_note, try std.json.Stringify.valueAlloc(a, .{ .severity = "caveat", .code = "empty_mutant_inventory", .trust_level = "caveat", .message = msg }, .{}));
        return .{ .status = .inconclusive, .summary = msg };
    }
    if (survived > 0) {
        return .{ .status = .finding, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({d} survived, first {s})", .{ killed, mutant_count, survived, first_survivor.? }) };
    }
    if (errored > 0) {
        return .{ .status = .@"error", .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({d} errored)", .{ killed, mutant_count, errored }) };
    }
    return .{ .status = .verified, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed (100.0%)", .{ killed, mutant_count }) };
}

fn runMember(a: Allocator, exe: []const u8, scratch: []const u8, member: Member, database: *db.Database, options: Options, started: u64, host: Host) !Result {
    const io = profile.io();
    const instrumented = host.instrumented;
    if (member.kind == .model_mutants) return runModelMutants(a, io, exe, scratch, member, database, options, started, host);
    if (member.kind == .fuzz_mutants) return runFuzzMutants(a, io, exe, scratch, member, database, options, started, host);

    const selector = try std.fmt.allocPrint(a, "--target={s}", .{member.name});
    const report_dir = try std.fmt.allocPrint(a, "{s}/{d}", .{ scratch, member.id });
    const corpus = try std.fmt.allocPrint(a, "{s}/corpus-{s}", .{ scratch, std.fmt.bytesToHex(&hash(member.name), .lower) });
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ exe, "__suite_worker" });
    var model_health_map: ?quality.HealthMapping = null;
    defer if (model_health_map) |m| m.unmap();

    switch (member.kind) {
        .solve => try args.appendSlice(a, &.{ "__suite_verify", selector }),
        .model_explore => {
            const health_path = try std.fmt.allocPrint(a, "{s}/model-health-{d}.shared", .{ scratch, member.id });
            model_health_map = try quality.createHealth(a, health_path);
            try args.appendSlice(a, &.{ "__suite_verify", selector, try std.fmt.allocPrint(a, "--health={s}", .{health_path}) });
        },
        .model_mutants, .fuzz_mutants => unreachable,
        .fuzz => {
            try args.appendSlice(a, &.{ if (instrumented) "run" else "check", selector, "--detailed", try std.fmt.allocPrint(a, "--report-dir={s}", .{report_dir}) });
            if (instrumented) {
                try args.appendSlice(a, &.{ corpus, try std.fmt.allocPrint(a, "--time={s}", .{options.seconds}), try std.fmt.allocPrint(a, "--worst-dir={s}/worst", .{report_dir}) });
                if (options.shrink_findings) try args.append(a, "--suite-shrink");
                try args.appendSlice(a, options.fuzz_options[0..options.fuzz_option_count]);
            }
            if (!instrumented) {
                try database.run("INSERT INTO notes(target_id,severity,code,message) VALUES (?1,'caveat','fuzz_build_required','Declared examples and baseline only. Build with --fuzz to explore new inputs.')", .{member.id});
                try database.run("UPDATE targets SET trust_level='caveat' WHERE target_id=?", .{member.id});
            }
        },
        .profile => {
            try args.appendSlice(a, &.{ "profile", selector, try std.fmt.allocPrint(a, "--output={s}", .{report_dir}) });
            if (options.probe) |probe| {
                try args.append(a, "--probe-inputs-only");
                try args.append(a, try stageProbeInputs(a, io, database.*, member, report_dir, probe.witnesses));
            } else {
                if (std.Io.Dir.cwd().access(io, corpus, .{})) |_| try args.append(a, corpus) else |_| {}
                if (try stageWorstWitnesses(a, io, database.*, member, report_dir)) |paths| try args.append(a, paths);
            }
            try args.appendSlice(a, options.source_dirs[0..options.source_count]);
        },
        .bench_workload, .bench_scenario => {
            try args.appendSlice(a, &.{ "bench", selector, try std.fmt.allocPrint(a, "--output={s}", .{report_dir}) });
            try args.appendSlice(a, options.source_dirs[0..options.source_count]);
            if (options.sentinel) try args.append(a, "--drift-sentinel");
            if (options.probe) |probe| if (probe.sizes) |sizes| {
                try args.append(a, try std.fmt.allocPrint(a, "--sizes={s}", .{sizes}));
            };
        },
    }
    const log_path = try std.fmt.allocPrintSentinel(a, "{s}/worker-{d}.log", .{ scratch, member.id }, 0);
    var sink: IngestSink = .{ .a = a, .database = database, .target_id = member.id, .state = .{ .probe_seq = if (options.probe) |p| p.seq else 0 } };
    defer sink.state.deinit();

    const stats = try spawnStreamWorker(a, io, args.items, log_path, started, options.timeout, options.probe == null, &sink, IngestSink.onFrame);
    if (stats.record_error) |msg| return .{ .status = .@"error", .summary = try std.fmt.allocPrint(a, "{s} ({s})", .{ msg, database.message() }) };
    if (stats.stopped) |message| return .{ .status = .@"error", .summary = message };

    const bits: u32 = @bitCast(stats.status_bits);
    const crashed_or_aborted = std.c.W.IFSIGNALED(bits) or !std.c.W.IFEXITED(bits) or std.c.W.EXITSTATUS(bits) != 0;
    if (member.kind == .model_explore and !sink.saw_model_runs and crashed_or_aborted) {
        if (model_health_map) |m| {
            if (try synthesizeModelCrash(a, database, &sink.state, member.id, m.health)) |crash_summary| {
                return .{ .status = .finding, .summary = crash_summary };
            }
        }
    }
    if (std.c.W.IFSIGNALED(bits)) {
        return .{ .status = .@"error", .summary = stats.diagnostic orelse try std.fmt.allocPrint(a, "Worker terminated by {s}", .{@tagName(std.c.W.TERMSIG(bits))}) };
    }
    if (stats.truncated_frame) return .{ .status = .@"error", .summary = "Worker ended during a telemetry frame" };
    if (!std.c.W.IFEXITED(bits)) return .{ .status = .@"error", .summary = "Worker did not report an exit status" };
    const code = std.c.W.EXITSTATUS(bits);
    if (sink.state.verdict) |verdict| {
        return .{ .status = switch (verdict) {
            0 => .verified,
            1 => .inconclusive,
            2 => .finding,
            4 => .passed_bounded,
            5 => .improved,
            else => .@"error",
        }, .summary = stats.diagnostic };
    }
    return .{ .status = switch (code) {
        0 => .verified,
        1 => .finding,
        else => .@"error",
    }, .summary = stats.diagnostic };
}

fn workerDiagnostic(a: Allocator, io: std.Io, path: []const u8, fd: c_int) ?[]const u8 {
    const length = (std.Io.Dir.cwd().statFile(io, path, .{}) catch return null).size;
    var buffer: [16 * 1024]u8 = undefined;
    const offset = length -| buffer.len;
    const n = std.c.pread(fd, &buffer, @min(length, buffer.len), @intCast(offset));
    if (n <= 0) return null;
    var lines = std.mem.splitScalar(u8, buffer[0..@intCast(n)], '\n');
    var fallback: ?[]const u8 = null;
    var finding: ?[]const u8 = null;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line.len > 1024 or !std.unicode.utf8ValidateSlice(line)) continue;
        fallback = line;
        for ([_][]const u8{ "[roc crashed]", "[roc expect failed]", "[roc-star leak]", "roc-star profile:", "roc-star bench:" }) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) finding = line;
        }
    }
    return a.dupe(u8, finding orelse fallback orelse return null) catch null;
}

fn probeHostCount() u64 {
    return 0;
}

fn probeHostName(_: Allocator, _: u64) []const u8 {
    return "";
}

fn probeHostKind(_: u64) Kind {
    return .bench_workload;
}

const probe_host: Host = .{
    .count = &probeHostCount,
    .name = &probeHostName,
    .kind = &probeHostKind,
    .instrumented = false,
};

pub fn probeCli(argc: usize, argv: [*][*:0]u8) noreturn {
    const exe = if (argc > 0) std.mem.span(argv[0]) else "TARGET";
    const code = probeRun(argc, argv) catch |err| failCmd("suite", exe, err);
    std.c._exit(code);
}

fn probeRun(argc: usize, argv: [*][*:0]u8) !u8 {
    if (argc < 6 or argc > 70) return error.InvalidProbeRequest;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = std.mem.span(argv[2]);
    const id = try std.fmt.parseInt(i64, std.mem.span(argv[3]), 10);
    const seq = try std.fmt.parseInt(i64, std.mem.span(argv[4]), 10);
    if (id < 1 or seq < 1) return error.InvalidProbeRequest;
    var database = try db.Database.openProbeWriter(path);
    defer database.close();
    // No statement survives across measurement or final checkpoint.
    const member: Member = blk: {
        const stmt = try database.prepare("SELECT name,kind FROM targets WHERE target_id=?");
        defer stmt.finalize();
        try stmt.bindInt(1, id);
        if (try stmt.step() != .row) return error.UnknownProbeTarget;
        const name = try a.dupe(u8, stmt.column(0).text);
        const kind = std.meta.stringToEnum(Kind, stmt.column(1).text) orelse return error.InvalidProbeTarget;
        break :blk .{ .id = id, .name = name, .kind = kind };
    };
    const scratch = std.mem.span(argv[5]);
    var probe: Probe = .{ .seq = seq };
    switch (member.kind) {
        .bench_workload => if (argc == 7) {
            probe.sizes = std.mem.span(argv[6]);
        } else if (argc != 6) return error.InvalidProbeSizes,
        .bench_scenario => if (argc != 6) return error.InvalidProbeSizes,
        .profile => {
            if (argc == 6) return error.MissingProbeWitnesses;
            const ids = try a.alloc(i64, argc - 6);
            for (ids, 6..) |*witness, i| witness.* = try std.fmt.parseInt(i64, std.mem.span(argv[i]), 10);
            probe.witnesses = ids;
        },
        else => return error.InvalidProbeTarget,
    }
    try database.run("INSERT INTO probes(probe_id,target_id,status,started_at_utc) VALUES (?,?,'running',strftime('%Y-%m-%dT%H:%M:%fZ','now'))", .{ seq, id });
    const result = runMember(a, std.mem.span(argv[0]), scratch, member, &database, .{ .probe = probe }, profile.nowNs(), probe_host) catch |err|
        Result{ .status = .@"error", .summary = @errorName(err) };
    try database.run("UPDATE probes SET status=?,summary=?,finished_at_utc=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE probe_id=?", .{ @tagName(result.status), result.summary, seq });
    try finishDatabase(database);
    return result.status.exitCode();
}

fn stageProbeInputs(a: Allocator, io: std.Io, database: db.Database, member: Member, report_dir: []const u8, witnesses: []const i64) ![]const u8 {
    if (witnesses.len == 0) return error.MissingProbeWitnesses;
    const stmt = try database.prepare(
        \\SELECT w.raw_bytes FROM witnesses w WHERE witness_id=?1 AND EXISTS (
        \\ SELECT 1 FROM profile_inputs p WHERE p.target_id=?2 AND p.witness_id=w.witness_id
        \\)
    );
    defer stmt.finalize();
    const folder = try std.fs.path.join(a, &.{ report_dir, "selected-witnesses" });
    try std.Io.Dir.cwd().createDirPath(io, folder);
    for (witnesses) |id| {
        try stmt.bindInt(1, id);
        try stmt.bindInt(2, member.id);
        if (try stmt.step() != .row) return error.UnknownProbeWitness;
        const path = try std.fmt.allocPrint(a, "{s}/{d}.bin", .{ folder, id });
        try quality.atomicWrite(a, path, stmt.column(0).blob);
        try stmt.reset();
    }
    return folder;
}

fn stageWorstWitnesses(a: Allocator, io: std.Io, database: db.Database, member: Member, report_dir: []const u8) !?[]const u8 {
    const query = try database.prepare(
        \\SELECT DISTINCT w.witness_id, w.raw_bytes FROM fuzz_worst_frontier f
        \\JOIN targets t USING(target_id) JOIN witnesses w USING(witness_id)
        \\WHERE t.kind='fuzz' AND t.name=? ORDER BY w.witness_id
    );
    defer query.finalize();
    try query.bindText(1, member.name);
    const folder = try std.fs.path.join(a, &.{ report_dir, "worst-witnesses" });
    var present = false;
    while (try query.step() == .row) {
        if (!present) try std.Io.Dir.cwd().createDirPath(io, folder);
        present = true;
        const id = query.column(0).integer;
        const path = try std.fmt.allocPrint(a, "{s}/{d}.bin", .{ folder, id });
        try quality.atomicWrite(a, path, query.column(1).blob);
    }
    return if (present) folder else null;
}

fn hash(bytes: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}

pub fn serveSaved(argc: usize, argv: [*][*:0]u8, live: bool) noreturn {
    const exe_hint = if (argc > 0) std.mem.span(argv[0]) else "TARGET";
    if (argc == 3 and (std.mem.eql(u8, std.mem.span(argv[2]), "--help") or std.mem.eql(u8, std.mem.span(argv[2]), "-h"))) {
        profile.print("TARGET serve RESULTS.sqlite [--port=N] [--no-open]\n", .{});
        std.c._exit(0);
    }
    if (argc < 3) failCmd("serve", exe_hint, error.ExpectedDatabasePath);
    var options: serve.Options = .{};
    for (3..argc) |i| {
        const arg = std.mem.span(argv[i]);
        if (optionValue(arg, "--port=")) |port| {
            options.port = std.fmt.parseInt(u16, port, 10) catch failCmd("serve", exe_hint, error.InvalidPort);
        } else if (std.mem.eql(u8, arg, "--no-open")) {
            options.open_browser = false;
        } else failCmd("serve", exe_hint, error.UnknownServeOption);
    }
    if (live) {
        const exe = std.process.executablePathAlloc(profile.io(), std.heap.c_allocator) catch failCmd("serve", exe_hint, error.CannotLocateSuiteExecutable);
        serve.runLiveSuite(std.mem.span(argv[2]), exe, options);
    }
    serve.runSuite(std.mem.span(argv[2]), options);
}

pub const ReportFormat = enum { md, json };

pub const ReportOptions = struct {
    command: []const u8 = "report",
    format: ReportFormat = .md,
    target: ?[]const u8 = null,
};

const SavedReportCliOptions = struct {
    path: ?[:0]const u8 = null,
    format: ReportFormat = .md,
    target: ?[]const u8 = null,
    help: bool = false,
};

fn parseReport(argc: usize, argv: [*][*:0]u8) !SavedReportCliOptions {
    var result: SavedReportCliOptions = .{};
    for (2..argc) |i| {
        const arg = std.mem.span(argv[i]);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            result.help = true;
            return result;
        } else if (optionValue(arg, "--format=")) |value| {
            if (std.mem.eql(u8, value, "md")) {
                result.format = .md;
            } else if (std.mem.eql(u8, value, "json")) {
                result.format = .json;
            } else return error.InvalidReportFormat;
        } else if (optionValue(arg, "--target=")) |value| {
            if (value.len == 0 or result.target != null) return error.InvalidTarget;
            result.target = value;
        } else if (optionValue(arg, "--db=")) |value| {
            if (value.len == 0 or result.path != null) return error.EmptyDatabasePath;
            result.path = value;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownReportOption;
        } else {
            if (result.path != null) return error.UnexpectedReportArgument;
            result.path = arg;
        }
    }
    if (!result.help and result.path == null) return error.ExpectedDatabasePath;
    return result;
}

pub fn reportSaved(argc: usize, argv: [*][*:0]u8) noreturn {
    const exe = if (argc > 0) std.mem.span(argv[0]) else "TARGET";
    const opts = parseReport(argc, argv) catch |err| failCmd("report", exe, err);
    if (opts.help) {
        profile.print(
            \\TARGET report RESULTS.sqlite [--agent] [--format=json|md] [--target=NAME]
            \\
            \\Render a saved suite SQLite database (roc-star-db/1 or roc-star-db/2) for an agent or script.
            \\--agent outputs compact Markdown (default; also ROC_STAR_AGENT=1).
            \\--format=json emits structured JSON instead of Markdown.
            \\--target=NAME narrows the report to one suite target.
            \\
        , .{});
        std.c._exit(0);
    }
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ro = db.Database.openReadOnly(opts.path.?) catch |err| failCmd("report", exe, err);
    defer ro.close();
    const text = renderSuiteReport(a, ro, opts.path.?, exe, .{
        .command = "report",
        .format = opts.format,
        .target = opts.target,
    }) catch |err| failCmd("report", exe, err);
    writeAllFd(1, text);
    std.c._exit(0);
}

const SchemaCaps = struct {
    has_worker_notes: bool = false,
    has_mutant_summaries: bool = false,
    has_mutant_results: bool = false,
    model_has_cycle_start: bool = false,
    model_has_bounded_reason: bool = false,
    model_has_k_bound: bool = false,
    model_has_actions_checked: bool = false,
    model_has_por_disabled_reason: bool = false,
    model_has_dedup_mode: bool = false,
    solve_has_certified: bool = false,
    solve_has_proof_steps: bool = false,
    solve_has_unsat_core: bool = false,
    solve_has_dropped_hypotheses: bool = false,
    solve_has_vacuous: bool = false,
    solve_has_expect_mode: bool = false,
    solve_has_diagnostic: bool = false,
};

fn detectSchema(database: db.Database) !SchemaCaps {
    var caps: SchemaCaps = .{};
    {
        const stmt = try database.prepare(
            "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('worker_notes','mutant_summaries','mutant_results')",
        );
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            if (stmt.column(0) == .text) {
                const name = stmt.column(0).text;
                if (std.mem.eql(u8, name, "worker_notes")) caps.has_worker_notes = true;
                if (std.mem.eql(u8, name, "mutant_summaries")) caps.has_mutant_summaries = true;
                if (std.mem.eql(u8, name, "mutant_results")) caps.has_mutant_results = true;
            }
        }
    }
    {
        const stmt = try database.prepare("PRAGMA table_info(model_runs)");
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            if (stmt.column(1) == .text) {
                const col = stmt.column(1).text;
                if (std.mem.eql(u8, col, "cycle_start_step")) caps.model_has_cycle_start = true;
                if (std.mem.eql(u8, col, "bounded_reason")) caps.model_has_bounded_reason = true;
                if (std.mem.eql(u8, col, "k_bound")) caps.model_has_k_bound = true;
                if (std.mem.eql(u8, col, "actions_checked")) caps.model_has_actions_checked = true;
                if (std.mem.eql(u8, col, "por_disabled_reason")) caps.model_has_por_disabled_reason = true;
                if (std.mem.eql(u8, col, "dedup_mode")) caps.model_has_dedup_mode = true;
            }
        }
    }
    {
        const stmt = try database.prepare("PRAGMA table_info(solve_claims)");
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            if (stmt.column(1) == .text) {
                const col = stmt.column(1).text;
                if (std.mem.eql(u8, col, "certified")) caps.solve_has_certified = true;
                if (std.mem.eql(u8, col, "proof_steps")) caps.solve_has_proof_steps = true;
                if (std.mem.eql(u8, col, "unsat_core_json")) caps.solve_has_unsat_core = true;
                if (std.mem.eql(u8, col, "dropped_hypotheses_json")) caps.solve_has_dropped_hypotheses = true;
                if (std.mem.eql(u8, col, "vacuous")) caps.solve_has_vacuous = true;
                if (std.mem.eql(u8, col, "expect_mode")) caps.solve_has_expect_mode = true;
                if (std.mem.eql(u8, col, "diagnostic_json")) caps.solve_has_diagnostic = true;
            }
        }
    }
    return caps;
}

fn colStr(a: Allocator, stmt: db.Statement, idx: usize) !?[]const u8 {
    return switch (stmt.column(idx)) {
        .text => |s| try a.dupe(u8, s),
        else => null,
    };
}

fn colStrAny(a: Allocator, stmt: db.Statement, idx: usize) !?[]const u8 {
    return switch (stmt.column(idx)) {
        .text => |s| try a.dupe(u8, s),
        .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .real => |r| try std.fmt.allocPrint(a, "{d}", .{r}),
        else => null,
    };
}

fn colInt(stmt: db.Statement, idx: usize) ?i64 {
    return switch (stmt.column(idx)) {
        .integer => |n| n,
        .real => |r| @intFromFloat(r),
        .text => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn colReal(stmt: db.Statement, idx: usize) ?f64 {
    return switch (stmt.column(idx)) {
        .real => |r| r,
        .integer => |n| @floatFromInt(n),
        .text => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

const RunMetaRow = struct {
    schema_version: []const u8,
    status: []const u8,
    command: []const u8,
    executable: ?[]const u8,
    instrumented: bool,
    headline_metric: []const u8,
    counter_backend: []const u8,
};

const NoteRow = struct {
    severity: []const u8,
    code: []const u8,
    trust_level: []const u8,
    message: []const u8,
    details_json: ?[]const u8 = null,
};

const ModelRuleRow = struct {
    name: []const u8,
    rule_kind: []const u8,
    verdict: []const u8,
    hit_count: ?i64,
    blamed: bool,
};

const ModelTraceStepRow = struct {
    trace_id: i64,
    trace_purpose: []const u8,
    rule_name: []const u8,
    step_idx: i64,
    event_name: ?[]const u8,
    state_before_json: []const u8,
    state_after_json: []const u8,
    diff_json: []const u8,
};

const ModelRunRow = struct {
    mode: []const u8,
    verdict: []const u8,
    extent: ?[]const u8,
    depth_limit: ?[]const u8,
    max_depth_reached: ?i64,
    total_states: ?i64,
    total_steps: ?i64,
    outside_rejects: ?i64,
    cycle_start_step: ?i64,
    bounded_reason: ?[]const u8,
    k_bound: ?i64,
    actions_checked: ?i64,
    por_disabled_reason: ?[]const u8,
    dedup_mode: ?[]const u8,
};

const BlastOpRow = struct {
    op_name: []const u8,
    width_bits: i64,
    op_count: i64,
    clauses_added: i64,
};

const EvalFaultRow = struct {
    node_id: i64,
    label: []const u8,
    op_name: []const u8,
    width_bits: ?i64,
    value_u64: ?[]const u8,
    signed_i64: ?i64,
    defined: bool,
    claim_holds: ?i64,
};

const SolveVarRow = struct {
    name: []const u8,
    sort: []const u8,
    width_bits: i64,
    value_u64: ?[]const u8,
    signed_i64: ?i64,
    boundary_tag: ?[]const u8,
};

const SolveClaimRow = struct {
    claim_id: i64,
    name: []const u8,
    query_kind: []const u8,
    verdict: []const u8,
    wall_ns: ?i64,
    clauses: ?i64,
    conflicts: ?i64,
    conflict_budget: []const u8,
    decisions: ?i64,
    propagations: ?i64,
    assumptions_json: ?[]const u8,
    error_message: ?[]const u8,
    certified: bool,
    proof_steps: ?i64,
    unsat_core_json: ?[]const u8,
    dropped_hypotheses_json: ?[]const u8,
    vacuous: bool,
    expect_mode: ?[]const u8,
    diagnostic_json: ?[]const u8,
    blast_ops: []const BlastOpRow,
    fault_nodes: []const EvalFaultRow,
    variables: []const SolveVarRow,
};

const FuzzTickRow = struct {
    elapsed_ms: i64,
    attempted: i64,
    accepted: i64,
    decode_rejected: i64,
    property_rejected: i64,
    cov_edges: ?i64,
    goals_reached: i64,
    exec_per_sec: ?f64,
};

const FuzzFindingRow = struct {
    finding_kind: []const u8,
    message: []const u8,
    original_bytes: i64,
    minimized_bytes: ?i64,
    breadcrumbs_json: ?[]const u8,
    trace_complete: bool,
    dropped_trace_events: i64,
    witness_sha256: ?[]const u8,
    witness_shown: ?[]const u8,
};

const FuzzExampleFailRow = struct {
    name: []const u8,
    outcome: []const u8,
    finding_kind: ?[]const u8,
    trace_rules_passed: ?i64,
};

const FuzzTraceRuleRow = struct {
    scope_kind: []const u8,
    region_name: []const u8,
    rule_kind: []const u8,
    arg_a: []const u8,
    arg_b: ?[]const u8,
    expected_count: ?i64,
    observed_a: i64,
    observed_b: i64,
};

const MutantSummaryRow = struct {
    mode: []const u8,
    baseline_ok: bool,
    baseline_status: ?[]const u8,
    total_mutants: i64,
    killed_mutants: i64,
    survived_mutants: i64,
    crashed_mutants: i64,
    errored_mutants: i64,
    mutation_score_pct: ?f64,
    paired_target_name: ?[]const u8,
};

const MutantItemRow = struct {
    slot: i64,
    name: []const u8,
    outcome: []const u8,
    kill_kind: ?[]const u8,
    primary_rule: ?[]const u8,
    phase: ?[]const u8,
    witness_text: ?[]const u8,
    error_message: ?[]const u8,
};

const BenchCaseFailRow = struct {
    label: []const u8,
    failed_stage: []const u8,
    failed_reason: ?[]const u8,
};

const BenchFitRow = struct {
    axis_name: []const u8,
    metric: []const u8,
    points: i64,
    exponent: ?f64,
    r2: ?f64,
    class: []const u8,
    unsettled_reason: ?[]const u8,
    max_growth_declared: ?[]const u8,
    max_growth_over: bool,
};

const TargetReportData = struct {
    target_id: i64,
    seq_order: i64,
    name: []const u8,
    kind: []const u8,
    module_hint: ?[]const u8,
    status: []const u8,
    trust_level: []const u8,
    summary_line: ?[]const u8,
    duration_ms: ?i64,
    validity_json: ?[]const u8,
    machine_busy: bool = false,
    sentinel_drift: ?f64 = null,

    notes: []const NoteRow = &.{},
    model_run: ?ModelRunRow = null,
    model_rules: []const ModelRuleRow = &.{},
    dead_events: []const []const u8 = &.{},
    model_trace_steps: []const ModelTraceStepRow = &.{},
    solve_claims: []const SolveClaimRow = &.{},
    fuzz_tick: ?FuzzTickRow = null,
    fuzz_unreached_goals: []const []const u8 = &.{},
    fuzz_findings: []const FuzzFindingRow = &.{},
    fuzz_failed_examples: []const FuzzExampleFailRow = &.{},
    fuzz_failed_trace_rules: []const FuzzTraceRuleRow = &.{},
    mutant_summary: ?MutantSummaryRow = null,
    mutant_results: []const MutantItemRow = &.{},
    bench_failed_cases: []const BenchCaseFailRow = &.{},
    bench_fits: []const BenchFitRow = &.{},

    priority: u8 = 5,
    repair_class: []const u8 = "code_defect",
    failure_mode: []const u8 = "ok",
    caveat_codes: []const []const u8 = &.{},
};

fn loadTargetData(a: Allocator, database: db.Database, caps: SchemaCaps, stmt_row: db.Statement) !TargetReportData {
    const tid = colInt(stmt_row, 0) orelse return error.CorruptSuiteDatabase;
    var t: TargetReportData = .{
        .target_id = tid,
        .seq_order = colInt(stmt_row, 1) orelse 0,
        .name = (try colStr(a, stmt_row, 2)) orelse "",
        .kind = (try colStr(a, stmt_row, 3)) orelse "",
        .module_hint = try colStr(a, stmt_row, 4),
        .status = (try colStr(a, stmt_row, 5)) orelse "pending",
        .trust_level = (try colStr(a, stmt_row, 6)) orelse "full",
        .summary_line = try colStr(a, stmt_row, 7),
        .duration_ms = colInt(stmt_row, 8),
        .validity_json = try colStr(a, stmt_row, 9),
    };

    if (t.validity_json) |vj| {
        if (std.json.parseFromSliceLeaky(std.json.Value, a, vj, .{ .allocate = .alloc_if_needed })) |val| {
            if (val == .object) {
                if (val.object.get("machine_busy")) |mb| {
                    t.machine_busy = (mb == .bool and mb.bool) or (mb == .integer and mb.integer != 0);
                }
                if (val.object.get("sentinel_drift")) |sd| {
                    t.sentinel_drift = switch (sd) {
                        .float => |f| f,
                        .integer => |i| @floatFromInt(i),
                        else => null,
                    };
                }
            }
        } else |_| {}
    }

    var notes_list: std.ArrayList(NoteRow) = .empty;
    if (caps.has_worker_notes) {
        const wq = try database.prepare("SELECT severity,code,trust_level,message,details_json FROM worker_notes WHERE target_id=?1 ORDER BY note_id");
        defer wq.finalize();
        try wq.bindInt(1, tid);
        while (try wq.step() == .row) {
            try notes_list.append(a, .{
                .severity = (try colStr(a, wq, 0)) orelse "info",
                .code = (try colStr(a, wq, 1)) orelse "",
                .trust_level = (try colStr(a, wq, 2)) orelse "full",
                .message = (try colStr(a, wq, 3)) orelse "",
                .details_json = try colStr(a, wq, 4),
            });
        }
    }
    {
        const nq = try database.prepare("SELECT severity,code,message FROM notes WHERE target_id=?1 ORDER BY note_id");
        defer nq.finalize();
        try nq.bindInt(1, tid);
        while (try nq.step() == .row) {
            const sev = (try colStr(a, nq, 0)) orelse "info";
            const code = (try colStr(a, nq, 1)) orelse "";
            const msg = (try colStr(a, nq, 2)) orelse "";
            var dup = false;
            for (notes_list.items) |existing| {
                if (std.mem.eql(u8, existing.code, code) and std.mem.eql(u8, existing.message, msg)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                try notes_list.append(a, .{
                    .severity = sev,
                    .code = code,
                    .trust_level = if (std.mem.eql(u8, sev, "caveat")) "caveat" else if (std.mem.eql(u8, sev, "error")) "degraded" else "full",
                    .message = msg,
                });
            }
        }
    }
    t.notes = notes_list.items;

    if (std.mem.eql(u8, t.kind, "model_explore") or std.mem.eql(u8, t.kind, "fuzz")) {
        const model_sql = try std.fmt.allocPrintSentinel(
            a,
            "SELECT mode,verdict,extent,depth_limit,max_depth_reached,total_states,total_steps,outside_rejects," ++
                "{s} AS cycle_start_step,{s} AS bounded_reason,{s} AS k_bound,{s} AS actions_checked,{s} AS por_disabled_reason,{s} AS dedup_mode " ++
                "FROM model_runs WHERE target_id=?1",
            .{
                if (caps.model_has_cycle_start) "cycle_start_step" else "NULL",
                if (caps.model_has_bounded_reason) "bounded_reason" else "NULL",
                if (caps.model_has_k_bound) "k_bound" else "NULL",
                if (caps.model_has_actions_checked) "actions_checked" else "NULL",
                if (caps.model_has_por_disabled_reason) "por_disabled_reason" else "NULL",
                if (caps.model_has_dedup_mode) "dedup_mode" else "NULL",
            },
            0,
        );
        const mq = try database.prepare(model_sql);
        defer mq.finalize();
        try mq.bindInt(1, tid);
        if (try mq.step() == .row) {
            t.model_run = .{
                .mode = (try colStr(a, mq, 0)) orelse "",
                .verdict = (try colStr(a, mq, 1)) orelse "",
                .extent = try colStr(a, mq, 2),
                .depth_limit = try colStrAny(a, mq, 3),
                .max_depth_reached = colInt(mq, 4),
                .total_states = colInt(mq, 5),
                .total_steps = colInt(mq, 6),
                .outside_rejects = colInt(mq, 7),
                .cycle_start_step = colInt(mq, 8),
                .bounded_reason = try colStr(a, mq, 9),
                .k_bound = colInt(mq, 10),
                .actions_checked = colInt(mq, 11),
                .por_disabled_reason = try colStr(a, mq, 12),
                .dedup_mode = try colStr(a, mq, 13),
            };
        }
    }

    if (std.mem.eql(u8, t.kind, "model_explore")) {
        var rules: std.ArrayList(ModelRuleRow) = .empty;
        const rq = try database.prepare("SELECT name,rule_kind,verdict,hit_count,blamed FROM model_rules WHERE target_id=?1 ORDER BY rule_id");
        defer rq.finalize();
        try rq.bindInt(1, tid);
        while (try rq.step() == .row) {
            try rules.append(a, .{
                .name = (try colStr(a, rq, 0)) orelse "",
                .rule_kind = (try colStr(a, rq, 1)) orelse "",
                .verdict = (try colStr(a, rq, 2)) orelse "",
                .hit_count = colInt(rq, 3),
                .blamed = (colInt(rq, 4) orelse 0) != 0,
            });
        }
        t.model_rules = rules.items;

        var dead: std.ArrayList([]const u8) = .empty;
        const eq = try database.prepare("SELECT event_name FROM model_events WHERE target_id=?1 AND times_enabled=0 ORDER BY event_name");
        defer eq.finalize();
        try eq.bindInt(1, tid);
        while (try eq.step() == .row) {
            if (try colStr(a, eq, 0)) |ev| try dead.append(a, ev);
        }
        t.dead_events = dead.items;

        var steps: std.ArrayList(ModelTraceStepRow) = .empty;
        const sq = try database.prepare(
            "SELECT trace_id,trace_purpose,rule_name,step_idx,event_name,state_before_json,state_after_json,diff_json " ++
                "FROM model_trace_steps WHERE target_id=?1 ORDER BY trace_id, step_idx",
        );
        defer sq.finalize();
        try sq.bindInt(1, tid);
        while (try sq.step() == .row) {
            try steps.append(a, .{
                .trace_id = colInt(sq, 0) orelse 0,
                .trace_purpose = (try colStr(a, sq, 1)) orelse "",
                .rule_name = (try colStr(a, sq, 2)) orelse "",
                .step_idx = colInt(sq, 3) orelse 0,
                .event_name = try colStr(a, sq, 4),
                .state_before_json = (try colStr(a, sq, 5)) orelse "",
                .state_after_json = (try colStr(a, sq, 6)) orelse "",
                .diff_json = (try colStr(a, sq, 7)) orelse "{}",
            });
        }
        t.model_trace_steps = steps.items;
    }

    if (std.mem.eql(u8, t.kind, "solve") or std.mem.eql(u8, t.kind, "model_explore")) {
        const solve_sql = try std.fmt.allocPrintSentinel(
            a,
            "SELECT claim_id,name,query_kind,verdict,wall_ns,clauses,conflicts,conflict_budget,decisions,propagations,assumptions_json,error_message," ++
                "{s} AS certified,{s} AS proof_steps,{s} AS unsat_core_json,{s} AS dropped_hypotheses_json,{s} AS vacuous,{s} AS expect_mode,{s} AS diagnostic_json " ++
                "FROM solve_claims WHERE target_id=?1 ORDER BY claim_id",
            .{
                if (caps.solve_has_certified) "certified" else "0",
                if (caps.solve_has_proof_steps) "proof_steps" else "NULL",
                if (caps.solve_has_unsat_core) "unsat_core_json" else "NULL",
                if (caps.solve_has_dropped_hypotheses) "dropped_hypotheses_json" else "NULL",
                if (caps.solve_has_vacuous) "vacuous" else "0",
                if (caps.solve_has_expect_mode) "expect_mode" else "NULL",
                if (caps.solve_has_diagnostic) "diagnostic_json" else "NULL",
            },
            0,
        );
        const cq = try database.prepare(solve_sql);
        defer cq.finalize();
        try cq.bindInt(1, tid);
        var claims: std.ArrayList(SolveClaimRow) = .empty;
        while (try cq.step() == .row) {
            const cid = colInt(cq, 0) orelse 0;
            var ops: std.ArrayList(BlastOpRow) = .empty;
            const oq = try database.prepare(
                "SELECT op_name,width_bits,op_count,clauses_added FROM solve_blast_ops " ++
                    "WHERE claim_id=?1 AND op_name<>'query_and_domain' ORDER BY clauses_added DESC, op_name, width_bits",
            );
            defer oq.finalize();
            try oq.bindInt(1, cid);
            while (try oq.step() == .row) {
                try ops.append(a, .{
                    .op_name = (try colStr(a, oq, 0)) orelse "",
                    .width_bits = colInt(oq, 1) orelse 0,
                    .op_count = colInt(oq, 2) orelse 0,
                    .clauses_added = colInt(oq, 3) orelse 0,
                });
            }

            var faults: std.ArrayList(EvalFaultRow) = .empty;
            const fq = try database.prepare(
                "SELECT node_id,label,op_name,width_bits,value_u64,signed_i64,defined,claim_holds " ++
                    "FROM solve_eval_nodes WHERE claim_id=?1 AND solution_index=0 AND is_fault_origin=1 ORDER BY node_id",
            );
            defer fq.finalize();
            try fq.bindInt(1, cid);
            while (try fq.step() == .row) {
                try faults.append(a, .{
                    .node_id = colInt(fq, 0) orelse 0,
                    .label = (try colStr(a, fq, 1)) orelse "",
                    .op_name = (try colStr(a, fq, 2)) orelse "",
                    .width_bits = colInt(fq, 3),
                    .value_u64 = try colStrAny(a, fq, 4),
                    .signed_i64 = colInt(fq, 5),
                    .defined = (colInt(fq, 6) orelse 1) != 0,
                    .claim_holds = colInt(fq, 7),
                });
            }

            var vars: std.ArrayList(SolveVarRow) = .empty;
            const vq = try database.prepare(
                "SELECT name,sort,width_bits,value_u64,signed_i64,boundary_tag " ++
                    "FROM solve_variables WHERE claim_id=?1 AND solution_index=0 ORDER BY var_order",
            );
            defer vq.finalize();
            try vq.bindInt(1, cid);
            while (try vq.step() == .row) {
                try vars.append(a, .{
                    .name = (try colStr(a, vq, 0)) orelse "",
                    .sort = (try colStr(a, vq, 1)) orelse "number",
                    .width_bits = colInt(vq, 2) orelse 0,
                    .value_u64 = try colStrAny(a, vq, 3),
                    .signed_i64 = colInt(vq, 4),
                    .boundary_tag = try colStr(a, vq, 5),
                });
            }

            const verdict_str = (try colStr(a, cq, 3)) orelse "";
            try claims.append(a, .{
                .claim_id = cid,
                .name = (try colStr(a, cq, 1)) orelse "",
                .query_kind = (try colStr(a, cq, 2)) orelse "",
                .verdict = verdict_str,
                .wall_ns = colInt(cq, 4),
                .clauses = colInt(cq, 5),
                .conflicts = colInt(cq, 6),
                .conflict_budget = (try colStrAny(a, cq, 7)) orelse "0",
                .decisions = colInt(cq, 8),
                .propagations = colInt(cq, 9),
                .assumptions_json = try colStr(a, cq, 10),
                .error_message = try colStr(a, cq, 11),
                .certified = (colInt(cq, 12) orelse 0) != 0,
                .proof_steps = colInt(cq, 13),
                .unsat_core_json = try colStr(a, cq, 14),
                .dropped_hypotheses_json = try colStr(a, cq, 15),
                .vacuous = ((colInt(cq, 16) orelse 0) != 0) or std.mem.eql(u8, verdict_str, "Vacuous"),
                .expect_mode = try colStr(a, cq, 17),
                .diagnostic_json = try colStr(a, cq, 18),
                .blast_ops = ops.items,
                .fault_nodes = faults.items,
                .variables = vars.items,
            });
        }
        t.solve_claims = claims.items;
    }

    if (std.mem.eql(u8, t.kind, "fuzz")) {
        {
            const tq = try database.prepare(
                "SELECT elapsed_ms,attempted,accepted,decode_rejected,property_rejected,cov_edges,goals_reached,exec_per_sec " ++
                    "FROM fuzz_progress_ticks WHERE target_id=?1 ORDER BY tick_idx DESC LIMIT 1",
            );
            defer tq.finalize();
            try tq.bindInt(1, tid);
            if (try tq.step() == .row) {
                t.fuzz_tick = .{
                    .elapsed_ms = colInt(tq, 0) orelse 0,
                    .attempted = colInt(tq, 1) orelse 0,
                    .accepted = colInt(tq, 2) orelse 0,
                    .decode_rejected = colInt(tq, 3) orelse 0,
                    .property_rejected = colInt(tq, 4) orelse 0,
                    .cov_edges = colInt(tq, 5),
                    .goals_reached = colInt(tq, 6) orelse 0,
                    .exec_per_sec = colReal(tq, 7),
                };
            }
        }
        {
            const gq = try database.prepare("SELECT name FROM fuzz_goals WHERE target_id=?1 AND required=1 AND reached=0 ORDER BY goal_id");
            defer gq.finalize();
            try gq.bindInt(1, tid);
            var list: std.ArrayList([]const u8) = .empty;
            while (try gq.step() == .row) {
                if (try colStr(a, gq, 0)) |g| try list.append(a, g);
            }
            t.fuzz_unreached_goals = list.items;
        }
        {
            const fq = try database.prepare(
                "SELECT f.finding_kind,f.message,f.original_bytes,f.minimized_bytes,f.breadcrumbs_json,f.trace_complete,f.dropped_trace_events," ++
                    "w.sha256,w.shown_text " ++
                    "FROM fuzz_findings f LEFT JOIN witnesses w ON w.witness_id=coalesce(f.minimized_witness_id,f.witness_id) " ++
                    "WHERE f.target_id=?1 ORDER BY f.finding_id",
            );
            defer fq.finalize();
            try fq.bindInt(1, tid);
            var list: std.ArrayList(FuzzFindingRow) = .empty;
            while (try fq.step() == .row) {
                try list.append(a, .{
                    .finding_kind = (try colStr(a, fq, 0)) orelse "",
                    .message = (try colStr(a, fq, 1)) orelse "",
                    .original_bytes = colInt(fq, 2) orelse 0,
                    .minimized_bytes = colInt(fq, 3),
                    .breadcrumbs_json = try colStr(a, fq, 4),
                    .trace_complete = (colInt(fq, 5) orelse 1) != 0,
                    .dropped_trace_events = colInt(fq, 6) orelse 0,
                    .witness_sha256 = try colStr(a, fq, 7),
                    .witness_shown = try colStr(a, fq, 8),
                });
            }
            t.fuzz_findings = list.items;
        }
        {
            const eq = try database.prepare(
                "SELECT name,outcome,finding_kind,trace_rules_passed FROM fuzz_examples WHERE target_id=?1 AND outcome<>'passed' ORDER BY example_id",
            );
            defer eq.finalize();
            try eq.bindInt(1, tid);
            var list: std.ArrayList(FuzzExampleFailRow) = .empty;
            while (try eq.step() == .row) {
                try list.append(a, .{
                    .name = (try colStr(a, eq, 0)) orelse "",
                    .outcome = (try colStr(a, eq, 1)) orelse "",
                    .finding_kind = try colStr(a, eq, 2),
                    .trace_rules_passed = colInt(eq, 3),
                });
            }
            t.fuzz_failed_examples = list.items;
        }
        {
            const rq = try database.prepare(
                "SELECT scope_kind,region_name,rule_kind,arg_a,arg_b,expected_count,observed_a,observed_b " ++
                    "FROM fuzz_trace_rules WHERE target_id=?1 AND passed=0 ORDER BY rule_id",
            );
            defer rq.finalize();
            try rq.bindInt(1, tid);
            var list: std.ArrayList(FuzzTraceRuleRow) = .empty;
            while (try rq.step() == .row) {
                try list.append(a, .{
                    .scope_kind = (try colStr(a, rq, 0)) orelse "",
                    .region_name = (try colStr(a, rq, 1)) orelse "",
                    .rule_kind = (try colStr(a, rq, 2)) orelse "",
                    .arg_a = (try colStr(a, rq, 3)) orelse "",
                    .arg_b = try colStr(a, rq, 4),
                    .expected_count = colInt(rq, 5),
                    .observed_a = colInt(rq, 6) orelse 0,
                    .observed_b = colInt(rq, 7) orelse 0,
                });
            }
            t.fuzz_failed_trace_rules = list.items;
        }
    }

    if ((std.mem.eql(u8, t.kind, "model_mutants") or std.mem.eql(u8, t.kind, "fuzz_mutants")) and caps.has_mutant_summaries) {
        const sq = try database.prepare(
            "SELECT s.mode,s.baseline_ok,s.baseline_status,s.total_mutants,s.killed_mutants,s.survived_mutants,s.crashed_mutants,s.errored_mutants,s.mutation_score_pct,pt.name " ++
                "FROM mutant_summaries s LEFT JOIN targets pt ON pt.target_id=s.paired_target_id WHERE s.target_id=?1",
        );
        defer sq.finalize();
        try sq.bindInt(1, tid);
        if (try sq.step() == .row) {
            t.mutant_summary = .{
                .mode = (try colStr(a, sq, 0)) orelse "",
                .baseline_ok = (colInt(sq, 1) orelse 0) != 0,
                .baseline_status = try colStr(a, sq, 2),
                .total_mutants = colInt(sq, 3) orelse 0,
                .killed_mutants = colInt(sq, 4) orelse 0,
                .survived_mutants = colInt(sq, 5) orelse 0,
                .crashed_mutants = colInt(sq, 6) orelse 0,
                .errored_mutants = colInt(sq, 7) orelse 0,
                .mutation_score_pct = colReal(sq, 8),
                .paired_target_name = try colStr(a, sq, 9),
            };
        }
    }
    if ((std.mem.eql(u8, t.kind, "model_mutants") or std.mem.eql(u8, t.kind, "fuzz_mutants")) and caps.has_mutant_results) {
        const mq = try database.prepare(
            "SELECT slot,name,outcome,kill_kind,primary_rule,phase,witness_text,error_message " ++
                "FROM mutant_results WHERE target_id=?1 ORDER BY slot",
        );
        defer mq.finalize();
        try mq.bindInt(1, tid);
        var list: std.ArrayList(MutantItemRow) = .empty;
        while (try mq.step() == .row) {
            try list.append(a, .{
                .slot = colInt(mq, 0) orelse 0,
                .name = (try colStr(a, mq, 1)) orelse "",
                .outcome = (try colStr(a, mq, 2)) orelse "",
                .kill_kind = try colStr(a, mq, 3),
                .primary_rule = try colStr(a, mq, 4),
                .phase = try colStr(a, mq, 5),
                .witness_text = try colStr(a, mq, 6),
                .error_message = try colStr(a, mq, 7),
            });
        }
        t.mutant_results = list.items;
    }

    if (std.mem.eql(u8, t.kind, "bench_workload") or std.mem.eql(u8, t.kind, "bench_scenario")) {
        {
            const cq = try database.prepare(
                "SELECT label,failed_stage,failed_reason FROM bench_cases WHERE target_id=?1 AND probe_seq=0 AND failed_stage IS NOT NULL ORDER BY case_index",
            );
            defer cq.finalize();
            try cq.bindInt(1, tid);
            var list: std.ArrayList(BenchCaseFailRow) = .empty;
            while (try cq.step() == .row) {
                try list.append(a, .{
                    .label = (try colStr(a, cq, 0)) orelse "",
                    .failed_stage = (try colStr(a, cq, 1)) orelse "",
                    .failed_reason = try colStr(a, cq, 2),
                });
            }
            t.bench_failed_cases = list.items;
        }
        {
            const fq = try database.prepare(
                "SELECT axis_name,metric,points,exponent,r2,class,unsettled_reason,max_growth_declared,max_growth_over " ++
                    "FROM bench_growth_fits WHERE target_id=?1 ORDER BY fit_id",
            );
            defer fq.finalize();
            try fq.bindInt(1, tid);
            var list: std.ArrayList(BenchFitRow) = .empty;
            while (try fq.step() == .row) {
                try list.append(a, .{
                    .axis_name = (try colStr(a, fq, 0)) orelse "",
                    .metric = (try colStr(a, fq, 1)) orelse "",
                    .points = colInt(fq, 2) orelse 0,
                    .exponent = colReal(fq, 3),
                    .r2 = colReal(fq, 4),
                    .class = (try colStr(a, fq, 5)) orelse "",
                    .unsettled_reason = try colStr(a, fq, 6),
                    .max_growth_declared = try colStr(a, fq, 7),
                    .max_growth_over = (colInt(fq, 8) orelse 0) != 0,
                });
            }
            t.bench_fits = list.items;
        }
    }

    try classifyTarget(a, &t);
    return t;
}

fn classifyTarget(a: Allocator, t: *TargetReportData) !void {
    var caveats: std.ArrayList([]const u8) = .empty;
    for (t.notes) |n| {
        if (!std.mem.eql(u8, n.severity, "info") or std.mem.eql(u8, n.trust_level, "caveat") or std.mem.eql(u8, n.trust_level, "degraded")) {
            if (n.code.len > 0) try caveats.append(a, n.code);
        }
    }
    if (t.dead_events.len > 0) try caveats.append(a, "dead_events");
    if (std.mem.eql(u8, t.status, "passed_bounded")) try caveats.append(a, "passed_bounded");
    if (t.fuzz_tick) |ft| {
        if (ft.attempted > 0 and (ft.decode_rejected + ft.property_rejected) * 10 > ft.attempted * 9) {
            try caveats.append(a, "high_rejection_rate");
        }
    }
    if (t.machine_busy) try caveats.append(a, "machine_busy");
    if (t.sentinel_drift) |sd| if (@abs(sd) > 0.05) try caveats.append(a, "sentinel_drift");
    t.caveat_codes = caveats.items;

    t.priority = if (std.mem.eql(u8, t.status, "error"))
        1
    else if (std.mem.eql(u8, t.status, "finding"))
        2
    else if (std.mem.eql(u8, t.status, "inconclusive"))
        3
    else if (std.mem.eql(u8, t.status, "passed_bounded") or
        std.mem.eql(u8, t.trust_level, "caveat") or
        std.mem.eql(u8, t.trust_level, "degraded") or
        caveats.items.len > 0)
        4
    else
        5;

    if (std.mem.eql(u8, t.kind, "solve")) {
        var first_bad: ?[]const u8 = null;
        var has_platform = false;
        var has_spec = false;
        var has_gave_up = false;
        for (t.solve_claims) |c| {
            const bad = !std.mem.eql(u8, c.verdict, "Proved") and !std.mem.eql(u8, c.verdict, "Found") and !std.mem.eql(u8, c.verdict, "Listed") and
                !(std.mem.eql(u8, c.verdict, "None") and !std.mem.eql(u8, c.expect_mode orelse "", "Satisfiable"));
            if (bad and first_bad == null) first_bad = c.verdict;
            if (std.mem.eql(u8, c.verdict, "Disagreement") or std.mem.eql(u8, c.verdict, "InvalidProof")) has_platform = true;
            if (c.vacuous or std.mem.eql(u8, c.verdict, "Vacuous") or std.mem.eql(u8, c.verdict, "Problem") or
                (std.mem.eql(u8, c.verdict, "None") and std.mem.eql(u8, c.expect_mode orelse "", "Satisfiable"))) has_spec = true;
            if (std.mem.eql(u8, c.verdict, "GaveUp")) has_gave_up = true;
        }
        t.failure_mode = first_bad orelse t.status;
        t.repair_class = if (has_platform)
            "platform_defect"
        else if (has_spec)
            "spec_or_invariant_defect"
        else if (has_gave_up)
            "resource_or_horizon_ceiling"
        else if (caveatHasCode(caveats.items, "solve_certify_budget_exceeded"))
            "artifact_or_environment_drift"
        else
            "code_defect";
        return;
    }

    if (std.mem.eql(u8, t.kind, "model_mutants") or std.mem.eql(u8, t.kind, "fuzz_mutants")) {
        const survived = if (t.mutant_summary) |ms| ms.survived_mutants > 0 else std.mem.eql(u8, t.status, "finding");
        t.failure_mode = if (t.mutant_summary) |ms| (if (!ms.baseline_ok) "baseline_failed" else if (ms.survived_mutants > 0) "survived_mutants" else t.status) else t.status;
        t.repair_class = if (survived or std.mem.eql(u8, t.status, "finding") or std.mem.eql(u8, t.status, "inconclusive"))
            "spec_or_invariant_defect"
        else if (caveatHasCode(caveats.items, "fuzz_build_required_for_mutant_exploration"))
            "artifact_or_environment_drift"
        else
            "spec_or_invariant_defect";
        return;
    }

    if (std.mem.eql(u8, t.kind, "model_explore")) {
        const mv = if (t.model_run) |mr| mr.verdict else t.status;
        const me = if (t.model_run) |mr| mr.extent orelse "" else "";
        t.failure_mode = mv;
        if (std.mem.eql(u8, mv, "Broken") or std.mem.eql(u8, mv, "Stuck") or std.mem.eql(u8, mv, "WeakProgressWitness")) {
            t.repair_class = "spec_or_invariant_defect";
        } else if (std.mem.eql(u8, t.status, "inconclusive") and std.mem.eql(u8, mv, "GaveUp")) {
            t.repair_class = "resource_or_horizon_ceiling";
        } else if (std.mem.eql(u8, t.status, "inconclusive") and std.mem.eql(u8, me, "Bounded")) {
            t.repair_class = "search_or_generator_blind_spot";
        } else if (std.mem.eql(u8, t.status, "inconclusive")) {
            t.repair_class = "spec_or_invariant_defect";
        } else if (std.mem.eql(u8, t.status, "passed_bounded")) {
            t.repair_class = "resource_or_horizon_ceiling";
        } else if ((std.mem.eql(u8, t.status, "verified") or std.mem.eql(u8, t.status, "improved")) and t.dead_events.len > 0) {
            t.repair_class = "spec_or_invariant_defect";
            t.failure_mode = "dead_events";
        } else {
            t.repair_class = "code_defect";
        }
        return;
    }

    if (std.mem.eql(u8, t.kind, "fuzz")) {
        if (t.fuzz_findings.len > 0) {
            t.failure_mode = t.fuzz_findings[0].finding_kind;
        } else if (t.fuzz_failed_examples.len > 0) {
            t.failure_mode = t.fuzz_failed_examples[0].finding_kind orelse t.fuzz_failed_examples[0].outcome;
        } else if (caveatHasCode(caveats.items, "high_rejection_rate")) {
            t.failure_mode = "high_rejection_rate";
        } else if (caveatHasCode(caveats.items, "fuzz_build_required")) {
            t.failure_mode = "fuzz_build_required";
        } else t.failure_mode = t.status;

        if (std.mem.eql(u8, t.status, "inconclusive") or caveatHasCode(caveats.items, "high_rejection_rate")) {
            t.repair_class = "search_or_generator_blind_spot";
        } else if (std.mem.eql(u8, t.failure_mode, "timeout") or std.mem.eql(u8, t.failure_mode, "oom")) {
            t.repair_class = "resource_or_horizon_ceiling";
        } else if (std.mem.eql(u8, t.failure_mode, "decode_failed") or caveatHasCode(caveats.items, "saved_example_drift") or caveatHasCode(caveats.items, "fuzz_build_required")) {
            t.repair_class = "artifact_or_environment_drift";
        } else {
            t.repair_class = "code_defect";
        }
        return;
    }

    if (std.mem.eql(u8, t.kind, "bench_workload") or std.mem.eql(u8, t.kind, "bench_scenario")) {
        var over = false;
        var unsettled = false;
        for (t.bench_fits) |f| {
            if (f.max_growth_over) over = true;
            if (f.unsettled_reason != null) unsettled = true;
        }
        var setup_fail = false;
        for (t.bench_failed_cases) |c| if (std.mem.eql(u8, c.failed_stage, "setup")) {
            setup_fail = true;
        };
        t.failure_mode = if (t.bench_failed_cases.len > 0)
            "bench_case_failed"
        else if (over)
            "max_growth_exceeded"
        else if (t.machine_busy)
            "machine_busy"
        else if (t.sentinel_drift != null and @abs(t.sentinel_drift.?) > 0.05)
            "sentinel_drift"
        else if (unsettled)
            "unsettled_growth_fit"
        else
            t.status;
        t.repair_class = if (t.machine_busy or (t.sentinel_drift != null and @abs(t.sentinel_drift.?) > 0.05) or caveatHasCode(caveats.items, "instrumented"))
            "artifact_or_environment_drift"
        else if (setup_fail)
            "spec_or_invariant_defect"
        else if (std.mem.eql(u8, t.status, "finding"))
            "code_defect"
        else
            "resource_or_horizon_ceiling";
        return;
    }

    t.failure_mode = t.status;
    t.repair_class = if (std.mem.eql(u8, t.trust_level, "degraded") or std.mem.eql(u8, t.trust_level, "caveat"))
        "artifact_or_environment_drift"
    else
        "code_defect";
}

fn caveatHasCode(codes: []const []const u8, wanted: []const u8) bool {
    for (codes) |c| if (std.mem.eql(u8, c, wanted)) return true;
    return false;
}

fn targetExitCode(status: []const u8) u8 {
    if (std.mem.eql(u8, status, "verified") or std.mem.eql(u8, status, "passed_bounded") or std.mem.eql(u8, status, "improved")) return 0;
    if (std.mem.eql(u8, status, "error")) return 2;
    return 1;
}

fn renderModelStep(doc: *agent.Doc, step: ModelTraceStepRow) void {
    const ev = step.event_name orelse "<init>";
    doc.p("    [{d}] {s} ({s}) -> state={s}", .{
        step.step_idx,
        ev,
        step.trace_purpose,
        agent.cut(step.state_after_json, 160),
    });
    if (step.diff_json.len > 2 and !std.mem.eql(u8, step.diff_json, "{}")) {
        doc.p(" diff={s}", .{agent.cut(step.diff_json, 120)});
    }
    doc.raw("\n");
}

fn renderModelFindings(doc: *agent.Doc, a: Allocator, t: TargetReportData) void {
    if (t.model_run) |mr| {
        doc.p("- model: mode `{s}` | verdict `{s}`", .{ mr.mode, mr.verdict });
        if (mr.extent) |ext| doc.p(" ({s})", .{ext});
        if (mr.max_depth_reached) |d| doc.p(" | depth {d}", .{d});
        if (mr.depth_limit) |dl| doc.p("/{s}", .{dl});
        if (mr.k_bound) |kb| doc.p(" | k_bound {d}", .{kb});
        if (mr.actions_checked) |ac| doc.p(" | actions_checked {d}", .{ac});
        if (mr.total_states) |s| doc.p(" | states {d}", .{s});
        if (mr.total_steps) |s| doc.p(" | steps {d}", .{s});
        if (mr.cycle_start_step) |cs| doc.p(" | cycle_start_step {d}", .{cs});
        if (mr.bounded_reason) |br| if (!std.mem.eql(u8, br, "None")) doc.p(" | bounded_reason `{s}`", .{br});
        if (mr.por_disabled_reason) |pr| if (pr.len > 0) doc.p(" | por_disabled `{s}`", .{pr});
        if (mr.dedup_mode) |dm| if (dm.len > 0) doc.p(" | dedup `{s}`", .{dm});
        if (mr.outside_rejects) |orj| if (orj > 0) doc.p(" | outside_rejects {d}", .{orj});
        doc.raw("\n");
    }

    for (t.model_rules) |r| {
        if (r.blamed or !std.mem.eql(u8, r.verdict, "held")) {
            doc.p("- rule `{s}` ({s}): {s}", .{ r.name, r.rule_kind, r.verdict });
            if (r.hit_count) |h| doc.p(" (hits={d})", .{h});
            doc.raw("\n");
        }
    }

    if (t.dead_events.len > 0) {
        doc.p("- dead events (never enabled): `{s}`\n", .{tryJoinSlice(a, t.dead_events, 12)});
    }

    if (t.model_trace_steps.len > 0) {
        const first_trace_id = t.model_trace_steps[0].trace_id;
        var steps: std.ArrayList(ModelTraceStepRow) = .empty;
        for (t.model_trace_steps) |st| {
            if (st.trace_id == first_trace_id) steps.append(a, st) catch {};
        }
        const cycle_start = if (t.model_run) |mr| mr.cycle_start_step else null;
        if (cycle_start) |cs| {
            doc.p("- lasso counterexample (repeating cycle begins at step {d}):\n", .{cs});
            var stem_evs: std.ArrayList([]const u8) = .empty;
            var cycle_evs: std.ArrayList([]const u8) = .empty;
            for (steps.items, 0..) |st, idx| {
                if (idx < 8 or idx + 4 >= steps.items.len) {
                    renderModelStep(doc, st);
                } else if (idx == 8) {
                    doc.p("    ... ({d} middle steps omitted)\n", .{steps.items.len - 12});
                }
                if (st.step_idx > 0) if (st.event_name) |ev| {
                    if (st.step_idx < cs or std.mem.eql(u8, st.trace_purpose, "lasso_stem")) {
                        stem_evs.append(a, ev) catch {};
                    } else {
                        cycle_evs.append(a, ev) catch {};
                    }
                };
            }
            doc.p("  - stem: [{s}] | cycle: [{s}] (loops back to step {d})\n", .{
                tryJoinSlice(a, stem_evs.items, 16),
                tryJoinSlice(a, cycle_evs.items, 16),
                cs,
            });
        } else {
            doc.raw("- counterexample / trace:\n");
            var evs: std.ArrayList([]const u8) = .empty;
            for (steps.items, 0..) |st, idx| {
                if (idx < 8 or idx + 4 >= steps.items.len) {
                    renderModelStep(doc, st);
                } else if (idx == 8) {
                    doc.p("    ... ({d} middle steps omitted)\n", .{steps.items.len - 12});
                }
                if (st.step_idx > 0) if (st.event_name) |ev| evs.append(a, ev) catch {};
            }
            if (evs.items.len > 0) {
                doc.p("- Model.replay snippet: `Model.replay(machine, [{s}])`\n", .{tryJoinSlice(a, evs.items, 16)});
            }
        }
    }

    if (t.model_run) |mr| {
        if (std.mem.eql(u8, mr.verdict, "NotInductive") or std.mem.eql(u8, mr.verdict, "Stuck") or std.mem.eql(u8, mr.verdict, "Broken")) {
            doc.raw("- disambiguation: check whether the state is reachable from `init` via `Model.explore_target`/`Model.walk_target`; if reachable, fix the transition bug; if unreachable, strengthen `Model.always` or raise `max_k` in `prove_k_inductive_target`\n");
        } else if (std.mem.eql(u8, mr.verdict, "Crashed")) {
            doc.raw("- diagnosis: recovered pre-crash snapshot from shared-memory Health breadcrumb; inspect the crashing transition/event above\n");
        } else if (std.mem.eql(u8, t.status, "passed_bounded")) {
            doc.raw("- diagnosis: bounded symbolic check held up to `k_bound` only; increase depth or switch to `prove_inductive_target`/`prove_k_inductive_target` for an unbounded proof\n");
        }
    }

    if (t.solve_claims.len > 0) {
        renderSolveClaimsDetails(doc, a, t.solve_claims);
    }
}

fn renderSolveClaimsDetails(doc: *agent.Doc, a: Allocator, claims: []const SolveClaimRow) void {
    _ = a;
    for (claims) |c| {
        const is_ok = (std.mem.eql(u8, c.verdict, "Proved") or std.mem.eql(u8, c.verdict, "Found") or std.mem.eql(u8, c.verdict, "Listed") or
            (std.mem.eql(u8, c.verdict, "None") and !std.mem.eql(u8, c.expect_mode orelse "", "Satisfiable"))) and !c.vacuous;
        doc.p("- claim `{s}` ({s}): verdict `{s}`", .{ c.name, c.query_kind, c.verdict });
        if (c.expect_mode) |em| doc.p(" [expect={s}]", .{em});
        if (c.vacuous) doc.raw(" [VACUOUS]");
        if (c.certified) {
            if (c.proof_steps) |ps| doc.p(" [DRUP-certified: {d} steps]", .{ps}) else doc.raw(" [DRUP-certified]");
        }
        if (c.clauses) |cl| doc.p(" | clauses={d}", .{cl});
        if (c.conflicts) |cf| doc.p(" | conflicts={d}/{s}", .{ cf, c.conflict_budget });
        if (c.wall_ns) |wn| doc.p(" | wall={d:.2}ms", .{@as(f64, @floatFromInt(wn)) / 1e6});
        doc.raw("\n");

        if (c.error_message) |em| doc.p("  - error: {s}\n", .{em});
        if (c.unsat_core_json) |uc| doc.p("  - unsat_core: `{s}`\n", .{agent.cut(uc, 300)});
        if (c.dropped_hypotheses_json) |dh| doc.p("  - dropped_hypotheses: `{s}`\n", .{agent.cut(dh, 300)});
        if (c.diagnostic_json) |dj| doc.p("  - diagnostic: `{s}`\n", .{agent.cut(dj, 300)});

        if (!is_ok or c.unsat_core_json != null or c.fault_nodes.len > 0) {
            if (c.blast_ops.len > 0) {
                const top = c.blast_ops[0];
                const total_clauses = @max(c.clauses orelse 0, 1);
                var nl_clauses: i64 = 0;
                for (c.blast_ops) |op| {
                    if (std.mem.eql(u8, op.op_name, "multiply") or std.mem.eql(u8, op.op_name, "divide") or std.mem.eql(u8, op.op_name, "remainder")) {
                        nl_clauses += op.clauses_added;
                    }
                }
                const pct = @as(f64, @floatFromInt(top.clauses_added)) * 100.0 / @as(f64, @floatFromInt(total_clauses));
                doc.p("  - top blast op: `{s}` ({d}-bit, count={d}, clauses={d}, {d:.1}% of clauses)\n", .{
                    top.op_name,
                    top.width_bits,
                    top.op_count,
                    top.clauses_added,
                    pct,
                });
                if (std.mem.eql(u8, c.verdict, "GaveUp")) {
                    if (nl_clauses * 100 >= total_clauses * 40) {
                        doc.raw("  - bottleneck: nonlinear arithmetic blowup (>=40% clauses); narrow integer bit-widths or factor constant expressions\n");
                    } else if ((c.clauses orelse 0) > 50_000) {
                        doc.raw("  - bottleneck: unshared DAG expansion (>50k clauses); bind repeated subexpressions with `.shared()` or `let`\n");
                    }
                    if ((c.conflicts orelse 0) >= 5000) {
                        if (c.wall_ns) |wn| if (wn > 0) {
                            const rate = (@as(f64, @floatFromInt(c.conflicts.?)) * 1e9) / @as(f64, @floatFromInt(wn));
                            if (rate < 200.0) {
                                doc.p("  - solver throughput is {d:.0} conflicts/s (<200/s): compile and run with `--opt=speed`\n", .{rate});
                            }
                        };
                    }
                }
            }
            for (c.fault_nodes, 0..) |fn_row, idx| {
                if (idx >= 4) break;
                doc.p("  - fault origin: node #{d} `{s}` ({s}, defined={}, holds={s}, val={s})\n", .{
                    fn_row.node_id,
                    fn_row.label,
                    fn_row.op_name,
                    fn_row.defined,
                    if (fn_row.claim_holds) |ch| (if (ch != 0) "true" else "false") else "undef",
                    fn_row.value_u64 orelse "?",
                });
            }
            if (c.variables.len > 0) {
                doc.raw("  - witness assignment: ");
                const vlimit = @min(c.variables.len, 10);
                for (c.variables[0..vlimit], 0..) |v, idx| {
                    doc.p("{s}{s}={s}", .{ if (idx == 0) "" else ", ", v.name, v.value_u64 orelse "?" });
                    if (v.boundary_tag) |bt| if (bt.len > 0) doc.p("({s})", .{bt});
                }
                if (c.variables.len > vlimit) doc.p(" (+{d} more)", .{c.variables.len - vlimit});
                doc.raw("\n");
            }
        }
    }
}

fn renderMutantFindings(doc: *agent.Doc, ms_opt: ?MutantSummaryRow, rows: []const MutantItemRow) void {
    if (ms_opt) |ms| {
        doc.p("- mutants ({s}): baseline_ok={} ({s}) | killed {d}/{d}", .{
            ms.mode,
            ms.baseline_ok,
            ms.baseline_status orelse "?",
            ms.killed_mutants,
            ms.total_mutants,
        });
        if (ms.mutation_score_pct) |pct| doc.p(" ({d:.1}%)", .{pct});
        doc.p(" | survived={d}, crashed={d}, errored={d}", .{ ms.survived_mutants, ms.crashed_mutants, ms.errored_mutants });
        if (ms.paired_target_name) |pn| doc.p(" | paired_spec=`{s}`", .{pn});
        doc.raw("\n");
    }
    var killed_preview: usize = 0;
    for (rows) |r| {
        const survived = std.mem.eql(u8, r.outcome, "Survived");
        const err_or_inc = std.mem.eql(u8, r.outcome, "Error") or std.mem.eql(u8, r.outcome, "Inconclusive");
        if (survived or err_or_inc) {
            doc.p("- mutant #{d} `{s}`: **{s}** (phase={s})", .{ r.slot, r.name, r.outcome, r.phase orelse "?" });
            if (r.error_message) |em| doc.p(" — {s}", .{agent.cut(em, 160)});
            doc.raw("\n");
        } else if (killed_preview < 6) {
            killed_preview += 1;
            doc.p("- mutant #{d} `{s}`: {s} ({s}", .{ r.slot, r.name, r.outcome, r.kill_kind orelse "?" });
            if (r.primary_rule) |pr| doc.p(", rule `{s}`", .{pr});
            doc.raw(")");
            if (r.witness_text) |wt| doc.p(" witness `{s}`", .{agent.cut(wt, 120)});
            doc.raw("\n");
        }
    }
}

fn tryJoinSlice(a: Allocator, items: []const []const u8, limit: usize) []const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (items, 0..) |it, idx| {
        if (idx == limit) {
            buf.print(a, ", ... (+{d} more)", .{items.len - limit}) catch {};
            break;
        }
        buf.print(a, "{s}{s}", .{ if (idx == 0) "" else ", ", it }) catch {};
    }
    return buf.items;
}

pub fn renderSuiteReport(a: Allocator, database: db.Database, db_path: []const u8, exe_hint: []const u8, opts: ReportOptions) ![]const u8 {
    const caps = try detectSchema(database);
    const meta: RunMetaRow = blk: {
        const mq = try database.prepare(
            "SELECT schema_version,status,command,executable,instrumented,headline_metric,counter_backend FROM run_meta WHERE id=1",
        );
        defer mq.finalize();
        if (try mq.step() != .row) return error.UnsupportedSchema;
        break :blk .{
            .schema_version = (try colStr(a, mq, 0)) orelse "unknown",
            .status = (try colStr(a, mq, 1)) orelse "unknown",
            .command = (try colStr(a, mq, 2)) orelse "",
            .executable = try colStr(a, mq, 3),
            .instrumented = (colInt(mq, 4) orelse 0) != 0,
            .headline_metric = (try colStr(a, mq, 5)) orelse "ns",
            .counter_backend = (try colStr(a, mq, 6)) orelse "none",
        };
    };

    const exe = if (meta.executable) |me| (if (me.len > 0) me else exe_hint) else exe_hint;

    var global_notes: std.ArrayList(NoteRow) = .empty;
    {
        const gq = try database.prepare("SELECT severity,code,message FROM notes WHERE target_id IS NULL ORDER BY note_id");
        defer gq.finalize();
        while (try gq.step() == .row) {
            const sev = (try colStr(a, gq, 0)) orelse "info";
            try global_notes.append(a, .{
                .severity = sev,
                .code = (try colStr(a, gq, 1)) orelse "",
                .trust_level = if (std.mem.eql(u8, sev, "caveat")) "caveat" else "full",
                .message = (try colStr(a, gq, 2)) orelse "",
            });
        }
    }

    var targets_list: std.ArrayList(TargetReportData) = .empty;
    {
        const tq = if (opts.target != null)
            try database.prepare(
                "SELECT target_id,seq_order,name,kind,module_hint,status,trust_level,summary_line,duration_ms,validity_json " ++
                    "FROM targets WHERE name=?1 ORDER BY seq_order",
            )
        else
            try database.prepare(
                "SELECT target_id,seq_order,name,kind,module_hint,status,trust_level,summary_line,duration_ms,validity_json " ++
                    "FROM targets ORDER BY seq_order",
            );
        defer tq.finalize();
        if (opts.target) |wanted| try tq.bindText(1, wanted);
        while (try tq.step() == .row) {
            try targets_list.append(a, try loadTargetData(a, database, caps, tq));
        }
        if (opts.target != null and targets_list.items.len == 0) return error.NoMatchingTargets;
    }

    var queue: std.ArrayList(TargetReportData) = .empty;
    var passed: std.ArrayList(TargetReportData) = .empty;
    var n_verified: usize = 0;
    var n_bounded: usize = 0;
    var n_improved: usize = 0;
    var n_finding: usize = 0;
    var n_inconclusive: usize = 0;
    var n_error: usize = 0;
    var exit_code: u8 = 0;

    var has_degraded = false;
    var has_caveat = false;
    var trust_codes: std.ArrayList([]const u8) = .empty;
    var repair_classes: std.ArrayList([]const u8) = .empty;

    for (global_notes.items) |gn| {
        if (!std.mem.eql(u8, gn.severity, "info")) {
            has_caveat = true;
            if (gn.code.len > 0 and !caveatHasCode(trust_codes.items, gn.code)) try trust_codes.append(a, gn.code);
        }
    }

    for (targets_list.items) |t| {
        exit_code = @max(exit_code, targetExitCode(t.status));
        if (std.mem.eql(u8, t.status, "verified")) n_verified += 1 else if (std.mem.eql(u8, t.status, "passed_bounded")) n_bounded += 1 else if (std.mem.eql(u8, t.status, "improved")) n_improved += 1 else if (std.mem.eql(u8, t.status, "finding")) n_finding += 1 else if (std.mem.eql(u8, t.status, "inconclusive")) n_inconclusive += 1 else if (std.mem.eql(u8, t.status, "error")) n_error += 1;

        if (std.mem.eql(u8, t.trust_level, "degraded")) has_degraded = true else if (std.mem.eql(u8, t.trust_level, "caveat")) has_caveat = true;
        for (t.caveat_codes) |cc| {
            has_caveat = true;
            if (!caveatHasCode(trust_codes.items, cc)) try trust_codes.append(a, cc);
        }

        if (t.priority <= 4) {
            try queue.append(a, t);
            if (!caveatHasCode(repair_classes.items, t.repair_class)) try repair_classes.append(a, t.repair_class);
        } else {
            try passed.append(a, t);
        }
    }

    std.mem.sort(TargetReportData, queue.items, {}, struct {
        fn lessThan(_: void, lhs: TargetReportData, rhs: TargetReportData) bool {
            if (lhs.priority != rhs.priority) return lhs.priority < rhs.priority;
            return lhs.seq_order < rhs.seq_order;
        }
    }.lessThan);

    if (opts.format == .json) {
        return try std.json.Stringify.valueAlloc(a, .{
            .schema_version = meta.schema_version,
            .database = db_path,
            .command = opts.command,
            .status = meta.status,
            .exit_code = exit_code,
            .instrumented = meta.instrumented,
            .trust = if (has_degraded) "degraded" else if (has_caveat) "caveat" else "full",
            .caveat_codes = trust_codes.items,
            .repair_classes = repair_classes.items,
            .counts = .{
                .total = targets_list.items.len,
                .verified = n_verified,
                .passed_bounded = n_bounded,
                .improved = n_improved,
                .finding = n_finding,
                .inconclusive = n_inconclusive,
                .@"error" = n_error,
            },
            .global_notes = global_notes.items,
            .repair_queue = queue.items,
            .passed = passed.items,
        }, .{ .whitespace = .indent_2 });
    }

    var doc = agent.Doc.init(a);
    const subject = opts.target orelse std.fs.path.basename(db_path);
    doc.p("# roc-star {s}: {s}\n", .{ opts.command, subject });
    doc.p("verdict: {s} (exit {d}): {d} target(s) ({d} verified, {d} bounded, {d} improved, {d} finding, {d} inconclusive, {d} error)\n", .{
        meta.status,
        exit_code,
        targets_list.items.len,
        n_verified,
        n_bounded,
        n_improved,
        n_finding,
        n_inconclusive,
        n_error,
    });
    if (has_degraded) {
        doc.p("trust: degraded ({s})\n", .{tryJoinSlice(a, trust_codes.items, 12)});
    } else if (has_caveat) {
        doc.p("trust: caveat ({s})\n", .{tryJoinSlice(a, trust_codes.items, 12)});
    } else {
        doc.raw("trust: full\n");
    }
    doc.p("repair_classes: {s}\n", .{if (repair_classes.items.len == 0) "none" else tryJoinSlice(a, repair_classes.items, 12)});
    doc.p("schema: {s} | db: {s} | instrumented: {s} | metric: {s}\n", .{
        meta.schema_version,
        db_path,
        if (meta.instrumented) "yes" else "no",
        meta.headline_metric,
    });

    doc.section("Findings");
    if (queue.items.len == 0) {
        doc.raw("None.\n");
    } else {
        for (queue.items, 1..) |t, idx| {
            doc.p("\n### {d}. [{s}] {s} ({s}): {s}\n", .{ idx, t.repair_class, t.name, t.kind, t.failure_mode });
            doc.p("- where: status `{s}` | trust `{s}`", .{ t.status, t.trust_level });
            if (t.module_hint) |mh| doc.p(" | module `{s}`", .{mh});
            if (t.duration_ms) |dm| doc.p(" | {d} ms", .{dm});
            doc.raw("\n");
            if (t.summary_line) |sl| doc.p("- summary: {s}\n", .{sl});

            if (std.mem.eql(u8, t.kind, "model_explore")) {
                renderModelFindings(&doc, a, t);
            } else if (std.mem.eql(u8, t.kind, "solve")) {
                renderSolveClaimsDetails(&doc, a, t.solve_claims);
            } else if (std.mem.eql(u8, t.kind, "model_mutants") or std.mem.eql(u8, t.kind, "fuzz_mutants")) {
                renderMutantFindings(&doc, t.mutant_summary, t.mutant_results);
            } else if (std.mem.eql(u8, t.kind, "fuzz")) {
                if (t.fuzz_tick) |ft| {
                    doc.p("- fuzz stats: attempted={d}, accepted={d}, decode_rejected={d}, property_rejected={d}, goals_reached={d}", .{
                        ft.attempted,
                        ft.accepted,
                        ft.decode_rejected,
                        ft.property_rejected,
                        ft.goals_reached,
                    });
                    if (t.model_run) |mr| if (mr.outside_rejects) |orj| doc.p(", model_outside={d}", .{orj});
                    if (ft.cov_edges) |ce| doc.p(", cov_edges={d}", .{ce});
                    doc.raw("\n");
                }
                if (t.fuzz_unreached_goals.len > 0) {
                    doc.p("- unreached required goals: `{s}`\n", .{tryJoinSlice(a, t.fuzz_unreached_goals, 12)});
                }
                for (t.fuzz_failed_examples) |ex| {
                    doc.p("- example `{s}`: {s}", .{ ex.name, ex.outcome });
                    if (ex.finding_kind) |fk| doc.p(" ({s})", .{fk});
                    doc.raw("\n");
                }
                for (t.fuzz_findings) |ff| {
                    doc.p("- finding `{s}`: {s} (bytes={d}", .{ ff.finding_kind, ff.message, ff.original_bytes });
                    if (ff.minimized_bytes) |mb| doc.p(" -> {d}", .{mb});
                    if (ff.witness_sha256) |sha| doc.p(", witness={s}", .{sha[0..@min(sha.len, 16)]});
                    doc.raw(")\n");
                    if (ff.witness_shown) |ws| {
                        doc.raw("  - shown witness:\n");
                        doc.block("    ", ws, 8, 240);
                    }
                    if (ff.breadcrumbs_json) |bc| if (bc.len > 2 and !std.mem.eql(u8, bc, "[]")) {
                        doc.p("  - breadcrumbs: `{s}`\n", .{agent.cut(bc, 240)});
                    };
                }
                for (t.fuzz_failed_trace_rules, 0..) |tr, ridx| {
                    if (ridx >= 6) break;
                    doc.p("- failed trace rule ({s}) in `{s}`: `{s}`", .{ tr.rule_kind, tr.region_name, tr.arg_a });
                    if (tr.expected_count) |ec| {
                        doc.p(" expected={d} observed={d}\n", .{ ec, tr.observed_a });
                    } else if (tr.arg_b) |ab| {
                        doc.p(" ({d}) vs `{s}` ({d})\n", .{ tr.observed_a, ab, tr.observed_b });
                    } else {
                        doc.p(" observed={d}\n", .{tr.observed_a});
                    }
                }
            } else if (std.mem.eql(u8, t.kind, "bench_workload") or std.mem.eql(u8, t.kind, "bench_scenario")) {
                for (t.bench_failed_cases) |bc| {
                    doc.p("- failed bench case `{s}` in {s}: {s}\n", .{ bc.label, bc.failed_stage, bc.failed_reason orelse "failed" });
                }
                for (t.bench_fits) |bf| {
                    if (bf.max_growth_over or bf.unsettled_reason != null) {
                        doc.p("- growth fit `{s}`/{s}: class=`{s}`", .{ bf.axis_name, bf.metric, bf.class });
                        if (bf.exponent) |e| doc.p(" size^{d:.2}", .{e});
                        if (bf.r2) |r2| doc.p(" (r2={d:.2}, pts={d})", .{ r2, bf.points });
                        if (bf.max_growth_declared) |mg| doc.p(" | ceiling={s} over={}", .{ mg, bf.max_growth_over });
                        if (bf.unsettled_reason) |ur| doc.p(" | unsettled: {s}", .{ur});
                        doc.raw("\n");
                    }
                }
                if (t.machine_busy) doc.raw("- validity warning: host machine was busy during measurement\n");
                if (t.sentinel_drift) |sd| if (@abs(sd) > 0.05) {
                    doc.p("- validity warning: sentinel_drift={d:.1}% (exceeds 5% threshold)\n", .{sd * 100.0});
                };
            }

            for (t.notes) |n| {
                if (!std.mem.eql(u8, n.severity, "info")) {
                    doc.p("- note [{s}] `{s}`: {s}\n", .{ n.severity, n.code, n.message });
                }
            }

            const qexe = agent.shellWord(a, exe);
            const qtarg = agent.targetWord(a, t.name);
            if (std.mem.eql(u8, t.kind, "fuzz")) {
                doc.p("- verify_fix: `{s} {s} check --agent`\n", .{ qexe, qtarg });
            } else if (std.mem.eql(u8, t.kind, "bench_workload") or std.mem.eql(u8, t.kind, "bench_scenario")) {
                doc.p("- verify_fix: `{s} bench {s} --agent`\n", .{ qexe, agent.shellWord(a, t.name) });
            } else {
                doc.p("- verify_fix: `{s} suite {s} --agent`\n", .{ qexe, qtarg });
            }
        }
    }

    doc.section("Limits");
    var any_limit = false;
    for (global_notes.items) |gn| {
        if (!std.mem.eql(u8, gn.severity, "info") or std.mem.eql(u8, gn.code, "macos_pmu_kernel_scope") or std.mem.eql(u8, gn.code, "no_pmu")) {
            any_limit = true;
            doc.p("- `{s}`: {s}\n", .{ gn.code, gn.message });
        }
    }
    if (!meta.instrumented) {
        any_limit = true;
        doc.raw("- suite binary was built without `--fuzz`; `fuzz` and `fuzz_mutants` checked examples/corpus only\n");
    }
    if (n_bounded > 0) {
        any_limit = true;
        doc.p("- {d} target(s) reported `passed_bounded`: holds only up to the finite bound (`k_bound`/`depth_limit`), not an unbounded proof\n", .{n_bounded});
    }
    if (!any_limit) doc.raw("- none\n");

    if (passed.items.len > 0) {
        doc.section("Passed");
        for (passed.items, 0..) |p_t, idx| {
            if (idx >= 24) {
                doc.p("- ... ({d} more passed targets)\n", .{passed.items.len - idx});
                break;
            }
            doc.p("- `{s}` ({s}): {s}\n", .{ p_t.name, p_t.kind, p_t.summary_line orelse p_t.status });
        }
    }

    doc.section("Next commands");
    const qexe = agent.shellWord(a, exe);
    const qdb = agent.shellWord(a, db_path);
    doc.command("re-run suite (agent)", try std.fmt.allocPrint(a, "{s} suite --agent", .{qexe}));
    doc.command("inspect saved report JSON", try std.fmt.allocPrint(a, "{s} report {s} --format=json", .{ qexe, qdb }));
    doc.command("open browser report", try std.fmt.allocPrint(a, "{s} serve {s}", .{ qexe, qdb }));

    return try a.dupe(u8, doc.buf.items);
}

fn testSuiteDbPath(dir: std.testing.TmpDir, name: []const u8) ![:0]u8 {
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    return std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ root, name }, 0);
}

test "synthesizeModelCrash parses MSNP breadcrumb and populates crash trace" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testSuiteDbPath(dir, "crash.sqlite");
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();

    try database.exec("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'bad_model','model_explore','running');");

    var health: quality.Health = .{};
    const st_json = "{\"idx\":3}";
    const ev = "Boom";
    const tr = "Start\nStepOne";
    @memcpy(health.breadcrumb[0..4], "MSNP");
    health.breadcrumb[4] = 2; // step
    std.mem.writeInt(u32, health.breadcrumb[5..9], 2, .little);
    std.mem.writeInt(u32, health.breadcrumb[9..13], st_json.len, .little);
    std.mem.writeInt(u32, health.breadcrumb[13..17], ev.len, .little);
    std.mem.writeInt(u32, health.breadcrumb[17..21], tr.len, .little);
    var off: usize = 21;
    @memcpy(health.breadcrumb[off .. off + st_json.len], st_json);
    off += st_json.len;
    @memcpy(health.breadcrumb[off .. off + ev.len], ev);
    off += ev.len;
    @memcpy(health.breadcrumb[off .. off + tr.len], tr);
    off += tr.len;
    health.breadcrumb_length = off;
    health.breadcrumb_sequence = 4; // even => consistent snapshot

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var state: ingest.State = .{};
    defer state.deinit();

    const summary = (try synthesizeModelCrash(arena.allocator(), &database, &state, 1, &health)).?;
    try std.testing.expectEqualStrings("Crashed during step at depth 2 on Boom", summary);

    const mr = try database.prepare("SELECT mode,verdict,max_depth_reached FROM model_runs WHERE target_id=1");
    defer mr.finalize();
    try std.testing.expectEqual(.row, try mr.step());
    try std.testing.expectEqualStrings("bfs_search", mr.column(0).text);
    try std.testing.expectEqualStrings("Crashed", mr.column(1).text);
    try std.testing.expectEqual(@as(i64, 2), mr.column(2).integer);

    const steps = try database.prepare("SELECT step_idx,trace_purpose,event_name,state_after_json FROM model_trace_steps WHERE target_id=1 ORDER BY step_idx");
    defer steps.finalize();
    var count: usize = 0;
    var saw_crashed = false;
    while (try steps.step() == .row) {
        count += 1;
        try std.testing.expectEqualStrings("crash_trace", steps.column(1).text);
        if (std.mem.eql(u8, steps.column(3).text, "\"<crashed>\"")) saw_crashed = true;
    }
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expect(saw_crashed);

    const wn = try database.prepare("SELECT code,severity FROM worker_notes WHERE target_id=1");
    defer wn.finalize();
    try std.testing.expectEqual(.row, try wn.step());
    try std.testing.expectEqualStrings("model_crash_recovered", wn.column(0).text);
    try std.testing.expectEqualStrings("error", wn.column(1).text);
}

test "MutantCapture summarizes model and fuzz telemetry frames without colliding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cap = MutantCapture{ .a = a };

    const raw_witness = "mut_witness";
    try cap.onFrame(.fuzz_witness, raw_witness);
    try cap.onFrame(.model_runs, "{\"verdict\":\"Violated\",\"extent\":\"Counterexample\",\"total_states\":9,\"total_steps\":12,\"max_depth_reached\":3}");
    try cap.onFrame(.model_rules, "{\"name\":\"invariant_x\",\"blamed\":1,\"verdict\":\"violated\",\"shortest_trace_id\":4}");
    try cap.onFrame(.model_trace_steps, "{\"trace_id\":4,\"step_idx\":0,\"event_name\":null}");
    try cap.onFrame(.model_trace_steps, "{\"trace_id\":4,\"step_idx\":1,\"event_name\":\"Send\"}");
    try cap.onFrame(.model_trace_steps, "{\"trace_id\":4,\"step_idx\":2,\"event_name\":\"Drop\"}");
    try cap.onFrame(.verdict, "2");

    try std.testing.expectEqual(@as(?u8, 2), cap.verdict);
    try std.testing.expectEqualStrings("Violated", cap.model_verdict.?);
    try std.testing.expectEqual(@as(usize, 1), cap.blamed_rules.items.len);
    const tr = try cap.formatTraceText(cap.blamed_trace_id);
    try std.testing.expectEqual(@as(?i64, 2), tr.len);
    try std.testing.expectEqualStrings("[Send, Drop]", tr.text.?);
}

test "renderSuiteReport handles both roc-star-db/1 and roc-star-db/2 databases under query_only" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Minimal roc-star-db/1 database (lacks worker_notes, mutant_*, v2 solve/model columns, and v2 views).
    const v1_path = try testSuiteDbPath(dir, "legacy_v1.sqlite");
    defer std.testing.allocator.free(v1_path);
    {
        const sqlite = @import("sqlite/bindings.zig");
        const fd = std.c.open(v1_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c_uint, 0o600));
        try std.testing.expect(fd >= 0);
        _ = std.c.close(fd);
        var raw_handle: ?*sqlite.Db = null;
        try std.testing.expectEqual(sqlite.ok, sqlite.sqlite3_open_v2(v1_path, &raw_handle, sqlite.open_readwrite, null));
        defer _ = sqlite.sqlite3_close_v2(raw_handle.?);
        const v1_ddl: [:0]const u8 =
            \\CREATE TABLE run_meta (id INTEGER PRIMARY KEY CHECK (id = 1), schema_version TEXT NOT NULL, status TEXT NOT NULL, command TEXT NOT NULL, executable TEXT, instrumented INTEGER, headline_metric TEXT NOT NULL, counter_backend TEXT NOT NULL);
            \\INSERT INTO run_meta VALUES (1, 'roc-star-db/1', 'findings', 'suite', './old-suite', 0, 'ns', 'none');
            \\CREATE TABLE targets (target_id INTEGER PRIMARY KEY, seq_order INTEGER NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL, module_hint TEXT, status TEXT NOT NULL, trust_level TEXT, summary_line TEXT, started_ms INTEGER, duration_ms INTEGER, config_json TEXT, validity_json TEXT);
            \\INSERT INTO targets VALUES (1, 1, 'old_model', 'model_explore', 'ModA', 'finding', 'full', 'violated', 0, 12, NULL, NULL);
            \\INSERT INTO targets VALUES (2, 2, 'old_solve', 'solve', 'ModB', 'verified', 'full', 'proved', 12, 8, NULL, NULL);
            \\CREATE TABLE notes (note_id INTEGER PRIMARY KEY, target_id INTEGER, severity TEXT NOT NULL, code TEXT NOT NULL, message TEXT NOT NULL);
            \\INSERT INTO notes VALUES (1, NULL, 'caveat', 'no_pmu', 'PMU unavailable');
            \\CREATE TABLE witnesses (witness_id INTEGER PRIMARY KEY, sha256 TEXT NOT NULL UNIQUE, byte_len INTEGER NOT NULL, raw_bytes BLOB NOT NULL, shown_text TEXT);
            \\CREATE TABLE model_runs (target_id INTEGER PRIMARY KEY, mode TEXT NOT NULL, verdict TEXT NOT NULL, extent TEXT, depth_limit, max_depth_reached INTEGER, total_states INTEGER, total_steps INTEGER, verify_mode TEXT, blame_mode TEXT, outside_rejects INTEGER, trace_len_p50 REAL, trace_len_max INTEGER, paired_target_id INTEGER);
            \\INSERT INTO model_runs VALUES (1, 'bfs_search', 'Violated', 'Counterexample', 10, 2, 5, 6, 'all', 'FirstRule', 0, NULL, NULL, NULL);
            \\CREATE TABLE model_rules (rule_id INTEGER PRIMARY KEY, target_id INTEGER NOT NULL, name TEXT NOT NULL, rule_kind TEXT NOT NULL, verdict TEXT NOT NULL, hit_count INTEGER, blamed INTEGER NOT NULL, shortest_trace_id INTEGER);
            \\INSERT INTO model_rules VALUES (1, 1, 'no_overflow', 'always', 'violated', 1, 1, 1);
            \\CREATE TABLE model_events (target_id INTEGER NOT NULL, event_name TEXT NOT NULL, times_enabled INTEGER NOT NULL, times_taken INTEGER NOT NULL, times_disabled INTEGER NOT NULL, self_loops INTEGER NOT NULL, rules_violated_json TEXT NOT NULL, rules_reached_json TEXT NOT NULL, PRIMARY KEY (target_id, event_name));
            \\INSERT INTO model_events VALUES (1, 'NeverRun', 0, 0, 5, 0, '[]', '[]');
            \\CREATE TABLE model_trace_steps (trace_id INTEGER NOT NULL, target_id INTEGER NOT NULL, trace_purpose TEXT NOT NULL, rule_name TEXT NOT NULL, step_idx INTEGER NOT NULL, event_name TEXT, state_before_json TEXT NOT NULL, state_after_json TEXT NOT NULL, diff_json TEXT NOT NULL, enabled_events_json TEXT NOT NULL, disabled_events_json TEXT NOT NULL, rules_triggered_json TEXT NOT NULL, PRIMARY KEY (trace_id, step_idx));
            \\INSERT INTO model_trace_steps VALUES (1, 1, 'counterexample', 'no_overflow', 0, NULL, '{}', '{"x":0}', '{}', '["Bump"]', '[]', '[]');
            \\INSERT INTO model_trace_steps VALUES (1, 1, 'counterexample', 'no_overflow', 1, 'Bump', '{"x":0}', '{"x":99}', '{"x":["0","99"]}', '[]', '[]', '["no_overflow"]');
            \\CREATE TABLE solve_claims (claim_id INTEGER PRIMARY KEY, target_id INTEGER NOT NULL, name TEXT NOT NULL, query_kind TEXT NOT NULL, verdict TEXT NOT NULL, wall_ns INTEGER, free_variables INTEGER, input_bits INTEGER, solver_variables INTEGER, clauses INTEGER, conflicts INTEGER, conflict_budget NOT NULL, decisions INTEGER, propagations INTEGER, restarts INTEGER, assumptions_json TEXT, error_message TEXT);
            \\INSERT INTO solve_claims VALUES (1, 2, 'safe', 'prove', 'Proved', 500000, 1, 8, 20, 40, 2, 1000, 3, 20, 0, NULL, NULL);
            \\CREATE TABLE solve_blast_ops (claim_id INTEGER NOT NULL, op_name TEXT NOT NULL, width_bits INTEGER NOT NULL, op_count INTEGER NOT NULL, clauses_added INTEGER NOT NULL);
            \\CREATE TABLE solve_eval_nodes (claim_id INTEGER NOT NULL, solution_index INTEGER NOT NULL, node_id INTEGER NOT NULL, parent_node_id INTEGER, label TEXT NOT NULL, op_name TEXT NOT NULL, width_bits INTEGER, value_u64 TEXT, signed_i64 INTEGER, defined INTEGER NOT NULL, claim_holds INTEGER, is_fault_origin INTEGER NOT NULL);
            \\CREATE TABLE solve_variables (claim_id INTEGER NOT NULL, solution_index INTEGER NOT NULL, var_order INTEGER NOT NULL, name TEXT NOT NULL, sort TEXT NOT NULL, width_bits INTEGER NOT NULL, range_lo TEXT, range_hi TEXT, value_u64 TEXT, signed_i64 INTEGER, near_proposal_u64 TEXT, boundary_tag TEXT);
        ;
        try std.testing.expectEqual(sqlite.ok, sqlite.sqlite3_exec(raw_handle.?, v1_ddl, null, null, null));
    }
    {
        var v1_ro = try db.Database.openReadOnly(v1_path);
        defer v1_ro.close();
        const v1_md = try renderSuiteReport(a, v1_ro, v1_path, "TARGET", .{ .command = "report", .format = .md });
        try std.testing.expect(std.mem.indexOf(u8, v1_md, "schema: roc-star-db/1") != null);
        try std.testing.expect(std.mem.indexOf(u8, v1_md, "old_model (model_explore): Violated") != null);
        try std.testing.expect(std.mem.indexOf(u8, v1_md, "Model.replay(machine, [Bump])") != null);
        try std.testing.expect(std.mem.indexOf(u8, v1_md, "dead events (never enabled): `NeverRun`") != null);
        try std.testing.expect(std.mem.indexOf(u8, v1_md, "`old_solve` (solve): proved") != null);
    }

    // 2. Full roc-star-db/2 database with solve vacuity/core/certified, model lasso, mutants, fuzz 3-way, and bench sentinel_drift.
    const v2_path = try testSuiteDbPath(dir, "suite_v2.sqlite");
    defer std.testing.allocator.free(v2_path);
    {
        var v2 = try db.Database.create(v2_path);
        defer v2.close();
        try v2.exec(
            \\UPDATE run_meta SET status='findings', executable='./new-suite', instrumented=1 WHERE id=1;
            \\INSERT INTO targets(target_id,seq_order,name,kind,status,trust_level,summary_line,validity_json) VALUES
            \\ (1,1,'protocol_spec','solve','finding','full','Vacuous',NULL),
            \\ (2,2,'retry_link','model_explore','finding','caveat','Unfulfilled',NULL),
            \\ (3,3,'retry_mutants','model_mutants','finding','full','1/2 killed',NULL),
            \\ (4,4,'decode_fuzz','fuzz','inconclusive','caveat','high rejections',NULL),
            \\ (5,5,'fast_bench','bench_workload','verified','caveat','drift','{"machine_busy":false,"sentinel_drift":0.12}');
            \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,clauses,conflicts,conflict_budget,certified,proof_steps,unsat_core_json,dropped_hypotheses_json,vacuous,expect_mode) VALUES
            \\ (1,1,'vacuous_rule','prove_when','Vacuous',100,8,1000,1,42,'["lo <= hi","lo > 10"]','["unused_h"]',1,'Satisfiable');
            \\INSERT INTO model_runs(target_id,mode,verdict,extent,total_states,total_steps,cycle_start_step,por_disabled_reason) VALUES
            \\ (2,'bfs_search','Unfulfilled','Exhausted',5,9,2,'liveness');
            \\INSERT INTO model_trace_steps(trace_id,target_id,trace_purpose,rule_name,step_idx,event_name,state_before_json,state_after_json,diff_json,enabled_events_json,disabled_events_json,rules_triggered_json) VALUES
            \\ (1,2,'lasso_stem','deliver',0,NULL,'{}','"Idle"','{}','[]','[]','[]'),
            \\ (1,2,'lasso_stem','deliver',1,'Send','"Idle"','"Sent"','{}','[]','[]','[]'),
            \\ (1,2,'lasso_cycle','deliver',2,'Drop','"Sent"','"Sent"','{}','[]','[]','["deliver"]');
            \\INSERT INTO mutant_summaries(target_id,mode,baseline_ok,baseline_status,total_mutants,killed_mutants,survived_mutants,crashed_mutants,errored_mutants,mutation_score_pct,paired_target_id) VALUES
            \\ (3,'model_mutants',1,'Holds',2,1,1,0,0,50.0,2);
            \\INSERT INTO mutant_results(mutant_id,target_id,slot,name,outcome,kill_kind,primary_rule,phase,witness_text) VALUES
            \\ (1,3,1,'skip_ack','Killed','Violated','deliver','model','[Send, Drop]'),
            \\ (2,3,2,'weak_guard','Survived',NULL,NULL,'model',NULL);
            \\INSERT INTO fuzz_progress_ticks(target_id,tick_idx,elapsed_ms,attempted,accepted,decode_rejected,property_rejected,cov_edges,goals_reached) VALUES
            \\ (4,0,500,100,2,88,10,12,0);
        );
        try v2.finish();
    }
    {
        var v2_ro = try db.Database.openReadOnly(v2_path);
        defer v2_ro.close();
        const v2_md = try renderSuiteReport(a, v2_ro, v2_path, "TARGET", .{ .command = "suite", .format = .md });
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "schema: roc-star-db/2") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "[DRUP-certified: 42 steps]") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "unsat_core: `[\"lo <= hi\",\"lo > 10\"]`") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "dropped_hypotheses: `[\"unused_h\"]`") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "stem: [Send] | cycle: [Drop] (loops back to step 2)") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "mutant #2 `weak_guard`: **Survived**") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "decode_rejected=88, property_rejected=10") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "sentinel_drift=12.0%") != null);

        const v2_json = try renderSuiteReport(a, v2_ro, v2_path, "TARGET", .{ .command = "report", .format = .json, .target = "retry_mutants" });
        const parsed = try std.json.parseFromSlice(std.json.Value, a, v2_json, .{});
        try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("counts").?.object.get("total").?.integer);
    }
}
