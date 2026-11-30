//! The local report server behind `TARGET profile --serve` and
//! `TARGET bench --serve`: it serves the embedded report app and answers the
//! app's API (profile_serve.zig, bench_serve.zig) from the target itself.
//!
//! A minimal single-threaded HTTP/1.1 server. One `poll` loop multiplexes the
//! listener, up to `max_connections` clients and the pipes of the child
//! processes that do the measuring (`Job`), so the server keeps answering
//! while a measurement runs, and a workload that crashes or hangs takes only
//! its child down. A request can be answered later (`Response.later`): the
//! connection waits until the app has the answer, without blocking others.
//!
//! Security model, for a server any local process or web page could reach:
//! * it binds 127.0.0.1 only;
//! * only `Host: 127.0.0.1:PORT` / `localhost:PORT` is answered (DNS
//!   rebinding), and a request whose `Origin` or `Sec-Fetch-Site` says it
//!   comes from another site is refused for anything but GET/HEAD;
//! * every `/api/` request must carry this run's access token, 128 random
//!   bits, in the `X-Roc-Star-Token` header. The token is only in the URL the
//!   target prints and opens (`/#token=...`; a fragment never reaches a
//!   server log or a `Referer`), so another local process or page cannot
//!   read the data or start work; a custom header also makes any
//!   cross-origin request a CORS preflight, which this server never grants;
//! * requests are bounded (`max_head`, `max_body`) and time out, and only
//!   the embedded assets and `/api/*` exist, so no path reaches the files;
//! * child processes run in their own process group and are killed when
//!   cancelled, when they pass their deadline, and when the server stops
//!   (Ctrl-C or SIGTERM), so stopping leaves nothing running.

const std = @import("std");
const builtin = @import("builtin");
const assets = @import("assets.zig");

pub const preferred_port: u16 = 8270;
const port_attempts = 20;
const max_connections = 32;
const max_head = 16 * 1024;
const max_body = 256 * 1024;
/// A request must arrive completely within this long of its first byte.
const request_timeout_ns = 10 * std.time.ns_per_s;
/// An idle keep-alive connection is closed after this long.
const idle_timeout_ns = 60 * std.time.ns_per_s;
pub const token_header = "x-roc-star-token";

fn writeFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = std.c.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    writeFd(1, std.fmt.bufPrint(&buffer, fmt, args) catch return);
}

pub fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

// ---------------------------------------------------------------------------
// The app the server answers for

pub const Request = struct {
    method: []const u8,
    target: []const u8,
    path: []const u8,
    query: []const u8,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    sec_fetch_site: ?[]const u8 = null,
    token: ?[]const u8 = null,
    content_length: usize = 0,
    keep_alive: bool,
    body: []const u8 = "",

    pub fn isGet(r: Request) bool {
        return std.mem.eql(u8, r.method, "GET") or std.mem.eql(u8, r.method, "HEAD");
    }
    pub fn isPost(r: Request) bool {
        return std.mem.eql(u8, r.method, "POST");
    }
};

pub const Response = struct {
    status: u16 = 200,
    content_type: []const u8 = "application/json",
    body: []const u8 = "",
    gzip: bool = false,
    api: bool = true,
    close: bool = false,
    extra_headers: []const u8 = "",
    /// Answer later: the app's `later` returns the answer for this ticket
    /// once it has one. The connection waits; others are answered meanwhile.
    later: ?u32 = null,
};

pub const App = struct {
    ctx: *anyopaque,
    /// Answer one `/api/` request (the path without `/api/`).
    handle: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, api: []const u8, r: Request) Response,
    /// The answer for a ticket of `Response.later`, or null while pending.
    later: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, ticket: u32) ?Response,
    /// Called once per loop turn: advance the app's jobs.
    tick: *const fn (ctx: *anyopaque) void,
    /// The pipe descriptors the app's jobs wait on.
    fds: *const fn (ctx: *anyopaque, out: *std.ArrayList(c_int), gpa: std.mem.Allocator) void,
    /// Kill everything the app started (the server is stopping).
    shutdown: *const fn (ctx: *anyopaque) void,
    /// What is served, for the console: "the profile of T".
    what: []const u8,
    initial_route: []const u8 = "",
};

