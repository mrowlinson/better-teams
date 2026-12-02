// RecordingsViewModel.swift — searchable recordings list + playback.
import AVKit
import Combine
import Foundation

/// Recordings list state (mirrors PlannerState).
public enum RecordingsState: Equatable, Sendable {
    /// Fetch in flight.
    case loading
    /// Non-empty rows in `items`.
    case loaded
    /// Fetch succeeded with zero rows.
    case empty
    /// Fetch failed; associated user-facing message.
    case error(String)
}

/// Player state for the selected recording.
public enum RecordingPlayback: Equatable, Sendable {
    /// Nothing selected / player closed.
    case idle
    /// Resolving the play URL (stream or download).
    case loading
    /// Player handed a URL and told to play.
    case playing
    /// Paused via the transport toggle.
    case paused
    /// Resolve failed; associated user-facing message.
    case failed(String)
}

/// Loads meeting recordings off the main thread, owns search,
/// selection, and in-app playback. Default fetchers call
/// `RecordingsCore.*` / `RustCore.sharedDownload` (blocking FFI +
/// network) on detached tasks. Tests inject mock fetchers.
@MainActor
public final class RecordingsViewModel: ObservableObject {
    /// Sync list fetch (runs off-main). Throws `CoreCallError` on failure.
    public typealias ListFetcher = @Sendable () throws -> RecordingsResponse
    /// Sync search (runs off-main). Throws `CoreCallError` on failure.
    public typealias SearchFetcher = @Sendable (String) throws -> RecordingsSearchResponse
    /// Sync download to `dest`, returning the written path (runs
    /// off-main). The default maps `RustCore.sharedDownload`; the demo
    /// returns the programmatic clip (offline, same code path).
    public typealias DownloadFetcher = @Sendable (String, String, String) throws -> String
    /// Player constructor (tests inject a silent factory).
    public typealias PlayerFactory = @Sendable (URL) -> AVPlayer
    public typealias OpenURLFn = SharedFilesStore.OpenURLFn

    /// Current rows (list or, when searching, search hits).
    @Published public private(set) var items: [RecordingItem] = []
    /// Current list state. Starts `.loading`.
    @Published public private(set) var state: RecordingsState = .loading
    /// Search in flight.
    @Published public private(set) var isSearching = false
    /// True when `items` are search hits (clear restores the list).
    @Published public private(set) var isSearchResults = false
    /// Last search failure (nil when clear; rows keep showing).
    @Published public private(set) var searchError: String?
    /// Last submitted query (trimmed).
    public private(set) var lastQuery = ""
    /// Selected recording id (nil = no player card).
    @Published public private(set) var selectedID: String?
    /// Player state for the selection.
    @Published public private(set) var playback: RecordingPlayback = .idle
    /// Live player (nil until a play URL resolves).
    @Published public private(set) var player: AVPlayer?
    /// Playback position (ms) while a player is live, updated twice a
    /// second and on seeks (Recaps highlights the transcript turn under
    /// it). Nil without a player.
    @Published public private(set) var playheadMs: Int?
    /// Periodic time observer on `player` (removed with the player).
    private var timeObserver: Any?
    /// Visible viewers on the live player (explicit shared ownership:
    /// one viewer closing never pauses playback another viewer shows).
    private var playerViewers = 0
    /// Resolved play URL (stream or local file).
    public private(set) var playURL: URL?
    /// Title of the loading/playing recording.
    public private(set) var playTitle: String?
    /// Last save destination (Save button confirmation).
    @Published public private(set) var savedPath: String?
    /// Last save failure (nil when clear).
    @Published public private(set) var actionError: String?

    /// Selected row, if any.
    public var selected: RecordingItem? {
        items.first { $0.id == selectedID }
    }

    private let listFetcher: ListFetcher
    private let searchFetcher: SearchFetcher
    private let downloadFetcher: DownloadFetcher
    private let playerFactory: PlayerFactory
    private let openURLFn: OpenURLFn
    /// Last full list (search restores it without refetching).
    private var listed: [RecordingItem] = []
    /// Split generations (one shared counter let a search strand
    /// playback in `.loading`, or playback invalidate a search without
    /// clearing `isSearching`). List, search, and play each own one;
    /// save is fire-and-forget per item and never shares them.
    private var listGen = 0
    private var searchGen = 0
    private var playGen = 0
    /// Item end/failure observers for the live player (removed with it).
    private var itemObservers: [NSObjectProtocol] = []
    /// Owning account (d1-accounts, A6): the account whose list `listed`
    /// / `items` show. Set by `resetForAccount`; `load` captures it (with
    /// the generation and cache) and publishes only when all three still
    /// match — a late A response must never populate B's snapshot or rows.
    public private(set) var owningAccountID: String?

