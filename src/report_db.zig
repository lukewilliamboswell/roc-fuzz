//! The suite supervisor owns the writer. HTTP requests open separate readers,
//! which see the most recently committed snapshot while a target is running.
const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("sqlite/bindings.zig");

pub const schema_version = "roc-star-db/2";
pub const supported_read_versions = [_][]const u8{ "roc-star-db/1", schema_version };
pub const Error = error{
    DatabaseExists,
    DatabaseOpen,
    DatabaseBusy,
    DatabaseConstraint,
    DatabaseIo,
    DatabaseCorrupt,
    UnsupportedSchema,
    Sql,
    InvalidQuery,
    QueryTimeout,
    ResultTooLarge,
    OutOfMemory,
};

pub const Value = union(enum) {
    null_value,
    integer: i64,
    real: f64,
    text: []const u8,
    blob: []const u8,
};

pub const Database = struct {
    handle: *sqlite.Db,
    read_only: bool,

    /// Reserve a new file without replacing a previous suite's results.
    pub fn create(path: [:0]const u8) Error!Database {
        if (path.len == 0 or path[path.len - 1] == '/' or
            std.mem.eql(u8, path, ":memory:") or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.DatabaseOpen;

        // A symlink in a parent is normal on macOS (/tmp, /var). Resolve
        // directories before asking SQLite to reject links in the filename.
        const allocator = std.heap.c_allocator;
        const parent = try allocator.dupeSentinel(u8, std.fs.path.dirname(path) orelse ".", 0);
        defer allocator.free(parent);
        var resolved_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = std.c.realpath(parent, &resolved_buffer) orelse return error.DatabaseOpen;
        const destination = try std.fs.path.joinZ(allocator, &.{ std.mem.span(resolved), std.fs.path.basename(path) });
        defer allocator.free(destination);
        const fd = std.c.open(destination.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c_uint, 0o600));
        if (fd < 0) return switch (std.c.errno(fd)) {
            .EXIST => error.DatabaseExists,
            else => error.DatabaseOpen,
        };
        _ = std.c.close(fd);
        errdefer _ = std.c.unlink(destination.ptr);

        const db = try open(destination, sqlite.open_readwrite | sqlite.open_nofollow);
        errdefer db.close();
        try db.exec("PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL;");
        try db.setJournalMode("PRAGMA journal_mode=WAL", "wal");
        try db.exec("BEGIN IMMEDIATE");
        errdefer db.exec("ROLLBACK") catch {};
        try db.exec(@embedFile("report_schema.sql"));
        try db.run(
            \\INSERT INTO run_meta (
            \\  id, schema_version, started_at_utc, status, command, os, arch, abi,
            \\  headline_metric, counter_backend, counter_scope
            \\) VALUES (
            \\  1, ?, strftime('%Y-%m-%dT%H:%M:%fZ', 'now'), 'running', 'suite', ?, ?, ?, 'ns', 'none', 'none'
            \\)
        , .{ schema_version, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), @tagName(builtin.abi) });
        try db.exec("COMMIT");
        return db;
    }

    /// Append probes to a suite whose original writer has finished.
    pub fn openProbeWriter(path: [:0]const u8) Error!Database {
        const db = try open(path, sqlite.open_readwrite);
        errdefer db.close();
        {
            const stmt = try db.prepare("SELECT schema_version FROM run_meta WHERE id=1 AND finished_at_utc IS NOT NULL");
            defer stmt.finalize();
            if (try stmt.step() != .row) return error.DatabaseBusy;
            const version = stmt.column(0);
            if (version != .text or !std.mem.eql(u8, version.text, schema_version)) return error.UnsupportedSchema;
        }
        try db.exec("PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL;");
        try db.setJournalMode("PRAGMA journal_mode=WAL", "wal");
        return db;
    }

    pub fn openReadOnly(path: [:0]const u8) Error!Database {
        const db = try open(path, sqlite.open_readonly);
        errdefer db.close();
        try db.exec("PRAGMA query_only=ON;");
        const stmt = db.prepare("SELECT schema_version FROM run_meta WHERE id=1") catch |err| switch (err) {
            error.Sql => return error.UnsupportedSchema,
            else => return err,
        };
        defer stmt.finalize();
        if (try stmt.step() != .row) return error.UnsupportedSchema;
        const version = stmt.column(0);
        const supported = for (supported_read_versions) |accepted| {
            if (version == .text and std.mem.eql(u8, version.text, accepted)) break true;
        } else false;
        if (!supported) return error.UnsupportedSchema;
        return db;
    }

    fn open(path: [:0]const u8, mode: c_int) Error!Database {
        var handle: ?*sqlite.Db = null;
        const rc = sqlite.sqlite3_open_v2(path, &handle, mode, null);
        errdefer if (handle) |db| {
            _ = sqlite.sqlite3_close_v2(db);
        };
        try check(rc);
        const db: Database = .{ .handle = handle orelse return error.DatabaseOpen, .read_only = mode == sqlite.open_readonly };
        try check(sqlite.sqlite3_busy_timeout(db.handle, if (db.read_only) 200 else 2000));
        try db.exec("PRAGMA trusted_schema=OFF;");
        _ = sqlite.sqlite3_limit(db.handle, sqlite.limit_attached, 0);
        return db;
    }

    pub fn close(self: Database) void {
        _ = sqlite.sqlite3_close_v2(self.handle);
    }

    /// Call after committing the final run status and closing live readers.
    pub fn finish(self: Database) Error!void {
        try check(sqlite.sqlite3_wal_checkpoint_v2(self.handle, null, sqlite.checkpoint_truncate, null, null));
        try self.setJournalMode("PRAGMA journal_mode=DELETE", "delete");
    }

    fn setJournalMode(self: Database, sql: [:0]const u8, desired: []const u8) Error!void {
        const stmt = try self.prepare(sql);
        defer stmt.finalize();
        if (try stmt.step() != .row) return error.DatabaseIo;
        const mode = stmt.column(0);
        if (mode != .text or !std.mem.eql(u8, mode.text, desired)) return error.DatabaseBusy;
        if (try stmt.step() != .done) return error.DatabaseIo;
    }

    pub fn message(self: Database) [:0]const u8 {
        return std.mem.span(sqlite.sqlite3_errmsg(self.handle));
    }

    pub fn exec(self: Database, sql: [:0]const u8) Error!void {
        try check(sqlite.sqlite3_exec(self.handle, sql, null, null, null));
    }

    pub fn prepare(self: Database, sql: [:0]const u8) Error!Statement {
        return self.compile(sql, 0, null);
    }

    /// Use a dedicated read-only connection for an Observatory request.
    /// The statement owns the authorizer and deadline until it is finalized.
    pub fn prepareUserQuery(self: Database, sql: [:0]const u8) Error!Statement {
        if (!self.read_only or sql.len > 64 * 1024 or std.mem.indexOfScalar(u8, sql, 0) != null) return error.InvalidQuery;
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_length, 4 * 1024 * 1024);
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_sql_length, 64 * 1024);
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_column, 128);
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_expr_depth, 100);
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_compound_select, 32);
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_vdbe_ops, 100000);

        try check(sqlite.sqlite3_set_authorizer(self.handle, permitQuery, null));
        const deadline = monotonicMs() + 2000;
        sqlite.sqlite3_progress_handler(self.handle, 1000, queryProgress, @ptrFromInt(deadline));

        var tail: [*:0]const u8 = undefined;
        var stmt = self.compile(sql, sqlite.prepare_no_vtab, &tail) catch |err| {
            releaseQueryControls(self.handle);
            return err;
        };
        stmt.query_db = self.handle;
        errdefer stmt.finalize();

        if (sqlite.sqlite3_stmt_readonly(stmt.handle) == 0 or stmt.columns() == 0 or
            sqlite.sqlite3_bind_parameter_count(stmt.handle) != 0) return error.InvalidQuery;

        // SQLite consumes comments and separators. Compiling the tail yields
        // no statement for trivia and catches any second SQL statement.
        var extra: ?*sqlite.Stmt = null;
        const rc = sqlite.sqlite3_prepare_v3(self.handle, tail, -1, sqlite.prepare_no_vtab, &extra, null);
        if (extra) |second| {
            _ = sqlite.sqlite3_finalize(second);
            return error.InvalidQuery;
        }
        try check(rc);
        return stmt;
    }

    fn compile(self: Database, sql: [:0]const u8, flags: c_uint, tail: ?*[*:0]const u8) Error!Statement {
        var handle: ?*sqlite.Stmt = null;
        try check(sqlite.sqlite3_prepare_v3(self.handle, sql, -1, flags, &handle, tail));
        return .{ .handle = handle orelse return error.InvalidQuery };
    }

    pub fn lastInsertRowId(self: Database) i64 {
        return sqlite.sqlite3_last_insert_rowid(self.handle);
    }

    /// Bind one value per SQL parameter and execute a statement with no rows.
    pub fn run(self: Database, sql: [:0]const u8, values: anytype) Error!void {
        const stmt = try self.prepare(sql);
        defer stmt.finalize();
        if (sqlite.sqlite3_bind_parameter_count(stmt.handle) != values.len) return error.Sql;
        inline for (values, 1..) |value, index| try stmt.bind(index, value);
        if (try stmt.step() != .done) return error.Sql;
    }

    pub fn storeWitness(self: Database, raw: []const u8, shown: ?[]const u8) Error!i64 {
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        const stmt = try self.prepare(
            \\INSERT INTO witnesses(sha256, byte_len, raw_bytes, shown_text) VALUES (?, ?, ?, ?)
            \\ON CONFLICT(sha256) DO UPDATE SET shown_text=coalesce(witnesses.shown_text,excluded.shown_text)
            \\RETURNING witness_id
        );
        defer stmt.finalize();
        try stmt.bindText(1, &hex);
        try stmt.bindInt(2, @intCast(raw.len));
        try stmt.bindBlob(3, raw);
        try stmt.bind(4, shown);
        if (try stmt.step() != .row) return error.Sql;
        const id = stmt.column(0).integer;
        if (try stmt.step() != .done) return error.Sql;
        return id;
    }
};

