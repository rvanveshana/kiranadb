# Auto-Migrations Internals

KiranaDB ships a built-in, pure-async **declarative schema migration engine** (`lib/kiranadb/migrator.krn`). Instead of forcing you to generate, commit, and reconcile dozens of numbered migration scripts (`0001_initial.sql`, `0002_add_rating.sql`, ...), you declare the **desired state** of your models with `define_model(...)` and call `await db.auto_migrate(models)`. KiranaDB introspects the live SQLite schema, computes the minimal safe diff, executes DDL or atomic table rebuilds inside a transaction, blocks accidental column drops by default, and records a full SQL audit trail in `_kiranadb_migrations`.

---

## 1. Declarative Schema Diffing vs. Manual Migration Files

| Dimension | KiranaDB Declarative Auto-Migrations | File-Based Migrators (Alembic / Django `makemigrations`) |
| :--- | :--- | :--- |
| **Source of truth** | Live SQLite catalog (`sqlite_master`, `PRAGMA table_info`, `PRAGMA index_list`) vs. `ModelSpec` list | Chain of versioned migration scripts on disk |
| **Merge conflicts across branches** | **Zero** — two feature branches adding different columns merge cleanly without migration-number collisions | Frequent linear DAG / head conflicts |
| **Desktop / AOT single-binary shipping** | **Zero external files to bundle** — schemas live inside your compiled KiranaLang executable | Must package migration directories alongside executable |
| **User upgrades across skipped versions** | Seamlessly upgrades a v1.0 user's `.db` directly to v2.4 in one diff pass | Must replay every intermediate script sequentially |
| **Idempotency** | Re-running `auto_migrate(models)` when up-to-date executes **0 statements** | Requires tracking migration graph state |
| **Destructive protection** | Built-in `allow_destructive=false` guard blocks column drops until explicitly opted in | Requires manual PR review of generated `DROP COLUMN` |

---

## 2. How Introspection & Diffing Actually Work (`migrator.krn`)

When you invoke `await db.plan_migrations(models)` or `await db.auto_migrate(models, ...)`, the migrator executes a deterministic four-stage pipeline:

```mermaid
flowchart TD
    Start["plan_migrations / auto_migrate(models)"] --> EnsureHist["Ensure _kiranadb_migrations table exists"]
    EnsureHist --> IntroTables["Query sqlite_master for existing user tables"]
    IntroTables --> Loop{"For each ModelSpec"}
    Loop -->|"Table missing"| CreateTbl["Emit create_table + create_index ops"]
    Loop -->|"Table exists"| IntroCols["PRAGMA table_info + PRAGMA index_list"]
    IntroCols --> CheckDrop{"Any live columns missing from ModelSpec?"}
    CheckDrop -->|"Yes"| DropOp["Emit destructive drop_columns op + warning + rebuild_ops"]
    CheckDrop -->|"No"| CheckRebuild{"Type/PK changed OR new PK/UNIQUE/NOT NULL w/o default?"}
    CheckRebuild -->|"Yes"| RebuildOps["Emit 6-step non-destructive table rebuild ops"]
    CheckRebuild -->|"No"| Additive["Emit ALTER TABLE ADD COLUMN + missing CREATE INDEX ops"]
```

### Stage 1: Exact SQLite Introspection Queries

KiranaDB inspects the live SQLite database using three exact queries:

1. **Discover all user tables** (ignoring SQLite internal `sqlite_sequence`, `sqlite_stat1`, etc.):
   ```sql
   SELECT name FROM sqlite_master
   WHERE type = 'table' AND name NOT LIKE 'sqlite_%';
   ```
2. **Inspect every column on an existing table**:
   ```sql
   PRAGMA table_info("<table>");
   ```
   For each column row returned by SQLite, `migrator.krn` records:
   ```kirana
   {
       "type": str(r["type"]).upper(),   # e.g. "INTEGER", "REAL", "TEXT", "BLOB"
       "notnull": r["notnull"] != 0,      # bool
       "pk": r["pk"] != 0,                # bool
       "dflt": r["dflt_value"]            # raw default SQL expression or none
   }
   ```
3. **Inspect existing indexes on the table**:
   ```sql
   PRAGMA index_list("<table>");
   ```
   Collects every existing index name (including SQLite auto-indexes and `idx_<table>_*` indexes) into a lookup dictionary.

### Stage 2: Exact Classification Rules (Fast Additive vs. Rebuild vs. Destructive)

For each model whose table already exists, `migrator.krn` compares `live_cols` against `spec.field_names`:

