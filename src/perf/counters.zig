//! Hardware counters for the profiler's workload: retired instructions
//! and CPU cycles, read before and after one call into Roc.
//!
//! macOS serves both unprivileged through `proc_pid_rusage(RUSAGE_INFO_V4)`.
//! Linux reads a pinned perf event group on the calling thread, excluding
//! the kernel and hypervisor.

const std = @import("std");
const builtin = @import("builtin");

pub const Reading = struct { instructions: u64 = 0, cycles: u64 = 0 };

pub var available = false;

/// `struct rusage_info_v4` from <sys/resource.h>.
const RusageInfoV4 = extern struct {
    uuid: [16]u8,
    user_time: u64,
    system_time: u64,
    pkg_idle_wkups: u64,
    interrupt_wkups: u64,
    pageins: u64,
    wired_size: u64,
    resident_size: u64,
    phys_footprint: u64,
    proc_start_abstime: u64,
    proc_exit_abstime: u64,
    child_user_time: u64,
    child_system_time: u64,
    child_pkg_idle_wkups: u64,
    child_interrupt_wkups: u64,
    child_pageins: u64,
    child_elapsed_abstime: u64,
    diskio_bytesread: u64,
    diskio_byteswritten: u64,
    cpu_time_qos_default: u64,
    cpu_time_qos_maintenance: u64,
    cpu_time_qos_background: u64,
    cpu_time_qos_utility: u64,
    cpu_time_qos_legacy: u64,
    cpu_time_qos_user_initiated: u64,
    cpu_time_qos_user_interactive: u64,
    billed_system_time: u64,
    serviced_system_time: u64,
    logical_writes: u64,
    lifetime_max_phys_footprint: u64,
    instructions: u64,
    cycles: u64,
    billed_energy: u64,
    serviced_energy: u64,
    interval_max_phys_footprint: u64,
    runnable_time: u64,
};
const rusage_info_v4 = 4;
extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *RusageInfoV4) c_int;

var pid: c_int = 0;
var initialized = false;
var perf_fds: ?[2]std.c.fd_t = null;

const linux = std.os.linux;
// PERF_FORMAT_GROUP: nr followed by one value per event, in group order.
const perf_format_group = 1 << 3;

fn openPerfEvent(event: linux.PERF.COUNT.HW, leader: std.c.fd_t) ?std.c.fd_t {
    var attr: linux.perf_event_attr = .{
        .type = .HARDWARE,
        .config = @backingInt(event),
        .read_format = perf_format_group,
        .flags = .{
            .disabled = leader == -1,
            .pinned = leader == -1,
            .exclude_kernel = true,
            .exclude_hv = true,
        },
    };
    const fd = linux.perf_event_open(&attr, 0, -1, leader, linux.PERF.FLAG.FD_CLOEXEC);
    return if (linux.errno(fd) == .SUCCESS) @intCast(fd) else null;
}

fn openPerfGroup() ![2]std.c.fd_t {
    const leader = openPerfEvent(.INSTRUCTIONS, -1) orelse return error.PerfUnavailable;
    errdefer _ = std.c.close(leader);
    const cycles = openPerfEvent(.CPU_CYCLES, leader) orelse return error.PerfUnavailable;
    errdefer _ = std.c.close(cycles);
    const result = linux.ioctl(leader, linux.PERF.EVENT_IOC.ENABLE, linux.PERF.IOC_FLAG_GROUP);
    if (linux.errno(result) != .SUCCESS or readPerfGroup(leader) == null) return error.PerfUnavailable;
    return .{ leader, cycles };
}

fn readPerfGroup(leader: std.c.fd_t) ?Reading {
    var data: [3]u64 = undefined;
    while (true) {
        const n = std.c.read(leader, std.mem.asBytes(&data).ptr, @sizeOf(@TypeOf(data)));
        if (n == -1 and std.posix.errno(n) == .INTR) continue;
        if (n != @sizeOf(@TypeOf(data)) or data[0] != 2) return null;
        return .{ .instructions = data[1], .cycles = data[2] };
    }
}

fn readBackend() ?Reading {
    if (builtin.os.tag == .linux) {
        const fds = perf_fds orelse return null;
        return readPerfGroup(fds[0]);
    }
    if (builtin.os.tag != .macos) return null;
    var info: RusageInfoV4 = undefined;
    if (proc_pid_rusage(pid, rusage_info_v4, &info) != 0) return null;
    return .{ .instructions = info.instructions, .cycles = info.cycles };
}

fn disable() void {
    if (perf_fds) |fds| for (fds) |fd| {
        _ = std.c.close(fd);
    };
    perf_fds = null;
    available = false;
    overhead = .{};
}

fn verifyCounting() bool {
    // Opening a perf fd or getting a successful rusage status does not prove
    // the counters are advancing, particularly under a VM or restricted PMU.
    for (0..3) |_| {
        const before = readBackend() orelse return false;
        for (0..4096) |_| asm volatile ("nop");
        const after = readBackend() orelse return false;
        if (after.instructions > before.instructions and after.cycles > before.cycles) return true;
    }
    return false;
}

fn openBackend() void {
    if (builtin.os.tag == .linux) {
        perf_fds = openPerfGroup() catch null;
    } else if (builtin.os.tag == .macos) {
        pid = std.c.getpid();
    }
    available = verifyCounting();
    if (!available) disable();
}

pub inline fn read() Reading {
    if (!available) return .{};
    return readBackend() orelse {
        // Pinned groups can become unschedulable after migration. A failed
        // read on either platform invalidates the counter channel.
        disable();
        return .{};
    };
}

/// The cost of an empty read-to-read interval, subtracted from every delta.
pub var overhead: Reading = .{};

/// Measure the fixed cost of a back-to-back pair of reads (minimum of many).
pub fn calibrate() void {
    if (!initialized) {
        initialized = true;
        openBackend();
    }
    if (!available) return;
    var best: Reading = .{ .instructions = std.math.maxInt(u64), .cycles = std.math.maxInt(u64) };
    for (0..200) |_| {
        const a = read();
        const b = read();
        if (!available) return;
        best.instructions = @min(best.instructions, b.instructions -| a.instructions);
        best.cycles = @min(best.cycles, b.cycles -| a.cycles);
    }
    overhead = best;
}

/// In a forked child: reopen counters for this process and verify its own
/// readings. Keep the parent calibration when both backends are available.
pub fn afterFork() void {
    if (!initialized) return;
    const prior_overhead = overhead;
    disable();
    openBackend();
    if (available) overhead = prior_overhead;
}

pub fn delta(before: Reading, after: Reading) Reading {
    return .{
        .instructions = (after.instructions -| before.instructions) -| overhead.instructions,
        .cycles = (after.cycles -| before.cycles) -| overhead.cycles,
    };
}

test "Linux perf group counts user-space instructions and cycles" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fds = openPerfGroup() catch return error.SkipZigTest;
    defer {
        for (fds) |fd| _ = std.c.close(fd);
    }

    const before = readPerfGroup(fds[0]) orelse return error.CounterReadFailed;
    for (0..4096) |_| asm volatile ("nop");
    const after = readPerfGroup(fds[0]) orelse return error.CounterReadFailed;
    try std.testing.expect(after.instructions -| before.instructions >= 4096);
    try std.testing.expect(after.cycles > before.cycles);
}

test "calibration publishes hardware counters only after a positive delta" {
    calibrate();
    if (!available) return error.SkipZigTest;
    const before = read();
    for (0..4096) |_| asm volatile ("nop");
    const after = read();
    try std.testing.expect(after.instructions > before.instructions);
    try std.testing.expect(after.cycles > before.cycles);
}
