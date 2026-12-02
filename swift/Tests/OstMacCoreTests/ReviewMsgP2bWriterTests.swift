// ReviewMsgP2bWriterTests.swift — lane msg-p2b row 6/7 writer-shape tests.
//
// These tests construct ReadSync with the owner-bound 4-arg Writer, so
// they compile only against the fixed sources (the pre-fix 3-arg Writer
// cannot express the bound account). Pre-fix behavior is cited from the
// old source (livePut reread CoreLocal.activeProfileID(); no
// execution-time privacy check; stale rollbacks); every test below
// passes post-fix.
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewMsgP2bWriterTests: XCTestCase {
    private func waitFor(
        _ cond: @escaping () -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        if await TestWait.until(cond) { return }
        XCTFail("timed out waiting for condition", file: file, line: line)
    }

    private func privacyDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test-msg-p2b-w-\(UUID().uuidString)") ?? .standard
    }

    private func msg(_ id: String, cid: String? = nil) -> ChatMessage {
        ChatMessage(
            id: id, sender: "Emma Clark", timestamp: "",
            content: "hi", clientMessageID: cid)
    }

    private var open: ReadViewGate {
        ReadViewGate(isOpen: true, windowActive: true, atLatest: true, loaded: true)
    }

    func testAutomaticSendGatedAtExecution() async throws {
        let chat = "19:a_b@unq.gbl.spaces"
        let calls = LockedBox(0)
        let s = ReadSync(
            writer: { _, _, _, _ in calls.mutate { $0 += 1 } },
            now: { 1_760_000_000_999 }, profile: { "a" })
        let privacy = PrivacyStore(defaults: privacyDefaults())
        s.privacy = privacy
        // Enqueued while receipts are ON...
        let t = s.viewed(
            chatID: chat, messages: [msg("1760000000100")], gate: open)
        XCTAssertNotNil(t)
        // ...flipped OFF before the write executes.
        privacy.sendReadReceipts = false
        await t?.value
        XCTAssertEqual(calls.value, 0, "gated automatic send must not reach the transport")
        XCTAssertNil(s.lastError)
    }

    func testExplicitSendBypassesGate() async throws {
        let chat = "19:a_b@unq.gbl.spaces"
        let calls = LockedBox(0)
        let s = ReadSync(
            writer: { _, _, _, _ in calls.mutate { $0 += 1 } },
            now: { 1_760_000_000_999 }, profile: { "a" })
        let privacy = PrivacyStore(defaults: privacyDefaults())
        privacy.sendReadReceipts = false
        s.privacy = privacy
        try await s.markRead(chatID: chat, lastMessageMs: 100)
        // Horizon + bookmark-clear PUTs both fire: the gate never
        // touches explicit sends.
        XCTAssertEqual(calls.value, 2, "explicit menu action is the owner's intent")
    }

    func testWriterReceivesBoundAccount() async throws {
        let chat = "19:a_b@unq.gbl.spaces"
        let seen = LockedBox([String]())
        let s = ReadSync(
            writer: { _, _, _, account in seen.mutate { $0.append(account) } },
            now: { 1_760_000_000_999 }, profile: { "owner-a" })
        try await s.markRead(chatID: chat, lastMessageMs: 100)
        // Both PUTs (horizon + bookmark clear) carry the bound account.
        XCTAssertEqual(seen.value, ["owner-a", "owner-a"])
    }

    func testReceiptSendBoundToOwner() async throws {
        let current = LockedBox("a")
        let box = LockedBox([String]())
        let r = ReceiptStore(
            sender: { _, mid in box.mutate { $0.append(mid) } },
            fetcher: { _ in [] },
            profile: { current.value })
        r.sendReadPosition(chatID: "t", latestID: "10")
        current.value = "b"
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(
            box.value.isEmpty, "a send queued for a must not fire as b")
        current.value = "a"
        r.sendReadPosition(chatID: "t", latestID: "10")
        await waitFor { box.value.count == 1 }
        XCTAssertEqual(r.sent["t"], "10")
    }

    func testStaleMarkUnreadRestoresNothing() async throws {
        let chat = "19:a_b@unq.gbl.spaces"
        let entered = LockedBox(false)
        let gate = DispatchSemaphore(value: 0)
        let s = ReadSync(
            writer: { _, _, _, _ in entered.value = true; gate.wait() },
            now: { 1_760_000_000_999 }, profile: { "a" })
        let t = Task {
            try? await s.markUnread(
                chatID: chat, lastMessageMs: 100, holdWhileOpen: true)
        }
        await waitFor { entered.value }
        s.reset()
        gate.signal()
        await t.value
        XCTAssertNil(
            s.holds[chat], "a reset session owns the hold map now")
    }

    func testCheckedTimeArithmetic() async throws {
        // Underflow saturates instead of trapping.
        XCTAssertTrue(ReadSync.bookmarkValue(
            arrivalMs: Int64.min, nowMs: 1, clientMessageID: nil
        ).hasPrefix("0;"))
        XCTAssertTrue(ReadSync.bookmarkValue(
            arrivalMs: 100, nowMs: 1, clientMessageID: nil
        ).hasPrefix("99;"))
        // Overflow saturates: clearing history through .max sends .max.
        let box = LockedBox([String]())
        let s = ReadSync(
            writer: { _, _, body, _ in
                box.mutate {
                    $0.append(String(data: body, encoding: .utf8) ?? "")
                }
            },
            now: { 1_760_000_000_999 }, profile: { "a" })
        try await s.deleteChat(chatID: "c", lastMessageMs: Int64.max)
        XCTAssertEqual(box.value.count, 1)
        XCTAssertTrue(box.value[0].contains("\(Int64.max)"), box.value[0])
    }
}
