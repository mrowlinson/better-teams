// Mentions.swift — om-rules lane: Teams mention parsing + matching.
//
// Port of TeamsNotifier's TeamsCore/Mentions.swift, adapted for OstMac:
// - Live path is content-only: the core ships unstripped `raw` HTML but
//   no `properties` dict, so the authoritative properties parse is kept
//   for future use while matching runs on markup mining.
// - Besides TeamsNotifier's `<span itemtype="...Mention">` fallback, the
//   miner also reads `<at …>Name</at>` tags (the shape OstMac observes on
//   the wire; see MessageRender.mentions(fromRaw:)).
import Foundation

/// One parsed mention: positional index plus whatever identity the markup
/// carried (content-mined mentions have no MRI — display-name matching
/// covers them via the name-backup gate).
public struct Mention: Sendable, Equatable {
    /// Positional index matching the content span's itemid.
    public let id: String
    public let mri: String?
    public let mentionType: String?
    public let displayName: String

    public init(id: String, mri: String?, mentionType: String? = nil, displayName: String) {
        self.id = id
        self.mri = mri
        self.mentionType = mentionType
        self.displayName = displayName
    }
}

/// One parsed mention plus its source span: ordering across syntaxes
/// and adjacency (join eligibility) derive from ranges, never from
/// type-concatenated lists.
struct ParsedMention {
    enum Syntax {
        case span
        case atTag
    }

    let mention: Mention
    let range: Range<String.Index>
    let syntax: Syntax
    /// True when no prose sits between the previous span and this one
    /// (tags/whitespace/punctuation only) — set at parse time, when the
    /// base string is available.
    let adjacentToPrevious: Bool
}

public enum Mentions {
    // MARK: Parse

    /// Shared patterns (compiled once: `NSRegularExpression` matching is
    /// thread-safe, construction is the cost — never per-message, never
    /// per-match). Tag opens carry an exact boundary (`<span\b` never
    /// matches `<spanner`; id attrs need a whitespace edge so
    /// `data-itemid`/`data-id` never parse).
    private static let spanPattern = try! NSRegularExpression(
        pattern: #"<span\b[^>]*itemtype=["'][^"']*Mention[^"']*["'][^>]*>(.*?)</span>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let spanIDPattern = try! NSRegularExpression(
        pattern: #"(?:\s)itemid\s*=\s*["']([^"']*)["']"#,
        options: .caseInsensitive)
    private static let atPattern = try! NSRegularExpression(
        pattern: #"<at\b[^>]*>(.*?)</at>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let atIDPattern = try! NSRegularExpression(
        pattern: #"(?:\s)id\s*=\s*["']([^"']*)["']"#,
        options: .caseInsensitive)

    /// Never throws: bad data yields an empty list.
    public static func parse(properties: Any?, content: String) -> [Mention] {
        let fromProps = parseFromProperties(properties)
        if !fromProps.isEmpty { return fromProps }
        return parse(content: content)
    }

    /// Content-only parse (the OstMac live path): Mention spans plus
    /// `<at>` tags, in SOURCE order (never type-concatenated). Never throws.
    public static func parse(content: String) -> [Mention] {
        parseSpans(content: content).map(\.mention)
    }

