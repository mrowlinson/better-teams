// SharedFiles.swift — om-shared lane: Shared tab (chat files via Graph).
//
// Chat files (OneDrive "Microsoft Teams Chat Files" via message attachments)
// and channel files (SharePoint filesFolder) share one list model. Swift
// opens web_url in the browser and saves via core (drive download, Save-as
// panel defaulting to ~/Downloads/<name>); upload posts a reference
// attachment message (<=4 MB one PUT, larger via a resumable session;
// % polls the core gauge; multi-upload pre-gated like the composer).
//
//   let store = SharedFilesStore()
//   store.open(chatID: "19:...")   // list via core (replaces files)
//   store.drill(folder)            // children via core, crumb pushed
//   store.back()                   // cached parent, no refetch
//   store.upload(paths: urls.map(\.path)) // multi-upload, bound queue
//   store.save(file)               // core download to ~/Downloads
//   store.saveAs(file, to: panel.url!.path)
//   store.displayedFiles           // filter + sort applied
// Tests inject mock fetchers (same seam as ChatListViewModel.Fetcher).
import AppKit
import Foundation
import Combine

/// Shared-tab content state.
public enum SharedFilesState: Equatable, Sendable {
    case loading
    case loaded
    case empty
    case error(String)
}

/// One breadcrumb step into a folder (om-iu-foldernav). Root has no crumb.
public struct SharedFolderCrumb: Equatable, Sendable {
    public let driveID: String
    public let itemID: String
    public let name: String

    public init(driveID: String, itemID: String, name: String) {
        self.driveID = driveID
        self.itemID = itemID
        self.name = name
    }

    var key: String { "\(driveID)\n\(itemID)" }
}

/// Shared-tab sort orders (om-iu-rowdepth): name A→Z (case-insensitive),
/// date newest-first, size largest-first. Ties break by id (deterministic).
public enum SharedFilesSort: String, CaseIterable, Sendable {
    case name
    case date
    case size

    public var label: String { rawValue.capitalized }
}

/// Shared-tab type filter chips (om-iu-rowdepth). Mirrors the
/// `SharedFile.iconName` mime/extension mapping; anything outside the four
/// kinds (archives, audio, video, unknown) lands in `.other`.
public enum SharedFilesTypeFilter: String, CaseIterable, Sendable {
    case all
    case docs
    case images
    case sheets
    case slides
    case other

    public var label: String {
        switch self {
        case .all: return "All"
        case .docs: return "Docs"
        case .images: return "Images"
        case .sheets: return "Sheets"
        case .slides: return "Slides"
        case .other: return "Other"
        }
    }

    public func matches(_ file: SharedFile) -> Bool {
        switch self {
        case .all: return true
        case .docs: return Self.kind(of: file) == .docs
        case .images: return Self.kind(of: file) == .images
        case .sheets: return Self.kind(of: file) == .sheets
        case .slides: return Self.kind(of: file) == .slides
        case .other: return Self.kind(of: file) == .other
        }
    }

    private static func kind(of file: SharedFile) -> SharedFilesTypeFilter {
        let m = (file.mime ?? "").lowercased()
        let ext = (file.name as NSString).pathExtension.lowercased()
        if m.hasPrefix("image/")
            || ["png", "jpg", "jpeg", "gif", "heic", "webp"].contains(ext)
        {
            return .images
        }
        // Sheets before text: `text/csv` (and .csv names) are
        // spreadsheets, not documents.
        if m.contains("spreadsheet") || m.contains("sheet")
            || m.contains("excel") || m.contains("csv")
            || ["xls", "xlsx", "numbers", "csv"].contains(ext)
        {
            return .sheets
        }
        if m.hasPrefix("text/") || m == "application/pdf"
            || m.contains("msword") || m.contains("wordprocessingml")
            || m.contains("rtf")
            || ["pdf", "doc", "docx", "pages", "txt", "md", "rtf"].contains(ext)
        {
            return .docs
        }
        if m.contains("presentation") || m.contains("powerpoint")
            || m.contains("keynote")
            || ["ppt", "pptx", "key"].contains(ext)
        {
            return .slides
        }
        return .other
    }
}

/// One queued Shared-tab upload with its destination bound at enqueue
/// time (D1). The upload FFI takes no destination folder, so every item
/// lands in its chat's root: `folderKey` records where the user was (a
/// drilled folder must not show the row), and the completion path only
/// paints the owning view. `key` is the per-enqueue idempotency key.
struct QueuedUpload: Sendable, Equatable {
    let key: String
    let path: String
    let sourceURL: URL
    let chatID: String
    let accountID: String?
    let folderKey: String
}

@MainActor
public final class SharedFilesStore: ObservableObject {
    public typealias ListFetcher = @Sendable (String, Int32) throws -> SharedFilesResponse
    public typealias ChildrenFetcher = @Sendable (String, String, Int32) throws -> SharedFileChildrenResponse
    public typealias UploadFetcher = @Sendable (String, String) throws -> SharedFileUploadResponse
    public typealias DownloadFetcher = @Sendable (String, String, String) throws -> SharedFileDownloadResponse
    public typealias LinkFetcher = @Sendable (String, String, String) throws -> SharedFileLinkResponse
    public typealias RenameFetcher = @Sendable (String, String, String) throws -> SharedFileManageResponse
    public typealias MoveFetcher = @Sendable (String, String, String) throws -> SharedFileManageResponse
    public typealias CopyFetcher = @Sendable (String, String, String, String?) throws -> SharedFileCopyResponse
    public typealias DeleteFetcher = @Sendable (String, String) throws -> SharedFileDeleteResponse
    public typealias MkdirFetcher = @Sendable (String, String, String) throws -> SharedFileManageResponse
    public typealias ProgressFetcher = @Sendable () throws -> UploadProgressResponse
    /// (conversation id, message id) → the files that message shares.
    public typealias MessageFilesFetcher = @Sendable (String, String) throws -> SharedFilesResponse
    public typealias OpenURLFn = @Sendable (URL) -> Bool
    public typealias CopyLinkFn = @Sendable (String) -> Void
    /// File-size probe (bytes), nil when unreadable (stages as 0 B).
    /// Same seam as the composer (om-iu-rowdepth pre-gate).
    public typealias SizeProbe = ComposeAttachmentsStore.SizeProbe

