// CredentialedOriginTests.swift — S1: destination authentication.
//
// Recording fake asserts ZERO credential-bearing requests reach
// unapproved origins: every absolute-URL helper × a battery of hostile
// URLs must throw before the fetcher records anything. Approved origins
// still send with their credential headers; redirects revalidate;
// preauthenticated uploads stay bearer-free.
import XCTest

@testable import OstMacCore

// MARK: - Recording fake (never touches the network)

private final class RecordingAPIFetcher: TeamsAuthFetcher, @unchecked Sendable {
    struct Call: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data?
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    var response = AuthHTTPResponse(status: 200, data: Data("{}".utf8))

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return _calls
    }

    /// Requests carrying any credential header.
    var credentialed: [Call] {
        calls.filter { Self.isCredentialed(headers: $0.headers) }
    }

    static func isCredentialed(headers: [String: String]) -> Bool {
        headers.keys.contains {
            ["authorization", "authentication", "x-skypetoken"]
                .contains($0.lowercased())
        }
    }

    func send(
        method: String, url: URL, headers: [String: String], body: Data?
    ) async throws -> AuthHTTPResponse {
        lock.withLock {
            _calls.append(Call(
                method: method, url: url, headers: headers, body: body))
        }
        return response
    }
}

private final class OKRefreshFetcher: TokenRefreshFetcher, @unchecked Sendable {
    func post(url: URL, headers: [String: String], body: Data) async throws
        -> TokenHTTPResponse
    {
        TokenHTTPResponse(status: 200, data: Data("{}".utf8))
    }
}

private func XCTAssertThrowsAsync(
    _ expr: @escaping () async throws -> Void, _ message: String,
    file: StaticString = #filePath, line: UInt = #line
) async {
    do {
        try await expr()
        XCTFail("expected throw: \(message)", file: file, line: line)
    } catch {
        // Expected: the request never reached the transport.
    }
}

final class CredentialedOriginTests: XCTestCase {
    private let now: UInt64 = 1_800_000_000

    private func client(
        api: RecordingAPIFetcher
    ) async throws -> TeamsAuthClient.Client {
        var s = TokenSlots()
        s.accessToken = StoredTokenValue(
            token: "FIXTURE-AAD", expiresAt: now + 3_600)
        s.graphToken = StoredTokenValue(
            token: "FIXTURE-GRAPH", expiresAt: now + 3_600)
        s.skypeToken = StoredTokenValue(
            token: "FIXTURE-SKYPE", expiresAt: now + 3_600)
        s.refreshToken = "FIXTURE-RT"
        let store = MemoryTokenStore(now: { self.now })
        try store.save(s, profile: "p")
        return try await TeamsAuthClient.build(
            profile: "p", store: store, refreshFetcher: OKRefreshFetcher(),
            apiFetcher: api, now: { self.now })
    }

    // MARK: - zero credentialed requests to unapproved origins

    func testHelpersRefuseUnapprovedOrigins() async throws {
        let evil = [
            "http://graph.microsoft.com/v1.0/me", // cleartext
            "https://evil.example/x", // wrong host
            "https://graph.microsoft.com.evil.example/x", // suffix spoof
            "https://evilgraph.microsoft.com/x", // no-boundary spoof
            "https://graph.microsoft.com:8443/v1.0/me", // odd port
            "https://user:pass@graph.microsoft.com/v1.0/me", // userinfo
            "https://teams.microsoft.com.attacker.io/x", // redirect-style
            "ftp://graph.microsoft.com/v1.0/me", // wrong scheme
        ]
        let api = RecordingAPIFetcher()
        let c = try await client(api: api)
        for url in evil {
            await XCTAssertThrowsAsync(
                { _ = try await c.graphGetURL(url) }, "graphGetURL \(url)")
            await XCTAssertThrowsAsync(
                { _ = try await c.teamsGet(url) }, "teamsGet \(url)")
            await XCTAssertThrowsAsync(
                { _ = try await c.teamsPost(url, body: [:]) }, "teamsPost \(url)")
            await XCTAssertThrowsAsync(
                { _ = try await c.csaGet(url) }, "csaGet \(url)")
            await XCTAssertThrowsAsync(
                { _ = try await c.chatGet(url) }, "chatGet \(url)")
            await XCTAssertThrowsAsync(
                { _ = try await c.chatPost(url, body: [:]) }, "chatPost \(url)")
            await XCTAssertThrowsAsync(
                { _ = try await c.chatPut(url, body: [:]) }, "chatPut \(url)")
            await XCTAssertThrowsAsync(
                { _ = try await c.chatDelete(url) }, "chatDelete \(url)")
        }
        XCTAssertEqual(api.calls.count, 0,
                       "refused requests never reach the transport")
        XCTAssertEqual(api.credentialed.count, 0,
                       "zero credential-bearing requests to unapproved origins")
    }

