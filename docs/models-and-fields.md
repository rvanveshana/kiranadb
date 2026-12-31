# Models & Fields Reference

KiranaDB models are **declarative schema descriptors** created with `define_model(table, fields, composite_indexes=none)` and typed field constructors. Because schemas are plain data rather than runtime metaclasses, they work identically on the KiranaLang VM and compiled Native AOT binaries.

Each `ModelSpec` powers four subsystems from a single source of truth:
1. **DDL generation** with safe SQLite identifier escaping (`quote_ident`) and strict `ON DELETE` validation.
2. **Automatic schema migrations** (`db.plan_migrations`, `db.auto_migrate`).
3. **Insert validation & encoding** (`to_db` for booleans, JSON, buffers, defaults, and omitted integer primary keys).
4. **Row decoding & hydration** (`from_db` into typed `Record` objects or lean projection dicts).

---

## 1. Field Types Summary

```kirana
from kiranadb import (
    define_model,
    IntField, FloatField, TextField, BoolField,
    BlobField, JsonField, DateTimeField, ForeignKey
)
```

| Field Factory | Logical `kind` | SQLite Type | KiranaLang Value | Encoding / Decoding | Primary Key? |
| :--- | :--- | :--- | :--- | :--- | :---: |
| `IntField(...)` | `"int"` | `INTEGER` | `int` (64-bit) | Direct 64-bit bind/read | Yes (auto-rowid even without `auto_increment`) |
| `FloatField(...)` | `"float"` | `REAL` | `float` (IEEE-754) | Direct 64-bit double bind/read | No |
| `TextField(...)` | `"text"` | `TEXT` | `str` (UTF-8) | Direct UTF-8 text bind/read | Yes (UUIDs, ULIDs, paths) |
| `BoolField(...)` | `"bool"` | `INTEGER` | `bool` | `true` → `1`, `false` → `0`; reads `val != 0` | No |
| `BlobField(...)` | `"blob"` | `BLOB` | `buffer` (`kirana.buffers`) | Raw zero-overhead byte buffer | No |
| `JsonField(...)` | `"json"` | `TEXT` | `dict` / `list` | `kirana.json.encode` / `decode` | No |
| `DateTimeField(...)` | `"datetime"` | `INTEGER` | `int` (Unix ms) | Direct 64-bit epoch integer | No |
| `ForeignKey(...)` | `"text"` / `"int"` | `TEXT` / `INTEGER` | `str` / `int` / `none` | Emits `REFERENCES ... ON DELETE ...` | No |

---

## 2. Detailed Guide to Every Field Factory

### 2.1 `IntField`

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

