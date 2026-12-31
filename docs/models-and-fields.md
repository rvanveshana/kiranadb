# Models & Fields Reference

KiranaDB uses a **declarative, data-driven model system** inspired by Django ORM and designed specifically for **KiranaLang's** VM and Native AOT compiler. Rather than relying on runtime metaclasses or reflection, you define each table with `define_model(table, fields, composite_indexes=none)` and typed field constructors (`IntField`, `FloatField`, `TextField`, `BoolField`, `BlobField`, `JsonField`, `DateTimeField`, `ForeignKey`).

Every `ModelSpec` drives four subsystems automatically:
1. **DDL generation** (`CREATE TABLE`, constraints, `DEFAULT` clauses, foreign keys, secondary & composite indexes).
2. **Automatic schema migrations** (`db.plan_migrations`, `db.auto_migrate`).
3. **Insert validation & value encoding** (`to_db` conversions for booleans, JSON, buffers, and defaults).
4. **Row hydration** (`from_db` decoding into typed `Record` objects).

---

## 1. Field Types Overview

All eight field factories are exported directly from `kiranadb`:

```kirana
from kiranadb import (
    define_model,
    IntField, FloatField, TextField, BoolField,
    BlobField, JsonField, DateTimeField, ForeignKey
)
```

| Field Factory | Logical `kind` | SQLite Storage Type | KiranaLang Runtime Type | `to_db` / `from_db` Conversion | Primary Key? |
| :--- | :--- | :--- | :--- | :--- | :---: |
| `IntField(...)` | `"int"` | `INTEGER` | `int` (64-bit signed) | Direct 64-bit integer bind/read | Yes (`auto_increment` supported) |
| `FloatField(...)` | `"float"` | `REAL` | `float` (64-bit IEEE-754) | Direct 64-bit double bind/read | No |
| `TextField(...)` | `"text"` | `TEXT` | `str` (UTF-8) | Direct UTF-8 text bind/read | Yes (UUIDs, slugs, paths) |
| `BoolField(...)` | `"bool"` | `INTEGER` | `bool` (`true` / `false`) | `true` → `1`, `false` → `0`; reads `val != 0` | No |
| `BlobField(...)` | `"blob"` | `BLOB` | `buffer` (`kirana.buffers`) | Zero-overhead raw byte buffer bind/read | No |
| `JsonField(...)` | `"json"` | `TEXT` | `dict` or `list` (nested) | `kirana.json.encode` / `kirana.json.decode` | No |
| `DateTimeField(...)` | `"datetime"` | `INTEGER` | `int` (Unix milliseconds) | Direct 64-bit integer timestamp | No |
| `ForeignKey(...)` | `"text"` or `"int"` | `TEXT` or `INTEGER` | `str` or `int` (or `none`) | Matches `kind`; emits `REFERENCES ... ON DELETE ...` | No |

---

## 2. Detailed Guide to Every Field Type

### 2.1 `IntField`

Stores signed 64-bit integers (`INTEGER`). Supports primary keys, SQLite `AUTOINCREMENT`, uniqueness constraints, secondary indexes, nullability, and default values.

**Signature:**
```kirana
IntField(
    primary_key: bool = false,
    auto_increment: bool = false,
    nullable: bool = false,
    unique: bool = false,
    index: bool = false,
    default = none
)
```

| Parameter | Type | Default | Behavior |
| :--- | :--- | :--- | :--- |
| `primary_key` | `bool` | `false` | Marks the column as the table's primary key (`PRIMARY KEY`). |
| `auto_increment` | `bool` | `false` | When combined with `primary_key=true`, emits `INTEGER PRIMARY KEY AUTOINCREMENT`. Omitting the PK on `create()` or `save()` automatically populates `rec.pk()` from SQLite's `last_insert_rowid`. |
| `nullable` | `bool` | `false` | Allows `NULL` (`none`) values. When `true` and `default` is `none`, sets `has_default = true` with SQL `DEFAULT NULL`. |
| `unique` | `bool` | `false` | Adds a `UNIQUE` column constraint (SQLite creates an automatic unique index). |
| `index` | `bool` | `false` | Creates a secondary B-tree index `idx_<table>_<col>` (skipped if already `primary_key` or `unique`). |
| `default` | `int \| none` | `none` | Default integer value applied on `INSERT` and emitted as SQL `DEFAULT <n>`. |