pub const Statement = struct {
    handle: *sqlite.Stmt,
    query_db: ?*sqlite.Db = null,

    pub fn finalize(self: Statement) void {
        _ = sqlite.sqlite3_finalize(self.handle);
        if (self.query_db) |db| releaseQueryControls(db);
    }

    pub fn reset(self: Statement) Error!void {
        const rc = sqlite.sqlite3_reset(self.handle);
        try check(sqlite.sqlite3_clear_bindings(self.handle));
        try check(rc);
    }

    pub fn bind(self: Statement, index: usize, value: anytype) Error!void {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .optional => if (value) |present| try self.bind(index, present) else try self.bindNull(index),
            .int, .comptime_int => {
                const signed = std.math.cast(i64, value) orelse {
                    // Callers store values wider than SQLite INTEGER in TEXT
                    // columns, with the decimal spelling available to SQL.
                    var buffer: [40]u8 = undefined;
                    return self.bindText(index, std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
                };
                try self.bindInt(index, signed);
            },
            .float, .comptime_float => try self.bindReal(index, value),
            .bool => try self.bindInt(index, @intFromBool(value)),
            .null => try self.bindNull(index),
            .pointer, .array => try self.bindText(index, value),
            .@"union" => if (T == Value) switch (value) {
                .null_value => try self.bindNull(index),
                .integer => |v| try self.bindInt(index, v),
                .real => |v| try self.bindReal(index, v),
                .text => |v| try self.bindText(index, v),
                .blob => |v| try self.bindBlob(index, v),
            } else @compileError("unsupported SQLite parameter " ++ @typeName(T)),
            else => @compileError("unsupported SQLite parameter " ++ @typeName(T)),
        }
    }

    pub fn bindInt(self: Statement, index: usize, value: i64) Error!void {
        try check(sqlite.sqlite3_bind_int64(self.handle, @intCast(index), value));
    }

    pub fn bindReal(self: Statement, index: usize, value: f64) Error!void {
        try check(sqlite.sqlite3_bind_double(self.handle, @intCast(index), value));
    }

    pub fn bindText(self: Statement, index: usize, value: []const u8) Error!void {
        // A null pointer would bind SQL NULL even if the supplied length is zero.
        const bytes: [*]const u8 = if (value.len == 0) "" else value.ptr;
        try check(sqlite.sqlite3_bind_text64(self.handle, @intCast(index), bytes, value.len, sqlite.transient, sqlite.utf8));
    }

    pub fn bindBlob(self: Statement, index: usize, value: []const u8) Error!void {
        const bytes: [*]const u8 = if (value.len == 0) "" else value.ptr;
        try check(sqlite.sqlite3_bind_blob64(self.handle, @intCast(index), bytes, value.len, sqlite.transient));
    }

    pub fn bindNull(self: Statement, index: usize) Error!void {
        try check(sqlite.sqlite3_bind_null(self.handle, @intCast(index)));
    }

    pub fn step(self: Statement) Error!enum { row, done } {
        const rc = sqlite.sqlite3_step(self.handle);
        switch (rc) {
            sqlite.row => return .row,
            sqlite.done => return .done,
            else => {
                try check(rc);
                unreachable;
            },
        }
    }

    pub fn columns(self: Statement) usize {
        return @intCast(sqlite.sqlite3_column_count(self.handle));
    }

    pub fn columnName(self: Statement, index: usize) [:0]const u8 {
        return std.mem.span(sqlite.sqlite3_column_name(self.handle, @intCast(index)) orelse return "");
    }

    /// Text and blob slices live until the next step, reset, or finalize.
    pub fn column(self: Statement, index: usize) Value {
        const i: c_int = @intCast(index);
        switch (sqlite.sqlite3_column_type(self.handle, i)) {
            sqlite.integer => return .{ .integer = sqlite.sqlite3_column_int64(self.handle, i) },
            sqlite.float => return .{ .real = sqlite.sqlite3_column_double(self.handle, i) },
            sqlite.text => {
                const p = sqlite.sqlite3_column_text(self.handle, i) orelse return .{ .text = "" };
                return .{ .text = p[0..@intCast(sqlite.sqlite3_column_bytes(self.handle, i))] };
            },
            sqlite.blob => {
                const p = sqlite.sqlite3_column_blob(self.handle, i) orelse return .{ .blob = "" };
                return .{ .blob = p[0..@intCast(sqlite.sqlite3_column_bytes(self.handle, i))] };
            },
            else => return .null_value,
        }
    }
};

