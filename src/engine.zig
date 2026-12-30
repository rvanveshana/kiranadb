//! SQLite3 WAL Connection Pool (`engine.zig`).
//! Maintains 1 serialized writer connection + N concurrent WAL reader connections,
//! tuned PRAGMAs, thread-safe lock guards, and safe WAL checkpoint shutdown.

const std = @import("std");
pub const c = @import("sqlite_extern.zig");

pub const max_readers: usize = 16;

pub const Lock = struct {
    state: std.atomic.Value(u32) = .init(0),

    pub fn acquire(self: *Lock) void {
        var spins: u32 = 0;
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            if (spins < 64) {
                std.atomic.spinLoopHint();
                spins += 1;
            } else {
                std.Thread.yield() catch {};
            }
        }
    }

    pub fn release(self: *Lock) void {
        self.state.store(0, .release);
    }
};

pub const ConnSlot = struct {
    handle: *c.sqlite3,
    lock: Lock = .{},
};

pub const Pool = struct {
    allocator: std.mem.Allocator,
    is_memory: bool,
    writer: ConnSlot,
    readers: [max_readers]?ConnSlot = @splat(null),
    reader_count: usize = 0,
    rr_cursor: std.atomic.Value(usize) = .init(0),
    err_lock: Lock = .{},
    last_err: [512]u8 = @splat(0),

    pub fn open(allocator: std.mem.Allocator, path: [*:0]const u8, req_readers: i64) !*Pool {
        const pool = try allocator.create(Pool);
        errdefer allocator.destroy(pool);

        const path_slice = std.mem.span(path);
        const is_mem = std.mem.eql(u8, path_slice, ":memory:") or std.mem.startsWith(u8, path_slice, "file::memory:");

        var writer_db: ?*c.sqlite3 = null;
        const open_flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX | c.SQLITE_OPEN_URI;
        if (c.sqlite3_open_v2(path, &writer_db, open_flags, null) != c.SQLITE_OK) {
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
            for (0..count) |i| {
                var rdb: ?*c.sqlite3 = null;
                const rflags = c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_FULLMUTEX | c.SQLITE_OPEN_URI;
                if (c.sqlite3_open_v2(path, &rdb, rflags, null) == c.SQLITE_OK and rdb != null) {
                    configureConnection(rdb.?, true, false);
                    pool.readers[i] = .{ .handle = rdb.? };
                    pool.reader_count += 1;
                } else if (rdb) |r| {
                    _ = c.sqlite3_close_v2(r);
                }
            }
        }
        return pool;
    }

    pub fn close(self: *Pool) void {
        for (0..self.reader_count) |i| {
            if (self.readers[i]) |*slot| {
                slot.lock.acquire();
                _ = c.sqlite3_close_v2(slot.handle);
                slot.lock.release();
                self.readers[i] = null;
            }
        }
        self.writer.lock.acquire();
        if (!self.is_memory) {
            _ = c.sqlite3_wal_checkpoint_v2(self.writer.handle, null, c.SQLITE_CHECKPOINT_TRUNCATE, null, null);
        }
        _ = c.sqlite3_close_v2(self.writer.handle);
        self.writer.lock.release();
        self.allocator.destroy(self);
    }

    pub fn setErrorFromDb(self: *Pool, db: *c.sqlite3) void {
        const msg = c.sqlite3_errmsg(db);
        self.setErrorMsg(if (msg) |m| std.mem.span(m) else "sqlite error");
    }

    pub fn setErrorMsg(self: *Pool, msg: []const u8) void {
        self.err_lock.acquire();
        defer self.err_lock.release();
        const n = @min(msg.len, self.last_err.len - 1);
        @memcpy(self.last_err[0..n], msg[0..n]);
        self.last_err[n] = 0;
    }

    pub fn lastErrorPtr(self: *Pool) [*:0]const u8 {
        return @ptrCast(&self.last_err[0]);
    }

    pub fn execWriter(self: *Pool, sql: [*:0]const u8) i64 {
        self.writer.lock.acquire();
        defer self.writer.lock.release();
        var errmsg: ?[*:0]u8 = null;
        const rc = c.sqlite3_exec(self.writer.handle, sql, null, null, &errmsg);
        if (rc != c.SQLITE_OK) {
            if (errmsg) |em| {
                self.setErrorMsg(std.mem.span(em));
                c.sqlite3_free(@ptrCast(em));
            } else {
                self.setErrorFromDb(self.writer.handle);
            }
            return -@as(i64, @intCast(rc));
        }
        return 0;
    }

    pub fn pickReader(self: *Pool) *ConnSlot {
        if (self.reader_count == 0) return &self.writer;
        const idx = self.rr_cursor.fetchAdd(1, .monotonic) % self.reader_count;
        return &(self.readers[idx].?);
    }

    pub fn changes(self: *Pool) i64 {
        self.writer.lock.acquire();
        defer self.writer.lock.release();
        return @intCast(c.sqlite3_changes64(self.writer.handle));
    }

    pub fn lastInsertRowid(self: *Pool) i64 {
        self.writer.lock.acquire();
        defer self.writer.lock.release();
        return @intCast(c.sqlite3_last_insert_rowid(self.writer.handle));
    }

    pub fn checkpoint(self: *Pool) i64 {
        if (self.is_memory) return 0;
        self.writer.lock.acquire();
        defer self.writer.lock.release();
        const rc = c.sqlite3_wal_checkpoint_v2(self.writer.handle, null, c.SQLITE_CHECKPOINT_TRUNCATE, null, null);
        return if (rc == c.SQLITE_OK) 0 else -@as(i64, @intCast(rc));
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

pub fn isReadOnlySql(sql: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, sql, " \t\r\n");
    if (trimmed.len < 4) return false;
    return startsWithIgnoreCase(trimmed, "SELECT ") or
        startsWithIgnoreCase(trimmed, "SELECT\t") or
        startsWithIgnoreCase(trimmed, "SELECT\n") or
        startsWithIgnoreCase(trimmed, "WITH ") or
        startsWithIgnoreCase(trimmed, "EXPLAIN ");
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}
