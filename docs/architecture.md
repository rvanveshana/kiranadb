# KiranaDB Architecture & Concurrency Model

KiranaDB is engineered to deliver **zero-jank desktop UI responsiveness** and **high-throughput local persistence** without requiring a separate database server or external runtime.

## 1. Layered Architecture

| Layer | Location | Responsibility |
| :--- | :--- | :--- |
| **Vendored SQLite 3.55.0** | `vendor/sqlite3/` | Official SQLite amalgamation compiled directly with `zig build` (`-O3`, FTS5, JSON1, WAL enabled) |
| **Native WAL Pool (`Engine`)** | `src/engine.zig` | Manages 1 mutex-serialized writer connection + N lock-free/pooled read-only connections |
| **Prepared Statements (`Stmt`)** | `src/stmt.zig` | Safe parameterized binding (`int`, `float`, `text`, `blob`, `null`) and typed row extraction |
| **Binary `BlobCache`** | `src/blob_cache.zig` | Dedicated SQLite WAL table for binary frames/thumbnails with SQL-driven LRU eviction |
| **Stable C ABI** | `src/c_api.zig`, `include/kiranadb.h` | Flat `extern "c"` exports callable from KiranaLang FFI, Python `ctypes`, C, Rust, or Zig |
| **Async Kirana ORM** | `bindings/kirana/kiranadb/` | Pure-async `Database`, `Model`, `Field`, lazy `QuerySet`, `AutoMigrator`, and `BlobCache` |

## 2. WAL Concurrency (1 Writer + N Concurrent Readers)

Traditional embedded SQLite wrappers share a single connection across threads, forcing UI reads to stall behind background batch writes (or triggering `SQLITE_BUSY` errors).

KiranaDB solves this natively:

1. **WAL Mode Enabled Automatically**: On `open_db(path, reader_count)`, KiranaDB configures:
   - `PRAGMA journal_mode = WAL;`
   - `PRAGMA synchronous = NORMAL;`
   - `PRAGMA busy_timeout = 5000;`
   - `PRAGMA temp_store = MEMORY;`
   - `PRAGMA foreign_keys = ON;`
2. **Serialized Writer**: All `INSERT`, `UPDATE`, `DELETE`, `DDL`, and `db.atomic()` blocks acquire the dedicated writer lock cleanly without blocking readers.
3. **Concurrent Reader Pool**: `SELECT`, `COUNT`, and `BlobCache.fetch()` dispatch onto `N` read-only connections on background worker threads via KiranaLang `async`/`await`, allowing 60fps UI scrolling while thousands of rows are being ingested in parallel.

## 3. Zero-Copy `BlobCache` Design

Storing 50,000 image thumbnails as loose files inside `%TEMP%` causes severe OS filesystem contention, slow directory traversal, and Windows Defender antivirus scans on every file open.

KiranaDB's `BlobCache` stores compressed or raw RGBA buffers inside a single WAL-backed SQLite database:
- Writes directly from `kirana.buffers` pointers (`kdb_blob_put`) with zero base64 encoding.
- Reads directly into pre-allocated `kirana.buffers` (`kdb_blob_get`) for zero-copy upload to KiranaUI image nodes.
- Automatically enforces a configurable megabyte ceiling (`max_mb`) using timestamped LRU eviction.

## 4. Polyglot C-ABI Integration

Because `kiranadb.dll` / `libkiranadb.so` exports standard C symbols defined in `include/kiranadb.h`, any language with C FFI (Python `ctypes`, C/C++, Rust, Zig) can link against the identical binary without rewriting pooling or WAL tuning logic.
