// MsgB04RegressionTests.swift — lane msg-b04 (B07 + B08) regression tests.
// B07: request-to-document binding, iframe relay origin, port-aware origins.
// B08: hosted-tab content vs manifest, credential origins/clientIDs, ports.
// All tests use pre-existing public/internal APIs so they compile on the
// pre-fix tree and fail there (red-proofed); they pass with the fix.
import AppKit
import WebKit
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class MsgB04RegressionTests: XCTestCase {
    private func launch(
        appID: String = "victim-app",
        content: String = "https://victim.example/tab",
        resource: String? = "api://victim.example",
        webAppID: String? = "victim-client",
        domains: [String] = ["victim.example"],
        transport: TeamsJSTransport = .frameless
    ) -> TeamsAppLaunch {
        TeamsAppLaunch(appID: appID, entityID: "home", contentTemplate: content,
                       resource: resource, webAppID: webAppID, validDomains: domains,
                       transport: transport)
    }

    private func context() -> TeamsJSAppContext { TeamsJSAppContext() }

    // MARK: B07 — iframe main-frame origin is the relay only

    func testIframeReceiveRefusesNonRelayOrigin() {
        let host = TeamsJSHost(transport: .iframe, launch: launch(transport: .iframe), context: context())
        host.trustsBlankOrigin = false
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        host.attach(web)
        var events: [TeamsJSEvent] = []
        host.onEvent = { events.append($0) }
        // getContext from an attacker main frame (not the relay).
        let body = #"{"id":1,"func":"getContext","args":[]}"#
        host.receive(body, isMainFrame: true, origin: URL(string: "https://evil.example/"))
        // New: refused, never answered. Old iframe path trusted any main frame.
        XCTAssertTrue(events.contains(where: { $0.function == "getContext" && !$0.answered }),
                      "iframe evil main frame must be refused, got \(events.map { "\($0.function):\($0.answered)" })")
        host.detach()
    }

    func testIframeReceiveAcceptsRelayOriginControl() {
        let host = TeamsJSHost(transport: .iframe, launch: launch(transport: .iframe), context: context())
        host.trustsBlankOrigin = false
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        host.attach(web)
        var events: [TeamsJSEvent] = []
        host.onEvent = { events.append($0) }
        let body = #"{"id":2,"func":"getContext","args":[]}"#
        host.receive(body, isMainFrame: true, origin: URL(string: "https://teams.microsoft.com"))
        XCTAssertTrue(events.contains(where: { $0.function == "getContext" && $0.answered }),
                      "relay origin must be accepted, got \(events.map { "\($0.function):\($0.answered)" })")
        host.detach()
    }

    func testFramelessReceiveStillEnforcesAppOrigin() {
        let host = TeamsJSHost(transport: .frameless, launch: launch(), context: context())
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        host.attach(web)
        var events: [TeamsJSEvent] = []
        host.onEvent = { events.append($0) }
        host.receive(#"{"id":3,"func":"getContext","args":[]}"#,
                     isMainFrame: true, origin: URL(string: "https://evil.example/"))
        XCTAssertTrue(events.contains(where: { !$0.answered }),
                      "frameless evil origin must stay refused (guard against weakening)")
        host.detach()
    }

    // MARK: B07 — relay document identity, not URL shape

    func testIframeHostDocumentRequiresJsHost() {
        let fh = FrameHost(accountKey: "msg-b04-live")
        let key = FrameKey.app("msg-b04-relay")
        let l = launch(transport: .iframe)
        fh.registerHostedTab(key, launch: l, title: "R")
        guard let page = fh.page(key) else { return XCTFail("no page") }
        // Before attach there is no TeamsJS host: not the relay (old: true by shape).
        XCTAssertFalse(fh.isIframeHostDocument(page, URL(string: "https://teams.microsoft.com/")!),
                       "shape alone must not count as the relay document")
        fh.unload(key)
    }

    func testIframeHostDocumentRefusesNonDefaultPort() {
        let fh = FrameHost(accountKey: "msg-b04-live")
        let key = FrameKey.app("msg-b04-relay-port")
        fh.registerHostedTab(key, launch: launch(transport: .iframe), title: "R")
        guard let page = fh.page(key) else { return XCTFail("no page") }
        XCTAssertFalse(fh.isIframeHostDocument(page, URL(string: "https://teams.microsoft.com:8443/")!),
                       "non-default port is never the relay document (old ignored ports)")
        fh.unload(key)
    }

    // MARK: B07/B08 — ports are part of the origin

    func testAppOriginRefusesNonDefaultPort() {
        let l = launch()
        // Pattern has no port; origin on 8443 must not match (old: host-only match).
        XCTAssertFalse(TeamsJSPolicy.isAppOrigin(URL(string: "https://victim.example:8443/tab")!, launch: l),
                       "credential/navigation origin must include the port")
        XCTAssertTrue(TeamsJSPolicy.isAppOrigin(URL(string: "https://victim.example/tab")!, launch: l),
                      "control: default-port origin still matches")
    }

    func testAllowsNavigationRefusesNonDefaultPort() {
        let l = launch()
        XCTAssertFalse(TeamsJSPolicy.allowsNavigation(URL(string: "https://victim.example:8443/tab")!, launch: l),
                       "navigation must not discard the port (old: host-only)")
        XCTAssertTrue(TeamsJSPolicy.allowsNavigation(URL(string: "https://victim.example/tab")!, launch: l),
                      "control")
    }

    func testAuthResourceFallbackRefusesPortMismatch() {
        let l = launch(resource: nil, webAppID: nil, domains: ["victim.example"])
        // Requested resource on a non-default port with a port-less pattern:
        // old returned it (host-only), new refuses.
        XCTAssertNil(TeamsJSPolicy.authResource(requested: ["https://victim.example:8443/res"], launch: l),
                     "fallback resource must respect ports")
        XCTAssertEqual(TeamsJSPolicy.authResource(requested: ["https://victim.example/res"], launch: l),
                       "https://victim.example/res", "control: default port still allowed")
    }

    // MARK: B08 — tab content must validate against its manifest (live only)

    private func liveStore() -> AppStoreModel { AppStoreModel(accountKey: "msg-b04-live") }

    private func victimManifest() -> TeamsAppManifest {
        TeamsAppManifest(
            id: "victim-app", name: "Victim", staticTabs: [],
            configurableTabs: [], webApplicationInfo: TeamsAppWebInfo(id: "victim-client", resource: "api://victim.example"),
            validDomains: ["victim.example"])
    }

    func testLiveLaunchRefusesMismatchedTabHost() {
        let store = liveStore()
        store.setInstalled([victimManifest()])
        let team = TeamItem(teamId: "T1", name: "M", channels: [])
        let channel = TeamChannel(channelId: "19:c@thread.tacv2", name: "G")
        // Tab claims victim-app but points at evil.example.
        let evil = ChannelTab(id: "t-evil", name: "E", appID: "victim-app",
                              contentURL: "https://evil.example/tab", entityID: "e1")
        XCTAssertNil(store.launch(forTab: evil, team: team, channel: channel),
                     "live mismatched tab must get no credential host (old appended evil host)")
    }

    func testLiveLaunchKeepsMatchedTabHostControl() {
        let store = liveStore()
        store.setInstalled([victimManifest()])
        let team = TeamItem(teamId: "T1", name: "M", channels: [])
        let channel = TeamChannel(channelId: "19:c@thread.tacv2", name: "G")
        let ok = ChannelTab(id: "t-ok", name: "O", appID: "victim-app",
                            contentURL: "https://victim.example/tab", entityID: "e1")
        let l = store.launch(forTab: ok, team: team, channel: channel)
        XCTAssertNotNil(l, "control: matched tab still hosts")
        XCTAssertEqual(l?.validDomains, ["victim.example"], "never appends tab-supplied hosts")
        XCTAssertEqual(l?.webAppID, "victim-client")
    }

    func testLiveLaunchRefusesUnmatchedTab() {
        let store = liveStore()
        // No manifests installed: any hostable tab is unprivileged (nil).
        // Old live code hosted it (appended host) with no manifest.
        let team = TeamItem(teamId: "T1", name: "M", channels: [])
        let channel = TeamChannel(channelId: "19:c@thread.tacv2", name: "G")
        let tab = ChannelTab(id: "t-u", name: "U", contentURL: "https://unknown.example/tab")
        XCTAssertNil(store.launch(forTab: tab, team: team, channel: channel),
                     "live unmatched tab must be unprivileged web (old hosted it)")
    }

    func testHostLookupAmbiguousIsNil() {
        let store = liveStore()
        let dup = victimManifest()
        var dup2 = dup
        dup2.id = "victim-clone"
        store.setInstalled([dup, dup2])
        // No appID: two manifests claim victim.example -> ambiguous -> nil.
        // Old returned the first match.
        let tab = ChannelTab(id: "t-a", name: "A", contentURL: "https://victim.example/tab")
        XCTAssertNil(store.app(forTab: tab), "ambiguous host match must be nil")
    }

    // MARK: B08 — NAA requires the manifest client (broker must not be reached otherwise)

    @MainActor
    private final class FakeBroker: TeamsJSTokenBroker {
        var naaCalls = 0
        func authToken(resource: String) async -> TeamsJSTokenResult { .failure("no", transient: false) }
        func naaToken(clientID: String, scopes: String, origin: String) async -> TeamsJSTokenResult {
            naaCalls += 1
            return .failure("no", transient: false)
        }
    }

    /// Builds a valid `nestedAppAuth.execute` page message via
    /// JSONSerialization (never hand-escaped: a prior draft escaped the
    /// outer structure too and both NAA tests proved nothing).
    private func naaOuter(id: Int, requestID: String, clientID: String, scope: String) throws -> String {
        let inner: [String: Any] = ["method": "GetToken", "requestId": requestID,
                                    "tokenParams": ["clientId": clientID, "scope": scope]]
        let innerData = try JSONSerialization.data(withJSONObject: inner)
        let innerString = String(data: innerData, encoding: .utf8) ?? ""
        let outer: [String: Any] = ["id": id, "func": "nestedAppAuth.execute", "args": [innerString]]
        let outerData = try JSONSerialization.data(withJSONObject: outer)
        return String(data: outerData, encoding: .utf8) ?? ""
    }

    func testNaaMismatchedClientNeverReachesBroker() async throws {
        let l = launch() // webAppID victim-client
        let host = TeamsJSHost(transport: .frameless, launch: l, context: context())
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        host.attach(web)
        let fake = FakeBroker()
        host.broker = fake
        // NAA GetToken for another client on the app's own origin.
        let outer = try naaOuter(id: 11, requestID: "b04-evil", clientID: "evil-client", scope: "User.Read")
        host.receive(outer, isMainFrame: true, origin: URL(string: "https://victim.example/"))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(fake.naaCalls, 0, "mismatched clientID must be refused before brokering (old forwarded any client)")
        host.detach()
    }

    func testNaaMatchedClientReachesBrokerControl() async throws {
        let l = launch()
        let host = TeamsJSHost(transport: .frameless, launch: l, context: context())
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        host.attach(web)
        let fake = FakeBroker()
        host.broker = fake
        let outer = try naaOuter(id: 12, requestID: "b04-ok", clientID: "victim-client", scope: "User.Read")
        host.receive(outer, isMainFrame: true, origin: URL(string: "https://victim.example/"))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(fake.naaCalls, 1, "control: manifest client still brokers")
        host.detach()
    }
}
