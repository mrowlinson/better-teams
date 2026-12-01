// MsgS3cRegressionTests.swift — lane msg-s3c (message.md Part 1 §3,
// Medium rows 9-14): canonical web=1, typed/redacted token diagnostics,
// bounded unhandled-API table, categorized TeamsJS diagnostics, demo NAA
// fixture shape, atomic download reservation, content-rule settle.
import Foundation
import XCTest

@testable import BetterTeamsUI

@MainActor
final class MsgS3cRegressionTests: XCTestCase {
    // MARK: web=1 canonicalization (F6a)

    func testViewURLRewritesAnyWebParamToSingleWeb1() throws {
        let file = "https://contoso.sharepoint.com/sites/x/Budget.xlsx"
        let zero = try XCTUnwrap(OfficeDocumentView.viewURL(URL(string: file + "?web=0")!))
        XCTAssertEqual(URLComponents(url: zero, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "web", value: "1")], "web=0 is not view mode")
        let dup = try XCTUnwrap(OfficeDocumentView.viewURL(URL(string: file + "?web=1&web=1")!))
        XCTAssertEqual(URLComponents(url: dup, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "web", value: "1")], "duplicates collapse")
        let canon = try XCTUnwrap(OfficeDocumentView.viewURL(URL(string: file + "?web=1")!))
        XCTAssertEqual(canon.query, "web=1", "canonical stays")
        // Control: non-documents and other hosts are untouched.
        XCTAssertNil(OfficeDocumentView.viewURL(URL(string: "https://contoso.sharepoint.com/sites/x/a.pdf?web=0")!))
        XCTAssertNil(OfficeDocumentView.viewURL(URL(string: "https://example.com/a.docx?web=0")!))
    }

    func testLoopViewURLRewritesAnyWebParamToSingleWeb1() throws {
        let loop = "https://contoso.sharepoint.com/personal/u/Demo.loop"
        let zero = try XCTUnwrap(OfficeDocumentView.loopViewURL(URL(string: loop + "?web=0")!))
        XCTAssertEqual(URLComponents(url: zero, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "web", value: "1")])
        XCTAssertNil(OfficeDocumentView.loopViewURL(URL(string: "https://example.com/x.loop?web=0")!),
                     "other hosts are not Loop pages")
    }

    // MARK: typed/redacted token diagnostics (F5d)

    func testUserMessageNeverForwardsGrantText() {
        let consent = "token grant failed (HTTP 400): bob@example.com AADSTS65001: tenant t"
        XCTAssertEqual(CoreTokenBroker.userMessage(consent), "consent_required")
        XCTAssertTrue(TeamsJSPolicy.needsConsent(CoreTokenBroker.userMessage(consent)),
                      "the consent signal survives categorization")
        XCTAssertFalse(CoreTokenBroker.userMessage(consent).contains("bob@example.com"))
        let transient = "error sending request to https://login.example.com for bob@example.com"
        let tmsg = CoreTokenBroker.userMessage(transient)
        XCTAssertTrue(CoreTokenBroker.isTransient(transient))
        XCTAssertFalse(tmsg.contains("bob@example.com"), "truncation is not redaction")
        XCTAssertFalse(tmsg.contains("login.example.com"))
        let other = "broker blew up on alice@example.com\nsecond line"
        XCTAssertEqual(CoreTokenBroker.userMessage(other), "Token request failed.")
    }

    func testDemoNAAFixtureCarriesNonemptyProtocolShapedIDToken() async throws {
        let broker = DemoTokenBroker()
        let result = await broker.naaToken(clientID: "c", scopes: "s", origin: "https://tasks.example.com")
        guard case .token(_, _, let idToken) = result else { return XCTFail("demo mints") }
        let id = try XCTUnwrap(idToken)
        XCTAssertFalse(id.isEmpty, "MSAL rejects an empty id token")
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        XCTAssertEqual(parts.count, 3, "JWT-shaped")
        var padded = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while padded.count % 4 != 0 { padded.append("=") }
        let text = String(decoding: try XCTUnwrap(Data(base64Encoded: padded)), as: UTF8.self)
        XCTAssertTrue(text.contains("demo"), "clearly not a credential: \(text)")
        XCTAssertFalse(text.contains("eyJ"), "no nested real token")
    }

    // MARK: bounded/categorized TeamsJS diagnostics (F5a-c)

    private func host() -> TeamsJSHost {
        let js = TeamsJSHost(transport: .frameless, launch: TeamsAppLaunch(
            appID: "s3", entityID: "home", contentTemplate: "https://tasks.example.com/tab",
            resource: nil, validDomains: ["tasks.example.com"], transport: .frameless),
            context: TeamsJSAppContext())
        js.trustsBlankOrigin = true
        return js
    }

    private func send(_ js: TeamsJSHost, _ obj: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: obj)
        js.receive(String(decoding: data, as: UTF8.self), isMainFrame: true, origin: nil)
    }

    func testUnhandledAPITableIsBounded() {
        let js = host()
        for i in 0..<200 {
            send(js, ["id": i, "func": "probe.api\(i)", "args": []])
        }
        XCTAssertLessThanOrEqual(js.unhandled.count, TeamsJSHost.maxUnhandled + 1)
        XCTAssertNotNil(js.unhandled["other"], "overflow collapses into other")
    }

    func testFailureDiagnosticsCarryCategoriesNotPageText() {
        let js = host()
        var events: [TeamsJSEvent] = []
        js.onEvent = { events.append($0) }
        send(js, ["id": 1, "func": "appInitialization.failure", "args": ["Other bob@example.com"]])
        send(js, ["id": 2, "func": "appInitialization.failure", "args": ["AuthFailed"]])
        send(js, ["id": 3, "func": "registerHandler", "args": ["secret-handler-bob@example.com"]])
        for e in events {
            XCTAssertFalse(e.function.contains("bob"), e.function)
            XCTAssertFalse(e.detail.contains("bob"), "\(e.function): \(e.detail)")
        }
        XCTAssertEqual(events.first { $0.function == "appInitialization.failure" }?.detail, "reported")
    }

    func testAdvertisedMenuAPIsAnswerInsteadOfHanging() {
        let js = host()
        var events: [TeamsJSEvent] = []
        js.onEvent = { events.append($0) }
        send(js, ["id": 1, "func": "setNavBarMenu", "args": []])
        let got = events.first { $0.function == "setNavBarMenu" }
        XCTAssertEqual(got?.answered, true)
        XCTAssertEqual(got?.detail, "unsupported", "protocol-defined unsupported answer")
    }

    func testNAAMethodNamesNeverReachDiagnostics() {
        let js = host()
        var events: [TeamsJSEvent] = []
        js.onEvent = { events.append($0) }
        let evil = #"{"method":"Evil bob@example.com","requestId":"r1"}"#
        send(js, ["id": 1, "func": "nestedAppAuth.execute", "data": evil])
        send(js, ["id": 2, "func": "nestedAppAuth.execute", "data": #"{"method":"GetToken","requestId":"r2"}"#])
        XCTAssertFalse(events.isEmpty)
        for e in events {
            XCTAssertFalse(e.function.contains("Evil"), e.function)
            XCTAssertFalse(e.detail.contains("Evil"), e.detail)
            XCTAssertFalse(e.detail.contains("bob"), e.detail)
        }
        XCTAssertTrue(events.contains { $0.function == "nestedAppAuth" && $0.detail == "token" })
        XCTAssertTrue(events.contains { $0.function == "nestedAppAuth" && $0.detail == "unsupported" })
    }

    // MARK: atomic download reservation (F4b)

    func testReserveDestinationNeverDealsTheSamePathTwice() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msg-s3c-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try XCTUnwrap(FramePage.reserveDestination(in: dir, base: "Budget", ext: "xlsx"))
        let second = try XCTUnwrap(FramePage.reserveDestination(in: dir, base: "Budget", ext: "xlsx"))
        XCTAssertNotEqual(first, second, "two pending downloads never share a path")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path), "reserved on disk")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path), "reserved on disk")
        XCTAssertEqual(second.lastPathComponent, "Budget 2.xlsx")
    }

    // MARK: content rules settle either way (F4a)

    func testPaneContentRulesSettleReadyOrFailed() async {
        PaneContentRules.prepare()
        let settled = await TestWait.until {
            PaneContentRules.ready || PaneContentRules.blockingUnavailable
        }
        XCTAssertTrue(settled, "a deferred first load must never wait forever")
    }
}
