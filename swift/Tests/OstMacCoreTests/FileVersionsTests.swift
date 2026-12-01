// FileVersionsTests.swift — om-i2-versions lane: model + store + FFI round-trip.
import XCTest

@testable import OstMacCore

@MainActor
final class FileVersionsTests: XCTestCase {
    func testFileVersionDecodesCoreEnvelope() throws {
        let json = """
        {"ok":true,"drive_id":"D1","item_id":"I1","versions":[
          {"id":"3.0","size":48211,
           "modified":"2026-09-20T10:00:00Z","modified_by":"Megan Harper"},
          {"id":"2.0","size":0,"modified":null,"modified_by":null}
        ]}
        """.data(using: .utf8)!
        let resp = try JSONDecoder().decode(FileVersionsResponse.self, from: json)
        XCTAssertTrue(resp.ok)
        XCTAssertEqual(resp.drive_id, "D1")
        XCTAssertEqual(resp.item_id, "I1")
        XCTAssertEqual(resp.versions.count, 2)
        let v = resp.versions[0]
        XCTAssertEqual(v.id, "3.0")
        XCTAssertEqual(v.size, 48211)
        XCTAssertEqual(v.modified, "2026-09-20T10:00:00Z")
        XCTAssertEqual(v.modified_by, "Megan Harper")
        XCTAssertEqual(v.sizeLabel, "48 KB")
        XCTAssertNil(resp.versions[1].modified)
    }

    func testVersionDownloadDestinationKeepsExtension() {
        let pdf = FileVersionsStore.versionDownloadDestination(filename: "deck.pdf", versionID: "3.0")
        XCTAssertTrue(pdf.hasSuffix("/Downloads/deck-v3.0.pdf"))
        let bare = FileVersionsStore.versionDownloadDestination(filename: "README", versionID: "1.0")
        XCTAssertTrue(bare.hasSuffix("/Downloads/README-v1.0"))
        // Slashes in the id never escape ~/Downloads.
        let evil = FileVersionsStore.versionDownloadDestination(filename: "a.txt", versionID: "../x")
        XCTAssertTrue(evil.hasSuffix("/Downloads/a-v.._x.txt"))
        XCTAssertFalse(evil.contains("../"))
    }

    func testShowDemoAdoptsVersions() {
        let store = FileVersionsStore()
        store.showDemo(
            driveID: "D1", itemID: "I1", filename: "deck.pdf",
            versions: [FileVersion(id: "3.0", size: 10)])
        XCTAssertEqual(store.driveID, "D1")
        XCTAssertEqual(store.itemID, "I1")
        XCTAssertEqual(store.filename, "deck.pdf")
        XCTAssertEqual(store.versions.count, 1)
        XCTAssertEqual(store.state, .loaded)
        let empty = FileVersionsStore()
        empty.showDemo(driveID: "D", itemID: "I", filename: "x", versions: [])
        XCTAssertEqual(empty.state, .empty)
    }

    func testListErrorSurfacesMessage() async {
        let store = FileVersionsStore(list: { _, _ in throw CoreCallError.failed("versions: boom") })
        store.open(driveID: "D1", itemID: "I1", filename: "deck.pdf")
        await TestWait.until(interval: 0.02) { if case .error = store.state { return true } else { return false } }
        if case let .error(m) = store.state {
            XCTAssertEqual(m, "versions: boom")
        } else {
            XCTFail("expected error state, got \(store.state)")
        }
    }

    func testRestoreMarksRestored() async {
        let store = FileVersionsStore(
            list: { _, _ in FileVersionsResponse(ok: true, versions: [FileVersion(id: "2.0")]) },
            restore: { _, _, ver in FileVersionRestoreResponse(ok: true, version_id: ver) }
        )
        store.open(driveID: "D1", itemID: "I1", filename: "deck.pdf")
        await TestWait.until(interval: 0.02) { store.state == .loaded }
        XCTAssertEqual(store.state, .loaded)
        store.restore(store.versions[0])
        await TestWait.until(interval: 0.02) { store.restoredID != nil }
        XCTAssertEqual(store.restoredID, "2.0")
    }

    // MARK: review-misc2 group 4 (account/drive/item/version keys,
    // demo invalidation, reset state)

