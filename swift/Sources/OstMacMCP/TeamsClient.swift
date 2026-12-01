// TeamsClient.swift — om-mcp lane: core seam behind the MCP tools.
//
// LiveTeamsClient wraps RustCore; MockTeamsClient serves canned data for
// tests and offline probes. The MCP server only sees this protocol.
import Foundation
import OstMacCore

public protocol TeamsClient: Sendable {
    /// One chat window; `pageToken` continues from a previous `next_link`.
    func chats(limit: Int32, pageToken: String?) throws -> ChatsResponse
    func messages(chatID: String, limit: Int32, pageToken: String?) throws -> MessagesResponse
    func send(chatID: String, text: String) throws -> SendResponse
    func teams() throws -> TeamsResponse
    /// Add (`remove: false`) or remove one emoji reaction on a message.
    func react(chatID: String, messageID: String, emoji: String, remove: Bool) throws -> SendResponse
    // MARK: - Read-only extras (mcp-tools lane: 6 new READ tools)
    /// Message search window starting at `from` (Graph /search/query).
    func searchMessages(query: String, limit: Int32, from: Int32) throws -> SearchResponse
    /// Activity feed rows, newest first; mentions-only keeps `.mention` rows.
    func activity(limit: Int32, mentionsOnly: Bool) throws -> [ActivityItem]
    /// Upcoming meetings (calendar agenda).
    func agenda(limit: Int32) throws -> MeetingsResponse
    /// Files: `query` searches OneDrive, `chatID` lists one conversation's
    /// shared files, neither returns drive recents.
    func files(query: String?, chatID: String?, limit: Int32) throws -> [SharedFile]
    /// Own presence.
    func presence() throws -> PresenceResponse
    /// One other user's presence; unknown ids throw.
    func userPresence(id: String) throws -> UserPresenceResponse
    /// Per-chat recent-message digest (read-only Catch Up summary).
    func catchUp(limit: Int32) throws -> CatchUpSummary
}

/// One chat's row in a Catch Up summary: how many recent messages arrived
/// and what the newest one said. Pure read composition over chats+messages.
public struct CatchUpEntry: Sendable, Equatable {
    public let chatID: String
    public let name: String
    public let recentCount: Int
    public let latestSender: String?
    public let latestPreview: String?
    public let latestTime: String?

    public init(
        chatID: String, name: String, recentCount: Int,
        latestSender: String? = nil, latestPreview: String? = nil,
        latestTime: String? = nil
    ) {
        self.chatID = chatID
        self.name = name
        self.recentCount = recentCount
        self.latestSender = latestSender
        self.latestPreview = latestPreview
        self.latestTime = latestTime
    }
}

/// Read-only Catch Up summary: one entry per recent chat, newest first.
public struct CatchUpSummary: Sendable, Equatable {
    public let chats: [CatchUpEntry]
    public let totalRecent: Int

    public init(chats: [CatchUpEntry]) {
        self.chats = chats
        self.totalRecent = chats.reduce(0) { $0 + $1.recentCount }
    }
}

public struct LiveTeamsClient: TeamsClient {
    public init() {}

    public func chats(limit: Int32, pageToken: String?) throws -> ChatsResponse {
        if let tok = pageToken {
            return try RustCore.chats(limit: limit, pageLink: tok)
        }
        return try RustCore.chats(limit: limit)
    }

    public func messages(chatID: String, limit: Int32, pageToken: String?) throws -> MessagesResponse {
        if let tok = pageToken {
            return try RustCore.messagesPage(chatID: chatID, pageToken: tok, limit: limit)
        }
        return try RustCore.messages(chatID: chatID, limit: limit)
    }

    public func send(chatID: String, text: String) throws -> SendResponse {
        // §106: idempotent + verified (a lost answer is never a second copy).
        let receipt = try SendPipeline.postVerified(chatID: chatID, text: text)
        return SendResponse(ok: true, chat_id: chatID, id: receipt.serverID)
    }

    public func react(chatID: String, messageID: String, emoji: String, remove: Bool) throws -> SendResponse {
        if remove {
            return try RustCore.removeReaction(chatID: chatID, messageID: messageID, emoji: emoji)
        }
        return try RustCore.react(chatID: chatID, messageID: messageID, emoji: emoji)
    }

    public func teams() throws -> TeamsResponse {
        try RustCore.teams()
    }

