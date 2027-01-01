# QuerySet, CRUD, Transactions & Raw SQL

KiranaDB's `QuerySet` is an **immutable, lazy, chainable** query builder built for **pure-async KiranaLang**. Chaining methods (`filter`, `where_eq`, `exclude`, `order_by`, `limit`, `offset`, `select`) validate fields and operators eagerly in memory without touching SQLite; SQL is compiled and dispatched to the WAL pool only when you `await` a terminator (`all`, `values`, `first`, `by_pk`, `count`, `exists`, `create`, `bulk_create`, `update`, `bulk_update`, `delete`).

```mermaid
flowchart LR
    Base["db.objects(Photo)"] -->|"filter / exclude / order_by"| Clone["Cloned QuerySet (Immutable)"]
    Clone -->|"limit / offset / select"| Compile["build_select_sql()"]
    Compile -->|"all / values / first / count / exists"| Readers["WAL Reader Pool (Concurrent)"]
    Clone -->|"create / bulk_create / update / delete"| Writer["Serialized WAL Writer"]
    Readers --> Hydrate["ModelSpec.hydrate() / decode_row()"]
```

---

## 1. Strict Allowlisted Lookup Operators (`queryset.krn`)

Every `.filter(field, op, value)` and `.exclude(field, op, value)` call validates:
1. `field` is declared on the `ModelSpec` (raises `"QuerySet unknown field '...'"` otherwise).
2. `op` (trimmed, case-insensitive) belongs to KiranaDB's **strict operator allowlist** — any unrecognized operator or SQL injection payload raises `"QuerySet invalid operator '...'"` immediately.
3. All identifiers are quoted through `quote_ident`, and all operand values are bound via `?` placeholders after `field.to_db(value)` conversion.

| Allowed `op` | Example | Compiled SQL Fragment | Bound Params | Edge-Case Behavior |
| :--- | :--- | :--- | :--- | :--- |
| `"="` | `.filter("status", "=", 1)` | `"status" = ?` | `[1]` | `value = none` compiles to `"status" IS NULL` |
| `"!="` | `.filter("status", "!=", 2)` | `"status" != ?` | `[2]` | `value = none` compiles to `"status" IS NOT NULL` |
| `"<"` | `.filter("sharpness", "<", 0.5)` | `"sharpness" < ?` | `[0.5]` | Standard comparison |
| `"<="` | `.filter("rating", "<=", 3)` | `"rating" <= ?` | `[3]` | Standard comparison |
| `">"` | `.filter("captured_at", ">", ts)` | `"captured_at" > ?` | `[ts]` | Standard comparison |
| `">="` | `.filter("sharpness", ">=", 0.85)` | `"sharpness" >= ?` | `[0.85]` | Standard comparison |
| `"like"` | `.filter("path", "like", "%.CR3")` | `"path" LIKE ?` | `["%.CR3"]` | Caller-controlled SQL `LIKE` pattern |
| `"isnull"` | `.filter("album_id", "isnull", true)` | `"album_id" IS NULL` | `[]` | `true` → `IS NULL`, `false` → `IS NOT NULL` |
| `"in"` | `.filter("id", "in", ["p1", "p2"])` | `"id" IN (?, ?)` | `["p1", "p2"]` | Empty list `[]` safely compiles to `1 = 0` |
| `"contains"` | `.filter("path", "contains", "100%_a\\b")` | `"path" LIKE ? ESCAPE '\'` | `["%100\\%\\_a\\\\b%"]` | **Wildcard-safe**: escapes `\`, `%`, and `_` automatically |
| `"startswith"` | `.filter("path", "startswith", "100%_")` | `"path" LIKE ? ESCAPE '\'` | `["100\\%\\_%"]` | **Wildcard-safe** prefix match (can use B-tree index) |

---

## 2. Immutable Chaining & Projection

Every builder method returns a new `QuerySet` clone, leaving the original untouched so you can derive multiple concurrent queries from one shared base filter:

| Method | Signature | Behavior |
| :--- | :--- | :--- |
| `.filter(...)` | `filter(field: str, op: str, value) -> QuerySet` | Adds an `AND`-ed `WHERE` predicate after validating `field` and `op`. |
| `.where_eq(...)` | `where_eq(pairs: dict) -> QuerySet` | Chains `.filter(k, "=", pairs[k])` for every key in `pairs`. |
| `.exclude(...)` | `exclude(field: str, op: str, value) -> QuerySet` | Adds a negated `NOT (<expr>)` predicate. |
| `.order_by(...)` | `order_by(field_spec: str) -> QuerySet` | Appends `ASC` (`"col"`) or `DESC` (`"-col"`) ordering after validating the field. |
| `.limit(n)` | `limit(n: int) -> QuerySet` | Caps returned rows (`LIMIT n`). |
| `.offset(n)` | `offset(n: int) -> QuerySet` | Skips the first `n` rows (`LIMIT -1 OFFSET n` if no explicit limit). |
| `.select(cols)` | `select(cols: list) -> QuerySet` | Projects only the specified columns. **Validates every column against `spec.has_field`** (raises `"QuerySet select unknown field '...'"` on unknown names or injection attempts). |
| `.build_where()` / `.build_select_sql()` | `-> dict` | Returns `{"sql": str, "params": list}` without executing SQL. |

