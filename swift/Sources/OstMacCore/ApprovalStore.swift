// ApprovalStore.swift — approvals lane: the approvals list store.
//
// Demo seeds deterministic fixtures offline (`localEdits` applies
// approve/reject/cancel in memory, like Planner). Live wires
// `ApprovalGraph.production().execute` through blocking fetchers; a
// 401/403 lands as the consent message (the app token lacks
// ApprovalSolution.ReadWrite — admin consent is owner action, so lanes
// never obtain it). Tests inject stub fetchers.
import Combine
import Foundation

/// Approvals content state (mirrors PlannerState).
public enum ApprovalsState: Equatable, Sendable {
    /// Fetch in flight.
    case loading
    /// Non-empty `items`.
    case loaded
    /// Fetch succeeded with zero items.
    case empty
    /// Fetch failed; associated user-facing message.
    case error(String)
}

@MainActor
public final class ApprovalStore: ObservableObject {
    public typealias ListFetcher = @Sendable () throws -> Data
    public typealias ResponsesFetcher = @Sendable (String) throws -> Data
    public typealias RespondSender = @Sendable (String, String, String?) throws -> Data
    public typealias CancelSender = @Sendable (String) throws -> Data
    public typealias ItemFetcher = @Sendable (String) throws -> Data

    /// Latest items (only meaningful in `.loaded`; stale otherwise).
    @Published public private(set) var items: [ApprovalItem] = []
    /// Current list state. Starts `.loading`.
    @Published public private(set) var state: ApprovalsState = .loading
    /// Responses by item id (loaded on selection).
    @Published public private(set) var responsesByItem: [String: [ApprovalItemResponse]] = [:]
    /// Approve/reject/cancel failures keyed by item id (a failure on one
    /// request never surfaces on another).
    @Published public private(set) var actionErrors: [String: String] = [:]
    /// Response-load failures keyed by item id (distinct from "no
    /// responses yet": that is simply an absent `responsesByItem` entry).
    @Published public private(set) var responseErrors: [String: String] = [:]
    /// Response send in flight.
    @Published public private(set) var acting = false

    /// Item-keyed action failure for the detail pane (nil when clear).
    public func actionError(for id: String) -> String? { actionErrors[id] }

    /// The list's selection (`show(id:)`). A (re)load keeps it.
    public private(set) var selectedID: String?

    private let listFetcher: ListFetcher
    private let responsesFetcher: ResponsesFetcher?
    private let itemFetcher: ItemFetcher?
    private let respondSender: RespondSender?
    private let cancelSender: CancelSender?
    private let localEdits: Bool
    private var loadFlight: Task<Void, Never>?
    /// Account session: bumped by `resetForAccount` so a completion
    /// that lands after a switch is dropped, never published.
    private var accountEpoch = 0
    /// Per-item response-load generation: bumped on every load start
    /// and on every locally recorded decision, so a fetch that started
    /// before a decision can never overwrite it on landing.
    private var responseLoadGen: [String: Int] = [:]

    public init(
        listFetcher: @escaping ListFetcher = { try ApprovalGraph.production().execute(.list) },
        responsesFetcher: ResponsesFetcher? = nil,
        itemFetcher: ItemFetcher? = nil,
        respondSender: RespondSender? = nil,
        cancelSender: CancelSender? = nil,
        localEdits: Bool = false
    ) {
        self.listFetcher = listFetcher
        self.responsesFetcher = responsesFetcher
        self.itemFetcher = itemFetcher
        self.respondSender = respondSender
        self.cancelSender = cancelSender
        self.localEdits = localEdits
    }

    /// Live store: every leg through the beta Approvals app API.
    /// Until the tenant consents `ApprovalSolution.ReadWrite` these
    /// throw the consent message (the store fails closed, never blank).
    public static func live() -> ApprovalStore {
        ApprovalStore(
            responsesFetcher: { try ApprovalGraph.production().execute(.responses($0)) },
            itemFetcher: { try ApprovalGraph.production().execute(.get($0)) },
            respondSender: { try ApprovalGraph.production().execute(.respond(id: $0, response: $1, comments: $2)) },
            cancelSender: { try ApprovalGraph.production().execute(.cancel($0)) })
    }

    /// Demo store: deterministic fixtures, all edits in memory.
    public static func demo() -> ApprovalStore {
        ApprovalStore(
            listFetcher: { try ApprovalDemo.listData() },
            responsesFetcher: { try ApprovalDemo.responsesData(for: $0) },
            respondSender: { _, _, _ in Data() },
            cancelSender: { _ in Data() },
            localEdits: true)
    }

