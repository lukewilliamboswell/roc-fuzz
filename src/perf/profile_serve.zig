//! `TARGET profile ... --serve [--port=N] [--no-open]`: after the normal
//! passes, serve the report app on the local report server (serve.zig) and
//! answer its API for this profile.
//!
//! A re-profile runs in a forked child (the target's state at the fork, so
//! it needs no setup of its own), which writes the new profile to a pipe:
//! the server answers other requests meanwhile, and an input that crashes
//! or hangs the target ends only the child. The request that asked waits
//! for the answer (`Response.later`).
//!
//! API (JSON unless noted; every call needs the access token, serve.zig):
//!   GET  /api/info                    {live, kind: "profile", target, instrumented, ...}
//!   GET  /api/profile                 the full profile (roc-star-profile/0)
//!   GET  /api/input?name=N            {name, size, accepted, show, hex, metrics, note}
//!   GET  /api/input/raw?name=N        the input's bytes (application/octet-stream)
//!   POST /api/profile {inputs?, all?, passes?, seconds?, interval_us?}
//!                                     a fresh profile of those inputs; 409 while
//!                                     another runs, 502 when the child failed

const std = @import("std");
const profile_command = @import("profile_command.zig");
const model = @import("model.zig");
const assets = @import("assets.zig");
const serve = @import("serve.zig");
const counters = @import("counters.zig");

const Response = serve.Response;
const Request = serve.Request;
const errorJson = serve.errorJson;
const writeJson = serve.writeJson;
const print = serve.print;

pub const Config = struct {
    session: *profile_command.Session,
    options: *const profile_command.Options,
    workload: []const profile_command.Item,
    source: []const u8,
    full: profile_command.Result,
};

const hex_cap = 4096;
/// CPU budget of a re-profile when the request names none.
const default_reprofile_seconds = 1.5;
const max_reprofile_seconds = 30.0;

const Entry = struct {
    name: []const u8,
    bytes: []const u8,
    row: ?model.InputRow,
};

/// What a forked re-profile child runs.
const Reprofile = struct {
    session: *profile_command.Session,
    workload: []const profile_command.Item,
    settings: profile_command.Settings,
    all: bool,
    ticket: u32,
    job: serve.Job = .{},
    started_ns: u64,
};

const State = struct {
    gpa: std.mem.Allocator,
    config: Config,
    entries: std.ArrayList(Entry) = .empty,
    by_name: std.StringHashMapUnmanaged(usize) = .empty,
    /// GET /api/profile: the startup profile, or the latest `all` re-profile.
    full_json: []const u8,
    reprofile: ?*Reprofile = null,
    next_ticket: u32 = 1,

    fn find(self: *State, name: []const u8) ?*Entry {
        const i = self.by_name.get(name) orelse return null;
        return &self.entries.items[i];
    }
};

