//! Statistics for `TARGET bench`: a per-metric summary of the runs of one
//! case (as `poop` reports them), and growth fits of a cost against size
//! that separate a fixed cost from the part that grows and name its shape.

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

fn asFloat(value: anytype) f64 {
    return if (@TypeOf(value) == f64) value else @floatFromInt(value);
}

fn quantileSorted(comptime T: type, sorted: []const T, q: f64) f64 {
    if (sorted.len == 0) return 0;
    const pos = q * asFloat(sorted.len - 1);
    const floor = @floor(pos);
    const lo: usize = @intFromFloat(floor);
    const hi = @min(lo + 1, sorted.len - 1);
    const a = asFloat(sorted[lo]);
    const b = asFloat(sorted[hi]);
    return a + (b - a) * (pos - floor);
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
    const median = quantileSorted(u64, sorted, 0.5);
    const q1 = quantileSorted(u64, sorted, 0.25);
    const q3 = quantileSorted(u64, sorted, 0.75);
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
    const mad = quantileSorted(u64, deviations, 0.5);
    var min: u64 = std.math.maxInt(u64);
    var max: u64 = 0;
    for (values) |v| {
        min = @min(min, v);
        max = @max(max, v);
    }
    return .{ .min = min, .median = median, .mean = mean, .max = max, .stddev = stddev, .mad = mad, .outliers = outliers, .q1 = q1, .q3 = q3, .n = values.len };
}

pub const SuiteSummary = struct {
    n: usize,
    min: f64,
    p5: f64,
    q1: f64,
    median: f64,
    mean: f64,
    q3: f64,
    p95: f64,
    p99: f64,
    max: f64,
    stddev: ?f64 = null,
    mad: ?f64 = null,
    ci_low: ?f64 = null,
    ci_high: ?f64 = null,
    outliers: usize = 0,
    drift_score: ?f64 = null,
    bimodal: ?bool = null,
};

/// Statistics over all measured runs in execution order. A one-run
/// summary has no repeatability estimates. Missing samples yield no summary.
pub fn suiteSummary(allocator: std.mem.Allocator, chronological: []const f64) !?SuiteSummary {
    if (chronological.len == 0) return null;
    const sorted = try allocator.dupe(f64, chronological);
    defer allocator.free(sorted);
    var sum: f64 = 0;
    for (sorted) |value| {
        if (!std.math.isFinite(value)) return error.NonFiniteSample;
        sum += value;
    }
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    var summary: SuiteSummary = .{
        .n = sorted.len,
        .min = sorted[0],
        .p5 = quantileSorted(f64, sorted, 0.05),
        .q1 = quantileSorted(f64, sorted, 0.25),
        .median = quantileSorted(f64, sorted, 0.5),
        .mean = sum / asFloat(sorted.len),
        .q3 = quantileSorted(f64, sorted, 0.75),
        .p95 = quantileSorted(f64, sorted, 0.95),
        .p99 = quantileSorted(f64, sorted, 0.99),
        .max = sorted[sorted.len - 1],
    };
    if (sorted.len == 1) return summary;

    summary.bimodal = if (sorted.len >= 8) hasTwoModes(sorted) else null;
    const ci = bootstrapMedian(sorted);
    summary.ci_low = ci[0];
    summary.ci_high = ci[1];

    const iqr = summary.q3 - summary.q1;
    var squared: f64 = 0;
    for (sorted) |*v| {
        const value = v.*;
        const deviation = value - summary.mean;
        squared += deviation * deviation;
        if (value < summary.q1 - 1.5 * iqr or value > summary.q3 + 1.5 * iqr) summary.outliers += 1;
        v.* = @abs(value - summary.median);
    }
    summary.stddev = @sqrt(squared / asFloat(sorted.len - 1));
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    summary.mad = quantileSorted(f64, sorted, 0.5);

    // Equal-size halves exclude the middle run when the count is odd.
    const half = sorted.len / 2;
    const first = sorted[0..half];
    const last = sorted[half..][0..half];
    @memcpy(first, chronological[0..half]);
    @memcpy(last, chronological[chronological.len - half ..]);
    std.mem.sort(f64, first, {}, std.sort.asc(f64));
    std.mem.sort(f64, last, {}, std.sort.asc(f64));
    const early = quantileSorted(f64, first, 0.5);
    const late = quantileSorted(f64, last, 0.5);
    summary.drift_score = if (early != 0) (late - early) / @abs(early) else null;
    return summary;
}

/// The empirical percentile bootstrap with a deterministic random stream.
/// A uniform mapped to floor(u*n) samples the input with replacement. For the
/// median, only the middle uniform order statistics are needed. The kth of n
/// uniforms is Beta(k,n+1-k). For even n, the next is the minimum of the n-k
/// remaining uniforms conditional on the kth, all on [u,1].
fn bootstrapMedian(sorted: []const f64) [2]f64 {
    if (sorted[0] == sorted[sorted.len - 1]) return @splat(sorted[0]);
    const lower = (sorted.len + 1) / 2;
    const remaining = asFloat(sorted.len - lower);
    const even = sorted.len % 2 == 0;
    var prng = std.Random.DefaultPrng.init(0x4477_8ced_4fb0_27a3);
    const random = prng.random();
    var medians: [512]f64 = undefined;
    for (&medians) |*median| {
        const left = gamma(random, asFloat(lower));
        const right = gamma(random, remaining + 1);
        const u = left / (left + right);
        const lo = empiricalSample(sorted, u);
        if (even) {
            const fraction = -std.math.expm1(@log(1 - random.float(f64)) / remaining);
            const hi = empiricalSample(sorted, u + (1 - u) * fraction);
            median.* = lo * 0.5 + hi * 0.5;
        } else {
            median.* = lo;
        }
    }
    std.mem.sort(f64, &medians, {}, std.sort.asc(f64));
    return .{ quantileSorted(f64, &medians, 0.025), quantileSorted(f64, &medians, 0.975) };
}

fn empiricalSample(sorted: []const f64, uniform: f64) f64 {
    const index: usize = @intFromFloat(uniform * asFloat(sorted.len));
    return sorted[@min(index, sorted.len - 1)];
}

