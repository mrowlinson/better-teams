// AccountRemovalTests.swift — msg-b07 B13: removal completeness +
// path-namespace injectivity. The mapping/manifest/containment tests
// were written against the pre-fix tree first (red there); the rest
// pin the new migration/hook/redaction behavior (green-only).
import XCTest

@testable import OstMacCore

@MainActor
final class AccountRemovalTests: XCTestCase {
    // Control: the default account keeps legacy paths (flat, untouched).
    func testDefaultAccountKeepsBaseDir() {
        let base = URL(fileURLWithPath: "/tmp/base", isDirectory: true)
        XCTAssertEqual(AccountProfile.dir(base, for: "default"), base)
    }

    // B13: `sanitized()` keeps periods, so `a/b` and `a_b` collide —
    // recursive removal of one deletes the other's caches.
    func testSanitizedSeparatesSlashVariants() {
        XCTAssertNotEqual(AccountProfile.sanitized("a/b"), AccountProfile.sanitized("a_b"))
    }

    // B13: 64-char truncation collides long IDs sharing a prefix.
    func testSanitizedSeparatesTruncationCollision() {
        let prefix = String(repeating: "x", count: 64)
        XCTAssertNotEqual(AccountProfile.sanitized(prefix + "A"), AccountProfile.sanitized(prefix + "B"))
    }

    // B13: reserved components must never reach the filesystem.
    func testSanitizedNeverReservedOrEmpty() {
        for id in [".", "..", "", "/", "a/b"] {
            let s = AccountProfile.sanitized(id)
            XCTAssertFalse(s.isEmpty, id)
            XCTAssertFalse(s.contains("/"), id)
            XCTAssertNotEqual(s, ".", id)
            XCTAssertNotEqual(s, "..", id)
        }
    }

    // B13: the key manifest omits the call-history `.hiddenFeed` suffix
    // and the UI's per-account navigation, web-link, rail and web-store
    // keys — removed accounts leave them behind.
    func testKeysIncludeHiddenFeedAndUIKeys() {
        let keys = AccountCaches.keys(for: "acct-test")
        for k in [
            CallHistoryStore.key(for: "acct-test") + ".hiddenFeed",
            "bt.nav.acct-test",
            "bt.webLinks.acct-test",
            "bt.rail.acct-test",
            "bt.rail.catalogSeeded.acct-test",
            "bt.rail.channelTabPins.acct-test",
            "bt.webStore.acct-test",
            "bt.webStore.ssoMigrated.acct-test",
            "bt.teams.collapsed.acct-test",
            "bt.chat.collapsed.acct-test",
        ] as [String] {
            XCTAssertTrue(keys.contains(k), "missing \(k)")
        }
    }

