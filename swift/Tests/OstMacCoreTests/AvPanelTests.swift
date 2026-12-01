// AvPanelTests.swift — om-av-polish: panel models, summaries, FFI wiring.
// No hardware asserted: device tests use bogus names (deterministic miss)
// or shape checks that hold on headless machines too.
import XCTest

@testable import OstMacCore

/// Thread-safe one-way flag for gating fake runners (they run off-main).
private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

@MainActor
final class AvPanelTests: XCTestCase {
    // MARK: - Model decode (pure)

    func testAudioDevicesDecode() throws {
        let j = """
        {"ok":true,"inputs":["MacBook Pro Microphone"],"outputs":["MacBook Pro Speakers"],
         "default_input":"MacBook Pro Microphone","default_output":"MacBook Pro Speakers"}
        """
        let v = try JSONDecoder().decode(AudioDevices.self, from: Data(j.utf8))
        XCTAssertTrue(v.ok)
        XCTAssertEqual(v.inputs, ["MacBook Pro Microphone"])
        XCTAssertEqual(v.default_output, "MacBook Pro Speakers")
    }

    func testAudioDevicesDecodeNullDefaults() throws {
        // Headless: empty lists, null defaults.
        let v = try JSONDecoder().decode(
            AudioDevices.self,
            from: Data(#"{"ok":true,"inputs":[],"outputs":[],"default_input":null,"default_output":null}"#.utf8))
        XCTAssertTrue(v.inputs.isEmpty)
        XCTAssertNil(v.default_input)
        XCTAssertNil(v.default_output)
    }

    func testMicLevelDecode() throws {
        let v = try JSONDecoder().decode(
            MicLevel.self, from: Data(#"{"ok":true,"peak_db":-23.5,"has_input":true}"#.utf8))
        XCTAssertTrue(v.has_input)
        XCTAssertEqual(v.peak_db, -23.5)
    }

    // MARK: - Level mapping (pure)

    func testLevelFraction() {
        XCTAssertEqual(AvLevel.fraction(db: -60), 0)
        XCTAssertEqual(AvLevel.fraction(db: -50), 0)
        XCTAssertEqual(AvLevel.fraction(db: -25), 0.5)
        XCTAssertEqual(AvLevel.fraction(db: 0), 1)
        // Clamped both ends.
        XCTAssertEqual(AvLevel.fraction(db: -120), 0)
        XCTAssertEqual(AvLevel.fraction(db: 6), 1)
    }

    // MARK: - Summaries (pure, numbers-first, no key=value)

    func testMicTestSummary() throws {
        let r = try JSONDecoder().decode(
            MicTestResult.self,
            from: Data(#"{"ok":true,"frames":150,"seconds":3.0,"peak_db":-12.4,"played_back":true}"#.utf8))
        XCTAssertEqual(AvSummary.micTest(r), "3.0s · peak -12dB · played back")
    }

    func testMicTestSummaryNoPlayback() throws {
        let r = try JSONDecoder().decode(
            MicTestResult.self,
            from: Data(#"{"ok":true,"frames":150,"seconds":2.9,"peak_db":-60.0,"played_back":false}"#.utf8))
        XCTAssertEqual(AvSummary.micTest(r), "2.9s · peak -60dB · no playback")
    }

    func testToneSummary() {
        XCTAssertEqual(AvSummary.tone(frames: 50, msecs: 1000), "1.0s · 50 frames")
    }

    func testCameraStatsSummary() throws {
        let s = try JSONDecoder().decode(
            CameraStats.self,
            from: Data(#"{"ok":true,"running":true,"width":320,"height":240,"fps_want":15,"frames":240,"dropped":3,"fps_actual":14.5,"last_bytes":115200}"#.utf8))
        XCTAssertEqual(AvSummary.cameraStats(s), "240 frames · 14.5 fps · 3 dropped")
    }

    func testCameraStatusWords() {
        XCTAssertEqual(AvSummary.cameraStatus("idle"), "Off")
        XCTAssertEqual(AvSummary.cameraStatus("stopped"), "Off")
        XCTAssertEqual(AvSummary.cameraStatus("capturing"), "Live")
        XCTAssertEqual(AvSummary.cameraStatus("starting…"), "Starting…")
        XCTAssertEqual(AvSummary.cameraStatus("failed: no device"), "Failed — no device")
        // Unknown shapes pass through.
        XCTAssertEqual(AvSummary.cameraStatus("weird"), "weird")
    }

    func testFriendlyErrors() {
        XCTAssertEqual(
            AvSummary.friendlyError(CoreCallError.failed("no_input: No audio input device found")),
            "Microphone unavailable")
        XCTAssertEqual(
            AvSummary.friendlyError(CoreCallError.failed("no_output: No audio output device found")),
            "Speaker unavailable")
        XCTAssertEqual(
            AvSummary.friendlyError(CoreCallError.failed("unknown_device: Unknown audio input device: X")),
            "Device unplugged — pick another")
        XCTAssertEqual(
            AvSummary.friendlyError(CoreCallError.failed("open_failed: Failed to open audio input device 'X': boom")),
            "Couldn't open device — try again")
        // Unknown codes pass through untouched.
        XCTAssertEqual(
            AvSummary.friendlyError(CoreCallError.failed("boom: details")),
            "boom: details")
    }

    func testPhaseRunning() {
        XCTAssertTrue(TestPhase.running.isRunning)
        XCTAssertFalse(TestPhase.idle.isRunning)
        XCTAssertFalse(TestPhase.done.isRunning)
        XCTAssertFalse(TestPhase.failed.isRunning)
    }

    // MARK: - Mic denial + stale-pick heal (om-avfix, pure)

    func testMicDeniedPointsAtSettings() {
        XCTAssertTrue(AvSummary.micDenied.contains("System Settings"))
        XCTAssertTrue(AvSummary.micDenied.contains("Microphone"))
    }

    func testIsUnknownDevice() {
        XCTAssertTrue(AvSummary.isUnknownDevice(
            CoreCallError.failed("unknown_device: Unknown audio input device: X")))
        XCTAssertFalse(AvSummary.isUnknownDevice(
            CoreCallError.failed("no_input: No audio input device found")))
        XCTAssertFalse(AvSummary.isUnknownDevice(
            CoreCallError.failed("open_failed: Failed to open audio input device 'X': boom")))
        XCTAssertFalse(AvSummary.isUnknownDevice(
            CoreCallError.failed("boom: details")))
        XCTAssertFalse(AvSummary.isUnknownDevice(CoreCallError.badUTF8))
    }

    func testHealAction() {
        // No stale pick (default path) is never healed.
        XCTAssertEqual(AvHeal.action(pick: nil, devices: ["A"]), .valid)
        XCTAssertEqual(AvHeal.action(pick: "", devices: ["A"]), .valid)
        // Pick back in the fresh list: transient error, keep it.
        XCTAssertEqual(AvHeal.action(pick: "A", devices: ["A", "B"]), .valid)
        // Empty fresh list: HAL wedge, keep the pick.
        XCTAssertEqual(AvHeal.action(pick: "A", devices: []), .wedge)
        // Non-empty fresh list without the pick: true unplug, heal.
        XCTAssertEqual(AvHeal.action(pick: "A", devices: ["B"]), .unplugged)
    }

    func testHealMessages() {
        XCTAssertTrue(AvSummary.healedMic("B").contains("B"))
        XCTAssertTrue(AvSummary.healedMic(nil).contains("System Default"))
        XCTAssertTrue(AvSummary.healedSpeaker("S").contains("S"))
        XCTAssertTrue(AvSummary.wedgeKept("A").contains("A"))
        XCTAssertTrue(AvSummary.wedgeKept(nil).contains("selection"))
        XCTAssertFalse(AvSummary.deviceBack.isEmpty)
    }

    func testProbePendingPlaceholder() {
        XCTAssertEqual(AvSummary.probePending, "pending mic access")
    }

    func testMicAccessReadsNeverPrompt() {
        // Status reads are prompt-free on any machine (incl. the sandbox).
        let _ = MicAccess.status()
        let _ = MicAccess.denied
        XCTAssertEqual(
            MicAccess.privacyURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    // MARK: - FFI wiring (staticlib linked into the test bundle)

    func testAudioDevicesShape() throws {
        // Holds headless: shape only, no device asserted.
        let v = try RustCore.audioDevices()
        XCTAssertTrue(v.ok)
        if let d = v.default_input { XCTAssertTrue(v.inputs.contains(d)) }
        if let d = v.default_output { XCTAssertTrue(v.outputs.contains(d)) }
    }

    func testMicLevelBogusDeviceHasNoInput() throws {
        // Deterministic on any machine: a bogus name never matches, never throws.
        let v = try RustCore.micLevel(msecs: 50, input: "ostmac-no-such-device")
        XCTAssertTrue(v.ok)
        XCTAssertFalse(v.has_input)
        XCTAssertEqual(v.peak_db, -60.0)
    }

    func testNamedMicTestBogusDeviceThrows() {
        XCTAssertThrowsError(
            try RustCore.micTestOn(seconds: 1, input: "ostmac-no-such-device", output: nil))
    }

    func testNamedTonePlayBogusDeviceThrows() {
        XCTAssertThrowsError(
            try RustCore.tonePlayOn(msecs: 100, output: "ostmac-no-such-device"))
    }

    func testCameraDeviceListingNeverCrashes() {
        // Listing needs no permission; may be empty in the test sandbox.
        let devices = CameraCapture.videoDevices()
        for d in devices {
            XCTAssertFalse(d.id.isEmpty)
            XCTAssertFalse(d.name.isEmpty)
        }
    }

    // MARK: - Bounded scan (smoke-av F4, injected runner)

    private nonisolated func fakeDevices(inputs: [String] = ["Mic A"], outputs: [String] = ["Spk B"]) throws -> AudioDevices {
        let j = """
        {"ok":true,"inputs":\(jsonStrs(inputs)),"outputs":\(jsonStrs(outputs)),
         "default_input":"\(inputs.first ?? "")","default_output":"\(outputs.first ?? "")"}
        """
        return try JSONDecoder().decode(AudioDevices.self, from: Data(j.utf8))
    }

    private nonisolated func jsonStrs(_ ss: [String]) -> String {
        "[" + ss.map { "\"\($0)\"" }.joined(separator: ",") + "]"
    }

    /// Poll `devicesLoaded` (the scan completes off-main). Returns loaded.
    private func waitLoaded(_ m: AvPanelModel, timeout: TimeInterval = 5) async -> Bool {
        await TestWait.until(ceiling: max(timeout, TestWait.hangCeiling)) { m.devicesLoaded }
        return m.devicesLoaded
    }

    /// The model adopts persisted picks; isolate tests from real defaults.
    private func withCleanMicDefaults<T>(_ body: () throws -> T) rethrows -> T {
        let d = UserDefaults.standard
        let oldMic = d.string(forKey: AvPanelModel.micKey)
        let oldSpk = d.string(forKey: AvPanelModel.speakerKey)
        d.removeObject(forKey: AvPanelModel.micKey)
        d.removeObject(forKey: AvPanelModel.speakerKey)
        defer {
            if let oldMic { d.set(oldMic, forKey: AvPanelModel.micKey) } else { d.removeObject(forKey: AvPanelModel.micKey) }
            if let oldSpk { d.set(oldSpk, forKey: AvPanelModel.speakerKey) } else { d.removeObject(forKey: AvPanelModel.speakerKey) }
        }
        return try body()
    }

    func testScanTimeoutShowsErrorWithinBudget() async throws {
        // Wedged runner (never returns in-test) -> honest UI at N sec.
        let m = withCleanMicDefaults { AvPanelModel() }
        m.scanTimeout = 0.2
        // Wedge is an explicit gate (closed until the end of the test), not a
        // 30 s sleep raced against a stopwatch.
        let wedge = DispatchSemaphore(value: 0)
        let wedgeReturned = LockedFlag()
        m.deviceRunner = {
            _ = wedge.wait(timeout: .now() + TestWait.hangCeiling)
            wedgeReturned.set()
            throw CoreCallError.failed("scan_stuck: forced hang")
        }
        m.refreshDevices()
        let wedgedLoaded = await waitLoaded(m)
        XCTAssertTrue(wedgedLoaded, "scan must resolve even when the runner wedges")
        XCTAssertFalse(wedgeReturned.value, "UI must give up at N sec, not at the wedge")
        wedge.signal()
        XCTAssertEqual(m.devicesError, AvSummary.scanTimedOut)
        XCTAssertTrue(m.micDevices.isEmpty)
        XCTAssertTrue(m.speakerDevices.isEmpty)
        m.stopLevelPolling()
    }

    func testScanTimeoutMessage() {
        XCTAssertTrue(AvSummary.scanTimedOut.contains("Rescan"))
        XCTAssertTrue(AvSummary.scanTimedOut.contains("timed out"))
    }

    func testLateSuccessClearsTimeoutError() async throws {
        // Timeout fires first, then the slow scan lands and self-heals.
        let m = withCleanMicDefaults { AvPanelModel() }
        m.scanTimeout = 0.2
        // The slow scan is held on a gate so the timeout provably fires first.
        let slow = DispatchSemaphore(value: 0)
        m.deviceRunner = {
            _ = slow.wait(timeout: .now() + TestWait.hangCeiling)
            return try self.fakeDevices()
        }
        m.refreshDevices()
        let lateLoaded = await waitLoaded(m)
        XCTAssertTrue(lateLoaded)
        XCTAssertEqual(m.devicesError, AvSummary.scanTimedOut)
        slow.signal()
        await TestWait.until { m.devicesError == nil }
        XCTAssertNil(m.devicesError, "late success must clear the timeout error")
        XCTAssertEqual(m.micDevices, ["Mic A"])
        XCTAssertEqual(m.speakerDevices, ["Spk B"])
        m.stopLevelPolling()
    }

    func testScanFailureShowsFriendlyError() async throws {
        let m = withCleanMicDefaults { AvPanelModel() }
        m.scanTimeout = 5
        m.deviceRunner = { throw CoreCallError.failed("no_input: No audio input device found") }
        m.refreshDevices()
        let failLoaded = await waitLoaded(m)
        XCTAssertTrue(failLoaded)
        XCTAssertEqual(m.devicesError, "Microphone unavailable")
        XCTAssertTrue(m.micDevices.isEmpty)
        m.stopLevelPolling()
    }

    func testScanSuccessAdoptsDevicesAndClearsError() async throws {
        let iso = IsolatedDefaults()
        defer { iso.restore() }
        let m = AvPanelModel()
        m.scanTimeout = 5
        m.deviceRunner = { try self.fakeDevices() }
        m.refreshDevices()
        let okLoaded = await waitLoaded(m)
        XCTAssertTrue(okLoaded)
        XCTAssertNil(m.devicesError)
        XCTAssertEqual(m.micDevices, ["Mic A"])
        XCTAssertEqual(m.speakerDevices, ["Spk B"])
        XCTAssertEqual(m.micDevice, "Mic A")
        // Unset speaker stays nil (System Default) instead of freezing
        // the current device's name into the persisted default.
        XCTAssertNil(m.speakerDevice)
        XCTAssertNil(AvPanelModel.defaults.string(forKey: AvPanelModel.speakerKey))
        m.stopLevelPolling()
    }

    // MARK: - Demand-gated meter + close epoch (msg-s4c row 8)

    /// Isolated persisted picks: the machine-global suite is written by
    /// every concurrent test process on this host, so persistence
    /// assertions use a throwaway suite (removed after) instead. Lives
    /// for the whole test (models read the static on every access), not
    /// just init — restore in the test's defer.
    private struct IsolatedDefaults {
        let suite: UserDefaults
        private let name: String
        private let prev: UserDefaults
        @MainActor init() {
            let name = "msg-s4c-\(UUID().uuidString)"
            let suite = UserDefaults(suiteName: name)!
            self.name = name
            self.suite = suite
            self.prev = AvPanelModel.defaults
            AvPanelModel.defaults = suite
        }
        @MainActor func restore() {
            AvPanelModel.defaults = prev
            suite.removePersistentDomain(forName: name)
        }
    }

    func testScanSuccessNeverArmsMeterWithoutDemand() async throws {
        let iso = IsolatedDefaults()
        defer { iso.restore() }
        let m = AvPanelModel()
        m.scanTimeout = 5
        m.deviceRunner = { try self.fakeDevices() }
        m.refreshDevices()
        let demandLoaded = await waitLoaded(m)
        XCTAssertTrue(demandLoaded)
        XCTAssertNil(m.devicesError)
        XCTAssertFalse(m.isLevelPolling, "scan completion must not arm the meter unwatched")
        m.stopLevelPolling()
    }

    func testMeterArmsOnDemandAndStopsOnRelease() async throws {
        let iso = IsolatedDefaults()
        defer { iso.restore() }
        let m = AvPanelModel()
        m.scanTimeout = 5
        m.deviceRunner = { try self.fakeDevices() }
        m.refreshDevices()
        let demandLoaded = await waitLoaded(m)
        XCTAssertTrue(demandLoaded)
        m.setLevelDemand(true)
        XCTAssertTrue(m.isLevelPolling)
        m.setLevelDemand(false)
        XCTAssertFalse(m.isLevelPolling)
        // Re-arming on a settled successful scan works (demand + loaded).
        m.setLevelDemand(true)
        XCTAssertTrue(m.isLevelPolling)
        m.stopLevelPolling()
    }

    func testScanFailureNeverArmsMeterDespiteDemand() async throws {
        let iso = IsolatedDefaults()
        defer { iso.restore() }
        let m = AvPanelModel()
        m.scanTimeout = 5
        m.setLevelDemand(true)
        m.deviceRunner = { throw CoreCallError.failed("no_input: gone") }
        m.refreshDevices()
        let demandLoaded = await waitLoaded(m)
        XCTAssertTrue(demandLoaded)
        XCTAssertNotNil(m.devicesError)
        XCTAssertFalse(m.isLevelPolling, "failure landing must not arm the meter")
        m.stopLevelPolling()
    }

    func testInvalidateStopsArmedMeter() async throws {
        let iso = IsolatedDefaults()
        defer { iso.restore() }
        let m = AvPanelModel()
        m.scanTimeout = 5
        m.deviceRunner = { try self.fakeDevices() }
        m.refreshDevices()
        let demandLoaded = await waitLoaded(m)
        XCTAssertTrue(demandLoaded)
        m.setLevelDemand(true)
        XCTAssertTrue(m.isLevelPolling)
        m.invalidate()
        XCTAssertFalse(m.isLevelPolling, "close must stop the meter")
    }

    func testStaleSpeakerHealKeepsSystemDefault() async throws {
        // Stale pick + rescan that no longer lists it: heal to the live
        // System Default (nil), never to the current device's name.
        let iso = IsolatedDefaults()
        defer { iso.restore() }
        let m = AvPanelModel()
        m.scanTimeout = 5
        m.speakerDevice = "ostmac-no-such-device"
        m.deviceRunner = { try self.fakeDevices() }
        m.runTonePlay()
        await TestWait.until { m.speakerDevice == nil }
        XCTAssertNil(m.speakerDevice)
        XCTAssertEqual(m.speakerPhase, .failed)
        XCTAssertTrue(m.speakerResult.contains("System Default"))
        m.stopLevelPolling()
    }

    // MARK: - Requested vs effective speaker (msg-s4c row 9)

    func testRequestSpeakerConfirmsBeforePersist() async throws {
        let iso = IsolatedDefaults()
        defer { iso.restore() }
        let d = iso.suite
        let m = AvPanelModel()
        XCTAssertNil(m.speakerDevice)
        m.requestSpeaker("Spk X")
        // At request time nothing is displayed or persisted yet.
        XCTAssertEqual(m.requestedSpeaker, "Spk X")
        XCTAssertNil(m.speakerDevice)
        XCTAssertNil(d.string(forKey: AvPanelModel.speakerKey))
        // The core confirms (headless store-always) and only then the
        // route lands and persists.
        await TestWait.until { m.requestedSpeaker == nil && m.speakerDevice != nil }
        XCTAssertEqual(m.speakerDevice, "Spk X")
        XCTAssertNil(m.speakerError)
        XCTAssertEqual(d.string(forKey: AvPanelModel.speakerKey), "Spk X")
        m.stopLevelPolling()
    }

    func testRequestSpeakerNoopsOnEffective() {
        let iso = IsolatedDefaults()
        defer { iso.restore() }
        let m = AvPanelModel()
        m.requestSpeaker(nil) // already the effective System Default
        XCTAssertNil(m.requestedSpeaker)
        XCTAssertNil(m.speakerError)
        XCTAssertNil(m.speakerDevice)
        m.stopLevelPolling()
    }

    func testRequestNilClearsFrozenName() async throws {
        // A persisted device name from before (frozen default) returns to
        // the live System Default once the core confirms nil.
        let iso = IsolatedDefaults()
        defer { iso.restore() }
        let d = iso.suite
        d.set("Old Spk", forKey: AvPanelModel.speakerKey)
        let m = AvPanelModel()
        XCTAssertEqual(m.speakerDevice, "Old Spk")
        m.requestSpeaker(nil)
        await TestWait.until { m.speakerDevice == nil }
        XCTAssertNil(m.speakerDevice)
        XCTAssertNil(m.speakerError)
        XCTAssertNil(d.string(forKey: AvPanelModel.speakerKey))
        m.stopLevelPolling()
    }

    func testStaleScanCompletionDropped() async throws {
        // Slow first scan + fast rescan: the late first result must not clobber.
        // One device worker: the rescan coalesces behind the wedged first
        // scan (no second worker), so the wedge must drain before the
        // queued rescan lands.
        let m = withCleanMicDefaults { AvPanelModel() }
        m.scanTimeout = 10
        let staleGate = DispatchSemaphore(value: 0)
        let staleReturned = LockedFlag()
        m.deviceRunner = {
            _ = staleGate.wait(timeout: .now() + TestWait.hangCeiling)
            staleReturned.set()
            return try self.fakeDevices(inputs: ["Old Mic"], outputs: ["Old Spk"])
        }
        m.refreshDevices()
        m.deviceRunner = { try self.fakeDevices(inputs: ["New Mic"], outputs: ["New Spk"]) }
        m.rescanDevices()
        staleGate.signal() // drain the wedge: stale drops, queued rescan lands
        let rescanLoaded = await waitLoaded(m)
        XCTAssertTrue(rescanLoaded)
        XCTAssertEqual(m.micDevices, ["New Mic"])
        await TestWait.until { staleReturned.value }
        // Negative window: the stale result must not land. Its main-actor hop
        // has no observable (the generation guard drops it silently).
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(m.micDevices, ["New Mic"], "stale completion must drop")
        XCTAssertEqual(m.speakerDevices, ["New Spk"])
        m.stopLevelPolling()
    }

    func testRescanClearsErrorAndRescans() async throws {
        let m = withCleanMicDefaults { AvPanelModel() }
        m.scanTimeout = 5
        m.deviceRunner = { throw CoreCallError.failed("boom: details") }
        m.refreshDevices()
        let errLoaded = await waitLoaded(m)
        XCTAssertTrue(errLoaded)
        XCTAssertNotNil(m.devicesError)
        m.deviceRunner = { try self.fakeDevices() }
        m.rescanDevices()
        XCTAssertNil(m.devicesError, "rescan clears the error while scanning")
        XCTAssertFalse(m.devicesLoaded)
        let healedLoaded = await waitLoaded(m)
        XCTAssertTrue(healedLoaded)
        XCTAssertNil(m.devicesError)
        XCTAssertEqual(m.micDevices, ["Mic A"])
        m.stopLevelPolling()
    }

    // MARK: - Worker lifetime separation (review-vid3 V9)

    func testTimeoutNeverProbesOrMetersWhileWedged() async throws {
        // Wedged runner + short budget: the timeout resolves the UI but
        // must not probe/meter while the worker is still wedged.
        let m = withCleanMicDefaults { AvPanelModel() }
        m.scanTimeout = 0.2
        let wedge = DispatchSemaphore(value: 0)
        m.deviceRunner = {
            _ = wedge.wait(timeout: .now() + TestWait.hangCeiling)
            throw CoreCallError.failed("scan_stuck: forced hang")
        }
        XCTAssertEqual(m.probe, "—")
        m.refreshDevices()
        let wedgedLoaded = await waitLoaded(m)
        XCTAssertTrue(wedgedLoaded)
        XCTAssertEqual(m.devicesError, AvSummary.scanTimedOut)
        XCTAssertEqual(m.probe, "—", "timeout must not probe while the scan is wedged")
        // The worker's eventual landing owns stream startup: release the
        // wedge and the failure completion starts them.
        wedge.signal()
        await TestWait.until { m.probe != "—" }
        XCTAssertNotEqual(m.probe, "—")
        XCTAssertEqual(m.devicesError, "scan_stuck: forced hang")
        m.stopLevelPolling()
    }

    func testTimeoutDrainsPendingHeal() async throws {
        // A speaker test on a stale pick triggers a rescan; when that
        // rescan wedges, the timeout must un-strand the .running phase
        // (wedge outcome keeps the pick) instead of stranding it forever.
        let m = withCleanMicDefaults { AvPanelModel() }
        m.scanTimeout = 0.2
        let wedge = DispatchSemaphore(value: 0)
        m.deviceRunner = {
            _ = wedge.wait(timeout: .now() + TestWait.hangCeiling)
            throw CoreCallError.failed("scan_stuck: forced hang")
        }
        m.speakerDevice = "ostmac-no-such-device"
        m.runTonePlay()
        XCTAssertEqual(m.speakerPhase, .running)
        await TestWait.until { m.speakerPhase == .failed }
        XCTAssertEqual(m.speakerPhase, .failed, "timeout must drain the pending heal")
        XCTAssertTrue(m.speakerResult.contains("kept"))
        XCTAssertEqual(m.devicesError, AvSummary.scanTimedOut)
        wedge.signal() // the wedged landing drops (superseded generation)
        m.stopLevelPolling()
    }

    func testRescanCoalescesWhileWedged() async throws {
        // Gated first scan + fast rescan: no second worker runs until
        // the first drains (one device worker); the newest request wins.
        let m = withCleanMicDefaults { AvPanelModel() }
        m.scanTimeout = 10
        let firstGate = DispatchSemaphore(value: 0)
        let secondRan = LockedFlag()
        m.deviceRunner = {
            _ = firstGate.wait(timeout: .now() + TestWait.hangCeiling)
            return try self.fakeDevices(inputs: ["Old Mic"], outputs: ["Old Spk"])
        }
        m.refreshDevices()
        m.deviceRunner = {
            secondRan.set()
            return try self.fakeDevices(inputs: ["New Mic"], outputs: ["New Spk"])
        }
        m.rescanDevices()
        // Negative window: the rescan must NOT run a second worker while
        // the first is still parked.
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(secondRan.value, "rescan must coalesce, not spawn a second worker")
        firstGate.signal()
        let rescanLoaded = await waitLoaded(m)
        XCTAssertTrue(rescanLoaded)
        await TestWait.until { secondRan.value }
        await TestWait.until { m.micDevices == ["New Mic"] }
        XCTAssertEqual(m.micDevices, ["New Mic"])
        XCTAssertEqual(m.speakerDevices, ["New Spk"])
        m.stopLevelPolling()
    }

    func testInvalidateDropsLateLanding() async throws {
        let m = withCleanMicDefaults { AvPanelModel() }
        m.scanTimeout = 10
        let gate = DispatchSemaphore(value: 0)
        m.deviceRunner = {
            _ = gate.wait(timeout: .now() + TestWait.hangCeiling)
            return try self.fakeDevices()
        }
        m.refreshDevices()
        try? await Task.sleep(nanoseconds: 100_000_000)
        m.invalidate()
        XCTAssertFalse(m.devicesLoaded)
        XCTAssertNil(m.devicesError)
        gate.signal()
        // Negative window: the late landing drops — nothing adopts.
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(m.devicesLoaded)
        XCTAssertTrue(m.micDevices.isEmpty)
        XCTAssertNil(m.devicesError)
        // Repeats work after invalidate (reset-in-refresh).
        m.deviceRunner = { try self.fakeDevices() }
        m.refreshDevices()
        let healedLoaded = await waitLoaded(m)
        XCTAssertTrue(healedLoaded)
        XCTAssertEqual(m.micDevices, ["Mic A"])
        m.stopLevelPolling()
    }

    func testRefreshDevicesResetsSynchronously() async throws {
        let m = withCleanMicDefaults { AvPanelModel() }
        m.scanTimeout = 5
        m.deviceRunner = { throw CoreCallError.failed("boom: details") }
        m.refreshDevices()
        let errLoaded = await waitLoaded(m)
        XCTAssertTrue(errLoaded)
        XCTAssertNotNil(m.devicesError)
        // A direct second refresh resets the UI synchronously (no
        // rescan wrapper needed for repeats to work).
        m.deviceRunner = { try self.fakeDevices() }
        m.refreshDevices()
        XCTAssertNil(m.devicesError)
        XCTAssertFalse(m.devicesLoaded)
        let okLoaded = await waitLoaded(m)
        XCTAssertTrue(okLoaded)
        XCTAssertNil(m.devicesError)
        m.stopLevelPolling()
    }
}
