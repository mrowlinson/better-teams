// MsgB03RegressionTests.swift — lane msg-b03 B05/B06 regression tests.
//
// B05: scheduled deliveries must pin the fire-time owner (claim→dispatch→ack)
// and Send Now must use the delivery path (verify-first, stable client id,
// .plain, no composer reply consume). The live predicates live in AppState's
// pure helpers so tests and production share one truth.
// B06: realtime work must enforce the collection-time stamp before the first
// side effect; foreign events route to the owning window graph only, and
// live banners bind the stamped identity.
//
// Red-proof: on the unfixed tree these fail — the helpers do not exist
// (compile fail) and the wrong-store ack would clear another account's
// queue if the store ever cross-acked (it must stay a no-op so the
// owner-correct settle in AppState is required).
import XCTest

@testable import OstMacCore

final class MsgB03RegressionTests: XCTestCase {
    // Note: store tests run on MainActor (store is MainActor-isolated);
    // pure-helper tests are nonisolated and callable from anywhere.
    // MARK: - B05 pure guards

    func testShouldDeliverScheduledPinsOwner() {
        // Active match dispatches.
        XCTAssertTrue(AppState.shouldDeliverScheduled(
            itemOwner: "A", owner: "A", active: "A", session: "A",
            signedIn: true, shutDown: false, desync: false, isDemo: false))
        // Switch mid-batch parks (active no longer the owner).
        XCTAssertFalse(AppState.shouldDeliverScheduled(
            itemOwner: "A", owner: "A", active: "B", session: "B",
            signedIn: true, shutDown: false, desync: false, isDemo: false))
        // Item from another account never dispatches under this owner.
        XCTAssertFalse(AppState.shouldDeliverScheduled(
            itemOwner: "B", owner: "A", active: "A", session: "A",
            signedIn: true, shutDown: false, desync: false, isDemo: false))
        // Ownerless legacy items never auto-fire.
        XCTAssertFalse(AppState.shouldDeliverScheduled(
            itemOwner: nil, owner: "A", active: "A", session: "A",
            signedIn: true, shutDown: false, desync: false, isDemo: false))
        // Sign-out / shutdown / desync park.
        XCTAssertFalse(AppState.shouldDeliverScheduled(
            itemOwner: "A", owner: "A", active: "A", session: "A",
            signedIn: false, shutDown: false, desync: false, isDemo: false))
        XCTAssertFalse(AppState.shouldDeliverScheduled(
            itemOwner: "A", owner: "A", active: "A", session: "A",
            signedIn: true, shutDown: true, desync: false, isDemo: false))
        XCTAssertFalse(AppState.shouldDeliverScheduled(
            itemOwner: "A", owner: "A", active: "A", session: "A",
            signedIn: true, shutDown: false, desync: true, isDemo: false))
        // Demo bypasses (offline, no account to guard).
        XCTAssertTrue(AppState.shouldDeliverScheduled(
            itemOwner: nil, owner: "A", active: nil, session: "",
            signedIn: false, shutDown: false, desync: false, isDemo: true))
    }

    func testShouldSettleScheduledOwnerCorrect() {
        XCTAssertTrue(AppState.shouldSettleScheduled(
            active: "A", session: "A", signedIn: true, shutDown: false, owner: "A", isDemo: false))
        // Switched or signed out during dispatch: never ack the wrong queue.
        XCTAssertFalse(AppState.shouldSettleScheduled(
            active: "B", session: "B", signedIn: true, shutDown: false, owner: "A", isDemo: false))
        XCTAssertFalse(AppState.shouldSettleScheduled(
            active: "A", session: "A", signedIn: false, shutDown: false, owner: "A", isDemo: false))
        XCTAssertFalse(AppState.shouldSettleScheduled(
            active: "A", session: "A", signedIn: true, shutDown: true, owner: "A", isDemo: false))
        XCTAssertTrue(AppState.shouldSettleScheduled(
            active: nil, session: "", signedIn: false, shutDown: false, owner: "A", isDemo: true))
    }

    // MARK: - B06 pure guards

