import CryptoKit
import Foundation
import SnipSnapCore

package enum CloudEntityKind: String, Codable, Equatable, Hashable, Sendable {
  case snip
  case list
}

package struct CloudEntityReference: Codable, Equatable, Hashable, Sendable {
  package let kind: CloudEntityKind
  package let domainID: UUID

  package init(kind: CloudEntityKind, domainID: UUID) {
    self.kind = kind
    self.domainID = domainID
  }
}

package struct CloudAcceptedEntity: Equatable, Sendable {
  package let reference: CloudEntityReference
  package let identity: CloudTextStorageIdentity
  package let schemaVersion: Int
  package let acceptedData: Data
  package let presenceData: Data
  package let shadowData: Data
  package let systemFields: Data
  package let dependencyListID: UUID?
  package let isDeferred: Bool
  package let wasMaterializedBeforeDeferral: Bool
  package let hasUnresolvedLegacyAbsence: Bool
  package let graphRepair: CloudFullGraphRepair?
  package let deferredLocalMutation: CloudDeferredLocalMutation?
  package let localRevision: UInt64

  package init(
    reference: CloudEntityReference,
    identity: CloudTextStorageIdentity,
    schemaVersion: Int,
    acceptedData: Data,
    presenceData: Data,
    shadowData: Data,
    systemFields: Data,
    dependencyListID: UUID?,
    isDeferred: Bool,
    wasMaterializedBeforeDeferral: Bool = false,
    hasUnresolvedLegacyAbsence: Bool = false,
    graphRepair: CloudFullGraphRepair? = nil,
    deferredLocalMutation: CloudDeferredLocalMutation? = nil,
    localRevision: UInt64
  ) {
    self.reference = reference
    self.identity = identity
    self.schemaVersion = schemaVersion
    self.acceptedData = acceptedData
    self.presenceData = presenceData
    self.shadowData = shadowData
    self.systemFields = systemFields
    self.dependencyListID = dependencyListID
    self.isDeferred = isDeferred
    self.wasMaterializedBeforeDeferral = wasMaterializedBeforeDeferral
    self.hasUnresolvedLegacyAbsence = hasUnresolvedLegacyAbsence
    self.graphRepair = graphRepair
    self.deferredLocalMutation = deferredLocalMutation
    self.localRevision = localRevision
  }
}

package struct CloudAcceptedEntityInput: Codable, Equatable, Sendable {
  package let reference: CloudEntityReference
  package let identity: CloudTextStorageIdentity
  package let schemaVersion: Int
  package let acceptedData: Data
  package let presenceData: Data
  package let shadowData: Data
  package let systemFields: Data
  package let dependencyListID: UUID?

  package init(
    reference: CloudEntityReference,
    identity: CloudTextStorageIdentity,
    schemaVersion: Int,
    acceptedData: Data,
    presenceData: Data,
    shadowData: Data,
    systemFields: Data,
    dependencyListID: UUID? = nil
  ) {
    self.reference = reference
    self.identity = identity
    self.schemaVersion = schemaVersion
    self.acceptedData = acceptedData
    self.presenceData = presenceData
    self.shadowData = shadowData
    self.systemFields = systemFields
    self.dependencyListID = dependencyListID
  }
}

package struct CloudStoredConflict: Equatable, Sendable {
  package let key: String
  package let reference: CloudEntityReference
  package let format: CloudConflictFormat
  package let payload: Data

  package init(
    key: String,
    reference: CloudEntityReference,
    format: CloudConflictFormat,
    payload: Data
  ) {
    self.key = key
    self.reference = reference
    self.format = format
    self.payload = payload
  }
}

package enum CloudConflictFormat: String, Codable, Equatable, Sendable {
  case snipMergeV1
  case listMergeV1
  case legacyBindingV1
}