    @Published public private(set) var files: [SharedFile] = []
    @Published public private(set) var state: SharedFilesState = .loading
    @Published public private(set) var uploading = false
    /// 0...1 while an upload streams (nil when idle/unknown; spinner stays).
    @Published public private(set) var uploadProgress: Double?
    @Published public private(set) var savingIDs: Set<String> = []
    @Published public private(set) var linkingIDs: Set<String> = []
    /// Sharing-link cache, keyed by `SharedFileLink.cacheKey`
    /// (account + drive + item + permission + scope) — never the bare
    /// file id, so a cached link cannot leak across scopes/accounts.
    @Published public private(set) var links: [String: String] = [:]
    @Published public private(set) var savedPath: String?
    /// Breadcrumb path from root (empty = root). Drives view crumbs + back.
    @Published public private(set) var crumbs: [SharedFolderCrumb] = []
    @Published public private(set) var managingIDs: Set<String> = []
    /// D3: the Shared tab no longer pre-gates (core resumable-uploads
    /// over-cap files itself). Always empty; retained for API compat.
    @Published public private(set) var gatedUploads: [String] = []
    /// D3: always nil (see `gatedUploads`); retained for API compat.
    @Published public private(set) var uploadError: String?
    /// Confirmed deletions as composite `chatID + "\n" + fileID` keys
    /// (FilePopOutStore.key): a failed read returns no rows, which is
    /// "not on this page" — only these keys are known-deleted. The
    /// host forwards them to FilePopOutStore.confirmDeleted. Cleared
    /// on open() (a new browse session starts with no deletions).
    @Published public private(set) var confirmedDeletedKeys: Set<String> = []
    /// Sort + type filter (bound to the toolbar controls).
    @Published public var sort: SharedFilesSort = .date
    @Published public var filter: SharedFilesTypeFilter = .all
    /// Drop queue (om-iu-dropquick): multi-file drops upload one at a
    /// time, in drop order; the picker path enqueues a single path.
    /// D1: bound items, never bare paths (see `QueuedUpload`).
    private var uploadQueue: [QueuedUpload] = []
    /// Item currently in flight (dedupe window: enqueue skips it too).
    private var inFlight: QueuedUpload?
    /// Rows uploaded since the last open(), per chat: a slower list
    /// refresh must not drop them, and one chat's rows must never
    /// surface in another chat's list (D1).
    private var uploadedSinceOpen: [String: [SharedFile]] = [:]
    public private(set) var chatID: String?
    /// Owning account profile id (D1: bound into every queue item at
    /// enqueue; completions for another account never paint this view).
    /// Also scopes the sharing-link cache (S11): a change drops cached
    /// links and in-flight link tasks complete silently.
    /// Set by the app next to `open(chatID:)`; nil in tests/demo.
    public var accountID: String? {
        didSet {
            if accountID != oldValue {
                links = [:]
                linkingIDs = []
            }
        }
    }
    public private(set) var isDemo = false
    /// Account-bound transport (P2-B07): every blocking core call runs
    /// inside this runner under its initiation-time account, so a switch
    /// mid-upload cannot move the bytes onto the incoming profile.
    /// Default is fail-closed (an explicit account with no binder throws
    /// instead of running on whatever profile happens to be active); the
    /// app injects the gate runner next to `conv.coreRunner`.
    public var coreRunner: any AccountCoreRunner = DirectAccountCoreRunner()

    /// True at the chat root list (no drill-in). View re-renders via crumbs.
    public var isRoot: Bool { crumbs.isEmpty }

    private let listFetcher: ListFetcher
    private let childrenFetcher: ChildrenFetcher
    private let uploadFetcher: UploadFetcher
    private let downloadFetcher: DownloadFetcher
    private let linkFetcher: LinkFetcher
    private let renameFetcher: RenameFetcher
    private let moveFetcher: MoveFetcher
    private let copyFetcher: CopyFetcher
    private let deleteFetcher: DeleteFetcher
    private let mkdirFetcher: MkdirFetcher
    private let progressFetcher: ProgressFetcher
    private let messageFilesFetcher: MessageFilesFetcher
    private let openURLFn: OpenURLFn
    /// Per-folder list cache: rootKey + crumb keys. Back/crumb jumps read
    /// here (no refetch); refresh() bypasses for the current level only.
    private var cache: [String: [SharedFile]] = [:]
    /// Per-chat root cache (om-fix-tabs): reopening a chat shows its rows
    /// instantly, then refreshes behind (tab switch never waits).
    /// F4: LRU-capped (oldest insertion first, the visible chat exempt)
    /// so a long tab-switching session cannot grow it without bound.
    private var chatCache: [String: [SharedFile]] = [:]
    /// Insertion order for `chatCache` (front = oldest). Touched on every
    /// write so eviction drops the stalest closed chat first.
    private var chatCacheOrder: [String] = []
    /// Most root lists a chat keeps cached (F4).
    public static let maxChatCacheEntries = 10
    private static let rootKey = "root"
    private var currentKey: String { crumbs.last?.key ?? Self.rootKey }
    private let copyLinkFn: CopyLinkFn
    private let sizeProbe: SizeProbe
    private var openGeneration = 0

    /// Default URL opener. No-op (returns false) under XCTest so tests never
    /// launch the owner's real browser; NSWorkspace.shared.open in production.
    /// Public: Swift requires default-argument callees of a public init to be public.
    public nonisolated static let defaultOpenURL: OpenURLFn = { url in
        if NSClassFromString("XCTestCase") != nil { return false }
        return TeamsLinkRouter.open(url)
    }

