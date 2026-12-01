// ConversationServices.swift — per-window conversation state that is
// not domain state (UI-SPEC §6.2, §11.3): composer model, translation
// store (session attached by ConversationDetail's translationTask),
// media loader, attachment staging, GIF key. One per WindowModel.
import AppKit
import Combine
import OstMacCore
import SwiftUI

/// Popovers anchored to the composer (§6.2.2), one at a time (R17) by
/// construction: the composer holds a single optional value.
enum ComposerPopover: Hashable, Identifiable {
    case mention
    case reaction(messageID: String)
    case gif
    case sticker
    case sendLater
    case praise
    case loop

    var id: String {
        switch self {
        case .mention: "mention"
        case .reaction(let m): "reaction:\(m)"
        case .gif: "gif"
        case .sticker: "sticker"
        case .sendLater: "sendLater"
        case .praise: "praise"
        case .loop: "loop"
        }
    }

    /// Evidence route names (`popover=<name>`, demo only).
    init?(evidenceName: String, lastMessageID: String?) {
        switch evidenceName {
        case ChatCommands.mentionPopover: self = .mention
        case ChatCommands.gifPopover: self = .gif
        case ChatCommands.stickerPopover: self = .sticker
        case ChatCommands.sendLaterPopover: self = .sendLater
        case ChatCommands.praisePopover: self = .praise
        case ChatCommands.loopPopover: self = .loop
        case ChatCommands.reactionPopover:
            guard let lastMessageID else { return nil }
            self = .reaction(messageID: lastMessageID)
        default: return nil
        }
    }
}

/// Composer UI state shared by the composer and the timeline's context
/// menu (Edit, React ▸ More…). Drafts are per chat.
@MainActor
final class ComposerModel: ObservableObject {
    @Published var drafts: [String: String] = [:]
    /// COMPOSER-B: per-chat importance level + announcement subject
    /// (channel posts). Reset on every send — a fresh post starts plain.
    @Published var importanceLevels: [String: MessageImportance] = [:]
    @Published var subjects: [String: String] = [:]
    @Published var popover: ComposerPopover?
    /// Polls lane: the create sheet, per chat (message §5 row 2). Set by
    /// the composer's Poll button or by evidence (`pollsheet=1`); each
    /// composer's sheet binds to its own chat so a sheet staged in one
    /// window never opens in another.
    @Published private(set) var pollSheetChatID: String?
    /// Own message being edited, per chat (message §5 row 2): the staged
    /// message plus the draft it displaced, so Save/Cancel restores the
    /// pre-edit draft instead of clearing it.
    struct EditSession {
        var message: ChatMessage
        var preEditDraft: String
    }
    @Published private var editSessions: [String: EditSession] = [:]
    /// Latest focus bump (any chat). Per-chat generations are in
    /// `focusGenerations`; views observe this counter's changes.
    @Published var focusRequest = 0
    /// Chats with a claimed send in flight (message §5 row 3). Every
    /// composer input path funnels through one claim, so a second
    /// submit — button, Return, ⌘Return — cannot start while the first
    /// is still uploading or posting.
    @Published private var sendClaims: Set<String> = []
    /// Per-chat focus generations (message §5 row 2): a popout's focus
    /// request no longer steals focus from the main composer.
    private var focusGenerations: [String: Int] = [:]
    /// The message a confirmation alert (Delete…) acts on: the timeline
    /// marks it while the alert is up.
    @Published var markedMessageID: String?
    /// Evidence `popover=` applied (once per window).
    var evidenceApplied = false
    /// The window's timelines in creation order (a channel's Posts and
    /// its thread inspector both show a thread's root): one of them
    /// presents the reaction picker.
    private var timelineRefs: [WeakTimeline] = []
    private struct WeakTimeline { weak var value: AnyObject? }
    /// Caret the field last reported, and whether IME composition was
    /// in progress then. Plain vars (never re-render): the mention
    /// trigger reads the caret, not the draft end.
    var lastCaret = 0
    var composing = false
    /// Caret to restore after the next applied draft swap (a mention
    /// completion landing mid-draft), consumed by the text view.
    var pendingCaret: Int?

    func register(timeline: AnyObject) {
        timelineRefs.removeAll { $0.value == nil }
        timelineRefs.append(WeakTimeline(value: timeline))
    }

