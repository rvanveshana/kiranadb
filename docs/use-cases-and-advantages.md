# KiranaDB Use Cases & Advantages

**KiranaDB** delivers the operational reliability of **SQLite 3.55.0** with the ergonomics of a **Django-style pure-async ORM**, declarative auto-migrations, and a restart-safe zero-copy `BlobCache` — packaged in a single ~1.7 MB portable native library with zero external dependencies.

---

## Core Engineering Advantages

1. **Predictable Embedded SQLite Without Version Skew**: Vendors official SQLite 3.55.0 compiled with `WAL`, `FTS5`, `JSON1`, `R-Tree`, `SQLITE_THREADSAFE=1`, and strict `SQLITE_DQS=0`. Your app gets identical SQL behavior across Windows, Linux, and macOS without relying on whatever outdated `libsqlite3` happens to be installed on the user's machine.
2. **Smooth UI Responsiveness Under Heavy Background Writes**: An OS-backed 1-writer / N-reader WAL pool lets background indexing, EXIF ingestion, or AI scoring run batched writes while desktop UI frames keep reading concurrently at 60 FPS.
3. **True Read-Your-Own-Writes Transactions on an M:N Async Runtime**: Tokenized native `TxHandle` transactions keep reads and writes inside `db.atomic(fn)` strongly consistent even across cooperative task thread migrations, while isolating concurrent writers and keeping outer readers unblocked.
4. **Defense-in-Depth Query Safety**: Strict `QuerySet` operator allowlists, validated `select()` projections, allowlisted `ForeignKey(on_delete=...)` actions, `quote_ident` escaping, wildcard-safe `LIKE ? ESCAPE '\'` predicates, and synchronous closed-handle UAF guards eliminate entire classes of SQL injection and native memory bugs.
5. **Single-Binary Native AOT Readiness**: Declarative `ModelSpec` data structures compile cleanly with `kirana build` into standalone executables with zero runtime reflection and zero external migration script directories to bundle.
6. **Antivirus-Friendly Binary Caching**: Consolidating tens of thousands of temporary thumbnails into a single 8 KB-page WAL `BlobCache` eliminates per-file Windows Defender scans, NTFS MFT churn, and manual cache manifest bugs.

---

## Where KiranaDB Shines

### 1. Creative Desktop Studios (Photo, Video & Audio DAMs)
- Manage 100,000+ media catalogs with `composite_indexes`, quality metrics (`FloatField`), non-destructive edit recipes (`JsonField`), relational albums (`ForeignKey`), and binary thumbnail caches (`BlobCache`) inside portable project files.
- Fan out parallel `QuerySet` reads across WAL readers while background RAW decoders and AI taggers write batches concurrently.

### 2. Local-First AI, RAG & Knowledge Workbenches
- Store document chunks, conversation threads, user highlights, and packed `f32` embeddings (`BlobField`) completely offline with sub-millisecond cold starts.
- Combine built-in **FTS5** (`bm25` full-text ranking) and **JSON1** (`json_extract`) with KiranaVec vector similarity search for hybrid keyword + semantic retrieval.

### 3. Developer Tools, CLIs & Telemetry Collectors
- Ingest high-frequency build logs, benchmark runs, or local metrics via chunked `bulk_create` / `execute_many` while interactive search queries execute concurrently on WAL readers.
- Upgrade user databases safely across skipped releases using declarative `auto_migrate()` with built-in destructive-drop guards and `_kiranadb_migrations` audit history.

### 4. Polyglot Embedded Components
- Link the same compiled library (`kiranadb.dll` / `libkiranadb.so` / `libkiranadb.dylib`) and C header (`include/kiranadb.h`) from KiranaLang, Python (`ctypes`), C/C++, Rust, or Zig when multiple runtimes share one local SQLite WAL engine and `BlobCache`.

---

## When Not to Use KiranaDB

KiranaDB is built for **embedded, single-node, local-first storage**. If you need multi-node horizontal write scaling, high-concurrency multi-host network replication, or shared access over an SMB/NFS network mount (where SQLite WAL shared-memory locks are unsafe), choose a client-server database such as PostgreSQL.

---

## Explore the Documentation

- [Getting Started & Connections](getting-started-and-connections.md)
- [Models & Fields Reference](models-and-fields.md)
- [QuerySet, CRUD & Transactions](queryset-and-crud.md)
- [Auto-Migrations Internals](auto-migrations-internals.md)
- [BlobCache & Performance Tuning](blob-cache-and-performance.md)
- [Architecture & Concurrency](architecture.md)
