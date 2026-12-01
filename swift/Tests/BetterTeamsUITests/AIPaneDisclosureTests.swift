// AIPaneDisclosureTests.swift — msg-s8b: the on-Mac promise is
// provider-specific. Pure-function pins (no UI instantiation).
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class AIPaneDisclosureTests: XCTestCase {
    func testOnDeviceFooterPromisesOnMacOnly() {
        for mode in [CatchUpMode.onClick, CatchUpMode.alwaysUpToDate] as [CatchUpMode] {
            XCTAssertTrue(AIPane.footer(mode, provider: .onDevice).contains("Everything stays on this Mac"))
        }
        // Default stays on-device (deprecated picker is inert).
        XCTAssertTrue(AIPane.footer(.onClick).contains("Everything stays on this Mac"))
    }

    func testDeprecatedProvidersDiscloseOffMacBeforeTransmission() {
        for provider in [CatchUpProvider.openCodeCLI, CatchUpProvider.openAICompatible] {
            for mode in [CatchUpMode.onClick, CatchUpMode.alwaysUpToDate] as [CatchUpMode] {
                let text = AIPane.footer(mode, provider: provider)
                XCTAssertFalse(text.contains("Everything stays on this Mac"),
                               "\(provider) must not promise on-Mac-only")
                XCTAssertTrue(text.contains("leaves this Mac"), "\(provider) must disclose off-Mac sending")
            }
            XCTAssertTrue(AIPane.offMacNote(provider).contains("leaves this Mac"))
        }
    }
}
