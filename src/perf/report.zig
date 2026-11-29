//! Profile report: a self-contained HTML viewer, folded stacks for other
//! tools, and a terminal summary. Everything reads the "roc-star-profile/0"
//! JSON model, so the report never depends on how the profile was captured.

const std = @import("std");
const agent = @import("agent.zig");
const Allocator = std.mem.Allocator;

const template = @embedFile("report.html");
const profile_marker = "/*__PROFILE_JSON__*/null";
const baseline_marker = "/*__BASELINE_JSON__*/null";

extern "c" fn fflush(?*std.c.FILE) c_int;

fn io() std.Io {
    std.Io.Threaded.global_single_threaded.allocator = std.heap.c_allocator;
    return std.Io.Threaded.global_single_threaded.io();
}

fn writeFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = std.c.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

fn writeFile(allocator: Allocator, path: []const u8, bytes: []const u8) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const file = std.c.fopen(path_z.ptr, "wb") orelse return error.CannotCreateFile;
    var open = true;
    defer if (open) {
        _ = std.c.fclose(file);
    };
    if (std.c.fwrite(bytes.ptr, 1, bytes.len, file) != bytes.len or fflush(file) != 0) return error.CannotWriteFile;
    open = false;
    if (std.c.fclose(file) != 0) return error.CannotWriteFile;
}

// The last `write` records what it produced so `printSummary` can say where.
const max_written = 16;
var written_storage: [max_written][512]u8 = undefined;
var written_len: [max_written]usize = undefined;
var written_count: usize = 0;

fn recordWritten(path: []const u8) void {
    if (written_count >= max_written or path.len > written_storage[0].len) return;
    @memcpy(written_storage[written_count][0..path.len], path);
    written_len[written_count] = path.len;
    written_count += 1;
}

/// Write `<output_dir>/profile.html` and folded stacks for every non-empty
/// profile (`profile.folded` for cpu, `profile.<name>.folded` for the rest).
pub fn write(gpa: Allocator, output_dir: []const u8, profile_json: []const u8) !void {
    return writeImpl(gpa, output_dir, profile_json, null);
}

/// Same as `write`, with a baseline profile embedded so the viewer adds its
/// comparison tab.
pub fn writeDiff(gpa: Allocator, output_dir: []const u8, profile_json: []const u8, baseline_json: []const u8) !void {
    return writeImpl(gpa, output_dir, profile_json, baseline_json);
}

fn writeImpl(gpa: Allocator, output_dir: []const u8, profile_json: []const u8, baseline_json: ?[]const u8) !void {
    written_count = 0;
    try std.Io.Dir.createDirPath(.cwd(), io(), output_dir);
    const html = try renderHtml(gpa, profile_json, baseline_json);
    defer gpa.free(html);
    const html_path = try std.fs.path.join(gpa, &.{ output_dir, "profile.html" });
    defer gpa.free(html_path);
    try writeFile(gpa, html_path, html);
    recordWritten(html_path);
    try writeFolded(gpa, output_dir, profile_json);
}

/// Substitute the profile (and optional baseline) into the viewer template.
pub fn renderHtml(gpa: Allocator, profile_json: []const u8, baseline_json: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, template.len + profile_json.len + (if (baseline_json) |b| b.len else 0) + 1024);
    const p = std.mem.indexOf(u8, template, profile_marker) orelse return error.TemplateMarkerMissing;
    const b = std.mem.indexOf(u8, template, baseline_marker) orelse return error.TemplateMarkerMissing;
    std.debug.assert(p < b);
    try out.appendSlice(gpa, template[0..p]);
    try appendScriptSafe(gpa, &out, profile_json);
    try out.appendSlice(gpa, template[p + profile_marker.len .. b]);
    if (baseline_json) |bj| try appendScriptSafe(gpa, &out, bj) else try out.appendSlice(gpa, "null");
    try out.appendSlice(gpa, template[b + baseline_marker.len ..]);
    return out.toOwnedSlice(gpa);
}

/// JSON inside a <script> element must never contain `</script` or `<!--`.
/// `<` can only occur inside JSON strings, where `\u003c` means the same.
fn appendScriptSafe(gpa: Allocator, out: *std.ArrayList(u8), json: []const u8) !void {
    var start: usize = 0;
    for (json, 0..) |c, i| {
        if (c == '<') {
            try out.appendSlice(gpa, json[start..i]);
            try out.appendSlice(gpa, "\\u003c");
            start = i + 1;
        }
    }
    try out.appendSlice(gpa, json[start..]);
}

// ---------------------------------------------------------------- model

const Kind = enum(u8) {
    roc,
    platform,
    builtin,
    runtime,
    host,
    unknown,

    fn parse(s: []const u8) Kind {
        return std.meta.stringToEnum(Kind, s) orelse .unknown;
    }
};

const Function = struct { name: []const u8, module: []const u8, kind: Kind, line: u32 };

const Weight = struct { stack: u32, weight: f64 };

const Profile = struct {
    key: []const u8,
    unit: []const u8,
    total: f64,
    interval_ns: ?f64,
    weights: []Weight,
};

const Model = struct {
    value: std.json.Value,
    frame_fn: []u32,
    frame_line: []u32,
    frame_kind: []Kind,
    frame_name: [][]const u8,
    functions: []Function,
    stacks: [][]u32,
    profiles: []Profile,

    fn profile(self: *const Model, key: []const u8) ?*const Profile {
        for (self.profiles) |*p| if (std.mem.eql(u8, p.key, key)) return p;
        return null;
    }
};

fn field(v: std.json.Value, name: []const u8) ?std.json.Value {
    return switch (v) {
        .object => |o| o.get(name),
        else => null,
    };
}

fn number(v: ?std.json.Value) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn string(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| s,
        else => null,
    };
}

fn array(v: ?std.json.Value) []std.json.Value {
    const x = v orelse return &.{};
    return switch (x) {
        .array => |a| a.items,
        else => &.{},
    };
}

