// DemoClip.swift — P4 split: verbatim move from RecordingsDemo.swift.
import AVFoundation
import CoreGraphics
import Foundation

/// Programmatic demo meeting clip (no binary blob): 48 H.264 frames
/// of the DemoMedia sunset with its disc arcing left→right, so every
/// frame's pixels differ. Rendered once, cached in the temp dir.
public enum DemoClip {
    public static let frameCount = 48
    public static let fps: Int32 = 24
    public static let width = 480
    public static let height = 270

    /// One render at a time: a second caller joins the in-flight render
    /// (condition wait) instead of racing a second writer at the same
    /// output. The render itself runs on the caller's thread.
    private static let renderCond = NSCondition()
    private static var renderInFlight = false

    /// Cached clip URL, rendering on first use. Blocking (encode runs
    /// on the caller's thread; waits are deadline-bounded): demo
    /// callers run this off the main thread.
    ///
    /// The published path only ever holds a completed, playable file:
    /// the render goes to a unique temp URL, is validated, then moves
    /// into place atomically. A corrupt/partial cache entry (failed
    /// render, killed process, legacy partial) re-renders instead of
    /// returning. Failures remove the temp and throw — never a path.
    public static func url() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("om-recordings-demo", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("demo-meeting.mp4")
        renderCond.lock()
        while renderInFlight { renderCond.wait() }
        if isCompleteClip(at: out) {
            renderCond.unlock()
            return out
        }
        renderInFlight = true
        renderCond.unlock()
        defer {
            renderCond.lock()
            renderInFlight = false
            renderCond.broadcast()
            renderCond.unlock()
        }
        // Unique temp: concurrent processes can't collide, and a
        // failed render never leaves a partial at the published path.
        let tmp = dir.appendingPathComponent(
            "demo-meeting-\(UUID().uuidString).part.mp4")
        do {
            try renderHardwareFirst(to: tmp)
            try publishCompleted(tmp: tmp, to: out)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        return out
    }

    /// Validate + atomically publish a rendered temp file. Readers of
    /// the cached path only ever see a completed, playable clip — never
    /// a mid-render prefix or a failed render's partial.
    static func publishCompleted(tmp: URL, to out: URL) throws {
        guard isCompleteClip(at: tmp) else {
            throw MediaFetchError.failed("demo clip render incomplete")
        }
        // Same-directory rename: atomic. Remove-then-move keeps the
        // published path complete-or-absent (never half-written).
        if FileManager.default.fileExists(atPath: out.path) {
            try FileManager.default.removeItem(at: out)
        }
        try FileManager.default.moveItem(at: tmp, to: out)
    }

    /// A path is a publishable clip when it has bytes and a readable
    /// header (the helper rejects moov-less partials). Cheap: header
    /// parse only, no frame decode. The reader lives in HWVideo (the
    /// HWAccel guard bans reader construction anywhere else).
    static func isCompleteClip(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(
            atPath: url.path),
            (attrs[.size] as? UInt64 ?? 0) > 0
        else { return false }
        return HWVideo.clipHeaderValid(at: url)
    }

    /// HWACCEL: hardware encoder required; a refusal is logged and the
    /// clip re-renders with software allowed (never a missing demo clip).
    static func renderHardwareFirst(to url: URL) throws {
        let dims = "\(width)x\(height)"
        do {
            try render(to: url, requireHardware: true)
            // The writer finished under RequireHardware: hardware by contract.
            HWVideo.report(kind: "encode", hw: true, codec: "h264", path: "demo-clip",
                           detail: dims + " assetwriter via=required", fallback: [])
        } catch {
            try? FileManager.default.removeItem(at: url)
            try render(to: url, requireHardware: false)
            HWVideo.report(kind: "encode", hw: false, codec: "h264", path: "demo-clip",
                           detail: dims + " assetwriter via=unknown",
                           fallback: ["require-hw: \(error.localizedDescription)"])
        }
    }

    /// Per-frame writer-readiness budget: the readiness loop below used
    /// to sleep unboundedly when the writer stalled.
    static let readyBudget: TimeInterval = 2
    /// Overall render deadline (frames + finish): every wait in the
    /// render is bounded, so this synchronous call cannot hang forever.
    /// (Sync API: deadline-bounded, not cooperatively cancellable.)
    static let renderDeadline: TimeInterval = 90
    /// Bounded finish wait (the old `done.wait()` never returned when
    /// the writer stalled without calling back).
    static let finishTimeout: TimeInterval = 30

    static func render(
        to url: URL, requireHardware: Bool = true,
        deadline: TimeInterval = renderDeadline
    ) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings = HWVideo.writerVideoSettings(
            codec: .h264, width: width, height: height, requireHardware: requireHardware)
        let input = AVAssetWriterInput(
            mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: attrs)
        guard writer.canAdd(input) else {
            throw MediaFetchError.failed("demo clip writer rejected input")
        }
        writer.add(input)
        writer.startWriting()
        guard writer.status == .writing else {
            throw writer.error.map {
                MediaFetchError.failed("demo clip start: \($0)")
            } ?? MediaFetchError.failed("demo clip writer would not start")
        }
        writer.startSession(atSourceTime: .zero)
        guard writer.status == .writing else {
            throw writer.error.map {
                MediaFetchError.failed("demo clip session: \($0)")
            } ?? MediaFetchError.failed("demo clip writer would not start session")
        }
        let renderBy = Date().addingTimeInterval(deadline)
        for i in 0 ..< frameCount {
            let readyBy = Date().addingTimeInterval(readyBudget)
            while !input.isReadyForMoreMediaData {
                if writer.status != .writing {
                    throw writer.error.map {
                        MediaFetchError.failed("demo clip writer failed frame \(i): \($0)")
                    } ?? MediaFetchError.failed("demo clip writer failed frame \(i)")
                }
                guard Date() < readyBy, Date() < renderBy else {
                    writer.cancelWriting()
                    throw MediaFetchError.failed("demo clip writer not ready frame \(i)")
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
            guard Date() < renderBy else {
                writer.cancelWriting()
                throw MediaFetchError.failed("demo clip render deadline frame \(i)")
            }
            guard let px = makeFrame(i) else {
                writer.cancelWriting()
                throw MediaFetchError.failed("demo clip frame \(i) failed")
            }
            guard adaptor.append(
                px, withPresentationTime: CMTime(
                    value: CMTimeValue(i), timescale: fps))
            else {
                throw writer.error.map {
                    MediaFetchError.failed("demo clip append frame \(i): \($0)")
                } ?? MediaFetchError.failed("demo clip append frame \(i) rejected")
            }
            guard writer.status == .writing else {
                throw writer.error.map {
                    MediaFetchError.failed("demo clip writer failed after frame \(i): \($0)")
                } ?? MediaFetchError.failed("demo clip writer failed after frame \(i)")
            }
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        guard done.wait(timeout: .now() + finishTimeout) == .success else {
            writer.cancelWriting()
            throw MediaFetchError.failed("demo clip finish timed out")
        }
        guard writer.status == .completed else {
            throw writer.error.map {
                MediaFetchError.failed("demo clip finish: \($0)")
            } ?? MediaFetchError.failed("demo clip finish: status \(writer.status.rawValue)")
        }
    }

    /// One sunset frame as an image (demo video call remote feed,
    /// VIDEO1): same pixels as the clip's frame `i` (wraps).
    public static func frameImage(_ i: Int) -> CGImage? {
        guard let buf = makeFrame(((i % frameCount) + frameCount) % frameCount) else { return nil }
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return nil }
        return CGContext(
            data: base, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buf),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        )?.makeImage()
    }

    /// One sunset frame (progress 0…1 across the loop).
    static func makeFrame(_ i: Int) -> CVPixelBuffer? {
        let f = Double(i) / Double(frameCount - 1)
        var px: CVPixelBuffer?
        guard CVPixelBufferCreate(
            nil, width, height, kCVPixelFormatType_32ARGB, nil,
            &px) == kCVReturnSuccess, let buf = px
        else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return nil }
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: base, width: width, height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buf),
            space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        ) else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        let top = CGColor(
            red: 0.13 - 0.06 * f, green: 0.16 - 0.08 * f,
            blue: 0.38 - 0.10 * f, alpha: 1)
        let bottom = CGColor(
            red: 0.98 - 0.55 * f, green: 0.55 - 0.30 * f,
            blue: 0.30 + 0.10 * f, alpha: 1)
        let grad = CGGradient(
            colorsSpace: space, colors: [top, bottom] as CFArray,
            locations: [0, 1])!
        ctx.drawLinearGradient(
            grad, start: CGPoint(x: 0, y: h),
            end: CGPoint(x: 0, y: 0), options: [])
        ctx.setFillColor(CGColor(
            red: 1, green: 0.85 - 0.25 * f, blue: 0.55, alpha: 1))
        let dx = w * (0.15 + 0.55 * f)
        let dy = h * (0.58 - 0.22 * f)
        ctx.fillEllipse(in: CGRect(
            x: dx, y: dy, width: w * 0.14, height: w * 0.14))
        ctx.setFillColor(CGColor(
            red: 0.12, green: 0.20, blue: 0.34, alpha: 0.92))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h * 0.22))
        return buf
    }
}
