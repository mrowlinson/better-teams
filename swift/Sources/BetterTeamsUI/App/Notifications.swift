// Notifications.swift — the app side of notifications (UI-SPEC §9.3).
//
// Categories live in the core (`Notifier.setup`): MESSAGE (`OM_MESSAGE`,
// `OM_MENTION`: Reply, Mark as Read), CALL (`OM_CALL`: Accept, Decline)
// and MEETING (`OM_MEETING`: Join). The rules engine (ChatFilter,
// NotifyRule, quiet hours, Focus sync, keyword and mention alerts, mute
// and snooze) decides and posts message banners in the core, unchanged.
// This file routes the responses the core's shared delegate re-posts to
// the window through `Navigator` (click-through), keeps the foreground
// rule's snapshot current (`ForegroundBannerPolicy`), and schedules the
// MEETING reminders, and draws sender avatars for message banners
// (communication notifications, §9.3). Demo and evidence runs never post
// a system notification and never request permission.
import AppKit
import Combine
import OstMacCore
import SwiftUI
import UserNotifications

@MainActor
final class NotificationRouter {
    /// System notifications only for live runs (never demo or evidence).
    static func postsSystemNotifications(_ o: LaunchOptions) -> Bool { !o.demo && !o.evidence }

    private weak var shell: ShellWindowController?
    private var observers: [NSObjectProtocol] = []
    private var subs: Set<AnyCancellable> = []
    private(set) var reminders: MeetingReminders?

    init(shell: ShellWindowController) {
        self.shell = shell
        let m = shell.model
        // Demo and evidence runs never post a system notification, on
        // ANY path (not just the message banners the old code guarded).
        // Type-level flag: setting it must not instantiate the shared
        // Notifier (its center handle cannot exist headless).
        Notifier.systemPostsAllowed = Self.postsSystemNotifications(m.options)
        guard let app = m.app else { return }
        observe(.omNotifOpenChat) { [weak self] info in
            guard let id = info["chatID"] as? String else { return }
            // msg-s2b F4: the single broadcast action site — verify,
            // switch and resolve in the coordinator, then drive THIS
            // window's Navigator to the exact chat. Foreign clicks are
            // never dropped on the assumption the core switches first
            // (its switch is async); the coordinator reports the real
            // outcome and only then does the section switch.
            Task { [weak self] in
                guard let self, let wc = self.shell, let app = wc.model.app else { return }
                guard await app.openFromNotification(
                    chatID: id, accountID: info["accountID"] as? String)
                else { return }
                self.bringForward(wc)
                self.open(Route(path: ["chat", id]))
            }
        }
        observe(.omNotifMarkRead) { info in
            guard let id = info["chatID"] as? String else { return }
            // The core verifies the banner's account (switching when
            // foreign); a refused switch drops instead of marking the
            // wrong account's store. Async: the switch suspends on a
            // worker (review-acc1 A2).
            Task {
                if !(await app.markReadFromNotification(
                    chatID: id, accountID: info["accountID"] as? String))
                {
                    Notifier.shared.postSystem(
                        title: "OstMac: mark as read failed",
                        body: "Couldn't mark that message read.")
                }
            }
        }
        observe(.omNotifPresenceUndo) { info in
            // Undo names its exact offer: a tap for a superseded offer
            // never undoes the replacement.
            app.presenceTruth.undoLastAutoChange(expectedID: info["offerID"] as? String)
        }
        observe(.omNotifShowCall) { [weak self] _ in
            self?.shell?.model.call?.show()
        }
        observe(.omNotifLobby) { [weak self] info in
            guard let id = info["participantID"] as? String else { return }
            guard let session = self?.shell?.model.call else {
                // No call to act on: the wait is over — withdraw it.
                CallSession.withdrawLobby(participantIDs: [id])
                return
            }
            // Exact account: a banner naming another account is stale —
            // withdraw it loud instead of admitting into the wrong call.
            if let acct = info["accountID"] as? String,
               acct != session.model?.graph.graphAccountID
            {
                CallSession.withdrawLobby(participantIDs: [id])
                Notifier.shared.postSystem(
                    title: "OstMac: lobby request expired",
                    body: "That lobby request is no longer current.")
                return
            }
            // Exact call, still current: the live queue must still be
            // the one that posted, and the participant still waiting.
            // Anything else (new call, admitted/denied/left) withdraws
            // loud instead of acting on the wrong wait.
            let liveToken = session.meetingVideo.map { lobbySessionToken($0.lobbyQueue) }
            let stillWaiting = session.meetingVideo?.lobbyQueue.waiting.contains { $0.id == id } ?? false
            guard info["sessionToken"] as? String == liveToken, stillWaiting else {
                CallSession.withdrawLobby(participantIDs: [id])
                Notifier.shared.postSystem(
                    title: "OstMac: lobby request expired",
                    body: "That lobby request is no longer current.")
                return
            }
            if info["admit"] as? Bool == true, let lobby = session.meetingVideo?.lobbyQueue {
                Task { await lobby.admit(id: id) }
            } else {
                session.show()
            }
        }
        observe(.omNotifMeeting) { [weak self] info in
            guard let id = info["meetingID"] as? String else { return }
            // A foreign banner switches first (like open/reply) and
            // re-resolves the meeting there; a refused switch drops
            // instead of joining the wrong account's meeting. Async:
            // the switch suspends on a worker (review-acc1 A2).
            Task { [weak self] in
                guard let self, let wc = self.shell else { return }
                if let acct = info["accountID"] as? String, acct != app.accounts.activeID {
                    guard await app.switchAccount(to: acct),
                          app.meetings.meetings.contains(where: { $0.id == id })
                    else {
                        Notifier.shared.postSystem(
                            title: "OstMac: couldn't join meeting",
                            body: "Couldn't switch to the meeting's account.")
                        return
                    }
                }
                let join = info["join"] as? Bool ?? false
                if join, let meeting = app.meetings.meetings.first(where: { $0.id == id }) {
                    self.bringForward(wc)
                    CalendarSection.join(meeting, wc.model)
                } else {
                    self.open(Route(path: ["calendar", id]))
                }
            }
        }
        // Foreground rule: the conversation on screen never banners;
        // banners while active follow Settings ▸ General.
        app.$openChatID.sink { [weak self] _ in self?.queuePolicy() }.store(in: &subs)
        AppSettings.shared.changes.sink { [weak self] in self?.queuePolicy() }.store(in: &subs)
        syncPolicy()
        if Self.postsSystemNotifications(m.options) {
            reminders = MeetingReminders(meetings: app.meetings, accountID: { [weak app] in app?.accounts.activeID })
            SystemNotificationCenter.senderImage = { Self.avatarPNG($0) }
            // Quiet banner with Undo for every automatic status change;
            // withdrawn once the offer is used, dismissed or expired.
            app.presenceTruth.$undoOffer.dropFirst().removeDuplicates().sink { offer in
                let center = UNUserNotificationCenter.current()
                guard let offer, !offer.isExpired() else {
                    center.removeDeliveredNotifications(withIdentifiers: [PresenceUndoInfo.requestID])
                    return
                }
                center.add(UNNotificationRequest(identifier: PresenceUndoInfo.requestID,
                                                 content: PresenceUndoInfo.makeContent(offer), trigger: nil))
            }.store(in: &subs)
        }
    }

