// EvidenceWait.swift — one bounded readiness primitive for evidence
// (UI-SPEC §11.4, message §10).
//
// The old per-file `waitFor` helpers reposted to the main queue with no
// delay — polling at CPU speed — against a wall-clock deadline. This
// awaits the store/presentation signal instead: one check per tick
// (the main thread sleeps between checks) against a monotonic deadline,
// so a suspended laptop or a busy runloop cannot shrink or stretch the
// budget and a ready signal is never missed between spins.
import Foundation

@MainActor
enum EvidenceWait {
    /// Between checks (a tick, not a spin).
    static let tickInterval: TimeInterval = 1.0 / 60.0

    /// True once `ok` holds, false past `budget` (monotonic seconds).
    /// The final answer is one last `ok()` at the deadline, so a signal
    /// landing exactly on the boundary still counts.
    static func waitFor(budget: TimeInterval = 3, _ ok: @MainActor () -> Bool) async -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + budget
        while true {
            if ok() { return true }
            if ProcessInfo.processInfo.systemUptime >= end { return ok() }
            try? await Task.sleep(nanoseconds: UInt64(tickInterval * 1_000_000_000))
        }
    }
}