    public func searchMessages(query: String, limit: Int32, from: Int32) throws -> SearchResponse {
        try RustCore.search(query: query, from: from, size: limit)
    }

    public func activity(limit: Int32, mentionsOnly: Bool) throws -> [ActivityItem] {
        let feed = try CoreReads.activityFeed()
        let rows = mentionsOnly ? feed.filter { $0.kind == .mention } : feed
        return Array(rows.prefix(Int(limit)))
    }

    public func agenda(limit: Int32) throws -> MeetingsResponse {
        try RustCore.meetings(limit: limit)
    }

    public func files(query: String?, chatID: String?, limit: Int32) throws -> [SharedFile] {
        if let q = query, !q.isEmpty {
            return try RustCore.fileSearch(query: q, limit: limit).files
        }
        if let c = chatID, !c.isEmpty {
            return try RustCore.sharedFiles(chatID: c, limit: limit).files
        }
        return try RustCore.driveRecents(limit: limit).files
    }

    public func presence() throws -> PresenceResponse {
        try RustCore.presence()
    }

    public func userPresence(id: String) throws -> UserPresenceResponse {
        try RustCore.userPresence(id: id)
    }

    public func catchUp(limit: Int32) throws -> CatchUpSummary {
        let chats = try RustCore.chats(limit: limit)
        var out: [CatchUpEntry] = []
        // Bounded fan-out: newest 10 chats, 5 messages each (read-only).
        for c in chats.chats.prefix(10) {
            let page = try RustCore.messages(chatID: c.chatId, limit: 5)
            let last = page.messages.last
            out.append(CatchUpEntry(
                chatID: c.chatId, name: c.name, recentCount: page.messages.count,
                latestSender: last?.sender, latestPreview: last?.content,
                latestTime: last?.timestamp))
        }
        return CatchUpSummary(chats: out)
    }
}

/// Canned client for tests. Set `failure` to throw from every call.
/// Unknown chat ids return an empty (ok) page, like a quiet core.
public final class MockTeamsClient: TeamsClient, @unchecked Sendable {
    /// One audited NSLock for all mutable mock state: every property
    /// getter/setter and every protocol method goes through it.
    private let lock = NSLock()
    private var _chatsResponse: ChatsResponse
    private var _messagesByChat: [String: MessagesResponse]
    private var _teamsResponse: TeamsResponse
    private var _activityItems: [ActivityItem]
    private var _failure: Error?
    private var _sent: [(chatID: String, text: String)] = []
    private var _seenPageTokens: [String?] = []
    private var _seenLimits: [Int32] = []
    private var _seenSearchQueries: [String] = []
    private var _seenMentionsOnly: [Bool] = []
    private var _seenFileQueries: [(query: String?, chatID: String?)] = []
    private var _seenPresenceIDs: [String?] = []
    private var _seenChatPageTokens: [String?] = []
    private var _seenSearchFrom: [Int32] = []
    private var _reacted: [(chatID: String, messageID: String, emoji: String, remove: Bool)] = []

    public var chatsResponse: ChatsResponse {
        get { lock.withLock { _chatsResponse } }
        set { lock.withLock { _chatsResponse = newValue } }
    }
    public var messagesByChat: [String: MessagesResponse] {
        get { lock.withLock { _messagesByChat } }
        set { lock.withLock { _messagesByChat = newValue } }
    }
    public var teamsResponse: TeamsResponse {
        get { lock.withLock { _teamsResponse } }
        set { lock.withLock { _teamsResponse = newValue } }
    }
    public var activityItems: [ActivityItem] {
        get { lock.withLock { _activityItems } }
        set { lock.withLock { _activityItems = newValue } }
    }
    public var failure: Error? {
        get { lock.withLock { _failure } }
        set { lock.withLock { _failure = newValue } }
    }
    public private(set) var sent: [(chatID: String, text: String)] {
        get { lock.withLock { _sent } }
        set { lock.withLock { _sent = newValue } }
    }
    public private(set) var seenPageTokens: [String?] {
        get { lock.withLock { _seenPageTokens } }
        set { lock.withLock { _seenPageTokens = newValue } }
    }
    public private(set) var seenLimits: [Int32] {
        get { lock.withLock { _seenLimits } }
        set { lock.withLock { _seenLimits = newValue } }
    }
    public private(set) var seenSearchQueries: [String] {
        get { lock.withLock { _seenSearchQueries } }
        set { lock.withLock { _seenSearchQueries = newValue } }
    }
    public private(set) var seenMentionsOnly: [Bool] {
        get { lock.withLock { _seenMentionsOnly } }
        set { lock.withLock { _seenMentionsOnly = newValue } }
    }
    public private(set) var seenFileQueries: [(query: String?, chatID: String?)] {
        get { lock.withLock { _seenFileQueries } }
        set { lock.withLock { _seenFileQueries = newValue } }
    }
    public private(set) var seenPresenceIDs: [String?] {
        get { lock.withLock { _seenPresenceIDs } }
        set { lock.withLock { _seenPresenceIDs = newValue } }
    }
    public private(set) var seenChatPageTokens: [String?] {
        get { lock.withLock { _seenChatPageTokens } }
        set { lock.withLock { _seenChatPageTokens = newValue } }
    }
    public private(set) var seenSearchFrom: [Int32] {
        get { lock.withLock { _seenSearchFrom } }
        set { lock.withLock { _seenSearchFrom = newValue } }
    }
    public private(set) var reacted: [(chatID: String, messageID: String, emoji: String, remove: Bool)] {
        get { lock.withLock { _reacted } }
        set { lock.withLock { _reacted = newValue } }
    }

