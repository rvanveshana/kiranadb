# Auto-Migrations Internals

KiranaDB includes a pure-async **declarative schema migration engine** (`lib/kiranadb/migrator.krn`). Instead of maintaining hand-numbered migration scripts (`0001_init.sql`, `0002_add_col.sql`, ...), you declare the target schema with `define_model(...)` and call `await db.auto_migrate(models)`. KiranaDB introspects the live SQLite database, computes the exact schema diff, executes additive DDL or atomic shadow-table rebuilds inside a transaction, guards destructive column drops by default, and records a monotonic SQL audit log in `_kiranadb_migrations`.

---

## 1. Declarative Auto-Migrations vs. File-Based Migrators

| Capability | KiranaDB Auto-Migrator | File-Based Migrators (Alembic / Django) |
| :--- | :--- | :--- |
| **Source of truth** | Live SQLite catalog (`sqlite_master`, `PRAGMA table_info`, `PRAGMA index_list`) vs. `ModelSpec` list | Ordered migration scripts on disk |
| **Branch merge conflicts** | **Zero** — independent model additions merge cleanly | Linear head/branch conflicts |
| **Single-binary AOT deployment** | **Zero external migration folders to ship** | Must bundle migration directory |
| **Multi-version jumps** | Upgrades v1.0 directly to v2.5 in a single diff pass | Replays every historical script sequentially |
| **Idempotency** | Re-running when synced executes **0 statements** | Requires graph-state tracking |
| **Destructive protection** | `allow_destructive=false` default blocks column drops while still applying safe additive ops | Manual PR review |

---

## 2. Introspection & Diff Classification (`migrator.krn`)

```mermaid
flowchart TD
    Start["plan_migrations / auto_migrate(models)"] --> Hist["Ensure _kiranadb_migrations table"]
    Hist --> Tables["Query sqlite_master for user tables"]
    Tables --> Loop{"For each ModelSpec"}
    Loop -->|"Table missing"| Create["create_table + create_index ops"]
    Loop -->|"Table exists"| Intro["PRAGMA table_info + PRAGMA index_list"]
    Intro --> Drop{"Live columns missing from ModelSpec?"}
    Drop -->|"Yes"| DropOp["drop_columns op (rebuild_ops + safe fallback_ops)"]
    Drop -->|"No"| Rebuild{"Type / PK / NOT NULL / DEFAULT changed OR unsafe new col?"}
    Rebuild -->|"Yes"| RebuildOps["Atomic __kdb_tmp_<table> shadow rebuild"]
    Rebuild -->|"No"| Additive["ALTER TABLE ADD COLUMN + CREATE INDEX"]
```

### Exact Diff Rules

For every existing table, KiranaDB compares `PRAGMA table_info` and `PRAGMA index_list` against each `Field` on `ModelSpec`:

| Schema Change Detected | Strategy | Needs `allow_destructive=true`? |
| :--- | :--- | :---: |
| New table | `CREATE TABLE IF NOT EXISTS ...` + all indexes | No |
| New column that is `nullable=true` or has a `default` (not `primary_key`, not `unique`) | Fast `ALTER TABLE "<table>" ADD COLUMN ...;` | No |
| New single-column or composite index | Fast `CREATE [UNIQUE ]INDEX IF NOT EXISTS ...;` | No |
| Existing column changed SQLite type (`INTEGER` ↔ `REAL` ↔ `TEXT` ↔ `BLOB`) | Atomic `__kdb_tmp_<table>` shadow rebuild | No |
| Existing column changed `primary_key` flag | Atomic shadow rebuild | No |
| Existing non-PK column changed `nullable` (`NOT NULL` toggle) | Atomic shadow rebuild | No |
| Existing non-PK column changed `default` literal (normalized `NULL` / `none` treated equivalently) | Atomic shadow rebuild | No |
| New column with `primary_key=true`, `unique=true`, or `NOT NULL` without default | Atomic shadow rebuild | No |
| Existing live column removed from `ModelSpec` | Destructive `drop_columns` op (skipped when `allow_destructive=false`, while **safe additive columns & indexes in `fallback_ops` still apply!**) | **Yes** |

> [!IMPORTANT]
> **Safe Additive Operations Never Stall Behind a Blocked Drop:** If a release both removes an obsolete column *and* adds a new nullable/defaulted column or index, running `await db.auto_migrate(models, allow_destructive=false)` skips dropping the obsolete column (emitting a warning and recording it in `skipped`) while **still applying** the safe `ALTER TABLE ADD COLUMN` and `CREATE INDEX` operations via `fallback_ops`.

---

## 3. Atomic Shadow-Table Rebuild (`__kdb_tmp_<table>`)

Whenever SQLite's `ALTER TABLE` cannot express a change in place (type changes, `NOT NULL` / `DEFAULT` changes, new `UNIQUE` columns, or opt-in column drops), KiranaDB runs SQLite's official shadow-table rebuild inside a `TxHandle` transaction:

