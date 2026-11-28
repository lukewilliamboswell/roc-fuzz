//! Verification tool for src/perf/symbols.zig.
//!
//! Build:
//!   zig build-exe -O ReleaseFast -lc --dep symbols -Mroot=tests/native/perf_symbols_tool.zig \
//!     -Msymbols=src/perf/symbols.zig -femit-bin=perf_symbols_tool
//!
//! Usage:
//!   perf_symbols_tool BIN ADDR...        resolve file addresses (hex)
//!   perf_symbols_tool BIN --stats        functions()/lineRows() counts, hash-name share
//!   perf_symbols_tool BIN --sample N     print N 4-byte-aligned addresses spread over Roc functions
//!   perf_symbols_tool BIN --atos ADDR... print each chain as atos would (linkage (Module:line)), one line per address
//!   perf_symbols_tool --self             resolve this tool's own code via openSelf (proves slide handling)
const std = @import("std");
const symbols = @import("symbols");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buf: [64 * 1024]u8 = undefined;
    var fw: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buf);
    const out = &fw.interface;
    defer out.flush() catch {};

    if (args.len >= 2 and std.mem.eql(u8, args[1], "--self")) {
        var s = try symbols.Symbolizer.openSelf(gpa);
        defer s.deinit();
        try out.print("slide=0x{x} hasDebugInfo={}\n", .{ s.slide, s.hasDebugInfo() });
        const pcs = [_]usize{ @intFromPtr(&anchorFunction), @intFromPtr(&anchorFunction) + 4, @intFromPtr(&main) };
        for (pcs) |pc| try printChain(out, &s, pc);
        return;
    }
    if (args.len < 3) {
        try out.print("usage: perf_symbols_tool BIN (--stats | --sample N | --atos ADDR... | ADDR...) | --self\n", .{});
        return;
    }
    var t: Timer = .start();
    var s = try symbols.Symbolizer.openPath(gpa, args[1]);
    defer s.deinit();
    const open_ns = t.read();

    if (std.mem.eql(u8, args[2], "--stats")) {
        const fs = s.functions();
        var hash_only: usize = 0;
        for (fs) |f| {
            if (std.mem.find(u8, f.name, "#") != null) hash_only += 1;
        }
        var line0: usize = 0;
        for (s.lineRows()) |r| {
            if (r.line == 0) line0 += 1;
        }
        try out.print("open: {d} us\nhasDebugInfo: {}\nfunctions: {d} (hash-only names: {d})\nlineRows: {d} (line 0: {d})\n", .{ open_ns / 1000, s.hasDebugInfo(), fs.len, hash_only, s.lineRows().len, line0 });
        // Distinct functions seen as frames (inlined included) over all line rows.
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        var seen_hash: usize = 0;
        var frames: [symbols.max_frames_per_pc]symbols.Frame = undefined;
        var max_depth: usize = 0;
        var kinds: [6]usize = @splat(0);
        for (s.lineRows()) |r| {
            const chain = s.resolve(r.pc, &frames);
            max_depth = @max(max_depth, chain.len);
            for (chain) |f| {
                const gop = try seen.getOrPut(gpa, f.name);
                if (!gop.found_existing) {
                    kinds[@backingInt(f.kind)] += 1;
                    if (std.mem.find(u8, f.name, "#") != null) seen_hash += 1;
                }
            }
        }
        try out.print("distinct frame names over all rows: {d} (hash-derived: {d}); max chain depth {d}\n", .{ seen.count(), seen_hash, max_depth });
        for (kinds, 0..) |c, i| try out.print("  {s}: {d}\n", .{ @tagName(@as(symbols.Kind, @fromBackingInt(@intCast(i)))), c });
        for (fs) |f| try out.print("  fn {s} [{s}:{d}] 0x{x}-0x{x}\n", .{ f.name, f.module, f.decl_line, f.low_pc, f.high_pc });
        return;
    }
    if (std.mem.eql(u8, args[2], "--sample")) {
        const n = try std.fmt.parseInt(usize, args[3], 10);
        const fs = s.functions();
        var total: u64 = 0;
        for (fs) |f| total += (f.high_pc - f.low_pc) / 4;
        if (total == 0) return;
        var k: usize = 0;
        while (k < n) : (k += 1) {
            // Evenly spaced over all instructions of all Roc functions, with a jitter.
            var idx: u64 = (@as(u64, k) * total) / n + (@as(u64, k) * 2654435761) % @max(1, total / n);
            for (fs) |f| {
                const cnt = (f.high_pc - f.low_pc) / 4;
                if (idx < cnt) {
                    try out.print("0x{x}\n", .{f.low_pc + idx * 4});
                    break;
                }
                idx -= cnt;
            }
        }
        return;
    }
    if (std.mem.eql(u8, args[2], "--atos")) {
        var frames: [symbols.max_frames_per_pc]symbols.Frame = undefined;
        var links: [symbols.max_frames_per_pc][]const u8 = undefined;
        t.reset();
        var resolved: usize = 0;
        for (args[3..]) |a| {
            const pc = try parseAddr(a);
            const chain = s.resolve(pc, &frames);
            resolved += 1;
            const lk = s.linkageChain(pc, &links);
            try out.print("{s}\t", .{a});
            for (chain, 0..) |f, i| {
                const name = if (i < lk.len) lk[i] else f.name;
                if (i != 0) try out.print(" | ", .{});
                try out.print("{s} ({s}:{d})", .{ name, f.module, f.line });
            }
            try out.print("\n", .{});
        }
        std.debug.print("resolved {d} addresses in {d} us (open {d} us)\n", .{ resolved, t.read() / 1000, open_ns / 1000 });
        return;
    }
    for (args[2..]) |a| try printChain(out, &s, try parseAddr(a));
}

fn parseAddr(a: []const u8) !usize {
    const h = if (std.mem.startsWith(u8, a, "0x")) a[2..] else a;
    return std.fmt.parseInt(usize, h, 16);
}

fn printChain(out: *std.Io.Writer, s: *symbols.Symbolizer, pc: usize) !void {
    var frames: [symbols.max_frames_per_pc]symbols.Frame = undefined;
    const chain = s.resolve(pc, &frames);
    try out.print("0x{x} isRoc={}\n", .{ pc, s.isRoc(pc) });
    for (chain) |f| try out.print("    {s}  [{s}:{d}] {s}{s}\n", .{ f.name, f.module, f.line, @tagName(f.kind), if (f.inlined) " (inlined)" else "" });
}

const Timer = struct {
    t0: u64,
    fn now() u64 {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
    }
    fn start() Timer {
        return .{ .t0 = now() };
    }
    fn read(self: *const Timer) u64 {
        return now() - self.t0;
    }
    fn reset(self: *Timer) void {
        self.t0 = now();
    }
};

noinline fn anchorFunction() callconv(.c) void {
    std.mem.doNotOptimizeAway(@as(u32, 7));
}
