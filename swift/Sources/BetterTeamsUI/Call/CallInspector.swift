// CallInspector.swift — the call's People | Chat inspector (UI-SPEC
// §8), shared by both hosts: the main window's inspector column and
// the call window's inspector split item. The segment lives in
// `WindowModel.inspectorSegment` (route `inspector=people|chat`).
import OstMacCore
import SwiftUI

struct CallInspector: View {
    let session: CallSession
    @Environment(\.windowModel) private var model

    var body: some View {
        if let app = session.model?.app {
            content(app)
        } else {
            EmptyPane("No Call", systemImage: "phone")
        }
    }

    private func content(_ app: AppState) -> some View {
        VStack(spacing: 0) {
            Picker("Show", selection: Binding(get: { model?.inspectorSegment == "chat" ? "chat" : "people" },
                                              set: { model?.setInspectorSegment($0) })) {
                PeopleSegmentLabel(lobby: session.meetingVideo?.lobbyQueue).tag("people")
                Text("Chat").tag("chat")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            Divider()
            if model?.inspectorSegment == "chat" {
                CallChatList(chat: app.meetingChat, isMeeting: session.isMeeting)
            } else {
                CallPeopleList(session: session, roster: app.meeting)
            }
        }
    }
}

/// People: the stage's tiles as a list (name, speaking, muted).
private struct CallPeopleList: View {
    let session: CallSession
    @ObservedObject var roster: MeetingRosterStore
    @Environment(\.windowModel) private var model
    @Environment(\.contentTextScale) private var scale

    var body: some View {
        let own = model?.ownDisplayName ?? "You"
        let people = CallTiles.make(
            roster: session.isMeeting ? roster.participants
                : (session.meetingVideo.map(CallTiles.groupRoster) ?? []),
            peer: session.peerName, ownName: own,
            isOwn: { p in model?.isOwnID(p.id) == true },
            muted: session.controls.muted, cameraOn: session.controls.cameraOn, sharing: false)
        List {
            if let lobby = session.meetingVideo?.lobbyQueue {
                LobbySection(lobby: lobby)
            }
            Section("In This Call (\(people.count))") {
                ForEach(people) { p in
                    PeopleRow(session: session, roster: roster, tile: p)
                }
            }
        }
    }
}

/// C2b roster row: name + speaking/muted glyphs (as before) plus the
/// raised-hand and presenter badges, a Pin/Unpin button for the stage,
/// and the participant-action menu (mute others, remove, make
/// presenter). Actions run only where the protocol supports them:
/// live calls have no signaling endpoint yet, so the menu stays
/// disabled there (owner live test pending); demo applies in memory.
private struct PeopleRow: View {
    let session: CallSession
    @ObservedObject var roster: MeetingRosterStore
    let tile: CallTile
    @Environment(\.contentTextScale) private var scale

    private var entry: MeetingParticipant? {
        roster.participants.first { $0.id == tile.id }
    }

    private var handUp: Bool {
        if tile.kind == .selfView { return session.handRaised }
        return entry?.handRaised ?? false
    }

    private var isPresenter: Bool { entry?.isPresenter ?? false }
    private var pinned: Bool { session.meetingVideo?.pinnedID == tile.id }

    var body: some View {
        HStack(spacing: 8) {
            Avatar(name: tile.name)
                .contactHover(name: tile.name, arrowEdge: .leading)
            Text(tile.kind == .selfView ? "\(tile.name) (You)" : tile.name)
                .font(AppFont.body(scale))
                .lineLimit(1)
            Spacer(minLength: 4)
            if handUp {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.tint)
                    .accessibilityLabel("Hand raised")
                    .help("Hand raised")
            }
            if isPresenter {
                Text("Presenter")
                    .font(AppFont.caption(scale))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Presenter")
            }
            if tile.speaking {
                Image(systemName: "waveform")
                    .foregroundStyle(.tint)
                    .accessibilityLabel("Speaking")
            }
            if tile.muted {
                Image(systemName: "mic.slash.fill")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Muted")
            }
            if session.meetingVideo != nil, tile.kind == .person {
                Button(pinned ? "Unpin" : "Pin") {
                    session.meetingVideo?.pin(pinned ? nil : tile.id)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .accessibilityLabel(pinned ? "Unpin \(tile.name)" : "Pin \(tile.name)")
            }
        }
        .padding(.vertical, 2)
        .contextMenu { rowMenu }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(MeetingRosterFormat.accessibilityLabel(for: MeetingParticipant(
            id: tile.id, name: tile.name, speaking: tile.speaking, muted: tile.muted,
            handRaised: handUp, isPresenter: isPresenter)))
    }

    @ViewBuilder
    private var rowMenu: some View {
        if session.meetingVideo != nil, tile.kind == .person {
            Button(pinned ? "Unpin" : "Pin") {
                session.meetingVideo?.pin(pinned ? nil : tile.id)
            }
            Divider()
            Button("Mute \(tile.name)") {
                Task { await session.participantActions.muteOthers(id: tile.id, in: roster) }
            }
            .disabled(!session.participantActions.enabled
                      || session.participantActions.pending.contains(tile.id))
            Button("Remove from Call") {
                Task { await session.participantActions.remove(id: tile.id, in: roster) }
            }
            .disabled(!session.participantActions.enabled
                      || session.participantActions.pending.contains(tile.id))
            Button("Make Presenter") {
                Task { await session.participantActions.makePresenter(id: tile.id, in: roster) }
            }
            .disabled(!session.participantActions.enabled
                      || session.participantActions.pending.contains(tile.id)
                      || isPresenter)
            if !session.participantActions.enabled {
                Text("Actions need live signaling (owner live test pending)")
            }
        }
    }
}

/// "People", with the lobby count while someone waits.
private struct PeopleSegmentLabel: View {
    let lobby: MeetingLobbyModel?

