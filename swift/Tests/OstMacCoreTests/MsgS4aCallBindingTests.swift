// MsgS4aCallBindingTests.swift — lane msg-s4a regression tests
// (Part 1 §4 High rows 1-3): notification binding, execution-time
// revalidation, refresh/completion serialization, inbound vs outbound
// timeouts, and dismissal-vs-termination. Pure Swift + synthetic slots —
// no core/network/hardware.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS4aCallBindingTests: XCTestCase {
    private func slot(
        id: String, dir: String = "in", state: String = "ringing",
        startedAt: UInt64 = 0
    ) -> CallInfo {
        CallInfo(
            id: id, dir: dir, peer: "8:orgid:s4a", peerName: "Ssa, Four",
            thread: "", state: state, startedAt: startedAt,
            detail: "modalities: Audio")
    }

    // MARK: - bindingMatches (finding 2)

    /// Only the ringing incoming slot's own id acts: answered (.active),
    /// outgoing, wrong-id, empty, and nil slots are all rejected, and a
    /// foreign account is rejected when the provider is wired.
    func testBindingRequiresRingingIncomingSlot() {
        let ring = slot(id: "r1")
        XCTAssertTrue(CallStore.bindingMatches(
            call: ring, phase: .inviting, expectedID: "r1"))
        XCTAssertFalse(CallStore.bindingMatches(
            call: ring, phase: .active, expectedID: "r1"),
            "an answered call must not act on a ring banner")
        XCTAssertFalse(CallStore.bindingMatches(
            call: slot(id: "o1", dir: "out", state: "placing"),
            phase: .inviting, expectedID: "o1"),
            "an outgoing placement has no ring to decline")
        XCTAssertFalse(CallStore.bindingMatches(
            call: slot(id: "o2", dir: "out", state: "connected"),
            phase: .active, expectedID: "o2"))
        XCTAssertFalse(CallStore.bindingMatches(
            call: ring, phase: .inviting, expectedID: "r2"),
            "a stale banner must never end the replacement call")
        XCTAssertFalse(CallStore.bindingMatches(
            call: ring, phase: .inviting, expectedID: ""))
        XCTAssertFalse(CallStore.bindingMatches(
            call: nil, phase: .inviting, expectedID: "r1"))
        XCTAssertFalse(CallStore.bindingMatches(
            call: ring, phase: .inviting, expectedID: "r1",
            expectedAccountID: "B", activeAccountID: "A"),
            "a banner from another account must not act here")
        XCTAssertTrue(CallStore.bindingMatches(
            call: ring, phase: .inviting, expectedID: "r1",
            expectedAccountID: "A", activeAccountID: "A"))
        // Back-compat: a banner with no account still acts (the old
        // shape), and an unwired provider skips the account check.
        XCTAssertTrue(CallStore.bindingMatches(
            call: ring, phase: .inviting, expectedID: "r1",
            expectedAccountID: "A", activeAccountID: nil))
    }

    // MARK: - commandStillBound (finding 2, execution revalidation)

    /// The queued-command gate: unbound UI ops always run; ringing
    /// actions re-check the full binding at execution; termination
    /// drops only when the slot names a different live call or account.
    func testCommandRevalidationMatrix() {
        let ring = slot(id: "r1")
        let connected = slot(id: "r1", state: "connected")
        let other = slot(id: "r9")
        let ringExp = CallStore.CallExpectation(
            id: "r1", accountID: nil, requireRinging: true)
        XCTAssertTrue(CallStore.commandStillBound(
            expectation: nil, call: other, phase: .inviting, activeAccountID: nil))
        XCTAssertTrue(CallStore.commandStillBound(
            expectation: ringExp, call: ring, phase: .inviting, activeAccountID: nil))
        XCTAssertFalse(CallStore.commandStillBound(
            expectation: ringExp, call: other, phase: .inviting, activeAccountID: nil),
            "a queued decline must not fire after a handoff")
        XCTAssertFalse(CallStore.commandStillBound(
            expectation: ringExp, call: nil, phase: .idle, activeAccountID: nil))
        XCTAssertFalse(CallStore.commandStillBound(
            expectation: ringExp, call: connected, phase: .active, activeAccountID: nil),
            "answering elsewhere must disarm the queued decline")
        let endExp = CallStore.CallExpectation(
            id: "r1", accountID: nil, requireRinging: false)
        XCTAssertTrue(CallStore.commandStillBound(
            expectation: endExp, call: connected, phase: .active, activeAccountID: nil),
            "hanging up the same call always runs")
        XCTAssertTrue(CallStore.commandStillBound(
            expectation: endExp, call: nil, phase: .idle, activeAccountID: nil),
            "ending a vanished slot is an idempotent no-op")
        XCTAssertFalse(CallStore.commandStillBound(
            expectation: endExp, call: other, phase: .inviting, activeAccountID: nil),
            "a stale leave must never end the replacement call")
        let acctExp = CallStore.CallExpectation(
            id: "r1", accountID: "B", requireRinging: false)
        XCTAssertFalse(CallStore.commandStillBound(
            expectation: acctExp, call: ring, phase: .inviting, activeAccountID: "A"))
    }

    // MARK: - dismissed slots still track truth (finding 3)

    /// A dismissed ring that connects (answered elsewhere) becomes
    /// active locally instead of sticking at ended — while the banner
    /// stays down. Dismissal is presentation, not termination.
    func testDismissedSlotAdoptsConnectedTruth() {
        let box = SlotBox(current: slot(id: "d1"))
        let s = CallStore()
        s.statusFetcher = { box.current }
        s.refresh()
        XCTAssertTrue(TestWait.spinUntil { s.phase == .inviting })
        s.dismiss()
        XCTAssertEqual(s.phase, .ended)
        box.current = slot(id: "d1", state: "connected")
        s.refresh()
        XCTAssertTrue(TestWait.spinUntil { s.phase == .active })
        XCTAssertFalse(s.bannerVisible, "the banner stays down for a dismissed id")
    }

    // MARK: - outbound timeout split (finding 3)

    /// An outgoing placement that outlives the place budget retires as a
    /// failed placement — surfaced error, no missed-call count — while an
    /// incoming ring of the same age is still ringing.
    func testOutgoingTimeoutIsNotAMissedCall() {
        let t = Date().timeIntervalSince1970
        let box = SlotBox(current: slot(
            id: "o1", dir: "out", state: "placing",
            startedAt: UInt64(t - 31)))
        let s = CallStore()
        s.statusFetcher = { box.current }
        s.refresh()
        // Already past the 30s place budget: the overdue placement
        // retires inside the adopting refresh, with no 45s wait.
        XCTAssertTrue(TestWait.spinUntil { s.phase == .ended })
        XCTAssertEqual(s.timeouts, 0, "a failed placement is not a missed call")
        XCTAssertNotNil(s.error)

        let t2 = Date().timeIntervalSince1970
        box.current = slot(id: "i1", startedAt: UInt64(t2))
        s.refresh()
        XCTAssertTrue(TestWait.spinUntil { s.call?.id == "i1" })
        s.checkTimeout(now: t2)
        XCTAssertEqual(s.phase, .inviting, "a fresh ring is still ringing")
    }

    // MARK: - refresh/completion serialization (finding 2)

    /// A refresh whose read started before a command completion landed is
    /// discarded in favor of a fresh read: the stale pre-command snapshot
    /// never overwrites the completion's truth.
    func testStaleRefreshLosesToCommandCompletion() {
        let blocking = BlockingFetch(
            stale: slot(id: "stale-1", dir: "out", state: "placing"))
        blocking.current = nil
        let s = CallStore()
        s.statusFetcher = blocking.fetch
        s.refresh() // fetch 1 blocks holding the pre-command snapshot
        XCTAssertTrue(TestWait.spinUntil { blocking.count == 1 })
        // A command completes while the read is in flight (headless: the
        // end FFI fails fast, but the completion still lands first).
        s.end()
        XCTAssertTrue(TestWait.spinUntil { s.error != nil })
        blocking.gate.signal() // release the stale snapshot
        XCTAssertTrue(
            TestWait.spinUntil { blocking.count >= 2 },
            "stale read is dropped and re-read")
        XCTAssertNil(s.call, "the stale placing slot must not resurrect")
        XCTAssertEqual(s.phase, .idle)
    }

    // MARK: - mute serialization pin (finding 1, already-fixed guard)

    /// Rapid mute toggles serialize behind one chain: the newest request
    /// always wins, so a slow unmute can never land after the release.
    func testMuteChainKeepsNewestIntent() {
        let gate = DispatchSemaphore(value: 0)
        let live = CallStore()
        live.statusFetcher = { nil }
        live.mutePerformer = { on in
            gate.wait()
            return MuteResult(ok: true, muted: on)
        }
        live.setMuted(false) // slow unmute starts first...
        live.setMuted(true) // ...then the restore queues behind it
        gate.signal()
        gate.signal()
        XCTAssertTrue(TestWait.spinUntil { live.muted })
    }
}

/// Locked current-slot box for injected `statusFetcher` closures.
final class SlotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CallInfo?

    init(current: CallInfo?) { value = current }

    var current: CallInfo? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }
}

/// First fetch blocks, then returns a fixed stale snapshot; later fetches
/// return the live box value. Models a slow poll racing a completion.
final class BlockingFetch: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let stale: CallInfo
    var current: CallInfo?
    let gate = DispatchSemaphore(value: 0)

    init(stale: CallInfo) { self.stale = stale }

    func fetch() -> CallInfo? {
        lock.lock()
        calls += 1
        let n = calls
        let cur = current
        lock.unlock()
        if n == 1 {
            gate.wait()
            return stale
        }
        return cur
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}
