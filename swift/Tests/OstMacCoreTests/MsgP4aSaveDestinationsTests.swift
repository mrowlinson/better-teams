// MsgP4aSaveDestinationsTests.swift — lane msg-p4a F3: collision suffixes
// fit the byte cap (no re-sanitize loop), only EEXIST retries, and
// numbering never traps.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP4aSaveDestinationsTests: XCTestCase {
    private func scratch() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("om-p4a-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// At the byte cap, the second claim keeps its " 2" counter inside
    /// the cap instead of truncating it away and retrying one name.
    func testReserveAtCapKeepsSuffix() async throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Exactly maxLeafBytes with an extension to preserve.
        let leaf = String(repeating: "a", count: SaveDestinations.maxLeafBytes - 4) + ".pdf"
        XCTAssertEqual(leaf.utf8.count, SaveDestinations.maxLeafBytes)
        guard let first = SaveDestinations.reserve(dir: dir, leaf: leaf) else {
            XCTFail("first claim at cap must succeed")
            return
        }
        try first.handle.close()
        // First name occupied: the retry must still counter-suffix.
        guard let second = SaveDestinations.reserve(dir: dir, leaf: leaf) else {
            XCTFail("capped retry must keep its counter, not loop one name")
            return
        }
        try second.handle.close()
        let name = second.url.lastPathComponent
        XCTAssertTrue(name.contains(" 2"), "suffix eaten by re-sanitize: \(name)")
        XCTAssertTrue(name.hasSuffix(".pdf"))
        XCTAssertTrue(name.utf8.count <= SaveDestinations.maxLeafBytes)
        XCTAssertNotEqual(second.url.path, first.url.path)
        // Same for an extensionless leaf at the cap.
        let bare = String(repeating: "b", count: SaveDestinations.maxLeafBytes)
        guard let b1 = SaveDestinations.reserve(dir: dir, leaf: bare),
              let b2 = SaveDestinations.reserve(dir: dir, leaf: bare)
        else {
            XCTFail("bare capped retry must keep its counter")
            return
        }
        try b1.handle.close()
        try b2.handle.close()
        XCTAssertTrue(b2.url.lastPathComponent.contains(" 2"))
        XCTAssertTrue(b2.url.lastPathComponent.utf8.count <= SaveDestinations.maxLeafBytes)
    }

    /// A non-collision open error fails fast: in a read-only directory
    /// every name fails EACCES, so collision-only retry returns nil on
    /// the first attempt instead of burning through maxTries renames.
    func testReserveFailsFastOnNonCollisionError() {
        let dir = scratch()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        try! FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let t0 = Date()
        let got = SaveDestinations.reserve(dir: dir, leaf: "blocked.pdf")
        let dt = Date().timeIntervalSince(t0)
        XCTAssertNil(got, "EACCES is not a collision to suffix past")
        XCTAssertLessThan(dt, 5.0, "fail fast, not after maxTries renames")
    }

    /// Counter overflow never traps: Int.max restarts, past-Int.max
    /// parses restart, and ordinary counters keep incrementing.
    func testSuffixedCheckedNumbering() {
        XCTAssertEqual(SaveDestinations.suffixed("a.pdf"), "a 2.pdf")
        XCTAssertEqual(SaveDestinations.suffixed("a 2.pdf"), "a 3.pdf")
        XCTAssertEqual(SaveDestinations.suffixed("a"), "a 2")
        // No trap on Int.max, no crash past it — and the result still fits.
        let maxed = SaveDestinations.suffixed("x 9223372036854775807")
        XCTAssertTrue(maxed.utf8.count <= SaveDestinations.maxLeafBytes, maxed)
        let past = SaveDestinations.suffixed("x 99999999999999999999999")
        XCTAssertEqual(past, "x 2")
        // The overflow restart still collides forward, not backward.
        XCTAssertNotEqual(SaveDestinations.suffixed(maxed), maxed)
    }
}
