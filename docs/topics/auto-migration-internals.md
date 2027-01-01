# Auto-Migration Internals

How migrator.krn introspects live SQLite metadata via PRAGMA table_info and PRAGMA index_list, classifies schema diffs, and runs atomic shadow-table rebuilds.

KiranaDB does not rely on hand-authored sequential SQL scripts (`0001_init.sql`, `0002_alter.sql`). Instead, `lib/kiranadb/migrator.krn` treats your live SQLite database and your `ModelSpec` list as the two states to reconcile. This eliminates branch merge conflicts, lets single-binary AOT apps ship with zero external migration directories, and upgrades users across skipped versions in one pass.

## Introspection Pipeline

Every call to `plan_migrations(db, models)` or `auto_migrate(db, models, ...)` runs `_compute_plan_sync`:

```mermaid
flowchart TD
    Start["plan_migrations / auto_migrate"] --> Hist["Ensure _kiranadb_migrations table"]
    Hist --> Tables["SELECT name FROM sqlite_master WHERE type='table'"]
    Tables --> Loop{"Next ModelSpec"}
    Loop -->|"Table missing"| Create["create_table + create_index ops"]
    Loop -->|"Table exists"| Pragma["PRAGMA table_info + PRAGMA index_list"]
    Pragma --> Dropped{"Live columns absent from ModelSpec?"}
    Dropped -->|"Yes"| DropOp["drop_columns op (destructive=true, rebuild_ops + fallback_ops)"]
    Dropped -->|"No"| Diff{"Type / PK / NOT NULL / DEFAULT changed OR unsafe new col?"}
    Diff -->|"Yes"| Rebuild["__kdb_tmp_<table> shadow-table rebuild ops"]
    Diff -->|"No"| Additive["ALTER TABLE ADD COLUMN + CREATE INDEX ops"]
```

Specifically, `migrator.krn` reads three catalog sources:

1. `SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';` to discover existing user tables.
2. `PRAGMA table_info("<table>");` to inspect each live column's `type` (uppercased), `notnull` (`!= 0`), `pk` (`!= 0`), and `dflt_value`.
3. `PRAGMA index_list("<table>");` to collect all existing index names on the table.

Tables not present in the `models` list—such as `_kiranadb_migrations`, custom SQL tables, or FTS5 virtual tables—are ignored completely.

## Diff Classification Rules

When a table already exists, `_compute_plan_sync` checks every live column and every declared `Field`:

| Detected Difference | Trigger Condition in `migrator.krn` | Planned Operation | Requires `allow_destructive=true`? |
| :--- | :--- | :--- | :---: |
| Missing table | `!tables.contains(spec.table)` | `create_table` + `create_index` for all `index_specs()` | No |
| Safe new column | Column absent in `live_cols`, `!f.primary_key`, `!f.unique`, and `(f.nullable or f.has_default)` | `add_column` (`ALTER TABLE "t" ADD COLUMN ...;`) | No |
| Missing secondary or composite index | Index name from `spec.index_specs()` absent in `live_idxs` | `create_index` (`CREATE [UNIQUE ]INDEX IF NOT EXISTS ...;`) | No |
| Storage affinity change | `lc["type"] != f.sql_type()` | Atomic shadow-table rebuild | No |
| Primary key change | `lc["pk"] != f.primary_key` | Atomic shadow-table rebuild | No |
| Nullability toggle (non-PK) | `lc["notnull"] != (not f.nullable)` | Atomic shadow-table rebuild | No |
| Default literal change (non-PK) | `_norm_default(lc["dflt"]) != _norm_default(f.default_sql())` | Atomic shadow-table rebuild | No |
| Constrained new column | Missing column with `primary_key=true`, `unique=true`, or `NOT NULL` without a default | Atomic shadow-table rebuild | No |
| Removed column | Live column `lname` where `!spec.has_field(lname)` | `drop_columns` (`destructive: true`) with both `rebuild_ops` and `fallback_ops` | **Yes** |