**Complete Runnable Example:**

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, IntField, TextField

Job = define_model("jobs", {
    "id": IntField(primary_key=true, auto_increment=true),
    "external_code": IntField(unique=true),
    "priority": IntField(default=5, index=true),
    "retry_count": IntField(default=0),
    "parent_job_id": IntField(nullable=true, index=true),
    "title": TextField()
})

# Generated DDL:
# CREATE TABLE IF NOT EXISTS "jobs" (
#   "id" INTEGER PRIMARY KEY AUTOINCREMENT,
#   "external_code" INTEGER NOT NULL UNIQUE,
#   "priority" INTEGER NOT NULL DEFAULT 5,
#   "retry_count" INTEGER NOT NULL DEFAULT 0,
#   "parent_job_id" INTEGER DEFAULT NULL,
#   "title" TEXT NOT NULL
# );

db = await open_db(":memory:", readers=1)
await db.auto_migrate([Job])

j1 = await db.objects(Job).create({
    "external_code": 10042,
    "title": "Render 4K proxy"
})
print("Auto-assigned ID:", j1.pk())            # 1
print("Default priority:", j1.get("priority")) # 5
print("Nullable parent:", j1.get("parent_job_id")) # none

await db.close()
```

---

### 2.2 `FloatField`

Stores 64-bit IEEE-754 floating-point numbers (`REAL`). Ideal for AI confidence scores, sharpness metrics, prices, GPS coordinates, and audio loudness measurements.

**Signature:**
```kirana
FloatField(
    nullable: bool = false,
    unique: bool = false,
    index: bool = false,
    default = none
)
```

| Parameter | Type | Default | Behavior |
| :--- | :--- | :--- | :--- |
| `nullable` | `bool` | `false` | Allows `NULL` (`none`) values. |
| `unique` | `bool` | `false` | Enforces a `UNIQUE` constraint on the column. |
| `index` | `bool` | `false` | Creates a B-tree index `idx_<table>_<col>` for fast range filters (`>=`, `<`) and `order_by("-score")`. |
| `default` | `float \| none` | `none` | Default float value emitted as SQL `DEFAULT <val>`. |

**Complete Runnable Example:**

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, TextField, FloatField

Reading = define_model("sensor_readings", {
    "id": TextField(primary_key=true),
    "temperature_c": FloatField(default=0.0, index=true),
    "humidity_pct": FloatField(nullable=true),
    "confidence": FloatField(default=1.0)
})

db = await open_db(":memory:", readers=1)
await db.auto_migrate([Reading])

await db.objects(Reading).bulk_create([
    {"id": "r1", "temperature_c": 24.75, "humidity_pct": 58.2, "confidence": 0.99},
    {"id": "r2", "temperature_c": 31.40, "humidity_pct": none, "confidence": 0.87},
    {"id": "r3", "temperature_c": 19.10, "humidity_pct": 63.0, "confidence": 0.95}
])

hot = await db.objects(Reading).filter("temperature_c", ">", 24.0).order_by("-temperature_c").all()
for r in hot:
    print(r.pk(), r.get("temperature_c"), "humidity:", r.get("humidity_pct"))

await db.close()
```

---

### 2.3 `TextField`

Stores arbitrary-length UTF-8 strings (`TEXT`). Unlike older relational ORMs that split `CharField` and `TextField`, SQLite stores all strings dynamically as `TEXT`, so KiranaDB uses a single clean `TextField` for both short identifiers (UUIDs, slugs, file paths) and long prose.

**Signature:**
```kirana
TextField(
    primary_key: bool = false,
    nullable: bool = false,
    unique: bool = false,
    index: bool = false,
    default = none
)
```

