// Route.swift — one grammar for deep links, launch flags, and evidence
// (UI-SPEC §11.3). Parsing is generic (path segments + query); each
// section provider interprets its own segments.
//
//   chat/<id>?tab=files&message=<mid>   teams/<team>/<channel>?tab=posts
//   app/<appID>   call?state=prejoin    search?q=<q>&scope=all
//   signin?state=code   evidence/control   <any>?state=empty|loading|error
import Foundation

public struct Route: Equatable, Sendable {
    public var path: [String]
    public var query: [String: String]

    public init(path: [String], query: [String: String] = [:]) {
        self.path = path
        self.query = query
    }

    /// Parses `a/b?x=1&y=2`. A `betterteams://` URL parses by
    /// components (scheme matched case-insensitively, host = head,
    /// path segments = tail, query items = query, fragment ignored);
    /// anything else parses as a bare path. Nil for an empty path.
    /// (msg-s2d M17: the old code stripped only a lowercase prefix and
    /// leaked the fragment into the query.)
    public init?(string raw: String) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let c = URLComponents(string: s), c.scheme?.lowercased() == "betterteams",
           let host = c.host, !host.isEmpty {
            var path = c.percentEncodedPath.split(separator: "/").map { Self.decode(String($0)) }
            path.insert(host.lowercased(), at: 0)
            var q: [String: String] = [:]
            for item in c.queryItems ?? [] {
                guard !item.name.isEmpty else { continue }
                q[item.name] = item.value ?? ""
            }
            self.path = path
            self.query = q
            return
        }
        var t = s
        // Hostless betterteams form ("betterteams://", "betterteams://?x=1"):
        // drop the scheme prefix (any case) so the remainder decides,
        // exactly as the old lowercase strip did.
        if t.lowercased().hasPrefix("betterteams://") { t = String(t.dropFirst("betterteams://".count)) }
        if let h = t.firstIndex(of: "#") { t = String(t[..<h]) }
        let parts = t.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = parts.first.map { $0.split(separator: "/").map { Self.decode(String($0)) } } ?? []
        guard !path.isEmpty else { return nil }
        var q: [String: String] = [:]
        if parts.count > 1 {
            for pair in parts[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let k = kv.first, !k.isEmpty else { continue }
                q[Self.decode(String(k))] = kv.count > 1 ? Self.decode(String(kv[1])) : ""
            }
        }
        self.path = path
        self.query = q
    }

    private static func decode(_ s: String) -> String {
        s.removingPercentEncoding ?? s
    }

    public var head: String { path.first ?? "" }

    /// Segments after the head.
    public var tail: [String] { Array(path.dropFirst()) }

    /// The section this route lands in (nil for non-section routes:
    /// search, settings, signin, evidence).
    public var section: SectionID? {
        switch head {
        case "activity": return .activity
        case "chat": return .chat
        case "teams": return .teams
        case "calendar": return .calendar
        case "calls": return .calls
        case "files": return .files
        case "apps": return .apps
        case "call": return .call
        case "app":
            guard let id = tail.first else { return .apps }
            if let n = NativeAppID(rawValue: id) { return .native(n) }
            return .web(id)
        default: return nil
        }
    }

    /// `state=empty|loading|error` forced pane state (demo only).
    public var forcedState: ForcedPaneState? {
        query["state"].flatMap(ForcedPaneState.init(rawValue:))
    }

    /// Evidence connection state (demo only): `connection=` wins; a
    /// forced `state=error` is the offline failure, except in a web app,
    /// whose load error is that app's own ("Couldn't Load", §7.3), never
    /// the window's connection.
    public var forcedConnection: String? {
        if let c = query["connection"] { return c }
        guard forcedState == .error else { return nil }
        if case .web? = section { return nil }
        return "offline"
    }

    /// `inspector=1|<segment>`.
    public var inspector: String? { query["inspector"] }

    public var description: String {
        let p = path.map { $0.addingPercentEncoding(withAllowedCharacters: Self.pathAllowed) ?? $0 }
            .joined(separator: "/")
        guard !query.isEmpty else { return p }
        return p + "?" + query.keys.sorted().map {
            let k = $0.addingPercentEncoding(withAllowedCharacters: Self.queryAllowed) ?? $0
            let v = (query[$0] ?? "").addingPercentEncoding(withAllowedCharacters: Self.queryAllowed) ?? ""
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    /// Path segments escape everything outside the pchar set, so an
    /// encoded `/`, `?` or `#` inside a segment re-parses to the same
    /// route instead of splitting it (msg-s2d M17).
    private static let pathAllowed: CharacterSet = {
        var s = CharacterSet.alphanumerics
        s.insert(charactersIn: "-._~!$'()*+,;:@")
        return s
    }()

    /// Query keys/values additionally escape `&=?+#` (and `+`, which
    /// form-decoding reads as a space), so a description re-parses to
    /// the same query (msg-s2d M17).
    private static let queryAllowed: CharacterSet = {
        var s = CharacterSet.alphanumerics
        s.insert(charactersIn: "-._~")
        return s
    }()

    /// Query keys only evidence captures consume (demo-only chrome the
    /// product never shows live). External `betterteams://` links strip
    /// these at the router boundary (msg-s2d M17), so a pasted/clicked
    /// link can never force pane states, sheets, or find UI; launch
    /// flags (`--route`) keep them for captures.
    public static let evidenceOnlyQueryKeys: Set<String> = [
        "state", "connection", "sheet", "find", "recapTab", "window",
        "contact", "port", "from", "in", "then", "pins", "apptab",
    ]

    /// Copy without the evidence-only modifiers.
    public func strippingEvidenceModifiers() -> Route {
        var r = self
        r.query = r.query.filter { !Self.evidenceOnlyQueryKeys.contains($0.key) }
        return r
    }
}

/// Evidence-forced pane state (R18 states on demand).
public enum ForcedPaneState: String, Sendable {
    case empty, loading, error
}
