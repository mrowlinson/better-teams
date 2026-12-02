// PresenceSections.swift — Settings ▸ Notifications: own status (with
// "reset after" duration, Be Right Back / Appear Away, lock), automatic
// Away when the Mac is idle, and presence-schedule editing. Core:
// `PresenceTruthStore`, `PresenceScheduleStore`. Native Form controls.
import OstMacCore
import SwiftUI

struct PresenceStatusSection: View {
    @ObservedObject var truth: PresenceTruthStore
    @ObservedObject var presence: PresenceStore
    let live: Bool

    /// The account's real status; choosing applies at once (no Apply button).
    private var current: Binding<PresenceStatus> {
        Binding(
            get: { presence.own.flatMap { PresenceStatus(graphAvailability: $0.availability) } ?? .available },
            set: { truth.choose(status: $0) })
    }

    var body: some View {
        Section {
            Picker("Status", selection: current) {
                ForEach(PresenceStatus.allCases, id: \.rawValue) { Text($0.title).tag($0) }
            }
            .disabled(!live)
            Picker("Reset after", selection: $truth.resetAfter) {
                ForEach(PresenceLockDuration.allCases, id: \.rawValue) {
                    Text($0 == .untilOff ? "Never" : $0.label).tag($0)
                }
            }
            LabeledContent("Locked") {
                HStack {
                    Text(DiagnosticsFormat.presenceLockLine(lock: truth.lock))
                        .foregroundStyle(.secondary)
                    if truth.isLocked() {
                        Button("Unlock") { truth.unlock() }
                    }
                }
            }
            Toggle("Away when this Mac is idle", isOn: $truth.autoAway)
            Toggle("Back to Available on input", isOn: $truth.restoreOnActivity)
            LabeledContent("This Mac", value: truth.activitySummary)
        } header: {
            InfoHeader(title: "My Status", subject: "my status",
                       text: "A timed status is pinned against idle Away and schedule windows until it ends.")
        }
    }
}

/// Out of office (OOO-SET): current overlay as read from the unified
/// presence service, plus an editor (message + start + duration) that
/// saves via PATCH /me/mailboxSettings. The duration reuses the status
/// "Reset after" picker: Never = always on, anything else schedules
/// start → start+duration. Saves are explicit (Set / Turn off) and
/// live-only; demo binds an inert store.
struct OutOfOfficeSection: View {
    @ObservedObject var presence: PresenceStore
    @StateObject private var ooo = OutOfOfficeStore()
    let live: Bool
    @State private var message = ""
    @State private var start = Date()
    @State private var duration: PresenceLockDuration = .untilOff
    /// Explicit external-reply choice (review-sec4 S12): no implicit
    /// default — Off unless the user picks otherwise.
    @State private var externalAudience = 0 // 0 off, 1 contacts, 2 everyone
    @State private var externalMessage = ""
    /// The start picker is seeded from the confirmed server load, never
    /// from the stale pre-refresh value — and a seed never overwrites an
    /// edit the user already typed (message.md §10).
    @State private var startTouched = false

    /// Current overlay (server echo when signed in, adopted otherwise).
    private var overlay: (title: String, note: String?) {
        if let mine = presence.own, mine.outOfOffice == true {
            return ("Out of Office", mine.outOfOfficeNote)
        }
        return (ooo.setting.summary(), nil)
    }

