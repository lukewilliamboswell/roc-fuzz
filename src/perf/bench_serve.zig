//! `TARGET bench --serve [--port=N] [--no-open]`: after the bench, serve its
//! report on the local report server (serve.zig), where the page can run a
//! workload again, at the sizes it asks for, and see the result.
//!
//! A run is this executable started again as `bench WORKLOAD --sizes=...
//! --output=DIR` with the measuring options of the first run, in its own
//! process group: the server stays responsive, a workload that crashes or
//! hangs ends only that run (failed, with its output), and a cancel or a
//! Ctrl-C kills it with everything it started. Runs go one at a time, in the
//! order asked; each writes its report to its own directory under
//! `<output>/serve-runs/`, which the page fetches when the run is done. The
//! child reports which case it is measuring on descriptor 3 (`progress`
//! in bench_command.zig).
//!
//! API (JSON; every call needs the access token, serve.zig):
//!   GET  /api/info                 {live, kind: "bench", target, instrumented, workloads: [{name, kind, sizes}]}
//!   GET  /api/profile              the report of the bench the server started with
//!   GET  /api/bench/runs           {runs: [Run]}, oldest first
//!   POST /api/bench/runs {workload, sizes?}
//!                                  queue a run (no sizes: the declared ones); answers {runs}
//!   POST /api/bench/cancel {id}    cancel a queued or running run; answers {runs}
//!   GET  /api/bench/result?id=N    a done run's report (roc-star-bench/0); 409 before
//! Run: {id, workload, sizes, state (queued|running|done|failed|cancelled),
//!       message, elapsed_ms, case_index, case_count, case_label, failed_cases,
//!       log (the end of the child's output), output}

const std = @import("std");
const serve = @import("serve.zig");

const Response = serve.Response;
const Request = serve.Request;
const errorJson = serve.errorJson;
const writeJson = serve.writeJson;
const print = serve.print;

pub const Workload = struct {
    name: []const u8,
    sized: bool,
    sizes: []const u64,
};

pub const Config = struct {
    /// This executable, to start again for each run.
    executable: []const u8,
    target: []const u8,
    instrumented: bool,
    /// The report of the bench this server started with.
    json: []const u8,
    output: []const u8,
    workloads: []const Workload,
    /// The measuring options of the first run, passed to every run.
    flags: []const []const u8,
    port: ?u16 = null,
    open_browser: bool = true,
};

const max_sizes = 64;
const max_runs_kept = 200;
const log_shown = 4096;
/// A run that takes longer than this is killed and reported as failed.
const run_deadline_ns = 30 * 60 * std.time.ns_per_s;

const State = enum { queued, running, done, failed, cancelled };

const Run = struct {
    id: u32,
    workload: []const u8,
    sizes: []const u64,
    state: State = .queued,
    message: []const u8 = "",
    dir: []const u8 = "",
    job: serve.Job = .{},
    queued_ns: u64,
    started_ns: u64 = 0,
    ended_ns: u64 = 0,
    case_index: u64 = 0,
    case_count: u64 = 0,
    case_label: []const u8 = "",
    failed_cases: u64 = 0,
    /// Progress lines read so far (the job's buffer keeps growing).
    progress_at: usize = 0,
};

const Server = struct {
    gpa: std.mem.Allocator,
    config: Config,
    runs: std.ArrayList(*Run) = .empty,
    next_id: u32 = 1,
    next_dir: u32 = 1,

    fn find(self: *Server, id: u32) ?*Run {
        for (self.runs.items) |r| if (r.id == id) return r;
        return null;
    }

    fn workload(self: *Server, name: []const u8) ?Workload {
        for (self.config.workloads) |w| if (std.mem.eql(u8, w.name, name)) return w;
        return null;
    }

    fn running(self: *Server) ?*Run {
        for (self.runs.items) |r| if (r.state == .running) return r;
        return null;
    }
};

// ---------------------------------------------------------------------------
// Answers

