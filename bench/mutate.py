import sys
name, tree = sys.argv[1:]
R = tree + '/Packages/SnipSnapLibrary/Sources/SnipSnapCloud/'
def sub(f, a, b):
    s = open(R + f).read(); assert s.count(a) == 1, (f, a, s.count(a)); open(R + f, 'w').write(s.replace(a, b))
if name == 'rearchive':
    sub('CloudFullSyncPersistence+MergeValues.swift',
        'return CloudKitRecordMapper.snapshot(record, shadow: shadow)',
        '_ = shadow; return try CloudKitRecordMapper.snapshot(record)')
elif name == 'decode-twice':
    sub('CloudFullSyncPersistence+OutboundSend.swift',
        'if let typed = acceptedSnips[reference.domainID] {',
        'if let base = accepted[reference] { let typed = try Self.snipRecord(base)')
elif name == 'stale-plan':
    sub('CloudFullSyncPersistence.swift',
        '  private var observedDestructiveReset: CloudZoneDeletionReason?\n',
        '  private var observedDestructiveReset: CloudZoneDeletionReason?\n  var lastPlan: CloudOutboundBatch?\n')
    sub('CloudFullSyncPersistence+OutboundSend.swift',
        '    let pending = try await pendingChanges()\n    guard pending.operations.isEmpty',
        '    let pending: CloudOutboundBatch\n    if let lastPlan { pending = lastPlan } else { pending = try await pendingChanges() }\n    guard pending.operations.isEmpty')
    sub('CloudFullSyncPersistence+OutboundSend.swift', '    return batch\n', '    lastPlan = batch\n    return batch\n')
