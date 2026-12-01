// CatchUpReviewS8ATests.swift — msg-s8a lane: §8 rows 1–3 regression
// tests (synthetic fixtures only, no network/accounts/keychain).
import XCTest

@testable import OstMacCore

/// Transport that sleeps (cancellation-aware) and records whether the
/// sleep was cancelled — proves cycle cancellation reaches the worker.
private final class S8ACancelTransport: CatchUpTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _entered = false
    private var _cancelled = false

    var entered: Bool {
        lock.lock(); defer { lock.unlock() }; return _entered
    }

    var cancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return _cancelled
    }

    func complete(baseURL _: String, apiKey _: String, model _: String, prompt _: String) async throws -> String {
        lock.lock(); _entered = true; lock.unlock()
        do {
            try await Task.sleep(for: .seconds(5))
        } catch {
            lock.lock(); _cancelled = true; lock.unlock()
            throw error
        }
        return "SUMMARY: x"
    }
}

@MainActor
final class CatchUpReviewS8ATests: XCTestCase {
    private let fixedNow = ISO8601DateFormatter().date(from: "2026-09-28T12:00:00Z")!

    private func msg(_ id: String, raw: String? = nil, content: String = "status update on the release") -> ChatMessage {
        ChatMessage(id: id, sender: "Ava Stone", timestamp: "2026-09-28T09:00:\(id.suffix(2))Z",
                    content: content, raw: raw)
    }

    private func digest(_ t: any CatchUpTransport, mode: @escaping () -> CatchUpMode,
                        lowPower: BindingBox<Bool>? = nil, observeSystem: Bool = false) -> CatchUpDigestStore
    {
        let box = lowPower
        let d = CatchUpDigestStore(transport: t, mode: mode,
                                   conditions: { (box?.value ?? false, .nominal) },
                                   observeSystem: observeSystem, defaults: MemoryDefaults())
        d.debounce = .seconds(3600)
        d.fillDelay = .seconds(3600)
        d.ownerDisplayName = { "Jordan Fox" }
        let at = fixedNow
        d.now = { at }
        return d
    }

    // MARK: - Row 3: edited-out mentions clear on re-flag

    func testEditedMentionRemovedOnReingest() {
        let t = CatchUpCannedTransport(stub: "SUMMARY: x")
        let d = digest(t, mode: { .alwaysUpToDate })
        d.ingest(chatID: "c1", chatName: "One",
                 messages: [msg("01", raw: #"<p><at id="0">Everyone</at> standup moved</p>"#)])
        XCTAssertEqual(d.mentions.map(\.messageID), ["01"], "mention flags on arrival")
        // Same message edited: the mention entity is gone.
        d.ingest(chatID: "c1", chatName: "One",
                 messages: [msg("01", raw: "<p>standup moved</p>")])
        XCTAssertTrue(d.mentions.isEmpty, "edited-out mention must clear on re-flag, not stick")
    }

    // MARK: - Row 1: ActionItems session destroy drops the cache

    func testActionItemsInvalidateDropsCache() async {
        let runner = OnDeviceMockRunner(stub: "- Ship the picker — Megan Harper [0:43]")
        let transport = OnDeviceCatchUpTransport(runner: runner, availability: { .available })
        let s = ActionItemsStore(transport: transport)
        let thread = [ChatMessage(id: "m1", sender: "Ava Lindqvist", timestamp: "t",
                                  content: "Megan, can you ship the picker by Friday?")]
        await s.extractFromMessages(thread, chatID: "c1", accountID: "A")
        XCTAssertEqual(runner.calls.count, 1)
        await s.extractFromMessages(thread, chatID: "c1", accountID: "A")
        XCTAssertEqual(runner.calls.count, 1, "same source replays the cache")
        s.reset()
        await s.extractFromMessages(thread, chatID: "c1", accountID: "A")
        XCTAssertEqual(runner.calls.count, 1, "view-reset keeps the cache")
        s.invalidateForAccountChange()
        if case .idle = s.state {} else {
            XCTFail("invalidate must idle the store, got \(s.state)")
        }
        await s.extractFromMessages(thread, chatID: "c1", accountID: "A")
        XCTAssertEqual(runner.calls.count, 2, "session destroy drops the cache")
    }

    // MARK: - Row 2: thermal pause stops the in-flight auto cycle

    func testThermalPauseStopsAutoCycle() async {
        let box = BindingBox(value: false)
        let t = S8ACancelTransport()
        let d = digest(t, mode: { .alwaysUpToDate }, lowPower: box, observeSystem: true)
        d.debounce = .milliseconds(50)
        d.ingest(chatID: "c1", chatName: "One", messages: [msg("01")])
        // The debounced auto cycle starts through launch (owns cycleTask).
        let entered = await TestWait.until { t.entered }
        XCTAssertTrue(entered, "auto cycle must reach the worker")
        // Thermal onset mid-flight: the auto cycle stops, promptly.
        box.value = true
        NotificationCenter.default.post(name: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil)
        let settled = await TestWait.until(ceiling: 30) { t.cancelled || !d.entries.isEmpty }
        XCTAssertTrue(settled, "cycle must settle (cancel pre-run vs publish pre-fix)")
        XCTAssertTrue(t.cancelled, "pause must cancel the worker, not let it finish")
        XCTAssertTrue(d.entries.isEmpty, "cancelled cycle publishes nothing")
        XCTAssertNil(d.working, "cancelled cycle parks its UI slot")
    }
}

/// Shared mutable flag for closures that cannot capture a var (Sendable).
private final class BindingBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(value: T) { _value = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
    }
}
