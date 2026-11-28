//! `TARGET profile ... --serve [--port=N] [--no-open]`: after the normal
//! passes, serve the report app and answer its API from this process.
//!
//! A minimal single-threaded HTTP/1.1 server on 127.0.0.1. One `poll` loop
//! multiplexes the listener and up to `max_connections` clients; between
//! polls it runs a slice of a worst-case search when one is in progress, so
//! requests are answered within about `search_slice_ns` of arriving. Work a
//! request asks for (a re-profile) runs inside the request: the server does
//! not answer anything else meanwhile.
//!
//! Local-tool hardening: only `Host: 127.0.0.1:PORT` / `localhost:PORT` is
//! answered (DNS rebinding), a request with an `Origin` other than those is
//! refused for anything but GET/HEAD (cross-site POSTs), requests are
//! bounded (`max_head`, `max_body`) and time out, and only the embedded
//! assets and `/api/*` exist, so no path reaches the file system.
//!
//! API (JSON unless noted; every API answer has `Cache-Control: no-store`):
//!   GET  /api/info                    {live, target, instrumented, search_metrics, ...}
//!   GET  /api/profile                 the full profile (roc-star-profile/0)
//!   GET  /api/input?name=N            {name, size, accepted, show, hex, metrics, note}
//!   GET  /api/input/raw?name=N        the input's bytes (application/octet-stream)
//!   POST /api/profile {inputs?, all?, passes?, seconds?, interval_us?}
//!                                     a fresh profile of those inputs
//!   POST /api/search {metric, seconds?, max_size?}   start the (simple) search
//!   GET  /api/search?id=ID            its progress
//!   POST /api/search/stop {id}        stop it early

const std = @import("std");
const builtin = @import("builtin");
const quality = @import("../quality_runner.zig");
const profile_command = @import("profile_command.zig");
const model = @import("model.zig");
const assets = @import("assets.zig");
const serve_search = @import("serve_search.zig");

const print = profile_command.print;
const fail = profile_command.fail;
const nowNs = profile_command.nowNs;

pub const Config = struct {
    session: *profile_command.Session,
    options: *const profile_command.Options,
    workload: []const profile_command.Item,
    source: []const u8,
    full: profile_command.Result,
};

pub const preferred_port: u16 = 8270;
const port_attempts = 20;
const max_connections = 32;
const max_head = 16 * 1024;
const max_body = 256 * 1024;
const hex_cap = 4096;
/// A request must arrive completely within this long of its first byte.
const request_timeout_ns = 10 * std.time.ns_per_s;
/// An idle keep-alive connection is closed after this long.
const idle_timeout_ns = 60 * std.time.ns_per_s;
const search_slice_ns = 25 * std.time.ns_per_ms;
/// CPU budget of a re-profile when the request names none.
const default_reprofile_seconds = 1.5;
const max_reprofile_seconds = 30.0;
const max_search_seconds = 600.0;

// ---------------------------------------------------------------------------
// State

const Entry = struct {
    name: []const u8,
    bytes: []const u8,
    row: ?model.InputRow,
    /// `row` came from `measureRow`, which does not measure
    /// realloc_moved_bytes, cycles or edges.
    partial: bool = false,
};

const State = struct {
    gpa: std.mem.Allocator,
    config: Config,
    port: u16 = 0,
    entries: std.ArrayList(Entry) = .empty,
    by_name: std.StringHashMapUnmanaged(usize) = .empty,
    /// GET /api/profile: the startup profile, or the latest `all` re-profile.
    full_json: []const u8,
    full_arena: ?std.heap.ArenaAllocator = null,
    search: ?serve_search.Search = null,
    next_search_id: u32 = 1,
    worst_counter: std.StringHashMapUnmanaged(u32) = .empty,
    requests: u64 = 0,

    fn register(self: *State, name: []const u8, bytes: []const u8, row: ?model.InputRow) !void {
        if (self.by_name.get(name)) |i| {
            self.entries.items[i].bytes = bytes;
            if (row) |r| self.entries.items[i].row = r;
            return;
        }
        try self.by_name.put(self.gpa, name, self.entries.items.len);
        try self.entries.append(self.gpa, .{ .name = name, .bytes = bytes, .row = row });
    }

    fn find(self: *State, name: []const u8) ?*Entry {
        const i = self.by_name.get(name) orelse return null;
        return &self.entries.items[i];
    }
};

// ---------------------------------------------------------------------------
// Sockets (libc; the host keeps away from std.Io networking)

const AF_INET = std.c.AF.INET;
const SOCK_STREAM = std.c.SOCK.STREAM;
const SOL_SOCKET = std.c.SOL.SOCKET;

var stop_requested: bool = false;

/// The first Ctrl-C stops the loop once the current request or search
/// slice ends; a second one (say during a long re-profile) exits at once.
fn onSignal(_: std.c.SIG) callconv(.c) void {
    if (@atomicRmw(bool, &stop_requested, .Xchg, true, .acq_rel)) std.c._exit(130);
}