    /// Default link copier. No-op under XCTest so tests never touch the
    /// live pasteboard; tests inject a capturing closure instead.
    public nonisolated static let defaultCopyLink: CopyLinkFn = { text in
        if NSClassFromString("XCTestCase") != nil { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// A11: the demo dependency bundle. Every network fetcher fails
    /// closed (demo flows return before reaching them, via the isDemo
    /// guards), so a demo instance is offline by construction — no
    /// live fallback can fire from it.
    public struct DemoOffline: Error, Equatable {}

    public static func demo() -> SharedFilesStore {
        SharedFilesStore(
            list: { _, _ in throw DemoOffline() },
            children: { _, _, _ in throw DemoOffline() },
            upload: { _, _ in throw DemoOffline() },
            download: { _, _, _ in throw DemoOffline() },
            link: { _, _, _ in throw DemoOffline() },
            rename: { _, _, _ in throw DemoOffline() },
            move: { _, _, _ in throw DemoOffline() },
            copy: { _, _, _, _ in throw DemoOffline() },
            delete: { _, _ in throw DemoOffline() },
            mkdir: { _, _, _ in throw DemoOffline() },
            progress: { throw DemoOffline() },
            messageFiles: { _, _ in throw DemoOffline() })
    }

    public nonisolated init(
        list: @escaping ListFetcher = {
            try RustCore.sharedFiles(chatID: $0, limit: $1, includeFolders: true)
        },
        children: @escaping ChildrenFetcher = {
            try RustCore.sharedChildren(driveID: $0, itemID: $1, limit: $2)
        },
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
        progress: @escaping ProgressFetcher = { try RustCore.sharedUploadProgress() },
        messageFiles: @escaping MessageFilesFetcher = {
            try RustCore.messageFiles(chatID: $0, messageID: $1)
        },
        openURL: @escaping OpenURLFn = SharedFilesStore.defaultOpenURL,
        copyLink: @escaping CopyLinkFn = SharedFilesStore.defaultCopyLink,
        sizeProbe: @escaping SizeProbe = ComposeAttachmentsStore.defaultSizeProbe
    ) {
        self.listFetcher = list
        self.childrenFetcher = children
        self.uploadFetcher = upload
        self.downloadFetcher = download
        self.linkFetcher = link
        self.renameFetcher = rename
        self.moveFetcher = move
        self.copyFetcher = copy
        self.deleteFetcher = delete
        self.mkdirFetcher = mkdir
        self.progressFetcher = progress
        self.messageFilesFetcher = messageFiles
        self.openURLFn = openURL
        self.copyLinkFn = copyLink
        self.sizeProbe = sizeProbe
    }

    /// Files after the type filter + sort (what the list renders).
    public var displayedFiles: [SharedFile] {
        Self.displayed(files, sort: sort, filter: filter)
    }

    /// Open a chat/channel: fetch the shared list via core, replace files.
    /// Resets crumbs + cache. Stale completions are dropped (fast
    /// chat-switching lands newest). Cache hit: rows show instantly and
    /// the fetch refreshes behind (no spinner flash, no blank).
    /// d1-accounts (A4): drop the browse session (open chat, folder
    /// crumbs, per-chat caches) and invalidate in-flight list loads.
    /// `chatCache` is keyed by chat ID alone, so without this a chat
    /// the new account also belongs to paints the old account's rows.
    /// The upload queue is A1's territory and is untouched.
    public func resetForAccount() {
        openGeneration += 1
        chatID = nil
        files = []
        cache.removeAll()
        chatCache.removeAll()
        crumbs = []
        managingIDs = []
        confirmedDeletedKeys = []
        // P2-B07: unstarted uploads belong to the outgoing account — they
        // must never run as the incoming one. (The in-flight item finishes
        // under its bound account via coreRunner; its completion lands only
        // when this view still owns that account.)
        uploadQueue.removeAll { $0.accountID != accountID }
        // Pending race-net rows for other accounts stay with their owner.
        let mine = Self.pendingKey(account: accountID, chat: "")
        uploadedSinceOpen = uploadedSinceOpen.filter { $0.key.hasPrefix(mine) }
        // Account-owned caches: links (also re-scoped on accountID change),
        // attachment lookups, and transient action state.
        links = [:]
        linkingIDs = []
        attachmentFiles = []
        attachmentsChatID = nil
        lookedUp = []
        savedPath = nil
        uploadError = nil
    }

    /// Race-net key: pending rows belong to one (account, chat) pair — a
    /// chat id alone can legitimately recur under another account (P2-B07).
    private static func pendingKey(account: String?, chat: String) -> String {
        "\(account ?? "")\n\(chat)"
    }

    public func open(chatID: String, limit: Int32 = 20) {
        stashRoot()
        self.chatID = chatID
        crumbs = []
        cache = [:]
        isDemo = false
        savedPath = nil
        confirmedDeletedKeys = []
        openGeneration += 1
        // D1: other chats' rows stay queued for their own open().
        // P2-B07: keyed by (account, chat) — another account's rows for
        // the same chat id never merge into this view.
        let pendingKey = Self.pendingKey(account: accountID, chat: chatID)
        let pendingRows = uploadedSinceOpen[pendingKey] ?? []
        let gen = openGeneration
        if let hit = chatCache[chatID] {
            cache[Self.rootKey] = hit
            files = hit
            state = hit.isEmpty ? .empty : .loaded
        } else {
            files = []
            state = .loading
        }
        Task {
            let fetcher = listFetcher
            do {
                let resp = try await Task.blocking { try fetcher(chatID, limit) }.value
                guard gen == openGeneration else { return }
                // D1: consume only this chat's race-net rows (completed
                // while this fetch was in flight); atomic on the main
                // actor, so a completion landing just before this line is
                // merged, never dropped.
                var raceNet = uploadedSinceOpen[pendingKey] ?? []
                if !pendingRows.isEmpty {
                    raceNet = pendingRows + raceNet.filter { r in
                        !pendingRows.contains { $0.id == r.id }
                    }
                }
                uploadedSinceOpen[pendingKey] = nil
                let merged = raceNet.reversed().reduce(resp.files) { list, f in
                    list.contains { $0.id == f.id } ? list : Self.upsert(f, into: list)
                }
                cache[Self.rootKey] = merged
                setChatCache(chatID: chatID, files: merged)
                files = merged
                state = merged.isEmpty ? .empty : .loaded
            } catch {
                guard gen == openGeneration else { return }
                // Background-refresh failure keeps cached rows on screen;
                // the error only blanks when data is truly absent.
                if files.isEmpty {
                    state = .error(Self.message(for: error))
                }
            }
        }
    }

    /// Stash the outgoing chat's root list for instant revisit. Live rows
    /// win at root (manage ops mutate `files`, not the folder cache).
    private func stashRoot() {
        guard let old = chatID else { return }
        if isRoot {
            setChatCache(chatID: old, files: files)
        } else if let root = cache[Self.rootKey] {
            setChatCache(chatID: old, files: root)
        }
    }

    /// Write one chat's root list, then trim the LRU: oldest chats go
    /// first, the currently visible chat is never evicted (it repaints
    /// from here on the next refresh).
    private func setChatCache(chatID: String, files: [SharedFile]) {
        chatCache[chatID] = files
        chatCacheOrder.removeAll { $0 == chatID }
        chatCacheOrder.append(chatID)
        while chatCache.count > Self.maxChatCacheEntries {
            guard let victim = chatCacheOrder.first(where: { $0 != self.chatID })
                ?? chatCacheOrder.first(where: { $0 != chatID })
            else { break }
            chatCache.removeValue(forKey: victim)
            chatCacheOrder.removeAll { $0 == victim }
        }
    }

    /// Fire-and-forget reload of the CURRENT level (root list or folder
    /// children). Bypasses the cache for this level only.
    public func refresh(limit: Int32 = 20, childrenLimit: Int32 = 50) {
        guard let id = chatID else { return }
        // A11: demo refresh re-presents the seeded cache — it never
        // calls open() (which flips isDemo off) or a live fetcher.
        if isDemo {
            let key = crumbs.last?.key ?? Self.rootKey
            if let hit = cache[key] {
                files = hit
                state = hit.isEmpty ? .empty : .loaded
            } else {
                state = files.isEmpty ? .empty : .loaded
            }
            return
        }
        if let crumb = crumbs.last {
            fetchChildren(crumb, limit: childrenLimit)
        } else {
            open(chatID: id, limit: limit)
        }
    }

    /// Drill into a folder row: push crumb, show cached kids or fetch.
    /// No-op for plain files and folders without drive_id (I5 edge: rare
    /// chat-path item, shown as file). Demo mode stays offline (empty).
    public func drill(_ file: SharedFile, limit: Int32 = 50) {
        guard file.isFolder, let drive = file.drive_id else { return }
        let crumb = SharedFolderCrumb(driveID: drive, itemID: file.id, name: file.name)
        crumbs.append(crumb)
        if let hit = cache[crumb.key] {
            files = hit
            state = hit.isEmpty ? .empty : .loaded
            return
        }
        if isDemo {
            files = []
            cache[crumb.key] = []
            state = .empty
            return
        }
        fetchChildren(crumb, limit: limit)
    }

    /// Up one level (no refetch: parents stay cached). No-op at root.
    public func back() {
        guard !crumbs.isEmpty else { return }
        crumbs.removeLast()
        showCurrent()
    }

    /// Breadcrumb jump to depth d (0 = root). No-op unless d < depth.
    public func goTo(depth: Int) {
        let d = max(0, depth)
        guard d < crumbs.count else { return }
        crumbs.removeLast(crumbs.count - d)
        showCurrent()
    }

    public func goToRoot() {
        goTo(depth: 0)
    }

    /// Display the cached list for the current level (back/crumb jumps).
    private func showCurrent() {
        if let hit = cache[currentKey] {
            files = hit
            state = hit.isEmpty ? .empty : .loaded
        } else {
            refresh()
        }
    }

    /// Fetch one folder's children via core (I5 FFI). Late completions
    /// still cache, but only display when still on that folder.
    private func fetchChildren(_ crumb: SharedFolderCrumb, limit: Int32) {
        // A11: demo folders stay offline (mirrors drill's demo path) —
        // a refresh on a demo folder must not reach the live fetcher.
        guard !isDemo else {
            cache[crumb.key] = []
            if crumbs.last == crumb {
                files = []
                state = .empty
            }
            return
        }
        state = .loading
        savedPath = nil
        openGeneration += 1
        let gen = openGeneration
        Task {
            let fetcher = childrenFetcher
            do {
                let resp = try await Task.blocking {
                    try fetcher(crumb.driveID, crumb.itemID, limit)
                }.value
                guard gen == openGeneration else { return }
                cache[crumb.key] = resp.files
                if crumbs.last == crumb {
                    files = resp.files
                    state = resp.files.isEmpty ? .empty : .loaded
                }
            } catch {
                guard gen == openGeneration else { return }
                if crumbs.last == crumb {
                    state = .error(Self.message(for: error))
                }
            }
        }
    }

    // MARK: - Attachment lookup (timeline file chips)

    /// Files found by message (`resolveAttachments`) for
    /// `attachmentsChatID`: attachments the Shared list's first page
    /// does not reach. Timeline chips resolve against these too.
    @Published public private(set) var attachmentFiles: [SharedFile] = []
    public private(set) var attachmentsChatID: String?
    /// Messages already looked up for `attachmentsChatID` (one request
    /// each, success or failure).
    private var lookedUp: Set<String> = []
    /// Lookups per conversation (a long history never fans out).
    public static let maxAttachmentLookups = 50
    /// F4: `attachmentFiles` (above) is bounded independently of the
    /// lookup count — a chat whose messages each share many files stays
    /// capped in both rows and bytes (oldest lookups shed first).
    public static let maxAttachmentFiles = 200
    public static let maxAttachmentBytes: UInt64 = 4 * 1024 * 1024

    /// Look up the files one message shares when its attachment refs
    /// miss the loaded Shared list. One request per message per
    /// conversation, capped; demo never looks up (its lists are whole).
    /// Found files land in `attachmentFiles` (a failure is silent: the
    /// chip stays text, as before).
    public func resolveAttachments(chatID: String, messageID: String) {
        guard !isDemo, !chatID.isEmpty, !messageID.isEmpty else { return }
        if attachmentsChatID != chatID {
            attachmentsChatID = chatID
            attachmentFiles = []
            lookedUp = []
        }
        guard lookedUp.count < Self.maxAttachmentLookups, lookedUp.insert(messageID).inserted else { return }
        let fetcher = messageFilesFetcher
        let runner = coreRunner
        let account = accountID
        Task {
            guard let resp = try? await Task.blocking(operation: {
                try runner.run(
                    { try fetcher(chatID, messageID) }, accountID: account)
            }).value,
                  account == self.accountID, attachmentsChatID == chatID
            else { return }
            let known = Set(attachmentFiles.map(\.id))
            let fresh = resp.files.filter { !known.contains($0.id) }
            if !fresh.isEmpty {
                attachmentFiles += fresh
                trimAttachments()
            }
        }
    }

    /// True when `messageID` was already looked up for `chatID`.
    public func hasLookedUp(chatID: String, messageID: String) -> Bool {
        attachmentsChatID == chatID && lookedUp.contains(messageID)
    }

    /// F4: shed oldest attachment rows past the count/byte caps.
    private func trimAttachments() {
        while attachmentFiles.count > Self.maxAttachmentFiles
            || attachmentFiles.reduce(0, { $0 + $1.size }) > Self.maxAttachmentBytes
        {
            guard !attachmentFiles.isEmpty else { break }
            attachmentFiles.removeFirst()
        }
    }

    /// F4: cached root-list count (tests).
    func chatCacheCount() -> Int { chatCache.count }
    /// F4: is this chat's root list cached (tests).
    func chatCacheContains(_ chatID: String) -> Bool { chatCache[chatID] != nil }
    /// F4: cached attachment rows + bytes (tests).
    func attachmentUsage() -> (count: Int, bytes: UInt64) {
        (attachmentFiles.count, attachmentFiles.reduce(0, { $0 + $1.size }))
    }

    /// Demo mode: canned files offline (no core). Resets nav, seeds cache.
    public func showDemo(chatID: String, files: [SharedFile]) {
        stashRoot()
        self.chatID = chatID
        crumbs = []
        cache = [Self.rootKey: files]
        setChatCache(chatID: chatID, files: files)
        self.files = files
        isDemo = true
        state = files.isEmpty ? .empty : .loaded
    }

    /// Upload one local file (single-file convenience over `upload(paths:)`).
    public func upload(path: String) {
        upload(paths: [path])
    }

    /// Multi-upload (om-iu-dropquick queue): enqueue every path in pick
    /// order — core routes over-cap files through a resumable session
    /// itself (D3: no Shared-tab pre-gate; `gatedUploads`/`uploadError`
    /// stay empty, retained for API compat). D1: each item binds
    /// account, chat and the level the user was viewing at enqueue
    /// time; uploads run one at a time via `drainUploadQueue`
    /// (re-entrant: drops arriving mid-upload wait their turn) and each
    /// result paints the owning view only. Failures mark `state` (when
    /// the owning view is live) but don't stop later files. Demo mode
    /// fabricates each row locally.
    public func upload(paths: [String]) {
        guard !paths.isEmpty, let id = chatID else { return }
        if isDemo {
            for path in paths {
                let name = (path as NSString).lastPathComponent
                files.insert(
                    SharedFile(id: "demo-up-\(files.count + 1)", name: name, size: 1024),
                    at: 0)
            }
            cache[currentKey] = files
            state = .loaded
            return
        }
        let at = currentKey
        let account = accountID
        for path in paths {
            // Dedupe while queued or in flight (same destination + path):
            // the key makes a re-enqueued pick a new logical upload.
            let duplicate = uploadQueue.contains {
                $0.chatID == id && $0.path == path
            } || inFlight?.chatID == id && inFlight?.path == path
            guard !duplicate else { continue }
            uploadQueue.append(QueuedUpload(
                key: UUID().uuidString, path: path,
                sourceURL: URL(fileURLWithPath: path),
                chatID: id, accountID: account, folderKey: at))
        }
        drainUploadQueue()
    }

    /// Upload the head of the queue, then the rest in order. Re-entrant:
    /// drops arriving mid-upload wait their turn instead of dropping.
    /// Holds the process-wide `UploadGate` (D3: the core gauge is
    /// global, so concurrent uploads would read each other's numbers);
    /// the `%` polls while the lease is held. D1: the fetch runs with
    /// the item's bound destination and the result paints the owning
    /// view only — navigating away mid-upload can no longer move rows.
    private func drainUploadQueue() {
        guard !uploading, !uploadQueue.isEmpty else { return }
        uploading = true
        uploadProgress = nil
        let item = uploadQueue.removeFirst()
        inFlight = item
        Task {
            // F1: a cancelled wait owns no lease, so it must neither
            // upload nor release — unwind without touching the gauge.
            let lease: UploadGate.Lease
            do {
                lease = try await UploadGate.shared.acquire()
            } catch {
                inFlight = nil
                uploading = false
                uploadProgress = nil
                drainUploadQueue()
                return
            }
            let poll = startProgressPoll { [weak self] frac in
                self?.uploadProgress = frac
            }
            defer {
                poll.cancel()
                inFlight = nil
                uploading = false
                uploadProgress = nil
                UploadGate.shared.release(lease)
                drainUploadQueue()
            }
            let fetcher = uploadFetcher
            let runner = coreRunner
            do {
                // P2-B07: the bytes post under the captured account, never
                // the profile that happens to be active when the lease lands.
                let resp = try await Task.blocking {
                    try runner.run(
                        { try fetcher(item.chatID, item.sourceURL.path) },
                        accountID: item.accountID)
                }.value
                guard item.accountID == self.accountID else { return }
                // Race net for this account's in-flight list fetch,
                // recorded only for the owning account (append after the
                // guard — a foreign completion must leave no trace).
                uploadedSinceOpen[
                    Self.pendingKey(account: item.accountID, chat: item.chatID),
                    default: []
                ].append(resp.file)
                if item.chatID == self.chatID, self.isRoot {
                    files = Self.upsert(resp.file, into: files)
                    cache[Self.rootKey] = files
                    setChatCache(chatID: item.chatID, files: files)
                    state = .loaded
                } else if item.chatID == self.chatID {
                    // Drilled in: the FFI lands files in the chat root,
                    // so refresh the root cache, never the folder view.
                    var root = cache[Self.rootKey] ?? chatCache[item.chatID] ?? []
                    root = Self.upsert(resp.file, into: root)
                    cache[Self.rootKey] = root
                    setChatCache(chatID: item.chatID, files: root)
                } else {
                    // Viewing another chat: stash for its next open().
                    var known = chatCache[item.chatID] ?? []
                    known = Self.upsert(resp.file, into: known)
                    setChatCache(chatID: item.chatID, files: known)
                }
            } catch {
                // The banner belongs to the owning view: a failure for a
                // chat the user already left stays out of the new view.
                if item.accountID == self.accountID, item.chatID == self.chatID, self.isRoot {
                    state = .error(Self.message(for: error))
                }
            }
        }
    }

    /// Poll the core gauge every 200 ms until cancelled (upload %).
    /// The closure runs on the main actor; throwers keep the last value.
    /// D3: the cancel flag is re-checked after the blocking fetch, so a
    /// late answer never paints a finished upload's progress.
    func startProgressPoll(onTick: @escaping @MainActor (Double?) -> Void) -> Task<Void, Never> {
        let fetcher = progressFetcher
        return Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { break }
                if let p = try? await Task.blocking(operation: { try fetcher() }).value,
                   !Task.isCancelled
                {
                    onTick(Self.progressFraction(uploaded: p.uploaded, total: p.total))
                }
            }
        }
    }

