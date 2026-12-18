// This source file is part of the Swift.org open source project.
// Licensed under Apache License v2.0 with Runtime Library Exception.
// See https://swift.org/LICENSE.txt for license information.

import Foundation
import IndexStoreDB
import IndexStoreDBFaultSupport
import ISDBTibs
import XCTest

final class VerifiedIndexTests: XCTestCase {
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

  private func open(_ root: URL, _ workspace: Toolchain, database: String = "db", verified: Bool = true, readonly: Bool = false, library: IndexStoreLibrary? = nil) throws -> IndexStoreDB {
    let expected = verified && !readonly ? try storeUnits(root).map(\.lastPathComponent) : nil
    return try IndexStoreDB(storePath: root.appendingPathComponent("store").path,
                     databasePath: root.appendingPathComponent(database).path,
                     library: library ?? workspace.library,
                     waitUntilDoneInitializing: true,
                     readonly: readonly,
                     listenToUnitEvents: false,
                     verified: verified, verifiedUnitNames: expected)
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

  private func testingIndex(_ root: URL, _ workspace: Toolchain, database: String,
                            verified: Bool, readonly: Bool = false,
                            visible: String? = nil, initialMapSize: Int = 0) throws -> IndexStoreDB {
    let names = verified && !readonly ? try storeUnits(root).map(\.lastPathComponent) : []
    let pointers = names.map { UnsafePointer($0.withCString(strdup)!) }
    defer { for pointer in pointers { free(UnsafeMutablePointer(mutating: pointer)) } }
    let handle = try XCTUnwrap(createTestingIndex(root.appendingPathComponent("store").path,
      root.appendingPathComponent(database).path, workspace.libraryPath.path, verified, readonly, visible, initialMapSize, pointers, pointers.count))
    return IndexStoreDB(cIndex: handle)
  }

  func testVerifiedImportRetriesMapGrowthAndRetainsAllNames() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("growth.c")
      let count = 12000
      let names = (0..<count).map { "Growth" + String($0) }
      try names.map { "struct \($0) { int value; };" }.joined(separator: "\n")
        .write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "growth.o", root: root, workspace: workspace)
      let initialSize = 1024 * 1024
      do {
        let index = try testingIndex(root, workspace, database: "growth-db", verified: true, initialMapSize: initialSize)
        XCTAssertEqual(Set(index.allSymbolNames().filter { $0.hasPrefix("Growth") }), Set(names))
        for name in [names[0], names[count / 2], names[count - 1]] {
          XCTAssertEqual(index.canonicalOccurrences(ofName: name).count, 1)
        }
      }
      let saved = try savedDatabase(root, name: "growth-db")
      XCTAssertGreaterThan(databaseMapSize(saved.path), initialSize, "Must exercise an actual map growth")
      let reopened = try open(root, workspace, database: "growth-db", readonly: true)
      XCTAssertEqual(Set(reopened.allSymbolNames().filter { $0.hasPrefix("Growth") }), Set(names))
    }
  }

  func testVisibilityFailureDoesNotCacheInvisibleAndMissingAncestorFails() throws {
    try withStore { root, workspace in
      let include = root.appendingPathComponent("include")
      try FileManager.default.createDirectory(at: include, withIntermediateDirectories: true)
      try "struct Visible { int value; };\n".write(to: include.appendingPathComponent("visible.h"),
        atomically: true, encoding: .utf8)
      let map = include.appendingPathComponent("module.modulemap")
      try "module VisibleModule { header \"visible.h\" export * }\n".write(to: map, atomically: true, encoding: .utf8)
      let main = root.appendingPathComponent("main.c")
      try "#include <visible.h>\nstruct Visible instance;\n".write(to: main, atomically: true, encoding: .utf8)
      try compile(main, output: "main.o", root: root, workspace: workspace,
                  flags: ["-fmodules", "-fimplicit-module-maps", "-fmodule-map-file=" + map.path,
                          "-fmodules-cache-path=" + root.appendingPathComponent("modules").path, "-I", include.path])
      let mainPath = main.resolvingSymlinksInPath().path
      for verified in [false, true] {
        let dbName = "visibility-\(verified)"
        do {
          let index = try testingIndex(root, workspace, database: dbName, verified: verified, visible: mainPath)
          guard failVisibilityLookup() else { throw XCTSkip("cursor injection requires a debug build") }
          defer { clearCursorFailure() }
          var rows = 0
          XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: "Visible") { _ in
            rows += 1
            return true
          })
          XCTAssertEqual(rows, 0)
          XCTAssertEqual(index.canonicalOccurrences(ofName: "Visible").count, 1)
        }
        if verified {
          let rootUnit = try XCTUnwrap(storeUnits(root).first { $0.lastPathComponent.hasPrefix("main.o-") })
          let saved = try savedDatabase(root, name: dbName)
          XCTAssertTrue(removeUnitMetadata(saved.path, rootUnit.lastPathComponent))
          let index = try testingIndex(root, workspace, database: dbName, verified: true, readonly: true, visible: mainPath)
          XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: "Visible") { _ in
            XCTFail("Missing root metadata must fail a verified read")
            return true
          })
        }
      }
    }
  }

  func testDistinctRecordIdentityAcrossNameDeclarationAndRelatedQueries() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("dependent.cpp")
      try """
        struct Base {};
        struct Derived : Base {};
        #if EXTRA
        struct Additional {};
        #endif
        """.write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "a.o", root: root, workspace: workspace)
      let firstRecord = try XCTUnwrap(records(root).first).lastPathComponent
      try compile(source, output: "b.o", root: root, workspace: workspace, flags: ["-DEXTRA=1"])
      let secondRecord = try XCTUnwrap(records(root).first { $0.lastPathComponent != firstRecord }).lastPathComponent
      XCTAssertEqual(try records(root).count, 2)
      let index = try open(root, workspace)
      func check(_ candidates: [SymbolOccurrence]) throws {
        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(Set(candidates.compactMap(\.recordName)), Set([firstRecord, secondRecord]))
        for candidate in candidates {
          let unit = try XCTUnwrap(candidate.unitName)
          XCTAssertEqual(candidate.recordName, unit.hasPrefix("a.o-") ? firstRecord : secondRecord)
          XCTAssertEqual(URL(fileURLWithPath: candidate.location.path).resolvingSymlinksInPath().path,
                         source.resolvingSymlinksInPath().path)
        }
      }
      let canonical = index.canonicalOccurrences(ofName: "Derived")
      try check(canonical)
      let usr = try XCTUnwrap(canonical.first?.symbol.usr)
      var declarations: [SymbolOccurrence] = []
      XCTAssertTrue(index.forEachSymbolOccurrence(byUSR: usr, roles: .definition) { declarations.append($0); return true })
      try check(declarations)
      var related: [SymbolOccurrence] = []
      XCTAssertTrue(index.forEachRelatedSymbolOccurrence(byUSR: usr, roles: .baseOf) { related.append($0); return true })
      try check(related)
      let legacy = try open(root, workspace, database: "legacy", verified: false)
      let legacyDerived = legacy.canonicalOccurrences(ofName: "Derived")
      XCTAssertFalse(legacyDerived.isEmpty)
      XCTAssertTrue(legacyDerived.allSatisfy { $0.recordName == nil })
    }
  }

  func testVerifiedImportAcceptsRealEmptyRecordAndEmptySelection() throws {
    try withStore { root, workspace in
      let empty = root.appendingPathComponent("Empty.swift")
      let valid = root.appendingPathComponent("Valid.swift")
      try "// No declarations.\n".write(to: empty, atomically: true, encoding: .utf8)
      try "public struct Known {}\n".write(to: valid, atomically: true, encoding: .utf8)
      let process = Process()
      process.executableURL = try XCTUnwrap(findTool(name: "swiftc"))
      process.arguments = ["-emit-module", "-module-name", "VerifiedFixture",
        "-emit-module-path", root.appendingPathComponent("VerifiedFixture.swiftmodule").path,
        "-index-store-path", root.appendingPathComponent("store").path, empty.path, valid.path]
      try process.run()
      process.waitUntilExit()
      XCTAssertEqual(process.terminationStatus, 0)
      XCTAssertTrue(try records(root).contains { $0.lastPathComponent.hasPrefix("Empty.swift-") })
      let index = try open(root, workspace)
      XCTAssertFalse(index.canonicalOccurrences(ofName: "Known").isEmpty)
      XCTAssertTrue(index.forEachCanonicalSymbolOccurrence(byName: "Absent") { _ in
        XCTFail("Empty selection must have no rows")
        return true
      })
    }
  }

  func testVerifiedExactNameFindsObjCDefinitionWithoutCanonicalDeclaration() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("classes.m")
      try """
        @implementation Lone
        @end
        @interface Present
        @end
        @implementation Present
        @end
        """.write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "classes.o", root: root, workspace: workspace)
      let index = try open(root, workspace)
      let lone = index.canonicalOccurrences(ofName: "Lone")
      XCTAssertEqual(lone.count, 1)
      XCTAssertTrue(lone.allSatisfy { $0.roles.contains(.definition) && !$0.roles.contains(.canonical) })
      let present = index.canonicalOccurrences(ofName: "Present")
      XCTAssertTrue(present.contains { $0.roles.contains(.declaration) })
      XCTAssertTrue(present.contains { $0.roles.contains(.definition) })
      XCTAssertEqual(Set(present.map(\.symbol.usr)).count, 1)
      let legacy = try open(root, workspace, database: "legacy", verified: false)
      XCTAssertTrue(legacy.canonicalOccurrences(ofName: "Lone").isEmpty)
      let legacyPresent = legacy.canonicalOccurrences(ofName: "Present")
      XCTAssertFalse(legacyPresent.isEmpty)
      XCTAssertTrue(legacyPresent.allSatisfy { $0.roles.contains(.canonical) })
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

  func testMissingUnitAndFileMetadataFailCheckedReads() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("metadata.c")
      try "struct Metadata { int value; };\n".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "metadata.o", root: root, workspace: workspace)
      for table in ["unit-info", "filenames", "directories", "provider-files"] {
        do {
          let index = try open(root, workspace, database: table)
          XCTAssertEqual(index.canonicalOccurrences(ofName: "Metadata").count, 1)
        }
        let database = root.appendingPathComponent(table)
        let version = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: database, includingPropertiesForKeys: nil).first)
        let saved = version.appendingPathComponent("saved")
        XCTAssertTrue(clearDatabaseTable(saved.path, table))
        let index = try open(root, workspace, database: table, readonly: true)
        XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: "Metadata") { _ in
          XCTFail("missing \(table) metadata must fail traversal")
          return true
        })
      }
    }
  }

  func testSharedRecordPreservesEveryUnit() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("shared.c")
      try "struct Shared { int value; };\n".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "a.o", root: root, workspace: workspace)
      try compile(source, output: "b.o", root: root, workspace: workspace)
      XCTAssertEqual(try records(root).count, 1)
      let index = try open(root, workspace)
      let canonical = index.canonicalOccurrences(ofName: "Shared")
      XCTAssertEqual(canonical.count, 2)
      XCTAssertEqual(Set(canonical.compactMap(\.recordName)), Set(try records(root).map(\.lastPathComponent)))
      XCTAssertEqual(Set(canonical.compactMap(\.unitName)).count, 2)
      XCTAssertTrue(canonical.allSatisfy { $0.target?.isEmpty == false })
      XCTAssertEqual(Set(canonical.map { URL(fileURLWithPath: $0.location.path).resolvingSymlinksInPath().path }), [source.resolvingSymlinksInPath().path])
      let usr = try XCTUnwrap(canonical.first?.symbol.usr)
      var declarations: [SymbolOccurrence] = []
      XCTAssertTrue(index.forEachSymbolOccurrence(byUSR: usr, roles: [.definition, .declaration]) {
        declarations.append($0)
        return true
      })
      XCTAssertEqual(Set(declarations.compactMap(\.unitName)), Set(canonical.compactMap(\.unitName)))
      XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: "Shared") { _ in false })
      let legacy = try open(root, workspace, database: "legacy", verified: false)
      XCTAssertEqual(legacy.canonicalOccurrences(ofName: "Shared").count, 1)
    }
  }

  func testSharedRecordRetainsDistinctModuleUnits() throws {
    try withStore { root, workspace in
      let include = root.appendingPathComponent("include")
      try FileManager.default.createDirectory(at: include, withIntermediateDirectories: true)
      let header = include.appendingPathComponent("shared.h")
      try "struct Shared { int value; };\n".write(to: header, atomically: true, encoding: .utf8)
      for module in ["Alpha", "Beta"] {
        let map = include.appendingPathComponent(module + ".modulemap")
        try "module \(module) { header \"shared.h\" export * }\n".write(to: map, atomically: true, encoding: .utf8)
        let source = root.appendingPathComponent(module + ".c")
        try "#include <shared.h>\nstruct Shared \(module);\n".write(to: source, atomically: true, encoding: .utf8)
        try compile(source, output: module + ".o", root: root, workspace: workspace,
                    flags: ["-fmodules", "-fimplicit-module-maps", "-fmodule-map-file=" + map.path,
                            "-fmodules-cache-path=" + root.appendingPathComponent("cache-" + module).path,
                            "-I", include.path])
      }
      XCTAssertEqual(try records(root).filter { $0.lastPathComponent.hasPrefix("shared.h-") }.count, 1)
      let index = try open(root, workspace)
      let rows = index.canonicalOccurrences(ofName: "Shared")
      XCTAssertEqual(rows.count, 2)
      XCTAssertEqual(Set(rows.map(\.location.moduleName)), ["Alpha", "Beta"])
      XCTAssertEqual(Set(rows.compactMap(\.target)).count, 1)
      for row in rows {
        XCTAssertTrue(row.unitName?.hasPrefix(row.location.moduleName + "-") == true)
      }
    }
  }

  func testSharedHeaderRetainsMetadataAtEqualAndDifferentTimes() throws {
    try withStore { root, workspace in
      let include = root.appendingPathComponent("include")
      try FileManager.default.createDirectory(at: include, withIntermediateDirectories: true)
      let header = include.appendingPathComponent("shared.h")
      try "struct Shared { int value; };\n".write(to: header, atomically: true, encoding: .utf8)
      for (name, flags) in [("a", ["-I", include.path]), ("b", ["-isystem", include.path, "-g"])] {
        let source = root.appendingPathComponent(name + ".c")
        try "#include <shared.h>\nstruct Shared \(name);\n".write(to: source, atomically: true, encoding: .utf8)
        try compile(source, output: name + ".o", root: root, workspace: workspace, flags: flags)
      }
      XCTAssertEqual(try records(root).filter { $0.lastPathComponent.hasPrefix("shared.h-") }.count, 1)
      let store = root.appendingPathComponent("store")
      let version = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil).first)
      let units = try FileManager.default.contentsOfDirectory(at: version.appendingPathComponent("units"), includingPropertiesForKeys: nil)
      XCTAssertEqual(units.count, 2)
      let time = Date(timeIntervalSince1970: 1_700_000_000)
      for equal in [true, false] {
        for (offset, unit) in units.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).enumerated() {
          try FileManager.default.setAttributes([.modificationDate: time.addingTimeInterval(equal ? 0 : Double(offset))], ofItemAtPath: unit.path)
        }
        let index = try open(root, workspace, database: "db-\(equal)")
        let rows = index.canonicalOccurrences(ofName: "Shared")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.compactMap(\.unitName)), Set(units.map(\.lastPathComponent)))
        XCTAssertEqual(Set(rows.map(\.location.timestamp)).count, equal ? 1 : 2)
        for row in rows {
          XCTAssertEqual(row.location.isSystem, row.unitName?.hasPrefix("b.o-") == true)
        }
      }
    }
  }

  func testIncompleteRecordPreservesOtherLegacyRecordsButFailsVerifiedImport() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("main.c")
      try "struct LostHeader { int x; };\n".write(to: root.appendingPathComponent("lost.h"), atomically: true, encoding: .utf8)
      try "#include \"lost.h\"\nstruct Survives { int x; };\n".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "main.o", root: root, workspace: workspace)
      let header = try XCTUnwrap(records(root).first { $0.lastPathComponent.hasPrefix("lost.h-") })
      XCTAssertEqual(try records(root).count, 2)
      try FileManager.default.removeItem(at: header)
      let legacy = try open(root, workspace, database: "legacy-partial-records", verified: false)
      XCTAssertEqual(legacy.canonicalOccurrences(ofName: "Survives").count, 1)
      XCTAssertTrue(legacy.canonicalOccurrences(ofName: "LostHeader").isEmpty)
      XCTAssertThrowsError(try open(root, workspace, database: "verified-partial-records")) { error in
        guard case IndexStoreDBError.incompleteImport = error else {
          return XCTFail("Expected incompleteImport, got \(error)")
        }
      }
    }
  }

  func testVerifiedNameKeyWithMissingProviderIsReadFailure() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("main.c")
      try "struct MyStruct { int x; };\n".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "main.o", root: root, workspace: workspace)
      do {
        let index = try open(root, workspace)
        XCTAssertEqual(index.canonicalOccurrences(ofName: "MyStruct").count, 1)
      }
      XCTAssertTrue(clearDatabaseTable(try savedDatabase(root, name: "db").path, "usrs"))
      let index = try open(root, workspace, readonly: true)
      XCTAssertTrue(index.allSymbolNames().contains("MyStruct"))
      XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: "MyStruct") { _ in
        XCTFail("A missing name-to-provider edge must fail verified traversal")
        return true
      })
      XCTAssertTrue(index.forEachCanonicalSymbolOccurrence(byName: "Absent") { _ in
        XCTFail("A genuinely absent name must complete normally")
        return true
      })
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
      for verified in [false, true] {
        let index = try open(root, workspace, verified: verified, readonly: true)
        XCTAssertNil(index.dateOfLatestUnitFor(filePath: source.path))
        XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: "MyStruct") { _ in
          XCTFail("Invalid unit metadata must not emit a row")
          return true
        })
      }
    }
  }

  func testMissingRecordFailsImportAndCheckedRead() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("missing.c")
      try "struct Missing { int value; };\n".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "missing.o", root: root, workspace: workspace)
      let index = try open(root, workspace)
      let usr = try XCTUnwrap(index.canonicalOccurrences(ofName: "Missing").first?.symbol.usr)
      let record = try XCTUnwrap(records(root).first)
      try FileManager.default.removeItem(at: record)
      XCTAssertThrowsError(try open(root, workspace, database: "incomplete"))
      XCTAssertFalse(index.forEachCanonicalSymbolOccurrence(byName: "Missing") { _ in
        XCTFail("missing record must not produce an occurrence")
        return true
      })
      XCTAssertFalse(index.forEachSymbolOccurrence(byUSR: usr, roles: .definition) { _ in
        XCTFail("missing record must not produce an occurrence")
        return true
      })
      XCTAssertTrue(index.forEachCanonicalSymbolOccurrence(byName: "Nonexistent") { _ in
        XCTFail("unexpected occurrence")
        return true
      })
    }
  }

