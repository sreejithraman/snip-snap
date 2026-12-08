import XCTest
import SnipSnapCore
import AppKit
import SwiftUI
@testable import SnipSnap
@testable import SnipSnapPersistence

extension PanelTests {
    @MainActor
    func testControlTintUsesTheMonochromeActionPair() throws {
        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
            var resolvedTint: NSColor?
            var resolvedLabel: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolvedTint = NSColor(SnipSnapTheme.controlTint).usingColorSpace(.sRGB)
                resolvedLabel = NSColor(SnipSnapTheme.actionLabel).usingColorSpace(.sRGB)
            }

            let tint = try XCTUnwrap(resolvedTint)
            let label = try XCTUnwrap(resolvedLabel)
            for color in [tint, label] {
                XCTAssertEqual(color.redComponent, color.greenComponent, accuracy: 0.001)
                XCTAssertEqual(color.greenComponent, color.blueComponent, accuracy: 0.001)
            }
            XCTAssertGreaterThanOrEqual(
                contrastRatio(tint, label),
                4.5,
                "Action controls need readable label contrast in \(appearanceName.rawValue)."
            )
        }
    }

    private func contrastRatio(_ first: NSColor, _ second: NSColor) -> CGFloat {
        let lighter = max(relativeLuminance(first), relativeLuminance(second))
        let darker = min(relativeLuminance(first), relativeLuminance(second))
        return (lighter + 0.05) / (darker + 0.05)
    }

    private func relativeLuminance(_ color: NSColor) -> CGFloat {
        func linear(_ value: CGFloat) -> CGFloat {
            value <= 0.04045
                ? value / 12.92
                : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent)
            + 0.7152 * linear(color.greenComponent)
            + 0.0722 * linear(color.blueComponent)
    }

    func testDevelopmentBuildIdentityReadsTheSlotFromTheBundleIdentifier() {
        XCTAssertEqual(
            DevelopmentBuildIdentity(bundleIdentifier: "world.sree.snipsnap.dev3")?.slot,
            3
        )
        XCTAssertEqual(
            DevelopmentBuildIdentity(bundleIdentifier: "org.example.fork.dev4")?.slot,
            4
        )
        XCTAssertNil(DevelopmentBuildIdentity(bundleIdentifier: "world.sree.snipsnap"))
        XCTAssertNil(DevelopmentBuildIdentity(bundleIdentifier: "world.sree.snipsnap.dev03"))
        XCTAssertNil(DevelopmentBuildIdentity(bundleIdentifier: "world.sree.snipsnap.dev0"))
        XCTAssertNil(DevelopmentBuildIdentity(bundleIdentifier: "world.sree.snipsnap.preview"))
    }

    func testDevelopmentBuildBadgePaletteLoopsThroughRainbowBlackAndWhite() {
        let tones = (1...18).compactMap {
            DevelopmentBuildIdentity(
                bundleIdentifier: "world.sree.snipsnap.dev\($0)"
            )?.badgeTone
        }

        let cycle = DevelopmentBadgeTone.allCases
        XCTAssertEqual(tones, cycle + cycle)
        XCTAssertTrue(zip(cycle, cycle.dropFirst()).allSatisfy(!=))
        XCTAssertNotEqual(cycle.last, cycle.first)
    }

    func testDevelopmentBadgeLabelsKeepContrastInBothAppearances() {
        for tone in DevelopmentBadgeTone.allCases where tone != .indigo && tone != .black {
            XCTAssertTrue(tone.usesDarkLabel(in: .light))
            XCTAssertTrue(tone.usesDarkLabel(in: .dark))
        }
        XCTAssertFalse(DevelopmentBadgeTone.indigo.usesDarkLabel(in: .light))
        XCTAssertTrue(DevelopmentBadgeTone.indigo.usesDarkLabel(in: .dark))
        XCTAssertFalse(DevelopmentBadgeTone.black.usesDarkLabel(in: .light))
        XCTAssertFalse(DevelopmentBadgeTone.black.usesDarkLabel(in: .dark))
    }

    func testUnsupportedListIconKeepsItsSavedChoiceAndVisibleIdentity() {
        let savedSymbol = "snipsnap.future-symbol"
        let list = SnipList(id: UUID(), name: "Future", systemImage: savedSymbol, position: 1)

        XCTAssertEqual(list.displayMark, .letters("F"))
        XCTAssertEqual(list.systemImage, savedSymbol)
        XCTAssertEqual(SnipList.inbox.displayMark, .icon(SnipList.inbox.systemImage))
    }

    func testListIconCatalogHasUsefulUniqueAvailableSymbols() {
        let icons = SnipListIconOptions.categories.flatMap(\.icons)

        XCTAssertTrue(SnipListIconOptions.categories.allSatisfy { !$0.icons.isEmpty })
        XCTAssertEqual(Set(icons).count, icons.count)
        let unavailableIcons = icons.filter {
            NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil
        }
        XCTAssertEqual(unavailableIcons, [])
        XCTAssertTrue(SnipListIconOptions.matches("lizard.fill", query: "dinosaur"))
        XCTAssertEqual(icons.filter { $0.contains("magnifyingglass") }, ["magnifyingglass"])
        let representativeSymbols = [
            "paperplane.fill", "flag.fill", "star.fill", "hand.thumbsup.fill", "hand.thumbsdown.fill",
            "dog.fill", "carrot.fill", "motorcycle.fill", "baseball.fill", "tshirt.fill",
            "syringe.fill", "wheelchair", "infinity.circle.fill", "arrow.triangle.branch",
            "square.3.layers.3d", "sidebar.left", "firewall.fill", "circle.dotted"
        ]
        let reviewedEmojiEquivalents = [
            "figure.gymnastics", "figure.wrestling", "figure.equestrian.sports", "figure.rower",
            "figure.waterpolo", "figure.handball", "figure.bowling", "figure.archery",
            "figure.skating", "figure.fishing", "figure.curling", "figure.lacrosse",
            "figure.table.tennis", "figure.badminton", "figure.martial.arts",
            "lifepreserver.fill", "person.text.rectangle.fill", "arrow.3.trianglepath",
            "peacesign", "hand.palm.facing.fill", "graduationcap.fill", "spoon.serving",
            "train.side.front.car", "truck.pickup.side.fill", "cloud.sun.rain.fill",
            "figure.softball", "figure.field.hockey", "l.joystick.fill",
            "suit.spade.fill", "suit.heart.fill", "suit.diamond.fill", "suit.club.fill",
            "coat.fill", "hat.widebrim.fill", "helmet.fill", "ring", "horn.fill",
            "bell.slash.fill", "battery.0percent", "door.left.hand.closed",
            "window.vertical.closed", "bubbles.and.sparkles.fill", "staroflife.fill",
            "sos.circle.fill", "r.circle.fill", "thermometer.medium"
        ]
        let missingRepresentativeSymbols = representativeSymbols.filter { !icons.contains($0) }
        let missingReviewedEmojiEquivalents = reviewedEmojiEquivalents.filter { !icons.contains($0) }
        XCTAssertEqual(missingRepresentativeSymbols, [])
        XCTAssertEqual(missingReviewedEmojiEquivalents, [])
        XCTAssertTrue(SnipListIconOptions.matches("paperplane.fill", query: "rocket"))
    }

    func testListIconBrowserShowsRecentsThenFiltersByQuery() {
        let recents = ["star.fill"]
        let idle = SnipListIconOptions.displayedCategories(query: "  ", recentIcons: recents)
        XCTAssertEqual(idle.first?.title, "Recent")
        XCTAssertEqual(idle.first?.icons, recents)
        XCTAssertEqual(idle.map(\.title), ["Recent", "Suggested"])
        // The old default symbols mean "no icon", so the picker leaves them out.
        XCTAssertTrue(SnipList.legacyDefaultIcons.isDisjoint(with: SnipListIconOptions.availableIcons))
        XCTAssertEqual(Set(idle.flatMap(\.icons)).count, idle.flatMap(\.icons).count)

        let fullCatalogResult = SnipListIconOptions.displayedCategories(query: "stethoscope.circle")
        XCTAssertTrue(fullCatalogResult.flatMap(\.icons).contains("stethoscope.circle"))
        XCTAssertGreaterThan(SnipListIconOptions.availableIcons.count, 6000)
        XCTAssertEqual(Set(SnipListIconOptions.availableIcons).count, SnipListIconOptions.availableIcons.count)

        let byKeyword = SnipListIconOptions.displayedCategories(
            query: "dinosaur",
            recentIcons: recents
        )
        XCTAssertEqual(byKeyword.map(\.title), ["Search Results"])
        XCTAssertTrue(byKeyword.first?.icons.contains("lizard.fill") == true)

        let byCategory = SnipListIconOptions.displayedCategories(
            query: "Smileys",
            recentIcons: recents
        )
        XCTAssertEqual(byCategory.map(\.title), ["Search Results"])
        XCTAssertTrue(
            SnipListIconOptions.displayedCategories(
                query: "zzzz-nope",
                recentIcons: recents
            ).isEmpty
        )
    }

    func testListSymbolAvailabilityChecksOnlyNamesWithoutReleaseMetadata() {
        var checkedNames: [String] = []
        let names = SFSymbolNames.available(
            in: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
        ) { name in
            checkedNames.append(name)
            return name != "app.grid.2x2"
        }

        XCTAssertTrue(names.contains("stethoscope.circle"))
        XCTAssertTrue(names.contains("star.fill"))
        XCTAssertFalse(names.contains("app.grid.2x2"))
        XCTAssertTrue(checkedNames.contains("app.grid.2x2"))
        XCTAssertFalse(checkedNames.contains("star.fill"))
        XCTAssertLessThan(checkedNames.count, 100)
        XCTAssertGreaterThan(names.count, 9_000)
        XCTAssertEqual(names, names.sorted())
        XCTAssertEqual(Set(names).count, names.count)
    }

    func testListSymbolAvailabilityRespectsSupportedOSReleases() {
        let initialRelease = SFSymbolNames.available(
            in: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0),
            validateUnknown: { _ in false }
        )
        let minorRelease = SFSymbolNames.available(
            in: OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0),
            validateUnknown: { _ in false }
        )
        let nextRelease = SFSymbolNames.available(
            in: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0),
            validateUnknown: { _ in false }
        )

        XCTAssertTrue(initialRelease.contains("star.fill"))
        XCTAssertFalse(initialRelease.contains("air.conditioner"))
        XCTAssertTrue(minorRelease.contains("air.conditioner"))
        XCTAssertTrue(Set(initialRelease).isSubset(of: Set(minorRelease)))
        XCTAssertTrue(Set(minorRelease).isSubset(of: Set(nextRelease)))
        XCTAssertGreaterThan(nextRelease.count, minorRelease.count)
    }
}
