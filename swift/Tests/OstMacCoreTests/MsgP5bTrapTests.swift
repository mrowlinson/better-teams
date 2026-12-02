// MsgP5bTrapTests.swift — lane msg-p5b: nonfinite/out-of-range item IDs
// must decode to nil, never trap. Pre-fix `String(Int(n))` traps the
// test process on these inputs; post-fix they yield no mentions.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP5bTrapTests: XCTestCase {
    func testParsePropertiesNonfiniteIDsAreNotIDs() {
        XCTAssertEqual(
            Mentions.parseFromProperties([
                "mentions": [
                    ["itemid": Double.infinity, "displayName": "A"],
                    ["itemid": -Double.infinity, "displayName": "B"],
                    ["itemid": Double.nan, "displayName": "C"],
                    ["itemid": 1e30, "displayName": "D"],
                ],
            ]), [])
    }
}
