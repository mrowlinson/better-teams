// CopilotTests.swift — COPILOT-BUILD: envelope decode, markdown,
// demo seeds, store state machine (stub transport, no core).
import XCTest

@testable import OstMacCore

@MainActor
final class CopilotTests: XCTestCase {
    // MARK: - envelopes

    func testLicensePayloadDecodes() throws {
        let p: CopilotLicensePayload = try CoreCopilotTransport.decode(Data(
            #"{"ok":true,"status":"UNLICENSED","is_eap":false,"is_debug":false,"licensed":false,"reason":"no seat"}"#.utf8))
        XCTAssertEqual(p.status, "UNLICENSED")
        XCTAssertFalse(p.licensed)
        XCTAssertEqual(p.reason, "no seat")
    }

    func testAuthFailureKeepsKind() throws {
        do {
            let _: CopilotLicensePayload = try CoreCopilotTransport.decode(Data(
                #"{"ok":false,"code":"auth","error":"sign in to use Copilot"}"#.utf8))
            XCTFail("must throw")
        } catch let f as CopilotFailure {
            XCTAssertEqual(f.kind, .auth)
            XCTAssertEqual(f.message, "sign in to use Copilot")
        }
    }

    func testSharedErrorShapeSurfacesCodeDetail() throws {
        do {
            let _: CopilotPollPayload = try CoreCopilotTransport.decode(Data(
                #"{"ok":false,"error":"arg","detail":"unknown turn"}"#.utf8))
            XCTFail("must throw")
        } catch let f as CopilotFailure {
            XCTAssertEqual(f.kind, .server)
            XCTAssertTrue(f.message.contains("unknown turn"))
        }
    }

    func testPollPayloadDecodesAnswer() throws {
        let p: CopilotPollPayload = try CoreCopilotTransport.decode(Data(
            #"{"ok":true,"turn_id":"t","text":"Hi","done":true,"answer":{"text":"Hi","attributions":[{"title":"Doc","url":"https://example.invalid/d"}],"suggestions":["More?"],"conversation_id":"c1"}}"#.utf8))
        XCTAssertTrue(p.done)
        XCTAssertEqual(p.answer?.attributions?.first?.title, "Doc")
        XCTAssertEqual(p.answer?.suggestions, ["More?"])
        XCTAssertEqual(p.answer?.conversationID, "c1")
    }

    // MARK: - markdown

    func testMarkdownBoldAndFallback() {
        let a = CopilotMarkdown.attributed("**Hi** there")
        XCTAssertEqual(String(a.characters), "Hi there")
        // Unparseable input falls back to verbatim, never empty.
        let b = CopilotMarkdown.attributed("[broken](ht tp://x)")
        XCTAssertFalse(String(b.characters).isEmpty)
    }

    // MARK: - demo seeds

    func testDemoSeedsCoverFourStates() {
        let empty = CopilotDemo.seed(.empty)
        XCTAssertTrue(empty.messages.isEmpty)
        XCTAssertEqual(empty.chat, .idle)
        let streaming = CopilotDemo.seed(.streaming)
        XCTAssertEqual(streaming.messages.count, 2)
        XCTAssertTrue(streaming.messages[1].isStreaming)
        XCTAssertEqual(streaming.chat, .streaming)
        XCTAssertEqual(streaming.progress, CopilotDemo.progress)
        let finished = CopilotDemo.seed(.finished)
        XCTAssertEqual(finished.messages[1].attributions.count, 2)
        XCTAssertEqual(finished.messages[1].suggestions.count, 2)
        XCTAssertEqual(finished.chat, .ready)
        let gated = CopilotDemo.seed(.unlicensed)
        XCTAssertEqual(gated.chat, .disabled(CopilotDemo.unlicensedReason))
        let gatedStore = CopilotStore(transport: StubCopilotTransport(
            licensePayload: CopilotLicensePayload(status: "UNLICENSED", licensed: false,
                                           reason: CopilotDemo.unlicensedReason, error: nil)))
        gatedStore.adoptDemo(messages: gated.messages, state: gated.chat,
                             license: gated.license, progress: gated.progress)
        XCTAssertFalse(gatedStore.inputEnabled)
    }

    func testWorkGroundedIsPaidSeatOnly() {
        XCTAssertTrue(CopilotLicenseState.licensed(status: "COPILOT_LICENSE", note: nil).workGrounded)
        XCTAssertFalse(CopilotLicenseState.licensed(status: "PAYG", note: nil).workGrounded)
        XCTAssertFalse(CopilotLicenseState.licensed(status: "PROMO_WITH_CREDITS", note: nil).workGrounded)
        XCTAssertFalse(CopilotLicenseState.unlicensed(reason: "x").workGrounded)
        XCTAssertFalse(CopilotLicenseState.unknown.workGrounded)
    }

    func testDemoPinHoldsSeedAgainstRefresh() async {
        let store = CopilotStore(transport: StubCopilotTransport(
            licensePayload: CopilotLicensePayload(status: "COPILOT_LICENSE", licensed: true,
                                                 reason: nil, error: nil)))
        let gated = CopilotDemo.seed(.unlicensed)
        store.adoptDemo(messages: gated.messages, state: gated.chat,
                        license: gated.license, progress: gated.progress)
        store.refreshLicense()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.state, .disabled(CopilotDemo.unlicensedReason))
        XCTAssertEqual(store.license, .unlicensed(reason: CopilotDemo.unlicensedReason))
        // A user gesture unpins: the next refresh lands.
        store.newChat()
        store.refreshLicense()
        await Self.settle { store.inputEnabled }
        XCTAssertEqual(store.state, .idle)
        XCTAssertEqual(store.license, .licensed(status: "COPILOT_LICENSE", note: nil))
    }

    // MARK: - store

    func testUnlicensedDisablesInputWithReason() async {
        let store = CopilotStore(transport: StubCopilotTransport(
            licensePayload: CopilotLicensePayload(status: "UNLICENSED", licensed: false,
                                           reason: "no seat", error: nil)))
        store.refreshLicense()
        await Self.settle { store.license != .unknown && store.license != .checking }
        XCTAssertEqual(store.license, .unlicensed(reason: "no seat"))
        XCTAssertEqual(store.state, .disabled("no seat"))
        XCTAssertFalse(store.inputEnabled)
        store.send("hello")
        XCTAssertTrue(store.messages.isEmpty, "disabled input sends nothing")
    }

    func testLicensedSendStreamsToReady() async {
        let store = CopilotStore(transport: StubCopilotTransport(
            licensePayload: CopilotLicensePayload(status: "COPILOT_LICENSE", licensed: true,
                                           reason: nil, error: nil),
            polls: [
                CopilotPollPayload(turnID: "t", text: "Hel", done: false, progress: nil,
                                   answer: nil, error: nil),
                CopilotPollPayload(turnID: "t", text: "Hello", done: true, progress: nil,
                                   answer: CopilotAnswerPayload(
                                       text: "Hello",
                                       attributions: [CopilotAttributionPayload(title: "Doc", url: "https://example.invalid/d")],
                                       suggestions: ["More?"], conversationID: "c1", chatName: nil),
                                   error: nil),
            ]))
        store.refreshLicense()
        await Self.settle { store.inputEnabled }
        store.send("hello")
        XCTAssertEqual(store.state, .streaming)
        await Self.settle { store.state == .ready }
        XCTAssertEqual(store.messages.count, 2)
        XCTAssertEqual(store.messages[0].text, "hello")
        XCTAssertEqual(store.messages[1].text, "Hello")
        XCTAssertFalse(store.messages[1].isStreaming)
        XCTAssertEqual(store.messages[1].suggestions, ["More?"])
        XCTAssertEqual(store.messages[1].attributions.count, 1)
    }

    func testFailedTurnKeepsUserPromptAndErrors() async {
        let store = CopilotStore(transport: StubCopilotTransport(
            licensePayload: CopilotLicensePayload(status: "COPILOT_LICENSE", licensed: true,
                                           reason: nil, error: nil),
            polls: [CopilotPollPayload(turnID: "t", text: "", done: true, progress: nil,
                                       answer: nil, error: "OutOfCredits")]))
        store.refreshLicense()
        await Self.settle { store.inputEnabled }
        store.send("hello")
        await Self.settle { store.state != .streaming }
        if case .error(let m) = store.state {
            XCTAssertTrue(m.contains("OutOfCredits"))
        } else {
            XCTFail("expected error, got \(store.state)")
        }
        XCTAssertEqual(store.messages.count, 1, "empty bubble dropped, prompt kept")
        XCTAssertTrue(store.inputEnabled, "error keeps the input live")
    }

    // MARK: - review-ai2 (I6): per-turn ownership, bounds, licence

    /// Stop during a slow poll: the late result must not publish, and
    /// the core turn must be stopped. The stop lands while the first
    /// poll is still in flight (not before it starts, which would end
    /// the turn with nothing to publish either way).
    func testStopDropsLatePoll() async {
        let t = SlowFirstCopilotTransport()
        let store = CopilotStore(transport: t)
        store.refreshLicense()
        await Self.settle { store.inputEnabled }
        store.send("hello")
        XCTAssertEqual(store.state, .streaming)
        await Self.settle { t.pollsStarted >= 1 }
        store.stop()
        XCTAssertEqual(store.state, .ready)
        await Self.settle { t.stopCount >= 1 }
        XCTAssertEqual(store.messages.count, 2)
        XCTAssertEqual(store.messages[1].text, "", "late poll must not publish after stop")
    }

    /// A transport that always throws must end the turn, not poll forever.
    func testPollErrorsEndTheTurn() async {
        let store = CopilotStore(transport: AlwaysDownCopilotTransport())
        store.refreshLicense()
        await Self.settle { store.inputEnabled }
        store.send("hello")
        await Self.settle { store.state != .streaming }
        if case .error(let m) = store.state {
            XCTAssertTrue(m.contains("responding"), m)
        } else {
            XCTFail("expected bounded error, got \(store.state)")
        }
    }

    /// Polls for a foreign turn carry no signal and must bound out too.
    func testForeignTurnPollsEndTheTurn() async {
        let store = CopilotStore(transport: ForeignTurnCopilotTransport())
        store.refreshLicense()
        await Self.settle { store.inputEnabled }
        store.send("hello")
        await Self.settle { store.state != .streaming }
        if case .error(let m) = store.state {
            XCTAssertTrue(m.contains("responding"), m)
        } else {
            XCTFail("expected bounded error, got \(store.state)")
        }
    }

    /// Licence revoked mid-turn: the finished turn keeps the result but
    /// must not re-enable the input.
    func testCompletedTurnKeepsUnlicensedDisabled() async {
        let t = FlipCopilotTransport()
        let store = CopilotStore(transport: t)
        store.refreshLicense()
        await Self.settle { store.inputEnabled }
        store.send("hello")
        await Self.settle { t.pollsStarted >= 1 }
        t.licensed = false
        store.refreshLicense()
        await Self.settle { store.state == .disabled("no seat") }
        await Self.settle { t.pollsStarted >= 2 }
        await Self.settle { store.messages.last?.text == "Final" }
        XCTAssertEqual(store.state, .disabled("no seat"))
        XCTAssertFalse(store.inputEnabled)
    }

    func testNewChatClears() async {
        let store = CopilotStore(transport: StubCopilotTransport(
            licensePayload: CopilotLicensePayload(status: "COPILOT_LICENSE", licensed: true,
                                           reason: nil, error: nil)))
        store.refreshLicense()
        await Self.settle { store.inputEnabled }
        store.send("hello")
        await Self.settle { store.state == .ready }
        XCTAssertFalse(store.messages.isEmpty)
        store.newChat()
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertEqual(store.state, .idle)
    }

    /// Spin until `ready` (3 s cap): the store polls on a timer.
    private static func settle(_ ready: @MainActor @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while await MainActor.run(resultType: Bool.self, body: ready) == false,
              Date() < deadline
        {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

// MARK: - stubs

struct StubCopilotTransport: CopilotTransport {
    var licensePayload: CopilotLicensePayload
    var polls: [CopilotPollPayload] = []
    private let served = Locked(0)

    func license() throws -> CopilotLicensePayload { licensePayload }

    func start(prompt: String, conversationID: String?) throws -> String { "t" }

    func poll(turnID: String) throws -> CopilotPollPayload {
        let i = served.next()
        if i < polls.count { return polls[i] }
        return CopilotPollPayload(turnID: turnID, text: "", done: true, progress: nil,
                                  answer: CopilotAnswerPayload(text: "", attributions: nil,
                                                               suggestions: nil, conversationID: nil,
                                                               chatName: nil),
                                  error: nil)
    }

    func stop(turnID: String) throws {}
}

/// Tiny locked counter (polls arrive off-main).
final class Locked: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(_ value: Int) { self.value = value }

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let out = value
        value += 1
        return out
    }
}

/// Locked bool + counter for the review-ai2 turn-ownership stubs.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var polls = 0
    private var stops = 0
    var flag = false

    func pollStarted() -> Int {
        lock.lock()
        defer { lock.unlock() }
        polls += 1
        return polls
    }

    var pollCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return polls
    }

    func stopped() {
        lock.lock()
        defer { lock.unlock() }
        stops += 1
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stops
    }

    func setFlag(_ v: Bool) {
        lock.lock()
        defer { lock.unlock() }
        flag = v
    }

    var flagged: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

private func licensedPayload() -> CopilotLicensePayload {
    CopilotLicensePayload(status: "COPILOT_LICENSE", licensed: true, reason: nil, error: nil)
}

/// First poll slow then done: proves stop() drops the late publish (I6).
final class SlowFirstCopilotTransport: CopilotTransport {
    let gate = Gate()

    var pollsStarted: Int { gate.pollCount }
    var stopCount: Int { gate.stopCount }

    func license() throws -> CopilotLicensePayload { licensedPayload() }

    func start(prompt: String, conversationID: String?) throws -> String { "t" }

    func poll(turnID: String) throws -> CopilotPollPayload {
        let n = gate.pollStarted()
        if n == 1 {
            Thread.sleep(forTimeInterval: 0.3)
            return CopilotPollPayload(
                turnID: turnID, text: "late", done: false, progress: nil,
                answer: nil, error: nil)
        }
        return CopilotPollPayload(
            turnID: turnID, text: "late", done: true, progress: nil,
            answer: CopilotAnswerPayload(
                text: "late", attributions: nil, suggestions: nil,
                conversationID: nil, chatName: nil),
            error: nil)
    }

    func stop(turnID: String) throws { gate.stopped() }
}

/// Poll always throws: the turn must bound out, not retry forever (I6).
struct AlwaysDownCopilotTransport: CopilotTransport {
    func license() throws -> CopilotLicensePayload { licensedPayload() }

    func start(prompt: String, conversationID: String?) throws -> String { "t" }

    func poll(turnID: String) throws -> CopilotPollPayload {
        throw CopilotFailure(.server, "down")
    }

    func stop(turnID: String) throws {}
}

/// Polls answer for a foreign turn: no signal, must bound out (I6).
struct ForeignTurnCopilotTransport: CopilotTransport {
    func license() throws -> CopilotLicensePayload { licensedPayload() }

    func start(prompt: String, conversationID: String?) throws -> String { "t" }

    func poll(turnID: String) throws -> CopilotPollPayload {
        CopilotPollPayload(
            turnID: "other", text: "x", done: false, progress: nil,
            answer: nil, error: nil)
    }

    func stop(turnID: String) throws {}
}

/// Licence flippable mid-turn; first poll slow, second finishes (I6).
final class FlipCopilotTransport: CopilotTransport {
    private let lock = NSLock()
    private var _licensed = true
    let gate = Gate()

    var licensed: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _licensed }
        set { lock.lock(); defer { lock.unlock() }; _licensed = newValue }
    }

    var pollsStarted: Int { gate.pollCount }

    func license() throws -> CopilotLicensePayload {
        licensed ? licensedPayload() : CopilotLicensePayload(
            status: "UNLICENSED", licensed: false, reason: "no seat", error: nil)
    }

    func start(prompt: String, conversationID: String?) throws -> String { "t" }

    func poll(turnID: String) throws -> CopilotPollPayload {
        let n = gate.pollStarted()
        if n == 1 {
            Thread.sleep(forTimeInterval: 0.3)
            return CopilotPollPayload(
                turnID: turnID, text: "part", done: false, progress: nil,
                answer: nil, error: nil)
        }
        return CopilotPollPayload(
            turnID: turnID, text: "Final", done: true, progress: nil,
            answer: CopilotAnswerPayload(
                text: "Final", attributions: nil, suggestions: nil,
                conversationID: "c1", chatName: nil),
            error: nil)
    }

    func stop(turnID: String) throws {}
}
