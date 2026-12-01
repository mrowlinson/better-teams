// SyncCoalescer.swift — launch-r2: one in-flight result shared across
// concurrent sync (blocking) callers with the same key. Same data,
// fewer requests: the owner runs `work`, waiters share its result (or
// error). A bounded wait keeps a stuck owner from hanging waiters —
// they run the work themselves instead.
//
// Concurrency contract: `work` MUST be an idempotent read. A waiter
// whose wait times out runs `work` again, so one key can execute it
// more than once (current callers: chat-head/page fetches, teams
// fetch — all idempotent reads). Not reentrant per key on the same
// thread (the owner never waits on its own flight). `timeout` is the
// bounded execution deadline: a hung owner never hangs a waiter past
// it.
import Foundation

final class SyncCoalescer<Value: Sendable>: Sendable {
    /// The only mutable state: an immutable reference to a
    /// synchronized container. Every `flights` access in `run`,
    /// `result(of:)` and `finish` holds `state.lock` (audited), so the
    /// checked `Sendable` conformance above is sound. The flight's
    /// `DispatchGroup` is the cross-thread handoff: the owner sets
    /// `result` before `leave()`, waiters read it after `wait()`.
    private let state = State()

    private final class State: @unchecked Sendable {
        /// Guards `flights`; held for every read and write.
        fileprivate let lock = NSLock()
        fileprivate var flights: [String: Flight] = [:]
    }

    private final class Flight: @unchecked Sendable {
        /// Written by the owner before `leave()`, read by waiters
        /// after `wait()` returns (plus under `state.lock`).
        var result: Result<Value, Error>?
        let group = DispatchGroup()
    }

    /// Run `work` once per key (see above). Not reentrant per key on
    /// the same thread (the owner never waits on its own flight).
    func run(key: String, timeout: TimeInterval = 90, work: () throws -> Value) throws -> Value {
        state.lock.lock()
        if let flight = state.flights[key] {
            state.lock.unlock()
            // A stuck owner (>timeout) must not hang the launch: run
            // unshared rather than wait forever.
            guard flight.group.wait(timeout: .now() + timeout) == .success else {
                return try work()
            }
            return try result(of: flight)
        }
        let flight = Flight()
        flight.group.enter()
        state.flights[key] = flight
        state.lock.unlock()
        do {
            let value = try work()
            finish(key: key, flight: flight, result: .success(value))
            return value
        } catch {
            finish(key: key, flight: flight, result: .failure(error))
            throw error
        }
    }

    private func result(of flight: Flight) throws -> Value {
        state.lock.lock()
        defer { state.lock.unlock() }
        guard let result = flight.result else {
            throw CoreCallError.failed("coalescer: owner finished without a result")
        }
        return try result.get()
    }

    private func finish(key: String, flight: Flight, result: Result<Value, Error>) {
        state.lock.lock()
        state.flights[key] = nil
        flight.result = result
        state.lock.unlock()
        flight.group.leave()
    }
}
