// UnifiedFilesStore.swift — P3 split: verbatim move from UnifiedFiles.swift (API frozen).
import Foundation
import Combine

@MainActor
public final class UnifiedFilesStore: ObservableObject {
    /// One leg's shared files (id, caller-known team for channel legs —
    /// lets core skip the channel→team scan, limit).
    public typealias ListFetcher = @Sendable (String, String?, Int32) throws -> SharedFilesResponse
    public typealias RecentsFetcher = @Sendable (Int32) throws -> DriveRecentsResponse
    public typealias UploadFetcher = SharedFilesStore.UploadFetcher
    public typealias DownloadFetcher = SharedFilesStore.DownloadFetcher
    public typealias LinkFetcher = SharedFilesStore.LinkFetcher
    public typealias RenameFetcher = SharedFilesStore.RenameFetcher
    public typealias MoveFetcher = SharedFilesStore.MoveFetcher
    public typealias CopyFetcher = SharedFilesStore.CopyFetcher
    public typealias DeleteFetcher = SharedFilesStore.DeleteFetcher
    public typealias MkdirFetcher = SharedFilesStore.MkdirFetcher
    public typealias OpenURLFn = SharedFilesStore.OpenURLFn
    public typealias CopyLinkFn = SharedFilesStore.CopyLinkFn
    public typealias SizeProbe = ComposeAttachmentsStore.SizeProbe
    /// QuickLook entry (save-first: always a local path). Tests inject
    /// a capturing closure; default opens the QL panel (no-op in XCTest).
    public typealias PreviewFn = @Sendable (String) -> Void
    /// Share-sheet entry (save-first: always local file URLs + fallback
    /// web URLs). Same seam as PreviewFn.
    public typealias ShareFn = @Sendable ([Any]) -> Void

    /// Live fan-out caps: the 10 most recent chats + 20 channels keep
    /// the merge to ~31 core calls (each chat leg is 1 + N shares
    /// resolves; channels are 1 + team scan).
    public nonisolated static let maxChats = 10
    public nonisolated static let maxChannels = 20

    @Published public private(set) var rows: [UnifiedFileRow] = []
    @Published public private(set) var state: SharedFilesState = .loading
    @Published public private(set) var uploading = false
    @Published public private(set) var uploadProgress: Double?
    @Published public private(set) var savingIDs: Set<String> = []
    @Published public private(set) var linkingIDs: Set<String> = []
    /// Rows with a rename/move/copy/delete in flight (by row key).
    @Published public private(set) var managingIDs: Set<String> = []
    /// Sharing-link cache, keyed by `SharedFileLink.cacheKey`
    /// (account + drive + item + permission + scope) — never the bare
    /// row id, so a cached link cannot leak across scopes/accounts.
    @Published public private(set) var links: [String: String] = [:]
    /// Account this listing belongs to (set by AppState on sign-in /
    /// switch; nil = unknown). Scopes the link cache; a change drops
    /// cached links and in-flight link tasks complete silently.
    public var accountID: String? {
        didSet {
            if accountID != oldValue {
                links = [:]
                linkingIDs = []
            }
        }
    }
    /// Saved local copies by row key (Save-first flow: QL + share read here).
    @Published public private(set) var savedPaths: [String: String] = [:]
    @Published public private(set) var gatedUploads: [String] = []
    @Published public private(set) var uploadError: String?
    @Published public var sort: SharedFilesSort = .date
    @Published public var filter: SharedFilesTypeFilter = .all
    @Published public var sourceFilter: UnifiedFileSourceFilter = .all
    public private(set) var specs: [UnifiedSourceSpec] = []
    public private(set) var isDemo = false

    private let listFetcher: ListFetcher
    private let recentsFetcher: RecentsFetcher
    private let uploadFetcher: UploadFetcher
    private let downloadFetcher: DownloadFetcher
    private let linkFetcher: LinkFetcher
    private let renameFetcher: RenameFetcher
    private let moveFetcher: MoveFetcher
    private let copyFetcher: CopyFetcher
    private let deleteFetcher: DeleteFetcher
    private let mkdirFetcher: MkdirFetcher
    private let openURLFn: OpenURLFn
    private let copyLinkFn: CopyLinkFn
    private let sizeProbe: SizeProbe
    private let previewFn: PreviewFn
    private let shareFn: ShareFn
    private var loadGeneration = 0
    /// The shared in-flight fan-out (launch-r2 dedup): equal specs join
    /// it instead of re-firing every leg.
    private var loadFlight: (specs: [UnifiedSourceSpec], task: Task<Void, Never>)?
    /// Rows awaiting QL/share after their save lands (save-then-act).
    private var pendingPreview: Set<String> = []
    private var pendingShare: Set<String> = []

    /// Open claim handles held for live flights (F3: the exclusive
    /// claim stays open until its flight lands, then closes on release).
    private var heldClaimHandles: [String: FileHandle] = [:]

    /// Default QuickLook entry. No-op under XCTest (never opens the
    /// panel in tests); the Task hop keeps the closure nonisolated-safe.
    public nonisolated static let defaultPreview: PreviewFn = { path in
        if NSClassFromString("XCTestCase") != nil { return }
        Task { @MainActor in QuickLookPreview.shared.preview(paths: [path]) }
    }

