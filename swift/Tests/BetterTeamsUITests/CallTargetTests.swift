// CallTargetTests.swift — msg-s4d R15: one resolved call target
// drives group flags and video capability on every entry path.
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class CallTargetTests: XCTestCase {
    private func model() -> WindowModel {
        let app = AppState(args: ["--demo"])
        app.chats.insertLocally(ChatItem(chatId: "one", name: "Solo"))
        app.chats.insertLocally(ChatItem(chatId: "grp", name: "Team", is_group: true))
        let m = WindowModel(graph: app, accountKey: "demo",
                            options: LaunchOptions(args: ["--demo"]))
        let nav = Navigator(model: m)
        m.navigator = nav
        addTeardownBlock { _ = nav }
        return m
    }

    func testResolveTargetFromThreadAndChat() {
        let m = model()
        XCTAssertEqual(ConversationToolbar.resolveTarget("one", m), .oneOnOne)
        XCTAssertEqual(ConversationToolbar.resolveTarget("grp", m), .group)
        XCTAssertEqual(ConversationToolbar.resolveTarget("19:meeting_abc", m), .meeting)
        XCTAssertEqual(ConversationToolbar.resolveTarget("19:xyz@thread.v2", m), .group)
        XCTAssertEqual(ConversationToolbar.resolveTarget("x@unq.gbl.spaces", m), .oneOnOne)
        XCTAssertTrue(ConversationToolbar.isGroupCall("grp", m))
        XCTAssertFalse(ConversationToolbar.isGroupCall("one", m))
    }

    func testVideoGatedToOneOnOne() {
        let m = model()
        XCTAssertTrue(ConversationToolbar.canStartVideoCall(m, for: "one"))
        // The ABI refuses live video on group/channel threads: the
        // control disables instead of placing a doomed call.
        XCTAssertFalse(ConversationToolbar.canStartVideoCall(m, for: "grp"))
        XCTAssertFalse(ConversationToolbar.canStartVideoCall(m, for: "19:meeting_abc"))
        XCTAssertFalse(ConversationToolbar.canStartVideoCall(m, for: "19:xyz@thread.v2"))
        XCTAssertNil(ConversationToolbar.startVideoCall(m, for: "grp", show: false))
        guard let s = ConversationToolbar.startVideoCall(m, for: "one", show: false) else {
            return XCTFail("control: 1:1 video starts")
        }
        XCTAssertFalse(s.group)
        s.leave()
    }

    func testAudioCarriesGroupFlag() {
        let m = model()
        guard let g = ConversationToolbar.startAudioCall(m, for: "grp", show: false) else {
            return XCTFail("control: group audio starts")
        }
        XCTAssertTrue(g.group, "rooms gates on the resolved group flag")
        g.leave()
        guard let o = ConversationToolbar.startAudioCall(m, for: "one", show: false) else {
            return XCTFail("control: 1:1 audio starts")
        }
        XCTAssertFalse(o.group)
        o.leave()
    }

    /// msg-s4d R14: group (non-meeting) calls read the call's roster
    /// poll — stable ids, speaking from the dominant speaker.
    func testGroupRosterMapsLivePoll() {
        let video = MeetingVideoModel(demo: true)
        video.start()
        defer { video.stop() }
        let roster = CallTiles.groupRoster(video)
        XCTAssertEqual(roster.map(\.id), MeetingVideoModel.demoRoster.map(\.id))
        XCTAssertEqual(roster.first { $0.speaking }?.id, "8:orgid:ava")
        XCTAssertEqual(roster.first { $0.id == "8:orgid:hannah" }?.muted, true)
        XCTAssertTrue(roster.allSatisfy { $0.present })
    }

    /// msg-s4d R15: the calendar join wires the meeting's Teams
    /// coordinates (the live rooms path enables); a link without
    /// context leaves them nil (disabled with reason, never faked).
    func testJoinWiresCoordsFromJoinLink() {
        let m = model()
        let withCtx = MeetingItem(
            meetingId: "M1", subject: "Standup",
            joinURL: "https://teams.microsoft.com/l/meetup-join/19:meeting_m1@thread.v2/0"
                + "?context=%7B%22Tid%22%3A%2212345678-1234-1234-1234-123456789012%22"
                + "%2C%22Oid%22%3A%22abcdefab-abcd-abcd-abcd-abcdefabcdef%22%7D",
            isOnline: true)
        CalendarSection.join(withCtx, m)
        guard let s = m.call else { return XCTFail("control: join begins a call") }
        XCTAssertEqual(s.breakoutCoords?.tenantID, "12345678-1234-1234-1234-123456789012")
        XCTAssertEqual(s.breakoutCoords?.organizerID, "abcdefab-abcd-abcd-abcd-abcdefabcdef")
        XCTAssertEqual(s.breakoutCoords?.threadID, "19:meeting_m1@thread.v2")
        s.leave()
        let bare = MeetingItem(meetingId: "M2", subject: "Bare",
                               joinURL: "https://teams.microsoft.com/l/meetup-join/19:demo@thread.v2/0",
                               isOnline: true)
        CalendarSection.join(bare, m)
        guard let s2 = m.call else { return XCTFail("control: join begins a call") }
        XCTAssertNil(s2.breakoutCoords)
        s2.leave()
    }
}