1. Disables foreign key checks before opening the transaction (`PRAGMA foreign_keys=OFF;`) so dropping the old table does not fire `ON DELETE CASCADE` on child tables.
2. Opens a writer-exclusive transaction (`begin_tx_sync()`).
3. Executes:
   - `DROP TABLE IF EXISTS "__kdb_tmp_<table>";`
   - `CREATE TABLE IF NOT EXISTS "__kdb_tmp_<table>" (...new schema...);`
   - `INSERT INTO "__kdb_tmp_<table>" (<shared_cols>) SELECT <shared_cols> FROM "<table>";`
   - `DROP TABLE "<table>";`
   - `ALTER TABLE "__kdb_tmp_<table>" RENAME TO "<table>";`
   - Recreates every declared single-column and composite index.
4. Inserts the audit entry into `_kiranadb_migrations`.
5. Commits (`commit_tx_sync()`), closes the transaction handle, and immediately restores `PRAGMA foreign_keys=ON;` (both on success and on rollback).

All table, column, and index names are quoted through `quote_ident`, escaping embedded `"` characters safely.

---

## 4. The `_kiranadb_migrations` Audit Table

```sql
CREATE TABLE IF NOT EXISTS "_kiranadb_migrations" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "name" TEXT UNIQUE NOT NULL,
    "sql" TEXT NOT NULL,
    "applied_at" INTEGER NOT NULL
);
```

- **`name`** is strictly collision-free even when multiple migrations run within the exact same millisecond:
  `"auto_" + str(ts) + "_" + str(seq) + "_" + str(applied_sql.length())`, where `seq` is queried atomically inside the transaction as `COALESCE(MAX("id"), 0) + 1`.
- Rows are recorded only when `applied_sql.length() > 0` and `dry_run` is `false`.

---

## 5. Migration API Reference

- **`await db.plan_migrations(models)`** → `{"operations": list[dict], "warnings": list[str]}` (read-only diff preview).
- **`await db.auto_migrate(models, allow_destructive=false, dry_run=false)`** → `{"applied": list[str], "skipped": list[str], "warnings": list[str], "plan": list[dict]}`.
- **`await db.migration_history()`** → `list[dict]` (`id`, `name`, `sql`, `applied_at`) ordered by `id ASC`.

---

## 6. End-to-End Schema Evolution Example

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, IntField, FloatField, TextField, JsonField

db = await open_db(":memory:", readers=1)
try:
    # V1: Initial table
    PhotoV1 = define_model("photos", {
        "id": TextField(primary_key=true),
        "path": TextField(unique=true),
        "status": IntField(default=0)
    })
    await db.auto_migrate([PhotoV1])
    await db.objects(PhotoV1).create({"id": "p1", "path": "a.jpg", "status": 1})

    # V2: Fast additive columns + indexes
    PhotoV2 = define_model("photos", {
        "id": TextField(primary_key=true),
        "path": TextField(unique=true),
        "status": IntField(default=0, index=true),
        "rating": IntField(default=0, index=true),
        "edits": JsonField(default={})
    })
    r2 = await db.auto_migrate([PhotoV2])
    print("V2 additive ops:", r2["applied"].length())

    # V3: Column type + default change triggers atomic rebuild preserving all data
    PhotoV3 = define_model("photos", {
        "id": TextField(primary_key=true),
        "path": TextField(unique=true),
        "status": IntField(default=0, index=true),
        "rating": FloatField(default=0.0, index=true),
        "edits": JsonField(default={})
    })
    r3 = await db.auto_migrate([PhotoV3])
    print("V3 rebuild statements:", r3["applied"].length())

    # V4: Remove 'edits' while adding 'notes' -> safe mode adds 'notes' and skips drop!
    PhotoV4 = define_model("photos", {
        "id": TextField(primary_key=true),
        "path": TextField(unique=true),
        "status": IntField(default=0, index=true),
        "rating": FloatField(default=0.0, index=true),
        "notes": TextField(default="", index=true)
    })
    r4_safe = await db.auto_migrate([PhotoV4], allow_destructive=false)
    print("V4 safe applied:", r4_safe["applied"].length(), "| skipped:", r4_safe["skipped"].length())

    # Opt-in destructive rebuild drops 'edits' cleanly
    r4_drop = await db.auto_migrate([PhotoV4], allow_destructive=true)
    print("V4 destructive applied:", r4_drop["applied"].length())

    print("History count:", (await db.migration_history()).length())
finally:
    await db.close()
```

---

## 7. Production Best Practices

1. **Rename columns via Expand → Backfill → Contract**: Add the new column, backfill with `UPDATE`, then drop the old column with `allow_destructive=true` after backing up your `.db` file.
2. **Unmanaged tables are untouched**: Custom tables, `_kiranadb_migrations`, and SQLite `FTS5` virtual tables are never modified or dropped by `auto_migrate(models)`.
3. **CI dry-run gate**: Run `await db.plan_migrations(ALL_MODELS)` against a staging database snapshot in CI and fail the build if `plan["warnings"].length() > 0` without explicit sign-off.
4. **Retiring obsolete indexes**: `migrator.krn` creates missing indexes; drop retired standalone indexes explicitly with `await db.exec('DROP INDEX IF EXISTS "idx_old";')` when no table rebuild occurs.

---

## Next Steps

- [BlobCache & Performance Tuning](blob-cache-and-performance.md)
- [Architecture & Concurrency](architecture.md)
