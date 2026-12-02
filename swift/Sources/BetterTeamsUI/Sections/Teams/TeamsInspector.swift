// TeamsInspector.swift — Teams inspector (UI-SPEC §6.3, §5.6): the
// thread (root + replies, reply composer) when a post's thread is open,
// else the team (roster, owners first; owners get Add Member…, Remove).
// The thread reuses the conversation timeline in its Thread scope.
import OstMacCore
import SwiftUI

struct TeamsInspectorPane: View {
    @ObservedObject var teams: TeamsViewModel
    @ObservedObject var conv: ConversationStore
    let section: TeamsSection
    @Environment(\.windowModel) private var model

    var body: some View {
        if let model {
            let sel = model.forced(.teams) == nil ? TeamsSelection(model.nav.selection(in: .teams)) : nil
            let team = sel.flatMap { s in teams.teams.first { $0.teamId == s.teamID } }
            if let sel, let team, let ch = sel.channelID, let root = sel.threadID {
                ThreadInspector(team: team, channelID: ch, rootID: root, sel: sel, conv: conv,
                                state: section.state(model))
            } else if let team {
                TeamInspector(team: team, roster: section.roster(team.teamId, model), conv: conv, teams: teams,
                              tags: section.tagStore(team.teamId, model))
            } else {
                EmptyPane("No Team Selected", systemImage: "person.3")
            }
        }
    }
}

// MARK: thread

/// Thread title, reply count and the Close Thread (x) button.
struct ThreadInspectorHeader: View {
    let channel: String
    let replies: Int
    let close: () -> Void
    @Environment(\.contentTextScale) private var scale

    static let closeLabel = "Close Thread"

