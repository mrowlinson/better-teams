// MsgS10eTests.swift — msg-s10e (message §10 prefs/evidence/help):
// shipped defaults, demo isolation, single initial selection, evidence
// capture/reporting primitives. Offline fixtures only; demo names from
// the canned Western set. No screen, no network, no user defaults left
// behind (unique keys + defer cleanup).
import AppKit
import XCTest

import OstMacCore
@testable import BetterTeamsUI

// MARK: - F1: one shipped default each + clean-domain test

@MainActor
final class MsgS10eDefaultsTests: XCTestCase {
    func testCleanDomainDefaultsShipOn() {
        let fresh = AppSettings(defaults: MemoryDefaults())
        XCTAssertTrue(fresh.showInMenuBar, "menu bar extra ships ON (§9.2)")
        XCTAssertTrue(AppSettings.quickComposerDefault, "quick composer ships ON (§9.4)")
        XCTAssertTrue(fresh.quickComposer, "quick composer ships ON (§9.4)")
        fresh.showInMenuBar = false
        fresh.quickComposer = false
        XCTAssertFalse(AppSettings(defaults: fresh.defaults).showInMenuBar, "saved off stays off")
        XCTAssertFalse(AppSettings(defaults: fresh.defaults).quickComposer, "saved off stays off")
    }
}

// MARK: - F2: demo isolation

@MainActor
final class MsgS10eDemoIsolationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        DemoUIStorage.reset()
    }

    override func tearDown() {
        DemoUIStorage.reset()
        super.tearDown()
    }

    func testDemoCalendarMemoryStaysOutOfStandard() {
        let key = CalendarSelection.View.defaultsKey
        let before = UserDefaults.standard.string(forKey: key)
        defer {
            if let before { UserDefaults.standard.set(before, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        DemoUIStorage.activateDemo()
        CalendarSelection.View.remember(.day)
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), before, "demo must not touch standard prefs")
        XCTAssertEqual(CalendarSelection.View.remembered, .day, "demo memory still works in-memory")
    }

    func testDemoRailStaysOutOfStandard() {
        DemoUIStorage.activateDemo()
        let account = "msg-s10e-rail-\(UUID().uuidString)"
        let key = AccountProfile.railKey(for: account)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let rail = RailModel(accountKey: account, persist: true)
        rail.pin(.native(.planner))
        XCTAssertNil(UserDefaults.standard.data(forKey: key), "demo rail must not touch standard prefs")
        XCTAssertEqual(RailModel(accountKey: account, persist: true).pinned, [.native(.planner)],
                       "demo rail still persists in-memory")
    }

    func testDemoNavigatorStaysOutOfStandard() {
        DemoUIStorage.activateDemo()
        let account = "msg-s10e-nav-\(UUID().uuidString)"
        let key = AccountProfile.navKey(for: account)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let chats = ChatListViewModel(fetcher: { _ in ChatsResponse(ok: true, chats: []) })
        let graph = AccountWindowGraph(account: AccountRecord(id: account, displayName: "Test"), chats: chats)
        let model = WindowModel(graph: graph, accountKey: account,
                                options: LaunchOptions(args: ["--demo"]))
        let nav = Navigator(model: model)
        nav.select(section: .calendar)
        XCTAssertNil(UserDefaults.standard.data(forKey: key), "demo nav must not touch standard prefs")
        XCTAssertNotNil(DemoUIStorage.shared.data(forKey: key), "demo nav still persists in-memory")
    }

    func testIsolatedAutosaveNames() {
        let demo = LaunchOptions(args: ["--demo"])
        let live = LaunchOptions(args: [])
        let w = NSWindow()
        w.setIsolatedAutosaveName("msg-s10e-test", options: demo)
        XCTAssertEqual(w.frameAutosaveName, "", "demo takes no autosave")
        XCTAssertFalse(NSWindow.hasIsolatedSavedFrame("msg-s10e-test", options: demo))
        w.setIsolatedAutosaveName("msg-s10e-live-test", options: live)
        XCTAssertEqual(w.frameAutosaveName, "msg-s10e-live-test", "live keeps its autosave")
        w.setFrameAutosaveName("")
    }

    func testDemoAttachmentsStayOutOfDownloads() {
        let app = AppState(args: ["--demo"])
        let dir = app.calWeek.downloadsFolder()
        XCTAssertNotEqual(dir.standardizedFileURL, UserFolders.downloads().standardizedFileURL,
                          "demo attachments must not land in the user's Downloads")
        XCTAssertTrue(dir.path.contains("BetterTeams-demo-"), "demo attachments land in the run temp dir")
    }
}

// MARK: - F3: single initial selection + invalid-mode guard