package struct CloudConflictInput: Codable, Equatable, Sendable {
  package let key: String
  package let reference: CloudEntityReference
  package let format: CloudConflictFormat
  package let payload: Data
  package let recovery: SnipRecoveryRecord?

  package init(
    key: String,
    reference: CloudEntityReference,
    format: CloudConflictFormat,
    payload: Data,
    recovery: SnipRecoveryRecord? = nil
  ) {
    self.key = key
    self.reference = reference
    self.format = format
    self.payload = payload
    self.recovery = recovery
  }
}

package struct CloudQuarantineInput: Codable, Equatable, Sendable {
  package let key: String
  package let reference: CloudEntityReference
  package let identity: CloudTextStorageIdentity
  package let format: CloudConflictFormat
  package let payload: Data

  package init(
    key: String,
    reference: CloudEntityReference,
    identity: CloudTextStorageIdentity,
    format: CloudConflictFormat = .legacyBindingV1,
    payload: Data
  ) {
    self.key = key
    self.reference = reference
    self.identity = identity
    self.format = format
    self.payload = payload
  }
}

/// The corrupt-shadow recovery row a quarantine row's stored form names.
package enum CloudCorruptShadowMarker: Equatable, Sendable {
  case archive
  case recoveryAttempt
  case resolution
}

package struct CloudStoredQuarantine: Equatable, Sendable {
  package let key: String
  package let reference: CloudEntityReference
  package let identity: CloudTextStorageIdentity
  package let format: CloudConflictFormat
  package let payload: Data

  package static func corruptShadowKey(reference: CloudEntityReference, payload: Data) -> String {
    let digest = SHA256.hash(data: payload).prefix(8)
      .map { String(format: "%02x", $0) }.joined()
    return "corrupt-shadow-\(reference.kind.rawValue)-\(reference.domainID.uuidString.lowercased())-\(digest)"
  }

  /// The archive key this row's own reference and payload name.
  package var corruptShadowArchiveKey: String {
    Self.corruptShadowKey(reference: reference, payload: payload)
  }

  /// Which recovery row this is, when its key and format match its own reference and payload.
  /// It says nothing about whether the payload is a valid record.
  package var corruptShadowMarker: CloudCorruptShadowMarker? {
    guard format == .legacyBindingV1 else { return nil }
    let archiveKey = corruptShadowArchiveKey
    switch key {
    case archiveKey: return .archive
    case Self.recoveryKey(archiveKey): return .recoveryAttempt
    case Self.resolutionKey(archiveKey): return .resolution
    default: return nil
    }
  }

  /// Uses a known format so older readers can still open the store.
  package var corruptShadowResolutionMarker: CloudQuarantineInput {
    CloudQuarantineInput(key: Self.resolutionKey(key), reference: reference,
      identity: identity, format: .legacyBindingV1, payload: payload)
  }

  package var corruptShadowRecoveryMarker: CloudQuarantineInput {
    CloudQuarantineInput(key: Self.recoveryKey(key), reference: reference,
      identity: identity, format: .legacyBindingV1, payload: payload)
  }

  private static func recoveryKey(_ archiveKey: String) -> String { "recovering-\(archiveKey)" }
  private static func resolutionKey(_ archiveKey: String) -> String { "resolved-\(archiveKey)" }
}

package struct CloudCorruptShadowRecoveryCandidate: Sendable {
  package let archive: CloudStoredQuarantine
  /// The archived revision as accepted metadata, or nil when its bytes cannot be read.
  package let accepted: CloudAcceptedEntityInput?

  package init(archive: CloudStoredQuarantine, accepted: CloudAcceptedEntityInput?) {
    self.archive = archive
    self.accepted = accepted
  }
}

package struct CloudDormantBase: Equatable, Sendable {
  package let namespaceKey: String
  package let reference: CloudEntityReference
  package let identity: CloudTextStorageIdentity
  package let payload: Data
}

