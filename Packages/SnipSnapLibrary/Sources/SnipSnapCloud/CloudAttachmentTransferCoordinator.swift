import Foundation
import SnipSnapCore
import SnipSnapPersistence

public enum SnipSnapCloudAttachmentLimits {
  public static let maximumFileBytes: Int64 = 25 * 1_048_576
  public static let maximumAttachmentBytesPerSnip: Int64 = 100 * 1_048_576
}

package struct CloudAttachmentCompatibilityPolicy: Equatable, Sendable {
  package let maximumFileBytes: Int64?
  package let maximumAttachmentBytesPerSnip: Int64?
  package let supportedContentTypes: Set<String>?

  package init(
    maximumFileBytes: Int64? = nil,
    maximumAttachmentBytesPerSnip: Int64? = nil,
    supportedContentTypes: Set<String>? = nil
  ) {
    precondition(maximumFileBytes.map { $0 >= 0 } ?? true)
    precondition(maximumAttachmentBytesPerSnip.map { $0 >= 0 } ?? true)
    self.maximumFileBytes = maximumFileBytes
    self.maximumAttachmentBytesPerSnip = maximumAttachmentBytesPerSnip
    self.supportedContentTypes = supportedContentTypes
  }

  package static let openSourceDefault = CloudAttachmentCompatibilityPolicy(
    maximumFileBytes: SnipSnapCloudAttachmentLimits.maximumFileBytes,
    maximumAttachmentBytesPerSnip:
      SnipSnapCloudAttachmentLimits.maximumAttachmentBytesPerSnip
  )
}

package enum CloudAttachmentUnsupportedReason: Equatable, Sendable {
  case fileTooLarge(maximumBytes: Int64)
  case snipTotalTooLarge(maximumBytes: Int64)
  case contentType(String?)
  case missingLocalFile
}

package struct CloudUnsupportedAttachment: Equatable, Sendable {
  package let attachmentID: UUID
  package let fileName: String
  package let reason: CloudAttachmentUnsupportedReason
}

package enum CloudAttachmentSetupError: Error, Equatable, Sendable {
  case unsupportedFiles([CloudUnsupportedAttachment])
}

extension CloudAttachmentSetupError: LocalizedError {
  package var errorDescription: String? {
    switch self {
    case .unsupportedFiles(let files):
      let details = files.map { file in
        String(
          localized: "attachment.error.detail",
          defaultValue: "\(file.fileName): \(file.reason.errorDescription)",
          bundle: .main,
          comment: "A file name followed by the reason that attachment cannot sync."
        )
      }.joined(separator: "; ")
      return String(localized: "These attachments can’t sync: \(details)", bundle: .main)
    }
  }
}

private extension CloudAttachmentUnsupportedReason {
  var errorDescription: String {
    switch self {
    case .fileTooLarge(let maximumBytes):
      String(localized: "over Snip Snap’s \(formatSnipSnapByteLimit(maximumBytes)) per-file limit", bundle: .main)
    case .snipTotalTooLarge(let maximumBytes):
      String(localized: "part of a snip with more than \(formatSnipSnapByteLimit(maximumBytes)) of attachments", bundle: .main)
    case .contentType(let value):
      String(localized: "file type \(value ?? String(localized: "unknown", bundle: .main)) isn’t supported", bundle: .main)
    case .missingLocalFile:
      String(localized: "file is missing or has changed", bundle: .main)
    }
  }
}

private func formatSnipSnapByteLimit(_ byteCount: Int64) -> String {
  let mib: Int64 = 1_048_576
  if byteCount.isMultiple(of: mib) {
    return String(localized: "\(byteCount / mib) MiB", bundle: .main)
  }
  return String(localized: "\(byteCount) bytes", bundle: .main)
}

package protocol CloudAttachmentTransferring: Sendable {
  func prepare(attachmentID: UUID, for use: SyncedAttachmentUse) async throws -> URL
  func clearDownloads() async throws
  func transferStates() async throws -> [UUID: CloudAttachmentTransferState]
}

