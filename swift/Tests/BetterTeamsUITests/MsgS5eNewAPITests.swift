// MsgS5eNewAPITests.swift — lane msg-s5e (§5 Medium rows 15-23):
// regressions for the lane's new APIs (tip-only: these names do not
// exist pre-fix). Behavior-level twins live in MsgS5eBehaviorTests,
// which fail pre-fix and pass post-fix.
import AppKit
import XCTest

import OstMacCore
@testable import BetterTeamsUI

/// Test-controlled gate for generation tests.
private actor MsgS5eGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var open = false
    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        open = true
        let w = waiters
        waiters = []
        for c in w { c.resume() }
    }
}

private func s5eGIF(_ id: String) -> KlipyGIF {
    KlipyGIF(id: id, title: id, previewURL: "https://example.com/\(id).gif",
             fullURL: "https://example.com/\(id)-full.gif")
}

@MainActor
final class MsgS5eNewAPITests: XCTestCase {
    private func settle(_ done: () -> Bool) async {
        let t0 = Date()
        while !done() {
            if Date().timeIntervalSince(t0) > TestWait.hangCeiling { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            await Task.yield()
        }
    }

    private func tmsg(_ id: String, parent: String? = nil, own: Bool = false,
                      deleted: Bool = false) -> ChatMessage {
        ChatMessage(id: id, sender: own ? "Me" : "Ava Lindqvist",
                    timestamp: "2026-01-05T12:00:00Z", content: id,
                    isOwn: own, reply_to: parent, deleted: deleted)
    }

    // MARK: - F1 layout-aware shortcuts + overflow

    func testLayoutAwareShortcuts() {
        XCTAssertEqual(ComposerFormat.shortcutAction(charactersIgnoringModifiers: "b",
                                                    modifiers: .command), .bold)
        XCTAssertEqual(ComposerFormat.shortcutAction(charactersIgnoringModifiers: "B",
                                                    modifiers: .command), .bold)
        XCTAssertEqual(ComposerFormat.shortcutAction(charactersIgnoringModifiers: "i",
                                                    modifiers: [.command, .capsLock]), .italic)
        XCTAssertEqual(ComposerFormat.shortcutAction(charactersIgnoringModifiers: "u",
                                                    modifiers: .command), .underline)
        XCTAssertNil(ComposerFormat.shortcutAction(charactersIgnoringModifiers: "x", modifiers: .command))
        XCTAssertNil(ComposerFormat.shortcutAction(charactersIgnoringModifiers: "b",
                                                   modifiers: [.command, .shift]))
        XCTAssertNil(ComposerFormat.shortcutAction(charactersIgnoringModifiers: nil, modifiers: .command))
        XCTAssertNil(ComposerFormat.shortcutAction(charactersIgnoringModifiers: "", modifiers: .command))
    }

    func testApplyToleratesNotFoundRange() {
        // Pre-fix this trapped on `location + length` overflow.
        let (t, s) = ComposerFormat.apply(.bold, to: "hi",
                                          selection: NSRange(location: NSNotFound, length: 5))
        XCTAssertEqual(t, "hi****")
        XCTAssertEqual(s, NSRange(location: 4, length: 0))
    }

    // MARK: - F2 caret-aware mention trigger

    func testQueryReadsCaretNotDraftEnd() {
        XCTAssertEqual(MentionTrigger.query(in: "hi @Me x", caret: 6), "Me")
        XCTAssertEqual(MentionTrigger.query(in: "hi @Me x", caret: 8), "Me x")
        XCTAssertNil(MentionTrigger.query(in: "hi @Me", caret: 3))
        XCTAssertEqual(MentionTrigger.query(in: "thanks @Me and more", caret: 10), "Me")
        XCTAssertNil(MentionTrigger.query(in: "thanks @Me and more", caret: 12),
                      "mid-word carets keep typing")
        XCTAssertEqual(MentionTrigger.query(in: "@", caret: 1), "")
        XCTAssertEqual(MentionTrigger.query(in: "hi @Megan Ha", caret: 12), "Megan Ha")
    }

    func testCompleteReplacesTokenAtCaret() {
        let (t, c) = MentionTrigger.complete("hi @Me there", with: "Megan Harper", caret: 7)
        XCTAssertEqual(t, "hi @Megan Harper there")
        XCTAssertEqual(c, ("hi @Megan Harper " as NSString).length)
    }

    func testCompleteFallsBackAtNoTrigger() {
        let (t, c) = MentionTrigger.complete("hello", with: "Tom Becker", caret: 2)
        XCTAssertEqual(t, "hello @Tom Becker ")
        XCTAssertEqual(c, (t as NSString).length)
    }

    // MARK: - F3 search generations

    func testStaleCompletionSettlesNothing() async {
        let s = GifSearchSession()
        let gate = MsgS5eGate()
        var enteredA = false
        s.search(query: "a") { _ in
            enteredA = true
            await gate.wait()
            return .success([s5eGIF("a")])
        }
        await settle { enteredA }
        s.search(query: "b") { _ in .success([s5eGIF("b")]) }
        await settle { !s.searching && s.landedQuery == "b" }
        XCTAssertEqual(s.results.map(\.id), ["b"])
        await gate.release()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(s.results.map(\.id), ["b"], "obsolete A never lands")
        XCTAssertFalse(s.searching, "a stale completion never sticks the spinner")
    }

    func testABAResolvesToLatest() async {
        let s = GifSearchSession()
        let gate = MsgS5eGate()
        var enteredA1 = false
        s.search(query: "a") { _ in
            enteredA1 = true
            await gate.wait()
            return .success([s5eGIF("a1")])
        }
        await settle { enteredA1 }
        s.search(query: "b") { _ in .success([s5eGIF("b")]) }
        await settle { !s.searching && s.landedQuery == "b" }
        s.search(query: "a") { _ in .success([s5eGIF("a2")]) }
        await settle { !s.searching && s.landedQuery == "a" }
        await gate.release()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(s.results.map(\.id), ["a2"])
    }

    func testNetworkErrorSurfacesDistinctly() async {
        let s = GifSearchSession()
        s.search(query: "x") { _ in .failure(KlipyError.network("boom")) }
        await settle { !s.searching }
        XCTAssertTrue(s.results.isEmpty)
        XCTAssertNotNil(s.error)
    }

    func testEmptySuccessIsNoHits() async {
        let s = GifSearchSession()
        s.search(query: "x") { _ in .success([]) }
        await settle { !s.searching }
        XCTAssertTrue(s.results.isEmpty)
        XCTAssertNil(s.error, "no hits is an empty success, never an error")
        XCTAssertEqual(s.landedQuery, "x")
    }

    func testEmptyQueryClearsWithoutSearching() async {
        let s = GifSearchSession()
        s.search(query: "x") { _ in .success([s5eGIF("x")]) }
        await settle { !s.searching }
        XCTAssertFalse(s.results.isEmpty)
        s.search(query: "   ") { _ in .success([s5eGIF("y")]) }
        XCTAssertFalse(s.searching)
        XCTAssertTrue(s.results.isEmpty)
        XCTAssertEqual(s.landedQuery, "")
    }

    func testSearchResultDistinguishesMissingKey() async {
        let live = ConversationServices(demo: false)
        live.keyStore = KlipyMemoryKeyStore()
        let r = await live.searchGIFsResult("hello")
        guard case .failure(let e) = r else { return XCTFail("expected failure without a key") }
        XCTAssertEqual(e as? KlipyError, .missingKey)
        let demo = ConversationServices(demo: true)
        let d = await demo.searchGIFsResult("hello")
        guard case .success(let gifs) = d else { return XCTFail("demo returns canned GIFs") }
        XCTAssertEqual(gifs.count, 1)
    }

    // MARK: - F4 demo fakes

    func testSeedDemoUnionsInsteadOfWiping() {
        let store = MentionStore(dock: FakeDockBadge())
        store.adopt(["live"])
        store.seedDemo(["demo-tom"])
        XCTAssertTrue(store.contains(chatID: "live"), "accrued flags survive the demo seed")
        XCTAssertTrue(store.contains(chatID: "demo-tom"))
        store.seedDemo(["x"])
        XCTAssertTrue(store.contains(chatID: "demo-tom"))
        XCTAssertTrue(store.contains(chatID: "x"))
    }

    func testDemoDeleteFailureIsDeterministic() {
        let conv = ConversationStore()
        conv.showDemo(chatID: "c", chatName: "C",
                      messages: [tmsg("m1", own: true), tmsg("m2")])
        conv.demoFailDeleteIDs.insert("m1")
        conv.deleteMessage(id: "m1")
        XCTAssertTrue(conv.deleteFailedIDs.contains("m1"))
        XCTAssertEqual(conv.messages.first(where: { $0.id == "m1" })?.deleted, false,
                       "the bubble stays with its text, like a refused live delete")
        XCTAssertTrue((conv.error ?? "").contains("demo refusal"))
        // Retry fails deterministically too (still no wire).
        conv.retryDelete(id: "m1")
        XCTAssertTrue(conv.deleteFailedIDs.contains("m1"))
    }

    // MARK: - F6 unread divider + counting

    private var horizon: String { "1000000000000;1000000001000;1000000000500" }

    private func umsg(_ id: String, own: Bool = false, deleted: Bool = false,
                      stamp: String = "2026-01-05T12:00:00Z") -> ChatMessage {
        ChatMessage(id: id, sender: own ? "Me" : "Ava Lindqvist", timestamp: stamp,
                    content: id, isOwn: own, deleted: deleted)
    }

    func testFirstUnreadIDSkipsOwnAndDeleted() {
        let list = [umsg("999"), umsg("1000000000700", own: true),
                    umsg("1000000000600", deleted: true), umsg("1000000000610")]
        // "999" predates the horizon id; the own and deleted rows never anchor.
        XCTAssertEqual(TimelineSnapshot.firstUnreadID(in: list, horizonRaw: horizon), "1000000000610")
        XCTAssertNil(TimelineSnapshot.firstUnreadID(in: list, horizonRaw: nil))
        XCTAssertNil(TimelineSnapshot.firstUnreadID(in: [umsg("999")], horizonRaw: horizon))
    }

    func testFirstUnreadIDUsesTimeAxisForNonNumericIDs() {
        XCTAssertEqual(TimelineSnapshot.firstUnreadID(in: [umsg("demo-x")], horizonRaw: horizon), "demo-x")
    }

    func testDividerSitsBeforeTheUnreadRow() {
        let list = [umsg("m1"), umsg("m2"), umsg("m3")]
        let items = TimelineSnapshot.items(messages: list, failed: [], scope: .conversation,
                                           dayKey: { _ in "d" }, dayLabel: { $0 }, firstUnreadID: "m2")
        XCTAssertEqual(items.map(\.id), ["day:d", "msg:m1", "new", "msg:m2", "msg:m3"])
    }

    func testPostsDividerAnchorsTheUnreadReplysRoot() {
        let list = [tmsg("r1"), tmsg("b", parent: "r1"), tmsg("r2")]
        let items = TimelineSnapshot.items(messages: list, failed: [], scope: .posts,
                                           dayKey: { _ in "d" }, dayLabel: { $0 }, firstUnreadID: "b")
        XCTAssertEqual(items.map(\.id), ["day:d", "new", "msg:r1", "thread:r1", "msg:r2", "thread:r2"])
    }

    func testThreadDividerSitsBeforeTheUnreadReply() {
        let list = [tmsg("r1"), tmsg("b", parent: "r1")]
        let items = TimelineSnapshot.items(messages: list, failed: [], scope: .thread(rootID: "r1"),
                                           dayKey: { _ in "d" }, dayLabel: { $0 }, firstUnreadID: "b")
        XCTAssertEqual(items.map(\.id), ["day:d", "msg:r1", "new", "msg:b"])
    }

    func testArrivedCountsMessagesNotLastItemChanges() {
        let old: [TimelineItem] = [.daySeparator(key: "d", label: "D"),
                                   .message(id: "m1", revision: 1, showsHeader: true)]
        let next: [TimelineItem] = [.daySeparator(key: "d", label: "D"),
                                    .message(id: "m1", revision: 2, showsHeader: true),
                                    .message(id: "m2", revision: 1, showsHeader: false),
                                    .threadSummary(rootID: "r", replies: 2, lastReply: "t"),
                                    .message(id: "m1", revision: 2, showsHeader: true)]
        // A batch of one new message counts one (the summary row and the
        // duplicate delivery count nothing).
        XCTAssertEqual(TimelineViewController.arrivedMessageIDs(next: next, old: old), ["m2"])
        XCTAssertTrue(TimelineViewController.arrivedMessageIDs(next: old, old: old).isEmpty)
    }

    // MARK: - F8 capability model + labels + speech

    private func capRow(id: String = "m", own: Bool = false, deleted: Bool = false,
                        send: SendState = .none, saved: Bool = false, pinned: Bool = false,
                        deleteFailed: Bool = false) -> MessageRowData {
        MessageRowData(message: ChatMessage(id: id, sender: own ? "Me" : "Ava Lindqvist",
                                            timestamp: "2026-09-22T09:00:00Z", content: "hi",
                                            isOwn: own, reply_to: nil, deleted: deleted),
                       showsHeader: true, send: send, quote: nil, receipt: .none, translation: nil,
                       isPinned: pinned, isSaved: saved, ownName: "Me", chatID: "c",
                       deleteFailed: deleteFailed)
    }

    func testFailedSendOffersOnlyItsRealActions() {
        let caps = MessageCapabilities.of(capRow(send: .failed))
        XCTAssertEqual(caps.mode, .failedSend)
        XCTAssertFalse(caps.reply)
        XCTAssertFalse(caps.react)
        XCTAssertFalse(caps.edit)
    }

    func testDeletedStubOffersOnlyCopyLink() {
        let caps = MessageCapabilities.of(capRow(deleted: true))
        XCTAssertEqual(caps.mode, .deletedStub)
    }

    func testFullSetMatchesTheMenu() {
        let peer = MessageCapabilities.of(capRow())
        XCTAssertEqual(peer.mode, .full)
        XCTAssertTrue(peer.reply)
        XCTAssertTrue(peer.react)
        XCTAssertTrue(peer.forward)
        XCTAssertTrue(peer.shareOutlook)
        XCTAssertTrue(peer.copy)
        XCTAssertTrue(peer.copyLink)
        XCTAssertTrue(peer.save)
        XCTAssertTrue(peer.pin)
        XCTAssertTrue(peer.markUnread)
        XCTAssertFalse(peer.edit, "peers' rows are not editable")
        XCTAssertFalse(peer.delete)
        XCTAssertFalse(peer.retryDelete)
        let own = MessageCapabilities.of(capRow(own: true))
        XCTAssertTrue(own.edit)
        XCTAssertTrue(own.delete)
        let refused = MessageCapabilities.of(capRow(own: true, deleteFailed: true))
        XCTAssertTrue(refused.retryDelete, "a refused delete keeps Retry Delete on top")
        XCTAssertTrue(refused.reply, "a refused delete keeps its normal actions")
    }

    func testRowLabelReportsUnreadNotMentions() {
        XCTAssertEqual(ChatRow.accessibilityLabel(
            name: "Ava", presence: nil, unread: true, mentioned: true, mentionCount: 3,
            pinned: false, muted: false, snoozed: false, notSent: false, preview: "hi"),
            "Ava, 3 unread, hi")
        XCTAssertEqual(ChatRow.accessibilityLabel(
            name: "Ava", presence: nil, unread: true, mentioned: false, mentionCount: 0,
            pinned: false, muted: false, snoozed: false, notSent: false, preview: "hi"),
            "Ava, unread, hi")
    }

    func testRowLabelOmitsBlankPreview() {
        XCTAssertEqual(ChatRow.accessibilityLabel(
            name: "Ava", presence: nil, unread: false, mentioned: true, mentionCount: 0,
            pinned: true, muted: true, snoozed: true, notSent: true, preview: " "),
            "Ava, mentions you, pinned, muted, snoozed, not sent")
    }

    func testSpeechFinishClearsLikeStop() {
        defer {
            SpeechReader.testHook = nil
            SpeechReader.stop()
        }
        SpeechReader.testHook = { _ in }
        SpeechReader.speak("hello")
        XCTAssertTrue(SpeechReader.speaking)
        SpeechReader.speechEnded()
        XCTAssertFalse(SpeechReader.speaking, "natural completion clears Stop Speaking")
        XCTAssertNil(SpeechReader.lastSpoken, "retained text clears on finish")
    }

    // MARK: - F9 whiteboard URLs + color

    func testShareURLValidation() {
        XCTAssertEqual(WhiteboardLoadedBoard.validatedShareURL("https://example.com/s/1")?.absoluteString,
                       "https://example.com/s/1")
        XCTAssertNotNil(WhiteboardLoadedBoard.validatedShareURL("http://intranet/x"))
        XCTAssertNil(WhiteboardLoadedBoard.validatedShareURL("about:blank"))
        XCTAssertNil(WhiteboardLoadedBoard.validatedShareURL("javascript:alert(1)"))
        XCTAssertNil(WhiteboardLoadedBoard.validatedShareURL("not a url"))
        XCTAssertNil(WhiteboardLoadedBoard.validatedShareURL("https://"))
    }

    func testSRGBConversionKeepsColorAndAlpha() {
        let rgb = WhiteboardSketchView.srgbComponents(of: .red)!
        XCTAssertEqual(rgb.r, 1, accuracy: 0.001)
        XCTAssertEqual(rgb.g, 0, accuracy: 0.001)
        XCTAssertEqual(rgb.b, 0, accuracy: 0.001)
        XCTAssertEqual(rgb.a, 1, accuracy: 0.001)
        let gray = WhiteboardSketchView.srgbComponents(of: NSColor(white: 0.25, alpha: 0.5))!
        XCTAssertEqual(gray.r, 0.25, accuracy: 0.01)
        XCTAssertEqual(gray.g, 0.25, accuracy: 0.01)
        XCTAssertEqual(gray.b, 0.25, accuracy: 0.01)
        XCTAssertEqual(gray.a, 0.5, accuracy: 0.01)
    }

    // MARK: - F5 coalescing + incremental rebuild (300-row history)

    private func demoConv(messageCount n: Int) -> (WindowModel, Navigator, ConversationStore) {
        let (_, model, nav) = GuardSupport.demoModel()
        let conv = model.graph.conv
        var msgs: [ChatMessage] = []
        for i in 1...n {
            let own = i % 10 != 0 || i == n
            msgs.append(ChatMessage(id: "s5e-m\(i)", sender: own ? "Me" : "Ava Lindqvist",
                                    timestamp: "2026-09-22T09:00:00Z", content: "message \(i)",
                                    isOwn: own))
        }
        conv.showDemo(chatID: "s5e-chat", chatName: "S5e", messages: msgs)
        return (model, nav, conv)
    }

    private func settleVC(_ vc: TimelineViewController) async {
        let t0 = Date()
        var last = -1
        var stable = 0
        while Date().timeIntervalSince(t0) < TestWait.hangCeiling {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            await Task.yield()
            if vc.applyCount == last {
                stable += 1
                if stable >= 3 { return }
            } else {
                last = vc.applyCount
                stable = 0
            }
        }
    }

    func testHiddenBurstsStayCheapWithoutAWindow() async throws {
        // No window at all: side-store bursts still coalesce to one
        // refresh and rebuild only the changed row.
        let (model, nav, conv) = demoConv(messageCount: 120)
        defer { withExtendedLifetime(nav) {} }
        let vc = TimelineViewController(conv: conv, model: model)
        _ = vc.view
        await settleVC(vc)
        let built = vc.rowBuildCount
        XCTAssertGreaterThan(built, 100, "premise: the initial build ran headless")
        vc.applyCount = 0
        vc.rowBuildCount = 0
        let target = try XCTUnwrap(conv.messages.first { $0.id == "s5e-m42" })
        let pins = model.graph.pinnedMessages
        pins.toggle(chatID: "s5e-chat", message: target)
        pins.toggle(chatID: "s5e-chat", message: target)
        pins.toggle(chatID: "s5e-chat", message: target)
        await settleVC(vc)
        XCTAssertEqual(vc.applyCount, 1, "a hidden burst refreshes once")
        XCTAssertEqual(vc.rowBuildCount, 1, "only the changed row rebuilds")
        XCTAssertTrue(pins.isPinned(chatID: "s5e-chat", messageID: "s5e-m42"))
    }

    func testSideBurstCoalescesAndRebuildsOneRow() async throws {
        let (model, nav, conv) = demoConv(messageCount: 300)
        defer { withExtendedLifetime(nav) {} }
        let vc = TimelineViewController(conv: conv, model: model)
        _ = vc.view
        let window = MsgS5eWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 800),
                                 styleMask: [.titled], backing: .buffered, defer: true)
        window.contentViewController = vc
        vc.viewDidAppear() // runs the deferred full pass
        await settleVC(vc)
        XCTAssertGreaterThan(vc.rowBuildCount, 100, "premise: the full pass built the history")

        vc.applyCount = 0
        vc.rowBuildCount = 0
        let target = try XCTUnwrap(conv.messages.first { $0.id == "s5e-m42" })
        let pins = model.graph.pinnedMessages
        pins.toggle(chatID: "s5e-chat", message: target)
        pins.toggle(chatID: "s5e-chat", message: target)
        pins.toggle(chatID: "s5e-chat", message: target)
        await settleVC(vc)
        XCTAssertEqual(vc.applyCount, 1, "a burst of side pings refreshes once")
        XCTAssertEqual(vc.rowBuildCount, 1, "only the changed row rebuilds on a 300-row history")
        XCTAssertTrue(pins.isPinned(chatID: "s5e-chat", messageID: "s5e-m42"))
    }
}

/// Order-in never reaches the window server; the view still loads.
private final class MsgS5eWindow: NSWindow {
    override var isVisible: Bool { false }
}
