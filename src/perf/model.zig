//! Builds the "roc-star-profile/0" model from raw profiler output: symbolize
//! every distinct address, expand inlined chains, intern frames and stacks,
//! join coverage with the line table, fit cost scaling, and emit JSON.

const std = @import("std");
const capture = @import("capture.zig");
const symbols = @import("symbols.zig");

pub const schema = "roc-star-profile/0";

/// Measured on four examples (queueModel, dictIterRoundTrip,
/// stringSplitRoundTrip, jsonRoundTrip), same corpus, --fuzz vs plain build:
/// total variation distance between function-level self-time shares.
const uninstrumented_accuracy = "a total variation distance of 0.12-0.17 (0.52-0.58 for the raw cpu profile)";

/// One raw profile over `RawStacks` ids.
pub const RawProfile = struct {
    key: []const u8,
    unit: []const u8,
    interval_ns: ?u64 = null,
    /// `[raw stack id, weight]`
    weights: []const [2]u64,
};

pub const InputRow = struct {
    name: []const u8,
    source_kind: []const u8 = "corpus_accepted",
    ns_median: f64 = 0,
    ns_iqr: f64 = 0,
    insns_median: ?f64 = null,
    size: u64,
    accepted: bool,
    ns: u64,
    instructions: ?u64 = null,
    cycles: ?u64 = null,
    allocs: u64,
    alloc_bytes: u64,
    peak_live_bytes: u64,
    realloc_moved_bytes: u64,
    /// Absent on a build without sanitizer coverage (no `--fuzz`).
    stack_bytes: ?u64,
    edges: ?u64,
};

pub const Workload = struct {
    inputs: u64,
    iterations: u64,
    runs: u64,
    wall_ns: u64,
    source: []const u8,
};

pub const CoverageInput = struct {
    pcs: []const capture.PcEntry,
    /// Per edge: how many inputs of the metrics pass executed it.
    inputs_hit: []const u32,
};

pub const Input = struct {
    target: []const u8,
    executable: []const u8,
    /// Runtime address of the executable's Mach-O header (slide + vmaddr), so
    /// raw addresses in an unsymbolized profile can be resolved offline with
    /// `atos -o EXECUTABLE -l LOAD_ADDRESS`.
    load_address: usize = 0,
    raw: *const capture.RawStacks,
    profiles: []const RawProfile,
    inputs: []const InputRow,
    workload: Workload,
    coverage: ?CoverageInput,
    notes: []const []const u8,
    /// Built with `--fuzz`: sanitizer-coverage counters and comparison
    /// tracing are compiled into the Roc code.
    instrumented: bool = false,
    /// Extra directories searched for `<Module>.roc` sources.
    source_dirs: []const []const u8 = &.{},
};

pub const FrameKey = struct {
    name: []const u8,
    module: []const u8,
    line: u32,
    kind: symbols.Kind,
    inlined: bool,
    /// Sanitizer-coverage instrumentation (emitted with kind
    /// "instrumentation"): a `--fuzz` hook or anything it calls.
    instrumentation: bool = false,
};

/// Runtime symbols the `--fuzz` instrumentation calls from Roc code.
fn isInstrumentationName(name: []const u8) bool {
    const prefixes = [_][]const u8{ "__sanitizer_cov", "__sancov", "_sanitizer_cov", "sanitizer_cov" };
    for (prefixes) |prefix| if (std.mem.startsWith(u8, name, prefix)) return true;
    return false;
}

/// The TLS accessor Roc's stack-depth instrumentation calls at every
/// function entry to reach `__sancov_lowest_stack`.
fn isTlvAccessor(name: []const u8) bool {
    return std.mem.eql(u8, name, "_tlv_get_addr") or std.mem.eql(u8, name, "tlv_get_addr") or std.mem.eql(u8, name, "__tlv_get_addr");
}

const FrameContext = struct {
    pub fn hash(_: FrameContext, k: FrameKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.name);
        h.update(&.{0});
        h.update(k.module);
        h.update(std.mem.asBytes(&k.line));
        h.update(&.{ @backingInt(k.kind), @intFromBool(k.inlined), @intFromBool(k.instrumentation) });
        return h.final();
    }
    pub fn eql(_: FrameContext, a: FrameKey, b: FrameKey) bool {
        return a.line == b.line and a.kind == b.kind and a.inlined == b.inlined and a.instrumentation == b.instrumentation and
            std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.module, b.module);
    }
};

const StackContext = struct {
    pub fn hash(_: StackContext, k: []const u32) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
    }
    pub fn eql(_: StackContext, a: []const u32, b: []const u32) bool {
        return std.mem.eql(u32, a, b);
    }
};

