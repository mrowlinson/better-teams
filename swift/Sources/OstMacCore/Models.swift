// Models.swift — pure Codable for ostmac-core JSON envelopes. No C calls.
import Foundation

/// Generic error envelope: {"ok":false,"error":code,"detail":...}
public struct CoreError: Decodable, Sendable {
    public let error: String
    public let detail: String?

    public var message: String {
        detail.map { "\(error): \($0)" } ?? error
    }
}

public struct TokenSlot: Decodable, Sendable {
    public let present: Bool
    public let expired: Bool
}

public struct TokenSummary: Decodable, Sendable {
    public let aad: TokenSlot
    public let refresh_present: Bool
    public let graph: TokenSlot
    public let ic3: TokenSlot
    public let recorder: TokenSlot
    public let skype: TokenSlot
    public let region_gtms_present: Bool
}

public struct StatusResponse: Decodable, Sendable {
    public let ok: Bool
    public let signed_in: Bool
    public let tokens: TokenSummary
}

/// Active-profile envelope: {"ok":true,"profile":id}.
public struct ProfileResponse: Decodable, Sendable {
    public let ok: Bool
    public let profile: String
}

/// One signed-in Teams account (d1-accounts). `id` is the stable
/// account id (Teams user id from whoami once known, else the pending
/// profile id); the core profile id is derived 1:1 from it.
public struct AccountRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let upn: String?
    /// Teams user id from whoami (identity display); nil until resolved.
    public let userID: String?
    public let addedAt: Double

    public init(
        id: String, displayName: String, upn: String? = nil,
        userID: String? = nil, addedAt: Double = 0
    ) {
        self.id = id
        self.displayName = displayName
        self.upn = upn
        self.userID = userID
        self.addedAt = addedAt
    }
}

public struct DeviceStart: Decodable, Sendable {
    public let ok: Bool
    public let session: String
    public let verification_uri: String
    public let user_code: String
    public let message: String
    public let expires_in: Int
    public let interval: Int
}

public struct DevicePoll: Decodable, Sendable {
    public let ok: Bool
    public let status: String
    public let interval: Int?
    public let tokens: TokenSummary?
}

// MARK: - Auth refresh / sign-out (om-authux lane)

/// Refresh envelope: `refreshed=false` means no refresh token is stored
/// (run the device-code flow); `tokens` is present only when refreshed.
public struct RefreshResponse: Decodable, Sendable {
    public let ok: Bool
    public let refreshed: Bool
    public let tokens: TokenSummary?
}

/// `{ok:true}` after tokens are cleared.
public struct SignOutResponse: Decodable, Sendable {
    public let ok: Bool
}

// MARK: - Browser-capture fallback (om-pwauth lane)

/// Auth-code + PKCE start: load `authorize_url` in the webview; the
/// `redirect_uri` hit carries `?code&state` for `browserComplete`.
public struct AuthCodeStart: Decodable, Sendable {
    public let ok: Bool
    public let session: String
    public let authorize_url: String
    public let redirect_uri: String
    public let expires_in: Int
}

/// Auth-code complete: `status` is "complete" (tokens saved, same shape
/// as the device flow) — anything else arrives as a thrown CoreCallError.
public struct AuthCodeComplete: Decodable, Sendable {
    public let ok: Bool
    public let status: String
    public let tokens: TokenSummary?
}

/// `{ok:true, cancelled}` after dropping a pending browser session.
public struct AuthCodeCancel: Decodable, Sendable {
    public let ok: Bool
    public let cancelled: Bool
}

// MARK: - Identity (om-identity-own lane)

/// Current user from `CoreReads.whoami` (Graph /me, Swift-cached).
/// `display_name` is the `ChatMessage.sender` match key for `isOwn`
/// (same sender==name rule the ost TUI uses).
public struct WhoamiResponse: Decodable, Sendable {
    public let ok: Bool
    public let id: String
    public let display_name: String
    public let mail: String?
}

public struct ChatItem: Codable, Sendable, Identifiable, Equatable {
    public var id: String { chatId }
    public let chatId: String
    public let name: String
    public let is_group: Bool
    public let last_message_time: String?
    public let last_message_sender: String?
    public let last_message_preview: String?
    /// Teams mute state from the chat list (`properties.alerts`); nil
    /// when the server did not say (demo, snapshots, other reads).
    public let muted: Bool?
    /// Teams read state from the chat list (ChatListSeed.isUnread): nil
    /// when the server gave no read horizon (demo, live-updated rows).
    public let unread: Bool?
    /// Raw per-user read horizon (`properties.consumptionhorizon`).
    public let read_horizon: String?
    /// Raw Teams "Mark as unread" bookmark
    /// (`properties.consumptionHorizonBookmark`), nil when absent.
    public let read_bookmark: String?
    /// The owner created this chat (for a meeting chat: organized the
    /// meeting), from `threadProperties.isCreator`; nil when unknown.
    /// Gates Delete on meeting chats (ChatDeleteRule, CHATSYNC2b).
    public let is_creator: Bool?

    enum CodingKeys: String, CodingKey {
        case chatId = "id"
        case name, is_group, last_message_time
        case last_message_sender, last_message_preview, muted, unread, read_horizon, read_bookmark
        case is_creator
    }

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(
        chatId: String, name: String, is_group: Bool = false,
        last_message_time: String? = nil,
        last_message_sender: String? = nil,
        last_message_preview: String? = nil,
        muted: Bool? = nil,
        unread: Bool? = nil,
        read_horizon: String? = nil,
        read_bookmark: String? = nil,
        is_creator: Bool? = nil
    ) {
        self.chatId = chatId
        self.name = name
        self.is_group = is_group
        self.last_message_time = last_message_time
        self.last_message_sender = last_message_sender
        self.last_message_preview = last_message_preview
        self.muted = muted
        self.unread = unread
        self.read_horizon = read_horizon
        self.read_bookmark = read_bookmark
        self.is_creator = is_creator
    }
}

public struct ChatsResponse: Decodable, Sendable {
    public let ok: Bool
    public let chats: [ChatItem]
    /// Link to the next (older) page of the chat list; nil = last page.
    public let next_link: String?

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(ok: Bool, chats: [ChatItem], next_link: String? = nil) {
        self.ok = ok
        self.chats = chats
        self.next_link = next_link
    }
}

// MARK: - Teams (om-teams lane)

/// One channel inside a team. Wire format from `CoreReads.teams`:
/// `{"id","name","description?","membership_type?","web_url?"}`.
/// The id opens as a conversation through the same messages/send path
/// as chat ids (ost TUI parity). Detail fields are nil on pre-H1
/// payloads and when Graph omits them.
public struct TeamChannel: Codable, Sendable, Identifiable, Equatable {
    public var id: String { channelId }
    public let channelId: String
    public let name: String
    public let description: String?
    public let membershipType: String?
    public let webUrl: String?
    /// Channel posting address (Graph `email`); nil when the tenant
    /// has none or the row came from an older snapshot.
    public let email: String?
    /// Graph `isArchived`; nil on older payloads and demo rows.
    public let isArchived: Bool?

    enum CodingKeys: String, CodingKey {
        case channelId = "id"
        case name, description
        case membershipType = "membership_type"
        case webUrl = "web_url"
        case email
        case isArchived = "is_archived"
    }

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(
        channelId: String, name: String,
        description: String? = nil,
        membershipType: String? = nil,
        webUrl: String? = nil,
        email: String? = nil,
        isArchived: Bool? = nil
    ) {
        self.channelId = channelId
        self.name = name
        self.description = description
        self.membershipType = membershipType
        self.webUrl = webUrl
        self.email = email
        self.isArchived = isArchived
    }

    /// True for private/shared channels (Graph `membershipType`).
    public var isPrivateOrShared: Bool {
        let t = (membershipType ?? "").lowercased()
        return t == "private" || t == "shared"
    }
}

/// One joined team with its channels.
public struct TeamItem: Codable, Sendable, Identifiable, Equatable {
    public var id: String { teamId }
    public let teamId: String
    public let name: String
    public let channels: [TeamChannel]
    /// Team description (backing-group `description`); nil on older
    /// payloads, demo rows, and teams never described. TEAM-ADMIN.
    public let description: String?
    /// Graph `isArchived`; nil when unknown (the joined-teams list
    /// does not report it — set from archive/unarchive writes).
    /// TEAM-ADMIN.
    public let isArchived: Bool?

    enum CodingKeys: String, CodingKey {
        case teamId = "id"
        case name, channels
        case description
        case isArchived = "is_archived"
    }

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(
        teamId: String, name: String, channels: [TeamChannel],
        description: String? = nil, isArchived: Bool? = nil
    ) {
        self.teamId = teamId
        self.name = name
        self.channels = channels
        self.description = description
        self.isArchived = isArchived
    }

    /// Row rebuild with new channels (reorder, add/remove): keeps the
    /// team's description and archive flag. TEAM-ADMIN.
    public func withChannels(_ channels: [TeamChannel]) -> TeamItem {
        TeamItem(teamId: teamId, name: name, channels: channels,
                 description: description, isArchived: isArchived)
    }
}

public struct TeamsResponse: Decodable, Sendable {
    public let ok: Bool
    public let teams: [TeamItem]

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(ok: Bool, teams: [TeamItem]) {
        self.ok = ok
        self.teams = teams
    }
}

/// `{ok,channel}` from `ostmac_channel_create`.
public struct ChannelCreateResponse: Decodable, Sendable {
    public let ok: Bool
    public let channel: TeamChannel

    /// Host-side construction (mocks, previews). Wire decoding is untouched.
    public init(ok: Bool, channel: TeamChannel) {
        self.ok = ok
        self.channel = channel
    }
}

/// `{ok,chat}` from `ostmac_chat_create_one_to_one` (om-lt5-person11).
/// The row reuses the chat-list shape; `name` is empty (Graph sends
/// no 1:1 topic) — callers name the thread after the peer.
public struct ChatCreateResponse: Decodable, Sendable {
    public let ok: Bool
    public let chat: ChatItem

    /// Host-side construction (mocks, previews). Wire decoding is untouched.
    public init(ok: Bool, chat: ChatItem) {
        self.ok = ok
        self.chat = chat
    }
}

/// Join-one-team result from core `ostmac_team_join`: `{"ok","team_id"}`.
public struct TeamJoinResponse: Decodable, Sendable {
    public let ok: Bool
    public let team_id: String

    /// Host-side construction (tests, previews). Wire decoding is untouched.
    public init(ok: Bool, team_id: String) {
        self.ok = ok
        self.team_id = team_id
    }
}

/// One joinable team from core `ostmac_team_search` (core-b). `id` is the
/// team id: join it with `TeamsViewModel.join(publicTeam:)`.
public struct PublicTeam: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let description: String?
    /// Lowercased Graph visibility (always `public` from core).
    public let visibility: String?

    public init(id: String, name: String, description: String? = nil, visibility: String? = "public") {
        self.id = id
        self.name = name
        self.description = description
        self.visibility = visibility
    }
}

