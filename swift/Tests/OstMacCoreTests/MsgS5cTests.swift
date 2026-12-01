// MsgS5cTests.swift — msg-s5c lane: tabs identity guards, ingest patch +
// newest-preview compare, complete-merge dedupe/reconcile, delete
// transport + block/leave enforcement. Uses only pre-existing API shapes
// so each test also fails on the pre-fix tree (proof run via patch > checkout).
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS5cTests: XCTestCase {
    // MARK: - Tabs: clear-on-change, failed reads, stale writes

    static let chanA = "19:aaa@thread.tacv2"
    static let chanB = "19:bbb@thread.tacv2"

    nonisolated static func tab(_ id: String, _ name: String) -> ChannelTab {
        ChannelTab(id: id, name: name)
    }

    func waitLoaded(_ store: ChannelTabsStore) async -> Bool {
        await TestWait.until { store.state == .loaded }
    }

    func testOpenSwitchClearsOldRowsAtOnce() async {
        let store = ChannelTabsStore(list: {
            TabsResponse(ok: true, tabs: [$0 == Self.chanA ? Self.tab("a1", "A") : Self.tab("b1", "B")])
        })
        store.open(channelID: Self.chanA)
        let loadedOK = await waitLoaded(store)
        XCTAssertTrue(loadedOK)
        XCTAssertEqual(store.tabs.map(\.id), ["a1"])
        store.open(channelID: Self.chanB)
        // A's rows clear synchronously — never shown under B.
        XCTAssertTrue(store.tabs.isEmpty)
        let loadedOK2 = await waitLoaded(store)
        XCTAssertTrue(loadedOK2)
        XCTAssertEqual(store.tabs.map(\.id), ["b1"])
    }

    func testFailedBReadLeavesNoStaleRows() async {
        let store = ChannelTabsStore(list: {
            if $0 == Self.chanA { return TabsResponse(ok: true, tabs: [Self.tab("a1", "A")]) }
            throw CoreCallError.failed("down")
        })
        store.open(channelID: Self.chanA)
        let loadedOK = await waitLoaded(store)
        XCTAssertTrue(loadedOK)
        XCTAssertEqual(store.tabs.map(\.id), ["a1"])
        store.open(channelID: Self.chanB)
        XCTAssertTrue(store.tabs.isEmpty)
        let errored = await TestWait.until {
            if case .error = store.state { return true }
            return false
        }
        XCTAssertTrue(errored)
        XCTAssertTrue(store.tabs.isEmpty)
    }

    func testStaleAddDropsAfterSwitch() async {
        let gate = DispatchSemaphore(value: 0)
        let entered = LockedBox(false)
        let store = ChannelTabsStore(
            list: { _ in TabsResponse(ok: true, tabs: []) },
            add: { _, name, _, _ in
                entered.value = true
                gate.wait()
                return TabManageResponse(ok: true, tab: Self.tab("new", name))
            },
            rename: { _, id, name in TabManageResponse(ok: true, tab: Self.tab(id, name)) },
            remove: { _, tab in TabRemoveResponse(ok: true, tabId: tab) })
        store.open(channelID: Self.chanA)
        let loadedOK = await waitLoaded(store)
        XCTAssertTrue(loadedOK)
        let task = Task { await store.add(name: "New", url: nil) }
        let enteredOK = await TestWait.until { entered.value }
        XCTAssertTrue(enteredOK)
        store.open(channelID: Self.chanB)
        let loadedOK2 = await waitLoaded(store)
        XCTAssertTrue(loadedOK2)
        gate.signal()
        await task.value
        // The late A completion never lands on B's rows.
        XCTAssertTrue(store.tabs.isEmpty)
        XCTAssertEqual(store.channelID, Self.chanB)
    }

    func testStaleRemoveDropsAfterSwitch() async {
        let gate = DispatchSemaphore(value: 0)
        let entered = LockedBox(false)
        let store = ChannelTabsStore(
            list: { _ in TabsResponse(ok: true, tabs: [Self.tab("t1", "T")]) },
            add: { _, name, _, _ in TabManageResponse(ok: true, tab: Self.tab("n", name)) },
            rename: { _, id, name in TabManageResponse(ok: true, tab: Self.tab(id, name)) },
            remove: { _, _ in
                entered.value = true
                gate.wait()
                return TabRemoveResponse(ok: true, tabId: "t1")
            })
        store.open(channelID: Self.chanA)
        let loadedOK = await waitLoaded(store)
        XCTAssertTrue(loadedOK)
        let task = Task { await store.remove(tabID: "t1") }
        let enteredOK = await TestWait.until { entered.value }
        XCTAssertTrue(enteredOK)
        store.open(channelID: Self.chanB)
        let loadedOK2 = await waitLoaded(store)
        XCTAssertTrue(loadedOK2)
        XCTAssertEqual(store.tabs.map(\.id), ["t1"])
        gate.signal()
        await task.value
        // B's row survives the stale A removal.
        XCTAssertEqual(store.tabs.map(\.id), ["t1"])
    }

    // MARK: - Ingest: patch-only + newest-preview compare

    nonisolated static func row(
        _ id: String, time: String, preview: String, group: Bool = false
    ) -> ChatItem {
        ChatItem(chatId: id, name: id, is_group: group,
                 last_message_time: time, last_message_sender: "S",
                 last_message_preview: preview,
                 muted: true, unread: true,
                 read_horizon: "h", read_bookmark: "b", is_creator: true)
    }

    nonisolated static func live(
        chat: String, text: String = "live", time: String, edit: Bool = false
    ) -> RealtimeMessage {
        RealtimeMessage(chatID: chat, msgId: "m", sender: "S",
                        text: text, time: time, isEdit: edit)
    }

    func loadedModel(_ rows: [ChatItem]) async -> ChatListViewModel {
        let model = ChatListViewModel(
            fetcher: { _ in ChatsResponse(ok: true, chats: rows) },
            pins: UserPinStore(defaults: isolatedDefaults()),
            blocked: BlockedStore(defaults: nil))
        await model.load()
        return model
    }

    nonisolated func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test-msgs5c-\(UUID().uuidString)") ?? .standard
    }

    func testIngestPreservesMuteUnreadHorizonsCreator() async {
        let model = await loadedModel([
            Self.row("8:a", time: "2026-09-22T09:00:00Z", preview: "old"),
            Self.row("8:b", time: "2026-09-22T08:00:00Z", preview: "old"),
        ])
        model.ingest(realtime: Self.live(chat: "8:b", time: "2026-09-22T10:00:00Z"))
        let row = model.chat(id: "8:b")!
        XCTAssertEqual(row.last_message_preview, "live")
        XCTAssertEqual(row.muted, true)
        XCTAssertEqual(row.unread, true)
        XCTAssertEqual(row.read_horizon, "h")
        XCTAssertEqual(row.read_bookmark, "b")
        XCTAssertEqual(row.is_creator, true)
    }

    func testOlderArrivalKeepsNewestPreviewAndPosition() async {
        let model = await loadedModel([
            Self.row("8:a", time: "2026-09-22T09:00:00Z", preview: "old a"),
            Self.row("8:b", time: "2026-09-22T10:00:00Z", preview: "new b"),
        ])
        model.ingest(realtime: Self.live(chat: "8:b", text: "late", time: "2026-09-22T08:00:00Z"))
        XCTAssertEqual(model.chats.map(\.id), ["8:b", "8:a"])
        XCTAssertEqual(model.chat(id: "8:b")?.last_message_preview, "new b")
        XCTAssertEqual(model.chat(id: "8:b")?.last_message_time, "2026-09-22T10:00:00Z")
    }

    func testOlderEditKeepsNewestPreview() async {
        let model = await loadedModel([
            Self.row("8:a", time: "2026-09-22T10:00:00Z", preview: "newest"),
        ])
        model.ingest(realtime: Self.live(
            chat: "8:a", text: "fixed old", time: "2026-09-22T09:00:00Z", edit: true))
        XCTAssertEqual(model.chat(id: "8:a")?.last_message_preview, "newest")
    }

    // MARK: - Merge: dedupe complete + reconcile mid-fetch arrivals

    func testCompleteMergeDedupesIDs() {
        let out = ChatListViewModel.merged(
            existing: [],
            fetched: [
                Self.row("a", time: "2026-09-22T10:00:00Z", preview: "one"),
                Self.row("a", time: "2026-09-22T10:00:00Z", preview: "two"),
            ],
            complete: true)
        XCTAssertEqual(out.map(\.id), ["a"])
        XCTAssertEqual(out.first?.last_message_preview, "one")
    }

    func testMidFetchArrivalWinsOverStalePage() {
        let live = Self.row("a", time: "2026-09-22T10:00:00Z", preview: "live")
        let stale = Self.row("a", time: "2026-09-22T09:00:00Z", preview: "stale")
        for complete in [true, false] {
            let out = ChatListViewModel.merged(
                existing: [live], fetched: [stale], complete: complete)
            XCTAssertEqual(out.map(\.id), ["a"], "complete=\(complete)")
            XCTAssertEqual(out.first?.last_message_preview, "live", "complete=\(complete)")
        }
    }

    // MARK: - Delete transport + block/leave enforcement

    func testDeleteWithoutTransportKeepsRowAndSaysSo() async {
        let model = await loadedModel([
            Self.row("8:a", time: "2026-09-22T09:00:00Z", preview: "old"),
        ])
        XCTAssertNil(model.deleter)
        await model.delete(chatID: "8:a")
        XCTAssertNotNil(model.chat(id: "8:a"))
        XCTAssertNotNil(model.deleteError)
    }

    func testBlockRefusesGroupAndSelfChat() async {
        let model = await loadedModel([
            Self.row("g1", time: "2026-09-22T09:00:00Z", preview: "g", group: true),
            Self.row("dm1", time: "2026-09-22T09:00:00Z", preview: "d"),
            Self.row(ChatListFilter.selfChatID, time: "2026-09-22T09:00:00Z", preview: "s"),
        ])
        let blocked = model.blocked
        model.block(chatID: "g1")
        model.block(chatID: ChatListFilter.selfChatID)
        XCTAssertTrue(blocked.users.isEmpty)
        XCTAssertEqual(model.chats.count, 3)
        model.block(chatID: "dm1")
        XCTAssertEqual(blocked.users.map(\.chatID), ["dm1"])
        XCTAssertNil(model.chat(id: "dm1"))
    }

    func testLeaveRefusesOneToOne() async {
        let calls = LockedBox(0)
        let model = ChatListViewModel(
            fetcher: { _ in ChatsResponse(ok: true, chats: [
                Self.row("dm1", time: "2026-09-22T09:00:00Z", preview: "d"),
                Self.row("g1", time: "2026-09-22T09:00:00Z", preview: "g", group: true),
            ]) },
            leaver: { _ in calls.mutate { $0 += 1 }; return LeaveResponse(ok: true) },
            blocked: BlockedStore(defaults: nil))
        await model.load()
        await model.leave(chatID: "dm1")
        XCTAssertEqual(calls.value, 0)
        XCTAssertNotNil(model.chat(id: "dm1"))
        await model.leave(chatID: "g1")
        XCTAssertEqual(calls.value, 1)
        XCTAssertNil(model.chat(id: "g1"))
    }

    // MARK: - movePinned: rendered-order offsets, unseen pins stay

    func testMovePinnedVisibleOnlyMovesRendered() async {
        let model = await loadedModel([
            Self.row("8:a", time: "2026-09-22T09:00:00Z", preview: "a"),
            Self.row("8:b", time: "2026-09-22T08:00:00Z", preview: "b"),
            Self.row("8:c", time: "2026-09-22T07:00:00Z", preview: "c"),
        ])
        model.pin("8:a")
        model.pin("8:b")
        model.pin("8:c")
        // The filter hides 8:b: the pane's offsets are in [8:a, 8:c],
        // so first-to-last swaps the ends and 8:b keeps its place.
        model.movePinned(visibleIDs: ["8:a", "8:c"], from: IndexSet(integer: 0), to: 2)
        XCTAssertEqual(model.pins.orderedIDs, ["8:c", "8:b", "8:a"])
    }

    func testMovePinnedKeepsUnseenPinBehind() async {
        let model = await loadedModel([
            Self.row("8:a", time: "2026-09-22T09:00:00Z", preview: "a"),
            Self.row("8:b", time: "2026-09-22T08:00:00Z", preview: "b"),
        ])
        model.pin("8:a")
        model.pin("8:gone")
        model.pin("8:b")
        // 8:gone has no loaded row: the rendered [8:a, 8:b] reorder
        // splices around it.
        model.movePinned(visibleIDs: ["8:a", "8:b"], from: IndexSet(integer: 0), to: 2)
        XCTAssertEqual(model.pins.orderedIDs, ["8:b", "8:gone", "8:a"])
    }
}