package struct CloudDormantAcceptedBaseBundle: Codable, Equatable, Sendable {
  package struct Entry: Codable, Hashable, Sendable {
    package let namespaceKey: String
    package let reference: CloudEntityReference
    package let identity: CloudTextStorageIdentity
    package let payload: Data

    package init(
      namespaceKey: String,
      reference: CloudEntityReference,
      identity: CloudTextStorageIdentity,
      payload: Data
    ) {
      self.namespaceKey = namespaceKey
      self.reference = reference
      self.identity = identity
      self.payload = payload
    }
  }

  package let storageVersion: Int
  package let entries: [Entry]

  package init(entries: [Entry]) throws {
    storageVersion = 1
    var domains: Set<String> = []
    var identities: Set<String> = []
    for entry in entries {
      let domain = "\(entry.namespaceKey)|\(entry.reference.kind.rawValue)|\(entry.reference.domainID.uuidString.lowercased())"
      let identity = "\(entry.namespaceKey)|\(entry.identity.key)"
      guard domains.insert(domain).inserted, identities.insert(identity).inserted else {
        throw CloudFullStorageError.duplicateDormantBinding
      }
    }
    self.entries = entries.sorted(by: Self.less)
  }

  /// Bases read from stored rows. Identical rows count once. A record whose rows disagree has no
  /// known base, so all of its rows are left out and turning sync on again merges it without one.
  package init(storedRows entries: [Entry]) throws {
    if let bundle = try? Self(entries: entries) {
      self = bundle
      return
    }
    let rows = Set(entries)
    let domains = Dictionary(grouping: rows, by: Self.domainKey)
    let identities = Dictionary(grouping: rows, by: Self.identityKey)
    try self.init(entries: rows.filter {
      domains[Self.domainKey($0)]?.count == 1 && identities[Self.identityKey($0)]?.count == 1
    })
  }

  package static func decode(_ data: Data) throws -> Self {
    guard !data.isEmpty else { return try Self(entries: []) }
    let value = try JSONDecoder().decode(Self.self, from: data)
    guard value.storageVersion == 1 else { throw CloudFullStorageError.invalidLegacyRecord }
    return try Self(entries: value.entries)
  }

  package func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(self)
  }

  package func merging(_ source: Self) throws -> Self {
    var values = Dictionary(uniqueKeysWithValues: entries.map { (Self.domainKey($0), $0) })
    var identityKeys = Dictionary(uniqueKeysWithValues: entries.map { (Self.identityKey($0), Self.domainKey($0)) })
    for entry in source.entries {
      let domain = Self.domainKey(entry)
      let identity = Self.identityKey(entry)
      if let current = values[domain] {
        guard current.identity == entry.identity else {
          throw CloudFullStorageError.duplicateDormantBinding
        }
        values[domain] = entry
        continue
      }
      guard identityKeys[identity] == nil else {
        throw CloudFullStorageError.duplicateDormantBinding
      }
      values[domain] = entry
      identityKeys[identity] = domain
    }
    return try Self(entries: Array(values.values))
  }

  private static func domainKey(_ entry: Entry) -> String {
    "\(entry.namespaceKey)|\(entry.reference.kind.rawValue)|\(entry.reference.domainID.uuidString.lowercased())"
  }

  private static func identityKey(_ entry: Entry) -> String {
    "\(entry.namespaceKey)|\(entry.identity.key)"
  }

  private static func less(_ lhs: Entry, _ rhs: Entry) -> Bool {
    (
      lhs.namespaceKey,
      lhs.reference.kind.rawValue,
      lhs.reference.domainID.uuidString.lowercased(),
      lhs.identity.key
    ) < (
      rhs.namespaceKey,
      rhs.reference.kind.rawValue,
      rhs.reference.domainID.uuidString.lowercased(),
      rhs.identity.key
    )
  }
}

/// A merge prepared for an inactive candidate. It is applied once before activation.
package struct CloudFullReenableApplyPlan: Sendable {
  package let namespaceKey: String
  package let transfer: SnipLibraryTransferPlan
  package let conflicts: [CloudConflictInput]
  package let recoveryInputs: [CloudFullRecoveryInput]

  package init(
    namespaceKey: String,
    transfer: SnipLibraryTransferPlan,
    conflicts: [CloudConflictInput],
    recoveryInputs: [CloudFullRecoveryInput]
  ) {
    self.namespaceKey = namespaceKey
    self.transfer = transfer
    self.conflicts = conflicts
    self.recoveryInputs = recoveryInputs
  }
}

