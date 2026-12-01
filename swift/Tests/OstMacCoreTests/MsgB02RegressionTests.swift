// MsgB02RegressionTests.swift — msg-b02 B03/B04 regression proof.
//
// Uses ONLY pre-existing API (AccountProfileGate.run with trailing
// afterRestore, AccountWindowRunner.run) so each test compiles against
// the UNFIXED tree and fails there (red) while passing here (green).
// Red-proof via `git diff > patch` + checkout + run + apply (never stash).
import XCTest

@testable import OstMacCore

@MainActor
final class MsgB02RegressionTests: XCTestCase {
    enum FlipBoom: Error { case fail }
    enum OpBoom: Error { case fail }

    nonisolated func profile(_ id: String) -> ProfileResponse {
        try! JSONDecoder().decode(
            ProfileResponse.self,
            from: #"{"ok":true,"profile":"\#(id)"}"#.data(using: .utf8)!)
    }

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

    func quietFeed(_ log: Log) -> RealtimeFeed {
        RealtimeFeed(
            poll: { RealtimePoll(ok: true, messages: [], resync: false, skipped: 0) },
            pollWait: { _ in throw FlipBoom.fail },
            start: { log.add("start"); return 0 },
            stop: { log.add("stop"); return 0 })
    }

    // MARK: - B03: flip-to failure restores + verifies, then afterRestore

    func testFlipToFailureRestoresAndRunsAfterRestore() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        var flips: [String] = []
        var restored = 0
        XCTAssertThrowsError(
            try gate.run(under: "acct-b", { XCTFail("op must not run"); return 0 }) {
                flips.append($0)
                if $0 == "acct-b" { throw FlipBoom.fail }
                return self.profile($0)
            } afterRestore: { restored += 1 }
        )
        // Verified restore: flip back to the previous profile, then
        // the restart slot still runs (feed pause needs its resume).
        XCTAssertEqual(flips, ["acct-b", "acct-a"])
        XCTAssertEqual(restored, 1)
        XCTAssertEqual(gate.activeID, "acct-a")
        XCTAssertNotNil(gate.lastFlipError)
        XCTAssertFalse(gate.isDesynchronized)
    }

