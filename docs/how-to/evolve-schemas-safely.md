# How to Evolve Schemas Safely

Plan schema diffs with plan_migrations, run additive migrations, handle shadow-table rebuilds, guard destructive column drops, and back up production databases.

KiranaDB's declarative auto-migrator (`lib/kiranadb/migrator.krn`) upgrades live SQLite databases directly from your `ModelSpec` definitions. This guide shows how to evolve production schemas without losing user data or triggering unexpected rebuilds.

## Always Order Parent Models Before Child Models

Because writer connections run with `PRAGMA foreign_keys=ON;`, list parent tables before tables that reference them via `ForeignKey`:

```kirana
report = await db.auto_migrate([Project, Album, Photo])
```

## Preview Changes Before Applying (`plan_migrations` / `dry_run`)

Before running migrations in production—or inside a CI check against a staging snapshot—inspect the planned DDL and warnings without mutating any user table:

```kirana
plan = await db.plan_migrations([Album, PhotoV2])
print("Planned operations:", plan["operations"].length())
for op in plan["operations"]:
    print(" ", op["kind"], "| table:", op["table"], "| destructive:", op["destructive"])
    print("   SQL:", op["sql"])

if plan["warnings"].length() > 0:
    for w in plan["warnings"]:
        print("WARNING:", w)
```

You can also pass `dry_run=true` directly to `auto_migrate`:

```kirana
preview = await db.auto_migrate([Album, PhotoV2], allow_destructive=false, dry_run=true)
# preview["applied"] is always [] on dry_run; preview["plan"] holds the planned ops
```

## Add Columns and Indexes Without Rebuilding the Table

Fast, non-rebuilding `ALTER TABLE ... ADD COLUMN` is chosen automatically whenever a new field satisfies all three conditions:

1. `primary_key=false`
2. `unique=false`
3. Either `nullable=true` or a default value is specified (`has_default=true`).

```kirana
# V2 adds two fast additive columns and a new composite index — zero table rebuild!
PhotoV2 = define_model(
    "photos",
    {
        "id": TextField(primary_key=true),
        "path": TextField(unique=true),
        "status": IntField(default=0, index=true),
        "rating": IntField(default=0, index=true),    # additive (has default)
        "notes": TextField(nullable=true),            # additive (nullable)
        "edits": JsonField(default={})                # additive (has default '{}')
    },
    composite_indexes=[["status", "rating"]]          # additive CREATE INDEX
)

r2 = await db.auto_migrate([PhotoV2])
print("Applied:", r2["applied"])
```

All pre-existing rows automatically receive the new column defaults (`rating = 0`, `notes = none`, `edits = {}`).

## Understand When a Shadow-Table Rebuild Occurs

KiranaDB automatically runs an atomic `__kdb_tmp_<table>` shadow-table rebuild inside a transaction whenever a change cannot be expressed by `ALTER TABLE ADD COLUMN`:

- Changing a column's SQLite type (for example `IntField` -> `FloatField`).
- Changing `primary_key` on an existing column.
- Toggling `nullable` (`NOT NULL`) on an existing non-PK column.
- Changing the `default` literal on an existing non-PK column.
- Adding a new column with `unique=true`, `primary_key=true`, or `NOT NULL` without a default.

During a rebuild, `migrator.krn` temporarily disables `PRAGMA foreign_keys=OFF;`, opens a `TxHandle` transaction, copies all shared columns into `"__kdb_tmp_<table>"`, swaps the tables, recreates every index from `spec.index_specs()`, records the migration in `_kiranadb_migrations`, commits, and restores `PRAGMA foreign_keys=ON;` (including on rollback).

> [!WARNING]
> Changing a nullable column to `nullable=false` when existing rows contain `NULL` will fail the `INSERT INTO "__kdb_tmp_<table>" SELECT ...` copy step and roll back cleanly. Backfill existing `NULL` rows with `await db.objects(Model).filter("col", "isnull", true).update({"col": default_val})` before running the schema migration.

## Rename or Drop Columns Using Expand -> Backfill -> Contract

`migrator.krn` diffs by column name, so renaming a field in place looks like dropping the old column and adding a new one. Use a safe three-step rollout instead:

### Step 1: Expand (Safe Additive Release)

Add the new column alongside the old column and migrate with `allow_destructive=false`:

```kirana
PhotoExpand = define_model("photos", {
    "id": TextField(primary_key=true),
    "path": TextField(unique=true),
    "file_path": TextField(nullable=true, index=true) # new column
})
await db.auto_migrate([PhotoExpand], allow_destructive=false)
```

### Step 2: Backfill

Copy existing values inside a transaction and verify no nulls remain:

```kirana
await db.execute('UPDATE "photos" SET "file_path" = "path" WHERE "file_path" IS NULL;')
```

### Step 3: Backup and Contract

Checkpoint the WAL file, copy the `.db` file to a backup location, then remove the old field from the model and run with `allow_destructive=true`:

```kirana
# 1. Flush WAL frames into the main .db file before copying a backup
rc = await db.checkpoint()
if rc != 0:
    raise "Checkpoint failed before destructive migration"

# 2. Copy "studio.db" -> "studio.db.bak" using your host/file backup step

# 3. Apply destructive column removal
PhotoFinal = define_model("photos", {
    "id": TextField(primary_key=true),
    "file_path": TextField(unique=true, index=true)
})
res = await db.auto_migrate([PhotoFinal], allow_destructive=true)
print("Contract statements:", res["applied"].length())
```

### Safe Additive Fallbacks When a Drop Is Blocked

If a model removes an old column *and* adds a new nullable/defaulted column or index in the same release, running `await db.auto_migrate(models, allow_destructive=false)` does **not** stall the additive changes:

- `res["skipped"]` records the blocked `-- destructive rebuild ...` entry and `res["warnings"]` lists each removed column.
- `res["applied"]` still applies every safe `ALTER TABLE ADD COLUMN` and `CREATE INDEX` operation via `fallback_ops`.

## Drop Retired Standalone Indexes Manually

`migrator.krn` adds missing indexes listed in `ModelSpec.index_specs()`, and recreates only current indexes during a table rebuild, but it does not automatically drop removed standalone indexes when no table rebuild occurs. To remove an obsolete index explicitly:

```kirana
await db.exec('DROP INDEX IF EXISTS "idx_photos_old_col";')
```

## Inspect Migration Audit History

Query `_kiranadb_migrations` at any time to verify what ran and when:

```kirana
for entry in await db.migration_history():
    print(entry["id"], entry["name"], "applied_at=", entry["applied_at"])
    print(entry["sql"])
```

## Related Pages

- [Auto-Migration Internals](../topics/auto-migration-internals.md)
- [Models and Fields Reference](../reference/models-and-fields.md)
- [How to Handle Errors and Transactions](handle-errors-and-transactions.md)