fn loadModel(arena: Allocator, json: []const u8) !Model {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    if (value != .object) return error.ProfileNotObject;
    const frames = array(field(value, "frames"));
    const frame_fn = try arena.alloc(u32, frames.len);
    const frame_line = try arena.alloc(u32, frames.len);
    const frame_kind = try arena.alloc(Kind, frames.len);
    const frame_name = try arena.alloc([]const u8, frames.len);
    var functions: std.ArrayList(Function) = .empty;
    var ids: std.StringHashMapUnmanaged(u32) = .empty;
    for (frames, 0..) |f, i| {
        var name = string(field(f, "name")) orelse "?";
        if (name.len == 0) name = "?";
        const module = string(field(f, "module")) orelse "";
        const kind = Kind.parse(string(field(f, "kind")) orelse "unknown");
        const line_f = number(field(f, "line")) orelse 0;
        const line: u32 = if (line_f > 0 and line_f < 4e9) @intFromFloat(line_f) else 0;
        const key = try std.fmt.allocPrint(arena, "{s}\x01{s}", .{ name, module });
        const gop = try ids.getOrPut(arena, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = @intCast(functions.items.len);
            try functions.append(arena, .{ .name = name, .module = module, .kind = kind, .line = line });
        }
        const fun = &functions.items[gop.value_ptr.*];
        if (line > 0 and (fun.line == 0 or line < fun.line)) fun.line = line;
        frame_fn[i] = gop.value_ptr.*;
        frame_line[i] = line;
        frame_kind[i] = kind;
        frame_name[i] = name;
    }
    const raw_stacks = array(field(value, "stacks"));
    const stacks = try arena.alloc([]u32, raw_stacks.len);
    for (raw_stacks, 0..) |s, i| {
        const items = array(s);
        var list = try arena.alloc(u32, items.len);
        var n: usize = 0;
        for (items) |item| {
            const x = number(item) orelse continue;
            if (x < 0 or x >= @as(f64, @floatFromInt(frames.len))) continue;
            list[n] = @intFromFloat(x);
            n += 1;
        }
        stacks[i] = list[0..n];
    }
    var profiles: std.ArrayList(Profile) = .empty;
    if (field(value, "profiles")) |ps| if (ps == .object) {
        var it = ps.object.iterator();
        while (it.next()) |entry| {
            const p = entry.value_ptr.*;
            var weights: std.ArrayList(Weight) = .empty;
            var sum: f64 = 0;
            for (array(field(p, "weights"))) |w| {
                const pair = array(w);
                if (pair.len < 2) continue;
                const si = number(pair[0]) orelse continue;
                const wt = number(pair[1]) orelse continue;
                if (si < 0 or si >= @as(f64, @floatFromInt(stacks.len)) or !(wt > 0)) continue;
                try weights.append(arena, .{ .stack = @intFromFloat(si), .weight = wt });
                sum += wt;
            }
            const total = number(field(p, "total")) orelse sum;
            try profiles.append(arena, .{
                .key = entry.key_ptr.*,
                .unit = string(field(p, "unit")) orelse "count",
                .total = if (total > 0) total else sum,
                .interval_ns = number(field(p, "interval_ns")),
                .weights = weights.items,
            });
        }
    };
    return .{
        .value = value,
        .frame_fn = frame_fn,
        .frame_line = frame_line,
        .frame_kind = frame_kind,
        .frame_name = frame_name,
        .functions = functions.items,
        .stacks = stacks,
        .profiles = profiles.items,
    };
}

// ---------------------------------------------------------------- folded

fn writeFolded(gpa: Allocator, output_dir: []const u8, profile_json: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try loadModel(arena, profile_json);
    for (model.profiles) |p| {
        if (p.weights.len == 0) continue;
        const bytes = try foldedText(arena, &model, &p);
        const name = if (std.mem.eql(u8, p.key, "cpu"))
            "profile.folded"
        else
            try std.fmt.allocPrint(arena, "profile.{s}.folded", .{sanitizeFileName(arena, p.key)});
        const path = try std.fs.path.join(arena, &.{ output_dir, name });
        try writeFile(arena, path, bytes);
        recordWritten(path);
    }
}

fn sanitizeFileName(arena: Allocator, key: []const u8) []const u8 {
    const out = arena.dupe(u8, key) catch return "profile";
    for (out) |*c| {
        if (!(std.ascii.isAlphanumeric(c.*) or c.* == '_' or c.* == '-')) c.* = '_';
    }
    return out;
}

/// Brendan Gregg folded stacks: `root;child;leaf weight`, one line per
/// distinct name path (frames that differ only by line are merged), in first
/// seen order. `;` and line breaks in names are replaced.
pub fn foldedText(arena: Allocator, model: *const Model, p: *const Profile) ![]u8 {
    var sums = try arena.alloc(f64, model.stacks.len);
    @memset(sums, 0);
    for (p.weights) |w| sums[w.stack] += w.weight;
    var paths: std.StringArrayHashMapUnmanaged(f64) = .empty;
    var line: std.ArrayList(u8) = .empty;
    for (model.stacks, 0..) |stack, i| {
        if (sums[i] <= 0 or stack.len == 0) continue;
        line.clearRetainingCapacity();
        for (stack, 0..) |fi, j| {
            if (j > 0) try line.append(arena, ';');
            for (model.frame_name[fi]) |c| try line.append(arena, switch (c) {
                ';' => ':',
                '\n', '\r', '\t' => ' ',
                else => c,
            });
        }
        const gop = try paths.getOrPut(arena, line.items);
        if (!gop.found_existing) {
            gop.key_ptr.* = try arena.dupe(u8, line.items);
            gop.value_ptr.* = 0;
        }
        gop.value_ptr.* += sums[i];
    }
    var out: std.ArrayList(u8) = .empty;
    for (paths.keys(), paths.values()) |path, w| {
        try out.appendSlice(arena, path);
        if (w == @floor(w) and w < 9.0e15) {
            try out.print(arena, " {d}\n", .{@as(u64, @intFromFloat(w))});
        } else {
            try out.print(arena, " {d:.3}\n", .{w});
        }
    }
    return out.items;
}

// ---------------------------------------------------------------- summary

const platform_modules = [_][]const u8{ "Fuzz", "Star", "Target", "Arbitrary", "Binary", "Blast", "Circuit", "Engine", "Model", "Solve", "Term", "solver", "main", "Builtin" };

fn isPlatformModule(m: []const u8) bool {
    for (platform_modules) |p| if (std.mem.eql(u8, p, m)) return true;
    return false;
}

