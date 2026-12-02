// MsgP4aSaveFlightTests.swift — lane msg-p4a F2: eligibility and duplicate
// flights are decided BEFORE reserving; one flight owns every continuation
// (success/failure/cancel) so no claim litters and no flag sticks.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP4aSaveFlightTests: XCTestCase {
    /// A save with no drive_id and no download_url is rejected before
    /// any reservation: no empty file may appear in ~/Downloads.
    func testSaveWithoutDriveOrURLReservesNothing() async {
        let leaf = "msg-p4a-nodrive-probe.pdf"
        let dest = SharedFilesStore.downloadDestination(filename: leaf)
        try? FileManager.default.removeItem(atPath: dest)
        defer { try? FileManager.default.removeItem(atPath: dest) }
        let store = SharedFilesStore(download: { _, _, _ in
            XCTFail("ineligible save must never reach the fetcher")
            throw CoreCallError.failed("must not fetch")
        })
        store.save(SharedFile(id: "nd1", name: leaf, size: 10))
        let settled = await TestWait.until { !store.savingIDs.contains("nd1") }
        XCTAssertTrue(settled)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: dest),
            "rejected save must reserve nothing: \(dest)")
        if case .error = store.state {
            XCTFail("rejected save is a quiet no-op, not an error")
        }
    }

    /// A second saveAs of the same file joins the live flight: one fetch,
    /// and both continuations fire when it fails.
    func testDuplicateSaveAsJoinsFlight() async {
        let calls = LockedBox<[String]>([])
        let gate = DispatchSemaphore(value: 0)
        let store = SharedFilesStore(download: { _, _, dest in
            calls.mutate { $0.append(dest) }
            _ = gate.wait(timeout: .now() + TestWait.hangCeiling)
            throw CoreCallError.failed("net down")
        })
        let file = SharedFile(id: "dj1", name: "join.pdf", size: 1, drive_id: "D1")
        let first = LockedBox<String?>(nil)
        let second = LockedBox<String?>(nil)
        store.saveAs(file, to: "/tmp/msg-p4a-join-1.pdf") { _, failure in
            first.mutate { $0 = failure }
        }
        store.saveAs(file, to: "/tmp/msg-p4a-join-2.pdf") { _, failure in
            second.mutate { $0 = failure }
        }
        let joined = await TestWait.until { calls.value.count == 1 }
        XCTAssertTrue(joined)
        // Duplicate joined, not fetched: release the single flight.
        gate.signal()
        let done = await TestWait.until { first.value != nil && second.value != nil }
        XCTAssertTrue(done, "both continuations must fire (joined flight owns all)")
        XCTAssertEqual(calls.value.count, 1)
        XCTAssertEqual(first.value, "net down")
        XCTAssertEqual(second.value, "net down")
    }

    /// A double Preview joins one flight: one fetch, one panel open, and
    /// no abandoned second claim littering ~/Downloads.
    func testDoublePreviewJoinsSingleFlight() async {
        let leaf = "msg-p4a-deck.pdf"
        defer {
            let dir = UserFolders.downloads().path
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
                if name == leaf || name.hasPrefix("msg-p4a-deck ") {
                    try? FileManager.default.removeItem(atPath: (dir as NSString).appendingPathComponent(name))
                }
            }
        }
        let calls = LockedBox<Int>(0)
        let opened = LockedBox<[String]>([])
        let gate = DispatchSemaphore(value: 0)
        let store = UnifiedFilesStore(
            list: { _, _, _ in SharedFilesResponse(ok: true, files: []) },
            recents: { _ in DriveRecentsResponse(ok: true, files: []) },
            download: { _, _, dest in
                calls.mutate { $0 += 1 }
                _ = gate.wait(timeout: .now() + TestWait.hangCeiling)
                try? Data("deck".utf8).write(to: URL(fileURLWithPath: dest))
                return SharedFileDownloadResponse(ok: true, path: dest, bytes: 4)
            },
            preview: { path in opened.mutate { $0.append(path) } })
        let row = UnifiedFileRow(
            file: SharedFile(id: "pv1", name: leaf, size: 1, drive_id: "D1"),
            source: .drive, sourceName: "OneDrive")
        store.preview(row)
        store.preview(row) // joins: no second claim, no second panel
        let flying = await TestWait.until { calls.value == 1 }
        XCTAssertTrue(flying)
        gate.signal()
        let done = await TestWait.until { opened.value.count == 1 }
        XCTAssertTrue(done, "joined preview opens exactly one panel")
        XCTAssertEqual(calls.value, 1, "double preview must fly once")
        let leftovers = ((try? FileManager.default.contentsOfDirectory(
            atPath: UserFolders.downloads().path)) ?? [])
            .filter { $0 == leaf || $0.hasPrefix("msg-p4a-deck ") }
        XCTAssertEqual(leftovers.count, 1, "no abandoned duplicate claim: \(leftovers)")
    }

    /// A switch mid-download drops the completion: no saved path paints
    /// the new account's view and the joined continuation stays silent.
    func testDownloadCompletionDroppedAfterAccountSwitch() async {
        let leaf = "msg-p4a-switch-probe.pdf"
        defer {
            let dir = UserFolders.downloads().path
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
                if name == leaf || name.hasPrefix("msg-p4a-switch-probe ") {
                    try? FileManager.default.removeItem(atPath: (dir as NSString).appendingPathComponent(name))
                }
            }
        }
        let gate = DispatchSemaphore(value: 0)
        let store = UnifiedFilesStore(
            list: { _, _, _ in SharedFilesResponse(ok: true, files: []) },
            recents: { _ in DriveRecentsResponse(ok: true, files: []) },
            download: { _, _, dest in
                _ = gate.wait(timeout: .now() + TestWait.hangCeiling)
                return SharedFileDownloadResponse(ok: true, path: dest, bytes: 1)
            })
        store.accountID = "A"
        let row = UnifiedFileRow(
            file: SharedFile(id: "sw1", name: "msg-p4a-switch-probe.pdf", size: 1, drive_id: "D1"),
            source: .drive, sourceName: "OneDrive")
        let heard = LockedBox<Int>(0)
        store.save(row) { _ in heard.mutate { $0 += 1 } }
        let flying = await TestWait.until { store.savingIDs.contains(row.id) }
        XCTAssertTrue(flying)
        store.accountID = "B"
        gate.signal()
        let drained = await TestWait.until { !store.savingIDs.contains(row.id) }
        XCTAssertTrue(drained)
        XCTAssertTrue(store.savedPaths.isEmpty, "stale success must not paint the new account")
        XCTAssertEqual(heard.value, 0, "stale continuation stays silent on switch")
    }
}
