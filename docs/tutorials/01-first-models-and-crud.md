# Tutorial 1: First Models and CRUD Operations

Connect KiranaLang to a WAL-mode SQLite database, declare typed models, run declarative auto-migrations, and perform create, read, update, and delete workflows.

In this hands-on walkthrough you will build a runnable photo catalog script (`catalog_demo.krn`) backed by KiranaDB's bundled SQLite 3.55.0 engine. By the end, you will have opened a WAL-mode connection pool, generated tables and indexes automatically, created single and batched rows, queried records with `QuerySet`, mutated a `Record` in place, and shut down the pool cleanly.

## Prerequisites

1. A working KiranaLang installation (`kirana` CLI in your `PATH`) and a compiled KiranaDB native library (`kiranadb.dll`, `libkiranadb.so`, or `libkiranadb.dylib`).
2. KiranaDB's `lib/` directory available on `KIRANA_LIB_DIRS` or declared in your project's `kirana.json`.

If you are working inside a checkout of the `kiranadb` repository, build the native core once:

```powershell
zig build -Doptimize=ReleaseSafe
```

KiranaDB's loader (`kiranadb.loader.load_native`) automatically locates the shared library via `kirana.ffi.open("kiranadb")` across your executable directory, `./zig-out/bin`, `./zig-out/lib`, `./dist/lib`, and `KIRANA_LIB_DIRS`. You can also point directly to a binary with the `KIRANADB_LIB` environment variable or the `lib_path` argument to `open_db`.

## Step 1: Declare Your First Model

KiranaDB schemas are plain data created with `define_model(table, fields, composite_indexes=none)`. Because there are no runtime metaclasses or reflection hooks, the exact same model definition runs on both the KiranaLang VM and compiled Native AOT executables.

Create `catalog_demo.krn` and define an `Asset` model:

```kirana
# kirana: language=en
from kiranadb import (
    open_db, define_model,
    IntField, FloatField, TextField, BoolField, JsonField, DateTimeField
)

Asset = define_model(
    "assets",
    {
        "id": IntField(primary_key=true),
        "filename": TextField(unique=true, index=true),
        "rating": IntField(default=0, index=true),
        "sharpness": FloatField(default=0.0),
        "starred": BoolField(default=false, index=true),
        "edits": JsonField(default={}),
        "captured_at": DateTimeField(default=0, index=true)
    },
    composite_indexes=[
        ["starred", "captured_at"]
    ]
)
```

A few details worth noting before running any SQL:

- `"id"` uses `IntField(primary_key=true)` without `auto_increment=true`. In SQLite, every `INTEGER PRIMARY KEY` assigns a unique 64-bit rowid automatically when omitted on insert, avoiding the extra `sqlite_sequence` bookkeeping table unless you strictly require monotonic non-reused IDs after deletions.
- `"filename"` is marked `unique=true`; KiranaDB skips generating a redundant secondary index because SQLite already maintains a unique B-tree index for it.
- `"edits"` uses `JsonField(default={})`, which serializes Kirana `dict` and `list` values to JSON text on write and parses them back automatically on read.

## Step 2: Open the Database and Run `auto_migrate`

Add the connection setup and schema migration block to `catalog_demo.krn`:

```kirana
db = await open_db("catalog_demo.db", readers=4)
try:
    print("KiranaDB version:", db.version())

    report = await db.auto_migrate([Asset])
    print("Applied DDL statements:", report["applied"].length())
    for stmt in report["applied"]:
        print("  DDL:", stmt)
finally:
    await db.close()
```

Run it:

```powershell
kirana run catalog_demo.krn
```

Expected output on the first run:

```text
KiranaDB version: 0.1.0
Applied DDL statements: 5
  DDL: CREATE TABLE IF NOT EXISTS "assets" ("id" INTEGER PRIMARY KEY, "filename" TEXT NOT NULL UNIQUE, "rating" INTEGER NOT NULL DEFAULT 0, "sharpness" REAL NOT NULL DEFAULT 0.0, "starred" INTEGER NOT NULL DEFAULT 0, "edits" TEXT NOT NULL DEFAULT '{}', "captured_at" INTEGER NOT NULL DEFAULT 0);
  DDL: CREATE INDEX IF NOT EXISTS "idx_assets_rating" ON "assets" ("rating");
  DDL: CREATE INDEX IF NOT EXISTS "idx_assets_starred" ON "assets" ("starred");
  DDL: CREATE INDEX IF NOT EXISTS "idx_assets_captured_at" ON "assets" ("captured_at");
  DDL: CREATE INDEX IF NOT EXISTS "idx_assets_starred_captured_at" ON "assets" ("starred", "captured_at");
```

Run the exact same command a second time:

```text
KiranaDB version: 0.1.0
Applied DDL statements: 0
```