    /// Default share-sheet entry. No-op under XCTest (never touches
    /// the service picker in tests).
    public nonisolated static let defaultShare: ShareFn = { items in
        if NSClassFromString("XCTestCase") != nil { return }
        Task { @MainActor in ShareSheet.show(items: items) }
    }

    public nonisolated init(
        list: @escaping ListFetcher = {
            try RustCore.sharedFiles(chatID: $0, limit: $2, includeFolders: true, teamID: $1)
        },
        recents: @escaping RecentsFetcher = { try RustCore.driveRecents(limit: $0) },
        upload: @escaping UploadFetcher = { try RustCore.sharedUpload(chatID: $0, path: $1) },
        download: @escaping DownloadFetcher = {
            try RustCore.sharedDownload(driveID: $0, itemID: $1, dest: $2)
        },
        link: @escaping LinkFetcher = {
            try RustCore.sharedLink(driveID: $0, itemID: $1, scope: $2)
        },
        rename: @escaping RenameFetcher = {
            try RustCore.sharedRename(driveID: $0, itemID: $1, newName: $2)
        },
        move: @escaping MoveFetcher = {
            try RustCore.sharedMove(driveID: $0, itemID: $1, destFolderID: $2)
        },
        copy: @escaping CopyFetcher = {
            try RustCore.sharedCopy(driveID: $0, itemID: $1, destFolderID: $2, newName: $3)
        },
        delete: @escaping DeleteFetcher = {
            try RustCore.sharedDelete(driveID: $0, itemID: $1)
        },
        mkdir: @escaping MkdirFetcher = {
            try RustCore.sharedMkdir(driveID: $0, parentID: $1, name: $2)
        },
        openURL: @escaping OpenURLFn = SharedFilesStore.defaultOpenURL,
        copyLink: @escaping CopyLinkFn = SharedFilesStore.defaultCopyLink,
        sizeProbe: @escaping SizeProbe = ComposeAttachmentsStore.defaultSizeProbe,
        preview: @escaping PreviewFn = UnifiedFilesStore.defaultPreview,
        share: @escaping ShareFn = UnifiedFilesStore.defaultShare
    ) {
        self.listFetcher = list
        self.recentsFetcher = recents
        self.uploadFetcher = upload
        self.downloadFetcher = download
        self.linkFetcher = link
        self.renameFetcher = rename
        self.moveFetcher = move
        self.copyFetcher = copy
        self.deleteFetcher = delete
        self.mkdirFetcher = mkdir
        self.openURLFn = openURL
        self.copyLinkFn = copyLink
        self.sizeProbe = sizeProbe
        self.previewFn = preview
        self.shareFn = share
    }

    // MARK: - Pure merge/specs/display

    /// Live specs from the loaded lists: the `maxChats` most recent
    /// chats (list order is recency) + flattened team channels capped at
    /// `maxChannels`. Channel rows read "Team > #channel".
    public static func specsFor(
        chats: [ChatItem], teams: [TeamItem],
        chatCap: Int = maxChats, channelCap: Int = maxChannels
    ) -> [UnifiedSourceSpec] {
        var out: [UnifiedSourceSpec] = chats.prefix(max(0, chatCap)).map {
            UnifiedSourceSpec(kind: .chat, id: $0.chatId, name: $0.name)
        }
        var channels = 0
        for team in teams {
            for channel in team.channels {
                guard channels < max(0, channelCap) else { break }
                out.append(UnifiedSourceSpec(
                    kind: .channel, id: channel.channelId,
                    name: "\(team.name) > #\(channel.name)",
                    teamID: team.teamId))
                channels += 1
            }
            if channels >= max(0, channelCap) { break }
        }
        return out
    }

    /// Pure merge: tag every leg file with its source, dedupe by row key
    /// (conversation legs win over the drive leg: pass drive files last).
    /// Order preserved (first-wins); callers sort via `displayed`.
    public static func merge(
        legs: [(source: UnifiedFileSource, sourceName: String, files: [SharedFile])]
    ) -> [UnifiedFileRow] {
        var seen = Set<String>()
        var out: [UnifiedFileRow] = []
        for leg in legs {
            for file in leg.files {
                let key = UnifiedFileRow.key(for: file)
                guard seen.insert(key).inserted else { continue }
                out.append(UnifiedFileRow(
                    file: file, source: leg.source, sourceName: leg.sourceName))
            }
        }
        return out
    }

    /// Pure source-filter (`.all` passes everything through untouched).
    public static func sourceFiltered(
        _ list: [UnifiedFileRow], by filter: UnifiedFileSourceFilter
    ) -> [UnifiedFileRow] {
        filter == .all ? list : list.filter { filter.matches($0) }
    }

    /// Pure filter-then-sort (backs `displayedRows`). Reuses the
    /// Shared-tab type filter + sort on the wrapped files; the row
    /// order follows the sorted files (keys are unique post-merge).
    public static func displayed(
        _ list: [UnifiedFileRow], sort: SharedFilesSort,
        filter: SharedFilesTypeFilter, sourceFilter: UnifiedFileSourceFilter
    ) -> [UnifiedFileRow] {
        let scoped = sourceFiltered(list, by: sourceFilter)
        let files = SharedFilesStore.displayed(
            scoped.map(\.file), sort: sort, filter: filter)
        let byKey = Dictionary(uniqueKeysWithValues: scoped.map { ($0.id, $0) })
        return files.compactMap { byKey[UnifiedFileRow.key(for: $0)] }
    }

