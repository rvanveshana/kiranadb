//! Prepared Statement wrapper (`stmt.zig`) with automatic WAL reader routing,
//! `sqlite3_stmt_readonly` verification for writable CTEs, tokenized and
//! thread-scoped transaction affinity, bounds-checked binds/columns, and zero-copy BLOB reads.

const std = @import("std");
const engine = @import("engine.zig");
const c = engine.c;

fn toBindIdx(idx: i64) ?c_int {
    if (idx < 1 or idx > std.math.maxInt(c_int)) return null;
    return @intCast(idx);
}

pub const Stmt = struct {
    allocator: std.mem.Allocator,
    pool: *engine.Pool,
    slot: *engine.ConnSlot,
    raw: *c.sqlite3_stmt,
    is_writer: bool,
    tx_id: u64,
    owned_tx_before: bool,
    text_scratch: std.ArrayListUnmanaged(u8) = .empty,

    pub fn prepare(pool: *engine.Pool, sql: [*:0]const u8) ?*Stmt {
        return prepareFor(pool, sql, 0);
    }

    pub fn prepareFor(pool: *engine.Pool, sql: [*:0]const u8, tx_id: u64) ?*Stmt {
        const sql_slice = std.mem.span(sql);
        const owns_tx = pool.isTxOwnerFor(tx_id);
        const can_use_reader = pool.reader_count > 0 and !owns_tx and engine.isReadOnlySql(sql_slice);

        if (can_use_reader) {
            const rslot = pool.pickReader();
            rslot.lock.acquire();

            var raw_stmt: ?*c.sqlite3_stmt = null;
            const rc = c.sqlite3_prepare_v2(rslot.handle, sql, -1, &raw_stmt, null);
            if (rc == c.SQLITE_OK and raw_stmt != null) {
                if (c.sqlite3_stmt_readonly(raw_stmt.?) != 0) {
                    const st = pool.allocator.create(Stmt) catch {
                        _ = c.sqlite3_finalize(raw_stmt.?);
                        rslot.lock.release();
                        return null;
                    };
                    st.* = .{
                        .allocator = pool.allocator,
                        .pool = pool,
                        .slot = rslot,
                        .raw = raw_stmt.?,
                        .is_writer = false,
                        .tx_id = 0,
                        .owned_tx_before = false,
                    };
                    return st;
                }
                _ = c.sqlite3_finalize(raw_stmt.?);
                rslot.lock.release();
            } else if (rc == c.SQLITE_READONLY) {
                if (raw_stmt) |rs| _ = c.sqlite3_finalize(rs);
                rslot.lock.release();
            } else {
                if (raw_stmt) |rs| _ = c.sqlite3_finalize(rs);
                pool.setErrorFromDb(rslot.handle);
                rslot.lock.release();
                return null;
            }
        }

        const owned_before = pool.isTxOwnerFor(tx_id);
        if (!owned_before) pool.tx_mutex.acquire();
        pool.writer.lock.acquire();

        var raw_stmt: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(pool.writer.handle, sql, -1, &raw_stmt, null);
        if (rc != c.SQLITE_OK or raw_stmt == null) {
            if (raw_stmt) |rs| _ = c.sqlite3_finalize(rs);
            pool.setErrorFromDb(pool.writer.handle);
            pool.writer.lock.release();
            if (!owned_before) pool.tx_mutex.release();
            return null;
        }

        const st = pool.allocator.create(Stmt) catch {
            _ = c.sqlite3_finalize(raw_stmt.?);
            pool.writer.lock.release();
            if (!owned_before) pool.tx_mutex.release();
            return null;
        };
        st.* = .{
            .allocator = pool.allocator,
            .pool = pool,
            .slot = &pool.writer,
            .raw = raw_stmt.?,
            .is_writer = true,
            .tx_id = tx_id,
            .owned_tx_before = owned_before,
        };
        return st;
    }

    pub fn finalize(self: *Stmt) void {
        _ = c.sqlite3_finalize(self.raw);
        self.text_scratch.deinit(self.allocator);
        const pool = self.pool;
        const slot = self.slot;
        const is_writer = self.is_writer;
        const tx_id = self.tx_id;
        const owned_before = self.owned_tx_before;
        const alloc = self.allocator;
        alloc.destroy(self);

        if (is_writer) {
            const now_in_tx = c.sqlite3_get_autocommit(pool.writer.handle) == 0;
            slot.lock.release();
            pool.syncTxOwnershipAfterWriterOp(tx_id, owned_before, now_in_tx);
        } else {
            slot.lock.release();
        }
    }

    pub fn reset(self: *Stmt) i64 {
        const rc = c.sqlite3_reset(self.raw);
        _ = c.sqlite3_clear_bindings(self.raw);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn changes(self: *Stmt) i64 {
        return @intCast(c.sqlite3_changes64(self.slot.handle));
    }

    pub fn lastInsertRowid(self: *Stmt) i64 {
        return @intCast(c.sqlite3_last_insert_rowid(self.slot.handle));
    }

    pub fn bindNull(self: *Stmt, idx: i64) i64 {
        const ci = toBindIdx(idx) orelse return -1;
        const rc = c.sqlite3_bind_null(self.raw, ci);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn bindInt(self: *Stmt, idx: i64, val: i64) i64 {
        const ci = toBindIdx(idx) orelse return -1;
        const rc = c.sqlite3_bind_int64(self.raw, ci, val);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn bindDouble(self: *Stmt, idx: i64, val: f64) i64 {
        const ci = toBindIdx(idx) orelse return -1;
        const rc = c.sqlite3_bind_double(self.raw, ci, val);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn bindText(self: *Stmt, idx: i64, text: [*:0]const u8) i64 {
        const ci = toBindIdx(idx) orelse return -1;
        const transient: c.sqlite3_destructor_type = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
        const rc = c.sqlite3_bind_text(self.raw, ci, text, -1, transient);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn bindBlob(self: *Stmt, idx: i64, data: ?[*]const u8, len: usize) i64 {
        const ci = toBindIdx(idx) orelse return -1;
        const transient: c.sqlite3_destructor_type = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
        const rc = c.sqlite3_bind_blob64(self.raw, ci, if (data) |p| @ptrCast(p) else null, @intCast(len), transient);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn step(self: *Stmt) i64 {
        const rc = c.sqlite3_step(self.raw);
        if (rc == c.SQLITE_ROW) return 1;
        if (rc == c.SQLITE_DONE) return 0;
        self.pool.setErrorFromDb(self.slot.handle);
        return -@as(i64, @intCast(rc));
    }

    fn toColIdx(self: *Stmt, col: i64) ?c_int {
        if (col < 0 or col > std.math.maxInt(c_int)) return null;
        const ci: c_int = @intCast(col);
        if (ci >= c.sqlite3_column_count(self.raw)) return null;
        return ci;
    }

    pub fn columnCount(self: *Stmt) i64 {
        return @intCast(c.sqlite3_column_count(self.raw));
    }

    pub fn columnType(self: *Stmt, col: i64) i64 {
        const ci = self.toColIdx(col) orelse return 5;
        return switch (c.sqlite3_column_type(self.raw, ci)) {
            c.SQLITE_INTEGER => 1,
            c.SQLITE_FLOAT => 2,
            c.SQLITE_TEXT => 3,
            c.SQLITE_BLOB => 4,
            else => 5,
        };
    }

    pub fn columnName(self: *Stmt, col: i64) [*:0]const u8 {
        const ci = self.toColIdx(col) orelse return "";
        return c.sqlite3_column_name(self.raw, ci) orelse "";
    }

    pub fn columnInt(self: *Stmt, col: i64) i64 {
        const ci = self.toColIdx(col) orelse return 0;
        return @intCast(c.sqlite3_column_int64(self.raw, ci));
    }

    pub fn columnDouble(self: *Stmt, col: i64) f64 {
        const ci = self.toColIdx(col) orelse return 0.0;
        return c.sqlite3_column_double(self.raw, ci);
    }

    pub fn columnText(self: *Stmt, col: i64) [*:0]const u8 {
        const ci = self.toColIdx(col) orelse return "";
        const ptr = c.sqlite3_column_text(self.raw, ci) orelse return "";
        const n: usize = @intCast(@max(0, c.sqlite3_column_bytes(self.raw, ci)));
        self.text_scratch.clearRetainingCapacity();
        self.text_scratch.ensureTotalCapacity(self.allocator, n + 1) catch return "";
        self.text_scratch.appendSliceAssumeCapacity(ptr[0..n]);
        self.text_scratch.appendAssumeCapacity(0);
        return @ptrCast(self.text_scratch.items.ptr);
    }

    pub fn columnBytes(self: *Stmt, col: i64) i64 {
        const ci = self.toColIdx(col) orelse return 0;
        return @intCast(@max(0, c.sqlite3_column_bytes(self.raw, ci)));
    }

    pub fn columnBlob(self: *Stmt, col: i64, out: ?[*]u8, cap: usize) i64 {
        const ci = self.toColIdx(col) orelse return 0;
        const n: usize = @intCast(@max(0, c.sqlite3_column_bytes(self.raw, ci)));
        if (n == 0) return 0;
        const dst = out orelse return @intCast(n);
        const src_ptr = c.sqlite3_column_blob(self.raw, ci) orelse return 0;
        const src: [*]const u8 = @ptrCast(src_ptr);
        const take = @min(n, cap);
        @memcpy(dst[0..take], src[0..take]);
        return @intCast(take);
    }
};