    /// The sender's monogram avatar (the one rows show, G6: no photos)
    /// as PNG for the banner.
    static func avatarPNG(_ name: String) -> Data? {
        let r = ImageRenderer(content: Avatar(name: name, diameter: 64))
        r.scale = 2
        guard let cg = r.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }

    private func observe(_ name: Notification.Name, _ body: @escaping @MainActor ([AnyHashable: Any]) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
            let info = note.userInfo ?? [:]
            MainActor.assumeIsolated { body(info) }
        })
    }

    private func open(_ route: Route) {
        guard let wc = shell else { return }
        bringForward(wc)
        wc.navigator.apply(route)
    }

    private func bringForward(_ wc: ShellWindowController) {
        NSApp.activate()
        wc.window?.makeKeyAndOrderFront(nil)
    }

    private var policyQueued = false

    /// Publishers fire in willSet; read the values after they land.
    private func queuePolicy() {
        guard !policyQueued else { return }
        policyQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.policyQueued = false
            self?.syncPolicy()
        }
    }

    private func syncPolicy() {
        ForegroundBannerPolicy.shared.update(onScreenChatID: shell?.model.app?.openChatID,
                                             bannersWhileActive: AppSettings.shared.bannersWhileActive)
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }
}

/// MEETING reminders (§9.3): one pending request per upcoming online
/// meeting, delivered 5 minutes before it starts (a notification
/// trigger, no app timer). Live only; re-synced whenever the meetings
/// list changes, so moved or cancelled meetings never ring stale.
/// Reconciles against the notification center's ACTUAL pending
/// requests (not just the in-memory set), so a previous process's
/// survivors are discovered and withdrawn; request ids are
/// account-namespaced, so two accounts never share or steal a request.
@MainActor
final class MeetingReminders {
    /// System cap on pending requests (shared with every category).
    static let pendingCap = 64
    /// Our id space: every reminder request starts here.
    static let idPrefix = "meeting-"

