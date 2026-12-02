// ReviewMsgP2bTests.swift — lane msg-p2b regression tests.
//
// message.md Part 2 §2 High rows 5-8: device-code sessions, read-state
// owner binding, URL builders, log redaction. Stub transports + synthetic
// fixtures only; zero network.
import XCTest

@testable import OstMacCore

private struct P2bFetcher: TokenRefreshFetcher, @unchecked Sendable {
    var handler: @Sendable (URL, Data) -> TokenHTTPResponse
    func post(
        url: URL, headers _: [String: String], body: Data
    ) async throws -> TokenHTTPResponse {
        handler(url, body)
    }
}

private struct P2bBoom: Error {}

@MainActor
final class ReviewMsgP2bTests: XCTestCase {
    private let nowBox = LockedBox<UInt64>(1_700_000_000)
    private nonisolated static func json(
        _ s: String, status: Int = 200
    ) -> TokenHTTPResponse {
        TokenHTTPResponse(status: status, data: Data(s.utf8))
    }

    private nonisolated static func startBody(
        deviceCode: String = "dc-code-1",
        extra: String = "",
        omit: Set<String> = []
    ) -> String {
        var parts = [
            "\"device_code\": \"\(deviceCode)\"",
            "\"user_code\": \"ABCD-1234\"",
            "\"verification_uri\": \"https://microsoft.com/devicelogin\"",
            "\"message\": \"open the page\"",
            "\"expires_in\": 900",
            "\"interval\": 5",
        ]
        parts = parts.filter { part in
            !omit.contains(where: { part.contains("\"" + $0 + "\"") })
        }
        if !extra.isEmpty { parts.append(extra) }
        return "{" + parts.joined(separator: ", ") + "}"
    }

    private func start(
        profile: String, store: any TokenStore,
        fetcher: any TokenRefreshFetcher
    ) async throws -> DeviceStart {
        let box = nowBox
        return try await DeviceAuth.deviceStart(
            profile: profile, store: store, fetcher: fetcher,
            now: { [box] in box.value })
    }

    private func poll(
        session: String, store: any TokenStore,
        fetcher: any TokenRefreshFetcher
    ) async throws -> DevicePoll {
        let box = nowBox
        return try await DeviceAuth.devicePoll(
            session: session, store: store, fetcher: fetcher,
            now: { [box] in box.value })
    }

    private func failedMessage(_ error: Error) -> String {
        if case CoreCallError.failed(let m) = error { return m }
        return "WRONG-TYPE: \(error)"
    }

    private func waitFor(
        _ cond: @escaping () -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        if await TestWait.until(cond) { return }
        XCTFail("timed out waiting for condition", file: file, line: line)
    }

