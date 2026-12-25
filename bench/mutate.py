"""bench/mutate.py <name> <tree>: removes one safeguard from the fix."""
import sys
name, tree = sys.argv[1:]
R = tree + '/Packages/SnipSnapLibrary/Sources/SnipSnapPersistence/'
ROWS = 'SwiftDataCloudFullRecordBatchRows.swift'
def sub(f, a, b):
    s = open(R + f).read(); assert s.count(a) == 1, (f, a, s.count(a)); open(R + f, 'w').write(s.replace(a, b))
if name == 'untracked-insert':
    sub(ROWS, '    rowsByKey[key(row)]?.append(row)\n', '')
elif name == 'untracked-delete':
    sub(ROWS, '    forget(row)\n    context.delete(row)', '    context.delete(row)')
elif name == 'kept-shared-link':
    sub('SwiftDataCloudFullRecordInternals.swift', '        rows.attachments.linksByAttachment.forget(reference)\n', '')
elif name == 'no-group-read':
    sub('SwiftDataCloudFullRecordBatchCommit.swift', '    try rows.load(for: batch)\n', '')
elif name == 'stale-links':
    sub(ROWS, '  func reloadAttachments(ofSnips snipIDs: [UUID]) throws {\n    attachments = Attachments(context)\n',
        '  func reloadAttachments(ofSnips snipIDs: [UUID]) throws {\n')
elif name == 'no-single-read':
    sub(ROWS, '    try load(CollectionOfOne(key))\n', '')
elif name == 'no-rollback-check':
    sub('SwiftDataCloudFullRecordBatchCommit.swift', "          throw CloudFullStorageError.missingListDependency\n",
        "          try context.save(); throw CloudFullStorageError.missingListDependency\n")
elif name == 'no-final-check':
    sub('SwiftDataCloudFullRecordBatchCommit.swift', '        try Self.validate(final.state)\n', '')
else:
    assert name in ('fix', 'base'), name
