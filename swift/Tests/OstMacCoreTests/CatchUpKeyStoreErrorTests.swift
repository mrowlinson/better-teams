// CatchUpKeyStoreErrorTests.swift — review-sec4 (S10): typed key-store
// failures, verify-then-scrub migration, no secret rewrite on unrelated
// edits. Synthetic throwing stores only; never the real keychain.
import XCTest

@testable import OstMacCore

/// Scriptable throwing key store: proves the store treats locked reads
/// as failures (never "no key") and duplicate-item races as verifiable.
private final class ScriptKeyStore: CatchUpKeyStore, @unchecked Sendable {
    var key: String?
    var loadError: KeyStoreError?
    var saveErrors: [KeyStoreError] = []
    /// When true, a scripted save error still lands the value first
    /// (models losing a creation race to a writer with the same value).
    var writeThroughOnSaveError = false
    var loads = 0
    var saves = 0

    func load() throws -> String? {
        loads += 1
        if let e = loadError { throw e }
        return key
    }

    func save(_ key: String) throws {
        saves += 1
        if writeThroughOnSaveError { self.key = key.isEmpty ? nil : key }
        if !saveErrors.isEmpty { throw saveErrors.removeFirst() }
        self.key = key.isEmpty ? nil : key
    }

    func clear() throws { key = nil }
}