/// Marsaglia and Tsang's unit-scale Gamma sampler for shape >= 1.
/// An independent pair gives a Beta variate by normalizing their sum.
fn gamma(random: std.Random, shape: f64) f64 {
    const d = shape - 1.0 / 3.0;
    const c = 1.0 / @sqrt(9 * d);
    while (true) {
        const normal = random.floatNorm(f64);
        const x = c * normal;
        const v = 1 + x;
        if (v <= 0) continue;
        const u = 1 - random.float(f64);
        const square = normal * normal;
        // v^3 - 1 in terms of x avoids cancellation near the peak.
        const centered = x * (3 + x * (3 + x));
        if (u < 1 - 0.0331 * square * square or
            @log(u) < 0.5 * square + d * (3 * std.math.log1p(x) - centered))
            return d * v * v * v;
    }
}

/// Flag separated rails only when both sides contain substantial mass and
/// the gap exceeds the interquartile spread within either side.
fn hasTwoModes(sorted: []const f64) bool {
    const min_cluster = @max(3, (sorted.len + 4) / 5);
    for (min_cluster..sorted.len - min_cluster + 1) |split| {
        const gap = sorted[split] - sorted[split - 1];
        if (gap <= 0) continue;
        const left = sorted[0..split];
        const right = sorted[split..];
        const left_iqr = quantileSorted(f64, left, 0.75) - quantileSorted(f64, left, 0.25);
        const right_iqr = quantileSorted(f64, right, 0.75) - quantileSorted(f64, right, 0.25);
        if (gap > 1.5 * @max(left_iqr, right_iqr)) return true;
    }
    return false;
}

pub const Class = enum {
    /// Neither flat nor following any shape: the cost rises and falls
    /// between sizes (search variance, a different instance per size).
    irregular,
    constant,
    logarithmic,
    sub_linear,
    linear,
    n_log_n,
    super_linear,
    quadratic,
    cubic,
    exponential_or_worse,
    /// `base^n`: each unit of size multiplies the cost.
    exponential,

    pub fn words(c: Class) []const u8 {
        return switch (c) {
            .irregular => "irregular",
            .exponential => "exponential",
            .constant => "constant",
            .logarithmic => "log n",
            .sub_linear => "sub-linear",
            .linear => "linear",
            .n_log_n => "n log n",
            .super_linear => "super-linear",
            .quadratic => "quadratic",
            .cubic => "cubic",
            .exponential_or_worse => "faster than cubic",
        };
    }

    /// The class of a free power `k` that no named shape fitted: never a
    /// named class, which the fit has just rejected.
    pub fn ofFreePower(k: f64) Class {
        // Close to a whole power, the class says which; the label still
        // gives the power, and the parts use it.
        for ([_]Class{ .linear, .quadratic, .cubic }, 1..) |c, p| {
            if (@abs(k - @as(f64, @floatFromInt(p))) <= 0.1) return c;
        }
        if (k < 1) return .sub_linear;
        if (k < 3.4) return .super_linear;
        return .exponential_or_worse;
    }

    /// The class a power of n on its own falls in.
    pub fn ofPower(k: f64) Class {
        if (k < 0.15) return .constant;
        if (k < 0.9) return .sub_linear;
        if (k < 1.1) return .linear;
        if (k < 1.8) return .super_linear;
        if (k < 2.4) return .quadratic;
        if (k < 3.4) return .cubic;
        return .exponential_or_worse;
    }
};

/// A cost against size, fitted as `fixed + scale * g(n)`: a fixed cost that
/// does not depend on the size plus a part that grows. The shape `g` is the
/// simplest of 1, log n, n, n log n, n^2, n^3 that fits as well as the best
/// free power n^k within the noise, so a fixed cost plus a linear part reads
/// as linear and not as a smaller power of n.
pub const Growth = struct {
    /// Slope of log(cost) against log(size) over the measured sizes: what the
    /// cost does across this range, fixed part included.
    exponent: f64,
    /// Of that log-log line.
    r2: f64,
    points: usize,
    /// The cost that does not grow with size (>= 0).
    fixed: f64,
    /// The growing part is `scale * g(n)` for the chosen `shape`.
    scale: f64,
    /// The fitted shape (`low` when the data cannot single one out).
    shape: Class,
    /// The exponent k of the best `fixed + c * n^k`, and the range of k that
    /// fits about as well (two standard errors).
    power: f64,
    power_low: f64,
    power_high: f64,
    /// The simplest and the most complex named shape that fit within the
    /// noise; equal when the data tells them apart.
    low: Class,
    high: Class,
    /// `low`, for code that wants one class.
    class: Class,
    /// The largest size fitted, and the fixed cost's share of the cost there.
    max_size: f64,
    fixed_share: f64,
    /// The best fit's chi-square per degree of freedom: about 1 when the
    /// costs follow a shape within their noise, far above it when they do
    /// not.
    misfit: f64 = 0,
    /// The measured cost at `max_size`.
    max_cost: f64 = 0,
    /// No named shape fitted: the growing part is `scale * n^power`.
    free: bool = false,
    /// When the slope between the two largest sizes departs from the fit by
    /// more than 0.5: that slope, from size `top_from` to `max_size`.
    top_slope: f64 = 0,
    top_from: f64 = 0,
    /// For `.exponential`: the factor one unit of size multiplies the cost
    /// by. For `.irregular`: the largest cost over the smallest.
    base: f64 = 0,
    /// When most of the growth happens between two neighbouring sizes and no
    /// shape fits (a limit, a change of algorithm): those sizes. 0: none.
    step_from: f64 = 0,
    step_to: f64 = 0,

    /// "linear", "between linear and n log n", or "n^1.42" when no named
    /// shape fits.
    pub fn label(g: Growth, buf: []u8) []const u8 {
        if (g.step_to > 0) return std.fmt.bufPrint(buf, "a step between n={d} and n={d}", .{ g.step_from, g.step_to }) catch "a step";
        switch (g.low) {
            .exponential => return std.fmt.bufPrint(buf, "exponential: about {d:.2}x per unit of size", .{g.base}) catch "exponential",
            .irregular => return std.fmt.bufPrint(buf, "irregular: varies {d:.0}x between sizes with no consistent trend", .{g.base}) catch "irregular",
            .exponential_or_worse => if (g.power >= max_power - 0.01) return std.fmt.bufPrint(buf, "faster than any fitted polynomial (at least n^{d:.0})", .{max_power}) catch "faster than any polynomial",
            else => {},
        }
        if (g.low == g.high) {
            if (g.free) return std.fmt.bufPrint(buf, "n^{d:.2} ({s})", .{ g.power, powerWords(g.power) }) catch g.low.words();
            if (named(g.low)) return g.low.words();
            return std.fmt.bufPrint(buf, "n^{d:.2} ({s})", .{ g.power, g.low.words() }) catch g.low.words();
        }
        return std.fmt.bufPrint(buf, "between {s} and {s}", .{ g.low.words(), g.high.words() }) catch g.low.words();
    }

    /// Whether the growing part is a shape worse than linear beyond doubt.
    pub fn superLinear(g: Growth) bool {
        if (g.step_to > 0 or g.low == .irregular) return false;
        if (g.low == .exponential or g.low == .exponential_or_worse) return true;
        return @backingInt(g.low) > @backingInt(Class.linear) and g.power_low > 1.05;
    }

    /// The fitted growing part at size `n`.
    pub fn growingAt(g: Growth, n: f64) f64 {
        if (g.free) return g.scale * std.math.pow(f64, n, g.power);
        return g.scale * shapeValue(g.shape, g.power, n);
    }

    /// The growing part of the measurement at the largest size: what is
    /// left of it after the fixed cost, never more than was measured.
    pub fn measuredGrowing(g: Growth) f64 {
        return @max(g.max_cost - @min(g.fixed, g.max_cost), 0);
    }

    /// How far the fit is from the measurement at the largest size, as a
    /// share of it.
    pub fn errorAtMax(g: Growth) f64 {
        if (g.max_cost <= 0) return 0;
        return @abs(g.fixed + g.growingAt(g.max_size) - g.max_cost) / g.max_cost;
    }
};

