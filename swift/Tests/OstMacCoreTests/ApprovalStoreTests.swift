// ApprovalStoreTests.swift — approvals lane: item/response decode,
// flow status, demo seed, approve/reject/cancel, consent failure.
import XCTest

@testable import OstMacCore

@MainActor
final class ApprovalStoreTests: XCTestCase {
    // MARK: - fixtures (Graph beta shapes)

    nonisolated static func itemJSON() -> String {
        """
        {"id":"a1","displayName":"Travel request",
        "description":"Two nights in Chicago.",
        "approvalType":"basic","state":"pending","allowCancel":true,
        "createdDateTime":"2026-11-10T14:00:00Z",
        "owner":{"user":{"id":"u-you","displayName":"You"}},
        "approvers":[{"user":{"id":"u-oliver","displayName":"Oliver Grant"}},
        {"user":{"id":"u-ava","displayName":"Ava Lindqvist"}}],
        "responsePrompts":["Approve","Reject"]}
        """
    }

    nonisolated static func responsesJSON() -> String {
        """
        {"value":[
        {"id":"r1","response":"Approve","comments":"Looks good.",
        "createdDateTime":"2026-11-10T15:20:00Z",
        "responder":{"user":{"id":"u-oliver","displayName":"Oliver Grant"}}}]}
        """
    }

    static func model(
        list: String? = nil, responses: String? = nil, localEdits: Bool = false,
        itemFetcher: ApprovalStore.ItemFetcher? = nil,
        respondSender: ApprovalStore.RespondSender? = nil
    ) -> ApprovalStore {
        ApprovalStore(
            listFetcher: { Data((list ?? "{\"value\":[" + itemJSON() + "]}").utf8) },
            responsesFetcher: { _ in Data((responses ?? "{\"value\":[]}").utf8) },
            itemFetcher: itemFetcher,
            respondSender: respondSender ?? { _, _, _ in Data() },
            cancelSender: { _ in Data() },
            localEdits: localEdits)
    }

    // MARK: - decode

    func testDecodeItem() throws {
        let item = try ApprovalGraph.decoder().decode(
            ApprovalItem.self, from: Data(Self.itemJSON().utf8))
        XCTAssertEqual(item.id, "a1")
        XCTAssertEqual(item.displayName, "Travel request")
        XCTAssertEqual(item.workflowType, .basic)
        XCTAssertEqual(item.state, .pending)
        XCTAssertTrue(item.allowCancel)
        XCTAssertTrue(item.canCancel)
        XCTAssertFalse(item.isDecided)
        XCTAssertEqual(item.owner?.displayName, "You")
        XCTAssertEqual(item.approvers.map(\.displayName), ["Oliver Grant", "Ava Lindqvist"])
        XCTAssertEqual(item.responsePrompts, ["Approve", "Reject"])
        XCTAssertNotNil(item.createdDateTime)
    }

    func testDecodeUnknownStateIsForwardCompatible() throws {
        let raw = Self.itemJSON().replacingOccurrences(of: "\"pending\"", with: "\"someday\"")
        let item = try ApprovalGraph.decoder().decode(
            ApprovalItem.self, from: Data(raw.utf8))
        XCTAssertEqual(item.state, .unknown)
        XCTAssertFalse(item.isDecided)
    }

    func testDecodeResponses() throws {
        let box = try ApprovalGraph.decoder().decode(
            ApprovalStore.ResponsesBox.self, from: Data(Self.responsesJSON().utf8))
        XCTAssertEqual(box.value.count, 1)
        XCTAssertEqual(box.value[0].response, "Approve")
        XCTAssertEqual(box.value[0].responder?.displayName, "Oliver Grant")
        XCTAssertTrue(box.value[0].isApproval())
    }

    func testRejectIsNotApproval() {
        let r = ApprovalItemResponse(response: "Reject")
        XCTAssertFalse(r.isApproval())
        XCTAssertTrue(ApprovalItemResponse(response: "approve").isApproval())
    }

    // MARK: - flow status

    func testFlowStatusWaitingOnOneOfTwo() throws {
        let item = try ApprovalGraph.decoder().decode(
            ApprovalItem.self, from: Data(Self.itemJSON().utf8))
        let responses = try ApprovalGraph.decoder().decode(
            ApprovalStore.ResponsesBox.self, from: Data(Self.responsesJSON().utf8)).value
        let status = ApprovalFlowStatus.compute(item: item, responses: responses)
        XCTAssertEqual(status.headline, "Waiting on 1 of 2")
        XCTAssertEqual(status.rows.count, 2)
        XCTAssertEqual(status.rows[0].response, "Approve")
        XCTAssertTrue(status.rows[0].isPositive)
        XCTAssertNil(status.rows[1].response)
        XCTAssertEqual(status.waitingOn.map(\.displayName), ["Ava Lindqvist"])
    }