| Detected Schema Change | Classification | SQL Strategy | Requires `allow_destructive=true`? |
| :--- | :--- | :--- | :---: |
| New table not in `sqlite_master` | Additive | `CREATE TABLE IF NOT EXISTS ...` + `CREATE INDEX IF NOT EXISTS ...` | No |
| New column that is `nullable=true` OR has a `default`, and is NOT `primary_key` and NOT `unique` | Fast Additive | `ALTER TABLE "<table>" ADD COLUMN ...;` | No |
| New single-column or composite index not in `PRAGMA index_list` | Fast Additive | `CREATE [UNIQUE ]INDEX IF NOT EXISTS ...;` | No |
| Existing column changed SQLite affinity type (`lc["type"] != f.sql_type()`, e.g., `INTEGER` → `REAL`) | Non-Destructive Rebuild | Atomic `__kdb_tmp_<table>` rebuild copying all shared columns | No |
| Existing column changed `primary_key` flag (`lc["pk"] != f.primary_key`) | Non-Destructive Rebuild | Atomic `__kdb_tmp_<table>` rebuild | No |
| New column with `primary_key=true`, `unique=true`, or `(not nullable and not has_default)` | Non-Destructive Rebuild | Atomic `__kdb_tmp_<table>` rebuild (SQLite `ALTER TABLE ADD COLUMN` forbids these directly) | No |
| Live column removed from `ModelSpec` (`dropped_cols.length() > 0`) | **Destructive** | `drop_columns` op containing warning + `rebuild_ops` (skipped by default!) | **Yes** |

---

## 3. Atomic Table Rebuild Internals (`__kdb_tmp_<table>`)

SQLite's `ALTER TABLE` cannot change column data types, alter primary keys, or add `UNIQUE` / bare `NOT NULL` columns in place. Whenever KiranaDB determines a rebuild is needed (`_build_rebuild_ops`), it constructs SQLite's officially recommended **12-step shadow-table rebuild pattern** inside a single transaction:

```mermaid
sequenceDiagram
    participant M as AutoMigrator
    participant DB as SQLite Writer

    M->>DB: PRAGMA foreign_keys=OFF;
    M->>DB: BEGIN IMMEDIATE;
    M->>DB: DROP TABLE IF EXISTS "__kdb_tmp_photos";
    M->>DB: CREATE TABLE IF NOT EXISTS "__kdb_tmp_photos" (...new schema...);
    M->>DB: INSERT INTO "__kdb_tmp_photos" (shared_cols) SELECT shared_cols FROM "photos";
    M->>DB: DROP TABLE "photos";
    M->>DB: ALTER TABLE "__kdb_tmp_photos" RENAME TO "photos";
    M->>DB: CREATE INDEX IF NOT EXISTS ... (all model indexes);
    M->>DB: INSERT INTO "_kiranadb_migrations" (name, sql, applied_at) VALUES (?, ?, ?);
    alt Success
        M->>DB: COMMIT;
        M->>DB: PRAGMA foreign_keys=ON;
    else Any SQL Error
        M->>DB: ROLLBACK;
        M->>DB: PRAGMA foreign_keys=ON;
    end
```

### Why `PRAGMA foreign_keys=OFF` Is Toggled Around the Transaction

In SQLite, `PRAGMA foreign_keys` cannot be modified inside an active transaction, and dropping `"photos"` while child tables hold `REFERENCES "photos"("id")` would fail (or fire `ON DELETE CASCADE`!) if foreign keys stayed enabled during the swap. Therefore `_apply_migrations_sync`:
1. Executes `PRAGMA foreign_keys=OFF;` **before** `BEGIN IMMEDIATE;`.
2. Executes all DDL and rebuilds atomically inside `BEGIN IMMEDIATE; ... COMMIT;`.
3. Immediately restores `PRAGMA foreign_keys=ON;` in **both** the success path and the `except` rollback path.

If *any* statement fails mid-migration (for example, a `UNIQUE` violation when adding a new `unique=true` column to existing duplicate data), the entire transaction rolls back cleanly and the original table remains 100% untouched.

---

## 4. The `_kiranadb_migrations` Audit Table

Before planning or applying migrations, KiranaDB ensures its internal audit table exists with this exact DDL:

```sql
CREATE TABLE IF NOT EXISTS "_kiranadb_migrations" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "name" TEXT UNIQUE NOT NULL,
    "sql" TEXT NOT NULL,
    "applied_at" INTEGER NOT NULL
);
```

### Column Specification

| Column | SQLite Type | Constraints | Exact Value Stored by KiranaDB |
| :--- | :--- | :--- | :--- |
| `id` | `INTEGER` | `PRIMARY KEY AUTOINCREMENT` | Strictly increasing migration sequence number (`1, 2, 3, ...`) |
| `name` | `TEXT` | `UNIQUE NOT NULL` | Deterministic run identifier: `"auto_" + str(ts) + "_" + str(applied_sql.length())` (e.g., `"auto_1735629029145_4"`) |
| `sql` | `TEXT` | `NOT NULL` | Every executed DDL statement from that migration run, joined by `"\n"` |
| `applied_at` | `INTEGER` | `NOT NULL` | Unix-millisecond timestamp (`kirana.time.now_ms()`) when the migration committed |