/// `{ok,query,source,teams}` from `ostmac_team_search`. `source` is the
/// Graph surface that answered (`groups` word match / `teams` prefix).
public struct PublicTeamsResponse: Decodable, Sendable {
    public let ok: Bool
    public let query: String?
    public let source: String?
    public let teams: [PublicTeam]

    public init(ok: Bool, query: String? = nil, source: String? = nil, teams: [PublicTeam]) {
        self.ok = ok
        self.query = query
        self.source = source
        self.teams = teams
    }
}

/// `{ok,team,polls?,elapsed_ms?}` from `ostmac_team_create`. Telemetry
/// is optional (older cores omit it); the team row always decodes.
public struct TeamCreateResponse: Decodable, Sendable {
    public let ok: Bool
    public let team: TeamItem
    public let polls: Int?
    public let elapsedMs: Int?

    enum CodingKeys: String, CodingKey {
        case ok, team, polls
        case elapsedMs = "elapsed_ms"
    }

    /// Host-side construction (mocks, previews). Wire decoding is untouched.
    public init(ok: Bool, team: TeamItem, polls: Int? = nil, elapsedMs: Int? = nil) {
        self.ok = ok
        self.team = team
        self.polls = polls
        self.elapsedMs = elapsedMs
    }
}

// MARK: - Channel tabs (om-h4-tabs lane)

/// Action-boundary URL gate for open-in-browser / render-in-frame paths
/// (tabs, files, recordings, transcripts, recap notes). Parseable is not
/// openable: every site validates scheme + host before acting, so a
/// `javascript:`/`file:`/custom-scheme string can never reach a webview
/// or `openURL`.
public enum ExternalOpen {
    /// A service link that may be opened: https only, with a host.
    /// SharePoint/Loop/Stream addresses are https in practice; anything
    /// else no-ops at the caller.
    public static func validated(_ raw: String?) -> URL? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty,
              let url = URL(string: s),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }

    /// A tab page that may be shown: http(s) with a host. Tenant intranet
    /// pages can be plain http; every other scheme is rejected.
    public static func webPage(_ raw: String?) -> URL? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty,
              let url = URL(string: s),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }
}

/// Where one channel tab deep-links. Posts/Files/Notes land in the
/// conversation view's own Chat/Shared/Notes tabs; website tabs open in
/// the browser; unknown tabs with no URL go nowhere (rendered dimmed).
public enum ChannelTabTarget: Equatable, Sendable {
    case chat
    case shared
    case notes
    case web(URL)
    case none
}

/// One pinned channel tab from core `ostmac_tabs` (Graph tabs
/// projection): identity + link-out targets only. No content renderers —
/// `target` maps well-known tabs to host views, the rest to the browser.
public struct ChannelTab: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let appID: String?
    public let contentURL: String?
    public let websiteURL: String?
    /// Tab configuration entityId (APPHOST-B2 native hosting context).
    public let entityID: String?
    /// Expanded catalog app name ("Whiteboard", "Excel"), if any.
    public let appName: String?
    /// The tab's own Teams web deep link (Graph `webUrl`), if any.
    public let teamsURL: String?

    enum CodingKeys: String, CodingKey {
        case id, name
        case appID = "app_id"
        case contentURL = "content_url"
        case websiteURL = "website_url"
        case entityID = "entity_id"
        case appName = "app_name"
        case teamsURL = "teams_url"
    }

    /// Teams Files-tab app id (SharePoint file browser).
    public static let filesAppID = "com.microsoft.teamspace.tab.files.sharepoint"
    /// Teams OneNote-tab app id (channel notebook).
    public static let notesAppID = "0d820ecd-def2-4297-a09a-912c7e06f45b"

    /// Host-side construction (demo data, previews, mock fetchers).
    /// Wire decoding is untouched.
    public init(
        id: String, name: String, appID: String? = nil,
        contentURL: String? = nil, websiteURL: String? = nil, entityID: String? = nil,
        appName: String? = nil, teamsURL: String? = nil
    ) {
        self.id = id
        self.name = name
        self.appID = appID
        self.contentURL = contentURL
        self.websiteURL = websiteURL
        self.entityID = entityID
        self.appName = appName
        self.teamsURL = teamsURL
    }

    /// Deep-link target: well-known tabs by app id (name fallback for
    /// tenants that omit it), then content/website URL, else nowhere.
    /// A parseable string is not an openable page: only http(s) URLs
    /// with a host become `.web`, and a blank/invalid content URL falls
    /// back to the website URL (never the reverse: content wins).
    public var target: ChannelTabTarget {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if n == "posts" { return .chat }
        if appID == Self.filesAppID || n == "files" { return .shared }
        if appID == Self.notesAppID || n == "notes" { return .notes }
        if let url = ExternalOpen.webPage(contentURL) ?? ExternalOpen.webPage(websiteURL) {
            return .web(url)
        }
        return .none
    }
}

public struct TabsResponse: Decodable, Sendable {
    public let ok: Bool
    public let channel_id: String?
    public let tabs: [ChannelTab]

    /// Host-side construction (demo data, previews, mock fetchers).
    /// Wire decoding is untouched.
    public init(ok: Bool, channel_id: String? = nil, tabs: [ChannelTab]) {
        self.ok = ok
        self.channel_id = channel_id
        self.tabs = tabs
    }
}

// MARK: - Tab management (tabs-mgmt lane)

/// Add/rename result from core `ostmac_*_tab_add/rename`: `{ok, tab}`.
public struct TabManageResponse: Decodable, Sendable {
    public let ok: Bool
    public let tab: ChannelTab

    /// Host-side construction (mock fetchers).
    public init(ok: Bool, tab: ChannelTab) {
        self.ok = ok
        self.tab = tab
    }
}

/// Remove result from core `ostmac_*_tab_remove`: `{ok, tab_id}`.
public struct TabRemoveResponse: Decodable, Sendable {
    public let ok: Bool
    public let tabId: String

    enum CodingKeys: String, CodingKey {
        case ok
        case tabId = "tab_id"
    }

    /// Host-side construction (mock fetchers).
    public init(ok: Bool, tabId: String) {
        self.ok = ok
        self.tabId = tabId
    }
}

// MARK: - Whiteboard shared boards (whiteboardbuild lane)

/// One legacy Azure board from core `ostmac_whiteboard_*`.
public struct WhiteboardBoard: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let ownerID: String?
    public let ownerTenantID: String?
    public let isShared: Bool
    public let fluidFileID: String?
    public let meetingID: String?

    enum CodingKeys: String, CodingKey {
        case id, title
        case ownerID = "owner_id"
        case ownerTenantID = "owner_tenant_id"
        case isShared = "is_shared"
        case fluidFileID = "fluid_file_id"
        case meetingID = "meeting_id"
    }

    /// Host-side construction (demo data, previews, mock fetchers).
    /// Wire decoding is untouched.
    public init(
        id: String, title: String, ownerID: String? = nil, ownerTenantID: String? = nil,
        isShared: Bool = false, fluidFileID: String? = nil, meetingID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.ownerID = ownerID
        self.ownerTenantID = ownerTenantID
        self.isShared = isShared
        self.fluidFileID = fluidFileID
        self.meetingID = meetingID
    }
}

/// Board list from core `ostmac_whiteboard_list`: `{ok, boards}`.
public struct WhiteboardListResponse: Decodable, Sendable {
    public let ok: Bool
    public let boards: [WhiteboardBoard]

    public init(ok: Bool, boards: [WhiteboardBoard]) {
        self.ok = ok
        self.boards = boards
    }
}

/// Single board from core `ostmac_whiteboard_create/show`: `{ok, board}`.
public struct WhiteboardBoardResponse: Decodable, Sendable {
    public let ok: Bool
    public let board: WhiteboardBoard

    public init(ok: Bool, board: WhiteboardBoard) {
        self.ok = ok
        self.board = board
    }
}

/// Share link from core `ostmac_whiteboard_share`:
/// `{ok, share:{share_uri,token}}`.
public struct WhiteboardShareLink: Decodable, Sendable, Equatable {
    public let shareURI: String?
    public let token: String?

    enum CodingKeys: String, CodingKey {
        case shareURI = "share_uri"
        case token
    }

    public init(shareURI: String? = nil, token: String? = nil) {
        self.shareURI = shareURI
        self.token = token
    }
}

public struct WhiteboardShareResponse: Decodable, Sendable {
    public let ok: Bool
    public let share: WhiteboardShareLink

    public init(ok: Bool, share: WhiteboardShareLink) {
        self.ok = ok
        self.share = share
    }
}

/// Permissions from core `ostmac_whiteboard_my_perms`:
/// `{ok, perms:{can_edit,can_read}}`.
public struct WhiteboardPerms: Decodable, Sendable, Equatable {
    public let canEdit: Bool
    public let canRead: Bool

    enum CodingKeys: String, CodingKey {
        case canEdit = "can_edit"
        case canRead = "can_read"
    }

    public init(canEdit: Bool, canRead: Bool) {
        self.canEdit = canEdit
        self.canRead = canRead
    }
}

public struct WhiteboardPermsResponse: Decodable, Sendable {
    public let ok: Bool
    public let perms: WhiteboardPerms

    public init(ok: Bool, perms: WhiteboardPerms) {
        self.ok = ok
        self.perms = perms
    }
}

/// Content page from core `ostmac_whiteboard_content`:
/// `{ok, ops, has_next, next_cursor?}`.
public struct WhiteboardContentResponse: Decodable, Sendable {
    public let ok: Bool
    public let ops: Int
    public let hasNext: Bool
    public let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case ok, ops
        case hasNext = "has_next"
        case nextCursor = "next_cursor"
    }

    public init(ok: Bool, ops: Int, hasNext: Bool, nextCursor: String? = nil) {
        self.ok = ok
        self.ops = ops
        self.hasNext = hasNext
        self.nextCursor = nextCursor
    }
}

/// Join answer from core `ostmac_whiteboard_join`:
/// `{ok, socket_url, has_socket_token, refresh_secs?}`. The socket
/// token itself never crosses the FFI.
public struct WhiteboardJoinResponse: Decodable, Sendable {
    public let ok: Bool
    public let socketURL: String
    public let hasSocketToken: Bool
    public let refreshSecs: UInt64?

    enum CodingKeys: String, CodingKey {
        case ok
        case socketURL = "socket_url"
        case hasSocketToken = "has_socket_token"
        case refreshSecs = "refresh_secs"
    }

    public init(ok: Bool, socketURL: String, hasSocketToken: Bool, refreshSecs: UInt64? = nil) {
        self.ok = ok
        self.socketURL = socketURL
        self.hasSocketToken = hasSocketToken
        self.refreshSecs = refreshSecs
    }
}

/// Tab-config URLs from core `ostmac_whiteboard_tab_urls` (pure):
/// `{ok, azure:{content,website}?, fluid:{content,website}?}`.
public struct WhiteboardTabURLPair: Decodable, Sendable, Equatable {
    public let content: String
    public let website: String

