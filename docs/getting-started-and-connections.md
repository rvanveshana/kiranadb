# Getting Started & Connections

**KiranaDB** gives **KiranaLang** applications a pure-async, Django-style SQLite ORM, declarative auto-migrator, and zero-copy LRU `BlobCache` backed by a bundled **SQLite 3.55.0** WAL engine. The same code runs on both the KiranaLang VM and compiled Native AOT executables across Windows, Linux, and macOS.

---

## 1. Quick Start in 60 Seconds

Copy and run this complete KiranaLang program to open a WAL-mode database, define a model, auto-migrate the schema, insert records, fan out concurrent reads, checkpoint the WAL, and close cleanly:

```kirana
# kirana: language=en
from kiranadb import (
    open_db, define_model,
    TextField, IntField, FloatField, BoolField, JsonField
)

# 1. Declare your model schema as data (VM + Native AOT parity)
Photo = define_model("photos", {
    "id": TextField(primary_key=true),
    "filename": TextField(unique=true, index=true),
    "rating": IntField(default=0, index=true),
    "sharpness": FloatField(default=0.0),
    "starred": BoolField(default=false, index=true),
    "edits": JsonField(default={})
})

# 2. Open a WAL-mode pool (1 serialized writer + 4 concurrent readers)
db = await open_db("studio.db", readers=4)

try:
    print("KiranaDB version:", db.version())

    # 3. Create missing tables, columns, and indexes automatically
    report = await db.auto_migrate([Photo])
    print("Applied DDL statements:", report["applied"].length())

    # 4. Insert single & batched rows asynchronously
    await db.objects(Photo).create({
        "id": "p_001",
        "filename": "IMG_0001.CR3",
        "rating": 5,
        "sharpness": 0.94,
        "starred": true,
        "edits": {"exposure": 0.35, "lut": "Film Natural"}
    })

    await db.objects(Photo).bulk_create([
        {"id": "p_002", "filename": "IMG_0002.CR3", "rating": 4, "sharpness": 0.81},
        {"id": "p_003", "filename": "IMG_0003.CR3", "rating": 2, "sharpness": 0.42}
    ])

    # 5. Fan out concurrent reads across the WAL reader pool
    t_total = db.objects(Photo).count()
    t_picks = db.objects(Photo).filter("rating", ">=", 4).order_by("-sharpness").all()

    total = await t_total
    picks = await t_picks
    print("Total photos:", total, "| High-rated picks:", picks.length())

    for rec in picks:
        print(" -", rec.get("filename"), "sharpness:", rec.get("sharpness"), "edits:", rec.get("edits"))

    # 6. Optional explicit WAL checkpoint (close() also checkpoints automatically)
    await db.checkpoint()
finally:
    await db.close()
```

---

## 2. Installation & Building from Source

KiranaDB ships two components:
1. **KiranaLang ORM modules** under `lib/kiranadb.krn` and `lib/kiranadb/*.krn`.
2. **A single native shared library** (`kiranadb.dll` on Windows, `libkiranadb.so` on Linux, `libkiranadb.dylib` on macOS) containing vendored SQLite 3.55.0 and the native WAL pool / `BlobCache`.

### Adding KiranaDB to Your Project

Add `lib` to `KIRANA_LIB_DIRS` (or declare it in `kirana.json`), and place the native library in your executable directory, `dist/lib/`, or `zig-out/bin/` (`zig-out/lib/` on Linux/macOS):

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

### Compiling the Native Core & Running Tests

```powershell
# Compile vendored SQLite 3.55.0 + native WAL pool (ReleaseSafe)
zig build -Doptimize=ReleaseSafe

# Run native Zig WAL pool, transaction isolation, and BlobCache unit tests
zig build test

# Run the complete KiranaLang test suite
kirana test

# Verify source file line-count budgets
./tools/check_src_sizes.ps1
```

### Compiled SQLite 3.55.0 Feature Flags

| Compile-Time Flag | Purpose |
| :--- | :--- |
| `-DSQLITE_THREADSAFE=1` | Full serialized thread safety across worker threads |
| `-DSQLITE_DQS=0` | Disables legacy double-quoted string literals so `"name"` is strictly an identifier |
| `-DSQLITE_ENABLE_FTS5` | Full-text search virtual tables (`USING fts5(...)`) with BM25 ranking |
| `-DSQLITE_ENABLE_JSON1` | Native SQL JSON functions (`json_extract`, `json_each`, `json_set`, `->>`) |
| `-DSQLITE_ENABLE_RTREE` | Spatial R-Tree indexes for geometric / bounding-box lookups |
| `-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1` | Defaults WAL mode to `synchronous=NORMAL` |
| `-DSQLITE_TEMP_STORE=2` | Keeps temporary B-trees and sort tables in RAM |
| `-DSQLITE_DEFAULT_MEMSTATUS=0` | Removes global memory-accounting mutex contention |

