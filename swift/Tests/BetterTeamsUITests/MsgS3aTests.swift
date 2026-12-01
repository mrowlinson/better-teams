// MsgS3aTests.swift — lane msg-s3a regression tests (message.md Part 1
// §3, High rows 1-4): download policy before the grant with demo never
// resolving a real user folder; launch identity covering privilege/
// context with bridge eviction on change; SharePoint session cookies
// pinned to the exact secure HTTPS origin; https-only live panes.
import AppKit
import WebKit
import XCTest
import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class MsgS3aTests: XCTestCase {
    private let real = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Downloads", isDirectory: true).standardizedFileURL.path

    private func assertNotReal(_ path: String, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        XCTAssertFalse(p == real || p.hasPrefix(real + "/"), "\(what) resolves into the real ~/Downloads", file: file, line: line)
    }

    // MARK: row 1 — downloads

    func testDemoNeverResolvesRealUserFolders() {
        assertNotReal(FrameHost.demoDownloads().path, "demo downloads")
        assertNotReal(FrameHost(accountKey: "demo").downloadsFolder.path, "demo host folder")
        // The production demo folder (never the saved preference either):
        // private temp, never the real ~/Downloads.
        let prod = FrameHost.demoDownloads(test: false)
        assertNotReal(prod.path, "production demo folder")
        XCTAssertNotEqual(prod.standardizedFileURL.path,
                          UserFolders.downloads(test: false).standardizedFileURL.path,
                          "demo never shares the real Downloads folder")
    }

    func testResponsePolicyNeedsAWebScheme() {
        func r(_ url: String) -> URLResponse {
            HTTPURLResponse(url: URL(string: url)!, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/octet-stream", "Content-Length": "10"])!
        }
        XCTAssertEqual(FrameHost.responsePolicy(r("ftp://tasks.example.com/deck.zip"), mainFrame: true, canShow: false),
                       .cancel, "a non-web answer never downloads")
    }

    // MARK: row 2 — launch identity

    private func launch(resource: String? = nil, title t: String = "T") -> TeamsAppLaunch {
        TeamsAppLaunch(appID: "s3a", entityID: "e", contentTemplate: "https://tasks.example.com/tab",
                       resource: resource, validDomains: ["tasks.example.com"])
    }

    private func hosted(_ host: FrameHost, _ key: FrameKey) -> TeamsJSHost? { host.teamsJSHost(key) }

    func testPrivilegeChangeRebuildsTheBridge() throws {
        let host = FrameHost(accountKey: "demo")
        let key = FrameKey.tab("s3a-rebuild"), box = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        host.registerHostedTab(key, launch: launch(resource: "api://a.example.com"), title: "T")
        host.attach(key, to: box)
        let js0 = try XCTUnwrap(hosted(host, key))
        XCTAssertEqual(js0.launch.resource, "api://a.example.com")
        // Unchanged re-registration keeps the resident bridge.
        host.registerHostedTab(key, launch: launch(resource: "api://a.example.com"), title: "T2")
        XCTAssertTrue(hosted(host, key) === js0, "unchanged launch keeps its bridge")
        // A resource change is a new launch: the old bridge is gone.
        host.registerHostedTab(key, launch: launch(resource: "api://b.example.com"), title: "T")
        XCTAssertNil(hosted(host, key), "the stale bridge is evicted on privilege change")
        host.attach(key, to: box)
        let js1 = try XCTUnwrap(hosted(host, key))
        XCTAssertFalse(js1 === js0)
        XCTAssertEqual(js1.launch.resource, "api://b.example.com")
        XCTAssertTrue(host.isNativelyHosted(key))
    }

    func testPlainTabOverAHostedKeyLeavesTheNativeHost() throws {
        let host = FrameHost(accountKey: "demo")
        let key = FrameKey.tab("s3a-plain"), box = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        host.registerHostedTab(key, launch: launch(resource: "api://a.example.com"), title: "T")
        host.attach(key, to: box)
        XCTAssertTrue(host.isNativelyHosted(key))
        host.registerTab(key, url: URL(string: "https://example.com/")!, title: "P")
        XCTAssertFalse(host.isNativelyHosted(key), "hosted -> plain clears the native host")
        XCTAssertNil(host.teamsJSHost(key), "the bridge is gone")
    }

    // MARK: row 3 — SharePoint session cookies

    private func resp(url: String, cookies: String) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: url)!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Set-Cookie": cookies])!
    }

    func testCookiesNeedTheExactSecureOrigin() throws {
        let host = "contoso.sharepoint.com"
        // Control: the host's own secure cookie is kept.
        let kept = SharePointSession.cookies(
            from: resp(url: "https://contoso.sharepoint.com/_api/x", cookies: "SPOIDCRL=abc; path=/; secure; HttpOnly"),
            host: host)
        XCTAssertEqual(kept.map(\.name), ["SPOIDCRL"])
        // A parent SharePoint domain cookie would broaden every tenant.
        XCTAssertTrue(SharePointSession.cookies(
            from: resp(url: "https://contoso.sharepoint.com/_api/x", cookies: "wide=1; domain=.sharepoint.com; path=/; secure"),
            host: host).isEmpty, "parent-domain cookie dropped")
        // No Secure attribute: not a session cookie to keep.
        XCTAssertTrue(SharePointSession.cookies(
            from: resp(url: "https://contoso.sharepoint.com/_api/x", cookies: "plain=1; path=/"),
            host: host).isEmpty, "non-secure cookie dropped")
        // A redirected or mismatched answer yields nothing.
        XCTAssertTrue(SharePointSession.cookies(
            from: resp(url: "https://evil.example.net/_api/x", cookies: "SPOIDCRL=abc; path=/; secure"),
            host: host).isEmpty, "mismatched origin dropped")
        // Not https: nothing.
        XCTAssertTrue(SharePointSession.cookies(
            from: resp(url: "http://contoso.sharepoint.com/_api/x", cookies: "SPOIDCRL=abc; path=/; secure"),
            host: host).isEmpty, "plain-http origin dropped")
    }

    @MainActor
    private final class RefusedBroker: TeamsJSTokenBroker {
        func authToken(resource: String) async -> TeamsJSTokenResult { .failure("test: no token", transient: false) }
        func naaToken(clientID: String, scopes: String, origin: String) async -> TeamsJSTokenResult {
            .failure("n/a", transient: false)
        }
    }

    func testFailureBackoffIsShorterThanSessionLifetime() async {
        let sessions = SharePointSessions()
        let hosts = ["s3a-contoso.sharepoint.com"]
        XCTAssertEqual(sessions.stale(hosts), hosts, "never tried: stale")
        await sessions.prepare(hosts, broker: RefusedBroker(), store: .nonPersistent())
        XCTAssertTrue(sessions.stale(hosts).isEmpty, "a failed try still waits (no hot loop)")
        XCTAssertEqual(sessions.stale(hosts, now: Date().addingTimeInterval(SharePointSessions.failureBackoff + 1)), hosts,
                       "a refusal does not park the host for the session lifetime")
        XCTAssertTrue(sessions.stale(hosts, now: Date().addingTimeInterval(SharePointSessions.failureBackoff - 1)).isEmpty,
                      "control: still inside the backoff, no retry yet")
    }

    // MARK: row 4 — allowlists

    func testLiveContentNeedsHTTPS() {
        func l(_ transport: TeamsJSTransport = .frameless) -> TeamsAppLaunch {
            TeamsAppLaunch(appID: "s3a", entityID: "e", contentTemplate: "https://tasks.example.com/tab",
                           validDomains: ["*.contoso.com"], transport: transport)
        }
        XCTAssertFalse(TeamsJSPolicy.allowsNavigation(URL(string: "http://login.microsoftonline.com/x")!, launch: l()),
                       "auth over http stays out of the pane")
        XCTAssertFalse(TeamsJSPolicy.allowsNavigation(URL(string: "http://tasks.example.com/next")!, launch: l()),
                       "content over http stays out of the pane")
        XCTAssertFalse(TeamsJSPolicy.allowsNavigation(URL(string: "http://a.contoso.com/x")!, launch: l()),
                       "a valid domain over http stays out of the pane")
        XCTAssertTrue(TeamsJSPolicy.allowsNavigation(URL(string: "https://tasks.example.com/next")!, launch: l()),
                      "control: content over https stays")
    }

    func testExceptionalTypesStayInContext() {
        let l = TeamsAppLaunch(appID: "s3a", entityID: "e", contentTemplate: "https://tasks.example.com/tab")
        XCTAssertTrue(TeamsJSPolicy.allowsNavigation(URL(string: "about:blank")!, launch: l))
        XCTAssertFalse(TeamsJSPolicy.allowsNavigation(URL(string: "data:text/html,x")!, launch: l))
        XCTAssertFalse(TeamsJSPolicy.allowsNavigation(URL(string: "blob:https://tasks.example.com/u")!, launch: l))
    }

    func testLaunchResolutionNeedsWebSchemesAndHTTPSDirect() throws {
        XCTAssertNil(FramePolicy.launch(url: "file:///etc/passwd"), "arbitrary schemes never launch")
        XCTAssertNil(FramePolicy.launch(url: "ftp://example.com/x"), "arbitrary schemes never launch")
        XCTAssertNil(FramePolicy.launch(url: "myapp://open"), "arbitrary schemes never launch")
        let http = try XCTUnwrap(FramePolicy.launch(url: "http://contoso.sharepoint.com/sites/x"))
        guard case .external = http else { return XCTFail("http standalone is an external action, not a pane") }
        let https = try XCTUnwrap(FramePolicy.launch(url: "https://contoso.sharepoint.com/sites/x"))
        guard case .direct = https else { return XCTFail("control: https standalone loads directly") }
    }

    func testIsAllowedNeedsAWebScheme() throws {
        let host = FrameHost(accountKey: "demo")
        host.registerTab(.tab("s3a-scheme"), url: URL(string: "https://example.com/")!, title: "S")
        let p = try XCTUnwrap(host.page(.tab("s3a-scheme")))
        XCTAssertFalse(host.isAllowed(URL(string: "foo://login.microsoftonline.com/x")!, for: p),
                       "a host string on a non-web scheme grants nothing")
        XCTAssertFalse(host.isAllowed(URL(string: "http://login.microsoftonline.com/x")!, for: p),
                       "auth over http stays out of the pane")
        XCTAssertTrue(host.isAllowed(URL(string: "https://login.microsoftonline.com/x")!, for: p),
                      "control: auth over https stays")
    }

    func testWebSessionSignInURLIsCanonicalAuth() throws {
        let url = try XCTUnwrap(FrameHost(accountKey: "demo").webSessionSignInURL())
        XCTAssertEqual(url.scheme?.lowercased(), "https")
        XCTAssertTrue(FrameHost.isAuthHost(url), "the sign-in starts on a canonical auth host")
    }
}