### Default Normalization (`_norm_default`)

SQLite's `PRAGMA table_info` returns `none` when a column has no `DEFAULT` clause and `"NULL"` when explicitly declared `DEFAULT NULL`. `_norm_default` trims strings and maps both `none` and `"NULL"` (case-insensitive) to `""`, avoiding spurious rebuilds on nullable columns while still catching real default changes such as `"untitled"` -> `"v2-default"`.

### Safe Additive Fallbacks (`fallback_ops`)

When a model simultaneously removes an old column and adds a new nullable/defaulted column or index, `migrator.krn` attaches `_build_additive_ops(spec, live_cols, live_idxs)` as `fallback_ops` on the `drop_columns` operation. If `auto_migrate` runs with `allow_destructive=false`:

- The destructive `drop_columns` rebuild is added to `skipped` and reported in `warnings`.
- Every operation in `fallback_ops` still executes inside the transaction and is recorded in `applied`.

This ensures additive features continue rolling out safely even while a destructive column removal waits for explicit approval.

## Atomic Shadow-Table Rebuild (`__kdb_tmp_<table>`)

SQLite cannot modify column types, `NOT NULL` constraints, or defaults in place with `ALTER TABLE`. For rebuilds, `_build_rebuild_ops` emits SQLite's documented 12-step shadow-table pattern inside a single `TxHandle` transaction:

1. Outside the transaction, `_apply_migrations_sync` runs `PRAGMA foreign_keys=OFF;` so dropping the original table does not fire `ON DELETE CASCADE` on child tables.
2. Opens a writer-exclusive transaction via `drv.begin_tx_sync()` (`BEGIN IMMEDIATE;`).
3. Runs the rebuild sequence:
   - `DROP TABLE IF EXISTS "__kdb_tmp_<table>";`
   - `CREATE TABLE IF NOT EXISTS "__kdb_tmp_<table>" (...);`
   - `INSERT INTO "__kdb_tmp_<table>" (<shared_cols>) SELECT <shared_cols> FROM "<table>";` (when at least one column is shared)
   - `DROP TABLE "<table>";`
   - `ALTER TABLE "__kdb_tmp_<table>" RENAME TO "<table>";`
   - `CREATE [UNIQUE ]INDEX IF NOT EXISTS ...;` for every index in `spec.index_specs()`.
4. Commits the transaction and restores `PRAGMA foreign_keys=ON;` in both the normal path and the `except` rollback path.

If any statement fails (for example, tightening a column to `NOT NULL` when existing rows contain `NULL`), `tx.abort_tx_sync()` rolls back the entire transaction and restores `PRAGMA foreign_keys=ON;`, leaving the original table untouched.

## The `_kiranadb_migrations` Audit Log

```sql
CREATE TABLE IF NOT EXISTS "_kiranadb_migrations" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "name" TEXT UNIQUE NOT NULL,
    "sql" TEXT NOT NULL,
    "applied_at" INTEGER NOT NULL
);
```

Whenever `applied_sql.length() > 0` and `dry_run` is `false`, `migrator.krn` records one row inside the same transaction:

- `seq` is queried atomically via `SELECT COALESCE(MAX("id"), 0) + 1 AS next_id FROM "_kiranadb_migrations";`.
- `name` is formatted as `"auto_" + str(ts) + "_" + str(seq) + "_" + str(applied_sql.length())`. Including `seq` guarantees unique names even when two migrations run within the same millisecond.
- `sql` stores all executed DDL statements joined with `"\n"`.
- `applied_at` stores `kirana.time.now_ms()`.

When a database is already in sync (`ops.length() == 0`) or `dry_run=true`, no transaction is opened and no history row is written.

## Related Pages

- [How to Evolve Schemas Safely](../how-to/evolve-schemas-safely.md)
- [Models and Fields Reference](../reference/models-and-fields.md)
- [Architecture and the Embedded SQLite 3.55.0 Engine](architecture-and-sqlite-engine.md)
