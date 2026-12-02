// MsgS9cBehaviorTests.swift — lane msg-s9c: regression pins for the
// message.md Part 1 §9 findings. Stable-API behavior tests: each FAILS
// on the pre-fix tree and passes post-fix.
import Foundation
import XCTest

@testable import BetterTeamsUI
@testable import OstMacCore

@MainActor
final class MsgS9cBehaviorTests: XCTestCase {
    // MARK: - F2: Recap.merge one-to-one consumption

    private static func rec(_ id: String, _ name: String, created: String? = nil,
                            drive: String? = nil) -> RecordingItem {
        RecordingItem(id: id, name: name, drive_id: drive, created: created)
    }

    private static func tr(_ id: String, _ name: String, created: String? = nil,
                           drive: String? = nil) -> TranscriptItem {
        TranscriptItem(id: id, name: name, drive_id: drive, created: created)
    }

    func testMergeConsumesEachTranscriptOnce() {
        // Two recordings, one stem, one transcript: exactly one row
        // carries it; the other recording stands alone.
        let recs = [Self.rec("r1", "Sync.mp4"), Self.rec("r2", "Sync.mp4")]
        let trs = [Self.tr("t1", "Sync.vtt")]
        let rows = Recap.merge(recordings: recs, transcripts: trs)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.filter { $0.transcript?.id == "t1" }.count, 1,
                       "one stem transcript must not repeat on every recording")
        XCTAssertEqual(rows.filter { $0.transcript == nil }.count, 1)
    }

    func testMergePairsByNearestTime() {
        // Same stem, distinct instants: nearest created wins, not list order.
        let recs = [Self.rec("r1", "Sync.mp4", created: "2026-01-05T10:00:00Z"),
                    Self.rec("r2", "Sync.mp4", created: "2026-01-09T10:00:00Z")]
        let trs = [Self.tr("tX", "Sync.vtt", created: "2026-01-09T10:05:00Z"),
                   Self.tr("tY", "Sync.vtt", created: "2026-01-05T10:05:00Z")]
        let rows = Recap.merge(recordings: recs, transcripts: trs)
        XCTAssertEqual(rows.first { $0.recording?.id == "r1" }?.transcript?.id, "tY")
        XCTAssertEqual(rows.first { $0.recording?.id == "r2" }?.transcript?.id, "tX")
    }

    func testMergePrefersDriveIdentityOverTime() {
        // Same stem: a transcript from the recording's own drive wins
        // over a nearer-timestamped one from elsewhere.
        let recs = [Self.rec("r1", "Sync.mp4", created: "2026-01-05T10:00:00Z", drive: "d1")]
        let trs = [Self.tr("tNear", "Sync.vtt", created: "2026-01-05T10:01:00Z", drive: "d2"),
                   Self.tr("tOwn", "Sync.vtt", created: "2026-01-20T10:00:00Z", drive: "d1")]
        let rows = Recap.merge(recordings: recs, transcripts: trs)
        XCTAssertEqual(rows.first { $0.recording?.id == "r1" }?.transcript?.id, "tOwn")
        XCTAssertEqual(rows.filter { $0.transcript?.id == "tNear" }.count, 1,
                       "the nearer but foreign-drive transcript stands alone")
    }

    // MARK: - F2: withMeetingChats disambiguation

    private static func row(_ id: String, _ title: String, date: String? = nil) -> Recap {
        Recap(id: id, title: title, recording: nil, transcript: nil,
              date: date.flatMap { PlannerFormat.dueDate($0) })
    }

    private static func meeting(_ id: String, _ name: String, at: String?) -> ChatItem {
        ChatItem(chatId: id, name: name, is_group: false, last_message_time: at)
    }

    func testWithMeetingChatsDeclinesAmbiguousMatches() {
        // Two undated drive recaps, one same-title meeting chat, no time
        // or identity to choose by: no claim; the chat gets its own row.
        let recaps = [Self.row("r1", "Weekly Sync"), Self.row("r2", "Weekly Sync")]
        let chats = [Self.meeting("19:meeting_a@thread.v2", "Weekly Sync", at: nil)]
        let rows = Recap.withMeetingChats(recaps, chats: chats)
        XCTAssertTrue(rows.filter { $0.threadID == "19:meeting_a@thread.v2" }
            .allSatisfy { $0.id == "19:meeting_a@thread.v2" },
            "ambiguous fallback must not attach another meeting's files")
        XCTAssertEqual(rows.filter { $0.id == "r1" }.first?.threadID, nil)
        XCTAssertEqual(rows.filter { $0.id == "r2" }.first?.threadID, nil)
    }

    func testWithMeetingChatsClaimsNearestDate() {
        let recaps = [Self.row("rFar", "Weekly Sync", date: "2026-09-01T10:00:00Z"),
                      Self.row("rNear", "Weekly Sync", date: "2026-09-10T10:00:00Z")]
        let chats = [Self.meeting("19:meeting_a@thread.v2", "Weekly Sync",
                                  at: "2026-09-09T10:00:00Z")]
        let rows = Recap.withMeetingChats(recaps, chats: chats)
        XCTAssertEqual(rows.first { $0.id == "rNear" }?.threadID, "19:meeting_a@thread.v2")
        XCTAssertNil(rows.first { $0.id == "rFar" }?.threadID)
        XCTAssertFalse(rows.contains { $0.id == "19:meeting_a@thread.v2" },
                       "a claimed chat must not also get its own row")
    }

    // MARK: - F4: active cue with overlap

    func testCurrentCuePrefersMostRecentStillActive() {
        let cues = [TranscriptCue(id: 0, speaker: "A", startMs: 0, endMs: 100, text: "a"),
                    TranscriptCue(id: 1, speaker: "B", startMs: 50, endMs: 60, text: "b")]
        XCTAssertEqual(TranscriptPlayhead.currentCueID(cues, at: 55), 1)
        XCTAssertEqual(TranscriptPlayhead.currentCueID(cues, at: 70), 0,
                       "the earlier cue is still active; the ended one is not current")
        XCTAssertNil(TranscriptPlayhead.currentCueID(cues, at: 100))
    }

    // MARK: - F5: evidence states independent of live data

    func testEmptyForcedStateShowsNoLiveMessages() {
        if case .chat = CopilotPaneState.resolve(forced: .empty) {
            XCTFail("evidence .empty must not resolve to the live chat state")
        }
    }

    // MARK: - F8: full unique IDs + session-entry pinning

    func testAddWebLinkUsesFullUniqueID() {
        let lib = AppsLibrary(accountKey: "demo")
        guard let app = lib.addWebLink(name: "T", url: "https://example.invalid/t") else {
            return XCTFail("weblink must be accepted")
        }
        XCTAssertTrue(app.id.hasPrefix("wl."))
        let suffix = String(app.id.dropFirst(3))
        XCTAssertGreaterThanOrEqual(suffix.count, 32, "web link IDs must be full unique IDs")
        XCTAssertNotNil(UUID(uuidString: suffix), "web link ID suffix must be UUID form")
    }

    func testSessionOnlyEntriesDoNotPersistAsPins() {
        let app = FrameApp(id: "doc.abc123", label: "D", symbol: "doc.text",
                           source: .webLink,
                           launch: .direct(URL(string: "https://example.invalid/d")!))
        FrameAppDirectory.register([app])
        defer { FrameAppDirectory.remove(app.id) }
        let rail = RailModel(accountKey: "msg-s9c-test", persist: false)
        rail.pin(.web(app.id))
        XCTAssertTrue(rail.pinned.isEmpty,
                      "session-only document entries must not persist as pins")
        let kept = FrameApp(id: "wl.kept", label: "K", symbol: "link",
                            source: .webLink,
                            launch: .direct(URL(string: "https://example.invalid/k")!))
        FrameAppDirectory.register([kept])
        defer { FrameAppDirectory.remove(kept.id) }
        rail.pin(.web(kept.id))
        XCTAssertEqual(rail.pinned, [.web(kept.id)])
    }

    // MARK: - F9: render path does no disk I/O; memory bounded

    nonisolated static let tinyPNG: Data = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!

    func testImageServesMemoryOnly() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msg-s9c-\(UUID().uuidString)", isDirectory: true)
        let url = URL(string: "https://example.invalid/i.png")!
        let first = AppIconCache(directory: dir, fetch: { _ in Self.tinyPNG })
        await first.load(url)
        XCTAssertNotNil(first.image(url))
        let second = AppIconCache(directory: dir, fetch: { _ in
            XCTFail("render path must not fetch; disk must not be read in image()")
            return nil
        })
        XCTAssertNil(second.image(url), "image() must serve memory only, never disk")
        await second.load(url)
        XCTAssertNotNil(second.image(url), "explicit load faults the disk entry back in")
    }

    func testMemoryCacheEvictsOldest() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msg-s9c-\(UUID().uuidString)", isDirectory: true)
        let cache = AppIconCache(directory: dir, fetch: { _ in Self.tinyPNG })
        let first = URL(string: "https://example.invalid/first.png")!
        await cache.load(first)
        for i in 0 ..< 300 {
            await cache.load(URL(string: "https://example.invalid/\(i).png")!)
        }
        XCTAssertNil(cache.image(first), "memory cache must be bounded (oldest evicted)")
    }
}
