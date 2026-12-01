// ChatListPane.swift — Chat list pane (UI-SPEC §6.2): Pinned, then
// Recent; filter narrows. Selection binds through Navigator (R3, R21).
import OstMacCore
import SwiftUI

struct ChatListPane: View {
    @ObservedObject var chats: ChatListViewModel
    @ObservedObject var unread: UnreadStore
    @ObservedObject var mentions: MentionStore
    @ObservedObject var rules: RulesStore
    @ObservedObject var snooze: SnoozeStore
    @ObservedObject var failures: SendFailures
    /// 1:1 rows badge the other person's status (§6.2, §10).
    @ObservedObject var presence: PresenceStore
    /// Filter look-back (inline indicator + its terminal state).
    @ObservedObject var pager: ChatFilterPager
    let state: ChatSectionState
    /// Combined chats+channels switch (Settings ▸ Chats, default off).
    let settings: AppSettings
    /// Teams data for the combined Channels section (nil = chat-only).
    let teams: TeamsViewModel?
    /// Channel prefs for the combined section (hidden teams/channels).
    let chanPrefs: ChannelPrefs?
    @Environment(\.windowModel) private var model

    var body: some View {
        if let model {
            content(model)
        }
    }

    @ViewBuilder
    private func content(_ m: WindowModel) -> some View {
        let forced = m.forced(.chat)
        let rows = forced == .empty ? [] : filterRules.apply(state.filter, to: chats.displayChats)
        if forced == .loading || (chats.state == .loading && chats.chats.isEmpty) {
            LoadingPane("Loading Chats\u{2026}")
        } else if forced == .error {
            // Evidence stands in for a failed load while offline; the
            // toolbar's Offline item reads the same `m.connection`.
            ErrorPane(title: "Couldn't Load Chats", message: errorMessage(nil, m)) {}
        } else if case .error(let msg) = chats.state, chats.chats.isEmpty {
            ErrorPane(title: "Couldn't Load Chats", message: errorMessage(msg, m)) { chats.refresh() }
        } else if Self.showsNoChats(rowCount: rows.count, filterAll: state.filter == .all,
                                       forcedEmpty: forced == .empty, hasMoreBelow: hasMoreBelow) {
            EmptyPane("No Chats", systemImage: "bubble.left.and.bubble.right",
                      message: "Chats you start or join appear here.") {
                Button("New Chat…") {
                    m.presentSheet(SheetRequest(ChatCommands.newChatSheet, in: .chat))
                }
            }
        } else {
            // R12: a refresh runs behind the rows on screen. One list for
            // the full and filtered rows (a filter never remounts it), so
            // clearing the filter returns without a flash.
            list(rows, m)
                .overlay {
                    if rows.isEmpty { filterEmpty }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    if state.filter != .all { filterBar(count: rows.count) }
                }
                .onExitCommand { if state.filter != .all { state.clear() } }
                .refreshStatus(chats.state == .loading, failure: Self.failure(chats.state),
                               label: "Updating Chats", retry: { chats.refresh() })
        }
    }

    private var filterRules: ChatFilterRules {
        ChatFilterRules(unread: unread, mentions: mentions, rules: rules, snooze: snooze,
                        folders: chats.folders)
    }

    /// "No Chats" needs a truly empty pane: zero visible rows under the
    /// full list (or a forced empty override), and nothing below them
    /// either. Combined channels and older pages stay available when
    /// the chat rows are empty (the old branch returned before
    /// `combinedChannels`/`pageFooter`); a forced empty override still
    /// shows the empty state.
    static func showsNoChats(rowCount: Int, filterAll: Bool, forcedEmpty: Bool,
                             hasMoreBelow: Bool) -> Bool
    {
        rowCount == 0 && (filterAll || forcedEmpty) && (forcedEmpty || !hasMoreBelow)
    }

    /// Anything below the chat rows worth keeping the list for: older
    /// pages or combined-channel rows (never a filter — the pane hides
    /// the Channels section under one).
    private var hasMoreBelow: Bool {
        if chats.hasMore { return true }
        guard state.filter == .all, settings.combinedChatsChannels,
              let teams, let prefs = chanPrefs
        else { return false }
        return !Self.channelRows(teams: teams, prefs: prefs).isEmpty
    }

    private var folderName: String? {
        if case .folder(let id) = state.filter { return chats.folders.name(for: id) }
        return nil
    }

