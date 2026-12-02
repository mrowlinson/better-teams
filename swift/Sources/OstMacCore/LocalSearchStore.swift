// LocalSearchStore.swift — d2-archive lane: offline full-text message search.
//
// Mirrors MessageSearchStore's query/paging shape (hits/total/more,
// search/loadMore/retry/clear, pageSize 25) but indexes ChatMessages on-device
// and never touches the network: there is no searcher property and no
// RustCore reference anywhere in this file (offline by construction).
//
// Index persistence rides ArchiveCodec (same codec as archives, no second
// codec): magic "OMIX" | version UInt16 | codecID UInt32 | compLen UInt32 |
// uncompLen UInt32 | compBytes. Payload is sorted-keys JSON of the snapshot.
import Combine
import Foundation

/// One indexed document (archived or live — both index identically).
struct IndexedDoc: Codable, Sendable, Equatable {
    let chatID: String
    let teamID: String?
    let channelID: String?
    let messageID: String
    let sender: String
    let timestamp: String
    let content: String
}

struct SearchSnapshot: Codable, Sendable {
    var docs: [String: IndexedDoc] = [:]
    var postings: [String: [String]] = [:]
    /// Sorted vocabulary for prefix lookup (transient — rebuilt from
    /// postings, never persisted; the OMIX frame stays docs+postings).
    var vocab: [String] = []

    enum CodingKeys: String, CodingKey {
        case docs
        case postings
    }

    // MARK: - Pure index ops (run on any thread over a value snapshot)

    /// Merge messages in (re-indexing a doc replaces it). Returns the
    /// tokens that gained their first posting (vocab inserts).
    @discardableResult
    mutating func index(
        chatID: String, teamID: String? = nil, channelID: String? = nil,
        messages: [ChatMessage]
    ) -> Set<String> {
        var added: Set<String> = []
        for m in messages {
            let key = LocalSearchStore.docKey(chatID: chatID, messageID: m.id)
            // Tombstones never index: a delete unlinks any prior doc
            // for this key instead of filing the placeholder text.
            if m.deleted {
                removeDoc(chatID: chatID, messageID: m.id)
                continue
            }
            // Re-index: unlink the old doc's postings first so an edited
            // message neither duplicates keys nor stays findable by stale words.
            if let old = docs[key] {
                for tok in Set(LocalSearchStore.tokenize("\(old.sender) \(old.content)")) {
                    postings[tok]?.removeAll(where: { $0 == key })
                    if postings[tok]?.isEmpty == true {
                        postings.removeValue(forKey: tok)
                        removeVocabToken(tok)
                    }
                }
            }
            docs[key] = IndexedDoc(
                chatID: chatID, teamID: teamID, channelID: channelID,
                messageID: m.id, sender: m.sender,
                timestamp: m.timestamp, content: m.content)
            var seen = Set<String>()
            for tok in LocalSearchStore.tokenize("\(m.sender) \(m.content)") {
                guard seen.insert(tok).inserted else { continue }
                if postings[tok] == nil { added.insert(tok) }
                postings[tok, default: []].append(key)
            }
        }
        for tok in added { insertVocabToken(tok) }
        return added
    }

    /// Drop one doc, unlinking only its own terms (never a full
    /// postings walk). Unknown keys are no-ops.
    @discardableResult
    mutating func removeDoc(chatID: String, messageID: String) -> Bool {
        let key = LocalSearchStore.docKey(chatID: chatID, messageID: messageID)
        guard let old = docs.removeValue(forKey: key) else { return false }
        for tok in Set(LocalSearchStore.tokenize("\(old.sender) \(old.content)")) {
            postings[tok]?.removeAll(where: { $0 == key })
            if postings[tok]?.isEmpty == true {
                postings.removeValue(forKey: tok)
                removeVocabToken(tok)
            }
        }
        return true
    }

    /// Fold another snapshot in (rebuild threads commit per thread).
    mutating func merge(_ other: SearchSnapshot) {
        for (key, doc) in other.docs { docs[key] = doc }
        for (tok, keys) in other.postings { postings[tok, default: []].append(contentsOf: keys) }
        for tok in other.vocab { insertVocabToken(tok) }
    }

    /// Rebuild the transient vocab from postings (load/removeAll/bulk).
    mutating func rebuildVocab() {
        vocab = postings.keys.sorted()
    }