---

## 3. Native Library Discovery (`loader.krn`)

`kiranadb.loader.load_native(explicit_path)` resolves the native library using KiranaLang's built-in `kirana.ffi.open` discovery with zero platform-specific boilerplate:

| Priority | Source | Behavior |
| :---: | :--- | :--- |
| **1** | `explicit_path` argument | If non-empty (`open_db(..., lib_path="...")`), loads that exact path immediately. |
| **2** | `KIRANADB_LIB` environment variable | If set and non-empty, loads the path from `KIRANADB_LIB`. |
| **3** | `kirana.ffi.open("kiranadb")` | Built-in cross-OS auto-discovery that automatically resolves `kiranadb.dll` (Windows), `libkiranadb.so` (Linux), or `libkiranadb.dylib` (macOS) across the executable directory, `KIRANA_LIB_DIRS`, `./dist/lib`, `./zig-out/bin`, `./zig-out/lib`, and sibling package folders. |

```kirana
from kiranadb import open_db

# Standard zero-config open (uses KIRANADB_LIB or kirana.ffi.open("kiranadb"))
db = await open_db("app.db", readers=4)

# Or pin an explicit binary path in packaged installers
db_pinned = await open_db("app.db", readers=4, lib_path="/opt/mystudio/lib/libkiranadb.so")
```

If no native library can be loaded, `load_native` raises:

```text
KiranaDB: could not load native 'kiranadb' library (<ffi_error>)
```

---

## 4. Opening Connections & WAL Pool Tuning

### `await open_db(path, readers=4, lib_path="")`

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `path` | `str` | *(required)* | Path to a SQLite `.db` file, a SQLite URI (`file:...`), or `":memory:"`. Created automatically if missing. |
| `readers` | `int` | `4` | Number of concurrent read-only WAL connections (`0..16`). Automatically `0` for in-memory databases. |
| `lib_path` | `str` | `""` | Optional explicit path to the native shared library. |

### Statement Routing & Automatic PRAGMAs

```mermaid
flowchart LR
    Tasks["KiranaLang Async Tasks"] --> Router["Statement Router"]
    Router -->|"Inside db.atomic() / TxHandle"| W["Writer Slot (Read-Your-Own-Writes)"]
    Router -->|"Read-only SELECT/WITH/EXPLAIN (verified via sqlite3_stmt_readonly)"| RR["Round-Robin Reader Pool (0..16)"]
    Router -->|"INSERT/UPDATE/DELETE/Writable CTE/DDL/PRAGMA"| W
    W --> SQLite["SQLite 3.55.0 (WAL + 256 MiB mmap)"]
    RR --> SQLite
```

Every connection is tuned upon open:

| Setting / PRAGMA | Applied To | Value | Effect |
| :--- | :--- | :--- | :--- |
| `sqlite3_busy_timeout` | Writer & Readers | `10000` ms | Waits up to 10 seconds on transient multi-process lock contention |
| `PRAGMA journal_mode` | File-backed Writer | `WAL` | Readers never block writers; writers never block readers |
| `PRAGMA synchronous` | File-backed Writer | `NORMAL` | Fast durable WAL commits; full flush on checkpoint |
| `PRAGMA foreign_keys` | Writer | `ON` | Enforces `ForeignKey` `REFERENCES` and `ON DELETE` rules |
| `PRAGMA temp_store` | Writer & Readers | `MEMORY` | In-memory temporary sort and group-by tables |
| `PRAGMA cache_size` | Writer & Readers | `-16384` | Up to 16 MiB page cache per connection |
| `PRAGMA mmap_size` | File-backed Connections | `268435456` | Up to 256 MiB memory-mapped reads |

### Low-Level Driver Access (`kiranadb.driver`)

When you want raw SQLite access without ORM models, import `open_driver` or `open_driver_sync` from `kiranadb.driver`:

```kirana
from kiranadb import Database
from kiranadb.driver import open_driver, open_driver_sync

# Async low-level driver
drv = await open_driver("analytics.db", readers=2)
rows = await drv.query("SELECT 1 + 1 AS total;", none)
await drv.close()

# Synchronous open wrapped in Database
sync_drv = open_driver_sync(":memory:", 1, "")
db = Database(sync_drv)
await db.close()
```