/// Words for a free power: the whole power it is close to, else the two it
/// lies between.
fn powerWords(k: f64) []const u8 {
    const near = @round(k);
    if (@abs(k - near) <= 0.1 and near >= 1 and near <= 3) return Class.ofFreePower(k).words();
    if (k < 1) return "sub-linear";
    if (k < 2) return "between linear and quadratic";
    if (k < 3) return "between quadratic and cubic";
    return "faster than cubic";
}

/// The exponent a named shape stands for, and how far a fitted power may
/// lie from it for the name to hold.
fn nominal(c: Class) ?[2]f64 {
    return switch (c) {
        .linear => .{ 1, 1 },
        .n_log_n => .{ 1, 1.3 },
        .quadratic => .{ 2, 2 },
        .cubic => .{ 3, 3 },
        else => null,
    };
}

fn named(c: Class) bool {
    return switch (c) {
        .constant, .logarithmic, .linear, .n_log_n, .quadratic, .cubic => true,
        else => false,
    };
}

fn shapeValue(c: Class, k: f64, n: f64) f64 {
    return switch (c) {
        .constant => 0,
        .logarithmic => @log(n),
        .linear => n,
        .n_log_n => n * @log(n),
        .quadratic => n * n,
        .cubic => n * n * n,
        else => std.math.pow(f64, n, k),
    };
}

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

/// Relative noise assumed for every point on top of the measured one, so a
/// verdict does not turn on a wobble of a fraction of a percent. Costs that
/// fit no shape this closely (caches, growth steps of buffers) widen the
/// tolerance through the best fit's reduced chi-square instead.
pub const noise_floor = 0.002;

/// How much worse than the best fit (in chi-square) a shape may fit and
/// still be accepted: about two standard errors.
const tolerance = 4.0;

const Points = struct {
    n: []const f64,
    y: []const f64,
    /// Weight of each point: 1 / (relative noise * cost)^2.
    w: []const f64,
};

const Affine = struct { fixed: f64, scale: f64, chi2: f64 };

/// Weighted least squares of `y = a + b * g` with a >= 0 and b >= 0.
fn fitAffine(p: Points, g: []const f64) Affine {
    var sw: f64 = 0;
    var sg: f64 = 0;
    var sy: f64 = 0;
    var sgg: f64 = 0;
    var sgy: f64 = 0;
    for (p.y, p.w, g) |y, w, x| {
        sw += w;
        sg += w * x;
        sy += w * y;
        sgg += w * x * x;
        sgy += w * x * y;
    }
    var a: f64 = 0;
    var b: f64 = 0;
    const det = sw * sgg - sg * sg;
    if (det > 1e-300 * @max(sw * sgg, 1e-300)) {
        a = (sgg * sy - sg * sgy) / det;
        b = (sw * sgy - sg * sy) / det;
    }
    if (!(det > 0) or a < 0 or b < 0) {
        // On the boundary: the better of no fixed cost and no growth.
        const b0 = if (sgg > 0) @max(sgy / sgg, 0) else 0;
        const a0 = if (sw > 0) @max(sy / sw, 0) else 0;
        const only_growth = chi2Of(p, g, 0, b0);
        const only_fixed = chi2Of(p, g, a0, 0);
        return if (only_growth <= only_fixed) .{ .fixed = 0, .scale = b0, .chi2 = only_growth } else .{ .fixed = a0, .scale = 0, .chi2 = only_fixed };
    }
    return .{ .fixed = a, .scale = b, .chi2 = chi2Of(p, g, a, b) };
}

fn chi2Of(p: Points, g: []const f64, a: f64, b: f64) f64 {
    var sum: f64 = 0;
    for (p.y, p.w, g) |y, w, x| {
        const r = y - a - b * x;
        sum += w * r * r;
    }
    return sum;
}

const max_points = 64;

/// Fit cost against size, assuming `noise_floor` relative noise per point.
pub fn fit(sizes: []const f64, costs: []const f64) ?Growth {
    return fitWithNoise(sizes, costs, null);
}