    var body: some View {
        Section {
            LabeledContent("Status", value: overlay.title)
            if let note = overlay.note, !note.isEmpty {
                LabeledContent("Reply", value: note.count > 60 ? String(note.prefix(59)) + "…" : note)
            }
            TextField("Reply message", text: $message, prompt: Text("Out of office reply"))
                .disabled(!live || ooo.loading)
            DatePicker("Starts", selection: $start, displayedComponents: [.date, .hourAndMinute])
                .disabled(!live || ooo.loading || duration == .untilOff)
            Picker("Duration", selection: $duration) {
                ForEach(PresenceLockDuration.allCases, id: \.rawValue) {
                    Text($0 == .untilOff ? "Never (always on)" : $0.label).tag($0)
                }
            }
            .disabled(!live || ooo.loading)
            Picker("External replies", selection: $externalAudience) {
                Text("Off").tag(0)
                Text("Contacts only").tag(1)
                Text("Everyone").tag(2)
            }
            .disabled(!live || ooo.loading)
            if externalAudience != 0 {
                TextField(
                    "External reply", text: $externalMessage,
                    prompt: Text("Reply sent outside the org"))
                    .disabled(!live || ooo.loading)
            }
            HStack {
                Button("Set Out of Office") {
                    ooo.save(.scheduled(
                        message: message, start: start, duration: duration,
                        external: chosenExternal),
                    // Post-write presence refresh (message.md §10): the
                    // overlay reads the server echo, so re-read it once
                    // the save lands instead of showing the stale one.
                    onSaved: { if live { presence.refreshOwnSoon() } })
                }
                .disabled(!live || ooo.loading || !canSet)
                Button("Turn Off", role: .destructive) {
                    ooo.save(.off, onSaved: { if live { presence.refreshOwnSoon() } })
                }
                    .disabled(!live || ooo.loading)
            }
            if let error = ooo.error {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            InfoHeader(title: "Out of Office", subject: "out of office",
                       text: "Replies come from your mailbox, not your status. Never means always on until turned off.")
        }
        .onAppear {
            if live { ooo.refresh() }
        }
        // Seed the start picker from the CONFIRMED load (message.md §10),
        // never from the stale pre-refresh value — and never over a
        // start the user already picked.
        .onChange(of: ooo.setting) { _, new in
            guard !startTouched, let s = new.start else { return }
            start = s
        }
        .onChange(of: start) { _, _ in startTouched = true }
    }

    /// The user's explicit external choice: enabling external replies
    /// requires its own message (never a copy of the internal one).
    private var chosenExternal: OutOfOfficeExternal {
        let trimmed = externalMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        return switch externalAudience {
        case 1: .contactsOnly(message: trimmed)
        case 2: .all(message: trimmed)
        default: .none
        }
    }

    /// Set needs the internal message, plus a non-blank external
    /// message whenever external replies are enabled.
    private var canSet: Bool {
        guard !message.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if externalAudience != 0,
           externalMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return false
        }
        return true
    }
}

struct PresenceScheduleSection: View {
    @ObservedObject var schedule: PresenceScheduleStore

    /// The cap notice follows current state (message.md §10): a stale
    /// flag would keep showing the limit after a deletion.
    private var atLimit: Bool { schedule.entries.count >= PresenceScheduleStore.maxEntries }

    var body: some View {
        Section {
            Toggle("Set my status on a schedule", isOn: $schedule.enabled)
            ForEach($schedule.entries) { $entry in
                let n = (schedule.entries.firstIndex { $0.id == entry.id } ?? 0) + 1
                let many = schedule.entries.count > 1
                Picker(many ? "Schedule \(n) status" : "Status", selection: $entry.status) {
                    ForEach(PresenceStatus.allCases, id: \.rawValue) { Text($0.title).tag($0) }
                }
                WindowEditor(window: $entry.window, title: many ? "Schedule \(n)" : "Enabled",
                             remove: { schedule.removeEntry(id: entry.id) })
            }
            Button("Add Schedule") {
                _ = schedule.addEntry(
                    PresenceScheduleEntry(window: QuietHoursWindow(
                        enabled: true, startMinutes: 9 * 60, endMinutes: 17 * 60, days: [2, 3, 4, 5, 6])))
            }
        } header: {
            Text("Presence Schedule")
        } footer: {
            if atLimit {
                Text("Up to \(PresenceScheduleStore.maxEntries) schedules.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
