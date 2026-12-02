// ChannelTabsStore.swift — channel tabs store (moved verbatim from
// TeamsTabsView.swift in the scratch-ui rebuild; the view was
// deleted, the store API is frozen).
import Combine
import Foundation

/// Channel-tabs content state.
public enum ChannelTabsState: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case empty
    case error(String)
}

@MainActor
public final class ChannelTabsStore: ObservableObject {
    public typealias ListFetcher = @Sendable (String) throws -> TabsResponse
    public typealias AddFetcher = @Sendable (String, String, String?, String?) throws -> TabManageResponse
    public typealias RenameFetcher = @Sendable (String, String, String) throws -> TabManageResponse
    public typealias RemoveFetcher = @Sendable (String, String) throws -> TabRemoveResponse

    @Published public private(set) var tabs: [ChannelTab] = []
    @Published public private(set) var state: ChannelTabsState = .idle
    /// Last add/rename/remove failure (list state is untouched).
    @Published public private(set) var manageError: String?
    public private(set) var channelID: String?
    /// Account the open channel was read under (nil in tests). The store
    /// is shared across channels — and across side-window graphs — so
    /// every mutating completion re-checks the (generation, channel,
    /// account) triple it started under.
    public private(set) var accountKey: String?

    private let listFetcher: ListFetcher
    private let addFetcher: AddFetcher
    private let renameFetcher: RenameFetcher
    private let removeFetcher: RemoveFetcher
    private var openGeneration = 0

    public nonisolated init(
        list: @escaping ListFetcher = { try RustCore.tabs(channelID: $0) },
        add: @escaping AddFetcher = { try RustCore.channelTabAdd(channelID: $0, name: $1, appID: $2, url: $3) },
        rename: @escaping RenameFetcher = { try RustCore.channelTabRename(channelID: $0, tabID: $1, name: $2) },
        remove: @escaping RemoveFetcher = { try RustCore.channelTabRemove(channelID: $0, tabID: $1) }
    ) {
        self.listFetcher = list
        self.addFetcher = add
        self.renameFetcher = rename
        self.removeFetcher = remove
    }

    /// Channel ids are `19:...@thread.tacv2` (ost files.rs parity),
    /// including legacy `19:...@thread.skype` (ost
    /// `is_channel_conversation_id`). Plain chat ids never open the
    /// tabs row. Nonisolated: pure string test, callable from any
    /// context (views, stores, tests).
    public nonisolated static func isChannelID(_ id: String) -> Bool {
        let t = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return t.hasPrefix("19:")
            && (t.hasSuffix("@thread.tacv2") || t.hasSuffix("@thread.skype"))
    }

    /// Open a channel: fetch its tabs via core, replace the row.
    /// Non-channel ids reset to idle (no fetch). Stale completions are
    /// dropped (fast channel-switching lands newest).
    public func open(channelID: String, accountKey: String? = nil) {
        openGeneration += 1
        let gen = openGeneration
        guard Self.isChannelID(channelID) else {
            self.channelID = nil
            self.accountKey = nil
            tabs = []
            state = .idle
            return
        }
        // A new (account, channel) never shows the old rows — not while
        // loading, not after a failed read. Same-channel reloads keep
        // the last good rows until the replacement lands.
        let changed = channelID != self.channelID || accountKey != self.accountKey
        self.channelID = channelID
        self.accountKey = accountKey
        if changed { tabs = [] }
        state = .loading
        Task {
            let fetcher = listFetcher
            do {
                let resp = try await Task.blocking { try fetcher(channelID) }.value
                guard gen == openGeneration else { return }
                tabs = resp.tabs
                state = .loaded
            } catch {
                guard gen == openGeneration else { return }
                tabs = []
                state = .error(Self.message(for: error))
            }
        }
    }

    /// Fire-and-forget reload.
    public func refresh() {
        guard let id = channelID else { return }
        open(channelID: id)
    }

    /// Clear a surfaced manage failure (after the UI shows it).
    public func clearManageError() { manageError = nil }

    /// Add a website/app tab to the open channel. On success the
    /// returned tab is appended without a full reload and handed back
    /// (callers select it by id — display names alias); failure lands
    /// in `manageError` and the list is untouched. A completion that
    /// started under another (generation, channel, account) is dropped.
    @discardableResult
    public func add(
        name: String, url: String? = nil, appID: String? = nil
    ) async -> ChannelTab? {
        guard let id = channelID else { return nil }
        manageError = nil
        let gen = openGeneration
        let (add, channel, account) = (addFetcher, id, accountKey)
        do {
            let response = try await Task.blocking {
                try add(channel, name, appID, url)
            }.value
            guard gen == openGeneration, channel == channelID, account == accountKey else { return nil }
            tabs.append(response.tab)
            state = .loaded
            return response.tab
        } catch {
            guard gen == openGeneration, channel == channelID, account == accountKey else { return nil }
            manageError = Self.message(for: error)
            return nil
        }
    }

    /// Rename one of the open channel's tabs (configure). On success
    /// the row is replaced in place; failure lands in `manageError`.
    /// A stale completion (channel switched mid-flight) is dropped.
    public func rename(tabID: String, name: String) async {
        guard let id = channelID else { return }
        manageError = nil
        let gen = openGeneration
        let (rename, channel, account) = (renameFetcher, id, accountKey)
        do {
            let response = try await Task.blocking {
                try rename(channel, tabID, name)
            }.value
            guard gen == openGeneration, channel == channelID, account == accountKey else { return }
            if let i = tabs.firstIndex(where: { $0.id == response.tab.id }) {
                tabs[i] = response.tab
            }
        } catch {
            guard gen == openGeneration, channel == channelID, account == accountKey else { return }
            manageError = Self.message(for: error)
        }
    }

    /// Remove one of the open channel's tabs. On success the row is
    /// dropped locally (empty list flips to `.empty`); failure lands
    /// in `manageError` and keeps the row. A stale completion (channel
    /// switched mid-flight) is dropped.
    public func remove(tabID: String) async {
        guard let id = channelID else { return }
        manageError = nil
        let gen = openGeneration
        let (remove, channel, account) = (removeFetcher, id, accountKey)
        do {
            let response = try await Task.blocking {
                try remove(channel, tabID)
            }.value
            guard gen == openGeneration, channel == channelID, account == accountKey else { return }
            tabs.removeAll { $0.id == response.tabId }
            if tabs.isEmpty { state = .empty }
        } catch {
            guard gen == openGeneration, channel == channelID, account == accountKey else { return }
            manageError = Self.message(for: error)
        }
    }

    static func message(for error: Error) -> String {
        if case CoreCallError.failed(let m) = error { return m }
        return String(describing: error)
    }
}