#if os(macOS)
  // Re-export the real library with one deliberately incomplete traversal.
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

  func testVerifiedImportRejectsRecordWithoutSourcePath() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("main.c")
      try "struct MyStruct { int x; };\n".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "main.o", root: root, workspace: workspace)
      let index = try open(root, workspace)
      XCTAssertEqual(index.canonicalOccurrences(ofName: "MyStruct").count, 1)
      let library = try failingLibrary(root, toolchain: workspace, name: "missing-path", implementation: """
        typedef struct { const char *data; size_t length; } StringRef;
        StringRef indexstore_unit_dependency_get_filepath(void *dep) {
          return (StringRef){"", 0};
        }
        """)
      XCTAssertThrowsError(try open(root, workspace, database: "missing-record-path", library: library)) { error in
        guard case IndexStoreDBError.incompleteImport = error else {
          return XCTFail("Expected incompleteImport, got \(error)")
        }
      }
      let legacy = try open(root, workspace, database: "legacy-missing-path", verified: false, library: library)
      XCTAssertTrue(legacy.canonicalOccurrences(ofName: "MyStruct").isEmpty)
    }
  }

  func testIncompleteUnitEnumerationAndMetadataFailures() throws {
    try withStore { root, workspace in
      for name in ["bad", "good"] {
        let source = root.appendingPathComponent(name + ".c")
        try "struct \(name.capitalized) { int value; };\n".write(to: source, atomically: true, encoding: .utf8)
        try compile(source, output: name + ".o", root: root, workspace: workspace)
      }
      func assertIncomplete(_ library: IndexStoreLibrary, database: String) {
        XCTAssertThrowsError(try open(root, workspace, database: database, library: library)) { error in
          guard case IndexStoreDBError.incompleteImport = error else {
            return XCTFail("Expected incompleteImport, got \(error)")
          }
        }
      }
      for stopAfter in [0, 1] {
        let library = try failingLibrary(root, toolchain: workspace, name: "units-\(stopAfter)", implementation: """
          typedef struct { const char *data; size_t length; } StringRef;
          typedef bool (*Apply)(void *, StringRef);
          struct State { void *context; Apply callback; int count; };
          static bool limited(void *context, StringRef name) {
            struct State *state = context;
            bool next = state->callback(state->context, name);
            return next && ++state->count < \(stopAfter);
          }
          bool indexstore_store_units_apply_f(void *store, unsigned sorted, void *context, Apply apply) {
            if (\(stopAfter) == 0) return false;
            typedef bool (*Fn)(void *, unsigned, void *, Apply);
            Fn real = (Fn)real_symbol("indexstore_store_units_apply_f");
            struct State state = { context, apply, 0 };
            return real(store, sorted, &state, limited);
          }
          """)
        assertIncomplete(library, database: "incomplete-enumeration-\(stopAfter)")
        if stopAfter == 1 {
          let legacy = try open(root, workspace, database: "partial-enumeration", verified: false, library: library)
          let count = legacy.canonicalOccurrences(ofName: "Bad").count + legacy.canonicalOccurrences(ofName: "Good").count
          XCTAssertEqual(count, 1, "The valid unit delivered before failure must still be imported")
        }
      }
      for duplicate in [false, true] {
        let library = try failingLibrary(root, toolchain: workspace, name: "false-success-\(duplicate)", implementation: """
          typedef struct { const char *data; size_t length; } StringRef;
          typedef bool (*Apply)(void *, StringRef);
          struct State { void *context; Apply callback; int count; };
          static bool limited(void *context, StringRef name) {
            struct State *state = context;
            bool next = state->callback(state->context, name);
            if (!\(duplicate ? 1 : 0)) return false;
            if (++state->count == 2) state->callback(state->context, name);
            return next;
          }
          bool indexstore_store_units_apply_f(void *store, unsigned sorted, void *context, Apply apply) {
            typedef bool (*Fn)(void *, unsigned, void *, Apply);
            Fn real = (Fn)real_symbol("indexstore_store_units_apply_f");
            struct State state = { context, apply, 0 };
            real(store, sorted, &state, limited);
            return true;
          }
          """)
        assertIncomplete(library, database: "false-success-\(duplicate)")
      }
      let modTime = try failingLibrary(root, toolchain: workspace, name: "mtime-failure", implementation: """
        #include <stdint.h>
        #include <string.h>
        bool indexstore_store_get_unit_modification_time(void *store, const char *name,
            int64_t *seconds, int64_t *nanoseconds, void **error) {
          if (strncmp(name, "bad.o-", 6) == 0) {
            *error = NULL;
            return true;
          }
          typedef bool (*Fn)(void *, const char *, int64_t *, int64_t *, void **);
          return ((Fn)real_symbol("indexstore_store_get_unit_modification_time"))(store, name, seconds, nanoseconds, error);
        }
        """)
      assertIncomplete(modTime, database: "incomplete-mtime")
      let legacy = try open(root, workspace, database: "legacy-mtime", verified: false, library: modTime)
      XCTAssertEqual(legacy.canonicalOccurrences(ofName: "Good").count, 1)
      XCTAssertTrue(legacy.canonicalOccurrences(ofName: "Bad").isEmpty)

      let unitReader = try failingLibrary(root, toolchain: workspace, name: "unit-reader-failure", implementation: """
        #include <string.h>
        void *indexstore_unit_reader_create(void *store, const char *name, void **error) {
          if (strncmp(name, "bad.o-", 6) == 0) {
            *error = NULL;
            return NULL;
          }
          typedef void *(*Fn)(void *, const char *, void **);
          return ((Fn)real_symbol("indexstore_unit_reader_create"))(store, name, error);
        }
        """)
      assertIncomplete(unitReader, database: "incomplete-unit-reader")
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

  func testImportRejectsIncompleteNestedTraversal() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("nested.c")
      try "struct Nested { int value; };\n".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "nested.o", root: root, workspace: workspace)
      let dependencies = try failingLibrary(root, toolchain: workspace, name: "dependencies-failure", implementation: """
        bool indexstore_unit_reader_dependencies_apply_f(void *reader, void *context,
            bool (*apply)(void *, void *)) {
          typedef bool (*Fn)(void *, void *, bool (*)(void *, void *));
          Fn real = (Fn)real_symbol("indexstore_unit_reader_dependencies_apply_f");
          real(reader, context, apply);
          return false;
        }
        """)
      XCTAssertThrowsError(try open(root, workspace, database: "bad-dependencies", library: dependencies))
      let symbols = try failingLibrary(root, toolchain: workspace, name: "symbols-failure", implementation: """
        struct State { void *context; bool (*apply)(void *, void *); };
        static bool first(void *context, void *symbol) {
          struct State *state = context;
          state->apply(state->context, symbol);
          return false;
        }
        bool indexstore_record_reader_symbols_apply_f(void *reader, bool nocache,
            void *context, bool (*apply)(void *, void *)) {
          typedef bool (*Fn)(void *, bool, void *, bool (*)(void *, void *));
          Fn real = (Fn)real_symbol("indexstore_record_reader_symbols_apply_f");
          struct State state = { context, apply };
          real(reader, nocache, &state, first);
          return false;
        }
        """)
      XCTAssertThrowsError(try open(root, workspace, database: "bad-symbols", library: symbols))
    }
  }
  func testRawReaderPreservesUnknownCodesAndRejectsMalformedNativeStrings() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("raw.c")
      try "struct Known { int x; };".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "raw.o", root: root, workspace: workspace)
      let record = Data(try XCTUnwrap(records(root).first).lastPathComponent.utf8)
      let store = root.appendingPathComponent("store").path
      let unknown = try failingLibrary(root, toolchain: workspace, name: "unknown-symbol", implementation: """
        unsigned indexstore_symbol_get_language(void *symbol) { return 271; }
        unsigned indexstore_symbol_get_kind(void *symbol) { return 272; }
        """)
      let raw = try RawIndexStore(storePath: store, library: unknown)
      var budget = RawIndexStoreBudget(visits: 10_000, stringBytes: 1_000_000)
      var observed = 0
      XCTAssertEqual(raw.visitRecord(named: record, budget: &budget) { event in
        if event.kind == .symbol || event.kind == .occurrenceBegin {
          observed += 1
          XCTAssertEqual(event.language, 271)
          XCTAssertEqual(event.symbolKind, 272)
        }
        return true
      }, .complete)
      XCTAssertGreaterThan(observed, 0)
      for (label, bytes) in [("invalid-utf8", "{(char)0xff}"), ("embedded-nul", "{0}"), ("null-carrier", "{1}")] {
        let malformed = try failingLibrary(root, toolchain: workspace, name: label, implementation: """
          typedef struct { const char *data; size_t length; } StringRef;
          StringRef indexstore_symbol_get_usr(void *symbol) {
            static const char value[] = \(bytes);
            return (StringRef){\(label == "null-carrier" ? "NULL" : "value"), 1};
          }
          """)
        let invalid = try RawIndexStore(storePath: store, library: malformed)
        XCTAssertEqual(invalid.visitRecord(named: record, budget: &budget) { event in
          XCTAssertNotEqual(event.kind, .symbol)
          XCTAssertNotEqual(event.kind, .recordEnd)
          return true
        }, .invalidData)
        XCTAssertThrowsError(try open(root, workspace, database: "import-" + label, library: malformed)) {
          guard case IndexStoreDBError.incompleteImport = $0 else { return XCTFail("unexpected error: \($0)") }
        }
      }
    }
  }

  func testRelativeRawPathsUseUnitWorkingDirectory() throws {
    try withStore { root, workspace in
      let directory = root.appendingPathComponent("sources")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let source = directory.appendingPathComponent("File.c")
      try "struct RelativeType { int x; };".write(to: source, atomically: true, encoding: .utf8)
      let process = Process()
      process.executableURL = workspace.clang
      process.currentDirectoryURL = directory
      process.arguments = ["-c", "File.c", "-index-store-path", root.appendingPathComponent("store").path,
                           "-o", root.appendingPathComponent("relative.o").path]
      try process.run()
      process.waitUntilExit()
      XCTAssertEqual(process.terminationStatus, 0)
      let relative = try failingLibrary(root, toolchain: workspace, name: "relative-path", implementation: """
        typedef struct { const char *data; size_t length; } StringRef;
        StringRef indexstore_unit_reader_get_main_file(void *unit) { return (StringRef){"File.c", 6}; }
        StringRef indexstore_unit_dependency_get_filepath(void *dep) { return (StringRef){"File.c", 6}; }
        """)
      let raw = try RawIndexStore(storePath: root.appendingPathComponent("store").path, library: relative)
      var budget = RawIndexStoreBudget(visits: 10_000, stringBytes: 1_000_000)
      var spelling = Data()
      XCTAssertEqual(raw.visitUnits(budget: &budget) { event in
        if event.kind == .unitBegin {
          XCTAssertEqual(event.path, Data("File.c".utf8))
          spelling = event.workingDirectory + Data("/File.c".utf8)
        }
        return true
      }, .complete)
      XCTAssertFalse(spelling.isEmpty)
      let index = try open(root, workspace, database: "relative", library: relative)
      let canonical = try XCTUnwrap(realpath(source.path, nil))
      defer { free(canonical) }
      var count = 0
      XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: String(cString: canonical), budget: &budget) { event in
        XCTAssertEqual(event.rawPath, spelling)
        XCTAssertEqual(event.mainFile, spelling)
        count += 1
        return true
      }, .complete)
      XCTAssertGreaterThan(count, 0)
      let invalid = try failingLibrary(root, toolchain: workspace, name: "missing-workdir", implementation: """
        typedef struct { const char *data; size_t length; } StringRef;
        StringRef indexstore_unit_reader_get_working_dir(void *unit) { return (StringRef){"", 0}; }
        StringRef indexstore_unit_dependency_get_filepath(void *dep) { return (StringRef){"File.c", 6}; }
        """)
      XCTAssertThrowsError(try open(root, workspace, database: "missing-workdir", library: invalid)) { error in
        guard case IndexStoreDBError.incompleteImport = error else { return XCTFail("unexpected error: \(error)") }
      }
    }
  }

  func testActualImportPreservesRawModuleAndRejectsFallbackConflict() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("raw.c")
      try "struct Example { int x; };".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "raw.o", root: root, workspace: workspace)
      let first = root.appendingPathComponent("A.swift"), second = root.appendingPathComponent("B.swift")
      try FileManager.default.copyItem(at: source, to: first)
      try FileManager.default.copyItem(at: source, to: second)
      let canonicalA = try XCTUnwrap(realpath(first.path, nil)), canonicalB = try XCTUnwrap(realpath(second.path, nil))
      defer { free(canonicalA); free(canonicalB) }
      let pathA = String(cString: canonicalA), pathB = String(cString: canonicalB)
      func library(_ label: String, repeatedPath: String) throws -> IndexStoreLibrary {
        try failingLibrary(root, toolchain: workspace, name: label, implementation: """
          #include <string.h>
          typedef struct { const char *data; size_t length; } StringRef;
          static int member;
          static StringRef value(const char *text) { return (StringRef){text, strlen(text)}; }
          StringRef indexstore_unit_reader_get_working_dir(void *unit) { return value("\(root.path)"); }
          StringRef indexstore_unit_reader_get_module_name(void *unit) { return value("Fixture"); }
          StringRef indexstore_unit_dependency_get_modulename(void *dep) { return value(member == 0 ? "" : "Fixture"); }
          StringRef indexstore_unit_dependency_get_filepath(void *dep) {
            return value(member == 0 ? "A.swift" : member == 1 ? "\(repeatedPath)" : "B.swift");
          }
          struct State { void *context; bool (*apply)(void *, void *); };
          static bool duplicate(void *context, void *dep) {
            struct State *state = context;
            for (member = 0; member < 3; member++) if (!state->apply(state->context, dep)) return false;
            return true;
          }
          bool indexstore_unit_reader_dependencies_apply_f(void *reader, void *context, bool (*apply)(void *, void *)) {
            typedef bool (*Fn)(void *, void *, bool (*)(void *, void *));
            Fn real = (Fn)real_symbol("indexstore_unit_reader_dependencies_apply_f");
            struct State state = { context, apply };
            return real(reader, &state, duplicate);
          }
          """)
      }
      let aliases = try library("raw-aliases", repeatedPath: "./A.swift")
      var recordName = ""
      do {
        let idx = try open(root, workspace, library: aliases)
        var budget = RawIndexStoreBudget(visits: 1_000, stringBytes: 1_000_000)
        var modules = Set<Data>(), spellings = Set<Data>()
        XCTAssertEqual(idx.visitVerifiedFileAssociations(canonicalPath: pathA, budget: &budget) { event in
          XCTAssertEqual(event.module, Data("Fixture".utf8))
          modules.insert(event.rawModule)
          spellings.insert(event.rawPath)
          recordName = String(decoding: event.name, as: UTF8.self)
          return true
        }, .complete)
        XCTAssertEqual(modules, [Data(), Data("Fixture".utf8)])
        XCTAssertEqual(spellings.count, 2)
        XCTAssertTrue(idx.symbolOccurrences(inFilePath: pathA).allSatisfy { $0.location.path == pathA })
        XCTAssertFalse(idx.symbolOccurrences(inFilePath: pathB).isEmpty)
      }
      XCTAssertFalse(recordName.isEmpty)
      let conflict = try library("raw-module-conflict", repeatedPath: "A.swift")
      XCTAssertThrowsError(try open(root, workspace, database: "conflicting", library: conflict)) {
        guard case IndexStoreDBError.incompleteImport = $0 else { return XCTFail("unexpected error: \($0)") }
      }
      XCTAssertTrue(removeProviderFile(try savedDatabase(root, name: "db").path, recordName, pathA))
      let reopened = try open(root, workspace, readonly: true, library: aliases)
      XCTAssertFalse(reopened.forEachSymbol(inFilePath: pathA) { _ in XCTFail("lost edge"); return true })
      XCTAssertFalse(reopened.forEachSymbolOccurrence(inFilePath: pathA) { _ in XCTFail("lost edge"); return true })
      var budget = RawIndexStoreBudget(visits: 1_000, stringBytes: 1_000_000)
      XCTAssertEqual(reopened.visitVerifiedFileAssociations(canonicalPath: pathA, budget: &budget) { _ in
        XCTFail("lost edge"); return true
      }, .failed)
      XCTAssertEqual(reopened.visitVerifiedFileAssociations(canonicalPath: pathB, budget: &budget) { _ in true }, .complete)
      XCTAssertFalse(reopened.symbolOccurrences(inFilePath: pathB).isEmpty)
    }
  }

  func testImportChargesConstructedPathsAndRecordOpenBeforeWork() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("raw.c")
      try "struct Example { int x; };".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "raw.o", root: root, workspace: workspace)
      let names = try storeUnits(root).map(\.lastPathComponent)
      let marker = root.appendingPathComponent("opened-record")
      let longDirectory = "/" + String(repeating: "d", count: 119)
      func library(_ label: String, directory: String, repeats: Int) throws -> IndexStoreLibrary {
        try failingLibrary(root, toolchain: workspace, name: label, implementation: """
          #include <stdio.h>
          #include <string.h>
          typedef struct { const char *data; size_t length; } StringRef;
          static StringRef value(const char *text) { return (StringRef){text, strlen(text)}; }
          StringRef indexstore_unit_reader_get_working_dir(void *unit) { return value("\(directory)"); }
          StringRef indexstore_unit_reader_get_main_file(void *unit) { return value("FileName.c"); }
          StringRef indexstore_unit_reader_get_output_file(void *unit) { return value("x.o"); }
          StringRef indexstore_unit_reader_get_sysroot_path(void *unit) { return value(""); }
          StringRef indexstore_unit_dependency_get_filepath(void *dep) { return value("FileName.c"); }
          struct State { void *context; bool (*apply)(void *, void *); };
          static bool multiply(void *context, void *dep) {
            struct State *state = context;
            for (int i = 0; i < \(repeats); i++) if (!state->apply(state->context, dep)) return false;
            return true;
          }
          bool indexstore_unit_reader_dependencies_apply_f(void *reader, void *context, bool (*apply)(void *, void *)) {
            typedef bool (*Fn)(void *, void *, bool (*)(void *, void *));
            Fn real = (Fn)real_symbol("indexstore_unit_reader_dependencies_apply_f");
            struct State state = { context, apply };
            return real(reader, &state, multiply);
          }
          void *indexstore_record_reader_create(void *store, const char *record, void **error) {
            FILE *file = fopen("\(marker.path)", "a");
            if (file) { fputs("1", file); fclose(file); }
            typedef void *(*Fn)(void *, const char *, void **);
            return ((Fn)real_symbol("indexstore_record_reader_create"))(store, record, error);
          }
          """)
      }
      func bounded(_ name: String, _ library: IndexStoreLibrary, _ budget: RawIndexStoreBudget) throws -> IndexStoreDB {
        try IndexStoreDB(storePath: root.appendingPathComponent("store").path,
          databasePath: root.appendingPathComponent(name).path, library: library,
          waitUntilDoneInitializing: true, listenToUnitEvents: false, verified: true,
          verifiedUnitNames: names, importBudget: budget)
      }
      let long = try library("long", directory: longDirectory, repeats: 1)
      XCTAssertThrowsError(try bounded("length-limit", long, .init(visits: 1000, stringBytes: 100_000, maximumFieldBytes: 128))) {
        guard case IndexStoreDBError.workLimitExceeded = $0 else { return XCTFail("unexpected error: \($0)") }
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
      let many = try library("many", directory: longDirectory, repeats: 12)
      let budget = RawIndexStoreBudget(visits: 100_000, stringBytes: 100_000)
      let one = try bounded("one", long, budget)
      let repeated = try bounded("many", many, budget)
      let singleRemaining = try XCTUnwrap(one.remainingImportBudget).remainingStringBytes
      let manyRemaining = try XCTUnwrap(repeated.remainingImportBudget).remainingStringBytes
      XCTAssertGreaterThanOrEqual(singleRemaining - manyRemaining, 11 * 131)
      XCTAssertThrowsError(try bounded("aggregate-limit", many,
        .init(visits: 100_000, stringBytes: budget.remainingStringBytes - manyRemaining - 1))) {
        guard case IndexStoreDBError.workLimitExceeded = $0 else { return XCTFail("unexpected error: \($0)") }
      }
      try FileManager.default.removeItem(at: marker)
      let short = try library("short", directory: root.path, repeats: 1)
      XCTAssertThrowsError(try bounded("record-before-open", short, .init(visits: 22, stringBytes: 100_000))) {
        guard case IndexStoreDBError.workLimitExceeded = $0 else { return XCTFail("unexpected error: \($0)") }
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
      XCTAssertThrowsError(try bounded("record-open", short, .init(visits: 23, stringBytes: 100_000))) {
        guard case IndexStoreDBError.workLimitExceeded = $0 else { return XCTFail("unexpected error: \($0)") }
      }
      XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "1")
    }
  }

  private func repeatedSwiftDependencies(_ root: URL, workspace: Toolchain,
                                         count: Int, moduleSize: Int) throws -> IndexStoreLibrary {
    try failingLibrary(root, toolchain: workspace, name: "repeated-swift-\(count)-\(moduleSize)", implementation: """
      #include <stdio.h>
      #include <string.h>
      typedef struct { const char *data; size_t length; } StringRef;
      static int member;
      static char module[\(moduleSize)];
      static char path[64];
      StringRef indexstore_unit_reader_get_module_name(void *unit) {
        memset(module, 'M', sizeof(module));
        return (StringRef){module, sizeof(module)};
      }
      StringRef indexstore_unit_dependency_get_modulename(void *dep) { return (StringRef){"", 0}; }
      StringRef indexstore_unit_dependency_get_filepath(void *dep) {
        snprintf(path, sizeof(path), "Alias%d.swift", member);
        return (StringRef){path, strlen(path)};
      }
      StringRef indexstore_unit_reader_get_working_dir(void *unit) {
        static const char directory[] = "\(root.path)";
        return (StringRef){directory, sizeof(directory) - 1};
      }
      struct State { void *context; bool (*apply)(void *, void *); };
      static bool repeat(void *context, void *dep) {
        struct State *state = context;
        for (member = 0; member < \(count); member++)
          if (!state->apply(state->context, dep)) return false;
        return true;
      }
      bool indexstore_unit_reader_dependencies_apply_f(void *reader, void *context, bool (*apply)(void *, void *)) {
        typedef bool (*Fn)(void *, void *, bool (*)(void *, void *));
        Fn real = (Fn)real_symbol("indexstore_unit_reader_dependencies_apply_f");
        struct State state = { context, apply };
        return real(reader, &state, repeat);
      }
      """)
  }

  func testRepeatedSwiftFallbackModuleConsumesImportBudget() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("raw.c")
      try "struct Example { int x; };".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "raw.o", root: root, workspace: workspace)
      let count = 64, moduleSize = 16384
      for i in 0..<count {
        try FileManager.default.copyItem(at: source, to: root.appendingPathComponent("Alias\(i).swift"))
      }
      let library = try repeatedSwiftDependencies(root, workspace: workspace, count: count, moduleSize: moduleSize)
      let names = try storeUnits(root).map(\.lastPathComponent)
      func bounded(_ name: String, _ bytes: UInt64) throws -> IndexStoreDB {
        try IndexStoreDB(storePath: root.appendingPathComponent("store").path,
          databasePath: root.appendingPathComponent(name).path, library: library,
          waitUntilDoneInitializing: true, listenToUnitEvents: false, verified: true,
          verifiedUnitNames: names, importBudget: .init(visits: 100_000, stringBytes: bytes))
      }
      XCTAssertThrowsError(try bounded("fallback-budget", 200_000)) {
        guard case IndexStoreDBError.workLimitExceeded = $0 else { return XCTFail("unexpected error: \($0)") }
      }
      let total: UInt64 = 5_000_000
      let index = try bounded("fallback-complete", total)
      let remaining = try XCTUnwrap(index.remainingImportBudget).remainingStringBytes
      XCTAssertGreaterThanOrEqual(total - remaining, UInt64(count * moduleSize))
      let expectedModule = Data(repeating: 77, count: moduleSize)
      for i in [0, count - 1] {
        let source = root.appendingPathComponent("Alias\(i).swift")
        let path = try XCTUnwrap(realpath(source.path, nil))
        defer { free(path) }
        var budget = RawIndexStoreBudget(visits: 1_000, stringBytes: 1_000_000)
        var matches = 0
        XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: String(cString: path), budget: &budget) { event in
          XCTAssertEqual(event.module, expectedModule)
          XCTAssertTrue(event.rawModule.isEmpty)
          matches += 1
          return true
        }, .complete)
        XCTAssertEqual(matches, 1)
      }
    }
  }

  func testCanonicalSymlinkResultIsChargedBeforeCacheAndReturn() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("raw.c")
      try "struct Example { int x; };".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "raw.o", root: root, workspace: workspace)
      let count = 32
      let shortTarget = root.appendingPathComponent("Short.swift")
      try FileManager.default.copyItem(at: source, to: shortTarget)
      var longDirectory = root
      for i in 0..<6 {
        longDirectory.appendPathComponent(String(repeating: "d", count: 100) + "\(i)")
      }
      try FileManager.default.createDirectory(at: longDirectory, withIntermediateDirectories: true)
      let longTarget = longDirectory.appendingPathComponent("Long.swift")
      try FileManager.default.copyItem(at: source, to: longTarget)
      let resolvedLong = try XCTUnwrap(realpath(longTarget.path, nil))
      defer { free(resolvedLong) }
      let canonicalLong = String(cString: resolvedLong)
      XCTAssertGreaterThan(canonicalLong.utf8.count, 256)
      func setLinks(to target: URL) throws {
        for i in 0..<count {
          let alias = root.appendingPathComponent("Alias\(i).swift")
          if FileManager.default.fileExists(atPath: alias.path) { try FileManager.default.removeItem(at: alias) }
          try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        }
      }
      let library = try repeatedSwiftDependencies(root, workspace: workspace, count: count, moduleSize: 7)
      let names = try storeUnits(root).map(\.lastPathComponent)
      func bounded(_ name: String, _ bytes: UInt64, _ field: Int) throws -> IndexStoreDB {
        try IndexStoreDB(storePath: root.appendingPathComponent("store").path,
          databasePath: root.appendingPathComponent(name).path, library: library,
          waitUntilDoneInitializing: true, listenToUnitEvents: false, verified: true,
          verifiedUnitNames: names, importBudget: .init(visits: 100_000, stringBytes: bytes, maximumFieldBytes: field))
      }
      let total: UInt64 = 1_000_000
      try setLinks(to: shortTarget)
      let short = try bounded("short-links", total, 256)
      let shortCost = total - (try XCTUnwrap(short.remainingImportBudget).remainingStringBytes)
      try setLinks(to: longTarget)
      XCTAssertThrowsError(try bounded("long-field-limit", total, 256)) {
        guard case IndexStoreDBError.workLimitExceeded = $0 else { return XCTFail("unexpected error: \($0)") }
      }
      XCTAssertThrowsError(try bounded("long-aggregate-limit", shortCost + 4096, 4096)) {
        guard case IndexStoreDBError.workLimitExceeded = $0 else { return XCTFail("unexpected error: \($0)") }
      }
      let long = try bounded("long-links", total, 4096)
      let longCost = total - (try XCTUnwrap(long.remainingImportBudget).remainingStringBytes)
      XCTAssertGreaterThanOrEqual(longCost, UInt64(count * canonicalLong.utf8.count))
      var budget = RawIndexStoreBudget(visits: 10_000, stringBytes: 1_000_000)
      var spellings = Set<Data>()
      XCTAssertEqual(long.visitVerifiedFileAssociations(canonicalPath: canonicalLong, budget: &budget) {
        XCTAssertEqual($0.path, Data(canonicalLong.utf8))
        spellings.insert($0.rawPath)
        return true
      }, .complete)
      XCTAssertEqual(spellings.count, count)
    }
  }

  func testVerifiedImportUsesTheSameCarrierItValidated() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("raw.c")
      try "struct Example { int x; };".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "raw.o", root: root, workspace: workspace)
      let implementation = """
        #include <string.h>
        #include <stdint.h>
        typedef struct { const char *data; size_t length; } StringRef;
        static char scratch[2048];
        static StringRef value(const char *text) {
          size_t length = strlen(text);
          memcpy(scratch, text, length);
          return (StringRef){scratch, length};
        }
        typedef bool (*Apply)(void *, StringRef);
        struct State { void *context; Apply callback; };
        static bool borrowedUnit(void *context, StringRef unit) {
          struct State *state = context;
          memcpy(scratch, unit.data, unit.length);
          return state->callback(state->context, (StringRef){scratch, unit.length});
        }
        bool indexstore_store_units_apply_f(void *store, unsigned sorted, void *context, Apply apply) {
          typedef bool (*Fn)(void *, unsigned, void *, Apply);
          struct State state = { context, apply };
          return ((Fn)real_symbol("indexstore_store_units_apply_f"))(store, sorted, &state, borrowedUnit);
        }
        bool indexstore_store_get_unit_modification_time(void *store, const char *name,
            int64_t *seconds, int64_t *nanoseconds, void **error) {
          typedef bool (*Fn)(void *, const char *, int64_t *, int64_t *, void **);
          bool result = ((Fn)real_symbol("indexstore_store_get_unit_modification_time"))(store, name, seconds, nanoseconds, error);
          memset(scratch, '!', sizeof(scratch));
          return result;
        }
        #define ONCE(name, first) StringRef name(void *obj) { static int calls; \\
          return calls++ == 0 ? value(first) : (StringRef){NULL, 1}; }
        ONCE(indexstore_unit_reader_get_working_dir, "\(root.path)")
        ONCE(indexstore_unit_reader_get_main_file, "raw.c")
        ONCE(indexstore_unit_reader_get_output_file, "raw.o")
        ONCE(indexstore_unit_reader_get_sysroot_path, "")
        ONCE(indexstore_unit_reader_get_module_name, "UnitModule")
        ONCE(indexstore_unit_dependency_get_filepath, "raw.c")
        ONCE(indexstore_unit_dependency_get_modulename, "RecordModule")
        StringRef indexstore_unit_reader_get_target(void *obj) {
          static int calls;
          static char huge[8192];
          memset(huge, 'X', sizeof(huge));
          return calls++ == 0 ? value("FirstTarget") : (StringRef){huge, sizeof(huge)};
        }
        StringRef indexstore_unit_dependency_get_name(void *dep) {
          static int calls;
          typedef StringRef (*Fn)(void *);
          return calls++ == 0 ? ((Fn)real_symbol("indexstore_unit_dependency_get_name"))(dep) : (StringRef){NULL, 1};
        }
        """
      let rawLibrary = try failingLibrary(root, toolchain: workspace, name: "raw-changing-getters", implementation: implementation)
      let raw = try RawIndexStore(storePath: root.appendingPathComponent("store").path, library: rawLibrary)
      let unit = try XCTUnwrap(storeUnits(root).first).lastPathComponent
      let record = try XCTUnwrap(records(root).first).lastPathComponent
      var rawBudget = RawIndexStoreBudget(visits: 1_000, stringBytes: 1_000_000, maximumFieldBytes: 1024)
      var units = 0, dependencies = 0
      XCTAssertEqual(raw.visitUnits(budget: &rawBudget) { event in
        if event.kind == .unitBegin {
          XCTAssertEqual(event.name, Data(unit.utf8))
          XCTAssertEqual(event.workingDirectory, Data(root.path.utf8))
          XCTAssertEqual(event.path, Data("raw.c".utf8))
          XCTAssertEqual(event.module, Data("UnitModule".utf8))
          XCTAssertEqual(event.target, Data("FirstTarget".utf8))
          units += 1
        } else if event.kind == .dependency {
          XCTAssertEqual(event.name, Data(record.utf8))
          XCTAssertEqual(event.path, Data("raw.c".utf8))
          XCTAssertEqual(event.module, Data("RecordModule".utf8))
          dependencies += 1
        }
        return true
      }, .complete)
      XCTAssertEqual(units, 1)
      XCTAssertEqual(dependencies, 1)
      let poisoned = try failingLibrary(root, toolchain: workspace, name: "changing-getters", implementation: implementation)
      let index = try IndexStoreDB(storePath: root.appendingPathComponent("store").path,
        databasePath: root.appendingPathComponent("captured-fields").path, library: poisoned,
        waitUntilDoneInitializing: true, listenToUnitEvents: false, verified: true,
        verifiedUnitNames: try storeUnits(root).map(\.lastPathComponent),
        importBudget: .init(visits: 1_000, stringBytes: 1_000_000, maximumFieldBytes: 1024))
      let canonical = try XCTUnwrap(realpath(source.path, nil))
      defer { free(canonical) }
      let path = String(cString: canonical)
      var budget = RawIndexStoreBudget(visits: 1000, stringBytes: 1_000_000, maximumFieldBytes: 1024)
      var count = 0
      XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &budget) { event in
        XCTAssertEqual(event.unitName, Data(unit.utf8))
        XCTAssertEqual(event.target, Data("FirstTarget".utf8))
        XCTAssertEqual(event.module, Data("RecordModule".utf8))
        XCTAssertEqual(event.rawModule, Data("RecordModule".utf8))
        XCTAssertEqual(event.rawPath, Data(source.path.utf8))
        XCTAssertEqual(event.mainFile, Data(source.path.utf8))
        count += 1
        return true
      }, .complete)
      XCTAssertEqual(count, 1)
    }
  }

  func testRawAndVerifiedSymbolsOwnValidatedNativeFields() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("scratch.cpp")
      try "struct Base {}; struct Derived : Base {};".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "scratch.o", root: root, workspace: workspace)
      let record = Data(try XCTUnwrap(records(root).first).lastPathComponent.utf8)
      let store = root.appendingPathComponent("store").path
      func library(_ label: String, malformed: Bool) throws -> IndexStoreLibrary {
        try failingLibrary(root, toolchain: workspace, name: label, implementation: """
          #include <string.h>
          typedef struct { const char *data; size_t length; } StringRef;
          static char scratch[5];
          StringRef indexstore_symbol_get_name(void *symbol) {
            memcpy(scratch, "bravo", 5);
            return (StringRef){scratch, 5};
          }
          StringRef indexstore_symbol_get_usr(void *symbol) {
            memcpy(scratch, "alpha", 5);
            if (\(malformed ? 1 : 0)) scratch[0] = (char)0xff;
            return (StringRef){scratch, 5};
          }
          """)
      }
      let shared = try library("symbol-scratch", malformed: false)
      let raw = try RawIndexStore(storePath: store, library: shared)
      var budget = RawIndexStoreBudget(visits: 100_000, stringBytes: 1_000_000)
      var symbols = 0, occurrences = 0, relations = 0
      XCTAssertEqual(raw.visitRecord(named: record, budget: &budget) { event in
        switch event.kind {
        case .symbol: symbols += 1
        case .occurrenceBegin: occurrences += 1
        case .relation: relations += 1
        default: return true
        }
        XCTAssertEqual(event.name, Data("bravo".utf8))
        XCTAssertEqual(event.usr, Data("alpha".utf8))
        return true
      }, .complete)
      XCTAssertGreaterThan(symbols, 0)
      XCTAssertGreaterThan(occurrences, 0)
      XCTAssertGreaterThan(relations, 0)
      let index = try open(root, workspace, database: "symbols-captured", library: shared)
      XCTAssertEqual(Set(index.allSymbolNames()), ["bravo"])
      let canonical = try XCTUnwrap(realpath(source.path, nil))
      defer { free(canonical) }
      var count = 0
      XCTAssertTrue(index.forEachSymbolOccurrence(inFilePath: String(cString: canonical)) { occurrence in
        XCTAssertEqual(occurrence.symbol.name, "bravo")
        XCTAssertEqual(occurrence.symbol.usr, "alpha")
        for relation in occurrence.relations {
          XCTAssertEqual(relation.symbol.name, "bravo")
          XCTAssertEqual(relation.symbol.usr, "alpha")
        }
        count += 1
        return true
      })
      XCTAssertGreaterThan(count, 0)
      let malformed = try library("invalid-symbol-scratch", malformed: true)
      let invalid = try RawIndexStore(storePath: store, library: malformed)
      XCTAssertEqual(invalid.visitRecord(named: record, budget: &budget) { event in
        XCTAssertNotEqual(event.kind, .symbol)
        XCTAssertNotEqual(event.kind, .recordEnd)
        return true
      }, .invalidData)
      XCTAssertThrowsError(try open(root, workspace, database: "invalid-scratch-import", library: malformed)) {
        guard case IndexStoreDBError.incompleteImport = $0 else { return XCTFail("unexpected error: \($0)") }
      }
    }
  }