fn check(rc: c_int) Error!void {
    return switch (rc & 0xff) {
        sqlite.ok => {},
        sqlite.busy, sqlite.locked => error.DatabaseBusy,
        sqlite.nomem => error.OutOfMemory,
        sqlite.interrupt => error.QueryTimeout,
        sqlite.ioerr, sqlite.full => error.DatabaseIo,
        sqlite.corrupt, sqlite.notadb => error.DatabaseCorrupt,
        sqlite.cantopen => error.DatabaseOpen,
        sqlite.toobig => error.ResultTooLarge,
        sqlite.constraint => error.DatabaseConstraint,
        sqlite.auth => error.InvalidQuery,
        else => error.Sql,
    };
}

fn releaseQueryControls(db: *sqlite.Db) void {
    sqlite.sqlite3_progress_handler(db, 0, null, null);
    _ = sqlite.sqlite3_set_authorizer(db, null, null);
}

fn permitQuery(_: ?*anyopaque, action: c_int, _: ?[*:0]const u8, detail: ?[*:0]const u8, database: ?[*:0]const u8, _: ?[*:0]const u8) callconv(.c) c_int {
    switch (action) {
        sqlite.select, sqlite.recursive => return sqlite.ok,
        sqlite.read => {
            if (database) |name| {
                if (std.mem.eql(u8, std.mem.span(name), "main")) return sqlite.ok;
            } else if (detail) |column| {
                // SQLite annotates an unqualified table used by count(*)
                // with neither a schema name nor a column name.
                if (column[0] == 0) return sqlite.ok;
            }
        },
        sqlite.function => if (detail) |name| {
            const functions = [_][]const u8{
                "abs",         "avg",        "cast",              "char",                "coalesce",     "concat",           "count",             "dense_rank",
                "first_value", "format",     "group_concat",      "hex",                 "if",           "ifnull",           "iif",               "instr",
                "json",        "json_array", "json_array_length", "json_error_position", "json_extract", "json_group_array", "json_group_object", "json_object",
                "json_quote",  "json_type",  "json_valid",        "->",                  "->>",          "lag",              "last_value",        "lead",
                "length",      "like",       "glob",              "lower",               "ltrim",        "max",              "min",               "mod",
                "nth_value",   "ntile",      "nullif",            "octet_length",        "percent_rank", "printf",           "quote",             "rank",
                "replace",     "round",      "row_number",        "rtrim",               "sign",         "substr",           "substring",         "sum",
                "total",       "trim",       "typeof",            "unicode",             "unhex",        "upper",            "julianday",         "date",
                "datetime",    "time",       "strftime",          "unixepoch",           "zeroblob",
                // Math functions from SQLITE_ENABLE_MATH_FUNCTIONS.
                    "acos",             "acosh",             "asin",
                "asinh",       "atan",       "atan2",             "atanh",               "ceil",         "ceiling",          "cos",               "cosh",
                "degrees",     "exp",        "floor",             "ln",                  "log",          "log10",            "log2",              "pi",
                "pow",         "power",      "radians",           "sin",                 "sinh",         "sqrt",             "tan",               "tanh",
                "trunc",
            };
            for (functions) |function| {
                if (std.ascii.eqlIgnoreCase(std.mem.span(name), function)) return sqlite.ok;
            }
        },
        else => {},
    }
    return sqlite.deny;
}

