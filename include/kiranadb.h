#ifndef KIRANADB_H
#define KIRANADB_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Column type constants returned by kdb_column_type */
#define KDB_TYPE_INT   1
#define KDB_TYPE_FLOAT 2
#define KDB_TYPE_TEXT  3
#define KDB_TYPE_BLOB  4
#define KDB_TYPE_NULL  5

const char* kdb_version(void);

/* WAL Connection Pool (1 serialized writer + N concurrent readers) */
void*       kdb_open(const char* path, int64_t reader_count, int64_t flags);
void        kdb_close(void* db);
const char* kdb_last_error(void* db); /* thread-local last error string */
int64_t     kdb_exec(void* db, const char* sql);
int64_t     kdb_begin(void* db);
int64_t     kdb_commit(void* db);
int64_t     kdb_rollback(void* db);
void*       kdb_tx_begin(void* db);    /* M:N-safe tokenized tx handle (usable with kdb_exec/kdb_prepare) */
int64_t     kdb_tx_commit(void* tx);
int64_t     kdb_tx_rollback(void* tx);
void        kdb_tx_close(void* tx);
int64_t     kdb_changes(void* db);
int64_t     kdb_last_insert_rowid(void* db);
int64_t     kdb_checkpoint(void* db);

/* Prepared Statements (read-only queries auto-route to WAL readers unless caller owns a tx) */
void*       kdb_prepare(void* db, const char* sql);
void        kdb_finalize(void* stmt);
int64_t     kdb_reset(void* stmt);
int64_t     kdb_stmt_changes(void* stmt);           /* lock-safe changes while stmt is open */
int64_t     kdb_stmt_last_insert_rowid(void* stmt); /* lock-safe rowid while stmt is open */
int64_t     kdb_bind_null(void* stmt, int64_t index, int64_t unused);
int64_t     kdb_bind_int(void* stmt, int64_t index, int64_t value);
int64_t     kdb_bind_double(void* stmt, int64_t index, double value);
int64_t     kdb_bind_text(void* stmt, int64_t index, const char* text);
int64_t     kdb_bind_blob(void* stmt, int64_t index, const uint8_t* data, size_t len);
int64_t     kdb_step(void* stmt); /* 1=ROW, 0=DONE, <0=ERROR */
int64_t     kdb_column_count(void* stmt);
int64_t     kdb_column_type(void* stmt, int64_t col, int64_t unused);
const char* kdb_column_name(void* stmt, int64_t col);
int64_t     kdb_column_int(void* stmt, int64_t col, int64_t unused);
double      kdb_column_double(void* stmt, int64_t col);
const char* kdb_column_text(void* stmt, int64_t col);
int64_t     kdb_column_bytes(void* stmt, int64_t col, int64_t unused);
int64_t     kdb_column_blob(void* stmt, int64_t col, uint8_t* out_buf, size_t cap);

/* Zero-Copy SQLite WAL LRU BlobCache */
void*   kdb_cache_open(const char* path, int64_t max_mb, int64_t flags);
void    kdb_cache_close(void* cache);
int64_t kdb_cache_put(void* cache, const char* key, const uint8_t* data, size_t len);
int64_t kdb_cache_size(void* cache, const char* key);
/* Returns -1 on miss, or true blob byte length n on hit (copies only if out_buf != NULL && n <= cap). */
int64_t kdb_cache_get(void* cache, const char* key, uint8_t* out_buf, size_t cap);
int64_t kdb_cache_delete(void* cache, const char* key);
int64_t kdb_cache_evict(void* cache, int64_t max_bytes, int64_t unused);
int64_t kdb_cache_stats(void* cache, int64_t kind, int64_t unused); /* 0=count, 1=total_bytes */

#ifdef __cplusplus
}
#endif

#endif /* KIRANADB_H */
