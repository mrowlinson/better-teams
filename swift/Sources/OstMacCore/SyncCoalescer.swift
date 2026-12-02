// SyncCoalescer.swift — launch-r2: one in-flight result shared across
// concurrent sync (blocking) callers with the same key. Same data,
// fewer requests: the owner runs `work`, waiters share its result (or
// error). A bounded wait keeps a stuck owner from hanging waiters:
// at most one waiter takes over and runs the work again, the rest
// fail fast with `CoalescerTimeout` instead of starting N copies.
//
// Concurrency contract: `work` MUST be an idempotent read — one key
// can execute it at most twice (owner + one takeover; current
// callers: chat-head/page fetches, teams fetch — all idempotent
// reads). Not reentrant per key on the same thread (the owner never
// waits on its own flight). `timeout` bounds the caller's WAIT, not
// the work: a hung operation never hangs a waiter past it, and the
// owner's own deadline comes from the underlying transport.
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
        /// Bounded retry: at most one timed-out waiter takes over and
        /// runs `work()` again; the rest fail fast instead of piling up
        /// N copies behind a stuck owner.
        var takeoverTaken = false
        /// `finish` runs at most once per flight (owner and takeover can
        /// race to complete): the second completion only records.
        var finished = false
    }

    /// Run `work` once per key (see above). Not reentrant per key on
    /// the same thread (the owner never waits on its own flight).
    /// `timeout` bounds the caller's WAIT, not the work: a timed-out
    /// waiter takes over (at most one per flight) or throws
    /// `CoalescerTimeout`, while the stuck owner's own op is bounded by
    /// its underlying deadline.
    func run(key: String, timeout: TimeInterval = 90, work: () throws -> Value) throws -> Value {
        state.lock.lock()
        if let flight = state.flights[key] {
            state.lock.unlock()
            // A stuck owner (>timeout) must not hang the launch. One
            // waiter takes over; the rest fail fast.
            guard flight.group.wait(timeout: .now() + timeout) == .success else {
                return try takeOverOrThrow(key: key, flight: flight, timeout: timeout, work: work)
            }
            return try result(of: flight)
        }
        let flight = Flight()
        flight.group.enter()
        state.flights[key] = flight
        state.lock.unlock()
        do {
            let value = try work()
            finish(key: key, flight: flight, result: .success(value), owner: true)
            return value
        } catch {
            finish(key: key, flight: flight, result: .failure(error), owner: true)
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

    /// Bounded take-over after a wait timeout: if the owner finished in
    /// the meantime, share its result; else the first timed-out waiter
    /// runs `work()` once more (and publishes to later waiters);
    /// further timed-out waiters throw instead of starting N copies.
    private func takeOverOrThrow(
        key: String, flight: Flight, timeout: TimeInterval, work: () throws -> Value
    ) throws -> Value {
        state.lock.lock()
        if let result = flight.result {
            state.lock.unlock()
            return try result.get()
        }
        guard state.flights[key] === flight, !flight.takeoverTaken else {
            state.lock.unlock()
            throw CoalescerTimeout(key: key, timeout: timeout)
        }
        flight.takeoverTaken = true
        state.lock.unlock()
        do {
            let value = try work()
            finish(key: key, flight: flight, result: .success(value), owner: false)
            return value
        } catch {
            finish(key: key, flight: flight, result: .failure(error), owner: false)
            throw error
        }
    }

    /// Record a completion and release current waiters. Only the OWNER's
    /// completion retires the flight: a takeover publishes its result to
    /// waiters but leaves the flight registered, so later waiters share
    /// the take-over value instead of starting fresh copies behind the
    /// still-stuck owner. The owner's later completion retires the
    /// entry (a second `leave` never happens: `finished` gates it).
    private func finish(
        key: String, flight: Flight, result: Result<Value, Error>, owner: Bool
    ) {
        state.lock.lock()
        if owner, state.flights[key] === flight { state.flights[key] = nil }
        let first = !flight.finished
        flight.finished = true
        flight.result = result
        state.lock.unlock()
        if first { flight.group.leave() }
    }
}

/// A wait deadline that expired while a stuck owner still held the
/// flight — and a takeover was already running. Distinct from a work
/// failure: the operation may still complete for its owner and the
/// takeover waiter.
public struct CoalescerTimeout: Error, Sendable, Equatable {
    public let key: String
    public let timeout: TimeInterval
    public init(key: String, timeout: TimeInterval) {
        self.key = key
        self.timeout = timeout
    }
}
