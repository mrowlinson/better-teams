// MsgP07B14Tests.swift — lane msg-p07, P2-B14: MCP tools bind to ONE account.
//
// `initialize` resolves the active profile and binds the connection to it:
// later tool calls run only while the live profile still matches — a
// switch/sign-out/removal rejects until the host re-initializes, the
// re-bind resets the send-idempotency scope, and secret export rides the
// same gate. All through the public `MCPServer.handle` surface with a real
// `MCPConnection` (no @testable); the stateless unit path (nil connection)
// is covered by the pre-existing suite.
import XCTest

import OstMacCore
import OstMacMCP

final class MsgP07B14Tests: XCTestCase {
    // MARK: - Helpers

    func json(_ line: String) -> [String: Any] {
        // swiftlint:disable:next force_try force_cast
        try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
    }

    func result(_ line: String) -> [String: Any] {
        json(line)["result"] as! [String: Any]
    }

    func rpcError(_ line: String) -> [String: Any] {
        json(line)["error"] as! [String: Any]
    }

    func toolText(_ line: String) -> String {
        let content = result(line)["content"] as! [[String: Any]]
        return content[0]["text"] as! String
    }

    func isError(_ line: String) -> Bool {
        (result(line)["isError"] as? Bool) ?? false
    }

    func request(method: String, id: Any = 1, params: [String: Any]? = nil) -> String {
        var o: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if let p = params { o["params"] = p }
        // swiftlint:disable:next force_try
        let data = try! JSONSerialization.data(withJSONObject: o)
        return String(data: data, encoding: .utf8)!
    }

    func toolCall(_ name: String, args: [String: Any] = [:], id: Any = 1) -> String {
        request(method: "tools/call", id: id, params: ["name": name, "arguments": args])
    }

    /// Run `body` with the ambient active profile pinned to `profile`
    /// (restored after, so no other test observes it).
    func withActiveProfile<T>(_ profile: String?, _ body: () throws -> T) rethrows -> T {
        let key = AccountStore.activeKey
        let prior = UserDefaults.standard.object(forKey: key)
        if let profile {
            UserDefaults.standard.set(profile, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
        defer {
            if let prior {
                UserDefaults.standard.set(prior, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        return try body()
    }

    func initialize(_ connection: MCPConnection, id: Any = 1) -> String {
        MCPServer.handle(
            line: request(method: "initialize", id: id, params: ["protocolVersion": "2025-06-18"]),
            client: MockTeamsClient(), connection: connection)!
    }

    // MARK: - Binding gate

    func testToolsCallBeforeInitializeIsRejected() throws {
        try withActiveProfile("msg-p07-acct-a") {
            let resp = MCPServer.handle(
                line: toolCall("list-chats"),
                client: MockTeamsClient(), connection: MCPConnection())!
            XCTAssertEqual((rpcError(resp)["code"] as? NSNumber)?.intValue, -32002)
            XCTAssertTrue(((rpcError(resp)["message"] as? String) ?? "").contains("not initialized"))
        }
    }

    func testBindingRejectsAfterAccountSwitchUntilReinitialize() throws {
        try withActiveProfile("msg-p07-acct-a") {
            let connection = MCPConnection()
            let initResp = initialize(connection)
            XCTAssertEqual(result(initResp)["account_id"] as? String, "msg-p07-acct-a")
            // Bound: reads run.
            let ok = MCPServer.handle(
                line: toolCall("list-chats", args: ["limit": 2]),
                client: MockTeamsClient(), connection: connection)!
            XCTAssertFalse(isError(ok))
            // Switch accounts mid-connection: the stale binding rejects.
            try withActiveProfile("msg-p07-acct-b") {
                let stale = MCPServer.handle(
                    line: toolCall("list-chats", args: ["limit": 2]),
                    client: MockTeamsClient(), connection: connection)!
                XCTAssertEqual((rpcError(stale)["code"] as? NSNumber)?.intValue, -32002)
                XCTAssertTrue(((rpcError(stale)["message"] as? String) ?? "").contains("binding changed"))
                // Re-initialize binds the new account: reads run again.
                let reinit = initialize(connection, id: 2)
                XCTAssertEqual(result(reinit)["account_id"] as? String, "msg-p07-acct-b")
                let ok2 = MCPServer.handle(
                    line: toolCall("list-chats", args: ["limit": 2]),
                    client: MockTeamsClient(), connection: connection)!
                XCTAssertFalse(isError(ok2))
            }
        }
    }

    // MARK: - No cached sends across identity change

    func testReinitializeResetsSendIdempotencyScope() throws {
        // A repeat send with the same key replays while the binding holds;
        // after a switch + re-initialize the same key posts fresh instead
        // of replaying the old account's result.
        try withActiveProfile("msg-p07-acct-a") {
            let connection = MCPConnection()
            _ = initialize(connection)
            let client = MockTeamsClient()
            let args: [String: Any] = ["chat_id": "demo", "text": "hi", "idempotency_key": "k-scope"]
            let first = MCPServer.handle(
                line: toolCall("send-message", args: args), client: client, connection: connection)!
            XCTAssertFalse(isError(first))
            let replay = MCPServer.handle(
                line: toolCall("send-message", args: args), client: client, connection: connection)!
            XCTAssertFalse(isError(replay))
            XCTAssertEqual(toolText(first), toolText(replay))
            XCTAssertEqual(client.sent.count, 1)
            try withActiveProfile("msg-p07-acct-b") {
                // Stale binding: even a fresh key is rejected, not posted.
                let stale = MCPServer.handle(
                    line: toolCall("send-message", args: ["chat_id": "demo", "text": "hi"]),
                    client: client, connection: connection)!
                XCTAssertEqual((rpcError(stale)["code"] as? NSNumber)?.intValue, -32002)
                // Re-bind: the old key posts fresh for the new account.
                _ = initialize(connection, id: 2)
                let fresh = MCPServer.handle(
                    line: toolCall("send-message", args: args), client: client, connection: connection)!
                XCTAssertFalse(isError(fresh))
                XCTAssertNotEqual(toolText(first), toolText(fresh))
                XCTAssertEqual(client.sent.count, 2)
            }
        }
    }

    // MARK: - Secret export rides the binding gate

    func testSecretExportRejectsStaleBinding() throws {
        try withActiveProfile("msg-p07-acct-a") {
            let connection = MCPConnection()
            _ = initialize(connection)
            // Bound: the explicit opt-in is honored, not rejected.
            let bound = MCPServer.handle(
                line: toolCall("list-files", args: ["include_download_url": true]),
                client: MockTeamsClient(), connection: connection)!
            XCTAssertNil(json(bound)["error"])
            // Unbound (switched): the secret path rejects before minting.
            try withActiveProfile("msg-p07-acct-b") {
                let stale = MCPServer.handle(
                    line: toolCall("list-files", args: ["include_download_url": true]),
                    client: MockTeamsClient(), connection: connection)!
                XCTAssertEqual((rpcError(stale)["code"] as? NSNumber)?.intValue, -32002)
                XCTAssertTrue(((rpcError(stale)["message"] as? String) ?? "").contains("binding changed"))
            }
        }
    }
}
