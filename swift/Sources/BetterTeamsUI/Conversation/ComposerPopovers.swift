// ComposerPopovers.swift — transient pickers anchored to the composer
// (UI-SPEC §6.2.2, §9.5): @-mention suggestions, reaction More…, GIF
// search, sticker pick, Send Later. One at a time (`ComposerPopover`);
// work is kept when a popover auto-closes (the draft lives in
// `ComposerModel`).
import AppKit
import OstMacCore
import SwiftUI
import UniformTypeIdentifiers

/// R4: index-stable identity for picker rows with no model id, built
/// before the ForEach so no banned identity form appears inside it.
private struct IndexedRow<E>: Identifiable {
    let id: Int
    let entry: E
}

private func indexed<E>(_ entries: [E]) -> [IndexedRow<E>] {
    entries.enumerated().map { IndexedRow(id: $0.offset, entry: $0.element) }
}

struct ComposerPopoverContent: View {
    let popover: ComposerPopover
    let chatID: String
    let chatName: String
    let conv: ConversationStore
    @ObservedObject var composer: ComposerModel
    let services: ConversationServices
    let roster: [String]
    let tagNames: Set<String>
    let mentionIndex: Int
    let pickMention: (String) -> Void
    @Environment(\.windowModel) private var model

    var body: some View {
        switch popover {
        case .mention:
            MentionPicker(names: roster, tags: tagNames, selected: mentionIndex, pick: pickMention)
        case .reaction(let id):
            ReactionPicker { emoji in
                conv.react(messageID: id, emoji: emoji)
                composer.popover = nil
            }
        case .gif:
            GIFPicker(services: services) { gif in
                let d = composer.draft(chatID)
                composer.setDraft(d.isEmpty ? gif.fullURL : "\(d) \(gif.fullURL)", for: chatID)
                composer.popover = nil
                composer.requestFocus(chatID: chatID)
            }
        case .praise:
            PraiseComposer(conv: conv, composer: composer)
        case .loop:
            LoopComposer(conv: conv, composer: composer)
        case .sticker:
            StickerPicker { pngPath, label in
                conv.sendSticker(pngPath: pngPath, label: label)
                composer.popover = nil
                composer.requestFocus(chatID: chatID)
            } cancel: {
                composer.popover = nil
            }
        case .sendLater:
            if let scheduled = services.scheduled(model) {
                SendLaterPicker(text: composer.draft(chatID)) { date in
                    if scheduled.enqueue(chatID: chatID, chatName: chatName, text: composer.draft(chatID),
                                         fireAt: date) != nil
                    {
                        composer.setDraft("", for: chatID)
                    }
                    composer.popover = nil
                } cancel: {
                    composer.popover = nil
                }
            }
        }
    }
}

/// @-mention suggestions: people in this conversation, filtered by the
/// text after `@`. Arrows/Return/Esc arrive from the composer's field.
struct MentionPicker: View {
    let names: [String]
    /// Tag rows render a tag glyph (TAGS lane).
    let tags: Set<String>
    let selected: Int
    let pick: (String) -> Void

    var body: some View {
        Group {
            if names.isEmpty {
                Text("No Matches")
                    .foregroundStyle(.secondary)
                    .frame(width: 240, height: 60)
            } else {
                // System selection (no custom row background, §6): the
                // composer's arrows move it; a click or Return picks.
                // Plain list, no separators: rows sit evenly, edge to edge.
                List(selection: Binding<String?>(
                    get: { names.indices.contains(selected) ? names[selected] : nil },
                    set: { if let n = $0 { pick(n) } })) {
                    ForEach(Indexed.wrap(names)) { n in
                        let on = names.indices.contains(selected) && names[selected] == n.value
                        HStack(spacing: 8) {
                            // COMPOSER-B: broadcast specials get a
                            // megaphone, people keep their avatar.
                            if MentionWire.isSpecialDisplay(n.value) {
                                Image(systemName: "megaphone")
                                    .frame(width: 22, height: 22)
                                    .foregroundStyle(.secondary)
                            } else if tags.contains(n.value) {
                                Image(systemName: "tag")
                                    .frame(width: 22, height: 22)
                                    .foregroundStyle(.secondary)
                            } else {
                                Avatar(name: n.value, diameter: 22)
                            }
                            Text(n.value).lineLimit(1)
                                .foregroundStyle(on ? Color(nsColor: .alternateSelectedControlTextColor) : .primary)
                        }
                        .frame(height: Self.rowHeight - 4)
                        .listRowSeparator(.hidden)
                        // Focus stays in the composer, so the list draws its
                        // unemphasized (gray) selection, lost on the dark
                        // popover: the arrow-key row gets the emphasized
                        // system selection color instead.
                        .listRowBackground(on ? RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color(nsColor: .selectedContentBackgroundColor))
                            .padding(.horizontal, 4) : nil)
                        .tag(n.value)
                    }
                }
                .listStyle(.plain)
                .environment(\.defaultMinListRowHeight, Self.rowHeight)
                .scrollContentBackground(.hidden)
                .scrollIndicators(names.count > 6 ? .automatic : .never)
                .frame(width: 240, height: CGFloat(min(names.count, 6)) * Self.rowHeight + 8)
            }
        }
        .accessibilityLabel("Mention Suggestions")
    }

    static let rowHeight: CGFloat = 30
}

