//! Exported C-ABI (`c_api.zig`) for KiranaDB.
//! Reusable from KiranaLang (`kirana.ffi`), Python (`ctypes`), C, and Rust.

const std = @import("std");
const core = @import("kiranadb_core");
const engine = core.engine;
const Pool = engine.Pool;
const TxHandle = engine.TxHandle;
const Stmt = core.stmt.Stmt;
const BlobCache = core.blob_cache.BlobCache;

const alloc = std.heap.c_allocator;

const ApiHandle = union(enum) {
    pool: *Pool,
    tx: *TxHandle,
};

const Resolved = struct {
    pool: *Pool,
    tx_id: u64,
};

fn asApiHandle(raw: ?*anyopaque) ?*ApiHandle {
    return @ptrCast(@alignCast(raw orelse return null));
}

fn resolve(raw: ?*anyopaque) ?Resolved {
    const h = asApiHandle(raw) orelse return null;
    return switch (h.*) {
        .pool => |p| .{ .pool = p, .tx_id = 0 },
        .tx => |t| .{ .pool = t.pool, .tx_id = t.tx_id },
    };
}

export fn kdb_version() [*:0]const u8 {
    return core.version;
}

export fn kdb_open(path: ?[*:0]const u8, reader_count: i64, flags: i64) ?*anyopaque {
    _ = flags;
    const p = path orelse return null;
    const pool = Pool.open(alloc, p, reader_count) catch return null;
    const h = alloc.create(ApiHandle) catch {
        pool.close();
        return null;
    };
    h.* = .{ .pool = pool };
    return @ptrCast(h);
}

export fn kdb_close(raw: ?*anyopaque) void {
    const h = asApiHandle(raw) orelse return;
    switch (h.*) {
        .pool => |p| p.close(),
        .tx => |t| Pool.closeTx(t),
    }
    alloc.destroy(h);
}

export fn kdb_last_error(raw: ?*anyopaque) [*:0]const u8 {
    const r = resolve(raw) orelse return "";
    return r.pool.lastErrorPtr();
}

export fn kdb_exec(raw: ?*anyopaque, sql: ?[*:0]const u8) i64 {
    const r = resolve(raw) orelse return -1;
    const s = sql orelse return -1;
    return r.pool.execWriterFor(s, r.tx_id);
}

export fn kdb_begin(raw: ?*anyopaque) i64 {
    return kdb_exec(raw, "BEGIN IMMEDIATE;");
}

export fn kdb_commit(raw: ?*anyopaque) i64 {
    const h = asApiHandle(raw) orelse return -1;
    return switch (h.*) {
        .pool => |p| p.execWriterFor("COMMIT;", 0),
        .tx => |t| Pool.commitTx(t),
    };
}

export fn kdb_rollback(raw: ?*anyopaque) i64 {
    const h = asApiHandle(raw) orelse return -1;
    return switch (h.*) {
        .pool => |p| p.execWriterFor("ROLLBACK;", 0),
        .tx => |t| Pool.rollbackTx(t),
    };
}

export fn kdb_tx_begin(raw: ?*anyopaque) ?*anyopaque {
    const r = resolve(raw) orelse return null;
    const tx = r.pool.beginTx() orelse return null;
    const h = alloc.create(ApiHandle) catch {
        Pool.closeTx(tx);
        return null;
    };
    h.* = .{ .tx = tx };
    return @ptrCast(h);
}

export fn kdb_tx_commit(raw: ?*anyopaque) i64 {
    const h = asApiHandle(raw) orelse return -1;
    return switch (h.*) {
        .tx => |t| Pool.commitTx(t),
        .pool => -1,
    };
}

export fn kdb_tx_rollback(raw: ?*anyopaque) i64 {
    const h = asApiHandle(raw) orelse return -1;
    return switch (h.*) {
        .tx => |t| Pool.rollbackTx(t),
        .pool => -1,
    };
}

export fn kdb_tx_close(raw: ?*anyopaque) void {
    const h = asApiHandle(raw) orelse return;
    switch (h.*) {
        .tx => |t| {
            Pool.closeTx(t);
            alloc.destroy(h);
        },
        .pool => {},
    }
}

export fn kdb_changes(raw: ?*anyopaque) i64 {
    const r = resolve(raw) orelse return 0;
    return r.pool.changesFor(r.tx_id);
}

export fn kdb_last_insert_rowid(raw: ?*anyopaque) i64 {
    const r = resolve(raw) orelse return 0;
    return r.pool.lastInsertRowidFor(r.tx_id);
}

export fn kdb_checkpoint(raw: ?*anyopaque) i64 {
    const r = resolve(raw) orelse return -1;
    return r.pool.checkpointFor(r.tx_id);
}

export fn kdb_prepare(raw: ?*anyopaque, sql: ?[*:0]const u8) ?*anyopaque {
    const r = resolve(raw) orelse return null;
    const s = sql orelse return null;
    const st = Stmt.prepareFor(r.pool, s, r.tx_id) orelse return null;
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

export fn kdb_stmt_changes(raw: ?*anyopaque) i64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return 0));
    return st.changes();
}

export fn kdb_stmt_last_insert_rowid(raw: ?*anyopaque) i64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return 0));
    return st.lastInsertRowid();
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

export fn kdb_bind_text(raw: ?*anyopaque, idx: i64, text: ?[*:0]const u8) i64 {
    const st: *Stmt = @ptrCast(@alignCast(raw orelse return -1));
    const t = text orelse return -1;
    return st.bindText(idx, t);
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

export fn kdb_cache_open(path: ?[*:0]const u8, max_mb: i64, flags: i64) ?*anyopaque {
    _ = flags;
    const p = path orelse return null;
    const cache = BlobCache.open(alloc, p, max_mb) catch return null;
    return @ptrCast(cache);
}

export fn kdb_cache_close(raw: ?*anyopaque) void {
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return));
    cache.close();
}

export fn kdb_cache_put(raw: ?*anyopaque, key: ?[*:0]const u8, data: ?[*]const u8, len: usize) i64 {
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return -1));
    const k = key orelse return -1;
    return cache.put(k, data, len);
}

export fn kdb_cache_size(raw: ?*anyopaque, key: ?[*:0]const u8) i64 {
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return -1));
    const k = key orelse return -1;
    return cache.sizeOf(k);
}

export fn kdb_cache_get(raw: ?*anyopaque, key: ?[*:0]const u8, out_buf: ?[*]u8, cap: usize) i64 {
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return -1));
    const k = key orelse return -1;
    return cache.get(k, out_buf, cap);
}

export fn kdb_cache_delete(raw: ?*anyopaque, key: ?[*:0]const u8) i64 {
    const cache: *BlobCache = @ptrCast(@alignCast(raw orelse return -1));
    const k = key orelse return -1;
    return cache.remove(k);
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
