import Foundation
import SnipSnapCore

package struct CloudAttachmentMetadataValue: Codable, Equatable, Sendable {
  package let attachmentID: UUID
  package let snipID: UUID
  package let position: Int
  package let fileName: String
  package let contentType: String?
  package let byteCount: Int64
  package let sha256: Data
  package let payloadIdentity: CloudTextStorageIdentity

  package init(
    attachmentID: UUID,
    snipID: UUID,
    position: Int,
    fileName: String,
    contentType: String?,
    byteCount: Int64,
    sha256: Data,
    payloadIdentity: CloudTextStorageIdentity
  ) {
    self.attachmentID = attachmentID
    self.snipID = snipID
    self.position = position
    self.fileName = fileName
    self.contentType = contentType
    self.byteCount = byteCount
    self.sha256 = sha256
    self.payloadIdentity = payloadIdentity
  }
}

package enum CloudAttachmentMetadataRebase: Sendable {
  case fetched(base: CloudAttachmentMetadataValue?)
  case conflict(
    base: CloudAttachmentMetadataValue,
    prior: CloudAttachmentMetadataValue?,
    sent: CloudAttachmentMetadataValue,
    server: CloudAttachmentMetadataValue
  )

  // Order selection can read a prior shadow before applying any incoming records.
  package typealias Resolve = @Sendable (
    _ identity: CloudTextStorageIdentity, _ priorShadow: Data?, _ incomingShadow: Data?
  ) -> CloudAttachmentMetadataRebase?
}

package struct CloudAttachmentPublication: Equatable, Sendable {
  package let metadata: CloudAttachmentMetadataValue
  package let metadataIdentity: CloudTextStorageIdentity
  package let isLocallyPresent: Bool
  package let localSourceURL: URL?
  package let sourceURL: URL?
  package let payloadAccepted: Bool
  package let payloadShadowData: Data?
  package let metadataAccepted: Bool
  package let metadataShadowData: Data?
  /// Undo restored this file, and iCloud hasn't accepted its new upload.
  package let uploadsAgain: Bool
  package let priorPayloadIdentity: CloudTextStorageIdentity?
  package let priorPayloadShadowData: Data?
  package let lastFailure: CloudAttachmentFailure?
  package let revision: UInt64

  package init(
    metadata: CloudAttachmentMetadataValue,
    metadataIdentity: CloudTextStorageIdentity,
    isLocallyPresent: Bool = true,
    localSourceURL: URL? = nil,
    sourceURL: URL?,
    payloadAccepted: Bool,
    payloadShadowData: Data?,
    metadataAccepted: Bool,
    metadataShadowData: Data?,
    uploadsAgain: Bool = false,
    priorPayloadIdentity: CloudTextStorageIdentity? = nil,
    priorPayloadShadowData: Data? = nil,
    lastFailure: CloudAttachmentFailure? = nil,
    revision: UInt64
  ) {
    self.metadata = metadata
    self.metadataIdentity = metadataIdentity
    self.isLocallyPresent = isLocallyPresent
    self.localSourceURL = localSourceURL
    self.sourceURL = sourceURL
    self.payloadAccepted = payloadAccepted
    self.payloadShadowData = payloadShadowData
    self.metadataAccepted = metadataAccepted
    self.metadataShadowData = metadataShadowData
    self.uploadsAgain = uploadsAgain
    self.priorPayloadIdentity = priorPayloadIdentity
    self.priorPayloadShadowData = priorPayloadShadowData
    self.lastFailure = lastFailure
    self.revision = revision
  }
}

package enum CloudAttachmentTransferState: Equatable, Sendable {
  case waitingForUpload
  case waitingForMetadata
  case available
  case waitingForDeletion
  case failed(CloudAttachmentFailure)
}

package enum CloudAttachmentFailure: String, Codable, Equatable, Sendable {
  case retryable
  case quotaExceeded
  case updateRequired
  case accessDenied
  case rejected
  case attachmentMissing
  case invalidRecord
  case zoneMissing
  case localStorage

  package var retriesAutomatically: Bool { self == .retryable }

  package var retriesManually: Bool {
    self != .updateRequired && self != .accessDenied
  }

  /// Only Try Again clears this failure.
  package var clearsOnManualRetryOnly: Bool { retriesManually && !retriesAutomatically }
}

package extension CloudAttachmentPublication {
  var transferState: CloudAttachmentTransferState {
    if let lastFailure { return .failed(lastFailure) }
    if !isLocallyPresent { return .waitingForDeletion }
    if localSourceURL == nil, payloadAccepted { return .available }
    if !payloadAccepted { return .waitingForUpload }
    if !metadataAccepted { return .waitingForMetadata }
    return .available
  }
}

package struct CloudAttachmentCleanup: Equatable, Sendable {
  package let identity: CloudTextStorageIdentity
  package let shadowData: Data?
  package let blockedByAttachmentID: UUID?
  package let lastFailure: CloudAttachmentFailure?
  package let revision: UInt64
}

