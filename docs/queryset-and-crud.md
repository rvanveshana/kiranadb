# QuerySet, CRUD, Transactions & Raw SQL

KiranaDB's `QuerySet` is an **immutable, lazy, chainable** query builder inspired by Django ORM and built from the ground up for **pure-async KiranaLang**. Chaining methods (`filter`, `where_eq`, `exclude`, `order_by`, `limit`, `offset`, `select`) never touch the database; SQL is compiled and dispatched to the WAL pool only when you `await` a terminal method (`all`, `values`, `first`, `by_pk`, `count`, `exists`, `create`, `bulk_create`, `update`, `bulk_update`, `delete`).

```mermaid
flowchart LR
    Base["db.objects(Photo)"] -->|"filter / exclude / order_by"| Clone["Cloned QuerySet (Immutable)"]
    Clone -->|"limit / offset / select"| Compile["build_select_sql()"]
    Compile -->|"all / first / count / exists"| Readers["WAL Reader Pool (Concurrent)"]
    Clone -->|"create / update / delete"| Writer["Serialized WAL Writer"]
    Readers --> Hydrate["ModelSpec.hydrate() -> Record"]
```

---

## 1. Lookup Operators Reference (`queryset.krn`)

Every `.filter(field, op, value)` and `.exclude(field, op, value)` predicate validates that `field` exists on the `ModelSpec`, encodes `value` through the field's `to_db(...)` converter (e.g., `bool` → `0`/`1`, `json` → JSON text), and binds parameters using `?` placeholders to prevent SQL injection.

Operators are matched case-insensitively (`op.lower()`). Here is the complete catalog of supported lookup operators in `queryset.krn`:

| Operator (`op`) | Example Call | Compiled SQL Fragment | Bound Parameters | Special / Edge-Case Behavior |
| :--- | :--- | :--- | :--- | :--- |
| `"="` | `.filter("status", "=", 1)` | `"status" = ?` | `[1]` | If `value` is `none`, compiles to `"status" IS NULL` with no bound parameter! |
| `"!="` | `.filter("status", "!=", 2)` | `"status" != ?` | `[2]` | If `value` is `none`, compiles to `"status" IS NOT NULL` with no bound parameter! |
| `"<"` | `.filter("sharpness", "<", 0.5)` | `"sharpness" < ?` | `[0.5]` | Standard SQLite comparison |
| `"<="` | `.filter("rating", "<=", 3)` | `"rating" <= ?` | `[3]` | Standard SQLite comparison |
| `">"` | `.filter("captured_at", ">", ts)` | `"captured_at" > ?` | `[ts]` | Standard SQLite comparison |
| `">="` | `.filter("sharpness", ">=", 0.85)` | `"sharpness" >= ?` | `[0.85]` | Standard SQLite comparison |
| `"isnull"` | `.filter("album_id", "isnull", true)` | `"album_id" IS NULL` | `[]` | Pass `true` for `IS NULL`, `false` for `IS NOT NULL` |
| `"in"` | `.filter("id", "in", ["p1", "p2"])` | `"id" IN (?, ?)` | `["p1", "p2"]` | **Empty list safe**: `[]` compiles to `1 = 0` (matches 0 rows without SQL syntax error!) |
| `"contains"` | `.filter("path", "contains", ".ARW")` | `"path" LIKE ?` | `["%.ARW%"]` | Substring match (SQLite `LIKE` is ASCII case-insensitive by default) |
| `"startswith"` | `.filter("path", "startswith", "/shoot/")` | `"path" LIKE ?` | `["/shoot/%"]` | Prefix match (can leverage a B-tree index on `TEXT` columns) |

> [!NOTE]
> **Direct SQLite binary operators:** Any other comparison operator string passed to `filter` (such as `"LIKE"` or `"GLOB"` for case-sensitive globbing like `*.CR3`) passes through to `"col" <op> ?` with a safely bound parameter. Stick to the ten operators above for portable, self-documenting queries.

---

## 2. Chaining Methods (Immutable & Lazy)

Every chainable method returns a **brand-new `QuerySet` clone**, leaving the original `QuerySet` untouched. This makes it safe to build reusable base queries and fan out multiple derived queries concurrently.

