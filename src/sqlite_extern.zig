//! Direct Zig C-ABI extern declarations for SQLite3 (zero @cImport overhead).

pub const sqlite3 = opaque {};
pub const sqlite3_stmt = opaque {};
pub const sqlite3_destructor_type = ?*const fn (?*anyopaque) callconv(.c) void;

pub const SQLITE_OK: c_int = 0;
pub const SQLITE_READONLY: c_int = 8;
pub const SQLITE_ROW: c_int = 100;
pub const SQLITE_DONE: c_int = 101;

pub const SQLITE_INTEGER: c_int = 1;
pub const SQLITE_FLOAT: c_int = 2;
pub const SQLITE_TEXT: c_int = 3;
pub const SQLITE_BLOB: c_int = 4;
pub const SQLITE_NULL: c_int = 5;

pub const SQLITE_OPEN_READONLY: c_int = 0x00000001;
pub const SQLITE_OPEN_READWRITE: c_int = 0x00000002;
pub const SQLITE_OPEN_CREATE: c_int = 0x00000004;
pub const SQLITE_OPEN_URI: c_int = 0x00000040;
pub const SQLITE_OPEN_FULLMUTEX: c_int = 0x00010000;

pub const SQLITE_CHECKPOINT_TRUNCATE: c_int = 3;

pub extern "c" fn sqlite3_open_v2(filename: [*:0]const u8, ppDb: *?*sqlite3, flags: c_int, zVfs: ?[*:0]const u8) c_int;
pub extern "c" fn sqlite3_close_v2(db: *sqlite3) c_int;
pub extern "c" fn sqlite3_busy_timeout(db: *sqlite3, ms: c_int) c_int;
pub extern "c" fn sqlite3_errmsg(db: *sqlite3) ?[*:0]const u8;
pub extern "c" fn sqlite3_free(ptr: ?*anyopaque) void;
pub extern "c" fn sqlite3_exec(db: *sqlite3, sql: [*:0]const u8, cb: ?*const anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
pub extern "c" fn sqlite3_get_autocommit(db: *sqlite3) c_int;
pub extern "c" fn sqlite3_changes64(db: *sqlite3) i64;
pub extern "c" fn sqlite3_last_insert_rowid(db: *sqlite3) i64;
pub extern "c" fn sqlite3_wal_checkpoint_v2(db: *sqlite3, zDb: ?[*:0]const u8, eMode: c_int, pnLog: ?*c_int, pnCkpt: ?*c_int) c_int;

pub extern "c" fn sqlite3_prepare_v2(db: *sqlite3, zSql: [*:0]const u8, nByte: c_int, ppStmt: *?*sqlite3_stmt, pzTail: ?*?[*:0]const u8) c_int;
pub extern "c" fn sqlite3_stmt_readonly(pStmt: *sqlite3_stmt) c_int;
pub extern "c" fn sqlite3_finalize(pStmt: *sqlite3_stmt) c_int;
pub extern "c" fn sqlite3_reset(pStmt: *sqlite3_stmt) c_int;
pub extern "c" fn sqlite3_clear_bindings(pStmt: *sqlite3_stmt) c_int;
pub extern "c" fn sqlite3_step(pStmt: *sqlite3_stmt) c_int;

pub extern "c" fn sqlite3_bind_null(pStmt: *sqlite3_stmt, idx: c_int) c_int;
pub extern "c" fn sqlite3_bind_int64(pStmt: *sqlite3_stmt, idx: c_int, val: i64) c_int;
pub extern "c" fn sqlite3_bind_double(pStmt: *sqlite3_stmt, idx: c_int, val: f64) c_int;
pub extern "c" fn sqlite3_bind_text(pStmt: *sqlite3_stmt, idx: c_int, text: [*:0]const u8, n: c_int, dtor: sqlite3_destructor_type) c_int;
pub extern "c" fn sqlite3_bind_blob64(pStmt: *sqlite3_stmt, idx: c_int, data: ?*const anyopaque, n: u64, dtor: sqlite3_destructor_type) c_int;

pub extern "c" fn sqlite3_column_count(pStmt: *sqlite3_stmt) c_int;
pub extern "c" fn sqlite3_column_type(pStmt: *sqlite3_stmt, iCol: c_int) c_int;
pub extern "c" fn sqlite3_column_name(pStmt: *sqlite3_stmt, iCol: c_int) ?[*:0]const u8;
pub extern "c" fn sqlite3_column_int64(pStmt: *sqlite3_stmt, iCol: c_int) i64;
pub extern "c" fn sqlite3_column_double(pStmt: *sqlite3_stmt, iCol: c_int) f64;
pub extern "c" fn sqlite3_column_text(pStmt: *sqlite3_stmt, iCol: c_int) ?[*]const u8;
pub extern "c" fn sqlite3_column_blob(pStmt: *sqlite3_stmt, iCol: c_int) ?*const anyopaque;
pub extern "c" fn sqlite3_column_bytes(pStmt: *sqlite3_stmt, iCol: c_int) c_int;