const Builder = struct {
    arena: std.mem.Allocator,
    symbolizer: ?*symbols.Symbolizer,
    instrumented: bool = false,
    frames: std.ArrayList(FrameKey) = .empty,
    frame_ids: std.HashMapUnmanaged(FrameKey, u32, FrameContext, 80) = .empty,
    stacks: std.ArrayList([]const u32) = .empty,
    stack_ids: std.HashMapUnmanaged([]const u32, u32, StackContext, 80) = .empty,
    /// Address passed to the symbolizer -> frame ids, innermost first.
    pc_cache: std.AutoHashMapUnmanaged(usize, []const u32) = .empty,

    fn frame(self: *Builder, key: FrameKey) !u32 {
        const entry = try self.frame_ids.getOrPut(self.arena, key);
        if (!entry.found_existing) {
            const owned: FrameKey = .{
                .name = try self.arena.dupe(u8, key.name),
                .module = try self.arena.dupe(u8, key.module),
                .line = key.line,
                .kind = key.kind,
                .inlined = key.inlined,
                .instrumentation = key.instrumentation,
            };
            entry.key_ptr.* = owned;
            entry.value_ptr.* = @intCast(self.frames.items.len);
            try self.frames.append(self.arena, owned);
        }
        return entry.value_ptr.*;
    }

    fn resolve(self: *Builder, address: usize) ![]const u32 {
        if (self.pc_cache.get(address)) |cached| return cached;
        var ids: std.ArrayList(u32) = .empty;
        if (self.symbolizer) |sym| {
            var out: [symbols.max_frames_per_pc]symbols.Frame = undefined;
            const resolved = sym.resolve(address, &out);
            // The symbolizer covers the executable only; name shared-library
            // frames (libsystem malloc, memmove) from the dynamic symbol table.
            if (resolved.len == 1 and resolved[0].kind == .unknown) {
                if (capture.symbolName(address)) |name| {
                    try ids.append(self.arena, try self.frame(.{ .name = name, .module = "", .line = 0, .kind = .host, .inlined = false }));
                }
            }
            if (ids.items.len == 0) for (resolved) |f| {
                try ids.append(self.arena, try self.frame(.{ .name = f.name, .module = f.module, .line = f.line, .kind = f.kind, .inlined = f.inlined }));
            };
        }
        if (ids.items.len == 0) {
            const name = try std.fmt.allocPrint(self.arena, "0x{x}", .{address});
            try ids.append(self.arena, try self.frame(.{ .name = name, .module = "", .line = 0, .kind = .unknown, .inlined = false }));
        }
        const owned = try ids.toOwnedSlice(self.arena);
        try self.pc_cache.put(self.arena, address, owned);
        return owned;
    }

    /// In a `--fuzz` build, re-intern the first sanitizer-coverage frame of
    /// a root-first stack, and every frame it calls, as instrumentation.
    fn markInstrumentation(self: *Builder, ids: []u32) !void {
        var inside = false;
        for (ids, 0..) |*id, i| {
            const f = self.frames.items[id.*];
            if (!inside) {
                if (isInstrumentationName(f.name)) {
                    inside = true;
                } else if (isTlvAccessor(f.name) and i > 0) {
                    const parent = self.frames.items[ids[i - 1]].kind;
                    // Roc code and the Roc runtime (refcount helpers, builtin
                    // wrappers) use no TLS of their own; the host might.
                    inside = parent == .roc or parent == .platform or parent == .builtin or parent == .runtime;
                }
            }
            if (inside and !f.instrumentation) {
                var key = f;
                key.instrumentation = true;
                id.* = try self.frame(key);
            }
        }
    }

    fn leafIsInstrumentation(self: *const Builder, stack_id: u64) bool {
        const s = self.stacks.items[@intCast(stack_id)];
        return s.len > 0 and self.frames.items[s[s.len - 1]].instrumentation;
    }

    /// Raw key `[leaf_or_0, return addresses innermost first]` -> model stack.
    fn stack(self: *Builder, raw: []const usize) !u32 {
        var ids: std.ArrayList(u32) = .empty;
        // Root first: outermost return address first, each pc's inline chain
        // reversed so the outer (non-inlined) function precedes its inlinees.
        var index = raw.len;
        while (index > 1) {
            index -= 1;
            const chain = try self.resolve(raw[index] -| 1);
            var j = chain.len;
            while (j > 0) {
                j -= 1;
                try ids.append(self.arena, chain[j]);
            }
        }
        if (raw.len > 0 and raw[0] != 0) {
            const chain = try self.resolve(raw[0]);
            var j = chain.len;
            while (j > 0) {
                j -= 1;
                try ids.append(self.arena, chain[j]);
            }
        }
        if (ids.items.len == 0) {
            try ids.append(self.arena, try self.frame(.{ .name = "[host] outside the Roc call", .module = "", .line = 0, .kind = .host, .inlined = false }));
        }
        if (self.instrumented) try self.markInstrumentation(ids.items);
        const entry = try self.stack_ids.getOrPut(self.arena, ids.items);
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(self.stacks.items.len);
            try self.stacks.append(self.arena, ids.items);
        }
        return entry.value_ptr.*;
    }
};

