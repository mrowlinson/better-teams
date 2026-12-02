// NotesStore.swift — om-notes lane: OneNote state for the Notes tab.
//
// INPUT API (what the conversation detail drives):
//   store.open(groupID:)  — set scope (team id for channels, nil for
//                          chats = the user's own OneNote) + load notebooks
//   store.selectNotebook(_:) — load sections+pages, auto-open first page
//   store.selectSection(_:)   — auto-open the section's first page
//   store.selectPage(_:)      — load page HTML via core
//   store.append(text:)        — append a paragraph, then reload the page
// Shared models: NotebookItem/NoteSectionItem/NotePageItem (Models.swift).
import AppKit
import Foundation

/// Notes content state (a failed load carries its message).
public enum NotesState: Equatable, Sendable {
    /// Nothing loaded yet (or context just reset).
    case idle
    /// A fetch is in flight.
    case loading
    /// Notebooks (maybe zero) are in `notebooks`.
    case loaded
    /// Last fetch failed; associated user-facing message.
    case error(String)
}

@MainActor
public final class NotesStore: ObservableObject {
    /// Sync fetches (run off-main). Throw `CoreCallError` on core failure.
    public struct Fetchers: Sendable {
        public var notebooks: @Sendable (String?) throws -> NotebooksResponse
        public var sections: @Sendable (String, String?) throws -> NoteSectionsResponse
        public var page: @Sendable (String, String?) throws -> NotePageResponse
        public var append: @Sendable (String, String, String?) throws -> NoteAppendResponse

        public init(
            notebooks: @escaping @Sendable (String?) throws -> NotebooksResponse,
            sections: @escaping @Sendable (String, String?) throws -> NoteSectionsResponse,
            page: @escaping @Sendable (String, String?) throws -> NotePageResponse,
            append: @escaping @Sendable (String, String, String?) throws -> NoteAppendResponse
        ) {
            self.notebooks = notebooks
            self.sections = sections
            self.page = page
            self.append = append
        }

        /// Live fetchers: blocking FFI + network on a detached task.
        public static func live() -> Fetchers {
            Fetchers(
                notebooks: { try RustCore.notebooks(groupID: $0) },
                sections: { try RustCore.noteSections(notebookID: $0, groupID: $1) },
                page: { try RustCore.notePage(pageID: $0, groupID: $1) },
                append: { try RustCore.noteAppend(pageID: $0, text: $1, groupID: $2) }
            )
        }
    }

    /// Current scope: team (M365 group) id for channels, nil for chats
    /// (the user's own OneNote — chats have no shared notebook).
    @Published public private(set) var groupID: String?
    @Published public private(set) var state: NotesState = .idle
    @Published public private(set) var notebooks: [NotebookItem] = []
    @Published public private(set) var sections: [NoteSectionItem] = []
    @Published public private(set) var page: NotePageResponse?
    @Published public private(set) var appending = false
    @Published public private(set) var appendError: String?
    public private(set) var selectedNotebookID: String?
    public private(set) var selectedSectionID: String?
    public private(set) var selectedPageID: String?
    public private(set) var isDemo = false
    private var fetchers: Fetchers
    /// Selection/load generation: every scope or selection change
    /// bumps it, so a load that started under the old scope never
    /// publishes (C16). The append write owns a separate token below —
    /// a later page load must not cancel an in-flight append's flag.
    private var generation = 0
    /// Append write ownership (C16): bumped by every scope/selection
    /// change and by each append. An append completion whose token no
    /// longer matches drops silently; scope changes also clear the
    /// `appending` claim at once.
    private var appendGen = 0
    /// Owning account (d1-accounts, A4): personal notebooks (groupID nil)
    /// belong to one account. Set by the host on switch/launch; the
    /// early-return in `open` must never serve another account's rows.
    public private(set) var owningAccountID: String?

    public nonisolated init(fetchers: Fetchers = Fetchers.live()) {
        self.fetchers = fetchers
    }

    /// Pages of the selected section (empty until a section is selected).
    public var pages: [NotePageItem] {
        sections.first(where: { $0.id == selectedSectionID })?.pages ?? []
    }

    /// Invalidate any in-flight append: the scope moved, so its
    /// completion must not touch the new scope's state (C16).
    private func invalidateAppend() {
        appendGen += 1
        appending = false
    }

