// ChatRoster.swift — chat roster (members + owner roles) for 1:1, group
// and meeting chats (core-a). Core `ostmac_chat_members`: Graph
// `/chats/{id}/members` first, chat-service `/v1/threads/{id}/members`
// fallback (MRIs + Admin/User, names may be blank).
import Combine
import Foundation

/// One chat member from core. `mri` is the chat-service identity
/// (`8:orgid:<guid>`), `userId` the Graph/AAD id (presence key).
/// `isOwner` is role-based (Graph `owner` / chat-service `Admin`),
/// never a display-name match.
public struct ChatMember: Decodable, Sendable, Identifiable, Equatable, Hashable {
    public var id: String { mri }
    public let mri: String
    public let userId: String?
    public let displayName: String
    public let email: String?
    public let roles: [String]
    public let isOwner: Bool

    enum CodingKeys: String, CodingKey {
        case mri
        case userId = "user_id"
        case displayName = "display_name"
        case email, roles
        case isOwner = "is_owner"
    }

    /// Host-side construction (demo data, tests). Wire decoding is untouched.
    public init(
        mri: String, userId: String? = nil, displayName: String = "",
        email: String? = nil, roles: [String] = [], isOwner: Bool = false
    ) {
        self.mri = mri
        self.userId = userId
        self.displayName = displayName
        self.email = email
        self.roles = roles
        self.isOwner = isOwner
    }

    /// Presence/Graph key: `userId`, else the orgid MRI's object id.
    public var presenceID: String? {
        if let u = userId?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty { return u }
        return Mri.oid(from: mri)
    }
}

/// `{ok, chat_id, source, members}` from core `ostmac_chat_members`.
public struct ChatMembersResponse: Decodable, Sendable {
    public let ok: Bool
    public let chatId: String
    /// `graph` (names + emails) or `chatsvc` (MRIs + roles only).
    public let source: String
    public let members: [ChatMember]

    enum CodingKeys: String, CodingKey {
        case ok
        case chatId = "chat_id"
        case source, members
    }

    public init(ok: Bool, chatId: String, source: String = "graph", members: [ChatMember]) {
        self.ok = ok
        self.chatId = chatId
        self.source = source
        self.members = members
    }
}

/// Id-based ownership (core-a). Owner checks match the signed-in user
/// by user id / MRI, never by display name (names collide and change).
public enum RosterOwnership {
    /// True when `ownUserID` (Graph id or orgid MRI) owns the team.
    /// Blank own id → false (fail closed).
    public static func isOwner(_ members: [TeamMember], ownUserID: String?) -> Bool {
        guard let own = normalized(ownUserID) else { return false }
        return members.contains { m in
            m.isOwner && [m.userId, m.id].contains { normalized($0) == own }
        }
    }

    /// True when `ownUserID` (Graph id or orgid MRI) owns the chat.
    public static func isOwner(_ members: [ChatMember], ownUserID: String?) -> Bool {
        guard let own = normalized(ownUserID) else { return false }
        return members.contains { m in
            m.isOwner && [m.presenceID, m.mri].contains { normalized($0) == own }
        }
    }

    /// Lowercased id with any `8:orgid:` prefix dropped; blank → nil.
    /// Lowercased BEFORE the prefix strip: the comparison is documented
    /// case-insensitive, so `8:ORGID:ABC` and `8:orgid:abc` must meet.
    static func normalized(_ id: String?) -> String? {
        guard let raw = id?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        return Mri.oid(from: lower) ?? lower
    }
}

/// Roster load state (mirrors TeamRosterState).
public enum ChatRosterState: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case error(String)
}

/// Loads one chat's roster off-main and publishes members (core-a).
/// Demo mode serves `DemoChatRoster` (in-memory, never real data).
/// Presence rides the existing `PresenceStore` (per-user fetch).
@MainActor
public final class ChatRosterStore: ObservableObject {
    public typealias Fetcher = @Sendable (String) throws -> ChatMembersResponse

    @Published public private(set) var chatID: String?
    @Published public private(set) var members: [ChatMember] = []
    @Published public private(set) var state: ChatRosterState = .idle
    /// `graph` / `chatsvc` / `demo` for the loaded roster.
    public private(set) var source: String = ""

    /// R24: views never fetch. AppState sets this once; the store
    /// calls it after every member-settling mutation (load success,
    /// Add/Remove People) so presence follows the roster through a
    /// store schedule, not a view `.task`.
    public var onMembersUpdated: (() -> Void)?

    /// Inspector presence cap (RosterPeople parity): one Graph call per
    /// member for small groups; big groups refresh the first 20.
    public static let presenceCap = 20

    private let fetcher: Fetcher
    private let demo: Bool
    private var generation = 0

