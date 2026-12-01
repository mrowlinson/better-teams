// SaveDestinationsTests.swift — D13 regression: default save
// destinations must stay contained (remote names are path components).
import XCTest

@testable import OstMacCore

@MainActor
final class SaveDestinationsTests: XCTestCase {
    private var downloadsDir: String {
        UserFolders.downloads().standardizedFileURL.path
    }

    private func assertContained(_ path: String, file: StaticString = #filePath, line: UInt = #line) {
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        let components = URL(fileURLWithPath: path).pathComponents
        XCTAssertFalse(components.contains(".."), "destination escapes: \(p)", file: file, line: line)
        XCTAssertTrue(
            p == downloadsDir || p.hasPrefix(downloadsDir + "/"),
            "destination escapes ~/Downloads: \(p)", file: file, line: line)
    }

    func testSharedDownloadDestinationContainsTraversal() {
        assertContained(SharedFilesStore.downloadDestination(filename: "../../etc/passwd"))
        assertContained(SharedFilesStore.downloadDestination(filename: ".."))
        assertContained(SharedFilesStore.downloadDestination(filename: "a/b\\c.txt"))
    }

    func testVersionDownloadDestinationContainsTraversal() {
        assertContained(FileVersionsStore.versionDownloadDestination(
            filename: "../x", versionID: "3.0"))
        assertContained(FileVersionsStore.versionDownloadDestination(
            filename: "deck.pdf", versionID: "../../y"))
    }

    func testRecordingTranscriptDestinationsContained() {
        let rec = RecordingItem(id: "r/1", name: "../../evil.mp4")
        assertContained(RecordingsViewModel.downloadsDest(for: rec))
        let tr = TranscriptItem(id: "t/1", name: "..\\evil.vtt")
        assertContained(TranscriptsViewModel.downloadsDest(for: tr))
    }

    // MARK: - Central helper contract

    func testSanitizeLeaf() {
        XCTAssertEqual(SaveDestinations.sanitizeLeaf("report.pdf"), "report.pdf")
        XCTAssertEqual(SaveDestinations.sanitizeLeaf("../../etc/passwd"), ".._.._etc_passwd")
        XCTAssertEqual(SaveDestinations.sanitizeLeaf("a/b\\c:d"), "a_b_c:d")
        XCTAssertEqual(SaveDestinations.sanitizeLeaf("   "), "download")
        XCTAssertEqual(SaveDestinations.sanitizeLeaf(""), "download")
        XCTAssertEqual(SaveDestinations.sanitizeLeaf("."), "download")
        XCTAssertEqual(SaveDestinations.sanitizeLeaf(".."), "download")
        XCTAssertFalse(SaveDestinations.sanitizeLeaf("x").contains("/"))
        // Byte cap keeps the extension and stays within limits.
        let long = String(repeating: "é", count: 200) + ".pdf"
        let capped = SaveDestinations.sanitizeLeaf(long)
        XCTAssertTrue(capped.hasSuffix(".pdf"))
        XCTAssertTrue(capped.utf8.count <= SaveDestinations.maxLeafBytes)
    }

    func testContainedURLProvesContainment() {
        let dir = UserFolders.downloads()
        let inside = SaveDestinations.containedURL(dir: dir, leaf: "a b.pdf")
        XCTAssertEqual(inside?.path, dir.appendingPathComponent("a b.pdf").path)
        // Hostile leaves sanitize to a contained leaf (never nil here —
        // sanitization removes every escape), and no result escapes.
        for leaf in ["../../etc/passwd", "..", "a/b", "C:\\x"] {
            let url = SaveDestinations.containedURL(dir: dir, leaf: leaf)
            XCTAssertNotNil(url, leaf)
            let p = url!.standardizedFileURL.path
            XCTAssertTrue(p == dir.path || p.hasPrefix(dir.path + "/"), p)
        }
    }