    /// Clear the (D3: always-empty) upload banner slot.
    public func clearUploadError() {
        uploadError = nil
        gatedUploads = []
    }

    /// Open the SharePoint page in the browser. No-op without a web_url.
    /// Returns the URL opened, if any (test seam).
    @discardableResult
    public func open(_ file: SharedFile) -> URL? {
        guard let url = ExternalOpen.validated(file.web_url) else { return nil }
        _ = openURLFn(url)
        return url
    }

    /// Quick save via core drive download to ~/Downloads/<name>.
    /// The view prefers `saveAs` (NSSavePanel defaulting there). The
    /// name is claimed exclusively first (D13: no overwrite, no TOCTOU).
    public func save(_ file: SharedFile) {
        // Demo never downloads via core (real token, network) or writes
        // into the person's folders (core-b leak sweep).
        guard !isDemo else { return }
        // F2: eligibility (drive fetch or browser fallback) and duplicate
        // flights are decided BEFORE reserving: a rejected save must not
        // leave an empty file behind, and a browser-URL file needs no
        // claim at all.
        guard file.drive_id != nil || ExternalOpen.validated(file.download_url) != nil else { return }
        guard file.drive_id != nil else {
            download(file, to: "", claim: nil, after: nil)
            return
        }
        guard !savingIDs.contains(file.id) else { return }
        guard let claim = SaveDestinations.reserve(
            dir: UserFolders.downloads(), leaf: file.name)
        else {
            state = .error("Couldn't reserve a save destination.")
            return
        }
        download(file, to: claim.url.path, claim: claim, after: nil)
    }

