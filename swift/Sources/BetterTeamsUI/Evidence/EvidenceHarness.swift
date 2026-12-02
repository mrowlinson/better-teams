// EvidenceHarness.swift — visual-evidence harness (UI-SPEC §11.4).
//
// Demo only. After the route is applied and startup finishes, waits for
// the stores to settle and the window to display, then prints
//   EVIDENCE READY route=<r> appearance=<a> windowID=<n> settled=true|false rect=<x,y,w,h>
// (10 s hard cap). `rect` is the window plus its popovers and sheets,
// in screen-capture coordinates (points, top-left origin), so a region
// capture shows exactly the window with what floats over it. The window stays frontmost at a fixed origin until
// killed. `--evidence-out` also writes an in-process snapshot.
import AppKit
import WebKit
import OstMacCore
import SwiftUI

@MainActor
enum EvidenceHarness {
    /// The route's primary window when it is not the main window
    /// (Settings, the separate call window; `CallEvidence`).
    static weak var primaryWindow: NSWindow?

    /// Positive control (`evidence/control`): a fixed test card.
    static func showControl(in wc: ShellWindowController) {
        wc.window?.contentViewController = Hosting.controller(EvidenceControlView(), role: .pane, model: wc.model)
        wc.window?.title = "Evidence Control"
        wc.window?.setContentSize(wc.model.options.windowSize ?? NSSize(width: 1280, height: 820))
    }

    /// Harness reuse (message.md §10): drop the routes' one-shot fixture
    /// choices so a reused harness starts clean. Called at settle() start,
    /// before the route applies its own pins. Launch-level pins (the
    /// RelativeClock/DemoClock evidence moment) are NOT touched.
    static func resetFixtures() {
        CardDemo.expandShowCards = false
        AIPane.demoAvailability = nil
        MessageHover.evidence.shownID = nil
        ContactHover.shared.pinnedName = nil
    }

