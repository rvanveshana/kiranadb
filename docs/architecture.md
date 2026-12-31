# KiranaDB Architecture & Concurrency Model

KiranaDB is engineered for **KiranaLang** applications to deliver **zero-jank desktop UI responsiveness** and **high-throughput local persistence** without requiring a separate database server or external runtime.

```mermaid
flowchart LR
    App["KiranaLang App (VM / Native AOT)"] --> ORM["Declarative ORM (define_model, QuerySet, Record)"]
    App --> Mig["Auto-Migration Engine (migrator.krn)"]
    App --> Cache["Zero-Copy LRU BlobCache (blob_cache.krn)"]
    ORM --> Drv["Async SqliteDriver (driver.krn)"]
    Mig --> Drv
    Drv --> Bridge["Native SQLite Bridge (kiranadb.dll / .so / .dylib)"]
    Cache --> Bridge
    Bridge --> W["1 Serialized Writer Slot"]
    Bridge --> R["N Concurrent Reader Slots (0..16)"]
    W --> SQLite["Vendored SQLite 3.55.0 (WAL + FTS5 + JSON1 + R-Tree)"]
    R --> SQLite
```

---

## 1. Layered Architecture

| Layer | Location | Responsibility |
| :--- | :--- | :--- |
| **KiranaLang ORM & QuerySet** | `lib/kiranadb.krn`, `fields.krn`, `model.krn`, `queryset.krn` | Declarative `define_model()` / `ModelSpec`, 8 typed field factories, active-record `Record`, and pure-async immutable `QuerySet` |
| **Declarative Auto-Migrator** | `lib/kiranadb/migrator.krn` | Introspects `sqlite_master`, `PRAGMA table_info`, and `PRAGMA index_list`; applies additive DDL or atomic `__kdb_tmp_<table>` rebuilds; logs audit history in `_kiranadb_migrations` |
| **Async Driver & Loader** | `lib/kiranadb/driver.krn`, `loader.krn` | Cross-OS native library auto-discovery, parameterized `?` binding, column decoding, batched `execute_many`, and `db.atomic()` transactions |
| **Zero-Copy `BlobCache`** | `lib/kiranadb/blob_cache.krn`, `src/blob_cache.zig` | Dedicated `WITHOUT ROWID` SQLite WAL table (`blobs`) with 8 KB pages, 5 persistent prepared statements, and monotonic-tick LRU eviction |
| **Native WAL Pool & Statements** | `src/engine.zig`, `src/stmt.zig`, `src/c_api.zig` | Lightweight Zig/C-ABI bridge managing 1 serialized writer + up to 16 concurrent read-only connections and automatic `SELECT`/`WITH`/`EXPLAIN` routing |
| **Vendored SQLite 3.55.0** | `vendor/sqlite3/` | Official SQLite 3.55.0 amalgamation compiled directly with `FTS5`, `JSON1`, `RTREE`, and `SQLITE_THREADSAFE=1` |

---

## 2. WAL Concurrency (1 Writer + N Concurrent Readers)

Traditional embedded SQLite wrappers share a single connection across threads, forcing UI reads to stall behind background batch writes (or triggering `SQLITE_BUSY` errors). KiranaDB eliminates this bottleneck natively:

1. **Tuned WAL PRAGMAs Configured Automatically**: On `await open_db(path, readers=4)`, KiranaDB configures every connection:
   - `sqlite3_busy_timeout(db, 10000)` (10-second busy timeout on writer and readers)
   - `PRAGMA journal_mode = WAL;` (file-backed writer)
   - `PRAGMA synchronous = NORMAL;` (file-backed writer)
   - `PRAGMA foreign_keys = ON;` (writer)
   - `PRAGMA temp_store = MEMORY;` (writer and readers)
   - `PRAGMA cache_size = -16384;` (16 MiB page cache per connection)
   - `PRAGMA mmap_size = 268435456;` (256 MiB memory-mapped I/O on file-backed connections)
2. **Serialized Writer Slot**: All `INSERT`, `UPDATE`, `DELETE`, DDL, `PRAGMA`, `execute_many()`, and `db.atomic()` operations acquire the dedicated writer slot cleanly without blocking concurrent readers.
3. **Automatic Round-Robin Reader Pool**: Statements starting with `SELECT`, `WITH`, or `EXPLAIN` (case-insensitive after whitespace trimming) automatically dispatch onto `N` read-only connections (`readers` clamped to `0..16`) via an atomic round-robin cursor, enabling parallel multi-core queries and 60 FPS UI scrolling during heavy background ingestion.
4. **In-Memory Safety**: When opened with `":memory:"` or `"file::memory:..."`, KiranaDB automatically skips WAL/mmap and routes all reads and writes through the single writer connection so every query observes the same private in-memory database.
5. **Deterministic Shutdown**: `await db.close()` closes all reader connections first, executes `SQLITE_CHECKPOINT_TRUNCATE` on the writer (flushing `-wal` into the main `.db` file), and releases all native handles cleanly.

---

## 3. Zero-Copy `BlobCache` Internals

Storing tens of thousands of image thumbnails or decoded previews as loose files inside `%TEMP%` triggers OS filesystem contention, slow directory traversal, and Windows Defender antivirus scans on every file open.

KiranaDB's `BlobCache` stores binary buffers in a single WAL-backed SQLite database (`blobs` table, `WITHOUT ROWID`, `PRAGMA page_size = 8192;`, `PRAGMA mmap_size = 268435456;`):
- Writes directly from `kirana.buffers` pointers (`kdb_cache_put`) with zero base64 encoding.
- Reads directly into exact-sized `kirana.buffers` (`kdb_cache_size` + `kdb_cache_get`) for zero-copy upload to KiranaUI image nodes.
- Reuses 5 pre-compiled persistent prepared statements (`put`, `get`, `size`, `touch`, `delete`) with a monotonic atomic LRU tick counter and explicit 64-key batched `evict_lru(max_bytes)`.

---

## 4. Polyglot C-ABI Integration

Because `kiranadb.dll` / `libkiranadb.so` / `libkiranadb.dylib` exports standard flat C symbols declared in `include/kiranadb.h`, any language with C FFI (KiranaLang `kirana.ffi`, Python `ctypes`, C/C++, Rust, or Zig) can link against the identical native library without duplicating WAL pooling or `BlobCache` logic.

---

## Related Guides

- [Getting Started & Connections](getting-started-and-connections.md)
- [Models & Fields Reference](models-and-fields.md)
- [QuerySet, CRUD & Transactions](queryset-and-crud.md)
- [Auto-Migrations Internals](auto-migrations-internals.md)
- [BlobCache & Performance Tuning](blob-cache-and-performance.md)
