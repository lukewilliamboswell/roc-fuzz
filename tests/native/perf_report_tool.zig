//! Render a roc-fuzz-profile/0 JSON file without a fuzz target.
//! usage: perf_report_tool PROFILE.json OUTDIR [BASELINE.json]
//! Build: zig build-exe --dep report -Mroot=tests/native/perf_report_tool.zig -Mreport=src/perf/report.zig -lc

const std = @import("std");
const report = @import("report");

fn readFile(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    const file = std.c.fopen(path_z.ptr, "rb") orelse return error.CannotReadFile;
    defer _ = std.c.fclose(file);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [1 << 16]u8 = undefined;
    while (true) {
        const n = std.c.fread(&buf, 1, buf.len, file);
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        _ = std.c.write(2, "usage: perf_report_tool PROFILE.json OUTDIR [BASELINE.json]\n", 61);
        std.c._exit(2);
    }
    const profile = try readFile(gpa, args[1]);
    if (args.len > 3) {
        const baseline = try readFile(gpa, args[3]);
        try report.writeDiff(gpa, args[2], profile, baseline);
    } else {
        try report.write(gpa, args[2], profile);
    }
    report.printSummary(profile);
}
