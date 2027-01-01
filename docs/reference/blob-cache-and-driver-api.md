# BlobCache, Database, Driver, and C-ABI Reference

Complete API reference for Database, open_db, BlobCache, open_blob_cache, SqliteDriver, load_native, migration functions, and the native C-ABI header (include/kiranadb.h).

## Top-Level Entry Points (`kiranadb`)

| Function | Signature | Async? | Returns |
| :--- | :--- | :---: | :--- |
| `open_db` | `open_db(path: str, readers: int = 4, lib_path: str = "")` | Async | `Database` |
| `open_blob_cache` | `open_blob_cache(path: str, max_mb: int = 512, lib_path: str = "")` | Async | `BlobCache` |
| `define_model` | `define_model(table: str, fields: dict, composite_indexes: list = none)` | Sync | `ModelSpec` |

- `readers` is clamped to `0..16` for file-backed databases and forced to `0` for `:memory:`, `file::memory:...`, or `mode=memory` URIs.
- `max_mb <= 0` defaults to `512` MiB in `src/blob_cache.zig`.

## `Database` (`kiranadb`)

```kirana
Database(driver: SqliteDriver)
```

| Method | Async? | Parameters | Returns | Notes |
| :--- | :---: | :--- | :--- | :--- |
| `version()` | Sync | — | `str` | Native version string from `kdb_version` |
| `objects(spec)` | Sync | `spec: ModelSpec` | `QuerySet` | Chainable ORM query builder bound to `self` |
| `exec(sql)` | Async | `sql: str` | `int` (`0` on OK) | Raw DDL / PRAGMA execution on writer |
| `query(sql, params=none)` | Async | `sql: str`, `params: list \| none` | `list[dict]` | Parameterized `SELECT` (auto-routes read-only SQL to WAL readers) |
| `fetch_one(sql, params=none)` | Async | `sql: str`, `params: list \| none` | `dict \| none` | First row of parameterized `SELECT`, or `none` |
| `execute(sql, params=none)` | Async | `sql: str`, `params: list \| none` | `{"changes": int, "last_rowid": int}` | Parameterized write statement with lock-safe metadata |
| `execute_many(sql, param_rows)` | Async | `sql: str`, `param_rows: list[list]` | `int` (rows executed) | Single prepared statement executed in a `TxHandle` transaction |
| `atomic(fn)` | Async | `fn(tx_db)` | Return value of `fn` | Runs inside tokenized `BEGIN IMMEDIATE` / `COMMIT`, rolls back on exception |
| `plan_migrations(models)` | Async | `models: list[ModelSpec]` | `{"operations": list, "warnings": list}` | Read-only schema diff preview |
| `auto_migrate(models, allow_destructive=false, dry_run=false)` | Async | `models`, `allow_destructive: bool`, `dry_run: bool` | `{"applied": list, "skipped": list, "warnings": list, "plan": list}` | Transactional schema migration with `_kiranadb_migrations` history |
| `migration_history()` | Async | — | `list[dict]` (`id`, `name`, `sql`, `applied_at`) | Ordered by `id ASC` |
| `checkpoint()` | Async | — | `int` (`0` on OK) | `SQLITE_CHECKPOINT_TRUNCATE` (`0` no-op on `:memory:`) |
| `close()` | Async | — | `none` | Synchronous closed flag + reader close + WAL truncate checkpoint + native free (idempotent) |

## `BlobCache` (`kiranadb.blob_cache`)

Dedicated single-file SQLite WAL table (`blobs(k TEXT PRIMARY KEY, v BLOB NOT NULL, byte_size INTEGER NOT NULL, last_accessed INTEGER NOT NULL) WITHOUT ROWID`) with `PRAGMA page_size=8192;` set prior to WAL mode, `PRAGMA mmap_size=268435456;`, restart-seeded monotonic LRU ticks, 5 pre-compiled statements, and automatic transactional eviction on `put`.

| Async Method | Sync Method | Parameters | Returns | LRU / Safety Behavior |
| :--- | :--- | :--- | :--- | :--- |
| `await cache.put(key, buf)` | `cache.put_sync(key, buf)` | `key: str`, `buf: buffer` | `int` (bytes written) | `INSERT OR REPLACE`; updates tick; auto-evicts if total bytes > `max_mb` |
| `await cache.fetch(key)` | `cache.get_sync(key)` | `key: str` | `buffer \| none` | TOCTOU-safe exact-length read (up to 5 retries on growth, slices on shrink); bumps tick on hit |
| `await cache.size(key)` | `cache.size_sync(key)` | `key: str` | `int` (`-1` on miss) | Reads `byte_size` without copying bytes or touching LRU tick |
| `await cache.has(key)` | `cache.has_sync(key)` | `key: str` | `bool` | `size >= 0`; does not touch LRU tick |
| `await cache.delete(key)` | `cache.delete_sync(key)` | `key: str` | `int` (`1` or `0`) | Removes single key |
| `await cache.evict_lru(max_bytes=-1)` | `cache.evict_lru_sync(max_bytes=-1)` | `max_bytes: int` | `int` (evicted count) | 64-key batched eviction in `BEGIN IMMEDIATE`/`COMMIT` (`-1` uses `max_mb`, `0` clears all) |
| `await cache.stats()` | `cache.stats_sync()` | — | `{"count": int, "bytes": int}` | Exact entry count and total payload bytes |
| `await cache.close()` | `cache.close_sync()` | — | `none` | Marks `closed=true`, finalizes 5 stmts, WAL truncates (on disk), frees handles (idempotent) |

Calling any method other than `close` / `close_sync` after closing raises `"BlobCache: handle is closed"`.

## Low-Level `SqliteDriver` (`kiranadb.driver`) & Loader (`kiranadb.loader`)