@MainActor
final class MsgS10eLaunchSelectionTests: XCTestCase {
    func testRefusedMode() {
        XCTAssertTrue(AppDelegate.isRefusedMode(LaunchOptions(args: ["--evidence"])))
        XCTAssertFalse(AppDelegate.isRefusedMode(LaunchOptions(args: ["--demo", "--evidence"])))
        XCTAssertFalse(AppDelegate.isRefusedMode(LaunchOptions(args: ["--demo"])))
        XCTAssertFalse(AppDelegate.isRefusedMode(LaunchOptions(args: [])))
    }

    func testResolvedInitialChatID() {
        let demo = LaunchOptions(args: ["--demo"])
        XCTAssertEqual(AppDelegate.resolvedInitialChatID(args: ["--demo", "--chat", "abc"], options: demo), "abc",
                       "explicit --chat wins")
        let routed = LaunchOptions(args: ["--demo", "--route", "chat/xyz"])
        XCTAssertEqual(AppDelegate.resolvedInitialChatID(args: ["--demo", "--route", "chat/xyz"], options: routed),
                       "xyz", "route chat resolves")
        XCTAssertEqual(
            AppDelegate.resolvedInitialChatID(args: ["--demo", "--chat", "abc", "--route", "chat/xyz"], options: routed),
            "abc", "explicit --chat wins over a chat route")
        let cal = LaunchOptions(args: ["--demo", "--route", "calendar"])
        XCTAssertNil(AppDelegate.resolvedInitialChatID(args: ["--demo", "--route", "calendar"], options: cal),
                     "non-chat routes select nothing (core restores)")
        // Deterministic regardless of ambient test-host defaults.
        let demoNavKey = AccountProfile.navKey(for: "demo")
        let ambient = UserDefaults.standard.data(forKey: demoNavKey)
        UserDefaults.standard.removeObject(forKey: demoNavKey)
        defer {
            if let ambient { UserDefaults.standard.set(ambient, forKey: demoNavKey) }
            else { UserDefaults.standard.removeObject(forKey: demoNavKey) }
        }
        XCTAssertEqual(AppDelegate.resolvedInitialChatID(args: ["--demo"], options: demo), DemoData.demoID)
        let ev = LaunchOptions(args: ["--demo", "--evidence"])
        XCTAssertEqual(AppDelegate.resolvedInitialChatID(args: ["--demo", "--evidence"], options: ev),
                       DemoData.demoID, "evidence never consults saved navigation")
    }

    func testEvidenceControlGated() {
        let control = Route(string: "evidence/control")!
        XCTAssertTrue(AppDelegate.showsEvidenceControl(
            route: control, options: LaunchOptions(args: ["--demo", "--evidence"])))
        XCTAssertFalse(AppDelegate.showsEvidenceControl(
            route: control, options: LaunchOptions(args: ["--demo"])), "flagless control must not install")
        XCTAssertFalse(AppDelegate.showsEvidenceControl(
            route: control, options: LaunchOptions(args: ["--evidence"])))
        XCTAssertFalse(AppDelegate.showsEvidenceControl(
            route: Route(string: "chat/x")!, options: LaunchOptions(args: ["--demo", "--evidence"])))
    }
}

// MARK: - F5: atomic verified PNG + explicit failure

@MainActor
final class MsgS10eSnapshotTests: XCTestCase {
    private func tmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msg-s10e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testWriteVerifiedPNG() throws {
        let dir = try tmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
        let path = dir.appendingPathComponent("a.png").path
        try EvidenceHarness.writeVerifiedPNG(png, to: path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), png, "atomic write verifies")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .allSatisfy { !$0.hasSuffix(".part") }, "no staging file left behind")
        XCTAssertThrowsError(try EvidenceHarness.writeVerifiedPNG(Data(), to: dir.appendingPathComponent("b.png").path),
                             "empty bytes are not a PNG")
        XCTAssertThrowsError(try EvidenceHarness.writeVerifiedPNG(Data([0x00, 0x01]), to: dir.appendingPathComponent("c.png").path),
                             "bad magic is rejected")
        XCTAssertThrowsError(try EvidenceHarness.writeVerifiedPNG(png, to: "/nonexistent-msg-s10e-dir/a.png"),
                             "unwritable paths fail explicitly")
    }

    func testSnapshotFailsCleanOnEmptyWindow() async throws {
        let dir = try tmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let path = dir.appendingPathComponent("snap.png").path
        let ok = await EvidenceHarness.snapshot(w, to: path)
        XCTAssertFalse(ok, "no bitmap => explicit failure, never silent success")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "no missing-or-stale PNG left behind")
    }
}

