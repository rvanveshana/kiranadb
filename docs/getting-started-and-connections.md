# Getting Started & Connections

**KiranaDB** is the pure-async, Django-style SQLite ORM, declarative auto-migration engine, and zero-copy `BlobCache` for **KiranaLang**. It bundles an official **SQLite 3.55.0** amalgamation behind a lightweight native WAL connection pool (written in Zig with a flat C-ABI), delivering non-blocking concurrent reads, ACID transactions, and identical behavior on both the **KiranaLang VM** and **Native AOT** executables.

---

## 1. Quick Start in 60 Seconds

This complete, copy-pasteable KiranaLang program opens a WAL-mode SQLite database, declares a model, runs an automatic schema migration, inserts records, executes concurrent queries across reader connections, checkpoints the WAL, and shuts down cleanly.

```kirana
# kirana: language=en
from kiranadb import (
    open_db, define_model,
    TextField, IntField, FloatField, BoolField, JsonField
)

# 1. Declare your model schema as data (works identically in VM and Native AOT)
Photo = define_model("photos", {
    "id": TextField(primary_key=true),
    "filename": TextField(unique=true, index=true),
    "rating": IntField(default=0, index=true),
    "sharpness": FloatField(default=0.0),
    "starred": BoolField(default=false, index=true),
    "edits": JsonField(default={})
})

# 2. Open a WAL-mode database pool (1 serialized writer + 4 concurrent readers)
db = await open_db("studio.db", readers=4)

try:
    print("KiranaDB version:", db.version())

    # 3. Automatically create missing tables, columns, and indexes
    report = await db.auto_migrate([Photo])
    print("Applied DDL statements:", report["applied"].length())

    # 4. Insert records asynchronously
    await db.objects(Photo).create({
        "id": "p_001",
        "filename": "IMG_0001.CR3",
        "rating": 5,
        "sharpness": 0.94,
        "starred": true,
        "edits": {"exposure": 0.35, "lut": "Film Natural"}
    })

    await db.objects(Photo).bulk_create([
        {"id": "p_002", "filename": "IMG_0002.CR3", "rating": 4, "sharpness": 0.81, "starred": false, "edits": {}},
        {"id": "p_003", "filename": "IMG_0003.CR3", "rating": 2, "sharpness": 0.42, "starred": false, "edits": {}}
    ])

    # 5. Fan out concurrent reads across the WAL reader pool
    t_total = db.objects(Photo).count()
    t_picks = db.objects(Photo).filter("rating", ">=", 4).order_by("-sharpness").all()

    total = await t_total
    picks = await t_picks
    print("Total photos:", total, "| High-rated picks:", picks.length())

    for rec in picks:
        print(" -", rec.get("filename"), "sharpness:", rec.get("sharpness"), "edits:", rec.get("edits"))

    # 6. Flush WAL frames back into studio.db before exit (optional; close() also checkpoints)
    await db.checkpoint()
finally:
    await db.close()
```

---

## 2. Installation & Project Setup

KiranaDB consists of two parts:
1. **KiranaLang ORM modules** in `lib/kiranadb.krn` and `lib/kiranadb/*.krn`.
2. **A single native shared library** (`kiranadb.dll` on Windows, `libkiranadb.so` on Linux, `libkiranadb.dylib` on macOS) containing the vendored SQLite 3.55.0 engine and WAL connection pool.

### Adding KiranaDB to a KiranaLang Project