| Parameter | Type | Default | Behavior |
| :--- | :--- | :--- | :--- |
| `primary_key` | `bool` | `false` | Uses the string column as the table's `PRIMARY KEY` (e.g., UUIDv4/ULID, content hash, or canonical path). |
| `nullable` | `bool` | `false` | Allows `NULL` (`none`) values. |
| `unique` | `bool` | `false` | Enforces uniqueness across all non-null values. |
| `index` | `bool` | `false` | Creates a B-tree index `idx_<table>_<col>` (accelerates `=`, `IN`, and prefix `startswith` queries). |
| `default` | `str \| none` | `none` | Default string literal (single quotes inside defaults are automatically SQL-escaped as `''`). |

**Complete Runnable Example:**

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, TextField

Article = define_model("articles", {
    "id": TextField(primary_key=true),
    "slug": TextField(unique=true, index=true),
    "title": TextField(index=true),
    "status": TextField(default="draft"),
    "subtitle": TextField(nullable=true)
})

db = await open_db(":memory:", readers=1)
await db.auto_migrate([Article])

a = await db.objects(Article).create({
    "id": "art_01J9X",
    "slug": "kiranadb-wal-architecture",
    "title": "Inside KiranaDB's WAL Pool"
})
print("Status default:", a.get("status"))     # "draft"
print("Subtitle:", a.get("subtitle"))         # none

matches = await db.objects(Article).filter("slug", "startswith", "kiranadb-").all()
print("Matched slugs:", matches.length())     # 1

await db.close()
```

---

### 2.4 `BoolField`

Stores boolean flags compactly as SQLite `INTEGER` (`0` for `false`, `1` for `true`). Automatically encodes Kirana `bool` values on writes and decodes non-zero integers back into Kirana `bool` values on reads.

**Signature:**
```kirana
BoolField(
    nullable: bool = false,
    index: bool = false,
    default = false
)
```

| Parameter | Type | Default | Behavior |
| :--- | :--- | :--- | :--- |
| `nullable` | `bool` | `false` | Allows tri-state (`true` / `false` / `none`) booleans. |
| `index` | `bool` | `false` | Creates a secondary index `idx_<table>_<col>` for fast boolean filtering. |
| `default` | `bool` | `false` | Always emits a SQL `DEFAULT 0` or `DEFAULT 1` (`has_default` is always `true`). |

**Complete Runnable Example:**

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, TextField, BoolField

FeatureFlag = define_model("feature_flags", {
    "key": TextField(primary_key=true),
    "enabled": BoolField(default=false, index=true),
    "beta_only": BoolField(default=true)
})

db = await open_db(":memory:", readers=1)
await db.auto_migrate([FeatureFlag])

await db.objects(FeatureFlag).create({"key": "gpu_denoise", "enabled": true})
await db.objects(FeatureFlag).create({"key": "cloud_sync"})

active = await db.objects(FeatureFlag).where_eq({"enabled": true}).all()
print("Active flag:", active[0].pk(), "beta_only:", active[0].get("beta_only")) # gpu_denoise, true

await db.close()
```

---

### 2.5 `BlobField`

Stores raw binary byte sequences (`BLOB`) directly from and into **`kirana.buffers`** without base64 overhead. Ideal for small-to-medium binary payloads like compact `f32` embedding vectors, cryptographic hashes, perceptual hashes, ICC color profiles, or tiny icons.

**Signature:**
```kirana
BlobField(nullable: bool = true)
```

| Parameter | Type | Default | Behavior |
| :--- | :--- | :--- | :--- |
| `nullable` | `bool` | `true` | Defaults to `true` (emits `DEFAULT NULL` when nullable). Set `nullable=false` to require a buffer on every insert. |

> [!TIP]
> **Inline `BlobField` vs. Dedicated `BlobCache`:** Keep small binary payloads (< 32 KB, such as 512-dim embeddings or SHA-256 digests) in a `BlobField` on your model table. For large or evictable media payloads like decoded thumbnails or preview frames (30 KB–2 MB), store them in a dedicated [`BlobCache`](blob-cache-and-performance.md) so full-table metadata scans stay fast and cache-friendly.

