// MsgP2aRegressionTests.swift — message.md Part 2 §2 High rows 1-4.
//
// Each test fails on the unfixed tree and passes post-fix (verified via
// the patch-dance in tmp/msg-p2a/notes). Offline fixtures only.
import XCTest

@testable import OstMacCore

private let p2aNow: UInt64 = 1_800_000_000

// MARK: - stubs

/// Refresh fetcher with controllable grants + a small per-post suspension
/// so concurrent callers genuinely overlap (deterministic coalescing test).
private final class P2AGrantStub: TokenRefreshFetcher, @unchecked Sendable {
    private let lock = NSLock()
    struct Call: Sendable { let url: String; let body: Data }
    private var _calls: [Call] = []
    var grants: [String: (access: String, rotatedRT: String?)] = [:]
    var failScopes: Set<String> = []
    var status = 200
    var authzStatus = 200

    var calls: [Call] { lock.withLock { _calls } }
    var aadPosts: Int {
        calls.filter {
            $0.url == AuthEndpoints.tokenURL
                && P2AForm.scope(of: $0.body).hasPrefix(AuthEndpoints.scopeAAD)
        }.count
    }

    func post(url: URL, headers: [String: String], body: Data) async throws
        -> TokenHTTPResponse
    {
        try? await Task.sleep(nanoseconds: 20_000_000)
        lock.withLock { _calls.append(Call(url: url.absoluteString, body: body)) }
        if url.absoluteString == AuthEndpoints.authzWorkURL {
            if authzStatus != 200 {
                return TokenHTTPResponse(status: authzStatus, data: Data())
            }
            let obj: [String: Any] = ["tokens": ["skypeToken": "FIXTURE-SKYPE"]]
            let data = try! JSONSerialization.data(withJSONObject: obj)
            return TokenHTTPResponse(status: 200, data: data)
        }
        let aud = P2AForm.scope(of: body)
            .replacingOccurrences(of: " offline_access", with: "")
        if failScopes.contains(aud) {
            return TokenHTTPResponse(status: 500, data: Data())
        }
        let g = grants[aud] ?? (access: "FIXTURE-\(aud)", rotatedRT: nil)
        var obj: [String: Any] = ["access_token": g.access, "expires_in": 3600]
        if let rt = g.rotatedRT { obj["refresh_token"] = rt }
        return TokenHTTPResponse(
            status: status,
            data: try! JSONSerialization.data(withJSONObject: obj))
    }
}

private enum P2AForm {
    static func scope(of body: Data) -> String {
        let s = String(data: body, encoding: .utf8) ?? ""
        for part in s.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == "scope" {
                return String(kv[1]).removingPercentEncoding ?? ""
            }
        }
        return ""
    }

    static func value(of body: Data, param: String) -> String? {
        let s = String(data: body, encoding: .utf8) ?? ""
        for part in s.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == param {
                return String(kv[1]).removingPercentEncoding
            }
        }
        return nil
    }

    static func rawValue(of body: Data, param: String) -> String? {
        let s = String(data: body, encoding: .utf8) ?? ""
        for part in s.split(separator: "&") {
            let ks = String(part)
            if ks.hasPrefix(param + "=") {
                return String(ks.dropFirst(param.count + 1))
            }
        }
        return nil
    }
}

private struct P2AApiStub: TeamsAuthFetcher, Sendable {
    func send(
        method: String, url: URL, headers: [String: String], body: Data?
    ) async throws -> AuthHTTPResponse {
        AuthHTTPResponse(status: 200, data: Data("{}\n".utf8))
    }
}

private struct P2AGetStub: ReadFetcher, Sendable {
    func get(url: URL, headers: [String: String]) throws -> ReadHTTPResponse {
        ReadHTTPResponse(status: 200, data: Data())
    }
}

/// Blob store failing the first `failSaves` saves (then working).
private final class P2AFlakyBlob: TokenStore, @unchecked Sendable {
    private let inner = MemoryTokenStore()
    var failSaves: Int
    init(failSaves: Int) { self.failSaves = failSaves }
    func load(profile: String) -> TokenSlots { inner.load(profile: profile) }
    func save(_ slots: TokenSlots, profile: String) throws {
        if failSaves > 0 {
            failSaves -= 1
            throw TokenStoreError.io("FIXTURE denied")
        }
        try inner.save(slots, profile: profile)
    }