    public var selected: ApprovalItem? {
        guard let id = selectedID else { return nil }
        return items.first { $0.id == id }
    }

    public func flowStatus(for id: String) -> ApprovalFlowStatus? {
        guard let item = items.first(where: { $0.id == id }) else { return nil }
        return ApprovalFlowStatus.compute(item: item, responses: responsesByItem[id] ?? [])
    }

    /// The list's selection wins; responses load from the selection.
    public func show(id: String?) {
        guard selectedID != id else { return }
        selectedID = id
        if let id {
            actionErrors.removeValue(forKey: id)
            responseErrors.removeValue(forKey: id)
            loadResponses(for: id)
        }
    }

    /// Fetch the list (shared in-flight load; every waiter gets it).
    public func load() async {
        if let flight = loadFlight { await flight.value; return }
        let flight = Task<Void, Never> { await self.runLoad() }
        loadFlight = flight
        await flight.value
        loadFlight = nil
    }

    /// End this account's session and start clean: drop every row,
    /// selection, response cache and error; invalidate every in-flight
    /// read and write so a pre-switch completion can never publish
    /// under the new account. A retained store is a reset, not a
    /// refresh.
    public func resetForAccount() {
        accountEpoch &+= 1
        loadFlight = nil
        responseLoadGen = [:]
        items = []
        responsesByItem = [:]
        selectedID = nil
        actionErrors = [:]
        responseErrors = [:]
        acting = false
        state = .loading
    }

    private func runLoad() async {
        state = .loading
        let fetcher = listFetcher
        let epoch = accountEpoch
        do {
            let data = try await Task.blocking { try fetcher() }.value
            let items = try Self.decodeList(data)
            guard epoch == accountEpoch else { return }
            self.items = items
            state = items.isEmpty ? .empty : .loaded
            if selectedID == nil { selectedID = items.first?.id }
            if let id = selectedID, responsesByItem[id] == nil { loadResponses(for: id) }
        } catch {
            guard epoch == accountEpoch else { return }
            state = .error(Self.message(for: error))
        }
    }

    /// Fire-and-forget reload (toolbar Refresh, error-state Retry).
    public func refresh() {
        Task { await load() }
    }

    /// Load one item's responses (detail flow status). The result is
    /// item-keyed: success publishes (possibly empty) responses and
    /// clears that item's error; failure records that item's error and
    /// leaves prior responses untouched.
    public func loadResponses(for id: String) {
        guard let fetcher = responsesFetcher else { return }
        let epoch = accountEpoch
        responseLoadGen[id, default: 0] += 1
        let gen = responseLoadGen[id]!
        Task {
            do {
                let data = try await Task.blocking { try fetcher(id) }.value
                let decoded = try Self.decodeResponses(data)
                guard epoch == accountEpoch, gen == responseLoadGen[id] else { return }
                responsesByItem[id] = decoded
                responseErrors.removeValue(forKey: id)
            } catch {
                guard epoch == accountEpoch, gen == responseLoadGen[id] else { return }
                responseErrors[id] = Self.message(for: error)
            }
        }
    }

    /// Approve or reject the item (optional comment). Only a pending
    /// item may decide: unknown-state rows never accept a decision.
    /// Demo applies the decision in memory; live posts the response,
    /// then reloads the authoritative item and its responses.
    public func respond(id: String, response: String, comments: String? = nil) {
        guard !acting, let index = items.firstIndex(where: { $0.id == id }),
              items[index].state == .pending else { return }
        acting = true
        actionErrors.removeValue(forKey: id)
        let epoch = accountEpoch
        Task {
            defer { acting = false }
            do {
                if localEdits {
                    guard epoch == accountEpoch else { return }
                    applyLocalResponse(id: id, response: response, comments: comments)
                } else {
                    guard let sender = respondSender else {
                        guard epoch == accountEpoch else { return }
                        actionErrors[id] = "approvals: responding is unavailable (no transport)."
                        return
                    }
                    let captured = (id, response, comments)
                    _ = try await Task.blocking {
                        try sender(captured.0, captured.1, captured.2)
                    }.value
                    guard epoch == accountEpoch else { return }
                    try await reloadItem(id: id, epoch: epoch)
                }
            } catch {
                guard epoch == accountEpoch else { return }
                actionErrors[id] = Self.message(for: error)
            }
        }
    }