fn installSignals() void {
    var action: std.c.Sigaction = .{ .handler = .{ .handler = &onSignal }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&action.mask);
    // No SA_RESTART: poll returns EINTR and the loop sees the flag.
    _ = std.c.sigaction(.INT, &action, null);
    _ = std.c.sigaction(.TERM, &action, null);
    var ignore: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.IGN }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&ignore.mask);
    // A browser closing a connection mid-answer must not kill the target.
    _ = std.c.sigaction(.PIPE, &ignore, null);
}

fn listenOn(port: u16) ?c_int {
    const fd = std.c.socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return null;
    const one: c_int = 1;
    _ = std.c.setsockopt(fd, SOL_SOCKET, std.c.SO.REUSEADDR, &one, @sizeOf(c_int));
    var addr: std.c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f00_0001) };
    if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)) != 0 or std.c.listen(fd, 64) != 0) {
        _ = std.c.close(fd);
        return null;
    }
    return fd;
}

fn setTimeouts(fd: c_int) void {
    const tv: std.c.timeval = .{ .sec = 5, .usec = 0 };
    _ = std.c.setsockopt(fd, SOL_SOCKET, std.c.SO.SNDTIMEO, &tv, @sizeOf(std.c.timeval));
    if (builtin.os.tag.isDarwin()) {
        const one: c_int = 1;
        _ = std.c.setsockopt(fd, SOL_SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
}

fn sendAll(fd: c_int, bytes: []const u8) bool {
    var left = bytes;
    while (left.len > 0) {
        const n = std.c.send(fd, left.ptr, left.len, 0);
        if (n <= 0) {
            if (n < 0 and std.c.errno(n) == .INTR) continue;
            return false;
        }
        left = left[@intCast(n)..];
    }
    return true;
}

extern "c" fn posix_spawnp(pid: *std.c.pid_t, file: [*:0]const u8, actions: ?*const anyopaque, attr: ?*const anyopaque, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" var environ: [*:null]const ?[*:0]const u8;

fn openBrowser(url: [:0]const u8) void {
    if (!builtin.os.tag.isDarwin()) return; // TODO: xdg-open on Linux.
    var pid: std.c.pid_t = 0;
    const argv = [_:null]?[*:0]const u8{ "open", url.ptr };
    if (posix_spawnp(&pid, "open", null, null, &argv, environ) != 0) print("could not run `open`; open the URL yourself\n", .{});
}

// ---------------------------------------------------------------------------
// HTTP

const Conn = struct {
    fd: c_int,
    buf: std.ArrayList(u8) = .empty,
    /// When the current request's first byte arrived (0: none pending).
    started_ns: u64 = 0,
    last_ns: u64,
};

const Request = struct {
    method: []const u8,
    target: []const u8,
    path: []const u8,
    query: []const u8,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    sec_fetch_site: ?[]const u8 = null,
    content_length: usize = 0,
    keep_alive: bool,
    body: []const u8 = "",
};

const Response = struct {
    status: u16 = 200,
    content_type: []const u8 = "application/json",
    body: []const u8 = "",
    gzip: bool = false,
    api: bool = true,
    close: bool = false,
    extra_headers: []const u8 = "",
};

fn reason(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        409 => "Conflict",
        411 => "Length Required",
        413 => "Content Too Large",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        503 => "Service Unavailable",
        505 => "HTTP Version Not Supported",
        else => "Unknown",
    };
}

fn respond(conn: *Conn, head_only: bool, keep_alive: bool, r: Response) bool {
    var head_buf: [1024]u8 = undefined;
    const close = r.close or !keep_alive;
    const head = std.fmt.bufPrint(&head_buf, "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}{s}X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\nCross-Origin-Resource-Policy: same-origin\r\n{s}Connection: {s}\r\n\r\n", .{
        r.status,
        reason(r.status),
        r.content_type,
        r.body.len,
        if (r.gzip) "Content-Encoding: gzip\r\n" else "",
        if (r.api) "Cache-Control: no-store\r\n" else "Cache-Control: no-cache\r\n",
        r.extra_headers,
        if (close) "close" else "keep-alive",
    }) catch return false;
    if (!sendAll(conn.fd, head)) return false;
    if (!head_only and r.body.len > 0 and !sendAll(conn.fd, r.body)) return false;
    return !close;
}

fn errorJson(arena: std.mem.Allocator, status: u16, message: []const u8) Response {
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    j.write(.{ .@"error" = message }) catch {};
    return .{ .status = status, .body = out.written() };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    return false;
}

fn headerValue(line: []const u8, name: []const u8) ?[]const u8 {
    if (line.len <= name.len or line[name.len] != ':') return null;
    if (!std.ascii.eqlIgnoreCase(line[0..name.len], name)) return null;
    return std.mem.trim(u8, line[name.len + 1 ..], " \t");
}

const ParseResult = union(enum) {
    incomplete,
    bad: struct { status: u16, message: []const u8 },
    ok: struct { request: Request, consumed: usize },
};

fn parseRequest(buf: []const u8) ParseResult {
    const end = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse {
        if (buf.len > max_head) return .{ .bad = .{ .status = 431, .message = "request head too large" } };
        return .incomplete;
    };
    if (end > max_head) return .{ .bad = .{ .status = 431, .message = "request head too large" } };
    var lines = std.mem.splitSequence(u8, buf[0..end], "\r\n");
    const request_line = lines.next() orelse return .{ .bad = .{ .status = 400, .message = "no request line" } };
    var parts = std.mem.splitScalar(u8, request_line, ' ');
    const method = parts.next() orelse "";
    const target = parts.next() orelse "";
    const version = parts.next() orelse "";
    if (method.len == 0 or target.len == 0 or parts.next() != null) return .{ .bad = .{ .status = 400, .message = "malformed request line" } };
    const http11 = std.mem.eql(u8, version, "HTTP/1.1");
    if (!http11 and !std.mem.eql(u8, version, "HTTP/1.0")) return .{ .bad = .{ .status = 505, .message = "HTTP/1.0 or 1.1 only" } };
    var r: Request = .{ .method = method, .target = target, .path = target, .query = "", .keep_alive = http11 };
    if (std.mem.indexOfScalar(u8, target, '?')) |q| {
        r.path = target[0..q];
        r.query = target[q + 1 ..];
    }
    var chunked = false;
    while (lines.next()) |line| {
        if (headerValue(line, "host")) |v| {
            if (r.host != null) return .{ .bad = .{ .status = 400, .message = "more than one Host" } };
            r.host = v;
        } else if (headerValue(line, "origin")) |v| {
            r.origin = v;
        } else if (headerValue(line, "sec-fetch-site")) |v| {
            r.sec_fetch_site = v;
        } else if (headerValue(line, "content-length")) |v| {
            r.content_length = std.fmt.parseInt(usize, v, 10) catch return .{ .bad = .{ .status = 400, .message = "bad Content-Length" } };
        } else if (headerValue(line, "transfer-encoding")) |_| {
            chunked = true;
        } else if (headerValue(line, "connection")) |v| {
            if (containsIgnoreCase(v, "close")) r.keep_alive = false;
            if (containsIgnoreCase(v, "keep-alive")) r.keep_alive = true;
        }
    }
    if (chunked) return .{ .bad = .{ .status = 501, .message = "chunked request bodies are not supported" } };
    if (r.content_length > max_body) return .{ .bad = .{ .status = 413, .message = "request body too large" } };
    const total = end + 4 + r.content_length;
    if (buf.len < total) return .incomplete;
    r.body = buf[end + 4 .. total];
    return .{ .ok = .{ .request = r, .consumed = total } };
}

/// `Host` must name this server by loopback address or `localhost`.
fn hostAllowed(host: ?[]const u8, port: u16) bool {
    const h = host orelse return false;
    var buf: [32]u8 = undefined;
    const a = std.fmt.bufPrint(&buf, "127.0.0.1:{d}", .{port}) catch return false;
    if (std.mem.eql(u8, h, a)) return true;
    var buf2: [32]u8 = undefined;
    const b = std.fmt.bufPrint(&buf2, "localhost:{d}", .{port}) catch return false;
    return std.ascii.eqlIgnoreCase(h, b);
}

fn originAllowed(origin: ?[]const u8, port: u16) bool {
    const o = origin orelse return true; // not a browser, or same-origin GET
    var buf: [40]u8 = undefined;
    const a = std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{port}) catch return false;
    if (std.mem.eql(u8, o, a)) return true;
    var buf2: [40]u8 = undefined;
    const b = std.fmt.bufPrint(&buf2, "http://localhost:{d}", .{port}) catch return false;
    return std.ascii.eqlIgnoreCase(o, b);
}

fn queryParam(arena: std.mem.Allocator, query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], key)) continue;
        return percentDecode(arena, pair[eq + 1 ..]) catch null;
    }
    return null;
}

