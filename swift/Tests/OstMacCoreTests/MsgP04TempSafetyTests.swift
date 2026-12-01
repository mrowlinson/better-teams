// MsgP04TempSafetyTests.swift — lane msg-p04 (P2-B08): the temp cleanup
// primitive must refuse non-owned targets, and play/turns destinations must
// stay inside owned private temp dirs (never fixed shared names).
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP04TempSafetyTests: XCTestCase {
    private func scratchDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msg-p04-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A directory under temp must survive removeTempFile (the old primitive
    /// deleted whatever file-URL was handed to it).
    func testRemoveTempFileRefusesDirectories() throws {
        let dir = try scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "bytes".write(
            to: dir.appendingPathComponent("keep.txt"), atomically: true,
            encoding: .utf8)
        SaveDestinations.removeTempFile(dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("keep.txt").path))
    }

    /// A symlink is not a regular file this stack created: it must survive
    /// (a fetcher-returned path may have been replaced mid-flight).
    func testRemoveTempFileRefusesSymlinks() throws {
        let dir = try scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("target.txt")
        try "t".write(to: target, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("alias.txt")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: target)
        SaveDestinations.removeTempFile(link)
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }

    /// D13 behavior preserved: an owned private temp file that exists is
    /// removed together with its now-empty parent dir.
    func testRemoveTempFileStillCleansOwnedFiles() throws {
        let url = try XCTUnwrap(SaveDestinations.privateTempFile(
            label: "msg-p04", leaf: "x.vtt"))
        try "vtt".write(to: url, atomically: true, encoding: .utf8)
        let parent = url.deletingLastPathComponent()
        SaveDestinations.removeTempFile(url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.path))
    }

    /// Play/turns destinations are always owned private temp files — never
    /// the legacy fixed shared names, even on the success path.
    func testPlayAndTurnsDestsStayOwned() throws {
        let tmp = FileManager.default.temporaryDirectory
            .standardizedFileURL.path
        let play = try RecordingsViewModel.playDest(
            for: RecordingItem(id: "r/1", name: "a.mp4"))
        XCTAssertTrue(URL(fileURLWithPath: play).standardizedFileURL.path
            .hasPrefix(tmp + "/"))
        XCTAssertTrue(SaveDestinations.isOwnedTempFile(
            URL(fileURLWithPath: play), label: "om-recordings-play"))
        XCTAssertFalse(play.hasSuffix("om-recordings-play-fallback"))
        let turns = try TranscriptsViewModel.turnsDest(
            for: TranscriptItem(id: "t/1", name: "a.vtt"))
        XCTAssertTrue(URL(fileURLWithPath: turns).standardizedFileURL.path
            .hasPrefix(tmp + "/"))
        XCTAssertTrue(SaveDestinations.isOwnedTempFile(
            URL(fileURLWithPath: turns), label: "om-transcripts-turns"))
        XCTAssertFalse(turns.hasSuffix("om-transcripts-turns-fallback"))
        // Leave no litter behind.
        SaveDestinations.removeTempFile(URL(fileURLWithPath: play))
        SaveDestinations.removeTempFile(URL(fileURLWithPath: turns))
    }
}
