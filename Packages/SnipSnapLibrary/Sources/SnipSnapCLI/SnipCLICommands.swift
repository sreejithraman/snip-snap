import Darwin
import Foundation
import SnipSnapCore
import SnipSnapPersistence

struct SnipCLIOptions: Equatable {
  enum Input: Equatable {
    case action(SnipCLIAction)
    case add(textArguments: [String], list: String?, sessionTitle: String?, branchName: String?)
    case updateSnip(id: UUID, expectedUpdatedAt: Date, textArguments: [String])
  }

  let input: Input
  let json: Bool
  let requestID: UUID?

  func action() throws -> SnipCLIAction {
    switch input {
    case .action(let action): return action
    case .add(let textArguments, let list, let sessionTitle, let branchName):
      let content = try Self.readText(textArguments)
      guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw SnipSnapCLIError.missingContent
      }
      var context = SnipAgentContext(
        sessionTitle: sessionTitle, branchName: branchName
      )
      if context.displayLabel == nil {
        context = SnipAgentContext(
          sessionTitle: sessionTitle,
          branchName: GitBranchDetector.currentBranchName(
            at: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
          )
        )
      }
      return .add(content: content, list: list,
                  agentContext: context.displayLabel == nil ? nil : context)
    case .updateSnip(let id, let expectedUpdatedAt, let textArguments):
      let content = try Self.readText(textArguments)
      return .updateSnip(id: id, content: content, expectedUpdatedAt: expectedUpdatedAt)
    }
  }

  private static func readText(_ arguments: [String]) throws -> String {
    guard arguments.isEmpty || arguments == ["-"] else {
      return arguments.joined(separator: " ")
    }
    guard isatty(STDIN_FILENO) == 0 else { throw SnipSnapCLIError.missingContent }
    guard let text = String(
      data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8
    ) else { throw SnipSnapCLIError.usage("Standard input is not valid UTF-8 text.") }
    return text
  }
}

