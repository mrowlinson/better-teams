// AccountCoreRunner.swift — gap-g2: profile-aware core calls.
//
// The Rust core serves ONE active profile (global); the Swift side
// holds N accounts. Main-window stores call `RustCore.*` direct (nil
// account = active, unchanged). Account-window graphs stamp their
// account id + inject a runner that flip-flops the global around each
// blocking call. Two pieces:
//
//   AccountCoreRunner — runs one blocking op under an account. The
//     default (DirectAccountCoreRunner) runs it straight through; the
//     App injects a flip-flop (feed pause + gated flip, see
//     AppState.AccountWindowRunner) for inactive-account graphs.
//   AccountProfileGate — serializes every profile mutation (switches
//     via AccountStore.profileSet, relaunch restore) against every
//     flip-flop, and records the active profile so flip-backs land on
//     the CURRENT active even when a switch interleaves mid-op.
//
// Locking: one condition mutex, held only for state checks and claim
// handoff (microseconds) — never across a flip, an op, or any client
// closure. Ops and switches run off-main (Task.blocking or a test
// thread); MainActor entry points suspend on a worker instead of
// parking on this mutex, so a slow network op can never stall the UI.
// The gate never hops to MainActor, so no deadlock.
import Foundation

/// Gate refusal/failure reasons (review-acc1 A1/A2: fail closed — an
/// unbound or unconfirmed profile never silently runs on another).
public enum AccountGateError: Error, Equatable, Sendable {
    /// Explicit target while the gate was never seeded/restored.
    case unknownProfile
    /// Profile unconfirmed (failed flip-back/restore/validation): every
    /// gated op throws until a `setActive` succeeds.
    case desynchronized(String?)
    /// A runner that cannot flip got an explicit account (fail closed
    /// instead of running on whatever profile happens to be active).
    case explicitTargetUnsupported(String)
    /// A flip answered ok:false, a blank profile, or a different
    /// profile than requested (the core state is unconfirmed).
    case unexpectedProfile(expected: String, got: String)
    /// Same-thread reentry under a different explicit target (one
    /// global cannot nest two profiles — refuse, don't deadlock).
    case nestedProfileConflict
    /// `setActive` from the thread already holding a claim.
    case busy
}

/// Runs one blocking core op under an account profile. Sync —
/// callers invoke it inside their off-main detached closures.
public protocol AccountCoreRunner: Sendable {
    func run<T>(_ op: () throws -> T, accountID: String?) throws -> T
}

/// Default runner: active profile only, zero flips. An explicit
/// non-blank account id THROWS (review-acc1 A1): this runner cannot
/// bind a profile, so running through would silently use whatever the
/// global happens to be on. Main-window stores use GateAccountRunner;
/// account-window graphs inject the App's flip-flop runner.
public struct DirectAccountCoreRunner: AccountCoreRunner {
    public init() {}

    public func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        let target = (accountID ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard target.isEmpty else {
            throw AccountGateError.explicitTargetUnsupported(target)
        }
        return try op()
    }
}

/// Gate-bound runner (review-acc1 A1): every op runs inside the
/// profile gate under its initiation-time account, so a concurrent
/// window flip-flop cannot move it onto another profile.
public struct GateAccountRunner: AccountCoreRunner {
    public let gate: AccountProfileGate
    public let flip: @Sendable (String) throws -> ProfileResponse

    public init(
        gate: AccountProfileGate,
        flip: @escaping @Sendable (String) throws -> ProfileResponse
    ) {
        self.gate = gate
        self.flip = flip
    }

    public func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        try gate.run(under: accountID, op, flip: flip)
    }
}

