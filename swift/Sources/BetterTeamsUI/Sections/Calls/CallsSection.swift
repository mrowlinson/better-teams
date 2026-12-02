// CallsSection.swift — Calls section provider (UI-SPEC §6.5).
//
// List: the Current call row while a call runs, Speed Dial (pinned
// contacts), then Recent (`CallsRowModel.rows`: history + realtime
// missed calls). Detail: the person — avatar, presence, Call / Video /
// Chat, and recent calls with them. No inspector (§5.3). Calls start
// through the core call slot (`CallStore.placeLive` / `echoLive`) and show in
// the chosen presentation (§8, DL1).
import Combine
import OstMacCore
import SwiftUI

@MainActor
final class CallsSection: SectionProvider {
    let section: SectionID = .calls
    let title = "Calls"

    /// Missed rows never visited (the badge/subtitle count): tombstones
    /// (removed/cleared) never list, and a visit marks rows seen.
    static func unseenMissed(_ m: WindowModel) -> [CallsRowModel] {
        guard let app = m.app else { return [] }
        return Self.rows(m).filter { $0.isMissed && !app.history.isSeen(rowID: $0.id) }
    }

    func subtitle(_ m: WindowModel) -> String {
        guard m.forced(.calls) == nil else { return "" }
        let n = Self.unseenMissed(m).count
        return n == 0 ? "" : n == 1 ? "1 missed call" : "\(n) missed calls"
    }

    /// Rail badge: missed calls since last visit (same count as the
    /// subtitle; nil when none so the rail shows no badge).
    func badge(_ m: WindowModel) -> Int? {
        let n = Self.unseenMissed(m).count
        return n > 0 ? n : nil
    }

    func badgeChanges(_ m: WindowModel) -> [AnyPublisher<Void, Never>] {
        guard let app = m.app else { return [] }
        return [app.history.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                app.activity.objectWillChange.map { _ in () }.eraseToAnyPublisher()]
    }

    func listPane(_ m: WindowModel) -> AnyView {
        guard let app = m.app else {
            return AnyView(EmptyPane("No Recent Calls", systemImage: "phone"))
        }
        return AnyView(CallsListPane(history: app.history, activity: app.activity, contacts: app.contacts,
                                     presence: app.presence))
    }

    func detailPane(_ m: WindowModel) -> AnyView {
        guard let app = m.app else { return AnyView(NoSelectionPane("No Contact Selected")) }
        return AnyView(CallsDetailPane(history: app.history, activity: app.activity, contacts: app.contacts,
                                       presence: app.presence, chats: m.graph.chats))
    }

    var allToolbarItems: [CommandID] { [CallsCommands.newCall, CallsCommands.phone, CallsCommands.testCall] }

    func selection(for route: Route) -> SectionSelection? {
        guard let id = route.tail.first else { return nil }
        return SectionSelection(id: id == CallsRowModel.demoPersonAlias ? CallsRowModel.demoPersonID : id)
    }

    // MARK: shared helpers

    static func rows(_ m: WindowModel) -> [CallsRowModel] {
        guard let app = m.app else { return [] }
        return CallsRowModel.rows(history: app.history.records, activity: app.activity.items,
                                  hidden: app.history.hiddenFeedIDs)
    }

    static let speedDialPrefix = "dial:"

    /// The selected person: a Recent row or a Speed Dial contact.
    struct Person {
        var name: String
        var personID: String?
        var personKey: String
        var thread: String
    }

    static func person(_ id: String?, _ m: WindowModel) -> Person? {
        guard let id, let app = m.app else { return nil }
        if id.hasPrefix(speedDialPrefix) {
            let ref = String(id.dropFirst(speedDialPrefix.count))
            guard let c = app.contacts.pinnedContacts().first(where: { $0.id == ref }) else { return nil }
            let key = (c.userId ?? c.id).lowercased()
            return Person(name: c.displayName, personID: c.userId ?? c.id, personKey: key,
                          thread: oneToOne(named: c.displayName, m) ?? "")
        }
        guard let r = rows(m).first(where: { $0.id == id }) else { return nil }
        return Person(name: r.name, personID: r.personID, personKey: r.personKey,
                      thread: r.thread.isEmpty ? (oneToOne(named: r.name, m) ?? "") : r.thread)
    }

    /// Display-name hint for the 1:1 chat with `name` (enablement and
    /// presence only — rows carry no member IDs, so a same-name chat can
    /// belong to someone else; navigation/dialing resolve by identity).
    static func oneToOne(named name: String, _ m: WindowModel) -> String? {
        m.graph.chats.chats.first { !$0.is_group && $0.name == name }?.id
    }

    /// The chat to open for a person: their thread when it is a known
    /// chat, else the 1:1 chat named after them. A display-only hint
    /// (enablement/presence): navigation and dialing resolve the exact
    /// thread via `message`/`call` below.
    static func chatID(_ p: Person, _ m: WindowModel) -> String? {
        if !p.thread.isEmpty, m.graph.chats.chats.contains(where: { $0.id == p.thread }) { return p.thread }
        return oneToOne(named: p.name, m)
    }

