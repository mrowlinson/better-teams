// AvPanelModel.swift — P4 split: verbatim move from AvPanelView.swift.
import Combine
import CoreGraphics
import Foundation

@MainActor
public final class AvPanelModel: ObservableObject {
    // Devices (real names; picks persisted).
    @Published public var micDevices: [String] = []
    @Published public var speakerDevices: [String] = []
    @Published public var devicesLoaded = false
    /// Non-nil when the last scan timed out or failed (shown in the
    /// pickers' empty state with a Rescan button; nil on success).
    @Published public var devicesError: String?
    /// Scan budget in seconds (N=10: Rust-side lock budgets alone can
    /// burn 46s worst-case, so the UI must give up first). Injectable
    /// for tests; the wedged FFI thread keeps burning in the
    /// background, but the UI never spins past this.
    public var scanTimeout: TimeInterval = 10
    /// Device enumeration entry point (default: cpal via FFI).
    /// Injected by tests (`--av-scan-stuck` forces a hang for shots).
    /// `@Sendable`: `refreshDevices` transfers it into `@Sendable`
    /// detached work, so anything it captures must be Sendable too.
    public var deviceRunner: @Sendable () throws -> AudioDevices = {
        try RustCore.audioDevices()
    }
    /// Monotonic scan id: late completions from a superseded scan drop.
    private var scanGeneration = 0
    /// One device worker: true while a scan worker owns the FFI thread.
    /// A refresh that arrives mid-scan coalesces — the newest request
    /// supersedes any older pending one and runs when the worker drains —
    /// so rescans never pile up wedged threads.
    private var scanInFlight = false
    /// Newest coalesced scan (generation + runner), run by the draining
    /// worker. Nil when no refresh arrived mid-scan.
    private var pendingScan: (generation: Int, runner: @Sendable () throws -> AudioDevices)?
    /// Persisted picks live here (tests swap in an isolated suite; the
    /// app uses standard). Every mic/speaker read and write routes
    /// through this, so the confirmed-routes-only persistence contract
    /// is verifiable without touching the machine-global defaults that
    /// every concurrent test process on this host also writes.
    static var defaults: UserDefaults = .standard

    @Published public var micDevice: String? {
        didSet { Self.defaults.set(micDevice, forKey: Self.micKey) }
    }
    /// Effective speaker route (nil = System Default). Persisted on every
    /// assignment — so only confirmed routes are ever assigned here (scan
    /// adoption, observed heal, confirmed reroute); requests live in
    /// `requestedSpeaker` until the core confirms them.
    @Published public var speakerDevice: String? {
        didSet { Self.defaults.set(speakerDevice, forKey: Self.speakerKey) }
    }
    /// In-flight speaker request (nil when settled). The display and the
    /// persisted default stay on `speakerDevice` until confirmation.
    @Published public var requestedSpeaker: String?
    /// Last speaker-reroute failure (nil when the route is healthy). A
    /// denied or stale completion keeps the effective route and lands here.
    @Published public var speakerError: String?
    /// Serializes concurrent reroute requests: a superseded completion
    /// drops instead of showing a stale route as active.
    private var speakerRequestGen = 0
    public static let micKey = "om.av.micDevice"
    public nonisolated static let speakerKey = "om.av.speakerDevice"

    // Test state.
    @Published public var micPhase = TestPhase.idle
    @Published public var micResult = "Not tested"
    @Published public var speakerPhase = TestPhase.idle
    @Published public var speakerResult = "Not tested"

    // Live level (0..1). levelLive=false = no input right now.
    @Published public var level = 0.0
    @Published public var levelLive = false

    // Mic TCC denial: the panel shows the fix-it hint until granted.
    @Published public var micDenied = false
    /// --av-mic-denied shot hook: seed + hold the denial state.
    private let denyPreview: Bool
    /// unknown_device follow-up: which pick the rescan must heal.
    private enum HealKind { case mic, speaker }
    private var pendingHeal: HealKind?

    // Diagnostics (collapsed by default; raw core output lives here).
    @Published public var diagExpanded = false
    @Published public var caps = "—"
    @Published public var probe = "—"
    @Published public var check = "idle"
    @Published public var dry = "idle"
    @Published public var decode = "idle"
    @Published public var remoteImage: CGImage?
    @Published public var decodedImage: CGImage?
    @Published public var loop = "idle"

