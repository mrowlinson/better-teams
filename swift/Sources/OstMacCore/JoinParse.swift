// JoinParse.swift — R12 ffi-move-now B1: ostmac_meeting_join_parse moved
// from Rust FFI to Swift. Exact port of ost::api::parse_join_url
// (api/calendar.rs) + meeting_join_parse_json envelope.
import Foundation

/// Join-string classifier. Pure; never dials. Matches the Rust port
/// case-for-case, including case-sensitive scheme/marker checks on the
/// trimmed (not decoded) string.
enum JoinParse {
    struct Target {
        var kind: String
        var threadID: String?
        var meetingID: String?
        var url: String
    }

    static let trimSet = CharacterSet(charactersIn: "<>\"'")

    /// Component-first origin of a pasted string: (scheme, host) split on
    /// `://` BEFORE any content check, so a Teams-looking substring in a
    /// query, fragment or path of another site never counts as origin.
    /// Tolerant by design (no URL-parser strictness on `%`-runs — the
    /// content checks below keep their exact legacy semantics).
    static func origin(of trimmed: String) -> (scheme: String, host: String)? {
        guard let r = trimmed.range(of: "://") else { return nil }
        let scheme = String(trimmed[..<r.lowerBound]).lowercased()
        guard scheme == "https" || scheme == "http" else { return nil }
        let rest = trimmed[r.upperBound...]
        let end = rest.firstIndex(where: { "/?#".contains($0) }) ?? rest.endIndex
        let host = String(rest[..<end])
        guard !host.isEmpty else { return nil }
        return (scheme, host)
    }

