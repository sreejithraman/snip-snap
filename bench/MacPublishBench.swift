
extension ClipboardHistoryTests {
    func testBenchIdlePassPublishes() async throws {
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(syncing: [clipboardEntry("one"), clipboardEntry("two")])
        fixture.generationSource.current = fixture.firstGeneration
        let history = fixture.history
        for _ in 0..<3 { await history.syncNow() }
        await history.flushPersistence()
        var publishes = 0, entryPublishes = 0
        let any = history.objectWillChange.sink { publishes += 1 }
        let entries = history.$entries.dropFirst().sink { _ in entryPublishes += 1 }
        let revision = history.filePreviewRevision
        for _ in 0..<10 { await history.syncNow() }
        any.cancel(); entries.cancel()
        print("RESULT mac-publishes objectWillChangePerPass=\(Double(publishes) / 10) entriesPerPass=\(Double(entryPublishes) / 10) previewRevisionsPerPass=\(Double(history.filePreviewRevision - revision) / 10)")
        XCTAssertNil(history.syncError)
    }
}
