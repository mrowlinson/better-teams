// FileVersionsStore.swift — P3 split: verbatim move from FileVersionsView.swift (API frozen).
import Foundation
import Combine

@MainActor
public final class FileVersionsStore: ObservableObject {
    public typealias ListFetcher = @Sendable (String, String) throws -> FileVersionsResponse
    public typealias RestoreFetcher = @Sendable (String, String, String) throws -> FileVersionRestoreResponse
    public typealias DownloadFetcher = @Sendable (String, String, String, String) throws -> SharedFileDownloadResponse

    @Published public private(set) var versions: [FileVersion] = []
    @Published public private(set) var state: FileVersionsState = .loading
    @Published public private(set) var restoringIDs: Set<String> = []
    @Published public private(set) var savingIDs: Set<String> = []
    /// Open claim handles held for live save flights (F3).
    private var heldClaimHandles: [String: FileHandle] = [:]
    @Published public private(set) var savedPath: String?
    @Published public private(set) var restoredID: String?
    public private(set) var driveID: String?
    public private(set) var itemID: String?
    public private(set) var filename: String?
    public private(set) var isDemo = false

    private let listFetcher: ListFetcher
    private let restoreFetcher: RestoreFetcher
    private let downloadFetcher: DownloadFetcher
    private var openGeneration = 0
    /// Owning account (d1-accounts): version actions key by
    /// account/drive/item/version, so a late save/restore for A's file
    /// can never land on B's. Pinned by `resetForAccount`; nil until set.
    public private(set) var owningAccountID: String?

    public nonisolated init(
        list: @escaping ListFetcher = { try RustCore.fileVersions(driveID: $0, itemID: $1) },
        restore: @escaping RestoreFetcher = {
            try RustCore.fileVersionRestore(driveID: $0, itemID: $1, versionID: $2)
        },
        download: @escaping DownloadFetcher = {
            try RustCore.fileVersionDownload(driveID: $0, itemID: $1, versionID: $2, dest: $3)
        }
    ) {
        self.listFetcher = list
        self.restoreFetcher = restore
        self.downloadFetcher = download
    }

    /// A11: the demo dependency bundle — every fetcher fails closed
    /// (demo flows re-present seeded versions before reaching them),
    /// so a demo instance is offline by construction.
    public struct DemoOffline: Error, Equatable {}

    public static func demo() -> FileVersionsStore {
        FileVersionsStore(
            list: { _, _ in throw DemoOffline() },
            restore: { _, _, _ in throw DemoOffline() },
            download: { _, _, _, _ in throw DemoOffline() })
    }

    /// d1-accounts: pin the store to the new account and drop all
    /// file state (rows, in-flight actions, outcomes), so a late
    /// save/restore for the old account can never land here.
    public func resetForAccount(accountID: String) {
        owningAccountID = accountID
        openGeneration += 1
        driveID = nil
        itemID = nil
        filename = nil
        versions = []
        restoringIDs = []
        savingIDs = []
        savedPath = nil
        restoredID = nil
        state = .loading
    }

    /// One version action's full key: account/drive/item/version. A
    /// bare version id is not unique across files.
    static func opKey(account: String?, driveID: String, itemID: String, versionID: String) -> String {
        [account ?? "-", driveID, itemID, versionID].joined(separator: "\n")
    }

    /// True while this version has a confirmed action in flight for
    /// the OPEN file (view helper over the composite key sets).
    public func isRestoring(_ version: FileVersion) -> Bool {
        guard let d = driveID, let i = itemID else { return false }
        return restoringIDs.contains(Self.opKey(
            account: owningAccountID, driveID: d, itemID: i, versionID: version.id))
    }

    /// True while this version has a confirmed save in flight for the
    /// OPEN file (view helper over the composite key sets).
    public func isSaving(_ version: FileVersion) -> Bool {
        guard let d = driveID, let i = itemID else { return false }
        return savingIDs.contains(Self.opKey(
            account: owningAccountID, driveID: d, itemID: i, versionID: version.id))
    }

    /// Open one file's history: fetch via core, replace versions.
    /// Stale completions are dropped (fast file-switching lands newest).
    /// Opening a file resets all file state, including in-flight
    /// version actions for the previous file.
    public func open(driveID: String, itemID: String, filename: String) {
        // A11: demo open re-presents the seeded versions — never live.
        if isDemo {
            openGeneration += 1
            savedPath = nil
            restoredID = nil
            restoringIDs = []
            savingIDs = []
            state = versions.isEmpty ? .empty : .loaded
            return
        }
        self.driveID = driveID
        self.itemID = itemID
        self.filename = filename
        state = .loading
        savedPath = nil
        restoredID = nil
        restoringIDs = []
        savingIDs = []
        openGeneration += 1
        let gen = openGeneration
        Task {
            let fetcher = listFetcher
            do {
                let resp = try await Task.blocking { try fetcher(driveID, itemID) }.value
                guard gen == openGeneration else { return }
                versions = resp.versions
                state = resp.versions.isEmpty ? .empty : .loaded
            } catch {
                guard gen == openGeneration else { return }
                state = .error(Self.message(for: error))
            }
        }
    }

