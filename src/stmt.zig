//! Prepared Statement wrapper (`stmt.zig`) with automatic WAL reader routing,
//! thread-safe connection lock ownership, typed binds, and zero-copy BLOB reads.

const std = @import("std");
const engine = @import("engine.zig");
const c = engine.c;

pub const Stmt = struct {
    allocator: std.mem.Allocator,
    pool: *engine.Pool,
    slot: *engine.ConnSlot,
    raw: *c.sqlite3_stmt,
    text_scratch: std.ArrayListUnmanaged(u8) = .empty,

    pub fn prepare(pool: *engine.Pool, sql: [*:0]const u8) ?*Stmt {
        const sql_slice = std.mem.span(sql);
        const slot = if (engine.isReadOnlySql(sql_slice)) pool.pickReader() else &pool.writer;
        slot.lock.acquire();

        var raw_stmt: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(slot.handle, sql, -1, &raw_stmt, null);
        if (rc != c.SQLITE_OK or raw_stmt == null) {
            pool.setErrorFromDb(slot.handle);
            slot.lock.release();
            return null;
        }
        const st = pool.allocator.create(Stmt) catch {
            _ = c.sqlite3_finalize(raw_stmt.?);
            slot.lock.release();
            return null;
        };
        st.* = .{
            .allocator = pool.allocator,
            .pool = pool,
            .slot = slot,
            .raw = raw_stmt.?,
        };
        return st;
    }

    pub fn finalize(self: *Stmt) void {
        _ = c.sqlite3_finalize(self.raw);
        self.text_scratch.deinit(self.allocator);
        const slot = self.slot;
        const alloc = self.allocator;
        alloc.destroy(self);
        slot.lock.release();
    }

    pub fn reset(self: *Stmt) i64 {
        const rc = c.sqlite3_reset(self.raw);
        _ = c.sqlite3_clear_bindings(self.raw);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn bindNull(self: *Stmt, idx: i64) i64 {
        const rc = c.sqlite3_bind_null(self.raw, @intCast(idx));
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn bindInt(self: *Stmt, idx: i64, val: i64) i64 {
        const rc = c.sqlite3_bind_int64(self.raw, @intCast(idx), val);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn bindDouble(self: *Stmt, idx: i64, val: f64) i64 {
        const rc = c.sqlite3_bind_double(self.raw, @intCast(idx), val);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn bindText(self: *Stmt, idx: i64, text: [*:0]const u8) i64 {
        const transient: c.sqlite3_destructor_type = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
        const rc = c.sqlite3_bind_text(self.raw, @intCast(idx), text, -1, transient);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn bindBlob(self: *Stmt, idx: i64, data: ?[*]const u8, len: usize) i64 {
        const transient: c.sqlite3_destructor_type = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
        const rc = c.sqlite3_bind_blob64(self.raw, @intCast(idx), if (data) |p| @ptrCast(p) else null, @intCast(len), transient);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn step(self: *Stmt) i64 {
        const rc = c.sqlite3_step(self.raw);
        if (rc == c.SQLITE_ROW) return 1;
        if (rc == c.SQLITE_DONE) return 0;
        self.pool.setErrorFromDb(self.slot.handle);
        return -@as(i64, @intCast(rc));
    }

    pub fn columnCount(self: *Stmt) i64 {
        return @intCast(c.sqlite3_column_count(self.raw));
    }

    pub fn columnType(self: *Stmt, col: i64) i64 {
        return switch (c.sqlite3_column_type(self.raw, @intCast(col))) {
            c.SQLITE_INTEGER => 1,
            c.SQLITE_FLOAT => 2,
            c.SQLITE_TEXT => 3,
            c.SQLITE_BLOB => 4,
            else => 5,
        };
    }

    pub fn columnName(self: *Stmt, col: i64) [*:0]const u8 {
        return c.sqlite3_column_name(self.raw, @intCast(col)) orelse "";
    }

    pub fn columnInt(self: *Stmt, col: i64) i64 {
        return @intCast(c.sqlite3_column_int64(self.raw, @intCast(col)));
    }

    pub fn columnDouble(self: *Stmt, col: i64) f64 {
        return c.sqlite3_column_double(self.raw, @intCast(col));
    }

    pub fn columnText(self: *Stmt, col: i64) [*:0]const u8 {
        const ptr = c.sqlite3_column_text(self.raw, @intCast(col)) orelse return "";
        const n: usize = @intCast(@max(0, c.sqlite3_column_bytes(self.raw, @intCast(col))));
        self.text_scratch.clearRetainingCapacity();
        self.text_scratch.ensureTotalCapacity(self.allocator, n + 1) catch return "";
        self.text_scratch.appendSliceAssumeCapacity(ptr[0..n]);
        self.text_scratch.appendAssumeCapacity(0);
        return @ptrCast(self.text_scratch.items.ptr);
    }

    pub fn columnBytes(self: *Stmt, col: i64) i64 {
        return @intCast(@max(0, c.sqlite3_column_bytes(self.raw, @intCast(col))));
    }

    pub fn columnBlob(self: *Stmt, col: i64, out: ?[*]u8, cap: usize) i64 {
        const n: usize = @intCast(@max(0, c.sqlite3_column_bytes(self.raw, @intCast(col))));
        if (n == 0) return 0;
        const dst = out orelse return @intCast(n);
        const src_ptr = c.sqlite3_column_blob(self.raw, @intCast(col)) orelse return 0;
        const src: [*]const u8 = @ptrCast(src_ptr);
        const take = @min(n, cap);
        @memcpy(dst[0..take], src[0..take]);
        return @intCast(take);
    }
};