enum SnipCLIParser {
  static func parse(_ arguments: [String]) throws -> SnipSnapCLICommand {
    let command = arguments[0]
    var positionals: [String] = []
    var listSelector: String?
    var json = false
    var confirmed = false
    var requestID: UUID?
    var expectedUpdatedAt: Date?
    var expectedSnipRevision: String?
    var expectedListRevision: String?
    var sessionTitle: String?
    var branchName: String?
    var index = 1
    var parsesOptions = true
    while index < arguments.count {
      let argument = arguments[index]
      if parsesOptions && argument == "--" {
        parsesOptions = false
      } else if parsesOptions && (argument == "--help" || argument == "-h") {
        return .help
      } else if parsesOptions && argument == "--json" {
        json = true
      } else if parsesOptions && argument == "--yes" {
        confirmed = true
      } else if parsesOptions && (argument == "--list" || argument == "--request-id" || argument == "--if-updated-at" || argument == "--if-snip-revision" || argument == "--if-list-revision" || argument == "--session-title" || argument == "--branch") {
        index += 1
        guard index < arguments.count else {
          throw SnipSnapCLIError.usage("\(argument) requires a value.")
        }
        if argument == "--list" {
          listSelector = arguments[index]
        } else if argument == "--session-title" {
          sessionTitle = arguments[index]
        } else if argument == "--branch" {
          branchName = arguments[index]
        } else if argument == "--request-id" {
          guard let id = UUID(uuidString: arguments[index]) else {
            throw SnipSnapCLIError.invalidRequestID(arguments[index])
          }
          requestID = id
        } else if argument == "--if-updated-at" {
          guard let seconds = Double(arguments[index]), seconds.isFinite else {
            throw SnipSnapCLIError.usage("--if-updated-at needs the updatedAt number from --json.")
          }
          expectedUpdatedAt = Date(timeIntervalSinceReferenceDate: seconds)
        } else {
          let token = arguments[index]
          guard token.count == 64, token.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
          }) else {
            throw SnipSnapCLIError.usage("\(argument) needs the revision from a current --json read.")
          }
          if argument == "--if-snip-revision" { expectedSnipRevision = token }
          else { expectedListRevision = token }
        }
      } else if parsesOptions && argument.hasPrefix("-") && argument != "-" {
        throw SnipSnapCLIError.usage("Unknown option '\(argument)'.")
      } else {
        positionals.append(argument)
      }
      index += 1
    }
    if listSelector != nil && command != "list" && command != "add" {
      throw SnipSnapCLIError.usage("--list applies only to 'add' and 'list'.")
    }
    if (sessionTitle != nil || branchName != nil) && command != "add" {
      throw SnipSnapCLIError.usage("--session-title and --branch apply only to 'add'.")
    }
    if expectedUpdatedAt != nil && command != "update" {
      throw SnipSnapCLIError.usage("--if-updated-at applies only to snip update.")
    }
    if expectedSnipRevision != nil && command != "delete" {
      throw SnipSnapCLIError.usage("--if-snip-revision applies only to snip delete.")
    }
    if expectedListRevision != nil && command != "lists" {
      throw SnipSnapCLIError.usage("--if-list-revision applies only to list rename and delete.")
    }
    let input: SnipCLIOptions.Input
    switch command {
    case "add":
      guard !confirmed, !positionals.contains("-") || positionals == ["-"] else {
        throw invalid(command)
      }
      input = .add(textArguments: positionals, list: listSelector,
                   sessionTitle: sessionTitle, branchName: branchName)
    case "list":
      guard positionals.isEmpty, !confirmed else { throw invalid(command) }
      input = .action(.listSnips(list: listSelector))
    case "show":
      guard positionals.count == 1, let id = UUID(uuidString: positionals[0]), !confirmed else {
        throw invalid(command)
      }
      input = .action(.showSnip(id: id))
    case "update":
      guard let rawID = positionals.first, let id = UUID(uuidString: rawID),
        let expectedUpdatedAt, !confirmed else {
        throw invalid(command)
      }
      let textArguments = Array(positionals.dropFirst())
      guard !textArguments.contains("-") || textArguments == ["-"] else {
        throw SnipSnapCLIError.usage("Use '-' by itself to read text from standard input.")
      }
      input = .updateSnip(id: id, expectedUpdatedAt: expectedUpdatedAt,
                          textArguments: textArguments)
    case "delete":
      guard positionals.count == 1, let id = UUID(uuidString: positionals[0]),
        let expectedSnipRevision, confirmed else {
        throw SnipSnapCLIError.usage("Delete requires a snip UUID, --if-snip-revision, and --yes.")
      }
      input = .action(.deleteSnip(id: id, expectedRevision: expectedSnipRevision))
    case "lists":
      guard listSelector == nil else { throw invalid(command) }
      let subcommand = positionals.first ?? "list"
      if expectedListRevision != nil && subcommand != "rename" && subcommand != "delete" {
        throw SnipSnapCLIError.usage("--if-list-revision applies only to list rename and delete.")
      }
      let values = Array(positionals.dropFirst())
      switch subcommand {
      case "list":
        guard values.isEmpty, !confirmed else { throw invalid(command) }
        input = .action(.listLists)
      case "show":
        guard values.count == 1, !confirmed else { throw invalid(command) }
        input = .action(.showList(selector: values[0]))
      case "create":
        guard !values.isEmpty, !confirmed else { throw invalid(command) }
        input = .action(.createList(name: values.joined(separator: " ")))
      case "rename":
        guard values.count >= 2, let id = UUID(uuidString: values[0]),
          let expectedListRevision, !confirmed else {
          throw invalid(command)
        }
        input = .action(.updateList(id: id, name: values.dropFirst().joined(separator: " "),
                                    expectedRevision: expectedListRevision))
      case "delete":
        guard values.count == 1, let id = UUID(uuidString: values[0]),
          let expectedListRevision, confirmed else {
          throw SnipSnapCLIError.usage("List deletion requires a list UUID, --if-list-revision, and --yes.")
        }
        input = .action(.deleteList(id: id, expectedRevision: expectedListRevision))
      default: throw invalid(command)
      }
    case "status":
      guard positionals.count == 1, let id = UUID(uuidString: positionals[0]),
        requestID == nil, !confirmed else { throw invalid(command) }
      return .status(id: id, json: json)
    default:
      throw SnipSnapCLIError.usage("Unknown command '\(command)'.")
    }
    return .request(SnipCLIOptions(input: input, json: json, requestID: requestID))
  }

  private static func invalid(_ command: String) -> SnipSnapCLIError {
    .usage("Invalid arguments for '\(command)'. Run 'snipsnap --help'.")
  }
}