    func clear(profile: String) throws { try inner.clear(profile: profile) }
    func status(profile: String) -> StatusResponse {
        inner.status(profile: profile)
    }
}

// MARK: - row 1: canonical ids / namespaces

final class MsgP2aIDTests: XCTestCase {
    func testMemoryStoreAliasesShareOneSlot() throws {
        // "a/b" and "a_b" share one TOML file: the store must too.
        let store = MemoryTokenStore()
        var s = TokenSlots()
        s.refreshToken = "FIXTURE-RT"
        try store.save(s, profile: "a/b")
        XCTAssertEqual(store.load(profile: "a_b").refreshToken, "FIXTURE-RT")
    }

    func testPhotoDirIsCanonical() {
        // Case variants, truncation, and ".." no longer collide.
        XCTAssertNotEqual(
            ProfilePhotoStore.safeProfileDir("Alice"),
            ProfilePhotoStore.safeProfileDir("alice"))
        let longA = String(repeating: "a", count: 200) + "1"
        let longB = String(repeating: "a", count: 200) + "2"
        XCTAssertNotEqual(
            ProfilePhotoStore.safeProfileDir(longA),
            ProfilePhotoStore.safeProfileDir(longB))
        XCTAssertNotEqual(
            ProfilePhotoStore.safeProfileDir(".."),
            ProfilePhotoStore.safeProfileDir("default"))
        XCTAssertNotEqual(
            ProfilePhotoStore.safeProfileDir("quarantined"),
            "scheduled-quarantined")
        for hostile in ["../../etc", "", "   ", "a/b\\c"] {
            let safe = ProfilePhotoStore.safeProfileDir(hostile)
            XCTAssertFalse(safe.isEmpty, hostile)
            XCTAssertFalse(safe.contains("/"), hostile)
            XCTAssertFalse(safe.contains("\\"), hostile)
        }
        XCTAssertEqual(
            ProfilePhotoStore.safeProfileDir("alice@contoso.com"),
            ProfilePhotoStore.safeProfileDir("alice@contoso.com"))
    }

    func testQueuePathsAreCanonical() {
        XCTAssertNotEqual(
            ScheduledSendStore.queuePath(for: "a/b", siblingOf: "/t/scheduled.json"),
            ScheduledSendStore.queuePath(for: "a_b", siblingOf: "/t/scheduled.json"))
        // Reserved "quarantined" must not generate the quarantine filename.
        XCTAssertNotEqual(
            (ScheduledSendStore.queuePath(for: "quarantined", siblingOf: "/t/scheduled.json") as NSString).lastPathComponent,
            "scheduled-quarantined.json")
        XCTAssertNotEqual(
            ScheduledSendStore.queuePath(for: "quarantined", siblingOf: "/t/x.json"),
            ScheduledSendStore.quarantinePath(siblingOf: "/t/x.json"))
        XCTAssertEqual(
            ScheduledSendStore.queuePath(for: "acct-A", siblingOf: "/t/scheduled.json"),
            ScheduledSendStore.queuePath(for: "acct-A", siblingOf: "/t/scheduled.json"))
    }

    func testKeychainAccountsDocumentRustOwnedAliasing() {
        // The default fold + sanitize aliasing is Rust-owned interop
        // (config_path_for): Swift must match it, not diverge from it.
        XCTAssertEqual(
            KeychainTokenStore.account(profile: "Default"), "profile:default")
        XCTAssertEqual(
            KeychainTokenStore.account(profile: "a/b"),
            KeychainTokenStore.account(profile: "a_b"))
    }

