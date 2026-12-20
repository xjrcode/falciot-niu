#include "NiuDuck.h"
#include <dlfcn.h>

// Keep the library loaded across sessions. A failed load never affects other drivers.
bool niu_duck_load(const char *path, NiuDuckAPI *api) {
    void *h = dlopen(path, RTLD_LOCAL | RTLD_NOW);
    if (!h) return false;
#define BIND(name) if (!(api->name = dlsym(h, "duckdb_" #name))) { dlclose(h); return false; }
    BIND(create_config)
    BIND(set_config)
    BIND(destroy_config)
    BIND(open_ext)
    BIND(connect)
    BIND(disconnect)
    BIND(close)
    BIND(extract_statements)
    BIND(destroy_extracted)
    BIND(query)
    BIND(destroy_result)
    BIND(result_error)
    BIND(column_count)
    BIND(row_count)
    BIND(column_name)
    BIND(column_type)
    BIND(value_varchar)
    BIND(value_is_null)
    BIND(free)
    BIND(prepare)
    BIND(destroy_prepare)
    BIND(prepared_statement_column_count)
    BIND(prepared_statement_column_name)
    BIND(prepared_statement_column_type)
    BIND(fetch_chunk)
    BIND(data_chunk_get_size)
    BIND(data_chunk_get_vector)
    BIND(vector_get_data)
    BIND(vector_get_validity)
    BIND(destroy_data_chunk)
#undef BIND
    return true;
}
