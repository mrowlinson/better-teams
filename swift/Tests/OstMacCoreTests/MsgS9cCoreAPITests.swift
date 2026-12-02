// MsgS9cCoreAPITests.swift — lane msg-s9c: new-API regression pins
// (fail pre-fix at build, pass post-fix).
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS9cCoreAPITests: XCTestCase {
    // MARK: - F5: one input/streaming gate

    private static func licensedStore() -> CopilotStore {
        CopilotStore(transport: StubCopilotTransport(
            licensePayload: CopilotLicensePayload(status: "COPILOT_LICENSE", licensed: true,
                                                 reason: nil, error: nil)))
    }

    func testCanSendGate() {
        let store = Self.licensedStore()
        XCTAssertTrue(store.canSend("hello"))
        XCTAssertTrue(store.canSend("  hello  "))
        XCTAssertFalse(store.canSend(""))
        XCTAssertFalse(store.canSend("   "))
    }

    func testCanSendRefusesDisabledAndStreaming() {
        let store = Self.licensedStore()
        store.adoptDemo(messages: [], state: .disabled("no seat"),
                        license: .unlicensed(reason: "no seat"), progress: nil)
        XCTAssertFalse(store.inputEnabled)
        XCTAssertFalse(store.canSend("hello"))
        store.adoptDemo(messages: [], state: .streaming,
                        license: .licensed(status: "COPILOT_LICENSE", note: nil), progress: nil)
        XCTAssertFalse(store.canSend("hello"))
    }
}
