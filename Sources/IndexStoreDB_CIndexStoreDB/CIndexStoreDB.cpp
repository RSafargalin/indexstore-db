//===--- CIndexStoreDB.cpp ------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2018 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

#include <exception>
#include <IndexStoreDB_CIndexStoreDB/CIndexStoreDB.h>
#include <IndexStoreDB_CIndexStoreDB/CIndexStoreDB_Internal.h>
#include <IndexStoreDB_Index/IndexStoreLibraryProvider.h>
#include <IndexStoreDB_Index/IndexSystem.h>
#include <IndexStoreDB_Index/IndexSystemDelegate.h>
#include <IndexStoreDB_Support/Path.h>
#include <IndexStoreDB_Core/Symbol.h>
#include <IndexStoreDB_Database/Database.h>
#include <IndexStoreDB_Index/IndexStoreCXX.h>
#include <IndexStoreDB_LLVMSupport/llvm_ADT_IntrusiveRefCntPtr.h>
#include <IndexStoreDB_LLVMSupport/llvm_Support_ConvertUTF.h>
#include <Block.h>
#include <array>

using namespace IndexStoreDB;
using namespace index;
using namespace IndexStoreDB::internal;

static indexstoredb_symbol_kind_t toCSymbolKind(SymbolKind K);

namespace {

struct IndexStoreDBError {
  std::string message;
  IndexStoreDBError(StringRef message) : message(message.str()) {}
};

class BlockIndexStoreLibraryProvider : public IndexStoreLibraryProvider {
  indexstore_library_provider_t callback;

public:
  BlockIndexStoreLibraryProvider(indexstore_library_provider_t callback)
      : callback(Block_copy(callback)) {}
  ~BlockIndexStoreLibraryProvider() {
    Block_release(callback);
  }

  IndexStoreLibraryRef getLibraryForStorePath(StringRef storePath) override {
    indexstore_functions_t api;
    if (auto lib = callback(storePath.str().c_str())) {
      auto *obj = (Object<IndexStoreLibraryRef> *)lib;
      return obj->value;
    } else {
      return nullptr;
    }
  }
};

struct DelegateEvent {
  indexstoredb_delegate_event_kind_t kind;
  uint64_t count;
  StoreUnitInfo *outOfDateUnitInfo = nullptr;
  uint64_t outOfDateModTime = 0;
  std::string outOfDateTriggerFile;
  std::string outOfDateTriggerDescription;
  bool outOfDateIsSynchronous = false;
};

class BlockIndexSystemDelegate: public IndexSystemDelegate {
  indexstoredb_delegate_event_receiver_t callback;
public:
  BlockIndexSystemDelegate(indexstoredb_delegate_event_receiver_t callback) : callback(Block_copy(callback)) {}
  ~BlockIndexSystemDelegate() { Block_release(callback); }

  void processingAddedPending(unsigned NumActions) override {
    DelegateEvent event{INDEXSTOREDB_EVENT_PROCESSING_ADDED_PENDING, NumActions};
    callback(&event);
  }
  void processingCompleted(unsigned NumActions) override {
    DelegateEvent event{INDEXSTOREDB_EVENT_PROCESSING_COMPLETED, NumActions};
    callback(&event);
  }

  void unitIsOutOfDate(StoreUnitInfo unitInfo, OutOfDateFileTriggerRef trigger,
                       bool synchronous) override {
    DelegateEvent event{
        INDEXSTOREDB_EVENT_UNIT_OUT_OF_DATE,
        0,
        &unitInfo,
        (uint64_t)std::chrono::duration_cast<std::chrono::nanoseconds>(
            trigger->getModTime().time_since_epoch())
            .count(),
        trigger->getPath(),
        trigger->description(),
        synchronous};
    callback(&event);
  }
};

} // end anonymous namespace

indexstoredb_creation_options_t
indexstoredb_creation_options_create(void) {
  return new CreationOptions();
}

void
indexstoredb_creation_options_dispose(indexstoredb_creation_options_t c_options) {
  auto *options = static_cast<CreationOptions *>(c_options);
  delete options;
}

void
indexstoredb_creation_options_add_prefix_mapping(indexstoredb_creation_options_t c_options,
                                                 const char *path_prefix,
                                                 const char *remapped_path_prefix) {
  auto *options = static_cast<CreationOptions *>(c_options);
  options->indexStoreOptions.addPrefixMapping(path_prefix, remapped_path_prefix);
}

void
indexstoredb_creation_options_listen_to_unit_events(indexstoredb_creation_options_t c_options,
                                                        bool listenToUnitEvents) {
  auto *options = static_cast<CreationOptions *>(c_options);
  options->listenToUnitEvents = listenToUnitEvents;
}

void
indexstoredb_creation_options_enable_out_of_date_file_watching(indexstoredb_creation_options_t c_options,
                                                               bool enableOutOfDateFileWatching) {
  auto *options = static_cast<CreationOptions *>(c_options);
  options->enableOutOfDateFileWatching = enableOutOfDateFileWatching;
}

void
indexstoredb_creation_options_readonly(indexstoredb_creation_options_t c_options,
                                           bool readonly) {
  auto *options = static_cast<CreationOptions *>(c_options);
  options->readonly = readonly;
}

void
indexstoredb_creation_options_wait(indexstoredb_creation_options_t c_options,
                                       bool wait) {
  auto *options = static_cast<CreationOptions *>(c_options);
  options->wait = wait;
}