    func testFlowStatusCompletedAndCanceled() throws {
        var item = try ApprovalGraph.decoder().decode(
            ApprovalItem.self, from: Data(Self.itemJSON().utf8))
        item.state = .completed
        item.result = "Approved"
        XCTAssertEqual(ApprovalFlowStatus.compute(item: item, responses: []).headline, "Approved")
        item.state = .canceled
        XCTAssertEqual(ApprovalFlowStatus.compute(item: item, responses: []).headline, "Canceled")
    }

    func testFlowStatusEmptyApprovers() throws {
        var item = try ApprovalGraph.decoder().decode(
            ApprovalItem.self, from: Data(Self.itemJSON().utf8))
        item.approvers = []
        let status = ApprovalFlowStatus.compute(item: item, responses: [])
        XCTAssertEqual(status.headline, "No approvers assigned")
        XCTAssertTrue(status.waitingOn.isEmpty)
    }

    // MARK: - store

    func testLoadSeedsSelection() async {
        let store = Self.model()
        await store.load()
        if case .loaded = store.state {} else { return XCTFail("state \(store.state)") }
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.selectedID, "a1")
        XCTAssertEqual(store.selected?.displayName, "Travel request")
    }

    func testLoadEmpty() async {
        let store = Self.model(list: "{\"value\":[]}")
        await store.load()
        if case .empty = store.state {} else { return XCTFail("state \(store.state)") }
        XCTAssertTrue(store.items.isEmpty)
    }

    func testLoadErrorSurfacesConsentMessage() async {
        let store = ApprovalStore(
            listFetcher: { throw CoreCallError.failed("approvals: the sign-in lacks ApprovalSolution.ReadWrite") })
        await store.load()
        if case .error(let m) = store.state {
            XCTAssertTrue(m.contains("ApprovalSolution.ReadWrite"), m)
        } else {
            XCTFail("state \(store.state)")
        }
    }

    func testDemoSeedHasFourRequests() async throws {
        let store = ApprovalStore.demo()
        await store.load()
        XCTAssertEqual(store.items.count, 4)
        XCTAssertEqual(store.selected?.id, "demo-appr-1")
        // Responses load behind the list; wait for the fixture to land.
        for _ in 0 ..< 50 {
            if store.responsesByItem["demo-appr-1"] != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let status = store.flowStatus(for: "demo-appr-1")
        XCTAssertEqual(status?.headline, "Waiting on 1 of 2")
        let done = store.flowStatus(for: "demo-appr-3")
        XCTAssertEqual(done?.headline, "Approved")
    }

    func testApproveCompletesBasic() async throws {
        let store = Self.model(localEdits: true)
        await store.load()
        store.respond(id: "a1", response: "Approve", comments: "OK")
        // The send runs on a Task; poll briefly for the applied decision.
        for _ in 0 ..< 50 {
            if store.selected?.isDecided == true { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.selected?.state, .completed)
        XCTAssertEqual(store.selected?.result, "Approved")
        XCTAssertEqual(store.flowStatus(for: "a1")?.headline, "Approved")
    }

    func testCancelMarksCanceled() async throws {
        let store = Self.model(localEdits: true)
        await store.load()
        XCTAssertTrue(store.selected?.canCancel == true)
        store.cancel(id: "a1")
        for _ in 0 ..< 50 {
            if store.selected?.state == .canceled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.selected?.state, .canceled)
        XCTAssertFalse(store.selected?.canCancel == true)
    }

    // MARK: - msg-s9a regressions

    func testDecodeSingleItemWithoutValueEnvelope() throws {
        // A bare item (no `value` key) is one item, never an empty list.
        let items = try ApprovalStore.decodeList(Data(Self.itemJSON().utf8))
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.id, "a1")
    }

    func testDecodeMalformedResponsesThrows() {
        // Malformed payloads propagate; they must not become silent [].
        XCTAssertThrowsError(try ApprovalStore.decodeResponses(Data("{\"bogus\":1}".utf8)))
        XCTAssertThrowsError(try ApprovalStore.decodeResponses(Data("{\"value\":{}}".utf8)))
        XCTAssertThrowsError(try ApprovalStore.decodeResponses(Data("not json".utf8)))
    }

    func testDecodeFractionalTimestamps() throws {
        // Graph returns fractional and plain ISO8601 side by side.
        for stamp in ["2026-11-10T14:00:00.123Z", "2026-11-10T14:00:00Z"] {
            let raw = Self.itemJSON().replacingOccurrences(of: "2026-11-10T14:00:00Z", with: stamp)
            let item = try ApprovalGraph.decoder().decode(ApprovalItem.self, from: Data(raw.utf8))
            XCTAssertNotNil(item.createdDateTime, stamp)
        }
    }

    func testLatestResponseWinsByTimestampNotPosition() throws {
        // Same responder twice, newer first: the newer decision stands.
        let raw = """
        {"value":[
        {"id":"r2","response":"Approve","createdDateTime":"2026-11-10T16:00:00Z",
        "responder":{"user":{"id":"u-oliver","displayName":"Oliver Grant"}}},
        {"id":"r1","response":"Reject","createdDateTime":"2026-11-10T14:00:00Z",
        "responder":{"user":{"id":"u-oliver","displayName":"Oliver Grant"}}}]}
        """
        let item = try ApprovalGraph.decoder().decode(
            ApprovalItem.self, from: Data(Self.itemJSON().utf8))
        let responses = try ApprovalStore.decodeResponses(Data(raw.utf8))
        let status = ApprovalFlowStatus.compute(item: item, responses: responses)
        XCTAssertEqual(status.rows[0].response, "Approve")
        XCTAssertTrue(status.rows[0].isPositive)
    }

    func testUnknownStateAcceptsNoDecision() async throws {
        let raw = Self.itemJSON().replacingOccurrences(of: "\"pending\"", with: "\"someday\"")
        let store = Self.model(list: "{\"value\":[" + raw + "]}", localEdits: true)
        await store.load()
        XCTAssertEqual(store.items.first?.state, .unknown)
        store.respond(id: "a1", response: "Approve")
        // The guard rejects synchronously: no send is ever armed.
        XCTAssertFalse(store.acting)
        // Pin the fetch landing, then prove no decision was appended.
        for _ in 0 ..< 50 {
            if store.responsesByItem["a1"] != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.responsesByItem["a1"], [])
        XCTAssertEqual(store.items.first?.state, .unknown)
    }

    func testDemoRespondMatchesWaitingApproverByID() async throws {
        let store = Self.model(localEdits: true)
        await store.load()
        store.respond(id: "a1", response: "Approve", comments: "OK")
        for _ in 0 ..< 50 {
            if store.selected?.isDecided == true { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Attributed to the waiting approver's stable id, never "You"
        // (basic completes on the first decision; the id is what flows).
        XCTAssertEqual(store.responsesByItem["a1"]?.last?.responder?.id, "u-oliver")
        XCTAssertNotEqual(store.responsesByItem["a1"]?.last?.responder?.displayName, "You")
        XCTAssertEqual(store.selected?.result, "Approved")
    }

    func testResponseFailureKeyedByItem() async throws {
        struct Boom: Error {}
        let store = ApprovalStore(
            listFetcher: { Data("{\"value\":[]}".utf8) },
            responsesFetcher: { _ in throw Boom() },
            localEdits: true)
        store.show(id: "a1")
        for _ in 0 ..< 50 {
            if store.responseErrors["a1"] != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(store.responseErrors["a1"])
        XCTAssertNil(store.responsesByItem["a1"])
        XCTAssertTrue(store.actionErrors.isEmpty)
    }

    func testResponseAbsentVsEmptySplit() async throws {
        let store = Self.model(responses: "{\"value\":[]}")
        XCTAssertNil(store.responsesByItem["a1"])
        await store.load()
        for _ in 0 ..< 50 {
            if store.responsesByItem["a1"] != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.responsesByItem["a1"], [])
        XCTAssertNil(store.responseErrors["a1"])
    }

    func testLiveRespondReloadsAuthoritativeItem() async throws {
        let doneItem = Self.itemJSON()
            .replacingOccurrences(of: "\"pending\"", with: "\"completed\"")
            .replacingOccurrences(of: "\"allowCancel\":true", with: "\"allowCancel\":false")
        let store = Self.model(responses: Self.responsesJSON(), itemFetcher: { _ in Data(doneItem.utf8) })
        await store.load()
        XCTAssertEqual(store.items.first?.state, .pending)
        store.respond(id: "a1", response: "Approve")
        for _ in 0 ..< 50 {
            if store.items.first?.state == .completed { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Authoritative server state, not a fabricated responder.
        XCTAssertEqual(store.items.first?.state, .completed)
        for _ in 0 ..< 50 {
            if store.responsesByItem["a1"]?.isEmpty == false { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(store.responsesByItem["a1"]?.allSatisfy { $0.responder?.id != nil } == true)
    }

    // MARK: graph transport

    private struct StubHTTP: ApprovalHTTP {
        let handler: @Sendable (String, URL) -> ApprovalHTTPResponse
        func send(_ method: String, url: URL, headers: [String: String], body: Data?) throws -> ApprovalHTTPResponse {
            handler(method, url)
        }
    }

    private func graph(status: Int, body: String) -> ApprovalGraph {
        // swiftlint:disable:next force_unwrapping
        let data = Data(body.utf8)
        return ApprovalGraph(http: StubHTTP(handler: { _, _ in ApprovalHTTPResponse(status: status, data: data) })) {
            "token"
        }
    }

    private func failureMessage(_ error: Error) -> String? {
        if case CoreCallError.failed(let m) = error { return m }
        return nil
    }

    func testAuthFailureSplitsExpiredConsentRole() {
        // Expired token: 401 + InvalidAuthenticationToken.
        let expired = graph(status: 401, body:
            "{\"error\":{\"code\":\"InvalidAuthenticationToken\",\"message\":\"Access token has expired.\"}}")
        XCTAssertThrowsError(try expired.execute(.list)) {
            XCTAssertTrue(self.failureMessage($0)?.contains("expired") == true, "\($0)")
        }
        // Missing scope on a 401 stays the consent story (trial probe).
        let consent = graph(status: 401, body:
            "{\"error\":{\"code\":\"AuthenticationFailed\",\"message\":\"required scope(s) or role(s) not present\"}}")
        XCTAssertThrowsError(try consent.execute(.list)) {
            XCTAssertTrue(self.failureMessage($0)?.contains("admin consent") == true, "\($0)")
        }
        // Missing role on a 403 is distinct from missing consent.
        let role = graph(status: 403, body:
            "{\"error\":{\"code\":\"Authorization_RequestDenied\",\"message\":\"Insufficient privileges.\"}}")
        XCTAssertThrowsError(try role.execute(.list)) {
            XCTAssertTrue(self.failureMessage($0)?.contains("lacks permission") == true, "\($0)")
        }
        // Other 403s stay the consent story.
        let other = graph(status: 403, body: "{\"error\":{\"code\":\"Unknown\",\"message\":\"Denied.\"}}")
        XCTAssertThrowsError(try other.execute(.list)) {
            XCTAssertTrue(self.failureMessage($0)?.contains("admin consent") == true, "\($0)")
        }
    }

    func testListFollowsValidatedNextLinks() throws {
        let page1 = "{\"value\":[" + Self.itemJSON() + "],\"@odata.nextLink\":\"https://graph.microsoft.com/beta/x?$skiptoken=1\"}"
        let page2 = "{\"value\":[" + Self.itemJSON().replacingOccurrences(of: "\"a1\"", with: "\"a2\"") + "]}"
        var calls = 0
        let stub = StubHTTP(handler: { _, _ in
            calls += 1
            // swiftlint:disable:next force_unwrapping
            return ApprovalHTTPResponse(status: 200, data: Data((calls == 1 ? page1 : page2).utf8))
        })
        let graph = ApprovalGraph(http: stub) { "token" }
        let data = try graph.execute(.list)
        let items = try ApprovalStore.decodeList(data)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(items.map(\.id), ["a1", "a2"])
    }

    func testListRefusesUnsafeNextLink() {
        let page1 = "{\"value\":[" + Self.itemJSON() + "],\"@odata.nextLink\":\"https://evil.example/x\"}"
        let stub = StubHTTP(handler: { _, _ in
            // swiftlint:disable:next force_unwrapping
            ApprovalHTTPResponse(status: 200, data: Data(page1.utf8))
        })
        let graph = ApprovalGraph(http: stub) { "token" }
        XCTAssertThrowsError(try graph.execute(.list)) {
            XCTAssertTrue(self.failureMessage($0)?.contains("refusing unsafe result page") == true, "\($0)")
        }
    }

    func testDecidedItemLocksActions() async {
        let store = Self.model(localEdits: true)
        await store.load()
        store.cancel(id: "a1")
        for _ in 0 ..< 50 {
            if store.items.first?.isDecided == true { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        // Approve-after-cancel is a no-op (guarded in the store).
        store.respond(id: "a1", response: "Approve")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.items.first?.state, .canceled)
        XCTAssertNil(store.items.first?.result)
    }
}
