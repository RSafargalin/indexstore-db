// This source file is part of the Swift.org open source project.
// Licensed under Apache License v2.0 with Runtime Library Exception.
// See https://swift.org/LICENSE.txt for license information.

#include "CursorFaults.h"
#include <lmdb.h>
#include <stddef.h>

#ifdef INDEXSTOREDB_TEST_FAILURES
extern void indexstoredb_test_set_cursor_failure(MDB_cursor_op operation, unsigned occurrence, int error, const char *table);

bool failSetKey(unsigned occurrence) {
  indexstoredb_test_set_cursor_failure(MDB_SET_KEY, occurrence, MDB_CORRUPTED, NULL);
  return true;
}

bool failNextMultiple(unsigned occurrence) {
  indexstoredb_test_set_cursor_failure(MDB_NEXT_MULTIPLE, occurrence, MDB_PAGE_NOTFOUND, NULL);
  return true;
}

bool failVisibilityLookup(void) {
  indexstoredb_test_set_cursor_failure(MDB_SET_KEY, 1, MDB_CORRUPTED, "unit-by-unit");
  return true;
}

void clearCursorFailure(void) {
  indexstoredb_test_set_cursor_failure(MDB_FIRST, 0, MDB_SUCCESS, NULL);
}
#else
bool failSetKey(unsigned occurrence) { return false; }
bool failNextMultiple(unsigned occurrence) { return false; }
bool failVisibilityLookup(void) { return false; }
void clearCursorFailure(void) {}
#endif

bool clearDatabaseTable(const char *databasePath, const char *table) {
  MDB_env *env = NULL;
  MDB_txn *txn = NULL;
  MDB_dbi dbi;
  int rc = mdb_env_create(&env);
  if (rc == 0) rc = mdb_env_set_maxdbs(env, 14);
  if (rc == 0) rc = mdb_env_open(env, databasePath, 0, 0600);
  if (rc == 0) rc = mdb_txn_begin(env, NULL, 0, &txn);
  if (rc == 0) rc = mdb_dbi_open(txn, table, 0, &dbi);
  if (rc == 0) rc = mdb_drop(txn, dbi, 0);
  if (rc == 0) {
    rc = mdb_txn_commit(txn);
    txn = NULL;
  }
  if (txn) mdb_txn_abort(txn);
  if (env) mdb_env_close(env);
  return rc == 0;
}
