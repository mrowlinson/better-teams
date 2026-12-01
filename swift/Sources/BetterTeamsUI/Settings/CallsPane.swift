// CallsPane.swift — Settings ▸ Calls (UI-SPEC §9.4, DL1): Show calls
// (radio group, default In Main Window; "Applies to your next call"),
// microphone / speaker / camera pickers, input level meter, camera
// preview and Test Call. The device part reuses the call's
// `CallDevices` (same pickers and meter as pre-join and the Devices
// popover); the pane owns its own instance (no call slot, so a speaker
// choice never reroutes a running call). Demo: fixed devices, a
// placeholder camera feed, no hardware, no stored preferences.
import OstMacCore
import SwiftUI

struct CallsSettingsPane: View {
    @Bindable var settings: CallSettings
    let devices: CallDevices
    let model: WindowModel?
    /// Evidence (demo route `settings/calls?test=1`): open the device test sheet at once.
    @MainActor static var evidenceOpenTest = false
    @State private var testing = CallsSettingsPane.evidenceOpenTest

    /// The pane's device model: live devices for a live account, the
    /// demo fixtures otherwise. The hardware scan stays lazy: nothing
    /// here touches devices — the pane loads on first appear, so opening
    /// any other Settings tab never scans.
    @MainActor
    static func devices(_ m: WindowModel?) -> CallDevices {
        let live = m?.app != nil && m?.options.demo == false
        return CallDevices(live: live, store: nil, camera: live ? CameraCapture() : nil)
    }

    var body: some View {
        Form {
            Section {
                Picker("Show calls:", selection: $settings.presentation) {
                    ForEach(CallPresentation.allCases, id: \.rawValue) { p in
                        Text(p.title).tag(p)
                    }
                }
                .pickerStyle(.radioGroup)
            }
            Section("Devices") {
                CallDevicesRows(devices: devices)
                LabeledContent("Test") {
                    Button("Test Speaker and Microphone\u{2026}") { testing = true }
                        .disabled(!devices.loaded)
                }
            }
            Section {
                LabeledContent {
                    Toggle("Push to Talk (hold ⌥Space)", isOn: Binding(
                        get: { AppSettings.shared.pushToTalk },
                        set: { AppSettings.shared.pushToTalk = $0 }))
                } label: {
                    InfoLabel(title: "Push to Talk", subject: "push to talk",
                              text: "Hold ⌥Space in a call to talk, release to mute again. Off unless you turn it on, like Teams.")
                }
            }
            Section("Camera") {
                // Mutual exclusion: a live call owns the one shared
                // global core camera, so the preview stays off while it
                // is up (and stops if a call starts under it).
                Toggle("Preview camera", isOn: Binding(get: { devices.previewWanted },
                                                       set: { devices.setSettingsPreview($0) }))
                    .disabled(callActive)
                if callActive {
                    Text("Preview is unavailable during a call.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let e = devices.error {
                    Text(e).font(.caption).foregroundStyle(.secondary)
                }
                CallTileView(tile: CallTile(id: "self", name: model?.ownDisplayName ?? "You", kind: .selfView,
                                            speaking: false, muted: false, cameraOn: devices.previewWanted),
                             camera: devices.capture)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(width: 240)
                    .frame(maxWidth: .infinity)
            }
            Section {
                LabeledContent {
                    Button("Start Test Call") { startTestCall() }
                        .disabled(model?.app == nil || model?.call?.ended == false)
                } label: {
                    InfoLabel(title: "Test call", subject: "the test call",
                              text: "Calls an echo service so you can hear yourself and check your devices.")
                }
            }
            // R23: sheets go through SheetPresenter (R17), which Settings
            // panes cannot reach; the device test expands inline instead.
            if testing {
                Section {
                    CallDeviceTestSheet(devices: devices, callActive: model?.call?.ended == false) { testing = false }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: SettingsWindowController.paneWidth)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            devices.load()
            devices.setLevelWanted(true, by: .settings)
        }
        .onDisappear {
            devices.setLevelWanted(false, by: .settings)
            // Explicit stop on disappear (never relies on a state
            // round-trip to release the shared camera).
            devices.setSettingsPreview(false)
        }
        .onChange(of: callActive) { _, active in
            if active { devices.setSettingsPreview(false) }
        }
    }

    /// A live call owns the shared camera; the Settings preview yields.
    private var callActive: Bool { model?.call?.ended == false }

    private func startTestCall() {
        guard let m = model else { return }
        CallsSection.testCall(m)
    }
}