    /// Reload the authoritative item and its responses after a live
    /// decision (the POST response itself carries no item state).
    /// Without an item fetcher (injected test doubles), fall back to
    /// the local application so the decision is still visible.
    private func reloadItem(id: String, epoch: Int) async throws {
        guard let fetcher = itemFetcher else {
            // No item endpoint (injected doubles): refresh the
            // authoritative responses; never fabricate a responder.
            guard epoch == accountEpoch else { return }
            loadResponses(for: id)
            return
        }
        let data = try await Task.blocking { try fetcher(id) }.value
        let fresh = try Self.decodeList(data)
        guard epoch == accountEpoch else { return }
        guard let first = fresh.first else {
            throw CoreCallError.failed("approvals: the request is gone from the service.")
        }
        if let i = items.firstIndex(where: { $0.id == id }) {
            items[i] = first
        }
        loadResponses(for: id)
    }

    /// Cancel the item (owner only; the service enforces ownership).
    public func cancel(id: String) {
        guard !acting, let index = items.firstIndex(where: { $0.id == id }),
              items[index].canCancel else { return }
        acting = true
        actionErrors.removeValue(forKey: id)
        let epoch = accountEpoch
        Task {
            defer { acting = false }
            do {
                if !localEdits {
                    guard let sender = cancelSender else {
                        guard epoch == accountEpoch else { return }
                        actionErrors[id] = "approvals: cancel is unavailable (no transport)."
                        return
                    }
                    _ = try await Task.blocking { try sender(id) }.value
                }
                guard epoch == accountEpoch else { return }
                if let i = items.firstIndex(where: { $0.id == id }) {
                    items[i].state = .canceled
                }
            } catch {
                guard epoch == accountEpoch else { return }
                actionErrors[id] = Self.message(for: error)
            }
        }
    }

    private func applyLocalResponse(id: String, response: String, comments: String?) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        // A locally recorded decision supersedes any in-flight fetch.
        responseLoadGen[id, default: 0] += 1
        // Demo stand-in: attribute the decision to the first approver
        // still waiting (stable id + name from the fixture) so flow
        // status can match it. Never an id-less "You".
        let prior = responsesByItem[id] ?? []
        let standIn = items[index].approvers.first(where: { p in
            !prior.contains(where: { r in
                (r.responder?.id != nil && r.responder?.id == p.id)
                    || r.responder?.displayName == p.displayName
            })
        }) ?? items[index].approvers.first
            ?? ApprovalPerson(displayName: "Approver")
        let decision = ApprovalItemResponse(
            response: response, comments: comments,
            responder: standIn, createdDateTime: Date())
        var list = responsesByItem[id] ?? []
        list.append(decision)
        responsesByItem[id] = list
        if items[index].workflowType == .basicAwaitAll || items[index].workflowType == .customAwaitAll {
            // Everyone must decide: complete only when no approver is waiting.
            let status = ApprovalFlowStatus.compute(item: items[index], responses: list)
            if status.waitingOn.isEmpty {
                items[index].state = .completed
                items[index].result = decision.isApproval(prompts: items[index].responsePrompts)
                    ? "Approved" : "Rejected"
                items[index].completedDateTime = Date()
            }
        } else {
            items[index].state = .completed
            items[index].result = decision.isApproval(prompts: items[index].responsePrompts)
                ? "Approved" : "Rejected"
            items[index].completedDateTime = Date()
        }
    }

    // MARK: decoding

    struct ListBox: Decodable {
        var items: [ApprovalItem]
        private enum Keys: String, CodingKey { case value }
        init(from decoder: Decoder) throws {
            // Shape by actual keys: a `value` key means the collection
            // envelope (its array is required); otherwise the payload is
            // one bare item. A valueless single item must not decode as
            // an empty collection.
            let keyed = try decoder.container(keyedBy: Keys.self)
            if keyed.contains(.value) {
                items = try keyed.decode([ApprovalItem].self, forKey: .value)
            } else {
                let single = try decoder.singleValueContainer()
                items = [try single.decode(ApprovalItem.self)]
            }
        }
    }

    struct ResponsesBox: Decodable {
        var value: [ApprovalItemResponse]
    }

    static func decodeList(_ data: Data) throws -> [ApprovalItem] {
        try ApprovalGraph.decoder().decode(ListBox.self, from: data).items
    }

    static func decodeResponses(_ data: Data) throws -> [ApprovalItemResponse] {
        try ApprovalGraph.decoder().decode(ResponsesBox.self, from: data).value
    }

    static func message(for error: Error) -> String {
        if case CoreCallError.failed(let m) = error { return m }
        return "approvals: \(error.localizedDescription)"
    }
}