    /// Source-ordered spans with adjacency: the single ordering +
    /// join-eligibility primitive for every owner gate (live, history,
    /// notifications, catch-up share it — never separate orders).
    static func parseSpans(content: String) -> [ParsedMention] {
        var out: [ParsedMention] = []
        let ns = content as NSString
        let full = NSRange(location: 0, length: ns.length)
        for m in spanPattern.matches(in: content, range: full) {
            let whole = ns.substring(with: m.range(at: 0))
            let wholeNS = whole as NSString
            guard let idM = spanIDPattern.firstMatch(
                    in: whole, range: NSRange(location: 0, length: wholeNS.length)),
                let idR = Range(idM.range(at: 1), in: whole),
                let innerR = Range(m.range(at: 1), in: content),
                let wholeR = Range(m.range(at: 0), in: content)
            else { continue }
            out.append(ParsedMention(
                mention: Mention(
                    id: String(whole[idR]), mri: nil,
                    displayName: stripInline(String(content[innerR]))),
                range: wholeR, syntax: .span, adjacentToPrevious: true))
        }
        let ats = atPattern.matches(in: content, range: full)
        for (i, m) in ats.enumerated() {
            let whole = ns.substring(with: m.range(at: 0))
            let wholeNS = whole as NSString
            var id: String?
            if let idM = atIDPattern.firstMatch(
                in: whole, range: NSRange(location: 0, length: wholeNS.length)),
                let idR = Range(idM.range(at: 1), in: whole)
            {
                id = String(whole[idR])
            }
            guard let innerR = Range(m.range(at: 1), in: content),
                  let wholeR = Range(m.range(at: 0), in: content)
            else { continue }
            out.append(ParsedMention(
                mention: Mention(
                    id: id ?? "at-\(i)", mri: nil,
                    displayName: stripInline(String(content[innerR]))),
                range: wholeR, syntax: .atTag, adjacentToPrevious: true))
        }
        out.sort {
            if $0.range.lowerBound != $1.range.lowerBound {
                return $0.range.lowerBound < $1.range.lowerBound
            }
            return $0.range.upperBound > $1.range.upperBound
        }
        // Cross-syntax matches can nest (an `<at>` inside a Mention
        // span): keep the outermost only, so gaps below never invert.
        var kept: [ParsedMention] = []
        kept.reserveCapacity(out.count)
        for s in out {
            if let last = kept.last, s.range.lowerBound < last.range.upperBound { continue }
            kept.append(s)
        }
        out = kept
        // Adjacency from the raw gap: tags/whitespace/punctuation only.
        // Any letter or number between spans breaks the split-name run.
        for k in out.indices {
            guard k > 0 else { continue }
            let gap = String(content[out[k - 1].range.upperBound ..< out[k].range.lowerBound])
            let words = MessageRender.stripTags(gap).trimmingCharacters(in: .whitespacesAndNewlines)
            let prose = words.contains(where: { $0.isLetter || $0.isNumber })
            out[k] = ParsedMention(
                mention: out[k].mention, range: out[k].range,
                syntax: out[k].syntax, adjacentToPrevious: !prose)
        }
        return out
    }

    /// `properties` may be a dict or a JSON string of one; `mentions` may be
    /// an array or a JSON string of one (both shapes observed on the wire).
    public static func parseFromProperties(_ properties: Any?) -> [Mention] {
        guard let record = jsonRecord(properties),
              let raw = jsonArray(record["mentions"])
        else { return [] }
        var out: [Mention] = []
        for entry in raw {
            guard let item = entry as? [String: Any],
                  let id = mentionItemID(from: item["itemid"])
            else { continue }
            out.append(Mention(
                id: id,
                mri: item["mri"] as? String,
                mentionType: (item["mentionType"] as? String) ?? (item["type"] as? String),
                displayName: (item["displayName"] as? String) ?? ""
            ))
        }
        return out
    }

    /// Exact integral item id: strings pass through trimmed; integers pass
    /// through exactly (never via `Double` — large ids lose precision
    /// there); integral finite doubles pass when exactly representable.
    /// Fractionals, nonfinites, out-of-range values and booleans are not
    /// ids (nil). Never traps.
    static func mentionItemID(from value: Any?) -> String? {
        if let s = value as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        // JSON booleans bridge to NSNumber like integers do — a cast
        // cannot tell `true` from `1`, so reject by CoreFoundation type.
        guard let n = value as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID()
        else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d == d.rounded(.towardZero) else { return nil }
        let i = n.int64Value
        guard Double(i) == d else { return nil }
        return String(i)
    }

    /// Content-span fallback. Matches `<span ... itemtype="...Mention..."
    /// ... itemid="N">Name</span>` regardless of attribute order.
    public static func parseFromContent(_ content: String) -> [Mention] {
        // Spans only (at-tags have their own entry: callers mining one
        // syntax must not see the other).
        parseSpans(content: content).filter { $0.syntax == .span }.map(\.mention)
    }

    /// `<at …>Name</at>` fallback (the shape OstMac observes on the wire).
    /// At-tags only (spans have their own entry). The id attribute is
    /// optional here: matching only reads mri/type/displayName, so a
    /// missing id synthesizes a positional one rather than dropping a
    /// real mention. Positions count at-tags in match order (unchanged).
    public static func parseAtTags(_ content: String) -> [Mention] {
        parseSpans(content: content).filter { $0.syntax == .atTag }.map(\.mention)
    }

    // MARK: Classify