    func testQueueLegacyFileMigrates() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p2a-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sibling = dir.appendingPathComponent("scheduled.json").path
        // Legacy per-account file with one live item.
        let legacy = dir.appendingPathComponent("scheduled-acct-A.json").path
        let fireAt = Date(timeIntervalSince1970: 1_800_003_600)
        let item = ScheduledItem(
            chatID: "19:a", chatName: "A", text: "hi", fireAt: fireAt,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            accountID: "acct-A")
        try JSONEncoder().encode([item]).write(to: URL(fileURLWithPath: legacy))
        // Binding the account migrates the legacy file onto the
        // canonical path; the item stays live under the same account.
        let store = await ScheduledSendStore(path: sibling, accountID: "acct-A")
        let items = await MainActor.run { store.items }
        XCTAssertEqual(items.map(\.text), ["hi"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy))
        let livePath: String = await MainActor.run { store.path }
        XCTAssertTrue(FileManager.default.fileExists(atPath: livePath))
    }

}

// MARK: - row 2: form-encoding, rotations, singleflight

final class MsgP2aRefreshTests: XCTestCase {
    private func expiredSeed(rt: String) -> TokenSlots {
        var s = TokenSlots()
        s.accessToken = StoredTokenValue(token: "FIXTURE-OLD", expiresAt: p2aNow - 100)
        s.graphToken = StoredTokenValue(token: "FIXTURE-GO", expiresAt: p2aNow - 100)
        s.refreshToken = rt
        return s
    }

    func testGrantFormEncodesLiteralPlus() async throws {
        let store = MemoryTokenStore(now: { p2aNow })
        try store.save(expiredSeed(rt: "A+B"), profile: "p2a-plus")
        let rf = P2AGrantStub()
        rf.grants = [AuthEndpoints.scopeAAD: (access: "AAD", rotatedRT: nil)]
        let plusOK = try await TokenRefresh.refresh(
            profile: "p2a-plus", store: store, fetcher: rf, now: { p2aNow })
        XCTAssertTrue(plusOK)
        let aad = rf.calls.first(where: {
            $0.url == AuthEndpoints.tokenURL
                && P2AForm.scope(of: $0.body).hasPrefix(AuthEndpoints.scopeAAD)
        })!
        // A literal + must arrive as %2B (a bare + decodes as a space).
        XCTAssertTrue(
            P2AForm.rawValue(of: aad.body, param: "refresh_token") == "A%2BB",
            String(data: aad.body, encoding: .utf8) ?? "")
    }

    func testDerivedRotationsAreAdopted() async throws {
        let store = MemoryTokenStore(now: { p2aNow })
        try store.save(expiredSeed(rt: "RT-OLD"), profile: "p2a-rot")
        let rf = P2AGrantStub()
        rf.grants = [
            AuthEndpoints.scopeAAD: (access: "AAD", rotatedRT: "RT-NEW"),
            AuthEndpoints.scopeGraph: (access: "G", rotatedRT: "RT-G2"),
            AuthEndpoints.scopeIC3: (access: "I", rotatedRT: nil),
            AuthEndpoints.scopeRecorder: (access: "R", rotatedRT: nil),
        ]
        let rotOK = try await TokenRefresh.refresh(
            profile: "p2a-rot", store: store, fetcher: rf, now: { p2aNow })
        XCTAssertTrue(rotOK)
        // Later grants chain the derived rotation, and the final commit
        // keeps the newest RT the server issued.
        let ic3 = rf.calls.first(where: {
            $0.url == AuthEndpoints.tokenURL
                && P2AForm.scope(of: $0.body).hasPrefix(AuthEndpoints.scopeIC3)
        })!
        XCTAssertEqual(P2AForm.value(of: ic3.body, param: "refresh_token"), "RT-G2")
        XCTAssertEqual(store.load(profile: "p2a-rot").refreshToken, "RT-G2")
    }

    func testPromptPersistSurvivesFanOutSaveFailure() async throws {
        let blob = P2AFlakyBlob(failSaves: 0)
        try blob.save(expiredSeed(rt: "RT-OLD"), profile: "p2a-prompt")
        blob.failSaves = 0
        // Fail only the FINAL save: prompt save (#1) lands, final (#2) throws.
        let counting = P2ACountingFail(blob: blob, failOn: [2])
        let rf = P2AGrantStub()
        rf.grants = [AuthEndpoints.scopeAAD: (access: "AAD2", rotatedRT: "RT-NEW2")]
        do {
            _ = try await TokenRefresh.refresh(
                profile: "p2a-prompt", store: counting, fetcher: rf,
                now: { p2aNow })
            XCTFail("expected persist throw")
        } catch let e as TokenRefreshError {
            if case .persist = e {} else { XCTFail("expected .persist, got \(e)") }
        }
        // The rotation was already committed before the fan-out failed.
        let kept = blob.load(profile: "p2a-prompt")
        XCTAssertEqual(kept.accessToken?.token, "AAD2")
        XCTAssertEqual(kept.refreshToken, "RT-NEW2")
    }

