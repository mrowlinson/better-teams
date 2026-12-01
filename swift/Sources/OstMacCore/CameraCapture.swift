// CameraCapture.swift — om-av: native macOS camera via AVFoundation.
// Feeds BGRA frames to the Rust camera pump (I420 convert + stats) and
// exposes the session for a SwiftUI preview layer. No V4L2.
import AVFoundation
import Combine
import CoreImage
import Foundation
import Vision

/// AVCapture owner: BGRA frame output -> RustCore.cameraPush. Main-actor
/// published state; delegate callbacks arrive on a private queue.
@MainActor
public final class CameraCapture: NSObject, ObservableObject {
    @Published public private(set) var running = false
    @Published public private(set) var status = "idle"
    @Published public private(set) var lastStats: CameraStats?
    /// Selected camera uniqueID (nil = system default). Persisted.
    @Published public var selectedDeviceID: String? {
        didSet {
            UserDefaults.standard.set(selectedDeviceID, forKey: Self.deviceKey)
            if running, oldValue != selectedDeviceID { restart() }
        }
    }

    public static let deviceKey = "om.av.cameraDeviceID"

    /// Capture session, created on first media use (top10-menubar:
    /// no AVCaptureSession at launch). The box is the main-side handle;
    /// every configure/start/stop runs on its serial session queue.
    /// `sessionAllocated` pins the deferral.
    private var _sessionBox: CaptureSessionBox?
    private var sessionBox: CaptureSessionBox {
        if let b = _sessionBox { return b }
        ColdStart.noteMediaInit("camera.session")
        let b = CaptureSessionBox(session: AVCaptureSession(), queue: queue)
        _sessionBox = b
        return b
    }

    /// The capture session, for attaching a preview layer on main. Never
    /// configure it directly: config/start/stop belong to the session queue.
    public var session: AVCaptureSession { sessionBox.session }

    /// True once the session exists (deferral probe — never allocates).
    public var sessionAllocated: Bool { _sessionBox != nil }
    /// Serial session queue (Apple AVCam pattern): owns all session
    /// configuration, startRunning/stopRunning, and the frame callbacks.
    private let queue = DispatchQueue(label: "dev.ostmac.camera")
    /// Push worker: the AVCapture callback only packs rows, then hands the
    /// buffer here so capture never waits on the core push or VT encode.
    private nonisolated let pushQueue = DispatchQueue(label: "dev.ostmac.camera-push")
    /// Touched from the delegate + push queues; locked for Sendable.
    private nonisolated let pushCount = LockedInt()
    /// Live-send path (om-liveav): VT-encode each frame and push NALs to the
    /// Rust send queue. Box is queue-confined; flag toggles from any thread.
    private nonisolated let liveBox = StreamEncoderBox()
    private nonisolated let liveFlag = LockedFlag()
    /// Reusable pack buffers (checkout on the callback, checkin on the
    /// worker). Steady state allocates nothing per frame.
    private nonisolated let packPool = FramePackPool()
    /// Bounds queued pushes so a slow core/VT drops frames (like
    /// alwaysDiscardsLateVideoFrames did) instead of growing a backlog.
    private nonisolated let pushGate = InFlightGate()
    /// Stats publish at most 1/s (was: every frame to main).
    private nonisolated let statsGate = StatsGate()
    /// Self-view background effect for the live preview (local only).
    /// Processed frames publish to `effectImage` at most every
    /// `effectMinIntervalMs`, one in flight, on `effectQueue` — never on
    /// the push worker, so a slow Vision pass sheds preview frames
    /// without delaying the core push or live send.
    @Published public private(set) var effectImage: CGImage?
    private nonisolated let effectBox = EffectConfigBox()
    private nonisolated let effectQueue = DispatchQueue(label: "dev.ostmac.camera-effect")
    private nonisolated let effectInFlight = LockedFlag()
    private nonisolated let effectGate = IntervalGate()
    /// `nonisolated`: immutable constant, safe from any context.
    nonisolated static let effectMinIntervalMs: UInt64 = 150

    /// Sets the live-preview background effect (main; takes effect on
    /// the next processed frame). Clearing to `.off` drops the last
    /// processed frame so the tile returns to the raw preview at once.
    public func setPreviewEffect(_ effect: BackgroundEffect, custom: CGImage?) {
        effectBox.set(effect: effect, custom: custom)
        if !effect.isOn { effectImage = nil }
    }

