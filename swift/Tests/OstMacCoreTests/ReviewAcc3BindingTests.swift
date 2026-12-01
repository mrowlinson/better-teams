// ReviewAcc3BindingTests.swift — lane review-acc3 regression tests
// (A8 roster ownership, A9 action binding). Uses post-fix API; the
// pre-fix proof for these is the pre-fix build failure plus the
// recorded pre-fix behavior in REPORT.md.
import XCTest

@testable import OstMacCore

final class ReviewAcc3BindingTests: XCTestCase {
    // MARK: - A8 — per-account roster repo

    /// Each graph owns a distinct roster, and the default loader fills
    /// the graph's own roster — never the main window's.
    func testGraphsOwnDistinctRosters() async {
        let g1 = await MainActor.run {
            AccountWindowGraph(
                account: AccountRecord(id: "acc3-c", displayName: "C"))
        }
        let g2 = await MainActor.run {
            AccountWindowGraph(
                account: AccountRecord(id: "acc3-d", displayName: "D"))
        }
        let same = await MainActor.run { g1.roster === g2.roster }
        XCTAssertFalse(same, "side windows must not share one roster")
        await MainActor.run { g1.rosterLoader?("chat-1") }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let own = await MainActor.run { g1.roster.chatID }
        XCTAssertEqual(own, "chat-1", "loader must fill the graph's roster")
        let other = await MainActor.run { g2.roster.chatID }
        XCTAssertNil(other, "a load must not leak into another graph")
    }

    // MARK: - A9 — notification actions are bound

    private func call(_ id: String) -> CallInfo {
        CallInfo(id: id, dir: "in", peer: "8:orgid:a", state: "ringing")
    }

    /// The binding matrix: only the ringing incoming slot's own id acts
    /// (msg-s4a: an answered or replacement call must not act on a ring
    /// banner — Decline on an active call would end the live call).
    @MainActor
    func testBindingMatchesLiveSlotOnly() {
        XCTAssertTrue(CallStore.bindingMatches(
            call: call("c1"), phase: .inviting, expectedID: "c1"))
        XCTAssertFalse(CallStore.bindingMatches(
            call: call("c1"), phase: .active, expectedID: "c1"),
            "an answered call must not act on a ring banner")
        XCTAssertFalse(CallStore.bindingMatches(
            call: call("c1"), phase: .inviting, expectedID: "c2"),
            "a stale banner must never act on the current call")
        XCTAssertFalse(CallStore.bindingMatches(
            call: call("c1"), phase: .ended, expectedID: "c1"),
            "an ended slot must not act")
        XCTAssertFalse(CallStore.bindingMatches(
            call: call("c1"), phase: .idle, expectedID: "c1"))
        XCTAssertFalse(CallStore.bindingMatches(
            call: nil, phase: .inviting, expectedID: "c1"))
        XCTAssertFalse(CallStore.bindingMatches(
            call: call("c1"), phase: .inviting, expectedID: ""))
    }

    /// Meeting banners carry their owning account and read it back
    /// through the shared delivery helper.
    func testMeetingBannerCarriesAccount() {
        let content = MeetingNotifyInfo.makeContent(
            subject: "Standup", meetingID: "m1", accountID: "acc3-f")
        XCTAssertEqual(
            content.userInfo[MeetingNotifyInfo.meetingIDKey] as? String, "m1")
        XCTAssertEqual(NcDelivery.accountID(from: content.userInfo), "acc3-f")
        let bare = MeetingNotifyInfo.makeContent(
            subject: "Standup", meetingID: "m1")
        XCTAssertNil(NcDelivery.accountID(from: bare.userInfo))
    }

    /// Lobby banners carry their owning account the same way.
    func testLobbyBannerCarriesAccount() {
        let p = CallLobbyParticipant(id: "p1", name: "Ann")
        let content = MeetingLobbyInfo.makeContent(p, accountID: "acc3-g")
        XCTAssertEqual(
            content.userInfo[MeetingLobbyInfo.participantIDKey] as? String,
            "p1")
        XCTAssertEqual(NcDelivery.accountID(from: content.userInfo), "acc3-g")
    }
}
