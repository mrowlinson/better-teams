// MsgB01RegressionTests.swift — lane msg-b01 (B01 + B02 account isolation).
//
// B02: side-account windows must use their own account's services —
// per-account pins (never the shared legacy namespace) and the side
// account's identity (never the primary's).
// B01: a verified account reset must rebuild the shell's account-bound
// window composition (cached pane providers are dropped and recreated).
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class MsgB01RegressionTests: XCTestCase {
    /// Restore UserDefaults keys touched by a test (nil = remove).
    private var restoreDefaults: [String: Any] = [:]
    private var removeDefaults: Set<String> = []

    private func track(key: String) {
        if let v = UserDefaults.standard.object(forKey: key) {
            restoreDefaults[key] = v
        } else {
            removeDefaults.insert(key)
        }
    }

    override func tearDown() async throws {
        for (key, value) in restoreDefaults {
            UserDefaults.standard.set(value, forKey: key)
        }
        restoreDefaults = [:]
        for key in removeDefaults {
            UserDefaults.standard.removeObject(forKey: key)
        }
        removeDefaults = []
        try await super.tearDown()
    }

    /// B02 pins: pins in one side-account graph must never appear in
    /// another graph or in the legacy shared namespace.
    func testSideGraphsHaveAccountSpecificPins() {
        let aID = "msg-b01-a"
        let bID = "msg-b01-b"
        for k in [UserPinStore.key(for: aID), UserPinStore.key(for: bID), UserPinStore.defaultsKey] {
            track(key: k)
            UserDefaults.standard.removeObject(forKey: k)
        }
        let a = AccountWindowGraph(account: AccountRecord(id: aID, displayName: "A"))
        let b = AccountWindowGraph(account: AccountRecord(id: bID, displayName: "B"))
        a.chats.pin("chat-1")
        XCTAssertTrue(a.chats.isPinned("chat-1"), "A keeps its own pin")
        XCTAssertFalse(b.chats.isPinned("chat-1"), "B must not see A's pin (account isolation)")
        XCTAssertFalse(UserPinStore().isPinned("chat-1"), "legacy namespace must stay clean")
    }

    /// B02 identity: a side window resolves the owner against its own
    /// account, never the primary account (whose model is nil here).
    func testSideWindowOwnIDUsesSideAccount() {
        let graph = AccountWindowGraph(
            account: AccountRecord(id: "msg-b01-side", displayName: "Side", userID: "user-side"))
        let m = WindowModel(graph: graph, accountKey: "msg-b01-side",
                            options: LaunchOptions(args: ["--evidence"]))
        XCTAssertTrue(m.isOwnID("user-side"), "side window owns its account's id")
        XCTAssertFalse(m.isOwnID("user-primary"), "primary id is not own in the side window")
        XCTAssertEqual(m.ownDisplayName, "Side")
    }

    /// B01: posting a verified account reset rebuilds the shell's cached
    /// pane providers (the pre-fix shell kept the launch account's).
    /// Uses the stringly name so the test also builds pre-fix (where it
    /// fails: no observer, same provider instance). A demo graph with
    /// live options exercises the rebind machinery headless (a live
    /// AppState init needs an app bundle proxy for UNUserNotificationCenter).
    func testVerifiedResetRebindsWindowComposition() {
        let app = AppState(args: ["--demo"])
        var opts = LaunchOptions(args: [])
        opts.evidence = true
        let shell = ShellWindowController(graph: app, options: opts)
        addTeardownBlock { _ = shell }
        let key = shell.model.accountKey
        track(key: "bt.webStore.\(key)")
        let before = shell.model.provider(.chat)
        NotificationCenter.default.post(
            name: Notification.Name("OstMac.accountStoresDidReset"),
            object: app, userInfo: ["accountID": key])
        let after = shell.model.provider(.chat)
        XCTAssertFalse(before === after, "verified reset must rebuild cached pane providers")
        XCTAssertEqual(shell.model.accountKey, key)
        XCTAssertEqual(shell.model.frameHost.accountKey, key)
    }
}