    var timelines: [AnyObject] { timelineRefs.compactMap(\.value) }

    func draft(_ chatID: String) -> String { drafts[chatID] ?? "" }

    func setDraft(_ text: String, for chatID: String) {
        if drafts[chatID] != text { drafts[chatID] = text }
    }

    /// COMPOSER-B: importance level for this chat (`.normal` unset).
    func importance(for chatID: String) -> MessageImportance {
        importanceLevels[chatID] ?? .normal
    }

    func setImportance(_ level: MessageImportance, for chatID: String) {
        if level == .normal {
            importanceLevels.removeValue(forKey: chatID)
        } else if importanceLevels[chatID] != level {
            importanceLevels[chatID] = level
        }
    }

    /// COMPOSER-B: announcement subject for this channel (`""` unset).
    func subject(for chatID: String) -> String {
        subjects[chatID] ?? ""
    }

    func setSubject(_ text: String, for chatID: String) {
        if subjects[chatID] != text { subjects[chatID] = text }
    }

    /// COMPOSER-B: clear send options after a post (draft clears with it).
    func resetSendOptions(chatID: String) {
        importanceLevels.removeValue(forKey: chatID)
        subjects.removeValue(forKey: chatID)
    }

    /// Account boundary (message §5 row 1): drops every account-owned
    /// composer cache.
    func resetForAccount() {
        drafts = [:]
        importanceLevels = [:]
        subjects = [:]
        popover = nil
        pollSheetChatID = nil
        editSessions = [:]
        focusRequest = 0
        focusGenerations = [:]
        markedMessageID = nil
        sendClaims = []
    }

    /// The message being edited in `chatID`, if any (Return saves it
    /// through `conv.edit`).
    func edit(for chatID: String) -> ChatMessage? {
        editSessions[chatID]?.message
    }

    /// All edit sessions, keyed by chat (message §5 row 2). Views bound
    /// to one conversation at a time (the timeline) filter by the chat
    /// they currently show — a popout's edit never marks a main-window
    /// row.
    func editSessionsPublisher() -> AnyPublisher<[String: EditSession], Never> {
        $editSessions.eraseToAnyPublisher()
    }

    func beginEdit(_ m: ChatMessage, chatID: String) {
        popover = nil
        // A second beginEdit on the same chat keeps the ORIGINAL draft:
        // re-staging must not clobber what Save/Cancel will restore.
        let pre = editSessions[chatID]?.preEditDraft ?? drafts[chatID] ?? ""
        editSessions[chatID] = EditSession(message: m, preEditDraft: pre)
        setDraft(m.content, for: chatID)
        requestFocus(chatID: chatID)
    }

    /// Ends the edit, restoring the draft the edit displaced (message
    /// §5 row 2: Save/Cancel preserves the pre-edit draft).
    func endEdit(chatID: String) {
        let pre = editSessions[chatID]?.preEditDraft ?? ""
        editSessions.removeValue(forKey: chatID)
        setDraft(pre, for: chatID)
    }

    /// Cancels any edit in `chatID` (e.g. starting a reply), restoring
    /// the pre-edit draft.
    func cancelEdit(chatID: String) {
        guard editSessions[chatID] != nil else { return }
        endEdit(chatID: chatID)
    }

    /// Ask one chat's composer to take focus (message §5 row 2). Bumps
    /// the shared counter (observed by every composer) and records the
    /// generation for that chat; a composer only reacts to its own chat.
    func requestFocus(chatID: String) {
        focusRequest += 1
        focusGenerations[chatID] = focusRequest
    }

    /// The focus generation for `chatID` (0 = never requested).
    func focusRequest(for chatID: String) -> Int {
        focusGenerations[chatID] ?? 0
    }

    /// Opens the poll sheet for `chatID` (message §5 row 2).
    func openPoll(for chatID: String) {
        pollSheetChatID = chatID
    }

    /// Closes the poll sheet if it belongs to `chatID`.
    func closePoll(for chatID: String) {
        if pollSheetChatID == chatID { pollSheetChatID = nil }
    }

    /// Claims the one send for `chatID` (message §5 row 3). Returns
    /// false when a send is already in flight — the caller must not
    /// start another.
    func claimSend(chatID: String) -> Bool {
        guard !sendClaims.contains(chatID) else { return false }
        sendClaims.insert(chatID)
        return true
    }