    /// First index with `vocab[i] >= target` (binary insertion point).
    nonisolated static func vocabInsertionIndex(_ vocab: [String], _ target: String) -> Int {
        var lo = 0
        var hi = vocab.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if vocab[mid] < target { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    mutating func insertVocabToken(_ tok: String) {
        let i = Self.vocabInsertionIndex(vocab, tok)
        guard i >= vocab.count || vocab[i] != tok else { return }
        vocab.insert(tok, at: i)
    }

    mutating func removeVocabToken(_ tok: String) {
        let i = Self.vocabInsertionIndex(vocab, tok)
        guard i < vocab.count, vocab[i] == tok else { return }
        vocab.remove(at: i)
    }
}

public enum LocalSearchError: Error, Equatable, Sendable {
    case io(String)
    case badMagic
    case badVersion(UInt16)
    case corrupt(String)
    case codec(ArchiveCodecError)
}

/// D11: index-load bounds, validated BEFORE the whole file is read and
/// before the declared snapshot size reaches the allocator.
public struct SearchIndexLimits: Sendable, Equatable {
    public var maxFileBytes: Int
    public var maxSnapshotBytes: Int

    public static let `default` = SearchIndexLimits(
        maxFileBytes: 256 * 1024 * 1024,
        maxSnapshotBytes: 128 * 1024 * 1024)

    public init(
        maxFileBytes: Int = SearchIndexLimits.default.maxFileBytes,
        maxSnapshotBytes: Int = SearchIndexLimits.default.maxSnapshotBytes
    ) {
        self.maxFileBytes = maxFileBytes
        self.maxSnapshotBytes = maxSnapshotBytes
    }
}

/// Offline message search over locally indexed threads.
@MainActor
public final class LocalSearchStore: ObservableObject {
    /// Ranked hits for the last submitted query (current page window).
    @Published public private(set) var hits: [SearchHit] = []
    /// Local search is synchronous; kept for MessageSearchStore parity.
    @Published public private(set) var isSearching = false
    /// Last failure (nil when clear). Local failures are rare (bad persist).
    @Published public private(set) var error: String?
    /// Total matches across all pages, when a query is active.
    @Published public private(set) var total: Int?
    /// True while another page exists.
    @Published public private(set) var more = false
    /// Cursor for the next page; nil = exhausted.
    public private(set) var nextFrom: Int?
    /// Last submitted query (trimmed; retry re-runs it).
    public private(set) var lastQuery = ""
    /// Wall ms of the last synchronous query run (gap-g6g7: the
    /// airplane-mode <200ms accept reads this; nil before any query).
    @Published public private(set) var lastQueryMs: Double?
    /// Chat/channel id → display name for `in:` matching (SHORTCUTS-R2;
    /// nil = ids only). Set by AppState alongside the store.
    public var chatName: ((String) -> String?)?
    /// Thread unread answer for `/unread` (SHORTCUTS-R2; nil = no thread
    /// is unread). Set by AppState alongside the store.
    public var isUnread: ((String) -> Bool)?
    /// Thread unread answer for `/unread` (SHORTCUTS-R2; nil = no thread
    /// is unread). Set by AppState alongside the store.

    /// Page size matches server search so callers can swap stores.
    public nonisolated static let pageSize: Int32 = 25
    /// Preview length for locally built hits.
    public nonisolated static let previewLength = 120

    static let magic = Data([0x4F, 0x4D, 0x49, 0x58]) // "OMIX"
    static let persistVersion: UInt16 = 1

    private var snapshot = SearchSnapshot()
    /// Ranked doc keys for the active query (paging slices this).
    private var rankedKeys: [String] = []
    /// True while the in-memory index differs from the last save
    /// (exit-flush and debounced saves consult this — clean snapshots
    /// never pay for an encode).
    public private(set) var hasUnsavedChanges = false
    /// Mutation stamp: a save only clears the dirty bit when nothing
    /// mutated since its snapshot was captured.
    private var mutationCount = 0

    public init() {}

    /// Documents currently indexed.
    public var docCount: Int { snapshot.docs.count }

    /// Posting-list length for one token (tests: re-index must not duplicate).
    func snapshotPostingCount(for token: String) -> Int {
        snapshot.postings[token]?.count ?? 0
    }

    // MARK: - Tokenize

    /// Lowercase alphanumeric tokens. Non-ASCII letters split (western
    /// corpora; CJK n-grams explicitly out of scope for this lane).
    public nonisolated static func tokenize(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    // MARK: - Index

    nonisolated static func docKey(chatID: String, messageID: String) -> String {
        "\(chatID)\n\(messageID)"
    }

    /// Merge messages into the index (re-indexing a doc replaces it).
    /// Archived (decoded) and live messages index identically. One
    /// rerun per batch (never per doc), preserving the loaded window.
    public func index(
        chatID: String, teamID: String? = nil, channelID: String? = nil,
        messages: [ChatMessage]
    ) {
        guard !messages.isEmpty else { return }
        snapshot.index(chatID: chatID, teamID: teamID, channelID: channelID, messages: messages)
        hasUnsavedChanges = true
        mutationCount += 1
        rerunQuery()
    }

    /// Drop one doc (local delete), unlinking only its own terms;
    /// unknown keys are a no-op. One rerun, preserving the window.
    public func remove(chatID: String, messageID: String) {
        guard snapshot.removeDoc(chatID: chatID, messageID: messageID) else { return }
        hasUnsavedChanges = true
        mutationCount += 1
        rerunQuery()
    }

    /// DEMOLEAK: drop docs an old demo run indexed into the account's
    /// real index (demo fixture chat/message ids). Returns the count;
    /// the next regular save persists the clean index.
    @discardableResult
    public func removeFixtureDocs() -> Int {
        let bad = Set(snapshot.docs.compactMap { key, doc in
            DemoFixture.isFixtureID(doc.chatID) || DemoFixture.isFixtureID(doc.messageID) ? key : nil
        })
        guard !bad.isEmpty else { return 0 }
        for key in bad { snapshot.docs.removeValue(forKey: key) }
        for (tok, keys) in snapshot.postings {
            let kept = keys.filter { !bad.contains($0) }
            if kept.isEmpty {
                snapshot.postings.removeValue(forKey: tok)
            } else if kept.count != keys.count {
                snapshot.postings[tok] = kept
            }
        }
        // Bulk unlink: rebuild the transient vocab once (per-doc
        // maintenance would re-sort per removal).
        snapshot.rebuildVocab()
        hasUnsavedChanges = true
        mutationCount += 1
        rerunQuery()
        return bad.count
    }

    // MARK: - Query (MessageSearchStore shape)

    /// Fresh search; replaces hits. Blank queries clear without indexing work.
    /// Multi-term queries AND; each term prefix-matches indexed tokens.
    public func search(query: String) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        isSearching = true
        error = nil
        defer { isSearching = false }
        guard !q.isEmpty else {
            clear()
            return
        }
        lastQuery = q
        runQuery(q)
    }

    /// Ranked full match list for `query` (no paging). Pure over the index.
    func allMatches(for query: String) -> [String] {
        let terms = Self.tokenize(query)
        guard !terms.isEmpty else { return [] }
        // Candidate keys per term (exact postings + sorted-prefix
        // vocabulary range — never a full postings scan), then AND.
        var perTerm: [Set<String>] = []
        perTerm.reserveCapacity(terms.count)
        for term in terms {
            var keys = Set<String>()
            if let exact = snapshot.postings[term] { keys.formUnion(exact) }
            var i = SearchSnapshot.vocabInsertionIndex(snapshot.vocab, term)
            while i < snapshot.vocab.count, snapshot.vocab[i].hasPrefix(term) {
                if let list = snapshot.postings[snapshot.vocab[i]] { keys.formUnion(list) }
                i += 1
            }
            if keys.isEmpty { return [] } // one term unmatched => AND is empty
            perTerm.append(keys)
        }
        var joint = perTerm[0]
        for s in perTerm.dropFirst() { joint.formIntersection(s) }
        if joint.isEmpty { return [] }
        // Rank: exact-token hits beat prefix hits; then newest first.
        // Tokens, scores AND timestamps are computed once per doc into
        // one row array — the comparator only orders precomputed rows
        // (no retokenize, no per-comparison dictionary lookups).
        var rows: [(key: String, score: Int, ts: String)] = []
        rows.reserveCapacity(joint.count)
        for key in joint {
            guard let doc = snapshot.docs[key] else { continue }
            let toks = Set(Self.tokenize("\(doc.sender) \(doc.content)"))
            var s = 0
            for term in terms {
                s += toks.contains(term) ? 2 : 1
            }
            rows.append((key, s, doc.timestamp))
        }
        return rows.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.ts != $1.ts { return $0.ts > $1.ts }
            return $0.key < $1.key
        }.map(\.key)
    }

    /// Every indexed message of one conversation matching `query`,
    /// newest first, not paged (⌘F find in a conversation, UI-SPEC §5.5).
    /// Case- and diacritic-insensitive ("the" finds "The", "cafe" finds
    /// "Café"); each term prefix-matches a word, terms AND. Scoped here,
    /// not by filtering a global window afterwards: a common word fills
    /// the first 25 global hits with other chats and drops this one's.
    public func hits(matching query: String, inChat chatID: String) -> [SearchHit] {
        let parsed = MessageSearchQuery.parse(query)
        let terms = Self.tokenize(parsed.text).map(Self.fold)
        guard (!terms.isEmpty || parsed.hasFilters), !chatID.isEmpty else { return [] }
        let prefix = Self.docKey(chatID: chatID, messageID: "")
        return snapshot.docs
            .filter { key, doc in
                guard key.hasPrefix(prefix) else { return false }
                let words = Self.tokenize("\(doc.sender) \(doc.content)").map(Self.fold)
                guard terms.allSatisfy({ t in words.contains { $0.hasPrefix(t) } }) else { return false }
                // Operators narrow the ⌘F window too (`/saved` never
                // matches the index — MessageSearchStore serves those).
                if parsed.slash == .saved { return false }
                return parsed.matches(
                    sender: doc.sender, chatID: doc.chatID,
                    channelID: doc.channelID, teamID: doc.teamID,
                    timestamp: doc.timestamp, chatName: chatName,
                    isUnread: isUnread)
            }
            .sorted { a, b in
                a.value.timestamp != b.value.timestamp ? a.value.timestamp > b.value.timestamp : a.key < b.key
            }
            .compactMap { hit(for: $0.key) }
    }

    nonisolated static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private func runQuery(_ query: String) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let parsed = MessageSearchQuery.parse(query)
        let base: [String]
        if parsed.text.isEmpty {
            // Operators/slash alone scan the whole index, newest first
            // (allMatches needs at least one text term).
            base = snapshot.docs.sorted {
                $0.value.timestamp != $1.value.timestamp
                    ? $0.value.timestamp > $1.value.timestamp : $0.key < $1.key
            }.map(\.key)
        } else {
            base = allMatches(for: parsed.text)
        }
        rankedKeys = base.filter { key in
            guard let doc = snapshot.docs[key] else { return false }
            // `/saved` never matches the on-device index:
            // MessageSearchStore serves those rows from the saved list.
            if parsed.slash == .saved { return false }
            return parsed.matches(
                sender: doc.sender, chatID: doc.chatID,
                channelID: doc.channelID, teamID: doc.teamID,
                timestamp: doc.timestamp, chatName: chatName,
                isUnread: isUnread)
        }
        total = rankedKeys.count
        applyWindow(from: 0)
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        lastQueryMs = ms
        print(String(
            format: "[local-search] %d hits in %.1fms (docs %d)",
            rankedKeys.count, ms, snapshot.docs.count))
    }

