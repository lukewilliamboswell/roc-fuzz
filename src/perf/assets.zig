//! The report app is compiled from Roc to Wasm and embedded as gzip
//! assets for the local report server.
//!
//! Run report/build.sh --embed to refresh assets/ before rebuilding the host.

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
    .{ .path = "/file-service.mjs", .mime = "text/javascript; charset=utf-8", .gz = @embedFile("assets/file-service.mjs.gz") },
    .{ .path = "/handoffs.mjs", .mime = "text/javascript; charset=utf-8", .gz = @embedFile("assets/handoffs.mjs.gz") },
};

/// The asset for a request path ("/" is the page); only these are served.
pub fn find(path: []const u8) ?*const Asset {
    const p = if (std.mem.eql(u8, path, "/")) "/index.html" else path;
    for (&list) |*a| if (std.mem.eql(u8, a.path, p)) return a;
    return null;
}

test "only embedded paths are found" {
    try std.testing.expect(find("/") != null);
    try std.testing.expect(find("/app.wasm") != null);
    try std.testing.expect(find("/../src/main.zig") == null);
    try std.testing.expect(find("/index.html/") == null);
}
