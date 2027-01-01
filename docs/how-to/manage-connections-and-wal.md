# How to Manage Connections and WAL Mode

Configure on-disk WAL pools, in-memory test databases, native library discovery, concurrent async readers/writers, checkpoints, and deterministic shutdown.

This guide covers practical connection-management recipes for KiranaDB across desktop applications, background services, and unit tests.

## Open a File-Backed WAL Database

Pass a file path and reader count to `open_db(path, readers=4, lib_path="")`:

```kirana
# kirana: language=en
from kiranadb import open_db

db = await open_db("studio.db", readers=4)
try:
    jm = await db.fetch_one("PRAGMA journal_mode;")
    print("Journal mode:", jm["journal_mode"]) # "wal"
finally:
    await db.close()
```

When `path` is file-backed, `Pool.open` (`src/engine.zig`) applies these settings automatically:

| Setting | Connections | Value | Purpose |
| :--- | :--- | :--- | :--- |
| `sqlite3_busy_timeout` | Writer & readers | `10000` ms | Retries transient SQLite lock contention for up to 10 seconds |
| `PRAGMA journal_mode` | Writer | `WAL` | Readers and writer proceed concurrently without blocking each other |
| `PRAGMA synchronous` | Writer | `NORMAL` | Durable WAL commits without per-commit main-file fsync overhead |
| `PRAGMA foreign_keys` | Writer | `ON` | Enforces `ForeignKey` `REFERENCES` and `ON DELETE` rules |
| `PRAGMA temp_store` | Writer & readers | `MEMORY` | Keeps temporary sort/group B-trees in RAM |
| `PRAGMA cache_size` | Writer & readers | `-16384` | Up to 16 MiB SQLite page cache per connection |
| `PRAGMA mmap_size` | Writer & readers | `268435456` | Up to 256 MiB memory-mapped I/O |

### Sizing `readers`

`Pool.open` clamps `readers` to `0..16` (`max_readers = 16`). Because each connection can warm up to 16 MiB of SQLite page cache (`cache_size=-16384`), size the pool to your concurrency profile:

| Workload | Recommended `readers` | Warm Page Cache Budget |
| :--- | :---: | :--- |
| CLI tools, one-off scripts, unit tests | `1` | ~32 MiB |
| Desktop applications (UI + background indexer) | `4` (default) | ~80 MiB |
| Read-heavy local servers or RAG retrieval | `8`–`16` | ~144–272 MiB |
| In-memory databases (`:memory:`) | `1` (internally `0`) | ~16 MiB |

## Use `:memory:` Databases for Fast, Isolated Tests

Any path matching `":memory:"`, starting with `"file::memory:"`, or containing `"mode=memory"` activates KiranaDB's in-memory path (`isMemoryPath` in `src/engine.zig`):

- Skips `journal_mode=WAL`, `synchronous=NORMAL`, and `mmap_size`.
- Sets `reader_count = 0` so every read and write hits the exact same private in-memory SQLite instance.
- Makes `await db.checkpoint()` a fast no-op returning `0`.

```kirana
db = await open_db(":memory:", readers=1)
try:
    await db.auto_migrate([Album, Photo])
    # Run tests with zero disk I/O
finally:
    await db.close()
```

## Pin or Override the Native Library Path

`kiranadb.loader.load_native(explicit_path)` searches in this exact order:

1. `lib_path` passed to `open_db(..., lib_path="...")` or `open_blob_cache(..., lib_path="...")`.
2. The `KIRANADB_LIB` environment variable.
3. `kirana.ffi.open("kiranadb")` auto-discovery (`kiranadb.dll` / `libkiranadb.so` / `libkiranadb.dylib` across the executable directory, `KIRANA_LIB_DIRS`, `./dist/lib`, `./zig-out/bin`, `./zig-out/lib`, and installed package folders).

In packaged installers where you bundle the shared library alongside your Native AOT executable, pass `lib_path` explicitly to avoid ambient `PATH` ambiguity:

```kirana
db = await open_db("app.db", readers=4, lib_path="./dist/lib/kiranadb.dll")
```

## Run Concurrent Async Readers Alongside Writers

Launch independent read tasks before awaiting them so KiranaLang schedules them across your WAL reader slots simultaneously:

```kirana
t_count = db.objects(Photo).count()
t_keepers = db.objects(Photo).filter("status", "=", 1).order_by("-sharpness").limit(50).all()
t_orphans = db.objects(Photo).filter("album_id", "isnull", true).exists()

total = await t_count
keepers = await t_keepers
has_orphans = await t_orphans
```

While those readers run on `pool.readers[...]`, a background task calling `bulk_create()` or `db.atomic()` writes to `pool.writer` without stalling readers. Readers observe a consistent snapshot as of the last committed transaction.

## Checkpoint WAL Before Hot Backups and Close Deterministically

SQLite WAL mode appends writes to `<db>-wal` until checkpointed. Before copying a live `.db` file for backup—or immediately after a multi-thousand-row import—flush and truncate the WAL file explicitly:

```kirana
rc = await db.checkpoint()
if rc != 0:
    raise "WAL checkpoint failed with code: " + str(rc)
```

Always close databases in a `try ... finally` block:

```kirana
db = await open_db("studio.db", readers=4)
try:
    # Application work
    await db.auto_migrate([Photo])
finally:
    await db.close()
```

`db.close()` sets `driver.closed = true` synchronously before spawning native cleanup, closes all reader slots, rolls back any uncommitted writer transaction, runs `SQLITE_CHECKPOINT_TRUNCATE` on disk, and frees native handles. Any later call on `db` fails fast with `"KiranaDB: handle is closed"` instead of touching freed memory.

## Drop Down to `SqliteDriver` Without ORM Models

If a tool or script only needs parameterized raw SQL, open the low-level driver directly:

```kirana
from kiranadb import Database
from kiranadb.driver import open_driver, open_driver_sync

drv = await open_driver("metrics.db", readers=2)
try:
    rows = await drv.query("SELECT 1 + 1 AS total;")
    print(rows[0]["total"])
finally:
    await drv.close()

# Or wrap a synchronously opened driver in Database
db = Database(open_driver_sync(":memory:", 1, ""))
await db.close()
```

## Troubleshooting Connection Issues

- **`KiranaDB: could not load native 'kiranadb' library (...)`**: Build the native library with `zig build -Doptimize=ReleaseSafe` or set `KIRANADB_LIB` to the compiled `.dll`/`.so`/`.dylib` path.
- **`KiranaDB failed to open database: <path>`**: Verify the parent directory exists and is writable; SQLite creates missing `.db` files automatically but does not create missing parent folders.
- **Network shares (SMB / NFS)**: Do not place WAL-mode SQLite databases on SMB or NFS mounts; SQLite WAL shared-memory (`-shm`) locking requires a local filesystem.

## Related Pages

- [Architecture and the Embedded SQLite 3.55.0 Engine](../topics/architecture-and-sqlite-engine.md)
- [How to Handle Errors and Transactions](handle-errors-and-transactions.md)
- [BlobCache and Driver API Reference](../reference/blob-cache-and-driver-api.md)