// MARK: - F6: presentation-signal waits

@MainActor
final class MsgS10eWaitTests: XCTestCase {
    func testEvidenceWait() async {
        let t0 = ProcessInfo.processInfo.systemUptime
        let immediate = await EvidenceWait.waitFor(budget: 1) { true }
        XCTAssertTrue(immediate, "ready signal returns at once")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - t0, 1.0, "no waiting past readiness")
        var calls = 0
        let t1 = ProcessInfo.processInfo.systemUptime
        let timedOut = await EvidenceWait.waitFor(budget: 0.2) { calls += 1; return false }
        XCTAssertFalse(timedOut)
        let dt = ProcessInfo.processInfo.systemUptime - t1
        XCTAssertGreaterThanOrEqual(dt, 0.2, "monotonic deadline holds")
        XCTAssertLessThan(dt, 2.0, "deadline is bounded")
        XCTAssertLessThan(calls, 60, "throttled ticks, not a busy repost (\(calls) checks)")
    }
}

// MARK: - F7: typed video layout + toolbar geometry

private final class StubBarDelegate: NSObject, NSToolbarDelegate {
    let items: [NSToolbarItem]
    init(_ items: [NSToolbarItem]) { self.items = items }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        items.first { $0.itemIdentifier == id }
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        items.map(\.itemIdentifier)
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        items.map(\.itemIdentifier)
    }
}

@MainActor
final class MsgS10eVideoLayoutTests: XCTestCase {
    private let stage = CGSize(width: 800, height: 600)

    func testGridLayout() {
        let out = CallEvidence.videoLayout(sessionLayout: .automatic, pinnedID: nil,
                                           shareUp: false, demoPresenting: false,
                                           tileCount: 4, stage: stage)
        XCTAssertTrue(out.hasPrefix(" layout=grid "), "plain meetings report a grid: \(out)")
        XCTAssertTrue(out.contains("grid=") && out.contains("tile="))
    }

    func testSpotlightLayout() {
        let pinned = CallEvidence.videoLayout(sessionLayout: .automatic, pinnedID: "p1",
                                              shareUp: false, demoPresenting: false,
                                              tileCount: 4, stage: stage)
        XCTAssertTrue(pinned.contains("layout=spotlight") && pinned.contains("focus=p1"), pinned)
        XCTAssertFalse(pinned.contains("grid="), "spotlight never reports a grid: \(pinned)")
        let share = CallEvidence.videoLayout(sessionLayout: .automatic, pinnedID: nil,
                                             shareUp: true, demoPresenting: false,
                                             tileCount: 4, stage: stage)
        XCTAssertTrue(share.contains("layout=spotlight") && share.contains("focus=share"), share)
        let forcedGrid = CallEvidence.videoLayout(sessionLayout: .grid, pinnedID: "p1",
                                                  shareUp: false, demoPresenting: false,
                                                  tileCount: 4, stage: stage)
        XCTAssertTrue(forcedGrid.hasPrefix(" layout=grid "), forcedGrid)
        let forcedSpot = CallEvidence.videoLayout(sessionLayout: .spotlight, pinnedID: nil,
                                                  shareUp: false, demoPresenting: false,
                                                  tileCount: 1, stage: stage)
        XCTAssertTrue(forcedSpot.contains("layout=spotlight"), forcedSpot)
    }

    func testToolbarViewersTyped() {
        let a = NSToolbarItem(itemIdentifier: .init("a"))
        a.view = NSView(frame: NSRect(x: 0, y: 0, width: 30, height: 20))
        let b = NSToolbarItem(itemIdentifier: .init("b"))
        b.isHidden = true
        b.view = NSView(frame: NSRect(x: 50, y: 0, width: 40, height: 20))
        let c = NSToolbarItem(itemIdentifier: .init("c")) // no view: not a viewer
        let tb = NSToolbar(identifier: NSToolbar.Identifier("msg-s10e"))
        let delegate = StubBarDelegate([c, b, a])
        tb.delegate = delegate
        for id in [NSToolbarItem.Identifier("c"), .init("b"), .init("a")] {
            tb.insertItem(withItemIdentifier: id, at: tb.items.count)
        }
        XCTAssertEqual(tb.items.count, 3)
        let (viewers, named) = EvidenceGeometry.toolbarViewers(tb)
        XCTAssertEqual(viewers.count, 2, "every item view is a viewer: \(viewers)")
        XCTAssertEqual(named.count, 1, "hidden items are named but not placed: \(named)")
        XCTAssertTrue(named[0].hasPrefix("a@"), named[0])
        XCTAssertTrue(viewers.allSatisfy { $0.contains("+") })
        _ = delegate
    }
}
