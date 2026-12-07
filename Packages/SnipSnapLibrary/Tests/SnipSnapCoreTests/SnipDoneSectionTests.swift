import XCTest
@testable import SnipSnapCore

final class SnipDoneSectionTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
    // Saturday 2026-12-05 15:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_796_482_800)

    private func done(_ title: String, daysAgo: Double) -> Snip {
        Snip(content: title, origin: .quickEntry, isDone: true, doneAt: now.addingTimeInterval(-daysAgo * 86_400))
    }

    private func layout(
        _ snips: [Snip],
        limit: SnipDoneLimit = .unlimited,
        window: SnipDoneWindow = .anyTime,
        isCollapsed: Bool = false,
        isRevealed: Bool = false,
        completionFilter: SnipCompletionFilter = .all,
        query: String = ""
    ) -> SnipDoneLayout {
        SnipDoneLayout.make(
            orderedSnips: snips, limit: limit, window: window, isCollapsed: isCollapsed, isRevealed: isRevealed,
            completionFilter: completionFilter, query: query, now: now, calendar: calendar
        )
    }

    func testWindowCountsCalendarDaysIncludingToday() {
        let earlierToday = done("Earlier today", daysAgo: 0.5)
        let yesterday = done("Yesterday", daysAgo: 1)
        let sixDays = done("Six days", daysAgo: 6)
        let eightDays = done("Eight days", daysAgo: 8)
        let snips = [earlierToday, yesterday, sixDays, eightDays]
        XCTAssertEqual(layout(snips, window: .today).snips, [earlierToday])
        XCTAssertEqual(layout(snips, window: .pastWeek).snips, [earlierToday, yesterday, sixDays])
        XCTAssertEqual(layout(snips, window: .pastMonth).snips, snips)
        XCTAssertEqual(layout(snips, window: .anyTime).snips, snips)
    }

    func testCountAndAgeBothApplyAndTheSectionReportsWhatTheyHide() {
        let pending = Snip(content: "Open", origin: .quickEntry)
        let recent = (0..<3).map { done("Recent \($0)", daysAgo: 0) }
        let old = done("Old", daysAgo: 40)
        let result = layout([pending] + recent + [old], limit: .ten, window: .pastMonth)
        XCTAssertEqual(result.snips, [pending] + recent)
        XCTAssertEqual(result.section, SnipDoneSection(doneCount: 4, hiddenCount: 1, isCollapsed: false))

        let many = (0..<12).map { done("Today \($0)", daysAgo: 0) }
        let capped = layout(many + [old], limit: .ten, window: .pastMonth)
        XCTAssertEqual(capped.snips, Array(many.prefix(10)))
        XCTAssertEqual(capped.section?.hiddenCount, 3)
    }

    func testLegacyDoneSnipsUseTheirLastUpdateForAge() {
        let legacy = Snip(updatedAt: now.addingTimeInterval(-10 * 86_400), content: "Legacy", origin: .quickEntry, isDone: true)
        XCTAssertEqual(layout([legacy], window: .pastWeek).snips, [])
        XCTAssertEqual(layout([legacy], window: .pastMonth).snips, [legacy])
    }

    func testCollapsedHidesEveryDoneSnipButKeepsPinsAndNotDone() {
        let pin = Snip(content: "Pin", origin: .quickEntry, pinnedAt: now)
        let pending = Snip(content: "Open", origin: .quickEntry)
        let finished = done("Finished", daysAgo: 0)
        let result = layout([pin, pending, finished], isCollapsed: true)
        XCTAssertEqual(result.snips, [pin, pending])
        XCTAssertEqual(result.section, SnipDoneSection(doneCount: 1, hiddenCount: 0, isCollapsed: true))
    }

    func testRevealShowsEveryDoneSnipUntilCollapsed() {
        let snips = (0..<12).map { done("Done \($0)", daysAgo: Double($0 * 10)) }
        let revealed = layout(snips, limit: .ten, window: .today, isRevealed: true)
        XCTAssertEqual(revealed.snips, snips)
        XCTAssertEqual(revealed.section?.hiddenCount, 0)
        XCTAssertEqual(layout(snips, isCollapsed: true, isRevealed: true).snips, [])
    }

    func testNoSectionForOtherStatusesSearchesOrListsWithoutDone() {
        let snips = (0..<12).map { done("Match \($0)", daysAgo: 40) }
        for filter in [SnipCompletionFilter.done, .notDone] {
            let result = layout(snips, limit: .ten, window: .today, isCollapsed: true, completionFilter: filter)
            XCTAssertEqual(result.snips, snips)
            XCTAssertNil(result.section)
        }
        let searched = layout(snips, limit: .ten, window: .today, isCollapsed: true, query: " Match ")
        XCTAssertEqual(searched.snips, snips)
        XCTAssertNil(searched.section)
        XCTAssertNil(layout([Snip(content: "Open", origin: .quickEntry)], isCollapsed: true).section)
    }

    func testWindowDefaultsToAnyTimeAndPersists() throws {
        let suite = "SnipDoneWindowTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(SnipDoneWindow.load(from: defaults), .anyTime)
        for choice in SnipDoneWindow.allCases {
            choice.save(to: defaults)
            XCTAssertEqual(SnipDoneWindow.load(from: try XCTUnwrap(UserDefaults(suiteName: suite))), choice)
        }
    }
}