**Complete Runnable Example:**

```kirana
# kirana: language=en
from kirana.buffers import from_string, to_string, bytes_alloc, fill, get
from kiranadb import open_db, define_model, TextField, BlobField

Asset = define_model("assets", {
    "id": TextField(primary_key=true),
    "name": TextField(),
    "digest": BlobField(nullable=false),
    "preview": BlobField(nullable=true)
})

db = await open_db(":memory:", readers=1)
await db.auto_migrate([Asset])

sig = bytes_alloc(16)
fill(sig, 0xAB)

await db.objects(Asset).create({
    "id": "a1",
    "name": "hero.png",
    "digest": sig,
    "preview": from_string("WEBP_BINARY_HEADER")
})

loaded = await db.objects(Asset).by_pk("a1")
print("First digest byte:", get(loaded.get("digest"), 0))      # 171 (0xAB)
print("Preview text:", to_string(loaded.get("preview")))       # "WEBP_BINARY_HEADER"

await db.close()
```

---

### 2.6 `JsonField`

Stores arbitrary structured KiranaLang **dictionaries and lists** (including arbitrarily nested objects and arrays) as JSON text (`TEXT`), transparently serializing with `kirana.json.encode` on write and deserializing with `kirana.json.decode` on read.

**Signature:**
```kirana
JsonField(
    nullable: bool = false,
    default = none
)
```

| Parameter | Type | Default | Behavior |
| :--- | :--- | :--- | :--- |
| `nullable` | `bool` | `false` | Allows SQL `NULL` (`none`) when `true`. |
| `default` | `dict \| list \| none` | `none` | When `default` is `none` and `nullable` is `false`, KiranaDB automatically sets the default to `{}` (SQL `DEFAULT '{}'`). Always sets `has_default = true`. |

Because KiranaDB compiles SQLite with **`-DSQLITE_ENABLE_JSON1`**, you can also query inside `JsonField` columns directly using SQLite's `json_extract(...)` via `db.query(...)`!

**Complete Runnable Example (Nested Dicts & Lists):**

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, TextField, JsonField

Recipe = define_model("edit_recipes", {
    "photo_id": TextField(primary_key=true),
    "adjustments": JsonField(default={"exposure": 0.0, "contrast": 0.0}),
    "tags": JsonField(default=[]),
    "extra_meta": JsonField(nullable=true)
})

db = await open_db(":memory:", readers=1)
await db.auto_migrate([Recipe])

await db.objects(Recipe).create({
    "photo_id": "p_101",
    "adjustments": {
        "exposure": 0.45,
        "white_balance": {"temp_k": 5600, "tint": -4},
        "tone_curve": [[0, 0], [128, 136], [255, 255]]
    },
    "tags": ["wedding", "golden-hour", "keeper"]
})

rec = await db.objects(Recipe).by_pk("p_101")
adj = rec.get("adjustments")
print("Temp K:", adj["white_balance"]["temp_k"]) # 5600
print("Tag count:", rec.get("tags").length())   # 3
print("Extra meta:", rec.get("extra_meta"))     # none

# Query nested JSON directly with SQLite JSON1!
warm = await db.query(
    'SELECT photo_id, json_extract(adjustments, "$.white_balance.temp_k") AS temp_k '
    + 'FROM "edit_recipes" WHERE json_extract(adjustments, "$.white_balance.temp_k") >= ?;',
    [5500]
)
print("Warm photos:", warm)

