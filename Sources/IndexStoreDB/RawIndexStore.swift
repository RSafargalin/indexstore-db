// This source file is part of the Swift.org open source project.
// Licensed under Apache License v2.0 with Runtime Library Exception.
// See https://swift.org/LICENSE.txt for license information.

@_implementationOnly import IndexStoreDB_CIndexStoreDB
import Foundation

/// A budget shared across raw store visits. Strings are charged before the
/// native bridge copies or decodes them. This bounds observable traversal work,
/// not the internal memory usage of libIndexStore.
public struct RawIndexStoreBudget: Sendable {
  public var remainingVisits: UInt64
  public var remainingStringBytes: UInt64
  public let maximumFieldBytes: Int

  public init(visits: UInt64, stringBytes: UInt64, maximumFieldBytes: Int = 64 * 1024) {
    self.remainingVisits = visits
    self.remainingStringBytes = stringBytes
    self.maximumFieldBytes = max(0, maximumFieldBytes)
  }
}

public enum RawIndexStoreCompletion: Equatable, Sendable {
  case complete
  case stopped
  case failed
  case workLimitExceeded
  case invalidData

  fileprivate init(_ value: indexstoredb_raw_result_t) {
    switch value {
    case INDEXSTOREDB_RAW_COMPLETE: self = .complete
    case INDEXSTOREDB_RAW_STOPPED: self = .stopped
    case INDEXSTOREDB_RAW_LIMIT_EXCEEDED: self = .workLimitExceeded
    case INDEXSTOREDB_RAW_INVALID_DATA: self = .invalidData
    default: self = .failed
    }
  }
}

/// Independent read access to a compiler index store. It does not consult the
/// database or start a build. Callers must establish input identity and verify
/// the generation before and after a traversal. No partial traversal proves
/// absence of a symbol, dependency, or record.
public final class RawIndexStore {
  private let impl: UnsafeMutableRawPointer

  public struct Event: Sendable {
    public enum Kind: Equatable, Sendable {
      case unitBegin, dependency, unitEnd
      case recordBegin, symbol, occurrenceBegin, relation, occurrenceEnd, recordEnd, association
    }

    public let kind: Kind
    /// Length-delimited, validated UTF-8 bytes. Data preserves byte identity
    /// even for names that are canonically equivalent as Swift Strings.
    public let name: Data
    public let usr: Data
    public let path: Data
    public let workingDirectory: Data
    /// On associations, the effective module including the Swift compiler fallback.
    public let module: Data
    /// Original dependency module bytes on association events, even when empty.
    public let rawModule: Data
    public let target: Data
    public let unitName: Data
    public let rawPath: Data
    public let mainFile: Data
    /// These are libIndexStore numeric values, including unknown values.
    public let language: UInt32
    public let symbolKind: UInt32
    public let symbolSubkind: UInt32
    public let dependencyKind: UInt32
    public let properties: UInt64
    public let roles: UInt64
    public let relatedRoles: UInt64
    public let line: UInt32
    public let column: UInt32
    public let hasMainFile: Bool
    public let isSystem: Bool
    public let isModule: Bool
    public let isDebug: Bool

