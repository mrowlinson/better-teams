// MsgP05FrameTests.swift — lane msg-p05 P2-B09 regression tests.
// WebKit stores are per-account; the SSO source, selection, custom URL,
// and registry must be too. Synthetic data only: throwaway cookie names,
// isolated UserDefaults suites, non-persistent or throwaway website data.
import WebKit
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP05FrameTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "msg-p05-\(UUID().uuidString)") ?? .standard
    }

    /// P2-B09: removal is declared cleared only after the async cache hook
    /// settles — `removeAccount` awaits `removeCaches` (which awaits the
    /// WebKit website-data removal). A slow hook must fully complete before
    /// `removeAccount` returns. No WebKit here: the ordering is what matters
    /// (the removal itself is covered by `testForgetAccountSettled...`).
    func testRemoveAccountAwaitsCacheHook() async {
        let defaults = freshDefaults()
        let events = MsgP05EventLog()
        let s = AccountStore(
            defaults: defaults,
            profileSet: { ProfileResponse(ok: true, profile: $0) },
            signOut: { _ in SignOutResponse(ok: true) })
        s.adoptLegacy(displayName: "Hook Await")
        s.hooks = AccountSwitchHooks(removeCaches: { record in
            events.append("hook-start:\(record.id)")
            try? await Task.sleep(nanoseconds: 100_000_000)
            events.append("hook-end")
        })
        let ok = await s.removeAccount(AccountProfile.defaultID)
        XCTAssertTrue(ok)
        XCTAssertEqual(
            events.values, ["hook-start:default", "hook-end"],
            "removeAccount must await the settled removal")
    }

    private final class MsgP05EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [String] = []
        var values: [String] { lock.withLock { _values } }
        func append(_ v: String) { lock.withLock { _values.append(v) } }
    }

    /// P2-B09: the bootstrap copy is bounded. The source-scoping half
    /// (copy at most once per install, never per profile) is
    /// contract-covered by main's `SSOMigrationClaimTests` /
    /// `WebSessionStoreIdentityTests`; the mid-copy abort half by
    /// `testCopyCookiesAbortsWhenAccountGone`. This test pins the
    /// remaining wiring: an already-invalid account short-circuits the
    /// whole bootstrap with no timeout and no writes.
    func testBootstrapHonorsInvalidAccountUpFront() async {
        let result = await TeamsFrameSSO.bootstrapWithTimeout(
            into: .nonPersistent(), seconds: 5, isCurrent: { false })
        XCTAssertEqual(result.copied, 0)
        XCTAssertFalse(result.timedOut)
    }

    /// P2-B09: a switch drops the old account's session-only state — the
    /// custom URL, library, and switcher pick rebind to the new account.
    /// Fails against the unfixed code (which keeps the old custom URL and
    /// serves the global registry to every account).
    func testResetForAccountRebindsSessionState() {
        let defaults = freshDefaults()
        let store = TeamsFrameStore(defaults: defaults)
        store.activate(accountID: "alice")
        store.addApp(TeamsFrameApp(
            id: "alice-app", label: "Alice", entityURL: "https://alice.example/app"))
        // msg-p2d H12: the session-only custom URL is policy-checked at
        // storage, so the fixture uses an allowlisted address (the reset
        // assertions below are unchanged).
        store.loadCustomURL("https://teams.microsoft.com/l/entity/alice-deep")
        XCTAssertEqual(store.customURLString, "https://teams.microsoft.com/l/entity/alice-deep")

        store.resetForAccount("bob")
        XCTAssertNil(store.customURLString, "switch must drop the old custom URL")
        XCTAssertEqual(store.accountID, "bob")
        XCTAssertEqual(store.apps, TeamsFrameRegistry.seedApps, "bob starts from the seed library")
        XCTAssertNil(store.selectedAppID, "switch must drop the old switcher pick")

        // Alice's library survived under her own key.
        store.resetForAccount("alice")
        XCTAssertEqual(store.apps.map(\.id), ["sample-app", "alice-app"])
        XCTAssertNil(store.customURLString, "custom URLs are session-only, never restored")
        store.destroy()
    }

}
