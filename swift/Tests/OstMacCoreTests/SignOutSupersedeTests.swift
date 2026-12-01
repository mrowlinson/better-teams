// SignOutSupersedeTests.swift — msg-p02 (P2-B03 + P2-B04) regression tests.
//
// Fixture tokens ONLY (FIXTURE- prefix); memory store + tmp configDir only —
// never the real keychain, never the real config dir, zero network (stub
// fetchers). Fresh-store post-logout proof included per finding.
import XCTest

@testable import OstMacCore

private struct TxnStubFetcher: TokenRefreshFetcher, @unchecked Sendable {
    var handler: @Sendable (URL) -> TokenHTTPResponse

    init(handler: @escaping @Sendable (URL) -> TokenHTTPResponse) {
        self.handler = handler
    }

    func post(url: URL, headers _: [String: String], body _: Data) async throws
        -> TokenHTTPResponse
    {
        handler(url)
    }
}

private struct ThrowingClearStore: TokenStore {
    func load(profile _: String) -> TokenSlots { TokenSlots() }
    func save(_: TokenSlots, profile _: String) throws {}
    func clear(profile _: String) throws {
        throw TokenStoreError.io("denied")
    }

    func status(profile _: String) -> StatusResponse {
        TokenStatus.summarize(TokenSlots(), now: 0)
    }
}