| Method | Signature | Behavior |
| :--- | :--- | :--- |
| `.filter(...)` | `filter(field: str, op: str, value) -> QuerySet` | Appends a positive `WHERE` predicate (`AND`-ed with prior filters). Raises `"QuerySet unknown field '...'"` if `field` is not on the model. |
| `.where_eq(...)` | `where_eq(pairs: dict) -> QuerySet` | Convenience shorthand that chains `.filter(k, "=", pairs[k])` for every key in `pairs`. |
| `.exclude(...)` | `exclude(field: str, op: str, value) -> QuerySet` | Appends a negated `NOT (<expr>)` predicate. |
| `.order_by(...)` | `order_by(field_spec: str) -> QuerySet` | Appends an `ORDER BY` term. Use `"col"` for `ASC` or `"-col"` for `DESC`. Chain multiple `.order_by(...)` calls for multi-column sorting. |
| `.limit(...)` | `limit(n: int) -> QuerySet` | Caps returned rows (`LIMIT n`). |
| `.offset(...)` | `offset(n: int) -> QuerySet` | Skips the first `n` matching rows (`OFFSET n`). If `offset(n)` is used without `limit()`, compiles valid SQLite `LIMIT -1 OFFSET n`. |
| `.select(...)` | `select(cols: list) -> QuerySet` | Projects only the specified column names instead of `SELECT *`. |
| `.build_where()` | `build_where() -> dict` | Introspection helper returning `{"sql": " WHERE ...", "params": [...]}` (or `{"sql": "", "params": []}`). |
| `.build_select_sql()` | `build_select_sql() -> dict` | Introspection helper returning the exact compiled `{"sql": "SELECT ...;", "params": [...]}` without executing it. |

### Chaining & Base-Query Reuse Example

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, TextField, IntField, FloatField, BoolField

Photo = define_model("photos", {
    "id": TextField(primary_key=true),
    "album_id": TextField(nullable=true, index=true),
    "path": TextField(unique=true),
    "status": IntField(default=0, index=true),
    "sharpness": FloatField(default=0.0, index=true),
    "favorite": BoolField(default=false, index=true)
})

db = await open_db(":memory:", readers=2)
await db.auto_migrate([Photo])

await db.objects(Photo).bulk_create([
    {"id": "p1", "album_id": "alb_1", "path": "/shoot/IMG_001.CR3", "status": 1, "sharpness": 0.95, "favorite": true},
    {"id": "p2", "album_id": "alb_1", "path": "/shoot/IMG_002.CR3", "status": 1, "sharpness": 0.82, "favorite": false},
    {"id": "p3", "album_id": "alb_1", "path": "/shoot/IMG_003.ARW", "status": 2, "sharpness": 0.30, "favorite": false},
    {"id": "p4", "album_id": none,    "path": "/shoot/IMG_004.ARW", "status": 1, "sharpness": 0.88, "favorite": true}
])

# Reusable immutable base QuerySet (no SQL executed yet!)
keepers_qs = db.objects(Photo).where_eq({"status": 1}).order_by("-favorite").order_by("-sharpness")

# Inspect generated SQL before executing
compiled = keepers_qs.limit(2).offset(0).build_select_sql()
print("SQL:", compiled["sql"])
print("Params:", compiled["params"])

# Derive multiple independent queries concurrently from the same base QuerySet
t_page1   = keepers_qs.limit(2).offset(0).all()
t_arw     = keepers_qs.filter("path", "contains", ".ARW").all()
t_orphans = keepers_qs.filter("album_id", "isnull", true).count()
t_not_rej = db.objects(Photo).exclude("status", "=", 2).count()

page1 = await t_page1
print("Page 1 top pick:", page1[0].pk(), page1[0].get("sharpness"))
print("ARW keepers:", (await t_arw).length())
print("Orphan keepers:", await t_orphans)
print("Non-rejected total:", await t_not_rej)

