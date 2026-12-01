// CacheClearRaceTests.swift — review-del4 D10: cache clears must not race
// queued writes/reads. All tests use only the pre-existing API so they run
// against unfixed code (where they fail) and fixed code (where they pass).
import Foundation
import XCTest

@testable import OstMacCore

final class CacheClearRaceTests: XCTestCase {
    func scratchDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("del4-\(name)-\(UInt32.random(in: 0 ... .max))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - SectionCache

    func testSectionMemorySaveThenRemoveAllStaysEmpty() {
        let cache = SectionCache.memoryOnly()
        cache.save("v", key: "a")
        cache.removeAll()
        cache.flush()
        XCTAssertNil(cache.load(String.self, key: "a"))
    }

    func testSectionDiskQueuedSaveDroppedByRemoveAll() throws {
        let dir = try scratchDir("section-disk")
        let cache = SectionCache(directory: dir)
        cache.save("v", key: "a")
        cache.removeAll()
        cache.flush()
        XCTAssertNil(cache.load(String.self, key: "a"))
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        XCTAssertTrue(files.isEmpty, "stray files after removeAll: \(files)")
    }

    func testSectionTwoOwnersSameDirSerialize() throws {
        let dir = try scratchDir("section-owners")
        let a = SectionCache(directory: dir)
        let b = SectionCache(directory: dir)
        a.save("v", key: "a")
        b.removeAll()
        b.flush()
        a.flush()
        XCTAssertNil(a.load(String.self, key: "a"))
    }

    func testSectionFailedWriteRetriesIdenticalBytes() throws {
        // Occupy the directory path with a regular file so every write
        // fails; then repair it. A cache that tracks only memory equality
        // skips the retry and the value is lost forever.
        let parent = try scratchDir("section-retry")
        let blocked = parent.appendingPathComponent("blocked", isDirectory: true)
        FileManager.default.createFile(atPath: blocked.path, contents: Data([1]))
        let cache = SectionCache(directory: blocked)
        cache.save("v", key: "a")
        cache.flush()
        // Memory still serves the value even though disk failed.
        XCTAssertEqual(cache.load(String.self, key: "a"), "v")
        try FileManager.default.removeItem(at: blocked)
        cache.save("v", key: "a")
        cache.flush()
        let files = (try? FileManager.default.contentsOfDirectory(atPath: blocked.path)) ?? []
        XCTAssertFalse(files.isEmpty, "identical bytes were never retried to disk")
        let fresh = SectionCache(directory: blocked)
        XCTAssertEqual(fresh.load(String.self, key: "a"), "v")
    }

    // MARK: - MessageHistoryCache

    private func historyMsg(_ id: String) -> ChatMessage {
        ChatMessage(id: id, sender: "Pat", timestamp: "2020-01-01T00:00:00Z", content: "x")
    }

    func testHistoryLoadAfterRemoveAllIsNil() throws {
        let dir = try scratchDir("history-clear")
        let cache = MessageHistoryCache(directory: dir)
        // A fat entry plus decoy chats widens the race window: the queued
        // removal cannot finish before the synchronous load reads.
        let big = (0 ..< 2000).map { historyMsg("m\($0)") }
        cache.store(chatID: "c", messages: big, pageToken: "tok")
        for i in 0 ..< 300 {
            cache.store(chatID: "decoy\(i)", messages: [historyMsg("d\(i)")], pageToken: nil)
        }
        cache.flush()
        cache.removeAll()
        XCTAssertNil(cache.load(chatID: "c"), "load resurrected an entry after removeAll")
        cache.flush()
        XCTAssertNil(cache.load(chatID: "c"), "memory was repopulated after removeAll")
    }

    func testHistoryEmptyStoreClearsConversation() throws {
        let dir = try scratchDir("history-empty")
        let cache = MessageHistoryCache(directory: dir)
        cache.store(chatID: "c", messages: [historyMsg("m1")], pageToken: "tok")
        cache.flush()
        XCTAssertNotNil(cache.load(chatID: "c"))
        cache.store(chatID: "c", messages: [], pageToken: nil)
        cache.flush()
        XCTAssertNil(cache.load(chatID: "c"), "empty store left the old snapshot recoverable")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        XCTAssertTrue(files.isEmpty, "empty store left the chat file behind: \(files)")
    }
}
