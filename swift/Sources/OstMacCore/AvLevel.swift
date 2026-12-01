// AvLevel.swift — P4 split: verbatim move from AvPanelView.swift.

/// dBFS -> meter fraction.
public enum AvLevel {
    /// Map dBFS (-50..0) onto 0..1, clamped. -50 dB and below reads empty.
    /// (review-misc6: the header said -60..0 but the map, the empty
    /// floor, and the tests all pin -50..0 — docs aligned to behavior.)
    public static func fraction(db: Double) -> Double {
        min(1, max(0, (db + 50) / 50))
    }
}
