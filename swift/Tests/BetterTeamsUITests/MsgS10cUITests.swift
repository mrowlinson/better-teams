// MsgS10cUITests.swift — msg-s10c lane: F15 router round-trip +
// F18 tombstone announcement (pure helpers; no windows, no network).
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class MsgS10cUITests: XCTestCase {
    func testMessageLinkRoundTripsNontrivialIDs() {
        let chat = "19:a/b?c@thread.v2"
        let msg = "12/34?x y"
        let url = CardActions.messageURL(chatID: chat, messageID: msg)
        guard case .message(let thread, let message, _) = TeamsDeepLink.parse(url) else {
            XCTFail("message link must parse back to .message: \(url)")
            return
        }
        XCTAssertEqual(thread, chat)
        XCTAssertEqual(message, msg)
    }

    func testTombstoneAnnouncesNothingOfContent() {
        let parts = MessageRowView.accessibilityParts(
            isOwn: false, sender: "Ava", timestamp: "Fri 09:41", deleted: true,
            importanceLabel: "Urgent", subject: "Launch", body: "secret plan",
            docs: [(name: "plan.pdf", sizeLabel: "1 KB")], reactionCount: 2,
            sendFailed: false, deleteFailed: false, sending: false)
        XCTAssertEqual(parts, ["Ava", "Fri 09:41", "Deleted message"])
    }

    func testLiveRowAnnouncesFullContent() {
        let parts = MessageRowView.accessibilityParts(
            isOwn: true, sender: "Me", timestamp: "Fri 09:41", deleted: false,
            importanceLabel: "Urgent", subject: "Launch", body: "go",
            docs: [(name: "plan.pdf", sizeLabel: "1 KB")], reactionCount: 2,
            sendFailed: false, deleteFailed: true, sending: false)
        XCTAssertEqual(parts, [
            "You", "Fri 09:41", "Urgent", "Subject: Launch", "go",
            "File plan.pdf, 1 KB", "2 reactions",
            "Couldn't delete, retry available",
        ])
    }
}
