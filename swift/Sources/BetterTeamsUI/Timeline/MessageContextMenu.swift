// MessageContextMenu.swift — the message context menu (UI-SPEC §6.2.1)
// and the actions behind it.
//
// React ▸ (six quick + More…), Reply, Forward…, Copy, Copy Link ·
// Save/Unsave, Pin/Unpin, Translate, Mark as Unread · Edit,
// Delete… (own only). A failed send shows Retry and Delete instead; a
// failed delete adds Retry Delete above the normal actions.
// Three separator groups, one submenu level, no shortcuts (§6 context
// menus). Destructive actions confirm through `SheetPresenter` (R17).
import AppKit
import OstMacCore
import SwiftUI
import UniformTypeIdentifiers

/// Capability model shared by the context menu and the VoiceOver
/// actions: both surfaces offer exactly what the row's state allows,
/// from one source, so they can never diverge again. Pure and
/// unit-tested.
struct MessageCapabilities: Equatable {
    /// Which branch the row takes (failed sends and deleted stubs
    /// offer their small sets; everything else is the full set).
    enum Mode: Equatable { case failedSend, deletedStub, full }

    var mode: Mode
    // Full-mode actions (all true unless noted):
    var retryDelete = false
    var react = false
    var quickReact = false
    var reply = false
    var forward = false
    var shareOutlook = false
    var copy = false
    var copyLink = false
    var save = false
    var pin = false
    var translate = false
    var markUnread = false
    var edit = false
    var delete = false

    static func of(_ row: MessageRowData) -> MessageCapabilities {
        let m = row.message
        if row.send == .failed { return MessageCapabilities(mode: .failedSend) }
        if m.deleted, !row.deleteFailed { return MessageCapabilities(mode: .deletedStub) }
        // A delete the server did not confirm restores the message: it
        // keeps every normal action, with Retry Delete on top.
        return MessageCapabilities(
            mode: .full,
            retryDelete: row.deleteFailed,
            react: true,
            quickReact: HoverToolbarRules.isAvailable(row),
            reply: true, forward: true, shareOutlook: true, copy: true, copyLink: true,
            save: true, pin: true,
            translate: MessageTranslation.isEligible(m),
            markUnread: true,
            edit: m.isOwn && row.send == .none,
            delete: m.isOwn && row.send == .none)
    }
}

struct MessageContextMenu: View {
    let row: MessageRowData
    let actions: TimelineActions

    var body: some View {
        let m = row.message
        let caps = MessageCapabilities.of(row)
        switch caps.mode {
        case .failedSend:
            Button("Retry") { actions.retry(m) }
            Button("Copy") { actions.copy(m) }
            Divider()
            Button("Delete", role: .destructive) { actions.discard(m) }
        case .deletedStub:
            Button("Copy Link") { actions.copyLink(m) }
        case .full:
            if caps.retryDelete {
                Button("Retry Delete") { actions.retryDelete(m) }
                Divider()
            }
            if caps.react {
                Menu("React") {
                    ForEach(Indexed.wrap(ConversationStore.reactionEmojis)) { e in
                        Button(e.value) { actions.react(m, e.value) }
                    }
                    Divider()
                    Button("More…") { actions.moreReactions(m) }
                }
            }
            if caps.reply { Button("Reply") { actions.reply(m) } }
            if caps.forward { Button("Forward…") { actions.forward(m) } }
            if caps.shareOutlook { Button("Share to Outlook…") { actions.shareOutlook(m) } }
            if caps.copy { Button("Copy") { actions.copy(m) } }
            if caps.copyLink { Button("Copy Link") { actions.copyLink(m) } }
            Divider()
            if caps.save { Button(SavedMessages.menuTitle(isSaved: row.isSaved)) { actions.toggleSave(m) } }
            if caps.pin { Button(PinnedMessages.menuTitle(isPinned: row.isPinned)) { actions.togglePin(m) } }
            if caps.translate {
                Button(actions.translateTitle(m)) { actions.translate(m) }
            }
            if caps.markUnread { Button("Mark as Unread") { actions.markUnread(from: m) } }
            if caps.edit || caps.delete {
                Divider()
                if caps.edit { Button("Edit") { actions.edit(m) } }
                if caps.delete { Button("Delete…", role: .destructive) { actions.delete(m) } }
            }
        }
    }
}

