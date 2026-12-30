# KiranaDB — Pure-Async Django-Style SQLite ORM, Auto-Migrations & Zero-Copy BlobCache

[![Docs](https://img.shields.io/badge/docs-GitHub%20Pages-14b8a6.svg)](https://rvanveshana.github.io/kiranadb/) [![Sponsor: RV Anveshana](https://img.shields.io/badge/sponsor-RV%20Anveshana-8b5cf6.svg)](https://rvanveshana.com)

**Author:** Ravikirana Byadarahalli · **Sponsor:** [RV Anveshana](https://rvanveshana.com) · **[Documentation & API Reference](https://rvanveshana.github.io/kiranadb/)**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Engine: SQLite 3.55.0 WAL](https://img.shields.io/badge/SQLite-3.55.0%20WAL-0ea5e9.svg)](docs/architecture.md)
[![Runtime: KiranaLang VM + AOT](https://img.shields.io/badge/KiranaLang-VM%20%2B%20Native%20AOT-10b981.svg)](https://rvanveshana.github.io/kiranalang/)

**KiranaDB** is a high-performance, zero-dependency, pure-async relational database engine and Django-inspired ORM built in Zig + KiranaLang. It combines a vendored **SQLite 3.55.0 WAL connection pool** (`1 serialized writer + N concurrent readers`), an **automatic schema migrator (`AutoMigrator`)**, a **chainable lazy `QuerySet` API**, and a **zero-copy LRU `BlobCache`** — with a clean C-ABI usable from KiranaLang, Python, C, Rust, and Zig.

---

## Why KiranaDB?

| Capability | KiranaDB | Python `sqlite3` | SQLAlchemy + Alembic | Django ORM |
| :--- | :---: | :---: | :---: | :---: |
| **Zero-dependency single native library (~1.7 MB)** | **Yes** | Built-in (no ORM) | External packages | Full web framework |
| **Pure-async non-blocking WAL pool** | **1 Writer + N Readers** | Blocking by default | Extra async driver | Async wrappers |
| **Automatic schema diff & migration (`auto_migrate`)** | **Built-in** | Manual SQL | Manual Alembic scripts | `makemigrations` CLI |
| **Destructive column drop guard** | **Built-in** | No | Manual review | Manual review |
| **Zero-copy binary `BlobCache` with SQL LRU** | **Built-in** | Manual | No | External cache |
| **Native AOT `.exe` compatible** | **Yes** | No | No | No |

---

## Architecture Overview

```mermaid
flowchart LR
    App["KiranaLang App (VM / AOT .exe)"] --> ORM["Django-Style ORM & QuerySet"]
    App --> Migrator["AutoMigrator (Schema Diff)"]
    App --> Cache["Zero-Copy LRU BlobCache"]
    ORM --> Pool["Zig Native WAL Pool (kiranadb.dll)"]
    Migrator --> Pool
    Cache --> Pool
    Pool --> W["1 Serialized Writer Conn"]
    Pool --> R["N Concurrent Reader Conns"]
    W --> SQLite["Vendored SQLite 3.55.0 (WAL + mmap)"]
    R --> SQLite
```

---

## Quick Start

```kirana
from kiranadb import open_db, open_blob_cache, Model, CharField, IntField, BoolField

def photo_model() -> Model:
    return Model("photos", [
        CharField("id", primary_key=true),
        CharField("filename", index=true),
        IntField("status", default=0, index=true),
        BoolField("starred", default=false)
    ])

db = await open_db("studio.db", 4)
await db.auto_migrate([photo_model()])

Photo = photo_model()
await db.objects(Photo).create({"id": "p1", "filename": "IMG_001.CR3", "status": 1, "starred": true})
keepers = await db.objects(Photo).filter("status", "=", 1).order_by("-starred").all()
print("Keepers:", keepers.length())

await db.close()
```

---

## Documentation

| Guide | Description |
| :--- | :--- |
| [Architecture & WAL Concurrency](docs/architecture.md) | Native Zig engine, 1-writer/N-reader WAL pool, prepared statements, C-ABI, and LRU `BlobCache` internals |
| [ORM, QuerySet & Auto-Migrations](docs/orm-and-migrations.md) | Complete `Model`, `Field`, `QuerySet`, `db.atomic()`, and `AutoMigrator` API reference |
| [Use Cases & Advantages](docs/use-cases-and-advantages.md) | Desktop studio apps, local-first AI catalogs, binary thumbnail caching, and polyglot C/Python reuse |

---

## Build & Test

```powershell
# Compile vendored SQLite 3.55.0 + Zig WAL pool to ReleaseFast shared library
zig build -Doptimize=ReleaseFast
zig build test

# Run KiranaLang VM & Native AOT test suites
$env:KIRANA_LIB_DIRS = "lib"
kirana run tests/orm_async_test.krn
kirana run tests/automigrate_test.krn
kirana run tests/blob_cache_test.krn
```

---

## Part of the KiranaLang Official Ecosystem

- [KiranaLang](https://github.com/rvanveshana/kiranalang) — Pythonic language with VM & 100% Native AOT parity
- [KiranaUI](https://github.com/rvanveshana/kiranaui) — Zero-WebView reactive CSS native desktop UI engine
- [KiranaIMG](https://github.com/rvanveshana/kiranaimg) — Universal RAW/EXIF parser, pHash & 16-bit studio color engine
- [KiranaONNX](https://github.com/rvanveshana/kiranaonnx) — Local GPU/CPU ONNX Runtime bridge & `ModelHub`
- [KiranaVec](https://github.com/rvanveshana/kiranavec) — Pure-Kirana AOT vector similarity search & burst clustering
- [kproc](https://github.com/rvanveshana/kproc) — Zero-dependency interactive OS process control

---

## Documentation, Author & Sponsor

- **Documentation & API Reference**: [https://rvanveshana.github.io/kiranadb/](https://rvanveshana.github.io/kiranadb/)
- **Author**: Ravikirana Byadarahalli
- **Sponsored by**: **[RV Anveshana](https://rvanveshana.com)** ([https://rvanveshana.com](https://rvanveshana.com))
- **License**: MIT
