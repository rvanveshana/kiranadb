# KiranaDB Architecture & Concurrency Model

KiranaDB is designed for local-first desktop software, AI pipelines, and embedded services that need **zero-jank UI responsiveness**, **predictable ACID transactions**, and **high-throughput local storage** without running an external database server.

```mermaid
flowchart LR
    App["KiranaLang App (VM / Native AOT)"] --> ORM["Declarative ORM (define_model, QuerySet, Record)"]
    App --> Mig["Auto-Migration Engine (migrator.krn)"]
    App --> Cache["Zero-Copy LRU BlobCache (blob_cache.krn)"]
    ORM --> Drv["Async SqliteDriver (driver.krn)"]
    Mig --> Drv
    Drv --> Bridge["Native SQLite Bridge (kiranadb.dll / .so / .dylib)"]
    Cache --> Bridge
    Bridge --> Gate["OS-Backed Gate + TxHandle Isolation"]
    Gate --> W["1 Serialized Writer Slot"]
    Gate --> R["N Concurrent Reader Slots (0..16)"]
    W --> SQLite["Vendored SQLite 3.55.0 (WAL + FTS5 + JSON1 + R-Tree + DQS=0)"]
    R --> SQLite
```

---

## 1. Layered Architecture

Every layer has a narrow, explicit responsibility and strict file-size budget (`.krn <= 450` lines, `.zig <= 800` lines):

| Layer | Files | Responsibility |
| :--- | :--- | :--- |
| **Public Facade & Transactions** | `lib/kiranadb.krn` | `open_db`, `open_blob_cache`, `Database`, field re-exports, and `db.atomic(fn)` transaction scoping |
| **Declarative ORM & QuerySet** | `lib/kiranadb/fields.krn`, `model.krn`, `queryset.krn` | `Field` descriptors, `quote_ident`, `on_delete` allowlist, `ModelSpec`, active-record `Record`, and allowlisted immutable `QuerySet` |
| **Declarative Auto-Migrator** | `lib/kiranadb/migrator.krn` | Introspects `sqlite_master`, `PRAGMA table_info`, and `PRAGMA index_list`; diffs types, PKs, nullability, and defaults; runs shadow-table rebuilds and logs `_kiranadb_migrations` |
| **Async Driver & Native Loader** | `lib/kiranadb/driver.krn`, `loader.krn` | `kirana.ffi.open("kiranadb")` discovery, parameter binding, lazy post-step column decoding, atomic writer metadata capture, and closed-handle UAF guards |
| **Zero-Copy `BlobCache`** | `lib/kiranadb/blob_cache.krn`, `src/blob_cache.zig` | Dedicated `WITHOUT ROWID` SQLite WAL table (`blobs`) with 8 KB pages, 5 persistent prepared statements, restart-seeded LRU ticks, automatic eviction, and TOCTOU-safe reads |
| **Native WAL Pool & C-ABI** | `src/engine.zig`, `src/stmt.zig`, `src/c_api.zig`, `include/kiranadb.h` | OS-backed cross-thread gates, 1 writer + up to 16 readers, `TxHandle` tokens, `sqlite3_stmt_readonly` routing, thread-local errors, and bounds-checked C-ABI |
| **Vendored SQLite 3.55.0** | `vendor/sqlite3/` | Official amalgamation compiled with `SQLITE_THREADSAFE=1`, `SQLITE_DQS=0`, `FTS5`, `JSON1`, `RTREE`, and `SQLITE_TEMP_STORE=2` |

---

## 2. Concurrency & Locking Model

### Why OS-Backed Binary Gates Instead of Spinlocks

Busy-wait spinlocks burn CPU cores and can cause priority-inversion stalls when threads hold locks across disk I/O or `sqlite3_step()`. Furthermore, KiranaLang's cooperative M:N async scheduler can preempt a running task between two FFI calls and resume it on a different OS worker thread, which makes thread-pinned mutexes (`pthread_mutex_t` unlocked from another thread) undefined behavior.

KiranaDB's `Lock` (`src/engine.zig`) solves both problems cleanly:
- **Windows (`WinGate`)**: Uses `kernel32` `SRWLOCK` + `CONDITION_VARIABLE` (`SleepConditionVariableSRW` / `WakeConditionVariable`). The `SRWLOCK` itself is always acquired and released on the same OS thread within nanoseconds while the logical gate bit can safely transfer across OS threads — avoiding both CPU spin and Windows DLL/host `NtWaitForAlertByThreadId` alert-bit collisions.
- **Linux & macOS (`PosixGate`)**: Uses Zig's kernel futex/ulock-backed `std.Io.Mutex` + `std.Io.Condition` with the same logical gate semantics.

### 1 Writer + N Concurrent WAL Readers

When `await open_db(path, readers=4)` opens a file-backed database:

1. **Writer connection** opens with `SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI`, configures `busy_timeout(10000)`, `journal_mode=WAL`, `synchronous=NORMAL`, `foreign_keys=ON`, `temp_store=MEMORY`, `cache_size=-16384`, and `mmap_size=268435456`.
2. **Reader pool** opens up to `min(max(readers, 0), 16)` `SQLITE_OPEN_READONLY` connections, storing every opened handle densely in `pool.readers[0..pool.reader_count]` so partial open failures never produce null slots or leaked handles.
3. **Authoritative Read-Only Routing**:
   - First, `stripLeadingSqlComments()` skips leading whitespace, `-- ...` line comments, and `/* ... */` block comments to classify candidate read-only prefixes (`SELECT`, `WITH`, `EXPLAIN`, `VALUES`).
   - When the caller is **not** inside an active transaction and `reader_count > 0`, `Stmt.prepareFor` prepares on an atomic round-robin reader slot and immediately verifies `sqlite3_stmt_readonly(stmt) != 0`.
   - If the statement is a **writable CTE** (for example, `WITH cte AS (...) INSERT INTO ...`) or mutating statement, the reader statement is finalized and re-prepared transparently on the writer slot.
