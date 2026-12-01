// ReviewAcc1RegressionTests.swift — review-acc1 A1/A2 regression proof.
//
// STASH-PROOF: this file uses ONLY pre-existing API (AccountProfileGate,
// DirectAccountCoreRunner, ProfileResponse). Run it against the UNFIXED
// code (git stash the tracked Sources changes; this untracked file stays)
// to prove each test fails pre-fix and passes post-fix.
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewAcc1RegressionTests: XCTestCase {
    enum FlipBoom: Error { case fail }

    func profile(id: String, ok: Bool = true) -> ProfileResponse {
        try! JSONDecoder().decode(
            ProfileResponse.self,
            from: #"{"ok":\#(ok ? "true" : "false"),"profile":"\#(id)"}"#
                .data(using: .utf8)!)
    }

    // MARK: - A1: the direct runner must not ignore an explicit account

    func testDirectRunnerThrowsOnExplicitAccount() throws {
        let r = DirectAccountCoreRunner()
        XCTAssertThrowsError(try r.run({ 3 }, accountID: "acct-b"))
    }

    // MARK: - A2: unknown profile refuses explicit ops

    func testUnseededGateRefusesExplicitOp() throws {
        let gate = AccountProfileGate()
        var flips: [String] = []
        XCTAssertThrowsError(
            try gate.run(under: "acct-b", { 7 }) {
                flips.append($0)
                return self.profile(id: $0)
            }
        )
        XCTAssertTrue(flips.isEmpty)
    }

    // MARK: - A2: failed flip-back throws instead of recording-and-returning

    func testFlipBackDoubleFailureThrows() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        var flips: [String] = []
        XCTAssertThrowsError(
            try gate.run(under: "acct-b", { "ok" }) {
                flips.append($0)
                if $0 == "acct-a" { throw FlipBoom.fail }
                return self.profile(id: $0)
            }
        )
        XCTAssertEqual(flips, ["acct-b", "acct-a", "acct-a"])
    }

    // MARK: - A2: bogus flip answers are rejected

    func testSetActiveRejectsNotOkResponse() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        XCTAssertThrowsError(
            try gate.setActive("acct-b") { _ in
                self.profile(id: "acct-b", ok: false)
            }
        )
        XCTAssertEqual(gate.activeID, "acct-a")
    }

    func testSetActiveRejectsWrongProfileResponse() throws {
        let gate = AccountProfileGate()
        gate.seed("acct-a")
        XCTAssertThrowsError(
            try gate.setActive("acct-b") { _ in
                self.profile(id: "acct-a")
            }
        )
        XCTAssertEqual(gate.activeID, "acct-a")
    }
}
