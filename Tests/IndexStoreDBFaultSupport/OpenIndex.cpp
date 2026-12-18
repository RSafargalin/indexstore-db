// This source file is part of the Swift.org open source project.
// Licensed under Apache License v2.0 with Runtime Library Exception.
// See https://swift.org/LICENSE.txt for license information.

#include "CursorFaults.h"
#include <IndexStoreDB_CIndexStoreDB/CIndexStoreDB.h>
#include <IndexStoreDB_Database/Database.h>
#include <IndexStoreDB_Database/ImportTransaction.h>
#include <IndexStoreDB_Support/Path.h>
#include <IndexStoreDB_Index/IndexSystem.h>
#include <IndexStoreDB_Index/IndexSystemDelegate.h>
#include <IndexStoreDB_Index/IndexStoreLibraryProvider.h>
#include <lmdb.h>
#include <cstdio>
#include <cstring>

using namespace IndexStoreDB;
using namespace IndexStoreDB::index;

namespace {
class TestLibraryProvider final : public IndexStoreLibraryProvider {
  IndexStoreLibraryRef Library;
public:
  explicit TestLibraryProvider(IndexStoreLibraryRef library) : Library(std::move(library)) {}
  IndexStoreLibraryRef getLibraryForStorePath(StringRef) override { return Library; }
};
}

void *createTestingIndex(const char *storePath, const char *databasePath,
                         const char *libraryPath, bool verified, bool readonly,
                         const char *visibleMainFile, size_t initialMapSize,
                         const char *const *names, size_t nameCount) {
  try {
    std::string error;
    auto library = loadIndexStoreLibrary(libraryPath, error);
    if (!library)
      return nullptr;
    CreationOptions options;
    options.wait = !readonly;
    options.listenToUnitEvents = false;
    options.verified = verified;
    options.readonly = readonly;
    if (verified && !readonly) {
      std::vector<std::string> expected;
      for (size_t i = 0; i < nameCount; ++i)
        expected.emplace_back(names[i]);
      options.verifiedExpectedUnitNames = std::move(expected);
    }
    llvm::Optional<size_t> size;
    if (initialMapSize)
      size = initialMapSize;
    auto index = IndexSystem::create(storePath, databasePath,
        std::make_shared<TestLibraryProvider>(library),
        std::make_shared<IndexSystemDelegate>(), options, size, error);
    if (!index) {
      std::fprintf(stderr, "%s\n", error.c_str());
      return nullptr;
    }
    if (visibleMainFile) {
      StringRef path(visibleMainFile);
      index->registerMainFiles(path, "test");
    }
    return indexstoredb_index_create_from_existing(&index);
  } catch (const std::exception &error) {
    std::fprintf(stderr, "%s\n", error.what());
    return nullptr;
  }
}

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

// Some compiler versions canonicalize include aliases before writing units.
// Exercise the real DB importer with independently specified associations.
bool createAliasAssociationFixture(const char *databasePath, const char *unitName,
                                   const char *recordName, const char *canonicalPath,
                                   const char *firstSpelling, const char *secondSpelling,
                                   bool omitSecond, bool conflictingMetadata) {
  try {
    std::string error;
    auto database = db::Database::create(databasePath, false, llvm::None, error);
    if (!database) return false;
    db::ImportTransaction transaction(database);
    db::UnitDataImport unit(transaction, unitName, llvm::sys::TimePoint<>(std::chrono::nanoseconds(1)));
    auto path = CanonicalFilePathRef::getAsCanonicalPath(canonicalPath);
    unit.setMainFile(path);
    unit.setRawUnitPaths("/", firstSpelling);
    unit.setOutFileIdentifier("alias.o");
    unit.setTarget("fixture-target");
    unit.setIsSystemUnit(false);
    unit.setSymbolProviderKind(SymbolProviderKind::Clang);
    unit.addProviderDependency(recordName, path, "Fixture", false, nullptr, firstSpelling);
    if (!omitSecond)
      unit.addProviderDependency(recordName, path, conflictingMetadata ? "Other" : "Fixture", false, nullptr, secondSpelling);
    unit.commit();
    transaction.commit();
    return true;
  } catch (const std::exception &) {
    return false;
  }
}

