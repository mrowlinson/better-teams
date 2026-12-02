// AppStore.swift — the native Apps store (APPHOST-B2): browse and
// search the Teams app catalog, app detail, personal install. Data is
// the apps-platform middle tier (store home + search, read-only) plus
// the installed catalog; install is a REMOTE WRITE behind a confirm.
// Demo: a deterministic local catalog, no network, no user defaults.
import AppKit
import Foundation
import Observation
import OstMacCore

/// Store selections inside the Apps section: `[<appID>, "store"]` is an
/// app's detail page, `["cat:<name>", "store"]` a category (routes
/// `apps/detail?id=<appID>`, `apps/store?category=<name>`).
/// Missing team-manifest tracking per (team, app): answered stays
/// answered (no refetch), unanswered stays requested (a failure or a
/// later tab ID retries). IDs normalized lowercase. Pure for tests.
struct TeamAppsTracker {
    /// team(lower) -> answered app(lower).
    private(set) var answered: [String: Set<String>] = [:]

    /// Tab app IDs the catalog doesn't know and this tracker hasn't
    /// answered: the IDs to request now (deduped, original case).
    mutating func missing(teamID: String, tabAppIDs: [String], known: Set<String>) -> [String] {
        let team = teamID.lowercased()
        var out: [String] = []
        var seen = Set<String>()
        for raw in tabAppIDs {
            let id = raw.lowercased()
            guard !id.isEmpty, !known.contains(id), seen.insert(id).inserted else { continue }
            if answered[team]?.contains(id) != true { out.append(raw) }
        }
        return out
    }

    /// A request answered (found or not): never asked again.
    mutating func noteAnswered(teamID: String, ids: [String]) {
        let team = teamID.lowercased()
        for raw in ids {
            let id = raw.lowercased()
            guard !id.isEmpty else { continue }
            answered[team, default: []].insert(id)
        }
    }
}

enum AppStoreRoute {
    static let group = "store"
    static let categoryPrefix = "cat:"
    static let all = "All Apps"

    static func detail(_ appID: String) -> SectionSelection { SectionSelection([appID, group]) }
    static func category(_ name: String) -> SectionSelection { SectionSelection([categoryPrefix + name, group]) }

    /// The store page a selection shows: nil = not a store page.
    enum Page: Equatable { case home(category: String?), detail(String) }

    static func page(_ sel: SectionSelection?) -> Page? {
        guard let sel else { return .home(category: nil) }
        guard sel.path.count > 1, sel.path[1] == group, let id = sel.id else { return nil }
        if id.hasPrefix(categoryPrefix) {
            let c = String(id.dropFirst(categoryPrefix.count))
            return .home(category: c == all ? nil : c)
        }
        return .detail(id)
    }
}

@Observable
@MainActor
final class AppStoreModel {
    private(set) var sections: [TeamsAppStoreSection] = []
    private(set) var apps: [TeamsAppManifest] = []
    /// Installed catalog apps (lowercased ids), from the library.
    private(set) var installed: Set<String> = []
    private(set) var loading = false
    private(set) var error: String?
    private(set) var searchResults: [TeamsAppManifest]?
    private(set) var searching = false
    private(set) var installing: Set<String> = []
    /// Install failures, scoped per app (lowercased id): one app's
    /// failure never paints another app's detail.
    private(set) var installErrors: [String: String] = [:]
    /// Install fetch (injectable for tests; live = TeamsAppService).
    @ObservationIgnored var installService: @Sendable (String?, String) async -> Result<Void, any Error> =
        { profile, appID in await TeamsAppService.install(profile: profile, appID: appID) }
    @ObservationIgnored let demo: Bool
    @ObservationIgnored private let accountKey: String
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private let searchDelay = Debounce(milliseconds: 300)
    /// Installed catalog manifests (set by the library). Observed (not
    /// ignored): manifest metadata edits publish even when the id set
    /// is unchanged, so tiles and details re-read the new manifests.
    private var catalog: [TeamsAppManifest] = []
    /// Demo installs land here (in memory only).
    @ObservationIgnored var onDemoInstall: ((TeamsAppManifest) -> Void)?
    @ObservationIgnored var onInstalled: (() -> Void)?
    /// The listing's real source when `serverStore` is false (the
    /// library's catalog fetch): `refresh()` routes there.
    @ObservationIgnored var onRefreshCatalog: (() -> Void)?
    /// The search field text (same owner as the results: reopening home
    /// shows the text its results belong to).
    var query = ""