/// Fit cost against size. `noise` is each point's relative standard error
/// (the spread of its runs, or the sampling error of a profile share), to
/// which `noise_floor` is added. Needs three points with positive size
/// spanning a factor of four; a point with no cost is left out.
pub fn fitWithNoise(sizes: []const f64, costs: []const f64, noise: ?[]const f64) ?Growth {
    var full = fitOnce(sizes, costs, noise) orelse return null;
    // Shapes beyond the polynomials are whole verdicts on their own.
    if (full.low == .exponential or full.low == .irregular or (full.low == .exponential_or_worse and full.power >= max_power - 0.01)) return full;
    if (stepOf(sizes, costs, full)) |step| {
        full.step_from = step[0];
        full.step_to = step[1];
        return full;
    }
    // The smallest size is where a cost that is linear past a start-up
    // effect looks most like a faster shape. When the fit without it names
    // other shapes, the sizes do not settle the shape: give both.
    var smallest: ?usize = null;
    for (sizes, costs, 0..) |sz, c, i| {
        if (sz <= 1 or c <= 0) continue;
        if (smallest == null or sz < sizes[smallest.?]) smallest = i;
    }
    if (full.points < 4 or sizes.len > max_points) return full;
    var ts: [max_points]f64 = undefined;
    var tc: [max_points]f64 = undefined;
    var tn: [max_points]f64 = undefined;
    var m: usize = 0;
    for (sizes, costs, 0..) |sz, c, i| {
        if (i == smallest.?) continue;
        ts[m] = sz;
        tc[m] = c;
        tn[m] = if (noise) |nz| nz[i] else 0;
        m += 1;
    }
    const trimmed = fitOnce(ts[0..m], tc[0..m], tn[0..m]) orelse return full;
    if (trimmed.low == full.low and trimmed.high == full.high) return full;
    var merged = if (@backingInt(trimmed.low) < @backingInt(full.low)) trimmed else full;
    merged.low = @fromBackingInt(@intCast(@min(@backingInt(trimmed.low), @backingInt(full.low))));
    merged.high = @fromBackingInt(@intCast(@max(@backingInt(trimmed.high), @backingInt(full.high))));
    merged.class = merged.low;
    merged.power_low = @min(trimmed.power_low, full.power_low);
    merged.power_high = @max(trimmed.power_high, full.power_high);
    merged.exponent = full.exponent;
    merged.r2 = full.r2;
    merged.points = full.points;
    return merged;
}

/// Misfit above which a series is not taken to follow any shape.
pub const poor_fit = 25.0;

/// The neighbouring sizes across which a poorly fitted cost does most of its
/// growing: at least 70% of its rise (in log terms) in one interval.
fn stepOf(sizes: []const f64, costs: []const f64, g: Growth) ?[2]f64 {
    if (g.misfit < poor_fit) return null;
    var ns: [max_points]f64 = undefined;
    var ys: [max_points]f64 = undefined;
    var k: usize = 0;
    for (sizes, costs) |sz, c| {
        if (sz <= 1 or c <= 0 or k == max_points) continue;
        ns[k] = sz;
        ys[k] = c;
        k += 1;
    }
    if (k < 3) return null;
    // Sizes arrive sorted from the bench; sort anyway (insertion sort).
    for (1..k) |i| {
        var j = i;
        while (j > 0 and ns[j - 1] > ns[j]) : (j -= 1) {
            std.mem.swap(f64, &ns[j - 1], &ns[j]);
            std.mem.swap(f64, &ys[j - 1], &ys[j]);
        }
    }
    var total: f64 = 0;
    var best: f64 = 0;
    var at: usize = 0;
    for (0..k - 1) |i| {
        const rise = @abs(@log(ys[i + 1] / ys[i]));
        total += rise;
        if (rise > best) {
            best = rise;
            at = i;
        }
    }
    if (total < @log(2.0) or best < 0.7 * total) return null;
    return .{ ns[at], ns[at + 1] };
}