enum SnipCLIService {
  static func store(rootURL: URL) -> SnipCLIRequestStore {
    SnipCLIRequestStore(rootURL: rootURL, lockWait: SnipStoreLockWait(limit: .seconds(10)))
  }

  /// Starts the app if needed, then runs the request and confirms its library is still active.
  static func run(
    _ request: SnipCLIRequest, at location: SnipCLIApplicationLocation, store: SnipCLIRequestStore,
    runtime: SnipCLIApplicationRuntime = .live
  ) async throws -> SnipCLIReceipt {
    func attempt(_ request: SnipCLIRequest) async throws -> SnipCLIReceipt {
      let readiness = try await reportingBusyLock(as: .busyBeforeSending) {
        try await location.launchIfNeeded(store: store, runtime: runtime)
      }
      return try await sendAndWait(
        request, store: store, readiness: readiness, isAlive: runtime.isAlive,
        timeout: .seconds(5), clock: ContinuousClock())
    }
    let receipt: SnipCLIReceipt
    do { receipt = try await attempt(request) } catch let ended as AppWentAway {
      // The app can end right after it looked ready. Sending the request again keeps its ID, so it can't
      // run twice, and its library, so it can't run in whichever one the reopened app shows.
      let resent = SnipCLIRequest(
        action: request.action, requestID: request.requestID, scopeToken: ended.request.scopeToken)
      do { receipt = try await attempt(resent) } catch is AppWentAway { throw SnipSnapCLIError.appUnavailable }
    }
    try await requireActiveLibrary(for: receipt, store: store)
    return receipt
  }

  /// The app ended before it started on the request, which is no longer queued.
  private struct AppWentAway: Error {
    let request: SnipCLIRequest
  }

  /// A result may be shown only while its library is active.
  static func requireActiveLibrary(
    for receipt: SnipCLIReceipt, store: SnipCLIRequestStore
  ) async throws {
    try await reportingHiddenResult(of: receipt.requestID) {
      try await requireActiveScope(receipt.visibleScopeToken, store: store)
    }
  }

  /// Once a request is sent, a library switch hides whether it ran.
  private static func reportingHiddenResult<Value>(
    of requestID: UUID, _ operation: () async throws -> Value
  ) async throws -> Value {
    do {
      return try await reportingBusyLock(as: .busyAfterSending(requestID), operation)
    } catch SnipCLIRequestError.scopeChanged { throw SnipSnapCLIError.outcomeUnknown(requestID) }
  }

  private static func reportingBusyLock<Value>(
    as busyError: SnipSnapCLIError, _ operation: () async throws -> Value
  ) async throws -> Value {
    do { return try await operation() } catch is SnipStoreLockTimeout { throw busyError }
  }

  static func execute<WaitClock: Clock<Duration>>(
    _ request: SnipCLIRequest,
    store: SnipCLIRequestStore,
    readiness: SnipCLIAppReadiness? = nil,
    timeout: Duration = .seconds(5),
    clock: WaitClock = ContinuousClock()
  ) async throws -> SnipCLIReceipt {
    do {
      return try await sendAndWait(
        request, store: store, readiness: readiness, isAlive: SnipCLIRequestStore.processIsAlive,
        timeout: timeout, clock: clock)
    } catch is AppWentAway { throw SnipSnapCLIError.appUnavailable }
  }