    public init(
        listFetcher: @escaping ListFetcher = { try RecordingsCore.list() },
        searchFetcher: @escaping SearchFetcher = { q in try RecordingsCore.search(query: q) },
        downloadFetcher: @escaping DownloadFetcher = { drive, item, dest in
            try RustCore.sharedDownload(driveID: drive, itemID: item, dest: dest).path
        },
        playerFactory: @escaping PlayerFactory = { HWVideo.makePlayer(url: $0, path: "recordings") },
        openURL: @escaping OpenURLFn = SharedFilesStore.defaultOpenURL
    ) {
        self.listFetcher = listFetcher
        self.searchFetcher = searchFetcher
        self.downloadFetcher = downloadFetcher
        self.playerFactory = playerFactory
        self.openURLFn = openURL
    }

    /// NOLOAD: last-good snapshot store (nil = memory only / demo).
    public var snapshots: SectionCache?
    static let snapshotKey = "recordings"

    /// Paint the last good list before any fetch. Pre-authenticated
    /// download URLs are never persisted (playback falls back to the
    /// drive download until the list revalidates).
    @discardableResult
    public func restoreSnapshot() -> Bool {
        guard let cached = snapshots?.load([RecordingItem].self, key: Self.snapshotKey),
              !cached.isEmpty else { return false }
        listed = cached
        if !isSearchResults { items = cached }
        state = .loaded
        return true
    }

    /// d1-accounts (A6): drop rows, invalidate in-flight loads, and pin
    /// the VM to the new account. `load` publishes only for the pinned
    /// account (see below); without this a late A response populates B.
    public func resetForAccount(accountID: String) {
        owningAccountID = accountID
        listGen += 1
        searchGen += 1
        playGen += 1
        listed = []
        items = []
        isSearchResults = false
        isSearching = false
        searchError = nil
        lastQuery = ""
        selectedID = nil
        playback = .idle
        player = nil
        playerViewers = 0
        state = .loading
    }

    /// Fetch the list. Search hits showing stay until cleared.
    public func load() async {
        state = .loading
        // A6: capture (account, generation, cache) before the fetch and
        // verify before ALL publication/persistence. `attachSectionCache`
        // may replace `snapshots` mid-flight; publishing A's rows (or
        // saving them into B's snapshot) after a switch is the bug.
        let fetcher = listFetcher
        let account = owningAccountID
        let gen = listGen
        let cache = snapshots
        do {
            let response = try await Task.blocking { try fetcher() }.value
            guard gen == listGen, account == owningAccountID, cache === snapshots else { return }
            listed = response.recordings
            cache?.save(response.recordings.map(\.withoutDownloadURL), key: Self.snapshotKey)
            if !isSearchResults {
                items = listed
            }
            state = listed.isEmpty && !isSearchResults ? .empty : .loaded
        } catch {
            guard gen == listGen, account == owningAccountID else { return }
            state = .error(Self.message(for: error))
        }
    }

    /// Fire-and-forget reload (error-state Retry, sign-in).
    public func refresh() {
        Task { await load() }
    }

