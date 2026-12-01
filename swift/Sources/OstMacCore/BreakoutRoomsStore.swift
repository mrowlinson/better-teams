// BreakoutRoomsStore.swift — per-meeting breakout rooms (BREAKOUT).
// Teams parity, behavior only: create rooms, assign participants,
// open/close rooms, with state display. There is no public Graph API
// for rooms management (rooms are organizer/manager-driven in the
// Teams client): this store is the local room plan + open/close state
// over the meeting roster, with zero network writes. Rooms die with
// the call (the owning CallSession holds the store).
import Combine
import Foundation

/// One breakout room: stable id, display name, open state, assignees
/// in assignment order.
public struct BreakoutRoom: Sendable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public var isOpen: Bool
    public var assigneeIDs: [String]

    public init(id: String, name: String, isOpen: Bool = false, assigneeIDs: [String] = []) {
        self.id = id
        self.name = name
        self.isOpen = isOpen
        self.assigneeIDs = assigneeIDs
    }
}

/// How new rooms get their first assignees.
public enum BreakoutAssignMode: String, Sendable, CaseIterable {
    case automatic
    case manual

    public var title: String {
        switch self {
        case .automatic: return "Assign automatically"
        case .manual: return "Assign manually"
        }
    }
}

/// Per-meeting room plan. Main-actor (SwiftUI-owned), like
/// MeetingRosterStore. All mutations are local; nothing here touches
/// the network (server-side rooms stay Teams-client-driven).
@MainActor
public final class BreakoutRoomsStore: ObservableObject {
    /// Teams cap: at most 50 rooms per meeting.
    public static let maxRooms = 50
    public static let defaultCount = 4

    /// Rooms in creation order; empty while no plan exists.
    @Published public private(set) var rooms: [BreakoutRoom] = []
    /// Organizer/manager gate (Teams only lets the organizer or an
    /// appointed manager run rooms; nothing here touches the network,
    /// so the local store enforces it). The session sets it; the sheet
    /// disables management while false. Deny-by-default: every command
    /// entry checks it, so an unset gate manages nothing.
    @Published public var canManage = false

    public nonisolated init() {}

    /// A plan exists (rooms were created and not ended).
    public var isActive: Bool { !rooms.isEmpty }

    /// Open rooms (the ones participants are in).
    public var openCount: Int { rooms.filter({ $0.isOpen }).count }

    /// Room holding a participant, if any.
    public func room(for participantID: String) -> BreakoutRoom? {
        rooms.first { $0.assigneeIDs.contains(participantID) }
    }

    /// Roster ids with no room (display derives this from the live
    /// roster, so leaves need no pruning here).
    public func unassigned(rosterIDs: [String]) -> [String] {
        let placed = Set(rooms.flatMap({ $0.assigneeIDs }))
        return rosterIDs.filter { !placed.contains($0) }
    }

    /// Create the plan, replacing any existing one. Count clamps to
    /// 1...maxRooms. Automatic deals roster ids round-robin; manual
    /// leaves everyone unassigned. Needs the manager gate.
    public func create(count: Int, mode: BreakoutAssignMode, rosterIDs: [String] = []) {
        guard canManage else { return }
        let n = min(max(1, count), Self.maxRooms)
        var fresh: [BreakoutRoom] = []
        for i in 1...n {
            fresh.append(BreakoutRoom(id: "room-" + String(i), name: "Room " + String(i)))
        }
        if mode == .automatic {
            // Trim, drop blanks, dedupe (a raw roster repeats and pads).
            var seen = Set<String>()
            let ids = rosterIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
            for (i, pid) in ids.enumerated() {
                fresh[i % n].assigneeIDs.append(pid)
            }
        }
        rooms = fresh
    }

    /// One-pass roster index over the plan: unassigned ids plus display
    /// names by id. Views compute it once per render; rows read the
    /// index instead of scanning rooms and the roster per row.
    public struct RosterPlanIndex {
        public var unassigned: [String]
        public var names: [String: String]
    }

    public func planIndex(roster: [MeetingParticipant]) -> RosterPlanIndex {
        var names: [String: String] = [:]
        for p in roster { names[p.id] = p.name }
        let placed = Set(rooms.flatMap(\.assigneeIDs))
        return RosterPlanIndex(unassigned: roster.map(\.id).filter { !placed.contains($0) },
                               names: names)
    }

    /// Assign (or move) a participant to a room. Unknown rooms and
    /// blank ids are ignored. One normalized update: the id trims, and
    /// the plan publishes once. Needs the manager gate.
    public func assign(_ participantID: String, to roomID: String) {
        guard canManage else { return }
        let pid = participantID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pid.isEmpty, rooms.contains(where: { $0.id == roomID }) else { return }
        var next = rooms
        for i in next.indices {
            next[i].assigneeIDs.removeAll { $0 == pid }
            if next[i].id == roomID { next[i].assigneeIDs.append(pid) }
        }
        rooms = next
    }

    /// Remove a participant from whatever room holds them. One
    /// normalized update (id trims, plan publishes once). Needs the
    /// manager gate.
    public func unassign(_ participantID: String) {
        guard canManage else { return }
        let pid = participantID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pid.isEmpty else { return }
        var next = rooms
        for i in next.indices {
            next[i].assigneeIDs.removeAll { $0 == pid }
        }
        rooms = next
    }

    /// Open/close one room. Unknown ids are ignored. Needs the manager
    /// gate.
    public func setOpen(_ roomID: String, _ open: Bool) {
        guard canManage else { return }
        for i in rooms.indices where rooms[i].id == roomID {
            rooms[i].isOpen = open
        }
    }

    public func openAll() {
        guard canManage else { return }
        var next = rooms
        for i in next.indices { next[i].isOpen = true }
        rooms = next
    }

    public func closeAll() {
        guard canManage else { return }
        var next = rooms
        for i in next.indices { next[i].isOpen = false }
        rooms = next
    }

    /// End rooms: the plan is gone (call end uses the same path).
    /// Ungated by design: leaving must always clean up, manager or not.
    public func reset() {
        rooms = []
    }
}