const Style = struct {
    color: bool,
    fn s(self: Style, code: []const u8) []const u8 {
        return if (self.color) code else "";
    }
    fn bold(self: Style) []const u8 {
        return self.s("\x1b[1m");
    }
    fn dim(self: Style) []const u8 {
        return self.s("\x1b[2m");
    }
    fn warn(self: Style) []const u8 {
        return self.s("\x1b[33m");
    }
    fn bad(self: Style) []const u8 {
        return self.s("\x1b[31m");
    }
    fn app(self: Style) []const u8 {
        return self.s("\x1b[38;5;208m");
    }
    fn reset(self: Style) []const u8 {
        return self.s("\x1b[0m");
    }
};

const Out = struct {
    arena: Allocator,
    buf: std.ArrayList(u8) = .empty,
    fn print(self: *Out, comptime fmt: []const u8, args: anytype) void {
        self.buf.print(self.arena, fmt, args) catch {};
    }
    fn raw(self: *Out, bytes: []const u8) void {
        self.buf.appendSlice(self.arena, bytes) catch {};
    }
    fn pad(self: *Out, bytes: []const u8, width: usize) void {
        const w = displayWidth(bytes);
        if (w > width) {
            // keep the tail of long names (the readable part of `Mod.fn`)
            var cut: usize = 0;
            var dropped: usize = 0;
            while (cut < bytes.len and dropped < w - width + 1) : (cut += 1) {
                if (bytes[cut] & 0xC0 != 0x80) dropped += 1;
            }
            while (cut < bytes.len and bytes[cut] & 0xC0 == 0x80) cut += 1;
            self.raw("~");
            self.raw(bytes[cut..]);
            return;
        }
        self.raw(bytes);
        self.spaces(width - w);
    }
    fn padLeft(self: *Out, bytes: []const u8, width: usize) void {
        const w = displayWidth(bytes);
        if (w < width) self.spaces(width - w);
        self.raw(bytes);
    }
    fn spaces(self: *Out, n: usize) void {
        for (0..n) |_| self.raw(" ");
    }
};

fn displayWidth(bytes: []const u8) usize {
    var n: usize = 0;
    for (bytes) |c| {
        if (c & 0xC0 != 0x80) n += 1;
    }
    return n;
}

fn fmtCount(buf: []u8, v: f64) []const u8 {
    const a = @abs(v);
    if (a >= 1e9) return std.fmt.bufPrint(buf, "{d:.2}G", .{v / 1e9}) catch "?";
    if (a >= 1e6) return std.fmt.bufPrint(buf, "{d:.2}M", .{v / 1e6}) catch "?";
    if (a != @floor(a) and a < 100) return std.fmt.bufPrint(buf, "{d:.1}", .{v}) catch "?";
    // thousands separators
    const n: u64 = @intFromFloat(@round(a));
    var digits: [32]u8 = undefined;
    const d = std.fmt.bufPrint(&digits, "{d}", .{n}) catch return "?";
    var i: usize = 0;
    if (v < 0) {
        buf[0] = '-';
        i = 1;
    }
    for (d, 0..) |c, j| {
        if (j > 0 and (d.len - j) % 3 == 0) {
            buf[i] = ',';
            i += 1;
        }
        buf[i] = c;
        i += 1;
    }
    return buf[0..i];
}

fn fmtBytes(buf: []u8, v: f64) []const u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };
    var a = @abs(v);
    var u: usize = 0;
    while (a >= 1024 and u < units.len - 1) : (u += 1) a /= 1024;
    if (u == 0) return std.fmt.bufPrint(buf, "{d} B", .{@as(u64, @intFromFloat(@round(a)))}) catch "?";
    if (a >= 100) return std.fmt.bufPrint(buf, "{d:.0} {s}", .{ a, units[u] }) catch "?";
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ a, units[u] }) catch "?";
}

fn fmtNs(buf: []u8, v: f64) []const u8 {
    if (v < 1e3) return std.fmt.bufPrint(buf, "{d:.0} ns", .{v}) catch "?";
    if (v < 1e6) return std.fmt.bufPrint(buf, "{d:.1} us", .{v / 1e3}) catch "?";
    if (v < 1e9) return std.fmt.bufPrint(buf, "{d:.1} ms", .{v / 1e6}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.2} s", .{v / 1e9}) catch "?";
}

fn fmtField(buf: []u8, name: []const u8, v: f64) []const u8 {
    if (std.mem.eql(u8, name, "ns") or std.mem.endsWith(u8, name, "_ns")) return fmtNs(buf, v);
    if (std.mem.indexOf(u8, name, "bytes") != null or std.mem.eql(u8, name, "size")) return fmtBytes(buf, v);
    return fmtCount(buf, v);
}

fn fmtWeight(buf: []u8, p: *const Profile, v: f64) []const u8 {
    if (std.mem.eql(u8, p.unit, "bytes")) return fmtBytes(buf, v);
    return fmtCount(buf, v);
}

fn fmtPct(buf: []u8, v: f64, of: f64) []const u8 {
    if (!(of > 0)) return "-";
    const p = 100 * v / of;
    if (p >= 10) return std.fmt.bufPrint(buf, "{d:.1}%", .{p}) catch "?";
    if (p >= 0.1) return std.fmt.bufPrint(buf, "{d:.2}%", .{p}) catch "?";
    if (p > 0) return "<0.1%";
    return "0%";
}

fn loc(buf: []u8, module: []const u8, line: u32) []const u8 {
    if (module.len == 0) return "";
    if (line == 0) return module;
    return std.fmt.bufPrint(buf, "{s}:{d}", .{ module, line }) catch module;
}

fn kindLabel(k: Kind) []const u8 {
    return switch (k) {
        .roc => "app",
        .platform => "platform",
        .builtin => "builtin",
        .runtime => "runtime",
        .host => "host",
        .unknown => "unknown",
    };
}

pub fn shapeOf(k: f64) []const u8 {
    if (k < 0.25) return "constant";
    if (k < 0.8) return "sub-linear";
    if (k < 1.2) return "linear";
    if (k < 1.65) return "super-linear (n log n?)";
    if (k < 2.4) return "quadratic";
    if (k < 3.4) return "cubic";
    return "worse than cubic";
}

const FnStats = struct { self: []f64, total: []f64, app_self: []f64, sum: f64 };