/// A frame and stack table shared by several profiles (the bench command's
/// cases): symbolize raw stacks once and intern them into one table.
pub const Table = struct {
    builder: Builder,
    symbolizer_storage: symbols.Symbolizer = undefined,
    debug_info: bool = false,
    notes: std.ArrayList([]const u8) = .empty,
    located: ?SourceMap = null,

    /// The table keeps a pointer to its own symbolizer, so it lives where
    /// `create` puts it.
    pub fn create(arena: std.mem.Allocator, instrumented: bool) !*Table {
        const t = try arena.create(Table);
        t.* = .{ .builder = .{ .arena = arena, .symbolizer = null, .instrumented = instrumented } };
        if (symbols.Symbolizer.openSelf(std.heap.c_allocator)) |opened| {
            t.symbolizer_storage = opened;
            t.builder.symbolizer = &t.symbolizer_storage;
            t.debug_info = t.symbolizer_storage.hasDebugInfo();
        } else |err| {
            try t.notes.append(arena, try std.fmt.allocPrint(arena, "symbolizer unavailable ({s}): frames are raw addresses", .{@errorName(err)}));
        }
        if (!t.debug_info) try t.notes.append(arena, "no debug info: rebuild with --debug for Roc function names and lines");
        return t;
    }

    pub fn deinit(self: *Table) void {
        if (self.builder.symbolizer) |s| s.deinit();
        self.builder.symbolizer = null;
    }

    /// Raw key `[leaf_or_0, return addresses innermost first]` -> stack id
    /// (root first, inline chains expanded).
    pub fn stack(self: *Table, raw_key: []const usize) !u32 {
        return self.builder.stack(raw_key);
    }

    pub fn frames(self: *const Table) []const FrameKey {
        return self.builder.frames.items;
    }

    pub fn stacks(self: *const Table) []const []const u32 {
        return self.builder.stacks.items;
    }

    /// The declaration line of a Roc function from its debug info
    /// (`DW_AT_decl_line`), also for a function that exists only inlined;
    /// 0 when unknown.
    pub fn declLine(self: *const Table, name: []const u8, module: []const u8) u32 {
        const sym = self.builder.symbolizer orelse return 0;
        for (sym.functions()) |f| {
            if (f.decl_line != 0 and std.mem.eql(u8, f.name, name) and std.mem.eql(u8, f.module, module)) return f.decl_line;
        }
        return sym.declLine(name, module);
    }

    /// See `Symbolizer.declaredElsewhere`.
    pub fn declaredElsewhere(self: *const Table, name: []const u8, module: []const u8) []const u8 {
        const sym = self.builder.symbolizer orelse return "";
        return sym.declaredElsewhere(name, module);
    }

    pub fn frameKind(f: FrameKey) []const u8 {
        return if (f.instrumentation) "instrumentation" else @tagName(f.kind);
    }

    pub fn writeFrames(self: *const Table, j: *std.json.Stringify) !void {
        try j.beginArray();
        for (self.builder.frames.items) |f| {
            try j.beginObject();
            try j.objectField("name");
            try j.write(f.name);
            try j.objectField("module");
            try j.write(f.module);
            try j.objectField("line");
            try j.write(f.line);
            try j.objectField("kind");
            try j.write(frameKind(f));
            try j.objectField("inlined");
            try j.write(f.inlined);
            try j.endObject();
        }
        try j.endArray();
    }

    /// The source files of the app and platform modules among the frames,
    /// found once (see `locateSources`).
    pub fn sources(self: *Table, arena: std.mem.Allocator, source_dirs: []const []const u8, executable: []const u8) !*const SourceMap {
        if (self.located) |*m| return m;
        var modules: std.ArrayList([]const u8) = .empty;
        for (self.builder.frames.items) |f| if ((f.kind == .roc or f.kind == .platform) and f.module.len > 0) try modules.append(arena, f.module);
        const hints: []const symbols.Function = if (self.builder.symbolizer) |s| s.functions() else &.{};
        const rows: []const symbols.LineRow = if (self.builder.symbolizer) |s| s.lineRows() else &.{};
        self.located = try locateSources(arena, source_dirs, executable, modules.items, hints, rows);
        return &self.located.?;
    }

    /// `"sources": {MODULE: TEXT}` and `"source_paths": {MODULE: PATH}` for
    /// the app and platform modules among the frames, when their files are
    /// found; writes nothing when none is.
    pub fn writeSources(self: *Table, arena: std.mem.Allocator, j: *std.json.Stringify, source_dirs: []const []const u8, executable: []const u8) !void {
        try writeSourceMap(j, try self.sources(arena, source_dirs, executable));
    }
};

pub const Fit = struct { metric: []const u8, exponent: f64, r2: f64, points: usize };

/// Least-squares fit of log(metric) against log(size) over inputs whose size
/// and metric are positive. Needs 5 points and a 4x spread of sizes.
pub fn fit(metric: []const u8, sizes: []const f64, values: []const f64) ?Fit {
    var n: f64 = 0;
    var sx: f64 = 0;
    var sy: f64 = 0;
    var sxx: f64 = 0;
    var sxy: f64 = 0;
    var syy: f64 = 0;
    var min_size: f64 = std.math.inf(f64);
    var max_size: f64 = 0;
    for (sizes, values) |size, v| {
        if (size <= 0 or v <= 0) continue;
        const x = @log(size);
        const y = @log(v);
        n += 1;
        sx += x;
        sy += y;
        sxx += x * x;
        sxy += x * y;
        syy += y * y;
        min_size = @min(min_size, size);
        max_size = @max(max_size, size);
    }
    if (n < 5 or max_size < 4 * min_size) return null;
    const vx = n * sxx - sx * sx;
    const vy = n * syy - sy * sy;
    // A constant metric (or constant size) has no exponent worth reporting.
    if (vx <= 1e-9 * n * n or vy <= 1e-9 * n * n) return null;
    const slope = (n * sxy - sx * sy) / vx;
    const r2 = ((n * sxy - sx * sy) * (n * sxy - sx * sy)) / (vx * vy);
    if (!std.math.isFinite(slope) or !std.math.isFinite(r2)) return null;
    return .{ .metric = metric, .exponent = slope, .r2 = r2, .points = @intFromFloat(n) };
}