fn percentDecode(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '+') {
            try out.append(arena, ' ');
        } else if (c == '%' and i + 2 < s.len) {
            const v = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return error.BadEscape;
            try out.append(arena, v);
            i += 2;
        } else if (c == '%') {
            return error.BadEscape;
        } else try out.append(arena, c);
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// Handlers

fn writeJson(arena: std.mem.Allocator, value: anytype) []const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    j.write(value) catch return "{}";
    return out.written();
}

fn handle(state: *State, arena: std.mem.Allocator, r: Request) Response {
    const is_get = std.mem.eql(u8, r.method, "GET") or std.mem.eql(u8, r.method, "HEAD");
    const is_post = std.mem.eql(u8, r.method, "POST");
    if (!hostAllowed(r.host, state.port)) return errorJson(arena, 403, "this server answers only Host 127.0.0.1:PORT or localhost:PORT");
    if (!is_get and !originAllowed(r.origin, state.port)) return errorJson(arena, 403, "cross-origin request refused");
    if (r.sec_fetch_site) |site| if (!is_get and std.mem.eql(u8, site, "cross-site")) return errorJson(arena, 403, "cross-site request refused");

    if (std.mem.startsWith(u8, r.path, "/api/")) {
        const api = r.path[5..];
        if (std.mem.eql(u8, api, "info")) {
            if (!is_get) return methodNotAllowed(arena, "GET, HEAD");
            return .{ .body = info(state, arena) };
        } else if (std.mem.eql(u8, api, "profile")) {
            if (is_get) return .{ .body = state.full_json };
            if (is_post) return reprofile(state, arena, r.body);
            return methodNotAllowed(arena, "GET, HEAD, POST");
        } else if (std.mem.eql(u8, api, "input")) {
            if (!is_get) return methodNotAllowed(arena, "GET, HEAD");
            return inputAnswer(state, arena, r.query);
        } else if (std.mem.eql(u8, api, "input/raw")) {
            if (!is_get) return methodNotAllowed(arena, "GET, HEAD");
            const name = queryParam(arena, r.query, "name") orelse return errorJson(arena, 400, "name= is required");
            const e = state.find(name) orelse return errorJson(arena, 404, "no input by that name");
            const base = std.fs.path.basename(name);
            var safe: std.ArrayList(u8) = .empty;
            for (base) |c| safe.append(arena, if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.') c else '_') catch {};
            return .{ .content_type = "application/octet-stream", .body = e.bytes, .extra_headers = std.fmt.allocPrint(arena, "Content-Disposition: attachment; filename=\"{s}\"\r\n", .{safe.items}) catch "" };
        } else if (std.mem.eql(u8, api, "search")) {
            if (is_post) return startSearch(state, arena, r.body);
            if (is_get) {
                const id = queryParam(arena, r.query, "id") orelse return errorJson(arena, 400, "id= is required");
                const n = std.fmt.parseInt(u32, id, 10) catch return errorJson(arena, 404, "no such search");
                const s = if (state.search) |*s| s else return errorJson(arena, 404, "no such search");
                if (s.id != n) return errorJson(arena, 404, "no such search (only the latest is kept)");
                return .{ .body = progress(state, arena, s) };
            }
            return methodNotAllowed(arena, "GET, HEAD, POST");
        } else if (std.mem.eql(u8, api, "search/stop")) {
            if (!is_post) return methodNotAllowed(arena, "POST");
            if (state.search) |*s| {
                s.stopped = true;
                s.step(0);
                return .{ .body = progress(state, arena, s) };
            }
            return errorJson(arena, 404, "no search");
        }
        return errorJson(arena, 404, "unknown endpoint");
    }

    const asset = assets.find(r.path) orelse return .{ .status = 404, .content_type = "text/plain; charset=utf-8", .body = "not found\n", .api = false };
    if (!is_get) return .{ .status = 405, .content_type = "text/plain; charset=utf-8", .body = "method not allowed\n", .api = false, .extra_headers = "Allow: GET, HEAD\r\n" };
    return .{ .content_type = asset.mime, .body = asset.gz, .gzip = true, .api = false };
}

fn methodNotAllowed(arena: std.mem.Allocator, allow: []const u8) Response {
    var r = errorJson(arena, 405, "method not allowed");
    r.extra_headers = std.fmt.allocPrint(arena, "Allow: {s}\r\n", .{allow}) catch "";
    return r;
}

fn metricNames(state: *const State, arena: std.mem.Allocator) []const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    inline for (@typeInfo(profile_command.Metric).@"enum".field_names) |f| {
        if (profile_command.metricAvailable(state.config.session, @field(profile_command.Metric, f))) names.append(arena, f) catch {};
    }
    return names.items;
}

