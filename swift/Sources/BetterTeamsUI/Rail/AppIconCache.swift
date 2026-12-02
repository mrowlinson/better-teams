// AppIconCache.swift — catalog app icons (the manifest's `colorIcon`) for
// the rail, its More menu and the store tiles (UI-SPEC §5.2).
//
// Stable UI: an icon fetched once shows on the first draw from then on,
// including the next launch. Lookups are synchronous memory reads (the
// first-paint cache); the disk faults back in through `load` off the
// main thread, so render never blocks. The network is used only on a
// miss, from a view's `.task`, and the symbol stays until the image
// arrives. The fetch is anonymous: an ephemeral session with no cookies,
// no cache and no headers of ours (the icons sit on a public CDN;
// account tokens never travel with them, so it never goes through the
// core's media fetch). Demo registers no icons, so it never touches the
// network. Under XCTest the disk cache lives in a temporary folder.
import AppKit
import CryptoKit
import Observation
import OstMacCore
import SwiftUI

@Observable
@MainActor
final class AppIconCache {
    static let shared = AppIconCache(directory: defaultDirectory(), fetch: anonymousFetch)

    /// Catalog app (`ta.<id>`) → its https color icon.
    private(set) var urls: [FrameAppID: URL] = [:]
    /// Bumped when a fetched icon lands, so views that drew the symbol
    /// redraw with it.
    private(set) var landed: Set<URL> = []

    @ObservationIgnored private var memory: [URL: NSImage] = [:]
    /// Insertion order for the memory bound (oldest evicted first).
    @ObservationIgnored private var memoryOrder: [URL] = []
    @ObservationIgnored private var misses: Set<URL> = []
    @ObservationIgnored private var running: Set<URL> = []
    /// Consecutive failures per URL (backoff) and next retry time.
    @ObservationIgnored private var failures: [URL: Int] = [:]
    @ObservationIgnored private var retryAt: [URL: Date] = [:]

    /// Evict oldest entries past the memory bound (with their paint set).
    private func trimMemory() {
        while memory.count > Self.maxMemoryEntries, let oldest = memoryOrder.first {
            memoryOrder.removeFirst()
            memory.removeValue(forKey: oldest)
            landed.remove(oldest)
        }
        if memoryOrder.count > memory.count * 2 {
            memoryOrder = memoryOrder.filter { memory[$0] != nil }
        }
    }
    @ObservationIgnored private let directory: URL?
    @ObservationIgnored private let fetch: @Sendable (URL) async -> Data?