    /// Enable/disable live-send encoding (call when a live call connects).
    public func setLiveSend(_ on: Bool) {
        liveFlag.set(on)
        if !on { liveBox.reset() }
    }

    public var liveSend: Bool { liveFlag.get() }

    override public init() {
        selectedDeviceID = UserDefaults.standard.string(forKey: Self.deviceKey)
        super.init()
    }

    /// Cameras available right now (no permission needed to list).
    public static func videoDevices() -> [CameraDevice] {
        let found = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices
        return found.map { CameraDevice(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// Request camera access. True = granted.
    public static func requestAccess() async -> Bool {
        await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .video) { cont.resume(returning: $0) }
        }
    }

    /// Main-side intent: true from start() until stop() or a failed start.
    /// Drops duplicate start() calls made before `running` flips true.
    private var requested = false
    /// Bumped by every start/stop; result hops from the session queue only
    /// apply when they still match, so a stale start can't undo a stop.
    private var generation = 0
    /// Push-path generation: bumped on every stop so frames already
    /// queued on the push worker never reach the released core slot —
    /// they drain (gate + pool released) instead of pushing.
    private nonisolated let frameEpoch = FrameEpoch()

    /// Whether an encoded live batch may still enter the send queue:
    /// live send still on AND no reset (off/stop) happened mid-encode.
    /// Pure so tests pin it.
    nonisolated static func mayPushLiveSend(flagOn: Bool, epoch: UInt64, currentEpoch: UInt64) -> Bool {
        flagOn && epoch == currentEpoch
    }

    /// Whether a finished effect pass may still publish: its config
    /// generation is current and the effect is still on. Stale passes
    /// (effect changed, switched, or turned off mid-pass) drop. Pure so
    /// tests pin it.
    nonisolated static func mayPublishEffect(configVersion: UInt64, currentVersion: UInt64,
                                             effectOn: Bool) -> Bool {
        effectOn && configVersion == currentVersion
    }

    /// Start capture (device picks nearest preset to the request).
    /// Main only snapshots inputs and enqueues; configure + startRunning
    /// run on the session queue, results hop back to main. Idempotent:
    /// a repeat call while starting/running is a no-op, and the queue side
    /// skips reconfiguring a session already running on the same device.
    public func start(width: Int = 320, height: Int = 240, fps: Int = 15) {
        guard !requested, !running else { return }
        let spec: (AVCaptureSession.Preset, Int, Int, Int)
        do {
            spec = try CameraCaptureSpec.validate(width: width, height: height, fps: fps)
        } catch {
            status = "failed: \(error.localizedDescription)"
            return
        }
        requested = true
        generation &+= 1
        let gen = generation
        status = "starting…"
        let deviceID = selectedDeviceID
        sessionBox.run { [weak self] session, box in
            guard let self else { return }
            switch CameraStartPlan.decide(active: box.active, activeDeviceID: box.deviceID, want: deviceID) {
            case .alreadyRunning:
                let stats = try? RustCore.cameraStats()
                Task { @MainActor [weak self] in self?.finishStart(gen: gen, stats: stats, error: nil) }
                return
            case .reconfigure:
                Self.teardown(session, box)
            case .configure:
                Self.teardown(session, box) // clears any partial config
            }
            do {
                box.output = try Self.configure(
                    session, deviceID: deviceID, preset: spec.0, fps: spec.3,
                    delegate: self, queue: box.queue)
            } catch {
                Self.teardown(session, box)
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in self?.finishStart(gen: gen, stats: nil, error: msg) }
                return
            }
            session.startRunning()
            guard session.isRunning else {
                Self.teardown(session, box)
                let msg = CameraError.sessionFailedToStart.localizedDescription
                Task { @MainActor [weak self] in self?.finishStart(gen: gen, stats: nil, error: msg) }
                return
            }
            var begun = false
            do {
                // Report the configured preset's size (what the device
                // actually captures, after fallback), never the request.
                let actual = CameraCaptureSpec.dims(for: session.sessionPreset) ?? (spec.1, spec.2)
                _ = try RustCore.cameraBegin(
                    width: Int32(actual.0), height: Int32(actual.1), fps: Int32(spec.3))
                begun = true
                let stats = try RustCore.cameraStats()
                box.active = true
                box.deviceID = deviceID
                Task { @MainActor [weak self] in self?.finishStart(gen: gen, stats: stats, error: nil) }
            } catch {
                Self.teardown(session, box)
                if begun { try? RustCore.cameraEnd() }
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in self?.finishStart(gen: gen, stats: nil, error: msg) }
            }
        }
    }

    /// Main-side result of a queued start; ignored if a later start/stop
    /// superseded it.
    private func finishStart(gen: Int, stats: CameraStats?, error: String?) {
        guard gen == generation else { return }
        if let error {
            requested = false
            running = false
            status = "failed: \(error)"
        } else {
            if let stats { lastStats = stats }
            running = true
            status = "capturing"
        }
    }

    /// Stops capture; also cancels a start that is still pending.
    /// Bumps the frame epoch first, so pushes already queued on the
    /// worker drain instead of landing after the slot is released.
    public func stop() {
        guard running || requested else { return }
        running = false
        requested = false
        generation &+= 1
        frameEpoch.bump()
        let gen = generation
        status = "stopping…"
        let box = liveBox
        let flag = liveFlag
        sessionBox.run { [weak self] session, sbox in
            let wasActive = sbox.active
            Self.teardown(session, sbox)
            if wasActive { try? RustCore.cameraEnd() }
            flag.set(false)
            box.reset()
            Task { @MainActor [weak self] in
                guard let self, gen == self.generation else { return }
                self.status = "stopped"
            }
        }
    }

    /// Session-queue only: stop the session and drop all inputs/outputs.
    private nonisolated static func teardown(_ session: AVCaptureSession, _ box: CaptureSessionBox) {
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.commitConfiguration()
        box.output = nil
        box.active = false
        box.deviceID = nil
    }

    /// Switch cameras live: stop, then start on the new pick — but only
    /// if nothing superseded the restart (an explicit stop in between,
    /// i.e. the user disabled the camera, cancels it). The stop above
    /// already bumped the generation; bump once more so a start queued
    /// by an earlier restart can't slip through either.
    private func restart() {
        let wasRunning = running
        stop()
        guard wasRunning else { return }
        generation &+= 1
        let gen = generation
        // stop() tears down async on the session queue; re-start after it
        // drains (the queue is serial, so this block runs after teardown).
        queue.async { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, gen == self.generation else { return }
                self.start()
            }
        }
    }

    /// Session-queue only: builds input + BGRA output on `session`. The
    /// preset is the validated request's fit (with a VGA fallback when
    /// the device refuses it); the caller reports the preset's size.
    private nonisolated static func configure(
        _ session: AVCaptureSession, deviceID: String?, preset: AVCaptureSession.Preset, fps: Int,
        delegate: AVCaptureVideoDataOutputSampleBufferDelegate, queue: DispatchQueue
    ) throws -> AVCaptureVideoDataOutput {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if session.canSetSessionPreset(preset) {
            session.sessionPreset = preset
        } else if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        }

        let device: AVCaptureDevice? = if let want = deviceID {
            AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                mediaType: .video, position: .unspecified
            ).devices.first(where: { $0.uniqueID == want })
                ?? AVCaptureDevice.default(for: .video)
        } else {
            AVCaptureDevice.default(for: .video)
        }
        guard let device else {
            throw CameraError.noDevice
        }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CameraError.cannotAddInput }
        session.addInput(input)

        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(delegate, queue: queue)
        guard session.canAddOutput(out) else { throw CameraError.cannotAddOutput }
        session.addOutput(out)

        // Ask for ~fps on the device (best effort).
        if let conn = out.connection(with: .video),
           conn.isVideoMinFrameDurationSupported
        {
            conn.videoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        }
        return out
    }

    /// One throttled effect pass (effect queue): Vision mask on the pixel
    /// buffer, then the tested composite path, published to main. Silent
    /// drops throughout — the tile keeps the last processed frame (or the
    /// raw preview before the first) whenever a pass yields nothing, and
    /// labels that raw fallback explicitly (effects are cosmetic, never
    /// a privacy guarantee — see `BackgroundEffect`).
    private nonisolated func renderEffect(_ effect: BackgroundEffect, custom: CGImage?, version: UInt64,
                                          width w: Int, height h: Int, buffer: CVPixelBuffer) {
        guard effect.isOn else { return }
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, options: [:])
        guard (try? handler.perform([request])) != nil,
              let px = request.results?.first?.pixelBuffer else { return }
        var mask = CIImage(cvPixelBuffer: px)
        let extent = CGRect(origin: .zero, size: CGSize(width: w, height: h))
        let sx = extent.width / max(1, mask.extent.width)
        let sy = extent.height / max(1, mask.extent.height)
        mask = mask.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        guard PersonBackgroundBlur.coverage(of: mask) >= PersonBackgroundBlur.minPersonCoverage else { return }
        let frame = CIImage(cvPixelBuffer: buffer)
        guard let cg = PersonBackgroundBlur.sharedContext.createCGImage(frame, from: extent) else { return }
        let out: CGImage?
        switch effect {
        case .off:
            return
        case .blur:
            out = PersonBackgroundBlur.composite(cg, mask: mask, radius: 18)
        case .replace(let bg):
            guard let bgImage = PersonBackgroundBlur.backgroundImage(for: bg,
                                                                     size: CGSize(width: 480, height: 360)) else { return }
            out = PersonBackgroundBlur.compositeReplace(cg, mask: mask, background: bgImage)
        case .custom:
            if let custom {
                out = PersonBackgroundBlur.compositeReplace(cg, mask: mask, background: custom)
            } else {
                // Custom chosen but the image is gone: blur still hides the room.
                out = PersonBackgroundBlur.composite(cg, mask: mask, radius: 18)
            }
        }
        guard let out else { return }
        // Generation through publication: a newer effect set (change,
        // switch, or off) while this pass ran discards it — stale
        // frames never overwrite the current tile. Checked here (saves
        // the hop) and again on main (closes the hop race: an off in
        // between must win over this frame).
        let (_, _, nowVersion) = effectBox.current()
        guard Self.mayPublishEffect(configVersion: version, currentVersion: nowVersion,
                                    effectOn: effect.isOn) else { return }
        Task { @MainActor [weak self, version] in
            guard let self else { return }
            let (curEffect, _, now) = self.effectBox.current()
            guard Self.mayPublishEffect(configVersion: version, currentVersion: now,
                                        effectOn: curEffect.isOn) else { return }
            self.effectImage = out
        }
    }
}

