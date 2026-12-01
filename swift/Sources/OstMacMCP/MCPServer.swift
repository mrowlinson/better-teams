// MCPServer.swift — om-mcp lane: stdio JSON-RPC (MCP) server for Better Teams.
//
// Minimal Model Context Protocol server: initialize handshake, tools/list,
// tools/call, ping. One JSON-RPC message per line on stdin, responses on
// stdout, diagnostics on stderr only. Batch (array) requests are rejected.
//
// Tool failures (unsigned, network, unknown team) come back as results
// with isError=true; malformed requests get JSON-RPC errors (-32700,
// -32600, -32601, -32602). Notifications (no id) get no response.
import Foundation
import OstMacCore

// MARK: - Transport

public protocol MCPTransport {
    func readLine() -> String?
    func write(_ line: String)
}

public final class StdioTransport: MCPTransport {
    public init() {}

    public func readLine() -> String? {
        Swift.readLine(strippingNewline: true)
    }

    public func write(_ line: String) {
        print(line)
        fflush(stdout)
    }
}

/// In-memory transport: canned input lines, captured output lines.
public final class MockTransport: MCPTransport {
    private var input: [String]
    public private(set) var output: [String] = []

    public init(_ input: [String]) {
        self.input = input
    }

    public func readLine() -> String? {
        guard !input.isEmpty else { return nil }
        return input.removeFirst()
    }

    public func write(_ line: String) {
        output.append(line)
    }
}

// MARK: - Server

/// Per-connection server state, owned by `run` (one connection = one run).
/// Tracks MCP initialization, the account tools are bound to, and
/// caller-supplied send idempotency keys so retries on the same connection
/// never post twice.
public final class MCPConnection {
    public init() {}

    /// Negotiated protocol version once `initialize` succeeds; nil before.
    var protocolVersion: String? = nil
    /// Account profile tools are bound to, resolved and verified at
    /// `initialize`. Every tool call re-checks the live active profile
    /// against this: a switch, sign-out, or removal invalidates the
    /// binding until the host re-initializes. Never trust the ambient
    /// core alone — the handshake's `account_id` is a report, this is
    /// the enforcement.
    var accountID: String? = nil
    /// send-message result texts by caller idempotency key (capped).
    /// Scoped to one binding: `initialize` clears it, so a cached send
    /// can never replay across an identity change.
    var sentByKey: [String: String] = [:]
}

public struct MCPServer {
    public static let serverName = "better-teams"
    public static let defaultProtocolVersion = "2025-06-18"
    /// Protocol versions this server speaks, newest first. `initialize`
    /// echoes the client's version when listed here, else the default.
    public static let supportedProtocolVersions = [
        "2025-06-18", "2025-03-26", "2024-11-05",
    ]
    /// Rejects input lines past this many UTF-8 bytes, before parsing.
    public static let maxInputLineBytes = 262_144
    /// Cap on cached idempotent send results per connection.
    static let maxIdempotencyKeys = 128
    public static let toolNames = [
        "list-chats", "list-messages", "send-message", "react-message", "list-teams", "list-channels",
        "search-messages", "list-activity", "list-agenda", "list-files", "get-presence", "catch-up",
    ]

    public init() {}

