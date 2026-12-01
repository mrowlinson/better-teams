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
    private var runID: UInt64 = 0
    private let runGate = ShareRunGate()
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
    public func start() {
        refreshPermission()
        guard permission != .denied else { return }
        guard session.beginPick() else { return }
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
    public func stop() {
        // V4: revoke the send permit FIRST, synchronously — before the
        // async stopCapture lands — so no queued frame or noteFrame may
        // publish after stop.
        setLiveSend(false)
        // V4: invalidate this run before tearing down, so late
        // bring-ups and queued frames for it are dropped.
        runID &+= 1
        runGate.set(runID)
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
            sink = nil
            return
        }
        guard let mine = stream else {
            // Bring-up never built a stream (or already torn down).
            sink = nil
            _ = session.didStop()
            return
        }
        Task { [mine] in
            try? await mine.stopCapture()
            await MainActor.run { [weak self, mine] in
                guard let self else { return }
                self.setLiveSend(false)
                // V4: tear down only the owned stream.
                if self.stream === mine { self.stream = nil }
                self.sink = nil
                _ = self.session.didStop()
            }
        }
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

    private func notePickCancelled() {
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
        session.didCancelPick()
    }

    private func notePickerFailed(_ error: Error) {
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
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
            noteStartFailed(error)
            return
        }
        // V4: verify stream/run identity at completion — a late bring-up
        // for a stopped run tears its own stream down, never installs it.
        if session.phase == .starting, run == runID, self.sink === sink {
            self.stream = stream
            _ = session.didStart()
        } else {
            // Stopped mid-bring-up: tear the just-started stream down.
            try? await stream.stopCapture()
            setLiveSend(false)
            if self.sink === sink { self.sink = nil }
            _ = session.didStop()
        }
    }

    private func noteStartFailed(_ error: Error) {
        setLiveSend(false)
        sink = nil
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
    private func noteStreamDied(_ stream: SCStream, _ error: Error) {
        guard stream === self.stream else { return }
        guard session.phase == .live else { return }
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
    fileprivate func noteFrame(image: CGImage, captured: Int, sent: Int, run: UInt64) {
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
private final class ShareFrameSink: NSObject, SCStreamOutput, @unchecked Sendable {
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
                // Empty = rate-control drop: nothing to send.
                if !nals.isEmpty {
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
private final class ShareRunGate: @unchecked Sendable {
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
private final class ShareLiveFlag: @unchecked Sendable {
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
private final class ShareEncoderBox: @unchecked Sendable {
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
