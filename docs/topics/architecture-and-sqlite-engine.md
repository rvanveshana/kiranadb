# Architecture and the Embedded SQLite 3.55.0 Engine

Understand KiranaDB's layered design, Zig native bridge, OS-backed concurrency gates, WAL statement routing, zero-copy buffer passing, and C-ABI surface.

KiranaDB embeds a vendored **SQLite 3.55.0** amalgamation behind a thin Zig native core (`src/`) and pure-async KiranaLang modules (`lib/`). The native library compiles to a single ~1.7 MB shared library (`kiranadb.dll`, `libkiranadb.so`, or `libkiranadb.dylib`) with no external runtime dependencies and identical behavior on the KiranaLang VM, Native AOT binaries, and foreign C-ABI hosts.

## Layered Architecture

```mermaid
flowchart LR
    App["KiranaLang App (VM / Native AOT)"] --> Facade["kiranadb.krn (Database, open_db, atomic)"]
    Facade --> ORM["fields.krn / model.krn / queryset.krn"]
    Facade --> Migrator["migrator.krn (PRAGMA Diff & Rebuild)"]
    App --> CacheKrn["blob_cache.krn (TOCTOU-Safe Async API)"]
    ORM --> Driver["driver.krn (SqliteDriver + loader.krn)"]
    Migrator --> Driver
    Driver --> CABI["src/c_api.zig & include/kiranadb.h"]
    CacheKrn --> CABI
    CABI --> Pool["src/engine.zig + src/stmt.zig"]
    CABI --> CacheZig["src/blob_cache.zig"]
    Pool --> SQLite["Vendored SQLite 3.55.0 (WAL, FTS5, JSON1, R-Tree, DQS=0)"]
    CacheZig --> SQLite
```

| Layer | Files | Responsibility |
| :--- | :--- | :--- |
| **Public Facade** | `lib/kiranadb.krn` | Re-exports field factories, `define_model`, `open_db`, `open_blob_cache`, `Database`, and `db.atomic(fn)` |
| **Declarative ORM** | `lib/kiranadb/fields.krn`, `model.krn`, `queryset.krn` | `Field`, `quote_ident`, `on_delete` allowlist, `ModelSpec`, `Record`, and immutable `QuerySet` |
| **Auto-Migrator** | `lib/kiranadb/migrator.krn` | Live SQLite introspection, diff planning, shadow-table rebuilds, and `_kiranadb_migrations` history |
| **Async Driver & Loader** | `lib/kiranadb/driver.krn`, `loader.krn` | Native discovery, `?` parameter binding, post-step column decoding, atomic writer metadata, closed-handle guards |
| **Native WAL Pool** | `src/engine.zig`, `src/stmt.zig` | OS-backed gates (`WinGate` / `PosixGate`), 1 writer + 0..16 readers, `TxHandle`, `sqlite3_stmt_readonly` routing |
| **Native BlobCache** | `lib/kiranadb/blob_cache.krn`, `src/blob_cache.zig` | 8 KB-page `WITHOUT ROWID` WAL table, 5 persistent statements, restart-seeded LRU ticks, batched eviction |
| **Flat C-ABI** | `src/c_api.zig`, `include/kiranadb.h` | Null-safe, bounds-checked C functions reusable from KiranaLang, C/C++, Python (`ctypes`), Rust, and Zig |

## Vendored SQLite 3.55.0 Build Configuration

`build.zig` compiles `vendor/sqlite3/sqlite3.c` directly into `kiranadb` (dynamic) and `kiranadb_static` (static) with explicit flags so SQL semantics never vary across host OS versions:

| Compile Flag | Effect |
| :--- | :--- |
| `-DSQLITE_THREADSAFE=1` | Full serialized thread-safety mode inside SQLite |
| `-DSQLITE_DQS=0` | Disables legacy double-quoted string literals; `"ident"` is always a SQL identifier |
| `-DSQLITE_ENABLE_FTS5` | Built-in full-text search (`USING fts5(...)`) with `bm25()` ranking |
| `-DSQLITE_ENABLE_JSON1` | Native JSON SQL functions (`json_extract`, `json_each`, `json_set`, `->>`) |
| `-DSQLITE_ENABLE_RTREE` | Spatial R-Tree indexes for geometric bounding-box queries |
| `-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1` | Defaults WAL durability to `synchronous=NORMAL` |
| `-DSQLITE_TEMP_STORE=2` | Keeps temporary B-trees and sort buffers in RAM |
| `-DSQLITE_DEFAULT_MEMSTATUS=0` | Eliminates global memory-accounting mutex contention |

## Pure-Async Worker Offload & M:N-Safe Locking

KiranaDB's public KiranaLang methods (`open_db`, `Database.query`, `QuerySet.all`, `BlobCache.fetch`, etc.) return KiranaLang `async` tasks that execute their synchronous FFI counterparts (`*_sync`) on background worker threads. UI event loops and other async tasks remain unblocked while SQLite performs page cache lookups, sorting, or disk fsyncs.