await db.close()
```

### Important Edge Cases on `exclude()` and `select()`

- **SQLite `NULL` semantics with `exclude()`**: `.exclude("album_id", "=", "alb_1")` generates `NOT ("album_id" = ?)`. In SQL three-valued logic, rows where `album_id` is `NULL` evaluate to `UNKNOWN` (not `TRUE`), so `NULL` rows are **excluded** as well. To include `NULL` rows, filter explicitly or use raw SQL `WHERE album_id IS NULL OR album_id != ?`.
- **Partial projection with `.select(cols)`**: When you call `.select(["id", "path"]).all()`, SQLite returns only `id` and `path`, saving memory and I/O (especially when skipping large `BlobField` or `JsonField` columns). During `ModelSpec.hydrate(row)`, any model field *not* in `cols` is filled with its declared `field.default` on the returned `Record`—so avoid calling `rec.save(db)` on partially selected records, or you would overwrite unprojected columns with their defaults!

---

## 3. Terminal Read Queries

All terminal read methods are pure-async and automatically dispatch onto the concurrent WAL reader pool.

| Terminal Method | Return Type (`await`) | Description |
| :--- | :--- | :--- |
| `await qs.all()` | `list[Record]` | Executes the compiled `SELECT` and hydrates every row into a `Record`. |
| `await qs.values()` | `list[dict]` | Executes the query and converts every hydrated `Record` into a plain Kirana `dict` (`rec.to_dict()`). Ideal for JSON API responses or serialization. |
| `await qs.first()` | `Record \| none` | Clones the query with `.limit(1)` and returns the first `Record`, or `none` if no rows match. |
| `await qs.by_pk(pk_val)` | `Record` | Fetches the single record where `pk_name = pk_val`. **Raises `"DoesNotExist: <table> pk=<pk_val>"`** if not found! |
| `await qs.count()` | `int` | Runs `SELECT COUNT(*) AS cnt FROM "<table>" WHERE ...;` and returns the integer count. |
| `await qs.exists()` | `bool` | Returns `true` if at least one row matches the current `WHERE` filters, otherwise `false`. |

### Handling `by_pk()` vs `first()`

Use `by_pk(id)` when a missing row is an exceptional condition; use `filter(pk, "=", id).first()` when absence is normal:

```kirana
# Pattern 1: Strict lookup with DoesNotExist handling
try:
    photo = await db.objects(Photo).by_pk("p_999")
    print("Found:", photo.get("path"))
except err:
    if str(err).find("DoesNotExist:") == 0:
        print("Photo p_999 does not exist.")
    else:
        raise err

# Pattern 2: Nullable lookup without exceptions
maybe_photo = await db.objects(Photo).filter("id", "=", "p_999").first()
if maybe_photo is none:
    print("Graceful miss -> none")

# Pattern 3: Plain dictionaries for JSON export
rows_as_dicts = await db.objects(Photo).select(["id", "path", "sharpness"]).values()
```

---

## 4. Terminal Write Mutations

All write terminators serialize cleanly on the WAL writer connection without blocking concurrent readers.

| Method | Signature | Return Value (`await`) | Description |
| :--- | :--- | :--- | :--- |
| `create` | `create(data: dict)` | `Record` | Validates required fields, applies defaults, encodes via `to_db`, runs `INSERT`, and returns the new `Record` (with `last_rowid` populated if PK is `auto_increment`). |
| `bulk_create` | `bulk_create(rows: list)` | `int` | Inserts all rows inside a **single `BEGIN IMMEDIATE` / `COMMIT` transaction** reusing one prepared statement (`execute_many_sync`). Returns `0` if `rows` is empty, otherwise the number of inserted rows. |
| `update` | `update(patch: dict)` | `int` | Updates all rows matching the current `WHERE` clause with values from `patch`. Returns affected row count (`changes`), or `0` if `patch` is empty. Raises on unknown field names. |
| `bulk_update` | `bulk_update(pks: list, patch: dict)` | `int` | Applies `patch` to all rows whose primary key is in `pks` (`WHERE pk IN (?, ...)`). Returns `0` if `pks` is empty. |
| `delete` | `delete()` | `int` | Deletes all rows matching the current `WHERE` clause and returns the deleted row count (`changes`). |

### Write Mutation Examples & Caveats

```kirana
# 1. Single insert
p = await db.objects(Photo).create({
    "id": "p10",
    "path": "/shoot/IMG_0010.CR3",
    "status": 0
})