    func testFlipToFailureWithFailedRestoreDesyncs() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        var restored = 0
        XCTAssertThrowsError(
            try gate.run(under: "acct-b", { return 0 }) { _ in throw FlipBoom.fail }
                afterRestore: { restored += 1 }
        ) { err in
            guard let e = err as? AccountGateError, case .desynchronized = e else {
                return XCTFail("expected desynchronized, got \(err)")
            }
        }
        XCTAssertEqual(restored, 0)
        XCTAssertTrue(gate.isDesynchronized)
    }

    // MARK: - B03: afterRestore binds to the restored profile, not the stale target

    func testAfterRestoreBindsToBackNotStaleTarget() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let out: String = try gate.run(under: "acct-b", { "ok" }) {
            self.profile($0)
        } afterRestore: {
            // Restoration verified on acct-a: a reentrant op for the
            // restored profile rides; the stale flip-to target conflicts.
            do {
                let _: Int = try gate.run(under: "acct-a", { 1 }) { self.profile($0) }
            } catch {
                XCTFail("back should ride, got \(error)")
            }
            do {
                let _: Int = try gate.run(under: "acct-b", { 2 }) { self.profile($0) }
                XCTFail("stale target should conflict")
            } catch {
                // expected nestedProfileConflict
            }
        }
        XCTAssertEqual(out, "ok")
        XCTAssertFalse(gate.isDesynchronized)
    }

    // MARK: - B03: seed is initialization-only

    func testSeedIsInitOnly() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        gate.seed("acct-b")
        XCTAssertEqual(gate.activeID, "acct-a")
        // A stray re-seed must not clear a desynchronization either.
        XCTAssertThrowsError(try gate.setActive("acct-x") { _ in throw FlipBoom.fail })
        XCTAssertTrue(gate.isDesynchronized)
        gate.seed("acct-b")
        XCTAssertEqual(gate.activeID, "acct-a")
        XCTAssertTrue(gate.isDesynchronized)
    }

    // MARK: - B03: desync refusal wakes the next waiter

    func testDesyncRefusalWakesNextWaiter() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let entered = DispatchSemaphore(value: 0)
        let releaseSlow = DispatchSemaphore(value: 0)
        func flip(_ id: String) throws -> ProfileResponse {
            if id == "acct-a" { throw FlipBoom.fail }
            return self.profile(id)
        }
        let holder = Thread {
            _ = try? gate.run(
                under: "acct-b",
                {
                    entered.signal()
                    releaseSlow.wait()
                    return 0
                },
                flip: flip)
        }
        holder.start()
        entered.wait()
        let done1 = DispatchSemaphore(value: 0)
        let done2 = DispatchSemaphore(value: 0)
        let t1 = Thread {
            _ = try? gate.run(under: "acct-a", { 1 }, flip: flip)
            done1.signal()
        }
        let t2 = Thread {
            _ = try? gate.run(under: "acct-a", { 2 }, flip: flip)
            done2.signal()
        }
        t1.start()
        t2.start()
        // Let both waiters park on the holder's claim.
        Thread.sleep(forTimeInterval: 0.3)
        releaseSlow.signal()
        XCTAssertEqual(done1.wait(timeout: .now() + 5), .success, "first waiter stuck")
        XCTAssertEqual(done2.wait(timeout: .now() + 5), .success, "second waiter stuck (handoff bug)")
        XCTAssertTrue(gate.isDesynchronized)
    }

    // MARK: - B04: throwing op still restarts the feed after verified restore

    func testRunnerRestartsFeedWhenOpThrows() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let log = Log()
        let feed = quietFeed(log)
        feed.start()
        XCTAssertEqual(feed.currentState, .live)
        let runner = AccountWindowRunner(
            gate: gate, feed: feed, halted: SendableFlag(),
            flip: { self.profile($0) }) { log.add("resumed") }
        XCTAssertThrowsError(try runner.run({ throw OpBoom.fail }, accountID: "acct-b"))
        { err in XCTAssertTrue(err is OpBoom) }
        XCTAssertFalse(gate.isDesynchronized)
        XCTAssertEqual(feed.currentState, .live)
        XCTAssertTrue(log.all.contains("stop"))
        XCTAssertTrue(log.all.contains("start"))
        XCTAssertTrue(log.all.contains("resumed"))
        feed.stop()
    }

    func testRunnerRestartsFeedWhenFlipToFailsButRestoreSucceeds() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let log = Log()
        let feed = quietFeed(log)
        feed.start()
        let runner = AccountWindowRunner(
            gate: gate, feed: feed, halted: SendableFlag(),
            flip: {
                if $0 == "acct-b" { throw FlipBoom.fail }
                return self.profile($0)
            }) { log.add("resumed") }
        XCTAssertThrowsError(try runner.run({}, accountID: "acct-b"))
        XCTAssertFalse(gate.isDesynchronized)
        XCTAssertEqual(feed.currentState, .live)
        XCTAssertTrue(log.all.contains("start"))
        feed.stop()
    }

    func testRunnerKeepsFeedStoppedWhenHalted() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        let log = Log()
        let feed = quietFeed(log)
        feed.start()
        let runner = AccountWindowRunner(
            gate: gate, feed: feed, halted: SendableFlag(true),
            flip: { self.profile($0) }) { log.add("resumed") }
        // Even a throwing op must not restart once halted (sign-out).
        let mark = log.all.count
        XCTAssertThrowsError(try runner.run({ throw OpBoom.fail }, accountID: "acct-b"))
        XCTAssertEqual(feed.currentState, .stopped)
        XCTAssertFalse(Array(log.all[mark...]).contains("start"))
        XCTAssertFalse(Array(log.all[mark...]).contains("resumed"))
    }
}