const EdgePc = struct { pc: usize, hit: u32 };

fn lessEdge(_: void, a: EdgePc, b: EdgePc) bool {
    return a.pc < b.pc;
}

const LineKey = struct { module: []const u8, line: u32 };

fn lessLine(_: void, a: LineHits, b: LineHits) bool {
    const order = std.mem.order(u8, a.module, b.module);
    if (order != .eq) return order == .lt;
    return a.line < b.line;
}

const LineHits = struct { module: []const u8, line: u32, hits: u32 };

/// Build the model and return its JSON. `arena` owns everything returned.
pub fn build(arena: std.mem.Allocator, input: Input) ![]u8 {
    var symbolizer_storage: symbols.Symbolizer = undefined;
    var symbolizer: ?*symbols.Symbolizer = null;
    var notes: std.ArrayList([]const u8) = .empty;
    try notes.appendSlice(arena, input.notes);
    if (symbols.Symbolizer.openSelf(std.heap.c_allocator)) |opened| {
        symbolizer_storage = opened;
        symbolizer = &symbolizer_storage;
    } else |err| {
        try notes.append(arena, try std.fmt.allocPrint(arena, "symbolizer unavailable ({s}): frames are raw addresses", .{@errorName(err)}));
    }
    defer if (symbolizer) |s| s.deinit();
    const debug_info = if (symbolizer) |s| s.hasDebugInfo() else false;
    if (!debug_info) try notes.append(arena, "no debug info: rebuild with --debug for Roc function names and lines");

    var b: Builder = .{ .arena = arena, .symbolizer = symbolizer, .instrumented = input.instrumented };
    if (input.instrumented) {
        try notes.append(arena, "build: instrumented (--fuzz): sanitizer-coverage counters give edges, coverage and stack_bytes, but the comparison tracing and counters the instrumentation adds inflate CPU time several-fold; frames of the instrumentation have kind \"instrumentation\", and cpu_uninstrumented drops the samples whose leaf is one. For CPU profiles, prefer a build without --fuzz (roc build --debug)");
    } else {
        try notes.append(arena, "build: not instrumented (no --fuzz): CPU time is undistorted, but there are no sanitizer-coverage counters, so edges, coverage and stack_bytes are absent; profile a --fuzz build for coverage");
    }

    // Profiles: raw ids -> model stacks, merging raw stacks that symbolize
    // to the same frames.
    const ProfileOut = struct { key: []const u8, unit: []const u8, interval_ns: ?u64, total: u64, weights: []const [2]u64 };
    var profiles: std.ArrayList(ProfileOut) = .empty;
    for (input.profiles) |p| {
        var merged: std.AutoArrayHashMapUnmanaged(u32, u64) = .empty;
        var total: u64 = 0;
        for (p.weights) |w| {
            if (w[1] == 0) continue;
            const id = try b.stack(input.raw.keys.items[@intCast(w[0])]);
            const entry = try merged.getOrPut(arena, id);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += w[1];
            total += w[1];
        }
        const weights = try arena.alloc([2]u64, merged.count());
        for (merged.keys(), merged.values(), 0..) |k, v, i| weights[i] = .{ k, v };
        std.mem.sort([2]u64, weights, {}, struct {
            fn less(_: void, x: [2]u64, y: [2]u64) bool {
                return x[0] < y[0];
            }
        }.less);
        try profiles.append(arena, .{ .key = p.key, .unit = p.unit, .interval_ns = p.interval_ns, .total = total, .weights = weights });
        if (input.instrumented and std.mem.eql(u8, p.key, "cpu")) {
            var kept: std.ArrayList([2]u64) = .empty;
            var kept_total: u64 = 0;
            for (weights) |w| {
                if (b.leafIsInstrumentation(w[0])) continue;
                try kept.append(arena, w);
                kept_total += w[1];
            }
            try profiles.append(arena, .{ .key = "cpu_uninstrumented", .unit = p.unit, .interval_ns = p.interval_ns, .total = kept_total, .weights = kept.items });
            try notes.append(arena, try std.fmt.allocPrint(arena, "cpu_uninstrumented: the cpu samples minus the {d:.1}% whose leaf is instrumentation; it removes the time spent inside the hooks but not their effect on the code around them (extra loads, stores and spills, larger frames, displaced registers). Measured on four examples, its function-level self-time shares were " ++ uninstrumented_accuracy ++ " from a build without --fuzz on the same inputs: good for finding the hot functions, not for their exact shares", .{
                if (total == 0) 0 else 100.0 * @as(f64, @floatFromInt(total - kept_total)) / @as(f64, @floatFromInt(total)),
            }));
        }
    }

    // Coverage.
    var edges_total: usize = 0;
    var edges_hit: usize = 0;
    var line_hits: std.ArrayList(LineHits) = .empty;
    const FunctionCoverage = struct { name: []const u8, module: []const u8, line: u32, kind: []const u8, edges: u32, edges_hit: u32 };
    var function_cov: std.ArrayList(FunctionCoverage) = .empty;
    if (input.coverage) |cov| {
        edges_total = cov.pcs.len;
        const edges = try arena.alloc(EdgePc, cov.pcs.len);
        for (cov.pcs, 0..) |entry, i| {
            const hit = if (i < cov.inputs_hit.len) cov.inputs_hit[i] else 0;
            edges[i] = .{ .pc = entry.pc, .hit = hit };
            if (hit != 0) edges_hit += 1;
        }
        std.mem.sort(EdgePc, edges, {}, lessEdge);
        if (symbolizer) |sym| {
            const rows = sym.lineRows();
            if (rows.len > 0) {
                var map: std.HashMapUnmanaged(LineKey, u32, struct {
                    pub fn hash(_: @This(), k: LineKey) u64 {
                        var h = std.hash.Wyhash.init(0);
                        h.update(k.module);
                        h.update(std.mem.asBytes(&k.line));
                        return h.final();
                    }
                    pub fn eql(_: @This(), x: LineKey, y: LineKey) bool {
                        return x.line == y.line and std.mem.eql(u8, x.module, y.module);
                    }
                }, 80) = .empty;
                var row: usize = 0;
                for (edges) |edge| {
                    // Rows are sorted by address: advance to the last row at
                    // or below this edge's pc.
                    while (row + 1 < rows.len and rows[row + 1].pc <= edge.pc) row += 1;
                    if (rows[row].pc > edge.pc or rows[row].line == 0) continue;
                    const entry = try map.getOrPut(arena, .{ .module = rows[row].module, .line = rows[row].line });
                    if (!entry.found_existing) entry.value_ptr.* = 0;
                    entry.value_ptr.* = @max(entry.value_ptr.*, edge.hit);
                }
                var it = map.iterator();
                while (it.next()) |entry| try line_hits.append(arena, .{ .module = entry.key_ptr.module, .line = entry.key_ptr.line, .hits = entry.value_ptr.* });
                std.mem.sort(LineHits, line_hits.items, {}, lessLine);
            }
            // Nearly all Roc code is inlined into a few out-of-line bodies,
            // so an edge counts for every function in its pc's inline chain.
            const FnKey = struct { name: []const u8, module: []const u8 };
            var fn_index: std.HashMapUnmanaged(FnKey, usize, struct {
                pub fn hash(_: @This(), k: FnKey) u64 {
                    var h = std.hash.Wyhash.init(0);
                    h.update(k.name);
                    h.update(&.{0});
                    h.update(k.module);
                    return h.final();
                }
                pub fn eql(_: @This(), x: FnKey, y: FnKey) bool {
                    return std.mem.eql(u8, x.name, y.name) and std.mem.eql(u8, x.module, y.module);
                }
            }, 80) = .empty;
            for (sym.functions()) |f| {
                const entry = try fn_index.getOrPut(arena, .{ .name = f.name, .module = f.module });
                if (!entry.found_existing) {
                    entry.value_ptr.* = function_cov.items.len;
                    try function_cov.append(arena, .{ .name = f.name, .module = f.module, .line = f.decl_line, .kind = @tagName(symbols.kindForFrame(f.module, f.name)), .edges = 0, .edges_hit = 0 });
                }
            }
            var out_frames: [symbols.max_frames_per_pc]symbols.Frame = undefined;
            for (edges) |edge| {
                const chain = sym.resolve(edge.pc, &out_frames);
                for (chain, 0..) |f, k| {
                    if (f.kind == .unknown or f.kind == .host or f.kind == .runtime) continue;
                    // The same function twice in one chain (recursion
                    // inlined into itself) counts the edge once.
                    var seen = false;
                    for (chain[0..k]) |g| if (std.mem.eql(u8, g.name, f.name) and std.mem.eql(u8, g.module, f.module)) {
                        seen = true;
                    };
                    if (seen) continue;
                    const entry = try fn_index.getOrPut(arena, .{ .name = f.name, .module = f.module });
                    if (!entry.found_existing) {
                        entry.value_ptr.* = function_cov.items.len;
                        try function_cov.append(arena, .{ .name = f.name, .module = f.module, .line = 0, .kind = @tagName(f.kind), .edges = 0, .edges_hit = 0 });
                    }
                    const fc = &function_cov.items[entry.value_ptr.*];
                    fc.edges += 1;
                    if (edge.hit != 0) fc.edges_hit += 1;
                }
            }
        }
    }

    // Scaling.
    var fits: std.ArrayList(Fit) = .empty;
    {
        const n = input.inputs.len;
        const sizes = try arena.alloc(f64, n);
        const values = try arena.alloc(f64, n);
        for (input.inputs, 0..) |row, i| sizes[i] = @floatFromInt(row.size);
        inline for (.{ "ns", "instructions", "cycles", "allocs", "alloc_bytes", "stack_bytes" }) |metric| {
            for (input.inputs, 0..) |row, i| {
                const v = @field(row, metric);
                values[i] = if (@TypeOf(v) == ?u64) @floatFromInt(v orelse 0) else @floatFromInt(v);
            }
            if (fit(metric, sizes, values)) |f| try fits.append(arena, f);
        }
    }

    // Emit.
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    try j.objectField("schema");
    try j.write(schema);
    try j.objectField("target");
    try j.write(input.target);
    try j.objectField("executable");
    try j.write(input.executable);
    try j.objectField("load_address");
    try j.print("\"0x{x}\"", .{input.load_address});
    try j.objectField("debug_info");
    try j.write(debug_info);
    try j.objectField("instrumented");
    try j.write(input.instrumented);
    try j.objectField("workload");
    try j.write(input.workload);

    try j.objectField("frames");
    try j.beginArray();
    for (b.frames.items) |f| {
        try j.beginObject();
        try j.objectField("name");
        try j.write(f.name);
        try j.objectField("module");
        try j.write(f.module);
        try j.objectField("line");
        try j.write(f.line);
        try j.objectField("kind");
        try j.write(if (f.instrumentation) "instrumentation" else @tagName(f.kind));
        try j.objectField("inlined");
        try j.write(f.inlined);
        try j.endObject();
    }
    try j.endArray();

    try j.objectField("stacks");
    try j.write(b.stacks.items);

    try j.objectField("profiles");
    try j.beginObject();
    for (profiles.items) |p| {
        try j.objectField(p.key);
        try j.beginObject();
        try j.objectField("unit");
        try j.write(p.unit);
        if (p.interval_ns) |interval| {
            try j.objectField("interval_ns");
            try j.write(interval);
        }
        try j.objectField("total");
        try j.write(p.total);
        try j.objectField("weights");
        try j.write(p.weights);
        try j.endObject();
    }
    try j.endObject();

    try j.objectField("inputs");
    try j.beginArray();
    for (input.inputs) |row| {
        try j.beginObject();
        inline for (@typeInfo(InputRow).@"struct".field_names) |field_name| {
            const v = @field(row, field_name);
            if (@TypeOf(v) == ?u64) {
                if (v) |present| {
                    try j.objectField(field_name);
                    try j.write(present);
                }
            } else {
                try j.objectField(field_name);
                try j.write(v);
            }
        }
        try j.endObject();
    }
    try j.endArray();

    if (input.coverage != null) {
        try j.objectField("coverage");
        try j.beginObject();
        try j.objectField("edges_total");
        try j.write(edges_total);
        try j.objectField("edges_hit");
        try j.write(edges_hit);
        try j.objectField("lines");
        try j.write(line_hits.items);
        try j.objectField("functions");
        try j.write(function_cov.items);
        try j.endObject();
    }

    // Sources of the app and platform modules that appear, when found.
    {
        var modules: std.ArrayList([]const u8) = .empty;
        for (b.frames.items) |f| if ((f.kind == .roc or f.kind == .platform) and f.module.len > 0) try modules.append(arena, f.module);
        for (line_hits.items) |l| if (l.module.len > 0 and symbols.kindForModule(l.module) != .builtin) try modules.append(arena, l.module);
        const hints: []const symbols.Function = if (symbolizer) |sym| sym.functions() else &.{};
        const rows: []const symbols.LineRow = if (symbolizer) |sym| sym.lineRows() else &.{};
        const located = try locateSources(arena, input.source_dirs, input.executable, modules.items, hints, rows);
        try writeSourceMap(&j, &located);
    }

    try j.objectField("scaling");
    try j.write(fits.items);
    try j.objectField("notes");
    try j.write(notes.items);
    try j.endObject();
    return out.toOwnedSlice();
}