pub fn runSuite(path: []const u8, options: Options) noreturn {
    @import("suite_serve.zig").run(path, null, options);
}

pub fn runLiveSuite(path: []const u8, executable: []const u8, options: Options) noreturn {
    @import("suite_serve.zig").run(path, executable, options);
}

pub const Options = struct { port: ?u16 = null, open_browser: bool = true };

// ---------------------------------------------------------------------------
// Helpers for apps

pub fn writeJson(arena: std.mem.Allocator, value: anytype) []const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    j.write(value) catch return "{}";
    return out.written();
}

pub fn errorJson(arena: std.mem.Allocator, status: u16, message: []const u8) Response {
    return .{ .status = status, .body = writeJson(arena, .{ .@"error" = message }) };
}

pub fn methodNotAllowed(arena: std.mem.Allocator, allow: []const u8) Response {
    var r = errorJson(arena, 405, "method not allowed");
    r.extra_headers = std.fmt.allocPrint(arena, "Allow: {s}\r\n", .{allow}) catch "";
    return r;
}

pub fn queryParam(arena: std.mem.Allocator, query: []const u8, key: []const u8) ?[]const u8 {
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
// Child processes

extern "c" var environ: [*:null]const ?[*:0]const u8;

/// The process groups of running jobs, for the signal handler.
const max_groups = 16;
var groups: [max_groups]std.atomic.Value(std.c.pid_t) = @splat(.init(0));

fn track(pid: std.c.pid_t) void {
    for (&groups) |*g| if (g.cmpxchgStrong(0, pid, .acq_rel, .acquire) == null) return;
}

fn untrack(pid: std.c.pid_t) void {
    for (&groups) |*g| _ = g.cmpxchgStrong(pid, 0, .acq_rel, .acquire);
}

fn killGroups() void {
    for (&groups) |*g| {
        const pid = g.load(.acquire);
        if (pid > 0) _ = std.c.kill(-pid, .KILL);
    }
}

/// A child process in its own process group, with up to two pipes read
/// without blocking: `out` (its stdout and stderr, or a forked function's
/// result) and `progress` (descriptor 3 of an executed child).
pub const Job = struct {
    pid: std.c.pid_t = 0,
    out_fd: c_int = -1,
    progress_fd: c_int = -1,
    out: std.ArrayList(u8) = .empty,
    progress: std.ArrayList(u8) = .empty,
    /// The most of `out` kept (its end is kept when it is longer).
    out_cap: usize = 1 << 20,
    started_ns: u64 = 0,
    deadline_ns: u64 = std.math.maxInt(u64),
    /// The raw wait status, once reaped.
    status: ?u32 = null,
    cancelled: bool = false,
    timed_out: bool = false,

    pub fn running(self: *const Job) bool {
        return self.pid != 0 and self.status == null;
    }

    pub fn finished(self: *const Job) bool {
        return self.status != null;
    }

    /// Exited normally with status 0.
    pub fn succeeded(self: *const Job) bool {
        const s = self.status orelse return false;
        return std.c.W.IFEXITED(s) and std.c.W.EXITSTATUS(s) == 0;
    }

    /// How the child ended, after "the target": "exited with status 2",
    /// "was killed by signal 11".
    pub fn outcome(self: *const Job, buf: []u8) []const u8 {
        if (self.cancelled) return "was cancelled";
        if (self.timed_out) return "was stopped at its deadline";
        const s = self.status orelse return "is running";
        if (std.c.W.IFEXITED(s)) return std.fmt.bufPrint(buf, "exited with status {d}", .{std.c.W.EXITSTATUS(s)}) catch "exited";
        if (std.c.W.IFSIGNALED(s)) return std.fmt.bufPrint(buf, "was killed by signal {d}", .{@backingInt(std.c.W.TERMSIG(s))}) catch "was killed";
        return "ended";
    }

    fn pipe() ![2]c_int {
        var fds: [2]c_int = undefined;
        if (std.c.pipe(&fds) != 0) return error.CannotCreatePipe;
        return fds;
    }

    fn nonblocking(fd: c_int) void {
        const flags: u32 = @bitCast(std.c.O{ .NONBLOCK = true });
        _ = std.c.fcntl(fd, std.c.F.SETFL, flags);
        _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    }

    /// Run `func(ctx, fd)` in a forked child that writes its result to `fd`
    /// and exits. The child has this process's state at the fork.
    pub fn fork(self: *Job, func: *const fn (ctx: *anyopaque, fd: c_int) noreturn, ctx: *anyopaque) !void {
        const p = try pipe();
        const pid = std.c.fork();
        if (pid < 0) {
            _ = std.c.close(p[0]);
            _ = std.c.close(p[1]);
            return error.CannotFork;
        }
        if (pid == 0) {
            _ = std.c.setpgid(0, 0);
            _ = std.c.close(p[0]);
            restoreChildSignals();
            func(ctx, p[1]);
        }
        _ = std.c.setpgid(pid, pid);
        _ = std.c.close(p[1]);
        nonblocking(p[0]);
        self.* = .{ .pid = pid, .out_fd = p[0], .started_ns = nowNs() };
        track(pid);
    }

    /// Execute `argv` (argv[0] a path) in a child whose stdout and stderr
    /// go to `out` and descriptor 3 to `progress`. `env` is added to this
    /// process's environment.
    pub fn exec(self: *Job, arena: std.mem.Allocator, argv: []const []const u8, env: []const []const u8) !void {
        const args = try arena.alloc(?[*:0]const u8, argv.len + 1);
        for (argv, 0..) |a, i| args[i] = (try arena.dupeSentinel(u8, a, 0)).ptr;
        args[argv.len] = null;
        var envs: std.ArrayList(?[*:0]const u8) = .empty;
        for (env) |e| try envs.append(arena, (try arena.dupeSentinel(u8, e, 0)).ptr);
        var i: usize = 0;
        while (environ[i]) |e| : (i += 1) try envs.append(arena, e);
        try envs.append(arena, null);
        const out = try pipe();
        const prog = pipe() catch |err| {
            _ = std.c.close(out[0]);
            _ = std.c.close(out[1]);
            return err;
        };
        const pid = std.c.fork();
        if (pid < 0) {
            for ([_]c_int{ out[0], out[1], prog[0], prog[1] }) |fd| _ = std.c.close(fd);
            return error.CannotFork;
        }
        if (pid == 0) {
            _ = std.c.setpgid(0, 0);
            restoreChildSignals();
            const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
            if (devnull >= 0) _ = std.c.dup2(devnull, 0);
            _ = std.c.dup2(out[1], 1);
            _ = std.c.dup2(out[1], 2);
            _ = std.c.dup2(prog[1], 3);
            const envp: [*:null]const ?[*:0]const u8 = @ptrCast(envs.items.ptr);
            const argvp: [*:null]const ?[*:0]const u8 = @ptrCast(args.ptr);
            _ = std.c.execve(args[0].?, argvp, envp);
            writeFd(2, "roc-star: cannot execute the target\n");
            std.c._exit(127);
        }
        _ = std.c.setpgid(pid, pid);
        _ = std.c.close(out[1]);
        _ = std.c.close(prog[1]);
        nonblocking(out[0]);
        nonblocking(prog[0]);
        self.* = .{ .pid = pid, .out_fd = out[0], .progress_fd = prog[0], .started_ns = nowNs() };
        track(pid);
    }

    pub fn addFds(self: *const Job, out: *std.ArrayList(c_int), gpa: std.mem.Allocator) void {
        if (self.out_fd >= 0) out.append(gpa, self.out_fd) catch {};
        if (self.progress_fd >= 0) out.append(gpa, self.progress_fd) catch {};
    }

    fn drain(gpa: std.mem.Allocator, fd: *c_int, buf: *std.ArrayList(u8), cap: usize) void {
        if (fd.* < 0) return;
        var chunk: [16384]u8 = undefined;
        while (true) {
            const n = std.c.read(fd.*, &chunk, chunk.len);
            if (n > 0) {
                buf.appendSlice(gpa, chunk[0..@intCast(n)]) catch {};
                if (buf.items.len > cap) {
                    const drop = buf.items.len - cap / 2;
                    std.mem.copyForwards(u8, buf.items[0 .. buf.items.len - drop], buf.items[drop..]);
                    buf.items.len -= drop;
                }
                continue;
            }
            if (n < 0) {
                const e = std.c.errno(n);
                if (e == .INTR) continue;
                if (e == .AGAIN) return;
            }
            _ = std.c.close(fd.*);
            fd.* = -1;
            return;
        }
    }

    /// Read what the pipes hold, enforce the deadline, and reap the child
    /// once it has exited and its pipes are closed.
    pub fn poll(self: *Job, gpa: std.mem.Allocator) void {
        if (self.pid == 0 or self.status != null) return;
        drain(gpa, &self.out_fd, &self.out, self.out_cap);
        drain(gpa, &self.progress_fd, &self.progress, 1 << 16);
        if (nowNs() > self.deadline_ns and !self.timed_out) {
            self.timed_out = true;
            _ = std.c.kill(-self.pid, .KILL);
        }
        var status: c_int = 0;
        const r = std.c.waitpid(self.pid, &status, std.c.W.NOHANG);
        if (r == self.pid) {
            // Its group (a bench child's own per-case children) goes too.
            _ = std.c.kill(-self.pid, .KILL);
            drain(gpa, &self.out_fd, &self.out, self.out_cap);
            drain(gpa, &self.progress_fd, &self.progress, 1 << 16);
            if (self.out_fd >= 0) _ = std.c.close(self.out_fd);
            if (self.progress_fd >= 0) _ = std.c.close(self.progress_fd);
            self.out_fd = -1;
            self.progress_fd = -1;
            self.status = @bitCast(status);
            untrack(self.pid);
        } else if (r < 0 and std.c.errno(r) == .CHILD) {
            self.status = 0xff00;
            untrack(self.pid);
        }
    }

    pub fn cancel(self: *Job) void {
        if (!self.running()) return;
        self.cancelled = true;
        _ = std.c.kill(-self.pid, .KILL);
    }

    /// Kill and reap (the server is stopping).
    pub fn kill(self: *Job, gpa: std.mem.Allocator) void {
        if (!self.running()) return;
        _ = std.c.kill(-self.pid, .KILL);
        var status: c_int = 0;
        _ = std.c.waitpid(self.pid, &status, 0);
        self.status = @bitCast(status);
        self.cancelled = true;
        if (self.out_fd >= 0) _ = std.c.close(self.out_fd);
        if (self.progress_fd >= 0) _ = std.c.close(self.progress_fd);
        self.out_fd = -1;
        self.progress_fd = -1;
        untrack(self.pid);
        _ = gpa;
    }

    pub fn deinit(self: *Job, gpa: std.mem.Allocator) void {
        self.kill(gpa);
        self.out.deinit(gpa);
        self.progress.deinit(gpa);
    }
};

/// A child must not run the server's Ctrl-C handler.
fn restoreChildSignals() void {
    var dfl: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.DFL }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&dfl.mask);
    _ = std.c.sigaction(.INT, &dfl, null);
    _ = std.c.sigaction(.TERM, &dfl, null);
    _ = std.c.sigaction(.PIPE, &dfl, null);
}

