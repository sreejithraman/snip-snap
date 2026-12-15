import CloudKit
import Foundation

/// Only these CloudKit operations can receive a user's web session. Signed asset
/// URLs travel separately, without a CloudKit API or account token appended.
enum CloudWebEndpoint: String, Sendable {
  case modifyZones = "zones/modify"
  case lookupRecords = "records/lookup"
  case modifyRecords = "records/modify"
  case changes = "changes/zone"
  case upload = "assets/upload"
}

protocol CloudWebRequesting: Sendable {
  /// JSON in both directions. Top-level failures throw a sanitized CKError.
  func request(_ endpoint: CloudWebEndpoint, body: Data) async throws -> Data
  func upload(file: URL, to url: URL) async throws -> Data
  /// The caller owns and removes the returned temporary file.
  func download(from url: URL) async throws -> URL
}

enum CloudWebFailure {
  static func error(_ code: String?, status: Int = 200, retryAfter: Double? = nil) -> CKError {
    let mapped: CKError.Code = switch code {
    case "AUTHENTICATION_REQUIRED", "AUTHENTICATION_FAILED": .notAuthenticated
    case "ACCESS_DENIED", "NOT_AUTHORIZED": .permissionFailure
    case "ZONE_NOT_FOUND": .zoneNotFound
    case "UNKNOWN_ITEM", "NOT_FOUND": .unknownItem
    case "CONFLICT", "EXISTS", "ALREADY_EXISTS", "SERVER_RECORD_CHANGED": .serverRecordChanged
    case "CHANGE_TOKEN_EXPIRED": .changeTokenExpired
    case "QUOTA_EXCEEDED": .quotaExceeded
    case "LIMIT_EXCEEDED": .limitExceeded
    case "THROTTLED", "REQUEST_RATE_LIMITED": .requestRateLimited
    case "ZONE_BUSY": .zoneBusy
    case "INTERNAL_ERROR", "SERVICE_UNAVAILABLE", "TRY_AGAIN_LATER": .serviceUnavailable
    case "BAD_REQUEST", "INVALID_ARGUMENTS": .invalidArguments
    default:
      switch status {
      case 401: .notAuthenticated
      case 403: .permissionFailure
      case 429: .requestRateLimited
      case 500...599: .serviceUnavailable
      default: .serverRejectedRequest
      }
    }
    guard CloudKitRetryPolicy.isTransient(mapped), let retryAfter, retryAfter.isFinite, retryAfter >= 0
    else { return CKError(mapped) }
    return CKError(mapped, userInfo: [CKErrorRetryAfterKey: retryAfter])
  }
}