    func testTeamsFamilyRejectsGraphHostsAndViceVersa() async throws {
        let api = RecordingAPIFetcher()
        let c = try await client(api: api)
        // A graph token must not ride to a Teams host…
        await XCTAssertThrowsAsync(
            { _ = try await c.graphGetURL("https://teams.microsoft.com/x") },
            "graph token to teams host")
        // …nor a chat token to the Graph host.
        await XCTAssertThrowsAsync(
            { _ = try await c.chatGet("https://graph.microsoft.com/v1.0/me") },
            "chat token to graph host")
        XCTAssertEqual(api.credentialed.count, 0)
    }

    // MARK: - approved origins still work

    func testApprovedOriginsSendWithCredentials() async throws {
        let api = RecordingAPIFetcher()
        let c = try await client(api: api)
        _ = try await c.graphGet("/me")
        _ = try await c.graphGetURL("https://graph.microsoft.com/v1.0/$batch")
        _ = try await c.teamsGet("https://fixture.teams.microsoft.com/x")
        _ = try await c.csaGet("https://fixture-csa.teams.microsoft.com/x")
        _ = try await c.chatGet("https://fixture.msg.teams.microsoft.com/x")
        XCTAssertEqual(api.calls.count, 5)
        XCTAssertEqual(api.credentialed.count, 5)
        XCTAssertEqual(
            api.calls[1].url.absoluteString,
            "https://graph.microsoft.com/v1.0/$batch")
        XCTAssertEqual(
            api.calls[0].headers["Authorization"], "Bearer FIXTURE-GRAPH")
        XCTAssertEqual(
            api.calls[2].headers["X-SkypeToken"], "FIXTURE-SKYPE")
        XCTAssertEqual(
            api.calls[3].headers["Authorization"], "Bearer FIXTURE-SKYPE")
        XCTAssertEqual(
            api.calls[4].headers["Authentication"],
            "skypetoken=FIXTURE-SKYPE")
    }

    // MARK: - preauthenticated uploads stay bearer-free but gated

    func testDriveSessionPutIsBearerFreeAndRequiresHTTPS() async throws {
        let api = RecordingAPIFetcher()
        let c = try await client(api: api)
        _ = try await c.driveSessionPut(
            uploadURL: "https://fixture.upload.example/session",
            chunk: Data([9]), start: 0, end: 0, total: 1)
        XCTAssertEqual(api.calls.count, 1)
        XCTAssertEqual(api.credentialed.count, 0,
                       "preauthenticated upload carries no credential")
        await XCTAssertThrowsAsync(
            { _ = try await c.driveSessionPut(
                uploadURL: "http://fixture.upload.example/session",
                chunk: Data([9]), start: 0, end: 0, total: 1) },
            "cleartext upload URL")
        XCTAssertEqual(api.calls.count, 1,
                       "refused upload never reaches the transport")
    }

    func testDriveSessionPutRejectsRangeLengthMismatch() async throws {
        // msg-p2d M14: a short/long fragment against its Content-Range
        // would corrupt the session — disagreement throws before any send.
        let api = RecordingAPIFetcher()
        let c = try await client(api: api)
        let good = Data([1, 2, 3, 4])
        await XCTAssertThrowsAsync(
            { _ = try await c.driveSessionPut(
                uploadURL: "https://fixture.upload.example/session",
                chunk: good, start: 0, end: 2, total: 4) },
            "short fragment")
        await XCTAssertThrowsAsync(
            { _ = try await c.driveSessionPut(
                uploadURL: "https://fixture.upload.example/session",
                chunk: good, start: 0, end: 4, total: 4) },
            "end past total")
        await XCTAssertThrowsAsync(
            { _ = try await c.driveSessionPut(
                uploadURL: "https://fixture.upload.example/session",
                chunk: good, start: 3, end: 2, total: 8) },
            "start past end")
        XCTAssertEqual(api.calls.count, 0,
                       "range-refused upload never reaches the transport")
        _ = try await c.driveSessionPut(
            uploadURL: "https://fixture.upload.example/session",
            chunk: good, start: 0, end: 3, total: 8)
        XCTAssertEqual(api.calls.count, 1)
        XCTAssertEqual(api.calls.first?.headers["Content-Range"], "bytes 0-3/8")
    }