    /// "2026-09-25T10:00:00Z" → "Sep 25, 2026" (nil when dateless).
    public static func dateLabel(_ file: SharedFile) -> String? {
        guard let date = SharedFilesStore.dateValue(file) else { return nil }
        return Self.shortDate.string(from: date)
    }

    private static let shortDate: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    /// Share payload for one row: the saved local file URL when a copy
    /// exists (service picker uploads/shares bytes), else the SharePoint
    /// web URL (link share). Nil when neither exists.
    public static func shareItems(for row: UnifiedFileRow, savedPath: String?) -> [Any] {
        if let path = savedPath, QuickLookPreview.canPreview(path: path) {
            return [URL(fileURLWithPath: path)]
        }
        if let s = row.file.web_url, let url = URL(string: s) {
            return [url]
        }
        return []
    }

    /// Demo placeholder content for a fabricated save (offline: real
    /// bytes so QuickLook + share work in demo with zero network).
    public static func demoFileContent(for file: SharedFile) -> String {
        "\(file.name)\nDemo copy — \(file.sizeLabel) in the shared library.\n"
    }

    /// Demo save destination: a tmp subdir, never ~/Downloads (demo
    /// fabrications must not litter the owner's real folders). D13:
    /// only the sanitized leaf lands there. Pure.
    public static func demoSaveDestination(filename: String) -> String {
        SaveDestinations.demoDestination(label: "UnifiedFilesDemo", for: filename)
    }

    /// Core-call failure message (nonisolated: TaskGroup legs call it
    /// off the main actor). Same shape as SharedFilesStore.message.
    nonisolated static func message(for error: Error) -> String {
        FriendlyError.message(for: error)
    }

    // MARK: - Load

    /// Rows after the source + type filters + sort (what the list renders).
    public var displayedRows: [UnifiedFileRow] {
        Self.displayed(rows, sort: sort, filter: filter, sourceFilter: sourceFilter)
    }

    /// Upload target: the first chat leg, else the first channel leg
    /// (drive recents are read-only — nowhere to post a reference).
    /// Nil with no conversation legs (upload disabled).
    public var uploadTarget: UnifiedSourceSpec? {
        specs.first { $0.kind == .chat } ?? specs.first { $0.kind == .channel }
    }

    /// Existing saved copy for one row (Save-first flow reads here).
    /// Drops stale entries (user deleted the file behind us).
    public func localPath(for row: UnifiedFileRow) -> String? {
        guard let path = savedPaths[row.id],
              QuickLookPreview.canPreview(path: path)
        else { return nil }
        return path
    }

    /// Load the merged view: every spec's shared list + drive recents,
    /// fanned out concurrently. Partial legs still merge (one chat's
    /// 404 never blanks the surface); all-legs-failed surfaces the
    /// first error. Stale completions are dropped (fast refresh lands
    /// newest). Demo mode stays offline (see `showDemo`).
    public func load(
        chats: [(id: String, name: String)],
        channels: [(id: String, name: String, teamID: String?)],
        limitPerSource: Int32 = 10, recentsLimit: Int32 = 25
    ) {
        let next = chats.map {
            UnifiedSourceSpec(kind: .chat, id: $0.id, name: $0.name)
        } + channels.map {
            UnifiedSourceSpec(kind: .channel, id: $0.id, name: $0.name, teamID: $0.teamID)
        }
        // Launch-r2: the same fan-out already flying is shared, not
        // re-fired — a repeat load with equal specs joins the in-flight
        // one (same data, fewer requests). Different specs supersede it.
        if loadFlight?.specs == next { return }
        specs = next
        isDemo = false
        loadGeneration += 1
        let gen = loadGeneration
        state = .loading
        let list = listFetcher
        let recents = recentsFetcher
        // R12: a source that fails this refresh keeps the rows it had.
        let previous = rows
        let flight = Task {
            await self.runLegs(
                next: next, gen: gen, list: list, recents: recents,
                previous: previous, limitPerSource: limitPerSource,
                recentsLimit: recentsLimit)
        }
        loadFlight = (specs: next, task: flight)

    }