/// Actions for timeline rows. Views call these; these call stores (R11).
@MainActor
final class TimelineActions {
    private let conv: ConversationStore
    private weak var model: WindowModel?
    private let services: ConversationServices
    /// Asks the timeline to center + highlight a row.
    var jumpHandler: ((String) -> Void)?
    /// Which row shows the hover toolbar (shared by all rows).
    let hover = MessageHover()
    /// This timeline's keyboard-selected message (C8c): Up/Down move it,
    /// the Conversation menu's message actions work on it.
    let keyboard = KeyboardMessageSelection()

    init(conv: ConversationStore, model: WindowModel?, services: ConversationServices) {
        self.conv = conv
        self.model = model
        self.services = services
    }

    var media: MediaLoader { services.media }
    private var chatID: String? { conv.chatID }
    private var graph: (any AccountGraph)? { model?.graph }

    func jump(to id: String) { jumpHandler?(id) }

    /// The selected message's row, if it is still in this conversation.
    func message(id: String) -> ChatMessage? {
        conv.messages.first { $0.id == id }
    }

    func react(_ m: ChatMessage, _ emoji: String) { conv.react(messageID: m.id, emoji: emoji) }
    func toggleReaction(_ m: ChatMessage, _ emoji: String) { conv.toggleReaction(messageID: m.id, emoji: emoji) }
    func moreReactions(_ m: ChatMessage) { services.composer.show(.reaction(messageID: m.id)) }

    func reply(_ m: ChatMessage) {
        if let id = chatID { services.composer.cancelEdit(chatID: id) }
        conv.beginReply(to: m)
        if let id = chatID { services.composer.requestFocus(chatID: id) }
    }

    func forward(_ m: ChatMessage) {
        model?.presentSheet(SheetRequest(ChatCommands.forwardSheet, in: model?.nav.section ?? .chat, arg: m.id))
    }

    /// Share one message as email (SHAREOUTLOOK): the sheet prefills
    /// To (empty) + subject + body from the message.
    func shareOutlook(_ m: ChatMessage) {
        model?.presentSheet(SheetRequest(ChatCommands.shareOutlookSheet, in: model?.nav.section ?? .chat, arg: m.id))
    }

    func copy(_ m: ChatMessage) {
        MessageActions.copy(m, highlighting: conv.ownDisplayName, write: MessageActions.liveCopyWriter)
    }

