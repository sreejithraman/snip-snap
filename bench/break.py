"""Throwaway. break.py <name> edits the tree, break.py check tests that every break matches once."""
import sys
P="Packages/SnipSnapLibrary/Sources/"
M={
"model-left-open":(P+"SnipSnapPersistence/StoredLibraryReader.swift","    if let model { _ = NSPersistentStoreCoordinator(managedObjectModel: model) }\n",""),
"unchecked-read":(P+"SnipSnapCore/SavedSnipsSession.swift","        try await library.checkedSnapshot(sortedBy: sortMode)\n","        await library.snapshot(sortedBy: sortMode)\n"),
"old-copy-opens":(P+"SnipSnapCloud/SnipSnapCloudLifecycle.swift","    guard !SyncModeActivationManifestReader.hasActivationManifest(atSyncModeRootURL: rootURL) else {","    guard rootURL.isFileURL else {"),
"mac-no-error":("SnipSnap/AppModel.swift","        guard !(error is CancellationError), shown != \"app.startup\", shown != \"\\(Self.libraryLoad)\" else { return }\n        presentError(error, operation: operation)","        guard shown == \"never\" else { return }\n        presentError(error, operation: operation)"),
"ios-no-error":("SnipSnapiOS/IOSAppModel.swift","            if !(error is CancellationError), shown != \"app.startup\", shown","            if shown == \"never\", shown"),
"ios-publishes-lists":("SnipSnapiOS/IOSAppSession.swift","        if model.showsReadLibrary {","        if !model.lists.isEmpty {"),
"ios-failed-load-counts":("SnipSnapiOS/IOSAppModel.swift","            return false\n        }\n    }\n\n    /// Hides another account","            return true\n        }\n    }\n\n    /// Hides another account"),
}
for name in (M if sys.argv[1]=="check" else [sys.argv[1]]):
    path,old,new=M[name]; s=open(path).read()
    assert s.count(old)==1,(name,s.count(old))
    if sys.argv[1]!="check": open(path,"w").write(s.replace(old,new))
print("ok",sys.argv[1])