/// Session-queue decision for a start request (pure; unit-tested).
enum CameraStartPlan: Equatable {
    /// Fresh configure (session idle).
    case configure
    /// Already running on the requested device: no-op.
    case alreadyRunning
    /// Running on a different device: tear down, then configure.
    case reconfigure

    static func decide(active: Bool, activeDeviceID: String?, want: String?) -> CameraStartPlan {
        guard active else { return .configure }
        return activeDeviceID == want ? .alreadyRunning : .reconfigure
    }
}

/// Session-queue confinement for the (non-Sendable) AVCaptureSession and
/// its video output. @unchecked Sendable is sound because `session`'s
/// configuration/start/stop and `output` are only touched inside `run`,
/// whose body executes on the one serial `queue`; main reads the `session`
/// reference solely to attach a preview layer (Apple's AVCam pattern).
private final class CaptureSessionBox: @unchecked Sendable {
    let session: AVCaptureSession
    let queue: DispatchQueue
    /// Session-queue only.
    var output: AVCaptureVideoDataOutput?
    /// Session-queue only: session configured + running + core begun.
    var active = false
    /// Session-queue only: device the active session was configured for.
    var deviceID: String?

    init(session: AVCaptureSession, queue: DispatchQueue) {
        self.session = session
        self.queue = queue
    }