/// One verified post bound to an explicit account (review-acc1 A1):
/// the whole send runs inside the profile gate under the
/// initiation-time account, so a side window's flip-flop mid-send
/// cannot move it onto another profile — and a desynchronized gate
/// refuses instead of cross-sending.
public extension AccountProfileGate {
    @discardableResult
    func sendVerified(
        chatID: String, text: String, accountID: String?,
        flip: @escaping @Sendable (String) throws -> ProfileResponse,
        onClaimed: (() -> Void)? = nil,
        afterRestore: (() -> Void)? = nil
    ) throws -> SendPipeline.PostReceipt {
        try run(
            under: accountID,
            { try SendPipeline.postVerified(chatID: chatID, text: text) },
            flip: flip,
            onClaimed: onClaimed,
            afterRestore: afterRestore)
    }
}

/// Thread-safe boolean box (review-acc1 A3: the shutdown-halted flag
/// is read on worker threads, written on MainActor).
public final class SendableFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    public init(_ value: Bool = false) {
        self.value = value
    }

    public var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    public func set(_ newValue: Bool = true) {
        lock.lock(); defer { lock.unlock() }
        value = newValue
    }
}

/// Recording runner (tests): notes every account id it ran under.
public final class RecordingAccountCoreRunner: AccountCoreRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _accounts: [String?] = []

    public init() {}

    public var accounts: [String?] {
        lock.lock(); defer { lock.unlock() }
        return _accounts
    }

    public func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        lock.lock()
        _accounts.append(accountID)
        lock.unlock()
        return try op()
    }
}

/// Serializes profile flips + inactive-profile ops. `flip` is the raw
/// `RustCore.profileSet` (injected so tests run flip-free).
/// @unchecked: every read/write of state holds `cond`, and only for
/// the check/claim handoff — flips, ops and every client closure run
/// unlocked, so a reentrant closure can never deadlock the mutex and
/// MainActor callers (via off-main hops) can never park on a network
/// op. One claim at a time: an op holds the claim across its
/// flip→op→flip-back, a switch holds it across its flip; whoever
/// arrives second waits on the condition (off-main only).
public final class AccountProfileGate: @unchecked Sendable {
    private let cond = NSCondition()
    private var active: String?
    /// Non-nil = profile unconfirmed: every gated op throws until a
    /// `setActive` succeeds (review-acc1 A2). Carries the last failure.
    private var desyncMessage: String?
    private var lastFlipErrorValue: String?
    private var claimThread: Thread?
    private var claimTarget: String?
    /// Explicit claim phases (msg-b02 B03): reentrant work during
    /// restoration must not inherit the flip-to target.
    private enum ClaimPhase: Sendable { case idle, flippingTo, running, restoring, afterRestore }
    private var claimPhase: ClaimPhase = .idle

    public init() {}

    /// Seed the recorded active profile (App init, from the restored
    /// AccountStore — the one truth the gate can't read itself).
    /// Initialization-only (msg-b02 B03): later calls are ignored so a
    /// stray re-seed can never mask a desynchronized record.
    public func seed(_ accountID: String) {
        cond.lock(); defer { cond.unlock() }
        guard active == nil else { return }
        active = accountID
    }

    /// Recorded active profile (nil until seeded).
    public var activeID: String? {
        cond.lock(); defer { cond.unlock() }
        return active
    }

    /// True while the profile is unconfirmed (refuse ops/feed reads).
    public var isDesynchronized: Bool {
        cond.lock(); defer { cond.unlock() }
        return desyncMessage != nil
    }

    /// Last flip failure (Diagnostics; cleared on the next success).
    public var lastFlipError: String? {
        cond.lock(); defer { cond.unlock() }
        return lastFlipErrorValue
    }

