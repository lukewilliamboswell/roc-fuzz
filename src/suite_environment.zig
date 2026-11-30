//! Provenance that can be observed by the running executable.
const std = @import("std");
const builtin = @import("builtin");
const Database = @import("report_db.zig").Database;
const Allocator = std.mem.Allocator;
extern "c" fn fgets(buffer: [*]u8, size: c_int, file: *std.c.FILE) ?[*:0]u8;
extern "c" fn ferror(file: *std.c.FILE) c_int;
extern "c" fn sysconf(name: c_int) c_long;

pub fn save(a: Allocator, io: std.Io, d: Database) !void {
    const executable = std.process.executablePathAlloc(io, a) catch null;
    const binary_sha = if (executable) |path| binaryDigest(a, path) else null;
    var uname: std.c.utsname = undefined;
    const os_release = if (std.c.uname(&uname) == 0) std.mem.span(@as([*:0]const u8, &uname.release)) else null;
    const page = sysconf(if (builtin.os.tag == .macos) 29 else 30);
    var cpu_model: ?[]const u8 = null;
    var physical: ?u64 = null;
    var logical: ?u64 = null;
    var p_cores: ?u64 = null;
    var e_cores: ?u64 = null;
    var ram: ?u64 = null;
    var virtualized: ?bool = null;
    if (builtin.os.tag == .macos) {
        cpu_model = sysctlString(a, "machdep.cpu.brand_string");
        if (sysctl(u32, "hw.physicalcpu")) |count| physical = count;
        if (sysctl(u32, "hw.logicalcpu")) |count| logical = count;
        if (sysctl(u32, "hw.perflevel0.physicalcpu")) |count| p_cores = count;
        if (sysctl(u32, "hw.perflevel1.physicalcpu")) |count| e_cores = count;
        ram = sysctl(u64, "hw.memsize");
        if (sysctl(u32, "kern.hv_vmm_present")) |v| virtualized = v != 0;
    } else {
        const logical_count = sysconf(84);
        if (logical_count > 0) logical = @intCast(logical_count);
        const pages = sysconf(85);
        if (pages > 0 and page > 0) ram = @as(u64, @intCast(pages)) *| @as(u64, @intCast(page));
        if (readCpuInfo(a)) |info| {
            cpu_model = info.model;
            physical = info.physical;
            virtualized = info.virtualized;
        }
    }
    const rev = git(a, io, &.{ "git", "rev-parse", "HEAD" });
    const branch = if (rev != null) git(a, io, &.{ "git", "symbolic-ref", "--quiet", "--short", "HEAD" }) else null;
    const status = if (rev != null) git(a, io, &.{ "git", "status", "--porcelain", "--untracked-files=no" }) else null;
    try d.run(
        \\UPDATE run_meta SET executable=coalesce(?,executable),binary_sha256=?,os_version=?,page_size=?,cpu_model=?,
        \\ physical_cores=?,logical_cores=?,p_cores=?,e_cores=?,ram_bytes=?,virtualized=?,
        \\ git_rev=?,git_branch=?,git_dirty=?,roc_version=?,platform_release=?,platform_sha256=?
        \\WHERE id=1
    , .{
        executable,                       binary_sha,                      os_release, if (page > 0) @as(?u64, @intCast(page)) else null,      cpu_model,
        physical,                         logical,                         p_cores,    e_cores,                                                ram,
        virtualized,                      rev,                             branch,     if (status) |text| @as(?bool, text.len != 0) else null, env("ROC_STAR_ROC_VERSION"),
        env("ROC_STAR_PLATFORM_RELEASE"), env("ROC_STAR_PLATFORM_SHA256"),
    });
}

fn env(key: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(key) orelse return null;
    return if (value[0] != 0) std.mem.span(value) else null;
}

fn sysctl(comptime T: type, field: [*:0]const u8) ?T {
    var value: T = undefined;
    var len: usize = @sizeOf(T);
    return if (std.c.sysctlbyname(field, &value, &len, null, 0) == 0 and len == @sizeOf(T)) value else null;
}

fn sysctlString(a: Allocator, field: [*:0]const u8) ?[]const u8 {
    var len: usize = 0;
    if (std.c.sysctlbyname(field, null, &len, null, 0) != 0 or len == 0 or len > 4096) return null;
    const value = a.alloc(u8, len) catch return null;
    if (std.c.sysctlbyname(field, value.ptr, &len, null, 0) != 0) return null;
    return std.mem.sliceTo(value[0..len], 0);
}

fn git(a: Allocator, io: std.Io, args: []const []const u8) ?[]const u8 {
    const result = std.process.run(a, io, .{ .argv = args, .stdout_limit = .limited(64 * 1024), .stderr_limit = .limited(4096) }) catch return null;
    if (!result.term.success()) return null;
    return std.mem.trim(u8, result.stdout, " \r\t\n");
}

fn binaryDigest(a: Allocator, path: []const u8) ?[]const u8 {
    const terminated = a.dupeSentinel(u8, path, 0) catch return null;
    const file = std.c.fopen(terminated, "rb") orelse return null;
    defer _ = std.c.fclose(file);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [65536]u8 = undefined;
    while (true) {
        const n = std.c.fread(&buffer, 1, buffer.len, file);
        sha.update(buffer[0..n]);
        if (n < buffer.len) break;
    }
    if (ferror(file) != 0) return null;
    return a.dupe(u8, &std.fmt.bytesToHex(&sha.finalResult(), .lower)) catch null;
}

const CpuInfo = struct { model: ?[]const u8 = null, physical: ?u64 = null, virtualized: ?bool = null };

fn readCpuInfo(a: Allocator) ?CpuInfo {
    const file = std.c.fopen("/proc/cpuinfo", "rb") orelse return null;
    defer _ = std.c.fclose(file);
    var result: CpuInfo = .{};
    var cores: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var socket: ?u32 = null;
    var core: ?u32 = null;
    var line: [16 * 1024]u8 = undefined;
    while (fgets(&line, line.len, file)) |row| {
        const content = std.mem.trim(u8, std.mem.span(row), " \r\t\n");
        if (content.len == 0) {
            if (socket != null and core != null) cores.put(a, (@as(u64, socket.?) << 32) | core.?, {}) catch return null;
            socket = null;
            core = null;
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, content, ':') orelse continue;
        const key = std.mem.trimEnd(u8, content[0..colon], " \t");
        const value = std.mem.trimStart(u8, content[colon + 1 ..], " \t");
        if (std.mem.eql(u8, key, "model name") and result.model == null) {
            result.model = a.dupe(u8, value) catch return null;
        } else if (std.mem.eql(u8, key, "physical id")) {
            socket = std.fmt.parseInt(u32, value, 10) catch null;
        } else if (std.mem.eql(u8, key, "core id")) {
            core = std.fmt.parseInt(u32, value, 10) catch null;
        } else if (std.mem.eql(u8, key, "flags") and result.virtualized == null) {
            var flags = std.mem.tokenizeScalar(u8, value, ' ');
            result.virtualized = while (flags.next()) |flag| {
                if (std.mem.eql(u8, flag, "hypervisor")) break true;
            } else false;
        }
    }
    if (socket != null and core != null) cores.put(a, (@as(u64, socket.?) << 32) | core.?, {}) catch return null;
    if (cores.count() > 0) result.physical = cores.count();
    return result;
}
