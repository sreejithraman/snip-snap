import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

/// Throwaway W15 benchmark: real CLI processes against one app-side store.
final class CLILockContentionBenchTests: XCTestCase {
  static func fill(_ root: URL, count: Int) throws {
    let folder = root.appendingPathComponent("Agent/Commands/Receipts")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .custom { date, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(date.timeIntervalSinceReferenceDate)
    }
    for index in 0..<count {
      let action: SnipCLIAction = index % 10 == 0
        ? .createList(name: "Synthetic \(index)")
        : .add(content: "Synthetic \(index)", list: nil, agentContext: nil)
      let receipt = SnipCLIReceipt(request: SnipCLIRequest(action: action, scopeToken: "bench"),
                                   status: .success).compacted()
      let url = folder.appendingPathComponent("\(receipt.requestID.uuidString).json")
      try encoder.encode(receipt).write(to: url)
      try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)],
                                            ofItemAtPath: url.path)
    }
  }

  struct Result: Sendable { let ms: Double; let status: Int32; let message: String }

  func testContention() async throws {
    let clis = try XCTUnwrap(ProcessInfo.processInfo.environment["BENCH_CLIS"]).split(separator: ",").map {
      let parts = $0.split(separator: "=").map(String.init)
      return (name: parts[0], path: parts[1])
    }
    // Every side runs in every position, after every other side, once per four rounds.
    let orders = [[0, 1, 3, 2], [1, 2, 0, 3], [2, 3, 1, 0], [3, 0, 2, 1]]
    for round in 1...8 {
      for cli in orders[(round - 1) % 4].map({ clis[$0] }) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.fill(root, count: 1_000)
        let app = SnipCLIRequestStore(rootURL: root)
        try await app.beginAppSession(
          SnipCLIAppInstance(pid: getpid(), launchDate: Date(), applicationURL: root))
        try await app.pruneAbandoned()
        await app.waitForReceiptSweep()
        try await SnipCLIRequestStore(rootURL: root).publishActiveScopeToken("bench")
        let observer = DistributedNotificationCenter.default().addObserver(
          forName: SnipCLIRequestStore.pendingNotificationName, object: nil, queue: nil
        ) { _ in
          Task { await app.processPending { SnipCLIReceipt(request: $0, status: .success) } }
        }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }
        _ = await Self.run(cli.path, root: root)
        for (concurrent, batches) in [(1, 10), (8, 5), (32, 2)] {
          for batch in 1...batches {
            let results = await withTaskGroup(of: Result.self) { group in
              for _ in 0..<concurrent { group.addTask { await Self.run(cli.path, root: root) } }
              var all: [Result] = []
              for await result in group { all.append(result) }
              return all
            }
            let limit = results.filter { $0.message.contains("stayed busy") }.count
            let failed = results.filter { $0.status != 0 }.count
            let times = results.map(\.ms).sorted().map { String(format: "%.0f", $0) }
            FileHandle.standardOutput.write(Data(("\nCONT side=\(cli.name) round=\(round) concurrent=\(concurrent) batch=\(batch) failed=\(failed) hit_limit=\(limit) ms=\(times.joined(separator: ","))\n").utf8))
            for message in Set(results.filter { $0.status != 0 }.map(\.message)).prefix(2) {
              print("FAILED side=\(cli.name) concurrent=\(concurrent) \(message)")
            }
          }
        }
      }
    }
  }

  static func run(_ path: String, root: URL) async -> Result {
    let process = Process()
    let errors = Pipe()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = ["list"]
    process.environment = ["SNIP_SNAP_STORE_PATH": root.appendingPathComponent("items.json").path,
                           "SNIP_SNAP_CLI_NO_LAUNCH": "1", "HOME": root.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    process.standardError = errors
    let start = ContinuousClock.now
    let (status, end) = await withCheckedContinuation { continuation in
      process.terminationHandler = { continuation.resume(returning: ($0.terminationStatus, ContinuousClock.now)) }
      do { try process.run() } catch { continuation.resume(returning: (-1, ContinuousClock.now)) }
    }
    let elapsed = (end - start).components
    let message = status == 0 ? "" : String(
      decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return Result(ms: Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15,
                  status: status, message: message)
  }
}
