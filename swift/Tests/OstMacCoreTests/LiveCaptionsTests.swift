// LiveCaptionsTests.swift — review-vid2 V5: cumulative partials replace
// the in-progress line instead of stacking as separate lines; a final
// seals it; late recognizer callbacks after stop never publish.
import AVFoundation
import Speech
import XCTest

@testable import OstMacCore

@MainActor
final class LiveCaptionsTests: XCTestCase {
    /// V5: old wiring appended every callback (`append`), so cumulative
    /// partials stacked as separate lines — the reported defect.
    func testOldAppendStacksCumulativePartials() {
        var log = LiveCaptionsLog()
        log.append("hello", isFinal: false)
        log.append("hello world", isFinal: false)
        XCTAssertEqual(log.lines.count, 2, "defect: one utterance, two lines")
    }

    /// V5: the fixed wiring collapses partials into the current line and
    /// seals it on final; the next utterance starts a new line.
    func testPartialsReplaceCurrentUtterance() {
        var log = LiveCaptionsLog()
        log.updateCurrent("hello", isFinal: false)
        log.updateCurrent("hello world", isFinal: false)
        XCTAssertEqual(log.lines.count, 1)
        XCTAssertEqual(log.lines[0].text, "hello world")
        XCTAssertFalse(log.lines[0].isFinal)
        log.updateCurrent("hello world.", isFinal: true)
        XCTAssertEqual(log.lines.count, 1, "final seals the partial in place")
        XCTAssertTrue(log.lines[0].isFinal)
        XCTAssertEqual(log.lines[0].text, "hello world.")
        log.updateCurrent("next", isFinal: false)
        XCTAssertEqual(log.lines.count, 2)
        log.updateCurrent("   ", isFinal: false)
        XCTAssertEqual(log.lines.count, 2, "blank callbacks never enter")
    }

    /// V5: the cap still applies to replaced lines.
    func testUpdateCurrentRespectsCap() {
        var log = LiveCaptionsLog()
        for i in 0 ..< (LiveCaptionsLog.maxLines + 5) {
            log.updateCurrent("line \(i)", isFinal: true)
        }
        XCTAssertEqual(log.lines.count, LiveCaptionsLog.maxLines)
        XCTAssertEqual(log.lines.last?.text, "line \(LiveCaptionsLog.maxLines + 4)")
    }

    // MARK: - late callbacks (fakes, no hardware)

    private final class LateAudio: CaptionsAudioPipe {
        var inputFormatUsable = true
        func installTap(_ handler: @escaping (AVAudioPCMBuffer) -> Void) {}
        func removeTap() {}
        func startAudio() throws {}
        func stopAudio() {}
    }

    private final class LateRecognition: CaptionsRecognitionPipe, CaptionsRecognitionTask {
        var authorizationGranted = true
        var onResult: ((SFSpeechRecognitionResult?, Error?) -> Void)?
        func startTask(
            request: SFSpeechAudioBufferRecognitionRequest,
            onResult: @escaping (SFSpeechRecognitionResult?, Error?) -> Void
        ) -> (any CaptionsRecognitionTask)? {
            self.onResult = onResult
            return self
        }
        func cancel() {}
    }

    private struct LateError: Error {}

    /// V5: a recognizer callback that lands after stop (stale generation)
    /// raises no error and stops nothing. The stale hop is ordered ahead
    /// of a live one on the main actor, so one positive wait proves the
    /// stale delivery ran and was dropped (else it would fail a second
    /// time).
    func testLateCallbacksAfterStopAreDropped() async {
        let fakeRec = LateRecognition()
        let engine = LiveCaptionsEngine(audioPipe: LateAudio(), recognitionPipe: fakeRec)
        var lines = 0
        var errors: [String] = []
        engine.onLine = { _, _ in lines += 1 }
        engine.onError = { errors.append($0) }
        XCTAssertTrue(engine.start())
        // Capture the run's callback, then stop: its generation is stale.
        let stale = fakeRec.onResult
        XCTAssertNotNil(stale)
        engine.stop()
        XCTAssertFalse(engine.running)
        // A fresh run proves the hops below execute: its terminal error
        // is current-generation, so it fails and stops exactly once.
        XCTAssertTrue(engine.start())
        let live = fakeRec.onResult
        XCTAssertNotNil(live)
        stale?(nil, LateError())
        live?(nil, LateError())
        let committed = await TestWait.until { errors.count == 1 }
        XCTAssertTrue(committed, "live error delivery ran")
        XCTAssertEqual(lines, 0, "no result published by either delivery")
        XCTAssertEqual(errors.count, 1, "stale error dropped; live error fails once")
        XCTAssertFalse(engine.running)
    }
}
