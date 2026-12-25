import sys
name, tree = sys.argv[1:]
R = tree + '/Packages/SnipSnapLibrary/Sources/'
def sub(f, a, b):
    s = open(R + f).read(); assert s.count(a) == 1, (f, a, s.count(a)); open(R + f, 'w').write(s.replace(a, b))
LIB = 'SnipSnapPersistence/SwiftDataSyncModePersistence+Library.swift'
MODE = 'SnipSnapPersistence/SwiftDataSyncModePersistence.swift'
STORE = 'SnipSnapPersistence/SwiftDataSnipLibrary.swift'
OUT = 'SnipSnapCloud/CloudFullSyncPersistence+OutboundSend.swift'
if name == 'eager-open':
    sub(MODE, 'try openLibrary(storeID: storeID, readsOnOpen: false)', 'try openLibrary(storeID: storeID, readsOnOpen: true)')
elif name == 'no-swap-check':
    sub(LIB, 'if storeID == manifest.activeStoreID { return snapshot }', 'return snapshot')
elif name == 'cached-read':
    # Answers a read from the state an earlier read left behind.
    sub(STORE, 'let state = try readStore(container: container, lock: lock).loaded.state\n    remember(state)',
        'let state = isPrepared ? lastKnownState : try readStore(container: container, lock: lock).loaded.state\n    remember(state)')
elif name == 'separate-read':
    sub(OUT, '    var attachments = try await library.cloudAttachmentStorageSnapshot(namespaceKey: namespaceKey)\n    let unsupported',
        '    _ = try await library.checkedSnapshot(sortedBy: .manual)\n    var attachments = try await library.cloudAttachmentStorageSnapshot(namespaceKey: namespaceKey)\n    let unsupported')
elif name == 'reread-accepted':
    sub(OUT, 'return try await unresolvedSyncIssue(in: plan.stored) == nil', 'return try await unresolvedSyncIssue() == nil')
elif name == 'stale-plan':
    sub('SnipSnapCloud/CloudFullSyncPersistence.swift',
        '  private var observedDestructiveReset: CloudZoneDeletionReason?\n',
        '  private var observedDestructiveReset: CloudZoneDeletionReason?\n  var lastPlan: (batch: CloudOutboundBatch, stored: CloudFullStorageSnapshot)?\n')
    sub(OUT, '    let plan = try await mutate { try await self.planWithinMutation() }\n',
        '    let plan: (batch: CloudOutboundBatch, stored: CloudFullStorageSnapshot)\n    if let lastPlan { plan = lastPlan } else { plan = try await mutate { try await self.planWithinMutation() } }\n')
    sub(OUT, '    return (batch, stored)\n', '    lastPlan = (batch, stored)\n    return (batch, stored)\n')
elif name != 'fix':
    sys.exit('unknown ' + name)
