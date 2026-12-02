// MsgS10fCoreRegressionTests — message.md Part 1 §10 findings 5, 6, 11, 13
// (core side): stable quiet-window IDs, exact truncation inputs, Gregorian
// strict wire dates, 64-bit-safe counters, shared format caches, monotonic
// dwell clock, OOO save completion, visible-pick validation.
import Foundation
import XCTest
@testable import OstMacCore

final class MsgS10fCoreRegressionTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for s in suites { UserDefaults.standard.removePersistentDomain(forName: s) }
        super.tearDown()
    }

    private func isolatedDefaults() -> UserDefaults {
        let s = "test-msgs10f-\(UUID().uuidString)"
        suites.append(s)
        return UserDefaults(suiteName: s) ?? .standard
    }

    @MainActor
    private func quietStore() -> QuietHoursStore {
        QuietHoursStore(defaults: isolatedDefaults())
    }

    // MARK: finding 6 — stable quiet-window identity

    func testWindowsHaveStableDistinctIDs() {
        let a = QuietHoursWindow()
        let b = QuietHoursWindow()
        XCTAssertNotEqual(a.id, b.id)
    }

    func testWindowEqualityIgnoresID() {
        let a = QuietHoursWindow(enabled: true, startMinutes: 60, endMinutes: 120, days: [2])
        var b = a
        b.id = UUID()
        XCTAssertEqual(a, b)
    }

    func testWindowsDecodePreIDPayloads() throws {
        // Persisted data written before the id existed still loads.
        let old = #"{"enabled":true,"startMinutes":60,"endMinutes":120,"days":[2]}"#
        let w = try JSONDecoder().decode(QuietHoursWindow.self, from: Data(old.utf8))
        XCTAssertTrue(w.enabled)
        XCTAssertEqual(w.startMinutes, 60)
    }

    func testWindowsRoundTripKeepsID() throws {
        let w = QuietHoursWindow(enabled: true)
        let back = try JSONDecoder().decode(
            QuietHoursWindow.self, from: try JSONEncoder().encode(w))
        XCTAssertEqual(back.id, w.id)
        XCTAssertEqual(back, w)
    }

    @MainActor
    func testRemoveWindowByIDKeepsSurvivorIdentity() {
        let store = quietStore()
        let base = store.windows.count // the seeded window #1
        XCTAssertTrue(store.addWindow(QuietHoursWindow(enabled: true, startMinutes: 60, endMinutes: 120, days: [2])))
        XCTAssertTrue(store.addWindow(QuietHoursWindow(enabled: true, startMinutes: 180, endMinutes: 240, days: [3])))
        XCTAssertTrue(store.addWindow(QuietHoursWindow(enabled: true, startMinutes: 300, endMinutes: 360, days: [4])))
        let survivor = store.windows[base + 2]
        XCTAssertEqual(survivor.startMinutes, 300)
        // Delete the middle window (array-offset identity would re-target
        // the survivor's editor at the deleted row's offset).
        store.removeWindow(id: store.windows[base + 1].id)
        XCTAssertEqual(store.windows.count, base + 2)
        XCTAssertTrue(store.windows.contains(where: { $0.id == survivor.id }))
        XCTAssertEqual(store.windows.first(where: { $0.id == survivor.id })?.startMinutes, 300)
    }

    @MainActor
    func testRemoveWindowByUnknownIDIsNoOp() {
        let store = quietStore()
        XCTAssertTrue(store.addWindow(QuietHoursWindow()))
        let n = store.windows.count
        store.removeWindow(id: UUID())
        XCTAssertEqual(store.windows.count, n)
    }

    @MainActor
    func testRemoveFirstWindowKeepsPinAndID() {
        let store = quietStore()
        let first = store.windows[0]
        store.removeWindow(id: first.id)
        XCTAssertEqual(store.windows[0].id, first.id)
        XCTAssertEqual(store.windows[0], QuietHoursWindow())
    }

    // MARK: finding 13 — 64-bit-safe counters

    func testDurationLabelMatchesPins() {
        XCTAssertEqual(CallRecord.durationLabel(0), "0:00")
        XCTAssertEqual(CallRecord.durationLabel(43), "0:43")
        XCTAssertEqual(CallRecord.durationLabel(754), "12:34")
        XCTAssertEqual(CallRecord.durationLabel(3723), "1:02:03")
    }

    func testDurationLabelHugeHours() {
        // 2^31 hours: %d would print -2147483648 (32-bit reinterpret).
        let h = UInt64(1) << 31
        XCTAssertEqual(CallRecord.durationLabel(h * 3600), "2147483648:00:00")
    }

    func testAvSummaryHugeCounts() {
        let frames = 1 << 40
        XCTAssertEqual(AvSummary.tone(frames: frames, msecs: 1500), "1.5s · 1099511627776 frames")
        let stats = CameraStats(
            ok: true, running: true, width: 0, height: 0, fps_want: 0,
            frames: 1 << 35, dropped: 1 << 33, fps_actual: 1.5, last_bytes: 0)
        XCTAssertEqual(
            AvSummary.cameraStats(stats), "34359738368 frames · 1.5 fps · 8589934592 dropped")
    }

    func testAvSummaryPinsUnchanged() {
        XCTAssertEqual(AvSummary.tone(frames: 30, msecs: 1500), "1.5s · 30 frames")
    }

    // MARK: finding 13 — previewTime(date:) parity

    func testPreviewTimeDateMatchesString() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_788_000_000)
        let iso = ISO8601DateFormatter()
        for offset in [0, 3_600, 86_400, 3 * 86_400, 30 * 86_400] {
            let date = now.addingTimeInterval(-Double(offset))
            XCTAssertEqual(
                ChatListFormat.previewTime(date: date, now: now, calendar: cal),
                ChatListFormat.previewTime(iso.string(from: date), now: now, calendar: cal),
                "offset \(offset)")
        }
    }

    // MARK: finding 13 — monotonic dwell clock

    func testMonotonicNowTracksUptime() {
        let a = ActivityBadgeDwell.monotonicNow().timeIntervalSinceReferenceDate
        let u = ProcessInfo.processInfo.systemUptime
        XCTAssertLessThan(abs(a - u), 5)
    }

    // MARK: finding 5 — OOO save completion

    @MainActor
    func testSaveCallsOnSavedOnSuccess() {
        let store = OutOfOfficeStore(client: oooClient(OOOStubHTTP()))
        let done = expectation(description: "onSaved")
        store.save(.off) { done.fulfill() }
        waitForExpectations(timeout: 5)
    }

    @MainActor
    func testSaveSkipsOnSavedOnRejection() {
        // Partial bounds are rejected with no network (validationError).
        let store = OutOfOfficeStore(client: oooClient(OOOStubHTTP()))
        var fired = false
        let bad = OutOfOfficeSetting(
            enabled: true, start: Date(), end: nil, message: "m",
            external: .none)
        XCTAssertNotNil(bad.validationError)
        store.save(bad) { fired = true }
        // Rejection is synchronous: no Task runs, no completion fires.
        XCTAssertFalse(fired)
        XCTAssertNotNil(store.error)
    }

    // MARK: finding 12 — visible-pick validation

    func testVisiblePick() {
        let chats = [
            ChatItem(chatId: "a", name: "Ava"),
            ChatItem(chatId: "b", name: "Ben"),
        ]
        XCTAssertEqual(ChatListFormat.visiblePick("a", in: chats), "a")
        XCTAssertNil(ChatListFormat.visiblePick("zzz", in: chats))
        XCTAssertNil(ChatListFormat.visiblePick(nil, in: chats))
        XCTAssertNil(ChatListFormat.visiblePick("a", in: []))
    }
}
