//! Dedicated Single-File SQLite WAL LRU BlobCache (`blob_cache.zig`).
//! Replaces loose temporary thumbnail files (eliminating Windows Defender per-file
//! scans and NTFS directory churn) with sub-millisecond zero-copy BLOB reads/writes.

const std = @import("std");
const engine = @import("engine.zig");
const c = engine.c;

const schema_sql: [*:0]const u8 =
    "CREATE TABLE IF NOT EXISTS blobs (" ++
    "  k TEXT PRIMARY KEY," ++
    "  v BLOB NOT NULL," ++
    "  byte_size INTEGER NOT NULL," ++
    "  last_accessed INTEGER NOT NULL" ++
    ") WITHOUT ROWID;" ++
    "CREATE INDEX IF NOT EXISTS idx_blobs_lru ON blobs(last_accessed);";

pub const BlobCache = struct {
    allocator: std.mem.Allocator,
    db: *c.sqlite3,
    is_memory: bool,
    max_bytes: i64,
    lock: engine.Lock = .{},
    tick: std.atomic.Value(i64) = .init(1),
    st_put: *c.sqlite3_stmt,
    st_get: *c.sqlite3_stmt,
    st_size: *c.sqlite3_stmt,
    st_touch: *c.sqlite3_stmt,
    st_del: *c.sqlite3_stmt,

    pub fn open(allocator: std.mem.Allocator, path: [*:0]const u8, max_mb: i64) !*BlobCache {
        const path_slice = std.mem.span(path);
        const is_mem = engine.isMemoryPath(path_slice);
        var db: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX | c.SQLITE_OPEN_URI;
        if (c.sqlite3_open_v2(path, &db, flags, null) != c.SQLITE_OK or db == null) {
            if (db) |d| _ = c.sqlite3_close_v2(d);
            return error.OpenFailed;
        }
        errdefer _ = c.sqlite3_close_v2(db.?);

        _ = c.sqlite3_busy_timeout(db.?, 10000);
        // Set page_size BEFORE journal_mode=WAL so new databases adopt 8 KB pages.
        _ = c.sqlite3_exec(db.?, "PRAGMA page_size=8192;", null, null, null);
        if (!is_mem) {
            _ = c.sqlite3_exec(db.?, "PRAGMA journal_mode=WAL;", null, null, null);
            _ = c.sqlite3_exec(db.?, "PRAGMA synchronous=NORMAL;", null, null, null);
            _ = c.sqlite3_exec(db.?, "PRAGMA mmap_size=268435456;", null, null, null);
        }
        _ = c.sqlite3_exec(db.?, "PRAGMA temp_store=MEMORY;", null, null, null);
        if (c.sqlite3_exec(db.?, schema_sql, null, null, null) != c.SQLITE_OK) return error.SchemaFailed;

        // Seed monotonic LRU tick above existing persisted entries so restarts never invert LRU order.
        var initial_tick: i64 = 1;
        {
            var st_max: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(db.?, "SELECT COALESCE(MAX(last_accessed), 0) + 1 FROM blobs;", -1, &st_max, null) == c.SQLITE_OK and st_max != null) {
                defer _ = c.sqlite3_finalize(st_max.?);
                if (c.sqlite3_step(st_max.?) == c.SQLITE_ROW) {
                    const next_t = c.sqlite3_column_int64(st_max.?, 0);
                    initial_tick = if (next_t > 1) next_t else 1;
                }
            }
        }

        const cache = try allocator.create(BlobCache);
        errdefer allocator.destroy(cache);

        const st_put = try prep(db.?, "INSERT OR REPLACE INTO blobs(k, v, byte_size, last_accessed) VALUES(?1, ?2, ?3, ?4);");
        errdefer _ = c.sqlite3_finalize(st_put);
        const st_get = try prep(db.?, "SELECT v FROM blobs WHERE k = ?1;");
        errdefer _ = c.sqlite3_finalize(st_get);
        const st_size = try prep(db.?, "SELECT byte_size FROM blobs WHERE k = ?1;");
        errdefer _ = c.sqlite3_finalize(st_size);
        const st_touch = try prep(db.?, "UPDATE blobs SET last_accessed = ?1 WHERE k = ?2;");
        errdefer _ = c.sqlite3_finalize(st_touch);
        const st_del = try prep(db.?, "DELETE FROM blobs WHERE k = ?1;");
        errdefer _ = c.sqlite3_finalize(st_del);

        const cap_mb: i64 = if (max_mb <= 0) 512 else max_mb;
        const max_bytes: i64 = cap_mb *| @as(i64, 1024 * 1024);
        cache.* = .{
            .allocator = allocator,
            .db = db.?,
            .is_memory = is_mem,
            .max_bytes = max_bytes,
            .tick = .init(initial_tick),
            .st_put = st_put,
            .st_get = st_get,
            .st_size = st_size,
            .st_touch = st_touch,
            .st_del = st_del,
        };
        return cache;
    }

    pub fn close(self: *BlobCache) void {
        self.lock.acquire();
        _ = c.sqlite3_finalize(self.st_put);
        _ = c.sqlite3_finalize(self.st_get);
        _ = c.sqlite3_finalize(self.st_size);
        _ = c.sqlite3_finalize(self.st_touch);
        _ = c.sqlite3_finalize(self.st_del);
        if (!self.is_memory) {
            _ = c.sqlite3_wal_checkpoint_v2(self.db, null, c.SQLITE_CHECKPOINT_TRUNCATE, null, null);
        }
        _ = c.sqlite3_close_v2(self.db);
        self.lock.release();
        self.allocator.destroy(self);
    }

    pub fn put(self: *BlobCache, key: [*:0]const u8, data: ?[*]const u8, len: usize) i64 {
        self.lock.acquire();
        defer self.lock.release();
        _ = c.sqlite3_reset(self.st_put);
        _ = c.sqlite3_clear_bindings(self.st_put);
        const transient: c.sqlite3_destructor_type = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
        _ = c.sqlite3_bind_text(self.st_put, 1, key, -1, transient);
        _ = c.sqlite3_bind_blob64(self.st_put, 2, if (data) |p| @ptrCast(p) else @ptrCast(""), @intCast(len), transient);
        _ = c.sqlite3_bind_int64(self.st_put, 3, @intCast(len));
        _ = c.sqlite3_bind_int64(self.st_put, 4, self.tick.fetchAdd(1, .monotonic));
        const rc = c.sqlite3_step(self.st_put);
        _ = c.sqlite3_reset(self.st_put);
        if (rc != c.SQLITE_DONE) return -@as(i64, @intCast(rc));

        if (self.max_bytes > 0 and self.statsLocked(1) > self.max_bytes) {
            _ = self.evictLruLocked(self.max_bytes);
        }
        return @intCast(len);
    }

    pub fn sizeOf(self: *BlobCache, key: [*:0]const u8) i64 {
        self.lock.acquire();
        defer self.lock.release();
        _ = c.sqlite3_reset(self.st_size);
        const transient: c.sqlite3_destructor_type = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
        _ = c.sqlite3_bind_text(self.st_size, 1, key, -1, transient);
        const rc = c.sqlite3_step(self.st_size);
        const out: i64 = if (rc == c.SQLITE_ROW) @intCast(c.sqlite3_column_int64(self.st_size, 0)) else -1;
        _ = c.sqlite3_reset(self.st_size);
        return out;
    }

    /// Reads cached payload for `key` into `out[0..cap]`.
    /// Returns `-1` on miss, or the true blob byte size `n` on hit.
    /// If `out != null` and `n > cap`, no bytes are copied so the caller can
    /// reallocate a buffer of size `n` and retry cleanly without truncation.
    pub fn get(self: *BlobCache, key: [*:0]const u8, out: ?[*]u8, cap: usize) i64 {
        self.lock.acquire();
        defer self.lock.release();
        _ = c.sqlite3_reset(self.st_get);
        const transient: c.sqlite3_destructor_type = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
        _ = c.sqlite3_bind_text(self.st_get, 1, key, -1, transient);
        const rc = c.sqlite3_step(self.st_get);
        if (rc != c.SQLITE_ROW) {
            _ = c.sqlite3_reset(self.st_get);
            return -1;
        }
        const n: usize = @intCast(@max(0, c.sqlite3_column_bytes(self.st_get, 0)));
        if (out) |dst| {
            if (n > cap) {
                _ = c.sqlite3_reset(self.st_get);
                return @intCast(n);
            }
            if (n > 0) {
                if (c.sqlite3_column_blob(self.st_get, 0)) |src_raw| {
                    const src: [*]const u8 = @ptrCast(src_raw);
                    @memcpy(dst[0..n], src[0..n]);
                }
            }
        } else {
            _ = c.sqlite3_reset(self.st_get);
            return @intCast(n);
        }
        _ = c.sqlite3_reset(self.st_get);

        // Update LRU access counter on completed read
        _ = c.sqlite3_reset(self.st_touch);
        _ = c.sqlite3_bind_int64(self.st_touch, 1, self.tick.fetchAdd(1, .monotonic));
        _ = c.sqlite3_bind_text(self.st_touch, 2, key, -1, transient);
        _ = c.sqlite3_step(self.st_touch);
        _ = c.sqlite3_reset(self.st_touch);
        return @intCast(n);
    }

    pub fn remove(self: *BlobCache, key: [*:0]const u8) i64 {
        self.lock.acquire();
        defer self.lock.release();
        _ = c.sqlite3_reset(self.st_del);
        const transient: c.sqlite3_destructor_type = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
        _ = c.sqlite3_bind_text(self.st_del, 1, key, -1, transient);
        _ = c.sqlite3_step(self.st_del);
        _ = c.sqlite3_reset(self.st_del);
        return @intCast(c.sqlite3_changes64(self.db));
    }

    fn statsLocked(self: *BlobCache, kind: i64) i64 {
        const sql: [*:0]const u8 = if (kind == 0)
            "SELECT COUNT(*) FROM blobs;"
        else
            "SELECT COALESCE(SUM(byte_size), 0) FROM blobs;";
        var st: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &st, null) != c.SQLITE_OK or st == null) return 0;
        defer _ = c.sqlite3_finalize(st.?);
        return if (c.sqlite3_step(st.?) == c.SQLITE_ROW) @intCast(c.sqlite3_column_int64(st.?, 0)) else 0;
    }

    pub fn stats(self: *BlobCache, kind: i64) i64 {
        self.lock.acquire();
        defer self.lock.release();
        return self.statsLocked(kind);
    }

    fn evictLruLocked(self: *BlobCache, target_bytes_in: i64) i64 {
        const limit = if (target_bytes_in >= 0) target_bytes_in else self.max_bytes;
        var total = self.statsLocked(1);
        if (total <= limit) return 0;

        var evicted: i64 = 0;
        var st_old: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, "SELECT k, byte_size FROM blobs ORDER BY last_accessed ASC LIMIT 64;", -1, &st_old, null) != c.SQLITE_OK or st_old == null) return 0;
        defer _ = c.sqlite3_finalize(st_old.?);

        var keys: std.ArrayListUnmanaged([:0]u8) = .empty;
        defer {
            for (keys.items) |k| self.allocator.free(k);
            keys.deinit(self.allocator);
        }

        const in_tx = c.sqlite3_exec(self.db, "BEGIN IMMEDIATE;", null, null, null) == c.SQLITE_OK;
        var tx_ok = true;

        while (total > limit) {
            keys.clearRetainingCapacity();
            _ = c.sqlite3_reset(st_old.?);
            while (c.sqlite3_step(st_old.?) == c.SQLITE_ROW) {
                if (c.sqlite3_column_text(st_old.?, 0)) |kp| {
                    const sz: i64 = @intCast(c.sqlite3_column_int64(st_old.?, 1));
                    const ks = std.mem.span(@as([*:0]const u8, @ptrCast(kp)));
                    const dup = self.allocator.allocSentinel(u8, ks.len, 0) catch break;
                    @memcpy(dup[0..ks.len], ks);
                    keys.append(self.allocator, dup) catch {
                        self.allocator.free(dup);
                        break;
                    };
                    total -= sz;
                    if (total <= limit) break;
                }
            }
            if (keys.items.len == 0) break;
            for (keys.items) |k| {
                _ = c.sqlite3_reset(self.st_del);
                const transient: c.sqlite3_destructor_type = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
                _ = c.sqlite3_bind_text(self.st_del, 1, k.ptr, -1, transient);
                const drc = c.sqlite3_step(self.st_del);
                _ = c.sqlite3_reset(self.st_del);
                if (drc != c.SQLITE_DONE) tx_ok = false;
                evicted += 1;
                self.allocator.free(k);
            }
            keys.items.len = 0;
            if (!tx_ok) break;
        }

        if (in_tx) {
            if (tx_ok) {
                _ = c.sqlite3_exec(self.db, "COMMIT;", null, null, null);
            } else {
                _ = c.sqlite3_exec(self.db, "ROLLBACK;", null, null, null);
                return 0;
            }
        }
        return evicted;
    }

    pub fn evictLru(self: *BlobCache, target_bytes_in: i64) i64 {
        self.lock.acquire();
        defer self.lock.release();
        return self.evictLruLocked(target_bytes_in);
    }
};

fn prep(db: *c.sqlite3, sql: [*:0]const u8) !*c.sqlite3_stmt {
    var st: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &st, null) != c.SQLITE_OK or st == null) return error.PrepareFailed;
    return st.?;
}
