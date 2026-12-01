// ReviewAcc3Tests.swift — lane review-acc3 regression tests (A7/A8).
//
// Old-API only: every symbol used here exists pre-fix, so this file
// also builds against the unfixed tree (where the A7/A8 tests fail).
import XCTest

@testable import OstMacCore

final class ReviewAcc3Tests: XCTestCase {
    // MARK: - A7 — account deletion completeness

    /// Every namespaced store's key must be in the deletion set, or the
    /// removed account's data survives under the next account.
    func testKeysCoverEveryNamespacedStore() {
        let id = "review-acc3-synthetic"
        let accountKeys = [
            SavedMessages.key(for: id),
            PinnedMessages.key(for: id),
            PinnedMessages.key(for: id) + ".dismissed",
            ActivityStore.key(for: id),
            ActivityStore.badgeSeenKey(for: ActivityStore.key(for: id)),
            PinnedChannelStore.key(for: id),
            TeamsAppCatalogCache.key(id),
            TeamsAppStoreCache.key(id),
        ]
        let doomed = Set(AccountCaches.keys(for: id))
        for key in accountKeys {
            XCTAssertTrue(
                doomed.contains(key), "survives account deletion: \(key)")
        }
    }

    /// A `.json`-suffixed sibling account directory must never be
    /// removed as if it were a snapshot file.
    func testHistoryRemoveFilesKeepsJsonSuffixedDirectory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let leaf = dir.appendingPathComponent("19abc.json")
        try Data("x".utf8).write(to: leaf)
        let sub = dir.appendingPathComponent("19def.json", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sub, withIntermediateDirectories: true)
        try Data("y".utf8).write(
            to: sub.appendingPathComponent("inner.json"))
        // Symlink target lives OUTSIDE the cleaned dir: deleting the
        // dir's own snapshot must leave the link itself intact (a
        // target inside the dir would dangle and fail the check for
        // the wrong reason).
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".json")
        try Data("z".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = dir.appendingPathComponent("19link.json")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: outside)
        MessageHistoryCache.removeFiles(in: dir)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: leaf.path),
            "snapshot file must go")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: sub.path),
            "sibling account dir must survive deletion")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: link.path),
            "symlink must survive deletion")
    }

    /// Same hazard in the section-snapshot cache.
    func testSectionRemoveFilesKeepsJsonSuffixedDirectory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let leaf = dir.appendingPathComponent("chats-9f.json")
        try Data("x".utf8).write(to: leaf)
        let sub = dir.appendingPathComponent("acc.json", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sub, withIntermediateDirectories: true)
        SectionCache.removeFiles(in: dir)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: leaf.path),
            "snapshot file must go")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: sub.path),
            "sibling account dir must survive deletion")
    }

    /// The full namespaced key set is actually deleted (uses only
    /// pre-existing key helpers, so this fails pre-fix).
    func testRemoveDeletesNamespaceKeys() {
        let id = "review-acc3-synthetic"
        let suite = "review-acc3-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let expected = [
            SavedMessages.key(for: id),
            PinnedMessages.key(for: id),
            PinnedMessages.key(for: id) + ".dismissed",
            ActivityStore.key(for: id),
            ActivityStore.badgeSeenKey(for: ActivityStore.key(for: id)),
            PinnedChannelStore.key(for: id),
            TeamsAppCatalogCache.key(id),
            TeamsAppStoreCache.key(id),
        ]
        for key in expected { defaults.set("stale", forKey: key) }
        AccountCaches.remove(accountID: id, defaults: defaults)
        for key in expected {
            XCTAssertNil(
                defaults.object(forKey: key),
                "key survives account deletion: \(key)")
        }
    }

    // MARK: - A8 — window stores are independent

    /// Registry ids are canonicalized once: padded variants of the
    /// same id resolve to one graph and close/drop it.
    func testRegistryCanonicalizesIDs() async {
        let record = AccountRecord(id: "acc3-a", displayName: "A")
        let registry = await MainActor.run { AccountWindowRegistry() }
        let opened = await MainActor.run {
            registry.open(
                accountID: " acc3-a ",
                make: { AccountWindowGraph(account: record) })
        }
        XCTAssertTrue(opened)
        let isOpen = await MainActor.run {
            registry.isOpen(accountID: "acc3-a")
        }
        XCTAssertTrue(isOpen)
        let graph = await MainActor.run {
            registry.graph(for: " acc3-a ")
        }
        XCTAssertNotNil(graph, "padded lookup must find the graph")
        await MainActor.run { registry.close(accountID: " acc3-a ") }
        let stillOpen = await MainActor.run {
            registry.isOpen(accountID: "acc3-a")
        }
        XCTAssertFalse(stillOpen, "padded close must clear the window")
        await MainActor.run {
            _ = registry.open(
                accountID: "acc3-a",
                make: { AccountWindowGraph(account: record) })
            registry.drop(accountID: " acc3-a ")
        }
        let dropped = await MainActor.run {
            registry.graph(for: "acc3-a")
        }
        XCTAssertNil(dropped, "padded drop must evict the graph")
    }

    /// Deselecting the list (nil selection) closes the conversation so
    /// its unread no longer stays suppressed for a chat no longer
    /// selected.
    func testDeselectClosesConversation() async {
        let record = AccountRecord(id: "acc3-b", displayName: "B")
        let graph = await MainActor.run {
            AccountWindowGraph(account: record)
        }
        await MainActor.run {
            graph.openChatID = "chat-x"
            graph.chats.selectedChatID = nil
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let openID = await MainActor.run { graph.openChatID }
        XCTAssertNil(
            openID, "deselect must close the conversation, not keep it open")
    }

    /// Every fresh graph installs its own roster loader (never nil, so
    /// the App no longer needs to point it at the main roster).
    func testGraphInstallsOwnRosterLoader() async {
        let record = AccountRecord(id: "acc3-e", displayName: "E")
        let graph = await MainActor.run {
            AccountWindowGraph(account: record)
        }
        let loader = await MainActor.run { graph.rosterLoader }
        XCTAssertNotNil(loader, "graph must load its own roster by default")
    }
}
