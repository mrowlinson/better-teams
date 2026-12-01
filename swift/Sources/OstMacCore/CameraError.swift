// CameraError.swift — P4 split: verbatim move from CameraCapture.swift.
import AVFoundation
import Foundation

public enum CameraError: Error, Sendable {
    case noDevice
    case cannotAddInput
    case cannotAddOutput
    /// The requested frame rate is outside 1...60.
    case invalidFPS(Int)
    /// The requested capture size is not positive or exceeds the intake.
    case invalidSize(width: Int, height: Int)
    /// The session never reached running after configuration.
    case sessionFailedToStart
}

extension CameraError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .noDevice:
            return "No camera is available."
        case .cannotAddInput:
            return "The camera could not be opened."
        case .cannotAddOutput:
            return "Camera frames could not be received."
        case .invalidFPS(let fps):
            return "Unsupported frame rate (\(fps)): use 1 to 60 fps."
        case .invalidSize(let width, let height):
            return "Unsupported capture size (\(width) x \(height))."
        case .sessionFailedToStart:
            return "The camera session did not start."
        }
    }
}

/// Pure request spec for `CameraCapture.start`: validated size/rate and
/// the session preset that fits the request. The reported capture size
/// is the preset's size (what the core is told), never the raw request.
public enum CameraCaptureSpec {
    /// Capture size behind a configured preset (what the core is told).
    public static func dims(for preset: AVCaptureSession.Preset) -> (Int, Int)? {
        switch preset {
        case .cif352x288: return (352, 288)
        case .vga640x480: return (640, 480)
        case .hd1280x720: return (1280, 720)
        case .hd1920x1080: return (1920, 1080)
        case .hd4K3840x2160: return (3840, 2160)
        default: return nil
        }
    }

    /// Capture sizes behind each preset (what the core is told).
    public static func presetAndDims(width: Int, height: Int) -> (AVCaptureSession.Preset, Int, Int) {
        if width <= 352, height <= 288 { return (.cif352x288, 352, 288) }
        if width <= 640, height <= 480 { return (.vga640x480, 640, 480) }
        if width <= 1280, height <= 720 { return (.hd1280x720, 1280, 720) }
        if width <= 1920, height <= 1080 { return (.hd1920x1080, 1920, 1080) }
        return (.hd4K3840x2160, 3840, 2160)
    }

    /// Validated request: positive bounded size, 1...60 fps.
    public static func validate(width: Int, height: Int, fps: Int) throws
        -> (AVCaptureSession.Preset, Int, Int, Int)
    {
        guard width > 0, height > 0, width <= 7680, height <= 7680 else {
            throw CameraError.invalidSize(width: width, height: height)
        }
        guard (1...60).contains(fps) else { throw CameraError.invalidFPS(fps) }
        let (preset, w, h) = presetAndDims(width: width, height: height)
        return (preset, w, h, fps)
    }
}