    /// Fire-and-forget reload.
    public func refresh() {
        guard let d = driveID, let i = itemID, let name = filename else { return }
        // A11: open() is already demo-safe, but spell it out — a demo
        // refresh only re-presents, never fetches.
        if isDemo {
            state = versions.isEmpty ? .empty : .loaded
            return
        }
        open(driveID: d, itemID: i, filename: name)
    }

    /// Demo mode: canned history offline (no core). Invalidates any
    /// live read in flight and resets file state, like `open`.
    public func showDemo(driveID: String, itemID: String, filename: String, versions: [FileVersion]) {
        openGeneration += 1
        self.driveID = driveID
        self.itemID = itemID
        self.filename = filename
        self.versions = versions
        restoringIDs = []
        savingIDs = []
        savedPath = nil
        restoredID = nil
        isDemo = true
        state = versions.isEmpty ? .empty : .loaded
    }

    /// Restore one version as current. Demo mode marks it locally.
    /// The action keys by account/drive/item/version and publishes
    /// only when the same file is still open (a late completion for
    /// a previous file is dropped).
    public func restore(_ version: FileVersion) {
        guard let d = driveID, let i = itemID else { return }
        if isDemo {
            restoredID = version.id
            return
        }
        let key = Self.opKey(
            account: owningAccountID, driveID: d, itemID: i, versionID: version.id)
        guard !restoringIDs.contains(key) else { return }
        restoringIDs.insert(key)
        let fetcher = restoreFetcher
        let account = owningAccountID
        let gen = openGeneration
        Task {
            defer { restoringIDs.remove(key) }
            do {
                let resp = try await Task.blocking {
                    try fetcher(d, i, version.id)
                }.value
                guard gen == openGeneration, account == owningAccountID,
                      d == driveID, i == itemID
                else { return }
                restoredID = resp.version_id ?? version.id
            } catch {
                guard gen == openGeneration, account == owningAccountID,
                      d == driveID, i == itemID
                else { return }
                state = .error(Self.message(for: error))
            }
        }
    }

    /// Save one old version's bytes to ~/Downloads. Demo mode fabricates
    /// the path (no core, no file). The name is claimed exclusively
    /// first (D13: no overwrite, no TOCTOU); a failed download removes
    /// the empty claim.
    public func save(_ version: FileVersion) {
        guard let d = driveID, let i = itemID else { return }
        if isDemo {
            savedPath = Self.versionDownloadDestination(
                filename: filename ?? "file", versionID: version.id)
            return
        }
        let key = Self.opKey(
            account: owningAccountID, driveID: d, itemID: i, versionID: version.id)
        guard !savingIDs.contains(key) else { return }
        guard let claim = SaveDestinations.reserve(
            dir: UserFolders.downloads(),
            leaf: Self.versionedLeaf(filename: filename ?? "file", versionID: version.id))
        else {
            state = .error(Self.message(for: CoreCallError.failed("Couldn't reserve a save destination.")))
            return
        }
        savingIDs.insert(key)
        // F3: the claim handle stays open for the flight (it closes
        // when the flight releases it) instead of dropping at once.
        heldClaimHandles[key] = claim.handle
        let fetcher = downloadFetcher
        let versionID = version.id
        let account = owningAccountID
        let gen = openGeneration
        let dest = claim.url
        Task {
            defer {
                savingIDs.remove(key)
                heldClaimHandles.removeValue(forKey: key)
            }
            do {
                let resp = try await Task.blocking {
                    try fetcher(d, i, versionID, dest.path)
                }.value
                guard gen == openGeneration, account == owningAccountID,
                      d == driveID, i == itemID
                else {
                    try? FileManager.default.removeItem(at: dest)
                    return
                }
                SaveDestinations.reconcileClaim(dest, returnedPath: resp.path)
                savedPath = resp.path
            } catch {
                try? FileManager.default.removeItem(at: dest)
                guard gen == openGeneration, account == owningAccountID,
                      d == driveID, i == itemID
                else { return }
                state = .error(Self.message(for: error))
            }
        }
    }

    /// <base>-v<id>.<ext> leaf (unsanitized parts; sanitize at use).
    public static func versionedLeaf(filename: String, versionID: String) -> String {
        let ns = filename as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? filename : ns.deletingPathExtension
        return ext.isEmpty ? "\(base)-v\(versionID)" : "\(base)-v\(versionID).\(ext)"
    }

    /// ~/Downloads/<base>-v<id>.<ext> (pure, testable). D13: the whole
    /// leaf is sanitized and proven contained, so a hostile filename or
    /// id stays inside ~/Downloads (`../../y` maps to `.._.._y`).
    public static func versionDownloadDestination(filename: String, versionID: String) -> String {
        let leaf = versionedLeaf(filename: filename, versionID: versionID)
        return SaveDestinations.containedURL(dir: UserFolders.downloads(), leaf: leaf)?.path
            ?? UserFolders.downloads().appendingPathComponent("download").path
    }

    static func message(for error: Error) -> String {
        if case CoreCallError.failed(let m) = error { return m }
        return String(describing: error)
    }
}