fn monotonicMs() usize {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(usize, @intCast(ts.sec)) * 1000 + @as(usize, @intCast(ts.nsec)) / 1_000_000;
}

fn queryProgress(context: ?*anyopaque) callconv(.c) c_int {
    const now = monotonicMs();
    return @intFromBool(now == 0 or now >= @intFromPtr(context));
}

fn testPath(dir: std.testing.TmpDir) ![:0]u8 {
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    return std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/suite.sqlite", .{root}, 0);
}

test "a reader sees committed suite telemetry and a retired writer leaves one file" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    {
        const writer = try Database.create(path);
        defer writer.close();
        try std.testing.expectError(error.DatabaseExists, Database.create(path));
        try writer.run("INSERT INTO targets (seq_order,name,kind) VALUES (?,?,?)", .{ 1, "scaling", "bench_workload" });
        try writer.exec("BEGIN IMMEDIATE");
        try writer.run("UPDATE targets SET status='running' WHERE target_id=?", .{1});
        {
            const reader = try Database.openReadOnly(path);
            defer reader.close();
            const target = try reader.prepare("SELECT status FROM v_suite_overview");
            defer target.finalize();
            try std.testing.expectEqual(.row, try target.step());
            try std.testing.expectEqualStrings("pending", target.column(0).text);
        }
        try writer.exec("COMMIT");
        try writer.run("INSERT INTO bench_cases(target_id,case_index,label,runs,warmup_runs,wall_ns,cpu_runs,cpu_wall_ns,start_offset_ms,single_run) VALUES (1,1,'small',1,0,50,0,0,0,1)", .{});
        const sample = try writer.prepare("INSERT INTO bench_run_samples(case_id,run_idx,ns,instructions,cycles) VALUES (1,?,?,?,?)");
        defer sample.finalize();
        try sample.bindInt(1, 0);
        try sample.bindInt(2, 50);
        try sample.bindInt(3, 200);
        try sample.bindInt(4, 100);
        try std.testing.expectEqual(.done, try sample.step());
        try sample.reset();

        try writer.run("INSERT INTO bench_case_metrics(case_id,metric,n,min_val,p5,q1,median,mean,q3,p95,p99,max_val) VALUES (1,'ns',1,50,50,50,50,50,50,50,50,50)", .{});
        try writer.run("UPDATE targets SET status='verified' WHERE target_id=?", .{1});
        try writer.finish();
    }
    try std.testing.expectError(error.FileNotFound, dir.dir.access(std.testing.io, "suite.sqlite-wal", .{}));
    try std.testing.expectError(error.FileNotFound, dir.dir.access(std.testing.io, "suite.sqlite-shm", .{}));
    const reader = try Database.openReadOnly(path);
    defer reader.close();
    const report = try reader.prepare("SELECT status,ipc,effective_ghz,mad,ci_low FROM v_suite_overview JOIN v_bench_run_health USING(target_id) JOIN v_bench_case_summary USING(target_id,case_id)");
    defer report.finalize();
    try std.testing.expectEqual(.row, try report.step());
    try std.testing.expectEqualStrings("verified", report.column(0).text);
    try std.testing.expectEqual(@as(f64, 2), report.column(1).real);
    try std.testing.expectEqual(@as(f64, 2), report.column(2).real);
    try std.testing.expectEqual(Value.null_value, report.column(3));
    try std.testing.expectEqual(Value.null_value, report.column(4));
}