  private static func sendAndWait<WaitClock: Clock<Duration>>(
    _ request: SnipCLIRequest, store: SnipCLIRequestStore, readiness: SnipCLIAppReadiness?,
    isAlive: @escaping @Sendable (Int32) -> Bool, timeout: Duration, clock: WaitClock
  ) async throws -> SnipCLIReceipt {
    let (sent, initial) = try await reportingBusyLock(as: .busyBeforeSending) {
      try await send(request, store: store, readiness: readiness)
    }
    do {
      return try await reportingBusyLock(as: .busyAfterSending(sent.requestID)) {
        try await waitForReceipt(
          sent, initial: initial, store: store, timeout: timeout, clock: clock,
          isAppRunning: { readiness.map { isAlive($0.instance.pid) } ?? true })
      }
    } catch SnipCLIRequestError.scopeChanged {
      // This error suggests a new request ID, which is safe only if the request never ran.
      guard (try? await store.withdraw(sent)) == true else {
        throw SnipSnapCLIError.outcomeUnknown(request.requestID)
      }
      throw SnipCLIRequestError.scopeChanged
    }
  }

  private static func send(
    _ request: SnipCLIRequest, store: SnipCLIRequestStore, readiness: SnipCLIAppReadiness?
  ) async throws -> (SnipCLIRequest, SnipCLIRequestState) {
    let activeScope: String?
    if let readiness { activeScope = readiness.scopeToken }
    else { activeScope = try await store.activeScopeToken() }
    let request = request.scopeToken == nil ? request.scoped(to: activeScope) : request
    guard request.scopeToken != nil else { throw SnipSnapCLIError.appUnavailable }
    do { return (request, try await store.enqueue(request, readiness: readiness)) }
    catch SnipCLIAppReadinessError.unavailable { throw AppWentAway(request: request) }
    catch SnipCLIRequestError.scopeChanged {
      // An earlier attempt with this ID may have run, or may still run, in another library.
      guard (try? await store.hasRecord(of: request.requestID)) == false else {
        throw SnipSnapCLIError.outcomeUnknown(request.requestID)
      }
      throw SnipCLIRequestError.scopeChanged
    }
  }

  private static func waitForReceipt<WaitClock: Clock<Duration>>(
    _ request: SnipCLIRequest, initial: SnipCLIRequestState, store: SnipCLIRequestStore,
    timeout: Duration, clock: WaitClock, isAppRunning: () -> Bool
  ) async throws -> SnipCLIReceipt {
    if case .completed(let receipt) = initial {
      return try await matchingCompletion(receipt, request: request, store: store)
    }
    if case .uncertain = initial { throw SnipSnapCLIError.outcomeUnknown(request.requestID) }
    let deadline = clock.now.advanced(by: timeout)
    var nextNotification = clock.now
    while clock.now < deadline, isAppRunning() {
      if !request.action.allowsScopeTransition {
        try await requireActiveScope(request.scopeToken, store: store)
      }
      if clock.now >= nextNotification {
        DistributedNotificationCenter.default().postNotificationName(
          SnipCLIRequestStore.pendingNotificationName,
          object: nil,
          userInfo: nil,
          deliverImmediately: true
        )
        nextNotification = clock.now.advanced(by: .milliseconds(250))
      }
      try await clock.sleep(for: .milliseconds(50))
      switch try await store.state(for: request.requestID, waitingFor: request) {
      case .completed(let receipt):
        return try await matchingCompletion(receipt, request: request, store: store)
      case .uncertain: throw SnipSnapCLIError.outcomeUnknown(request.requestID)
      case .missing, .pending, .processing: break
      }
    }
    // Checked again because the app may have ended during the last wait.
    let appWentAway = !isAppRunning()
    if try await store.withdraw(request) {
      if appWentAway { throw AppWentAway(request: request) }
      throw SnipSnapCLIError.appUnavailable
    }
    let final = try await store.cancelPending(request.requestID, waitingFor: request)
    if case .completed(let receipt) = final {
      // A transition's result stays hidden until the app shows the library it belongs to.
      if request.action.allowsScopeTransition, receipt.matches(request),
        receipt.visibleScopeToken != receipt.scopeToken,
        try await store.activeScopeToken() != receipt.visibleScopeToken {
        throw SnipSnapCLIError.resultPending(request.requestID)
      }
      return try await matchingCompletion(receipt, request: request, store: store)
    }
    if case .uncertain = final { throw SnipSnapCLIError.outcomeUnknown(request.requestID) }
    if case .processing = final {
      throw SnipSnapCLIError.commandInProgress(request.requestID)
    }
    // It left the queue, so the app may have run it. The result is hidden, or was already cleared.
    throw SnipSnapCLIError.outcomeUnknown(request.requestID)
  }