fn handle(ctx: *anyopaque, arena: std.mem.Allocator, api: []const u8, r: Request) Response {
    const state: *State = @ptrCast(@alignCast(ctx));
    if (std.mem.eql(u8, api, "info")) {
        if (!r.isGet()) return serve.methodNotAllowed(arena, "GET, HEAD");
        return .{ .body = info(state, arena) };
    } else if (std.mem.eql(u8, api, "profile")) {
        if (r.isGet()) return .{ .body = state.full_json };
        if (r.isPost()) return startReprofile(state, arena, r.body);
        return serve.methodNotAllowed(arena, "GET, HEAD, POST");
    } else if (std.mem.eql(u8, api, "input")) {
        if (!r.isGet()) return serve.methodNotAllowed(arena, "GET, HEAD");
        return inputAnswer(state, arena, r.query);
    } else if (std.mem.eql(u8, api, "input/raw")) {
        if (!r.isGet()) return serve.methodNotAllowed(arena, "GET, HEAD");
        const name = serve.queryParam(arena, r.query, "name") orelse return errorJson(arena, 400, "name= is required");
        const e = state.find(name) orelse return errorJson(arena, 404, "no input by that name");
        const base = std.fs.path.basename(name);
        var safe: std.ArrayList(u8) = .empty;
        for (base) |c| safe.append(arena, if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.') c else '_') catch {};
        return .{ .content_type = "application/octet-stream", .body = e.bytes, .extra_headers = std.fmt.allocPrint(arena, "Content-Disposition: attachment; filename=\"{s}\"\r\n", .{safe.items}) catch "" };
    }
    return errorJson(arena, 404, "unknown endpoint");
}

fn info(state: *State, arena: std.mem.Allocator) []const u8 {
    return writeJson(arena, .{
        .live = true,
        .kind = "profile",
        .target = profile_command.targetName(),
        .executable = state.config.session.executable,
        .instrumented = state.config.session.instrumented,
        .inputs = state.entries.items.len,
        .output = state.config.options.output,
        .show = profile_command.hasShow(),
        .reprofile_seconds = default_reprofile_seconds,
        .interval_us = state.config.options.interval_us,
        .report_app = std.mem.trim(u8, assets.stamp, "\n"),
    });
}

fn inputAnswer(state: *State, arena: std.mem.Allocator, query: []const u8) Response {
    const name = serve.queryParam(arena, query, "name") orelse return errorJson(arena, 400, "name= is required");
    const e = state.find(name) orelse return errorJson(arena, 404, "no input by that name");
    const shown = profile_command.show(arena, e.bytes);
    const cap = @min(e.bytes.len, hex_cap);
    const hex = arena.alloc(u8, cap * 2) catch return errorJson(arena, 500, "out of memory");
    const digits = "0123456789abcdef";
    for (e.bytes[0..cap], 0..) |b, i| {
        hex[2 * i] = digits[b >> 4];
        hex[2 * i + 1] = digits[b & 15];
    }
    var note: std.ArrayList(u8) = .empty;
    if (cap < e.bytes.len) note.print(arena, "hex shows the first {d} of {d} bytes", .{ cap, e.bytes.len }) catch {};
    if (shown == null) note.appendSlice(arena, if (note.items.len > 0) "; this platform build has no show" else "this platform build has no show") catch {};

    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    j.beginObject() catch {};
    j.objectField("name") catch {};
    j.write(e.name) catch {};
    j.objectField("size") catch {};
    j.write(e.bytes.len) catch {};
    if (e.row) |row| {
        j.objectField("accepted") catch {};
        j.write(row.accepted) catch {};
    }
    j.objectField("show") catch {};
    j.write(shown orelse "") catch {};
    j.objectField("hex") catch {};
    j.write(hex) catch {};
    j.objectField("metrics") catch {};
    j.beginObject() catch {};
    if (e.row) |row| inline for (@typeInfo(model.InputRow).@"struct".field_names) |f| {
        const v = @field(row, f);
        if (comptime std.mem.eql(u8, f, "size")) {} else if (@TypeOf(v) == ?u64) {
            if (v) |present| {
                j.objectField(f) catch {};
                j.write(present) catch {};
            }
        } else if (@TypeOf(v) == u64) {
            j.objectField(f) catch {};
            j.write(v) catch {};
        }
    };
    j.endObject() catch {};
    j.objectField("note") catch {};
    j.write(note.items) catch {};
    j.endObject() catch {};
    return .{ .body = out.written() };
}

const ProfileRequest = struct {
    inputs: ?[]const []const u8 = null,
    all: bool = false,
    passes: ?[]const []const u8 = null,
    seconds: ?f64 = null,
    interval_us: ?u32 = null,
};

fn startReprofile(state: *State, arena: std.mem.Allocator, body: []const u8) Response {
    if (state.reprofile != null) return errorJson(arena, 409, "a re-profile is already running; ask again when it has answered");
    const req = std.json.parseFromSliceLeaky(ProfileRequest, arena, if (body.len == 0) "{}" else body, .{ .ignore_unknown_fields = true }) catch
        return errorJson(arena, 400, "body must be JSON: {\"inputs\": [names], \"passes\"?: [\"cpu\", \"allocs\"], \"seconds\"?: N}");
    // Owned by the state: the child reads it after the fork, and the
    // parent's copy lives until the answer is sent.
    const gpa = state.gpa;
    var workload: std.ArrayList(profile_command.Item) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    if (req.all) {
        for (state.entries.items) |e| workload.append(gpa, .{ .name = e.name, .bytes = e.bytes }) catch {};
    } else {
        const wanted = req.inputs orelse return errorJson(arena, 400, "inputs is required (or \"all\": true)");
        for (wanted) |n| {
            const e = state.find(n) orelse {
                workload.deinit(gpa);
                return errorJson(arena, 404, std.fmt.allocPrint(arena, "no input named {s}", .{n}) catch "no such input");
            };
            workload.append(gpa, .{ .name = e.name, .bytes = e.bytes }) catch {};
            names.append(arena, e.name) catch {};
        }
    }
    if (workload.items.len == 0) return errorJson(arena, 400, "no inputs to profile");
    var cpu = true;
    var allocs = true;
    if (req.passes) |passes| {
        cpu = false;
        allocs = false;
        for (passes) |p| {
            if (std.mem.eql(u8, p, "cpu")) cpu = true else if (std.mem.eql(u8, p, "allocs")) allocs = true else if (std.mem.eql(u8, p, "metrics")) {} else return errorJson(arena, 400, "passes are metrics, cpu and allocs");
        }
    }
    const seconds = std.math.clamp(req.seconds orelse default_reprofile_seconds, 0.05, max_reprofile_seconds);
    const interval_us = std.math.clamp(req.interval_us orelse state.config.options.interval_us, 20, 1_000_000);
    const source = if (req.all)
        std.fmt.allocPrint(gpa, "re-profile of all {d} inputs", .{workload.items.len}) catch "re-profile"
    else
        std.fmt.allocPrint(gpa, "re-profile of {s}", .{std.mem.join(arena, ", ", names.items) catch "inputs"}) catch "re-profile";
    const note = std.fmt.allocPrint(gpa, "re-profiled on request by the running target: {d} input(s), cpu pass {s}, allocation pass {s}", .{
        workload.items.len,
        if (cpu) (std.fmt.allocPrint(arena, "{d:.2} s at {d} us", .{ seconds, interval_us }) catch "on") else "skipped",
        if (allocs) "on" else "skipped",
    }) catch "re-profiled on request";
    const notes = gpa.dupe([]const u8, &.{note}) catch &.{};
    const job = gpa.create(Reprofile) catch return errorJson(arena, 500, "out of memory");
    job.* = .{
        .session = state.config.session,
        .workload = workload.items,
        .settings = .{
            .time_s = seconds,
            .interval_us = interval_us,
            .timer = state.config.options.timer,
            .cpu = cpu,
            .allocs = allocs,
            .source = source,
            .notes = notes,
        },
        .all = req.all,
        .ticket = state.next_ticket,
        .started_ns = serve.nowNs(),
    };
    state.next_ticket += 1;
    job.job.fork(runChild, job) catch |err| {
        gpa.destroy(job);
        return errorJson(arena, 500, @errorName(err));
    };
    // The answer can be large (sources, every stack).
    job.job.out_cap = 512 << 20;
    job.job.deadline_ns = serve.nowNs() + @as(u64, @intFromFloat((seconds * 4 + 60) * 1e9));
    print("re-profiling {d} input(s) ({d:.2} s cpu) in child {d}\n", .{ workload.items.len, seconds, job.job.pid });
    state.reprofile = job;
    return .{ .later = job.ticket };
}

fn runChild(ctx: *anyopaque, fd: c_int) noreturn {
    const job: *Reprofile = @ptrCast(@alignCast(ctx));
    counters.afterFork();
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const result = profile_command.profile(job.session, arena_state.allocator(), job.workload, job.settings);
    var left: []const u8 = result.json;
    while (left.len > 0) {
        const n = std.c.write(fd, left.ptr, left.len);
        if (n <= 0) std.c._exit(3);
        left = left[@intCast(n)..];
    }
    std.c._exit(0);
}

fn later(ctx: *anyopaque, arena: std.mem.Allocator, ticket: u32) ?Response {
    const state: *State = @ptrCast(@alignCast(ctx));
    const job = state.reprofile orelse return errorJson(arena, 410, "that re-profile is gone");
    if (job.ticket != ticket) return errorJson(arena, 410, "that re-profile is gone");
    if (!job.job.finished()) return null;
    defer {
        job.job.deinit(state.gpa);
        state.gpa.destroy(job);
        state.reprofile = null;
    }
    const secs = @as(f64, @floatFromInt(serve.nowNs() - job.started_ns)) / 1e9;
    if (!job.job.succeeded()) {
        var buf: [64]u8 = undefined;
        const why = job.job.outcome(&buf);
        print("  re-profile failed: the child {s} after {d:.2} s\n", .{ why, secs });
        return errorJson(arena, 502, std.fmt.allocPrint(arena, "the re-profile's child process {s}; the target's console has its output", .{why}) catch "the re-profile failed");
    }
    const json = arena.dupe(u8, job.job.out.items) catch return errorJson(arena, 500, "out of memory");
    if (job.all) {
        state.full_json = state.gpa.dupe(u8, json) catch state.full_json;
    }
    print("  re-profile done in {d:.2} s\n", .{secs});
    return .{ .body = json };
}

fn tick(ctx: *anyopaque) void {
    const state: *State = @ptrCast(@alignCast(ctx));
    if (state.reprofile) |job| job.job.poll(state.gpa);
}

fn fds(ctx: *anyopaque, out: *std.ArrayList(c_int), gpa: std.mem.Allocator) void {
    const state: *State = @ptrCast(@alignCast(ctx));
    if (state.reprofile) |job| job.job.addFds(out, gpa);
}

fn shutdown(ctx: *anyopaque) void {
    const state: *State = @ptrCast(@alignCast(ctx));
    if (state.reprofile) |job| job.job.kill(state.gpa);
}

pub fn run(config: Config) noreturn {
    const gpa = std.heap.c_allocator;
    const state = gpa.create(State) catch profile_command.fail("out of memory", .{});
    state.* = .{ .gpa = gpa, .config = config, .full_json = config.full.json };
    for (config.workload, 0..) |item, i| {
        const row: ?model.InputRow = if (i < config.full.rows.len) config.full.rows[i] else null;
        if (state.by_name.contains(item.name)) continue;
        state.by_name.put(gpa, item.name, state.entries.items.len) catch profile_command.fail("out of memory", .{});
        state.entries.append(gpa, .{ .name = item.name, .bytes = item.bytes, .row = row }) catch profile_command.fail("out of memory", .{});
    }
    const what = std.fmt.allocPrint(gpa, "the profile of {s}", .{profile_command.targetName()}) catch "the profile";
    serve.run(.{ .ctx = state, .handle = handle, .later = later, .tick = tick, .fds = fds, .shutdown = shutdown, .what = what }, .{ .port = config.options.port, .open_browser = config.options.open_browser });
}
