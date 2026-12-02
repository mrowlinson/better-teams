// ChatTabsStore.swift — CHATTABS: the tabs at the top of a chat.
//
// Built-in tabs follow the chat kind the way Teams shows them (Chat,
// Shared, Notes on every chat; Recap on meeting chats). Pinned tabs
// (Whiteboard, Q&A, file, website and app tabs) come from Graph
// `GET /chats/{id}/tabs?$expand=teamsApp` (read-only); `ChatTabCatalog`
// classifies each for its icon and how the host shows it.
import Combine
import Foundation

/// Chat kinds whose tab sets differ in Teams.
public enum ChatKind: Equatable, Sendable {
    case oneOnOne, group, meeting, selfChat

    /// `48:` = the self chat; meeting prefixes (all clouds, same list
    /// the mute rule uses) = a meeting's chat; 1:1 chat ids end
    /// `@unq.gbl.spaces`; other `19:` threads are groups.
    public static func of(chatID: String, isGroup: Bool) -> ChatKind {
        let id = chatID.trimmingCharacters(in: .whitespaces)
        if id.hasPrefix("48:") { return .selfChat }
        if ChatMuteRule.isMeetingChat(id) || DemoChatTabs.meetingChats.contains(id) { return .meeting }
        if id.hasSuffix("@unq.gbl.spaces") { return .oneOnOne }
        return isGroup ? .group : .oneOnOne
    }
}

/// What a pinned chat tab is (icon + host route).
public enum ChatTabKind: Equatable, Sendable {
    case whiteboard, questions, file, website, wiki, app
}

/// How the conversation view shows one pinned tab.
public enum ChatTabRoute: Equatable, Sendable {
    /// The app host's launch entry (catalog manifest match): the host
    /// decides native vs its Teams web page.
    case hosted
    /// An in-app web page: a website tab, or the tab's Teams web page.
    case web(URL)
    /// A native placeholder with "Open in Teams on the web".
    case placeholder
}

public enum ChatTabCatalog {
    static let whiteboardAppID = "95de633a-083e-42f5-b444-a4295d8e9314"
    /// Office/SharePoint document tabs (Word, Excel, PowerPoint, PDF…),
    /// the app id every live chat and channel file tab carries.
    static let officeFileAppID = "1c256a65-83a6-4b5c-9ccf-78f8afb6f1e8"
    static let websiteAppID = "com.microsoft.teamspace.tab.web"
    static let wikiAppID = "com.microsoft.teamspace.tab.wiki"
    static let fileExtensions: Set<String> = [
        "docx", "doc", "xlsx", "xls", "xlsm", "csv", "pptx", "ppt", "pdf", "vsdx", "one", "txt",
    ]

    /// Built-in tabs per chat kind, in Teams order. Notes stays on every
    /// chat (the app's own conversation notes).
    public static func builtins(for kind: ChatKind) -> [String] {
        kind == .meeting ? ["chat", "files", "notes", "recap"] : ["chat", "files", "notes"]
    }

    /// Authoritative app id first: a known app id always decides, so a
    /// website named like a document (or a document-shaped name on any
    /// other app) never overrides what the tab actually is. Name and
    /// extension heuristics apply only when the app id is unknown.
    public static func kind(of t: ChannelTab) -> ChatTabKind {
        let app = t.appID?.lowercased() ?? ""
        if app == whiteboardAppID { return .whiteboard }
        if app == officeFileAppID { return .file }
        if app == websiteAppID { return .website }
        if app == wikiAppID { return .wiki }
        let name = t.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let appName = t.appName?.lowercased() ?? ""
        if appName == "whiteboard" { return .whiteboard }
        if appName == "q&a" || name == "q&a" { return .questions }
        if app.hasPrefix("com.microsoft.teamspace.tab.file.")
            || fileExtensions.contains(fileExtension(t.name)) { return .file }
        return .app
    }

    /// SF Symbol for a pinned tab (menus and placeholders).
    public static func symbol(for t: ChannelTab) -> String {
        switch kind(of: t) {
        case .whiteboard: "scribble.variable"
        case .questions: "questionmark.bubble"
        case .website: "globe"
        case .wiki: "text.book.closed"
        case .app: "square.grid.2x2"
        case .file:
            switch fileExtension(t.name) {
            case "xlsx", "xls", "xlsm", "csv": "tablecells"
            case "pptx", "ppt": "rectangle.on.rectangle.angled"
            case "pdf": "doc.richtext"
            default: "doc.text"
            }
        }
    }

