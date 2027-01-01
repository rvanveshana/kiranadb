# How to Handle Errors and Transactions

Run atomic transactions with read-your-own-writes isolation, roll back cleanly on errors, handle UNIQUE and FOREIGN KEY violations, and recover from lock contention.

Reliable local storage requires clear transaction boundaries and explicit handling of constraint violations, missing rows, and closed handles. This guide walks through KiranaDB's transaction model and concrete error-recovery patterns.

## Run Multi-Step Writes Inside `db.atomic(fn)`

Use `await db.atomic(fn)` whenever two or more SQL operations must commit or roll back together:

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, TextField, IntField

Account = define_model("accounts", {
    "id": TextField(primary_key=true),
    "balance": IntField(default=0)
})

Ledger = define_model("ledger", {
    "id": IntField(primary_key=true),
    "from_id": TextField(),
    "to_id": TextField(),
    "amount": IntField()
})

db = await open_db("ledger.db", readers=4)
try:
    await db.auto_migrate([Account, Ledger])
    await db.objects(Account).create({"id": "alice", "balance": 1000})
    await db.objects(Account).create({"id": "bob", "balance": 250})

    def transfer(tx_db):
        res = tx_db.driver.execute_sync(
            'UPDATE "accounts" SET "balance" = "balance" - ? WHERE "id" = ? AND "balance" >= ?;',
            [300, "alice", 300]
        )
        if res["changes"] == 0:
            raise "Insufficient funds"

        tx_db.driver.execute_sync(
            'UPDATE "accounts" SET "balance" = "balance" + ? WHERE "id" = ?;',
            [300, "bob"]
        )
        tx_db.driver.execute_sync(
            'INSERT INTO "ledger" ("from_id", "to_id", "amount") VALUES (?, ?, ?);',
            ["alice", "bob", 300]
        )

        # Read-your-own-writes: routes to pool.writer even with readers=4 on disk
        rows = tx_db.driver.query_sync('SELECT "balance" FROM "accounts" WHERE "id" = ?;', ["alice"])
        return rows[0]["balance"]

    remaining = await db.atomic(transfer)
    print("Alice balance after transfer:", remaining) # 700
finally:
    await db.close()
```

### Rules Inside `fn(tx_db)`

- **Use `tx_db`, not the outer `db`**: `tx_db` wraps the scoped `TxHandle` (`is_tx == true`). Executing writes against the outer `db` from inside `fn` would deadlock waiting on `tx_mutex`, which `tx_db` already holds.
- **Use synchronous driver methods (`execute_sync`, `query_sync`, `exec_sync`)**: `db.atomic(fn)` already runs `fn` on an async worker thread. Calling synchronous methods on `tx_db.driver` avoids spawning nested async tasks and executes directly on the active `TxHandle`.
- **Do not keep `tx_db` after `fn` returns**: Once `fn` finishes or raises, KiranaDB commits or rolls back and calls `close_tx_sync()`, marking `tx_db.driver.closed = true`.

## Automatic Rollback on Exceptions

If `fn(tx_db)` raises any exception—whether a business rule error (`raise "Insufficient funds"`) or a SQLite constraint error—`_atomic_sync` executes `tx_drv.abort_tx_sync()`, which runs `ROLLBACK;`, closes the `TxHandle`, releases `tx_mutex`, and re-raises the original error (appending a diagnostic note only if rollback itself failed):

```kirana
def fail_midway(tx_db):
    tx_db.driver.execute_sync('INSERT INTO "accounts" ("id", "balance") VALUES (?, ?);', ["temp", 50])
    raise "intentional abort"

try:
    await db.atomic(fail_midway)
except err:
    print("Transaction aborted:", err)

# "temp" was rolled back completely
assert_eq(await db.objects(Account).filter("id", "=", "temp").exists(), false)
```

## Handle Constraint Violations and `DoesNotExist`

KiranaDB stores SQLite error text in a 512-byte thread-local buffer (`tls_last_err`), so concurrent tasks never overwrite each other's diagnostics. Match against the stable SQLite and KiranaDB message prefixes to implement recovery paths:

### Idempotent Get-or-Create on `UNIQUE` Violations

```kirana
def get_or_create_tag(db, tag_id: str, slug: str):
    try:
        return await db.objects(Tag).create({"id": tag_id, "slug": slug})
    except err:
        if str(err).find("UNIQUE constraint failed") >= 0:
            return await db.objects(Tag).filter("slug", "=", slug).first()
        raise err