    /// Save via core drive download to an explicit destination (the Save-as
    /// panel's pick). Needs drive_id; without it falls back to opening the
    /// pre-signed download_url in the browser (dest unused). `after` hears
    /// the core download's outcome (saved path, or a failure message);
    /// it is not called for the browser fallback, demo, or a file already
    /// saving. D13: the explicit pick is honored verbatim (user-approved
    /// destinations are never sanitized, relocated, or reserved).
    public func saveAs(_ file: SharedFile, to dest: String,
                       after: ((_ savedPath: String?, _ failure: String?) -> Void)? = nil) {
        // Demo never downloads via core (real token, network) or writes
        // into the person's folders (core-b leak sweep).
        guard !isDemo else { return }
        download(file, to: dest, claim: nil, after: after)
    }

    /// Continuations joined onto a live flight (a second save/saveAs of
    /// the same file): one flight owns every `after`, so a duplicate
    /// never drops its caller's continuation.
    private var pendingAfter: [String: [(String?, String?) -> Void]] = [:]

    /// Open claim handles held for live flights (F3: the exclusive
    /// claim stays open until its flight lands, then closes on release).
    private var heldClaimHandles: [String: FileHandle] = [:]

    /// Run every continuation joined onto a finished flight, then forget
    /// them (success or failure — stuck flags are the F2 defect).
    private func drainAfter(_ id: String, _ result: (String?, String?)) {
        let list = pendingAfter.removeValue(forKey: id) ?? []
        for after in list { after(result.0, result.1) }
    }