    private func runLegs(
        next: [UnifiedSourceSpec], gen: Int,
        list: @escaping ListFetcher, recents: @escaping RecentsFetcher,
        previous: [UnifiedFileRow],
        limitPerSource: Int32, recentsLimit: Int32
    ) async {
        var legs: [(source: UnifiedFileSource, sourceName: String, files: [SharedFile])] =
            Array(repeating: (source: .chat, sourceName: "", files: []), count: next.count + 1)
        var landed = 0
        var firstError: String?
        await withTaskGroup(of: (Int, [SharedFile]?, String?).self) { group in
            for (i, spec) in next.enumerated() {
                group.addTask {
                    do {
                        let resp = try await Task.blocking {
                            try list(spec.id, spec.teamID, limitPerSource)
                        }.value
                        return (i, resp.files, nil)
                    } catch {
                        return (i, nil, Self.message(for: error))
                    }
                }
            }
            group.addTask {
                do {
                    let resp = try await Task.blocking {
                        try recents(recentsLimit)
                    }.value
                    return (next.count, resp.files, nil)
                } catch {
                    return (next.count, nil, Self.message(for: error))
                }
            }
            for await (i, files, err) in group {
                if let files {
                    landed += 1
                    if i < next.count {
                        let spec = next[i]
                        legs[i] = (spec.kind, spec.name,
                                   files.map { $0.withSource(name: spec.name, id: spec.id) })
                    } else {
                        legs[i] = (.drive, UnifiedFileSource.drive.label, files)
                    }
                } else {
                    if firstError == nil { firstError = err }
                    let kept = i < next.count
                        ? previous.filter { $0.source == next[i].kind && $0.sourceID == next[i].id }
                        : previous.filter { $0.source == .drive }
                    if !kept.isEmpty {
                        legs[i] = i < next.count
                            ? (next[i].kind, next[i].name, kept.map(\.file))
                            : (.drive, UnifiedFileSource.drive.label, kept.map(\.file))
                    }
                }
            }
        }
        guard gen == loadGeneration else { return }
        let merged = Self.merge(legs: legs.filter {
            !($0.sourceName.isEmpty && $0.files.isEmpty)
        })
        rows = merged
        if landed > 0, !merged.isEmpty {
            snapshots?.save(Snapshot(
                specs: next,
                rows: merged.prefix(Self.snapshotRows).map {
                    UnifiedFileRow(file: $0.file.withoutDownloadURL, source: $0.source,
                                   sourceName: $0.sourceName)
                }), key: Self.snapshotKey)
        }
        if landed == 0, let err = firstError {
            // Every source failed: rows kept above stay on screen
            // (R12), the error only shows as the quiet refresh notice.
            state = .error(err)
        } else if !merged.isEmpty {
            state = .loaded
        } else {
            state = .empty
        }
        // Landed (not superseded above): release the shared flight
        // only when it still describes these specs — a newer load
        // owns the slot otherwise.
        if loadFlight?.specs == next { loadFlight = nil }
    }

    /// NOLOAD: last-good snapshot store (nil = memory only / demo).
    public var snapshots: SectionCache?
    static let snapshotKey = "files"
    /// Rows kept on disk (newest first after merge).
    static let snapshotRows = 300

    struct Snapshot: Codable {
        let specs: [UnifiedSourceSpec]
        let rows: [UnifiedFileRow]
    }

    /// Paint the last good merged list before any fetch (Retry /
    /// refresh reuse the cached specs until the live ones land).
    @discardableResult
    public func restoreSnapshot() -> Bool {
        guard rows.isEmpty, let snap = snapshots?.load(Snapshot.self, key: Self.snapshotKey),
              !snap.rows.isEmpty else { return false }
        if specs.isEmpty { specs = snap.specs }
        rows = snap.rows
        state = .loaded
        return true
    }

    /// Demo mode: canned rows offline (no core). Resets specs to the
    /// demo conversations.
    public func showDemo(specs: [UnifiedSourceSpec], rows: [UnifiedFileRow]) {
        self.specs = specs
        self.rows = rows
        isDemo = true
        // A demo switch is a context switch: in-flight link tasks from
        // the live listing complete silently (no late copy).
        loadGeneration += 1
        state = rows.isEmpty ? .empty : .loaded
    }

    /// Stamp the conversation a file was shared in (core-b) from the
    /// loaded rows: same drive-scoped key, chat/channel legs only. Files
    /// that already name a source, or that the index lacks, pass through.
    public func resolveSource(_ file: SharedFile) -> SharedFile {
        Self.resolveSource(file, rows: rows)
    }

    /// Pure form of `resolveSource(_:)`.
    public nonisolated static func resolveSource(_ file: SharedFile, rows: [UnifiedFileRow]) -> SharedFile {
        guard file.source_name == nil else { return file }
        let key = UnifiedFileRow.key(for: file)
        guard let hit = rows.first(where: { $0.id == key && $0.source != .drive }),
              let name = hit.file.source_name
        else { return file }
        return file.withSource(name: name, id: hit.file.source_id)
    }

    /// Fire-and-forget reload with the current specs.
    public func refresh(limitPerSource: Int32 = 10, recentsLimit: Int32 = 25) {
        guard !isDemo else { return }
        load(
            chats: specs.filter { $0.kind == .chat }.map { ($0.id, $0.name) },
            channels: specs.filter { $0.kind == .channel }.map { ($0.id, $0.name, $0.teamID) },
            limitPerSource: limitPerSource, recentsLimit: recentsLimit)
    }

    // MARK: - Row actions (Save-first: download → preview/share)

    /// Open the SharePoint page in the browser. No-op without a web_url.
    /// Returns the URL opened, if any (test seam).
    @discardableResult
    public func open(_ row: UnifiedFileRow) -> URL? {
        guard let s = row.file.web_url, let url = URL(string: s) else { return nil }
        _ = openURLFn(url)
        return url
    }

