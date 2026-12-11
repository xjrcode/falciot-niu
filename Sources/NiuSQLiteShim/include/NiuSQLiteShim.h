#ifndef NIU_SQLITE_SHIM_H
#define NIU_SQLITE_SHIM_H

#include <sqlite3.h>

/// sqlite3_db_config is variadic, which Swift cannot call: this sets SQLITE_DBCONFIG_DEFENSIVE (no SQL can
/// corrupt the file: writable_schema, sqlite_dbpage and similar are refused) and turns off
/// SQLITE_DBCONFIG_TRUSTED_SCHEMA (functions with side effects cannot be reached from the file's own views and
/// triggers). Returns SQLITE_OK when both were applied.
int niu_sqlite_harden(sqlite3 *db);

/// Whether the two settings are in effect on `db` (1) or not (0), for the self-test.
int niu_sqlite_is_hardened(sqlite3 *db);

#endif
