# How to Write Complex Queries

Compose chained QuerySets, wildcard-safe lookups, keyset pagination, batched writes, FTS5/JSON1 raw SQL escape hatches, and N+1-free data loading.

KiranaDB's `QuerySet` handles typed single-table queries cleanly, while `Database.query`, `fetch_one`, `execute`, and `execute_many` give you full access to SQLite 3.55.0's `JOIN`s, CTEs, JSON1, and FTS5 engines on the exact same connection pool.

## Compose Reusable Base Filters Without Mutation

Because every `QuerySet` builder returns an immutable clone, define domain-specific base queries once and specialize them for different views:

```kirana
# kirana: language=en
def active_album_photos(db, album_id: str):
    return (
        db.objects(Photo)
        .where_eq({"album_id": album_id})
        .exclude("status", "=", 2)
    )

base = active_album_photos(db, "alb_1")
t_count = base.count()
t_top10 = base.order_by("-favorite").order_by("-sharpness").limit(10).all()
t_grid  = base.order_by("id").select(["id", "path", "favorite"]).values()

print("Total active:", await t_count)
top10 = await t_top10
grid = await t_grid
```

## Match Literal Special Characters Safely (`contains` / `startswith` vs. `like`)

Use `"contains"` and `"startswith"` whenever matching user-typed search text. KiranaDB automatically escapes `\`, `%`, and `_` and compiles to `LIKE ? ESCAPE '\'`, so searching for `"100%_raw\\dir"` matches literally instead of acting as wildcards:

```kirana
# Matches "/shoot/100%_test\\path" and NOT "/shoot/100XXtestYpath"
exact = await db.objects(Item).filter("label", "contains", "100%_test\\").all()
prefix = await db.objects(Item).filter("label", "startswith", "100%_").all()
```

Use `"like"` only when you intentionally supply SQL `%` or `_` wildcards yourself:

```kirana
raw_files = await db.objects(Photo).filter("path", "like", "%.CR3").all()
```

## Paginate Large Tables with Keyset Pagination

`limit(n).offset(m)` works well for small result sets, but deep offsets (`OFFSET 50000`) force SQLite to scan and discard 50,000 index entries on every page. Use keyset (cursor) pagination on an indexed column instead:

```kirana
# Page 1
page1 = await (
    db.objects(Photo)
    .filter("status", "=", 1)
    .order_by("-captured_at")
    .limit(50)
    .all()
)

# Next page using the last item's captured_at cursor
if page1.length() > 0:
    cursor = page1[page1.length() - 1].get("captured_at")
    page2 = await (
        db.objects(Photo)
        .filter("status", "=", 1)
        .filter("captured_at", "<", cursor)
        .order_by("-captured_at")
        .limit(50)
        .all()
    )
```

## Batch Writes with `bulk_create`, `bulk_update`, and Chunking

Calling `create()` inside a loop commits one WAL transaction per row. Batching with `bulk_create()` wraps all inserts into a single `TxHandle` transaction and validates every row before writing. For very large imports (50,000+ rows), commit in chunks of 1,000–5,000 rows so interactive UI writes can interleave smoothly:

```kirana
def bulk_import_chunked(db, spec, rows: list, chunk_size: int = 2000):
    total = 0
    i = 0
    n = rows.length()
    while i < n:
        end = i + chunk_size
        if end > n:
            end = n
        batch = []
        j = i
        while j < end:
            batch.append(rows[j])
            j = j + 1
        total = total + (await db.objects(spec).bulk_create(batch))
        i = end
    return total
```

To update a known list of primary keys in one statement, use `bulk_update(pks, patch)`:

```kirana
updated = await db.objects(Photo).bulk_update(["p1", "p2", "p3"], {"status": 1, "favorite": true})
```

## Avoid N+1 Queries

Never loop over parent records and run one query per child inside the loop. Either fetch children in one `"in"` query or join them in raw SQL.

### Pattern A: Two-Query `in` Batching with `QuerySet`

```kirana
albums = await db.objects(Album).order_by("name").all()
album_ids = []
for a in albums:
    album_ids.append(a.pk())

# One query for all photos across all fetched albums (empty list compiles safely to 1 = 0)
photos = await db.objects(Photo).filter("album_id", "in", album_ids).order_by("-sharpness").all()

by_album = {}
for p in photos:
    aid = p.get("album_id")
    if not by_album.contains(aid):
        by_album[aid] = []
    by_album[aid].append(p)
```

### Pattern B: Single-Query `JOIN` + Aggregation in Raw SQL

```kirana
rows = await db.query(
    'SELECT a."id", a."name", COUNT(p."id") AS total, MAX(p."sharpness") AS best '
    + 'FROM "albums" a LEFT JOIN "photos" p ON p."album_id" = a."id" '
    + 'GROUP BY a."id" ORDER BY a."name" ASC;'
)
```

## Use Raw SQL Escape Hatches for JSON1, FTS5, and Writable CTEs

KiranaDB compiles SQLite 3.55.0 with `SQLITE_ENABLE_JSON1`, `SQLITE_ENABLE_FTS5`, `SQLITE_ENABLE_RTREE`, and `SQLITE_DQS=0` (use single quotes `'...'` for string literals and double quotes `"..."` for identifiers).

### Query Inside `JsonField` with JSON1

```kirana
warm = await db.query(
    "SELECT photo_id, json_extract(adjustments, '$.white_balance.temp_k') AS temp_k "
    + 'FROM "edit_recipes" '
    + "WHERE json_extract(adjustments, '$.white_balance.temp_k') >= ?;",
    [5500]
)
```

### Full-Text Search with FTS5 and `bm25()`

```kirana
await db.exec('CREATE VIRTUAL TABLE IF NOT EXISTS photos_fts USING fts5(photo_id UNINDEXED, caption);')
await db.execute_many(
    'INSERT INTO photos_fts(photo_id, caption) VALUES (?, ?);',
    [["p1", "Mysore palace illuminated at dusk"], ["p2", "Hampi stone chariot sunrise"]]
)

hits = await db.query(
    'SELECT photo_id, caption, bm25(photos_fts) AS rank '
    + 'FROM photos_fts WHERE photos_fts MATCH ? ORDER BY rank LIMIT 10;',
    ["palace"]
)
```

### Writable CTEs Route Automatically to the Writer

Even when a query starts with `--` comments, `/* ... */` block comments, or `WITH`, KiranaDB checks `sqlite3_stmt_readonly()` before using a WAL reader slot and transparently routes mutating CTEs to the writer:

```kirana
await db.execute(
    "-- backfill album\nWITH src(id, name) AS (SELECT 'alb_9', 'Night Street') "
    + 'INSERT INTO "albums" ("id", "name") SELECT id, name FROM src;'
)
```

## Related Pages

- [QuerySet Evaluation Model](../topics/queryset-evaluation-model.md)
- [QuerySet API Reference](../reference/queryset-api.md)
- [How to Tune BlobCache and Query Performance](tune-blob-cache-and-performance.md)
