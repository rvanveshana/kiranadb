# KiranaDB ORM, QuerySet & Automatic Schema Migrations

KiranaDB brings Django's ergonomic declarative model layer to native KiranaLang applications—completely **pure-async** and **AOT-compiled**.

## 1. Declaring Models & Fields

Available field constructors (`from kiranadb import ...`):

| Field | SQLite Type | Supported Options |
| :--- | :--- | :--- |
| `CharField(name, ...)` | `TEXT` | `primary_key`, `nullable`, `default`, `unique`, `index` |
| `TextField(name, ...)` | `TEXT` | `nullable`, `default` |
| `IntField(name, ...)` | `INTEGER` | `primary_key`, `auto_increment`, `nullable`, `default`, `unique`, `index` |
| `FloatField(name, ...)` | `REAL` | `nullable`, `default`, `index` |
| `BoolField(name, ...)` | `INTEGER` | `default` (`true`/`false`), `index` |
| `BlobField(name, ...)` | `BLOB` | `nullable` |
| `JsonField(name, ...)` | `TEXT` | Automatic JSON encode/decode on write/read |

```kirana
from kiranadb import Model, CharField, IntField, FloatField, BoolField, JsonField

def project_model() -> Model:
    return Model("projects", [
        CharField("id", primary_key=true),
        CharField("name", index=true),
        CharField("folder_path"),
        IntField("created_at", default=0)
    ])
```

## 2. Lazy Chainable `QuerySet` API

Every filter call returns a new immutable `QuerySet`; SQL is generated and executed only when a terminal async method is awaited:

| Method | Kind | Description |
| :--- | :--- | :--- |
| `.filter(col, op, val)` | Chainable | Adds parameterized `WHERE col op ?` (`=`, `!=`, `<`, `<=`, `>`, `>=`, `LIKE`, `IN`) |
| `.where_eq(col, val)` | Chainable | Shorthand for `.filter(col, "=", val)` |
| `.exclude(col, op, val)` | Chainable | Adds negated predicate `NOT (col op ?)` |
| `.order_by(expr)` | Chainable | Ascending (`"score"`) or descending (`"-score"`) |
| `.limit(n)` / `.offset(n)` | Chainable | Keyset or offset pagination |
| `await .all()` | Terminal | Returns `list[dict]` matching query |
| `await .first()` | Terminal | Returns first matching `dict` or `none` |
| `await .by_pk(pk)` | Terminal | Primary-key lookup returning `dict` or `none` |
| `await .count()` | Terminal | Returns integer row count |
| `await .exists()` | Terminal | Returns `bool` |
| `await .create(row)` | Terminal | Inserts single row with default & JSON field handling |
| `await .bulk_create(rows)` | Terminal | High-speed transactional batch insert |
| `await .update(patch)` | Terminal | Parameterized `UPDATE` on filtered rows |
| `await .delete()` | Terminal | Parameterized `DELETE` on filtered rows |

## 3. Atomic Transactions

Wrap multi-table updates in `await db.atomic(fn)` so either every statement commits together or rolls back automatically on exception.

## 4. Automatic Schema Migrations (`AutoMigrator`)

```kirana
report = await db.auto_migrate([project_model(), photo_model()], allow_destructive=false)
```

How `AutoMigrator` works:
1. Introspects the live SQLite database via `sqlite_master`, `PRAGMA table_info`, and `PRAGMA index_list`.
2. Creates missing tables and indexes automatically (`CREATE TABLE IF NOT EXISTS`, `CREATE INDEX IF NOT EXISTS`).
3. Detects newly added columns on existing tables and applies safe `ALTER TABLE ADD COLUMN` statements.
4. Detects type or constraint changes and performs safe transactional table rebuilds (`CREATE __tmp -> INSERT SELECT -> DROP -> RENAME`).
5. **Destructive Drop Guard**: Refuses to drop removed columns unless `allow_destructive=true` is explicitly passed—preventing accidental production data loss.
6. Logs every applied migration with timestamp and SQL summary into `_kiranadb_migrations`.