// Delete a single reverse edge, leaving the USR key and the other providers.
bool removeUSRProvider(const char *databasePath, const char *usr, const char *recordName) {
  MDB_env *env = nullptr;
  MDB_txn *txn = nullptr;
  MDB_cursor *cursor = nullptr;
  MDB_dbi dbi;
  auto keyCode = db::makeIDCodeFromString(usr);
  auto provider = db::makeIDCodeFromString(recordName);
  MDB_val key{sizeof(keyCode), &keyCode}, value{};
  int rc = mdb_env_create(&env);
  if (!rc) rc = mdb_env_set_maxdbs(env, 15);
  if (!rc) rc = mdb_env_open(env, databasePath, 0, 0600);
  if (!rc) rc = mdb_txn_begin(env, nullptr, 0, &txn);
  if (!rc) rc = mdb_dbi_open(txn, "usrs", 0, &dbi);
  if (!rc) rc = mdb_cursor_open(txn, dbi, &cursor);
  if (!rc) rc = mdb_cursor_get(cursor, &key, &value, MDB_SET_KEY);
  while (!rc) {
    if (value.mv_size >= sizeof(provider) && !memcmp(value.mv_data, &provider, sizeof(provider))) {
      rc = mdb_cursor_del(cursor, 0);
      if (!rc) { mdb_cursor_close(cursor); cursor = nullptr; rc = mdb_txn_commit(txn); txn = nullptr; }
      if (cursor) mdb_cursor_close(cursor);
      if (txn) mdb_txn_abort(txn);
      if (env) mdb_env_close(env);
      return rc == 0;
    }
    rc = mdb_cursor_get(cursor, &key, &value, MDB_NEXT_DUP);
  }
  if (cursor) mdb_cursor_close(cursor);
  if (txn) mdb_txn_abort(txn);
  if (env) mdb_env_close(env);
  return false;
}

// Retain the unit's dependency and all other provider/file pairs.
bool removeProviderFile(const char *databasePath, const char *recordName, const char *filePath) {
  MDB_env *env = nullptr;
  MDB_txn *txn = nullptr;
  MDB_cursor *cursor = nullptr;
  MDB_dbi dbi;
  auto provider = db::makeIDCodeFromString(recordName);
  auto file = db::makeIDCodeFromString(filePath);
  MDB_val key{sizeof(provider), &provider}, value{};
  int rc = mdb_env_create(&env);
  if (!rc) rc = mdb_env_set_maxdbs(env, 15);
  if (!rc) rc = mdb_env_open(env, databasePath, 0, 0600);
  if (!rc) rc = mdb_txn_begin(env, nullptr, 0, &txn);
  if (!rc) rc = mdb_dbi_open(txn, "provider-files", 0, &dbi);
  if (!rc) rc = mdb_cursor_open(txn, dbi, &cursor);
  if (!rc) rc = mdb_cursor_get(cursor, &key, &value, MDB_SET_KEY);
  while (!rc) {
    if (value.mv_size >= sizeof(file) && !memcmp(value.mv_data, &file, sizeof(file))) {
      rc = mdb_cursor_del(cursor, 0);
      if (!rc) { mdb_cursor_close(cursor); cursor = nullptr; rc = mdb_txn_commit(txn); txn = nullptr; }
      if (cursor) mdb_cursor_close(cursor);
      if (txn) mdb_txn_abort(txn);
      if (env) mdb_env_close(env);
      return rc == 0;
    }
    rc = mdb_cursor_get(cursor, &key, &value, MDB_NEXT_DUP);
  }
  if (cursor) mdb_cursor_close(cursor);
  if (txn) mdb_txn_abort(txn);
  if (env) mdb_env_close(env);
  return false;
}