fn runJson(j: *std.json.Stringify, r: *const Run, now: u64) !void {
    try j.beginObject();
    try j.objectField("id");
    try j.write(r.id);
    try j.objectField("workload");
    try j.write(r.workload);
    try j.objectField("sizes");
    try j.write(r.sizes);
    try j.objectField("state");
    try j.write(@tagName(r.state));
    try j.objectField("message");
    try j.write(r.message);
    try j.objectField("elapsed_ms");
    const end = if (r.ended_ns != 0) r.ended_ns else now;
    try j.write(if (r.started_ns == 0) 0 else (end - r.started_ns) / std.time.ns_per_ms);
    try j.objectField("case_index");
    try j.write(r.case_index);
    try j.objectField("case_count");
    try j.write(r.case_count);
    try j.objectField("case_label");
    try j.write(r.case_label);
    try j.objectField("failed_cases");
    try j.write(r.failed_cases);
    try j.objectField("output");
    try j.write(r.dir);
    try j.objectField("log");
    const log = r.job.out.items;
    try j.write(if (r.state == .running or r.state == .queued) "" else log[log.len - @min(log.len, log_shown) ..]);
    try j.endObject();
}

fn runsAnswer(s: *Server, arena: std.mem.Allocator) Response {
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    const now = serve.nowNs();
    j.beginObject() catch {};
    j.objectField("runs") catch {};
    j.beginArray() catch {};
    for (s.runs.items) |r| runJson(&j, r, now) catch {};
    j.endArray() catch {};
    j.endObject() catch {};
    return .{ .body = out.written() };
}

fn info(s: *Server, arena: std.mem.Allocator) []const u8 {
    const W = struct { name: []const u8, kind: []const u8, sizes: []const u64 };
    var ws: std.ArrayList(W) = .empty;
    for (s.config.workloads) |w| ws.append(arena, .{ .name = w.name, .kind = if (w.sized) "workload" else "scenario", .sizes = w.sizes }) catch {};
    return writeJson(arena, .{
        .live = true,
        .kind = "bench",
        .target = s.config.target,
        .executable = s.config.executable,
        .instrumented = s.config.instrumented,
        .output = s.config.output,
        .max_sizes = max_sizes,
        .workloads = ws.items,
    });
}

const RunRequest = struct { workload: []const u8 = "", sizes: ?[]const u64 = null };
const CancelRequest = struct { id: u32 = 0 };

fn startRun(s: *Server, arena: std.mem.Allocator, body: []const u8) Response {
    const req = std.json.parseFromSliceLeaky(RunRequest, arena, if (body.len == 0) "{}" else body, .{ .ignore_unknown_fields = true }) catch
        return errorJson(arena, 400, "body must be JSON: {\"workload\": NAME, \"sizes\"?: [N, ...]}");
    const w = s.workload(req.workload) orelse return errorJson(arena, 404, "no workload by that name");
    var sizes: []const u64 = &.{};
    if (req.sizes) |given| {
        if (!w.sized) return errorJson(arena, 400, "a scenario has no sizes");
        if (given.len == 0 or given.len > max_sizes) return errorJson(arena, 400, "give 1 to 64 sizes");
        const sorted = arena.dupe(u64, given) catch return errorJson(arena, 500, "out of memory");
        std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
        var n: usize = 0;
        for (sorted) |v| {
            if (v == 0) return errorJson(arena, 400, "sizes are positive");
            if (n > 0 and sorted[n - 1] == v) continue;
            sorted[n] = v;
            n += 1;
        }
        sizes = s.gpa.dupe(u64, sorted[0..n]) catch return errorJson(arena, 500, "out of memory");
    }
    // Forget the oldest finished runs past the cap.
    while (s.runs.items.len >= max_runs_kept) {
        var dropped = false;
        for (s.runs.items, 0..) |r, i| if (r.state != .queued and r.state != .running) {
            r.job.deinit(s.gpa);
            s.gpa.destroy(r);
            _ = s.runs.orderedRemove(i);
            dropped = true;
            break;
        };
        if (!dropped) return errorJson(arena, 409, "too many runs are waiting");
    }
    const queued = s.gpa.create(Run) catch return errorJson(arena, 500, "out of memory");
    queued.* = .{ .id = s.next_id, .workload = w.name, .sizes = sizes, .queued_ns = serve.nowNs() };
    s.next_id += 1;
    s.runs.append(s.gpa, queued) catch return errorJson(arena, 500, "out of memory");
    print("run {d}: {s}{s}\n", .{ queued.id, w.name, if (sizes.len == 0) " at its declared sizes" else "" });
    advance(s);
    return runsAnswer(s, arena);
}

