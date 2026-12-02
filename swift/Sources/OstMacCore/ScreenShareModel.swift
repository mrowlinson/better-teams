// ScreenShareModel.swift — P4 split: verbatim move from ScreenShare.swift.
import Combine
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

/// ScreenCaptureKit owner: system picker -> SCStream -> preview + live send.
/// Main-actor published state; picker/stream callbacks hop from wherever
/// SCK invokes them. Never starts capture unless the user taps Share.
@MainActor
public final class ScreenShareModel: NSObject, ObservableObject {
    @Published public private(set) var session = ScreenShareSession()
    @Published public private(set) var permission: ScreenSharePermission = .unknown
    @Published public private(set) var preview: CGImage?
    /// Counters for Diagnostics only (never rendered in the tile).
    @Published public private(set) var framesCaptured = 0
    @Published public private(set) var framesSent = 0
    /// Live-send path (mirrors CameraCapture): VT-encode each frame and
    /// push NALs to the Rust send queue while a live call is up.
    @Published public private(set) var liveSend = false

    public var phase: ScreenSharePhase { session.phase }
    public var sourceLabel: String? {
        session.source.map(ScreenShareSummary.label)
    }

    private var stream: SCStream?
    private var sink: ShareFrameSink?
    /// V4: share-run identity — bumped on every adopt and every stop so
    /// late bring-ups, queued frames and stale stream errors for a
    /// superseded run are dropped, never installed.
    /// P2-B10: internal read so tests can assert run scoping.
    private(set) var runID: UInt64 = 0
    private let runGate = ShareRunGate()
    /// P2-B10: the call session that owns the current run (set at
    /// `start`, cleared when the run ends). Teardown stops only its own
    /// run — never another call's share.
    private weak var owner: AnyObject?
    /// P2-B10: internal read for ownership tests.
    var currentOwner: AnyObject? { owner }
    private let queue = DispatchQueue(label: "dev.ostmac.screenshare")
    /// Queue-confined live-send state (mirrors CameraCapture's boxes).
    private nonisolated let liveBox = ShareEncoderBox()
    private nonisolated let liveFlag = ShareLiveFlag()

    override public init() {
        super.init()
        // top10-menubar: the app holds this lazily — a note here while
        // the launch log still shows zero proves the deferral held.
        ColdStart.noteMediaInit("screenshare.model")
        // --share-denied shot hook: seed + hold the denial state.
        if CommandLine.arguments.contains("--share-denied") {
            permission = .denied
        }
    }

    /// Refresh the cached permission (prompt-free; call on appear and
    /// after Settings trips). Preflight true recovers to authorized;
    /// false never sets denied by itself (see ScreenSharePermission).
    public func refreshPermission() {
        // --share-denied shot hook: the seeded denial holds — never
        // re-probed away, so the denied path renders on any box.
        if CommandLine.arguments.contains("--share-denied") {
            permission = .denied
            return
        }
        if ScreenShareAccess.granted() {
            permission = .authorized
        } else if permission == .authorized {
            permission = .unknown // revoked externally; next failure re-marks
        }
    }

    /// Enable/disable live-send encoding into the call's send queue.
    public func setLiveSend(_ on: Bool) {
        liveSend = on
        liveFlag.set(on)
        if !on { liveBox.reset() }
    }

    /// Share: refresh permission, then present the system source picker.
    /// Denial stays in-state with the Settings hint (never a bare error);
    /// the picker owns the first-run authorization prompt.
    /// P2-B10: `owner` binds the run to the starting call session; only
    /// that owner (or an explicit user Stop) may end it. Ownership is
    /// claimed only when the pick actually begins — a refused start
    /// steals nothing.
    public func start(owner: AnyObject? = nil) {
        refreshPermission()
        guard permission != .denied else { return }
        guard session.beginPick() else { return }
        self.owner = owner
        let picker = SCContentSharingPicker.shared
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = [.singleDisplay, .singleWindow, .singleApplication]
        picker.defaultConfiguration = config
        picker.isActive = true
        picker.maximumStreamCount = 1
        picker.add(self)
        picker.present()
    }

