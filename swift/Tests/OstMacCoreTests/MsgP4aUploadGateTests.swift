// MsgP4aUploadGateTests.swift — lane msg-p4a F1: a cancelled waiter must
// never upload and never release another holder's lease. Synthetic only.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP4aUploadGateTests: XCTestCase {
    /// Holder + cancelled-waiter + third-waiter: the cancelled waiter
    /// throws (grants nothing, releases nothing) and the third waiter
    /// still inherits the lease when the holder releases.
    func testCancelledWaiterGrantsNothingThirdWaiterProceeds() async {
        guard let held = try? await UploadGate.shared.acquire() else {
            XCTFail("holder must acquire the free lease")
            return
        }
        let granted = LockedBox<[String]>([])
        let waiter = Task {
            do {
                let lease = try await UploadGate.shared.acquire()
                granted.mutate { $0.append("waiter") }
                UploadGate.shared.release(lease)
            } catch {}
        }
        // Let the waiter enqueue behind the held lease.
        try? await Task.sleep(nanoseconds: 200_000_000)
        waiter.cancel()
        let third = Task {
            try? await UploadGate.shared.acquire()
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        // The holder's release must pass the lease on, not free it into
        // the cancelled waiter: only the third waiter may observe a grant.
        UploadGate.shared.release(held)
        let thirdLease = await third.value
        XCTAssertNotNil(thirdLease, "third waiter must inherit the lease")
        if let thirdLease { UploadGate.shared.release(thirdLease) }
        await waiter.value
        XCTAssertTrue(
            granted.value.isEmpty,
            "cancelled waiter must never observe a grant: \(granted.value)")
        // Lease freed afterwards.
        guard let free = try? await UploadGate.shared.acquire() else {
            XCTFail("lease must free after all holders release")
            return
        }
        UploadGate.shared.release(free)
    }

    /// Cancellation racing registration still throws: no upload, no lease.
    func testPreInsertCancellationThrows() async {
        let waiter = Task {
            try await UploadGate.shared.acquire()
        }
        waiter.cancel()
        do {
            let lease = try await waiter.value
            UploadGate.shared.release(lease)
            XCTFail("pre-insert cancellation must throw, not grant")
        } catch is CancellationError {
            // Expected: cancelled before (or during) registration.
        } catch {
            XCTFail("must throw CancellationError, got \(error)")
        }
        // Gate left usable.
        guard let free = try? await UploadGate.shared.acquire() else {
            XCTFail("lease must stay usable after a cancelled registration")
            return
        }
        UploadGate.shared.release(free)
    }
}
