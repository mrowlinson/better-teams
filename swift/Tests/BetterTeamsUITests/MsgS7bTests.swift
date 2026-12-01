// MsgS7bTests.swift — lane msg-s7b regressions (message.md Part 1 §7):
// the single search op, sheet tokens + native dismissal, the
// writable-destination capability, explicit expansion + per-operation
// FileCard completion, and validated numeric conversions.
import AppKit
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
private final class S7BHost: ShellHost {
    var cancelled = 0
    var shown: [String] = []
    var focused: [String] = []
    var cleared = 0
    func applyPanes(key: String, provider: SectionProvider, layout: SectionLayout,
                    inspectorAvailable: Bool, inspectorVisible: Bool, searching: Bool) {}
    func applyToolbar(_ visible: Set<CommandID>) {}
    func applyTitle(_ title: String, subtitle: String) {}
    func clearSearchField() { cleared += 1 }
    func focusSearchField(placeholder: String) { focused.append(placeholder) }
    func cancelPendingSearchInput() { cancelled += 1 }
    func showSearchQuery(_ query: String) { shown.append(query) }
}

@MainActor
final class MsgS7bTests: XCTestCase {
    private func makeDemo() -> (AppState, WindowModel, Navigator, S7BHost) {
        let app = AppState(args: ["--demo"])
        let m = WindowModel(graph: app, accountKey: "demo", options: LaunchOptions(args: ["--demo"]))
        let nav = Navigator(model: m)
        m.navigator = nav
        let host = S7BHost()
        nav.host = host
        addTeardownBlock { _ = nav }
        return (app, m, nav, host)
    }

    // MARK: A — one navigator search op

    /// ⌘E sets scope, query, field and detail together (chat scope).
    func testBeginSelectionSearchSetsAllFour() {
        let (_, m, nav, host) = makeDemo()
        nav.select(SectionSelection(id: "chat-1"), in: .chat)
        nav.select(section: .chat)
        nav.beginSelectionSearch("Report")
        XCTAssertEqual(nav.model.nav.search?.query, "Report")
        XCTAssertEqual(m.search.query, "Report")
        XCTAssertEqual(m.search.conversation?.id, "chat-1")
        XCTAssertTrue(m.search.inConversation)
        XCTAssertEqual(host.shown, ["Report"])
        XCTAssertGreaterThanOrEqual(host.cancelled, 1)
    }

    /// ⌘E on a Teams channel scopes to the channel, not nil.
    func testBeginSelectionSearchTeamsChannel() async {
        let (app, m, nav, _) = makeDemo()
        await app.teams.load()
        guard let team = app.teams.teams.first,
              let channel = team.channels.first else {
            return XCTFail("demo teams did not load")
        }
        nav.select(TeamsSelection(teamID: team.teamId, channelID: channel.channelId).selection, in: .teams)
        nav.select(section: .teams)
        nav.beginSelectionSearch("plan")
        XCTAssertEqual(m.search.conversation?.id, channel.channelId)
        XCTAssertTrue(m.search.inConversation)
        XCTAssertEqual(nav.model.nav.search?.query, "plan")
    }

    /// Empty selection text falls back to focusing, never an empty query.
    func testBeginSelectionSearchEmptyFocuses() {
        let (_, m, nav, host) = makeDemo()
        nav.beginSelectionSearch("   ")
        XCTAssertNil(nav.model.nav.search)
        XCTAssertTrue(m.search.query.isEmpty)
        XCTAssertFalse(host.focused.isEmpty)
    }

    // MARK: B — sheet tokens + native dismissal

    /// A late completion dismisses only its own presentation.
    /// Offscreen windows: sheets must never reach a display (guard).
    func testSheetTokenDismissesOnlyInitiator() {
        let (_, m, _, _) = makeDemo()
        let window = OffscreenWindow(contentViewController: NSViewController())
        addTeardownBlock { @MainActor in window.close() }
        let sheets = SheetPresenter(model: m) { [weak window] in window?.contentViewController }
        m.presenter = sheets
        let vc1 = NSViewController()
        let g1 = sheets.present(vc1, request: SheetRequest("a", in: .chat))
        XCTAssertNotNil(g1)
        // A second presentation is refused while the first is up.
        XCTAssertNil(sheets.present(NSViewController(), request: SheetRequest("b", in: .chat)))
        // A foreign generation never dismisses.
        sheets.dismiss(generation: (g1 ?? 0) + 1)
        XCTAssertTrue(sheets.isPresenting)
        // The native end clears bookkeeping (the seam stands in for the
        // async didEndSheet); the next sheet may present.
        window.endSheet(window.attachedSheet!)
        sheets.sheetDidEnd(vc: vc1)
        XCTAssertFalse(sheets.isPresenting)
        let vc2 = NSViewController()
        let g2 = sheets.present(vc2, request: SheetRequest("b", in: .chat))
        XCTAssertNotNil(g2)
        // The stale first token cannot close the second sheet.
        sheets.dismiss(generation: g1)
        XCTAssertTrue(sheets.isPresenting)
        sheets.dismiss(generation: g2)
        XCTAssertFalse(sheets.isPresenting)
    }