/// What the emoji picker shows for a search + tab: pure, so the guard
/// tests can drive it (REGFIX-B R5).
enum EmojiPage {
    static let recentsID = "recents"

    /// Search hits while a query is typed, else the tab: Recent (the
    /// per-account ring, seeded) or one category.
    static func entries(query: String, tab: String, recents: [String]) -> [ReactionEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty { return ReactionCatalog.search(q) }
        if tab == recentsID {
            let all = ReactionCatalog.all
            return recents.map { e in all.first { $0.emoji == e } ?? ReactionEntry(e, "") }
        }
        return ReactionCatalog.entries(forCategory: tab) ?? []
    }
}

/// Reaction More… / emoji picker: search field, a segmented Recent +
/// category control, the grid; arrows move a highlight, Return picks it.
struct ReactionPicker: View {
    let pick: (String) -> Void
    @State private var query = ""
    @State private var tab = EmojiPage.recentsID
    @State private var highlight = 0
    private let recents: [String]

    static let columns = 8
    static let cell: CGFloat = 34

    init(recents: [String] = ReactionRecents.load(
        defaults: DemoUIStorage.shared, accountID: DemoUIStorage.reactionsAccountID),
        pick: @escaping (String) -> Void) {
        self.recents = recents
        self.pick = pick
    }

    private var entries: [ReactionEntry] { EmojiPage.entries(query: query, tab: tab, recents: recents) }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 8) {
            SearchField(text: $query, placeholder: "Search Emoji", onSubmit: pickHighlighted, onMove: move,
                        focusOnAppear: true)
                .frame(height: 24)
            if !searching {
                Picker("Category", selection: $tab) {
                    Text("Recent").tag(EmojiPage.recentsID)
                    ForEach(ReactionCatalog.categories, id: \.id) { Text($0.title).tag($0.id) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.cell), spacing: 2), count: Self.columns),
                              spacing: 2) {
                        // R4: index identity from the helper above, so the
                        // ForEach itself carries no banned identity form.
                        ForEach(indexed(entries)) { item in
                            Button { pick(item.entry.emoji) } label: {
                                Text(item.entry.emoji).font(.title2).frame(width: Self.cell, height: Self.cell)
                            }
                            .buttonStyle(.borderless)
                            .background(item.id == highlight
                                ? RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color(nsColor: .selectedContentBackgroundColor).opacity(0.35))
                                : nil)
                            .help(item.entry.keywords)
                            .accessibilityLabel(item.entry.keywords.isEmpty ? item.entry.emoji : item.entry.keywords)
                        }
                    }
                }
                .onChange(of: highlight) { _, i in proxy.scrollTo(i, anchor: .center) }
            }
            .overlay {
                if entries.isEmpty {
                    if searching { ContentUnavailableView.search(text: query) } else {
                        Text("No recent emoji yet.").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 338, height: 330)
        .onChange(of: query) { highlight = 0 }
        .onChange(of: tab) { highlight = 0 }
    }

    private func move(_ dx: Int, _ dy: Int) -> Bool {
        highlight = GridNav.move(current: highlight, dx: dx, dy: dy, columns: Self.columns, count: entries.count)
        return true
    }

    private func pickHighlighted() {
        guard entries.indices.contains(highlight) else { return }
        pick(entries[highlight].emoji)
    }
}

/// One GIF search generation (R12, hardened): only the owning request
/// settles `searching`, so a stale response can neither stick the
/// spinner nor land obsolete results (A→B→A keeps B until the new A
/// arrives). Superseded requests cancel. Network failures surface as
/// an error, distinct from genuine no-hits.
@MainActor
final class GifSearchSession: ObservableObject {
    @Published private(set) var results: [KlipyGIF] = []
    @Published private(set) var searching = false
    @Published private(set) var error: String?
    /// The query whose results are showing (submit picks when it
    /// matches the field).
    @Published private(set) var landedQuery = ""
    private var generation = 0
    private var task: Task<Void, Never>?