    /// Enqueue `body` on the serial session queue.
    func run(_ body: @escaping @Sendable (AVCaptureSession, CaptureSessionBox) -> Void) {
        queue.async { body(self.session, self) }
    }
}

/// NSLock-guarded counter (delegate-queue use from a @MainActor class).
private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() {
        lock.lock(); defer { lock.unlock() }; value += 1
    }
    var current: Int {
        lock.lock(); defer { lock.unlock() }; return value
    }
}

/// Lock-guarded preview-effect config (main sets, delegate queue reads).
private final class EffectConfigBox: @unchecked Sendable {
    private let lock = NSLock()
    private var effect = BackgroundEffect.off
    private var custom: CGImage?
    /// Bumped on every set: in-flight effect passes carry theirs and
    /// drop the publication when a newer config superseded them.
    private var version: UInt64 = 0
    func set(effect: BackgroundEffect, custom: CGImage?) {
        lock.lock(); defer { lock.unlock() }
        self.effect = effect
        self.custom = custom
        version &+= 1
    }
    func current() -> (BackgroundEffect, CGImage?, UInt64) {
        lock.lock(); defer { lock.unlock() }
        return (effect, custom, version)
    }
}

/// Frame-queue generation (delegate/push queues + main): bumped on
/// every stop so frames queued before it never reach the released core
/// slot — obsolete pushes drain, never land. Lock-guarded.
private final class FrameEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    func bump() {
        lock.lock(); defer { lock.unlock() }; value &+= 1
    }
    var current: UInt64 {
        lock.lock(); defer { lock.unlock() }; return value
    }
}