fn fitOnce(sizes: []const f64, costs: []const f64, noise: ?[]const f64) ?Growth {
    var ns: [max_points]f64 = undefined;
    var ys: [max_points]f64 = undefined;
    var ws: [max_points]f64 = undefined;
    var lx: [max_points]f64 = undefined;
    var ly: [max_points]f64 = undefined;
    var k: usize = 0;
    var min_size: f64 = std.math.inf(f64);
    var max_size: f64 = 0;
    var max_cost: f64 = 0;
    for (sizes, costs, 0..) |s, c, i| {
        if (s <= 1 or c <= 0 or !std.math.isFinite(c) or k == max_points) continue;
        const rel = noise_floor + (if (noise) |nz| @max(nz[i], 0) else 0);
        ns[k] = s;
        ys[k] = c;
        ws[k] = 1 / (rel * rel * c * c);
        lx[k] = @log(s);
        ly[k] = @log(c);
        k += 1;
        min_size = @min(min_size, s);
        if (s >= max_size) {
            max_size = s;
            max_cost = c;
        }
    }
    if (k < 3 or max_size < 4 * min_size) return null;
    const loglog = leastSquares(lx[0..k], ly[0..k]) orelse return null;
    const p: Points = .{ .n = ns[0..k], .y = ys[0..k], .w = ws[0..k] };
    var g: [max_points]f64 = undefined;

    // The best free power, and its chi-square at every k on a grid.
    const steps = 400;
    var chi_at: [steps + 1]f64 = undefined;
    var best_k: f64 = 0;
    var best: Affine = .{ .fixed = 0, .scale = 0, .chi2 = std.math.inf(f64) };
    for (0..steps + 1) |step| {
        const power = @as(f64, @floatFromInt(step)) * 0.01;
        for (0..k) |i| g[i] = std.math.pow(f64, ns[i], power);
        const f = fitAffine(p, g[0..k]);
        chi_at[step] = f.chi2;
        if (f.chi2 < best.chi2) {
            best = f;
            best_k = power;
        }
    }
    // With a cost that fits no shape well (noisy times, a step in the
    // middle), the noise was understated: scale it up by the best fit's
    // reduced chi-square so the ranges below stay honest.
    const dof: f64 = @floatFromInt(@max(k, 4) - 3);
    const inflation = @max(1, best.chi2 / dof);
    const accept = best.chi2 + tolerance * inflation;
    var k_low = best_k;
    var k_high = best_k;
    for (chi_at, 0..) |c, step| if (c <= accept) {
        const power = @as(f64, @floatFromInt(step)) * 0.01;
        k_low = @min(k_low, power);
        k_high = @max(k_high, power);
    };

    var lowest = ys[0];
    var highest = ys[0];
    for (ys[0..k]) |y| {
        lowest = @min(lowest, y);
        highest = @max(highest, y);
    }
    const growth_ratio = highest / lowest;
    if (best.chi2 / dof > poor_fit and growth_ratio > 3) {
        // A cost that rises and falls between sizes follows no shape.
        if (!monotone(ns[0..k], ys[0..k])) return special(.irregular, loglog, k, max_size, max_cost, 0, growth_ratio, best.chi2 / dof);
        // No power fits within the noise. Try an exponential, base^n, and
        // never call growing costs constant.
        var exp_best: Affine = .{ .fixed = 0, .scale = 0, .chi2 = std.math.inf(f64) };
        var exp_base: f64 = 0;
        var step: usize = 0;
        while (step <= 600) : (step += 1) {
            // Bases from 1.01 to about 400, spaced evenly in log.
            const base = std.math.exp(@as(f64, @floatFromInt(step)) * 0.01);
            if (base <= 1.0) continue;
            // Relative to the largest size, so the values stay finite.
            for (0..k) |i| g[i] = std.math.exp((ns[i] - max_size) * @log(base));
            const f = fitAffine(p, g[0..k]);
            if (f.chi2 < exp_best.chi2) {
                exp_best = f;
                exp_base = base;
            }
        }
        const at_cap = best_k >= max_power - 0.01;
        if (exp_best.scale > 0 and (exp_best.chi2 * 4 < best.chi2 or (at_cap and exp_best.chi2 < best.chi2))) {
            return special(.exponential, loglog, k, max_size, max_cost, exp_best.fixed, exp_base, best.chi2 / dof);
        }
        if (at_cap) {
            var g2 = special(.exponential_or_worse, loglog, k, max_size, max_cost, best.fixed, 0, best.chi2 / dof);
            g2.power = max_power;
            g2.power_low = max_power;
            g2.power_high = max_power;
            return g2;
        }
    }

    // The named shapes that fit within the tolerance.
    const shapes = [_]Class{ .constant, .logarithmic, .linear, .n_log_n, .quadratic, .cubic };
    var low: ?Class = null;
    var high: ?Class = null;
    var chosen: ?Affine = null;
    var chosen_shape: Class = .constant;
    for (shapes) |shape| {
        for (0..k) |i| g[i] = shapeValue(shape, 0, ns[i]);
        const f = if (shape == .constant) Affine{ .fixed = weightedMean(p), .scale = 0, .chi2 = chi2Of(p, g[0..k], weightedMean(p), 0) } else fitAffine(p, g[0..k]);
        // A shape that only fits by dropping its growing part is the constant.
        if (shape != .constant and f.scale == 0) continue;
        // Costs that grow severalfold are never constant, whatever the noise.
        if (shape == .constant and growth_ratio > 3) continue;
        if (f.chi2 > accept) continue;
        if (low == null) {
            low = shape;
            chosen = f;
            chosen_shape = shape;
        }
        high = shape;
        // When no growth is needed to explain the costs, any shape fits by
        // growing too little to see: the cost is constant at these sizes.
        if (shape == .constant) break;
    }
    // A named shape stands only when its exponent lies in the band of
    // powers that fit (cubic for a power of 2.43 to 2.92 does not).
    if (low) |lo| if (lo == high.? and !(best.chi2 / dof <= 1)) if (nominal(lo)) |nom| {
        if (nom[1] < k_low - 0.05 or nom[0] > k_high + 0.05) low = null;
    };
    if (low) |lo| {
        const f = chosen.?;
        return withTopSlope(.{
            .exponent = loglog.slope,
            .r2 = loglog.r2,
            .points = k,
            .fixed = f.fixed,
            .scale = f.scale,
            .shape = chosen_shape,
            .power = best_k,
            .power_low = k_low,
            .power_high = k_high,
            .low = lo,
            .high = high.?,
            .class = lo,
            .max_size = max_size,
            .fixed_share = if (max_cost > 0) @min(f.fixed / max_cost, 1) else 0,
            .misfit = best.chi2 / dof,
            .max_cost = max_cost,
        }, ns[0..k], ys[0..k]);
    }
    // No named shape fits: report the free power with its own coefficient.
    const class = Class.ofFreePower(best_k);
    return withTopSlope(.{
        .exponent = loglog.slope,
        .r2 = loglog.r2,
        .points = k,
        .fixed = best.fixed,
        .scale = best.scale,
        .shape = class,
        .power = best_k,
        .power_low = k_low,
        .power_high = k_high,
        .low = class,
        .high = class,
        .class = class,
        .max_size = max_size,
        .fixed_share = if (max_cost > 0) @min(best.fixed / max_cost, 1) else 0,
        .misfit = best.chi2 / dof,
        .max_cost = max_cost,
        .free = true,
    }, ns[0..k], ys[0..k]);
}

/// Note when the slope between the two largest sizes departs from the fit
/// (a search budget saturating, a cache filling).
fn withTopSlope(g: Growth, ns: []const f64, ys: []const f64) Growth {
    var out = g;
    var a: usize = 0;
    var b: usize = 0;
    for (ns, 0..) |n, i| if (n > ns[b]) {
        b = i;
    };
    for (ns, 0..) |n, i| if (i != b and (a == b or n > ns[a])) {
        a = i;
    };
    if (a == b or ys[a] <= 0 or ys[b] <= 0) return out;
    const local = @log(ys[b] / ys[a]) / @log(ns[b] / ns[a]);
    if (@abs(local - g.power) > 0.5) {
        out.top_from = ns[a];
        out.top_slope = local;
    }
    return out;
}

/// The largest power of n the fit tries.
pub const max_power = 4.0;

fn special(class: Class, loglog: Ls, k: usize, max_size: f64, max_cost: f64, fixed: f64, base: f64, misfit: f64) Growth {
    return .{
        .exponent = loglog.slope,
        .r2 = loglog.r2,
        .points = k,
        .fixed = fixed,
        .scale = 0,
        .shape = class,
        .power = if (class == .exponential) 2 * max_power else 0,
        .power_low = if (class == .exponential) max_power else 0,
        .power_high = if (class == .exponential) 2 * max_power else 0,
        .low = class,
        .high = class,
        .class = class,
        .max_size = max_size,
        .fixed_share = if (max_cost > 0) @min(fixed / max_cost, 1) else 0,
        .misfit = misfit,
        .max_cost = max_cost,
        .base = base,
    };
}

