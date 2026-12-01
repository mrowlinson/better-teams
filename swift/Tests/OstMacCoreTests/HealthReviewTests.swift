// HealthReviewTests.swift — review-misc4 group 2: finite bounded
// timeouts, monotonic elapsed time, clear() generation invalidation,
// and the abandoned-worker bound.
import XCTest

@testable import OstMacCore

@MainActor
final class HealthReviewTests: XCTestCase {
    override func tearDown() {
        RaceGate.cap = RaceGate.max
        super.tearDown()
    }

    // MARK: - Timeout clamp

    func testTimeoutClampFiniteBounded() {
        XCTAssertEqual(TimeoutClamp.seconds(.nan, default: 30), 30)
        XCTAssertEqual(TimeoutClamp.seconds(.infinity, default: 30), 30)
        XCTAssertEqual(TimeoutClamp.seconds(-.infinity, default: 30), 30)
        XCTAssertEqual(TimeoutClamp.seconds(-5, default: 30), 0.01)
        XCTAssertEqual(TimeoutClamp.seconds(10_000, default: 30), 300)
        XCTAssertEqual(TimeoutClamp.seconds(0.05, default: 30), 0.05)
        XCTAssertEqual(TimeoutClamp.seconds(30, default: 30), 30)
    }

    /// A negative deadline clamps instead of trapping the sleep
    /// conversion (pre-fix, `UInt64(negative * 1e9)` crashes the run).
    func testClampedTimeoutFailsInsteadOfTrapping() async throws {
        let store = HealthStore(
            statusFetcher: {
                Thread.sleep(forTimeInterval: 5)
                return StealIdsTests.status(
                    aad: (true, false), graph: (true, false), ic3: (true, false),
                    recorder: (true, false), skype: (true, false), refresh: true)
            },
            meFetcher: { StealIdsTests.me() },
            teamsFetcher: { TeamsResponse(ok: true, teams: []) },
            chatsFetcher: { _ in ChatsResponse(ok: true, chats: []) },
            timeoutSeconds: -5)
        await store.run()
        XCTAssertFalse(store.running)
        XCTAssertNotNil(store.error)
        XCTAssertNil(store.report)
    }

    // MARK: - clear() generation

    /// A run in flight across clear() (sign-out) publishes nothing:
    /// no stale report or error lands under the new account.
    func testClearInvalidatesInflightRun() async throws {
        let gate = DispatchSemaphore(value: 0)
        let store = HealthStore(
            statusFetcher: {
                gate.wait()
                return StealIdsTests.status(
                    aad: (true, false), graph: (true, false), ic3: (true, false),
                    recorder: (true, false), skype: (true, false), refresh: true)
            },
            meFetcher: { StealIdsTests.me() },
            teamsFetcher: { TeamsResponse(ok: true, teams: []) },
            chatsFetcher: { _ in ChatsResponse(ok: true, chats: []) },
            timeoutSeconds: 30)
        let run = Task { await store.run() }
        try await waitUntil { store.running }
        store.clear()
        XCTAssertNil(store.report)
        XCTAssertNil(store.error)
        gate.signal()
        await run.value
        XCTAssertNil(store.report, "cleared run publishes no report")
        XCTAssertNil(store.error, "cleared run publishes no error")
        XCTAssertFalse(store.running)
    }

    // MARK: - abandoned-worker bound

    /// A timed-out probe's abandoned thread holds its gate slot until
    /// it returns, then frees it (no unbounded pile of wedged threads).
    func testAbandonedSlotReleasedWhenWorkerReturns() async throws {
        RaceGate.cap = 1
        let gate = DispatchSemaphore(value: 0)
        let store = HealthStore(
            statusFetcher: {
                gate.wait()
                return StealIdsTests.status(
                    aad: (true, false), graph: (true, false), ic3: (true, false),
                    recorder: (true, false), skype: (true, false), refresh: true)
            },
            meFetcher: { StealIdsTests.me() },
            teamsFetcher: { TeamsResponse(ok: true, teams: []) },
            chatsFetcher: { _ in ChatsResponse(ok: true, chats: []) },
            timeoutSeconds: 0.05)
        await store.run()
        XCTAssertNotNil(store.error, "wedged status fails at the deadline")
        XCTAssertEqual(HealthStore.raceGate.held, 1, "abandoned worker holds its slot")
        // A saturated gate fails fast instead of piling another wedge.
        let t0 = ContinuousClock().now
        await store.run()
        let elapsed = t0.duration(to: ContinuousClock().now)
        XCTAssertLessThan(elapsed, .milliseconds(50), "saturated race fails fast")
        XCTAssertEqual(HealthStore.raceGate.held, 1)
        gate.signal()
        try await waitUntil { HealthStore.raceGate.held == 0 }
    }

    // MARK: - helpers

    private func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath,
                           line: UInt = #line) async throws {
        let met = await TestWait.until(interval: 0.005) { condition() }
        if !met { XCTFail("condition not met", file: file, line: line) }
    }
}
