# Tutorial 2: Queries, Relations, Transactions, and BlobCache

Build a multi-table catalog with ForeignKey relations, chained QuerySets, atomic read-your-own-writes transactions, and a persistent LRU BlobCache.

In [Tutorial 1](01-first-models-and-crud.md) you worked with a single table. Real desktop studios and local-first tools combine relational tables, multi-step atomic updates, aggregations, and binary caches for thumbnails or decoded previews. In this tutorial you will build a two-table `Album` / `Photo` schema paired with an on-disk `BlobCache`.

## Step 1: Define Related Models with `ForeignKey`

KiranaDB turns on `PRAGMA foreign_keys=ON;` on every writer connection, so SQLite enforces `REFERENCES` constraints and `ON DELETE` actions natively. Define `Album` before `Photo` so `auto_migrate([Album, Photo])` creates the parent table first:

```kirana
# kirana: language=en
from kirana.buffers import bytes_alloc, fill, get, length as buf_len
from kiranadb import (
    open_db, open_blob_cache, define_model,
    IntField, FloatField, TextField, BoolField, JsonField, ForeignKey
)

Album = define_model("albums", {
    "id": TextField(primary_key=true),
    "name": TextField(unique=true, index=true),
    "created_at": IntField(default=0)
})

Photo = define_model(
    "photos",
    {
        "id": TextField(primary_key=true),
        "album_id": ForeignKey("albums", ref_col="id", kind="text", nullable=true, index=false, on_delete="SET NULL"),
        "path": TextField(unique=true),
        "status": IntField(default=0),
        "sharpness": FloatField(default=0.0),
        "favorite": BoolField(default=false, index=true),
        "edits": JsonField(default={})
    },
    composite_indexes=[
        ["album_id", "status", "sharpness"]
    ]
)
```

Notice two intentional schema choices:

- `album_id` sets `index=false` because the composite index `["album_id", "status", "sharpness"]` already leads with `album_id`. Skipping the redundant single-column index cuts write overhead.
- `on_delete="SET NULL"` requires `nullable=true`. Deleting an `Album` automatically clears `album_id` to `none` on its photos rather than deleting the photos.

## Step 2: Seed Data and Chain QuerySets

Open an on-disk WAL pool, migrate both tables, and seed an album plus four photos:

```kirana
db = await open_db("studio_t2.db", readers=4)
try:
    await db.auto_migrate([Album, Photo])

    await db.objects(Album).create({
        "id": "alb_1",
        "name": "Hampi Sunrise",
        "created_at": 1735689600000
    })

    await db.objects(Photo).bulk_create([
        {"id": "p1", "album_id": "alb_1", "path": "/shoot/100%_IMG_001.CR3", "status": 1, "sharpness": 0.94, "favorite": true, "edits": {"exposure": 0.3}},
        {"id": "p2", "album_id": "alb_1", "path": "/shoot/IMG_002.CR3", "status": 1, "sharpness": 0.82, "favorite": false},
        {"id": "p3", "album_id": "alb_1", "path": "/shoot/IMG_003.CR3", "status": 2, "sharpness": 0.31, "favorite": false},
        {"id": "p4", "album_id": none, "path": "/shoot/IMG_004.ARW", "status": 0, "sharpness": 0.77, "favorite": true}
    ])
```

Now derive several independent queries from a shared immutable base `QuerySet`. Each chaining call (`filter`, `exclude`, `where_eq`, `order_by`, `limit`, `offset`) returns a new clone without mutating `album_qs`:

```kirana
    album_qs = db.objects(Photo).where_eq({"album_id": "alb_1"})

    # 1. Exclude rejected shots, sort sharpest-first, paginate page 1 (2 items)
    page1 = await (
        album_qs
        .exclude("status", "=", 2)
        .order_by("-sharpness")
        .limit(2)
        .offset(0)
        .all()
    )
    print("Page 1:", page1[0].pk(), page1[1].pk())

    # 2. Wildcard-safe substring filter: '%' and '_' are escaped literally
    percent_hits = await db.objects(Photo).filter("path", "contains", "100%_").all()
    print("Literal 100%_ matches:", percent_hits.length(), "->", percent_hits[0].pk())

    # 3. NULL and membership lookups
    orphans = await db.objects(Photo).filter("album_id", "isnull", true).count()
    subset = await db.objects(Photo).filter("id", "in", ["p1", "p4"]).order_by("id").values()
    print("Orphans:", orphans, "| Subset count:", subset.length())
```

Expected output:

```text
Page 1: p1 p2
Literal 100%_ matches: 1 -> p1
Orphans: 1 | Subset count: 2
```

## Step 3: Aggregate with Parameterized Raw SQL

