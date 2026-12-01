// MeetingsPlusGuardTests.swift — MEETINGS-PLUS guards: the extras
// section never shows on plain events, and the server toggle patch keys
// stay the Graph shape (a rename breaks the PATCH contract silently).
import XCTest
@testable import BetterTeamsUI
@testable import OstMacCore

final class MeetingsPlusGuardTests: XCTestCase {
    private func meeting(online: Bool, joinURL: String?) -> MeetingItem {
        MeetingItem(meetingId: "M1", subject: "Standup", joinURL: joinURL, isOnline: online)
    }

    func testExtrasOnlineOnly() {
        XCTAssertTrue(MeetingExtrasBlock.shows(for: meeting(online: true, joinURL: nil)))
        XCTAssertTrue(MeetingExtrasBlock.shows(for: meeting(online: false, joinURL: "https://teams/join")))
        XCTAssertFalse(MeetingExtrasBlock.shows(for: meeting(online: false, joinURL: nil)))
        XCTAssertFalse(MeetingExtrasBlock.shows(for: meeting(online: false, joinURL: "")))
    }

    func testCapturePatchKeysAreGraphNames() throws {
        let opts = MeetingCaptureOptions(allowRecording: true, allowTranscription: false,
                                         recordAutomatically: true)
        let body = try JSONSerialization.jsonObject(with: opts.patchBody.data(using: .utf8)!) as? [String: Bool]
        XCTAssertEqual(Set((body ?? [:]).keys),
                       ["allowRecording", "allowTranscription", "recordAutomatically"])
    }

    func testRecordControlReusesMeetrecordLegs() {
        // The meeting-context row drives CallStore — the same legs the
        // Call menu + toolbars flip — so no menu/catalog growth here.
        let faces = CallControlsState(joined: true, muted: false, cameraOn: false, sharing: false,
                                            recording: true, transcribing: true)
        XCTAssertEqual(faces.record.menuTitle, "Stop Recording")
        XCTAssertEqual(faces.transcribe.menuTitle, "Stop Transcription")
    }

    private func threadMeeting(_ id: String, _ thread: String) -> MeetingItem {
        MeetingItem(
            meetingId: id, subject: "Standup",
            joinURL: "https://teams.microsoft.com/l/meetup-join/\(thread)/0",
            isOnline: true)
    }

    private func liveCall(_ id: String, _ thread: String, _ state: String = "connected") -> CallInfo {
        CallInfo(id: id, dir: "out", peer: "p", thread: thread, state: state,
                 connectedAt: 1_790_553_600)
    }

    func testRecordControlBindsExactConnectedCall() {
        let meeting = threadMeeting("M1", "19:meeting_abc@thread.v2")
        XCTAssertEqual(
            MeetingRecordBlock.controlledCallID(
                call: liveCall("cA", "19:meeting_abc@thread.v2"), meeting: meeting),
            "cA", "connected call on this meeting's thread drives the buttons")
        XCTAssertNil(
            MeetingRecordBlock.controlledCallID(
                call: liveCall("cB", "19:meeting_other@thread.v2"), meeting: meeting),
            "another meeting's call never arms this meeting's buttons")
        XCTAssertNil(
            MeetingRecordBlock.controlledCallID(
                call: liveCall("cP", "19:chat@thread.v2"), meeting: meeting),
            "a 1:1 call never arms a meeting's buttons")
        XCTAssertNil(
            MeetingRecordBlock.controlledCallID(
                call: liveCall("cR", "19:meeting_abc@thread.v2", "ringing"), meeting: meeting),
            "a non-connected leg never arms the buttons")
        XCTAssertNil(
            MeetingRecordBlock.controlledCallID(call: nil, meeting: meeting),
            "no call: buttons stay off")
        XCTAssertNil(
            MeetingRecordBlock.controlledCallID(
                call: liveCall("cA", "19:meeting_abc@thread.v2"),
                meeting: MeetingItem(meetingId: "M2", subject: "No link")),
            "meeting with no join link never matches a call")
    }

    func testServerDetailsNeedOnlineMeetingID() {
        var withServerID = threadMeeting("M1", "19:meeting_abc@thread.v2")
        withServerID.onlineMeetingID = "MSpk_live_abc"
        XCTAssertTrue(MeetingExtrasBlock.showsServerDetails(for: withServerID))
        XCTAssertTrue(
            MeetingExtrasBlock.shows(for: withServerID),
            "record control keeps its join-based gate")
        let eventIDOnly = threadMeeting("M1", "19:meeting_abc@thread.v2")
        XCTAssertFalse(
            MeetingExtrasBlock.showsServerDetails(for: eventIDOnly),
            "calendar event id alone never addresses /onlineMeetings")
        XCTAssertTrue(
            MeetingExtrasBlock.shows(for: eventIDOnly),
            "record control still shows: it drives the call slot, not Graph")
    }

    func testStoreIdentityScopesMeetingAndAccount() {
        XCTAssertEqual(
            MeetingExtrasBlock.storeIdentity(accountID: "A", meetingID: "M1"),
            "A:M1")
        XCTAssertNotEqual(
            MeetingExtrasBlock.storeIdentity(accountID: "A", meetingID: "M1"),
            MeetingExtrasBlock.storeIdentity(accountID: "A", meetingID: "M2"),
            "meeting change rebuilds the per-meeting stores")
        XCTAssertNotEqual(
            MeetingExtrasBlock.storeIdentity(accountID: "A", meetingID: "M1"),
            MeetingExtrasBlock.storeIdentity(accountID: "B", meetingID: "M1"),
            "account change rebuilds the per-meeting stores")
    }
}