fn cancelRun(s: *Server, arena: std.mem.Allocator, body: []const u8) Response {
    const req = std.json.parseFromSliceLeaky(CancelRequest, arena, if (body.len == 0) "{}" else body, .{ .ignore_unknown_fields = true }) catch
        return errorJson(arena, 400, "body must be JSON: {\"id\": N}");
    const r = s.find(req.id) orelse return errorJson(arena, 404, "no run by that id");
    switch (r.state) {
        .queued => {
            r.state = .cancelled;
            r.ended_ns = serve.nowNs();
            r.started_ns = r.ended_ns;
        },
        .running => r.job.cancel(),
        else => {},
    }
    print("run {d}: cancel\n", .{r.id});
    advance(s);
    return runsAnswer(s, arena);
}

fn result(s: *Server, arena: std.mem.Allocator, query: []const u8) Response {
    const text = serve.queryParam(arena, query, "id") orelse return errorJson(arena, 400, "id= is required");
    const id = std.fmt.parseInt(u32, text, 10) catch return errorJson(arena, 400, "id is a number");
    const r = s.find(id) orelse return errorJson(arena, 404, "no run by that id");
    if (r.state != .done) return errorJson(arena, 409, "that run has no result");
    const path = std.fs.path.join(arena, &.{ r.dir, "bench.json" }) catch return errorJson(arena, 500, "out of memory");
    const bytes = readFile(arena, path) catch return errorJson(arena, 410, "the run's report is gone from disk");
    return .{ .body = bytes };
}

fn handle(ctx: *anyopaque, arena: std.mem.Allocator, api: []const u8, r: Request) Response {
    const s: *Server = @ptrCast(@alignCast(ctx));
    if (std.mem.eql(u8, api, "info")) {
        if (!r.isGet()) return serve.methodNotAllowed(arena, "GET, HEAD");
        return .{ .body = info(s, arena) };
    } else if (std.mem.eql(u8, api, "profile")) {
        if (!r.isGet()) return serve.methodNotAllowed(arena, "GET, HEAD");
        return .{ .body = s.config.json };
    } else if (std.mem.eql(u8, api, "bench/runs")) {
        if (r.isGet()) return runsAnswer(s, arena);
        if (r.isPost()) return startRun(s, arena, r.body);
        return serve.methodNotAllowed(arena, "GET, HEAD, POST");
    } else if (std.mem.eql(u8, api, "bench/cancel")) {
        if (!r.isPost()) return serve.methodNotAllowed(arena, "POST");
        return cancelRun(s, arena, r.body);
    } else if (std.mem.eql(u8, api, "bench/result")) {
        if (!r.isGet()) return serve.methodNotAllowed(arena, "GET, HEAD");
        return result(s, arena, r.query);
    }
    return errorJson(arena, 404, "unknown endpoint");
}

fn later(_: *anyopaque, arena: std.mem.Allocator, _: u32) ?Response {
    return errorJson(arena, 410, "nothing is pending");
}

// ---------------------------------------------------------------------------
// Running

fn readFile(arena: std.mem.Allocator, path: []const u8) ![]u8 {
    const z = try arena.dupeSentinel(u8, path, 0);
    const fd = std.c.open(z.ptr, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.CannotOpen;
    defer _ = std.c.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &chunk, chunk.len);
        if (n < 0) return error.CannotRead;
        if (n == 0) break;
        try out.appendSlice(arena, chunk[0..@intCast(n)]);
    }
    return out.items;
}

fn exists(gpa: std.mem.Allocator, path: []const u8) bool {
    const z = gpa.dupeSentinel(u8, path, 0) catch return false;
    defer gpa.free(z);
    return std.c.access(z.ptr, 0) == 0;
}

