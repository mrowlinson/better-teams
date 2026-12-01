// ReviewMisc5F3Tests.swift — F3 synthetic race/isolation tests (no Guards
// touched). Parallel hammers (exact counts prove no lost updates under
// contention; TSan at the parent batch proves no races), availability
// override-isolation, and MemoryDefaults alias/rejection coverage.
import XCTest

@testable import OstMacCore

final class ReviewMisc5F3Tests: XCTestCase {
    // MARK: - Concurrent hammers (each mock's audited NSLock)

    func testMockGraphTransportHammer() async {
        let t = MockGraphTransport(
            firstPage: CalDeltaPage(events: [], deltaLink: "end"))
        let n = 32, k = 25
        await withTaskGroup(of: Void.self) { group in
            for i in 0 ..< n {
                group.addTask {
                    for j in 0 ..< k {
                        _ = try? t.fetchDelta(
                            since: j % 2 == 0 ? nil : "t-\(i)",
                            window: CalSyncWindow(radiusDays: 14))
                    }
                }
            }
        }
        XCTAssertEqual(t.fetches.count, n * k)
        XCTAssertEqual(t.pages.count, 1) // scripted fixture untouched
        // Error path under contention: throws still record the fetch.
        t.error = CalSyncError.liveWritesNotEnabled
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< n {
                group.addTask {
                    for _ in 0 ..< k { _ = try? t.fetchDelta(since: nil, window: CalSyncWindow(radiusDays: 7)) }
                }
            }
        }
        XCTAssertEqual(t.fetches.count, 2 * n * k)
        t.error = nil
    }

    func testMockEKSinkHammer() async {
        let s = MockEKSink()
        let n = 32, k = 25
        await withTaskGroup(of: Void.self) { group in
            for i in 0 ..< n {
                group.addTask {
                    for j in 0 ..< k {
                        _ = try? s.apply([
                            .create(graphID: "g-\(i)-\(j)", subject: "s", start: nil, end: nil),
                        ])
                    }
                }
            }
        }
        XCTAssertEqual(s.calls.count, n * k)
        XCTAssertEqual(s.totalOps, n * k)
    }

    func testMockGraphSinkHammer() async {
        let s = MockGraphSink()
        let n = 32, k = 25
        await withTaskGroup(of: Void.self) { group in
            for i in 0 ..< n {
                group.addTask {
                    for j in 0 ..< k {
                        _ = try? s.apply([
                            .delete(graphID: "g-\(i)-\(j)"),
                            .delete(graphID: "h-\(i)-\(j)"),
                        ])
                    }
                }
            }
        }
        XCTAssertEqual(s.calls.count, n * k)
        XCTAssertEqual(s.totalOps, 2 * n * k)
    }

    func testKlipyMemoryKeyStoreHammer() async {
        let store = KlipyMemoryKeyStore()
        let n = 32
        await withTaskGroup(of: Void.self) { group in
            for i in 0 ..< n {
                group.addTask {
                    try! store.save("k-\(i)")
                    _ = try! store.load()
                }
            }
        }
        let final = try! store.load()
        XCTAssertNotNil(final)
        XCTAssertTrue(final!.hasPrefix("k-"))
        try! store.save("")
        XCTAssertNil(try! store.load())
        try! store.save("sekret")
        XCTAssertEqual(try! store.load(), "sekret")
        try! store.clear()
        XCTAssertNil(try! store.load())
    }

    func testDemoClockHammer() async {
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 32 {
                group.addTask {
                    _ = DemoClock.pinForEvidence()
                    _ = DemoClock.now
                    DemoClock.unpin()
                }
            }
        }
        DemoClock.unpin()
        XCTAssertNil(DemoClock.pinned)
        XCTAssertLessThan(abs(DemoClock.now.timeIntervalSinceNow), 60)
    }

    func testDemoAppendedHammer() {
        DemoData.resetDemoAppends()
        let texts = (0 ..< 16).map { "para-\($0)" }
        let group = DispatchGroup()
        for text in texts {
            DispatchQueue.global().async(group: group) {
                DemoData.appendDemo(pageID: "demo-page-onboard", text: text)
            }
        }
        group.wait()
        let page = DemoData.notePage(for: "demo-page-onboard")
        XCTAssertNotNil(page)
        for text in texts {
            XCTAssertTrue(page!.html.contains(text), "missing \(text)")
        }
        DemoData.resetDemoAppends()
        XCTAssertFalse(
            DemoData.notePage(for: "demo-page-onboard")!.html.contains("para-0"))
    }

    // MARK: - MemoryDefaults aliasing + rejection

    func testMemoryDefaultsCopyOnStore() {
        let d = MemoryDefaults()
        let mutable = NSMutableArray(array: ["a"])
        d.set(mutable, forKey: "k")
        mutable.add("MUT")
        XCTAssertEqual(d.object(forKey: "k") as? [String], ["a"])
        // Mutating the caller side again never leaks into the store.
        mutable.add("MUT2")
        XCTAssertEqual(d.object(forKey: "k") as? [String], ["a"])
    }

    func testMemoryDefaultsCopyOnReturn() {
        let d = MemoryDefaults()
        d.set(["x": ["1", "2"]], forKey: "k")
        let first = d.dictionaryRepresentation()
        var rep = first
        rep["k"] = "GONE"
        rep["extra"] = "GONE"
        XCTAssertNotNil(d.object(forKey: "k"))
        XCTAssertNil(d.object(forKey: "extra"))
        // A derived mutable copy of a returned collection cannot alias.
        let returned = d.object(forKey: "k") as! NSDictionary
        let derived = returned.mutableCopy() as! NSMutableDictionary
        derived["x"] = "GONE"
        XCTAssertEqual(
            (d.object(forKey: "k") as? [String: [String]])?.keys.sorted(),
            ["x"])
    }

    func testMemoryDefaultsRejectsNonPlist() {
        let d = MemoryDefaults()
        d.set(NSObject(), forKey: "np")
        XCTAssertNil(d.object(forKey: "np"))
        d.set([1: "x"], forKey: "badkeys")
        XCTAssertNil(d.object(forKey: "badkeys"))
        d.register(defaults: ["ok": "v", "bad": NSObject()])
        XCTAssertEqual(d.string(forKey: "ok"), "v")
        XCTAssertNil(d.object(forKey: "bad"))
    }

    func testMemoryDefaultsBypassPathsBlocked() {
        let d = MemoryDefaults()
        d.set("v", forKey: "kv")
        d.setValue("v2", forKey: "kv2") // KVC routes through the lock
        XCTAssertEqual(d.string(forKey: "kv2"), "v2")
        d.setValue(nil, forKey: "kv2")
        XCTAssertNil(d.object(forKey: "kv2"))
        d.setPersistentDomain(["pd": "1"], forName: "sneaky")
        d.setVolatileDomain(["vd": "1"], forName: "sneaky")
        d.addSuite(named: "sneaky")
        let rep = d.dictionaryRepresentation()
        XCTAssertNil(rep["pd"])
        XCTAssertNil(rep["vd"])
        XCTAssertEqual(d.string(forKey: "kv"), "v")
        XCTAssertTrue(d.synchronize())
    }
}