# 2. High-speed transactional bulk insert
inserted = await db.objects(Photo).bulk_create([
    {"id": "p11", "path": "/shoot/IMG_0011.CR3", "status": 0, "sharpness": 0.78},
    {"id": "p12", "path": "/shoot/IMG_0012.CR3", "status": 0, "sharpness": 0.91},
    {"id": "p13", "path": "/shoot/IMG_0013.CR3", "status": 0, "sharpness": 0.44}
])
print("Bulk inserted:", inserted)

# 3. Filtered update
promoted = await db.objects(Photo).filter("sharpness", ">=", 0.75).update({
    "status": 1,
    "favorite": true
})
print("Promoted rows:", promoted)

# 4. Bulk update by primary key list
rejected = await db.objects(Photo).bulk_update(["p10", "p13"], {"status": 2})
print("Rejected rows:", rejected)

# 5. Filtered delete
removed = await db.objects(Photo).filter("status", "=", 2).delete()
print("Deleted rows:", removed)
```

> [!WARNING]
> **Two critical write caveats:**
> 1. **`bulk_create` column list comes from `rows[0]`**: `bulk_create` prepares one `INSERT` statement using `spec.prepare_insert(rows[0])` and binds those exact columns for every subsequent row (falling back to `f.default` if a later row omits one of those columns). Any extra key present *only* in `rows[1]` (and not in `rows[0]` and not defaulted) will not be in the prepared column list—so keep dictionary keys consistent across rows in a `bulk_create` batch.
> 2. **Unfiltered `.delete()` / `.update()` affects the entire table**: Calling `await db.objects(Photo).delete()` without `.filter(...)` executes `DELETE FROM "photos";` and wipes every row!

---

## 5. Active-Record `Record` API

Every row returned by `all()`, `first()`, `by_pk()`, or `create()` is a `Record` bound to its `ModelSpec`:

| Method | Async? | Return Value | Description |
| :--- | :---: | :--- | :--- |
| `rec.get(name, fallback=none)` | Sync | Field value or `fallback` | Safely reads a decoded field value from `rec.data`. |
| `rec.set(name, value)` | Sync | `Record` (`self`) | Validates `spec.has_field(name)` (raises `"Unknown field '<name>' on model '<table>'"` if invalid), updates `rec.data[name]`, and returns `self` for chaining. |
| `rec.pk()` | Sync | PK value or `none` | Returns `rec.data.get(spec.pk_name)`. |
| `rec.to_dict()` | Sync | `dict` | Returns a shallow copy of all field key-value pairs. |
| `await rec.save(db)` | Async | `Record` (`self`) | Persists changes to `db` (upsert-style `UPDATE` if PK matches an existing row, otherwise `INSERT`). |
| `await rec.delete(db)` | Async | `int` | Deletes the row by primary key (`0` if `rec.pk()` is `none`, otherwise `1`). |

### How `rec.save(db)` Works Under the Hood

1. If `rec.pk()` is not `none`, KiranaDB executes `UPDATE "<table>" SET ... WHERE "<pk>" = ?;`.
2. If `changes > 0`, the row existed and was updated—`save(db)` returns `rec` immediately.
3. If `changes == 0` (or `rec.pk()` is `none`), KiranaDB falls through to `INSERT INTO "<table>" (...) VALUES (...);`. If `pk_val` was `none` and the PK field has `auto_increment=true`, `rec.data[pk_name]` is automatically populated from `res["last_rowid"]`.

```kirana
from kiranadb import Record

# Load, mutate with fluent .set() chaining, and save
photo = await db.objects(Photo).by_pk("p11")
photo.set("status", 1).set("favorite", true)
await photo.save(db)

# Construct a brand-new Record in memory and persist it via save()
fresh = Record(Photo, {"id": "p99", "path": "/shoot/IMG_0099.CR3", "status": 1})
await fresh.save(db)

