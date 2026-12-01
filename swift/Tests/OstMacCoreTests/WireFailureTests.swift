// WireFailureTests.swift — review-abi1 B3 regression tests (synthetic data only).
// Wire failures must decode as throws, never as success payloads.
import Foundation
import XCTest

@testable import OstMacCore

/// All-optional payload: bare `{ok:false}` used to decode as success.
private struct LoosePayload: Decodable {
    let whatever: String?
}

final class WireFailureTests: XCTestCase {
    // MARK: - decodeOrThrow

    func testBareOkFalseThrowsForAllOptionalPayload() {
        let data = Data(#"{"ok":false}"#.utf8)
        XCTAssertThrowsError(try decodeOrThrow(TeamsAppSites.self, from: data)) { error in
            guard case CoreCallError.failed(let message) = error else {
                return XCTFail("wrong error: \(error)")
            }
            XCTAssertEqual(message, "core reported failure")
        }
    }

    func testTypedFailureKeepsDetail() {
        let data = Data(#"{"ok":false,"error":"auth","detail":"nope"}"#.utf8)
        XCTAssertThrowsError(try decodeOrThrow(SignOutResponse.self, from: data)) { error in
            guard case CoreCallError.failed(let message) = error else {
                return XCTFail("wrong error: \(error)")
            }
            XCTAssertEqual(message, "auth: nope")
        }
    }

    func testMissingOkThrowsInsteadOfSuccessDecode() {
        // No `ok` at all: must throw, not decode an all-optional payload.
        let data = Data(#"{}"#.utf8)
        XCTAssertThrowsError(try decodeOrThrow(TeamsAppSites.self, from: data)) { error in
            guard case CoreCallError.failed(let message) = error else {
                return XCTFail("wrong error: \(error)")
            }
            XCTAssertTrue(message.contains("no Boolean 'ok'"), "unexpected: \(message)")
        }
    }

    func testWrongTypeOkThrows() {
        for raw in [#"{"ok":"false"}"#, #"{"ok":0}"#, #"{"ok":null}"#] {
            let data = Data(raw.utf8)
            XCTAssertThrowsError(
                try decodeOrThrow(TeamsAppSites.self, from: data),
                "wrong-type ok must throw: \(raw)"
            )
        }
    }

    func testSignOutFalseThrowsAtDecode() {
        // Auth.signOut discards the response value, so `{ok:false}` must
        // throw here rather than decode as an ignored success.
        let data = Data(#"{"ok":false}"#.utf8)
        XCTAssertThrowsError(try decodeOrThrow(SignOutResponse.self, from: data))
    }

    func testSuccessStillDecodes() {
        let sites = try? decodeOrThrow(
            TeamsAppSites.self, from: Data(#"{"ok":true,"root":"r"}"#.utf8))
        XCTAssertEqual(sites?.root, "r")
        let signOut = try? decodeOrThrow(
            SignOutResponse.self, from: Data(#"{"ok":true}"#.utf8))
        XCTAssertEqual(signOut?.ok, true)
    }

    func testPartialPerPersonResultsAreNotFailures() {
        // Explicit exception: per-person failures ride in `results`, not throws.
        let raw = #"{"ok":true,"chat_id":"c","results":[{"user":"u","ok":false,"error":"denied"}]}"#
        let resp = try? decodeOrThrow(
            ChatMembersAddResponse.self, from: Data(raw.utf8))
        XCTAssertEqual(resp?.results?.count, 1)
        XCTAssertEqual(resp?.results?.first?.user, "u")
    }

    // MARK: - CopilotCore.decode

    func testCopilotBareOkFalseFallsBackToServer() {
        let data = Data(#"{"ok":false}"#.utf8)
        XCTAssertThrowsError(try CoreCopilotTransport.decode(data) as SignOutResponse) { error in
            guard let failure = error as? CopilotFailure else {
                return XCTFail("wrong error: \(error)")
            }
            XCTAssertEqual(failure.kind, .server)
        }
    }

    func testCopilotTypedFailureKeepsKind() {
        let data = Data(#"{"ok":false,"error":"auth"}"#.utf8)
        XCTAssertThrowsError(try CoreCopilotTransport.decode(data) as SignOutResponse) { error in
            guard let failure = error as? CopilotFailure else {
                return XCTFail("wrong error: \(error)")
            }
            XCTAssertEqual(failure.kind, .auth)
        }
    }

    func testCopilotMissingOkThrows() {
        let data = Data(#"{}"#.utf8)
        XCTAssertThrowsError(try CoreCopilotTransport.decode(data) as LoosePayload) { error in
            guard let failure = error as? CopilotFailure else {
                return XCTFail("wrong error: \(error)")
            }
            XCTAssertEqual(failure.kind, .server)
            XCTAssertTrue(failure.message.contains("no Boolean 'ok'"), "unexpected: \(failure.message)")
        }
    }

    func testCopilotWrongTypeOkThrows() {
        let data = Data(#"{"ok":"false","whatever":"x"}"#.utf8)
        XCTAssertThrowsError(try CoreCopilotTransport.decode(data) as LoosePayload)
    }

    func testCopilotSuccessStillDecodes() {
        let out: SignOutResponse? = try? CoreCopilotTransport.decode(Data(#"{"ok":true}"#.utf8))
        XCTAssertEqual(out?.ok, true)
    }

    func testNullPointerThrows() {
        XCTAssertThrowsError(try CoreCopilotTransport.decode(nil) as SignOutResponse) { error in
            guard let failure = error as? CopilotFailure else {
                return XCTFail("wrong error: \(error)")
            }
            XCTAssertTrue(failure.message.contains("null"), "unexpected: \(failure.message)")
        }
    }

    // MARK: - AnyJSON

    func testAnyJSONAcceptsNonIntegerNumbers() throws {
        // Old code threw on non-integers; must decode and render exactly.
        let poll = try decodeOrThrow(
            TrouterPoll.self, from: Data(#"{"ok":true,"events":[1.5]}"#.utf8))
        XCTAssertEqual(poll.events.first?.value, "1.5")
    }

    func testAnyJSONIntegralNumberRendersUnpointed() throws {
        let poll = try decodeOrThrow(
            TrouterPoll.self, from: Data(#"{"ok":true,"events":[1]}"#.utf8))
        XCTAssertEqual(poll.events.first?.value, "1")
    }

    func testAnyJSONObjectRendersQuotedKeys() throws {
        let poll = try decodeOrThrow(
            TrouterPoll.self, from: Data(#"{"ok":true,"events":[{"kind":"msg"}]}"#.utf8))
        XCTAssertEqual(poll.events.first?.value, #"{"kind":"msg"}"#)
    }

    func testAnyJSONNestedValueRoundTrips() throws {
        let poll = try decodeOrThrow(
            TrouterPoll.self,
            from: Data(#"{"ok":true,"events":[{"a":{"b":[1,2.5,"x",null,true]}}]}"#.utf8))
        let rendered = try XCTUnwrap(poll.events.first?.value)
        let back = try JSONSerialization.jsonObject(with: Data(rendered.utf8)) as? [String: Any]
        let inner = (back?["a"] as? [String: Any])?["b"] as? [Any]
        XCTAssertEqual(inner?.count, 5)
        XCTAssertEqual(inner?[0] as? Int, 1)
        XCTAssertEqual(inner?[1] as? Double, 2.5)
    }
}
