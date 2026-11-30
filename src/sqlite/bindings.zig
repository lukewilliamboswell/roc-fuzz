//! C ABI subset used by the report database. The definitions match the
//! bundled SQLite amalgamation in this directory.

pub const Db = opaque {};
pub const Stmt = opaque {};
// The bind API uses a function pointer but also accepts its all-ones sentinel.
const Destructor = ?*const anyopaque;
const Authorizer = ?*const fn (?*anyopaque, c_int, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8) callconv(.c) c_int;
const ExecCallback = ?*const fn (?*anyopaque, c_int, [*c][*c]u8, [*c][*c]u8) callconv(.c) c_int;
const Progress = ?*const fn (?*anyopaque) callconv(.c) c_int;

pub const ok = 0;
pub const busy = 5;
pub const locked = 6;
pub const nomem = 7;
pub const interrupt = 9;
pub const ioerr = 10;
pub const corrupt = 11;
pub const full = 13;
pub const cantopen = 14;
pub const toobig = 18;
pub const constraint = 19;
pub const auth = 23;
pub const notadb = 26;
pub const row = 100;
pub const done = 101;

pub const integer = 1;
pub const float = 2;
pub const text = 3;
pub const blob = 4;

pub const open_readonly = 0x00000001;
pub const open_readwrite = 0x00000002;
pub const open_nofollow = 0x01000000;
pub const prepare_no_vtab = 0x04;
pub const checkpoint_truncate = 3;
pub const utf8 = 1;
pub const transient: Destructor = @ptrFromInt(~@as(usize, 0));

pub const limit_length = 0;
pub const limit_sql_length = 1;
pub const limit_column = 2;
pub const limit_expr_depth = 3;
pub const limit_compound_select = 4;
pub const limit_vdbe_ops = 5;
pub const limit_attached = 7;

pub const deny = 1;
pub const read = 20;
pub const select = 21;
pub const function = 31;
pub const recursive = 33;

pub extern "c" fn sqlite3_open_v2([*:0]const u8, *?*Db, c_int, ?[*:0]const u8) c_int;
pub extern "c" fn sqlite3_close_v2(*Db) c_int;
pub extern "c" fn sqlite3_busy_timeout(*Db, c_int) c_int;
pub extern "c" fn sqlite3_errmsg(*Db) [*:0]const u8;
pub extern "c" fn sqlite3_exec(*Db, [*:0]const u8, ExecCallback, ?*anyopaque, ?*[*c]u8) c_int;
pub extern "c" fn sqlite3_prepare_v3(*Db, [*:0]const u8, c_int, c_uint, *?*Stmt, ?*[*:0]const u8) c_int;
pub extern "c" fn sqlite3_step(*Stmt) c_int;
pub extern "c" fn sqlite3_finalize(*Stmt) c_int;
pub extern "c" fn sqlite3_reset(*Stmt) c_int;
pub extern "c" fn sqlite3_clear_bindings(*Stmt) c_int;
pub extern "c" fn sqlite3_bind_parameter_count(*Stmt) c_int;
pub extern "c" fn sqlite3_bind_int64(*Stmt, c_int, i64) c_int;
pub extern "c" fn sqlite3_bind_double(*Stmt, c_int, f64) c_int;
pub extern "c" fn sqlite3_bind_text64(*Stmt, c_int, [*]const u8, u64, Destructor, u8) c_int;
pub extern "c" fn sqlite3_bind_blob64(*Stmt, c_int, [*]const u8, u64, Destructor) c_int;
pub extern "c" fn sqlite3_bind_null(*Stmt, c_int) c_int;
pub extern "c" fn sqlite3_column_count(*Stmt) c_int;
pub extern "c" fn sqlite3_column_name(*Stmt, c_int) ?[*:0]const u8;
pub extern "c" fn sqlite3_column_type(*Stmt, c_int) c_int;
pub extern "c" fn sqlite3_column_int64(*Stmt, c_int) i64;
pub extern "c" fn sqlite3_column_double(*Stmt, c_int) f64;
pub extern "c" fn sqlite3_column_text(*Stmt, c_int) ?[*]const u8;
pub extern "c" fn sqlite3_column_blob(*Stmt, c_int) ?[*]const u8;
pub extern "c" fn sqlite3_column_bytes(*Stmt, c_int) c_int;
pub extern "c" fn sqlite3_last_insert_rowid(*Db) i64;
pub extern "c" fn sqlite3_wal_checkpoint_v2(*Db, ?[*:0]const u8, c_int, ?*c_int, ?*c_int) c_int;
pub extern "c" fn sqlite3_set_authorizer(*Db, Authorizer, ?*anyopaque) c_int;
pub extern "c" fn sqlite3_progress_handler(*Db, c_int, Progress, ?*anyopaque) void;
pub extern "c" fn sqlite3_stmt_readonly(*Stmt) c_int;
pub extern "c" fn sqlite3_limit(*Db, c_int, c_int) c_int;