  static func status(_ id: UUID, store: SnipCLIRequestStore) async throws -> SnipCLIRequestState {
    try await reportingHiddenResult(of: id) {
      try await store.pruneAbandoned()
      let scope = try await store.activeScopeToken()
      let state = try await store.state(for: id)
      try await requireActiveScope(scope, store: store)
      if case .completed(let receipt) = state, receipt.visibleScopeToken != scope {
        throw SnipCLIRequestError.scopeChanged
      }
      return state
    }
  }

  /// Shows what `status` found. A result that could not be shown stays for the next check.
  /// The caller shows a failed result, then clears it.
  static func deliver(
    _ state: SnipCLIRequestState, requestID: UUID, json: Bool, store: SnipCLIRequestStore
  ) async throws {
    if case .completed(let receipt) = state {
      try await requireActiveLibrary(for: receipt, store: store)
    }
    try SnipCLIPrinter.printState(state, requestID: requestID, json: json)
    if case .completed = state { try? await store.releaseReceipt(requestID) }
  }

  static func requireActiveScope(
    _ expectedScope: String?, store: SnipCLIRequestStore
  ) async throws {
    guard try await store.activeScopeToken() == expectedScope else {
      throw SnipCLIRequestError.scopeChanged
    }
  }

  static func completed(
    _ receipt: SnipCLIReceipt,
    expectedScope: String?,
    store: SnipCLIRequestStore
  ) async throws -> SnipCLIReceipt {
    guard receipt.scopeToken == expectedScope else { throw SnipCLIRequestError.scopeChanged }
    try await requireActiveScope(receipt.visibleScopeToken, store: store)
    guard receipt.status == .success else {
      throw SnipSnapCLIError.importFailed(receipt.message ?? "Snip Snap could not complete the command.")
    }
    return receipt
  }

  private static func matchingCompletion(
    _ receipt: SnipCLIReceipt, request: SnipCLIRequest, store: SnipCLIRequestStore
  ) async throws -> SnipCLIReceipt {
    guard receipt.matches(request) else { throw SnipCLIRequestError.conflictingRequestID }
    return try await completed(receipt, expectedScope: request.scopeToken, store: store)
  }
}

enum SnipCLIPrinter {
  private struct JSONResult: Encodable {
    let requestID: UUID
    let status: SnipCLIReceipt.Status
    let snips: [Snip]
    let lists: [SnipList]
    let listRevision: String?
    let snipRevisions: [String: String]
    let updatedSnipID: UUID?
    let updatedAt: Date?
    let resultListID: UUID?
    let resultSnipID: UUID?
    let message: String?
    let result: SnipCLIExtendedResult?

    init(_ receipt: SnipCLIReceipt) {
      requestID = receipt.requestID
      status = receipt.status
      snips = receipt.snips
      lists = receipt.lists
      listRevision = receipt.listRevision
      snipRevisions = receipt.snipRevisions
      updatedSnipID = receipt.updatedSnipID
      updatedAt = receipt.updatedAt
      resultListID = receipt.resultListID
      resultSnipID = receipt.resultSnipID
      message = receipt.message
      result = receipt.extendedResult
    }
  }

  /// Returns only once the whole result has been written.
  static func printReceipt(_ receipt: SnipCLIReceipt, json: Bool) throws {
    // `print` to standard output buffers and ignores errors, so it can't tell whether this worked.
    try FileHandle.standardOutput.write(contentsOf: output(for: receipt, json: json))
  }