---

## 5. In-Memory Databases (`:memory:`) for Fast Unit Tests

Passing `":memory:"`, `"file::memory:..."`, or any URI containing `mode=memory` activates KiranaDB's in-memory mode:
- No `.db`, `-wal`, or `-shm` files are written to disk.
- `reader_count` is kept at `0` so all reads and writes share the exact same private in-memory database.
- `checkpoint()` is an instant no-op returning `0`.

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, IntField, TextField

User = define_model("users", {
    "id": IntField(primary_key=true),
    "email": TextField(unique=true, index=true),
    "role": TextField(default="member")
})

db = await open_db(":memory:", readers=1)
try:
    await db.auto_migrate([User])
    u = await db.objects(User).create({"email": "asha@example.com"})
    if u.pk() != 1:
        raise "Expected generated PK 1"
finally:
    await db.close()
```

---

## 6. Lifecycle Management (`version`, `checkpoint`, `close`) & Closed-Handle Safety

| Method | Async? | Returns | Behavior |
| :--- | :---: | :--- | :--- |
| `db.version()` | Sync | `str` | Native KiranaDB version string (e.g. `"0.1.0"`). |
| `await db.checkpoint()` | Async | `int` (`0` = OK) | Runs `SQLITE_CHECKPOINT_TRUNCATE` on the writer to fold WAL frames back into the main `.db` file and truncate `-wal` to 0 bytes. |
| `await db.close()` | Async | `none` | Marks the handle closed synchronously, closes all readers, runs `SQLITE_CHECKPOINT_TRUNCATE` on the writer, closes the writer, and releases FFI handles. Idempotent. |

> [!TIP]
> **Use-after-free protection:** As soon as `db.close()` is invoked, `driver.closed` is marked `true` synchronously. Any subsequent call on `db` (`query`, `exec`, `execute`, `checkpoint`, etc.) fails fast with `"KiranaDB: handle is closed"` rather than touching freed native memory.

Call `await db.checkpoint()` explicitly before hot-copying a live `.db` file for backup or immediately after importing tens of thousands of rows. Always wrap your database scope in `try ... finally: await db.close()`.

---

## 7. Error Handling & Diagnostics

Native SQLite errors are stored in **thread-local memory** (`kdb_last_error`), so concurrent tasks never clobber one another's error messages.

| Stage | Exception Format | Typical Cause |
| :--- | :--- | :--- |
| Library missing | `"KiranaDB: could not load native 'kiranadb' library (...)"` | Native binary missing from search paths or wrong architecture |
| Open failed | `"KiranaDB failed to open database: <path>"` | Missing parent directory or read-only filesystem permissions |
| Closed handle | `"KiranaDB: handle is closed"` | Method called after `close()` |
| Raw `exec` error | `"KiranaDB SQL error: <msg> \| SQL: <sql>"` | Syntax error in DDL or PRAGMA |
| Prepare error | `"KiranaDB prepare error: <msg> \| SQL: <sql>"` | Unknown table/column or malformed SQL |
| Bind error | `"KiranaDB bind error at param <1-based-idx>"` | Placeholder count mismatch or out-of-range index |
| Step / write error | `"KiranaDB execute error: <msg>"` | `UNIQUE`, `NOT NULL`, or `FOREIGN KEY` constraint violation |
| Validation error | `"KiranaDB missing required field '<col>' on model '<table>'"` | Required field omitted on `create()` or `bulk_create()` |
| SQLi rejection | `"QuerySet invalid operator '<op>'"` / `"QuerySet select unknown field '<col>'"` | Non-allowlisted operator or undeclared column name |
| Missing row | `"DoesNotExist: <table> pk=<val>"` | `by_pk(pk)` found no matching row |

```kirana
try:
    await db.objects(Tag).create({"id": "t2", "slug": "landscape"})
except err:
    if str(err).find("UNIQUE constraint failed") >= 0:
        existing = await db.objects(Tag).filter("slug", "=", "landscape").first()
        print("Reusing existing tag:", existing.pk())
    else:
        raise err
```

---

## Next Steps

- [Models & Fields Reference](models-and-fields.md)
- [QuerySet, CRUD & Transactions](queryset-and-crud.md)
- [Auto-Migrations Internals](auto-migrations-internals.md)
- [BlobCache & Performance Tuning](blob-cache-and-performance.md)