    func testShouldHandleRealtimeMessageEnforcesStamp() {
        // Active owner publishes (stamped or legacy nil).
        XCTAssertTrue(AppState.shouldHandleRealtimeMessage(
            msgOwner: "A", active: "A", session: "A",
            signedIn: true, shutDown: false, desync: false, isDemo: false))
        XCTAssertTrue(AppState.shouldHandleRealtimeMessage(
            msgOwner: nil, active: "A", session: "A",
            signedIn: true, shutDown: false, desync: false, isDemo: false))
        // Foreign (switch during the hop) must not touch active stores.
        XCTAssertFalse(AppState.shouldHandleRealtimeMessage(
            msgOwner: "A", active: "B", session: "B",
            signedIn: true, shutDown: false, desync: false, isDemo: false))
        // Signed-out / shutdown / desync never publish.
        XCTAssertFalse(AppState.shouldHandleRealtimeMessage(
            msgOwner: "A", active: "A", session: "A",
            signedIn: false, shutDown: false, desync: false, isDemo: false))
        XCTAssertFalse(AppState.shouldHandleRealtimeMessage(
            msgOwner: nil, active: "A", session: "A",
            signedIn: true, shutDown: true, desync: false, isDemo: false))
        XCTAssertFalse(AppState.shouldHandleRealtimeMessage(
            msgOwner: "A", active: "A", session: "A",
            signedIn: true, shutDown: false, desync: true, isDemo: false))
        // Demo bypasses.
        XCTAssertTrue(AppState.shouldHandleRealtimeMessage(
            msgOwner: "X", active: "A", session: "A",
            signedIn: false, shutDown: false, desync: false, isDemo: true))
    }

    func testShouldHandleArrivalCoversUnstampedHops() {
        XCTAssertTrue(AppState.shouldHandleArrival(
            arrival: "A", active: "A", session: "A",
            signedIn: true, shutDown: false, desync: false, isDemo: false))
        XCTAssertFalse(AppState.shouldHandleArrival(
            arrival: "A", active: "B", session: "B",
            signedIn: true, shutDown: false, desync: false, isDemo: false))
        // Nil arrival (legacy/test callers) still needs the signed-in gate.
        XCTAssertTrue(AppState.shouldHandleArrival(
            arrival: nil, active: "A", session: "A",
            signedIn: true, shutDown: false, desync: false, isDemo: false))
        XCTAssertFalse(AppState.shouldHandleArrival(
            arrival: nil, active: "A", session: "A",
            signedIn: false, shutDown: false, desync: false, isDemo: false))
        XCTAssertFalse(AppState.shouldHandleArrival(
            arrival: "A", active: "A", session: "A",
            signedIn: true, shutDown: false, desync: true, isDemo: false))
        XCTAssertTrue(AppState.shouldHandleArrival(
            arrival: "X", active: "A", session: "A",
            signedIn: false, shutDown: false, desync: false, isDemo: true))
    }

    // MARK: - B05 store trap: ack on the wrong account's store is a no-op

    private func tempDir() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ostmac-msgb03-\(UUID().uuidString)").path
    }

    @MainActor
    func testWrongStoreAckIsNoOp() async {
        let cal = Calendar(identifier: .gregorian)
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let base = (dir as NSString).appendingPathComponent("scheduled.json")
        let storeA = await ScheduledSendStore(path: base, accountID: "acct-A")
        let now = Date()
        await MainActor.run {
            _ = storeA.enqueue(
                chatID: "19:a", chatName: "A", text: "for A",
                fireAt: now.addingTimeInterval(-60), now: now.addingTimeInterval(-3600))
        }
        let dueA = await MainActor.run {
            storeA.claimForDelivery(now: now, accountID: "acct-A")
        }
        XCTAssertEqual(dueA.count, 1)
        // A switch rebinds to B: acking A's id on B's store must not
        // clear anything (the owner-correct settle in AppState exists
        // because of this trap).
        let storeB = await ScheduledSendStore(path: base, accountID: "acct-B")
        await MainActor.run { storeB.acknowledge(id: dueA.first!.id) }
        let bItems = await MainActor.run { storeB.items }
        XCTAssertTrue(bItems.isEmpty)
        // A's queue still holds the attempting item for its own retry.
        let aPath = await MainActor.run { storeA.path }
        let reloadedA = await ScheduledSendStore(path: aPath, accountID: "acct-A")
        let aItems = await MainActor.run { reloadedA.items }
        XCTAssertEqual(aItems.count, 1)
        XCTAssertEqual(aItems.first?.state, .attempting)
        _ = cal
    }
}
