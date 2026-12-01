// ChatFilterPager.swift — bounded paging behind a chat list filter.
//
// A filter narrows the rows already loaded, at once. When few rows
// match and Teams has older chats, this fetches a few more pages to
// look for matches — never the whole history (each older page costs
// seconds live: one member lookup per untitled 1:1 chat). It always
// reaches `.finished`: after `maxPages` pages, on enough matches, on a
// failed or superseded page, at the end of the list, or when `timeout`
// runs out on `clock` even if a page never returns.
import Combine
import Foundation

@MainActor
public final class ChatFilterPager: ObservableObject {
    public enum Phase: Equatable, Sendable {
        /// No filter search (the full list, or not started).
        case idle
        /// Fetching older pages for more matches (inline indicator).
        case searching
        /// Terminal: the search stopped (see the type comment).
        case finished
    }

    @Published public private(set) var phase: Phase = .idle
    /// Older pages this pager fetched since the last `start` (tests,
    /// diagnostics).
    public private(set) var pagesFetched = 0

    public let maxPages: Int
    public let timeout: Duration
    /// Matches that fill the pane; the search stops once reached.
    public let target: Int
    private let clock: any Clock<Duration>
    private var run = 0
    /// Deadline sleeper for the current run: cancelled on every
    /// restart/cancel/finish so a superseded run leaks no sleeper.
    private var deadlineTask: Task<Void, Never>?

    public init(maxPages: Int = 2, timeout: Duration = .seconds(10), target: Int = 20,
                clock: any Clock<Duration> = ContinuousClock()) {
        self.maxPages = maxPages
        self.timeout = timeout
        self.target = target
        self.clock = clock
    }

    /// Start a bounded search for more rows matching the filter.
    /// `matches` counts the matching rows in the list right now.
    public func start(_ list: ChatListViewModel, matches: @escaping @MainActor () -> Int) {
        run += 1
        let current = run
        pagesFetched = 0
        deadlineTask?.cancel()
        deadlineTask = nil
        guard list.hasMore, matches() < target, maxPages > 0 else {
            phase = .finished
            return
        }
        phase = .searching
        let clock = clock
        let timeout = timeout
        deadlineTask = Task { [weak self] in
            try? await Self.sleep(clock, timeout)
            self?.finish(current)
        }
        Task { [weak self] in
            while let self, self.run == current, self.phase == .searching,
                  self.pagesFetched < self.maxPages, list.hasMore, matches() < self.target
            {
                let before = list.loadedPages
                await list.loadMore()
                // Failed, superseded (reload/account switch), timed out
                // mid-page, or another fetch in flight: stop, and never
                // count a page that landed after the run went terminal.
                guard list.loadedPages > before, self.run == current,
                      self.phase == .searching
                else { break }
                self.pagesFetched += 1
            }
            self?.finish(current)
        }
    }

    /// Back to idle (the filter was cleared or changed); a page still in
    /// flight lands in the list but no longer drives this pager.
    public func cancel() {
        run += 1
        deadlineTask?.cancel()
        deadlineTask = nil
        pagesFetched = 0
        phase = .idle
    }

    private func finish(_ which: Int) {
        guard which == run, phase == .searching else { return }
        phase = .finished
        deadlineTask?.cancel()
        deadlineTask = nil
    }

    private nonisolated static func sleep<C: Clock>(_ clock: C, _ d: Duration) async throws
        where C.Duration == Duration
    {
        try await clock.sleep(until: clock.now.advanced(by: d), tolerance: nil)
    }
}
