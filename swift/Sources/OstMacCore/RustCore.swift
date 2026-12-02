// RustCore.swift — thin Swift wrapper over the ostmac-core C ABI.
import COstMac
import Foundation

public enum RustCore {
    /// Swift-native (R12 ffi-move-now B0; was `ostmac_version`).
    public static func version() -> String {
        CoreLocal.version()
    }

    /// Swift-native (R12 ffi-move-now B0; was `ostmac_init`).
    public static func initialize() -> Int32 { CoreLocal.initialize() }

    /// Swift-native (R12 ffi-move-now B0; was `ostmac_status`).
    public static func status() throws -> StatusResponse {
        try CoreLocal.status()
    }

    // MARK: - Account profiles (d1-accounts)

    /// Auth status for one account profile (no active switch).
    /// Swift-native (R12 ffi-move-now B0; was `ostmac_status_for`).
    public static func status(profile: String) throws -> StatusResponse {
        try CoreLocal.status(profile: profile)
    }

    /// Switch the core's active account profile. Every profile-agnostic
    /// path (clients, trouter, legacy entry points) follows it.
    public static func profileSet(_ profile: String) throws -> ProfileResponse {
        try profile.withCheckedCString { ptr in
            try call(ostmac_profile_set(ptr), as: ProfileResponse.self)
        }
    }

    /// Current active profile id (pure core read, no network).
    /// Swift-native (R12 ffi-move-now B0; was `ostmac_profile_active`).
    public static func profileActive() throws -> ProfileResponse {
        try CoreLocal.profileActive()
    }

    /// Device-code start for one account profile (polled tokens land there).
    /// Swift-native (R14 om-later-b18 B18; was `ostmac_device_start_for`).
    public static func deviceStart(profile: String) throws -> DeviceStart {
        try SyncBridge.run {
            try await DeviceAuth.deviceStart(
                profile: profile, store: DeviceAuth.productionStore(),
                fetcher: URLSessionTokenFetcher.shared
            )
        }
    }

    /// Browser-capture start for one account profile.
    public static func browserStart(profile: String) throws -> AuthCodeStart {
        try profile.withCheckedCString { ptr in
            try call(ostmac_authcode_start_for(ptr), as: AuthCodeStart.self)
        }
    }

    /// Current user for one account profile (no active switch).
    /// Swift-native (R14 om-later-b4 B4; was `ostmac_whoami_for`).
    public static func whoami(profile: String) throws -> WhoamiResponse {
        try CoreReads.whoami(profile: profile)
    }

    /// Refresh one account profile's tokens (no active switch).
    public static func refresh(profile: String) throws -> RefreshResponse {
        try profile.withCheckedCString { ptr in
            try call(ostmac_refresh_for(ptr), as: RefreshResponse.self)
        }
    }

    /// Swift half of the account-qualified sign-out transaction (P2-B03):
    /// drop the profile's Swift token blob (+TOML mirror + logout tombstone),
    /// pending device sessions, and read caches. Runs under the sessions
    /// lock (the logout owner), so an in-flight login commit cannot land
    /// between the session drop and the store clear. The logout marker fails
    /// closed: a store-clear failure throws, so sign-out never reports clean
    /// with credentials still on disk. Call AFTER the FFI core clear, with
    /// the profile captured BEFORE the FFI.
    static func clearSignOutState(profile: String, store: any TokenStore) throws {
        let outgoing = TomlConfig.normalize(profile)
        try DeviceAuth.Sessions.logout(profile: outgoing, store: store)
        CoreReads.whoamiCacheClear(profile: outgoing)
        CoreReads.teamsCacheClear()
    }

    /// Sign one account profile out (clears its tokens, deletes a
    /// non-default profile file; other profiles untouched).
    public static func signOut(profile: String) throws -> SignOutResponse {
        // Capture the outgoing profile BEFORE the FFI: the active profile
        // may move under us, and the Swift clear must target the account that
        // was actually signed out (P2-B03).
        let outgoing = TomlConfig.normalize(profile)
        do {
            let resp = try outgoing.withCheckedCString { ptr in
                try call(ostmac_sign_out_for(ptr), as: SignOutResponse.self)
            }
            try clearSignOutState(
                profile: outgoing, store: DeviceAuth.productionStore()
            )
            return resp
        } catch {
            // The FFI always ran the core clear first: still retire Swift-side
            // credentials best-effort, then report the original failure.
            if let store = try? DeviceAuth.productionStore() {
                try? clearSignOutState(profile: outgoing, store: store)
            }
            throw error
        }
    }

    /// Swift-native (R14 om-later-b18 B18; was `ostmac_device_start`).
    public static func deviceStart() throws -> DeviceStart {
        try deviceStart(profile: CoreLocal.activeProfileID())
    }

    /// Swift-native (R14 om-later-b18 B18; was `ostmac_device_poll`).
    public static func devicePoll(session: String) throws -> DevicePoll {
        // Tokens may land (profile untracked here): drop all Swift slots.
        defer { CoreReads.whoamiCacheClearAll(); CoreReads.teamsCacheClear() }
        return try SyncBridge.run {
            try await DeviceAuth.devicePoll(
                session: session, store: DeviceAuth.productionStore(),
                fetcher: URLSessionTokenFetcher.shared
            )
        }
    }

    public static func refresh() throws -> RefreshResponse {
        try call(ostmac_refresh(), as: RefreshResponse.self)
    }

    public static func signOut() throws -> SignOutResponse {
        // Capture the outgoing profile BEFORE the FFI (P2-B03): the active
        // profile may move under us, and the Swift-side clear must target the
        // account that was actually signed out — not whoever is active when a
        // deferred read runs.
        let outgoing = CoreLocal.activeProfileID()
        do {
            let resp = try call(ostmac_sign_out(), as: SignOutResponse.self)
            try clearSignOutState(
                profile: outgoing, store: DeviceAuth.productionStore()
            )
            return resp
        } catch {
            // The FFI always ran the core clear first: still retire Swift-side
            // credentials best-effort, then report the original failure.
            if let store = try? DeviceAuth.productionStore() {
                try? clearSignOutState(profile: outgoing, store: store)
            }
            throw error
        }
    }

    /// Browser-capture start (auth-code + PKCE, no network): returns the
    /// session + authorize URL to load in the webview.
    public static func browserStart() throws -> AuthCodeStart {
        try call(ostmac_authcode_start(), as: AuthCodeStart.self)
    }

    /// Browser-capture complete: exchanges the intercepted callback URL
    /// for tokens (state verified in core). Blocking FFI (network): call
    /// off the main thread.
    public static func browserComplete(session: String, callback: String) throws -> AuthCodeComplete {
        // Tokens land (profile untracked here): drop all Swift slots.
        defer { CoreReads.whoamiCacheClearAll(); CoreReads.teamsCacheClear() }
        return try session.withCheckedCString { sPtr in
            try callback.withCheckedCString { cPtr in
                try call(ostmac_authcode_complete(sPtr, cPtr), as: AuthCodeComplete.self)
            }
        }
    }

    /// Drop one pending browser session (cancel path; never throws fatally).
    public static func browserCancel(session: String) throws -> AuthCodeCancel {
        try session.withCheckedCString { ptr in
            try call(ostmac_authcode_cancel(ptr), as: AuthCodeCancel.self)
        }
    }

    /// Swift-native (R14 om-later-b4 B4; was `ostmac_whoami`).
    public static func whoami() throws -> WhoamiResponse {
        try CoreReads.whoami()
    }

    /// Swift-native (R14 om-later-b4 B4; was `ostmac_chats`).
    /// `profile` nil = active profile; gap-g1 passes inactive ids.
    public static func chats(limit: Int32 = 20, profile: String? = nil) throws -> ChatsResponse {
        try CoreReads.chats(limit: limit, profile: profile)
    }

    /// Next page of the chat list (`pageLink` = previous `next_link`).
    public static func chats(limit: Int32 = 50, profile: String? = nil, pageLink: String) throws -> ChatsResponse {
        try CoreReads.chats(limit: limit, profile: profile, pageLink: pageLink)
    }

    /// Swift-native (R14 om-later-b4 B4; was `ostmac_teams`).
    /// `profile` nil = active profile; hosted reads pass the window's
    /// account explicitly.
    public static func teams(profile: String? = nil) throws -> TeamsResponse {
        if let profile { return try CoreReads.teams(profile: profile) }
        return try CoreReads.teams()
    }

    /// Create one standard channel in a team (nil/blank description is
    /// dropped by core). Blocking FFI (network): call off the main thread.
    public static func channelCreate(
        teamID: String, name: String, description: String? = nil
    ) throws -> ChannelCreateResponse {
        try teamID.withCheckedCString { idPtr in
            try name.withCheckedCString { namePtr in
                try withOptionalCString(description) { descPtr in
                    try call(
                        ostmac_channel_create(idPtr, namePtr, descPtr),
                        as: ChannelCreateResponse.self)
                }
            }
        }
    }