    public init(
        chats: ChatsResponse = DemoData.chatsResponse(),
        messagesByChat: [String: MessagesResponse]? = nil,
        teams: TeamsResponse = DemoData.teamsResponse(),
        activity: [ActivityItem]? = nil
    ) {
        self._activityItems = activity ?? MockTeamsClient.demoActivity()
        self._chatsResponse = chats
        if let m = messagesByChat {
            self._messagesByChat = m
        } else {
            var d: [String: MessagesResponse] = [:]
            for c in chats.chats {
                d[c.chatId] = MessagesResponse(
                    ok: true, chat_id: c.chatId,
                    messages: DemoData.messages(for: c.chatId), page_token: nil)
            }
            self._messagesByChat = d
        }
        self._teamsResponse = teams
    }

    public func chats(limit: Int32, pageToken: String?) throws -> ChatsResponse {
        if let f = lock.withLock({ _failure }) { throw f }
        let resp = lock.withLock { () -> ChatsResponse in
            _seenLimits.append(limit)
            _seenChatPageTokens.append(pageToken)
            return ChatsResponse(
                ok: true,
                chats: Array(_chatsResponse.chats.prefix(Int(limit))),
                next_link: _chatsResponse.next_link)
        }
        // Single canned window (mirrors the fixture): request tokens are
        // recorded, the fixture's own next_link passes through like live.
        return resp
    }

    public func messages(chatID: String, limit: Int32, pageToken: String?) throws -> MessagesResponse {
        if let f = lock.withLock({ _failure }) { throw f }
        return lock.withLock { () -> MessagesResponse in
            _seenLimits.append(limit)
            _seenPageTokens.append(pageToken)
            if let m = _messagesByChat[chatID] {
                return MessagesResponse(
                    ok: true, chat_id: m.chat_id,
                    messages: Array(m.messages.prefix(Int(limit))), page_token: m.page_token)
            }
            return MessagesResponse(ok: true, chat_id: chatID, messages: [], page_token: nil)
        }
    }

    public func send(chatID: String, text: String) throws -> SendResponse {
        if let f = lock.withLock({ _failure }) { throw f }
        let n = lock.withLock { () -> Int in
            _sent.append((chatID: chatID, text: text))
            return _sent.count
        }
        return SendResponse(ok: true, chat_id: chatID, id: "srv-\(chatID)-\(n)")
    }

    public func react(chatID: String, messageID: String, emoji: String, remove: Bool) throws -> SendResponse {
        if let f = lock.withLock({ _failure }) { throw f }
        lock.withLock { _reacted.append((chatID: chatID, messageID: messageID, emoji: emoji, remove: remove)) }
        return SendResponse(ok: true, chat_id: chatID)
    }

    public func teams() throws -> TeamsResponse {
        if let f = lock.withLock({ _failure }) { throw f }
        return lock.withLock { _teamsResponse }
    }