    /// Normalized profile id (blank-safe comparison + validation).
    private func norm(_ id: String) -> String {
        id.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A flip answer counts only when the core reports ok AND the
    /// returned profile matches the requested one (review-acc1 A2 —
    /// including injected flip implementations in tests).
    private func validate(_ resp: ProfileResponse, expected: String) throws {
        let got = norm(resp.profile)
        guard resp.ok, !got.isEmpty, got == expected else {
            throw AccountGateError.unexpectedProfile(
                expected: expected, got: resp.profile)
        }
    }

    /// Release the claim and wake one waiter. Must hold `cond`.
    private func releaseLocked() {
        claimThread = nil
        claimTarget = nil
        claimPhase = .idle
        cond.signal()
    }

    /// Account-switch write: flip the core global + record it. A failed
    /// flip (or a bogus answer) marks the gate desynchronized — the
    /// record is unconfirmed, so every gated op throws until a later
    /// `setActive` succeeds. Returns the flip response (AccountStore
    /// profileSet shape). Blocks the CALLING thread while another
    /// claim is in flight: call off-main (Task.blocking), never parked
    /// on MainActor.
    @discardableResult
    public func setActive(
        _ accountID: String, flip: (String) throws -> ProfileResponse
    ) throws -> ProfileResponse {
        let target = norm(accountID)
        cond.lock()
        guard claimThread != Thread.current else {
            cond.unlock()
            throw AccountGateError.busy
        }
        while claimThread != nil { cond.wait() }
        claimThread = Thread.current
        cond.unlock()
        do {
            let out = try flip(target)
            try validate(out, expected: target)
            cond.lock()
            active = target
            desyncMessage = nil
            lastFlipErrorValue = nil
            releaseLocked()
            cond.unlock()
            return out
        } catch {
            cond.lock()
            desyncMessage = String(describing: error)
            lastFlipErrorValue = String(describing: error)
            releaseLocked()
            cond.unlock()
            throw error
        }
    }

    /// Run one op under `accountID`, then run `afterRestore` (still
    /// inside the claim, after a verified flip-back — the feed
    /// restart slot, review-acc1 A3). Nil/blank runs on the current
    /// active; an explicit target flips there first. A switch cannot
    /// land mid-op (it waits for the claim), so the flip-back target
    /// captured at claim time is still current at release.
    ///
    /// Refusals (nothing ran on the core): desynchronized gate,
    /// explicit target while unseeded, same-thread reentry under a
    /// different target. A failed flip-TO restores and verifies the
    /// previous profile when the core may have moved, else marks the
    /// gate desynchronized (msg-b02 B03). `onClaimed` runs inside the
    /// claim after acquisition but before the flip-TO (msg-b02 B04:
    /// the feed pause belongs there, never before the acquire).
    /// `afterRestore` runs inside the claim after every verified
    /// restoration — success and op-failure alike — never after a
    /// desynchronization. When the op SUCCEEDS but the flip-back fails
    /// twice, the op's result is discarded and a desynchronized error
    /// throws instead — the caller must surface it, never silently
    /// retry the op (retrying an already successful write is not
    /// recovery). When the op itself fails, its error throws after a
    /// best-effort flip-back (a failed flip-back additionally
    /// desynchronizes the gate).
    public func run<T>(
        under accountID: String?, _ op: () throws -> T,
        flip: (String) throws -> ProfileResponse,
        onClaimed: (() -> Void)? = nil,
        afterRestore: (() -> Void)? = nil
    ) throws -> T {
        let target = norm(accountID ?? "")
        cond.lock()
        if claimThread == Thread.current {
            // Same-thread reentry (the outer claim already binds the
            // core): ride it when the target agrees, refuse when it
            // names a different profile — one global cannot nest two.
            if let d = desyncMessage {
                cond.unlock()
                throw AccountGateError.desynchronized(d)
            }
            let anchor = claimTarget ?? active
            if !target.isEmpty, target != anchor {
                cond.unlock()
                throw AccountGateError.nestedProfileConflict
            }
            cond.unlock()
            return try op()
        }
        while claimThread != nil { cond.wait() }
        if let d = desyncMessage {
            // Refusal without acquiring: wake the next waiter, else a
            // queued recovery switch sleeps forever (msg-b02 B03).
            cond.broadcast()
            cond.unlock()
            throw AccountGateError.desynchronized(d)
        }
        if !target.isEmpty, active == nil {
            cond.broadcast()
            cond.unlock()
            throw AccountGateError.unknownProfile
        }
        claimThread = Thread.current
        claimTarget = target.isEmpty ? nil : target
        claimPhase = .flippingTo
        let back = active
        cond.unlock()
        // Feed pause and any other claim-scoped setup belong here:
        // inside the claim (serialized vs every other gated op),
        // before the first flip (msg-b02 B04).
        onClaimed?()
        if let back, !target.isEmpty, target != back {
            do {
                let out = try flip(target)
                try validate(out, expected: target)
            } catch let flipError {
                cond.lock()
                lastFlipErrorValue = String(describing: flipError)
                cond.unlock()
                // The core may have moved: restore and verify the
                // previous profile; an unverified core marks the gate
                // unusable instead of releasing it as healthy (B03).
                do {
                    try flipBack(to: back, flip: flip)
                } catch {
                    // flipBack already desynchronized the gate.
                    cond.lock()
                    claimPhase = .afterRestore
                    claimTarget = back
                    cond.unlock()
                    // No afterRestore: restoration unverified, the feed
                    // stays stopped until a setActive recovers (B04).
                    cond.lock()
                    releaseLocked()
                    cond.unlock()
                    throw AccountGateError.desynchronized(
                        String(describing: error))
                }
                cond.lock()
                claimPhase = .afterRestore
                claimTarget = back
                cond.unlock()
                let restore = afterRestore
                restore?()
                cond.lock()
                releaseLocked()
                cond.unlock()
                throw flipError
            }
        }
        // The op runs in its own phase so a flip-back failure below
        // can never be re-caught here (a restoration throw must not
        // trigger a second flip-back).
        cond.lock()
        claimPhase = .running
        cond.unlock()
        let out: T
        do {
            out = try op()
        } catch let opError {
            if let back, !target.isEmpty, target != back {
                // Best effort: the op already failed, so ITS error is
                // the one that throws — but a failed flip-back still
                // desynchronizes the gate (the core may be anywhere).
                cond.lock()
                claimPhase = .restoring
                cond.unlock()
                do {
                    try flipBack(to: back, flip: flip)
                } catch {
                    cond.lock()
                    desyncMessage = String(describing: error)
                    lastFlipErrorValue = String(describing: error)
                    releaseLocked()
                    cond.unlock()
                    throw opError
                }
                // Verified restoration even though the op failed: the
                // feed pause still needs its restart (msg-b02 B04).
                cond.lock()
                claimPhase = .afterRestore
                claimTarget = back
                cond.unlock()
                let restore = afterRestore
                restore?()
            }
            cond.lock()
            releaseLocked()
            cond.unlock()
            throw opError
        }
        // Op succeeded: a failed flip-back DISCARDS the result and
        // throws a restoration error instead — the caller must surface
        // it, never silently retry the op (retrying an already
        // successful write is not recovery).
        if let back, !target.isEmpty, target != back {
            cond.lock()
            claimPhase = .restoring
            cond.unlock()
            do {
                try flipBack(to: back, flip: flip)
            } catch {
                cond.lock()
                releaseLocked()
                cond.unlock()
                throw AccountGateError.desynchronized(
                    String(describing: error))
            }
        }
        cond.lock()
        claimPhase = .afterRestore
        // The flip-TO target is stale now: the core is back home, so a
        // reentrant op during restoration must bind to `back` (B03).
        claimTarget = back
        cond.unlock()
        let restore = afterRestore
        restore?()
        cond.lock()
        releaseLocked()
        cond.unlock()
        return out
    }

    /// Flip-back with one retry (unlocked — `flip` is a client
    /// closure). Throws on double failure AND marks the gate
    /// desynchronized: the core profile is unconfirmed.
    private func flipBack(
        to back: String, flip: (String) throws -> ProfileResponse
    ) throws {
        var last: Error?
        for _ in 0 ..< 2 {
            do {
                let out = try flip(back)
                try validate(out, expected: back)
                return
            } catch {
                last = error
            }
        }
        let err = last ?? AccountGateError.unexpectedProfile(
            expected: back, got: "")
        cond.lock()
        desyncMessage = String(describing: err)
        lastFlipErrorValue = String(describing: err)
        cond.unlock()
        throw err
    }
}
