// PrivacyEnforcementTests.swift — S3: privacy prefs enforced at the
// last write, not just in the UI.
//
// Automatic senders (view-driven receipts + their retries, scheduled
// and truth-driven presence sets) write nothing when the matching
// toggle is off — including a retry already queued when the toggle
// flips. Explicit "Mark as read" still sends (the owner's intent,
// disclosed in the Privacy settings text).
import XCTest

@testable import OstMacCore

@MainActor
final class PrivacyEnforcementTests: XCTestCase {
    private let chat = "19:privacy@thread.v2"
    private let open = ReadViewGate(
        isOpen: true, windowActive: true, atLatest: true, loaded: true)

    private func privacyDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test-priv-enf-\(UUID().uuidString)") ?? .standard
    }

    private func msg(_ id: String) -> ChatMessage {
        ChatMessage(
            id: id, sender: "Emma Clark", timestamp: "", content: "hi",
            clientMessageID: nil)
    }

    private func sync(
        _ w: FlakyPropertyWriter, delayNs: UInt64 = 0
    ) -> ReadSync {
        let s = ReadSync(writer: w.writer, now: { 1_760_000_000_999 })
        s.retryDelayNs = delayNs
        return s
    }

    private func settle(_ done: @escaping () -> Bool) async {
        await TestWait.until { done() }
    }

    // MARK: - automatic receipts gated

    func testViewedSendsNothingWhenReceiptsOff() async {
        let w = FlakyPropertyWriter()
        let s = sync(w)
        let p = PrivacyStore(defaults: privacyDefaults())
        p.sendReadReceipts = false
        s.privacy = p
        let task = s.viewed(
            chatID: chat, messages: [msg("1760000000001")], gate: open)
        XCTAssertNil(task, "a gated view schedules no send")
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(w.attempts, 0)
    }

    func testViewedSendsNormallyWhenReceiptsOn() async {
        let w = FlakyPropertyWriter()
        let s = sync(w)
        s.privacy = PrivacyStore(defaults: privacyDefaults())
        let task = s.viewed(
            chatID: chat, messages: [msg("1760000000001")], gate: open)
        XCTAssertNotNil(task)
        await settle { w.attempts >= 1 }
        XCTAssertEqual(w.horizons.count, 1)
    }

    func testRetryQueuedThenToggleOffSendsNothing() async {
        // The first attempt fails, queueing a retry 300 ms out; the
        // toggle flips before it fires — zero further PUTs.
        let w = FlakyPropertyWriter()
        w.failHorizon = { _ in true }
        let s = sync(w, delayNs: 300_000_000)
        let p = PrivacyStore(defaults: privacyDefaults())
        s.privacy = p
        _ = s.viewed(
            chatID: chat, messages: [msg("1760000000001")], gate: open)
        await settle { w.attempts >= 1 }
        p.sendReadReceipts = false
        try? await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(
            w.attempts, 1,
            "a retry queued when the toggle flips sends nothing")
        XCTAssertEqual(w.puts.count, 0)
    }

    func testRetryQueuedThenGhostOnSendsNothing() async {
        // Same shape through the ghost gate: the retry path rechecks it.
        let w = FlakyPropertyWriter()
        w.failHorizon = { _ in true }
        let s = sync(w, delayNs: 300_000_000)
        let g = GhostStore(defaults: privacyDefaults())
        s.ghost = g
        _ = s.viewed(
            chatID: chat, messages: [msg("1760000000001")], gate: open)
        await settle { w.attempts >= 1 }
        g.master = true
        g.suppressReceipts = true
        try? await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(
            w.attempts, 1, "a queued retry rechecks ghost before writing")
        XCTAssertEqual(w.puts.count, 0)
    }

    func testExplicitMarkReadStillSendsWhenReceiptsOff() async throws {
        // Explicit intent bypasses the automatic-only gate (disclosed in
        // the Privacy settings text).
        let w = FlakyPropertyWriter()
        let s = sync(w)
        let p = PrivacyStore(defaults: privacyDefaults())
        p.sendReadReceipts = false
        s.privacy = p
        try await s.markRead(chatID: chat, lastMessageMs: 1_760_000_001_000)
        XCTAssertEqual(w.horizons.count, 1)
    }

    // MARK: - presence gates at the last write

    func testScheduleFireHoldsWhenBroadcastOff() async {
        let log = PrivSetLog()
        let presence = PresenceStore()
        let store = PresenceScheduleStore(
            defaults: privacyDefaults(),
            setFetcher: { want in
                log.append(want)
                return PresenceResponse(
                    ok: true, availability: "Busy", activity: "Busy")
            },
            presence: presence)
        let p = PrivacyStore(defaults: privacyDefaults())
        p.broadcastPresence = false
        store.privacy = p
        store.enabled = true
        store.entries = [PrivacyEnforcementTests.workEntry()]
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 9
        comps.day = 25
        comps.hour = 10
        store.tick(now: cal.date(from: comps)!, calendar: cal)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(
            log.count, 0,
            "a scheduled set with broadcast off writes nothing")
        XCTAssertNil(store.lastSetAt)
        // Re-enable: the window fires (held, never skipped).
        p.broadcastPresence = true
        store.tick(now: cal.date(from: comps)!, calendar: cal)
        await TestWait.until { log.count >= 1 }
        XCTAssertEqual(log.values, ["busy"])
    }

    func testTruthLockHoldsWriteWhenBroadcastOff() async {
        let log = PrivSetLog()
        let presence = PresenceStore()
        let truth = PresenceTruthStore(
            defaults: privacyDefaults(),
            setFetcher: { want in
                log.append(want)
                return PresenceResponse(
                    ok: true, availability: "Busy", activity: "Busy")
            },
            presence: presence)
        truth.idleProvider = { 0 }
        let p = PrivacyStore(defaults: privacyDefaults())
        p.broadcastPresence = false
        truth.privacy = p
        // A timed manual lock: recorded (the user's will persists) but
        // the write holds — and the lock tick re-asserts nothing.
        truth.lock(status: .busy, duration: .oneHour, now: Date())
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(
            log.count, 0,
            "a manual lock with broadcast off writes nothing")
        XCTAssertNotNil(truth.lock, "the lock itself still records")
        truth.tick(now: Date())
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(log.count, 0, "no re-assert while broadcast is off")
    }

    func testPresenceSetStillGatedEndToEnd() async {
        // PresenceStore.set keeps its existing gate (no regression).
        let log = PrivSetLog()
        let store = PresenceStore(setFetcher: { want in
            log.append(want)
            return PresenceResponse(
                ok: true, availability: "Busy", activity: "Busy")
        })
        let p = PrivacyStore(defaults: privacyDefaults())
        p.broadcastPresence = false
        store.privacy = p
        store.set(status: .busy)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(log.count, 0)
    }

    // MARK: - helpers

    static func workEntry(
        status: PresenceStatus = .busy
    ) -> PresenceScheduleEntry {
        PresenceScheduleEntry(
            window: QuietHoursWindow(
                enabled: true, startMinutes: 9 * 60,
                endMinutes: 17 * 60),
            status: status)
    }
}

private final class PrivSetLog: @unchecked Sendable {
    private let lock = NSLock()
    private var wants: [String] = []

    func append(_ w: String) {
        lock.lock()
        defer { lock.unlock() }
        wants.append(w)
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return wants
    }

    var count: Int { values.count }
}