/// Minimum-interval gate (worker-side use): at most one pass per interval.
private final class IntervalGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastMs: UInt64?
    func take(nowMs: UInt64, minIntervalMs: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let last = lastMs, nowMs < last + minIntervalMs { return false }
        lastMs = nowMs
        return true
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ v: Bool) {
        lock.lock(); defer { lock.unlock() }; value = v
    }
    func get() -> Bool {
        lock.lock(); defer { lock.unlock() }; return value
    }
}

/// Queue-confined stream encoder: created lazily at first live frame,
/// recreated when capture dims change. Encode runs off the lock.
private final class StreamEncoderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var encoder: H264StreamEncoder?
    private var dims = (0, 0)
    /// Bumped on every reset (live-send off / stop): an encode already
    /// in flight carries its pre-encode generation and drops the batch
    /// instead of pushing it after the send permit was revoked.
    private var sendGen: UInt64 = 0

    var generation: UInt64 {
        lock.lock(); defer { lock.unlock() }; return sendGen
    }

    /// HWACCEL: the capture buffer (IOSurface) goes straight to the
    /// hardware encoder — no pack copy.
    func encode(pixelBuffer: CVPixelBuffer) throws -> [Data] {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        lock.lock()
        if encoder == nil || dims != (width, height) {
            encoder = H264StreamEncoder(width: width, height: height, path: "camera")
            dims = (width, height)
        }
        let enc = encoder
        lock.unlock()
        guard let enc else { throw H264EncodeError.session(-1) }
        return try enc.encode(pixelBuffer: pixelBuffer)
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        encoder = nil
        dims = (0, 0)
        sendGen &+= 1
    }
}


// MARK: - Frame delegate (private queue)

/// Locked last-publish timestamp for the stats gate (worker-side use).
private final class StatsGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastMs: UInt64?

    /// True when this publish may go through (records the timestamp).
    func take(nowMs: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard CameraStatsGate.shouldPublish(nowMs: nowMs, lastMs: lastMs) else {
            return false
        }
        lastMs = nowMs
        return true
    }
}

/// Bounded in-flight counter: the callback drops the frame when the push
/// worker is already this deep, so a slow core/VT sheds load instead of
/// queueing latency.
private final class InFlightGate: @unchecked Sendable {
    private let lock = NSLock()
    private var depth = 0
    let limit: Int

    init(limit: Int = 3) { self.limit = limit }

    func enter() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard depth < limit else { return false }
        depth += 1
        return true
    }

    func leave() {
        lock.lock(); defer { lock.unlock() }
        depth = Swift.max(0, depth - 1)
    }
}

/// Small pool of reusable pack buffers. The callback checks one out,
/// packs rows into it, and the push worker checks it back in; extras
/// are dropped. All methods are lock-guarded (two queues touch it).
private final class FramePackPool: @unchecked Sendable {
    private let lock = NSLock()
    private var free: [Data] = []
    let limit: Int

    init(limit: Int = 3) { self.limit = limit }

    /// A buffer of exactly `need` bytes, reused when one fits.
    func checkout(need: Int) -> Data {
        lock.lock(); defer { lock.unlock() }
        if let i = free.firstIndex(where: { $0.count == need }) {
            return free.remove(at: i)
        }
        free.removeAll(where: { $0.count != need })
        return Data(count: need)
    }