// ---------------------------------------------------------------------------
// Sockets (libc; the host keeps away from std.Io networking)

const AF_INET = std.c.AF.INET;
const SOCK_STREAM = std.c.SOCK.STREAM;
const SOL_SOCKET = std.c.SOL.SOCKET;

var stop_requested: bool = false;

/// The first Ctrl-C stops the loop at its next turn; a second one kills
/// every job's process group and exits at once.
fn onSignal(_: std.c.SIG) callconv(.c) void {
    if (@atomicRmw(bool, &stop_requested, .Xchg, true, .acq_rel)) {
        killGroups();
        std.c._exit(130);
    }
}

fn installSignals() void {
    var action: std.c.Sigaction = .{ .handler = .{ .handler = &onSignal }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&action.mask);
    // No SA_RESTART: poll returns EINTR and the loop sees the flag.
    _ = std.c.sigaction(.INT, &action, null);
    _ = std.c.sigaction(.TERM, &action, null);
    _ = std.c.sigaction(.HUP, &action, null);
    var ignore: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.IGN }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&ignore.mask);
    // A browser closing a connection mid-answer must not kill the target.
    _ = std.c.sigaction(.PIPE, &ignore, null);
}

fn listenOn(port: u16) ?c_int {
    const fd = std.c.socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return null;
    _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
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
    _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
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

/// Open `url` in the default browser: `open` on macOS, `xdg-open` elsewhere.
fn openBrowser(url: [:0]const u8) void {
    const opener: [:0]const u8 = if (builtin.os.tag.isDarwin()) "/usr/bin/open" else "xdg-open";
    const pid = std.c.fork();
    if (pid < 0) {
        print("  could not start {s}; open the URL yourself\n", .{opener});
        return;
    }
    if (pid == 0) {
        restoreChildSignals();
        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDWR });
        if (devnull >= 0) {
            _ = std.c.dup2(devnull, 0);
            _ = std.c.dup2(devnull, 1);
            _ = std.c.dup2(devnull, 2);
        }
        const argv = [_:null]?[*:0]const u8{ opener.ptr, url.ptr };
        if (builtin.os.tag.isDarwin()) {
            _ = std.c.execve(opener.ptr, &argv, environ);
        } else {
            _ = execvp(opener.ptr, &argv);
        }
        std.c._exit(127);
    }
    var status: c_int = 0;
    // `open` and `xdg-open` hand the URL over and return.
    _ = std.c.waitpid(pid, &status, 0);
    const s: u32 = @bitCast(status);
    if (!(std.c.W.IFEXITED(s) and std.c.W.EXITSTATUS(s) == 0)) print("  {s} did not open a browser; open the URL yourself\n", .{opener});
}

extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

fn randomToken(buf: *[32]u8) void {
    var bytes: [16]u8 = undefined;
    var got: usize = 0;
    const fd = std.c.open("/dev/urandom", .{ .ACCMODE = .RDONLY });
    if (fd >= 0) {
        while (got < bytes.len) {
            const n = std.c.read(fd, bytes[got..].ptr, bytes.len - got);
            if (n <= 0) break;
            got += @intCast(n);
        }
        _ = std.c.close(fd);
    }
    if (got < bytes.len) {
        print("roc-star: cannot read /dev/urandom for the server's access token\n", .{});
        std.c._exit(2);
    }
    const digits = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        buf[2 * i] = digits[b >> 4];
        buf[2 * i + 1] = digits[b & 15];
    }
}

/// Equal without an early exit, so the time taken says nothing about how
/// much of a guess matched.
fn tokenMatches(given: ?[]const u8, token: []const u8) bool {
    const g = given orelse return false;
    if (g.len != token.len) return false;
    var diff: u8 = 0;
    for (g, token) |a, b| diff |= a ^ b;
    return diff == 0;
}

// ---------------------------------------------------------------------------
// HTTP

const Conn = struct {
    fd: c_int,
    buf: std.ArrayList(u8) = .empty,
    /// When the current request's first byte arrived (0: none pending).
    started_ns: u64 = 0,
    last_ns: u64,
    /// Waiting for a `later` answer: the ticket and how to send it.
    waiting: ?struct { ticket: u32, head_only: bool, keep_alive: bool, consumed: usize } = null,
};

