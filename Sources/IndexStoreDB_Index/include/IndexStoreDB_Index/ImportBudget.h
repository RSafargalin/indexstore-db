//===--- ImportBudget.h - Verified import work budget -----------*- C++ -*-===//
//
// This source file is part of the Swift.org open source project
//
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//
#ifndef INDEXSTOREDB_INDEX_IMPORTBUDGET_H
#define INDEXSTOREDB_INDEX_IMPORTBUDGET_H
#include <cstddef>
#include <cstdint>
namespace IndexStoreDB { namespace index {
struct ImportBudget {
  uint64_t remainingVisits;
  uint64_t remainingStringBytes;
  size_t maximumFieldBytes;
};
}} // namespace IndexStoreDB::index
#endif