/// A directory of its own for a run, never one an earlier server used.
fn freshDir(s: *Server) ![]const u8 {
    while (true) {
        const dir = try std.fmt.allocPrint(s.gpa, "{s}/serve-runs/{d}", .{ s.config.output, s.next_dir });
        s.next_dir += 1;
        if (!exists(s.gpa, dir)) return dir;
        s.gpa.free(dir);
    }
}

fn mkdirs(gpa: std.mem.Allocator, path: []const u8) void {
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i < path.len and path[i] != '/') continue;
        const z = gpa.dupeSentinel(u8, path[0..i], 0) catch return;
        defer gpa.free(z);
        _ = std.c.mkdir(z.ptr, 0o755);
    }
}

fn launch(s: *Server, r: *Run) void {
    var arena_state = std.heap.ArenaAllocator.init(s.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    r.dir = freshDir(s) catch {
        r.state = .failed;
        r.message = "out of memory";
        return;
    };
    mkdirs(s.gpa, r.dir);
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(arena, &.{ s.config.executable, "bench", r.workload }) catch {};
    if (r.sizes.len > 0) {
        var list: std.ArrayList(u8) = .empty;
        list.appendSlice(arena, "--sizes=") catch {};
        for (r.sizes, 0..) |v, i| list.print(arena, "{s}{d}", .{ if (i == 0) "" else ",", v }) catch {};
        argv.append(arena, list.items) catch {};
    }
    argv.append(arena, std.fmt.allocPrint(arena, "--output={s}", .{r.dir}) catch "") catch {};
    argv.appendSlice(arena, s.config.flags) catch {};
    r.job.exec(arena, argv.items, &.{ "ROC_STAR_BENCH_PROGRESS=3", "ROC_STAR_AGENT=0", "NO_COLOR=1" }) catch |err| {
        r.state = .failed;
        r.message = std.fmt.allocPrint(s.gpa, "cannot start the target: {s}", .{@errorName(err)}) catch "cannot start the target";
        r.started_ns = serve.nowNs();
        r.ended_ns = r.started_ns;
        return;
    };
    r.job.out_cap = 256 * 1024;
    r.job.deadline_ns = serve.nowNs() + run_deadline_ns;
    r.state = .running;
    r.started_ns = serve.nowNs();
    print("run {d}: measuring {s} in process {d}, report in {s}\n", .{ r.id, r.workload, r.job.pid, r.dir });
}

/// Read the child's progress lines: `case\tINDEX\tCOUNT\tLABEL`, and
/// `failed\tLABEL` for a case that failed.
fn readProgress(s: *Server, r: *Run) void {
    const text = r.job.progress.items;
    while (std.mem.indexOfScalarPos(u8, text, r.progress_at, '\n')) |nl| {
        const line = text[r.progress_at..nl];
        r.progress_at = nl + 1;
        var it = std.mem.splitScalar(u8, line, '\t');
        const tag = it.next() orelse continue;
        if (std.mem.eql(u8, tag, "case")) {
            r.case_index = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch r.case_index;
            r.case_count = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch r.case_count;
            r.case_label = s.gpa.dupe(u8, it.next() orelse "") catch "";
        } else if (std.mem.eql(u8, tag, "failed")) {
            r.failed_cases += 1;
        } else if (std.mem.eql(u8, tag, "done")) {
            r.case_index = r.case_count;
        }
    }
}

fn finish(s: *Server, r: *Run) void {
    readProgress(s, r);
    r.ended_ns = serve.nowNs();
    var buf: [64]u8 = undefined;
    const report = std.fs.path.join(s.gpa, &.{ r.dir, "bench.json" }) catch "";
    if (r.job.cancelled) {
        r.state = .cancelled;
    } else if (exists(s.gpa, report) and (r.job.succeeded() or !r.job.timed_out)) {
        // A report was written: cases that failed are in it, as failed.
        r.state = .done;
        if (!r.job.succeeded()) r.message = std.fmt.allocPrint(s.gpa, "the target wrote its report and then ended with {s}", .{r.job.outcome(&buf)}) catch "";
    } else {
        r.state = .failed;
        const last = lastLine(r.job.out.items);
        r.message = std.fmt.allocPrint(s.gpa, "the target {s}{s}{s}", .{ r.job.outcome(&buf), if (last.len > 0) ": " else "", last }) catch "the run failed";
    }
    print("run {d}: {s} after {d:.1} s{s}{s}\n", .{ r.id, @tagName(r.state), @as(f64, @floatFromInt(r.ended_ns - r.started_ns)) / 1e9, if (r.message.len > 0) "; " else "", r.message });
}

fn lastLine(text: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, text, " \n\r\t");
    const start = if (std.mem.lastIndexOfScalar(u8, t, '\n')) |i| i + 1 else 0;
    const line = t[start..];
    return line[0..@min(line.len, 300)];
}