await db.close()
```

---

### 2.7 `DateTimeField`

Stores timestamps as 64-bit Unix-millisecond integers (`INTEGER`), matching `kirana.time.now_ms()`. Storing timestamps as epoch integers makes chronological sorting (`order_by("-created_at")`), range filtering, and indexing fast and timezone-unambiguous.

**Signature:**
```kirana
DateTimeField(
    nullable: bool = false,
    index: bool = false,
    default = 0
)
```

| Parameter | Type | Default | Behavior |
| :--- | :--- | :--- | :--- |
| `nullable` | `bool` | `false` | Allows `NULL` (`none`) for optional timestamps such as `deleted_at` or `published_at`. |
| `index` | `bool` | `false` | Creates a B-tree index `idx_<table>_<col>` for fast time-range scans and chronological sorting. |
| `default` | `int` | `0` | Default epoch integer value (`has_default` is always `true`). |

**Complete Runnable Example:**

```kirana
# kirana: language=en
from kirana.time import now_ms
from kiranadb import open_db, define_model, IntField, TextField, DateTimeField

Event = define_model("audit_events", {
    "id": IntField(primary_key=true, auto_increment=true),
    "action": TextField(index=true),
    "created_at": DateTimeField(index=true, default=0),
    "acknowledged_at": DateTimeField(nullable=true, default=none)
})

db = await open_db(":memory:", readers=1)
await db.auto_migrate([Event])

t0 = now_ms()
await db.objects(Event).create({"action": "project.opened", "created_at": t0})
await db.objects(Event).create({"action": "export.finished", "created_at": t0 + 1500})

recent = await db.objects(Event).filter("created_at", ">=", t0 + 1000).order_by("-created_at").all()
print("Recent event:", recent[0].get("action"), "at", recent[0].get("created_at"))