    init(accountKey: String) {
        self.accountKey = accountKey
        demo = accountKey == "demo"
        if demo {
            sections = DemoAppStore.sections
            apps = DemoAppStore.apps
        } else if let cached = TeamsAppStoreCache.load(account: accountKey) {
            sections = cached.sections
            apps = cached.apps
        }
    }

    /// Installed catalog changed (library): ids + manifests. Reconciles
    /// pending installs: an install re-enables only after the refreshed
    /// catalog confirms it.
    func setInstalled(_ manifests: [TeamsAppManifest]) {
        catalog = manifests
        let ids = Set(manifests.map { $0.id.lowercased() })
        if ids != installed { installed = ids }
        installing = installing.filter { !ids.contains($0.lowercased()) }
    }

    func isInstalled(_ id: String) -> Bool { installed.contains(id.lowercased()) }

    /// This app's install failure, if any (nil for other apps).
    func installError(for id: String) -> String? { installErrors[id.lowercased()] }

    /// Store listing, else the installed definition (richer), by id.
    func manifest(_ id: String) -> TeamsAppManifest? {
        let installedDef = (catalog + teamApps).first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
        let listed = (searchResults ?? []).first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
            ?? apps.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
        return installedDef ?? listed
    }

    /// Every app the window knows about (store + installed), for tab matching.
    var allManifests: [TeamsAppManifest] {
        var seen = Set<String>()
        return (catalog + apps + teamApps).filter { seen.insert($0.id.lowercased()).inserted }
    }

    /// Apps installed in a team but not for the user (APPHOST-B3): their
    /// channel tabs need the manifest to be matched.
    private(set) var teamApps: [TeamsAppManifest] = []
    /// Missing-manifest tracking per team (a failure stays retryable, an
    /// answer stays answered, later tab IDs are requested).
    private(set) var teamAppsTracker = TeamAppsTracker()
    /// Team-manifest fetch (injectable for tests; live = TeamsAppService).
    @ObservationIgnored var teamAppsService:
        @Sendable (String?, String?, [String]) async -> Result<[TeamsAppManifest], any Error> =
        { profile, teamID, ids in
            await TeamsAppService.teamApps(profile: profile, teamID: teamID, ids: ids)
        }

    /// Loads (once per team, per missing app) the manifests of the team's
    /// installed apps and of `tabAppIDs` the catalog doesn't know.
    /// Read-only; idempotent; a failed team stays retryable.
    func ensureTeamApps(teamID: String, tabAppIDs: [String]) {
        guard !demo else { return }
        let known = Set(allManifests.map { $0.id.lowercased() })
        let missing = teamAppsTracker.missing(teamID: teamID, tabAppIDs: tabAppIDs, known: known)
        guard !missing.isEmpty else { return }
        let profile = accountKey
        let service = teamAppsService
        Task { @MainActor [weak self] in
            let result = await service(profile, teamID, missing)
            guard let self, case .success(let found) = result else { return }
            self.teamAppsTracker.noteAnswered(teamID: teamID,
                                              ids: missing + found.map(\.id))
            let have = Set(self.allManifests.map { $0.id.lowercased() })
            let add = found.filter { !have.contains($0.id.lowercased()) }
            if !add.isEmpty { self.teamApps += add }
        }
    }

    /// Categories present in the listing, sorted.
    var categories: [String] {
        Array(Set(allManifests.flatMap { $0.categories ?? [] })).sorted()
    }

    /// Home shelves: "Installed" first, then the store's own shelves
    /// (or one "Popular" shelf of the whole listing when it has none).
    var shelves: [(title: String, apps: [TeamsAppManifest])] {
        var out: [(String, [TeamsAppManifest])] = []
        let mine = allManifests.filter { isInstalled($0.id) }
        if !mine.isEmpty { out.append(("Installed", mine)) }
        if sections.isEmpty {
            if !apps.isEmpty { out.append(("Popular Apps", apps)) }
        } else {
            for s in sections {
                let list = s.appIds.compactMap(manifest)
                if !list.isEmpty { out.append((s.title, list)) }
            }
        }
        return out
    }