    /// Rename / re-describe one channel (Teams middle tier PATCH). nil fields stay
    /// unchanged; a blank description clears it. Blocking FFI
    /// (network): call off the main thread.
    public static func channelUpdate(
        teamID: String, channelID: String, name: String?, description: String?
    ) throws {
        struct Ack: Decodable { let ok: Bool }
        try teamID.withCheckedCString { teamPtr in
            try channelID.withCheckedCString { chanPtr in
                try withOptionalCString(name) { namePtr in
                    try withOptionalCString(description) { descPtr in
                        _ = try call(
                            ostmac_channel_update(teamPtr, chanPtr, namePtr, descPtr),
                            as: Ack.self)
                    }
                }
            }
        }
    }

    /// Delete one channel (Teams middle tier DELETE). Blocking FFI (network): call
    /// off the main thread.
    public static func channelDelete(teamID: String, channelID: String) throws {
        struct Ack: Decodable { let ok: Bool }
        try teamID.withCheckedCString { teamPtr in
            try channelID.withCheckedCString { chanPtr in
                _ = try call(ostmac_channel_delete(teamPtr, chanPtr), as: Ack.self)
            }
        }
    }

    /// Create one channel of any membership type (`standard` when nil).
    /// Core resolves the caller as owner for private/shared when no
    /// owner is passed. Blocking FFI (network): call off the main thread.
    public static func channelCreateTyped(
        teamID: String, name: String, description: String? = nil,
        membershipType: String? = nil
    ) throws -> ChannelCreateResponse {
        try teamID.withCheckedCString { idPtr in
            try name.withCheckedCString { namePtr in
                try withOptionalCString(description) { descPtr in
                    try withOptionalCString(membershipType) { typePtr in
                        try call(
                            ostmac_channel_create_typed(idPtr, namePtr, descPtr, typePtr, nil),
                            as: ChannelCreateResponse.self)
                    }
                }
            }
        }
    }

    /// Archive one channel (Graph async POST). The flip lands after
    /// the call returns; re-read the channel to confirm. Blocking FFI
    /// (network): call off the main thread.
    public static func channelArchive(teamID: String, channelID: String) throws {
        struct Ack: Decodable { let ok: Bool }
        try teamID.withCheckedCString { teamPtr in
            try channelID.withCheckedCString { chanPtr in
                _ = try call(ostmac_channel_archive(teamPtr, chanPtr), as: Ack.self)
            }
        }
    }

    /// Restore one archived channel. Blocking FFI (network): call off
    /// the main thread.
    public static func channelUnarchive(teamID: String, channelID: String) throws {
        struct Ack: Decodable { let ok: Bool }
        try teamID.withCheckedCString { teamPtr in
            try channelID.withCheckedCString { chanPtr in
                _ = try call(ostmac_channel_unarchive(teamPtr, chanPtr), as: Ack.self)
            }
        }
    }

    /// One private/shared channel's members. Blocking FFI (network):
    /// call off the main thread.
    public static func channelMembers(teamID: String, channelID: String) throws -> ChannelMembersResponse {
        try teamID.withCheckedCString { teamPtr in
            try channelID.withCheckedCString { chanPtr in
                try call(ostmac_channel_members(teamPtr, chanPtr), as: ChannelMembersResponse.self)
            }
        }
    }

    /// Add one user to a private/shared channel. Blocking FFI
    /// (network): call off the main thread.
    public static func channelMemberAdd(
        teamID: String, channelID: String, user: String, owner: Bool = false
    ) throws -> ChannelMemberAddResponse {
        try teamID.withCheckedCString { teamPtr in
            try channelID.withCheckedCString { chanPtr in
                try user.withCheckedCString { userPtr in
                    try call(
                        ostmac_channel_member_add(teamPtr, chanPtr, userPtr, owner ? 1 : 0),
                        as: ChannelMemberAddResponse.self)
                }
            }
        }
    }

    /// Remove one membership from a private/shared channel. Blocking
    /// FFI (network): call off the main thread.
    public static func channelMemberRemove(teamID: String, channelID: String, memberID: String) throws {
        struct Ack: Decodable { let ok: Bool }
        try teamID.withCheckedCString { teamPtr in
            try channelID.withCheckedCString { chanPtr in
                try memberID.withCheckedCString { memberPtr in
                    _ = try call(
                        ostmac_channel_member_remove(teamPtr, chanPtr, memberPtr), as: Ack.self)
                }
            }
        }
    }

    /// Whether the signed-in user owns `teamID` (read-only: whoami +
    /// member list). Blocking network: call off the main thread.
    public static func isTeamOwner(teamID: String) throws -> Bool {
        let me = try whoami()
        let roster = try teamMembers(teamID: teamID)
        return roster.members.contains { $0.userId == me.id && $0.isOwner }
    }

    /// One team's member permissions + General channel id (read-only;
    /// null fields = unknown). Blocking network: call off the main thread.
    public static func teamSettings(teamID: String) throws -> TeamMemberSettings {
        try teamID.withCheckedCString { ptr in
            try call(ostmac_team_settings(ptr), as: TeamMemberSettings.self)
        }
    }

    /// One channel's moderation settings, read-only (beta Graph read;
    /// null fields = unknown). Blocking network: call off the main thread.
    /// TEAMMOD.
    public static func channelModeration(teamID: String, channelID: String) throws -> ChannelModeration {
        try teamID.withCheckedCString { teamPtr in
            try channelID.withCheckedCString { chanPtr in
                try call(ostmac_channel_moderation(teamPtr, chanPtr), as: ChannelModeration.self)
            }
        }
    }

    /// Set one channel's moderation restrictions (chat-service
    /// thread-property PUT).
    /// nil fields stay unchanged; at least one must change. Blocking
    /// network: call off the main thread. TEAMMOD.
    public static func channelModerationUpdate(
        teamID: String, channelID: String, posts: String?, replies: String?
    ) throws {
        struct Ack: Decodable { let ok: Bool }
        try teamID.withCheckedCString { teamPtr in
            try channelID.withCheckedCString { chanPtr in
                try withOptionalCString(posts) { postsPtr in
                    try withOptionalCString(replies) { repliesPtr in
                        _ = try call(
                            ostmac_channel_moderation_update(teamPtr, chanPtr, postsPtr, repliesPtr),
                            as: Ack.self)
                    }
                }
            }
        }
    }

    /// One team's privacy (backing-group visibility, read-only; null =
    /// unknown). Blocking network: call off the main thread. TEAMMOD.
    public static func teamVisibility(teamID: String) throws -> TeamVisibilityResponse {
        try teamID.withCheckedCString { ptr in
            try call(ostmac_team_visibility(ptr), as: TeamVisibilityResponse.self)
        }
    }

    /// Flip one team's privacy (middle-tier/Graph PATCH + read-back).
    /// Blocking network: call off the main thread. TEAMMOD.
    public static func teamVisibilityUpdate(teamID: String, makePrivate: Bool) throws -> TeamVisibilityResponse {
        try teamID.withCheckedCString { ptr in
            try call(ostmac_team_visibility_update(ptr, makePrivate ? 1 : 0),
                     as: TeamVisibilityResponse.self)
        }
    }

    /// Rename / re-describe one team (backing-group PATCH). Nil =
    /// unchanged; blank names never reach core. Blocking network: call
    /// off the main thread. TEAM-ADMIN.
    public static func teamUpdate(teamID: String, name: String?, description: String?) throws {
        struct Ack: Decodable { let ok: Bool }
        try teamID.withCheckedCString { teamPtr in
            try withOptionalCString(name) { namePtr in
                try withOptionalCString(description) { descPtr in
                    _ = try call(ostmac_team_update(teamPtr, namePtr, descPtr), as: Ack.self)
                }
            }
        }
    }

    /// Set one team's picture (base64 JPEG/PNG). Blocking network:
    /// call off the main thread. TEAM-ADMIN.
    public static func teamPhoto(teamID: String, base64: String) throws {
        struct Ack: Decodable { let ok: Bool }
        try teamID.withCheckedCString { teamPtr in
            try base64.withCheckedCString { photoPtr in
                _ = try call(ostmac_team_photo(teamPtr, photoPtr), as: Ack.self)
            }
        }
    }

    /// Archive one team (async server-side; re-list to confirm).
    /// Blocking network: call off the main thread. TEAM-ADMIN.
    public static func teamArchive(teamID: String) throws {
        struct Ack: Decodable { let ok: Bool }
        try teamID.withCheckedCString { ptr in
            _ = try call(ostmac_team_archive(ptr), as: Ack.self)
        }
    }

