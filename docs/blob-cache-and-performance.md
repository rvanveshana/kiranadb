# BlobCache & Performance Tuning

**KiranaDB** pairs its relational ORM with a dedicated, pure-async **zero-copy LRU `BlobCache`** (`lib/kiranadb/blob_cache.krn`) backed by a single WAL-mode SQLite file, plus a tunable 1-writer / N-reader concurrency engine. This guide covers both the complete `BlobCache` API and practical performance tuning for large local-first KiranaLang apps.

---

## 1. Why `BlobCache` Beats Loose Files on Disk

Desktop creative apps, AI pipelines, and media browsers often cache tens of thousands of thumbnails, decoded RGBA frames, or `f32` embedding vectors. Writing 50,000 loose files into `%TEMP%` or `.cache/` hits severe OS bottlenecks:

- **Antivirus real-time scanning**: On Windows, Windows Defender intercepts every `CreateFile` / file close on loose files, adding milliseconds of overhead per thumbnail read/write.
- **Filesystem metadata churn**: Directory enumeration, NTFS MFT fragmentation, and recursive cleanup of 50,000 tiny files stall UI threads and waste disk clusters (4 KB minimum allocation per file).
- **Manual LRU complexity**: Tracking access timestamps across loose files requires slow directory walks (`stat`) and fragile external manifests.

`BlobCache` consolidates every binary asset into a **single WAL-mode SQLite database** with:
- **Zero base64 encoding**: Copies raw `kirana.buffers` bytes directly across FFI (`kdb_cache_put` / `kdb_cache_get`).
- **8 KB SQLite pages** (`PRAGMA page_size=8192;`) to minimize overflow-page fragmentation for 10 KB–200 KB thumbnails.
- **256 MB memory-mapped I/O** (`PRAGMA mmap_size=268435456;`) for sub-millisecond reads from the OS page cache.
- **`WITHOUT ROWID` clustered primary key** (`blobs(k PRIMARY KEY)`) so key lookups require a single B-tree search instead of an index lookup plus rowid indirection.
- **Five persistent pre-compiled prepared statements** (`st_put`, `st_get`, `st_size`, `st_touch`, `st_del`) kept compiled for the lifetime of the cache handle—eliminating SQL parsing overhead on every hit.

```mermaid
flowchart LR
    App["KiranaLang App (UI / Worker)"] -->|"put(key, buf) / fetch(key)"| API["BlobCache Async & Sync API"]
    API --> Stmts["5 Pre-Compiled Statements (put/get/size/touch/del)"]
    Stmts --> Table["blobs (WITHOUT ROWID, 8 KB pages, WAL + 256 MB mmap)"]
    Stmts --> Tick["Monotonic Atomic LRU Tick Counter"]
    Table --> Idx["idx_blobs_lru (last_accessed)"]
    Idx --> Evict["evict_lru() 64-Key Batched Eviction"]
```

### Exact Internal Schema & PRAGMAs (`src/blob_cache.zig`)

```sql
CREATE TABLE IF NOT EXISTS blobs (
    k TEXT PRIMARY KEY,
    v BLOB NOT NULL,
    byte_size INTEGER NOT NULL,
    last_accessed INTEGER NOT NULL
) WITHOUT ROWID;

CREATE INDEX IF NOT EXISTS idx_blobs_lru ON blobs(last_accessed);
```

| PRAGMA / Setting | Applied To | Exact Value |
| :--- | :--- | :--- |
| `sqlite3_busy_timeout` | All caches | `10000` ms |
| `PRAGMA page_size` | All caches | `8192` bytes (8 KB) |
| `PRAGMA temp_store` | All caches | `MEMORY` |
| `PRAGMA journal_mode` | File-backed caches | `WAL` |
| `PRAGMA synchronous` | File-backed caches | `NORMAL` |
| `PRAGMA mmap_size` | File-backed caches | `268435456` (256 MiB) |

---

## 2. Complete `BlobCache` API Reference

### Opening a `BlobCache`