    /// Main-actor timer, but deinit is nonisolated: unchecked access is
    /// safe (scheduled/invalidated on the main thread only).
    private nonisolated(unsafe) var levelTimer: Timer?
    private var levelSampling = false
    /// Meter demand from visible owners (the UI forwards its refcounted
    /// leases). The scan completion starts sampling only when demand
    /// holds and the scan succeeded — never on failure/timeout, never
    /// with no one watching. Per-tick gates (permission, test ownership)
    /// still apply inside `pollLevel`.
    private var levelDemand = false
    /// Close epoch: `invalidate()` bumps it; sample/test completions that
    /// started before the bump drop instead of publishing to a closed
    /// owner.
    private var closeEpoch = 0

    /// Test seam: true while the meter timer is armed.
    var isLevelPolling: Bool { levelTimer != nil }

    deinit {
        // Owner death stops the meter: the timer is runloop-retained and
        // would otherwise outlive the model on weak-self ticks.
        levelTimer?.invalidate()
    }

    public init() {
        micDevice = Self.defaults.string(forKey: Self.micKey)
        speakerDevice = Self.defaults.string(forKey: Self.speakerKey)
        denyPreview = CommandLine.arguments.contains("--av-mic-denied")
        if denyPreview {
            micDenied = true
            micPhase = .failed
            micResult = AvSummary.micDenied
        }
        // --av-scan-stuck shot hook: force a wedged scan so the timeout
        // UI (error + Rescan) is demonstrable without bad hardware.
        if CommandLine.arguments.contains("--av-scan-stuck") {
            deviceRunner = {
                Thread.sleep(forTimeInterval: 120)
                throw CoreCallError.failed("scan_stuck: forced hang")
            }
        }
        // --av-scan-fake shot hook: canned devices so the resolved-picker
        // state is demonstrable on machines whose HAL wedges the real scan.
        if CommandLine.arguments.contains("--av-scan-fake") {
            deviceRunner = {
                AudioDevices(
                    ok: true, inputs: ["MacBook Pro Microphone"],
                    outputs: ["MacBook Pro Speakers"],
                    default_input: "MacBook Pro Microphone",
                    default_output: "MacBook Pro Speakers")
            }
        }
    }

    /// Off-main runner: `work` runs detached, `apply` publishes on-main.
    /// `apply` is `@Sendable @MainActor` so hopping it into the
    /// detached `@Sendable` closure is race-free.
    private func run<T: Sendable>(
        _ apply: @escaping @Sendable @MainActor (Result<T, Error>) -> Void,
        work: @escaping @Sendable () throws -> T
    ) {
        Task.blocking(priority: .userInitiated) {
            let result: Result<T, Error>
            do { result = .success(try work()) } catch { result = .failure(error) }
            await MainActor.run {
                apply(result)
            }
        }
    }

    // MARK: Devices

    public func refreshDevices() {
        scanGeneration += 1
        let generation = scanGeneration
        let runner = deviceRunner
        // NaN/infinite/negative budgets can trap the sleep conversion
        // or sleep forever; clamp to a finite bound (feeds the timeout
        // arm below).
        let budget = TimeoutClamp.seconds(scanTimeout, default: 10)
        // Reset-in-refresh: every scan starts from the unresolved UI so
        // a repeat (rescan after timeout/failure, post-invalidate call,
        // or a direct second call) behaves like the first scan.
        devicesLoaded = false
        devicesError = nil
        guard !scanInFlight else {
            // One device worker: the running scan owns the FFI thread;
            // the newest request supersedes any older pending one.
            pendingScan = (generation, runner)
            armScanTimeout(generation: generation, budget: budget)
            return
        }
        scanInFlight = true
        runScan(generation: generation, runner: runner)
        armScanTimeout(generation: generation, budget: budget)
    }

    /// Timeout arm for `refreshDevices`: only the current generation
    /// resolves, and only while still scanning.
    private func armScanTimeout(generation: Int, budget: TimeInterval) {
        // Timeout: a wedged HAL/driver can hold the cpal call forever,
        // so the UI gives up at N seconds and shows the error state.
        // The worker keeps its own lifetime — a late landing still
        // applies (same generation clears the error).
        Task.blocking(priority: .utility) {
            try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
            await MainActor.run { [weak self] in
                self?.scanTimedOut(generation: generation)
            }
        }
    }