void
indexstoredb_creation_options_use_explicit_output_units(indexstoredb_creation_options_t c_options,
                                                            bool useExplicitOutputUnits) {
  auto *options = static_cast<CreationOptions *>(c_options);
  options->useExplicitOutputUnits = useExplicitOutputUnits;
}

void
indexstoredb_creation_options_verified(indexstoredb_creation_options_t c_options, bool verified) {
  static_cast<CreationOptions *>(c_options)->verified = verified;
}

void indexstoredb_creation_options_verified_unit_names(indexstoredb_creation_options_t c_options,
                                                       const char *const *names, size_t count) {
  std::vector<std::string> expected;
  expected.reserve(count);
  for (size_t i = 0; i < count; ++i)
    expected.emplace_back(names[i]);
  static_cast<CreationOptions *>(c_options)->verifiedExpectedUnitNames = std::move(expected);
}

indexstoredb_index_t
indexstoredb_index_create(const char *storePath, const char *databasePath,
                          indexstore_library_provider_t libProvider,
                          indexstoredb_delegate_event_receiver_t delegateCallback,
                          indexstoredb_creation_options_t cOptions,
                          indexstoredb_error_t *error) {

  auto delegate = std::make_shared<BlockIndexSystemDelegate>(delegateCallback);
  auto libProviderObj = std::make_shared<BlockIndexStoreLibraryProvider>(libProvider);
  auto options = static_cast<CreationOptions *>(cOptions);

  std::string errMsg;
  if (auto index =
          IndexSystem::create(storePath, databasePath, libProviderObj, delegate,
                              *options, llvm::None, errMsg)) {

    return make_object(index);

  } else if (error) {
    *error = (indexstoredb_error_t)new IndexStoreDBError(errMsg);
  }
  return nullptr;
}

indexstoredb_index_t
indexstoredb_index_create_from_existing(void *opaqueIndexSystem) {
  std::shared_ptr<IndexSystem> *indexSystem = static_cast<std::shared_ptr<IndexSystem> *>(opaqueIndexSystem);
  return make_object(*indexSystem);
}

void indexstoredb_index_add_delegate(indexstoredb_index_t index,
                                     indexstoredb_delegate_event_receiver_t delegateCallback) {
  auto delegate = std::make_shared<BlockIndexSystemDelegate>(delegateCallback);
  auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
  obj->value->addDelegate(std::move(delegate));
}

indexstoredb_indexstore_library_t
indexstoredb_load_indexstore_library(const char *dylibPath,
                                     indexstoredb_error_t *error) {
  std::string errMsg;
  if (auto lib = loadIndexStoreLibrary(dylibPath, errMsg)) {
    return make_object(lib);
  } else if (error) {
    *error = (indexstoredb_error_t)new IndexStoreDBError(errMsg);
  }
  return nullptr;
}

unsigned indexstoredb_format_version(indexstoredb_indexstore_library_t lib) {
  auto obj = (Object<std::shared_ptr<indexstore::IndexStoreLibrary>> *)lib;
  return obj->value->api().format_version();
}

unsigned indexstoredb_store_version(indexstoredb_indexstore_library_t lib) {
  auto obj = (Object<std::shared_ptr<indexstore::IndexStoreLibrary>> *)lib;
  const indexstore_functions_t &api = obj->value->api();
  if (api.version) {
    return api.version();
  }
  return 0;
}

void indexstoredb_index_poll_for_unit_changes_and_wait(indexstoredb_index_t index, bool isInitialScan) {
  auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
  obj->value->pollForUnitChangesAndWait(isInitialScan);
}

void indexstoredb_index_process_units_for_output_paths_and_wait(indexstoredb_index_t index,
                                                                const char *const *outputPaths,
                                                                size_t count) {
  auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
  SmallVector<StringRef, 32> strVec;
  strVec.reserve(count);
  for (unsigned i = 0; i != count; ++i)
    strVec.push_back(outputPaths[i]);
  obj->value->processUnitsForOutputPathsAndWait(strVec);
}

void indexstoredb_index_add_unit_out_file_paths(indexstoredb_index_t index,
                                                const char *const *paths, size_t count,
                                                bool waitForProcessing) {
  auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
  SmallVector<StringRef, 32> strVec;
  strVec.reserve(count);
  for (unsigned i = 0; i != count; ++i)
    strVec.push_back(paths[i]);
  return obj->value->addUnitOutFilePaths(strVec, waitForProcessing);
}

void indexstoredb_index_remove_unit_out_file_paths(indexstoredb_index_t index,
                                                   const char *const *paths, size_t count,
                                                   bool waitForProcessing) {
  auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
  SmallVector<StringRef, 32> strVec;
  strVec.reserve(count);
  for (unsigned i = 0; i != count; ++i)
    strVec.push_back(paths[i]);
  return obj->value->removeUnitOutFilePaths(strVec, waitForProcessing);
}

indexstoredb_delegate_event_kind_t
indexstoredb_delegate_event_get_kind(indexstoredb_delegate_event_t event) {
  return reinterpret_cast<DelegateEvent *>(event)->kind;
}

uint64_t indexstoredb_delegate_event_get_count(indexstoredb_delegate_event_t event) {
  return reinterpret_cast<DelegateEvent *>(event)->count;
}

indexstoredb_unit_info_t
indexstoredb_delegate_event_get_outofdate_unit_info(indexstoredb_delegate_event_t event) {
  return reinterpret_cast<DelegateEvent *>(event)->outOfDateUnitInfo;
}

