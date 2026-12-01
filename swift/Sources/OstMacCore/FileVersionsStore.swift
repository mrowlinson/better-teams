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

    /// Open one file's history: fetch via core, replace versions.
    /// Stale completions are dropped (fast file-switching lands newest).
    public func open(driveID: String, itemID: String, filename: String) {
        // A11: demo open re-presents the seeded versions — never live.
        if isDemo {
            openGeneration += 1
            savedPath = nil
            restoredID = nil
            state = versions.isEmpty ? .empty : .loaded
            return
        }
        self.driveID = driveID
        self.itemID = itemID
        self.filename = filename
        state = .loading
        savedPath = nil
        restoredID = nil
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

    /// Demo mode: canned history offline (no core).
    public func showDemo(driveID: String, itemID: String, filename: String, versions: [FileVersion]) {
        self.driveID = driveID
        self.itemID = itemID
        self.filename = filename
        self.versions = versions
        isDemo = true
        state = versions.isEmpty ? .empty : .loaded
    }

    /// Restore one version as current. Demo mode marks it locally.
    public func restore(_ version: FileVersion) {
        guard let d = driveID, let i = itemID else { return }
        if isDemo {
            restoredID = version.id
            return
        }
        guard !restoringIDs.contains(version.id) else { return }
        restoringIDs.insert(version.id)
        let fetcher = restoreFetcher
        let versionID = version.id
        Task {
            defer { restoringIDs.remove(versionID) }
            do {
                let resp = try await Task.blocking {
                    try fetcher(d, i, versionID)
                }.value
                restoredID = resp.version_id ?? versionID
            } catch {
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
        guard let claim = SaveDestinations.reserve(
            dir: UserFolders.downloads(),
            leaf: Self.versionedLeaf(filename: filename ?? "file", versionID: version.id))
        else {
            state = .error(Self.message(for: CoreCallError.failed("Couldn't reserve a save destination.")))
            return
        }
        guard !savingIDs.contains(version.id) else { return }
        savingIDs.insert(version.id)
        let fetcher = downloadFetcher
        let versionID = version.id
        let dest = claim.url
        Task {
            defer { savingIDs.remove(versionID) }
            do {
                let resp = try await Task.blocking {
                    try fetcher(d, i, versionID, dest.path)
                }.value
                SaveDestinations.reconcileClaim(dest, returnedPath: resp.path)
                savedPath = resp.path
            } catch {
                try? FileManager.default.removeItem(at: dest)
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
