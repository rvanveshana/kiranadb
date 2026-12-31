# KiranaDB — Pure-Async Django-Style SQLite ORM, Auto-Migrations & Zero-Copy BlobCache

[![Docs](https://img.shields.io/badge/docs-GitHub%20Pages-14b8a6.svg)](https://rvanveshana.github.io/kiranadb/) [![Sponsor: RV Anveshana](https://img.shields.io/badge/sponsor-RV%20Anveshana-8b5cf6.svg)](https://rvanveshana.com)

**Author:** Ravikirana Byadarahalli · **Sponsor:** [RV Anveshana](https://rvanveshana.com) · **[Documentation & API Reference](https://rvanveshana.github.io/kiranadb/)**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Engine: SQLite 3.55.0 WAL](https://img.shields.io/badge/SQLite-3.55.0%20WAL-0ea5e9.svg)](docs/architecture.md)
[![Runtime: KiranaLang VM + AOT](https://img.shields.io/badge/KiranaLang-VM%20%2B%20Native%20AOT-10b981.svg)](https://rvanveshana.github.io/kiranalang/)

**KiranaDB** is a high-performance, zero-dependency, pure-async relational database engine and Django-inspired ORM for **KiranaLang** (backed by a lightweight native SQLite 3.55.0 WAL bridge written in Zig). It combines a vendored **SQLite 3.55.0 WAL connection pool** (`1 serialized writer + N concurrent readers`), a **declarative auto-migration engine (`auto_migrate`)**, an **immutable lazy `QuerySet` API**, and a **zero-copy LRU `BlobCache`** — with a clean C-ABI reusable from KiranaLang, Python, C, Rust, and Zig.

---

## Why KiranaDB?

| Capability | KiranaDB | Python `sqlite3` | SQLAlchemy + Alembic | Django ORM |
| :--- | :---: | :---: | :---: | :---: |
| **Zero-dependency single native library (~1.7 MB)** | **Yes** | Built-in (no ORM) | External packages | Full web framework |
| **Pure-async non-blocking WAL pool** | **1 Writer + N Readers** | Blocking by default | Extra async driver | Async wrappers |
| **Declarative auto-migrations (`auto_migrate`)** | **Built-in** | Manual SQL | Manual Alembic scripts | `makemigrations` CLI |
| **Destructive column drop guard** | **Built-in** | No | Manual review | Manual review |
| **Zero-copy binary `BlobCache` with SQL LRU** | **Built-in** | Manual | No | External cache |
| **Native AOT `.exe` compatible** | **Yes** | No | No | No |

---

## Architecture Overview

```mermaid
flowchart LR
    App["KiranaLang App (VM / AOT .exe)"] --> ORM["Django-Style ORM & QuerySet"]
    App --> Migrator["Auto-Migration Engine"]
    App --> Cache["Zero-Copy LRU BlobCache"]
    ORM --> Pool["Native WAL Pool (kiranadb.dll / .so / .dylib)"]
    Migrator --> Pool
    Cache --> Pool
    Pool --> W["1 Serialized Writer Conn"]
    Pool --> R["N Concurrent Reader Conns"]
    W --> SQLite["Vendored SQLite 3.55.0 (WAL + mmap + FTS5 + JSON1)"]
    R --> SQLite
```

---

## Quick Start

```kirana
from kiranadb import (
    open_db, define_model,
    TextField, IntField, BoolField, JsonField
)

Photo = define_model("photos", {
    "id": TextField(primary_key=true),
    "filename": TextField(unique=true, index=true),
    "status": IntField(default=0, index=true),
    "starred": BoolField(default=false, index=true),
    "edits": JsonField(default={})
})

db = await open_db("studio.db", readers=4)
await db.auto_migrate([Photo])

await db.objects(Photo).create({
    "id": "p1",
    "filename": "IMG_001.CR3",
    "status": 1,
    "starred": true,
    "edits": {"exposure": 0.35}
})

keepers = await db.objects(Photo).filter("status", "=", 1).order_by("-starred").all()
print("Keepers:", keepers.length(), "| Top file:", keepers[0].get("filename"))

await db.close()
```

---

## Documentation

| Guide | Description |
| :--- | :--- |
| [Getting Started & Connections](docs/getting-started-and-connections.md) | Installation, native library discovery, WAL pool (`open_db`), `:memory:` test DBs, `checkpoint()`, `close()`, and error handling |
| [Models & Fields Reference](docs/models-and-fields.md) | Complete guide to all 8 field types (`IntField`, `FloatField`, `TextField`, `BoolField`, `BlobField`, `JsonField`, `DateTimeField`, `ForeignKey`), `define_model()`, and `composite_indexes` |
| [QuerySet, CRUD & Transactions](docs/queryset-and-crud.md) | Every lookup operator, chaining, terminal queries, bulk mutations, `Record` methods, `db.atomic()`, and raw parameterized SQL |
| [Auto-Migrations Internals](docs/auto-migrations-internals.md) | Declarative schema diffing, SQLite introspection, atomic `__kdb_tmp_*` table rebuilds, `_kiranadb_migrations` history, and CI safety workflows |
| [BlobCache & Performance Tuning](docs/blob-cache-and-performance.md) | Complete `BlobCache` API (`put`/`fetch`/`evict_lru`/`stats` + sync variants), WAL pool sizing, bulk batching, and indexing strategy |
| [Architecture & Concurrency](docs/architecture.md) | Layered architecture, 1-writer/N-reader WAL routing, compiled SQLite 3.55.0 features, and polyglot C-ABI |
| [Use Cases & Advantages](docs/use-cases-and-advantages.md) | Creative studio DAMs, local-first AI catalogs, binary thumbnail caching, and cross-language embedded apps |

---

## Build & Test

```powershell
# Compile vendored SQLite 3.55.0 + native WAL pool to ReleaseFast shared library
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
---

## Sponsors & Support

**KiranaDB** is free, open-source software maintained independently by **Ravikirana Byadarahalli**. Sponsors receive visible logo, name, and link credit across our documentation sites, repository READMEs, and releases.

| Tier | Sponsors | How to Sponsor |
| :--- | :--- | :--- |
| **Founding & Platinum** | **[RV Anveshana](https://rvanveshana.com)** — *Open-Source Systems & AI Research* | [Contact RV Anveshana](https://rvanveshana.com/contact/) *(corporate sponsorship, invoices & priority support)* |
| **Gold & Community Backers** | *Your name or company logo here!* | [Support via Razorpay (UPI / Card)](https://razorpay.me/@ravikiranabyadarahalli) |

## Contributing

Contributions of every kind — bug fixes, new features, tests, benchmarks, documentation improvements, and examples — are warmly welcomed! See **[CONTRIBUTING.md](CONTRIBUTING.md)** to get started, or support the project for free by starring the repository and sharing your feedback.