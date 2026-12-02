// PopOutStore.swift — e1-popout: pop-out chat registry.
//
// One chat id = max one pop-out window. The registry tracks which chats
// are visibly popped (the unread + Mentions open-chat parity set), caches
// one ConversationStore per popped chat for the session (re-pop restores
// without reload), and caches per-chat drafts (close loses nothing).
//
// Fan-out: `ingest(realtime:)` routes a live event to its pop-out store
// (the AppState feed calls this beside the main `isFor` guard — the main
// selection never moves for pop-out traffic). Send mirroring: `bind(main:)`
// wires both directions through `ConversationStore.onLocalSend`, so an
// own-bubble posted in either window appears in both timelines (upsert by
// id — the mirror never re-mirrors, so no echo loop).
//
//   let pops = PopOutStore()
//   pops.bind(main: conv)
//   if pops.pop(chatID: id) { openWindow(value: id) } // else focus it
//   pops.ingest(realtime: msg) // fan-out beside the main guard
//   pops.close(chatID: id) // red dot: visible drops, store+draft stay
import Combine
import Foundation

/// Popped-chat registry + per-chat stores + draft cache.
@MainActor
public final class PopOutStore: ObservableObject {
    /// Currently visible pop-outs (the unread/Mentions open-chat set).
    @Published public private(set) var poppedIDs: Set<String> = []
    /// Session store cache (chatID → store). Plain (never @Published):
    /// resolved during window-body eval, must not republish mid-render.
    public private(set) var stores: [String: ConversationStore] = [:]
    /// Per-chat draft cache (continuous save, close-proof).
    private var drafts: [String: String] = [:]
    private weak var main: ConversationStore?

    public init() {}

    /// The main window's chat snapshots (histload): a pop-out opens from
    /// the cached history instantly, like the main timeline. Shared, not
    /// a second instance, so both windows see one set of snapshots.
    public var historyCache: MessageHistoryCache? {
        didSet { for s in stores.values { s.historyCache = historyCache } }
    }

    /// Owning account (d1-accounts, A5): every cached store was opened
    /// under this account. Set by `resetForAccount`; a mismatch means
    /// the registry still holds another account's windows.
    public private(set) var owningAccountID: String?

    /// d1-accounts (A5): close every window, flush each cached store to
    /// the OUTGOING cache, then drop all cached state and repoint at the
    /// new account's cache. The old `didSet` repoint alone left A's
    /// messages, chat IDs, drafts and sends in stores that B then read
    /// and persisted — never point a populated store at another user's
    /// disk. Stores flush via their own `resetForAccount` (persists to
    /// the still-attached old cache, bumps generation to invalidate
    /// in-flight work, clears identity-bound rows).
    public func resetForAccount(accountID: String, historyCache: MessageHistoryCache?) {
        mirrorCancellables.removeAll()
        for s in stores.values { s.resetForAccount(displayName: nil) }
        stores.removeAll()
        drafts.removeAll()
        poppedIDs.removeAll()
        owningAccountID = accountID
        self.historyCache = historyCache
    }

    /// Visible windows' stores only (A5): closed windows stay cached for
    /// instant re-pop but must never be polled — a closed A window would
    /// otherwise issue reads and persist into B.
    public func visibleStores() -> [ConversationStore] {
        poppedIDs.compactMap { stores[$0] }
    }

    /// Pure visible set: the main-open chat plus every popped chat.
    nonisolated public static func visibleChatIDs(
        open: String?, popped: Set<String>
    ) -> Set<String> {
        var out = popped
        if let open { out.insert(open) }
        return out
    }

    /// Visible set against the live registry.
    public func visibleChatIDs(open: String?) -> Set<String> {
        Self.visibleChatIDs(open: open, popped: poppedIDs)
    }

    /// Settle + failed-flag mirror state: the failed path fires no tap,
    /// so the published flag is watched (a no-op when the peer never
    /// mirrored the bubble).
    private var mirrorCancellables = Set<AnyCancellable>()