    private var sub: AnyCancellable?
    private var scheduled: Set<String> = []
    /// Guards the getPending round-trip: a switch/sign-out mid-fetch
    /// must not publish the old account's plan.
    private var syncGeneration = 0
    /// Owning account at schedule time (nil = unknown); the banner
    /// carries it so Join verifies before acting. Nothing schedules
    /// without an owner.
    private let accountID: () -> String?

    init(meetings: MeetingsViewModel, accountID: @escaping () -> String? = { nil }) {
        self.accountID = accountID
        sub = meetings.$meetings.sink { [weak self] list in self?.sync(list, now: Date()) }
    }

    /// Requests to schedule: online meetings with a join link whose
    /// reminder instant is still ahead. Keyed by account-namespaced
    /// request id (pure, id → (item, fire date)). The fire instant
    /// comes from the UTC instant when known, else the localized wall
    /// string; capped to the nearest `pendingCap` meetings.
    static func plan(_ list: [MeetingItem], now: Date, accountID: String?) -> [String: (MeetingItem, Date)] {
        guard let accountID, !accountID.isEmpty else { return [:] }
        var dated: [(String, MeetingItem, Date)] = []
        for m in list where m.isOnline && m.joinURL?.isEmpty == false {
            let start = CalendarTime.instant(m.utcStart) ?? CalendarFormat.date(m.start)
            guard let start else { continue }
            let fire = start.addingTimeInterval(-MeetingNotifyInfo.leadTime)
            guard fire > now else { continue }
            dated.append((MeetingNotifyInfo.requestID(accountID: accountID, meetingID: m.id), m, fire))
        }
        dated.sort { $0.2 < $1.2 }
        var out: [String: (MeetingItem, Date)] = [:]
        for (id, m, fire) in dated.prefix(pendingCap) { out[id] = (m, fire) }
        return out
    }

    /// Pure reconcile: actual pending ids vs the plan. Removes every
    /// pending id in our space that the plan no longer wants (covers
    /// previous-process survivors and sign-out), adds planned ids the
    /// center lacks (capped to `room` free slots).
    static func reconcile(planned: Set<String>, pending: [String], room: Int) -> (remove: [String], add: [String]) {
        let pendingSet = Set(pending)
        let remove = pendingSet.filter { $0.hasPrefix(idPrefix) && !planned.contains($0) }.sorted()
        let add = planned.subtracting(pendingSet).sorted().prefix(max(room, 0)).map { $0 }
        return (remove, Array(add))
    }

    private func sync(_ list: [MeetingItem], now: Date) {
        let planned = Self.plan(list, now: now, accountID: accountID())
        syncGeneration += 1
        let gen = syncGeneration
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { [weak self] requests in
            Task { @MainActor [weak self] in
                guard let self, gen == self.syncGeneration else { return }
                let pending = requests.map(\.identifier)
                let room = max(0, Self.pendingCap - pending.count)
                let (remove, add) = Self.reconcile(
                    planned: Set(planned.keys), pending: pending, room: room)
                if !remove.isEmpty {
                    center.removePendingNotificationRequests(withIdentifiers: remove)
                    center.removeDeliveredNotifications(withIdentifiers: remove)
                }
                let byID = planned
                for id in add {
                    guard let entry = byID[id] else { continue }
                    let interval = entry.1.timeIntervalSinceNow
                    guard interval > 0 else { continue }
                    let owner = self.accountID()
                    let content = MeetingNotifyInfo.makeContent(
                        subject: entry.0.subject, meetingID: entry.0.id, accountID: owner)
                    center.add(
                        UNNotificationRequest(
                            identifier: id, content: content,
                            trigger: UNTimeIntervalNotificationTrigger(
                                timeInterval: interval, repeats: false)),
                        withCompletionHandler: { [weak self] error in
                            if let error {
                                Task { @MainActor [weak self] in
                                    self?.lastError = String(describing: error)
                                }
                            }
                        })
                }
                self.scheduled = Set(planned.keys)
            }
        }
    }

    /// The last schedule failure (notification-center error), if any.
    private(set) var lastError: String?
}
