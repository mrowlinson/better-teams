// MsgS4bRegressionTests.swift — lane msg-s4b (§4 High rows 4-7, UI
// side): one call-bound control model with connection gating, a share
// toggle that owns pending bring-up, self-preview-only effect labels,
// and a Settings preview that yields to a live call.
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class MsgS4bRegressionTests: XCTestCase {
    // MARK: row 4 — one control model, connected-gated

    /// Record/Transcribe need a *connected* call, not just a joined one:
    /// person calls are joined from placement, before any connection.
    func testCaptureNeedsConnectedCall() {
        let placing = CallControlsState(joined: true, muted: false, cameraOn: false, sharing: false)
        XCTAssertFalse(placing.record.enabled, "joined but not connected: no Record")
        XCTAssertFalse(placing.transcribe.enabled, "joined but not connected: no Transcribe")
        XCTAssertEqual(placing.record.menuTitle, "Start Recording")
        XCTAssertEqual(placing.transcribe.menuTitle, "Start Transcription")

        let live = CallControlsState(joined: true, muted: false, cameraOn: false, sharing: false,
                                     connected: true)
        XCTAssertTrue(live.record.enabled)
        XCTAssertTrue(live.transcribe.enabled)

        // Both legs running still offers Stop (never a second Start)...
        let both = CallControlsState(joined: true, muted: false, cameraOn: false, sharing: false,
                                     recording: true, transcribing: true, connected: true)
        XCTAssertEqual(both.record.menuTitle, "Stop Recording")
        XCTAssertEqual(both.transcribe.menuTitle, "Stop Transcription")
        XCTAssertTrue(both.record.enabled)
        XCTAssertTrue(both.transcribe.enabled)

        // ...and names it even while the enablement is off.
        let dropped = CallControlsState(joined: true, muted: false, cameraOn: false, sharing: false,
                                        recording: true, transcribing: true)
        XCTAssertEqual(dropped.transcribe.menuTitle, "Stop Transcription")
        XCTAssertFalse(dropped.transcribe.enabled)
    }

    /// The meeting-context row drives the same model: both legs running
    /// offers Stop Transcription (the old row offered Start here).
    func testMeetingFacesOfferStopForBothLegs() {
        let faces = MeetingRecordBlock.faces(recording: true, transcribing: true, connected: true)
        XCTAssertEqual(faces.record.menuTitle, "Stop Recording")
        XCTAssertEqual(faces.transcribe.menuTitle, "Stop Transcription")
        XCTAssertTrue(faces.record.enabled)
        XCTAssertTrue(faces.transcribe.enabled)

        let early = MeetingRecordBlock.faces(recording: false, transcribing: false, connected: false)
        XCTAssertEqual(early.record.menuTitle, "Start Recording")
        XCTAssertEqual(early.transcribe.menuTitle, "Start Transcription")
        XCTAssertFalse(early.record.enabled)
        XCTAssertFalse(early.transcribe.enabled)
    }

    // MARK: row 5 — the share toggle owns pending bring-up

    func testShareToggleCancelsPendingBringUp() {
        XCTAssertTrue(CallSession.shareToggleWantsStop(sharing: false, phase: .picking),
                      "second tap cancels the pending pick")
        XCTAssertTrue(CallSession.shareToggleWantsStop(sharing: false, phase: .starting),
                      "second tap cancels the pending bring-up")
        XCTAssertTrue(CallSession.shareToggleWantsStop(sharing: true, phase: .live))
        XCTAssertFalse(CallSession.shareToggleWantsStop(sharing: false, phase: .idle))
        XCTAssertFalse(CallSession.shareToggleWantsStop(sharing: false, phase: .failed),
                       "a failed share re-picks on the next tap")
    }

    /// Denied camera access reverts the Settings preview intent and
    /// records the failure — never an "on" toggle with no stream.
    func testSettingsPreviewDenialRevertsIntent() async throws {
        let devices = CallDevices(live: true, store: nil, camera: CameraCapture())
        devices.previewAccess = { false }
        XCTAssertTrue(devices.setSettingsPreview(true))
        var reverted = false
        for _ in 0 ..< 200 {
            try await Task.sleep(nanoseconds: 5_000_000)
            if !devices.previewWanted { reverted = true; break }
        }
        XCTAssertTrue(reverted, "denial must revert the preview intent")
        XCTAssertNotNil(devices.error, "denial records an actionable failure")
        XCTAssertFalse(devices.capture?.running == true, "nothing starts without access")
    }

    /// A granted preview keeps the intent, starts capture, and stays
    /// silent (the starter seam keeps hardware off headless).
    func testSettingsPreviewGrantKeepsIntent() async throws {
        let devices = CallDevices(live: true, store: nil, camera: CameraCapture())
        devices.previewAccess = { true }
        let started = Flag()
        devices.previewStarter = { _ in started.value = true }
        XCTAssertTrue(devices.setSettingsPreview(true))
        var ran = false
        for _ in 0 ..< 200 {
            try await Task.sleep(nanoseconds: 5_000_000)
            if started.value { ran = true; break }
        }
        XCTAssertTrue(ran, "grant must start the preview capture")
        XCTAssertTrue(devices.previewWanted)
        XCTAssertNil(devices.error)
        devices.setSettingsPreview(false)
        XCTAssertFalse(devices.previewWanted)
    }

    // MARK: row 6 — self-preview-only effect labels

    func testTileEffectAccessibilityIsSelfPreviewOnly() {
        XCTAssertNil(callTileEffectAccessibility(cameraOn: false, blurred: true,
                                                  effect: .blur, effectReady: true),
                     "camera off claims nothing")
        XCTAssertNil(callTileEffectAccessibility(cameraOn: true, blurred: false,
                                                  effect: .blur, effectReady: true),
                     "effect off claims nothing")
        XCTAssertEqual(callTileEffectAccessibility(cameraOn: true, blurred: true,
                                                    effect: .blur, effectReady: true),
                       "background blurred, self preview only")
        XCTAssertEqual(callTileEffectAccessibility(cameraOn: true, blurred: true,
                                                    effect: .replace(.office), effectReady: true),
                       "background replaced, self preview only")
        XCTAssertEqual(callTileEffectAccessibility(cameraOn: true, blurred: true,
                                                    effect: .blur, effectReady: false),
                       "background effect unavailable, showing unprocessed preview",
                       "raw fallback never claims a processed room")
    }

    /// The outgoing media stays raw: the UI must say the effects are
    /// self-preview only (the toggle/menu labels themselves are pinned
    /// by MeetBgReplaceGuardTests and stay).
    func testSelfPreviewOnlyLabelsPresent() {
        let dir = Self.sourcesURL
        let prejoin = Self.read("Call/PreJoinView.swift", under: dir)
        XCTAssertTrue(prejoin.contains("self-view preview only"),
                      "pre-join captions the effect as self-preview only")
        let tile = Self.read("Call/CallStageViewController.swift", under: dir)
        XCTAssertTrue(tile.contains("Self-view preview only"),
                      "in-call background menu captions self-preview only")
        XCTAssertTrue(tile.contains("callTileEffectAccessibility"),
                      "tile a11y goes through the truthful effect claim")
    }

    // MARK: helpers (mirror MeetBgReplaceGuardTests' source pins)

    /// Lock-guarded cell for state the injected seams flip off-main.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var inner = false
        var value: Bool {
            get { lock.withLock { inner } }
            set { lock.withLock { inner = newValue } }
        }
    }

    private static var sourcesURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BetterTeamsUI")
    }

    private static func read(_ name: String, under dir: URL) -> String {
        (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }
}