#endif
  func testFileTraversalVisitsAllHeaderProvidersAndRawCensus() throws {
    try withStore { root, workspace in
      let header = root.appendingPathComponent("Shared.h")
      try """
      #if FIRST
      struct FirstType { int value; };
      #else
      struct SecondType { int value; };
      #endif
      """.write(to: header, atomically: true, encoding: .utf8)
      let first = root.appendingPathComponent("first.c")
      let second = root.appendingPathComponent("second.c")
      try "#include \"Shared.h\"\nstruct FirstType first;\n".write(to: first, atomically: true, encoding: .utf8)
      try "#include \"Shared.h\"\nstruct SecondType second;\n".write(to: second, atomically: true, encoding: .utf8)
      try compile(second, output: "second.o", root: root, workspace: workspace)
      try compile(first, output: "first.o", root: root, workspace: workspace, flags: ["-DFIRST=1"])
      let canonical = try XCTUnwrap(realpath(header.path, nil))
      defer { free(canonical) }
      let path = String(cString: canonical)
      let raw = try RawIndexStore(storePath: root.appendingPathComponent("store").path, library: workspace.library)
      var budget = RawIndexStoreBudget(visits: 10_000, stringBytes: 1_000_000)
      var recordNames = Set<Data>()
      var unitNames = Set<Data>()
      var currentUnit: Data?
      XCTAssertEqual(raw.visitUnits(budget: &budget) { event in
        switch event.kind {
        case .unitBegin:
          currentUnit = event.name
          XCTAssertFalse(event.workingDirectory.isEmpty)
        case .dependency:
          if String(decoding: event.path, as: UTF8.self).hasSuffix("/Shared.h") && !event.name.isEmpty {
            recordNames.insert(event.name)
            if let currentUnit { unitNames.insert(currentUnit) }
          }
        case .unitEnd: currentUnit = nil
        default: XCTFail("unexpected unit traversal event")
        }
        return true
      }, .complete)
      XCTAssertEqual(recordNames.count, 2)
      XCTAssertEqual(unitNames.count, 2)
      var rawTypes = Set<String>()
      for record in recordNames {
        var sawEnd = false
        XCTAssertEqual(raw.visitRecord(named: record, budget: &budget) { event in
          if event.kind == .symbol { rawTypes.insert(String(decoding: event.name, as: UTF8.self)) }
          if event.kind == .recordEnd { sawEnd = true }
          return true
        }, .complete)
        XCTAssertTrue(sawEnd)
      }
      XCTAssertTrue(rawTypes.isSuperset(of: ["FirstType", "SecondType"]))
      for verified in [false, true] {
        let index = try open(root, workspace, database: verified ? "checked" : "ordinary", verified: verified)
        let symbols = index.symbols(inFilePath: path)
        XCTAssertTrue(Set(symbols.map(\.name)).isSuperset(of: ["FirstType", "SecondType"]))
        let occurrences = index.symbolOccurrences(inFilePath: path)
        XCTAssertTrue(Set(occurrences.map(\.symbol.name)).isSuperset(of: ["FirstType", "SecondType"]))
        XCTAssertTrue(occurrences.allSatisfy { $0.location.path == path })
        XCTAssertFalse(index.forEachSymbolOccurrence(inFilePath: path) { _ in false })
        if verified {
          var foundRecords = Set<Data>()
          var foundUnits = Set<Data>()
          XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &budget) { event in
            XCTAssertEqual(event.kind, .association)
            XCTAssertEqual(event.path, Data(path.utf8))
            XCTAssertFalse(event.rawPath.isEmpty)
            foundRecords.insert(event.name)
            foundUnits.insert(event.unitName)
            return true
          }, .complete)
          XCTAssertEqual(foundRecords, recordNames)
          XCTAssertEqual(foundUnits, unitNames)
        }
      }
    }
  }

  func testRawTraversalFailureStopAndBudgetAreDistinct() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("raw.cpp")
      try "struct Base {}; struct Derived : Base {};".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "raw.o", root: root, workspace: workspace)
      let name = Data(try XCTUnwrap(records(root).first).lastPathComponent.utf8)
      let raw = try RawIndexStore(storePath: root.appendingPathComponent("store").path, library: workspace.library)
      var budget = RawIndexStoreBudget(visits: 10_000, stringBytes: 1_000_000)
      XCTAssertEqual(raw.visitRecord(named: name, budget: &budget) { _ in false }, .stopped)
      var relationEvents = 0
      XCTAssertEqual(raw.visitRecord(named: name, budget: &budget) { event in
        if event.kind == .relation { relationEvents += 1 }
        return event.kind != .relation
      }, .stopped)
      XCTAssertEqual(relationEvents, 1)
      var tiny = RawIndexStoreBudget(visits: 1, stringBytes: 1_000_000)
      XCTAssertEqual(raw.visitRecord(named: name, budget: &tiny) { _ in true }, .workLimitExceeded)
      var noFields = RawIndexStoreBudget(visits: 100, stringBytes: 1000, maximumFieldBytes: 1)
      XCTAssertEqual(raw.visitRecord(named: name, budget: &noFields) { _ in XCTFail("oversize record name was delivered"); return true }, .workLimitExceeded)
      XCTAssertEqual(raw.visitRecord(named: Data([0xff]), budget: &budget) { _ in XCTFail("invalid name"); return true }, .invalidData)
      XCTAssertEqual(raw.visitRecord(named: name + Data([0, 65]), budget: &budget) { _ in XCTFail("NUL suffix"); return true }, .invalidData)
      XCTAssertEqual(raw.visitRecord(named: Data([0]), budget: &budget) { _ in XCTFail("NUL name"); return true }, .invalidData)
      var ended = false
      XCTAssertEqual(raw.visitRecord(named: Data("absent-record".utf8), budget: &budget) { event in
        ended = ended || event.kind == .recordEnd
        return true
      }, .failed)
      XCTAssertFalse(ended)
      let remaining = budget.remainingVisits
      XCTAssertEqual(raw.visitRecord(named: name, budget: &budget) { _ in true }, .complete)
      XCTAssertLessThan(budget.remainingVisits, remaining)
    }
  }

  func testRawCensusReportsEmptySwiftRecord() throws {
    try withStore { root, workspace in
      let empty = root.appendingPathComponent("Empty.swift")
      let valid = root.appendingPathComponent("Valid.swift")
      try "// No declarations.\n".write(to: empty, atomically: true, encoding: .utf8)
      try "public struct Known {}\n".write(to: valid, atomically: true, encoding: .utf8)
      let process = Process()
      process.executableURL = try XCTUnwrap(findTool(name: "swiftc"))
      process.arguments = ["-emit-module", "-module-name", "RawFixture", "-emit-module-path",
        root.appendingPathComponent("RawFixture.swiftmodule").path, "-index-store-path",
        root.appendingPathComponent("store").path, empty.path, valid.path]
      try process.run()
      process.waitUntilExit()
      XCTAssertEqual(process.terminationStatus, 0)
      let record = try XCTUnwrap(records(root).first { $0.lastPathComponent.hasPrefix("Empty.swift-") })
      let raw = try RawIndexStore(storePath: root.appendingPathComponent("store").path, library: workspace.library)
      var budget = RawIndexStoreBudget(visits: 100_000, stringBytes: 4_000_000)
      var events: [RawIndexStore.Event.Kind] = []
      XCTAssertEqual(raw.visitRecord(named: Data(record.lastPathComponent.utf8), budget: &budget) { event in
        events.append(event.kind)
        return true
      }, .complete)
      XCTAssertEqual(events, [.recordBegin, .recordEnd])
      let index = try open(root, workspace)
      XCTAssertTrue(index.forEachSymbolOccurrence(inFilePath: empty.resolvingSymlinksInPath().path) { _ in
        XCTFail("empty record must not produce occurrences")
        return true
      })
    }
  }

  func testVerifiedAssociationFixturePreservesTwoSpellingsAndRejectsMissingProof() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("Alias.c")
      try "struct Alias { int value; };".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "alias.o", root: root, workspace: workspace)
      let canonical = try XCTUnwrap(realpath(source.path, nil))
      defer { free(canonical) }
      let path = String(cString: canonical)
      let alias = root.appendingPathComponent("Other.c")
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
      let first = source.path, second = alias.path
      let record = try XCTUnwrap(records(root).first).lastPathComponent
      let unit = try XCTUnwrap(storeUnits(root).first).lastPathComponent
      func expected(_ spelling: String) -> RawIndexStore.Association {
        RawIndexStore.Association(unitName: Data(unit.utf8), recordName: Data(record.utf8),
          canonicalPath: Data(path.utf8), rawPath: Data(spelling.utf8), module: Data("Fixture".utf8),
          target: Data("fixture-target".utf8), workingDirectory: Data("/".utf8), mainFile: Data(first.utf8), isSystem: false)
      }
      let all = Set([expected(first), expected(second)])
      for omitSecond in [false, true] {
        let database = omitSecond ? "missing-alias" : "complete-alias"
        XCTAssertTrue(createAliasAssociationFixture(root.appendingPathComponent(database).path,
          unit, record, path, first, second, omitSecond, false))
        let index = try open(root, workspace, database: database, readonly: true)
        var budget = RawIndexStoreBudget(visits: 1_000, stringBytes: 1_000_000)
        var observed = Set<RawIndexStore.Association>()
        let result = index.verifyFileAssociations(canonicalPath: path, expected: all, budget: &budget) {
          observed.insert($0)
          return true
        }
        XCTAssertEqual(result, omitSecond ? .failed : .complete)
        if !omitSecond { XCTAssertEqual(observed, all) }
      }
      XCTAssertFalse(createAliasAssociationFixture(root.appendingPathComponent("conflicting-alias").path,
        unit, record, path, first, first, false, true))
    }
  }

  func testVerifiedImportReportsMapAndWorkLimits() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("bounded.c")
      try (0..<12000).map { "struct Budget\($0) { int value; };" }.joined(separator: "\n")
        .write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "bounded.o", root: root, workspace: workspace)
      let names = try storeUnits(root).map(\.lastPathComponent)
      func bounded(_ db: String, map: Int, budget: RawIndexStoreBudget) throws -> IndexStoreDB {
        try IndexStoreDB(storePath: root.appendingPathComponent("store").path,
          databasePath: root.appendingPathComponent(db).path, library: workspace.library,
          waitUntilDoneInitializing: true, listenToUnitEvents: false,
          verified: true, verifiedUnitNames: names, initialDatabaseSize: 1024 * 1024,
          maximumDatabaseSize: map, importBudget: budget)
      }
      let enough = RawIndexStoreBudget(visits: 1_000_000, stringBytes: 100_000_000)
      XCTAssertThrowsError(try bounded("map-refused", map: 1024 * 1024, budget: enough)) {
        guard case IndexStoreDBError.workLimitExceeded = $0 else { return XCTFail("unexpected error: \($0)") }
      }
      XCTAssertThrowsError(try bounded("visit-refused", map: 64 * 1024 * 1024,
        budget: RawIndexStoreBudget(visits: 10, stringBytes: 1_000_000))) {
        guard case IndexStoreDBError.workLimitExceeded = $0 else { return XCTFail("unexpected error: \($0)") }
      }
      let index = try bounded("growth-bounded", map: 64 * 1024 * 1024, budget: enough)
      XCTAssertEqual(index.allSymbolNames().filter { $0.hasPrefix("Budget") }.count, 12000)
      let remaining = try XCTUnwrap(index.remainingImportBudget)
      XCTAssertLessThan(remaining.remainingVisits, enough.remainingVisits - 24000)
    }
  }

  func testTinyMapLimitsAndLongRetryAreTyped() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("large.c")
      try (0..<35000).map { "struct Budget\($0) { int value; };" }.joined(separator: "\n")
        .write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "large.o", root: root, workspace: workspace)
      let names = try storeUnits(root).map(\.lastPathComponent)
      let page = Int(getpagesize())
      let store = root.appendingPathComponent("store").path
      func bounded(_ name: String, initial: Int, maximum: Int) throws -> IndexStoreDB {
        try IndexStoreDB(storePath: store, databasePath: root.appendingPathComponent(name).path,
          library: workspace.library, waitUntilDoneInitializing: true, listenToUnitEvents: false,
          verified: true, verifiedUnitNames: names, initialDatabaseSize: initial,
          maximumDatabaseSize: maximum, importBudget: .init(visits: 4_000_000, stringBytes: 400_000_000))
      }
      for pages in 1...3 {
        let cap = pages * page, name = "tiny-\(pages)"
        XCTAssertThrowsError(try bounded(name, initial: cap, maximum: cap)) {
          guard case IndexStoreDBError.workLimitExceeded = $0 else { return XCTFail("unexpected error: \($0)") }
        }
        if pages == 1 {
          XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path))
        } else {
          let db = try savedDatabase(root, name: name)
          XCTAssertLessThanOrEqual(try XCTUnwrap(db.appendingPathComponent("data.mdb").resourceValues(forKeys: [.fileSizeKey]).fileSize), cap)
        }
      }
      for initial in [4 * page, 1024 * 1024] {
        let cap = 4 * 1024 * 1024, name = "retry-\(initial)"
        XCTAssertThrowsError(try bounded(name, initial: initial, maximum: cap)) {
          guard case IndexStoreDBError.workLimitExceeded = $0 else { return XCTFail("unexpected error: \($0)") }
        }
        let db = try savedDatabase(root, name: name)
        XCTAssertLessThanOrEqual(try XCTUnwrap(db.appendingPathComponent("data.mdb").resourceValues(forKeys: [.fileSizeKey]).fileSize), cap)
      }
      let index = try bounded("growth-from-schema", initial: 2 * page, maximum: 32 * 1024 * 1024)
      XCTAssertEqual(index.allSymbolNames().filter { $0.hasPrefix("Budget") }.count, 35000)
    }
  }

  func testProviderFileMetadataMustMatchFirstRawAssociation() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("metadata.c")
      try "struct Metadata { int x; };".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "metadata.o", root: root, workspace: workspace)
      let canonical = try XCTUnwrap(realpath(source.path, nil))
      defer { free(canonical) }
      let path = String(cString: canonical)
      var usr = "", record = ""
      do {
        let index = try open(root, workspace)
        let definition = try XCTUnwrap(index.canonicalOccurrences(ofName: "Metadata").first)
        usr = definition.symbol.usr
        record = try XCTUnwrap(definition.recordName)
        var budget = RawIndexStoreBudget(visits: 1_000, stringBytes: 1_000_000)
        var observed = 0
        XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &budget) {
          XCTAssertFalse($0.isSystem)
          observed += 1
          return true
        }, .complete)
        XCTAssertEqual(observed, 1)
      }
      XCTAssertTrue(changeProviderFileMetadata(try savedDatabase(root, name: "db").path, record, path, nil, 1))
      do {
        let index = try open(root, workspace, readonly: true)
        var budget = RawIndexStoreBudget(visits: 1_000, stringBytes: 1_000_000)
        XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &budget) { _ in
          XCTFail("conflicting system flag"); return true
        }, .failed)
        XCTAssertFalse(index.forEachSymbol(inFilePath: path) { _ in XCTFail("conflicting system flag"); return true })
        XCTAssertFalse(index.forEachSymbolOccurrence(inFilePath: path) { _ in XCTFail("conflicting system flag"); return true })
        XCTAssertFalse(index.forEachSymbolOccurrence(byUSR: usr, roles: .definition) { _ in XCTFail("conflicting system flag"); return true })
      }
      let unit = try XCTUnwrap(storeUnits(root).first).lastPathComponent
      let alias = URL(fileURLWithPath: path).deletingLastPathComponent().path + "/./metadata.c"
      let dbName = "normalized-alias"
      XCTAssertTrue(createAliasAssociationFixture(root.appendingPathComponent(dbName).path, unit, record, path,
        path, alias, false, true))
      do {
        let index = try open(root, workspace, database: dbName, readonly: true)
        var budget = RawIndexStoreBudget(visits: 1_000, stringBytes: 1_000_000)
        var modules = Set<Data>()
        XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &budget) {
          modules.insert($0.module); return true
        }, .complete)
        XCTAssertEqual(modules, [Data("Fixture".utf8), Data("Other".utf8)])
        XCTAssertFalse(index.symbolOccurrences(inFilePath: path).isEmpty)
      }
      // Even if another alias has this module, the normalized row represents
      // the first actual raw association of this unit/record/file.
      XCTAssertTrue(changeProviderFileMetadata(try savedDatabase(root, name: dbName).path, record, path, "Other", -1))
      let index = try open(root, workspace, database: dbName, readonly: true)
      var budget = RawIndexStoreBudget(visits: 1_000, stringBytes: 1_000_000)
      XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &budget) { _ in
        XCTFail("changed normalized module"); return true
      }, .failed)
      XCTAssertFalse(index.forEachSymbolOccurrence(inFilePath: path) { _ in XCTFail("changed normalized module"); return true })
    }
  }

  func testCheckedCanonicalPathUsesBytePrefixForUnicode() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("raw.c")
      try "struct UnicodePath { int x; };".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "raw.o", root: root, workspace: workspace)
      let record = try XCTUnwrap(records(root).first).lastPathComponent
      let unit = try XCTUnwrap(storeUnits(root).first).lastPathComponent
      // The slash participates in a composed Character with U+0301, but is
      // still the first UTF-8 byte and an absolute Unix path separator.
      let path = "/\u{301}tmp/raw.c"
      let database = "unicode-path"
      XCTAssertTrue(createAliasAssociationFixture(root.appendingPathComponent(database).path,
        unit, record, path, path, path, true, false))
      let index = try open(root, workspace, database: database, readonly: true)
      var budget = RawIndexStoreBudget(visits: 1000, stringBytes: 1_000_000)
      var count = 0
      XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &budget) { event in
        XCTAssertEqual(event.path, Data(path.utf8))
        XCTAssertEqual(event.rawPath, Data(path.utf8))
        count += 1
        return true
      }, .complete)
      XCTAssertEqual(count, 1)
    }
  }

  func testCheckedAssociationsRejectOversizedMetadataBeforeComparing() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("large.c")
      try "struct Example { int x; };".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "large.o", root: root, workspace: workspace)
      let canonical = try XCTUnwrap(realpath(source.path, nil))
      defer { free(canonical) }
      let path = String(cString: canonical)
      do {
        let index = try open(root, workspace)
        var tiny = RawIndexStoreBudget(visits: 100, stringBytes: 1_000_000, maximumFieldBytes: 16)
        XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &tiny) { _ in
          XCTFail("oversized input was delivered"); return true
        }, .workLimitExceeded)
        var oversized = RawIndexStoreBudget(visits: 100, stringBytes: 1_000_000, maximumFieldBytes: 1024)
        XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path + "\0trailing", budget: &oversized) { _ in
          XCTFail("NUL input was delivered"); return true
        }, .invalidData)
        XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &oversized) { _ in true }, .complete)
      }
      XCTAssertTrue(enlargeFilename(try savedDatabase(root, name: "db").path, path, 8192))
      let index = try open(root, workspace, readonly: true)
      var budget = RawIndexStoreBudget(visits: 100, stringBytes: 1_000_000, maximumFieldBytes: 1024)
      XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &budget) { _ in
        XCTFail("corrupt filename was delivered"); return true
      }, .workLimitExceeded)
    }
  }

  func testCheckedFileOnlyUnitDoesNotReadUnrelatedWorkDirectory() throws {
    try withStore { root, workspace in
      let source = root.appendingPathComponent("raw.c")
      try "struct Example { int x; };".write(to: source, atomically: true, encoding: .utf8)
      try compile(source, output: "raw.o", root: root, workspace: workspace)
      let canonical = try XCTUnwrap(realpath(source.path, nil))
      defer { free(canonical) }
      let path = String(cString: canonical)
      let name = "file-only"
      XCTAssertTrue(createFileOnlyUnit(root.appendingPathComponent(name).path, "unit", path, 8192))
      let index = try open(root, workspace, database: name, readonly: true)
      var budget = RawIndexStoreBudget(visits: 1, stringBytes: UInt64(2 * path.utf8.count + 4), maximumFieldBytes: 1024)
      XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &budget) { _ in
        XCTFail("file-only unit has no provider"); return true
      }, .complete)
      XCTAssertEqual(budget.remainingStringBytes, 0)
      XCTAssertEqual(budget.remainingVisits, 0)
    }
  }

  func testCheckedAssociationTraversalDoesNotBatchUnitIDs() throws {
    try withStore { root, workspace in
      let header = root.appendingPathComponent("Many.h")
      try "struct Shared { int x; };".write(to: header, atomically: true, encoding: .utf8)
      for i in 0..<24 {
        let source = root.appendingPathComponent("unit\(i).c")
        try "#include \"Many.h\"\nstruct Shared value\(i);".write(to: source, atomically: true, encoding: .utf8)
        try compile(source, output: "unit\(i).o", root: root, workspace: workspace)
      }
      let index = try open(root, workspace)
      let canonical = try XCTUnwrap(realpath(header.path, nil))
      defer { free(canonical) }
      let path = String(cString: canonical)
      var zero = RawIndexStoreBudget(visits: 0, stringBytes: 100_000)
      XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &zero) { _ in
        XCTFail("unit was delivered despite exhausted quota"); return true
      }, .workLimitExceeded)
      // A checked per-unit traversal must never issue MDB_NEXT_MULTIPLE.
      XCTAssertTrue(failNextMultiple(1))
      defer { clearCursorFailure() }
      var budget = RawIndexStoreBudget(visits: 100_000, stringBytes: 10_000_000)
      var units = Set<Data>()
      XCTAssertEqual(index.visitVerifiedFileAssociations(canonicalPath: path, budget: &budget) {
        units.insert($0.unitName); return true
      }, .complete)
      XCTAssertEqual(units.count, 24)
    }
  }

  func testIndependentRawCensusSurvivesPartialReverseIndexLoss() throws {
    try withStore { root, workspace in
      let a = root.appendingPathComponent("a.cpp"), b = root.appendingPathComponent("b.cpp")
      try "struct Shared { int a; };".write(to: a, atomically: true, encoding: .utf8)
      try "struct Shared { int b; };".write(to: b, atomically: true, encoding: .utf8)
      try compile(a, output: "a.o", root: root, workspace: workspace)
      try compile(b, output: "b.o", root: root, workspace: workspace)
      var usr = ""
      var removedRecord = ""
      do {
        let index = try open(root, workspace)
        let definitions = index.canonicalOccurrences(ofName: "Shared")
        XCTAssertEqual(definitions.count, 2)
        usr = try XCTUnwrap(definitions.first?.symbol.usr)
        XCTAssertTrue(definitions.allSatisfy { $0.symbol.usr == usr })
        removedRecord = try XCTUnwrap(definitions.first?.recordName)
      }
      let database = try savedDatabase(root, name: "db")
      XCTAssertTrue(removeUSRProvider(database.path, usr, removedRecord))
      let reopened = try open(root, workspace, readonly: true)
      var indexed: Set<String> = []
      XCTAssertTrue(reopened.forEachSymbolOccurrence(byUSR: usr, roles: .definition) { occurrence in
        if let name = occurrence.recordName { indexed.insert(name) }
        return true
      })
      XCTAssertEqual(indexed.count, 1)
      XCTAssertFalse(indexed.contains(removedRecord))
      let raw = try RawIndexStore(storePath: root.appendingPathComponent("store").path, library: workspace.library)
      var budget = RawIndexStoreBudget(visits: 10_000, stringBytes: 10_000_000)
      var names = Set<Data>()
      XCTAssertEqual(raw.visitUnits(budget: &budget) { event in
        if event.kind == .dependency && event.dependencyKind == 2 { names.insert(event.name) }
        return true
      }, .complete)
      var rawDefinitions = Set<Data>()
      for name in names {
        XCTAssertEqual(raw.visitRecord(named: name, budget: &budget) { event in
          if event.kind == .occurrenceBegin && event.usr == Data(usr.utf8) && event.roles & 2 != 0 {
            rawDefinitions.insert(name)
          }
          return true
        }, .complete)
      }
      XCTAssertEqual(rawDefinitions.count, 2)
      XCTAssertTrue(rawDefinitions.contains(Data(removedRecord.utf8)))
      XCTAssertEqual(Set(indexed.map { Data($0.utf8) }).count, 1)
    }
  }

}
