// CatchUpTags.swift — CATCHTABS lane: Teams tag mentions (@tag) that
// include the signed-in user.
//
// The Graph tag walk (`ownerTagNames`: /me/joinedTeams, /teams/{id}/tags,
// /teams/{id}/tags/{tagId}/members) stays as a pure, injectable helper
// but production never runs it: the Teams web token lacks TeamworkTag.Read
// (live 403, GRAPHSWEEP). `load` reads the user's tags from the Teams CSA
// service instead (`ostmac_catchup_tags`, §GRAPH2). That read is wired
// but not yet proven live (needs a signed-in run), so every failure
// comes back as a `Failure` the Catch Up window shows with a Retry --
// never as an empty tag set.
import Foundation

public enum CatchUpTags {
    public static let maxTeams = 25
    public static let maxTagsPerTeam = 50
    public static let cacheTTL: TimeInterval = 24 * 3600
    static let cacheKey = "catchup.tags.cache"

    /// One normalization for every tag-name comparison: surrounding
    /// whitespace (including newlines) trimmed, then lowercased. All
    /// three tag-name sites — the Graph walk, the cached set, and the
    /// mention matcher — route through this, so a name never matches
    /// in one place and misses in another.
    public static func normalize(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// One fetched tag with its identity: names alone cannot tell two
    /// teams' same-named tags apart, so the walk keeps every
    /// (team, tag) record. Mention payloads carry no team scope, so
    /// matching still compares normalized names — but the fetched SET
    /// never conflates records: two teams' "social" stay two records.
    public struct OwnerTag: Hashable, Sendable {
        public let teamID: String
        public let tagID: String
        public let name: String
    }

    /// A tag mention names one of the user's tags. One classification:
    /// a mention carrying a person MRI (`8:orgid:{oid}`) is a person
    /// mention, never a tag; anything else typed `tag`/`tagmention`
    /// (or untyped, as mined from markup) classifies by its normalized
    /// name. (Mention payloads carry no team scope, so same-named tags
    /// from different teams match identically — by design, not by
    /// conflation: the fetched records keep their identities.)
    public static func mentionsTag(_ mentions: [Mention], ownerTags: Set<String>) -> Bool {
        guard !ownerTags.isEmpty else { return false }
        let want = Set(ownerTags.map(normalize))
        for m in mentions {
            if let mri = m.mri, !mri.isEmpty, Mri.oid(from: mri) != nil { continue }
            let t = m.mentionType?.lowercased() ?? ""
            if !t.isEmpty, t != "tag", t != "tagmention" { continue }
            let n = normalize(Mentions.bareName(m.displayName))
            if !n.isEmpty, want.contains(n) { return true }
        }
        return false
    }

    // MARK: Graph payloads

    struct TeamsPayload: Decodable {
        struct Team: Decodable { let id: String }
        let value: [Team]
    }

    struct TagsPayload: Decodable {
        struct Tag: Decodable {
            let id: String
            let displayName: String?
        }
        let value: [Tag]
    }

    struct MembersPayload: Decodable {
        struct Member: Decodable { let userId: String? }
        let value: [Member]
    }

    /// Identity-carrying records of the tags whose members include
    /// `userID` (the Graph /me id). `get` performs one read-only Graph
    /// GET for a path (tests pass a fixture reader). Nil when the team
    /// list itself can't be read (nothing is cached).
    static func ownerTagRecords(userID: String, get: (String) throws -> Data) -> Set<OwnerTag>? {
        let me = normalize(userID)
        guard !me.isEmpty,
              let teams = try? JSONDecoder().decode(TeamsPayload.self, from: get("/me/joinedTeams?$select=id"))
        else { return nil }
        var records = Set<OwnerTag>()
        for team in teams.value.prefix(maxTeams) {
            guard let tags = try? JSONDecoder().decode(TagsPayload.self, from: get("/teams/\(team.id)/tags")) else { continue }
            for tag in tags.value.prefix(maxTagsPerTeam) {
                guard let rawName = tag.displayName,
                      !normalize(rawName).isEmpty,
                      let members = try? JSONDecoder().decode(
                          MembersPayload.self, from: get("/teams/\(team.id)/tags/\(tag.id)/members"))
                else { continue }
                if members.value.contains(where: { $0.userId.map(normalize) == me }) {
                    records.insert(OwnerTag(teamID: team.id, tagID: tag.id, name: normalize(rawName)))
                }
            }
        }
        return records
    }

    /// Normalized names of the user's tags (matcher input). Identity
    /// lives in `ownerTagRecords`; this is the name projection.
    static func ownerTagNames(userID: String, get: (String) throws -> Data) -> Set<String>? {
        ownerTagRecords(userID: userID, get: get).map { Set($0.map(\.name)) }
    }

    /// Graph object id from an owner MRI (`8:orgid:{oid}`), via the one
    /// MRI parser (prefix-anchored, charset-checked — never a substring
    /// search, so a display name carrying `8:orgid:` can't spoof it).
    public static func userID(fromMRI mri: String?) -> String? {
        guard let mri else { return nil }
        return Mri.oid(from: mri)
    }

    // MARK: Cache

    struct Cached: Codable {
        var userID: String
        var names: [String]
        var fetched: Date
    }

    /// Per-user cache slot: account A's names never sit in (or leak
    /// from) account B's slot. The legacy global `cacheKey` slot is
    /// removed on store so a stale cross-account entry can't linger.
    public static func key(for userID: String) -> String { "\(cacheKey).\(userID)" }

    public static func cached(userID: String, defaults: UserDefaults, now: Date = Date()) -> Set<String>? {
        guard let data = defaults.data(forKey: key(for: userID)),
              let c = try? JSONDecoder().decode(Cached.self, from: data),
              c.userID == userID
        else { return nil }
        // A future-dated stamp (clock skew, restored backup) is not
        // "fresh": it must not pass as a cache hit.
        let age = now.timeIntervalSince(c.fetched)
        guard age >= 0, age < cacheTTL else { return nil }
        // Stored names predate the single normalization; re-normalize
        // on read so old entries compare like new ones.
        return Set(c.names.map(normalize))
    }

    static func store(_ names: Set<String>, userID: String, defaults: UserDefaults = .standard, now: Date = Date()) {
        let c = Cached(userID: userID, names: names.map(normalize).sorted(), fetched: now)
        if let data = try? JSONEncoder().encode(c) {
            defaults.set(data, forKey: key(for: userID))
            defaults.removeObject(forKey: cacheKey)
        }
    }

    /// Drop one user's tag cache (account removal): no cross-account
    /// content survives in defaults.
    public static func purge(userID: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(for: userID))
    }