# Delete active record
deleted_count = await fresh.delete(db)
print("Deleted:", deleted_count) # 1
```

---

## 6. Atomic Transactions (`db.atomic(fn)`)

Wrap multi-statement writes that must succeed or fail together inside `await db.atomic(fn)`. KiranaDB acquires the writer connection with `BEGIN IMMEDIATE;`, invokes `fn(db)`, executes `COMMIT;` on normal return, and automatically executes `ROLLBACK;` before re-raising if `fn(db)` throws any exception.

```mermaid
sequenceDiagram
    participant App as KiranaLang Caller
    participant DB as Database.atomic(fn)
    participant W as SQLite Writer Conn

    App->>DB: await db.atomic(fn)
    DB->>W: BEGIN IMMEDIATE;
    DB->>App: invoke fn(db)
    alt All statements succeed
        App-->>DB: return result
        DB->>W: COMMIT;
        DB-->>App: result
    else Any exception raised
        App-->>DB: raise err
        DB->>W: ROLLBACK;
        DB-->>App: re-raise err
    end
```

### Multi-Table Transaction Example

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, TextField, IntField

Account = define_model("accounts", {
    "id": TextField(primary_key=true),
    "balance": IntField(default=0)
})

Ledger = define_model("ledger", {
    "id": IntField(primary_key=true, auto_increment=true),
    "from_id": TextField(),
    "to_id": TextField(),
    "amount": IntField()
})

db = await open_db(":memory:", readers=1)
await db.auto_migrate([Account, Ledger])

await db.objects(Account).create({"id": "alice", "balance": 1000})
await db.objects(Account).create({"id": "bob", "balance": 250})

def transfer_funds(tx_db):
    # Check and debit Alice using writer-safe parameterized statements
    res = tx_db.driver.execute_sync(
        'UPDATE "accounts" SET "balance" = "balance" - ? WHERE "id" = ? AND "balance" >= ?;',
        [300, "alice", 300]
    )
    if res["changes"] == 0:
        raise "Insufficient funds for alice"

    tx_db.driver.execute_sync(
        'UPDATE "accounts" SET "balance" = "balance" + ? WHERE "id" = ?;',
        [300, "bob"]
    )
    tx_db.driver.execute_sync(
        'INSERT INTO "ledger" ("from_id", "to_id", "amount") VALUES (?, ?, ?);',
        ["alice", "bob", 300]
    )
    return "transferred:300"

receipt = await db.atomic(transfer_funds)
print("Receipt:", receipt)

alice = await db.objects(Account).by_pk("alice")
bob = await db.objects(Account).by_pk("bob")
print("Balances -> alice:", alice.get("balance"), "bob:", bob.get("balance")) # 700, 550

await db.close()
```

> [!IMPORTANT]
> **WAL Snapshot Isolation Inside `db.atomic(fn)`:**
> Because `db.atomic(fn)` runs `BEGIN IMMEDIATE;` on the **writer** connection while read-only `SELECT` statements on a file-backed database with `readers > 0` auto-route to the **reader pool**, a `SELECT` issued inside `fn(db)` reads the last *committed* WAL snapshot rather than uncommitted writes made earlier in the same `fn(db)` block! For read-your-own-writes logic inside a transaction:
> - Prefer conditional atomic SQL updates (like `WHERE balance >= ?` checking `res["changes"]`), OR
> - Compute the new state in KiranaLang memory before writing inside `fn(db)`.
> - Also avoid calling nested `db.atomic(...)` inside another `db.atomic(...)`, because SQLite does not allow nested `BEGIN IMMEDIATE` without `SAVEPOINT`.

---

## 7. Raw Parameterized SQL (`query`, `fetch_one`, `execute`, `execute_many`, `exec`)

Whenever you need SQL features beyond single-table ORM queries—such as multi-table `JOIN`s, `GROUP BY` aggregations, window functions, CTEs (`WITH`), SQLite JSON1 queries, or **FTS5 full-text search**—drop down cleanly to KiranaDB's parameterized raw SQL API on the same `Database` handle.

