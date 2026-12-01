// WhiteboardInk.swift — WHITEBOARD: local-only ink for the whiteboard
// pane's sketch section.
//
// The shared board behind the tab now has a mapped surface
// (WHITEBOARD-BUILD: WhiteboardSharedStore over the RE-mapped
// REST+ODSP calls, live-gated with the server's reason when
// unreachable). This store stays the offline fallback: it holds only
// the user's own sketch strokes, per board, in memory. Nothing here
// is synced, saved to disk, or sent anywhere.
import Combine
import CoreGraphics
import Foundation

/// One local ink stroke: a capped point run plus its pen.
public struct WhiteboardStroke: Equatable, Sendable {
    /// Longest run kept per stroke (bounds one drag's memory).
    public static let maxPoints = 1000
    /// F4: append-only from outside (direct over-long assignment can no
    /// longer bypass the cap — see `append`).
    public private(set) var points: [CGPoint]
    public var red: Double
    public var green: Double
    public var blue: Double
    /// Opacity (the sketch round-trips the picker's alpha).
    public var alpha: Double = 1
    public var width: CGFloat

    public init(points: [CGPoint], red: Double, green: Double, blue: Double, alpha: Double = 1,
                width: CGFloat) {
        self.points = Array(points.prefix(Self.maxPoints))
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
        self.width = width
    }

    /// F4: grow one point, keeping the newest `maxPoints` (a hostile
    /// append loop stays bounded).
    public mutating func append(_ point: CGPoint) {
        points.append(point)
        if points.count > Self.maxPoints {
            points.removeFirst(points.count - Self.maxPoints)
        }
    }

    /// F4: grow many points, keeping the newest `maxPoints`.
    public mutating func append(contentsOf newPoints: [CGPoint]) {
        points.append(contentsOf: newPoints)
        if points.count > Self.maxPoints {
            points.removeFirst(points.count - Self.maxPoints)
        }
    }
}

/// Per-board local strokes (in memory only; undo/clear, capped).
@MainActor
public final class WhiteboardInkStore: ObservableObject {
    /// Most strokes kept per board (bounds memory).
    public static let maxStrokes = 200
    /// F4: most boards kept (oldest board evicted first).
    public static let maxBoards = 10
    /// F4: most ink points kept across all boards (oldest board shed
    /// first; the board being drawn on trims its oldest strokes last).
    public static let maxTotalPoints = 50_000
    @Published public private(set) var boards: [String: [WhiteboardStroke]] = [:]
    /// Board recency (front = oldest). Empty boards stay listed (undo
    /// of a cleared board still resolves) but lose eviction first.
    private var boardOrder: [String] = []
    /// F4: running point total across boards (tests).
    public private(set) var totalPoints = 0

    public init() {}

    public func strokes(for board: String) -> [WhiteboardStroke] { boards[board] ?? [] }

    public func add(_ stroke: WhiteboardStroke, to board: String) {
        guard !stroke.points.isEmpty else { return }
        // F4: recap at the gate (init already prefixes; this also
        // covers strokes built before the cap existed).
        let capped = WhiteboardStroke(
            points: stroke.points, red: stroke.red, green: stroke.green,
            blue: stroke.blue, alpha: stroke.alpha, width: stroke.width)
        var list = boards[board] ?? []
        list.append(capped)
        boards[board] = Array(list.suffix(Self.maxStrokes))
        touchBoard(board)
        evictBoardsIfNeeded(except: board)
        retotal()
        // The live board itself can still push the total over (one
        // board holding the whole budget): trim its oldest strokes.
        while totalPoints > Self.maxTotalPoints, var live = boards[board], !live.isEmpty {
            live.removeFirst()
            boards[board] = live
            retotal()
        }
    }

    public func undo(board: String) {
        guard var list = boards[board], !list.isEmpty else { return }
        list.removeLast()
        boards[board] = list
        touchBoard(board)
        retotal()
    }

    public func clear(board: String) {
        boards[board] = []
        touchBoard(board)
        retotal()
    }

    /// Mark a board recently used.
    private func touchBoard(_ board: String) {
        boardOrder.removeAll { $0 == board }
        boardOrder.append(board)
    }

    /// F4: shed oldest boards past the board cap (empties first among
    /// the oldest), never the board being drawn on.
    private func evictBoardsIfNeeded(except current: String) {
        while boards.count > Self.maxBoards {
            guard let victim = boardOrder.first(where: {
                $0 != current && (boards[$0]?.isEmpty ?? true)
            }) ?? boardOrder.first(where: { $0 != current })
            else { break } // only the live board: keep (soft cap)
            boards.removeValue(forKey: victim)
            boardOrder.removeAll { $0 == victim }
        }
        // Shed oldest non-live boards past the point budget.
        while totalPoints > Self.maxTotalPoints {
            guard let victim = boardOrder.first(where: {
                $0 != current && !(boards[$0]?.isEmpty ?? true)
            }) else { break }
            totalPoints -= boards[victim]?.reduce(0, { $0 + $1.points.count }) ?? 0
            boards.removeValue(forKey: victim)
            boardOrder.removeAll { $0 == victim }
        }
    }

    private func retotal() {
        totalPoints = boards.values.reduce(0, { $0 + $1.reduce(0, { $0 + $1.points.count }) })
    }
}
