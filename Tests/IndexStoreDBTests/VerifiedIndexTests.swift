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
#endif
}
