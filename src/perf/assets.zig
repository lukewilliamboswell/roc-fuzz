//! The profile report app (report/, a roc-signals app compiled to wasm),
//! embedded gzip-compressed for `TARGET profile --serve` and for the saved
//! single-file report `profile.app.html`.
//!
//! `report/build.sh --embed` (report/dev/embed_assets.py) writes the files
//! under `assets/`. A platform build without the Roc nightly the app needs
//! uses the checked-in placeholders instead (`STAMP` starts "placeholder"):
//! the server then serves a page that says the app is not embedded, and no
//! saved app report is written.

const std = @import("std");

pub const Asset = struct {
    path: []const u8,
    mime: []const u8,
    /// gzip bytes, served with `Content-Encoding: gzip`.
    gz: []const u8,
};

pub const stamp: []const u8 = @embedFile("assets/STAMP");
pub const embedded = !std.mem.startsWith(u8, stamp, "placeholder");

pub const list = [_]Asset{
    .{ .path = "/index.html", .mime = "text/html; charset=utf-8", .gz = @embedFile("assets/index.html.gz") },
    .{ .path = "/app.wasm", .mime = "application/wasm", .gz = @embedFile("assets/app.wasm.gz") },
    .{ .path = "/runtime.mjs", .mime = "text/javascript; charset=utf-8", .gz = @embedFile("assets/runtime.mjs.gz") },
    .{ .path = "/startup.mjs", .mime = "text/javascript; charset=utf-8", .gz = @embedFile("assets/startup.mjs.gz") },
    .{ .path = "/environment.mjs", .mime = "text/javascript; charset=utf-8", .gz = @embedFile("assets/environment.mjs.gz") },
    .{ .path = "/worker.mjs", .mime = "text/javascript; charset=utf-8", .gz = @embedFile("assets/worker.mjs.gz") },
};

/// The saved report's page with `<!--roc-fuzz:FILE-->` markers.
const offline_shell: []const u8 = @embedFile("assets/offline.html");

/// The asset for a request path ("/" is the page); only these are served.
pub fn find(path: []const u8) ?*const Asset {
    const p = if (std.mem.eql(u8, path, "/")) "/index.html" else path;
    for (&list) |*a| if (std.mem.eql(u8, a.path, p)) return a;
    return null;
}

pub fn totalBytes() usize {
    var n: usize = offline_shell.len;
    for (list) |a| n += a.gz.len;
    return n;
}

const marker_open = "<!--roc-fuzz:";
const marker_close = "-->";

/// The single-file report: the shell with the embedded app as base64 and
/// the profile JSON inline. `<` in the JSON is written `\u003c` (it occurs
/// only inside strings), so nothing in it can close the script element.
pub fn offlinePage(arena: std.mem.Allocator, profile_json: []const u8) ![]u8 {
    if (!embedded or offline_shell.len == 0) return error.ReportAppNotEmbedded;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, totalBytes() * 4 / 3 + profile_json.len + 4096);
    var rest = offline_shell;
    while (std.mem.indexOf(u8, rest, marker_open)) |at| {
        try out.appendSlice(arena, rest[0..at]);
        const name_start = at + marker_open.len;
        const close = std.mem.indexOfPos(u8, rest, name_start, marker_close) orelse return error.BadShell;
        const name = rest[name_start..close];
        if (std.mem.eql(u8, name, "profile")) {
            try appendScriptSafeJson(arena, &out, profile_json);
        } else {
            var path_buf: [64]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "/{s}", .{name}) catch return error.BadShell;
            const asset = find(path) orelse return error.BadShell;
            const enc = std.base64.standard.Encoder;
            const start = out.items.len;
            try out.resize(arena, start + enc.calcSize(asset.gz.len));
            _ = enc.encode(out.items[start..], asset.gz);
        }
        rest = rest[close + marker_close.len ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

fn appendScriptSafeJson(arena: std.mem.Allocator, out: *std.ArrayList(u8), json: []const u8) !void {
    var rest = json;
    while (std.mem.indexOfScalar(u8, rest, '<')) |i| {
        try out.appendSlice(arena, rest[0..i]);
        try out.appendSlice(arena, "\\u003c");
        rest = rest[i + 1 ..];
    }
    try out.appendSlice(arena, rest);
}

test "script-safe JSON escapes every <" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var out: std.ArrayList(u8) = .empty;
    try appendScriptSafeJson(arena_state.allocator(), &out, "{\"a\":\"</script><x\"}");
    try std.testing.expectEqualStrings("{\"a\":\"\\u003c/script>\\u003cx\"}", out.items);
}

test "only embedded paths are found" {
    try std.testing.expect(find("/") != null);
    try std.testing.expect(find("/app.wasm") != null);
    try std.testing.expect(find("/../src/main.zig") == null);
    try std.testing.expect(find("/index.html/") == null);
}
