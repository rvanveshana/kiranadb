//! SQLite3 WAL Connection Pool (`engine.zig`).
//! Maintains 1 serialized writer connection + N concurrent WAL reader connections,
//! OS-backed cross-thread-safe blocking gates (M:N cooperative scheduler safe),
//! tokenized + thread-scoped transaction exclusivity (read-your-own-writes),
//! thread-local error storage, and deterministic WAL checkpoint shutdown.

const std = @import("std");
const builtin = @import("builtin");
pub const c = @import("sqlite_extern.zig");

pub const max_readers: usize = 16;

var futex_io_backend: std.Io.Threaded = .init_single_threaded;
threadlocal var tls_last_err: [512]u8 = @splat(0);

const WinGate = struct {
    srw: ?*anyopaque = null,
    cv: ?*anyopaque = null,
    locked: bool = false,

    extern "kernel32" fn AcquireSRWLockExclusive(srw: *?*anyopaque) callconv(.winapi) void;
    extern "kernel32" fn ReleaseSRWLockExclusive(srw: *?*anyopaque) callconv(.winapi) void;
    extern "kernel32" fn SleepConditionVariableSRW(cv: *?*anyopaque, srw: *?*anyopaque, ms: u32, flags: u32) callconv(.winapi) c_int;
    extern "kernel32" fn WakeConditionVariable(cv: *?*anyopaque) callconv(.winapi) void;

    pub fn acquire(self: *WinGate) void {
        AcquireSRWLockExclusive(&self.srw);
        while (self.locked) {
            _ = SleepConditionVariableSRW(&self.cv, &self.srw, 0xFFFFFFFF, 0);
        }
        self.locked = true;
        ReleaseSRWLockExclusive(&self.srw);
    }

    pub fn release(self: *WinGate) void {
        AcquireSRWLockExclusive(&self.srw);
        self.locked = false;
        WakeConditionVariable(&self.cv);
        ReleaseSRWLockExclusive(&self.srw);
    }
};

const PosixGate = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    locked: bool = false,

    pub fn acquire(self: *PosixGate) void {
        const io = futex_io_backend.io();
        self.mutex.lockUncancelable(io);
        while (self.locked) {
            self.cond.waitUncancelable(io, &self.mutex);
        }
        self.locked = true;
        self.mutex.unlock(io);
    }

    pub fn release(self: *PosixGate) void {
        const io = futex_io_backend.io();
        self.mutex.lockUncancelable(io);
        self.locked = false;
        self.cond.signal(io);
        self.mutex.unlock(io);
    }
};

/// OS-backed binary semaphore safe across M:N cooperative task OS-thread migrations.
/// Uses kernel32 SRWLOCK + CONDITION_VARIABLE on Windows (zero DLL futex alert conflict)
/// and kernel futex/ulock `std.Io.Mutex` + `std.Io.Condition` on Linux/macOS.
pub const Lock = if (builtin.os.tag == .windows) WinGate else PosixGate;

pub const ConnSlot = struct {
    handle: *c.sqlite3,
    lock: Lock = .{},
};

pub fn isMemoryPath(path_slice: []const u8) bool {
    return std.mem.eql(u8, path_slice, ":memory:") or
        std.mem.startsWith(u8, path_slice, "file::memory:") or
        std.mem.indexOf(u8, path_slice, "mode=memory") != null;
}

pub const TxHandle = struct {
    pool: *Pool,
    tx_id: u64,
    active: bool = true,
};

