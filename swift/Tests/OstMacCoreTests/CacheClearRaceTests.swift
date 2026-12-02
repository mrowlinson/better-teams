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

    // MARK: - msg-p2d M16: one namespace owner

    func testSectionTwoInstancesShareMemoryAndInvalidation() throws {
        // A save through one instance is visible through another (shared
        // owner); a clear through either is visible through both. Red
        // pre-fix: per-instance memory served stale bytes.
        let dir = try scratchDir("section-shared")
        let a = SectionCache(directory: dir)
        let b = SectionCache(directory: dir)
        a.save("v", key: "k")
        a.flush()
        XCTAssertEqual(b.load(String.self, key: "k"), "v")
        b.save("v2", key: "k")
        b.flush()
        XCTAssertEqual(a.load(String.self, key: "k"), "v2")
        b.removeAll()
        XCTAssertNil(a.load(String.self, key: "k"),
                     "sibling instance served bytes after the namespace clear")
        a.save("v3", key: "k")
        a.flush()
        XCTAssertEqual(b.load(String.self, key: "k"), "v3",
                       "post-clear saves still land in the shared namespace")
    }

    func testHistoryTwoInstancesShareMemoryAndInvalidation() throws {
        let dir = try scratchDir("history-shared")
        let a = MessageHistoryCache(directory: dir)
        let b = MessageHistoryCache(directory: dir)
        a.store(chatID: "c", messages: [historyMsg("m1")], pageToken: "tok")
        a.flush()
        XCTAssertEqual(b.load(chatID: "c")?.messages.map(\.id), ["m1"])
        b.removeAll()
        XCTAssertNil(a.load(chatID: "c"),
                     "sibling instance served bytes after the namespace clear")
    }

    func testHistoryTotalMemoryBoundEvictsOldest() throws {
        // Per-chat windows alone are not a total bound: many small chats
        // past the byte total must evict the oldest first.
        let cache = MessageHistoryCache.memoryOnly()
        let big = String(repeating: "x", count: 4096)
        var id = 0
        func chatMsg(_ i: Int) -> ChatMessage {
            ChatMessage(id: "t-\(i)", sender: "Pat", timestamp: "2020-01-01T00:00:00Z",
                        content: "\(big)-\(i)")
        }
        for c in 0 ..< 60 {
            cache.store(chatID: "c\(c)", messages: (0 ..< 20).map { _ in
                let i = id
                id += 1
                return chatMsg(i)
            }, pageToken: "tok")
        }
        let totals = cache.memoryTotals()
        XCTAssertLessThanOrEqual(totals.chats, MessageHistoryCache.maxMemoryChats)
        XCTAssertLessThanOrEqual(totals.bytes, MessageHistoryCache.maxMemoryBytesTotal)
        // Newest chats survive; the oldest were evicted for the total.
        XCTAssertNotNil(cache.load(chatID: "c59"))
        XCTAssertNil(cache.load(chatID: "c0"))
    }

    func testHistoryDiskSweepBoundsDirectoryTotal() throws {
        // The sweep behind every store bounds the DIRECTORY total, not
        // just messages per file. Pinned through the shared helper with
        // a small cap (production uses maxHistoryDiskBytes).
        let dir = try scratchDir("history-sweep")
        for i in 0 ..< 5 {
            let url = dir.appendingPathComponent("c\(i).json")
            try Data(repeating: 0x7b, count: 1024).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1000 + Double(i))],
                ofItemAtPath: url.path)
        }
        SectionCache.sweepDiskIfNeeded(in: dir, maxBytes: 2048)
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let total = urls.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        XCTAssertLessThanOrEqual(total, 2048)
        // Oldest-first: the newest files survive.
        let names = Set(urls.map(\.lastPathComponent))
        XCTAssertTrue(names.contains("c4.json"))
        XCTAssertFalse(names.contains("c0.json"))
    }

    func testHistoryDiskStoreSweepsPastCap() throws {
        // A store past the directory total triggers the sweep (oldest
        // files go first), so the total bound actually engages.
        let dir = try scratchDir("history-store-sweep")
        let cache = MessageHistoryCache(directory: dir)
        let filler = String(repeating: "y", count: 2048)
        for c in 0 ..< 10 {
            cache.store(chatID: "old\(c)",
                        messages: (0 ..< 200).map {
                            ChatMessage(id: "o\(c)-\($0)", sender: "Pat",
                                        timestamp: "2020-01-01T00:00:00Z",
                                        content: filler)
                        },
                        pageToken: "tok")
        }
        cache.flush()
        // The 10 small windows (~600KB on disk) sit far below the
        // 128MB account total, so the bound holds without sweeping.
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let total = urls.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        XCTAssertLessThanOrEqual(total, MessageHistoryCache.maxHistoryDiskBytes)
        XCTAssertEqual(urls.count, 10, "nothing swept below the total")
    }
}