    func testLateRestoreAfterFileSwitchDropped() async {
        let gate = DispatchSemaphore(value: 0)
        let landed = LockedBox(false)
        let store = FileVersionsStore(
            list: { _, item in
                FileVersionsResponse(
                    ok: true,
                    versions: [FileVersion(id: item == "A" ? "v1" : "v2")])
            },
            restore: { _, _, ver in
                gate.wait()
                landed.mutate { $0 = true }
                return FileVersionRestoreResponse(ok: true, version_id: ver)
            })
        store.open(driveID: "D", itemID: "A", filename: "a.pdf")
        await TestWait.until(interval: 0.02) { store.state == .loaded }
        store.restore(store.versions[0])
        await TestWait.until(interval: 0.02) { !store.restoringIDs.isEmpty }
        // Switch files: the pending restore belongs to A, not B.
        store.open(driveID: "D", itemID: "B", filename: "b.pdf")
        await TestWait.until(interval: 0.02) {
            store.versions.map(\.id) == ["v2"]
        }
        gate.signal()
        // The completion must have landed before asserting: the
        // fetcher returning no longer implies it (open cleared the set).
        await TestWait.until(interval: 0.02) { landed.value }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(store.restoredID, "A's late restore must not land on B")
        XCTAssertEqual(store.versions.map(\.id), ["v2"])
    }

    func testShowDemoInvalidatesLiveRead() async {
        let gate = DispatchSemaphore(value: 0)
        let store = FileVersionsStore(
            list: { _, _ in
                gate.wait()
                return FileVersionsResponse(
                    ok: true, versions: [FileVersion(id: "live")])
            })
        store.open(driveID: "D", itemID: "A", filename: "a.pdf")
        await TestWait.until(interval: 0.02) { store.state == .loading }
        let demo = [FileVersion(id: "demo-1")]
        store.showDemo(driveID: "D", itemID: "A", filename: "a.pdf", versions: demo)
        XCTAssertEqual(store.versions.map(\.id), ["demo-1"])
        gate.signal()
        // The live completion must not overwrite the demo rows.
        let flipped = await TestWait.until(ceiling: 3, interval: 0.02) {
            store.versions.map(\.id) != ["demo-1"]
        }
        XCTAssertFalse(flipped)
        XCTAssertEqual(store.state, .loaded)
    }

    func testOpenResetsInFlightActions() async {
        let gate = DispatchSemaphore(value: 0)
        let store = FileVersionsStore(
            list: { _, _ in FileVersionsResponse(ok: true, versions: [FileVersion(id: "v1")]) },
            restore: { _, _, ver in
                gate.wait()
                return FileVersionRestoreResponse(ok: true, version_id: ver)
            })
        store.open(driveID: "D", itemID: "A", filename: "a.pdf")
        await TestWait.until(interval: 0.02) { store.state == .loaded }
        store.restore(store.versions[0])
        await TestWait.until(interval: 0.02) { !store.restoringIDs.isEmpty }
        store.open(driveID: "D", itemID: "B", filename: "b.pdf")
        XCTAssertTrue(store.restoringIDs.isEmpty, "open resets the previous file's actions")
        gate.signal()
    }

    /// Smoke F8: subtitle renders the stamp in chat-timestamp
    /// style, never raw ISO.
    func testSubtitleFormatsStampChatStyle() {
        let v = FileVersion(
            id: "3.0", size: 48211,
            modified: "2026-09-20T10:00:00Z",
            modified_by: "Megan Harper")
        let sub = v.subtitle
        XCTAssertTrue(sub.hasPrefix("v3.0 · Megan Harper · "))
        XCTAssertFalse(sub.contains("2026-09-20T10:00:00Z"))
        XCTAssertFalse(sub.contains("T10:00"))
        XCTAssertTrue(sub.hasSuffix(ChatMessage.shortTime("2026-09-20T10:00:00Z")))
    }

    func testSubtitleOmitsMissingParts() {
        XCTAssertEqual(FileVersion(id: "2.0").subtitle, "v2.0")
        let noBy = FileVersion(id: "2.0", modified: "2026-09-20T10:00:00Z")
        XCTAssertEqual(
            noBy.subtitle,
            "v2.0 · \(ChatMessage.shortTime("2026-09-20T10:00:00Z"))")
        let noStamp = FileVersion(id: "1.0", modified_by: "Megan Harper")
        XCTAssertEqual(noStamp.subtitle, "v1.0 · Megan Harper")
    }

    /// Live FFI round-trip: empty args rejected by core before any network.
    func testLiveFFIEmptyArgsThrow() {
        XCTAssertThrowsError(try RustCore.fileVersions(driveID: "", itemID: "I1"))
        XCTAssertThrowsError(try RustCore.fileVersionRestore(driveID: "D1", itemID: "I1", versionID: "  "))
        XCTAssertThrowsError(
            try RustCore.fileVersionDownload(driveID: "D1", itemID: "", versionID: "1.0", dest: "/tmp/x"))
    }
}
