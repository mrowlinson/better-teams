// ReviewAcc4DemoOfflineTests.swift — A11: demo is offline by
// construction. Complete live/demo bundles (no live fallbacks in
// creators/refresh/react) plus a deny-all harness over mutations and
// refreshes: no network fetchers fire, real defaults/keychain/user
// directories stay untouched. The mutation tests fail on the unfixed
// code; the graph scan is a post-fix invariant (no real storage).
import XCTest

@testable import OstMacCore

/// Deny-all core runner: records the attempt, then fails closed.
private struct DenyCoreRunner: AccountCoreRunner {
    struct Denied: Error, Equatable {}
    let calls = LockedCalls()

    func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        calls.append(accountID)
        throw Denied()
    }
}

private final class LockedCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String?] = []
    func append(_ id: String?) { lock.lock(); ids.append(id); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return ids.count }
}

@MainActor
final class ReviewAcc4DemoOfflineTests: XCTestCase {
    private func demoChatID() -> String {
        DemoData.chats[0].id
    }

    /// Demo mutations + refreshes never reach the network seam: a
    /// deny-all runner observes zero core calls across open, refresh,
    /// send, react, and seek flows.
    func testDemoConversationNeverReachesCore() async throws {
        let runner = DenyCoreRunner()
        let conv = ConversationStore()
        conv.coreRunner = runner
        let chat = demoChatID()
        let seeded = DemoData.messages(for: chat)
        let first = try XCTUnwrap(seeded.first)
        conv.showDemo(chatID: chat, chatName: "Demo", messages: seeded, failed: [])

        conv.open(chatID: chat, chatName: "Demo")
        conv.refresh()
        conv.openIfNeeded()
        conv.send(text: "still offline")
        conv.react(messageID: first.id, emoji: "👍")
        conv.seek(messageID: first.id)
        conv.loadMore()
        // Settle: open()'s fetch Task (when it escapes the demo guard)
        // must land before the core-reach assertion means anything.
        try? await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertEqual(runner.calls.count, 0, "demo must never reach core")
        XCTAssertTrue(conv.isDemo)
        XCTAssertNil(conv.error)
        XCTAssertEqual(conv.messages.count, seeded.count + 1, "demo send appends locally")
    }

    /// Demo Shared refresh re-presents the seeded cache: the store
    /// stays demo, rows survive, and the deny bundle never fires.
    func testDemoSharedRefreshStaysOffline() throws {
        let shared = SharedFilesStore.demo()
        let chat = demoChatID()
        let seeded = DemoData.sharedFiles(for: chat)
        shared.showDemo(chatID: chat, files: seeded)

        shared.refresh()
        shared.refresh()

        XCTAssertTrue(shared.isDemo, "refresh must not flip a demo store live")
        XCTAssertEqual(shared.files.map(\.id), seeded.map(\.id))
    }

    /// Demo versions refresh re-presents the seeded rows, never live.
    func testDemoVersionsRefreshStaysOffline() throws {
        let versions = FileVersionsStore.demo()
        let seeded = DemoData.fileVersions(for: "demo-file")
        versions.showDemo(
            driveID: "demo-drive", itemID: "demo-file", filename: "demo.txt",
            versions: seeded)

        versions.open(driveID: "demo-drive", itemID: "demo-file", filename: "demo.txt")
        versions.refresh()

        XCTAssertTrue(versions.isDemo)
        XCTAssertEqual(versions.versions.map(\.id), seeded.map(\.id))
        XCTAssertEqual(versions.state, seeded.isEmpty ? .empty : .loaded)
    }

    /// Full demo app: every demo mutation + refresh leaves the real
    /// defaults (and the default account's recents) untouched, while
    /// the demo-scoped recents record the react.
    func testDemoAppMutationsLeaveRealDefaultsUntouched() async throws {
        let previousMemoryOnly = RichMediaCache.memoryOnly
        defer { RichMediaCache.memoryOnly = previousMemoryOnly }
        let app = AppState(args: ["--demo"])
        let chat = demoChatID()
        let std = UserDefaults.standard
        let before = std.dictionaryRepresentation()
        let recentsKey = ReactionRecents.key(for: AccountProfile.defaultID)
        let recentsBefore = std.object(forKey: recentsKey) as? [String]

        app.jump(chatID: chat, chatName: "Demo")
        XCTAssertTrue(app.conv.isDemo)
        app.conv.send(text: "offline hello")
        let first = try XCTUnwrap(app.conv.messages.first)
        app.conv.react(messageID: first.id, emoji: "🚀")
        // Typed create + archive/unarchive through the demo bundle.
        await app.teams.load()
        let team = try XCTUnwrap(app.teams.teams.first)
        let channelName = "acc4-typed-\(UUID().uuidString.prefix(8))"
        await app.teams.createChannel(
            teamID: team.teamId, name: channelName, description: nil,
            membershipType: "private")
        XCTAssertNil(app.teams.createError)
        guard let created = app.teams.teams.flatMap(\.channels)
            .first(where: { $0.name == channelName })
        else { return XCTFail("typed demo create must land in the ledger") }
        let archived = await app.teams.archiveChannel(
            teamID: team.teamId, channelID: created.channelId)
        XCTAssertTrue(archived)
        XCTAssertNil(app.teams.actionError)
        let unarchived = await app.teams.unarchiveChannel(
            teamID: team.teamId, channelID: created.channelId)
        XCTAssertTrue(unarchived)
        app.shared.refresh()
        XCTAssertTrue(app.shared.isDemo)

        XCTAssertEqual(
            std.dictionaryRepresentation() as NSDictionary,
            before as NSDictionary,
            "demo mutations must never touch real defaults")
        XCTAssertEqual(
            std.object(forKey: recentsKey) as? [String], recentsBefore,
            "demo react must not write the default account's recents")
        let demoRecents = ReactionRecents.load(
            defaults: app.storageDefaults, accountID: "demo")
        XCTAssertTrue(
            demoRecents.contains("🚀"), "react lands in demo-scoped recents")
    }

    /// The demo app graph resolves no real storage: every reachable
    /// UserDefaults is the in-memory demo defaults.
    func testDemoGraphHoldsNoRealStorage() {
        let previousMemoryOnly = RichMediaCache.memoryOnly
        defer { RichMediaCache.memoryOnly = previousMemoryOnly }
        let app = AppState(args: ["--demo"])
        let scanner = RealStorageScanner()
        scanner.scan(app, label: "AppState")
        XCTAssertGreaterThan(scanner.defaultsSeen, 5, "scanner reached too few stores")
        XCTAssertEqual(scanner.hits, [], "demo graph must not reach real defaults")
    }
}

/// Reflection walker: only UserDefaults instances are judged (any
/// `.standard` reachable from the demo graph is a leak).
@MainActor
private final class RealStorageScanner {
    private(set) var hits: [String] = []
    private(set) var defaultsSeen = 0
    private var visited = Set<ObjectIdentifier>()

    func scan(_ value: Any, label: String, depth: Int = 0) {
        guard depth <= 7 else { return }
        if let d = value as? UserDefaults {
            defaultsSeen += 1
            if type(of: d) != MemoryDefaults.self { hits.append(label) }
            return
        }
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .collection, .dictionary, .set:
            return
        case .class:
            let id = ObjectIdentifier(value as AnyObject)
            guard visited.insert(id).inserted else { return }
        default:
            break
        }
        var m: Mirror? = mirror
        while let cur = m {
            for child in cur.children {
                scan(child.value, label: "\(label).\(child.label ?? "?")", depth: depth + 1)
            }
            m = cur.superclassMirror
        }
    }
}