    // B13: every per-account disk target must be a proper descendant of
    // its base. `..` standardizes to the base's parent — recursive
    // removal would delete a whole namespace (or the container).
    func testDiskTargetsStayContainedForHostileIDs() throws {
        let fm = FileManager.default
        let appSupport = try XCTUnwrap(fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let name = AppIdentity.name
        let bases = [
            appSupport.appendingPathComponent("\(name)/history", isDirectory: true),
            appSupport.appendingPathComponent("\(name)/sections", isDirectory: true),
        ]
        let ids = [".", "..", "a/b", String(repeating: "x", count: 64) + "A"]
        for id in ids {
            if let h = MessageHistoryCache.directory(for: id) {
                assertContained(h, bases: bases, id: id)
            }
            if let s = SectionCache.directory(for: id) {
                assertContained(s, bases: bases, id: id)
            }
            if let u = LocalSearchStore.defaultIndexURL(for: id) {
                // The index is a flat leaf directly under the app
                // container: containment = fixed parent + separator-free
                // leaf (safe for every id, pre- and post-fix).
                let container = appSupport.appendingPathComponent(name, isDirectory: true)
                    .standardizedFileURL.path
                XCTAssertEqual(
                    u.deletingLastPathComponent().standardizedFileURL.path, container,
                    "\(id): index parent moved")
                XCTAssertFalse(u.lastPathComponent.contains("/"), "\(id): index leaf")
            }
        }
    }

    private func assertContained(_ url: URL, bases: [URL], id: String, file: StaticString = #file, line: UInt = #line) {
        let target = url.standardizedFileURL.path
        let ok = bases.contains {
            let base = $0.standardizedFileURL.path
            return target != base && target.hasPrefix(base + "/")
        }
        XCTAssertTrue(ok, "\(id) escapes to \(target)", file: file, line: line)
    }

    // MARK: - Mapping shape (green-only)

    func testSanitizedDigestFormat() {
        for id in ["acct-1", "a/b", "x", String(repeating: "y", count: 100)] {
            let s = AccountProfile.sanitized(id)
            let tail = s.split(separator: "-").last.map(String.init) ?? ""
            XCTAssertEqual(tail.count, 12, id)
            XCTAssertTrue(tail.allSatisfy { $0.isHexDigit }, id)
        }
        XCTAssertEqual(AccountProfile.sanitized("acct-1"), AccountProfile.sanitized("acct-1"))
    }

    // MARK: - Migration (green-only, scratch bases)

    private func scratchBase() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("om-b13-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    func testMigrateDirMappingMovesLegacy() throws {
        let base = try scratchBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let legacy = base.appendingPathComponent(
            AccountProfile.legacySanitized("acct-helen"), isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("sentinel".utf8).write(to: legacy.appendingPathComponent("s.json"))
        XCTAssertTrue(AccountProfile.migrateDirMapping(base: base, for: "acct-helen"))
        let fresh = AccountProfile.dir(base, for: "acct-helen")
        XCTAssertFalse(fm.fileExists(atPath: legacy.path))
        XCTAssertEqual(try Data(contentsOf: fresh.appendingPathComponent("s.json")), Data("sentinel".utf8))
        // Idempotent: second run finds the fresh dir and stops.
        XCTAssertFalse(AccountProfile.migrateDirMapping(base: base, for: "acct-helen"))
    }

    func testMigrateDirMappingRefusesHostileLegacy() throws {
        let base = try scratchBase()
        defer { try? FileManager.default.removeItem(at: base) }
        // ".." legacy would resolve to the base's parent: must refuse,
        // never move the container.
        XCTAssertFalse(AccountProfile.migrateDirMapping(base: base, for: ".."))
        XCTAssertFalse(AccountProfile.migrateDirMapping(base: base, for: "."))
        XCTAssertFalse(AccountProfile.migrateDirMapping(base: base, for: ""))
    }

    func testMigrateIndexLeaf() throws {
        let base = try scratchBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let container = base.appendingPathComponent(AppIdentity.name, isDirectory: true)
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        let legacyLeaf = "search-index.\(AccountProfile.legacySanitized("acct-9")).omix"
        try Data("idx".utf8).write(to: container.appendingPathComponent(legacyLeaf))
        let fresh = LocalSearchStore.indexURL(base: base, for: "acct-9")
        XCTAssertFalse(fm.fileExists(atPath: container.appendingPathComponent(legacyLeaf).path))
        XCTAssertEqual(try Data(contentsOf: fresh), Data("idx".utf8))
        XCTAssertFalse(fresh.lastPathComponent.contains("/"))
    }

    // MARK: - Removal engine (green-only, scratch dirs)

    func testRemoveTopLevelFilesSurfacesEnumerationError() throws {
        let base = try scratchBase()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: base.path)
            try? FileManager.default.removeItem(at: base)
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: base.path)
        var failures: [String] = []
        AccountCaches.removeTopLevelFiles(
            in: base, fileManager: .default, failures: &failures)
        XCTAssertFalse(failures.isEmpty)
        XCTAssertTrue(failures.allSatisfy { !$0.contains("/") })
    }

    func testRemoveTopLevelFilesRedactsFilenames() throws {
        let base = try scratchBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let name = "personal-diary-export.json"
        let url = base.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        try fm.setAttributes([.immutable: true], ofItemAtPath: url.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: url.path) }
        var failures: [String] = []
        AccountCaches.removeTopLevelFiles(
            in: base, fileManager: fm, failures: &failures)
        XCTAssertFalse(failures.isEmpty)
        XCTAssertTrue(failures.allSatisfy { !$0.contains(name) }, "\(failures)")
        XCTAssertTrue(failures.allSatisfy { !$0.contains("/") }, "\(failures)")
    }

    // MARK: - Drop hook (green-only)

    func testDropInvokesCloseHookWithCanonicalID() {
        let registry = AccountWindowRegistry()
        var seen: [String] = []
        registry.onWillDropAccount = { seen.append($0) }
        registry.drop(accountID: "  acct-x  ")
        XCTAssertEqual(seen, ["acct-x"])
        XCTAssertFalse(registry.isOpen(accountID: "acct-x"))
    }

    // MARK: - Reorder helper (green-only)

    func testBtMoveMatchesOnMoveSemantics() {
        var rows = ["a", "b", "c", "d"]
        rows.bt_move(fromOffsets: IndexSet(integer: 1), toOffset: 3)
        XCTAssertEqual(rows, ["a", "c", "b", "d"])
        // Multi-source keeps relative order.
        var multi = ["a", "b", "c", "d", "e"]
        multi.bt_move(fromOffsets: IndexSet([0, 2]), toOffset: 5)
        XCTAssertEqual(multi, ["b", "d", "e", "a", "c"])
        // Empty source is a no-op; out-of-range clamps instead of trapping.
        var stable = ["a", "b"]
        stable.bt_move(fromOffsets: IndexSet(), toOffset: 1)
        XCTAssertEqual(stable, ["a", "b"])
        var wild = ["a", "b"]
        wild.bt_move(fromOffsets: IndexSet([7]), toOffset: 99)
        XCTAssertEqual(wild, ["a", "b"])
    }
}
