// MsgS8cTests.swift — lane msg-s8c (message.md Part 1 §8 rows 7-12).
// Regression tests using ONLY pre-existing APIs, so they compile and
// run pre-fix (failing) and post-fix (passing).
import Foundation
import XCTest

@testable import OstMacCore

private struct S8Boom: Error {}

@MainActor
final class MsgS8cTests: XCTestCase {
    func tmpURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("s8c-\(name)-\(UInt32.random(in: 0 ... .max)).omar")
    }

    private func makeMsg(_ id: String, content: String = "fixture body") -> ChatMessage {
        ChatMessage(id: id, sender: "Pat", timestamp: "2020-01-01T00:00:00Z", content: content)
    }

    private func headerV1(frameCount: UInt32) -> Data {
        var h = Data()
        h.append(ArchiveStore.magic)
        ArchiveIO.putU16(1, into: &h)
        ArchiveIO.putU32(frameCount, into: &h)
        return h
    }

    private func frame(codec: UInt32, comp: Data, uncompLen: UInt32) -> Data {
        var f = Data()
        ArchiveIO.putU32(codec, into: &f)
        ArchiveIO.putU32(UInt32(comp.count), into: &f)
        ArchiveIO.putU32(uncompLen, into: &f)
        f.append(comp)
        return f
    }

    // MARK: - H8 decode

    func testDecodeRejectsNegativeSize() throws {
        // Pre-fix this traps in Data(count:) and crashes the runner;
        // fixed code reports corruption.
        XCTAssertThrowsError(try ArchiveCodec.decode(Data([0x01]), codec: .lzbitmap, expectedSize: -1)) { e in
            guard case ArchiveCodecError.corruptFrame = e else {
                return XCTFail("expected .corruptFrame, got \(e)")
            }
        }
    }

    func testDecodeEmptyClaimOverNonemptyRejected() throws {
        XCTAssertThrowsError(
            try ArchiveCodec.decode(Data([0x01, 0x02]), codec: .lzbitmap, expectedSize: 0)) { e in
            guard case ArchiveCodecError.corruptFrame = e else {
                return XCTFail("expected .corruptFrame, got \(e)")
            }
        }
        XCTAssertEqual(try ArchiveCodec.decode(Data(), codec: .lzbitmap, expectedSize: 0), Data())
    }

    func testDecodeOverlongStreamRejected() throws {
        // A stream encoding MORE than claimed: pre-fix the buffer API
        // silently truncates it into the exactly-sized destination and
        // the decode "succeeds". The spare-byte destination exposes it.
        let long = Data(String(repeating: "z", count: 200).utf8)
        let payload = try ArchiveCodec.encode(long, codec: .lzbitmap)
        XCTAssertGreaterThan(long.count, 32)
        XCTAssertThrowsError(
            try ArchiveCodec.decode(payload, codec: .lzbitmap, expectedSize: 32)) { e in
            guard case ArchiveCodecError.corruptFrame = e else {
                return XCTFail("expected .corruptFrame, got \(e)")
            }
        }
        // The exact claim still round-trips.
        let plain = Data("stream termination matters".utf8)
        let clean = try ArchiveCodec.decode(
            try ArchiveCodec.encode(plain, codec: .lzbitmap), codec: .lzbitmap, expectedSize: plain.count)
        XCTAssertEqual(clean, plain)
    }

    // MARK: - H7 tail capacity

    func testForEachTailGrowthRejected() throws {
        // Four newline-free frames: the unterminated tail grows past
        // maxLineBytes without any newline ever firing the segment
        // check. Pre-fix this escapes as .truncated, not .corrupt.
        let url = tmpURL("tailgrowth")
        defer { try? FileManager.default.removeItem(at: url) }
        var data = headerV1(frameCount: 4)
        let chunk = try ArchiveCodec.encode(Data(repeating: 0x41, count: 64), codec: .lzbitmap)
        for _ in 0 ..< 4 {
            data.append(frame(codec: ArchiveCodecID.lzbitmap.rawValue, comp: chunk, uncompLen: 64))
        }
        try data.write(to: url)
        XCTAssertThrowsError(
            try ArchiveStore.load(from: url, limits: ArchiveLimits(maxLineBytes: 100))) { e in
            guard case ArchiveStoreError.corrupt = e else {
                return XCTFail("expected .corrupt size rejection, got \(e)")
            }
        }
    }

    // MARK: - M11 forEach

    func testVisitorErrorsPropagateUnwrapped() throws {
        let url = tmpURL("visitor")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export([makeMsg("1")], to: url)
        XCTAssertThrowsError(try ArchiveStore.forEachMessage(from: url) { _ in throw S8Boom() }) { e in
            XCTAssertTrue(e is S8Boom, "visitor error disguised as \(e)")
        }
    }

    func testCanonicalDataIsFlagSensitive() throws {
        // Host-side flags ride the export lines but the wire DTO drops
        // them: pre-fix these two fingerprints are equal.
        let plain = makeMsg("1")
        var flagged = makeMsg("1")
        flagged.isOwn = true
        flagged.edited = true
        flagged.deleted = true
        XCTAssertNotEqual(
            try ArchiveStore.canonicalData([plain]),
            try ArchiveStore.canonicalData([flagged]))
    }

    func testCanonicalRoundTripKeepsHostFlags() throws {
        var m = makeMsg("1")
        m.isOwn = true
        m.edited = true
        let url = tmpURL("flags")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export([m], to: url)
        let (back, _) = try ArchiveStore.load(from: url)
        XCTAssertEqual(back.count, 1)
        XCTAssertTrue(back[0].isOwn && back[0].edited)
        XCTAssertEqual(
            try ArchiveStore.canonicalData(back), try ArchiveStore.canonicalData([m]))
    }

    func testSelectWinnerBaselineThenFastest() throws {
        // The ship-default rule, pinned: both gates test against the
        // BASELINE (equal-or-better ratio AND measurably ≥10% faster),
        // then the fastest eligible challenger wins. With only two
        // eligible codecs the winner's identity can't differ by order,
        // so this pins the rule's observable outcomes; the order fix
        // itself (threshold references `baseline`, never the running
        // winner) is verified by inspection — see REPORT.md.
        let base = ArchiveCodec.CodecSample(codec: .lzbitmap, ratio: 1.0, mbPerSec: 100)
        let faster = ArchiveCodec.CodecSample(codec: .lzraven, ratio: 0.9, mbPerSec: 115)
        let marginal = ArchiveCodec.CodecSample(codec: .lzraven, ratio: 0.9, mbPerSec: 105)
        let worseRatio = ArchiveCodec.CodecSample(codec: .lzraven, ratio: 1.1, mbPerSec: 300)
        let reserved = ArchiveCodec.CodecSample(codec: .lzmesh, ratio: 0.5, mbPerSec: 999)
        // Measurably faster at equal-or-better ratio wins, either order.
        XCTAssertEqual(
            ArchiveCodec.selectWinner(baseline: base, challengers: [faster, marginal]), .lzraven)
        XCTAssertEqual(
            ArchiveCodec.selectWinner(baseline: base, challengers: [marginal, faster]), .lzraven)
        // Under 10% faster, worse ratio, or reserved slot: baseline holds.
        XCTAssertEqual(
            ArchiveCodec.selectWinner(baseline: base, challengers: [marginal]), .lzbitmap)
        XCTAssertEqual(
            ArchiveCodec.selectWinner(baseline: base, challengers: [worseRatio]), .lzbitmap)
        XCTAssertEqual(
            ArchiveCodec.selectWinner(baseline: base, challengers: [reserved]), .lzbitmap)
    }

    func testExportEmptyCodecKnown() throws {
        let url = tmpURL("emptyexport")
        defer { try? FileManager.default.removeItem(at: url) }
        let stats = try ArchiveStore.export([], to: url)
        XCTAssertEqual(stats.codec, .lzbitmap)
    }

    func testNegativeLimitsRejected() throws {
        let url = tmpURL("limits")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export([makeMsg("1")], to: url)
        XCTAssertThrowsError(
            try ArchiveStore.load(from: url, limits: ArchiveLimits(maxLineBytes: -5))) { e in
            guard case ArchiveStoreError.io = e else {
                return XCTFail("expected .io invalid-limits, got \(e)")
            }
        }
    }

    // MARK: - M9 tags

    func testNormalizeUnifiesMatcher() {
        // The stored set arrives unnormalized; the mention is padded
        // and cased. One normalization must bridge both sides.
        XCTAssertTrue(CatchUpTags.mentionsTag(
            [Mention(id: "0", mri: nil, mentionType: "tag", displayName: "  @SOCIAL\n")],
            ownerTags: [" Social "]))
    }

    func testFutureCacheStampMisses() {
        let defaults = MemoryDefaults()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        CatchUpTags.store(["designers"], userID: "u9", defaults: defaults, now: t)
        XCTAssertNil(
            CatchUpTags.cached(userID: "u9", defaults: defaults, now: t.addingTimeInterval(-3600)),
            "a future-dated stamp must not read as fresh")
        XCTAssertEqual(
            CatchUpTags.cached(userID: "u9", defaults: defaults, now: t.addingTimeInterval(3600)),
            ["designers"])
    }

    func testLoadPersistsNormalized() {
        let defaults = MemoryDefaults()
        let result = CatchUpTags.load(userID: "u9", defaults: defaults, fetch: { [" Social ", "ONCALL"] })
        XCTAssertEqual(try? result.get(), ["social", "oncall"])
        XCTAssertEqual(CatchUpTags.cached(userID: "u9", defaults: defaults), ["social", "oncall"])
    }

    // MARK: - M10 noise + transcript

    func testGifOnlyURLIsNoise() {
        // A bare GIF link matches gifHost AND fileOrLink (any https URL
        // is a link cue): pre-fix the work-cue rescue fires and the
        // message is never noise.
        XCTAssertEqual(
            CatchUpNoise.reason(text: "https://tenor.com/view/funny-cat-12345"),
            .emojiOnly)
    }

    func testGifWithWorkTextStaysSignal() {
        XCTAssertNil(CatchUpNoise.reason(text: "blocked on the deploy https://tenor.com/view/x"))
        XCTAssertNil(CatchUpNoise.reason(text: "Thanks! The deploy is blocked on the migration"))
    }

    func testTranscriptDropsDeleted() {
        var gone = makeMsg("gone", content: "this message was deleted")
        gone.deleted = true
        let kept = makeMsg("kept", content: "still here")
        let t = CatchUp.cappedTranscript(from: [gone, kept])
        XCTAssertFalse(t.text.contains("was deleted"), "deleted tombstone reached the model input")
        XCTAssertTrue(t.text.contains("still here"))
        XCTAssertFalse(t.truncated)
    }

    func testTranscriptNonLatinAndEdited() {
        var m = makeMsg("1", content: "日本語テスト 🎉 مرحبا")
        m.edited = true
        let t = CatchUp.cappedTranscript(from: [m])
        XCTAssertTrue(t.text.contains("日本語テスト 🎉 مرحبا"), "non-Latin text must survive normalization")
        XCTAssertFalse(t.truncated)
        // A correction lands in the input (not a stale original).
        let fixed = makeMsg("1", content: "corrected body")
        XCTAssertTrue(CatchUp.cappedTranscript(from: [fixed]).text.contains("corrected body"))
    }

    func testDigestCacheFlagFlipMisses() {
        var cache = ThreadSummaryCache()
        let m = makeMsg("1")
        cache.store(chatID: "c", messages: [m], text: "summary")
        XCTAssertEqual(cache.lookup(chatID: "c", messages: [m]), "summary")
        // Same id/sender/content, only the flag flips: must miss.
        var deleted = makeMsg("1")
        deleted.deleted = true
        XCTAssertNil(cache.lookup(chatID: "c", messages: [deleted]))
        var edited = makeMsg("1")
        edited.edited = true
        XCTAssertNil(cache.lookup(chatID: "c", messages: [edited]))
    }

    func testRunCancelledBeforeStart() async {
        let ran = BEFlag2()
        do {
            try await withThrowingTaskGroup(of: Int.self) { group in
                group.cancelAll()
                group.addTask {
                    try await BlockingExecutor.run {
                        ran.set()
                        return 1
                    }
                }
                _ = try await group.next()
            }
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected: an already-cancelled caller never starts the op.
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertFalse(ran.value, "cancelled run started its op")
    }

    func testExecutorFIFOOrder() async {
        // Two threads, both parked: queued jobs must run head-first.
        let exec = BlockingExecutor(name: "test.s8c.fifo", width: 2, backgroundWidth: 1)
        let gate = S8Gate()
        let order = S8Order()
        // Park both threads: one in the background gate, one in the
        // interactive gate.
        Task.detached(executorPreference: exec, priority: .utility) { gate.wait() }
        Task.detached(executorPreference: exec, priority: .userInitiated) { gate.wait() }
        let parked = await TestWait.until(interval: 0.005) { gate.waiters == 2 }
        XCTAssertTrue(parked, "threads never parked")
        for i in 0 ..< 3 {
            Task.detached(executorPreference: exec, priority: .userInitiated) { order.mark(i) }
        }
        // Free one thread: it must take job 0 first.
        gate.openOne()
        let sawFirst = await TestWait.until(interval: 0.005) { order.count >= 1 }
        XCTAssertTrue(sawFirst, "first queued job never ran")
        gate.openOne()
        let sawAll = await TestWait.until(interval: 0.005) { order.count >= 3 }
        XCTAssertTrue(sawAll, "queued jobs never drained")
        XCTAssertEqual(order.values, [0, 1, 2])
    }
}

// MARK: - Local helpers (this lane only)

private final class BEFlag2: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
    func set() { lock.lock(); v = true; lock.unlock() }
}

private final class S8Gate: @unchecked Sendable {
    private let sem = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var n = 0
    var waiters: Int { lock.lock(); defer { lock.unlock() }; return n }
    func wait() {
        lock.lock(); n += 1; lock.unlock()
        sem.wait()
    }
    func openOne() { sem.signal() }
}

private final class S8Order: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [Int] = []
    var count: Int { lock.lock(); defer { lock.unlock() }; return v.count }
    var values: [Int] { lock.lock(); defer { lock.unlock() }; return v }
    func mark(_ i: Int) { lock.lock(); v.append(i); lock.unlock() }
}