    /// Shared drive-download leg. `claim` is the exclusively reserved
    /// name (quick save): the flight holds its handle open until it
    /// lands (F3), and a failed download removes the empty claim so
    /// no zero-byte litter stays behind.
    private func download(_ file: SharedFile, to dest: String, claim: (url: URL, handle: FileHandle)?,
                          after: ((_ savedPath: String?, _ failure: String?) -> Void)?) {
        if let drive = file.drive_id {
            if savingIDs.contains(file.id) {
                // F2: join the live flight instead of reserving another
                // claim the duplicate guard would abandon.
                if let after { pendingAfter[file.id, default: []].append(after) }
                return
            }
            savingIDs.insert(file.id)
            if let after { pendingAfter[file.id, default: []].append(after) }
            // F3: the claim handle stays open for the flight (it closes
            // when the flight releases it) instead of dropping at once.
            if let claim { heldClaimHandles[file.id] = claim.handle }
            let fetcher = downloadFetcher
            let itemID = file.id
            let account = accountID
            Task {
                defer {
                    savingIDs.remove(itemID)
                    heldClaimHandles.removeValue(forKey: itemID)
                }
                do {
                    let resp = try await Task.blocking {
                        try fetcher(drive, itemID, dest)
                    }.value
                    // F2: a cancelled flight cleans up like a failure.
                    // A switch mid-flight drops the completion silently:
                    // the bytes stay (reconciled), nothing paints the
                    // new account's view.
                    guard !Task.isCancelled, account == self.accountID else {
                        if let claim { SaveDestinations.reconcileClaim(claim.url, returnedPath: resp.path) }
                        pendingAfter.removeValue(forKey: itemID)
                        return
                    }
                    if let claim { SaveDestinations.reconcileClaim(claim.url, returnedPath: resp.path) }
                    savedPath = resp.path
                    drainAfter(itemID, (resp.path, nil))
                } catch {
                    if let claim { try? FileManager.default.removeItem(at: claim.url) }
                    let message = Self.message(for: error)
                    guard account == self.accountID else {
                        pendingAfter.removeValue(forKey: itemID)
                        return
                    }
                    state = .error(message)
                    drainAfter(itemID, (nil, message))
                }
            }
        } else if let url = ExternalOpen.validated(file.download_url) {
            _ = openURLFn(url) // browser downloads the pre-signed URL
        }
    }

    /// Cached sharing link for one file + scope (createLink result).
    /// Nil until linked for that scope. The row's own share_url is
    /// deliberately NOT a fallback: it carries no scope, so reusing
    /// it would copy a broader link than asked for.
    public func link(for file: SharedFile, scope: String = "organization") -> String? {
        guard let drive = file.drive_id else { return nil }
        let key = SharedFileLink.cacheKey(account: accountID, drive: drive, item: file.id, scope: scope)
        return links[key]
    }

    /// Create a view-only sharing link via core and copy it to the
    /// pasteboard (injected writer). Cached links re-copy without
    /// refetching (createLink is idempotent server-side anyway).
    /// No-op without a drive_id; demo mode fabricates a stable link.
    public func shareLink(_ file: SharedFile, scope: String = "organization") {
        guard let drive = file.drive_id else { return }
        let want = SharedFileLink.normalizeScope(scope)
        let key = SharedFileLink.cacheKey(account: accountID, drive: drive, item: file.id, scope: want)
        if let cached = links[key] {
            copyLinkFn(cached)
            return
        }
        if isDemo {
            let demo = SharedFileLink.demoLink(for: file.id)
            links[key] = demo
            files = files.map { $0.id == file.id ? $0.withShareURL(demo) : $0 }
            copyLinkFn(demo)
            return
        }
        guard !linkingIDs.contains(key) else { return }
        linkingIDs.insert(key)
        let fetcher = linkFetcher
        let itemID = file.id
        let account = accountID
        let gen = openGeneration
        Task {
            defer { linkingIDs.remove(key) }
            do {
                let resp = try await Task.blocking {
                    try fetcher(drive, itemID, want)
                }.value
                // A late completion after an account/chat switch is
                // dropped silently: no cache write, no row stamp, no
                // pasteboard copy into the new context.
                guard account == self.accountID, gen == self.openGeneration else { return }
                // Validate a RETURNED scope: a broader link than asked
                // for is never cached/copied. A missing scope (legacy
                // core/Graph responses without one) is trusted under
                // the requested scope — cross-scope safety comes from
                // the cache key, not the label.
                if let got = resp.scope.map(SharedFileLink.normalizeScope), got != want {
                    throw CoreCallError.failed("files_link: scope mismatch (asked \(want))")
                }
                links[key] = resp.link
                files = files.map { $0.id == itemID ? $0.withShareURL(resp.link) : $0 }
                copyLinkFn(resp.link)
            } catch {
                state = .error(Self.message(for: error))
            }
        }
    }

    // MARK: - om-i3-manage: rename/move/copy/delete

    /// The context a manage op captured at dispatch: its account, chat,
    /// owning level, folder and browse generation. A completion whose
    /// account, chat or generation moved on is dropped — never patched
    /// into a list it no longer belongs to (stale resurrection via
    /// back(), or a row from another account's identically-id'd chat).
    private struct ManageScope {
        let account: String?
        let chat: String?
        let key: String
        let gen: Int
        /// The open folder at dispatch (nil at a listing root).
        let folder: String?
    }

    private func manageScope() -> ManageScope {
        ManageScope(
            account: accountID, chat: chatID, key: currentKey,
            gen: openGeneration, folder: crumbs.last?.itemID)
    }

    /// True while a manage op's home context is still current.
    private func scopeLive(_ scope: ManageScope) -> Bool {
        scope.account == accountID && scope.chat == chatID
            && scope.gen == openGeneration
    }

    /// Apply a confirmed manage result to its owning level cache (and
    /// the visible list when still on that level). Returns false for
    /// a stale completion (account/chat switched or list reloaded):
    /// callers then touch nothing, not even state.
    @discardableResult
    private func applyManaged(
        _ scope: ManageScope, update: (inout [SharedFile]) -> Void
    ) -> Bool {
        guard scopeLive(scope) else { return false }
        var level = scope.key == currentKey ? files : (cache[scope.key] ?? [])
        update(&level)
        cache[scope.key] = level
        if scope.key == currentKey { files = level }
        return true
    }

    /// Patch the conversation aggregate + revisit snapshot when they
    /// hold the row (rename/delete land there too; a plain `files`
    /// patch would be resurrected from these on back()/revisit).
    /// Updates only touch rows already present — they never prepend
    /// a foreign level's file into the aggregate.
    private func patchAggregates(chat: String?, update: (inout [SharedFile]) -> Void) {
        guard let chat else { return }
        if var root = cache[Self.rootKey] {
            let before = root
            update(&root)
            if root != before { cache[Self.rootKey] = root }
        }
        if var snap = chatCache[chat] {
            let before = snap
            update(&snap)
            if snap != before { chatCache[chat] = snap }
        }
    }

    /// Presence-safe upsert for aggregates: replaces the row in place
    /// when present, leaves the list untouched otherwise (never
    /// prepends a foreign level's file).
    private static func upsertPresent(_ file: SharedFile, into list: [SharedFile]) -> [SharedFile] {
        guard list.contains(where: { $0.id == file.id }) else { return list }
        return upsert(file, into: list)
    }

    /// Rename via core PATCH. Demo mode renames the row locally.
    /// No-op without a drive_id (offline rows) or when blank/unchanged.
    public func rename(_ file: SharedFile, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != file.name, !managingIDs.contains(file.id) else { return }
        if isDemo {
            let scope = manageScope()
            if applyManaged(scope, update: { list in
                list = Self.renamed(file.id, to: name, in: list)
            }) { patchAggregates(chat: scope.chat) { list in
                list = Self.renamed(file.id, to: name, in: list)
            } }
            return
        }
        guard let drive = file.drive_id else { return }
        managingIDs.insert(file.id)
        let fetcher = renameFetcher
        let itemID = file.id
        let scope = manageScope()
        Task {
            defer { managingIDs.remove(itemID) }
            do {
                let resp = try await Task.blocking {
                    try fetcher(drive, itemID, name)
                }.value
                if applyManaged(scope, update: { list in
                    list = Self.upsert(resp.file, into: list)
                }) { patchAggregates(chat: scope.chat) { list in
                    list = Self.upsertPresent(resp.file, into: list)
                } }
            } catch {
                // F4: a stale failure stays out of the new view.
                if scopeLive(scope) { state = .error(Self.message(for: error)) }
            }
        }
    }