    /// Restore one archived team. Blocking network: call off the main
    /// thread. TEAM-ADMIN.
    public static func teamUnarchive(teamID: String) throws {
        struct Ack: Decodable { let ok: Bool }
        try teamID.withCheckedCString { ptr in
            _ = try call(ostmac_team_unarchive(ptr), as: Ack.self)
        }
    }

    /// Delete one team (irreversible: removes the backing M365 group).
    /// Blocking network: call off the main thread. TEAM-ADMIN.
    public static func teamDelete(teamID: String) throws {
        struct Ack: Decodable { let ok: Bool }
        try teamID.withCheckedCString { ptr in
            _ = try call(ostmac_team_delete(ptr), as: Ack.self)
        }
    }

    /// Leave one team: remove the signed-in user's own membership
    /// (whoami + member list, then one member DELETE). Blocking
    /// network: call off the main thread.
    public static func teamLeave(teamID: String) throws {
        let me = try whoami()
        let roster = try teamMembers(teamID: teamID)
        guard let mine = roster.members.first(where: { $0.userId == me.id }) else {
            throw CoreCallError.failed("You are not a member of this team.")
        }
        _ = try teamMemberRemove(teamID: teamID, memberID: mine.id)
    }

    /// Create (or re-open) a 1:1 chat with one user ref, AAD id or
    /// UPN (om-lt5-person11: person-pick opens 1:1). Blocking FFI
    /// (network): call off the main thread.
    public static func chatCreateOneToOne(user: String) throws -> ChatCreateResponse {
        try user.withCheckedCString { ptr in
            try call(ostmac_chat_create_one_to_one(ptr), as: ChatCreateResponse.self)
        }
    }

    public static func teamMembers(teamID: String) throws -> TeamMembersResponse {
        try teamID.withCheckedCString { ptr in
            try call(ostmac_team_members(ptr), as: TeamMembersResponse.self)
        }
    }

    public static func teamMemberAdd(teamID: String, user: String, owner: Bool = false) throws -> TeamMemberAddResponse {
        try teamID.withCheckedCString { teamPtr in
            try user.withCheckedCString { userPtr in
                try call(ostmac_team_member_add(teamPtr, userPtr, owner ? 1 : 0), as: TeamMemberAddResponse.self)
            }
        }
    }

    /// Join one team by id (self-enroll, blocking FFI: call off main thread).
    public static func teamJoin(teamID: String) throws -> TeamJoinResponse {
        try teamID.withCheckedCString { ptr in
            try call(ostmac_team_join(ptr), as: TeamJoinResponse.self)
        }
    }

    /// Search public (joinable) teams by name (blocking FFI + network:
    /// call off the main thread). Joined teams are included.
    public static func teamSearch(query: String, limit: Int32 = 25) throws -> PublicTeamsResponse {
        try query.withCheckedCString { ptr in
            try call(ostmac_team_search(ptr, limit), as: PublicTeamsResponse.self)
        }
    }

    /// Create one standard (private) team (Teams middle tier POST,
    /// blocking FFI: call off the main thread). Nil/blank description is
    /// sent as empty by core.
    public static func teamCreate(
        name: String, description: String? = nil
    ) throws -> TeamCreateResponse {
        try name.withCheckedCString { namePtr in
            try withOptionalCString(description) { descPtr in
                try call(
                    ostmac_team_create(namePtr, descPtr),
                    as: TeamCreateResponse.self)
            }
        }
    }

    /// One channel's pinned tabs, read-only (blocking FFI + network:
    /// call off the main thread).
    public static func tabs(channelID: String) throws -> TabsResponse {
        try channelID.withCheckedCString { ptr in
            try call(ostmac_tabs(ptr), as: TabsResponse.self)
        }
    }

    /// Add a channel tab (blocking FFI + network: call off main thread).
    /// `appID` nil selects the website app; `url` nil sends no configuration.
    public static func channelTabAdd(channelID: String, name: String, appID: String? = nil, url: String? = nil) throws -> TabManageResponse {
        try channelID.withCheckedCString { channelPtr in
            try name.withCheckedCString { namePtr in
                try withOptionalCString(appID) { appPtr in
                    try withOptionalCString(url) { urlPtr in
                        try call(
                            ostmac_channel_tab_add(channelPtr, namePtr, appPtr, urlPtr),
                            as: TabManageResponse.self)
                    }
                }
            }
        }
    }

    /// Rename a channel tab (blocking FFI + network: call off main thread).
    public static func channelTabRename(channelID: String, tabID: String, name: String) throws -> TabManageResponse {
        try channelID.withCheckedCString { channelPtr in
            try tabID.withCheckedCString { tabPtr in
                try name.withCheckedCString { namePtr in
                    try call(
                        ostmac_channel_tab_rename(channelPtr, tabPtr, namePtr),
                        as: TabManageResponse.self)
                }
            }
        }
    }

    /// Remove a channel tab (blocking FFI + network: call off main thread).
    public static func channelTabRemove(channelID: String, tabID: String) throws -> TabRemoveResponse {
        try channelID.withCheckedCString { channelPtr in
            try tabID.withCheckedCString { tabPtr in
                try call(
                    ostmac_channel_tab_remove(channelPtr, tabPtr),
                    as: TabRemoveResponse.self)
            }
        }
    }

    public static func teamMemberRemove(teamID: String, memberID: String) throws -> TeamMemberRemoveResponse {
        try teamID.withCheckedCString { teamPtr in
            try memberID.withCheckedCString { memberPtr in
                try call(ostmac_team_member_remove(teamPtr, memberPtr), as: TeamMemberRemoveResponse.self)
            }
        }
    }

    /// In-flight coalescer (launch-r2): the open/refresh/poll/catch-up
    /// paths fetch the same chat head concurrently — one fetch, shared
    /// result. Pages chain on distinct tokens, so key by token too.
    /// P2-B05: the slot is per verified account-generation (account +
    /// credential generation + resource + parameters), so two accounts
    /// sharing a chat ID never share a flight.
    private static let messagesCoalescer = SyncCoalescer<MessagesResponse>()

    /// P2-B05: coalescer slot for one account-generation's head read.
    static func messagesKey(chatID: String, limit: Int32, profile: String) -> String {
        let name = TomlConfig.normalize(profile)
        return "head:\(name):\(DeviceAuth.Sessions.epoch(for: name)):\(chatID):\(limit)"
    }

    /// P2-B05: coalescer slot for one account-generation's page read.
    static func messagesPageKey(
        chatID: String, pageToken: String, limit: Int32, profile: String
    ) -> String {
        let name = TomlConfig.normalize(profile)
        return "page:\(name):\(DeviceAuth.Sessions.epoch(for: name)):\(chatID):\(pageToken):\(limit)"
    }

    /// P2-B05: the ambient FFI read runs under whatever profile is
    /// active; if the Swift-visible active account moved across the
    /// call, the bytes may belong to another account — discard them,
    /// never deliver. (A logout→login round trip back to the same
    /// name is NOT caught here; that ABA needs a profile-bound FFI.
    /// Callers running under an explicit account pass it as
    /// `profile` so the slot is still theirs.)
    static func verifyActiveProfileStable(before: String) throws {
        guard TomlConfig.normalize(CoreLocal.activeProfileID())
            == TomlConfig.normalize(before)
        else {
            throw CoreCallError.failed(
                "messages: active account changed mid-read; discarding")
        }
    }

    /// Head messages for one chat. `profile` names the account whose
    /// data is being read (nil = ambient active); callers running
    /// under a gated account pass that account so the coalescer slot
    /// is theirs even when the persisted active profile names
    /// another account.
    public static func messages(
        chatID: String, limit: Int32 = 50, profile: String? = nil
    ) throws -> MessagesResponse {
        let claimed = TomlConfig.normalize(profile ?? CoreLocal.activeProfileID())
        let key = messagesKey(chatID: chatID, limit: limit, profile: claimed)
        let before = CoreLocal.activeProfileID()
        return try messagesCoalescer.run(key: key) {
            let resp: MessagesResponse = try chatID.withCheckedCString { ptr in
                try call(ostmac_messages(ptr, limit), as: MessagesResponse.self)
            }
            try verifyActiveProfileStable(before: before)
            return resp
        }
    }

    /// One older-history page for one chat (same account rules as
    /// `messages`).
    public static func messagesPage(
        chatID: String, pageToken: String, limit: Int32 = 50, profile: String? = nil
    ) throws -> MessagesResponse {
        let claimed = TomlConfig.normalize(profile ?? CoreLocal.activeProfileID())
        let key = messagesPageKey(
            chatID: chatID, pageToken: pageToken, limit: limit, profile: claimed)
        let before = CoreLocal.activeProfileID()
        return try messagesCoalescer.run(key: key) {
            let resp: MessagesResponse = try chatID.withCheckedCString { idPtr in
                try pageToken.withCheckedCString { tokPtr in
                    try call(ostmac_messages_page(idPtr, tokPtr, limit), as: MessagesResponse.self)
                }
            }
            try verifyActiveProfileStable(before: before)
            return resp
        }
    }