    private func applyWindow(from: Int) {
        let size = Int(Self.pageSize)
        let page = Array(rankedKeys.dropFirst(from).prefix(size))
        hits = page.compactMap(hit(for:))
        let consumed = from + page.count
        if consumed < rankedKeys.count {
            more = true
            nextFrom = consumed
        } else {
            more = false
            nextFrom = nil
        }
    }

    private func hit(for key: String) -> SearchHit? {
        guard let doc = snapshot.docs[key] else { return nil }
        return SearchHit(
            messageID: doc.messageID, chatID: doc.chatID,
            teamID: doc.teamID, channelID: doc.channelID,
            sender: doc.sender, timestamp: doc.timestamp,
            preview: String(doc.content.prefix(Self.previewLength)))
    }

    /// True while the next page exists and no search is running.
    public var canLoadMore: Bool {
        more && nextFrom != nil && !isSearching
    }

    /// Append the next page. No-op without a cursor.
    public func loadMore() async {
        guard canLoadMore, let cursor = nextFrom else { return }
        let size = Int(Self.pageSize)
        let page = Array(rankedKeys.dropFirst(cursor).prefix(size))
            .compactMap { hit(for: $0) }
        hits = MessageSearchStore.merged(hits, page)
        let consumed = cursor + page.count
        if consumed < rankedKeys.count {
            more = true
            nextFrom = consumed
        } else {
            more = false
            nextFrom = nil
        }
    }