    /// Folder id this listing shows (the last crumb; nil at the
    /// listing's root, which is a conversation's files, not a folder).
    public var openFolderID: String? { crumbs.last?.itemID }

    /// Move to another folder (same drive) via core PATCH; the row
    /// leaves the listing unless the destination is the open folder.
    /// Demo mode drops the row in memory the same way.
    public func move(_ file: SharedFile, toFolder destFolderID: String) {
        let folder = destFolderID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folder.isEmpty, !managingIDs.contains(file.id) else { return }
        if isDemo {
            guard folder != openFolderID else { return }
            let scope = manageScope()
            if applyManaged(scope, update: { list in
                list = Self.removed(file.id, from: list)
            }), scope.key == currentKey, files.isEmpty {
                state = .empty
            }
            return
        }
        guard let drive = file.drive_id else { return }
        managingIDs.insert(file.id)
        let fetcher = moveFetcher
        let itemID = file.id
        let scope = manageScope()
        let destKey = "\(drive)\n\(folder)"
        Task {
            defer { managingIDs.remove(itemID) }
            do {
                let resp = try await Task.blocking {
                    try fetcher(drive, itemID, folder)
                }.value
                if folder == scope.folder {
                    if applyManaged(scope, update: { list in
                        list = Self.upsert(resp.file, into: list)
                    }) { patchAggregates(chat: scope.chat) { list in
                        list = Self.upsertPresent(resp.file, into: list)
                    } }
                } else if applyManaged(scope, update: { list in
                    list = Self.removed(itemID, from: list)
                }) {
                    // The destination level (when cached) no longer
                    // matches the server: drop it so the next visit
                    // refetches instead of showing a stale list.
                    if destKey != scope.key { cache.removeValue(forKey: destKey) }
                    patchAggregates(chat: scope.chat) { list in
                        list = Self.upsertPresent(resp.file, into: list)
                    }
                    if scope.key == currentKey, files.isEmpty { state = .empty }
                }
            } catch {
                // F4: a stale failure stays out of the new view.
                if scopeLive(scope) { state = .error(Self.message(for: error)) }
            }
        }
    }

    /// Copy to another folder (same drive, async server-side). The copy
    /// lands outside this list, so the row list is untouched; callers
    /// refresh to see server-side effects. Demo mode adds the copy row
    /// ("Name copy.ext") when the destination is the open folder.
    public func copy(_ file: SharedFile, toFolder destFolderID: String, newName: String? = nil) {
        let folder = destFolderID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folder.isEmpty, !managingIDs.contains(file.id) else { return }
        if isDemo {
            guard folder == openFolderID else { return }
            let name = newName ?? Self.copyName(file.name, isFolder: file.isFolder, taken: Set(files.map(\.name)))
            let copy = Self.demoVariant(of: file, id: Self.copyID(file.id, taken: Set(files.map(\.id))),
                                        name: name, modified: Self.nowStamp(), keepSource: true)
            files = Self.upsert(copy, into: files)
            state = .loaded
            return
        }
        guard let drive = file.drive_id else { return }
        managingIDs.insert(file.id)
        let fetcher = copyFetcher
        let itemID = file.id
        let name = newName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = manageScope()
        Task {
            defer { managingIDs.remove(itemID) }
            do {
                _ = try await Task.blocking {
                    try fetcher(drive, itemID, folder, name)
                }.value
            } catch {
                // F4: same stale-error gate as rename/move/mkdir/delete.
                if scopeLive(scope) { state = .error(Self.message(for: error)) }
            }
        }
    }

    /// New Folder via core POST (Graph `.../children`); the folder lands
    /// in the open listing. Demo mode appends the folder row in memory.
    /// Live requires an explicit writable destination: the open folder.
    /// The chat/channel root is an aggregate, not a drive folder — a
    /// first-file drive guess could target the wrong drive — so mkdir
    /// at the root no-ops (drill in first). This also covers channel
    /// roots, whose drive root is the site root, not the channel folder.
    public func mkdir(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isDemo {
            let taken = Set(files.map(\.id))
            var n = files.count + 1
            var id = "demo-mkdir-\(n)"
            while taken.contains(id) { n += 1; id = "demo-mkdir-\(n)" }
            let folder = SharedFile(
                id: id, name: trimmed,
                drive_id: files.first?.drive_id ?? "demo-drive-1",
                modified: Self.nowStamp(), is_folder: true)
            let scope = manageScope()
            if applyManaged(scope, update: { list in
                list = Self.upsert(folder, into: list)
            }), scope.key == currentKey {
                state = .loaded
            }
            return
        }
        guard let crumb = crumbs.last else { return }
        let fetcher = mkdirFetcher
        let scope = manageScope()
        Task {
            do {
                let resp = try await Task.blocking {
                    try fetcher(crumb.driveID, crumb.itemID, trimmed)
                }.value
                if applyManaged(scope, update: { list in
                    list = Self.upsert(resp.file, into: list)
                }), scope.key == currentKey {
                    state = .loaded
                }
            } catch {
                // F4: a stale failure stays out of the new view.
                if scopeLive(scope) { state = .error(Self.message(for: error)) }
            }
        }
    }

    /// Delete via core DELETE. Demo mode removes the row locally.
    /// Without a drive_id there is nothing server-side to delete: the row
    /// is dropped locally so the list still reflects the user's intent.
    /// Every confirmed deletion records a composite key in
    /// `confirmedDeletedKeys` (a missing row is only "not on this page";
    /// only these keys are known-deleted).
    public func delete(_ file: SharedFile) {
        guard !managingIDs.contains(file.id) else { return }
        guard let drive = file.drive_id, !isDemo else {
            if isDemo { return dropLocal(file) }
            let scope = manageScope()
            if applyManaged(scope, update: { list in
                list = Self.removed(file.id, from: list)
            }) {
                patchAggregates(chat: scope.chat) { list in
                    list = Self.removed(file.id, from: list)
                }
                recordConfirmedDelete(chat: scope.chat, drive: file.drive_id, id: file.id)
                if scope.key == currentKey, files.isEmpty { state = .empty }
            }
            return
        }
        managingIDs.insert(file.id)
        let fetcher = deleteFetcher
        let itemID = file.id
        let scope = manageScope()
        Task {
            defer { managingIDs.remove(itemID) }
            do {
                let resp = try await Task.blocking {
                    try fetcher(drive, itemID)
                }.value
                if applyManaged(scope, update: { list in
                    list = Self.removed(resp.id, from: list)
                }) {
                    patchAggregates(chat: scope.chat) { list in
                        list = Self.removed(resp.id, from: list)
                    }
                    recordConfirmedDelete(chat: scope.chat, drive: drive, id: resp.id)
                    if scope.key == currentKey, files.isEmpty { state = .empty }
                }
            } catch {
                // F4: a stale failure stays out of the new view.
                if scopeLive(scope) { state = .error(Self.message(for: error)) }
            }
        }
    }