    /// True while `chatID` has a claimed send in flight.
    func sendClaimed(chatID: String) -> Bool {
        sendClaims.contains(chatID)
    }

    /// Releases `chatID`'s send claim (always paired with a claim).
    func releaseSend(chatID: String) {
        sendClaims.remove(chatID)
    }

    /// Opens a popover; a second request replaces the first (never two).
    func show(_ p: ComposerPopover) { popover = p }
}

/// Owns remote media models so rows never start network loads (R24):
/// the timeline controller prefetches when messages arrive, rows only
/// observe. Keyed by URL (+ message for images, the cache key).
@MainActor
final class MediaLoader {
    /// Bound: handles evict oldest-first past the cap (message §5 row 1).
    /// The handles are cheap — decoded bytes stay in the shared,
    /// already-bounded byte caches — so the cap only bounds handle +
    /// observation cost, and a re-prefetch after eviction reloads from
    /// those caches. Tests pin the caps (`MsgS5aRegressionTests`).
    static let maxImages = 500
    static let maxPreviews = 300
    private var images: [String: RemoteImageModel] = [:]
    private var imageOrder: [String] = []
    private var previews: [String: LinkPreviewModel] = [:]
    private var previewOrder: [String] = []
    private let demo: Bool

    init(demo: Bool) { self.demo = demo }

    /// Handle counts (tests).
    var imageCount: Int { images.count }
    var previewCount: Int { previews.count }

    /// Account boundary (switch/logout): drops every handle (message §5
    /// row 1). Rows keep their own refs; a later prefetch rebuilds from
    /// the shared byte caches.
    func reset() {
        images = [:]
        imageOrder = []
        previews = [:]
        previewOrder = []
    }

    func image(url: String, messageID: String) -> RemoteImageModel {
        let key = messageID + "\n" + url
        if let m = images[key] { return m }
        let m = RemoteImageModel(url: url, messageID: messageID,
                                 fetcher: demo ? { @Sendable url in try DemoMedia.data(for: url) } : nil)
        images[key] = m
        imageOrder.append(key)
        evictImagesIfNeeded()
        return m
    }

    func preview(url: String) -> LinkPreviewModel {
        if let m = previews[url] { return m }
        // Demo stays offline: a canned page titled from the URL path.
        let m = LinkPreviewModel(urlString: url, fetcher: demo ? { @Sendable u in
            Data("<html><head><title>\(MediaLoader.demoTitle(u))</title></head></html>".utf8)
        } : nil)
        previews[url] = m
        previewOrder.append(url)
        evictPreviewsIfNeeded()
        return m
    }

    private func evictImagesIfNeeded() {
        while images.count > Self.maxImages, let oldest = imageOrder.first {
            imageOrder.removeFirst()
            images.removeValue(forKey: oldest)
        }
    }

    private func evictPreviewsIfNeeded() {
        while previews.count > Self.maxPreviews, let oldest = previewOrder.first {
            previewOrder.removeFirst()
            previews.removeValue(forKey: oldest)
        }
    }

    nonisolated static func demoTitle(_ url: URL) -> String {
        let words = url.path.split(separator: "/").map { $0.capitalized }
        return words.isEmpty ? (url.host ?? "Link") : words.joined(separator: " ")
    }

    /// Starts loads for every image and first link in `messages`
    /// (idempotent: models load once).
    func prefetch(_ messages: [ChatMessage]) {
        for m in messages where !m.deleted {
            for img in MessageRender.images(fromRaw: m.raw) where !img.isEmoticon {
                image(url: img.url, messageID: m.id).load()
            }
            if let link = LinkPreviewRules.previewURL(for: m) {
                // Demo bytes are canned (no network): only live automatic
                // third-party prefetch needs the explicit unfurl opt-in.
                preview(url: link).load(automatic: !demo)
            }
            for card in MessageBubbleState.cards(for: m) {
                for url in Self.imageURLs(card.body) { image(url: url, messageID: m.id).load() }
            }
        }
    }

    static func imageURLs(_ elements: [AdaptiveCard.Element]) -> [String] {
        elements.flatMap { e -> [String] in
            switch e {
            case .image(let i): [i.url]
            case .container(let c): imageURLs(c.items)
            case .columns(let c): c.columns.flatMap { imageURLs($0) }
            case .text, .facts: []
            }
        }
    }
}