bool enlargeFilename(const char *databasePath, const char *filePath, size_t length) {
  MDB_env *env = nullptr;
  MDB_txn *txn = nullptr;
  MDB_dbi dbi;
  auto file = db::makeIDCodeFromString(filePath);
  MDB_val key{sizeof(file), &file}, value{};
  int rc = mdb_env_create(&env);
  if (!rc) rc = mdb_env_set_maxdbs(env, 15);
  if (!rc) rc = mdb_env_open(env, databasePath, 0, 0600);
  if (!rc) rc = mdb_txn_begin(env, nullptr, 0, &txn);
  if (!rc) rc = mdb_dbi_open(txn, "filenames", 0, &dbi);
  if (!rc) rc = mdb_get(txn, dbi, &key, &value);
  if (!rc) {
    std::string bytes(static_cast<char *>(value.mv_data), value.mv_size);
    bytes.resize(sizeof(file) + length, 'x');
    value = MDB_val{bytes.size(), &bytes[0]};
    rc = mdb_put(txn, dbi, &key, &value, 0);
  }
  if (!rc) { rc = mdb_txn_commit(txn); txn = nullptr; }
  if (txn) mdb_txn_abort(txn);
  if (env) mdb_env_close(env);
  return rc == 0;
}

bool createFileOnlyUnit(const char *databasePath, const char *unitName, const char *filePath, size_t workDirLength) {
  try {
    std::string error;
    auto database = db::Database::create(databasePath, false, llvm::None, error);
    if (!database) return false;
    db::ImportTransaction transaction(database);
    db::UnitDataImport unit(transaction, unitName, llvm::sys::TimePoint<>(std::chrono::nanoseconds(1)));
    std::string workDir(workDirLength, 'd');
    if (!workDir.empty()) workDir[0] = '/';
    unit.setRawUnitPaths(workDir, {});
    unit.setOutFileIdentifier("file-only.o");
    unit.setTarget("fixture-target");
    unit.setIsSystemUnit(false);
    unit.setSymbolProviderKind(SymbolProviderKind::Clang);
    unit.addFileDependency(CanonicalFilePathRef::getAsCanonicalPath(filePath));
    unit.commit();
    transaction.commit();
    return true;
  } catch (const std::exception &) {
    return false;
  }
}

// Change only the redundant, normalized provider row. The raw unit association
// and the underlying compiler record remain intact.
bool changeProviderFileMetadata(const char *databasePath, const char *recordName,
    const char *filePath, const char *module, int systemFlag) {
  struct ProviderFileData {
    db::IDCode FileCode;
    db::IDCode UnitCode;
    db::IDCode ModuleNameCode;
    uint64_t NanoTime;
    bool IsSystem;
  };
  MDB_env *env = nullptr;
  MDB_txn *txn = nullptr;
  MDB_cursor *cursor = nullptr;
  MDB_dbi dbi;
  auto provider = db::makeIDCodeFromString(recordName);
  auto file = db::makeIDCodeFromString(filePath);
  MDB_val key{sizeof(provider), &provider}, value{};
  int rc = mdb_env_create(&env);
  if (!rc) rc = mdb_env_set_maxdbs(env, 15);
  if (!rc) rc = mdb_env_open(env, databasePath, 0, 0600);
  if (!rc) rc = mdb_txn_begin(env, nullptr, 0, &txn);
  if (!rc) rc = mdb_dbi_open(txn, "provider-files", 0, &dbi);
  if (!rc) rc = mdb_cursor_open(txn, dbi, &cursor);
  if (!rc) rc = mdb_cursor_get(cursor, &key, &value, MDB_SET_KEY);
  while (!rc) {
    if (value.mv_size == sizeof(ProviderFileData) && !memcmp(value.mv_data, &file, sizeof(file))) {
      ProviderFileData entry;
      memcpy(&entry, value.mv_data, sizeof(entry));
      if (module) entry.ModuleNameCode = db::makeIDCodeFromString(module);
      if (systemFlag >= 0) entry.IsSystem = systemFlag != 0;
      MDB_val replacement{sizeof(entry), &entry};
      rc = mdb_cursor_put(cursor, &key, &replacement, MDB_CURRENT);
      if (!rc) { mdb_cursor_close(cursor); cursor = nullptr; rc = mdb_txn_commit(txn); txn = nullptr; }
      if (cursor) mdb_cursor_close(cursor);
      if (txn) mdb_txn_abort(txn);
      if (env) mdb_env_close(env);
      return rc == 0;
    }
    rc = mdb_cursor_get(cursor, &key, &value, MDB_NEXT_DUP);
  }
  if (cursor) mdb_cursor_close(cursor);
  if (txn) mdb_txn_abort(txn);
  if (env) mdb_env_close(env);
  return false;
}