    fileprivate init(_ event: indexstoredb_raw_event_t) {
      switch event.kind {
      case INDEXSTOREDB_RAW_UNIT_BEGIN: kind = .unitBegin
      case INDEXSTOREDB_RAW_DEPENDENCY: kind = .dependency
      case INDEXSTOREDB_RAW_UNIT_END: kind = .unitEnd
      case INDEXSTOREDB_RAW_RECORD_BEGIN: kind = .recordBegin
      case INDEXSTOREDB_RAW_SYMBOL: kind = .symbol
      case INDEXSTOREDB_RAW_OCCURRENCE_BEGIN: kind = .occurrenceBegin
      case INDEXSTOREDB_RAW_RELATION: kind = .relation
      case INDEXSTOREDB_RAW_OCCURRENCE_END: kind = .occurrenceEnd
      case INDEXSTOREDB_RAW_ASSOCIATION: kind = .association
      default: kind = .recordEnd
      }
      func bytes(_ value: indexstoredb_raw_string_t) -> Data {
        guard let data = value.data, value.length > 0 else { return Data() }
        return Data(bytes: data, count: value.length)
      }
      name = bytes(event.name)
      usr = bytes(event.usr)
      path = bytes(event.path)
      workingDirectory = bytes(event.working_directory)
      module = bytes(event.module)
      rawModule = bytes(event.raw_module)
      target = bytes(event.target)
      unitName = bytes(event.unit_name)
      rawPath = bytes(event.raw_path)
      mainFile = bytes(event.main_file)
      language = event.language
      symbolKind = event.symbol_kind
      symbolSubkind = event.symbol_subkind
      dependencyKind = event.dependency_kind
      properties = event.properties
      roles = event.roles
      relatedRoles = event.related_roles
      line = event.line
      column = event.column
      hasMainFile = event.has_main_file
      isSystem = event.is_system
      isModule = event.is_module
      isDebug = event.is_debug
    }
  }

  /// A persisted provider/file/unit association. The caller derives the
  /// expected associations independently from raw unit dependencies, using
  /// its checked path resolver. Equality is byte based for every field.
  public struct Association: Hashable, Sendable {
    public let unitName: Data
    public let recordName: Data
    public let canonicalPath: Data
    public let rawPath: Data
    /// On associations, the effective module including the Swift compiler fallback.
    public let module: Data
    /// Original dependency module bytes on association events, even when empty.
    public let rawModule: Data
    public let target: Data
    public let workingDirectory: Data
    public let mainFile: Data
    public let isSystem: Bool

    public init(unitName: Data, recordName: Data, canonicalPath: Data, rawPath: Data,
                module: Data, target: Data, workingDirectory: Data, mainFile: Data, isSystem: Bool, rawModule: Data? = nil) {
      self.unitName = unitName
      self.recordName = recordName
      self.canonicalPath = canonicalPath
      self.rawPath = rawPath
      self.module = module
      self.rawModule = rawModule ?? module
      self.target = target
      self.workingDirectory = workingDirectory
      self.mainFile = mainFile
      self.isSystem = isSystem
    }

    public init?(_ event: Event) {
      guard event.kind == .association else { return nil }
      self.init(unitName: event.unitName, recordName: event.name, canonicalPath: event.path,
                rawPath: event.rawPath, module: event.module, target: event.target,
                workingDirectory: event.workingDirectory, mainFile: event.mainFile, isSystem: event.isSystem, rawModule: event.rawModule)
    }
  }

  public init(storePath: String, library: IndexStoreLibrary) throws {
    guard !storePath.utf8.contains(0) else {
      throw IndexStoreDBError.loadIndexStore("Invalid raw store path")
    }
    var error: indexstoredb_error_t?
    guard let store = indexstoredb_raw_store_create(storePath, library.library, &error) else {
      defer { indexstoredb_error_dispose(error) }
      throw IndexStoreDBError.loadIndexStore(error?.description ?? "Unable to read raw store")
    }
    impl = store
  }

  deinit { indexstoredb_release(impl) }

  /// UNIT_BEGIN contains its raw path, working directory, module and target.
  /// DEPENDENCY events belong to that unit until UNIT_END. Returns complete
  /// only if the traversal completed, including an empty store.
  public func visitUnits(budget: inout RawIndexStoreBudget,
                         _ body: (Event) -> Bool) -> RawIndexStoreCompletion {
    withRawStoreBudget(&budget) { native in
      withoutActuallyEscaping(body) { body in
        indexstoredb_raw_visit_units(impl, &native) { body(Event($0.pointee)) }
      }
    }
  }

