// CatchUpReviewAI1Tests.swift — review-ai1 lane: I1/I2/I3 regression
// tests using only pre-existing API (so they also build pre-fix).
import XCTest

@testable import OstMacCore

/// Transport that holds every call until released (deterministic
/// in-flight overlap without timing flakes).
private final class AI1LatchTransport: CatchUpTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _prompts: [String] = []
    private var _release = false
    let stub: String

    init(stub: String) { self.stub = stub }

    var prompts: [String] {
        lock.lock(); defer { lock.unlock() }; return _prompts
    }

    var release: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _release }
        set { lock.lock(); defer { lock.unlock() }; _release = newValue }
    }

    func complete(baseURL _: String, apiKey _: String, model _: String, prompt: String) async throws -> String {
        lock.lock(); _prompts.append(prompt); lock.unlock()
        while !release { try await Task.sleep(for: .milliseconds(10)) }
        return stub
    }
}

/// Transport that sleeps (cancellation surfaces at the digest's guards).
private final class AI1SleepTransport: CatchUpTransport, @unchecked Sendable {
    func complete(baseURL _: String, apiKey _: String, model _: String, prompt _: String) async throws -> String {
        try await Task.sleep(for: .seconds(3))
        return "SUMMARY: x"
    }
}

@MainActor
final class CatchUpReviewAI1Tests: XCTestCase {
    private let fixedNow = ISO8601DateFormatter().date(from: "2026-09-28T12:00:00Z")!
    private let iso = ISO8601DateFormatter()

    private func msg(_ id: String, hoursAgo: Double, _ text: String) -> ChatMessage {
        ChatMessage(id: id, sender: "Tom Becker",
                    timestamp: iso.string(from: fixedNow.addingTimeInterval(-hoursAgo * 3600)),
                    content: text)
    }

    private func signal(_ id: String, hoursAgo: Double, _ text: String) -> [ChatMessage] {
        [msg(id, hoursAgo: hoursAgo, text)]
    }

    private func store(defaults: UserDefaults, transport: (any CatchUpTransport)? = nil,
                       cliTransport: (any CatchUpTransport)? = nil,
                       onDeviceTransport: (any CatchUpTransport)? = nil) -> CatchUpStore
    {
        // S9 (main): direct-provider execution tests run behind the
        // hidden deprecated-providers key (the gate under test).
        defaults.set(true, forKey: CatchUp.deprecatedProvidersKey)
        return CatchUpStore(transport: transport, cliTransport: cliTransport, onDeviceTransport: onDeviceTransport,
                            defaults: defaults, keyStore: CatchUpMemoryKeyStore())
    }

    private func digest(_ t: any CatchUpTransport, mode: @escaping () -> CatchUpMode = { .onClick },
                        defaults: UserDefaults? = nil) -> CatchUpDigestStore
    {
        let d = CatchUpDigestStore(transport: t, mode: mode, conditions: { (false, .nominal) },
                                   observeSystem: false, defaults: defaults ?? MemoryDefaults())
        d.debounce = .seconds(3600)
        d.fillDelay = .seconds(3600)
        d.ownerDisplayName = { "Test Owner" }
        let at = fixedNow
        d.now = { at }
        return d
    }

    // MARK: - I1