    public init(content: String, website: String) {
        self.content = content
        self.website = website
    }
}

public struct WhiteboardTabURLsResponse: Decodable, Sendable {
    public let ok: Bool
    public let azure: WhiteboardTabURLPair?
    public let fluid: WhiteboardTabURLPair?

    public init(ok: Bool, azure: WhiteboardTabURLPair? = nil, fluid: WhiteboardTabURLPair? = nil) {
        self.ok = ok
        self.azure = azure
        self.fluid = fluid
    }
}

/// Fluid toggle from core `ostmac_whiteboard_fluid_enabled`:
/// `{ok, enabled}`.
public struct WhiteboardFluidResponse: Decodable, Sendable {
    public let ok: Bool
    public let enabled: Bool

    public init(ok: Bool, enabled: Bool) {
        self.ok = ok
        self.enabled = enabled
    }
}

// MARK: - Team roster (om-h5-members lane)

/// One roster entry from core `ostmac_team_members`.
/// `id` is the Graph membership id (the remove target), NOT the user
/// id. `isOwner` mirrors `roles.contains("owner")` (pinned in ost).
public struct TeamMember: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let displayName: String
    public let userId: String?
    public let email: String?
    public let roles: [String]
    public let isOwner: Bool
    /// Graph `userType` (`Member`/`Guest`) or the federated `type`
    /// (`Federated`/`SkypeConsumer`/…) from `externalsearchv3`. Nil for
    /// roster rows and older wire (internal by default).
    public let userType: String?

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case userId = "user_id"
        case email, roles
        case isOwner = "is_owner"
        case userType = "user_type"
    }

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(id: String, displayName: String, userId: String? = nil, email: String? = nil, roles: [String] = [], isOwner: Bool = false, userType: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.userId = userId
        self.email = email
        self.roles = roles
        self.isOwner = isOwner
        self.userType = userType
    }

    /// True when the person is outside the tenant: any set `userType`
    /// other than `Member` (Guest/Federated/SkypeConsumer/…).
    /// Drives the New Chat "External" badge and the 1:1-only rule.
    public var isExternal: Bool {
        guard let t = userType?.trimmingCharacters(in: .whitespacesAndNewlines),
              !t.isEmpty
        else { return false }
        return t.caseInsensitiveCompare("Member") != .orderedSame
    }
}

/// One team's roster. Wire format from core `ostmac_team_members`:
/// `{"ok","team_id","members":[...]}`.
public struct TeamMembersResponse: Decodable, Sendable {
    public let ok: Bool
    public let teamId: String
    public let members: [TeamMember]

    enum CodingKeys: String, CodingKey {
        case ok
        case teamId = "team_id"
        case members
    }

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(ok: Bool, teamId: String, members: [TeamMember]) {
        self.ok = ok
        self.teamId = teamId
        self.members = members
    }
}

/// Add result from core `ostmac_team_member_add`: `{"ok","member"}`.
public struct TeamMemberAddResponse: Decodable, Sendable {
    public let ok: Bool
    public let member: TeamMember

    /// Host-side construction (mock fetchers).
    public init(ok: Bool, member: TeamMember) {
        self.ok = ok
        self.member = member
    }
}

/// Remove result from core `ostmac_team_member_remove`:
/// `{"ok","team_id","member_id"}`.
public struct TeamMemberRemoveResponse: Decodable, Sendable {
    public let ok: Bool
    public let teamId: String
    public let memberId: String

    enum CodingKeys: String, CodingKey {
        case ok
        case teamId = "team_id"
        case memberId = "member_id"
    }

    /// Host-side construction (mock fetchers).
    public init(ok: Bool, teamId: String, memberId: String) {
        self.ok = ok
        self.teamId = teamId
        self.memberId = memberId
    }
}

/// One private/shared channel membership. `id` is the Graph
/// membership id (the remove target); `isOwner` mirrors
/// `roles.contains("owner")` (pinned in ost).
public struct ChannelMember: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let displayName: String
    public let userId: String?
    public let email: String?
    public let roles: [String]
    public let isOwner: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case userId = "user_id"
        case email, roles
        case isOwner = "is_owner"
    }

    /// Host-side construction (mock fetchers, previews).
    public init(id: String, displayName: String, userId: String? = nil,
                email: String? = nil, roles: [String] = [], isOwner: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.userId = userId
        self.email = email
        self.roles = roles
        self.isOwner = isOwner
    }
}

/// One channel's roster. Wire format from core `ostmac_channel_members`:
/// `{"ok","members":[...]}`.
public struct ChannelMembersResponse: Decodable, Sendable {
    public let ok: Bool
    public let members: [ChannelMember]

    /// Host-side construction (mock fetchers).
    public init(ok: Bool, members: [ChannelMember]) {
        self.ok = ok
        self.members = members
    }
}

/// Add result from core `ostmac_channel_member_add`: `{"ok","member"}`.
public struct ChannelMemberAddResponse: Decodable, Sendable {
    public let ok: Bool
    public let member: ChannelMember

    /// Host-side construction (mock fetchers).
    public init(ok: Bool, member: ChannelMember) {
        self.ok = ok
        self.member = member
    }
}

public struct TrouterPoll: Decodable, Sendable {
    public let ok: Bool
    public let events: [AnyJSON]
}

// MARK: - Reminders (om-remind lane: Microsoft To Do via Graph /me/todo)

/// One To Do list from core `ostmac_reminders`: `{"id","name","wellknown?"}`.
public struct ReminderList: Codable, Sendable, Identifiable, Equatable {
    public var id: String { listId }
    public let listId: String
    public let name: String
    public let wellknown: String?

    enum CodingKeys: String, CodingKey {
        case listId = "id"
        case name, wellknown
    }

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(listId: String, name: String, wellknown: String? = nil) {
        self.listId = listId
        self.name = name
        self.wellknown = wellknown
    }
}

public struct RemindersResponse: Decodable, Sendable {
    public let ok: Bool
    public let lists: [ReminderList]

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(ok: Bool, lists: [ReminderList]) {
        self.ok = ok
        self.lists = lists
    }
}

/// One To Do task from core `ostmac_reminder_tasks`: `{"id","title",
/// "status","importance","due?","reminder?","completed"}`.
public struct ReminderTask: Codable, Sendable, Identifiable, Equatable {
    public var id: String { taskId }
    public let taskId: String
    public let title: String
    public let status: String
    public let importance: String
    public let due: String?
    public let reminder: String?
    public let completed: Bool

    enum CodingKeys: String, CodingKey {
        case taskId = "id"
        case title, status, importance, due, reminder, completed
    }

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(
        taskId: String, title: String, status: String = "notStarted",
        importance: String = "normal", due: String? = nil,
        reminder: String? = nil, completed: Bool = false
    ) {
        self.taskId = taskId
        self.title = title
        self.status = status
        self.importance = importance
        self.due = due
        self.reminder = reminder
        self.completed = completed
    }

    /// No-offset stamp read as UTC, shifted to local (ChatMessage rules).
    public var displayDue: String? {
        due.map { ChatMessage.shortTime($0) }
    }
}

public struct ReminderTasksResponse: Decodable, Sendable {
    public let ok: Bool
    public let list_id: String?
    public let tasks: [ReminderTask]
}

/// `{ok,task}` from `ostmac_reminder_add` / `ostmac_reminder_done`.
public struct ReminderTaskResult: Decodable, Sendable {
    public let ok: Bool
    public let task: ReminderTask
}

// MARK: - Meetings (om-meet-join lane: upcoming via Graph calendarView)

/// One upcoming meeting from `CoreReads.meetings`: `{"id","subject",
/// "start?","end?","join_url?","organizer?","is_online"}`.
public struct MeetingItem: Codable, Sendable, Identifiable, Equatable {
    public var id: String { meetingId }
    public let meetingId: String
    public internal(set) var subject: String
    /// Local wall clock (`TimeZone.current`) for Graph rows once
    /// `CalendarTime.localize` ran; demo/local rows are local already.
    public internal(set) var start: String?
    public internal(set) var end: String?
    public let joinURL: String?
    public let organizer: String?
    /// Organizer SMTP address (Graph `organizer.emailAddress.address`).
    public let organizerEmail: String?
    /// Graph `isOrganizer`: the signed-in user organizes this meeting.
    /// Identity-based; use this (not `organizer` name matching) to gate
    /// organizer-only actions such as Cancel Meeting. False when absent.
    public let isOrganizer: Bool
    public let isOnline: Bool
    /// Graph `categories` (Outlook color categories); empty when absent.
    public internal(set) var categories: [String]
    /// Graph `isAllDay`: `start`/`end` are floating dates (never shifted
    /// between time zones; `end` is the exclusive next midnight).
    public let isAllDay: Bool
    /// Graph instants as fetched (UTC wall clock). The source for
    /// re-localizing `start`/`end` when the system time zone changes;
    /// nil for demo/local rows. Refreshed by `CalendarEventPatch`
    /// when wall times change.
    public internal(set) var utcStart: String?
    public internal(set) var utcEnd: String?
    /// Graph event fields past the join basics (location, RSVP,
    /// attendees, recurrence kind, time zone); nil for old rows.
    public internal(set) var info: CalendarEventInfo?
    /// The service's online-meeting id (Graph `onlineMeeting.id`), NOT
    /// the calendar event id: attendance and capture options address
    /// `/onlineMeetings/{id}`, which the event id never names. Nil
    /// when the service supplied none (plain events, old rows) — the
    /// server-detail blocks stay hidden instead of querying the wrong
    /// meeting.
    public internal(set) var onlineMeetingID: String?

    enum CodingKeys: String, CodingKey {
        case meetingId = "id"
        case subject, start, end, organizer, categories, info
        case isAllDay = "is_all_day"
        case utcStart = "utc_start"
        case utcEnd = "utc_end"
        case organizerEmail = "organizer_email"
        case isOrganizer = "is_organizer"
        case joinURL = "join_url"
        case isOnline = "is_online"
        case onlineMeetingID = "online_meeting_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        meetingId = try c.decode(String.self, forKey: .meetingId)
        subject = try c.decode(String.self, forKey: .subject)
        start = try c.decodeIfPresent(String.self, forKey: .start)
        end = try c.decodeIfPresent(String.self, forKey: .end)
        joinURL = try c.decodeIfPresent(String.self, forKey: .joinURL)
        organizer = try c.decodeIfPresent(String.self, forKey: .organizer)
        organizerEmail = try c.decodeIfPresent(String.self, forKey: .organizerEmail)
        isOrganizer = try c.decodeIfPresent(Bool.self, forKey: .isOrganizer) ?? false
        isOnline = try c.decode(Bool.self, forKey: .isOnline)
        categories = try c.decodeIfPresent([String].self, forKey: .categories) ?? []
        isAllDay = try c.decodeIfPresent(Bool.self, forKey: .isAllDay) ?? false
        utcStart = try c.decodeIfPresent(String.self, forKey: .utcStart)
        utcEnd = try c.decodeIfPresent(String.self, forKey: .utcEnd)
        info = try c.decodeIfPresent(CalendarEventInfo.self, forKey: .info)
        onlineMeetingID = try c.decodeIfPresent(String.self, forKey: .onlineMeetingID)
    }

