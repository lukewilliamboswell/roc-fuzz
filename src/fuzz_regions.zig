//! A bounded allocation-statistics reservoir for one supervised fuzz run.
//! The worker writes it in shared memory; the supervisor reads after reaping
//! the worker. Update markers identify the only entry a crash could corrupt.
const std = @import("std");
const observation = @import("observation.zig");

pub const region_capacity = observation.max_regions;
pub const sample_capacity = 64;
const slot_count = 2 * region_capacity;
const Stats = observation.Stats;

pub const Scope = enum { exploration_p50, exploration_p95, exploration_max };

pub const Summary = struct {
    id: u64,
    parent_id: u64,
    name: []const u8,
    occurrence: u64,
    complete: bool = true,
    stats: Stats,
    observed_inputs: u64,
    sampled_inputs: usize,
};

const Entry = extern struct {
    parent_id: u16,
    occurrence: u16,
    name_len: u16,
    name: [observation.max_name_bytes]u8,
    observed: u64,
    maxima: Stats,
    samples: [sample_capacity]Stats,

    fn nameSlice(self: *const Entry) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub const Reservoir = extern struct {
    /// A zero bucket contains no entry. IDs index entries from one.
    index: [slot_count]u16 = @splat(0),
    count: u16 = 0,
    accepted_inputs: u64 = 0,
    dropped_observations: u64 = 0,
    capturing: u64 = 0,
    active_region: u64 = 0,
    entries: [region_capacity]Entry = undefined,

    /// No Roc allocations or trace serialization occur in the sampling path.
    pub fn observe(self: *Reservoir, engine: *const observation.Engine, random: std.Random) void {
        _ = @atomicRmw(u64, &self.capturing, .Xchg, 1, .acq_rel);
        defer @atomicStore(u64, &self.capturing, 0, .release);
        self.accepted_inputs +|= 1;
        // Engine order always places each parent before its children. An
        // unavailable parent prevents counting its children under a false root.
        var path_ids: [observation.max_regions + 1]u16 = undefined;
        path_ids[0] = 0;
        for (0..engine.region_count) |i| {
            const region = engine.observationAt(i);
            const parent = path_ids[@intCast(region.parent_id)];
            const id = if (region.complete and (region.parent_id == 0 or parent != 0))
                self.record(parent, region, random)
            else
                0;
            path_ids[@intCast(region.id)] = id;
            if (id == 0) self.dropped_observations +|= 1;
        }
    }

    fn record(self: *Reservoir, parent_id: u16, region: observation.Observation, random: std.Random) u16 {
        const seed = (@as(u64, parent_id) << 32) | region.occurrence;
        // The slot count is a power of two and is twice the entry capacity.
        var bucket: usize = @intCast(std.hash.Wyhash.hash(seed, region.name) & (slot_count - 1));
        while (true) : (bucket = (bucket + 1) & (slot_count - 1)) {
            const id = self.index[bucket];
            if (id == 0) break;
            const entry = &self.entries[id - 1];
            if (entry.parent_id == parent_id and entry.occurrence == region.occurrence and std.mem.eql(u8, entry.nameSlice(), region.name)) {
                self.addSample(id, region.stats, random);
                return id;
            }
        }
        if (self.count == self.entries.len) return 0;

        const id = self.count + 1;
        _ = @atomicRmw(u64, &self.active_region, .Xchg, id, .acq_rel);
        const entry = &self.entries[id - 1];
        entry.parent_id = parent_id;
        entry.occurrence = @intCast(region.occurrence);
        entry.name_len = @intCast(region.name.len);
        @memcpy(entry.name[0..region.name.len], region.name);
        entry.observed = 1;
        entry.maxima = region.stats;
        entry.samples[0] = region.stats;
        self.count = id;
        self.index[bucket] = id;
        @atomicStore(u64, &self.active_region, 0, .release);
        return id;
    }

    fn addSample(self: *Reservoir, id: u16, stats: Stats, random: std.Random) void {
        _ = @atomicRmw(u64, &self.active_region, .Xchg, id, .acq_rel);
        const entry = &self.entries[id - 1];
        entry.observed +|= 1;
        inline for (@typeInfo(Stats).@"struct".field_names) |name| {
            @field(entry.maxima, name) = @max(@field(entry.maxima, name), @field(stats, name));
        }
        // Algorithm R gives each of N observations the same probability of
        // appearing in the fixed-size reservoir.
        const ordinal = entry.observed - 1;
        const sample = if (ordinal < sample_capacity) ordinal else random.uintLessThan(u64, entry.observed);
        if (sample < sample_capacity) entry.samples[@intCast(sample)] = stats;
        @atomicStore(u64, &self.active_region, 0, .release);
    }

    pub fn interrupted(self: *const Reservoir) bool {
        return @atomicLoad(u64, &self.capturing, .acquire) != 0;
    }

    /// Per-metric quantiles are nearest ranks of the retained samples. The
    /// per-metric maxima use every observation, including replaced samples.
    pub fn summaries(self: *const Reservoir, scope: Scope, output: *[region_capacity]Summary) []const Summary {
        const interrupted_id = @atomicLoad(u64, &self.active_region, .acquire);
        var emitted: [region_capacity + 1]bool = @splat(false);
        emitted[0] = true;
        var count: usize = 0;
        for (self.entries[0..self.count], 1..) |*entry, id| {
            if (id == interrupted_id or entry.parent_id >= id or !emitted[entry.parent_id]) continue;
            const sampled: usize = @intCast(@min(entry.observed, sample_capacity));
            if (sampled == 0) continue;
            output[count] = .{
                .id = id,
                .parent_id = entry.parent_id,
                .name = entry.nameSlice(),
                .occurrence = entry.occurrence,
                .stats = switch (scope) {
                    .exploration_p50 => percentile(entry.samples[0..sampled], 50),
                    .exploration_p95 => percentile(entry.samples[0..sampled], 95),
                    .exploration_max => entry.maxima,
                },
                .observed_inputs = entry.observed,
                .sampled_inputs = sampled,
            };
            emitted[id] = true;
            count += 1;
        }
        return output[0..count];
    }
};

fn percentile(samples: []const Stats, percent: usize) Stats {
    var output: Stats = .{};
    var sorted: [sample_capacity]u64 = undefined;
    const rank = (samples.len * percent + 99) / 100 - 1;
    inline for (@typeInfo(Stats).@"struct".field_names) |name| {
        for (samples, sorted[0..samples.len]) |sample, *value| value.* = @field(sample, name);
        std.mem.sort(u64, sorted[0..samples.len], {}, std.sort.asc(u64));
        @field(output, name) = sorted[rank];
    }
    return output;
}

test "region paths survive local id changes and samples stay bounded" {
    const allocator = std.testing.allocator;
    const reservoir = try allocator.create(Reservoir);
    defer allocator.destroy(reservoir);
    reservoir.* = .{};
    const engine = try allocator.create(observation.Engine);
    defer allocator.destroy(engine);
    engine.* = .{};
    var prng = std.Random.DefaultPrng.init(42);
    for (0..128) |i| {
        engine.reset(0, 0);
        const root = try engine.start("$property");
        if (i % 2 == 1) {
            const extra = try engine.start("extra");
            _ = try engine.finish(extra);
        }
        const first = try engine.start("decode");
        const child = try engine.start("visit");
        try engine.alloc(i + 1);
        try engine.dealloc(i + 1);
        _ = try engine.finish(child);
        _ = try engine.finish(first);
        const second = try engine.start("decode");
        _ = try engine.finish(second);
        _ = try engine.finish(root);
        reservoir.observe(engine, prng.random());
    }
    var rows: [region_capacity]Summary = undefined;
    const median = reservoir.summaries(.exploration_p50, &rows);
    try std.testing.expectEqual(@as(usize, 5), median.len);
    try std.testing.expectEqual(@as(u64, 128), median[1].observed_inputs);
    try std.testing.expectEqual(@as(usize, sample_capacity), median[1].sampled_inputs);
    try std.testing.expectEqual(median[1].id, median[2].parent_id);
    try std.testing.expectEqual(@as(u64, 2), median[3].occurrence);
    try std.testing.expectEqual(@as(u64, 64), median[4].observed_inputs);
    const p50 = median[2].stats.requested_bytes;
    try std.testing.expect(p50 > 30 and p50 < 100);
    const p95 = reservoir.summaries(.exploration_p95, &rows);
    try std.testing.expect(p95[2].stats.requested_bytes > p50);
    const maxima = reservoir.summaries(.exploration_max, &rows);
    try std.testing.expectEqual(@as(u64, 128), maxima[2].stats.requested_bytes);
    try std.testing.expectEqual(@as(u64, 0), reservoir.dropped_observations);

    reservoir.capturing = 1;
    reservoir.active_region = 2;
    try std.testing.expect(reservoir.interrupted());
    const recovered = reservoir.summaries(.exploration_max, &rows);
    try std.testing.expectEqual(@as(usize, 3), recovered.len);
    try std.testing.expectEqualStrings("extra", recovered[2].name);
}

test "nearest ranks and maxima do not require a full reservoir" {
    const allocator = std.testing.allocator;
    const reservoir = try allocator.create(Reservoir);
    defer allocator.destroy(reservoir);
    reservoir.* = .{};
    const engine = try allocator.create(observation.Engine);
    defer allocator.destroy(engine);
    engine.* = .{};
    var prng = std.Random.DefaultPrng.init(7);
    for ([_]u64{ 50, 1, 2 }) |size| {
        engine.reset(0, 0);
        const id = try engine.start("$property");
        try engine.alloc(size);
        try engine.dealloc(size);
        _ = try engine.finish(id);
        reservoir.observe(engine, prng.random());
    }
    var rows: [region_capacity]Summary = undefined;
    try std.testing.expectEqual(@as(u64, 2), reservoir.summaries(.exploration_p50, &rows)[0].stats.peak_live_bytes);
    try std.testing.expectEqual(@as(u64, 50), reservoir.summaries(.exploration_p95, &rows)[0].stats.peak_live_bytes);
    try std.testing.expectEqual(@as(u64, 50), reservoir.summaries(.exploration_max, &rows)[0].stats.peak_live_bytes);
}

test "inventory cap drops new paths without relabeling their children" {
    const allocator = std.testing.allocator;
    const reservoir = try allocator.create(Reservoir);
    defer allocator.destroy(reservoir);
    reservoir.* = .{};
    const engine = try allocator.create(observation.Engine);
    defer allocator.destroy(engine);
    engine.* = .{};
    var prng = std.Random.DefaultPrng.init(7);

    const root = try engine.start("$property");
    for (1..region_capacity) |i| {
        var buffer: [32]u8 = undefined;
        const label = try std.fmt.bufPrint(&buffer, "sibling-{d}", .{i});
        const id = try engine.start(label);
        _ = try engine.finish(id);
    }
    _ = try engine.finish(root);
    reservoir.observe(engine, prng.random());

    engine.reset(0, 0);
    const next_root = try engine.start("$property");
    const unknown = try engine.start("overflow");
    const child = try engine.start("sibling-1");
    _ = try engine.finish(child);
    _ = try engine.finish(unknown);
    const known = try engine.start("sibling-1");
    _ = try engine.finish(known);
    _ = try engine.finish(next_root);
    reservoir.observe(engine, prng.random());

    var rows: [region_capacity]Summary = undefined;
    const report = reservoir.summaries(.exploration_max, &rows);
    try std.testing.expectEqual(@as(usize, region_capacity), report.len);
    try std.testing.expectEqual(@as(u64, 2), reservoir.dropped_observations);
    try std.testing.expectEqualStrings("sibling-1", report[1].name);
    try std.testing.expectEqual(@as(u64, 2), report[1].observed_inputs);
}