    /// Owner mention? MRI match preferred (config carries owner MRI,
    /// learned from the Graph /me id as `8:orgid:{oid}`). Display-name
    /// match is the backup when protocol data lacks an MRI
    /// (content-mining path), unless `matchByName` is false (IDs only).
    /// Mined inner text often carries the `@` prefix (`<at>@Me</at>`,
    /// the shape core ships) — one leading `@` is stripped before the
    /// name compare, so `@Me` matches owner `Me`.
    /// Live Mention spans sometimes split one person across adjacent
    /// parts (`Rowlinson,` + `Michael`): when no single part matches,
    /// contiguous name-eligible runs are compared token-wise,
    /// order-insensitive (`Last, First` vs `First Last`) and
    /// punctuation-tolerant, so the full owner name still hits.
    public static func mentionsOwner(_ mentions: [Mention], ownerMRI: String?, ownerDisplayName: String, matchByName: Bool = true) -> Bool {
        let wantName = ownerDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var eligibleRuns: [[String]?] = []
        eligibleRuns.reserveCapacity(mentions.count)
        for m in mentions {
            if let ownerMRI, !ownerMRI.isEmpty, let mri = m.mri, !mri.isEmpty {
                if mri.caseInsensitiveCompare(ownerMRI) == .orderedSame { return true }
                // MRI present but different: not owner; do not name-match,
                // and break any split-name run (nil = run boundary).
                eligibleRuns.append(nil)
                continue
            }
            if matchByName, !wantName.isEmpty, bareName(m.displayName).lowercased() == wantName {
                return true
            }
            let tokens = matchByName ? nameTokens(m.displayName) : []
            eligibleRuns.append(tokens.isEmpty ? nil : tokens)
        }
        if matchByName {
            let wantTokens = nameTokens(ownerDisplayName)
            if !wantTokens.isEmpty, joinedRunMatches(eligibleRuns, wantTokens: wantTokens) {
                return true
            }
        }
        return false
    }

    /// Span-ranged owner gate: same matching as above, but split-name
    /// runs join only ADJACENT spans (no prose between them). Unrelated
    /// mentions in different parts of one message never join into one
    /// owner's name, however the token counts line up. Every live,
    /// history, notification and catch-up gate shares this entry.
    /// Internal: callers pass spans from `parseSpans` (same module).
    static func mentionsOwner(
        spans: [ParsedMention], ownerMRI: String?,
        ownerDisplayName: String, matchByName: Bool = true
    ) -> Bool {
        let wantName = ownerDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var eligibleRuns: [[String]?] = []
        eligibleRuns.reserveCapacity(spans.count)
        for s in spans {
            let m = s.mention
            if let ownerMRI, !ownerMRI.isEmpty, let mri = m.mri, !mri.isEmpty {
                if mri.caseInsensitiveCompare(ownerMRI) == .orderedSame { return true }
                eligibleRuns.append(nil)
                continue
            }
            if matchByName, !wantName.isEmpty, bareName(m.displayName).lowercased() == wantName {
                return true
            }
            // A prose gap breaks the run even when both sides are
            // otherwise name-eligible (nil = run boundary, same as MRI).
            if !s.adjacentToPrevious { eligibleRuns.append(nil) }
            let tokens = matchByName ? nameTokens(m.displayName) : []
            eligibleRuns.append(tokens.isEmpty ? nil : tokens)
        }
        if matchByName {
            let wantTokens = nameTokens(ownerDisplayName)
            if !wantTokens.isEmpty, joinedRunMatches(eligibleRuns, wantTokens: wantTokens) {
                return true
            }
        }
        return false
    }

    /// Lowercased, punctuation-tolerant word tokens for split-name
    /// matching: `@` sigil stripped, commas/periods trimmed per word
    /// (`Rowlinson,` -> `rowlinson`), empties dropped.
    static func nameTokens(_ displayName: String) -> [String] {
        bareName(displayName).lowercased().split(whereSeparator: \.isWhitespace).compactMap { word in
            let t = word.trimmingCharacters(in: .punctuationCharacters)
            return t.isEmpty ? nil : t
        }
    }

    /// True when some contiguous run of per-part token lists covers
    /// exactly the owner tokens (order-insensitive multiset compare,
    /// so `Last, First` spans match a `First Last` owner). Runs are
    /// maximal nil-delimited segments; windows stop at the owner token
    /// count, so unrelated neighboring mentions never join the match.
    static func joinedRunMatches(_ runs: [[String]?], wantTokens: [String]) -> Bool {
        let want = wantTokens.sorted()
        var run: [[String]] = []
        func scan(_ run: [[String]]) -> Bool {
            for start in run.indices {
                var acc: [String] = []
                for parts in run[start...] {
                    acc.append(contentsOf: parts)
                    if acc.count > want.count { break }
                    if acc.count == want.count, acc.sorted() == want { return true }
                }
            }
            return false
        }
        for entry in runs {
            guard let tokens = entry else {
                if !run.isEmpty, scan(run) { return true }
                run = []
                continue
            }
            run.append(tokens)
        }
        return !run.isEmpty && scan(run)
    }