fn info(state: *State, arena: std.mem.Allocator) []const u8 {
    return writeJson(arena, .{
        .live = true,
        .target = profile_command.targetName(),
        .executable = state.config.session.executable,
        .instrumented = state.config.session.instrumented,
        .inputs = state.entries.items.len,
        .output = state.config.options.output,
        .show = profile_command.hasShow(),
        .searcher = "simple",
        .searcher_note = "the simple in-process mutation hill-climb (a stand-in until cost-guided fuzzing lands)",
        .search_metrics = metricNames(state, arena),
        .reprofile_seconds = default_reprofile_seconds,
        .interval_us = state.config.options.interval_us,
        .report_app = std.mem.trim(u8, assets.stamp, "\n"),
    });
}

fn inputAnswer(state: *State, arena: std.mem.Allocator, query: []const u8) Response {
    const name = queryParam(arena, query, "name") orelse return errorJson(arena, 400, "name= is required");
    const e = state.find(name) orelse return errorJson(arena, 404, "no input by that name");
    if (e.row == null) {
        e.row = measureRow(e.name, e.bytes, state.config.session);
        e.partial = true;
    }
    const shown = profile_command.show(arena, e.bytes);
    const cap = @min(e.bytes.len, hex_cap);
    const hex = arena.alloc(u8, cap * 2) catch return errorJson(arena, 500, "out of memory");
    const digits = "0123456789abcdef";
    for (e.bytes[0..cap], 0..) |b, i| {
        hex[2 * i] = digits[b >> 4];
        hex[2 * i + 1] = digits[b & 15];
    }
    var note: std.ArrayList(u8) = .empty;
    if (cap < e.bytes.len) note.print(arena, "hex shows the first {d} of {d} bytes", .{ cap, e.bytes.len }) catch {};
    if (shown == null) note.appendSlice(arena, if (note.items.len > 0) "; this platform build has no show" else "this platform build has no show") catch {};

    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    j.beginObject() catch {};
    j.objectField("name") catch {};
    j.write(e.name) catch {};
    j.objectField("size") catch {};
    j.write(e.bytes.len) catch {};
    if (e.row) |row| {
        j.objectField("accepted") catch {};
        j.write(row.accepted) catch {};
    }
    j.objectField("show") catch {};
    j.write(shown orelse "") catch {};
    j.objectField("hex") catch {};
    j.write(hex) catch {};
    j.objectField("metrics") catch {};
    j.beginObject() catch {};
    if (e.row) |row| inline for (@typeInfo(model.InputRow).@"struct".field_names) |f| {
        const v = @field(row, f);
        if (comptime std.mem.eql(u8, f, "size")) {} else if (@TypeOf(v) == ?u64) {
            if (v) |present| {
                j.objectField(f) catch {};
                j.write(present) catch {};
            }
        } else if (@TypeOf(v) == u64) {
            const unmeasured = comptime std.mem.eql(u8, f, "realloc_moved_bytes");
            if (!(unmeasured and e.partial)) {
                j.objectField(f) catch {};
                j.write(v) catch {};
            }
        }
    };
    j.endObject() catch {};
    j.objectField("note") catch {};
    j.write(note.items) catch {};
    j.endObject() catch {};
    return .{ .body = out.written() };
}