    /// Canned feed: one mention, one reply, one reaction (mirrors the demo
    /// threads; `at` stamps are fixed so tests never depend on wall time).
    static func demoActivity() -> [ActivityItem] {
        [
            ActivityItem(
                kind: .mention, chatID: DemoData.richID, messageID: "rich-2",
                actor: "Tom Becker", chatName: "Design Sync",
                snippet: "Jordan Fox, thoughts on the empty states?",
                at: 1_758_732_000, reviewed: false),
            ActivityItem(
                kind: .reply, chatID: DemoData.avaID, messageID: "ava-3",
                actor: "Ava Lindqvist", chatName: "Ava Lindqvist",
                snippet: "Standup moved to 10 — see you there.",
                at: 1_758_731_000, reviewed: false),
            ActivityItem(
                kind: .reaction, chatID: DemoData.demoID, messageID: "m1",
                actor: "", chatName: "Design Sync",
                snippet: "Tom Becker reacted 👍",
                at: 1_758_730_000, reviewed: true),
        ]
    }

    public func searchMessages(query: String, limit: Int32, from: Int32) throws -> SearchResponse {
        if let f = lock.withLock({ _failure }) { throw f }
        lock.withLock {
            _seenSearchQueries.append(query)
            _seenLimits.append(limit)
            _seenSearchFrom.append(from)
        }
        let full = DemoData.messageSearchResponse(for: query)
        let start = min(Int(from), full.hits.count)
        let page = Array(full.hits.dropFirst(start).prefix(Int(limit)))
        let end = start + page.count
        let more = end < full.hits.count
        return SearchResponse(
            ok: true, query: query, from: Int(from), size: full.hits.count,
            total: full.hits.count, more: more, next_from: more ? end : nil,
            hits: page)
    }

    public func activity(limit: Int32, mentionsOnly: Bool) throws -> [ActivityItem] {
        if let f = lock.withLock({ _failure }) { throw f }
        let rows = lock.withLock { () -> [ActivityItem] in
            _seenLimits.append(limit)
            _seenMentionsOnly.append(mentionsOnly)
            return mentionsOnly ? _activityItems.filter { $0.kind == .mention } : _activityItems
        }
        return Array(rows.prefix(Int(limit)))
    }

    public func agenda(limit: Int32) throws -> MeetingsResponse {
        if let f = lock.withLock({ _failure }) { throw f }
        lock.withLock { _seenLimits.append(limit) }
        return MeetingsResponse(
            ok: true, meetings: Array(DemoData.meetings.prefix(Int(limit))))
    }

    public func files(query: String?, chatID: String?, limit: Int32) throws -> [SharedFile] {
        if let f = lock.withLock({ _failure }) { throw f }
        lock.withLock {
            _seenLimits.append(limit)
            _seenFileQueries.append((query: query, chatID: chatID))
        }
        let rows: [SharedFile]
        if let q = query, !q.isEmpty {
            rows = DemoData.fileSearchResponse(for: q).files
        } else if let c = chatID, !c.isEmpty {
            rows = DemoData.sharedFiles(for: c)
        } else {
            rows = DemoData.fileSearchResponse(for: "").files
        }
        return Array(rows.prefix(Int(limit)))
    }

    public func presence() throws -> PresenceResponse {
        if let f = lock.withLock({ _failure }) { throw f }
        lock.withLock { _seenPresenceIDs.append(nil) }
        return DemoData.ownPresence()
    }

    public func userPresence(id: String) throws -> UserPresenceResponse {
        if let f = lock.withLock({ _failure }) { throw f }
        lock.withLock { _seenPresenceIDs.append(id) }
        // Live takes user ids, so the mock looks up by user id too — never
        // by the chat-keyed fixture map.
        let byUserID = Dictionary(
            DemoData.peerPresence().values.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        if let p = byUserID[id] { return p }
        throw CoreCallError.failed("unknown user_id: \(id)")
    }

    public func catchUp(limit: Int32) throws -> CatchUpSummary {
        if let f = lock.withLock({ _failure }) { throw f }
        let (chats, byChat) = lock.withLock { () -> ([ChatItem], [String: MessagesResponse]) in
            _seenLimits.append(limit)
            return (Array(_chatsResponse.chats.prefix(Int(limit))), _messagesByChat)
        }
        return CatchUpSummary(chats: chats.map { c in
            let msgs = byChat[c.chatId]?.messages ?? []
            let last = msgs.last
            return CatchUpEntry(
                chatID: c.chatId, name: c.name, recentCount: msgs.count,
                latestSender: last?.sender, latestPreview: last?.content,
                latestTime: last?.timestamp)
        })
    }
}