package struct CloudFullStorageSnapshot: Equatable, Sendable {
  package let readyEntities: [CloudAcceptedEntity]
  package let deferredEntities: [CloudAcceptedEntity]
  package let pendingDeletes: [CloudPendingDelete]
  package let conflicts: [CloudStoredConflict]
  package let enrolledEntities: Set<CloudEntityReference>
  package let quarantines: [CloudStoredQuarantine]
  package let namespaceState: CloudFullNamespaceState
}

package struct CloudPendingDelete: Codable, Equatable, Hashable, Sendable {
  package let storageVersion: Int
  package let reference: CloudEntityReference
  package let identity: CloudTextStorageIdentity

  package init(reference: CloudEntityReference, identity: CloudTextStorageIdentity) {
    storageVersion = 1
    self.reference = reference
    self.identity = identity
  }
}

package struct CloudFullEnrollmentState: Codable, Equatable, Sendable {
  package let storageVersion: Int
  package let namespaceState: CloudFullNamespaceState
  package let references: Set<CloudEntityReference>

  package init(
    namespaceState: CloudFullNamespaceState,
    references: Set<CloudEntityReference>
  ) {
    storageVersion = 1
    self.namespaceState = namespaceState
    self.references = references
  }
}

package enum CloudFullStorageError: Error, Equatable, Sendable {
  case invalidConflictReplay
  case invalidEnrollment
  case invalidLegacyRecord
  case missingListDependency
  case staleAcceptedEntity
  case invalidBatchReplay
  case engineStateMismatch
  case invalidLocalMutation
  case staleLocalEntity
  case duplicateDormantBinding
  case namespaceStateMismatch
}

package struct CloudLocalSnipMutation: Codable, Equatable, Sendable {
  package let snipID: UUID
  package let requestID: UUID
  package let createdAt: Date
  package let updatedAt: Date
  package let content: String
  package let origin: SnipOrigin
  package let source: SnipSource?
  package let listID: UUID
  package let isDone: Bool
  package let doneAt: Date?
  package let pinnedAt: Date?
  package let orderKey: SnipOrderKey

  package init(
    snipID: UUID,
    requestID: UUID,
    createdAt: Date,
    updatedAt: Date,
    content: String,
    origin: SnipOrigin,
    source: SnipSource?,
    listID: UUID,
    isDone: Bool,
    doneAt: Date? = nil,
    pinnedAt: Date? = nil,
    orderKey: SnipOrderKey
  ) {
    self.snipID = snipID
    self.requestID = requestID
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.content = content
    self.origin = origin
    self.source = source
    self.listID = listID
    self.isDone = pinnedAt == nil && isDone
    self.doneAt = self.isDone ? doneAt : nil
    self.pinnedAt = pinnedAt
    self.orderKey = orderKey
  }

  package init(_ snip: Snip) {
    snipID = snip.id
    requestID = snip.requestID
    createdAt = snip.createdAt
    updatedAt = snip.updatedAt
    content = snip.content
    origin = snip.origin
    source = snip.source
    listID = snip.listID
    isDone = snip.isDone
    doneAt = snip.doneAt
    pinnedAt = snip.pinnedAt
    orderKey = snip.manualSortKey
  }

  package func replacingListID(_ replacement: UUID) -> CloudLocalSnipMutation {
    CloudLocalSnipMutation(
      snipID: snipID,
      requestID: requestID,
      createdAt: createdAt,
      updatedAt: updatedAt,
      content: content,
      origin: origin,
      source: source,
      listID: replacement,
      isDone: isDone,
      doneAt: doneAt,
      pinnedAt: pinnedAt,
      orderKey: orderKey
    )
  }
}

package enum CloudAcceptedAction: String, Codable, Equatable, Sendable {
  case upsert
  case remove
  case quarantine
}