uint64_t indexstoredb_delegate_event_get_outofdate_modtime(indexstoredb_delegate_event_t event) {
  return reinterpret_cast<DelegateEvent *>(event)->outOfDateModTime;
}

bool indexstoredb_delegate_event_get_outofdate_is_synchronous(indexstoredb_delegate_event_t event) {
  return reinterpret_cast<DelegateEvent *>(event)->outOfDateIsSynchronous;
}

const char *
indexstoredb_delegate_event_get_outofdate_trigger_original_file(indexstoredb_delegate_event_t event) {
  DelegateEvent *evt = reinterpret_cast<DelegateEvent *>(event);
  if (evt->outOfDateUnitInfo)
    return evt->outOfDateTriggerFile.c_str();
  else
    return nullptr;
}

const char *
indexstoredb_delegate_event_get_outofdate_trigger_description(indexstoredb_delegate_event_t event) {
  DelegateEvent *evt = reinterpret_cast<DelegateEvent *>(event);
  if (evt->outOfDateUnitInfo)
    return evt->outOfDateTriggerDescription.c_str();
  else
    return nullptr;
}

bool
indexstoredb_index_symbol_occurrences_by_usr(
    indexstoredb_index_t index,
    const char *usr,
    uint64_t roles,
    indexstoredb_symbol_occurrence_receiver_t receiver)
{
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachSymbolOccurrenceByUSR(usr, (SymbolRoleSet)roles,
      [&](SymbolOccurrenceRef Occur) -> bool {
        return receiver((indexstoredb_symbol_occurrence_t)Occur.get());
      });
  } catch (const std::exception &) {
    return false;
  }
}

bool
indexstoredb_index_related_symbol_occurrences_by_usr(
    indexstoredb_index_t index,
    const char *usr,
    uint64_t roles,
    indexstoredb_symbol_occurrence_receiver_t receiver)
{
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachRelatedSymbolOccurrenceByUSR(usr, (SymbolRoleSet)roles,
      [&](SymbolOccurrenceRef Occur) -> bool {
        return receiver((indexstoredb_symbol_occurrence_t)Occur.get());
      });
  } catch (const std::exception &) {
    return false;
  }
}

bool
indexstoredb_index_symbols_contained_in_file_path(_Nonnull indexstoredb_index_t index,
                                                   const char *_Nonnull path,
                                                   _Nonnull indexstoredb_symbol_receiver_t receiver) {
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachSymbolInFilePath(path, [&](SymbolRef Symbol) -> bool {
      return receiver((indexstoredb_symbol_receiver_t)Symbol.get());
    });
  } catch (const std::exception &) {
    return false;
  }
}

bool
indexstoredb_index_symbol_occurrences_in_file_path(_Nonnull indexstoredb_index_t index,
                                                    const char *_Nonnull path,
                                                    _Nonnull indexstoredb_symbol_occurrence_receiver_t receiver) {
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachSymbolOccurrenceInFilePath(path, [&](SymbolOccurrenceRef Occur) -> bool {
      return receiver((indexstoredb_symbol_occurrence_t)Occur.get());
    });
  } catch (const std::exception &) {
    return false;
  }
}

const char *
indexstoredb_symbol_usr(indexstoredb_symbol_t symbol) {
  auto value = (Symbol *)symbol;
  return value->getUSR().c_str();
}

indexstoredb_language_t
indexstoredb_symbol_language(_Nonnull indexstoredb_symbol_t symbol) {
  auto value = (Symbol *)symbol;
  switch (value->getLanguage()) {
  case IndexStoreDB::SymbolLanguage::C:
    return INDEXSTOREDB_LANGUAGE_C;
  case IndexStoreDB::SymbolLanguage::ObjC:
    return INDEXSTOREDB_LANGUAGE_OBJC;
  case IndexStoreDB::SymbolLanguage::CXX:
    return INDEXSTOREDB_LANGUAGE_CXX;
  case IndexStoreDB::SymbolLanguage::Swift:
    return INDEXSTOREDB_LANGUAGE_SWIFT;
  }
}

const char *
indexstoredb_symbol_name(indexstoredb_symbol_t symbol) {
  auto value = (Symbol *)symbol;
  return value->getName().c_str();
}

indexstoredb_symbol_kind_t
indexstoredb_symbol_kind(indexstoredb_symbol_t symbol) {
  auto value = (Symbol *)symbol;
  return toCSymbolKind(value->getSymbolKind());
}

uint64_t
indexstoredb_symbol_properties(indexstoredb_symbol_t symbol) {
  auto value = (Symbol *)symbol;
  return value->getSymbolProperties().toRaw();
}

bool
indexstoredb_index_symbol_names(indexstoredb_index_t index, indexstoredb_symbol_name_receiver receiver) {
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachSymbolName([&](StringRef ref) -> bool {
      return receiver(ref.str().c_str());
    });
  } catch (const std::exception &) {
    return false;
  }
}

bool
indexstoredb_index_canonical_symbol_occurences_by_name(
  indexstoredb_index_t index,
  const char *_Nonnull symbolName,
  indexstoredb_symbol_occurrence_receiver_t receiver)
{
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachCanonicalSymbolOccurrenceByName(symbolName, [&](SymbolOccurrenceRef occur) -> bool {
      return receiver((indexstoredb_symbol_occurrence_t)occur.get());
    });
  } catch (const std::exception &) {
    return false;
  }
}

