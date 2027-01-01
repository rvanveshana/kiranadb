const std = @import("std");
const core = @import("kiranadb_core");
const Pool = core.engine.Pool;
const Stmt = core.stmt.Stmt;
const BlobCache = core.blob_cache.BlobCache;

extern "c" fn remove(path: [*:0]const u8) c_int;

fn cleanupDbFiles(base: []const u8) void {
    var buf: [256]u8 = undefined;
    const suffixes = [_][]const u8{ "", "-wal", "-shm" };
    for (suffixes) |sfx| {
        const p = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}{s}", .{ base, sfx }) catch continue;
        buf[p.len] = 0;
        _ = remove(@ptrCast(&buf[0]));
    }
}

test "wal pool crud, bounds safety, and prepared statements" {
    const pool = try Pool.open(std.testing.allocator, ":memory:", 2);
    defer pool.close();

    try std.testing.expectEqual(@as(i64, 0), pool.execWriter("CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT, score REAL, data BLOB);"));

    const ins = Stmt.prepare(pool, "INSERT INTO items(name, score, data) VALUES(?1, ?2, ?3);").?;
    try std.testing.expectEqual(@as(i64, -1), ins.bindInt(0, 123));
    try std.testing.expectEqual(@as(i64, -1), ins.bindInt(-5, 123));
    try std.testing.expectEqual(@as(i64, 0), ins.bindText(1, "alpha"));
    try std.testing.expectEqual(@as(i64, 0), ins.bindDouble(2, 9.5));
    const payload = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    try std.testing.expectEqual(@as(i64, 0), ins.bindBlob(3, &payload, payload.len));
    try std.testing.expectEqual(@as(i64, 0), ins.step());
    try std.testing.expectEqual(@as(i64, 1), ins.changes());
    try std.testing.expectEqual(@as(i64, 1), ins.lastInsertRowid());
    ins.finalize();

    const sel = Stmt.prepare(pool, "SELECT id, name, score, data FROM items WHERE id = ?1;").?;
    defer sel.finalize();
    _ = sel.bindInt(1, 1);
    try std.testing.expectEqual(@as(i64, 1), sel.step());
    try std.testing.expectEqual(@as(i64, 1), sel.columnInt(0));
    try std.testing.expectEqual(@as(i64, 0), sel.columnInt(-1));
    try std.testing.expectEqual(@as(i64, 0), sel.columnInt(99));
    try std.testing.expectEqual(@as(i64, 5), sel.columnType(99));
    try std.testing.expectEqualStrings("alpha", std.mem.span(sel.columnText(1)));
    try std.testing.expectApproxEqAbs(@as(f64, 9.5), sel.columnDouble(2), 1e-6);
    var out: [4]u8 = undefined;
    try std.testing.expectEqual(@as(i64, 4), sel.columnBlob(3, &out, out.len));
    try std.testing.expectEqualSlices(u8, &payload, &out);
}

