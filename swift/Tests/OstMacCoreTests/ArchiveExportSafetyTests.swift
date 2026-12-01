// ArchiveExportSafetyTests.swift — review-del4 D12: export must not
// destroy the good file before it knows it can finish. Old-API tests run
// pre-fix (failing) and post-fix (passing); the oversized-frameSize test
// traps pre-fix so it runs post-fix only.
import Foundation
import XCTest

@testable import OstMacCore

final class ArchiveExportSafetyTests: XCTestCase {
    func tmpURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("del4-\(name)-\(UInt32.random(in: 0 ... .max)).omar")
    }

    private func makeMsg(_ id: String, content: String) -> ChatMessage {
        ChatMessage(id: id, sender: "Pat", timestamp: "2020-01-01T00:00:00Z", content: content)
    }

    /// Every frame's declared expanded size must respect the requested
    /// frame size: a single JSON line larger than the frame is split.
    func testOversizedLineSplitsIntoBoundedFrames() throws {
        let url = tmpURL("splitline")
        defer { try? FileManager.default.removeItem(at: url) }
        let big = String(repeating: "0123456789ABCDEF", count: 1024) // 16KB line
        let msgs = [makeMsg("1", content: big), makeMsg("2", content: "small")]
        let stats = try ArchiveStore.export(msgs, to: url, frameSize: 64)
        XCTAssertGreaterThan(stats.frameCount, 2)
        let data = try Data(contentsOf: url)
        var off = ArchiveStore.headerSize
        var frames = 0
        while off < data.count {
            XCTAssertLessThanOrEqual(off + ArchiveStore.frameHeaderSize, data.count)
            let uncompLen = Int(ArchiveIO.getU32(data, at: off + 8))
            XCTAssertLessThanOrEqual(uncompLen, 64, "frame \(frames) exceeds frameSize")
            let compLen = Int(ArchiveIO.getU32(data, at: off + 4))
            // v2 frames carry a checksum trailer the dull stride must skip.
            off += ArchiveStore.frameHeaderSize + compLen + ArchiveStore.frameTrailerSize
            frames += 1
        }
        XCTAssertEqual(frames, stats.frameCount)
        let (back, _) = try ArchiveStore.load(from: url)
        XCTAssertEqual(try ArchiveStore.canonicalData(back), try ArchiveStore.canonicalData(msgs))
    }

    /// No sibling temporary files leak next to the destination.
    func testExportLeavesNoTempSiblings() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("del4-notmpdir-\(UInt32.random(in: 0 ... .max))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("dest.omar")
        _ = try ArchiveStore.export([makeMsg("1", content: "x")], to: url)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        XCTAssertEqual(files, ["dest.omar"], "temp siblings left behind: \(files)")
        // Destination is a complete, loadable archive.
        let (back, _) = try ArchiveStore.load(from: url)
        XCTAssertEqual(back.count, 1)
    }

    /// A rejected export (bad frameSize) leaves a pre-existing destination
    /// untouched.
    func testRejectedExportPreservesExisting() throws {
        let url = tmpURL("preserve")
        defer { try? FileManager.default.removeItem(at: url) }
        let msgs = [makeMsg("1", content: "keep me")]
        _ = try ArchiveStore.export(msgs, to: url)
        let before = try Data(contentsOf: url)
        XCTAssertThrowsError(try ArchiveStore.export(msgs, to: url, frameSize: 0))
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    /// frameSize near Int.max must be rejected, not wrap frameSize+4096.
    /// (Pre-fix this traps, so it runs post-fix only.)
    func testGiganticFrameSizeRejected() throws {
        let url = tmpURL("gigaframe")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(
            try ArchiveStore.export([makeMsg("1", content: "x")], to: url, frameSize: Int.max))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