    /// Host-side construction (demo data, previews).
    public init(
        meetingId: String, subject: String, start: String? = nil,
        end: String? = nil, joinURL: String? = nil,
        organizer: String? = nil, organizerEmail: String? = nil,
        isOrganizer: Bool = false, isOnline: Bool = false,
        categories: [String] = [], isAllDay: Bool = false,
        utcStart: String? = nil, utcEnd: String? = nil,
        info: CalendarEventInfo? = nil,
        onlineMeetingID: String? = nil
    ) {
        self.categories = categories
        self.isAllDay = isAllDay
        self.utcStart = utcStart
        self.utcEnd = utcEnd
        self.info = info
        self.onlineMeetingID = onlineMeetingID
        self.meetingId = meetingId
        self.subject = subject
        self.start = start
        self.end = end
        self.joinURL = joinURL
        self.organizer = organizer
        self.organizerEmail = organizerEmail
        self.isOrganizer = isOrganizer
        self.isOnline = isOnline
    }

    /// True when the row has something Join can use.
    public var isJoinable: Bool {
        guard let u = joinURL?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !u.isEmpty
    }

    /// Local wall clock (`start` is already localized) → short
    /// display. Unlike `ChatMessage.shortTime`, a no-offset stamp is
    /// read as wall time in `timeZone`, never UTC-shifted a second time.
    public var displayStart: String? {
        start.map { Self.shortWallTime($0) }
    }

    /// Wall `yyyy-MM-dd'T'HH:mm:ss` in `timeZone` → "2:12 PM" when the
    /// wall day is today (locale short clock), else the month-day +
    /// clock shape (`ChatMessage` rules without the UTC parse).
    /// Garbage renders like `shortTime`'s legacy fixed-offset slice.
    public static func shortWallTime(_ wall: String, now: Date = Date(),
                                     timeZone: TimeZone = .current,
                                     locale: Locale = .current) -> String {
        let t = wall.trimmingCharacters(in: .whitespaces)
        guard t.count >= 16 else {
            return t.isEmpty ? "?" : t
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        if let date = f.date(from: String(t.prefix(19))) {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = timeZone
            if cal.isDate(date, inSameDayAs: now) {
                return TeamsTime.clock(date, timeZone: timeZone, locale: locale)
            }
            return TeamsTime.dayTime(date, now: now, timeZone: timeZone, locale: locale)
        }
        let datePart = String(t.prefix(10))
        let clockPart: String = {
            let idx = t.index(t.startIndex, offsetBy: 11)
            let end = t.index(idx, offsetBy: 5, limitedBy: t.endIndex)
            return end.map { String(t[idx ..< $0]) } ?? String(t.dropFirst(11).prefix(5))
        }()
        let today: String = TeamsTime.dayKey(now, timeZone: timeZone)
        if datePart == today { return clockPart }
        let monthDay: String = {
            let parts = datePart.split(separator: "-")
            guard parts.count == 3 else { return datePart }
            let months = [
                "Jan", "Feb", "Mar", "Apr", "May", "Jun",
                "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
            ]
            let m = Int(parts[1]).flatMap { (1 ... 12).contains($0) ? months[$0 - 1] : nil } ?? String(parts[1])
            return "\(m) \(Int(parts[2]) ?? 0)"
        }()
        return "\(monthDay), \(clockPart)"
    }
}

public struct MeetingsResponse: Decodable, Sendable {
    public let ok: Bool
    public let meetings: [MeetingItem]

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(ok: Bool, meetings: [MeetingItem]) {
        self.ok = ok
        self.meetings = meetings
    }
}

/// Join-target classification from Swift `JoinParse` (was core FFI):
/// `{"kind","thread_id?","meeting_id?","url"}`. `kind` is
/// thread|meeting-id|url|unknown.
public struct JoinTarget: Decodable, Sendable, Equatable {
    public let kind: String
    public let threadID: String?
    public let meetingID: String?
    public let url: String

    enum CodingKeys: String, CodingKey {
        case kind, url
        case threadID = "thread_id"
        case meetingID = "meeting_id"
    }

    public init(kind: String, threadID: String? = nil, meetingID: String? = nil, url: String) {
        self.kind = kind
        self.threadID = threadID
        self.meetingID = meetingID
        self.url = url
    }

    /// True for the two kinds the Join button can act on without leaving
    /// the app flow (thread legs dial signaling; meeting-id/url open the
    /// link; unknown shows a hint and never dials).
    public var canJoinInApp: Bool { kind == "thread" }

    public var canOpenExternally: Bool { kind == "meeting-id" || kind == "url" }
}

/// `{ok,target}` from Swift `JoinParse` (was core FFI).
public struct JoinParseResponse: Decodable, Sendable {
    public let ok: Bool
    public let target: JoinTarget
}

// MARK: - Conversation (om-conv lane)

/// One chat message. Wire format from core `ostmac_messages`:
/// `{"id","sender","timestamp","content"}`.
/// `isOwn` is host-side only (core never sends it; defaults false) and
/// drives bubble alignment. The realtime lane feeds this same model into
/// `ConversationStore.ingest(_:)`; matching `id` => in-place edit update.
/// One grouped reaction count: picker emoji + number of reactors.
/// Wire format from core: `{"emoji","count","reactors"?}`. Absent on
/// old payloads. `reactors` (core-a who-reacted) may be shorter than
/// `count` — entries the wire does not name still count.
public struct ReactionCount: Codable, Sendable, Equatable {
    public let emoji: String
    public let count: Int
    /// Who reacted, when the wire names them (empty on old payloads).
    public let reactors: [Reactor]

    public init(emoji: String, count: Int, reactors: [Reactor] = []) {
        self.emoji = emoji
        self.count = count
        self.reactors = reactors
    }

    enum CodingKeys: String, CodingKey { case emoji, count, reactors }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        emoji = try c.decode(String.self, forKey: .emoji)
        count = try c.decode(Int.self, forKey: .count)
        reactors = try c.decodeIfPresent([Reactor].self, forKey: .reactors) ?? []
    }

    /// Reactor display names in wire order: the wire name, else the
    /// `resolve` lookup (roster by MRI / user id), else dropped — ids
    /// are never shown as names. Pure so the tooltip and tests share it.
    public func reactorNames(resolve: (String) -> String? = { _ in nil }) -> [String] {
        reactors.compactMap { r in
            let wire = r.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !wire.isEmpty { return wire }
            let looked = resolve(r.id)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return looked.isEmpty ? nil : looked
        }
    }
}

/// One reactor (core-a). `id` is an MRI (`8:orgid:<guid>`, native
/// chat service) or a Graph user id; `name` is "" when the wire has
/// none (resolve through `ChatRosterStore.displayName(forID:)`).
public struct Reactor: Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let name: String

    public init(id: String, name: String = "") {
        self.id = id
        self.name = name
    }
}

/// One server-echoed mention entity (ECHO-FIX: core `message_to_json`
/// `mentions[]` rows `{id, display, kind}`). Entity rows carry the wire
/// `mentionType` in `kind`; content-mined tags carry kind "".
public struct ChatMention: Codable, Sendable, Equatable {
    public let id: String
    public let display: String
    public let kind: String

    public init(id: String, display: String, kind: String) {
        self.id = id
        self.display = display
        self.kind = kind
    }
}

public struct ChatMessage: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let sender: String
    public let timestamp: String
    public var content: String
    public var isOwn: Bool
    /// Unstripped server HTML (om-convrich): mention/code mining source.
    /// Absent on old payloads, realtime ingests, and local echoes.
    public var raw: String?
    /// Host-side: set when a realtime edit rewrites `content`.
    public var edited: Bool
    /// Grouped reaction counts (om-reactions). Empty on old payloads,
    /// realtime ingests without counts, and local echoes.
    public var reactions: [ReactionCount]
    /// Parent message id for quote replies (om-replies): mined by core
    /// from the `<quote guid>` block; absent on old payloads and
    /// non-reply bubbles.
    public var reply_to: String?
    /// Deleted tombstone (fid-msgs D12): Teams keeps a gray italic
    /// "This message has been deleted." bubble instead of removing the
    /// row. Host-side only (never decoded — the wire drops deletes).
    public var deleted: Bool
    /// §106: the sender's `clientmessageid` (idempotency key). Own sends
    /// stamp it on the pending bubble; server rows and echoes carry it,
    /// so the pending bubble reconciles by it. Nil on old payloads.
    public var clientMessageID: String?
    /// Server-echoed importance (`high`/`urgent`; nil when normal or
    /// stripped). ECHO-FIX: stored under `properties.importance`.
    public var importance: String?
    /// Server-echoed announcement subject (channel posts; nil when
    /// absent). Same write/read path as importance.
    public var subject: String?
    /// Server-echoed mention entities (nil on old payloads; empty when
    /// the server stripped them). `mentions` (extension) prefers these
    /// over raw-mining; bubble tint still mines `raw`.
    public var mentionEntities: [ChatMention]?
    /// Server `cards` JSON (LOOPBUILD: nil on old payloads and
    /// cardless messages). Loop components mine from here.
    public var loopCards: String?
    /// Stable sender identity (raw `from` MRI, e.g. `8:orgid:<oid>`)
    /// when the wire carried one; nil on old payloads, local echoes,
    /// and non-MRI senders. Ownership and privileged ops consult this
    /// first — display names collide and drift.
    public var senderID: String?

    enum CodingKeys: String, CodingKey {
        case id, sender, timestamp, content, raw, reactions, reply_to
        case clientMessageID = "client_message_id"
        case importance, subject
        case mentionEntities = "mentions"
        case loopCards = "cards"
        case senderID = "sender_id"
    }

    public init(
        id: String, sender: String, timestamp: String,
        content: String, isOwn: Bool = false,
        raw: String? = nil, edited: Bool = false,
        reactions: [ReactionCount] = [],
        reply_to: String? = nil, deleted: Bool = false,
        clientMessageID: String? = nil,
        importance: String? = nil, subject: String? = nil,
        mentionEntities: [ChatMention]? = nil,
        loopCards: String? = nil, senderID: String? = nil
    ) {
        self.id = id
        self.sender = sender
        self.timestamp = timestamp
        self.content = content
        self.isOwn = isOwn
        self.raw = raw
        self.edited = edited
        self.reactions = reactions
        self.reply_to = reply_to
        self.deleted = deleted
        self.clientMessageID = clientMessageID
        self.importance = importance
        self.subject = subject
        self.mentionEntities = mentionEntities
        self.loopCards = loopCards
        self.senderID = senderID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        sender = try c.decode(String.self, forKey: .sender)
        senderID = try c.decodeIfPresent(String.self, forKey: .senderID)
        timestamp = try c.decode(String.self, forKey: .timestamp)
        content = try c.decode(String.self, forKey: .content)
        raw = try c.decodeIfPresent(String.self, forKey: .raw)
        reactions = try c.decodeIfPresent([ReactionCount].self, forKey: .reactions) ?? []
        reply_to = try c.decodeIfPresent(String.self, forKey: .reply_to)
        clientMessageID = try c.decodeIfPresent(String.self, forKey: .clientMessageID)
        importance = try c.decodeIfPresent(String.self, forKey: .importance)
        subject = try c.decodeIfPresent(String.self, forKey: .subject)
        mentionEntities = try c.decodeIfPresent([ChatMention].self, forKey: .mentionEntities)
        loopCards = try c.decodeIfPresent(String.self, forKey: .loopCards)
        isOwn = false
        edited = false
        deleted = false
    }

    /// "2026-09-22T12:53:06.9690000Z" -> local clock today ("12:53 PM"
    /// en_US) or "12:53 PM 22 Sep" older. Falls back to the raw prefix
    /// when the timestamp is missing/odd.
    public var displayTime: String {
        Self.shortTime(timestamp)
    }

    /// Server stamp -> local display clock (fid-time D8/D9): parsed to
    /// a Date, rendered in `timeZone` with the locale short style.
    public static func shortTime(
        _ iso: String, now: Date = Date(),
        timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        let trimmed = iso.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 16 else {
            return trimmed.isEmpty ? "?" : trimmed
        }
        if let date = TeamsTime.parseISO(trimmed) {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = timeZone
            if cal.isDate(date, inSameDayAs: now) {
                return TeamsTime.clock(date, timeZone: timeZone, locale: locale)
            }
            // Date first, like the chat list and day dividers.
            return TeamsTime.dayTime(date, now: now, timeZone: timeZone, locale: locale)
        }
        // Garbage >= 16 chars: legacy fixed-offset slice (unchanged
        // shape; unparseable stamps never gain a shifted day).
        let datePart = String(trimmed.prefix(10))
        let clockPart: String = {
            let idx = trimmed.index(trimmed.startIndex, offsetBy: 11)
            let end = trimmed.index(idx, offsetBy: 5, limitedBy: trimmed.endIndex)
            return end.map { String(trimmed[idx ..< $0]) } ?? String(trimmed.dropFirst(11).prefix(5))
        }()
        let today: String = TeamsTime.dayKey(now, timeZone: timeZone)
        if datePart == today { return clockPart }
        let monthDay: String = {
            let parts = datePart.split(separator: "-")
            guard parts.count == 3 else { return datePart }
            let months = [
                "Jan", "Feb", "Mar", "Apr", "May", "Jun",
                "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
            ]
            let m = Int(parts[1]).flatMap { (1 ... 12).contains($0) ? months[$0 - 1] : nil } ?? String(parts[1])
            return "\(m) \(Int(parts[2]) ?? 0)"
        }()
        return "\(monthDay), \(clockPart)"
    }
}