    /// A natively attached sheet outside the presenter refuses present.
    func testPresentRefusesNativeAttachedSheet() {
        let (_, m, _, _) = makeDemo()
        let window = OffscreenWindow(contentViewController: NSViewController())
        addTeardownBlock { @MainActor in window.close() }
        let sheets = SheetPresenter(model: m) { [weak window] in window?.contentViewController }
        let foreign = OffscreenWindow()
        window.beginSheet(foreign, completionHandler: { _ in })
        XCTAssertNotNil(window.attachedSheet)
        XCTAssertNil(sheets.present(NSViewController(), request: SheetRequest("a", in: .chat)))
        XCTAssertFalse(sheets.isPresenting)
        window.endSheet(foreign)
    }

    // MARK: C — writable destination + unified validation

    /// The index resolves its anchor drive; an empty index and a
    /// channel without an open folder resolve nothing (drill in first).
    /// (A non-demo AppState cannot be constructed in-process — it builds
    /// a system notification center — so live options ride on the demo
    /// composition root.)
    func testMkdirDestination() {
        let (app, m, _, _) = makeDemo()
        app.unifiedFiles.showDemo(specs: DemoData.unifiedDemoSpecs, rows: DemoData.unifiedDemoRows())
        let files = FilesSection()
        let nav = Navigator(model: m)
        m.navigator = nav
        addTeardownBlock { _ = nav }
        nav.select(section: .files)
        XCTAssertEqual(files.mkdirDestination(m), .unified(driveID: "demo-drive-1"))

        // Same stores, live options: the anchor still resolves from rows.
        let live = WindowModel(graph: app, accountKey: "demo",
                               options: LaunchOptions(args: ["--evidence"]))
        let liveNav = Navigator(model: live)
        live.navigator = liveNav
        addTeardownBlock { _ = liveNav }
        liveNav.select(section: .files)
        if case .unified = files.mkdirDestination(live) {} else {
            XCTFail("expected a unified anchor drive")
        }

        // Empty index, live options: no destination.
        let emptyApp = AppState(args: ["--demo"])
        let empty = WindowModel(graph: emptyApp, accountKey: "demo",
                                options: LaunchOptions(args: ["--evidence"]))
        let emptyNav = Navigator(model: empty)
        empty.navigator = emptyNav
        addTeardownBlock { _ = emptyNav }
        emptyNav.select(section: .files)
        XCTAssertNil(files.mkdirDestination(empty))

        // A channel without an open folder: nil in both modes.
        FilesSection.select(source: .channel("demo-chan-general"), empty)
        XCTAssertNil(files.mkdirDestination(empty))
    }

    /// Demo validates Open in Browser off: dispatch is a no-op there.
    func testOpenInBrowserDisabledInDemo() {
        let (app, m, _, _) = makeDemo()
        app.unifiedFiles.showDemo(specs: DemoData.unifiedDemoSpecs, rows: DemoData.unifiedDemoRows())
        let files = FilesSection()
        let nav = Navigator(model: m)
        m.navigator = nav
        addTeardownBlock { _ = nav }
        nav.select(section: .files)
        guard let row = app.unifiedFiles.rows.first(where: { $0.file.web_url != nil }) else {
            return XCTFail("demo rows lack a web URL")
        }
        FilesSection.select(source: .recent, ids: [row.id], m)
        XCTAssertFalse(files.validate(FilesCommands.openInBrowser, arg: nil, m).enabled)
    }

    // MARK: D — explicit expansion + per-operation completion

