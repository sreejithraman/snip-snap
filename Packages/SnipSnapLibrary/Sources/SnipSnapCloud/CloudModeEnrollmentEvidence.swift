import Foundation
import SnipSnapCore
import SnipSnapPersistence

package enum CloudNamespaceEnrollmentError: Error, Equatable, Sendable {
    case invalidSeedSelection
}

package struct CloudEnrollmentEvidence: Equatable, Sendable {
    package let phase: CloudNamespaceBootstrapPhase
    let hasDeferredEntities: Bool
    package let retryableEventKeys: Set<String>
    package let needsAttention: Bool

    package var canPrepareModeMerge: Bool {
        !needsAttention && retryableEventKeys.isEmpty && phase != .notEnrolled && !hasDeferredEntities
    }

    var isActive: Bool {
        !needsAttention && (phase == .active || phase == .seeding)
    }
}

package enum CloudSyncRetryableError: Error, Equatable, Sendable {
    case itemFailure
}