    /// Teams message search, one from/size window (blocking FFI + network:
    /// call off the main thread). `next_from` (nil when exhausted)
    /// chains the next window via `from`.
    public static func search(query: String, from: Int32 = 0, size: Int32 = 25) throws -> SearchResponse {
        try query.withCheckedCString { ptr in
            try call(ostmac_search(ptr, from, size), as: SearchResponse.self)
        }
    }

    public static func send(chatID: String, text: String) throws -> SendResponse {
        try chatID.withCheckedCString { idPtr in
            try text.withCheckedCString { textPtr in
                try call(ostmac_send(idPtr, textPtr), as: SendResponse.self)
            }
        }
    }

    /// §106: post with a caller-owned client message id (retries reuse
    /// it, so one logical send is one server message). The answer names
    /// the server id when the chat service returned it.
    public static func sendIdem(chatID: String, text: String, clientMessageID: String) throws -> SendResponse {
        try chatID.withCheckedCString { idPtr in
            try text.withCheckedCString { textPtr in
                try clientMessageID.withCheckedCString { cPtr in
                    try call(ostmac_send_idem(idPtr, textPtr, cPtr), as: SendResponse.self)
                }
            }
        }
    }

    /// §106: quote reply with a caller-owned client message id.
    public static func replyIdem(
        chatID: String, parentID: String, parentSender: String, parentText: String,
        text: String, clientMessageID: String
    ) throws -> SendResponse {
        try chatID.withCheckedCString { idPtr in
            try parentID.withCheckedCString { parentPtr in
                try parentSender.withCheckedCString { senderPtr in
                    try parentText.withCheckedCString { snippetPtr in
                        try text.withCheckedCString { textPtr in
                            try clientMessageID.withCheckedCString { cPtr in
                                try call(
                                    ostmac_reply_idem(idPtr, parentPtr, senderPtr, snippetPtr, textPtr, cPtr),
                                    as: SendResponse.self)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Stickers: send a local PNG as a sticker (AMS upload + sticker
    /// message) with a caller-owned client message id. Blocking FFI
    /// (network): call off the main thread.
    public static func stickerSend(
        chatID: String, pngPath: String, label: String, clientMessageID: String
    ) throws -> SendResponse {
        try chatID.withCheckedCString { idPtr in
            try pngPath.withCheckedCString { pathPtr in
                try label.withCheckedCString { labelPtr in
                    try clientMessageID.withCheckedCString { cPtr in
                        try call(ostmac_sticker_send(idPtr, pathPtr, labelPtr, cPtr), as: SendResponse.self)
                    }
                }
            }
        }
    }

    /// §106: channel thread reply with a caller-owned client message id.
    public static func threadReplyIdem(
        channelID: String, rootID: String, text: String, clientMessageID: String
    ) throws -> SendResponse {
        try channelID.withCheckedCString { idPtr in
            try rootID.withCheckedCString { rootPtr in
                try text.withCheckedCString { textPtr in
                    try clientMessageID.withCheckedCString { cPtr in
                        try call(ostmac_thread_reply_idem(idPtr, rootPtr, textPtr, cPtr), as: SendResponse.self)
                    }
                }
            }
        }
    }

    /// COMPOSER-B: post with importance/subject/mentions (empty = legacy
    /// body — the Rust layer guarantees bit-identity). Blocking FFI
    /// (network): call off the main thread.
    public static func sendIdemOpts(
        chatID: String, text: String, clientMessageID: String,
        importance: String, subject: String, mentionsJSON: String
    ) throws -> SendResponse {
        try chatID.withCheckedCString { idPtr in
            try text.withCheckedCString { textPtr in
                try clientMessageID.withCheckedCString { cPtr in
                    try importance.withCheckedCString { impPtr in
                        try subject.withCheckedCString { subPtr in
                            try mentionsJSON.withCheckedCString { menPtr in
                                try call(
                                    ostmac_send_idem_opts(idPtr, textPtr, cPtr, impPtr, subPtr, menPtr),
                                    as: SendResponse.self)
                            }
                        }
                    }
                }
            }
        }
    }

    /// COMPOSER-B: quote reply with importance/subject/mentions.
    /// Blocking FFI (network): call off the main thread.
    public static func replyIdemOpts(
        chatID: String, parentID: String, parentSender: String, parentText: String,
        text: String, clientMessageID: String,
        importance: String, subject: String, mentionsJSON: String
    ) throws -> SendResponse {
        try chatID.withCheckedCString { idPtr in
            try parentID.withCheckedCString { parentPtr in
                try parentSender.withCheckedCString { senderPtr in
                    try parentText.withCheckedCString { snippetPtr in
                        try text.withCheckedCString { textPtr in
                            try clientMessageID.withCheckedCString { cPtr in
                                try importance.withCheckedCString { impPtr in
                                    try subject.withCheckedCString { subPtr in
                                        try mentionsJSON.withCheckedCString { menPtr in
                                            try call(
                                                ostmac_reply_idem_opts(idPtr, parentPtr, senderPtr, snippetPtr,
                                                                       textPtr, cPtr, impPtr, subPtr, menPtr),
                                                as: SendResponse.self)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// COMPOSER-B: channel thread reply with importance/subject/mentions.
    /// Blocking FFI (network): call off the main thread.
    public static func threadReplyIdemOpts(
        channelID: String, rootID: String, text: String, clientMessageID: String,
        importance: String, subject: String, mentionsJSON: String
    ) throws -> SendResponse {
        try channelID.withCheckedCString { idPtr in
            try rootID.withCheckedCString { rootPtr in
                try text.withCheckedCString { textPtr in
                    try clientMessageID.withCheckedCString { cPtr in
                        try importance.withCheckedCString { impPtr in
                            try subject.withCheckedCString { subPtr in
                                try mentionsJSON.withCheckedCString { menPtr in
                                    try call(
                                        ostmac_thread_reply_idem_opts(idPtr, rootPtr, textPtr, cPtr,
                                                                      impPtr, subPtr, menPtr),
                                        as: SendResponse.self)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// PRAISE: post a Praise card. Blocking FFI (network): call off
    /// the main thread.
    public static func sendPraiseIdem(
        chatID: String, badge: String, recipient: String, note: String,
        sender: String, clientMessageID: String
    ) throws -> SendResponse {
        try chatID.withCheckedCString { idPtr in
            try badge.withCheckedCString { bPtr in
                try recipient.withCheckedCString { rPtr in
                    try note.withCheckedCString { nPtr in
                        try sender.withCheckedCString { sPtr in
                            try clientMessageID.withCheckedCString { cPtr in
                                try call(
                                    ostmac_send_praise_idem(idPtr, bPtr, rPtr, nPtr, sPtr, cPtr),
                                    as: SendResponse.self)
                            }
                        }
                    }
                }
            }
        }
    }

    /// LOOPBUILD: E1 shapes for one component URL + text. Pure core
    /// (no network): safe anywhere, powers the composer preview.
    public static func loopShapes(componentURL: String, text: String) throws -> LoopShapesResponse {
        try componentURL.withCheckedCString { uPtr in
            try text.withCheckedCString { tPtr in
                try call(ostmac_loop_shapes(uPtr, tPtr), as: LoopShapesResponse.self)
            }
        }
    }

    /// LOOPBUILD: post a message carrying a Loop card (E1).
    /// Blocking FFI (network): call off the main thread.
    public static func sendLoopIdem(
        chatID: String, componentURL: String, text: String, clientMessageID: String
    ) throws -> SendResponse {
        try chatID.withCheckedCString { idPtr in
            try componentURL.withCheckedCString { uPtr in
                try text.withCheckedCString { tPtr in
                    try clientMessageID.withCheckedCString { cPtr in
                        try call(
                            ostmac_loop_send_idem(idPtr, uPtr, tPtr, cPtr),
                            as: SendResponse.self)
                    }
                }
            }
        }
    }

    /// LOOPBUILD: Loop page HTML snapshot (S1). Blocking FFI
    /// (network): call off the main thread.
    public static func loopPageRead(host: String, drive: String, item: String) throws -> LoopPageResponse {
        try host.withCheckedCString { hPtr in
            try drive.withCheckedCString { dPtr in
                try item.withCheckedCString { iPtr in
                    try call(ostmac_loop_page_read(hPtr, dPtr, iPtr), as: LoopPageResponse.self)
                }
            }
        }
    }

    /// §106 verify: the newest page of `chatID` searched for the client
    /// message id (nil message = not posted, as far as that page shows).
    public static func findClientMessage(chatID: String, clientMessageID: String) throws -> FindClientMessageResponse {
        try chatID.withCheckedCString { idPtr in
            try clientMessageID.withCheckedCString { cPtr in
                try call(ostmac_find_client_message(idPtr, cPtr), as: FindClientMessageResponse.self)
            }
        }
    }

    /// Add one emoji reaction to a message (om-reactions).
    /// Blocking FFI (network): call off the main thread.
    public static func react(chatID: String, messageID: String, emoji: String) throws -> SendResponse {
        try chatID.withCheckedCString { idPtr in
            try messageID.withCheckedCString { midPtr in
                try emoji.withCheckedCString { ePtr in
                    try call(ostmac_react(idPtr, midPtr, ePtr), as: SendResponse.self)
                }
            }
        }
    }

    /// Edit one own message via core (blocking FFI: call off main thread).
    public static func edit(chatID: String, messageID: String, text: String) throws -> EditResponse {
        try chatID.withCheckedCString { idPtr in
            try messageID.withCheckedCString { midPtr in
                try text.withCheckedCString { textPtr in
                    try call(ostmac_edit(idPtr, midPtr, textPtr), as: EditResponse.self)
                }
            }
        }
    }

    /// Remove one emoji reaction from a message (om-reactions).
    /// Blocking FFI (network): call off the main thread.
    public static func removeReaction(chatID: String, messageID: String, emoji: String) throws -> SendResponse {
        try chatID.withCheckedCString { idPtr in
            try messageID.withCheckedCString { midPtr in
                try emoji.withCheckedCString { ePtr in
                    try call(ostmac_react_remove(idPtr, midPtr, ePtr), as: SendResponse.self)
                }
            }
        }
    }

    /// Post one quote reply to a chat message. `parentSender`/`parentText`
    /// attribute the quote block (core truncates the snippet + falls back
    /// on blanks). Blocking FFI (network): call off the main thread.
    public static func reply(
        chatID: String, parentID: String,
        parentSender: String, parentText: String, text: String
    ) throws -> SendResponse {
        try chatID.withCheckedCString { idPtr in
            try parentID.withCheckedCString { parentPtr in
                try parentSender.withCheckedCString { senderPtr in
                    try parentText.withCheckedCString { snippetPtr in
                        try text.withCheckedCString { textPtr in
                            try call(
                                ostmac_reply(idPtr, parentPtr, senderPtr, snippetPtr, textPtr),
                                as: SendResponse.self)
                        }
                    }
                }
            }
        }
    }

    /// Post one reply into a channel thread (core-a): lands in the reply
    /// chain under `rootID`, not as a new top-level post. Channel ids
    /// only (core rejects chats). Blocking FFI (network): off main.
    public static func threadReply(channelID: String, rootID: String, text: String) throws -> SendResponse {
        try channelID.withCheckedCString { idPtr in
            try rootID.withCheckedCString { rootPtr in
                try text.withCheckedCString { textPtr in
                    try call(ostmac_thread_reply(idPtr, rootPtr, textPtr), as: SendResponse.self)
                }
            }
        }
    }

    /// One chat's roster with owner roles (core-a). Blocking FFI
    /// (network): call off the main thread.
    public static func chatMembers(chatID: String) throws -> ChatMembersResponse {
        try chatID.withCheckedCString { ptr in
            try call(ostmac_chat_members(ptr), as: ChatMembersResponse.self)
        }
    }

    /// Create a group chat with `users` (AAD ids or UPNs; self is added
    /// by core) and an optional topic (core-a G5). Blocking FFI
    /// (network): call off the main thread.
    public static func chatCreateGroup(users: [String], topic: String?) throws -> ChatCreateResponse {
        let data = try JSONEncoder().encode(users)
        let json = String(decoding: data, as: UTF8.self)
        return try json.withCheckedCString { usersPtr in
            try withOptionalCString(topic) { topicPtr in
                try call(ostmac_chat_create_group(usersPtr, topicPtr), as: ChatCreateResponse.self)
            }
        }
    }

    /// Delete one own message via core (blocking FFI: call off main thread).
    public static func deleteMessage(chatID: String, messageID: String) throws -> DeleteResponse {
        try chatID.withCheckedCString { idPtr in
            try messageID.withCheckedCString { midPtr in
                try call(ostmac_delete(idPtr, midPtr), as: DeleteResponse.self)
            }
        }
    }

    /// Leave one group chat via core (blocking FFI: call off main thread).
    public static func leaveChat(chatID: String) throws -> LeaveResponse {
        try chatID.withCheckedCString { ptr in
            try call(ostmac_leave(ptr), as: LeaveResponse.self)
        }
    }

    /// Mark one conversation read up to a message (blocking FFI: call off
    /// the main thread). Empty ids throw via core's arg envelope.
    public static func markRead(chatID: String, messageID: String) throws -> MarkReadResponse {
        try chatID.withCheckedCString { idPtr in
            try messageID.withCheckedCString { midPtr in
                try call(ostmac_mark_read(idPtr, midPtr), as: MarkReadResponse.self)
            }
        }
    }

    /// Peer read positions for one thread (blocking FFI: call off main).
    public static func receipts(threadID: String) throws -> ReceiptsResponse {
        try threadID.withCheckedCString { ptr in
            try call(ostmac_receipts(ptr), as: ReceiptsResponse.self)
        }
    }

    /// Decoded-bytes cap for core base64 media returns (M15): the
    /// encoded length is checked BEFORE expansion, so a hostile or
    /// runaway payload throws instead of bloating to 4/3 its size.
    public static let maxMediaBytes = 64 * 1024 * 1024

    /// Base64 → bytes with a pre-expansion cap (pure, tested): at most
    /// `maxBytes` decoded (exactly `4*ceil(n/3)` chars), else throw.
    /// The post-decode count re-checks (whitespace/utf8 edge cases).
    static func validatedMediaBytes(_ base64: String, maxBytes: Int) throws -> Data {
        guard base64.utf8.count <= 4 * ((maxBytes + 2) / 3) else {
            throw CoreCallError.failed("media: core return exceeds cap")
        }
        guard let data = Data(base64Encoded: base64), data.count <= maxBytes else {
            throw CoreCallError.failed(dataIsBad(base64) ? "media: bad base64 from core" : "media: core return exceeds cap")
        }
        return data
    }

    /// True when the payload is undecodable at all (vs merely oversize).
    private static func dataIsBad(_ base64: String) -> Bool {
        Data(base64Encoded: base64) == nil
    }

    /// One fetched inline image: decoded bytes + content type, if any.
    /// Blocking FFI (network): call off the main thread.
    public static func mediaFetch(url: String) throws -> (data: Data, contentType: String?) {
        let resp: MediaResponse = try url.withCheckedCString { ptr in
            try call(ostmac_media_fetch(ptr), as: MediaResponse.self)
        }
        return (try validatedMediaBytes(resp.data_base64, maxBytes: maxMediaBytes), resp.content_type)
    }

    /// FIXPACK F7: the first `maxBytes` of an https image URL (HTTP Range,
    /// core deadline `timeoutMs`): an image-header probe. A prefix, never
    /// cached as the file. Blocking FFI (network): call off the main thread.
    public static func mediaHead(url: String, maxBytes: UInt32, timeoutMs: UInt32) throws -> Data {
        let resp: MediaResponse = try url.withCheckedCString { ptr in
            try call(ostmac_media_head(ptr, maxBytes, timeoutMs), as: MediaResponse.self)
        }
        return try validatedMediaBytes(resp.data_base64, maxBytes: Int(maxBytes))
    }

    /// OneDrive file search, one $top window (blocking FFI + network:
    /// call off the main thread). Rows reuse the Shared tab shape.
    public static func fileSearch(query: String, limit: Int32 = 25) throws -> FileSearchResponse {
        try query.withCheckedCString { ptr in
            try call(ostmac_file_search(ptr, limit), as: FileSearchResponse.self)
        }
    }

    /// Directory people search, one $top window (blocking FFI + network:
    /// call off the main thread). Rows reuse the roster shape.
    public static func peopleSearch(query: String, limit: Int32 = 25) throws -> PeopleSearchResponse {
        try query.withCheckedCString { ptr in
            try call(ostmac_people_search(ptr, limit), as: PeopleSearchResponse.self)
        }
    }

    /// One chat's pinned tabs (Graph `/chats/{id}/tabs`, read-only).
    /// Blocking FFI + network: call off the main thread.
    public static func chatTabs(chatID: String) throws -> TabsResponse {
        try chatID.withCheckedCString { ptr in
            try call(ostmac_chat_tabs(ptr), as: TabsResponse.self)
        }
    }

    /// Add a chat tab (blocking FFI + network: call off main thread).
    public static func chatTabAdd(chatID: String, name: String, appID: String? = nil, url: String? = nil) throws -> TabManageResponse {
        try chatID.withCheckedCString { chatPtr in
            try name.withCheckedCString { namePtr in
                try withOptionalCString(appID) { appPtr in
                    try withOptionalCString(url) { urlPtr in
                        try call(
                            ostmac_chat_tab_add(chatPtr, namePtr, appPtr, urlPtr),
                            as: TabManageResponse.self)
                    }
                }
            }
        }
    }

    /// Rename a chat tab (blocking FFI + network: call off main thread).
    public static func chatTabRename(chatID: String, tabID: String, name: String) throws -> TabManageResponse {
        try chatID.withCheckedCString { chatPtr in
            try tabID.withCheckedCString { tabPtr in
                try name.withCheckedCString { namePtr in
                    try call(
                        ostmac_chat_tab_rename(chatPtr, tabPtr, namePtr),
                        as: TabManageResponse.self)
                }
            }
        }
    }

    /// Remove a chat tab (blocking FFI + network: call off main thread).
    public static func chatTabRemove(chatID: String, tabID: String) throws -> TabRemoveResponse {
        try chatID.withCheckedCString { chatPtr in
            try tabID.withCheckedCString { tabPtr in
                try call(
                    ostmac_chat_tab_remove(chatPtr, tabPtr),
                    as: TabRemoveResponse.self)
            }
        }
    }

    // MARK: - Whiteboard shared boards (whiteboardbuild lane)

    /// My Azure boards (blocking FFI + network: call off main thread).
    public static func whiteboardList() throws -> WhiteboardListResponse {
        try call(ostmac_whiteboard_list(), as: WhiteboardListResponse.self)
    }

    /// Create one Azure board (blocking FFI + network: call off main thread).
    public static func whiteboardCreate(title: String? = nil) throws -> WhiteboardBoardResponse {
        try withOptionalCString(title) { ptr in
            try call(ostmac_whiteboard_create(ptr), as: WhiteboardBoardResponse.self)
        }
    }

    /// Open one Azure board (blocking FFI + network: call off main thread).
    public static func whiteboardShow(boardID: String) throws -> WhiteboardBoardResponse {
        try boardID.withCheckedCString { ptr in
            try call(ostmac_whiteboard_show(ptr), as: WhiteboardBoardResponse.self)
        }
    }

    /// Mint a share link on one Azure board (blocking FFI + network: call off main thread).
    public static func whiteboardShare(boardID: String) throws -> WhiteboardShareResponse {
        try boardID.withCheckedCString { ptr in
            try call(ostmac_whiteboard_share(ptr), as: WhiteboardShareResponse.self)
        }
    }

    /// My permissions on one Azure board (blocking FFI + network: call off main thread).
    public static func whiteboardMyPerms(boardID: String) throws -> WhiteboardPermsResponse {
        try boardID.withCheckedCString { ptr in
            try call(ostmac_whiteboard_my_perms(ptr), as: WhiteboardPermsResponse.self)
        }
    }

    /// One legacy content page, op counts only (blocking FFI + network: call off main thread).
    public static func whiteboardContent(boardID: String, cursor: String? = nil) throws -> WhiteboardContentResponse {
        try boardID.withCheckedCString { idPtr in
            try withOptionalCString(cursor) { curPtr in
                try call(
                    ostmac_whiteboard_content(idPtr, curPtr),
                    as: WhiteboardContentResponse.self)
            }
        }
    }

    /// Join one board file's delta session (blocking FFI + network: call off main thread).
    /// The socket token never crosses the FFI; the answer only says whether one was issued.
    public static func whiteboardJoin(
        siteURL: String, driveID: String, itemID: String,
        authHeader: String, displayName: String? = nil
    ) throws -> WhiteboardJoinResponse {
        try siteURL.withCheckedCString { sitePtr in
            try driveID.withCheckedCString { drivePtr in
                try itemID.withCheckedCString { itemPtr in
                    try authHeader.withCheckedCString { authPtr in
                        try withOptionalCString(displayName) { namePtr in
                            try call(
                                ostmac_whiteboard_join(sitePtr, drivePtr, itemPtr, authPtr, namePtr),
                                as: WhiteboardJoinResponse.self)
                        }
                    }
                }
            }
        }
    }

    /// Teams tab-config URLs for a board (pure core builders, no network, still blocking FFI).
    public static func whiteboardTabURLs(
        boardID: String? = nil, token: String? = nil, boardWebURL: String? = nil
    ) throws -> WhiteboardTabURLsResponse {
        try withOptionalCString(boardID) { idPtr in
            try withOptionalCString(token) { tokPtr in
                try withOptionalCString(boardWebURL) { webPtr in
                    try call(
                        ostmac_whiteboard_tab_urls(idPtr, tokPtr, webPtr),
                        as: WhiteboardTabURLsResponse.self)
                }
            }
        }
    }

    /// Tenant Fluid toggle probe (blocking FFI + network: call off main thread).
    public static func whiteboardFluidEnabled(siteURL: String, driveID: String) throws -> WhiteboardFluidResponse {
        try siteURL.withCheckedCString { sitePtr in
            try driveID.withCheckedCString { drivePtr in
                try call(
                    ostmac_whiteboard_fluid_enabled(sitePtr, drivePtr),
                    as: WhiteboardFluidResponse.self)
            }
        }
    }

    public static func sharedFiles(chatID: String, limit: Int32 = 20, includeFolders: Bool = false, teamID: String? = nil) throws -> SharedFilesResponse {
        try chatID.withCheckedCString { ptr in
            try withOptionalCString(teamID) { team in
                if team != nil {
                    try call(ostmac_files_opts_team(ptr, limit, includeFolders ? 1 : 0, team), as: SharedFilesResponse.self)
                } else if includeFolders {
                    try call(ostmac_files_opts(ptr, limit, 1), as: SharedFilesResponse.self)
                } else {
                    try call(ostmac_files(ptr, limit), as: SharedFilesResponse.self)
                }
            }
        }
    }

    /// The files one message shares (its reference attachments; each
    /// file's `attachment_id` is the body's `<attachment id>`). Blocking
    /// FFI (network): call off main.
    public static func messageFiles(chatID: String, messageID: String) throws -> SharedFilesResponse {
        try chatID.withCheckedCString { c in
            try messageID.withCheckedCString { m in
                try call(ostmac_message_files(c, m), as: SharedFilesResponse.self)
            }
        }
    }

    /// A chat's server-side pinned messages (OstMac §84; chat-service
    /// thread first, Graph fallback). Blocking FFI (network): off main.
    public static func chatPinnedMessages(chatID: String) throws -> ServerPinsResponse {
        try chatID.withCheckedCString { ptr in
            try call(ostmac_chat_pinned_messages(ptr), as: ServerPinsResponse.self)
        }
    }

    /// Unpin one Graph-sourced pin (Graph DELETE). Blocking FFI
    /// (network): off main.
    public static func chatUnpinMessage(chatID: String, pinID: String) throws {
        try chatID.withCheckedCString { c in
            try pinID.withCheckedCString { p in
                _ = try call(ostmac_chat_unpin_message(c, p), as: ServerUnpinResponse.self)
            }
        }
    }

    /// Pin one message for everyone (C6: thread `pinnedItems` PUT).
    /// Blocking FFI (network): call off main.
    public static func pinChatMessage(chatID: String, messageID: String) throws {
        try chatID.withCheckedCString { c in
            try messageID.withCheckedCString { m in
                _ = try call(ostmac_chat_pin_message(c, m), as: ServerUnpinResponse.self)
            }
        }
    }

    /// Unpin one message for everyone (C6: thread `pinnedItems` PUT
    /// minus the message). Blocking FFI (network): call off main.
    public static func unpinThreadMessage(chatID: String, messageID: String) throws {
        try chatID.withCheckedCString { c in
            try messageID.withCheckedCString { m in
                _ = try call(ostmac_chat_unpin_thread_message(c, m), as: ServerUnpinResponse.self)
            }
        }
    }

    /// One folder's children by drive+item id (om-i5-folders): files AND
    /// subfolders, unfiltered. Blocking FFI (network): call off main.
    public static func sharedChildren(driveID: String, itemID: String, limit: Int32 = 50) throws -> SharedFileChildrenResponse {
        try driveID.withCheckedCString { dPtr in
            try itemID.withCheckedCString { iPtr in
                try call(ostmac_files_children(dPtr, iPtr, limit), as: SharedFileChildrenResponse.self)
            }
        }
    }

    /// Recently accessed files across OneDrive + SharePoint, one $top
    /// window (top10-files: unified Files surface's drive leg). Blocking
    /// FFI (network): call off the main thread.
    public static func driveRecents(limit: Int32 = 25) throws -> DriveRecentsResponse {
        try call(ostmac_files_recents(limit), as: DriveRecentsResponse.self)
    }

    public static func sharedUpload(chatID: String, path: String) throws -> SharedFileUploadResponse {
        try chatID.withCheckedCString { idPtr in
            try path.withCheckedCString { pathPtr in
                try call(ostmac_files_upload(idPtr, pathPtr), as: SharedFileUploadResponse.self)
            }
        }
    }

    /// §106: chat file send carrying `clientMessageID` (a Retry reuses it
    /// with `verifyFirst`, so a file message that landed is never re-posted).
    public static func sharedUploadIdem(
        chatID: String, path: String, clientMessageID: String, verifyFirst: Bool
    ) throws -> SharedFileUploadResponse {
        try chatID.withCheckedCString { idPtr in
            try path.withCheckedCString { pathPtr in
                try clientMessageID.withCheckedCString { cPtr in
                    try call(ostmac_files_upload_idem(idPtr, pathPtr, cPtr, verifyFirst ? 1 : 0),
                             as: SharedFileUploadResponse.self)
                }
            }
        }
    }

    /// Current upload-progress gauge (pure core read, no network).
    /// Poll while an upload spinner runs. Never blocks meaningfully,
    /// but still crosses FFI: call off the main thread like every wrapper.
    public static func sharedUploadProgress() throws -> UploadProgressResponse {
        try call(ostmac_files_upload_progress(), as: UploadProgressResponse.self)
    }

    public static func sharedDownload(driveID: String, itemID: String, dest: String) throws -> SharedFileDownloadResponse {
        try driveID.withCheckedCString { dPtr in
            try itemID.withCheckedCString { iPtr in
                try dest.withCheckedCString { destPtr in
                    try call(ostmac_files_download(dPtr, iPtr, destPtr), as: SharedFileDownloadResponse.self)
                }
            }
        }
    }

    /// View-only sharing link for one driveItem (Graph createLink).
    /// scope "organization" (default) or "anonymous". Blocking FFI
    /// (network): call off the main thread.
    public static func sharedLink(driveID: String, itemID: String, scope: String = "organization") throws -> SharedFileLinkResponse {
        try driveID.withCheckedCString { dPtr in
            try itemID.withCheckedCString { iPtr in
                try scope.withCheckedCString { sPtr in
                    try call(ostmac_files_link(dPtr, iPtr, sPtr), as: SharedFileLinkResponse.self)
                }
            }
        }
    }

    public static func sharedRename(driveID: String, itemID: String, newName: String) throws -> SharedFileManageResponse {
        try driveID.withCheckedCString { dPtr in
            try itemID.withCheckedCString { iPtr in
                try newName.withCheckedCString { nPtr in
                    try call(ostmac_files_rename(dPtr, iPtr, nPtr), as: SharedFileManageResponse.self)
                }
            }
        }
    }

    /// Version history for one driveItem, newest first (blocking FFI +
    /// network: call off the main thread).
    public static func fileVersions(driveID: String, itemID: String) throws -> FileVersionsResponse {
        try driveID.withCheckedCString { dPtr in
            try itemID.withCheckedCString { iPtr in
                try call(ostmac_file_versions(dPtr, iPtr), as: FileVersionsResponse.self)
            }
        }
    }

    /// Restore one version as current (blocking FFI + network).
    public static func fileVersionRestore(
        driveID: String, itemID: String, versionID: String
    ) throws -> FileVersionRestoreResponse {
        try driveID.withCheckedCString { dPtr in
            try itemID.withCheckedCString { iPtr in
                try versionID.withCheckedCString { vPtr in
                    try call(
                        ostmac_file_version_restore(dPtr, iPtr, vPtr),
                        as: FileVersionRestoreResponse.self)
                }
            }
        }
    }

    public static func sharedMove(driveID: String, itemID: String, destFolderID: String) throws -> SharedFileManageResponse {
        try driveID.withCheckedCString { dPtr in
            try itemID.withCheckedCString { iPtr in
                try destFolderID.withCheckedCString { fPtr in
                    try call(ostmac_files_move(dPtr, iPtr, fPtr), as: SharedFileManageResponse.self)
                }
            }
        }
    }

    /// Download one old version's content to dest (blocking FFI + network).
    public static func fileVersionDownload(
        driveID: String, itemID: String, versionID: String, dest: String
    ) throws -> SharedFileDownloadResponse {
        try driveID.withCheckedCString { dPtr in
            try itemID.withCheckedCString { iPtr in
                try versionID.withCheckedCString { vPtr in
                    try dest.withCheckedCString { destPtr in
                        try call(
                            ostmac_file_version_download(dPtr, iPtr, vPtr, destPtr),
                            as: SharedFileDownloadResponse.self)
                    }
                }
            }
        }
    }

    public static func sharedCopy(driveID: String, itemID: String, destFolderID: String, newName: String?) throws -> SharedFileCopyResponse {
        try driveID.withCheckedCString { dPtr in
            try itemID.withCheckedCString { iPtr in
                try destFolderID.withCheckedCString { fPtr in
                    if let name = newName, !name.isEmpty {
                        try name.withCheckedCString { nPtr in
                            try call(ostmac_files_copy(dPtr, iPtr, fPtr, nPtr), as: SharedFileCopyResponse.self)
                        }
                    } else {
                        try call(ostmac_files_copy(dPtr, iPtr, fPtr, nil), as: SharedFileCopyResponse.self)
                    }
                }
            }
        }
    }

    public static func sharedDelete(driveID: String, itemID: String) throws -> SharedFileDeleteResponse {
        try driveID.withCheckedCString { dPtr in
            try itemID.withCheckedCString { iPtr in
                try call(ostmac_files_delete(dPtr, iPtr), as: SharedFileDeleteResponse.self)
            }
        }
    }

    /// Create a subfolder under `parentID` ("root" = drive root, resolved
    /// server-side). Blocking FFI (network): call off the main thread.
    public static func sharedMkdir(driveID: String, parentID: String, name: String) throws -> SharedFileManageResponse {
        try driveID.withCheckedCString { dPtr in
            try parentID.withCheckedCString { pPtr in
                try name.withCheckedCString { nPtr in
                    try call(ostmac_files_mkdir(dPtr, pPtr, nPtr), as: SharedFileManageResponse.self)
                }
            }
        }
    }

    /// Swift-native (R14 om-later-b4 B4; was `ostmac_presence`).
    public static func presence() throws -> PresenceResponse {
        try CoreReads.presence()
    }

    /// Swift-native (GRAPHSWEEP; was `ostmac_presence_set` → Graph
    /// setUserPreferredPresence, 403 without Presence.ReadWrite): the
    /// Teams presence service `forceavailability`.
    public static func setPresence(status: String) throws -> PresenceResponse {
        try SyncBridge.run { try await UnifiedPresence.setOwn(status: status) }
    }

    /// Swift-native (GRAPHSWEEP; was `ostmac_presence_user` → Graph
    /// /users/{id}/presence, 403 without Presence.Read.All): the Teams
    /// presence service `getpresence`.
    public static func userPresence(id: String) throws -> UserPresenceResponse {
        try SyncBridge.run { try await UnifiedPresence.one(id: id) }
    }

    public static func resolveMri(mri: String) throws -> ResolveMriResponse {
        try mri.withCheckedCString { ptr in
            try call(ostmac_resolve_mri(ptr), as: ResolveMriResponse.self)
        }
    }

    public static func reminders() throws -> RemindersResponse {
        try call(ostmac_reminders(), as: RemindersResponse.self)
    }

    public static func reminderTasks(listID: String, limit: Int32 = 50) throws -> ReminderTasksResponse {
        try listID.withCheckedCString { ptr in
            try call(ostmac_reminder_tasks(ptr, limit), as: ReminderTasksResponse.self)
        }
    }

    public static func reminderAdd(listID: String, title: String) throws -> ReminderTaskResult {
        try listID.withCheckedCString { idPtr in
            try title.withCheckedCString { titlePtr in
                try call(ostmac_reminder_add(idPtr, titlePtr), as: ReminderTaskResult.self)
            }
        }
    }

    public static func notebooks(groupID: String? = nil) throws -> NotebooksResponse {
        try withOptionalCString(groupID) { ptr in
            try call(ostmac_notes(ptr), as: NotebooksResponse.self)
        }
    }

    public static func noteSections(notebookID: String, groupID: String? = nil) throws -> NoteSectionsResponse {
        try notebookID.withCheckedCString { nbPtr in
            try withOptionalCString(groupID) { ptr in
                try call(ostmac_note_sections(nbPtr, ptr), as: NoteSectionsResponse.self)
            }
        }
    }

    public static func reminderDone(listID: String, taskID: String) throws -> ReminderTaskResult {
        try listID.withCheckedCString { idPtr in
            try taskID.withCheckedCString { taskPtr in
                try call(ostmac_reminder_done(idPtr, taskPtr), as: ReminderTaskResult.self)
            }
        }
    }

    /// Reopen one completed task (not started again).
    public static func reminderReopen(listID: String, taskID: String) throws -> ReminderTaskResult {
        try listID.withCheckedCString { idPtr in
            try taskID.withCheckedCString { taskPtr in
                try call(ostmac_reminder_reopen(idPtr, taskPtr), as: ReminderTaskResult.self)
            }
        }
    }

    /// Upcoming meetings (blocking network: call off main thread).
    /// Swift-native (R14 om-later-b4 B4; was `ostmac_meetings`).
    public static func meetings(limit: Int32 = 20) throws -> MeetingsResponse {
        try CoreReads.meetings(limit: limit)
    }

    /// Classify a pasted join string (pure parse, no network, no FFI).
    /// Swift-native (R12 ffi-move-now B1; was `ostmac_meeting_join_parse`).
    public static func meetingJoinParse(raw: String) throws -> JoinParseResponse {
        try CoreLocal.meetingJoinParse(raw: raw)
    }

    public static func notePage(pageID: String, groupID: String? = nil) throws -> NotePageResponse {
        try pageID.withCheckedCString { idPtr in
            try withOptionalCString(groupID) { ptr in
                try call(ostmac_note_page(idPtr, ptr), as: NotePageResponse.self)
            }
        }
    }

    public static func noteAppend(pageID: String, text: String, groupID: String? = nil) throws -> NoteAppendResponse {
        try pageID.withCheckedCString { idPtr in
            try text.withCheckedCString { textPtr in
                try withOptionalCString(groupID) { ptr in
                    try call(ostmac_note_append(idPtr, textPtr, ptr), as: NoteAppendResponse.self)
                }
            }
        }
    }

    /// Run `body` with a nullable C string (nil stays NULL for core).
    private static func withOptionalCString<T>(
        _ value: String?, _ body: (UnsafePointer<CChar>?) throws -> T
    ) throws -> T {
        guard let value else { return try body(nil) }
        return try value.withCheckedCString { try body($0) }
    }

    public static func trouterStart() -> Int32 { ostmac_trouter_start() }
    public static func trouterStop() -> Int32 { ostmac_trouter_stop() }

    public static func trouterPoll() throws -> TrouterPoll {
        try call(ostmac_trouter_poll(), as: TrouterPoll.self)
    }

    public static func trouterPollTyped() throws -> RealtimePoll {
        try call(ostmac_trouter_poll_typed(), as: RealtimePoll.self)
    }

    /// Blocking raw drain: waits up to `timeoutMs` for the first event
    /// (0 = poll without waiting). Blocking FFI: call off the main thread.
    public static func trouterPollWait(timeoutMs: UInt64 = 0) throws -> TrouterPoll {
        try call(ostmac_trouter_poll_wait(timeoutMs), as: TrouterPoll.self)
    }

    /// Blocking typed drain: waits up to `timeoutMs` for the first event
    /// (0 = poll without waiting). Blocking FFI: call off the main thread.
    public static func trouterPollTypedWait(timeoutMs: UInt64 = 0) throws -> RealtimePoll {
        try call(ostmac_trouter_poll_typed_wait(timeoutMs), as: RealtimePoll.self)
    }

    public static func callStatus() throws -> CallStatus {
        try call(ostmac_call_status(), as: CallStatus.self)
    }

    public static func callPlace(threadID: String, timeoutSecs: Int32 = 30) throws -> CallResult {
        try threadID.withCheckedCString { ptr in
            try call(ostmac_call_place(ptr, timeoutSecs), as: CallResult.self)
        }
    }

    public static func callEcho(timeoutSecs: Int32 = 30) throws -> CallResult {
        try call(ostmac_call_echo(timeoutSecs), as: CallResult.self)
    }

    /// Blocks up to `timeoutSecs` like callPlace; live media attaches on accept.
    public static func callPlaceLive(threadID: String, timeoutSecs: Int32 = 30) throws -> CallResult {
        try threadID.withCheckedCString { ptr in
            try call(ostmac_call_place_live(ptr, timeoutSecs), as: CallResult.self)
        }
    }

    /// Meeting join with live media, in the meeting's own call.
    public static func callJoinMeeting(_ request: MeetingJoinRequest, timeoutSecs: Int32 = 30) throws -> CallResult {
        let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        return try json.withCheckedCString { ptr in
            try call(ostmac_call_join_meeting(ptr, timeoutSecs), as: CallResult.self)
        }
    }

    /// 1:1 video call with live media (VIDEO1).
    public static func callPlaceLiveVideo(threadID: String, timeoutSecs: Int32 = 30) throws -> CallResult {
        try threadID.withCheckedCString { ptr in
            try call(ostmac_call_place_live_video(ptr, timeoutSecs), as: CallResult.self)
        }
    }

    public static func callEchoLive(timeoutSecs: Int32 = 30) throws -> CallResult {
        try call(ostmac_call_echo_live(timeoutSecs), as: CallResult.self)
    }

    public static func callAccept() throws -> CallResult {
        try call(ostmac_call_accept(), as: CallResult.self)
    }

    public static func callAcceptLive() throws -> CallResult {
        try call(ostmac_call_accept_live(), as: CallResult.self)
    }

    /// Accept the ringing call as a video call with live media (VIDEO1).
    public static func callAcceptLiveVideo() throws -> CallResult {
        try call(ostmac_call_accept_live_video(), as: CallResult.self)
    }

    public static func callEnd() throws -> CallResult {
        try call(ostmac_call_end(), as: CallResult.self)
    }

    public static func callRecordInject() throws -> CallResult {
        try call(ostmac_call_record_inject(), as: CallResult.self)
    }

    /// Start recording (full flow) or transcription only on the connected call.
    public static func callRecordStart(transcriptionOnly: Bool = false) throws -> CallResult {
        try call(ostmac_call_record_start(transcriptionOnly ? 1 : 0), as: CallResult.self)
    }

    /// Stop recording (both legs) or transcription only.
    public static func callRecordStop(transcriptionOnly: Bool = false) throws -> CallResult {
        try call(ostmac_call_record_stop(transcriptionOnly ? 1 : 0), as: CallResult.self)
    }

    // Take ownership of a Rust-allocated C string, decode, free.
    // Bytes-direct (om-perf-poll-timers): one length-delimited copy
    // straight into Data. The old String(cString:)+data(using:.utf8)
    // round-trip scanned + allocated twice and re-encoded the UTF-8
    // the core already handed us (measured 28us -> 15us per 300KB,
    // medians, same-harness both-ways; see PERF-POLL-TIMERS-PROOF).
    // Invalid UTF-8 now surfaces as a DecodingError from the decoder
    // instead of trapping in String(cString:); the core only emits
    // valid UTF-8 (Rust String), so this path is unreachable live.
    static func call<T: Decodable>(
        _ raw: UnsafeMutablePointer<CChar>?, as type: T.Type
    ) throws -> T {
        guard let raw else { throw CoreCallError.failed("null from core") }
        defer { ostmac_free(raw) }
        let data = Data(bytes: UnsafeRawPointer(raw), count: strlen(raw))
        return try decodeOrThrow(type, from: data)
    }

    /// `{ok}`-only core calls (delete/create legs that return no body).
    /// Throws the envelope error on `{ok:false}`.
    static func callVoid(_ raw: UnsafeMutablePointer<CChar>?) throws {
        struct Ok: Decodable { let ok: Bool }
        let _: Ok = try call(raw, as: Ok.self)
    }
}

extension String {
    /// `withCString` that refuses embedded NUL first. A NUL inside the
    /// Swift string would silently truncate at the FFI boundary (C reads
    /// to the first NUL), corrupting user content with no error — so
    /// reject it here. `withOptionalCString`/`withOptCString` route
    /// through this; media-surface sites call it directly. The one
    /// checked convention for ALL user/service-derived strings crossing
    /// the ABI (msg-p2d M15): every `withCString` on such a string must
    /// be this instead.
    public func withCheckedCString<T>(
        _ body: (UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        if utf8.contains(0) {
            throw CoreCallError.failed("refusing string with embedded NUL")
        }
        return try withCString(body)
    }
}

extension Substring {
    /// Same NUL refusal for slices (a `Substring.withCString` would
    /// otherwise miss the check after a mechanical conversion).
    public func withCheckedCString<T>(
        _ body: (UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        if utf8.contains(0) {
            throw CoreCallError.failed("refusing string with embedded NUL")
        }
        return try withCString(body)
    }
}