> [!NOTE]
> A row is inserted into `_kiranadb_migrations` **only** when `applied_sql.length() > 0` (and `dry_run` is `false`). Idempotent no-op runs and dry runs never pollute the migration history table.

---

## 5. Complete Migration API Reference

### 5.1 `await db.plan_migrations(models)`

Computes the schema diff without mutating the database.

**Returns:** `dict`
```kirana
{
    "operations": [
        {
            "kind": "create_table" | "create_index" | "add_column" | "rebuild_table" | "rebuild_copy" | "rebuild_swap" | "drop_columns",
            "table": "photos",
            "destructive": false,      # true only for "drop_columns"
            "sql": "ALTER TABLE ...",
            # Present only when kind == "drop_columns":
            "columns": ["old_col"],
            "rebuild_ops": [ ... ]
        }
    ],
    "warnings": [
        "Column 'photos.old_col' removed from model (requires allow_destructive=true)"
    ]
}
```

### 5.2 `await db.auto_migrate(models, allow_destructive=false, dry_run=false)`

Computes and optionally applies schema migrations inside a single transaction.

| Parameter | Type | Default | Behavior |
| :--- | :--- | :--- | :--- |
| `models` | `list[ModelSpec]` | *(required)* | List of models to sync. List parent tables before child tables with `ForeignKey` references. |
| `allow_destructive` | `bool` | `false` | When `false`, any `drop_columns` operation is skipped (recorded in `skipped` and `warnings`) while safe additive ops still apply. Set `true` to execute destructive column-dropping rebuilds. |
| `dry_run` | `bool` | `false` | Computes and returns the full `plan` and `warnings` with `applied: []` and `skipped: []`, without opening a transaction or modifying the database. |

**Returns:** `dict`
```kirana
{
    "applied": list[str],   # Exact SQL strings executed in this run
    "skipped": list[str],   # SQL comment descriptions of destructive ops blocked by allow_destructive=false
    "warnings": list[str],  # Human-readable warnings for every removed column
    "plan": list[dict]      # Full planned operations list (identical to plan_migrations()["operations"])
}
```

### 5.3 `await db.migration_history()`

Returns every audit record from `_kiranadb_migrations` ordered by `id ASC`.

**Returns:** `list[dict]` where each item has keys `"id"`, `"name"`, `"sql"`, and `"applied_at"`.

---

## 6. Complete Schema Evolution Walkthrough (V1 → V4)

This copy-pasteable KiranaLang script demonstrates every real migration path end-to-end: initial creation, idempotency, additive column + index, type-change rebuild, destructive guard blocking, opt-in column drop, and history auditing.

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, IntField, FloatField, TextField, JsonField

db = await open_db(":memory:", readers=1)

# --- V1: Initial schema ---
PhotoV1 = define_model("photos", {
    "id": TextField(primary_key=true),
    "path": TextField(unique=true),
    "status": IntField(default=0)
})

r1 = await db.auto_migrate([PhotoV1])
print("V1 applied:", r1["applied"].length()) # 1 (CREATE TABLE)
await db.objects(PhotoV1).create({"id": "p1", "path": "a.jpg", "status": 1})

# Repeat run is strictly idempotent
r1_again = await db.auto_migrate([PhotoV1])
print("V1 repeat applied:", r1_again["applied"].length()) # 0

# --- V2: Fast additive migration (new columns + indexes) ---
PhotoV2 = define_model("photos", {
    "id": TextField(primary_key=true),
    "path": TextField(unique=true),
    "status": IntField(default=0, index=true),
    "rating": IntField(default=0, index=true),
    "edits": JsonField(default={})
})

# Dry-run preview first
preview = await db.auto_migrate([PhotoV2], allow_destructive=false, dry_run=true)
print("V2 dry_run planned ops:", preview["plan"].length(), "| applied:", preview["applied"].length())

r2 = await db.auto_migrate([PhotoV2])
print("V2 applied:", r2["applied"].length()) # 4 (2 ADD COLUMN + 2 CREATE INDEX)

# Existing row preserved with new defaults!
rec2 = await db.objects(PhotoV2).by_pk("p1")
print("V2 row preserved -> rating:", rec2.get("rating"), "edits:", rec2.get("edits"))

# --- V3: Column type change (rating IntField -> FloatField) triggers atomic rebuild ---
PhotoV3 = define_model("photos", {
    "id": TextField(primary_key=true),
    "path": TextField(unique=true),
    "status": IntField(default=0, index=true),
    "rating": FloatField(default=0.0, index=true),
    "edits": JsonField(default={})
})