await db.close()
```

---

### 2.8 `ForeignKey`

Defines a referential relationship to another table's primary or unique column. KiranaDB automatically enables `PRAGMA foreign_keys=ON;` on every writer connection so referential integrity and `ON DELETE` cascades are enforced by SQLite at the database level.

**Signature:**
```kirana
ForeignKey(
    ref_table: str,
    ref_col: str = "id",
    kind: str = "text",
    nullable: bool = true,
    index: bool = true,
    on_delete: str = "SET NULL"
)
```

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `ref_table` | `str` | *(required)* | Target SQLite table name being referenced (e.g. `"albums"`). |
| `ref_col` | `str` | `"id"` | Column name in `ref_table` (must be `PRIMARY KEY` or `UNIQUE`). |
| `kind` | `str` | `"text"` | Storage kind matching the referenced key: `"text"` (for `TextField` PKs) or `"int"` (for `IntField` PKs). |
| `nullable` | `bool` | `true` | Allows `NULL` (`none`). Must be `true` when `on_delete="SET NULL"`. |
| `index` | `bool` | `true` | Automatically creates a secondary index `idx_<table>_<col>` (strongly recommended for foreign key joins and parent delete cascades). |
| `on_delete` | `str` | `"SET NULL"` | SQLite `ON DELETE` referential action: `"SET NULL"`, `"CASCADE"`, `"RESTRICT"`, `"NO ACTION"`, or `"SET DEFAULT"`. |

#### Choosing the Right `on_delete` Action

| `on_delete` Value | What Happens When Parent Row Is Deleted | Requirement |
| :--- | :--- | :--- |
| `"SET NULL"` | Child's FK column is automatically set to `NULL` (`none`). | Column must have `nullable=true`. |
| `"CASCADE"` | All child rows referencing the parent are automatically deleted. | Ideal for strict parent-owned children (e.g., line items, comments). |
| `"RESTRICT"` | SQLite rejects deleting the parent row if any child row references it (`FOREIGN KEY constraint failed`). | Best when preventing accidental deletion of referenced records. |
| `"NO ACTION"` | Similar to `RESTRICT`, checked at statement/transaction end. | Standard SQL default. |

```mermaid
erDiagram
    PROJECTS ||--o{ ALBUMS : "contains (CASCADE)"
    ALBUMS ||--o{ PHOTOS : "groups (SET NULL)"
    PROJECTS {
        text id PK
        text name
    }
    ALBUMS {
        text id PK
        text project_id FK
        text title
    }
    PHOTOS {
        text id PK
        text album_id FK
        text filename
    }
```

**Complete Runnable Example (Both `CASCADE` and `SET NULL`):**

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, IntField, TextField, ForeignKey

Project = define_model("projects", {
    "id": TextField(primary_key=true),
    "name": TextField(unique=true)
})

Album = define_model("albums", {
    "id": IntField(primary_key=true, auto_increment=true),
    "project_id": ForeignKey("projects", ref_col="id", kind="text", nullable=false, on_delete="CASCADE"),
    "title": TextField()
})

Photo = define_model("photos", {
    "id": TextField(primary_key=true),
    "album_id": ForeignKey("albums", ref_col="id", kind="int", nullable=true, index=true, on_delete="SET NULL"),
    "filename": TextField()
})

db = await open_db(":memory:", readers=1)
# Always list parent models before child models in auto_migrate()
await db.auto_migrate([Project, Album, Photo])

await db.objects(Project).create({"id": "proj_1", "name": "Hampi Documentary"})
alb = await db.objects(Album).create({"project_id": "proj_1", "title": "Sunrise Ruins"})
await db.objects(Photo).create({"id": "ph_1", "album_id": alb.pk(), "filename": "VITTALA_01.ARW"})

# Deleting the album triggers ON DELETE SET NULL on Photo.album_id
await alb.delete(db)
orphan = await db.objects(Photo).by_pk("ph_1")
print("Orphan photo album_id:", orphan.get("album_id")) # none

# Deleting the project cascades and deletes all remaining albums in that project
await db.objects(Project).filter("id", "=", "proj_1").delete()
print("Remaining albums:", await db.objects(Album).count()) # 0

await db.close()
```

---

## 3. `define_model()` & `ModelSpec` Internals

```kirana
spec = define_model(table: str, fields: dict, composite_indexes: list = none) -> ModelSpec
```

When you call `define_model(...)`, KiranaDB constructs a `ModelSpec` with these properties and helper methods:

| Member / Method | Description |
| :--- | :--- |
| `spec.table` | SQLite table name string. |
| `spec.fields` | Dictionary mapping column names to `Field` descriptors. |
| `spec.field_names` | Ordered list of declared column names (`fields.keys()`). |
| `spec.pk_name` | Name of the first field with `primary_key=true`, falling back to `"id"` if none is marked. |
| `spec.composite_indexes` | List of multi-column index column lists (defaults to `[]`). |
| `spec.has_field(name)` | Returns `true` if `name` is declared on the model. |
| `spec.field(name)` | Returns the `Field` descriptor for `name`. |
| `spec.create_table_sql(table_override="")` | Generates the exact double-quoted `CREATE TABLE IF NOT EXISTS "..." (...);` statement. |
| `spec.index_specs()` | Returns the list of secondary single-column and composite index dicts (`{"name", "columns", "unique"}`). |
| `spec.prepare_insert(data)` | Validates required fields, injects defaults/nulls, encodes values via `to_db`, and returns `{"cols", "vals"}`. |
| `spec.hydrate(row)` | Decodes a raw driver row dict via `from_db` into a typed `Record`. |

### Exact DDL Generation Rules

Understanding `Field.column_ddl(col_name)` helps avoid surprises when inspecting generated SQL:

1. **All table, column, and index names are double-quoted** (`"photos"`, `"status"`), so SQLite reserved words like `"order"`, `"group"`, or `"index"` never cause syntax errors.
2. **Primary key columns** emit `"col" INTEGER PRIMARY KEY AUTOINCREMENT` (when `auto_increment=true` and `sql_type() == "INTEGER"`) or `"col" <TYPE> PRIMARY KEY`. Separate `NOT NULL`, `UNIQUE`, and `DEFAULT` clauses are omitted on PK columns.
3. **Non-PK columns** emit `NOT NULL` (unless `nullable=true`), `UNIQUE` (when `unique=true`), and `DEFAULT <literal>` (when `has_default=true`).
4. **No duplicate indexes**: `spec.index_specs()` only creates `idx_<table>_<col>` when `f.index` is `true` AND `not f.primary_key` AND `not f.unique`, because SQLite already maintains internal unique B-tree indexes for `PRIMARY KEY` and `UNIQUE` columns.

---

## 4. Multi-Column `composite_indexes`

When your queries filter or sort by **multiple columns together** (for example, `WHERE album_id = ? AND status = ? ORDER BY sharpness DESC`), a single-column index forces SQLite to scan many irrelevant rows. Pass `composite_indexes` as a list of column-name lists to `define_model(...)`:

```kirana
# kirana: language=en
from kiranadb import (
    open_db, define_model,
    TextField, IntField, FloatField, BoolField, DateTimeField, ForeignKey
)

Photo = define_model(
    "photos",
    {
        "id": TextField(primary_key=true),
        "album_id": ForeignKey("albums", nullable=true, index=false),
        "status": IntField(default=0),
        "sharpness": FloatField(default=0.0),
        "starred": BoolField(default=false),
        "captured_at": DateTimeField(default=0)
    },
    composite_indexes=[
        ["album_id", "status", "sharpness"],
        ["starred", "captured_at"]
    ]
)
```

### Generated Index Names & SQL

KiranaDB generates deterministic index names following the pattern `idx_<table>_<col1>_<col2>...`:

```sql
CREATE INDEX IF NOT EXISTS "idx_photos_album_id_status_sharpness"
  ON "photos" ("album_id", "status", "sharpness");

CREATE INDEX IF NOT EXISTS "idx_photos_starred_captured_at"
  ON "photos" ("starred", "captured_at");
```

### Designing Composite Indexes (Leftmost-Prefix Rule)

SQLite B-tree composite indexes obey the **leftmost-prefix rule**:

- An index on `["album_id", "status", "sharpness"]` accelerates:
  - `WHERE album_id = ?`
  - `WHERE album_id = ? AND status = ?`
  - `WHERE album_id = ? AND status = ? ORDER BY sharpness DESC`
  - `WHERE album_id = ? AND status = ? AND sharpness >= ?`
- It does **not** accelerate a query filtering solely on `sharpness >= ?` without `album_id`.
- **Column ordering rule of thumb**: place **equality (`=`) columns first**, followed by **range (`>`, `<`, `>=`, `<=`) or `ORDER BY` columns last**.
- Notice in the example above that `album_id` set `index=false` because the composite index already leads with `album_id` — eliminating a redundant single-column index and speeding up writes!

---

## 5. Edge Cases & Validation Gotchas

1. **Missing required fields fail fast before touching SQLite**:
   If a non-nullable field has no default (`TextField()` or `IntField()`), omitting it in `create(...)` raises:
   ```text
   KiranaDB missing required field 'filename' on model 'photos'
   ```
2. **Always mark one primary key explicitly**:
   If no field has `primary_key=true`, `ModelSpec` defaults `pk_name` to `"id"`. Always include either `IntField(primary_key=true, auto_increment=true)` or `TextField(primary_key=true)`.
3. **`ForeignKey` `kind` must match the target primary key**:
   `ForeignKey` defaults to `kind="text"`. If your parent table uses `IntField(primary_key=true, auto_increment=true)`, pass `kind="int"` on the child's `ForeignKey` so SQLite affinities and `to_db` bindings match.
4. **Mutable defaults on `JsonField`**:
   When you omit a `JsonField(default={})` on insert, `to_db(f.default)` encodes it to `"{}"` and hydration parses a fresh dictionary on every read—avoiding shared mutable dict state across rows.
5. **Adding a `NOT NULL` column with no default to an existing table**:
   SQLite's `ALTER TABLE ADD COLUMN` does not allow `NOT NULL` without a `DEFAULT`. KiranaDB's migrator handles this automatically via a safe table rebuild (see [Auto-Migrations Internals](auto-migrations-internals.md)), but for zero-downtime additive migrations, give new non-nullable columns an explicit `default=...`.

---

## Next Steps

- [QuerySet, CRUD & Transactions](queryset-and-crud.md) — Filter, sort, paginate, mutate, and run atomic transactions against your models.
- [Auto-Migrations Internals](auto-migrations-internals.md) — Deep dive into how `auto_migrate()` diffs your `ModelSpec` definitions against live SQLite tables.
