# QuerySet API Reference

Complete reference for every KiranaDB QuerySet builder method, allowlisted lookup operator, SQL compilation helper, and async read/write terminator.

Obtain a `QuerySet` from an open `Database` handle via `db.objects(ModelSpec)`. All builder methods are synchronous and immutable (returning a cloned `QuerySet`); all execution terminators return async tasks resolved with `await`.

```kirana
from kiranadb.queryset import QuerySet
```

## Constructor & Attributes

```kirana
QuerySet(
    db,
    spec: ModelSpec,
    wheres: list = none,
    orders: list = none,
    lim: int = -1,
    off: int = 0,
    select_cols: list = none
)
```

| Attribute | Type | Description |
| :--- | :--- | :--- |
| `db` | `Database` | Bound database handle exposing `.driver` |
| `spec` | `ModelSpec` | Target table schema descriptor |
| `wheres` | `list[dict]` | Accumulated predicates (`{"field", "op", "val", "neg"}`) |
| `orders` | `list[str]` | Accumulated SQL `ORDER BY` fragments (`'"col" ASC'` / `'"col" DESC'`) |
| `limit_val` | `int` | Row limit (`-1` means unlimited) |
| `offset_val` | `int` | Number of leading rows to skip (`0` means no offset) |
| `select_cols` | `list[str]` | Validated projection columns (`[]` selects `*`) |

## Immutable Builder Methods

Every builder method validates inputs eagerly and returns a new `QuerySet` clone without mutating `self`.

| Method | Signature | Validation / Errors | Behavior |
| :--- | :--- | :--- | :--- |
| `filter` | `filter(field: str, op: str, value) -> QuerySet` | Raises `"QuerySet unknown field '...'"` or `"QuerySet invalid operator '...'"` | Appends a positive `AND`-ed `WHERE` predicate |
| `where_eq` | `where_eq(pairs: dict) -> QuerySet` | Same as `filter` for every key in `pairs` | Chains `.filter(k, "=", pairs[k])` for all entries |
| `exclude` | `exclude(field: str, op: str, value) -> QuerySet` | Same as `filter` | Appends a negated `NOT (<expr>)` `WHERE` predicate |
| `order_by` | `order_by(field_spec: str) -> QuerySet` | Raises `"QuerySet order_by unknown field '...'"` | Appends `"col" ASC` (or `"col" DESC` when prefixed with `"-"`) |
| `limit` | `limit(n: int) -> QuerySet` | — | Sets `LIMIT n` (`-1` clears limit) |
| `offset` | `offset(n: int) -> QuerySet` | — | Sets `OFFSET n` (emits `LIMIT -1 OFFSET n` if no `limit` is set) |
| `select` | `select(cols: list) -> QuerySet` | Raises `"QuerySet select unknown field '...'"` | Projects only the listed columns instead of `*` |

## Allowlisted Lookup Operators

Operators are trimmed and lowercased before checking against `_validate_op(op)`. Any string outside this table raises `"QuerySet invalid operator '<op>'"`.

| Operator | Example | Compiled SQL Fragment | Bound Params | Edge-Case Notes |
| :--- | :--- | :--- | :--- | :--- |
| `"="` | `.filter("status", "=", 1)` | `"status" = ?` | `[1]` | `value is none` compiles to `"status" IS NULL` (no param) |
| `"!="` | `.filter("status", "!=", 2)` | `"status" != ?` | `[2]` | `value is none` compiles to `"status" IS NOT NULL` (no param) |
| `"<"` | `.filter("sharpness", "<", 0.5)` | `"sharpness" < ?` | `[0.5]` | Encodes `value` via `field.to_db` |
| `"<="` | `.filter("rating", "<=", 3)` | `"rating" <= ?` | `[3]` | Encodes `value` via `field.to_db` |
| `">"` | `.filter("captured_at", ">", ts)` | `"captured_at" > ?` | `[ts]` | Encodes `value` via `field.to_db` |
| `">="` | `.filter("sharpness", ">=", 0.85)` | `"sharpness" >= ?` | `[0.85]` | Encodes `value` via `field.to_db` |
| `"like"` | `.filter("path", "like", "%.CR3")` | `"path" LIKE ?` | `["%.CR3"]` | Caller supplies SQL `%` / `_` wildcards |
| `"isnull"` | `.filter("album_id", "isnull", true)` | `"album_id" IS NULL` | `[]` | Truthy `value` -> `IS NULL`; falsy `value` -> `IS NOT NULL` |
| `"in"` | `.filter("id", "in", ["p1", "p2"])` | `"id" IN (?, ?)` | `["p1", "p2"]` | Empty list `[]` compiles safely to `1 = 0` |
| `"contains"` | `.filter("label", "contains", "100%_")` | `"label" LIKE ? ESCAPE '\'` | `["%100\\%\\_%"]` | Escapes `\`, `%`, and `_` so input matches literally |
| `"startswith"` | `.filter("label", "startswith", "100%_")` | `"label" LIKE ? ESCAPE '\'` | `["100\\%\\_%"]` | Escapes `\`, `%`, and `_` for literal prefix match |

