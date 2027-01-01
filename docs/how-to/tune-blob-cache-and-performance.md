# How to Tune BlobCache and Query Performance

Size LRU BlobCache byte budgets, invalidate stale entries, design composite indexes, avoid full table scans with EXPLAIN QUERY PLAN, and tune WAL throughput.

Keeping desktop applications responsive at 60 FPS under heavy background indexing comes down to two practices: separating binary payloads from relational metadata via `BlobCache`, and ensuring hot queries use covering or composite B-tree indexes.

## Separate Binary Thumbnails From Relational Tables

Store small permanent binary values (< 32 KB, such as 512-dim `f32` vectors, pHashes, or SHA-256 digests) inline in a `BlobField`. Store larger or evictable binary payloads (thumbnails, decoded RAW previews, waveform renders) in a dedicated `BlobCache`:

- Relational table pages stay compact, so `SELECT` scans and index lookups stay in SQLite's 16 MiB per-connection page cache.
- Packing tens of thousands of thumbnails into one 8 KB-page WAL SQLite file eliminates loose-file antivirus scans (such as Windows Defender per-file hooks) and NTFS MFT directory churn.

## Configure `BlobCache` Capacity and Byte Budgets

Open a persistent cache with an explicit `max_mb` cap (values `<= 0` default to `512` MiB in `src/blob_cache.zig`):

```kirana
# kirana: language=en
from kiranadb import open_blob_cache

cache = await open_blob_cache("thumbs.cache.db", max_mb=256)
```

How eviction works under the hood:

- **Automatic eviction on `put()`**: After writing a blob, `BlobCache.put` checks total stored bytes (`SELECT COALESCE(SUM(byte_size), 0) FROM blobs;`). If usage exceeds `max_mb * 1024 * 1024`, it immediately evicts the least-recently-used entries (`ORDER BY last_accessed ASC LIMIT 64`) in 64-key batches inside a `BEGIN IMMEDIATE` / `COMMIT` transaction.
- **Explicit trimming (`evict_lru`)**: Lower the active footprint temporarily (for example on low-disk warning or user settings change) without reopening the cache:

```kirana
# Trim to 64 MiB immediately
evicted = await cache.evict_lru(64 * 1024 * 1024)
print("Evicted thumbnails:", evicted)

# Clear the entire cache
await cache.evict_lru(0)
```

- **Restart-safe LRU ticks**: Reopening `"thumbs.cache.db"` seeds the monotonic tick from `MAX(last_accessed) + 1`, so entries touched in earlier sessions keep their exact relative recency.

## Implement Cache-Aside Loading and Invalidation

Use deterministic, versioned keys (`"photo:<id>:<size>:v<rev>"`) so edits invalidate stale previews cleanly—either by deleting the old key or by bumping the revision suffix:

```kirana
def get_or_render_thumb(cache, photo_id: str, width: int, rev: int, render_fn):
    key = "photo:" + photo_id + ":" + str(width) + ":v" + str(rev)
    hit = await cache.fetch(key)
    if hit != none:
        return hit
    buf = render_fn(photo_id, width)
    await cache.put(key, buf)
    return buf
```

When an image is deleted or re-edited in place without a revision suffix, remove the stale entries explicitly:

```kirana
await cache.delete("photo:p1:320")
await cache.delete("photo:p1:1024")
```

Inspect occupancy in diagnostics or a settings screen without disturbing LRU order (`has`, `size`, and `stats` do not update `last_accessed`):

```kirana
st = await cache.stats()
print("Cached blobs:", st["count"], "| MiB used:", st["bytes"] / (1024 * 1024))
```

## Design Composite Indexes for Equality-Then-Range/Sort Queries

SQLite B-tree indexes are leftmost-prefix structures. Order columns in `composite_indexes` with **equality filters first**, followed by **range filters or `ORDER BY` columns last**:

```kirana
Photo = define_model(
    "photos",
    {
        "id": TextField(primary_key=true),
        "album_id": ForeignKey("albums", nullable=true, index=false),
        "status": IntField(default=0),
        "sharpness": FloatField(default=0.0),
        "captured_at": DateTimeField(default=0)
    },
    composite_indexes=[
        ["album_id", "status", "sharpness"]
    ]
)
```

- Covers `WHERE album_id = ? AND status = ? ORDER BY sharpness DESC` without a temporary B-tree sort.
- Setting `index=false` on `album_id` avoids a redundant single-column index because the composite index already leads with `album_id`.
- Avoid indexing low-cardinality columns unless you filter on them frequently—every extra secondary index adds B-tree write work on `INSERT`, `UPDATE`, and `DELETE`.

## Skip Heavy Columns With `.select([...]).values()`

When populating a thumbnail grid or table view, project only the columns you display so SQLite skips reading and JSON-decoding large `JsonField` or `BlobField` payloads:

```kirana
grid_rows = await (
    db.objects(Photo)
    .where_eq({"album_id": "alb_1", "status": 1})
    .order_by("-sharpness")
    .limit(100)
    .select(["id", "path", "sharpness"])
    .values()
)
```

## Profile Real Query Plans With `EXPLAIN QUERY PLAN`

`QuerySet.build_select_sql()` compiles the exact parameterized SQL without executing it, making query profiling straightforward:

```kirana
qs = (
    db.objects(Photo)
    .where_eq({"album_id": "alb_1", "status": 1})
    .order_by("-sharpness")
    .limit(50)
)
compiled = qs.build_select_sql()
plan = await db.query("EXPLAIN QUERY PLAN " + compiled["sql"], compiled["params"])
for row in plan:
    print("PLAN:", row["detail"])
```

What to look for in `row["detail"]`:

- **Good**: `SEARCH photos USING INDEX idx_photos_album_id_status_sharpness (album_id=? AND status=?)`
- **Needs tuning**: `SCAN photos` (full table scan) or `USE TEMP B-TREE FOR ORDER BY` (missing sort column at the tail of your composite index).

## Optimize High-Throughput Writes

1. **Batch inserts**: Use `bulk_create()` or `execute_many()` instead of per-row `create()` calls—typically **50x–200x faster** because SQLite commits one WAL transaction instead of thousands.
2. **Chunk huge imports**: Commit 1,000–5,000 rows per batch so interactive writes are not blocked behind a single multi-second writer lock.
3. **Checkpoint after bulk loads**: Run `await db.checkpoint()` once a large ingest finishes so the `-wal` file does not grow unbounded while long-lived readers cycle.

## Related Pages

- [BlobCache and Driver API Reference](../reference/blob-cache-and-driver-api.md)
- [How to Manage Connections and WAL Mode](manage-connections-and-wal.md)
- [How to Write Complex Queries](write-complex-queries.md)
