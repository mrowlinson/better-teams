// PinnedServerTests.swift — OstMac §84: Teams' own pins join the strip.
// Fakes only: no core, no network.
import Combine
import Foundation
import XCTest

@testable import OstMacCore

/// Fake transport: canned fetch result, records pin/unpin calls.
final class FakePinServer: PinnedServerTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _pins: [PinnedMessage]
    private var _fail = false
    private var _unpins: [String] = []
    private var _pinsForAll: [String] = []
    private var _unpinsThread: [String] = []
    private var _failPin = false
    private var _failUnpin = false
    private var _fetches = 0

    init(_ pins: [PinnedMessage]) { _pins = pins }

    func set(_ pins: [PinnedMessage], fail: Bool = false) {
        lock.lock(); _pins = pins; _fail = fail; lock.unlock()
    }
    func setPinFail(_ fail: Bool = true) {
        lock.lock(); _failPin = fail; lock.unlock()
    }
    func setUnpinFail(_ fail: Bool = true) {
        lock.lock(); _failUnpin = fail; lock.unlock()
    }
    var unpins: [String] { lock.lock(); defer { lock.unlock() }; return _unpins }
    var pinsForAll: [String] { lock.lock(); defer { lock.unlock() }; return _pinsForAll }
    var unpinsThread: [String] { lock.lock(); defer { lock.unlock() }; return _unpinsThread }
    var fetches: Int { lock.lock(); defer { lock.unlock() }; return _fetches }
    var pinAttempts: Int { lock.lock(); defer { lock.unlock() }; return _pinAttempts }
    /// Optional gate: when set, pin() blocks on it (unpin-during-PUT tests).
    var pinGate: DispatchSemaphore?
    /// Optional gate: blocks only the first `gatedFetches` fetchPins calls.
    var fetchGate: DispatchSemaphore?
    /// Canned per-call fetch answers, consumed before `_pins`.
    var fetchQueue: [[PinnedMessage]] = []
    private var _pinAttempts = 0
    private var _gatedFetches = 0

    var gatedFetches: Int {
        get { lock.lock(); defer { lock.unlock() }; return _gatedFetches }
        set { lock.lock(); defer { lock.unlock() }; _gatedFetches = newValue }
    }

    func fetchPins(chatID: String) throws -> [PinnedMessage] {
        lock.lock()
        _fetches += 1
        var pins = _pins
        if !fetchQueue.isEmpty { pins = fetchQueue.removeFirst() }
        let gate: DispatchSemaphore? = _gatedFetches > 0 ? fetchGate : nil
        if _gatedFetches > 0 { _gatedFetches -= 1 }
        let fail = _fail
        lock.unlock()
        gate?.wait()
        if fail { throw CoreCallError.failed("HTTP 403") }
        return pins
    }

    func unpin(chatID: String, pinID: String) throws {
        lock.lock(); defer { lock.unlock() }
        _unpins.append("\(chatID)|\(pinID)")
        if _failUnpin { throw CoreCallError.failed("HTTP 500") }
    }

    func pin(chatID: String, messageID: String) throws {
        lock.lock()
        _pinAttempts += 1
        let gate = pinGate
        lock.unlock()
        gate?.wait()
        lock.lock(); defer { lock.unlock() }
        if _failPin { throw CoreCallError.failed("HTTP 403") }
        _pinsForAll.append("\(chatID)|\(messageID)")
    }

    func unpinThread(chatID: String, messageID: String) throws {
        lock.lock(); defer { lock.unlock() }
        _unpinsThread.append("\(chatID)|\(messageID)")
        if _failUnpin { throw CoreCallError.failed("HTTP 500") }
    }
}

