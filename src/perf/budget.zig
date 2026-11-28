//! Performance budgets: a limit on what one kept input may cost, which fails
//! like any other finding. An input over budget is a failure whose witness is
//! saved, replayed and minimized like a crash.
//!
//! Budgets come from two places, both producing the same `Budget` values:
//!
//! * command-line limits, `--max-METRIC=N` and `--max-METRIC-per-byte=N`,
//!   which reach every worker process through the `ROC_FUZZ_PERF`
//!   environment variable (see search.zig `configure`);
//! * `Target.with_budget` in Roc, which travels to the host through the goal
//!   inventory as names with the reserved prefix `roc-fuzz-budget:` (no
//!   change to the generated ABI; see `parseDeclared`).
//!
//! A per-byte budget divides the cost by `max(input length, floor)`, so a tiny
//! input is not judged on fixed per-call overhead alone.

const std = @import("std");
const metrics = @import("search.zig");

pub const Metric = metrics.Metric;
pub const max_budgets = 32;
pub const declared_prefix = "roc-fuzz-budget:";

pub const Source = enum { command_line, declared };

pub const Budget = struct {
    metric: Metric,
    per_byte: bool,
    limit: u64,
    source: Source,
};

pub var list: [max_budgets]Budget = undefined;
pub var count: usize = 0;
/// Inputs shorter than this are charged as if they were this long by a
/// per-byte budget. `--per-byte-floor=N` changes it.
pub var per_byte_floor: u64 = 32;
/// Runs taken (minimum) before a budget on a noisy metric fails an input.
pub const confirm_runs = 5;

pub fn active() bool {
    return count != 0;
}

pub fn needsInstructions() bool {
    for (list[0..count]) |b| if (b.metric == .instructions) return true;
    return false;
}

/// `max-instructions-per-byte=2000` (no leading dashes) into a budget.
fn parseSpec(spec: []const u8, source: Source) !Budget {
    if (!std.mem.startsWith(u8, spec, "max-")) return error.NotABudget;
    const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return error.InvalidBudget;
    var name = spec[4..eq];
    const text = spec[eq + 1 ..];
    var per_byte = false;
    if (std.mem.endsWith(u8, name, "-per-byte")) {
        per_byte = true;
        name = name[0 .. name.len - "-per-byte".len];
    }
    const metric = metrics.metricFromFlag(name) orelse return error.UnknownBudgetMetric;
    const limit = std.fmt.parseUnsigned(u64, text, 10) catch return error.InvalidBudgetValue;
    return .{ .metric = metric, .per_byte = per_byte, .limit = limit, .source = source };
}

fn add(b: Budget) !void {
    // A later limit on the same quantity replaces an earlier one: the command
    // line can tighten or loosen a declared budget for one run.
    for (list[0..count]) |*existing| {
        if (existing.metric == b.metric and existing.per_byte == b.per_byte) {
            existing.* = b;
            return;
        }
    }
    if (count == max_budgets) return error.TooManyBudgets;
    list[count] = b;
    count += 1;
}

/// A command-line argument `--max-…=N`. Returns false for anything else.
pub fn parseFlag(arg: []const u8) !bool {
    if (!std.mem.startsWith(u8, arg, "--max-")) return false;
    // `--max-input-size` belongs to the runner.
    if (std.mem.startsWith(u8, arg, "--max-input-size")) return false;
    try add(try parseSpec(arg[2..], .command_line));
    return true;
}

/// A goal-inventory name declared by `Target.with_budget`. Returns false for
/// an ordinary goal. Command-line budgets parsed earlier win over declared
/// ones for the same quantity.
pub fn parseDeclared(name: []const u8) !bool {
    if (!std.mem.startsWith(u8, name, declared_prefix)) return false;
    const b = try parseSpec(name[declared_prefix.len..], .declared);
    for (list[0..count]) |existing| {
        if (existing.metric == b.metric and existing.per_byte == b.per_byte and existing.source == .command_line) return true;
    }
    try add(b);
    return true;
}

pub fn value(b: Budget, costs: metrics.Costs, length: usize) f64 {
    const raw: f64 = @floatFromInt(costs.get(b.metric));
    if (!b.per_byte) return raw;
    return raw / @as(f64, @floatFromInt(@max(length, per_byte_floor)));
}

