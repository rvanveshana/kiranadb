# BlobCache & Performance Tuning

**KiranaDB** pairs its relational ORM with a dedicated, pure-async **zero-copy LRU `BlobCache`** (`lib/kiranadb/blob_cache.krn`) backed by a single WAL-mode SQLite file, plus a tunable 1-writer / N-reader concurrency engine.

---

## 1. Why `BlobCache` Outperforms Loose Cache Files

Storing 50,000 image thumbnails or decoded previews as individual files inside `%TEMP%` or `.cache/` hits three severe OS bottlenecks:
- **Antivirus real-time scanning**: On Windows, Windows Defender intercepts file opens/closes on loose files, adding milliseconds to every thumbnail lookup.
- **Filesystem metadata churn**: NTFS MFT fragmentation, 4 KB minimum cluster waste, and slow directory walks stall desktop UI grids.
- **Fragile manual LRU**: Tracking eviction order across thousands of loose files requires slow `stat` scans and external manifest files.

`BlobCache` packs every binary payload into a **single WAL-mode SQLite database** engineered for binary throughput:
- **8 KB pages configured before WAL**: `PRAGMA page_size=8192;` runs **before** `PRAGMA journal_mode=WAL;`, ensuring new caches adopt 8 KB pages that minimize overflow fragmentation for 10 KB–200 KB thumbnails.
- **256 MiB memory-mapped I/O**: `PRAGMA mmap_size=268435456;` serves hot thumbnails directly from the OS page cache.
- **`WITHOUT ROWID` clustered primary key**: `blobs(k TEXT PRIMARY KEY)` resolves lookups in a single B-tree search.
- **5 persistent prepared statements**: `put`, `get`, `size`, `touch`, and `delete` stay pre-compiled for the lifetime of the cache handle.
- **Restart-safe monotonic LRU ticks**: On `open()`, `BlobCache` seeds its atomic tick counter from `SELECT COALESCE(MAX(last_accessed), 0) + 1 FROM blobs;` so closing and reopening a cache never resets ticks to `1` or inverts LRU order.
- **Automatic transactional LRU eviction**: Whenever `put()` pushes total stored bytes above `max_mb`, `BlobCache` automatically evicts oldest entries inside `BEGIN IMMEDIATE; ... COMMIT;` until usage fits within budget.
- **TOCTOU-safe exact-length reads**: `kdb_cache_get` returns the true blob byte size `n` (without copying if `n > cap`). `BlobCache.get_sync` retries cleanly if another writer grew the blob between `size()` and `get()`, and slices exact bytes with `kirana.buffers.slice` if the blob shrank.

```mermaid
flowchart LR
    App["KiranaLang App"] -->|"put / fetch / evict_lru"| API["BlobCache Async & Sync API"]
    API --> Stmts["5 Pre-Compiled Statements"]
    Stmts --> Table["blobs (WITHOUT ROWID, 8 KB pages, WAL + 256 MiB mmap)"]
    Stmts --> Tick["Persisted Monotonic LRU Tick (seeded from MAX + 1)"]
    Table --> Idx["idx_blobs_lru (last_accessed)"]
    Idx --> Evict["Transactional 64-Key Batched LRU Eviction"]
```

---

## 2. Complete `BlobCache` API Reference

### Opening a Cache

```kirana
from kiranadb import open_blob_cache

cache = await open_blob_cache(path: str, max_mb: int = 512, lib_path: str = "")
```

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `path` | `str` | *(required)* | Path to the SQLite cache file (e.g. `"thumbs.cache.db"`), `":memory:"`, or `file::memory:...`. |
| `max_mb` | `int` | `512` | Maximum LRU budget in megabytes (`max_bytes = max_mb *| 1024 * 1024`; values `<= 0` default to `512`). |
| `lib_path` | `str` | `""` | Optional explicit native library path. |

### Async & Sync Methods

Every method checks `self.closed` and raises `"BlobCache: handle is closed"` after `close()` to prevent use-after-free bugs:

| Async Method | Sync Equivalent | Returns | Behavior |
| :--- | :--- | :--- | :--- |
| `await cache.put(key, buf)` | `cache.put_sync(key, buf)` | `int` (bytes written) | `INSERT OR REPLACE` binary buffer, updates monotonic tick, and auto-evicts LRU entries if total bytes exceed `max_mb`. |
| `await cache.fetch(key)` | `cache.get_sync(key)` | `buffer \| none` | TOCTOU-safe exact-length read (retries on concurrent growth, slices on shrink), bumps LRU tick, returns `none` on miss. |
| `await cache.size(key)` | `cache.size_sync(key)` | `int` | Stored payload length in bytes without copying data, or `-1` on miss. |
| `await cache.has(key)` | `cache.has_sync(key)` | `bool` | Existence check (`size >= 0`) without touching LRU order. |
| `await cache.delete(key)` | `cache.delete_sync(key)` | `int` | Deletes `key` (`1` if removed, `0` if absent). |
| `await cache.evict_lru(max_bytes=-1)` | `cache.evict_lru_sync(max_bytes=-1)` | `int` (evicted count) | Runs transactional 64-key batched LRU eviction down to `max_bytes` (or configured `max_mb` when `-1`). |
| `await cache.stats()` | `cache.stats_sync()` | `{"count": int, "bytes": int}` | Exact entry count and total payload byte usage. |
| `await cache.close()` | `cache.close_sync()` | `none` | Marks closed synchronously, finalizes statements, runs `SQLITE_CHECKPOINT_TRUNCATE` (file-backed), and releases native handles. Idempotent. |