    init(directory: URL?, fetch: @escaping @Sendable (URL) async -> Data?) {
        self.directory = directory
        self.fetch = fetch
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    /// ~/Library/Caches/<bundle>/AppIcons; a temporary folder under XCTest.
    nonisolated static func defaultDirectory(test: Bool = UserFolders.isTestProcess) -> URL {
        let base = test
            ? FileManager.default.temporaryDirectory.appendingPathComponent("BetterTeamsTest", isDirectory: true)
            : (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "BetterTeams", isDirectory: true)
        return base.appendingPathComponent("AppIcons", isDirectory: true)
    }

    /// Records the icons of catalog manifests (live accounts only).
    func register(_ manifests: [TeamsAppManifest], appID: (String) -> FrameAppID) {
        var next = urls
        for m in manifests {
            if let url = Self.iconURL(m) { next[appID(m.id)] = url }
        }
        if next != urls { urls = next }
    }

    static func iconURL(_ m: TeamsAppManifest) -> URL? {
        guard let s = m.colorIcon, s.hasPrefix("https://") else { return nil }
        return URL(string: s)
    }

    func url(for id: FrameAppID) -> URL? { urls[id] }

    func url(for section: SectionID) -> URL? {
        if case .web(let id) = section { return urls[id] }
        return nil
    }

    /// The icon if it is in memory (the first-paint cache); never the
    /// network and never the disk — disk faults in through `load` (off
    /// the main thread) so render never blocks on I/O or decode.
    /// Reading it inside a view body tracks `landed`, so a later fetch
    /// redraws.
    func image(_ url: URL) -> NSImage? {
        _ = landed.contains(url)
        if let i = memory[url] { return i }
        guard !misses.contains(url) else { return nil }
        return nil
    }

    /// Fetches a missing icon once (a view's `.task`); a cached one is
    /// never fetched again. Memory first, then the disk entry (faulted
    /// back in off the main thread), then the network. Decode,
    /// thumbnailing and all disk I/O run off the main thread; failures
    /// back off, then stick.
    func load(_ url: URL) async {
        guard memory[url] == nil, !running.contains(url) else { return }
        if let retry = retryAt[url], retry > now() { return }
        running.insert(url)
        defer { running.remove(url) }
        if let file = file(url),
           let data = await Task.blocking(priority: .utility, operation: {
               try? Data(contentsOf: file)
           }).value,
           !data.isEmpty, data.count <= Self.maxBytes,
           let disk = await Task.blocking(priority: .utility, operation: {
               Self.thumbnail(data: data)
           }).value {
            adopt(url, disk)
            return
        }
        guard let data = await fetch(url), data.count <= Self.maxBytes else {
            noteFailure(url)
            return
        }
        let directory = directory
        let file = file(url)
        guard let image = await Task.blocking(priority: .utility, operation: {
            Self.prepare(data: data, file: file, directory: directory)
        }).value else {
            noteFailure(url)
            return
        }
        adopt(url, image)
    }

    /// A decoded image lands: memory (first-paint cache), paint set,
    /// backoff cleared.
    private func adopt(_ url: URL, _ image: NSImage) {
        memory[url] = image
        memoryOrder.removeAll { $0 == url }
        memoryOrder.append(url)
        trimMemory()
        misses.remove(url)
        retryAt.removeValue(forKey: url)
        failures.removeValue(forKey: url)
        landed.insert(url)
    }

    /// Response byte cap (also enforced while streaming).
    nonisolated static let maxBytes = 1 << 20
    /// Source image cap: wider/taller is rejected before thumbnailing.
    nonisolated static let maxDimension = 2048
    /// Source pixel cap (width x height).
    nonisolated static let maxPixels = 8 << 20
    /// In-memory first-paint cache bound (one entry ~256 KB).
    nonisolated static let maxMemoryEntries = 200
    /// Disk cache bounds.
    nonisolated static let maxDiskFiles = 300
    nonisolated static let maxDiskBytes: Int = 32 << 20
    /// Failures before a URL misses permanently (backoff doubles to 5 min).
    nonisolated static let maxFailures = 8
    /// Clock (tests advance it past the backoff).
    var now: () -> Date = Date.init

    /// Backoff before the next fetch after `failures` failures.
    static func retryDelay(failures: Int) -> TimeInterval {
        min(300, pow(2, Double(max(1, min(failures, 8)))) * 5)
    }

    private func noteFailure(_ url: URL) {
        let n = (failures[url] ?? 0) + 1
        if n >= Self.maxFailures {
            failures.removeValue(forKey: url)
            retryAt.removeValue(forKey: url)
            misses.insert(url)
        } else {
            failures[url] = n
            misses.insert(url)
            retryAt[url] = now().addingTimeInterval(Self.retryDelay(failures: n))
        }
    }

    /// Decode within the pixel caps + write-through + disk prune.
    /// Runs off the main thread.
    nonisolated private static func prepare(data: Data, file: URL?,
                                            directory: URL?) -> NSImage? {
        guard let image = thumbnail(data: data) else { return nil }
        if let file, let directory {
            try? data.write(to: file, options: .atomic)
            prune(directory: directory)
        }
        return image
    }

    /// Source image within caps, downscaled to a menu/tile-sized
    /// thumbnail (bounded memory whatever the CDN serves).
    nonisolated static func thumbnail(data: Data) -> NSImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= maxDimension, h <= maxDimension,
              w * h <= maxPixels
        else { return nil }
        let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 256] as CFDictionary
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        return image.isValid ? image : nil
    }

    /// Evict oldest files past the disk budget (off-main only).
    nonisolated private static func prune(directory: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: .skipsHiddenFiles) else { return }
        var total = 0
        var dated: [(URL, Date, Int)] = []
        for u in urls {
            guard let v = try? u.resourceValues(forKeys: [.creationDateKey, .fileSizeKey]),
                  v.isRegularFile ?? true else { continue }
            let size = v.fileSize ?? 0
            total += size
            dated.append((u, v.creationDate ?? .distantPast, size))
        }
        guard urls.count > maxDiskFiles || total > maxDiskBytes else { return }
        var remaining = urls.count
        var bytes = total
        for (u, _, size) in dated.sorted(by: { $0.1 < $1.1 }) {
            guard remaining > maxDiskFiles || bytes > maxDiskBytes else { break }
            try? fm.removeItem(at: u)
            remaining -= 1
            bytes -= size
        }
    }

    /// Drop everything named by `urls` (manifest changed or removed):
    /// memory, misses, backoff, paint set and files.
    func invalidate(_ urls: Set<URL>) {
        for url in urls {
            memory.removeValue(forKey: url)
            memoryOrder.removeAll { $0 == url }
            misses.remove(url)
            failures.removeValue(forKey: url)
            retryAt.removeValue(forKey: url)
            landed.remove(url)
            if let file = file(url) { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// A menu-sized copy (menus draw an image at its own size).
    func menuImage(_ url: URL?) -> NSImage? {
        guard let url, let i = image(url), let c = i.copy() as? NSImage else { return nil }
        c.size = NSSize(width: 16, height: 16)
        return c
    }

    private func file(_ url: URL) -> URL? {
        guard let directory else { return nil }
        let name = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    /// Anonymous session: no cookies, no URL cache, no credentials.
    nonisolated static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.urlCredentialStorage = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    /// Anonymous GET: no cookies, no URL cache, no credentials, no
    /// headers added. Enforces the byte cap while streaming (the body
    /// never buffers past `maxBytes + 1`).
    @Sendable nonisolated static func anonymousFetch(_ url: URL) async -> Data? {
        guard url.scheme == "https" else { return nil }
        let request = URLRequest(url: url)
        guard let (bytes, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.expectedContentLength <= Int64(maxBytes) else { return nil }
        var data = Data()
        data.reserveCapacity(256 * 1024)
        do {
            for try await byte in bytes.prefix(maxBytes + 1) {
                data.append(byte)
            }
        } catch {
            return nil
        }
        guard data.count <= maxBytes else { return nil }
        return data
    }
}

/// A catalog app icon at `size`, rounded like an app tile; `fallback`
/// (the symbol) until the icon is cached, or when there is none.
struct AppIconImage<Fallback: View>: View {
    let url: URL?
    let size: CGFloat
    /// Clip to the app-tile corner radius (rail, menu); off when the
    /// image sits inside a tile of its own (store).
    var rounded = true
    var cache: AppIconCache = .shared
    @ViewBuilder let fallback: () -> Fallback

    var body: some View {
        if let url, let image = cache.image(url) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: rounded ? size * 0.22 : 0, style: .continuous))
        } else {
            fallback()
                .task(id: url) { if let url { await cache.load(url) } }
        }
    }
}
