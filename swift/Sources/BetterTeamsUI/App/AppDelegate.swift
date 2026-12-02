// AppDelegate.swift — Better Teams app lifecycle (UI-SPEC §4, §5.7,
// §11.2 App/).
//
// Builds the AppState composition root, the menu bar, and one main
// window. The window's navigation is restored and applied before it is
// first shown (R26). `--demo` skips sign-in. Launch flags: see
// LaunchOptions.swift.
import AppKit
import OstMacCore

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    public let state: AppState
    let options: LaunchOptions
    private(set) var shell: ShellWindowController?
    /// System integration (§9.2, §9.3, §8): Dock badge, notification
    /// routing, incoming-call host, menu bar extra, quick composer.
    private var dockBadge: DockBadge?
    private var notifications: NotificationRouter?
    private var incomingCalls: IncomingCallHost?
    private var statusItem: StatusItemController?
    private var quickComposer: QuickComposerController?

    public init(args: [String]) {
        let options = LaunchOptions(args: args)
        self.options = options
        // Evidence captures stamp demo data from a pinned working-hours
        // moment (set before AppState builds any demo data).
        if options.evidence, options.demo { DemoClock.pinForEvidence() }
        // Core restores its own last chat at startup (SelectionRestore)
        // and would open it over the window's selection. Hand it the
        // chat the window will show so both agree (`--chat` wins there).
        initialChatID = Self.resolvedInitialChatID(args: args, options: options)
        var coreArgs = args
        if !args.contains("--chat"), let id = initialChatID {
            coreArgs += ["--chat", id]
        }
        // `--evidence` without `--demo` never builds live state: the
        // graph is an inert demo one and the app terminates on launch.
        state = Self.isRefusedMode(options) ? AppState(args: ["--demo"]) : AppState(args: coreArgs)
        super.init()
        // Window tabs would merge account windows and add a second
        // "Tab Bar" to the View menu (R26).
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    /// The chat the first window selects, resolved once for both layers
    /// (message §10): explicit `--chat` wins; then the route's chat;
    /// then (demo, non-evidence) the persisted demo selection; then the
    /// demo default. Evidence never consults saved navigation, so
    /// captures are deterministic.
    let initialChatID: String?

    /// `--evidence` without `--demo`: capture never runs on live data.
    /// Checked before live initialization (message §10).
    static func isRefusedMode(_ o: LaunchOptions) -> Bool {
        o.evidence && !o.demo
    }

    /// Capture-only routes install the control view only in their mode.
    static func showsEvidenceControl(route: Route?, options: LaunchOptions) -> Bool {
        route?.head == "evidence" && options.evidence && options.demo
    }

    static func resolvedInitialChatID(args: [String], options: LaunchOptions) -> String? {
        if let i = args.firstIndex(of: "--chat"), i + 1 < args.count { return args[i + 1] }
        if let r = options.route.flatMap(Route.init(string:)) {
            return r.head == "chat" ? r.tail.first : nil
        }
        guard options.demo else { return nil }
        if options.evidence { return DemoData.demoID }
        if let saved = Navigator.loadPersisted("demo"),
           let id = saved.selection[SectionID.chat.key]?.id {
            return id
        }
        return DemoData.demoID
    }

    public func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.build()
        switch options.appearance {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        if Self.isRefusedMode(options) {
            // Capture never runs on live data (§11.4).
            print("EVIDENCE REFUSED: --evidence requires --demo")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        let route = options.route.flatMap(Route.init(string:))
        if options.demo {
            // Demo: every setting lives in memory (never `.standard`).
            AppSettings.useDemoStorage()
            // Demo: card links copy instead of opening (P2#14).
            CardLinks.demoStaysInApp = true
            if options.glassFree { AppSettings.shared.glassFree = true }
        }
        CallEvidence.prepare(options)
        if options.evidence {
            // Frozen at launch: demo data is stamped relative to the
            // same pinned demo moment.
            RelativeClock.shared.pin(DemoClock.now)
        } else {
            RelativeClock.shared.start()
        }
        let wc = ShellWindowController(graph: state, options: options)
        shell = wc
        SettingsWindowController.model = wc.model
        if Self.showsEvidenceControl(route: route, options: options) {
            EvidenceHarness.showControl(in: wc)
        } else if route?.head == "signin", options.demo {
            let port = route?.query["port"].flatMap { Int($0) }
            if route?.query["state"] == "expired-sheet" {
                // Evidence: the Sign In Again sheet (expired prompt) over
                // a working shell (demo scaffolding only; the product
                // presents this sheet from the connection item).
                wc.showShell()
                if options.evidence || Navigator.loadPersisted(wc.model.accountKey) == nil {
                    // Evidence is deterministic: never restore a saved
                    // demo selection for captures.
                    wc.navigator.apply(Route(path: ["chat", DemoData.demoID]))
                }
                wc.presentExpiredSheetForEvidence()
            } else if route?.query["state"] == "web", let port, let url = URL(string: "http://127.0.0.1:\(port)/authorize") {
                wc.showSignIn(evidence: .web(url))
            } else {
                wc.showSignIn(evidence: route?.query["state"] == "code" ? .code("K7QP2M4XD") : .start)
            }
        } else if options.demo || (state.accounts.activeID != nil && !state.explicitSignOut) {
            // msg-s2a: an explicit sign-out in a previous run opens the
            // sign-in window even though accounts remain listed.
            wc.showShell()
            if let route, route.head != "signin" {
                wc.navigator.apply(route)
            } else if options.demo, route?.head != "signin", let chatID = initialChatID {
                // No content route: show the same chat the core
                // preselected (`--chat`, persisted demo selection, or
                // demo default).
                wc.navigator.apply(Route(path: ["chat", chatID]))
            } else if Navigator.loadPersisted(wc.model.accountKey) == nil,
                      let s = SectionID(key: AppSettings.shared.defaultSection) {
                // Settings ▸ General ▸ default section (no saved state).
                wc.navigator.select(section: s)
            }
        } else {
            wc.showSignIn()
        }
        // After content is installed: the content controller resizes
        // the window to its fitting size when it is set.
        wc.placeWindow()
        if options.evidenceActive {
            // Active-appearance capture, requested for unattended runs.
            // ignoringOtherApps: direct-launched evidence instances have no
            // LaunchServices activation, so plain activate() politely
            // declines over another active app and the shot goes inactive.
            wc.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            // No field focused: a key window's text view draws the
            // insertion point and input-source indicator in the shot.
            wc.window?.makeFirstResponder(nil)
            DispatchQueue.main.async { [weak wc] in wc?.window?.makeFirstResponder(nil) }
        } else if options.evidence {
            // Evidence captures run while the owner uses this Mac: order
            // the window in without activating the app or taking key, so
            // no keystroke ever lands in it (ui-shot.sh captures by
            // window id, so occlusion does not matter).
            wc.window?.orderFrontRegardless()
        } else {
            wc.showWindow(nil)
            wc.window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        startSystemIntegration(wc)
        // A forced load error (`state=error`) is the offline failure, so it
        // raises the same connection state the Offline item reads (not a
        // web app's own load error: `Route.forcedConnection`).
        let connection = route?.forcedConnection
        if options.demo, let raw = connection, wc.isShowingShell {
            // Evidence: `<route>?connection=offline|expired` shows the
            // trailing connection item (§5.7) without a live feed.
            wc.setConnection(raw == "expired" ? .expired : raw == "offline" ? .offline : .online)
        }
        if options.demo, route?.query["find"] == "1", wc.isShowingShell {
            // Evidence: `<route>?find=1` is ⌘F (field focused, scoped to
            // the conversation on screen, §5.5).
            wc.navigator.focusSearch(.conversation)
        }
        if options.demo, let route, wc.isShowingShell {
            // Evidence: `settings/<pane>`, `call?state=…&presentation=…`,
            // `help[?topic=…]`, `shortcuts`, calendar routes.
            CatchUpEvidence.apply(route, wc)
            CallEvidence.apply(route, wc)
            HelpEvidence.apply(route, wc)
            CalendarEvidence.apply(route, wc)
        }
        if options.demo, let route, let t = route.query["recapTab"] {
            // Evidence: `?recapTab=notes|recap` opens the recap viewer on that tab.
            MeetingRecapTab.evidenceInitial = MeetingRecapTab.allCases.first { $0.rawValue.lowercased() == t.lowercased() }
        }
        Task {
            await state.startup()
            if wc.isShowingShell {
                // Cold-start deep links queued before the shell
                // existed land now that auth and the window are ready.
                Self.drainPendingDeepLinks(shell: wc)
                wc.navigator.resyncSelection()
            }
            if options.demo, wc.isShowingShell, let route, let name = route.query["sheet"], let s = route.section {
                // Evidence: `<route>?sheet=<name>` opens a section sheet once
                // startup has loaded demo content. Sheet bodies resolve
                // synchronously at presentation time, so presenting before
                // teams load silently drops channel/team sheets.
                // `contact=<name>` names the person for `sheet=contactCard`.
                wc.model.presentSheet(SheetRequest(name, in: s, arg: route.query["contact"]))
            }
            if options.demo, wc.isShowingShell {
                ConversationEvidence.afterStartup(wc.model)
                CatchUpEvidence.afterStartup(wc)
                ChatSyncEvidence.afterStartup(wc)
            }
            if options.demo, wc.isShowingShell, wc.model.nav.section == .files {
                // Evidence: Files popover / Quick Look once the window is up.
                (wc.model.provider(.files) as? FilesSection)?.applyEvidence(wc.model)
            }
            if options.demo, wc.isShowingShell, route?.query["window"] == "eventDetails",
               let id = route?.query["contact"] ?? CalendarSection.current(wc.model).meetingID {
                // Evidence: `<route>?window=eventDetails` opens the pop-out
                // details window (ordered in, never key or activating).
                // The pop-out is the capture's primary window: the main
                // window is ordered out (Settings/call-window pattern) so
                // the READY line and the shot target the pop-out.
                EvidenceHarness.primaryWindow = EventDetailsWindowController.show(eventID: id, wc.model, activate: false)
                wc.window?.orderOut(nil)
            }
            if options.evidence { EvidenceHarness.settle(wc, options: options) }
        }
    }

    /// Dock badge, notification routing, the incoming-call host, the
    /// menu bar extra and the quick composer, for the main window.
    private func startSystemIntegration(_ wc: ShellWindowController) {
        dockBadge = DockBadge(model: wc.model, tile: options.evidence ? nil : NSApp.dockTile)
        notifications = NotificationRouter(shell: wc)
        if let store = wc.model.app?.call { incomingCalls = IncomingCallHost(model: wc.model, store: store) }
        statusItem = StatusItemController(shell: wc)
        quickComposer = QuickComposerController(shell: wc)
    }

    /// Dock menu (§9.2): New Chat, Set Status ▸, up to five unread chats.
    public func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let wc = shell, wc.isShowingShell else { return nil }
        return DockMenu.build(wc)
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { shell?.window?.makeKeyAndOrderFront(nil) }
        return true
    }

    /// `betterteams://` links (§5.1 deep links, SPECFIX-P2 #12): a
    /// section route applies in the main window (brought forward); a
    /// wrapped `betterteams://open?url=` link routes like a pasted link
    /// (native/refused/system). Anything else under the scheme is ignored.
    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { Self.openDeepLink(url, shell: shell) }
    }

    /// Cold-launch deep links (msg-s2d M17): `application(_:open:)`
    /// can arrive before the shell exists. Valid links wait here
    /// (bounded) until auth and the correct window are ready; anything
    /// else is ignored as before.
    static var pendingDeepLinks: [URL] = []
    private static let maxPendingDeepLinks = 10

    static func openDeepLink(_ url: URL, shell: ShellWindowController?) {
        guard let shell else {
            if deepLinkRoute(url) != nil || deepLinkWrappedURL(url) != nil {
                pendingDeepLinks.append(url)
                if pendingDeepLinks.count > maxPendingDeepLinks {
                    pendingDeepLinks.removeFirst(pendingDeepLinks.count - maxPendingDeepLinks)
                }
            }
            return
        }
        drainPendingDeepLinks(shell: shell)
        applyDeepLink(url, shell: shell)
    }

    /// Apply every queued cold-launch link, oldest first, then clear.
    /// Only for a ready window (auth done, shell showing) — callers
    /// check `isShowingShell` first.
    static func drainPendingDeepLinks(shell: ShellWindowController) {
        let queued = pendingDeepLinks
        pendingDeepLinks = []
        for url in queued { applyDeepLink(url, shell: shell) }
    }

    private static func applyDeepLink(_ url: URL, shell: ShellWindowController) {
        if let route = deepLinkRoute(url) {
            NSApp.activate()
            shell.window?.makeKeyAndOrderFront(nil)
            shell.navigator.apply(route.strippingEvidenceModifiers())
        } else if let wrapped = deepLinkWrappedURL(url) {
            TeamsLinkRouter.open(wrapped)
        }
    }

    /// The section route a `betterteams://` URL names (test seam, pure).
    /// Nil for other schemes, section-less routes, and bare prefixes.
    static func deepLinkRoute(_ url: URL) -> Route? {
        guard url.scheme?.lowercased() == "betterteams",
              let route = Route(string: url.absoluteString),
              route.section != nil else { return nil }
        return route
    }

    /// The link wrapped in `betterteams://open?url=` (test seam, pure).
    /// Nil unless the wrapper is exact (host `open`, empty path) and
    /// the inner URL carries a scheme the router can place (msg-s2d
    /// M17): Microsoft links (native/refused) plus the system-handoff
    /// schemes. Anything else under the scheme is ignored.
    static let deepLinkInnerSchemes: Set<String> = [
        "https", "http", "msteams", "msteams-beta", "file", "mailto", "tel",
    ]

    static func deepLinkWrappedURL(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "betterteams",
              url.host?.lowercased() == "open",
              url.path.isEmpty || url.path == "/",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let inner = items.first(where: { $0.name == "url" })?.value,
              let wrapped = URL(string: inner),
              let scheme = wrapped.scheme?.lowercased(),
              Self.deepLinkInnerSchemes.contains(scheme),
              scheme != "https" && scheme != "http" || wrapped.host != nil
        else { return nil }
        return wrapped
    }

    public func applicationWillTerminate(_ notification: Notification) {
        state.shutdown()
    }
}
