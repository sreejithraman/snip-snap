"""Throwaway. break.py <name> edits the tree, break.py check tests that every break matches once."""
import sys
P="Packages/SnipSnapLibrary/Sources/"
SESSION=P+"SnipSnapCore/SavedSnipsSession.swift"
M={
"resolve-reads-again":[(SESSION,"""        let snipsByList = Dictionary(grouping: saved.snips, by: \\.listID)
""","""        _ = try await checkedSnapshot(sortedBy: sortMode)
        let snipsByList = Dictionary(grouping: saved.snips, by: \\.listID)
""")],
"resolve-unsorted":[(SESSION,"saved.lists.flatMap { Snip.sorted(snipsByList[$0.id] ?? [], by: sortMode) }","saved.lists.flatMap { snipsByList[$0.id] ?? [] }")],
"save-ends-with-a-read":[(P+"SnipSnapPersistence/SwiftDataSnipRecovery.swift","    return snapshot(sortedBy: .chronological)\n","    return try checkedSnapshot(sortedBy: .chronological)\n")],
"mac-hides-cancellation":[("SnipSnap/AppModel.swift","        guard !Task.isCancelled, !showsLibraryFailure else { return }","        guard !(error is CancellationError), !showsLibraryFailure else { return }")],
"mac-shows-cancelled":[("SnipSnap/AppModel.swift","        guard !Task.isCancelled, !showsLibraryFailure else { return }","        guard !showsLibraryFailure else { return }")],
"mac-readiness-owns-error":[("SnipSnap/MacLibrarySelection.swift","                device.presentLibraryFailure(error)\n","")],
"ios-hides-cancellation":[("SnipSnapiOS/IOSAppModel.swift","            if !Task.isCancelled, shown","            if !(error is CancellationError), shown")],
"ios-shows-cancelled":[("SnipSnapiOS/IOSAppModel.swift","            if !Task.isCancelled, shown","            if shown")],
"ios-no-foreground-read":[("SnipSnapiOS/IOSAppSession.swift","        } else if shareImporter == nil {","        } else if shareImporter == nil, false {")],
"ios-share-error-wins":[("SnipSnapiOS/IOSAppSession.swift","        guard model.showsReadLibrary else {\n            model.diagnostics","        guard model.showsReadLibrary || importFailures > 0 else {\n            model.diagnostics")],
}
for name in (M if sys.argv[1]=="check" else [sys.argv[1]]):
    for path,old,new in M[name]:
        s=open(path).read()
        assert s.count(old)==1,(name,s.count(old))
        if sys.argv[1]!="check": open(path,"w").write(s.replace(old,new))
print("ok",sys.argv[1])