    private func privacyDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test-msg-p2b-\(UUID().uuidString)") ?? .standard
    }

    private func msg(_ id: String, cid: String? = nil) -> ChatMessage {
        ChatMessage(
            id: id, sender: "Emma Clark", timestamp: "",
            content: "hi", clientMessageID: cid)
    }

    private var open: ReadViewGate {
        ReadViewGate(isOpen: true, windowActive: true, atLatest: true, loaded: true)
    }

    // MARK: - Row 5: device-code sessions

    func testExpiryBoundaryIsInclusive() async throws {
        let store = MemoryTokenStore()
        let fetcher = P2bFetcher { _, _ in
            Self.json(Self.startBody(
                extra: "\"expires_in\": 10", omit: ["expires_in"]))
        }
        let d = try await start(profile: "p2b-exp", store: store, fetcher: fetcher)
        nowBox.value += 10
        do {
            _ = try await poll(session: d.session, store: store, fetcher: fetcher)
            XCTFail("elapsed == expiresIn must be expired")
        } catch {
            XCTAssertTrue(
                failedMessage(error).hasPrefix("device_expired:"), "\(error)")
        }
        DeviceAuth.Sessions.drop(profile: "p2b-exp")
    }

    func testBackwardClockIsExpired() {
        let p = DeviceAuth.Pending(
            deviceCode: "dc", tokenURL: "https://x.example",
            clientID: "c", createdAt: 100, expiresIn: 50,
            interval: 5, profile: "p2b")
        XCTAssertTrue(DeviceAuth.Sessions.expired(p, now: 99))
        XCTAssertTrue(DeviceAuth.Sessions.expired(p, now: 150))
        XCTAssertFalse(DeviceAuth.Sessions.expired(p, now: 149))
    }

    func testStoredLifetimeIsClamped() async throws {
        let store = MemoryTokenStore()
        let fetcher = P2bFetcher { _, _ in
            Self.json(Self.startBody(
                extra: "\"expires_in\": 9999999999", omit: ["expires_in"]))
        }
        let d = try await start(
            profile: "p2b-huge", store: store, fetcher: fetcher)
        XCTAssertEqual(d.expires_in, 3600)
        nowBox.value += 3601
        do {
            _ = try await poll(session: d.session, store: store, fetcher: fetcher)
            XCTFail("clamped session must lapse")
        } catch {
            XCTAssertTrue(
                failedMessage(error).hasPrefix("device_expired:"), "\(error)")
        }
        DeviceAuth.Sessions.drop(profile: "p2b-huge")
    }

    func testEmptyRequiredStringsRejected() async throws {
        let store = MemoryTokenStore()
        let bodies = [
            "{\"device_code\": \"\", \"user_code\": \"ABCD-1234\", " +
                "\"verification_uri\": \"https://microsoft.com/devicelogin\"}",
            "{\"device_code\": \"dc-code-1\", \"user_code\": \"  \", " +
                "\"verification_uri\": \"https://microsoft.com/devicelogin\"}",
            "{\"device_code\": \"dc-code-1\", \"user_code\": \"ABCD-1234\", " +
                "\"verification_uri\": \"\"}",
        ]
        let keys = ["device_code", "user_code", "verification_uri"]
        for (i, body) in bodies.enumerated() {
            let profile = "p2b-blank-\(i)"
            let fetcher = P2bFetcher { _, _ in Self.json(body) }
            do {
                _ = try await start(profile: profile, store: store, fetcher: fetcher)
                XCTFail("\(keys[i]) must not accept an empty value")
            } catch {
                XCTAssertEqual(
                    failedMessage(error),
                    "device_start: devicecode missing \(keys[i])")
            }
            DeviceAuth.Sessions.drop(profile: profile)
        }
    }

    func testWhitespaceTokenIsNotSuccess() async throws {
        let store = MemoryTokenStore()
        let startFetcher = P2bFetcher { _, _ in
            Self.json(Self.startBody())
        }
        let d = try await start(
            profile: "p2b-wstok", store: store, fetcher: startFetcher)
        let badFetcher = P2bFetcher { _, _ in
            Self.json("{\"access_token\": \"   \"}")
        }
        do {
            _ = try await poll(
                session: d.session, store: store, fetcher: badFetcher)
            XCTFail("whitespace token must not complete")
        } catch {
            XCTAssertTrue(
                failedMessage(error).hasPrefix("device_poll:"), "\(error)")
        }
        XCTAssertFalse(store.load(profile: "p2b-wstok").hasAnything)
        DeviceAuth.Sessions.drop(profile: "p2b-wstok")
    }

    func testCancellationIsNotPending() async throws {
        struct CancelFetcher: TokenRefreshFetcher {
            func post(
                url _: URL, headers _: [String: String], body _: Data
            ) async throws -> TokenHTTPResponse {
                throw CancellationError()
            }
        }
        let store = MemoryTokenStore()
        let startFetcher = P2bFetcher { _, _ in
            Self.json(Self.startBody())
        }
        let d = try await start(
            profile: "p2b-cancel", store: store, fetcher: startFetcher)
        do {
            _ = try await poll(
                session: d.session, store: store, fetcher: CancelFetcher())
            XCTFail("cancellation must propagate, not become pending")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        DeviceAuth.Sessions.drop(profile: "p2b-cancel")
    }

    func testClaimSplitRemovedVsInflight() async throws {
        let store = MemoryTokenStore()
        let fetcher = P2bFetcher { _, _ in
            Self.json(Self.startBody())
        }
        // In-flight: a second beginPoll fails while the session lives.
        let d1 = try await start(
            profile: "p2b-claim1", store: store, fetcher: fetcher)
        XCTAssertNotNil(DeviceAuth.Sessions.beginPoll(d1.session))
        XCTAssertNil(DeviceAuth.Sessions.beginPoll(d1.session))
        XCTAssertNotNil(DeviceAuth.Sessions.get(d1.session))
        // Removed: beginPoll fails AND the session is gone.
        let d2 = try await start(
            profile: "p2b-claim2", store: store, fetcher: fetcher)
        DeviceAuth.Sessions.remove(d2.session)
        XCTAssertNil(DeviceAuth.Sessions.beginPoll(d2.session))
        XCTAssertNil(DeviceAuth.Sessions.get(d2.session))
        DeviceAuth.Sessions.drop(profile: "p2b-claim1")
        DeviceAuth.Sessions.drop(profile: "p2b-claim2")
    }

    func testUnknownTerminalCodeIsUnknown() async throws {
        let store = MemoryTokenStore()
        let fetcher = P2bFetcher { url, _ in
            if url.absoluteString == AuthEndpoints.deviceCodeURL {
                return Self.json(Self.startBody())
            }
            return Self.json("{\"error\": \"brand_new_code\"}", status: 400)
        }
        let d = try await start(
            profile: "p2b-cat", store: store, fetcher: fetcher)
        do {
            _ = try await poll(session: d.session, store: store, fetcher: fetcher)
            XCTFail("expected terminal failure")
        } catch {
            XCTAssertEqual(failedMessage(error), "device_poll: unknown")
        }
        DeviceAuth.Sessions.drop(profile: "p2b-cat")
    }

    // MARK: - Row 6: receipt owner binding + serialization

    func testReceiptParallelSendsSerialize() async throws {
        let entered = LockedBox(false)
        let gate = DispatchSemaphore(value: 0)
        let box = LockedBox([String]())
        let r = ReceiptStore(
            sender: { _, mid in
                entered.value = true
                gate.wait()
                box.mutate { $0.append(mid) }
            },
            fetcher: { _ in [] })
        r.sendReadPosition(chatID: "t", latestID: "10")
        await waitFor { entered.value }
        // An older tail while 10 is airborne must not fire.
        r.sendReadPosition(chatID: "t", latestID: "9")
        gate.signal()
        gate.signal()
        await waitFor { box.value.count == 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(box.value, ["10"])
        XCTAssertEqual(r.sent["t"], "10")
    }

    func testReceiptRefreshIgnoresStaleCompletion() async throws {
        let entered = LockedBox(false)
        let gate = DispatchSemaphore(value: 0)
        let r = ReceiptStore(
            sender: { _, _ in },
            fetcher: { _ in
                entered.value = true
                gate.wait()
                return [ReadReceipt(user: "u", message_id: "7")]
            })
        r.refresh(threadID: "t")
        await waitFor { entered.value }
        r.clear()
        gate.signal()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(r.map["t"] == nil)
        XCTAssertNil(r.lastError)
    }

    // MARK: - Row 7: URL builders

    func testDotSegmentsRejected() {
        XCTAssertNil(CredentialedOrigin.pathSegment("."))
        XCTAssertNil(CredentialedOrigin.pathSegment(".."))
        XCTAssertNil(CredentialedOrigin.pathSegment("  ..  "))
        XCTAssertEqual(
            CredentialedOrigin.pathSegment("19:abc@thread.v2"),
            "19:abc@thread.v2")
    }

    func testQueryFragmentBaseRejected() {
        let svc = CredentialedService.chatService
        XCTAssertNil(CoreReads.serviceURL(
            base: "https://amer.ng.msg.teams.microsoft.com?x=1",
            service: svc, path: ["v1"]))
        XCTAssertNil(CoreReads.serviceURL(
            base: "https://amer.ng.msg.teams.microsoft.com#frag",
            service: svc, path: ["v1"]))
        XCTAssertNotNil(CoreReads.serviceURL(
            base: "https://amer.ng.msg.teams.microsoft.com/",
            service: svc, path: ["v1"]))
    }

    func testPropertyNameIsEncoded() {
        let url = ReadSync.validatedPropertyURL(
            base: "https://amer.ng.msg.teams.microsoft.com",
            chatID: "19:abc@thread.v2", name: "a b&c")
        XCTAssertEqual(
            url?.absoluteString,
            "https://amer.ng.msg.teams.microsoft.com" +
            "/v1/users/ME/conversations/19:abc@thread.v2" +
            "/properties?name=a%20b%26c")
        XCTAssertNil(ReadSync.validatedPropertyURL(
            base: "https://amer.ng.msg.teams.microsoft.com?x=1",
            chatID: "19:abc@thread.v2", name: "consumptionhorizon"))
    }

    func testCheckedTimeArithmetic() {
        // Underflow saturates instead of trapping (pre-fix this trapped).
        XCTAssertTrue(ReadSync.bookmarkValue(
            arrivalMs: Int64.min, nowMs: 1, clientMessageID: nil
        ).hasPrefix("0;"))
        XCTAssertTrue(ReadSync.bookmarkValue(
            arrivalMs: 100, nowMs: 1, clientMessageID: nil
        ).hasPrefix("99;"))
    }

    // MARK: - Row 8: logging redaction

    func testAuthorityIsStrippedToHostname() {
        XCTAssertEqual(
            Log.pathTemplate(
                "https://user:sekrit@amer.ng.msg.teams.microsoft.com" +
                "/v1/users/ME/conversations/19:abc@thread.v2/messages"),
            "amer.ng.msg.teams.microsoft.com/v1/users/ME/conversations" +
            "/{id}/messages")
        XCTAssertEqual(
            Log.pathTemplate(
                "https://amer.ng.msg.teams.microsoft.com:443/v1/me/chats"),
            "amer.ng.msg.teams.microsoft.com/v1/me/chats")
        // Unknown authorities stay hidden, never echoed with userinfo.
        XCTAssertEqual(
            Log.pathTemplate("https://user:pw@evil.example/x"),
            "{host}/{id}")
    }

    func testKlipyErrorsAreFixedCategories() async throws {
        do {
            _ = try await KlipyClient.search(
                query: "x", apiKey: "K") { _ in throw P2bBoom() }
            XCTFail("expected network error")
        } catch KlipyError.network(let m) {
            XCTAssertEqual(m, "request failed")
        } catch {
            XCTFail("wrong error: \(error)")
        }
        do {
            _ = try await KlipyClient.search(
                query: "x", apiKey: "K") { url in
                let resp = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil,
                    headerFields: nil)!
                return (Data("not json".utf8), resp)
            }
            XCTFail("expected decode error")
        } catch KlipyError.badResponse(let m) {
            XCTAssertEqual(m, "decode failed")
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testHealthProbeDetailsScrubbed() async throws {
        let canary = "CANARYH7x1"
        let store = HealthStore(
            statusFetcher: {
                StealIdsTests.status(
                    aad: (true, false), graph: (true, false),
                    ic3: (true, false), recorder: (true, false),
                    skype: (true, false), refresh: true)
            },
            meFetcher: { StealIdsTests.me() },
            teamsFetcher: { TeamsResponse(ok: true, teams: []) },
            chatsFetcher: { _ in
                throw CoreCallError.failed(
                    "chatsvc: boom https://evil.example/t?tok=\(canary) denied")
            },
            timeoutSeconds: 30)
        await store.run()
        let detail = store.report?.probes.first {
            $0.name == "chatsvc_list"
        }?.detail ?? "(missing)"
        XCTAssertFalse(detail.contains("https://"), detail)
        XCTAssertFalse(detail.contains(canary), detail)
        XCTAssertFalse(detail.contains("evil.example"), detail)
    }

    func testFriendlyErrorScrubsUnknown() {
        let raw = "denied for https://x.example/y?tok=SECRET user@evil.example"
        let out = FriendlyError.message(raw)
        XCTAssertFalse(out.contains("https://"), out)
        XCTAssertFalse(out.contains("evil.example"), out)
        // Pinned: plain strings still pass through.
        XCTAssertEqual(
            FriendlyError.message("HTTP 404 for x: nope"),
            "HTTP 404 for x: nope")
    }
}
