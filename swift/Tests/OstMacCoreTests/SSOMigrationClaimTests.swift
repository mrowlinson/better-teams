// SSOMigrationClaimTests.swift — msg-b05 B09: the legacy SSO migration
// claim (once per install) and the canonical per-profile store
// identifier. Pure logic + UserDefaults isolation (no WebKit store,
// no network).
import XCTest

@testable import OstMacCore

final class SSOMigrationClaimTests: XCTestCase {
    func testClaimWonOnceThenReleased() {
        // NOTE: suite name captured for the teardown above.
        let name = "msg-b05-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        defer { d.removePersistentDomain(forName: name) }
        XCTAssertTrue(TeamsFrameSSO.claimSSOMigration(defaults: d), "first loader wins")
        XCTAssertFalse(TeamsFrameSSO.claimSSOMigration(defaults: d), "no second profile migrates")
        TeamsFrameSSO.releaseSSOMigration(defaults: d)
        XCTAssertTrue(TeamsFrameSSO.claimSSOMigration(defaults: d), "a timed-out run retries later")
        TeamsFrameSSO.releaseSSOMigration(defaults: d)
    }

    func testGlobalClaimKeyIsNotPerAccount() {
        XCTAssertEqual(TeamsFrameSSO.ssoMigrationKey, "bt.webStore.ssoMigrated")
        XCTAssertFalse(TeamsFrameSSO.ssoMigrationKey.contains("acct-"))
    }

    func testWebStoreIdentifierIsStableAndAccountBound() {
        let a = TeamsFrameConfig.webStoreIdentifier(for: "msg-b05-alice")
        let b = TeamsFrameConfig.webStoreIdentifier(for: "msg-b05-bob")
        XCTAssertNotEqual(a, b, "one account's jar never loads for another")
        XCTAssertEqual(a, TeamsFrameConfig.webStoreIdentifier(for: "msg-b05-alice"),
                       "stable across launches")
        UserDefaults.standard.removeObject(forKey: "bt.webStore.msg-b05-alice")
        UserDefaults.standard.removeObject(forKey: "bt.webStore.msg-b05-bob")
    }
}