fn functionStats(arena: Allocator, model: *const Model, p: *const Profile) !FnStats {
    const n = model.functions.len;
    const self = try arena.alloc(f64, n);
    const total = try arena.alloc(f64, n);
    const app_self = try arena.alloc(f64, n);
    const stamp = try arena.alloc(u32, n);
    @memset(self, 0);
    @memset(total, 0);
    @memset(app_self, 0);
    @memset(stamp, std.math.maxInt(u32));
    var sum: f64 = 0;
    for (p.weights, 0..) |w, i| {
        const st = model.stacks[w.stack];
        if (st.len == 0) continue;
        sum += w.weight;
        self[model.frame_fn[st[st.len - 1]]] += w.weight;
        for (st) |fi| {
            const f = model.frame_fn[fi];
            if (stamp[f] != i) {
                stamp[f] = @intCast(i);
                total[f] += w.weight;
            }
        }
        var j = st.len;
        while (j > 0) {
            j -= 1;
            if (model.frame_kind[st[j]] == .roc) {
                app_self[model.frame_fn[st[j]]] += w.weight;
                break;
            }
        }
    }
    return .{ .self = self, .total = total, .app_self = app_self, .sum = sum };
}

fn topIndices(arena: Allocator, values: []const f64, filter: ?[]const bool, limit: usize) ![]u32 {
    var list: std.ArrayList(u32) = .empty;
    for (values, 0..) |v, i| {
        if (v <= 0) continue;
        if (filter) |f| if (!f[i]) continue;
        try list.append(arena, @intCast(i));
    }
    const Ctx = struct {
        v: []const f64,
        fn less(c: @This(), a: u32, b: u32) bool {
            return c.v[a] > c.v[b];
        }
    };
    std.mem.sortUnstable(u32, list.items, Ctx{ .v = values }, Ctx.less);
    return list.items[0..@min(limit, list.items.len)];
}

/// Print a plain-text summary of the profile to stdout. Colour is used only
/// when stdout is a terminal and NO_COLOR is unset. Never fails: a profile
/// that cannot be read prints one line saying so.
pub fn printSummary(profile_json: []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const style = Style{ .color = std.c.isatty(1) != 0 and std.c.getenv("NO_COLOR") == null };
    var out = Out{ .arena = arena };
    summarize(arena, &out, style, profile_json) catch |err| {
        out.print("roc-star: could not summarise the profile ({s})\n", .{@errorName(err)});
    };
    writeFd(1, out.buf.items);
}