`QuerySet` covers typed CRUD and filtering; when you need `GROUP BY`, `AVG`, `SUM`, or `JOIN` across tables, run parameterized raw SQL on the same `Database` handle. Read-only `SELECT` statements automatically route to the WAL reader pool:

```kirana
    summary = await db.query(
        'SELECT a."name" AS album, COUNT(p."id") AS photo_count, AVG(p."sharpness") AS avg_sharpness '
        + 'FROM "albums" a LEFT JOIN "photos" p ON p."album_id" = a."id" '
        + 'WHERE p."status" != ? GROUP BY a."id";',
        [2]
    )
    for row in summary:
        print("Album:", row["album"], "| Keepers:", row["photo_count"], "| Avg sharpness:", row["avg_sharpness"])
```

Expected output:

```text
Album: Hampi Sunrise | Keepers: 2 | Avg sharpness: 0.88
```

## Step 4: Run an Atomic Read-Your-Own-Writes Transaction

Use `await db.atomic(fn)` whenever multiple writes must succeed or fail together. Inside `fn(tx_db)`, KiranaDB holds a tokenized native `TxHandle` (`BEGIN IMMEDIATE`), so synchronous reads on `tx_db.driver` see uncommitted writes immediately—even on an on-disk database with `readers=4`—while concurrent readers on the outer `db` keep reading the last committed WAL snapshot:

```kirana
    def promote_and_recount(tx_db):
        tx_db.driver.execute_sync(
            'UPDATE "photos" SET "status" = ?, "favorite" = ? WHERE "id" = ?;',
            [1, 1, "p4"]
        )
        # Read-your-own-writes on the writer connection
        rows = tx_db.driver.query_sync(
            'SELECT COUNT(*) AS keepers FROM "photos" WHERE "status" = ?;',
            [1]
        )
        return rows[0]["keepers"]

    keeper_total = await db.atomic(promote_and_recount)
    print("Keepers after atomic promote:", keeper_total)
```

Verify `ON DELETE SET NULL` by deleting the album:

```kirana
    alb = await db.objects(Album).by_pk("alb_1")
    await alb.delete(db)
    p1_after = await db.objects(Photo).by_pk("p1")
    print("p1 album_id after album delete:", p1_after.get("album_id"))
finally:
    await db.close()
```

Expected output:

```text
Keepers after atomic promote: 3
p1 album_id after album delete: none
```

## Step 5: Cache Thumbnails in a Persistent LRU `BlobCache`

Keep large binary previews out of your relational `photos` table by storing them in a dedicated `BlobCache`. `BlobCache` packs blobs into a single WAL-mode SQLite file with 8 KB pages, 256 MiB memory-mapped reads, restart-safe LRU ticks, and automatic eviction once total bytes exceed `max_mb`:

```kirana
cache = await open_blob_cache("studio_thumbs.cache.db", max_mb=64)
try:
    b1 = bytes_alloc(128)
    fill(b1, 0x11)
    b2 = bytes_alloc(128)
    fill(b2, 0x22)
    b3 = bytes_alloc(128)
    fill(b3, 0x33)

    await cache.put("photo:p1:320", b1)
    await cache.put("photo:p2:320", b2)
    await cache.put("photo:p3:320", b3)

    # Touch p1 so p2 becomes least-recently-used
    hit = await cache.fetch("photo:p1:320")
    print("Cache hit bytes:", buf_len(hit), "| byte[0]:", get(hit, 0))

    st = await cache.stats()
    print("Before eviction -> count:", st["count"], "bytes:", st["bytes"])

    # Trim cache to 256 bytes: drops photo:p2:320 (oldest)
    evicted = await cache.evict_lru(256)
    print("Evicted:", evicted, "| has p2:", await cache.has("photo:p2:320"), "| has p1:", await cache.has("photo:p1:320"))
finally:
    await cache.close()
```

Expected output:

```text
Cache hit bytes: 128 | byte[0]: 17
Before eviction -> count: 3 bytes: 384
Evicted: 1 | has p2: false | has p1: true
```

If you close and reopen `"studio_thumbs.cache.db"` in a later process, `BlobCache` seeds its monotonic LRU tick from `SELECT COALESCE(MAX(last_accessed), 0) + 1 FROM blobs;` so newly written entries never collide with or sort older than entries persisted in an earlier session.

## Next Steps

- Learn production connection tuning in [How to Manage Connections and WAL Mode](../how-to/manage-connections-and-wal.md).
- Explore error handling patterns in [How to Handle Errors and Transactions](../how-to/handle-errors-and-transactions.md).
- Dive into SQL compilation and safety guarantees in [QuerySet Evaluation Model](../topics/queryset-evaluation-model.md).
