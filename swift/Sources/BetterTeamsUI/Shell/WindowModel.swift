// WindowModel.swift — UI-only state for one account window (UI-SPEC
// §11.3). Domain state stays in the core's ObservableObject stores,
// reached through `graph`; nothing here mirrors a store field (R3).
import Combine
import Foundation
import Observation
import OstMacCore

/// Connection state shown by the trailing toolbar item (§5.7).
public enum ConnectionState: Sendable, Equatable {
    case online, offline, expired
}

@Observable
@MainActor
public final class WindowModel {
    @ObservationIgnored public let graph: any AccountGraph
    /// Persistence namespace ("demo" in demo mode, so demo state never
    /// reaches a live account's keys). Rebound on verified account
    /// transition (B01); never edited directly.
    @ObservationIgnored public private(set) var accountKey: String
    @ObservationIgnored public let options: LaunchOptions
    @ObservationIgnored public let frameHost: FrameHost
    /// Window-owned conversation services (message §5 row 1): created
    /// with the window, invalidated on account transition, released with
    /// it — no static registry, no recycled-address keys.
    @ObservationIgnored let conversationServices: ConversationServices
    public let nav = NavigationModel()
    public let rail: RailModel
    public let search = SearchModel()
    /// The running call (P4a), nil when none.
    public var call: CallSession?
    /// The one sheet (R17); `SheetPresenter` presents it.
    public internal(set) var sheet: SheetRequest?
    /// Text size (§10): 1.0 … 2.0.
    public internal(set) var textScale: Double = 1.0
    /// Message density (Settings ▸ Chats): mirrors `app.density` so views
    /// that read it through `HostedRoot` re-render when it flips.
    public internal(set) var messageDensity: MessageDensity = .comfortable
    @ObservationIgnored private var densityWatch: AnyCancellable?
    /// Evidence-forced pane states (demo only, §11.3 `state=`).
    public internal(set) var forcedState: [SectionID: ForcedPaneState] = [:]
    /// Inspector segment requested by a route (`inspector=<segment>`).
    public internal(set) var inspectorSegment: String?
    public internal(set) var connection: ConnectionState = .online

    @ObservationIgnored private var providers: [SectionID: SectionProvider] = [:]
    @ObservationIgnored weak var presenter: SheetPresenter?
    @ObservationIgnored public weak var navigator: Navigator?

    public init(graph: any AccountGraph, accountKey: String, options: LaunchOptions) {
        self.graph = graph
        self.accountKey = accountKey
        self.options = options
        self.rail = RailModel(accountKey: accountKey, persist: !options.evidence)
        self.frameHost = FrameHost(accountKey: accountKey)
        self.conversationServices = ConversationServices(demo: options.demo)
        conversationServices.syncListPreviews(self)
        search.window = self
        frameHost.window = self
        if let store = (graph as? AppState)?.density {
            messageDensity = store.mode
            densityWatch = store.$mode.sink { [weak self] in self?.messageDensity = $0 }
        }
        if !options.evidence {
            frameHost.library.onCatalogPinned = { [weak self] ids in self?.seedCatalogPins(ids) }
        }
    }

    /// B01 verified account transition: rebind the window's account-bound
    /// composition to `id` — persistence namespace, rail, web host
    /// (cookies/broker/hosted identity evicted), cached pane providers,
    /// and search. The shell re-drives navigation (`Navigator`) and
    /// re-subscribes to the rebuilt stores after this returns.
    public func switchToAccount(_ id: String) {
        accountKey = id
        providers = [:]
        rail.resetForAccount(id)
        frameHost.resetForAccount(id)
        // Message §5 row 1: the window's conversation caches belong to
        // the old account — drafts, media, attachments, translations.
        conversationServices.resetForAccount(self)
        if !options.evidence {
            frameHost.library.onCatalogPinned = { [weak self] ids in self?.seedCatalogPins(ids) }
        }
        search.setQuery("", scope: .all)
    }

    /// First catalog for this account: pin the apps Teams has on its app
    /// bar, once (later rail edits are the user's). APPHOST.
    func seedCatalogPins(_ ids: [FrameAppID]) {
        let key = AccountProfile.railCatalogSeededKey(for: accountKey)
        guard !ids.isEmpty, !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        for id in ids { rail.pin(.web(id)) }
    }

    /// The composition root when this window shows the active account.
    public var app: AppState? { graph as? AppState }

    public func provider(_ s: SectionID) -> SectionProvider {
        if let p = providers[s] { return p }
        let p = SectionRegistry.make(s)
        providers[s] = p
        return p
    }

    func forced(_ s: SectionID) -> ForcedPaneState? {
        options.demo ? forcedState[s] : nil
    }

    func setForced(_ state: ForcedPaneState?, for s: SectionID) {
        guard options.demo else { return }
        forcedState[s] = state
    }

    func setTextScale(_ v: Double) {
        textScale = min(2.0, max(1.0, v))
    }

    func setInspectorSegment(_ s: String?) { inspectorSegment = s }

    func setConnection(_ c: ConnectionState) {
        guard connection != c else { return }
        connection = c
    }

    func setSheet(_ r: SheetRequest?) { sheet = r }

    /// Presents a section-declared sheet (refused while one is up, R17).
    /// Returns the presentation token, nil when refused.
    @discardableResult
    public func presentSheet(_ r: SheetRequest) -> Int? { presenter?.present(r) }

    /// The token of the current presentation, if any. Sheets capture it
    /// at action start and dismiss with it when async work completes, so
    /// a late completion never closes a newer sheet.
    public var sheetGeneration: Int? { presenter?.currentGeneration }

    /// Dismisses the visible sheet, or only the presentation matching
    /// `generation` (async write completions pass their captured token).
    public func dismissSheet(generation: Int? = nil) { presenter?.dismiss(generation: generation) }

    /// Destructive confirmation alert (§9.5), through the one presenter.
    func confirm(title: String, message: String, action: String, perform: @escaping () -> Void,
                 finished: (() -> Void)? = nil) {
        presenter?.confirm(title: title, message: message, action: action, perform: perform, finished: finished)
    }
}
