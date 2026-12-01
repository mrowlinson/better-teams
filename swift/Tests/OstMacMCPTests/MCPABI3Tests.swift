// MCPABI3Tests.swift — review-abi3 lane: B7/B8/B9 regression tests.
//
// Black-box tests using only the pre-existing public API shapes, so each
// one fails on the unfixed code and passes after the fix.
import XCTest

import OstMacCore
import OstMacMCP

final class MCPABI3Tests: XCTestCase {
    func json(_ line: String) -> [String: Any] {
        // swiftlint:disable:next force_try force_cast
        try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
    }

    func rpcError(_ line: String) -> [String: Any] {
        // Absent error object (a success result) reads as empty, never traps.
        json(line)["error"] as? [String: Any] ?? [:]
    }

    func result(_ line: String) -> [String: Any] {
        json(line)["result"] as! [String: Any]
    }

    func toolText(_ line: String) -> String {
        let content = result(line)["content"] as! [[String: Any]]
        return content[0]["text"] as! String
    }

    func isError(_ line: String) -> Bool {
        (result(line)["isError"] as? Bool) ?? false
    }

    func code(_ line: String) -> Int {
        (rpcError(line)["code"] as? NSNumber)?.intValue ?? 0
    }

    func toolCall(_ name: String, args: [String: Any] = [:], id: Any = 1) -> String {
        var o: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": "tools/call",
                                "params": ["name": name, "arguments": args]]
        // swiftlint:disable:next force_try
        let data = try! JSONSerialization.data(withJSONObject: o)
        return String(data: data, encoding: .utf8)!
    }

    func request(method: String, id: Any = 1, params: [String: Any]? = nil) -> String {
        var o: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if let p = params { o["params"] = p }
        // swiftlint:disable:next force_try
        let data = try! JSONSerialization.data(withJSONObject: o)
        return String(data: data, encoding: .utf8)!
    }

    // MARK: - B7 envelope validation

    func testNullIDIsInvalidRequest() {
        let resp = MCPServer.handle(
            line: #"{"jsonrpc":"2.0","id":null,"method":"ping"}"#,
            client: MockTeamsClient())!
        XCTAssertEqual(code(resp), -32600)
        XCTAssertTrue(json(resp)["id"] is NSNull)
    }

    func testFractionalAndBoolIDsRejected() {
        for rawID in ["1.5", "true"] {
            let resp = MCPServer.handle(
                line: #"{"jsonrpc":"2.0","id":\#(rawID),"method":"ping"}"#,
                client: MockTeamsClient())!
            XCTAssertEqual(code(resp), -32600, "id: \(rawID)")
        }
    }

    func testMissingOrWrongJSONRPCRejected() {
        let noTag = MCPServer.handle(
            line: #"{"id":3,"method":"ping"}"#, client: MockTeamsClient())!
        XCTAssertEqual(code(noTag), -32600)
        let wrongTag = MCPServer.handle(
            line: #"{"jsonrpc":"1.0","id":3,"method":"ping"}"#,
            client: MockTeamsClient())!
        XCTAssertEqual(code(wrongTag), -32600)
    }

    func testNonObjectTopLevelIsInvalidRequest() {
        for raw in ["\"str\"", "42"] {
            let resp = MCPServer.handle(line: raw, client: MockTeamsClient())!
            XCTAssertEqual(code(resp), -32600, "line: \(raw)")
        }
    }

    func testNotificationsWithIDRejected() {
        let resp = MCPServer.handle(
            line: request(method: "notifications/initialized", id: 9),
            client: MockTeamsClient())!
        // Never a success result for a request to a notification method.
        XCTAssertEqual(code(resp), -32601)
    }

    func testVersionNegotiation() {
        let old = MCPServer.handle(
            line: request(method: "initialize", params: ["protocolVersion": "1999-01-01"]),
            client: MockTeamsClient())!
        XCTAssertEqual(
            result(old)["protocolVersion"] as? String, MCPServer.defaultProtocolVersion)
        let mid = MCPServer.handle(
            line: request(method: "initialize", params: ["protocolVersion": "2025-03-26"]),
            client: MockTeamsClient())!
        XCTAssertEqual(result(mid)["protocolVersion"] as? String, "2025-03-26")
        let badType = MCPServer.handle(
            line: request(method: "initialize", params: ["protocolVersion": 2]),
            client: MockTeamsClient())!
        XCTAssertEqual(code(badType), -32602)
    }

    func testParamsMustBeObject() {
        let resp = MCPServer.handle(
            line: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":[]}"#,
            client: MockTeamsClient())!
        XCTAssertEqual(code(resp), -32602)
    }

    func testArgumentsMustBeObject() {
        for rawArgs in ["\"x\"", "[1]", "4"] {
            let resp = MCPServer.handle(
                line: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list-chats","arguments":\#(rawArgs)}}"#,
                client: MockTeamsClient())!
            XCTAssertEqual(code(resp), -32602, "arguments: \(rawArgs)")
        }
    }

    func testInitGatingViaRunLoop() {
        let client = MockTeamsClient()
        let gated = toolCall("list-chats", id: 1)
        let initLine = request(method: "initialize", id: 2)
        let after = toolCall("list-chats", id: 3)
        let t = MockTransport([gated, initLine, after])
        MCPServer().run(transport: t, client: client)
        XCTAssertEqual(t.output.count, 3)
        XCTAssertEqual(code(t.output[0]), -32002)
        XCTAssertNotNil(result(t.output[1])["protocolVersion"])
        XCTAssertNotNil(result(t.output[2])["content"])
    }

    func testLongLineRejectedConnectionSurvives() {
        let big = "\"" + String(repeating: "x", count: 300_000) + "\""
        let t = MockTransport([
            big,
            request(method: "initialize", id: 2),
            request(method: "ping", id: 3),
        ])
        MCPServer().run(transport: t, client: MockTeamsClient())
        XCTAssertEqual(t.output.count, 3)
        XCTAssertEqual(code(t.output[0]), -32600)
        XCTAssertTrue(((rpcError(t.output[0])["message"] as? String) ?? "").contains("too long"))
        XCTAssertNotNil(result(t.output[1])["protocolVersion"])
        XCTAssertNotNil(result(t.output[2]))
    }

    // MARK: - B8 strict args and cursors

    func testStrictBoolArgs() {
        for tool in ["react-message", "list-activity"] {
            var args: [String: Any] = ["chat_id": "demo"]
            if tool == "react-message" {
                args["message_id"] = "m1"
                args["emoji"] = "👍"
                args["remove"] = 1
            } else {
                args["mentions_only"] = "true"
            }
            let resp = MCPServer.handle(
                line: toolCall(tool, args: args), client: MockTeamsClient())!
            XCTAssertEqual(code(resp), -32602, "tool: \(tool)")
        }
    }

    func testStrictIntArgs() {
        for bad in [2.5, 1e30] as [Double] {
            let resp = MCPServer.handle(
                line: toolCall("list-chats", args: ["limit": bad]),
                client: MockTeamsClient())!
            XCTAssertEqual(code(resp), -32602, "limit: \(bad)")
        }
        let boolLimit = MCPServer.handle(
            line: toolCall("list-chats", args: ["limit": true]),
            client: MockTeamsClient())!
        XCTAssertEqual(code(boolLimit), -32602)
    }

    func testStrictOptionalStrings() {
        let team = MCPServer.handle(
            line: toolCall("list-channels", args: ["team_id": 42]),
            client: MockTeamsClient())!
        XCTAssertEqual(code(team), -32602)
        let query = MCPServer.handle(
            line: toolCall("list-files", args: ["query": 42]),
            client: MockTeamsClient())!
        XCTAssertEqual(code(query), -32602)
        let token = MCPServer.handle(
            line: toolCall("list-messages", args: ["chat_id": "demo", "page_token": 42]),
            client: MockTeamsClient())!
        XCTAssertEqual(code(token), -32602)
    }

    func testSearchPaging() {
        let client = MockTeamsClient()
        let first = MCPServer.handle(
            line: toolCall("search-messages", args: ["query": "a", "limit": 2]),
            client: client)!
        let p1 = json(toolText(first))
        XCTAssertEqual((p1["hits"] as! [Any]).count, 2)
        XCTAssertEqual(p1["more"] as? Bool, true)
        XCTAssertEqual((p1["next_from"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((p1["from"] as? NSNumber)?.intValue, 0)
        let second = MCPServer.handle(
            line: toolCall("search-messages", args: ["query": "a", "limit": 2, "from": 4], id: 2),
            client: client)!
        let p2 = json(toolText(second))
        XCTAssertEqual((p2["hits"] as! [Any]).count, 1)
        XCTAssertEqual(p2["more"] as? Bool, false)
        XCTAssertNil(p2["next_from"])
        XCTAssertEqual((p2["from"] as? NSNumber)?.intValue, 4)
        XCTAssertEqual(client.seenSearchFrom, [0, 4])
        let pastEnd = MCPServer.handle(
            line: toolCall("search-messages", args: ["query": "a", "from": 99], id: 3),
            client: client)!
        let p3 = json(toolText(pastEnd))
        XCTAssertTrue((p3["hits"] as! [Any]).isEmpty)
        XCTAssertEqual(p3["more"] as? Bool, false)
        for bad in [["from": -1], ["from": 1.5], ["from": true]] as [[String: Any]] {
            var args: [String: Any] = ["query": "a"]
            args.merge(bad) { _, new in new }
            let resp = MCPServer.handle(
                line: toolCall("search-messages", args: args), client: MockTeamsClient())!
            XCTAssertEqual(code(resp), -32602, "args: \(bad)")
        }
    }

    func testChatsCursorPassthrough() {
        let client = MockTeamsClient()
        _ = MCPServer.handle(
            line: toolCall("list-chats", args: ["page_token": "tok-1"]),
            client: client)!
        XCTAssertEqual(client.seenChatPageTokens, ["tok-1"])
    }

    func testUncuratedErrorIsGeneric() {
        struct Boom: Error {}
        let client = MockTeamsClient()
        client.failure = Boom()
        let resp = MCPServer.handle(
            line: toolCall("list-chats", id: 9), client: client)!
        XCTAssertTrue(isError(resp))
        XCTAssertEqual(toolText(resp), "internal error")
    }

    // MARK: - B9 secrets, ids, labels

    func testDownloadURLDefaultAbsentOptIn() {
        let def = MCPServer.handle(
            line: toolCall("list-files"), client: MockTeamsClient())!
        let files = json(toolText(def))["files"] as! [[String: Any]]
        XCTAssertFalse(files.isEmpty)
        XCTAssertTrue(files.allSatisfy { $0["download_url"] == nil })
        XCTAssertNotNil(files[0]["drive_id"])
        // The onboarding fixture row carries a preauthed URL: hidden by
        // default, exposed only under the explicit opt-in.
        let defOne = MCPServer.handle(
            line: toolCall("list-files", args: ["query": "onboarding"], id: 2),
            client: MockTeamsClient())!
        let one = json(toolText(defOne))["files"] as! [[String: Any]]
        XCTAssertEqual(one.count, 1)
        XCTAssertNil(one[0]["download_url"])
        let opt = MCPServer.handle(
            line: toolCall("list-files",
                           args: ["query": "onboarding", "include_download_url": true], id: 3),
            client: MockTeamsClient())!
        let files2 = json(toolText(opt))["files"] as! [[String: Any]]
        XCTAssertEqual(files2.count, 1)
        XCTAssertFalse((files2[0]["download_url"] as? String)?.isEmpty ?? true)
        let badFlag = MCPServer.handle(
            line: toolCall("list-files", args: ["include_download_url": "yes"], id: 4),
            client: MockTeamsClient())!
        XCTAssertEqual(code(badFlag), -32602)
    }

    func testSendExposesServerID() {
        let client = MockTeamsClient()
        let resp = MCPServer.handle(
            line: toolCall("send-message", args: ["chat_id": "demo", "text": "hi"]),
            client: client)!
        XCTAssertFalse(isError(resp))
        let payload = json(toolText(resp))
        XCTAssertNotNil(payload["id"] as? String)
    }

    func testIdempotencyKeyDedupesViaRunLoop() {
        let client = MockTeamsClient()
        let initLine = request(method: "initialize", id: 1)
        let s1 = toolCall("send-message",
                          args: ["chat_id": "demo", "text": "hi", "idempotency_key": "k-1"], id: 2)
        let s2 = toolCall("send-message",
                          args: ["chat_id": "demo", "text": "hi", "idempotency_key": "k-1"], id: 3)
        let s3 = toolCall("send-message",
                          args: ["chat_id": "demo", "text": "hi", "idempotency_key": "k-2"], id: 4)
        let t = MockTransport([initLine, s1, s2, s3])
        MCPServer().run(transport: t, client: client)
        XCTAssertEqual(t.output.count, 4)
        XCTAssertEqual(client.sent.count, 2)
        XCTAssertEqual(toolText(t.output[1]), toolText(t.output[2]))
        XCTAssertNotEqual(toolText(t.output[1]), toolText(t.output[3]))
        let longKey = String(repeating: "k", count: 257)
        let bad = MCPServer.handle(
            line: toolCall("send-message",
                           args: ["chat_id": "demo", "text": "hi", "idempotency_key": longKey]),
            client: MockTeamsClient())!
        XCTAssertEqual(code(bad), -32602)
    }

    func testPresenceChatIDNoLongerResolves() {
        let resp = MCPServer.handle(
            line: toolCall("get-presence", args: ["user_id": "demo-2"]),
            client: MockTeamsClient())!
        XCTAssertTrue(isError(resp))
    }

    func testCatchUpLabelHonest() {
        let resp = MCPServer.handle(
            line: request(method: "tools/list", id: 2), client: MockTeamsClient())!
        let tools = result(resp)["tools"] as! [[String: Any]]
        let cu = tools.first { $0["name"] as? String == "catch-up" }!
        let desc = cu["description"] as! String
        XCTAssertTrue(desc.contains("not unread"))
    }

    func testInitializeBindsAccount() {
        let resp = MCPServer.handle(
            line: request(method: "initialize", id: 1), client: MockTeamsClient())!
        let r = result(resp)
        XCTAssertTrue(((r["instructions"] as? String) ?? "").contains("signed-in account"))
    }
}
