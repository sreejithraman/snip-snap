import Foundation
import XCTest
@testable import SnipSnap

final class SnipLinksTests: XCTestCase {
    private func links(_ text: String) -> [String] { SnipLinks.links(in: text).map(\.absoluteString) }

    func testFindsEachWebLinkOnceInReadingOrder() {
        XCTAssertEqual(
            links("See https://b.example/two, then (https://a.example/one). Again: https://b.example/two"),
            ["https://b.example/two", "https://a.example/one"]
        )
        XCTAssertEqual(links("[The guide](https://a.example/guide) and <https://b.example>"), ["https://a.example/guide", "https://b.example"])
        XCTAssertEqual(links("www.example.com").count, 1)
    }

    func testFileNamesAndOtherAddressesAreNotLinks() {
        XCTAssertEqual(links("Edit notes.md and run.sh, email me@example.com, open ftp://example.com/x"), [])
        XCTAssertEqual(links("notes.md is described at https://a.example"), ["https://a.example"])
    }

    func testALinkCutOffByTheScanLimitIsLeftOut() {
        let padding = String(repeating: "a ", count: 9_978)
        XCTAssertEqual(links("https://a.example/one " + padding + "https://b.example/a/long/path?and=query"), ["https://a.example/one"])
    }

    func testPreviewsStayAwayFromLocalAndPrivateLinks() throws {
        for allowed in ["https://en.wikipedia.org/wiki/Fallingwater", "https://www.youtube.com/watch?v=abc", "https://a.example/?page=2", "https://a.example/guide#keyboard-shortcuts"] {
            XCTAssertTrue(SnipLinks.allowsPreview(of: try XCTUnwrap(URL(string: allowed))), allowed)
        }
        for refused in [
            "http://a.example", "https://localhost:3000", "https://printer.local", "https://192.168.1.1/admin", "https://[::1]/",
            "https://user:pass@a.example", "https://a.example/reset?token=abc", "https://a.example/login?auth_code=1",
            "https://a.example/file?X-Amz-Signature=abc", "https://a.example/?apiKey=abc", "https://a.example/?sessionId=abc", "https://a.example/?SESSION=abc",
            "https://a.example/welcome#access_token=abc", "https://printer.loc%61l/", "https://127.0.0.%31/", "https://0x7f.0.0.0x1/",
        ] {
            XCTAssertFalse(SnipLinks.allowsPreview(of: try XCTUnwrap(URL(string: refused))), refused)
        }
    }

    func testSiteNameDropsWWW() throws {
        XCTAssertEqual(SnipLinks.siteName(of: try XCTUnwrap(URL(string: "https://www.example.com/a"))), "example.com")
    }
}

@MainActor
final class LinkPreviewStoreTests: XCTestCase {
    @MainActor
    private final class Site {
        var visits: [URL] = []
        var result: LinkPreview? = LinkPreview(title: "Fallingwater", icon: Data([1]))
        var holds: [CheckedContinuation<Void, Never>] = []
        var cancelled = 0
        var isSlow = false

        func load(_ url: URL) async -> LinkPreview? {
            visits.append(url)
            if isSlow { await withCheckedContinuation { holds.append($0) } }
            if Task.isCancelled { cancelled += 1 }
            return result
        }
    }

    private let link = URL(string: "https://a.example/one")!
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LinkPreviews-\(UUID().uuidString)")
        suite = "LinkPreviewStoreTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }

    private func store(_ site: Site) -> LinkPreviewStore {
        LinkPreviewStore(directory: directory, defaults: defaults, load: site.load)
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), what)
    }

    private func savedFiles() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    /// An atomic write first puts a temporary file in the same folder, which a new store can't read yet.
    private func hasOneSavedPreview() -> Bool {
        let files = savedFiles()
        return files.count == 1 && files[0].hasSuffix(".json")
    }

    func testVisitsALinkOnceAndKeepsItsPreviewAcrossLaunches() async throws {
        let site = Site()
        let first = store(site)
        first.request(link)
        first.request(link)
        try await wait("the preview is saved") { first.previews[link] != nil && hasOneSavedPreview() }

        let second = store(site)
        second.request(link)
        try await wait("the saved preview returns") { second.previews[link]?.title == "Fallingwater" }
        XCTAssertEqual(site.visits, [link])
    }

    func testAPageWithoutAPreviewIsVisitedAgainOnlyAfterADay() async throws {
        let site = Site()
        site.result = LinkPreview()
        let first = store(site)
        first.request(link)
        try await wait("the result is saved") { hasOneSavedPreview() }

        let second = store(site)
        second.request(link)
        try await wait("the saved result returns") { second.previews[link] == LinkPreview() }
        XCTAssertEqual(site.visits, [link])

        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -25 * 60 * 60)], ofItemAtPath: file.path)
        site.result = LinkPreview(title: "Back online")
        // The same launch asks again too, so an app that stays open isn't stuck.
        second.request(link)
        try await wait("the page is visited again") { second.previews[link]?.title == "Back online" }
    }

    func testAnOfflineAttemptIsTriedAgain() async throws {
        let site = Site()
        site.result = nil
        let store = store(site)
        try await wait("a second visit") {
            store.request(link)
            return site.visits.count == 2
        }
        XCTAssertNil(store.previews[link])
        XCTAssertEqual(savedFiles(), [])
    }

    func testTurnedOffItVisitsNothingAndDeletesPreviews() async throws {
        let site = Site()
        let store = store(site)
        store.request(link)
        try await wait("the preview is saved") { hasOneSavedPreview() }

        store.isEnabled = false
        XCTAssertTrue(store.previews.isEmpty)
        try await wait("the saved previews are deleted") { savedFiles().isEmpty }
        store.request(link)
        let relaunched = self.store(site)
        XCTAssertFalse(relaunched.isEnabled)
        relaunched.request(link)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(site.visits, [link])
    }

    func testTurningOffDropsAPreviewThatIsStillLoading() async throws {
        let site = Site()
        site.isSlow = true
        let store = store(site)
        store.request(link)
        try await wait("the visit starts") { site.holds.count == 1 }
        store.isEnabled = false
        site.holds.removeFirst().resume()
        try await wait("the visit is told to stop") { site.cancelled == 1 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(store.previews.isEmpty)
        XCTAssertEqual(savedFiles(), [])
    }

    func testTurningOffDeletesWithoutWaitingForASlowVisit() async throws {
        let site = Site()
        let store = store(site)
        store.request(link)
        try await wait("the preview is saved") { hasOneSavedPreview() }
        site.isSlow = true
        store.request(URL(string: "https://a.example/slow")!)
        try await wait("the slow visit starts") { site.holds.count == 1 }

        store.isEnabled = false
        try await wait("the saved previews are deleted") { savedFiles().isEmpty }
        site.holds.removeFirst().resume()
    }

    func testTurningBackOnLoadsAgainWhileTheOldVisitStops() async throws {
        let site = Site()
        site.result = LinkPreview(title: "Old")
        site.isSlow = true
        let store = store(site)
        store.request(link)
        try await wait("the visit starts") { site.holds.count == 1 }
        store.isEnabled = false
        store.isEnabled = true
        site.isSlow = false
        site.result = LinkPreview(title: "New")
        store.request(link)
        try await wait("the new preview is saved") { store.previews[link]?.title == "New" && hasOneSavedPreview() }

        site.result = LinkPreview(title: "Old")
        site.holds.removeFirst().resume()
        try await wait("the old visit ends") { site.cancelled == 1 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.previews[link]?.title, "New")
        XCTAssertEqual(site.visits, [link, link])
    }

    func testALaunchWithPreviewsOffFinishesDeletingThem() async throws {
        let site = Site()
        let first = store(site)
        first.request(link)
        try await wait("the preview is saved") { hasOneSavedPreview() }

        defaults.set(false, forKey: "showsLinkPreviews")
        let second = store(site)
        try await wait("the leftover preview is deleted") { savedFiles().isEmpty }
        XCTAssertTrue(second.previews.isEmpty)
    }

    func testLoadsTwoPagesAtATime() async throws {
        let site = Site()
        site.isSlow = true
        let store = store(site)
        let links = (0..<4).compactMap { URL(string: "https://a.example/\($0)") }
        links.forEach(store.request)
        try await wait("two visits start") { site.holds.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(site.visits.count, 2)

        site.isSlow = false
        while !site.holds.isEmpty { site.holds.removeFirst().resume() }
        try await wait("the rest follow") { store.previews.count == 4 }
        XCTAssertEqual(Set(site.visits), Set(links))
    }

    func testPrivateLinksAreNeverVisited() async throws {
        let site = Site()
        let store = store(site)
        store.request(try XCTUnwrap(URL(string: "https://a.example/reset?token=abc")))
        store.request(try XCTUnwrap(URL(string: "https://nas.local/")))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(site.visits.isEmpty)
    }

    func testOnlyNetworkFailuresCountAsOffline() {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertTrue(LinkPreviewLoader.isOffline(offline))
        XCTAssertTrue(LinkPreviewLoader.isOffline(NSError(domain: "Wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: offline])))
        XCTAssertFalse(LinkPreviewLoader.isOffline(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)))
    }

    func testOnlyYouTubeLinksAskYouTubeForTheirTitle() throws {
        for link in ["https://www.youtube.com/watch?v=abc&t=5", "https://youtu.be/abc", "https://m.youtube.com/shorts/abc"] {
            let request = try XCTUnwrap(LinkPreviewLoader.youTubeTitleRequest(for: XCTUnwrap(URL(string: link))), link)
            let parts = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.host, "www.youtube.com")
            XCTAssertEqual(parts.queryItems?.first { $0.name == "url" }?.value, link)
        }
        for link in ["https://a.example/watch?v=abc", "https://notyoutube.com/watch?v=abc", "https://youtube.com.a.example/"] {
            XCTAssertNil(LinkPreviewLoader.youTubeTitleRequest(for: try XCTUnwrap(URL(string: link))), link)
        }
    }

    func testAYouTubeTitleThatMayComeLaterIsNotReplacedByTheChannel() throws {
        let video = Data(#"{"title":"Me at the zoo","author_name":"jawed"}"#.utf8)
        XCTAssertEqual(try LinkPreviewLoader.youTubeTitle(from: video, status: 200), "Me at the zoo")
        XCTAssertNil(try LinkPreviewLoader.youTubeTitle(from: Data("Not Found".utf8), status: 404))
        for status in [429, 503] {
            XCTAssertThrowsError(try LinkPreviewLoader.youTubeTitle(from: Data(), status: status))
        }
    }

    func testTitlesBecomeOneLine() {
        XCTAssertEqual(LinkPreviewLoader.cleaned("  Falling\n  water \t house "), "Falling water house")
    }
}
