// ReviewAcc4ShutdownTests.swift — A10: shutdown/sign-out must stop
// the launch machinery (timers, observers, sync, sweeps, persistence).
//
// Root cause pins: shutdown() missed poll timers/focus observer/teams
// sync/presence polling/index flush; the sign-out path called
// refreshFeedStatus(), re-arming sweeps (scheduled delivery, call
// refresh) after sign-out; delayed revalidation could start the feed
// post-sign-out. The sign-out and observer tests fail on the unfixed
// code; the timer test is an arming-proofed post-fix invariant
// (shutdown implies a quiet machine).
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewAcc4ShutdownTests: XCTestCase {
    private func demoChatID() -> String {
        DemoData.chats[0].id
    }

    /// Sign-out must not run sweeps: a due scheduled item stays queued
    /// and no bubble is delivered after authChanged(.expired).
    func testSignOutParksBackgroundSweeps() async throws {
        let previousMemoryOnly = RichMediaCache.memoryOnly
        defer { RichMediaCache.memoryOnly = previousMemoryOnly }
        let app = AppState(args: ["--demo"])
        let chat = demoChatID()
        app.jump(chatID: chat, chatName: "Demo")
        XCTAssertEqual(app.openChatID, chat)
        let item = try XCTUnwrap(app.scheduled.enqueue(
            chatID: chat, text: "due after sign-out", fireAt: Date().addingTimeInterval(1)))
        _ = item
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(app.scheduled.items.count, 1, "item must be due")
        let bubbles = app.conv.messages.count

        app.authChanged(.expired)
        try? await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertEqual(
            app.scheduled.items.count, 1,
            "sign-out must not claim (deliver) scheduled sends")
        XCTAssertEqual(
            app.conv.messages.count, bubbles,
            "sign-out must not deliver into the open chat")
        XCTAssertEqual(app.feedState, .stopped)
    }

    /// Shutdown stops the 2s tick: nothing fires after teardown even
    /// when the launch machine was fully armed.
    func testShutdownStopsLaunchTimers() async throws {
        ColdStart.reset()
        ColdStart.arm()
        // Explicit selection so the paint phase marks content.open
        // deterministically (LaunchPaintGuard precedent).
        let preselect = demoChatID()
        let previousMemoryOnly = RichMediaCache.memoryOnly
        defer { RichMediaCache.memoryOnly = previousMemoryOnly }
        let app = AppState(args: ["--demo", "--chat", preselect])
        // Arm the launch machine the way a sign-in does (timers, sync
        // wiring, revalidation all schedule off this path).
        app.authChanged(.signedIn)
        var marked = false
        for _ in 0..<100 where !marked {
            try? await Task.sleep(nanoseconds: 50_000_000)
            marked = ColdStart.hasMarked("content.open")
        }
        XCTAssertTrue(marked, "launch must reach usable paint")
        // Settle: the timer starts in the same Task right after paint.
        try? await Task.sleep(nanoseconds: 500_000_000)

        let chat = demoChatID()
        app.jump(chatID: chat, chatName: "Demo")
        // Arming proof: a first due item IS claimed by the live tick
        // (both before and after the fix — the machine is armed while
        // signed in). Without this the test below would be vacuous.
        let first = try XCTUnwrap(app.scheduled.enqueue(
            chatID: chat, text: "arming proof", fireAt: Date().addingTimeInterval(1)))
        _ = first
        var claimed = false
        for _ in 0..<80 where !claimed {
            try? await Task.sleep(nanoseconds: 50_000_000)
            claimed = app.scheduled.items.isEmpty
        }
        XCTAssertTrue(claimed, "the armed tick must claim a due item")
        // Second item, due, then teardown: a live timer would claim it
        // on its next 2s tick.
        let second = try XCTUnwrap(app.scheduled.enqueue(
            chatID: chat, text: "due after shutdown", fireAt: Date().addingTimeInterval(1)))
        _ = second
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(app.scheduled.items.count, 1, "second item must be due")
        let bubbles = app.conv.messages.count

        app.shutdown()
        try? await Task.sleep(nanoseconds: 3_000_000_000)

        XCTAssertEqual(
            app.scheduled.items.count, 1, "shutdown must stop the sweep tick")
        XCTAssertEqual(
            app.conv.messages.count, bubbles, "shutdown must stop delivery")
        XCTAssertEqual(app.feedState, .stopped)
    }

    /// Shutdown is idempotent and removes launch observers: a banner
    /// tap after teardown is a no-op (no jump, no crash).
    func testShutdownRemovesLaunchObservers() async throws {
        let previousMemoryOnly = RichMediaCache.memoryOnly
        defer { RichMediaCache.memoryOnly = previousMemoryOnly }
        let app = AppState(args: ["--demo"])
        app.shutdown()
        app.shutdown()
        XCTAssertEqual(app.feedState, .stopped)

        NotificationCenter.default.post(
            name: .omNotifOpenChat, object: nil,
            userInfo: ["chatID": "no-such-chat"])
        // Settle: the handler (when still registered) hops through a
        // Task before opening — without this the assert is vacuous.
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(
            app.openChatID,
            "post-shutdown notification must not open a chat")
    }
}