    /// Manual expand survives selecting elsewhere; entering a team
    /// reveals it; a manual choice is never inverted by selection.
    func testFilesExpansionRevealAndPersist() {
        var e = FilesExpansion()
        XCTAssertTrue(e.isExpanded(team: "t", holdsSelection: true))
        XCTAssertFalse(e.isExpanded(team: "t", holdsSelection: false))
        // Manually expand an unselected team: selecting its channel
        // must not collapse it.
        e.set(true, team: "t")
        e.reveal("t")
        XCTAssertTrue(e.isExpanded(team: "t", holdsSelection: true))
        // Manual expand of another team persists across selections.
        e.set(true, team: "u")
        e.reveal("t")
        XCTAssertTrue(e.isExpanded(team: "u", holdsSelection: false))
        // Manual collapse persists until the selection enters.
        e.set(false, team: "t")
        XCTAssertFalse(e.isExpanded(team: "t", holdsSelection: false))
        e.reveal("t")
        XCTAssertTrue(e.isExpanded(team: "t", holdsSelection: true))
    }

    /// Temp destinations are account-qualified, unique, and filename-safe.
    func testFileFetchDestination() {
        let a = FileFetchSupport.destination(account: "user@example.com", filename: "deck.pdf")
        let b = FileFetchSupport.destination(account: "user@example.com", filename: "deck.pdf")
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.contains("userexamplecom"))
        XCTAssertFalse(a.contains("@"))
        XCTAssertTrue(a.hasSuffix("deck.pdf"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: (a as NSString).deletingLastPathComponent))
        let traversal = FileFetchSupport.destination(account: "../../evil", filename: "../x.pdf")
        XCTAssertFalse(traversal.contains(".."))
        XCTAssertTrue(traversal.hasSuffix("x.pdf"))
    }

    /// Only this fetch's completion for this file opens.
    func testFileFetchShouldOpen() {
        let p = FileFetch(fileID: "f1", dest: "/tmp/a/f.pdf", quickLook: false)
        XCTAssertTrue(FileFetchSupport.shouldOpen(p, fileID: "f1", path: "/tmp/a/f.pdf"))
        XCTAssertFalse(FileFetchSupport.shouldOpen(p, fileID: "f2", path: "/tmp/a/f.pdf"))
        XCTAssertFalse(FileFetchSupport.shouldOpen(p, fileID: "f1", path: "/tmp/a/other.pdf"))
        XCTAssertFalse(FileFetchSupport.shouldOpen(p, fileID: "f1", path: nil))
        XCTAssertFalse(FileFetchSupport.shouldOpen(nil, fileID: "f1", path: "/tmp/a/f.pdf"))
    }

    // MARK: E — validated numerics

    /// Hostile sizes format instead of trapping.
    func testFilesFormatSizeClampsHuge() {
        XCTAssertFalse(FilesFormat.size(.max).isEmpty)
        XCTAssertEqual(FilesFormat.size(0), ByteCountFormatter.string(fromByteCount: 0, countStyle: .file))
    }

    /// Downloaded-byte math never traps and never exceeds the total.
    func testDoneBytesMatrix() {
        XCTAssertEqual(FilesFormat.doneBytes(total: 100, progress: 0.5), 50)
        XCTAssertEqual(FilesFormat.doneBytes(total: 100, progress: 1), 100)
        XCTAssertEqual(FilesFormat.doneBytes(total: 100, progress: nil), 0)
        XCTAssertEqual(FilesFormat.doneBytes(total: 100, progress: .nan), 0)
        XCTAssertEqual(FilesFormat.doneBytes(total: 100, progress: -2), 0)
        XCTAssertEqual(FilesFormat.doneBytes(total: 100, progress: 2), 100)
        XCTAssertEqual(FilesFormat.doneBytes(total: .max, progress: 1), .max)
        XCTAssertEqual(FilesFormat.doneBytes(total: .max, progress: 0.5), UInt64(Double(UInt64.max) * 0.5))
        XCTAssertEqual(FilesFormat.doneBytes(total: .max, progress: .nan), 0)
    }

    /// Progress clamps at init, update and decode.
    func testFileTransferProgressClamped() throws {
        let over = FileTransfer(name: "a", direction: .download, origin: "o", progress: 2.5)
        XCTAssertEqual(over.progress, 1)
        let under = FileTransfer(name: "a", direction: .download, origin: "o", progress: -1)
        XCTAssertEqual(under.progress, 0)
        let nan = FileTransfer(name: "a", direction: .download, origin: "o", progress: .nan)
        XCTAssertEqual(nan.progress, 0)
        let store = TransferStore(defaults: nil)
        let id = store.begin(FileTransfer(name: "a", direction: .download, origin: "o"))
        store.update(id, progress: 7)
        XCTAssertEqual(store.items.first?.progress, 1)

        let json = """
        {"id":"x","name":"a","direction":"download","origin":"o","size":1,\
        "date":0,"progress":9,"status":{"running":{}}}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(FileTransfer.self, from: json)
        XCTAssertEqual(decoded.progress, 1)
    }
}