```kirana
from kiranadb import open_blob_cache

cache = await open_blob_cache(path: str, max_mb: int = 512, lib_path: str = "")
```

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `path` | `str` | *(required)* | Path to the SQLite cache file (e.g. `"thumbs.cache.db"`) or `":memory:"` for ephemeral/test caches. |
| `max_mb` | `int` | `512` | Target LRU byte ceiling in megabytes (`max_bytes = max_mb * 1024 * 1024`). Any value `<= 0` automatically defaults to `512` MB. |
| `lib_path` | `str` | `""` | Optional explicit path to the native KiranaDB shared library (uses `loader.krn` auto-discovery when `""`). |

### Async Methods (Recommended for UI & Concurrent Apps)

| Method | Signature | Return Value (`await`) | Behavior |
| :--- | :--- | :--- | :--- |
| `put` | `put(key: str, buf)` | `int` (bytes written) | `INSERT OR REPLACE` binary `buf` under `key`, stamps `last_accessed` with monotonic atomic tick. Raises `"BlobCache put failed for key: <key>"` on error. |
| `fetch` | `fetch(key: str)` | `buffer \| none` | Probes byte size (`kdb_cache_size`), allocates exact `bytes_alloc(sz)`, copies payload directly into buffer, and bumps `last_accessed` via `st_touch`. Returns `none` on cache miss. |
| `size` | `size(key: str)` | `int` | Returns stored `byte_size` without allocating or copying the blob payload, or `-1` if `key` is absent. |
| `has` | `has(key: str)` | `bool` | Fast existence check (`kdb_cache_size >= 0`) without reading the blob payload or touching LRU order. |
| `delete` | `delete(key: str)` | `int` | Deletes `key` and returns `1` if removed or `0` if absent. |
| `evict_lru` | `evict_lru(max_bytes: int = -1)` | `int` (entries evicted) | Evicts least-recently-used entries in 64-key batches until total stored bytes `<= limit`. Pass `-1` (default) to enforce `max_mb * 1024 * 1024`, or pass an explicit byte cap. |
| `stats` | `stats()` | `{"count": int, "bytes": int}` | Returns total cached entry count and exact total payload bytes (`COALESCE(SUM(byte_size), 0)`). |
| `close` | `close()` | `none` | Finalizes all 5 prepared statements, runs `SQLITE_CHECKPOINT_TRUNCATE` (file-backed caches), and closes the SQLite handle. Idempotent. |

### Synchronous Variants (For Tight Worker Loops)

When you are already executing inside a dedicated background worker task and want to avoid spawning extra async hops per item, `BlobCache` exposes four direct synchronous methods:

| Sync Method | Signature | Return Value | Equivalent Async Method |
| :--- | :--- | :--- | :--- |
| `put_sync` | `put_sync(key: str, buf) -> int` | Bytes written | `await cache.put(key, buf)` |
| `get_sync` | `get_sync(key: str)` | `buffer \| none` | `await cache.fetch(key)` |
| `stats_sync` | `stats_sync() -> dict` | `{"count": int, "bytes": int}` | `await cache.stats()` |
| `close_sync` | `close_sync()` | `none` | `await cache.close()` |

---

## 3. Complete Runnable `BlobCache` Example

```kirana
# kirana: language=en
from kirana.buffers import bytes_alloc, fill, get, from_string, to_string
from kiranadb import open_blob_cache

# Open a persistent 256 MB thumbnail cache (use ":memory:" in unit tests)
cache = await open_blob_cache(":memory:", max_mb=256)

try:
    # Prepare sample binary payloads
    thumb_a = bytes_alloc(1024)
    fill(thumb_a, 0x11)
    thumb_b = bytes_alloc(1024)
    fill(thumb_b, 0x22)
    thumb_c = bytes_alloc(1024)
    fill(thumb_c, 0x33)

    # Store with structured cache keys: "<domain>:<asset_id>:<variant>:<mtime>"
    await cache.put("thumb:img_01:360:1700001", thumb_a)
    await cache.put("thumb:img_02:360:1700002", thumb_b)
    await cache.put("thumb:img_03:360:1700003", thumb_c)

    # Fast existence and size checks (zero payload allocation)
    print("Has img_01:", await cache.has("thumb:img_01:360:1700001"))   # true
    print("Size img_01:", await cache.size("thumb:img_01:360:1700001")) # 1024
    print("Size missing:", await cache.size("thumb:missing"))           # -1

    # Fetch img_01 -> bumps its LRU tick so img_02 becomes the oldest entry!
    buf = await cache.fetch("thumb:img_01:360:1700001")
    if buf != none:
        print("Fetched byte[0]:", get(buf, 0)) # 17 (0x11)

    # Inspect cache usage
    st = await cache.stats()
    print("Before eviction -> count:", st["count"], "bytes:", st["bytes"]) # 3, 3072

    # Evict down to 2048 bytes (drops least-recently-used img_02)
    evicted = await cache.evict_lru(2048)
    print("Evicted entries:", evicted)                                     # 1
    print("img_02 still cached?:", await cache.has("thumb:img_02:360:1700002")) # false
    print("img_01 still cached?:", await cache.has("thumb:img_01:360:1700001")) # true

    # Delete a specific entry explicitly
    removed = await cache.delete("thumb:img_03:360:1700003")
    print("Deleted img_03:", removed) # 1
finally:
    await cache.close()
```

