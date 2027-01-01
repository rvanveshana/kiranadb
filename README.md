# KiranaDB — Pure-Async SQLite ORM, Auto-Migrations & Zero-Copy BlobCache for KiranaLang

[![Docs](https://img.shields.io/badge/docs-GitHub%20Pages-14b8a6.svg)](https://rvanveshana.github.io/kiranadb/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Engine: SQLite 3.55.0 WAL](https://img.shields.io/badge/SQLite-3.55.0%20WAL-0ea5e9.svg)](docs/architecture.md)
[![Runtime: KiranaLang VM + AOT](https://img.shields.io/badge/KiranaLang-VM%20%2B%20Native%20AOT-10b981.svg)](https://rvanveshana.github.io/kiranalang/)
[![Sponsor: RV Anveshana](https://img.shields.io/badge/sponsor-RV%20Anveshana-8b5cf6.svg)](https://rvanveshana.com)

**Author:** Ravikirana Byadarahalli · **Sponsor:** [RV Anveshana](https://rvanveshana.com) · **[Full Documentation & API Reference](https://rvanveshana.github.io/kiranadb/)**

**KiranaDB** is an embedded, pure-async relational database engine and Django-inspired ORM built for **KiranaLang**. It pairs a vendored **SQLite 3.55.0** amalgamation (compiled with `WAL`, `FTS5`, `JSON1`, `R-Tree`, and strict `SQLITE_DQS=0`) with a lightweight Zig native bridge exposing a **1-writer / N-reader connection pool**, **thread- and M:N-task-isolated transactions with read-your-own-writes**, a **declarative auto-migration engine**, and a **restart-safe zero-copy LRU `BlobCache`**.

Because the native core compiles down to a single ~1.7 MB shared library (`kiranadb.dll`, `libkiranadb.so`, or `libkiranadb.dylib`) with a flat C-ABI (`include/kiranadb.h`), it runs identically on the KiranaLang VM, standalone Native AOT executables, and polyglot C/Python/Rust/Zig hosts.

---

## Why Teams Choose KiranaDB

Most embedded SQLite wrappers share a single connection behind a coarse lock, stall UI threads during bulk writes, or leave schema migrations and binary caching to ad-hoc glue code. KiranaDB handles the hard systems details out of the box:

| Capability | KiranaDB | Python `sqlite3` | SQLAlchemy + Alembic | Django ORM |
| :--- | :---: | :---: | :---: | :---: |
| **Single-file zero-dependency native core (~1.7 MB)** | **Yes** | Built-in (no ORM) | External packages | Full web framework |
| **Pure-async WAL pool (`1 Writer + N Readers`)** | **Built-in** | Blocking by default | External async driver | Async wrappers |
| **Read-your-own-writes atomic transactions** | **Built-in** | Single-conn only | Session-managed | Transaction blocks |
| **Declarative schema diffing (`auto_migrate`)** | **Built-in** | Manual SQL | Manual migration scripts | `makemigrations` CLI |
| **Destructive column drop protection** | **Built-in** | No | Manual review | Manual review |
| **SQL injection allowlist & identifier escaping** | **Enforced** | Manual | Parameterized | Parameterized |
| **Zero-copy SQLite WAL LRU `BlobCache`** | **Built-in** | Manual | No | External cache |
| **KiranaLang VM + Native AOT `.exe` parity** | **Yes** | No | No | No |

---

## Architecture at a Glance

```mermaid
flowchart LR
    App["KiranaLang App (VM / Native AOT)"] --> ORM["Declarative ORM & QuerySet"]
    App --> Migrator["Declarative Auto-Migrator"]
    App --> Cache["Zero-Copy LRU BlobCache"]
    ORM --> Pool["Native WAL Pool (kiranadb.dll / .so / .dylib)"]
    Migrator --> Pool
    Cache --> Pool
    Pool --> W["1 Serialized Writer + TxHandle Gate"]
    Pool --> R["N Concurrent WAL Reader Slots (0..16)"]
    W --> SQLite["Vendored SQLite 3.55.0 (WAL + mmap + FTS5 + JSON1 + DQS=0)"]
    R --> SQLite
```

Key architectural guarantees:
- **Zero spinlock CPU burn**: All pool and cache locks use OS kernel-blocking gates (`SRWLOCK` + `CONDITION_VARIABLE` on Windows; futex/ulock `std.Io.Mutex` + `Condition` on Linux and macOS) safe across M:N cooperative task migrations.
- **Read-your-own-writes in `db.atomic()`**: Scoped native transaction tokens (`kdb_tx_begin`) pin all reads and writes inside a transaction to the writer while concurrent readers on the outer pool continue reading committed snapshots in parallel.
- **Safe statement routing**: Leading SQL comments (`--`, `/* ... */`) are stripped and `sqlite3_stmt_readonly()` is verified before dispatching to readers, so writable CTEs (`WITH ... INSERT/UPDATE/DELETE`) always execute on the writer.
- **Defense-in-depth SQLi hardening**: Every `QuerySet` operator, `select()` projection, and `ForeignKey(on_delete=...)` action is checked against a strict allowlist; every identifier is escaped via `quote_ident`, and `contains` / `startswith` escape `%`, `_`, and `\` with `LIKE ? ESCAPE '\'`.
- **Restart-safe `BlobCache` LRU**: Configures 8 KB pages before WAL initialization, seeds the monotonic LRU tick from `MAX(last_accessed) + 1` on reopen, automatically evicts LRU entries inside a transaction when exceeding `max_mb`, and handles concurrent TOCTOU size changes without truncation.

---

## Quick Start

```kirana
# kirana: language=en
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
try:
    await db.auto_migrate([Photo])

    await db.objects(Photo).create({
        "id": "p1",
        "filename": "IMG_001.CR3",
        "status": 1,
        "starred": true,
        "edits": {"exposure": 0.35}
    })

    # Concurrent reads fan out across the WAL reader pool
    t_exists = db.objects(Photo).filter("status", "=", 1).exists()
    t_keepers = db.objects(Photo).filter("status", "=", 1).order_by("-starred").all()

    if await t_exists:
        keepers = await t_keepers
        print("Keepers:", keepers.length(), "| Top file:", keepers[0].get("filename"))
finally:
    await db.close()
```

---

## Documentation Guides

| Guide | What You Will Learn |
| :--- | :--- |
| [Getting Started & Connections](docs/getting-started-and-connections.md) | Installation, `kirana.ffi.open("kiranadb")` discovery, WAL pool configuration, `:memory:` tests, `checkpoint()`, `close()`, and error diagnostics |
| [Models & Fields Reference](docs/models-and-fields.md) | All 8 field factories (`IntField`, `FloatField`, `TextField`, `BoolField`, `BlobField`, `JsonField`, `DateTimeField`, `ForeignKey`), `define_model()`, `composite_indexes`, and strict DDL quoting |
| [QuerySet, CRUD & Transactions](docs/queryset-and-crud.md) | Allowlisted lookup operators, LIKE escaping, partial `.select().values()`, validated `bulk_create`, active-record `Record`, read-your-own-writes `db.atomic()`, and raw SQL / FTS5 / JSON1 |
| [Auto-Migrations Internals](docs/auto-migrations-internals.md) | Schema diffing (type, PK, nullability, and default changes), shadow-table rebuilds, destructive drop guards with safe additive fallbacks, and `_kiranadb_migrations` |
| [BlobCache & Performance Tuning](docs/blob-cache-and-performance.md) | Complete `BlobCache` async & sync API, automatic & explicit LRU eviction, restart-safe ticks, WAL reader sizing, chunked batching, and `EXPLAIN QUERY PLAN` |
| [Architecture & Concurrency](docs/architecture.md) | Layered architecture, OS-backed gates, `TxHandle` isolation, `sqlite3_stmt_readonly` routing, thread-local errors, and C-ABI (`include/kiranadb.h`) |
| [Use Cases & Advantages](docs/use-cases-and-advantages.md) | Creative desktop DAMs, local-first AI/RAG apps, developer telemetry tools, and cross-language embedded services |

---

## Build & Test from Source

```powershell
# 1. Build vendored SQLite 3.55.0 + native WAL pool (ReleaseSafe)
zig build -Doptimize=ReleaseSafe

# 2. Run native Zig unit tests (WAL pool, concurrency, transactions, BlobCache)
zig build test

# 3. Run full KiranaLang test suite (ORM, AutoMigrator, BlobCache, on-disk hardening)
kirana test

# 4. Verify source file size budgets (.krn <= 450 lines, .zig <= 800 lines)
./tools/check_src_sizes.ps1
```

---

## Part of the KiranaLang Ecosystem

- [KiranaLang](https://github.com/rvanveshana/kiranalang) — Pythonic language with VM & 100% Native AOT parity
- [KiranaUI](https://github.com/rvanveshana/kiranaui) — Zero-WebView reactive CSS native desktop UI engine
- [KiranaIMG](https://github.com/rvanveshana/kiranaimg) — Universal RAW/EXIF parser, pHash & 16-bit studio color engine
- [KiranaONNX](https://github.com/rvanveshana/kiranaonnx) — Local GPU/CPU ONNX Runtime bridge & `ModelHub`
- [KiranaVec](https://github.com/rvanveshana/kiranavec) — Pure-Kirana AOT vector similarity search & burst clustering
- [kproc](https://github.com/rvanveshana/kproc) — Zero-dependency interactive OS process control

---

## Sponsors & Contributing

**KiranaDB** is independent open-source software maintained by **Ravikirana Byadarahalli** under the **MIT License** ([LICENSE](LICENSE)).

| Tier | Sponsors | Support |
| :--- | :--- | :--- |
| **Founding & Platinum** | **[RV Anveshana](https://rvanveshana.com)** — *Open-Source Systems & AI Research* | [Corporate Sponsorship](https://rvanveshana.com/contact/) |
| **Gold & Community Backers** | *Your name or company logo here* | [Support via Razorpay (UPI / Card)](https://razorpay.me/@ravikiranabyadarahalli) |

Bug reports, benchmarks, documentation improvements, and pull requests are always welcome — see **[CONTRIBUTING.md](CONTRIBUTING.md)** to get started.
