// MsgS2cAddedAPITests.swift — msg-s2c lane: regression tests for the
// NEW APIs added for message.md Part 1 §2 High rows 9-13. These tests
// do not compile against the pre-fix tree (new API); the behavioral
// twins in MsgS2cTests.swift prove the pre-fix failure instead.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS2cAddedAPITests: XCTestCase {
    // Row 9: the demo/evidence gate round-trips without instantiating
    // the shared Notifier (its center handle cannot exist headless).
    func testSystemPostsGateRoundTrips() {
        let prior = Notifier.systemPostsAllowed
        Notifier.systemPostsAllowed = false
        XCTAssertFalse(Notifier.systemPostsAllowed)
        Notifier.systemPostsAllowed = prior
    }

    // Row 9: the Undo banner stamps its exact offer.
    func testUndoBannerStampsOfferID() {
        let offer = PresenceUndoOffer(
            id: "o-1", status: .available, text: "back?",
            expiresAt: Date().addingTimeInterval(30))
        let content = PresenceUndoInfo.makeContent(offer)
        XCTAssertEqual(content.userInfo[PresenceUndoInfo.offerIDKey] as? String, "o-1")
    }

    func testOpenFailureFlagsWithoutLosingPoll() async {
        let vm = AuthViewModel(
            start: { AuthTests.start() },
            openURL: { _ in false })
        vm.pollIntervalOverride = 3600
        await vm.signIn()
        vm.openBrowser()
        guard case .polling = vm.state else {
            return XCTFail("expected polling, got \(vm.state)")
        }
        XCTAssertTrue(vm.browserOpenFailed, "a refused open must be explicit, not silent")
        vm.stopPolling()
    }

    // Row 13: pruning an unactivated add-account VM drops the fresh
    // profile but never a recorded account.
    func testPruneUnactivatedDropsFreshVMKeepsRecord() {
        let defaults = UserDefaults(suiteName: "s2c-prune-\(UUID().uuidString)") ?? .standard
        let store = AccountStore(defaults: defaults)
        let pending = store.beginAdd()
        let profile = pending.profile
        XCTAssertNotNil(store.vms[profile])
        store.pruneUnactivated(profile)
        XCTAssertNil(store.vms[profile], "a cancelled add must not linger")
        // A recorded account's VM survives the same call.
        store.appendRecordWithoutProfileFlip(profile: "kept", displayName: "Kept")
        let kept = store.vm(for: "kept")
        store.pruneUnactivated("kept")
        XCTAssertTrue(store.vm(for: "kept") === kept, "recorded accounts are never pruned")
    }

    // Row 9: the Undo banner stamps its exact offer; the handler only
    // undoes that offer.
    func testUndoNamesExactOffer() async {
        let now = Date(timeIntervalSince1970: 1_789_000_000)
        let presence = PresenceStore()
        let truth = PresenceTruthStore(
            defaults: UserDefaults(suiteName: "s2c-undo-\(UUID().uuidString)") ?? .standard,
            setFetcher: { want in
                PresenceResponse(
                    ok: true, availability: PresenceStatus(rawValue: want)?.availability ?? want,
                    activity: want)
            },
            presence: presence)
        truth.idleProvider = { 0 }
        presence.adoptOwn(PresenceResponse(ok: true, availability: "Available", activity: "Available"))
        truth.idleProvider = { 301 }
        truth.tick(now: now)
        truth.tick(now: now.addingTimeInterval(2))
        await TestWait.until { truth.undoOffer != nil }
        let offer = try! XCTUnwrap(truth.undoOffer)
        // A stale tap (wrong offer) changes nothing.
        truth.undoLastAutoChange(now: now.addingTimeInterval(4), expectedID: "bogus")
        XCTAssertNotNil(truth.undoOffer, "a superseded tap must not consume the offer")
        // The exact offer undoes (the log entry lands async, like the
        // existing idle-undo test's echo wait).
        truth.undoLastAutoChange(now: now.addingTimeInterval(4), expectedID: offer.id)
        let consumed = await TestWait.until { truth.undoOffer == nil }
        XCTAssertTrue(consumed)
        let logged = await TestWait.until { truth.entries.first?.cause == .undo }
        XCTAssertTrue(logged)
    }

    // Row 10: reminder request ids are account-namespaced.
    func testMeetingRequestIDNamespaced() {
        XCTAssertEqual(
            MeetingNotifyInfo.requestID(accountID: "a", meetingID: "m"), "meeting-a-m")
        XCTAssertEqual(
            MeetingNotifyInfo.requestID(accountID: nil, meetingID: "m"), "meeting-m")
    }

    // Row 9: lobby banners stamp the exact session that posted them.
    func testLobbyBannerStampsSessionToken() {
        let p = CallLobbyParticipant(id: "p1", name: "Ann")
        let content = MeetingLobbyInfo.makeContent(p, accountID: "a", sessionToken: "tok")
        XCTAssertEqual(
            content.userInfo[MeetingLobbyInfo.participantIDKey] as? String, "p1")
        XCTAssertEqual(content.userInfo[MeetingLobbyInfo.sessionTokenKey] as? String, "tok")
        XCTAssertEqual(NcDelivery.accountID(from: content.userInfo), "a")
    }}