/// Versioned local snapshot DTO (D9): every `ChatMessage` field,
/// including the host-side semantics (`isOwn`, `edited`, `deleted`) the
/// wire form drops. The wire decoder stays untrusted (those flags always
/// decode false there); history snapshots, persisted meeting threads,
/// and archives persist this form. `v` lets future readers migrate —
/// unknown versions are rejected, never guessed.
public struct StoredChatMessage: Codable, Sendable, Equatable {
    public static let version = 1
    public var v: Int
    public var id: String
    public var sender: String
    public var timestamp: String
    public var content: String
    public var isOwn: Bool
    public var raw: String?
    public var edited: Bool
    public var reactions: [ReactionCount]
    public var reply_to: String?
    public var deleted: Bool
    public var clientMessageID: String?
    public var importance: String?
    public var subject: String?
    public var mentionEntities: [ChatMention]?
    public var loopCards: String?
    public var senderID: String?

    enum CodingKeys: String, CodingKey {
        case v
        case id, sender, timestamp, content
        case isOwn = "is_own"
        case raw, edited, reactions, reply_to
        case deleted
        case clientMessageID = "client_message_id"
        case importance, subject
        case mentionEntities = "mentions"
        case loopCards = "cards"
        case senderID = "sender_id"
    }

    public init(_ m: ChatMessage, v: Int = StoredChatMessage.version) {
        self.v = v
        id = m.id
        sender = m.sender
        timestamp = m.timestamp
        content = m.content
        isOwn = m.isOwn
        raw = m.raw
        edited = m.edited
        reactions = m.reactions
        reply_to = m.reply_to
        deleted = m.deleted
        clientMessageID = m.clientMessageID
        importance = m.importance
        subject = m.subject
        mentionEntities = m.mentionEntities
        loopCards = m.loopCards
        senderID = m.senderID
    }

    public var message: ChatMessage {
        ChatMessage(
            id: id, sender: sender, timestamp: timestamp, content: content,
            isOwn: isOwn, raw: raw, edited: edited, reactions: reactions,
            reply_to: reply_to, deleted: deleted, clientMessageID: clientMessageID,
            importance: importance, subject: subject,
            mentionEntities: mentionEntities, loopCards: loopCards,
            senderID: senderID)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        guard version == Self.version else {
            throw DecodingError.dataCorruptedError(
                forKey: .v, in: c,
                debugDescription: "unsupported StoredChatMessage v\(version)")
        }
        v = version
        id = try c.decode(String.self, forKey: .id)
        sender = try c.decode(String.self, forKey: .sender)
        timestamp = try c.decode(String.self, forKey: .timestamp)
        content = try c.decode(String.self, forKey: .content)
        isOwn = try c.decodeIfPresent(Bool.self, forKey: .isOwn) ?? false
        raw = try c.decodeIfPresent(String.self, forKey: .raw)
        edited = try c.decodeIfPresent(Bool.self, forKey: .edited) ?? false
        reactions = try c.decodeIfPresent([ReactionCount].self, forKey: .reactions) ?? []
        reply_to = try c.decodeIfPresent(String.self, forKey: .reply_to)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        clientMessageID = try c.decodeIfPresent(String.self, forKey: .clientMessageID)
        importance = try c.decodeIfPresent(String.self, forKey: .importance)
        subject = try c.decodeIfPresent(String.self, forKey: .subject)
        mentionEntities = try c.decodeIfPresent([ChatMention].self, forKey: .mentionEntities)
        loopCards = try c.decodeIfPresent(String.self, forKey: .loopCards)
        senderID = try c.decodeIfPresent(String.self, forKey: .senderID)
    }
}

/// Snapshot envelope for local message arrays (D9): versioned first,
/// legacy wire form behind it. Old caches/archives (bare `[ChatMessage]`
/// JSON / bare wire lines) still load — flags default false, exactly the
/// old behavior — while new writes preserve full model values.
public enum ChatSnapshot {
    public static let version = 1

    private struct Envelope: Codable {
        var v: Int
        var messages: [StoredChatMessage]
    }

    /// Encode a thread for local persistence (history cache entries,
    /// meeting-thread files).
    public static func encode(_ messages: [ChatMessage]) throws -> Data {
        try JSONEncoder().encode(Envelope(v: version, messages: messages.map { StoredChatMessage($0) }))
    }

    /// Decode a persisted thread: versioned snapshot first, legacy wire
    /// array behind it. Corrupt data throws from both attempts.
    public static func decode(_ data: Data) throws -> [ChatMessage] {
        if let env = try? JSONDecoder().decode(Envelope.self, from: data),
           env.v == version {
            return env.messages.map(\.message)
        }
        return try JSONDecoder().decode([ChatMessage].self, from: data)
    }

    /// One archive line for a message (full model values).
    public static func encodeLine(_ message: ChatMessage) throws -> Data {
        try JSONEncoder().encode(StoredChatMessage(message))
    }

    /// One archive line back: snapshot form, else the legacy wire form.
    public static func decodeLine(_ data: Data) throws -> ChatMessage {
        if let stored = try? JSONDecoder().decode(StoredChatMessage.self, from: data) {
            return stored.message
        }
        return try JSONDecoder().decode(ChatMessage.self, from: data)
    }
}

/// O(n) id indexes over one thread (om-s6-renderparse). The timeline
/// builds one per body-eval and shares it across its quote, receipt,
/// and strip lookups instead of scanning per bubble. First id wins,
/// matching `first(where:)` / `firstIndex(where:)` on duplicate ids.
public struct MessageIndex: Sendable {
    public let byID: [String: ChatMessage]
    public let position: [String: Int]

    public init(_ messages: [ChatMessage]) {
        var by: [String: ChatMessage] = [:]
        var pos: [String: Int] = [:]
        by.reserveCapacity(messages.count)
        pos.reserveCapacity(messages.count)
        for (i, m) in messages.enumerated() {
            if by[m.id] == nil {
                by[m.id] = m
                pos[m.id] = i
            }
        }
        self.byID = by
        self.position = pos
    }
}

public struct MessagesResponse: Decodable, Sendable {
    public let ok: Bool
    public let chat_id: String?
    public let messages: [ChatMessage]
    /// Opaque cursor for the next older page; nil when history is exhausted.
    /// Absent (nil) on old core builds — treat as end of history.
    public let page_token: String?

    /// Host-side construction (demo data, MCP mocks). Wire decoding is untouched.
    public init(ok: Bool, chat_id: String?, messages: [ChatMessage], page_token: String? = nil) {
        self.ok = ok
        self.chat_id = chat_id
        self.messages = messages
        self.page_token = page_token
    }
}

/// §106 verify answer (`ostmac_find_client_message`).
public struct FindClientMessageResponse: Decodable, Sendable {
    public let ok: Bool
    public let found: Bool
    public let message: ChatMessage?
}

public struct SendResponse: Decodable, Sendable {
    public let ok: Bool
    public let chat_id: String?
    /// §106: server id of the posted message (idempotent posts only, and
    /// only when the answer named it).
    public let id: String?
    /// §106: the client message id the post carried.
    public let client_message_id: String?

    /// Host-side construction (MCP mocks). Wire decoding is untouched.
    public init(ok: Bool, chat_id: String?, id: String? = nil, client_message_id: String? = nil) {
        self.ok = ok
        self.chat_id = chat_id
        self.id = id
        self.client_message_id = client_message_id
    }
}

/// E1 shapes answer (`ostmac_loop_shapes`): the cards string plus
/// the message body (object + its JSON string for preview).
public struct LoopShapesResponse: Decodable, Sendable {
    public let ok: Bool
    public let cards: String?
    public let body_string: String?
}

/// S1 page-read answer (`ostmac_loop_page_read`).
public struct LoopPageResponse: Decodable, Sendable {
    public let ok: Bool
    public let html: String?
}

/// `{ok,chat_id,message_id}` from `ostmac_edit`.
public struct EditResponse: Decodable, Sendable {
    public let ok: Bool
    public let chat_id: String?
    public let message_id: String?