fn summarize(arena: Allocator, out: *Out, st: Style, json: []const u8) !void {
    const model = try loadModel(arena, json);
    const v = model.value;
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    var b3: [64]u8 = undefined;
    var lb: [256]u8 = undefined;

    out.print("{s}roc-star profile{s}  {s}\n", .{ st.bold(), st.reset(), string(field(v, "target")) orelse "(unnamed target)" });
    if (field(v, "workload")) |w| {
        out.raw("  workload  ");
        if (number(field(w, "inputs"))) |x| out.print("{s} inputs ", .{fmtCount(&b1, x)});
        if (number(field(w, "iterations"))) |x| out.print("x {s} iterations ", .{fmtCount(&b1, x)});
        if (number(field(w, "runs"))) |x| out.print("= {s} runs ", .{fmtCount(&b1, x)});
        if (number(field(w, "wall_ns"))) |x| out.print("in {s} ", .{fmtNs(&b1, x)});
        if (string(field(w, "source"))) |s| out.print("from {s}", .{s});
        out.raw("\n");
    }
    if (field(v, "debug_info")) |d| if (d == .bool and !d.bool) {
        out.print("  {s}warning{s}   no debug info: Roc functions show as addresses. Rebuild with `roc build --fuzz --debug` for function names.\n", .{ st.warn(), st.reset() });
    };

    // ---- CPU
    if (model.profile("cpu")) |cpu| if (cpu.weights.len > 0) {
        const fs = try functionStats(arena, &model, cpu);
        out.print("\n{s}CPU{s}  {s} samples", .{ st.bold(), st.reset(), fmtCount(&b1, cpu.total) });
        if (cpu.interval_ns) |iv| out.print(" ({s} at {s} intervals)", .{ fmtNs(&b2, cpu.total * iv), fmtNs(&b3, iv) });
        out.raw("\n");
        const is_app = try arena.alloc(bool, model.functions.len);
        for (model.functions, 0..) |f, i| is_app[i] = f.kind == .roc;
        const app_top = try topIndices(arena, fs.total, is_app, 10);
        const name_w: usize = 34;
        const loc_w: usize = 22;
        if (app_top.len > 0) {
            out.print("  {s}Your code by total time{s}\n", .{ st.dim(), st.reset() });
            out.print("  {s}", .{st.dim()});
            out.pad("function", name_w);
            out.raw("  ");
            out.pad("location", loc_w);
            out.padLeft("total", 8);
            out.padLeft("self+libs", 11);
            out.padLeft("self", 8);
            out.print("{s}\n", .{st.reset()});
            for (app_top) |i| {
                const f = model.functions[i];
                out.print("  {s}", .{st.app()});
                out.pad(f.name, name_w);
                out.print("{s}  ", .{st.reset()});
                out.pad(loc(&lb, f.module, f.line), loc_w);
                out.padLeft(fmtPct(&b1, fs.total[i], fs.sum), 8);
                out.padLeft(fmtPct(&b2, fs.app_self[i], fs.sum), 11);
                out.padLeft(fmtPct(&b3, fs.self[i], fs.sum), 8);
                out.raw("\n");
            }
        } else {
            const no_debug = if (field(v, "debug_info")) |d| d == .bool and !d.bool else false;
            out.print("  {s}{s}{s}\n", .{ st.dim(), if (no_debug) "your functions cannot be told apart without debug info" else "no samples landed in your code", st.reset() });
        }
        const self_top = try topIndices(arena, fs.self, null, 10);
        out.print("  {s}Hottest functions by self time (all code){s}\n", .{ st.dim(), st.reset() });
        for (self_top) |i| {
            const f = model.functions[i];
            out.raw("  ");
            if (f.kind == .roc) out.raw(st.app());
            out.pad(f.name, name_w);
            out.raw(st.reset());
            out.raw("  ");
            out.pad(if (f.module.len > 0) loc(&lb, f.module, f.line) else kindLabel(f.kind), loc_w);
            out.padLeft(fmtPct(&b1, fs.self[i], fs.sum), 8);
            out.padLeft(fmtCount(&b2, fs.self[i]), 11);
            out.raw("\n");
        }
    };

    // ---- allocation sites
    const alloc_count = model.profile("allocs");
    const alloc_bytes = model.profile("alloc_bytes");
    if ((alloc_count != null and alloc_count.?.weights.len > 0) or (alloc_bytes != null and alloc_bytes.?.weights.len > 0)) {
        out.print("\n{s}Allocations{s}", .{ st.bold(), st.reset() });
        if (alloc_count) |p| out.print("  {s} allocations", .{fmtCount(&b1, p.total)});
        if (alloc_bytes) |p| out.print(", {s}", .{fmtBytes(&b1, p.total)});
        out.raw("\n");
        out.print("  {s}site = innermost line of your code on the allocating stack{s}\n", .{ st.dim(), st.reset() });
        inline for (.{ .{ "allocs", "by count" }, .{ "alloc_bytes", "by bytes" } }) |pair| {
            if (model.profile(pair[0])) |p| if (p.weights.len > 0) try printSites(arena, out, st, &model, p, pair[1]);
        }
    }

    // ---- inputs
    const inputs = array(field(v, "inputs"));
    if (inputs.len > 0) {
        const metric: []const u8 = blk: {
            for (inputs) |r| if (number(field(r, "ns")) != null) break :blk "ns";
            break :blk "allocs";
        };
        const idx = try arena.alloc(u32, inputs.len);
        const vals = try arena.alloc(f64, inputs.len);
        for (inputs, 0..) |r, i| {
            idx[i] = @intCast(i);
            vals[i] = number(field(r, metric)) orelse -1;
        }
        const top = try topIndices(arena, vals, null, 5);
        out.print("\n{s}Slowest {d} of {d} inputs{s} by {s}\n", .{ st.bold(), top.len, inputs.len, st.reset(), metric });
        for (top, 0..) |i, rank| {
            const r = inputs[i];
            out.print("  {d}  ", .{rank + 1});
            out.padLeft(fmtField(&b1, metric, vals[i]), 10);
            out.padLeft(if (number(field(r, "size"))) |s| fmtBytes(&b2, s) else "", 11);
            out.padLeft(if (number(field(r, "allocs"))) |a| fmtCount(&b3, a) else "", 10);
            out.raw(if (number(field(r, "allocs")) != null) " allocs  " else "  ");
            out.raw(string(field(r, "name")) orelse "?");
            out.raw("\n");
        }
    }

    // ---- scaling
    const scaling = array(field(v, "scaling"));
    if (scaling.len > 0) {
        out.print("\n{s}Scaling with input size{s}  {s}cost ~ size^k, log-log fit{s}\n", .{ st.bold(), st.reset(), st.dim(), st.reset() });
        for (scaling) |s| {
            const k = number(field(s, "exponent")) orelse continue;
            const metric = string(field(s, "metric")) orelse "?";
            const r2 = number(field(s, "r2"));
            out.raw("  ");
            out.pad(metric, 20);
            const kb = std.fmt.bufPrint(&b1, "n^{d:.2}", .{k}) catch "?";
            out.padLeft(kb, 7);
            if (r2) |r| out.print("  (r\u{b2} {d:.2})  ", .{r}) else out.raw("            ");
            if (r2 != null and r2.? < 0.3) {
                out.print("{s}too noisy to call{s}\n", .{ st.dim(), st.reset() });
            } else {
                const concern = k >= 1.65 and (r2 == null or r2.? >= 0.5);
                if (concern) out.raw(st.bad());
                if (r2 != null and r2.? < 0.7) out.raw("roughly ") else out.raw("looks ");
                out.raw(shapeOf(k));
                if (concern) out.print("{s}  <- check", .{st.reset()});
                out.raw("\n");
            }
        }
    }

    // ---- coverage
    if (field(v, "coverage")) |cov| {
        out.print("\n{s}Coverage{s} ", .{ st.bold(), st.reset() });
        if (number(field(cov, "edges_total"))) |t| {
            const hit = number(field(cov, "edges_hit")) orelse 0;
            out.print(" edges {s}/{s} ({s})", .{ fmtCount(&b1, hit), fmtCount(&b2, t), fmtPct(&b3, hit, t) });
        }
        var lines_total: usize = 0;
        var lines_hit: usize = 0;
        for (array(field(cov, "lines"))) |l| {
            lines_total += 1;
            if ((number(field(l, "hits")) orelse 0) > 0) lines_hit += 1;
        }
        if (lines_total > 0) out.print(" · lines {d}/{d}", .{ lines_hit, lines_total });
        const fns = array(field(cov, "functions"));
        var reached: usize = 0;
        var never: std.ArrayList([]const u8) = .empty;
        for (fns) |f| {
            if ((number(field(f, "edges_hit")) orelse 0) > 0) {
                reached += 1;
            } else if (!isPlatformModule(string(field(f, "module")) orelse "")) {
                try never.append(arena, string(field(f, "name")) orelse "?");
            }
        }
        if (fns.len > 0) out.print(" · functions {d}/{d} reached", .{ reached, fns.len });
        out.raw("\n");
        if (never.items.len > 0) {
            out.print("  {s}never reached:{s} ", .{ st.bad(), st.reset() });
            for (never.items[0..@min(8, never.items.len)], 0..) |n, i| {
                if (i > 0) out.raw(", ");
                out.raw(n);
            }
            if (never.items.len > 8) out.print(", +{d} more", .{never.items.len - 8});
            out.raw("\n");
        }
    }

    const notes = array(field(v, "notes"));
    if (notes.len > 0) {
        out.print("\n{s}Notes{s}\n", .{ st.bold(), st.reset() });
        for (notes) |n| if (string(n)) |s| out.print("  {s}\n", .{s});
    }

    if (written_count > 0) {
        const first = written_storage[0][0..written_len[0]];
        out.print("\n{s}Report{s}  {s}  {s}open in a browser{s}\n", .{ st.bold(), st.reset(), first, st.dim(), st.reset() });
        if (written_count > 1) {
            const dir = std.fs.path.dirname(first) orelse ".";
            out.print("  {s}folded stacks for flamegraph.pl / inferno / speedscope:{s} {s}/", .{ st.dim(), st.reset(), dir });
            for (1..written_count) |i| {
                const path = written_storage[i][0..written_len[i]];
                if (i > 1) out.raw(", ");
                out.raw(std.fs.path.basename(path));
            }
            out.raw("\n");
        }
    }
}