    /// Serve until EOF. Blank lines are skipped, never answered. One
    /// `MCPConnection` spans the whole run: tool calls before `initialize`
    /// are refused, and send idempotency keys dedupe within it.
    public func run(transport: MCPTransport, client: TeamsClient) {
        let connection = MCPConnection()
        while let line = transport.readLine() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard trimmed.utf8.count <= Self.maxInputLineBytes else {
                transport.write(Self.lineTooLongResponse())
                continue
            }
            if let response = Self.handle(line: trimmed, client: client, connection: connection) {
                transport.write(response)
            }
        }
    }

    /// Handle one raw line. Returns the response line, or nil for
    /// notifications (which JSON-RPC forbids answering). `connection` carries
    /// per-connection initialization/idempotency state; nil keeps the
    /// stateless unit behavior (no init gating, no idempotency cache).
    public static func handle(
        line: String, client: TeamsClient, connection: MCPConnection? = nil
    ) -> String? {
        // allowFragments: a bare string/number is valid JSON of the wrong
        // top-level type (invalid request), not a parse error.
        guard let data = line.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data, options: [.allowFragments])
        else {
            return finish(error(code: -32700, message: "Parse error", id: nil))
        }
        // Valid JSON of the wrong top-level type is an invalid request,
        // not a parse error. Batch (array) requests stay rejected.
        guard let req = raw as? [String: Any] else {
            return finish(error(code: -32600, message: "Invalid Request", id: nil))
        }
        guard req["jsonrpc"] as? String == "2.0" else {
            return finish(error(code: -32600, message: "Invalid Request", id: echoID(req)))
        }
        switch requestID(req) {
        case .absent:
            // Notification: never answered, even without a known method.
            return nil
        case .invalid:
            return finish(error(code: -32600, message: "Invalid Request", id: nil))
        case .valid(let id):
            return dispatch(req: req, id: id, client: client, connection: connection)
        }
    }

    /// Validated request id: MCP requires a string or integer, never null.
    private enum RequestID {
        case absent, invalid, valid(Any)
    }

    private static func requestID(_ req: [String: Any]) -> RequestID {
        guard req.keys.contains("id") else { return .absent }
        return isValidID(req["id"]) ? .valid(req["id"] as Any) : .invalid
    }

    /// Echoable id for error responses (nil when absent or invalid).
    private static func echoID(_ req: [String: Any]) -> Any? {
        guard req.keys.contains("id"), isValidID(req["id"]) else { return nil }
        return req["id"]
    }

    private static func isValidID(_ v: Any?) -> Bool {
        if v is String { return true }
        guard let n = v as? NSNumber, !isJSONBool(n) else { return false }
        let d = n.doubleValue
        return d.isFinite && d.rounded() == d && Int64(exactly: d) != nil
    }

    private static func dispatch(
        req: [String: Any], id: Any, client: TeamsClient, connection: MCPConnection?
    ) -> String? {
        guard let method = req["method"] as? String else {
            return finish(error(code: -32600, message: "Invalid Request", id: id))
        }
        let params: [String: Any]
        if let p = req["params"], !(p is NSNull) {
            guard let o = p as? [String: Any] else {
                return finish(error(code: -32602, message: "params must be an object", id: id))
            }
            params = o
        } else {
            params = [:]
        }

        if method.hasPrefix("notifications/") {
            // Notifications carry no id by definition; a request to one is
            // not an available method, never a success.
            return finish(error(code: -32601, message: "Method not found: \(method)", id: id))
        }

        switch method {
        case "initialize":
            return finish(initialize(params: params, id: id, connection: connection))
        case "ping":
            return finish(["jsonrpc": "2.0", "id": id, "result": [String: Any]()])
        case "tools/list":
            return finish([
                "jsonrpc": "2.0", "id": id, "result": ["tools": toolDescriptors],
            ])
        case "tools/call":
            if let c = connection {
                guard c.protocolVersion != nil else {
                    return finish(error(
                        code: -32002, message: "Server not initialized: send 'initialize' first", id: id))
                }
                // Bound-account gate: run every tool through the account
                // verified at `initialize`, or reject when the binding is
                // stale (switch/sign-out/removal) until the host
                // re-initializes. Stateless unit calls (nil connection)
                // keep the old ungated behavior for tests.
                guard let bound = c.accountID, !bound.isEmpty,
                      bound == CoreLocal.activeProfileID()
                else {
                    return finish(error(
                        code: -32002,
                        message: "Account binding changed: send 'initialize' again to bind the current account",
                        id: id))
                }
            }
            return finish(call(params: params, id: id, client: client, connection: connection))
        default:
            return finish(error(code: -32601, message: "Method not found: \(method)", id: id))
        }
    }

    private static func initialize(
        params: [String: Any], id: Any, connection: MCPConnection?
    ) -> [String: Any] {
        if let v = params["protocolVersion"], !(v is String) {
            return error(code: -32602, message: "protocolVersion must be a string", id: id)
        }
        let want = params["protocolVersion"] as? String
        let chosen = want.flatMap { supportedProtocolVersions.contains($0) ? $0 : nil }
            ?? defaultProtocolVersion
        connection?.protocolVersion = chosen
        // Resolve + bind ONE account for this connection: every later
        // tool call runs through this binding or is rejected (see the
        // tools/call gate). A re-initialize starts a new binding, so the
        // send-idempotency scope resets with it — a cached send can never
        // replay for a different account.
        let profile = CoreLocal.activeProfileID()
        if let c = connection {
            c.accountID = profile
            c.sentByKey.removeAll()
        }
        var result: [String: Any] = [
            "protocolVersion": chosen,
            // Writes (send/react) and secret export (preauthenticated
            // download URLs) are distinct capabilities of the bound
            // account: every call re-checks the live binding (initialize
            // alone never suffices), and the send-idempotency scope resets
            // with each re-bind so cached results never cross identities.
            "capabilities": ["tools": [String: Any]()],
            "serverInfo": ["name": serverName, "version": AppIdentity.version],
            "instructions": "Better Teams (Teams) chats over MCP. "
                + "Sign-in lives in the Better Teams app; when tools report "
                + "unsigned, tell the user to sign in there first. "
                + "Tools act as the signed-in account (see account_id); "
                + "calling this local server grants access to that account. "
                + "If a tool reports the account binding changed, send "
                + "'initialize' again before retrying.",
        ]
        if !profile.isEmpty { result["account_id"] = profile }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    // MARK: - tools/call

    private static func call(
        params: [String: Any], id: Any?, client: TeamsClient, connection: MCPConnection?
    ) -> [String: Any] {
        guard let name = params["name"] as? String else {
            return error(code: -32602, message: "tools/call needs a tool name", id: id)
        }
        let args: [String: Any]
        if let a = params["arguments"], !(a is NSNull) {
            guard let o = a as? [String: Any] else {
                return error(code: -32602, message: "arguments must be an object", id: id)
            }
            args = o
        } else {
            args = [:]
        }
        do {
            let text: String
            switch name {
            case "list-chats":
                text = try listChats(args: args, client: client)
            case "list-messages":
                text = try listMessages(args: args, client: client)
            case "send-message":
                text = try sendMessage(args: args, client: client, connection: connection)
            case "react-message":
                text = try reactMessage(args: args, client: client)
            case "list-teams":
                text = try listTeams(client: client)
            case "list-channels":
                text = try listChannels(args: args, client: client)
            case "search-messages":
                text = try searchMessages(args: args, client: client)
            case "list-activity":
                text = try listActivity(args: args, client: client)
            case "list-agenda":
                text = try listAgenda(args: args, client: client)
            case "list-files":
                text = try listFiles(args: args, client: client)
            case "get-presence":
                text = try getPresence(args: args, client: client)
            case "catch-up":
                text = try catchUp(args: args, client: client)
            default:
                return error(code: -32602, message: "unknown tool: \(name)", id: id)
            }
            return [
                "jsonrpc": "2.0", "id": id as Any,
                "result": ["content": [["type": "text", "text": text]]],
            ]
        } catch let e as ToolError {
            switch e {
            case let .invalidParams(message):
                return error(code: -32602, message: message, id: id)
            case let .internalError(message):
                return error(code: -32603, message: message, id: id)
            case let .failed(message):
                return [
                    "jsonrpc": "2.0", "id": id as Any,
                    "result": [
                        "content": [["type": "text", "text": message]],
                        "isError": true,
                    ],
                ]
            }
        } catch {
            // Curated core messages pass through scrubbed (S8: raw core
            // text can still carry signed URLs or user content, so
            // clients get the sanitized form); anything uncurated
            // (stacks, paths, types) becomes a generic internal error.
            let text: String
            if case CoreCallError.failed(let m) = error {
                text = Log.sanitizedError(m)
            } else {
                text = "internal error"
            }
            return [
                "jsonrpc": "2.0", "id": id as Any,
                "result": [
                    "content": [["type": "text", "text": text]],
                    "isError": true,
                ],
            ]
        }
    }

    private static func listChats(args: [String: Any], client: TeamsClient) throws -> String {
        let limit = try intArg(args, "limit", default: 20)
        let token = try optStringArg(args, "page_token")
        let resp = try client.chats(limit: limit, pageToken: token)
        var o: [String: Any] = ["chats": resp.chats.map { c -> [String: Any] in
            var o: [String: Any] = ["id": c.chatId, "name": c.name, "is_group": c.is_group]
            if let t = c.last_message_time { o["last_message_time"] = t }
            if let s = c.last_message_sender { o["last_message_sender"] = s }
            if let p = c.last_message_preview { o["last_message_preview"] = p }
            return o
        }]
        // Stable cursor for the next (older) page when the core has more.
        // Absent here means this single window is all we fetched.
        if let n = resp.next_link { o["next_link"] = n }
        return try encodeText(o)
    }

    private static func listMessages(args: [String: Any], client: TeamsClient) throws -> String {
        let chatID = try stringArg(args, "chat_id")
        let limit = try intArg(args, "limit", default: 50)
        let token = try optStringArg(args, "page_token")
        let resp = try client.messages(chatID: chatID, limit: limit, pageToken: token)
        var o: [String: Any] = [
            "chat_id": resp.chat_id ?? chatID,
            "messages": resp.messages.map { m in
                ["id": m.id, "sender": m.sender, "timestamp": m.timestamp, "content": m.content,
                 "reactions": m.reactions.map { ["emoji": $0.emoji, "count": $0.count] }] as [String: Any]
            },
        ]
        if let t = resp.page_token { o["page_token"] = t }
        return try encodeText(o)
    }

    /// Posts once per caller key: repeats on the same connection replay the
    /// first answer instead of posting a copy.
    private static func sendMessage(
        args: [String: Any], client: TeamsClient, connection: MCPConnection?
    ) throws -> String {
        let chatID = try stringArg(args, "chat_id")
        let text = try stringArg(args, "text")
        let key = try idempotencyKeyArg(args)
        if let k = key, let prev = connection?.sentByKey[k] { return prev }
        let resp = try client.send(chatID: chatID, text: text)
        var o: [String: Any] = ["ok": resp.ok, "chat_id": resp.chat_id ?? chatID]
        if let i = resp.id { o["id"] = i }
        if let c = resp.client_message_id { o["client_message_id"] = c }
        if let k = key { o["idempotency_key"] = k }
        let out = try encodeText(o)
        if let k = key, let c = connection, c.sentByKey.count < maxIdempotencyKeys {
            c.sentByKey[k] = out
        }
        return out
    }

    private static func idempotencyKeyArg(_ args: [String: Any]) throws -> String? {
        guard let key = try optStringArg(args, "idempotency_key") else { return nil }
        guard key.utf8.count <= 256 else {
            throw ToolError.invalidParams("idempotency_key must be at most 256 bytes")
        }
        return key
    }

    private static func reactMessage(args: [String: Any], client: TeamsClient) throws -> String {
        let chatID = try stringArg(args, "chat_id")
        let messageID = try stringArg(args, "message_id")
        let emoji = try stringArg(args, "emoji")
        guard ConversationStore.reactionEmojis.contains(emoji) else {
            throw ToolError.invalidParams("emoji must be one of \(ConversationStore.reactionEmojis.joined())")
        }
        let remove = try boolArg(args, "remove", default: false)
        let resp = try client.react(chatID: chatID, messageID: messageID, emoji: emoji, remove: remove)
        return try encodeText([
            "ok": resp.ok, "chat_id": resp.chat_id ?? chatID,
            "message_id": messageID, "emoji": emoji, "removed": remove,
        ] as [String: Any])
    }

    private static func listTeams(client: TeamsClient) throws -> String {
        let resp = try client.teams()
        return try encodeText(["teams": resp.teams.map { t -> [String: Any] in
            ["id": t.teamId, "name": t.name,
             "channels": t.channels.map { ["id": $0.channelId, "name": $0.name] }]
        }])
    }

    private static func listChannels(args: [String: Any], client: TeamsClient) throws -> String {
        let resp = try client.teams()
        let wanted = try optStringArg(args, "team_id")
        if let w = wanted, !resp.teams.contains(where: { $0.teamId == w }) {
            throw ToolError.failed("unknown team_id: \(w)")
        }
        var out: [[String: Any]] = []
        for t in resp.teams where wanted == nil || t.teamId == wanted {
            for c in t.channels {
                out.append([
                    "id": c.channelId, "name": c.name,
                    "team_id": t.teamId, "team": t.name,
                ])
            }
        }
        return try encodeText(["channels": out])
    }

    private static func searchMessages(args: [String: Any], client: TeamsClient) throws -> String {
        let query = try stringArg(args, "query")
        let limit = try intArg(args, "limit", default: 25)
        let from = try fromArg(args)
        let resp = try client.searchMessages(query: query, limit: limit, from: from)
        var o: [String: Any] = [
            "query": resp.query ?? query,
            "hits": resp.hits.map { h -> [String: Any] in
                var o: [String: Any] = [
                    "message_id": h.messageID, "chat_id": h.chatID,
                    "sender": h.sender, "timestamp": h.timestamp, "preview": h.preview,
                ]
                if let t = h.teamID { o["team_id"] = t }
                if let c = h.channelID { o["channel_id"] = c }
                if let s = h.subject { o["subject"] = s }
                return o
            },
        ]
        if let t = resp.total { o["total"] = t }
        o["more"] = resp.more
        if let n = resp.next_from { o["next_from"] = n }
        // Echo the window start so callers can chain from -> next_from.
        o["from"] = resp.from ?? 0
        return try encodeText(o)
    }

    private static func listActivity(args: [String: Any], client: TeamsClient) throws -> String {
        let limit = try intArg(args, "limit", default: 20)
        let mentionsOnly = try boolArg(args, "mentions_only", default: false)
        let rows = try client.activity(limit: limit, mentionsOnly: mentionsOnly)
        return try encodeText(["activity": rows.map { a -> [String: Any] in
            var o: [String: Any] = [
                "id": a.id, "kind": a.kind.rawValue, "chat_id": a.chatID,
                "actor": a.actor, "chat_name": a.chatName, "snippet": a.snippet,
                "at": a.at, "reviewed": a.reviewed,
            ]
            if let m = a.messageID { o["message_id"] = m }
            return o
        }])
    }

    private static func listAgenda(args: [String: Any], client: TeamsClient) throws -> String {
        let limit = try intArg(args, "limit", default: 20)
        let resp = try client.agenda(limit: limit)
        return try encodeText(["meetings": resp.meetings.map { m -> [String: Any] in
            var o: [String: Any] = [
                "id": m.meetingId, "subject": m.subject, "is_online": m.isOnline,
            ]
            if let s = m.start { o["start"] = s }
            if let e = m.end { o["end"] = e }
            if let j = m.joinURL { o["join_url"] = j }
            if let g = m.organizer { o["organizer"] = g }
            return o
        }])
    }

    private static func listFiles(args: [String: Any], client: TeamsClient) throws -> String {
        let limit = try intArg(args, "limit", default: 25)
        let query = try optStringArg(args, "query")
        let chatID = try optStringArg(args, "chat_id")
        // download_url is a preauthenticated secret: omitted unless the
        // caller explicitly opts in with include_download_url. The opt-in
        // rides the same per-call binding gate as every tool (a stale
        // binding rejects before any secret is minted).
        let includeSecret = try boolArg(args, "include_download_url", default: false)
        let rows = try client.files(query: query, chatID: chatID, limit: limit)
        return try encodeText(["files": rows.map { f -> [String: Any] in
            var o: [String: Any] = ["id": f.id, "name": f.name, "size": f.size]
            if let m = f.mime { o["mime"] = m }
            if let w = f.web_url { o["web_url"] = w }
            if includeSecret, let d = f.download_url { o["download_url"] = d }
            if let v = f.drive_id { o["drive_id"] = v }
            if let a = f.attachment_id { o["attachment_id"] = a }
            if let s = f.sender { o["sender"] = s }
            if let c = f.created { o["created"] = c }
            if let t = f.modified { o["modified"] = t }
            if let n = f.source_name { o["source_name"] = n }
            if let i = f.source_id { o["source_id"] = i }
            return o
        }])
    }

    private static func getPresence(args: [String: Any], client: TeamsClient) throws -> String {
        guard let raw = args["user_id"] else {
            let p = try client.presence()
            return try encodeText(presenceDict(
                availability: p.availability, activity: p.activity,
                statusMessage: p.statusMessage, outOfOffice: p.outOfOffice))
        }
        guard let id = raw as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolError.invalidParams("user_id must be a non-empty string")
        }
        let p = try client.userPresence(id: id)
        var o = presenceDict(
            availability: p.availability, activity: p.activity,
            statusMessage: p.statusMessage, outOfOffice: p.outOfOffice)
        o["id"] = p.id
        return try encodeText(o)
    }

    private static func presenceDict(
        availability: String, activity: String, statusMessage: String?, outOfOffice: Bool?
    ) -> [String: Any] {
        var o: [String: Any] = ["availability": availability, "activity": activity]
        if let s = statusMessage { o["status_message"] = s }
        if let b = outOfOffice { o["out_of_office"] = b }
        return o
    }

    private static func catchUp(args: [String: Any], client: TeamsClient) throws -> String {
        let limit = try intArg(args, "limit", default: 10)
        let summary = try client.catchUp(limit: limit)
        return try encodeText([
            "total_recent": summary.totalRecent,
            "chats": summary.chats.map { e -> [String: Any] in
                var o: [String: Any] = [
                    "chat_id": e.chatID, "name": e.name, "recent_count": e.recentCount,
                ]
                if let s = e.latestSender { o["latest_sender"] = s }
                if let p = e.latestPreview { o["latest_preview"] = p }
                if let t = e.latestTime { o["latest_time"] = t }
                return o
            },
        ])
    }

    // MARK: - Args

    private enum ToolError: Error {
        case invalidParams(String)
        case internalError(String)
        case failed(String)
    }

    private static func stringArg(_ args: [String: Any], _ key: String) throws -> String {
        guard let s = args[key] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolError.invalidParams("\(key) must be a non-empty string")
        }
        return s
    }

    /// Present-but-absent optional string: missing, null, or blank is nil.
    /// Any other non-string type is rejected (never a silent filter widen).
    private static func optStringArg(_ args: [String: Any], _ key: String) throws -> String? {
        guard let v = args[key], !(v is NSNull) else { return nil }
        guard let s = v as? String else {
            throw ToolError.invalidParams("\(key) must be a string")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : s
    }

    /// JSON booleans only. Numbers and strings never coerce: `1`/`"yes"`
    /// must not silently flip a write flag.
    private static func isJSONBool(_ v: Any) -> Bool {
        guard let n = v as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    private static func boolArg(_ args: [String: Any], _ key: String, default def: Bool) throws -> Bool {
        guard let v = args[key] else { return def }
        guard isJSONBool(v) else {
            throw ToolError.invalidParams("\(key) must be a boolean")
        }
        return (v as! NSNumber).boolValue
    }

    /// Integral, non-boolean numbers representable as Int32; in-range
    /// values clamp to 1...100 as before. Rejects fractional numbers,
    /// booleans, and magnitudes beyond Int32.
    private static func intArg(_ args: [String: Any], _ key: String, default def: Int32) throws -> Int32 {
        guard let v = args[key] else { return def }
        guard let n = v as? NSNumber, !isJSONBool(n) else {
            throw ToolError.invalidParams("\(key) must be a number")
        }
        let d = n.doubleValue
        guard d.isFinite, d.rounded() == d, let exact = Int32(exactly: d) else {
            throw ToolError.invalidParams("\(key) must be an integer in Int32 range")
        }
        return min(max(exact, 1), 100)
    }

    /// Zero-based search window start. No upper clamp: any representable
    /// offset is a legitimate (possibly empty) page.
    private static func fromArg(_ args: [String: Any]) throws -> Int32 {
        guard let v = args["from"] else { return 0 }
        guard let n = v as? NSNumber, !isJSONBool(n) else {
            throw ToolError.invalidParams("from must be a number")
        }
        let d = n.doubleValue
        guard d.isFinite, d.rounded() == d, let exact = Int32(exactly: d), exact >= 0 else {
            throw ToolError.invalidParams("from must be a non-negative integer in Int32 range")
        }
        return exact
    }

    // MARK: - Tool descriptors

    private static let toolDescriptors: [[String: Any]] = [
        [
            "name": "list-chats",
            "description": "List recent Teams chats (1:1 and group). One window per call; pass page_token from a previous reply for the next older window (next_link present when the core has more). Needs sign-in via the Better Teams app.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20],
                    "page_token": ["type": "string", "description": "Older-page cursor from a previous reply's next_link"],
                ],
            ],
        ],
        [
            "name": "list-messages",
            "description": "Read message history for one chat or channel. Pass page_token from a previous reply to page back.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "chat_id": ["type": "string", "description": "Chat or channel id"],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 50],
                    "page_token": ["type": "string", "description": "Older-page cursor"],
                ],
                "required": ["chat_id"],
            ],
        ],
        [
            "name": "send-message",
            "description": "Post one text message to a chat or channel. The reply carries the server message id. Pass idempotency_key to make retries safe: repeats with the same key on this connection replay the first answer instead of posting a copy.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "chat_id": ["type": "string"],
                    "text": ["type": "string"],
                    "idempotency_key": ["type": "string", "description": "Caller key deduping retries on this connection, max 256 bytes"],
                ],
                "required": ["chat_id", "text"],
            ],
        ],
        [
            "name": "react-message",
            "description": "Add (or with remove:true, remove) one emoji reaction on a message. Emoji is one of 👍 ❤️ 😂 😮 😢 😠.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "chat_id": ["type": "string"],
                    "message_id": ["type": "string", "description": "Server message id from list-messages"],
                    "emoji": ["type": "string", "description": "One of 👍 ❤️ 😂 😮 😢 😠"],
                    "remove": ["type": "boolean", "description": "Remove instead of add", "default": false],
                ],
                "required": ["chat_id", "message_id", "emoji"],
            ],
        ],
        [
            "name": "list-teams",
            "description": "List joined teams with their channels.",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
        [
            "name": "list-channels",
            "description": "List channels, optionally for one team_id. Channel ids open via list-messages and send-message.",
            "inputSchema": [
                "type": "object",
                "properties": ["team_id": ["type": "string"]],
            ],
        ],
        [
            "name": "search-messages",
            "description": "Search message text across chats and channels. One window per call: pass from (echoed back, chain with next_from) to page; more tells whether another window exists. Returns sender, timestamp, and preview per hit.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Substring over sender and preview"],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 25],
                    "from": ["type": "integer", "minimum": 0, "description": "Zero-based window start for paging", "default": 0],
                ],
                "required": ["query"],
            ],
        ],
        [
            "name": "list-activity",
            "description": "Recent activity feed (mentions, replies, reactions). Pass mentions_only:true for @-mentions of you.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20],
                    "mentions_only": ["type": "boolean", "description": "Only @-mention rows", "default": false],
                ],
            ],
        ],
        [
            "name": "list-agenda",
            "description": "Upcoming meetings (calendar agenda) with start, organizer, and join link when present.",
            "inputSchema": [
                "type": "object",
                "properties": ["limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20]],
            ],
        ],
        [
            "name": "list-files",
            "description": "Files: pass query to search OneDrive, chat_id for one conversation's shared files, neither for recent files. Returns stable drive/item references and nonsecret metadata; the preauthenticated download_url is omitted unless include_download_url is true.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Substring over file names"],
                    "chat_id": ["type": "string", "description": "Chat or channel id"],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 25],
                    "include_download_url": ["type": "boolean", "description": "Opt in to the secret preauthenticated download_url", "default": false],
                ],
            ],
        ],
        [
            "name": "get-presence",
            "description": "Presence: yours by default, or pass user_id for one other user.",
            "inputSchema": [
                "type": "object",
                "properties": ["user_id": ["type": "string"]],
            ],
        ],
        [
            "name": "catch-up",
            "description": "Catch Up sketch: per-chat sampled counts from a small window of recent messages (up to 5 per chat across up to 10 recent chats) with the newest sender, preview, and time. Counts are sampled recents, not unread and not time-filtered.",
            "inputSchema": [
                "type": "object",
                "properties": ["limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 10]],
            ],
        ],
    ]

    // MARK: - JSON

    private static func error(code: Int, message: String, id: Any?) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id as Any,
         "error": ["code": code, "message": message] as [String: Any]]
    }

    /// Serialize one response envelope. A serialization failure here can
    /// only mean a programmer error in a response builder; answer with a
    /// valid internal-error envelope rather than crashing (no try!).
    private static func finish(_ obj: [String: Any]) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
           let s = String(data: data, encoding: .utf8)
        {
            return s
        }
        return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal error"}}"#
    }

    /// Response when an input line exceeds maxInputLineBytes. The line is
    /// never parsed, so the id is null.
    private static func lineTooLongResponse() -> String {
        finish(error(code: -32600, message: "Invalid Request: input line too long", id: nil))
    }

    /// Serialize one tool-result text payload. Throws internalError (mapped
    /// to -32603) instead of crashing when a payload is not JSON-clean.
    private static func encodeText(_ obj: Any) throws -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8)
        else {
            throw ToolError.internalError("Internal error")
        }
        return s
    }
}