/// Whether costs never fall by more than 10% from one size to the next.
fn monotone(ns: []const f64, ys: []const f64) bool {
    var order: [max_points]usize = undefined;
    for (0..ns.len) |i| order[i] = i;
    std.mem.sort(usize, order[0..ns.len], ns, struct {
        fn less(xs: []const f64, a: usize, b: usize) bool {
            return xs[a] < xs[b];
        }
    }.less);
    for (1..ns.len) |i| if (ys[order[i]] < 0.9 * ys[order[i - 1]]) return false;
    return true;
}

fn weightedMean(p: Points) f64 {
    var sw: f64 = 0;
    var sy: f64 = 0;
    for (p.y, p.w) |y, w| {
        sw += w;
        sy += w * y;
    }
    return if (sw > 0) sy / sw else 0;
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

fn series(sizes: []const f64, out: []f64, comptime f: fn (f64) f64) []const f64 {
    for (sizes, 0..) |s, i| out[i] = f(s);
    return out[0..sizes.len];
}

/// Deterministic multiplicative noise of about `amount` (a fixed sequence
/// standing in for run-to-run variation).
fn noisy(values: []f64, amount: f64) void {
    const wobble = [_]f64{ 0.6, -1.0, 0.3, 0.9, -0.5, -0.2, 0.8, -0.7 };
    for (values, 0..) |*v, i| v.* *= 1 + amount * wobble[i % wobble.len];
}

fn expectShape(sizes: []const f64, costs: []const f64, low: Class, high: Class) !Growth {
    const g = fit(sizes, costs) orelse return error.NoFit;
    errdefer std.debug.print("expected {s}..{s}, got {s}..{s} (k {d:.2} in {d:.2}..{d:.2}, fixed {d:.1}, scale {d:.4})\n", .{ low.words(), high.words(), g.low.words(), g.high.words(), g.power, g.power_low, g.power_high, g.fixed, g.scale });
    try std.testing.expectEqual(low, g.low);
    try std.testing.expectEqual(high, g.high);
    return g;
}

const doubling = [_]f64{ 16, 32, 64, 128, 256, 512, 1024 };

test "growth: constant" {
    var buf: [7]f64 = undefined;
    _ = try expectShape(&doubling, series(&doubling, &buf, struct {
        fn f(_: f64) f64 {
            return 500;
        }
    }.f), .constant, .constant);
}

test "growth: fixed cost plus linear is linear, with both parts" {
    var buf: [7]f64 = undefined;
    // roc-pdf's shared JPEG: 10.5M fixed plus 0.51M per figure.
    const g = try expectShape(&doubling, series(&doubling, &buf, struct {
        fn f(n: f64) f64 {
            return 10.5e6 + 0.51e6 * n;
        }
    }.f), .linear, .linear);
    try std.testing.expectApproxEqRel(@as(f64, 10.5e6), g.fixed, 1e-3);
    try std.testing.expectApproxEqRel(@as(f64, 0.51e6), g.scale, 1e-3);
    // The old log-log slope reads it as sub-linear.
    try std.testing.expect(g.exponent < 0.9);
    // Five sizes 4..64, as measured.
    const sizes = [_]f64{ 4, 8, 16, 32, 64 };
    const costs = [_]f64{ 12.57e6, 14.62e6, 18.66e6, 26.79e6, 42.99e6 };
    const jpeg = try expectShape(&sizes, &costs, .linear, .linear);
    try std.testing.expectApproxEqRel(@as(f64, 0.507e6), jpeg.scale, 0.02);
}

test "growth: pure linear" {
    var buf: [7]f64 = undefined;
    const g = try expectShape(&doubling, series(&doubling, &buf, struct {
        fn f(n: f64) f64 {
            return 7 * n;
        }
    }.f), .linear, .linear);
    try std.testing.expectApproxEqAbs(@as(f64, 0), g.fixed, 1e-6);
}

test "growth: n log n" {
    var buf: [7]f64 = undefined;
    _ = try expectShape(&doubling, series(&doubling, &buf, struct {
        fn f(n: f64) f64 {
            return 2 * n * @log(n);
        }
    }.f), .n_log_n, .n_log_n);
}

test "growth: fixed cost plus quadratic, and quadratic" {
    var buf: [7]f64 = undefined;
    const g = try expectShape(&doubling, series(&doubling, &buf, struct {
        fn f(n: f64) f64 {
            return 1e6 + 3 * n * n;
        }
    }.f), .quadratic, .quadratic);
    try std.testing.expectApproxEqRel(@as(f64, 1e6), g.fixed, 1e-3);
    _ = try expectShape(&doubling, series(&doubling, &buf, struct {
        fn f(n: f64) f64 {
            return 3 * n * n + 10 * n;
        }
    }.f), .quadratic, .quadratic);
}

test "growth: cubic" {
    var buf: [7]f64 = undefined;
    _ = try expectShape(&doubling, series(&doubling, &buf, struct {
        fn f(n: f64) f64 {
            return n * n * n;
        }
    }.f), .cubic, .cubic);
}

test "growth: noisy series keep their class" {
    var buf: [7]f64 = undefined;
    const Case = struct { f: *const fn (f64) f64, low: Class, high: Class };
    const cases = [_]Case{
        .{ .f = struct {
            fn f(_: f64) f64 {
                return 900;
            }
        }.f, .low = .constant, .high = .constant },
        .{ .f = struct {
            fn f(n: f64) f64 {
                return 4e5 + 300 * n;
            }
        }.f, .low = .linear, .high = .linear },
        .{ .f = struct {
            fn f(n: f64) f64 {
                return 5 * n * n;
            }
        }.f, .low = .quadratic, .high = .quadratic },
        .{ .f = struct {
            fn f(n: f64) f64 {
                return 1e5 + n * n * n;
            }
        }.f, .low = .cubic, .high = .cubic },
    };
    for (cases) |c| {
        for (doubling, 0..) |s, i| buf[i] = c.f(s);
        noisy(&buf, 0.004);
        _ = try expectShape(&doubling, &buf, c.low, c.high);
    }
    // At 5% noise a linear cost may not be told from n log n, but is never
    // called anything worse.
    for (doubling, 0..) |s, i| buf[i] = 1e4 + 300 * s;
    noisy(&buf, 0.05);
    const noise: [7]f64 = @splat(0.05);
    const g = fitWithNoise(&doubling, &buf, &noise).?;
    try std.testing.expectEqual(Class.linear, g.low);
    try std.testing.expect(@backingInt(g.high) <= @backingInt(Class.n_log_n));
    try std.testing.expect(!g.superLinear());
    // When the growth is small next to the fixed cost and the noise, the
    // shape is left open instead of guessed.
    for (doubling, 0..) |s, i| buf[i] = 4e5 + 300 * s;
    noisy(&buf, 0.05);
    const open = fitWithNoise(&doubling, &buf, &noise).?;
    try std.testing.expectEqual(Class.linear, open.low);
    try std.testing.expect(open.high != open.low);
}

test "growth: n^1.08 is not called n log n" {
    var buf: [7]f64 = undefined;
    const g = fit(&doubling, series(&doubling, &buf, struct {
        fn f(n: f64) f64 {
            return std.math.pow(f64, n, 1.08);
        }
    }.f)).?;
    var text: [64]u8 = undefined;
    const words = g.label(&text);
    try std.testing.expect(!std.mem.eql(u8, words, "n log n"));
    try std.testing.expect(g.power_low <= 1.08 and g.power_high >= 1.08);
}

test "growth: a cost that is linear only past a fixed cost is not sub-linear" {
    // roc-pdf's flow allocations: constant marginal 2.09M per unit.
    const sizes = [_]f64{ 16, 32, 64, 128, 256 };
    var costs: [5]f64 = undefined;
    for (sizes, 0..) |s, i| costs[i] = 3e6 + 2.09e6 * s / 16;
    const g = try expectShape(&sizes, &costs, .linear, .linear);
    try std.testing.expect(g.exponent < 0.95);
}

test "growth: a start-up effect at the smallest size leaves the shape open" {
    // roc-pdf's mixed-script paragraph: 0.062 per unit from 512 to 1024,
    // then 0.074 per unit at every step.
    const sizes = [_]f64{ 512, 1024, 2048, 4096, 8192 };
    const costs = [_]f64{ 37.29e6, 69.24e6, 144.27e6, 296.29e6, 602.35e6 };
    _ = try expectShape(&sizes, &costs, .linear, .n_log_n);
}

test "growth: the parts given add up to the measurement" {
    // A power no named shape fits keeps its own coefficient (n^1.87 was
    // printed as quadratic with n^2 evaluated on the n^1.87 coefficient).
    const sizes = [_]f64{ 32, 64, 128, 256, 512 };
    var costs: [5]f64 = undefined;
    for (sizes, 0..) |n, i| costs[i] = 9000 * std.math.pow(f64, n, 1.87);
    const g = fit(&sizes, &costs).?;
    try std.testing.expect(g.free and !named(g.low));
    try std.testing.expectApproxEqRel(costs[4], g.fixed + g.growingAt(g.max_size), 0.02);
    // queueBench's requested bytes: the quadratic fit overshoots the
    // largest case; the growing part reported is the measured one.
    const qs = [_]f64{ 250, 500, 1000, 2000, 4000, 8000 };
    const qb = [_]f64{ 71475, 267469, 1035980, 4036609, 16146534, 64280000 };
    const q = fit(&qs, &qb).?;
    try std.testing.expect(q.fixed + q.measuredGrowing() <= qb[5] * 1.0001);
    try std.testing.expectApproxEqRel(qb[5], q.fixed + q.measuredGrowing(), 1e-6);
}

test "growth: exponential, faster than polynomial and irregular costs" {
    const ns = [_]f64{ 2, 3, 4, 5, 6, 7, 8 };
    var ys: [7]f64 = undefined;
    for (ns, 0..) |n, i| ys[i] = 1000 * std.math.pow(f64, 2, n);
    var g = fit(&ns, &ys).?;
    try std.testing.expectEqual(Class.exponential, g.low);
    try std.testing.expectApproxEqRel(@as(f64, 2), g.base, 0.02);
    try std.testing.expect(g.superLinear());
    for (ns, 0..) |n, i| ys[i] = 50 * std.math.pow(f64, 3, n);
    g = fit(&ns, &ys).?;
    try std.testing.expectEqual(Class.exponential, g.low);
    try std.testing.expectApproxEqRel(@as(f64, 3), g.base, 0.02);
    // n! and n^8 are never constant.
    var fact: f64 = 1;
    for (ns, 0..) |n, i| {
        fact = 1;
        var j: f64 = 2;
        while (j <= n) : (j += 1) fact *= j;
        ys[i] = 100 * fact;
    }
    g = fit(&ns, &ys).?;
    try std.testing.expect(g.low == .exponential or g.low == .exponential_or_worse);
    for (ns, 0..) |n, i| ys[i] = std.math.pow(f64, n, 8);
    g = fit(&ns, &ys).?;
    try std.testing.expect(g.low != .constant and g.superLinear());
    // rocsat's pigeonhole: 43.6 k at n=2 to 6.81 G at n=8.
    const ps = [_]f64{ 2, 3, 4, 5, 6, 7, 8 };
    const pc = [_]f64{ 43.6e3, 420e3, 4.1e6, 40e6, 390e6, 1.4e9, 6.81e9 };
    g = fit(&ps, &pc).?;
    try std.testing.expect(g.low != .constant and g.superLinear());
    // A random-instance series that rises and falls is irregular.
    const rs = [_]f64{ 500, 1000, 2000, 4000, 8000 };
    const rc = [_]f64{ 5e6, 19e6, 369e6, 40e6, 900e6 };
    g = fit(&rs, &rc).?;
    try std.testing.expectEqual(Class.irregular, g.low);
    try std.testing.expect(!g.superLinear());
}

test "growth: a named shape holds only inside the fitted band" {
    // roc-graph-layout: n^2.63 was called cubic and its growing part
    // printed as 1881 G against 97.27 G measured.
    const sizes = [_]f64{ 125, 250, 500, 1000, 2000 };
    var costs: [5]f64 = undefined;
    for (sizes, 0..) |n, i| costs[i] = 234 * std.math.pow(f64, n, 2.63);
    const g = fit(&sizes, &costs).?;
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("n^2.63 (between quadratic and cubic)", g.label(&buf));
    try std.testing.expectApproxEqRel(costs[4], g.fixed + g.measuredGrowing(), 1e-6);
    // Local slopes 2.4, 2.8, 2.9, 2.7, 2.0: the top of the range bends.
    const ls = [_]f64{ 100, 200, 400, 800, 1600, 3200 };
    const slopes = [_]f64{ 2.4, 2.8, 2.9, 2.7, 2.0 };
    var lc: [6]f64 = undefined;
    lc[0] = 1e6;
    for (slopes, 1..) |sl, i| lc[i] = lc[i - 1] * std.math.pow(f64, 2, sl);
    const t = fit(&ls, &lc).?;
    try std.testing.expect(t.top_slope > 0 and @abs(t.top_slope - 2.0) < 0.05);
}

test "growth: a step across a limit is a step, not quadratic" {
    // roc-parser's nested parentheses: past depth 128 the parser stops with
    // a diagnostic, so requested bytes jump once and stay flat.
    const sizes = [_]f64{ 64, 128, 256, 512, 1024 };
    const kib: f64 = 1024;
    const costs = [_]f64{ 8.3 * kib, 8.4 * kib, 1.9 * 1024 * kib, 1.95 * 1024 * kib, 2.0 * 1024 * kib };
    const g = fit(&sizes, &costs).?;
    try std.testing.expectEqual(@as(f64, 128), g.step_from);
    try std.testing.expectEqual(@as(f64, 256), g.step_to);
    try std.testing.expect(!g.superLinear());
    // A smooth quadratic is not a step.
    var quad: [5]f64 = undefined;
    for (sizes, 0..) |n, i| quad[i] = n * n;
    try std.testing.expectEqual(@as(f64, 0), fit(&sizes, &quad).?.step_to);
}

test "growth: measured series keep their verdicts" {
    // A large fixed cost with a small linear part is linear, not "between".
    const small = [_]f64{ 100, 200, 400, 800, 1600 };
    const fixed_plus = [_]f64{ 105.2e3, 110.2e3, 120.2e3, 140.2e3, 180.2e3 };
    _ = try expectShape(&small, &fixed_plus, .linear, .linear);
    // roc-pdf's flow (instructions), styled paragraph and wide table.
    const flow_sizes = [_]f64{ 16, 32, 64, 128, 256 };
    const flow = [_]f64{ 47.81e6, 82.12e6, 148.64e6, 281.53e6, 547.54e6 };
    _ = try expectShape(&flow_sizes, &flow, .linear, .linear);
    const styled_sizes = [_]f64{ 32, 64, 128, 256, 512 };
    const styled = [_]f64{ 22.08e6, 33.37e6, 57.12e6, 104.42e6, 198.03e6 };
    _ = try expectShape(&styled_sizes, &styled, .linear, .linear);
    const wide_sizes = [_]f64{ 1024, 4096, 16384, 65535 };
    const wide = [_]f64{ 63.61e6, 64.36e6, 66.96e6, 77.02e6 };
    // Four sizes with a small growing part: linear is the simplest shape.
    const g = try expectShape(&wide_sizes, &wide, .linear, .n_log_n);
    try std.testing.expect(g.fixed_share > 0.8);
}

test "suite metrics leave one-run dispersion unknown" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(null, try suiteSummary(allocator, &.{}));
    const s = (try suiteSummary(allocator, &.{12.5})).?;
    try std.testing.expectEqual(@as(f64, 12.5), s.median);
    try std.testing.expectEqual(null, s.stddev);
    try std.testing.expectEqual(null, s.mad);
    try std.testing.expectEqual(null, s.ci_low);
    try std.testing.expectEqual(null, s.ci_high);
    try std.testing.expectEqual(null, s.drift_score);
    try std.testing.expectEqual(null, s.bimodal);
}