    /// Call / Call Back: places the call on the person's thread and
    /// shows it in the chosen presentation. `video` places a 1:1 video
    /// call (`placeLiveVideo`), camera on; group and meeting threads are
    /// refused (no core video for them yet). When the person's identity
    /// is known the thread is the awaited, profile-bound resolve (msg-s2b
    /// F1) — never a same-name stranger's chat; identity-free rows keep
    /// the recorded thread.
    static func call(_ p: Person, _ m: WindowModel, video: Bool = false) {
        guard let app = m.app else { return }
        if let member = member(p) {
            Task { @MainActor in
                guard let id = await app.resolveOneToOneChatID(for: member) else { return }
                var resolved = p
                resolved.thread = id
                placeCall(resolved, m, video: video)
            }
            return
        }
        placeCall(p, m, video: video)
    }

    /// Synchronous placement on an already-resolved thread.
    private static func placeCall(_ p: Person, _ m: WindowModel, video: Bool) {
        guard let app = m.app, !p.thread.isEmpty else { return }
        if video, !canVideo(p, m) { return }
        guard m.beginCall(.person(name: p.name, thread: p.thread), video: video,
                           group: ConversationToolbar.isGroupCall(p.thread, m)) != nil else { return }
        if video { app.call.placeLiveVideo(threadID: p.thread) } else { app.call.placeLive(threadID: p.thread) }
    }

    /// Video is offered on a person's thread when it is a 1:1 chat: not a
    /// meeting thread, and not a known group chat.
    static func canVideo(_ p: Person, _ m: WindowModel) -> Bool {
        guard !p.thread.isEmpty, !p.thread.hasPrefix("19:meeting_") else { return false }
        return !(m.graph.chats.chats.first { $0.id == p.thread }?.is_group ?? false)
    }

    static func message(_ p: Person, _ m: WindowModel) {
        // msg-s2b F1: identity-known persons open their exact 1:1
        // (awaited, profile-bound) instead of the first same-name chat.
        if let member = member(p), let app = m.app, let nav = m.navigator {
            Task { @MainActor in
                guard let id = await app.resolveOneToOneChatID(for: member) else { return }
                nav.select(SectionSelection(id: id), in: .chat)
                nav.select(section: .chat)
            }
            return
        }
        guard let id = chatID(p, m) else { return }
        m.navigator?.select(SectionSelection(id: id), in: .chat)
        m.navigator?.select(section: .chat)
    }

    // MARK: Speed Dial and Recents edits

    /// The directory person behind a Calls person (Speed Dial pin): an
    /// orgid MRI becomes its AAD id; a Speed Dial row's user id or email
    /// passes through. Nil for ids that cannot pin (other MRI forms).
    static func member(_ p: Person) -> TeamMember? {
        guard let id = p.personID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        if let oid = Mri.oid(from: id) { return TeamMember(id: oid, displayName: p.name, userId: oid) }
        guard !Mri.isMri(id) else { return nil }
        return id.contains("@") ? TeamMember(id: id, displayName: p.name, email: id)
                                : TeamMember(id: id, displayName: p.name, userId: id)
    }

    static func isPinned(_ p: Person, _ m: WindowModel) -> Bool {
        guard let app = m.app, let member = member(p) else { return false }
        return app.contacts.isPinned(member)
    }

    static func addToSpeedDial(_ p: Person, _ m: WindowModel) {
        guard let app = m.app, let member = member(p) else { return }
        app.contacts.pin(member)
    }

    static func removeFromSpeedDial(_ p: Person, _ m: WindowModel) {
        guard let app = m.app, let member = member(p), let ref = ContactsStore.pinID(for: member) else { return }
        app.contacts.unpin(ref: ref)
    }

    /// Remove from Recents: a history record, or a realtime missed-call
    /// row (hidden from Calls; Activity keeps it). Removing a record
    /// also hides its record-path Activity twin, or the same missed
    /// call reappears as an act: row once its record is gone. Clears
    /// the selection when it pointed at the removed row.
    static func removeFromRecents(_ ids: [String], _ m: WindowModel) {
        guard let app = m.app else { return }
        var records = Set<String>()
        var feed = Set<String>()
        for id in ids {
            if id.hasPrefix(CallsRowModel.recordPrefix) {
                records.insert(String(id.dropFirst(CallsRowModel.recordPrefix.count)))
            } else if id.hasPrefix(CallsRowModel.activityPrefix) {
                feed.insert(String(id.dropFirst(CallsRowModel.activityPrefix.count)))
            }
        }
        for r in app.history.records where records.contains(r.id) {
            feed.insert(ActivityItem.makeID(kind: .missedCall, chatID: r.thread, messageID: r.id))
        }
        guard !records.isEmpty || !feed.isEmpty else { return }
        app.history.remove(recordIDs: records, feedIDs: feed)
        if let sel = m.nav.selection(in: .calls)?.id, ids.contains(sel) {
            m.navigator?.select(nil, in: .calls)
        }
    }

