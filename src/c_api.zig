//! Exported C-ABI (`c_api.zig`) for KiranaDB.
//! Reusable from KiranaLang (`kirana.ffi`), Python (`ctypes`), C, and Rust.

const std = @import("std");
const core = @import("kiranadb_core");
const Pool = core.engine.Pool;
const Stmt = core.stmt.Stmt;
const BlobCache = core.blob_cache.BlobCache;

const alloc = std.heap.c_allocator;

export fn kdb_version() [*:0]const u8 {
    return core.version;
}

export fn kdb_open(path: [*:0]const u8, reader_count: i64, flags: i64) ?*anyopaque {
    _ = flags;
    const pool = Pool.open(alloc, path, reader_count) catch return null;
    return @ptrCast(pool);
}

export fn kdb_close(raw: ?*anyopaque) void {
    const pool: *Pool = @ptrCast(@alignCast(raw orelse return));
    pool.close();
}

export fn kdb_last_error(raw: ?*anyopaque) [*:0]const u8 {
    const pool: *Pool = @ptrCast(@alignCast(raw orelse return ""));
    return pool.lastErrorPtr();
}

export fn kdb_exec(raw: ?*anyopaque, sql: [*:0]const u8) i64 {
    const pool: *Pool = @ptrCast(@alignCast(raw orelse return -1));
    return pool.execWriter(sql);
}

export fn kdb_begin(raw: ?*anyopaque) i64 {
    return kdb_exec(raw, "BEGIN IMMEDIATE;");
}

export fn kdb_commit(raw: ?*anyopaque) i64 {
    return kdb_exec(raw, "COMMIT;");
}

export fn kdb_rollback(raw: ?*anyopaque) i64 {
    return kdb_exec(raw, "ROLLBACK;");
}

export fn kdb_changes(raw: ?*anyopaque) i64 {
    const pool: *Pool = @ptrCast(@alignCast(raw orelse return 0));
    return pool.changes();
}

export fn kdb_last_insert_rowid(raw: ?*anyopaque) i64 {
    const pool: *Pool = @ptrCast(@alignCast(raw orelse return 0));
    return pool.lastInsertRowid();
}

export fn kdb_checkpoint(raw: ?*anyopaque) i64 {
    const pool: *Pool = @ptrCast(@alignCast(raw orelse return -1));
    return pool.checkpoint();
}

export fn kdb_prepare(raw: ?*anyopaque, sql: [*:0]const u8) ?*anyopaque {
    const pool: *Pool = @ptrCast(@alignCast(raw orelse return null));
    const st = Stmt.prepare(pool, sql) orelse return null;
    return @ptrCast(st);
}

export fn kdb_finalize(raw: ?*anyopaque) void {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return));
    st.finalize();
}

export fn kdb_reset(raw: ?*anyopaque) i64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return -1));
    return st.reset();
}

export fn kdb_bind_null(raw: ?*anyopaque, idx: i64, unused: i64) i64 {
    _ = unused;
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return -1));
    return st.bindNull(idx);
}

export fn kdb_bind_int(raw: ?*anyopaque, idx: i64, val: i64) i64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return -1));
    return st.bindInt(idx, val);
}

export fn kdb_bind_double(raw: ?*anyopaque, idx: i64, val: f64) i64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return -1));
    return st.bindDouble(idx, val);
}

export fn kdb_bind_text(raw: ?*anyopaque, idx: i64, text: [*:0]const u8) i64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return -1));
    return st.bindText(idx, text);
}

export fn kdb_bind_blob(raw: ?*anyopaque, idx: i64, data: ?[*]const u8, len: usize) i64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return -1));
    return st.bindBlob(idx, data, len);
}

export fn kdb_step(raw: ?*anyopaque) i64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return -1));
    return st.step();
}

export fn kdb_column_count(raw: ?*anyopaque) i64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return 0));
    return st.columnCount();
}

export fn kdb_column_type(raw: ?*anyopaque, col: i64, unused: i64) i64 {
    _ = unused;
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return 5));
    return st.columnType(col);
}

export fn kdb_column_name(raw: ?*anyopaque, col: i64) [*:0]const u8 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return ""));
    return st.columnName(col);
}

export fn kdb_column_int(raw: ?*anyopaque, col: i64, unused: i64) i64 {
    _ = unused;
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return 0));
    return st.columnInt(col);
}

export fn kdb_column_double(raw: ?*anyopaque, col: i64) f64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return 0.0));
    return st.columnDouble(col);
}

export fn kdb_column_text(raw: ?*anyopaque, col: i64) [*:0]const u8 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return ""));
    return st.columnText(col);
}

export fn kdb_column_bytes(raw: ?*anyopaque, col: i64, unused: i64) i64 {
    _ = unused;
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return 0));
    return st.columnBytes(col);
}

export fn kdb_column_blob(raw: ?*anyopaque, col: i64, out_buf: ?[*]u8, cap: usize) i64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return 0));
    return st.columnBlob(col, out_buf, cap);
}

export fn kdb_cache_open(path: [*:0]const u8, max_mb: i64, flags: i64) ?*anyopaque {
    _ = flags;
    const cache = BlobCache.open(alloc, path, max_mb) catch return null;
    return @ptrCast(cache);
}

export fn kdb_cache_close(raw: ?*anyopaque) void {
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return));
    cache.close();
}

export fn kdb_cache_put(raw: ?*anyopaque, key: [*:0]const u8, data: ?[*]const u8, len: usize) i64 {
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return -1));
    return cache.put(key, data, len);
}

export fn kdb_cache_size(raw: ?*anyopaque, key: [*:0]const u8) i64 {
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return -1));
    return cache.sizeOf(key);
}

export fn kdb_cache_get(raw: ?*anyopaque, key: [*:0]const u8, out_buf: ?[*]u8, cap: usize) i64 {
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return -1));
    return cache.get(key, out_buf, cap);
}

export fn kdb_cache_delete(raw: ?*anyopaque, key: [*:0]const u8) i64 {
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return 0));
    return cache.remove(key);
}

export fn kdb_cache_evict(raw: ?*anyopaque, max_bytes: i64, unused: i64) i64 {
    _ = unused;
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return 0));
    return cache.evictLru(max_bytes);
}

export fn kdb_cache_stats(raw: ?*anyopaque, kind: i64, unused: i64) i64 {
    _ = unused;
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return 0));
    return cache.stats(kind);
}