test "suite metrics compute quantiles, chronological drift and separated rails" {
    const allocator = std.testing.allocator;
    const s = (try suiteSummary(allocator, &.{ 10, 11, 10, 11, 20, 21, 20, 21 })).?;
    try std.testing.expectEqual(@as(f64, 15.5), s.median);
    try std.testing.expectEqual(@as(f64, 10), s.p5);
    try std.testing.expectEqual(@as(f64, 21), s.p95);
    try std.testing.expectEqual(@as(f64, 21), s.p99);
    try std.testing.expectEqual(@as(f64, 5), s.mad.?);
    try std.testing.expectApproxEqAbs(@as(f64, 10.0 / 10.5), s.drift_score.?, 0.000001);
    try std.testing.expect(s.bimodal.?);
    try std.testing.expect(s.ci_low.? >= s.min and s.ci_low.? < s.median);
    try std.testing.expect(s.ci_high.? > s.median and s.ci_high.? <= s.max);

    const flat = (try suiteSummary(allocator, &.{ 42, 42, 42, 42, 42, 42, 42, 42 })).?;
    try std.testing.expectEqual(@as(f64, 42), flat.ci_low.?);
    try std.testing.expectEqual(@as(f64, 42), flat.ci_high.?);
    try std.testing.expectEqual(@as(f64, 0), flat.mad.?);
    try std.testing.expect(!flat.bimodal.?);
    const uniform = (try suiteSummary(allocator, &.{ 1, 2, 3, 4, 5, 6, 7, 8 })).?;
    try std.testing.expect(!uniform.bimodal.?);
}

test "bootstrap intervals preserve odd and even median distributions" {
    try std.testing.expectEqual([2]f64{ 4, 9 }, bootstrapMedian(&.{ 4, 9 }));
    try std.testing.expectEqual([2]f64{ 4, 14 }, bootstrapMedian(&.{ 4, 9, 14 }));
    try std.testing.expectEqual([2]f64{ 7, 7 }, bootstrapMedian(&.{ 7, 7, 7, 7 }));

    var values: [1001]f64 = undefined;
    for (&values, 0..) |*value, i| value.* = asFloat(i);
    for ([_][]const f64{ &values, values[0..1000] }) |ordered| {
        const ci = bootstrapMedian(ordered);
        try std.testing.expect(ci[0] > 450 and ci[0] < 490);
        try std.testing.expect(ci[1] > 510 and ci[1] < 550);
        try std.testing.expectEqual(ci, bootstrapMedian(ordered));
    }
}
