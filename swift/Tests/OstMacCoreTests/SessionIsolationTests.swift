// SessionIsolationTests.swift — S2: photo/web sessions are account-bound.
//
// A→B immediately (no five-minute wait): the photo token cache is keyed
// by profile, photo disk folders and website data stores are per
// account, a 401 clears only the token that failed, and a cookie copy
// orphaned by a switch or timeout writes nothing.
import WebKit
import XCTest

@testable import OstMacCore

final class PhotoTokenCacheTests: XCTestCase {
    override func tearDown() {
        GraphPhotoFetcher.invalidateAll()
        GraphPhotoFetcher.tokenTTL = 300
        super.tearDown()
    }

    func testTokenIsBoundToProfileWithoutWaiting() throws {
        GraphPhotoFetcher.invalidateAll()
        var loads = 0
        let a = try GraphPhotoFetcher.token(profile: "alice") {
            loads += 1
            return "TOKEN-A"
        }
        // B immediately — no five-minute wait for A's entry to age out.
        let b = try GraphPhotoFetcher.token(profile: "bob") {
            loads += 1
            return "TOKEN-B"
        }
        XCTAssertEqual(a, "TOKEN-A")
        XCTAssertEqual(b, "TOKEN-B")
        XCTAssertEqual(loads, 2)
        // A again within the TTL: cached, no reload.
        let a2 = try GraphPhotoFetcher.token(profile: "alice") {
            loads += 1
            return "TOKEN-A2"
        }
        XCTAssertEqual(a2, "TOKEN-A")
        XCTAssertEqual(loads, 2)
    }

    func testUnauthorizedClearsOnlyTheTokenThatFailed() throws {
        GraphPhotoFetcher.invalidateAll()
        var loads = 0
        _ = try GraphPhotoFetcher.token(profile: "alice") {
            loads += 1
            return "TOKEN-A"
        }
        _ = try GraphPhotoFetcher.token(profile: "bob") {
            loads += 1
            return "TOKEN-B"
        }
        XCTAssertEqual(loads, 2)
        // A's request 401s after B's newer token landed: B survives.
        GraphPhotoFetcher.noteUnauthorized(token: "TOKEN-A")
        var reloaded = 0
        let b = try GraphPhotoFetcher.token(profile: "bob") {
            reloaded += 1
            return "TOKEN-B2"
        }
        XCTAssertEqual(b, "TOKEN-B")
        XCTAssertEqual(reloaded, 0, "a 401 must not clear a newer token")
        let a = try GraphPhotoFetcher.token(profile: "alice") {
            reloaded += 1
            return "TOKEN-A2"
        }
        XCTAssertEqual(a, "TOKEN-A2")
        XCTAssertEqual(reloaded, 1)
        // An unknown token clears nothing.
        GraphPhotoFetcher.noteUnauthorized(token: "TOKEN-???")
        let b2 = try GraphPhotoFetcher.token(profile: "bob") {
            reloaded += 1
            return "TOKEN-B3"
        }
        XCTAssertEqual(b2, "TOKEN-B")
        XCTAssertEqual(reloaded, 1)
    }

    func testExpiryAndInvalidateDropTheEntry() throws {
        GraphPhotoFetcher.invalidateAll()
        var loads = 0
        _ = try GraphPhotoFetcher.token(profile: "alice") {
            loads += 1
            return "TOKEN-A"
        }
        // TTL zero: every call reloads (the expiry path, no waiting).
        GraphPhotoFetcher.tokenTTL = 0
        let a2 = try GraphPhotoFetcher.token(profile: "alice") {
            loads += 1
            return "TOKEN-A2"
        }
        XCTAssertEqual(a2, "TOKEN-A2")
        XCTAssertEqual(loads, 2)
        GraphPhotoFetcher.tokenTTL = 300
        // Per-profile invalidation drops only that profile.
        _ = try GraphPhotoFetcher.token(profile: "bob") {
            loads += 1
            return "TOKEN-B"
        }
        GraphPhotoFetcher.invalidate(profile: "alice")
        var reloaded = 0
        XCTAssertEqual(
            try GraphPhotoFetcher.token(profile: "alice") {
                reloaded += 1
                return "TOKEN-A3"
            },
            "TOKEN-A3")
        XCTAssertEqual(
            try GraphPhotoFetcher.token(profile: "bob") {
                reloaded += 1
                return "TOKEN-B2"
            },
            "TOKEN-B")
        XCTAssertEqual(reloaded, 1)
    }
}

