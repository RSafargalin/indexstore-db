// This source file is part of the Swift.org open source project.
// Licensed under Apache License v2.0 with Runtime Library Exception.
// See https://swift.org/LICENSE.txt for license information.

#include "CursorFaults.h"
#include <IndexStoreDB_Database/Database.h>
#include <IndexStoreDB_LLVMSupport/llvm_ADT_StringRef.h>
#include <lmdb.h>

using namespace IndexStoreDB;

bool removeUnitMetadata(const char *databasePath, const char *unitName) {
  MDB_env *env = nullptr;
  MDB_txn *txn = nullptr;
  MDB_dbi dbi;
  auto code = db::makeIDCodeFromString(unitName);
  MDB_val key{sizeof(code), &code};
  int rc = mdb_env_create(&env);
  if (!rc) rc = mdb_env_set_maxdbs(env, 14);
  if (!rc) rc = mdb_env_open(env, databasePath, 0, 0600);
  if (!rc) rc = mdb_txn_begin(env, nullptr, 0, &txn);
  if (!rc) rc = mdb_dbi_open(txn, "unit-info", 0, &dbi);
  if (!rc) rc = mdb_del(txn, dbi, &key, nullptr);
  if (!rc) {
    rc = mdb_txn_commit(txn);
    txn = nullptr;
  }
  if (txn) mdb_txn_abort(txn);
  if (env) mdb_env_close(env);
  return rc == 0;
}

// Keep the DB key and record length intact while making the stored unit name inconsistent.
bool corruptUnitMetadataName(const char *databasePath, const char *unitName) {
  MDB_env *env = nullptr;
  MDB_txn *txn = nullptr;
  MDB_dbi dbi;
  auto code = db::makeIDCodeFromString(unitName);
  MDB_val key{sizeof(code), &code};
  MDB_val value{};
  int rc = mdb_env_create(&env);
  if (!rc) rc = mdb_env_set_maxdbs(env, 14);
  if (!rc) rc = mdb_env_open(env, databasePath, 0, 0600);
  if (!rc) rc = mdb_txn_begin(env, nullptr, 0, &txn);
  if (!rc) rc = mdb_dbi_open(txn, "unit-info", 0, &dbi);
  if (!rc) rc = mdb_get(txn, dbi, &key, &value);
  if (!rc) {
    std::string bytes(static_cast<char *>(value.mv_data), value.mv_size);
    size_t position = bytes.rfind(unitName);
    if (position == std::string::npos) {
      rc = MDB_NOTFOUND;
    } else {
      bytes[position] = bytes[position] == 'Z' ? 'Y' : 'Z';
      value.mv_data = &bytes[0];
      rc = mdb_put(txn, dbi, &key, &value, 0);
    }
  }
  if (!rc) {
    rc = mdb_txn_commit(txn);
    txn = nullptr;
  }
  if (txn) mdb_txn_abort(txn);
  if (env) mdb_env_close(env);
  return rc == 0;
}

size_t databaseMapSize(const char *databasePath) {
  MDB_env *env = nullptr;
  MDB_envinfo info{};
  int rc = mdb_env_create(&env);
  if (!rc) rc = mdb_env_open(env, databasePath, MDB_RDONLY, 0600);
  if (!rc) rc = mdb_env_info(env, &info);
  if (env) mdb_env_close(env);
  return rc == 0 ? info.me_mapsize : 0;
}

int maximumKeySize(const char *databasePath) {
  MDB_env *env = nullptr;
  int rc = mdb_env_create(&env);
  if (!rc) rc = mdb_env_open(env, databasePath, 0, 0600);
  int size = rc == 0 ? mdb_env_get_maxkeysize(env) : 0;
  if (env) mdb_env_close(env);
  return size;
}