### Understanding Explicit LRU Eviction

> [!IMPORTANT]
> **`put()` does NOT trigger LRU eviction automatically.** By design, `put()` remains strictly constant-time (`O(log N)` B-tree insert) so burst imports of 1,000 thumbnails never stall mid-stream. Call `await cache.evict_lru()` (which uses your configured `max_mb` budget by default) on a cadence—for example:
> - Once after every batch of 200 writes,
> - On a background idle timer, or
> - Right before `await cache.close()` on application shutdown.

Internally, `evict_lru(max_bytes)` reads up to 64 oldest keys per pass using the `idx_blobs_lru` index (`SELECT k, byte_size FROM blobs ORDER BY last_accessed ASC LIMIT 64;`), deletes them via `st_del`, and repeats until `total <= limit`. Using a monotonic atomic `tick` counter (instead of wall-clock timestamps) guarantees deterministic LRU ordering even if the user changes their system clock or two writes land in the same millisecond.

---

## 4. WAL Concurrency Tuning

### Sizing `readers` in `open_db(path, readers=4)`

KiranaDB clamps `readers` to `0..16`. Each connection (1 writer + `N` readers) allocates up to 16 MiB of SQLite page cache (`PRAGMA cache_size=-16384;`) once warm:

| Application Profile | Recommended `readers` | Peak Warm Page Cache | Why |
| :--- | :---: | :---: | :--- |
| CLI tool / migration runner / unit test | `1` | ~32 MiB | Minimal memory footprint, fast startup |
| Desktop studio app (UI grid + background indexer) | `4` *(default)* | ~80 MiB | Smooth 60 FPS UI queries while indexer writes concurrently |
| Read-heavy local server / AI retrieval service | `8`–`16` | ~144–272 MiB | Maximizes parallel multi-core `SELECT` / FTS5 / JSON1 throughput |
| In-memory DB (`:memory:`) | `1` (forced `0` internally) | ~16 MiB | All queries share the single writer connection |

### Launching Parallel Async Queries

A common mistake in async code is awaiting each independent read sequentially instead of fanning them out across the WAL reader pool!

```kirana
# SLOWER: sequential (uses only 1 reader at a time)
total   = await db.objects(Photo).count()
keepers = await db.objects(Photo).filter("status", "=", 1).limit(50).all()
favs    = await db.objects(Photo).where_eq({"favorite": true}).count()

# FASTER: fan out all 3 tasks first so they run simultaneously on separate WAL readers!
t_total   = db.objects(Photo).count()
t_keepers = db.objects(Photo).filter("status", "=", 1).limit(50).all()
t_favs    = db.objects(Photo).where_eq({"favorite": true}).count()

total   = await t_total
keepers = await t_keepers
favs    = await t_favs
```

---

## 5. Batching Bulk Writes

In SQLite WAL mode, every standalone `await db.objects(Model).create(...)` opens and commits its own transaction. Inserting 10,000 rows one-by-one commits 10,000 separate WAL frames; batching them with `bulk_create(...)`, `execute_many(...)`, or `db.atomic(fn)` commits once and reuses a single compiled prepared statement—typically **50× to 200× faster**.

### Chunked Batch Import Pattern

For very large imports (50,000+ rows), chunk into batches of **1,000–5,000 rows** per `bulk_create` call rather than one giant 500,000-row transaction. Chunking keeps memory low, allows interactive writers (like user clicks) to interleave between chunks, and lets WAL checkpoints run periodically:

