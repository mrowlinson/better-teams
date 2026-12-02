// AccountWindows.swift — gap-g2: side-by-side account windows.
//
// One window per account beside the main window. Each window owns a
// graph (chat list + open conversation + unread + pins/saves) bound
// to its account's profile:
//
//   list    — per-profile fetcher (CoreReads needs no flip)
//   conv    — stamped accountID + the App's flip-flop runner (history,
//             sends, reacts land on the window's account)
//   unread  — window-local counts, NullDockBadge (the dock stays the
//             main window's; close drains counts back into the g1
//             roll-up so a later switch still lands on unread N)
//   pins / saved — per-account persisted namespaces (same keys the
//             main window rebuilds on switch)
//
// Live updates (feed fan-out ×2): the App routes every event to the
// registry beside the main path — live trouter events (nil-stamped =
// active) and background poller arrivals (stamped inactive) alike.
// The graph bumps its list, accrues its own unread, and appends to
// its open conversation; the main selection never moves for window
// traffic. The App already ran the rules decision — the graph never
// re-decides (one ChatFilter claim per event, never double-claimed).
//
// Close loses no state (PopOutStore contract): `close` drops the
// visible flag only — the graph (selection, loaded bubbles, unread,
// pins/saves) stays cached, so re-open restores with no reload.
// `drop` evicts the graph (remove-account).
//
// Out of scope by design: leave/block from the window (the list view
// offers no entry — active-profile FFI), Shared/Notes tabs (window
// instances stay un-opened), typing/presence/call (main-window
// shares), demo mode (the switcher hides in demo, so no entry).
import Combine
import Foundation

/// Per-account window state: list + conversation + unread + pins/saves.
///
/// The graph owns an account-bound roster: side-window loads land in
/// it (through the window's runner, so an inactive account reads its
/// own profile), never in the main window's roster.
@MainActor
public final class AccountWindowGraph: ObservableObject {
    public let account: AccountRecord
    public let chats: ChatListViewModel
    public let conv = ConversationStore()
    public let unread: UnreadStore
    public let pins: PinnedMessageStore
    public let saved: SavedMessageStore
    public let roster: ChatRosterStore

    @Published public var openChatID: String?

    private var cancellables = Set<AnyCancellable>()

    /// `chats`/`pins`/`saved` default to live per-account instances
    /// (the default list carries an account-specific `UserPinStore`;
    /// pass `userPins` to inject one); tests inject stubs. `runner`
    /// defaults direct (active-profile graphs); the App injects its
    /// flip-flop for every window graph.
    public init(
        account: AccountRecord,
        chats: ChatListViewModel? = nil,
        runner: (any AccountCoreRunner)? = nil,
        pins: PinnedMessageStore? = nil,
        saved: SavedMessageStore? = nil,
        userPins: UserPinStore? = nil
    ) {
        self.account = account
        if let chats {
            self.chats = chats
        } else {
            let pinStore = userPins ?? UserPinStore(key: UserPinStore.key(for: account.id))
            self.chats = ChatListViewModel(
                fetcher: { try RustCore.chats(limit: $0, profile: account.id) },
                pageFetcher: { try RustCore.chats(limit: 50, profile: account.id, pageLink: $0) },
                pins: pinStore,
                blocked: BlockedStore(key: BlockedStore.key(for: account.id)),
                folders: FolderStore(accountID: account.id))
        }
        self.unread = UnreadStore(dock: NullDockBadge())
        self.pins = pins ?? PinnedMessageStore(
            key: PinnedMessages.key(for: account.id))
        self.saved = saved ?? SavedMessageStore(
            key: SavedMessages.key(for: account.id))
        let run = runner ?? DirectAccountCoreRunner()
        let accountID = account.id
        self.roster = ChatRosterStore(fetcher: { chatID in
            try run.run({ try RustCore.chatMembers(chatID: chatID) }, accountID: accountID)
        })
        conv.accountID = account.id
        conv.coreRunner = run
        conv.historyCache = .disk(for: account.id) // histload
        // Default: this graph's own roster. The App no longer repoints
        // this at the main roster (that clobbered the inspector).
        self.rosterLoader = { [weak self] id in
            Task { await self?.roster.load(chatID: id) }
        }
        // Sidebar selection sink (main-window wireChats shape): list
        // picks open here, never in the main window.
        self.chats.$selectedChatID
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] id in
                Task { @MainActor [weak self] in self?.openSelected(id) }
            }
            .store(in: &cancellables)
    }

    /// R24: side windows load the roster through the same store
    /// schedule as the main window (presence follows through the
    /// roster hook). AppState sets this at creation; nil in tests.
    public var rosterLoader: ((String) -> Void)?

    /// Open a chat in this window: selection, read-mark, history load
    /// (flip-flop when the account is inactive). Re-open of the open
    /// chat is a no-op.
    public func open(chatID id: String, chatName: String?) {
        guard id != openChatID else { return }
        // msg-s10c: same blocked-chat check as the main open path
        // (AppState.open): a blocked thread never opens here either.
        guard !chats.blocked.isBlocked(chatID: id) else { return }
        openChatID = id
        unread.markRead(chatID: id)
        conv.open(chatID: id, chatName: chatName)
        if !ChannelTabsStore.isChannelID(id) { rosterLoader?(id) }
    }

    /// Routed event for THIS account (the registry routes by account;
    /// the App already ran the rules decision): list bump + unread +
    /// open-conv bubble, same shape as the main path.
    public func ingest(
        _ message: RealtimeMessage, decision: ChatFilter.Decision
    ) {
        chats.ingest(realtime: message)
        unread.ingest(
            decision: decision, chatID: message.chatID,
            openChatID: openChatID, messageAt: ChatListFormat.parse(message.time))
        if message.isFor(chatID: openChatID) {
            conv.ingest(realtime: message)
        }
    }

    private func openSelected(_ id: String?) {
        guard let id, !id.isEmpty else {
            // Deselected: close the conversation so its unread no
            // longer stays suppressed for a chat no longer selected.
            openChatID = nil
            conv.close()
            return
        }
        guard id != openChatID else { return }
        open(chatID: id, chatName: chats.chat(id: id)?.name)
    }
}