    static func settle(_ wc: ShellWindowController, options: LaunchOptions) {
        resetFixtures()
        // `hover=<messageID>`: pin that message's hover toolbar for the capture.
        MessageHover.evidence.shownID = options.route.flatMap(Route.init(string:))?.query["hover"]
        // `contact=<name>`: pin that person's hover card (also inside the
        // New Chat sheet); with `sheet=contactCard` it names the full card.
        let query = options.route.flatMap(Route.init(string:))?.query
        if query?["sheet"] != ContactActions.sheetName { ContactHover.shared.pinnedName = query?["contact"] }
        // `drafts=1` (DRAFTS lane): seed the demo scheduled queue with
        // formatted samples so captures show WYSIWYG drafts.
        if query?["drafts"] == "1" { seedDrafts(wc) }
        // `copilot=<state>` (COPILOT-BUILD): reseed the demo Copilot
        // chat (empty|streaming|finished|unlicensed) for captures.
        if let name = query?["copilot"], let demo = CopilotDemoState(rawValue: name) {
            seedCopilot(wc, state: demo)
        }
        // The viewer (if requested) opens here, once — never as a side
        // effect of the readiness check below (message §10).
        ImageViewerEvidence.prepare(wc, route: options.route)
        // Monotonic budget (message §10): a wall-clock deadline shrinks
        // under sleep and stretches under a busy runloop. Ticks are
        // throttled to display rate — never a busy repost — and quiet
        // counts only ticks where the stores are ready AND the window
        // has a presented frame with nothing left to display (a real
        // presentation signal, not N queue turns).
        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + 10
        let earliest = start + 0.8
        var quiet = 0
        func tick() {
            guard let window = wc.window else { return }
            let signInWeb = (window.contentViewController as? SignInViewController)?.webSignIn
            let ready = storesReady(wc.model) && ImageViewerEvidence.ready(wc, route: options.route)
                && signInWeb?.chrome.pageChecked != false && windowRendered(window)
            if ready {
                quiet += 1
            } else {
                quiet = 0
            }
            let now = ProcessInfo.processInfo.systemUptime
            if ready, quiet >= 3, now >= earliest {
                emit(wc, options: options, settled: true)
            } else if now >= deadline {
                emit(wc, options: options, settled: false)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30.0) { tick() }
            }
        }
        DispatchQueue.main.async { tick() }
    }

    /// Presentation signal for settle: the window is on screen and a
    /// flush leaves nothing needing display.
    private static func windowRendered(_ w: NSWindow) -> Bool {
        guard w.isVisible else { return false }
        w.displayIfNeeded()
        return !w.viewsNeedDisplay
    }

    private static func storesReady(_ m: WindowModel) -> Bool {
        if m.graph.chats.state == .loading { return false }
        if m.nav.section == .chat, let id = m.nav.selection(in: .chat)?.id, m.forced(.chat) == nil {
            if m.graph.conv.chatID != id || m.graph.conv.loading { return false }
        }
        // Teams list and the open channel (P2c).
        if m.nav.section == .teams, m.forced(.teams) == nil, let app = m.app {
            if app.teams.state == .loading { return false }
            if let ch = TeamsSelection(m.nav.selection(in: .teams))?.channelID,
               m.graph.conv.chatID != ch || m.graph.conv.loading { return false }
        }
        // Calendar week and the meeting join parse (P3b).
        if let app = m.app, m.nav.section == .calendar, m.forced(.calendar) == nil,
           app.calWeek.state == .loading { return false }
        if let app = m.app, app.meetings.parsing { return false }
        // Search results and Activity/Search landings (P2b).
        if m.nav.search != nil, let app = m.app {
            if app.messageSearch.isSearching || app.localSearch.isSearching || app.filePeople.isSearching { return false }
        }
        if m.nav.search != nil || (m.nav.section == .activity && m.nav.selection(in: .activity) != nil) {
            if m.graph.conv.loading { return false }
        }
        return true
    }

    private static func emit(_ wc: ShellWindowController, options: LaunchOptions, settled: Bool) {
        // One capture target (message §10): a presented sheet is its own
        // window — the READY id and the PNG name the same window.
        let main = primaryWindow ?? wc.window
        let target = main?.attachedSheet ?? main
        let win = target?.windowNumber ?? 0
        if let path = options.snapshotPath, let w = target {
            // SHORTCUTS-R2: snapshot the READY window (the Help window
            // for help/shortcuts routes), not always the main shell.
            // Web views snapshot asynchronously: READY only once written
            // (bounded: async snapshotting is inside the deadline).
            Task { @MainActor in
                prepareForCapture(wc)
                let ok = await snapshot(w, to: path)
                ready(wc, options: options, settled: settled, main: target,
                      win: target?.windowNumber ?? 0, snapshot: ok)
            }
            return
        }
        ready(wc, options: options, settled: settled, main: target, win: win, snapshot: nil)
    }

    /// Settle the display before a capture: reveal headers, drop focus
    /// (no input-source badge in the shot), and hide badge windows.
    private static func prepareForCapture(_ wc: ShellWindowController) {
        if let root = wc.window?.contentView { revealTimelineHeaders(root) }
        clearFirstResponders()
        hideInputBadgeWindows()
    }

    /// A text field in a sheet/popover that takes first responder makes
    /// the system draw its input-source badge (a bright white rounded
    /// square, undimmed by the sheet scrim) over the composer: capture
    /// with no field editing anywhere in the app.
    private static func clearFirstResponders() {
        for w in NSApp.windows { w.makeFirstResponder(nil) }
    }

    /// The text-input UI hosts (TUINSWindow, NSCampoLightweightUIHostWindow)
    /// draw the input-source badge at the composer caret once a
    /// popover/sheet is up, above the scrim: keep them ordered out
    /// while the capture settles.
    private static func hideInputBadgeWindows() {
        for w in NSApp.windows {
            let name = String(describing: type(of: w))
            if name.hasPrefix("TUI") || name.contains("Campo") { w.orderOut(nil) }
        }
    }

    private static func ready(_ wc: ShellWindowController, options: LaunchOptions, settled: Bool,
                              main: NSWindow?, win: Int, snapshot: Bool?) {
        prepareForCapture(wc)
        // R7: no polling timer. A newly exposed input-method badge window
        // is ordered out when it appears; the evidence process is one-shot
        // (killed after the capture), so the observer needs no removal.
        _ = NotificationCenter.default.addObserver(
            forName: NSWindow.didExposeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { hideInputBadgeWindows() }
            }
        EvidenceGeometry.append(wc, route: options.route, appearance: options.appearance)
        if options.dumpMenus, let bar = NSApp.mainMenu {
            print("EVIDENCE MENUS BEGIN\n\(MainMenu.dump(bar))EVIDENCE MENUS END")
        }
        let snap = snapshot.map { $0 ? "snapshot=ok" : "snapshot=FAIL" } ?? "snapshot=-"
        print("EVIDENCE READY route=\(options.route ?? "-") appearance=\(options.appearance ?? "system") "
            + "windowID=\(win) settled=\(settled) \(snap)" + (main.map { " rect=\(captureRect($0))" } ?? "")
            + " active=\(NSApp.isActive) isKeyWindow=\(main?.isKeyWindow ?? false)"
            + " sheetIsKeyWindow=\(main?.attachedSheet?.isKeyWindow ?? false)")
        fflush(stdout)
        if options.route.flatMap(Route.init(string:))?.query["recents"] == "1" { showRecents(wc) }
    }

    /// Whole sender header at the top of every visible timeline.
    private static func revealTimelineHeaders(_ v: NSView) {
        if let vc = (v as? NSTableView)?.delegate as? TimelineViewController {
            vc.evidenceRevealTopHeader()
            v.window?.displayIfNeeded()
        }
        for s in v.subviews { revealTimelineHeaders(s) }
    }

    /// `?drafts=1` (DRAFTS lane, demo only): two formatted samples in
    /// the demo scheduled queue (markers in, WYSIWYG out). Demo-gated
    /// twice: the harness only runs with `--demo --evidence`, and the
    /// seed writes only the demo store (never the live `scheduled.json`).
    private static func seedDrafts(_ wc: ShellWindowController) {
        let services = ConversationServices.of(wc.model)
        guard services.isDemo, let store = services.scheduled(wc.model) else { return }
        if store.items.isEmpty {
            let seedID = wc.model.graph.conv.chatID.flatMap { $0.isEmpty ? nil : $0 } ?? "demo-rich"
            let base = DemoClock.now.addingTimeInterval(3600)
            _ = store.enqueue(chatID: seedID, chatName: "Demo Rich",
                              text: "**Budget** approved, *see notes* — https://x.example/list",
                              fireAt: base)
            _ = store.enqueue(chatID: seedID, chatName: "Demo Rich",
                              text: "- alpha\n- beta\n`deploy.sh` at 10",
                              fireAt: base.addingTimeInterval(3600))
            _ = store.enqueue(chatID: seedID, chatName: "Demo Rich",
                              text: "__Sign here__ and ~~old total~~",
                              fireAt: base.addingTimeInterval(7200))
        }
    }

    /// `copilot=<state>`: reseed the demo Copilot chat for captures.
    private static func seedCopilot(_ wc: ShellWindowController, state: CopilotDemoState) {
        guard wc.model.options.demo, let store = wc.model.app?.copilot else { return }
        let seed = CopilotDemo.seed(state)
        store.adoptDemo(messages: seed.messages, state: seed.chat, license: seed.license,
                        progress: seed.progress)
    }

    /// `<route>?recents=1` (§5.5 recents, G1): focuses the empty search
    /// field and clicks its magnifier, which opens the field's native
    /// Recent Searches menu. After READY: the menu tracks modally and is
    /// its own window, so the capture script shoots the screen region.
    private static func showRecents(_ wc: ShellWindowController) {
        guard let window = wc.window, let item = wc.toolbarController.searchItem,
              let cell = item.searchField.cell as? NSSearchFieldCell else { return }
        let field = item.searchField
        field.recentSearches = wc.model.app?.searchRecents.recents ?? []
        window.makeFirstResponder(field)
        let r = cell.searchButtonRect(forBounds: field.bounds)
        let p = field.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
        guard let down = NSEvent.mouseEvent(
            with: .leftMouseDown, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        else { return }
        DispatchQueue.main.async { window.sendEvent(down) }
    }

    /// The window's frame united with its popovers, child windows and
    /// sheet, as "x,y,w,h" in top-left-origin screen points
    /// (`screencapture -R`).
    private static func captureRect(_ w: NSWindow) -> String {
        var r = w.frame
        for other in NSApp.windows where other.isVisible && other !== w {
            let floats = other.sheetParent === w || other.parent === w
                || String(describing: type(of: other)).contains("Popover")
            if floats { r = r.union(other.frame) }
        }
        let top = NSScreen.screens.first?.frame.maxY ?? r.maxY
        return "\(Int(r.minX.rounded())),\(Int((top - r.maxY).rounded())),"
            + "\(Int(r.width.rounded())),\(Int(r.height.rounded()))"
    }

    /// In-process window snapshot (used when screen capture is not
    /// permitted). Renders the window's frame view, titlebar included.
    /// `cacheDisplay` leaves a WKWebView blank (it paints out of
    /// process), so each visible web view's own `takeSnapshot` is drawn
    /// over its visible rect. Bounded (message §10): web snapshots race
    /// a timeout and the whole render races the snapshot budget, so
    /// async snapshotting stays inside the settle deadline. Returns
    /// false — and says so on stdout — on any missing bitmap, encoding
    /// failure, or failed/partial write; never reports success for a
    /// missing or stale PNG.
    static func snapshot(_ w: NSWindow, to path: String) async -> Bool {
        await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            group.addTask { await Self.renderSnapshot(w, to: path) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            if !result {
                print("EVIDENCE SNAPSHOT FAIL path=\(path)")
                fflush(stdout)
            }
            return result
        }
    }

    /// Atomically write PNG bytes: stage to a sibling temp file, verify
    /// (nonempty, PNG magic, reads back), then move over the target, so
    /// a crash or a partial write never leaves a stale PNG behind.
    static func writeVerifiedPNG(_ png: Data, to path: String) throws {
        enum SnapshotError: Error { case empty, writeFailed, verifyFailed }
        guard !png.isEmpty, png.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { throw SnapshotError.empty }
        let target = URL(fileURLWithPath: path)
        let staging = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).part")
        do {
            try png.write(to: staging, options: .atomic)
        } catch {
            throw SnapshotError.writeFailed
        }
        guard let back = try? Data(contentsOf: staging), back == png else {
            try? FileManager.default.removeItem(at: staging)
            throw SnapshotError.verifyFailed
        }
        do {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw SnapshotError.writeFailed
        }
    }

    private static func renderSnapshot(_ w: NSWindow, to path: String) async -> Bool {
        guard let frameView = w.contentView?.superview else { return false }
        let bounds = frameView.bounds
        guard !bounds.isEmpty, let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { return false }
        frameView.cacheDisplay(in: bounds, to: rep)
        var shots: [(NSImage, NSRect)] = []
        for web in webViews(in: frameView) where !web.isHiddenOrHasHiddenAncestor {
            let visible = web.visibleRect
            guard !visible.isEmpty else { continue }
            let config = WKSnapshotConfiguration()
            config.rect = visible
            guard let image = await timedWebSnapshot(web, config: config) else { continue }
            var r = web.convert(visible, to: frameView)
            if frameView.isFlipped { r.origin.y = bounds.height - r.maxY }
            shots.append((image, r))
        }
        if !shots.isEmpty, let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            for (image, r) in shots { image.draw(in: r) }
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        do {
            try writeVerifiedPNG(png, to: path)
        } catch {
            return false
        }
        return true
    }

    /// One web view's snapshot, bounded: a hung renderer cannot stall
    /// the capture past its slice of the snapshot budget.
    private static func timedWebSnapshot(_ web: WKWebView, config: WKSnapshotConfiguration) async -> NSImage? {
        await withTaskGroup(of: NSImage?.self, returning: NSImage?.self) { group in
            group.addTask { try? await web.takeSnapshot(configuration: config) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func webViews(in v: NSView) -> [WKWebView] {
        if let w = v as? WKWebView { return [w] }
        return v.subviews.flatMap(webViews)
    }
}
