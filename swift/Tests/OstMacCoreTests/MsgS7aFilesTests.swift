// MsgS7aFilesTests.swift — lane msg-s7a (message.md Part 1 §7 rows 1-3):
// composite file identity in pop-outs, upload account binding, and the
// over-cap gate. Synthetic fixtures only.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS7aFilesTests: XCTestCase {
    // MARK: row 1 — pop-out identity (drive-qualified keys)

    /// Same item id on two drives pops twice with distinct keys: the
    /// second pop is not refused as a dup, and a refresh paints each
    /// snapshot from its own drive's row.
    func testPopOutKeysQualifyDrive() {
        let pops = FilePopOutStore()
        let a = SharedFile(id: "dup", name: "a.txt", size: 10, drive_id: "driveA")
        let b = SharedFile(id: "dup", name: "b.txt", size: 20, drive_id: "driveB")
        guard let va = pops.pop(chatID: "c1", file: a),
              let vb = pops.pop(chatID: "c1", file: b) else {
            XCTFail("same item id on two drives must pop twice")
            return
        }
        XCTAssertNotEqual(va.key, vb.key)
        // A refresh for driveA's rows must not repaint driveB's snapshot.
        let renamed = SharedFile(id: "dup", name: "a2.txt", size: 10, drive_id: "driveA")
        XCTAssertTrue(pops.refresh(chatID: "c1", files: [renamed]))
        XCTAssertEqual(pops.entry(for: va.key)?.file.name, "a2.txt")
        XCTAssertEqual(pops.entry(for: vb.key)?.file.name, "b.txt")
    }

    /// Drive-less files keep the legacy 2-part key shape (existing keys,
    /// fixtures and restore paths resolve unchanged). Old-API only:
    /// also runs against unfixed code (passes there).
    func testPopOutKeysStayLegacyWithoutDrive() {
        let pops = FilePopOutStore()
        let f = SharedFile(id: "f1", name: "a.txt", size: 1)
        let v = pops.pop(chatID: "c1", file: f)
        XCTAssertEqual(v?.key, FilePopOutStore.key(chatID: "c1", fileID: "f1"))
        XCTAssertTrue(pops.confirmDeleted(keys: [v!.key]))
        XCTAssertNil(pops.entry(for: v!.key))
    }

    /// A confirmed delete for one drive's file drops only that drive's
    /// snapshot; the same-id snapshot on another drive survives.
    func testConfirmedDeleteIsDriveScoped() async {
        let fA = SharedFile(id: "dup", name: "a.txt", size: 10, drive_id: "driveA")
        let fB = SharedFile(id: "dup", name: "b.txt", size: 20, drive_id: "driveB")
        let store = SharedFilesStore(
            list: { _, _ in SharedFilesResponse(ok: true, files: [fA, fB]) },
            delete: { _, _ in SharedFileDeleteResponse(ok: true, id: "dup") })
        store.open(chatID: "c1")
        let listed = await TestWait.until { store.files.count == 2 }
        XCTAssertTrue(listed)
        let pops = FilePopOutStore()
        guard let va = pops.pop(chatID: "c1", file: fA),
              let vb = pops.pop(chatID: "c1", file: fB) else {
            XCTFail("same item id on two drives must pop twice")
            return
        }
        store.delete(fA)
        let recorded = await TestWait.until { !store.confirmedDeletedKeys.isEmpty }
        XCTAssertTrue(recorded)
        XCTAssertTrue(pops.confirmDeleted(keys: store.confirmedDeletedKeys))
        XCTAssertNil(pops.entry(for: va.key))
        XCTAssertNotNil(pops.entry(for: vb.key))
    }

    // MARK: row 2 — upload binding + gate

    /// Over-cap paths gate synchronously: the error banner names them,
    /// the fetcher never runs for them, and no rows are added.
    func testOversizedUploadGatesBeforeFetch() async {
        var fetched: [String] = []
        let store = UnifiedFilesStore(
            list: { _, _, _ in SharedFilesResponse(ok: true, files: []) },
            recents: { _ in DriveRecentsResponse(ok: true, files: []) },
            upload: { _, path in
                fetched.append(path)
                return SharedFileUploadResponse(
                    ok: true, file: SharedFile(id: "u", name: "f", size: 1))
            },
            sizeProbe: { path in path == "/tmp/big.bin" ? 5 * 1024 * 1024 : 1 })
        store.load(chats: [("chatA", "Chat A")], channels: [])
        store.upload(paths: ["/tmp/big.bin"])
        XCTAssertEqual(store.gatedUploads, ["/tmp/big.bin"])
        XCTAssertNotNil(store.uploadError)
        XCTAssertTrue(fetched.isEmpty)
        XCTAssertTrue(store.rows.isEmpty)
    }

    /// An account switch mid-upload drops the late completion: no rows
    /// land on the new profile and no error paints its state.
    func testUploadCompletionDroppedAfterAccountSwitch() async {
        let gate = DispatchSemaphore(value: 0)
        let store = UnifiedFilesStore(
            list: { _, _, _ in SharedFilesResponse(ok: true, files: []) },
            recents: { _ in DriveRecentsResponse(ok: true, files: []) },
            upload: { _, _ in
                _ = gate.wait(timeout: .now() + TestWait.hangCeiling)
                return SharedFileUploadResponse(
                    ok: true, file: SharedFile(id: "u", name: "f", size: 1))
            },
            sizeProbe: { _ in 1 })
        store.accountID = "A"
        store.load(chats: [("chatA", "Chat A")], channels: [])
        store.upload(paths: ["/tmp/a.pdf"])
        let flying = await TestWait.until { store.uploading }
        XCTAssertTrue(flying)
        store.accountID = "B"
        gate.signal()
        let drained = await TestWait.until(ceiling: 5) { !store.uploading }
        XCTAssertTrue(drained)
        XCTAssertTrue(store.rows.isEmpty)
    }
}