    /// Fresh search; replaces rows. Blank queries restore the list
    /// without touching core. Stale completions are dropped. A search
    /// failure keeps the current rows with the error beside the field.
    public func search(query: String) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchGen += 1
        let gen = searchGen
        guard !q.isEmpty else {
            items = listed
            isSearchResults = false
            isSearching = false
            searchError = nil
            lastQuery = ""
            state = listed.isEmpty ? .empty : .loaded
            return
        }
        lastQuery = q
        isSearching = true
        searchError = nil
        let fetcher = searchFetcher
        let result = await Task.blocking { () -> Result<[RecordingItem], Error> in
            do {
                return .success(try fetcher(q).recordings)
            } catch {
                return .failure(error)
            }
        }.value
        guard gen == searchGen else { return } // superseded
        isSearching = false
        switch result {
        case .success(let rows):
            items = rows
            isSearchResults = true
            searchError = nil
            state = rows.isEmpty ? .empty : .loaded
        case .failure(let error):
            searchError = Self.message(for: error)
        }
    }

    /// Drop the search, restore the list (no refetch).
    public func clearSearch() {
        searchGen += 1
        items = listed
        isSearchResults = false
        isSearching = false
        searchError = nil
        lastQuery = ""
        state = listed.isEmpty ? .empty : .loaded
    }

    /// Select a row (shows the player card; no autoplay). A changed
    /// selection invalidates a pending play for the old row (the play
    /// callback also validates the selection before publishing).
    public func select(_ item: RecordingItem) {
        if selectedID != item.id {
            playGen += 1
            stopPlayer()
        }
        selectedID = item.id
    }

    /// Select the first row and play it (shot hook).
    public func selectAndPlayFirst() {
        guard let first = items.first else { return }
        play(first)
    }

    /// A viewer appeared for `player`: counted when it is still the live
    /// one (a resolving play's viewers attach when it lands).
    public func playerViewShown(_ player: AVPlayer) {
        guard player === self.player else { return }
        playerViewers += 1
    }

    /// A viewer for `player` went away: true when the last viewer of
    /// the live player left (the caller may pause the shared player
    /// then; other viewers keep it playing). Never true for a stale
    /// player.
    @discardableResult
    public func playerViewHidden(_ player: AVPlayer) -> Bool {
        guard player === self.player else { return false }
        playerViewers = max(0, playerViewers - 1)
        return playerViewers == 0
    }

    /// Close the player card. Invalidates a pending play first: without
    /// this a resolving play would start after the close.
    public func closePlayer() {
        playGen += 1
        stopPlayer()
        selectedID = nil
    }

    /// Play a row: select it, resolve the play URL (stream the
    /// pre-authenticated `download_url`, else download to temp via the
    /// files stack), hand it to a fresh player. Late completions after
    /// a re-select are dropped (no cross-talk between rows).
    public func play(_ item: RecordingItem) {
        play(item, autoplay: true)
    }

    /// `autoplay: false` resolves the URL and hands the player over
    /// paused (Recaps: the player shows, the user starts it).
    public func play(_ item: RecordingItem, autoplay: Bool) {
        selectedID = item.id
        stopPlayer()
        playback = .loading
        playTitle = item.displayName
        playGen += 1
        let gen = playGen
        let wantID = item.id
        Task {
            let fetcher = downloadFetcher
            do {
                let url = try await Task.blocking {
                    try Self.resolveURL(for: item, download: fetcher)
                }.value
                // Superseded (re-select, close, newer play), or the
                // selection moved on: never start a stale player.
                guard gen == playGen, selectedID == wantID else { return }
                let p = playerFactory(url)
                player = p
                playURL = url
                observePlayhead(p)
                observeItem(p)
                if autoplay {
                    p.play()
                    playback = .playing
                } else {
                    playback = .paused
                }
            } catch {
                guard gen == playGen, selectedID == wantID else { return }
                playback = .failed(Self.message(for: error))
            }
        }
    }

    /// Pause/resume the live player. No-op without one.
    public func toggle() {
        guard player != nil else { return }
        switch playback {
        case .playing:
            player?.pause()
            playback = .paused
        case .paused:
            player?.play()
            playback = .playing
        default:
            break
        }
    }

    /// Open the recording in the browser (no-op without an https web URL).
    public func open(_ item: RecordingItem) {
        guard let url = ExternalOpen.validated(item.web_url) else { return }
        _ = openURLFn(url)
    }

    /// Save the recording via the files download (Save panel default
    /// mirrors the Shared tab: `~/Downloads/<name>`). The name is
    /// claimed exclusively first (D13: no overwrite, no TOCTOU); a
    /// failed download removes the empty claim.
    public func save(_ item: RecordingItem) {
        guard item.drive_id != nil else {
            actionError = "No drive id for this recording."
            return
        }
        guard let claim = SaveDestinations.reserve(
            dir: UserFolders.downloads(), leaf: item.name)
        else {
            actionError = "Couldn't reserve a save destination."
            return
        }
        actionError = nil
        savedPath = nil
        let fetcher = downloadFetcher
        let dest = claim.url
        Task {
            do {
                let path = try await Task.blocking {
                    try fetcher(
                        item.drive_id ?? "", item.id,
                        dest.path)
                }.value
                SaveDestinations.reconcileClaim(dest, returnedPath: path)
                savedPath = path
            } catch {
                try? FileManager.default.removeItem(at: dest)
                actionError = Self.message(for: error)
            }
        }
    }

    private func observePlayhead(_ p: AVPlayer) {
        playheadMs = 0
        timeObserver = p.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 2), queue: .main
        ) { [weak self] time in
            let ms = time.isNumeric ? Int(time.seconds * 1000) : nil
            Task { @MainActor [weak self] in self?.playheadMs = ms }
        }
    }

    /// Observe the live item's end + failure. `resolveURL` only checks
    /// that a stream URL is well-formed — a valid-looking expired URL
    /// fails later, at the item. Failure surfaces `.failed`; a natural
    /// end rewinds and pauses (the transport can replay it).
    private func observeItem(_ p: AVPlayer) {
        removeItemObservers()
        let center = NotificationCenter.default
        let item = p.currentItem
        itemObservers = [
            center.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: item, queue: nil
            ) { [weak self] note in
                Task { @MainActor [weak self] in
                    self?.itemFailed(player: p, note: note)
                }
            },
            center.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item, queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.itemEnded(player: p)
                }
            },
        ]
    }

    private func removeItemObservers() {
        guard !itemObservers.isEmpty else { return }
        let center = NotificationCenter.default
        for o in itemObservers { center.removeObserver(o) }
        itemObservers = []
    }

    /// Late item failure for the live player only (player identity:
    /// a replaced or closed player never publishes).
    private func itemFailed(player p: AVPlayer, note: Notification) {
        guard player === p else { return }
        let detail = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)
            .map(Self.message(for:))
        playback = .failed(detail ?? "Playback failed.")
    }

    /// Natural end of the live player only: rewind, show paused.
    private func itemEnded(player p: AVPlayer) {
        guard player === p, playback == .playing else { return }
        p.seek(to: .zero)
        playback = .paused
    }

    private func stopPlayer() {
        player?.pause()
        if let o = timeObserver { player?.removeTimeObserver(o) }
        timeObserver = nil
        removeItemObservers()
        playheadMs = nil
        player = nil
        playerViewers = 0
        // D13: remove the private play-cache file after use — but only
        // one this store downloaded into its own temp dir (stream URLs,
        // demo clips, and fetcher-chosen paths are never touched).
        // P2-B08: ownership travels with the removal.
        SaveDestinations.removeOwnedTempFile(playURL, label: "om-recordings-play")
        playURL = nil
        playTitle = nil
        playback = .idle
    }

    /// Resolve a playable URL: stream `download_url` when present,
    /// else download to temp. Pure except the injected download.
    public nonisolated static func resolveURL(
        for item: RecordingItem,
        download: @escaping DownloadFetcher
    ) throws -> URL {
        if let raw = item.download_url,
           let url = URL(string: raw),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https"
        {
            return url
        }
        guard let drive = item.drive_id, !drive.isEmpty else {
            throw CoreCallError.failed("No playable URL for this recording.")
        }
        let path = try download(drive, item.id, try playDest(for: item))
        return URL(fileURLWithPath: path)
    }

    /// Temp destination for play-to-cache downloads. D13: a private,
    /// unique per-call file (fresh 0700 subdir), so sensitive bytes
    /// never sit in a shared predictable path. The caller deletes it
    /// after use (`stopPlayer` removes the resolved play file).
    /// P2-B08: when the private allocation fails the operation fails —
    /// a fixed shared fallback would lose exactly the privacy the
    /// unique dir was created for.
    public nonisolated static func playDest(for item: RecordingItem) throws -> String {
        let leaf = "\(item.id)-\(item.name)"
        guard let url = SaveDestinations.privateTempFile(
            label: "om-recordings-play", leaf: leaf)
        else {
            throw CoreCallError.failed("Couldn't allocate a private play destination.")
        }
        return url.path
    }

    /// Save destination mirroring the Shared tab default (D13:
    /// sanitized leaf, proven contained in ~/Downloads).
    public nonisolated static func downloadsDest(for item: RecordingItem) -> String {
        SaveDestinations.containedURL(dir: UserFolders.downloads(), leaf: item.name)?.path
            ?? UserFolders.downloads().appendingPathComponent("download").path
    }

    public nonisolated static func message(for error: Error) -> String {
        FriendlyError.message(for: error)
    }
}
