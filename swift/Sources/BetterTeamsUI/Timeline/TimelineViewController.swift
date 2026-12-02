// TimelineViewController.swift — the conversation timeline, an AppKit
// island (UI-SPEC §6.2.1, DL4).
//
// NSScrollView + view-based NSTableView: one column, no header, no
// selection highlight, no focus ring. Rows are reused cells hosting
// SwiftUI through `Hosting` (R22). Row heights are explicit
// (`usesAutomaticRowHeights = false`) and come from `RowHeightCache`,
// measured once per (id, revision, width, scale) with an off-screen
// sizing host. Updates diff by item ID into insert/remove/reload with
// no animation, and `ScrollAnchor` restores the scroll position in the
// same pass. Width changes re-measure once, at the end of live resize.
import AppKit
import Combine
import OstMacCore
import SwiftUI

/// One row's SwiftUI content.
struct TimelineRowContent: View {
    let item: TimelineItem
    let row: MessageRowData?
    let highlighted: Bool
    let staticHighlight: Bool
    let actions: TimelineActions?
    /// Displayed conversation (channel id for Posts): thread rows open
    /// the displayed channel's thread, never the shell's selection.
    var channelID: String? = nil
    /// On screen the row fills its cell (explicit height) with content
    /// at the top; the off-screen sizer measures the bare content.
    var fills = false
    @Environment(\.contentTextScale) private var scale
    @Environment(\.messageDensity) private var density

    var body: some View {
        if fills {
            rowBody.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            rowBody
        }
    }

    @ViewBuilder
    private var rowBody: some View {
        switch item {
        case .daySeparator(_, let label):
            HStack(spacing: 8) {
                Palette.dayRule.frame(height: 1)
                Text(label).font(AppFont.caption(scale)).foregroundStyle(.secondary).fixedSize()
                Palette.dayRule.frame(height: 1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, density.metrics.separatorVertical)
            .accessibilityElement(children: .combine)
        case .newMessagesDivider:
            HStack(spacing: 8) {
                VStack { Divider().overlay(Palette.newMessages) }
                Text("New Messages").font(AppFont.caption(scale)).foregroundStyle(Palette.failed).fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        case .message:
            if let row {
                MessageRowView(row: row, highlighted: highlighted, staticHighlight: staticHighlight,
                               actions: actions)
            }
        case .typing:
            // The composer's reserved status line shows typing (§6.2.2).
            Color.clear.frame(height: 1)
        case .threadSummary(let root, let replies, let last):
            ThreadSummaryRow(rootID: root, replies: replies, lastReply: last, // P2c, Sections/Teams
                             channelID: channelID)
        }
    }
}

/// "Jump to latest" overlay (§6.2.1): bottom-trailing, with the count of
/// messages that arrived while scrolled away.
struct JumpToLatestButton: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.down.circle.fill")
                if count > 0 { Text("\(count)").monospacedDigit() }
            }
        }
        .chromeButtonStyle(.jumpToLatest)
        .controlSize(.large)
        .help("Jump to Latest")
        .accessibilityLabel(count > 0 ? "Jump to latest, \(count) new" : "Jump to latest")
        .padding(12)
    }
}

@MainActor
private final class TimelineCell: NSTableCellView {
    let host: NSHostingView<HostedRoot<TimelineRowContent>>
    /// Row 0 of a short thread sits below `topSlack` (bottom-anchored
    /// thread); every other row keeps 0.
    private(set) var top: NSLayoutConstraint!