test "witnesses preserve raw bytes and full-width unsigned values can be stored exactly" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    const db = try Database.create(path);
    defer db.close();

    const raw = &[_]u8{ 0, 1, 255 };
    const witness_id = try db.storeWitness(raw, null);
    try std.testing.expectEqual(witness_id, try db.storeWitness(raw, "decoded"));
    try std.testing.expectEqual(witness_id, try db.storeWitness(raw, "later rendering"));
    const witness = try db.prepare("SELECT raw_bytes,shown_text FROM witnesses");
    defer witness.finalize();
    try std.testing.expectEqual(.row, try witness.step());
    try std.testing.expectEqualSlices(u8, raw, witness.column(0).blob);
    try std.testing.expectEqualStrings("decoded", witness.column(1).text);
    try std.testing.expectEqual(.done, try witness.step());

    try db.exec("CREATE TABLE exact(value TEXT NOT NULL)");
    try db.run("INSERT INTO exact VALUES(?)", .{std.math.maxInt(u64)});
    const integer = try db.prepare("SELECT value FROM exact");
    defer integer.finalize();
    try std.testing.expectEqual(.row, try integer.step());
    try std.testing.expectEqualStrings("18446744073709551615", integer.column(0).text);
}

test "Observatory prepares one bounded select and leaves subsequent reads available" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    {
        const writer = try Database.create(path);
        defer writer.close();
        try writer.finish();
    }
    const db = try Database.openReadOnly(path);
    defer db.close();
    try std.testing.expectError(error.InvalidQuery, db.prepareUserQuery(""));
    try std.testing.expectError(error.InvalidQuery, db.prepareUserQuery("CREATE TABLE new_rows(x)"));
    try std.testing.expectError(error.InvalidQuery, db.prepareUserQuery("PRAGMA writable_schema"));
    try std.testing.expectError(error.InvalidQuery, db.prepareUserQuery("SELECT 1; SELECT 2"));
    try std.testing.expectError(error.InvalidQuery, db.prepareUserQuery("SELECT ?"));
    {
        const stmt = try db.prepareUserQuery("SELECT schema_version AS version FROM run_meta; -- report contract");
        defer stmt.finalize();
        try std.testing.expectEqual(@as(usize, 1), stmt.columns());
        try std.testing.expectEqualStrings("version", stmt.columnName(0));
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqualStrings(schema_version, stmt.column(0).text);
    }
    try db.exec("BEGIN");
    try db.exec("ROLLBACK");

    {
        const count = try db.prepareUserQuery("SELECT count(*) FROM run_meta");
        defer count.finalize();
        try std.testing.expectEqual(.row, try count.step());
        try std.testing.expectEqual(@as(i64, 1), count.column(0).integer);
    }

    const heavy = try db.prepareUserQuery("WITH RECURSIVE series(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM series WHERE n<1000000000) SELECT sum(n) FROM series");
    defer heavy.finalize();
    try std.testing.expectError(error.QueryTimeout, heavy.step());
}

