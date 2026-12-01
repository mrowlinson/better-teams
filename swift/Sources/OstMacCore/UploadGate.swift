// UploadGate.swift — review-del1 (D3): process-wide upload serializer.
//
// The core progress gauge (`ostmac_files_upload_progress`) is one global
// per process: two concurrent uploads (Shared tab + composer, or two
// Shared tab stores) would each read the other's numbers. Every Swift
// upload loop holds this lease from its first byte to its finish, so at
// most one upload is ever in flight process-wide and the gauge is
// unambiguous. No Rust change: the gauge stays global, callers serialize.
//
// Lock-based (not an actor) so `release` stays synchronous for `defer`.
// FIFO: waiters resume in acquire order (no starvation). Cancellation:
// a waiter cancelled while suspended is unlinked AND resumed, so it can
// never stall every upload behind it.
import Foundation

/// `unchecked` because all mutable state sits behind `lock`.
public final class UploadGate: @unchecked Sendable {
    /// Process-wide lease (all upload loops share it).
    public static let shared = UploadGate()

    private let lock = NSLock()
    private var busy = false
    private struct Waiter: Sendable {
        let id: UUID
        let resume: CheckedContinuation<Void, Never>
    }

    private var waiters: [Waiter] = []

    private init() {}

    /// Hold the lease until `release`. FIFO; suspends (never blocks).
    public func acquire() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                lock.lock()
                if !busy, waiters.isEmpty {
                    busy = true
                    lock.unlock()
                    cont.resume()
                } else {
                    waiters.append(Waiter(id: id, resume: cont))
                    lock.unlock()
                }
            }
        } onCancel: {
            dropWaiter(id: id)
        }
    }

    /// Hand the lease to the next waiter (or free it). Call once per
    /// `acquire`: a second call hands the caller's lease onward early.
    public func release() {
        lock.lock()
        guard busy else {
            lock.unlock()
            return
        }
        guard !waiters.isEmpty else {
            busy = false
            lock.unlock()
            return
        }
        // Lease passes on: `busy` stays true for the resumed waiter.
        let next = waiters.removeFirst()
        lock.unlock()
        next.resume.resume()
    }

    private func dropWaiter(id: UUID) {
        lock.lock()
        let pending = waiters.first { $0.id == id }
        waiters.removeAll { $0.id == id }
        lock.unlock()
        // A dropped waiter still owns its continuation: resume it so
        // the cancelled task can finish instead of hanging the lease.
        pending?.resume.resume()
    }
}