test "power-law fit recovers the exponent" {
    const sizes = [_]f64{ 1, 2, 4, 8, 16, 32 };
    var values: [6]f64 = undefined;
    for (sizes, 0..) |s, i| values[i] = 3 * s * s;
    const f = fit("ns", &sizes, &values).?;
    try std.testing.expectApproxEqAbs(@as(f64, 2), f.exponent, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1), f.r2, 1e-9);
}

fn io() std.Io {
    std.Io.Threaded.global_single_threaded.allocator = std.heap.c_allocator;
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Source = struct { path: []const u8, text: []const u8 };
pub const SourceMap = std.StringArrayHashMapUnmanaged(Source);

fn writeSourceMap(j: *std.json.Stringify, located: *const SourceMap) !void {
    if (mismatched.count() > 0) {
        try j.objectField("source_mismatches");
        try j.beginObject();
        for (mismatched.keys(), mismatched.values()) |module, path| {
            try j.objectField(module);
            try j.write(path);
        }
        try j.endObject();
    }
    if (located.count() == 0) return;
    try j.objectField("sources");
    try j.beginObject();
    for (located.keys(), located.values()) |module, source| {
        try j.objectField(module);
        try j.write(source.text);
    }
    try j.endObject();
    try j.objectField("source_paths");
    try j.beginObject();
    for (located.keys(), located.values()) |module, source| {
        try j.objectField(module);
        try j.write(source.path);
    }
    try j.endObject();
}

/// How deep below each search root `<Module>.roc` is looked for, and how
/// many directories one search may open.
const search_depth = 4;
const search_directory_limit = 4000;

fn skippedDirectory(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, ".")) return true;
    const skipped = [_][]const u8{ "node_modules", "zig-out", "zig-cache", "target", "dist" };
    for (skipped) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

