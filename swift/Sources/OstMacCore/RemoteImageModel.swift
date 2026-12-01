// RemoteImageModel.swift — P4 split: verbatim move from RemoteImage.swift.
import AppKit
import Combine
import Foundation

@MainActor
public final class RemoteImageModel: ObservableObject {
    @Published public private(set) var phase: RemoteImagePhase = .loading
    @Published public private(set) var image: NSImage?
    /// Decoded animation when the bytes are multi-frame (om-gif-playback).
    /// `image` still holds frame 0 — the paused / Reduce Motion still.
    @Published public private(set) var gif: GifClip?
    public var isAnimated: Bool { gif != nil }
    public private(set) var url: String
    public private(set) var messageID: String
    private let cache: RichMediaCache
    private let fetcher: RichMediaCache.Fetcher
    private let decodedCache: DecodedImageCache

    public init(
        url: String, messageID: String,
        cache: RichMediaCache = .shared,
        fetcher: RichMediaCache.Fetcher? = nil,
        decodedCache: DecodedImageCache = .shared
    ) {
        self.url = url
        self.messageID = messageID
        self.cache = cache
        self.fetcher = fetcher ?? { try await RichMediaCache.defaultFetch(url: $0) }
        self.decodedCache = decodedCache
    }

    /// In-flight load handle (F6/row225 reload stampede fix): mirrors
    /// `FullResImageModel`'s started-flag pattern — concurrent `load()`
    /// calls coalesce into the one running fetch instead of each spawning
    /// a `Task`. MainActor-serialized, so check-and-set is atomic.
    private var inFlight: Task<Void, Never>?
    /// Reload generation: `reload()` stamps a new value and cancels the
    /// tracked task; completions whose stamp is stale publish nothing.
    private var generation = 0

    /// Load once; no-op while loaded, already loading, or in flight.
    public func load() {
        guard phase == .loading, image == nil else { return }
        guard inFlight == nil else { return }
        inFlight = Task {
            await self.finishLoad()
        }
    }

    public func reload() async {
        inFlight?.cancel()
        inFlight = nil
        await runReloadFresh()
    }

    /// Runs one fetch generation, then releases the in-flight handle so a
    /// later `load()` may start a new fetch (retry path stays `reload()`).
    private func finishLoad() async {
        await runReloadFresh()
        inFlight = nil
    }

    private func runReloadFresh() async {
        generation += 1
        let stamp = generation
        phase = .loading
        image = nil
        gif = nil
        do {
            let data = try await cache.data(url: url, messageID: messageID, fetcher: fetcher)
            guard stamp == generation else { return } // superseded: publish nothing
            // Memoized one-source decode (scroll churn + duplicates
            // reuse the stored image instead of re-decoding per appear).
            guard let result = await decodedCache.decoded(
                data: data, maxPixels: ImageDecode.bubbleMaxPixels)
            else {
                guard stamp == generation else { return }
                phase = .failed("not an image")
                return
            }
            guard stamp == generation else { return }
            switch result {
            case let .still(img):
                image = img
            case let .animated(clip):
                image = clip.frames.first
                gif = clip
            }
            phase = .loaded
        } catch {
            guard stamp == generation else { return }
            phase = .failed(String(describing: error))
        }
    }
}
