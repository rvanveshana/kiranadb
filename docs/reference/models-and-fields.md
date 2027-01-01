# Models and Fields Reference

Complete API reference for define_model, ModelSpec, Record, quote_ident, Field, and all eight KiranaDB field factories with SQLite storage affinities and DDL rules.

All field factories and `define_model` are exported from both `kiranadb` and their submodules (`kiranadb.fields`, `kiranadb.model`).

```kirana
from kiranadb import (
    define_model,
    IntField, FloatField, TextField, BoolField,
    BlobField, JsonField, DateTimeField, ForeignKey
)
from kiranadb.fields import Field, quote_ident
from kiranadb.model import ModelSpec, Record
```

## Field Types Overview

| Factory | Logical `kind` | SQLite Affinity | Kirana Type | `to_db` / `from_db` | Default `has_default` | Supports `primary_key` |
| :--- | :--- | :--- | :--- | :--- | :--- | :---: |
| `IntField` | `"int"` | `INTEGER` | `int` | Pass-through (64-bit signed) | `default != none or nullable` | Yes |
| `FloatField` | `"float"` | `REAL` | `float` | Pass-through (IEEE-754 double) | `default != none or nullable` | No |
| `TextField` | `"text"` | `TEXT` | `str` | Pass-through (UTF-8) | `default != none or nullable` | Yes |
| `BoolField` | `"bool"` | `INTEGER` | `bool` | `true`/`false` <-> `1`/`0` (`val != 0 and val != false`) | Always `true` (default `false`) | No |
| `BlobField` | `"blob"` | `BLOB` | `buffer` | Pass-through (`kirana.buffers`) | Equals `nullable` (default `true`) | No |
| `JsonField` | `"json"` | `TEXT` | `dict` / `list` | `kirana.json.encode` / `decode` (`""` -> `none`) | Always `true` (`{}` if `default=none` and `!nullable`) | No |
| `DateTimeField` | `"datetime"` | `INTEGER` | `int` (Unix ms) | Pass-through (64-bit signed) | Always `true` (default `0`) | No |
| `ForeignKey` | `kind` (`"text"` or `"int"`) | `TEXT` or `INTEGER` | `str` / `int` / `none` | Depends on `kind` + emits `REFERENCES ... ON DELETE ...` | Equals `nullable` (default `true`) | No |

## Field Factories

### `IntField`

```kirana
IntField(
    primary_key: bool = false,
    auto_increment: bool = false,
    nullable: bool = false,
    unique: bool = false,
    index: bool = false,
    default = none
) -> Field
```

- When `primary_key=true` and `auto_increment=true`, emits `"<col>" INTEGER PRIMARY KEY AUTOINCREMENT`.
- When `primary_key=true` and `auto_increment=false`, emits `"<col>" INTEGER PRIMARY KEY`. Omitting the field on `create()` or `Record.save()` still auto-assigns a SQLite rowid and populates `rec.pk()`.
- When `primary_key=false`, emits `NOT NULL` (unless `nullable=true`), `UNIQUE` (if `unique=true`), and `DEFAULT <val>` (when `default != none` or `nullable=true`).

### `FloatField`

```kirana
FloatField(
    nullable: bool = false,
    unique: bool = false,
    index: bool = false,
    default = none
) -> Field
```

Emits `REAL` column DDL. Supports `UNIQUE`, `index=true`, and float `default` values.

### `TextField`

```kirana
TextField(
    primary_key: bool = false,
    nullable: bool = false,
    unique: bool = false,
    index: bool = false,
    default = none
) -> Field
```

Emits `TEXT` column DDL. Single quotes in `default` are escaped as `''`. When `primary_key=true`, emits `"<col>" TEXT PRIMARY KEY` (string primary keys must be supplied on insert).

### `BoolField`

```kirana
BoolField(
    nullable: bool = false,
    index: bool = false,
    default = false
) -> Field
```

Emits `INTEGER` with `DEFAULT 0` or `DEFAULT 1` (or `DEFAULT NULL` if `nullable=true, default=none`).

### `BlobField`

```kirana
BlobField(nullable: bool = true) -> Field
```

Emits `BLOB` column DDL. Defaults to `nullable=true` (`DEFAULT NULL`). Does not create secondary indexes.

### `JsonField`

```kirana
JsonField(nullable: bool = false, default = none) -> Field
```

Emits `TEXT` column DDL. When `default` is `none` and `nullable` is `false`, sets `default = {}` so DDL includes `DEFAULT '{}'`. Single quotes in the JSON default literal are escaped as `''`.

### `DateTimeField`

```kirana
DateTimeField(
    nullable: bool = false,
    index: bool = false,
    default = 0
) -> Field
```

Emits `INTEGER` column DDL storing 64-bit Unix-millisecond timestamps matching `kirana.time.now_ms()`.

### `ForeignKey`

```kirana
ForeignKey(
    ref_table: str,
    ref_col: str = "id",
    kind: str = "text",
    nullable: bool = true,
    index: bool = true,
    on_delete: str = "SET NULL"
) -> Field
```

Emits `REFERENCES "<ref_table>"("<ref_col>") ON DELETE <action>`.

- `kind`: Must match the parent table's primary key type (`"text"` or `"int"`).
- `index`: Defaults to `true`. Set `index=false` if a `composite_indexes` entry already leads with this column.
- `on_delete`: Trimmed, uppercased, and validated against SQLite's five legal referential actions:
  - `"NO ACTION"`
  - `"RESTRICT"`
  - `"SET NULL"`
  - `"SET DEFAULT"`
  - `"CASCADE"`