    /// Clear Call History…: confirm, then drop every recent call (records
    /// and the realtime missed-call rows; the Activity feed keeps them).
    /// The selection clears when it pointed at a removed row.
    static func clearHistory(_ m: WindowModel) {
        guard let app = m.app else { return }
        m.confirm(title: "Clear call history?", message: "Every recent call is removed from Calls. Missed calls stay in Activity.",
                  action: "Clear History") { [weak m] in
            guard let m else { return }
            performClearHistory(m)
        }
    }

    /// The confirmed clear (also the test seam: no alert).
    static func performClearHistory(_ m: WindowModel) {
        guard let app = m.app else { return }
        let feed = Set(app.activity.items.filter { $0.kind == .missedCall }.map(\.id))
        app.history.clear()
        app.history.remove(recordIDs: [], feedIDs: feed)
        if let sel = m.nav.selection(in: .calls)?.id, isRecent(sel) {
            m.navigator?.select(nil, in: .calls)
        }
    }

    static func isRecent(_ id: String?) -> Bool {
        guard let id else { return false }
        return id.hasPrefix(CallsRowModel.recordPrefix) || id.hasPrefix(CallsRowModel.activityPrefix)
    }

    static func testCall(_ m: WindowModel) {
        guard let app = m.app, m.beginCall(.test) != nil else { return }
        app.call.echoLive()
    }

    private func selectedID(_ m: WindowModel) -> String? {
        guard m.nav.section == .calls, m.nav.search == nil else { return nil }
        return m.nav.selection(in: .calls)?.id
    }

    private func selected(_ m: WindowModel) -> Person? {
        Self.person(selectedID(m), m)
    }

    // MARK: commands

    func perform(_ c: CommandID, arg: String?, _ m: WindowModel) -> Bool {
        // msg-s2a: call control needs a signed-in session, not merely an
        // app graph (no calls from signed-out cached rows).
        guard m.app?.mutationsAllowed == true else { return false }
        switch c {
        case CallsCommands.newCall:
            if m.nav.section != .calls { m.navigator?.select(section: .calls) }
            m.presentSheet(SheetRequest(CallsCommands.newCallSheet, in: .calls))
        case CallsCommands.phone:
            if m.nav.section != .calls { m.navigator?.select(section: .calls) }
            m.presentSheet(SheetRequest(CallsCommands.phoneSheet, in: .calls))
        case CallsCommands.testCall:
            Self.testCall(m)
        case CallsCommands.callBack:
            guard let p = selected(m) else { return false }
            Self.call(p, m)
        case CallsCommands.message:
            guard let p = selected(m) else { return false }
            Self.message(p, m)
        case CallsCommands.addToSpeedDial:
            guard let p = selected(m), !Self.isPinned(p, m) else { return false }
            Self.addToSpeedDial(p, m)
        case CallsCommands.removeFromSpeedDial:
            guard let p = selected(m), Self.isPinned(p, m) else { return false }
            Self.removeFromSpeedDial(p, m)
        case CallsCommands.removeFromRecents:
            guard let id = selectedID(m), Self.isRecent(id) else { return false }
            Self.removeFromRecents([id], m)
        case CallsCommands.clearHistory:
            Self.clearHistory(m)
        default:
            return false
        }
        return true
    }

    func validate(_ c: CommandID, arg: String?, _ m: WindowModel) -> CommandValidation {
        guard m.app?.mutationsAllowed == true else { return .disabled }
        let idle = m.call.map(\.ended) ?? true
        switch c {
        case CallsCommands.newCall, CallsCommands.testCall:
            return CommandValidation(enabled: idle)
        case CallsCommands.phone:
            return CommandValidation(enabled: true)
        case CallsCommands.callBack:
            guard let p = selected(m) else { return .disabled }
            return CommandValidation(enabled: idle && !p.thread.isEmpty)
        case CallsCommands.message:
            guard let p = selected(m) else { return .disabled }
            return CommandValidation(enabled: Self.chatID(p, m) != nil)
        case CallsCommands.addToSpeedDial:
            guard let p = selected(m) else { return .disabled }
            return CommandValidation(enabled: Self.member(p) != nil && !Self.isPinned(p, m))
        case CallsCommands.removeFromSpeedDial:
            guard let p = selected(m) else { return .disabled }
            return CommandValidation(enabled: Self.isPinned(p, m))
        case CallsCommands.clearHistory:
            return CommandValidation(enabled: !Self.rows(m).isEmpty)
        case CallsCommands.removeFromRecents:
            return CommandValidation(enabled: Self.isRecent(selectedID(m)) && selected(m) != nil)
        default:
            return .disabled
        }
    }

    func sheet(_ r: SheetRequest, _ m: WindowModel) -> AnyView? {
        guard let app = m.app else { return nil }
        if r.name == CallsCommands.newCallSheet {
            return AnyView(NewCallSheet(chats: m.graph.chats,
                                        contacts: NewChatSheet.directory(app, demo: m.options.demo),
                                        presence: app.presence))
        }
        guard r.name == CallsCommands.phoneSheet else { return nil }
        return AnyView(PhoneSheet(phone: app.phone))
    }
}