`auto_migrate` compares your `ModelSpec` against SQLite's live catalog (`sqlite_master`, `PRAGMA table_info`, and `PRAGMA index_list`), so repeated runs are idempotent no-ops when the schema already matches.

## Step 3: Insert Single and Batched Records

Expand the `try` block to insert one record with `create()` and two more in a single atomic transaction with `bulk_create()`:

```kirana
    # Single insert — omitted integer primary key is populated automatically
    first = await db.objects(Asset).create({
        "filename": "IMG_0001.CR3",
        "rating": 5,
        "sharpness": 0.94,
        "starred": true,
        "edits": {"exposure": 0.35, "lut": "Film Natural"},
        "captured_at": 1735689600000
    })
    print("Created PK:", first.pk(), "| filename:", first.get("filename"))

    # Batched insert inside a single TxHandle transaction
    inserted = await db.objects(Asset).bulk_create([
        {
            "filename": "IMG_0002.CR3",
            "rating": 4,
            "sharpness": 0.81,
            "captured_at": 1735689660000
        },
        {
            "filename": "IMG_0003.CR3",
            "rating": 2,
            "sharpness": 0.42,
            "edits": {"crop": [0, 0, 1920, 1080]},
            "captured_at": 1735689720000
        }
    ])
    print("Bulk inserted:", inserted)
```

Notice that the two rows in `bulk_create` supply different optional keys (`edits` is omitted on the first row and provided on the second). KiranaDB validates every row with `ModelSpec.prepare_insert`, builds the union of insertable columns in model order, fills missing defaults, and executes all inserts inside one transaction.

## Step 4: Query Records Concurrently

Because `open_db("catalog_demo.db", readers=4)` opens four read-only WAL connections alongside the writer, launching independent `QuerySet` calls before awaiting them lets read queries run in parallel:

```kirana
    t_total = db.objects(Asset).count()
    t_picks = (
        db.objects(Asset)
        .filter("rating", ">=", 4)
        .order_by("-sharpness")
        .all()
    )
    t_lean = (
        db.objects(Asset)
        .select(["id", "filename", "starred"])
        .order_by("id")
        .values()
    )

    total = await t_total
    picks = await t_picks
    lean = await t_lean

    print("Total assets:", total, "| Picks:", picks.length())
    for rec in picks:
        print("  pick:", rec.pk(), rec.get("filename"), "sharpness=", rec.get("sharpness"), "edits=", rec.get("edits"))
    print("Lean projection keys:", lean[0].keys())
```

Expected output:

```text
Created PK: 1 | filename: IMG_0001.CR3
Bulk inserted: 2
Total assets: 3 | Picks: 2
  pick: 1 IMG_0001.CR3 sharpness= 0.94 edits= {'exposure': 0.35, 'lut': 'Film Natural'}
  pick: 2 IMG_0002.CR3 sharpness= 0.81 edits= {}
Lean projection keys: ['id', 'filename', 'starred']
```

When `.select(["id", "filename", "starred"]).values()` runs, KiranaDB decodes only the requested columns (`starred` becomes a Kirana `bool`) without synthesizing defaults for omitted columns like `edits` or `sharpness`.

## Step 5: Update and Delete Records

You can update records either through active-record `Record` methods (`set` + `save`) or via set-based `QuerySet` updates (`update`, `bulk_update`, `delete`):

```kirana
    # Active-record load -> mutate -> save
    rec = await db.objects(Asset).by_pk(first.pk())
    rec.set("rating", 4).set("starred", false)
    await rec.save(db)

    # Filtered bulk update
    promoted = await db.objects(Asset).filter("sharpness", ">=", 0.80).update({"starred": true})
    print("Promoted rows:", promoted)

    # Filtered delete
    removed = await db.objects(Asset).filter("rating", "<", 3).delete()
    print("Deleted low-rated rows:", removed)
    print("Remaining count:", await db.objects(Asset).count())
```

Expected output:

```text
Promoted rows: 2
Deleted low-rated rows: 1
Remaining count: 2
```

When the `finally` block calls `await db.close()`, KiranaDB marks the driver closed synchronously (preventing use-after-free bugs), closes all four reader connections, runs a `SQLITE_CHECKPOINT_TRUNCATE` checkpoint on the writer so WAL pages are folded back into `catalog_demo.db`, and releases native handles.

## Where to Go Next

- Continue to [Tutorial 2: Queries, Relations, Transactions, and BlobCache](02-queries-relations-and-blobcache.md) to add `ForeignKey` relations, `db.atomic()` transactions, and an LRU thumbnail cache.
- Read [How to Manage Connections and WAL Mode](../how-to/manage-connections-and-wal.md) for `:memory:` testing and reader sizing.
- Keep [Models and Fields Reference](../reference/models-and-fields.md) handy for every field option and SQLite type mapping.