  private static func output(for receipt: SnipCLIReceipt, json: Bool) throws -> Data {
    guard receipt.status == .success else {
      throw SnipSnapCLIError.importFailed(receipt.message ?? "Snip Snap could not complete the command.")
    }
    if json { return try jsonData(for: receipt) + Data("\n".utf8) }
    var output = ""
    switch receipt.action {
    case .extended(.application(.diagnosticLogs)):
      guard case .application(let result) = receipt.extendedResult,
            let text = result.values["log"] else {
        throw SnipSnapCLIError.importFailed("Snip Snap did not return diagnostic logs.")
      }
      print(text, terminator: text.hasSuffix("\n") ? "" : "\n", to: &output)
    case .extended:
      if let result = receipt.extendedResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(result), as: UTF8.self), to: &output)
      } else if let message = receipt.message {
        print(message, to: &output)
      }
      for snip in receipt.snips {
        print("\(snip.id.uuidString)\t\(snip.content)", to: &output)
      }
      for list in receipt.lists { print("\(list.id.uuidString)\t\(list.name)", to: &output) }
    case .add:
      guard let id = receipt.resultSnipID else {
        throw SnipSnapCLIError.importFailed("Snip Snap did not return the added snip.")
      }
      print("Added agent snip \(id.uuidString).", to: &output)
    case .listSnips:
      for snip in receipt.snips {
        let preview = snip.content.components(separatedBy: .newlines).first ?? ""
        let revision = receipt.snipRevisions[snip.id.uuidString] ?? ""
        print("\(snip.id.uuidString)\t\(snip.updatedAt.timeIntervalSinceReferenceDate)\t\(revision)\t\(preview)", to: &output)
      }
    case .showSnip:
      guard let snip = receipt.snips.first else { break }
      print("ID: \(snip.id.uuidString)", to: &output)
      print("Updated at: \(snip.updatedAt.timeIntervalSinceReferenceDate)", to: &output)
      if let revision = receipt.snipRevisions[snip.id.uuidString] {
        print("Revision: \(revision)", to: &output)
      }
      print("List: \(receipt.lists.first(where: { $0.id == snip.listID })?.name ?? "Unknown")", to: &output)
      print("\n\(snip.content)", to: &output)
    case .updateSnip:
      print(receipt.message ?? receipt.snips.first.map { "Updated snip \($0.id.uuidString)." }
            ?? "Updated snip.", to: &output)
    case .deleteSnip, .deleteList:
      print(receipt.message ?? "Deleted.", to: &output)
    case .listLists:
      for list in receipt.lists { print("\(list.id.uuidString)\t\(list.name)", to: &output) }
    case .createList, .updateList:
      if receipt.lists.isEmpty, let message = receipt.message { print(message, to: &output) }
      else { for list in receipt.lists { print("\(list.id.uuidString)\t\(list.name)", to: &output) } }
    case .showList:
      for list in receipt.lists { print("\(list.id.uuidString)\t\(list.name)", to: &output) }
      if let revision = receipt.listRevision { print("Revision: \(revision)", to: &output) }
      for snip in receipt.snips {
        let preview = snip.content.components(separatedBy: .newlines).first ?? ""
        print("  \(snip.id.uuidString)\t\(snip.updatedAt.timeIntervalSinceReferenceDate)\t\(preview)", to: &output)
      }
    }
    return Data(output.utf8)
  }

  static func jsonData(for receipt: SnipCLIReceipt) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .custom { date, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(date.timeIntervalSinceReferenceDate)
    }
    return try encoder.encode(JSONResult(receipt))
  }

  static func printState(_ state: SnipCLIRequestState, requestID: UUID, json: Bool) throws {
    switch state {
    case .completed(let receipt): try printReceipt(receipt, json: json)
    case .pending, .processing:
      if json {
        let stateName = state == .pending ? "pending" : "processing"
        print("{\"requestID\":\"\(requestID.uuidString)\",\"state\":\"\(stateName)\"}")
      } else {
        print("Request is still processing.")
      }
    case .uncertain: throw SnipSnapCLIError.outcomeUnknown(requestID)
    case .missing: throw SnipSnapCLIError.requestNotFound
    }
  }
}
