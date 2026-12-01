//! Target-to-supervisor telemetry. Only the suite worker owns this descriptor.
//! Its subprocesses retain their ordinary stdout/stderr and close the stream
//! on exec. The supervisor commits complete frames, independently of exit.
const std = @import("std");

pub const max_payload = 64 * 1024 * 1024;
pub const header_size = 8;
var fd: ?c_int = null;

pub const Tag = enum(u32) {
    model_runs = 1,
    model_depth_frontier,
    model_rules,
    model_events,
    model_trace_steps,
    model_abstract_edges,
    solve_claims,
    solve_variables,
    solve_blast_ops,
    solve_eval_nodes,
    solve_start,
    verdict,
    fuzz_tick,
    fuzz_example,
    fuzz_goal,
    fuzz_report,
    fuzz_witness,
    bench_case,
    bench_report,
    profile_report,
    profile_witness,
    run_measurement,
    fuzz_frontier = 24,
    model_fuzz,
    fuzz_region_summary = 26,
    fuzz_witness_text,
    fuzz_shrink,
    worker_note = 29,
    mutant_summary = 30,
    mutant_result = 31,
};

pub fn attach() !void {
    const channel = std.c.fcntl(1, std.c.F.DUPFD_CLOEXEC, @as(c_int, 3));
    if (channel < 0) return error.NoTelemetryChannel;
    errdefer _ = std.c.close(channel);
    if (std.c.dup2(2, 1) < 0) return error.CannotRedirectWorkerOutput;
    fd = channel;
}

pub fn active() bool {
    return fd != null;
}

fn write(channel: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = std.c.write(channel, left.ptr, left.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) std.c._exit(2);
        left = left[@intCast(n)..];
    }
}

pub fn emitRaw(tag: Tag, payload: []const u8) void {
    const channel = fd orelse return;
    if (payload.len > max_payload) std.c._exit(2);
    var header: [header_size]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @backingInt(tag), .little);
    std.mem.writeInt(u32, header[4..8], @intCast(payload.len), .little);
    write(channel, &header);
    write(channel, payload);
}

pub fn emit(tag: Tag, value: anytype) void {
    if (!active()) return;
    const gpa = std.heap.c_allocator;
    const bytes = std.json.Stringify.valueAlloc(gpa, value, .{}) catch std.c._exit(2);
    defer gpa.free(bytes);
    emitRaw(tag, bytes);
}

/// Binary witness records preserve arbitrary bytes without JSON escaping.
pub fn emitWitness(bytes: []const u8, shown: ?[]const u8) void {
    const channel = fd orelse return;
    const shown_text = shown orelse "";
    if (bytes.len + shown_text.len + 4 > max_payload) std.c._exit(2);
    var header: [header_size + 4]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @backingInt(Tag.profile_witness), .little);
    std.mem.writeInt(u32, header[4..8], @intCast(bytes.len + shown_text.len + 4), .little);
    std.mem.writeInt(u32, header[8..12], @intCast(shown_text.len), .little);
    write(channel, &header);
    write(channel, shown_text);
    write(channel, bytes);
}
