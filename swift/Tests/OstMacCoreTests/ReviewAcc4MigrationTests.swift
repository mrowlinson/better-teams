// ReviewAcc4MigrationTests.swift — A12: the versioned live-fixture
// migration (known keys + identity fields only, backed up, run-once).
//
// Root cause pins: the generic scrub dropped a whole array element
// when ANY nested string resembled a demo id (a `demo-plan` template
// title deleted real rows) and missed the exact `demo` root + the
// churn meeting id. Every test fails on the unfixed behavior.
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewAcc4MigrationTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "test-acc4-migration-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func rowsData(_ rows: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: rows, options: [.fragmentsAllowed])
    }

    /// Identity predicate: fixture ids match (including the exact
    /// `demo` root and the churn id the shape check misses); free
    /// text never matches.
    func testIsIdentityFixture() {
        for id in ["demo", "demo-2", "demo-chan-general",
                   "mention:demo-showcase:sc-1",
                   DemoData.churnMeetingID]
        {
            XCTAssertTrue(DemoFixture.isIdentityFixture(id), id)
        }
        for text in ["", "19:abc@thread.v2", "demo-day notes",
                     "demo-plan review", "Conversation", "ta.demo-app"]
        {
            XCTAssertFalse(DemoFixture.isIdentityFixture(text), text)
        }
    }

    /// Rows drop by identity chatID only: real rows survive even when
    /// their text names a demo plan; unknown keys are never touched.
    func testMigrateDropsRowsByIdentityFieldOnly() throws {
        let real: [[String: Any]] = [
            ["chatID": "19:abc@thread.v2", "chatName": "Live A", "snippet": "review this"],
            ["chatID": "19:xyz@thread.v2", "chatName": "demo-plan", "snippet": "the demo-plan template"],
        ]
        let fixture: [[String: Any]] = [
            ["chatID": "demo-9", "chatName": "Should Go", "snippet": "demo-plan"],
            ["chatID": "demo", "chatName": "Root", "snippet": "x"],
            ["chatID": DemoData.churnMeetingID, "chatName": "Churn", "snippet": "y"],
            // No identity field at all: preserved (identity fields only).
            ["chatName": "demo-9", "snippet": "demo-2"],
        ]
        defaults.set(try rowsData(real + fixture), forKey: ActivityStore.defaultsKey)
        defaults.set("demo-2", forKey: "unrelated.keep")

        let touched = DemoFixture.migrateLiveFixtures(defaults)

        XCTAssertEqual(touched, [ActivityStore.defaultsKey])
        let out = try XCTUnwrap(defaults.data(forKey: ActivityStore.defaultsKey))
        let kept = try XCTUnwrap(JSONSerialization.jsonObject(with: out) as? [[String: Any]])
        XCTAssertEqual(kept.count, 3)
        XCTAssertTrue(kept.contains { ($0["chatID"] as? String) == "19:abc@thread.v2" })
        XCTAssertTrue(kept.contains { ($0["chatName"] as? String) == "demo-plan" },
                      "a demo-plan title on a real thread must survive")
        XCTAssertEqual(defaults.string(forKey: "unrelated.keep"), "demo-2",
                       "unknown keys are never touched")
    }

    /// Bare ids, pin arrays, and nav paths migrate; backups + version
    /// stamp make the run recoverable and run-once.
    func testMigrateBarePinsNavBackupAndRunOnce() throws {
        defaults.set("demo", forKey: "selectedChatID")
        defaults.set(["19:abc@thread.v2", "demo-2", DemoData.churnMeetingID],
                     forKey: UserPinStore.defaultsKey)
        let nav: [String: Any] = [
            "selection": ["chat": ["path": ["19:abc@thread.v2", "mention:demo-showcase:sc-1"]]],
            "section": "chat",
        ]
        defaults.set(
            try JSONSerialization.data(withJSONObject: nav, options: [.fragmentsAllowed]),
            forKey: "bt.nav.acct1")

        let touched = DemoFixture.migrateLiveFixtures(defaults)

        XCTAssertEqual(
            Set(touched),
            ["selectedChatID", UserPinStore.defaultsKey, "bt.nav.acct1"])
        XCTAssertNil(defaults.object(forKey: "selectedChatID"),
                     "exact demo root is a fixture id")
        XCTAssertEqual(
            defaults.stringArray(forKey: UserPinStore.defaultsKey),
            ["19:abc@thread.v2"])
        let navOut = try XCTUnwrap(defaults.data(forKey: "bt.nav.acct1"))
        let navKept = try XCTUnwrap(
            JSONSerialization.jsonObject(with: navOut) as? [String: Any])
        let sel = try XCTUnwrap(navKept["selection"] as? [String: Any])
        let chat = try XCTUnwrap(sel["chat"] as? [String: Any])
        XCTAssertEqual(chat["path"] as? [String], ["19:abc@thread.v2"])
        XCTAssertEqual(navKept["section"] as? String, "chat")
        // Recoverable: every rewritten key kept its pre-migration value.
        XCTAssertNotNil(
            defaults.object(forKey: DemoFixture.backupKey(for: "selectedChatID")))
        XCTAssertNotNil(
            defaults.object(forKey: DemoFixture.backupKey(for: UserPinStore.defaultsKey)))
        XCTAssertNotNil(
            defaults.object(forKey: DemoFixture.backupKey(for: "bt.nav.acct1")))
        // Run-once: the version stamp suppresses repeat work.
        XCTAssertEqual(
            defaults.integer(forKey: DemoFixture.migrationVersionKey),
            DemoFixture.liveFixtureMigrationVersion)
        XCTAssertEqual(DemoFixture.migrateLiveFixtures(defaults), [])
    }

    /// Saved-message rows drop by identity chatID only.
    func testMigrateSavedRowsByIdentityChatID() throws {
        let live = SavedMessage(
            chatID: "19:abc@thread.v2", messageID: "m1", sender: "A",
            preview: "p", content: "demo-plan", timestamp: "t", savedAt: 1)
        let fixture = SavedMessage(
            chatID: "demo-7", messageID: "m2", sender: "B",
            preview: "q", content: "c", timestamp: "t", savedAt: 2)
        defaults.set(
            try XCTUnwrap(SavedMessages.encode([live, fixture])),
            forKey: SavedMessages.defaultsKey)

        XCTAssertEqual(
            DemoFixture.migrateLiveFixtures(defaults), [SavedMessages.defaultsKey])
        let out = try XCTUnwrap(defaults.data(forKey: SavedMessages.defaultsKey))
        let kept = SavedMessages.decode(out)
        XCTAssertEqual(kept.map(\.chatID), ["19:abc@thread.v2"])
        XCTAssertEqual(kept.first?.content, "demo-plan",
                       "unrelated text on a real row must survive")
    }
}