/// Which link gets a preview card: the first sanitized https URL of a
/// message without images, cards, or bot rows (pure, unit-tested).
enum LinkPreviewRules {
    static func previewURL(for m: ChatMessage) -> String? {
        guard !m.deleted, MessageRender.images(fromRaw: m.raw).isEmpty,
              MessageRender.botPosts(fromRaw: m.raw ?? m.content).isEmpty,
              !MessageBubbleState.shouldShowCards(for: m),
              let raw = LinkPreviewParse.firstCandidate(for: m),
              let url = LinkPreviewParse.sanitizedURL(from: raw),
              url.scheme?.lowercased() == "https"
        else { return nil }
        return url.absoluteString
    }
}

@MainActor
final class ConversationServices {
    let composer = ComposerModel()
    /// The focused timeline's actions (C8c): the window's timelines
    /// register on load and re-register on focus; the Conversation
    /// menu's message commands work through these.
    weak var messageActions: TimelineActions?
    /// Demo translates with in-memory defaults, so a demo session never
    /// reads or writes the real target language.
    let translation: TranslationStore
    let media: MediaLoader
    /// Staged attachments, per chat (message §5 row 2): files staged in
    /// one conversation can never send from another's composer.
    private var attachmentStores: [String: ComposeAttachmentsStore] = [:]
    let isDemo: Bool
    private var gifKey: String?
    /// When the last empty read happened: empty (and denied) reads are
    /// negatively cached for one interval instead of hitting the
    /// keychain on every body evaluation.
    private var gifKeyEmptyAt: Date?
    /// Re-read empty availability at most this often (a Settings save
    /// posts `klipyKeyDidChange` and resets immediately regardless).
    static let gifKeyRecheckInterval: TimeInterval = 5
    /// Key source (tests inject memory; live reads the keychain).
    var keyStore: KlipyKeyStore = KlipySystemKeychain()
    private var gifKeyObserver: NSObjectProtocol?

