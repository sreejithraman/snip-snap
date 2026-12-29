import Foundation
import SnipSnapCore

/// Add request identity without discarding the error's machine-readable cause.
struct SnipCLIRequestFailure: Error, LocalizedError {
  let requestID: UUID
  /// The caller chose the request ID, so an earlier command may have used it too.
  let mayHaveEarlierAttempt: Bool
  let cause: any Error

  var errorDescription: String? {
    let message = (cause as? SnipSnapCLIError)?.description ?? cause.localizedDescription
    switch cause {
    case SnipSnapCLIError.busyBeforeSending where mayHaveEarlierAttempt:
      return "Request \(requestID.uuidString): Snip Snap stayed busy, so nothing was sent this time. If you used this request ID before, check 'snipsnap status \(requestID.uuidString)' for that attempt. Keep the same ID if you run the command again."
    case SnipSnapCLIError.busyBeforeSending, SnipSnapCLIError.busyAfterSending:
      return "Request \(requestID.uuidString): \(message)"
    default: break
    }
    return "Request \(requestID.uuidString): \(message) Check 'snipsnap status \(requestID.uuidString)' before retrying if the outcome is unclear."
  }
}

struct SnipCLIErrorReport: Encodable {
  let status = "failed"
  let code: String
  let message: String
  let requestID: UUID?

  init(error: any Error, requestID: UUID? = nil) {
    let failure = error as? SnipCLIRequestFailure
    let cause = failure?.cause ?? error
    message = (error as? SnipSnapCLIError)?.description ?? error.localizedDescription
    var causeRequestID: UUID?
    switch cause {
    case SnipSnapCLIError.usage, SnipSnapCLIError.missingContent,
         SnipSnapCLIError.invalidRequestID:
      code = "invalid_arguments"
    case SnipSnapCLIError.appUnavailable, SnipSnapCLIError.otherCopyOpen, SnipSnapCLIError.busyBeforeSending:
      code = "app_unavailable"
    case SnipSnapCLIError.commandInProgress(let id):
      code = "in_progress"; causeRequestID = id
    case SnipSnapCLIError.resultPending(let id):
      code = "result_pending"; causeRequestID = id
    case SnipSnapCLIError.outcomeUnknown(let id), SnipSnapCLIError.busyAfterSending(let id):
      code = "outcome_unknown"; causeRequestID = id
    case SnipSnapCLIError.requestNotFound:
      code = "request_not_found"
    default:
      code = "command_failed"
    }
    self.requestID = failure?.requestID ?? causeRequestID ?? requestID
  }

  func data() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(self) + Data("\n".utf8)
  }
}