### Partial Projections: `.select(cols).values()`

When you project a subset of columns and call `.values()`, KiranaDB decodes **only the selected columns** (using `ModelSpec.decode_row(row, only_present=true)`) — unselected columns are **not** hydrated with fake defaults:

```kirana
# Returns [{"id": "p1", "filename": "IMG_001.CR3", "starred": true}, ...]
# Notice: "starred" is decoded as bool, and unselected fields like "edits" are absent!
rows = await db.objects(Photo).select(["id", "filename", "starred"]).values()
```

---

## 3. Terminal Read Queries

All read terminators execute asynchronously and auto-route to the concurrent WAL reader pool (unless called through a `db.atomic()` transaction handle):

| Method | Return Type (`await`) | SQL Executed |
| :--- | :--- | :--- |
| `await qs.all()` | `list[Record]` | `SELECT ... FROM "<table>" ...;` hydrated into `Record` objects |
| `await qs.values()` | `list[dict]` | `SELECT ...` decoded into plain Kirana dicts (exact keys when `.select()` is used) |
| `await qs.first()` | `Record \| none` | Same as `.limit(1).all()`, returning first `Record` or `none` |
| `await qs.by_pk(pk_val)` | `Record` | Fetches by `spec.pk_name = pk_val`; raises `"DoesNotExist: <table> pk=<val>"` if missing |
| `await qs.count()` | `int` | `SELECT COUNT(*) AS cnt FROM "<table>" WHERE ...;` |
| `await qs.exists()` | `bool` | Fast short-circuit `SELECT 1 AS ok FROM "<table>" WHERE ... LIMIT 1;` |

```kirana
# Fan out independent reads in parallel across the WAL reader pool
base = db.objects(Photo).where_eq({"status": 1})
t_any   = base.exists()
t_count = base.count()
t_top   = base.order_by("-sharpness").limit(20).all()

if await t_any:
    print("Total keepers:", await t_count, "| Top:", (await t_top)[0].get("filename"))
```

---

## 4. Terminal Write Mutations

| Method | Return Type (`await`) | Behavior |
| :--- | :--- | :--- |
| `await qs.create(data)` | `Record` | Validates required fields, applies defaults, supports omitted `INTEGER PRIMARY KEY`, inserts row, and returns populated `Record`. |
| `await qs.bulk_create(rows)` | `int` | **Validates every row** with `spec.prepare_insert(row)`, computes the **union of insertable columns** across all rows in model field order, and executes all inserts inside a single atomic `TxHandle` transaction. Returns `0` if `rows` is empty. |
| `await qs.update(patch)` | `int` | Updates all matching rows with validated `patch` fields; returns affected row count (`changes`). |
| `await qs.bulk_update(pks, patch)` | `int` | Applies `patch` where `pk IN (...)`; returns affected row count (`0` if `pks` is empty). |
| `await qs.delete()` | `int` | Deletes all matching rows; returns deleted row count (`changes`). |

> [!WARNING]
> Calling `await db.objects(Photo).delete()` or `.update(...)` with no `.filter(...)` applies to **every row** in the table.

---

## 5. Active-Record `Record` API (`kiranadb.model`)

Every record returned by `all()`, `first()`, `by_pk()`, or `create()` is an active `Record` instance (importable directly from `kiranadb.model` when constructing new records in memory):

| Method | Async? | Returns | Behavior |
| :--- | :---: | :--- | :--- |
| `rec.get(name, fallback=none)` | Sync | Field value | Reads `rec.data[name]` or returns `fallback`. |
| `rec.set(name, value)` | Sync | `Record` (`self`) | Validates `spec.has_field(name)` and updates `rec.data[name]`. |
| `rec.pk()` | Sync | PK value / `none` | Reads `rec.data.get(spec.pk_name)`. |
| `rec.to_dict()` | Sync | `dict` | Shallow copy of `rec.data`. |
| `await rec.save(db)` | Async | `Record` (`self`) | Runs `UPDATE` if PK matches an existing row (or idempotent existence check for PK-only models), otherwise `INSERT` (populating `last_rowid` for omitted `INTEGER` PKs). |
| `await rec.delete(db)` | Async | `int` | Deletes by primary key (`0` if PK is `none`, otherwise affected row count). |

```kirana
from kiranadb.model import Record

# Load, mutate, and save
photo = await db.objects(Photo).by_pk("p1")
photo.set("status", 1).set("starred", true)
await photo.save(db)

# Construct a new Record (even on a PK-only table!) and persist it
tag = Record(Tag, {"id": "featured"})
await tag.save(db)
```

---

## 6. Atomic Transactions with Read-Your-Own-Writes (`db.atomic(fn)`)