test "a writer exiting mid-transaction leaves committed telemetry readable" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        const writer = Database.create(path) catch std.c._exit(1);
        writer.exec("INSERT INTO targets(seq_order,name,kind,status) VALUES(1,'finished','fuzz','verified')") catch std.c._exit(2);
        writer.exec("BEGIN IMMEDIATE") catch std.c._exit(3);
        writer.exec("INSERT INTO targets(seq_order,name,kind,status) VALUES(2,'partial','model_explore','running')") catch std.c._exit(4);
        // Bypass SQLite close and checkpoint, as when the writer is killed.
        std.c._exit(0);
    }
    var status: c_int = 0;
    while (true) {
        const waited = std.c.waitpid(pid, &status, 0);
        if (waited == pid) break;
        if (std.c.errno(waited) != .INTR) return error.WaitFailed;
    }
    try std.testing.expect(std.c.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u8, 0), std.c.W.EXITSTATUS(@bitCast(status)));
    try dir.dir.access(std.testing.io, "suite.sqlite-wal", .{});

    const db = try Database.openReadOnly(path);
    defer db.close();
    const targets = try db.prepare("SELECT name, status FROM v_suite_overview");
    defer targets.finalize();
    try std.testing.expectEqual(.row, try targets.step());
    try std.testing.expectEqualStrings("finished", targets.column(0).text);
    try std.testing.expectEqualStrings("verified", targets.column(1).text);
    try std.testing.expectEqual(.done, try targets.step());
}

test "normal directory aliases work without replacing an existing database" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const allocator = std.testing.allocator;
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const root_z = try allocator.dupeSentinel(u8, root, 0);
    defer allocator.free(root_z);
    const alias = try std.fs.path.joinZ(allocator, &.{ root, "alias" });
    defer allocator.free(alias);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(root_z, alias));
    defer _ = std.c.unlink(alias);
    const path = try std.fs.path.joinZ(allocator, &.{ alias, "suite.sqlite" });
    defer allocator.free(path);
    {
        const writer = try Database.create(path);
        defer writer.close();
        try std.testing.expectError(error.DatabaseExists, Database.create(path));
        try writer.finish();
    }
    const reader = try Database.openReadOnly(path);
    defer reader.close();
    try dir.dir.access(std.testing.io, "suite.sqlite", .{});
}

