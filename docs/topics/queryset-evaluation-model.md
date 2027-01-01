# QuerySet Evaluation Model

How QuerySet builds immutable query plans lazily, enforces SQL-injection allowlists, binds typed parameters, and hydrates rows or lean projections.

`QuerySet` (`lib/kiranadb/queryset.krn`) separates **query construction** (pure in-memory cloning and validation) from **query execution** (async SQL dispatch on the WAL pool). Understanding this boundary explains why shared base filters are safe across concurrent tasks, how SQL injection is blocked by construction, and why `.select().values()` avoids hidden deserialization costs.

## Lazy, Immutable Construction

```mermaid
flowchart LR
    Base["db.objects(Photo)"] -->|"filter / exclude / where_eq"| QS1["Cloned QuerySet A"]
    QS1 -->|"order_by / limit / offset"| QS2["Cloned QuerySet B"]
    QS1 -->|"count() / exists()"| CountSQL["SELECT COUNT(*) / SELECT 1 LIMIT 1"]
    QS2 -->|"select(cols)"| QS3["Cloned QuerySet C"]
    QS3 -->|"values()"| DecodePartial["decode_row(row, only_present=true)"]
    QS2 -->|"all() / first()"| Hydrate["spec.hydrate(row) -> Record"]
```

Every builder method—`filter`, `where_eq`, `exclude`, `order_by`, `limit`, `offset`, and `select`—copies its internal clause lists via `_copy_list` and returns a brand-new `QuerySet` via `_clone`. Calling `.limit(10)` or `.filter(...)` on a base `QuerySet` never mutates it:

```kirana
active = db.objects(Photo).exclude("status", "=", 2)

# Safe to fan out concurrently from the same base QuerySet
t_total = active.count()
t_has_fav = active.filter("favorite", "=", true).exists()
t_page = active.order_by("-sharpness").limit(25).all()
```

No SQLite connection is touched until you invoke and `await` a terminator (`all`, `values`, `first`, `by_pk`, `count`, `exists`, `create`, `bulk_create`, `update`, `bulk_update`, or `delete`) or explicitly inspect the SQL with `build_where()` / `build_select_sql()`.

## SQL Parameterization and Injection Prevention

`QuerySet` applies four independent layers of SQL-injection defense before a string ever reaches `kdb_prepare`:

1. **Schema field allowlist**: Every column name passed to `filter`, `exclude`, `where_eq`, `order_by`, `select`, and `update` is verified against `self.spec.has_field(name)`. Unknown names or injected fragments (such as `"label; DROP TABLE items--"`) raise immediately during query construction.
2. **Operator allowlist**: `_validate_op(op)` trims, lowercases, and checks `op` against exactly 11 legal operators (`=`, `!=`, `<`, `<=`, `>`, `>=`, `like`, `isnull`, `in`, `contains`, `startswith`). Anything else—including valid SQLite operators not on the list like `GLOB` or injected tails like `"= 'x' OR 1=1 --"`—raises `"QuerySet invalid operator '...'"`.
3. **Identifier quoting**: Every table and column name is emitted through `quote_ident(name)`, which doubles embedded `"` characters (`"` -> `""`) and wraps the identifier in double quotes under `SQLITE_DQS=0`.
4. **Positional `?` parameter binding**: Operand values are never interpolated into SQL text. Each value is encoded through `field.to_db(val)` and bound via native `kdb_bind_null`, `kdb_bind_int`, `kdb_bind_double`, `kdb_bind_blob`, or `kdb_bind_text`.

### Edge-Case Compilation Semantics

| Pattern | Compiled SQL | Bound Params | Why |
| :--- | :--- | :--- | :--- |
| `.filter("album_id", "=", none)` | `"album_id" IS NULL` | `[]` | In SQL, `col = NULL` is always unknown; translating to `IS NULL` matches user intent |
| `.filter("album_id", "!=", none)` | `"album_id" IS NOT NULL` | `[]` | Mirrors `= none` |
| `.filter("id", "in", [])` | `1 = 0` | `[]` | Avoids SQLite syntax error on empty `IN ()` and returns 0 rows cleanly |
| `.filter("label", "contains", "100%_a\\b")` | `"label" LIKE ? ESCAPE '\'` | `["%100\\%\\_a\\\\b%"]` | `_escape_like` escapes `\`, `%`, and `_` so user strings match literally |
| `.filter("label", "startswith", "100%_")` | `"label" LIKE ? ESCAPE '\'` | `["100\\%\\_%"]` | Literal prefix match; can use a B-tree index when `LIKE` is case-sensitive or prefix-anchored |
| `.exclude("status", "=", 2)` | `NOT ("status" = ?)` | `[2]` | Wraps the compiled predicate in `NOT (...)` |
| `.offset(20)` without `.limit(...)` | `... LIMIT -1 OFFSET 20;` | `[]` | SQLite syntax requires a `LIMIT` clause whenever `OFFSET` is present |

## Execution Routing and Lazy Column Metadata

When a read terminator executes:

1. `QuerySet` calls `build_select_sql()` (or builds `SELECT COUNT(*)` / `SELECT 1 ... LIMIT 1`) and passes `sql` + `params` to `db.driver.query_sync(...)` inside an `async` worker task.
2. `SqliteDriver.query_sync` prepares the statement (`kdb_prepare`). On a file-backed database outside `db.atomic()`, the native pool routes the `SELECT` to a round-robin WAL reader slot after confirming `sqlite3_stmt_readonly != 0`.
3. `query_sync` reads `kdb_column_count` and `kdb_column_name` **after the first `SQLITE_ROW`** from `kdb_step`. Doing this lazily after stepping ensures that if SQLite automatically reprepares a reader statement after a concurrent `ALTER TABLE` (`SQLITE_SCHEMA`), the returned row dictionaries reflect the fresh schema.

## Result Hydration vs. Lean Projections

KiranaDB offers two distinct result shapes depending on which terminator you call:

| Terminator | Underlying Method | Behavior | Best For |
| :--- | :--- | :--- | :--- |
| `.all()`, `.first()`, `.by_pk()` | `spec.hydrate(row)` -> `spec.decode_row(row, false)` | Decodes every field with `from_db`, fills defaults for any missing columns, and wraps the dict in a `Record` with `.get()`, `.set()`, `.pk()`, `.save()`, `.delete()`. | Entity workflows where you inspect and later save or delete records |
| `.values()` (without `.select()`) | `spec.decode_row(row, false)` | Decodes all model columns into plain `dict` objects without `Record` wrapper overhead. | JSON responses, bulk exports, read-only tables |
| `.select(cols).values()` | `spec.decode_row(row, true)` | Fetches only the listed columns from SQLite and decodes **only keys present in the returned row**—unselected columns are absent and never populated with synthetic defaults. | High-speed UI lists and grids skipping heavy `JsonField` or `BlobField` columns |

## Related Pages

- [How to Write Complex Queries](../how-to/write-complex-queries.md)
- [QuerySet API Reference](../reference/queryset-api.md)
- [Architecture and the Embedded SQLite 3.55.0 Engine](architecture-and-sqlite-engine.md)