---

## 3. Complete Runnable `BlobCache` Example (Including Restart Persistence)

```kirana
# kirana: language=en
from kirana.buffers import bytes_alloc, fill, get, length as buf_len
from kiranadb import open_blob_cache

# Session 1: populate and touch "thumb:1" so "thumb:2" becomes least-recently-used
c1 = await open_blob_cache("thumbs.cache.db", max_mb=256)
try:
    b1 = bytes_alloc(1024)
    fill(b1, 0x11)
    b2 = bytes_alloc(1024)
    fill(b2, 0x22)
    b3 = bytes_alloc(1024)
    fill(b3, 0x33)

    await c1.put("thumb:1", b1)
    await c1.put("thumb:2", b2)
    await c1.put("thumb:3", b3)

    hit = await c1.fetch("thumb:1")
    print("Hit length:", buf_len(hit), "| byte[0]:", get(hit, 0)) # 1024, 17
finally:
    await c1.close()

# Session 2: reopen — LRU tick seeds above previous entries automatically!
c2 = await open_blob_cache("thumbs.cache.db", max_mb=256)
try:
    b4 = bytes_alloc(1024)
    fill(b4, 0x44)
    await c2.put("thumb:4", b4)

    # Evicting down to 3072 bytes drops "thumb:2" (oldest from Session 1), NOT "thumb:4"
    evicted = await c2.evict_lru(3072)
    print("Evicted:", evicted)                         # 1
    print("Has thumb:2?:", await c2.has("thumb:2"))    # false
    print("Has thumb:4?:", await c2.has("thumb:4"))    # true
finally:
    await c2.close()
```

---

## 4. WAL Concurrency & Batch Write Tuning

### Sizing `readers` in `open_db(path, readers=4)`

Each connection configures up to 16 MiB of SQLite page cache (`PRAGMA cache_size=-16384;`):

| Workload | Recommended `readers` | Warm Page Cache Budget |
| :--- | :---: | :---: |
| CLI tools / unit tests / scripts | `1` | ~32 MiB |
| Desktop studio apps (UI + background indexer) | `4` *(default)* | ~80 MiB |
| Read-heavy local services / RAG retrieval | `8`–`16` | ~144–272 MiB |
| In-memory DB (`:memory:`) | `1` (internally `0`) | ~16 MiB |

### Fan Out Independent Async Reads

Launch independent `QuerySet` tasks before awaiting them so they execute concurrently across your WAL reader pool:

```kirana
t_total   = db.objects(Photo).count()
t_keepers = db.objects(Photo).filter("status", "=", 1).limit(50).all()
t_favs    = db.objects(Photo).where_eq({"starred": true}).exists()

total   = await t_total
keepers = await t_keepers
has_fav = await t_favs
```

### Chunked Bulk Imports

Standalone `create()` calls commit one WAL transaction per row. Batching with `bulk_create()` or `execute_many()` typically improves throughput **50× to 200×**. For very large imports (50,000+ rows), commit in chunks of **1,000–5,000 rows** so interactive UI writes can interleave smoothly, then call `await db.checkpoint()` afterward.

---

## 5. Indexing & `EXPLAIN QUERY PLAN` Verification

1. **Index only filtered/sorted columns** — extra indexes slow down writes.
2. **Use `composite_indexes` in Equality → Range/Sort order** (e.g., `["album_id", "status", "sharpness"]`).
3. **Project lean columns with `.select([...]).values()`** when rendering grids so large `JsonField` or `BlobField` payloads are skipped.
4. **Use keyset pagination** (`WHERE captured_at < ? ORDER BY captured_at DESC LIMIT 50`) instead of deep `OFFSET 50000`.
5. **Verify real SQLite query plans** directly from KiranaLang:

```kirana
qs = db.objects(Photo).where_eq({"album_id": "alb_1", "status": 1}).order_by("-sharpness").limit(50)
compiled = qs.build_select_sql()
for row in await db.query("EXPLAIN QUERY PLAN " + compiled["sql"], compiled["params"]):
    print("PLAN:", row["detail"])
```

Look for `SEARCH photos USING INDEX ...`; if you see `SCAN photos` or `USE TEMP B-TREE FOR ORDER BY`, adjust your `composite_indexes`.

---

## Related Guides

- [Getting Started & Connections](getting-started-and-connections.md)
- [Models & Fields Reference](models-and-fields.md)
- [QuerySet, CRUD & Transactions](queryset-and-crud.md)
- [Auto-Migrations Internals](auto-migrations-internals.md)
- [Architecture & Concurrency](architecture.md)
