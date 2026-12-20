#pragma once
#include <stdint.h>
#include <stdbool.h>

// Subset of DuckDB's C ABI (v1.5.3, duckdb.h). Keep the six fields of
// duckdb_result, including the deprecated fields, in their original order.
typedef struct {
    uint64_t columns, rows, changed;
    void *column_data;
    char *error;
    void *internal_data;
} NiuDuckResult;

typedef struct {
    int (*create_config)(void **);
    int (*set_config)(void *, const char *, const char *);
    void (*destroy_config)(void **);
    int (*open_ext)(const char *, void **, void *, char **);
    int (*connect)(void *, void **);
    void (*disconnect)(void **);
    void (*close)(void **);
    uint64_t (*extract_statements)(void *, const char *, void **);
    void (*destroy_extracted)(void **);
    int (*query)(void *, const char *, NiuDuckResult *);
    void (*destroy_result)(NiuDuckResult *);
    const char *(*result_error)(NiuDuckResult *);
    uint64_t (*column_count)(NiuDuckResult *);
    uint64_t (*row_count)(NiuDuckResult *);
    const char *(*column_name)(NiuDuckResult *, uint64_t);
    int (*column_type)(NiuDuckResult *, uint64_t);
    char *(*value_varchar)(NiuDuckResult *, uint64_t, uint64_t);
    bool (*value_is_null)(NiuDuckResult *, uint64_t, uint64_t);
    void (*free)(void *);
    // A statement's columns before it runs, and results read a chunk (up to 2,048 rows) at a time.
    int (*prepare)(void *, const char *, void **);
    void (*destroy_prepare)(void **);
    uint64_t (*prepared_statement_column_count)(void *);
    char *(*prepared_statement_column_name)(void *, uint64_t);
    int (*prepared_statement_column_type)(void *, uint64_t);
    void *(*fetch_chunk)(NiuDuckResult);
    uint64_t (*data_chunk_get_size)(void *);
    void *(*data_chunk_get_vector)(void *, uint64_t);
    void *(*vector_get_data)(void *);
    uint64_t *(*vector_get_validity)(void *);
    void (*destroy_data_chunk)(void **);
} NiuDuckAPI;

bool niu_duck_load(const char *path, NiuDuckAPI *api);