    /// The main-window store (send-mirror counterpart). Wires the main
    /// side and any stores already cached; `store(for:)` wires the rest.
    public func bind(main: ConversationStore) {
        self.main = main
        main.onLocalSend = { [weak self] bubble in
            self?.mirrorFromMain(bubble)
        }
        // POST-response settle lands through here (never an echo): the
        // previous tap stays first so list rows still update.
        let prevSettled = main.onSendSettled
        main.onSendSettled = { [weak self] chat, settled in
            prevSettled?(chat, settled)
            Task { @MainActor [weak self] in
                guard let self, let m = self.main else { return }
                self.mirrorSettled(from: m, chat: chat, settled: settled)
            }
        }
        // ID renames (POST confirm or echo) rename poll votes and saves
        // with them: the previous tap stays first for the same reason.
        let prevRenamed = main.onMessageIDSettled
        main.onMessageIDSettled = { chat, from, to in
            prevRenamed?(chat, from, to)
            PollRegistry.settle(fromMessageID: from, toMessageID: to, chatID: chat)
        }
        // A discard in one window removes the peer's copy
        // (full-lifecycle mirror): without this the peer keeps a failed
        // bubble the user deleted elsewhere. Previous tap preserved.
        let prevDiscarded = main.onSendDiscarded
        main.onSendDiscarded = { [weak self] cmid in
            prevDiscarded?(cmid)
            Task { @MainActor [weak self] in
                guard let self, let m = self.main else { return }
                self.mirrorDiscarded(from: m, cmid: cmid)
            }
        }
        mirrorFailedIDs(of: main)
        for (_, s) in stores {
            inheritContext(s)
            wireMirror(s)
        }
    }

    /// Pop a chat: true when newly popped, false when already popped
    /// (caller focuses the existing window) or the id is blank.
    @discardableResult
    public func pop(chatID: String) -> Bool {
        let id = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !poppedIDs.contains(id) else { return false }
        _ = store(for: id) // window content exists before it renders
        poppedIDs.insert(id)
        return true
    }

    /// True while the chat has a visible pop-out window.
    public func isPopped(chatID: String) -> Bool {
        poppedIDs.contains(chatID)
    }

    /// Window closed (red dot): the chat leaves the visible set (unread
    /// + Mentions resume accruing) while its store and draft stay cached
    /// for the session — re-pop restores both with no reload.
    public func close(chatID: String) {
        poppedIDs.remove(chatID)
    }

    /// Cached store for a chat, created + mirror-wired on demand. Blank
    /// ids still resolve (callers fall back to the id as the name).
    /// A new store inherits the main window's account binding (account,
    /// core runner, send transport) and identity — a bare store would
    /// otherwise send and stamp on the active profile instead of the
    /// window's account.
    public func store(for chatID: String) -> ConversationStore {
        if let s = stores[chatID] { return s }
        let s = ConversationStore()
        s.historyCache = historyCache
        inheritContext(s)
        stores[chatID] = s
        wireMirror(s)
        return s
    }

    /// Point one cached store at the main window's account + identity.
    /// Identity adopts only when the store has none (never clobber a
    /// store that already opened under its own account).
    private func inheritContext(_ s: ConversationStore) {
        guard let m = main else { return }
        s.accountID = m.accountID
        s.coreRunner = m.coreRunner
        s.sendTransport = m.sendTransport
        if s.ownDisplayName == nil, let name = m.ownDisplayName {
            s.adoptIdentity(displayName: name)
        }
    }

    /// Live-event fan-out: routes to the popped store only. True when a
    /// visible pop-out consumed the event (caller refreshes Seen state).
    @discardableResult
    public func ingest(realtime message: RealtimeMessage) -> Bool {
        guard poppedIDs.contains(message.chatID),
              let s = stores[message.chatID]
        else { return false }
        s.ingest(realtime: message)
        return true
    }

    /// Cached draft for a chat ("" when none).
    public func draft(for chatID: String) -> String {
        drafts[chatID] ?? ""
    }

    /// Continuous draft save (blank ids are a no-op).
    public func saveDraft(_ text: String, for chatID: String) {
        let id = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        drafts[id] = text
    }

    /// Drop a cached draft (unknown ids are a no-op).
    public func purgeDraft(for chatID: String) {
        drafts.removeValue(forKey: chatID)
    }