    func testReserveIsExclusiveAndWrites() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("om-del5-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = SaveDestinations.reserve(dir: dir, leaf: "a.pdf")
        XCTAssertNotNil(first)
        // The name is held: a second claim takes "a 2.pdf".
        let second = SaveDestinations.reserve(dir: dir, leaf: "a.pdf")
        XCTAssertNotNil(second)
        XCTAssertNotEqual(first!.url.path, second!.url.path)
        XCTAssertTrue(second!.url.lastPathComponent.hasPrefix("a 2"))
        try first!.handle.write(contentsOf: Data("one".utf8))
        try first!.handle.close()
        try second!.handle.close()
        XCTAssertEqual(try Data(contentsOf: first!.url), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: second!.url).count, 0)
        let written = SaveDestinations.reserveAndWrite(dir: dir, leaf: "b.txt", bytes: Data("hi".utf8))
        XCTAssertEqual(try Data(contentsOf: written!), Data("hi".utf8))
    }

    func testPrivateTempIsUniqueOwnedAndRemovable() {
        let a = SaveDestinations.privateTempFile(label: "om-del5", leaf: "x-v1.vtt")
        let b = SaveDestinations.privateTempFile(label: "om-del5", leaf: "x-v1.vtt")
        XCTAssertNotNil(a)
        XCTAssertNotNil(b)
        XCTAssertNotEqual(a, b) // unique per call
        XCTAssertTrue(SaveDestinations.isInTempDir(a!))
        XCTAssertTrue(SaveDestinations.isOwnedTempFile(a!, label: "om-del5"))
        XCTAssertFalse(SaveDestinations.isOwnedTempFile(a!, label: "om-other"))
        // Demo caches and stream URLs are never "owned".
        XCTAssertFalse(SaveDestinations.isOwnedTempFile(
            URL(string: "https://x/dl")!, label: "om-del5"))
        XCTAssertFalse(SaveDestinations.isOwnedTempFile(
            URL(fileURLWithPath: "/tmp/om-test-r2.mp4"), label: "om-recordings-play"))
        SaveDestinations.removeTempFile(a)
        SaveDestinations.removeTempFile(b)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a!.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: a!.deletingLastPathComponent().path))
    }

    func testDemoDestinationStaysOwned() {
        let out = SaveDestinations.demoDestination(label: "BetterTeamsDemo", for: "/~/Downloads/a b.pdf")
        XCTAssertTrue(out.hasSuffix("BetterTeamsDemo/a b.pdf"))
        XCTAssertTrue(SaveDestinations.isInTempDir(URL(fileURLWithPath: out)))
        // An absolute hostile dest collapses to its sanitized leaf.
        let evil = SaveDestinations.demoDestination(label: "BetterTeamsDemo", for: "/etc/passwd")
        XCTAssertTrue(evil.hasSuffix("BetterTeamsDemo/passwd"))
    }

    func testReconcileClaimDropsUnhonoredClaims() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("om-del5-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let claim = SaveDestinations.reserve(dir: dir, leaf: "a.pdf")!
        try claim.handle.close()
        // Fetcher wrote elsewhere: the empty claim goes.
        SaveDestinations.reconcileClaim(claim.url, returnedPath: "/tmp/elsewhere.pdf")
        XCTAssertFalse(FileManager.default.fileExists(atPath: claim.url.path))
        let kept = SaveDestinations.reserve(dir: dir, leaf: "a.pdf")!
        try kept.handle.close()
        // Fetcher echoed the claim: it stays.
        SaveDestinations.reconcileClaim(kept.url, returnedPath: kept.url.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.url.path))
    }

    // MARK: - Save As stays verbatim + quick save never overwrites

    func testSaveAsHonorsExplicitDestinationVerbatim() async {
        let got = LockedBox<String?>(nil)
        let store = SharedFilesStore(download: { _, _, dest in
            got.mutate { $0 = dest }
            return SharedFileDownloadResponse(ok: true, path: dest, bytes: 0)
        })
        let file = SharedFile(id: "f1", name: "../../evil.pdf", drive_id: "D1")
        let explicit = "/tmp/BetterTeamsDel5/My Pick.pdf"
        store.saveAs(file, to: explicit)
        var seen: String? = nil
        for _ in 0 ..< 200 {
            if let v = got.value { seen = v; break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        // Verbatim: no sanitize, no relocate, no reservation.
        XCTAssertEqual(seen, explicit)
        XCTAssertEqual(store.savedPath, explicit)
    }

    func testQuickSaveNeverOverwrites() async throws {
        let store = SharedFilesStore(download: { _, _, dest in
            try? Data("x".utf8).write(to: URL(fileURLWithPath: dest))
            return SharedFileDownloadResponse(ok: true, path: dest, bytes: 1)
        })
        let file = SharedFile(id: "f1", name: "dup.pdf", drive_id: "D1")
        store.save(file)
        for _ in 0 ..< 200 {
            if store.savedPath != nil { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard let first = store.savedPath else {
            XCTFail("first save never completed")
            return
        }
        XCTAssertTrue(first.hasSuffix("/Downloads/dup.pdf"))
        // A second save of the same name claims a fresh name (the first
        // file's bytes are untouched).
        let store2 = SharedFilesStore(download: { _, _, dest in
            try? Data("y".utf8).write(to: URL(fileURLWithPath: dest))
            return SharedFileDownloadResponse(ok: true, path: dest, bytes: 1)
        })
        store2.save(file)
        for _ in 0 ..< 200 {
            if store2.savedPath != nil { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard let second = store2.savedPath else {
            XCTFail("second save never completed")
            try? FileManager.default.removeItem(atPath: first)
            return
        }
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: first)), Data("x".utf8))
        try? FileManager.default.removeItem(atPath: first)
        try? FileManager.default.removeItem(atPath: second)
    }
}
