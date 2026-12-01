// ReviewMisc5CacheBudgetsTests.swift — review-misc5 F4: cache-budget
// caps + eviction (synthetic data only).
import CoreGraphics
import XCTest

@testable import OstMacCore

/// kn- prefix: synthetic, never collides with real ids.
@MainActor
final class ReviewMisc5CacheBudgetsTests: XCTestCase {
    private func file(id: String, size: UInt64 = 1024) -> SharedFile {
        SharedFile(id: id, name: "\(id).pdf", size: size, mime: "application/pdf")
    }

    private func msg(_ id: String, content: String = "x", raw: String? = nil) -> ChatMessage {
        ChatMessage(id: id, sender: "Pat", timestamp: "2020-01-01T00:00:00Z", content: content, raw: raw)
    }

    private func settle(_ cond: @MainActor () -> Bool) async {
        for _ in 0 ..< 200 {
            if cond() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - SharedFiles chatCache LRU

    func testChatCacheCapsOldestClosedFirst() {
        let store = SharedFilesStore()
        for i in 0 ..< (SharedFilesStore.maxChatCacheEntries + 2) {
            store.showDemo(chatID: "kn-chat\(i)", files: [file(id: "kn-f\(i)")])
        }
        XCTAssertEqual(store.chatCacheCount(), SharedFilesStore.maxChatCacheEntries)
        XCTAssertFalse(store.chatCacheContains("kn-chat0"), "oldest closed chat evicted")
        XCTAssertFalse(store.chatCacheContains("kn-chat1"))
        let last = "kn-chat\(SharedFilesStore.maxChatCacheEntries + 1)"
        XCTAssertTrue(store.chatCacheContains(last), "visible chat never evicted")
    }

    func testAttachmentFilesBoundedByCountAndBytes() async {
        let perCall = (0 ..< 10).map { file(id: "kn-a\($0)", size: 100 * 1024) }
        let store = SharedFilesStore(messageFiles: { _, _ in
            SharedFilesResponse(ok: true, chat_id: "kn-c", files: perCall)
        })
        for i in 0 ..< 60 {
            store.resolveAttachments(chatID: "kn-c", messageID: "kn-m\(i)")
        }
        // 50 lookups x 10 files settle to the byte cap (~40 newest rows).
        await settle { store.attachmentUsage().count >= 40 }
        let use = store.attachmentUsage()
        XCTAssertLessThanOrEqual(use.count, SharedFilesStore.maxAttachmentFiles)
        XCTAssertLessThanOrEqual(use.bytes, SharedFilesStore.maxAttachmentBytes)
        XCTAssertGreaterThan(use.count, 0, "trim keeps the newest rows")
        XCTAssertTrue(store.hasLookedUp(chatID: "kn-c", messageID: "kn-m0"))
        XCTAssertFalse(store.hasLookedUp(chatID: "kn-c", messageID: "kn-m59"), "lookup count cap holds")
    }

    // MARK: - FilePopOutStore entries

    func testFilePopOutEvictsClosedFirst() {
        let pops = FilePopOutStore()
        var keys: [String] = []
        for i in 0 ..< (FilePopOutStore.maxEntries + 5) {
            let v = pops.pop(chatID: "kn-c", file: file(id: "kn-f\(i)"))!
            keys.append(v.key)
        }
        // All visible: soft cap, nothing evicted.
        XCTAssertEqual(pops.usage().count, FilePopOutStore.maxEntries + 5)
        for k in keys { pops.close(key: k) }
        let v = pops.pop(chatID: "kn-c", file: file(id: "kn-fresh"))!
        _ = v
        let use = pops.usage()
        XCTAssertLessThanOrEqual(use.count, FilePopOutStore.maxEntries)
        XCTAssertGreaterThan(use.bytes, 0, "byte size recorded per SharedFile")
        XCTAssertNil(pops.entry(for: keys[0]), "oldest closed snapshot evicted")
        XCTAssertNil(pops.entry(for: keys[1]))
        XCTAssertNotNil(pops.entry(for: keys.last!), "newest closed snapshot kept")
    }

    func testFilePopOutVisibleNeverEvicted() {
        let pops = FilePopOutStore()
        let keep = pops.pop(chatID: "kn-c", file: file(id: "kn-keep"))!
        for i in 0 ..< (FilePopOutStore.maxEntries + 3) {
            let v = pops.pop(chatID: "kn-c", file: file(id: "kn-v\(i)"))!
            pops.close(key: v.key)
        }
        XCTAssertNotNil(pops.entry(for: keep.key), "visible preview keeps its snapshot")
        XCTAssertLessThanOrEqual(pops.usage().count, FilePopOutStore.maxEntries + 1)
    }

    // MARK: - AccountWindowRegistry graphs

    func testRegistryEvictsOldestClosedPastCap() {
        let reg = AccountWindowRegistry()
        let n = AccountWindowRegistry.maxCachedGraphs + 2
        for i in 0 ..< n {
            let id = "kn-acct\(i)"
            let record = AccountRecord(id: id, displayName: "N\(i)")
            _ = reg.open(accountID: id) { AccountWindowGraph(account: record) }
        }
        for i in 0 ..< n {
            reg.close(accountID: "kn-acct\(i)")
        }
        XCTAssertLessThanOrEqual(reg.graphCount(), AccountWindowRegistry.maxCachedGraphs)
        XCTAssertNil(reg.graph(for: "kn-acct0"), "oldest closed graph evicted")
        XCTAssertNotNil(
            reg.graph(for: "kn-acct\(n - 1)"), "newest closed graph kept")
    }

    func testRegistryEvictionSparesOpenAndDraftGraphs() {
        let reg = AccountWindowRegistry()
        // Draft-holding closed graph: undo-delete arms deletedDraft.
        let draftRecord = AccountRecord(id: "kn-draft", displayName: "D")
        var draftGraph: AccountWindowGraph!
        _ = reg.open(accountID: "kn-draft") {
            let g = AccountWindowGraph(account: draftRecord)
            draftGraph = g
            return g
        }
        draftGraph.conv.showDemo(
            chatID: "kn-c", chatName: "C", messages: [msg("kn-m1", content: "unsent words")])
        draftGraph.conv.deleteMessage(id: "kn-m1", isOneToOne: true)
        XCTAssertNotNil(draftGraph.conv.deletedDraft, "setup: delete arms the undo draft")
        // One open graph that must also survive.
        let openRecord = AccountRecord(id: "kn-open", displayName: "O")
        _ = reg.open(accountID: "kn-open") { AccountWindowGraph(account: openRecord) }
        // Fill past the cap with other closed graphs.
        for i in 0 ..< AccountWindowRegistry.maxCachedGraphs {
            let id = "kn-fill\(i)"
            _ = reg.open(accountID: id) {
                AccountWindowGraph(account: AccountRecord(id: id, displayName: "F"))
            }
            reg.close(accountID: id)
        }
        reg.close(accountID: "kn-draft")
        XCTAssertNotNil(reg.graph(for: "kn-draft"), "draft graph exempt from eviction")
        XCTAssertNotNil(reg.graph(for: "kn-open"), "open window never evicted")
        XCTAssertLessThanOrEqual(reg.graphCount(), AccountWindowRegistry.maxCachedGraphs + 1)
    }

    func testRegistryDropInvalidatesLogout() {
        let reg = AccountWindowRegistry()
        let record = AccountRecord(id: "kn-gone", displayName: "G")
        _ = reg.open(accountID: "kn-gone") { AccountWindowGraph(account: record) }
        reg.close(accountID: "kn-gone")
        XCTAssertNotNil(reg.graph(for: "kn-gone"))
        reg.drop(accountID: "kn-gone")
        XCTAssertNil(reg.graph(for: "kn-gone"), "logout/account removal clears the graph")
        XCTAssertFalse(reg.isOpen(accountID: "kn-gone"))
        // Re-close after drop is a no-op, never resurrects.
        reg.close(accountID: "kn-gone")
        XCTAssertNil(reg.graph(for: "kn-gone"))
    }

    // MARK: - SectionCache memory + disk

    func testSectionMemoryBoundedBytes() {
        let cache = SectionCache.memoryOnly()
        let big = String(repeating: "x", count: 1024 * 1024)
        for i in 0 ..< 20 {
            cache.save(["kn": "\(i)-" + big], key: "kn.key\(i)")
        }
        cache.flush()
        let use = cache.memoryUsage()
        XCTAssertLessThanOrEqual(use.bytes, SectionCache.maxMemoryBytes)
        XCTAssertLessThan(use.count, 20, "oldest snapshots shed, no cliff")
        XCTAssertGreaterThan(use.count, 0)
    }

    func testSectionDiskOldestFirstSweep() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kn-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // 3 x 12MB > 32MB cap: oldest must go, newest must stay.
        for i in 0 ..< 3 {
            let url = dir.appendingPathComponent("kn-\(i).json")
            try Data(repeating: UInt8(97 + i), count: 12 * 1024 * 1024).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1000 + Double(i))],
                ofItemAtPath: url.path)
        }
        SectionCache.sweepDiskIfNeeded(in: dir)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        XCTAssertFalse(left.contains("kn-0.json"), "oldest file swept first")
        XCTAssertTrue(left.contains("kn-2.json"), "newest file kept")
        let total = left.reduce(0) { acc, name in
            let attrs = try? FileManager.default.attributesOfItem(
                atPath: dir.appendingPathComponent(name).path)
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            return acc + size
        }
        XCTAssertLessThanOrEqual(total, SectionCache.maxDiskBytes)
    }

    // MARK: - WhiteboardInk budgets

    func testStrokeAppendCappedPostInit() {
        var s = WhiteboardStroke(
            points: (0 ..< 10).map { CGPoint(x: CGFloat($0), y: 0) },
            red: 0, green: 0, blue: 0, width: 1)
        s.append(contentsOf: (0 ..< (WhiteboardStroke.maxPoints + 50)).map {
            CGPoint(x: CGFloat($0), y: 1)
        })
        XCTAssertEqual(s.points.count, WhiteboardStroke.maxPoints)
        s.append(CGPoint(x: 9999, y: 9999))
        XCTAssertEqual(s.points.count, WhiteboardStroke.maxPoints)
        XCTAssertEqual(s.points.last, CGPoint(x: 9999, y: 9999), "newest point wins")
    }

    func testBoardsCappedOldestFirst() {
        let ink = WhiteboardInkStore()
        let stroke = WhiteboardStroke(points: [CGPoint(x: 0, y: 0)], red: 0, green: 0, blue: 0, width: 1)
        for i in 0 ..< (WhiteboardInkStore.maxBoards + 4) {
            ink.add(stroke, to: "kn-board\(i)")
        }
        XCTAssertLessThanOrEqual(ink.boards.count, WhiteboardInkStore.maxBoards)
        XCTAssertNil(ink.strokes(for: "kn-board0").first, "oldest board evicted")
        XCTAssertEqual(ink.strokes(for: "kn-board\(WhiteboardInkStore.maxBoards + 3)").count, 1)
    }

    func testPointTotalBounded() {
        let ink = WhiteboardInkStore()
        let heavy = WhiteboardStroke(
            points: (0 ..< WhiteboardStroke.maxPoints).map { CGPoint(x: CGFloat($0), y: 0) },
            red: 0, green: 0, blue: 0, width: 1)
        for i in 0 ..< 60 {
            ink.add(heavy, to: "kn-heavy\(i % 12)")
        }
        XCTAssertLessThanOrEqual(ink.totalPoints, WhiteboardInkStore.maxTotalPoints)
        XCTAssertGreaterThan(ink.totalPoints, 0)
    }

    // MARK: - MessageHistoryCache windows

    func testHistoryMemoryWindowedPerChat() {
        let cache = MessageHistoryCache.memoryOnly()
        let rows = (0 ..< (MessageHistoryCache.maxMemoryMessages + 500)).map { msg("kn-m\($0)") }
        cache.store(chatID: "kn-c", messages: rows, pageToken: "tok")
        let got = cache.load(chatID: "kn-c")
        XCTAssertEqual(got?.messages.count, MessageHistoryCache.maxMemoryMessages)
        XCTAssertEqual(got?.messages.first?.id, "kn-m500", "newest window kept")
        XCTAssertEqual(got?.messages.last?.id, "kn-m\(rows.count - 1)")
    }

    func testHistoryMemoryChatCap() {
        let cache = MessageHistoryCache.memoryOnly()
        for i in 0 ..< (MessageHistoryCache.maxMemoryChats + 10) {
            cache.store(chatID: "kn-c\(i)", messages: [msg("kn-m")], pageToken: nil)
        }
        XCTAssertLessThanOrEqual(cache.memoryChatCount(), MessageHistoryCache.maxMemoryChats)
        XCTAssertNotNil(cache.load(chatID: "kn-c\(MessageHistoryCache.maxMemoryChats + 9)"))
    }

    func testHistoryRawTruncatedForRender() {
        let cache = MessageHistoryCache.memoryOnly()
        let huge = String(repeating: "<p>z</p>", count: 6000)
        cache.store(chatID: "kn-c", messages: [msg("kn-m", raw: huge)], pageToken: nil)
        let raw = cache.load(chatID: "kn-c")?.messages.first?.raw ?? ""
        XCTAssertLessThanOrEqual(raw.utf8.count, MessageHistoryCache.maxRawBytes)
        XCTAssertTrue(raw.hasPrefix("<p>z</p>"), "render prefix preserved")
    }

    // MARK: - InlineDocs refsCache

    func testRefsCacheNoCliffAndByteCapped() {
        InlineDocs.resetRefsCache()
        // Fill past the count cap: LRU trim, never removeAll.
        for i in 0 ..< (InlineDocs.maxRefsCacheEntries + 50) {
            let m = msg("kn-r\(i)", raw: "<attachment id=\"kn-a\(i)\"></attachment>")
            XCTAssertEqual(InlineDocs.refs(for: m), ["kn-a\(i)"])
        }
        var stats = InlineDocs.refsCacheStats()
        XCTAssertEqual(stats.count, InlineDocs.maxRefsCacheEntries)
        // First entry is gone (re-scan proves eviction, not a silent hit).
        let before = InlineDocs.refsComputes
        XCTAssertEqual(InlineDocs.refs(for: msg("kn-r0", raw: "<attachment id=\"kn-a0\"></attachment>")), ["kn-a0"])
        XCTAssertEqual(InlineDocs.refsComputes, before + 1, "oldest refs entry shed first")
        // Large-HTML byte budget: two ~400KB ids exceed 1MB with a third.
        InlineDocs.resetRefsCache()
        for i in 0 ..< 3 {
            let bigID = "kn-big\(i)-" + String(repeating: "z", count: 400 * 1024)
            let m = msg("kn-b\(i)", raw: "<attachment id=\"\(bigID)\"></attachment>")
            XCTAssertEqual(InlineDocs.refs(for: m), [bigID])
        }
        stats = InlineDocs.refsCacheStats()
        XCTAssertLessThanOrEqual(stats.bytes, InlineDocs.maxRefsCacheBytes)
        XCTAssertLessThan(stats.count, 3, "oldest large entry shed under byte pressure")
    }

    func testRefsEditInvalidatesSameID() {
        InlineDocs.resetRefsCache()
        let v1 = msg("kn-e", raw: "<attachment id=\"kn-a1\"></attachment>")
        XCTAssertEqual(InlineDocs.refs(for: v1), ["kn-a1"])
        let v2 = msg("kn-e", raw: "<attachment id=\"kn-a2\"></attachment>")
        XCTAssertEqual(InlineDocs.refs(for: v2), ["kn-a2"], "edit under same id re-mines")
    }

    func testDocsPrebuiltIndexParity() {
        InlineDocs.resetRefsCache()
        let f = SharedFile(
            id: "kn-f", name: "deck.pdf", size: 10, mime: "application/pdf",
            attachment_id: "kn-a1")
        let m = msg("kn-m", raw: "<p>x</p><attachment id=\"kn-a1\"></attachment>")
        XCTAssertEqual(
            InlineDocs.docs(for: m, files: [f]),
            InlineDocs.docs(for: m, filesByAttachmentID: InlineDocs.index(files: [f])))
        XCTAssertEqual(InlineDocs.docs(for: m, files: [f]).count, 1)
    }

    // MARK: - Draft preservation

    func testDraftsSurviveClose() {
        let pops = PopOutStore()
        XCTAssertTrue(pops.pop(chatID: "kn-c"))
        pops.saveDraft("unsent words", for: "kn-c")
        pops.close(chatID: "kn-c")
        XCTAssertEqual(pops.draft(for: "kn-c"), "unsent words", "close never drops drafts")
        pops.purgeDraft(for: "kn-c")
        XCTAssertEqual(pops.draft(for: "kn-c"), "")
    }
}