- Raises `"KiranaDB: invalid foreign key on_delete action '<action>'"` for any other value.

## `Field` Class (`kiranadb.fields`)

```kirana
Field(
    kind: str,
    primary_key: bool = false,
    auto_increment: bool = false,
    nullable: bool = false,
    unique: bool = false,
    index: bool = false,
    default = none,
    has_default: bool = false,
    ref_table: str = "",
    ref_col: str = "id",
    on_delete: str = "SET NULL"
)
```

| Attribute / Method | Signature / Type | Description |
| :--- | :--- | :--- |
| `kind`, `primary_key`, `auto_increment`, `nullable`, `unique`, `index`, `default`, `has_default`, `ref_table`, `ref_col`, `on_delete` | Instance attributes | Normalized column schema metadata |
| `sql_type()` | `-> str` | Returns `"INTEGER"`, `"REAL"`, `"BLOB"`, or `"TEXT"` |
| `default_sql()` | `-> str` | Returns formatted SQL literal (`"0"`, `"NULL"`, `"'draft'"`, `"'{}'"`), or `""` when `has_default` is `false` |
| `column_ddl(col_name: str)` | `-> str` | Full SQLite column definition fragment for `CREATE TABLE` or `ALTER TABLE ADD COLUMN` |
| `to_db(val)` | `-> any` | Encodes Kirana value for SQLite binding (`bool` -> `0`/`1`, `json` -> JSON string, `none` -> `none`) |
| `from_db(val)` | `-> any` | Decodes raw SQLite value (`bool`, parsed JSON, or pass-through) |

### `quote_ident(name: str) -> str`

Double-quotes a SQLite identifier and escapes embedded `"` characters as `""`. Raises `"KiranaDB: SQL identifier cannot be empty"` if `name == ""`.

## `define_model` and `ModelSpec` (`kiranadb.model`)

```kirana
define_model(table: str, fields: dict, composite_indexes: list = none) -> ModelSpec
```

| Attribute / Method | Signature / Type | Description |
| :--- | :--- | :--- |
| `spec.table` | `str` | SQLite table name |
| `spec.fields` | `dict[str, Field]` | Column name to `Field` mapping |
| `spec.field_names` | `list[str]` | Declared column names in dictionary order |
| `spec.composite_indexes` | `list[list[str]]` | Multi-column index column lists (defaults to `[]`) |
| `spec.pk_name` | `str` | Name of the first field with `primary_key == true` (defaults to `"id"`) |
| `spec.field(name: str)` | `-> Field` | Returns `self.fields[name]` |
| `spec.has_field(name: str)` | `-> bool` | Returns `true` if `name` is declared on this model |
| `spec.create_table_sql(table_override: str = "")` | `-> str` | Generates `CREATE TABLE IF NOT EXISTS "<table>" (...);` |
| `spec.index_specs()` | `-> list[dict]` | Returns `[{"name": str, "columns": list[str], "unique": bool}]` for single-column (`index=true`, not PK/UNIQUE) and composite indexes |
| `spec.decode_row(row: dict, only_present: bool = false)` | `-> dict` | Decodes raw row via `from_db`; fills defaults when `only_present=false`, preserves only returned columns when `only_present=true` |
| `spec.hydrate(row: dict)` | `-> Record` | Returns `Record(self, self.decode_row(row, false))` |
| `spec.prepare_insert(data: dict)` | `-> dict` | Validates required fields, applies defaults/nulls, omits missing `INTEGER PRIMARY KEY`, and returns `{"cols": list[str], "vals": list}` |

### Index Naming Convention

- Single-column secondary index: `"idx_" + spec.table + "_" + col_name` (skipped if column is `primary_key` or `unique`).
- Composite index: `"idx_" + spec.table + "_" + "_".join(cols)`.

## `Record` Class (`kiranadb.model`)

```kirana
Record(spec: ModelSpec, data: dict)
```

| Attribute / Method | Async? | Signature / Return | Behavior |
| :--- | :---: | :--- | :--- |
| `rec.spec` | Sync | `ModelSpec` | Bound model schema |
| `rec.data` | Sync | `dict` | Underlying decoded field values |
| `rec.get(name: str, fallback = none)` | Sync | Field value or `fallback` | Reads `self.data[name]` if present, otherwise `fallback` |
| `rec.set(name: str, value)` | Sync | `Record` (`self`) | Validates `spec.has_field(name)` (raises `"Unknown field '...'"`), sets `self.data[name] = value` |
| `rec.pk()` | Sync | PK value or `none` | Returns `self.data.get(self.spec.pk_name)` |
| `rec.to_dict()` | Sync | `dict` | Returns a shallow copy of `self.data` |
| `await rec.save(db)` | Async | `Record` (`self`) | `UPDATE`s by PK if row exists (or checks existence on PK-only tables); otherwise `INSERT`s (populating `last_rowid` for omitted `INTEGER` PKs) |
| `await rec.delete(db)` | Async | `int` (`0` or `1`) | Deletes by PK (`0` immediately if `rec.pk()` is `none`) |

## Related References

- [QuerySet API Reference](queryset-api.md)
- [BlobCache and Driver API Reference](blob-cache-and-driver-api.md)
- [Auto-Migration Internals](../topics/auto-migration-internals.md)
