// ArchiveCorruptionTests.swift — review-del4 D11: invalid archive sizes must
// be rejected before allocation, and trailing bytes must not be silently
// accepted. Uses only the pre-existing API so these run pre-fix (failing)
// and post-fix (passing).
import Foundation
import XCTest

@testable import OstMacCore

@MainActor
final class ArchiveCorruptionTests: XCTestCase {
    func tmpURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("del4-\(name)-\(UInt32.random(in: 0 ... .max)).omar")
    }

    private func makeMsg(_ id: String, content: String = "x") -> ChatMessage {
        ChatMessage(id: id, sender: "Pat", timestamp: "2020-01-01T00:00:00Z", content: content)
    }

    private func header(frameCount: UInt32) -> Data {
        var h = Data()
        h.append(ArchiveStore.magic)
        // Pinned v1: these fixtures prove the no-checksum reader path
        // keeps rejecting bad sizes and trailing bytes. v2 coverage
        // (trailer present) lives in the msg-s8c regression tests.
        ArchiveIO.putU16(1, into: &h)
        ArchiveIO.putU32(frameCount, into: &h)
        return h
    }

    private func frameHeader(codec: UInt32, compLen: UInt32, uncompLen: UInt32) -> Data {
        var f = Data()
        ArchiveIO.putU32(codec, into: &f)
        ArchiveIO.putU32(compLen, into: &f)
        ArchiveIO.putU32(uncompLen, into: &f)
        return f
    }

    func testTrailingBytesRejected() throws {
        let url = tmpURL("trailing")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export((0 ..< 10).map { makeMsg("\($0)") }, to: url)
        var data = try Data(contentsOf: url)
        data.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF])
        try data.write(to: url)
        XCTAssertThrowsError(try ArchiveStore.load(from: url), "trailing bytes accepted")
    }

    func testZeroFrameArchiveWithTrailingDataRejected() throws {
        let url = tmpURL("zeroframe")
        defer { try? FileManager.default.removeItem(at: url) }
        var data = header(frameCount: 0)
        data.append(contentsOf: [UInt8](repeating: 0x41, count: 16))
        try data.write(to: url)
        XCTAssertThrowsError(
            try ArchiveStore.load(from: url),
            "zero-frame placeholder with data behind it accepted")
    }

    func testHugeCompLenRejectedBeforeAlloc() throws {
        // Declared compLen (256MB) dwarfs the actual file. Fixed code must
        // reject via a size check; the failure must be .corrupt, not a
        // short-read .truncated after a 256MB reservation.
        let url = tmpURL("hugecomp")
        defer { try? FileManager.default.removeItem(at: url) }
        var data = header(frameCount: 1)
        data.append(frameHeader(codec: ArchiveCodecID.lzbitmap.rawValue,
                                compLen: 256 * 1024 * 1024, uncompLen: 16))
        data.append(contentsOf: [UInt8](repeating: 0x42, count: 16))
        try data.write(to: url)
        XCTAssertThrowsError(try ArchiveStore.load(from: url)) { e in
            guard case ArchiveStoreError.corrupt = e else {
                return XCTFail("expected .corrupt size rejection, got \(e)")
            }
        }
    }

    func testHugeUncompLenRejectedBeforeAlloc() throws {
        // Valid compressed payload, wildly overstated expanded size.
        // Fixed code rejects before Data(count:) touches the allocator.
        let url = tmpURL("hugeuncomp")
        defer { try? FileManager.default.removeItem(at: url) }
        let payload = try ArchiveCodec.encode(Data("hello archive".utf8), codec: .lzbitmap)
        var data = header(frameCount: 1)
        data.append(frameHeader(codec: ArchiveCodecID.lzbitmap.rawValue,
                                compLen: UInt32(payload.count),
                                uncompLen: 100 * 1024 * 1024))
        data.append(payload)
        try data.write(to: url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "fixture was not written")
        XCTAssertThrowsError(try ArchiveStore.load(from: url)) { e in
            guard case ArchiveStoreError.corrupt = e else {
                return XCTFail("expected .corrupt size rejection, got \(e)")
            }
        }
    }

    func testLocalSearchTrailingBytesRejected() async throws {
        let store = LocalSearchStore()
        let url = tmpURL("ls-trailing").appendingPathExtension("idx")
        defer { try? FileManager.default.removeItem(at: url) }
        try await store.save(to: url)
        var data = try Data(contentsOf: url)
        data.append(contentsOf: [0xDE, 0xAD])
        try data.write(to: url)
        do {
            try await LocalSearchStore().load(from: url)
            XCTFail("index with trailing bytes accepted")
        } catch {
            // Any throw rejects trailing bytes.
        }
    }

    func testLocalSearchHugeUncompLenRejected() async throws {
        let store = LocalSearchStore()
        let url = tmpURL("ls-huge").appendingPathExtension("idx")
        defer { try? FileManager.default.removeItem(at: url) }
        try await store.save(to: url)
        var data = try Data(contentsOf: url)
        XCTAssertGreaterThanOrEqual(data.count, 18)
        // Patch uncompLen (bytes 14..<18) to 300MB; compLen stays valid.
        let patched: UInt32 = 300 * 1024 * 1024
        data[14] = UInt8(patched & 0xFF)
        data[15] = UInt8((patched >> 8) & 0xFF)
        data[16] = UInt8((patched >> 16) & 0xFF)
        data[17] = UInt8((patched >> 24) & 0xFF)
        try data.write(to: url)
        do {
            try await LocalSearchStore().load(from: url)
            XCTFail("expected .corrupt size rejection")
        } catch {
            guard case LocalSearchError.corrupt = error else {
                return XCTFail("expected .corrupt size rejection, got \(error)")
            }
        }
    }
}