4. **In-Memory Databases**: Any path matching `:memory:`, `file::memory:...`, or `mode=memory` sets `is_memory = true`, skips WAL/mmap PRAGMAs, keeps `reader_count = 0`, and routes all statements through the single writer connection.

---

## 3. Transaction Isolation & Read-Your-Own-Writes

KiranaDB supports **two complementary transaction ownership mechanisms** backed by a single writer gate (`pool.tx_mutex`):

1. **Tokenized `TxHandle` (`kdb_tx_begin` / `kdb_tx_commit` / `kdb_tx_rollback` / `kdb_tx_close`)**:
   - Used automatically by KiranaLang's `db.atomic(fn)`, `execute_many`, `bulk_create`, and `auto_migrate`.
   - `kdb_tx_begin(db)` acquires the writer gate, runs `BEGIN IMMEDIATE;`, assigns a unique monotonic `tx_id`, and returns a scoped transaction handle (`ApiHandle.tx`) that works with `kdb_exec`, `kdb_prepare`, `kdb_changes`, and `kdb_last_insert_rowid`.
   - Every `SELECT` executed through that transaction handle (`tx_db`) automatically routes to `pool.writer`, guaranteeing **read-your-own-writes** even on file-backed WAL databases with `readers=4` and even if the KiranaLang task migrates OS worker threads mid-transaction.
   - Concurrent writers on the outer `db` handle block cleanly on `tx_mutex` until the transaction commits or rolls back, while concurrent readers on the outer `db` handle keep reading the last committed WAL snapshot without stalling.
2. **Thread-Scoped Affinity (`kdb_begin` / `kdb_commit` / `kdb_rollback` / `kdb_exec("BEGIN ...")`)**:
   - For native 1:1 threaded C, C++, Rust, Python, or Zig callers using the classic `kdb_begin(db)` API, `Pool` tracks `tx_owner_id = std.Thread.getCurrentId()` using `sqlite3_get_autocommit()` transitions, delivering the same read-your-own-writes and writer exclusivity automatically.

---

## 4. Thread-Local Errors, Atomic Metadata & Safety Guards

- **Zero-race `kdb_last_error`**: Stored in `threadlocal var tls_last_err: [512]u8` so concurrent threads never overwrite each other's diagnostics.
- **Lock-safe `changes` and `last_insert_rowid`**: `kdb_stmt_changes(stmt)` and `kdb_stmt_last_insert_rowid(stmt)` read SQLite metadata **before** `kdb_finalize(stmt)` releases the writer lock, preventing concurrent writers from clobbering counts.
- **Lazy post-step column names**: `SqliteDriver.query_sync` reads `kdb_column_count` and `kdb_column_name` after the first `SQLITE_ROW` step so SQLite WAL reader `SQLITE_SCHEMA` auto-reprepares after `ALTER TABLE` always yield fresh column metadata.
- **C-ABI boundary checks**: Every `const char*` parameter accepts nullable pointers (`?[*:0]const u8` returning `-1` or `null`), and every bind index (`1..INT_MAX`) and column index (`0..column_count-1`) is bounds-checked before casting to `c_int`.
- **Use-after-free prevention**: Both `SqliteDriver.close()` and `BlobCache.close()` flip `self.closed = true` synchronously before spawning async cleanup; all public methods guard on `self.closed` and raise `"handle is closed"`.

---

## 5. Zero-Copy `BlobCache` Internals

`src/blob_cache.zig` stores binary payloads in a dedicated single-file SQLite WAL database (`blobs` table with `WITHOUT ROWID`):
- Executes `PRAGMA page_size=8192;` **before** `PRAGMA journal_mode=WAL;` so freshly created caches adopt 8 KB pages to reduce overflow fragmentation for 10 KB–200 KB thumbnails.
- On `open()`, seeds its atomic `tick` counter from `SELECT COALESCE(MAX(last_accessed), 0) + 1 FROM blobs;` so closing and reopening a cache never resets ticks to `1` or inverts LRU order.
- Reuses 5 pre-compiled prepared statements (`put`, `get`, `size`, `touch`, `delete`).
- Wraps `evictLru` deletes inside `BEGIN IMMEDIATE; ... COMMIT;` and automatically enforces `max_bytes` (computed with saturating multiplication) whenever `put()` pushes total usage over budget.
- Returns the true blob byte length `n` from `kdb_cache_get` (without copying if `n > cap`), enabling `lib/kiranadb/blob_cache.krn` to retry on concurrent TOCTOU growth and slice exact byte lengths on concurrent shrink.

---

## 6. Polyglot C-ABI Integration

The dynamic library (`kiranadb.dll` / `libkiranadb.so` / `libkiranadb.dylib`), static library (`kiranadb_static`), and C header (`include/kiranadb.h`) export a stable flat C interface usable from KiranaLang, C/C++, Python (`ctypes`), Rust (`extern "C"`), and Zig without re-implementing WAL pooling or LRU blob caching.

---

## Related Guides

- [Getting Started & Connections](getting-started-and-connections.md)
- [Models & Fields Reference](models-and-fields.md)
- [QuerySet, CRUD & Transactions](queryset-and-crud.md)
- [Auto-Migrations Internals](auto-migrations-internals.md)
- [BlobCache & Performance Tuning](blob-cache-and-performance.md)
