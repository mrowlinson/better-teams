// ChatsPane.swift — Settings ▸ Chats (UI-SPEC §9.4): Return-to-send ·
// density · text size · translation language · templates (list + edit
// fields) · scheduled messages · read receipts and presence (ghost
// mode) · blocked people · quick composer (enable, hotkey recorder) ·
// GIF key (Keychain). Core stores where they exist (`DensityStore`,
// `TranslationStore`, `CannedResponsesStore`, `ScheduledSendStore`,
// `GhostStore`, `BlockedStore`, `KlipyClient` key); app settings
// otherwise. Demo binds to the demo stores and never reads the Keychain.
import OstMacCore
import SwiftUI

struct ChatsPane: View {
    @Bindable var settings: AppSettings
    @ObservedObject var density: DensityStore
    @ObservedObject var translation: TranslationStore
    @ObservedObject var canned: CannedResponsesStore
    @ObservedObject var scheduled: ScheduledSendStore
    @ObservedObject var ghost: GhostStore
    @ObservedObject var privacy: PrivacyStore
    @ObservedObject var blocked: BlockedStore
    let model: WindowModel
    @Environment(\.contentTextScale) private var scale
    @State private var template: UUID?
    @State private var templateTitle = ""
    @State private var templateBody = ""
    @State private var templateIssue: String?
    @State private var combo = QuickComposerController.combo()
    @State private var gifKey = ""
    @State private var gifSaved = false
    @State private var gifSaveError: String?

    @MainActor
    static func make(_ m: WindowModel?) -> AnyView {
        guard let m, let app = m.app else { return AnyView(SettingsUnavailable(text: "Sign in to set chat options.")) }
        return AnyView(ChatsPane(settings: .shared, density: app.density,
                                 translation: ConversationServices.of(m).translation, canned: app.canned,
                                 scheduled: app.scheduled, ghost: app.ghost, privacy: app.privacy, blocked: app.blocked, model: m))
    }

    /// Translation targets offered (plus the current one if elsewhere).
    static let languages = ["en", "es", "fr", "de", "it", "pt", "nl", "sv", "da", "nb", "fi", "pl", "ja", "ko",
                            "zh-Hans"]

    private var demo: Bool { model.options.demo }