pub const Violation = struct { budget: Budget, measured: f64, length: usize, runs: u32 };

/// Extra headroom a noisy metric must exceed its budget by. libFuzzer's crash
/// minimizer drives an input to the edge of its budget; inside its search
/// steps a candidate must clear the budget by this fraction, so the fresh
/// process that verifies the result (judged without it) agrees. Set from
/// `-minimize_crash_internal_step=1`; see search.zig `configure`.
pub var noisy_margin: f64 = 0;

pub fn check(costs: metrics.Costs, length: usize) ?Violation {
    for (list[0..count]) |b| {
        const v = value(b, costs, length);
        var limit: f64 = @floatFromInt(b.limit);
        if (metrics.noisy(b.metric)) limit *= 1 + noisy_margin;
        if (v > limit) return .{ .budget = b, .measured = v, .length = length, .runs = 1 };
    }
    return null;
}

/// The flag spelling of a budget, `--max-alloc-bytes-per-byte=64`.
pub fn flag(buffer: []u8, b: Budget) []const u8 {
    return std.fmt.bufPrint(buffer, "--max-{s}{s}={d}", .{ metrics.metricFlag(b.metric), if (b.per_byte) "-per-byte" else "", b.limit }) catch "";
}

/// The line the supervisor classifies as a `performance_budget` finding.
pub fn describe(buffer: []u8, v: Violation) []const u8 {
    var flag_buffer: [96]u8 = undefined;
    const runs: []const u8 = if (v.runs > 1) ", minimum of 5 runs" else "";
    if (v.budget.per_byte) {
        return std.fmt.bufPrint(buffer, "[roc-fuzz budget exceeded] {s} per byte: measured {d:.1} ({d} over {d} bytes{s}{s}), budget {d} ({s}, {s})\n", .{
            metrics.metricFlag(v.budget.metric),                                                           v.measured,
            @as(u64, @intFromFloat(v.measured * @as(f64, @floatFromInt(@max(v.length, per_byte_floor))))), v.length,
            if (v.length < per_byte_floor) " charged at the per-byte floor" else "",                       runs,
            v.budget.limit,                                                                                flag(&flag_buffer, v.budget),
            if (v.budget.source == .declared) "declared by Target.with_budget" else "command line",
        }) catch "[roc-fuzz budget exceeded]\n";
    }
    return std.fmt.bufPrint(buffer, "[roc-fuzz budget exceeded] {s}: measured {d:.0} ({d}-byte input{s}), budget {d} ({s}, {s})\n", .{
        metrics.metricFlag(v.budget.metric),                                                    v.measured, v.length, runs, v.budget.limit, flag(&flag_buffer, v.budget),
        if (v.budget.source == .declared) "declared by Target.with_budget" else "command line",
    }) catch "[roc-fuzz budget exceeded]\n";
}

/// Command-line budgets as flags, for a replay suggestion.
pub fn commandLineFlags(buffer: []u8) []const u8 {
    var used: usize = 0;
    for (list[0..count]) |b| {
        if (b.source != .command_line) continue;
        var one: [96]u8 = undefined;
        const text = std.fmt.bufPrint(buffer[used..], " {s}", .{flag(&one, b)}) catch break;
        used += text.len;
    }
    return buffer[0..used];
}

test "budget flags parse, replace and describe" {
    count = 0;
    try std.testing.expect(try parseFlag("--max-instructions-per-byte=2000"));
    try std.testing.expect(try parseFlag("--max-allocs=100"));
    try std.testing.expect(!try parseFlag("--max-input-size=10"));
    try std.testing.expect(try parseFlag("--max-allocs=50"));
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u64, 50), list[1].limit);
    try std.testing.expect(try parseDeclared("roc-fuzz-budget:max-allocs=7"));
    try std.testing.expectEqual(@as(u64, 50), list[1].limit);
    try std.testing.expect(try parseDeclared("roc-fuzz-budget:max-stack-bytes=4096"));
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectError(error.UnknownBudgetMetric, parseFlag("--max-bogus=1"));
    count = 0;
}