    public init(ok: Bool, chat_id: String? = nil, message_id: String? = nil) {
        self.ok = ok
        self.chat_id = chat_id
        self.message_id = message_id
    }
}

/// `{ok,chat_id,message_id}` from `ostmac_delete`.
public struct DeleteResponse: Decodable, Sendable {
    public let ok: Bool
    public let chat_id: String?
    public let message_id: String?

    public init(ok: Bool, chat_id: String? = nil, message_id: String? = nil) {
        self.ok = ok
        self.chat_id = chat_id
        self.message_id = message_id
    }
}

// MARK: - Leave chat (om-leave-block lane)

/// `{ok,chat_id}` from `ostmac_leave` (self removed from the thread roster).
public struct LeaveResponse: Decodable, Sendable {
    public let ok: Bool
    public let chat_id: String?

    public init(ok: Bool, chat_id: String? = nil) {
        self.ok = ok
        self.chat_id = chat_id
    }
}

// MARK: - Read receipts (om-receipts lane)

/// `{ok,chat_id,message_id}` from `ostmac_mark_read`.
public struct MarkReadResponse: Decodable, Sendable {
    public let ok: Bool
    public let chat_id: String?
    public let message_id: String?

    public init(ok: Bool, chat_id: String? = nil, message_id: String? = nil) {
        self.ok = ok
        self.chat_id = chat_id
        self.message_id = message_id
    }
}

/// One peer read position from core `ostmac_receipts`.
/// `user` is the peer key (MRI/id, "" when unknown); `message_id` is the
/// last-read frontier; `horizon` is the raw server value.
public struct ReadReceipt: Decodable, Sendable, Equatable {
    public let user: String
    public let message_id: String
    public let horizon: String?

    public init(user: String, message_id: String, horizon: String? = nil) {
        self.user = user
        self.message_id = message_id
        self.horizon = horizon
    }
}

public struct ReceiptsResponse: Decodable, Sendable {
    public let ok: Bool
    public let thread_id: String?
    public let receipts: [ReadReceipt]

    public init(ok: Bool, thread_id: String? = nil, receipts: [ReadReceipt] = []) {
        self.ok = ok
        self.thread_id = thread_id
        self.receipts = receipts
    }
}

// MARK: - Message search (om-ja-search lane: Graph /search/query)

/// One message hit from core `ostmac_search`. `chatID` is the conversation
/// to open (the chat thread, or the channel id for channel hits, which
/// carry no chat id). `id` composites both so rows stay unique when two
/// chats share a message id.
public struct SearchHit: Decodable, Sendable, Identifiable, Equatable {
    public var id: String { "\(chatID):\(messageID)" }
    public let messageID: String
    public let chatID: String
    public let teamID: String?
    public let channelID: String?
    public let sender: String
    public let timestamp: String
    public let preview: String
    public let subject: String?

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case chatID = "chat_id"
        case teamID = "team_id"
        case channelID = "channel_id"
        case sender, timestamp, preview, subject
    }

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(
        messageID: String, chatID: String,
        teamID: String? = nil, channelID: String? = nil,
        sender: String, timestamp: String,
        preview: String, subject: String? = nil
    ) {
        self.messageID = messageID
        self.chatID = chatID
        self.teamID = teamID
        self.channelID = channelID
        self.sender = sender
        self.timestamp = timestamp
        self.preview = preview
        self.subject = subject
    }

    /// Server stamp shifted to local (ChatMessage rules; "9:12 AM 22 Sep" en_US/UTC).
    public var displayTime: String {
        ChatMessage.shortTime(timestamp)
    }
}

/// One `from`/`size` window from core `ostmac_search`. `next_from` (nil
/// when exhausted) chains the next window via `from`.
public struct SearchResponse: Decodable, Sendable {
    public let ok: Bool
    public let query: String?
    public let from: Int?
    public let size: Int?
    public let total: Int?
    public let more: Bool
    public let next_from: Int?
    public let hits: [SearchHit]

    /// Host-side construction (demo data, previews). Wire decoding is untouched.
    public init(
        ok: Bool, query: String? = nil, from: Int? = nil, size: Int? = nil,
        total: Int? = nil, more: Bool, next_from: Int? = nil, hits: [SearchHit]
    ) {
        self.ok = ok
        self.query = query
        self.from = from
        self.size = size
        self.total = total
        self.more = more
        self.next_from = next_from
        self.hits = hits
    }
}

// MARK: - Rich media (om-richmedia lane)

/// One fetched inline image: base64 bytes + the server's content type.
public struct MediaResponse: Decodable, Sendable {
    public let ok: Bool
    public let data_base64: String
    public let content_type: String?

    /// Host-side construction (tests, mock fetchers). Wire decoding untouched.
    public init(ok: Bool, data_base64: String, content_type: String? = nil) {
        self.ok = ok
        self.data_base64 = data_base64
        self.content_type = content_type
    }
}

// MARK: - Shared files (om-shared lane)

/// One shared file from core `ostmac_files` (Graph driveItem projection).
/// `download_url` is a pre-authenticated short-lived URL: Swift downloads
/// directly (no bearer). `drive_id`+`id` drive `ostmac_files_download`
/// when the pre-signed URL expired.
public struct SharedFile: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let size: UInt64
    public let mime: String?
    public let web_url: String?
    public let download_url: String?
    public let drive_id: String?
    public let created: String?
    public let modified: String?
    public let sender: String?
    /// File-attachment GUID from the driveItem eTag (om-inline-docs): the
    /// bubble-match key for `<attachment id>` refs. Nil on old core builds
    /// and for items whose eTag carries no GUID.
    public let attachment_id: String?
    /// Folder flag from core `is_folder` (om-i5-folders). Nil on old core
    /// payloads (no key) — decode with `isFolder`, never force-unwrap.
    public let is_folder: Bool?
    /// Sharing link from createLink (om-i1-links). Nil at list time: core
    /// never fills it; the store caches the created link per file id.
    /// Optional so old core payloads (no key) still decode.
    public let share_url: String?
    /// Conversation the file was shared in ("Design Sync",
    /// "Team > #General"): stamped by the Files list per leg and by file
    /// search from the Files index (core-b). Nil when unknown (drive-only
    /// files, search hits outside the indexed conversations).
    public let source_name: String?
    /// Chat/channel id of `source_name` (jump target). Nil when unknown.
    public let source_id: String?

    public init(
        id: String, name: String, size: UInt64 = 0,
        mime: String? = nil, web_url: String? = nil,
        download_url: String? = nil, drive_id: String? = nil,
        created: String? = nil, modified: String? = nil,
        sender: String? = nil, attachment_id: String? = nil,
        is_folder: Bool? = nil, share_url: String? = nil,
        source_name: String? = nil, source_id: String? = nil
    ) {
        self.source_name = source_name
        self.source_id = source_id
        self.id = id
        self.name = name
        self.size = size
        self.mime = mime
        self.web_url = web_url
        self.download_url = download_url
        self.drive_id = drive_id
        self.created = created
        self.modified = modified
        self.sender = sender
        self.attachment_id = attachment_id
        self.is_folder = is_folder
        self.share_url = share_url
    }

    /// Copy with a sharing link attached (store caches createLink results).
    /// Disk-snapshot form (NOLOAD): the short-lived pre-authenticated
    /// download URL is never persisted.
    public var withoutDownloadURL: SharedFile {
        SharedFile(
            id: id, name: name, size: size, mime: mime,
            web_url: web_url, download_url: nil,
            drive_id: drive_id, created: created, modified: modified,
            sender: sender, attachment_id: attachment_id,
            is_folder: is_folder, share_url: share_url, source_name: source_name,
            source_id: source_id
        )
    }

    public func withShareURL(_ url: String) -> SharedFile {
        SharedFile(
            id: id, name: name, size: size, mime: mime,
            web_url: web_url, download_url: download_url,
            drive_id: drive_id, created: created, modified: modified,
            sender: sender, attachment_id: attachment_id,
            is_folder: is_folder, share_url: url, source_name: source_name,
            source_id: source_id
        )
    }

    /// Copy naming the conversation it was shared in.
    public func withSourceName(_ source: String) -> SharedFile {
        SharedFile(
            id: id, name: name, size: size, mime: mime,
            web_url: web_url, download_url: download_url,
            drive_id: drive_id, created: created, modified: modified,
            sender: sender, attachment_id: attachment_id,
            is_folder: is_folder, share_url: share_url, source_name: source,
            source_id: source_id
        )
    }

    /// Copy naming the conversation it was shared in, with its id.
    public func withSource(name: String?, id: String?) -> SharedFile {
        SharedFile(
            id: self.id, name: self.name, size: size, mime: mime,
            web_url: web_url, download_url: download_url,
            drive_id: drive_id, created: created, modified: modified,
            sender: sender, attachment_id: attachment_id,
            is_folder: is_folder, share_url: share_url, source_name: name,
            source_id: id
        )
    }

    /// True when core marked this item a folder. Missing key (old core)
    /// reads as file.
    public var isFolder: Bool { is_folder == true }

    /// "48211" -> "48 KB": Finder's file-size wording
    /// (`ByteCountFormatter`, `.file` count style, localized).
    public var sizeLabel: String {
        Self.sizeLabel(size)
    }

    public static func sizeLabel(_ bytes: UInt64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false // "0 bytes", not "Zero KB"
        return f.string(fromByteCount: Int64(clamping: bytes))
    }

    /// SF Symbol for the mime/extension (doc, image, film, music, archive).
    public var iconName: String {
        Self.iconName(mime: mime, filename: name)
    }

    public static func iconName(mime: String?, filename: String) -> String {
        let m = (mime ?? "").lowercased()
        if m.hasPrefix("image/") { return "photo" }
        if m.hasPrefix("video/") { return "film" }
        if m.hasPrefix("audio/") { return "music.note" }
        if m == "application/pdf" { return "doc.richtext" }
        if m.contains("zip") || m.contains("tar") || m.contains("gzip") { return "archivebox" }
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "gif", "heic", "webp": return "photo"
        case "mov", "mp4", "m4v": return "film"
        case "mp3", "m4a", "wav": return "music.note"
        case "pdf": return "doc.richtext"
        case "zip", "tar", "gz": return "archivebox"
        case "doc", "docx", "pages", "txt", "md": return "doc.text"
        case "xls", "xlsx", "numbers", "csv": return "tablecells"
        case "ppt", "pptx", "key": return "rectangle.on.rectangle"
        default: return "doc"
        }
    }
}

public struct SharedFilesResponse: Decodable, Sendable {
    public let ok: Bool
    public let chat_id: String?
    public let files: [SharedFile]

    public init(ok: Bool, chat_id: String? = nil, files: [SharedFile]) {
        self.ok = ok
        self.chat_id = chat_id
        self.files = files
    }
}

public struct SharedFileUploadResponse: Decodable, Sendable {
    public let ok: Bool
    public let file: SharedFile
}