bool
indexstoredb_index_canonical_symbol_occurences_containing_pattern(
  indexstoredb_index_t index,
  const char *_Nonnull pattern,
  bool anchorStart,
  bool anchorEnd,
  bool subsequence,
  bool ignoreCase,
  indexstoredb_symbol_occurrence_receiver_t receiver)
{
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachCanonicalSymbolOccurrenceContainingPattern(
      pattern,
      anchorStart,
      anchorEnd,
      subsequence,
      ignoreCase,
      [&](SymbolOccurrenceRef occur
    ) -> bool {
        return receiver((indexstoredb_symbol_occurrence_t)occur.get());
    });
  } catch (const std::exception &) {
    return false;
  }
}

indexstoredb_symbol_t
indexstoredb_symbol_occurrence_symbol(indexstoredb_symbol_occurrence_t occur) {
  auto value = (SymbolOccurrence *)occur;
  return (indexstoredb_symbol_t)value->getSymbol().get();
}

uint64_t
indexstoredb_symbol_relation_get_roles(indexstoredb_symbol_relation_t relation) {
  auto value = (SymbolRelation *)relation;
  return value->getRoles().toRaw();
}

indexstoredb_symbol_t
indexstoredb_symbol_relation_get_symbol(indexstoredb_symbol_relation_t relation) {
  auto value = (SymbolRelation *)relation;
  return (indexstoredb_symbol_t)(value->getSymbol().get());
}

bool
indexstoredb_symbol_occurrence_relations(indexstoredb_symbol_occurrence_t occurrence,
                                         bool(^applier)(indexstoredb_symbol_relation_t)) {
  auto value = (SymbolOccurrence *)occurrence;
  ArrayRef<SymbolRelation> relations = value->getRelations();
  for (auto &rel : relations) {
    if(!applier((indexstoredb_symbol_relation_t)&rel)) {
      return false;
    }
  }
  return true;
}

indexstoredb_symbol_provider_kind_t
indexstoredb_symbol_occurrence_symbol_provider_kind(indexstoredb_symbol_occurrence_t occur) {
  auto value = (SymbolOccurrence *)occur;
  SymbolProviderKind symbolProvider = value->getSymbolProviderKind();
  switch (value->getSymbolProviderKind()) {
  case IndexStoreDB::SymbolProviderKind::Clang:
    return INDEXSTOREDB_SYMBOL_PROVIDER_KIND_CLANG;
  case IndexStoreDB::SymbolProviderKind::Swift:
    return INDEXSTOREDB_SYMBOL_PROVIDER_KIND_SWIFT;
  }
}

uint64_t
indexstoredb_symbol_occurrence_roles(indexstoredb_symbol_occurrence_t occur) {
  auto value = (SymbolOccurrence *)occur;
  return (uint64_t)value->getRoles();
}

const char *indexstoredb_symbol_occurrence_unit_name(indexstoredb_symbol_occurrence_t occur) {
  return reinterpret_cast<SymbolOccurrence *>(occur)->getUnitName().c_str();
}

const char *indexstoredb_symbol_occurrence_record_name(indexstoredb_symbol_occurrence_t occur) {
  return reinterpret_cast<SymbolOccurrence *>(occur)->getRecordName().c_str();
}

const char *indexstoredb_symbol_occurrence_target(indexstoredb_symbol_occurrence_t occur) {
  return reinterpret_cast<SymbolOccurrence *>(occur)->getTarget().c_str();
}

indexstoredb_symbol_location_t indexstoredb_symbol_occurrence_location(
    indexstoredb_symbol_occurrence_t occur) {
  auto value = (SymbolOccurrence *)occur;
  return (indexstoredb_symbol_location_t)&value->getLocation();
}

const char *
indexstoredb_symbol_location_path(indexstoredb_symbol_location_t loc) {
  auto obj = (SymbolLocation *)loc;
  return obj->getPath().getPathString().c_str();
}

uint64_t
indexstoredb_symbol_location_timestamp(indexstoredb_symbol_location_t loc) {
  auto obj = (SymbolLocation *)loc;
  // Up until C++20 the reference date of time_since_epoch is undefined but according to
  // https://en.cppreference.com/w/cpp/chrono/system_clock most implementations use Unix Time.
  // Since C++20, system_clock is defined to measure time since 1/1/1970.
  // We rely on `time_since_epoch` always returning the nanoseconds since 1/1/1970.
  return obj->getPath().getModificationTime().time_since_epoch().count();
}

const char *
indexstoredb_symbol_location_module_name(indexstoredb_symbol_location_t loc) {
  auto obj = (SymbolLocation *)loc;
  return obj->getPath().getModuleName().c_str();
}

bool
indexstoredb_symbol_location_is_system(indexstoredb_symbol_location_t loc) {
  auto obj = (SymbolLocation *)loc;
  return obj->isSystem();
}

int
indexstoredb_symbol_location_line(indexstoredb_symbol_location_t loc) {
  auto obj = (SymbolLocation *)loc;
  return obj->getLine();
}

int
indexstoredb_symbol_location_column_utf8(indexstoredb_symbol_location_t loc) {
  auto obj = (SymbolLocation *)loc;
  return obj->getColumn();
}

indexstoredb_object_t indexstoredb_retain(indexstoredb_object_t obj) {
  if (obj)
    ((ObjectBase *)obj)->Retain();
  return obj;
}

void
indexstoredb_release(indexstoredb_object_t obj) {
  if (obj)
    ((ObjectBase *)obj)->Release();
}