    static func fileExtension(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return name[name.index(after: dot)...].lowercased()
    }

    /// Route for one pinned tab. Retired wiki tabs are placeholders.
    /// Website tabs load their page; a catalog match (Office file tabs
    /// included) goes to the app host; otherwise the tab's own page (its
    /// content or website address) loads directly. Never the tab's Teams
    /// web page (APPNATIVE4): a tab with no page of its own is a
    /// placeholder that says why.
    public static func route(for t: ChannelTab, hasManifest: Bool) -> ChatTabRoute {
        switch kind(of: t) {
        case .wiki: return .placeholder
        case .website:
            if let u = directURL(t.contentURL) ?? directURL(t.websiteURL) { return .web(u) }
            return .placeholder
        case .file, .whiteboard, .questions, .app:
            if hasManifest, let c = t.contentURL, isHostableContent(c) { return .hosted }
            if let u = directURL(t.contentURL) ?? directURL(t.websiteURL) { return .web(u) }
            return .placeholder
        }
    }

    /// Content that may be handed to the app host: an https address with
    /// a host (unexpanded `{placeholder}` hosts allowed — the manifest
    /// resolves them) that is not the Teams web app. Blank, malformed,
    /// non-https or hostless strings never take the credential-capable
    /// hosted path; they fall through to the page/placeholder below.
    public static func isHostableContent(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !isTeamsTemplate(t), let u = URL(string: t),
              u.scheme?.lowercased() == "https",
              let h = u.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !h.isEmpty
        else { return false }
        return true
    }

    /// A tab's own page address: http(s), and not the Teams web app.
    public static func directURL(_ s: String?) -> URL? {
        guard let u = webURL(s), !isTeamsHost(u) else { return nil }
        return u
    }

    public static func webURL(_ s: String?) -> URL? {
        guard let s, let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http", u.host != nil
        else { return nil }
        return u
    }

    /// Hosts the Teams web app runs on.
    public static let teamsHosts = ["teams.microsoft.com", "teams.cloud.microsoft", "teams.live.com",
                                    "teams.microsoft.us"]
    /// First path segments of the Teams web app itself (the client, its
    /// deep links and launchers). Apps Microsoft hosts on the same hosts
    /// (Shifts at /shifts-web-app, …) are app pages, not the web app.
    public static let teamsWebRoutes: Set<String> = [
        "", "_", "l", "dl", "v2", "v1", "modern", "go", "multi-window", "meetup-join", "apps",
        "embed", "calendarv2", "join", "evergreen-assets", "?",
    ]

    /// The Teams web app (APPNATIVE4: never loaded in a pane): a Teams
    /// host's root or one of its web-client routes.
    public static func isTeamsWebApp(host: String, path: String) -> Bool {
        guard isTeamsHostName(host.lowercased()) else { return false }
        let first = path.split(separator: "/").first.map { $0.lowercased() } ?? ""
        return teamsWebRoutes.contains(first) || first.hasPrefix("_") || first.hasPrefix("#")
    }

    public static func isTeamsWebApp(_ u: URL) -> Bool {
        isTeamsWebApp(host: u.host ?? "", path: u.path)
    }

    /// A content template (placeholders allowed) that is the Teams web
    /// app: never hosted or loaded (APPNATIVE4).
    public static func isTeamsTemplate(_ s: String) -> Bool {
        guard let r = s.range(of: "://") else { return false }
        let rest = s[r.upperBound...]
        let end = rest.firstIndex { "/?#:{".contains($0) } ?? rest.endIndex
        var tail = rest[end...]
        if tail.hasPrefix(":") { tail = tail.drop { $0 != "/" && $0 != "?" && $0 != "#" } }
        let path = tail.hasPrefix("/") ? String(tail.prefix { $0 != "?" && $0 != "#" }) : ""
        return isTeamsWebApp(host: String(rest[..<end]), path: path)
    }

    static func isTeamsHost(_ u: URL) -> Bool {
        isTeamsWebApp(u)
    }