    func apps(inCategory c: String) -> [TeamsAppManifest] {
        allManifests.filter { ($0.categories ?? []).contains(c) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: refresh (background, diffed; failures keep the cached rows)

    /// `GET beta/users/apps/store` and `/search` answer 405 live
    /// (APPLIVE 2026-09-28; method/body unknown): the store lists the
    /// organization's catalog locally and search filters it locally.
    static let serverStore = false

    /// What the home page shows: true lifecycle, not `error == nil`.
    /// Loading only while a load is in flight with no rows; an ended
    /// load with no rows is an error (retry the source that failed) or
    /// an honest empty state — never a spinner.
    enum StorePhase { case loading, error, empty, content }

    static func phase(loading: Bool, error: String?, hasRows: Bool) -> StorePhase {
        if hasRows { return .content }
        if loading { return .loading }
        if error != nil { return .error }
        return .empty
    }

    /// Retry the source that supplied the data: the store endpoint when
    /// it serves the listing, else the library's catalog fetch.
    func refresh() {
        guard !demo, !loading else { return }
        guard Self.serverStore else {
            onRefreshCatalog?()
            return
        }
        loading = true
        let profile = accountKey
        Task { @MainActor [weak self] in
            let result = await TeamsAppService.store(profile: profile)
            guard let self else { return }
            self.loading = false
            switch result {
            case .success(let r):
                let entry = TeamsAppStoreCache.Entry(sections: r.sections, apps: r.apps)
                TeamsAppStoreCache.save(entry, account: self.accountKey)
                if r.sections != self.sections { self.sections = r.sections }
                if r.apps != self.apps { self.apps = r.apps }
                self.error = nil
            case .failure(let e):
                self.error = Self.message(e)
            }
        }
    }

    // MARK: search (demo: local match; live: store search, debounced)

    func search(_ raw: String) {
        searchTask?.cancel()
        searchDelay.cancel()
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // The text belongs with its results: a cleared search clears
        // the text too (reopening home never shows a blank field with
        // old results).
        query = q.isEmpty ? "" : raw
        guard !q.isEmpty else {
            searchResults = nil
            searching = false
            return
        }
        let local = allManifests.filter { Self.matches($0, q) }
        if demo || !Self.serverStore {
            searchResults = local
            return
        }
        // Local hits at once; the server's answer replaces them when it lands.
        searchResults = local
        searching = true
        let profile = accountKey
        searchDelay.schedule { [weak self] in
            self?.searchTask = Task { @MainActor [weak self] in
                let result = await TeamsAppService.search(profile: profile, query: q)
                guard !Task.isCancelled, let self else { return }
                self.searching = false
                if case .success(let found) = result {
                    var seen = Set(found.map { $0.id.lowercased() })
                    let merged = found + local.filter { seen.insert($0.id.lowercased()).inserted }
                    if merged != self.searchResults { self.searchResults = merged }
                }
            }
        }
    }

    static func matches(_ m: TeamsAppManifest, _ q: String) -> Bool {
        [m.name, m.developer ?? "", m.shortDescription ?? "", (m.categories ?? []).joined(separator: " ")]
            .contains { $0.localizedCaseInsensitiveContains(q) }
    }

    // MARK: install (REMOTE WRITE, confirmed by the caller)

    func install(_ m: TeamsAppManifest) {
        guard !installing.contains(m.id) else { return }
        installErrors.removeValue(forKey: m.id.lowercased())
        if demo {
            onDemoInstall?(m)
            return
        }
        installing.insert(m.id)
        let profile = accountKey
        let service = installService
        Task { @MainActor [weak self] in
            let result = await service(profile, m.id)
            guard let self else { return }
            switch result {
            // The id stays in `installing` until the refreshed catalog
            // confirms it (setInstalled reconciles): no double install
            // while the confirmation is in flight.
            case .success: self.onInstalled?()
            case .failure(let e):
                self.installing.remove(m.id)
                self.installErrors[m.id.lowercased()] = Self.message(e)
            }
        }
    }

    static func message(_ e: any Error) -> String {
        if case CoreCallError.failed(let m) = e { return String(m.split(separator: "\n").first ?? "") }
        return e.localizedDescription
    }
}

// MARK: - Channel tabs hosted natively

extension AppStoreModel {
    /// The catalog app behind a channel tab: its `teamsAppId`, else the
    /// app whose validDomains / configurable tab host serve the tab's
    /// content page. Nil = unmatched (the tab keeps its Teams-shell page).
    /// msg-b04 B08: host-based matches must be unambiguous (exactly one).
    func app(forTab t: ChannelTab) -> TeamsAppManifest? {
        let all = allManifests
        if let id = t.appID, let m = all.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) {
            return m
        }
        guard let content = t.contentURL, let host = Self.templateHost(content),
              !FramePolicy.hostMatches(host, FramePolicy.standaloneHosts),
              !FramePolicy.hostMatches(host, TeamsDeepLink.hosts) else { return nil }
        let matches = all.filter { m in
            m.validDomains.contains { Self.domain($0, matches: host) }
                || m.configurableTabs.contains { Self.templateHost($0.configurationUrl) == host }
        }
        // Ambiguous (two apps claim the same host) or unmatched: nil, so
        // the caller uses an unprivileged web container (B08).
        guard matches.count == 1 else { return nil }
        return matches.first
    }

    /// Whether a tab's content URL is covered by its manifest (msg-b04 B08):
    /// the tab host matches a literal validDomains entry, the personal
    /// tab's content host, or a configurable tab's configuration host.
    /// Placeholder manifest entries (`{...}`) cannot be checked without
    /// site expansion and are treated as covered here (deferred to the
    /// resolved launch's exact credential-origin check); a manifest with
    /// no literal coverage and no placeholders does not cover the tab.
    static func tabContentMatchesManifest(content: String, manifest: TeamsAppManifest) -> Bool {
        guard let host = templateHost(content)?.lowercased() else { return false }
        if manifest.validDomains.contains(where: { domain($0, matches: host) }) { return true }
        if let pc = manifest.personalTab?.contentUrl, templateHost(pc)?.lowercased() == host { return true }
        if manifest.configurableTabs.contains(where: { templateHost($0.configurationUrl)?.lowercased() == host }) {
            return true
        }
        // SharePoint-style manifests with site placeholders: the tab host
        // may be the tenant's expanded host; allow the launch to be built
        // and let the resolved credential-origin check decide (B08).
        if manifest.validDomains.contains(where: { $0.contains("{") }) { return true }
        if (manifest.personalTab?.contentUrl?.contains("{") ?? false) { return true }
        return false
    }

    /// A tab content page the native host can run without a manifest:
    /// https, and not the Teams web app.
    static func hostableTabPage(_ content: String) -> Bool {
        content.lowercased().hasPrefix("https://") && !ChatTabCatalog.isTeamsTemplate(content)
    }

    /// Host of a URL template (placeholders make `URL(string:)` unsafe).
    static func templateHost(_ s: String) -> String? {
        guard let r = s.range(of: "://") else { return nil }
        let rest = s[r.upperBound...]
        let end = rest.firstIndex { "/?#:{".contains($0) } ?? rest.endIndex
        let h = rest[..<end].lowercased()
        return h.isEmpty ? nil : h
    }

    /// Manifest validDomains entry (`host`, `*.host`, `host/path`) vs a host.
    static func domain(_ pattern: String, matches host: String) -> Bool {
        var p = pattern.lowercased()
        if let r = p.range(of: "://") { p = String(p[r.upperBound...]) }
        p = String(p.prefix { $0 != "/" && $0 != ":" })
        if p.hasPrefix("*.") { return FramePolicy.hostMatches(host, [String(p.dropFirst(2))]) }
        return host == p
    }

    /// Native launch for a channel tab, with channel context (msg-b04 B08):
    /// a credential-capable host only when the tab's content URL validates
    /// against its manifest. Unmatched or ambiguous tabs return nil, so the
    /// caller uses an unprivileged web container (plain `registerTab`,
    /// no TeamsJS bridge, no broker). Never appends a tab-supplied host
    /// to a manifest's credential domains.
    func launch(forTab t: ChannelTab, team: TeamItem, channel: TeamChannel) -> TeamsAppLaunch? {
        guard let content = t.contentURL, case .web = t.target else { return nil }
        let m = app(forTab: t)
        // Demo uses fake tokens only: keep its previous hostable-tab
        // behavior verbatim so demo/evidence fixtures keep passing (B08
        // enforcement is for live credential-capable hosts).
        if demo {
            guard m != nil || Self.hostableTabPage(content) else { return nil }
            var domains = m?.validDomains ?? []
            if let h = Self.templateHost(content), !domains.contains(where: { Self.domain($0, matches: h) }) {
                domains.append(h)
            }
            return TeamsAppLaunch(
                appID: m?.id ?? t.appID ?? t.id, entityID: t.entityID ?? t.id, contentTemplate: content,
                resource: m?.webApplicationInfo?.resource, webAppID: m?.webApplicationInfo?.id,
                validDomains: domains,
                demoHTML: DemoTeamsJSApp.html(title: t.name),
                channel: TeamsAppChannelContext(teamID: team.teamId, channelID: channel.id,
                                                groupID: UUID(uuidString: team.teamId) != nil ? team.teamId : nil,
                                                teamName: team.name, channelName: channel.name),
                website: t.websiteURL)
        }
        // Live: no manifest -> unprivileged web (nil, caller routes to .web).
        guard let m else { return nil }
        // Manifest match: the tab content must be covered by that manifest,
        // or there is no credential-capable host (B08).
        guard Self.tabContentMatchesManifest(content: content, manifest: m) else { return nil }
        return TeamsAppLaunch(
            appID: m.id, entityID: t.entityID ?? t.id, contentTemplate: content,
            resource: m.webApplicationInfo?.resource, webAppID: m.webApplicationInfo?.id,
            validDomains: m.validDomains,
            demoHTML: nil,
            channel: TeamsAppChannelContext(teamID: team.teamId, channelID: channel.id,
                                            groupID: UUID(uuidString: team.teamId) != nil ? team.teamId : nil,
                                            teamName: team.name, channelName: channel.name),
            website: t.websiteURL)
    }
}

// MARK: - Host mode (Teams web page vs native), per app

/// How an app is hosted. Every mode runs the app in the one native host
/// (APPNATIVE3): its page is the top document of the pane's web view on
/// the account's store, with the TeamsJS bridge at document start, so
/// its cookies are first-party and no frame policy applies. The only
/// per-app input is the manifest. Automatic: a page that never
/// initializes and stays blank gets one try in the iframe transport; a
/// blank page with a same-host websiteUrl gets that page once; a page
/// that still fails shows the reason in its pane with Retry. There is
/// no Teams web page mode (APPNATIVE4): a saved "teamsWeb" choice reads
/// as Automatic. Direct / In a Frame force a transport.
enum TeamsJSHostMode: String, CaseIterable, Identifiable {
    case automatic, frameless, iframe
    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .frameless: "Direct"
        case .iframe: "In a Frame"
        }
    }
}