## SQL Compilation Helpers (Synchronous, No I/O)

| Method | Return Type | Description |
| :--- | :--- | :--- |
| `build_where()` | `{"sql": str, "params": list}` | Returns `{"sql": "", "params": []}` when unfiltered, or `{"sql": " WHERE ...", "params": [...]}` |
| `build_select_sql()` | `{"sql": str, "params": list}` | Compiles the full `;`-terminated `SELECT` query (projection, `WHERE`, `ORDER BY`, `LIMIT`, `OFFSET`) |

## Async Read Terminators

All read terminators execute on background worker threads and route automatically to the WAL reader pool unless called on a `db.atomic()` transaction handle.

| Method | Signature | `await` Return Type | SQL & Behavior |
| :--- | :--- | :--- | :--- |
| `all` | `await qs.all()` | `list[Record]` | Runs `build_select_sql()` and hydrates every row via `spec.hydrate(row)` |
| `values` | `await qs.values()` | `list[dict]` | Runs `build_select_sql()` and decodes via `spec.decode_row(row, only_present = select_cols.length() > 0)` |
| `first` | `await qs.first()` | `Record \| none` | Clones with `.limit(1)` and returns the first hydrated `Record`, or `none` |
| `by_pk` | `await qs.by_pk(pk_val)` | `Record` | Filters `spec.pk_name = pk_val` with `LIMIT 1`; raises `"DoesNotExist: <table> pk=<val>"` if absent |
| `count` | `await qs.count()` | `int` | Executes `SELECT COUNT(*) AS cnt FROM "<table>" <where>;` (ignores `limit`, `offset`, `order_by`, `select`) |
| `exists` | `await qs.exists()` | `bool` | Executes `SELECT 1 AS ok FROM "<table>" <where> LIMIT 1;` and returns `rows.length() > 0` |

## Async Write Terminators

All write terminators execute on the serialized WAL writer connection.

| Method | Signature | `await` Return Type | Behavior & Edge Cases |
| :--- | :--- | :--- | :--- |
| `create` | `await qs.create(data: dict)` | `Record` | Validates with `spec.prepare_insert(data)`, executes `INSERT` (or `INSERT INTO "t" DEFAULT VALUES;` if no columns), populates `pk()` from `last_rowid` for omitted `INTEGER` PKs, and returns a `Record` with model defaults merged |
| `bulk_create` | `await qs.bulk_create(rows: list)` | `int` | Returns `0` for empty `rows`; validates **every** row via `spec.prepare_insert`, computes the union of insertable columns in model field order, and executes all inserts via `execute_many_sync` in one atomic `TxHandle` transaction |
| `update` | `await qs.update(patch: dict)` | `int` | Validates every key in `patch` (raises `"QuerySet update unknown field '<k>'"`), returns `0` if `patch` is empty, otherwise runs `UPDATE "<table>" SET ... <where>;` and returns affected row count (`changes`) |
| `bulk_update` | `await qs.bulk_update(pks: list, patch: dict)` | `int` | Returns `0` if `pks` is empty; otherwise chains `.filter(spec.pk_name, "in", pks)` and calls `_qs_update_sync` |
| `delete` | `await qs.delete()` | `int` | Runs `DELETE FROM "<table>" <where>;` and returns deleted row count (`changes`) |

## Related References

- [Models and Fields Reference](models-and-fields.md)
- [BlobCache and Driver API Reference](blob-cache-and-driver-api.md)
- [QuerySet Evaluation Model](../topics/queryset-evaluation-model.md)