    /// Mirror one pop-out store's local sends into the main timeline
    /// when the main window shows the same chat (no cross-talk).
    private func wireMirror(_ s: ConversationStore) {
        s.onLocalSend = { [weak self, weak s] bubble in
            guard let self, let s, let id = s.chatID else { return }
            guard self.main?.chatID == id else { return }
            self.main?.ingest(bubble, keepOwnership: true)
        }
        // A pop-out's own POST settle mirrors into main the same way
        // (keyed by clientMessageID — never a second bubble).
        let prevSettled = s.onSendSettled
        s.onSendSettled = { [weak self, weak s] chat, settled in
            prevSettled?(chat, settled)
            Task { @MainActor [weak self, weak s] in
                self?.mirrorSettled(from: s, chat: chat, settled: settled)
            }
        }
        // A pop-out's discard mirrors into main the same way.
        let prevDiscarded = s.onSendDiscarded
        s.onSendDiscarded = { [weak self, weak s] cmid in
            prevDiscarded?(cmid)
            Task { @MainActor [weak self, weak s] in
                self?.mirrorDiscarded(from: s, cmid: cmid)
            }
        }
        // The failed path fires no tap: watch the published flag and
        // mirror it onto the peer row by clientMessageID.
        mirrorFailedIDs(of: s)
    }

    /// Watch one store's failed-flag set (the POST-failure path fires no
    /// tap, so ConversationStore stays untouched — this only reads the
    /// existing published flag).
    private func mirrorFailedIDs(of s: ConversationStore) {
        s.$failedIDs
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak s] ids in
                Task { @MainActor [weak self, weak s] in
                    self?.mirrorFailed(from: s, ids: ids)
                }
            }
            .store(in: &mirrorCancellables)
    }

    /// The peer store for a settled/failed row: main ↔ its popped copy,
    /// same chat only (never cross-talk).
    private func mirrorPeer(of source: ConversationStore?, chat: String) -> ConversationStore? {
        if let m = main, source === m {
            guard m.chatID == chat, poppedIDs.contains(chat) else { return nil }
            return stores[chat]
        }
        guard let id = source?.chatID, id == chat, main?.chatID == chat else { return nil }
        return main
    }

    /// Settle mirror: the peer window settles its copy of the bubble in
    /// place by clientMessageID — no echo required. No-ops when the
    /// peer never mirrored the bubble.
    private func mirrorSettled(from source: ConversationStore?, chat: String, settled: ChatMessage) {
        guard let cmid = settled.clientMessageID, !cmid.isEmpty else { return }
        guard let peer = mirrorPeer(of: source, chat: chat) else { return }
        _ = peer.reconcileEcho(settled)
    }

    /// Discard mirror: drop the peer's copy of a discarded bubble by
    /// clientMessageID. The peer removal only touches unsettled local
    /// rows and flagged failures (never a settled row).
    private func mirrorDiscarded(from source: ConversationStore?, cmid: String) {
        guard !cmid.isEmpty,
              let peer = mirrorPeer(of: source, chat: source?.chatID ?? "")
        else { return }
        peer.discardEcho(clientMessageID: cmid)
    }

    /// Failed-flag mirror: flag the peer's copy of each failed bubble
    /// by clientMessageID (a failure is never read as "gone").
    private func mirrorFailed(from source: ConversationStore?, ids: Set<String>) {
        guard let source, let peer = mirrorPeer(of: source, chat: source.chatID ?? "") else { return }
        for id in ids {
            guard let row = source.messages.first(where: { $0.id == id }),
                  let cmid = row.clientMessageID, !cmid.isEmpty,
                  let target = peer.messages.first(where: { $0.clientMessageID == cmid }),
                  !peer.failedIDs.contains(target.id)
            else { continue }
            peer.noteSendFailed(id: target.id)
        }
    }

    /// Mirror a main-window local send into the popped store for the
    /// same chat (popped only — unpopped chats never gain bubbles).
    private func mirrorFromMain(_ bubble: ChatMessage) {
        guard let id = main?.chatID,
              poppedIDs.contains(id),
              let s = stores[id]
        else { return }
        s.ingest(bubble, keepOwnership: true)
    }
}