    // MARK: - redirect revalidation (pure decision)

    func testRedirectKeepsCredentialsSameOrigin() {
        let from = URL(string: "https://graph.microsoft.com/v1.0/me")!
        let to = URL(string: "https://graph.microsoft.com/v1.0/other")!
        let headers = [
            "Authorization": "Bearer T",
            "Content-Type": "application/json",
        ]
        XCTAssertEqual(
            CredentialedRedirect.forwardedHeaders(
                from: from, to: to, headers: headers),
            headers)
    }

    func testRedirectStripsCredentialsCrossOrigin() {
        let from = URL(string: "https://graph.microsoft.com/v1.0/me")!
        let to = URL(string: "https://evil.example/x")!
        let headers = [
            "Authorization": "Bearer T",
            "Authentication": "skypetoken=T",
            "X-SkypeToken": "T",
            "X-Ms-Client-Version": "1",
            "Content-Type": "application/json",
        ]
        let forwarded = CredentialedRedirect.forwardedHeaders(
            from: from, to: to, headers: headers)
        XCTAssertNotNil(forwarded)
        XCTAssertFalse(
            forwarded!.keys.contains {
                RecordingAPIFetcher.isCredentialed(headers: [$0: ""])
            })
        XCTAssertEqual(forwarded!["X-Ms-Client-Version"], "1")
        XCTAssertEqual(forwarded!["Content-Type"], "application/json")
    }

    func testRedirectToUnsafeTargetCancels() {
        let from = URL(string: "https://graph.microsoft.com/v1.0/me")!
        for target in [
            "http://graph.microsoft.com/v1.0/me",
            "https://user@graph.microsoft.com/v1.0/me",
            "https://graph.microsoft.com:8443/v1.0/me",
        ] {
            XCTAssertNil(
                CredentialedRedirect.forwardedHeaders(
                    from: from, to: URL(string: target)!,
                    headers: ["Authorization": "Bearer T"]),
                "cancel redirect to \(target)")
        }
    }

    // MARK: - path segments + dynamic bases

    func testPathSegmentRejectsBreakout() {
        XCTAssertEqual(
            CredentialedOrigin.pathSegment("19:abc@thread.v2"), "19:abc@thread.v2")
        for bad in ["", "a/b", "a?b", "a#b", #"a\b"#, "  "] {
            XCTAssertNil(CredentialedOrigin.pathSegment(bad), bad)
        }
    }

    func testChatServicePropertyURLGatesOriginAndID() {
        let good = ReadSync.validatedPropertyURL(
            base: "https://amer.ng.msg.teams.microsoft.com",
            chatID: "19:abc@thread.v2", name: "consumptionhorizon")
        XCTAssertEqual(
            good?.absoluteString,
            "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/conversations/19:abc@thread.v2/properties?name=consumptionhorizon")
        XCTAssertNil(ReadSync.validatedPropertyURL(
            base: "https://evil.example", chatID: "19:abc@thread.v2",
            name: "consumptionhorizon"))
        XCTAssertNil(ReadSync.validatedPropertyURL(
            base: "https://amer.ng.msg.teams.microsoft.com",
            chatID: "19:abc/evil", name: "consumptionhorizon"))
    }

    func testMeetingOptionsURLGatesRegionBase() {
        let coords = MeetingCoordinates(
            tenantID: "tid", organizerID: "oid", threadID: "19:abc@thread.v2",
            messageID: "0")
        XCTAssertEqual(
            MeetingOptionsReader.url(
                middleTier: "https://teams.microsoft.com/api/mt/amer",
                coords: coords)?.absoluteString,
            "https://teams.microsoft.com/api/mt/amer/beta/meetings/v1/options/tid/oid/19:abc@thread.v2/0")
        XCTAssertNil(MeetingOptionsReader.url(
            middleTier: "https://evil.example/api/mt/amer", coords: coords))
        XCTAssertNil(MeetingOptionsReader.url(
            middleTier: "http://teams.microsoft.com/api/mt/amer",
            coords: coords))
        var evilCoords = coords
        evilCoords.threadID = "19:abc/evil"
        XCTAssertNil(MeetingOptionsReader.url(
            middleTier: "https://teams.microsoft.com/api/mt/amer",
            coords: evilCoords))
    }
}