    /// The fetch (`run`) is injected so tests drive generations
    /// deterministically; production passes the services search.
    func search(query: String, run: @escaping @MainActor (String) async -> Result<[KlipyGIF], Error>) {
        generation += 1
        let gen = generation
        task?.cancel()
        task = nil
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            results = []
            landedQuery = ""
            error = nil
            searching = false
            return
        }
        searching = true
        error = nil
        task = Task { @MainActor [weak self] in
            let outcome = await run(q)
            guard let self, self.generation == gen, !Task.isCancelled else { return }
            switch outcome {
            case .success(let found):
                self.results = found
                self.landedQuery = q
                self.error = nil
            case .failure(let e):
                self.results = []
                self.error = Self.message(for: e)
            }
            self.searching = false
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if searching { searching = false }
    }

    /// User-facing search failure (network vs no-hits split: no-hits is
    /// an empty success, never this).
    static func message(for error: Error) -> String {
        if let k = error as? KlipyError {
            switch k {
            case .missingKey: return "Add a Klipy API key in Settings → GIFs to search."
            case .network(let s): return "Couldn't reach Klipy (\(s))."
            case .badResponse(let s): return "GIF search failed (\(s))."
            }
        }
        return "GIF search failed."
    }
}

/// GIF search (Klipy). Results load when the person searches, never
/// on appear (R24). Arrows move a highlight over the results; Return
/// searches, or picks the highlighted GIF once its results are showing.
struct GIFPicker: View {
    let services: ConversationServices
    let pick: (KlipyGIF) -> Void
    @State private var query = ""
    @StateObject private var session = GifSearchSession()
    @State private var highlight = 0

    static let columns = 3

    var body: some View {
        VStack(spacing: 8) {
            // Return searches (a network call per query, not per keystroke).
            SearchField(text: $query, placeholder: "Search GIFs", onSubmit: submit, onMove: move, focusOnAppear: true)
                .frame(height: 24)
            Group {
                if session.searching, session.results.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error = session.error {
                    ContentUnavailableView("Couldn't Search GIFs",
                                           systemImage: "photo.on.rectangle.angled",
                                           description: Text(error))
                } else if session.results.isEmpty {
                    ContentUnavailableView(session.landedQuery.isEmpty ? "Search for a GIF" : "No GIFs Found",
                                           systemImage: "photo.on.rectangle.angled",
                                           description: Text(session.landedQuery.isEmpty ? "Results come from Klipy." : ""))
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(columns: Array(repeating: GridItem(.fixed(110), spacing: 6), count: Self.columns),
                                      spacing: 6) {
                                ForEach(indexed(session.results)) { item in
                                    Button { pick(item.entry) } label: {
                                        GIFThumb(model: services.media.image(url: item.entry.previewURL, messageID: "gif-picker"))
                                            .overlay {
                                                if item.id == highlight {
                                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                        .strokeBorder(Color(nsColor: .selectedContentBackgroundColor),
                                                                      lineWidth: 3)
                                                }
                                            }
                                    }
                                    .buttonStyle(.plain)
                                    .help(item.entry.title)
                                    .accessibilityLabel(item.entry.title.isEmpty ? "GIF" : item.entry.title)
                                }
                            }
                        }
                        .onChange(of: highlight) { _, i in proxy.scrollTo(i, anchor: .center) }
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(12)
        .frame(width: 380, height: 320)
        .onChange(of: session.landedQuery) { highlight = 0 }
        .onDisappear { session.cancel() }
    }

    private func move(_ dx: Int, _ dy: Int) -> Bool {
        guard !session.results.isEmpty else { return false }
        highlight = GridNav.move(current: highlight, dx: dx, dy: dy, columns: Self.columns,
                                 count: session.results.count)
        return true
    }

    /// Return: results for THIS query showing -> pick the highlighted one;
    /// otherwise run the search.
    private func submit() {
        if !session.results.isEmpty, session.landedQuery == query,
           session.results.indices.contains(highlight) {
            pick(session.results[highlight])
        } else {
            session.search(query: query) { [services] q in await services.searchGIFsResult(q) }
        }
    }
}

/// Pure sticker-pick state (lane stickers): the PNG-only gate and the
/// label default live here so guards pin them without opening a panel.
struct StickerPickerModel: Equatable {
    /// The wire takes PNGs (AMS `pish/image`); the panel filters to them.
    static let allowedTypes: [UTType] = [.png]
    /// Wire label: trimmed, blank = "Sticker" (matches the core default).
    static func effectiveLabel(_ label: String) -> String {
        let t = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "Sticker" : t
    }

    var label = ""
    var pngPath: String?
    var error: String?
    var canSend: Bool { pngPath != nil && error == nil }

    mutating func noteSelection(path: String, displayName: String, loads: Bool) {
        if loads {
            pngPath = path
            error = nil
        } else {
            pngPath = nil
            error = "\"\(displayName)\" isn't a readable image."
        }
    }
}

@MainActor
private final class StickerPickerState: ObservableObject {
    @Published var model = StickerPickerModel()
    @Published var preview: NSImage?

    func choose() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = StickerPickerModel.allowedTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.urls.first else { return }
            let img = NSImage(contentsOf: url)
            self?.model.noteSelection(path: url.path, displayName: url.lastPathComponent, loads: img != nil)
            self?.preview = img
        }
    }
}