/// Flip-flop runner: one blocking core op under an inactive account's
/// profile. Pauses the live feed first (no trouter poll may START
/// mid-flip — a wrong-profile poll would misattribute events), then
/// gated flip → op → flip-back → resume, all inside ONE gate claim
/// (review-acc1 A3: the restart runs in the gate's afterRestore slot,
/// before the claim releases, so a second window's flip cannot slip
/// in between; a shutdown halt or an unverified flip-back keeps the
/// feed stopped). Skips the pause entirely when the feed is already
/// stopped (signed out). `onResumed` closes the gap (refetch open
/// chat + list). Internal so lane tests can drive it with a fake feed.
struct AccountWindowRunner: AccountCoreRunner {
    let gate: AccountProfileGate
    let feed: RealtimeFeed
    let halted: SendableFlag
    let flip: @Sendable (String) throws -> ProfileResponse
    let onResumed: @Sendable () -> Void

    func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        // msg-b02 B04: the pause lives INSIDE the gate claim (via
        // onClaimed, before the first flip), so two overlapping window
        // ops cannot interleave stop/flip/start. The restart runs in
        // afterRestore after verified restoration — even when the op
        // failed — and never after halt/desync (the gate skips
        // afterRestore when restoration is unverified).
        var didPause = false
        do {
            return try gate.run(
                under: accountID, op,
                flip: flip,
                onClaimed: {
                    if feed.currentState != .stopped {
                        feed.stop()
                        didPause = true
                    }
                }) {
                    if didPause, !halted.isSet,
                       feed.currentState == .stopped
                    {
                        feed.start()
                        onResumed()
                    }
                }
        } catch let e as AccountGateError {
            // Fail closed (review-acc1 A3 shape): a refused op leaves
            // the feed stopped — a desynchronized or unseeded gate must
            // never keep polling an unconfirmed profile. Stopping here
            // (no flip ran, no restart follows) cannot race a flip.
            switch e {
            case .desynchronized, .unknownProfile:
                if feed.currentState != .stopped {
                    feed.stop()
                }
            case .explicitTargetUnsupported, .unexpectedProfile,
                 .nestedProfileConflict, .busy:
                break
            }
            throw e
        }
    }
}

/// Open account windows + cached graphs. One window per account (re-open
/// refocuses — the caller skips `openWindow` when `open` returns false).
@MainActor
public final class AccountWindowRegistry: ObservableObject {
    /// Accounts with a visible window.
    @Published public private(set) var openIDs: Set<String> = []
    /// Session graph cache (accountID → graph). Plain (never
    /// @Published): resolved during window-body eval, must not
    /// republish mid-render.
    public private(set) var graphs: [String: AccountWindowGraph] = [:]
    /// F4: closed-account order (front = oldest closed). Past
    /// `maxCachedGraphs` the stalest closed graph is evicted; open
    /// windows are never evicted, and graphs holding an undo-delete
    /// draft are exempt (unsent user content outranks the cap).
    private var closedOrder: [String] = []

