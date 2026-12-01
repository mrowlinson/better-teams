// ReviewSec2HardeningTests.swift — lane review-sec2: unit proofs for the
// new S5/S6 helpers (post-fix API: checked conversions, overflow-fail-closed
// expiry, VM per-iteration delay wiring). Synthetic data only.
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewSec2HardeningTests: XCTestCase {
    func testCheckedIntFallsBackInsteadOfTrapping() {
        XCTAssertEqual(DeviceAuth.checkedInt(5, fallback: 7), 5)
        XCTAssertEqual(
            DeviceAuth.checkedInt(UInt64(Int.max), fallback: 7), Int.max
        )
        XCTAssertEqual(DeviceAuth.checkedInt(.max, fallback: 7), 7)
    }

    func testExpiryAdditionOverflowFailsClosed() {
        // Absurd server lifetime must expire immediately, never trap.
        let tok = StoredTokenValue(token: "FIXTURE-X", now: .max, expiresIn: 1)
        XCTAssertEqual(tok.expiresAt, .max)
        XCTAssertTrue(tok.isExpired(now: .max))
        // Overflow-safe session expiry: ancient sessions stay expired at
        // extreme clocks, and near-max clocks subtract without wrapping.
        let ancient = DeviceAuth.Pending(
            deviceCode: "dc-x", tokenURL: AuthEndpoints.tokenURL,
            clientID: AuthEndpoints.clientID, createdAt: 100,
            expiresIn: 10, interval: 5, profile: "hardening")
        XCTAssertTrue(DeviceAuth.Sessions.expired(ancient, now: .max))
        let fresh = DeviceAuth.Pending(
            deviceCode: "dc-y", tokenURL: AuthEndpoints.tokenURL,
            clientID: AuthEndpoints.clientID, createdAt: .max - 1,
            expiresIn: 10, interval: 5, profile: "hardening")
        XCTAssertFalse(DeviceAuth.Sessions.expired(fresh, now: .max - 1))
        XCTAssertFalse(DeviceAuth.Sessions.expired(fresh, now: .max))
    }

    func testPollDelayFollowsServerInterval() async {
        // VM wiring: each pending poll response re-seeds the loop delay.
        let start = DeviceStart(
            ok: true, session: "dc-hardening",
            verification_uri: "https://example.com/device",
            user_code: "WXYZ-9999", message: "m",
            expires_in: 900, interval: 5)
        let vm = AuthViewModel(
            start: { start },
            poll: { _ in DevicePoll(
                ok: true, status: "pending", interval: 40, tokens: nil) })
        await vm.signIn()
        vm.startChecking()
        XCTAssertEqual(vm.currentPollDelay, 5)
        await vm.pollOnce()
        XCTAssertEqual(vm.currentPollDelay, 40)
        vm.stopPolling()
        guard case let .polling(_, attempts) = vm.state else {
            return XCTFail("expected polling, got \(vm.state)")
        }
        XCTAssertEqual(attempts, 1)
    }
}
