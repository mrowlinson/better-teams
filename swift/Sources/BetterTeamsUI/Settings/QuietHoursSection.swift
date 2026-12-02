// QuietHoursSection.swift — Settings ▸ Notifications: Do Not Disturb with
// auto-expire, and any number of quiet-hours windows with weekdays
// (`QuietHoursStore`). Native Form controls only.
import OstMacCore
import SwiftUI

struct DoNotDisturbSection: View {
    @ObservedObject var quiet: QuietHoursStore

    var body: some View {
        Section {
            Toggle("Do Not Disturb", isOn: Binding(
                get: { quiet.dndActive() },
                set: { on in
                    if on { quiet.enableDND(quiet.pendingDNDOption) } else { quiet.disableDND() }
                }))
            Picker("Turn off", selection: Binding(
                get: { quiet.pendingDNDOption },
                set: { option in
                    // Re-applied while on, so the new expiry takes effect at once.
                    if quiet.dndActive() { quiet.enableDND(option) } else { quiet.pendingDNDOption = option }
                })) {
                ForEach(DNDDuration.allCases, id: \.rawValue) { Text($0.label).tag($0) }
            }
        } header: {
            InfoHeader(title: "Do Not Disturb", subject: "Do Not Disturb",
                       text: "Silences banners until it turns off by itself or you switch it off.")
        } footer: {
            if quiet.dndActive() {
                Text("Banners are silenced \(quiet.dndStatus()).").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct QuietHoursSection: View {
    @ObservedObject var quiet: QuietHoursStore
    @ObservedObject var focus: FocusSyncStore

    /// The cap notice follows current state (message.md §10): a stale
    /// flag would keep showing the limit after a deletion.
    private var atLimit: Bool { quiet.windows.count >= QuietHoursStore.maxWindows }

    var body: some View {
        Section {
            // Stable window IDs (message.md §10): editors bind by id, so
            // deleting a window keeps each surviving editor on its own
            // window instead of the row that slid into its offset.
            ForEach($quiet.windows) { $window in
                WindowEditor(window: $window,
                             title: quiet.windows.count > 1 ? "Window \(number(of: window))" : "Quiet hours",
                             remove: isFirst(window) ? nil : { quiet.removeWindow(id: window.id) })
            }
            Button("Add Window") { _ = quiet.addWindow() }
            Toggle("Stay quiet while a Focus is on", isOn: $focus.syncEnabled)
        } header: {
            Text("Quiet Hours")
        } footer: {
            if atLimit {
                Text("Up to \(QuietHoursStore.maxWindows) windows.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Display number follows the window's current position (1-based).
    private func number(of window: QuietHoursWindow) -> Int {
        (quiet.windows.firstIndex(of: window) ?? 0) + 1
    }

    /// Window #1 is pinned (the store clears it instead of dropping it).
    private func isFirst(_ window: QuietHoursWindow) -> Bool {
        quiet.windows.first == window
    }
}

/// One window: enable switch, From/To, weekdays, optional Remove.
struct WindowEditor: View {
    @Binding var window: QuietHoursWindow
    let title: String
    var remove: (() -> Void)?

    var body: some View {
        Toggle(title, isOn: $window.enabled)
        if window.enabled {
            WindowTimeFields(window: $window)
            WeekdayPicker(days: $window.days)
        }
        if let remove {
            Button("Remove", role: .destructive, action: remove)
        }
    }
}
