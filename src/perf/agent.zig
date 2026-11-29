//! Agent output: `--agent`, or `ROC_STAR_AGENT=1` in the environment, makes a
//! reporting command print one compact Markdown report on stdout for a coding
//! agent that will read it, change code and run the command again.
//!
//! The report replaces the command's console output (the summary lines,
//! progress and tables, on either stream); the files a command writes and its
//! exit code do not change. Its shape is fixed so an agent can rely on it:
//!
//!     # roc-star COMMAND: SUBJECT
//!     verdict: ...
//!     ## Findings      (most important first; each with location and evidence)
//!     ## Limits        (one line each: what the numbers cannot tell)
//!     ## Next commands (exact invocations, and where the JSON report is)
//!
//! Only the process that prints the report needs to know: the supervised
//! children of `check`, `explore` and the other quality commands write into
//! the campaign log, never to the console.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const flag = "--agent";
pub const env_name = "ROC_STAR_AGENT";

/// Set by `configure` before any command runs.
pub var enabled = false;

/// Whether an environment value switches agent output on: anything but
/// unset, empty, `0`, `false`, `no` or `off`.
pub fn envEnabled(value: ?[]const u8) bool {
    const v = value orelse return false;
    const off = [_][]const u8{ "", "0", "false", "no", "off" };
    for (off) |o| if (std.ascii.eqlIgnoreCase(v, o)) return false;
    return true;
}

/// Remove `--agent` from argv (except after `raw`, which passes native flags
/// through untouched) and read `ROC_STAR_AGENT`. Call before any other
/// argument handling.
pub fn configure(argc: *c_int, argv: *[*][*:0]u8) void {
    const count: usize = @intCast(argc.*);
    var output: usize = 1;
    var i: usize = 1;
    while (i < count) : (i += 1) {
        const arg = std.mem.span(argv.*[i]);
        if (output == 1 and std.mem.eql(u8, arg, "raw")) {
            while (i < count) : (i += 1) {
                argv.*[output] = argv.*[i];
                output += 1;
            }
            break;
        }
        if (std.mem.eql(u8, arg, flag)) {
            enabled = true;
            continue;
        }
        argv.*[output] = argv.*[i];
        output += 1;
    }
    argc.* = @intCast(output);
    if (std.c.getenv(env_name)) |value| {
        if (envEnabled(std.mem.span(value))) enabled = true;
    }
}

fn writeFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = std.c.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

/// A report under construction. Printing never fails: a report that runs out
/// of memory is cut short.
pub const Doc = struct {
    arena: Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn init(arena: Allocator) Doc {
        return .{ .arena = arena };
    }

    pub fn p(self: *Doc, comptime fmt: []const u8, args: anytype) void {
        self.buf.print(self.arena, fmt, args) catch {};
    }

    pub fn raw(self: *Doc, bytes: []const u8) void {
        self.buf.appendSlice(self.arena, bytes) catch {};
    }

    /// `## NAME` preceded by a blank line.
    pub fn section(self: *Doc, name: []const u8) void {
        self.p("\n## {s}\n", .{name});
    }

    /// A list item holding a command, in backticks.
    pub fn command(self: *Doc, label: []const u8, text: []const u8) void {
        self.p("- {s}: `{s}`\n", .{ label, text });
    }

    /// A multi-line text as an indented block, each line cut at `max_line`
    /// bytes and the whole at `max_lines` lines.
    pub fn block(self: *Doc, indent: []const u8, text: []const u8, max_lines: usize, max_line: usize) void {
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\r\n"), '\n');
        var n: usize = 0;
        while (it.next()) |line| {
            if (n == max_lines) {
                self.p("{s}... ({d} more lines)\n", .{ indent, std.mem.count(u8, it.rest(), "\n") + 2 });
                return;
            }
            self.raw(indent);
            self.raw(cut(line, max_line));
            if (line.len > max_line) self.p(" ... ({d} more bytes)", .{line.len - max_line});
            self.raw("\n");
            n += 1;
        }
    }

    pub fn emit(self: *Doc) void {
        writeFd(1, self.buf.items);
    }
};

/// The first `max` bytes of `text`, not splitting a UTF-8 sequence.
pub fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

fn plainShellWord(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_./=:,+-@%", c) != null)) return false;
    }
    return true;
}

/// `s` as one POSIX shell word.
pub fn shellWord(arena: Allocator, s: []const u8) []const u8 {
    if (plainShellWord(s)) return s;
    var out: std.ArrayList(u8) = .empty;
    out.append(arena, '\'') catch return s;
    for (s) |c| {
        if (c == '\'') out.appendSlice(arena, "'\\''") catch return s else out.append(arena, c) catch return s;
    }
    out.append(arena, '\'') catch return s;
    return out.items;
}

/// `exe` with a `-next` suffix (or `-next2` when `exe` already ends in
/// `-next`): where to build the next version so the running binary is not
/// replaced in place.
pub fn freshPath(arena: Allocator, exe: []const u8) []const u8 {
    if (std.mem.endsWith(u8, exe, "-next")) return std.fmt.allocPrint(arena, "{s}2", .{exe}) catch exe;
    return std.fmt.allocPrint(arena, "{s}-next", .{exe}) catch exe;
}