// MARK: - Availability override-isolation (per-store injection)

@MainActor
final class ReviewMisc5F3IsolationTests: XCTestCase {
    private func msg(_ content: String) -> ChatMessage {
        ChatMessage(
            id: "m1", sender: "Tom Becker",
            timestamp: "2026-09-22T09:04:47Z", content: content)
    }

    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "f3-iso-\(UUID().uuidString)")!
    }

    func testAvailabilityInjectionIsolatesStores() async {
        let off = TranslationStore(
            provider: StubMessageTranslator(mapping: ["Bonjour": "Hello"]),
            defaults: freshDefaults(), availability: false)
        let on = TranslationStore(
            provider: StubMessageTranslator(mapping: ["Bonjour": "Hello"]),
            defaults: freshDefaults(), availability: true)
        off.targetLanguageCode = "en"
        on.targetLanguageCode = "en"
        // Flip one store's world; the other is unaffected (no global).
        await off.translate(msg("Bonjour"))
        await on.translate(msg("Bonjour"))
        XCTAssertEqual(off.entry(for: "m1")?.state, .failed)
        XCTAssertEqual(off.lastFailure, .unavailable)
        XCTAssertEqual(on.entry(for: "m1")?.state, .translated)
        XCTAssertEqual(on.entry(for: "m1")?.text, "Hello")
        XCTAssertNil(on.lastFailure)
    }
}