    /// A tag read that did not produce a tag list. `message` is UI text:
    /// no URL, status code or id.
    public struct Failure: Error, Equatable, Sendable {
        public let message: String
        public init(message: String) { self.message = message }
    }

    /// UI text for a failed tag read.
    static func failureMessage(for error: Error) -> String {
        let raw: String = if case CoreCallError.failed(let m) = error { m } else { String(describing: error) }
        let lower = raw.lowercased()
        if lower.contains("403") || lower.contains("forbidden") { return "Teams didn\u{2019}t allow reading your tags." }
        if lower.contains("401") || lower.contains("login") || lower.contains("expired") || lower.contains("no skype token") {
            return "Sign in again to read your tags."
        }
        if lower.contains("unrecognised") || lower.contains("parse") { return "Teams sent tags in a form this app can\u{2019}t read yet." }
        return "Couldn\u{2019}t read your tags from Teams."
    }

    /// One normalized CSA read (no cache consult, no persist). Split out
    /// so session-owning callers can fetch off-thread, re-validate their
    /// generation back on their actor, and only then persist — a stale
    /// completion never plants its names.
    static func fetch() throws -> Set<String> {
        Set(try RustCore.catchUpTags().map(normalize))
    }

    /// Production read: the cached set (a day) or one CSA read, stored on
    /// success. An empty set means Teams answered "no tags"; a failed or
    /// unreadable read is `.failure`, never `[]`.
    public static func load(
        userID: String, defaults: UserDefaults = .standard, now: Date = Date(),
        fetch: () throws -> [String] = { try RustCore.catchUpTags() }
    ) -> Result<Set<String>, Failure> {
        if let hit = cached(userID: userID, defaults: defaults, now: now) { return .success(hit) }
        do {
            let names = Set(try fetch().map(normalize))
            store(names, userID: userID, defaults: defaults, now: now)
            return .success(names)
        } catch {
            return .failure(Failure(message: failureMessage(for: error)))
        }
    }
}