/// `--target=NAME` as one shell word, for a suite member.
pub fn targetWord(arena: Allocator, name: []const u8) []const u8 {
    const arg = std.fmt.allocPrint(arena, "--target={s}", .{name}) catch return "--target=?";
    return shellWord(arena, arg);
}

// ---------------------------------------------------------------------------
// Numbers with units

pub fn fmtBytes(arena: Allocator, v: f64) []const u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };
    var a = @abs(v);
    var u: usize = 0;
    while (a >= 1024 and u < units.len - 1) : (u += 1) a /= 1024;
    if (u == 0) return std.fmt.allocPrint(arena, "{d:.0} B", .{v}) catch "?";
    return std.fmt.allocPrint(arena, "{d:.1} {s}", .{ a, units[u] }) catch "?";
}

pub fn fmtDuration(arena: Allocator, ns: f64) []const u8 {
    if (ns >= 1e9) return std.fmt.allocPrint(arena, "{d:.2} s", .{ns / 1e9}) catch "?";
    if (ns >= 1e6) return std.fmt.allocPrint(arena, "{d:.2} ms", .{ns / 1e6}) catch "?";
    if (ns >= 1e3) return std.fmt.allocPrint(arena, "{d:.1} us", .{ns / 1e3}) catch "?";
    return std.fmt.allocPrint(arena, "{d:.0} ns", .{ns}) catch "?";
}

pub fn fmtCount(arena: Allocator, v: f64) []const u8 {
    const a = @abs(v);
    if (a >= 1e9) return std.fmt.allocPrint(arena, "{d:.2} G", .{v / 1e9}) catch "?";
    if (a >= 1e6) return std.fmt.allocPrint(arena, "{d:.2} M", .{v / 1e6}) catch "?";
    if (a >= 1e4) return std.fmt.allocPrint(arena, "{d:.1} k", .{v / 1e3}) catch "?";
    return std.fmt.allocPrint(arena, "{d:.0}", .{v}) catch "?";
}

// ---------------------------------------------------------------------------
// Source text

/// Line `line` (1-based) of `text`, without its line break.
pub fn sourceLine(text: []const u8, line: u32) ?[]const u8 {
    if (line == 0) return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 1;
    while (it.next()) |l| : (n += 1) {
        if (n == line) return std.mem.trimEnd(u8, l, "\r");
    }
    return null;
}

/// Print lines `first..last` of `text` as `    NN| text`, tabs as two spaces,
/// each cut at 160 bytes. At most 6 lines; a longer range keeps its first and
/// last lines.
pub fn excerpt(doc: *Doc, text: []const u8, first: u32, last: u32) void {
    if (first == 0 or last < first) return;
    var printed: u32 = 0;
    var n = first;
    while (n <= last) : (n += 1) {
        if (last - first >= 6 and n == first + 2) {
            doc.p("    ...\n", .{});
            n = last - 2;
            continue;
        }
        const l = sourceLine(text, n) orelse break;
        var expanded: std.ArrayList(u8) = .empty;
        for (cut(l, 160)) |c| {
            if (c == '\t') expanded.appendSlice(doc.arena, "  ") catch {} else expanded.append(doc.arena, c) catch {};
        }
        doc.p("    {d}| {s}\n", .{ n, expanded.items });
        printed += 1;
    }
}

fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '!';
}

/// The name a line defines at its start, `name =` or `name :` (a type
/// annotation), if any.
fn definedName(line: []const u8) ?[]const u8 {
    var end: usize = 0;
    while (end < line.len and isIdentByte(line[end])) end += 1;
    if (end == 0 or !std.ascii.isLower(line[0])) return null;
    const rest = std.mem.trimStart(u8, line[end..], " \t");
    if (rest.len == 0) return null;
    if (rest[0] == '=' and !(rest.len > 1 and rest[1] == '=')) return line[0..end];
    if (rest[0] == ':' and !(rest.len > 1 and rest[1] == ':')) return line[0..end];
    return null;
}

/// The top-level definition (a line starting in column one with `name =`)
/// that contains line `line`, if the text has one at or above it.
pub fn enclosingDefinition(text: []const u8, line: u32) ?[]const u8 {
    var best: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 1;
    while (it.next()) |l| : (n += 1) {
        if (n > line) break;
        if (l.len == 0 or l[0] == ' ' or l[0] == '\t' or l[0] == '#') continue;
        if (definedName(l)) |name| best = name;
    }
    return best;
}

/// The last line at or above `below` that defines `name` (`name = ...`).
pub fn definitionLine(text: []const u8, name: []const u8, below: u32) ?u32 {
    var best: ?u32 = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 1;
    while (it.next()) |raw_line| : (n += 1) {
        if (n > below) break;
        const l = std.mem.trimStart(u8, raw_line, " \t");
        if (!std.mem.startsWith(u8, l, name)) continue;
        const rest = std.mem.trimStart(u8, l[name.len..], " \t");
        if (rest.len > 0 and rest[0] == '=' and (rest.len == 1 or rest[1] != '=')) best = n;
    }
    return best;
}