r3 = await db.auto_migrate([PhotoV3])
print("V3 rebuild statements executed:", r3["applied"].length()) # 7 (DROP tmp, CREATE tmp, INSERT SELECT, DROP old, RENAME, 2 INDEXES)
rec3 = await db.objects(PhotoV3).by_pk("p1")
print("V3 data preserved -> path:", rec3.get("path"))

# --- V4: Removing 'edits' is blocked by default ---
PhotoV4 = define_model("photos", {
    "id": TextField(primary_key=true),
    "path": TextField(unique=true),
    "status": IntField(default=0, index=true),
    "rating": FloatField(default=0.0, index=true)
})

r4_safe = await db.auto_migrate([PhotoV4], allow_destructive=false)
print("V4 safe -> applied:", r4_safe["applied"].length(), "skipped:", r4_safe["skipped"].length())
print("V4 warning:", r4_safe["warnings"][0])

# Opt-in destructive rebuild drops 'edits' while keeping all remaining columns & data
r4_drop = await db.auto_migrate([PhotoV4], allow_destructive=true)
print("V4 destructive applied:", r4_drop["applied"].length())

# --- Audit trail ---
history = await db.migration_history()
print("Total recorded migrations:", history.length()) # 4
for entry in history:
    print(" #", entry["id"], entry["name"], "at", entry["applied_at"])

await db.close()
```

---

## 7. Production Edge Cases & CI Workflow

### Edge Case 1: Renaming a Column Safely (Expand → Backfill → Contract)

Because declarative diffing compares column names, renaming `"path"` to `"file_path"` in one step looks like **dropping `"path"`** and **adding `"file_path"`**—which would lose the data in `"path"` if you ran `allow_destructive=true` immediately!

Always perform renames in three safe steps:

1. **Expand**: Add `"file_path": TextField(default="", index=true)` alongside `"path"` and run `await db.auto_migrate([Photo])`.
2. **Backfill**: Copy existing values inside an atomic SQL update:
   ```kirana
   await db.execute('UPDATE "photos" SET "file_path" = "path" WHERE "file_path" = "";', none)
   ```
3. **Contract**: Remove `"path"` from `Photo`, verify via `dry_run=true`, checkpoint/backup the `.db` file, and run `await db.auto_migrate([Photo], allow_destructive=true)`.

### Edge Case 2: Unmanaged Tables & FTS5 Virtual Tables

`migrator.krn` only diffs tables corresponding to the `ModelSpec` list passed to `auto_migrate(models)`. Any extra tables in the database—such as `_kiranadb_migrations`, SQLite `fts5` virtual tables (`photos_fts`), or custom lookup tables—are **never touched or dropped**.

### Edge Case 3: Dropping Obsolete Indexes

`migrator.krn` adds missing indexes declared on a `ModelSpec`, but it does not automatically issue `DROP INDEX` when you remove `index=true` or remove an entry from `composite_indexes` (unless a table rebuild occurs). Drop retired indexes explicitly with:

```kirana
await db.exec('DROP INDEX IF EXISTS "idx_photos_old_column";')
```

### Edge Case 4: Changing `nullable` or `default` Alone on an Existing Column

`migrator.krn` triggers a table rebuild on existing columns when `lc["type"] != f.sql_type()` or `lc["pk"] != f.primary_key`. Changing *only* `default` or `nullable` on an already-created column updates ORM insert defaults (`ModelSpec.prepare_insert`) immediately without rewriting the existing SQLite table. If you also want SQLite's table-level `NOT NULL` constraint tightened on an existing column, backfill any `NULL` rows first and run a manual rebuild inside `db.atomic(fn)`.

### Recommended Production CI / Release Gate Script

Run a dry-run migration check against a copy of your staging/production database in CI before shipping a release:

```kirana
# kirana: language=en
from kiranadb import open_db
# from app.models import ALL_MODELS

def verify_release_migrations(db_path: str, models: list):
    db = await open_db(db_path, readers=1)
    try:
        plan = await db.plan_migrations(models)
        ops = plan["operations"]
        warnings = plan["warnings"]

        print("Planned migration operations:", ops.length())
        for op in ops:
            tag = "[DESTRUCTIVE]" if op["destructive"] else "[SAFE]"
            print(" ", tag, op["kind"], "on", op["table"], "->", op["sql"])

        if warnings.length() > 0:
            print("WARNINGS DETECTED:")
            for w in warnings:
                print("  !", w)
            raise "CI gate failed: destructive schema change requires explicit release sign-off."
    finally:
        await db.close()
```

---

## Next Steps

- [BlobCache & Performance Tuning](blob-cache-and-performance.md) — High-speed binary caching, LRU eviction, WAL concurrency tuning, bulk write batching, and query plan verification.
- [Architecture & Concurrency](architecture.md) — Deep dive into KiranaDB's layered design and native C-ABI.
