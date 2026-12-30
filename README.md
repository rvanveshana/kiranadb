# KiranaDB

Pure-async, Django-inspired ORM, automatic schema migrator, SQLite3 WAL connection pool, and zero-copy LRU `BlobCache` for **KiranaLang** (with a reusable C-ABI for Python, C, and Rust).

## Features

- **Pure-Async Non-Blocking API**: Every query, bulk write, migration, and BLOB cache call executes on background worker threads via Kirana `async`/`await` + WAL concurrency (`1 serialized writer + N concurrent readers`).
- **Django-Style ORM & Lazy `QuerySet`**: Chainable `.filter()`, `.where_eq()`, `.exclude()`, `.order_by()`, `.limit()`, `.offset()`, `.all()`, `.first()`, `.get()`, `.count()`, `.exists()`, `.create()`, `.bulk_create()`, `.bulk_update()`, `.delete()`, and `db.atomic()`.
- **Automatic Schema Migrations**: `await db.auto_migrate(models)` introspects live SQLite tables (`sqlite_master`, `PRAGMA table_info`, `PRAGMA index_list`), applies safe `CREATE TABLE` / `ALTER TABLE ADD COLUMN` / `CREATE INDEX` / transactional table rebuilds, records history in `_kiranadb_migrations`, and guards destructive column drops (`allow_destructive=false` by default).
- **Zero-Copy SQLite WAL `BlobCache`**: Sub-millisecond binary BLOB cache over `kirana.buffers` with built-in SQL LRU eviction — replaces loose `%TEMP%` thumbnail files to avoid antivirus and filesystem overhead.
- **Zero External Dependencies**: Compiles official SQLite3 amalgamation directly via `zig build`.

## Build & Test

```powershell
zig build -Doptimize=ReleaseFast
zig build test
```

Run Kirana ORM & migration tests (VM or native AOT `kirana build`):

```powershell
$env:KIRANA_LIB_DIRS = "bindings/kirana"
kirana run tests/orm_async_test.krn
kirana run tests/automigrate_test.krn
kirana run tests/blob_cache_test.krn
```
