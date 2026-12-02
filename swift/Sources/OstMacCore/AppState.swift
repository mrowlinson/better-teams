// AppState.swift — app composition root: owns every store, wires the
// realtime feed / notifications / accounts / background sweep / search
// index. ui-purge: all view glue + screenshot hooks removed; the new UI
// (docs/design/UI-SPEC.md) binds to the stores exposed here.
import AppKit
import Combine
import Foundation
import UserNotifications
import WebKit

public extension Notification.Name {
    /// Posted by `AppState.resetStoresForAccount` after the per-account
    /// stores are rebuilt at a verified transition (switch, add, removal
    /// fallthrough, cold-launch restore). The shell rebinds its
    /// account-bound window composition (accountKey, rail, FrameHost,
    /// nav, subscriptions) on receipt. `userInfo["accountID"]` names the
    /// rebuilt account.
    static let accountStoresDidReset = Notification.Name("OstMac.accountStoresDidReset")
}

/// f1-composer: one off-screen quick send (the open-target path goes
/// through ConversationStore instead, so its bubble/errors surface
/// there). Demo records locally; live failures land here (no toast —
/// the target timeline isn't open to own one).
public struct QuickSendRecord: Equatable {
    public let targetID: String
    public let targetName: String
    public let text: String
    public let failed: Bool
    public let error: String?
}

/// Monotonic sweep gate (misc3 P2-5): at most one sweep per interval
/// across the tick + event paths — a message burst shares the tick's
/// sweep instead of re-running it per message (Focus file probe,
/// presence ticks, snooze sweep, scheduled scan, call FFI).
struct SweepGate {
    var last: Date = .distantPast
    /// True when a sweep is due (stamps the pass).
    mutating func take(now: Date, every interval: TimeInterval) -> Bool {
        guard now.timeIntervalSince(last) >= interval else { return false }
        last = now
        return true
    }
}

