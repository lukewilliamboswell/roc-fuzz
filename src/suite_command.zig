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

const Member = struct { id: i64, name: []const u8, kind: Kind };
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
    const options = parse(argc, argv) catch |err| fail(err);
    if (options.help) {
        profile.print(
            \\TARGET suite [--db=PATH] [--only=solve,model,fuzz,profile,bench] [--target=NAME]
            \\             [--time=SECONDS] [--timeout=SECONDS] [--serve [--port=N] [--no-open]]
            \\
            \\Run targets in series and save evidence to a new SQLite database.
            \\--time sets the fuzz campaign duration (default 60 seconds).
            \\--timeout sets the total deadline per target.
            \\--source-dir=DIR adds a source lookup root for profiles and benchmarks.
            \\--sentinel remeasures the smallest benchmark case at the end of its sweep.
            \\--shrink-findings requests a short minimization of captured fuzz failures.
            \\
        , .{});
        std.c._exit(0);
    }
    const exit = runSuite(argc, argv, host, options) catch |err| fail(err);
    std.c._exit(exit);
}

fn fail(err: anyerror) noreturn {
    const prefix = "roc-star suite: ";
    const name = @errorName(err);
    _ = std.c.write(2, prefix.ptr, prefix.len);
    _ = std.c.write(2, name.ptr, name.len);
    _ = std.c.write(2, "\n", 1);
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
        for (names, kinds) |name, actual| {
            if (actual != (if (kind == .profile) Kind.fuzz else kind)) continue;
            if (options.name) |wanted| if (!std.mem.eql(u8, wanted, name)) continue;
            try members.append(a, .{ .id = @intCast(members.items.len + 1), .kind = kind, .name = name });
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
        profile.print("suite [{d}/{d}] {s} {s}\n", .{ member.id, members.items.len, member.kind.filterName(), member.name });
        const result = runMember(a, exe, scratch, member, &database, options, target_start, host.instrumented) catch |err|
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
    profile.print("Suite report: {s}\n", .{path});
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

fn runMember(a: Allocator, exe: []const u8, scratch: []const u8, member: Member, database: *db.Database, options: Options, started: u64, instrumented: bool) !Result {
    const io = profile.io();
    const selector = try std.fmt.allocPrint(a, "--target={s}", .{member.name});
    const report_dir = try std.fmt.allocPrint(a, "{s}/{d}", .{ scratch, member.id });
    const corpus = try std.fmt.allocPrint(a, "{s}/corpus-{s}", .{ scratch, std.fmt.bytesToHex(&hash(member.name), .lower) });
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ exe, "__suite_worker" });
    switch (member.kind) {
        .solve, .model_explore => try args.appendSlice(a, &.{ "__suite_verify", selector }),
        .model_mutants, .fuzz_mutants => return .{ .status = .@"error", .summary = "mutant orchestration requires the Wave 2 suite supervisor" },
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
    const log_file = std.c.fopen(log_path, "w+b") orelse return error.CannotCreateSuiteWorkerLog;
    defer _ = std.c.fclose(log_file);
    const log_fd = fileno(log_file);
    const log_output: std.Io.File = .{ .handle = log_fd, .flags = .{ .nonblocking = false } };
    var child = try std.process.spawn(io, .{
        .argv = args.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .{ .file = log_output },
        .pgid = if (options.probe == null) 0 else null,
    });
    const group = if (options.probe == null) -child.id.? else child.id.?;
    defer {
        _ = std.c.kill(group, .KILL);
        if (child.stdout) |file| {
            file.close(io);
            child.stdout = null;
        }
        child.kill(io);
    }
    var state: ingest.State = .{ .probe_seq = if (options.probe) |p| p.seq else 0 };
    defer state.deinit();
    var pending: std.ArrayList(u8) = .empty;
    const gpa = std.heap.c_allocator;
    defer pending.deinit(gpa);
    const stream = child.stdout.?.handle;
    var pipe_open = true;
    var status_bits: c_int = 0;
    var stopped: ?[]const u8 = null;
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
            } else if (options.timeout) |timeout| {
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
            state.record(database, member.id, tag, pending.items[consumed + wire.header_size .. end]) catch |err| {
                const summary = try std.fmt.allocPrint(a, "Could not record {s}: {s} ({s})", .{ @tagName(tag), @errorName(err), database.message() });
                return .{ .status = .@"error", .summary = summary };
            };
            consumed = end;
        }
        if (consumed != 0) {
            std.mem.copyForwards(u8, pending.items[0..], pending.items[consumed..]);
            pending.items.len -= consumed;
        }
    }
    if (stopped) |message| return .{ .status = .@"error", .summary = message };
    const bits: u32 = @bitCast(status_bits);
    const diagnostic = if (std.c.W.IFEXITED(bits) and std.c.W.EXITSTATUS(bits) == 0) null else workerDiagnostic(a, io, log_path, log_fd);
    if (std.c.W.IFSIGNALED(bits)) {
        return .{ .status = .@"error", .summary = diagnostic orelse try std.fmt.allocPrint(a, "Worker terminated by {s}", .{@tagName(std.c.W.TERMSIG(bits))}) };
    }
    if (pending.items.len != 0) return .{ .status = .@"error", .summary = "Worker ended during a telemetry frame" };
    if (!std.c.W.IFEXITED(bits)) return .{ .status = .@"error", .summary = "Worker did not report an exit status" };
    const code = std.c.W.EXITSTATUS(bits);
    if (state.verdict) |verdict| {
        return .{ .status = switch (verdict) {
            0 => .verified,
            1 => .inconclusive,
            2 => .finding,
            4 => .passed_bounded,
            5 => .improved,
            else => .@"error",
        }, .summary = diagnostic };
    }
    return .{ .status = switch (code) {
        0 => .verified,
        1 => .finding,
        else => .@"error",
    }, .summary = diagnostic };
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

pub fn probeCli(argc: usize, argv: [*][*:0]u8) noreturn {
    const code = probeRun(argc, argv) catch |err| fail(err);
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
    const result = runMember(a, std.mem.span(argv[0]), scratch, member, &database, .{ .probe = probe }, profile.nowNs(), false) catch |err|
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
    if (argc == 3 and (std.mem.eql(u8, std.mem.span(argv[2]), "--help") or std.mem.eql(u8, std.mem.span(argv[2]), "-h"))) {
        profile.print("TARGET serve RESULTS.sqlite [--port=N] [--no-open]\n", .{});
        std.c._exit(0);
    }
    if (argc < 3) fail(error.ExpectedDatabasePath);
    var options: serve.Options = .{};
    for (3..argc) |i| {
        const arg = std.mem.span(argv[i]);
        if (optionValue(arg, "--port=")) |port| {
            options.port = std.fmt.parseInt(u16, port, 10) catch fail(error.InvalidPort);
        } else if (std.mem.eql(u8, arg, "--no-open")) {
            options.open_browser = false;
        } else fail(error.UnknownServeOption);
    }
    if (live) {
        const exe = std.process.executablePathAlloc(profile.io(), std.heap.c_allocator) catch fail(error.CannotLocateSuiteExecutable);
        serve.runLiveSuite(std.mem.span(argv[2]), exe, options);
    }
    serve.runSuite(std.mem.span(argv[2]), options);
}