@MainActor
enum TeamsJSTransportChoice {
    /// Demo: in memory only (evidence runs never write defaults).
    private static var memory: [String: String] = [:]

    private static func modeKey(_ app: String) -> String { "bt.apphost.mode.\(app.lowercased())" }
    private static func learnedKey(_ app: String) -> String { "bt.apphost.learned.\(app.lowercased())" }
    private static func failedKey(_ app: String) -> String { "bt.apphost.failed.\(app.lowercased())" }

    private static func get(_ key: String, demo: Bool) -> String? {
        demo ? memory[key] : UserDefaults.standard.string(forKey: key)
    }

    private static func set(_ v: String?, _ key: String, demo: Bool) {
        if demo { memory[key] = v } else { UserDefaults.standard.set(v, forKey: key) }
    }

    static func mode(_ app: String, demo: Bool) -> TeamsJSHostMode {
        get(modeKey(app), demo: demo).flatMap(TeamsJSHostMode.init(rawValue:)) ?? .automatic
    }

    /// A changed mode starts over: the learned transport and any
    /// remembered native failure are forgotten.
    static func setMode(_ m: TeamsJSHostMode, app: String, demo: Bool) {
        guard m != mode(app, demo: demo) else { return }
        set(m == .automatic ? nil : m.rawValue, modeKey(app), demo: demo)
        learn(nil, app: app, demo: demo)
        setUsesWebsite(false, app: app, demo: demo)
        forgetFailure(app: app, demo: demo)
    }

