import sys
p = sys.argv[1] + '/Packages/SnipSnapLibrary/Sources/SnipSnapPersistence/SwiftDataSnipLibrary.swift'
s = open(p).read()
a = """    let state = try readStore(container: container, lock: lock).loaded.state
    remember(state)
    return makeSnapshot(state: state, sortedBy: sortMode)"""
assert s.count(a) == 1
s = s.replace(a, """    let loaded = isPrepared
      ? try Self.load(context: Self.makeContext(container: container), seenRequestIDs: seenRequestIDs)
      : try readStore(container: container, lock: lock).loaded
    remember(loaded.state)
    return makeSnapshot(state: loaded.state, sortedBy: sortMode)""")
open(p, 'w').write(s)
