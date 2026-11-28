//! Hardware counters for the profiler's own process: retired instructions
//! and CPU cycles, read before and after one call into Roc.
//!
//! macOS serves both unprivileged through `proc_pid_rusage(RUSAGE_INFO_V4)`.
//! Linux can implement the same interface with `perf_event_open`, which also
//! offers cache and branch misses; it is not implemented yet.

const std = @import("std");
const builtin = @import("builtin");

pub const Reading = struct { instructions: u64 = 0, cycles: u64 = 0 };

pub const available = builtin.os.tag == .macos;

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

pub inline fn read() Reading {
    if (!available) return .{};
    var info: RusageInfoV4 = undefined;
    if (proc_pid_rusage(pid, rusage_info_v4, &info) != 0) return .{};
    return .{ .instructions = info.instructions, .cycles = info.cycles };
}

/// The cost of an empty read-to-read interval, subtracted from every delta.
pub var overhead: Reading = .{};

/// Measure the fixed cost of a back-to-back pair of reads (minimum of many).
pub fn calibrate() void {
    pid = std.c.getpid();
    if (!available) return;
    var best: Reading = .{ .instructions = std.math.maxInt(u64), .cycles = std.math.maxInt(u64) };
    for (0..200) |_| {
        const a = read();
        const b = read();
        best.instructions = @min(best.instructions, b.instructions -% a.instructions);
        best.cycles = @min(best.cycles, b.cycles -% a.cycles);
    }
    overhead = best;
}

pub fn delta(before: Reading, after: Reading) Reading {
    return .{
        .instructions = (after.instructions -% before.instructions) -| overhead.instructions,
        .cycles = (after.cycles -% before.cycles) -| overhead.cycles,
    };
}
