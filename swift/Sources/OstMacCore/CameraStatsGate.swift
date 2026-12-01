// CameraStatsGate.swift — P4 split: verbatim move from CameraCapture.swift.
import Dispatch

/// Stats-publish gate: first stats always publish, then at most 1/s.
/// Backwards-clock rule (review-misc6): a backwards jump is NOT a long
/// interval — it publishes nothing until time advances past `lastMs`
/// (the old unsigned wrap read it as elapsed and published).
public enum CameraStatsGate {
    public static let minIntervalMs: UInt64 = 1000

    public static func shouldPublish(nowMs: UInt64, lastMs: UInt64?) -> Bool {
        guard let lastMs else { return true }
        guard nowMs >= lastMs else { return false }
        return nowMs - lastMs >= minIntervalMs
    }

    static func nowMs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }
}
