// WebSessionStoreIdentityTests.swift — msg-b05 B09: the UI frame host's
// data store and account-removal/logout clearing must name the SAME
// identifier-backed store. Before the fix the host used a random
// per-account UUID while removal deleted a hash-derived jar, so the
// real session survived removal. (Green-only: asserts the new unified
// definition.)
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class WebSessionStoreIdentityTests: XCTestCase {
    func testHostStoreMatchesRemovalPath() {
        let profile = "msg-b05-idem-\(UUID().uuidString.prefix(8))"
        defer {
            UserDefaults.standard.removeObject(forKey: "bt.webStore.\(profile)")
        }
        XCTAssertEqual(FrameHost.storeUUID(profile),
                       TeamsFrameConfig.webStoreIdentifier(for: profile),
                       "host store and removal path must name the same jar")
        XCTAssertEqual(FrameHost.storeUUID(profile),
                       TeamsFrameConfig.webStoreIdentifier(for: profile),
                       "stable across launches")
    }
}