    func copyLink(_ m: ChatMessage) {
        // msg-s10c: a message Copy Link names the message (the chat
        // conversations route drops it).
        let url = CardActions.messageURL(chatID: chatID, messageID: m.id)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url.absoluteString, forType: .string)
    }

    /// Adaptive approval card → approvals hub (ADAPTIVE-ACTIONS): select
    /// the item first so the landing shows it, then switch sections.
    /// Unknown ids land on the hub's empty selection (safe, hub-owned).
    func openApproval(id: String) {
        guard let model else { return }
        ApprovalsSection.selectItem(id, model)
        model.navigator?.select(section: .native(.approvals))
    }

    func toggleSave(_ m: ChatMessage) {
        graph?.savedMessages.toggle(chatID: chatID, message: m)
    }

    func togglePin(_ m: ChatMessage) {
        graph?.pinnedMessages.toggle(chatID: chatID, message: m)
    }

    func translateTitle(_ m: ChatMessage) -> String {
        guard let e = services.translation.entry(for: m.id) else { return MessageTranslation.menuTitle }
        switch e.state {
        case .translated, .sameLanguage: return e.isVisible ? "Show Original" : "Show Translation"
        case .failed: return "Try Translating Again"
        case .pending: return MessageTranslation.menuTitle
        }
    }

    func translate(_ m: ChatMessage) {
        let store = services.translation
        Task { await store.toggle(m) }
    }

    /// Teams "Mark as unread" on a message (CHATSYNC2b R5). In a chat the
    /// Teams web client writes the chat's bookmark just behind its NEWEST
    /// message (prod config, not the clicked one), and the open chat stays
    /// unread until a newer message arrives or the owner leaves it.
    /// Channels keep the local-only mark.
    func markUnread(from m: ChatMessage) {
        guard let id = chatID else { return }
        if let app = model?.app, app.chats.chat(id: id) != nil {
            app.setChatUnread(id, unread: true, newest: ReadSync.latest(conv.messages))
        } else {
            graph?.unread.markUnread(chatID: id)
        }
    }

    func edit(_ m: ChatMessage) {
        guard let id = chatID else { return }
        conv.cancelReply()
        services.composer.beginEdit(m, chatID: id)
    }

    func delete(_ m: ChatMessage) {
        guard let model else { return }
        Self.confirmDelete(m, conv: conv, model: model, services: services)
    }

    /// Delete… (§9.5 alert): the message stays marked in the timeline
    /// while the alert is up, so it is clear which one goes.
    static func confirmDelete(_ m: ChatMessage, conv: ConversationStore, model: WindowModel,
                              services: ConversationServices) {
        let oneToOne = conv.chatID.flatMap { model.graph.chats.chat(id: $0) }.map { !$0.is_group } ?? false
        services.composer.markedMessageID = m.id
        model.confirm(title: "Delete this message?",
                      message: "It will be deleted for everyone in the chat.",
                      action: "Delete", perform: { [conv] in
                          conv.deleteMessage(id: m.id, isOneToOne: oneToOne)
                      }, finished: { [weak composer = services.composer] in
                          composer?.markedMessageID = nil
                      })
    }

    /// Retries a delete the server did not confirm (same bubble).
    func retryDelete(_ m: ChatMessage) {
        guard let model else { return }
        let oneToOne = conv.chatID.flatMap { model.graph.chats.chat(id: $0) }.map { !$0.is_group } ?? false
        conv.retryDelete(id: m.id, isOneToOne: oneToOne)
    }

    /// Re-sends in place of the failed bubble (never a duplicate row):
    /// same bubble, same client message id, verified before re-posting
    /// (§106 — a copy that landed late is never posted twice).
    func retry(_ m: ChatMessage) {
        conv.retry(id: m.id)
    }

    /// Failed sends never reached the server: dropped locally.
    func discard(_ m: ChatMessage) { conv.discardFailed(id: m.id) }

    // MARK: file chips (§6.2.1): the Files commands on the chip's file

    /// File chip: Open (demo previews instead), as Files ▸ Open.
    func openFile(_ d: InlineDoc) { runFile(FilesCommands.open, d) }

    /// File chip: Save to Downloads (Finder-style " 2" suffix, never
    /// overwriting) or Save As…; listed in Transfers and Files ▸
    /// Downloads. Demo writes to the demo tmp dir only.
    func saveFile(_ d: InlineDoc, choose: Bool) {
        runFile(choose ? FilesCommands.saveAs : FilesCommands.download, d)
    }

    /// File chip: Copy Link (sharing link to the pasteboard).
    func copyLink(file d: InlineDoc) { runFile(FilesCommands.copyLink, d) }

    private func runFile(_ c: CommandID, _ d: InlineDoc) {
        guard let m = model, let app = m.app, let files = m.provider(.files) as? FilesSection else { return }
        let chat = chatID
        let name = chat.map { id in
            m.graph.chats.chats.first { $0.id == id }?.name ?? FilesSection.channelName(id, app.teams.teams)
        } ?? "Chat"
        let source: UnifiedFileSource = ChannelTabsStore.isChannelID(chat ?? "") ? .channel : .chat
        files.perform(c, file: UnifiedFileRow(file: d.file, source: source, sourceName: name, sourceID: chat), m)
    }

    /// Opens the full-resolution viewer on this image (the bubble shows
    /// a 520px decode of the timeline URL; the viewer fetches the
    /// original). ←/→ step through the chat's images.
    func preview(image model: RemoteImageModel) {
        let alt = MessageRender.images(fromRaw: conv.messages.first { $0.id == model.messageID }?.raw)
            .first { $0.url == model.url }?.alt ?? ""
        let item = ImageViewerItem(url: model.url, messageID: model.messageID, alt: alt)
        let nav = ImageViewerNav(items: ImageViewerNav.items(from: conv.messages), current: item)
        let media = services.media
        ImageViewerController.shared.show(
            nav: nav,
            thumbs: { media.image(url: $0.url, messageID: $0.messageID).image },
            demo: self.model?.options.demo ?? false,
            saver: { [weak self] data, type, alt, choose, window in
                let ext = type?.preferredFilenameExtension ?? "png"
                self?.save(bytes: data, name: ImageSave.filename(alt: alt, ext: ext),
                           type: type ?? .png, choose: choose, window: window)
            })
    }

    /// Saves a timeline image (a chat attachment) to ~/Downloads, or
    /// through a Save panel that opens there; the file is listed in
    /// Transfers and Files ▸ Downloads (TransferStore). Demo writes to
    /// the demo tmp dir only, never the chosen folder.
    /// Saves the original bytes, fetched the way the viewer fetches them
    /// (`FullResImageModel`), not the bubble's 520px decode; the decode is
    /// re-encoded to PNG only when the original can't be fetched.
    func save(image media: RemoteImageModel, alt: String, choose: Bool) {
        guard let m = model else { return }
        let window = FilesSection.window(m)
        // Demo stays offline: the same canned fetcher the viewer uses,
        // never a live network load from the save path.
        let demo = m.options.demo
        let original = FullResImageModel(
            thumbURL: media.url, messageID: media.messageID,
            fetcher: demo ? { @Sendable url in try DemoMedia.data(for: url) } : nil)
        let decoded = media.image
        Task { [weak self] in
            guard let (data, type) = await ImageSave.bytes(original: original, fallback: decoded) else { return }
            let ext = type.preferredFilenameExtension ?? "png"
            self?.save(bytes: data, name: ImageSave.filename(alt: alt, ext: ext), type: type, choose: choose,
                       window: window)
        }
    }

    /// Writes image bytes (a re-encoded decode, or the viewer's original)
    /// to ~/Downloads or through a Save panel sheet on `window`.
    func save(bytes png: Data, name: String, type: UTType, choose: Bool, window: NSWindow?) {
        guard let m = model, let app = m.app else { return }
        let demo = m.options.demo
        let chat = chatID
        let origin = chat.map { id in
            m.graph.chats.chats.first { $0.id == id }?.name ?? FilesSection.channelName(id, app.teams.teams)
        } ?? "Chat"
        let transfers = app.transfers
        // Automatic destinations claim an exclusive file (O_EXCL +
        // Finder-style " 2" suffix on collision), never
        // existence-check-then-overwrite: two racing saves, or a file
        // swapped in between, can't alias or clobber each other.
        let record: (URL, String) -> Void = { dir, leaf in
            let id = transfers.begin(FileTransfer(name: leaf, direction: .download, origin: origin,
                                                  originID: chat, path: dir.appendingPathComponent(leaf).path,
                                                  size: UInt64(png.count)))
            guard let url = SaveDestinations.reserveAndWrite(dir: dir, leaf: leaf, bytes: png) else {
                transfers.fail(id, message: "The image couldn\u{2019}t be saved.")
                return
            }
            transfers.finish(id, path: url.path)
        }
        let demoDir = URL(fileURLWithPath: (UnifiedFilesStore.demoSaveDestination(filename: name) as NSString)
            .deletingLastPathComponent)
        guard choose else {
            return record(demo ? demoDir : TeamsFrameDownloads.defaultDirectory(), name)
        }
        guard let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        panel.directoryURL = TeamsFrameDownloads.defaultDirectory()
        panel.beginSheetModal(for: window) { r in
            guard r == .OK, let url = panel.url else { return }
            // An explicit user-picked path carries the user's own
            // overwrite consent (the panel confirms replacement), so it
            // writes that exact path; the demo still redirects into its
            // tmp dir with an exclusive claim.
            if demo {
                record(demoDir, url.lastPathComponent)
            } else {
                let id = transfers.begin(FileTransfer(name: url.lastPathComponent, direction: .download,
                                                      origin: origin, originID: chat, path: url.path,
                                                      size: UInt64(png.count)))
                if (try? png.write(to: url)) != nil {
                    transfers.finish(id, path: url.path)
                } else {
                    transfers.fail(id, message: "The image couldn\u{2019}t be saved.")
                }
            }
        }
    }
}