@MainActor
final class CatchUpKeyStoreErrorTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "test-catchup-s10-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        // S9 execution gate (merged main): key-needing summarize runs
        // behind the hidden deprecated-providers flag, like CatchUpTests.
        defaults.set(true, forKey: CatchUp.deprecatedProvidersKey)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func thread(_ n: Int) -> [ChatMessage] {
        (1 ... n).map {
            ChatMessage(
                id: "m\($0)", sender: "User \($0 % 3)",
                timestamp: "2026-09-22T09:0\($0 % 10):00Z",
                content: "message number \($0)")
        }
    }

    // MARK: - locked keychain

    /// A denied read records a typed error and leaves the key state
    /// unknown: an unrelated config edit must not wipe the stored key.
    func testLockedReadLeavesKeyUnknownAndBlocksWipe() {
        let keys = ScriptKeyStore()
        keys.key = "zk"
        keys.loadError = .accessDenied(-25293)
        let store = CatchUpStore(defaults: defaults, keyStore: keys)
        store.ensureKeyLoaded()
        XCTAssertEqual(store.config.apiKey, "")
        XCTAssertEqual(store.keyError, .accessDenied(-25293))
        // Unrelated edit: no keychain write, stored key intact.
        store.selectProvider(.openAICompatible)
        XCTAssertEqual(keys.saves, 0)
        XCTAssertEqual(keys.key, "zk")
        // Unlocking heals on the next trigger (no restart needed).
        keys.loadError = nil
        store.ensureKeyLoaded()
        XCTAssertEqual(store.config.apiKey, "zk")
        XCTAssertNil(store.keyError)
    }

    /// A locked keychain at run time fails as a keychain failure, not
    /// as a misleading "missing key".
    func testLockedSummarizeReportsKeyStoreNotMissingKey() async {
        let keys = ScriptKeyStore()
        keys.key = "zk"
        keys.loadError = .accessDenied(-25293)
        let mock = CatchUpCannedTransport(stub: "SHOULD NOT APPEAR")
        let store = CatchUpStore(
            transport: mock, defaults: defaults, keyStore: keys)
        store.adopt(CatchUpConfig(provider: .openAICompatible, enabled: true, apiKey: ""))
        await store.summarize(messages: thread(5))
        XCTAssertTrue(mock.prompts.isEmpty)
        XCTAssertEqual(store.lastError, .keyStore("accessDenied(-25293)"))
        if case let .failed(message) = store.state {
            XCTAssertTrue(message.contains("keychain"), "got: \(message)")
        } else {
            XCTFail("expected failure, got \(store.state)")
        }
    }

    /// Migration fails closed on a locked keychain: the legacy copy
    /// survives, nothing is adopted, and unlocking migrates cleanly.
    func testMigrationFailsClosedWhenKeychainLocked() {
        defaults.set("legacy-k", forKey: "catchup.apiKey")
        let keys = ScriptKeyStore()
        keys.loadError = .accessDenied(-25293)
        let store = CatchUpStore(defaults: defaults, keyStore: keys)
        store.ensureKeyLoaded()
        XCTAssertEqual(store.config.apiKey, "")
        XCTAssertEqual(defaults.string(forKey: "catchup.apiKey"), "legacy-k")
        XCTAssertEqual(store.keyError, .accessDenied(-25293))
        keys.loadError = nil
        store.ensureKeyLoaded()
        XCTAssertEqual(store.config.apiKey, "legacy-k")
        XCTAssertNil(defaults.string(forKey: "catchup.apiKey"))
        XCTAssertNil(store.keyError)
    }

    // MARK: - duplicate item + interrupted migration

    /// A duplicate-item race during migration resolves via read-back:
    /// the add reported a lost creation race but the slot holds the
    /// value, so migration verifies and scrubs instead of failing.
    func testDuplicateItemMigrationVerifiesViaReadback() {
        defaults.set("legacy-k", forKey: "catchup.apiKey")
        let keys = ScriptKeyStore()
        keys.saveErrors = [.duplicateItem]
        keys.writeThroughOnSaveError = true // value landed despite the race
        let store = CatchUpStore(defaults: defaults, keyStore: keys)
        store.ensureKeyLoaded()
        XCTAssertEqual(store.config.apiKey, "legacy-k")
        XCTAssertNil(defaults.string(forKey: "catchup.apiKey"))
        XCTAssertNil(store.keyError)
    }

    /// A stale legacy copy never survives a verified keychain read —
    /// whether it matches an interrupted migration or differs (the
    /// keychain already superseded it).
    func testStaleLegacyScrubbedAfterVerifiedRead() {
        for (legacy, stored) in [("legacy-k", "legacy-k"), ("old-k", "new-k")] {
            defaults.set(legacy, forKey: "catchup.apiKey")
            let keys = ScriptKeyStore()
            keys.key = stored
            let store = CatchUpStore(defaults: defaults, keyStore: keys)
            store.ensureKeyLoaded()
            XCTAssertEqual(store.config.apiKey, stored, "legacy \(legacy)")
            XCTAssertNil(defaults.string(forKey: "catchup.apiKey"), "legacy \(legacy)")
            XCTAssertNil(store.keyError)
        }
    }

    // MARK: - no secret rewrite on unrelated edits

    /// Post-load config edits (provider, mode, endpoint) never touch
    /// the key store; only an actual secret change persists.
    func testUnrelatedEditsNeverRewriteSecret() {
        let keys = ScriptKeyStore()
        keys.key = "zk"
        let store = CatchUpStore(defaults: defaults, keyStore: keys)
        store.ensureKeyLoaded()
        let baseSaves = keys.saves
        let baseLoads = keys.loads
        store.selectProvider(.openCodeCLI)
        store.selectProvider(.openAICompatible)
        store.adopt(CatchUpConfig(
            provider: .openAICompatible, enabled: true,
            baseURL: "https://x/v1", model: "mm", apiKey: "zk"))
        XCTAssertEqual(keys.saves, baseSaves)
        XCTAssertEqual(keys.loads, baseLoads)
        XCTAssertEqual(keys.key, "zk")
        // An actual secret change still persists (verified by read-back).
        store.adopt(CatchUpConfig(
            provider: .openAICompatible, enabled: true,
            baseURL: "https://x/v1", model: "mm", apiKey: "k2"))
        XCTAssertEqual(keys.saves, baseSaves + 1)
        XCTAssertEqual(keys.key, "k2")
        XCTAssertNil(store.keyError)
    }

    /// A failed secret write records the error without poisoning the
    /// tracker: the next save retries and heals.
    func testFailedWriteRetriesOnNextSave() {
        let keys = ScriptKeyStore()
        let store = CatchUpStore(defaults: defaults, keyStore: keys)
        keys.saveErrors = [.saveFailed(-25293)]
        store.adopt(CatchUpConfig(enabled: true, apiKey: "k"))
        XCTAssertEqual(store.keyError, .saveFailed(-25293))
        XCTAssertNil(keys.key)
        // Unrelated edit retries the pending secret (heals on unlock).
        store.selectProvider(.openAICompatible)
        XCTAssertEqual(keys.key, "k")
        XCTAssertNil(store.keyError)
    }

    // MARK: - Klipy typed errors

    /// Klipy mirrors the contract: a locked read throws (never ""),
    /// and a failed save throws instead of confirming.
    func testKlipyLockedReadThrows() {
        struct LockedKlipy: KlipyKeyStore {
            func load() throws -> String? { throw KeyStoreError.accessDenied(-25293) }
            func save(_ key: String) throws { throw KeyStoreError.saveFailed(-25293) }
            func clear() throws { throw KeyStoreError.deleteFailed(-25293) }
        }
        XCTAssertThrowsError(try KlipyClient.storedKey(store: LockedKlipy())) { e in
            XCTAssertEqual(e as? KeyStoreError, .accessDenied(-25293))
        }
        XCTAssertThrowsError(try KlipyClient.saveKey("k", store: LockedKlipy()))
    }
}
