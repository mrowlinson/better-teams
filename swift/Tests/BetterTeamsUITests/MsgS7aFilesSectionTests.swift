// MsgS7aFilesSectionTests.swift — lane msg-s7a (message.md Part 1 §7):
// composite selection/versions identity (row 1), exact-set manage
// validation + typed sheet args (row 3), refused upload sources (row 2).
// Old section APIs only, so each test also runs against unfixed code.
// Demo fixtures only.
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class MsgS7aFilesSectionTests: XCTestCase {
    func demoFiles() -> (WindowModel, FilesSection) {
        let app = AppState(args: ["--demo"])
        let m = WindowModel(graph: app, accountKey: "demo", options: LaunchOptions(args: ["--demo"]))
        let nav = Navigator(model: m)
        m.navigator = nav
        addTeardownBlock { _ = nav }
        app.unifiedFiles.showDemo(specs: DemoData.unifiedDemoSpecs, rows: DemoData.unifiedDemoRows())
        nav.select(section: .files)
        return (m, m.provider(.files) as! FilesSection)
    }

    /// Two drives' same item id: distinct row ids (no aliasing).
    func aliasedIDs(on app: AppState) -> [String] {
        let specs = [
            UnifiedSourceSpec(kind: .chat, id: "chatA", name: "Chat A"),
            UnifiedSourceSpec(kind: .channel, id: "chanB", name: "Team > #b"),
        ]
        let rows = [
            UnifiedFileRow(
                file: SharedFile(id: "dup", name: "a.txt", size: 10, drive_id: "driveA"),
                source: .chat, sourceName: "Chat A", sourceID: "chatA"),
            UnifiedFileRow(
                file: SharedFile(id: "dup", name: "b.txt", size: 20, drive_id: "driveB"),
                source: .channel, sourceName: "Team > #b", sourceID: "chanB"),
        ]
        app.unifiedFiles.showDemo(specs: specs, rows: rows)
        return rows.map { FileItem.remote($0).id }
    }

    /// One manageable + one unmanageable (no drive) row.
    func mixedIDs(on app: AppState) -> (String, String) {
        let specs = [UnifiedSourceSpec(kind: .chat, id: "chatA", name: "Chat A")]
        let rows = [
            UnifiedFileRow(
                file: SharedFile(id: "dup", name: "a.txt", size: 10, drive_id: "driveA"),
                source: .chat, sourceName: "Chat A", sourceID: "chatA"),
            UnifiedFileRow(
                file: SharedFile(id: "plain", name: "p.txt", size: 5),
                source: .chat, sourceName: "Chat A", sourceID: "chatA"),
        ]
        app.unifiedFiles.showDemo(specs: specs, rows: rows)
        return (FileItem.remote(rows[0]).id, FileItem.remote(rows[1]).id)
    }

    // MARK: row 1 — composite identity

    /// Same item id on two drives: two distinct selection ids, and the
    /// section resolves each to its own row (no first-ID-match aliasing).
    func testCompositeSelectionHasNoCrossDriveAliasing() {
        let (m, f) = demoFiles()
        let ids = aliasedIDs(on: m.app!)
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertEqual(f.items(.recent, m.app!).count, 2)
        FilesSection.select(source: .recent, ids: [ids[1]], m)
        f.selectionDidChange(m.nav.selection(in: .files), m)
        XCTAssertEqual(FilesSection.selectedIDs(m), [ids[1]])
        XCTAssertEqual(f.item(nil, m)?.id, ids[1])
        XCTAssertEqual(f.item(nil, m)?.row?.file.drive_id, "driveB")
    }

    /// Versions track drive + item: selecting the same item id on
    /// another drive reopens history (no stale first-drive versions).
    func testVersionsTrackDriveAndItem() {
        let (m, f) = demoFiles()
        let ids = aliasedIDs(on: m.app!)
        FilesSection.select(source: .recent, ids: [ids[0]], m)
        f.selectionDidChange(m.nav.selection(in: .files), m)
        XCTAssertEqual(f.versions.driveID, "driveA")
        XCTAssertEqual(f.versions.itemID, "dup")
        FilesSection.select(source: .recent, ids: [ids[1]], m)
        f.selectionDidChange(m.nav.selection(in: .files), m)
        XCTAssertEqual(f.versions.driveID, "driveB")
        XCTAssertEqual(f.versions.itemID, "dup")
    }

    // MARK: row 3 — exact-set validation + typed args

    /// Mixed selection (one manageable + one not): destructive commands
    /// stay off instead of silently acting on the subset.
    func testMixedSelectionDisablesDestructiveCommands() {
        let (m, f) = demoFiles()
        let (managed, unmanaged) = mixedIDs(on: m.app!)
        let two = FilesSection.multiArg([managed, unmanaged])
        XCTAssertEqual(f.items(forArg: two, m).count, 2)
        XCTAssertEqual(f.manageTargets(arg: two, m).count, 1)
        XCTAssertFalse(f.validate(FilesCommands.moveTo, arg: two, m).enabled)
        XCTAssertFalse(f.validate(FilesCommands.copyTo, arg: two, m).enabled)
        XCTAssertFalse(f.validate(FilesCommands.delete, arg: two, m).enabled)
        XCTAssertFalse(f.validate(FilesCommands.rename, arg: two, m).enabled)
        XCTAssertTrue(f.validate(FilesCommands.moveTo, arg: FilesSection.multiArg([managed]), m).enabled)
        XCTAssertTrue(f.validate(FilesCommands.rename, arg: FilesSection.multiArg([managed]), m).enabled)
    }

    /// A two-id rename arg presents no sheet (no first-only rename of a
    /// mixed selection).
    func testRenameSheetRejectsMultiIDArg() {
        let (m, f) = demoFiles()
        let (managed, unmanaged) = mixedIDs(on: m.app!)
        let two = FilesSection.multiArg([managed, unmanaged])
        XCTAssertNil(f.sheet(SheetRequest(FilesCommands.renameSheet, in: .files, arg: two), m))
        XCTAssertNotNil(f.sheet(
            SheetRequest(FilesCommands.renameSheet, in: .files, arg: FilesSection.multiArg([managed])), m))
    }

    /// A legacy pipe-prefixed destination arg presents no sheet: only
    /// an explicit typed move/copy operation is honored (never a
    /// sniffed default to move).
    func testDestinationSheetRejectsLegacyPipeArg() {
        let (m, f) = demoFiles()
        let (managed, _) = mixedIDs(on: m.app!)
        let legacy = "move|" + FilesSection.multiArg([managed])
        XCTAssertNil(f.sheet(SheetRequest(FilesCommands.destinationSheet, in: .files, arg: legacy), m))
    }

    // MARK: row 2 — refused sources

    /// A refused source starts no transfer records.
    func testUploadToRefusedSourceStartsNoRecords() {
        let (m, f) = demoFiles()
        FilesSection.select(source: .downloads, m)
        f.upload(paths: ["/tmp/msg-s7a-refused.bin"], m)
        XCTAssertTrue(m.app!.transfers.items.isEmpty)
    }

    /// The demo happy path still records and finishes its transfers.
    func testUploadHappyPathFinishesRecords() {
        let (m, f) = demoFiles()
        FilesSection.select(source: .recent, m)
        f.upload(paths: ["/tmp/msg-s7a-ok.bin"], m)
        let items = m.app!.transfers.items
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.status, .done)
    }
}