```kirana
def import_in_chunks(db, model_spec, all_rows: list, chunk_size: int = 2000) -> int:
    total = 0
    i = 0
    n = all_rows.length()
    while i < n:
        end = i + chunk_size
        if end > n:
            end = n
        batch = []
        j = i
        while j < end:
            batch.append(all_rows[j])
            j = j + 1
        total = total + (await db.objects(model_spec).bulk_create(batch))
        i = end
    # Compact the WAL file after a large import
    await db.checkpoint()
    return total
```

---

## 6. Indexing Strategy & Query Plan Verification

### Indexing Rules of Thumb

1. **Never over-index write-heavy tables**: Every secondary index slows down `INSERT`, `UPDATE`, and `DELETE`. Index only columns that actually appear in `WHERE`, `ORDER BY`, or `JOIN` clauses.
2. **Skip redundant single-column indexes**:
   - `primary_key=true` and `unique=true` columns already have SQLite B-tree indexes (KiranaDB automatically avoids creating duplicate `idx_` indexes for them).
   - If you declare `composite_indexes=[["album_id", "status", "sharpness"]]`, set `index=false` on `album_id` because the composite index already covers lookups on `album_id` alone.
3. **Order composite index columns as Equality → Range / Sort**:
   Put `=` / `IN` filter columns first, and `>`, `<`, `>=`, `<=`, or `order_by(...)` columns last.
4. **Use `.select([...])` to avoid reading heavy blobs/JSON**:
   When rendering a 10,000-item list or grid, project only the columns displayed (`db.objects(Photo).select(["id", "filename", "status", "sharpness"]).values()`) instead of fetching large `JsonField` or `BlobField` columns on every row.
5. **Prefer keyset pagination over deep `OFFSET`**:
   `OFFSET 50000 LIMIT 50` forces SQLite to walk and discard 50,000 rows. For infinite scrolling, filter by the last seen sort key instead:
   ```kirana
   # Keyset pagination (constant O(log N) speed at page 1 or page 1,000!)
   next_page = await db.objects(Photo)
       .filter("captured_at", "<", last_captured_at)
       .order_by("-captured_at")
       .limit(50)
       .all()
   ```

### Inspecting Real SQLite Query Plans (`EXPLAIN QUERY PLAN`)

Because KiranaDB's statement router recognizes `EXPLAIN ` as read-only SQL, you can verify whether your `QuerySet` actually uses an index directly from KiranaLang!

```kirana
qs = db.objects(Photo)
    .where_eq({"album_id": "alb_1", "status": 1})
    .order_by("-sharpness")
    .limit(50)

compiled = qs.build_select_sql()
plan_rows = await db.query("EXPLAIN QUERY PLAN " + compiled["sql"], compiled["params"])
for row in plan_rows:
    print("PLAN:", row["detail"])
```

- **Good output**: `SEARCH photos USING INDEX idx_photos_album_id_status_sharpness (album_id=? AND status=?)`
- **Warning sign**: `SCAN photos` (full table scan) or `USE TEMP B-TREE FOR ORDER BY` — add or reorder a `composite_indexes` entry to match your filter and sort columns.

---

## 7. WAL Maintenance & Disk Footprint

- Call `await db.checkpoint()` after huge bulk imports or deletes, and right before copying/archiving the `.db` file.
- Remember that `await db.close()` and `await cache.close()` both execute `SQLITE_CHECKPOINT_TRUNCATE` automatically on file-backed databases, leaving a clean single `.db` file with a 0-byte `-wal` file on normal shutdown.
- If a table shrinks dramatically after deleting millions of rows and you want to return freed pages to the OS filesystem, run `await db.exec("VACUUM;")` during an offline maintenance step.

---

## Related Guides

- [Getting Started & Connections](getting-started-and-connections.md) — Native discovery, WAL pool configuration, and error handling.
- [Models & Fields Reference](models-and-fields.md) — Defining fields and `composite_indexes`.
- [QuerySet, CRUD & Transactions](queryset-and-crud.md) — Lookup operators, `select()`, bulk mutations, and `db.atomic()`.
- [Auto-Migrations Internals](auto-migrations-internals.md) — Declarative schema diffing and `_kiranadb_migrations`.
