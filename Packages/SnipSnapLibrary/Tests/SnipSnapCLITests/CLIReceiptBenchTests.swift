import Darwin
import Foundation
import SnipSnapCore
import SnipSnapPersistence
import Synchronization
import XCTest

/// Throwaway W1 benchmark. Works unchanged on the old and new request store.
final class CLIReceiptBenchTests: XCTestCase {
  final class Reads: Sendable {
    struct Counts { var receipts = 0, bytes = 0, locked = 0 }
    let counts = Mutex(Counts())
    let lockPath: String
    init(root: URL) { lockPath = root.appendingPathComponent("Agent/Commands/requests.lock").path }
    func read(_ url: URL) throws -> Data {
      let data = try Data(contentsOf: url)
      guard url.path.contains("/Receipts/") else { return data }
      let descriptor = Darwin.open(lockPath, O_RDONLY)
      var held = false
      if descriptor >= 0 {
        held = flock(descriptor, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
        Darwin.close(descriptor)
      }
      counts.withLock { $0.receipts += 1; $0.bytes += data.count; if held { $0.locked += 1 } }
      return data
    }
    func take() -> Counts { counts.withLock { let value = $0; $0 = Counts(); return value } }
  }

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

  static func ms(_ duration: Duration) -> String {
    String(format: "%.2f", Double(duration.components.seconds) * 1000
      + Double(duration.components.attoseconds) / 1e15)
  }

  static func row(_ name: String, _ count: Int, _ reads: Reads.Counts?, _ time: Duration, _ extra: String = "") {
    let r = reads ?? .init()
    print("BENCH step=\(name) retained=\(count) receipt_reads=\(r.receipts) locked_reads=\(r.locked) bytes=\(r.bytes) ms=\(ms(time)) \(extra)")
  }

  static func settle(_ reads: Reads) async throws {
    var last = -1
    while true {
      let current = reads.counts.withLock { $0.receipts }
      if current == last { return }
      last = current
      try await Task.sleep(for: .milliseconds(500))
    }
  }

  func testCommandSteps() async throws {
    for count in [0, 1_000, 10_000] {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      try Self.fill(root, count: count)
      let appReads = Reads(root: root), cliReads = Reads(root: root)
      let app = SnipCLIRequestStore(rootURL: root, readFile: { try appReads.read($0) })
      let cli = SnipCLIRequestStore(rootURL: root, readFile: { try cliReads.read($0) })
      let clock = ContinuousClock()
      let instance = SnipCLIAppInstance(pid: getpid(), launchDate: Date(), applicationURL: root)
      try await app.beginAppSession(instance)
      var time = try await clock.measure { try await app.pruneAbandoned() }
      try await Self.settle(appReads)
      Self.row("app-launch-prune", count, appReads.take(), time)
      try await app.publishActiveScopeToken("bench")

      time = try await clock.measure { try await app.pruneAbandoned() }
      Self.row("app-periodic-prune", count, appReads.take(), time)

      for pass in 1...3 {
        let ready = try await cli.appReadiness()
        let request = SnipCLIRequest(action: .listSnips(list: nil), scopeToken: "bench")
        time = try await clock.measure { _ = try await cli.enqueue(request, readiness: ready) }
        Self.row("cli-enqueue", count, cliReads.take(), time, "pass=\(pass)")
        time = await clock.measure {
          await app.processPending { SnipCLIReceipt(request: $0, status: .success) }
        }
        Self.row("app-process", count, appReads.take(), time, "pass=\(pass)")
        time = try await clock.measure {
          _ = try await cli.state(for: request.requestID)
          try await cli.releaseReceipt(request.requestID)
        }
        Self.row("cli-collect", count, cliReads.take(), time, "pass=\(pass)")
      }

      time = try await clock.measure {
        try await cli.pruneAbandoned()
        _ = try await cli.state(for: UUID())
      }
      Self.row("cli-status", count, cliReads.take(), time)

      // One waiting CLI posts four notifications a second for up to five seconds.
      time = await clock.measure {
        await withTaskGroup(of: Void.self) { group in
          for _ in 0..<20 {
            group.addTask { await app.processPending { SnipCLIReceipt(request: $0, status: .success) } }
          }
        }
      }
      Self.row("app-20-notifications", count, appReads.take(), time)
    }
  }

  func testRealCLIProcess() async throws {
    let cliPath = try XCTUnwrap(ProcessInfo.processInfo.environment["BENCH_CLI"])
    for count in [0, 1_000, 10_000] {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      try Self.fill(root, count: count)
      let reads = Reads(root: root)
      let app = SnipCLIRequestStore(rootURL: root, readFile: { try reads.read($0) })
      try await app.beginAppSession(
        SnipCLIAppInstance(pid: getpid(), launchDate: Date(), applicationURL: root))
      try await app.pruneAbandoned()
      // The standalone binary accepts a scope without a readiness marker.
      try await SnipCLIRequestStore(rootURL: root).publishActiveScopeToken("bench")
      try await Self.settle(reads)
      _ = reads.take()
      let notified = Mutex(0)
      let observer = DistributedNotificationCenter.default().addObserver(
        forName: SnipCLIRequestStore.pendingNotificationName, object: nil, queue: nil
      ) { _ in
        notified.withLock { $0 += 1 }
        Task { await app.processPending { SnipCLIReceipt(request: $0, status: .success) } }
      }
      defer { DistributedNotificationCenter.default().removeObserver(observer) }

      let clock = ContinuousClock()
      for concurrent in [1, 8] {
        var times: [Duration] = []
        var failures = 0
        for _ in 0..<(concurrent == 1 ? 10 : 3) {
          let results = await withTaskGroup(of: (Duration, Int32).self) { group in
            for _ in 0..<concurrent {
              group.addTask {
                let start = clock.now
                let status = await Self.run(cliPath, root: root)
                return (clock.now - start, status)
              }
            }
            var all: [(Duration, Int32)] = []
            for await result in group { all.append(result) }
            return all
          }
          times += results.map(\.0)
          failures += results.filter { $0.1 != 0 }.count
        }
        try await Self.settle(reads)
        times.sort()
        let seen = notified.withLock { let value = $0; $0 = 0; return value }
        Self.row("real-cli-x\(concurrent)", count, reads.take(), times[times.count / 2],
          "runs=\(times.count) failures=\(failures) min=\(Self.ms(times[0])) max=\(Self.ms(times.last!)) notifications=\(seen)")
      }
    }
  }

  static func run(_ path: String, root: URL) async -> Int32 {
    await withCheckedContinuation { continuation in
      let process = Process()
      process.executableURL = URL(fileURLWithPath: path)
      process.arguments = ["list", "--json"]
      process.environment = ["SNIP_SNAP_STORE_PATH": root.appendingPathComponent("items.json").path,
                             "SNIP_SNAP_CLI_NO_LAUNCH": "1", "HOME": root.path]
      process.standardOutput = FileHandle.nullDevice
      process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
      do { try process.run() } catch { continuation.resume(returning: -1) }
    }
  }
}
