// MsgS2dUITests.swift — lane msg-s2d (message.md Part 1 §2, rows 14-17):
// regression tests for the Medium findings in auth-web (M14) and deep
// links (M17), plus the side-window removal observer (M15c). No network,
// no real core profile, no window ever orders front (presenter stubbed).
import AppKit
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class MsgS2dUITests: XCTestCase {
    // MARK: - M14b: consent needs a real code item, never an error

    func testConsentGrantedParsesQueryItems() {
        let base = TeamsJSPolicy.nativeRedirect
        XCTAssertTrue(TeamsJSPolicy.consentGranted(callbackURL: "\(base)?code=REAL-CODE&state=x"))
        // An error (denied) with a code never counts as acceptance.
        XCTAssertFalse(TeamsJSPolicy.consentGranted(callbackURL: "\(base)?code=C&error=access_denied"))
        XCTAssertFalse(TeamsJSPolicy.consentGranted(callbackURL: "\(base)?error=access_denied"))
        // An empty code is not a grant (`contains("code=")` said yes).
        XCTAssertFalse(TeamsJSPolicy.consentGranted(callbackURL: "\(base)?code="))
        XCTAssertFalse(TeamsJSPolicy.consentGranted(callbackURL: "\(base)?other=1"))
        XCTAssertFalse(TeamsJSPolicy.consentGranted(callbackURL: "not a url"))
    }

    // MARK: - M14c: page-problem host match is dot-bounded

    func testPageCheckRejectsLookalikeHosts() {
        XCTAssertFalse(SignInPageCheck.needsBrowser(
            url: URL(string: "https://login.microsoft.com.evil.example/fido/x"), pageText: ""))
        XCTAssertFalse(SignInPageCheck.needsBrowser(
            url: URL(string: "https://evil-login.microsoftonline.com/abc/fido/x"), pageText: ""))
        // Exact and subdomain hosts still match.
        XCTAssertTrue(SignInPageCheck.needsBrowser(
            url: URL(string: "https://login.microsoft.com/common/fido/get?x"), pageText: ""))
        XCTAssertTrue(SignInPageCheck.needsBrowser(
            url: URL(string: "https://sub.login.microsoftonline.com/a/fido/b"), pageText: ""))
        // Unrelated text on a plain host is not a browser step.
        XCTAssertFalse(SignInPageCheck.needsBrowser(
            url: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize"),
            pageText: "Approve sign in request. Open your Authenticator app"))
    }

    // MARK: - M14d: problem state is per-navigation, stale probes die

    func testChromeResetsProblemOnNextNavigation() {
        let chrome = SignInWebChrome()
        chrome.completeCheck(generation: chrome.generation, url: nil,
                             pageText: "Error AADSTS53000: device must be managed", finished: false)
        XCTAssertEqual(chrome.problem, .needsBrowser)
        XCTAssertTrue(chrome.pageChecked)
        chrome.beginNavigation()
        XCTAssertNil(chrome.problem, "a new page clears the previous page's problem")
        XCTAssertFalse(chrome.pageChecked)
    }

    func testChromeDiscardsStaleProbe() {
        let chrome = SignInWebChrome()
        let stale = chrome.generation
        chrome.beginNavigation()
        chrome.completeCheck(generation: stale, url: nil,
                             pageText: "Error AADSTS53000: device must be managed", finished: false)
        XCTAssertNil(chrome.problem, "an earlier page's probe must not mark the new page")
        XCTAssertFalse(chrome.pageChecked)
    }

    func testChromeIgnoresProbeAfterFinish() {
        let chrome = SignInWebChrome()
        chrome.completeCheck(generation: chrome.generation, url: nil,
                             pageText: "Error AADSTS53000: device must be managed", finished: true)
        XCTAssertNil(chrome.problem)
        XCTAssertFalse(chrome.pageChecked)
    }

    // MARK: - M15c: removal closes the visible side window

    func testDropClosesOnlyTheRemovedAccountsWindow() async throws {
        let saved = PopOutPresenter.present
        PopOutPresenter.present = { _ in }
        addTeardownBlock { PopOutPresenter.present = saved }
        let (app, _, nav) = GuardSupport.demoModel()
        addTeardownBlock { _ = nav }
        // A live (non-demo) model: demo options refuse side windows.
        let model = WindowModel(graph: app, accountKey: "s2d-live", options: LaunchOptions(args: []))
        let navigator = Navigator(model: model)
        model.navigator = navigator
        addTeardownBlock { withExtendedLifetime(navigator) {} }
        app.accounts.adoptLegacy(displayName: "Claire Dawson")
        app.accounts.appendRecordWithoutProfileFlip(
            profile: "s2d-second", displayName: "Daniel Foster", upn: "daniel@example.test")
        let first = try XCTUnwrap(app.accounts.activeID)
        AccountWindowController.show(model, accountID: first)
        AccountWindowController.show(model, accountID: "s2d-second")
        let w1 = try XCTUnwrap(AccountWindowController.window(for: first))
        let w2 = try XCTUnwrap(AccountWindowController.window(for: "s2d-second"))
        addTeardownBlock { w2.close(); w1.close() }
        // Removal evicts the graph: the visible window must go with it.
        app.accountWindows.drop(accountID: "s2d-second")
        var closed = false
        for _ in 0..<100 {
            if AccountWindowController.window(for: "s2d-second") == nil { closed = true; break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(closed, "the removed account's window must close itself")
        XCTAssertNotNil(AccountWindowController.window(for: first), "other windows stay")
    }

    // MARK: - M17: deep-link boundary

    func testRouteParsesCanonicalComponents() {
        // Uppercase scheme/host still routes (URL semantics).
        let upper = AppDelegate.deepLinkRoute(URL(string: "BETTERTEAMS://CHAT/19:abc?tab=files")!)
        XCTAssertEqual(upper?.head, "chat")
        XCTAssertEqual(upper?.tail, ["19:abc"])
        XCTAssertEqual(upper?.section, .chat)
        // Fragments never leak into the query.
        let frag = Route(string: "betterteams://chat/19:abc?tab=files#frag")!
        XCTAssertEqual(frag.query, ["tab": "files"])
        // Bare paths parse as before.
        let bare = Route(string: "teams/demo-team/demo-channel?tab=posts&thread=demo-thread")!
        XCTAssertEqual(bare.head, "teams")
        XCTAssertEqual(bare.query["thread"], "demo-thread")
        XCTAssertNil(Route(string: "betterteams://"))
    }

    func testRouteDescriptionRoundTripsEscapedSegments() {
        let r = Route(path: ["chat", "a/b?c#d"], query: ["q": "a&b=c+d", "tab": "files"])
        let back = Route(string: r.description)
        XCTAssertEqual(back, r, "description must escape so it re-parses: \(r.description)")
    }

    func testStrippingEvidenceModifiersKeepsLiveKeys() {
        let r = Route(string: "chat/x?tab=files&message=m1&state=error&sheet=y&find=1&connection=offline")!
        let stripped = r.strippingEvidenceModifiers()
        XCTAssertEqual(stripped.query, ["tab": "files", "message": "m1"])
    }

    func testWrappedURLRequiresExactWrapperAndScheme() {
        XCTAssertNotNil(AppDelegate.deepLinkWrappedURL(
            URL(string: "betterteams://open?url=https%3A%2F%2Fteams.microsoft.com%2Fl%2Fchat")!))
        XCTAssertNotNil(AppDelegate.deepLinkWrappedURL(
            URL(string: "betterteams://open?url=msteams%3A%2Fl%2Fchat%2F0%2F0")!))
        // Wrong host: not the wrapper.
        XCTAssertNil(AppDelegate.deepLinkWrappedURL(
            URL(string: "betterteams://evil.example?url=https%3A%2F%2Fexample.com")!))
        // Wrapper with a path: not the wrapper.
        XCTAssertNil(AppDelegate.deepLinkWrappedURL(
            URL(string: "betterteams://open/extra?url=https%3A%2F%2Fexample.com")!))
        // Unplaceable inner schemes never reach the router.
        XCTAssertNil(AppDelegate.deepLinkWrappedURL(
            URL(string: "betterteams://open?url=javascript%3Aalert(1)")!))
        XCTAssertNil(AppDelegate.deepLinkWrappedURL(
            URL(string: "betterteams://open?url=customscheme%3A%2F%2Fx")!))
        // Section routes are not wrapped links.
        XCTAssertNil(AppDelegate.deepLinkWrappedURL(URL(string: "betterteams://chat/19:abc")!))
    }

    func testColdLinksQueueUntilShellExists() {
        AppDelegate.pendingDeepLinks = []
        addTeardownBlock { AppDelegate.pendingDeepLinks = [] }
        let valid = URL(string: "betterteams://chat/c1")!
        AppDelegate.openDeepLink(valid, shell: nil)
        XCTAssertEqual(AppDelegate.pendingDeepLinks, [valid], "a valid cold link waits")
        AppDelegate.openDeepLink(URL(string: "betterteams://open?url=notaurl%3A%3A%3A")!, shell: nil)
        XCTAssertEqual(AppDelegate.pendingDeepLinks, [valid], "garbage never queues")
        // Bounded queue.
        for i in 0..<20 {
            AppDelegate.openDeepLink(URL(string: "betterteams://chat/c\(i)")!, shell: nil)
        }
        XCTAssertEqual(AppDelegate.pendingDeepLinks.count, 10)
        XCTAssertEqual(AppDelegate.pendingDeepLinks.last, URL(string: "betterteams://chat/c19")!)
    }

    func testDrainAppliesQueuedLinksInOrder() {
        AppDelegate.pendingDeepLinks = []
        addTeardownBlock { AppDelegate.pendingDeepLinks = [] }
        let app = AppState(args: ["--demo"])
        let wc = ShellWindowController(graph: app, options: LaunchOptions(args: ["--demo"]))
        addTeardownBlock { wc.window?.close() }
        // Wrapped links route without touching a window: order is
        // observable via the refusal hook (no native handler here).
        let first = URL(string: "betterteams://open?url=https%3A%2F%2Fteams.microsoft.com%2Fl%2Fchat%3Fid%3D1")!
        let second = URL(string: "betterteams://open?url=https%3A%2F%2Fteams.microsoft.com%2Fl%2Fchat%3Fid%3D2")!
        AppDelegate.openDeepLink(first, shell: nil)
        AppDelegate.openDeepLink(second, shell: nil)
        let before = TeamsLinkRouter.refusedCount
        AppDelegate.drainPendingDeepLinks(shell: wc)
        XCTAssertTrue(AppDelegate.pendingDeepLinks.isEmpty)
        XCTAssertEqual(TeamsLinkRouter.refusedCount, before + 2)
        XCTAssertEqual(TeamsLinkRouter.lastRefused?.absoluteString,
                       "https://teams.microsoft.com/l/chat?id=2", "oldest first")
    }

    func testDrainAppliesQueuedRouteToNavigator() {
        AppDelegate.pendingDeepLinks = []
        addTeardownBlock { AppDelegate.pendingDeepLinks = [] }
        let app = AppState(args: ["--demo"])
        let wc = ShellWindowController(graph: app, options: LaunchOptions(args: ["--demo", "--evidence"]))
        addTeardownBlock { wc.window?.close() }
        wc.showShell() // off-display: installs content, orders nothing front
        AppDelegate.openDeepLink(URL(string: "betterteams://chat/cold-1")!, shell: nil)
        AppDelegate.drainPendingDeepLinks(shell: wc)
        XCTAssertTrue(AppDelegate.pendingDeepLinks.isEmpty)
        XCTAssertEqual(wc.model.nav.section, .chat)
        XCTAssertEqual(wc.model.nav.selection(in: .chat)?.id, "cold-1")
    }
}