/// Metrics for an input the startup profile did not measure (a search
/// find): one measurement per metric.
fn measureRow(name: []const u8, bytes: []const u8, session: *const profile_command.Session) model.InputRow {
    const item: profile_command.Item = .{ .name = name, .bytes = bytes };
    const ins = profile_command.measure(item, .instructions);
    const ns = profile_command.measure(item, .ns);
    const allocs = profile_command.measure(item, .allocs);
    const alloc_bytes = profile_command.measure(item, .alloc_bytes);
    const peak = profile_command.measure(item, .peak_live_bytes);
    const stack: ?u64 = if (session.instrumented) profile_command.measure(item, .stack_bytes).value else null;
    return .{
        .name = name,
        .size = bytes.len,
        .accepted = ns.accepted,
        .ns = ns.value,
        .instructions = if (profile_command.metricAvailable(session, .instructions)) ins.value else null,
        .allocs = allocs.value,
        .alloc_bytes = alloc_bytes.value,
        .peak_live_bytes = peak.value,
        .realloc_moved_bytes = 0,
        .stack_bytes = stack,
        .edges = null,
    };
}

const ProfileRequest = struct {
    inputs: ?[]const []const u8 = null,
    all: bool = false,
    passes: ?[]const []const u8 = null,
    seconds: ?f64 = null,
    interval_us: ?u32 = null,
};