    static func parse(raw: String) -> Target {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: trimSet)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return Target(kind: "unknown", url: "")
        }
        if looksLikeThreadID(trimmed) {
            return Target(kind: "thread", threadID: trimmed, url: trimmed)
        }
        let decoded = pctDecode(trimmed)
        let lower = asciiLower(decoded)
        // Origin FIRST: identity is extracted only for https URLs on a
        // Microsoft Teams host. An http Teams link never yields a trusted
        // identity (it falls to `url`, never `thread`/`meeting-id`).
        let org = origin(of: trimmed)
        let teams = org.map { MeetLinkResolver.isMicrosoftTeamsHost($0.host) } ?? false
        let https = org?.scheme == "https"
        if teams,
           lower.contains("teams.microsoft.com/l/meetup-join")
            || lower.contains("teams.microsoft.com/meet")
        {
            if https, let tid = extractThreadID(decoded) {
                return Target(kind: "thread", threadID: tid, url: trimmed)
            }
            if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
                return Target(kind: "url", url: trimmed)
            }
        }
        if teams, lower.contains("teams.live.com/meet/") {
            if https, let mid = extractLiveMeetID(trimmed) {
                return Target(kind: "meeting-id", meetingID: mid, url: trimmed)
            }
            if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
                return Target(kind: "url", url: trimmed)
            }
        }
        if trimmed.hasPrefix("https://") {
            return Target(kind: "url", url: trimmed)
        }
        return Target(kind: "unknown", url: trimmed)
    }

    /// Meeting coordinates a join link carries: the reply chain after the
    /// thread (`…/meetup-join/<thread>/<message>`) and the organizer
    /// (`context={"Tid":…,"Oid":…}` from the real query item). The outer
    /// origin is validated FIRST (https Teams host); identity is never
    /// mined from a non-Teams URL. Each nil when absent or malformed.
    static func meetingCoordinates(_ raw: String) -> (messageID: String?, organizerOID: String?, tenantID: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let org = origin(of: trimmed),
              org.scheme == "https",
              MeetLinkResolver.isMicrosoftTeamsHost(org.host)
        else { return (nil, nil, nil) }
        var s = raw
        for _ in 0..<3 {
            let d = pctDecode(s)
            if d == s { break }
            s = d
        }
        var messageID: String?
        if let r = s.range(of: "meetup-join/", options: .caseInsensitive) {
            let parts = s[r.upperBound...].split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count >= 2 {
                let m = parts[1].prefix { $0.isASCII && $0.isNumber }
                if !m.isEmpty { messageID = String(m) }
            }
        }
        let (tid, oid) = contextIdentities(in: trimmed)
        return (messageID, oid, tid)
    }

    /// `Tid`/`Oid` from the real `context` query item, parsed as JSON
    /// (never regexed out of the whole URL). The launcher form nests the
    /// join link in the `url` item, so one nesting level is followed.
    /// Values must look like GUID-ish ids; anything else is rejected.
    static func contextIdentities(in trimmed: String) -> (tid: String?, oid: String?) {
        guard let comps = URLComponents(string: trimmed) else { return (nil, nil) }
        let items = comps.queryItems ?? []
        if let ctx = items.first(where: { $0.name == "context" })?.value,
           let found = parseContextJSON(ctx) { return found }
        if let inner = items.first(where: { $0.name == "url" })?.value {
            if let innerURL = URL(string: inner),
               innerURL.scheme?.lowercased() == "https",
               MeetLinkResolver.isMicrosoftTeamsHost(innerURL.host),
               let innerComps = URLComponents(string: inner),
               let ctx = innerComps.queryItems?.first(where: { $0.name == "context" })?.value,
               let found = parseContextJSON(ctx) { return found }
            // App-relative launcher payload (`/_#/l/meetup-join/…?context=…`):
            // mine the context VALUE from the inner string, still as JSON.
            if let found = contextValue(in: inner).flatMap(parseContextJSON(_:)) { return found }
        }
        return (nil, nil)
    }

    /// Raw value of a `context=` parameter inside an arbitrary (possibly
    /// app-relative) string; the caller still parses it as JSON.
    static func contextValue(in s: String) -> String? {
        guard let r = s.range(of: "context=") else { return nil }
        var v = String(s[r.upperBound...])
        if let amp = v.firstIndex(of: "&") { v = String(v[..<amp]) }
        return v.removingPercentEncoding ?? v
    }

    /// `{"Tid":…,"Oid":…}` with GUID-ish values; nil on any other shape.
    static func parseContextJSON(_ s: String) -> (tid: String?, oid: String?)? {
        guard let data = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func id(_ key: String) -> String? {
            for k in [key, key.lowercased(), key.uppercased()] {
                if let v = obj[k] as? String, isIDLike(v) { return v }
            }
            return nil
        }
        let tid = id("Tid"), oid = id("Oid")
        guard tid != nil || oid != nil else { return nil }
        return (tid, oid)
    }

    static func isIDLike(_ s: String) -> Bool {
        guard (8...64).contains(s.count) else { return false }
        return s.unicodeScalars.allSatisfy {
            switch $0.value {
            case 0x30...0x39, 0x41...0x46, 0x61...0x66, 0x2D: return true
            default: return false
            }
        }
    }

    /// Percent-decode %XX runs (best-effort; malformed runs pass through).
    static func pctDecode(_ s: String) -> String {
        let bytes = Array(s.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25, i + 2 < bytes.count,
                isHex(bytes[i + 1]), isHex(bytes[i + 2])
            {
                out.append(hexVal(bytes[i + 1]) * 16 + hexVal(bytes[i + 2]))
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func isHex(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
    }

    static func hexVal(_ b: UInt8) -> UInt8 {
        if b >= 0x30 && b <= 0x39 { return b - 0x30 }
        if b >= 0x41 && b <= 0x46 { return b - 0x41 + 10 }
        return b - 0x61 + 10
    }

    static func asciiLower(_ s: String) -> String {
        let mapped = s.unicodeScalars.map { scalar -> UnicodeScalar in
            let v = scalar.value
            if v >= 0x41 && v <= 0x5A { return UnicodeScalar(v + 32)! }
            return scalar
        }
        return String(String.UnicodeScalarView(mapped))
    }

    /// Native chat-service thread ids (`19:…`, `48:…`, `8:…`), no whitespace.
    static func looksLikeThreadID(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("19:") || t.hasPrefix("48:") || t.hasPrefix("8:") else {
            return false
        }
        return !t.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0)
        })
    }

    /// First `19:…@thread…` span out of a (decoded) URL. Stops at `/`, `?`,
    /// `&`, `#`, quotes, or whitespace; trims trailing `.,)]`.
    static func extractThreadID(_ decoded: String) -> String? {
        guard let range = decoded.range(of: "19:") else { return nil }
        let tail = String(decoded[range.lowerBound...])
        let stop = CharacterSet(charactersIn: "/?&#\"' \t\n")
        let end: String.Index
        if let stopRange = tail.rangeOfCharacter(from: stop) {
            end = stopRange.lowerBound
        } else {
            end = tail.endIndex
        }
        // NOTE: Rust trim_end_matches strips trailing runs only; the
        // CharacterSet trims both ends, but ids start with "19:" so no
        // leading char is ever in the strip set.
        let id = String(tail[tail.startIndex ..< end])
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,)]"))
        guard id.contains("@") else { return nil }
        return id
    }

    /// `teams.live.com/meet/<id>` meeting id out of a URL (case-sensitive).
    static func extractLiveMeetID(_ url: String) -> String? {
        let marker = "teams.live.com/meet/"
        guard let range = url.range(of: marker) else { return nil }
        let tail = String(url[range.upperBound...])
        let stop = CharacterSet(charactersIn: "/?&#\"' \t\n")
        let end: String.Index
        if let stopRange = tail.rangeOfCharacter(from: stop) {
            end = stopRange.lowerBound
        } else {
            end = tail.endIndex
        }
        let id = String(tail[tail.startIndex ..< end]).trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        return id.isEmpty ? nil : id
    }
}

extension CoreLocal {
    static func meetingJoinParse(raw: String) throws -> JoinParseResponse {
        let t = JoinParse.parse(raw: raw)
        var target: [String: Any] = ["kind": t.kind, "url": t.url]
        target["thread_id"] = t.threadID ?? NSNull()
        target["meeting_id"] = t.meetingID ?? NSNull()
        let data = try statusJSONData(["ok": true, "target": target])
        return try decodeOrThrow(JoinParseResponse.self, from: data)
    }
}
