// SearchDetail.swift — search-mode detail pane (UI-SPEC §5.5, §6).
//
// Shows the selected result: a conversation (landed on the hit's
// message by the jump API), a person (Call, Video, Chat, Email), or a
// file (Open, Quick Look, Download, Show in Chat, Open in Browser).
// Results but nothing selected = "No Result Selected"; a finished search
// with no results = "No Results" (R18: never a blank pane).
import AppKit
import OstMacCore
import Quartz
import SwiftUI

struct SearchDetailPane: View {
    @Environment(\.windowModel) private var model

    var body: some View {
        if let model, let app = model.app {
            SearchDetailContent(search: model.search, conv: model.graph.conv, chats: model.graph.chats,
                                messages: app.messageSearch, local: app.localSearch,
                                filePeople: app.filePeople, presence: app.presence)
        } else if let model {
            SearchDetailContent(search: model.search, conv: model.graph.conv, chats: model.graph.chats,
                                messages: nil, local: nil, filePeople: nil, presence: nil)
        }
    }
}

private struct SearchDetailContent: View {
    let search: SearchModel
    @ObservedObject var conv: ConversationStore
    @ObservedObject var chats: ChatListViewModel
    // Observed so the empty/no-selection choice follows the results.
    let messages: MessageSearchStore?
    let local: LocalSearchStore?
    let filePeople: FilePeopleSearchStore?
    let presence: PresenceStore?

    var body: some View {
        if let messages, let local, let filePeople, let presence {
            ObservedDetail(search: search, conv: conv, chats: chats, messages: messages, local: local,
                           filePeople: filePeople, presence: presence)
        } else {
            NoSelectionPane("No Result Selected")
        }
    }
}

private struct ObservedDetail: View {
    let search: SearchModel
    @ObservedObject var conv: ConversationStore
    @ObservedObject var chats: ChatListViewModel
    @ObservedObject var messages: MessageSearchStore
    @ObservedObject var local: LocalSearchStore
    @ObservedObject var filePeople: FilePeopleSearchStore
    @ObservedObject var presence: PresenceStore
    @Environment(\.windowModel) private var model

    var body: some View {
        if search.orderedResults().isEmpty {
            if search.isSearching {
                // The first results are on their way (the list spins).
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            } else {
                // Spec §6 pane-states table: the finished-empty search
                // pane is the stock search variant, echoing the query.
                ContentUnavailableView.search(text: search.query)
            }
        } else {
            selected
        }
    }

    @ViewBuilder
    private var selected: some View {
        switch search.selected {
        case .target(let id):
            if let open = search.target(id)?.openID {
                ConversationDetail(ref: open, conv: conv, chats: chats)
            } else {
                NoSelectionPane("No Result Selected")
            }
        case .message(let id):
            if let hit = search.messageHit(id) {
                ConversationDetail(ref: hit.chatID, conv: conv, chats: chats)
            } else {
                NoSelectionPane("No Result Selected")
            }
        case .person(let id):
            if let p = search.person(id) {
                PersonCard(name: p.displayName,
                           presence: PeerPresence.status(presence, chatID: nil, userID: p.userId ?? p.id),
                           detail: p.email ?? "", note: nil) {
                    if let model {
                        // Calls ▸ person detail's set (Call, Video, Chat).
                        Button("Call") { SearchPersonActions.call(p, model) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!(model.call.map(\.ended) ?? true))
                        Button("Video") { SearchPersonActions.call(p, model, video: true) }
                            .disabled(!(model.call.map(\.ended) ?? true))
                        Button("Chat") { SearchPersonActions.chat(p, model) }
                    }
                    if let email = p.email, !email.isEmpty, let url = URL(string: "mailto:\(email)") {
                        // Demo copy-only (§9.4): Mail never opens in demo.
                        if model?.options.demo == true {
                            Button("Copy Email Address") { CardLinks.copy(email) }
                        } else {
                            Button("Email") { TeamsLinkRouter.open(url) }
                        }
                    }
                }
            } else {
                NoSelectionPane("No Result Selected")
            }
        case .file(let id):
            if let f = search.file(id), let shared = model?.app?.shared {
                FileCard(file: f, shared: shared) { search.activate(.file(f.id)) }
            } else {
                NoSelectionPane("No Result Selected")
            }
        case nil:
            NoSelectionPane("No Result Selected")
        }
    }
}

/// Someone else's presence (§6: shape + color): the 1:1 chat pin first
/// (the chat row/header source), else the directory dot by user id.
enum PeerPresence {
    @MainActor
    static func status(_ p: PresenceStore, chatID: String?, userID: String?) -> PresenceStatus? {
        let r = chatID.flatMap { p.chatPeers[$0] } ?? userID.flatMap { p.peers[$0] }
        return r.flatMap { PresenceStatus.from(availability: $0.availability) }
    }