fn reprofile(state: *State, arena: std.mem.Allocator, body: []const u8) Response {
    const req = std.json.parseFromSliceLeaky(ProfileRequest, arena, if (body.len == 0) "{}" else body, .{ .ignore_unknown_fields = true }) catch
        return errorJson(arena, 400, "body must be JSON: {\"inputs\": [names], \"passes\"?: [\"cpu\", \"allocs\"], \"seconds\"?: N}");
    var workload: std.ArrayList(profile_command.Item) = .empty;
    if (req.all) {
        for (state.entries.items) |e| workload.append(arena, .{ .name = e.name, .bytes = e.bytes }) catch {};
    } else {
        const names = req.inputs orelse return errorJson(arena, 400, "inputs is required (or \"all\": true)");
        for (names) |n| {
            const e = state.find(n) orelse return errorJson(arena, 404, std.fmt.allocPrint(arena, "no input named {s}", .{n}) catch "no such input");
            workload.append(arena, .{ .name = e.name, .bytes = e.bytes }) catch {};
        }
    }
    if (workload.items.len == 0) return errorJson(arena, 400, "no inputs to profile");
    var cpu = true;
    var allocs = true;
    if (req.passes) |passes| {
        cpu = false;
        allocs = false;
        for (passes) |p| {
            if (std.mem.eql(u8, p, "cpu")) cpu = true else if (std.mem.eql(u8, p, "allocs")) allocs = true else if (std.mem.eql(u8, p, "metrics")) {} else return errorJson(arena, 400, "passes are metrics, cpu and allocs");
        }
    }
    const seconds = std.math.clamp(req.seconds orelse default_reprofile_seconds, 0.05, max_reprofile_seconds);
    const interval_us = std.math.clamp(req.interval_us orelse state.config.options.interval_us, 20, 1_000_000);
    const source = if (req.all)
        std.fmt.allocPrint(arena, "re-profile of all {d} inputs", .{workload.items.len}) catch "re-profile"
    else
        std.fmt.allocPrint(arena, "re-profile of {s}", .{std.mem.join(arena, ", ", req.inputs.?) catch "inputs"}) catch "re-profile";
    const note = std.fmt.allocPrint(arena, "re-profiled on request by the running target: {d} input(s), cpu pass {s}, allocation pass {s}", .{
        workload.items.len,
        if (cpu) (std.fmt.allocPrint(arena, "{d:.2} s at {d} us", .{ seconds, interval_us }) catch "on") else "skipped",
        if (allocs) "on" else "skipped",
    }) catch "re-profiled on request";
    const t0 = nowNs();
    print("re-profiling {d} input(s) ({d:.2} s cpu)\n", .{ workload.items.len, seconds });
    // A whole-workload re-profile becomes the full profile, so it lives on.
    var full_arena: std.heap.ArenaAllocator = .init(state.gpa);
    const target_arena = if (req.all) full_arena.allocator() else arena;
    const notes = target_arena.dupe([]const u8, &.{note}) catch &.{};
    const result = profile_command.profile(state.config.session, target_arena, workload.items, .{
        .time_s = seconds,
        .interval_us = interval_us,
        .timer = state.config.options.timer,
        .cpu = cpu,
        .allocs = allocs,
        .source = source,
        .notes = notes,
    });
    // A row's only slice is its name, which is the entry's own.
    for (result.rows) |row| if (state.find(row.name)) |e| {
        e.row = row;
        e.partial = false;
    };
    if (req.all) {
        if (state.full_arena) |*old| old.deinit();
        state.full_arena = full_arena;
        state.full_json = result.json;
    } else full_arena.deinit();
    print("  done in {d:.2} s\n", .{@as(f64, @floatFromInt(nowNs() - t0)) / 1e9});
    return .{ .body = result.json };
}

const SearchRequest = struct {
    metric: []const u8 = "instructions",
    seconds: f64 = 10,
    max_size: ?usize = null,
};

fn startSearch(state: *State, arena: std.mem.Allocator, body: []const u8) Response {
    const req = std.json.parseFromSliceLeaky(SearchRequest, arena, if (body.len == 0) "{}" else body, .{ .ignore_unknown_fields = true }) catch
        return errorJson(arena, 400, "body must be JSON: {\"metric\": M, \"seconds\": N, \"max_size\"?: BYTES}");
    const metric = std.meta.stringToEnum(profile_command.Metric, req.metric) orelse
        return errorJson(arena, 400, std.fmt.allocPrint(arena, "cannot search by {s}: the simple searcher measures {s}", .{ req.metric, std.mem.join(arena, ", ", metricNames(state, arena)) catch "" }) catch "unknown metric");
    if (!profile_command.metricAvailable(state.config.session, metric))
        return errorJson(arena, 400, std.fmt.allocPrint(arena, "{s} is not measured in this build{s}", .{ req.metric, if (metric == .stack_bytes) " (stack depth needs a --fuzz build)" else "" }) catch "metric unavailable");
    if (state.search) |*s| {
        if (!s.done) return .{ .status = 409, .body = progress(state, arena, s) };
        s.deinit();
        state.search = null;
    }
    var largest: usize = 1;
    for (state.config.workload) |item| largest = @max(largest, item.bytes.len);
    const max_size = std.math.clamp(req.max_size orelse @max(largest, 64), 1, quality.max_input_len);
    const id = state.next_search_id;
    state.next_search_id += 1;
    state.search = serve_search.Search.init(state.gpa, id, metric, std.math.clamp(req.seconds, 0.1, max_search_seconds), max_size, state.config.workload);
    print("search {d}: worst case by {s} for {d:.1} s, inputs up to {d} bytes (simple searcher)\n", .{ id, req.metric, req.seconds, max_size });
    return .{ .body = progress(state, arena, &state.search.?) };
}

fn progress(state: *State, arena: std.mem.Allocator, s: *serve_search.Search) []const u8 {
    const Best = struct { name: []const u8, size: usize, value: u64 };
    var best: std.ArrayList(Best) = .empty;
    var i = s.found.items.len;
    while (i > 0 and best.items.len < serve_search.best_shown) {
        i -= 1;
        const f = s.found.items[i];
        best.append(arena, .{ .name = f.name, .size = f.size, .value = f.value }) catch {};
    }
    const worst_dir = std.fs.path.join(arena, &.{ state.config.options.output, "worst" }) catch "";
    return writeJson(arena, .{
        .id = s.id,
        .metric = @tagName(s.metric),
        .elapsed_ms = s.elapsed_ns / std.time.ns_per_ms,
        .seconds = @as(u64, @intFromFloat(@ceil(@as(f64, @floatFromInt(s.budget_ns)) / 1e9))),
        .executions = s.executions,
        .rejected = s.rejected,
        .seeds = s.seeds.len,
        .seeded = s.seeded,
        .max_size = s.max_size,
        .population = s.population.items.len,
        .record = s.record,
        .best = best.items,
        .done = s.done,
        .stopped = s.stopped,
        .saved_to = worst_dir,
        .searcher = "simple",
        .note = "Simple in-process mutation hill-climb over the corpus (a stand-in until cost-guided fuzzing lands): no coverage feedback, inputs up to max_size bytes, accepted inputs only; each new record is saved under saved_to.",
    });
}

