//! Statistics for `TARGET bench`: a per-metric summary of the runs of one
//! case (as `poop` reports them), and growth fits of a cost against size
//! with a plain-words complexity class.

const std = @import("std");

pub const Summary = struct {
    min: u64 = 0,
    median: f64 = 0,
    mean: f64 = 0,
    max: u64 = 0,
    stddev: f64 = 0,
    /// Median absolute deviation from the median (unscaled).
    mad: f64 = 0,
    /// Runs outside Tukey's fences: below Q1 - 1.5 IQR or above Q3 + 1.5 IQR.
    outliers: usize = 0,
    /// Lower and upper quartiles.
    q1: f64 = 0,
    q3: f64 = 0,
    n: usize = 0,
};

fn quantileSorted(sorted: []const u64, q: f64) f64 {
    if (sorted.len == 0) return 0;
    if (sorted.len == 1) return @floatFromInt(sorted[0]);
    const pos = q * @as(f64, @floatFromInt(sorted.len - 1));
    const lo: usize = @intFromFloat(@floor(pos));
    const hi = @min(lo + 1, sorted.len - 1);
    const frac = pos - @floor(pos);
    const a: f64 = @floatFromInt(sorted[lo]);
    const b: f64 = @floatFromInt(sorted[hi]);
    return a + (b - a) * frac;
}

/// Summarise `values` (not modified); `scratch` must be as long.
pub fn summarize(values: []const u64, scratch: []u64) Summary {
    if (values.len == 0) return .{};
    const sorted = scratch[0..values.len];
    @memcpy(sorted, values);
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
    var sum: f64 = 0;
    for (sorted) |v| sum += @floatFromInt(v);
    const n: f64 = @floatFromInt(sorted.len);
    const mean = sum / n;
    var sq: f64 = 0;
    for (sorted) |v| {
        const d = @as(f64, @floatFromInt(v)) - mean;
        sq += d * d;
    }
    const stddev = if (sorted.len > 1) @sqrt(sq / (n - 1)) else 0;
    const median = quantileSorted(sorted, 0.5);
    const q1 = quantileSorted(sorted, 0.25);
    const q3 = quantileSorted(sorted, 0.75);
    const iqr = q3 - q1;
    var outliers: usize = 0;
    for (sorted) |v| {
        const x: f64 = @floatFromInt(v);
        if (x < q1 - 1.5 * iqr or x > q3 + 1.5 * iqr) outliers += 1;
    }
    // MAD: the median of |v - median|, computed in place on the sorted copy.
    const deviations = sorted;
    for (deviations) |*v| {
        const x: f64 = @floatFromInt(v.*);
        v.* = @intFromFloat(@round(@abs(x - median)));
    }
    std.mem.sort(u64, deviations, {}, std.sort.asc(u64));
    const mad = quantileSorted(deviations, 0.5);
    var min: u64 = std.math.maxInt(u64);
    var max: u64 = 0;
    for (values) |v| {
        min = @min(min, v);
        max = @max(max, v);
    }
    return .{ .min = min, .median = median, .mean = mean, .max = max, .stddev = stddev, .mad = mad, .outliers = outliers, .q1 = q1, .q3 = q3, .n = values.len };
}

pub const Class = enum {
    constant,
    logarithmic,
    sub_linear,
    linear,
    n_log_n,
    super_linear,
    quadratic,
    cubic,
    exponential_or_worse,

    pub fn words(c: Class) []const u8 {
        return switch (c) {
            .constant => "constant",
            .logarithmic => "log n",
            .sub_linear => "sub-linear",
            .linear => "linear",
            .n_log_n => "n log n",
            .super_linear => "super-linear",
            .quadratic => "quadratic",
            .cubic => "cubic",
            .exponential_or_worse => "worse than cubic",
        };
    }
};

pub const Growth = struct {
    /// Slope of log(cost) against log(size).
    exponent: f64,
    r2: f64,
    class: Class,
    points: usize,
};

const Ls = struct { slope: f64, r2: f64 };