### Loader & Openers

| Function | Signature | Async? | Returns |
| :--- | :--- | :---: | :--- |
| `load_native` | `load_native(explicit_path: str = "")` | Sync | `int` (FFI library handle) |
| `open_driver_sync` | `open_driver_sync(path: str, readers: int, lib_path: str)` | Sync | `SqliteDriver` |
| `open_driver` | `open_driver(path: str, readers: int = 4, lib_path: str = "")` | Async | `SqliteDriver` |

### `SqliteDriver` Methods

`SqliteDriver(lib: int, handle: int, path: str, is_tx: bool = false)` exposes both async and synchronous variants:

| Async Method | Sync Method | Returns | Purpose |
| :--- | :--- | :--- | :--- |
| — | `version()` | `str` | Native version string |
| — | `last_error()` | `str` | Thread-local SQLite error message (`tls_last_err`) |
| `exec(sql)` | `exec_sync(sql)` | `int` | Non-parameterized SQL on writer |
| `query(sql, params=none)` | `query_sync(sql, params)` | `list[dict]` | Parameterized `SELECT` |
| `fetch_one(sql, params=none)` | — | `dict \| none` | First row of parameterized `SELECT`, or `none` |
| `execute(sql, params=none)` | `execute_sync(sql, params)` | `{"changes": int, "last_rowid": int}` | Single parameterized write |
| `execute_many(sql, param_rows)` | `execute_many_sync(sql, param_rows)` | `int` | Batched transactional write |
| `checkpoint()` | `checkpoint_sync()` | `int` | WAL `TRUNCATE` checkpoint |
| `close()` | `close_sync()` | `none` | Closes pool (or `TxHandle` if `is_tx == true`) |

#### Synchronous Transaction Control Methods on `SqliteDriver`

| Method | Returns | Description |
| :--- | :--- | :--- |
| `begin_tx_sync()` | `SqliteDriver` (`is_tx=true`) | Calls `kdb_tx_begin` (`BEGIN IMMEDIATE` under writer gate) |
| `commit_tx_sync()` | `int` (`0` on OK) | Commits scoped `TxHandle` and releases writer gate |
| `rollback_tx_sync()` | `int` (`0` on OK) | Rolls back scoped `TxHandle` and releases writer gate |
| `close_tx_sync()` | `none` | Releases `TxHandle` (auto-rolls back if still active) |
| `abort_tx_sync()` | `str` | Rolls back (catching secondary rollback errors into a note string) and closes `TxHandle` |

### Parameter Binding & Column Decoding Rules (`driver.krn`)

| Kirana Value Type | Native Bind Call | SQLite Column Type (`KDB_TYPE_*`) | Decoded Kirana Value |
| :--- | :--- | :--- | :--- |
| `none` | `kdb_bind_null` | `KDB_TYPE_NULL` (`5`) | `none` |
| `bool` | `kdb_bind_int` (`1` / `0`) | `KDB_TYPE_INT` (`1`) | `int` (converted to `bool` by `BoolField.from_db`) |
| `int` | `kdb_bind_int` | `KDB_TYPE_INT` (`1`) | `int` |
| `float` | `kdb_bind_double` | `KDB_TYPE_FLOAT` (`2`) | `float` |
| `buffer` | `kdb_bind_blob` | `KDB_TYPE_BLOB` (`4`) | `buffer` (`bytes_alloc(sz)` + `kdb_column_blob`) |
| `str` / other | `kdb_bind_text(str(val))` | `KDB_TYPE_TEXT` (`3`) | `str` |

## Native C-ABI Surface (`include/kiranadb.h`)

The compiled library (`kiranadb.dll`, `libkiranadb.so`, `libkiranadb.dylib`, or `kiranadb_static`) exports a flat C-ABI usable from C/C++, Python (`ctypes`), Rust, and Zig:

- **Constants**: `KDB_TYPE_INT (1)`, `KDB_TYPE_FLOAT (2)`, `KDB_TYPE_TEXT (3)`, `KDB_TYPE_BLOB (4)`, `KDB_TYPE_NULL (5)`.
- **Pool & Transactions**: `kdb_version`, `kdb_open`, `kdb_close`, `kdb_last_error`, `kdb_exec`, `kdb_begin`, `kdb_commit`, `kdb_rollback`, `kdb_tx_begin`, `kdb_tx_commit`, `kdb_tx_rollback`, `kdb_tx_close`, `kdb_changes`, `kdb_last_insert_rowid`, `kdb_checkpoint`.
- **Prepared Statements**: `kdb_prepare`, `kdb_finalize`, `kdb_reset`, `kdb_stmt_changes`, `kdb_stmt_last_insert_rowid`, `kdb_bind_null`, `kdb_bind_int`, `kdb_bind_double`, `kdb_bind_text`, `kdb_bind_blob`, `kdb_step` (`1=ROW`, `0=DONE`, `<0=ERROR`), `kdb_column_count`, `kdb_column_type`, `kdb_column_name`, `kdb_column_int`, `kdb_column_double`, `kdb_column_text`, `kdb_column_bytes`, `kdb_column_blob`.
- **BlobCache**: `kdb_cache_open`, `kdb_cache_close`, `kdb_cache_put`, `kdb_cache_size`, `kdb_cache_get` (returns `-1` on miss, or true byte size `n` on hit without copying when `n > cap`), `kdb_cache_delete`, `kdb_cache_evict`, `kdb_cache_stats` (`kind=0` count, `kind=1` total bytes).

## Related References

- [Models and Fields Reference](models-and-fields.md)
- [QuerySet API Reference](queryset-api.md)
- [Architecture and the Embedded SQLite 3.55.0 Engine](../topics/architecture-and-sqlite-engine.md)
