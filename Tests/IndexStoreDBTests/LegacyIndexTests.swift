// This source file is part of the Swift.org open source project.
// Licensed under Apache License v2.0 with Runtime Library Exception.
// See https://swift.org/LICENSE.txt for license information.

import Foundation
import IndexStoreDB
import IndexStoreDBFaultSupport
import ISDBTibs
import XCTest

final class LegacyIndexTests: XCTestCase {
  private struct Toolchain {
    let clang: URL
    let library: IndexStoreLibrary
    let libraryPath: URL
  }

  private func withStore(_ body: (URL, Toolchain) throws -> Void) throws {
    let clang = try XCTUnwrap(findTool(name: "clang"))
    let swiftc = try XCTUnwrap(findTool(name: "swiftc"))
    let libName = "libIndexStore" + TibsToolchain.dylibExt
    let lib = swiftc.deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("lib").appendingPathComponent(libName)
    let toolchain = Toolchain(clang: clang, library: try IndexStoreLibrary(dylibPath: lib.path), libraryPath: lib)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("verified-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try body(root, toolchain)
  }

  private func compile(_ source: URL, output: String, root: URL, workspace: Toolchain, flags: [String] = []) throws {
    let process = Process()
    process.executableURL = workspace.clang
    process.arguments = ["-c", source.path, "-index-store-path",
                         root.appendingPathComponent("store").path,
                         "-o", root.appendingPathComponent(output).path] + flags
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
  }

  private func open(_ root: URL, _ workspace: Toolchain, database: String = "db", readonly: Bool = false, library: IndexStoreLibrary? = nil) throws -> IndexStoreDB {
    try IndexStoreDB(storePath: root.appendingPathComponent("store").path,
                     databasePath: root.appendingPathComponent(database).path,
                     library: library ?? workspace.library,
                     waitUntilDoneInitializing: true,
                     readonly: readonly,
                     listenToUnitEvents: false)
  }

  private func records(_ root: URL) throws -> [URL] {
    let version = try XCTUnwrap(FileManager.default.contentsOfDirectory(
      at: root.appendingPathComponent("store"), includingPropertiesForKeys: nil).first)
    let directory = version.appendingPathComponent("records")
    let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]))
    return try enumerator.compactMap { item in
      let url = try XCTUnwrap(item as? URL)
      return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true ? url : nil
    }
  }

  private func storeUnits(_ root: URL) throws -> [URL] {
    let store = root.appendingPathComponent("store")
    let version = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil).first)
    return try FileManager.default.contentsOfDirectory(at: version.appendingPathComponent("units"), includingPropertiesForKeys: nil)
  }

  private func savedDatabase(_ root: URL, name: String) throws -> URL {
    let database = root.appendingPathComponent(name)
    let version = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: database, includingPropertiesForKeys: nil).first)
    return version.appendingPathComponent("saved")
  }

  func testExactNameWithCollidingBytePrefix() throws {
    try withStore { root, workspace in
      // The 511-byte LMDB key ends inside a two-byte UTF-8 scalar.
      let prefix = String(repeating: "é", count: 300)
      let first = prefix + "First"
      let second = prefix + "Second"
      let source = root.appendingPathComponent("long.c")
      try "struct \(first) { int value; };\nstruct \(second) { int value; };\n".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "long.o", root: root, workspace: workspace)
      let index = try open(root, workspace)
      for name in [first, second, prefix] {
        var found: [String] = []
        XCTAssertTrue(index.forEachCanonicalSymbolOccurrence(byName: name) { occurrence in
          found.append(occurrence.symbol.name)
          return true
        })
        XCTAssertEqual(found, name == prefix ? [] : [name])
      }
      XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: first + "\0") { _ in
        XCTFail("embedded NUL must not reach the C API")
        return true
      })
    }
  }

  func testExactNameAtKeyBoundaryAndDistinctUnicodeBytes() throws {
    try withStore { root, workspace in
      let probe = root.appendingPathComponent("key-size-probe")
      try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: true)
      let maximum = maximumKeySize(probe.path)
      let length = try XCTUnwrap(maximum > 0 ? maximum : nil)
      let boundary = String(repeating: "a", count: Int(length))
      let composed = "Caf\u{00e9}"
      let decomposed = "Cafe\u{0301}"
      XCTAssertEqual(composed, decomposed)
      XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
      let source = root.appendingPathComponent("boundary.c")
      try [boundary, boundary + "X", composed, decomposed].map { "struct \($0) { int value; };" }
        .joined(separator: "\n").write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "boundary.o", root: root, workspace: workspace)
      let index = try open(root, workspace)
      for name in [boundary, boundary + "X", composed, decomposed] {
        var found: [[UInt8]] = []
        XCTAssertTrue(index.forEachCanonicalSymbolOccurrence(byName: name) { occurrence in
          found.append(Array(occurrence.symbol.name.utf8))
          return true
        })
        XCTAssertEqual(found, [Array(name.utf8)])
      }
    }
  }

  func testLMDBCursorFailureAtLookupAndAfterFirstPage() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("many.cpp")
      let count = 5000
      let contents = (0..<count).map { "namespace N\($0) { struct Shared {}; }" }.joined(separator: "\n")
      try contents.write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "many.o", root: root, workspace: workspace)
      let index = try open(root, workspace)
      XCTAssertEqual(index.canonicalOccurrences(ofName: "Shared").count, count)
      guard failSetKey(1) else { throw XCTSkip("cursor injection is available in debug builds") }
      defer { clearCursorFailure() }
      XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: "Shared") { _ in
        XCTFail("failed key lookup must not emit rows")
        return true
      })
      // Only successful cursor steps decrement the fault counter. This requires
      // the duplicate values for the same name to span multiple LMDB pages.
      XCTAssertTrue(failNextMultiple(2))
      var rows = 0
      XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: "Shared") { _ in
        rows += 1
        return true
      })
      XCTAssertEqual(rows, 0)
      clearCursorFailure()
      XCTAssertEqual(index.canonicalOccurrences(ofName: "Shared").count, count)
      XCTAssertTrue(index.forEachCanonicalSymbolOccurrence(byName: "Absent") { _ in
        XCTFail("absent key must produce no rows")
        return true
      })
    }
  }

  func testMissingRecordDoesNotDiscardOtherRecordsOfLegacyUnit() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("main.c")
      try "struct LostHeader { int x; };\n".write(to: root.appendingPathComponent("lost.h"), atomically: true, encoding: .utf8)
      try "#include \"lost.h\"\nstruct Survives { int x; };\n".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "main.o", root: root, workspace: workspace)
      let header = try XCTUnwrap(records(root).first { $0.lastPathComponent.hasPrefix("lost.h-") })
      XCTAssertEqual(try records(root).count, 2)
      try FileManager.default.removeItem(at: header)
      let legacy = try open(root, workspace, database: "legacy-partial-records")
      XCTAssertEqual(legacy.canonicalOccurrences(ofName: "Survives").count, 1)
      XCTAssertTrue(legacy.canonicalOccurrences(ofName: "LostHeader").isEmpty)
    }
  }

  func testCorruptUnitMetadataReturnsUnavailableTimestampThroughSwiftAPI() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("main.c")
      try "struct MyStruct { int x; };\n".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "main.o", root: root, workspace: workspace)
      do {
        let index = try open(root, workspace)
        XCTAssertNotNil(index.dateOfLatestUnitFor(filePath: source.path))
      }
      let unit = try XCTUnwrap(storeUnits(root).first)
      XCTAssertTrue(corruptUnitMetadataName(try savedDatabase(root, name: "db").path, unit.lastPathComponent))
      do {
        let index = try open(root, workspace, readonly: true)
        XCTAssertNil(index.dateOfLatestUnitFor(filePath: source.path))
        XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: "MyStruct") { _ in
          XCTFail("Invalid unit metadata must not emit a row")
          return true
        })
      }
    }
  }