fn reason(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        409 => "Conflict",
        410 => "Gone",
        411 => "Length Required",
        413 => "Content Too Large",
        422 => "Unprocessable Content",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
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
        } else if (headerValue(line, token_header)) |v| {
            if (r.token != null) return .{ .bad = .{ .status = 400, .message = "more than one token" } };
            r.token = v;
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

const Server = struct {
    app: App,
    port: u16,
    token: []const u8,
    requests: u64 = 0,
};

fn handle(s: *Server, arena: std.mem.Allocator, r: Request) Response {
    const is_get = r.isGet();
    if (!hostAllowed(r.host, s.port)) return errorJson(arena, 403, "this server answers only Host 127.0.0.1:PORT or localhost:PORT");
    if (!is_get and !originAllowed(r.origin, s.port)) return errorJson(arena, 403, "cross-origin request refused");
    if (r.sec_fetch_site) |site| if (!is_get and std.mem.eql(u8, site, "cross-site")) return errorJson(arena, 403, "cross-site request refused");

    if (std.mem.startsWith(u8, r.path, "/api/")) {
        if (!tokenMatches(r.token, s.token)) return errorJson(arena, 401, "this server needs the access token in the URL the target printed (open that URL)");
        return s.app.handle(s.app.ctx, arena, r.path[5..], r);
    }
    const asset = assets.find(r.path) orelse return .{ .status = 404, .content_type = "text/plain; charset=utf-8", .body = "not found\n", .api = false };
    if (!is_get) return .{ .status = 405, .content_type = "text/plain; charset=utf-8", .body = "method not allowed\n", .api = false, .extra_headers = "Allow: GET, HEAD\r\n" };
    return .{ .content_type = asset.mime, .body = asset.gz, .gzip = true, .api = false };
}

fn logStatus(method: []const u8, target: []const u8, status: u16) void {
    // Never log the query of an API call in full; it is short anyway.
    if (status >= 400 and !std.mem.eql(u8, target, "/favicon.ico")) print("  {s} {s} -> {d}\n", .{ method, target[0..@min(target.len, 120)], status });
}

// ---------------------------------------------------------------------------
// Loop

pub fn run(app: App, options: Options) noreturn {
    const gpa = std.heap.c_allocator;
    var listener: c_int = -1;
    var port: u16 = 0;
    if (options.port) |p| {
        listener = listenOn(p) orelse {
            print("roc-star: cannot listen on 127.0.0.1:{d} (in use?)\n", .{p});
            app.shutdown(app.ctx);
            std.c._exit(2);
        };
        port = p;
    } else {
        var attempt: u16 = 0;
        while (attempt < port_attempts) : (attempt += 1) {
            if (listenOn(preferred_port + attempt)) |fd| {
                listener = fd;
                port = preferred_port + attempt;
                break;
            }
        }
        if (listener < 0) {
            print("roc-star: cannot listen on 127.0.0.1:{d}-{d}\n", .{ preferred_port, preferred_port + port_attempts - 1 });
            std.c._exit(2);
        }
    }
    installSignals();
    var token_buf: [32]u8 = undefined;
    randomToken(&token_buf);
    var server: Server = .{ .app = app, .port = port, .token = &token_buf };

    var url_buf: [128]u8 = undefined;
    const url = if (app.initial_route.len == 0)
        std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/#token={s}", .{ port, &token_buf }, 0) catch unreachable
    else
        std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/#{s}?token={s}", .{ port, app.initial_route, &token_buf }, 0) catch unreachable;
    print("\nserving {s} at\n  {s}\n", .{ app.what, url });
    if (!assets.embedded) print("  the report app is not embedded in this platform build: the page says so\n", .{});
    print("  the token in the URL is this run's access key: only a page opened with it can use the server\n", .{});
    print("  Ctrl-C stops the server and everything it started\n", .{});
    if (options.open_browser) openBrowser(url);

    var conns: std.ArrayList(Conn) = .empty;
    var pollfds: std.ArrayList(std.c.pollfd) = .empty;
    var job_fds: std.ArrayList(c_int) = .empty;
    var request_arena: std.heap.ArenaAllocator = .init(gpa);
    var chunk: [16384]u8 = undefined;

    while (!@atomicLoad(bool, &stop_requested, .acquire)) {
        pollfds.clearRetainingCapacity();
        job_fds.clearRetainingCapacity();
        pollfds.append(gpa, .{ .fd = listener, .events = std.c.POLL.IN, .revents = 0 }) catch break;
        for (conns.items) |c| pollfds.append(gpa, .{ .fd = c.fd, .events = if (c.waiting == null) std.c.POLL.IN else 0, .revents = 0 }) catch break;
        app.fds(app.ctx, &job_fds, gpa);
        for (job_fds.items) |fd| pollfds.append(gpa, .{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }) catch break;
        // Wake at least every 100 ms: a child's exit closes its pipes, but a
        // deadline or a waiting answer needs a look of its own.
        const n = std.c.poll(pollfds.items.ptr, @intCast(pollfds.items.len), 100);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            break;
        }
        app.tick(app.ctx);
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
            if (c.waiting) |w| {
                _ = request_arena.reset(.retain_capacity);
                if (app.later(app.ctx, request_arena.allocator(), w.ticket)) |response| {
                    keep = respond(c, w.head_only, w.keep_alive, response);
                    c.waiting = null;
                    const rest = c.buf.items.len - w.consumed;
                    std.mem.copyForwards(u8, c.buf.items[0..rest], c.buf.items[w.consumed..]);
                    c.buf.items.len = rest;
                    c.started_ns = if (rest > 0) nowNs() else 0;
                    c.last_ns = nowNs();
                }
            } else if (pi < pollfds.items.len and pollfds.items[pi].fd == c.fd and pollfds.items[pi].revents != 0) {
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
            }
            // Answer every complete request in the buffer (pipelining).
            while (keep and c.waiting == null and c.buf.items.len > 0) {
                _ = request_arena.reset(.retain_capacity);
                const arena = request_arena.allocator();
                switch (parseRequest(c.buf.items)) {
                    .incomplete => break,
                    .bad => |b| {
                        _ = respond(c, false, false, errorJson(arena, b.status, b.message));
                        keep = false;
                    },
                    .ok => |ok| {
                        server.requests += 1;
                        const head_only = std.mem.eql(u8, ok.request.method, "HEAD");
                        const response = handle(&server, arena, ok.request);
                        if (response.later) |ticket| {
                            c.waiting = .{ .ticket = ticket, .head_only = head_only, .keep_alive = ok.request.keep_alive, .consumed = ok.consumed };
                            break;
                        }
                        logStatus(ok.request.method, ok.request.path, response.status);
                        keep = respond(c, head_only, ok.request.keep_alive, response);
                        const rest = c.buf.items.len - ok.consumed;
                        std.mem.copyForwards(u8, c.buf.items[0..rest], c.buf.items[ok.consumed..]);
                        c.buf.items.len = rest;
                        c.started_ns = if (rest > 0) nowNs() else 0;
                        c.last_ns = nowNs();
                    },
                }
            }
            if (keep and c.waiting == null) {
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
    }
    app.shutdown(app.ctx);
    killGroups();
    for (conns.items) |c| _ = std.c.close(c.fd);
    _ = std.c.close(listener);
    print("\nstopped serving ({d} requests); nothing it started is still running\n", .{server.requests});
    std.c._exit(0);
}

fn napMs(ms: u64) void {
    const ts: std.c.timespec = .{ .sec = 0, .nsec = @intCast(ms * std.time.ns_per_ms) };
    _ = std.c.nanosleep(&ts, null);
}

test "request parsing" {
    const r = parseRequest("GET /api/input?name=a%2Fb HTTP/1.1\r\nHost: 127.0.0.1:8270\r\nX-Roc-Star-Token: abc\r\nConnection: close\r\n\r\n");
    try std.testing.expect(r == .ok);
    try std.testing.expectEqualStrings("/api/input", r.ok.request.path);
    try std.testing.expectEqualStrings("abc", r.ok.request.token.?);
    try std.testing.expect(!r.ok.request.keep_alive);
    try std.testing.expect(parseRequest("GET / HTTP/1.1\r\nHost: x") == .incomplete);
    try std.testing.expect(parseRequest("GET / HTTP/2\r\n\r\n") == .bad);
    try std.testing.expect(parseRequest("POST / HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n") == .bad);
    try std.testing.expect(parseRequest("GET / HTTP/1.1\r\nX-Roc-Star-Token: a\r\nX-Roc-Star-Token: b\r\n\r\n") == .bad);
    const post = parseRequest("POST /api/profile HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\n\r\n{}GET");
    try std.testing.expect(post == .ok);
    try std.testing.expectEqualStrings("{}", post.ok.request.body);
    try std.testing.expectEqual(@as(usize, 60), post.ok.consumed);
}

test "host, origin and token checks" {
    try std.testing.expect(hostAllowed("127.0.0.1:8270", 8270));
    try std.testing.expect(hostAllowed("LOCALHOST:8270", 8270));
    try std.testing.expect(!hostAllowed("127.0.0.1:8271", 8270));
    try std.testing.expect(!hostAllowed("evil.example:8270", 8270));
    try std.testing.expect(!hostAllowed(null, 8270));
    try std.testing.expect(originAllowed(null, 8270));
    try std.testing.expect(originAllowed("http://localhost:8270", 8270));
    try std.testing.expect(!originAllowed("http://evil.example", 8270));
    try std.testing.expect(!originAllowed("null", 8270));
    try std.testing.expect(tokenMatches("0123abcd", "0123abcd"));
    try std.testing.expect(!tokenMatches("0123abce", "0123abcd"));
    try std.testing.expect(!tokenMatches("0123abc", "0123abcd"));
    try std.testing.expect(!tokenMatches(null, "0123abcd"));
}

test "every /api/ request needs the token" {
    const Fake = struct {
        fn h(_: *anyopaque, arena: std.mem.Allocator, _: []const u8, _: Request) Response {
            return .{ .body = writeJson(arena, .{ .ok = true }) };
        }
        fn later(_: *anyopaque, _: std.mem.Allocator, _: u32) ?Response {
            return null;
        }
        fn tick(_: *anyopaque) void {}
        fn fds(_: *anyopaque, _: *std.ArrayList(c_int), _: std.mem.Allocator) void {}
    };
    var dummy: u8 = 0;
    var s: Server = .{ .app = .{ .ctx = &dummy, .handle = Fake.h, .later = Fake.later, .tick = Fake.tick, .fds = Fake.fds, .shutdown = Fake.tick, .what = "" }, .port = 8270, .token = "feedface" };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base: Request = .{ .method = "GET", .target = "/api/info", .path = "/api/info", .query = "", .host = "127.0.0.1:8270", .keep_alive = true };
    try std.testing.expectEqual(@as(u16, 401), handle(&s, arena, base).status);
    var wrong = base;
    wrong.token = "feedfacf";
    try std.testing.expectEqual(@as(u16, 401), handle(&s, arena, wrong).status);
    var right = base;
    right.token = "feedface";
    try std.testing.expectEqual(@as(u16, 200), handle(&s, arena, right).status);
    var evil = right;
    evil.method = "POST";
    evil.origin = "http://evil.example";
    try std.testing.expectEqual(@as(u16, 403), handle(&s, arena, evil).status);
    var page = base;
    page.path = "/";
    try std.testing.expectEqual(@as(u16, 200), handle(&s, arena, page).status);
}

test "percent decoding" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("a/b c", try percentDecode(arena_state.allocator(), "a%2Fb+c"));
    try std.testing.expectError(error.BadEscape, percentDecode(arena_state.allocator(), "a%2"));
}