package actor CloudAttachmentTransferCoordinator: CloudAttachmentTransferring {
  package static let standardMaximumCacheBytes: Int64 = 512 * 1_024 * 1_024

  private let library: SwiftDataSnipLibrary
  private let namespaceKey: CloudSyncNamespaceKey
  private let payloadZone: CloudZoneID
  private let transport: any CloudRecordTransport
  private let maximumCacheBytes: Int64
  private let now: @Sendable () -> Date
  private var didSweepCache = false

  package init(
    library: SwiftDataSnipLibrary,
    namespace: CloudSyncNamespace,
    payloadZone: CloudZoneID,
    transport: any CloudRecordTransport,
    maximumCacheBytes: Int64,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    precondition(maximumCacheBytes >= 0)
    precondition(namespace.zones.contains(payloadZone))
    self.library = library
    namespaceKey = namespace.namespaceKey
    self.payloadZone = payloadZone
    self.transport = transport
    self.maximumCacheBytes = maximumCacheBytes
    self.now = now
  }

  package func downloadedURL(attachmentID: UUID) async throws -> URL? {
    if !didSweepCache {
      didSweepCache = true
      do {
        try await library.sweepCloudAttachmentCache(
          namespaceKey: namespaceKey,
          maximumBytes: maximumCacheBytes
        )
      } catch {
        didSweepCache = false
        // Damage stops the sweep, which deletes files, but files can still be opened.
        guard [.invalidStore, .storeUnavailable].contains(error as? SnipLibraryError) else { throw error }
      }
    }
    return try await library.touchCloudAttachmentCache(
      namespaceKey: namespaceKey,
      attachmentID: attachmentID,
      now: now()
    )
  }

  package func download(attachmentID: UUID) async throws -> URL {
    if let cached = try await downloadedURL(attachmentID: attachmentID) { return cached }
    let snapshot = try await library.cloudAttachmentStorageSnapshot(namespaceKey: namespaceKey)
    guard let publication = snapshot.publications.first(where: {
      $0.metadata.attachmentID == attachmentID && $0.isLocallyPresent
    }) else { throw CloudAttachmentStorageError.missingPublication }
    if let local = publication.localSourceURL {
      do {
        let values = try local.resourceValues(
          forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        )
        guard values.isRegularFile == true, values.isSymbolicLink != true,
          Int64(values.fileSize ?? -1) == publication.metadata.byteCount
        else { throw CloudAttachmentStorageError.sizeMismatch }
        guard try AttachmentFileIO.digest(at: local) == publication.metadata.sha256 else {
          throw CloudAttachmentStorageError.hashMismatch
        }
        return local
      } catch {
        guard publication.payloadAccepted else { throw error }
      }
    }
    guard publication.payloadAccepted else {
      throw CloudAttachmentStorageError.missingPublication
    }
    guard publication.metadata.payloadIdentity.zoneName == payloadZone.name,
      publication.metadata.payloadIdentity.ownerName == payloadZone.ownerName
    else { throw CloudAttachmentStorageError.invalidMetadata }
    let stagingRoot = try await library.cloudAttachmentStagingRoot(namespaceKey: namespaceKey)
    if let copy = Self.copyFromAnotherSnip(publication.metadata, in: snapshot, stagingRoot: stagingRoot) {
      return try await library.installCloudAttachmentDownload(
        namespaceKey: namespaceKey, attachmentID: attachmentID,
        expectedPayloadIdentity: copy.payloadIdentity, expectedField: copy.field, download: copy,
        maximumBytes: maximumCacheBytes, now: now())
    }
    let destination = try CloudAssetDestination(validating: stagingRoot)
    let recordID = CloudAttachmentRecordCodec.recordID(publication.metadata.payloadIdentity)
    CloudSyncDiagnostics.attachmentStarted(.remoteFetch)
    let receipt: CloudAssetReceipt
    do {
      guard let fetched = try await transport.fetchAsset(
        recordID,
        field: CloudAttachmentRecordCodec.assetField,
        destination: destination
      ) else {
        CloudSyncDiagnostics.attachmentMissing(.remoteFetch)
        throw CloudAttachmentStorageError.missingPayload
      }
      receipt = fetched
      CloudSyncDiagnostics.attachmentSucceeded(.remoteFetch, byteCount: receipt.byteCount)
    } catch {
      if (error as? CloudAttachmentStorageError) != .missingPayload {
        CloudSyncDiagnostics.attachmentFailed(.remoteFetch, error: error)
      }
      throw error
    }
    CloudSyncDiagnostics.attachmentStarted(.cacheInstall)
    do {
      let installedURL = try await library.installCloudAttachmentDownload(
        namespaceKey: namespaceKey,
        attachmentID: attachmentID,
        expectedPayloadIdentity: publication.metadata.payloadIdentity,
        expectedField: CloudAttachmentRecordCodec.assetField,
        download: CloudAttachmentCacheDownload(
          payloadIdentity: CloudTextStorageIdentity(
            zoneName: receipt.recordID.zone.name,
            ownerName: receipt.recordID.zone.ownerName,
            recordName: receipt.recordID.name
          ),
          field: receipt.field,
          fileURL: receipt.fileURL,
          byteCount: receipt.byteCount,
          sha256: receipt.sha256
        ),
        maximumBytes: maximumCacheBytes,
        now: now()
      )
      CloudSyncDiagnostics.attachmentSucceeded(.cacheInstall, byteCount: receipt.byteCount)
      return installedURL
    } catch {
      CloudSyncDiagnostics.attachmentFailed(.cacheInstall, error: error)
      throw error
    }
  }

  /// Another snip here can have the same bytes, so this one opens without a download.
  private static func copyFromAnotherSnip(
    _ file: CloudAttachmentMetadataValue, in snapshot: CloudAttachmentStorageSnapshot, stagingRoot: URL
  ) -> CloudAttachmentCacheDownload? {
    let same = snapshot.publications.filter { $0.metadata.sha256 == file.sha256 }
    let uploads = Set(same.map(\.metadata.payloadIdentity))
    let urls = same.compactMap(\.localSourceURL)
      + snapshot.cacheEntries.filter { uploads.contains($0.payloadIdentity) }.map(\.fileURL)
    for url in urls {
      let staged = stagingRoot.appendingPathComponent(UUID().uuidString.lowercased())
      guard let copied = try? AttachmentFileIO.copyRegularFile(
        from: url, to: staged, expectedByteCount: file.byteCount)
      else { continue }
      guard copied.digest == file.sha256 else {
        try? FileManager.default.removeItem(at: staged)
        continue
      }
      return CloudAttachmentCacheDownload(
        payloadIdentity: file.payloadIdentity, field: CloudAttachmentRecordCodec.assetField,
        fileURL: staged, byteCount: copied.byteCount, sha256: copied.digest)
    }
    return nil
  }

  /// All attachment actions use one verified local file, whether it was saved here or downloaded.
  package func prepare(attachmentID: UUID, for use: SyncedAttachmentUse) async throws -> URL {
    _ = use
    return try await download(attachmentID: attachmentID)
  }

  /// Promotes every attachment into durable local storage, downloading cache misses first.
  package func preserveAllAttachmentsForLocalCopy() async throws {
    let snapshot = try await library.checkedSnapshot(sortedBy: .manual)
    for attachment in snapshot.snips.flatMap(\.attachments) {
      // Metadata carried from a retired generation cannot trigger an old-zone download.
      if attachment.relativePath.hasPrefix("CloudDownloads/"),
        !attachment.relativePath.hasPrefix(namespaceKey.downloadPathPrefix)
      { continue }
      let attachmentID = attachment.id
      // Re-evaluate each entry because an earlier download may evict a later one.
      let isReady = try await library.materializeCloudAttachmentForLocalCopy(
        namespaceKey: namespaceKey,
        attachmentID: attachmentID
      )
      if !isReady {
        _ = try await download(attachmentID: attachmentID)
        guard try await library.materializeCloudAttachmentForLocalCopy(
          namespaceKey: namespaceKey,
          attachmentID: attachmentID
        ) else { throw SnipLibraryError.attachmentCopyFailed }
      }
    }
  }

  package func clearDownloads() async throws {
    try await library.clearCloudAttachmentCache(namespaceKey: namespaceKey)
  }

  package func transferStates() async throws -> [UUID: CloudAttachmentTransferState] {
    let snapshot = try await library.cloudAttachmentStorageSnapshot(namespaceKey: namespaceKey)
    return try Dictionary(uniqueStoredRows: snapshot.publications.map {
      ($0.metadata.attachmentID, $0.transferState)
    })
  }

  package func unsupportedFiles(
    policy: CloudAttachmentCompatibilityPolicy
  ) async throws -> [CloudUnsupportedAttachment] {
    let snapshot = try await library.cloudAttachmentStorageSnapshot(namespaceKey: namespaceKey)
    return Self.unsupportedFiles(in: snapshot, policy: policy)
  }

  package static func unsupportedFiles(
    in snapshot: CloudAttachmentStorageSnapshot,
    policy: CloudAttachmentCompatibilityPolicy
  ) -> [CloudUnsupportedAttachment] {
    let inputs: [CompatibilityInput] = snapshot.publications.compactMap { publication in
      guard publication.isLocallyPresent else { return nil }
      return CompatibilityInput(
        attachmentID: publication.metadata.attachmentID,
        snipID: publication.metadata.snipID,
        fileName: publication.metadata.fileName,
        contentType: publication.metadata.contentType,
        byteCount: publication.metadata.byteCount,
        localURL: publication.localSourceURL,
        allowsMissingLocalFile: publication.payloadAccepted
      )
    }
    return unsupportedFiles(in: inputs, policy: policy)
  }

  package static func unsupportedFiles(
    in snapshot: SnipLibrarySnapshot,
    policy: CloudAttachmentCompatibilityPolicy,
    keepingUnavailableDownloads: Bool = false
  ) -> [CloudUnsupportedAttachment] {
    let inputs = snapshot.snips.flatMap { snip in
      snip.attachments.compactMap { attachment -> CompatibilityInput? in
        if keepingUnavailableDownloads, attachment.relativePath.hasPrefix("CloudDownloads/"),
          snapshot.attachmentURLs[attachment.id] == nil
        { return nil }
        return CompatibilityInput(
          attachmentID: attachment.id,
          snipID: snip.id,
          fileName: attachment.fileName,
          contentType: attachment.contentType,
          byteCount: attachment.byteCount,
          localURL: snapshot.attachmentURLs[attachment.id],
          allowsMissingLocalFile: false
        )
      }
    }
    return unsupportedFiles(in: inputs, policy: policy)
  }

  private struct CompatibilityInput {
    let attachmentID: UUID
    let snipID: UUID
    let fileName: String
    let contentType: String?
    let byteCount: Int64
    let localURL: URL?
    let allowsMissingLocalFile: Bool
  }

  private static func unsupportedFiles(
    in inputs: [CompatibilityInput],
    policy: CloudAttachmentCompatibilityPolicy
  ) -> [CloudUnsupportedAttachment] {
    let oversizedSnipIDs = oversizedSnipIDs(
      inputs.map { ($0.snipID, $0.byteCount) },
      maximum: policy.maximumAttachmentBytesPerSnip
    )
    return inputs.compactMap { input in
      if input.localURL == nil, input.allowsMissingLocalFile { return nil }
      guard let localURL = input.localURL else {
        return CloudUnsupportedAttachment(
          attachmentID: input.attachmentID,
          fileName: input.fileName,
          reason: .missingLocalFile
        )
      }
      let values = try? localURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      guard values?.isRegularFile == true, Int64(values?.fileSize ?? -1) == input.byteCount else {
        return CloudUnsupportedAttachment(
          attachmentID: input.attachmentID,
          fileName: input.fileName,
          reason: .missingLocalFile
        )
      }
      if let maximum = policy.maximumFileBytes, input.byteCount > maximum {
        return CloudUnsupportedAttachment(
          attachmentID: input.attachmentID,
          fileName: input.fileName,
          reason: .fileTooLarge(maximumBytes: maximum)
        )
      }
      if let maximum = policy.maximumAttachmentBytesPerSnip,
        oversizedSnipIDs.contains(input.snipID)
      {
        return CloudUnsupportedAttachment(
          attachmentID: input.attachmentID,
          fileName: input.fileName,
          reason: .snipTotalTooLarge(maximumBytes: maximum)
        )
      }
      if let supported = policy.supportedContentTypes,
        input.contentType.map(supported.contains) != true
      {
        return CloudUnsupportedAttachment(
          attachmentID: input.attachmentID,
          fileName: input.fileName,
          reason: .contentType(input.contentType)
        )
      }
      return nil
    }.sorted {
      ($0.fileName, $0.attachmentID.uuidString) < ($1.fileName, $1.attachmentID.uuidString)
    }
  }

  private static func oversizedSnipIDs(
    _ values: [(snipID: UUID, byteCount: Int64)],
    maximum: Int64?
  ) -> Set<UUID> {
    guard let maximum else { return [] }
    return Set(Dictionary(grouping: values, by: \.snipID).compactMap { snipID, values in
      totalExceeds(values.map(\.byteCount), maximum: maximum) ? snipID : nil
    })
  }

  private static func totalExceeds(_ byteCounts: [Int64], maximum: Int64) -> Bool {
    var remaining = maximum
    for byteCount in byteCounts {
      guard byteCount >= 0, byteCount <= remaining else { return true }
      remaining -= byteCount
    }
    return false
  }

}