    init(demo: Bool) {
        isDemo = demo
        translation = TranslationStore(defaults: demo ? MemoryDefaults() : .standard)
        media = MediaLoader(demo: demo)
        // Synchronous delivery (queue nil): every `saveKey` caller runs
        // on the main thread (Settings, tests), so a save invalidates
        // the caches before the next read — a later-saved key applies
        // without relaunch, with no async gap for a body check to slip
        // through on the stale negative cache.
        gifKeyObserver = NotificationCenter.default.addObserver(
            forName: .klipyKeyDidChange, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteKeyChanged() }
        }
    }

    deinit {
        if let o = gifKeyObserver { NotificationCenter.default.removeObserver(o) }
    }

    /// A key write (save or clear) invalidates both caches now: the next
    /// read re-reads instead of waiting out the negative cache.
    private func noteKeyChanged() {
        gifKey = nil
        gifKeyEmptyAt = nil
    }

    /// Builds per-chat attachment stores. Tests replace this with
    /// injected upload/size seams; production keeps the live idempotent
    /// uploader (§106: one client message id per row across Retry).
    var makeAttachmentStore: () -> ComposeAttachmentsStore = {
        ComposeAttachmentsStore(uploadIdem: ComposeAttachmentsStore.liveIdemUpload)
    }

    /// The staged-attachment store for `chatID`, created on first use
    /// (message §5 row 2: scoped to the conversation).
    /// Demo uploads are fabricated by `uploadPending(isDemo:)`.
    func attachments(for chatID: String) -> ComposeAttachmentsStore {
        if let s = attachmentStores[chatID] { return s }
        let s = makeAttachmentStore()
        attachmentStores[chatID] = s
        return s
    }

    /// Executes a claimed send (message §5 row 3): uploads the request's
    /// attachments first so text and files send together, revalidates
    /// owner + target + reply after the upload, then posts the text.
    /// Returns whether the text was accepted (`conv.send`'s return is
    /// the durable acceptance: optimistic bubble + journal). The caller
    /// clears the draft and send options only on `true`; everything else
    /// preserves user data — failed rows stay for Retry with the store's
    /// error banner, and a moved target restores the text instead of
    /// posting it into the wrong conversation.
    @discardableResult
    func performSend(_ request: ComposerSendRequest, conv: ConversationStore, currentAccountKey: String?) async -> Bool {
        let store = attachments(for: request.chatID)
        let files = await store.uploadPending(chatID: request.chatID, isDemo: isDemo)
        // Uploaded rows are transient either way (their messages posted
        // on upload); failed rows stay staged for Retry.
        defer { store.clearFinished() }
        guard currentAccountKey == request.accountKey, conv.chatID == request.chatID else {
            // Navigated or switched mid-upload: nothing posts anywhere.
            composer.setDraft(request.body, for: request.chatID)
            return false
        }
        if conv.replyTarget?.id != request.reply?.id {
            // Reply state moved during the upload (cancel or re-arm):
            // the claimed request no longer matches user intent.
            composer.setDraft(request.body, for: request.chatID)
            return false
        }
        if !request.body.isEmpty {
            conv.send(text: request.body, importance: request.importance,
                      subject: request.subject, mentions: request.mentions)
            return true
        }
        if isDemo, !files.isEmpty {
            conv.send(text: files.map { "📎 \($0.name)" }.joined(separator: "\n"))
            return true
        }
        // Live files-only send: each file posted its own message on
        // upload; there is no text to accept.
        return false
    }

    /// GIF search needs a Klipy key (§6.2.2): demo uses canned GIFs and
    /// never reads the keychain; live reads it lazily. A set key stays
    /// cached (no keychain hit per check); an empty read is negatively
    /// cached for one interval, and any Settings save resets both
    /// immediately (SPECFIX-P2 #17: a later-saved key applies without
    /// relaunch, a cleared key revokes without relaunch).
    var hasGIFKey: Bool {
        if isDemo { return true }
        // A denied keychain read degrades to "no GIF key" for this
        // availability gate only (try?): it never wipes, and an explicit
        // Save Key still reports its own typed failure in Settings.
        if let k = gifKey, !k.isEmpty { return true }
        if let at = gifKeyEmptyAt,
           Date().timeIntervalSince(at) < Self.gifKeyRecheckInterval { return false }
        gifKeyEmptyAt = Date()
        if let k = try? KlipyClient.storedKey(store: keyStore), !k.isEmpty {
            gifKey = k
            gifKeyEmptyAt = nil
            return true
        }
        return false
    }

    func searchGIFs(_ query: String) async -> [KlipyGIF] {
        (try? await searchGIFsResult(query).get()) ?? []
    }

    /// Throwing form: distinguishes a network failure (retryable error)
    /// from a genuine no-hits result (empty success).
    func searchGIFsResult(_ query: String) async -> Result<[KlipyGIF], Error> {
        if isDemo {
            return .success([KlipyGIF(id: "demo-gif-1", title: "Celebrate", previewURL: DemoMedia.gif1,
                                      fullURL: DemoMedia.gif1Full)])
        }
        guard hasGIFKey, let key = gifKey else { return .failure(KlipyError.missingKey) }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            return .success(try await (q.isEmpty ? KlipyClient.trending(apiKey: key)
                                                 : KlipyClient.search(query: q, apiKey: key)))
        } catch {
            return .failure(error)
        }
    }

    /// Demo keeps its own queue in the app's temporary directory, so a
    /// demo session never writes the real `scheduled.json`.
    private lazy var demoScheduled = ScheduledSendStore(
        path: FileManager.default.temporaryDirectory
            .appendingPathComponent("BetterTeams-demo-scheduled-\(ProcessInfo.processInfo.processIdentifier).json").path)

    /// The one injected set: the composer's queue is the app's queue
    /// (demo and live), so the Settings list, the timer, and the send
    /// box all act on the same store. The local demo queue only serves
    /// tests and windows with no app.
    func scheduled(_ m: WindowModel?) -> ScheduledSendStore? {
        m?.app?.scheduled ?? (isDemo ? demoScheduled : nil)
    }

    /// Per-chat notification level, mute and hide (§6.2 Info). Demo keeps
    /// its own rules file in the temporary directory, so a demo session
    /// never writes the real `rules.json`.
    /// Demo rows state their Teams mute state (DemoData chats), adopted
    /// like a fetched chat page.
    private lazy var localRules: RulesStore = {
        let r = RulesStore(
            path: FileManager.default.temporaryDirectory
                .appendingPathComponent("BetterTeams-demo-rules-\(ProcessInfo.processInfo.processIdentifier).json").path)
        if isDemo { r.adoptServerMutes(DemoData.chats) }
        return r
    }()

    /// Same single-set rule as the queue: the app's rules when there is
    /// an app (demo and live), the local demo copy only without one.
    func rules(_ m: WindowModel?) -> RulesStore {
        if let r = m?.app?.rules { return r }
        return localRules
    }

    /// Per-chat snooze (§6.2 Info). Snoozes are keyed by chat id and
    /// always expire. The no-app fallback is in memory in demo, so a
    /// demo session never touches the real snooze expiries.
    private lazy var localSnooze = SnoozeStore(defaults: isDemo ? MemoryDefaults() : .standard)

    func snooze(_ m: WindowModel?) -> SnoozeStore {
        m?.app?.snooze ?? localSnooze
    }

    /// Chat list rows follow the open conversation (one source): when
    /// its newest message is newer than the row's last message (a send,
    /// a queued own message), the row takes its preview and time.
    private var previewSync: AnyCancellable?
    /// Chats whose newest message failed to send, from the same source
    /// as the timeline's "Not Sent" (the open conversation's
    /// `failedIDs`); a row keeps the mark until its chat is reopened
    /// without a failed newest message.
    let sendFailures = SendFailures()

    func syncListPreviews(_ m: WindowModel) {
        guard previewSync == nil else { return }
        let conv = m.graph.conv
        let chats = m.graph.chats
        let failures = sendFailures
        // Demo chats ship pre-failed sends: their rows carry the mark
        // before the chat is ever opened (the list never lies about it).
        if m.options.demo {
            for c in DemoData.chats {
                let failed = DemoData.failedIDs(for: c.id)
                if let last = DemoData.messages(for: c.id).last(where: { !$0.deleted }), failed.contains(last.id) {
                    failures.set(chatID: c.id, failed: true)
                }
            }
        }
        previewSync = conv.$messages.combineLatest(conv.$failedIDs)
            .receive(on: DispatchQueue.main)
            .sink { [weak conv, weak chats] _ in
                guard let conv, let chats, let id = conv.chatID else { return }
                let last = conv.messages.last(where: { !$0.deleted })
                failures.set(chatID: id, failed: last.map { conv.failedIDs.contains($0.id) } ?? false)
                guard let row = chats.chat(id: id), let last else { return }
                let rowTime = row.last_message_time.flatMap(TeamsTime.parseISO)
                guard let t = TeamsTime.parseISO(last.timestamp), rowTime.map({ t > $0 }) ?? true else { return }
                chats.ingest(realtime: RealtimeMessage(
                    chatID: id, msgId: last.id, sender: last.sender,
                    text: MessageRender.bubbleText(for: last), time: last.timestamp,
                    isEdit: false, raw: last.raw))
            }
    }

    /// The window's services, owned by the window model itself (message §5
    /// row 1): no static registry, so closing a window releases its
    /// services, and a recycled object address can never alias a live
    /// window's state.
    static func of(_ m: WindowModel) -> ConversationServices {
        m.conversationServices
    }

    /// Account boundary (switch/logout, message §5 row 1): drops every
    /// account-owned cache the window held — drafts, send options, edit
    /// sessions, polls, focus, marks, media handles, staged attachments,
    /// failure marks, the GIF-key cache and cached translations — cancels
    /// the list-preview subscription and resubscribes it to the new
    /// graph's stores. The new account never paints the old one's state.
    func resetForAccount(_ m: WindowModel) {
        composer.resetForAccount()
        media.reset()
        // Staged rows reference local files that must not send as
        // another account.
        attachmentStores = [:]
        sendFailures.clear()
        gifKey = nil
        translation.resetForAccount()
        previewSync?.cancel()
        previewSync = nil
        syncListPreviews(m)
    }
}

/// Chat ids whose newest message is marked "Not Sent" (§6.2 row, R13).
@MainActor
final class SendFailures: ObservableObject {
    @Published private(set) var chatIDs: Set<String> = []

    func set(chatID: String, failed: Bool) {
        guard chatIDs.contains(chatID) != failed else { return }
        if failed { chatIDs.insert(chatID) } else { chatIDs.remove(chatID) }
    }

    /// Account boundary: failure marks belong to the old account's rows.
    func clear() {
        chatIDs = []
    }
}