    /// Per-chat demo ledger: in-memory adds/removes keyed by chat, so a
    /// `load` reseed never erases them (`load` seeds, then replays the
    /// ledger for that chat). Live mode never touches it.
    private var demoLedgerAdded: [String: [ChatMember]] = [:]
    private var demoLedgerRemoved: [String: Set<String>] = [:]

    public nonisolated init(
        demo: Bool = false,
        fetcher: @escaping Fetcher = { try RustCore.chatMembers(chatID: $0) }
    ) {
        self.demo = demo
        self.fetcher = fetcher
    }

    /// Header count ("N people"): roster size once loaded, else nil
    /// (callers keep their sender-derived fallback).
    public var peopleCount: Int? {
        state == .loaded ? members.count : nil
    }

    public var owners: [ChatMember] { members.filter(\.isOwner) }

    /// Load (or reload) one chat's roster. Blank ids no-op. A newer
    /// load supersedes an in-flight one (stale results drop).
    public func load(chatID id: String) async {
        let chat = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chat.isEmpty else { return }
        generation += 1
        let gen = generation
        if chatID != chat { members = [] }
        chatID = chat
        if demo {
            members = Self.applyLedger(
                DemoChatRoster.members(for: chat),
                added: demoLedgerAdded[chat] ?? [],
                removed: demoLedgerRemoved[chat] ?? [])
            source = "demo"
            state = .loaded
            onMembersUpdated?()
            return
        }
        state = .loading
        let fetch = fetcher
        do {
            let resp = try await Task.blocking { try fetch(chat) }.value
            guard gen == generation else { return }
            members = Self.sorted(resp.members)
            source = resp.source
            state = .loaded
            onMembersUpdated?()
        } catch {
            guard gen == generation else { return }
            state = .error(String(describing: error))
        }
    }

    /// GAPL2 demo: people added in memory (no refetch). Members upsert
    /// by MRI (else user id): a re-add replaces the row instead of
    /// duplicating it. Bumps the generation so a stale in-flight load
    /// cannot clobber the add. In demo the change also lands in the
    /// per-chat ledger, so a later reseed replays it.
    public func applyAdded(_ added: [ChatMember]) {
        generation += 1
        if demo, let chat = chatID {
            var ledger = demoLedgerAdded[chat] ?? []
            for a in added {
                if let i = ledger.firstIndex(where: { Self.sameMember($0, a) }) {
                    ledger[i] = a
                } else {
                    ledger.append(a)
                }
            }
            demoLedgerAdded[chat] = ledger
            var removed = demoLedgerRemoved[chat] ?? []
            for a in added {
                removed.remove(Self.ledgerKey(a))
            }
            demoLedgerRemoved[chat] = removed
        }
        for a in added {
            if let i = members.firstIndex(where: { Self.sameMember($0, a) }) {
                members[i] = a
            } else {
                members.append(a)
            }
        }
        members = Self.sorted(members)
        onMembersUpdated?()
    }

    /// Seed rows + ledger adds (upserted), minus ledger removes.
    static func applyLedger(_ seed: [ChatMember], added: [ChatMember], removed: Set<String>) -> [ChatMember] {
        var out = seed
        for a in added {
            if let i = out.firstIndex(where: { sameMember($0, a) }) {
                out[i] = a
            } else {
                out.append(a)
            }
        }
        out.removeAll { removed.contains(ledgerKey($0)) }
        return sorted(out)
    }

    /// Ledger removal key: MRI, else user id (lowercased); empty when
    /// the row carries no identity (never matches).
    static func ledgerKey(_ m: ChatMember) -> String {
        if !m.mri.isEmpty { return m.mri.lowercased() }
        let u = m.userId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return u.lowercased()
    }

    /// Same roster identity: MRI match, else user-id match (blank ids
    /// never match — two id-less rows are still two rows).
    static func sameMember(_ a: ChatMember, _ b: ChatMember) -> Bool {
        if !a.mri.isEmpty, a.mri.caseInsensitiveCompare(b.mri) == .orderedSame { return true }
        let x = a.userId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let y = b.userId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !x.isEmpty && x.caseInsensitiveCompare(y) == .orderedSame
    }

    /// GAPL2 demo: one person removed in memory. Bumps the generation
    /// so a stale in-flight load cannot resurrect the row. In demo the
    /// removal also lands in the per-chat ledger (and drops any ledger
    /// add for the same row).
    public func applyRemoved(mri: String) {
        generation += 1
        if demo, let chat = chatID {
            let key = mri.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !key.isEmpty {
                demoLedgerAdded[chat]?.removeAll { Self.ledgerKey($0) == key }
                demoLedgerRemoved[chat, default: []].insert(key)
            }
        }
        members.removeAll { $0.mri.caseInsensitiveCompare(mri) == .orderedSame }
        onMembersUpdated?()
    }

