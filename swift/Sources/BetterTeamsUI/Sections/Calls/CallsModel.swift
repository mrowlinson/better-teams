// CallsModel.swift — the Calls section's Recent list (UI-SPEC §6.5):
// the local call history (`CallHistoryStore`) plus missed calls the
// history never saw — the realtime missed-call rows in the Activity
// feed (core-a `Event/Call`, carrying `ActivityItem.callerID`). A feed
// row whose call the history already finalized (call identity: the
// record-path row id embeds the record id) is the same call and is
// dropped; event-path rows carry no record identity and always list.
import Foundation
import OstMacCore

struct CallsRowModel: Identifiable, Equatable {
    /// Selection id: `rec:<record id>` or `act:<activity item id>`.
    let id: String
    /// The person: caller/peer id (MRI) when known, else the name.
    let personKey: String
    /// Caller/peer id (MRI) when known (presence, Call Back).
    let personID: String?
    let name: String
    let direction: CallDirection
    /// Unix seconds.
    let at: UInt64
    let durationSecs: UInt64
    /// Thread a call can be placed on ("" = none known).
    let thread: String

    var isMissed: Bool { direction == .missed }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(at)) }

    static let recordPrefix = "rec:"
    static let activityPrefix = "act:"

    /// Evidence alias (`calls/demo-person`, §11.3): the demo missed call
    /// from the realtime feed (caller id, no history record).
    static let demoPersonAlias = "demo-person"
    static let demoPersonID = activityPrefix + "missedCall:-:demo-missed"

    /// Call identity of a history record's Activity twin (the
    /// record-path row id embeds the record id).
    static func recordRowID(_ r: CallRecord) -> String {
        ActivityItem.makeID(kind: .missedCall, chatID: r.thread, messageID: r.id)
    }

    /// Newest first. `hidden` = feed rows removed from Recents. A feed
    /// row whose call the history already finalized (its record-path
    /// twin) is the same call, not a second one; event-path rows carry
    /// no record identity and always stay, so two genuinely distinct
    /// missed calls both list.
    static func rows(history: [CallRecord], activity: [ActivityItem],
                     hidden: Set<String> = []) -> [CallsRowModel] {
        var out = history.map { r in
            CallsRowModel(id: recordPrefix + r.id, personKey: key(r.peer, r.displayName),
                          personID: r.peer.isEmpty ? nil : r.peer, name: r.displayName, direction: r.direction,
                          at: r.startedAt, durationSecs: r.durationSecs, thread: r.thread)
        }
        let recorded = Set(history.map(Self.recordRowID))
        for item in activity where item.kind == .missedCall && !hidden.contains(item.id) {
            guard !recorded.contains(item.id) else { continue }
            let caller = item.callerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = item.actor.isEmpty ? item.chatName : item.actor
            out.append(CallsRowModel(id: activityPrefix + item.id, personKey: key(caller, name),
                                     personID: caller.isEmpty ? nil : caller, name: name, direction: .missed,
                                     at: item.at, durationSecs: 0, thread: item.chatID))
        }
        return out.sorted { $0.at != $1.at ? $0.at > $1.at : $0.id < $1.id }
    }

    private static func key(_ id: String, _ name: String) -> String {
        let t = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "name:" + name : t.lowercased()
    }

    /// "Missed", "Outgoing" (never connected), "Call ended · 12:34" (a
    /// connected call that ended — §8 End; the direction arrow keeps
    /// the direction). Row + detail line.
    var detailLine: String {
        guard !isMissed else { return direction.label }
        guard durationSecs > 0 else { return direction.label }
        return "Call ended \u{00B7} \(CallRecord.durationLabel(durationSecs))"
    }

    /// Row symbol (§6.5): outgoing up-right, incoming/missed down-left.
    var symbol: String {
        direction == .outgoing ? "phone.arrow.up.right" : "phone.arrow.down.left"
    }
}