test "on-disk wal pool, reader routing, writable cte, comments, and read-your-own-writes" {
    const db_path_str = ".zig-cache/zig_test_wal_pool.db";
    cleanupDbFiles(db_path_str);
    defer cleanupDbFiles(db_path_str);

    const pool = try Pool.open(std.testing.allocator, ".zig-cache/zig_test_wal_pool.db", 4);
    defer pool.close();

    try std.testing.expectEqual(@as(usize, 4), pool.reader_count);
    try std.testing.expectEqual(@as(i64, 0), pool.execWriter("CREATE TABLE kv(id INTEGER PRIMARY KEY, k TEXT UNIQUE, v INTEGER);"));

    // Verify WAL mode is active
    {
        const st = Stmt.prepare(pool, "PRAGMA journal_mode;").?;
        defer st.finalize();
        try std.testing.expectEqual(@as(i64, 1), st.step());
        try std.testing.expect(std.ascii.eqlIgnoreCase("wal", std.mem.span(st.columnText(0))));
    }

    // Read-your-own-writes inside BEGIN IMMEDIATE on disk with readers=4
    try std.testing.expectEqual(@as(i64, 0), pool.execWriter("BEGIN IMMEDIATE;"));
    try std.testing.expect(pool.isTxOwner());
    try std.testing.expectEqual(@as(i64, 0), pool.execWriter("INSERT INTO kv(k, v) VALUES('uncommitted', 42);"));
    {
        const st = Stmt.prepare(pool, "SELECT v FROM kv WHERE k = 'uncommitted';").?;
        defer st.finalize();
        try std.testing.expect(st.is_writer);
        try std.testing.expectEqual(@as(i64, 1), st.step());
        try std.testing.expectEqual(@as(i64, 42), st.columnInt(0));
    }
    try std.testing.expectEqual(@as(i64, 0), pool.execWriter("ROLLBACK;"));
    try std.testing.expect(!pool.isTxOwner());

    // After rollback, reader pool sees 0 rows
    {
        const st = Stmt.prepare(pool, "SELECT COUNT(*) FROM kv;").?;
        defer st.finalize();
        try std.testing.expect(!st.is_writer);
        try std.testing.expectEqual(@as(i64, 1), st.step());
        try std.testing.expectEqual(@as(i64, 0), st.columnInt(0));
    }

    // Writable CTE with leading comments must route to writer and succeed
    {
        const cte = Stmt.prepare(pool, "-- leading comment\n/* block */ WITH src(k, v) AS (SELECT 'cte_key', 77) INSERT INTO kv(k, v) SELECT k, v FROM src;").?;
        defer cte.finalize();
        try std.testing.expect(cte.is_writer);
        try std.testing.expectEqual(@as(i64, 0), cte.step());
    }

    // Read with leading SQL comment routes to reader and sees committed row
    {
        const sel = Stmt.prepare(pool, "/* read comment */ SELECT v FROM kv WHERE k = 'cte_key';").?;
        defer sel.finalize();
        try std.testing.expect(!sel.is_writer);
        try std.testing.expectEqual(@as(i64, 1), sel.step());
        try std.testing.expectEqual(@as(i64, 77), sel.columnInt(0));
    }

    // Multi-threaded transaction exclusivity: writer thread 2 waits cleanly for writer thread 1
    const WorkerCtx = struct {
        pool: *Pool,
        failed: std.atomic.Value(bool) = .init(false),
    };
    var ctx = WorkerCtx{ .pool = pool };

    try std.testing.expectEqual(@as(i64, 0), pool.execWriter("BEGIN IMMEDIATE;"));
    try std.testing.expectEqual(@as(i64, 0), pool.execWriter("INSERT INTO kv(k, v) VALUES('t1', 1);"));

    const t2 = try std.Thread.spawn(.{}, struct {
        fn run(c: *WorkerCtx) void {
            if (c.pool.execWriter("INSERT INTO kv(k, v) VALUES('t2', 2);") != 0) {
                c.failed.store(true, .release);
            }
        }
    }.run, .{&ctx});

    try std.testing.expectEqual(@as(i64, 0), pool.execWriter("COMMIT;"));
    t2.join();
    try std.testing.expect(!ctx.failed.load(.acquire));

    const cnt = Stmt.prepare(pool, "SELECT COUNT(*) FROM kv;").?;
    defer cnt.finalize();
    try std.testing.expectEqual(@as(i64, 1), cnt.step());
    try std.testing.expectEqual(@as(i64, 3), cnt.columnInt(0));
}

