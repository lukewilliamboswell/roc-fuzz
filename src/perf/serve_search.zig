//! The serve command's worst-case search: a STAND-IN until cost-guided
//! search (libFuzzer with cost feedback) lands. It is a plain mutation
//! hill-climb in this process: a small population of the costliest accepted
//! inputs by one metric, seeded from the workload, each step mutating a
//! member (bit flips, byte sets, inserts, deletes, duplicated ranges,
//! splices with another member) and keeping the child if it beats the
//! population's cheapest. Rejected inputs never enter (they are outside the
//! target's domain), inputs stay within `max_size` (by default the largest
//! seed, so the search looks for inputs costly for their size rather than
//! just longer ones), and each new record is saved to `<output>/worst/`.
//!
//! The search runs in slices (`step`) between the server's requests, so a
//! poll of its progress sees it advance. It has no coverage feedback, no
//! dictionary and no crash isolation: a crashing candidate ends the process
//! (the host prints the candidate's origin first).

const std = @import("std");
const profile_command = @import("profile_command.zig");

const Metric = profile_command.Metric;
const Item = profile_command.Item;

pub const population_cap = 16;
pub const best_shown = 8;
const save_interval_ns = 500 * std.time.ns_per_ms;

pub const Candidate = struct { bytes: []u8, value: u64 };
pub const Found = struct { name: []const u8, size: usize, value: u64 };