pub const Pool = struct {
    allocator: std.mem.Allocator,
    is_memory: bool,
    writer: ConnSlot,
    readers: [max_readers]?ConnSlot = @splat(null),
    reader_count: usize = 0,
    rr_cursor: std.atomic.Value(usize) = .init(0),
    tx_mutex: Lock = .{},
    tx_owner_active: std.atomic.Value(bool) = .init(false),
    tx_owner_id: std.atomic.Value(u64) = .init(0),
    active_tx_id: std.atomic.Value(u64) = .init(0),
    next_tx_id: std.atomic.Value(u64) = .init(1),

    pub fn open(allocator: std.mem.Allocator, path: [*:0]const u8, req_readers: i64) !*Pool {
        const pool = try allocator.create(Pool);
        errdefer allocator.destroy(pool);

        const path_slice = std.mem.span(path);
        const is_mem = isMemoryPath(path_slice);

        var writer_db: ?*c.sqlite3 = null;
        const open_flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX | c.SQLITE_OPEN_URI;
        if (c.sqlite3_open_v2(path, &writer_db, open_flags, null) != c.SQLITE_OK or writer_db == null) {
            if (writer_db) |w| _ = c.sqlite3_close_v2(w);
            return error.OpenFailed;
        }
        errdefer _ = c.sqlite3_close_v2(writer_db.?);

        configureConnection(writer_db.?, !is_mem, true);

        pool.* = .{
            .allocator = allocator,
            .is_memory = is_mem,
            .writer = .{ .handle = writer_db.? },
        };

        if (!is_mem and req_readers > 0) {
            const count: usize = @intCast(@min(@max(req_readers, 0), @as(i64, @intCast(max_readers))));
            for (0..count) |_| {
                var rdb: ?*c.sqlite3 = null;
                const rflags = c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_FULLMUTEX | c.SQLITE_OPEN_URI;
                if (c.sqlite3_open_v2(path, &rdb, rflags, null) == c.SQLITE_OK and rdb != null) {
                    configureConnection(rdb.?, true, false);
                    pool.readers[pool.reader_count] = .{ .handle = rdb.? };
                    pool.reader_count += 1;
                } else if (rdb) |r| {
                    _ = c.sqlite3_close_v2(r);
                }
            }
        }
        return pool;
    }

    pub fn close(self: *Pool) void {
        const owned = self.isTxOwnerFor(0);
        if (!owned) self.tx_mutex.acquire();

        for (0..self.reader_count) |i| {
            if (self.readers[i]) |*slot| {
                slot.lock.acquire();
                _ = c.sqlite3_close_v2(slot.handle);
                slot.lock.release();
                self.readers[i] = null;
            }
        }
        self.reader_count = 0;

        self.writer.lock.acquire();
        if (c.sqlite3_get_autocommit(self.writer.handle) == 0) {
            _ = c.sqlite3_exec(self.writer.handle, "ROLLBACK;", null, null, null);
        }
        if (!self.is_memory) {
            _ = c.sqlite3_wal_checkpoint_v2(self.writer.handle, null, c.SQLITE_CHECKPOINT_TRUNCATE, null, null);
        }
        _ = c.sqlite3_close_v2(self.writer.handle);
        self.writer.lock.release();

        self.active_tx_id.store(0, .release);
        self.tx_owner_active.store(false, .release);
        self.tx_owner_id.store(0, .monotonic);
        self.tx_mutex.release();
        self.allocator.destroy(self);
    }

    /// Returns true if the caller owns the active transaction via either an
    /// explicit `TxHandle` token (`tx_id != 0`, safe across M:N OS thread migrations)
    /// or 1:1 OS-thread affinity (`tx_id == 0` when no tokenized tx is active).
    pub fn isTxOwnerFor(self: *Pool, tx_id: u64) bool {
        if (tx_id != 0) {
            return self.active_tx_id.load(.acquire) == tx_id;
        }
        if (self.active_tx_id.load(.acquire) != 0) return false;
        if (!self.tx_owner_active.load(.acquire)) return false;
        return self.tx_owner_id.load(.acquire) == @as(u64, std.Thread.getCurrentId());
    }

    pub fn isTxOwner(self: *Pool) bool {
        return self.isTxOwnerFor(0);
    }

    pub fn acquireWriterTurnFor(self: *Pool, tx_id: u64) bool {
        if (self.isTxOwnerFor(tx_id)) return false;
        self.tx_mutex.acquire();
        return true;
    }

    pub fn releaseWriterTurn(self: *Pool, acquired: bool) void {
        if (acquired) self.tx_mutex.release();
    }

    pub fn syncTxOwnershipAfterWriterOp(self: *Pool, tx_id: u64, owned_before: bool, now_in_tx: bool) void {
        if (tx_id != 0) {
            // Tokenized transaction lifetime is managed explicitly by beginTx/commitTx/rollbackTx/closeTx.
            if (!owned_before) self.tx_mutex.release();
            return;
        }
        if (!owned_before and now_in_tx) {
            self.tx_owner_id.store(@as(u64, std.Thread.getCurrentId()), .monotonic);
            self.tx_owner_active.store(true, .release);
        } else if (!owned_before and !now_in_tx) {
            self.tx_mutex.release();
        } else if (owned_before and !now_in_tx) {
            self.tx_owner_active.store(false, .release);
            self.tx_owner_id.store(0, .monotonic);
            self.tx_mutex.release();
        }
    }

    pub fn beginTx(self: *Pool) ?*TxHandle {
        self.tx_mutex.acquire();
        self.writer.lock.acquire();
        var errmsg: ?[*:0]u8 = null;
        const rc = c.sqlite3_exec(self.writer.handle, "BEGIN IMMEDIATE;", null, null, &errmsg);
        if (rc != c.SQLITE_OK) {
            if (errmsg) |em| {
                self.setErrorMsg(std.mem.span(em));
                c.sqlite3_free(@ptrCast(em));
            } else {
                self.setErrorFromDb(self.writer.handle);
            }
            self.writer.lock.release();
            self.tx_mutex.release();
            return null;
        }
        self.writer.lock.release();

        const tx = self.allocator.create(TxHandle) catch {
            self.writer.lock.acquire();
            _ = c.sqlite3_exec(self.writer.handle, "ROLLBACK;", null, null, null);
            self.writer.lock.release();
            self.tx_mutex.release();
            return null;
        };
        const tid = self.next_tx_id.fetchAdd(1, .monotonic);
        tx.* = .{ .pool = self, .tx_id = tid, .active = true };
        self.active_tx_id.store(tid, .release);
        return tx;
    }

    pub fn commitTx(tx: *TxHandle) i64 {
        if (!tx.active) return 0;
        const pool = tx.pool;
        pool.writer.lock.acquire();
        var errmsg: ?[*:0]u8 = null;
        const rc = c.sqlite3_exec(pool.writer.handle, "COMMIT;", null, null, &errmsg);
        if (rc != c.SQLITE_OK) {
            if (errmsg) |em| {
                pool.setErrorMsg(std.mem.span(em));
                c.sqlite3_free(@ptrCast(em));
            } else {
                pool.setErrorFromDb(pool.writer.handle);
            }
        }
        const in_autocommit = c.sqlite3_get_autocommit(pool.writer.handle) != 0;
        pool.writer.lock.release();

        if (in_autocommit) {
            tx.active = false;
            pool.active_tx_id.store(0, .release);
            pool.tx_mutex.release();
        }
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn rollbackTx(tx: *TxHandle) i64 {
        if (!tx.active) return 0;
        const pool = tx.pool;
        pool.writer.lock.acquire();
        var errmsg: ?[*:0]u8 = null;
        const rc = c.sqlite3_exec(pool.writer.handle, "ROLLBACK;", null, null, &errmsg);
        if (rc != c.SQLITE_OK) {
            if (errmsg) |em| {
                pool.setErrorMsg(std.mem.span(em));
                c.sqlite3_free(@ptrCast(em));
            } else {
                pool.setErrorFromDb(pool.writer.handle);
            }
        }
        pool.writer.lock.release();

        tx.active = false;
        pool.active_tx_id.store(0, .release);
        pool.tx_mutex.release();
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn closeTx(tx: *TxHandle) void {
        if (tx.active) {
            _ = rollbackTx(tx);
        }
        tx.pool.allocator.destroy(tx);
    }

    pub fn setErrorFromDb(self: *Pool, db: *c.sqlite3) void {
        const msg = c.sqlite3_errmsg(db);
        self.setErrorMsg(if (msg) |m| std.mem.span(m) else "sqlite error");
    }

    pub fn setErrorMsg(self: *Pool, msg: []const u8) void {
        _ = self;
        const n = @min(msg.len, tls_last_err.len - 1);
        if (n > 0) @memcpy(tls_last_err[0..n], msg[0..n]);
        tls_last_err[n] = 0;
    }

    pub fn lastErrorPtr(self: *Pool) [*:0]const u8 {
        _ = self;
        return @ptrCast(&tls_last_err[0]);
    }

    pub fn execWriterFor(self: *Pool, sql: [*:0]const u8, tx_id: u64) i64 {
        const owned_before = self.isTxOwnerFor(tx_id);
        if (!owned_before) self.tx_mutex.acquire();

        self.writer.lock.acquire();
        var errmsg: ?[*:0]u8 = null;
        const rc = c.sqlite3_exec(self.writer.handle, sql, null, null, &errmsg);
        if (rc != c.SQLITE_OK) {
            if (errmsg) |em| {
                self.setErrorMsg(std.mem.span(em));
                c.sqlite3_free(@ptrCast(em));
            } else {
                self.setErrorFromDb(self.writer.handle);
            }
        }
        const now_in_tx = c.sqlite3_get_autocommit(self.writer.handle) == 0;
        self.writer.lock.release();

        self.syncTxOwnershipAfterWriterOp(tx_id, owned_before, now_in_tx);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn execWriter(self: *Pool, sql: [*:0]const u8) i64 {
        return self.execWriterFor(sql, 0);
    }

    pub fn pickReader(self: *Pool) *ConnSlot {
        if (self.reader_count == 0) return &self.writer;
        const idx = self.rr_cursor.fetchAdd(1, .monotonic) % self.reader_count;
        return &(self.readers[idx].?);
    }

    pub fn changesFor(self: *Pool, tx_id: u64) i64 {
        const turn = self.acquireWriterTurnFor(tx_id);
        defer self.releaseWriterTurn(turn);
        self.writer.lock.acquire();
        defer self.writer.lock.release();
        return @intCast(c.sqlite3_changes64(self.writer.handle));
    }

    pub fn changes(self: *Pool) i64 {
        return self.changesFor(0);
    }

    pub fn lastInsertRowidFor(self: *Pool, tx_id: u64) i64 {
        const turn = self.acquireWriterTurnFor(tx_id);
        defer self.releaseWriterTurn(turn);
        self.writer.lock.acquire();
        defer self.writer.lock.release();
        return @intCast(c.sqlite3_last_insert_rowid(self.writer.handle));
    }

    pub fn lastInsertRowid(self: *Pool) i64 {
        return self.lastInsertRowidFor(0);
    }

    pub fn checkpointFor(self: *Pool, tx_id: u64) i64 {
        if (self.is_memory) return 0;
        const turn = self.acquireWriterTurnFor(tx_id);
        defer self.releaseWriterTurn(turn);
        self.writer.lock.acquire();
        defer self.writer.lock.release();
        const rc = c.sqlite3_wal_checkpoint_v2(self.writer.handle, null, c.SQLITE_CHECKPOINT_TRUNCATE, null, null);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
    }

    pub fn checkpoint(self: *Pool) i64 {
        return self.checkpointFor(0);
    }
};

fn configureConnection(db: *c.sqlite3, enable_wal: bool, is_writer: bool) void {
    _ = c.sqlite3_busy_timeout(db, 10000);
    if (is_writer) {
        if (enable_wal) {
            _ = c.sqlite3_exec(db, "PRAGMA journal_mode=WAL;", null, null, null);
            _ = c.sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", null, null, null);
        }
        _ = c.sqlite3_exec(db, "PRAGMA foreign_keys=ON;", null, null, null);
    }
    _ = c.sqlite3_exec(db, "PRAGMA temp_store=MEMORY;", null, null, null);
    _ = c.sqlite3_exec(db, "PRAGMA cache_size=-16384;", null, null, null);
    if (enable_wal) {
        _ = c.sqlite3_exec(db, "PRAGMA mmap_size=268435456;", null, null, null);
    }
}

/// Strips leading whitespace, `-- ...` line comments, and `/* ... */` block comments.
pub fn stripLeadingSqlComments(sql: []const u8) []const u8 {
    var rest = sql;
    while (rest.len > 0) {
        rest = std.mem.trimStart(u8, rest, " \t\r\n");
        if (std.mem.startsWith(u8, rest, "--")) {
            if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
                rest = rest[nl + 1 ..];
                continue;
            }
            return "";
        }
        if (std.mem.startsWith(u8, rest, "/*")) {
            if (std.mem.indexOf(u8, rest[2..], "*/")) |end_off| {
                rest = rest[2 + end_off + 2 ..];
                continue;
            }
            return "";
        }
        break;
    }
    return rest;
}

/// Fast-path candidate check for read-only statements; verified authoritatively
/// via `sqlite3_stmt_readonly` in `Stmt.prepare` so writable CTEs route to writer.
pub fn isReadOnlySql(sql: []const u8) bool {
    const trimmed = stripLeadingSqlComments(sql);
    if (trimmed.len < 4) return false;
    return startsWithKeyword(trimmed, "SELECT") or
        startsWithKeyword(trimmed, "WITH") or
        startsWithKeyword(trimmed, "EXPLAIN") or
        startsWithKeyword(trimmed, "VALUES");
}

fn startsWithKeyword(haystack: []const u8, kw: []const u8) bool {
    if (haystack.len < kw.len) return false;
    if (!std.ascii.eqlIgnoreCase(haystack[0..kw.len], kw)) return false;
    if (haystack.len == kw.len) return true;
    const next = haystack[kw.len];
    return next == ' ' or next == '\t' or next == '\n' or next == '\r' or next == '(' or next == '*';
}
