// MsgS8cNewAPITests.swift — lane msg-s8c. Tests for NEW APIs introduced
// by the lane (no pre-fix equivalent); post-fix only.
import Foundation
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS8cNewAPITests: XCTestCase {
    func tmpURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("s8c2-\(name)-\(UInt32.random(in: 0 ... .max)).omar")
    }

    private func makeMsg(_ id: String) -> ChatMessage {
        ChatMessage(id: id, sender: "Pat", timestamp: "2020-01-01T00:00:00Z", content: "body \(id)")
    }

    // MARK: - H8 checksum + v2

    func testCRC32KnownVector() {
        // IEEE check value for "123456789".
        XCTAssertEqual(ArchiveCodec.crc32(Data("123456789".utf8)), 0xCBF4_3926)
    }

    func testV1FileStillLoads() throws {
        // A pre-v2 file (no trailer) written by hand must still import.
        let url = tmpURL("v1")
        defer { try? FileManager.default.removeItem(at: url) }
        let line = try ArchiveStore.canonicalJSON(makeMsg("1")) + Data([0x0A])
        let comp = try ArchiveCodec.encode(line, codec: .lzbitmap)
        var data = Data()
        data.append(ArchiveStore.magic)
        ArchiveIO.putU16(1, into: &data)
        ArchiveIO.putU32(1, into: &data)
        ArchiveIO.putU32(ArchiveCodecID.lzbitmap.rawValue, into: &data)
        ArchiveIO.putU32(UInt32(comp.count), into: &data)
        ArchiveIO.putU32(UInt32(line.count), into: &data)
        data.append(comp)
        try data.write(to: url)
        let (back, stats) = try ArchiveStore.load(from: url)
        XCTAssertEqual(back.map(\.id), ["1"])
        XCTAssertEqual(stats.codec, .lzbitmap)
    }

    func testV2ChecksumMismatchRejected() throws {
        // Export, then corrupt ONLY the 4-byte trailer: decode succeeds,
        // so only the checksum gate can fire.
        let url = tmpURL("crc")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export((0 ..< 5).map { makeMsg("\($0)") }, to: url)
        var data = try Data(contentsOf: url)
        XCTAssertGreaterThan(data.count, ArchiveStore.headerSize + ArchiveStore.frameTrailerSize)
        data[data.count - 1] ^= 0xFF
        try data.write(to: url)
        XCTAssertThrowsError(try ArchiveStore.load(from: url)) { e in
            guard case ArchiveStoreError.corrupt = e else {
                return XCTFail("expected .corrupt checksum rejection, got \(e)")
            }
        }
        // Untouched file loads with its codec evidenced.
        let url2 = tmpURL("crc-ok")
        defer { try? FileManager.default.removeItem(at: url2) }
        try ArchiveStore.export((0 ..< 5).map { makeMsg("\($0)") }, to: url2)
        let (_, stats) = try ArchiveStore.load(from: url2)
        XCTAssertEqual(stats.codec, .lzbitmap)
    }

    func testMixedCodecsReportUnknown() throws {
        guard ArchiveCodec.isAvailable(.lzraven) else { return }
        let url = tmpURL("mixed")
        defer { try? FileManager.default.removeItem(at: url) }
        let line = try ArchiveStore.canonicalJSON(makeMsg("1")) + Data([0x0A])
        let c1 = try ArchiveCodec.encode(line, codec: .lzbitmap)
        let c2 = try ArchiveCodec.encode(line, codec: .lzraven)
        var data = Data()
        data.append(ArchiveStore.magic)
        ArchiveIO.putU16(ArchiveStore.version, into: &data)
        ArchiveIO.putU32(2, into: &data)
        for (comp, plain, codec) in [
            (c1, line, ArchiveCodecID.lzbitmap), (c2, line, ArchiveCodecID.lzraven),
        ] as [(Data, Data, ArchiveCodecID)] {
            ArchiveIO.putU32(codec.rawValue, into: &data)
            ArchiveIO.putU32(UInt32(comp.count), into: &data)
            ArchiveIO.putU32(UInt32(plain.count), into: &data)
            data.append(comp)
            ArchiveIO.putU32(ArchiveCodec.crc32(plain), into: &data)
        }
        try data.write(to: url)
        let (back, stats) = try ArchiveStore.load(from: url)
        XCTAssertEqual(back.count, 2)
        XCTAssertNil(stats.codec, "mixed codecs must not report the first as the file's codec")
    }

    func testExportOversizedLineRejected() throws {
        // A single line past the default import line limit must fail at
        // export, not produce an unloadable file.
        let url = tmpURL("bigline")
        defer { try? FileManager.default.removeItem(at: url) }
        let big = ChatMessage(
            id: "big", sender: "Pat", timestamp: "2020-01-01T00:00:00Z",
            content: String(repeating: "x", count: Int(ArchiveLimits.default.maxLineBytes) + 1))
        XCTAssertThrowsError(try ArchiveStore.export([big], to: url)) { e in
            guard case ArchiveStoreError.io = e else {
                return XCTFail("expected .io compat rejection, got \(e)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "failed export must leave no destination behind")
    }

    // MARK: - M11 codec evidence

    func testEmptyLoadCodecUnknown() throws {
        let url = tmpURL("emptycodec")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export([], to: url)
        let (_, stats) = try ArchiveStore.load(from: url)
        XCTAssertNil(stats.codec, "an empty file carries no codec evidence")
    }

    // MARK: - M9 identity

    func testTagRecordsKeepCrossTeamIdentity() {
        let routes: [String: String] = [
            "/me/joinedTeams?$select=id": #"{"value":[{"id":"t1"},{"id":"t2"}]}"#,
            "/teams/t1/tags": #"{"value":[{"id":"g1","displayName":" Social "}]}"#,
            "/teams/t1/tags/g1/members": #"{"value":[{"userId":"u-1"}]}"#,
            "/teams/t2/tags": #"{"value":[{"id":"g9","displayName":"social"}]}"#,
            "/teams/t2/tags/g9/members": #"{"value":[{"userId":"u-1"}]}"#,
        ]
        let records = CatchUpTags.ownerTagRecords(userID: "u-1") { path in
            guard let body = routes[path] else { throw S8StubError.missing }
            return Data(body.utf8)
        }
        // Two teams' same-named tags stay two records (no conflation);
        // the name projection collapses to one normalized name.
        XCTAssertEqual(records?.count, 2)
        XCTAssertEqual(Set(records?.map(\.teamID) ?? []), ["t1", "t2"])
        XCTAssertEqual(
            CatchUpTags.ownerTagNames(userID: "u-1") { path in
                guard let body = routes[path] else { throw S8StubError.missing }
                return Data(body.utf8)
            }, ["social"])
    }

    // MARK: - M10 equivalence

    func testCapTailLinesEquivalence() {
        let fixtures: [[String]] = [
            [],
            [""],
            ["only"],
            ["a", "b", "c"],
            ["", "", ""],
            ["line with trailing space ", "next"],
            ["emoji 🎉 test", "日本語", "مرحبا", "plain"],
            [String(repeating: "x", count: 500), "tail"],
            ["head", String(repeating: "y", count: 500)],
            (0 ..< 50).map { "line \($0) with some words to fill space" },
            ["", "nonempty after empty", ""],
        ]
        for lines in fixtures {
            for limit in [0, 1, 2, 3, 5, 7, 11, 64, 500, 10_000] {
                let joined = lines.joined(separator: "\n")
                let a = CatchUp.capTail(joined, limit: limit)
                let b = CatchUp.capTailLines(lines, limit: limit)
                XCTAssertEqual(b.text, a.text, "lines=\(lines.prefix(3))… limit=\(limit)")
                XCTAssertEqual(b.truncated, a.truncated, "lines=\(lines.prefix(3))… limit=\(limit)")
            }
        }
    }

    // MARK: - M12 lifetime

    func testJobQueueFIFOAndCompaction() {
        var q = BlockingExecutor.JobQueue<Int>()
        XCTAssertTrue(q.isEmpty)
        for i in 0 ..< 500 { q.enqueue(i) }
        XCTAssertEqual(q.count, 500)
        for i in 0 ..< 500 {
            XCTAssertEqual(q.dequeue(), i, "FIFO violated at \(i)")
        }
        XCTAssertTrue(q.isEmpty)
        XCTAssertNil(q.dequeue())
    }

    func testShutdownDrainsAndReleases() async {
        var exec: BlockingExecutor? = BlockingExecutor(name: "test.s8c.life", width: 2, backgroundWidth: 1)
        weak var weakExec = exec
        let done = S8Count()
        let t1 = Task.detached(executorPreference: exec!, priority: .utility) { done.bump() }
        let t2 = Task.detached(executorPreference: exec!, priority: .userInitiated) { done.bump() }
        await t1.value
        await t2.value
        XCTAssertEqual(done.count, 2)
        exec?.shutdown()
        let drained = await TestWait.until(interval: 0.01) { exec?.threadCount == 0 }
        XCTAssertTrue(drained, "workers never exited after shutdown")
        exec = nil
        XCTAssertNil(weakExec, "executor leaked: worker threads still retain it")
    }

    func testNestedBridgeUnderSaturation() async {
        // Background cap saturated AND one interactive thread parked;
        // a nested bridge on the remaining thread still completes.
        let exec = BlockingExecutor(name: "test.s8c.nest", width: 3, backgroundWidth: 1)
        defer { exec.shutdown() }
        let bgGate = S8Gate2()
        let innerDone = S8Flag()
        Task.detached(executorPreference: exec, priority: .utility) { bgGate.wait() }
        let bgParked = await TestWait.until(interval: 0.005) { bgGate.waiters == 1 }
        XCTAssertTrue(bgParked, "background thread never parked")
        let outer = Task.detached(executorPreference: exec, priority: .userInitiated) { () -> Bool in
            let inner = Task.detached(executorPreference: exec, priority: .userInitiated) { () -> Bool in
                innerDone.set()
                return true
            }
            return await inner.value
        }
        let nested = await outer.value
        XCTAssertTrue(nested, "nested bridge deadlocked under saturation")
        XCTAssertTrue(innerDone.value)
        bgGate.open()
    }
}

private enum S8StubError: Error { case missing }

private final class S8Count: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    func bump() { lock.lock(); n += 1; lock.unlock() }
}

private final class S8Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
    func set() { lock.lock(); v = true; lock.unlock() }
}

private final class S8Gate2: @unchecked Sendable {
    private let sem = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var n = 0
    var waiters: Int { lock.lock(); defer { lock.unlock() }; return n }
    func wait() {
        lock.lock(); n += 1; lock.unlock()
        sem.wait()
    }
    func open() { sem.signal() }
}