    /// Close Thread (x): back to the channel's own inspector.
    static func closeThread(_ sel: TeamsSelection, _ model: WindowModel?) {
        var s = sel
        s.threadID = nil
        model?.navigator?.select(s.selection, in: .teams)
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Thread").font(AppFont.headline(scale))
                Text("#\(channel) · \(replies == 1 ? "1 reply" : "\(replies) replies")")
                    .font(AppFont.caption(scale))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(action: close) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help(Self.closeLabel)
            .accessibilityLabel(Self.closeLabel)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

/// Loading / failed / missing post states (tested): a fetch failure is
/// retryable, a loaded-but-absent post is gone — never the same pane.
enum ThreadPostState: Equatable {
    case loading
    case failed(String)
    case missing
    case ready

    static func state(chatMatch: Bool, loading: Bool, messagesEmpty: Bool,
                      error: String?, rootFound: Bool) -> ThreadPostState {
        if !chatMatch || (loading && messagesEmpty) { return .loading }
        if let error, messagesEmpty { return .failed(error) }
        if !rootFound { return .missing }
        return .ready
    }
}

struct ThreadInspector: View {
    let team: TeamItem
    let channelID: String
    let rootID: String
    let sel: TeamsSelection
    @ObservedObject var conv: ConversationStore
    let state: TeamsSectionState
    @Environment(\.windowModel) private var model
    @Environment(\.contentTextScale) private var scale

    var body: some View {
        let chatMatch = conv.chatID == channelID
        let threads = ChannelThreads(chatMatch ? conv.messages : [])
        let root = threads.roots.first { $0.id == rootID }
        let replies = threads.replies[rootID]?.count ?? 0
        let channel = team.channels.first { $0.channelId == channelID }?.name ?? "Channel"
        let postState = ThreadPostState.state(
            chatMatch: chatMatch, loading: conv.loading, messagesEmpty: conv.messages.isEmpty,
            error: conv.error, rootFound: root != nil)
        VStack(spacing: 0) {
            ThreadInspectorHeader(channel: channel, replies: replies) {
                ThreadInspectorHeader.closeThread(sel, model)
            }
            Divider()
            switch postState {
            case .loading:
                LoadingPane("Loading Post\u{2026}")
            case .failed:
                ErrorPane(title: model?.connection == .offline ? "You're Offline" : "Couldn't Load Post",
                          message: conv.error ?? "The post couldn't be loaded.") { conv.retryOpen() }
            case .missing:
                EmptyPane("Post No Longer Available", systemImage: "exclamationmark.bubble",
                          message: "It may have been deleted, or it's older than the loaded history.")
            case .ready:
                TimelineRepresentable(conv: conv, scope: .thread(rootID: rootID))
                Divider()
                ThreadReplyComposer(rootID: rootID, conv: conv, state: state)
            }
        }
        // No close button of its own: the toolbar toggle / ⌥⌘I hides the
        // inspector (HIG). Esc deselects the post (Team inspector again).
        .onExitCommand {
            var s = sel
            s.threadID = nil
            model?.navigator?.select(s.selection, in: .teams)
        }
    }
}

/// Reply composer for one thread: the conversation composer's text view
/// (IME-safe Return, ⇧Return newline) + Send. Posts through the store's
/// reply path with the thread root armed, then restores any reply the
/// main composer had armed.
struct ThreadReplyComposer: View {
    let rootID: String
    @ObservedObject var conv: ConversationStore
    let state: TeamsSectionState
    @State private var fieldHeight: CGFloat = ComposerTextView.minFieldHeight(1)
    @Environment(\.contentTextScale) private var scale

    private var draft: Binding<String> {
        Binding(get: { state.replyDrafts[rootID] ?? "" }, set: { state.replyDrafts[rootID] = $0 })
    }

    private var canSend: Bool {
        !(state.replyDrafts[rootID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ComposerTextView(text: draft, height: $fieldHeight, focusRequest: 0, scale: scale,
                             onSubmit: send, onCommand: { _ in false }, onPasteFiles: { _ in })
                .frame(height: fieldHeight)
                .overlay(alignment: .topLeading) {
                    if (state.replyDrafts[rootID] ?? "").isEmpty {
                        Text("Reply")
                            .font(AppFont.body(scale))
                            .foregroundStyle(.tertiary)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .groupBoxed()
            Button(action: send) {
                Image(systemName: "paperplane.fill")
            }
            .buttonStyle(.borderless)
            .controlSize(.large)
            .disabled(!canSend)
            .help("Send Reply")
            .accessibilityLabel("Send Reply")
            .padding(.bottom, 6)
        }
        .padding(12)
    }

    private func send() {
        let text = state.replyDrafts[rootID] ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let root = conv.messages.first(where: { $0.id == rootID }) else { return }
        let prior = conv.replyTarget
        conv.beginReply(to: root)
        conv.send(text: text)
        if let prior { conv.beginReply(to: prior) }
        state.replyDrafts[rootID] = ""
    }
}

// MARK: team

struct TeamInspector: View {
    let team: TeamItem
    @ObservedObject var roster: TeamRosterViewModel
    @ObservedObject var conv: ConversationStore
    @ObservedObject var teams: TeamsViewModel
    @ObservedObject var tags: TeamTagsStore
    @Environment(\.windowModel) private var model

    /// Owners manage the roster: matched by user id (core-a
    /// `RosterOwnership`), never by display name.
    private var canManage: Bool {
        RosterOwnership.isOwner(roster.members, ownUserID: model?.app?.ownUserID)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TeamTile(name: team.name, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(team.name).font(.headline).lineLimit(1)
                    Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let desc = team.description, !desc.isEmpty {
                        Text(desc).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .accessibilityElement(children: .combine)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var summary: String {
        let c = team.channels.count == 1 ? "1 channel" : "\(team.channels.count) channels"
        guard roster.state == .loaded else {
            return team.isArchived == true ? "\(c) · Archived" : c
        }
        let n = roster.members.count
        let base = "\(c) · \(n == 1 ? "1 member" : "\(n) members")"
        return team.isArchived == true ? "\(base) · Archived" : base
    }

    @ViewBuilder
    private var content: some View {
        switch roster.state {
        case .loading where roster.members.isEmpty:
            LoadingPane("Loading Members\u{2026}")
        case .error(let msg) where roster.members.isEmpty:
            ErrorPane(title: "Couldn't Load Members",
                      message: model?.connection == .offline ? "You're offline." : msg) { roster.refresh() }
        default:
            let sorted = TeamRosterViewModel.sorted(roster.members, names: roster.names)
            let owners = TeamRosterViewModel.owners(of: sorted)
            let members = TeamRosterViewModel.nonOwners(of: sorted)
            Form {
                privacySection
                    .task(id: team.teamId) { await teams.refreshVisibility(teamID: team.teamId) }
                manageSection
                tagsSection
                if !owners.isEmpty {
                    Section("Owners (\(owners.count))") {
                        ForEach(owners) { memberRow($0) }
                    }
                }
                Section(members.isEmpty ? "Members" : "Members (\(members.count))") {
                    if members.isEmpty {
                        Text("No other members").foregroundStyle(.secondary)
                    } else {
                        ForEach(members) { memberRow($0) }
                    }
                }
                Section {
                    if canManage {
                        Button("Add Member…") {
                            model?.presentSheet(SheetRequest(TeamsCommands.addMemberSheet, in: .teams, arg: team.teamId))
                        }
                    }
                    Button("Create Channel…") {
                        model?.presentSheet(SheetRequest(TeamsCommands.createChannelSheet, in: .teams, arg: team.teamId))
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    /// TAGS: the team's tags. Demo lists the seeded tags; live is
    /// scope-blocked, so the reason shows and no tag controls appear.
    @ViewBuilder
    private var tagsSection: some View {
        Section("Tags") {
            switch tags.state {
            case .loading:
                Text("Loading tags…").foregroundStyle(.secondary)
            case .unavailable(let reason):
                Text(reason).font(.caption).foregroundStyle(.secondary)
            case .loaded:
                if tags.tags.isEmpty {
                    Text("No tags yet").foregroundStyle(.secondary)
                } else {
                    Text(tagSummary).foregroundStyle(.secondary)
                }
                if canManage {
                    Button("Manage Tags…") {
                        model?.presentSheet(SheetRequest(TeamsCommands.manageTagsSheet, in: .teams, arg: team.teamId))
                    }
                } else {
                    Text("Only team owners can manage tags.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var tagSummary: String {
        let names = tags.tags.prefix(3).map { "@\($0.displayName)" }.joined(separator: ", ")
        let n = tags.tags.count
        let head = n == 1 ? "1 tag" : "\(n) tags"
        return names.isEmpty ? head : "\(head): \(names)" + (n > 3 ? ", …" : "")
    }

    /// TEAMMOD: the team privacy switch (backing-group visibility).
    /// Owner-only: anyone else sees the current value read-only.
    /// Unknown (unread/failed read) shows a loading row, never a guess.
    @ViewBuilder
    private var privacySection: some View {
        Section("Privacy") {
            let privacy = teams.visibility[team.teamId] ?? .unknown
            if privacy == .unknown {
                Text("Loading privacy…").foregroundStyle(.secondary)
            } else {
                Toggle("Private team", isOn: Binding(
                    get: { teams.visibility[team.teamId] == .private },
                    set: { want in
                        Task { await teams.updateVisibility(teamID: team.teamId, makePrivate: want) }
                    }
                ))
                .disabled(!canManage || model?.connection == .offline)
                .accessibilityLabel("Private team")
                if !canManage {
                    Text("Only team owners can change privacy.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(privacy == .private
                         ? "Invite-only: owners add every member."
                         : "Anyone in the organization can join.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let err = teams.actionError, canManage {
                Text(err).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Owner actions (edit/archive/delete) sit right under Privacy so
    /// they are visible without scrolling past the roster.
    @ViewBuilder
    private var manageSection: some View {
        Section("Manage") {
            if canManage {
                Button("Edit Team…") {
                    model?.presentSheet(SheetRequest(TeamsCommands.editTeamSheet, in: .teams, arg: team.teamId))
                }
                .disabled(model?.connection == .offline)
                Button(team.isArchived == true ? "Restore Team…" : "Archive Team…") {
                    if team.isArchived == true {
                        Task { await teams.unarchiveTeam(teamID: team.teamId) }
                    } else {
                        model?.confirm(
                            title: "Archive “\(team.name)”?",
                            message: "The team becomes read-only for members. You can restore it later.",
                            action: "Archive") {
                                Task { await teams.archiveTeam(teamID: team.teamId) }
                            }
                    }
                }
                .disabled(model?.connection == .offline)
                Button("Delete Team…", role: .destructive) {
                    model?.confirm(
                        title: "Delete “\(team.name)”?",
                        message: "The team, its channels and its files are deleted for everyone. This can't be undone.",
                        action: "Delete") {
                            Task { await teams.deleteTeam(teamID: team.teamId) }
                        }
                }
                .disabled(model?.connection == .offline)
                if let err = teams.actionError {
                    Text(err).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Only team owners can edit, archive or delete the team.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func memberRow(_ m: TeamMember) -> some View {
        let name = TeamRosterViewModel.displayName(for: m, names: roster.names)
        let you = model?.isOwnID(m.userId) == true || model?.isOwnID(m.id) == true
        let shown = you ? "You" : name
        return HStack(spacing: 8) {
            Avatar(name: you ? (model?.ownDisplayName ?? name) : name, diameter: 22,
                   person: ContactRef(name: you ? (model?.ownDisplayName ?? name) : name,
                                      userID: m.userId, email: m.email))
                .contactHover(ContactRef(name: you ? (model?.ownDisplayName ?? name) : name,
                                         userID: m.userId, email: m.email), arrowEdge: .leading)
            VStack(alignment: .leading, spacing: 0) {
                Text(shown).lineLimit(1)
                if let email = m.email, !email.isEmpty {
                    Text(email).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if canManage, !m.isOwner {
                Button {
                    model?.confirm(title: "Remove \(shown) from \(team.name)?",
                                   message: "They'll lose access to the team's channels and files.",
                                   action: "Remove") {
                        Task { await roster.remove(memberID: m.id) }
                    }
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Remove \(shown)")
                .accessibilityLabel("Remove \(shown)")
            }
        }
        .accessibilityElement(children: .contain)
    }
}

private extension View {
    /// Native `GroupBox` container (replaces the hand-drawn fill + stroke card).
    func groupBoxed() -> some View { GroupBox { self } }
}
