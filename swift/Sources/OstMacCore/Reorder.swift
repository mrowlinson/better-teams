// Reorder.swift — msg-b07 build check 3: one core reorder helper.
//
// `List.onMove` delivers `(IndexSet, Int)` in the ORIGINAL array's offsets.
// SwiftUI's `move(fromOffsets:toOffset:)` implements that, but it lives in
// SwiftUI: core stores must not depend on it (Swift 6.2 internal imports
// currently re-export it module-wide, which is exactly the implicit
// dependency this helper removes). Semantics match SwiftUI for valid
// offsets; out-of-range sources are ignored and the insertion clamps.
import Foundation

extension Array {
    /// Ordered in-place move with SwiftUI `onMove` semantics, no SwiftUI.
    public mutating func bt_move(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty else { return }
        let moving = source.sorted().filter { indices.contains($0) }.map { self[$0] }
        guard !moving.isEmpty else { return }
        var rest = enumerated().filter { !source.contains($0.offset) }.map(\.element)
        let at = destination - source.filter { $0 < destination }.count
        rest.insert(contentsOf: moving, at: Swift.max(0, Swift.min(at, rest.count)))
        self = rest
    }
}
