// AppsLibrary.swift — the app library for one account window (UI-SPEC
// §7.2): Built-in (native apps, always present), Personal Apps (gap
// G2), Web Links (user-added, per account). Apps only: a channel's tabs
// live in that channel's tab bar, never here. Demo: deterministic
// fixtures, no user defaults.
import CryptoKit
import Foundation
import Observation
import OstMacCore

/// One library row: a native app or a web app.
struct LibraryItem: Identifiable, Equatable {
    let entry: RailEntry
    let title: String
    let symbol: String
    let sourceLine: String
    /// Nil for native apps.
    let launch: FrameLaunch?
    let isWebLink: Bool

    /// Selection id: a native app's raw value or the web app id (routes
    /// `apps/<id>`, `app/<id>`).
    var id: String {
        switch entry {
        case .native(let n): n.rawValue
        case .web(let id): id
        }
    }

    var runsInApp: Bool { launch?.runsInApp ?? true }

    /// Session-only entries (in-memory documents) open transiently;
    /// they can't persist as pins (nothing restores them after relaunch).
    var isSessionOnly: Bool {
        if case .web(let id) = entry {
            return FrameAppDirectory.app(id)?.isSessionOnly
                ?? id.hasPrefix(FrameApp.sessionDocumentPrefix)
        }
        return false
    }

    init(native n: NativeAppID) {
        entry = .native(n)
        title = n.title
        symbol = n.symbol
        sourceLine = "Built-in"
        launch = nil
        isWebLink = false
    }

    init(_ app: FrameApp) {
        entry = .web(app.id)
        title = app.label
        symbol = app.symbol
        sourceLine = app.source == .teamsWeb ? "Built-in" : app.sourceLine
        launch = app.launch
        isWebLink = app.source == .webLink
    }

    func matches(_ filter: String) -> Bool {
        filter.isEmpty || title.localizedCaseInsensitiveContains(filter)
            || sourceLine.localizedCaseInsensitiveContains(filter)
    }
}

@Observable
@MainActor
final class AppsLibrary {
    private(set) var webLinks: [FrameApp] = []
    /// Office documents opened from Files this session (R9): each opens
    /// read-only in its own pane, shown as the rail's transient item.
    private(set) var documents: [FrameApp] = []

    static let documentPrefix = FrameApp.sessionDocumentPrefix

    /// The pane app for an Office document's web page (nil: not an
    /// Office document stored in SharePoint or OneDrive).
    func document(name: String, webURL: URL) -> FrameApp? {
        guard OfficeDocumentView.isOfficeDocument(name: name),
              let view = OfficeDocumentView.viewURL(webURL) else { return nil }
        // Full content hash (not a truncated prefix): distinct documents
        // never alias one id.
        let digest = SHA256.hash(data: Data(webURL.absoluteString.utf8))
        let id = Self.documentPrefix + digest.map { String(format: "%02x", $0) }.joined()
        if let open = documents.first(where: { $0.id == id }) { return open }
        let app = FrameApp(id: id, label: name, symbol: OfficeDocumentView.symbol(name: name),
                           source: .webLink, launch: .direct(view))
        documents.append(app)
        trackDirectory([app])
        return app
    }

    /// RECAP2: a page opened from a native pane (meeting notes: a Loop
    /// page) in this window, like an Office document: an Office file
    /// opens read-only, a stored Loop file on its web page (`web=1`),
    /// a Loop address as is. Nil: not an https address.
    func page(name: String, webURL: URL) -> FrameApp? {
        guard webURL.scheme?.lowercased() == "https" else { return nil }
        if let doc = document(name: name, webURL: webURL) { return doc }
        let url = OfficeDocumentView.loopViewURL(webURL) ?? webURL
        let digest = SHA256.hash(data: Data(webURL.absoluteString.utf8))
        let id = Self.documentPrefix + digest.map { String(format: "%02x", $0) }.joined()
        if let open = documents.first(where: { $0.id == id }) { return open }
        let app = FrameApp(id: id, label: name, symbol: "note.text", source: .webLink, launch: .direct(url))
        documents.append(app)
        trackDirectory([app])
        return app
    }
    /// Personal apps from the Teams app catalog (APPHOST): hosted
    /// natively over TeamsJS. App bar (userpinned) order first.
    private(set) var personalApps: [FrameApp] = []
    /// A catalog fetch is running (Personal Apps shows a quiet spinner
    /// over its cached rows, never a blank list).
    private(set) var catalogLoading = false
    private(set) var catalogError: String?
    /// Teams app bar order, catalog app ids mapped to library ids.
    private(set) var catalogPinned: [FrameAppID] = []
    /// Called once per successful catalog fetch with `catalogPinned`.
    @ObservationIgnored var onCatalogPinned: (([FrameAppID]) -> Void)?
    @ObservationIgnored let demo: Bool
    @ObservationIgnored private let accountKey: String
    /// The Apps store (APPHOST-B2): browse, search, detail, install.
    @ObservationIgnored let store: AppStoreModel
    /// Installed catalog manifests (store "Installed", tab matching).
    @ObservationIgnored private var catalogManifests: [TeamsAppManifest] = []
    /// Process-wide directory ids this library owns: refresh prunes ids
    /// that vanished, so a removed app never keeps resolving.
    @ObservationIgnored private var ownedDirectoryIDs = Set<FrameAppID>()