test "an invalid Solve claim records the problem with unavailable solver metrics" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    const db = try Database.create(path);
    defer db.close();
    try db.exec("INSERT INTO targets(seq_order,name,kind) VALUES(1,'bad-range','solve')");
    try db.run(
        "INSERT INTO solve_claims(target_id,name,query_kind,verdict,conflict_budget,error_message) VALUES(1,'bad-range','prove','Problem',?,'BadRange')",
        .{std.math.maxInt(u64)},
    );
    const claim = try db.prepare("SELECT verdict,conflict_budget,clauses,budget_pct FROM v_solve_pressure");
    defer claim.finalize();
    try std.testing.expectEqual(.row, try claim.step());
    try std.testing.expectEqualStrings("Problem", claim.column(0).text);
    try std.testing.expectEqualStrings("18446744073709551615", claim.column(1).text);
    try std.testing.expectEqual(Value.null_value, claim.column(2));
    try std.testing.expectEqual(Value.null_value, claim.column(3));
}

fn createRawSqlite(path: [:0]const u8) !Database {
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c_uint, 0o600));
    if (fd < 0) return error.DatabaseOpen;
    _ = std.c.close(fd);
    return Database.open(path, sqlite.open_readwrite);
}

test "openReadOnly accepts both roc-star-db/1 and roc-star-db/2 and rejects unknown versions" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const allocator = std.testing.allocator;
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);

    const v1_path = try std.fs.path.joinZ(allocator, &.{ root, "v1.sqlite" });
    defer allocator.free(v1_path);
    {
        const v1 = try createRawSqlite(v1_path);
        defer v1.close();
        try v1.exec(
            \\CREATE TABLE run_meta (id INTEGER PRIMARY KEY CHECK (id = 1), schema_version TEXT NOT NULL);
            \\INSERT INTO run_meta (id, schema_version) VALUES (1, 'roc-star-db/1');
        );
    }
    {
        const reader = try Database.openReadOnly(v1_path);
        defer reader.close();
        const stmt = try reader.prepare("SELECT schema_version FROM run_meta WHERE id=1");
        defer stmt.finalize();
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqualStrings("roc-star-db/1", stmt.column(0).text);
    }

    const bad_path = try std.fs.path.joinZ(allocator, &.{ root, "v99.sqlite" });
    defer allocator.free(bad_path);
    {
        const bad = try createRawSqlite(bad_path);
        defer bad.close();
        try bad.exec(
            \\CREATE TABLE run_meta (id INTEGER PRIMARY KEY CHECK (id = 1), schema_version TEXT NOT NULL);
            \\INSERT INTO run_meta (id, schema_version) VALUES (1, 'roc-star-db/99');
        );
    }
    try std.testing.expectError(error.UnsupportedSchema, Database.openReadOnly(bad_path));
}