@MainActor
final class PinnedServerTests: XCTestCase {
    private let chat = "19:a@thread.v2"

    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "test-serverpins-\(UUID().uuidString)") ?? .standard
    }

    private func serverPin(_ id: String, graph: String? = nil, preview: String = "p") -> PinnedMessage {
        PinnedMessages.fromServer([ServerPin(
            messageID: id, sender: "Ava Hart", preview: preview,
            time: "2026-09-28T10:00:00Z", graphPinID: graph)])[0]
    }

    func testCoreEnvelopeDecodesAndMapsDeterministically() throws {
        let json = #"{"ok":true,"chat_id":"c","source":"chatsvc","pins":[{"message_id":"1727000000100","sender":null,"preview":"Ship it","time":null,"pinned_by":"8:orgid:x","pinned_at":null,"graph_pin_id":null},{"message_id":" "}]}"#
        let resp = try decodeOrThrow(ServerPinsResponse.self, from: Data(json.utf8))
        let pins = PinnedMessages.fromServer(resp.pins)
        XCTAssertEqual(pins.count, 1)
        XCTAssertEqual(pins[0].messageID, "1727000000100")
        XCTAssertTrue(pins[0].isServer)
        XCTAssertEqual(pins[0].pinnedAt, 1_727_000_000.1, accuracy: 0.001) // ms-epoch id fallback
        XCTAssertEqual(PinnedMessages.serverSeconds("2026-09-28T10:00:00.500Z").map { Int($0) },
                       Int(ISO8601DateFormatter().date(from: "2026-09-28T10:00:00Z")!.timeIntervalSince1970))
        XCTAssertThrowsError(try decodeOrThrow(
            ServerPinsResponse.self,
            from: Data(#"{"ok":false,"error":"pinned_messages","detail":"HTTP 403"}"#.utf8)))
    }

    func testRefreshMergesKeepsLocalAndOnlyPublishesOnChange() async {
        let fake = FakePinServer([serverPin("1727000000100")])
        let store = PinnedMessageStore(defaults: defaults(), key: "k", server: fake)
        store.pin(chatID: chat, messageID: "local-1", sender: "Me", preview: "mine",
                  timestamp: "", at: Date(timeIntervalSince1970: 1_800_000_000))
        var publishes = 0
        let sub = store.$map.dropFirst().sink { _ in publishes += 1 }
        await store.refreshFromServer(chatID: chat)
        XCTAssertEqual(store.pins(for: chat).map(\.messageID), ["1727000000100", "local-1"])
        XCTAssertEqual(publishes, 1)
        // Same server answer again: no republish (no strip flash).
        await store.refreshFromServer(chatID: chat)
        XCTAssertEqual(publishes, 1)
        // Fetch failure keeps what is shown.
        fake.set([], fail: true)
        await store.refreshFromServer(chatID: chat)
        XCTAssertEqual(store.pins(for: chat).count, 2)
        // Unpinned in Teams: the server pin drops, the local pin stays.
        fake.set([])
        await store.refreshFromServer(chatID: chat)
        XCTAssertEqual(store.pins(for: chat).map(\.messageID), ["local-1"])
        XCTAssertEqual(fake.fetches, 4)
        sub.cancel()
    }

    func testBlankPreviewNeverBlanksAHeldRow() {
        let held = serverPin("1727000000100", preview: "Budget due")
        let blank = serverPin("1727000000100", preview: "")
        let merged = PinnedMessages.mergeServer(current: [held], server: [blank], dismissed: [])
        XCTAssertEqual(merged.map(\.preview), ["Budget due"])
        XCTAssertEqual(merged[0].pinnedAt, held.pinnedAt)
    }

    func testUnpinGraphPinDeletesAndDismissedStaysGoneAcrossRestart() async {
        let d = defaults()
        let fake = FakePinServer([serverPin("1727000000100", graph: "pin-1"), serverPin("1727000000200")])
        let store = PinnedMessageStore(defaults: d, key: "k", server: fake)
        await store.refreshFromServer(chatID: chat)
        XCTAssertEqual(store.pins(for: chat).count, 2)
        // Graph-sourced: DELETE through the transport.
        await store.unpin(chatID: chat, messageID: "1727000000100")?.value
        XCTAssertEqual(fake.unpins, ["\(chat)|pin-1"])
        // Chat-service-sourced (C6): thread-property PUT-minus, not DELETE.
        await store.unpin(chatID: chat, messageID: "1727000000200")?.value
        XCTAssertEqual(fake.unpins.count, 1)
        XCTAssertEqual(fake.unpinsThread, ["\(chat)|1727000000200"])
        // Refetch (server still lists both) never re-adds; survives restart.
        await store.refreshFromServer(chatID: chat)
        XCTAssertTrue(store.pins(for: chat).isEmpty)
        let reborn = PinnedMessageStore(defaults: d, key: "k", server: fake)
        await reborn.refreshFromServer(chatID: chat)
        XCTAssertTrue(reborn.pins(for: chat).isEmpty)
        // Server drops a pin, later re-pins it in Teams: shows again.
        fake.set([serverPin("1727000000200")])
        await reborn.refreshFromServer(chatID: chat)
        XCTAssertTrue(reborn.pins(for: chat).isEmpty) // still pinned server-side → still dismissed
        fake.set([])
        await reborn.refreshFromServer(chatID: chat)
        fake.set([serverPin("1727000000100", graph: "pin-9")])
        await reborn.refreshFromServer(chatID: chat)
        XCTAssertEqual(reborn.pins(for: chat).map(\.graphPinID), ["pin-9"])
    }

    private func bubble(_ id: String) -> ChatMessage {
        ChatMessage(id: id, sender: "Me", timestamp: "", content: "hello")
    }

    // MARK: review-misc4 group 7 (local hide vs confirmed unpin)

    /// A refused server DELETE restores the row and says so: the
    /// failure is never masked by a persistent dismissal, and a
    /// refetch keeps the server-listed pin.
    func testUnpinRefusalRestoresRowAndSaysSo() async {
        let fake = FakePinServer([serverPin("m1", graph: "pin-1")])
        fake.setUnpinFail()
        let store = PinnedMessageStore(defaults: defaults(), key: "k-refuse", server: fake)
        await store.refreshFromServer(chatID: chat)
        XCTAssertEqual(store.pins(for: chat).count, 1)
        await store.unpin(chatID: chat, messageID: "m1")?.value
        XCTAssertEqual(fake.unpins, ["\(chat)|pin-1"])
        XCTAssertEqual(store.pins(for: chat).map(\.messageID), ["m1"], "refused unpin undoes the hide")
        XCTAssertTrue(store.dismissed[chat]?.isEmpty ?? true, "no persistent dismissal without confirmation")
        XCTAssertNotNil(store.loadFailure(for: chat))
        await store.refreshFromServer(chatID: chat)
        XCTAssertEqual(store.pins(for: chat).map(\.messageID), ["m1"], "the server-listed pin survives")
    }

    func testPinForAllPutsAndMarksServerSourced() async {
        let fake = FakePinServer([])
        let store = PinnedMessageStore(defaults: defaults(), key: "k", server: fake)
        await store.pinForAll(chatID: chat, message: bubble("m1"))?.value
        XCTAssertEqual(fake.pinsForAll, ["\(chat)|m1"])
        XCTAssertEqual(store.pins(for: chat).map(\.messageID), ["m1"])
        XCTAssertTrue(store.pins(for: chat)[0].isServer)
        XCTAssertNil(store.loadFailure(for: chat))
    }

    func testPinForAllRefusalKeepsLocalPinAndSaysSo() async {
        let fake = FakePinServer([])
        fake.setPinFail()
        let store = PinnedMessageStore(defaults: defaults(), key: "k", server: fake)
        await store.pinForAll(chatID: chat, message: bubble("m1"))?.value
        XCTAssertEqual(store.pins(for: chat).map(\.messageID), ["m1"])
        XCTAssertFalse(store.pins(for: chat)[0].isServer)
        let why = store.loadFailure(for: chat)
        XCTAssertTrue(why?.contains("on this Mac only") == true, why ?? "")
        // A good PUT clears the write failure.
        fake.setPinFail(false)
        await store.pinForAll(chatID: chat, message: bubble("m2"))?.value
        XCTAssertTrue(store.pins(for: chat).first(where: { $0.messageID == "m2" })?.isServer == true)
    }

    func testPinForAllWithoutTransportPinsLocally() async {
        let store = PinnedMessageStore(defaults: defaults(), key: "k")
        XCTAssertNil(store.pinForAll(chatID: chat, message: bubble("m1")))
        XCTAssertEqual(store.pins(for: chat).map(\.messageID), ["m1"])
        XCTAssertNil(store.loadFailure(for: chat))
    }

    func testLocalOnlyStoreNeverFetchesAndLegacyPinsDecode() async {
        let d = defaults()
        let legacy = #"{"19:a@thread.v2":[{"messageID":"m1","sender":"S","preview":"p","timestamp":"","pinnedAt":1}]}"#
        d.set(Data(legacy.utf8), forKey: "k")
        let store = PinnedMessageStore(defaults: d, key: "k")
        await store.refreshFromServer(chatID: chat)
        XCTAssertEqual(store.pins(for: chat).map(\.messageID), ["m1"])
        XCTAssertFalse(store.pins(for: chat)[0].isServer)
        // Local unpin: no dismissal record, no transport task.
        XCTAssertNil(store.unpin(chatID: chat, messageID: "m1"))
        XCTAssertTrue(store.dismissed.isEmpty)
    }

    /// FIXPACK F2: a failed read is an error state (with the reason class),
    /// keeps shown pins, and the next good read clears it; an empty answer
    /// is not an error.
    func testFailedReadIsAnErrorStateAndEmptyIsNot() async {
        let fake = FakePinServer([])
        let store = PinnedMessageStore(defaults: defaults(), key: "k", server: fake)
        await store.refreshFromServer(chatID: chat)
        XCTAssertNil(store.loadFailure(for: chat), "an empty source is not a failure")
        fake.set([], fail: true)
        await store.refreshFromServer(chatID: chat)
        let why = store.loadFailure(for: chat)
        XCTAssertNotNil(why)
        XCTAssertTrue(why?.contains("not permitted") == true, why ?? "")
        var publishes = 0
        let sub = store.$loadFailures.dropFirst().sink { _ in publishes += 1 }
        await store.refreshFromServer(chatID: chat)
        XCTAssertEqual(publishes, 0, "same failure again does not republish")
        sub.cancel()
        fake.set([serverPin("1727000000100")])
        await store.refreshFromServer(chatID: chat)
        XCTAssertNil(store.loadFailure(for: chat))
        XCTAssertEqual(store.pins(for: chat).count, 1)
        XCTAssertEqual(PinnedMessages.failureReason(CoreCallError.failed("HTTP 401 Unauthorized")), "sign-in expired")
        XCTAssertEqual(PinnedMessages.failureReason(CoreCallError.failed("request timed out")), "timed out")
        XCTAssertEqual(PinnedMessages.failureReason(CoreCallError.failed("boom")), "read failed")
    }

    // MARK: - msg-p5c: pin/unpin serialization

    /// Unpin during an unconfirmed for-all pin: the local hide is
    /// immediate, but the PUT may still land — the unpin serializes
    /// behind it and compensates on the server (was: local-only, the
    /// server pin survived with no local record or dismissal).
    func testUnpinDuringPendingPinCompensatesOnServer() async throws {
        let fake = FakePinServer([])
        fake.pinGate = DispatchSemaphore(value: 0)
        let store = PinnedMessageStore(defaults: defaults(), key: "k", server: fake)
        let putTask = store.pinForAll(chatID: chat, message: bubble("m1"))
        XCTAssertNotNil(putTask)
        var spins = 0
        while fake.pinAttempts == 0, spins < 400 {
            try? await Task.sleep(for: .seconds(0.005))
            spins += 1
        }
        XCTAssertEqual(fake.pinAttempts, 1, "PUT must be in flight before the racing unpin")
        let unpinTask = try XCTUnwrap(
            store.unpin(chatID: chat, messageID: "m1"),
            "unpin during a pending PUT must serialize, not go local-only")
        XCTAssertTrue(store.pins(for: chat).isEmpty, "local hide is immediate")
        fake.pinGate?.signal() // the PUT lands after the hide
        await putTask?.value
        await unpinTask.value
        XCTAssertEqual(fake.pinsForAll, ["\(chat)|m1"], "the PUT ran")
        XCTAssertEqual(fake.unpinsThread, ["\(chat)|m1"], "the racing unpin undid it on the server")
        XCTAssertTrue(store.pins(for: chat).isEmpty)
        XCTAssertTrue(store.dismissed[chat]?.contains("m1") == true)
    }

    /// Overlapping reads: the superseded fetch drops instead of
    /// overwriting the newer merge (was: completion order won).
    func testStaleRefreshDrops() async throws {
        let fake = FakePinServer([])
        fake.fetchQueue = [[serverPin("v1")], [serverPin("v2")]]
        fake.fetchGate = DispatchSemaphore(value: 0)
        fake.gatedFetches = 1
        let store = PinnedMessageStore(defaults: defaults(), key: "k", server: fake)
        let first = Task { await store.refreshFromServer(chatID: self.chat) }
        var spins = 0
        while fake.fetches == 0, spins < 400 {
            try? await Task.sleep(for: .seconds(0.005))
            spins += 1
        }
        XCTAssertEqual(fake.fetches, 1, "first fetch must be in flight")
        await store.refreshFromServer(chatID: chat) // v2 merges
        XCTAssertEqual(store.pins(for: chat).map(\.messageID), ["v2"])
        fake.fetchGate?.signal() // stale v1 lands
        await first.value
        XCTAssertEqual(fake.fetches, 2)
        XCTAssertEqual(
            store.pins(for: chat).map(\.messageID), ["v2"],
            "the superseded read must not overwrite the newer merge")
    }

    /// Re-pinning revokes the old dismissal: the next refresh sees the
    /// server copy again instead of pruning it (was: dismissal kept).
    func testRepinClearsDismissal() async throws {
        let fake = FakePinServer([serverPin("m1")])
        let store = PinnedMessageStore(defaults: defaults(), key: "k", server: fake)
        await store.refreshFromServer(chatID: chat)
        XCTAssertTrue(store.isPinned(chatID: chat, messageID: "m1"))
        await store.unpin(chatID: chat, messageID: "m1")?.value
        XCTAssertFalse(store.isPinned(chatID: chat, messageID: "m1"))
        XCTAssertTrue(store.dismissed[chat]?.contains("m1") == true)
        store.pin(chatID: chat, messageID: "m1", sender: "Me", preview: "p", timestamp: "")
        XCTAssertTrue(store.dismissed[chat]?.contains("m1") != true)
        XCTAssertTrue(store.isPinned(chatID: chat, messageID: "m1"))
    }
}
