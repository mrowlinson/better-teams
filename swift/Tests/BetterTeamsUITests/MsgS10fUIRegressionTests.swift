// MsgS10fUIRegressionTests — message.md Part 1 §10 findings 3, 5, 7, 8,
// 11, 12 (UI side): exact truncation, Gregorian strict dates, catalog
// validation, shortcut row identity + notes, search targets, help prose,
// topic fallback, log redaction, fixture resets.
import XCTest

@testable import BetterTeamsUI
@testable import OstMacCore

@MainActor
final class MsgS10fUIRegressionTests: XCTestCase {
    // MARK: finding 5 — exact 60-character truncation

    func testTruncatedKeepsExactlySixty() {
        let sixty = String(repeating: "x", count: 60)
        XCTAssertEqual(StatusMessageSection.truncated(sixty), sixty)
    }

    func testTruncatedClipsSixtyOneToFiftyNinePlusEllipsis() {
        let over = String(repeating: "y", count: 61)
        XCTAssertEqual(StatusMessageSection.truncated(over), String(repeating: "y", count: 59) + "…")
        XCTAssertEqual(StatusMessageSection.truncated("short"), "short")
    }

    // MARK: finding 11 — Gregorian strict wire dates

    func testDueDateRejectsImpossibleComponents() {
        XCTAssertNil(ToDoFormat.dueDate("2026-13-01T10:00:00"))
        XCTAssertNil(ToDoFormat.dueDate("2026-00-10T10:00:00"))
        XCTAssertNil(ToDoFormat.dueDate("2026-02-30T10:00:00"))
        XCTAssertNil(ToDoFormat.dueDate("2027-02-29T10:00:00"))
        XCTAssertNil(ToDoFormat.dueDate("2026-04-31T10:00:00"))
        XCTAssertNil(ToDoFormat.dueDate("junk"))
        XCTAssertNil(ToDoFormat.dueDate(nil))
    }

    func testDueDateAcceptsRealDates() {
        XCTAssertNotNil(ToDoFormat.dueDate("2024-02-29T10:00:00"))
        XCTAssertNotNil(ToDoFormat.dueDate("2026-09-23T10:00:00.0000000"))
    }

    // MARK: finding 8 — catalog validation

    func testCatalogHasNoDuplicatesOrTies() {
        XCTAssertEqual(CommandCatalog.validate(), [])
    }

    // MARK: findings 7 + 8 — shortcut row identity and notes

    func testShortcutRowIDsAreCommandIDs() {
        let catalogIDs = Set(CommandCatalog.all.map(\.id.rawValue))
        var seen = Set<String>()
        for section in HelpContent.shortcutSections() {
            for row in section.rows {
                XCTAssertTrue(catalogIDs.contains(row.id), "row id \(row.id) is a command id")
                XCTAssertTrue(seen.insert(row.id).inserted, "duplicate row id: \(row.id)")
            }
        }
    }

    func testReplyRowCarriesItsNote() {
        var found: ShortcutRow?
        for section in HelpContent.shortcutSections() {
            for row in section.rows where row.id == "message.reply" { found = row }
        }
        let reply = try? XCTUnwrap(found, "Reply row exists")
        XCTAssertTrue(reply?.note?.contains("⌥⌘R") == true)
    }

    // MARK: finding 7 — search targets and help prose

    func testPresenceStatusSearchesNotifications() {
        XCTAssertEqual(SettingsSearch.matching("presence status").map(\.pane), ["notifications"])
        XCTAssertEqual(SettingsSearch.matching("presence").map(\.pane), ["notifications"])
        XCTAssertEqual(SettingsSearch.matching("").count, 9)
    }

    func testHelpProseMatchesCommands() {
        let bodies = HelpContent.topics.flatMap { $0.sections.flatMap { [$0.body] + $0.bullets } }
        XCTAssertTrue(
            bodies.contains { $0.contains("⌥⇧⌘N") },
            "New Meeting prose carries the ⌘ key")
        XCTAssertFalse(
            bodies.contains { $0.contains("New Meeting (⌥⇧N)") },
            "no Command-less New Meeting prose")
        XCTAssertTrue(
            bodies.contains { $0.contains("Edit ▸ Speech") },
            "Read Aloud points at Edit ▸ Speech")
        XCTAssertFalse(
            bodies.contains { $0.contains("from the Conversation menu") && $0.contains("Read Aloud") },
            "no stale Read Aloud location")
    }

    func testInvalidHelpTopicFallsBack() {
        let first = HelpContent.topics.first?.id ?? "start"
        XCTAssertEqual(HelpWindowController.validatedTopic("nope"), first)
        XCTAssertEqual(HelpWindowController.validatedTopic(nil), first)
        XCTAssertEqual(HelpWindowController.validatedTopic("calls"), "calls")
    }

    // MARK: finding 3 — log redaction

    func testRedactedMasksSecrets() {
        XCTAssertEqual(
            LogsFolder.redacted("auth Bearer abcDEF123._~-+/= ok"),
            "auth Bearer [redacted] ok")
        XCTAssertEqual(
            LogsFolder.redacted("got access_token=sekret; next"),
            "got access_token=[redacted]; next")
        XCTAssertEqual(
            LogsFolder.redacted("plain line, nothing secret"),
            "plain line, nothing secret")
    }

    // MARK: finding 1 — harness reuse resets

    func testResetFixturesClearsOneShotGlobals() {
        CardDemo.expandShowCards = true
        AIPane.demoAvailability = .available
        EvidenceHarness.resetFixtures()
        XCTAssertFalse(CardDemo.expandShowCards)
        XCTAssertNil(AIPane.demoAvailability)
    }

    func testRelativeClockResetRestoresLive() {
        RelativeClock.shared.pin(Date(timeIntervalSince1970: 1_000_000))
        XCTAssertEqual(RelativeClock.shared.now, Date(timeIntervalSince1970: 1_000_000))
        RelativeClock.shared.reset()
        XCTAssertLessThan(abs(RelativeClock.shared.now.timeIntervalSinceNow), 10)
    }
}