package struct CloudFullBatchItem: Codable, Equatable, Sendable {
  package let accepted: CloudAcceptedEntityInput
  package let acceptedAction: CloudAcceptedAction
  package let expectedLocalRevision: UInt64?
  package let expectedSystemFields: Data?
  package let localPrecondition: CloudLocalPrecondition
  package let localMutation: CloudFullLocalMutation
  package let conflict: CloudConflictInput?
  package let quarantine: CloudQuarantineInput?

  package init(
    accepted: CloudAcceptedEntityInput,
    acceptedAction: CloudAcceptedAction = .upsert,
    expectedLocalRevision: UInt64?,
    expectedSystemFields: Data?,
    localPrecondition: CloudLocalPrecondition = .none,
    localMutation: CloudFullLocalMutation,
    conflict: CloudConflictInput?,
    quarantine: CloudQuarantineInput?
  ) {
    self.accepted = accepted
    self.acceptedAction = acceptedAction
    self.expectedLocalRevision = expectedLocalRevision
    self.expectedSystemFields = expectedSystemFields
    self.localPrecondition = localPrecondition
    self.localMutation = localMutation
    self.conflict = conflict
    self.quarantine = quarantine
  }
}

package enum CloudFullOutboundAction: String, Codable, Equatable, Sendable {
  case save
  case delete
}

/// The exact wire operation that produced one sent-batch result.
package struct CloudFullOutboundBinding: Codable, Equatable, Sendable {
  package let identity: CloudTextStorageIdentity
  package let action: CloudFullOutboundAction
  package let operationData: Data

  package init(
    identity: CloudTextStorageIdentity,
    action: CloudFullOutboundAction,
    operationData: Data
  ) {
    self.identity = identity
    self.action = action
    self.operationData = operationData
  }
}

package enum CloudFullRecoveryKind: String, Codable, Equatable, Sendable {
  case malformedSentBatch
  case retryableFetch
  case terminalFetch
  case retryableSend
  case terminalSend
  case destructiveReset
  case modeRecoveredSnip
  case modeRecoveredList
  case modeDeletedListPlacement
  case deletedListPlacement
}

package struct CloudRecoveryReviewInput: Codable, Equatable, Sendable {
  package let conflictKey: String
  package let recovery: SnipRecoveryRecord

  package init(conflictKey: String, recovery: SnipRecoveryRecord) {
    self.conflictKey = conflictKey
    self.recovery = recovery
  }
}

package struct CloudFullRecoveryInput: Codable, Equatable, Sendable {
  package let storageVersion: Int
  package let namespaceKey: String
  package let batchID: UUID
  package let kind: CloudFullRecoveryKind
  package let outboundData: Data
  package let resultData: Data

  package init(
    namespaceKey: String,
    batchID: UUID,
    kind: CloudFullRecoveryKind,
    outboundData: Data,
    resultData: Data
  ) {
    storageVersion = 1
    self.namespaceKey = namespaceKey
    self.batchID = batchID
    self.kind = kind
    self.outboundData = outboundData
    self.resultData = resultData
  }
}

/// Resolves old fetch evidence in the same commit as the record that made it safe.
package struct CloudFullRecoveryChange: Codable, Equatable, Sendable {
  package let expected: CloudFullRecoveryInput
  package let replacement: CloudFullRecoveryInput?

  package init(expected: CloudFullRecoveryInput, replacement: CloudFullRecoveryInput?) {
    self.expected = expected
    self.replacement = replacement
  }
}