    /// Demo-only local drop (no confirmed-delete event: demo rows are
    /// fixtures, and demo popouts resolve from DemoData, not events).
    private func dropLocal(_ file: SharedFile) {
        let scope = manageScope()
        if applyManaged(scope, update: { list in
            list = Self.removed(file.id, from: list)
        }), scope.key == currentKey, files.isEmpty {
            state = .empty
        }
    }

    /// Drive-qualified when the file names one (FilePopOutStore.key):
    /// a confirmed delete for one drive never drops another drive's
    /// same-id snapshot.
    private func recordConfirmedDelete(chat: String?, drive: String?, id: String) {
        guard let chat, !id.isEmpty else { return }
        let file = SharedFile(id: id, name: "", drive_id: drive)
        confirmedDeletedKeys.insert(FilePopOutStore.key(chatID: chat, file: file))
    }

    /// ~/Downloads/<sanitized filename> (pure, testable). D13: the
    /// remote name is a leaf only — separators map away and the result
    /// is proven contained, so `..` / `/` can never escape Downloads.
    public static func downloadDestination(filename: String) -> String {
        SaveDestinations.containedURL(dir: UserFolders.downloads(), leaf: filename)?.path
            ?? UserFolders.downloads().appendingPathComponent("download").path
    }

    /// Gauge bytes → 0...1 fraction (nil while the total is unknown;
    /// over-report clamps to 1). Pure, testable.
    public static func progressFraction(uploaded: UInt64, total: UInt64) -> Double? {
        guard total > 0 else { return nil }
        return min(1.0, Double(uploaded) / Double(total))
    }

    /// Save-as panel default directory: ~/Downloads (pure, testable).
    public static func saveAsDirectory() -> URL {
        UserFolders.downloads()
    }

    /// Save-as panel default filename: the shared name, verbatim.
    public static func saveAsName(for file: SharedFile) -> String {
        file.name
    }

    /// Full Save-as default: ~/Downloads/<name>.
    public static func saveAsDestination(for file: SharedFile) -> String {
        downloadDestination(filename: file.name)
    }

    /// Pure upsert: same id replaces in place, new id prepends (newest first).
    public static func upsert(_ file: SharedFile, into list: [SharedFile]) -> [SharedFile] {
        var out = list
        if let i = out.firstIndex(where: { $0.id == file.id }) {
            out[i] = file
        } else {
            out.insert(file, at: 0)
        }
        return out
    }

    /// Finder-style copy name: "plan.pdf" → "plan copy.pdf", then
    /// "plan copy 2.pdf", … while `taken` holds the name. Folders and
    /// extensionless names take the suffix at the end. Pure.
    public nonisolated static func copyName(_ name: String, isFolder: Bool = false, taken: Set<String>) -> String {
        let ns = name as NSString
        let ext = isFolder ? "" : ns.pathExtension
        let stem = ext.isEmpty ? name : ns.deletingPathExtension
        var n = 1
        func make() -> String {
            let base = n == 1 ? "\(stem) copy" : "\(stem) copy \(n)"
            return ext.isEmpty ? base : "\(base).\(ext)"
        }
        var out = make()
        while taken.contains(out) {
            n += 1
            out = make()
        }
        return out
    }

    /// Demo copy id: "<id>-copy1", "<id>-copy2", … (first free). Pure.
    public nonisolated static func copyID(_ id: String, taken: Set<String>) -> String {
        var n = 1
        while taken.contains("\(id)-copy\(n)") { n += 1 }
        return "\(id)-copy\(n)"
    }

    /// Demo manage result: `file` with a new id, name and modified
    /// stamp; `keepSource` false drops the conversation stamp (a copy
    /// lives in a folder, not a chat). Pure.
    public nonisolated static func demoVariant(of f: SharedFile, id: String, name: String, modified: String,
                                               keepSource: Bool) -> SharedFile {
        SharedFile(
            id: id, name: name, size: f.size, mime: f.mime,
            web_url: f.web_url, download_url: f.download_url,
            drive_id: f.drive_id, created: f.created, modified: modified,
            sender: f.sender, attachment_id: id == f.id ? f.attachment_id : nil,
            is_folder: f.is_folder, share_url: id == f.id ? f.share_url : nil,
            source_name: keepSource ? f.source_name : nil, source_id: keepSource ? f.source_id : nil)
    }

    /// Now as a Graph-style ISO 8601 stamp (demo manage results).
    public nonisolated static func nowStamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    /// Pure remove: drops `id`, keeps order (delete path).
    public static func removed(_ id: String, from list: [SharedFile]) -> [SharedFile] {
        list.filter { $0.id != id }
    }

    /// Pure local rename (demo mode): swaps the name, keeps the row in place.
    public static func renamed(_ id: String, to name: String, in list: [SharedFile]) -> [SharedFile] {
        list.map { f in
            guard f.id == id else { return f }
            return SharedFile(
                id: f.id, name: name, size: f.size, mime: f.mime,
                web_url: f.web_url, download_url: f.download_url,
                drive_id: f.drive_id, created: f.created, modified: f.modified,
                sender: f.sender, attachment_id: f.attachment_id,
                is_folder: f.is_folder, share_url: f.share_url,
                source_name: f.source_name, source_id: f.source_id)
        }
    }

    private static let isoDate: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoDateFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Sort key: modified, else created, else nil (sorts last under .date).
    public static func dateValue(_ file: SharedFile) -> Date? {
        for raw in [file.modified, file.created].compactMap({ $0 }) {
            if let d = isoDate.date(from: raw) ?? isoDateFrac.date(from: raw) {
                return d
            }
        }
        return nil
    }

    /// Pure sort (name A→Z, date newest-first, size largest-first; id tiebreak).
    public static func sorted(_ list: [SharedFile], by order: SharedFilesSort) -> [SharedFile] {
        list.sorted { a, b in
            switch order {
            case .name:
                let c = a.name.localizedCaseInsensitiveCompare(b.name)
                if c != .orderedSame { return c == .orderedAscending }
            case .date:
                switch (dateValue(a), dateValue(b)) {
                case let (da?, db?):
                    if da != db { return da > db }
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): break
                }
            case .size:
                if a.size != b.size { return a.size > b.size }
            }
            return a.id < b.id
        }
    }

    /// Pure type-filter (`.all` passes everything through untouched).
    public static func filtered(_ list: [SharedFile], by filter: SharedFilesTypeFilter) -> [SharedFile] {
        filter == .all ? list : list.filter { filter.matches($0) }
    }

    /// Pure filter-then-sort (backs `displayedFiles`).
    public static func displayed(
        _ list: [SharedFile], sort: SharedFilesSort, filter: SharedFilesTypeFilter
    ) -> [SharedFile] {
        Self.sorted(Self.filtered(list, by: filter), by: sort)
    }

    static func message(for error: Error) -> String {
        if case CoreCallError.failed(let m) = error { return m }
        return String(describing: error)
    }
}