    /// Quick save to ~/Downloads/<name>, then run `after` (preview/share
    /// continuations). The view prefers `saveAs` (Save panel defaulting
    /// there). Demo mode fabricates a placeholder file offline. Live
    /// quick saves claim the name exclusively first (D13: no overwrite,
    /// no TOCTOU); a failed download removes the empty claim.
    public func save(_ row: UnifiedFileRow, after: ((UnifiedFileRow) -> Void)? = nil) {
        if isDemo {
            saveAs(row, to: SharedFilesStore.downloadDestination(filename: row.file.name), after: after)
            return
        }
        // F2: no drive means the browser fallback — no claim to reserve.
        guard row.file.drive_id != nil else {
            download(row, to: "", claim: nil, after: after)
            return
        }
        // F2: join a live flight before reserving another name: a
        // duplicate save must not leave an empty file behind.
        if savingIDs.contains(row.id) {
            if let after { pendingAfter[row.id, default: []].append(after) }
            return
        }
        guard let claim = SaveDestinations.reserve(
            dir: UserFolders.downloads(), leaf: row.file.name)
        else {
            state = .error(Self.message(for: CoreCallError.failed("Couldn't reserve a save destination.")))
            return
        }
        download(row, to: claim.url.path, claim: claim, after: after)
    }

    /// Save to an explicit destination (the Save panel's pick). Needs
    /// drive_id; without it falls back to opening the pre-signed
    /// download_url in the browser (dest unused, no continuation).
    /// D13: the explicit pick is honored verbatim (user-approved
    /// destinations are never sanitized, relocated, or reserved).
    public func saveAs(
        _ row: UnifiedFileRow, to dest: String,
        after: ((UnifiedFileRow) -> Void)? = nil
    ) {
        if isDemo {
            // Fabricated bytes land in tmp (never ~/Downloads); the
            // passed dest is ignored so demo previews stay hermetic.
            let demoDest = Self.demoSaveDestination(filename: row.file.name)
            let content = Self.demoFileContent(for: row.file)
            try? content.write(toFile: demoDest, atomically: true, encoding: .utf8)
            if QuickLookPreview.canPreview(path: demoDest) {
                savedPaths[row.id] = demoDest
            }
            after?(row)
            return
        }
        download(row, to: dest, claim: nil, after: after)
    }

    /// Continuations joined onto a live flight (Preview/Share/save
    /// while the row already saves): one flight owns every `after`, so
    /// no continuation sticks on success, failure or cancellation.
    private var pendingAfter: [String: [(UnifiedFileRow) -> Void]] = [:]

    /// Run every continuation joined onto a finished flight, then forget
    /// them. Callers re-resolve local state, so a failure clears flags
    /// without acting on missing bytes.
    private func drainAfter(_ id: String, _ row: UnifiedFileRow) {
        let list = pendingAfter.removeValue(forKey: id) ?? []
        for after in list { after(row) }
    }

    /// Shared drive-download leg. `claim` is the exclusively reserved
    /// name (quick save): the flight holds its handle open until it
    /// lands (F3), and a failed download removes the empty claim.
    private func download(
        _ row: UnifiedFileRow, to dest: String, claim: (url: URL, handle: FileHandle)?,
        after: ((UnifiedFileRow) -> Void)?
    ) {
        guard let drive = row.file.drive_id else {
            if let s = row.file.download_url, let url = URL(string: s) {
                _ = openURLFn(url)
            }
            return
        }
        if savingIDs.contains(row.id) {
            // F2: join the live flight (Preview/Share/save race the
            // same row): no second claim, no stuck flags.
            if let after { pendingAfter[row.id, default: []].append(after) }
            return
        }
        savingIDs.insert(row.id)
        if let after { pendingAfter[row.id, default: []].append(after) }
        // F3: the claim handle stays open for the flight (it closes
        // when the flight releases it) instead of dropping at once.
        if let claim { heldClaimHandles[row.id] = claim.handle }
        let fetcher = downloadFetcher
        let file = row.file
        let rowID = row.id
        let account = accountID
        Task {
            defer {
                savingIDs.remove(rowID)
                heldClaimHandles.removeValue(forKey: rowID)
            }
            do {
                let resp = try await Task.blocking {
                    try fetcher(drive, file.id, dest)
                }.value
                // F2: a cancelled flight cleans up like a failure. A
                // switch mid-flight drops the completion silently: the
                // bytes stay (reconciled), flags clear, nothing paints
                // the new account's view.
                guard !Task.isCancelled, account == self.accountID else {
                    if let claim { SaveDestinations.reconcileClaim(claim.url, returnedPath: resp.path) }
                    pendingAfter.removeValue(forKey: rowID)
                    pendingPreview.remove(rowID)
                    pendingShare.remove(rowID)
                    return
                }
                if let claim { SaveDestinations.reconcileClaim(claim.url, returnedPath: resp.path) }
                savedPaths[rowID] = resp.path
                drainAfter(rowID, row)
            } catch {
                if let claim { try? FileManager.default.removeItem(at: claim.url) }
                guard account == self.accountID else {
                    pendingAfter.removeValue(forKey: rowID)
                    pendingPreview.remove(rowID)
                    pendingShare.remove(rowID)
                    return
                }
                state = .error(Self.message(for: error))
                drainAfter(rowID, row)
            }
        }
    }

    /// QuickLook preview, save-first: an existing local copy opens at
    /// once; otherwise the row saves to ~/Downloads and the panel opens
    /// when the bytes land. Remote-only rows (no drive_id) open in the
    /// browser instead (no bytes, no panel).
    public func preview(_ row: UnifiedFileRow) {
        if let local = localPath(for: row) {
            previewFn(local)
            return
        }
        guard row.file.drive_id != nil || isDemo else {
            save(row) // browser fallback for the pre-signed URL
            return
        }
        // F2: join, don't duplicate — a second Preview while one is in
        // flight waits on the same flight instead of opening twice.
        guard !pendingPreview.contains(row.id) else { return }
        pendingPreview.insert(row.id)
        save(row) { [weak self] done in
            guard let self, pendingPreview.remove(done.id) != nil else { return }
            if let local = localPath(for: done) { previewFn(local) }
        }
    }