Point `KIRANA_LIB_DIRS` (or your project's `kirana.json` dependency paths) at KiranaDB's `lib/` directory, and place the compiled native library in your project's binary output folder (such as `dist/lib/`, `.kirana/deps/`, or alongside your executable):

```json
{
  "name": "my-studio-app",
  "version": "0.1.0",
  "language": "en",
  "paths": {
    "src": "src",
    "deps": ".kirana/deps",
    "tests": "tests",
    "out": "dist"
  }
}
```

### Building the Native SQLite Bridge from Source

If you are building KiranaDB locally from the repository (requires Zig to compile the vendored SQLite 3.55.0 amalgamation and native WAL pool):

```powershell
# Build ReleaseFast shared library + static library + C header
zig build -Doptimize=ReleaseFast

# Run native pool & BlobCache unit tests
zig build test

# Run KiranaLang ORM, AutoMigrator, and BlobCache test suites
$env:KIRANA_LIB_DIRS = "lib"
kirana run tests/orm_async_test.krn
kirana run tests/automigrate_test.krn
kirana run tests/blob_cache_test.krn
```

Compiled SQLite 3.55.0 feature flags baked into the native library:

| Compile-Time Flag | Effect |
| :--- | :--- |
| `-DSQLITE_THREADSAFE=1` | Full serialized thread safety across all worker threads |
| `-DSQLITE_ENABLE_FTS5` | Full-text search virtual tables (`CREATE VIRTUAL TABLE ... USING fts5(...)`) |
| `-DSQLITE_ENABLE_JSON1` | Native SQL JSON functions (`json_extract`, `json_each`, `json_set`, `->>`) |
| `-DSQLITE_ENABLE_RTREE` | Spatial R-Tree indexes for geometric/bounding-box queries |
| `-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1` | Defaults WAL mode to `synchronous=NORMAL` |
| `-DSQLITE_TEMP_STORE=2` | Keeps temporary B-trees and sort tables in RAM |
| `-DSQLITE_DEFAULT_MEMSTATUS=0` | Disables global allocation-counter mutex overhead |

---

## 3. Native Library Discovery (`loader.krn`)

Whenever you call `open_db(...)`, `open_driver(...)`, or `open_blob_cache(...)`, KiranaDB invokes `kiranadb.loader.load_native(explicit_path)` to resolve the native library via `kirana.ffi.open`. Loaded FFI handles are cached by the Kirana runtime so subsequent connections incur zero reload overhead.

### Candidate Resolution Order

`load_native(explicit_path)` probes paths in strict priority order and returns the first library that loads successfully:

| Priority | Source / Platform | Candidate Paths Checked |
| :---: | :--- | :--- |
| **1** | Explicit `lib_path` argument | `explicit_path` (when non-empty string) |
| **2** | Environment variable | `$env:KIRANADB_LIB` / `$KIRANADB_LIB` (via `__kirana_env("KIRANADB_LIB")`) |
| **3** | Windows (`.dll`) | `kiranadb.dll`, `dist/lib/kiranadb.dll`, `dist/kiranadb.dll`, `.kirana/deps/kiranadb.dll`, `zig-out/bin/kiranadb.dll`, `../kiranadb/dist/lib/kiranadb.dll`, `../kiranadb/zig-out/bin/kiranadb.dll`, `../../kiranadb/zig-out/bin/kiranadb.dll`, `bin/kiranadb.dll` |
| **4** | Linux (`.so`) | `libkiranadb.so`, `dist/lib/libkiranadb.so`, `zig-out/lib/libkiranadb.so`, `../kiranadb/dist/lib/libkiranadb.so`, `../kiranadb/zig-out/lib/libkiranadb.so` |
| **5** | macOS (`.dylib`) | `libkiranadb.dylib`, `dist/lib/libkiranadb.dylib`, `zig-out/lib/libkiranadb.dylib` |

### Pinning an Explicit Native Library Path

For packaged desktop applications or CI runners where the native binary lives in a custom directory, either set `KIRANADB_LIB` or pass `lib_path` directly:

```kirana
from kiranadb import open_db

# Option A: Pass explicit path directly
db = await open_db("app.db", readers=4, lib_path="C:/Program Files/MyStudio/bin/kiranadb.dll")

# Option B: Rely on KIRANADB_LIB env var or standard dist/lib/ layout
db2 = await open_db("app.db")
```

If no candidate can be opened, `load_native` raises:

```text
KiranaDB: could not load kiranadb library (<last_ffi_error>)
```

---

## 4. Opening Connections & WAL Pool Architecture

### `open_db(path, readers=4, lib_path="")`

`open_db` opens a thread-safe SQLite WAL connection pool asynchronously and resolves to a `Database` instance:

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `path` | `str` | *(required)* | Filesystem path to the SQLite `.db` file, a SQLite URI (`file:...`), or `":memory:"`. Created automatically if missing. |
| `readers` | `int` | `4` | Number of concurrent read-only WAL connections to allocate. Clamped natively to **`0..16`** (`max_readers = 16`). Ignored for in-memory databases. |
| `lib_path` | `str` | `""` | Optional explicit path to `kiranadb.dll` / `libkiranadb.so` / `libkiranadb.dylib`. |

### How 1-Writer + N-Readers WAL Routing Works

Traditional single-connection SQLite wrappers serialize every `SELECT` behind active `INSERT`/`UPDATE` transactions, causing desktop UI frames to stutter during background imports. KiranaDB splits traffic automatically inside its prepared-statement router:

```mermaid
flowchart LR
    App["KiranaLang Async Tasks"] --> Router["Statement Router"]
    Router -->|"SELECT / WITH / EXPLAIN"| RR["Atomic Round-Robin Picker"]
    Router -->|"INSERT / UPDATE / DELETE / DDL / PRAGMA / TX"| W["Writer Slot (1 Serialized Conn)"]
    RR --> R1["Reader Slot 1 (READONLY)"]
    RR --> R2["Reader Slot 2 (READONLY)"]
    RR --> RN["Reader Slot N (READONLY)"]
    W --> WAL["SQLite 3.55.0 File + WAL + 256 MB mmap"]
    R1 --> WAL
    R2 --> WAL
    RN --> WAL
```

Key routing mechanics verified in the native pool:

1. **Read-Only Detection**: Before preparing a statement, the engine trims leading whitespace (` `, `\t`, `\r`, `\n`) and checks for case-insensitive prefixes `SELECT `, `SELECT\t`, `SELECT\n`, `WITH `, or `EXPLAIN `.
2. **Round-Robin Reader Dispatch**: Matching read-only statements select a reader slot using an atomic round-robin counter (`rr_cursor % reader_count`). Each slot has its own spin-then-yield lock (64 CPU spin iterations before `Thread.yield()`), so up to `N` concurrent `SELECT` tasks run truly in parallel on separate worker threads.
3. **Serialized Writer**: All writes (`INSERT`, `UPDATE`, `DELETE`), schema changes (`CREATE`, `ALTER`, `DROP`), `PRAGMA` calls, `db.exec(...)`, `db.execute_many(...)`, and `db.atomic(...)` acquire the single writer connection (`SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI`).
4. **Zero-Reader Fallback**: If `readers=0` (or the database is `:memory:`), `reader_count` is `0` and all queries safely route to the writer connection.

### Exact SQLite PRAGMAs Configured Automatically

Every connection in the pool is tuned immediately upon open:

| Setting / PRAGMA | Applied To | Exact Value | Purpose |
| :--- | :--- | :--- | :--- |
| `sqlite3_busy_timeout` | Writer & Readers | **`10000` ms** | Waits up to 10 seconds on transient SQLite lock contention instead of failing immediately with `SQLITE_BUSY` |
| `PRAGMA journal_mode` | File-backed Writer | **`WAL`** | Enables Write-Ahead Logging so readers never block writers and writers never block readers |
| `PRAGMA synchronous` | File-backed Writer | **`NORMAL`** | Safe, durable WAL commits without an `fsync` per transaction; full durability on checkpoint |
| `PRAGMA foreign_keys` | Writer | **`ON`** | Enforces `ForeignKey` `REFERENCES` and `ON DELETE` rules on every write |
| `PRAGMA temp_store` | Writer & Readers | **`MEMORY`** | Keeps temporary sort/group-by B-trees in RAM |
| `PRAGMA cache_size` | Writer & Readers | **`-16384`** | Allocates 16 MiB (16,384 KiB) of SQLite page cache per connection |
| `PRAGMA mmap_size` | File-backed Writer & Readers | **`268435456`** | Enables up to 256 MiB of memory-mapped I/O for near-zero-copy page reads |

> [!NOTE]
> **Memory footprint of `readers`:** Because each connection configures `cache_size=-16384` (up to 16 MiB when warm), `readers=4` uses up to ~80 MiB total page cache (1 writer + 4 readers) under heavy datasets. Use `readers=2` to `4` for desktop apps, `readers=1` for lightweight CLI utilities, and `readers=8` to `16` for read-heavy multi-core services.

### Low-Level Driver Access (`open_driver` / `open_driver_sync`)

If you need raw SQLite access without the ORM `Database` wrapper, you can open `SqliteDriver` directly:

```kirana
from kiranadb import open_driver, open_driver_sync, Database

# Async driver open
drv = await open_driver("analytics.db", readers=2)
rows = await drv.query("SELECT 1 + 1 AS sum;", none)
await drv.close()

# Or wrap a synchronously opened driver in Database
sync_drv = open_driver_sync(":memory:", 1, "")
db = Database(sync_drv)
await db.close()
```

---

## 5. In-Memory Databases (`:memory:`) for Fast Unit Tests

Passing `":memory:"` (or any URI beginning with `"file::memory:"`) activates KiranaDB's in-memory mode:

- **No disk files** (`.db`, `-wal`, `-shm`) are created.
- **WAL mode and `mmap_size` are skipped** automatically (SQLite does not support WAL on private in-memory databases).
- **`reader_count` is forced to `0`**: all `SELECT` and write operations share the single writer handle so every query sees the exact same private in-memory database rather than opening empty separate in-memory databases.
- **`checkpoint()` is a fast no-op** returning `0`.

### Reusable KiranaLang Test Harness Pattern

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, IntField, TextField

User = define_model("users", {
    "id": IntField(primary_key=true, auto_increment=true),
    "email": TextField(unique=true, index=true),
    "role": TextField(default="member")
})

def make_test_db():
    db = await open_db(":memory:", readers=1)
    await db.auto_migrate([User])
    return db

def test_user_lifecycle():
    db = make_test_db()
    try:
        u = await db.objects(User).create({"email": "asha@example.com"})
        if u.pk() != 1:
            raise "Expected auto-increment PK 1, got " + str(u.pk())
        if u.get("role") != "member":
            raise "Expected default role 'member'"

        found = await db.objects(User).by_pk(1)
        if found.get("email") != "asha@example.com":
            raise "Lookup mismatch"
    finally:
        await db.close()

test_user_lifecycle()
print("All in-memory tests passed!")
```

---

## 6. `Database` Lifecycle: `version()`, `checkpoint()`, and `close()`

Every `Database` instance exposes explicit lifecycle controls so you never leave uncheckpointed WAL files or dangling native handles behind.

### Complete Lifecycle Methods

| Method | Async? | Return Value | Behavior |
| :--- | :---: | :--- | :--- |
| `db.version()` | Sync | `str` (e.g. `"0.1.0"`) | Returns the native KiranaDB library version (`kdb_version`). |
| `await db.checkpoint()` | Async | `int` (`0` on success, `< 0` on SQLite error) | Runs `sqlite3_wal_checkpoint_v2(..., SQLITE_CHECKPOINT_TRUNCATE)` on the writer connection to merge all WAL pages into the main `.db` file and truncate the `-wal` file back to 0 bytes. |
| `await db.close()` | Async | `none` | Deterministically shuts down the pool: closes every reader connection, runs `SQLITE_CHECKPOINT_TRUNCATE` on the writer (for file-backed DBs), closes the writer, and releases the native pointer. Idempotent if called more than once. |

### When to Call `checkpoint()` Explicitly

SQLite automatically performs passive checkpoints every 1,000 WAL pages (~4 MB), and `await db.close()` runs a full `TRUNCATE` checkpoint automatically. Call `await db.checkpoint()` explicitly when:

1. **Before backing up or copying the `.db` file** while the application stays running (ensures all committed transactions live inside the single main `.db` file instead of the `-wal` sidecar).
2. **After a large bulk import** (`bulk_create` of 50,000+ rows) to reclaim `-wal` disk space immediately.
3. **During idle intervals** in long-running desktop studios so `-wal` never grows unboundedly.

```kirana
# Safe hot-backup checkpoint pattern
rc = await db.checkpoint()
if rc != 0:
    print("Checkpoint warning, SQLite rc:", rc)
```

### Deterministic Shutdown with `try / finally`

Always wrap your application or worker scope in `try ... finally` so `await db.close()` executes even if an unhandled exception occurs:

```kirana
db = await open_db("catalog.db", readers=4)
try:
    await db.auto_migrate([Photo])
    # ... application workload ...
finally:
    await db.close()
```

> [!WARNING]
> Do not issue queries against `db` after `await db.close()` has completed. `close_sync()` marks `driver.closed = true` and frees the native pool handle.

---

## 7. Error Handling & Diagnostics

KiranaDB surfaces clear, descriptive exception strings containing the underlying SQLite error message (`kdb_last_error`) and the offending SQL statement whenever a database operation fails.

### Exception Catalog

| Failure Stage | Exception Prefix / Format | Common Causes |
| :--- | :--- | :--- |
| Native library missing | `"KiranaDB: could not load kiranadb library (...)"` | Native `.dll`/`.so`/`.dylib` not in search path or wrong CPU architecture |
| Database open failed | `"KiranaDB failed to open database: <path>"` | Parent directory does not exist, read-only permissions, invalid URI |
| Raw `exec` failed | `"KiranaDB SQL error: <sqlite_msg> \| SQL: <sql>"` | Syntax error in DDL/PRAGMA, locked table |
| Statement prepare failed | `"KiranaDB prepare error: <sqlite_msg> \| SQL: <sql>"` | Missing table/column, malformed SQL |
| Parameter bind failed | `"KiranaDB bind error at param <1-based-index>"` | Placeholder count mismatch (`?` vs `params.length()`) |
| `SELECT` step failed | `"KiranaDB step error: <sqlite_msg>"` | I/O error, corrupted page, busy timeout exceeded |
| Write step failed | `"KiranaDB execute error: <sqlite_msg>"` | `UNIQUE constraint failed`, `NOT NULL constraint failed`, `FOREIGN KEY constraint failed` |
| Batch write failed | `"KiranaDB bulk step error: <sqlite_msg>"` | Constraint failure on one row in `bulk_create` / `execute_many` (entire batch rolls back automatically) |
| Model validation failed | `"KiranaDB missing required field '<col>' on model '<table>'"` | Non-nullable field without default omitted in `create()` / `save()` |
| Missing record by PK | `"DoesNotExist: <table> pk=<val>"` | `await db.objects(Model).by_pk(pk)` found no matching row |

### Handling Constraint Errors Gracefully

```kirana
from kiranadb import open_db, define_model, TextField

Tag = define_model("tags", {
    "id": TextField(primary_key=true),
    "slug": TextField(unique=true)
})

db = await open_db(":memory:", readers=1)
await db.auto_migrate([Tag])

await db.objects(Tag).create({"id": "t1", "slug": "landscape"})

try:
    # Triggers SQLite UNIQUE constraint violation on "slug"
    await db.objects(Tag).create({"id": "t2", "slug": "landscape"})
except err:
    msg = str(err)
    if msg.find("UNIQUE constraint failed") >= 0:
        print("Tag slug already exists; reusing existing tag.")
        existing = await db.objects(Tag).filter("slug", "=", "landscape").first()
        print("Reused tag id:", existing.pk())
    else:
        print("Unexpected DB error:", msg, "| last_error:", db.driver.last_error())
        raise err

await db.close()
```

### Troubleshooting `SQLITE_BUSY` / Contention

- **Within one process**: KiranaDB's native pool serializes all writes cleanly and gives every connection a **10,000 ms** `busy_timeout`, eliminating intra-process `SQLITE_BUSY` errors.
- **Across multiple OS processes** sharing the same `.db` file: Keep write transactions short (batch writes in chunks of 500–5,000 rows), avoid holding `db.atomic(fn)` open while performing slow network or disk I/O, and never place SQLite WAL databases on network shares (SMB/NFS) where POSIX/Win32 shared-memory locks (`-shm`) are unreliable.

---

## Next Steps

- [Models & Fields Reference](models-and-fields.md) — Every field type (`IntField`, `FloatField`, `TextField`, `BoolField`, `BlobField`, `JsonField`, `DateTimeField`, `ForeignKey`), `define_model()`, and `composite_indexes`.
- [QuerySet, CRUD & Transactions](queryset-and-crud.md) — Every lookup operator, chaining, `Record` methods, `db.atomic()`, and raw parameterized SQL.
- [Auto-Migrations Internals](auto-migrations-internals.md) — How declarative schema diffing, table rebuilds, and `_kiranadb_migrations` work under the hood.
- [BlobCache & Performance Tuning](blob-cache-and-performance.md) — Zero-copy binary caching, LRU eviction, WAL tuning, and indexing strategy.