package struct CloudFullBatchCommit: Codable, Equatable, Sendable {
  package let storageVersion: Int
  package let hasPlannedDeferredReleases: Bool
  package let namespaceKey: String
  package let batchID: UUID
  package let expectedEngineState: Data?
  package let nextEngineState: Data?
  package let nextEnrollment: Set<CloudEntityReference>?
  package let expectedNamespaceRevision: UInt64?
  package let nextNamespaceState: CloudFullNamespaceState?
  package let rawBatchData: Data?
  package let outboundBindings: [CloudFullOutboundBinding]
  package let recoveryInputs: [CloudFullRecoveryInput]
  package let recoveryChanges: [CloudFullRecoveryChange]
  package let recoveryReviews: [CloudRecoveryReviewInput]
  package let graphRepairs: [CloudFullGraphRepair]
  package let settledDeleteIdentities: [CloudTextStorageIdentity]
  /// Queued deletions Undo withdrew. Earlier versions ignore this and keep the deletion. It is
  /// nil in their plans, which don't expect a snip to be here while its deletion is queued.
  package let withdrawnDeleteIdentities: [CloudTextStorageIdentity]?
  package let attachmentTransitions: [CloudAttachmentTransition]
  package let items: [CloudFullBatchItem]

  private enum CodingKeys: String, CodingKey {
    case storageVersion, hasPlannedDeferredReleases, namespaceKey, batchID, expectedEngineState, nextEngineState
    case nextEnrollment, expectedNamespaceRevision, nextNamespaceState, rawBatchData
    case outboundBindings, recoveryInputs, recoveryReviews, graphRepairs, settledDeleteIdentities
    case recoveryChanges, attachmentTransitions, items, withdrawnDeleteIdentities
  }

  package init(
    namespaceKey: String,
    batchID: UUID,
    expectedEngineState: Data?,
    nextEngineState: Data?,
    nextEnrollment: Set<CloudEntityReference>? = nil,
    expectedNamespaceRevision: UInt64? = nil,
    nextNamespaceState: CloudFullNamespaceState? = nil,
    rawBatchData: Data? = nil,
    outboundBindings: [CloudFullOutboundBinding] = [],
    recoveryInputs: [CloudFullRecoveryInput] = [],
    recoveryChanges: [CloudFullRecoveryChange] = [],
    recoveryReviews: [CloudRecoveryReviewInput] = [],
    graphRepairs: [CloudFullGraphRepair] = [],
    settledDeleteIdentities: [CloudTextStorageIdentity] = [],
    withdrawnDeleteIdentities: [CloudTextStorageIdentity]? = nil,
    attachmentTransitions: [CloudAttachmentTransition] = [],
    items: [CloudFullBatchItem]
  ) {
    storageVersion = 1
    hasPlannedDeferredReleases = true
    self.namespaceKey = namespaceKey
    self.batchID = batchID
    self.expectedEngineState = expectedEngineState
    self.nextEngineState = nextEngineState
    self.nextEnrollment = nextEnrollment
    self.expectedNamespaceRevision = expectedNamespaceRevision
    self.nextNamespaceState = nextNamespaceState
    self.rawBatchData = rawBatchData
    self.outboundBindings = outboundBindings
    self.recoveryInputs = recoveryInputs
    self.recoveryChanges = recoveryChanges
    self.recoveryReviews = recoveryReviews
    self.graphRepairs = graphRepairs
    self.settledDeleteIdentities = settledDeleteIdentities
    self.withdrawnDeleteIdentities = withdrawnDeleteIdentities
    self.attachmentTransitions = attachmentTransitions
    self.items = items
  }

  package init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    storageVersion = try container.decode(Int.self, forKey: .storageVersion)
    hasPlannedDeferredReleases = try container.decode(Bool.self, forKey: .hasPlannedDeferredReleases)
    namespaceKey = try container.decode(String.self, forKey: .namespaceKey)
    batchID = try container.decode(UUID.self, forKey: .batchID)
    expectedEngineState = try container.decodeIfPresent(Data.self, forKey: .expectedEngineState)
    nextEngineState = try container.decodeIfPresent(Data.self, forKey: .nextEngineState)
    nextEnrollment = try container.decodeIfPresent(
      [CloudEntityReference].self,
      forKey: .nextEnrollment
    ).map(Set.init)
    expectedNamespaceRevision = try container.decodeIfPresent(
      UInt64.self,
      forKey: .expectedNamespaceRevision
    )
    nextNamespaceState = try container.decodeIfPresent(
      CloudFullNamespaceState.self,
      forKey: .nextNamespaceState
    )
    rawBatchData = try container.decodeIfPresent(Data.self, forKey: .rawBatchData)
    outboundBindings = try container.decode([CloudFullOutboundBinding].self, forKey: .outboundBindings)
    recoveryInputs = try container.decode([CloudFullRecoveryInput].self, forKey: .recoveryInputs)
    recoveryChanges = try container.decodeIfPresent(
      [CloudFullRecoveryChange].self, forKey: .recoveryChanges
    ) ?? []
    recoveryReviews = try container.decode([CloudRecoveryReviewInput].self, forKey: .recoveryReviews)
    graphRepairs = try container.decodeIfPresent(
      [CloudFullGraphRepair].self,
      forKey: .graphRepairs
    ) ?? []
    settledDeleteIdentities = try container.decode(
      [CloudTextStorageIdentity].self, forKey: .settledDeleteIdentities)
    withdrawnDeleteIdentities = try container.decodeIfPresent(
      [CloudTextStorageIdentity].self, forKey: .withdrawnDeleteIdentities)
    attachmentTransitions = try container.decode(
      [CloudAttachmentTransition].self, forKey: .attachmentTransitions)
    items = try container.decode([CloudFullBatchItem].self, forKey: .items)
  }

  package func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(storageVersion, forKey: .storageVersion)
    if hasPlannedDeferredReleases {
      try container.encode(true, forKey: .hasPlannedDeferredReleases)
    }
    try container.encode(namespaceKey, forKey: .namespaceKey)
    try container.encode(batchID, forKey: .batchID)
    try container.encodeIfPresent(expectedEngineState, forKey: .expectedEngineState)
    try container.encodeIfPresent(nextEngineState, forKey: .nextEngineState)
    try container.encodeIfPresent(
      nextEnrollment?.sorted {
        ($0.kind.rawValue, $0.domainID.uuidString)
          < ($1.kind.rawValue, $1.domainID.uuidString)
      },
      forKey: .nextEnrollment
    )
    try container.encodeIfPresent(expectedNamespaceRevision, forKey: .expectedNamespaceRevision)
    try container.encodeIfPresent(nextNamespaceState, forKey: .nextNamespaceState)
    try container.encodeIfPresent(rawBatchData, forKey: .rawBatchData)
    try container.encode(outboundBindings, forKey: .outboundBindings)
    try container.encode(recoveryInputs, forKey: .recoveryInputs)
    if !recoveryChanges.isEmpty {
      try container.encode(recoveryChanges, forKey: .recoveryChanges)
    }
    try container.encode(recoveryReviews, forKey: .recoveryReviews)
    if !graphRepairs.isEmpty {
      try container.encode(graphRepairs, forKey: .graphRepairs)
    }
    try container.encode(settledDeleteIdentities, forKey: .settledDeleteIdentities)
    try container.encodeIfPresent(withdrawnDeleteIdentities, forKey: .withdrawnDeleteIdentities)
    try container.encode(attachmentTransitions, forKey: .attachmentTransitions)
    try container.encode(items, forKey: .items)
  }
}

package enum CloudFullBatchCommitResult: Equatable, Sendable {
  case applied
  case replayed
}

package enum CloudWirePayloadFormat: String, Codable, Equatable, Sendable {
  case fullRecordV1
}

package struct CloudWirePayloadEnvelope: Codable, Equatable, Sendable {
  private static let expectedMarker = "snipsnap-cloud-wire"

  package let format: CloudWirePayloadFormat
  package let payload: Data
  private let marker: String
  private let storageVersion: Int

  package init(format: CloudWirePayloadFormat, payload: Data) {
    self.format = format
    self.payload = payload
    marker = Self.expectedMarker
    storageVersion = 1
  }

  package static func decode(_ data: Data) -> CloudWirePayloadEnvelope? {
    guard let value = try? JSONDecoder().decode(Self.self, from: data),
      value.marker == expectedMarker,
      value.storageVersion == 1
    else { return nil }
    return value
  }

  package func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(self)
  }

}