    func testConcurrentBuildsCoalesceOnShared() async throws {
        let store = MemoryTokenStore(now: { p2aNow })
        try store.save(expiredSeed(rt: "RT-OLD"), profile: "p2a-coalesce")
        let rf = P2AGrantStub()
        rf.grants = [AuthEndpoints.scopeAAD: (access: "AAD", rotatedRT: "RT-N")]
        let api = P2AApiStub()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 2 {
                group.addTask {
                    _ = try await TeamsAuthClient.build(
                        profile: "p2a-coalesce", store: store,
                        refreshFetcher: rf, apiFetcher: api, now: { p2aNow })
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(rf.aadPosts, 1, "one grant, not one per caller")
    }

    func testSkypeReadDoesNotNeedGraph() throws {
        // Needed-audience lock: a Skype read with valid AAD + Skype must
        // succeed even when Graph is missing and its grant keeps failing.
        var s = TokenSlots()
        s.accessToken = StoredTokenValue(token: "AAD", expiresAt: p2aNow + 3600)
        s.skypeToken = StoredTokenValue(token: "SK", expiresAt: p2aNow + 3600)
        s.refreshToken = "RT"
        let store = MemoryTokenStore(now: { p2aNow })
        try store.save(s, profile: "p2a-skype")
        let rf = P2AGrantStub()
        // Graph stays missing and unmintable; AAD succeeds so the
        // refresh (needed-audience best-effort fan-out) still lands.
        rf.failScopes = [AuthEndpoints.scopeGraph]
        rf.authzStatus = 500 // no Skype mint: the seeded slot must survive
        let ctx = ReadContext(
            store: store, http: P2AGetStub(), refresher: rf, now: { p2aNow })
        let slots = try CoreReads.ensureFresh(
            profile: "p2a-skype", code: "skype", ctx: ctx)
        XCTAssertEqual(slots.skypeToken?.token, "SK")
    }
}

/// Counts saves; throws on the configured 1-based save indices.
private final class P2ACountingFail: TokenStore, @unchecked Sendable {
    private let blob: P2AFlakyBlob
    private let failOn: Set<Int>
    private var n = 0
    init(blob: P2AFlakyBlob, failOn: Set<Int>) {
        self.blob = blob
        self.failOn = failOn
    }

    func load(profile: String) -> TokenSlots { blob.load(profile: profile) }
    func save(_ slots: TokenSlots, profile: String) throws {
        n += 1
        if failOn.contains(n) { throw TokenStoreError.io("FIXTURE save denied") }
        try blob.save(slots, profile: profile)
    }

    func clear(profile: String) throws { try blob.clear(profile: profile) }
    func status(profile: String) -> StatusResponse {
        blob.status(profile: profile)
    }
}

// MARK: - row 3: failed imports, tombstone dir

final class MsgP2aStoreTests: XCTestCase {
    private func tmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p2a-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func seedTOML(_ body: String, profile: String, dir: URL) throws {
        let name = TomlConfig.normalize(profile)
        let file = name.compare(
            TomlConfig.defaultProfile, options: .caseInsensitive) == .orderedSame
            ? "config.toml" : "config-\(TomlConfig.sanitize(name)).toml"
        try Data(body.utf8).write(
            to: dir.appendingPathComponent(file), options: .atomic)
    }

    func testFailedImportRetriesOnNextLoad() throws {
        let dir = try tmpDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try seedTOML(
            "[access_token]\ntoken = \"FROM-TOML\"\n", profile: "p2a-retry",
            dir: dir)
        // The blob holds an OLDER nonempty generation (so the empty-blob
        // one-time-import fallback cannot mask the bug).
        let blob = P2AFlakyBlob(failSaves: 0)
        var old = TokenSlots()
        old.accessToken = StoredTokenValue(token: "OLD-BLOB")
        try blob.save(old, profile: "p2a-retry")
        blob.failSaves = 1
        let store = try PersistentTokenStore(
            blob: blob, configDir: dir, now: { p2aNow })
        // First load returns the import but cannot persist it (denied).
        XCTAssertEqual(
            store.load(profile: "p2a-retry").accessToken?.token, "FROM-TOML")
        XCTAssertEqual(
            blob.load(profile: "p2a-retry").accessToken?.token, "OLD-BLOB")
        // The failed import is NOT marked synchronized: the next load
        // retries it instead of serving the stale blob as current.
        XCTAssertEqual(
            store.load(profile: "p2a-retry").accessToken?.token, "FROM-TOML")
        XCTAssertEqual(
            blob.load(profile: "p2a-retry").accessToken?.token, "FROM-TOML")
    }

    func testClearWorksWithMissingParentDir() throws {
        let base = try tmpDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let missing = base.appendingPathComponent("never-created")
        let blob = P2AFlakyBlob(failSaves: 0)
        var s = TokenSlots()
        s.refreshToken = "RT"
        try blob.save(s, profile: "p2a-ghost")
        let store = try PersistentTokenStore(
            blob: blob, configDir: missing, now: { p2aNow })
        // No throw even though the config dir never existed; the logout
        // marker is still recorded.
        try store.clear(profile: "p2a-ghost")
        XCTAssertFalse(blob.load(profile: "p2a-ghost").hasAnything)
        XCTAssertEqual(
            store.load(profile: "p2a-ghost").refreshToken, nil)
    }
}

// MARK: - row 4: blank credentials, strict TOML

final class MsgP2aParserTests: XCTestCase {
    private func status(of body: String) throws -> StatusResponse {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p2a-toml-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(body.utf8).write(
            to: dir.appendingPathComponent("config-p2a.toml"), options: .atomic)
        let json = TomlConfig.statusJSON(
            profile: "p2a", configDir: dir, now: p2aNow)
        return try JSONDecoder().decode(
            StatusResponse.self, from: Data(json.utf8))
    }

    func testBlankTokensAreNeverSignedIn() throws {
        for blank in ["", "   ", " \t "] {
            let doc = "[access_token]\ntoken = \"\(blank)\"\n"
            let st = try status(of: doc)
            XCTAssertFalse(st.signed_in, "blank <\(blank.debugDescription)>")
            XCTAssertFalse(st.tokens.aad.present)
        }
        // Extraction path agrees: blank decodes but never presents.
        let slots = try TokenTOML.parse("[access_token]\ntoken = \"   \"\n")
        let st = TokenStatus.summarize(slots, now: p2aNow)
        XCTAssertFalse(st.signed_in)
        XCTAssertFalse(st.tokens.aad.present)
        var rt = TokenSlots()
        rt.accessToken = StoredTokenValue(token: "AAD", expiresAt: p2aNow + 60)
        rt.refreshToken = "  "
        XCTAssertFalse(
            TokenStatus.summarize(rt, now: p2aNow).tokens.refresh_present)
    }

    func testBalancedRejectsMismatchAndTrailingJunk() {
        XCTAssertThrowsError(
            try TomlConfig.parse("unknown_key = [}\nrefresh_token = \"x\"\n"))
        XCTAssertThrowsError(
            try TomlConfig.parse("unknown_key = [1] junk\nrefresh_token = \"x\"\n"))
        XCTAssertNoThrow(
            try TomlConfig.parse("unknown_key = [1, 2]\nrefresh_token = \"x\"\n"))
        XCTAssertNoThrow(
            try TomlConfig.parse(
                "unknown_key = {a = [1]}\nrefresh_token = \"x\"\n"))
    }

    func testQuotedKeysWithSpacesParse() throws {
        // TOML-legal quoted keys no longer reject the whole document;
        // unknown ones stay ignored, known ones keep working.
        let doc = "\"my key\" = 1\nrefresh_token = \"x\"\n"
        let snap = try TomlConfig.parse(doc)
        XCTAssertTrue(snap.refreshPresent)
        let extracted = try TokenTOML.parse(doc)
        XCTAssertEqual(extracted.refreshToken, "x")
    }
}