    /// A person's status in words. `PresenceStatus.title` is the own
    /// status picker's wording ("Appear away"), wrong for someone else.
    static func label(_ s: PresenceStatus) -> String {
        switch s {
        case .away: "Away"
        case .offline: "Offline"
        default: s.title
        }
    }
}

/// A person, centered: avatar (with presence), name, presence, one
/// detail line (optionally led by a symbol), actions (search People
/// results and Activity missed calls).
struct PersonCard<Actions: View>: View {
    let name: String
    var presence: PresenceStatus? = nil
    let detail: String
    var detailSymbol: String? = nil
    let note: String?
    @ViewBuilder let actions: () -> Actions
    @Environment(\.contentTextScale) private var scale

    var body: some View {
        PaneAnchorLayout {
            VStack(spacing: 10) {
                Avatar(name: name, diameter: 64)
                    .overlay(alignment: .bottomTrailing) {
                        if let presence { PresenceBadge(status: presence, size: 16) }
                    }
                VStack(spacing: 4) {
                    Text(name).font(AppFont.title3(scale))
                    if let presence {
                        Text(PeerPresence.label(presence))
                            .font(AppFont.subheadline(scale))
                            .foregroundStyle(.secondary)
                    }
                }
                if !detail.isEmpty {
                    if let detailSymbol {
                        Label {
                            Text(detail).foregroundStyle(.secondary)
                        } icon: {
                            // Missed call: red symbol + the word (§10).
                            Image(systemName: detailSymbol).foregroundStyle(Palette.failed)
                        }
                        .font(AppFont.body(scale))
                    } else {
                        Text(detail).font(AppFont.body(scale)).foregroundStyle(.secondary)
                    }
                }
                if let note {
                    Text(note).font(AppFont.subheadline(scale)).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) { actions() }
                    .controlSize(.large)
                    .padding(.top, 6)
            }
            .padding(.horizontal, 20)
        }
    }
}

/// A file, centered: system type icon, name, who shared it where, date
/// and size; Open, Quick Look, Download (Files ▸ context menu wording),
/// Show in Chat (the conversation it was shared in, `source_id`) and
/// Open in Browser.
struct FileCard: View {
    let file: SharedFile
    @ObservedObject var shared: SharedFilesStore
    let showInChat: () -> Void
    @Environment(\.contentTextScale) private var scale
    @Environment(\.windowModel) private var model
    /// Local copy on its way for Open / Quick Look. The per-operation
    /// completion opens it — never a store-wide savedPath observation,
    /// which fires for any file and skips repeat destinations.
    @State private var pending: FileFetch?

    var body: some View {
        PaneAnchorLayout {
            VStack(spacing: 10) {
                FileIcon(file: file, size: 64)
                Text(file.name)
                    .font(AppFont.title3(scale))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                VStack(spacing: 4) {
                    if let shared = SearchFileRow.sharedLine(file) {
                        Text(shared).font(AppFont.body(scale)).foregroundStyle(.secondary)
                    }
                    Text(SearchFileRow.dateAndSize(file, now: RelativeClock.shared.now))
                        .font(AppFont.subheadline(scale)).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    Button("Open") { fetch(quickLook: false) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canFetch)
                    Button("Quick Look") { fetch(quickLook: true) }
                        .disabled(!canFetch)
                    Button("Download", action: download)
                        .disabled((file.drive_id == nil && file.download_url == nil)
                                  || shared.savingIDs.contains(file.id))
                }
                .controlSize(.large)
                .padding(.top, 6)
                HStack(spacing: 8) {
                    Button("Show in Chat", action: showInChat)
                        .disabled(file.source_id?.isEmpty ?? true)
                    if let url = file.web_url.flatMap(URL.init(string:)) {
                        // Demo copy-only (§9.4): the browser never opens in demo.
                        if model?.options.demo == true {
                            Button("Copy Link") { CardLinks.copy(url.absoluteString) }
                        } else {
                            Button("Open in Browser") { TeamsLinkRouter.openInBrowser(url) }
                        }
                    }
                }
                .controlSize(.large)
            }
            .padding(.horizontal, 20)
        }
    }

    /// Download to ~/Downloads, listed in Transfers and Files ▸ Downloads
    /// like Files ▸ Download (TransferStore). A file without a drive item
    /// opens its pre-signed link in the browser, which downloads it.
    private func download() {
        guard file.drive_id != nil, !shared.isDemo, !shared.savingIDs.contains(file.id),
              let transfers = model?.app?.transfers else {
            shared.save(file)
            return
        }
        let id = transfers.begin(FileTransfer(name: file.name, direction: .download,
                                              origin: file.source_name ?? "OneDrive",
                                              originID: file.source_id, size: file.size))
        shared.saveAs(file, to: SharedFilesStore.downloadDestination(filename: file.name)) { [weak transfers] path, failure in
            if let path {
                transfers?.finish(id, path: path)
            } else {
                transfers?.fail(id, message: failure ?? "The file couldn\u{2019}t be saved.")
            }
        }
    }

