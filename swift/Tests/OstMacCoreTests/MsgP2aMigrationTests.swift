// MsgP2aMigrationTests.swift — message.md Part 2 §2 High row 1.
//
// New-API migration tests (reference new source seams, so they fail to
// build — red — on the unfixed tree and pass post-fix).
import XCTest

@testable import OstMacCore

final class MsgP2aMigrationTests: XCTestCase {
    func testFileKeyUnifiesAliases() {
        // Lock/fingerprint/memory keys derive from the shared file, so
        // aliased profiles serialize on one lock and one lastSeen.
        XCTAssertEqual(
            TomlConfig.fileKey(profile: "a/b"),
            TomlConfig.fileKey(profile: "a_b"))
        XCTAssertEqual(TomlConfig.fileKey(profile: "Default"), "config.toml")
        XCTAssertEqual(TomlConfig.fileKey(profile: "x"), "config-x.toml")
    }

    func testPhotoLegacyDirMigrates() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("p2a-photo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let profile = "Alice Photo"
        // Simulate a pre-digest install: legacy dir with content, no
        // canonical dir yet.
        let legacy = base.appendingPathComponent(
            ProfilePhotoStore.legacySafeProfileDir(profile))
        try FileManager.default.createDirectory(
            at: legacy, withIntermediateDirectories: true)
        try Data("sentinel".utf8).write(
            to: legacy.appendingPathComponent("m.json"))
        // The next resolution moves the legacy dir onto the canonical
        // one (merge-free: no copy, no leftover).
        let resolved = ProfilePhotoStore.profileCacheDir(
            profile: profile, base: base)
        XCTAssertEqual(
            resolved.lastPathComponent,
            ProfilePhotoStore.safeProfileDir(profile))
        XCTAssertNotEqual(resolved.path, legacy.path)
        XCTAssertEqual(
            try Data(contentsOf: resolved.appendingPathComponent("m.json")),
            Data("sentinel".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

}
