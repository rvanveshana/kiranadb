const std = @import("std");
const core = @import("kiranadb_core");
const Pool = core.engine.Pool;
const Stmt = core.stmt.Stmt;
const BlobCache = core.blob_cache.BlobCache;

test "wal pool crud and prepared statements" {
    const pool = try Pool.open(std.testing.allocator, ":memory:", 2);
    defer pool.close();

    try std.testing.expectEqual(@as(i64, 0), pool.execWriter("CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT, score REAL, data BLOB);"));

    const ins = Stmt.prepare(pool, "INSERT INTO items(name, score, data) VALUES(?1, ?2, ?3);").?;
    try std.testing.expectEqual(@as(i64, 0), ins.bindText(1, "alpha"));
    try std.testing.expectEqual(@as(i64, 0), ins.bindDouble(2, 9.5));
    const payload = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    try std.testing.expectEqual(@as(i64, 0), ins.bindBlob(3, &payload, payload.len));
    try std.testing.expectEqual(@as(i64, 0), ins.step());
    ins.finalize();

    try std.testing.expectEqual(@as(i64, 1), pool.lastInsertRowid());

    const sel = Stmt.prepare(pool, "SELECT id, name, score, data FROM items WHERE id = ?1;").?;
    defer sel.finalize();
    _ = sel.bindInt(1, 1);
    try std.testing.expectEqual(@as(i64, 1), sel.step());
    try std.testing.expectEqual(@as(i64, 1), sel.columnInt(0));
    try std.testing.expectEqualStrings("alpha", std.mem.span(sel.columnText(1)));
    try std.testing.expectApproxEqAbs(@as(f64, 9.5), sel.columnDouble(2), 1e-6);
    var out: [4]u8 = undefined;
    try std.testing.expectEqual(@as(i64, 4), sel.columnBlob(3, &out, out.len));
    try std.testing.expectEqualSlices(u8, &payload, &out);
}

test "blob cache put get and lru eviction" {
    const cache = try BlobCache.open(std.testing.allocator, ":memory:", 1);
    defer cache.close();

    var a: [64]u8 = @splat(0xAA);
    var b: [64]u8 = @splat(0xBB);
    var c_buf: [64]u8 = @splat(0xCC);
    try std.testing.expectEqual(@as(i64, 64), cache.put("k1", &a, a.len));
    try std.testing.expectEqual(@as(i64, 64), cache.put("k2", &b, b.len));
    try std.testing.expectEqual(@as(i64, 64), cache.put("k3", &c_buf, c_buf.len));

    // Touch k1 so k2 becomes the oldest entry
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