    /// Stop sharing (live, mid-bring-up, or mid-pick — honored now).
    /// P2-B10: the run ends here; stale completions landing later tear
    /// down only their own stream and never touch a newer run's sink,
    /// send permit, or session.
    public func stop() {
        // V4: revoke the send permit FIRST, synchronously — before the
        // async stopCapture lands — so no queued frame or noteFrame may
        // publish after stop.
        setLiveSend(false)
        // V4: invalidate this run before tearing down, so late
        // bring-ups and queued frames for it are dropped.
        runID &+= 1
        runGate.set(runID)
        owner = nil
        preview = nil
        // V4: flush the short final batch instead of dropping its counts.
        if let batch = sink?.takePending(), batch.captured > 0 {
            framesCaptured += batch.captured
            framesSent += batch.sent
        }
        SCContentSharingPicker.shared.remove(self)
        guard session.beginStop() else {
            // V4: stop while picking cancels the picker (beginStop
            // refuses picking — cancel via the picker instead).
            if session.phase == .picking {
                SCContentSharingPicker.shared.isActive = false
                session.didCancelPick()
            }
            // P2-B10: never clear a live run's sink here — a refused
            // beginStop while another run is picking/starting leaves it
            // alone.
            if session.phase != .picking, session.phase != .starting {
                sink = nil
            }
            return
        }
        guard let mine = stream else {
            // Bring-up never built a stream (or already torn down).
            sink = nil
            _ = session.didStop()
            return
        }
        // P2-B10: a stale completion tears down ONLY its own stream; the
        // sink and send permit belong to the run captured here.
        let stoppedSink = sink
        let stoppedRun = runID
        Task { [mine] in
            try? await mine.stopCapture()
            await MainActor.run { [weak self, mine, stoppedRun] in
                guard let self else { return }
                if stoppedRun == self.runID { self.setLiveSend(false) }
                // V4: tear down only the owned stream.
                if self.stream === mine { self.stream = nil }
                if let stoppedSink, self.sink === stoppedSink { self.sink = nil }
                _ = self.session.didStop()
            }
        }
    }

    /// P2-B10: teardown stops only the run this owner started — a pending
    /// picker, bring-up, or live run. Another call's run is left alone.
    /// Ownerless runs (manual start) are treated as our own.
    public func stopIfOwned(by candidate: AnyObject) {
        if let owner, owner !== candidate { return }
        stop()
    }

    // MARK: Picker results (main-actor; observer methods hop here)

    private func adoptPicked(filter: SCContentFilter) {
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
        guard session.didPick(Self.describe(filter: filter)) else { return }
        // V4: bind the sink to this run at enqueue time.
        runID &+= 1
        runGate.set(runID)
        let run = runID
        let sink = ShareFrameSink(
            owner: self, box: liveBox, flag: liveFlag, run: run, gate: runGate)
        self.sink = sink
        Task { await bringUp(filter: filter, sink: sink, run: run) }
    }

    /// P2-B10 test seam: installs a run exactly like `adoptPicked` but
    /// without SCK (no picker/stream/bring-up), so the run-scoped
    /// failure/completion guards are unit-testable headless. SCK
    /// bring-up cannot run in tests; the run identity it would bind is
    /// bound here instead. Returns the run and its sink.
    internal func adoptRunForTest(
        owner newOwner: AnyObject? = nil,
        source: ScreenShareSource = ScreenShareSource(
            id: "display-1x1", kind: .display, name: "1x1")
    ) -> (run: UInt64, sink: ShareFrameSink)? {
        if session.phase == .idle { _ = session.beginPick() }
        guard session.didPick(source) else { return nil }
        if let newOwner { owner = newOwner }
        runID &+= 1
        runGate.set(runID)
        let run = runID
        let sink = ShareFrameSink(
            owner: self, box: liveBox, flag: liveFlag, run: run, gate: runGate)
        self.sink = sink
        return (run, sink)
    }

    private func notePickCancelled() {
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
        session.didCancelPick()
        owner = nil
    }

    private func notePickerFailed(_ error: Error) {
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
        owner = nil
        if !ScreenShareAccess.granted() {
            permission = .denied
            session.didFail("permission denied")
        } else {
            session.didFail(error.localizedDescription)
        }
    }

    // MARK: Stream bring-up / teardown (main-actor)