    /// Channel-wide mention? Matches mentionType tag values Teams uses for
    /// @channel/@team blasts, plus display-name spellings as fallback
    /// (one leading `@` stripped, same as the owner gate).
    /// Protocol data varies here; both signals are checked explicitly.
    public static func mentionsChannelOrEveryone(_ mentions: [Mention]) -> Bool {
        for m in mentions {
            if let t = m.mentionType?.lowercased(),
               t == "channel" || t == "everyone" || t == "team" || t == "channelmessage"
            { return true }
            // A typed non-broadcast (e.g. a person literally named
            // "Channel") never broadcasts by name: the name fallback
            // applies only when the wire carried no usable type.
            if let t = m.mentionType?.trimmingCharacters(in: .whitespacesAndNewlines),
               !t.isEmpty
            { continue }
            let n = bareName(m.displayName).lowercased()
            if n == "channel" || n == "everyone" || n == "team" { return true }
        }
        return false
    }

    /// Display name for matching: trimmed, one leading `@` stripped
    /// (mined `<at>@Name</at>` inner text carries the sigil; the owner
    /// name never does). Empty stays empty (never matches).
    public static func bareName(_ displayName: String) -> String {
        var n = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.hasPrefix("@") { n.removeFirst() }
        return n.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Inline text

    /// Strip tags + decode entities for mention inner text (mirrors
    /// TeamsNotifier HTML.strip; tag stripping reuses MessageRender).
    static func stripInline(_ html: String) -> String {
        decodeEntities(MessageRender.stripTags(html)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeEntities(_ s: String) -> String {
        var r = s
        let named: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
            ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "),
        ]
        for (e, c) in named { r = r.replacingOccurrences(of: e, with: c) }
        return decodeNumericEntities(r)
    }

    /// `&#123;` / `&#x1F;` -> scalar, best-effort single pass. Unparseable
    /// sequences pass through untouched.
    static func decodeNumericEntities(_ s: String) -> String {
        var out = String()
        out.reserveCapacity(s.count)
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", s[i...].hasPrefix("&#") {
                if let semi = s[i...].firstIndex(of: ";") {
                    let body = s[s.index(i, offsetBy: 2)..<semi]
                    var value: UInt32?
                    if body.hasPrefix("x") || body.hasPrefix("X") {
                        value = UInt32(body.dropFirst(), radix: 16)
                    } else {
                        value = UInt32(body, radix: 10)
                    }
                    if let v = value, let scalar = Unicode.Scalar(v) {
                        out.append(Character(scalar))
                        i = s.index(after: semi)
                        continue
                    }
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }

    // MARK: JSON helpers

    static func jsonRecord(_ value: Any?) -> [String: Any]? {
        if let s = value as? String {
            guard let d = s.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
            else { return nil }
            return o
        }
        return value as? [String: Any]
    }

    static func jsonArray(_ value: Any?) -> [Any]? {
        if let s = value as? String {
            guard let d = s.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [Any]
            else { return nil }
            return o
        }
        return value as? [Any]
    }
}

extension RealtimeMessage {
    /// Mentions mined from the unstripped body (Mention spans + `<at>`
    /// tags). The core ships no `properties` dict, so MRI-carrying
    /// properties mentions are unavailable on this path — display-name
    /// matching covers the mined ones via the name-backup gate.
    public var mentions: [Mention] {
        Mentions.parse(content: raw ?? "")
    }
}

extension ChatMessage {
    /// Mentions for this bubble: server entities when the core shipped
    /// them (ECHO-FIX: authoritative, carry the wire `mentionType`),
    /// else mined from the unstripped body (same fallback as
    /// `RealtimeMessage.mentions`: Mention spans + `<at>` tags,
    /// display-name matching). Nil/blank raw (old payloads, local
    /// echoes) yields no mentions — never scan `content` here (the
    /// bubble's `@token` fallback is render-only).
    public var mentions: [Mention] {
        if let ents = mentionEntities, !ents.isEmpty {
            return ents.map {
                Mention(id: $0.id, mri: nil,
                        mentionType: $0.kind.isEmpty ? nil : $0.kind,
                        displayName: $0.display)
            }
        }
        return Mentions.parse(content: raw ?? "")
    }

    /// True when this bubble mentions `ownName` (display-name backup;
    /// MRI-carrying properties are unavailable on the live path).
    /// Split-name joins need adjacent spans (same gate as live accrual).
    /// Blank own names never match.
    public func mentionsOwner(ownName: String?) -> Bool {
        guard let own = ownName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !own.isEmpty
        else { return false }
        guard let raw, !raw.isEmpty else { return false }
        return Mentions.mentionsOwner(
            spans: Mentions.parseSpans(content: raw),
            ownerMRI: nil, ownerDisplayName: own)
    }
}
