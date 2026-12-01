// ReviewVid1Tests.swift — lane review-vid1 regression tests (V1–V4,
// calls/audio/video + screen sharing). Synthetic data only: injected
// slot fetchers, seeded clocks, the demo store — no core/network.
// Each test fails against the unfixed code and passes post-fix.
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewVid1Tests: XCTestCase {
    /// Deadline-bounded poll for store state. The fetch runs on a
    /// detached thread, so this waits on the condition, not a yield count.
    private func spinUntil(
        _ done: @MainActor @escaping () -> Bool, timeout: TimeInterval = 10
    ) async {
        let end = Date().addingTimeInterval(timeout)
        while !(done()) {
            if Date() > end { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func ringing(id: String, startedAt: UInt64) -> CallInfo {
        CallInfo(
            id: id, dir: "in", peer: "8:orgid:vid1", peerName: "Vid, One",
            thread: "", state: "ringing", startedAt: startedAt,
            detail: "modalities: Audio")
    }

    private func live(id: String) -> CallInfo {
        CallInfo(
            id: id, dir: "out", peer: "8:orgid:vid1", peerName: "Vid, One",
            thread: "19:vid1@thread.v2", state: "connected",
            startedAt: 1, liveMedia: true)
    }

    // MARK: - V1: timeout arms once; overdue expires now, exactly once

    /// An unchanged ringing slot polled continuously expires exactly
    /// once: re-adopting it must not reschedule a full window.
    func testContinuouslyPolledRingExpiresExactlyOnce() async {
        let store = CallStore()
        let now = Date().timeIntervalSince1970
        let ring = ringing(id: "v1-ring", startedAt: UInt64(now - 50))
        store.statusFetcher = { ring }
        // The slot is already overdue: continuous polling expires it now
        // instead of arming another full window.
        store.refresh()
        store.refresh()
        store.refresh()
        await spinUntil({ store.phase == .ended })
        XCTAssertEqual(store.phase, .ended)
        XCTAssertEqual(store.timeouts, 1)
        // Further polls and timeout checks never double-count, and the
        // slot (server truth) is untouched.
        store.refresh()
        await spinUntil({ !store.isRefreshInflight })
        store.checkTimeout(now: now + 1000)
        store.checkTimeout(now: now + 1000)
        XCTAssertEqual(store.timeouts, 1)
        XCTAssertEqual(store.phase, .ended)
        XCTAssertNotNil(store.call)
    }

    /// Undated rings (startedAt == 0) expire from first-observed time.
    func testUndatedRingExpiresFromFirstObserved() async {
        let store = CallStore()
        let ring = ringing(id: "v1-undated", startedAt: 0)
        store.statusFetcher = { ring }
        store.refresh()
        await spinUntil({ store.call?.id == "v1-undated" })
        XCTAssertEqual(store.phase, .inviting)
        let t0 = Date().timeIntervalSince1970
        store.checkTimeout(now: t0 + 30)
        XCTAssertEqual(store.phase, .inviting)
        store.checkTimeout(now: t0 + 60)
        XCTAssertEqual(store.phase, .ended)
        XCTAssertEqual(store.timeouts, 1)
    }

    // MARK: - V2: errors preserve; nil is terminal truth; stale ends die

    /// A failed observation preserves the slot, phase and history.
    func testFetchErrorPreservesLiveSlot() async {
        let store = CallStore()
        let slot = live(id: "v2-live")
        store.statusFetcher = { slot }
        store.refresh()
        await spinUntil({ store.call?.id == "v2-live" })
        XCTAssertEqual(store.phase, .active)
        store.statusFetcher = { throw CoreCallError.failed("boom") }
        store.refresh()
        await spinUntil({ !store.isRefreshInflight })
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.call?.id, "v2-live")
        XCTAssertEqual(store.phase, .active)
    }

    /// An authoritative nil after .active ends the phase — never a live
    /// phase with no call.
    func testAuthoritativeNilAfterActiveEndsPhase() async {
        let store = CallStore()
        let slot = live(id: "v2-gone")
        store.statusFetcher = { slot }
        store.refresh()
        await spinUntil({ store.call?.id == "v2-gone" })
        XCTAssertEqual(store.phase, .active)
        store.statusFetcher = { nil }
        store.refresh()
        await spinUntil({ store.call == nil })
        XCTAssertNil(store.call)
        XCTAssertEqual(store.phase, .ended)
    }

    /// A stale terminal for another call never ends the current one —
    /// but the matching end still does.
    func testStaleEndNeverEndsCurrentCall() async {
        let store = CallStore()
        let now = Date().timeIntervalSince1970
        let ring = ringing(id: "v2-ring", startedAt: UInt64(now))
        store.statusFetcher = { ring }
        store.refresh()
        await spinUntil({ store.phase == .inviting })
        // Synchronous assert: the follow-up refresh has not landed yet,
        // so any phase move here is the stale end's own doing.
        store.ingest(CallEvent(kind: "end", callID: "other-call"))
        XCTAssertEqual(store.phase, .inviting)
        XCTAssertEqual(store.call?.id, "v2-ring")
        await spinUntil({ !store.isRefreshInflight })
        XCTAssertEqual(store.phase, .inviting)
        store.ingest(CallEvent(kind: "end", callID: "v2-ring"))
        await spinUntil({ store.phase == .ended })
        XCTAssertEqual(store.phase, .ended)
    }

    // MARK: - V3: reserve, count and commit rules

    /// Placing reserves inviting synchronously, before the FFI lands.
    func testPlaceReservesInvitingImmediately() {
        let store = CallStore()
        store.statusFetcher = { nil }
        store.place(threadID: "")
        XCTAssertEqual(store.phase, .inviting)
    }

    /// A failed video-accept commits nothing: no accepted id, no count.
    func testFailedVideoAcceptCommitsNothing() async {
        let store = CallStore()
        let now = Date().timeIntervalSince1970
        let ring = ringing(id: "v3-ring", startedAt: UInt64(now))
        store.statusFetcher = { ring }
        store.refresh()
        await spinUntil({ store.call?.id == "v3-ring" })
        XCTAssertNil(store.videoAcceptedCallID)
        // Headless core has no incoming call: the accept fails.
        store.acceptLiveVideo()
        await spinUntil({ store.error != nil })
        XCTAssertNil(store.videoAcceptedCallID)
        XCTAssertEqual(store.accepts, 0)
    }

    // MARK: - V4: stop revokes first and clears the preview

    /// Stop on an idle model revokes the send permit and clears the
    /// preview immediately — even though beginStop refuses idle.
    func testStopRevokesPermitAndClearsPreview() {
        let m = ScreenShareModel()
        m.setLiveSend(true)
        XCTAssertTrue(m.liveSend)
        m.stop()
        XCTAssertFalse(m.liveSend)
        XCTAssertNil(m.preview)
        XCTAssertEqual(m.phase, .idle)
    }
}