    /// Share sheet, save-first: an existing local copy shares bytes
    /// (upload-capable services); otherwise the row saves first and the
    /// picker opens when the bytes land. With no local copy and no
    /// web_url there is nothing to share (guarded no-op).
    public func share(_ row: UnifiedFileRow) {
        let items = Self.shareItems(for: row, savedPath: localPath(for: row))
        if !items.isEmpty, localPath(for: row) != nil || row.file.drive_id == nil {
            shareFn(items)
            return
        }
        guard row.file.drive_id != nil || isDemo else { return }
        // F2: join, don't duplicate — a second Share while one is in
        // flight waits on the same flight instead of sheeting twice.
        guard !pendingShare.contains(row.id) else { return }
        pendingShare.insert(row.id)
        save(row) { [weak self] done in
            guard let self, pendingShare.remove(done.id) != nil else { return }
            let items = Self.shareItems(for: done, savedPath: localPath(for: done))
            if !items.isEmpty { shareFn(items) }
        }
    }

    /// Cached sharing link for one row + scope (createLink result).
    /// Nil until linked for that scope. The row's own share_url is
    /// deliberately NOT a fallback: it carries no scope, so reusing
    /// it would copy a broader link than asked for.
    public func link(for row: UnifiedFileRow, scope: String = "organization") -> String? {
        guard let drive = row.file.drive_id else { return nil }
        let key = SharedFileLink.cacheKey(account: accountID, drive: drive, item: row.file.id, scope: scope)
        return links[key]
    }

    /// Key for one row's link request (account + drive + item +
    /// permission + scope). Rows without a drive_id have no link.
    private func linkKey(for row: UnifiedFileRow, scope: String) -> String? {
        guard let drive = row.file.drive_id else { return nil }
        return SharedFileLink.cacheKey(account: accountID, drive: drive, item: row.file.id, scope: scope)
    }

    /// Create a view-only sharing link via core and copy it to the
    /// pasteboard. Cached links re-copy without refetching. No-op
    /// without a drive_id; demo mode fabricates a stable link.
    public func shareLink(_ row: UnifiedFileRow, scope: String = "organization") {
        let want = SharedFileLink.normalizeScope(scope)
        guard let drive = row.file.drive_id,
              let key = linkKey(for: row, scope: want)
        else { return }
        if let cached = links[key] {
            copyLinkFn(cached)
            return
        }
        if isDemo {
            let demo = SharedFileLink.demoLink(for: row.file.id)
            links[key] = demo
            copyLinkFn(demo)
            return
        }
        guard !linkingIDs.contains(key) else { return }
        linkingIDs.insert(key)
        let fetcher = linkFetcher
        let file = row.file
        let account = accountID
        let gen = loadGeneration
        Task {
            defer { linkingIDs.remove(key) }
            do {
                let resp = try await Task.blocking {
                    try fetcher(drive, file.id, want)
                }.value
                // A late completion after an account/reload switch is
                // dropped silently: no cache write, no pasteboard copy
                // into the new context.
                guard account == self.accountID, gen == self.loadGeneration else { return }
                // Validate a RETURNED scope: a broader link than asked
                // for is never cached/copied. A missing scope (legacy
                // core/Graph responses without one) is trusted under
                // the requested scope — cross-scope safety comes from
                // the cache key, not the label.
                if let got = resp.scope.map(SharedFileLink.normalizeScope), got != want {
                    throw CoreCallError.failed("files_link: scope mismatch (asked \(want))")
                }
                links[key] = resp.link
                copyLinkFn(resp.link)
            } catch {
                state = .error(Self.message(for: error))
            }
        }
    }

    /// Copy Link for several rows (Files multi-select): one pasteboard
    /// write, the links in row order joined by newlines. Cached (and
    /// demo) links are reused; the rest are created one after another.
    /// A row whose link fails is left out and the failure shows as for a
    /// single Copy Link. Rows without a drive_id are skipped; one row
    /// goes through `shareLink`.
    public func shareLinks(_ rows: [UnifiedFileRow], scope: String = "organization") {
        let want = SharedFileLink.normalizeScope(scope)
        let rows = rows.filter { $0.file.drive_id != nil }
        guard rows.count > 1 else {
            if let row = rows.first { shareLink(row, scope: want) }
            return
        }
        var known: [String: String] = [:]
        var missing: [(row: UnifiedFileRow, key: String)] = []
        for row in rows {
            guard let key = linkKey(for: row, scope: want) else { continue }
            if let cached = links[key] {
                known[row.id] = cached
            } else if isDemo {
                let demo = SharedFileLink.demoLink(for: row.file.id)
                links[key] = demo
                known[row.id] = demo
            } else if !linkingIDs.contains(key) {
                missing.append((row, key))
            }
        }
        guard !missing.isEmpty else {
            copyLinkFn(rows.compactMap { known[$0.id] }.joined(separator: "\n"))
            return
        }
        for (_, key) in missing { linkingIDs.insert(key) }
        let fetcher = linkFetcher
        let found = known
        let account = accountID
        let gen = loadGeneration
        Task {
            var out = found
            var failure: Error?
            for (row, key) in missing {
                let file = row.file
                guard let drive = file.drive_id else { continue }
                do {
                    let resp = try await Task.blocking { try fetcher(drive, file.id, want) }.value
                    guard account == self.accountID, gen == self.loadGeneration else {
                        for (_, k) in missing { linkingIDs.remove(k) }
                        return
                    }
                    if let got = resp.scope.map(SharedFileLink.normalizeScope), got != want {
                        throw CoreCallError.failed("files_link: scope mismatch (asked \(want))")
                    }
                    links[key] = resp.link
                    out[row.id] = resp.link
                } catch {
                    failure = error
                }
                linkingIDs.remove(key)
            }
            // An account/reload switch mid-batch drops the whole copy:
            // a half-old pasteboard must not land in the new context.
            guard account == self.accountID, gen == self.loadGeneration else { return }
            let text = rows.compactMap { out[$0.id] }.joined(separator: "\n")
            if !text.isEmpty { copyLinkFn(text) }
            if let failure { state = .error(Self.message(for: failure)) }
        }
    }