/// Find the source file of each module: `<Module>.roc` under the given
/// directories, then the current directory, then the executable's
/// directory, each searched `search_depth` levels down. Roc's debug info
/// names a module but not its file (the compile directory is "."), so a
/// module name can match several files: every multi-file example has a
/// `main.roc`, and so does the platform. The file whose lines declare the
/// most of the module's functions at their debug-info lines wins, the first
/// found on a tie.
/// Why no file was used for a module that had candidates, by module: the
/// reports say an excerpt was refused, which file and why.
pub var mismatched: std.StringArrayHashMapUnmanaged([]const u8) = .empty;

/// Seconds since the epoch of a file's last change, 0 when unknown.
fn modified(path: []const u8) i128 {
    const st = std.Io.Dir.cwd().statFile(io(), path, .{}) catch return 0;
    return st.mtime.nanoseconds;
}

/// Where Roc keeps downloaded packages: `$ROC_CACHE_DIR/packages`, else
/// `$XDG_CACHE_HOME/roc/packages`, else `~/.cache/roc/packages`.
fn packageCache(arena: std.mem.Allocator) ?[]const u8 {
    if (std.c.getenv("ROC_CACHE_DIR")) |d| return std.fs.path.join(arena, &.{ std.mem.span(d), "packages" }) catch null;
    if (std.c.getenv("XDG_CACHE_HOME")) |d| return std.fs.path.join(arena, &.{ std.mem.span(d), "roc", "packages" }) catch null;
    if (std.c.getenv("HOME")) |d| return std.fs.path.join(arena, &.{ std.mem.span(d), ".cache", "roc", "packages" }) catch null;
    return null;
}