`await db.atomic(fn)` acquires an exclusive **tokenized `TxHandle`** (`kdb_tx_begin`), executes `BEGIN IMMEDIATE;`, passes a transaction-scoped `tx_db` into `fn(tx_db)`, commits on normal return, and rolls back automatically if `fn(tx_db)` raises any exception.

### Guarantees Inside `db.atomic(fn)`

- **Read-your-own-writes even with `readers > 0` on disk**: Every `SELECT` executed through `tx_db` (whether via `tx_db.driver.query_sync(...)` or `tx_db.objects(...)`) routes to `pool.writer` and immediately observes uncommitted writes made earlier in the same transaction.
- **M:N cooperative scheduler safe**: Because ownership is tracked by `TxHandle`'s unique `tx_id` token rather than OS thread ID alone, KiranaLang's cooperative task scheduler can migrate `fn(tx_db)` across worker threads mid-transaction without deadlocking.
- **Non-blocking outer readers & serialized outer writers**: Concurrent reads on the outer `db` continue reading the last committed WAL snapshot in parallel via the reader pool, while concurrent writes on the outer `db` wait cleanly on `tx_mutex` until `fn(tx_db)` commits or rolls back.
- **Automatic rollback & handle invalidation**: On exception, `tx_db` rolls back, releases writer exclusivity, frees the native `TxHandle`, marks `tx_db.driver.closed = true`, and re-raises the original exception cleanly.

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, TextField, IntField

Account = define_model("accounts", {
    "id": TextField(primary_key=true),
    "balance": IntField(default=0)
})

Ledger = define_model("ledger", {
    "id": IntField(primary_key=true),
    "from_id": TextField(),
    "to_id": TextField(),
    "amount": IntField()
})

db = await open_db("bank.db", readers=4)
try:
    await db.auto_migrate([Account, Ledger])
    await db.objects(Account).create({"id": "alice", "balance": 1000})
    await db.objects(Account).create({"id": "bob", "balance": 250})

    def transfer(tx_db):
        res = tx_db.driver.execute_sync(
            'UPDATE "accounts" SET "balance" = "balance" - ? WHERE "id" = ? AND "balance" >= ?;',
            [300, "alice", 300]
        )
        if res["changes"] == 0:
            raise "Insufficient funds"

        tx_db.driver.execute_sync(
            'UPDATE "accounts" SET "balance" = "balance" + ? WHERE "id" = ?;',
            [300, "bob"]
        )
        tx_db.driver.execute_sync(
            'INSERT INTO "ledger" ("from_id", "to_id", "amount") VALUES (?, ?, ?);',
            ["alice", "bob", 300]
        )

        # Read-your-own-writes: immediately sees Alice's uncommitted balance (700) on disk!
        rows = tx_db.driver.query_sync('SELECT "balance" FROM "accounts" WHERE "id" = ?;', ["alice"])
        return rows[0]["balance"]

    new_balance = await db.atomic(transfer)
    print("Alice post-transfer balance:", new_balance) # 700
finally:
    await db.close()
```

---

## 7. Raw Parameterized SQL, Writable CTEs, JSON1 & FTS5

Drop down to parameterized raw SQL on the exact same `Database` whenever you need multi-table `JOIN`s, window functions, writable CTEs, JSON1 queries, or **FTS5** full-text search:

| Method | Pool Route | Returns (`await`) |
| :--- | :--- | :--- |
| `await db.query(sql, params=none)` | WAL Readers (verified via `sqlite3_stmt_readonly`) | `list[dict]` |
| `await db.fetch_one(sql, params=none)` | WAL Readers | `dict \| none` |
| `await db.execute(sql, params=none)` | Writer (atomic `kdb_stmt_changes` / `last_insert_rowid`) | `{"changes": int, "last_rowid": int}` |
| `await db.execute_many(sql, param_rows)` | Writer (`TxHandle` batch transaction) | `int` (rows executed) |
| `await db.exec(sql)` | Writer | `int` (`0` on success) |

Writable CTEs (`WITH ... INSERT/UPDATE/DELETE`) and statements with leading `--` or `/* ... */` SQL comments are automatically detected and routed to the writer connection:

```kirana
# Writable CTE with leading comment routes automatically to writer
await db.execute(
    "-- backfill batch\nWITH src(id, name) AS (SELECT 'a1', 'Mysore Heritage') "
    + 'INSERT INTO "albums" ("id", "name") SELECT id, name FROM src;',
    none
)

# Built-in SQLite FTS5 full-text search with BM25 ranking
await db.exec('CREATE VIRTUAL TABLE IF NOT EXISTS photos_fts USING fts5(photo_id UNINDEXED, caption);')
hits = await db.query(
    'SELECT photo_id, caption, bm25(photos_fts) AS rank '
    + 'FROM photos_fts WHERE photos_fts MATCH ? ORDER BY rank LIMIT 10;',
    ["palace"]
)
```

---

## Next Steps

- [Auto-Migrations Internals](auto-migrations-internals.md)
- [BlobCache & Performance Tuning](blob-cache-and-performance.md)
