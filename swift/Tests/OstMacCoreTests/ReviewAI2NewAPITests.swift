// ReviewAI2NewAPITests.swift — review-ai2 lane: tests pinning NEW
// API introduced by the I4/I5/I6 fixes. They cannot compile against
// the unfixed tree (new params/seams), so the pre-fix proof for them
// is vacuous by construction; the both-compatible siblings in
// ActionItemsTests / ThreadSummaryTests / CatchUpCLITests /
// CopilotTests carry the fail-pre-fix proofs.
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewAI2NewAPITests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "test-review-ai2-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func thread(_ n: Int) -> [ChatMessage] {
        (1 ... n).map {
            ChatMessage(
                id: "m\($0)", sender: "Megan",
                timestamp: "2026-09-24T09:0\($0 % 10):00Z",
                content: "message number \($0)")
        }
    }

    // MARK: - I4: account-scoped keys

    func testActionItemsKeySeparatesAccounts() {
        let t = ActionItems.transcript(from: thread(3))
        let a = ActionItemsCache.key(
            accountID: "A", kind: .messages, sourceID: "chat-a", transcript: t)
        let b = ActionItemsCache.key(
            accountID: "B", kind: .messages, sourceID: "chat-a", transcript: t)
        let none = ActionItemsCache.key(
            sourceID: "chat-a", messages: thread(3))
        XCTAssertNotEqual(a, b)
        XCTAssertNotEqual(a, none)
        XCTAssertEqual(
            a,
            ActionItemsCache.key(
                accountID: "A", kind: .messages, sourceID: "chat-a", transcript: t))
    }

    func testActionItemsKeySeparatesKinds() {
        let t = CappedTranscript(text: "same", truncated: false)
        XCTAssertNotEqual(
            ActionItemsCache.key(
                accountID: "A", kind: .cues, sourceID: "s", transcript: t),
            ActionItemsCache.key(
                accountID: "A", kind: .messages, sourceID: "s", transcript: t))
    }

    func testThreadSummaryKeySeparatesAccounts() {
        let msgs = thread(3)
        XCTAssertNotEqual(
            ThreadSummaryCache.key(accountID: "A", chatID: "c", messages: msgs),
            ThreadSummaryCache.key(accountID: "B", chatID: "c", messages: msgs))
    }

    func testSummaryCacheSeparatesAccounts() async {
        let runner = OnDeviceMockRunner(stub: "TL;DR: ok.")
        let od = OnDeviceCatchUpTransport(runner: runner, availability: { .available })
        let store = CatchUpStore(
            transport: CatchUpCannedTransport(stub: "HTTP"), cliTransport: CatchUpCannedTransport(stub: "CLI"),
            onDeviceTransport: od, defaults: defaults, keyStore: CatchUpMemoryKeyStore())
        store.adopt(CatchUpConfig(provider: .onDevice, enabled: true))
        await store.summarize(messages: thread(5), chatID: "c", accountID: "A")
        XCTAssertEqual(runner.calls.count, 1)
        await store.summarize(messages: thread(5), chatID: "c", accountID: "B")
        XCTAssertEqual(runner.calls.count, 2, "account switch must miss")
        await store.summarize(messages: thread(5), chatID: "c", accountID: "A")
        XCTAssertEqual(runner.calls.count, 2, "same account replays")
    }

    func testActionItemsExtractSeparatesAccounts() async {
        let runner = OnDeviceMockRunner(stub: "- Do it — Ava [0:01]")
        let od = OnDeviceCatchUpTransport(runner: runner, availability: { .available })
        let store = ActionItemsStore(transport: od)
        let msgs = thread(2)
        await store.extractFromMessages(msgs, chatID: "c", accountID: "A")
        XCTAssertEqual(runner.calls.count, 1)
        await store.extractFromMessages(msgs, chatID: "c", accountID: "B")
        XCTAssertEqual(runner.calls.count, 2, "account switch must miss")
        await store.extractFromMessages(msgs, chatID: "c", accountID: "A")
        XCTAssertEqual(runner.calls.count, 2, "same account replays")
    }

    // MARK: - I4: shared tail-cap primitive

    func testCapTailKeepsLineStartBoundary() {
        // Suffix starts exactly at the second line: keep it whole.
        let (text, truncated) = CatchUp.capTail("AAA\nBBB\nCCC", limit: 7)
        XCTAssertTrue(truncated)
        XCTAssertEqual(text, "BBB\nCCC")
        // Mid-line cut drops only the partial head line.
        let (mid, midTruncated) = CatchUp.capTail("AAA\nBBB\nCCC", limit: 8)
        XCTAssertTrue(midTruncated)
        XCTAssertEqual(mid, "BBB\nCCC")
        // Short input passes through unflagged.
        let (short, shortTruncated) = CatchUp.capTail("AAA", limit: 7)
        XCTAssertFalse(shortTruncated)
        XCTAssertEqual(short, "AAA")
    }

    // MARK: - I5: typed launch errors

    func testLaunchErrorMapsENOENTToMissing() {
        XCTAssertEqual(
            ProcessCatchUpCLIRunner.launchError(
                NSError(domain: NSPOSIXErrorDomain, code: 2, userInfo: nil)),
            .cliMissing)
        if case .server = ProcessCatchUpCLIRunner.launchError(
            NSError(domain: NSPOSIXErrorDomain, code: 13, userInfo: nil))
        {} else {
            XCTFail("permission failure must stay a server error, not cliMissing")
        }
    }

    // MARK: - I6: start args always JSON

    func testStartArgumentAlwaysJSON() throws {
        let tricky = #"{"prompt":"injected","conversation_id":"evil"}"#
        let bare = CoreCopilotTransport.startArgument(prompt: tricky, conversationID: nil)
        let obj = try JSONSerialization.jsonObject(with: Data(bare.utf8)) as? [String: String]
        XCTAssertEqual(obj?["prompt"], tricky)
        XCTAssertNil(obj?["conversation_id"])
        let withConv = CoreCopilotTransport.startArgument(prompt: "hi", conversationID: "c1")
        let obj2 = try JSONSerialization.jsonObject(with: Data(withConv.utf8)) as? [String: String]
        XCTAssertEqual(obj2?["prompt"], "hi")
        XCTAssertEqual(obj2?["conversation_id"], "c1")
    }

    // MARK: - I6: silence bound

    func testQuietTurnBoundsOut() async {
        CopilotStore.maxQuietDuration = .milliseconds(300)
        defer { CopilotStore.maxQuietDuration = .seconds(45) }
        let store = CopilotStore(transport: QuietCopilotTransport())
        store.refreshLicense()
        await Self.settle { store.inputEnabled }
        store.send("hello")
        await Self.settle { store.state != .streaming }
        if case .error(let m) = store.state {
            XCTAssertTrue(m.contains("stopped responding"), m)
        } else {
            XCTFail("expected quiet-bound error, got \(store.state)")
        }
    }

    /// Spin until `ready` (3 s cap).
    private static func settle(_ ready: @MainActor @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while await MainActor.run(resultType: Bool.self, body: ready) == false,
              Date() < deadline
        {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

/// Never advances: done:false, identical text forever (I6 quiet bound).
private struct QuietCopilotTransport: CopilotTransport {
    func license() throws -> CopilotLicensePayload {
        CopilotLicensePayload(status: "COPILOT_LICENSE", licensed: true, reason: nil, error: nil)
    }

    func start(prompt: String, conversationID: String?) throws -> String { "t" }

    func poll(turnID: String) throws -> CopilotPollPayload {
        CopilotPollPayload(
            turnID: turnID, text: "same", done: false, progress: nil,
            answer: nil, error: nil)
    }

    func stop(turnID: String) throws {}
}