pub fn locateSources(arena: std.mem.Allocator, extra: []const []const u8, executable: []const u8, modules: []const []const u8, hints: []const symbols.Function, rows: []const symbols.LineRow) !SourceMap {
    var wanted: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    for (modules) |m| {
        const e = try wanted.getOrPut(arena, m);
        if (!e.found_existing) e.value_ptr.* = .empty;
    }
    var result: SourceMap = .empty;
    if (wanted.count() == 0) return result;

    var roots: std.ArrayList([]const u8) = .empty;
    try roots.appendSlice(arena, extra);
    try roots.append(arena, ".");
    try roots.append(arena, std.fs.path.dirname(executable) orelse ".");
    // Dependencies' sources are in Roc's package cache; the line-table check
    // below keeps a same-named module of another package out.
    if (packageCache(arena)) |cache| try roots.append(arena, cache);
    const Pending = struct { path: []const u8, depth: usize };
    var queue: std.ArrayList(Pending) = .empty;
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    var opened: usize = 0;
    for (roots.items) |root| {
        queue.clearRetainingCapacity();
        try queue.append(arena, .{ .path = root, .depth = 0 });
        var next: usize = 0;
        while (next < queue.items.len and opened < search_directory_limit) : (next += 1) {
            const at = queue.items[next];
            const real = std.Io.Dir.cwd().realPathFileAlloc(io(), at.path, arena) catch continue;
            if ((try visited.getOrPut(arena, real)).found_existing) continue;
            var dir = std.Io.Dir.cwd().openDir(io(), at.path, .{ .iterate = true }) catch continue;
            defer dir.close(io());
            opened += 1;
            var it = dir.iterate();
            while (it.next(io()) catch null) |entry| {
                if (entry.kind == .directory) {
                    if (at.depth < search_depth and !skippedDirectory(entry.name)) {
                        try queue.append(arena, .{ .path = try joinDisplay(arena, at.path, entry.name), .depth = at.depth + 1 });
                    }
                    continue;
                }
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".roc")) continue;
                const list = wanted.getPtr(entry.name[0 .. entry.name.len - 4]) orelse continue;
                try list.append(arena, try joinDisplay(arena, at.path, entry.name));
            }
        }
    }

    for (wanted.keys(), wanted.values()) |module, candidates| {
        var best: ?Source = null;
        var best_score: usize = 0;
        var refused: ?[]const u8 = null;
        const built = if (executable.len > 0) modified(executable) else 0;
        for (candidates.items) |path| {
            const text = readSource(arena, path) orelse continue;
            // A copy of the source that is not what was compiled puts the
            // code's lines on blank lines, comments or past the end.
            if (!linesMatch(text, module, rows)) {
                refused = try std.fmt.allocPrint(arena, "{s} has the module's name, but its lines do not match the debug info (another copy of the source, or edited since the build)", .{path});
                continue;
            }
            // Edited after the build: its lines may have moved.
            if (built != 0 and modified(path) > built) {
                refused = try std.fmt.allocPrint(arena, "{s} changed after this executable was built; rebuild for excerpts that match", .{path});
                continue;
            }
            const score = declarationMatches(text, module, hints);
            if (best == null or score > best_score) {
                best = .{ .path = path, .text = text };
                best_score = score;
            }
        }
        if (best) |found| try result.put(arena, module, found) else if (refused) |why| try mismatched.put(std.heap.c_allocator, module, try std.heap.c_allocator.dupe(u8, why));
    }
    return result;
}