test "blob cache put get, toctou size contract, and lru eviction" {
    const cache = try BlobCache.open(std.testing.allocator, ":memory:", 1);
    defer cache.close();

    var a: [64]u8 = @splat(0xAA);
    var b: [64]u8 = @splat(0xBB);
    var c_buf: [64]u8 = @splat(0xCC);
    try std.testing.expectEqual(@as(i64, 64), cache.put("k1", &a, a.len));
    try std.testing.expectEqual(@as(i64, 64), cache.put("k2", &b, b.len));
    try std.testing.expectEqual(@as(i64, 64), cache.put("k3", &c_buf, c_buf.len));

    // Too-small output buffer returns true needed size (64) without truncating
    var tiny: [8]u8 = @splat(0);
    try std.testing.expectEqual(@as(i64, 64), cache.get("k1", &tiny, tiny.len));
    try std.testing.expectEqual(@as(u8, 0), tiny[0]);

    // Exact read touches k1 so k2 becomes the oldest entry
    var out: [64]u8 = undefined;
    try std.testing.expectEqual(@as(i64, 64), cache.get("k1", &out, out.len));
    try std.testing.expectEqual(@as(u8, 0xAA), out[0]);

    try std.testing.expectEqual(@as(i64, 3), cache.stats(0));
    try std.testing.expectEqual(@as(i64, 192), cache.stats(1));

    const evicted = cache.evictLru(128);
    try std.testing.expectEqual(@as(i64, 1), evicted);
    try std.testing.expectEqual(@as(i64, -1), cache.sizeOf("k2"));
    try std.testing.expectEqual(@as(i64, 64), cache.sizeOf("k1"));
}

test "on-disk blob cache page_size=8192, reopen lru persistence, and auto-eviction" {
    const cache_path_str = ".zig-cache/zig_test_blob_cache.db";
    cleanupDbFiles(cache_path_str);
    defer cleanupDbFiles(cache_path_str);

    // Session 1: write k1, k2, k3 and touch k1 so k2 is LRU
    {
        const cache = try BlobCache.open(std.testing.allocator, ".zig-cache/zig_test_blob_cache.db", 1);
        defer cache.close();

        // Verify PRAGMA page_size=8192 took effect before WAL initialization
        var st_ps: ?*core.engine.c.sqlite3_stmt = null;
        try std.testing.expectEqual(core.engine.c.SQLITE_OK, core.engine.c.sqlite3_prepare_v2(cache.db, "PRAGMA page_size;", -1, &st_ps, null));
        defer _ = core.engine.c.sqlite3_finalize(st_ps.?);
        try std.testing.expectEqual(core.engine.c.SQLITE_ROW, core.engine.c.sqlite3_step(st_ps.?));
        try std.testing.expectEqual(@as(i64, 8192), core.engine.c.sqlite3_column_int64(st_ps.?, 0));

        var a: [64]u8 = @splat(0x11);
        var b: [64]u8 = @splat(0x22);
        var d: [64]u8 = @splat(0x33);
        try std.testing.expectEqual(@as(i64, 64), cache.put("k1", &a, a.len));
        try std.testing.expectEqual(@as(i64, 64), cache.put("k2", &b, b.len));
        try std.testing.expectEqual(@as(i64, 64), cache.put("k3", &d, d.len));

        var out: [64]u8 = undefined;
        try std.testing.expectEqual(@as(i64, 64), cache.get("k1", &out, out.len));
    }

    // Session 2: reopen and verify tick seeded above previous entries + auto-eviction
    {
        const cache = try BlobCache.open(std.testing.allocator, ".zig-cache/zig_test_blob_cache.db", 1);
        defer cache.close();

        var e: [64]u8 = @splat(0x44);
        try std.testing.expectEqual(@as(i64, 64), cache.put("k4", &e, e.len));

        // Evicting down to 192 bytes must evict k2 (oldest from session 1), NOT k4!
        try std.testing.expectEqual(@as(i64, 1), cache.evictLru(192));
        try std.testing.expectEqual(@as(i64, -1), cache.sizeOf("k2"));
        try std.testing.expectEqual(@as(i64, 64), cache.sizeOf("k4"));

        // Auto-eviction on put() when exceeding 1 MiB budget
        const big = try std.testing.allocator.alloc(u8, 600 * 1024);
        defer std.testing.allocator.free(big);
        @memset(big, 0x55);
        try std.testing.expectEqual(@as(i64, 600 * 1024), cache.put("big1", big.ptr, big.len));
        try std.testing.expectEqual(@as(i64, 600 * 1024), cache.put("big2", big.ptr, big.len));
        try std.testing.expect(cache.stats(1) <= 1024 * 1024);
        try std.testing.expectEqual(@as(i64, 600 * 1024), cache.sizeOf("big2"));
    }
}
