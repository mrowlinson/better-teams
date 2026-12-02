// MsgP05FrameRegTests.swift — lane msg-p05 P2-B09, second half.
// Per-account registry keys and settled removal. These tests name the new
// P2-B09 API, so against unfixed sources they fail to compile (the
// behavioral core is red-proved by MsgP05FrameTests + the rewritten
// bootstrap test, which use only pre-existing API).
import WebKit
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP05FrameRegTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "msg-p05-\(UUID().uuidString)") ?? .standard
    }

    private func setCookie(
        domain: String, name: String, value: String = "1",
        in store: WKWebsiteDataStore
    ) async {
        let cookie = HTTPCookie(properties: [
            .domain: domain, .path: "/", .name: name, .value: "v",
        ])!
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            store.httpCookieStore.setCookie(cookie) { cont.resume() }
        }
    }

    private func cookieNames(in store: WKWebsiteDataStore) async -> [String] {
        await withCheckedContinuation { cont in
            store.httpCookieStore.getAllCookies {
                cont.resume(returning: $0.map(\.name))
            }
        }
    }

    /// P2-B09: registry keys are per account — one account's pasted org
    /// links and picks are invisible to another.
    func testRegistryKeysArePerAccount() {
        let defaults = freshDefaults()
        TeamsFrameRegistry.saveApps(
            [TeamsFrameApp(id: "a", label: "A", entityURL: "https://a.example")],
            defaults: defaults, accountID: "alice")
        TeamsFrameRegistry.saveSelectedID("a", defaults: defaults, accountID: "alice")
        XCTAssertEqual(
            TeamsFrameRegistry.loadApps(defaults: defaults, accountID: "bob"),
            TeamsFrameRegistry.seedApps)
        XCTAssertNil(TeamsFrameRegistry.loadSelectedID(defaults: defaults, accountID: "bob"))
        XCTAssertEqual(
            TeamsFrameRegistry.loadApps(defaults: defaults, accountID: "alice").map(\.id), ["a"])
        XCTAssertEqual(
            TeamsFrameRegistry.loadSelectedID(defaults: defaults, accountID: "alice"), "a")
    }

    /// P2-B09: removal settles — after `forgetAccountSettled` the account's
    /// website data is actually gone from WebKit and its registry keys are
    /// purged, not merely dereferenced.
    func testForgetAccountSettledPurgesDataAndRegistry() async {
        let defaults = freshDefaults()
        // Fresh identifier per run: no cross-run website-data coupling —
        // a previous run's store (or a wedged daemon) must not decide
        // this run's result.
        let profile = "msg-p05-fg-\(UUID().uuidString)"
        let store = TeamsFrameStore(defaults: defaults)
        store.activate(accountID: profile)
        store.addApp(TeamsFrameApp(
            id: "fg-app", label: "FG", entityURL: "https://fg.example/app"))
        await setCookie(
            domain: "login.microsoftonline.com", name: "msg-p05-fg",
            in: store.dataStore!)
        let seeded = await cookieNames(in: store.dataStore!)
        XCTAssertTrue(seeded.contains("msg-p05-fg"))

        await store.forgetAccountSettled(profile)
        XCTAssertNil(store.dataStore, "local refs dropped first")
        XCTAssertEqual(
            TeamsFrameRegistry.loadApps(defaults: defaults, accountID: profile),
            TeamsFrameRegistry.seedApps)
        let reopened = WKWebsiteDataStore(
            forIdentifier: TeamsFrameConfig.dataStoreIdentifier(for: profile))
        let remaining = await cookieNames(in: reopened)
        XCTAssertFalse(
            remaining.contains("msg-p05-fg"),
            "declared cleared only after WebKit settles")
        store.destroy()
    }
}