pub const Search = struct {
    gpa: std.mem.Allocator,
    id: u32,
    metric: Metric,
    budget_ns: u64,
    max_size: usize,
    start_ns: u64,
    elapsed_ns: u64 = 0,
    done: bool = false,
    stopped: bool = false,
    executions: u64 = 0,
    rejected: u64 = 0,
    improvements: u64 = 0,
    seeds: []const Item,
    /// Seeds measured so far; the population fills from them first.
    seeded: usize = 0,
    population: std.ArrayList(Candidate) = .empty,
    /// Saved records, newest last.
    found: std.ArrayList(Found) = .empty,
    /// The best value measured so far (seeds included).
    record: u64 = 0,
    /// Value and time of the last saved record: a record is saved when it
    /// beats the last saved one clearly (`beats`) and either by 5% or at
    /// least `save_interval_ns` after the last save, and once more at the
    /// end, so a slow climb does not write a file per step.
    saved_value: u64 = 0,
    saved_ns: u64 = 0,
    prng: std.Random.DefaultPrng,
    scratch: std.ArrayList(u8) = .empty,
    /// Set by `step` when a candidate became a record: the caller saves and
    /// registers it, then calls `saved`.
    pending: ?Candidate = null,
    parent_name: []const u8 = "",

    pub fn init(gpa: std.mem.Allocator, id: u32, metric: Metric, seconds: f64, max_size: usize, seeds: []const Item) Search {
        return .{
            .gpa = gpa,
            .id = id,
            .metric = metric,
            .budget_ns = @intFromFloat(@max(0.1, seconds) * 1e9),
            .max_size = max_size,
            .start_ns = profile_command.nowNs(),
            .seeds = seeds,
            .prng = .init(@as(u64, id) *% 0x9E3779B97F4A7C15 +% profile_command.nowNs()),
        };
    }

    pub fn deinit(self: *Search) void {
        for (self.population.items) |c| self.gpa.free(c.bytes);
        self.population.deinit(self.gpa);
        self.found.deinit(self.gpa);
        self.scratch.deinit(self.gpa);
    }

    /// A measured value needs this much over the record to count: timed
    /// metrics are noisy, exact ones are not.
    fn beats(self: *const Search, value: u64, than: u64) bool {
        return switch (self.metric) {
            .ns => value > than + than / 20,
            .instructions => value > than + than / 500,
            else => value > than,
        };
    }

    fn insert(self: *Search, bytes: []const u8, value: u64) !void {
        if (self.population.items.len >= population_cap) {
            const last = self.population.items[self.population.items.len - 1];
            if (value <= last.value) return;
            self.gpa.free(last.bytes);
            self.population.items.len -= 1;
        }
        const owned = try self.gpa.dupe(u8, bytes);
        var at: usize = self.population.items.len;
        for (self.population.items, 0..) |c, i| if (value > c.value) {
            at = i;
            break;
        };
        try self.population.insert(self.gpa, at, .{ .bytes = owned, .value = value });
    }

    /// Work for about `slice_ns`. Returns early with `pending` set when a
    /// new record needs saving.
    pub fn step(self: *Search, slice_ns: u64) void {
        if (self.done or self.pending != null) return;
        const t0 = profile_command.nowNs();
        while (profile_command.nowNs() - t0 < slice_ns) {
            self.elapsed_ns = profile_command.nowNs() - self.start_ns;
            if (self.elapsed_ns >= self.budget_ns or self.stopped) {
                // Save the final best before finishing.
                if (self.population.items.len > 0 and self.beats(self.population.items[0].value, self.saved_value)) {
                    self.pending = self.population.items[0];
                    return;
                }
                self.done = true;
                return;
            }
            if (self.seeded < self.seeds.len) {
                const seed = self.seeds[self.seeded];
                self.seeded += 1;
                if (seed.bytes.len > self.max_size) continue;
                const m = profile_command.measure(seed, self.metric);
                self.executions += 1;
                if (!m.accepted) {
                    self.rejected += 1;
                    continue;
                }
                self.insert(seed.bytes, m.value) catch {};
                // Seeds set the bar; they are already saved inputs.
                self.record = @max(self.record, m.value);
                self.saved_value = self.record;
                self.saved_ns = profile_command.nowNs();
                continue;
            }
            if (self.population.items.len == 0) {
                self.done = true;
                return;
            }
            self.mutate() catch return;
            const child: Item = .{ .name = "search candidate (a mutation of a population member)", .bytes = self.scratch.items };
            const m = profile_command.measure(child, self.metric);
            self.executions += 1;
            if (!m.accepted) {
                self.rejected += 1;
                continue;
            }
            const cheapest = self.population.items[self.population.items.len - 1].value;
            if (self.population.items.len < population_cap or m.value > cheapest) {
                self.insert(self.scratch.items, m.value) catch {};
                self.improvements += 1;
            }
            if (m.value > self.record) {
                self.record = m.value;
                const now = profile_command.nowNs();
                const big = m.value > self.saved_value + self.saved_value / 20;
                if (self.beats(m.value, self.saved_value) and (big or now - self.saved_ns >= save_interval_ns)) {
                    self.pending = .{ .bytes = self.scratch.items, .value = m.value };
                    return;
                }
            }
        }
        self.elapsed_ns = profile_command.nowNs() - self.start_ns;
    }

    /// The caller saved `pending` under `name`.
    pub fn saved(self: *Search, name: []const u8) void {
        const p = self.pending orelse return;
        self.found.append(self.gpa, .{ .name = name, .size = p.bytes.len, .value = p.value }) catch {};
        self.saved_value = p.value;
        self.saved_ns = profile_command.nowNs();
        self.pending = null;
    }

    fn mutate(self: *Search) !void {
        const r = self.prng.random();
        const pop = self.population.items;
        // Favour the costliest members: the minimum of two uniform picks.
        const parent = pop[@min(r.uintLessThan(usize, pop.len), r.uintLessThan(usize, pop.len))];
        self.scratch.clearRetainingCapacity();
        try self.scratch.appendSlice(self.gpa, parent.bytes);
        const ops = 1 + r.uintLessThan(usize, 4);
        for (0..ops) |_| try self.mutateOnce(r, pop);
        if (self.scratch.items.len > self.max_size) self.scratch.items.len = self.max_size;
    }

    fn mutateOnce(self: *Search, r: std.Random, pop: []const Candidate) !void {
        const b = &self.scratch;
        const len = b.items.len;
        const interesting = [_]u8{ 0, 1, 0x7f, 0x80, 0xff, ' ', '0', '9', 'a', '"', '[', '{', ',' };
        switch (r.uintLessThan(u8, 7)) {
            0 => if (len > 0) {
                b.items[r.uintLessThan(usize, len)] ^= @as(u8, 1) << r.int(u3);
            },
            1 => if (len > 0) {
                b.items[r.uintLessThan(usize, len)] = if (r.boolean()) interesting[r.uintLessThan(usize, interesting.len)] else r.int(u8);
            },
            2 => if (len < self.max_size) {
                const n = @min(1 + r.uintLessThan(usize, 8), self.max_size - len);
                const at = r.uintLessThan(usize, len + 1);
                var bytes: [8]u8 = undefined;
                r.bytes(bytes[0..n]);
                try b.insertSlice(self.gpa, at, bytes[0..n]);
            },
            3 => if (len > 1) {
                const at = r.uintLessThan(usize, len);
                const n = 1 + r.uintLessThan(usize, @min(len - at, 16));
                b.replaceRangeAssumeCapacity(at, n, &.{});
            },
            4 => if (len > 0 and len < self.max_size) {
                // Duplicate a range in place: repetition often costs more.
                const at = r.uintLessThan(usize, len);
                const n = @min(1 + r.uintLessThan(usize, @min(len - at, 64)), self.max_size - len);
                var copy: [64]u8 = undefined;
                @memcpy(copy[0..n], b.items[at..][0..n]);
                try b.insertSlice(self.gpa, at + n, copy[0..n]);
            },
            5 => if (pop.len > 1) {
                // Splice: our prefix, another member's suffix.
                const other = pop[r.uintLessThan(usize, pop.len)].bytes;
                const cut = if (len == 0) 0 else r.uintLessThan(usize, len + 1);
                const from = if (other.len == 0) 0 else r.uintLessThan(usize, other.len + 1);
                b.items.len = cut;
                try b.appendSlice(self.gpa, other[from..]);
            },
            else => if (len > 0) {
                // Swap two bytes.
                const i = r.uintLessThan(usize, len);
                const j = r.uintLessThan(usize, len);
                std.mem.swap(u8, &b.items[i], &b.items[j]);
            },
        }
    }
};
