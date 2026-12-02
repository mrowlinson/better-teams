// MsgS7aFilesCommitTests.swift — lane msg-s7a (message.md Part 1 §7
// rows 2+3): typed manage args and upload capture/commit. These cover
// the new commit-time APIs (post-fix); the pre-fix defect for the same
// rows is proven by MsgS7aFilesSectionTests + code inspection (see
// REPORT.md). Demo fixtures only.
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class MsgS7aFilesCommitTests: XCTestCase {
    private func demoFiles() -> (WindowModel, FilesSection) {
        let app = AppState(args: ["--demo"])
        let m = WindowModel(graph: app, accountKey: "demo", options: LaunchOptions(args: ["--demo"]))
        let nav = Navigator(model: m)
        m.navigator = nav
        addTeardownBlock { _ = nav }
        app.unifiedFiles.showDemo(specs: DemoData.unifiedDemoSpecs, rows: DemoData.unifiedDemoRows())
        nav.select(section: .files)
        return (m, m.provider(.files) as! FilesSection)
    }

    // MARK: row 3 — typed args

    /// Typed single rename + typed move destination build their sheets.
    func testTypedManageArgsBuildSheets() {
        let (m, f) = demoFiles()
        FilesSection.select(source: .recent, ids: [], m)
        let app = m.app!
        let row = app.unifiedFiles.rows.first { $0.file.drive_id != nil }!
        let id = FileItem.remote(row).id
        let account = app.accounts.activeID
        XCTAssertNotNil(f.sheet(
            SheetRequest(FilesCommands.renameSheet, in: .files,
                         arg: FilesSelectionArg(ids: [id], account: account).encoded), m))
        XCTAssertNotNil(f.sheet(
            SheetRequest(FilesCommands.destinationSheet, in: .files,
                         arg: FilesSelectionArg(ids: [id], op: .move, account: account).encoded), m))
        // Unknown operations reject (no default to move). A bare id
        // keeps the JSON valid so only the op is at fault.
        XCTAssertNil(f.sheet(
            SheetRequest(FilesCommands.destinationSheet, in: .files,
                         arg: "{\"ids\":[\"plain-id\"],\"op\":\"teleport\"}"), m))
    }

    // MARK: row 2 — upload capture/commit

    /// The commit validates the capture: a stale (switched) account
    /// starts no transfer records.
    func testUploadWithStaleAccountStartsNoRecords() {
        let (m, f) = demoFiles()
        FilesSection.select(source: .recent, m)
        guard var capture = f.captureUpload(m) else {
            XCTFail("no upload capture")
            return
        }
        capture.accountID = "stale-account"
        f.upload(paths: ["/tmp/msg-s7a-stale.bin"], capture: capture, m)
        XCTAssertTrue(m.app!.transfers.items.isEmpty)
    }

    /// The commit uses the captured destination, not the live
    /// selection: capturing Recent then moving to Downloads still
    /// uploads to the captured origin.
    func testUploadUsesCapturedDestination() {
        let (m, f) = demoFiles()
        FilesSection.select(source: .recent, m)
        guard let capture = f.captureUpload(m) else {
            XCTFail("no upload capture")
            return
        }
        FilesSection.select(source: .downloads, m)
        f.upload(paths: ["/tmp/msg-s7a-captured.bin"], capture: capture, m)
        let running = m.app!.transfers.items
        XCTAssertEqual(running.count, 1)
        XCTAssertEqual(running.first?.origin, capture.origin)
        XCTAssertEqual(running.first?.status, .done)
    }
}