@MainActor
public final class AppState: ObservableObject {
    public let isDemo: Bool
    /// Blocked users (om-leave-block): shared by the chat list (row
    /// filter), Settings (Unblock), Diagnostics (count), and the live
    /// feed gate below. Demo runs memory-only (never the real defaults).
    /// Rebuilt per account on switch (d1-accounts).
    @Published public var blocked: BlockedStore
    /// Rebuilt per account on switch (d1-accounts; pins/folders/blocked
    /// are per-account namespaces).
    @Published public var chats: ChatListViewModel
    public let teams: TeamsViewModel
    /// TEAMSYNC: keeps the team/channel tree current (realtime thread
    /// updates, app activation, short interval with backoff).
    public private(set) lazy var teamsSync = TeamsSync(model: teams)
    public let reminders: RemindersViewModel
    public let planner: PlannerViewModel
    /// APPROVALS lane: Teams Approvals (Power Automate-backed) requests.
    /// Demo seeds fixtures offline; live fails closed with the consent
    /// message until the tenant consents ApprovalSolution.ReadWrite.
    public let approvals: ApprovalStore
    /// COPILOT-BUILD: the one live Copilot conversation. Demo seeds
    /// offline fixtures; live runs ChatHub turns through the core.
    public let copilot: CopilotStore
    public let recordings: RecordingsViewModel
    public let transcripts: TranscriptsViewModel
    /// RECAP2: one recap per meeting for the unified viewer (chat Recap
    /// tab, Recaps app, Calendar Recap button). Demo reads the offline
    /// demo recap; live reads the meeting chat and the organizer's files.
    public private(set) lazy var meetingRecaps: MeetingRecapStore = isDemo
        ? MeetingRecapStore(transport: MeetingRecapDemoTransport(), download: { _, _, dest in
            // D13: demo fabrications land in an owned temp dir built from
            // the sanitized leaf only — never the caller's path, never a
            // string-prefix containment check.
            let out = SaveDestinations.demoDestination(label: "BetterTeamsDemo", for: dest)
            try TranscriptsDemo.sampleVTT.write(toFile: out, atomically: true, encoding: .utf8)
            return out
        })
        : MeetingRecapStore(transport: CoreMeetingRecapTransport(), download: { drive, item, dest in
            try RustCore.sharedDownload(driveID: drive, itemID: item, dest: dest).path
        })
    /// Unified Files surface (top10-files): chats + channels + drive
    /// recents in one list. Demo seeds canned rows; live loads from
    /// the chats/teams lists in openContentIfAllowed.
    public let unifiedFiles: UnifiedFilesStore
    public let meetings: MeetingsViewModel
    /// Calendar week grid backing the Meetings window (B1 merge).
    public let calWeek: CalendarWeekStore
    /// Shifts week grid backing the sidebar Shifts tab (B1 merge).
    public let shifts: ShiftsStore
    /// Contacts directory + speed dial (om-f2-contacts): the sidebar
    /// Contacts section searches through this store. Demo runs the
    /// offline people index; live hits Graph via core.
    public let contacts: ContactsStore
    public let conv = ConversationStore()
    /// Pop-out registry (e1-popout): visible chat ids + per-chat stores +
    /// draft cache, bound to the main store for send mirroring.
    /// Channels pop through this same registry (channel ids are
    /// conversation ids — gap-g8 entry only, no new store).
    public let popouts = PopOutStore()
    /// gap-g8: per-meeting pop-outs (visible keys + cached chat/roster
    /// stores + names + drafts).
    public let meetingPopouts: MeetingPopOutStore
    /// gap-g8: file-preview pop-outs (visible keys + snapshot cache).
    public let filePopouts = FilePopOutStore()
    /// Message search (om-ja-search): the jump palette's Messages scope
    /// searches through this store. Demo runs substring-over-fixtures
    /// (offline); live hits Graph via core.
    public let messageSearch: MessageSearchStore
    /// Offline message index (gap-g6g7): attached to `messageSearch`
    /// for offline-first merge. Fed by history fetches (`conv`
    /// onHistory) + realtime ingest; persists per-account OMIX.
    public let localSearch = LocalSearchStore()
    /// Settings ▸ Advanced ▸ Rebuild Index pass (progress + cancel).
    public let searchIndexRebuild = SearchIndexRebuild()
    /// Sticky palette search memory (gap-g6g7): scope chip + last
    /// query + 5 recents. Per-account keys (default keeps the legacy
    /// keys); recreated on switch like the other per-account stores.
    /// Demo: memory-only (never reads or writes the real recents).
    @Published public var searchRecents: SearchRecentsStore
    /// Indexed doc count (Diagnostics; updated on every index write).
    @Published public var searchIndexDocs = 0
    /// Last index load/save failure (Diagnostics; nil when clear).
    @Published public var searchIndexError: String?
    /// Account whose file backs `localSearch` right now.
    private var searchIndexAccountID = AccountProfile.defaultID
    /// Removed accounts whose switch-time index flush must be skipped
    /// (remove-account deletes the file; the later reset would
    /// re-save the in-memory copy over the deletion). Entries clear
    /// when the account is re-added.
    private var removedAccountIDs = Set<String>()
    /// Debounced OMIX save (2s quiet window after each index write).
    private var searchIndexSaveTask: Task<Void, Never>?
    /// In-flight index load (launch/switch): history batches await it
    /// so a swap-in never wipes just-indexed docs.
    private var searchIndexLoadTask: Task<Void, Never>?
    /// File + people search (om-jb-filesearch): the jump palette's
    /// Files/People sections search through this store. Demo runs
    /// substring-over-fixtures (offline); live hits Graph via core.
    public let filePeople: FilePeopleSearchStore
    /// A11: the Shared bundle — demo gets the offline bundle (every
    /// network fetcher fails closed), live the real one.
    public let shared: SharedFilesStore
    /// Uploads + downloads (Files ▸ Downloads, Transfers popover; p3c).
    public let transfers: TransferStore
    public let feed = RealtimeFeed()
    /// gap-g1 2nd feed: REST sweep over inactive accounts (the live
    /// trouter serves the active profile only). Started with the feed in
    /// live mode; the App timer drives it (30s, ungated — it must fire
    /// while minimized, unlike the 2s visible-only tick).
    public let bgPoller = BackgroundAccountPoller()
    /// gap-g1 unified roll-up: background .notify counts per inactive
    /// account, drained into the live UnreadStore on switch.
    private var bgRollup = BackgroundUnreadRollup()
    public let typing = TypingStore()
    public let notifs: MessageNotifications
    /// e2-attention: system Focus sync (quiet source) + presence
    /// schedules (timetable-driven own status). The schedule adopts
    /// set-echoes into `presence` (weak) and pauses on manual picker
    /// sets via `presence.manualSetHook`. Init-assigned.
    public let quietHours: QuietHoursStore
    public let focusSync: FocusSyncStore
    public let presenceSchedule: PresenceScheduleStore
    /// top10-presence: status lock + activity truth + change log +
    /// devices. Init-assigned next to the schedule.
    public let presenceTruth: PresenceTruthStore
    /// d2-send: per-chat snooze expiries + the scheduled-send queue.
    public let snooze: SnoozeStore
    public let scheduled: ScheduledSendStore
    /// e2-canned: user-authored message templates (composer + Settings).
    public let canned: CannedResponsesStore
    // om-mention-alerts: the Mentions row count owns the Dock tile, so
    // unread counts stay sidebar-only here (per-chat badges + Diagnostics).
    public let unread = UnreadStore(dock: NullDockBadge())
    // The UI's DockBadge owns the tile (rail numbers, §9.3), so the core
    // MentionStore gets the no-op backend too (message.md §10) — two live
    // writers fought over the tile, including in evidence.
    public let mentions = MentionStore(dock: NullDockBadge())
    /// e1-activity: notification history + mentions-center data.
    public let activity: ActivityStore
    /// Open chat's roster + owner roles (core-a). Demo serves in-memory
    /// members. The selection funnel loads it per chat (R24: never
    /// from a view `.task`).
    public let chatRoster: ChatRosterStore
    /// Open chat's pinned tabs (cached per chat, read-only). Loaded
    /// from the same selection funnel as the roster (R24).
    public let chatTabs = ChatTabsStore()
    public let receipts = ReceiptStore()
    /// CHATSYNC: the owner's Teams read state (view → read position,
    /// Mark as read/unread, Delete chat).
    public let readSync = ReadSync()
    /// Rebuilt per account on switch (d1-accounts).
    @Published public var pinnedMessages: PinnedMessageStore
    /// Cross-chat saved collection (e2-saved). Rebuilt per account on
    /// switch (d1-accounts) like pins.
    @Published public var savedMessages: SavedMessageStore
    public let auth = AuthViewModel()
    public let presence = PresenceStore()
    /// Contact hover/full cards (Graph profile, org, presence) and the
    /// name→person directory behind them. Demo = canned people.
    public let contactCards: ContactStore
    /// Real profile photos for avatars (disk-cached; demo = generated).
    public let photos: ProfilePhotoStore
    /// Ghost mode (f1-ghost): suppresses own read-receipt PUTs and
    /// presence writes while on (injected into receipts/presence/
    /// presenceSchedule below; toggles persist, counters clear out).
    public let ghost: GhostStore
    /// C6 standalone privacy toggles (SET-10 remainder): receipt
    /// sending + presence broadcast without ghost master (injected
    /// into receipts/presence below; both default on).
    public let privacy: PrivacyStore
    /// teams-frame FULL lifecycle (registry + pool + keep-alive + kill).
    public let teamsFrame: TeamsFrameStore
    /// Message density (f2-density): Comfortable/Compact preference.
    public let density: DensityStore
    public let call: CallStore
    /// Teams Phone surfaces (phoneui lane): dial pad, voicemail,
    /// forwarding, delegates. Demo = interactive fakes; live =
    /// disabled-with-reason until PSTN-TRIAL proves a licence.
    public let phone: PhoneStore
    /// Rebuilt per account on switch (d1-accounts).
    @Published public var history: CallHistoryStore
    public let meeting = MeetingRosterStore()
    /// Rebuilt per account on switch (d1-accounts).
    @Published public var meetingChat: MeetingChatStore
    /// Multi-account list + per-account VMs (d1-accounts). The `auth`
    /// VM above is the live gate object, repointed at the active
    /// profile on every switch (stable identity for all observers).
    /// Init-assigned (gap-g2): its profile flips serialize through
    /// `profileGate` below.
    public let accounts: AccountStore
    /// gap-g2: serializes every core-profile flip (switches, restore)
    /// against account-window flip-flop ops; records the active
    /// profile so flip-backs land on the CURRENT active.
    public let profileGate = AccountProfileGate()
    /// gap-g2: side-by-side account windows (visible set + cached
    /// per-account graphs).
    public let accountWindows = AccountWindowRegistry()
    /// gap-g2: last flip-flop gap-close (coalesces resyncs across
    /// rapid window ops — trailing gaps still close, ≤2s stale).
    private var lastWindowResync = Date.distantPast
    /// A gap-close arrived inside the throttle (review-acc1 A3): one
    /// trailing resync is scheduled instead of dropped.
    private var pendingWindowResync = false
    /// Feed-halt latch (review-acc1 A3): set on shutdown so a window
    /// op finishing afterwards never restarts the feed. Worker-safe.
    private let feedHalted = SendableFlag()
    /// True between an account switch/add and its quiet reload landing
    /// (keeps the gate open across the `.unknown` repoint beat).
    @Published public var switchingAccount = false
    /// d1-accounts (A4/A6): lightweight session token — the account
    /// every personal cache is currently scoped to, plus a generation
    /// bumped on every switch/launch scoping. Async work captures
    /// (account, generation) and verifies before ALL publication or
    /// persistence; personal-cache readers are rebuilt from the token
    /// before they run. Deliberately device-wide preferences
    /// (quietHours, focusSync, privacy, teamsFrame, density, snooze,
    /// rules, loginItems) stay outside it.
    private var accountSessionID: String = AccountProfile.defaultID
    private var accountGeneration: UInt64 = 0
    /// Scope token for history-index writes (A6): the account whose
    /// offline index `localSearch` currently holds, with the session
    /// generation. `conv.onHistory`/`onDelete` hops capture it at fire
    /// time and drop the batch when a switch landed mid-hop.
    private func historyScope() -> (String, UInt64) {
        (searchIndexAccountID, accountGeneration)
    }
    /// Screen-share owner, created on first A/V use (top10-menubar:
    /// no media objects at launch — the ScreenShareModel init notes
    /// into ColdStart, so the launch log proves zero).
    public lazy var screenShare = ScreenShareModel()
    /// Opt-in login item (top10-menubar: default off; Settings toggle).
    public let loginItems = LoginItemStore()
    public let notes = NotesStore()
    public let catchUp: CatchUpStore
    /// Cross-conversation catch-up behind the Catch Up window (AICATCH):
    /// mentions flagged on arrival, summaries per `catchUp.mode`.
    public let catchUpDigest: CatchUpDigestStore
    /// Catch Up "Not important" dismissals (CATCHTABS), local only.
    public let catchUpFeedback: CatchUpFeedbackStore
    /// Names of Teams tags that include the user (read-only, cached).
    /// Per-account: `catchUpTagsLoadedUserID/At` records WHO the names
    /// belong to and WHEN, so the flag expires with the cache TTL and
    /// a switch can never serve the old account's set as the new's.
    private var catchUpTagNames: Set<String> = []
    private var catchUpTagsLoading = false
    private var catchUpTagsLoadedUserID: String?
    private var catchUpTagsLoadedAt: Date?
    /// Demo only: the canned Catch Up transport (evidence holds it to
    /// show the streaming / updating states). Nil in live builds.
    public let demoCatchUpTransport: CatchUpDemoTransport?
    /// On-device action-items extraction (f1-actions).
    public let actionItems: ActionItemsStore
    @Published public var openChatID: String?
    @Published public var signedIn: Bool?
    /// msg-s2a: the user explicitly signed out (vs expired/offline,
    /// where the session may come back). Set only on the user-initiated
    /// `.signingOut` edge — never on a status read that merely finds no
    /// tokens — and cleared on sign-in. Persists so a relaunch after
    /// explicit sign-out opens the sign-in window instead of a shell of
    /// stale rows.
    @Published public private(set) var explicitSignOut = false
    nonisolated static let explicitSignOutKey = "om.auth.explicitSignOut"
    /// msg-s2a: mutations (writes, sends, call control) are authorized
    /// only with a live signed-in session on a running machine. Unknown
    /// (nil, restoring/launch/demo fixtures) stays allowed — only a
    /// KNOWN signed-out state denies — and side-window graphs (nil app)
    /// stay denied. Fail closed.
    public var mutationsAllowed: Bool { signedIn != false && !shutDown }
    @Published public var coreVersion = "?"
    @Published public var initCode: Int32 = -99
    @Published public var feedState: RealtimeFeed.State = .stopped
    @Published public var feedEvents = 0
    @Published public var feedResyncs = 0
    /// Live events dropped while the profile gate desynchronizes
    /// (review-acc1 A2: refuse feed reads until restoration is
    /// confirmed — the next restore's quiet reload covers the gap).
    @Published public var feedDesyncDropped = 0
    @Published public var feedPolls = 0
    @Published public var feedTyping = 0
    @Published public var feedRoster = 0
    @Published public var feedError: String?
    // om-mention-alerts: breakthrough/suppression counters (Diagnostics only).
    @Published public var mentionBreakthroughs = 0
    @Published public var mentionDNDSuppressions = 0
    @Published public var mentionQuietSuppressions = 0
    /// Rules notify/skip decisions this session + last reason
    /// (om-notif-live; Diagnostics window only).
    @Published public var notifPosted = 0
    @Published public var notifSkipped = 0
    @Published public var notifLastReason = ""
    /// gap-g1 background arrivals handled this session (inactive
    /// accounts; their banners count in notifPosted above).
    @Published public var bgEvents = 0
    /// Last off-screen quick send (demo record + live failure surface).
    @Published public var lastQuickSend: QuickSendRecord?
    /// Last selected chat id (launch restore; om-demo-select).
    private var persistedSelection: String? {
        get { storageDefaults.string(forKey: "selectedChatID") }
        set { storageDefaults.set(newValue, forKey: "selectedChatID") }
    }
    /// Backing defaults for every AppState-built store (core-b demo-leak
    /// sweep): `.standard` live; one in-memory `MemoryDefaults` in
    /// `--demo`, so demo never reads or writes a real key.
    public let storageDefaults: UserDefaults
    /// Scratch file for a demo-only file-backed store (process temp dir,
    /// per pid; never the real ~/.config file).
    nonisolated static func demoTempPath(_ name: String) -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("BetterTeams-demo-\(ProcessInfo.processInfo.processIdentifier)-\(name)").path
    }

    private let preselectID: String?
    private let preselectName: String?
    private let autoSay: String?
    private var cancellables = Set<AnyCancellable>()
    /// Chat-list wiring (rebuilt with `chats` on account switch).
    private var chatsCancellables = Set<AnyCancellable>()
    private var stateTimer: Timer?
    /// gap-g1 sweep timer (30s, ungated — background accounts must
    /// banner while minimized, when the 2s tick stands down).
    private var bgTimer: Timer?
    /// §106: open-chat fallback poll (1s check, adaptive cadence) and
    /// the focus observer that polls at once on activation.
    private let openChatPoller = OpenChatPoller()
    private var openChatPollTimer: Timer?
    private var openChatFocusObserver: NSObjectProtocol?
    /// A10: signed-in generation. Bumped on sign-out, shutdown and
    /// account switch; delayed launch work (teams sync start, feed
    /// wiring) only lands when it still matches, so a stale Task can
    /// never start the feed after sign-out.
    private var sessionGeneration: UInt64 = 0
    /// A10: teardown runs once (shutdown is idempotent; sign-out
    /// shares the stop helper without tripping this flag).
    private var shutDown = false
    /// A10: notification authorization is requested once per launch
    /// and never delays realtime startup.
    private var notifAuthRequested = false
    /// A10: observer tokens by owning center, so teardown can remove
    /// exactly what init registered (a discarded `_ =` token leaks).
    private var centerTokens: [NSObjectProtocol] = []
    private var workspaceTokens: [NSObjectProtocol] = []
    private var distributedTokens: [NSObjectProtocol] = []
    private var started = false
    private var contentOpened = false
    /// msg-s2a: while startup runs its ordered restore → auth → graph →
    /// content transaction, the independent $state sink must not open
    /// content early (a refreshStatus emission mid-bootstrap would paint
    /// before resetStoresForAccount rebuilds the stores). Cleared when
    /// startup returns; later emissions use the coalesced refresh path.
    private var suppressSinkOpen = false
    /// msg-s2a: trailing-edge coalescing for post-open `.signedIn`
    /// emissions (each new emission supersedes the pending refresh).
    /// Owned here so stopLaunchMachinery cancels it with the rest.
    private var signedInRefreshTask: Task<Void, Never>?
    /// LAUNCHPERF: paint-phase snapshots restore exactly once per launch.
    private var paintRestored = false
    // om-rules: notify/skip rules over the live feed (RulesStore loads
    // rules.json once; Settings mute edits apply live, no relaunch).
    // meetingDedup collapses meeting bursts; ownerMRI is learned async
    // (name backup covers the gap).
    private var meetingDedup = MeetingStartDedup()
    public let rules: RulesStore
    /// localnotif: last muted-chat set reconciled into the unread
    /// store (mute flips reclassify pre-existing unread at once).
    private var lastMutedIDs: Set<String> = []
    private var ownerMRI: String?

    public init(args: [String]) {
        // core-b demo-leak sweep: demo stores get in-memory defaults,
        // temp-dir files, a memory-only media cache and no keychain.
        let demoGate = DemoGate.launch(args: args)
        let demo = demoGate != nil
        // DEMOLEAK: earlier demo runs persisted fixtures into the real
        // defaults; a live launch migrates them (versioned, backed up,
        // known keys + identity fields only) before any store loads.
        if !demo { DemoFixture.migrateLiveFixtures(.standard) }
        let store: UserDefaults = demo ? MemoryDefaults() : .standard
        storageDefaults = store
        // msg-s2a: an explicit sign-out in a previous run still holds —
        // the shell opens the sign-in window, not stale rows.
        _explicitSignOut = Published(initialValue: store.bool(forKey: Self.explicitSignOutKey))
        // gap-g2: every AccountStore profile flip serializes through
        // the gate (window flip-flop ops queue behind the same lock);
        // the gate seeds from the restored store (the one truth).
        // d1-accounts (A4): restored BEFORE any personal cache reads,
        // so launch construction uses the active account's namespaces
        // (cold-launch-into-B paints B, never legacy/default data).
        accounts = AccountStore(defaults: store, profileSet: { [profileGate] id in
            try profileGate.setActive(id) { try RustCore.profileSet($0) }
        })
        profileGate.seed(accounts.activeID ?? AccountProfile.defaultID)
        // msg-s2d M15: a reopened cached graph missed every event that
        // arrived while its window was closed (ingest serves open
        // windows only) — re-read the list quietly and re-poll the open
        // conversation instead of showing stale rows.
        accountWindows.onReopen = { graph in
            Task { @MainActor in await graph.chats.loadQuietly() }
            graph.conv.refresh(quiet: true)
        }
        // The verified-restore account for every per-account namespace
        // below. Default keeps each legacy key (migration-safe).
        let initialAccount = accounts.activeID ?? AccountProfile.defaultID
        transfers = TransferStore(defaults: store)
        if demo { RichMediaCache.memoryOnly = true }
        // Demo never posts through the system center (feed is off in
        // demo; the fake keeps the banner path in memory).
        notifs = MessageNotifications(backend: demo ? FakeNotificationCenter() : nil, defaults: store)
        snooze = SnoozeStore(defaults: store)
        scheduled = demo
            ? ScheduledSendStore(path: Self.demoTempPath("scheduled.json"))
            : ScheduledSendStore()
        canned = CannedResponsesStore(defaults: store)
        activity = demoGate.map { ActivityStore.demo($0) }
            ?? ActivityStore(defaults: store, key: ActivityStore.key(for: initialAccount))
        ghost = GhostStore(defaults: store)
        // C6 privacy (SET-10): standalone toggles, same suite store.
        privacy = PrivacyStore(defaults: store)
        teamsFrame = TeamsFrameStore(defaults: store)
        density = DensityStore(defaults: store)
        history = CallHistoryStore(defaults: store, key: CallHistoryStore.key(for: initialAccount))
        rules = demo ? RulesStore(path: Self.demoTempPath("rules.json")) : RulesStore()
        // CHATSYNC3 R1: last-read meeting-chat settings survive a relaunch
        // (next to rules.json), so launch never flips meeting-chat mutes.
        if !demo { MeetingChatSettingsCache.shared.persist(to: MeetingChatSettingsCache.defaultPath) }
        meetingChat = demo
            ? MeetingChatStore.memoryOnly()
            : MeetingChatStore(
                load: { MeetingChatStore.fileLoad(threadID: $0, for: initialAccount) },
                save: { MeetingChatStore.fileSave(threadID: $0, messages: $1, for: initialAccount) },
                delete: { MeetingChatStore.fileDelete(threadID: $0, for: initialAccount) })
        meetingPopouts = demo
            ? MeetingPopOutStore(makeChat: { MeetingChatStore.memoryOnly() })
            : MeetingPopOutStore(
                makeChat: {
                    MeetingChatStore(
                        load: { MeetingChatStore.fileLoad(threadID: $0, for: initialAccount) },
                        save: { MeetingChatStore.fileSave(threadID: $0, messages: $1, for: initialAccount) },
                        delete: { MeetingChatStore.fileDelete(threadID: $0, for: initialAccount) })
                })
        // A11: the Shared files bundle is chosen with the mode —
        // demo instances carry only failing-closed offline fetchers.
        // (`demo` is the init local; `isDemo` is not set yet here, and
        // this must land before the first `shared` use below.)
        shared = demo ? SharedFilesStore.demo() : SharedFilesStore()
        // review-acc1 A1: the main conversation is bound to the gate
        // under its initiation-time account (stamped here, re-stamped
        // on every switch) — a side window's flip-flop can no longer
        // move a main-window op onto another profile. (Accounts + gate
        // seed moved earlier by A4; the restored store is the truth.)
        conv.coreRunner = GateAccountRunner(gate: profileGate) {
            try RustCore.profileSet($0)
        }
        // msg-p04 P2-B07: Shared-tab uploads and attachment lookups run
        // inside the gate under their initiation-time account, like
        // conversation sends — a switch mid-upload cannot move the bytes
        // onto the incoming profile (fail closed when desynchronized).
        shared.coreRunner = GateAccountRunner(gate: profileGate) {
            try RustCore.profileSet($0)
        }
        conv.accountID = accounts.activeID ?? AccountProfile.defaultID
        if !demo {
            // D2: bind the scheduled outbox + Shared tab to the
            // restored account (switches rebind in resetStoresForAccount).
            // (Accounts seeding moved earlier by A4; not repeated here.)
            // `shared.accountID` is bound after full init below (S11):
            // touching it here trips "used before initialized".
            scheduled.rebind(accountID: accounts.activeID)
        }
        // e2-attention: attention stores. `let`s without defaults must
        // land before any self use.
        quietHours = QuietHoursStore(defaults: store)
        // Demo never reads the system Focus assertions file.
        focusSync = demo
            ? FocusSyncStore(defaults: store, reader: { false })
            : FocusSyncStore()
        // Schedule adopts set-echoes into presence (weak).
        presenceSchedule = PresenceScheduleStore(defaults: store, presence: presence)
        presenceTruth = PresenceTruthStore(defaults: store, presence: presence)
        // Ghost (f1-ghost): one store gates all three outbound paths
        // (receipt sends, manual presence sets, scheduled sets).
        receipts.privacy = privacy
        presence.privacy = privacy
        // S3: every automatic sender enforces the standalone toggles
        // at its last write (view-driven receipts + retries, scheduled
        // and truth-driven presence sets).
        readSync.privacy = privacy
        presenceSchedule.privacy = privacy
        presenceTruth.privacy = privacy
        receipts.ghost = ghost
        readSync.ghost = ghost
        presence.ghost = ghost
        presenceSchedule.ghost = ghost
        // top10-presence: truth auto-sets hold under ghost; the schedule
        // holds while a lock owns the status and reports its fires to
        // the truth log; idle logic yields to active schedule windows.
        presenceTruth.ghost = ghost
        presenceSchedule.externalHold = { [weak truth = presenceTruth] in
            truth?.isLocked() ?? false
        }
        presenceSchedule.onApplied = { [weak truth = presenceTruth] status in
            truth?.noteScheduledSet(status)
        }
        presenceTruth.scheduleActive = { [weak schedule = presenceSchedule] in
            schedule?.activeEntry() != nil
        }
        isDemo = demo
        // Demo never reads or writes the real saves or recents.
        savedMessages = isDemo
            ? SavedMessageStore(defaults: nil)
            : SavedMessageStore(key: SavedMessages.key(for: initialAccount))
        searchRecents = isDemo
            ? SearchRecentsStore(defaults: nil, accountID: initialAccount)
            : SearchRecentsStore(defaults: storageDefaults, accountID: initialAccount)
        call = CallStore(demo: isDemo)
        chatRoster = ChatRosterStore(demo: isDemo)
        phone = PhoneStore(demo: isDemo)
        actionItems = ActionItemsStore()
        // §84: real mode reads Teams' own pins; demo keeps its seeds.
        pinnedMessages = PinnedMessageStore(
            defaults: store, key: PinnedMessages.key(for: initialAccount),
            server: isDemo ? nil : LivePinnedServer())
        if isDemo {
            // Demo builds: memory key store always, never the real
            // keychain (re-signed demo builds must not prompt); memory
            // config (never the real provider/legacy key, which the load
            // path deletes); canned transports (no network, no CLI).
            let canned = CatchUpDemoTransport()
            demoCatchUpTransport = canned
            let cu = CatchUpStore(
                transport: canned, cliTransport: canned, onDeviceTransport: canned,
                defaults: store, keyStore: CatchUpMemoryKeyStore())
            catchUp = cu
            let fb = CatchUpFeedbackStore(defaults: store, key: CatchUpFeedbackStore.key(for: initialAccount))
            catchUpFeedback = fb
            catchUpDigest = CatchUpDigestStore(transport: canned, mode: { [weak cu] in cu?.mode ?? .off },
                                               defaults: store, feedback: fb)
        } else {
            demoCatchUpTransport = nil
            let cu = CatchUpStore()
            catchUp = cu
            let fb = CatchUpFeedbackStore(defaults: store, key: CatchUpFeedbackStore.key(for: initialAccount))
            catchUpFeedback = fb
            catchUpDigest = CatchUpDigestStore(transport: OnDeviceCatchUpTransport(), mode: { [weak cu] in cu?.mode ?? .off },
                                               defaults: store, feedback: fb)
        }
        if let i = args.firstIndex(of: "--chat"), i + 1 < args.count {
            preselectID = args[i + 1]
        } else {
            preselectID = nil
        }
        if let i = args.firstIndex(of: "--name"), i + 1 < args.count {
            preselectName = args[i + 1]
        } else {
            preselectName = nil
        }
        if let i = args.firstIndex(of: "--say"), i + 1 < args.count {
            autoSay = args[i + 1]
        } else {
            autoSay = nil
        }
        let initialBlocked = isDemo
            ? BlockedStore(defaults: nil)
            : BlockedStore(key: BlockedStore.key(for: initialAccount))
        blocked = initialBlocked
        messageSearch = isDemo
            ? MessageSearchStore(searcher: { query, _, _ in
                DemoData.messageSearchResponse(for: query)
            })
            : MessageSearchStore()
        // gap-g6g7: offline-first merge + index writer hooks. Demo
        // attaches too (demo threads index via showDemo; fixtures
        // merge above local extras the same way).
        messageSearch.local = localSearch
        searchIndexAccountID = accounts.activeID ?? AccountProfile.defaultID
        // Demo builds its index in memory from demo threads only: it
        // never reads (or, below, writes) the account's on-disk index.
        // The async load starts in wireSearchIndex (self is capturable
        // there); history indexed while it is in flight awaits it.
        // (conv.onHistory/onDelete wire in wireSearchIndex below —
        // closures capture self, which isn't ready this early.)
        filePeople = isDemo
            ? FilePeopleSearchStore(
                fileSearcher: { query, _ in DemoData.fileSearchResponse(for: query) },
                peopleSearcher: { query, _ in DemoData.peopleSearchResponse(for: query) })
            : FilePeopleSearchStore()
        contacts = isDemo
            ? ContactsStore(peopleSearcher: { query, _ in
                DemoData.peopleSearchResponse(for: query)
            }, defaults: store)
            : ContactsStore(pinKey: ContactsStore.pinKey(for: initialAccount))
        contacts.presence = presence
        if isDemo {
            contactCards = ContactStore.demo()
            photos = ProfilePhotoStore.demo(directory: contactCards.directory)
            contactCards.seedDemo()
        } else {
            let directory = ContactDirectory(searcher: ContactDirectory.liveSearcher())
            contactCards = ContactStore(directory: directory)
            photos = ProfilePhotoStore.live(directory: directory)
        }
        contactCards.presence = presence
        if isDemo {
            // Speed Dial rows in demo (in-memory defaults, never persisted).
            for person in DemoData.speedDial { contacts.pin(person) }
        }
        let folderStore = FolderStore(defaults: store)
        var seedHistoryDemo = false
        if isDemo {
            let seed = DemoData.chatsResponse()
            chats = ChatListViewModel(
                fetcher: { _ in seed },
                pins: UserPinStore(defaults: store),
                leaver: { LeaveResponse(ok: true, chat_id: $0) },
                blocked: initialBlocked,
                folders: folderStore)
            // P2c: demo joins/creates stay in memory (never core).
            let teamsLedger = DemoTeams.Ledger()
            teams = TeamsViewModel(
                fetcher: { DemoTeams.response(ledger: teamsLedger) },
                creator: { teamID, name, _ in
                    let channel = TeamChannel(channelId: "demo-channel-\(name)", name: name)
                    teamsLedger.addChannel(channel, teamID: teamID)
                    return ChannelCreateResponse(ok: true, channel: channel)
                },
                // A11: the demo bundle is complete — typed creates and
                // archive/unarchive stay in the ledger (never live Rust).
                typedCreator: { teamID, name, _, membershipType in
                    let channel = TeamChannel(
                        channelId: "demo-channel-\(name)", name: name,
                        membershipType: membershipType)
                    teamsLedger.addChannel(channel, teamID: teamID)
                    return ChannelCreateResponse(ok: true, channel: channel)
                },
                channelArchiver: {
                    teamsLedger.setChannelArchived($1, archived: true)
                },
                channelUnarchiver: {
                    teamsLedger.setChannelArchived($1, archived: false)
                },
                joiner: { try DemoTeams.join($0, ledger: teamsLedger) },
                teamCreator: { name, _ in DemoTeams.create(name, ledger: teamsLedger) },
                publicSearcher: { DemoTeams.search($0, ledger: teamsLedger) },
                channelDeleter: { _, channelID in teamsLedger.deleteChannel(channelID) },
                channelUpdater: { _, channelID, name, description in
                    teamsLedger.editChannel(channelID, name: name, description: description)
                },
                teamLeaver: { teamsLedger.leaveTeam($0) },
                // Demo: owner of every team but Marketing, where members
                // may edit channels but not delete them.
                ownerCheck: { $0 != "demo-team-mkt" },
                settingsFetcher: {
                    $0 == "demo-team-mkt"
                        ? TeamMemberSettings(allowDeleteChannels: false, allowCreateUpdateChannels: true)
                        : TeamMemberSettings()
                },
                // TEAMMOD demo: Shipping is moderators-only (shows the mod
                // list); every other demo channel is unmoderated. Privacy
                // reads Private; flips echo in memory, never the service.
                moderationFetcher: { team, channel in
                    (team == "demo-team-eng" && channel == "demo-chan-shipping")
                        ? ChannelModeration(userNewMessageRestriction: WhoCanPost.moderators.rawValue,
                                             replyRestriction: WhoCanReply.authorAndModerators.rawValue)
                        : ChannelModeration()
                },
                moderationUpdater: { _, _, _, _ in },
                visibilityFetcher: { _ in TeamVisibilityResponse(visibility: "private") },
                visibilityUpdater: { _, makePrivate in
                    TeamVisibilityResponse(visibility: makePrivate ? "private" : "public")
                },
                // TEAM-ADMIN demo: renames/describes/archives/deletes act
                // in memory; pictures are a no-op echo (never core).
                teamUpdater: { teamID, name, description in
                    teamsLedger.editTeam(teamID, name: name, description: description)
                },
                teamPhotoSetter: { _, _ in },
                teamArchiver: { teamsLedger.setTeamArchived($0, archived: true) },
                teamUnarchiver: { teamsLedger.setTeamArchived($0, archived: false) },
                teamDeleter: { teamsLedger.deleteTeam($0) })
            reminders = RemindersViewModel(
                listsFetcher: { DemoData.remindersResponse() },
                tasksFetcher: { DemoData.reminderTasksResponse(for: $0) },
                localEdits: true)
            approvals = ApprovalStore.demo()
            copilot = CopilotDemo.store()
            planner = PlannerViewModel(
                teamsFetcher: { DemoData.teamsResponse() },
                plansFetcher: { PlannerDemo.plansResponse(for: $0) },
                bucketsFetcher: { PlannerDemo.bucketsResponse(for: $0) },
                tasksFetcher: { PlannerDemo.tasksResponse(for: $0) },
                membersFetcher: { DemoTeams.roster(teamID: $0) },
                localEdits: true)
            recordings = RecordingsViewModel(
                listFetcher: { RecordingsDemo.response() },
                searchFetcher: { RecordingsDemo.searchResponse(for: $0) },
                downloadFetcher: { _, _, _ in try DemoClip.url().path })
            transcripts = TranscriptsViewModel(
                listFetcher: { TranscriptsDemo.response() },
                searchFetcher: { TranscriptsDemo.searchResponse(for: $0) },
                downloadFetcher: { _, _, dest in
                    // D13: demo fabrications land in an owned temp dir
                    // built from the sanitized leaf only — Save (dest in
                    // ~/Downloads) lands in temp too, never the real
                    // folder, and never via a string-prefix check.
                    let out = SaveDestinations.demoDestination(label: "BetterTeamsDemo", for: dest)
                    try TranscriptsDemo.sampleVTT.write(
                        toFile: out, atomically: true, encoding: .utf8)
                    return out
                },
                recordingLookup: Self.demoRecordingLookup(),
                actionItemsTransport: nil)
            // Unified files seed offline in openContentIfAllowed
            // (showDemo: no fetchers run in demo).
            unifiedFiles = UnifiedFilesStore()
            // Parse stays real (pure core, no network); the join runner
            // echoes an accepted signaling leg so the lobby flow runs.
            meetings = MeetingsViewModel(
                meetingsFetcher: { DemoData.meetingsResponse() },
                joinRunner: { DemoData.demoJoinResult(threadID: $0.threadID) },
                videoJoinRunner: { DemoData.demoJoinResult(threadID: $0.threadID) },
                // Demo join-by-ID resolves in memory (never Graph).
                meetingIDResolver: { _, _ in DemoData.meetingIDResolution() })
            let calendarGate = demoGate!
            calWeek = CalendarWeekStore(
                weekFetcher: { CalendarDemo.week(calendarGate, start: $0) },
                localEdits: true, demoGate: calendarGate, prefetchAdjacentWeeks: true)
            // Demo attachments land in the run's temp dir, never the
            // user's real Downloads (message §10).
            calWeek.downloadsFolder = { URL(fileURLWithPath: Self.demoTempPath("attachments"), isDirectory: true) }
            let demoShifts = ShiftsDemoSession()
            shifts = ShiftsStore(week: { demoShifts.response(teamID: $0) },
                                 members: { DemoTeams.roster(teamID: $0) },
                                 writer: .demo(demoShifts))
            shifts.adoptOwn("demo-u-me") // demo owner: manager view on
            presence.adoptOwn(DemoData.ownPresence())
            for (chatID, peer) in DemoData.peerPresence() {
                presence.adoptChatPeer(chatID: chatID, response: peer)
            }
            for peer in DemoData.contactPresence() {
                presence.adoptPeer(peer)
            }
            mentions.adopt(DemoData.mentionedChatIDs)
            searchRecents.seedDemo(DemoData.searchRecents)
            // Offline search in demo: every demo thread is in the
            // (in-memory) on-device index from launch.
            for c in DemoData.chats {
                localSearch.index(chatID: c.id, messages: DemoData.messages(for: c.id))
            }
            // A11: demo reacts land in the in-memory demo defaults —
            // never the default account's real recents.
            conv.recentsRecorder = { [store] emoji in
                ReactionRecents.record(emoji, defaults: store, accountID: "demo")
            }
            seedHistoryDemo = true // applied after init (two-phase)
        } else {
            // Inline (not via makeChats: self methods are unavailable
            // until every stored property is initialized).
            chats = ChatListViewModel(
                pins: UserPinStore(
                    defaults: storageDefaults,
                    key: UserPinStore.key(for: initialAccount)),
                blocked: initialBlocked,
                folders: FolderStore(accountID: initialAccount))
            teams = TeamsViewModel()
            reminders = RemindersViewModel()
            planner = PlannerViewModel(membersFetcher: { try RustCore.teamMembers(teamID: $0) })
            approvals = ApprovalStore.live()
            copilot = CopilotStore.live()
            let liveRecordings = RecordingsViewModel()
            recordings = liveRecordings
            transcripts = TranscriptsViewModel(recordingLookup: { [weak liveRecordings] stem in
                liveRecordings?.items.first { TranscriptItem.stem(of: $0.name) == stem }
            })
            unifiedFiles = UnifiedFilesStore()
            meetings = MeetingsViewModel()
            calWeek = CalendarWeekStore(prefetchAdjacentWeeks: true)
            shifts = ShiftsStore(members: { try RustCore.teamMembers(teamID: $0) })
        }
        // Sharing-link cache scope (review-sec4 S11): the unified store
        // keys cached links by account too (`shared` is bound above).
        unifiedFiles.accountID = searchIndexAccountID
        if seedHistoryDemo {
            history.seedDemo() // canned recents (in-memory, offline)
        }
        wireChats()
        wireSearchIndex() // gap-g6g7: history + delete → offline index
        wireSearchOperators() // SHORTCUTS-R2: in:/unread/saved hooks
        // §106 diagnostics: lose the first send's answer (verify path).
        if !isDemo, CommandLine.arguments.contains("--send-timeout-shim") {
            conv.sendTransport = SendTransport.live.losingFirstAnswer()
        }
        // histload: per-account chat snapshots (reopen paints instantly).
        if !isDemo { conv.historyCache = .disk(for: searchIndexAccountID) }
        popouts.historyCache = conv.historyCache // pop-outs open from the same snapshots
        // NOLOAD: per-account last-good section snapshots.
        if !isDemo { attachSectionCache(accountID: searchIndexAccountID) }
        wireCatchUpDigest() // AICATCH: arrivals → mentions + summaries
        // core-b: file search hits name their conversation from the
        // Files index (Graph drive search reports none).
        filePeople.sourceResolver = { [weak files = unifiedFiles] file in
            files?.resolveSource(file) ?? file
        }
        popouts.bind(main: conv) // e1-popout: send mirroring both ways
        // gap-g8: Shared-list changes push into popped file previews
        // (rename/move land in place; the preview never refetches).
        shared.$files
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] files in
                Task { @MainActor [weak self] in
                    guard let self, let chat = self.shared.chatID else { return }
                    _ = self.filePopouts.refresh(chatID: chat, files: files)
                }
            }
            .store(in: &cancellables)
        // gap-g8 companion: confirmed deletions (only these mean
        // "deleted" — a refresh miss is just "not on this page").
        shared.$confirmedDeletedKeys
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] keys in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    _ = self.filePopouts.confirmDeleted(keys: keys)
                }
            }
            .store(in: &cancellables)
        // e2-attention: manual picker sets pause the schedule until
        // the next window boundary (contract (i)). top10-presence chains
        // the truth note (echo labeled manual, idle disarmed). Weak.
        presence.manualSetHook = { [weak schedule = presenceSchedule, weak truth = presenceTruth] in
            schedule?.noteManualSet()
            truth?.noteManualSet()
        }
        // F6: shifts Retry with no seeded teams reloads the teams
        // list, then re-seeds when rows land (never strands .idle).
        shifts.reloadTeams = { [weak self] in
            Task { await self?.reloadTeamsForShifts() }
        }
        // Contact cards: learn name→person from every list that carries
        // both (rosters, directory hits) so name-only surfaces resolve.
        chatRoster.$members
            .receive(on: DispatchQueue.main)
            .sink { [weak self] members in
                Task { @MainActor [weak self] in self?.contactCards.directory.learn(members) }
            }
            .store(in: &cancellables)
        filePeople.$people
            .receive(on: DispatchQueue.main)
            .sink { [weak self] people in
                Task { @MainActor [weak self] in self?.contactCards.directory.learn(people) }
            }
            .store(in: &cancellables)
        contacts.$results
            .receive(on: DispatchQueue.main)
            .sink { [weak self] people in
                Task { @MainActor [weak self] in self?.contactCards.directory.learn(people) }
            }
            .store(in: &cancellables)
        // Single reaction point for the gate: every auth transition
        // (gate, Settings, Auth window — same model) runs authChanged,
        // which flips the gate via the signedIn/contentOpened flags.
        auth.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] s in
                Task { @MainActor [weak self] in self?.authChanged(s) }
            }
            .store(in: &cancellables)
        // om-s7-tickstorm: NO objectWillChange forwards — every surface
        // observes its store directly (Diagnostics sub-rows, call banner
        // incl. the auto-open trigger, sidebar, sheets, Settings), so a
        // store tick re-renders that surface only, never the root.
        // (Was: receipts/call/history/quietHours/chats forwards.)
        wireHistory()
        // e1-activity: reviewing the last mention for a chat clears
        // the MentionStore flag (shared review state, no orphans).
        activity.onMentionFlagsCleared = { [weak self] chatID in
            Task { @MainActor [weak self] in
                self?.mentions.markRead(chatID: chatID)
            }
        }
        // Reverse: a mention back in the queue (Activity "Mark as
        // Unread") re-flags its chat.
        activity.onMentionFlagged = { [weak self] chatID in
            Task { @MainActor [weak self] in
                self?.mentions.seed([chatID: Date()])
            }
        }
        // localnotif: mute flips reclassify pre-existing unread at once
        // (muted chats leave the dock total immediately; unmuted ones
        // return). ingest() only flags NEW arrivals, so the sink diffs
        // the muted set and reclassifies each flip. Covers every mute
        // path uniformly: menu, Settings levels, server adopt, rollback.
        lastMutedIDs = rules.config.mutedChatIDs
        rules.$config
            .map(\.mutedChatIDs)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mutes in
                Task { @MainActor [weak self] in self?.reconcileMutedUnread(mutes) }
            }
            .store(in: &cancellables)
        call.$call
            .receive(on: DispatchQueue.main)
            .sink { [weak self] c in
                Task { @MainActor [weak self] in
                    self?.history.noteActiveCall(c)
                }
            }
            .store(in: &cancellables)
        // gap-g3: incoming rings bell the OS (live only — demo/shots
        // stay silent and banner-free). The hooks fire on the phase
        // machine's transitions; Notifier owns the banner itself.
        if !isDemo {
            // gap-g4: the ring respects the system output mute (a muted
            // speaker never starts the loop; the banner still posts).
            // msg-s4d: and the app quiet snapshot (Focus/DND, quiet
            // hours) — the loop never rings into quiet.
            let ringer = CallRinger()
            ringer.mutedCheck = { SystemAudioMute.isOutputMuted() }
            ringer.quietCheck = { [weak self] in self?.localQuietNow ?? false }
            call.ringer = ringer
            // The ring banner carries the owning account so Accept/Decline
            // verify the profile hasn't changed underneath (msg-s4a).
            call.activeAccountID = { [weak self] in self?.accounts.activeID }
            call.onIncomingRing = { [weak self] info in
                let peer = info.displayPeer
                Notifier.shared.postCall(
                    title: peer.isEmpty ? "Unknown caller" : peer,
                    body: "Incoming call", callID: info.id,
                    accountID: self?.accounts.activeID)
            }
            call.onRingEnded = { id in
                Notifier.shared.withdrawCall(callID: id)
            }
        }
        // om-notif: banner click opens the chat; inline reply sends.
        // gap-g1: background banners carry their owning account — open
        // switches to it first, reply sends on it (never the active one).
        // msg-s2b F4: no .omNotifOpenChat observer here — the UI router
        // is the single broadcast action site (verify → switch → resolve
        // → drive its Navigator). The Notifier system-delegate path below
        // (`onOpenChat`) still routes through the same coordinator for
        // headless/detached delivery.
        centerTokens.append(NotificationCenter.default.addObserver(
            forName: .omNotifReply, object: nil, queue: nil
        ) { [weak self] note in
            guard let id = note.userInfo?["chatID"] as? String,
                  let text = note.userInfo?["text"] as? String
            else { return }
            let acct = note.userInfo?["accountID"] as? String
            Task { @MainActor [weak self] in
                self?.sendFromNotification(chatID: id, text: text, accountID: acct)
            }
        })
        // gap-g3: call-banner actions (Accept/Decline/click). Decline is
        // end() — CallStore counts an ended incoming ring as a decline.
        // a9 (review-acc3): every action carries its call id and acts
        // only on the live slot it names; a stale banner is rejected
        // with a loud note, never acted on the current slot. Stored
        // (A10) so teardown removes them.
        centerTokens.append(NotificationCenter.default.addObserver(
            forName: .omNotifAcceptCall, object: nil, queue: nil
        ) { [weak self] note in
            let id = note.userInfo?["callID"] as? String ?? ""
            let acct = note.userInfo?["accountID"] as? String
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.call.acceptCall(expectedID: id, expectedAccountID: acct) {
                    Notifier.shared.postSystem(
                        title: "OstMac: call action ignored",
                        body: "That call already ended.")
                }
            }
        })
        centerTokens.append(NotificationCenter.default.addObserver(
            forName: .omNotifAcceptCallVideo, object: nil, queue: nil
        ) { [weak self] note in
            let id = note.userInfo?["callID"] as? String ?? ""
            let acct = note.userInfo?["accountID"] as? String
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.call.acceptCallVideo(expectedID: id, expectedAccountID: acct) {
                    Notifier.shared.postSystem(
                        title: "OstMac: call action ignored",
                        body: "That call already ended.")
                }
            }
        })
        centerTokens.append(NotificationCenter.default.addObserver(
            forName: .omNotifDeclineCall, object: nil, queue: nil
        ) { [weak self] note in
            let id = note.userInfo?["callID"] as? String ?? ""
            let acct = note.userInfo?["accountID"] as? String
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.call.declineCall(expectedID: id, expectedAccountID: acct) {
                    Notifier.shared.postSystem(
                        title: "OstMac: call action ignored",
                        body: "That call already ended.")
                }
            }
        })
        centerTokens.append(NotificationCenter.default.addObserver(
            forName: .omNotifShowCall, object: nil, queue: nil
        ) { _ in
            Task { @MainActor in NSApp.activate(ignoringOtherApps: true) }
        })
        // top10-presence: screen lock/sleep feed activity truth (Away
        // while locked is legitimate — and now labeled as such).
        workspaceTokens.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.presenceTruth.noteSleep() }
        })
        workspaceTokens.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.presenceTruth.noteWake() }
        })
        distributedTokens.append(DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.presenceTruth.noteScreenLock() }
        })
        distributedTokens.append(DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.presenceTruth.noteScreenUnlock() }
        })
        // d1-accounts: ordered switch stages (drain → flip → reset →
        // resume). Demo never switches (single canned identity).
        accounts.hooks = AccountSwitchHooks(
            drainRealtime: { [weak self] in self?.feed.stop() },
            resetForAccount: { [weak self] record in
                self?.resetStoresForAccount(record)
            },
            resume: { [weak self] in self?.repointAuthToActive() },
            removeCaches: { [weak self] record in
                // Quiesce the removed account's writers BEFORE deleting:
                // flush queued snapshot saves (a save landing after the
                // delete would resurrect the files), cancel a pending
                // index save for it, and drop its window graph so no new
                // writes enqueue.
                if let self {
                    self.searchIndexSaveTask?.cancel()
                    self.searchIndexSaveTask = nil
                    self.removedAccountIDs.insert(record.id)
                    if let graph = self.accountWindows.graph(for: record.id) {
                        graph.conv.historyCache?.flush()
                    }
                    self.conv.historyCache?.flush()
                    self.chats.snapshots?.flush()
                    // msg-b07 B13: drop closes the live side window first
                    // (registry hook installed by AccountWindowController).
                    self.accountWindows.drop(accountID: record.id)
                }
                // msg-b07 B13: the per-account WKWebView data store is
                // identifier-persistent — deleting the UUID key alone
                // orphans cookies/site data on disk. Nuke the store's
                // data while the identifier is still known (best
                // effort; removal has no failure callback to report).
                if let idString = UserDefaults.standard.string(
                    forKey: AccountProfile.webStoreKey(for: record.id)),
                    let storeID = UUID(uuidString: idString)
                {
                    // WebKit website-data APIs are main-thread-only
                    // (msg-wtf; msg-p05 WTFCrash): this hook is a nonisolated
                    // async closure, so awaiting it from @MainActor still
                    // runs the body on the cooperative pool — hop back
                    // for the removal itself.
                    await MainActor.run {
                        WKWebsiteDataStore(forIdentifier: storeID).removeData(
                            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                            modifiedSince: .distantPast) {}
                    }
                }
                let failures = AccountCaches.remove(accountID: record.id)
                if !failures.isEmpty {
                    Notifier.shared.postSystem(
                        title: "OstMac: cache cleanup incomplete",
                        body: "Some cached files for the removed account could not be deleted.")
                }
                // gap-g1: the removed account leaves the background
                // set (snapshot + roll-up stash dropped with it).
                self?.bgPoller.drop(accountID: record.id)
                self?.bgRollup.drop(accountID: record.id)
                // I9: its Catch Up identity state leaves with it: tag cache
                // slot and feedback slot purged, never read again.
                if let uid = record.userID, !uid.isEmpty {
                    CatchUpTags.purge(userID: uid)
                }
                // Feedback slots are keyed by account id (A4 block above
                // re-keys on switch), so purge the account slot.
                CatchUpFeedbackStore.purge(key: CatchUpFeedbackStore.key(for: record.id))
                // S2: the removed account's sessions go too (cached
                // photo token, photo disk folder, webview cookies).
                // (Window-graph drop lives in the flush block above.)
                GraphPhotoFetcher.invalidate(profile: record.id)
                _ = ProfilePhotoStore.removeCache(profile: record.id)
                // P2-B09: settled — the account is declared cleared only
                // after its website data is actually gone from WebKit.
                // (The UI FrameHost stores clear UI-side; see the
                // .btPurgeWebSession post below — core cannot see
                // BetterTeamsUI.)
                if let frame = self?.teamsFrame {
                    await frame.forgetAccountSettled(record.id)
                }
                // B09: the UI frame host owns the credential panes; tell
                // the matching host to close them and purge its store.
                NotificationCenter.default.post(
                    name: .btPurgeWebSession, object: nil,
                    userInfo: ["profile": record.id])
            },
            emptied: { [weak self] in
                // S2: signed out of every account — no session survives.
                GraphPhotoFetcher.invalidateAll()
                self?.teamsFrame.resetForAccount(nil)
                Task { @MainActor [weak self] in
                    await self?.auth.refreshStatus()
                }
            }
        )
        ColdStart.mark("appstate.init") // top10-menubar: launch timeline
    }

    /// Chat-list satellite wiring (local-remove fan-out + selection
    /// sink). Re-run after every `chats` rebuild (account switch).
    private func wireChats() {
        // SPEC-AUDIT-2 P3-23 (R24): presence follows the roster through
        // a store schedule — the hook fires after every member-settling
        // roster mutation (load success, Add/Remove People), never from
        // a view `.task`.
        chatRoster.onMembersUpdated = { [weak self] in
            guard let self else { return }
            Task { await self.chatRoster.refreshMemberPresence(into: self.presence) }
        }
        chatsCancellables = Set<AnyCancellable>()
        chatHorizons = [:] // per-account seed inputs
        mentionActivity = []
        // om-leave-block: a locally-removed row drops its satellite
        // state (unread, mention flags) — never a list refresh.
        chats.onLocalRemove = { [weak self] id in
            self?.unread.markRead(chatID: id)
            self?.mentions.markRead(chatID: id)
        }
        // chatmenu: mute and hide reach Teams, the list adopts the Teams
        // mute state, and Teams folders fill the Filter menu. Demo stays
        // in memory (no remote, demo folders seeded instead).
        if isDemo {
            DemoData.seedFolders(chats.folders)
            // Demo rows state their Teams read/mute state (unread, muted,
            // muted + unread): the same adoption a fetched page gets.
            rules.adoptServerMutes(DemoData.chats)
            chats.deletePolicy = .allowed
            chats.allowsLocalDelete = true // demo has no server delete
            chats.manage = .demo // GAPL2: rename / add / remove stay in memory
            unread.seed(ChatListSeed.unreadSeeds(DemoData.chats, mutedIDs: Set(DemoData.chats.filter { $0.muted == true }.map(\.id))))
        } else {
            rules.remote = .live
            chats.onFetched = { [weak self] list in self?.adoptServerChatState(list) }
            chats.deleter = { [weak self] id, lastMs in
                try await self?.readSync.deleteChat(chatID: id, lastMessageMs: lastMs)
            }
            // CHATSYNC2b R1: Teams' delete-chat policy gates Delete per chat.
            chats.deletePolicyReader = { MessagingPolicyReader.fetch() }
            chats.mentionReader = { try CoreReads.mentionActivity() }
            // DEMOLEAK: the real Teams activity feed (48:notifications).
            activity.feedReader = { try CoreReads.activityFeed() }
            activity.chatName = { [weak self] in self?.chatNameOrNil(for: $0) }
            chats.onMentionActivity = { [weak self] list in
                self?.mentionActivity = list
                self?.seedMentions()
            }
            chats.folderReader = { try RustCore.chatFolders() }
            chats.folders.serverMover = { try RustCore.moveChatToFolder(chatID: $0, folderID: $1) }
        }
        chats.$selectedChatID
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] id in
                Task { @MainActor [weak self] in self?.openSelected(id) }
            }
            .store(in: &chatsCancellables)
        // CHATSYNC2b R5: leaving a chat marked unread while open lets its
        // views move the read position again.
        $openChatID.combineLatest(popouts.$poppedIDs)
            .sink { [weak self] open, popped in
                self?.readSync.releaseHolds(keeping: PopOutStore.visibleChatIDs(open: open, popped: popped))
            }
            .store(in: &chatsCancellables)
    }

    /// Read horizons from every fetched chat page (Mentions seed input).
    private var chatHorizons: [String: String] = [:]
    /// Last activity-feed read (Mentions seed input).
    private var mentionActivity: [MentionActivity] = []

    /// A fetched chat page: adopt the Teams mute state, then seed the
    /// Unread and Mentions filters from its read horizons.
    private func adoptServerChatState(_ list: [ChatItem]) {
        rules.adoptServerMutes(list)
        for c in list { chatHorizons[c.id] = c.read_horizon }
        let muted = Set(list.lazy.filter { self.rules.level(chatID: $0.id) == .muted }.map(\.id))
        let seeds = ChatListSeed.unreadSeeds(list, mutedIDs: muted)
        var horizons: [String: String] = [:]
        for c in list { if let h = c.read_horizon { horizons[c.id] = h } }
        readSync.adopt(horizons: horizons, markedUnread: Set(seeds.filter(\.markedUnread).map(\.chatID)),
                       listed: Set(list.map(\.id)))
        unread.seed(seeds, asOf: chats.lastFetchStartedAt)
        seedMentions()
    }

    /// CHATSYNC2b R3: read / marked-unread changes made elsewhere reach
    /// the list rows at once (the 20 s re-read stays as the fallback for
    /// missed frames).
    func subscribeReadState(_ feed: RealtimeFeed, gate: AccountProfileGate? = nil) {
        feed.onReadState { [weak self] evs in
            let arrival = gate?.activeID
            Task { @MainActor [weak self] in self?.adoptPushedReadState(evs, arrivalAccount: arrival) }
        }
    }

    /// Pushed read positions (Trouter `ConversationUpdate`, CHATSYNC2b
    /// R3) for listed chats: same adoption as a fetched page, ordered by
    /// the server's event time so a local change made after it stays.
    /// Only changed rows publish (UnreadStore diffs), so nothing flashes.
    func adoptPushedReadState(_ events: [ReadStateEvent], arrivalAccount: String? = nil) {
        // B06: stale read-state pushes (switch/sign-out during the hop)
        // never touch the new account's list, horizons, or unread.
        // Production uses the pure helper (covered by
        // MsgB03RegressionTests) so tests and live share one predicate.
        guard Self.shouldHandleArrival(
            arrival: arrivalAccount, active: accounts.activeID, session: accountSessionID,
            signedIn: signedIn == true, shutDown: shutDown,
            desync: profileGate.isDesynchronized, isDemo: isDemo) else { return }
        let owner = resolvedOwnerMRI.flatMap(Mri.oid(from:))
        var any = false
        for ev in events where chats.chat(id: ev.chatID) != nil {
            any = true
            if let h = ev.horizon { chatHorizons[ev.chatID] = h }
            let marked = ChatListSeed.isMarkedUnread(bookmark: ev.bookmark, lastMessageTime: ev.lastMessageTime)
            // No bookmark in the frame: its marked state is unknown here,
            // so a local Mark as Unread stays (the 20 s re-read settles it).
            let bookmarkKnown = ev.bookmark != nil
            readSync.adopt(horizons: ev.horizon.map { [ev.chatID: $0] } ?? [:],
                           markedUnread: marked ? [ev.chatID] : [], listed: bookmarkKnown ? [ev.chatID] : [])
            if !bookmarkKnown, unread.overrides.contains(ev.chatID) { continue }
            let muted = rules.level(chatID: ev.chatID) == .muted
            if let s = ChatListSeed.pushedSeed(ev, ownerOID: owner, muted: muted) {
                unread.seed([s], asOf: ev.time.flatMap(ChatListFormat.parse) ?? Date())
            }
        }
        if any { seedMentions() }
    }

    // MARK: CHATSYNC read state

    /// The on-screen timeline reports its newest message (open chat or a
    /// pop-out). Only a visible, active, bottom-pinned, loaded timeline
    /// moves the Teams read position (`ReadSync.shouldMarkViewed`).
    public func noteViewingLatest(chatID: String?, messages: [ChatMessage], windowActive: Bool,
                                  atLatest: Bool, loaded: Bool) {
        guard let id = chatID, !id.isEmpty, !isDemo else { return }
        readSync.viewed(chatID: id, messages: messages,
                        gate: readViewGate(chatID: id, windowActive: windowActive && NSApp.isActive,
                                           atLatest: atLatest, loaded: loaded))
    }

    /// The read gate for a timeline's report: the main window's open chat
    /// or a popped-out chat whose window is still open (closing it
    /// releases the pop-out) counts as open.
    func readViewGate(chatID id: String, windowActive: Bool, atLatest: Bool, loaded: Bool) -> ReadViewGate {
        ReadViewGate(isOpen: id == openChatID || popouts.isPopped(chatID: id), windowActive: windowActive,
                     atLatest: atLatest, loaded: loaded)
    }

    /// Chat/channel display name for search `in:` (SHORTCUTS-R2): chats
    /// first, then teams and their channels. Nil = unknown id (the
    /// predicate falls back to matching the raw id).
    public func displayName(forConversation id: String) -> String? {
        if let c = chats.chat(id: id) { return c.name }
        for t in teams.teams {
            if t.teamId == id { return t.name }
            if let ch = t.channels.first(where: { $0.channelId == id }) { return ch.name }
        }
        return nil
    }

    /// Saved messages as search rows for `/saved` (SHORTCUTS-R2),
    /// newest save first (the store already keeps that order).
    public func savedMessageHits() -> [SearchHit] {
        savedMessages.saves.map {
            SearchHit(
                messageID: $0.messageID, chatID: $0.chatID,
                teamID: $0.teamID, channelID: $0.channelID,
                sender: $0.sender, timestamp: $0.timestamp,
                preview: $0.preview)
        }
    }

    /// Row menu Mark as read / Mark as unread, on Teams too. A refused
    /// write undoes the local change and says so under the list.
    /// `newest`: the newest loaded message (message menu, R5) — its
    /// arrival and client id, as Teams writes them. A chat marked unread
    /// while on screen stays unread there until a newer message or the
    /// owner leaves it (ReadSync holds).
    public func setChatUnread(_ id: String, unread wantUnread: Bool, newest: ChatMessage? = nil) {
        let lastMs = newest.flatMap(ReadSync.arrivalMs)
            ?? CoreReads.arrivalMs(id: nil, time: chats.chat(id: id)?.last_message_time)
        let onScreen = popouts.visibleChatIDs(open: openChatID).contains(id)
        // C15: snapshot the prior per-chat badge state first — a failed
        // server write restores it instead of calling markRead (which
        // would drop counts the write never cleared).
        let prior = unread.snapshot(chatID: id)
        if wantUnread {
            unread.markUnread(chatID: id, muted: rules.level(chatID: id) == .muted)
        } else {
            unread.markRead(chatID: id)
        }
        guard !isDemo else { return }
        Task { @MainActor [weak self, prior] in
            guard let self else { return }
            do {
                if wantUnread {
                    try await self.readSync.markUnread(chatID: id, lastMessageMs: lastMs,
                                                       clientMessageID: newest?.clientMessageID,
                                                       holdWhileOpen: onScreen)
                } else {
                    try await self.readSync.markRead(chatID: id, lastMessageMs: lastMs)
                }
            } catch {
                // A stale session (C14) owns the new state: no rollback,
                // no error — the switch/sign-out already cleared it.
                guard !(error is ReadSync.StaleReadSession) else { return }
                self.unread.restore(prior, chatID: id)
                self.chats.readStateError = "Couldn't mark the chat \(wantUnread ? "unread" : "read"): \(error)"
            }
        }
    }

    /// Mark every chat-list row read (chat-list "Mark All as Read"): the
    /// local counts clear at once; each unread chat also writes its read
    /// horizon to Teams through the single-chat path (`setChatUnread`
    /// semantics, one Task). Channels clear locally only, like the
    /// Teams list's own mark-read. The first server failure surfaces as
    /// `readStateError`; successes stay read. Demo stops at the local
    /// clear (no server writes). Empty input is a no-op.
    public func markAllChatsRead(chatIDs: [String], channelIDs: [String] = []) {
        for ch in channelIDs {
            unread.markRead(chatID: ch)
            mentions.markRead(chatID: ch)
        }
        // C15: dedupe the batch (one write + one restore per row) and
        // snapshot each row first — a failed row restores its own prior
        // state while successes stay read.
        var seen = Set<String>()
        let ids = chatIDs.filter { seen.insert($0).inserted && unread.isUnread(chatID: $0) }
        // msg-s2b F2: capture the whole batch context ONCE, synchronously —
        // the account + session/generation, each row's server horizon, and
        // each row's prior unread AND mention state. Reading `chats` or
        // `readSync` per iteration lets a mid-batch switch move the
        // remainder onto another account.
        struct BatchRow {
            var horizon: Int64?
            var unreadPrior: UnreadStore.UnreadChatState
            var mentionFlagged: Bool
        }
        let account = accounts.activeID
        let sessionAccount = accountSessionID
        let gen = accountGeneration
        var rows: [String: BatchRow] = [:]
        for id in ids {
            rows[id] = BatchRow(
                horizon: CoreReads.arrivalMs(id: nil, time: chats.chat(id: id)?.last_message_time),
                unreadPrior: unread.snapshot(chatID: id),
                mentionFlagged: mentions.contains(chatID: id))
            unread.markRead(chatID: id)
            mentions.markRead(chatID: id)
        }
        guard !ids.isEmpty, !isDemo else { return }
        Task { @MainActor [weak self, ids, rows, account, sessionAccount, gen] in
            guard let self else { return }
            var firstError: Error?
            for id in ids {
                // Stop on invalidation: the batch's stores now serve
                // another account — continuing would write the old
                // account's horizons and clear the new account's badges.
                guard self.accounts.activeID == account,
                      self.accountSessionID == sessionAccount,
                      self.accountGeneration == gen
                else { break }
                do {
                    try await self.readSync.markRead(chatID: id, lastMessageMs: rows[id]?.horizon ?? nil)
                } catch {
                    guard !(error is ReadSync.StaleReadSession) else { continue }
                    if let row = rows[id] {
                        self.restoreClearedReadRow(
                            id, unreadPrior: row.unreadPrior, mentionFlagged: row.mentionFlagged)
                    }
                    if firstError == nil { firstError = error }
                }
            }
            // Surface only while still on the captured account — after a
            // switch the error would land on the wrong account's store.
            if let firstError, self.accounts.activeID == account {
                self.chats.readStateError = "Couldn't mark all chats read: \(firstError)"
            }
        }
    }

    /// Restore one locally-cleared read row after its server write
    /// failed (msg-s2b F2, shared with the notification mark-read path).
    /// The prior unread state returns only when the row is still exactly
    /// as this batch left it — a newer push badge or a user mark-unread
    /// owns the row now, and restoring would drop it. The mention flag
    /// returns only when still cleared and the chat is not on screen (an
    /// open chat's mention is already visible — re-flagging would lie in
    /// the Mentions filter).
    func restoreClearedReadRow(
        _ id: String, unreadPrior: UnreadStore.UnreadChatState, mentionFlagged: Bool
    ) {
        let now = unread.snapshot(chatID: id)
        if now.count == nil, !now.overridden {
            unread.restore(unreadPrior, chatID: id)
        }
        if mentionFlagged, !mentions.contains(chatID: id), openChatID != id {
            mentions.restoreFlag(chatID: id)
        }
    }

    /// Read state made elsewhere (Teams on another device) lands here by
    /// re-reading the chat list quietly: on focus and every
    /// `readPollSeconds` while a window is visible and the app is active.
    /// Rows publish only when they change; unread seeds are diffs. The
    /// poll re-reads the first page only (never the whole pagination
    /// window: depth stays with the user's scrolling).
    public static let readPollSeconds: TimeInterval = 20
    private var lastReadPoll = Date.distantPast
    private var readPollTimer: Timer?

    func pollReadState(force: Bool) {
        // msg-s2a: never poll without a signed-in session — a parked
        // machine (sign-out/shutdown) must not restart read traffic.
        guard !isDemo, signedIn == true, !shutDown else { return }
        guard Self.surfacesVisible(), NSApp.isActive else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastReadPoll) >= Self.readPollSeconds - 1 else { return }
        guard now.timeIntervalSince(lastReadPoll) >= 3 else { return } // focus bursts
        lastReadPoll = now
        Task { await chats.refreshRecent() }
    }

    private func seedMentions() {
        mentions.seed(ChatListSeed.mentionedChats(mentionActivity, horizons: chatHorizons))
    }

    /// Search operator hooks (SHORTCUTS-R2): chat display names for
    /// `in:`, thread read state for `/unread`, saved rows for `/saved`.
    /// Weak self: the closures read the current lists on every query,
    /// so account rebuilds need no rewiring.
    private func wireSearchOperators() {
        messageSearch.chatName = { [weak self] id in self?.displayName(forConversation: id) }
        messageSearch.isUnread = { [weak self] id in self?.unread.isUnread(chatID: id) ?? false }
        messageSearch.savedHits = { [weak self] in self?.savedMessageHits() ?? [] }
        localSearch.chatName = { [weak self] id in self?.displayName(forConversation: id) }
        localSearch.isUnread = { [weak self] id in self?.unread.isUnread(chatID: id) ?? false }
    }

    /// Offline-index writer wiring (gap-g6g7): fetched history
    /// batches + confirmed deletes flow into `localSearch`. The
    /// closures hop to MainActor (ConversationStore is unisolated).
    private func wireSearchIndex() {
        // Launch load: read + decode run off-main; history indexed
        // while the load is in flight awaits it (indexHistory and
        // dropIndexed hop on the load task) so nothing is wiped by the
        // swap-in. Demo never reads the on-disk index.
        if !isDemo {
            searchIndexLoadTask?.cancel()
            let accountID = searchIndexAccountID
            searchIndexLoadTask = Task { @MainActor [weak self] in
                do {
                    try await self?.localSearch.loadDefault(for: accountID)
                    guard let self, accountID == self.searchIndexAccountID else { return }
                    self.localSearch.removeFixtureDocs() // DEMOLEAK: stale demo docs
                    self.searchIndexDocs = self.localSearch.docCount
                } catch {
                    guard let self, accountID == self.searchIndexAccountID else { return }
                    self.searchIndexError = "index load: \(error)"
                }
            }
        }
        // A6: each callback captures the index scope (account+generation)
        // at fire time — conv's own generation check already passed, so
        // the scope is current now — and drops the batch when a switch
        // lands during the MainActor hop (A's history must never index
        // into B's offline index or digest).
        conv.onHistory = { [weak self] chatID, msgs in
            let scope = self?.historyScope()
            Task { @MainActor [weak self] in
                guard let self, let scope, scope == self.historyScope() else { return }
                await self.indexHistory(chatID: chatID, messages: msgs)
                self.catchUpDigest.ingest(chatID: chatID, chatName: self.displayName(for: chatID), messages: msgs)
            }
        }
        conv.onDelete = { [weak self] chatID, id in
            let scope = self?.historyScope()
            Task { @MainActor [weak self] in
                guard let self, let scope, scope == self.historyScope() else { return }
                await self.dropIndexed(chatID: chatID, messageID: id)
            }
        }
        // §106: settled own sends + polled arrivals keep the chat row's
        // preview/order current and keep the poll cadence hot.
        conv.onSendSettled = { [weak self] chatID, row in
            Task { @MainActor [weak self] in self?.noteOpenChatRows(chatID: chatID, rows: [row]) }
        }
        // message §5: a local (pending) id that settles under its server
        // id renames poll votes and saves with it (never a second row).
        // The stores are per-account; the tap fires on the owning chat.
        conv.onMessageIDSettled = { [weak self] chatID, from, to in
            Task { @MainActor [weak self] in
                PollRegistry.settle(fromMessageID: from, toMessageID: to, chatID: chatID)
                self?.savedMessages.settle(fromMessageID: from, toMessageID: to, chatID: chatID)
            }
        }
        conv.onNewRows = { [weak self] chatID, rows in
            Task { @MainActor [weak self] in self?.noteOpenChatRows(chatID: chatID, rows: rows) }
        }
    }

    /// §106: rows that reached the open chat outside the live feed
    /// (settled own sends, polled arrivals) → chat list row (preview,
    /// order; one publish) + hot poll cadence. Unread never accrues for
    /// the open chat, so there is nothing to count.
    private func noteOpenChatRows(chatID: String, rows: [ChatMessage]) {
        openChatPoller.noteActivity()
        let events = rows.map {
            RealtimeMessage(
                chatID: chatID, msgId: $0.id, sender: $0.sender, text: $0.content,
                time: $0.timestamp, isEdit: false, raw: $0.raw,
                clientMessageID: $0.clientMessageID)
        }
        chats.ingest(batch: events)
    }

    /// §106: start the open-chat fallback poll (live only, once).
    private func startOpenChatPoll() {
        guard !isDemo, openChatPollTimer == nil else { return }
        openChatPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pollOpenChat() }
        }
        openChatFocusObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.openChatPoller.noteActivity(pollNow: true)
                self?.pollOpenChat()
                self?.pollReadState(force: true) // CHATSYNC: read elsewhere
            }
        }
        readPollTimer = Timer.scheduledTimer(withTimeInterval: Self.readPollSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pollReadState(force: false) }
        }
    }

    /// One poll check: re-read the open chat's newest page quietly when
    /// the cadence says so (visible windows only; never over a load).
    private func pollOpenChat() {
        guard !isDemo, openChatID != nil || !popouts.stores.isEmpty else { return }
        let visible = Self.surfacesVisible()
        guard visible else { return }
        // Main window first on its own busy gate: a loading main
        // timeline no longer cancels every pop-out's poll with it.
        if openChatID != nil,
           openChatPoller.shouldPoll(
               chatOpen: true, visible: visible, busy: conv.loading || conv.refreshing)
        {
            conv.refresh(limit: 20, quiet: true)
        }
        // Popped-out chats are open chats too: same quiet, diffed poll;
        // their arrivals keep the chat list row current.
        // A5: visible windows only — a closed (cached, unpopped) window
        // belongs to no screen and may belong to another account; polling
        // it would issue reads and persist into the wrong account.
        for store in popouts.visibleStores() {
            if store.onNewRows == nil {
                store.onNewRows = { [weak self] chatID, rows in
                    Task { @MainActor [weak self] in
                        self?.openChatPoller.noteActivity(chatID: chatID)
                        self?.noteOpenChatRows(chatID: chatID, rows: rows)
                    }
                }
            }
            // Each visible pop-out polls on its own cadence + busy gate:
            // one loading window never starves the rest.
            guard openChatPoller.shouldPoll(
                chatID: store.chatID ?? "", visible: visible,
                busy: store.loading || store.refreshing)
            else { continue }
            store.refresh(limit: 20, quiet: true)
        }
    }

    /// Catch Up digest wiring (AICATCH): identity for mention flags,
    /// the seed source, and the mode switch (Off stops all work).
    private func wireCatchUpDigest() {
        catchUpDigest.ownerMRI = { [weak self] in self?.resolvedOwnerMRI }
        catchUpDigest.ownerDisplayName = { [weak self] in
            guard let self else { return "" }
            if self.isDemo { return DemoData.ownerDisplayName }
            let own = self.conv.ownDisplayName ?? ""
            return own.isEmpty ? self.rules.config.owner.displayName : own
        }
        catchUpDigest.seed = { [weak self] in self?.catchUpSeed() ?? [] }
        if isDemo {
            // Demo: a fixed Catch Up clock, so the period tabs keep the
            // same spread over the canned threads whenever they run.
            catchUpDigest.now = { DemoData.catchUpNow }
        } else {
            catchUpDigest.retryTags = { [weak self] in self?.retryCatchUpTags() }
            catchUpDigest.ownerTags = { [weak self] in
                self?.loadCatchUpTags()
                return self?.catchUpTagNames ?? []
            }
            catchUpDigest.backfill = { [weak self] chatID, since in
                await self?.catchUpBackfill(chatID: chatID, since: since)
                    ?? CatchUpBackfillResult(messages: [], complete: false)
            }
        }
        catchUp.$config
            .map(\.mode)
            .removeDuplicates()
            .sink { [weak self] mode in
                Task { @MainActor [weak self] in
                    self?.catchUpDigest.modeChanged(mode)
                    if mode != .off { self?.loadCatchUpTags() }
                }
            }
            .store(in: &cancellables)
    }

    /// Account-keyed tag user: the active record's id first (ambient
    /// credentials belong to that profile), the learned owner MRI as
    /// backup. Nil until either is known (checks fail closed).
    private var catchUpTagsUserID: String? {
        if let id = accounts.activeAccount?.userID, !id.isEmpty { return id }
        return CatchUpTags.userID(fromMRI: resolvedOwnerMRI)
    }

    /// Tag membership for @tag mentions: one read-only Teams CSA read
    /// per account, cached a day in a per-user slot, off the main actor
    /// at utility priority. Live accounts only. The fetch runs under
    /// the active profile's credentials but is keyed to that profile's
    /// user: results land only while the same account + user is still
    /// active, so a mid-fetch switch can never plant account A's tags
    /// on account B. A failed read is shown in the Catch Up status bar
    /// (`tagsError`) and is not retried until the user asks.
    /// Owns tag-fetch runs: a stale completion clears the loading flag
    /// only when no newer run has taken it (the switch path resets the
    /// flag mid-flight, so an unconditional clear would strand a new
    /// run's flag off while it is still working — and admit a third,
    /// concurrent fetch).
    private var catchUpTagsRun = 0

    private func loadCatchUpTags() {
        guard !isDemo, !catchUpTagsLoading,
              let userID = catchUpTagsUserID, !userID.isEmpty else { return }
        // Served fresh already for this user (expires with the cache
        // TTL; the switch path clears it — never sticks across users).
        if userID == catchUpTagsLoadedUserID,
           let at = catchUpTagsLoadedAt, Date().timeIntervalSince(at) < CatchUpTags.cacheTTL { return }
        let accountID = accounts.activeID
        // A6: a pre-switch tag read landing post-switch must not publish
        // the old account's tags (or clear the new account's) — verify
        // the session before touching any of it.
        let account = accountSessionID
        let gen = accountGeneration
        catchUpTagsRun += 1
        let run = catchUpTagsRun
        catchUpTagsLoading = true
        Task { [weak self] in
            // Same-generation fetch + write: the fetch runs off-thread
            // but persists nothing; the cache write below runs back on
            // this actor only after the session re-validates, so a stale
            // read never persists another account's names.
            let result: Result<Set<String>, CatchUpTags.Failure> = await Task.blocking(priority: .utility) {
                do {
                    return .success(try CatchUpTags.fetch())
                } catch {
                    return .failure(CatchUpTags.Failure(message: CatchUpTags.failureMessage(for: error)))
                }
            }.value
            guard let self else { return }
            // Keyed apply: the account/user/session moved on — drop it.
            guard self.accounts.activeID == accountID,
                  self.catchUpTagsUserID == userID,
                  self.accountSessionID == account,
                  self.accountGeneration == gen else {
                if self.catchUpTagsRun == run { self.catchUpTagsLoading = false }
                return
            }
            switch result {
            case .success(let names):
                CatchUpTags.store(names, userID: userID)
                self.catchUpTagNames = names
                self.catchUpDigest.setTagsError(nil)
            case .failure(let failure):
                self.catchUpTagNames = []
                self.catchUpDigest.setTagsError(failure.message)
            }
            self.catchUpTagsLoading = false
            self.catchUpTagsLoadedUserID = userID
            self.catchUpTagsLoadedAt = Date()
            // Seen mentions predate the tag set: re-flag them now.
            self.catchUpDigest.retag()
        }
    }

    /// Catch Up status bar Retry for a failed tag read.
    private func retryCatchUpTags() {
        catchUpTagsLoadedUserID = nil
        catchUpTagsLoadedAt = nil
        loadCatchUpTags()
    }

    /// Older history for a longer Catch Up period: read-only message
    /// pages (never a read receipt), at most 4 pages of 50, stopping
    /// once a page reaches back past `since`. Utility priority.
    private func catchUpBackfill(chatID: String, since: Date) async -> CatchUpBackfillResult {
        // A6: a pre-switch backfill landing post-switch must not feed
        // the new account's digest with the old account's history.
        let account = accountSessionID
        let gen = accountGeneration
        let runner = conv.coreRunner
        let acct = conv.accountID
        let page = await Task.blocking(priority: .utility) { () -> CatchUpBackfillResult in
            var out: [ChatMessage] = []
            var token: String?
            var complete = false
            for page in 0 ..< 4 {
                let resp: MessagesResponse
                do {
                    if page == 0 {
                        resp = try runner.run({ try RustCore.messages(chatID: chatID, limit: 50, profile: acct) }, accountID: acct)
                    } else if let t = token {
                        resp = try runner.run({ try RustCore.messagesPage(chatID: chatID, pageToken: t, limit: 50, profile: acct) },
                                              accountID: acct)
                    } else {
                        complete = true
                        break
                    }
                } catch {
                    break
                }
                out.append(contentsOf: resp.messages)
                token = resp.page_token
                if let oldest = resp.messages.compactMap(CatchUpBound.date).min(), oldest < since {
                    complete = true
                    break
                }
                if token == nil {
                    complete = true
                    break
                }
            }
            return CatchUpBackfillResult(messages: out, complete: complete)
        }.value
        // Switched mid-backfill: feed nothing (and claim nothing
        // complete, so the new account pages its own history).
        guard account == accountSessionID, gen == accountGeneration else {
            return CatchUpBackfillResult(messages: [], complete: false)
        }
        return CatchUpBackfillResult(
            messages: ConversationStore.stampOwnership(
                page.messages, ownName: conv.ownDisplayName, ownID: conv.ownUserID),
            complete: page.complete)
    }

    /// What the digest reads when it starts empty: conversations with
    /// unread messages, from messages already on this Mac (the offline
    /// index) — never a fetch, so no conversation is opened or marked
    /// read. Demo: the unread / mention-flagged demo threads.
    private func catchUpSeed() -> [(chatID: String, chatName: String, messages: [ChatMessage])] {
        let cap = 10
        if isDemo {
            let picks = DemoData.chats.filter {
                unread.count(for: $0.id) > 0 || DemoData.catchUpChatIDs.contains($0.id)
            }
            return (picks.isEmpty ? Array(DemoData.chats.prefix(4)) : Array(picks.prefix(cap))).map {
                ($0.id, $0.name, DemoData.messages(for: $0.id))
            }
        }
        let wanted = Set(chats.chats.filter { unread.count(for: $0.id) > 0 }.prefix(cap).map(\.id))
        return localSearch.cachedThreads().filter { wanted.contains($0.chatID) }.map {
            ($0.chatID, displayName(for: $0.chatID), Array($0.messages.suffix(60)))
        }
    }

    /// Call-history redial wiring (re-run after rebuild).
    private func wireHistory() {
        history.onRedial = { [weak self] record in
            Task { @MainActor [weak self] in self?.redial(record) }
        }
        // e1-activity: missed calls land in the feed (re-wired per
        // account alongside redial — the store is rebuilt on switch).
        history.onRecord = { [weak self] record in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activity.noteCallRecord(
                    record,
                    chatName: self.chatNameOrNil(for: record.thread)
                        ?? record.displayName)
            }
        }
    }

    // MARK: - Accounts (d1-accounts)

    /// Live chat list for one account (per-account pins/folders/blocked
    /// namespaces; default keeps the legacy keys).
    private func makeChats(accountID: String, blocked: BlockedStore) -> ChatListViewModel {
        ChatListViewModel(
            pins: isDemo
                ? UserPinStore(defaults: storageDefaults)
                : UserPinStore(
                    defaults: storageDefaults, key: UserPinStore.key(for: accountID)),
            blocked: blocked,
            folders: FolderStore(accountID: accountID))
    }

    /// Meeting chat for one account (per-account persistence namespace).
    private func makeMeetingChat(accountID: String) -> MeetingChatStore {
        MeetingChatStore(
            load: { MeetingChatStore.fileLoad(threadID: $0, for: accountID) },
            save: { MeetingChatStore.fileSave(threadID: $0, messages: $1, for: accountID) },
            delete: { MeetingChatStore.fileDelete(threadID: $0, for: accountID) })
    }

    /// Switch stage 3 (runs inside AccountStore.switchTo, after the core
    /// profile flips): rebuild per-account stores + drop every
    /// identity-bound row. Sync; actor-cache resets kick Tasks.
    private func resetStoresForAccount(_ record: AccountRecord) {
        let id = record.id
        // d1-accounts (A4/A6): pin the session token first, so every
        // in-flight read started under the old account fails its
        // capture-and-verify check before it can publish or persist.
        accountSessionID = id
        accountGeneration += 1
        // A10: the old account's delayed launch work (teams sync,
        // feed wiring) must not land on the new account.
        sessionGeneration &+= 1
        // The live feed is session-bound: the next account must not
        // inherit this session's deduped (chat, message) keys.
        feed.resetDedupe()
        openChatID = nil
        ownerMRI = nil
        // Park the outgoing chat's unsent rows under the outgoing
        // account before the re-stamp (same chat + account restores).
        conv.stashPending()
        // review-acc1 A1: re-stamp the main conversation's explicit
        // account (its gated runner binds every op to this id).
        conv.accountID = id
        // D1/D2: the scheduled outbox becomes this account's durable
        // queue (legacy ownerless items quarantine); Shared-tab
        // completions for the old account never paint the new views.
        scheduled.rebind(accountID: id)
        shared.accountID = id
        conv.resetForAccount(displayName: record.displayName, userID: record.userID)
        chats.resetForAccount()
        let freshBlocked = isDemo
            ? BlockedStore(defaults: nil)
            : BlockedStore(key: BlockedStore.key(for: id))
        blocked = freshBlocked
        chats = makeChats(accountID: id, blocked: freshBlocked)
        wireChats()
        pinnedMessages = PinnedMessageStore(
            defaults: storageDefaults, key: PinnedMessages.key(for: id),
            server: isDemo ? nil : LivePinnedServer())
        savedMessages = isDemo
            ? SavedMessageStore(defaults: nil)
            : SavedMessageStore(key: SavedMessages.key(for: id))
        // message §5: poll votes/closed state are device-local and keyed
        // (chat, message) only — never carry them into the next account.
        PollRegistry.resetForAccount()
        history = CallHistoryStore(defaults: storageDefaults, key: CallHistoryStore.key(for: id))
        wireHistory()
        meetingChat = makeMeetingChat(accountID: id)
        // A4: activity/badge state is per-account (adoptFeed merges must
        // never cross accounts); notes/file-search/contacts/shared rows
        // are dropped so the new account never paints the old one's.
        activity.resetForAccount(key: ActivityStore.key(for: id))
        // msg-b06/B12: the calendar store is retained across switches —
        // re-point it so the transition drops every in-flight read and
        // every account-owned row (weeks/details/attachments/options/
        // registrants/instances/categories/free-busy), then refresh for
        // the new mailbox. Same for approvals and action items: a
        // retained store is a reset, not a refresh.
        calWeek.accountID = id
        calWeek.refresh()
        approvals.resetForAccount()
        actionItems.invalidateForAccountChange()
        notes.resetForAccount(accountID: id)
        filePeople.clear()
        contacts.resetForAccount(pinKey: ContactsStore.pinKey(for: id))
        shared.resetForAccount()
        messageSearch.clear() // gap-g6g7: stale hits never cross accounts
        // Recents are per-account: rebind to the new account's keys so
        // one profile's searches never surface in another's palette.
        searchRecents = isDemo
            ? SearchRecentsStore(defaults: nil, accountID: id)
            : SearchRecentsStore(defaults: storageDefaults, accountID: id)
        // msg-s10c: card caches key entire raw messages (personal
        // content) — purge on account switch/removal too.
        AdaptiveCard.purgeCache()
        CardActions.purgeCache()
        copilot.newChat() // A4: the Copilot thread belongs to one account
        catchUp.invalidateForAccountChange() // A4/ai1: session + per-period texts are per-account
        catchUpDigest.resetForAccount() // A4: threads/entries are per-account
        catchUpFeedback.resetForAccount( // A4: dismissals reference chats
            key: CatchUpFeedbackStore.key(for: id))
        catchUpTagsLoading = false // A6: stale tag reads must not publish
        // (I9 replaced the Loaded bool with the per-user stamp below.)
        catchUpTagNames = []
        switchSearchIndex(to: id) // gap-g6g7: per-account offline index
        // review-sec4 S11: re-scope the unified sharing-link cache too
        // (`shared` is re-scoped above; a change drops cached links and
        // in-flight link tasks complete silently).
        unifiedFiles.accountID = id
        if !isDemo { conv.historyCache = .disk(for: id) } // histload
        // A5: close pop-outs, flush each store to the OUTGOING cache,
        // then repoint at the new account (never repoint populated
        // stores); meeting/file registries are keyed without accounts,
        // so they are dropped and rebuilt under the new owner.
        popouts.resetForAccount(accountID: id, historyCache: conv.historyCache)
        meetingPopouts.repoint(
            makeChat: {
                MeetingChatStore(
                    load: { MeetingChatStore.fileLoad(threadID: $0, for: id) },
                    save: { MeetingChatStore.fileSave(threadID: $0, messages: $1, for: id) },
                    delete: { MeetingChatStore.fileDelete(threadID: $0, for: id) })
            },
            makeRoster: { MeetingRosterStore() })
        meetingPopouts.resetForAccount(accountID: id)
        filePopouts.resetForAccount(accountID: id)
        // A6: pin every snapshotted VM to the new account BEFORE the
        // cache instances are swapped below — stale flights captured
        // the old (account, generation, cache) and must drop.
        recordings.resetForAccount(accountID: id)
        transcripts.resetForAccount(accountID: id)
        teams.resetForAccount(accountID: id)
        planner.resetForAccount(accountID: id)
        shifts.resetForAccount(accountID: id)
        if !isDemo { attachSectionCache(accountID: id) } // NOLOAD
        chats.restoreSnapshot() // new account's last-good chat list
        teams.restoreSnapshot() // NOLOAD: new account's last-good list
        presence.clear()
        meetings.resetForAccount() // A4: meetings + reminders are per-account
        // I9: per-user tag-load stamp resets here (names/loading flag
        // and digest/feedback slots reset in the A4 block above), so the
        // new account refetches for its own user.
        catchUpTagsLoadedUserID = nil
        catchUpTagsLoadedAt = nil
        catchUpDigest.setTagsError(nil)
        presenceSchedule.clearApplied() // e2-attention: drop applied state
        presenceTruth.clearSession() // top10-presence: drop lock/log/devices
        typing.clear()
        meeting.clear()
        unread.markAllRead()
        // gap-g1 switch handoff: arrivals accrued while this account was
        // inactive land in the live store, so the switch shows unread N.
        unread.ingestBackground(bgRollup.take(accountID: id))
        mentions.markAllRead()
        receipts.clear()
        readSync.reset() // chatsync: chains, queued views, holds follow the account
        ghost.clear() // f1-ghost: counters clear, toggles persist
        // S2: identity-bound sessions re-point at the new account (photo
        // token cache cleared, photo disk folder re-pointed, frame store
        // rebound to the account's own website data).
        GraphPhotoFetcher.invalidateAll()
        photos.resetForAccount(profile: id)
        teamsFrame.resetForAccount(id)
        // B01: verified transition — the window composition (accountKey,
        // rail, FrameHost, nav, subscriptions) rebinds on receipt, after
        // the domain stores above are rebuilt. Covers switch, add,
        // removal fallthrough, and the cold-launch restore path.
        NotificationCenter.default.post(
            name: .accountStoresDidReset, object: self,
            userInfo: ["accountID": id])
        Task {
            await RichMediaCache.shared.resetForAccount(id)
            await LinkPreviewCache.shared.resetForAccount()
        }
    }

    /// Switch stage 4: rebind the live gate VM to the new active profile
    /// and re-read status (pure read; `.signedIn` lands the quiet
    /// reload via authChanged). Runs for switch + remove-active
    /// fallthrough.
    private func repointAuthToActive() {
        guard let id = accounts.activeID else { return }
        switchingAccount = true
        auth.repoint(profile: id)
        Task { await auth.refreshStatus() }
    }

    /// Switch accounts (switcher menu). No-op in demo, for the active
    /// id, and for unknown ids. Returns false when no switch happened.
    /// Async: the core flip suspends on a worker instead of parking
    /// MainActor (review-acc1 A2).
    @discardableResult
    public func switchAccount(to id: String) async -> Bool {
        guard !isDemo else { return false }
        guard id != accounts.activeID else { return true }
        guard accounts.accounts.contains(where: { $0.id == id }) else { return false }
        return await accounts.switchTo(id)
    }

    /// Remove one account (Settings). The store runs drain → core
    /// sign-out → cache wipe; active removal falls through to the next
    /// account (or empties, which re-reads status → gate closes).
    /// Returns false when the removal didn't verify (record kept or
    /// fallthrough unconfirmed). Async: core calls suspend on a worker
    /// (review-acc1 A2).
    @discardableResult
    public func removeAccount(_ id: String) async -> Bool {
        guard !isDemo else { return false }
        return await accounts.removeAccount(id)
    }

    /// Finish an add-account sheet sign-in: resolve identity on the new
    /// profile, record + activate the account, re-stamp every store,
    /// and rebind the gate VM. Feed restarts via the quiet path.
    public func completePendingAdd(_ vm: AuthViewModel) {
        guard !isDemo else { return }
        Task {
            let profile = vm.profile
            let me = try? await Task.blocking {
                try RustCore.whoami(profile: profile)
            }.value
            let name: String
            if let display = me?.display_name, !display.isEmpty {
                name = display
            } else {
                name = "Account \(accounts.accounts.count + 1)"
            }
            feed.stop()
            guard await accounts.completeAdd(
                profile: profile, displayName: name,
                upn: me?.mail, userID: me?.id)
            else {
                // Surface the false result: the record is kept and the
                // profile left unconfirmed (retry from the account menu).
                Notifier.shared.postSystem(
                    title: "OstMac: couldn't add account",
                    body: "The new account's sign-in didn't verify. Try again.")
                return
            }
        removedAccountIDs.remove(profile)
            guard let record = accounts.accounts.first(where: { $0.id == profile })
            else { return }
            resetStoresForAccount(record)
            repointAuthToActive()
        }
    }

    /// Adopt the legacy single-account session after upgrade (or a fresh
    /// first sign-in): the default profile becomes the first account.
    private func adoptLegacyAccount() async {
        guard accounts.accounts.isEmpty else { return }
        let me = try? await Task.blocking { try RustCore.whoami() }.value
        let name: String
        if let display = me?.display_name, !display.isEmpty {
            name = display
        } else {
            name = "Account 1"
        }
        accounts.adoptLegacy(displayName: name, upn: me?.mail, userID: me?.id)
        accounts.refreshAll()
    }

    /// Post-switch reload without spinners: quiet list fetches (state
    /// only moves when rows land), presence + owner MRI re-resolve,
    /// background tab refreshes, then realtime resumes on the new
    /// profile (feed.start drains stale backlog silently).
    private func quietRefreshAfterSwitch() {
        // A6: the post-switch task captures the session it was started
        // for — a second switch (or sign-out) mid-reload must not start
        // the feed for a stale account, and every refresh below is
        // already VM-scoped (each VM drops superseded work itself).
        // msg-s2a: sign-out bumps the SESSION generation, not the
        // account one, so the feed gate checks both — plus signedIn and
        // shutDown — before restarting presence/feed/sweeps.
        let account = accountSessionID
        let gen = accountGeneration
        let session = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            await chats.loadQuietly()
            await teams.loadQuietly()
            guard account == accountSessionID, gen == accountGeneration,
                  session == sessionGeneration, signedIn == true, !shutDown else { return }
            startLivePresence()
            await presence.refreshOwn()
            resolveOwnerMRI()
            reminders.refresh()
            planner.refresh()
            approvals.refresh()
            recordings.refresh()
            transcripts.refresh()
            unifiedFiles.refresh()
            meetings.refresh()
            refreshCalendar()
            if shifts.selectedTeamID == nil {
                seedShifts()
            } else {
                shifts.refresh()
            }
            if !isDemo {
                guard account == accountSessionID, gen == accountGeneration,
                      session == sessionGeneration, signedIn == true, !shutDown else { return }
                feed.start()
            }
            refreshFeedStatus()
        }
    }

    public func startup() async {
        guard !started else { return }
        started = true
        suppressSinkOpen = true
        defer { suppressSinkOpen = false }
        coreVersion = RustCore.version()
        initCode = RustCore.initialize()
        Log.installCoreObserver() // NOLOAD: per-request network log
        if isDemo {
            signedIn = true // demo bypasses the gate (offline canned data)
        } else {
            // d1-accounts: relaunch restores the last-active profile
            // BEFORE the status read (gate + whoami follow it).
            // gap-g2: routed through the gate (records + serializes;
            // no window op can exist yet, but the record must be true).
            // review-acc1 A2: the restore is CHECKED — a failed flip
            // desynchronizes the gate (refuse everything), so startup
            // never repoints auth at an unconfirmed profile or reads
            // status on it. The flip suspends on a worker (never parks
            // MainActor on the gate).
            if let active = accounts.activeID {
                let gate = profileGate
                do {
                    _ = try await Task.blocking {
                        try gate.setActive(active) {
                            try RustCore.profileSet($0)
                        }
                    }.value
                } catch {
                    Log.launch.error(
                        "profile restore failed: \(String(describing: error), privacy: .public)")
                    signedIn = false
                    return
                }
                auth.repoint(profile: active)
            }
            await auth.refreshStatus()
            signedIn = auth.isSignedIn
            accounts.refreshAll()
            // A4: cold-launch directly into a nondefault account must
            // run the same store-rebuild path as a switch. Init already
            // constructed every per-account namespace from the restored
            // active ID, but only the rebuild pins the session token,
            // drops any legacy-keyed rows, and scopes the registries —
            // without it the first paint reads the previous install's
            // stores, not just the post-refresh screen.
            if let active = accounts.activeID,
               let record = accounts.accounts.first(where: { $0.id == active })
            {
                resetStoresForAccount(record)
            }
        }
        await openContentIfAllowed()
        // top10-menubar: launch timeline close + media-deferral proof.
        ColdStart.mark("startup.done")
        print("[coldstart] \(ColdStart.mediaInitReport())")
        fflush(stdout)
        if CommandLine.arguments.contains("--coldstart-quit") {
            // Proof hook: clean exit once the timeline lands (flushed).
            // Waits for the first chat open (join-ready) up to 30s —
            // the selection sink lands just after startup.done.
            Task {
                for _ in 0..<300 where !ColdStart.hasMarked("chat.first-open") {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                print("[coldstart] \(ColdStart.report().replacingOccurrences(of: "\n", with: " | "))")
                fflush(stdout)
                NSApp.terminate(nil)
            }
        }
    }

    /// Post-gate: chats + restore + feed + autosay. Runs once, only when
    /// demo or signed in. authChanged(.signedIn) retries after the gate
    /// opens, so a gated launch defers everything (no unsigned core calls
    /// beyond the read-only status check).
    private func openContentIfAllowed() async {
        guard !contentOpened, isDemo || auth.state.allowsContent else { return }
        contentOpened = true
        // A10: stale-session token. Every delayed continuation below
        // re-checks it, so a sign-out/shutdown/switch that lands
        // mid-launch parks the feed and sync instead of starting them.
        let gen = sessionGeneration
        let launchStart = DispatchTime.now().uptimeNanoseconds
        // NOLOAD: section loads run concurrently — none waits on
        // another. Critical first (paint from cache, then chats
        // revalidates behind the mark); teams → Shifts seed → Files
        // specs chain on their own; To Do + Planner in parallel;
        // recordings + transcripts (41.8s / 58.1s live) go to a
        // utility-QoS idle pass below.
        let teamsLoad = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.teams.load()
            Log.content("teams", ms: Log.ms(since: launchStart), cached: false)
            if !self.isDemo {
                guard gen == self.sessionGeneration, self.signedIn == true else { return }
                self.teamsSync.start()
                Task { await self.teams.refreshOwnership() }
            }
            // CHANNELMODBADGE (demo only): backfill moderation through
            // the existing read path so channel rows render the badge
            // from the demo fixtures (Shipping moderated, the rest not).
            // Live rows show the badge once moderation is known
            // (Manage/Edit sheet reads); unknown stays badge-free.
            if self.isDemo {
                for team in self.teams.teams {
                    for ch in team.channels {
                        await self.teams.refreshModeration(teamID: team.teamId, channelID: ch.channelId)
                    }
                }
            }
            // Shifts needs only the teams list (team picker + grid).
            self.seedShifts()
        }
        // LAUNCHPERF: usable paint comes from cache — resolve + open
        // before ANY network await, so content.open never waits on the
        // list fetch, authorization, or the realtime feed.
        var painted = paintCachedContent()
        if !painted {
            // No cache (first launch): the fresh list is the first
            // paint — then resolve against it.
            await chats.load()
            // msg-s2a: recheck the session after the await — a
            // sign-out/shutdown/switch that landed during the load
            // parks the tail below instead of starting the machine on
            // a stale session.
            guard gen == sessionGeneration, !shutDown else { return }
            Log.content("chats", ms: Log.ms(since: launchStart), cached: false)
            painted = paintCachedContent()
            if !painted {
                // List is up but nothing selected (no persisted id):
                // usable all the same — mark what the old code marked.
                ColdStart.mark("content.open")
            }
        }
        Task { @MainActor [weak self] in await self?.activity.refresh() }
        Task { @MainActor [weak self] in await self?.presence.pollOnce() } // 1:1 dots
        // Reminders work from cold launch without opening Calendar: the
        // meeting list loads in this second wave (never ahead of usable
        // paint), and the subscriber syncs the center behind it.
        Task { @MainActor [weak self] in self?.meetings.refresh() }
        // Second wave (after the chat list claims the core): To Do +
        // Planner in parallel, never blocking the restore below.
        Task { @MainActor [weak self] in
            guard let self else { return }
            async let todo: Void = self.reminders.load()
            async let plans: Void = self.planner.load()
            async let approvals: Void = self.approvals.load()
            _ = await (todo, plans, approvals)
            Log.content("todo+planner", ms: Log.ms(since: launchStart), cached: false)
        }
        // top10-files: unified Files surface. Demo seeds canned rows
        // offline; live fans out over recent chats + channels + drive
        // recents (specs capped in UnifiedFilesStore.specsFor) once the
        // teams list lands.
        if isDemo {
            unifiedFiles.showDemo(
                specs: DemoData.unifiedDemoSpecs, rows: DemoData.unifiedDemoRows())
            transfers.seedDemo(DemoData.transferDemoItems())
        } else {
            Task { @MainActor [weak self] in
                await teamsLoad.value
                guard let self else { return }
                let fileSpecs = UnifiedFilesStore.specsFor(chats: self.chats.chats, teams: self.teams.teams)
                self.unifiedFiles.load(
                    chats: fileSpecs.filter { $0.kind == .chat }.map { ($0.id, $0.name) },
                    channels: fileSpecs.filter { $0.kind == .channel }.map { ($0.id, $0.name, $0.teamID) })
            }
        }
        scheduleIdleLoads(launchStart: launchStart)
        // top10-menubar: the meeting list ALSO loads in the second wave
        // above (reminders from cold launch), and on first
        // Meetings-window open (that scene already refresh()es on
        // appear) — never ahead of usable paint on the launch path.
        if chats.state == .loaded {
            // Core's signed_in is aad-centric; a loaded list proves
            // working auth regardless.
            signedIn = true
        }
        // The 2s tick runs in demo too (d2-send: the scheduled queue and
        // the snooze sweep are client-side in both modes; the tick
        // publishes nothing while idle, so demo stays still). Starts
        // after the open above so launch catch-up delivers into the
        // open chat (own-bubble) instead of racing it.
        refreshFeedStatus()
        startStateTimer()
        // LAUNCHPERF: revalidation + live wiring run behind the usable
        // mark (content.open fired in the paint phase above), never
        // ahead of it.
        Task { @MainActor [weak self] in
            await self?.revalidateContent(launchStart: launchStart, refreshList: painted, gen: gen)
        }
    }

    /// LAUNCHPERF paint phase (sync, never touches network): resolve the
    /// launch selection against the current rows and open it. Returns true
    /// when content painted (rows resolved) and marks content.open; false
    /// on an empty or unresolvable list (first launch — the caller loads,
    /// then paints again). The selection sink opens the chat, so
    /// chat.first-open lands on the next main-actor hop.
    func paintCachedContent() -> Bool {
        // Restore once: several stores overwrite live rows on restore,
        // so the second paint (after the fresh list lands) resolves
        // only and never repaints stale snapshots over live data.
        if !paintRestored {
            paintRestored = true
            // NOLOAD: every section paints its last good snapshot
            // first (per-account disk cache), then revalidates behind
            // the rows.
            restoreSectionCaches()
        }
        guard !chats.chats.isEmpty else { return false }
        // Restore (om-demo-select): explicit --chat wins, else the last
        // selection — resolved against the loaded list, never blind. A
        // restored id absent from the list falls back to the first chat
        // (no direct open, no 404); demo threads never load outside the
        // demo flags.
        let action = SelectionRestore.resolve(
            explicit: preselectID, restored: persistedSelection,
            chats: chats.chats, isDemo: isDemo)
        if !isDemo, let stale = persistedSelection, DemoData.isDemoID(stale) {
            persistedSelection = nil // scrub pre-fix demo default
        }
        // A conversation the window already opened (route, Activity or
        // search jump) wins over the restored selection.
        switch action {
        case .select(let id) where openChatID == nil:
            chats.selectedChatID = id // sink opens it
        case .openDirect(let id) where openChatID == nil:
            open(chatID: id, chatName: preselectName)
        default:
            return false
        }
        ColdStart.mark("content.open") // top10-menubar: launch timeline
        return true
    }

    /// LAUNCHPERF revalidation: runs behind the usable mark. Revalidates
    /// the list (unless the paint phase already loaded it), re-resolves
    /// the selection only when nothing is open (a cached row that vanished
    /// server-side falls back to the fresh first chat), then wires the
    /// live subsystems (presence, notifs, feed, background polls) that the
    /// mark must never wait on.
    /// A10: `gen` is the session captured when this pass was
    /// scheduled — a sign-out/shutdown/switch since then parks the
    /// live wiring below instead of starting the feed post-sign-out.
    private func revalidateContent(launchStart: UInt64, refreshList: Bool, gen: UInt64) async {
        if refreshList {
            await chats.load()
            Log.content("chats", ms: Log.ms(since: launchStart), cached: false)
            if openChatID == nil {
                _ = paintCachedContent()
            }
        }
        guard gen == sessionGeneration, signedIn == true else { return }
        if !isDemo {
            startLivePresence() // own + people + 1:1 dots (unified presence)
            presence.refreshOwnSoon() // own dot; non-critical on failure
            setupNotifier() // om-rules: banners for filtered live events
            resolveOwnerMRI() // async; name backup covers the gap
            // review-acc1 A3: stamp the collect-time profile BEFORE
            // the MainActor hop — a switch landing during the hop must
            // not reattribute this event. The wire value is never
            // trusted (the poller stamps what it polled). `gate` is
            // captured here (Sendable) so the hop reads no MainActor
            // state off-thread.
            let gate = profileGate
            feed.subscribe { msg in
                let stamped = msg.stamped(accountID: gate.activeID)
                Task { @MainActor [weak self] in self?.handleRealtime(stamped) }
            }
            // B06: every other live hop carries its collection-time
            // owner too (the structs carry no account, so the arrival
            // id travels alongside). Handlers drop stale work before
            // the first side effect; foreign message events route to
            // the owning window graph instead of the active stores.
            feed.onResync { [weak self] in
                let arrival = gate.activeID
                Task { @MainActor [weak self] in self?.handleResync(arrivalAccount: arrival) }
            }
            feed.onCall { [weak self] ev in
                let arrival = gate.activeID
                Task { @MainActor [weak self] in
                    self?.handleCall(ev, arrivalAccount: arrival)
                    self?.noteCallHistory(ev, arrivalAccount: arrival)
                }
            }
            feed.onTyping { [weak self] ev in
                let arrival = gate.activeID
                Task { @MainActor [weak self] in self?.handleTyping(ev, arrivalAccount: arrival) }
            }
            feed.onRoster { [weak self] ev in
                let arrival = gate.activeID
                Task { @MainActor [weak self] in self?.handleRoster(ev, arrivalAccount: arrival) }
            }
            // TEAMSYNC: team/channel/thread tree changed elsewhere.
            feed.onThreadUpdate { [weak self] threads in
                let arrival = gate.activeID
                Task { @MainActor [weak self] in self?.handleThreadUpdate(threads, arrivalAccount: arrival) }
            }
            subscribeReadState(feed, gate: gate)
            // Single shared response delegate (routes both banner
            // families; installed after Notifier.setup so it wins).
            notifs.attach()
            // A10: the feed starts first; authorization is once per
            // launch and never blocks realtime on the permission
            // dialog.
            feed.start()
            requestNotifAuthOnce()
            // gap-g1: background sweep over inactive accounts (first
            // sweep seeds silently — no launch banner storm).
            startBackgroundPoll()
            startOpenChatPoll() // §106: open chat never waits on push alone
        }
        if let say = autoSay {
            if openChatID == nil, isDemo, let first = chats.chats.first {
                chats.selectedChatID = first.id
                open(chatID: first.id, chatName: first.name)
            }
            if openChatID != nil {
                conv.send(text: say)
            }
        }
    }

    /// NOLOAD: point every list section at one account's snapshots.
    private func attachSectionCache(accountID: String) {
        let cache = SectionCache.disk(for: accountID)
        chats.snapshots = cache
        teams.snapshots = cache
        reminders.snapshots = cache
        planner.snapshots = cache
        recordings.snapshots = cache
        transcripts.snapshots = cache
        unifiedFiles.snapshots = cache
        calWeek.snapshots = cache
        shifts.snapshots = cache
    }

    /// NOLOAD: paint every section's last good snapshot (launch). Demo
    /// stores carry no cache (no-ops). Shifts opens its cached week so
    /// the grid is up before the live teams list lands.
    private func restoreSectionCaches() {
        let start = DispatchTime.now().uptimeNanoseconds
        var restored: [String] = []
        if chats.restoreSnapshot() { restored.append("chats") }
        if teams.restoreSnapshot() { restored.append("teams") }
        if reminders.restoreSnapshot() { restored.append("todo") }
        if planner.restoreSnapshot() { restored.append("planner") }
        if recordings.restoreSnapshot() { restored.append("recordings") }
        if transcripts.restoreSnapshot() { restored.append("transcripts") }
        if unifiedFiles.restoreSnapshot() { restored.append("files") }
        if calWeek.restoreSnapshot() { restored.append("calendar") }
        if shifts.restoreSnapshot() {
            restored.append("shifts")
            if let id = shifts.selectedTeamID, shifts.hasCachedWeek {
                shifts.open(teamID: id)
            }
        }
        let ms = Log.ms(since: start)
        for section in restored {
            Log.content(section, ms: ms, cached: true)
        }
        ColdStart.mark("content.cached")
    }

    /// NOLOAD: rare/slow sections (recordings 41.8s, transcripts 58.1s
    /// live) + the launch prefetch run at utility QoS once the critical
    /// loads have claimed the core. Their panes show the snapshot (or a
    /// skeleton on the first-ever run) meanwhile.
    private func scheduleIdleLoads(launchStart: UInt64) {
        let delay: UInt64 = isDemo ? 0 : 2_000_000_000
        // msg-s2a: park the idle pass when the session moved on during
        // the sleep (sign-out/shutdown/switch must not restart loads).
        let session = sessionGeneration
        Task(priority: .utility) { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard let self, session == sessionGeneration,
                  signedIn == true, !shutDown else { return }
            async let rec: Void = self.recordings.load()
            async let tr: Void = self.transcripts.load()
            async let warm: Void = self.prefetchAtIdle()
            _ = await (rec, tr, warm)
            Log.content("idle-pass", ms: Log.ms(since: launchStart), cached: false)
        }
    }

    /// Launch/idle prefetch (bounded: three calendar weeks, sequential).
    /// Shifts this week ± 1 prefetches itself once its grid lands; To
    /// Do, Planner, Files and activity load in the launch waves; the
    /// apps catalog refreshes from its own cache at library init.
    private func prefetchAtIdle() async {
        guard !isDemo else { return }
        for offset in [0, 1, -1] {
            await calWeek.prefetchWeek(offset: offset)
        }
    }

    /// A10: stop every launch-machine loop (timers, sync, presence
    /// polling) and flush dirty index data to the account that owns
    /// it. Shared by shutdown and sign-out; safe to call twice.
    private func stopLaunchMachinery() {
        sessionGeneration &+= 1
        // msg-s2a: the coalesced sign-in refresh is owned work too.
        signedInRefreshTask?.cancel()
        signedInRefreshTask = nil
        stateTimer?.invalidate()
        stateTimer = nil
        bgTimer?.invalidate()
        bgTimer = nil
        openChatPollTimer?.invalidate()
        openChatPollTimer = nil
        // msg-s2a: the read poller is armed by startOpenChatPoll too —
        // leaving it alive restarts read traffic after sign-out/shutdown
        // and lets re-sign-in install a duplicate timer.
        readPollTimer?.invalidate()
        readPollTimer = nil
        if let focus = openChatFocusObserver {
            NotificationCenter.default.removeObserver(focus)
            openChatFocusObserver = nil
        }
        teamsSync.stop()
        presence.stopPolling()
        searchIndexRebuild.cancel()
        searchIndexSaveTask?.cancel()
        searchIndexSaveTask = nil
        searchIndexLoadTask?.cancel()
        searchIndexLoadTask = nil
        // Flush the dirty index to the account that wrote it (a pending
        // debounced save belongs to searchIndexAccountID, never to
        // whatever account loads next). Synchronous — termination (or
        // teardown) cannot await the debounced save — but skips clean
        // snapshots.
        if !isDemo {
            try? localSearch.flushDefault(for: searchIndexAccountID)
        }
        feed.stop()
    }

    /// A10: request notification authorization once per launch
    /// (fire-and-forget, so realtime startup never waits on the
    /// permission dialog).
    private func requestNotifAuthOnce() {
        guard !notifAuthRequested else { return }
        notifAuthRequested = true
        Task { _ = await Notifier.shared.requestAuthorization() }
    }

    /// A10: the 2s sweep tick, started once (launch or re-sign-in).
    private func startStateTimer() {
        guard stateTimer == nil else { return }
        stateTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
    }

    /// A10: remove every observer registered in init, by owning
    /// center. Idempotent.
    private func removeLaunchObservers() {
        for token in centerTokens {
            NotificationCenter.default.removeObserver(token)
        }
        centerTokens = []
        for token in workspaceTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceTokens = []
        let distributed = DistributedNotificationCenter.default()
        for token in distributedTokens {
            distributed.removeObserver(token)
        }
        distributedTokens = []
    }

    public func shutdown() {
        guard !shutDown else { return }
        shutDown = true
        // review-acc1 A3: latch before stopping — a window op
        // finishing afterwards must not restart the feed.
        feedHalted.set()
        stopLaunchMachinery()
        removeLaunchObservers()
    }

    /// Sidebar selection changed (nil = cleared).
    private func openSelected(_ id: String?) {
        guard let id else {
            openChatID = nil
            conv.close() // never show a dead thread behind the empty detail
            return
        }
        guard id != openChatID else {
            // Already open (direct --chat path): still republish so
            // selection-driven body reads (isGroup) refresh — there is
            // no chats forward anymore. Redundant sets only.
            objectWillChange.send()
            return
        }
        let name = chats.chat(id: id)?.name ?? preselectName
        open(chatID: id, chatName: name)
    }

    /// Teams browser: a channel opens as a conversation through the same
    /// path as chats (channel ids are conversation ids, ost TUI parity).
    public func openChannel(channelID id: String, channelName: String) {
        open(chatID: id, chatName: channelName)
    }

    // MARK: - Quick send (f1-composer)

    /// Post one quick message. Open target → the open ConversationStore
    /// (the optimistic own-bubble lands in the main-window timeline);
    /// off-screen target → direct core send (demo records locally).
    /// Never changes the selection, never refetches — zero-refresh.
    public func quickSend(targetID: String, targetName: String, text: String) {
        let body = CodeBlocks.sendBody(for: text)
        guard !body.isEmpty else { return }
        if QuickComposerRouting.sendThroughOpenStore(
            targetID: targetID, openChatID: conv.chatID)
        {
            conv.send(text: body)
            return
        }
        if isDemo {
            lastQuickSend = QuickSendRecord(
                targetID: targetID, targetName: targetName, text: body,
                failed: false, error: nil)
            return
        }
        // review-acc1 A1: bind the send to the initiation-time account —
        // a window flip-flop mid-send cannot move it (refuses on desync).
        // msg-b02 B04: via the ambient coordinator (feed pause inside
        // the claim, verified restoration + restart).
        let ambient = makeAmbientRunner()
        let acct = accounts.activeID
        Task {
            do {
                let (id, content) = (targetID, body)
                _ = try await Task.blocking {
                    try ambient.run(
                        { try SendPipeline.postVerified(chatID: id, text: content) },
                        accountID: acct)
                }.value
                self.lastQuickSend = QuickSendRecord(
                    targetID: targetID, targetName: targetName, text: body,
                    failed: false, error: nil)
            } catch {
                self.lastQuickSend = QuickSendRecord(
                    targetID: targetID, targetName: targetName, text: body,
                    failed: true, error: "\(error)")
            }
        }
    }

    /// Recents redial (om-call-history): re-place on the record's
    /// thread. No-op without a thread (incoming legs carry none) or
    /// while another call is active.
    public func redial(_ record: CallRecord) {
        let thread = record.thread.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !thread.isEmpty else { return }
        guard !(call.call?.isActive ?? false) else { return }
        call.place(threadID: thread)
    }

    /// Jump palette: chats route through the sidebar selection (keeps the
    /// list highlight in sync); channels/teams open directly by id.
    public func jump(chatID id: String, chatName: String) {
        if chats.chats.contains(where: { $0.id == id }) {
            chats.selectedChatID = id // sink opens it (or already open)
            if openChatID == nil { open(chatID: id, chatName: chatName) }
        } else {
            open(chatID: id, chatName: chatName)
        }
    }

    /// Message-hit jump (om-ja-search): open the hit's conversation, then
    /// land on the bubble. Already-open threads seek in place (no
    /// reload); other threads open with the seek armed (bounded
    /// page-back, then the timeline jumps).
    public func jumpToMessage(_ hit: SearchHit) {
        if hit.chatID == openChatID {
            conv.seek(messageID: hit.messageID)
            return
        }
        pendingSeek = (hit.chatID, hit.messageID)
        jump(chatID: hit.chatID, chatName: displayName(for: hit.chatID))
    }

    /// Channel-reply seek for Teams message links: the reply seeks in
    /// place when its channel conversation is already open, else arms
    /// the same pending seek the channel open consumes (never silent,
    /// never the wrong chat: a refused open leaves it armed for its own
    /// target, any other selection opens plainly).
    public func seekChannelReply(channelID: String, messageID: String) {
        let id = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        if conv.chatID == channelID {
            conv.seek(messageID: id)
        } else {
            pendingSeek = (channelID, id)
        }
    }

    /// Activity-row jump (e1-activity): open the row's chat, land on
    /// the message via the search funnel. Chat-only targets (missed
    /// calls) open without a seek; blank chat ids no-op (never conjure).
    public func jumpToActivity(_ target: ActivityTarget) {
        guard target.canJump else { return }
        guard let messageID = target.messageID else {
            jump(
                chatID: target.chatID,
                chatName: displayName(for: target.chatID))
            return
        }
        jumpToMessage(SearchHit(
            messageID: messageID, chatID: target.chatID,
            sender: "", timestamp: "", preview: ""))
    }

    /// Sidebar + channel name for one conversation id (hit subtitles and
    /// jump headers share it). Unknown ids fall back to the generic label.
    public func displayName(for chatID: String) -> String {
        chatNameOrNil(for: chatID) ?? "Conversation"
    }

    /// Channel context for saves (e2-saved): the team/channel ids
    /// behind one chat id (nil pair for plain chats and unknown ids).
    public func savedContext(for chatID: String) -> (teamID: String?, channelID: String?) {
        for team in teams.teams {
            if team.channels.contains(where: { $0.id == chatID }) {
                return (team.id, chatID)
            }
        }
        return (nil, nil)
    }

    /// Saved-row jump (e2-saved): the standard message-hit funnel
    /// (open the chat + seek the bubble).
    public func jumpToSaved(_ hit: SearchHit) {
        jumpToMessage(hit)
    }

    /// Name for one conversation id, nil when unknown (palette hit
    /// subtitles omit the chat rather than print the generic label).
    public func chatNameOrNil(for chatID: String) -> String? {
        if let name = chats.chat(id: chatID)?.name { return name }
        for team in teams.teams {
            if let ch = team.channels.first(where: { $0.id == chatID }) {
                return "\(team.name) > #\(ch.name)"
            }
        }
        return nil
    }

    /// Pop-out entry (e1-popout): register the chat and return the window
    /// value for `openWindow(value:)` (re-pop refocuses — the registry
    /// enforces one window per id). Nil for blank ids. Popping marks the
    /// chat read (open-chat parity for unread + Mentions).
    public func popOut(chatID: String) -> String? {
        let id = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        popouts.pop(chatID: id)
        unread.markRead(chatID: id) // open-chat parity: popped is visible
        mentions.markRead(chatID: id)
        return id
    }

    /// Pop-out window name: list/teams name, else the static demo name,
    /// else the id itself (--chat direct-open precedent for chats
    /// missing from the list). The demo fallback matches the main
    /// `open` path and covers windows opened before the list lands.
    public func popoutName(for chatID: String) -> String {
        chatNameOrNil(for: chatID)
            ?? (isDemo ? DemoData.name(for: chatID) : nil)
            ?? chatID
    }

    /// Open (once) a pop-out window's backing store: demo seeds canned
    /// messages, live loads through core. Cached per chat for the
    /// session — re-pop restores with no reload.
    public func openPopout(chatID: String) {
        let s = popouts.store(for: chatID)
        guard s.chatID != chatID else { return }
        // SPEC-AUDIT-2 P3-23 (R24): pop-outs skip `open(chatID:)`, so
        // the roster loads here too (same store schedule as the main
        // window; the pop-out shows no pinned tabs).
        if !ChannelTabsStore.isChannelID(chatID) {
            let roster = chatRoster
            Task { await roster.load(chatID: chatID) }
        }
        if isDemo {
            s.showDemo(
                chatID: chatID, chatName: popoutName(for: chatID),
                messages: DemoData.messages(for: chatID),
                failed: DemoData.failedIDs(for: chatID))
            notes.showDemo()
        } else {
            s.open(chatID: chatID, chatName: popoutName(for: chatID))
            // The pop-out's Shared/Notes tabs resolve to this chat (the
            // open is idempotent, so a pop-out scoped like the main
            // window never refetches).
            notes.open(groupID: teamID(forChannel: chatID))
        }
    }

    // MARK: - Meeting pop-outs (gap-g8)

    /// Pop a meeting: registers the key and returns the window value
    /// (re-pop refocuses — the registry enforces one window per key,
    /// and `openWindow(value:)` focuses the existing typed window).
    /// Nil for blank keys only.
    public func popOutMeeting(key: String, subject: String?) -> MeetingPopoutValue? {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return nil }
        meetingPopouts.pop(key: k, subject: subject)
        return MeetingPopoutValue(key: k)
    }

    /// Pop-out window name: pop-time subject, else the upcoming-row
    /// subject, else the live panel title (same thread), else the key
    /// itself (missing-from-list precedent).
    public func meetingPopoutName(for key: String) -> String {
        let cached = meetingPopouts.name(for: key)
        if cached != key { return cached }
        if let row = meetings.meetings.first(where: { $0.meetingId == key }) {
            return row.subject
        }
        if isDemo,
           let row = DemoData.meetings.first(where: { $0.meetingId == key })
        {
            return row.subject
        }
        if meetingChat.threadID == key { return meetingChat.headerTitle }
        return key
    }

    /// Open (once) a meeting pop-out's backing stores: demo seeds the
    /// canned thread + roster, live opens thread keys through core.
    /// D15: a calendar-id key resolves through the calendar row's own
    /// join link (`chatThreadID`) — verified metadata, never event
    /// arrival. Without a resolvable thread the window stays unbound.
    /// Cached per key for the session — re-pop restores with no reload.
    public func openMeetingPopout(key: String) {
        let chat = meetingPopouts.chatStore(for: key)
        let roster = meetingPopouts.rosterStore(for: key)
        if roster.meetingID == nil {
            // Attribute roster frames to this key (exact-match
            // fan-out; harmless when core's meeting id differs — the
            // key match still routes).
            roster.adopt([], meetingID: key)
        }
        if !isDemo, !MeetingSignal.isMeetingThread(key),
           let row = meetings.meetings.first(where: { $0.meetingId == key }),
           let thread = row.chatThreadID {
            meetingPopouts.bind(key: key, threadID: thread)
        }
        guard chat.threadID == nil else { return }
        if isDemo {
            chat.showDemo(
                threadID: MeetingSignal.isMeetingThread(key)
                    ? key : MeetingDemo.threadID,
                chatName: meetingPopoutName(for: key),
                messages: MeetingDemo.messages)
            chat.adoptIdentity(displayName: "Me")
            roster.seedDemo()
        } else if MeetingSignal.isMeetingThread(key) {
            chat.open(threadID: key, chatName: meetingPopoutName(for: key))
        }
    }

    // MARK: - File pop-outs (gap-g8)

    /// Pop a file: registers the snapshot and returns the window value
    /// (re-pop refocuses — the registry refuses the dup and the typed
    /// value focuses the existing window). Nil for blank file ids only.
    public func popOutFile(chatID: String, file: SharedFile) -> FilePopoutValue? {
        if let v = filePopouts.pop(chatID: chatID, file: file) { return v }
        let fileID = file.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fileID.isEmpty else { return nil }
        let chat = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        return FilePopoutValue(key: FilePopOutStore.key(chatID: chat, file: file))
    }

    /// Pop by composite key: rebuilds the snapshot
    /// from the live list or demo fixtures when the cache misses
    /// (restored windows), then returns the window value. Nil for
    /// blank keys or when no snapshot source resolves.
    public func popOutFileKey(_ key: String) -> FilePopoutValue? {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return nil }
        openFilePopout(key: k)
        guard filePopouts.entry(for: k) != nil else { return nil }
        return FilePopoutValue(key: k)
    }

    /// Open (once) a file pop-out's snapshot: the live Shared list
    /// wins when it shows the same chat, else demo fixtures resolve
    /// it (restored windows), else the pop-time snapshot stands —
    /// the preview never blanks under a refresh.
    public func openFilePopout(key: String) {
        let (chatID, driveID, fileID) = FilePopOutStore.split(key)
        guard !fileID.isEmpty else { return }
        /// A drive-qualified key resolves only to that drive's file (no
        /// cross-drive aliasing on restore); a legacy drive-less key
        /// keeps the old bare-id resolve.
        func match(_ f: SharedFile) -> Bool {
            guard f.id == fileID else { return false }
            return driveID.isEmpty || (f.drive_id ?? "") == driveID
        }
        if filePopouts.entry(for: key) == nil {
            let fresh: SharedFile?
            if shared.chatID == chatID, !chatID.isEmpty {
                fresh = shared.files.first(where: match)
            } else if isDemo {
                fresh = DemoData.sharedFiles(for: chatID).first(where: match)
            } else {
                fresh = nil
            }
            if let fresh {
                _ = filePopouts.pop(chatID: chatID, file: fresh)
                return
            }
        }
        if shared.chatID == chatID, !chatID.isEmpty {
            _ = filePopouts.refresh(chatID: chatID, files: shared.files)
        } else if isDemo {
            _ = filePopouts.refresh(
                chatID: chatID,
                files: DemoData.sharedFiles(for: chatID))
        }
    }

    // MARK: - Account windows (gap-g2)

    /// Single ambient-profile coordinator (msg-b02 B04): every op that
    /// may flip the global profile runs through a window-runner sharing
    /// this gate/feed/halt/flip — pause inside the claim, verified
    /// restoration, restart on verified restore even when the op failed,
    /// never after halt. Window graphs own instances over the same
    /// shared state; all ambient writes below use this instead of raw
    /// gate/RustCore so no path bypasses the feed transaction.
    private func makeAmbientRunner() -> AccountWindowRunner {
        AccountWindowRunner(
            gate: profileGate, feed: feed, halted: feedHalted,
            flip: { try RustCore.profileSet($0) }
        ) { [weak self] in
            Task { @MainActor [weak self] in self?.noteWindowOpResumed() }
        }
    }

    /// Build one window graph: per-profile list reads + stamped conv
    /// with the flip-flop runner. Demo runs the memory blocked store
    /// (never the real defaults — main-window reset parity).
    private func makeAccountGraph(for record: AccountRecord) -> AccountWindowGraph {
        let runner = AccountWindowRunner(
            gate: profileGate, feed: feed, halted: feedHalted,
            flip: { try RustCore.profileSet($0) }
        ) { [weak self] in
            Task { @MainActor [weak self] in self?.noteWindowOpResumed() }
        }
        let blocked = isDemo
            ? BlockedStore(defaults: nil)
            : BlockedStore(key: BlockedStore.key(for: record.id))
        let userPins = UserPinStore(
            defaults: storageDefaults, key: UserPinStore.key(for: record.id))
        let chats = ChatListViewModel(
            fetcher: { [id = record.id] in
                try RustCore.chats(limit: $0, profile: id)
            },
            pageFetcher: { [id = record.id] in
                try RustCore.chats(limit: 50, profile: id, pageLink: $0)
            },
            pins: userPins,
            blocked: blocked,
            folders: FolderStore(accountID: record.id))
        let graph = AccountWindowGraph(
            account: record, chats: chats, runner: runner)
        // R24: the graph's own account-bound roster loads from the
        // side selection funnel (never from a view `.task`, never
        // into the main window's roster).
        return graph
    }

    /// Side-by-side entry (switcher "Open in New Window"): register
    /// the account window and return the window value for
    /// `openWindow(value:)` (re-open refocuses — the registry
    /// enforces one window per id). Nil for blank/unknown ids.
    public func openAccountWindow(accountID: String) -> String? {
        let id = accountID.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        guard let record = accounts.accounts.first(where: { $0.id == id })
        else { return nil }
        if accountWindows.open(accountID: id, make: { makeAccountGraph(for: record) }),
           let graph = accountWindows.graph(for: id)
        {
            // Reconcile what arrived while the window was closed
            // (close drained this graph into the roll-up; take is
            // destructive, so refocus never double-counts).
            graph.unread.ingestBackground(bgRollup.take(accountID: id))
        }
        return id
    }

    /// Window closed: the graph's unread merges back into the
    /// background roll-up (a later switch still lands on unread N)
    /// and drains locally (never double-counted); the graph itself
    /// stays cached — re-open restores selection, bubbles, and pins
    /// with no reload.
    public func closeAccountWindow(accountID: String) {
        if let g = accountWindows.graph(for: accountID) {
            bgRollup.ingest(g.unread.counts, for: accountID)
            g.unread.markAllRead()
        }
        accountWindows.close(accountID: accountID)
    }

    /// Flip-flop gap-close (coalesced): the pause's silent drain may
    /// have swallowed live events, so re-fetch the open chat + list.
    /// Leading-edge 2s throttle across rapid window ops, with a
    /// trailing reconciliation when a second gap falls inside the
    /// throttle (review-acc1 A3 — a throttled gap is deferred, never
    /// dropped). Refuses while signed out (fail closed).
    private func noteWindowOpResumed() {
        // msg-s2a: a parked machine refuses (a delayed resync must not
        // restart work after sign-out/shutdown either).
        guard !shutDown, isDemo || signedIn == true else { return }
        let now = Date()
        guard now.timeIntervalSince(lastWindowResync) > 2 else {
            guard !pendingWindowResync else { return }
            pendingWindowResync = true
            let session = sessionGeneration
            let delay = max(
                0, 2 - now.timeIntervalSince(lastWindowResync))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, session == sessionGeneration,
                      !shutDown, isDemo || signedIn == true else {
                    self?.pendingWindowResync = false
                    return
                }
                self.pendingWindowResync = false
                self.lastWindowResync = Date()
                self.handleResync()
            }
            return
        }
        lastWindowResync = now
        handleResync()
    }

    /// Armed message seek (om-ja-search): `jumpToMessage` sets it with
    /// its target chat, `open` consumes it only when opening that chat —
    /// a pending seek never leaks into an unrelated selection. Scoped
    /// seeks survive refused opens (demo/blocked guards) until their own
    /// chat opens or a new jump supersedes them.
    private var pendingSeek: (chatID: String, messageID: String)?

    /// File-hit pick (om-jb-filesearch): open the SharePoint page in
    /// the default browser (https only; hits without a URL no-op).
    public func openSearchFile(_ file: SharedFile) {
        guard let raw = file.web_url, let url = URL(string: raw),
            url.scheme == "https",
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
            comps.host != nil
        else { return }
        TeamsLinkRouter.open(url)
    }

    /// Awaited 1:1 resolve (msg-s2b F1): the exact chat ID for `person`,
    /// or nil on failure (`newChatError` carries the reason). No
    /// navigation — callers navigate or dial the returned ID. Demo
    /// returns the canned thread (no core). Live creates (or re-opens)
    /// via core off-main, profile-bound: the create runs inside the
    /// ambient coordinator (gated flip + feed pause, msg-b02 B04) under
    /// the initiation-time account, never ambient RustCore on whatever
    /// profile happens to be up. A switch or generation change mid-create
    /// refuses instead of resolving onto the wrong account. A failed
    /// create reports via `newChatError` — never an unsolicited copy to
    /// the pasteboard.
    public func resolveOneToOneChatID(for person: TeamMember) async -> String? {
        guard let ref = PersonChat.userRef(for: person) else {
            newChatError = "No one to add."
            return nil
        }
        if isDemo { return PersonChat.demoChatID(for: person) }
        // msg-b02 B04: bind the create to the initiation-time account
        // through the ambient coordinator (gated flip + feed pause) —
        // never ambient RustCore on whatever profile happens to be up.
        let ambient = makeAmbientRunner()
        let acct = accounts.activeID
        let gen = accountGeneration
        let created: ChatCreateResponse? = try? await Task.blocking {
            try ambient.run(
                { try RustCore.chatCreateOneToOne(user: ref) },
                accountID: acct)
        }.value
        // A switch or generation change mid-create owns the UI now: the
        // resolved ID belongs to the initiation account, not the current
        // one — refuse instead of navigating the wrong account.
        guard accounts.activeID == acct, accountGeneration == gen else {
            newChatError = "The account changed while starting the chat."
            return nil
        }
        guard let chat = created?.chat else {
            newChatError = "Couldn't start the chat."
            return nil
        }
        return chat.chatId
    }

    /// Person-hit pick (om-lt5-person11): open the 1:1 chat with the
    /// picked person. Awaits `resolveOneToOneChatID` and jumps to the
    /// exact resolved ID — never a possibly-stale `openChatID`. Failures
    /// report via `newChatError`, never the pasteboard.
    public func openSearchPerson(_ person: TeamMember) {
        let name = person.displayName
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let id = await self.resolveOneToOneChatID(for: person) else { return }
            self.jump(chatID: id, chatName: name)
        }
    }

    /// Last contact-card quick message (demo records here instead of sending).
    public struct QuickMessageRecord: Equatable, Sendable {
        public let chatID: String
        public let text: String
    }
    @Published public private(set) var lastQuickMessage: QuickMessageRecord?

    /// Contact card "Send a quick message": post plain text to the 1:1
    /// chat with `person` without leaving the current view. Demo records
    /// it (never core); live creates or re-opens the 1:1 via core
    /// off-main, then uses the plain send path. Returns the chat id, nil
    /// on failure or empty text.
    public func sendQuickMessage(_ text: String, to person: TeamMember) async -> String? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let ref = PersonChat.userRef(for: person) else { return nil }
        if isDemo {
            let id = PersonChat.demoChatID(for: person)
            lastQuickMessage = QuickMessageRecord(chatID: id, text: body)
            return id
        }
        // §106: the 1:1 open in the main timeline takes the reconciled
        // bubble path (Sending… settles); otherwise one idempotent,
        // verified post (never a second copy on a lost answer).
        // review-acc1 A1: create + post both run inside the gate under
        // the initiation-time account (no window flip-flop can move
        // either onto another profile; desync refuses loudly).
        // msg-b02 B04: via the ambient coordinator (feed pause inside
        // the claim, verified restoration + restart).
        let ambient = makeAmbientRunner()
        let acct = accounts.activeID
        let created: String? = try? await Task.blocking {
            try ambient.run({
                try RustCore.chatCreateOneToOne(user: ref).chat.chatId
            }, accountID: acct)
        }.value
        guard let chat = created else { return nil }
        if conv.chatID == chat {
            conv.send(text: body)
        } else {
            do {
                _ = try await Task.blocking {
                    try ambient.run(
                        { try SendPipeline.postVerified(chatID: chat, text: body) },
                        accountID: acct)
                }.value
            } catch {
                return nil
            }
        }
        lastQuickMessage = QuickMessageRecord(chatID: chat, text: body)
        return chat
    }

    /// Pinned-channel store for one account key (core-b; local only, see
    /// PinnedChannels.swift). Demo = memory only, never the real key.
    public func pinnedChannelStore(accountKey: String) -> PinnedChannelStore {
        PinnedChannelStore(accountKey: accountKey, defaults: isDemo ? nil : .standard)
    }

    /// Live presence: the unified presence service, one batch per poll
    /// (Graph presence needs Presence.Read, which the Teams token lacks).
    /// Idempotent; demo never polls.
    private func startLivePresence() {
        guard !isDemo else { return }
        if presence.batchFetcher == nil {
            presence.batchFetcher = UnifiedPresence.liveBatch
            presence.ownIDProvider = { [weak self] in self?.ownUserID ?? UnifiedPresence.ownUserID() }
            presence.chatIDsProvider = { [weak self] in self?.chats.chats.map(\.chatId) ?? [] }
        }
        presence.startPolling()
    }

    /// Signed-in user's Graph id for id-based owner checks (core-a):
    /// active account id, else the learned owner MRI's object id. Demo
    /// is the canned `demo-u-me`. Nil until known (checks fail closed).
    public var ownUserID: String? {
        if isDemo { return "demo-u-me" }
        if let id = accounts.activeAccount?.userID, !id.isEmpty { return id }
        return resolvedOwnerMRI.flatMap(Mri.oid(from:))
    }

    /// New chat with one or more people (core-a G5). One person and no
    /// topic resolves the 1:1 via `resolveOneToOneChatID` (awaited,
    /// profile-bound) and opens that exact ID; two or more people, or
    /// any topic, create a group chat via core and open it. Demo opens
    /// an in-memory thread (no core, no real data). Returns the opened
    /// chat ID, or nil when nothing could be started (no user refs, or
    /// the create failed — `newChatError` carries the reason).
    @discardableResult
    public func openNewChat(people: [TeamMember], topic: String? = nil) async -> String? {
        let refs = GroupChat.userRefs(for: people)
        let cleanTopic = GroupChat.cleanTopic(topic)
        newChatError = nil
        guard !refs.isEmpty else {
            newChatError = "No one to add."
            return nil
        }
        // Reject (don't silently drop) a partial set: anyone picked
        // without a usable ref would otherwise vanish while a 1:1 opens
        // with whoever was left.
        let unresolvable = people.filter { PersonChat.userRef(for: $0) == nil }.count
        guard unresolvable == 0 else {
            newChatError = "Couldn't start the chat: \(unresolvable == 1 ? "1 person has" : "\(unresolvable) people have") no usable address."
            return nil
        }
        if refs.count == 1, cleanTopic == nil, let person = people.first(where: { PersonChat.userRef(for: $0) != nil }) {
            guard let id = await resolveOneToOneChatID(for: person) else { return nil }
            jump(chatID: id, chatName: person.displayName)
            return id
        }
        // Externchat: outside accounts are 1:1-only (federated group
        // create is out of scope — the core 1:1 path carries the MRI).
        if people.contains(where: { $0.isExternal }) {
            newChatError = "External contacts can only be messaged 1:1."
            return nil
        }
        let name = cleanTopic ?? GroupChat.defaultName(for: people)
        if isDemo {
            let id = GroupChat.demoChatID(refs: refs, topic: cleanTopic)
            jump(chatID: id, chatName: name)
            return id
        }
        // msg-b02 B04: group create binds the initiation-time account
        // through the ambient coordinator (gated flip + feed pause).
        let ambient = makeAmbientRunner()
        let acct = accounts.activeID
        do {
            let created = try await Task.blocking {
                try ambient.run(
                    { try RustCore.chatCreateGroup(users: refs, topic: cleanTopic) },
                    accountID: acct)
            }.value
            jump(chatID: created.chat.chatId, chatName: created.chat.name.isEmpty ? name : created.chat.name)
            return created.chat.chatId
        } catch {
            newChatError = "Couldn't start the group chat: \(error)"
            return nil
        }
    }

    /// Last `openNewChat` failure (nil after success or a new attempt).
    @Published public private(set) var newChatError: String?

    /// Create-chat-then-call (core-c; New Call with people who have no
    /// chat yet): resolve or create the chat for `people` (one person →
    /// their 1:1, two or more → a new group chat; `CallTargetResolver`),
    /// then place a live call on it (`call.placeLive`, every member
    /// rings). `willPlace` runs on the main actor with the resolved target
    /// just before dialing, so the host can present the call (e.g.
    /// `beginCall(.person(name:thread:))`); returning false aborts without
    /// dialing. Refuses while a call runs. Demo resolves in-memory ids and
    /// dials the demo call slot. Nil on failure (`startCallError`) or abort.
    @discardableResult
    public func startCall(
        with people: [TeamMember],
        willPlace: ((CallTarget) -> Bool)? = nil
    ) async -> CallTarget? {
        startCallError = nil
        if call.call?.isActive == true {
            startCallError = "A call is already in progress."
            return nil
        }
        let target: CallTarget
        do {
            let resolved = try await CallTargetResolver.resolveReporting(people: people, demo: isDemo)
            guard resolved.dropped.isEmpty else {
                let n = resolved.dropped.count
                startCallError = "Couldn't start the call: \(n == 1 ? "1 person has" : "\(n) people have") no usable address."
                return nil
            }
            target = resolved.target
        } catch CallTargetResolver.Failure.noOne {
            startCallError = "No one to call."
            return nil
        } catch {
            startCallError = "Couldn't start the call: \(error)"
            return nil
        }
        // The create may have raced another call start.
        if call.call?.isActive == true {
            startCallError = "A call is already in progress."
            return nil
        }
        if let willPlace, !willPlace(target) { return nil }
        call.placeLive(threadID: target.threadID)
        return target
    }

    /// Last `startCall(with:)` failure (nil after success or a new attempt).
    @Published public private(set) var startCallError: String?

    private func open(chatID id: String, chatName: String?) {
        // Demo threads never load outside the demo flags (a stale
        // demo-react default 404d the installed build); demo
        // selections never reach shared defaults either.
        guard isDemo || !DemoData.isDemoID(id) else { return }
        // Blocked threads never open (jump/direct paths fail closed).
        guard !blocked.isBlocked(chatID: id) else { return }
        // D6: consume the armed seek only when its target chat actually
        // opens. A refused open leaves it armed (it still belongs to
        // that chat); any other selection opens plainly. Scoping (not
        // clearing) is what keeps a stale seek out of the next open.
        let seek: String? = {
            guard let p = pendingSeek, p.chatID == id else { return nil }
            pendingSeek = nil
            return p.messageID
        }()
        openChatID = id
        // top10-menubar: join-ready = first chat open (one-shot).
        if !ColdStart.hasMarked("chat.first-open") {
            ColdStart.mark("chat.first-open")
        }
        if SelectionRestore.shouldPersist(chatID: id) {
            persistedSelection = id
        }
        unread.markRead(chatID: id) // om-notifbadge + om-markunread: opening marks read (counts + horizon override)
        mentions.markRead(chatID: id) // om-mentions: opening clears the flag
        activity.markChatReviewed(chatID: id) // e1-activity: opening reviews the feed rows
        if isDemo {
            // om-receipts: demo peers read through the tail (offline Seen).
            if let last = DemoData.messages(for: id).last {
                receipts.adopt(threadID: id, peers: ["demo-peer": last.id])
                receipts.noteSent(chatID: id, messageID: last.id)
            }
            let name = chatName ?? DemoData.name(for: id) ?? "Conversation"
            conv.showDemo(
                chatID: id, chatName: name, messages: DemoData.messages(for: id),
                failed: DemoData.failedIDs(for: id))
            // Message-hit jump (om-ja-search): demo threads load
            // synchronously, so the seek lands in-memory (no paging).
            if let seek { conv.seek(messageID: seek) }
            notes.showDemo()
            shared.showDemo(chatID: id, files: DemoData.sharedFiles(for: id))
        } else {
            conv.open(chatID: id, chatName: chatName, seekMessageID: seek)
            openChatPoller.noteActivity() // §106: fresh chat polls fast
            // Notes scope: channels read the team (M365 group) notebook;
            // plain chats read the user's own OneNote (no shared notebook).
            notes.open(groupID: teamID(forChannel: id))
            // om-fix-tabs: prefetch Shared on open (cached rows make the
            // tab switch instant); the store skips when already current.
            if shared.chatID != id {
                shared.open(chatID: id)
            }
            // om-receipts: peer positions for Seen state (no list refresh).
            receipts.refresh(threadID: id)
            // §84: Teams' own pins join the strip (off-main; applied
            // only when they change the thread's pins).
            let pins = pinnedMessages
            Task { await pins.refreshFromServer(chatID: id) }
        }
        // SPEC-AUDIT-2 P3-23 (R24): conversation support stores load
        // from the selection funnel, never from a view `.task`.
        // Channels skip (their members/tabs ride the team selection).
        // Presence follows through the roster's store hook.
        if !ChannelTabsStore.isChannelID(id) {
            let tabs = chatTabs
            let roster = chatRoster
            let demo = isDemo
            // Separate tasks: tabs and roster fetch concurrently, as
            // the two view `.task`s they replace did.
            let tabOwner = demo ? nil : accounts.activeID
            Task { await tabs.load(chatID: id, demo: demo, accountID: tabOwner) }
            Task { await roster.load(chatID: id) }
        }
        // d2-send: opening a chat delivers its past-due queue items into
        // it (own-bubbles); claim-then-send keeps this idempotent with
        // the tick.
        fireScheduled()
    }

    /// Team id owning a channel id, or nil for plain chats/unknown ids.
    public func teamID(forChannel channelID: String) -> String? {
        teams.teams.first(where: { team in
            team.channels.contains(where: { $0.id == channelID })
        })?.teamId
    }

    /// One live event: count it, refresh the list row (all chats),
    /// route the bubble to the open chat only. 1:1 chats also learn
    /// the mate's sender MRI for live presence dots (own messages
    /// and group chats skipped — same sender==name identity rule as
    /// ConversationStore).
    /// One typing event: count it, refresh that sender's per-thread
    /// timeout. Never touches the chat list (no refresh — the timeline
    /// row is the only surface); own typing echoes are skipped.
    /// B06: drops stale work collected for another account (switch /
    /// sign-out during the hop) before the first side effect.
    private func handleTyping(_ ev: TypingEvent, arrivalAccount: String? = nil) {
        guard Self.shouldHandleArrival(
            arrival: arrivalAccount, active: accounts.activeID, session: accountSessionID,
            signedIn: signedIn == true, shutDown: shutDown,
            desync: profileGate.isDesynchronized, isDemo: isDemo) else { return }
        feedTyping += 1
        if ev.sender != conv.ownDisplayName {
            typing.ingest(ev)
        }
    }

    /// One roster snapshot: count it, upsert the row in place. Never
    /// touches the chat list (no refresh — the roster is the only
    /// surface); own rows are kept (self is a participant too).
    /// B06: same stale guard as typing (no cross-account roster).
    private func handleRoster(_ ev: MeetingRosterEvent, arrivalAccount: String? = nil) {
        guard Self.shouldHandleArrival(
            arrival: arrivalAccount, active: accounts.activeID, session: accountSessionID,
            signedIn: signedIn == true, shutDown: shutDown,
            desync: profileGate.isDesynchronized, isDemo: isDemo) else { return }
        feedRoster += 1
        meeting.ingest(ev)
        // gap-g8: popped meetings take their own roster frames.
        _ = meetingPopouts.ingest(roster: ev)
    }

    /// Call events land in the call slot; a remote end also closes the
    /// meeting (the thread stays persisted, roster speaking clears).
    /// B06: stale call frames never touch the new account's slot.
    private func handleCall(_ ev: CallEvent, arrivalAccount: String? = nil) {
        guard Self.shouldHandleArrival(
            arrival: arrivalAccount, active: accounts.activeID, session: accountSessionID,
            signedIn: signedIn == true, shutDown: shutDown,
            desync: profileGate.isDesynchronized, isDemo: isDemo) else { return }
        call.ingest(ev)
        if ev.kind == "end" || ev.kind == "rejected" {
            // V2: a stale terminal for another call must not end the
            // current meeting (ingest already ignored the phase move).
            if let cur = call.call?.id, !ev.callID.isEmpty, ev.callID != cur { return }
            meetingChat.endMeeting()
            meeting.noteMeetingEnded()
        }
    }

    /// Per-account call-history write for one live call frame (B06:
    /// same stale guard as the slot — never lands in the wrong
    /// account's history).
    private func noteCallHistory(_ ev: CallEvent, arrivalAccount: String? = nil) {
        guard Self.shouldHandleArrival(
            arrival: arrivalAccount, active: accounts.activeID, session: accountSessionID,
            signedIn: signedIn == true, shutDown: shutDown,
            desync: profileGate.isDesynchronized, isDemo: isDemo) else { return }
        history.noteEvent(ev)
    }

    // MARK: - Offline search index (gap-g6g7)

    /// Index one history batch (conv.onHistory: open/seek/loadMore/demo).
    /// Awaits the in-flight index load first (launch/switch swap-in
    /// must not wipe just-indexed docs). Carries the chat's channel
    /// scope so indexed docs and rebuild mirrors keep their
    /// team/channel coordinates (scope-less writes used to file every
    /// channel thread as a plain chat).
    private func indexHistory(chatID: String, messages: [ChatMessage]) async {
        await searchIndexLoadTask?.value
        guard !messages.isEmpty else { return }
        let scope = savedContext(for: chatID)
        localSearch.index(chatID: chatID, teamID: scope.teamID, channelID: scope.channelID, messages: messages)
        searchIndexRebuild.noteIndexed(
            chatID: chatID, teamID: scope.teamID, channelID: scope.channelID, messages: messages)
        searchIndexDocs = localSearch.docCount
        searchIndexError = nil
        scheduleSearchIndexSave()
    }

    /// Drop one doc after a confirmed delete (conv.onDelete). Awaits
    /// the in-flight index load first (same swap-in race as indexing).
    private func dropIndexed(chatID: String, messageID: String) async {
        await searchIndexLoadTask?.value
        localSearch.remove(chatID: chatID, messageID: messageID)
        searchIndexRebuild.noteRemoved(chatID: chatID, messageID: messageID)
        searchIndexDocs = localSearch.docCount
        scheduleSearchIndexSave()
    }

    /// Settings ▸ Advanced ▸ Rebuild Offline Index: re-index every chat
    /// and channel stored on this Mac (the index's own docs; the open
    /// conversation's loaded messages win over their stored copies) in a
    /// background pass, then swap the fresh index in and save it. Search
    /// answers from the old index until then; cancel (quit, account
    /// switch) leaves it untouched. No-op in demo.
    public func rebuildSearchIndex() {
        guard !isDemo else { return }
        var threads = localSearch.cachedThreads()
        if let id = conv.chatID, !conv.messages.isEmpty {
            let open = Set(conv.messages.map(\.id))
            if let i = threads.firstIndex(where: { $0.chatID == id }) {
                threads[i].messages = threads[i].messages.filter { !open.contains($0.id) } + conv.messages
            } else {
                threads.append(.init(chatID: id, messages: conv.messages))
            }
        }
        let accountID = searchIndexAccountID
        searchIndexRebuild.start(threads: threads) { [weak self] fresh in
            guard let self, self.searchIndexAccountID == accountID,
                  !self.removedAccountIDs.contains(accountID)
            else { return .cancelled }
            self.searchIndexSaveTask?.cancel()
            self.searchIndexSaveTask = nil
            self.localSearch.adopt(fresh)
            self.searchIndexDocs = self.localSearch.docCount
            do {
                try await self.localSearch.saveDefault(for: accountID)
                self.searchIndexError = nil
                return .finished(docs: self.searchIndexDocs)
            } catch {
                self.searchIndexError = "index save: \(error)"
                return .failed("\(error)")
            }
        }
    }

    /// Settings ▸ Advanced ▸ Reset Caches: the media cache (memory and
    /// this account's files) plus chat + section snapshots. No-op in demo.
    public func resetCaches() async {
        guard !isDemo else { return }
        await RichMediaCache.shared.removeAll()
        conv.historyCache?.removeAll() // histload chat snapshots
        chats.snapshots?.removeAll() // NOLOAD section snapshots (chat list included)
    }

    /// Debounced OMIX persist (2s quiet window; cancels superseded).
    private func scheduleSearchIndexSave() {
        guard !isDemo else { return }
        searchIndexSaveTask?.cancel()
        let accountID = searchIndexAccountID
        searchIndexSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            do {
                try await self?.localSearch.saveDefault(for: accountID)
            } catch {
                self?.searchIndexError = "index save: \(error)"
            }
        }
    }

    /// Flush the old account's index, then point the store at the new
    /// account's file (empty when the account never indexed). The load
    /// runs off-main; batches indexed while it is in flight await it.
    private func switchSearchIndex(to accountID: String) {
        searchIndexRebuild.cancel()
        searchIndexSaveTask?.cancel()
        searchIndexSaveTask = nil
        searchIndexLoadTask?.cancel()
        // A removed account's file was just deleted: flushing the
        // in-memory copy back would resurrect it. Consume the marker.
        // The flush is synchronous (the account is leaving now) but
        // skips clean snapshots.
        if removedAccountIDs.remove(searchIndexAccountID) == nil {
            do {
                try localSearch.flushDefault(for: searchIndexAccountID)
            } catch {
                searchIndexError = "index save: \(error)"
            }
        }
        searchIndexAccountID = accountID
        localSearch.removeAll()
        searchIndexDocs = localSearch.docCount
        searchIndexLoadTask = Task { @MainActor [weak self] in
            do {
                try await self?.localSearch.loadDefault(for: accountID)
                guard let self, accountID == self.searchIndexAccountID else { return }
                self.localSearch.removeFixtureDocs() // DEMOLEAK: stale demo docs
                self.searchIndexError = nil
                self.searchIndexDocs = self.localSearch.docCount
            } catch {
                guard let self, accountID == self.searchIndexAccountID else { return }
                self.searchIndexError = "index load: \(error)"
                self.searchIndexDocs = self.localSearch.docCount
            }
        }
    }

    /// System-stream check (48:notifications): the activity feed owns
    /// these — a system notification is not a chat message, so it
    /// never reaches chat ingest, offline indexing, digest, unread
    /// or banners.
    nonisolated static func isSystemStream(_ msg: RealtimeMessage) -> Bool {
        msg.chatID == ActivityFeed.conversationID
    }

    private func handleRealtime(_ msg: RealtimeMessage) {
        feedEvents += 1
        // review-acc1 A2: refuse live feed reads while the profile is
        // unconfirmed (the event's collection-time stamp may name a
        // profile the core is no longer on). The restore path's quiet
        // reload covers the gap.
        guard !profileGate.isDesynchronized else {
            feedDesyncDropped += 1
            return
        }
        // B06: enforce the collection-time stamp before the first side
        // effect. Signed-out/shut-down never publishes; foreign events
        // (switch during the hop) route to the owning window graph only
        // — never the active list/index/digest/notify path. Nil stamps
        // stay back-compat (active account). Demo keeps existing
        // behavior (no account to guard). Production uses the pure
        // helper (covered by MsgB03RegressionTests) so tests and live
        // share one predicate.
        if !isDemo {
            let ok = Self.shouldHandleRealtimeMessage(
                msgOwner: msg.accountID, active: accounts.activeID,
                session: accountSessionID, signedIn: signedIn == true,
                shutDown: shutDown, desync: false, isDemo: false)
            if !ok {
                if let owner = msg.accountID, !owner.isEmpty,
                   signedIn == true, !shutDown {
                    // Stale for the active account: owning window takes it
                    // (list + open bubble) with no unread/banner accrual
                    // here — the background sweep banners the inactive
                    // account with its own rules snapshot + account naming.
                    _ = accountWindows.ingest(
                        msg, decision: .skip(reason: "foreign-account"),
                        activeID: accounts.activeID)
                }
                return
            }
        }
        refreshFeedStatus()
        // System stream: the feed refresh above owns it. Return
        // before the chat path.
        if Self.isSystemStream(msg) {
            Task { @MainActor [weak self] in await self?.activity.refresh() }
            return
        }
        // TEAMSYNC: a post in a channel the tree doesn't know means a
        // channel was added (or a team joined) elsewhere.
        if ChannelTabsStore.isChannelID(msg.chatID),
           !teams.teams.contains(where: { $0.channels.contains { $0.channelId == msg.chatID } }) {
            teamsSync.kick()
        }
        // om-leave-block: blocked senders skip everything (list, typing,
        // unread, mentions, banners) — counted as a skip in Diagnostics.
        // Unknown threads fail closed (read as group: id match only), so
        // a new thread from a namesake never matches by bare name — only
        // the exact thread or a stored mate id blocks it.
        let threadGroup = chats.chat(id: msg.chatID)?.is_group ?? true
        if blocked.isBlocked(chatID: msg.chatID, senderName: msg.sender, senderID: msg.senderID,
                             isGroup: threadGroup) {
            notifSkipped += 1
            notifLastReason = "blocked-user"
            return
        }
        typing.noteMessage(
            chatID: msg.chatID, sender: msg.sender, senderID: msg.senderID)
        chats.ingest(realtime: msg)
        // gap-g6g7: realtime → offline index (edits re-index onto the
        // same doc; reaction-only events carry no text — never index
        // an empty body over real content).
        if !msg.text.isEmpty {
            // Indexed off the hot path (awaits any in-flight load, then
            // indexes + debounces the save without blocking ingest).
            let chatID = msg.chatID, batch = [msg.asChatMessage]
            Task { @MainActor [weak self] in
                await self?.indexHistory(chatID: chatID, messages: batch)
            }
            // AICATCH: mentions flag now; the summary follows per mode.
            catchUpDigest.ingest(chatID: msg.chatID, chatName: displayName(for: msg.chatID),
                                 messages: [msg.asChatMessage])
        }
        // om-nc-delivery: the rules decision below owns the single banner
        // (maybeNotify); no second post here — one event, one banner max.
        // om-quiet-hours: snapshot quiet ONCE per event; the banner path
        // below obeys it (banners/sounds drop; unread pauses too —
        // quiet-hours skips never accrue). e2-attention: Focus-quiet
        // folds into the same snapshot (identical semantics, same reason).
        let quiet = localQuietNow
        if let mri = msg.senderID,
           msg.sender != conv.ownDisplayName,
           chats.chat(id: msg.chatID)?.is_group == false
        {
            Task { await presence.refreshChatPeerMri(chatID: msg.chatID, mri: mri) }
        }
        // om-rules + om-notifbadge + om-mention-alerts: ONE rules decision
        // per event (presence-DND, then local quiet, then mute-with-
        // breakthrough) drives the banner (all chats, open one included
        // — TN parity), the unread counts (skips and the open chat never
        // accrue), and the alert stats. Quiet ALSO gates the banner path
        // below (defense in depth + suppressed counting).
        let chatName = chats.chat(id: msg.chatID)?.name ?? ""
        let decision = rulesDecision(for: msg, chatName: chatName)
        noteAlertStats(decision: decision)
        switch decision {
        case .notify(let reason):
            notifLastReason = reason
            let posted: Bool
            // C6 priority access: priority chats banner THROUGH the
            // local quiet snapshot (the rules decision above already
            // broke them through DND/quiet in the filter; the banner
            // path below must not re-suppress them).
            if quiet, !rules.config.priorityChatIDs.contains(msg.chatID) {
                noteSuppressedIfWarranted(msg, chatName: chatName, decision: decision)
                posted = false
            } else {
                // B06: bind the live banner to the stamped identity (nil
                // stamps resolve to active inside Notifier; explicit ids
                // survive a switch between decision and post).
                posted = maybeNotify(
                    msg, chatName: chatName, decision: decision,
                    mutedChatIDs: rules.config.mutedChatIDs,
                    accountID: msg.accountID ?? accounts.activeID)
            }
            // Posted-count counts posts, not decisions: a suppressed
            // or gated .notify never increments.
            if posted { notifPosted += 1 }
        case .skip(let reason):
            notifSkipped += 1
            notifLastReason = reason
        }
        // e1-popout: popped chats count as open (no unread/mention
        // accrual while visible); banners below still fire for them.
        let visible = popouts.visibleChatIDs(open: openChatID)
        unread.ingest(
            decision: decision, chatID: msg.chatID, openChatID: openChatID,
            visibleChatIDs: visible, messageAt: ChatListFormat.parse(msg.time))
        mentions.ingest(
            realtime: msg, ownName: conv.ownDisplayName,
            ownerMRI: resolvedOwnerMRI, openChatID: openChatID,
            visibleChatIDs: visible)
        // e1-activity: mentions/replies land in the feed (same gates as
        // the MentionStore flags, plus channel blasts + quote replies).
        activity.ingest(
            realtime: msg, ownName: conv.ownDisplayName,
            ownerMRI: resolvedOwnerMRI, openChatID: openChatID,
            chatName: chatName, visibleChatIDs: visible)
        // e1-activity: reaction totals ride in for the count-delta
        // heuristic. Ownership resolves only for loaded open-chat
        // bubbles (unknown ownership baselines without emitting); the
        // pre-ingest bubble seeds the baseline so the delta is exact.
        if let r = msg.reactions {
            let targetID = msg.isEdit ? (msg.editedID ?? msg.msgId) : msg.msgId
            var own: Bool?
            if msg.isFor(chatID: openChatID),
               let bubble = conv.messages.first(where: { $0.id == targetID })
            {
                activity.seedBaseline(
                    chatID: msg.chatID, messageID: targetID,
                    total: bubble.reactions.reduce(0) { $0 + $1.count })
                own = bubble.isOwn
            }
            activity.noteReaction(
                chatID: msg.chatID, messageID: targetID, reactions: r,
                chatName: chatName, isOwnMessage: own)
        }
        // (Banner posting moved up next to the rules decision: the
        // posted-count increments only when a banner actually posts.)
        // om-meet-chat: meeting-thread events adopt the meeting panel
        // (any meeting thread, not just the open chat). The panel owns
        // its thread; the chat list is untouched by this path.
        meetingChat.ingestIfMeeting(realtime: msg)
        // e1-popout: the main timeline takes its chat; every popped chat
        // takes its own — the main selection never moves for pop-out
        // traffic, and popped threads refresh Seen like open ones.
        let seenWorthy = !msg.isEdit && !msg.text.isEmpty
        if msg.isFor(chatID: openChatID) {
            openChatPoller.noteActivity() // §106
            conv.ingest(realtime: msg)
            // om-receipts: a peer reply implies they read through our tail;
            // refresh Seen state (no list refresh — receipts only).
            if seenWorthy {
                receipts.refresh(threadID: msg.chatID)
            }
        }
        if popouts.ingest(realtime: msg), seenWorthy {
            receipts.refresh(threadID: msg.chatID)
        }
        // gap-g8: every popped meeting takes its own thread — the main
        // panel and the main selection never move for pop-out traffic.
        if meetingPopouts.ingest(realtime: msg), seenWorthy {
            receipts.refresh(threadID: msg.chatID)
        }
        // gap-g2 fan-out (live leg): a window open on the event's
        // account takes it too (live events stamp nil = active; the
        // registry resolves that). Same decision — never re-decided.
        _ = accountWindows.ingest(
            msg, decision: decision, activeID: accounts.activeID)
    }

    /// Owner MRI for live-event matching: configured value wins, else
    /// the Graph-learned one (nil until it lands — the display-name
    /// backup covers the gap). Shared by the rules decision and the
    /// mention tracker so both gates see the same identity.
    private var resolvedOwnerMRI: String? {
        rules.config.owner.mri.isEmpty ? ownerMRI : rules.config.owner.mri
    }

    /// Local quiet snapshot (e2-attention): schedule/DND-quiet OR
    /// Focus-quiet — identical semantics downstream (same snapshot fed
    /// to the banner gate and the rules quiet gate, same reason).
    private var localQuietNow: Bool {
        quietHours.isQuietNow || focusSync.quietNow
    }

    /// Reclassify pre-existing unread across one muted-set flip
    /// (localnotif): newly muted chats leave the dock total at once,
    /// newly unmuted ones return to it. Rows keep their own badge
    /// either way (D19: the row still bolds, only the dock moves).
    private func reconcileMutedUnread(_ mutes: Set<String>) {
        let newlyMuted = mutes.subtracting(lastMutedIDs)
        let newlyUnmuted = lastMutedIDs.subtracting(mutes)
        lastMutedIDs = mutes
        for id in newlyMuted { unread.setMuted(chatID: id, muted: true) }
        for id in newlyUnmuted { unread.setMuted(chatID: id, muted: false) }
    }

    /// One rules decision for a live event (owns the meeting-start
    /// window claim). Owner identity prefers configured/learned MRI with
    /// a live display-name backup. DND reads the own Teams presence;
    /// quiet reads the local snapshot (schedule, manual DND, or Focus —
    /// all suppress mentions too).
    private func rulesDecision(for msg: RealtimeMessage, chatName: String) -> ChatFilter.Decision {
        var cfg = rules.config
        if let own = conv.ownDisplayName, !own.isEmpty { cfg.owner.displayName = own }
        return ChatFilter.decide(
            message: msg, chatDisplayName: chatName, ownerMRI: resolvedOwnerMRI,
            rules: cfg, meetingDedup: &meetingDedup, now: Date(),
            dndActive: MentionAlert.isDND(ownAvailability: presence.own?.availability),
            quietActive: localQuietNow,
            snoozedChatIDs: snooze.activeIDs())
    }

    /// Mention-alert counters (Diagnostics only): breakthroughs through
    /// mute, DND suppressions, quiet-hours suppressions.
    private func noteAlertStats(decision: ChatFilter.Decision) {
        switch decision {
        case .notify(let reason) where reason == MentionAlert.breakthroughReason:
            mentionBreakthroughs += 1
        case .skip(let reason) where reason == MentionAlert.dndReason:
            mentionDNDSuppressions += 1
        case .skip(let reason) where reason == MentionAlert.quietReason:
            mentionQuietSuppressions += 1
        default:
            break
        }
    }

    /// Quiet-held event (om-quiet-hours): count ONE suppression when a
    /// banner would otherwise have posted — rules .notify and/or the
    /// legacy non-open-chat path. Rules already decided above; this only
    /// records that quiet held the banner back (counted once per event).
    private func noteSuppressedIfWarranted(_ msg: RealtimeMessage, chatName: String, decision: ChatFilter.Decision) {
        let rulesNotified: Bool
        if case .notify = decision {
            rulesNotified = true
        } else {
            rulesNotified = false
        }
        // Same pure gate the legacy banner path uses ("" reads as unnamed,
        // exactly like the nil the Task passes when the chat is unknown).
        let legacyWouldPost = MessageNotifications.makeNotification(
            for: msg, chatName: chatName,
            openChatID: openChatID, ownDisplayName: conv.ownDisplayName) != nil
        if QuietHoursGate.countsSuppression(
            quiet: true, bannersEnabled: notifs.enabled,
            rulesNotified: rulesNotified, legacyWouldPost: legacyWouldPost)
        {
            quietHours.noteSuppressed()
        }
    }

    /// Rules-based banner for one live event (om-nc-delivery: the rules
    /// decision maps to a banner via NcDelivery — skips suppress, meeting
    /// signals synthesize their body, locked screens redact). Posts through
    /// Notifier (thread-grouped, inline Reply). Respects the Settings
    /// banner toggle (om-settings-trim) so OFF is really off, the per-chat
    /// mute set (defense in depth — the rules engine already skips muted
    /// chats), the snooze set (same), and the preview/sound toggles via
    /// the one banner home.
    /// Quiet hours/DND gate the call (never reach here while quiet).
    /// Breakthrough mentions and keyword hits post elevated (OM_MENTION
    /// style + subtitle).
    /// gap-g1: background calls pass the owning account (banner names
    /// it, userInfo routes to it) plus the snapshot owner identity for
    /// the breakthrough subtitle. Live calls omit all four (nil = active
    /// account, live conv identity — unchanged behavior).
    /// True when a banner actually posted: the call sites count
    /// `notifPosted` from this, never from the bare .notify decision
    /// (a suppressed or gated .notify is not a post).
    @discardableResult
    private func maybeNotify(
        _ msg: RealtimeMessage, chatName: String,
        decision: ChatFilter.Decision, mutedChatIDs: Set<String>,
        accountID: String? = nil, accountName: String? = nil,
        ownerDisplayName: String? = nil, ownerMRI: String? = nil
    ) -> Bool {
        guard notifs.enabled else { return false }
        guard !mutedChatIDs.contains(msg.chatID) else { return false }
        guard !snooze.isSnoozed(chatID: msg.chatID) else { return false }
        guard case .notify(let reason) = decision else { return false }
        // d2-alerts: keyword hits elevate like breakthrough mentions
        // (OM_MENTION style family, "Keyword alert" subtitle).
        let keyword = KeywordAlert.elevation(forReason: reason)
        let breakthrough = reason == MentionAlert.breakthroughReason || keyword.isElevated
        var subtitle: String? = keyword.subtitle
        if reason == MentionAlert.breakthroughReason {
            // Same identity the decision used (live name wins, per-chat
            // gates resolve identically — pure, no extra window claim).
            // Background calls pass the snapshot identity instead.
            var cfg = rules.config
            if let own = (ownerDisplayName ?? conv.ownDisplayName), !own.isEmpty {
                cfg.owner.displayName = own
            }
            let eff = cfg.effective(forChat: chatName)
            let mined = Mentions.parseSpans(content: msg.raw ?? "")
            let ownerHit = Mentions.mentionsOwner(
                spans: mined, ownerMRI: ownerMRI ?? resolvedOwnerMRI,
                ownerDisplayName: eff.ownerDisplayName,
                matchByName: eff.matchByDisplayName)
            subtitle = MentionAlert.subtitle(
                ownerMention: ownerHit,
                channelMention: Mentions.mentionsChannelOrEveryone(mined.map(\.mention)))
        }
        guard let banner = NcDelivery.makeBanner(
            for: msg, chatName: chatName,
            decision: decision, screenLocked: NcDelivery.isScreenLocked(),
            showPreview: notifs.showPreview, sound: notifs.sound,
            isMention: breakthrough, subtitle: subtitle,
            accountName: accountName)
        else { return false }
        Notifier.shared.post(
            title: banner.title, body: banner.body,
            id: banner.id.isEmpty ? nil : banner.id, chatID: banner.chatID,
            sound: banner.sound, isMention: banner.isMention, subtitle: banner.subtitle,
            accountID: accountID)
        return true
    }

    /// Wire the notifier: categories + auth for rules-posted banners.
    /// The shared delegate (notifs.attach, installed after this) owns
    /// response routing via .omNotifOpenChat/.omNotifReply; these
    /// closures still carry the real send/jump (and select the
    /// Reply-bearing category) so banners stay actionable if install
    /// order ever flips Notifier's own delegate back on.
    /// Live mode only (demo never starts the feed, so never notifies).
    private func setupNotifier() {
        Notifier.shared.setup()
        Notifier.shared.onOpenChat = { [weak self] chatID, accountID in
            guard let strongSelf = self else { return }
            await strongSelf.openFromNotification(chatID: chatID, accountID: accountID)
        }
        // review-acc1 A1: replies send inside the profile gate under
        // the reply's own account (no UI switch, no active-profile
        // fallback — a failed bind fails loud, never cross-sends). The
        // blocking send runs on the executor's threads, never MainActor.
        // `gate` is captured here (Sendable) so the closure reads no
        // MainActor state off-thread.
        // msg-b02 B04: replies run through the ambient coordinator
        // (feed pause inside the claim, verified restoration).
        let ambient = makeAmbientRunner()
        Notifier.shared.onReply = { chatID, text, accountID in
            do {
                _ = try await BlockingExecutor.run {
                    try ambient.run(
                        { try SendPipeline.postVerified(chatID: chatID, text: text) },
                        accountID: accountID)
                }
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        // gap-g3: Notifier-delegate fallback for call banners (same
        // bound accept/end as the shared-delegate notes above; only
        // fires if install order ever flips Notifier's own delegate
        // back on). The banner's call id rides in; stale ones are
        // rejected loud, never acted on the current slot.
        Notifier.shared.onAcceptCall = { [weak self] callID, accountID in
            await MainActor.run { [weak self] in
                if self?.call.acceptCall(expectedID: callID, expectedAccountID: accountID) == false {
                    Notifier.shared.postSystem(
                        title: "OstMac: call action ignored",
                        body: "That call already ended.")
                }
            }
        }
        Notifier.shared.onAcceptCallVideo = { [weak self] callID, accountID in
            await MainActor.run { [weak self] in
                if self?.call.acceptCallVideo(expectedID: callID, expectedAccountID: accountID) == false {
                    Notifier.shared.postSystem(
                        title: "OstMac: call action ignored",
                        body: "That call already ended.")
                }
            }
        }
        Notifier.shared.onDeclineCall = { [weak self] callID, accountID in
            await MainActor.run { [weak self] in
                if self?.call.declineCall(expectedID: callID, expectedAccountID: accountID) == false {
                    Notifier.shared.postSystem(
                        title: "OstMac: call action ignored",
                        body: "That call already ended.")
                }
            }
        }
        // A10: once per launch (revalidateContent shares the flag).
        requestNotifAuthOnce()
    }

    /// Learn the owner MRI (`8:orgid:{oid}`) from Graph /me for
    /// MRI-preferred own/mention matching. Off-main (first call may hit
    /// network); the display-name backup covers messages until it lands.
    private func resolveOwnerMRI() {
        // A6: capture the session and publish only for it — a
        // pre-switch whoami landing post-switch must not stamp the new
        // account with the old account's owner MRI.
        let account = accountSessionID
        let gen = accountGeneration
        Task.blocking { [weak self] in
            guard let me = try? RustCore.whoami(), !me.id.isEmpty else { return }
            let mri = "8:orgid:\(me.id)"
            guard let strongSelf = self else { return }
            await MainActor.run {
                guard strongSelf.accountSessionID == account,
                      strongSelf.accountGeneration == gen else { return }
                strongSelf.ownerMRI = mri
                // Identity just resolved (startup, or post-switch): the
                // tag read keys off it, so (re)load for this user now.
                strongSelf.loadCatchUpTags()
            }
        }
    }

    /// Banner-click coordinator (gap-g1, msg-s2b F4): the SINGLE action
    /// site for notification opens. Verifies the banner's account (an
    /// unknown account is a stale banner — dropped loud, never opened in
    /// the wrong account), switches to a foreign account first, then
    /// resolves + jumps (jump falls back to direct open while the
    /// post-switch list loads). Returns whether the chat was opened; the
    /// UI router drives its Navigator off this outcome. The Notifier
    /// system-delegate path (`onOpenChat`) shares this coordinator for
    /// headless delivery (jump only, no section driving).
    @discardableResult
    public func openFromNotification(chatID id: String, accountID: String?) async -> Bool {
        if let acct = accountID, acct != accounts.activeID {
            // The switch must succeed: opening in the wrong account
            // is worse than not opening. Stale banners fail loud.
            guard await switchAccount(to: acct) else {
                Notifier.shared.postSystem(
                    title: "OstMac: couldn't open conversation",
                    body: "Couldn't switch to the message's account.")
                return false
            }
        }
        let name = chats.chat(id: id)?.name ?? "Conversation"
        jump(chatID: id, chatName: name)
        return true
    }

    /// Inline reply from a notification: optimistic bubble when the chat
    /// is open, direct core send otherwise (no chat switch).
    /// review-acc1 A1: a foreign-account reply sends inside the profile
    /// gate under its own account (no UI switch, no active-profile
    /// fallback); a refused bind posts a loud failure instead of
    /// cross-sending.
    private func sendFromNotification(chatID id: String, text: String, accountID: String? = nil) {
        // review-acc1 A1: bind to the initiation-time account (the
        // reply's own when given, else the current active) — a foreign
        // reply sends inside the gate under its own account (no UI
        // switch, no active-profile fallback). A refused bind fails
        // loud instead of cross-sending (system note, MainActor-hopped
        // like the A9 lane's main-side failure posts).
        // msg-b02 B04: via the ambient coordinator (feed pause inside
        // the claim, verified restoration + restart).
        let ambient = makeAmbientRunner()
        let acct = accountID ?? accounts.activeID
        if acct == accounts.activeID, openChatID == id {
            conv.send(text: text)
            return
        }
        Task.blocking {
            do {
                try ambient.run(
                    { try SendPipeline.postVerified(chatID: id, text: text) },
                    accountID: acct)
            } catch {
                Task { @MainActor in
                    Notifier.shared.postSystem(
                        title: "OstMac: reply failed",
                        body: "Reply failed: \(error).")
                }
            }
        }
    }

    /// Mark-as-Read from a notification banner (msg-s2b F4): the banner's
    /// account is verified first (foreign accounts switch, like
    /// open/reply); a refused switch drops the action instead of marking
    /// the wrong account's store read. A banner with no account rides the
    /// active account only when that account actually lists the chat —
    /// unknown chats are stale banners, rejected rather than blindly
    /// marked. The write is the regular server-backed path with its real
    /// outcome; a failed write restores the batch-cleared state (F2
    /// semantics: only when nothing newer superseded it). Returns false
    /// when dropped or the write failed.
    @discardableResult
    public func markReadFromNotification(chatID: String, accountID: String?) async -> Bool {
        if let acct = accountID, acct != accounts.activeID {
            // review-acc1 A2: the switch suspends on a worker (never
            // parks MainActor); a refused switch drops the action.
            guard await switchAccount(to: acct) else { return false }
        }
        guard accountID != nil || chats.chat(id: chatID) != nil else { return false }
        let ms = CoreReads.arrivalMs(id: nil, time: chats.chat(id: chatID)?.last_message_time)
        let unreadPrior = unread.snapshot(chatID: chatID)
        let mentionFlagged = mentions.contains(chatID: chatID)
        unread.markRead(chatID: chatID)
        mentions.markRead(chatID: chatID)
        guard !isDemo else { return true }
        do {
            try await readSync.markRead(chatID: chatID, lastMessageMs: ms)
            return true
        } catch {
            // A stale session owns the new state: the switch/sign-out
            // already reset the stores, so the read intent is satisfied
            // by the reset — nothing to restore.
            if error is ReadSync.StaleReadSession { return true }
            restoreClearedReadRow(chatID, unreadPrior: unreadPrior, mentionFlagged: mentionFlagged)
            return false
        }
    }

    /// Push had a gap: re-fetch the open chat plus the list.
    /// B06: stale resyncs (switch/sign-out during the hop) never
    /// refetch the new account's stores.
    private func handleResync(arrivalAccount: String? = nil) {
        guard Self.shouldHandleArrival(
            arrival: arrivalAccount, active: accounts.activeID, session: accountSessionID,
            signedIn: signedIn == true, shutDown: shutDown,
            desync: profileGate.isDesynchronized, isDemo: isDemo) else { return }
        feedResyncs += 1
        refreshFeedStatus()
        if openChatID != nil, !isDemo {
            // Behind the bubbles on screen: merged, never cleared.
            conv.refresh()
        }
        chats.refresh()
    }

    /// Team/channel/thread tree changed elsewhere (B06: same stale
    /// guard — a stale kick must not drive the new account's sync).
    private func handleThreadUpdate(_ threads: [String], arrivalAccount: String? = nil) {
        guard Self.shouldHandleArrival(
            arrival: arrivalAccount, active: accounts.activeID, session: accountSessionID,
            signedIn: signedIn == true, shutDown: shutDown,
            desync: profileGate.isDesynchronized, isDemo: isDemo) else { return }
        _ = threads
        teamsSync.kick()
    }

    // MARK: - Background accounts (gap-g1)

    /// Sweep cadence over inactive accounts (accept: banner within 60s
    /// of an arrival — one interval covers worst-case skew).
    private static let bgPollInterval: TimeInterval = 30

    /// Start the background sweep (live only, once): an immediate seed
    /// sweep plus the 30s timer. Ungated — unlike the 2s tick it fires
    /// while minimized, which is the whole point.
    private func startBackgroundPoll() {
        guard !isDemo, bgTimer == nil else { return }
        bgTimer = Timer.scheduledTimer(
            withTimeInterval: Self.bgPollInterval, repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.sweepBackgroundAccounts() }
        }
        sweepBackgroundAccounts()
    }

    /// One sweep: snapshot the account list on-main, diff off-main
    /// (blocking network), handle arrivals back on-main. Skipped while
    /// a single account is active (nothing to sweep).
    private func sweepBackgroundAccounts() {
        guard !isDemo else { return }
        let snapshot = accounts.accounts
        let active = accounts.activeID
        guard snapshot.contains(where: { $0.id != active }) else { return }
        let poller = bgPoller
        Task.blocking { [weak self] in
            let events = poller.pollOnce(accounts: snapshot, activeID: active)
            guard !events.isEmpty else { return }
            await MainActor.run { [weak self] in
                self?.handleBackgroundEvents(events)
            }
        }
    }

    private func handleBackgroundEvents(_ events: [BackgroundChatEvent]) {
        for ev in events {
            handleBackgroundEvent(ev)
        }
    }

    /// One inactive-account arrival: the same rules decision as the live
    /// path, but against that account's rules snapshot (its owner
    /// identity, never the active account's). Notifies accrue into the
    /// roll-up stash + post an account-naming banner (counted in the
    /// shared notifPosted/notifSkipped + alert stats); skips stay
    /// silent. Never touches the active account's list, timeline,
    /// receipts, presence, or mentions — those rebind on switch.
    private func handleBackgroundEvent(_ ev: BackgroundChatEvent) {
        bgEvents += 1
        // The account may have been removed mid-sweep — drop the event.
        guard let account = accounts.accounts.first(where: { $0.id == ev.accountID }) else { return }
        let msg = ev.asRealtimeMessage
        // The account may have been ACTIVATED mid-sweep (the poll ran
        // off-main): the live leg owns it now. Route through the live
        // path so content, unread and the banner resolve under the
        // active account's rules exactly once — never the background
        // roll-up (the switch already drained its stash).
        if ev.accountID == accounts.activeID {
            handleRealtime(msg)
            return
        }
        // Blocked senders skip everything — against the EVENT
        // account's list (this store rebinds to the active account on
        // switch), reusing the cached window graph's store when open.
        // Groupness rides the polled row, as on the live path.
        let eventBlocked = accountWindows.graph(for: ev.accountID)?.chats.blocked
            ?? BlockedStore(key: BlockedStore.key(for: ev.accountID))
        if eventBlocked.isBlocked(chatID: msg.chatID, senderName: msg.sender, isGroup: ev.isGroup) {
            notifSkipped += 1
            notifLastReason = "blocked-user"
            return
        }
        let cfg = BackgroundRules.snapshot(base: rules.config, account: account)
        let decision = ChatFilter.decide(
            message: msg, chatDisplayName: ev.chatName,
            ownerMRI: BackgroundRules.ownerMRI(account: account),
            rules: cfg, meetingDedup: &meetingDedup, now: Date(),
            // Own Teams presence belongs to the ACTIVE account — not a
            // signal for this one. Local quiet (schedule/Focus) is
            // device-global and applies; snoozes key by chat id.
            dndActive: false,
            quietActive: localQuietNow,
            snoozedChatIDs: snooze.activeIDs())
        noteAlertStats(decision: decision)
        // Content routes independently of the alert decision: a window
        // open on this account takes the event into its timeline even
        // when the rules skip it (muted/snoozed rows still land — only
        // the banner and the switch roll-up stay silent).
        if accountWindows.isOpen(accountID: ev.accountID) {
            _ = accountWindows.ingest(
                msg, decision: decision, activeID: accounts.activeID)
        } else if case .notify = decision {
            bgRollup.note(accountID: ev.accountID, chatID: ev.chatID)
        }
        switch decision {
        case .notify(let reason):
            notifLastReason = reason
            let posted: Bool
            // C6 priority access (live parity): priority chats banner
            // through the local quiet snapshot (the decision above
            // already broke them through the DND/quiet gates).
            if localQuietNow, !cfg.priorityChatIDs.contains(msg.chatID) {
                noteSuppressedIfWarranted(msg, chatName: ev.chatName, decision: decision)
                posted = false
            } else {
                posted = maybeNotify(
                    msg, chatName: ev.chatName, decision: decision,
                    mutedChatIDs: cfg.mutedChatIDs,
                    accountID: ev.accountID, accountName: ev.accountName,
                    ownerDisplayName: account.displayName,
                    ownerMRI: BackgroundRules.ownerMRI(account: account))
            }
            // Posted-count counts posts, not decisions.
            if posted { notifPosted += 1 }
        case .skip(let reason):
            notifSkipped += 1
            notifLastReason = reason
        }
    }

    /// 2s status tick. Background sweeps (scheduled sends, snooze +
    /// quiet-hours expiry, Focus, presence truth/schedule, live-call
    /// slot) run regardless of window visibility — a hidden/minimized
    /// window must never stall delivery. Each sweep is a no-op when
    /// nothing is due. Only the presentation refresh (feed status
    /// reads) is gated on visible surfaces; the next visible tick
    /// catches it up (≤2s stale, invisible anyway). Event paths still
    /// call refreshFeedStatus directly (never gated).
    /// Sweep coalescing: at most one background sweep per interval
    /// (the 2s tick cadences steady state; event bursts share it).
    nonisolated static let sweepCoalesceInterval: TimeInterval = 1
    private var sweepGate = SweepGate()

    private func tick() {
        let visible = Self.surfacesVisible()
        // Coalesced sweep (misc3 P2-5): at most one background sweep
        // per interval across tick + event paths — a message burst
        // shares the tick's sweep instead of re-running it per message.
        if sweepGate.take(now: Date(), every: Self.sweepCoalesceInterval) {
            runBackgroundSweeps(visible: visible)
        }
        guard visible else { return }
        refreshPresentation()
    }

    /// Any app window on screen (not hidden or miniaturized).
    public static func surfacesVisible() -> Bool {
        NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized }
    }

    /// Feed-status nudge (realtime events, account ops): presentation
    /// mirrors immediately (cheap assigns); the heavier sweeps run at
    /// most once per coalesce interval — a burst never re-sweeps.
    private func refreshFeedStatus(now: Date = Date()) {
        refreshPresentation()
        // Events force visible (a hidden window must never stall
        // delivery — the next visible tick catches presentation up);
        // the sweep itself still coalesces across paths.
        runCoalescedSweeps(visible: true, now: now)
    }

    /// Monotonic sweep gate: cheap presentation always runs; the
    /// background sweep runs only when due.
    private func runCoalescedSweeps(visible: Bool, now: Date = Date()) {
        guard sweepGate.take(now: now, every: Self.sweepCoalesceInterval) else { return }
        runBackgroundSweeps(visible: visible)
    }

    /// Presentation-only: mirror feed state into @Published fields.
    private func refreshPresentation() {
        // Assign-on-change only: @Published emits per set, so an idle
        // tick must not publish (else the root re-evals every 2s).
        let freshState = feed.currentState
        if freshState != feedState { feedState = freshState }
        if feed.pollCount != feedPolls { feedPolls = feed.pollCount }
        if feed.lastError != feedError { feedError = feed.lastError }
    }

    /// Visibility-independent sweeps. Cheap when idle: snooze/quiet
    /// sweeps filter in-memory maps, fireScheduled early-outs on no due
    /// items, presence ticks write on transitions only. While hidden,
    /// the call slot FFI re-read runs only with a call in progress
    /// (incoming rings arrive via realtime ingest, not this poll).
    private func runBackgroundSweeps(visible: Bool) {
        // A10: sweeps are authenticated work — a signed-out (or shut
        // down) session only mirrors presentation state, never
        // delivers, polls presence, or touches the call slot.
        guard signedIn == true, !shutDown else {
            refreshPresentation()
            return
        }
        quietHours.refresh() // om-quiet-hours: sweep expired DND (2s tick)
        focusSync.refresh() // e2-attention: re-poll Focus (assign-on-change)
        // e2-attention: scheduled presence sets (transitions only;
        // signed-in live only — demo never touches core). top10-presence: the truth tick always runs
        // (sweep + reconcile + rows) but writes only when live.
        presenceTruth.liveWrites = signedIn == true && !isDemo
        presenceTruth.tick()
        if signedIn == true, !isDemo {
            presenceSchedule.tick()
        }
        snooze.refresh() // d2-send: sweep expired snoozes (2s tick)
        fireScheduled() // d2-send: post due queue items (idle = no-op)
        // Re-read slot (place/accept landed?). Hidden + no call = skip FFI.
        if !isDemo, visible || call.call != nil || call.phase != .idle {
            call.refresh()
        }
    }

    /// Post every due scheduled item, oldest first, serially. D2: live
    /// delivery claims one account's items (`.attempting`, persisted
    /// before dispatch) and posts the stored route directly — never
    /// through the composer, whose `send` would consume an unrelated
    /// armed quote reply. Demo mode claims the open chat's items only
    /// (non-open demo items wait for their chat — offline, demo has no
    /// core) and posts them as own bubbles, never touching core.
    /// Delivery never runs while signed out. Neither path touches the
    /// chat list (zero-refresh).
    /// Re-entry guard: one serial pass at a time (the 2s tick must not
    /// overlap a slow pass and double-claim).
    private var firingScheduled = false

    /// Delivery batch for one live sweep (msg-s2d M16): the pinned
    /// owner plus the claimed-due items, or nil when there is nothing
    /// to do. A nil batch spawns no delivery work (no Task, no claims
    /// held) — an idle queue costs the sweep nothing.
    func dueDeliveryBatch(now: Date = Date()) -> (owner: String, items: [ScheduledItem])? {
        guard signedIn == true, let account = accounts.activeID else { return nil }
        let due = scheduled.claimForDelivery(now: now, accountID: account)
        guard !due.isEmpty else { return nil }
        return (account, due)
    }

    private func fireScheduled(now: Date = Date()) {
        if isDemo {
            let open = openChatID
            let due = scheduled.claimDue(now: now) { $0.chatID == open }
            for item in due {
                if item.chatID == openChatID { conv.send(text: item.text) }
                scheduled.acknowledge(id: item.id)
            }
            return
        }
        guard !firingScheduled, let batch = dueDeliveryBatch(now: now) else { return }
        firingScheduled = true
        // B05: pin the fire-time owner for the whole batch. Each item
        // carries its own immutable owner + client id; per-item work
        // re-verifies it instead of re-reading the live active id.
        let fireOwner = batch.owner
        let due = batch.items
        Task { @MainActor [weak self] in
            defer { self?.firingScheduled = false }
            guard let self else { return }
            for item in due { await self.deliverScheduled(item, owner: fireOwner) }
        }
    }

    /// B05/B06 pure guards (testable): same predicates the live
    /// handlers enforce before the first side effect. Demo bypasses
    /// (no account to guard); nil/empty owners mean active
    /// (back-compat wire without a stamp).
    nonisolated static func shouldDeliverScheduled(
        itemOwner: String?, owner: String, active: String?, session: String,
        signedIn: Bool, shutDown: Bool, desync: Bool, isDemo: Bool
    ) -> Bool {
        if isDemo { return true }
        guard signedIn, !shutDown, !desync else { return false }
        guard let itemOwner, !itemOwner.isEmpty, itemOwner == owner else { return false }
        guard let active, !active.isEmpty, active == owner, session == owner else { return false }
        return true
    }

    nonisolated static func shouldSettleScheduled(
        active: String?, session: String,
        signedIn: Bool, shutDown: Bool, owner: String, isDemo: Bool
    ) -> Bool {
        if isDemo { return true }
        guard signedIn, !shutDown else { return false }
        guard let active, !active.isEmpty, active == owner, session == owner else { return false }
        return true
    }

    /// B06: live message guard. Foreign owners (switch during the hop)
    /// must not touch the active stores — the caller routes them to the
    /// owning window graph instead.
    nonisolated static func shouldHandleRealtimeMessage(
        msgOwner: String?, active: String?, session: String,
        signedIn: Bool, shutDown: Bool, desync: Bool, isDemo: Bool
    ) -> Bool {
        if isDemo { return true }
        if desync { return false }
        guard signedIn, !shutDown else { return false }
        if let owner = msgOwner, !owner.isEmpty {
            guard let active, !active.isEmpty, active == owner, session == owner else { return false }
        }
        return true
    }

    /// B06: unstamped live hops (typing/roster/call/resync/threads/read
    /// state). Nil/empty arrivals use the signed-in gate only; stamped
    /// arrivals must still match the active session.
    nonisolated static func shouldHandleArrival(
        arrival: String?, active: String?, session: String,
        signedIn: Bool, shutDown: Bool, desync: Bool, isDemo: Bool
    ) -> Bool {
        if isDemo { return true }
        if desync { return false }
        guard signedIn, !shutDown else { return false }
        if let arrival, !arrival.isEmpty {
            guard let active, !active.isEmpty, active == arrival, session == arrival else { return false }
        }
        return true
    }

    /// Immediate single-item delivery for Send Now (B05): the same
    /// claim→dispatch→ack path as the timer, not the composer. The
    /// item's stable client id + verify-first + `.plain` route are
    /// reused; the armed quote reply is never consumed. Future items
    /// send early; failures park as `.needsAttention` like the timer.
    public func deliverScheduledNow(id: String) {
        guard !isDemo, signedIn == true, !shutDown,
              let owner = accounts.activeID,
              !profileGate.isDesynchronized else { return }
        // Claim through the store (not a bare list read): an item the
        // timer batch already holds — or a second Send Now — finds
        // nothing instead of double-dispatching. Foreign-owned and
        // unknown ids never dispatch.
        guard let item = scheduled.claimSingle(id: id, accountID: owner) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.deliverScheduled(item, owner: owner)
        }
    }

    /// Post one claimed item through the stored route directly. The
    /// item's stable client id + verify-first reconciles unknown
    /// outcomes: a crash between claim and dispatch settles as sent,
    /// never double-posts; a genuine failure parks the item for the
    /// user (`.needsAttention`, never silently lost via `try?`).
    /// review-acc1 A1: the dispatch runs inside the gate under the
    /// fire-time account (serialized vs flips; refuses on desync).
    /// B05: the owner is the item's immutable stamp (== fire-time
    /// claim), never a per-item re-read of the live active id. A
    /// switch/sign-out parks remaining work (leaves `.attempting`
    /// for the owning account's next tick) instead of dispatching
    /// as the wrong account or acking the wrong queue file.
    private func deliverScheduled(_ item: ScheduledItem, owner: String) async {
        // Pre-dispatch park: signed out, shut down, desync, or no
        // longer the owner (switch/rebind) — leave `.attempting`.
        guard Self.shouldDeliverScheduled(
            itemOwner: item.accountID, owner: owner, active: accounts.activeID,
            session: accountSessionID, signedIn: signedIn == true,
            shutDown: shutDown, desync: profileGate.isDesynchronized, isDemo: isDemo) else {
            // Parked without dispatching: release the live token so the
            // owner's next tick reclaims it verify-first. The row stays
            // `.attempting` in the owner's file.
            scheduled.releaseClaim(id: item.id)
            return
        }
        // msg-b02 B04: scheduled dispatch via the ambient coordinator —
        // feed pause inside the claim, verified restoration + restart.
        let ambient = makeAmbientRunner()
        let request = OutgoingSend(
            chatID: item.chatID, text: item.text, route: .plain,
            clientMessageID: item.clientMessageID)
        let outcome: SendOutcome = await Task.blocking {
            do {
                return try ambient.run(
                    { SendPipeline.run(request, transport: .live, verifyFirst: true) },
                    accountID: owner)
            } catch {
                return .failed(String(describing: error))
            }
        }.value
        settleScheduled(item: item, owner: owner, outcome: outcome)
    }

    /// Owner-correct settle for one dispatched item (B05): when still
    /// bound to the owner, settle the live store (memory + disk).
    /// After a rebind (switch), settle the owner's file via an
    /// ephemeral owner-bound store so the wrong queue is never acked
    /// and the owner's `.attempting` never sticks. Sign-out/shutdown
    /// parks (leaves `.attempting` for the next sign-in; verify-first
    /// makes the retry idempotent).
    private func settleScheduled(item: ScheduledItem, owner: String, outcome: SendOutcome) {
        guard Self.shouldSettleScheduled(
            active: accounts.activeID, session: accountSessionID,
            signedIn: signedIn == true, shutDown: shutDown, owner: owner, isDemo: isDemo) else {
            // Switched or signed out during dispatch: leave
            // `.attempting` in the owner's file (retry verify-first).
            // If still bound (same owner, e.g. transient signedIn
            // flip), the next tick reclaims it — never ack the wrong
            // queue here.
            return
        }
        if scheduled.accountID == owner {
            switch outcome {
            case .sent:
                scheduled.acknowledge(id: item.id)
            case .failed(let err):
                scheduled.noteFailure(id: item.id, message: err)
            case .unknown(let err):
                scheduled.noteFailure(id: item.id, message: "send status unknown: \(err)")
            }
            return
        }
        // Rebound since claim (switch): settle the owner's file
        // directly. The live `scheduled` now serves another account
        // and must not be touched — except to release the live token
        // the claim registered there, so the owner's next tick can
        // reclaim the row if this settle missed it.
        let ownerStore = ScheduledSendStore(path: scheduled.path, accountID: owner)
        switch outcome {
        case .sent:
            ownerStore.acknowledge(id: item.id)
        case .failed(let err):
            ownerStore.noteFailure(id: item.id, message: err)
        case .unknown(let err):
            ownerStore.noteFailure(id: item.id, message: "send status unknown: \(err)")
        }
        scheduled.releaseClaim(id: item.id)
    }

    /// Bind the calendar store to the active account before any refresh
    /// (C9): the overlay/free-busy request identity includes the account,
    /// so a switch invalidates the previous mailbox's in-flight reads.
    private func refreshCalendar() {
        calWeek.accountID = accounts.activeAccount?.id
        calWeek.refresh()
    }

    /// Seed the Shifts team picker from the loaded teams and open the
    /// selected (or first) team (B1 merge; demo + live share the path).
    /// Empty teams never early-return: that stranded `.idle`'s infinite
    /// spinner with no retry (F6). Teams-load failures surface as
    /// `.error` with Retry; genuine zero-teams lands `.empty` with
    /// join/retry guidance.
    private func seedShifts() {
        // Bind rights to the active account first (C10): a switch drops
        // the previous account's rights + owned state, failing closed.
        shifts.accountID = accounts.activeAccount?.id
        let items = teams.teams.map { ShiftTeam(id: $0.teamId, name: $0.name) }
        guard !items.isEmpty else {
            if case .error(let message) = teams.state {
                shifts.showTeamsError(message)
            } else {
                shifts.showNoTeams()
            }
            return
        }
        // Adopt only when resolved: a nil active id must not clear the
        // demo's adopted owner (or a previously resolved live id).
        if let own = accounts.activeAccount?.userID { shifts.adoptOwn(own) }
        shifts.setTeams(items)
        shifts.open(teamID: shifts.selectedTeamID ?? items[0].id)
    }

    /// Shifts Retry with no seeded teams (F6): reload the teams list,
    /// then re-seed when rows land (never strands `.idle`).
    private func reloadTeamsForShifts() async {
        await teams.load()
        if shifts.selectedTeamID == nil {
            seedShifts()
        } else {
            shifts.refresh()
        }
    }

    /// Demo sibling-recording lookup: demo transcript stems match the
    /// demo recording stems (`Title with Name` ↔ `Title with Name.mp4`).
    private static func demoRecordingLookup() -> TranscriptsViewModel.RecordingLookup {
        let byStem = Dictionary(
            uniqueKeysWithValues: RecordingsDemo.response().recordings.map {
                (TranscriptItem.stem(of: $0.name), $0)
            })
        return { byStem[$0] }
    }

    /// Gate transition (fired from the $state sink for every auth
    /// change, whichever surface drove it): signed in → open deferred
    /// content (or reload the list + restart the feed when already
    /// open); signed out / expired / failed → park the feed and close
    /// the gate (fail closed; stale rows stay until the next sign-in).
    /// msg-s2a: record the explicit sign-out state (published + persisted).
    private func setExplicitSignOut(_ value: Bool) {
        explicitSignOut = value
        storageDefaults.set(value, forKey: Self.explicitSignOutKey)
    }

    public func authChanged(_ s: AuthState) {
        switch s {
        case .signedIn:
            signedIn = true
            setExplicitSignOut(false)
            if accounts.accounts.isEmpty, !isDemo {
                Task { await adoptLegacyAccount() }
            }
            if contentOpened {
                if switchingAccount {
                    // d1-accounts: post-switch reload without spinners.
                    switchingAccount = false
                    quietRefreshAfterSwitch()
                    refreshFeedStatus()
                    return
                }
                // msg-s2a: coalesce rapid successive emissions into one
                // refresh — each new emission supersedes the pending one.
                signedInRefreshTask?.cancel()
                let session = sessionGeneration
                signedInRefreshTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard let self, !Task.isCancelled else { return }
                    self.signedInRefreshTask = nil
                    guard session == self.sessionGeneration,
                          self.signedIn == true, !self.shutDown else { return }
                    self.refreshAfterSignIn()
                }
            } else if !suppressSinkOpen {
                // msg-s2a: no independent first-open during startup's
                // ordered restore → auth → graph → content transaction.
                Task { await openContentIfAllowed() }
            }
            refreshFeedStatus()
        case .signedOut, .signingOut, .expired, .refreshFailed, .error:
            // A10: park the whole launch machine (timers, sync,
            // presence, pending index flush) BEFORE clearing state, and
            // mirror presentation only — the old refreshFeedStatus call
            // here re-armed sweeps (scheduled delivery, call refresh)
            // after sign-out.
            stopLaunchMachinery()
            signedIn = false
            if s == .signingOut {
                // Explicit sign-out: this account's list snapshots go
                // (expiry / refresh failures keep them for re-sign-in).
                chats.snapshots?.removeAll()
                // B09: explicit sign-out purges the web session too (the
                // user chose not to stay signed in): the jars are cleared
                // on removal; the UI host closes panes + purges its store.
                if let profile = accounts.activeID {
                    NotificationCenter.default.post(
                        name: .btPurgeWebSession, object: nil,
                        userInfo: ["profile": profile])
                }
            }
            if s == .signingOut {
                // msg-s2a: the user signed out — distinguish from
                // expired/offline. No prior-account content stays on
                // screen: drop the in-memory rows (the next sign-in
                // reloads), and persist the state so a relaunch opens
                // the sign-in window. Expiry/refresh failures keep
                // rows for re-sign-in.
                setExplicitSignOut(true)
                if !isDemo {
                    chats.resetForAccount()
                    teams.resetForAccount()
                }
            }
            switchingAccount = false
            feed.stop()
            feed.resetDedupe() // session-bound: no keys survive sign-out
            presence.clear()
            presenceSchedule.clearApplied() // e2-attention: drop applied state
            presenceTruth.clearSession() // top10-presence: drop lock/log/devices
            typing.clear()
            meeting.clear()
            meetingChat.clear()
            if s == .signingOut || s == .signedOut {
                // Explicit sign-out: the account's meetings go, which
                // withdraws its reminders through the subscriber.
                // Expiry/refresh failures keep them for re-sign-in.
                meetings.resetForAccount()
                // msg-s8a: sign-out destroys the catch-up session too —
                // summaries, mentions and action items are account-private
                // and must not survive logout (same keep-on-expiry rule).
                catchUp.invalidateForAccountChange()
                catchUpDigest.invalidateForAccountChange()
                actionItems.invalidateForAccountChange()
                // msg-s10c: card caches key entire raw messages (personal
                // content) — purge on explicit sign-out.
                AdaptiveCard.purgeCache()
                CardActions.purgeCache()
            }
            unread.markAllRead() // om-notifbadge: counts clear on sign-out
            mentions.markAllRead() // om-mention-alerts: flags + dock clear on sign-out
            receipts.clear() // om-receipts: positions clear on sign-out
            readSync.reset() // chatsync: chains, queued views, holds clear on sign-out
            ghost.clear() // f1-ghost: counters clear, toggles persist
            refreshPresentation()
        default:
            break
        }
    }

    /// Post-open `.signedIn` refresh (coalesced; see authChanged): reload
    /// the lists without spinners and re-arm the launch machine a
    /// sign-out parked. Owned by `signedInRefreshTask` so a parked
    /// machine cancels it with the rest.
    private func refreshAfterSignIn() {
        chats.refresh()
        Task { @MainActor [weak self] in await self?.activity.refresh() }
        teams.refresh()
        reminders.refresh()
        planner.refresh()
        recordings.refresh()
        transcripts.refresh()
        unifiedFiles.refresh()
        meetings.refresh()
        refreshCalendar()
        if shifts.selectedTeamID == nil {
            seedShifts()
        } else {
            shifts.refresh()
        }
        if !isDemo {
            feed.start()
            startLivePresence()
            presence.refreshOwnSoon()
            // A10: re-arm the launch machine a sign-out parked
            // (each start is idempotent; teams sync rejoins).
            startOpenChatPoll()
            startBackgroundPoll()
            teamsSync.start()
        }
        startStateTimer()
    }
}
