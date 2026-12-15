import Foundation
import XCTest
import SnipSnapCore

final class ClipboardViewOptionsTests: XCTestCase {
    func testOwnedFileNamesReplaceStorageNamesInDisplayAndSearchOnly() {
        let urls = ["file:///tmp/first.pdf", "file:///tmp/second.pdf"].compactMap(URL.init(string:))
        var entry = ClipboardEntry(items: urls.map { url in
            .init(representations: [.init(type: "public.file-url", data: Data(url.absoluteString.utf8))])
        })
        XCTAssertEqual(entry.fileNames, ["first.pdf", "second.pdf"])
        let fingerprint = entry.fingerprint
        entry.ownedFiles = [
            .init(name: "Report.pdf", relativePath: "first.pdf"),
            .init(name: "Invoice.pdf", relativePath: "second.pdf")
        ]
        XCTAssertEqual(entry.text, "Report.pdf, Invoice.pdf")
        entry.plainText = "See attachments"
        XCTAssertEqual(entry.text, "See attachments")
        XCTAssertTrue(entry.searchText.contains("Report.pdf Invoice.pdf"))
        XCTAssertFalse(entry.searchText.contains("first.pdf"))
        XCTAssertEqual(entry.fileURLs, urls)
        XCTAssertEqual(entry.fingerprint, fingerprint)
    }

    func testPinnedFilterHidesUnpinnedEntriesWithoutChangingPinOrder() {
        let unpinned = ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 40), items: [])
        let firstPin = ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 30), items: [], pinnedAt: Date(timeIntervalSince1970: 20))
        let lastPin = ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 20), items: [], pinnedAt: Date(timeIntervalSince1970: 30))

        XCTAssertEqual(
            ClipboardViewOptions(onlyPinned: true).apply(to: [firstPin, unpinned, lastPin]).map(\.id),
            [lastPin.id, firstPin.id]
        )
    }

    func testSortDirectionKeepsPinsAtTheTopInPinOrder() {
        let oldest = ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 10), items: [])
        let newest = ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 40), items: [])
        let firstPin = ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 30), items: [], pinnedAt: Date(timeIntervalSince1970: 20))
        let lastPin = ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 20), items: [], pinnedAt: Date(timeIntervalSince1970: 30))
        let entries = [newest, firstPin, oldest, lastPin]

        XCTAssertEqual(
            ClipboardViewOptions(newestFirst: true).apply(to: entries).map(\.id),
            [lastPin.id, firstPin.id, newest.id, oldest.id]
        )
        XCTAssertEqual(
            ClipboardViewOptions(newestFirst: false).apply(to: entries).map(\.id),
            [lastPin.id, firstPin.id, oldest.id, newest.id]
        )
    }
}

extension ClipboardViewOptionsTests {
    func testTypeFiltersComposeWithPinningAndKeepClipboardContentIntact() {
        let url = ClipboardEntry(items: [], plainText: "https://example.org/page?q=tea\n", pinnedAt: Date())
        let text = ClipboardEntry(items: [], plainText: "Try https://example.org")
        let image = ClipboardEntry(items: [.init(representations: [.init(type: "public.png", data: Data([1]))])])
        let file = ClipboardEntry(items: [.init(representations: [
            .init(type: "public.file-url", data: Data("file:///tmp/a.png".utf8)),
            .init(type: "public.png", data: Data([2]))
        ])])
        let entries = [url, text, image, file]
        XCTAssertEqual(ClipboardViewOptions(contentType: .links).apply(to: entries), [url])
        XCTAssertEqual(ClipboardViewOptions(contentType: .text).apply(to: entries), [url, text])
        XCTAssertEqual(ClipboardViewOptions(contentType: .images).apply(to: entries), [image])
        XCTAssertEqual(ClipboardViewOptions(contentType: .files).apply(to: entries), [file])
        XCTAssertEqual(ClipboardViewOptions(onlyPinned: true, contentType: .text).apply(to: entries), [url])
        XCTAssertTrue(ClipboardViewOptions(onlyPinned: true, contentType: .files).apply(to: entries).isEmpty)
        XCTAssertFalse(ClipboardContentType.links.includes(ClipboardEntry(items: [], plainText: "https://")))
    }

    func testShorterRetentionSeparatesLocalFilesAndHonorsPinsAndAliasesAcrossMerges() {
        func entry(_ time: TimeInterval, file: Bool = false) -> ClipboardEntry {
            ClipboardEntry(capturedAt: Date(timeIntervalSince1970: time), items: [.init(representations: [
                .init(type: file ? "public.file-url" : "public.utf8-plain-text",
                      data: Data((file ? "file:///tmp/\(time)" : "\(time)").utf8))
            ])])
        }
        var pin = entry(1)
        pin.pinnedAt = Date(timeIntervalSince1970: 6)
        var old = entry(2)
        let alias = UUID()
        old.duplicateIDs = [alias]
        let file = entry(3, file: true)
        let recent = entry(4)
        let local = entry(5, file: true)
        let original = ClipboardHistoryState(entries: [pin, old, file, recent, local])
        var state = original
        XCTAssertTrue(state.limitUnpinned(to: 1, at: Date(timeIntervalSince1970: 7)))
        XCTAssertEqual(state.entries.map(\.id), [pin.id, local.id, recent.id])
        XCTAssertEqual(Set(state.retentionTombstones.keys), [old.id, alias, file.id])
        XCTAssertTrue(state.tombstones.isEmpty)
        state.merge(original)
        XCTAssertEqual(state.entries.map(\.id), [pin.id, local.id, recent.id])
        var offline = original
        offline.setPinned(true, id: old.id, at: Date(timeIntervalSince1970: 5))
        state.merge(offline)
        XCTAssertTrue(state.entries.contains { $0.id == old.id && $0.isPinned })
        XCTAssertFalse(state.limitUnpinned(to: 1))
    }
}