    /// Re-run the last query. No-op without one.
    public func retry() {
        guard !lastQuery.isEmpty else { return }
        Task { await search(query: lastQuery) }
    }

    /// Drop the query + hits (index itself is untouched).
    public func clear() {
        hits = []
        isSearching = false
        error = nil
        total = nil
        more = false
        nextFrom = nil
        lastQuery = ""
        rankedKeys = []
    }

    // MARK: - Persistence (ArchiveCodec, single frame)

    /// `<appSupport>/<AppIdentity.name>/search-index[.acct].omix`
    /// (gap-g6g7: the relaunch-persist path; nil only when appSupport
    /// is missing). Per-account files (default keeps the legacy name)
    /// so one account's threads never surface in another's search.
    public nonisolated static func defaultIndexURL(
        for accountID: String = AccountProfile.defaultID
    ) -> URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        return indexURL(base: base, for: accountID)
    }

    /// `defaultIndexURL` over an explicit base (msg-b07 B13: the search
    /// index leaf moved to the digest mapping with the dirs; moves the
    /// legacy leaf onto the new one when the new file is absent).
    /// The caller supplies the base so tests stay on scratch.
    nonisolated static func indexURL(
        base: URL, for accountID: String, fileManager: FileManager = .default
    ) -> URL {
        let container = base.appendingPathComponent(AppIdentity.name, isDirectory: true)
        if accountID == AccountProfile.defaultID {
            return container.appendingPathComponent("search-index.omix", isDirectory: false)
        }
        let fresh = container.appendingPathComponent(
            "search-index.\(AccountProfile.sanitized(accountID)).omix", isDirectory: false)
        let legacy = container.appendingPathComponent(
            "search-index.\(AccountProfile.legacySanitized(accountID)).omix", isDirectory: false)
        if legacy.standardizedFileURL != fresh.standardizedFileURL,
           !fileManager.fileExists(atPath: fresh.path),
           fileManager.fileExists(atPath: legacy.path)
        {
            try? fileManager.moveItem(at: legacy, to: fresh)
        }
        return fresh
    }

    /// Load the default index when present; a missing file resets to
    /// the empty index (a reused store must never keep the previous
    /// account's docs when the new account has no file); corrupt file
    /// = thrown for Diagnostics surfacing. Read + decode run off the
    /// caller's thread.
    public func loadDefault(for accountID: String = AccountProfile.defaultID) async throws {
        guard let url = Self.defaultIndexURL(for: accountID) else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            snapshot = SearchSnapshot()
            hasUnsavedChanges = false
            clear()
            return
        }
        try await load(from: url)
    }

    /// Save to the default index path (creating the dir as needed).
    /// Encode + compress + write run off the caller's thread.
    public func saveDefault(for accountID: String = AccountProfile.defaultID) async throws {
        guard let url = Self.defaultIndexURL(for: accountID) else { return }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await save(to: url)
    }

    /// Synchronous exit-flush to the default path (termination only —
    /// the debounced async save may never run before quit). Skips clean
    /// snapshots (no encode on the way out) and never conjures an index
    /// file for an empty store.
    public func flushDefault(for accountID: String = AccountProfile.defaultID) throws {
        guard hasUnsavedChanges else { return }
        guard let url = Self.defaultIndexURL(for: accountID) else { return }
        guard FileManager.default.fileExists(atPath: url.path) || !snapshot.docs.isEmpty else { return }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try flush(to: url)
    }

    /// Drop the whole index + query state (account switch re-points at
    /// another account's file; the store identity is stable).
    public func removeAll() {
        snapshot = SearchSnapshot()
        hasUnsavedChanges = true
        mutationCount += 1
        clear()
    }

    // MARK: - Rebuild (Settings ▸ Advanced ▸ Rebuild Index)

    /// One chat's or channel's locally stored messages (a rebuild source).
    public struct CachedThread: Sendable, Equatable {
        public let chatID: String
        public let teamID: String?
        public let channelID: String?
        public var messages: [ChatMessage]

        public init(chatID: String, teamID: String? = nil, channelID: String? = nil, messages: [ChatMessage]) {
            self.chatID = chatID
            self.teamID = teamID
            self.channelID = channelID
            self.messages = messages
        }
    }

    /// Every indexed doc, grouped per chat (sorted by chat id; messages
    /// by timestamp) — the on-device message store a rebuild walks.
    public func cachedThreads() -> [CachedThread] {
        var byChat: [String: [IndexedDoc]] = [:]
        for d in snapshot.docs.values { byChat[d.chatID, default: []].append(d) }
        return byChat.keys.sorted().map { chatID in
            let docs = byChat[chatID, default: []].sorted {
                ($0.timestamp, $0.messageID) < ($1.timestamp, $1.messageID)
            }
            return CachedThread(
                chatID: chatID, teamID: docs.first?.teamID, channelID: docs.first?.channelID,
                messages: docs.map {
                    ChatMessage(id: $0.messageID, sender: $0.sender, timestamp: $0.timestamp, content: $0.content)
                })
        }
    }

    /// Fold one off-main-built partial snapshot in (rebuild threads
    /// commit per thread; the vocab merges with them).
    func mergeSnapshot(_ other: SearchSnapshot) {
        snapshot.merge(other)
    }

    /// Take `other`'s index wholesale (a finished rebuild commits one
    /// complete version, never partial deltas); an active query
    /// re-runs against it, preserving the loaded window.
    public func adopt(_ other: LocalSearchStore) {
        snapshot = other.snapshot
        hasUnsavedChanges = true
        mutationCount += 1
        rerunQuery()
    }

    /// Re-run the active query after an index delta (no-op without
    /// one), preserving the loaded window: newly indexed messages must
    /// not yank page 3 back to page 1. `rankedKeys` refreshes fully;
    /// only the displayed slice is restored.
    private func rerunQuery() {
        guard !lastQuery.isEmpty else {
            rankedKeys = []
            return
        }
        let shown = hits.count
        runQuery(lastQuery)
        guard shown > hits.count else { return }
        let page = Array(rankedKeys.prefix(shown)).compactMap { hit(for: $0) }
        hits = page
        if page.count < rankedKeys.count {
            more = true
            nextFrom = page.count
        } else {
            more = false
            nextFrom = nil
        }
    }

    /// Pure OMIX frame builder (JSON encode + compress + framing):
    /// runs on any thread over an immutable snapshot value. Enforces
    /// the write-side limits the reader checks, so a save can never
    /// produce a file its own loader rejects — and the UInt32 frame
    /// fields can never trap on oversized snapshots.
    nonisolated static func framedData(
        for snapshot: SearchSnapshot, limits: SearchIndexLimits = .default
    ) throws -> Data {
        let codec = ArchiveCodec.resolve(ArchiveCodec.defaultCodec)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plain: Data
        do {
            plain = try encoder.encode(snapshot)
        } catch {
            throw LocalSearchError.io("encode snapshot: \(error)")
        }
        guard plain.count <= limits.maxSnapshotBytes else {
            throw LocalSearchError.corrupt(
                "snapshot size \(plain.count) exceeds limit \(limits.maxSnapshotBytes)")
        }
        let comp: Data
        do {
            comp = try ArchiveCodec.encode(plain, codec: codec)
        } catch let e as ArchiveCodecError {
            throw LocalSearchError.codec(e)
        }
        guard 18 + comp.count <= limits.maxFileBytes else {
            throw LocalSearchError.corrupt(
                "index size \(18 + comp.count) exceeds limit \(limits.maxFileBytes)")
        }
        guard comp.count <= Int(UInt32.max), plain.count <= Int(UInt32.max) else {
            throw LocalSearchError.corrupt("snapshot too large for OMIX frame")
        }
        var out = Data()
        out.append(Self.magic)
        ArchiveIO.putU16(Self.persistVersion, into: &out)
        ArchiveIO.putU32(codec.rawValue, into: &out)
        ArchiveIO.putU32(UInt32(comp.count), into: &out)
        ArchiveIO.putU32(UInt32(plain.count), into: &out)
        out.append(comp)
        return out
    }

    /// Write the index snapshot to `url` (overwritten). The snapshot is
    /// captured by value up front; encode + compress + write run off the
    /// caller's thread (never the MainActor).
    public func save(to url: URL) async throws {
        let snap = snapshot
        let mark = mutationCount
        let data = try await Task.blocking { try Self.framedData(for: snap) }.value
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw LocalSearchError.io("write \(url.path): \(error)")
        }
        if mutationCount == mark { hasUnsavedChanges = false }
    }

    /// Synchronous exit-flush path (termination only — the debounced
    /// async save may never run before quit): encode + write inline.
    /// Everything else uses the async save.
    public func flush(to url: URL) throws {
        try Self.framedData(for: snapshot).write(to: url, options: .atomic)
        hasUnsavedChanges = false
    }

    /// Replace the index with the snapshot at `url`.
    public func load(from url: URL) async throws {
        try await load(from: url, limits: .default)
    }

    /// Replace the index with the snapshot at `url` under explicit bounds.
    /// The file size is checked via attributes BEFORE the file is read, and
    /// the declared snapshot size BEFORE it reaches the allocator. Read +
    /// decode run off the caller's thread; the snapshot swaps in on it.
    public func load(from url: URL, limits: SearchIndexLimits) async throws {
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard fileSize >= 18 else {
            // Too small to hold a header: surface the precise failure below.
            if fileSize == 0, !FileManager.default.fileExists(atPath: url.path) {
                throw LocalSearchError.io("read \(url.path): missing file")
            }
            throw LocalSearchError.badMagic
        }
        guard fileSize <= limits.maxFileBytes else {
            throw LocalSearchError.corrupt("index size \(fileSize) exceeds limit \(limits.maxFileBytes)")
        }
        let snap = try await Task.blocking {
            try Self.decodedSnapshot(from: url, limits: limits)
        }.value
        snapshot = snap
        snapshot.rebuildVocab()
        hasUnsavedChanges = false
        clear()
    }

    /// Pure snapshot reader (any thread): bounds-checked file read +
    /// frame validation + decode. The post-read size recheck closes the
    /// stat-then-read race (a file grown past the limit after the
    /// attributes check is rejected, not decoded).
    nonisolated static func decodedSnapshot(from url: URL, limits: SearchIndexLimits) throws -> SearchSnapshot {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw LocalSearchError.io("read \(url.path): \(error)")
        }
        guard data.count <= limits.maxFileBytes else {
            throw LocalSearchError.corrupt("index size \(data.count) exceeds limit \(limits.maxFileBytes)")
        }
        guard data.count >= 18, data.prefix(4) == Self.magic else {
            throw LocalSearchError.badMagic
        }
        let ver = ArchiveIO.getU16(data, at: 4)
        guard ver == Self.persistVersion else { throw LocalSearchError.badVersion(ver) }
        let codecRaw = ArchiveIO.getU32(data, at: 6)
        let compLen = Int(ArchiveIO.getU32(data, at: 10))
        let uncompLen = Int(ArchiveIO.getU32(data, at: 14))
        guard let codec = ArchiveCodecID(rawValue: codecRaw) else {
            throw LocalSearchError.corrupt("unknown codec 0x\(String(codecRaw, radix: 16))")
        }
        guard uncompLen <= limits.maxSnapshotBytes else {
            throw LocalSearchError.corrupt("snapshot size \(uncompLen) exceeds limit \(limits.maxSnapshotBytes)")
        }
        guard data.count == 18 + compLen else {
            throw LocalSearchError.corrupt("size \(data.count), expected \(18 + compLen)")
        }
        let plain: Data
        do {
            plain = try ArchiveCodec.decode(data[18...], codec: codec, expectedSize: uncompLen)
        } catch let e as ArchiveCodecError {
            throw LocalSearchError.codec(e)
        }
        do {
            return try JSONDecoder().decode(SearchSnapshot.self, from: plain)
        } catch {
            throw LocalSearchError.corrupt("bad snapshot JSON: \(error)")
        }
    }
}
