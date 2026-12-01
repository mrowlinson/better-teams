// MsgS2cTests.swift — msg-s2c lane: regression tests for message.md
// Part 1 §2 High rows 9-13 (lobby/presence binding, reminders,
// device-code polling, browser session ownership, sign-in teardown).
import XCTest

@testable import OstMacCore

private final class S2CBox: @unchecked Sendable {
    private let lock = NSLock()
    var values: [String] = []
    func append(_ s: String) {
        lock.lock()
        defer { lock.unlock() }
        values.append(s)
    }
}

private final class S2CGate: @unchecked Sendable {
    private let lock = NSLock()
    private var _entered = false
    private var _released = false
    func markEntered() {
        lock.lock()
        _entered = true
        lock.unlock()
    }

    var entered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _entered
    }

    func release() {
        lock.lock()
        _released = true
        lock.unlock()
    }

    func wait() {
        while true {
            lock.lock()
            let go = _released
            lock.unlock()
            if go { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
}

private func s2cDeviceStart(session: String, expiresIn: Int = 900) -> DeviceStart {
    DeviceStart(
        ok: true, session: session,
        verification_uri: "https://example.com/device",
        user_code: "WXYZ-9999", message: "m",
        expires_in: expiresIn, interval: 5)
}

@MainActor
final class MsgS2cAuthTests: XCTestCase {
    // Row 12: an account-wide status sweep must not clobber a device
    // flow in progress on this VM.
    func testRefreshStatusKeepsDeviceFlow() async {
        let vm = AuthViewModel(
            status: { AuthTests.status(signedIn: true) },
            start: { AuthTests.start() })
        await vm.signIn()
        guard case .code = vm.state else {
            return XCTFail("expected code, got \(vm.state)")
        }
        await vm.refreshStatus()
        guard case .code = vm.state else {
            return XCTFail("refreshStatus clobbered the device flow: \(vm.state)")
        }
        vm.stopPolling()
    }

    // Row 12: starting from .browser replaces (not no-ops): the prior
    // core session is cancelled first.
    func testBrowserReplaceCancelsPriorSession() async {
        let cancels = S2CBox()
        let starts = S2CBox()
        let vm = AuthViewModel(
            browserStart: {
                starts.append("start")
                return BrowserAuthTests.browserStart()
            },
            browserCancel: {
                cancels.append($0)
                return BrowserAuthTests.browserCancel()
            })
        await vm.startBrowserSignIn()
        guard case .browser = vm.state else {
            return XCTFail("expected browser, got \(vm.state)")
        }
        await vm.startBrowserSignIn()
        guard case .browser = vm.state else {
            return XCTFail("replacement start left the flow: \(vm.state)")
        }
        await vm.browserCancelTask?.value
        XCTAssertEqual(cancels.values, ["ba-1"], "the superseded session must be cancelled")
    }

    // Row 12: a failed browser completion disposes its session (no
    // cancel path will ever see it again).
    func testFailedBrowserCompleteDisposesSession() async {
        let cancels = S2CBox()
        let vm = AuthViewModel(
            status: { AuthTests.status(signedIn: false) },
            browserStart: { BrowserAuthTests.browserStart() },
            browserComplete: { _, _ in BrowserAuthTests.browserComplete("denied") },
            browserCancel: {
                cancels.append($0)
                return BrowserAuthTests.browserCancel()
            })
        await vm.startBrowserSignIn()
        await vm.completeBrowserSignIn(callbackURL: "https://login.example/nativeclient?code=C")
        guard case .error = vm.state else {
            return XCTFail("expected error, got \(vm.state)")
        }
        await vm.browserCancelTask?.value
        XCTAssertEqual(cancels.values, ["ba-1"], "failed completion must dispose its session")
    }

    // Row 12: repointing to another profile drops the device-code
    // pending session of the old profile.
    func testRepointDropsDeviceSession() async {
        let now: UInt64 = 1_700_000_001
        guard let session = DeviceAuth.Sessions.insert(
            DeviceAuth.Pending(
                deviceCode: "dc-s2c-repoint", tokenURL: AuthEndpoints.tokenURL,
                clientID: AuthEndpoints.clientID, createdAt: now,
                expiresIn: 900, interval: 5, profile: "s2c-repoint"),
            now: now)
        else {
            return XCTFail("expected insert, got superseded")
        }
        let vm = AuthViewModel(start: { s2cDeviceStart(session: session) })
        await vm.signIn()
        guard case .code = vm.state else {
            DeviceAuth.Sessions.drop(profile: "s2c-repoint")
            return XCTFail("expected code, got \(vm.state)")
        }
        vm.repoint(profile: "other", live: false)
        XCTAssertNil(
            DeviceAuth.Sessions.get(session),
            "repoint must drop the old profile's device session")
        DeviceAuth.Sessions.drop(profile: "s2c-repoint")
    }

    // Row 12: a superseded late start allocates a live session that no
    // flow owns — it must be disposed, and publish nothing.
    func testLateStartDisposesSession() async {
        let gate = S2CGate()
        let now: UInt64 = 1_700_000_002
        guard let session = DeviceAuth.Sessions.insert(
            DeviceAuth.Pending(
                deviceCode: "dc-s2c-late", tokenURL: AuthEndpoints.tokenURL,
                clientID: AuthEndpoints.clientID, createdAt: now,
                expiresIn: 900, interval: 5, profile: "s2c-late"),
            now: now)
        else {
            return XCTFail("expected insert, got superseded")
        }
        let vm = AuthViewModel(start: {
            gate.markEntered()
            gate.wait()
            return s2cDeviceStart(session: session)
        })
        let t = Task { await vm.signIn() }
        while !gate.entered { await Task.yield() }
        vm.cancel()
        gate.release()
        await t.value
        XCTAssertNil(
            DeviceAuth.Sessions.get(session),
            "a late start discarded by its generation must not linger")
        XCTAssertEqual(vm.state, .unknown)
        DeviceAuth.Sessions.drop(profile: "s2c-late")
    }

    // Row 11: an expired code lands an explicit expired error without
    // ever polling.
    func testExpiredCodeLandsExplicitError() async {
        let polls = S2CBox()
        let vm = AuthViewModel(
            start: { s2cDeviceStart(session: "dc-exp", expiresIn: 0) },
            poll: { _ in
                polls.append("poll")
                return AuthTests.poll("pending")
            })
        vm.pollIntervalOverride = 3600
        await vm.signIn()
        vm.startChecking()
        guard case .polling = vm.state else {
            return XCTFail("expected polling, got \(vm.state)")
        }
        await vm.pollOnce()
        XCTAssertEqual(vm.state, .error("That code expired. Start over for a new one."))
        XCTAssertEqual(vm.errorRetry, .signIn)
        XCTAssertTrue(polls.values.isEmpty, "an expired code must never poll")
        vm.stopPolling()
    }
}
