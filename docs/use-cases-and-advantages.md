# KiranaDB Use Cases & Advantages

**KiranaDB** combines SQLite 3.55.0's battle-tested reliability with a **KiranaLang-native pure-async ORM**, declarative auto-migrations, and a zero-copy `BlobCache`—all inside a single portable ~1.7 MB native library.

---

## Key Advantages

1. **Zero-Config Production Reliability**: Ships official SQLite 3.55.0 (with FTS5, JSON1, and R-Tree enabled) compiled into a single native library—no database daemon to install, no Docker container, and no OS SQLite version skew.
2. **UI-Thread Safe by Design**: Pure-async 1-writer / N-reader WAL pooling ensures heavy background indexing, AI scoring, or bulk imports (`bulk_create`) never freeze native desktop UI frames.
3. **Django Ergonomics Without Web Framework Overhead**: Declarative models (`define_model`), eight typed fields including nested `JsonField` and enforced `ForeignKey`, immutable lazy `QuerySet`s, `db.atomic()` transactions, and built-in `auto_migrate()`—without importing megabytes of HTTP middleware.
4. **100% KiranaLang VM & Native AOT Parity**: Schema-as-data (`ModelSpec`) compiles cleanly into standalone `.exe` / ELF / Mach-O executables via `kirana build` with zero runtime reflection or external migration script folders to package.
5. **Safe Schema Evolution Out of the Box**: `auto_migrate()` diffs live SQLite tables declaratively, handles SQLite shadow-table rebuilds atomically, logs full DDL history in `_kiranadb_migrations`, and blocks accidental column drops unless `allow_destructive=true` is passed.
6. **Antivirus-Friendly Binary Media Caching**: Replacing tens of thousands of loose temp files with `BlobCache` eliminates Windows Defender per-file scan stalls and speeds up thumbnail grid scrolling by 5–10× on NTFS.

---

## Ideal Use Cases

### 1. Creative Desktop Studios (Photo, Video & Audio DAMs)
- Store 100,000+ asset metadata rows with `composite_indexes`, EXIF/AI quality scores (`FloatField`), non-destructive edit recipes (`JsonField`), relational albums (`ForeignKey`), and binary thumbnails (`BlobCache`) in portable local files.
- Fan out parallel `QuerySet` reads across WAL readers while background RAW/AI workers ingest new frames concurrently.

### 2. Local-First AI, RAG & Knowledge Applications
- Persist document chunks, chat histories, user annotations, and compact `f32` embedding vectors (`BlobField`) offline with instant cold start.
- Combine KiranaDB's built-in SQLite **FTS5** full-text search and **JSON1** (`json_extract`) with KiranaVec similarity search for hybrid keyword + vector retrieval.

### 3. Developer Tools, CLI Utilities & Telemetry Dashboards
- Ingest high-frequency metrics or build logs via chunked `execute_many` / `bulk_create` on the writer connection while interactive charting queries run concurrently on reader connections.
- Ship a single self-contained native binary whose schema upgrades automatically via `auto_migrate()`.

### 4. Polyglot Embedded Services
- Share one tuned WAL engine and `BlobCache` binary (`kiranadb.dll` / `libkiranadb.so` / `libkiranadb.dylib` + `include/kiranadb.h`) seamlessly across KiranaLang, Python, C/C++, Rust, and Zig components.

---

## Explore the Documentation

- [Getting Started & Connections](getting-started-and-connections.md)
- [Models & Fields Reference](models-and-fields.md)
- [QuerySet, CRUD & Transactions](queryset-and-crud.md)
- [Auto-Migrations Internals](auto-migrations-internals.md)
- [BlobCache & Performance Tuning](blob-cache-and-performance.md)
- [Architecture & Concurrency](architecture.md)