#if os(macOS)

  private func failingLibrary(_ root: URL, toolchain: Toolchain, name: String, implementation: String) throws -> IndexStoreLibrary {
    let source = root.appendingPathComponent(name + ".c")
    let dylib = root.appendingPathComponent(name + ".dylib")
    let code = """
    #include <stdbool.h>
    #include <stddef.h>
    #include <dlfcn.h>
    #include <stdlib.h>
    static void *real_symbol(const char *name) {
      void *handle = dlopen("\(toolchain.libraryPath.path)", RTLD_LAZY | RTLD_LOCAL);
      if (!handle) abort();
      void *symbol = dlsym(handle, name);
      if (!symbol) abort();
      return symbol;
    }
    \(implementation)
    """
    try code.write(to: source, atomically: true, encoding: .utf8)
    let process = Process()
    process.executableURL = toolchain.clang
    process.arguments = ["-dynamiclib", source.path, "-Xlinker", "-reexport_library",
                         "-Xlinker", toolchain.libraryPath.path, "-Xlinker", "-rpath",
                         "-Xlinker", toolchain.libraryPath.deletingLastPathComponent().path, "-o", dylib.path]
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
    return try IndexStoreLibrary(dylibPath: dylib.path)
  }

  func testLegacyPartialEnumerationImportsDeliveredUnitWithoutRemovingUnseenUnits() throws {
    try withStore { root, workspace in
      let existing = root.appendingPathComponent("existing.c")
      try "struct Existing { int value; };\n".write(to: existing, atomically: true, encoding: .utf8)
      try compile(existing, output: "existing.o", root: root, workspace: workspace)
      let gate = root.appendingPathComponent("fail-enumeration")
      let library = try failingLibrary(root, toolchain: workspace, name: "partial-enumeration", implementation: """
        #include <string.h>
        #include <unistd.h>
        typedef struct { const char *data; size_t length; } StringRef;
        typedef bool (*Apply)(void *, StringRef);
        struct State { void *context; Apply callback; };
        static bool partial(void *context, StringRef name) {
          struct State *state = context;
          if (name.length >= 6 && memcmp(name.data, "new.o-", 6) == 0) {
            state->callback(state->context, name);
            return false;
          }
          return true;
        }
        bool indexstore_store_units_apply_f(void *store, unsigned sorted, void *context, Apply apply) {
          typedef bool (*Fn)(void *, unsigned, void *, Apply);
          Fn real = (Fn)real_symbol("indexstore_store_units_apply_f");
          if (access("\(gate.path)", F_OK) != 0)
            return real(store, sorted, context, apply);
          struct State state = { context, apply };
          real(store, sorted, &state, partial);
          return false;
        }
        """)
      let index = try open(root, workspace, library: library)
      XCTAssertEqual(index.canonicalOccurrences(ofName: "Existing").count, 1)
      let newSource = root.appendingPathComponent("new.c")
      try "struct New { int value; };\n".write(to: newSource, atomically: true, encoding: .utf8)
      try compile(newSource, output: "new.o", root: root, workspace: workspace)
      try Data().write(to: gate)
      index.pollForUnitChangesAndWait()
      XCTAssertEqual(index.canonicalOccurrences(ofName: "New").count, 1)
      XCTAssertEqual(index.canonicalOccurrences(ofName: "Existing").count, 1,
                     "An incomplete enumeration must not remove unseen units")
      try FileManager.default.removeItem(at: gate)
      index.pollForUnitChangesAndWait()
      XCTAssertEqual(index.canonicalOccurrences(ofName: "New").count, 1)
      XCTAssertEqual(index.canonicalOccurrences(ofName: "Existing").count, 1)
      let existingUnit = try XCTUnwrap(storeUnits(root).first { $0.lastPathComponent.hasPrefix("existing.o-") })
      try FileManager.default.removeItem(at: existingUnit)
      index.pollForUnitChangesAndWait()
      XCTAssertTrue(index.canonicalOccurrences(ofName: "Existing").isEmpty,
                    "A later complete scan may confirm a removal")
      XCTAssertEqual(index.canonicalOccurrences(ofName: "New").count, 1)
    }
  }

  func testLegacyPollPreservesExistingUnitAndImportsNewUnitAfterMtimeFailure() throws {
    try withStore { root, workspace in
      let bad = root.appendingPathComponent("bad.c")
      try "struct Bad { int value; };\n".write(to: bad, atomically: true, encoding: .utf8)
      try compile(bad, output: "bad.o", root: root, workspace: workspace)
      let gate = root.appendingPathComponent("fail-mtime")
      let library = try failingLibrary(root, toolchain: workspace, name: "mtime-toggle", implementation: """
        #include <stdint.h>
        #include <string.h>
        #include <unistd.h>
        bool indexstore_store_get_unit_modification_time(void *store, const char *name,
            int64_t *seconds, int64_t *nanoseconds, void **error) {
          if (strncmp(name, "bad.o-", 6) == 0 && access("\(gate.path)", F_OK) == 0) {
            *error = NULL;
            return true;
          }
          typedef bool (*Fn)(void *, const char *, int64_t *, int64_t *, void **);
          return ((Fn)real_symbol("indexstore_store_get_unit_modification_time"))(store, name, seconds, nanoseconds, error);
        }
        """)
      let index = try open(root, workspace, library: library)
      XCTAssertEqual(index.canonicalOccurrences(ofName: "Bad").count, 1)
      let good = root.appendingPathComponent("good.c")
      try "struct Good { int value; };\n".write(to: good, atomically: true, encoding: .utf8)
      try compile(good, output: "good.o", root: root, workspace: workspace)
      try Data().write(to: gate)
      index.pollForUnitChangesAndWait()
      XCTAssertEqual(index.canonicalOccurrences(ofName: "Good").count, 1)
      XCTAssertEqual(index.canonicalOccurrences(ofName: "Bad").count, 1,
                     "A present but unreadable unit must not be interpreted as removed")
      try FileManager.default.removeItem(at: gate)
      index.pollForUnitChangesAndWait()
      XCTAssertEqual(index.canonicalOccurrences(ofName: "Good").count, 1)
      XCTAssertEqual(index.canonicalOccurrences(ofName: "Bad").count, 1)
    }
  }

  func testOccurrenceReaderFailureBeforeAndAfterReturnedRows() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("relations.cpp")
      try "struct Base {}; struct Second {}; struct Derived : Base, Second {};\n".write(
        to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "relations.o", root: root, workspace: workspace)
      let usr: String
      do {
        let index = try open(root, workspace)
        let derived = try XCTUnwrap(index.canonicalOccurrences(ofName: "Derived").first)
        usr = derived.symbol.usr
        XCTAssertEqual(index.occurrences(relatedToUSR: usr, roles: .baseOf).count, 2)
        XCTAssertTrue(index.canonicalOccurrences(ofName: "Base").contains { $0.relations.isEmpty })
      }
      for stopAfter in [0, 1] {
        let library = try failingLibrary(root, toolchain: workspace, name: "occurrences-\(stopAfter)", implementation: """
          typedef bool (*Apply)(void *, void *);
          struct State { void *context; Apply callback; int count; };
          static bool limited(void *context, void *occurrence) {
            struct State *state = context;
            bool next = state->callback(state->context, occurrence);
            return next && ++state->count < \(stopAfter);
          }
          bool indexstore_record_reader_occurrences_of_symbols_apply_f(void *reader,
            void **symbols, size_t count, void **related, size_t relatedCount, void *context, Apply apply) {
            if (\(stopAfter) == 0) return false;
            typedef bool (*Fn)(void *, void **, size_t, void **, size_t, void *, Apply);
            Fn real = (Fn)real_symbol("indexstore_record_reader_occurrences_of_symbols_apply_f");
            struct State state = { context, apply, 0 };
            // Return false even when the real reader regards a callback stop as normal completion.
            real(reader, symbols, count, related, relatedCount, &state, limited);
            return false;
          }
          """)
        let index = try open(root, workspace, readonly: true, library: library)
        var rows = 0
        XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: "Derived") { _ in rows += 1; return true })
        XCTAssertEqual(rows, stopAfter)
        rows = 0
        XCTAssertFalse(index.forEachSymbolOccurrence(byUSR: usr, roles: .definition) { _ in rows += 1; return true })
        XCTAssertEqual(rows, stopAfter)
        rows = 0
        XCTAssertFalse(index.forEachRelatedSymbolOccurrence(byUSR: usr, roles: .baseOf) { _ in rows += 1; return true })
        XCTAssertEqual(rows, stopAfter)
      }
      let relation = try failingLibrary(root, toolchain: workspace, name: "partial-relation", implementation: """
        typedef bool (*Apply)(void *, void *);
        struct State { void *context; Apply callback; bool reached; };
        static bool limited(void *context, void *relation) {
          struct State *state = context;
          state->reached = true;
          state->callback(state->context, relation);
          return false;
        }
        bool indexstore_occurrence_relations_apply_f(void *occurrence, void *context, Apply apply) {
          typedef bool (*Fn)(void *, void *, Apply);
          Fn real = (Fn)real_symbol("indexstore_occurrence_relations_apply_f");
          struct State state = { context, apply, false };
          bool success = real(occurrence, &state, limited);
          return success && !state.reached;
        }
        """)
      let index = try open(root, workspace, readonly: true, library: relation)
      XCTAssertFalse(index.forEachRelatedSymbolOccurrence(byUSR: usr, roles: .baseOf) { _ in
        XCTFail("A partially read relation must not emit an occurrence")
        return true
      })
    }
  }

  func testNestedSearchAndRelationFailures() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("nested.cpp")
      try "extern int variable;\nint variable;\nint use(void) { return variable; }\nstruct Base {}; struct Derived : Base {};\n".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "nested.o", root: root, workspace: workspace)
      let usr: String
      let derivedUSR: String
      do {
        let index = try open(root, workspace)
        usr = try XCTUnwrap(index.canonicalOccurrences(ofName: "variable").first?.symbol.usr)
        derivedUSR = try XCTUnwrap(index.canonicalOccurrences(ofName: "Derived").first?.symbol.usr)
        XCTAssertFalse(index.occurrences(relatedToUSR: derivedUSR, roles: .baseOf).isEmpty)
      }
      let search = try failingLibrary(root, toolchain: workspace, name: "search-failure", implementation: """
        struct Search {
          void *filter_ctx;
          bool (*filter)(void *, void *, bool *);
          void *receiver_ctx;
          void (*receiver)(void *, void *);
          bool delivered;
        };
        static bool stop_after_symbol(void *context, void *symbol, bool *stop) {
          struct Search *state = context;
          if (state->delivered) { *stop = true; return false; }
          return state->filter(state->filter_ctx, symbol, stop);
        }
        static void deliver_first(void *context, void *symbol) {
          struct Search *state = context;
          state->receiver(state->receiver_ctx, symbol);
          state->delivered = true;
        }
        bool indexstore_record_reader_search_symbols_f(void *reader, void *filter_ctx,
          bool (*filter)(void *, void *, bool *), void *receiver_ctx,
          void (*receiver)(void *, void *)) {
          typedef bool (*Fn)(void *, void *, bool (*)(void *, void *, bool *), void *, void (*)(void *, void *));
          Fn real = (Fn)real_symbol("indexstore_record_reader_search_symbols_f");
          struct Search state = { filter_ctx, filter, receiver_ctx, receiver, false };
          real(reader, &state, stop_after_symbol, &state, deliver_first);
          return false;
        }
        """)
      let searched = try open(root, workspace, readonly: true, library: search)
      XCTAssertFalse(searched.forEachCanonicalSymbolOccurrence(byName: "variable") { _ in
        XCTFail("incomplete search must discard its candidates")
        return true
      })
      XCTAssertFalse(searched.forEachSymbolOccurrence(byUSR: usr, roles: .definition) { _ in
        XCTFail("incomplete search must discard its candidates")
        return true
      })
      XCTAssertFalse(searched.forEachRelatedSymbolOccurrence(byUSR: derivedUSR, roles: .baseOf) { _ in
        XCTFail("incomplete search must discard its candidates")
        return true
      })

      for failAt in [1, 2] {
        let relation = try failingLibrary(root, toolchain: workspace, name: "relation-failure-\(failAt)", implementation: """
          bool indexstore_occurrence_relations_apply_f(void *occurrence, void *context,
            bool (*apply)(void *, void *)) {
            typedef bool (*Fn)(void *, void *, bool (*)(void *, void *));
            Fn real = (Fn)real_symbol("indexstore_occurrence_relations_apply_f");
            static int calls = 0;
            bool result = real(occurrence, context, apply);
            return ++calls == \(failAt) ? false : result;
          }
          """)
        let index = try open(root, workspace, readonly: true, library: relation)
        var rows = 0
        XCTAssertFalse(index.forEachSymbolOccurrence(byUSR: usr, roles: [.declaration, .definition, .reference]) { _ in
          rows += 1
          return true
        })
        XCTAssertEqual(rows, failAt - 1)
      }
    }
  }

#endif
}
