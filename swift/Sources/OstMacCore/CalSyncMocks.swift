// CalSyncMocks.swift — mock transport + sinks for the CalSync lane.
// ONLY conformances of CalGraphTransport / EKSink / GraphSink in this
// lane. Zero network, zero EventKit. Scriptable pages + call recording
// so tests pin guard behavior (esp. "dry-run calls nothing").
// Each mock carries one audited NSLock: every method and every stored
// property (incl. totalOps) goes through it, so parallel test hammers
// cannot race. Per-test instances remain the norm (no shared state).
import Foundation

/// Scripted delta pages keyed by incoming `since` token (nil = first page).
/// Records every fetch (token + window) for assertions.
public final class MockGraphTransport: CalGraphTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _pages: [String?: CalDeltaPage]
    private var _fetches: [(since: String?, radiusDays: Int)] = []
    private var _error: Error?

    public var pages: [String?: CalDeltaPage] {
        get { lock.withLock { _pages } }
        set { lock.withLock { _pages = newValue } }
    }
    public var fetches: [(since: String?, radiusDays: Int)] {
        lock.withLock { _fetches }
    }
    public var error: Error? {
        get { lock.withLock { _error } }
        set { lock.withLock { _error = newValue } }
    }

    public init(
        pages: [String?: CalDeltaPage] = [:], error: Error? = nil
    ) {
        self._pages = pages
        self._error = error
    }

    public convenience init(firstPage: CalDeltaPage) {
        self.init(pages: [nil: firstPage])
    }

    public func fetchDelta(
        since deltaLink: String?, window: CalSyncWindow
    ) throws -> CalDeltaPage {
        lock.withLock { _fetches.append((since: deltaLink, radiusDays: window.radiusDays)) }
        if let error = lock.withLock({ _error }) { throw error }
        return lock.withLock { _pages[deltaLink] } ?? CalDeltaPage(events: [], deltaLink: "end")
    }
}

/// Recording EventKit-side sink. Counts calls; stores ops.
public final class MockEKSink: EKSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[EKWriteOp]] = []
    private var _error: Error?
    public let boundAccountUPN: String

    public var calls: [[EKWriteOp]] {
        lock.withLock { _calls }
    }
    public var error: Error? {
        get { lock.withLock { _error } }
        set { lock.withLock { _error = newValue } }
    }

    public init(error: Error? = nil, boundAccountUPN: String = "") {
        self._error = error
        self.boundAccountUPN = boundAccountUPN
    }

    @discardableResult
    public func apply(_ ops: [EKWriteOp]) throws -> Int {
        lock.withLock { _calls.append(ops) }
        if let error = lock.withLock({ _error }) { throw error }
        return ops.count
    }

    public var totalOps: Int { lock.withLock { _calls.flatMap(\.self).count } }
}

/// Recording Graph-side sink. Counts calls; stores ops.
public final class MockGraphSink: GraphSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[GraphWriteOp]] = []
    private var _error: Error?
    public let boundAccountUPN: String

    public var calls: [[GraphWriteOp]] {
        lock.withLock { _calls }
    }
    public var error: Error? {
        get { lock.withLock { _error } }
        set { lock.withLock { _error = newValue } }
    }

    public init(error: Error? = nil, boundAccountUPN: String = "") {
        self._error = error
        self.boundAccountUPN = boundAccountUPN
    }

    @discardableResult
    public func apply(_ ops: [GraphWriteOp]) throws -> Int {
        // Recorded even on error: the sink WAS called (the attempt is
        // what partialExecution checkpoints attest).
        lock.withLock { _calls.append(ops) }
        if let error = lock.withLock({ _error }) { throw error }
        return ops.count
    }

    public var totalOps: Int { lock.withLock { _calls.flatMap(\.self).count } }
}