    func testResetRetiresInFlightRun() async {
        let latch = AI1LatchTransport(stub: "LATE SUMMARY")
        let defaults = MemoryDefaults()
        let s = store(defaults: defaults, transport: latch)
        s.adopt(CatchUpConfig(provider: .openAICompatible, enabled: true, apiKey: "k"))
        let run = Task { await s.summarize(messages: signal("m1", hoursAgo: 1, "Deploy plan for the Atlas service is ready for review")) }
        for _ in 0 ..< 200 {
            if !latch.prompts.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(latch.prompts.isEmpty, "run must be in flight before reset")
        s.reset()
        latch.release = true
        await run.value
        XCTAssertEqual(s.state, .idle, "a reset run must publish nothing (dismissed summary reappears pre-fix)")
    }

    func testProviderSwitchMidAwaitDoesNotPoisonOnDeviceCache() async {
        let latch = AI1LatchTransport(stub: "REMOTE SUMMARY")
        let od = CatchUpCannedTransport(stub: "ON DEVICE SUMMARY")
        let defaults = MemoryDefaults()
        let s = store(defaults: defaults, transport: latch, onDeviceTransport: od)
        s.adopt(CatchUpConfig(provider: .openAICompatible, enabled: true, apiKey: "k"))
        let body = signal("m1", hoursAgo: 1, "Deploy plan for the Atlas service is ready for review")
        let run = Task { await s.summarize(messages: body, chatID: "c1") }
        for _ in 0 ..< 200 {
            if !latch.prompts.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(latch.prompts.isEmpty)
        s.selectProvider(.onDevice)
        latch.release = true
        await run.value
        s.adopt(CatchUpConfig(provider: .onDevice, enabled: true))
        await s.summarize(messages: body, chatID: "c1")
        XCTAssertEqual(od.prompts.count, 1, "remote answer frozen pre-switch must not seed the on-device cache")
    }

    func testPeriodWithoutFilterFailsFast() async {
        let t = CatchUpCannedTransport(stub: "SHOULD NOT APPEAR")
        let defaults = MemoryDefaults()
        let s = store(defaults: defaults, transport: t)
        s.adopt(CatchUpConfig(provider: .openAICompatible, enabled: true, apiKey: "k"))
        await s.summarize(messages: signal("m1", hoursAgo: 1, "Deploy plan for the Atlas service is ready for review"),
                          chatID: "c1", period: .day, filter: nil)
        XCTAssertTrue(t.prompts.isEmpty, "a period without its context must not run unbounded")
        if case .failed = s.state {} else {
            XCTFail("expected .failed, got \(s.state)")
        }
    }

    func testResetClearsOnDeviceCache() async {
        let od = CatchUpCannedTransport(stub: "SUMMARY: x")
        let defaults = MemoryDefaults()
        let s = store(defaults: defaults, onDeviceTransport: od)
        s.adopt(CatchUpConfig(provider: .onDevice, enabled: true))
        let body = signal("m1", hoursAgo: 1, "Deploy plan for the Atlas service is ready for review")
        await s.summarize(messages: body, chatID: "c1")
        XCTAssertEqual(od.prompts.count, 1)
        s.reset()
        await s.summarize(messages: body, chatID: "c1")
        XCTAssertEqual(od.prompts.count, 2, "reset must invalidate the on-device cache")
    }

    func testPeriodTextsAreBounded() async {
        let t = CatchUpCannedTransport(stub: "SUMMARY: x")
        let defaults = MemoryDefaults()
        let s = store(defaults: defaults, transport: t)
        s.adopt(CatchUpConfig(provider: .openAICompatible, enabled: true, apiKey: "k"))
        let at = fixedNow
        for i in 0 ..< 45 {
            let ctx = CatchUpFilterContext(now: at)
            await s.summarize(messages: [msg("m\(i)", hoursAgo: 1, "Deploy plan \(i) for the Atlas service is ready for review")],
                              chatID: "c\(i)", period: .day, filter: ctx)
        }
        let ctx = CatchUpFilterContext(now: at)
        await s.summarize(messages: [msg("m0b", hoursAgo: 0.5, "Follow-up review for the Atlas service deploy plan")],
                          chatID: "c0", period: .day, filter: ctx)
        XCTAssertNil(s.previousText, "the oldest per-period text must age out of the bounded cache")
    }

    // MARK: - I2

    func testModeOffDuringCycleSetsNoStaleFlags() async {
        var mode: CatchUpMode = .onClick
        let d = digest(AI1SleepTransport(), mode: { mode })
        d.ingest(chatID: "c1", chatName: "One",
                 messages: signal("m1", hoursAgo: 1, "Deploy plan for the Atlas service is ready for review"))
        let cycle = Task { await d.runCycle(userInitiated: true) }
        for _ in 0 ..< 200 {
            if d.working != nil { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(d.working, "c1", "cycle must be inside model work before the mode change")
        mode = .off
        d.modeChanged(.off)
        await cycle.value
        XCTAssertTrue(d.entries.isEmpty)
        XCTAssertFalse(d.hasRunOnce, "a cancelled cycle must not mark the run complete")
        XCTAssertTrue(d.filledPeriods.isEmpty, "a cancelled cycle must not mark the period filled")
        XCTAssertEqual(d.summariesRun, 0)
        XCTAssertNil(d.working)
    }

    func testFailedAttemptDoesNotSuppressManualRetry() async {
        struct Boom: Error {}
        let t = CatchUpCannedTransport(stub: "SUMMARY: x", failure: Boom())
        let d = digest(t)
        d.ingest(chatID: "c1", chatName: "One",
                 messages: signal("m1", hoursAgo: 1, "Deploy plan for the Atlas service is ready for review"))
        await d.runCycle(userInitiated: true)
        XCTAssertTrue(d.entries.isEmpty)
        XCTAssertNotNil(d.lastError)
        t.failure = nil
        await d.runCycle(userInitiated: true)
        XCTAssertEqual(t.prompts.count, 2, "the failed input stays unsummarized, so retry re-runs it")
        XCTAssertEqual(d.entries.count, 1)
    }

    // MARK: - I3

    func testFutureMessagesNeverEnterAPeriod() {
        let past = msg("past", hoursAgo: 1, "Deploy plan for the Atlas service is ready for review")
        let future = ChatMessage(id: "future", sender: "Tom Becker",
                                 timestamp: iso.string(from: fixedNow.addingTimeInterval(3600)),
                                 content: "Deploy plan for the Atlas service is ready for review")
        let unparseable = ChatMessage(id: "bad", sender: "Tom Becker", timestamp: "not-a-date",
                                      content: "Deploy plan for the Atlas service is ready for review")
        let kept = CatchUpBound.messages([past, future, unparseable], period: .day, now: fixedNow)
        XCTAssertEqual(kept.map(\.id), ["past"])
    }

    func testEditedPrefixForcesFullReRead() async {
        let t = CatchUpCannedTransport(stub: "SUMMARY: x")
        let d = digest(t)
        d.ingest(chatID: "c1", chatName: "One",
                 messages: signal("m1", hoursAgo: 2, "Deploy plan for the Atlas service is ready for review"))
        await d.runCycle(userInitiated: true)
        XCTAssertEqual(t.prompts.count, 1)
        XCTAssertFalse(t.prompts[0].contains("Current catch-up"))
        d.ingest(chatID: "c1", chatName: "One", messages: [
            msg("m1", hoursAgo: 2, "Deploy plan for the Atlas service is ready for review and needs sign-off"),
            msg("m2", hoursAgo: 0.5, "Build for the Atlas service passed"),
        ])
        await d.runCycle(userInitiated: true)
        XCTAssertEqual(t.prompts.count, 2)
        XCTAssertFalse(t.prompts[1].contains("Current catch-up"),
                       "an edited prefix must fully re-read, never fold onto the stale summary")
    }

    func testFeedbackDismissalMarksConversationDirty() async {
        let t = CatchUpCannedTransport(stub: "SUMMARY: x")
        let d = digest(t)
        d.ingest(chatID: "c1", chatName: "One",
                 messages: signal("m1", hoursAgo: 1, "Deploy plan for the Atlas service is ready for review"))
        await d.runCycle(userInitiated: true)
        XCTAssertEqual(t.prompts.count, 1)
        d.feedback.dismiss("Weekly metrics dashboard refreshed for marketing", chatID: "c1")
        await d.runCycle(userInitiated: true)
        XCTAssertEqual(t.prompts.count, 2, "a changed dismissal set refines differently, so it must re-run")
    }

}