    /// One scan worker: applies its result only for the current
    /// generation, then drains the coalesced queue (newest pending
    /// scan runs next) or parks the worker.
    private func runScan(
        generation: Int,
        runner: @escaping @Sendable () throws -> AudioDevices
    ) {
        run({ [weak self] (r: Result<AudioDevices, Error>) in
            guard let self else { return }
            if generation == self.scanGeneration {
                switch r {
                case let .success(d):
                    self.micDevices = d.inputs
                    self.speakerDevices = d.outputs
                    // Adopt the system default only when the user never picked.
                    if self.micDevice == nil { self.micDevice = d.default_input }
                    // The unset speaker stays nil ("System Default"): the
                    // OS default is followed live instead of freezing the
                    // current device's name into the persisted default.
                    self.devicesError = nil
                    self.drainHeal(devices: d)
                case let .failure(e):
                    self.micDevices = []
                    self.speakerDevices = []
                    self.devicesError = AvSummary.friendlyError(e)
                    self.drainHeal(devices: nil)
                }
                self.devicesLoaded = true
                // Safe-stream gating: probe + meter start only from a
                // real worker completion — chained after enumeration so
                // CoreAudio setup never contends with the device scan
                // (concurrent probes wedge some drivers). Never from the
                // timeout path while the worker may still be wedged. The
                // meter additionally needs live demand and a successful
                // scan (never on failure, never unwatched).
                self.refreshProbe()
                self.startLevelPollingIfReady()
            }
            self.drainScanQueue()
        }, work: { try runner() })
    }

    /// The worker finished (applied or dropped): run the newest
    /// coalesced scan, or park the worker when the queue is empty.
    private func drainScanQueue() {
        guard let next = pendingScan else {
            scanInFlight = false
            return
        }
        pendingScan = nil
        runScan(generation: next.generation, runner: next.runner)
    }

    /// Timeout arm for `refreshDevices`: UI-only resolution. Only the
    /// current generation flips, and only while still scanning. The
    /// worker keeps its lifetime (a late landing still clears this
    /// error); no probe/meter starts here — streams gate on worker
    /// completion, never on a timeout over a wedged scan.
    private func scanTimedOut(generation: Int) {
        guard generation == scanGeneration, !devicesLoaded else { return }
        micDevices = []
        speakerDevices = []
        devicesError = AvSummary.scanTimedOut
        devicesLoaded = true
        // Un-strand a mic/speaker test waiting on the rescan: with no
        // device list the wedge outcome keeps the pick (.failed, never
        // .running forever). A late worker landing re-drains with data.
        drainHeal(devices: nil)
    }

    /// Close/teardown: drop every in-flight scan result (worker,
    /// pending, and timeout arms), clear queued rescans, stop the
    /// meter, and strand in-flight sample/test completions (they drop on
    /// the close epoch instead of publishing to a closed owner). A later
    /// `refreshDevices` starts clean (reset-in-refresh).
    public func invalidate() {
        scanGeneration += 1
        closeEpoch += 1
        pendingScan = nil
        stopLevelPolling()
    }

    /// unknown_device follow-up: the rescan just landed — heal a true
    /// unplug to the system default, keep the pick on a wedge/empty list.
    private func drainHeal(devices d: AudioDevices?) {
        guard let kind = pendingHeal else { return }
        pendingHeal = nil
        switch kind {
        case .mic:
            micPhase = .failed
            switch AvHeal.action(pick: micDevice, devices: d?.inputs ?? []) {
            case .valid:
                micResult = AvSummary.deviceBack
            case .wedge:
                micResult = AvSummary.wedgeKept(micDevice)
            case .unplugged:
                micDevice = d?.default_input
                micResult = AvSummary.healedMic(d?.default_input)
            }
        case .speaker:
            speakerPhase = .failed
            switch AvHeal.action(pick: speakerDevice, devices: d?.outputs ?? []) {
            case .valid:
                speakerResult = AvSummary.deviceBack
            case .wedge:
                speakerResult = AvSummary.wedgeKept(speakerDevice)
            case .unplugged:
                // Heal to the live System Default (nil), never to a
                // frozen device name — the pick keeps following the OS.
                speakerDevice = nil
                speakerResult = AvSummary.healedSpeaker(nil)
            }
        }
    }