    /// Owners first, then by name (blank names last, MRI tiebreak).
    nonisolated static func sorted(_ list: [ChatMember]) -> [ChatMember] {
        list.sorted {
            if $0.isOwner != $1.isOwner { return $0.isOwner }
            let a = $0.displayName, b = $1.displayName
            if a.isEmpty != b.isEmpty { return !a.isEmpty }
            let c = a.localizedCaseInsensitiveCompare(b)
            if c != .orderedSame { return c == .orderedAscending }
            return $0.mri < $1.mri
        }
    }

    /// Display name for a reactor/member id (MRI or user id); nil when
    /// the roster has no name for it. Case-insensitive.
    public func displayName(forID id: String) -> String? {
        guard let key = RosterOwnership.normalized(id) else { return nil }
        let hit = members.first {
            RosterOwnership.normalized($0.mri) == key || RosterOwnership.normalized($0.userId) == key
        }
        guard let name = hit?.displayName, !name.isEmpty else { return nil }
        return name
    }

    /// Id-based owner flag for the signed-in user.
    public func isOwner(ownUserID: String?) -> Bool {
        RosterOwnership.isOwner(members, ownUserID: ownUserID)
    }

    /// Presence keys for every member (Graph ids; orgid MRIs mapped).
    public var presenceIDs: [String] {
        var seen = Set<String>()
        return members.compactMap(\.presenceID).filter { seen.insert($0.lowercased()).inserted }
    }

    /// Fetch member presence through the existing store (one Graph
    /// presence call per member; failures keep stale entries). Demo
    /// adopts canned presence instead of fetching.
    public func refreshPresence(into presence: PresenceStore) async {
        if demo {
            for p in DemoChatRoster.presence(for: members) { presence.adoptPeer(p) }
            return
        }
        await presence.refreshPeers(ids: presenceIDs)
    }

    /// Inspector presence follow-up (was RosterPeople `.task`, R24):
    /// one Graph call per member for small groups; big groups refresh
    /// the first `presenceCap` ids.
    public func refreshMemberPresence(into presence: PresenceStore) async {
        // Demo never touches the network: canned presence, any size.
        if demo {
            await refreshPresence(into: presence)
            return
        }
        if members.count <= Self.presenceCap {
            await refreshPresence(into: presence)
        } else {
            await presence.refreshPeers(ids: Array(presenceIDs.prefix(Self.presenceCap)))
        }
    }
}

/// Demo rosters (in-memory; never real user data). Group demo chats get
/// the canned cast; 1:1 demo chats get Me + the mate.
public enum DemoChatRoster {
    static let me = ChatMember(
        mri: "8:orgid:demo-u-me", userId: "demo-u-me", displayName: "Me",
        email: "me@example.com", roles: ["owner"], isOwner: true)
    static let cast: [ChatMember] = [
        ChatMember(mri: "8:orgid:demo-u-megan", userId: "demo-u-megan", displayName: "Megan Harper",
                   email: "megan@example.com", roles: ["owner"], isOwner: true),
        ChatMember(mri: "8:orgid:demo-u-tom", userId: "demo-u-tom", displayName: "Tom Becker",
                   email: "tom@example.com"),
        ChatMember(mri: "8:orgid:demo-u-ava", userId: "demo-u-ava", displayName: "Ava Lindqvist",
                   email: "ava@example.com"),
    ]

    /// Demo 1:1 chat → its mate, keyed by the real chat id
    /// (review-misc6: non-Ava 1:1s listed only Me).
    static let mates: [String: ChatMember] = [
        DemoData.tomID: ChatMember(
            mri: "8:orgid:demo-u-tom", userId: "demo-u-tom", displayName: "Tom Becker",
            email: "tom@example.com"),
        DemoData.meganID: ChatMember(
            mri: "8:orgid:demo-u-megan", userId: "demo-u-megan", displayName: "Megan Harper",
            email: "megan@example.com"),
    ]

    public static func members(for chatID: String) -> [ChatMember] {
        if chatID == DemoData.avaID {
            return ChatRosterStore.sorted([me, cast[2]])
        }
        if let mate = mates[chatID] {
            return ChatRosterStore.sorted([me, mate])
        }
        if let chat = DemoData.chats.first(where: { $0.chatId == chatID }), !chat.is_group {
            return ChatRosterStore.sorted([me])
        }
        return ChatRosterStore.sorted([me] + cast)
    }

    /// Canned presence for demo members (DemoData contact dots + own).
    public static func presence(for members: [ChatMember]) -> [UserPresenceResponse] {
        let known = Dictionary(
            DemoData.contactPresence().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return members.compactMap { m in
            guard let id = m.presenceID else { return nil }
            if let hit = known[id] { return hit }
            if id == "demo-u-me" {
                return UserPresenceResponse(ok: true, id: id, availability: "Available", activity: "Available")
            }
            return nil
        }
    }
}