- **Omitted `INTEGER PRIMARY KEY` support**: In SQLite, *any* `INTEGER PRIMARY KEY` generates a unique rowid automatically when omitted on insert (even when `auto_increment=false`, which avoids SQLite's extra `sqlite_sequence` table overhead). Both `create()` and `Record.save()` automatically populate `rec.pk()` from `last_rowid` whenever an `INTEGER` primary key is omitted!
- Set `auto_increment=true` only when you strictly need monotonically non-reused IDs after row deletions.

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, IntField, TextField

Job = define_model("jobs", {
    "id": IntField(primary_key=true),
    "external_code": IntField(unique=true),
    "priority": IntField(default=5, index=true),
    "parent_job_id": IntField(nullable=true, index=true),
    "title": TextField()
})

db = await open_db(":memory:", readers=1)
await db.auto_migrate([Job])

j1 = await db.objects(Job).create({"external_code": 10042, "title": "Render 4K proxy"})
print("Generated ID:", j1.pk(), "| Priority:", j1.get("priority")) # 1, 5
await db.close()
```

### 2.2 `FloatField`

```kirana
FloatField(nullable: bool = false, unique: bool = false, index: bool = false, default = none)
```

Stores 64-bit IEEE-754 floats (`REAL`). Ideal for sharpness scores, ML confidence values, coordinates, and sensor readings.

```kirana
Reading = define_model("sensor_readings", {
    "id": TextField(primary_key=true),
    "temperature_c": FloatField(default=0.0, index=true),
    "humidity_pct": FloatField(nullable=true),
    "confidence": FloatField(default=1.0)
})
```

### 2.3 `TextField`

```kirana
TextField(primary_key: bool = false, nullable: bool = false, unique: bool = false, index: bool = false, default = none)
```

Stores UTF-8 strings (`TEXT`) of any length. Single quotes inside `default` are SQL-escaped automatically (`'` → `''`).

```kirana
Article = define_model("articles", {
    "id": TextField(primary_key=true),
    "slug": TextField(unique=true, index=true),
    "title": TextField(index=true),
    "status": TextField(default="draft"),
    "subtitle": TextField(nullable=true)
})
```

### 2.4 `BoolField`

```kirana
BoolField(nullable: bool = false, index: bool = false, default = false)
```

Stored compactly as SQLite `INTEGER` (`0` / `1`) with `has_default = true`. Automatically converts to and from KiranaLang `bool` values.

### 2.5 `BlobField`

```kirana
BlobField(nullable: bool = true)
```

Stores raw `kirana.buffers` byte buffers directly as SQLite `BLOB` without base64 encoding. Defaults to `nullable=true`.

> [!TIP]
> **Inline `BlobField` vs. `BlobCache`:** Store small, permanent binary values (< 32 KB, such as 512-dim `f32` embeddings, pHashes, or SHA-256 digests) in a `BlobField`. Store larger or evictable media payloads (thumbnails, decoded previews) in a dedicated [`BlobCache`](blob-cache-and-performance.md) so metadata table scans stay compact and fast.

### 2.6 `JsonField`

```kirana
JsonField(nullable: bool = false, default = none)
```

Serializes nested KiranaLang `dict` and `list` values to JSON text via `kirana.json.encode` and parses them back via `kirana.json.decode`. When `default` is `none` and `nullable` is `false`, KiranaDB defaults the column to `{}` (`DEFAULT '{}'`).

Because KiranaDB compiles SQLite with **`-DSQLITE_ENABLE_JSON1`** and **`-DSQLITE_DQS=0`**, query inside JSON columns with standard single-quoted path literals:

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, TextField, JsonField

Recipe = define_model("edit_recipes", {
    "photo_id": TextField(primary_key=true),
    "adjustments": JsonField(default={"exposure": 0.0}),
    "tags": JsonField(default=[])
})

db = await open_db(":memory:", readers=1)
await db.auto_migrate([Recipe])

await db.objects(Recipe).create({
    "photo_id": "p_101",
    "adjustments": {"white_balance": {"temp_k": 5600, "tint": -4}},
    "tags": ["wedding", "golden-hour"]
})

warm = await db.query(
    "SELECT photo_id, json_extract(adjustments, '$.white_balance.temp_k') AS temp_k "
    + 'FROM "edit_recipes" WHERE json_extract(adjustments, \'$.white_balance.temp_k\') >= ?;',
    [5500]
)
print("Warm photos:", warm)
await db.close()
```

### 2.7 `DateTimeField`

```kirana
DateTimeField(nullable: bool = false, index: bool = false, default = 0)
```

Stores 64-bit Unix-millisecond timestamps (`INTEGER`) matching `kirana.time.now_ms()`. Sorting and range filtering on integer timestamps is fast, index-friendly, and timezone-unambiguous.

### 2.8 `ForeignKey`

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

KiranaDB enables `PRAGMA foreign_keys=ON;` on every writer connection so SQLite enforces referential integrity and cascade actions natively.

#### Strict `on_delete` Allowlist (SQLi Prevention)

`on_delete` is normalized (trimmed + uppercased) and validated against SQLite's exact five legal referential actions. Any other string raises `"KiranaDB: invalid foreign key on_delete action '...'"`:

| Allowed `on_delete` | Behavior When Parent Row Is Deleted | Notes |
| :--- | :--- | :--- |
| `"SET NULL"` | Sets child FK column to `NULL` (`none`) | Requires `nullable=true` |
| `"CASCADE"` | Deletes all referencing child rows | Best for owned child entities |
| `"RESTRICT"` | Fails parent delete with `FOREIGN KEY constraint failed` | Prevents accidental orphan/cascade loss |
| `"NO ACTION"` | Checks constraint at end of statement/transaction | Standard SQL default |
| `"SET DEFAULT"` | Resets child FK column to its column `DEFAULT` | Requires valid default referencing parent |

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, IntField, TextField, ForeignKey

Project = define_model("projects", {
    "id": TextField(primary_key=true),
    "name": TextField(unique=true)
})

Album = define_model("albums", {
    "id": IntField(primary_key=true),
    "project_id": ForeignKey("projects", ref_col="id", kind="text", nullable=false, on_delete="CASCADE"),
    "title": TextField()
})

Photo = define_model("photos", {
    "id": TextField(primary_key=true),
    "album_id": ForeignKey("albums", ref_col="id", kind="int", nullable=true, index=true, on_delete="SET NULL"),
    "filename": TextField()
})

db = await open_db(":memory:", readers=1)
await db.auto_migrate([Project, Album, Photo])

await db.objects(Project).create({"id": "proj_1", "name": "Hampi Documentary"})
alb = await db.objects(Album).create({"project_id": "proj_1", "title": "Sunrise Ruins"})
await db.objects(Photo).create({"id": "ph_1", "album_id": alb.pk(), "filename": "VITTALA_01.ARW"})

await alb.delete(db)
orphan = await db.objects(Photo).by_pk("ph_1")
print("After album delete -> album_id:", orphan.get("album_id")) # none

await db.close()
```

---

## 3. `define_model()`, `ModelSpec` & Identifier Escaping

```kirana
spec = define_model(table: str, fields: dict, composite_indexes: list = none) -> ModelSpec
```

Every table name, column name, index name, and foreign key reference is quoted through `kiranadb.fields.quote_ident(name)`, which rejects empty strings and doubles embedded `"` characters (`"` → `""`). SQLite reserved words like `"order"`, `"group"`, or `"index"` work safely without syntax collisions.

| `ModelSpec` Member | Description |
| :--- | :--- |
| `spec.table`, `spec.fields`, `spec.field_names` | Table name, field descriptor dict, and declared column name list |
| `spec.pk_name` | First field marked `primary_key=true` (defaults to `"id"`) |
| `spec.has_field(name)` / `spec.field(name)` | Field lookup and membership check |
| `spec.create_table_sql(table_override="")` | Generates safe `CREATE TABLE IF NOT EXISTS ...` DDL |
| `spec.index_specs()` | Generates single-column (`index=true` on non-PK/non-UNIQUE fields) and composite index specs |
| `spec.decode_row(row, only_present=false)` | Decodes a raw row dict; when `only_present=true`, preserves exact selected columns without filling defaults |
| `spec.hydrate(row)` | Hydrates a raw row dict into a `Record` |
| `spec.prepare_insert(data)` | Validates required fields, applies defaults/nulls, permits omitted `INTEGER PRIMARY KEY`, and encodes values |

---

## 4. Multi-Column `composite_indexes`

Pass `composite_indexes` to accelerate queries that filter and sort on multiple columns together:

```kirana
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

Design tips:
- **Equality columns first, range/sort columns last**: `["album_id", "status", "sharpness"]` covers `WHERE album_id = ? AND status = ? ORDER BY sharpness DESC`.
- **Avoid redundant single-column indexes**: Setting `index=false` on `album_id` saves write overhead because the composite index already leads with `album_id`.
- **No duplicate PK/UNIQUE indexes**: KiranaDB automatically skips creating `idx_<table>_<col>` when a column is already `primary_key=true` or `unique=true`.

---

## 5. Practical Validation Gotchas

1. **Parent models first in `auto_migrate`**: Pass `[Project, Album, Photo]` so referenced parent tables exist before child tables.
2. **Match `ForeignKey(..., kind=...)` to the parent PK type**: `ForeignKey` defaults to `kind="text"`; pass `kind="int"` when referencing an `IntField` primary key.
3. **PK-only tables work seamlessly**: Even a minimal junction or tag table like `define_model("tags", {"id": TextField(primary_key=true)})` supports `create()`, `bulk_create()`, and idempotent `Record.save(db)`.

---

## Next Steps

- [QuerySet, CRUD & Transactions](queryset-and-crud.md)
- [Auto-Migrations Internals](auto-migrations-internals.md)