void indexstoredb_creation_options_database_sizes(void *options, size_t initial, size_t maximum) {
  auto *creation = static_cast<CreationOptions *>(options);
  creation->initialDatabaseSize = initial ? llvm::Optional<size_t>(initial) : llvm::None;
  creation->maximumDatabaseSize = maximum ? llvm::Optional<size_t>(maximum) : llvm::None;
}

bool indexstoredb_error_is_work_limit_exceeded(indexstoredb_error_t error) {
  return static_cast<IndexStoreDBError *>(error)->message == db::WorkLimitError;
}

bool indexstoredb_error_is_incomplete_import(indexstoredb_error_t error) {
  return ((IndexStoreDBError *)error)->message == IncompleteImportError;
}

const char *
indexstoredb_error_get_description(indexstoredb_error_t error) {
  return ((IndexStoreDBError *)error)->message.c_str();
}

void
indexstoredb_error_dispose(indexstoredb_error_t error) {
  if (error)
   delete (IndexStoreDBError *)error;
}

static indexstoredb_symbol_kind_t toCSymbolKind(SymbolKind K) {
  switch (K) {
  case SymbolKind::Unknown:
    return INDEXSTOREDB_SYMBOL_KIND_UNKNOWN;
  case SymbolKind::Module:
    return INDEXSTOREDB_SYMBOL_KIND_MODULE;
  case SymbolKind::Namespace:
    return INDEXSTOREDB_SYMBOL_KIND_NAMESPACE;
  case SymbolKind::NamespaceAlias:
    return INDEXSTOREDB_SYMBOL_KIND_NAMESPACEALIAS;
  case SymbolKind::Macro:
    return INDEXSTOREDB_SYMBOL_KIND_MACRO;
  case SymbolKind::Enum:
    return INDEXSTOREDB_SYMBOL_KIND_ENUM;
  case SymbolKind::Struct:
    return INDEXSTOREDB_SYMBOL_KIND_STRUCT;
  case SymbolKind::Class:
    return INDEXSTOREDB_SYMBOL_KIND_CLASS;
  case SymbolKind::Protocol:
    return INDEXSTOREDB_SYMBOL_KIND_PROTOCOL;
  case SymbolKind::Extension:
    return INDEXSTOREDB_SYMBOL_KIND_EXTENSION;
  case SymbolKind::Union:
    return INDEXSTOREDB_SYMBOL_KIND_UNION;
  case SymbolKind::TypeAlias:
    return INDEXSTOREDB_SYMBOL_KIND_TYPEALIAS;
  case SymbolKind::Function:
    return INDEXSTOREDB_SYMBOL_KIND_FUNCTION;
  case SymbolKind::Variable:
    return INDEXSTOREDB_SYMBOL_KIND_VARIABLE;
  case SymbolKind::Parameter:
    return INDEXSTOREDB_SYMBOL_KIND_PARAMETER;
  case SymbolKind::Field:
    return INDEXSTOREDB_SYMBOL_KIND_FIELD;
  case SymbolKind::EnumConstant:
    return INDEXSTOREDB_SYMBOL_KIND_ENUMCONSTANT;
  case SymbolKind::InstanceMethod:
    return INDEXSTOREDB_SYMBOL_KIND_INSTANCEMETHOD;
  case SymbolKind::ClassMethod:
    return INDEXSTOREDB_SYMBOL_KIND_CLASSMETHOD;
  case SymbolKind::StaticMethod:
    return INDEXSTOREDB_SYMBOL_KIND_STATICMETHOD;
  case SymbolKind::InstanceProperty:
    return INDEXSTOREDB_SYMBOL_KIND_INSTANCEPROPERTY;
  case SymbolKind::ClassProperty:
    return INDEXSTOREDB_SYMBOL_KIND_CLASSPROPERTY;
  case SymbolKind::StaticProperty:
    return INDEXSTOREDB_SYMBOL_KIND_STATICPROPERTY;
  case SymbolKind::Constructor:
    return INDEXSTOREDB_SYMBOL_KIND_CONSTRUCTOR;
  case SymbolKind::Destructor:
    return INDEXSTOREDB_SYMBOL_KIND_DESTRUCTOR;
  case SymbolKind::ConversionFunction:
    return INDEXSTOREDB_SYMBOL_KIND_CONVERSIONFUNCTION;
  case SymbolKind::Concept:
    return INDEXSTOREDB_SYMBOL_KIND_CONCEPT;
  case SymbolKind::CommentTag:
    return INDEXSTOREDB_SYMBOL_KIND_COMMENTTAG;
  default:
    return INDEXSTOREDB_SYMBOL_KIND_UNKNOWN;
  }
}

const char *
indexstoredb_unit_info_main_file_path(indexstoredb_unit_info_t info) {
  auto obj = (const StoreUnitInfo *)info;
  return obj->MainFilePath.getPath().c_str();
}

const char *
indexstoredb_unit_info_unit_name(indexstoredb_unit_info_t info) {
  auto obj = (const StoreUnitInfo *)info;
  return obj->UnitName.c_str();
}

bool
indexstoredb_index_units_containing_file(
  indexstoredb_index_t index,
  const char *path,
  indexstoredb_unit_info_receiver receiver)
{
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachMainUnitContainingFile(path, [&](const StoreUnitInfo &unitInfo) -> bool {
      return receiver((indexstoredb_unit_info_receiver)&unitInfo);
    });
  } catch (const std::exception &) {
    return false;
  }
}

