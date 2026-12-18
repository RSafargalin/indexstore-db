// This source file is part of the Swift.org open source project.
// Licensed under Apache License v2.0 with Runtime Library Exception.
// See https://swift.org/LICENSE.txt for license information.

#ifndef INDEXSTOREDB_TEST_CURSOR_FAULTS_H
#define INDEXSTOREDB_TEST_CURSOR_FAULTS_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Fail the specified successful cursor operation on the current thread.
bool failSetKey(unsigned occurrence);
bool failNextMultiple(unsigned occurrence);
bool failVisibilityLookup(void);
void clearCursorFailure(void);


// Clear a table in a closed test database while retaining its schema.
bool clearDatabaseTable(const char *databasePath, const char *table);

// The C++ index API exposes visibility filters and initial map size for testing.
void *createTestingIndex(const char *storePath, const char *databasePath,
                         const char *libraryPath, bool verified, bool readonly,
                         const char *visibleMainFile, size_t initialMapSize,
                         const char * _Nonnull const * _Nullable names, size_t nameCount);
bool removeUnitMetadata(const char *databasePath, const char *unitName);
bool corruptUnitMetadataName(const char *databasePath, const char *unitName);
size_t databaseMapSize(const char *databasePath);
int maximumKeySize(const char *databasePath);

bool createAliasAssociationFixture(const char *databasePath, const char *unitName,
                                   const char *recordName, const char *canonicalPath,
                                   const char *firstSpelling, const char *secondSpelling,
                                   bool omitSecond, bool conflictingMetadata);

bool removeUSRProvider(const char *databasePath, const char *usr, const char *recordName);

bool removeProviderFile(const char *databasePath, const char *recordName, const char *filePath);
bool enlargeFilename(const char *databasePath, const char *filePath, size_t length);
bool createFileOnlyUnit(const char *databasePath, const char *unitName, const char *filePath, size_t workDirLength);

bool changeProviderFileMetadata(const char *databasePath, const char *recordName,
                                const char *filePath, const char *module, int systemFlag);

#ifdef __cplusplus
}
#endif

#endif
