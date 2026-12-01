// MsgS4aSessionTests.swift — lane msg-s4a session tests (Part 1 §4 High
// rows 1+3): a slot-ID handoff finishes the replaced session; push-to-talk
// restore binds to the opening call; disabling the setting releases the
// hold. Offline demo/synthetic slots only (Western names).
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class MsgS4aSessionTests: XCTestCase {
    private func makeModel() -> WindowModel {
        let chats = ChatListViewModel(fetcher: { _ in ChatsResponse(ok: true, chats: []) })
        let graph = AccountWindowGraph(account: AccountRecord(id: "s4a-test", displayName: "Test"), chats: chats)
        let model = WindowModel(graph: graph, accountKey: "s4a-test", options: LaunchOptions(args: ["--evidence"]))
        let nav = Navigator(model: model)
        model.navigator = nav
        addTeardownBlock { _ = nav }
        return model
    }

    private func waitFor(_ cond: @MainActor () -> Bool) async {
        await TestWait.until(interval: 0.05) { cond() }
    }

    private func ringing(_ id: String, state: String = "ringing") -> CallInfo {
        CallInfo(
            id: id, dir: "in", peer: "8:orgid:s4a", peerName: "Ssa, Four",
            thread: "", state: state, startedAt: 0, detail: "modalities: Audio")
    }

    // MARK: - slot-ID handoff (finding 3)

    /// A different live call taking the single core slot finishes the
    /// replaced session — phase-only observation would miss the handoff
    /// and leave the old session running forever.
    func testSlotHandoffFinishesReplacedSession() async {
        let model = makeModel()
        let box = MsgSlotBox(current: ringing("r1"))
        let store = CallStore()
        store.statusFetcher = { box.current }
        store.refresh()
        await waitFor { store.call?.id == "r1" }
        let session = model.beginCall(
            .person(name: "Ann Oval", thread: "19:s4a"), show: false, store: store)
        XCTAssertNotNil(session)
        box.current = ringing("r2")
        store.refresh()
        await waitFor { store.call?.id == "r2" }
        XCTAssertEqual(session?.ended, true)
        XCTAssertEqual(session?.endedRemotely, true)
        XCTAssertNil(model.call)
    }

    // MARK: - push-to-talk (finding 1)

    /// A hold opened with no slot restores the standing idle preference
    /// on release — even if the slot landed mid-hold (outgoing leg
    /// placed while talking). Only a handoff away from the opening call
    /// drops the restore.
    func testPushToTalkHoldWithoutSlotRestoresPreference() {
        let model = makeModel()
        let store = CallStore(demo: true)
        store.setMuted(true)
        XCTAssertTrue(store.muted)
        let session = model.beginCall(
            .person(name: "Ann Oval", thread: "19:s4a"), show: false, store: store)
        XCTAssertNotNil(session)
        AppSettings.shared.pushToTalk = true
        defer { AppSettings.shared.pushToTalk = false }
        session?.setPushToTalkHeld(true)
        XCTAssertEqual(session?.pushToTalkHeld, true)
        XCTAssertFalse(store.muted, "the hold opens the mic")
        // The slot lands only after the hold opened (outgoing leg not
        // yet placed when the hold began).
        store.seedDemo(state: "active")
        session?.setPushToTalkHeld(false)
        XCTAssertEqual(session?.pushToTalkHeld, false)
        XCTAssertTrue(store.muted, "release restores the standing mute")
    }

    /// The core path is kept: releasing onto the same live call
    /// restores the pre-hold mute.
    func testPushToTalkRestoresOntoSameCall() {
        let model = makeModel()
        let store = CallStore(demo: true)
        store.seedDemo(state: "active")
        store.setMuted(true)
        let session = model.beginCall(
            .person(name: "Ann Oval", thread: "19:s4a"), show: false, store: store)
        XCTAssertNotNil(session)
        AppSettings.shared.pushToTalk = true
        defer { AppSettings.shared.pushToTalk = false }
        session?.setPushToTalkHeld(true)
        XCTAssertFalse(store.muted, "the hold opens the mic")
        session?.setPushToTalkHeld(false)
        XCTAssertEqual(session?.pushToTalkHeld, false)
        XCTAssertTrue(store.muted, "the same-call release restores the mute")
    }

    /// Disabling the setting mid-hold releases the hold (no stuck mic).
    func testDisablingSettingReleasesHold() {
        let model = makeModel()
        let store = CallStore(demo: true)
        store.seedDemo(state: "active")
        store.setMuted(true)
        let session = model.beginCall(
            .person(name: "Ann Oval", thread: "19:s4a"), show: false, store: store)
        XCTAssertNotNil(session)
        AppSettings.shared.pushToTalk = true
        defer { AppSettings.shared.pushToTalk = false }
        session?.setPushToTalkHeld(true)
        XCTAssertEqual(session?.pushToTalkHeld, true)
        AppSettings.shared.pushToTalk = false
        // Synchronous: the settings publisher releases on the same turn
        // (no UserDefaults delivery delay, works under any storage).
        XCTAssertEqual(session?.pushToTalkHeld, false)
        XCTAssertTrue(store.muted, "the same-call release restores the mute")
    }
}

/// Locked current-slot box for injected `statusFetcher` closures.
final class MsgSlotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CallInfo?

    init(current: CallInfo?) { value = current }

    var current: CallInfo? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }
}
