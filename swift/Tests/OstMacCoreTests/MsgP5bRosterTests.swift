// MsgP5bRosterTests.swift — lane msg-p5b F4: ID-bearing roster preference.
// New API (no pre-fix counterpart): proves the overload, not a behavior
// flip. The mining filter it shares is covered pre/post in MsgP5bTests.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP5bRosterTests: XCTestCase {
    func testRosterPrefersMembers() {
        let members = [
            ChatMember(mri: "8:orgid:a", displayName: "Ann Lee"),
            ChatMember(mri: "8:orgid:b", displayName: "?"),
            ChatMember(mri: "8:orgid:c", displayName: "Bo"),
        ]
        XCTAssertEqual(
            MentionCompose.roster(members: members, excluding: "Bo"),
            ["Ann Lee"])
    }
}
