# KiranaLang ORM, Models & Async Query Cookbook

**KiranaDB** brings a Django-style **pure-async ORM**, automatic schema migrations, WAL-mode concurrent transactions, and a zero-copy `BlobCache` to **KiranaLang** applications — running identically on both the Kirana VM and Native AOT binaries.

```mermaid
flowchart LR
    Model["KiranaLang Model Classes"] --> Mig["Auto-Migration Engine"]
    Model --> QS["Async QuerySet (filter / order_by / limit)"]
    Mig --> SQLite["Embedded SQLite WAL Engine"]
    QS --> SQLite
    Media["Thumbnails / Embeddings"] --> Blob["Zero-Copy BlobCache"]
    Blob --> SQLite
```

## 1. Defining Models & Auto-Migrating

```kirana
from kiranadb import Database, Model, IntField, TextField, FloatField, BoolField

db = Database("studio.db")

class Photo(Model):
    table = "photos"
    id = IntField(primary_key=true)
    path = TextField(unique=true)
    sharpness = FloatField(default=0.0)
    selected = BoolField(default=false)

await db.migrate([Photo])
```

## 2. CRUD & Chainable Async QuerySets

```kirana
# Insert
await Photo.objects(db).create({
    "path": "hampi_001.jpg",
    "sharpness": 0.88,
    "selected": true
})

# Query with filters, ordering, and pagination
best = await Photo.objects(db).filter("selected", true).order_by("-sharpness").limit(20).all()
for row in best:
    print(row["path"], "-> sharpness:", row["sharpness"])

# Update & Delete
await Photo.objects(db).filter("path", "hampi_001.jpg").update({"selected": false})
await Photo.objects(db).filter("sharpness__lt", 0.1).delete()
```

## 3. Atomic Transactions & WAL Concurrency

```kirana
await db.begin()
try:
    await Photo.objects(db).create({"path": "mysore_palace.jpg", "sharpness": 0.91})
    await Photo.objects(db).create({"path": "coorg_hills.jpg", "sharpness": 0.85})
    await db.commit()
except err:
    await db.rollback()
    raise err
```

## 4. Zero-Copy `BlobCache` for Thumbnails & Embeddings

Store binary thumbnails or `f32` embedding vectors in an indexed SQLite blob table for instant cold-start loading in `KiranaUI` desktop apps:

```kirana
cache = db.blob_cache("thumbnails")
await cache.put("hampi_001:360", jpeg_bytes)
cached = await cache.get("hampi_001:360")
```

## Field Types Reference

| Field Class | SQLite Type | Supported Options |
| :--- | :--- | :--- |
| `IntField` | `INTEGER` | `primary_key`, `default`, `index`, `unique` |
| `FloatField` | `REAL` | `default`, `index` |
| `TextField` | `TEXT` | `default`, `unique`, `index` |
| `BoolField` | `INTEGER` | `default` (`true` / `false`) |
| `BlobField` | `BLOB` | `nullable` |
