import Foundation
import Network

/// CloudKit deletes don't check for newer edits (ADR 0014). At launch, after a reconnect, and after an
/// Undo wait, deletes stay back until a fetch that started later has been saved here. The transport asks
/// this each time it hands work to the engine, so no kind of plan or send can skip it.
struct CloudDeleteCheck {
    private enum Phase: Equatable {
        case passed
        case needed
        /// A fetch started in time, but none has proved yet that it worked.
        case started(lastBatch: UUID?)
        /// A fetch worked, but its changes aren't saved yet.
        case fetched(UUID)
    }

    private var phase = Phase.passed

    var holdsDeletes: Bool { phase != .passed }
    /// A fetch ended without showing whether it worked.
    var lacksProof: Bool { if case .started(.some) = phase { true } else { false } }

    mutating func require() { phase = .needed }

    mutating func fetchStarted() {
        if phase == .needed { phase = .started(lastBatch: nil) }
    }

    /// The engine doesn't say whether its own fetch worked, so only a fetch of every zone proves itself.
    mutating func fetchFinished(_ batchID: UUID, coversEveryZone: Bool, failed: Bool) {
        guard case .started = phase else { return }
        phase = failed ? .needed : coversEveryZone ? .fetched(batchID) : .started(lastBatch: batchID)
    }

    /// The app's own fetch returned without an error. Returns whether its changes were already saved.
    mutating func fetchSucceeded(isUnsaved: (UUID) -> Bool) -> Bool {
        guard case .started(let lastBatch?) = phase else { return false }
        phase = isUnsaved(lastBatch) ? .fetched(lastBatch) : .passed
        return phase == .passed
    }

    mutating func saved(_ batchID: UUID) {
        if phase == .fetched(batchID) { phase = .passed }
    }

    @Sendable static func networkUpdates() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { continuation.yield($0.status != .unsatisfied) }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "SnipSnap.CloudDeleteCheck"))
        }
    }
}