/// Save a new search record and make it an input of this session.
fn saveFound(state: *State, s: *serve_search.Search) void {
    const p = s.pending orelse return;
    const metric = @tagName(s.metric);
    const counter = state.worst_counter.getOrPut(state.gpa, metric) catch return;
    if (!counter.found_existing) counter.value_ptr.* = 0;
    counter.value_ptr.* += 1;
    const dir = std.fs.path.join(state.gpa, &.{ state.config.options.output, "worst" }) catch return;
    std.Io.Dir.createDirPath(.cwd(), profile_command.io(), dir) catch |err| print("search: cannot create {s}: {s}\n", .{ dir, @errorName(err) });
    // Skip names a previous run already used.
    var name: []const u8 = undefined;
    while (true) {
        name = std.fmt.allocPrint(state.gpa, "{s}/{s}-{d}", .{ dir, metric, counter.value_ptr.* }) catch return;
        const z = state.gpa.dupeSentinel(u8, name, 0) catch return;
        defer state.gpa.free(z);
        if (std.c.access(z.ptr, 0) != 0) break;
        counter.value_ptr.* += 1;
    }
    const bytes = state.gpa.dupe(u8, p.bytes) catch return;
    var tmp_arena: std.heap.ArenaAllocator = .init(state.gpa);
    defer tmp_arena.deinit();
    quality.atomicWrite(tmp_arena.allocator(), name, bytes) catch |err| print("search: cannot write {s}: {s}\n", .{ name, @errorName(err) });
    state.register(name, bytes, null) catch {};
    s.saved(name);
    print("search {d}: {s} = {d} with {d} bytes -> {s}\n", .{ s.id, metric, p.value, bytes.len, name });
}

// ---------------------------------------------------------------------------
// Loop