// ---------------------------------------------------------------- agent

pub const AgentInfo = struct {
    /// The executable as the user named it.
    executable: []const u8,
    /// The arguments after `profile`, to repeat.
    arguments: []const []const u8,
    /// The selected property, which the re-run must select again.
    target: []const u8 = "",
    json_path: []const u8,
};

/// Where a profile's sample of a function lands most often: the line of
/// its innermost frame, weighted.
fn hotLines(arena: Allocator, model: *const Model, p: *const Profile) ![]u32 {
    const n = model.functions.len;
    const best = try arena.alloc(u32, n);
    @memset(best, 0);
    var weights: std.AutoHashMapUnmanaged(u64, f64) = .empty;
    const top = try arena.alloc(f64, n);
    @memset(top, 0);
    for (p.weights) |w| {
        const st = model.stacks[w.stack];
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        var j = st.len;
        while (j > 0) {
            j -= 1;
            const f = model.frame_fn[st[j]];
            if ((try seen.getOrPut(arena, f)).found_existing) continue;
            const line = model.frame_line[st[j]];
            if (line == 0) continue;
            const key = (@as(u64, f) << 32) | line;
            const e = try weights.getOrPut(arena, key);
            if (!e.found_existing) e.value_ptr.* = 0;
            e.value_ptr.* += w.weight;
            if (e.value_ptr.* > top[f]) {
                top[f] = e.value_ptr.*;
                best[f] = line;
            }
        }
    }
    return best;
}

const AgentSources = struct {
    texts: ?std.json.Value,
    paths: ?std.json.Value,

    fn text(self: AgentSources, module: []const u8) ?[]const u8 {
        return string(field(self.texts orelse return null, module));
    }

    fn location(self: AgentSources, arena: Allocator, module: []const u8, line: u32) []const u8 {
        const path = string(field(self.paths orelse .null, module)) orelse module;
        if (path.len == 0) return "?";
        if (line == 0) return path;
        return std.fmt.allocPrint(arena, "{s}:{d}", .{ path, line }) catch path;
    }
};

fn agentExcerpt(arena: Allocator, out: *Out, sources: AgentSources, module: []const u8, line: u32) void {
    const text = sources.text(module) orelse return;
    var doc = agent.Doc.init(arena);
    agent.excerpt(&doc, text, line, line);
    out.raw(doc.buf.items);
}

/// A function's name for the agent: a closure by where it is.
fn agentName(arena: Allocator, sources: AgentSources, f: Function) []const u8 {
    if (std.mem.indexOfScalar(u8, f.name, '#') != null and std.mem.indexOfScalar(u8, f.name, ':') != null) {
        const text = sources.text(f.module) orelse return "a closure";
        const def = agent.enclosingDefinition(text, f.line) orelse return "a closure";
        if (agent.closureField(agent.sourceLine(text, f.line) orelse "")) |name| return std.fmt.allocPrint(arena, "the `{s}` closure in {s}", .{ name, def }) catch def;
        return std.fmt.allocPrint(arena, "the closure in {s}", .{def}) catch def;
    }
    return if (std.mem.startsWith(u8, f.name, "Builtin.")) f.name["Builtin.".len..] else f.name;
}

/// The agent report of a profile (see agent.zig): never fails; a profile
/// that cannot be read prints a report saying so.
pub fn printAgentSummary(profile_json: []const u8, info: AgentInfo) void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out = Out{ .arena = arena };
    agentSummary(arena, &out, profile_json, info) catch |err| {
        out.print("\nroc-star: could not summarise the profile ({s}); the JSON is at {s}\n", .{ @errorName(err), info.json_path });
    };
    writeFd(1, out.buf.items);
}