    // MARK: - Upload (targets the first conversation leg)

    /// Multi-upload to the upload target (panel + drops): over-cap
    /// files pre-gate into `gatedUploads`/`uploadError` (the fetcher
    /// never runs for them); the rest upload one at a time and upsert
    /// into the merged rows tagged with the target leg. No-op without
    /// a target. Demo mode fabricates each row locally.
    public func upload(paths: [String]) {
        guard !paths.isEmpty, let target = uploadTarget else { return }
        // D1: bind the destination + owner at enqueue time. Completions
        // below only paint when the store still belongs to them, so an
        // account switch mid-upload cannot move rows onto the new profile.
        let account = accountID
        var ok: [String] = []
        var gated: [(path: String, size: UInt64)] = []
        for path in paths {
            let size = sizeProbe(path) ?? 0
            if ComposeAttachments.isTooLarge(size: size) {
                gated.append((path, size))
            } else {
                ok.append(path)
            }
        }
        gatedUploads = gated.map(\.path)
        if let first = gated.first {
            var msg = ComposeAttachments.capMessage(actual: first.size)
            if gated.count > 1 { msg += " (+\(gated.count - 1) more)" }
            uploadError = msg
        } else {
            uploadError = nil
        }
        guard !ok.isEmpty else { return }
        if isDemo {
            for path in ok {
                let name = (path as NSString).lastPathComponent
                rows.insert(
                    UnifiedFileRow(
                        file: SharedFile(id: "demo-up-\(rows.count + 1)", name: name, size: 1024),
                        source: target.kind, sourceName: target.name,
                        sourceID: target.id),
                    at: 0)
            }
            state = .loaded
            return
        }
        uploading = true
        uploadProgress = nil
        let fetcher = uploadFetcher
        Task {
            // D3: hold the process-wide gauge lease for the whole batch
            // (uploads serialize; the global gauge stays unambiguous).
            // F1: a cancelled wait owns no lease — unwind, release nothing.
            let lease: UploadGate.Lease
            do {
                lease = try await UploadGate.shared.acquire()
            } catch {
                uploading = false
                uploadProgress = nil
                return
            }
            defer {
                uploading = false
                uploadProgress = nil
                UploadGate.shared.release(lease)
            }
            for path in ok {
                do {
                    let resp = try await Task.blocking {
                        try fetcher(target.id, path)
                    }.value
                    // The owner moved on (account switch): drop this
                    // completion rather than painting the new profile.
                    guard account == self.accountID else { continue }
                    rows = Self.upsert(
                        UnifiedFileRow(
                            file: resp.file, source: target.kind,
                            sourceName: target.name, sourceID: target.id),
                        into: rows)
                    state = .loaded
                } catch {
                    guard account == self.accountID else { continue }
                    state = .error(Self.message(for: error))
                }
            }
        }
    }

    // MARK: - Rename / move / copy / delete (drive items)

    /// Rename via core PATCH; the row keeps its leg. Demo renames the
    /// row in memory. No-op without a drive_id or when blank/unchanged.
    public func rename(_ row: UnifiedFileRow, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != row.file.name, !managingIDs.contains(row.id) else { return }
        if isDemo {
            let files = SharedFilesStore.renamed(row.file.id, to: name, in: [row.file])
            if let f = files.first { rows = Self.replacing(row, with: f, in: rows) }
            return
        }
        guard let drive = row.file.drive_id else { return }
        manage(row) { [renameFetcher] in
            try renameFetcher(drive, row.file.id, name).file
        }
    }

    /// Move into a folder on the same drive via core PATCH. The index is
    /// flat (recents + conversation legs), so the row stays listed. Demo
    /// updates the row in memory: modified now, and a drive-leg row's
    /// Location becomes `folderName`.
    public func move(_ row: UnifiedFileRow, toFolder destFolderID: String, folderName: String? = nil) {
        let folder = destFolderID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folder.isEmpty, !managingIDs.contains(row.id) else { return }
        if isDemo {
            let file = SharedFilesStore.demoVariant(of: row.file, id: row.file.id, name: row.file.name,
                                                    modified: SharedFilesStore.nowStamp(), keepSource: true)
            rows = rows.map { r in
                guard r.id == row.id else { return r }
                let place = r.source == .drive ? (folderName ?? r.sourceName) : r.sourceName
                return UnifiedFileRow(file: file, source: r.source, sourceName: place, sourceID: r.sourceID)
            }
            return
        }
        guard let drive = row.file.drive_id else { return }
        manage(row) { [moveFetcher] in
            try moveFetcher(drive, row.file.id, folder).file
        }
    }