/// Sticker picker (lane stickers): a label field, a PNG file pick
/// (native NSOpenPanel, PNG-only — the wire takes nothing else), a
/// preview, and Send. Native TextField + Buttons, no custom chrome.
struct StickerPicker: View {
    let pick: (String, String) -> Void
    let cancel: () -> Void
    @StateObject private var state = StickerPickerState()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Label (optional)", text: $state.model.label)
                .textFieldStyle(.roundedBorder)
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.fill.quaternary)
                if let img = state.preview {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    Label("No Image Chosen", systemImage: "photo")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 296, height: 160)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            if let error = state.model.error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            HStack {
                Button("Choose Image…") { state.choose() }
                Spacer()
                Button("Cancel", role: .cancel) { cancel() }
                Button("Send Sticker") {
                    if let path = state.model.pngPath {
                        pick(path, StickerPickerModel.effectiveLabel(state.model.label))
                    }
                }
                .disabled(!state.model.canSend)
                .keyboardShortcut(.defaultAction)
            }
            .buttonStyle(.automatic)
        }
        .padding(12)
        .frame(width: 320)
    }
}

private struct GIFThumb: View {
    @ObservedObject var model: RemoteImageModel

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.fill.quaternary)
            if let img = model.image {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
            } else if case .failed = model.phase {
                Image(systemName: "photo").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 110, height: 82)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        // Visible-only loads: the grid materializes rows lazily, and
        // `load()` coalesces, so only thumbs that scroll into view fetch.
        .onAppear { model.load() }
    }
}

/// Send Later: preset choice (the chosen one shown selected) plus a
/// graphical date and a time; Cancel + Schedule (default button).
/// Fixed width so the composer can keep it inside the window.
struct SendLaterPicker: View {
    let text: String
    let schedule: (Date) -> Void
    let cancel: () -> Void
    @State private var preset: Preset = .tomorrow
    @State private var date = ScheduledPresets.tomorrow9AM()

    static let width: CGFloat = 250

    enum Preset: Hashable, CaseIterable {
        case oneHour, tonight, tomorrow, custom

        var title: String {
            switch self {
            case .oneHour: "In 1 Hour"
            case .tonight: "Tonight at 8 PM"
            case .tomorrow: "Tomorrow at 9 AM"
            case .custom: "Custom"
            }
        }

        var date: Date? {
            switch self {
            case .oneHour: ScheduledPresets.inOneHour()
            case .tonight: ScheduledPresets.tonight8PM()
            case .tomorrow: ScheduledPresets.tomorrow9AM()
            case .custom: nil
            }
        }
    }

    private var canSchedule: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && date > Date()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Send Later").font(.headline)
            Picker("Send", selection: Binding(get: { preset }, set: { p in
                preset = p
                if let d = p.date { date = d }
            })) {
                ForEach(Preset.allCases, id: \.title) { p in Text(p.title).tag(p) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            // Date and time are the Custom choice's fields: live only
            // while Custom is picked; aligned with the radio column.
            Group {
                DatePicker("Date", selection: customDate, in: Date()..., displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                DatePicker("Time", selection: customDate, displayedComponents: .hourAndMinute)
                    .fixedSize()
            }
            .disabled(preset != .custom)
            Text("Sends \(ScheduledPresets.fireLabel(for: date))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Schedule") { schedule(date) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSchedule)
            }
        }
        .padding(16)
        .frame(width: Self.width)
    }

    /// Editing the date or time makes the choice Custom.
    private var customDate: Binding<Date> {
        Binding(get: { date }, set: { d in
            date = d
            preset = .custom
        })
    }
}