fn agentSummary(arena: Allocator, out: *Out, json: []const u8, info: AgentInfo) !void {
    const model = try loadModel(arena, json);
    const v = model.value;
    const sources: AgentSources = .{ .texts = field(v, "sources"), .paths = field(v, "source_paths") };
    const instrumented = if (field(v, "instrumented")) |x| x == .bool and x.bool else false;
    const debug_info = if (field(v, "debug_info")) |x| x == .bool and x.bool else false;
    const target = string(field(v, "target")) orelse "(unnamed target)";
    const workload = field(v, "workload") orelse .null;
    const n_inputs = number(field(workload, "inputs")) orelse 0;
    var limits: std.ArrayList([]const u8) = .empty;

    // The CPU profile to read: without the instrumentation's own samples
    // when the build has it.
    const cpu = if (instrumented) (model.profile("cpu_uninstrumented") orelse model.profile("cpu")) else model.profile("cpu");
    var top_app: []u32 = &.{};
    var fs: ?FnStats = null;
    var lines: []u32 = &.{};
    if (cpu) |p| if (p.weights.len > 0) {
        fs = try functionStats(arena, &model, p);
        lines = try hotLines(arena, &model, p);
        const is_app = try arena.alloc(bool, model.functions.len);
        for (model.functions, 0..) |f, i| is_app[i] = f.kind == .roc;
        top_app = try topIndices(arena, fs.?.total, is_app, 6);
    };

    out.print("# roc-star profile: {s}\n", .{target});
    out.print("verdict: profiled {d:.0} inputs from {s}", .{ n_inputs, string(field(workload, "source")) orelse "examples" });
    if (top_app.len > 0) {
        const f = model.functions[top_app[0]];
        out.print("; hottest of your functions: {s} at {s}, {d:.1}% of CPU samples (inclusive)", .{ agentName(arena, sources, f), sources.location(arena, f.module, lines[top_app[0]]), 100 * fs.?.total[top_app[0]] / fs.?.sum });
    } else if (cpu != null) out.raw("; no CPU sample landed in your code");
    out.raw("\n");
    out.print("build: {s}; debug info: {s}; CPU samples: {d:.0}\n", .{ if (instrumented) "instrumented (--fuzz)" else "plain (no --fuzz)", if (debug_info) "yes" else "no", if (cpu) |p| p.total else 0 });

    out.raw("\n## Findings\n");
    var number_: usize = 0;
    if (top_app.len > 0) {
        number_ += 1;
        out.print("### {d}. CPU: your functions by inclusive share of samples{s}\n", .{ number_, if (instrumented) " (instrumentation samples removed)" else "" });
        for (top_app, 0..) |i, rank| {
            const f = model.functions[i];
            out.print("- {s} at {s}: total {s}, self {s}\n", .{ agentName(arena, sources, f), sources.location(arena, f.module, lines[i]), fmtPct(try arena.alloc(u8, 16), fs.?.total[i], fs.?.sum), fmtPct(try arena.alloc(u8, 16), fs.?.self[i], fs.?.sum) });
            if (rank < 3) agentExcerpt(arena, out, sources, f.module, lines[i]);
        }
        const self_top = try topIndices(arena, fs.?.self, null, 6);
        out.raw("- hottest leaves (all code, self time):");
        var listed: usize = 0;
        for (self_top) |i| {
            const name = model.functions[i].name;
            if (listed == 4 or std.mem.startsWith(u8, name, "<unnamed")) continue;
            out.print("{s} {s} {s}", .{ if (listed == 0) "" else ",", if (std.mem.startsWith(u8, name, "Builtin.")) name["Builtin.".len..] else name, fmtPct(try arena.alloc(u8, 16), fs.?.self[i], fs.?.sum) });
            listed += 1;
        }
        out.raw("\n");
    }
    if (model.profile("alloc_bytes")) |p| if (p.weights.len > 0) {
        number_ += 1;
        // Site: the innermost frame of your code on the allocating stack.
        var sites: std.AutoArrayHashMapUnmanaged(u64, f64) = .empty;
        var sum: f64 = 0;
        for (p.weights) |w| {
            const s = model.stacks[w.stack];
            if (s.len == 0) continue;
            sum += w.weight;
            var pick: usize = s[s.len - 1];
            var j = s.len;
            while (j > 0) {
                j -= 1;
                if (model.frame_kind[s[j]] == .roc) {
                    pick = s[j];
                    break;
                }
            }
            const key = (@as(u64, model.frame_fn[pick]) << 32) | model.frame_line[pick];
            const e = try sites.getOrPut(arena, key);
            if (!e.found_existing) e.value_ptr.* = 0;
            e.value_ptr.* += w.weight;
        }
        const allocs_total = if (model.profile("allocs")) |a| a.total else 0;
        out.print("### {d}. Allocations: {s} requested in {d:.0} allocations; sites by bytes\n", .{ number_, fmtBytes(try arena.alloc(u8, 32), p.total), allocs_total });
        const top = try topIndices(arena, sites.values(), null, 5);
        for (top, 0..) |i, rank| {
            if (sites.values()[i] < 0.01 * sum) continue;
            const key = sites.keys()[i];
            const f = model.functions[@intCast(key >> 32)];
            const line: u32 = @truncate(key);
            out.print("- {s} at {s}: {s} ({s})\n", .{ agentName(arena, sources, f), if (f.module.len > 0) sources.location(arena, f.module, line) else kindLabel(f.kind), fmtPct(try arena.alloc(u8, 16), sites.values()[i], sum), fmtBytes(try arena.alloc(u8, 32), sites.values()[i]) });
            if (rank < 3 and f.kind == .roc) agentExcerpt(arena, out, sources, f.module, line);
        }
    };
    const inputs = array(field(v, "inputs"));
    const has_instructions = inputs.len > 0 and number(field(inputs[0], "instructions")) != null;
    const cost_metric = if (has_instructions) "instructions" else "ns";
    const scaling = array(field(v, "scaling"));
    var concerning: usize = 0;
    for (scaling) |s| {
        const k = number(field(s, "exponent")) orelse continue;
        const r2 = number(field(s, "r2")) orelse 0;
        if (k < 1.3 or r2 < 0.5 or std.mem.eql(u8, string(field(s, "metric")) orelse "", "cycles")) continue;
        if (concerning == 0) {
            number_ += 1;
            out.print("### {d}. Scaling with input size: faster than linear (log-log fit over the inputs)\n", .{number_});
        }
        concerning += 1;
        out.print("- {s} grows as size^{d:.2} (r2 {d:.2}, {s})\n", .{ string(field(s, "metric")) orelse "?", k, r2, shapeOf(k) });
    }
    if (concerning > 0) out.print("- find the worst input of each size: `{s} explore --maximize={s} --agent`\n", .{ agent.shellWord(arena, info.executable), cost_metric });
    if (field(v, "coverage")) |cov| {
        var never: std.ArrayList([]const u8) = .empty;
        for (array(field(cov, "functions"))) |f| {
            if ((number(field(f, "edges_hit")) orelse 0) > 0) continue;
            const module = string(field(f, "module")) orelse "";
            if (isPlatformModule(module) or module.len == 0) continue;
            try never.append(arena, string(field(f, "name")) orelse "?");
        }
        if (never.items.len > 0) {
            number_ += 1;
            out.print("### {d}. Coverage: {d} of your functions never ran on these inputs\n- ", .{ number_, never.items.len });
            for (never.items[0..@min(12, never.items.len)], 0..) |n, i| out.print("{s}{s}", .{ if (i == 0) "" else ", ", n });
            if (never.items.len > 12) out.print(", and {d} more", .{never.items.len - 12});
            out.raw("\n");
        }
    }
    if (inputs.len > 1) {
        const vals = try arena.alloc(f64, inputs.len);
        for (inputs, 0..) |r, i| vals[i] = number(field(r, cost_metric)) orelse -1;
        const top = try topIndices(arena, vals, null, 3);
        number_ += 1;
        out.print("### {d}. Costliest inputs by {s} (of {d})\n", .{ number_, cost_metric, inputs.len });
        for (top) |i| {
            const r = inputs[i];
            out.print("- {s}: {s} {s}, {s}, {s} allocations\n", .{ string(field(r, "name")) orelse "?", fmtField(try arena.alloc(u8, 32), cost_metric, vals[i]), cost_metric, fmtBytes(try arena.alloc(u8, 32), number(field(r, "size")) orelse 0), fmtCount(try arena.alloc(u8, 32), number(field(r, "allocs")) orelse 0) });
        }
    }
    if (number_ == 0) out.raw("none\n");

    if (instrumented) try limits.append(arena, "build: instrumented (--fuzz): coverage hooks inflate CPU time several-fold and shift shares; rebuild with `roc build --debug` for CPU numbers, keep --fuzz for coverage");
    if (!debug_info) try limits.append(arena, "no debug info: functions show as addresses; rebuild with --debug");
    if (inputs.len > 0 and !has_instructions) try limits.append(arena, "hardware counters are unavailable");
    if (cpu) |p| if (p.total < 200) try limits.append(arena, try std.fmt.allocPrint(arena, "only {d:.0} CPU samples: shares are rough; raise --time", .{p.total}));
    if (n_inputs < 5) try limits.append(arena, "fewer than 5 inputs: no scaling fit; pass a corpus directory");
    for (array(field(v, "notes"))) |n| if (string(n)) |s| {
        if (std.mem.indexOf(u8, s, "DOES NOT match") != null) try limits.append(arena, "allocations: the profile's totals do not match the host counters (see notes in the JSON)");
    };
    if (field(v, "source_mismatches")) |m| if (m == .object) {
        var it = m.object.iterator();
        while (it.next()) |e| try limits.append(arena, try std.fmt.allocPrint(arena, "no excerpts from {s}: {s} has that name but not the code that was built (its lines do not match the debug info); pass --source-dir=DIR with the copy you built", .{ e.key_ptr.*, string(e.value_ptr.*) orelse "?" }));
    };
    if (field(v, "sources") == null and top_app.len > 0) try limits.append(arena, "no source found for your modules (searched 4 levels below the current and executable directories); pass --source-dir=DIR for excerpts");
    out.raw("\n## Limits\n");
    if (limits.items.len == 0) out.raw("none\n");
    for (limits.items) |l| out.print("- {s}\n", .{l});

    out.raw("\n## Next commands\n");
    var rerun: std.ArrayList(u8) = .empty;
    try rerun.print(arena, "{s}", .{agent.shellWord(arena, info.executable)});
    if (info.target.len > 0) try rerun.print(arena, " {s}", .{agent.targetWord(arena, info.target)});
    try rerun.appendSlice(arena, " profile");
    for (info.arguments) |a| try rerun.print(arena, " {s}", .{agent.shellWord(arena, a)});
    try rerun.appendSlice(arena, " --agent");
    var app: []const u8 = "APP.roc";
    if (sources.paths) |paths| if (paths == .object) {
        var it = paths.object.iterator();
        while (it.next()) |entry| {
            const text = sources.text(entry.key_ptr.*) orelse continue;
            if (std.mem.startsWith(u8, text, "app ")) app = string(entry.value_ptr.*) orelse app;
        }
    };
    // A fresh path: macOS can kill a process whose binary was replaced in
    // place while the old one is cached.
    const fresh = agent.freshPath(arena, info.executable);
    out.print("- rebuild after a change, to a fresh path: `roc build {s} {s} --output={s}`\n", .{ if (instrumented) "--fuzz --debug" else "--debug", agent.shellWord(arena, app), agent.shellWord(arena, fresh) });
    out.print("- re-run: `{s}` (with the new path after a rebuild)\n", .{rerun.items});
    out.print("- full report: `{s}` (format roc-star-profile/0; frames, stacks, per-input metrics, sources)\n", .{info.json_path});
}

