// MsgS2dCoreTests.swift — lane msg-s2d (message.md Part 1 §2, rows 14-17):
// regression tests for the Medium findings in accounts/auth/lifecycle.
// M14a redirect frame gate, M15a add-ID uniqueness, M15b reopen hook,
// M16 empty-batch skip. Synthetic data only; no network/accounts/keychain.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS2dCoreTests: XCTestCase {
    // MARK: - M14a: the redirect finishes the flow on the main frame only

    func testInterceptRequiresMainFrameAndMatch() {
        let r = "https://login.microsoftonline.com/common/oauth2/nativeclient"
        XCTAssertTrue(shouldInterceptAuthRedirect(
            url: r + "?code=C&state=S", redirectURI: r, isMainFrame: true))
        // The same match in a subframe/iframe never ends the flow.
        XCTAssertFalse(shouldInterceptAuthRedirect(
            url: r + "?code=C&state=S", redirectURI: r, isMainFrame: false))
        // Main frame, wrong destination: no finish.
        XCTAssertFalse(shouldInterceptAuthRedirect(
            url: "https://login.microsoftonline.com/common/oauth2/authorize?x=1",
            redirectURI: r, isMainFrame: true))
    }

    // MARK: - M15a: add-account IDs are full-unique and never reused

    func testFreshIDIsFullUUID() {
        let id = AccountProfile.freshID()
        XCTAssertTrue(id.hasPrefix("acct-"))
        let raw = String(id.dropFirst("acct-".count))
        XCTAssertEqual(raw.count, 36, "truncated 8-hex IDs collide across stored and pending ids")
        XCTAssertNotNil(UUID(uuidString: raw), "not a UUID: \(id)")
    }

    func testFreshIDsAreDistinct() {
        let ids = Set((0..<50).map { _ in AccountProfile.freshID() })
        XCTAssertEqual(ids.count, 50)
    }

    private func suite(_ name: String) -> UserDefaults {
        let d = UserDefaults(suiteName: "msg-s2d-\(name)") ?? .standard
        d.removePersistentDomain(forName: "msg-s2d-\(name)")
        return d
    }

    private func store(_ defaults: UserDefaults) -> AccountStore {
        AccountStore(
            defaults: defaults,
            profileSet: { ProfileResponse(ok: true, profile: $0) },
            signOut: { _ in SignOutResponse(ok: true) },
            makeVM: { AuthViewModel(profile: $0) })
    }

    func testNextAddIDSkipsTakenAccountsAndVMs() {
        let s = store(suite("taken"))
        s.appendRecordWithoutProfileFlip(profile: "taken-account", displayName: "Stored Person")
        _ = s.vm(for: "taken-vm")
        var seq = ["taken-account", "taken-vm", "free-id"]
        let id = s.nextAddID(make: { seq.removeFirst() })
        XCTAssertEqual(id, "free-id", "a colliding fresh id must be re-rolled, never reused")
    }

    func testBeginAddIDsAreUnusedAndDistinct() {
        let s = store(suite("distinct"))
        s.adoptLegacy(displayName: "Existing Person")
        let a = s.beginAdd().profile
        let b = s.beginAdd().profile
        XCTAssertNotEqual(a, b)
        for id in [a, b] {
            XCTAssertFalse(s.accounts.contains(where: { $0.id == id }), "\(id) collides with a stored account")
        }
    }

    // MARK: - M15b: reopening a cached graph reconciles it

    private func stubGraph(id: String) -> AccountWindowGraph {
        let chats = ChatListViewModel(fetcher: { _ in ChatsResponse(ok: true, chats: []) })
        return AccountWindowGraph(account: AccountRecord(id: id, displayName: "Test Person"), chats: chats)
    }

    func testReopenRunsHookWithCachedGraphOnly() {
        let reg = AccountWindowRegistry()
        var calls: [String] = []
        reg.onReopen = { calls.append($0.account.id) }
        XCTAssertTrue(reg.open(accountID: "a", make: { self.stubGraph(id: "a") }))
        XCTAssertTrue(calls.isEmpty, "first open fills a fresh graph: no reconcile")
        XCTAssertFalse(reg.open(accountID: "a", make: { self.stubGraph(id: "a") }))
        XCTAssertTrue(calls.isEmpty, "refocus is not a reopen")
        reg.close(accountID: "a")
        XCTAssertTrue(reg.open(accountID: "a", make: { self.stubGraph(id: "a") }))
        XCTAssertEqual(calls, ["a"], "reopen must reconcile the cached graph (it missed closed-window events)")
    }

    func testAppWiresReopenHook() {
        let app = AppState(args: ["--demo"])
        addTeardownBlock { _ = app }
        XCTAssertNotNil(app.accountWindows.onReopen, "the App must reconcile cached graphs on reopen")
    }

    // MARK: - M16: an empty queue spawns no delivery work

    /// The demo default-account queue file lives in the shared system
    /// temp dir, so earlier test processes can leave attempting items
    /// behind (claim marks + persists, nothing acknowledges). Drain via
    /// the store's own API so each test starts from a known-empty queue.
    private func drainScheduled(_ app: AppState) {
        for id in app.scheduled.items.map(\.id) { app.scheduled.cancel(id: id) }
    }

    func testDueDeliveryBatchNilOnEmptyQueue() {
        let app = AppState(args: ["--demo"])
        addTeardownBlock { _ = app }
        app.signedIn = true
        app.accounts.adoptLegacy(displayName: "Test Person")
        app.scheduled.rebind(accountID: app.accounts.activeID)
        drainScheduled(app)
        XCTAssertNil(app.dueDeliveryBatch(), "no due items: the sweep must take no batch")
    }

    func testDueDeliveryBatchCarriesDueItems() throws {
        let app = AppState(args: ["--demo"])
        addTeardownBlock { _ = app }
        app.signedIn = true
        app.accounts.adoptLegacy(displayName: "Test Person")
        app.scheduled.rebind(accountID: app.accounts.activeID)
        drainScheduled(app)
        let fireAt = Date().addingTimeInterval(60)
        let item = try XCTUnwrap(app.scheduled.enqueue(chatID: "c1", text: "hello", fireAt: fireAt))
        let batch = try XCTUnwrap(app.dueDeliveryBatch(now: fireAt.addingTimeInterval(1)))
        XCTAssertEqual(batch.owner, AccountProfile.defaultID)
        XCTAssertEqual(batch.items.map(\.id), [item.id])
    }
}
