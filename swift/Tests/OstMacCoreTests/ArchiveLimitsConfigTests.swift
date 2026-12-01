// ArchiveLimitsConfigTests.swift — review-del4 D11: configured limits are
// exercised with small fixtures (no real memory exhaustion). New API, so
// these run post-fix only; ArchiveCorruptionTests covers the pre-fix proof.
import Foundation
import XCTest

@testable import OstMacCore

@MainActor
final class ArchiveLimitsConfigTests: XCTestCase {
    func tmpURL(_ name: String, ext: String = "omar") -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("del4-\(name)-\(UInt32.random(in: 0 ... .max)).\(ext)")
    }

    private func makeMsg(_ id: String) -> ChatMessage {
        ChatMessage(id: id, sender: "Pat", timestamp: "2020-01-01T00:00:00Z", content: "limit fixture \(id)")
    }

    func testMaxMessagesEnforced() throws {
        let url = tmpURL("maxmsg")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export((0 ..< 10).map { makeMsg("\($0)") }, to: url)
        XCTAssertThrowsError(try ArchiveStore.load(from: url, limits: ArchiveLimits(maxMessages: 5))) { e in
            guard case ArchiveStoreError.corrupt = e else {
                return XCTFail("expected .corrupt, got \(e)")
            }
        }
        let (back, _) = try ArchiveStore.load(from: url, limits: ArchiveLimits(maxMessages: 10))
        XCTAssertEqual(back.count, 10)
    }

    func testMaxLineBytesEnforced() throws {
        let url = tmpURL("maxline")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export([makeMsg("1")], to: url)
        XCTAssertThrowsError(try ArchiveStore.load(from: url, limits: ArchiveLimits(maxLineBytes: 10))) { e in
            guard case ArchiveStoreError.corrupt = e else {
                return XCTFail("expected .corrupt, got \(e)")
            }
        }
    }

    func testMaxTotalBytesEnforced() throws {
        let url = tmpURL("maxtotal")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export((0 ..< 5).map { makeMsg("\($0)") }, to: url)
        XCTAssertThrowsError(
            try ArchiveStore.load(from: url, limits: ArchiveLimits(maxTotalExpandedBytes: 10))) { e in
                guard case ArchiveStoreError.corrupt = e else {
                    return XCTFail("expected .corrupt, got \(e)")
                }
            }
    }

    func testMaxFrameCountEnforced() throws {
        let url = tmpURL("maxframes")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export([makeMsg("1")], to: url, frameSize: 64)
        XCTAssertThrowsError(try ArchiveStore.load(from: url, limits: ArchiveLimits(maxFrameCount: 0))) { e in
            guard case ArchiveStoreError.corrupt = e else {
                return XCTFail("expected .corrupt, got \(e)")
            }
        }
    }

    func testForEachMessageVisitsWithoutAccumulating() throws {
        let url = tmpURL("foreach")
        defer { try? FileManager.default.removeItem(at: url) }
        let msgs = (0 ..< 50).map { makeMsg("\($0)") }
        try ArchiveStore.export(msgs, to: url)
        var count = 0
        var totalBytes = 0
        let stats = try ArchiveStore.forEachMessage(from: url) { m in
            count += 1
            totalBytes += m.content.count
        }
        XCTAssertEqual(count, 50)
        XCTAssertEqual(stats.messageCount, 50)
        XCTAssertGreaterThan(totalBytes, 0)
    }

    func testSearchIndexFileLimitEnforced() async throws {
        let url = tmpURL("idxfile", ext: "idx")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = LocalSearchStore()
        try await store.save(to: url)
        do {
            try await LocalSearchStore().load(from: url, limits: SearchIndexLimits(maxFileBytes: 10))
            XCTFail("expected .corrupt")
        } catch {
            guard case LocalSearchError.corrupt = error else {
                return XCTFail("expected .corrupt, got \(error)")
            }
        }
    }

    func testSearchIndexSnapshotLimitEnforced() async throws {
        let url = tmpURL("idxsnap", ext: "idx")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = LocalSearchStore()
        try await store.save(to: url)
        do {
            try await LocalSearchStore().load(from: url, limits: SearchIndexLimits(maxSnapshotBytes: 10))
            XCTFail("expected .corrupt")
        } catch {
            guard case LocalSearchError.corrupt = error else {
                return XCTFail("expected .corrupt, got \(error)")
            }
        }
        let reopened = LocalSearchStore()
        try await reopened.load(from: url)
        XCTAssertEqual(reopened.docCount, store.docCount)
    }
}