    func checkin(_ buf: Data) {
        lock.lock(); defer { lock.unlock() }
        guard free.count < limit, free.allSatisfy({ $0.count == buf.count }) else {
            return
        }
        free.append(buf)
    }
}

extension CameraCapture: AVCaptureVideoDataOutputSampleBufferDelegate {
    public nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixels = sampleBuffer.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return }
        let w = CVPixelBufferGetWidth(pixels)
        let h = CVPixelBufferGetHeight(pixels)
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        guard pushGate.enter() else { return } // worker saturated: drop
        // Pack tightly into a reused buffer (stride may exceed w*4).
        var packed = packPool.checkout(need: w * h * 4)
        packed.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            let d = dst.baseAddress!
            if stride == w * 4 {
                memcpy(d, base, w * h * 4) // tight rows: one copy
            } else {
                for row in 0 ..< h {
                    memcpy(d + row * w * 4, base + row * stride, w * 4)
                }
            }
        }
        // The core push + VT encode run off the callback (serial worker
        // preserves frame order); the callback returns to AVFoundation now.
        let worker = pushQueue
        let pool = packPool
        let gate = pushGate
        let counts = pushCount
        let box = liveBox
        let flag = liveFlag
        let stats = statsGate
        // The capture surface rides to the encoder (read-only; the gate
        // bounds how many are held, AVFoundation recycles them after).
        nonisolated(unsafe) let frame = pixels
        // Self-view effect preview (local only): throttled + one in
        // flight on its own queue, so Vision never slows the push path.
        // No frame is allocated here — the pixel buffer rides read-only.
        // The pass carries its config version and drops the publication
        // when a newer effect set superseded it.
        let (fxEffect, fxCustom, fxVersion) = effectBox.current()
        if fxEffect.isOn, effectInFlight.get() == false,
           effectGate.take(nowMs: CameraStatsGate.nowMs(), minIntervalMs: Self.effectMinIntervalMs) {
            effectInFlight.set(true)
            let fxQueue = effectQueue
            let fxFlight = effectInFlight
            nonisolated(unsafe) let fxPixels = pixels
            fxQueue.async { [weak self] in
                defer { fxFlight.set(false) }
                self?.renderEffect(fxEffect, custom: fxCustom, version: fxVersion,
                                   width: w, height: h, buffer: fxPixels)
            }
        }
        // Generation at capture time: a stop in between invalidates this
        // frame — the worker drains it instead of pushing to the
        // released slot.
        let epoch = frameEpoch.current
        let frameEpochBox = frameEpoch
        worker.async { [weak self] in
            defer {
                pool.checkin(packed)
                gate.leave()
            }
            // Obsolete (pre-stop) frame: drain, never push.
            guard epoch == frameEpochBox.current else { return }
            do {
                let s = try RustCore.cameraPush(
                    pixels: packed, width: w, height: h, fmt: "bgra")
                counts.increment()
                if stats.take(nowMs: CameraStatsGate.nowMs()) {
                    Task { @MainActor [weak self] in self?.lastStats = s }
                }
                if flag.get() {
                    // Live send: VT-encode + push NALs; transient failures
                    // drop the frame and nothing replaces it (no black-IDR
                    // fallback: with the camera off, no video is sent).
                    // The outgoing batch is the RAW frame — the effect tap
                    // above only feeds the self preview. The permit is
                    // re-checked after the encode: a setLiveSend(false) or
                    // stop mid-encode revokes it, and the batch drops
                    // instead of pushing after the send was turned off.
                    let sendEpoch = box.generation
                    do {
                        let nals = try box.encode(pixelBuffer: frame)
                        // Empty = rate-control drop: nothing to send.
                        guard !nals.isEmpty else { return }
                        guard Self.mayPushLiveSend(flagOn: flag.get(), epoch: sendEpoch,
                                                   currentEpoch: box.generation) else { return }
                        _ = try RustCore.videoSendPush(nals: nals)
                    } catch {
                        // First failure surfaces; the rest stay silent.
                        if counts.current == 1 {
                            Task { @MainActor [weak self] in
                                self?.status = "live encode: \(error.localizedDescription)"
                            }
                        }
                    }
                }
            } catch {
                // Push failures are transient; surface at most the first one.
                if counts.current == 0 {
                    Task { @MainActor [weak self] in
                        self?.status = "push failed: \(error.localizedDescription)"
                    }
                }
            }
        }
    }
}
