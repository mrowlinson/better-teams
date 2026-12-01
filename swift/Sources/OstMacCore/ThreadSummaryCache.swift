// ThreadSummaryCache.swift — d1-summaries lane: memory-only per-thread
// summary cache for the on-device provider.
//
// Key = account + chatID + newest-message id + count + content
// fingerprint (id + sender + timestamp + content + edited + deleted
// per message). Any new message, edit, attribution, or flag flip
// changes the key (miss); an account or chat switch misses (effective
// reset, no explicit clear needed). A bare flag flip with identical
// text must still miss — otherwise a deleted message replays its
// pre-delete summary.
// Cloud/CLI providers never consult this cache (out of scope).
public struct ThreadSummaryCache: Sendable {
    /// Max threads remembered; oldest evicted first (LRU).
    public static let capacity = 20

    public struct Key: Equatable, Sendable {
        public let accountID: String?
        public let chatID: String?
        public let count: Int
        public let newestID: String?
        public let fingerprint: Int
    }

    /// MRU last.
    private var entries: [(key: Key, text: String)] = []

    public init() {}

    public static func key(
        accountID: String? = nil, chatID: String?, messages: [ChatMessage]
    ) -> Key {
        var hasher = Hasher()
        for m in messages {
            hasher.combine(m.id)
            hasher.combine(m.sender)
            hasher.combine(m.timestamp)
            hasher.combine(m.content)
            hasher.combine(m.edited)
            hasher.combine(m.deleted)
        }
        return Key(
            accountID: accountID, chatID: chatID, count: messages.count,
            newestID: messages.last?.id, fingerprint: hasher.finalize())
    }

    /// Cached text for an unchanged thread, else nil. Hits refresh LRU.
    public mutating func lookup(
        accountID: String? = nil, chatID: String?, messages: [ChatMessage]
    ) -> String? {
        let k = Self.key(accountID: accountID, chatID: chatID, messages: messages)
        guard let i = entries.firstIndex(where: { $0.key == k }) else { return nil }
        let hit = entries.remove(at: i)
        entries.append(hit)
        return hit.text
    }

    public mutating func store(
        accountID: String? = nil, chatID: String?, messages: [ChatMessage], text: String
    ) {
        let k = Self.key(accountID: accountID, chatID: chatID, messages: messages)
        entries.removeAll(where: { $0.key == k })
        entries.append((key: k, text: text))
        while entries.count > Self.capacity {
            entries.removeFirst()
        }
    }

    public mutating func reset() {
        entries.removeAll()
    }
}