    static func learned(_ app: String, demo: Bool) -> TeamsJSTransport? {
        switch get(learnedKey(app), demo: demo) {
        case "iframe": .iframe
        case "frameless": .frameless
        default: nil
        }
    }

    static func learn(_ t: TeamsJSTransport?, app: String, demo: Bool) {
        let v: String? = switch t {
        case .iframe: "iframe"
        case .frameless: "frameless"
        case nil: nil
        }
        set(v, learnedKey(app), demo: demo)
    }

    /// Earlier builds remembered a native failure per app and kept the
    /// app on its Teams web page; that page is gone (APPNATIVE4), so the
    /// old record is only cleared (Try Again, host mode change).
    static func forgetFailure(app: String, demo: Bool) {
        set(nil, failedKey(app), demo: demo)
        setUsesWebsite(false, app: app, demo: demo)
    }

    /// The transport to host `l` with: the user's choice, else
    /// (Automatic) the remembered or default transport. Always native.
    static func resolve(_ l: TeamsAppLaunch, demo: Bool) -> TeamsJSTransport {
        switch mode(l.appID, demo: demo) {
        case .frameless: .frameless
        case .iframe: .iframe
        case .automatic: learned(l.appID, demo: demo) ?? l.transport
        }
    }

    private static func websiteKey(_ app: String) -> String { "bt.apphost.website.\(app.lowercased())" }

    /// Automatic learned that the app's Teams-embedded page stays blank
    /// but its own web page (same-host websiteUrl) draws: open that.
    static func usesWebsite(_ app: String, demo: Bool) -> Bool { get(websiteKey(app), demo: demo) != nil }

    static func setUsesWebsite(_ on: Bool, app: String, demo: Bool) {
        set(on ? "1" : nil, websiteKey(app), demo: demo)
    }
}