    /// Register + own directory entries.
    private func trackDirectory(_ apps: [FrameApp]) {
        FrameAppDirectory.register(apps)
        ownedDirectoryIDs.formUnion(apps.map(\.id))
    }

    /// Drop owned directory entries no longer listed (refresh/removal
    /// cleanup). Foreign ids (other accounts, demo fixtures) are never
    /// touched.
    private func pruneDirectory() {
        let live = Set((webLinks + personalApps + documents).map(\.id))
        for id in ownedDirectoryIDs.subtracting(live) { FrameAppDirectory.remove(id) }
        ownedDirectoryIDs = ownedDirectoryIDs.intersection(live)
    }

    init(accountKey: String) {
        self.accountKey = accountKey
        demo = accountKey == "demo"
        store = AppStoreModel(accountKey: accountKey)
        if demo {
            webLinks = DemoFrameApps.webLinks
            let installed = DemoAppStore.apps.filter { DemoAppStore.installedIDs.contains($0.id) }
            personalApps = DemoTeamsJSApp.apps + installed.compactMap(DemoAppStore.hosted)
            catalogManifests = installed + DemoAppStore.apps.filter { $0.id == DemoTeamsJSApp.appID }
            FrameAppDirectory.register(DemoFrameApps.seeded)
        } else {
            webLinks = Self.loadLinks(accountKey).compactMap(Self.app(from:))
            if let cached = TeamsAppCatalogCache.load(account: accountKey) {
                personalApps = Self.apps(from: cached)
                catalogPinned = Self.pinnedIDs(apps: personalApps, pinned: cached.pinned)
                catalogManifests = cached.apps
                AppIconCache.shared.register(cached.apps, appID: Self.appID(forCatalogApp:))
            }
        }
        store.setInstalled(catalogManifests)
        trackDirectory(webLinks + personalApps)
        store.onDemoInstall = { [weak self] m in self?.demoInstall(m) }
        store.onInstalled = { [weak self] in self?.refreshCatalog() }
        store.onRefreshCatalog = { [weak self] in self?.refreshCatalog() }
        if !demo {
            refreshCatalog()
            store.refresh()
        }
    }

    /// The hosted library app for a catalog app id (`ta.<id>`, or a demo
    /// app registered under its own id).
    func hostedApp(forCatalogApp id: String) -> FrameApp? {
        app(Self.appID(forCatalogApp: id)) ?? personalApps.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }

    /// Demo "Add to Teams": in memory only, never the network.
    private func demoInstall(_ m: TeamsAppManifest) {
        guard demo, !catalogManifests.contains(where: { $0.id == m.id }) else { return }
        catalogManifests.append(m)
        store.setInstalled(catalogManifests)
        if let a = DemoAppStore.hosted(m) {
            personalApps.append(a)
            trackDirectory([a])
        }
    }

    var builtIns: [LibraryItem] {
        NativeAppID.allCases.map(LibraryItem.init(native:))
    }

    func app(_ id: FrameAppID) -> FrameApp? {
        if let a = webLinks.first(where: { $0.id == id })
            ?? personalApps.first(where: { $0.id == id }) ?? documents.first(where: { $0.id == id }) {
            return a
        }
        return demo ? DemoFrameApps.seeded.first { $0.id == id } : nil
    }

    func item(_ id: String) -> LibraryItem? {
        if let n = NativeAppID(rawValue: id) { return LibraryItem(native: n) }
        return app(id).map(LibraryItem.init)
    }

    func item(for e: RailEntry) -> LibraryItem? {
        switch e {
        case .native(let n): LibraryItem(native: n)
        case .web(let id): app(id).map(LibraryItem.init)
        }
    }

    // MARK: refresh (toolbar Refresh Library)

    /// Refresh Library (toolbar, Settings ▸ Apps) re-fetches the catalog
    /// and the store.
    func canRefresh(offline: Bool) -> Bool { !demo && !catalogLoading && !offline }

    func refresh() {
        guard !demo else { return }
        refreshCatalog()
        store.refresh()
    }

    // MARK: Teams app catalog (APPHOST; read-only)