public struct SharedFileDownloadResponse: Decodable, Sendable {
    public let ok: Bool
    public let path: String
    public let bytes: UInt64
}

/// One folder's children from core `ostmac_files_children`
/// (om-i5-folders): files AND subfolders, unfiltered. Folders drill in
/// via `sharedChildren(driveID:itemID:)` with their own `drive_id`+`id`.
public struct SharedFileChildrenResponse: Decodable, Sendable {
    public let ok: Bool
    public let drive_id: String?
    public let item_id: String?
    public let files: [SharedFile]

    public init(ok: Bool, drive_id: String? = nil, item_id: String? = nil, files: [SharedFile]) {
        self.ok = ok
        self.drive_id = drive_id
        self.item_id = item_id
        self.files = files
    }
}

/// Sharing-link result from core `ostmac_files_link` (om-i1-links):
/// view-only link for one driveItem. `scope` echoes the applied scope
/// (organization|anonymous).
public struct SharedFileLinkResponse: Decodable, Sendable {
    public let ok: Bool
    public let link: String
    public let scope: String?

    public init(ok: Bool, link: String, scope: String? = nil) {
        self.ok = ok
        self.link = link
        self.scope = scope
    }
}

// MARK: - Drive recents (top10-files lane)

/// One drive-recents window from core `ostmac_files_recents`:
/// `{"ok","files":[...]}`. Rows reuse ``SharedFile`` (the Shared tab
/// shape), files only, sender None — the unified Files surface's
/// OneDrive/SharePoint leg.
public struct DriveRecentsResponse: Decodable, Sendable {
    public let ok: Bool
    public let files: [SharedFile]

    /// Host-side construction (demo data, mock fetchers).
    public init(ok: Bool, files: [SharedFile]) {
        self.ok = ok
        self.files = files
    }
}

// MARK: - File + people search (om-jb-filesearch lane)

/// One OneDrive search window from core `ostmac_file_search`:
/// `{"ok","query","files":[...]}`. Rows reuse ``SharedFile`` (the
/// Shared tab shape), so palette rows render with `iconName`/`sizeLabel`.
public struct FileSearchResponse: Decodable, Sendable {
    public let ok: Bool
    public let query: String?
    public let files: [SharedFile]

    /// Host-side construction (demo data, mock searchers).
    public init(ok: Bool, query: String? = nil, files: [SharedFile]) {
        self.ok = ok
        self.query = query
        self.files = files
    }
}

/// One directory search window from core `ostmac_people_search`:
/// `{"ok","query","people":[...]}`. Rows reuse ``TeamMember`` (the
/// roster shape) with empty roles — directory hits carry no team role.
public struct PeopleSearchResponse: Decodable, Sendable {
    public let ok: Bool
    public let query: String?
    public let people: [TeamMember]

    /// Host-side construction (demo data, mock searchers).
    public init(ok: Bool, query: String? = nil, people: [TeamMember]) {
        self.ok = ok
        self.query = query
        self.people = people
    }
}

// MARK: - File versions (om-i2-versions lane)

/// One file version from core `ostmac_file_versions` (Graph
/// driveItemVersion projection, newest first). `modified_by` is the
/// last-modifier display name; both optionals are nil on sparse items.
public struct FileVersion: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let size: UInt64
    public let modified: String?
    public let modified_by: String?

    public init(
        id: String, size: UInt64 = 0,
        modified: String? = nil, modified_by: String? = nil
    ) {
        self.id = id
        self.size = size
        self.modified = modified
        self.modified_by = modified_by
    }

    /// "48211" -> "47.1 KB" (shared files scale).
    public var sizeLabel: String {
        SharedFile.sizeLabel(size)
    }

    /// "v3.0 · Megan Harper · 10:00 AM 20 Sep" (known parts
    /// only; the stamp renders in the chat-timestamp style, smoke
    /// F8 — never raw ISO).
    public var subtitle: String {
        var parts = ["v\(id)"]
        if let by = modified_by, !by.isEmpty { parts.append(by) }
        if let m = modified, !m.isEmpty {
            parts.append(ChatMessage.shortTime(m))
        }
        return parts.joined(separator: " · ")
    }
}

public struct FileVersionsResponse: Decodable, Sendable {
    public let ok: Bool
    public let drive_id: String?
    public let item_id: String?
    public let versions: [FileVersion]

    public init(
        ok: Bool, drive_id: String? = nil, item_id: String? = nil,
        versions: [FileVersion]
    ) {
        self.ok = ok
        self.drive_id = drive_id
        self.item_id = item_id
        self.versions = versions
    }
}

public struct FileVersionRestoreResponse: Decodable, Sendable {
    public let ok: Bool
    public let drive_id: String?
    public let item_id: String?
    public let version_id: String?

    public init(
        ok: Bool, drive_id: String? = nil, item_id: String? = nil,
        version_id: String? = nil
    ) {
        self.ok = ok
        self.drive_id = drive_id
        self.item_id = item_id
        self.version_id = version_id
    }
}

/// Rename/move result from core (updated driveItem projection).
public struct SharedFileManageResponse: Decodable, Sendable {
    public let ok: Bool
    public let file: SharedFile

    public init(ok: Bool, file: SharedFile) {
        self.ok = ok
        self.file = file
    }
}

/// Copy result from core: Graph copies async, `monitor` is the 202
/// Location URL ("" when the server omits it).
public struct SharedFileCopyResponse: Decodable, Sendable {
    public let ok: Bool
    public let monitor: String

    public init(ok: Bool, monitor: String) {
        self.ok = ok
        self.monitor = monitor
    }
}

/// Delete result from core (echoes the removed item id).
public struct SharedFileDeleteResponse: Decodable, Sendable {
    public let ok: Bool
    public let id: String

    public init(ok: Bool, id: String) {
        self.ok = ok
        self.id = id
    }
}

/// Upload-progress gauge from core `ostmac_files_upload_progress`
/// (om-i4-bigup): pure read, polled while an upload spinner runs.
/// `active` is true only while a core upload is in flight.
public struct UploadProgressResponse: Decodable, Sendable {
    public let ok: Bool
    public let uploaded: UInt64
    public let total: UInt64
    public let percent: UInt64
    public let active: Bool

    /// Host-side construction (mock progress fetchers).
    public init(ok: Bool, uploaded: UInt64, total: UInt64, percent: UInt64, active: Bool) {
        self.ok = ok
        self.uploaded = uploaded
        self.total = total
        self.percent = percent
        self.active = active
    }
}

// MARK: - Presence (om-presence lane)

/// Own presence from `CoreReads.presence` / `ostmac_presence_set`
/// (Graph /me/presence): availability ∈ Available, Busy, DoNotDisturb,
/// Away, Offline, PresenceUnknown (+ future server values, passed through).
public struct PresenceResponse: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let availability: String
    public let activity: String
    /// Own status note (unified presence); nil when unset.
    public let statusMessage: String?
    public let outOfOffice: Bool?
    public let outOfOfficeNote: String?

    /// Host-side construction (demo data, previews, mock fetchers).
    public init(ok: Bool, availability: String, activity: String, statusMessage: String? = nil,
                outOfOffice: Bool? = nil, outOfOfficeNote: String? = nil) {
        self.ok = ok
        self.availability = availability
        self.activity = activity
        self.statusMessage = statusMessage
        self.outOfOffice = outOfOffice
        self.outOfOfficeNote = outOfOfficeNote
    }
}

/// One other user's presence from core `ostmac_presence_user`
/// (Graph /users/{id}/presence). Same shape as own, plus the echoed id.
public struct UserPresenceResponse: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let id: String
    public let availability: String
    public let activity: String
    /// Status note (unified presence); nil when unset or expired.
    public let statusMessage: String?
    public let outOfOffice: Bool?
    public let outOfOfficeNote: String?

    /// Host-side construction (demo data, previews, mock fetchers).
    public init(ok: Bool, id: String, availability: String, activity: String, statusMessage: String? = nil,
                outOfOffice: Bool? = nil, outOfOfficeNote: String? = nil) {
        self.ok = ok
        self.id = id
        self.availability = availability
        self.activity = activity
        self.statusMessage = statusMessage
        self.outOfOffice = outOfOffice
        self.outOfOfficeNote = outOfOfficeNote
    }

    /// Card form (note + out-of-office).
    public var contactPresence: ContactPresence {
        ContactPresence(availability: availability, activity: activity, statusMessage: statusMessage,
                        outOfOffice: outOfOffice ?? false, outOfOfficeNote: outOfOfficeNote)
    }
}

// MARK: - MRI resolution (om-steal-ids lane)

/// Graph user behind a Teams MRI, from core `ostmac_resolve_mri`
/// (Graph /users/{aad-oid}). `email` is nil for guests (no mail).
public struct ResolveMriResponse: Decodable, Sendable {
    public let ok: Bool
    public let id: String
    public let email: String?
    public let display_name: String

    /// Host-side construction (mock fetchers, caches).
    public init(ok: Bool, id: String, email: String?, display_name: String) {
        self.ok = ok
        self.id = id
        self.email = email
        self.display_name = display_name
    }
}

// MARK: - Token health (om-steal-ids lane)

/// One timed probe in a health report (port of teams-access
/// `HealthProbeResult`: name/ok/status/detail/durationMs).
public struct HealthProbe: Sendable, Equatable {
    public let name: String
    public let ok: Bool
    public let status: Int?
    public let detail: String
    public let durationMs: Int

    public init(name: String, ok: Bool, status: Int? = nil, detail: String, durationMs: Int) {
        self.name = name
        self.ok = ok
        self.status = status
        self.detail = detail
        self.durationMs = durationMs
    }
}

/// Overall health verdict (teams-access `overall`, verbatim).
public enum HealthOverall: String, Sendable {
    case ok, degraded, broken
}

/// One audience token slot in a health report (offline, from status).
public struct HealthToken: Sendable, Equatable {
    public let audience: String
    public let present: Bool
    public let expired: Bool

    public init(audience: String, present: Bool, expired: Bool) {
        self.audience = audience
        self.present = present
        self.expired = expired
    }

    public var state: String {
        !present ? "missing" : expired ? "expired" : "fresh"
    }
}

/// Full diagnostics report: offline per-audience token slots + live
/// probe results + verdict. Built host-side (no core envelope).
public struct HealthReport: Sendable {
    public let overall: HealthOverall
    public let tokens: [HealthToken]
    public let probes: [HealthProbe]
    public let accountUPN: String?

    public init(overall: HealthOverall, tokens: [HealthToken], probes: [HealthProbe], accountUPN: String? = nil) {
        self.overall = overall
        self.tokens = tokens
        self.probes = probes
        self.accountUPN = accountUPN
    }
}

// MARK: - Notes (om-notes lane: OneNote read + paragraph append)

/// One OneNote notebook. Wire format from core `ostmac_notes`:
/// `{"id","name"}`.
public struct NotebookItem: Decodable, Sendable, Identifiable, Equatable {
    public var id: String { notebookId }
    public let notebookId: String
    public let name: String