    /// d1-accounts (A4): drop every row and invalidate in-flight loads
    /// when the account changes. Without this, `open(groupID: nil)`
    /// early-returns the previous account's personal notebooks.
    public func resetForAccount(accountID: String) {
        owningAccountID = accountID
        groupID = nil
        notebooks = []
        sections = []
        page = nil
        appendError = nil
        selectedNotebookID = nil
        selectedSectionID = nil
        selectedPageID = nil
        invalidateAppend()
        generation += 1
        state = .idle
    }

    /// Open the Notes scope for a conversation: reset everything, then
    /// load notebooks. Demo stores adopt canned data instead (no core).
    public func open(groupID: String?) {
        // Another conversation of the same scope (every plain chat reads
        // the user's own OneNote): the notebooks on screen stay — no
        // blank, no refetch. A failed load still reopens (Try Again).
        let failed: Bool = { if case .error = state { return true } else { return false } }()
        // A4: the early return is only valid for current-account rows.
        // `resetForAccount` clears rows on every switch/launch scoping,
        // so non-empty rows here always belong to the current account.
        // Without the reset, the previous account's personal notebooks
        // (groupID nil for both) would be served to the new account.
        if !isDemo, !failed, groupID == self.groupID, !notebooks.isEmpty { return }
        self.groupID = groupID
        notebooks = []
        sections = []
        page = nil
        appendError = nil
        selectedNotebookID = nil
        selectedSectionID = nil
        selectedPageID = nil
        invalidateAppend()
        generation += 1
        if isDemo {
            notebooks = DemoData.notebooks
            state = .loaded
            if let first = notebooks.first {
                selectNotebook(first.id) // offline drill to first page
            }
            return
        }
        loadNotebooks()
    }

    /// Demo mode: canned notebooks; selection drills offline.
    public func showDemo() {
        isDemo = true
        open(groupID: nil)
    }

    public func selectNotebook(_ id: String) {
        guard id != selectedNotebookID else { return }
        selectedNotebookID = id
        selectedSectionID = nil
        selectedPageID = nil
        sections = []
        page = nil
        appendError = nil
        invalidateAppend()
        generation += 1
        if isDemo {
            sections = DemoData.noteSections(for: id)
            state = .loaded
            autoOpenFirst()
            return
        }
        loadSections(notebookID: id)
    }

    public func selectSection(_ id: String) {
        guard id != selectedSectionID else { return }
        selectedSectionID = id
        selectedPageID = nil
        page = nil
        appendError = nil
        // Bumps even for an empty section: the previous section's
        // in-flight page load must not publish over it (C16).
        invalidateAppend()
        generation += 1
        if isDemo {
            autoOpenFirst()
            return
        }
        autoOpenFirst()
    }

    public func selectPage(_ id: String) {
        guard id != selectedPageID else { return }
        selectedPageID = id
        page = nil
        appendError = nil
        invalidateAppend()
        generation += 1
        if isDemo {
            page = DemoData.notePage(for: id)
            return
        }
        loadPage(pageID: id)
    }