    /// Copy into a folder on the same drive (server-side, async). The
    /// copy lands outside the index until the next refresh. Demo adds
    /// the copy in memory: "Name copy.ext", modified now, on the drive
    /// leg with Location `folderName`.
    public func copy(_ row: UnifiedFileRow, toFolder destFolderID: String, folderName: String? = nil) {
        let folder = destFolderID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folder.isEmpty, !managingIDs.contains(row.id) else { return }
        if isDemo {
            let name = SharedFilesStore.copyName(row.file.name, isFolder: row.file.isFolder,
                                                 taken: Set(rows.map(\.file.name)))
            let id = SharedFilesStore.copyID(row.file.id, taken: Set(rows.map(\.file.id)))
            let file = SharedFilesStore.demoVariant(of: row.file, id: id, name: name,
                                                    modified: SharedFilesStore.nowStamp(), keepSource: false)
            rows = Self.upsert(UnifiedFileRow(file: file, source: .drive, sourceName: folderName ?? "OneDrive"),
                               into: rows)
            state = .loaded
            return
        }
        guard let drive = row.file.drive_id else { return }
        manage(row) { [copyFetcher] in
            _ = try copyFetcher(drive, row.file.id, folder, nil)
            return nil
        }
    }

    /// New Folder via core POST at the drive root; the folder row joins
    /// the index on the drive leg. Demo appends the folder in memory.
    /// Live without any drive row no-ops (no anchor drive).
    public func mkdir(_ name: String, folderName: String? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isDemo {
            let taken = Set(rows.map(\.file.id))
            var n = rows.count + 1
            var id = "demo-u-mkdir-\(n)"
            while taken.contains(id) { n += 1; id = "demo-u-mkdir-\(n)" }
            let file = SharedFile(
                id: id, name: trimmed, drive_id: "demo-drive-1",
                modified: SharedFilesStore.nowStamp(), is_folder: true)
            rows = Self.upsert(
                UnifiedFileRow(file: file, source: .drive, sourceName: folderName ?? "OneDrive"),
                into: rows)
            state = .loaded
            return
        }
        guard let drive = rows.first(where: { $0.file.drive_id != nil })?.file.drive_id else { return }
        let fetcher = mkdirFetcher
        let place = folderName ?? "OneDrive"
        Task {
            do {
                let resp = try await Task.blocking { try fetcher(drive, "root", trimmed) }.value
                rows = Self.upsert(
                    UnifiedFileRow(file: resp.file, source: .drive, sourceName: place),
                    into: rows)
                state = .loaded
            } catch {
                state = .error(Self.message(for: error))
            }
        }
    }

    /// Delete via core DELETE. Demo (or a row without a drive item)
    /// drops the row in memory.
    public func delete(_ row: UnifiedFileRow) {
        guard !managingIDs.contains(row.id) else { return }
        guard let drive = row.file.drive_id, !isDemo else {
            rows.removeAll { $0.id == row.id }
            if rows.isEmpty { state = .empty }
            return
        }
        let fetcher = deleteFetcher
        managingIDs.insert(row.id)
        Task {
            defer { managingIDs.remove(row.id) }
            do {
                _ = try await Task.blocking { try fetcher(drive, row.file.id) }.value
                rows.removeAll { $0.id == row.id }
                if rows.isEmpty { state = .empty }
            } catch {
                state = .error(Self.message(for: error))
            }
        }
    }

    /// One core manage call off-main; a returned file replaces the row
    /// in place (same leg), nil leaves the rows untouched.
    private func manage(_ row: UnifiedFileRow, _ call: @escaping @Sendable () throws -> SharedFile?) {
        managingIDs.insert(row.id)
        Task {
            defer { managingIDs.remove(row.id) }
            do {
                if let f = try await Task.blocking(operation: call).value {
                    rows = Self.replacing(row, with: f, in: rows)
                }
            } catch {
                state = .error(Self.message(for: error))
            }
        }
    }

    /// Pure: `row` replaced in place by `file` on the same leg.
    public nonisolated static func replacing(_ row: UnifiedFileRow, with file: SharedFile,
                                             in list: [UnifiedFileRow]) -> [UnifiedFileRow] {
        list.map { r in
            guard r.id == row.id else { return r }
            return UnifiedFileRow(file: file, source: r.source, sourceName: r.sourceName, sourceID: r.sourceID)
        }
    }

    /// Dismiss the over-cap upload banner.
    public func clearUploadError() {
        uploadError = nil
        gatedUploads = []
    }

    /// Pure upsert: same key replaces in place, new key prepends.
    public static func upsert(_ row: UnifiedFileRow, into list: [UnifiedFileRow]) -> [UnifiedFileRow] {
        var out = list
        if let i = out.firstIndex(where: { $0.id == row.id }) {
            out[i] = row
        } else {
            out.insert(row, at: 0)
        }
        return out
    }
}
