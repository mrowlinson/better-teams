// CameraStartTests.swift — double-start idempotence (no camera hardware).
import XCTest

@testable import OstMacCore

@MainActor
final class CameraStartTests: XCTestCase {
    func testStartPlanIsIdempotentOnSameDevice() {
        XCTAssertEqual(CameraStartPlan.decide(active: false, activeDeviceID: nil, want: nil), .configure)
        XCTAssertEqual(CameraStartPlan.decide(active: false, activeDeviceID: "a", want: "a"), .configure)
        XCTAssertEqual(CameraStartPlan.decide(active: true, activeDeviceID: nil, want: nil), .alreadyRunning)
        XCTAssertEqual(CameraStartPlan.decide(active: true, activeDeviceID: "a", want: "a"), .alreadyRunning)
        XCTAssertEqual(CameraStartPlan.decide(active: true, activeDeviceID: "a", want: "b"), .reconfigure)
        XCTAssertEqual(CameraStartPlan.decide(active: true, activeDeviceID: nil, want: "b"), .reconfigure)
    }

    /// msg-s4d R11: the request picks a supported preset; the reported
    /// size is the preset's size, never the raw request.
    func testCaptureSpecPicksPresetAndReportsItsDims() throws {
        let tiny = try CameraCaptureSpec.validate(width: 320, height: 240, fps: 15)
        XCTAssertEqual(tiny.0, .cif352x288)
        XCTAssertEqual(tiny.1, 352)
        XCTAssertEqual(tiny.2, 288)
        let mid = try CameraCaptureSpec.validate(width: 640, height: 480, fps: 30)
        XCTAssertEqual(mid.0, .vga640x480)
        XCTAssertEqual(mid.1, 640)
        XCTAssertEqual(mid.2, 480)
        let big = try CameraCaptureSpec.validate(width: 1920, height: 1080, fps: 30)
        XCTAssertEqual(big.0, .hd1920x1080)
        let hd = CameraCaptureSpec.dims(for: .hd1280x720)
        XCTAssertEqual(hd?.0, 1280)
        XCTAssertEqual(hd?.1, 720)
    }

    /// msg-s4d R11: fps validates to 1...60, sizes to positive bounds.
    func testCaptureSpecRejectsBadFPSAndSize() {
        XCTAssertThrowsError(try CameraCaptureSpec.validate(width: 640, height: 480, fps: 0))
        XCTAssertThrowsError(try CameraCaptureSpec.validate(width: 640, height: 480, fps: 61))
        XCTAssertThrowsError(try CameraCaptureSpec.validate(width: 0, height: 480, fps: 15))
        XCTAssertThrowsError(try CameraCaptureSpec.validate(width: -1, height: 480, fps: 15))
        XCTAssertThrowsError(try CameraCaptureSpec.validate(width: 9000, height: 480, fps: 15))
    }

    /// msg-s4d R11: device errors surface as LocalizedError descriptions.
    func testCameraErrorsAreLocalized() {
        XCTAssertTrue(CameraError.invalidFPS(99).localizedDescription.contains("99"))
        XCTAssertTrue(CameraError.invalidSize(width: 0, height: 1).localizedDescription.contains("0"))
        XCTAssertFalse(CameraError.sessionFailedToStart.localizedDescription.isEmpty)
        XCTAssertFalse(CameraError.noDevice.localizedDescription.isEmpty)
    }
}
