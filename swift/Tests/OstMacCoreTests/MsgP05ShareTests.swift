// MsgP05ShareTests.swift — lane msg-p05 P2-B10 regression tests.
// Stop Sharing is a send barrier scoped to the call/run identity: stale
// bring-up failures, completions, and frames must not disturb the new run,
// and teardown stops only its owner's run. Headless: SCK bring-up cannot
// run in tests, so the run-scoped guards are driven through the model's
// `adoptRunForTest` seam (same bind path as the picker adopt). SCK-only
// paths (post-encode re-check, async stop completion) are covered by
// construction + the green suite; see REPORT.md.
import CoreGraphics
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP05ShareTests: XCTestCase {
    /// P2-B10: a stale bring-up failure must not disturb the new run —
    /// no sink kill, no permit revoke, no session failure. (Pre-fix the
    /// catch-all `noteStartFailed` did all three to whatever run was new.)
    func testStaleBringUpFailureKeepsNewRun() {
        let m = ScreenShareModel()
        guard let a = m.adoptRunForTest() else { return XCTFail("no run A") }
        m.setLiveSend(true)
        m.stop()
        XCTAssertEqual(m.phase, .idle)
        guard let b = m.adoptRunForTest() else { return XCTFail("no run B") }
        XCTAssertNotEqual(a.run, b.run)
        m.setLiveSend(true)

        // The stale bring-up failure from run A lands during run B.
        m.noteStartFailed(NSError(domain: "msg-p05", code: 1), run: a.run, sink: a.sink)
        XCTAssertEqual(m.phase, .starting, "stale failure must not fail the new run")
        XCTAssertTrue(m.liveSend, "stale failure must not revoke the new run's permit")

        // The new run's own failure still fails it.
        m.noteStartFailed(NSError(domain: "msg-p05", code: 2), run: b.run, sink: b.sink)
        XCTAssertEqual(m.phase, .failed)
        XCTAssertFalse(m.liveSend)
    }

    /// P2-B10: teardown stops only the run its owner started. Another
    /// call's pending or live run is left alone; our own run (even
    /// pre-live) stops.
    func testTeardownStopsOnlyOwnedRun() {
        let m = ScreenShareModel()
        let ownerA = NSObject()
        let ownerB = NSObject()
        guard m.adoptRunForTest(owner: ownerA) != nil else { return XCTFail("no run") }
        XCTAssertTrue(m.currentOwner === ownerA)

        m.stopIfOwned(by: ownerB)
        XCTAssertEqual(m.phase, .starting, "another owner's stop must not touch this run")
        XCTAssertTrue(m.currentOwner === ownerA)

        m.stopIfOwned(by: ownerA)
        XCTAssertEqual(m.phase, .idle)
        XCTAssertNil(m.currentOwner)
    }

    /// P2-B10: stopping revokes the run, so a late frame from the dead
    /// run is dropped and never resurrects the preview or double-counts.
    func testLateFrameFromStoppedRunIsDropped() {
        let m = ScreenShareModel()
        guard let a = m.adoptRunForTest() else { return XCTFail("no run") }
        let image = MsgP05ShareTests.pixel()
        m.noteFrame(image: image, captured: 3, sent: 1, run: a.run)
        XCTAssertNotNil(m.preview)
        XCTAssertEqual(m.framesCaptured, 3)

        m.stop()
        XCTAssertNil(m.preview)

        m.noteFrame(image: image, captured: 9, sent: 9, run: a.run)
        XCTAssertNil(m.preview, "late frame must not resurrect the preview")
        XCTAssertEqual(m.framesCaptured, 3, "late frame must not double-count")
        XCTAssertEqual(m.framesSent, 1, "late frame must not double-count")
    }

    // MARK: - Helpers

    private static func pixel() -> CGImage {
        let ctx = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }
}