fn leastSquares(xs: []const f64, ys: []const f64) ?Ls {
    const n: f64 = @floatFromInt(xs.len);
    var sx: f64 = 0;
    var sy: f64 = 0;
    var sxx: f64 = 0;
    var sxy: f64 = 0;
    var syy: f64 = 0;
    for (xs, ys) |x, y| {
        sx += x;
        sy += y;
        sxx += x * x;
        sxy += x * y;
        syy += y * y;
    }
    const vx = n * sxx - sx * sx;
    const vy = n * syy - sy * sy;
    if (vx <= 1e-12 * n * n) return null;
    const slope = (n * sxy - sx * sy) / vx;
    // A perfectly constant cost fits a flat line exactly.
    const r2 = if (vy <= 1e-12 * n * n) 1.0 else ((n * sxy - sx * sy) * (n * sxy - sx * sy)) / (vx * vy);
    if (!std.math.isFinite(slope) or !std.math.isFinite(r2)) return null;
    return .{ .slope = slope, .r2 = r2 };
}

/// Fit cost = c * size^k over the points whose size and cost are positive.
/// Needs three points spanning a factor of four in size. The class is the
/// reference shape (1, log n, n, n log n, n^2, n^3) whose ratio to the cost
/// is flattest across the sizes, when one is flat to within n^0.12;
/// otherwise the exponent decides.
pub fn fit(sizes: []const f64, costs: []const f64) ?Growth {
    var xs: [64]f64 = undefined;
    var ys: [64]f64 = undefined;
    var lns: [64]f64 = undefined;
    var k: usize = 0;
    var min_size: f64 = std.math.inf(f64);
    var max_size: f64 = 0;
    for (sizes, costs) |s, c| {
        if (s <= 1 or c <= 0 or k == xs.len) continue;
        xs[k] = @log(s);
        ys[k] = @log(c);
        lns[k] = s;
        k += 1;
        min_size = @min(min_size, s);
        max_size = @max(max_size, s);
    }
    if (k < 3 or max_size < 4 * min_size) return null;
    const base = leastSquares(xs[0..k], ys[0..k]) orelse return null;
    const shapes = [_]struct { class: Class, power: f64, log: bool }{
        .{ .class = .constant, .power = 0, .log = false },
        .{ .class = .logarithmic, .power = 0, .log = true },
        .{ .class = .linear, .power = 1, .log = false },
        .{ .class = .n_log_n, .power = 1, .log = true },
        .{ .class = .quadratic, .power = 2, .log = false },
        .{ .class = .cubic, .power = 3, .log = false },
    };
    var best: ?Class = null;
    var best_slope: f64 = std.math.inf(f64);
    for (shapes) |shape| {
        var residual: [64]f64 = undefined;
        for (0..k) |i| {
            var g = shape.power * xs[i];
            if (shape.log) g += @log(@log(lns[i]));
            residual[i] = ys[i] - g;
        }
        const r = leastSquares(xs[0..k], residual[0..k]) orelse continue;
        if (@abs(r.slope) < @abs(best_slope)) {
            best_slope = r.slope;
            best = shape.class;
        }
    }
    const e = base.slope;
    const class: Class = if (best != null and @abs(best_slope) <= 0.12) best.? else if (e < 0.15) .constant else if (e < 0.85) .sub_linear else if (e < 1.15) .linear else if (e < 1.8) .super_linear else if (e < 2.4) .quadratic else if (e < 3.4) .cubic else .exponential_or_worse;
    return .{ .exponent = e, .r2 = base.r2, .class = class, .points = k };
}

test "summary of a small series" {
    var scratch: [5]u64 = undefined;
    const s = summarize(&.{ 5, 1, 3, 2, 100 }, &scratch);
    try std.testing.expectEqual(@as(u64, 1), s.min);
    try std.testing.expectEqual(@as(u64, 100), s.max);
    try std.testing.expectEqual(@as(f64, 3), s.median);
    try std.testing.expectEqual(@as(usize, 1), s.outliers);
    try std.testing.expectEqual(@as(f64, 2), s.mad);
}

test "growth classes" {
    const sizes = [_]f64{ 64, 128, 256, 512, 1024, 2048, 4096 };
    var costs: [7]f64 = undefined;
    for (sizes, 0..) |s, i| costs[i] = 3 * s * s + 10 * s;
    try std.testing.expectEqual(Class.quadratic, fit(&sizes, &costs).?.class);
    for (sizes, 0..) |s, i| costs[i] = 7 * s + 100;
    try std.testing.expectEqual(Class.linear, fit(&sizes, &costs).?.class);
    for (sizes, 0..) |s, i| costs[i] = 2 * s * @log(s);
    try std.testing.expectEqual(Class.n_log_n, fit(&sizes, &costs).?.class);
    for (sizes, 0..) |_, i| costs[i] = 500;
    try std.testing.expectEqual(Class.constant, fit(&sizes, &costs).?.class);
}
