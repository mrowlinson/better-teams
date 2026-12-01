// ImageFullRes.swift — om-imgfull: viewer loads full-res, not thumbnail.
//
// The bubble keeps its thumbnail URL (list scrolling + preload untouched).
// On open, the viewer derives the full-resolution URL and fetches it
// through RichMediaCache (its own URL+message key, so thumb and full
// cache independently). While loading, the thumbnail stays on screen
// behind a progress pill; on failure the thumbnail stays up with an
// error row + Retry (the viewer is still useful offline).
import Foundation

/// Pure full-res URL derivation (testable without actors or views).
public enum ImageFullRes {
    /// Full view for AMS object URLs (`…/views/<thumb>` → `…/views/imgo`).
    public static let fullView = "imgo"
    /// Already-full views (never rewritten).
    public static let fullViews = ["imgo", "imgpsh_fullsize", "imgpsh_fullsize_anim"]

    /// Thumbnail URL → full-resolution URL.
    /// - AMS object views: the `/views/<name>` segment becomes `imgo`
    ///   (query/fragment preserved); already-full views untouched.
    /// - `demo://` fixtures: `demo://photo-N` → `demo://photo-N-full`
    ///   (2× render); already-full untouched.
    /// - Graph / SharePoint drive-item thumbnails
    ///   (`…/items/<id>/thumbnails/<set>/<size>/content`): the item's
    ///   full download `…/items/<id>/content`.
    /// - Graph hosted contents (`…/hostedContents/<id>/$value`) and
    ///   everything else (public URLs, emoticons): unchanged — the
    ///   single URL already is the full image.
    public static func fullResURL(for url: String) -> String {
        if url.hasPrefix("demo://") {
            return url.hasSuffix("-full") ? url : url + "-full"
        }
        if let full = driveItemContentURL(for: url) { return full }
        // F6/row225: match on URL *path*, never the raw string — a query
        // like `?r=/views/x` on any host must not rewrite. Host allowlist
        // + AMS `/v1/objects/<id>/views/<name>` route required.
        guard var comps = URLComponents(string: url),
              let host = comps.host?.lowercased(),
              isAMSViewHost(host)
        else { return url }
        let pep = comps.percentEncodedPath
        guard let r = pep.range(of: "/views/", options: [.caseInsensitive, .backwards]) else {
            return url
        }
        // Route check on path segments: `views` must be second-to-last
        // with `objects` earlier (…/objects/<id>/views/<name>).
        let segs = pep.split(separator: "/", omittingEmptySubsequences: true)
        guard segs.count >= 4,
              segs[segs.count - 2].caseInsensitiveCompare("views") == .orderedSame,
              segs[..<(segs.count - 2)].contains(where: { $0.caseInsensitiveCompare("objects") == .orderedSame })
        else { return url }
        // The view name runs to end-of-path (path carries no ?/#).
        let tail = String(pep[r.upperBound...])
        if tail.contains("/") || fullViews.contains(tail.lowercased()) { return url }
        comps.percentEncodedPath = String(pep[..<r.upperBound]) + fullView
        return comps.string ?? url
    }

    /// Drive-item thumbnail → the item's own `/content` download.
    /// Nil unless host allowlisted AND path matches the
    /// `…/items/<id>/thumbnails/<set>/<size>/content` route.
    /// Query/fragment dropped BY DESIGN: thumbnail query params (size
    /// selectors, `prefer=noredirect`) address the thumbnail rendition,
    /// not the item download, and these routes authenticate via bearer
    /// headers (see `RichMediaCache.defaultFetch`), never URL signatures —
    /// so there is no signature to preserve and nothing to regenerate.
    static func driveItemContentURL(for url: String) -> String? {
        guard let comps = URLComponents(string: url),
              let host = comps.host?.lowercased(),
              isDriveItemHost(host)
        else { return nil }
        let segs = comps.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        // […, "items", <id>, "thumbnails", <set>, <size>, "content"]
        guard segs.count >= 6,
              segs[segs.count - 6].caseInsensitiveCompare("items") == .orderedSame,
              !segs[segs.count - 5].isEmpty,
              segs[segs.count - 4].caseInsensitiveCompare("thumbnails") == .orderedSame,
              !segs[segs.count - 3].isEmpty, !segs[segs.count - 2].isEmpty,
              segs[segs.count - 1].caseInsensitiveCompare("content") == .orderedSame
        else { return nil }
        var out = comps
        out.percentEncodedPath = "/" + segs[..<(segs.count - 4)].joined(separator: "/") + "/content"
        out.query = nil
        out.fragment = nil
        return out.string
    }

    /// Hosts whose `/v1/objects/…/views/…` URLs rewrite to `imgo`.
    /// Dotless hosts (`https://h/…`) are test fixtures — the path-route
    /// check above still applies to them.
    private static func isAMSViewHost(_ host: String) -> Bool {
        domainMatches(host, suffix: "asm.skype.com")
            || domainMatches(host, suffix: "teams.microsoft.com")
            || !host.contains(".")
    }

    /// Hosts whose `/items/<id>/thumbnails/…` URLs collapse to `/content`.
    /// Strict: no fixture exception — unknown-host tails stay untouched.
    private static func isDriveItemHost(_ host: String) -> Bool {
        host == "graph.microsoft.com" || domainMatches(host, suffix: "sharepoint.com")
    }

    private static func domainMatches(_ host: String, suffix: String) -> Bool {
        host == suffix || host.hasSuffix("." + suffix)
    }
}
