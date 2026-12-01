// MsgS4bCoreRegressionTests.swift — lane msg-s4b (§4 High rows 4+7,
// OstMacCore side): capture legs serialize (no concurrent start/stop
// per leg), and the live-send / effect-publication generation gates
// decide correctly.
import XCTest
@testable import OstMacCore

@MainActor
final class MsgS4bCoreRegressionTests: XCTestCase {
    private func connectedSlot() -> CallInfo {
        CallInfo(id: "c1", dir: "out", peer: "p", thread: "19:t@thread.v2",
                 state: "connected", connectedAt: 1_790_553_600)
    }

    /// Row 4: rapid record start→stop runs through one serialized chain —
    /// never two concurrent FFIs for the same leg, and the newest request
    /// still lands last (stop wins).
    func testCaptureLegsSerializeStartStop() async throws {
        let store = CallStore(demo: false)
        let slot = connectedSlot()
        store.statusFetcher = { slot }
        let order = LockedBox<[String]>([])
        let active = LockedBox(0)
        let maxActive = LockedBox(0)
        store.captureStartPerformer = { _ in
            let n = active.mutate { v -> Int in v += 1; return v }
            maxActive.mutate { m in m = max(m, n) }
            Thread.sleep(forTimeInterval: 0.3) // force overlap if unchained
            active.mutate { v in v -= 1 }
            order.mutate { $0.append("start") }
        }
        store.captureStopPerformer = { _ in
            let n = active.mutate { v -> Int in v += 1; return v }
            maxActive.mutate { m in m = max(m, n) }
            active.mutate { v in v -= 1 }
            order.mutate { $0.append("stop") }
        }
        // Adopt the connected slot first (refresh is the only slot reader).
        store.refresh()
        var adopted = false
        for _ in 0 ..< 200 {
            try await Task.sleep(nanoseconds: 25_000_000)
            if store.call?.id == "c1" { adopted = true; break }
        }
        XCTAssertTrue(adopted, "connected slot must be adopted before driving legs")
        store.setRecording(true)
        store.setRecording(false)
        var done = false
        for _ in 0 ..< 200 {
            try await Task.sleep(nanoseconds: 25_000_000)
            if order.value.count == 2 { done = true; break }
        }
        XCTAssertTrue(done, "both serialized legs must land")
        XCTAssertEqual(order.value, ["start", "stop"], "newest request runs last")
        XCTAssertEqual(maxActive.value, 1, "no concurrent start/stop for the leg")
        XCTAssertNil(store.controlsError)
    }

    /// Row 4: with no connected leg the request is refused up front and
    /// no FFI runs (the toolbar/menu gate mirrors this refusal).
    func testCaptureRefusedBeforeConnection() async throws {
        let store = CallStore(demo: false)
        store.statusFetcher = {
            CallInfo(id: "c1", dir: "out", peer: "p", thread: "19:t@thread.v2", state: "placing")
        }
        let ran = LockedBox(false)
        store.captureStartPerformer = { _ in ran.mutate { $0 = true } }
        store.setRecording(true)
        // The refusal is synchronous; the chained task never enqueues an FFI.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(ran.value, "no FFI before connection")
        XCTAssertNotNil(store.controlsError)
    }

    /// Row 7: an encoded live batch may enter the send queue only while
    /// live send is still on AND no reset happened mid-encode.
    func testMayPushLiveSend() {
        XCTAssertTrue(CameraCapture.mayPushLiveSend(flagOn: true, epoch: 3, currentEpoch: 3))
        XCTAssertFalse(CameraCapture.mayPushLiveSend(flagOn: false, epoch: 3, currentEpoch: 3),
                       "permit revoked mid-encode drops the batch")
        XCTAssertFalse(CameraCapture.mayPushLiveSend(flagOn: true, epoch: 3, currentEpoch: 4),
                       "reset mid-encode drops the batch")
        XCTAssertFalse(CameraCapture.mayPushLiveSend(flagOn: false, epoch: 3, currentEpoch: 4))
    }

    /// Row 7: a finished effect pass may publish only when its config
    /// generation is current and the effect is still on.
    func testMayPublishEffect() {
        XCTAssertTrue(CameraCapture.mayPublishEffect(configVersion: 5, currentVersion: 5, effectOn: true))
        XCTAssertFalse(CameraCapture.mayPublishEffect(configVersion: 5, currentVersion: 6, effectOn: true),
                       "superseded effect set drops the stale frame")
        XCTAssertFalse(CameraCapture.mayPublishEffect(configVersion: 5, currentVersion: 5, effectOn: false),
                       "effect turned off mid-pass never publishes")
    }
}