/// Poll the running run; start the next queued one when none runs.
fn advance(s: *Server) void {
    if (s.running()) |r| {
        r.job.poll(s.gpa);
        readProgress(s, r);
        if (r.job.finished()) finish(s, r) else return;
    }
    for (s.runs.items) |r| if (r.state == .queued) {
        launch(s, r);
        if (r.state == .running) return;
    };
}

fn tick(ctx: *anyopaque) void {
    advance(@ptrCast(@alignCast(ctx)));
}

fn fds(ctx: *anyopaque, out: *std.ArrayList(c_int), gpa: std.mem.Allocator) void {
    const s: *Server = @ptrCast(@alignCast(ctx));
    if (s.running()) |r| r.job.addFds(out, gpa);
}

fn shutdown(ctx: *anyopaque) void {
    const s: *Server = @ptrCast(@alignCast(ctx));
    for (s.runs.items) |r| if (r.state == .running) {
        r.job.kill(s.gpa);
        r.state = .cancelled;
        print("run {d}: stopped with the server\n", .{r.id});
    };
}

pub fn run(config: Config) noreturn {
    const gpa = std.heap.c_allocator;
    const s = gpa.create(Server) catch std.c._exit(2);
    s.* = .{ .gpa = gpa, .config = config };
    const what = std.fmt.allocPrint(gpa, "the bench of {s}", .{config.target}) catch "the bench";
    serve.run(.{ .ctx = s, .handle = handle, .later = later, .tick = tick, .fds = fds, .shutdown = shutdown, .what = what }, .{ .port = config.port, .open_browser = config.open_browser });
}

/// For the child: a `progress` line on descriptor 3 when the server asked
/// for them (ROC_STAR_BENCH_PROGRESS=3).
pub fn progress(comptime fmt: []const u8, args: anytype) void {
    const v = std.c.getenv("ROC_STAR_BENCH_PROGRESS") orelse return;
    if (!std.mem.eql(u8, std.mem.span(v), "3")) return;
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    _ = std.c.write(3, line.ptr, line.len);
}

test "a run's last line of output" {
    try std.testing.expectEqualStrings("boom", lastLine("a\nb\nboom\n\n"));
    try std.testing.expectEqualStrings("only", lastLine("only"));
}

test "a run request is checked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s: Server = .{ .gpa = arena, .config = .{
        .executable = "/nonexistent/target",
        .target = "t",
        .instrumented = false,
        .json = "{}",
        .output = "/nonexistent/out",
        .workloads = &.{ .{ .name = "w", .sized = true, .sizes = &.{ 1, 2 } }, .{ .name = "s", .sized = false, .sizes = &.{} } },
        .flags = &.{},
    } };
    try std.testing.expectEqual(@as(u16, 404), startRun(&s, arena, "{\"workload\":\"nope\"}").status);
    try std.testing.expectEqual(@as(u16, 400), startRun(&s, arena, "{\"workload\":\"s\",\"sizes\":[1]}").status);
    try std.testing.expectEqual(@as(u16, 400), startRun(&s, arena, "{\"workload\":\"w\",\"sizes\":[]}").status);
    try std.testing.expectEqual(@as(u16, 400), startRun(&s, arena, "{\"workload\":\"w\",\"sizes\":[0]}").status);
    try std.testing.expectEqual(@as(u16, 400), startRun(&s, arena, "not json").status);
    try std.testing.expectEqual(@as(u16, 404), result(&s, arena, "id=1").status);
}