bool
indexstoredb_index_files_included_by_file(
  indexstoredb_index_t index,
  const char *path,
  indexstoredb_file_includes_receiver receiver)
{
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachFileIncludedByFile(path, [&](const CanonicalFilePathRef &sourcePath, unsigned line) -> bool {
      return receiver(sourcePath.getPath().str().c_str(), line);
    });
  } catch (const std::exception &) {
    return false;
  }
}

bool
indexstoredb_index_files_including_file(
  indexstoredb_index_t index,
  const char *path,
  indexstoredb_file_includes_receiver receiver)
{
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachFileIncludingFile(path, [&](const CanonicalFilePathRef &sourcePath, unsigned line) -> bool {
      return receiver(sourcePath.getPath().str().c_str(), line);
    });
  } catch (const std::exception &) {
    return false;
  }
}

bool
indexstoredb_index_includes_of_unit(
  indexstoredb_index_t index,
  const char *unitName,
  indexstoredb_unit_includes_receiver receiver)
{
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachIncludeOfUnit(unitName, [&](CanonicalFilePathRef sourcePath, CanonicalFilePathRef targetPath, unsigned line)->bool {
      return receiver(sourcePath.getPath().str().c_str(), targetPath.getPath().str().c_str(), line);
    });
  } catch (const std::exception &) {
    return false;
  }
}

bool
indexstoredb_index_unit_tests_referenced_by_main_files(
  _Nonnull indexstoredb_index_t index,
   const char *_Nonnull const *_Nonnull cMainFilePaths,
   size_t count,
  _Nonnull indexstoredb_symbol_occurrence_receiver_t receiver
) {
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    SmallVector<StringRef, 2> mainFilePaths;
    for (size_t i = 0; i < count; ++i) {
      mainFilePaths.push_back(cMainFilePaths[i]);
    }
    return obj->value->foreachUnitTestSymbolReferencedByMainFiles(mainFilePaths, [&](SymbolOccurrenceRef occur) -> bool {
      return receiver((indexstoredb_symbol_occurrence_t)occur.get());
    });
  } catch (const std::exception &) {
    return false;
  }
}

bool
indexstoredb_index_unit_tests(
  _Nonnull indexstoredb_index_t index,
  _Nonnull indexstoredb_symbol_occurrence_receiver_t receiver
) {
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    return obj->value->foreachUnitTestSymbol([&](SymbolOccurrenceRef occur) -> bool {
      return receiver((indexstoredb_symbol_occurrence_t)occur.get());
    });
  } catch (const std::exception &) {
    return false;
  }
}

INDEXSTOREDB_PUBLIC uint64_t
indexstoredb_timestamp_of_latest_unit_for_file(
  _Nonnull indexstoredb_index_t index,
  const char *_Nonnull fileName
) {
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    llvm::Optional<llvm::sys::TimePoint<>> timePoint = obj->value->timestampOfLatestUnitForFile(fileName);
    if (timePoint) {
      // Up until C++20 the reference date of time_since_epoch is undefined but according to
      // https://en.cppreference.com/w/cpp/chrono/system_clock most implementations use Unix Time.
      // Since C++20, system_clock is defined to measure time since 1/1/1970.
      // We rely on `time_since_epoch` always returning the nanoseconds since 1/1/1970.
      return timePoint->time_since_epoch().count();
    }
    return 0;
  } catch (const std::exception &) {
    return 0;
  }
}

INDEXSTOREDB_PUBLIC uint64_t
indexstoredb_timestamp_of_unit_for_output_path(
  _Nonnull indexstoredb_index_t index,
  const char *_Nonnull unitOutputPath
) {
  try {
    auto obj = (Object<std::shared_ptr<IndexSystem>> *)index;
    llvm::Optional<llvm::sys::TimePoint<>> timePoint = obj->value->timestampOfUnitForOutputPath(unitOutputPath);
    if (timePoint) {
      // Up until C++20 the reference date of time_since_epoch is undefined but according to
      // https://en.cppreference.com/w/cpp/chrono/system_clock most implementations use Unix Time.
      // Since C++20, system_clock is defined to measure time since 1/1/1970.
      // We rely on `time_since_epoch` always returning the nanoseconds since 1/1/1970.
      return timePoint->time_since_epoch().count();
    }
    return 0;
  } catch (const std::exception &) {
    return 0;
  }
}

ObjectBase::~ObjectBase() {}

namespace {

// Validate borrowed, length-bearing strings before copying them to Swift or
// passing them to a reader that needs a NUL-terminated name.
class RawTraversal {
  indexstoredb_raw_budget_t &Budget;
  indexstoredb_raw_receiver_t Receiver;
  indexstoredb_raw_result_t Result = INDEXSTOREDB_RAW_COMPLETE;
  // Event fields own their bytes until the receiver returns. No later native
  // getter can overwrite an already validated field.
  std::array<std::string, 9> Fields;
  size_t FieldCount = 0;

public:
  RawTraversal(indexstoredb_raw_budget_t &budget, indexstoredb_raw_receiver_t receiver)
      : Budget(budget), Receiver(receiver) {}

  bool visit() {
    if (Result != INDEXSTOREDB_RAW_COMPLETE)
      return false;
    if (Budget.remaining_visits == 0) {
      Result = INDEXSTOREDB_RAW_LIMIT_EXCEEDED;
      return false;
    }
    --Budget.remaining_visits;
    return true;
  }