    private func bringUp(filter: SCContentFilter, sink: ShareFrameSink, run: UInt64) async {
        let config = SCStreamConfiguration()
        config.width = 960
        config.height = 600
        config.minimumFrameInterval = CMTime(value: 1, timescale: 10)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.queueDepth = 4
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
        } catch {
            noteStartFailed(error, run: run, sink: sink)
            return
        }
        // V4: verify stream/run identity at completion — a late bring-up
        // for a stopped run tears its own stream down, never installs it.
        if session.phase == .starting, run == runID, self.sink === sink {
            self.stream = stream
            _ = session.didStart()
        } else {
            // Stopped mid-bring-up: tear the just-started stream down.
            // P2-B10: an obsolete success must not disable the NEW run —
            // state touches apply only while this run is still current.
            try? await stream.stopCapture()
            if run == runID {
                setLiveSend(false)
                if self.sink === sink { self.sink = nil }
                owner = nil
                _ = session.didStop()
            }
        }
    }

    /// P2-B10: a catch-all failure must not fire for a superseded run.
    /// Stale bring-up failures return without touching the new run's
    /// sink, send permit, owner, or session. Internal so the run-scoping
    /// is unit-testable headless (SCK bring-up cannot run in tests).
    func noteStartFailed(_ error: Error, run: UInt64, sink: ShareFrameSink) {
        guard run == runID, session.phase == .starting else { return }
        if self.sink === sink { self.sink = nil }
        setLiveSend(false)
        owner = nil
        if !ScreenShareAccess.granted() {
            permission = .denied
            session.didFail("permission denied")
        } else {
            session.didFail(error.localizedDescription)
        }
    }

    /// Stream died on its own (source closed, system interrupted): fail
    /// unless we are already stopping (expected) or idle (late callback).
    /// V4: the supplied stream identity decides — a late error from a
    /// superseded stream is ignored, never tears down the live one.
    /// P2-B10: the dead run is invalidated (run bump), so late in-flight
    /// frames from it are dropped instead of resurrecting the preview.
    /// Internal for the same headless-test reason as `noteStartFailed`.
    func noteStreamDied(_ stream: SCStream, _ error: Error) {
        guard stream === self.stream else { return }
        guard session.phase == .live else { return }
        runID &+= 1
        runGate.set(runID)
        owner = nil
        setLiveSend(false)
        preview = nil
        if let batch = sink?.takePending(), batch.captured > 0 {
            framesCaptured += batch.captured
            framesSent += batch.sent
        }
        self.stream = nil
        sink = nil
        session.didFail("stream ended")
    }

    /// One publish tick: the latest preview + exact coalesced counters.
    /// V4: late batches from a stopped run are dropped — they must not
    /// resurrect the preview or double-count after stop.
    /// P2-B10: internal (was fileprivate) so run-scoping is testable.
    func noteFrame(image: CGImage, captured: Int, sent: Int, run: UInt64) {
        guard run == runID else { return }
        preview = image
        framesCaptured += captured
        framesSent += sent
    }

    /// Filter -> pure source descriptor (style + content-rect size; SCK
    /// exposes no display/window names on the macOS 14 floor).
    static func describe(filter: SCContentFilter) -> ScreenShareSource {
        let kind: ScreenShareSource.Kind
        if filter.style == .window {
            kind = .window
        } else if filter.style == .application {
            kind = .app
        } else {
            kind = .display
        }
        let rect = filter.contentRect
        let dims = "\(Int(rect.width))×\(Int(rect.height))"
        return ScreenShareSource(id: "\(kind.rawValue)-\(dims)", kind: kind, name: dims)
    }
}

// MARK: - SCK callbacks (hop to main; never block the SCK queues)

extension ScreenShareModel: SCContentSharingPickerObserver {
    public nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker, didCancelFor stream: SCStream?
    ) {
        Task { @MainActor [weak self] in self?.notePickCancelled() }
    }

    public nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
        for stream: SCStream?
    ) {
        Task { @MainActor [weak self] in self?.adoptPicked(filter: filter) }
    }

    public nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor [weak self] in self?.notePickerFailed(error) }
    }
}

extension ScreenShareModel: SCStreamDelegate {
    public nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in self?.noteStreamDied(stream, error) }
    }
}

// MARK: - Frame sink (sample queue)

/// Queue-side SCK output: complete frames -> preview CGImage + optional
/// VT-encode + send-queue push. Publish hops to main via the weak owner.
/// P2-B10: internal (was private) so run-scoped failure/completion paths
/// that name this type are unit-testable headless.
final class ShareFrameSink: NSObject, SCStreamOutput, @unchecked Sendable {
    private weak var owner: ScreenShareModel?
    private let box: ShareEncoderBox
    private let flag: ShareLiveFlag
    /// V4: the run this sink was enqueued for — frames for a revoked run
    /// are dropped at the gate, never encoded or published.
    private let run: UInt64
    private let gate: ShareRunGate
    /// Batch state, lock-guarded: stop() takes the pending remainder
    /// synchronously from the main actor while the sample queue may be
    /// producing (V4 flush).
    private let batchLock = NSLock()
    private var lastPublishMs: UInt64?
    private var pendingCaptured = 0
    private var pendingSent = 0

    init(
        owner: ScreenShareModel, box: ShareEncoderBox, flag: ShareLiveFlag,
        run: UInt64, gate: ShareRunGate
    ) {
        self.owner = owner
        self.box = box
        self.flag = flag
        self.run = run
        self.gate = gate
    }

