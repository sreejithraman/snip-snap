import Foundation

/// Where an app's clipboard sync stands. Only the current run can change history or report an error.
public enum ClipboardSyncPhase: Equatable, Sendable {
    case disabled
    case idle
    case syncing(id: UUID)

    public var isSyncing: Bool {
        if case .syncing = self { true } else { false }
    }
}