    /// Append a paragraph, then reload the page so the new text shows.
    /// No-op for blank text or without a selected page. The write owns
    /// `appendGen`, not the selection `generation`: a later page load
    /// never clears the `appending` claim, and a scope change drops the
    /// stale completion instead (C16). (Draft clearing rides the
    /// view-side NotesDraftTracker, which keys drafts by page and clears
    /// only on its own write's success.)
    public func append(text: String) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let id = selectedPageID, !appending else { return }
        if isDemo {
            DemoData.appendDemo(pageID: id, text: body)
            page = DemoData.notePage(for: id)
            return
        }
        appending = true
        appendError = nil
        appendGen += 1
        let gen = appendGen
        let fetchers = fetchers
        let group = groupID
        Task {
            // The scope moved before this write started: never issue a
            // network write for the dead scope (C16).
            guard gen == appendGen else { return }
            do {
                _ = try await Task.blocking {
                    try fetchers.append(id, body, group)
                }.value
            } catch {
                guard gen == appendGen else { return }
                appending = false
                appendError = Self.message(for: error)
                return
            }
            // The write landed; the readback is a pure read. A failed
            // read retries the read once — never the write, which would
            // append the paragraph twice (C16).
            do {
                let resp: NotePageResponse
                do {
                    resp = try await Task.blocking {
                        try fetchers.page(id, group)
                    }.value
                } catch {
                    resp = try await Task.blocking {
                        try fetchers.page(id, group)
                    }.value
                }
                guard gen == appendGen else { return }
                appending = false
                page = resp
            } catch {
                guard gen == appendGen else { return }
                appending = false
                appendError = Self.message(for: error)
            }
        }
    }

    // MARK: - Loads

    private func loadNotebooks() {
        state = .loading
        generation += 1
        let gen = generation
        let fetchers = fetchers
        let group = groupID
        Task {
            do {
                let resp = try await Task.blocking {
                    try fetchers.notebooks(group)
                }.value
                guard gen == generation else { return }
                notebooks = resp.notebooks
                state = .loaded
            } catch {
                guard gen == generation else { return }
                state = .error(Self.message(for: error))
            }
        }
    }

    private func loadSections(notebookID: String) {
        state = .loading
        generation += 1
        let gen = generation
        let fetchers = fetchers
        let group = groupID
        Task {
            do {
                let resp = try await Task.blocking {
                    try fetchers.sections(notebookID, group)
                }.value
                guard gen == generation else { return }
                sections = resp.sections
                state = .loaded
                autoOpenFirst()
            } catch {
                guard gen == generation else { return }
                state = .error(Self.message(for: error))
            }
        }
    }

    private func loadPage(pageID: String) {
        state = .loading
        generation += 1
        let gen = generation
        let fetchers = fetchers
        let group = groupID
        Task {
            do {
                let resp = try await Task.blocking {
                    try fetchers.page(pageID, group)
                }.value
                guard gen == generation else { return }
                page = resp
                state = .loaded
            } catch {
                guard gen == generation else { return }
                state = .error(Self.message(for: error))
            }
        }
    }

    /// Drill one level: first section with pages, then its first page.
    /// Pure selection walk — the page load (or demo adopt) follows.
    private func autoOpenFirst() {
        guard selectedSectionID == nil else {
            // Section known: open its first page when none is selected.
            if selectedPageID == nil, let first = pages.first {
                selectPage(first.id)
            }
            return
        }
        guard let section = sections.first(where: { !$0.pages.isEmpty })
            ?? sections.first
        else { return }
        selectSection(section.id)
    }

    static func message(for error: Error) -> String {
        if case CoreCallError.failed(let m) = error { return m }
        return String(describing: error)
    }

    // MARK: - Content state (pure, testable; moved verbatim from
    // NotesView.swift in the scratch-ui rebuild).

    /// Loaded-view bucket: empty levels get their own honest state instead
    /// of the browse prompts ("Select a notebook…" with zero notebooks).
    public enum NotesContent: Equatable, Sendable {
        case noNotebooks
        case loadingSections
        case noSections
        case browse
    }

    public nonisolated static func contentState(
        notebooksEmpty: Bool, sectionsEmpty: Bool, loading: Bool
    ) -> NotesContent {
        if notebooksEmpty { return .noNotebooks }
        if sectionsEmpty { return loading ? .loadingSections : .noSections }
        return .browse
    }

    /// Scope-aware empty body: team channels read the team notebook, plain
    /// chats read the user's own OneNote.
    public nonisolated static func noNotebooksBody(groupID: String?) -> String {
        groupID == nil
            ? "You have no OneNote notebooks yet."
            : "This team has no OneNote notebooks yet."
    }

    /// Detail prompt when no page is loaded: only "Select a page." when
    /// pages exist to select.
    public nonisolated static func detailHint(sectionSelected: Bool, pagesEmpty: Bool) -> String {
        if !sectionSelected { return "Select a section to browse its pages." }
        if pagesEmpty { return "This section has no pages." }
        return "Select a page."
    }

    /// Page HTML → display text. Prefers the HTML importer (headings, bold,
    /// lists survive); falls back to stripped text when the import fails.
    /// Pure and testable; never returns raw tags.
    public nonisolated static func rendered(html: String) -> AttributedString {
        if let data = html.data(using: .utf8),
           let imported = try? NSAttributedString(
               data: data,
               options: [
                   .documentType: NSAttributedString.DocumentType.html,
                   .characterEncoding: String.Encoding.utf8.rawValue,
               ],
               documentAttributes: nil
           ),
           let attr = try? AttributedString(imported, including: \.foundation)
        {
            return attr
        }
        return AttributedString(MessageRender.stripTags(html))
    }
}
