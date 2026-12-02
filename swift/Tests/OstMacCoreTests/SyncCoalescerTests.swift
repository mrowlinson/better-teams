// SyncCoalescerTests.swift — launch-r2: concurrent same-key callers
// share one fetch (same data, fewer requests).
import XCTest

@testable import OstMacCore

final class SyncCoalescerTests: XCTestCase {
    func testConcurrentSameKeySharesOneRun() {
        let calls = LockedBox(0)
        let coder = SyncCoalescer<String>()
        let results = LockedBox<[String]>([])
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do {
                let v = try coder.run(key: "k") {
                    calls.mutate { $0 += 1 }
                    Thread.sleep(forTimeInterval: 0.2)
                    return "v"
                }
                results.mutate { $0.append(v) }
            } catch {
                XCTFail("unexpected throw: \(error)")
            }
        }
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(results.value, Array(repeating: "v", count: 8))
    }

    func testErrorSharedByWaiters() {
        struct Boom: Error {}
        let calls = LockedBox(0)
        let coder = SyncCoalescer<Int>()
        let failures = LockedBox(0)
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            do {
                _ = try coder.run(key: "k") { () -> Int in
                    calls.mutate { $0 += 1 }
                    Thread.sleep(forTimeInterval: 0.2)
                    throw Boom()
                }
                XCTFail("expected throw")
            } catch is Boom {
                failures.mutate { $0 += 1 }
            } catch {
                XCTFail("wrong error: \(error)")
            }
        }
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(failures.value, 4)
    }

    func testDifferentKeysRunSeparately() throws {
        let calls = LockedBox(0)
        let coder = SyncCoalescer<Int>()
        let a = try coder.run(key: "a") { calls.mutate { $0 += 1 }; return 1 }
        let b = try coder.run(key: "b") { calls.mutate { $0 += 1 }; return 2 }
        XCTAssertEqual(a, 1)
        XCTAssertEqual(b, 2)
        XCTAssertEqual(calls.value, 2)
    }

    func testSequentialCallsRerun() throws {
        let calls = LockedBox(0)
        let coder = SyncCoalescer<Int>()
        _ = try coder.run(key: "k") { calls.mutate { $0 += 1 }; return 1 }
        _ = try coder.run(key: "k") { calls.mutate { $0 += 1 }; return 2 }
        XCTAssertEqual(calls.value, 2)
    }

    func testStuckOwnerRunsAtMostOneTakeover() {
        // msg-p2d M17: the wait timeout used to run `work` again per
        // waiter (N copies behind a stuck owner). Now at most one
        // waiter takes over; the rest throw CoalescerTimeout. Red
        // pre-fix (every waiter re-ran the work).
        let calls = LockedBox(0)
        let coder = SyncCoalescer<String>()
        let gate = DispatchSemaphore(value: 0)
        // Owner holds the flight long past every waiter's deadline.
        let owner = Thread {
            _ = try? coder.run(key: "k", timeout: 30) {
                calls.mutate { $0 += 1 }
                gate.wait()
                return "stuck"
            }
        }
        owner.start()
        Thread.sleep(forTimeInterval: 0.2) // let the owner claim the flight
        let outcomes = LockedBox<[String]>([])
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            do {
                let v = try coder.run(key: "k", timeout: 0.2) {
                    calls.mutate { $0 += 1 }
                    return "v"
                }
                outcomes.mutate { $0.append("value:\(v)") }
            } catch is CoalescerTimeout {
                outcomes.mutate { $0.append("timeout") }
            } catch {
                outcomes.mutate { $0.append("wrong:\(error)") }
            }
        }
        gate.signal()
        while owner.isExecuting { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertLessThanOrEqual(calls.value, 2, "owner + at most one takeover")
        XCTAssertEqual(outcomes.value.count, 4)
        for o in outcomes.value {
            XCTAssertTrue(o == "value:v" || o == "timeout", "unexpected outcome: \(o)")
        }
    }

    func testTakeoverResultIsShared() throws {
        // The takeover's value publishes to later waiters like the
        // owner's would.
        let calls = LockedBox(0)
        let coder = SyncCoalescer<String>()
        let gate = DispatchSemaphore(value: 0)
        let owner = Thread {
            _ = try? coder.run(key: "k", timeout: 30) {
                calls.mutate { $0 += 1 }
                gate.wait()
                return "stuck"
            }
        }
        owner.start()
        Thread.sleep(forTimeInterval: 0.2)
        let first = try coder.run(key: "k", timeout: 0.2) {
            calls.mutate { $0 += 1 }
            return "taken-over"
        }
        XCTAssertEqual(first, "taken-over")
        // The flight stays registered until the owner finishes, so a
        // later waiter shares the take-over value without running work.
        let second = try coder.run(key: "k", timeout: 5) { () -> String in
            XCTFail("shared flight should not run again")
            return "x"
        }
        gate.signal()
        while owner.isExecuting { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(second, "taken-over")
        XCTAssertEqual(calls.value, 2)
    }

    // MARK: - SyncBridge deadline (msg-p2d M17)

    func testSyncBridgeTimeoutBoundsWedgedOp() {
        // A wedged op throws instead of parking the thread forever.
        // Red pre-fix (sem.wait() never returned).
        XCTAssertThrowsError(
            try SyncBridge.run(timeout: 0.2) { () -> Int in
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return 1
            }) { error in
            XCTAssertEqual(error as? SyncBridge.SyncBridgeTimeout,
                           SyncBridge.SyncBridgeTimeout(timeout: 0.2))
        }
    }

    func testSyncBridgeSuccessUnaffected() throws {
        let v = try SyncBridge.run(timeout: 5) { () -> Int in 41 + 1 }
        XCTAssertEqual(v, 42)
    }
}