package struct CloudAttachmentCacheEntry: Equatable, Sendable {
  package let attachmentID: UUID
  package let payloadIdentity: CloudTextStorageIdentity
  package let fileURL: URL
  package let byteCount: Int64
  package let lastAccessedAt: Date
}

/// The transport's claim about a file it placed in the attachment staging directory.
/// Cache installation treats every field as untrusted until it matches the requested
/// payload and the staged file's actual bytes.
package struct CloudAttachmentCacheDownload: Equatable, Sendable {
  package let payloadIdentity: CloudTextStorageIdentity
  package let field: String
  package let fileURL: URL
  package let byteCount: Int64
  package let sha256: Data

  package init(
    payloadIdentity: CloudTextStorageIdentity,
    field: String,
    fileURL: URL,
    byteCount: Int64,
    sha256: Data
  ) {
    self.payloadIdentity = payloadIdentity
    self.field = field
    self.fileURL = fileURL
    self.byteCount = byteCount
    self.sha256 = sha256
  }
}

package struct CloudAttachmentStorageSnapshot: Equatable, Sendable {
  package let publications: [CloudAttachmentPublication]
  package let cleanups: [CloudAttachmentCleanup]
  package let cacheEntries: [CloudAttachmentCacheEntry]
}

package enum CloudAttachmentStorageError: Error, Equatable, Sendable {
  case invalidPath
  case invalidRelativePath
  case pathOutsideRoot
  case symbolicLinkRoot
  case symbolicLinkDescendant
  case invalidMetadata
  case staleTransition
  case missingPublication
  case hashMismatch
  case sizeMismatch
  case missingPayload
}

extension CloudAttachmentStorageError: AppDiagnosticErrorCodeProviding {
  package var appDiagnosticCode: String {
    switch self {
    case .invalidPath: "storage.invalidPath"
    case .invalidRelativePath: "storage.invalidRelativePath"
    case .pathOutsideRoot: "storage.pathOutsideRoot"
    case .symbolicLinkRoot: "storage.symbolicLinkRoot"
    case .symbolicLinkDescendant: "storage.symbolicLinkDescendant"
    case .invalidMetadata: "storage.invalidMetadata"
    case .staleTransition: "storage.staleTransition"
    case .missingPublication: "storage.missingPublication"
    case .hashMismatch: "storage.hashMismatch"
    case .sizeMismatch: "storage.sizeMismatch"
    case .missingPayload: "storage.missingPayload"
    }
  }
}

package enum CloudAttachmentTransition: Codable, Equatable, Sendable {
  case remoteMetadataAccepted(
    metadata: CloudAttachmentMetadataValue,
    metadataIdentity: CloudTextStorageIdentity,
    shadowData: Data,
    systemFields: Data
  )
  case payloadAccepted(
    attachmentID: UUID,
    expectedRevision: UInt64,
    shadowData: Data,
    systemFields: Data
  )
  case metadataAccepted(
    attachmentID: UUID,
    expectedRevision: UInt64,
    shadowData: Data,
    systemFields: Data
  )
  /// `uploadsAgain` is set for a file Undo kept after iCloud deleted its metadata: it uploads as
  /// new. Earlier versions ignore it and keep the file with the shadow given here.
  case metadataConflict(
    attachmentID: UUID,
    expectedRevision: UInt64,
    shadowData: Data,
    systemFields: Data,
    uploadsAgain: Bool? = nil
  )
  case payloadCollision(
    attachmentID: UUID,
    expectedRevision: UInt64,
    replacementIdentity: CloudTextStorageIdentity
  )
  case metadataUnknown(
    attachmentID: UUID,
    expectedRevision: UInt64,
    replacementAttachmentID: UUID,
    replacementMetadataIdentity: CloudTextStorageIdentity
  )
  case operationFailed(
    attachmentID: UUID,
    expectedRevision: UInt64,
    failure: CloudAttachmentFailure
  )
  case metadataDeleteAccepted(attachmentID: UUID, expectedRevision: UInt64)
  case metadataDeleteConflict(
    attachmentID: UUID,
    expectedRevision: UInt64,
    shadowData: Data,
    systemFields: Data,
    payloadIdentity: CloudTextStorageIdentity
  )
  /// `expectedRevision` is set when a failed save, not a fetch, revealed the deletion. The
  /// deletion then applies only while the publication and its file are unchanged.
  case remoteMetadataDeleted(metadataIdentity: CloudTextStorageIdentity, expectedRevision: UInt64? = nil)
  case cleanupAccepted(identity: CloudTextStorageIdentity, expectedRevision: UInt64)
  case cleanupConflict(
    identity: CloudTextStorageIdentity, expectedRevision: UInt64, shadowData: Data
  )
  case cleanupFailed(
    identity: CloudTextStorageIdentity,
    expectedRevision: UInt64,
    failure: CloudAttachmentFailure
  )
}
