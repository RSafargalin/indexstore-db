//===--- Path.cpp ---------------------------------------------------------===//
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

#include <IndexStoreDB_Support/Path.h>
#include <IndexStoreDB_LLVMSupport/llvm_ADT_StringMap.h>
#include <IndexStoreDB_LLVMSupport/llvm_Support_Allocator.h>
#include <IndexStoreDB_LLVMSupport/llvm_Support_Path.h>
#include <IndexStoreDB_LLVMSupport/llvm_Support_FileSystem.h>
#include <IndexStoreDB_LLVMSupport/llvm_Support_Mutex.h>
#if defined(_WIN32)
#include <Windows.h>
#else
#include <unistd.h>
#endif
#include <limits.h>
#include <stdlib.h>

#if defined(_WIN32)
#define PATH_MAX MAX_PATH
#endif

using namespace IndexStoreDB;

namespace {
class CanonicalPathCacheImpl {
  llvm::StringMap<CanonicalFilePathRef, llvm::BumpPtrAllocator> CanonPaths;
  mutable llvm::sys::Mutex StateMtx;

public:
  CanonicalFilePath getCanonicalPath(StringRef Path,
                                     StringRef WorkingDir = StringRef());
  llvm::Optional<CanonicalFilePath> resolvePath(StringRef absolutePath,
      llvm::function_ref<bool(StringRef)> check = nullptr);
};
}

CanonicalFilePath
CanonicalPathCacheImpl::getCanonicalPath(StringRef Path, StringRef WorkingDir) {
  if (Path.empty())
    return CanonicalFilePath();

  SmallString<256> AbsPath;
  if (llvm::sys::path::is_absolute(Path)) {
    AbsPath = Path;
  } else {
    assert(!WorkingDir.empty() && "passed relative path without working-dir");
    AbsPath = WorkingDir;
    AbsPath += '/';
    AbsPath += Path;
  }

  return std::move(*resolvePath(AbsPath));
}

llvm::Optional<CanonicalFilePath> CanonicalPathCacheImpl::resolvePath(StringRef AbsPath,
    llvm::function_ref<bool(StringRef)> check) {
  if (AbsPath.empty()) return CanonicalFilePath();
  if (check && (!check(AbsPath) || !llvm::sys::path::is_absolute(AbsPath))) return llvm::None;

  auto materialize = [&](StringRef path) -> llvm::Optional<CanonicalFilePath> {
    if (check && !check(path)) return llvm::None;
    return CanonicalFilePath(CanonicalFilePathRef::getAsCanonicalPath(path));
  };
  {
    llvm::sys::ScopedLock L(StateMtx);
    auto It = CanonPaths.find(AbsPath);
    if (It != CanonPaths.end()) return materialize(It->second.getPath());
  }

  // Platform path resolution uses its own scratch storage. Check its result
  // before copying any bytes into the cache or the returned owning path.
  llvm::SmallString<PATH_MAX> Buffer;
  if (llvm::sys::fs::real_path(AbsPath, Buffer, false)) return materialize(AbsPath);
  StringRef CanonPath = Buffer;

  llvm::sys::ScopedLock L(StateMtx);
  auto Existing = CanonPaths.find(AbsPath);
  if (Existing != CanonPaths.end()) return materialize(Existing->second.getPath());
  if (check && (!check(AbsPath) || (CanonPath != AbsPath && !check(CanonPath)) || !check(CanonPath)))
    return llvm::None;
  auto It = CanonPaths.insert(std::make_pair(AbsPath, CanonicalFilePathRef())).first;
  if (CanonPath == It->first()) {
    It->second = CanonicalFilePathRef::getAsCanonicalPath(It->first());
  } else {
    auto &Alloc = CanonPaths.getAllocator();
    char *CopyPtr = Alloc.Allocate<char>(CanonPath.size());
    std::uninitialized_copy(CanonPath.begin(), CanonPath.end(), CopyPtr);
    It->second = CanonicalFilePathRef::getAsCanonicalPath(StringRef(CopyPtr, CanonPath.size()));
  }
  return CanonicalFilePath(It->second);
}


CanonicalPathCache::CanonicalPathCache() {
  Impl = new CanonicalPathCacheImpl();
}
CanonicalPathCache::~CanonicalPathCache() {
  delete static_cast<CanonicalPathCacheImpl*>(Impl);
}

CanonicalFilePath
CanonicalPathCache::getCanonicalPath(StringRef Path, StringRef WorkingDir) {
  return static_cast<CanonicalPathCacheImpl*>(Impl)->getCanonicalPath(Path, WorkingDir);
}

llvm::Optional<CanonicalFilePath> CanonicalPathCache::getCanonicalPathChecked(StringRef absolutePath,
    llvm::function_ref<bool(StringRef)> check) {
  return static_cast<CanonicalPathCacheImpl*>(Impl)->resolvePath(absolutePath, check);
}
