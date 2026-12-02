// SearchRecentsStore.swift — gap-g6g7 lane: sticky palette search memory.
//
// Persists the jump palette's Messages-scope memory in UserDefaults:
// the last 5 submitted queries (newest first), the scope chip, and the
// last query text. The palette restores scope + query on reopen and
// offers recents as one-tap rows under a blank query (with a Clear
// control). CallHistoryStore precedent (injectable defaults + keys).
import Foundation

/// Palette search memory: recents + sticky scope + last query.
///
/// Per-account keys (`init(defaults:accountID:)`, default keeps the
/// legacy keys): one profile's recents never surface in another's
/// palette. AppState recreates the store on account switch; demo stays
/// memory-only.
@MainActor
public final class SearchRecentsStore: ObservableObject {
    /// Newest first. Published so the palette's recents section updates.
    @Published public private(set) var recents: [String] = []
    /// Last scope chip ("chats" or "messages"; see `JumpPaletteScope`).
    @Published public private(set) var lastScope = "chats"
    /// Last non-blank query text (restored into the field on reopen).
    @Published public private(set) var lastQuery = ""

    public nonisolated static let recentsKey = "omSearchRecentsV1"
    public nonisolated static let scopeKey = "omSearchScopeV1"
    public nonisolated static let queryKey = "omSearchLastQueryV1"
    /// G7 accept: 5 persisted recent searches.
    public static let maxRecents = 5

    /// Per-account key for one profile (d1-accounts): the default
    /// profile keeps the legacy keys, so existing installs migrate
    /// untouched; any other account reads/writes only its own rows.
    /// Callers use `init(defaults:accountID:)` and recreate the store
    /// on account switch (AppState does).
    public static func recentsKey(for accountID: String) -> String {
        AccountProfile.key(recentsKey, for: accountID)
    }
    public static func scopeKey(for accountID: String) -> String {
        AccountProfile.key(scopeKey, for: accountID)
    }
    public static func queryKey(for accountID: String) -> String {
        AccountProfile.key(queryKey, for: accountID)
    }

    /// Backing defaults; nil = memory-only (demo: never the real recents).
    private let defaults: UserDefaults?
    private let recentsKey: String
    private let scopeKey: String
    private let queryKey: String

    public init(
        defaults: UserDefaults? = .standard,
        recentsKey: String = SearchRecentsStore.recentsKey,
        scopeKey: String = SearchRecentsStore.scopeKey,
        queryKey: String = SearchRecentsStore.queryKey
    ) {
        self.defaults = defaults
        self.recentsKey = recentsKey
        self.scopeKey = scopeKey
        self.queryKey = queryKey
        // Persisted rows are normalized exactly like live ones
        // (trimmed, blanks dropped, case-insensitive dedupe with the
        // newest casing kept, capped): a hand- or version-edited suite
        // loads to the same shape record() maintains.
        if let loaded = defaults?.stringArray(forKey: recentsKey) {
            var next: [String] = []
            for raw in loaded {
                let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !q.isEmpty,
                      !next.contains(where: { $0.caseInsensitiveCompare(q) == .orderedSame })
                else { continue }
                next.append(q)
                if next.count == Self.maxRecents { break }
            }
            recents = next
        }
        // Restored scope is validated like a live one (review-misc6: a
        // corrupt/foreign value used to stick itself as the chip).
        if let scope = defaults?.string(forKey: scopeKey),
           JumpPaletteScope(rawValue: scope) != nil
        {
            lastScope = scope
        }
        lastQuery = defaults?.string(forKey: queryKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// Per-account store (d1-accounts): keys namespaced to `accountID`
    /// (default keeps the legacy keys). Demo passes `defaults: nil`.
    public convenience init(
        defaults: UserDefaults?, accountID: String
    ) {
        self.init(
            defaults: defaults,
            recentsKey: Self.recentsKey(for: accountID),
            scopeKey: Self.scopeKey(for: accountID),
            queryKey: Self.queryKey(for: accountID))
    }

    /// Record a submitted query: trimmed, blank dropped, newest first,
    /// case-insensitive dedupe (newest casing wins), capped at 5.
    /// Also sticks it as the last query.
    public func record(_ query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        noteQuery(q)
        var next = [q]
        for r in recents where r.caseInsensitiveCompare(q) != .orderedSame {
            next.append(r)
        }
        recents = Array(next.prefix(Self.maxRecents))
        defaults?.set(recents, forKey: recentsKey)
    }

    /// Demo seed (in-memory stores only): canned recents, newest first.
    /// Refuses persistent stores (review-misc6): demo seeding wrote
    /// canned queries into the live shared recents.
    public func seedDemo(_ queries: [String]) {
        guard defaults == nil else { return }
        recents = Array(queries.prefix(Self.maxRecents))
    }

    /// Drop all recents (the palette's Clear control). Scope + last
    /// query are untouched.
    public func clearRecents() {
        recents = []
        defaults?.set([], forKey: recentsKey)
    }

    /// Stick the scope chip ("chats"/"messages"; anything else ignored).
    public func noteScope(_ scope: String) {
        guard scope == "chats" || scope == "messages" else { return }
        lastScope = scope
        defaults?.set(scope, forKey: scopeKey)
    }

    /// Stick the last query text (blank clears the restore).
    public func noteQuery(_ query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        lastQuery = q
        defaults?.set(q, forKey: queryKey)
    }
}