```

### Handling `FOREIGN KEY constraint failed`

Because `PRAGMA foreign_keys=ON;` is enabled on every writer, inserting a child pointing to a missing parent—or deleting a parent referenced by an `ON DELETE RESTRICT` child—raises `"KiranaDB execute error: FOREIGN KEY constraint failed"`:

```kirana
try:
    await db.objects(Photo).create({"id": "p9", "album_id": "missing_album", "path": "x.cr3"})
except err:
    if str(err).find("FOREIGN KEY constraint failed") >= 0:
        print("Parent album does not exist; create the album first.")
    else:
        raise err
```

### Handling Missing Primary Keys (`by_pk` vs. `first`)

- `await db.objects(Photo).by_pk("p99")` raises `"DoesNotExist: photos pk=p99"` when absent.
- `await db.objects(Photo).filter("id", "=", "p99").first()` returns `none` when absent without raising.

Choose `first()` for expected-optional lookups and `by_pk()` when a missing record is an error condition.

## Busy Timeouts and Multi-Process Lock Contention

Every connection opened by `Pool.open` and `BlobCache.open` calls `sqlite3_busy_timeout(db, 10000)` (10 seconds). Within a single process, KiranaDB serializes writers in memory via `pool.tx_mutex` so intra-process `SQLITE_BUSY` errors do not occur.

If a **second OS process** holds a write lock on the same `.db` file for longer than 10 seconds, SQLite returns `SQLITE_BUSY` (`"database is locked"`). Mitigate cross-process contention by:

1. Keeping write transactions short (chunk large bulk imports into 1,000–5,000 row batches).
2. Retrying idempotent operations with brief backoff when `str(err).find("database is locked") >= 0`.
3. Increasing the busy timeout on a specific database if needed with `await db.exec("PRAGMA busy_timeout=30000;")`.

## Complete Error Message Reference

| Error Substring | Origin | Recovery Action |
| :--- | :--- | :--- |
| `"KiranaDB: could not load native 'kiranadb' library"` | `loader.krn` | Build native library or set `KIRANADB_LIB` / `lib_path` |
| `"KiranaDB failed to open database:"` | `driver.krn` | Ensure parent directory exists and is writable |
| `"KiranaDB: handle is closed"` / `"BlobCache: handle is closed"` | `driver.krn` / `blob_cache.krn` | Do not reuse handles after `close()`; reopen if needed |
| `"KiranaDB missing required field '<col>' on model '<table>'"` | `model.krn` | Supply the missing non-nullable field or add a `default` |
| `"QuerySet unknown field"` / `"QuerySet select unknown field"` | `queryset.krn` | Fix column typo or validate user sort/filter inputs via `Model.has_field(col)` |
| `"QuerySet invalid operator"` | `queryset.krn` | Use one of the 11 allowlisted operators |
| `"KiranaDB: invalid foreign key on_delete action"` | `fields.krn` | Use `NO ACTION`, `RESTRICT`, `SET NULL`, `SET DEFAULT`, or `CASCADE` |
| `"DoesNotExist: <table> pk=<val>"` | `queryset.krn` | Catch or use `.filter(...).first()` for optional lookups |
| `"UNIQUE constraint failed"` | SQLite | Fall back to lookup/update or upsert |
| `"FOREIGN KEY constraint failed"` | SQLite | Insert parent row first or check `on_delete` rule |
| `"BlobCache get failed after concurrent size changes"` | `blob_cache.krn` | Key was resized >5 times mid-read; retry `fetch(key)` |

## Related Pages

- [Architecture and the Embedded SQLite 3.55.0 Engine](../topics/architecture-and-sqlite-engine.md)
- [How to Manage Connections and WAL Mode](manage-connections-and-wal.md)
- [BlobCache and Driver API Reference](../reference/blob-cache-and-driver-api.md)
