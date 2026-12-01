// CatchUpReviewAI1BackfillTests.swift — review-ai1 lane: I2 backfill
// coverage/cursor/completion (needs the new BackfillResult API).
import XCTest

@testable import OstMacCore

@MainActor
final class CatchUpReviewAI1BackfillTests: XCTestCase {
    private let fixedNow = ISO8601DateFormatter().date(from: "2026-09-28T12:00:00Z")!
    private let iso = ISO8601DateFormatter()

    private func msg(_ id: String, hoursAgo: Double, _ text: String) -> ChatMessage {
        ChatMessage(id: id, sender: "Tom Becker",
                    timestamp: iso.string(from: fixedNow.addingTimeInterval(-hoursAgo * 3600)),
                    content: text)
    }

    private func digest(_ t: any CatchUpTransport, mode: @escaping () -> CatchUpMode = { .onClick }) -> CatchUpDigestStore {
        let d = CatchUpDigestStore(transport: t, mode: mode, conditions: { (false, .nominal) },
                                   observeSystem: false, defaults: MemoryDefaults())
        d.debounce = .seconds(3600)
        d.fillDelay = .seconds(3600)
        d.ownerDisplayName = { "Test Owner" }
        let at = fixedNow
        d.now = { at }
        return d
    }

    func testBackfillWhileOffMergesNothing() async {
        let t = CatchUpCannedTransport(stub: "SUMMARY: x")
        var mode: CatchUpMode = .onClick
        let d = digest(t, mode: { mode })
        var calls = 0
        d.backfill = { _, _ in
            calls += 1
            mode = .off // the user turns Catch Up off while pages are in flight
            return CatchUpBackfillResult(
                messages: [self.msg("old", hoursAgo: 9 * 24, "Contract for the Orion vendor is signed")],
                complete: true)
        }
        d.select(.twoWeeks)
        d.ingest(chatID: "c1", chatName: "One",
                 messages: [msg("n", hoursAgo: 1, "Release branch is cut for the Atlas service")])
        await d.runCycle(userInitiated: true)
        mode = .onClick
        d.modeChanged(.onClick)
        d.ingest(chatID: "c1", chatName: "One",
                 messages: [msg("n", hoursAgo: 1, "Release branch is cut for the Atlas service")])
        await d.runCycle(userInitiated: true)
        XCTAssertEqual(calls, 2, "the Off-window page must not count as coverage")
    }

    func testIncompleteBackfillPagesAgain() async {
        let t = CatchUpCannedTransport(stub: "SUMMARY: x")
        let d = digest(t)
        var calls = 0
        d.backfill = { _, _ in
            calls += 1
            return CatchUpBackfillResult(
                messages: [self.msg("old", hoursAgo: 9 * 24, "Contract for the Orion vendor is signed")],
                complete: false)
        }
        d.select(.twoWeeks)
        d.ingest(chatID: "c1", chatName: "One",
                 messages: [msg("n", hoursAgo: 1, "Release branch is cut for the Atlas service")])
        await d.runCycle(userInitiated: true)
        XCTAssertEqual(d.entries.count, 1)
        d.ingest(chatID: "c1", chatName: "One",
                 messages: [msg("n2", hoursAgo: 0.5, "Build for the Atlas service passed")])
        await d.runCycle(userInitiated: true)
        XCTAssertEqual(calls, 2, "a truncated read must not assert completeness")
    }

    func testThreadsAreBounded() async {
        let t = CatchUpCannedTransport(stub: "SUMMARY: x")
        let d = digest(t)
        for i in 0 ..< 105 {
            d.ingest(chatID: "c\(i)", chatName: "Chat \(i)",
                     messages: [msg("m\(i)", hoursAgo: 1, "Deploy plan \(i) for the Atlas service is ready for review")])
        }
        for _ in 0 ..< 15 {
            if d.pending == 0 { break }
            await d.runCycle(userInitiated: true)
        }
        XCTAssertEqual(d.pending, 0)
        XCTAssertLessThanOrEqual(d.entries.count, CatchUpDigestStore.maxThreads)
    }

    func testPruneDropsMessagesOlderThanLongestPeriod() async {
        let t = CatchUpCannedTransport(stub: "SUMMARY: x")
        var clock = fixedNow
        let d = digest(t)
        d.now = { clock }
        d.ingest(chatID: "c1", chatName: "One",
                 messages: [msg("m1", hoursAgo: 13 * 24, "Contract for the Orion vendor is signed")])
        await d.runCycle(userInitiated: true)
        XCTAssertGreaterThan(d.storedMessageCount(chatID: "c1"), 0)
        clock = fixedNow.addingTimeInterval(2 * 24 * 3600)
        d.ingest(chatID: "c2", chatName: "Two",
                 messages: [msg("n", hoursAgo: 1, "Deploy plan for the Atlas service is ready for review")])
        await d.runCycle(userInitiated: true)
        XCTAssertEqual(d.storedMessageCount(chatID: "c1"), 0, "time advance must age stored input out")
    }
}
