import Darwin
import Foundation
import SnipSnapCore
import SnipSnapPersistence

enum SnipSnapCLIError: Error, Equatable, CustomStringConvertible {
  case usage(String)
  case missingContent
  case invalidRequestID(String)
  case importFailed(String)
  case appUnavailable
  case otherCopyOpen(String)
  case commandInProgress(UUID)
  case resultPending(UUID)
  case outcomeUnknown(UUID)
  case busyBeforeSending
  case busyAfterSending(UUID)
  case requestNotFound

  var description: String {
    switch self {
    case .usage(let message): message
    case .missingContent: "Pass snip text as an argument or on standard input."
    case .invalidRequestID(let value): "'\(value)' is not a valid request UUID."
    case .importFailed(let message): message
    case .appUnavailable:
      "Snip Snap did not process the request in time. Check that it is open, then retry. No command was queued."
    case .otherCopyOpen(let path):
      "Another copy of Snip Snap is open at \(path). Quit it, or use the snipsnap command inside it. No command was queued."
    case .commandInProgress(let id):
      "The app is still processing request \(id). Check 'snipsnap status \(id)'."
    case .resultPending(let id):
      "Snip Snap ran the command, but its result is in a library Snip Snap isn't showing yet. Once it is, check 'snipsnap status \(id)'."
    case .outcomeUnknown(let id):
      "The outcome of request \(id) is unknown. Inspect the snip or list before retrying. If Snip Snap has switched libraries since, switch back and check 'snipsnap status \(id)'."
    case .busyBeforeSending:
      "Snip Snap stayed busy, so this command did not run. It is safe to run the same command again."
    case .busyAfterSending(let id):
      "Snip Snap stayed busy, so the outcome of request \(id) is unknown. Check 'snipsnap status \(id)' before running the command again."
    case .requestNotFound:
      "No request with that UUID exists in the library Snip Snap is showing. If you sent it to another library, switch back and check again."
    }
  }

  var isUsageError: Bool {
    switch self {
    case .usage, .missingContent, .invalidRequestID: true
    case .importFailed, .appUnavailable, .otherCopyOpen, .commandInProgress, .resultPending, .outcomeUnknown,
         .busyBeforeSending, .busyAfterSending, .requestNotFound: false
    }
  }
}

enum SnipSnapCLICommand: Equatable {
  case help
  case request(SnipCLIOptions)
  case status(id: UUID, json: Bool)
}

enum SnipSnapCLIParser {
  static let usage = """
    Usage:
      snipsnap add [--list NAME|UUID] [--session-title TITLE] [--branch NAME]
        [--request-id UUID] [--json] [TEXT...]
      snipsnap list [--list NAME|UUID] [--json]
      snipsnap show UUID [--json]
      snipsnap update UUID --if-updated-at SECONDS [TEXT...] [--json]
      snipsnap delete UUID --if-snip-revision TOKEN --yes [--json]
      snipsnap lists [list|show NAME|UUID|create NAME]
      snipsnap lists rename UUID NAME --if-list-revision TOKEN
      snipsnap lists delete UUID --if-list-revision TOKEN --yes
      snipsnap status REQUEST_UUID [--json]

    Add marks a snip as Agent. Add and update read standard input when TEXT is
    omitted or '-'. Commands start the installed app when needed. Take SECONDS from
    list/show --json. Diagnostic log reads work without starting the app.
    Delete requires --yes.
    Take the snip delete TOKEN from show/list --json and the list TOKEN from
    'lists show UUID --json'. Every command except status accepts --request-id UUID
    before or after arguments. Use it when you may need to retry, and check
    an uncertain outcome with status.
    """

  static func parse(_ arguments: [String]) throws -> SnipSnapCLICommand {
    guard let command = arguments.first else { return .help }
    if command == "help" || command == "--help" || command == "-h" { return .help }
    if let extended = try SnipCLIExtendedParser.parse(arguments) { return extended }
    return try SnipCLIParser.parse(arguments)
  }
}