fn printSites(arena: Allocator, out: *Out, st: Style, model: *const Model, p: *const Profile, title: []const u8) !void {
    var sites: std.AutoArrayHashMapUnmanaged(u64, f64) = .empty;
    var sum: f64 = 0;
    for (p.weights) |w| {
        const s = model.stacks[w.stack];
        if (s.len == 0) continue;
        sum += w.weight;
        var pick: usize = s[s.len - 1];
        var j = s.len;
        var found = false;
        while (j > 0) {
            j -= 1;
            if (model.frame_kind[s[j]] == .roc) {
                pick = s[j];
                found = true;
                break;
            }
        }
        if (!found) {
            j = s.len;
            while (j > 0) {
                j -= 1;
                if (model.functions[model.frame_fn[s[j]]].module.len > 0) {
                    pick = s[j];
                    break;
                }
            }
        }
        const key = (@as(u64, model.frame_fn[pick]) << 32) | model.frame_line[pick];
        const gop = try sites.getOrPut(arena, key);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += w.weight;
    }
    const values = sites.values();
    const top = try topIndices(arena, values, null, 8);
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    var lb: [256]u8 = undefined;
    out.print("  {s}top sites {s}{s}\n", .{ st.dim(), title, st.reset() });
    for (top) |i| {
        const key = sites.keys()[i];
        const f = model.functions[@intCast(key >> 32)];
        const line: u32 = @truncate(key);
        out.raw("  ");
        out.padLeft(fmtPct(&b1, values[i], sum), 7);
        out.padLeft(fmtWeight(&b2, p, values[i]), 11);
        out.raw("  ");
        if (f.kind == .roc) out.raw(st.app());
        out.pad(f.name, 34);
        out.raw(st.reset());
        out.raw("  ");
        out.raw(if (f.module.len > 0) loc(&lb, f.module, line) else kindLabel(f.kind));
        out.raw("\n");
    }
}

// ---------------------------------------------------------------- tests

test "renderHtml substitutes the profile and keeps script content inert" {
    const gpa = std.testing.allocator;
    const html = try renderHtml(gpa, "{\"target\":\"</script><!--x\"}", null);
    defer gpa.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, profile_marker) == null);
    try std.testing.expect(std.mem.indexOf(u8, html, baseline_marker) == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "\\u003c/script>\\u003c!--x") != null);
    const scripts = std.mem.count(u8, html, "</script>");
    try std.testing.expectEqual(std.mem.count(u8, template, "</script>"), scripts);
}

test "folded stacks join frame names root first and sum duplicates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json =
        \\{"schema":"roc-star-profile/0","frames":[{"name":"main","module":"main","line":1,"kind":"platform"},{"name":"a;b","module":"App","line":2,"kind":"roc"}],
        \\"stacks":[[0,1],[0],[0,1]],"profiles":{"cpu":{"unit":"samples","weights":[[0,3],[1,2],[0,4],[2,5]]}}}
    ;
    const model = try loadModel(arena, json);
    const text = try foldedText(arena, &model, model.profile("cpu").?);
    try std.testing.expectEqualStrings("main;a:b 12\nmain 2\n", text);
}

test "number formatting" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1.23M", fmtCount(&b, 1234567));
    try std.testing.expectEqualStrings("12,345", fmtCount(&b, 12345));
    try std.testing.expectEqualStrings("1.5 KiB", fmtBytes(&b, 1536));
    try std.testing.expectEqualStrings("quadratic", shapeOf(1.98));
}