  bool check(StringRef value) {
    if (Result != INDEXSTOREDB_RAW_COMPLETE)
      return false;
    if (value.size() > Budget.maximum_field_bytes || value.size() > Budget.remaining_string_bytes) {
      Result = INDEXSTOREDB_RAW_LIMIT_EXCEEDED;
      return false;
    }
    Budget.remaining_string_bytes -= value.size();
    if (!value.empty()) {
      if (!value.data()) {
        Result = INDEXSTOREDB_RAW_INVALID_DATA;
        return false;
      }
      const auto *start = reinterpret_cast<const llvm::UTF8 *>(value.data());
      const auto *end = start + value.size();
      if (value.find('\0') != StringRef::npos || !llvm::isLegalUTF8String(&start, end)) {
        Result = INDEXSTOREDB_RAW_INVALID_DATA;
        return false;
      }
    }
    return true;
  }

  bool field(StringRef value, indexstoredb_raw_string_t &out) {
    if (!check(value)) return false;
    // Reserve the receiver's byte copy as well as the native owned copy.
    if (value.size() > Budget.remaining_string_bytes) {
      Result = INDEXSTOREDB_RAW_LIMIT_EXCEEDED;
      return false;
    }
    Budget.remaining_string_bytes -= value.size();
    if (FieldCount == Fields.size()) return fail();
    auto &owned = Fields[FieldCount++];
    try {
      if (value.empty()) owned.clear();
      else owned.assign(value.data(), value.size());
    } catch (const std::exception &) {
      return fail();
    }
    out = {owned.data(), owned.size()};
    return true;
  }

  bool symbol(indexstore::IndexRecordSymbol symbol, indexstoredb_raw_event_t &event) {
    event.language = static_cast<uint32_t>(symbol.getLanguage());
    event.symbol_kind = static_cast<uint32_t>(symbol.getKind());
    event.symbol_subkind = static_cast<uint32_t>(symbol.getSubKind());
    event.properties = symbol.getProperties();
    event.related_roles = symbol.getRelatedRoles();
    return field(symbol.getName(), event.name) && field(symbol.getUSR(), event.usr);
  }

  bool emit(const indexstoredb_raw_event_t &event) {
    bool continued = Receiver(&event);
    FieldCount = 0;
    if (!continued) {
      Result = INDEXSTOREDB_RAW_STOPPED;
      return false;
    }
    return true;
  }

  bool end(indexstoredb_raw_event_kind_t kind) {
    if (!visit()) return false;
    indexstoredb_raw_event_t event{};
    event.kind = kind;
    return emit(event);
  }

  bool fail() {
    if (Result == INDEXSTOREDB_RAW_COMPLETE)
      Result = INDEXSTOREDB_RAW_FAILED;
    return false;
  }

  indexstoredb_raw_result_t finish(bool completed) {
    if (!completed) fail();
    return Result;
  }
};

} // namespace

indexstoredb_raw_store_t indexstoredb_raw_store_create(const char *path,
                                                       indexstoredb_indexstore_library_t library,
                                                       indexstoredb_error_t *error) {
  try {
    auto *lib = static_cast<Object<IndexStoreLibraryRef> *>(library);
    std::string message;
    auto store = indexstore::IndexStore::create(path, lib->value, {}, message);
    if (store)
      return make_object(store);
    if (error)
      *error = new IndexStoreDBError(message);
  } catch (const std::exception &exception) {
    if (error)
      *error = new IndexStoreDBError(exception.what());
  }
  return nullptr;
}

indexstoredb_raw_result_t indexstoredb_raw_visit_units(indexstoredb_raw_store_t store,
                                                       indexstoredb_raw_budget_t *budget,
                                                       indexstoredb_raw_receiver_t receiver) {
  RawTraversal traversal(*budget, receiver);
  try {
    auto &raw = *static_cast<Object<indexstore::IndexStoreRef> *>(store)->value;
    bool complete = raw.foreachUnit(/*sorted=*/false, [&](StringRef name) {
      if (!traversal.visit()) return false;
      indexstoredb_raw_event_t event{};
      event.kind = INDEXSTOREDB_RAW_UNIT_BEGIN;
      if (!traversal.field(name, event.name) || name.empty())
        return traversal.fail();
      std::string error;
      indexstore::IndexUnitReader unit(raw, StringRef(event.name.data, event.name.length), error);
      if (!unit) return traversal.fail();
      event.has_main_file = unit.hasMainFile();
      event.is_system = unit.isSystemUnit();
      event.is_module = unit.isModuleUnit();
      event.is_debug = unit.isDebugCompilation();
      if (!traversal.field(unit.getWorkingDirectory(), event.working_directory) ||
          !traversal.field(event.has_main_file ? unit.getMainFilePath() : StringRef(), event.path) ||
          !traversal.field(unit.getModuleName(), event.module) ||
          !traversal.field(unit.getTarget(), event.target) || !traversal.emit(event))
        return false;
      if (!unit.foreachDependency([&](indexstore::IndexUnitDependency dep) {
        if (!traversal.visit()) return false;
        indexstoredb_raw_event_t dependency{};
        dependency.kind = INDEXSTOREDB_RAW_DEPENDENCY;
        dependency.dependency_kind = dep.getRawKind();
        dependency.is_system = dep.isSystem();
        return traversal.field(dep.getName(), dependency.name) &&
               traversal.field(dep.getFilePath(), dependency.path) &&
               traversal.field(dep.getModuleName(), dependency.module) && traversal.emit(dependency);
      }))
        return traversal.fail();
      return traversal.end(INDEXSTOREDB_RAW_UNIT_END);
    });
    return traversal.finish(complete);
  } catch (const std::exception &) {
    return traversal.finish(false);
  }
}