### Why OS-Backed Binary Gates Replace Spinlocks and Thread-Pinned Mutexes

Two systems constraints shaped `Lock` in `src/engine.zig`:

1. **No spinlocks**: Spinning on a busy writer lock burns CPU cores and causes priority inversion while another thread is blocked on disk I/O inside `sqlite3_step()`.
2. **M:N task migration safety**: KiranaLang's cooperative async scheduler may pause a task between two FFI calls and resume it on a different OS worker thread. Unlocking an OS thread-owned mutex (like a raw `pthread_mutex_t` or `SRWLOCK` held across FFI calls) from a different OS thread is undefined behavior.

`Lock` solves both by keeping the underlying OS lock held for only nanoseconds while toggling a logical `locked: bool` flag protected by a condition variable:

- **Windows (`WinGate`)**: Uses `kernel32` `SRWLOCK` + `CONDITION_VARIABLE` (`AcquireSRWLockExclusive`, `SleepConditionVariableSRW`, `WakeConditionVariable`). This also avoids Windows DLL/host `NtWaitForAlertByThreadId` alert-bit collisions.
- **Linux & macOS (`PosixGate`)**: Uses Zig's kernel futex/ulock-backed `std.Io.Mutex` + `std.Io.Condition` with identical logical-gate transfer semantics.

## 1-Writer / N-Reader WAL Pool & Statement Routing

When `Pool.open` opens a file-backed database (`!isMemoryPath(path)`):

1. It opens one writer connection (`SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI`) and sets `busy_timeout=10000`, `journal_mode=WAL`, `synchronous=NORMAL`, `foreign_keys=ON`, `temp_store=MEMORY`, `cache_size=-16384`, and `mmap_size=268435456`.
2. It opens up to `min(max(readers, 0), 16)` `SQLITE_OPEN_READONLY` connections and packs them densely into `pool.readers[0..pool.reader_count]`.
3. Every prepared statement passes through `Stmt.prepareFor(pool, sql, tx_id)`:
   - `stripLeadingSqlComments()` skips whitespace, `-- ...` line comments, and `/* ... */` block comments.
   - `isReadOnlySql()` checks candidate prefixes (`SELECT`, `WITH`, `EXPLAIN`, `VALUES`).
   - If the caller does **not** hold an active transaction (`!pool.isTxOwnerFor(tx_id)`) and `reader_count > 0`, the statement is prepared on an atomic round-robin reader slot (`rr_cursor.fetchAdd(1, .monotonic) % reader_count`).
   - Immediately after `sqlite3_prepare_v2`, KiranaDB verifies **`sqlite3_stmt_readonly(raw_stmt) != 0`**. If a statement begins with `WITH` but actually mutates data (a writable CTE like `WITH src AS (...) INSERT INTO ...`), the reader statement is finalized and transparently re-prepared on `pool.writer`.

## Tokenized `TxHandle` Isolation & Zero-Copy Buffer Passing

### Dual Transaction Ownership (`TxHandle` vs. Thread Affinity)

`ApiHandle` in `src/c_api.zig` is a tagged union of `.pool: *Pool` and `.tx: *TxHandle`:

- **KiranaLang path (`kdb_tx_begin`)**: Acquires `pool.tx_mutex`, executes `BEGIN IMMEDIATE;`, assigns a monotonic `tx_id`, and returns an `ApiHandle.tx` pointer. Every `kdb_exec` or `kdb_prepare` called on that handle sees `isTxOwnerFor(tx_id) == true`, pinning reads and writes to `pool.writer` regardless of which OS thread runs the task.
- **Native 1:1 thread path (`kdb_begin`)**: C, Rust, Python, or Zig callers using `kdb_begin(db)` on a single OS thread get automatic thread-ID tracking (`tx_owner_id`) driven by `sqlite3_get_autocommit()` transitions.

### Buffer Passing & Safety Boundaries

- **Direct binary buffers**: `kdb_bind_blob`, `kdb_column_blob`, `kdb_cache_put`, and `kdb_cache_get` accept raw `kirana.buffers` pointers and byte lengths directly across FFI—no base64 encoding or string transcoding.
- **Atomic write metadata**: `kdb_stmt_changes(stmt)` and `kdb_stmt_last_insert_rowid(stmt)` read counts from `stmt.slot.handle` **before** `kdb_finalize(stmt)` releases `writer.lock` and `tx_mutex`.
- **Thread-local errors**: `tls_last_err: [512]u8` ensures concurrent worker threads never overwrite each other's SQLite diagnostics.
- **Null & bounds checks**: Every C-ABI string pointer is optional (`?[*:0]const u8`), bind indexes check `1..INT_MAX`, and column indexes check `0..column_count-1`.

## Related Pages

- [How to Manage Connections and WAL Mode](../how-to/manage-connections-and-wal.md)
- [Auto-Migration Internals](auto-migration-internals.md)
- [BlobCache and Driver API Reference](../reference/blob-cache-and-driver-api.md)