  /// RECORD_BEGIN, zero or more SYMBOL events, then OCCURRENCE_BEGIN / RELATION
  /// / OCCURRENCE_END groups, then RECORD_END. Neither ignored relations nor
  /// an incomplete record may be mistaken for a complete occurrence.
  public func visitRecord(named name: Data, budget: inout RawIndexStoreBudget,
                          _ body: (Event) -> Bool) -> RawIndexStoreCompletion {
    guard name.count <= budget.maximumFieldBytes, UInt64(name.count) <= budget.remainingStringBytes else { return .workLimitExceeded }
    guard !name.isEmpty else { return .invalidData }
    return withRawStoreBudget(&budget) { native in
      withoutActuallyEscaping(body) { body in
        name.withUnsafeBytes { bytes in
          let field = indexstoredb_raw_string_t(data: bytes.baseAddress?.assumingMemoryBound(to: CChar.self), length: bytes.count)
          return indexstoredb_raw_visit_record(impl, field, &native) { body(Event($0.pointee)) }
        }
      }
    }
  }

}

private func withRawStoreBudget(_ budget: inout RawIndexStoreBudget,
                          _ operation: (inout indexstoredb_raw_budget_t) -> indexstoredb_raw_result_t)
      -> RawIndexStoreCompletion {
    var native = indexstoredb_raw_budget_t(remaining_visits: budget.remainingVisits,
                                          remaining_string_bytes: budget.remainingStringBytes,
                                          maximum_field_bytes: budget.maximumFieldBytes)
    let result = operation(&native)
    budget.remainingVisits = native.remaining_visits
    budget.remainingStringBytes = native.remaining_string_bytes
    return RawIndexStoreCompletion(result)
  }

public extension IndexStoreDB {
  /// Stored associations for a caller-verified canonical file path. Compare
  /// them with raw unit dependencies before asserting complete coverage.
  /// An ordinary (nonverified) DB does not provide this evidence.
  func visitVerifiedFileAssociations(canonicalPath: String, budget: inout RawIndexStoreBudget,
                                      _ body: (RawIndexStore.Event) -> Bool) -> RawIndexStoreCompletion {
    let length = canonicalPath.utf8.count
    guard length <= budget.maximumFieldBytes, UInt64(length) <= budget.remainingStringBytes else { return .workLimitExceeded }
    guard canonicalPath.utf8.first == 47, !canonicalPath.utf8.contains(0) else { return .invalidData }
    budget.remainingStringBytes -= UInt64(length)
    let path = Data(canonicalPath.utf8)
    return withRawStoreBudget(&budget) { native in
      withoutActuallyEscaping(body) { body in
        path.withUnsafeBytes { bytes in
          let field = indexstoredb_raw_string_t(data: bytes.baseAddress?.assumingMemoryBound(to: CChar.self), length: bytes.count)
          return indexstoredb_index_visit_verified_associations(impl, field, &native) { body(RawIndexStore.Event($0.pointee)) }
        }
      }
    }
  }

  /// Match the observed DB associations against a caller's independently
  /// validated raw census. A completed traversal alone is insufficient to
  /// prove that all the expected associations were imported.
  func verifyFileAssociations(canonicalPath: String, expected: Set<RawIndexStore.Association>,
                              budget: inout RawIndexStoreBudget,
                              _ body: (RawIndexStore.Association) -> Bool) -> RawIndexStoreCompletion {
    guard UInt64(expected.count) <= budget.remainingVisits else { return .workLimitExceeded }
    budget.remainingVisits -= UInt64(expected.count)
    for value in expected {
      for field in [value.unitName, value.recordName, value.canonicalPath, value.rawPath,
                    value.module, value.rawModule, value.target, value.workingDirectory, value.mainFile] {
        guard field.count <= budget.maximumFieldBytes,
              UInt64(field.count) <= budget.remainingStringBytes else { return .workLimitExceeded }
        budget.remainingStringBytes -= UInt64(field.count)
      }
    }
    var seen = Set<RawIndexStore.Association>()
    var inconsistent = false
    let result = visitVerifiedFileAssociations(canonicalPath: canonicalPath, budget: &budget) { event in
      guard let association = RawIndexStore.Association(event), expected.contains(association),
            seen.insert(association).inserted else {
        inconsistent = true
        return false
      }
      return body(association)
    }
    if inconsistent || (result == .complete && seen != expected) { return .failed }
    return result
  }

}