indexstoredb_raw_result_t indexstoredb_raw_visit_record(indexstoredb_raw_store_t store,
                                                        indexstoredb_raw_string_t recordName,
                                                        indexstoredb_raw_budget_t *budget,
                                                        indexstoredb_raw_receiver_t receiver) {
  RawTraversal traversal(*budget, receiver);
  try {
    auto &raw = *static_cast<Object<indexstore::IndexStoreRef> *>(store)->value;
    if (!traversal.visit()) return traversal.finish(false);
    indexstoredb_raw_event_t begin{};
    begin.kind = INDEXSTOREDB_RAW_RECORD_BEGIN;
    StringRef name(recordName.data, recordName.length);
    if (!traversal.field(name, begin.name) || name.empty() || !traversal.emit(begin))
      return traversal.finish(false);
    std::string error;
    indexstore::IndexRecordReader record(raw, StringRef(begin.name.data, begin.name.length), error);
    if (!record) return traversal.finish(false);
    bool hasSymbols = false;
    if (!record.foreachSymbol(/*noCache=*/true, [&](indexstore::IndexRecordSymbol symbol) {
      if (!traversal.visit()) return false;
      hasSymbols = true;
      indexstoredb_raw_event_t event{};
      event.kind = INDEXSTOREDB_RAW_SYMBOL;
      event.roles = symbol.getRoles();
      return traversal.symbol(symbol, event) && traversal.emit(event);
    }))
      return traversal.finish(false);
    // libIndexStore omits the occurrence block of records without symbols.
    if (hasSymbols && !record.foreachOccurrence([&](indexstore::IndexRecordOccurrence occurrence) {
      if (!traversal.visit()) return false;
      indexstoredb_raw_event_t event{};
      event.kind = INDEXSTOREDB_RAW_OCCURRENCE_BEGIN;
      event.roles = occurrence.getRoles();
      auto position = occurrence.getLineCol();
      event.line = position.first;
      event.column = position.second;
      if (!traversal.symbol(occurrence.getSymbol(), event) || !traversal.emit(event))
        return false;
      if (!occurrence.foreachRelation([&](indexstore::IndexSymbolRelation relation) {
        if (!traversal.visit()) return false;
        indexstoredb_raw_event_t value{};
        value.kind = INDEXSTOREDB_RAW_RELATION;
        value.roles = relation.getRoles();
        return traversal.symbol(relation.getSymbol(), value) && traversal.emit(value);
      }))
        return traversal.fail();
      return traversal.end(INDEXSTOREDB_RAW_OCCURRENCE_END);
    }))
      return traversal.finish(false);
    return traversal.finish(traversal.end(INDEXSTOREDB_RAW_RECORD_END));
  } catch (const std::exception &) {
    return traversal.finish(false);
  }
}

indexstoredb_raw_result_t indexstoredb_index_visit_verified_associations(indexstoredb_index_t index,
                                                                        indexstoredb_raw_string_t canonicalPath,
                                                                        indexstoredb_raw_budget_t *budget,
                                                                        indexstoredb_raw_receiver_t receiver) {
  RawTraversal traversal(*budget, receiver);
  try {
    auto indexSystem = static_cast<Object<std::shared_ptr<IndexSystem>> *>(index)->value;
    StringRef path(canonicalPath.data, canonicalPath.length);
    if (!traversal.check(path) || !path.startswith("/")) return traversal.finish(false);
    auto ownedPath = path.str();
    path = ownedPath;
    bool complete = indexSystem->foreachVerifiedFileAssociation(path, [&] { return traversal.visit(); },
        [&](StringRef value) { return traversal.check(value); },
        [&](StringRef unit, StringRef record, StringRef rawPath, StringRef module, StringRef rawModule,
            StringRef target, StringRef workDir, StringRef mainFile, bool isSystem) {
      indexstoredb_raw_event_t event{};
      event.kind = INDEXSTOREDB_RAW_ASSOCIATION;
      event.is_system = isSystem;
      return traversal.field(unit, event.unit_name) && traversal.field(record, event.name) &&
             traversal.field(rawPath, event.raw_path) && traversal.field(path, event.path) &&
             traversal.field(module, event.module) && traversal.field(rawModule, event.raw_module) && traversal.field(target, event.target) &&
             traversal.field(workDir, event.working_directory) && traversal.field(mainFile, event.main_file) &&
             traversal.emit(event);
    });
    return traversal.finish(complete);
  } catch (const std::exception &) {
    return traversal.finish(false);
  }
}

void indexstoredb_creation_options_import_budget(void *options, const indexstoredb_raw_budget_t *budget) {
  static_cast<CreationOptions *>(options)->importBudget = ImportBudget{budget->remaining_visits, budget->remaining_string_bytes, budget->maximum_field_bytes};
}

bool indexstoredb_index_remaining_import_budget(indexstoredb_index_t index, indexstoredb_raw_budget_t *budget) {
  auto obj = static_cast<Object<std::shared_ptr<IndexSystem>> *>(index);
  auto remaining = obj->value->remainingImportBudget();
  if (!remaining) return false;
  *budget = {remaining->remainingVisits, remaining->remainingStringBytes, remaining->maximumFieldBytes};
  return true;
}