    /// Unplug/replug recovery: stop the meter, rescan, restart it
    /// (the reset lives in `refreshDevices`, so every entry repeats).
    public func rescanDevices() {
        stopLevelPolling()
        refreshDevices()
    }

    // MARK: Live level

    /// Owner-side demand: the visible UI holds a lease while at least one
    /// meter is shown and releases it when the last one hides. Arming
    /// needs a successful scan on top of demand; releasing stops the
    /// meter. Distinct owners hold distinct leases on their own side
    /// (the UI refcounts them) — one owner's release never stops another
    /// owner's meter.
    public func setLevelDemand(_ wanted: Bool) {
        levelDemand = wanted
        if wanted { startLevelPollingIfReady() } else { stopLevelPolling() }
    }

    /// Arm the meter only for live demand on a successful scan. The
    /// scan completion is the only auto-start site (never the timeout
    /// path, never a failure landing, never with no one watching).
    private func startLevelPollingIfReady() {
        guard levelDemand, devicesLoaded, devicesError == nil, levelTimer == nil else { return }
        startLevelPolling()
    }

    public func startLevelPolling() {
        guard levelTimer == nil else { return }
        levelTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pollLevel() }
        }
    }

    public func stopLevelPolling() {
        levelTimer?.invalidate()
        levelTimer = nil
    }

    private func pollLevel() {
        // Meter waits for the device scan, then yields to the mic test
        // (it owns the input stream while recording); resumes after.
        guard devicesLoaded, !levelSampling, micPhase != .running else { return }
        // TCC gate (prompt-free): denial flats the meter + raises the panel
        // hint; not-determined (unknown) is NOT denial — flat meter, no
        // hint, no prompt. The Test button owns the one prompt.
        switch MicAccess.status() {
        case .denied, .restricted:
            micDenied = true
            levelLive = false
            level = 0
            return
        case .authorized:
            break
        default:
            micDenied = false
            levelLive = false
            level = 0
            return
        }
        if !denyPreview { micDenied = false }
        levelSampling = true
        let input = micDevice
        let epoch = closeEpoch
        run({ [weak self] (r: Result<MicLevel, Error>) in
            guard let self else { return }
            self.levelSampling = false
            guard self.closeEpoch == epoch else { return }
            switch r {
            case let .success(v):
                self.levelLive = v.has_input
                self.level = v.has_input ? AvLevel.fraction(db: v.peak_db) : 0
            case .failure:
                self.levelLive = false
                self.level = 0
            }
        }, work: { try RustCore.micLevel(msecs: 150, input: input) })
    }

    // MARK: Tests (routed to the picked devices)

    public func runMicTest() {
        guard micPhase != .running else { return }
        micPhase = .running
        micResult = "Requesting microphone…"
        // The one mic prompt (mirrors startCamera): denial lands in the
        // panel with the Settings hint instead of a core no_input error.
        let epoch = closeEpoch
        Task { [self] in
            guard await MicAccess.requestAccess() else {
                guard self.closeEpoch == epoch else { return }
                micDenied = true
                micPhase = .failed
                micResult = AvSummary.micDenied
                return
            }
            micDenied = false
            micResult = "Recording 3s…"
            let input = micDevice
            let output = speakerDevice
            run({ [weak self] (r: Result<MicTestResult, Error>) in
                guard let self else { return }
                guard self.closeEpoch == epoch else { return }
                switch r {
                case let .success(v):
                    self.micPhase = .done
                    self.micResult = AvSummary.micTest(v)
                case let .failure(e):
                    if AvSummary.isUnknownDevice(e), self.pendingHeal == nil {
                        self.pendingHeal = .mic
                        self.micResult = "Rescanning devices…"
                        self.rescanDevices()
                    } else {
                        self.micPhase = .failed
                        self.micResult = AvSummary.friendlyError(e)
                    }
                }
            }, work: { try RustCore.micTestOn(seconds: 3, input: input, output: output) })
        }
    }

    public func runTonePlay() {
        guard speakerPhase != .running else { return }
        speakerPhase = .running
        speakerResult = "Playing 1s…"
        let output = speakerDevice
        let epoch = closeEpoch
        run({ [weak self] (r: Result<TonePlayResult, Error>) in
            guard let self else { return }
            guard self.closeEpoch == epoch else { return }
            switch r {
            case let .success(v):
                self.speakerPhase = .done
                self.speakerResult = AvSummary.tone(frames: v.frames, msecs: 1000)
            case let .failure(e):
                if AvSummary.isUnknownDevice(e), self.pendingHeal == nil {
                    self.pendingHeal = .speaker
                    self.speakerResult = "Rescanning devices…"
                    self.rescanDevices()
                } else {
                    self.speakerPhase = .failed
                    self.speakerResult = AvSummary.friendlyError(e)
                }
            }
        }, work: { try RustCore.tonePlayOn(msecs: 1000, output: output) })
    }

    // MARK: Speaker route (requested vs effective)

    /// Request the speaker route without a call slot (Settings): the
    /// display and the persisted default change only when the core
    /// confirms the reroute. A denied reroute keeps the effective route
    /// and lands in `speakerError`; a superseded request drops. Nil is
    /// the live System Default — confirming nil clears a frozen name.
    public func requestSpeaker(_ name: String?) {
        guard name != speakerDevice else {
            requestedSpeaker = nil
            speakerError = nil
            return
        }
        speakerRequestGen += 1
        let gen = speakerRequestGen
        let epoch = closeEpoch
        requestedSpeaker = name
        speakerError = nil
        run({ [weak self] (r: Result<SpeakerResult, Error>) in
            guard let self, self.closeEpoch == epoch, gen == self.speakerRequestGen else { return }
            switch r {
            case .success:
                self.speakerDevice = name
                self.requestedSpeaker = nil
                self.speakerError = nil
            case let .failure(e):
                self.requestedSpeaker = nil
                self.speakerError = AvSummary.friendlyError(e)
            }
        }, work: { try RustCore.callSpeaker(name: name) })
    }

    // MARK: Diagnostics (unchanged behavior, raw output)

    public func refreshCaps() {
        run({ [weak self] (r: Result<AvInfo, Error>) in
            guard let self else { return }
            switch r {
            case let .success(v):
                self.caps = "mic=\(v.mic) cam=\(v.camera) disp=\(v.display) pkt=\(v.packetizer)"
            case let .failure(e):
                self.caps = "failed: \(e.localizedDescription)"
            }
        }, work: { try RustCore.avInfo() })
    }

    public func refreshProbe() {
        // The probe opens the input stream (a TCC prompt on fresh
        // machines), so it waits for the Test-owned grant like the meter.
        guard MicAccess.status() == .authorized else {
            probe = AvSummary.probePending
            return
        }
        run({ [weak self] (r: Result<MicProbe, Error>) in
            guard let self else { return }
            switch r {
            case let .success(v):
                self.probe = "input=\(v.input ? "yes" : "no") output=\(v.output ? "yes" : "no")"
            case let .failure(e):
                self.probe = "failed: \(e.localizedDescription)"
            }
        }, work: { try RustCore.micProbe() })
    }

    public func runToneCheck() {
        run({ [weak self] (r: Result<ToneCheckResult, Error>) in
            guard let self else { return }
            switch r {
            case let .success(v):
                self.check = String(
                    format: "echo=%@ delay=%.0fms corr=%.2f",
                    v.detected ? "yes" : "no", v.delay_ms, v.correlation_peak)
            case let .failure(e):
                self.check = "failed: \(e.localizedDescription)"
            }
        }, work: { try RustCore.toneCheck() })
    }

    public func runDryRun() {
        run({ [weak self] (r: Result<DryRunResult, Error>) in
            guard let self else { return }
            switch r {
            case let .success(v):
                self.dry = "a \(v.audio_received)/\(v.audio_sent) echo=\(v.echo_detected ? "yes" : "no")" +
                    " v pkts=\(v.video_packets) nals=\(v.video_nals)"
            case let .failure(e):
                self.dry = "failed: \(e.localizedDescription)"
            }
        }, work: { try RustCore.callDryRun() })
    }

    /// Native round-trip: encode a marker frame, decode it back, show it.
    public func runRoundTrip() {
        decode = "encoding…"
        run({ [weak self] (r: Result<CGImage, Error>) in
            guard let self else { return }
            switch r {
            case let .success(img):
                self.decodedImage = img
                self.decode = "\(img.width)x\(img.height) VT round-trip"
            case let .failure(e):
                self.decode = "failed: \(e.localizedDescription)"
            }
        }, work: {
            let w = 320, h = 240
            var bgra = Data(repeating: 64, count: w * h * 4)
            bgra.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                let p = dst.baseAddress!
                for row in 0 ..< h / 2 {
                    for col in 0 ..< w / 2 {
                        let o = (row * w + col) * 4
                        p.storeBytes(of: UInt8(220), toByteOffset: o, as: UInt8.self)
                        p.storeBytes(of: UInt8(220), toByteOffset: o + 1, as: UInt8.self)
                        p.storeBytes(of: UInt8(220), toByteOffset: o + 2, as: UInt8.self)
                    }
                }
            }
            let (sps, pps, slices) = try H264Encode.encode(
                bgra: bgra, width: w, height: h)
            var nals = [sps, pps]
            nals.append(contentsOf: slices)
            return try H264Decode.decode(nals: nals)
        })
    }

    /// Full join check (offline): VT-encode a marker frame, push the NALs,
    /// run the engine packetize/SRTP/depacketize path, decode the AU back.
    public func runLiveLoopback() {
        loop = "encoding…"
        run({ [weak self] (r: Result<CGImage, Error>) in
            guard let self else { return }
            switch r {
            case let .success(img):
                self.remoteImage = img
                self.loop = "\(img.width)x\(img.height) live loopback"
            case let .failure(e):
                self.loop = "failed: \(e.localizedDescription)"
            }
        }, work: {
            let w = 320, h = 240
            var bgra = Data(repeating: 64, count: w * h * 4)
            bgra.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                let p = dst.baseAddress!
                for row in 0 ..< h / 2 {
                    for col in 0 ..< w / 2 {
                        let o = (row * w + col) * 4
                        p.storeBytes(of: UInt8(40), toByteOffset: o, as: UInt8.self)
                        p.storeBytes(of: UInt8(120), toByteOffset: o + 1, as: UInt8.self)
                        p.storeBytes(of: UInt8(220), toByteOffset: o + 2, as: UInt8.self)
                    }
                }
            }
            guard let enc = H264StreamEncoder(width: w, height: h, path: "loopback") else {
                throw CoreCallError.failed("no VT encoder")
            }
            let nals = try enc.encode(bgra: bgra)
            _ = try RustCore.videoSendPush(nals: nals)
            let lb = try RustCore.liveLoopback()
            guard lb.aus >= 1 else {
                throw CoreCallError.failed("loopback produced no AU")
            }
            let poll = try RustCore.videoPollIncoming()
            guard let au = poll.au else {
                throw CoreCallError.failed("incoming queue empty")
            }
            guard let img = try H264StreamDecoder(path: "loopback").decode(nals: au.nals) else {
                throw CoreCallError.failed("no slice NALs in AU")
            }
            return img
        })
    }

    /// Round-trip a synthetic I420 frame through the remote slot and show it.
    public func runRemoteLoopback() {
        run({ [weak self] (r: Result<CGImage, Error>) in
            guard let self else { return }
            switch r {
            case let .success(img):
                self.remoteImage = img
                self.decode = "\(img.width)x\(img.height) remote-slot loopback"
            case let .failure(e):
                self.decode = "failed: \(e.localizedDescription)"
            }
        }, work: {
            // 64x64 mid-gray I420 with a bright quadrant marker.
            let w = 64, h = 64
            var y = Data(repeating: 128, count: w * h)
            for row in 0 ..< h / 2 {
                for col in 0 ..< w / 2 { y[row * w + col] = 220 }
            }
            var i420 = y
            i420.append(Data(repeating: 128, count: w * h / 4))
            i420.append(Data(repeating: 128, count: w * h / 4))
            try RustCore.videoPushRemote(i420: i420, width: w, height: h)
            let poll = try RustCore.videoPollRemote()
            guard let f = poll.frame,
                  let img = YUVConvert.cgImage(i420: f.data, width: f.width, height: f.height)
            else {
                throw CoreCallError.failed("remote loopback empty")
            }
            return img
        })
    }
}
