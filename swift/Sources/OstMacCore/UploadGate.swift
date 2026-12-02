// UploadGate.swift — review-del1 (D3) + msg-p4a (F1): process-wide upload
// serializer with cancellation-safe leases.
//
// The core progress gauge (`ostmac_files_progress`) is one global
// per process: two concurrent uploads (Shared tab + composer, or two
// Shared tab stores) would each read the other's numbers. Every Swift
// upload loop holds this lease from its first byte to its finish, so at
// most one upload is ever in flight process-wide and the gauge is
// unambiguous. No Rust change: the gauge stays global, callers serialize.
//
// Lock-based (not an actor) so `release` stays synchronous for `defer`.
// FIFO: waiters resume in acquire order (no starvation). Cancellation
// (F1): a cancelled waiter never uploads and never releases another
// holder's lease — `acquire` throws `CancellationError` instead of
// granting, the grant is checked atomically at registration, and
// `release` only honors a granted lease.
import Foundation

/// `unchecked` because all mutable state sits behind `lock`.
public final class UploadGate: @unchecked Sendable {
    /// Process-wide lease (all upload loops share it).
    public static let shared = UploadGate()

    /// Proof a holder was granted the lease. Only a granted lease
    /// releases; a cancelled waiter never receives one.
    public struct Lease: Sendable {
        fileprivate let id: UUID
    }

    private let lock = NSLock()
    private var busy = false
    private var holder: UUID?
    private struct Waiter: Sendable {
        let id: UUID
        let resume: CheckedContinuation<Lease, Error>
    }

    private var waiters: [Waiter] = []

    private init() {}

    /// Hold the lease until `release`. FIFO; suspends (never blocks).
    /// Throws `CancellationError` when cancelled before the grant —
    /// a cancelled waiter uploads nothing and owns nothing to release.
    public func acquire() async throws -> Lease {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                // Atomic registration-time cancel check: a task
                // cancelled just before enqueue must not queue.
                if Task.isCancelled {
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                if !busy, waiters.isEmpty {
                    busy = true
                    holder = id
                    lock.unlock()
                    cont.resume(returning: Lease(id: id))
                } else {
                    waiters.append(Waiter(id: id, resume: cont))
                    lock.unlock()
                }
            }
        } onCancel: {
            cancelWaiter(id: id)
        }
    }

    /// Hand the lease to the next waiter (or free it). Only the granted
    /// holder's lease has an effect: cancelled waiters, completed uploads
    /// and foreign leases release nothing.
    public func release(_ lease: Lease) {
        lock.lock()
        guard busy, holder == lease.id else {
            lock.unlock()
            return
        }
        guard !waiters.isEmpty else {
            busy = false
            holder = nil
            lock.unlock()
            return
        }
        // Lease passes on: `busy` stays true for the resumed waiter.
        let next = waiters.removeFirst()
        holder = next.id
        lock.unlock()
        next.resume.resume(returning: Lease(id: next.id))
    }

    /// Unlink a cancelled waiter and resume it with `CancellationError`.
    /// A waiter already granted (or never queued) is untouched: a
    /// granted holder keeps its lease and releases it via `defer`.
    private func cancelWaiter(id: UUID) {
        lock.lock()
        let pending = waiters.first { $0.id == id }
        waiters.removeAll { $0.id == id }
        lock.unlock()
        pending?.resume.resume(throwing: CancellationError())
    }
}