    enum CodingKeys: String, CodingKey {
        case notebookId = "id"
        case name
    }

    /// Host-side construction (demo data, previews, mock fetchers).
    public init(notebookId: String, name: String) {
        self.notebookId = notebookId
        self.name = name
    }
}

public struct NotebooksResponse: Decodable, Sendable {
    public let ok: Bool
    public let notebooks: [NotebookItem]

    /// Host-side construction (demo data, previews, mock fetchers).
    public init(ok: Bool, notebooks: [NotebookItem]) {
        self.ok = ok
        self.notebooks = notebooks
    }
}

/// One OneNote page (metadata; content arrives via `ostmac_note_page`).
public struct NotePageItem: Decodable, Sendable, Identifiable, Equatable {
    public var id: String { pageId }
    public let pageId: String
    public let title: String
    public let updated: String?

    enum CodingKeys: String, CodingKey {
        case pageId = "id"
        case title, updated
    }

    /// Host-side construction (demo data, previews, mock fetchers).
    public init(pageId: String, title: String, updated: String? = nil) {
        self.pageId = pageId
        self.title = title
        self.updated = updated
    }
}

/// One OneNote section with its pages (nested by core to save round trips).
public struct NoteSectionItem: Decodable, Sendable, Identifiable, Equatable {
    public var id: String { sectionId }
    public let sectionId: String
    public let name: String
    public let pages: [NotePageItem]

    enum CodingKeys: String, CodingKey {
        case sectionId = "id"
        case name, pages
    }

    /// Host-side construction (demo data, previews, mock fetchers).
    public init(sectionId: String, name: String, pages: [NotePageItem]) {
        self.sectionId = sectionId
        self.name = name
        self.pages = pages
    }
}

public struct NoteSectionsResponse: Decodable, Sendable {
    public let ok: Bool
    public let sections: [NoteSectionItem]

    /// Host-side construction (demo data, previews, mock fetchers).
    public init(ok: Bool, sections: [NoteSectionItem]) {
        self.ok = ok
        self.sections = sections
    }
}

/// One page's content. `title` is empty when the page ships no `<title>`.
public struct NotePageResponse: Decodable, Sendable {
    public let ok: Bool
    public let id: String
    public let title: String
    public let html: String

    /// Host-side construction (demo data, previews, mock fetchers).
    public init(ok: Bool, id: String, title: String, html: String) {
        self.ok = ok
        self.id = id
        self.title = title
        self.html = html
    }
}

/// `{ok,id}` after a paragraph append.
public struct NoteAppendResponse: Decodable, Sendable {
    public let ok: Bool
    public let id: String

    /// Host-side construction (demo data, previews, mock fetchers).
    public init(ok: Bool, id: String) {
        self.ok = ok
        self.id = id
    }
}

// MARK: - Calls (om-signal lane: signaling only, no audio/video)

/// One call record from core `ostmac_call_*`. `state` is
/// placing|ringing|connected|ended|failed; `dir` is in|out.
public struct CallInfo: Decodable, Sendable, Equatable {
    public let id: String
    public let dir: String
    public let peer: String
    public let peerName: String
    public let thread: String
    public let state: String
    public let controller: String?
    public let startedAt: UInt64
    public let detail: String?
    /// True once the live media engine (ICE/SRTP/RTP) is attached.
    public let liveMedia: Bool?
    /// Unix seconds the call reached `connected` (core-stamped at accept /
    /// callee answer). The call-duration origin; `startedAt` is ring or
    /// placement time. Nil until connected.
    public let connectedAt: UInt64?
    /// Server-side capture legs (meetrecord): "recording" / "transcribing"
    /// while up, nil while idle (core omits idle legs).
    public let recState: String?
    public let trxState: String?

    enum CodingKeys: String, CodingKey {
        case id, dir, peer, thread, state, controller, detail
        case peerName = "peer_name"
        case startedAt = "started_at"
        case liveMedia = "live_media"
        case connectedAt = "connected_at"
        case recState = "rec_state"
        case trxState = "trx_state"
    }

    /// Duration origin: `connectedAt` as a Date (nil until connected).
    public var connectedDate: Date? {
        connectedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    public var isActive: Bool {
        state == "placing" || state == "ringing" || state == "connected"
    }

    /// Server-side capture legs (meetrecord).
    public var isRecording: Bool { recState == "recording" }
    public var isTranscribing: Bool { trxState == "transcribing" }

    public var displayPeer: String {
        peerName.isEmpty ? (peer.isEmpty ? thread : peer) : peerName
    }

    public init(
        id: String, dir: String, peer: String, peerName: String = "",
        thread: String = "", state: String, controller: String? = nil,
        startedAt: UInt64 = 0, detail: String? = nil, liveMedia: Bool? = nil,
        connectedAt: UInt64? = nil, recState: String? = nil, trxState: String? = nil
    ) {
        self.id = id
        self.dir = dir
        self.peer = peer
        self.peerName = peerName
        self.thread = thread
        self.state = state
        self.controller = controller
        self.startedAt = startedAt
        self.detail = detail
        self.liveMedia = liveMedia
        self.connectedAt = connectedAt
        self.recState = recState
        self.trxState = trxState
    }
}

/// `{ok, call?}` from `ostmac_call_status`.
public struct CallStatus: Decodable, Sendable {
    public let ok: Bool
    public let call: CallInfo?
}

/// Place/accept/end envelope. Only the keys the action sets are read;
/// the rest stay nil (one shape for all call actions).
public struct CallResult: Decodable, Sendable {
    public let ok: Bool
    public let placed: Bool?
    public let accepted: Bool?
    public let ended: Bool?
    public let injected: Bool?
    public let mediaAnswered: Bool?
    public let liveMedia: Bool?
    public let rejection: String?
    public let responseBytes: Int?
    public let started: Bool?
    public let stopped: Bool?
    public let recording: Bool?
    public let transcribing: Bool?
    public let transcriptionOnly: Bool?
    public let call: CallInfo?

    enum CodingKeys: String, CodingKey {
        case ok, placed, accepted, ended, injected, rejection, call
        case mediaAnswered = "media_answered"
        case liveMedia = "live_media"
        case responseBytes = "response_bytes"
        case started, stopped, recording, transcribing
        case transcriptionOnly = "transcription_only"
    }

    /// Host-side construction (demo joins, mock runners). Wire decoding is untouched.
    public init(
        ok: Bool, placed: Bool? = nil, accepted: Bool? = nil,
        ended: Bool? = nil, injected: Bool? = nil,
        mediaAnswered: Bool? = nil, liveMedia: Bool? = nil,
        rejection: String? = nil, responseBytes: Int? = nil,
        started: Bool? = nil, stopped: Bool? = nil,
        recording: Bool? = nil, transcribing: Bool? = nil,
        transcriptionOnly: Bool? = nil,
        call: CallInfo? = nil
    ) {
        self.ok = ok
        self.placed = placed
        self.accepted = accepted
        self.ended = ended
        self.injected = injected
        self.mediaAnswered = mediaAnswered
        self.liveMedia = liveMedia
        self.rejection = rejection
        self.responseBytes = responseBytes
        self.started = started
        self.stopped = stopped
        self.recording = recording
        self.transcribing = transcribing
        self.transcriptionOnly = transcriptionOnly
        self.call = call
    }
}

/// One typed call event from the feed (`calls[]` in the typed poll).
/// `kind` is incoming|end|rejected.
public struct CallEvent: Decodable, Sendable, Equatable {
    public let kind: String
    public let callID: String
    public let peer: String
    public let peerName: String
    public let detail: String?

    enum CodingKeys: String, CodingKey {
        case kind, peer, detail
        case callID = "call_id"
        case peerName = "peer_name"
    }

    public init(kind: String, callID: String, peer: String = "", peerName: String = "", detail: String? = nil) {
        self.kind = kind
        self.callID = callID
        self.peer = peer
        self.peerName = peerName
        self.detail = detail
    }
}

/// Recursive JSON value for opaque Trouter event payloads. Decodes with
/// full fidelity (notably non-integer numbers and nested objects); `value`
/// renders canonical JSON (quoted keys, order-stable) so fragments
/// round-trip instead of the old unquoted lossy strings.
public indirect enum AnyJSON: Decodable, Sendable {
    case string(String)
    case number(Double)
    case boolean(Bool)
    case null
    case array([AnyJSON])
    case object([String: AnyJSON])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let b = try? c.decode(Bool.self) { self = .boolean(b); return }
        if let n = try? c.decode(Double.self) { self = .number(n); return }
        if c.decodeNil() { self = .null; return }
        if let a = try? c.decode([AnyJSON].self) { self = .array(a); return }
        if let o = try? c.decode([String: AnyJSON].self) { self = .object(o); return }
        throw DecodingError.dataCorruptedError(
            in: c, debugDescription: "unsupported JSON")
    }

    /// Canonical JSON rendering (integral doubles unpointed, keys sorted).
    public var value: String {
        switch self {
        case let .string(s): return AnyJSON.quoted(s)
        case let .number(n):
            if n.isFinite, n == n.rounded(), abs(n) < 9_007_199_254_740_992 {
                return String(Int64(n))
            }
            return String(n)
        case let .boolean(b): return b ? "true" : "false"
        case .null: return "null"
        case let .array(a):
            return "[" + a.map(\.value).joined(separator: ",") + "]"
        case let .object(o):
            let parts = o.keys.sorted().map { key -> String in
                AnyJSON.quoted(key) + ":" + (o[key]?.value ?? "null")
            }
            return "{" + parts.joined(separator: ",") + "}"
        }
    }

    private static func quoted(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out += String(scalar)
                }
            }
        }
        return out + "\""
    }
}

/// Decode success `T` or throw the envelope error.
/// The Boolean `ok` discriminator is mandatory and read FIRST: `false`
/// throws (typed detail when the envelope carries it, generic fallback
/// otherwise), and a missing/wrong-type `ok` throws instead of attempting
/// a success decode. (Before: bare `{ok:false}` fell through and decoded
/// into all-optional payloads as success.)
public func decodeOrThrow<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    let decoder = JSONDecoder()
    guard let flag = try? decoder.decode(OkFlag.self, from: data) else {
        throw CoreCallError.failed("core answer has no Boolean 'ok'")
    }
    if !flag.ok {
        if let err = try? decoder.decode(CoreError.self, from: data) {
            throw CoreCallError.failed(err.message)
        }
        throw CoreCallError.failed("core reported failure")
    }
    return try decoder.decode(type, from: data)
}

struct OkFlag: Decodable { let ok: Bool }

public enum CoreCallError: Error, Sendable {
    case failed(String)
    /// D4: the post failed and the verify read failed too — the send may
    /// have landed. Carries the logical key so the caller can reconcile
    /// or retry the SAME send instead of minting a fresh key.
    case unknown(String, clientMessageID: String)
    case badUTF8
}