    public static func isTeamsHostName(_ h: String) -> Bool {
        // Same canonical host as the router and join parser (case,
        // trailing root dot): the three never disagree about a host.
        let host = TeamsLinkRouter.canonicalHost(h)
        return teamsHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

/// Pinned tabs per chat. Reopening a chat shows its cached tabs at
/// once and refreshes behind (never clears visibly); a failed fetch
/// keeps what was shown (the row just has no pinned tabs).
@MainActor
public final class ChatTabsStore: ObservableObject {
    public typealias ListFetcher = @Sendable (String) throws -> TabsResponse
    public typealias AddFetcher = @Sendable (String, String, String?, String?) throws -> TabManageResponse
    public typealias RenameFetcher = @Sendable (String, String, String) throws -> TabManageResponse
    public typealias RemoveFetcher = @Sendable (String, String) throws -> TabRemoveResponse

    @Published public private(set) var byChat: [String: [ChannelTab]] = [:]
    /// Last add/rename/remove failure per chat (cached tabs untouched).
    @Published public private(set) var manageError: [String: String] = [:]
    private let listFetcher: ListFetcher
    private let addFetcher: AddFetcher
    private let renameFetcher: RenameFetcher
    private let removeFetcher: RemoveFetcher
    private var generation: [String: Int] = [:]

    public nonisolated init(
        list: @escaping ListFetcher = { try RustCore.chatTabs(chatID: $0) },
        add: @escaping AddFetcher = { try RustCore.chatTabAdd(chatID: $0, name: $1, appID: $2, url: $3) },
        rename: @escaping RenameFetcher = { try RustCore.chatTabRename(chatID: $0, tabID: $1, name: $2) },
        remove: @escaping RemoveFetcher = { try RustCore.chatTabRemove(chatID: $0, tabID: $1) }
    ) {
        self.listFetcher = list
        self.addFetcher = add
        self.renameFetcher = rename
        self.removeFetcher = remove
    }

    public func tabs(for chatID: String) -> [ChannelTab] { byChat[chatID] ?? [] }

    /// Clear a surfaced manage failure (after the UI shows it).
    public func clearManageError(chatID: String) { manageError[chatID] = nil }

    static func message(for error: Error) -> String {
        if case CoreCallError.failed(let m) = error { return m }
        return String(describing: error)
    }

    /// Add a website/app tab to a chat. On success the returned tab is
    /// upserted by id (an idempotent retry never duplicates the row);
    /// failure lands in `manageError[chatID]`. A successful mutation
    /// bumps the read generation so a list read begun before it cannot
    /// overwrite the change.
    public func add(chatID: String, name: String, url: String? = nil, appID: String? = nil) async {
        guard Self.hasTabs(chatID) else { return }
        manageError[chatID] = nil
        let add = addFetcher
        do {
            let response = try await Task.blocking {
                try add(chatID, name, appID, url)
            }.value
            upsert(chatID: chatID, tab: response.tab)
            generation[chatID] = (generation[chatID] ?? 0) + 1
        } catch {
            manageError[chatID] = Self.message(for: error)
        }
    }

    /// Rename a chat tab (configure). On success the cached row is
    /// upserted by id (replace, or append when a stale read dropped
    /// it); failure lands in `manageError[chatID]`.
    public func rename(chatID: String, tabID: String, name: String) async {
        guard Self.hasTabs(chatID) else { return }
        manageError[chatID] = nil
        let rename = renameFetcher
        do {
            let response = try await Task.blocking {
                try rename(chatID, tabID, name)
            }.value
            upsert(chatID: chatID, tab: response.tab)
            generation[chatID] = (generation[chatID] ?? 0) + 1
        } catch {
            manageError[chatID] = Self.message(for: error)
        }
    }

    /// Remove a chat tab. On success the cached row is dropped; failure
    /// lands in `manageError[chatID]` and keeps the row.
    public func remove(chatID: String, tabID: String) async {
        guard Self.hasTabs(chatID) else { return }
        manageError[chatID] = nil
        let remove = removeFetcher
        do {
            _ = try await Task.blocking {
                try remove(chatID, tabID)
            }.value
            byChat[chatID]?.removeAll { $0.id == tabID }
            generation[chatID] = (generation[chatID] ?? 0) + 1
        } catch {
            manageError[chatID] = Self.message(for: error)
        }
    }

    /// Insert or replace one tab row by id.
    private func upsert(chatID: String, tab: ChannelTab) {
        if let i = byChat[chatID]?.firstIndex(where: { $0.id == tab.id }) {
            byChat[chatID]?[i] = tab
        } else {
            byChat[chatID, default: []].append(tab)
        }
    }

    /// Only chat threads (`19:` but not channels) carry pinned tabs.
    public nonisolated static func hasTabs(_ chatID: String) -> Bool {
        let id = chatID.trimmingCharacters(in: .whitespaces)
        return id.hasPrefix("19:") && !ChannelTabsStore.isChannelID(id)
    }

    /// The account whose tabs are cached. Adopted on load: a switch
    /// drops the previous account's rows and read generations (same
    /// chat id on two accounts must never share tabs).
    public private(set) var ownerAccountID: String?

    /// Loads one chat's pinned tabs; demo chats get their seeded tabs.
    /// `accountID` binds the cache to the reading account.
    public func load(chatID: String, demo: Bool, accountID: String? = nil) async {
        if ownerAccountID != accountID {
            ownerAccountID = accountID
            byChat = [:]
            generation = [:]
        }
        if demo {
            let seeded = DemoChatTabs.tabs(for: chatID)
            generation[chatID] = (generation[chatID] ?? 0) + 1
            if byChat[chatID] != seeded { byChat[chatID] = seeded }
            return
        }
        guard Self.hasTabs(chatID) else { return }
        let gen = (generation[chatID] ?? 0) + 1
        generation[chatID] = gen
        let fetcher = listFetcher
        guard let resp = try? await Task.blocking(operation: { try fetcher(chatID) }).value,
              ownerAccountID == accountID, generation[chatID] == gen else { return }
        if byChat[chatID] != resp.tabs { byChat[chatID] = resp.tabs }
    }
}

/// Demo pinned tabs (offline).
public enum DemoChatTabs {
    /// Demo chats shown as meeting chats (Recap tab).
    public static let meetingChats: Set<String> = ["demo-3"]

    public static func tabs(for chatID: String) -> [ChannelTab] {
        switch chatID {
        case "demo":
            [
                ChannelTab(id: "demo-tab-wb", name: "Whiteboard", appID: ChatTabCatalog.whiteboardAppID,
                           contentURL: "https://app.whiteboard.microsoft.com/me/whiteboards/demo",
                           appName: "Whiteboard", teamsURL: "https://teams.microsoft.com/l/entity/demo-wb"),
                ChannelTab(id: "demo-tab-board", name: "Sprint Board", appID: ChatTabCatalog.websiteAppID,
                           contentURL: "https://example.com/sprint-board", appName: "Website"),
                ChannelTab(id: "demo-tab-plan", name: "Launch Plan.xlsx", appID: ChatTabCatalog.officeFileAppID,
                           contentURL: "https://www.microsoft365.com/launch-plan",
                           teamsURL: "https://teams.microsoft.com/l/entity/demo-plan"),
                ChannelTab(id: "demo-tab-remind", name: "Reminders", appID: "demo-reminders-app",
                           contentURL: "https://example.com/reminders", appName: "Reminders"),
                ChannelTab(id: "demo-tab-notes", name: "Release Notes.docx", appID: ChatTabCatalog.officeFileAppID,
                           contentURL: "https://www.microsoft365.com/release-notes",
                           teamsURL: "https://teams.microsoft.com/l/entity/demo-notes"),
            ]
        case "demo-3":
            [
                ChannelTab(id: "demo-tab-qa", name: "Q&A", appID: "demo-qa-app",
                           contentURL: "https://example.com/qna", appName: "Q&A",
                           teamsURL: "https://teams.microsoft.com/l/entity/demo-qa"),
                ChannelTab(id: "demo-tab-wb3", name: "Whiteboard", appID: ChatTabCatalog.whiteboardAppID,
                           contentURL: "https://app.whiteboard.microsoft.com/me/whiteboards/demo3",
                           appName: "Whiteboard", teamsURL: "https://teams.microsoft.com/l/entity/demo-wb3"),
            ]
        default: []
        }
    }
}