    /// The host fills the cell (all four edges, no intrinsic size): the
    /// row height is the measured height, so SwiftUI lays the row out at
    /// exactly the size it was measured at, whatever the column width.
    init(content: TimelineRowContent, model: WindowModel?) {
        host = Hosting.view(content, role: .row, model: model)
        super.init(frame: .zero)
        identifier = TimelineViewController.cellID
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        top = host.topAnchor.constraint(equalTo: topAnchor)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            top,
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
}

@MainActor
final class TimelineViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate,
    NSPopoverDelegate
{
    static let cellID = NSUserInterfaceItemIdentifier("TimelineCell")

    private let conv: ConversationStore
    /// Chats, channel Posts, or one channel thread (P2c, §6.3). Table
    /// subclass: plain Up/Down/Esc drive the keyboard selection (C8c).
    private var scope: TimelineScope
    private weak var model: WindowModel?
    private let scroll = NSScrollView()
    private let table = TimelineTableView()
    private var items: [TimelineItem] = []
    private var messagesByID: [String: ChatMessage] = [:]
    private var rowData: [String: MessageRowData] = [:]
    /// File chips: the conversation's shared files by `attachment_id`,
    /// accumulated while its Files list loads or drills (a folder view
    /// never drops a chip), reset when the conversation changes.
    private var docIndex: [String: SharedFile] = [:]
    private var docChatID: String?
    private var failed: Set<String> = []
    private var deleteFailed: Set<String> = []
    private var chatID: String?
    private let heights = RowHeightCache()
    private var measureWidth: CGFloat = 0
    private lazy var sizer = Hosting.controller(
        TimelineRowContent(item: .typing, row: nil, highlighted: false, staticHighlight: true, actions: nil),
        role: .cell, model: model)
    private var highlightID: String?
    /// The message an open reaction picker or delete alert acts on
    /// (static highlight while it is up, §9.5 "anchored to its control").
    private var markedID: String?
    private var alertTargetID: String?
    private var reactionTargetID: String?
    /// The message the composer is editing (§6.2.2): marked while the
    /// edit chip is up, so the timeline shows which message changes.
    private var editTargetID: String?
    private var reactionPopover: NSPopover?
    private var pendingReactionID: String?
    private var pendingJump: String?
    /// Evidence `?select=<messageID>`: pins the keyboard selection for
    /// captures (C8c). Applied once the row exists, like a jump.
    private var pendingKeyboardID: String?
    private var cancellables = Set<AnyCancellable>()
    private let staticHighlight: Bool

    private let services: ConversationServices?
    private let actions: TimelineActions?
    private let container = NSView()
    private var jumpHost: NSHostingView<HostedRoot<JumpToLatestButton>>?
    /// The scroll view's bottom: raised by the Jump to Latest strip while
    /// the button shows, so the button never covers a message (§6.2.1).
    private var scrollBottom: NSLayoutConstraint?
    private var pinnedToBottom = true
    private var lastClipSize: NSSize = .zero
    private var newWhileAway = 0
    /// Short threads sit on the composer (chat convention): the space
    /// above them is added to row 0's height, and the scroll view gets
    /// no insets, so nothing scrolls and no scroller shows.
    private var topSlack: CGFloat = 0
    /// Which item holds the slack (row 0 at the time): re-notifying all
    /// heights is only needed when the slack or its holder changes.
    private var slackRowID: String?
    /// Coalesced side-store refresh in flight (receipts, translation,
    /// pins, saves, files): one refresh per burst, not one per ping.
    private var sideRefreshPending = false
    /// Incremental aggregate height: the summed row heights, recomputed
    /// only when the items or their measured heights change.
    private var naturalHeight: CGFloat = 0
    private var heightDirty = true
    /// Cheap side-store inputs per row (everything rowsWithState reads
    /// besides the message itself). A side refresh rebuilds only rows
    /// whose key changed; content/triggers still force full rebuilds.
    private var rowKeys: [String: RowSideKey] = [:]
    /// File-chip generation: chip resolution re-runs when the shared
    /// index mutates, never on unrelated pings.
    private var docGen = 0
    /// Prefetched content revisions (prefetch-once per revision: receipt
    /// bursts never re-walk history).
    private var prefetchRevs: [String: Int] = [:]
    /// Perf-guard counters (tests only): full apply passes and rebuilt rows.
    var applyCount = 0
    var rowBuildCount = 0
    /// Test seam: laid-out row count without exposing the rows.
    var itemCount: Int { items.count }
    private static let overflowInsets = NSEdgeInsets(top: 4, left: 0, bottom: 8, right: 0)
    private static let fitBottomGap: CGFloat = 8

    init(conv: ConversationStore, model: WindowModel?, scope: TimelineScope = .conversation) {
        self.conv = conv
        self.scope = scope
        self.model = model
        staticHighlight = model?.options.evidence ?? false
        services = model.map(ConversationServices.of)
        actions = services.map { TimelineActions(conv: conv, model: model, services: $0) }
        super.init(nibName: nil, bundle: nil)
        actions?.jumpHandler = { [weak self] id in self?.jump(to: id) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func loadView() {
        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.selectionHighlightStyle = .none
        table.focusRingType = .none // §10
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.gridStyleMask = []
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        // No scroller track when the content fits (legacy scroller style).
        scroll.autohidesScrollers = true
        scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = Self.overflowInsets
        scroll.focusRingType = .none
        scroll.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scroll)
        let jumpView = Hosting.view(JumpToLatestButton(count: 0) { [weak self] in self?.jumpToLatest() },
                                    role: .cell, model: model)
        jumpView.translatesAutoresizingMaskIntoConstraints = false
        jumpView.isHidden = true
        container.addSubview(jumpView)
        jumpHost = jumpView
        let bottom = scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        scrollBottom = bottom
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            bottom,
            jumpView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            jumpView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4),
        ])
        view = container
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // @Published fires in willSet: use the delivered values.
        conv.$messages
            .sink { [weak self] msgs in self?.apply(messages: msgs) }
            .store(in: &cancellables)
        conv.$failedIDs
            .sink { [weak self] ids in
                guard let self, ids != self.failed else { return }
                self.failed = ids
                self.apply(messages: self.conv.messages)
            }
            .store(in: &cancellables)
        conv.$deleteFailedIDs
            .sink { [weak self] ids in
                guard let self, ids != self.deleteFailed else { return }
                self.deleteFailed = ids
                self.apply(messages: self.conv.messages)
            }
            .store(in: &cancellables)
        conv.$jumpTargetID
            .compactMap { $0 }
            .sink { [weak self] id in self?.jump(to: id) }
            .store(in: &cancellables)
        // Row-state stores (receipts, translation, pins, saves): their
        // @Published fires in willSet, so rows rebuild on the next turn
        // from the stored values; only changed rows reload.
        var side: [AnyPublisher<Void, Never>] = []
        if let t = services?.translation { side.append(t.$entries.map { _ in () }.eraseToAnyPublisher()) }
        if let r = model?.app?.receipts { side.append(r.$map.map { _ in () }.eraseToAnyPublisher()) }
        if let g = model?.graph {
            side.append(g.pinnedMessages.$map.map { _ in () }.eraseToAnyPublisher())
            side.append(g.savedMessages.$saves.map { _ in () }.eraseToAnyPublisher())
        }
        // File chips resolve against the conversation's shared files
        // (loaded with the conversation): delivered value, own chat only.
        if let shared = model?.app?.shared {
            if noteSharedFiles(shared.files, chat: shared.chatID) { apply(messages: conv.messages) }
            side.append(shared.$files
                .compactMap { [weak self, weak shared] files -> Void? in
                    guard let self, let shared else { return nil }
                    return self.noteSharedFiles(files, chat: shared.chatID) ? () : nil
                }
                .eraseToAnyPublisher())
            // Refs past the first page: files looked up by message.
            side.append(shared.$attachmentFiles
                .compactMap { [weak self, weak shared] files -> Void? in
                    guard let self, let shared else { return nil }
                    return self.noteSharedFiles(files, chat: shared.attachmentsChatID) ? () : nil
                }
                .eraseToAnyPublisher())
            // The first page landed for this conversation: unmatched refs
            // can now be looked up.
            side.append(shared.$state
                .compactMap { [weak self, weak shared] state -> Void? in
                    guard let self, let shared, state != .loading, shared.chatID == self.conv.chatID else { return nil }
                    return ()
                }
                .eraseToAnyPublisher())
        }
        Publishers.MergeMany(side)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self else { return }
                self.requestSideRefresh()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSView.boundsDidChangeNotification, object: scroll.contentView)
            .sink { [weak self] _ in self?.scrolled() }
            .store(in: &cancellables)
        // CHATSYNC S3a: coming back to this window / the app counts as
        // viewing the newest message when the timeline sits on it.
        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reportViewingLatest() }
            .store(in: &cancellables)
        scroll.contentView.postsBoundsChangedNotifications = true
        // The viewport resized (window, composer growth, first layout):
        // bounds notifications do not fire for frame-driven changes, so
        // re-fit and keep a pinned timeline on its newest row.
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: scroll.contentView)
            .sink { [weak self] _ in self?.viewportChanged() }
            .store(in: &cancellables)
        // Programmatic width changes (window placement, pane collapse,
        // inspector toggle) re-measure once; live resize waits for its end.
        table.postsFrameChangedNotifications = true
        NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: table)
            .sink { [weak self] _ in
                guard let self, !self.view.inLiveResize else { return }
                self.widthSettled()
                if self.pinnedToBottom { self.scrollToBottom() }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)
            .sink { [weak self] note in self?.liveResizeEnded(note) }
            .store(in: &cancellables)
        // C8c: the window's message commands work through the focused
        // timeline's actions; the keyboard selection re-renders through
        // the marked-row pass below.
        services?.messageActions = actions
        actions?.keyboard.onChange = { [weak self] in self?.updateMarked() }
        table.onArrow = { [weak self] dir in self?.moveKeyboard(dir) ?? false }
        table.onEscape = { [weak self] in self?.clearKeyboard() ?? false }
        table.onFocus = { [weak self] in self?.claimMessageActions() }
        if model?.options.demo == true,
           let select = model?.options.route.flatMap({ Route(string: $0) })?.query["select"],
           !select.isEmpty {
            pendingKeyboardID = select
        }
        // Reaction More… opens at its message; Delete… marks its message
        // while the alert is up. Delivered values (willSet publishers).
        if let composer = services?.composer {
            composer.register(timeline: self)
            composer.$popover
                .sink { [weak self] p in self?.popoverChanged(p) }
                .store(in: &cancellables)
            composer.$markedMessageID
                .sink { [weak self] id in
                    self?.alertTargetID = id
                    self?.updateMarked()
                }
                .store(in: &cancellables)
            composer.editSessionsPublisher()
                .sink { [weak self] sessions in
                    let id = self?.conv.chatID
                    self?.editTargetID = id.flatMap { sessions[$0]?.message.id }
                    self?.updateMarked()
                }
                .store(in: &cancellables)
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        retryPendingReaction()
    }

    /// Coalesces a burst of side-store pings (receipts, translation,
    /// pins, saves, files) into one refresh on the next turn. A receipt
    /// burst no longer rebuilds the timeline once per receipt.
    private func requestSideRefresh() {
        guard !sideRefreshPending else { return }
        sideRefreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sideRefreshPending = false
            self.apply(messages: self.conv.messages, reuseRows: true)
        }
    }

    // MARK: reaction picker + marked row

    private func popoverChanged(_ p: ComposerPopover?) {
        if case .reaction(let id)? = p {
            pendingReactionID = id
            // Next turn: the store's willSet is still running.
            DispatchQueue.main.async { [weak self] in self?.retryPendingReaction() }
        } else {
            pendingReactionID = nil
            reactionTargetID = nil
            if let pop = reactionPopover {
                reactionPopover = nil
                pop.close()
            }
            updateMarked()
        }
    }

    /// Shows the reaction picker anchored at its message (stock
    /// `NSPopover`, transient), once the row and the window exist.
    private func retryPendingReaction() {
        guard let id = pendingReactionID, reactionPopover == nil, isViewLoaded,
              let window = view.window, window.isVisible,
              let i = items.firstIndex(where: { $0.messageID == id }) else { return }
        pendingReactionID = nil
        guard isReactionPresenter(for: id) else { return }
        reactionTargetID = id
        updateMarked()
        let visible = table.rows(in: scroll.contentView.bounds)
        if !(visible.location..<(visible.location + visible.length)).contains(i) { restore(.jump(id: items[i].id)) }
        let picker = ReactionPicker { [weak self] emoji in
            guard let self else { return }
            self.conv.react(messageID: id, emoji: emoji)
            self.services?.composer.popover = nil
        }
        let pop = NSPopover()
        pop.contentViewController = Hosting.controller(picker, role: .popover, model: model)
        pop.behavior = .transient
        pop.delegate = self
        reactionPopover = pop
        // The message column: past the avatar gutter, over the text;
        // own chat messages sit trailing, so their anchor does too.
        let r = table.rect(ofRow: i)
        let lead: CGFloat = 54
        let w = max(1, min(240, r.width - lead - 56))
        let trailing = scope == .conversation && (messagesByID[id]?.isOwn ?? false)
        var anchor = NSRect(x: trailing ? r.maxX - 16 - w : r.minX + lead, y: r.minY, width: w,
                            height: r.height)
        // The popover centers on its anchor: narrow the anchor to a point
        // whose x keeps the whole popover inside the window (8 pt margin),
        // so a trailing own message never pushes it past the edge.
        let popWidth = pop.contentViewController?.view.fittingSize.width ?? 0
        if let content = window.contentView, popWidth > 0 {
            let inWindow = table.convert(anchor, to: content)
            let x = Self.popoverAnchorX(preferred: inWindow.midX, popoverWidth: popWidth,
                                        windowWidth: content.bounds.width)
            let local = table.convert(NSPoint(x: x, y: inWindow.midY), from: content)
            anchor = NSRect(x: local.x, y: r.minY, width: 1, height: r.height)
        }
        pop.show(relativeTo: anchor, of: table, preferredEdge: .minY)
    }

    /// Anchor x (window coordinates) for a popover of `popoverWidth`
    /// centered on it: `preferred`, clamped so the popover stays 8 pt
    /// inside both window edges (centered when the window is narrower).
    static func popoverAnchorX(preferred: CGFloat, popoverWidth: CGFloat, windowWidth: CGFloat) -> CGFloat {
        let half = popoverWidth / 2 + 8
        guard windowWidth > 2 * half else { return windowWidth / 2 }
        return min(max(preferred, half), windowWidth - half)
    }

    /// One presenter per window: of the timelines showing the message
    /// (Posts and the thread inspector share a thread's root), the one
    /// under the pointer, else the first created.
    private func isReactionPresenter(for id: String) -> Bool {
        let showing = (services?.composer.timelines ?? []).compactMap { $0 as? TimelineViewController }
            .filter { $0.shows(messageID: id) }
        guard let pick = showing.first(where: \.containsPointer) ?? showing.first else { return true }
        return pick === self
    }

    private func shows(messageID id: String) -> Bool {
        isViewLoaded && view.window?.isVisible == true && items.contains { $0.messageID == id }
    }

    private var containsPointer: Bool {
        guard let w = view.window else { return false }
        return view.bounds.contains(view.convert(w.mouseLocationOutsideOfEventStream, from: nil))
    }

    /// Closed by the person (transient click-away, Esc): clear the state.
    func popoverDidClose(_ notification: Notification) {
        guard let pop = notification.object as? NSPopover, pop === reactionPopover else { return }
        reactionPopover = nil
        reactionTargetID = nil
        updateMarked()
        if case .reaction? = services?.composer.popover { services?.composer.popover = nil }
    }

    /// This timeline's keyboard-selected message, when it names a row in
    /// the open conversation (a stale record from another chat shows
    /// nothing here; the menu validates the same way).
    private var keyboardCurrent: String? {
        guard let k = actions?.keyboard, k.chatID == conv.chatID else { return nil }
        return k.messageID
    }

    /// C8c: Up/Down step the keyboard selection through the messages.
    func moveKeyboard(_ direction: Int) -> Bool {
        guard let chat = conv.chatID else { return false }
        let ids = items.compactMap(\.messageID)
        guard !ids.isEmpty else { return false }
        let before = keyboardCurrent
        actions?.keyboard.move(chatID: chat, in: ids, direction: direction)
        guard keyboardCurrent != before else { return false }
        if let id = keyboardCurrent,
           let i = items.firstIndex(where: { $0.messageID == id }) {
            table.scrollRowToVisible(i)
        }
        return true
    }

    /// C8c: Esc drops the keyboard selection (only when there is one, so
    /// every other Esc behavior keeps its key).
    func clearKeyboard() -> Bool {
        guard keyboardCurrent != nil else { return false }
        actions?.keyboard.clear()
        return true
    }

    private func claimMessageActions() {
        services?.messageActions = actions
    }

    private func updateMarked() {
        let next = alertTargetID ?? reactionTargetID ?? editTargetID ?? keyboardCurrent
        guard next != markedID else { return }
        var rows = IndexSet()
        for m in [markedID, next].compactMap({ $0 }) {
            if let i = items.firstIndex(where: { $0.messageID == m }) { rows.insert(i) }
        }
        markedID = next
        guard isViewLoaded, !rows.isEmpty else { return }
        table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
    }

    // MARK: updates

    private var ownName: String? { conv.ownDisplayName }

    private func apply(messages: [ChatMessage], reuseRows: Bool = false) {
        applyCount += 1
        let newChat = conv.chatID
        messagesByID = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        // The unread divider anchors the first message past the list's
        // read horizon (nothing past it: no divider).
        let horizonRaw = newChat.flatMap { model?.graph.chats.chat(id: $0)?.read_horizon }
        let cheap = TimelineSnapshot.items(messages: messages, failed: failed, scope: scope,
                                           firstUnreadID: TimelineSnapshot.firstUnreadID(in: messages,
                                                                                         horizonRaw: horizonRaw))
        // Hidden timelines run the same pass — coalescing plus the
        // affected-IDs reuse below keep bursts cheap without ever
        // leaving rows, table and geometry inconsistent with each other.
        guard isViewLoaded else {
            items = cheap
            return
        }
        // A conversation switch drops per-chat caches (keys, prefetch
        // generations) so the new chat never reuses the old one's rows.
        let chatChanged = newChat != chatID
        if chatChanged {
            rowKeys = [:]
            prefetchRevs = [:]
        }
        // Transient state belongs to the old conversation: a pending
        // jump, keyboard pin, or marked row must not fire in the new one.
        // A first open (no old chat) keeps its pre-load jump.
        if chatChanged, chatID != nil {
            pendingJump = nil
            pendingKeyboardID = nil
            alertTargetID = nil
            reactionTargetID = nil
            if let pop = reactionPopover {
                reactionPopover = nil
                pop.close()
            }
        }
        prefetchUnseen(messages: messages, cheap: cheap)
        let oldRevisions = Dictionary(items.map { ($0.id, $0.revision) }, uniquingKeysWith: { a, _ in a })
        let next = rowsWithState(cheap, messages: messages, reuseRows: reuseRows && !chatChanged,
                                 oldRevisions: oldRevisions)
        ensureWidth()
        if chatChanged || items.isEmpty {
            chatID = newChat
            highlightID = nil
            pinnedToBottom = true
            newWhileAway = 0
            updateJumpButton()
            items = next
            heightDirty = true
            premeasure(next)
            table.reloadData()
            scrollToBottom()
            retryPendingJump()
            retryPendingReaction()
            retryPendingKeyboard()
            reportViewingLatest(messages)
            return
        }
        let anchor = updateAnchor()
        let oldItems = items
        // The jump strip counts appended messages, not last-item changes:
        // a batch of ten counts ten (not one), and posts ending in a
        // thread-summary row still count their messages.
        if !pinnedToBottom {
            let arrived = Self.arrivedMessageIDs(next: next, old: oldItems)
            if !arrived.isEmpty {
                newWhileAway += arrived.count
                updateJumpButton()
            }
        }
        let diff = next.map(\.id).difference(from: oldItems.map(\.id))
        premeasure(next)
        items = next
        heightDirty = true
        if !diff.isEmpty {
            table.beginUpdates()
            for change in diff {
                switch change {
                case .remove(let offset, _, _):
                    table.removeRows(at: IndexSet(integer: offset), withAnimation: [])
                case .insert(let offset, _, _):
                    table.insertRows(at: IndexSet(integer: offset), withAnimation: [])
                }
            }
            table.endUpdates()
        }
        var changed = IndexSet()
        for (i, item) in next.enumerated() {
            if let r = oldRevisions[item.id], r != item.revision { changed.insert(i) }
        }
        if !changed.isEmpty {
            table.noteHeightOfRows(withIndexesChanged: changed)
            table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
        }
        restore(anchor)
        retryPendingJump()
        retryPendingReaction()
        retryPendingKeyboard()
        reportViewingLatest(messages)
    }

    /// Builds each message row's data and folds its extra state into the
    /// item revision, so the diff reloads (and re-measures) exactly the
    /// rows whose receipts, translation, pin, or save state changed.
    /// Merges `files` into the chip index when they belong to this
    /// timeline's conversation; true when a new attachment id arrived.
    @discardableResult
    private func noteSharedFiles(_ files: [SharedFile], chat: String?) -> Bool {
        guard let chat, chat == conv.chatID else { return false }
        if docChatID != chat {
            docChatID = chat
            docIndex = [:]
            docGen += 1
        }
        var added = false
        for (id, f) in InlineDocs.index(files: files) where docIndex[id] != f {
            docIndex[id] = f
            added = true
        }
        if added { docGen += 1 }
        return added
    }

    /// Cheap side-store inputs for one row: everything rowsWithState
    /// reads besides the message itself. Equal keys mean the cached
    /// MessageRowData is still current, so a coalesced side refresh
    /// rebuilds only the rows whose inputs changed (affected IDs only).
    private struct RowSideKey: Equatable {
        var rev: Int
        var send: SendState
        var deleteFailed: Bool
        var pinned: Bool
        var saved: Bool
        var translation: TranslatedEntry?
        var receipt: ReceiptDisplay
        var docs: [InlineDoc]
        var poll: String?
        /// A quote re-renders when the quoted message does.
        var parentRev: Int?
        /// File chips re-resolve when the shared index mutates.
        var docGen: Int
    }

    /// The card vote/error lines folded into the row revision (one
    /// computation shared by the reuse key and the rebuild). Chat
    /// scoped: the same message id in two chats resolves (and tallies)
    /// each chat's own ballot, never the other's.
    private static func pollState(for m: ChatMessage, id: String, chatID: String?) -> String? {
        let content = MessageRender.bubbleText(for: m)
        guard PollInfo.isFallbackText(content) || PollRegistry.poll(messageID: id, chatID: chatID) != nil,
              let poll = PollRegistry.resolve(messageID: id, content: content, raw: m.raw, chatID: chatID)
        else { return nil }
        let mine = PollRegistry.myVote(messageID: id, chatID: chatID).sorted().joined(separator: ",")
        let counts = (PollRegistry.tally(messageID: id, chatID: chatID) ?? [])
            .map { "\($0.option.id)=\($0.votes)" }.joined(separator: ",")
        let voters = PollRegistry.ballotCount(messageID: id, chatID: chatID)
        return "\(poll.question)|\(poll.options.map(\.text).joined(separator: "|"))"
            + "|\(poll.allowMultiple)|\(poll.closed)|\(mine)|\(counts)|\(voters)"
    }

    /// Prefetches only unseen content revisions: receipt bursts never
    /// re-walk history (an edited message re-prefetches on its new
    /// revision; unknown revisions always fetch).
    private func prefetchUnseen(messages: [ChatMessage], cheap: [TimelineItem]) {
        guard let media = services?.media else { return }
        var revs: [String: Int] = [:]
        revs.reserveCapacity(cheap.count)
        for item in cheap {
            if case .message(let id, let rev, _) = item { revs[id] = rev }
        }
        let fresh = messages.filter { m in revs[m.id].map { prefetchRevs[m.id] != $0 } ?? true }
        guard !fresh.isEmpty else { return }
        media.prefetch(fresh)
        for m in fresh {
            if let r = revs[m.id] { prefetchRevs[m.id] = r }
        }
    }

    private func rowsWithState(_ list: [TimelineItem], messages: [ChatMessage],
                               reuseRows: Bool, oldRevisions: [String: Int]) -> [TimelineItem] {
        let chat = conv.chatID
        let docs = docChatID == chat ? docIndex : [:]
        // "Seen by" is a chat receipt: channel posts and threads have none.
        let receiptTarget = scope == .conversation ? TimelineRowState.receiptTarget(messages, failed: failed) : nil
        var receipt = ReceiptDisplay.none
        if let target = receiptTarget {
            // Before the list row is known, more than one other sender
            // means a group (a 1:1 reads "Seen", never "Seen by 1").
            let isGroup = chat.flatMap { model?.graph.chats.chat(id: $0) }?.is_group
                ?? (Set(messages.lazy.filter { !$0.isOwn }.map(\.sender)).count > 1)
            var readers: [String] = []
            if let r = model?.app?.receipts, let chat {
                var pos: [String: Int] = [:]
                for (i, m) in messages.enumerated() where pos[m.id] == nil { pos[m.id] = i }
                readers = r.readers(chatID: chat, messageID: target, position: pos)
            }
            let enabled = !(model?.app?.ghost.shouldSuppressReceipts ?? false)
            receipt = ReceiptDisplay.resolve(isOwn: true, failed: false,
                                             isChannel: ChannelTabsStore.isChannelID(chat ?? ""),
                                             receiptsEnabled: enabled, isGroup: isGroup, readers: readers)
        }
        let pins = model?.graph.pinnedMessages
        let saves = model?.graph.savedMessages
        var revs: [String: Int] = [:]
        revs.reserveCapacity(list.count)
        for item in list {
            if case .message(let id, let rev, _) = item { revs[id] = rev }
        }
        var data: [String: MessageRowData] = [:]
        data.reserveCapacity(list.count)
        var keys: [String: RowSideKey] = [:]
        keys.reserveCapacity(list.count)
        var unmatched: [String] = []
        let out = list.map { item -> TimelineItem in
            guard case .message(let id, let rev, let header) = item, let m = messagesByID[id] else { return item }
            let send = SendState.of(m, failed: failed)
            let delF = deleteFailed.contains(id)
            let pin = pins?.isPinned(chatID: chat, messageID: id) ?? false
            let sav = saves?.isSaved(chatID: chat, messageID: id) ?? false
            let entry = services?.translation.entry(for: id)
            let rcpt: ReceiptDisplay = id == receiptTarget ? receipt : .none
            let poll = Self.pollState(for: m, id: id, chatID: chat)
            let refs = InlineDocs.refs(fromRaw: m.raw)
            let chips = refs.isEmpty || docs.isEmpty ? [] : InlineDocs.resolve(refs: refs, filesByAttachmentID: docs)
            let key = RowSideKey(rev: rev, send: send, deleteFailed: delF, pinned: pin, saved: sav,
                                 translation: entry, receipt: rcpt, docs: chips, poll: poll,
                                 parentRev: m.reply_to.flatMap { revs[$0] }, docGen: docGen)
            let row: MessageRowData
            let combined: Int
            // `oldRevisions` is keyed by item id (`msg:<id>`), while rows
            // are keyed by message id — look the old revision up by the
            // item's own id.
            if reuseRows, let old = rowData[id], let oldRev = oldRevisions[item.id], rowKeys[id] == key {
                row = old
                combined = oldRev
            } else {
                // Polls lane: fold the card's vote state into the revision
                // so voting re-measures the row (the results/error lines
                // change its height).
                rowBuildCount += 1
                row = MessageRowData(
                    message: m, showsHeader: header, send: send,
                    quote: TimelineSnapshot.showsQuote(m, scope: scope) ? TimelineRowState.quote(for: m, in: messagesByID) : nil,
                    receipt: rcpt, translation: entry,
                    isPinned: pin, isSaved: sav,
                    ownName: ownName, chatID: chat,
                    bubble: RowBubble.of(m, scope: scope),
                    docs: chips, deleteFailed: delF,
                    pollState: poll)
                combined = TimelineRowState.combine(rev, row.extraRevision)
            }
            data[id] = row
            keys[id] = key
            if chips.count < min(refs.count, InlineDocs.maxRows), !failed.contains(id) { unmatched.append(id) }
            return .message(id: id, revision: combined, showsHeader: header)
        }
        rowData = data
        rowKeys = keys
        lookUpAttachments(unmatched)
        return out
    }

    /// File chips past the Shared list's first page: once that page has
    /// landed for this conversation, each message whose attachment refs
    /// still miss is looked up by message id (the store asks once per
    /// message). Live only; thread replies have no lookup path.
    private func lookUpAttachments(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        if case .thread = scope { return }
        guard model?.options.demo != true, let shared = model?.app?.shared, let chat = conv.chatID,
              shared.chatID == chat, shared.state != .loading else { return }
        for id in ids { shared.resolveAttachments(chatID: chat, messageID: id) }
    }

    private func premeasure(_ list: [TimelineItem]) {
        for item in list { _ = height(of: item) }
    }

    // MARK: heights

    private var scale: Double { model?.textScale ?? 1.0 }
    /// Density ordinal in the height key: Compact rows measure shorter.
    private var densityKey: Int { model?.messageDensity == .compact ? 1 : 0 }

    private func ensureWidth() {
        let w = table.bounds.width > 0 ? table.bounds.width : scroll.contentSize.width
        if measureWidth == 0 { measureWidth = w > 0 ? w : 600 }
    }

    private func height(of item: TimelineItem) -> CGFloat {
        let key = RowHeightKey(id: item.id, revision: item.revision, width: measureWidth, scale: scale, density: densityKey)
        return heights.height(for: key) {
            sizer.rootView = Hosting.root(content(for: item, highlighted: false), model: model)
            return sizer.sizeThatFits(in: NSSize(width: measureWidth, height: .greatestFiniteMagnitude)).height
        }
    }

    private func content(for item: TimelineItem, highlighted: Bool, marked: Bool = false,
                         fills: Bool = false) -> TimelineRowContent {
        let marked = marked || (item.messageID != nil && item.messageID == selectedID)
        return TimelineRowContent(item: item, row: item.messageID.flatMap { rowData[$0] },
                           highlighted: highlighted || marked, staticHighlight: staticHighlight || marked,
                           actions: actions, channelID: conv.chatID, fills: fills)
    }

    /// Re-measure once when the width settles (never during live resize).
    /// Not re-entrant: re-measuring lays the table out, which can move
    /// its frame and post the frame notification that calls this again
    /// (a narrow pane toggling the scroller recursed until the stack
    /// overflowed). The outer call loops instead, at most 3 passes.
    private func widthSettled() {
        guard !settlingWidth else { return }
        settlingWidth = true
        defer { settlingWidth = false }
        for _ in 0..<3 {
            let w = table.bounds.width
            guard w > 0, abs(w - measureWidth) >= 1 else { return }
            let anchor = updateAnchor()
            measureWidth = w
            heights.retain(width: w, scale: scale, density: densityKey)
            heightDirty = true
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<items.count))
            // Rows already on screen lay out again at the settled width
            // (same content, so nothing flashes).
            let visible = table.rows(in: table.visibleRect)
            // Only rows whose cell is not already at the width (a steady
            // split-divider drag reloads nothing).
            let off = (visible.location ..< visible.location + visible.length).filter { row in
                guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) else { return false }
                return abs(cell.frame.width - w) >= 1
            }
            if !off.isEmpty {
                table.reloadData(forRowIndexes: IndexSet(off), columnIndexes: IndexSet(integer: 0))
            }
            restore(anchor)
        }
    }

    private var settlingWidth = false

    override func viewDidLayout() {
        super.viewDidLayout()
        fitColumn()
        if !view.inLiveResize { widthSettled() }
        retryPendingJump()
    }

    /// The one column spans the table. Uniform autoresizing only adds the
    /// table's size change to the column, so a column created before the
    /// table had its width (a window built around its content, CHATSYNC3)
    /// stayed narrower than the rows were measured at: cells laid the
    /// bubbles out narrow, wrapped, over their neighbors.
    private func fitColumn() {
        guard let column = table.tableColumns.first else { return }
        let w = table.bounds.width
        if w > 0, abs(column.width - w) >= 1 { column.width = w }
    }

    private var lastScale: Double = 1.0
    private var lastDensity: MessageDensity = .comfortable

    /// A new scope (another thread) rebuilds like a new chat (P2c).
    /// Row keys are scope-sensitive (quotes, bubbles), so they reset.
    /// Pending transient state (jump, keyboard pin) belongs to the old
    /// scope and never fires in the new one.
    func setScope(_ s: TimelineScope) {
        guard s != scope else { return }
        scope = s
        items = []
        rowKeys = [:]
        pendingJump = nil
        pendingKeyboardID = nil
        apply(messages: conv.messages)
    }

    /// New message ids in `next` not present in `old`, each counted once
    /// (duplicate deliveries never inflate the count): the jump strip
    /// counts appended messages, not changes to the last item.
    nonisolated static func arrivedMessageIDs(next: [TimelineItem], old: [TimelineItem]) -> [String] {
        var seen = Set(old.compactMap(\.messageID))
        var out: [String] = []
        for item in next {
            guard let id = item.messageID, seen.insert(id).inserted else { continue }
            out.append(id)
        }
        return out
    }

    /// Text size changed (View ▸ Zoom): re-measure every row once.
    func scaleChanged(_ s: Double) {
        guard s != lastScale else { return }
        lastScale = s
        guard isViewLoaded, !items.isEmpty else { return }
        let anchor = updateAnchor()
        heights.retain(width: measureWidth, scale: s, density: densityKey)
        heightDirty = true
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<items.count))
        restore(anchor)
    }

    /// Message density changed (Settings ▸ Chats): re-measure every row once.
    func densityChanged(_ d: MessageDensity) {
        guard d != lastDensity else { return }
        lastDensity = d
        guard isViewLoaded, !items.isEmpty else { return }
        let anchor = updateAnchor()
        heights.retain(width: measureWidth, scale: scale, density: d == .compact ? 1 : 0)
        heightDirty = true
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<items.count))
        restore(anchor)
    }

    /// The window's live resize ended: re-measure once.
    private func liveResizeEnded(_ note: Notification) {
        guard let w = note.object as? NSWindow, w === view.window else { return }
        widthSettled()
    }

    // MARK: scrolling

    private func rows() -> [ScrollAnchor.Row] {
        let visible = scroll.contentView.bounds
        let range = table.rows(in: visible)
        guard range.length > 0 else { return [] }
        return (range.location..<(range.location + range.length)).map { i in
            let r = table.rect(ofRow: i)
            return ScrollAnchor.Row(id: items[i].id, minY: r.minY, maxY: r.maxY)
        }
    }

    /// Anchor for an update: a timeline pinned to the newest message
    /// stays pinned whatever the geometry did (first layout, window or
    /// pane resize, text size); otherwise the visible row keeps its place.
    private func updateAnchor() -> ScrollAnchor {
        pinnedToBottom ? .pinnedToBottom : captureAnchor()
    }

    private func captureAnchor() -> ScrollAnchor {
        let b = scroll.contentView.bounds
        return ScrollAnchor.capture(visibleMinY: b.minY, visibleHeight: b.height,
                                    contentHeight: table.frame.height, rows: rows())
    }

    private func restore(_ anchor: ScrollAnchor) {
        fitShortThread()
        table.layoutSubtreeIfNeeded()
        let b = scroll.contentView.bounds
        let contentHeight = table.frame.height
        let origin = ScrollAnchor.restoreOriginY(anchor, contentHeight: contentHeight, visibleHeight: b.height) { id in
            guard let i = self.items.firstIndex(where: { $0.id == id }) else { return nil }
            let r = self.table.rect(ofRow: i)
            return (r.minY, r.maxY)
        }
        guard var y = origin else { return }
        // Pinned: the bottom inset stays visible under the newest row.
        if case .pinnedToBottom = anchor, contentHeight > b.height { y += scroll.contentInsets.bottom }
        guard abs(y - b.minY) >= 0.5 else { return }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func scrollToBottom() { restore(.pinnedToBottom) }

    private func viewportChanged() {
        guard isViewLoaded, !items.isEmpty else { return }
        if pinnedToBottom { scrollToBottom() } else { fitShortThread() }
        retryPendingJump()
    }

    /// Bottom-anchors a thread shorter than the viewport: row 0 takes
    /// the slack and the scroll view drops its insets (nothing to
    /// scroll, no scroller). A thread that overflows gets the normal
    /// insets and no slack. Idempotent; heights come from the cache,
    /// summed once per content change (not once per call).
    private func fitShortThread() {
        let clipH = scroll.contentView.frame.height
        guard clipH > 0 else { return }
        if heightDirty {
            naturalHeight = items.reduce(CGFloat(0)) { $0 + height(of: $1) }
            heightDirty = false
        }
        let natural = naturalHeight
        let pad = Self.overflowInsets.top + Self.overflowInsets.bottom
        let fits = !items.isEmpty && natural + pad <= clipH
        // A thread reads from its root down: it heads the pane (§6.3),
        // so only chats and Posts sit on the composer.
        let slack = fits && !scope.isThread ? (clipH - natural - Self.fitBottomGap).rounded(.down) : 0
        let insets = fits ? NSEdgeInsetsZero : Self.overflowInsets
        if scroll.contentInsets.top != insets.top || scroll.contentInsets.bottom != insets.bottom {
            scroll.contentInsets = insets
        }
        if scroll.hasVerticalScroller == fits { scroll.hasVerticalScroller = !fits }
        let old = topSlack
        topSlack = slack
        // Re-notify only when the slack moved or a shift moved it to a
        // new row 0 (same slack, same holder: nothing to tell the table).
        let firstID = items.first?.id
        if old != slack || (slack > 0 && slackRowID != firstID), !items.isEmpty {
            slackRowID = slack > 0 ? firstID : nil
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<items.count))
            let visible = table.rows(in: scroll.contentView.bounds)
            for i in visible.location..<(visible.location + visible.length) {
                (table.view(atColumn: 0, row: i, makeIfNecessary: false) as? TimelineCell)?
                    .top.constant = i == 0 ? slack : 0
            }
        }
    }

    /// Selection API (CALTEAMS): the row whose detail another pane shows
    /// (the open thread's root post) keeps a static highlight, so the
    /// two panes read as linked (HIG split views: persistent selection).
    private var selectedID: String?

    func setSelected(_ messageID: String?) {
        guard messageID != selectedID else { return }
        let rows = IndexSet([selectedID, messageID].compactMap { m in
            m.flatMap { m in items.firstIndex { $0.messageID == m } }
        })
        selectedID = messageID
        guard isViewLoaded, !rows.isEmpty else { return }
        table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
    }

    /// Jump API: center the row and highlight it; a row not yet loaded
    /// is retried after the next update (the store pages toward it).
    func jump(to target: String) {
        let messageID = TimelineSnapshot.visibleTarget(target, scope: scope, in: messagesByID)
        let id = "msg:\(messageID)"
        guard let i = items.firstIndex(where: { $0.id == id }) else {
            pendingJump = messageID
            return
        }
        // No viewport yet (Activity/Search open the pane with the target
        // already set): a jump now lands against a zero-size clip and
        // the first real layout leaves the timeline mid-thread. Hold it
        // (not pinned, so layout never re-pins the newest row) and land
        // it once the pane has its size.
        guard scroll.contentView.bounds.height > 0, table.bounds.width > 0 else {
            pendingJump = messageID
            pinnedToBottom = false
            return
        }
        pendingJump = nil
        let old = highlightID.flatMap { h in items.firstIndex(where: { $0.messageID == h }) }
        highlightID = messageID
        var rows = IndexSet(integer: i)
        if let old { rows.insert(old) }
        table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
        restore(.jump(id: id))
        // A jump leaves the newest message: the timeline is pinned only
        // if the target landed at the bottom anyway, so a later frame
        // change (layout, composer growth) keeps the target in view
        // instead of re-pinning to the newest row.
        let b = scroll.contentView.bounds
        pinnedToBottom = table.frame.height - b.maxY <= 24
        if !pinnedToBottom { newWhileAway = 0 }
        updateJumpButton()
        // The sink runs inside the store's willSet: clearing here would be
        // overwritten by the setter, so the handled target clears on the
        // next main-actor turn (state cleanup only, not layout).
        Task { @MainActor [conv] in
            if conv.jumpTargetID == target { conv.clearJumpTarget() }
        }
    }

    /// Message ids of the rows inside the visible viewport (tests).
    var visibleMessageIDs: [String] {
        let r = table.rows(in: scroll.contentView.bounds)
        guard r.length > 0 else { return [] }
        return (r.location..<(r.location + r.length)).compactMap { items[$0].messageID }
    }

    private func retryPendingJump() {
        if let p = pendingJump { jump(to: p) }
    }

    /// Evidence selection: select + scroll the row into view, without
    /// the jump's highlight and pin side effects.
    private func retryPendingKeyboard() {
        guard let p = pendingKeyboardID, let chat = conv.chatID, isViewLoaded,
              items.contains(where: { $0.messageID == p }) else { return }
        pendingKeyboardID = nil
        actions?.keyboard.select(chatID: chat, messageID: p)
        if let i = items.firstIndex(where: { $0.messageID == p }) {
            table.scrollRowToVisible(i)
        }
    }

    /// History paging near the top (user scroll, not a view-appearance
    /// fetch; the store dedupes in-flight pages). Prefetches once the
    /// viewport is within one screen of the top (histload), so the
    /// older page usually lands before the top is reached; the prepend
    /// keeps the visible rows in place (anchor restore in `apply`).
    private func scrolled() {
        // No hover toolbar while content moves under the pointer.
        actions?.hover.scrolled()
        let b = scroll.contentView.bounds
        // A size change is a resize, not a scroll: keep the pinned state
        // (and the bottom) instead of reading it from the new geometry.
        if b.size != lastClipSize {
            lastClipSize = b.size
            if pinnedToBottom { scrollToBottom() }
            return
        }
        let pinned = table.frame.height - b.maxY <= 24
        if pinned != pinnedToBottom {
            pinnedToBottom = pinned
            if pinned { newWhileAway = 0 }
            updateJumpButton()
            if pinned { reportViewingLatest() }
        }
        guard Self.shouldPrefetchOlder(offsetFromTop: b.minY, viewportHeight: b.height),
              conv.canLoadMore, !conv.loadingMore,
              !items.isEmpty else { return }
        conv.loadMore()
    }

    /// Older-page prefetch gate: within one viewport (at least 120pt)
    /// of the top. Pure, testable.
    nonisolated static func shouldPrefetchOlder(offsetFromTop: CGFloat, viewportHeight: CGFloat) -> Bool {
        offsetFromTop < max(120, viewportHeight)
    }

    private func updateJumpButton() {
        guard let jumpHost else { return }
        let hidden = pinnedToBottom || items.isEmpty
        jumpHost.isHidden = hidden
        jumpHost.rootView = Hosting.root(JumpToLatestButton(count: newWhileAway) { [weak self] in
            self?.jumpToLatest()
        }, model: model)
        // The button sits in its own strip under the scroll view: the
        // viewport ends above it, so no message text runs under it. The
        // strip only shows while unpinned, and the viewport shrinks from
        // the bottom, so visible rows keep their place.
        let strip = hidden ? 0 : jumpHost.fittingSize.height
        if let scrollBottom, abs(scrollBottom.constant + strip) >= 0.5 { scrollBottom.constant = -strip }
    }

    private func jumpToLatest() {
        scrollToBottom()
        pinnedToBottom = true
        newWhileAway = 0
        updateJumpButton()
        reportViewingLatest()
    }

    /// CHATSYNC S3a: tell the app this chat's newest message is on screen.
    /// The app sends the Teams read position only when the gate holds
    /// (open chat or pop-out, key window of the active app, pinned to the
    /// newest row, first page loaded) — never from a hidden timeline.
    /// `shown` = the rows `apply` just laid out: the store's sink fires in
    /// willSet, so `conv.messages` still holds the previous list there.
    /// What is on screen is what counts as read (a cached first paint
    /// included; a newer page re-reports).
    private func reportViewingLatest(_ shown: [ChatMessage]? = nil) {
        guard case .conversation = scope, isViewLoaded, let window = view.window,
              window.isVisible, !window.isMiniaturized else { return }
        let rows = shown ?? conv.messages
        let report = ViewingLatest(chatID: conv.chatID, messages: rows, windowActive: window.isKeyWindow,
                                   atLatest: pinnedToBottom, loaded: !rows.isEmpty)
        if let viewingLatestSink { return viewingLatestSink(report) }
        model?.app?.noteViewingLatest(chatID: report.chatID, messages: report.messages,
                                      windowActive: report.windowActive, atLatest: report.atLatest,
                                      loaded: report.loaded)
    }

    /// One "newest message on screen" report (`reportViewingLatest`).
    struct ViewingLatest {
        let chatID: String?
        let messages: [ChatMessage]
        /// The timeline's window is key (a background pop-out is not).
        let windowActive: Bool
        let atLatest: Bool
        let loaded: Bool
    }

    /// Where reports go instead of the app's read gate (tests record them).
    var viewingLatestSink: ((ViewingLatest) -> Void)?

    // MARK: NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard items.indices.contains(row) else { return 1 }
        return height(of: items[row]) + (row == 0 ? topSlack : 0)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let item = items[row]
        let c = content(for: item, highlighted: item.messageID != nil && item.messageID == highlightID,
                        marked: item.messageID != nil && item.messageID == markedID, fills: true)
        let cell = tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? TimelineCell
            ?? TimelineCell(content: c, model: model)
        cell.host.rootView = Hosting.root(c, model: model)
        cell.top.constant = row == 0 ? topSlack : 0
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    /// Evidence captures only (demo): a timeline scrolled into its
    /// history can cut through its top row, leaving a sender name half
    /// under the pane header. Scroll up to the start of that run (its
    /// header row or day separator) so the top shows a whole header.
    /// A bottom-pinned timeline stays put: scrolling it up would push the
    /// newest bubble under the composer divider, and the newest message
    /// with its bottom inset is what an open chat must show.
    func evidenceRevealTopHeader() {
        let b = scroll.contentView.bounds
        guard !items.isEmpty, !pinnedToBottom, table.frame.height > b.height else { return }
        let top = b.minY + scroll.contentInsets.top
        let cut = table.row(at: NSPoint(x: 1, y: top))
        guard cut >= 0, table.rect(ofRow: cut).minY < top - 0.5 else { return }
        let start = (0...cut).reversed().first { i in
            switch items[i] {
            case .message(_, _, let header): header
            case .daySeparator: true
            default: false
            }
        } ?? cut
        let y = table.rect(ofRow: start).minY - scroll.contentInsets.top
        // A deliberate scroll, not a resize: no re-pin to the bottom.
        lastClipSize = b.size
        pinnedToBottom = false
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Evidence geometry (§11.4): rows whose laid-out height differs
    /// from a fresh measure at the current width (stale = clip/overlap),
    /// row 0's header, slack and top.
    func geometryAudit() -> String {
        let w = table.bounds.width
        var stale = 0
        var worst: CGFloat = 0
        for (i, item) in items.enumerated() {
            sizer.rootView = Hosting.root(content(for: item, highlighted: false), model: model)
            let fresh = sizer.sizeThatFits(in: NSSize(width: w, height: .greatestFiniteMagnitude)).height
            let laid = table.rect(ofRow: i).height - (i == 0 ? topSlack : 0)
            if abs(fresh - laid) >= 1 { stale += 1; worst = max(worst, abs(fresh - laid)) }
        }
        // First message row (after its day separator) shows its header.
        var head0 = false
        if case .message(_, _, let h)? = items.first(where: { $0.messageID != nil }) { head0 = h }
        let y0 = items.isEmpty ? 0 : Int(table.rect(ofRow: 0).minY)
        // Materialized cells narrower or wider than the rows were measured
        // at (the heights above cannot see this).
        let colW = table.tableColumns.first?.width ?? 0
        var cellsOff = 0
        let visible = table.rows(in: table.visibleRect)
        for r in visible.location ..< visible.location + visible.length {
            if let cell = table.view(atColumn: 0, row: r, makeIfNecessary: false), abs(cell.frame.width - w) >= 1 {
                cellsOff += 1
            }
        }
        return "scope=\(scope) rows=\(items.count) w=\(Int(w)) stale=\(stale) maxDelta=\(Int(worst)) "
            + "head0=\(head0) slack=\(Int(topSlack)) row0y=\(y0) clipY=\(Int(scroll.contentView.bounds.minY)) "
            + "clipH=\(Int(scroll.contentView.bounds.height)) contentH=\(Int(table.frame.height)) "
            + "hiddenBelow=\(Int(table.frame.height - scroll.contentView.bounds.maxY)) "
            + "insetB=\(Int(scroll.contentInsets.bottom)) pinned=\(pinnedToBottom) measureW=\(Int(measureWidth)) "
            + "colW=\(Int(colW)) cellsOff=\(cellsOff)"
    }
}

/// SwiftUI bridge for the timeline island.
struct TimelineRepresentable: NSViewControllerRepresentable {
    let conv: ConversationStore
    var scope: TimelineScope = .conversation
    /// Row shown selected (static highlight), e.g. the open thread's root.
    var selectedID: String?
    @Environment(\.windowModel) private var model
    @Environment(\.contentTextScale) private var scale
    @Environment(\.messageDensity) private var density

    func makeNSViewController(context: Context) -> TimelineViewController {
        TimelineViewController(conv: conv, model: model, scope: scope)
    }

    func updateNSViewController(_ vc: TimelineViewController, context: Context) {
        vc.setScope(scope)
        vc.setSelected(selectedID)
        vc.scaleChanged(scale)
        vc.densityChanged(density)
    }
}
