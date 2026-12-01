// MsgP07B13Tests.swift — lane msg-p07, P2-B13: pre-join privacy at dispatch.
//
// The pre-join mic/camera choice must reach the dial (MeetingJoinRequest
// carries it), the mic mute must be core-confirmed BEFORE the dial attaches
// live audio (CallStore.confirmMute, serialized + echo-checked), and the
// captions mic tap must never leak or stack (tap tracked separately,
// removed on failed start, engine stops on terminal recognition errors,
// auth/format verified before the tap).
import AVFoundation
import Foundation
import Speech
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP07B13Tests: XCTestCase {
    // MARK: - Join request carries the privacy choice

    func testJoinRequestEncodesMediaChoices() throws {
        var r = MeetingJoinRequest(threadID: "19:abc@thread.v2", micOn: false, cameraOn: false)
        XCTAssertFalse(r.micOn)
        XCTAssertFalse(r.cameraOn)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as? [String: Any]
        XCTAssertEqual(json?["mic_on"] as? Bool, false)
        XCTAssertEqual(json?["camera_on"] as? Bool, false)
        // Defaults preserve the old behavior (mic/camera live).
        let d = MeetingJoinRequest(threadID: "19:abc@thread.v2")
        XCTAssertTrue(d.micOn)
        XCTAssertTrue(d.cameraOn)
    }

    func testConfirmJoinThreadsMediaChoicesToRunner() async {
        let seen = LockedBox<MeetingJoinRequest?>(nil)
        let parsed = MeetingsTests.parseJSON(
            kind: "thread", thread: "19:abc@thread.v2", url: "https://t/x")
        let model = MeetingsViewModel(
            parseFetcher: { _ in parsed },
            joinRunner: { req in
                seen.mutate { $0 = req }
                return CallResult(ok: true, accepted: true)
            },
            lobbyGraceSecs: 3600)
        model.joinText = "x"
        model.submitJoin()
        let sheet = await TestWait.until { model.showPreJoin }
        XCTAssertTrue(sheet)
        model.confirmJoin(micOn: false, cameraOn: false)
        let dialed = await TestWait.until { seen.value != nil }
        XCTAssertTrue(dialed)
        XCTAssertEqual(seen.value?.micOn, false)
        XCTAssertEqual(seen.value?.cameraOn, false)
        XCTAssertEqual(seen.value?.threadID, "19:abc@thread.v2")
    }

    // MARK: - confirmMute: serialized, echo-checked

    private func liveStore(echo: @escaping @Sendable (Bool) throws -> MuteResult) -> CallStore {
        let store = CallStore()
        store.mutePerformer = echo
        return store
    }

    func testConfirmMuteAppliesConfirmedMute() async {
        let store = liveStore { on in MuteResult(ok: true, muted: on) }
        let ok = await store.confirmMute(true)
        XCTAssertTrue(ok)
        XCTAssertTrue(store.muted)
        XCTAssertNil(store.controlsError)
    }

    func testConfirmMuteRejectsEchoMismatch() async {
        // Asked mute-on, core still reports unmuted: not confirmed.
        let store = liveStore { _ in MuteResult(ok: true, muted: false) }
        let ok = await store.confirmMute(true)
        XCTAssertFalse(ok)
        XCTAssertFalse(store.muted)
        XCTAssertNotNil(store.controlsError)
    }

    func testConfirmMuteSurfacesFailure() async {
        struct Boom: Error {}
        let store = liveStore { _ in throw Boom() }
        let ok = await store.confirmMute(true)
        XCTAssertFalse(ok)
        XCTAssertNotNil(store.controlsError)
    }

    func testConcurrentMutesSerializeNewestWins() async {
        let log = LockedBox<[Bool]>([])
        let store = liveStore { on in
            log.mutate { $0.append(on) }
            return MuteResult(ok: true, muted: on)
        }
        async let first: Bool = store.confirmMute(true)
        async let second: Bool = store.confirmMute(false)
        let (r1, r2) = await (first, second)
        XCTAssertTrue(r1)
        XCTAssertTrue(r2)
        // The second mute ran only after the first finished: order is
        // deterministic and the newest request is the final state.
        XCTAssertEqual(log.value, [true, false])
        XCTAssertFalse(store.muted)
    }

    // MARK: - Captions tap lifecycle (fakes, no hardware)

    final class FakeAudio: CaptionsAudioPipe {
        var inputFormatUsable = true
        var failStart: Error?
        private(set) var taps = 0
        private(set) var removals = 0
        var activeTaps: Int { taps - removals }
        func installTap(_ handler: @escaping (AVAudioPCMBuffer) -> Void) { taps += 1 }
        func removeTap() { removals += 1 }
        func startAudio() throws { if let e = failStart { throw e } }
        func stopAudio() {}
    }

    final class FakeRecognition: CaptionsRecognitionPipe, CaptionsRecognitionTask {
        var authorizationGranted = true
        var returnNilTask = false
        var onResult: ((SFSpeechRecognitionResult?, Error?) -> Void)?
        private(set) var cancelled = false
        func startTask(
            request: SFSpeechAudioBufferRecognitionRequest,
            onResult: @escaping (SFSpeechRecognitionResult?, Error?) -> Void
        ) -> (any CaptionsRecognitionTask)? {
            guard !returnNilTask else { return nil }
            self.onResult = onResult
            return self
        }
        func cancel() { cancelled = true }
    }

    private struct FakeError: Error {}

    private func engine(audio: FakeAudio = FakeAudio(), rec: FakeRecognition = FakeRecognition())
        -> (LiveCaptionsEngine, FakeAudio, FakeRecognition, LockedBox<[String]>)
    {
        let engine = LiveCaptionsEngine(audioPipe: audio, recognitionPipe: rec)
        let errors = LockedBox<[String]>([])
        engine.onError = { message in errors.mutate { $0.append(message) } }
        return (engine, audio, rec, errors)
    }

    func testFailedStartRemovesInstalledTap() {
        let (engine, audio, _, errors) = engine()
        audio.failStart = FakeError()
        XCTAssertFalse(engine.start())
        XCTAssertFalse(engine.running)
        XCTAssertFalse(engine.tapInstalled)
        XCTAssertEqual(audio.taps, 1)
        XCTAssertEqual(audio.activeTaps, 0)
        XCTAssertEqual(errors.value.count, 1)
    }

    func testRestartAfterFailureInstallsExactlyOneTap() {
        let (engine, audio, _, _) = engine()
        audio.failStart = FakeError()
        XCTAssertFalse(engine.start())
        audio.failStart = nil
        XCTAssertTrue(engine.start())
        XCTAssertTrue(engine.running)
        XCTAssertEqual(audio.activeTaps, 1)
        // A start while running installs no second tap.
        XCTAssertTrue(engine.start())
        XCTAssertEqual(audio.taps, 2)
        XCTAssertEqual(audio.activeTaps, 1)
    }

    func testTerminalRecognitionErrorStopsEngine() async {
        let (engine, audio, rec, errors) = engine()
        XCTAssertTrue(engine.start())
        XCTAssertTrue(engine.running)
        rec.onResult?(nil, FakeError())
        let stopped = await TestWait.until { !engine.running }
        XCTAssertTrue(stopped)
        XCTAssertFalse(engine.tapInstalled)
        XCTAssertEqual(audio.activeTaps, 0)
        XCTAssertEqual(errors.value.count, 1)
    }

    func testRefusedStartWithoutAuthorizationInstallsNoTap() {
        let (engine, audio, rec, errors) = engine()
        rec.authorizationGranted = false
        XCTAssertFalse(engine.start())
        XCTAssertFalse(engine.running)
        XCTAssertEqual(audio.taps, 0)
        XCTAssertEqual(errors.value.count, 1)
    }

    func testRefusedStartWithUnusableFormatInstallsNoTap() {
        let (engine, audio, _, errors) = engine()
        audio.inputFormatUsable = false
        XCTAssertFalse(engine.start())
        XCTAssertFalse(engine.running)
        XCTAssertEqual(audio.taps, 0)
        XCTAssertEqual(errors.value.count, 1)
    }

    func testNilRecognitionTaskCleansUpTap() {
        let (engine, audio, rec, errors) = engine()
        rec.returnNilTask = true
        XCTAssertFalse(engine.start())
        XCTAssertFalse(engine.running)
        XCTAssertFalse(engine.tapInstalled)
        XCTAssertEqual(audio.activeTaps, 0)
        XCTAssertEqual(errors.value.count, 1)
    }

    func testStopWithoutStartIsSafe() {
        let (engine, audio, _, errors) = engine()
        engine.stop()
        XCTAssertFalse(engine.running)
        XCTAssertEqual(audio.removals, 0)
        XCTAssertTrue(errors.value.isEmpty)
    }

    func testStopReleasesTapAndCancelsTask() {
        let (engine, audio, rec, _) = engine()
        XCTAssertTrue(engine.start())
        engine.stop()
        XCTAssertFalse(engine.running)
        XCTAssertFalse(engine.tapInstalled)
        XCTAssertEqual(audio.activeTaps, 0)
        XCTAssertTrue(rec.cancelled)
    }
}
