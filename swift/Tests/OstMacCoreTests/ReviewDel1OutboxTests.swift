// ReviewDel1OutboxTests.swift — review-del1 D2 regression tests.
//
// New-API coverage for the durable account-scoped outbox: quarantine of
// ownerless items, per-account queue files, claim/ack/failure lifecycle,
// and crash-retry via verify-first. (Old-API bug-catchers live in
// ReviewDel1CompatTests, which also runs against the unfixed tree.)
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewDel1OutboxTests: XCTestCase {
    private func fixedCalendar() -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }

    private func dt(_ day: Int, _ hour: Int, _ minute: Int = 0, _ cal: Calendar) -> Date {
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 9
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        return cal.date(from: comps)!
    }

    private func tempQueuePath(name: String = "scheduled.json") -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ostmac-del1-\(UUID().uuidString)/\(name)").path
    }

    /// Legacy wire shape: no accountID/clientMessageID/state keys.
    private func seedLegacyFile(at path: String, cal: Calendar) {
        let epoch = { (d: Date) in d.timeIntervalSince1970 }
        let json = """
        [{"id":"l1","chatID":"19:c","chatName":"C","text":"old one",\
        "fireAt":\(epoch(dt(24, 9, 0, cal))),"createdAt":\(epoch(dt(24, 8, 0, cal)))}]
        """
        let url = URL(fileURLWithPath: path)
        try! FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! json.write(to: url, atomically: true, encoding: .utf8)
    }

    /// D2: ownerless (legacy) items never enter the live queue — a bound
    /// store quarantines them on load.
    func testLegacyItemsQuarantineOnBoundLoad() async {
        let cal = fixedCalendar()
        let path = tempQueuePath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        // A bound store owns its account's file: legacy ownerless
        // entries found there quarantine on load.
        seedLegacyFile(at: ScheduledSendStore.queuePath(for: "acct-A", siblingOf: path), cal: cal)
        let store = await ScheduledSendStore(path: path, accountID: "acct-A")
        let items = await MainActor.run { store.items }
        let quar = await MainActor.run { store.quarantined }
        XCTAssertTrue(items.isEmpty, "ownerless items must never go live")
        XCTAssertEqual(quar.map(\.id), ["l1"])
        // Claiming for any account finds nothing.
        let claimed = await MainActor.run {
            store.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "acct-A")
        }
        XCTAssertTrue(claimed.isEmpty)
    }

    /// D2: the legacy shared file migrates to quarantine (persisted)
    /// and is removed, exactly once.
    func testLegacyFileMigratesToQuarantine() async {
        let cal = fixedCalendar()
        let dir = (tempQueuePath() as NSString).deletingLastPathComponent
        let legacy = (dir as NSString).appendingPathComponent("shared-legacy.json")
        let owned = (dir as NSString).appendingPathComponent("scheduled.json")
        seedLegacyFile(at: legacy, cal: cal)
        let store = await ScheduledSendStore(path: owned, accountID: "acct-A")
        await MainActor.run { store.drainLegacyFile(at: legacy) }
        let quar = await MainActor.run { store.quarantined }
        XCTAssertEqual(quar.map(\.id), ["l1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy))
        // The quarantine survives a relaunch (durable, reviewable).
        let second = await ScheduledSendStore(path: owned, accountID: "acct-A")
        let secondQuar = await MainActor.run { second.quarantined.map(\.id) }
        XCTAssertEqual(secondQuar, ["l1"])
        // Review discards without ever sending.
        await MainActor.run { second.discardQuarantined(id: "l1") }
        let secondEmpty = await MainActor.run { second.quarantined.isEmpty }
        XCTAssertTrue(secondEmpty)
    }

    /// D2: each account gets its own durable queue file; delivery claims
    /// one account only (pause/switch correctness).
    func testQueuesArePerAccount() async {
        let cal = fixedCalendar()
        let dir = (tempQueuePath() as NSString).deletingLastPathComponent
        let path = (dir as NSString).appendingPathComponent("scheduled.json")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let a = await ScheduledSendStore(path: path, accountID: "acct-A")
        await MainActor.run {
            _ = a.enqueue(chatID: "19:a", chatName: "A", text: "for A",
                          fireAt: dt(24, 9, 0, cal), now: dt(24, 8, 0, cal))
        }
        let b = await ScheduledSendStore(path: path, accountID: "acct-B")
        await MainActor.run {
            _ = b.enqueue(chatID: "19:b", chatName: "B", text: "for B",
                          fireAt: dt(24, 9, 0, cal), now: dt(24, 8, 0, cal))
        }
        let aPath = await MainActor.run { a.path }
        let bPath = await MainActor.run { b.path }
        XCTAssertNotEqual(aPath, bPath)
        // B's claim sees only B's item.
        let bDue = await MainActor.run {
            b.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "acct-B")
        }
        XCTAssertEqual(bDue.map(\.text), ["for B"])
        let aDue = await MainActor.run {
            a.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "acct-A")
        }
        XCTAssertEqual(aDue.map(\.text), ["for A"])
        // A cross-account claim finds nothing.
        let cross = await MainActor.run {
            a.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "acct-B")
        }
        XCTAssertTrue(cross.isEmpty)
    }

    /// D2: claim persists `.attempting` BEFORE dispatch; a relaunch
    /// reclaims it (crash between claim and send retries verify-first
    /// instead of losing or doubling).
    func testAttemptingSurvivesCrashAndRetries() async {
        let cal = fixedCalendar()
        let path = tempQueuePath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let first = await ScheduledSendStore(path: path, accountID: "acct-A")
        await MainActor.run {
            _ = first.enqueue(chatID: "19:a", chatName: "A", text: "fragile",
                              fireAt: dt(24, 9, 0, cal), now: dt(24, 8, 0, cal))
        }
        let claimed = await MainActor.run {
            first.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "acct-A")
        }
        XCTAssertEqual(claimed.count, 1)
        // "Crash": fresh store, same file. The item is still there,
        // still attempting — and claimable again for a verify-first retry.
        let second = await ScheduledSendStore(path: path, accountID: "acct-A")
        let states = await MainActor.run { second.items.map(\.state) }
        XCTAssertEqual(states, [.attempting])
        let retry = await MainActor.run {
            second.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "acct-A")
        }
        XCTAssertEqual(retry.map(\.text), ["fragile"])
        XCTAssertEqual(retry.first?.attempts, 2)
    }

    /// D2: ack removes (memory + disk); failure parks for the user and
    /// never auto-fires again.
    func testAcknowledgeRemovesAndFailureParks() async {
        let cal = fixedCalendar()
        let path = tempQueuePath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let store = await ScheduledSendStore(path: path, accountID: "acct-A")
        await MainActor.run {
            _ = store.enqueue(chatID: "19:a", chatName: "A", text: "ok",
                              fireAt: dt(24, 9, 0, cal), now: dt(24, 8, 0, cal))
            _ = store.enqueue(chatID: "19:a", chatName: "A", text: "bad",
                              fireAt: dt(24, 9, 5, cal), now: dt(24, 8, 0, cal))
        }
        let due = await MainActor.run {
            store.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "acct-A")
        }
        XCTAssertEqual(due.count, 2)
        await MainActor.run { store.acknowledge(id: due[0].id) }
        await MainActor.run { store.noteFailure(id: due[1].id, message: "net down") }
        let remaining = await MainActor.run { store.items }
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.state, .needsAttention)
        XCTAssertEqual(remaining.first?.lastError, "net down")
        // Never auto-fires afterwards…
        let refire = await MainActor.run {
            store.claimForDelivery(now: dt(24, 11, 0, cal), accountID: "acct-A")
        }
        XCTAssertTrue(refire.isEmpty)
        // …but stays cancellable.
        await MainActor.run { store.cancel(id: due[1].id) }
        let itemsEmpty = await MainActor.run { store.items.isEmpty }
        XCTAssertTrue(itemsEmpty)
        // Acked item stays gone across relaunch (no dup send).
        let reloaded = await ScheduledSendStore(path: path, accountID: "acct-A")
        let reloadedEmpty = await MainActor.run { reloaded.items.isEmpty }
        XCTAssertTrue(reloadedEmpty)
    }

    /// D2: the stable client id stamped at enqueue survives a relaunch
    /// unchanged (every attempt and every retry reuses it).
    func testClientIDStableAcrossRelaunch() async {
        let path = tempQueuePath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let now = Date()
        let first = await ScheduledSendStore(path: path, accountID: "acct-A")
        let item = await MainActor.run {
            first.enqueue(chatID: "19:a", chatName: "A", text: "hi",
                          fireAt: now.addingTimeInterval(3600), now: now)
        }
        XCTAssertNotNil(item)
        XCTAssertFalse(item?.clientMessageID.isEmpty ?? true)
        XCTAssertEqual(item?.accountID, "acct-A")
        let second = await ScheduledSendStore(path: path, accountID: "acct-A")
        let pending = await MainActor.run { second.pending(for: "19:a") }
        XCTAssertEqual(pending.first?.clientMessageID, item?.clientMessageID)
    }

    /// D2/D3: the process-wide gauge lease is FIFO and re-usable —
    /// serial holders never overlap, and the lease frees afterwards.
    func testUploadGateSerializesHolders() async {
        let events = LockedBox<[(Int, String)]>([])
        func holder(_ n: Int) async {
            guard let lease = try? await UploadGate.shared.acquire() else { return }
            events.mutate { $0.append((n, "in")) }
            try? await Task.sleep(nanoseconds: 50_000_000)
            events.mutate { $0.append((n, "out")) }
            UploadGate.shared.release(lease)
        }
        await withTaskGroup(of: Void.self) { group in
            for n in 0..<5 { group.addTask { await holder(n) } }
            await group.waitForAll()
        }
        let got = events.value
        XCTAssertEqual(got.count, 10)
        // Every "in" is immediately followed by its own "out": no
        // interleaving (which would read another upload's gauge).
        for i in stride(from: 0, to: got.count, by: 2) {
            XCTAssertEqual(got[i].1, "in")
            XCTAssertEqual(got[i + 1].0, got[i].0)
            XCTAssertEqual(got[i + 1].1, "out")
        }
        // Lease freed: an immediate acquire succeeds.
        if let lease = try? await UploadGate.shared.acquire() {
            UploadGate.shared.release(lease)
        } else {
            XCTFail("freed lease must grant immediately")
        }
    }
}