/// Whether the lines the line table gives for `module`'s code are lines of
/// code in `text`: no more than a tenth of them blank, comments or past the
/// end. Too few lines to tell count as a match.
fn linesMatch(text: []const u8, module: []const u8, rows: []const symbols.LineRow) bool {
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(std.heap.c_allocator);
    starts.append(std.heap.c_allocator, 0) catch return true;
    for (text, 0..) |c, i| if (c == '\n') starts.append(std.heap.c_allocator, i + 1) catch return true;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(std.heap.c_allocator);
    var checked: usize = 0;
    var off: usize = 0;
    for (rows) |r| {
        if (r.line == 0 or !std.mem.eql(u8, r.module, module)) continue;
        if ((seen.getOrPut(std.heap.c_allocator, r.line) catch return true).found_existing) continue;
        checked += 1;
        if (r.line > starts.items.len) {
            off += 1;
            continue;
        }
        const start = starts.items[r.line - 1];
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        const line = std.mem.trim(u8, text[start..end], " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "#")) off += 1;
    }
    return checked < 20 or off * 10 <= checked;
}

test "line-table lines tell the compiled file from another copy" {
    var rows: [30]symbols.LineRow = undefined;
    for (&rows, 0..) |*r, i| r.* = .{ .pc = i, .module = "M", .line = @intCast(i + 1) };
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(std.testing.allocator);
    for (0..30) |i| try code.print(std.testing.allocator, "x{d} = {d}\n", .{ i, i });
    try std.testing.expect(linesMatch(code.items, "M", &rows));
    var other: std.ArrayList(u8) = .empty;
    defer other.deinit(std.testing.allocator);
    for (0..30) |i| try other.appendSlice(std.testing.allocator, if (i % 3 == 0) "\n" else "# note\n");
    try std.testing.expect(!linesMatch(other.items, "M", &rows));
}

/// `dir/name`, without a leading `./`.
fn joinDisplay(arena: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    if (std.mem.eql(u8, dir, ".")) return arena.dupe(u8, name);
    return std.fs.path.join(arena, &.{ dir, name });
}

fn readSource(arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const path_z = arena.dupeSentinel(u8, path, 0) catch return null;
    const file = std.c.fopen(path_z.ptr, "rb") orelse return null;
    defer _ = std.c.fclose(file);
    var bytes: std.ArrayList(u8) = .empty;
    var chunk: [16384]u8 = undefined;
    while (true) {
        const n = std.c.fread(&chunk, 1, chunk.len, file);
        if (n == 0) break;
        bytes.appendSlice(arena, chunk[0..n]) catch return null;
        if (bytes.items.len > 4 * 1024 * 1024) return null;
    }
    return bytes.items;
}

/// How many of `module`'s functions `text` declares at the line debug info
/// gives for them.
fn declarationMatches(text: []const u8, module: []const u8, hints: []const symbols.Function) usize {
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(std.heap.c_allocator);
    starts.append(std.heap.c_allocator, 0) catch return 0;
    for (text, 0..) |c, i| if (c == '\n') starts.append(std.heap.c_allocator, i + 1) catch return 0;
    var matches: usize = 0;
    for (hints) |f| {
        if (f.decl_line == 0 or f.decl_line > starts.items.len or !std.mem.eql(u8, f.module, module)) continue;
        const name = if (std.mem.lastIndexOfScalar(u8, f.name, '.')) |dot| f.name[dot + 1 ..] else f.name;
        if (name.len == 0 or std.mem.indexOfAny(u8, name, ":#~ ") != null) continue;
        const start = starts.items[f.decl_line - 1];
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        const line = std.mem.trimStart(u8, text[start..end], " \t");
        if (!std.mem.startsWith(u8, line, name)) continue;
        const rest = line[name.len..];
        if (rest.len == 0 or rest[0] == ' ' or rest[0] == '=' or rest[0] == ':') matches += 1;
    }
    return matches;
}

test "declaration lines choose between files of the same module name" {
    const hints = [_]symbols.Function{
        .{ .name = "push", .module = "main", .decl_line = 2, .low_pc = 0, .high_pc = 0 },
        .{ .name = "pop", .module = "main", .decl_line = 3, .low_pc = 0, .high_pc = 0 },
        .{ .name = "other", .module = "Other", .decl_line = 1, .low_pc = 0, .high_pc = 0 },
    };
    try std.testing.expectEqual(@as(usize, 2), declarationMatches("app\npush = |q| q\npop : Q -> Q\n", "main", &hints));
    try std.testing.expectEqual(@as(usize, 0), declarationMatches("platform\nrequires\npushed = 1\n", "main", &hints));
}