test "v2 schema views query cleanly over mutant, solve, model, fuzz, and bench data" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    const db = try Database.create(path);
    defer db.close();

    try db.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status,trust_level,validity_json) VALUES
        \\  (1,1,'my-solve','solve','finding','caveat',NULL),
        \\  (2,2,'my-model','model_explore','verified','full',NULL),
        \\  (3,3,'my-mutants','model_mutants','finding','full',NULL),
        \\  (4,4,'my-fuzz','fuzz','inconclusive','caveat',NULL),
        \\  (5,5,'my-bench','bench_workload','verified','caveat','{"machine_busy":false,"sentinel_drift":0.09}');
        \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,clauses,conflicts,conflict_budget,vacuous,expect_mode) VALUES
        \\  (1,1,'c1','prove_when','Vacuous',50,10,1000,1,'Satisfiable');
        \\INSERT INTO solve_blast_ops(claim_id,op_name,width_bits,op_count,clauses_added) VALUES
        \\  (1,'times',64,1,40);
        \\INSERT INTO solve_eval_nodes(claim_id,solution_index,node_id,parent_node_id,label,op_name,defined,is_fault_origin) VALUES
        \\  (1,0,1,NULL,'guard','eq',1,1);
        \\INSERT INTO model_runs(target_id,mode,verdict,extent,total_states,total_steps) VALUES
        \\  (2,'bfs_search','Holds','Exhausted',4,8);
        \\INSERT INTO model_events(target_id,event_name,times_enabled,times_taken,times_disabled,self_loops,rules_violated_json,rules_reached_json) VALUES
        \\  (2,'Unused',0,0,4,0,'[]','[]');
        \\INSERT INTO mutant_summaries(target_id,mode,baseline_ok,total_mutants,killed_mutants,survived_mutants,mutation_score_pct) VALUES
        \\  (3,'model_mutants',1,2,1,1,50.0);
        \\INSERT INTO mutant_results(target_id,slot,name,outcome,kill_kind) VALUES
        \\  (3,1,'m1','Killed','Violated'),
        \\  (3,2,'m2','Survived','Survived');
        \\INSERT INTO worker_notes(target_id,severity,code,trust_level,message) VALUES
        \\  (4,'caveat','high_rejection_rate','caveat','95% inputs rejected');
        \\INSERT INTO fuzz_goals(target_id,name,required,reached,hit_inputs) VALUES
        \\  (4,'rare-corner',1,0,0);
    );

    const reader = try Database.openReadOnly(path);
    defer reader.close();

    const score = try reader.prepareUserQuery("SELECT total_mutants,killed_mutants,survived_mutants,mutation_score_pct FROM v_spec_mutation_score");
    defer score.finalize();
    try std.testing.expectEqual(.row, try score.step());
    try std.testing.expectEqual(@as(i64, 2), score.column(0).integer);
    try std.testing.expectEqual(@as(i64, 1), score.column(1).integer);
    try std.testing.expectEqual(@as(i64, 1), score.column(2).integer);
    try std.testing.expectEqual(@as(f64, 50.0), score.column(3).real);

    const mutants_view = try reader.prepareUserQuery("SELECT mutant_name,outcome FROM spec_mutants ORDER BY slot");
    defer mutants_view.finalize();
    try std.testing.expectEqual(.row, try mutants_view.step());
    try std.testing.expectEqualStrings("m1", mutants_view.column(0).text);
    try std.testing.expectEqualStrings("Killed", mutants_view.column(1).text);

    const bottlenecks = try reader.prepareUserQuery("SELECT top_op_name,clause_share_pct,fault_label FROM v_solve_bottlenecks");
    defer bottlenecks.finalize();
    try std.testing.expectEqual(.row, try bottlenecks.step());
    try std.testing.expectEqualStrings("times", bottlenecks.column(0).text);
    try std.testing.expectEqual(@as(f64, 80.0), bottlenecks.column(1).real);
    try std.testing.expectEqualStrings("guard", bottlenecks.column(2).text);

    const model_diag = try reader.prepareUserQuery("SELECT dead_events_json FROM v_model_diagnostics");
    defer model_diag.finalize();
    try std.testing.expectEqual(.row, try model_diag.step());
    try std.testing.expectEqualStrings("[\"Unused\"]", model_diag.column(0).text);

    const fuzz_health = try reader.prepareUserQuery("SELECT unreached_goals,unreached_goal_names_json FROM v_fuzz_health");
    defer fuzz_health.finalize();
    try std.testing.expectEqual(.row, try fuzz_health.step());
    try std.testing.expectEqual(@as(i64, 1), fuzz_health.column(0).integer);
    try std.testing.expectEqualStrings("[\"rare-corner\"]", fuzz_health.column(1).text);

    const bench_health = try reader.prepareUserQuery("SELECT sentinel_drift FROM v_bench_health");
    defer bench_health.finalize();
    try std.testing.expectEqual(.row, try bench_health.step());
    try std.testing.expectEqual(@as(f64, 0.09), bench_health.column(0).real);

    const queue = try reader.prepareUserQuery("SELECT target_name,repair_class,failure_mode FROM v_repair_queue ORDER BY seq_order");
    defer queue.finalize();
    try std.testing.expectEqual(.row, try queue.step());
    try std.testing.expectEqualStrings("my-solve", queue.column(0).text);
    try std.testing.expectEqualStrings("spec_or_invariant_defect", queue.column(1).text);
    try std.testing.expectEqualStrings("Vacuous", queue.column(2).text);
    try std.testing.expectEqual(.row, try queue.step());
    try std.testing.expectEqualStrings("my-model", queue.column(0).text);
    try std.testing.expectEqualStrings("spec_or_invariant_defect", queue.column(1).text);
    try std.testing.expectEqual(.row, try queue.step());
    try std.testing.expectEqualStrings("my-mutants", queue.column(0).text);
    try std.testing.expectEqualStrings("spec_or_invariant_defect", queue.column(1).text);
    try std.testing.expectEqualStrings("survived_mutants", queue.column(2).text);
    try std.testing.expectEqual(.row, try queue.step());
    try std.testing.expectEqualStrings("my-fuzz", queue.column(0).text);
    try std.testing.expectEqualStrings("search_or_generator_blind_spot", queue.column(1).text);
    try std.testing.expectEqual(.row, try queue.step());
    try std.testing.expectEqualStrings("my-bench", queue.column(0).text);
    try std.testing.expectEqualStrings("artifact_or_environment_drift", queue.column(1).text);
    try std.testing.expectEqual(.done, try queue.step());
}