test "definition line of an inlined function" {
    const text = "x = 1\n\nscan : U64 -> U64\nscan = |n|\n\tn + 1\n";
    try std.testing.expectEqual(@as(?u32, 4), definitionLine(text, "scan", 5));
    try std.testing.expectEqual(@as(?u32, null), definitionLine(text, "scan", 3));
}

/// The record field a closure on this line is the value of, as in
/// `run: |n| ...`, if any.
pub fn closureField(line_text: []const u8) ?[]const u8 {
    const bar = std.mem.indexOfScalar(u8, line_text, '|') orelse return null;
    const before = std.mem.trimEnd(u8, line_text[0..bar], " \t");
    if (before.len == 0 or before[before.len - 1] != ':') return null;
    const head = std.mem.trimEnd(u8, before[0 .. before.len - 1], " \t");
    var start = head.len;
    while (start > 0 and isIdentByte(head[start - 1])) start -= 1;
    if (start == head.len) return null;
    return head[start..];
}

/// Recursion as one entry: `a > b > c > a > b > c > a > b > c` becomes
/// `(a > b > c) x3`, for cycles of up to eight functions.
pub fn collapseCycles(arena: Allocator, path: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < path.len) {
        var best_len: usize = 0;
        var best_count: usize = 1;
        var len: usize = 1;
        while (len <= 8 and i + 2 * len <= path.len) : (len += 1) {
            var count: usize = 1;
            while (i + (count + 1) * len <= path.len and sameRun(path[i .. i + len], path[i + count * len .. i + (count + 1) * len])) count += 1;
            if (count >= 2 and count * len > best_count * @max(best_len, 1)) {
                best_len = len;
                best_count = count;
            }
        }
        if (best_len == 0) {
            try out.append(arena, path[i]);
            i += 1;
            continue;
        }
        const block = try std.mem.join(arena, " > ", path[i .. i + best_len]);
        try out.append(arena, if (best_len == 1) try std.fmt.allocPrint(arena, "{s} x{d}", .{ block, best_count }) else try std.fmt.allocPrint(arena, "({s}) x{d}", .{ block, best_count }));
        i += best_len * best_count;
    }
    return out.items;
}

fn sameRun(a: []const []const u8, b: []const []const u8) bool {
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// At most 12 entries: the first four and the last seven around a gap.
pub fn capPath(arena: Allocator, path: []const []const u8) ![]const []const u8 {
    if (path.len <= 12) return path;
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, path[0..4]);
    try out.append(arena, try std.fmt.allocPrint(arena, "... {d} more ...", .{path.len - 11}));
    try out.appendSlice(arena, path[path.len - 7 ..]);
    return out.items;
}

test "a recursive call path collapses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = [_][]const u8{ "parse", "expression", "primary", "collection", "expression", "primary", "collection", "expression", "primary", "collection", "leaf" };
    const out = try collapseCycles(a, &path);
    try std.testing.expectEqual(@as(usize, 3), out.len);
    try std.testing.expectEqualStrings("(expression > primary > collection) x3", out[1]);
    const long = try a.alloc([]const u8, 30);
    for (long, 0..) |*x, i| x.* = try std.fmt.allocPrint(a, "f{d}", .{i});
    try std.testing.expectEqual(@as(usize, 12), (try capPath(a, long)).len);
}

test "environment values" {
    try std.testing.expect(!envEnabled(null));
    try std.testing.expect(!envEnabled(""));
    try std.testing.expect(!envEnabled("0"));
    try std.testing.expect(!envEnabled("False"));
    try std.testing.expect(envEnabled("1"));
    try std.testing.expect(envEnabled("yes"));
}

test "shell words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("./queue-bench", shellWord(a, "./queue-bench"));
    try std.testing.expectEqualStrings("'fill then drain'", shellWord(a, "fill then drain"));
    try std.testing.expectEqualStrings("'it'\\''s'", shellWord(a, "it's"));
    try std.testing.expectEqualStrings("'--target=fill then drain'", targetWord(a, "fill then drain"));
}

test "definitions and closures in source" {
    const text = "app [target] {}\n\npush : Queue, U8 -> Queue\npush = |q, i| [i].concat(q)\n\ntarget = Star.suite([\n\tBench.workload({\n\t\trun: |n| fill(n),\n\t}),\n])\n";
    try std.testing.expectEqualStrings("push", enclosingDefinition(text, 4).?);
    try std.testing.expectEqualStrings("target", enclosingDefinition(text, 8).?);
    try std.testing.expectEqualStrings("run", closureField(sourceLine(text, 8).?).?);
    try std.testing.expect(closureField(sourceLine(text, 4).?) == null);
    try std.testing.expect(enclosingDefinition(text, 1) == null);
}