    var body: some View {
        // C6: the pane outgrew its 560 slot (Privacy + Ghost Mode sit
        // below Templates with no way to reach them). The Form scrolls
        // inside the fixed slot — NotificationsPane M1 precedent.
        ScrollView(.vertical) {
            Form {
            Section("Messages") {
                Toggle(isOn: $settings.returnSends) {
                    InfoLabel(title: "Return sends the message", subject: "the Return key",
                              text: settings.returnSends ? "Shift-Return starts a new line." : "Shift-Return sends; Return starts a new line.")
                }
                Picker("Density", selection: $density.mode) {
                    ForEach(MessageDensity.allCases, id: \.rawValue) { Text($0.displayName).tag($0) }
                }
                Picker("Text size", selection: Binding(get: { model.textScale }, set: { model.setTextScale($0) })) {
                    ForEach(TextScaleSteps.steps, id: \.description) { v in
                        Text(v == 1.0 ? "Default" : "\(Int((v * 100).rounded()))%").tag(v)
                    }
                }
                Picker("Translate to", selection: $translation.targetLanguageCode) {
                    ForEach(languageCodes, id: \.description) { code in
                        Text(Locale.current.localizedString(forIdentifier: code) ?? code).tag(code)
                    }
                }
            }
            Section("Chat List") {
                Toggle(isOn: $settings.combinedChatsChannels) {
                    InfoLabel(title: "Show channels in the chat list", subject: "the combined chat list",
                              text: "The chat list adds a Channels section below the chats. A channel opens in Teams.")
                }
            }
            Section {
                List(canned.templates, selection: $template) { t in
                    Text(t.title).tag(t.id)
                }
                .frame(height: 96)
                .overlay {
                    if canned.templates.isEmpty {
                        Text("No templates").foregroundStyle(.secondary)
                    }
                }
                .onChange(of: template) { _, id in load(id) }
                TextField("Name", text: $templateTitle, prompt: Text("Name"))
                    .textFieldStyle(.roundedBorder)
                TextField("Text", text: $templateBody, prompt: Text("Text"), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...5)
                HStack {
                    Button(template == nil ? "Add Template" : "Save") { saveTemplate() }
                        .disabled(templateTitle.isEmpty || templateBody.isEmpty)
                    Button("Delete") { deleteTemplate() }
                        .disabled(template == nil)
                    if template != nil {
                        Button("New") { template = nil; templateTitle = ""; templateBody = "" }
                    }
                }
            } header: {
                Text("Templates")
            } footer: {
                if let templateIssue {
                    Text(templateIssue).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Scheduled Messages") {
                if scheduled.items.isEmpty {
                    Text("No scheduled messages.").foregroundStyle(.secondary)
                } else {
                    ForEach(scheduled.items) { item in
                        LabeledContent {
                            Button("Cancel") { scheduled.cancel(id: item.id) }
                        } label: {
                            Text(item.chatName)
                            (Text(item.fireAt.formatted(date: .abbreviated, time: .shortened)) + Text(" · ")
                                + Text(DraftBody.styled(item.text, scale: scale)))
                                .lineLimit(1)
                        }
                    }
                }
            }
            // D2: ownerless items from the legacy shared queue are set
            // aside here (never sent). Review + discard.
            if !scheduled.quarantined.isEmpty {
                Section {
                    ForEach(scheduled.quarantined) { item in
                        LabeledContent {
                            Button("Discard") { scheduled.discardQuarantined(id: item.id) }
                        } label: {
                            Text(item.chatName)
                            (Text(item.fireAt.formatted(date: .abbreviated, time: .shortened)) + Text(" · ")
                                + Text(DraftBody.styled(item.text, scale: scale)))
                                .lineLimit(1)
                        }
                    }
                } header: {
                    // TEXTWALL guard: explanation lives behind the (i)
                    // button, never as footer/caption text.
                    InfoHeader(title: "Quarantined Scheduled Messages",
                               subject: "quarantined scheduled messages",
                               text: "Saved before account scoping; the owner is unknown, so they never send.")
                }
            }
            Section {
                // C6 privacy remainder (SET-10): standalone toggles —
                // no ghost master needed. S3: each toggle gates automatic
                // signals only at the last write; the (i) notes state the
                // explicit-action exceptions instead of silently applying
                // them (TEXTWALL: no inline explanatory text in Settings).
                Toggle(isOn: $privacy.sendReadReceipts) {
                    InfoLabel(title: "Send read receipts", subject: "read receipts",
                              text: "Off stops automatic read receipts. Mark as read still sends a receipt.")
                }
                Toggle(isOn: $privacy.broadcastPresence) {
                    InfoLabel(title: "Broadcast my presence", subject: "presence broadcast",
                              text: "Off stops every presence write, including scheduled sets and manual locks. A lock still records; its write goes out when re-enabled.")
                }
            } header: {
                Text("Privacy")
            }
            Section {
                Toggle("Ghost mode", isOn: $ghost.master)
                Toggle("Don\u{2019}t send read receipts", isOn: $ghost.suppressReceipts)
                    .disabled(!ghost.master)
                Toggle("Hold my presence and typing", isOn: $ghost.suppressPresence)
                    .disabled(!ghost.master)
            } header: {
                Text("Ghost Mode")
            }
            Section("Blocked People") {
                if blocked.users.isEmpty {
                    Text("No one is blocked.").foregroundStyle(.secondary)
                } else {
                    ForEach(blocked.sortedUsers) { u in
                        LabeledContent(u.displayName) {
                            Button("Unblock") { blocked.unblock(chatID: u.chatID) }
                        }
                    }
                }
            }
            Section {
                Toggle("Quick composer", isOn: $settings.quickComposer)
                LabeledContent("Shortcut") {
                    HotKeyRecorder(combo: combo) { c in
                        combo = c
                        QuickComposerController.setCombo(c)
                        settings.noteQuickComposerChange()
                    }
                    .disabled(!settings.quickComposer)
                }
                Button("Reset to Default (\(QuickComposeCombo.default.displayString))") {
                    combo = .default
                    QuickComposerController.resetCombo()
                    settings.noteQuickComposerChange()
                }
                .disabled(!settings.quickComposer || combo == .default)
            } header: {
                InfoHeader(title: "Quick Composer", subject: "the quick composer",
                           text: "A shortcut that opens a small window to message a recent chat from any app.")
            }
            Section {
                if demo {
                    Text("The demo uses sample GIFs.").foregroundStyle(.secondary)
                } else {
                    SecureField("Klipy API key", text: $gifKey)
                    Button("Save Key") {
                        do {
                            try KlipyClient.saveKey(gifKey)
                            gifKey = ""
                            gifSaved = true
                            gifSaveError = nil
                        } catch {
                            gifSaved = false
                            gifSaveError = "Couldn't save the key: \(error)"
                        }
                    }
                    .disabled(gifKey.isEmpty)
                }
            } header: {
                InfoHeader(title: "GIFs", subject: "GIF search",
                           text: "GIF search needs a Klipy key, kept in your Keychain.")
            } footer: {
                if gifSaved { Text("Key saved.").font(.caption).foregroundStyle(.secondary) }
                if let gifSaveError { Text(gifSaveError).font(.caption).foregroundStyle(.secondary) }
            }
            }
            .formStyle(.grouped)
        }
        .frame(width: SettingsWindowController.paneWidth, height: 560)
    }

    private var languageCodes: [String] {
        let cur = translation.targetLanguageCode
        return Self.languages.contains(cur) || cur.isEmpty ? Self.languages : [cur] + Self.languages
    }

    private func load(_ id: UUID?) {
        guard let t = canned.templates.first(where: { $0.id == id }) else { return }
        templateTitle = t.title
        templateBody = t.body
    }

    /// Adds a new template, or saves the selected one (refusals shown).
    private func saveTemplate() {
        if let id = template {
            templateIssue = canned.update(id: id, title: templateTitle, body: templateBody)
        } else {
            templateIssue = canned.add(title: templateTitle, body: templateBody)
            if templateIssue == nil { template = canned.templates.last?.id }
        }
    }

    private func deleteTemplate() {
        guard let id = template else { return }
        canned.delete(id: id)
        template = nil
        templateTitle = ""
        templateBody = ""
    }
}