pub fn run(config: Config) noreturn {
    const gpa = std.heap.c_allocator;
    var state: State = .{ .gpa = gpa, .config = config, .full_json = config.full.json };
    for (config.workload, 0..) |item, i| {
        const row: ?model.InputRow = if (i < config.full.rows.len) config.full.rows[i] else null;
        state.register(item.name, item.bytes, row) catch fail("out of memory", .{});
    }

    var listener: c_int = -1;
    if (config.options.port) |port| {
        listener = listenOn(port) orelse fail("cannot listen on 127.0.0.1:{d} (in use?)", .{port});
        state.port = port;
    } else {
        var attempt: u16 = 0;
        while (attempt < port_attempts) : (attempt += 1) {
            if (listenOn(preferred_port + attempt)) |fd| {
                listener = fd;
                state.port = preferred_port + attempt;
                break;
            }
        }
        if (listener < 0) fail("cannot listen on 127.0.0.1:{d}-{d}", .{ preferred_port, preferred_port + port_attempts - 1 });
    }
    installSignals();

    var url_buf: [64]u8 = undefined;
    const url = std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/", .{state.port}, 0) catch unreachable;
    print("\nserving the profile of {s} at {s}\n", .{ profile_command.targetName(), url });
    if (!assets.embedded) print("  the report app is not embedded in this platform build: the page says so, and the API at {s}api/profile still answers\n", .{url});
    print("  Ctrl-C stops the server\n", .{});
    if (config.options.open_browser) openBrowser(url);

    var conns: std.ArrayList(Conn) = .empty;
    var pollfds: std.ArrayList(std.c.pollfd) = .empty;
    var request_arena: std.heap.ArenaAllocator = .init(gpa);
    var chunk: [16384]u8 = undefined;

    while (!@atomicLoad(bool, &stop_requested, .acquire)) {
        pollfds.clearRetainingCapacity();
        pollfds.append(gpa, .{ .fd = listener, .events = std.c.POLL.IN }) catch break;
        for (conns.items) |c| pollfds.append(gpa, .{ .fd = c.fd, .events = std.c.POLL.IN }) catch break;
        const searching = if (state.search) |s| !s.done else false;
        const n = std.c.poll(pollfds.items.ptr, @intCast(pollfds.items.len), if (searching) 0 else 250);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            break;
        }
        const now = nowNs();
        if (pollfds.items[0].revents & std.c.POLL.IN != 0) {
            const fd = std.c.accept(listener, null, null);
            if (fd >= 0) {
                if (conns.items.len >= max_connections) {
                    _ = std.c.close(fd);
                } else {
                    setTimeouts(fd);
                    conns.append(gpa, .{ .fd = fd, .last_ns = now }) catch {
                        _ = std.c.close(fd);
                    };
                }
            }
        }
        // Read and answer. Iterate backwards so closing removes safely.
        var i: usize = conns.items.len;
        while (i > 0) {
            i -= 1;
            const pi = i + 1;
            const c = &conns.items[i];
            var keep = true;
            if (pi < pollfds.items.len and pollfds.items[pi].fd == c.fd and pollfds.items[pi].revents != 0) {
                const got = std.c.recv(c.fd, &chunk, chunk.len, std.c.MSG.DONTWAIT);
                if (got == 0) {
                    keep = false;
                } else if (got < 0) {
                    const e = std.c.errno(got);
                    if (e != .AGAIN and e != .INTR) keep = false;
                } else {
                    if (c.started_ns == 0) c.started_ns = now;
                    c.last_ns = now;
                    c.buf.appendSlice(gpa, chunk[0..@intCast(got)]) catch {
                        keep = false;
                    };
                }
                // Answer every complete request in the buffer (pipelining).
                while (keep and c.buf.items.len > 0) {
                    _ = request_arena.reset(.retain_capacity);
                    const arena = request_arena.allocator();
                    switch (parseRequest(c.buf.items)) {
                        .incomplete => break,
                        .bad => |b| {
                            _ = respond(c, false, false, errorJson(arena, b.status, b.message));
                            keep = false;
                        },
                        .ok => |ok| {
                            state.requests += 1;
                            const head_only = std.mem.eql(u8, ok.request.method, "HEAD");
                            const response = handle(&state, arena, ok.request);
                            if (response.status >= 400 and !std.mem.eql(u8, ok.request.path, "/favicon.ico")) print("  {s} {s} -> {d}\n", .{ ok.request.method, ok.request.target[0..@min(ok.request.target.len, 120)], response.status });
                            keep = respond(c, head_only, ok.request.keep_alive, response);
                            const rest = c.buf.items.len - ok.consumed;
                            std.mem.copyForwards(u8, c.buf.items[0..rest], c.buf.items[ok.consumed..]);
                            c.buf.items.len = rest;
                            c.started_ns = if (rest > 0) nowNs() else 0;
                            c.last_ns = nowNs();
                        },
                    }
                }
            }
            if (keep) {
                const t = nowNs();
                if (c.started_ns != 0 and t - c.started_ns > request_timeout_ns) {
                    _ = respond(c, false, false, errorJson(request_arena.allocator(), 408, "request timed out"));
                    keep = false;
                } else if (c.started_ns == 0 and t - c.last_ns > idle_timeout_ns) keep = false;
            }
            if (!keep) {
                _ = std.c.close(c.fd);
                c.buf.deinit(gpa);
                _ = conns.swapRemove(i);
            }
        }
        if (state.search) |*s| if (!s.done) {
            s.step(search_slice_ns);
            if (s.pending != null) saveFound(&state, s);
            if (s.done) print("search {d}: done after {d} executions ({d} rejected); {d} records saved\n", .{ s.id, s.executions, s.rejected, s.found.items.len });
        };
    }
    for (conns.items) |c| _ = std.c.close(c.fd);
    _ = std.c.close(listener);
    print("\nstopped serving ({d} requests)\n", .{state.requests});
    std.c._exit(0);
}

test "request parsing" {
    const r = parseRequest("GET /api/input?name=a%2Fb HTTP/1.1\r\nHost: 127.0.0.1:8270\r\nConnection: close\r\n\r\n");
    try std.testing.expect(r == .ok);
    try std.testing.expectEqualStrings("/api/input", r.ok.request.path);
    try std.testing.expect(!r.ok.request.keep_alive);
    try std.testing.expect(parseRequest("GET / HTTP/1.1\r\nHost: x") == .incomplete);
    try std.testing.expect(parseRequest("GET / HTTP/2\r\n\r\n") == .bad);
    try std.testing.expect(parseRequest("POST / HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n") == .bad);
    const post = parseRequest("POST /api/profile HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\n\r\n{}GET");
    try std.testing.expect(post == .ok);
    try std.testing.expectEqualStrings("{}", post.ok.request.body);
    try std.testing.expectEqual(@as(usize, 60), post.ok.consumed);
}

test "host and origin checks" {
    try std.testing.expect(hostAllowed("127.0.0.1:8270", 8270));
    try std.testing.expect(hostAllowed("LOCALHOST:8270", 8270));
    try std.testing.expect(!hostAllowed("127.0.0.1:8271", 8270));
    try std.testing.expect(!hostAllowed("evil.example:8270", 8270));
    try std.testing.expect(!hostAllowed(null, 8270));
    try std.testing.expect(originAllowed(null, 8270));
    try std.testing.expect(originAllowed("http://localhost:8270", 8270));
    try std.testing.expect(!originAllowed("http://evil.example", 8270));
    try std.testing.expect(!originAllowed("null", 8270));
}

test "percent decoding" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("a/b c", try percentDecode(arena_state.allocator(), "a%2Fb+c"));
    try std.testing.expectError(error.BadEscape, percentDecode(arena_state.allocator(), "a%2"));
}
