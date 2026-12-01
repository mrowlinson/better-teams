// ReviewAcc1Tests.swift — review-acc1 A1/A2/A3 behavior tests (new API).
// The stash-proof red/green core lives in ReviewAcc1RegressionTests;
// these cover the new surface (gate state, explicit runners, restart slot).
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewAcc1Tests: XCTestCase {
    enum FlipBoom: Error { case fail }

    nonisolated static func profile(_ id: String) -> ProfileResponse {
        try! JSONDecoder().decode(
            ProfileResponse.self,
            from: #"{"ok":true,"profile":"\#(id)"}"#.data(using: .utf8)!)
    }

    /// Thread-safe event log for cross-thread ordering assertions.
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        func add(_ e: String) {
            lock.lock(); events.append(e); lock.unlock()
        }
        var all: [String] {
            lock.lock(); defer { lock.unlock() }; return events
        }
    }

    nonisolated static func quietFeed(_ log: Log) -> RealtimeFeed {
        RealtimeFeed(
            poll: { RealtimePoll(ok: true, messages: [], resync: false, skipped: 0) },
            pollWait: { _ in throw FlipBoom.fail },
            start: {
                log.add("start")
                return 0
            },
            stop: {
                log.add("stop")
                return 0
            })
    }

    nonisolated static func gateRunner(
        _ gate: AccountProfileGate, _ log: Log
    ) -> GateAccountRunner {
        GateAccountRunner(gate: gate) {
            log.add("flip:\($0)")
            return Self.profile($0)
        }
    }

    nonisolated static func windowRunner(
        _ gate: AccountProfileGate, _ feed: RealtimeFeed,
        _ halted: SendableFlag, _ log: Log
    ) -> AccountWindowRunner {
        AccountWindowRunner(
            gate: gate, feed: feed, halted: halted,
            flip: {
                log.add("flip:\($0)")
                return Self.profile($0)
            }) { log.add("resumed") }
    }

    // MARK: - A1: explicit runners bind the initiation-time account

    func testGatedRunnerFlipsToExplicitAccount() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let log = Log()
        let out = try Self.gateRunner(gate, log).run({ log.add("op"); return 9 }, accountID: "acct-b")
        XCTAssertEqual(out, 9)
        XCTAssertEqual(log.all, ["flip:acct-b", "op", "flip:acct-a"])
        XCTAssertEqual(gate.activeID, "acct-a")
        XCTAssertFalse(gate.isDesynchronized)
    }

    func testInterleavedOpsSerializeOnInitiationAccounts() throws {
        // The finding's test: hold a fake B op open, request an A send —
        // the A op must wait for B's release and observe A, never B.
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let log = Log()
        let entered = DispatchSemaphore(value: 0)
        let releaseB = DispatchSemaphore(value: 0)
        let t1 = Thread {
            _ = try? Self.gateRunner(gate, log).run(
                {
                    log.add("b-op")
                    entered.signal()
                    releaseB.wait()
                    return 0
                },
                accountID: "acct-b")
        }
        let aDone = DispatchSemaphore(value: 0)
        let t2 = Thread {
            let r = try? Self.gateRunner(gate, log).run(
                {
                    log.add("a-op")
                    return 1
                },
                accountID: "acct-a")
            if r == 1 { log.add("a-ok") }
            aDone.signal()
        }
        t1.start()
        entered.wait() // B holds the claim on B's profile now.
        t2.start()
        // A must wait for B's release (never run on B's profile)...
        XCTAssertEqual(aDone.wait(timeout: .now() + 0.2), .timedOut)
        XCTAssertFalse(log.all.contains("a-op"))
        releaseB.signal() // ...then run on A after B flips back.
        XCTAssertEqual(aDone.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(
            log.all,
            ["flip:acct-b", "b-op", "flip:acct-a", "a-op", "a-ok"])
        XCTAssertFalse(gate.isDesynchronized)
    }

    func testMainConversationIsGateBound() {
        // Demo AppState flips the process-global memoryOnly latch (no
        // disk in demo) — restore it so later disk tests are unaffected.
        let wasMemoryOnly = RichMediaCache.memoryOnly
        defer { RichMediaCache.memoryOnly = wasMemoryOnly }
        let app = AppState(args: ["--demo"])
        XCTAssertEqual(app.conv.accountID, AccountProfile.defaultID)
        XCTAssertTrue(app.conv.coreRunner is GateAccountRunner)
    }

    // MARK: - A2: refusal + separate outcome reporting

    func testOpErrorSurfacesDespiteFlipBackFailure() throws {
        // The op's own error throws (not the restoration failure) — but
        // the failed flip-back still desynchronizes the gate.
        struct OpBoom: Error {}
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        XCTAssertThrowsError(
            try gate.run(
                under: "acct-b",
                { throw OpBoom() },
                flip: {
                    if $0 == "acct-a" { throw FlipBoom.fail }
                    return Self.profile($0)
                })
        ) { err in
            XCTAssertTrue(err is OpBoom, "op error must surface, got \(err)")
        }
        XCTAssertTrue(gate.isDesynchronized)
    }

    func testSameThreadReentryUnderOtherProfileRefuses() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        XCTAssertThrowsError(
            try gate.run(under: "acct-b", {
                try gate.run(under: "acct-a", { 1 }, flip: { Self.profile($0) })
                return 2
            }, flip: { Self.profile($0) })
        ) { err in
            XCTAssertEqual(err as? AccountGateError, .nestedProfileConflict)
        }
        XCTAssertFalse(gate.isDesynchronized)
    }

    func testSameThreadReentryUnderSameProfileRides() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let out = try gate.run(under: "acct-b", {
            try gate.run(under: "acct-b", { 7 }, flip: { Self.profile($0) })
        }, flip: { Self.profile($0) })
        XCTAssertEqual(out, 7)
        XCTAssertFalse(gate.isDesynchronized)
    }

    // MARK: - A3: the restart lives inside the claim

    func testRunnerRestartsInsideClaimBeforeOtherFlips() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let log = Log()
        let feed = Self.quietFeed(log)
        feed.start()
        XCTAssertEqual(feed.currentState, .live)
        let runner = Self.windowRunner(gate, feed, SendableFlag(), log)
        // Single op: stop → flip B → op → flip A → start, strictly ordered.
        let mark = log.all.count
        try runner.run({ log.add("op") }, accountID: "acct-b")
        XCTAssertEqual(
            Array(log.all[mark...]),
            ["stop", "flip:acct-b", "op", "flip:acct-a", "start", "resumed"])
        XCTAssertEqual(feed.currentState, .live)
        feed.stop()
    }

    func testRunnerSkipsRestartWhenHalted() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let log = Log()
        let feed = Self.quietFeed(log)
        feed.start()
        XCTAssertEqual(feed.currentState, .live)
        let mark = log.all.count
        let runner = Self.windowRunner(gate, feed, SendableFlag(true), log)
        try runner.run({ log.add("op") }, accountID: "acct-b")
        XCTAssertEqual(
            Array(log.all[mark...]), ["stop", "flip:acct-b", "op", "flip:acct-a"])
        XCTAssertEqual(feed.currentState, .stopped)
    }

    func testRunnerKeepsFeedStoppedOnDesync() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let log = Log()
        let feed = Self.quietFeed(log)
        feed.start()
        XCTAssertEqual(feed.currentState, .live)
        // Desynchronize without touching the feed.
        XCTAssertThrowsError(
            try gate.setActive("acct-x") { _ in throw FlipBoom.fail })
        XCTAssertTrue(gate.isDesynchronized)
        let mark = log.all.count
        let runner = AccountWindowRunner(
            gate: gate, feed: feed, halted: SendableFlag(),
            flip: { Self.profile($0) }) {}
        XCTAssertThrowsError(try runner.run({}, accountID: "acct-b"))
        // Stopped by the runner, never restarted (refuse feed reads).
        XCTAssertEqual(Array(log.all[mark...]), ["stop"])
        XCTAssertEqual(feed.currentState, .stopped)
    }

    func testSecondRunnerWaitsForFirstRelease() throws {
        // Two windows, one slow op: the second claim (and its flip)
        // cannot land until the first releases — including the first's
        // restart, which runs pre-release.
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let log = Log()
        let feed = Self.quietFeed(log)
        feed.start()
        let mark = log.all.count
        let runner = Self.windowRunner(gate, feed, SendableFlag(), log)
        let entered = DispatchSemaphore(value: 0)
        let releaseSlow = DispatchSemaphore(value: 0)
        let t1 = Thread {
            _ = try? runner.run(
                {
                    entered.signal()
                    releaseSlow.wait()
                },
                accountID: "acct-b")
        }
        t1.start()
        entered.wait()
        let secondDone = DispatchSemaphore(value: 0)
        let t2 = Thread {
            _ = try? runner.run({}, accountID: "acct-c")
            secondDone.signal()
        }
        t2.start()
        XCTAssertEqual(secondDone.wait(timeout: .now() + 0.2), .timedOut)
        releaseSlow.signal()
        XCTAssertEqual(secondDone.wait(timeout: .now() + 5), .success)
        // The second window waited for the first claim; the first
        // restart (pre-release) strictly precedes the second flip.
        // msg-b02 B04: each claim pauses inside the claim before its
        // own flip, so the second window pauses again after the first
        // restarted — the old no-pause coalescing flipped with the
        // feed live (B04 race). Serialization + liveness still hold.
        XCTAssertEqual(
            Array(log.all[mark...]),
            ["stop", "flip:acct-b", "flip:acct-a", "start", "resumed",
             "stop", "flip:acct-c", "flip:acct-a", "start", "resumed"])
        XCTAssertEqual(feed.currentState, .live)
        feed.stop()
    }
}