    func stream(
        _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard gate.get() == run else { return } // revoked run: drop
        guard type == .screen else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
            let raw = attachments.first?[SCStreamFrameInfo.status] as? Int,
            SCFrameStatus(rawValue: raw) == .complete,
            let pixels = sampleBuffer.imageBuffer
        else { return }
        var sent = false
        if flag.get() {
            // HWACCEL: the ScreenCaptureKit IOSurface buffer goes straight
            // to the hardware encoder (was: a per-frame pack copy).
            do {
                let nals = try box.encode(pixelBuffer: pixels)
                // P2-B10: Stop Sharing is a send barrier — re-check AFTER
                // the (slow) encode, before the push. A stop landing
                // mid-encode revokes the run; those bytes must never be
                // sent. The frame still counts as captured (it was).
                if gate.get() == run, flag.get(), !nals.isEmpty {
                    _ = try RustCore.videoSendPush(nals: nals)
                    sent = true
                }
            } catch {
                // Transient: the frame still previews, the next one retries.
                // Nothing replaces a dropped frame (no black-IDR fallback:
                // an idle or camera-off sender sends no video).
            }
        }
        note(pixels: pixels, sent: sent)
    }

    /// Count every frame; publish the latest preview at most 4Hz.
    /// The preview CGImage is only made for a published frame (was: one
    /// per captured frame, 3 of 4 thrown away by the gate). V4: counting
    /// is separate from rendering — a failed conversion keeps the batch
    /// for the next publish or the stop-path flush, never zeroes it.
    private func note(pixels: CVPixelBuffer, sent: Bool) {
        batchLock.lock()
        pendingCaptured += 1
        if sent { pendingSent += 1 }
        let now = SharePreviewGate.nowMs()
        guard SharePreviewGate.shouldPublish(nowMs: now, lastMs: lastPublishMs) else {
            batchLock.unlock()
            return
        }
        lastPublishMs = now
        let captured = pendingCaptured
        let sentCount = pendingSent
        batchLock.unlock()
        // A copy on purpose: the preview outlives this callback, and
        // holding ScreenCaptureKit's own surface would starve its small
        // buffer queue (4Hz preview only; the encode path is zero-copy).
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image) == noErr,
              let image
        else { return }
        batchLock.lock()
        pendingCaptured -= min(pendingCaptured, captured)
        pendingSent -= min(pendingSent, sentCount)
        batchLock.unlock()
        publish(image: image, captured: captured, sent: sentCount)
    }

    /// V4: take the undelivered remainder for the stop-path flush (the
    /// model adds it to the counters synchronously — no render).
    func takePending() -> (captured: Int, sent: Int) {
        batchLock.lock()
        defer { batchLock.unlock() }
        let out = (pendingCaptured, pendingSent)
        pendingCaptured = 0
        pendingSent = 0
        return out
    }

    private func publish(image: CGImage, captured: Int, sent: Int) {
        Task { @MainActor [weak owner = self.owner, run = self.run] in
            owner?.noteFrame(image: image, captured: captured, sent: sent, run: run)
        }
    }
}

/// V4: NSLock-guarded share-run identity (sample-queue use from a
/// @MainActor class). The model bumps it on adopt and stop; the sink
/// compares its bound run against it.
/// P2-B10: internal (was private) — named in `ShareFrameSink`'s
/// internal initializer.
final class ShareRunGate: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    func set(_ run: UInt64) {
        lock.lock(); defer { lock.unlock() }; value = run
    }
    func get() -> UInt64 {
        lock.lock(); defer { lock.unlock() }; return value
    }
}

/// NSLock-guarded live-send flag (sample-queue use from a @MainActor class).
/// P2-B10: internal (was private) — see `ShareRunGate`.
final class ShareLiveFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }; value = on
    }
    func get() -> Bool {
        lock.lock(); defer { lock.unlock() }; return value
    }
}

/// Queue-confined stream encoder: created lazily at first live frame,
/// recreated when capture dims change. Encode runs off the lock.
/// P2-B10: internal (was private) — see `ShareRunGate`.
final class ShareEncoderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var encoder: H264StreamEncoder?
    private var dims = (0, 0)

    /// HWACCEL: the capture buffer (IOSurface) goes straight to the
    /// hardware encoder — no pack copy.
    func encode(pixelBuffer: CVPixelBuffer) throws -> [Data] {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        lock.lock()
        if encoder == nil || dims != (width, height) {
            encoder = H264StreamEncoder(width: width, height: height, path: "screen-share")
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
    }
}