@MainActor
final class SessionIsolationTests: XCTestCase {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("sessiso-\(UUID().uuidString)")
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool, file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let met = await TestWait.until(interval: 0.005) { condition() }
        if !met { XCTFail("condition not met", file: file, line: line) }
    }

    // MARK: - account-scoped photo cache

    func testPhotoCacheDirIsAccountScoped() {
        let a = ProfilePhotoStore.profileCacheDir(profile: "alice@contoso.com")
        let b = ProfilePhotoStore.profileCacheDir(profile: "bob@contoso.com")
        XCTAssertNotNil(a)
        XCTAssertNotEqual(a, b, "one account's avatars never render for another")
        XCTAssertEqual(a, ProfilePhotoStore.profileCacheDir(profile: "alice@contoso.com"),
                       "stable across launches")
        XCTAssertFalse(a!.lastPathComponent.contains("/"))
        // Hostile profile ids cannot escape the folder.
        for hostile in ["../../etc", "", "   ", "a/b\\c"] {
            let safe = ProfilePhotoStore.safeProfileDir(hostile)
            XCTAssertFalse(safe.isEmpty, hostile)
            XCTAssertFalse(safe.contains("/"), hostile)
            XCTAssertFalse(safe.contains("\\"), hostile)
        }
        XCTAssertNotEqual(
            ProfilePhotoStore.safeProfileDir("alice"),
            ProfilePhotoStore.safeProfileDir("bob"))
    }

    func test401KeepsNoNoPhotoMarker() async {
        // A 401 (bad token) must not become a 6-hour "no photo" marker:
        // the next appear retries with a fresh token instead.
        let store = ProfilePhotoStore(
            directory: ContactDirectory(), cacheDir: tempDir()
        ) { _, _ in PhotoFetchResult(status: 401) }
        let ref = ContactRef(name: "Zed", userID: "u401")
        store.request(ref)
        await waitUntil { store.fetchCount == 1 }
        // The marker would suppress every re-request; poll until a
        // second fetch proves the retry path is open.
        var refetched = false
        for _ in 0 ..< 100 {
            store.request(ref)
            if store.fetchCount >= 2 {
                refetched = true
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(refetched, "401 must stay retryable, not a 404-style marker")
    }

    func testResetDropsInflightPhotoWrites() async {
        // Slow fetch for A: the reset lands mid-flight; the late 404
        // must not mark (and suppress) the key under B.
        defer { _ = ProfilePhotoStore.removeCache(profile: "bob") }
        let gate = DispatchSemaphore(value: 0)
        let startedBox = StartedBox()
        let store = ProfilePhotoStore(
            directory: ContactDirectory(), cacheDir: tempDir()
        ) { _, _ in
            startedBox.set()
            gate.wait()
            return PhotoFetchResult(status: 404)
        }
        let ref = ContactRef(name: "Zed", userID: "u404")
        store.request(ref)
        // The fetch itself is blocked in-flight (not merely queued).
        await waitUntil { startedBox.value }
        store.resetForAccount(profile: "bob")
        gate.signal()
        var refetched = false
        for _ in 0 ..< 100 {
            store.request(ref)
            if store.fetchCount >= 2 {
                refetched = true
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(refetched, "a reset must drop the old account's late write")
    }

    // MARK: - account-scoped website data

    func testDataStoreIdentifierIsAccountBound() {
        let a = TeamsFrameConfig.dataStoreIdentifier(for: "alice")
        let b = TeamsFrameConfig.dataStoreIdentifier(for: "bob")
        XCTAssertNotEqual(a, b, "one account's cookies never load for another")
        XCTAssertEqual(a, TeamsFrameConfig.dataStoreIdentifier(for: "alice"),
                       "stable across launches")
    }

    func testCopyCookiesAbortsWhenAccountGone() async {
        func cookie(_ domain: String, _ name: String) -> HTTPCookie {
            HTTPCookie(properties: [
                .domain: domain, .path: "/", .name: name, .value: "1",
            ])!
        }
        let all = [
            cookie("login.microsoftonline.com", "m1"),
            cookie("login.microsoftonline.com", "m2"),
            cookie("evil.com", "e1"),
        ]
        // Gone from the start: zero writes.
        var written: [String] = []
        let n0 = await TeamsFrameSSO.copyCookies(
            all, isCurrent: { false },
            write: { written.append($0.name) })
        XCTAssertEqual(n0, 0)
        XCTAssertEqual(written, [])
        // Revoked mid-copy (a timed-out bootstrap after logout):
        // the late cookie never lands.
        written = []
        var calls = 0
        let n1 = await TeamsFrameSSO.copyCookies(
            all,
            isCurrent: {
                calls += 1
                return calls <= 1
            },
            write: { written.append($0.name) })
        XCTAssertEqual(n1, 1)
        XCTAssertEqual(written, ["m1"])
        // Current throughout: every matching cookie lands, evil excluded.
        written = []
        let n2 = await TeamsFrameSSO.copyCookies(
            all, isCurrent: { true },
            write: { written.append($0.name) })
        XCTAssertEqual(n2, 2)
        XCTAssertEqual(written, ["m1", "m2"])
    }

    func testFrameStoreBindsAccountAndResets() {
        let defaults = UserDefaults(
            suiteName: "test-sessiso-\(UUID().uuidString)") ?? .standard
        let store = TeamsFrameStore(defaults: defaults)
        XCTAssertNil(store.accountID)
        store.activate(accountID: "alice")
        XCTAssertEqual(store.accountID, "alice")
        XCTAssertNotNil(store.dataStore)
        // A switch drops the old store reference and binds the next
        // account; the next activate builds that account's own data.
        store.resetForAccount("bob")
        XCTAssertEqual(store.accountID, "bob")
        XCTAssertNil(store.dataStore)
        store.destroy()
        XCTAssertNil(store.dataStore)
    }
}

private final class StartedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func set() {
        lock.lock()
        defer { lock.unlock() }
        _value = true
    }
}