    /// Open and Quick Look need the bytes: a drive item downloads first.
    private var canFetch: Bool { file.drive_id != nil && !shared.savingIDs.contains(file.id) }

    /// Downloads to an account-qualified private folder, then opens it
    /// (default app) or previews it when this fetch's own completion
    /// reports that destination.
    private func fetch(quickLook: Bool) {
        let dest = FileFetchSupport.destination(account: model?.accountKey ?? "default", filename: file.name)
        pending = FileFetch(fileID: file.id, dest: dest, quickLook: quickLook)
        shared.saveAs(file, to: dest) { [fileID = file.id] path, _ in
            // A superseded fetch leaves the newer pending alone.
            guard let p = pending, p.fileID == fileID else { return }
            guard let path, FileFetchSupport.shouldOpen(p, fileID: fileID, path: path) else {
                pending = nil
                return
            }
            pending = nil
            let url = URL(fileURLWithPath: p.dest)
            if p.quickLook { FileQuickLook.shared.show(url) } else { TeamsLinkRouter.open(url) }
        }
    }
}

/// One in-flight Open / Quick Look fetch: which file, where its bytes
/// go, and how to present them. Keyed by file so a late or foreign
/// completion never opens the wrong file.
struct FileFetch: Equatable {
    let fileID: String
    let dest: String
    let quickLook: Bool
}

/// Per-operation plumbing for FileCard fetches (no store-wide
/// observation): account-qualified unique destinations with stale-dir
/// pruning, and completion matching.
enum FileFetchSupport {
    /// Unique destination for one fetch: `tmp/BetterTeams-Open/<account>/
/// <uuid>/<filename>`. Prunes sibling fetch dirs older than a day
    /// (best-effort; an old viewer holding a file keeps its handle).
    static func destination(account: String, filename: String) -> String {
        var safe = account.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        if safe.isEmpty { safe = "default" }
        let accountDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BetterTeams-Open", isDirectory: true)
            .appendingPathComponent(safe, isDirectory: true)
        let dir = accountDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        prune(accountDir: accountDir)
        return dir.appendingPathComponent((filename as NSString).lastPathComponent).path
    }

    /// Whether a completed save opens: it must be this fetch's
    /// destination for this file.
    static func shouldOpen(_ pending: FileFetch?, fileID: String, path: String?) -> Bool {
        guard let pending, let path else { return false }
        return pending.fileID == fileID && pending.dest == path
    }

    private static func prune(accountDir: URL) {
        let dayAgo = Date().addingTimeInterval(-24 * 3600)
        let kids = (try? FileManager.default.contentsOfDirectory(
            at: accountDir, includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles)) ?? []
        for kid in kids {
            let date = (try? kid.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if (date ?? .distantPast) < dayAgo { try? FileManager.default.removeItem(at: kid) }
        }
    }
}

/// Quick Look for a downloaded search file (QLPreviewPanel, the system
/// panel §5.7 allows).
@MainActor
final class FileQuickLook: NSObject, QLPreviewPanelDataSource {
    static let shared = FileQuickLook()
    private var url: URL?

    func show(_ url: URL) {
        self.url = url
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { url == nil ? 0 : 1 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { url as NSURL? }
    }
}

/// Search People result actions (Calls ▸ person detail's Call / Chat):
/// the person's 1:1 chat, started when there is none yet.
@MainActor
enum SearchPersonActions {
    static func chat(_ p: TeamMember, _ m: WindowModel) {
        withThread(p, m) { id in
            m.navigator?.select(SectionSelection(id: id), in: .chat)
            m.navigator?.select(section: .chat)
        }
    }

    static func call(_ p: TeamMember, _ m: WindowModel, video: Bool = false) {
        withThread(p, m) { id in
            let key = (p.userId ?? p.id).lowercased()
            CallsSection.call(CallsSection.Person(name: p.displayName, personID: p.userId ?? p.id,
                                                  personKey: key, thread: id), m, video: video)
        }
    }

    private static func withThread(_ p: TeamMember, _ m: WindowModel, _ then: @escaping @MainActor (String) -> Void) {
        // msg-s2b F1: always the awaited, profile-bound resolve — a
        // display-name lookup can return another person's chat, and
        // openChatID may be stale by the time the create lands.
        guard let app = m.app else { return }
        Task { @MainActor in
            guard let id = await app.resolveOneToOneChatID(for: p) else {
                NSSound.beep()
                return
            }
            then(id)
        }
    }
}
