# KiranaDB

[![Docs](https://img.shields.io/badge/docs-GitHub%20Pages-14b8a6.svg)](https://rvanveshana.github.io/kiranadb/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Engine: SQLite 3.55.0 WAL](https://img.shields.io/badge/SQLite-3.55.0%20WAL-0ea5e9.svg)](docs/topics/architecture-and-sqlite-engine.md)
[![Runtime: KiranaLang VM + AOT](https://img.shields.io/badge/KiranaLang-VM%20%2B%20Native%20AOT-10b981.svg)](https://rvanveshana.github.io/kiranalang/)
[![Sponsor: RV Anveshana](https://img.shields.io/badge/sponsor-RV%20Anveshana-8b5cf6.svg)](https://rvanveshana.com)

**Author:** Ravikirana Byadarahalli · **Sponsor:** [RV Anveshana](https://rvanveshana.com) · **[Documentation Site](https://rvanveshana.github.io/kiranadb/)**

**KiranaDB** is an embedded, pure-async SQLite ORM, declarative auto-migration engine, and zero-copy LRU `BlobCache` for **KiranaLang**. It bundles **SQLite 3.55.0** (compiled with `WAL`, `FTS5`, `JSON1`, `R-Tree`, and `SQLITE_DQS=0`) behind a ~1.7 MB Zig native bridge exposing a **1-writer / N-reader WAL pool**, **M:N-task-safe read-your-own-writes transactions**, **strict SQL-injection allowlists**, and a flat C-ABI (`include/kiranadb.h`) usable across the KiranaLang VM, Native AOT binaries, and polyglot C/Python/Rust/Zig hosts.

---

## First Steps

New to KiranaDB? Start with a runnable example in five minutes:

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

## Documentation Pathways

### Tutorials
Step-by-step hands-on walkthroughs building runnable KiranaDB programs from scratch.

- **[Tutorial 1: First Models and CRUD Operations](docs/tutorials/01-first-models-and-crud.md)** — Connect to SQLite, define models and fields, run `auto_migrate`, and execute create, query, update, and delete workflows.
- **[Tutorial 2: Queries, Relations, Transactions, and BlobCache](docs/tutorials/02-queries-relations-and-blobcache.md)** — Add `ForeignKey` relations, chain `QuerySet`s, run aggregations, execute atomic transactions, and cache binary thumbnails in `BlobCache`.

### How-to Guides
Task-focused recipes for day-to-day engineering, production tuning, and error recovery.

- **[Manage Connections and WAL Mode](docs/how-to/manage-connections-and-wal.md)** — On-disk WAL pools vs. `:memory:`, reader sizing, library discovery, concurrent async readers/writers, checkpoints, and deterministic close.
- **[Write Complex Queries](docs/how-to/write-complex-queries.md)** — Reusable base `QuerySet`s, wildcard-safe `contains`/`startswith`, keyset pagination, chunked bulk writes, avoiding N+1, and JSON1/FTS5/CTE raw SQL.
- **[Evolve Schemas Safely](docs/how-to/evolve-schemas-safely.md)** — Previewing plans with `plan_migrations`, fast additive changes, shadow-table rebuilds, Expand-Backfill-Contract renames, and backups.
- **[Tune BlobCache and Query Performance](docs/how-to/tune-blob-cache-and-performance.md)** — Sizing `BlobCache` budgets, cache-aside invalidation, equality-then-sort composite indexes, `.select().values()`, and `EXPLAIN QUERY PLAN`.
- **[Handle Errors and Transactions](docs/how-to/handle-errors-and-transactions.md)** — `db.atomic()` rules, automatic rollback, `UNIQUE` and `FOREIGN KEY` recovery, `DoesNotExist`, busy timeouts, and error diagnostics.

### Topic Guides
Architectural background, internals, and design trade-offs.

- **[Architecture and the Embedded SQLite 3.55.0 Engine](docs/topics/architecture-and-sqlite-engine.md)** — Layered Zig + SQLite bridge, OS-backed gates (`WinGate` / `PosixGate`), `TxHandle` ownership, `sqlite3_stmt_readonly` routing, and buffer passing.
- **[Auto-Migration Internals](docs/topics/auto-migration-internals.md)** — How `migrator.krn` diffs `ModelSpec` against `PRAGMA table_info` / `index_list`, handles `fallback_ops`, runs shadow-table rebuilds, and logs `_kiranadb_migrations`.
- **[QuerySet Evaluation Model](docs/topics/queryset-evaluation-model.md)** — Lazy immutable cloning, field and operator allowlists, `?` parameterization, lazy post-step column decoding, and hydration vs. lean projections.

### Reference
Exhaustive technical specifications for every class, method, field, operator, and C-ABI symbol.

- **[Models and Fields Reference](docs/reference/models-and-fields.md)** — `define_model`, `ModelSpec`, `Record`, `quote_ident`, `Field`, and all eight field factories with SQLite affinities and DDL rules.
- **[QuerySet API Reference](docs/reference/queryset-api.md)** — Every `QuerySet` builder method, allowlisted lookup operator, SQL compiler helper, and async terminator.
- **[BlobCache, Database, Driver, and C-ABI Reference](docs/reference/blob-cache-and-driver-api.md)** — `open_db`, `Database`, `open_blob_cache`, `BlobCache`, `SqliteDriver`, `load_native`, and `include/kiranadb.h`.

### API Reference
Generated module-by-module KDoc reference for every `.krn` source under `lib/` is published on the [KiranaDB Documentation Site](https://rvanveshana.github.io/kiranadb/) (`kiranadb`, `kiranadb.blob_cache`, `kiranadb.driver`, `kiranadb.fields`, `kiranadb.loader`, `kiranadb.migrator`, `kiranadb.model`, `kiranadb.queryset`).

---

## Build & Test from Source

```powershell
# 1. Build vendored SQLite 3.55.0 + native WAL pool (ReleaseSafe)
zig build -Doptimize=ReleaseSafe

# 2. Run native Zig unit tests (WAL pool, concurrency, transactions, BlobCache)
zig build test

# 3. Run full KiranaLang test suite (ORM, AutoMigrator, BlobCache, on-disk hardening)
kirana test

# 4. Verify source file size budgets (.krn <= 450 non-KDoc lines, .zig <= 800 lines)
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

Bug reports, benchmarks, documentation improvements, and pull requests are welcome — see **[CONTRIBUTING.md](CONTRIBUTING.md)** to get started.