final class SignOutSupersedeTests: XCTestCase {
    private func tmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("so-txn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true
        )
        return dir
    }

    private func liveNow() -> UInt64 { TokenStatus.nowSecs() }

    private func pending(
        _ code: String, profile: String, now: UInt64
    ) -> DeviceAuth.Pending {
        DeviceAuth.Pending(
            deviceCode: code, tokenURL: AuthEndpoints.tokenURL,
            clientID: AuthEndpoints.clientID, createdAt: now,
            expiresIn: 900, interval: 5, profile: profile)
    }

    private func startBody() -> String {
        "{\"device_code\": \"dc-so-1\", \"user_code\": \"ABCD-1234\","
            + " \"verification_uri\": \"https://microsoft.com/devicelogin\","
            + " \"message\": \"open the page\", \"expires_in\": 900,"
            + " \"interval\": 5}"
    }

    // MARK: - P2-B03: one account-qualified sign-out transaction

    /// After the sign-out transaction, a FRESH store instance (no lastSeen
    /// memory) sharing the blob backend sees nothing: the Swift blob, TOML
    /// mirror and read caches retire with the Rust clear, and the logout
    /// marker fails closed instead of deferring to a surviving blob.
    func testSignOutTransactionClearsBlobTOMLAndFreshLoad() throws {
        let dir = try tmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mem = MemoryTokenStore()
        let store = try PersistentTokenStore(blob: mem, configDir: dir)
        var slots = TokenSlots()
        slots.accessToken = StoredTokenValue(
            token: "FIXTURE-AAD", expiresAt: liveNow() + 3600
        )
        slots.refreshToken = "FIXTURE-RT"
        try store.save(slots, profile: "so-txn")
        XCTAssertTrue(store.status(profile: "so-txn").signed_in)

        // The transaction RustCore.signOut runs after the FFI core clear.
        try RustCore.clearSignOutState(profile: "so-txn", store: store)

        // Blob gone, TOML gone (non-default), logout marker present.
        XCTAssertFalse(mem.load(profile: "so-txn").hasAnything)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir
            .appendingPathComponent(TomlConfig.fileName(profile: "so-txn"))
            .path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir
            .appendingPathComponent(
                TomlConfig.fileName(profile: "so-txn") + ".logout"
            ).path))
        // Fresh instance, same shared blob backend: nothing resurrects.
        let fresh = try PersistentTokenStore(blob: mem, configDir: dir)
        XCTAssertFalse(fresh.load(profile: "so-txn").hasAnything)
        XCTAssertFalse(fresh.status(profile: "so-txn").signed_in)
        // The TOML-only status agrees: no split-brain for the UI to read.
        let tomlStatus = try CoreLocal.status(profile: "so-txn", configDir: dir)
        XCTAssertFalse(tomlStatus.signed_in)
    }

    /// A logout-marker failure is loud: sign-out never reports clean with
    /// credentials still on disk.
    func testSignOutClearFailureIsLoud() {
        XCTAssertThrowsError(
            try RustCore.clearSignOutState(
                profile: "so-loud", store: ThrowingClearStore()
            )
        )
        DeviceAuth.Sessions.drop(profile: "so-loud")
    }

    // MARK: - P2-B04: superseded logins/refreshes never write or complete

    /// A new start supersedes other pending sessions for the same profile.
    func testInsertSupersedesSameProfileSessions() {
        let now: UInt64 = 1_700_000_000
        guard let a = DeviceAuth.Sessions.insert(
            pending("code-a", profile: "so-sup", now: now), now: now
        ) else {
            return XCTFail("expected insert a")
        }
        guard let b = DeviceAuth.Sessions.insert(
            pending("code-b", profile: "so-sup", now: now), now: now
        ) else {
            DeviceAuth.Sessions.drop(profile: "so-sup")
            return XCTFail("expected insert b")
        }
        XCTAssertNil(DeviceAuth.Sessions.get(a))
        XCTAssertNotNil(DeviceAuth.Sessions.get(b))
        DeviceAuth.Sessions.drop(profile: "so-sup")
    }

    /// A start that returns after logout is refused: nothing is inserted
    /// under the new epoch, and the stale copy never persists tokens.
    func testStartDuringLogoutDoesNotInsert() async throws {
        let mem = MemoryTokenStore()
        let now: UInt64 = 1_700_000_000
        let fetcher = TxnStubFetcher { _ in
            // Logout lands while the start request is in flight.
            DeviceAuth.Sessions.drop(profile: "so-race")
            return TokenHTTPResponse(status: 200, data: Data(self.startBody().utf8))
        }
        do {
            let d = try await DeviceAuth.deviceStart(
                profile: "so-race", store: mem, fetcher: fetcher,
                now: { now }
            )
            // Bug path: a live session was planted under the new epoch.
            XCTAssertNil(DeviceAuth.Sessions.get(d.session))
            DeviceAuth.Sessions.drop(profile: "so-race")
        } catch {
            guard case CoreCallError.failed(let m) = error,
                  m.hasPrefix("no_session:")
            else {
                return XCTFail("expected no_session supersede, got \(error)")
            }
        }
        XCTAssertFalse(mem.load(profile: "so-race").hasAnything)
        DeviceAuth.Sessions.drop(profile: "so-race")
    }

    /// A refresh whose credential generation moved mid-grants (logout cleared
    /// the RT here) aborts without writing: no resurrection, no success.
    func testRefreshAfterLogoutDoesNotResurrect() async throws {
        let mem = MemoryTokenStore()
        let now: UInt64 = 1_700_000_000
        var seeded = TokenSlots()
        seeded.accessToken = StoredTokenValue(
            token: "FIXTURE-OLD-AAD", expiresAt: now - 100
        )
        seeded.refreshToken = "FIXTURE-RT-OLD"
        try mem.save(seeded, profile: "so-rt")
        var first = true
        let fetcher = TxnStubFetcher { _ in
            if first {
                first = false
                // Logout completes while the AAD grant is in flight.
                try? mem.clear(profile: "so-rt")
                let grantJSON = "{\"access_token\": \"aad-new\","
                    + " \"refresh_token\": \"rt-new\","
                    + " \"expires_in\": 3600}"
                return TokenHTTPResponse(
                    status: 200, data: Data(grantJSON.utf8)
                )
            }
            return TokenHTTPResponse(status: 500, data: Data())
        }
        do {
            _ = try await TokenRefresh.refresh(
                profile: "so-rt", store: mem, fetcher: fetcher,
                now: { now }
            )
            XCTFail("expected superseded throw")
        } catch {
            XCTAssertEqual(
                error as? TokenRefreshError,
                .superseded("refresh superseded by logout or newer login")
            )
        }
        XCTAssertFalse(mem.load(profile: "so-rt").hasAnything)
    }

    /// Compare-and-commit primitive: a current session writes once; a
    /// superseded one writes nothing and reports false.
    func testCommitIfCurrentSkipsSupersededWrite() throws {
        let now: UInt64 = 1_700_000_000
        guard let id = DeviceAuth.Sessions.insert(
            pending("c1", profile: "so-commit", now: now), now: now
        ) else {
            return XCTFail("expected insert")
        }
        var wrote = false
        XCTAssertTrue(
            try DeviceAuth.Sessions.commitIfCurrent(
                id, against: pending("c1", profile: "so-commit", now: now)
            ) { wrote = true }
        )
        XCTAssertTrue(wrote)
        // Logout supersedes: no write, no commit.
        DeviceAuth.Sessions.drop(profile: "so-commit")
        var wrote2 = false
        XCTAssertFalse(
            try DeviceAuth.Sessions.commitIfCurrent(
                id, against: pending("c1", profile: "so-commit", now: now)
            ) { wrote2 = true }
        )
        XCTAssertFalse(wrote2)
        DeviceAuth.Sessions.drop(profile: "so-commit")
    }
}