@main
struct SnipSnapCLI {
  static func main() async {
    let arguments = Array(CommandLine.arguments.dropFirst())
    let wantsJSON = SnipCLIExtendedParser.requestsJSON(arguments)
    var requestID: UUID?
    var store: SnipCLIRequestStore?
    do {
      let command = try SnipSnapCLIParser.parse(arguments)
      switch command {
      case .help:
        print(SnipSnapCLIParser.usage)
        print("\n" + SnipCLILibraryParser.usage)
        print("\n" + SnipCLIClipboardParser.usage)
        print("\n" + SnipCLIDataParser.usage)
        print("\n" + SnipCLIApplicationParser.usage)
      case .request(let options):
        let request = SnipCLIRequest(
          action: try options.action(), requestID: options.requestID ?? UUID()
        )
        requestID = request.requestID
        let location = try applicationLocation()
        if case .extended(.application(.diagnosticLogs(let range, let limit, let errorsOnly))) = request.action {
          let identity = try location.diagnosticIdentity()
          let report = try AppDiagnosticsExport.readLog(
            bundleIdentifier: identity.bundleIdentifier,
            appVersion: identity.appVersion, appBuild: identity.appBuild,
            range: range, limit: limit, errorsOnly: errorsOnly
          )
          let receipt = SnipCLIReceipt(request: request, status: .success,
            extendedResult: .application(.init(diagnosticLog: report)))
          try SnipCLIPrinter.printReceipt(receipt, json: options.json)
          return
        }
        let requests = SnipCLIService.store(rootURL: location.rootURL)
        store = requests
        do {
          let receipt = try await SnipCLIService.run(request, at: location, store: requests)
          try SnipCLIPrinter.printReceipt(receipt, json: options.json)
        } catch {
          throw SnipCLIRequestFailure(
            requestID: request.requestID, mayHaveEarlierAttempt: options.requestID != nil, cause: error)
        }
        try? await requests.releaseReceipt(request.requestID)
      case .status(let id, let json):
        requestID = id
        let requests = SnipCLIService.store(rootURL: try applicationLocation().rootURL)
        store = requests
        let state = try await SnipCLIService.status(id, store: requests)
        try await SnipCLIService.deliver(state, requestID: id, json: json, store: requests)
      }
    } catch {
      let cliError = error as? SnipSnapCLIError
      let isUsageError = cliError?.isUsageError == true
      var output: Data
      if wantsJSON, let data = try? SnipCLIErrorReport(error: error, requestID: requestID).data() {
        output = data
      } else {
        output = Data("snipsnap: \(cliError?.description ?? error.localizedDescription)\n".utf8)
      }
      if isUsageError && !wantsJSON { output += Data("\(SnipSnapCLIParser.usage)\n".utf8) }
      let wasShown = (try? FileHandle.standardError.write(contentsOf: output)) != nil
      // A failed result is cleared only once its message has been written.
      let cause = (error as? SnipCLIRequestFailure)?.cause ?? error
      if wasShown, let store, let requestID, case SnipSnapCLIError.importFailed = cause {
        try? await store.releaseReceipt(requestID)
      }
      exit(isUsageError ? 2 : 1)
    }
  }

  private static func applicationLocation() throws -> SnipCLIApplicationLocation {
    try SnipCLIApplicationLocation(executableURL:
      Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
  }


}

enum GitBranchDetector {
  static func currentBranchName(at directory: URL) -> String? {
    let output = Pipe()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", directory.path, "branch", "--show-current"]
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
      process.waitUntilExit()
    } catch {
      return nil
    }
    guard process.terminationStatus == 0,
      let value = String(
        data: output.fileHandleForReading.readDataToEndOfFile(),
        encoding: .utf8
      )?.trimmingCharacters(in: .whitespacesAndNewlines),
      !value.isEmpty
    else { return nil }
    return value
  }
}