    /// F4: most cached graphs (open + closed).
    public static let maxCachedGraphs = 10

    /// Reopen reconcile (msg-s2d M15): the App sets this. Runs when a
    /// CACHED graph reopens — ingest serves open windows only, so a
    /// closed window's list/conversation missed everything that
    /// arrived meanwhile. Not run on first open (the window's own load
    /// fills a fresh graph).
    public var onReopen: ((AccountWindowGraph) -> Void)?

    public init() {}

    /// Canonical account id: trimmed once here, so open/isOpen/
    /// graph/close/drop/ingest agree on the key.
    private static func canonical(_ id: String) -> String {
        id.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Open a window for an account: true when newly opened, false
    /// when already open (caller focuses) or the id is blank. The
    /// graph is created on first open and cached for the session.
    @discardableResult
    public func open(
        accountID: String, make: () -> AccountWindowGraph
    ) -> Bool {
        let id = Self.canonical(accountID)
        guard !id.isEmpty else { return false }
        let reopened = graphs[id] != nil
        if graphs[id] == nil { graphs[id] = make() }
        closedOrder.removeAll { $0 == id }
        guard !openIDs.contains(id) else { return false }
        openIDs.insert(id)
        evictIfNeeded()
        if reopened, let g = graphs[id] { onReopen?(g) }
        return true
    }

    /// True while the account has a visible window.
    public func isOpen(accountID: String) -> Bool {
        openIDs.contains(Self.canonical(accountID))
    }

    /// Cached graph for an account (nil until first opened).
    public func graph(for accountID: String) -> AccountWindowGraph? {
        graphs[Self.canonical(accountID)]
    }

    /// Window closed: the account leaves the visible set while its
    /// graph stays cached — re-open restores selection, bubbles,
    /// unread, and pins with no reload. (The App drains the graph's
    /// unread into the background roll-up first — see
    /// AppState.closeAccountWindow.)
    public func close(accountID: String) {
        let id = Self.canonical(accountID)
        openIDs.remove(id)
        guard graphs[id] != nil else { return }
        // F4: spill the graph's queued disk writes first (the closed
        // graph must be restorable from disk if it is later evicted).
        graphs[id]?.conv.historyCache?.flush()
        graphs[id]?.chats.snapshots?.flush()
        closedOrder.removeAll { $0 == id }
        closedOrder.append(id)
        evictIfNeeded()
    }

    /// remove-account: the UI installs a window closer here (msg-b07
    /// B13). Invoked synchronously before the graph evicts so the live
    /// side window goes away first — a dropped graph stays alive in a
    /// live `AccountWindowView` (strong `@ObservedObject`) and would
    /// otherwise keep serving the removed account.
    public var onWillDropAccount: ((String) -> Void)?

    /// Remove-account: evict the cached graph (visible + cached gone;
    /// a live window renders the removed placeholder).
    public func drop(accountID: String) {
        let id = Self.canonical(accountID)
        onWillDropAccount?(id)
        openIDs.remove(id)
        graphs.removeValue(forKey: id)
        closedOrder.removeAll { $0 == id }
    }

    /// F4: evict stalest closed graphs past the cap. Open windows and
    /// draft-holding graphs are exempt; when everything cached is
    /// exempt the cap stays soft.
    private func evictIfNeeded() {
        while graphs.count > Self.maxCachedGraphs {
            guard let victim = closedOrder.first(where: {
                !openIDs.contains($0) && graphs[$0]?.conv.deletedDraft == nil
            }) else { break }
            graphs.removeValue(forKey: victim)
            closedOrder.removeAll { $0 == victim }
        }
    }

    /// F4: cached graph count (tests).
    func graphCount() -> Int { graphs.count }

    /// Feed fan-out: route to the owning account's window graph.
    /// `activeID` resolves nil-stamped (live) events. True when a
    /// visible window consumed the event.
    @discardableResult
    public func ingest(
        _ message: RealtimeMessage, decision: ChatFilter.Decision,
        activeID: String?
    ) -> Bool {
        let target = Self.canonical(message.accountID ?? activeID ?? "")
        guard !target.isEmpty, openIDs.contains(target),
              let g = graphs[target]
        else { return false }
        g.ingest(message, decision: decision)
        return true
    }
}