test "a forked job's result arrives over its pipe and a cancelled one is reaped" {
    const gpa = std.testing.allocator;
    const Child = struct {
        fn write(_: *anyopaque, fd: c_int) noreturn {
            writeFd(fd, "hello from the child");
            std.c._exit(0);
        }
        fn hang(_: *anyopaque, _: c_int) noreturn {
            while (true) napMs(100);
        }
    };
    var dummy: u8 = 0;
    var job: Job = .{};
    try job.fork(Child.write, &dummy);
    var turns: usize = 0;
    while (!job.finished() and turns < 500) : (turns += 1) {
        job.poll(gpa);
        napMs(2);
    }
    try std.testing.expect(job.succeeded());
    try std.testing.expectEqualStrings("hello from the child", job.out.items);
    job.deinit(gpa);

    var hung: Job = .{};
    try hung.fork(Child.hang, &dummy);
    hung.poll(gpa);
    try std.testing.expect(hung.running());
    hung.cancel();
    turns = 0;
    while (!hung.finished() and turns < 500) : (turns += 1) {
        hung.poll(gpa);
        napMs(2);
    }
    try std.testing.expect(hung.finished() and !hung.succeeded() and hung.cancelled);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("was cancelled", hung.outcome(&buf));
    hung.deinit(gpa);
}