    /// Background fetch of installed/pinned apps + manifests. A failure
    /// keeps the cached rows (stable UI) and records a quiet error.
    func refreshCatalog() {
        guard !demo, !catalogLoading else { return }
        catalogLoading = true
        let profile = accountKey
        Task { @MainActor [weak self] in
            let result = await TeamsAppService.catalog(profile: profile)
            guard let self else { return }
            self.catalogLoading = false
            switch result {
            case .success(let r):
                let entry = TeamsAppCatalogCache.Entry(pinned: r.pinned, apps: r.apps)
                TeamsAppCatalogCache.save(entry, account: self.accountKey)
                let oldURLs = Set(self.catalogManifests.compactMap(AppIconCache.iconURL))
                let apps = Self.apps(from: entry)
                if apps != self.personalApps { self.personalApps = apps }
                self.catalogPinned = Self.pinnedIDs(apps: apps, pinned: entry.pinned)
                self.catalogError = nil
                AppIconCache.shared.invalidate(oldURLs.subtracting(r.apps.compactMap(AppIconCache.iconURL)))
                self.catalogManifests = r.apps
                AppIconCache.shared.register(r.apps, appID: Self.appID(forCatalogApp:))
                self.store.setInstalled(r.apps)
                self.trackDirectory(apps)
                self.pruneDirectory()
                self.onCatalogPinned?(self.catalogPinned)
            case .failure(let e):
                if case CoreCallError.failed(let m) = e {
                    self.catalogError = String(m.split(separator: "\n").first ?? "")
                } else {
                    self.catalogError = e.localizedDescription
                }
            }
        }
    }

    static func appID(forCatalogApp id: String) -> FrameAppID { "ta." + id.lowercased() }

    /// Hostable catalog apps (a personal static tab with a content page),
    /// app bar order first, then by name. Pin order pre-indexed once
    /// (never scanned from the comparator).
    static func apps(from entry: TeamsAppCatalogCache.Entry) -> [FrameApp] {
        var rank: [String: Int] = [:]
        for (i, id) in entry.pinned.enumerated() {
            let key = id.lowercased()
            if rank[key] == nil { rank[key] = i }
        }
        func rankOf(_ id: FrameAppID) -> Int {
            rank[String(id.dropFirst(3)).lowercased()] ?? Int.max
        }
        return entry.apps.compactMap { m -> FrameApp? in
            guard let l = TeamsAppLaunch(manifest: m) else { return nil }
            return FrameApp(id: appID(forCatalogApp: m.id), label: m.name, symbol: "square.grid.2x2",
                            source: .personal, launch: .teamsApp(l))
        }
        .sorted { a, b in
            let ia = rankOf(a.id), ib = rankOf(b.id)
            return ia != ib ? ia < ib : a.label.localizedStandardCompare(b.label) == .orderedAscending
        }
    }

    /// Pinned catalog apps that are hostable, as library ids.
    static func pinnedIDs(_ entry: TeamsAppCatalogCache.Entry) -> [FrameAppID] {
        pinnedIDs(apps: apps(from: entry), pinned: entry.pinned)
    }

    /// Pinned catalog apps that are hostable, from an already built list
    /// (never rebuilds `apps(from:)` to derive the pins).
    static func pinnedIDs(apps: [FrameApp], pinned: [String]) -> [FrameAppID] {
        let hostable = Set(apps.map(\.id))
        return pinned.map { appID(forCatalogApp: $0) }.filter(hostable.contains)
    }

    // MARK: web links (per account; demo in memory)

    private static func linksKey(_ account: String) -> String { AccountProfile.webLinksKey(for: account) }

    private static func loadLinks(_ account: String) -> [WebLink] {
        guard let data = UserDefaults.standard.data(forKey: linksKey(account)),
              let list = try? JSONDecoder().decode([WebLink].self, from: data) else { return [] }
        return list
    }

    private static func app(from l: WebLink) -> FrameApp? {
        guard let launch = FramePolicy.launch(url: l.url) else { return nil }
        return FrameApp(id: l.id, label: l.name, symbol: l.symbol ?? "link", source: .webLink, launch: launch)
    }

    /// Returns the new app, nil for an unusable URL.
    @discardableResult
    func addWebLink(name: String, url: String, symbol: String = "link") -> FrameApp? {
        var raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.contains("://") { raw = "https://" + raw }
        guard let u = URL(string: raw), u.host != nil else { return nil }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Full UUID (not an 8-hex prefix): web link ids are unique.
        let link = WebLink(id: "wl." + UUID().uuidString.lowercased(),
                           name: title.isEmpty ? (u.host ?? raw) : title, url: raw, symbol: symbol)
        guard let app = Self.app(from: link) else { return nil }
        webLinks.append(app)
        trackDirectory([app])
        saveLinks()
        return app
    }

    func removeWebLink(_ id: FrameAppID) {
        webLinks.removeAll { $0.id == id }
        FrameAppDirectory.remove(id)
        ownedDirectoryIDs.remove(id)
        saveLinks()
    }

    private func saveLinks() {
        guard !demo else { return }
        let list = webLinks.map {
            WebLink(id: $0.id, name: $0.label, url: $0.launch.url.absoluteString, symbol: $0.symbol)
        }
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: Self.linksKey(accountKey))
        }
    }
}