    var body: some View {
        if let lobby {
            Counted(lobby: lobby)
        } else {
            Text("People")
        }
    }

    private struct Counted: View {
        @ObservedObject var lobby: MeetingLobbyModel
        var body: some View {
            Text(lobby.waiting.isEmpty ? "People" : "People (\(lobby.waiting.count) waiting)")
        }
    }
}

/// Meeting lobby (organizer): Admit All in the header, Deny / Admit per
/// row. Hidden while nobody waits.
struct LobbySection: View {
    @ObservedObject var lobby: MeetingLobbyModel
    @Environment(\.contentTextScale) private var scale

    var body: some View {
        if !lobby.waiting.isEmpty {
            Section {
                ForEach(lobby.waiting) { p in
                    HStack(spacing: 8) {
                        Avatar(name: p.displayName)
                        Text(p.displayName)
                            .font(AppFont.body(scale))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button("Deny") { Task { await lobby.deny(p) } }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Deny \(p.displayName)")
                        Button("Admit") { Task { await lobby.admit(p) } }
                            .buttonStyle(.borderedProminent)
                            .accessibilityLabel("Admit \(p.displayName)")
                    }
                    .controlSize(.small)
                    .disabled(lobby.pending.contains(p.id))
                    .padding(.vertical, 2)
                }
            } header: {
                HStack {
                    Text("Waiting in Lobby (\(lobby.waiting.count))")
                    Spacer()
                    Button("Admit All") { Task { await lobby.admitAll() } }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(lobby.waiting.allSatisfy { lobby.pending.contains($0.id) })
                }
            }
        }
    }
}

/// Chat: the meeting chat thread (read + send); person calls have no
/// meeting chat (their chat stays in Chat).
struct CallChatList: View {
    @ObservedObject var chat: MeetingChatStore
    let isMeeting: Bool
    @State private var draft = ""
    @State private var atBottom = true
    @Environment(\.contentTextScale) private var scale

    /// Within this many points of the end counts as "at the newest message".
    static let bottomSlack: CGFloat = 24

    /// True when the scroll position is at (within slack of) the newest message.
    static func isAtNewest(offsetY: CGFloat, containerHeight: CGFloat, contentHeight: CGFloat) -> Bool {
        offsetY + containerHeight >= contentHeight - bottomSlack
    }

    /// A new message scrolls the list only while at the end, or when it is yours.
    static func followsNewMessage(atNewest: Bool, lastIsOwn: Bool) -> Bool { atNewest || lastIsOwn }

    var body: some View {
        if !isMeeting || chat.threadID == nil {
            EmptyPane("No Meeting Chat", systemImage: "bubble.left.and.bubble.right",
                      message: "This call has no meeting chat.")
        } else {
            VStack(spacing: 0) {
                if chat.messages.isEmpty {
                    EmptyPane("No Messages", systemImage: "bubble.left.and.bubble.right")
                } else {
                    ScrollViewReader { proxy in
                        List(chat.messages) { m in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.isOwn ? "You" : m.sender)
                                    .font(AppFont.bodyEmphasized(scale))
                                Text(m.content)
                                    .font(AppFont.body(scale))
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 2)
                        }
                        .onScrollGeometryChange(for: Bool.self) { g in
                            Self.isAtNewest(offsetY: g.contentOffset.y, containerHeight: g.containerSize.height, contentHeight: g.contentSize.height)
                        } action: { _, now in atBottom = now }
                        // Opens at the newest message; a new one follows only
                        // while you are at the end (or when it is yours).
                        .onAppear { scrollToNewest(proxy) }
                        .onChange(of: chat.messages.last?.id) {
                            if Self.followsNewMessage(atNewest: atBottom, lastIsOwn: chat.messages.last?.isOwn == true) { scrollToNewest(proxy) }
                        }
                        .safeAreaBar(edge: .bottom) {
                            // Always laid out (hidden, not removed) so the inset never changes
                            // and the list does not shift or re-evaluate atBottom on appear.
                            Button("Jump to Latest", systemImage: "chevron.down") { scrollToNewest(proxy) }
                                .buttonStyle(.borderedProminent)
                                .buttonBorderShape(.capsule)
                                .controlSize(.small)
                                .padding(.vertical, 6)
                                .opacity(atBottom ? 0 : 1)
                                .allowsHitTesting(!atBottom)
                                .accessibilityHidden(atBottom)
                        }
                    }
                }
                Divider()
                TextField("Message", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .padding(10)
                    .onSubmit {
                        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !t.isEmpty else { return }
                        chat.send(text: t)
                        draft = ""
                    }
            }
        }
    }
}

extension CallChatList {
    fileprivate func scrollToNewest(_ proxy: ScrollViewProxy) {
        guard let id = chat.messages.last?.id else { return }
        // After layout: the first pass has no row heights yet.
        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .bottom) }
    }
}