| Method | Pool Route | Return Value (`await`) | Purpose |
| :--- | :--- | :--- | :--- |
| `await db.query(sql, params=none)` | WAL Readers (`SELECT`/`WITH`/`EXPLAIN`) | `list[dict]` | Parameterized multi-row query. Every column is decoded by SQLite storage class (`INTEGER`→`int`, `FLOAT`→`float`, `TEXT`→`str`, `BLOB`→`buffer`, `NULL`→`none`). |
| `await db.fetch_one(sql, params=none)` | WAL Readers | `dict \| none` | Returns the first row dict, or `none` if empty. |
| `await db.execute(sql, params=none)` | Writer | `{"changes": int, "last_rowid": int}` | Single parameterized `INSERT`, `UPDATE`, or `DELETE`. |
| `await db.execute_many(sql, param_rows)` | Writer | `int` (rows executed) | Prepares `sql` once and executes every row in `param_rows` inside a single `BEGIN IMMEDIATE` / `COMMIT` transaction (auto-rollback on error). |
| `await db.exec(sql)` | Writer | `int` (`0` on success) | Executes non-parameterized DDL, multi-statement SQL scripts, or `PRAGMA` commands. |

### Parameter Binding Rules

Positional `?` placeholders bind KiranaLang values automatically (`1`-indexed internally):

| KiranaLang Value Type | Native SQLite Bind Function |
| :--- | :--- |
| `none` | `kdb_bind_null` (`SQLITE_NULL`) |
| `bool` | `kdb_bind_int` (`1` or `0`) |
| `int` | `kdb_bind_int` (64-bit signed integer) |
| `float` | `kdb_bind_double` (64-bit IEEE-754 double) |
| `buffer` (`kirana.buffers`) | `kdb_bind_blob` (raw binary bytes) |
| `str` (or any other type via `str(val)`) | `kdb_bind_text` (UTF-8 string) |

### Real-World Raw SQL Examples: Aggregations, JOINs & FTS5 Full-Text Search

```kirana
# kirana: language=en
from kiranadb import open_db, define_model, TextField, IntField, FloatField, ForeignKey

Album = define_model("albums", {
    "id": TextField(primary_key=true),
    "name": TextField(unique=true)
})

Photo = define_model("photos", {
    "id": TextField(primary_key=true),
    "album_id": ForeignKey("albums", nullable=true),
    "caption": TextField(default=""),
    "sharpness": FloatField(default=0.0)
})

db = await open_db(":memory:", readers=2)
await db.auto_migrate([Album, Photo])

await db.objects(Album).create({"id": "a1", "name": "Mysore Heritage"})
await db.execute_many(
    'INSERT INTO "photos" ("id", "album_id", "caption", "sharpness") VALUES (?, ?, ?, ?);',
    [
        ["p1", "a1", "Golden sunrise over Mysore Palace domes", 0.94],
        ["p2", "a1", "Chamundi Hills misty morning view", 0.88],
        ["p3", "a1", "Palace evening illumination reflections", 0.91]
    ]
)

# 1. JOIN + GROUP BY aggregate summary
summary = await db.fetch_one(
    'SELECT a.name AS album_name, COUNT(p.id) AS photo_count, AVG(p.sharpness) AS avg_sharpness '
    + 'FROM "albums" a LEFT JOIN "photos" p ON p.album_id = a.id '
    + 'WHERE a.id = ? GROUP BY a.id;',
    ["a1"]
)
print("Album summary:", summary)

# 2. Native SQLite FTS5 full-text search (compiled into KiranaDB!)
await db.exec('CREATE VIRTUAL TABLE IF NOT EXISTS photos_fts USING fts5(photo_id UNINDEXED, caption);')
await db.execute(
    'INSERT INTO photos_fts(photo_id, caption) SELECT id, caption FROM "photos";',
    none
)

hits = await db.query(
    'SELECT photo_id, caption, bm25(photos_fts) AS rank '
    + 'FROM photos_fts WHERE photos_fts MATCH ? ORDER BY rank LIMIT 10;',
    ["palace"]
)
for h in hits:
    print("FTS5 hit:", h["photo_id"], "->", h["caption"])

await db.close()
```

---

## Next Steps

- [Auto-Migrations Internals](auto-migrations-internals.md) — Understand exactly how `plan_migrations` and `auto_migrate` evolve schemas safely.
- [BlobCache & Performance Tuning](blob-cache-and-performance.md) — Optimize WAL throughput, batch writes, indexes, and binary caching.