    /// Active filter: a secondary "Filtered by" label with a small native
    /// Clear button (also Esc) that returns to the full list.
    private func filterBar(count: Int) -> some View {
        HStack(spacing: 8) {
            Label("Filtered by \(folderName ?? state.filter.title)", systemImage: "line.3.horizontal.decrease")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Button("Clear") { state.clear() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Show All Chats (Esc)")
                .accessibilityLabel("Clear \(folderName ?? state.filter.title) filter")
                .accessibilityHint("Clears the filter and shows all chats")
            Spacer(minLength: 4)
            Text(count == 1 ? "1 chat" : "\(count) chats")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    /// No row matches the filter: a themed empty state with the way
    /// back, plus the bounded look-back's indicator (it ends).
    private var filterEmpty: some View {
        EmptyPane(state.filter.emptyTitle(folderName: folderName), systemImage: "line.3.horizontal.decrease",
                  message: state.filter.emptyMessage) {
            Button("Show All Chats") { state.clear() }
            filterSearchStatus
        }
    }

    /// Inline look-back state: a small spinner while it runs; after it
    /// ends, a link for another bounded look when older chats remain.
    @ViewBuilder
    private var filterSearchStatus: some View {
        switch pager.phase {
        case .searching:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking older chats\u{2026}").font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        case .finished where chats.hasMore:
            Button("Check Older Chats") { state.searchOlder(list: chats, rules: filterRules) }
                .buttonStyle(.link)
                .font(.caption)
                .disabled(chats.isLoadingMore)
        case .idle, .finished:
            EmptyView()
        }
    }

    /// End of the loaded rows while Teams has older chats: a small
    /// spinner while the next page loads. On screen it keeps paging (the
    /// task re-runs per new page link) until the rows fill the pane.
    private var pageFooter: some View {
        HStack {
            Spacer()
            if chats.loadMoreFailed {
                // FIXPACK F9: a timed-out / failed older-page read says so.
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                    Text("Couldn\u{2019}t load older chats.").font(.caption).foregroundStyle(.secondary)
                    Button("Try Again") { Task { await chats.retryLoadMore() } }
                        .buttonStyle(.link)
                        .font(.caption)
                }
                .accessibilityElement(children: .combine)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .opacity(chats.isLoadingMore ? 1 : 0)
                    .accessibilityLabel("Loading More Chats")
                    .accessibilityHidden(!chats.isLoadingMore)
            }
            Spacer()
        }
        .frame(height: 24)
        .selectionDisabled()
        .task(id: chats.nextPageLink) { await chats.loadMore() }
    }

    /// A failed refresh behind the rows on screen (quiet notice).
    /// Double-click (or Return) on a row pops the chat out into its own
    /// window (81b718a); a single click only selects.
    static func doubleClick(_ ids: Set<String>, _ m: WindowModel) {
        if let id = ids.first { ChatWindowController.show(m, chatID: id) }
    }

    static func failure(_ state: ChatListState) -> String? {
        if case .error(let message) = state { message } else { nil }
    }

    private func list(_ rows: [ChatItem], _ m: WindowModel) -> some View {
        // Teams Favorites folder, as in Teams: its own section above
        // the rest (a chat pinned here stays under Pinned).
        let pinnedIDs = Set(chats.pins.orderedIDs)
        let split = ChatSection.splitSections(
            rows, pinnedIDs: pinnedIDs, favoriteIDs: Set(chats.folders.favoriteIDs))
        let (pinned, favorites, recent) = (split.pinned, split.favorites, split.recent)
        let now = RelativeClock.shared.now
        let shownIDs = Set(rows.map(\.id))
        let selection = Binding<String?>(
            get: { m.nav.selection(in: .chat)?.id },
            set: { id in
                // A filter hiding the open chat is not a deselect: it
                // stays open and selected when the filter clears.
                if id == nil, state.filter != .all,
                   let open = m.nav.selection(in: .chat)?.id, !shownIDs.contains(open) { return }
                m.navigator?.select(id.map { SectionSelection(id: $0) }, in: .chat)
            })
        return ScrollViewReader { proxy in
        List(selection: selection) {
            if !pinned.isEmpty {
                Section {
                    if !state.isCollapsed(.pinned) {
                        ForEach(pinned) { c in row(c, pinned: true, now: now) }
                            .onMove { chats.movePinned(visibleIDs: pinned.map(\.id), from: $0, to: $1) }
                    }
                } header: {
                    ChatSectionHeader(section: .pinned, state: state, model: m)
                }
                .listSectionSeparator(.hidden) // no rule under section headers
            }
            if !favorites.isEmpty {
                Section {
                    if !state.isCollapsed(.favorites) {
                        ForEach(favorites) { c in row(c, pinned: false, now: now) }
                    }
                } header: {
                    ChatSectionHeader(section: .favorites, state: state, model: m)
                }
                .listSectionSeparator(.hidden)
            }
            if !recent.isEmpty {
                Section {
                    if !state.isCollapsed(.recent) {
                        ForEach(recent) { c in
                            row(c, pinned: false, now: now)
                                .onAppear {
                                    // Unfiltered only: a filter's look-back is
                                    // the bounded pager, never scroll paging.
                                    if state.filter == .all { chats.loadMoreIfNeeded(currentID: c.id, in: recent) }
                                }
                        }
                    }
                } header: {
                    ChatSectionHeader(section: .recent, state: state, model: m)
                }
                .listSectionSeparator(.hidden)
            }
            combinedChannels(m)
            if state.filter == .all {
                if chats.hasMore { pageFooter }
            } else if !rows.isEmpty, pager.phase == .searching || chats.hasMore {
                HStack {
                    Spacer()
                    filterSearchStatus
                    Spacer()
                }
                .frame(height: 24)
                .selectionDisabled()
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first {
                ChatRowMenu(id: id, chats: chats, unread: unread, rules: rules, snooze: snooze,
                            folders: chats.folders, model: m)
            }
        } primaryAction: { ids in
            Self.doubleClick(ids, m)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { actionError }
        .onChange(of: state.filter) { _, now in
            // Back on the full list: return to the rows on screen when
            // the filter was entered.
            if now == .all, let anchor = state.returnAnchor { proxy.scrollTo(anchor, anchor: .top) }
        }
        }
    }

    /// GAPL2 rename / add / remove refusals, then read-state ones (split
    /// out so the chain below type-checks in time).
    private var manageOrReadError: String? { chats.manageError ?? chats.readStateError }

    /// Quiet note when Teams refused a chat action (the change was
    /// undone); dismissible, no alert.
    @ViewBuilder
    private var actionError: some View {
        if let text = rules.syncError
            ?? chats.folders.serverSyncError.map({ "Couldn't move the chat: \($0)" })
            ?? chats.leaveError.map({ "Couldn't leave the chat: \($0)" })
            ?? chats.deleteError.map({ "Couldn't delete the chat: \($0)" })
            ?? manageOrReadError
        {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.secondary)
                Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 4)
                Button {
                    rules.clearSyncError()
                    chats.folders.clearServerSyncError()
                    chats.clearLeaveError()
                } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
        }
    }

    /// §6 pane states: worded "You're offline" when offline (§5.7).
    private func errorMessage(_ msg: String?, _ m: WindowModel) -> String {
        m.connection == .offline || msg == nil ? "You're offline." : msg ?? ""
    }

    /// Combined chats+channels (Settings ▸ Chats, default off): one
    /// Channels section below the chats, reusing the Teams channel row.
    /// Tapping a channel selects it in the Teams section. Hidden only
    /// under a filter (a filter narrows to chats) or when the switch,
    /// the teams, or the prefs are missing.
    @ViewBuilder
    private func combinedChannels(_ m: WindowModel) -> some View {
        if state.filter == .all, settings.combinedChatsChannels,
           let teams, let prefs = chanPrefs
        {
            CombinedChannelsSection(teams: teams, prefs: prefs, unread: unread,
                                    mentions: mentions, model: m, state: state)
        }
    }

    /// Visible channel rows in team-then-channel order (pure, tested).
    static func channelRows(teams: TeamsViewModel, prefs: ChannelPrefs) -> [CombinedChatList.ChannelRow] {
        var hiddenTeams = Set<String>()
        var hiddenChannels = Set<String>()
        for t in teams.teams {
            if prefs.isHidden(t.teamId) { hiddenTeams.insert(t.teamId) }
            for c in t.channels where prefs.isHidden(c.channelId) {
                hiddenChannels.insert(c.channelId)
            }
        }
        return CombinedChatList.channelRows(teams: teams.teams, hiddenTeams: hiddenTeams,
                                            hiddenChannels: hiddenChannels, combined: true)
    }

    private func row(_ c: ChatItem, pinned: Bool, now: Date) -> some View {
        let isMentioned = mentions.contains(chatID: c.id)
        return ChatRow(chat: c, unread: unread.isUnread(chatID: c.id), pinned: pinned,
                mentioned: isMentioned,
                mentionCount: isMentioned ? unread.count(for: c.id) : 0,
                muted: rules.level(chatID: c.id) == .muted, snoozed: snooze.isSnoozed(chatID: c.id, now: now),
                notSent: failures.chatIDs.contains(c.id),
                presence: c.is_group ? nil
                    : presence.availabilityForChat(c.id).flatMap(PresenceStatus.from(availability:)),
                conv: model?.graph.conv, now: now)
            .tag(c.id)
            // VoiceOver: the row menu's top items as actions (lives in
            // ChatRowMenu.swift, beside the menu it mirrors).
            .modifier(ChatRowAccessibility(id: c.id, chats: chats, unread: unread, rules: rules, model: model))
            .onAppear { if state.filter == .all { state.visibleIDs.insert(c.id) } }
            .onDisappear { if state.filter == .all { state.visibleIDs.remove(c.id) } }
    }
}

/// Channels section for the combined chat list (R2): observes the
/// teams itself, so a late team load renders without a chat refresh.
/// Rows reuse the Teams channel row; tapping one selects the channel
/// in the Teams section.
struct CombinedChannelsSection: View {
    @ObservedObject var teams: TeamsViewModel
    @ObservedObject var prefs: ChannelPrefs
    @ObservedObject var unread: UnreadStore
    @ObservedObject var mentions: MentionStore
    let model: WindowModel
    let state: ChatSectionState

    var body: some View {
        let rows = ChatListPane.channelRows(teams: teams, prefs: prefs)
        if !rows.isEmpty {
            Section {
                if !state.isCollapsed(.channels) {
                    ForEach(rows, id: \.channelID) { r in
                        Button {
                            model.navigator?.select(section: .teams)
                            model.navigator?.select(
                                TeamsSelection(teamID: r.teamID, channelID: r.channelID).selection,
                                in: .teams)
                        } label: {
                            ChannelRow(name: r.channelName, teamName: r.teamName,
                                       unread: unread.isUnread(chatID: r.channelID),
                                       mentioned: mentions.contains(chatID: r.channelID),
                                       hidden: false,
                                       muted: prefs.level(r.channelID) == .muted,
                                       moderated: ChannelModerationBadge.showsBadge(
                                        teams.moderation[TeamsViewModel.moderationKey(teamID: r.teamID, channelID: r.channelID)]))
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                ChatSectionHeader(section: .channels, state: state, model: model)
            }
        }
    }
}

/// Collapsible chat-list section header: title + chevron (persisted per
/// account); right-click marks the section read or collapses everything.
struct ChatSectionHeader: View {
    let section: ChatListSection
    let state: ChatSectionState
    let model: WindowModel

    var body: some View {
        HStack(spacing: 4) {
            Text(section.title)
            Spacer(minLength: 8)
            Button(state.isCollapsed(section) ? "Expand \(section.title)" : "Collapse \(section.title)",
                   systemImage: state.isCollapsed(section) ? "chevron.right" : "chevron.down") {
                state.toggleCollapsed(section)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(state.isCollapsed(section) ? "Expand \(section.title)" : "Collapse \(section.title)")
            .accessibilityLabel(state.isCollapsed(section) ? "Expand \(section.title)" : "Collapse \(section.title)")
        }
        .contextMenu {
            Button("Mark \(section.title) as Read") {
                _ = model.provider(.chat).perform(ChatCommands.markAllRead, arg: section.rawValue, model)
            }
            Divider()
            Button(state.isCollapsed(section) ? "Expand Section" : "Collapse Section") {
                state.toggleCollapsed(section)
            }
            Button("Collapse All Sections") {
                _ = model.provider(.chat).perform(ChatCommands.collapseAll, arg: nil, model)
            }
            Button("Expand All Sections") {
                _ = model.provider(.chat).perform(ChatCommands.expandAll, arg: nil, model)
            }
        }
    }
}
