// MessageRender.swift — om-convrich lane: rich bubble text + day sections.
//
// Rendering model: core ships stripped `content` (ost strip_html) plus the
// unstripped `raw` HTML. We render from `content` and mine `raw` for span
// positions (mentions, code blocks) — never render raw HTML directly, so
// bubble colors stay in control (no black-on-blue from HTML defaults).
import Foundation

/// Pure rendering helpers. No view code: the AttributedString builder
/// emits semantic attributes only (MessageTextAttributes.swift).
public enum MessageRender {
    // MARK: - Entity decoding (mirrors ost strip_html's entity list)

    private static let entities: [(String, String)] = [
        ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
        ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " "),
    ]

    public static func decodeEntities(_ s: String) -> String {
        var out = s
        for (e, c) in entities { out = out.replacingOccurrences(of: e, with: c) }
        return out
    }

    // MARK: - Raw-HTML mining

    /// Names inside `<at …>Name</at>` mention tags plus Teams
    /// `<span itemtype="…Mention" …>Name</span>` mention spans,
    /// entity-decoded, in SOURCE order (one shared ordering for the
    /// owner gate and the highlight miner — never type-concatenated).
    /// Live history ships spans (verified 2026-09-24: no `<at>`, no `@`
    /// sigil, sometimes one person split across two spans); demo seeds
    /// `<at>`. Both highlight identically.
    public static func mentions(fromRaw raw: String?) -> [String] {
        guard let raw else { return [] }
        var out: [String] = []
        for m in Mentions.parseSpans(content: raw) where !m.mention.displayName.isEmpty {
            if !out.contains(m.mention.displayName) { out.append(m.mention.displayName) }
        }
        return out
    }

    /// Inner text of `<pre>…</pre>` code blocks, tags stripped, decoded.
    public static func codeBlocks(fromRaw raw: String?) -> [String] {
        guard let raw else { return [] }
        return innerTexts(of: "pre", in: raw)
            .map { decodeEntities(stripTags($0)).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// End of the tag opening at `open` (the `<`), respecting quoted
    /// attribute values (a `>` inside quotes never ends the tag). Nil
    /// when the tag never terminates. Shared by every miner below.
    static func tagEnd(in s: Substring, open: String.Index) -> String.Index? {
        var i = s.index(after: open)
        var quote: Character? = nil
        while i < s.endIndex {
            let c = s[i]
            if let q = quote {
                if c == q { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == ">" {
                return i
            }
            i = s.index(after: i)
        }
        return nil
    }

    /// Exact tag-name boundary after a `"<" + tag` prefix: whitespace,
    /// `/` or `>` — never another name character (`<at` matches `<at `
    /// and `<at>`, never `<attachment`).
    static func tagBoundary(_ s: Substring, after prefixEnd: String.Index) -> Bool {
        guard prefixEnd < s.endIndex else { return false }
        let c = s[prefixEnd]
        return c == ">" || c.isWhitespace || c == "/"
    }

    /// Text between `<tag …>` and `</tag>` (case-insensitive tag name,
    /// exact boundaries both ends: `<at` never matches `<attachment`,
    /// and a `>` inside a quoted attribute never ends the open tag).
    static func innerTexts(of tag: String, in html: String) -> [String] {
        var out: [String] = []
        var rest = html[...]
        let open = "<" + tag, close = "</" + tag
        while let s = rest.range(of: open, options: .caseInsensitive) {
            let nb = rest.index(s.lowerBound, offsetBy: open.count, limitedBy: rest.endIndex)
                ?? rest.endIndex
            guard tagBoundary(rest, after: nb),
                  let gt = tagEnd(in: rest, open: s.lowerBound)
            else {
                if nb >= rest.endIndex { break }
                rest = rest[rest.index(after: s.lowerBound)...]
                continue
            }
            // Exact close: skip `</at…>` opens that are really longer
            // names (`</attachment>` is not `</at>`).
            var csearch = rest[rest.index(after: gt)...]
            var inner: Substring? = nil
            while let c = csearch.range(of: close, options: .caseInsensitive) {
                let cb = csearch.index(c.lowerBound, offsetBy: close.count, limitedBy: csearch.endIndex)
                    ?? csearch.endIndex
                guard tagBoundary(csearch, after: cb) else {
                    csearch = csearch[csearch.index(after: c.lowerBound)...]
                    continue
                }
                guard let cend = tagEnd(in: csearch, open: c.lowerBound) else { break }
                inner = rest[rest.index(after: gt) ..< c.lowerBound]
                rest = csearch[csearch.index(after: cend)...]
                break
            }
            guard let found = inner else { break }
            out.append(String(found))
        }
        return out
    }

    /// Block tags whose boundaries separate words (mirrors ost
    /// strip_html; keep the lists in sync).
    private static let blockTags: Set<String> = [
        "p", "div", "br", "section", "article", "header", "footer",
        "h1", "h2", "h3", "h4", "h5", "h6",
        "ul", "ol", "li", "dl", "dt", "dd",
        "table", "tr", "td", "th",
        "blockquote", "pre", "hr",
    ]

    /// Tag stripper mirroring ost strip_html (no entity decoding).
    /// Spacing-aware (om-chatnames): block boundaries become one space
    /// so `</p><p>` never glues words; inline tags vanish silently.
    public static func stripTags(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var tag = ""
        var inTag = false
        var pendingSpace = false
        for ch in s {
            if inTag {
                if ch == ">" {
                    inTag = false
                    var body = tag
                    if body.hasPrefix("/") { body.removeFirst() }
                    let name = body.prefix(while: { !$0.isWhitespace && $0 != "/" }).lowercased()
                    if blockTags.contains(name) { pendingSpace = true }
                    tag = ""
                } else {
                    tag.append(ch)
                }
            } else if ch == "<" {
                inTag = true
            } else {
                if pendingSpace {
                    pendingSpace = false
                    if !out.isEmpty, let last = out.last,
                       !last.isWhitespace, !ch.isWhitespace
                    {
                        out.append(" ")
                    }
                }
                out.append(ch)
            }
        }
        return out
    }

    // MARK: - Day sections

    /// "2026-09-22T12:53:06…" -> local "2026-09-22" (fid-time D8: parsed
    /// to a Date, day boundary in `timeZone`, not the UTC slice).
    /// Garbage keeps the legacy prefix/passthrough contract.
    public static func dayKey(_ iso: String, timeZone: TimeZone = .current) -> String {
        let t = iso.trimmingCharacters(in: .whitespaces)
        if let d = TeamsTime.parseISO(t) {
            return TeamsTime.dayKey(d, timeZone: timeZone)
        }
        guard t.count >= 10 else { return t }
        let k = String(t.prefix(10))
        return k.count == 10 && k[k.index(k.startIndex, offsetBy: 4)] == "-"
            ? k : t
    }

    /// "2026-09-22" -> "Today" / "Yesterday" / "Sep 22, 2026".
    public static func dayLabel(_ key: String) -> String {
        let cal = Calendar.current
        guard let d = dayFormats.date(from: key) else { return key.isEmpty ? "Unknown date" : key }
        if cal.isDateInToday(d) { return "Today" }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        return dayFormats.print(d)
    }

    /// Shared day formatters (om-s6-renderparse): one locked pair replaces
    /// the per-call allocs. Timezone refreshes per call (travel-safe);
    /// locale stays default (same strings as before).
    private static let dayFormats = DayFormatBox()

    public struct DaySection: Sendable {
        public let key: String
        public let label: String
        public let messages: [ChatMessage]
    }

    /// Chronological messages -> day groups, order preserved. Memoized on
    /// the last input plus the memo scope (time zone + local day): repeat
    /// body-evals with unchanged messages reuse the previous sections
    /// (same values, no recompute); a zone hop or rollover recomputes.
    public static func daySections(_ messages: [ChatMessage]) -> [DaySection] {
        let tz = TimeZone.current.identifier
        let today = TeamsTime.dayKey(Date(), timeZone: .current)
        renderLock.lock()
        if let prev = sectionsInput, prev == messages,
           sectionsTZ == tz, sectionsDay == today
        {
            let hit = sectionsOutput
            renderLock.unlock()
            return hit
        }
        renderLock.unlock()
        let out = daySectionsUncached(messages)
        renderLock.lock()
        sectionComputes += 1
        sectionsInput = messages
        sectionsOutput = out
        sectionsTZ = tz
        sectionsDay = today
        renderLock.unlock()
        return out
    }

    /// O(n) grouping: one pass into per-day buckets, one label per day.
    /// Same output as the old copy-per-append loop (labels are pure).
    static func daySectionsUncached(_ messages: [ChatMessage]) -> [DaySection] {
        var keys: [String] = []
        var buckets: [[ChatMessage]] = []
        for m in messages {
            let k = dayKey(m.timestamp)
            if keys.last == k {
                buckets[buckets.count - 1].append(m)
            } else {
                keys.append(k)
                buckets.append([m])
            }
        }
        return zip(keys, buckets).map { key, msgs in
            DaySection(key: key, label: dayLabel(key), messages: msgs)
        }
    }

    // MARK: - Render-parse memo (om-s6-renderparse)

    /// Cap across the parse dicts (bubble text, images, bot posts, styled
    /// bodies). Overflow drops everything (cheap rebuild, bounded memory).
    static let maxRenderCacheEntries = 1000

    private static let renderLock = NSLock()
    private struct TextEntry {
        let content: String
        let raw: String?
        let replyTo: String?
        let text: String
    }

    private struct StyledKey: Hashable {
        let text: String
        let raw: String?
        let own: String?
        /// The plain-text fallback reads this set, so it is key material:
        /// the same text styles differently as the name pool changes.
        let known: Set<String>
    }

    private static var bubbleTextCache: [String: TextEntry] = [:]
    private static var imagesCache: [String: [RichImage]] = [:]
    private static var botPostsCache: [String: [BotPost]] = [:]
    private static var styledCache: [StyledKey: AttributedString] = [:]
    private static var sectionsInput: [ChatMessage]?
    private static var sectionsOutput: [DaySection] = []
    /// Memo scope: the grouping depends on the local day boundary, so a
    /// time-zone hop or a midnight rollover must recompute even for
    /// identical messages ("Today" must not persist tomorrow).
    private static var sectionsTZ: String = ""
    private static var sectionsDay: String = ""

    /// Actual computes, excluding cache hits (perf-guard tests only).
    static var bubbleTextComputes = 0
    static var imagesComputes = 0
    static var botPostsComputes = 0
    static var styledComputes = 0
    static var sectionComputes = 0

    /// (text, images, posts, styled, sections) compute counts.
    static func renderStats() -> (Int, Int, Int, Int, Int) {
        renderLock.lock()
        defer { renderLock.unlock() }
        return (
            bubbleTextComputes, imagesComputes, botPostsComputes,
            styledComputes, sectionComputes)
    }

    /// Entries held across the parse dicts (cap-guard tests only).
    static func renderCacheCount() -> Int {
        renderLock.lock()
        defer { renderLock.unlock() }
        return bubbleTextCache.count + imagesCache.count
            + botPostsCache.count + styledCache.count
    }

    /// Drop every cached parse + zero the counters (tests only).
    static func resetRenderCaches() {
        renderLock.lock()
        defer { renderLock.unlock() }
        bubbleTextCache.removeAll()
        imagesCache.removeAll()
        botPostsCache.removeAll()
        styledCache.removeAll()
        sectionsInput = nil
        sectionsOutput = []
        sectionsTZ = ""
        sectionsDay = ""
        bubbleTextComputes = 0
        imagesComputes = 0
        botPostsComputes = 0
        styledComputes = 0
        sectionComputes = 0
    }

    /// Caller holds `renderLock`. Overflow clears all (sections included).
    private static func evictRenderCachesLocked() {
        let n = bubbleTextCache.count + imagesCache.count
            + botPostsCache.count + styledCache.count
        guard n >= maxRenderCacheEntries else { return }
        bubbleTextCache.removeAll()
        imagesCache.removeAll()
        botPostsCache.removeAll()
        styledCache.removeAll()
        sectionsInput = nil
        sectionsOutput = []
        sectionsTZ = ""
        sectionsDay = ""
    }

    // MARK: - Span ranges over plain content

    /// Ranges of `needle` occurrences (literal, case-sensitive).
    static func ranges(of needle: String, in hay: String) -> [Range<String.Index>] {
        guard !needle.isEmpty else { return [] }
        var out: [Range<String.Index>] = []
        var rest = hay.startIndex ..< hay.endIndex
        while let r = hay.range(of: needle, range: rest) {
            out.append(r)
            rest = r.upperBound ..< hay.endIndex
        }
        return out
    }

    /// `code` spans: single-backtick pairs, no newlines inside.
    public static func backtickSpans(in text: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        var rest = text.startIndex ..< text.endIndex
        while let open = text.range(of: "`", range: rest) {
            let after = open.upperBound ..< text.endIndex
            guard let shut = text.range(of: "`", range: after) else { break }
            let inner = open.upperBound ..< shut.lowerBound
            if !text[inner].isEmpty, !text[inner].contains("\n") { out.append(inner) }
            rest = shut.upperBound ..< text.endIndex
        }
        return out
    }

    /// Tick-stripped text + the code ranges in the STRIPPED coordinates.
    /// Only valid spans (per `backtickSpans`) lose their ticks; stray
    /// ticks (unbalanced, empty, newline-spanning) stay literal so the
    /// bubble never eats user text. The styled builder runs every span
    /// miner on `clean`, so ticks vanish from display while plain-text
    /// paths (copy, quote previews) keep the source untouched.
    public static func stripBackticks(_ text: String) -> (clean: String, spans: [Range<String.Index>]) {
        let inners = backtickSpans(in: text)
        guard !inners.isEmpty else { return (text, []) }
        var clean = ""
        clean.reserveCapacity(text.count)
        var spans: [Range<String.Index>] = []
        var cursor = text.startIndex
        for inner in inners {
            clean += text[cursor ..< text.index(before: inner.lowerBound)]
            let start = clean.endIndex
            clean += text[inner]
            spans.append(start ..< clean.endIndex)
            cursor = text.index(after: inner.upperBound)
        }
        clean += text[cursor...]
        return (clean, spans)
    }

    // MARK: - Emphasis spans (COMPOSER-A)

    /// Marker table, parse priority first: `**` beats `*`, so `***x***`
    /// reads as bold (same priority as the composer toggle + wire).
    static let emphMarkerKinds: [(marker: String, kind: EmphKind)] = [
        ("**", .bold), ("~~", .strike), ("__", .underline), ("*", .italic),
    ]

    /// Non-overlapping emphasis matches in `text`: marker pairs with
    /// non-space edges and no newlines inside. Any match touching
    /// `excluding` (code spans) is skipped, as is any match overlapping
    /// an earlier (higher-priority) match — no nesting, one attribute
    /// per run.
    static func emphMatches(in text: String, excluding: [Range<String.Index>])
        -> [(kind: EmphKind, content: Range<String.Index>,
             opener: Range<String.Index>, closer: Range<String.Index>)]
    {
        var claimed: [Range<String.Index>] = []
        var out: [(kind: EmphKind, content: Range<String.Index>,
                   opener: Range<String.Index>, closer: Range<String.Index>)] = []
        for (m, kind) in emphMarkerKinds {
            var i = text.startIndex
            while i < text.endIndex {
                guard let o = text.range(of: m, range: i ..< text.endIndex) else { break }
                let afterOpen = o.upperBound
                guard afterOpen < text.endIndex, !text[afterOpen].isWhitespace else {
                    i = text.index(after: o.lowerBound)
                    continue
                }
                var found: Range<String.Index>? = nil
                var c = afterOpen
                while let cc = text.range(of: m, range: c ..< text.endIndex) {
                    let content = afterOpen ..< cc.lowerBound
                    let whole = o.lowerBound ..< cc.upperBound
                    // A single marker never spans a doubled edge
                    // ("** not bold **" is not italic with "*" trims).
                    let doubledEdge = m.count == 1 && text[content].hasPrefix(m) && text[content].hasSuffix(m)
                    if !content.isEmpty, !doubledEdge,
                       !text[text.index(before: cc.lowerBound)].isWhitespace,
                       !text[content].contains(where: \.isNewline),
                       !excluding.contains(where: { whole.overlaps($0) }),
                       !claimed.contains(where: { whole.overlaps($0) })
                    {
                        found = cc
                        break
                    }
                    c = text.index(after: cc.lowerBound)
                }
                guard let cc = found else {
                    i = text.index(after: o.lowerBound)
                    continue
                }
                let whole = o.lowerBound ..< cc.upperBound
                claimed.append(whole)
                out.append((kind: kind, content: afterOpen ..< cc.lowerBound, opener: o, closer: cc))
                i = cc.upperBound
            }
        }
        return out
    }

    /// Strips backtick ticks (valid spans only) and emphasis markers in
    /// ONE pass, so the returned `code` and `emph` ranges share the
    /// `clean` coordinates. `<pre>` content (`preRanges`, mined on the
    /// same input) is excluded from emphasis like backtick spans are.
    /// Markers vanish from display text exactly like ticks do; plain-text
    /// paths (copy, quote previews) keep the source untouched.
    static func stripInlineMarkup(_ text: String, preRanges: [Range<String.Index>] = [])
        -> (clean: String, code: [Range<String.Index>], emph: [(range: Range<String.Index>, kind: EmphKind)])
    {
        let ticks = backtickSpans(in: text)
        var tickWholes: [Range<String.Index>] = []
        var removed: [Range<String.Index>] = []
        for inner in ticks {
            let open = text.index(before: inner.lowerBound) ..< inner.lowerBound
            let shut = inner.upperBound ..< text.index(after: inner.upperBound)
            tickWholes.append(open.lowerBound ..< shut.upperBound)
            removed.append(open)
            removed.append(shut)
        }
        let matches = emphMatches(in: text, excluding: tickWholes + preRanges)
        for m in matches {
            removed.append(m.opener)
            removed.append(m.closer)
        }
        removed.sort { $0.lowerBound < $1.lowerBound }
        // Tagged content (disjoint from every removed range by construction).
        var tags: [(range: Range<String.Index>, kind: EmphKind?)] =
            ticks.map { ($0, nil) } + matches.map { ($0.content, $0.kind) }
        tags.sort { $0.range.lowerBound < $1.range.lowerBound }
        var clean = ""
        clean.reserveCapacity(text.count)
        var cleanCount = 0
        var tagged: [(start: Int, end: Int, kind: EmphKind?)] = []
        var openStart: Int? = nil
        var openKind: EmphKind? = nil
        var i = text.startIndex
        var ri = 0
        var ti = 0
        while i < text.endIndex {
            if ri < removed.count, i >= removed[ri].lowerBound {
                if i < removed[ri].upperBound { i = removed[ri].upperBound }
                ri += 1
                continue
            }
            if ti < tags.count, i == tags[ti].range.lowerBound {
                openStart = cleanCount
                openKind = tags[ti].kind
            }
            clean.append(text[i])
            cleanCount += 1
            i = text.index(after: i)
            if let s = openStart, ti < tags.count, i == tags[ti].range.upperBound {
                tagged.append((start: s, end: cleanCount, kind: openKind))
                openStart = nil
                openKind = nil
                ti += 1
            }
        }
        func at(_ off: Int) -> String.Index { clean.index(clean.startIndex, offsetBy: off) }
        var code: [Range<String.Index>] = []
        var emph: [(range: Range<String.Index>, kind: EmphKind)] = []
        for t in tagged {
            let r = at(t.start) ..< at(t.end)
            if let k = t.kind { emph.append((range: r, kind: k)) } else { code.append(r) }
        }
        return (clean: clean, code: code, emph: emph)
    }

    // MARK: - AttributedString builder

    /// Semantic body: mention spans tagged `mention` (`.own` for the
    /// owner, else `.other`), code blocks + backtick spans tagged
    /// `codeRole` (+ `codeToken` syntax buckets), URLs tagged `link`.
    /// No fonts or colors — the UI maps these (MessageTextAttributes).
    /// Runs over `renderText` (shortcodes expanded), so spans land on what
    /// the bubble shows. `highlighting` names the owner; nil (or blank)
    /// marks every mention `.other`.
    public static func attributedBody(for message: ChatMessage, highlighting ownName: String? = nil) -> AttributedString {
        return attributedBody(text: renderText(for: message), raw: message.raw, highlighting: ownName)
    }

    /// One mined mention name against the owner name: trimmed, one
    /// leading `@` stripped (mined `<at>@Name</at>` inner text carries
    /// the sigil; the owner name never does), case-insensitive.
    /// Blank owners — or blank bare names — never match.
    public static func isOwnerMention(_ name: String, ownName: String?) -> Bool {
        guard let own = ownName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !own.isEmpty
        else { return false }
        let bare = Mentions.bareName(name)
        return !bare.isEmpty && bare.caseInsensitiveCompare(own) == .orderedSame
    }

    /// Styled body over explicit text. The bubble passes `bubbleText`
    /// (bot posts drop attachment-block prose), so spans land on what
    /// the bubble shows; miners still read `raw`. Memoized on the full
    /// inputs plus the name pool (the fallback reads it): repeat
    /// body-evals reuse the styled value.
    public static func attributedBody(text: String, raw: String?, highlighting ownName: String? = nil) -> AttributedString {
        let key = StyledKey(text: text, raw: raw, own: ownName, known: knownNamesSnapshot())
        renderLock.lock()
        if let hit = styledCache[key] {
            renderLock.unlock()
            return hit
        }
        renderLock.unlock()
        let out = attributedBodyUncached(text: text, raw: raw, highlighting: ownName)
        renderLock.lock()
        styledComputes += 1
        evictRenderCachesLocked()
        styledCache[key] = out
        renderLock.unlock()
        return out
    }

    /// One shared link detector (NSRegularExpression matching is
    /// thread-safe; construction is the expensive part).
    private static let sharedLinkDetector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func attributedBodyUncached(text: String, raw: String?, highlighting ownName: String? = nil) -> AttributedString {
        // Fenced blocks (top10-code): fence-less messages keep the legacy
        // path below bit-identical; fenced ones split into prose/code
        // segments (fences stripped like backticks, code highlighted).
        if CodeBlocks.containsFence(in: text) {
            return attributedBodyFenced(text: text, raw: raw, highlighting: ownName)
        }
        // Backticks and emphasis markers are markup, not content: every
        // miner below runs on the stripped text, so `code` renders mono
        // and **bold** renders bold, both without markers (COMPOSER-A).
        // Server `<pre>` content is excluded from emphasis like ticks are.
        var preRanges: [Range<String.Index>] = []
        if let raw { for b in codeBlocks(fromRaw: raw) { preRanges += ranges(of: b, in: text) } }
        let stripped = stripInlineMarkup(text, preRanges: preRanges)
        let clean = stripped.clean
        var a = AttributedString(clean)
        func convert(_ r: Range<String.Index>) -> Range<AttributedString.Index>? {
            Range(r, in: a)
        }
        // Code is literal: server `<pre>` content takes no mention wash.
        // Ranges mine `clean` (the miners' own coordinates — `preRanges`
        // above is in `text` coordinates for the emphasis stripper).
        let cleanPre: [Range<String.Index>] = {
            guard let raw else { return [] }
            return codeBlocks(fromRaw: raw).flatMap { ranges(of: $0, in: clean) }
        }()
        func inPre(_ r: Range<String.Index>) -> Bool {
            cleanPre.contains(where: { $0.overlaps(r) })
        }
        // Mentions (<at> tags + Mention spans; fall back to @token scan).
        var names = mentions(fromRaw: raw)
        if names.isEmpty {
            names = mentionTokens(in: clean)
        }
        for (n, r) in mentionRanges(names, in: clean) where !inPre(r) {
            let role: MentionRole = isOwnerMention(n, ownName: ownName) ? .own : .other
            guard let ar = convert(r) else { continue }
            a[ar].mention = role
        }
        // Composer emphasis (markers stripped above).
        for (r, kind) in stripped.emph {
            guard let ar = convert(r) else { continue }
            a[ar].emph = kind
        }
        // Code blocks from <pre> + backtick spans. Server snippets get
        // auto-detected token colors too (top10-code; foreground only,
        // so font/wash pins never shift).
        for b in codeBlocks(fromRaw: raw) {
            for r in ranges(of: b, in: clean) {
                guard let ar = convert(r) else { continue }
                a[ar].codeRole = .preformatted
                applyHighlight(code: String(clean[r]), language: nil, to: &a, base: r, clean: clean)
            }
        }
        for r in stripped.code {
            guard let ar = convert(r) else { continue }
            a[ar].codeRole = .inline
        }
        // URLs (never inside server `<pre>`: code is literal).
        if let det = Self.sharedLinkDetector {
            let ns = clean as NSString
            for m in det.matches(in: clean, range: NSRange(location: 0, length: ns.length)) {
                guard let url = m.url,
                      let r = Range(m.range, in: clean),
                      !inPre(r),
                      let ar = convert(r)
                else { continue }
                a[ar].link = url
            }
        }
        return a
    }

    // MARK: - Fenced code styling (top10-code lane)

    /// Styled body for messages holding ``` fences: prose segments get the
    /// legacy styling (mentions, `<pre>` mono, `ticks`, links); code
    /// segments get mono + syntax colors and NOTHING else (no mention
    /// bolds, no link underlines, no shortcode expansion — code is
    /// literal). Concatenated in order; fence lines never display (the
    /// content keeps them, so Copy/forward stay faithful).
    static func attributedBodyFenced(text: String, raw: String?, highlighting ownName: String?) -> AttributedString {
        var out = AttributedString("")
        for seg in CodeBlocks.segments(in: text) {
            switch seg.kind {
            case .prose:
                out += attributedProseSegment(seg.text, raw: raw, highlighting: ownName)
            case .code:
                out += attributedCodeSegment(seg.text, language: seg.language)
            }
        }
        return out
    }

    /// Legacy styling over one prose segment (same miners as the
    /// fence-less path, scoped to the segment).
    static func attributedProseSegment(_ text: String, raw: String?, highlighting ownName: String?) -> AttributedString {
        var preRanges: [Range<String.Index>] = []
        if let raw { for b in codeBlocks(fromRaw: raw) { preRanges += ranges(of: b, in: text) } }
        let stripped = stripInlineMarkup(text, preRanges: preRanges)
        let clean = stripped.clean
        var a = AttributedString(clean)
        func convert(_ r: Range<String.Index>) -> Range<AttributedString.Index>? {
            Range(r, in: a)
        }
        // Server `<pre>` content is literal: mention/link miners skip it
        // (clean coordinates, like the mono pass below).
        let cleanPre: [Range<String.Index>] = {
            guard let raw else { return [] }
            return codeBlocks(fromRaw: raw).flatMap { ranges(of: $0, in: clean) }
        }()
        func inPre(_ r: Range<String.Index>) -> Bool {
            cleanPre.contains(where: { $0.overlaps(r) })
        }
        var names = mentions(fromRaw: raw)
        if names.isEmpty {
            names = mentionTokens(in: clean)
        }
        for (n, r) in mentionRanges(names, in: clean) where !inPre(r) {
            let role: MentionRole = isOwnerMention(n, ownName: ownName) ? .own : .other
            guard let ar = convert(r) else { continue }
            a[ar].mention = role
        }
        for (r, kind) in stripped.emph {
            guard let ar = convert(r) else { continue }
            a[ar].emph = kind
        }
        // Server `<pre>` snippets: same mono as the fence-less path,
        // plus auto-detected token colors (foreground only).
        for b in codeBlocks(fromRaw: raw) {
            for r in ranges(of: b, in: clean) {
                guard let ar = convert(r) else { continue }
                a[ar].codeRole = .preformatted
                applyHighlight(code: String(clean[r]), language: nil, to: &a, base: r, clean: clean)
            }
        }
        for r in stripped.code {
            guard let ar = convert(r) else { continue }
            a[ar].codeRole = .inline
        }
        if let det = Self.sharedLinkDetector {
            let ns = clean as NSString
            for m in det.matches(in: clean, range: NSRange(location: 0, length: ns.length)) {
                guard let url = m.url,
                      let r = Range(m.range, in: clean),
                      !inPre(r),
                      let ar = convert(r)
                else { continue }
                a[ar].link = url
            }
        }
        return a
    }

    /// One fenced code block: whole range `codeRole = .block` + highlight
    /// tokens (no mention/link attributes inside code).
    /// Empty code → empty string.
    static func attributedCodeSegment(_ code: String, language: String?) -> AttributedString {
        var a = AttributedString(code)
        guard !code.isEmpty else { return a }
        guard let whole = Range(code.startIndex ..< code.endIndex, in: a) else { return a }
        a[whole].codeRole = .block
        applyHighlight(code: code, language: language, to: &a, base: code.startIndex ..< code.endIndex, clean: code)
        return a
    }

    /// Tag `CodeHighlight` tokens for `code` onto `target` (`.plain`
    /// runs stay untagged). `base`
    /// is `code`'s range inside `clean` (same string for code segments, a
    /// `<pre>`-matched subrange for prose). Runs concatenate to `code`
    /// exactly, so walking by run length never misaligns; any failure
    /// inside the engine degrades to `.plain` (untagged).
    static func applyHighlight(
        code: String, language: String?,
        to target: inout AttributedString,
        base: Range<String.Index>, clean: String
    ) {
        guard !code.isEmpty else { return }
        var cursor = base.lowerBound
        for run in CodeHighlight.runs(code: code, language: language) {
            guard !run.text.isEmpty else { continue }
            let next = clean.index(cursor, offsetBy: run.text.count, limitedBy: base.upperBound)
                ?? base.upperBound
            if run.token != .plain,
               let ar = Range(cursor ..< next, in: target)
            {
                target[ar].codeToken = run.token
            }
            cursor = next
        }
    }

    // MARK: - Rich media (om-richmedia lane)

    /// One `<img>` mined from raw message HTML.
    public struct RichImage: Sendable, Equatable, Identifiable {
        public var id: String { url }
        public let url: String
        public let alt: String
        /// Emoticon art: explicit w/h ≤ 32, an emoticon marker attr, or a
        /// shortcode alt like `(smile)`. Renders small, not as a photo.
        public let isEmoticon: Bool

        public init(url: String, alt: String = "", isEmoticon: Bool = false) {
            self.url = url
            self.alt = alt
            self.isEmoticon = isEmoticon
        }
    }

    /// `<img …>` tags in raw HTML, in order. Tags without `src` are dropped.
    /// Tag/attr names are case-insensitive; values may be double-quoted,
    /// single-quoted, or bare. `alt` is entity-decoded.
    public static func images(fromRaw raw: String?) -> [RichImage] {
        guard let raw else { return [] }
        renderLock.lock()
        if let hit = imagesCache[raw] {
            renderLock.unlock()
            return hit
        }
        renderLock.unlock()
        let out = imagesUncached(fromRaw: raw)
        renderLock.lock()
        imagesComputes += 1
        evictRenderCachesLocked()
        imagesCache[raw] = out
        renderLock.unlock()
        return out
    }

    static func imagesUncached(fromRaw raw: String) -> [RichImage] {
        imgTags(in: raw).compactMap { tag in
            let attrs = attributes(of: tag)
            guard let src = attrs["src"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !src.isEmpty
            else { return nil }
            return RichImage(
                url: decodeEntities(src),
                alt: decodeEntities(attrs["alt"] ?? ""),
                isEmoticon: isEmoticonTag(attrs))
        }
    }

    // MARK: - Stickers (lane stickers)

    /// One official-client sticker mined from raw message HTML: the
    /// `<img>` inside the `<readonly
    /// itemtype="http://schema.skype.com/Sticker">` wrapper. Plain
    /// `<img>` photos are not stickers. `label` is the img alt, else
    /// the wrapper's aria-label/title (entity-decoded); `width`/`height`
    /// are the img attrs when both parse positive.
    public struct StickerInfo: Sendable, Equatable {
        public let url: String
        public let label: String
        public let width: Int?
        public let height: Int?

        public init(url: String, label: String, width: Int? = nil, height: Int? = nil) {
            self.url = url
            self.label = label
            self.width = width
            self.height = height
        }
    }

    /// The sticker in `raw`, if any. Mining stays inside the sticker
    /// wrapper span so a quoted photo's alt never poses as the label:
    /// the scope is the `<readonly>` block HOLDING the sticker marker,
    /// not the first wrapper in the blob.
    public static func sticker(fromRaw raw: String?) -> StickerInfo? {
        guard let raw,
              let marker = raw.range(of: "skype.com/sticker", options: .caseInsensitive)
        else { return nil }
        let scope: String = {
            guard let s = raw[..<marker.lowerBound].range(
                of: "<readonly", options: [.caseInsensitive, .backwards]),
                let tailEnd = raw[s.lowerBound...].range(
                    of: "</readonly>", options: .caseInsensitive),
                tailEnd.lowerBound >= marker.lowerBound
            else { return raw }
            return String(raw[s.lowerBound ..< tailEnd.upperBound])
        }()
        let tags = imgTags(in: scope)
        guard let tag = tags.first else { return nil }
        let attrs = attributes(of: tag)
        guard let src = attrs["src"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !src.isEmpty
        else { return nil }
        let wrapAttrs: [String: String] = {
            guard let s = scope.range(of: "<readonly", options: .caseInsensitive),
                  let gt = scope[s.lowerBound...].firstIndex(of: ">")
            else { return [:] }
            return attributes(of: String(scope[s.lowerBound...gt]))
        }()
        let label = [attrs["alt"], wrapAttrs["aria-label"], wrapAttrs["title"]]
            .compactMap { $0.map(decodeEntities)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "Sticker"
        func dim(_ k: String) -> Int? {
            guard let v = attrs[k]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let n = Int(v), n > 0
            else { return nil }
            return n
        }
        return StickerInfo(url: decodeEntities(src), label: label, width: dim("width"), height: dim("height"))
    }

    /// List/chat preview for image-only bubbles: stickers show their
    /// label (`[Sticker: Party!]`); photos stay imageless (nil).
    public static func stickerPreview(forRaw raw: String?) -> String? {
        guard let s = sticker(fromRaw: raw) else { return nil }
        return "[Sticker: \(s.label)]"
    }

    /// Raw `<img …>` tag spans: exact open boundary (`<image>` never
    /// matches) with quote-aware close. Unterminated tails are dropped
    /// (same as before).
    static func imgTags(in html: String) -> [String] {
        var out: [String] = []
        var rest = html[...]
        while let s = rest.range(of: "<img", options: .caseInsensitive) {
            let nb = rest.index(s.lowerBound, offsetBy: 4, limitedBy: rest.endIndex)
                ?? rest.endIndex
            guard tagBoundary(rest, after: nb),
                  let gt = tagEnd(in: rest, open: s.lowerBound)
            else {
                if nb >= rest.endIndex { break }
                rest = rest[rest.index(after: s.lowerBound)...]
                continue
            }
            out.append(String(rest[s.lowerBound ... gt]))
            rest = rest[rest.index(after: gt)...]
        }
        return out
    }

    /// Attr map of one tag (names lowercased). Tolerates missing values.
    static func attributes(of tag: String) -> [String: String] {
        var attrs: [String: String] = [:]
        var i = tag.startIndex
        // Skip "<tagname" (any tag: img, a, attachment, ...).
        if tag.hasPrefix("<") {
            i = tag.index(after: i)
            while i < tag.endIndex, tag[i].isLetter || tag[i].isNumber {
                i = tag.index(after: i)
            }
        }
        func skipSpace() {
            // Whitespace only: a `/` is a value character (unquoted
            // `/path` keeps its slash) or a self-close handled by the
            // junk-char skip below — never gap filler.
            while i < tag.endIndex, tag[i].isWhitespace { i = tag.index(after: i) }
        }
        while i < tag.endIndex {
            skipSpace()
            guard i < tag.endIndex, tag[i] != ">" else { break }
            let ns = i
            while i < tag.endIndex, tag[i].isLetter || tag[i].isNumber || tag[i] == "-" || tag[i] == "_" || tag[i] == ":" {
                i = tag.index(after: i)
            }
            let name = String(tag[ns ..< i]).lowercased()
            guard !name.isEmpty else {
                // Junk char (e.g. `?`): skip one, keep scanning.
                i = tag.index(after: i)
                continue
            }
            skipSpace()
            var value = ""
            if i < tag.endIndex, tag[i] == "=" {
                i = tag.index(after: i)
                skipSpace()
                if i < tag.endIndex, tag[i] == "\"" || tag[i] == "'" {
                    let q = tag[i]
                    i = tag.index(after: i)
                    let vs = i
                    while i < tag.endIndex, tag[i] != q { i = tag.index(after: i) }
                    value = String(tag[vs ..< i])
                    if i < tag.endIndex { i = tag.index(after: i) }
                } else {
                    let vs = i
                    while i < tag.endIndex, !tag[i].isWhitespace, tag[i] != ">", tag[i] != "\"", tag[i] != "'" {
                        i = tag.index(after: i)
                    }
                    value = String(tag[vs ..< i])
                }
            }
            attrs[name] = value
        }
        return attrs
    }

    /// Emoticon iff explicit w/h both ≤ 32, an emoticon marker attr, or a
    /// `(code)` alt. Percent/other non-integer sizes never count as small.
    static func isEmoticonTag(_ attrs: [String: String]) -> Bool {
        if let w = attrs["width"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }),
           let h = attrs["height"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }),
           w <= 32, h <= 32
        {
            return true
        }
        for k in ["class", "itemtype", "type", "emoticon"] {
            if let v = attrs[k]?.lowercased(), v.contains("emoticon") { return true }
        }
        if let alt = attrs["alt"]?.trimmingCharacters(in: .whitespaces),
           alt.count >= 3, alt.hasPrefix("("), alt.hasSuffix(")")
        {
            return true
        }
        return false
    }

    // MARK: - Emoji (unicode native + Teams/Skype `(code)` shortcodes)

    /// Classic Teams/Skype picker shortcuts. Unknown codes pass through
    /// untouched (never mangle prose like `(see note)`).
    public static let emojiShortcodes: [String: String] = [
        "smile": "🙂", "bigsmile": "😁", "laugh": "😄", "wink": "😉",
        "sad": "😞", "cry": "😢", "tears": "😂", "angry": "😠",
        "cool": "😎", "nerd": "🤓", "surprised": "😮", "shock": "😲",
        "confused": "😕", "thinking": "🤔", "kiss": "😘", "sleepy": "😴",
        "sleep": "😴", "sick": "🤢", "devil": "😈", "angel": "😇",
        "ghost": "👻", "skull": "💀", "clown": "🤡",
        "heart": "❤️", "hearts": "💕", "brokenheart": "💔", "like": "👍",
        "thumbsup": "👍", "y": "👍", "dislike": "👎", "thumbsdown": "👎",
        "n": "👎", "clap": "👏", "pray": "🙏", "muscle": "💪",
        "handshake": "🤝", "wave": "👋", "eyes": "👀", "fire": "🔥",
        "star": "⭐", "check": "✅", "party": "🥳", "tada": "🎉",
        "gift": "🎁", "cake": "🎂", "coffee": "☕", "beer": "🍺",
        "rocket": "🚀", "sun": "☀️", "moon": "🌙", "rainbow": "🌈",
        "bell": "🔔", "dance": "💃", "punch": "👊", "fistbump": "🤜",
    ]

    /// What the bubble shows: `content` with `(code)` shortcodes expanded to
    /// unicode. Native unicode passes through. Backtick spans are left
    /// alone, so `` `(smile)` `` stays literal — as is server `<pre>`
    /// content (code is literal: the same exclusion fences get, mined on
    /// the same input the display builder excludes).
    public static func renderText(for message: ChatMessage) -> String {
        guard let raw = message.raw else { return expandShortcodes(message.content) }
        let pre = codeBlocks(fromRaw: raw).flatMap { ranges(of: $0, in: message.content) }
        return expandShortcodes(message.content, excluding: pre)
    }

    public static func expandShortcodes(_ text: String) -> String {
        expandShortcodes(text, excluding: [])
    }

    /// Shortcode expansion with extra literal ranges (server `<pre>`
    /// content from the display path: code is literal everywhere, not
    /// just inside fences/ticks).
    static func expandShortcodes(_ text: String, excluding extra: [Range<String.Index>]) -> String {
        // Exclusion ranges: backtick spans widened to swallow the ticks,
        // plus fenced code blocks (top10-code: `(code)` inside code stays
        // literal). Sorted, non-overlapping; fences win overlaps.
        let excl = mergeExclusions(
            fences: CodeBlocks.codeRanges(in: text),
            ticks: backtickSpans(in: text).map { r in
                text.index(before: r.lowerBound) ..< text.index(after: r.upperBound)
            },
            extra: extra)
        var out = ""
        out.reserveCapacity(text.count)
        var cursor = text.startIndex
        for r in excl {
            out += expandSegment(String(text[cursor ..< r.lowerBound]))
            out += text[r]
            cursor = r.upperBound
        }
        out += expandSegment(String(text[cursor...]))
        return out
    }

    /// Merge sorted non-overlapping exclusion lists; fence ranges win
    /// (tick spans inside code are redundant — the fence already
    /// excludes them), then extra literal ranges win over ticks.
    static func mergeExclusions(
        fences: [Range<String.Index>], ticks: [Range<String.Index>],
        extra: [Range<String.Index>] = []
    ) -> [Range<String.Index>] {
        if fences.isEmpty, extra.isEmpty { return ticks }
        let keptTicks = ticks.filter { t in
            !fences.contains { $0.overlaps(t) } && !extra.contains { $0.overlaps(t) }
        }
        let keptExtra = extra.filter { e in !fences.contains { $0.overlaps(e) } }
        // Coalesce overlaps (pre ranges mined by name search can nest):
        // the expand walk requires strictly advancing ranges.
        let sorted = (fences + keptTicks + keptExtra).sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for r in sorted {
            if let last = merged.last, r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound ..< max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    /// One `(code)` pass over code-free text. Case-insensitive lookup.
    static func expandSegment(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var i = s.startIndex
        while i < s.endIndex {
            guard s[i] == "(" else { out.append(s[i]); i = s.index(after: i); continue }
            var j = s.index(after: i)
            var count = 0
            while j < s.endIndex, count < 20, s[j].isLetter || s[j].isNumber || s[j] == "_" || s[j] == "+" || s[j] == "-" {
                j = s.index(after: j); count += 1
            }
            if j < s.endIndex, s[j] == ")", count > 0,
               let emoji = emojiShortcodes[String(s[s.index(after: i) ..< j]).lowercased()]
            {
                out += emoji
                i = s.index(after: j)
            } else {
                out.append(s[i]); i = s.index(after: i)
            }
        }
        return out
    }

    /// Display names of people seen in conversations (message senders).
    /// The plain-text mention fallback extends past the first word only
    /// when the following words complete one of these names. Bounded:
    /// the pool resets past the cap (same cliff style as the parse
    /// dicts — stale names simply fall back to first-word matching).
    static let maxKnownNames = 1000
    private static var knownNames: Set<String> = []

    public static func registerKnownNames(_ names: [String]) {
        renderLock.lock()
        if knownNames.count >= maxKnownNames { knownNames.removeAll() }
        for n in names where !n.isEmpty { knownNames.insert(n) }
        renderLock.unlock()
    }

    static func knownNamesSnapshot() -> Set<String> {
        renderLock.lock(); defer { renderLock.unlock() }
        return knownNames
    }

    /// Exact ranges for entity-carried mention names (`<at>` / Mention
    /// spans): each name is placed at its next occurrence after the
    /// previous one, in span order, so only the mentioned occurrences
    /// highlight (a bare "Jordan" elsewhere in the text stays plain).
    /// A name not found after the cursor is searched from the start.
    static func mentionRanges(_ names: [String], in text: String) -> [(String, Range<String.Index>)] {
        var out: [(String, Range<String.Index>)] = []
        var cursor = text.startIndex
        for n in names where !n.isEmpty {
            if let r = text.range(of: n, range: cursor ..< text.endIndex)
                ?? text.range(of: n)
            {
                out.append((n, r))
                if r.upperBound > cursor { cursor = r.upperBound }
            }
        }
        return out
    }

    /// `@Name` tokens when no entities exist (plain-text path, last
    /// resort). Never guesses past the first word: "@Jordan Please
    /// confirm" is "Jordan". The name extends over following words only
    /// when the text there spells a known member display name (longest
    /// match wins), e.g. "@Jordan Fox can you ..." with "Jordan Fox" known.
    static func mentionTokens(in text: String, knownNames: Set<String>? = nil) -> [String] {
        let known = knownNames ?? knownNamesSnapshot()
        var out: [String] = []
        var i = text.startIndex
        while i < text.endIndex {
            guard text[i] == "@" else { i = text.index(after: i); continue }
            let start = text.index(after: i)
            // "a@b.com" is an address, not a mention.
            if i > text.startIndex {
                let prev = text[text.index(before: i)]
                if prev.isLetter || prev.isNumber || prev == "." || prev == "_" { i = start; continue }
            }
            var j = start
            while j < text.endIndex, text[j].isLetter || text[j].isNumber || text[j] == "'" || text[j] == "-" || text[j] == "_" {
                j = text.index(after: j)
            }
            // Trailing apostrophes/hyphens and a possessive "'s" are prose.
            while j > start, text[text.index(before: j)] == "'" || text[text.index(before: j)] == "-" {
                j = text.index(before: j)
            }
            if j > text.index(start, offsetBy: 2, limitedBy: j) ?? j, text[start ..< j].hasSuffix("'s") {
                j = text.index(j, offsetBy: -2)
            }
            guard j > start else { i = start; continue }
            var end = j
            let rest = text[start...]
            var best = 0
            for n in known where n.count > best && rest.hasPrefix(n) {
                let after = text.index(start, offsetBy: n.count)
                // Whole-word match: the name must not run into more letters.
                if after == text.endIndex || !text[after].isLetter { best = n.count }
            }
            if best > 0 { end = text.index(start, offsetBy: best) }
            out.append(String(text[start ..< end]))
            i = end
        }
        return out
    }

    // MARK: - Bot posts (om-botposts lane)

    /// One RSS/bot/card row: a title plus an optional link target.
    /// Mined from `raw` (attachment blocks or card JSON). The bubble
    /// renders one native row per post, so structured posts never
    /// collapse into a blank bubble or a raw JSON blob.
    public struct BotPost: Sendable, Equatable {
        public let title: String
        public let url: String?

        public init(title: String, url: String? = nil) {
            self.title = title
            self.url = url
        }
    }

    /// Card content-type markers (same set as ost `has_card_payload`).
    static let cardMarkers = [
        "o365connector", "adaptivecard", "messagecard",
        "application/vnd.microsoft",
    ]

    /// Max rows per bubble (RSS digests are small; caps a hostile blob).
    static let maxBotRows = 10

    /// Max card-JSON bytes parsed per bubble (hostile-input cap: the
    /// JSON parse walks the whole blob, so bound the input before doing
    /// the work — oversize payloads render as text, never vanish).
    static let maxCardJSONBytes = 262_144

    /// Rows for one message: `<attachment>` blocks first (title + link
    /// mined from each block's inner HTML), else a card-JSON payload
    /// mined for title + URL. Anything else (plain text, images) yields
    /// no rows. Callers pass `message.raw ?? message.content`.
    public static func botPosts(fromRaw raw: String?) -> [BotPost] {
        guard let raw,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return [] }
        renderLock.lock()
        if let hit = botPostsCache[raw] {
            renderLock.unlock()
            return hit
        }
        renderLock.unlock()
        let out = botPostsUncached(fromRaw: raw)
        renderLock.lock()
        botPostsComputes += 1
        evictRenderCachesLocked()
        botPostsCache[raw] = out
        renderLock.unlock()
        return out
    }

    static func botPostsUncached(fromRaw raw: String) -> [BotPost] {
        let blocks = innerTexts(of: "attachment", in: raw)
        if !blocks.isEmpty {
            // Cap BEFORE extraction: only the first rows ever parse
            // (the old prefix-after-compactMap mined every block).
            return blocks.prefix(maxBotRows).compactMap(postFromAttachment).map { $0 }
        }
        // Typed-structure-first: JSON without a card structure yields no
        // rows, so its text is preserved (never suppressed as a card).
        guard raw.utf8.count <= maxCardJSONBytes, isCardPayload(raw) else { return [] }
        return cardPosts(fromJSON: raw)
    }

    /// One attachment block → one row. The first link wins: its anchor
    /// text is the title (stripped block text when the anchor is bare,
    /// the URL itself when that is empty too). Link-less blocks fall
    /// back to their collapsed text; empty blocks are unparseable (nil).
    static func postFromAttachment(_ inner: String) -> BotPost? {
        if let link = links(in: inner).first(where: { !$0.href.isEmpty }) {
            let anchor = link.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = decodeEntities(stripTags(inner))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = !anchor.isEmpty ? anchor : (!stripped.isEmpty ? stripped : link.href)
            return BotPost(title: title, url: link.href)
        }
        let title = decodeEntities(stripTags(inner))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : BotPost(title: String(title.prefix(140)))
    }

    /// `(anchor text, href)` pairs in order. The open match requires a
    /// tag boundary after `<a`, so `<attachment>`/`<at>` never match.
    /// Tag/attr names are case-insensitive; href-less anchors are dropped.
    static func links(in html: String) -> [(text: String, href: String)] {
        var out: [(text: String, href: String)] = []
        var rest = html[...]
        while let s = rest.range(of: "<a", options: .caseInsensitive) {
            let afterA = rest.index(s.lowerBound, offsetBy: 2, limitedBy: rest.endIndex)
            guard let afterA, afterA < rest.endIndex else { break }
            let boundary = rest[afterA]
            guard boundary.isWhitespace || boundary == ">" || boundary == "/" else {
                rest = rest[afterA...]
                continue
            }
            guard let gt = rest[s.upperBound...].firstIndex(of: ">"),
                  let e = rest[gt...].range(of: "</a>", options: .caseInsensitive)
            else { break }
            let open = String(rest[s.lowerBound ... gt])
            let href = attributes(of: open)["href"]?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !href.isEmpty {
                let text = decodeEntities(stripTags(String(
                    rest[rest.index(after: gt) ..< e.lowerBound])))
                out.append((text: text, href: decodeEntities(href)))
            }
            rest = rest[e.upperBound...]
        }
        return out
    }

    /// Trimmed text starting with `{` (a probable JSON payload).
    static func looksLikeJSONObject(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("{") && t.contains("}")
    }

    /// True for card JSON: a JSON object carrying a card content-type
    /// marker ON A CARD STRUCTURE (typed-first: the marker must ride a
    /// `@type`/`type`/`contentType` field or an `attachments` array, not
    /// a prose value — ordinary JSON with `title`/`text` stays prose).
    /// Such blobs never render as bubble text (rows or the placeholder
    /// replace them). Unparseable input is not a payload (preserved
    /// unknowns render as text, never vanish into the placeholder).
    public static func isCardPayload(_ text: String) -> Bool {
        guard looksLikeJSONObject(text) else { return false }
        let lower = text.lowercased()
        guard cardMarkers.contains(where: lower.contains) else { return false }
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return hasCardStructure(json, depth: 6)
    }

    /// Typed card structure: an `attachments` array, or a card marker on
    /// a `@type`/`type`/`contentType` field, at any depth (bounded).
    /// Keys match case-insensitively (`Title`, `contentType`, …).
    static func hasCardStructure(_ json: [String: Any], depth: Int) -> Bool {
        guard depth > 0 else { return false }
        for (key, value) in json {
            let k = key.lowercased()
            if k == "attachments", value is [Any] { return true }
            if k == "@type" || k == "type" || k == "contenttype",
               let s = value as? String,
               cardMarkers.contains(where: s.lowercased().contains)
            { return true }
        }
        var nested: [[String: Any]] = []
        for value in json.values {
            if let d = value as? [String: Any] { nested.append(d) }
            else if let a = value as? [Any] {
                for e in a {
                    if let d = e as? [String: Any] { nested.append(d) }
                }
            }
        }
        return nested.contains { hasCardStructure($0, depth: depth - 1) }
    }

    /// True when the bubble text must be hidden: card-marked JSON, or
    /// any JSON object that already yielded rows (raw JSON is noise
    /// once rows exist). Plain prose + rows coexist (mixed bot posts).
    public static func suppressText(content: String, posts: [BotPost]) -> Bool {
        isCardPayload(content)
            || (looksLikeJSONObject(content) && !posts.isEmpty)
    }

    /// Body text for the bubble's text area: `renderText`, except bot
    /// posts show only the prose OUTSIDE attachment blocks (the rows
    /// carry the block titles, so showing both would duplicate them),
    /// and suppressed JSON shows nothing. Replies keep `renderText`
    /// (the quote block owns attribution; never rewrite reply bodies).
    public static func bubbleText(for message: ChatMessage) -> String {
        renderLock.lock()
        if knownNames.count >= maxKnownNames { knownNames.removeAll() }
        knownNames.insert(message.sender)
        if let e = bubbleTextCache[message.id],
           e.content == message.content, e.raw == message.raw,
           e.replyTo == message.reply_to
        {
            renderLock.unlock()
            return e.text
        }
        renderLock.unlock()
        let text = bubbleTextUncached(for: message)
        renderLock.lock()
        bubbleTextComputes += 1
        evictRenderCachesLocked()
        bubbleTextCache[message.id] = TextEntry(
            content: message.content, raw: message.raw,
            replyTo: message.reply_to, text: text)
        renderLock.unlock()
        return text
    }

    static func bubbleTextUncached(for message: ChatMessage) -> String {
        let posts = botPosts(fromRaw: message.raw ?? message.content)
        if suppressText(content: message.content, posts: posts) { return "" }
        guard !posts.isEmpty, message.reply_to == nil, let raw = message.raw else {
            return renderText(for: message)
        }
        // Same `<pre>`-literal rule as renderText (display/copy share it:
        // copyText reads bubbleText, so Copy never expands code either).
        let stripped = outsideText(fromRaw: raw)
        let pre = codeBlocks(fromRaw: raw).flatMap { ranges(of: $0, in: stripped) }
        let outside = expandShortcodes(stripped, excluding: pre)
        // Title-dup (om-lt3-titlededupe): Media_Card digests repeat the
        // card title as the outside prose ("Digest" body + "Digest" row).
        // Rows carry titles, so a dup outside line renders nothing (once).
        if isTitleDup(outside, posts: posts) { return "" }
        return outside
    }

    /// True when trimmed `text` equals a row title (case-insensitive):
    /// the bubble would show the same string twice (text + row).
    /// Equality only — prose merely containing a title still shows.
    static func isTitleDup(_ text: String, posts: [BotPost]) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return false }
        return posts.contains {
            $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == t
        }
    }

    /// Stripped text with `<attachment>…</attachment>` spans removed.
    static func outsideText(fromRaw raw: String) -> String {
        decodeEntities(stripTags(removeAttachmentBlocks(from: raw)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Raw HTML minus attachment spans (case-insensitive). Unterminated
    /// blocks are kept (malformed input still renders as text).
    static func removeAttachmentBlocks(from html: String) -> String {
        var result = ""
        var rest = html[...]
        let open = "<attachment", close = "</attachment>"
        while let s = rest.range(of: open, options: .caseInsensitive),
              let gt = rest[s.upperBound...].firstIndex(of: ">"),
              let e = rest[gt...].range(of: close, options: .caseInsensitive)
        {
            result += rest[..<s.lowerBound]
            rest = rest[e.upperBound...]
        }
        result += rest
        return result
    }

    /// True when the bubble would otherwise render empty but carries a
    /// server payload: no visible text, no images, no rows, yet
    /// content/raw is non-blank. The bubble shows the placeholder
    /// instead — a thread never shows a blank bubble for server data.
    /// Truly empty synthetic bubbles (no content, no raw) stay blank.
    public static func showsPlaceholder(for message: ChatMessage) -> Bool {
        // Rendered cards own the bubble: never placeholder beside them.
        if MessageBubbleState.shouldShowCards(for: message) { return false }
        // Mined Praise posts own the bubble too (native card, never the
        // generic path): the unattributed Graph shape carries its card as
        // a string, which parses no generic cards — without this the
        // timeline shows the praise card AND the placeholder.
        if PraiseCard.mine(fromRaw: message.raw ?? message.content) != nil { return false }
        // LOOPBUILD: mined Loop embeds own the bubble too (native
        // component card, never the generic path).
        if LoopComponent.first(fromCards: message.loopCards) != nil { return false }
        let posts = botPosts(fromRaw: message.raw ?? message.content)
        if !posts.isEmpty { return false }
        if !bubbleText(for: message).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        if !images(fromRaw: message.raw).isEmpty { return false }
        let contentBlank = message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let rawBlank = (message.raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return !(contentBlank && rawBlank)
    }

    /// Card JSON → rows: the top object plus each `attachments[]`
    /// element (Adaptive cards nest under `content`). Each candidate
    /// contributes title (first `title`/`text`/`summary`/`name` string)
    /// + URL (link-keyed first, else any http(s) string). Candidates
    /// with neither are skipped (unparseable → the placeholder covers
    /// the bubble).
    static func cardPosts(fromJSON text: String) -> [BotPost] {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data)
        else { return [] }
        var candidates: [Any] = [json]
        if let top = json as? [String: Any],
           let attachments = top["attachments"] as? [Any]
        {
            candidates += attachments
        }
        var out: [BotPost] = []
        for candidate in candidates.prefix(maxBotRows) {
            let obj = (candidate as? [String: Any])?["content"] ?? candidate
            let title = firstTitle(in: obj, depth: 6)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let url = firstKeyedURL(in: obj, depth: 6)
                ?? firstURLString(in: obj, depth: 6).flatMap { firstURL(in: $0) }
            if title.isEmpty, url == nil { continue }
            out.append(BotPost(
                title: title.isEmpty ? url! : title,
                url: url))
        }
        return out
    }

    /// First http(s) URL under a link-ish key (`uri`, `url`, `target`,
    /// `openUri`, `contentUrl`, `webUrl`, `href`), depth-capped. Keys
    /// are matched case-insensitively. Preferred over any-URL so
    /// incidental URLs (`@context`, avatars) never win over the card's
    /// real target.
    static func firstKeyedURL(in value: Any, depth: Int) -> String? {
        guard depth > 0 else { return nil }
        if let dict = value as? [String: Any] {
            for (key, found) in dict
                where ["url", "uri", "target", "openuri", "contenturl", "weburl", "href"]
                .contains(key.lowercased())
            {
                if let s = found as? String, let url = firstURL(in: s) { return url }
            }
            for (_, found) in dict {
                if let hit = firstKeyedURL(in: found, depth: depth - 1) { return hit }
            }
            return nil
        }
        if let array = value as? [Any] {
            for element in array {
                if let hit = firstKeyedURL(in: element, depth: depth - 1) { return hit }
            }
        }
        return nil
    }

    /// First non-empty string under a title-ish key, depth-capped.
    /// Keys are matched case-insensitively (`Title`, `TITLE`, ...).
    static func firstTitle(in value: Any, depth: Int) -> String? {
        guard depth > 0 else { return nil }
        if let dict = value as? [String: Any] {
            for wanted in ["title", "text", "summary", "name"] {
                for (key, found) in dict where key.lowercased() == wanted {
                    if let s = found as? String,
                       !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        return s
                    }
                }
            }
            for (_, found) in dict {
                if let hit = firstTitle(in: found, depth: depth - 1) { return hit }
            }
            return nil
        }
        if let array = value as? [Any] {
            for element in array {
                if let hit = firstTitle(in: element, depth: depth - 1) { return hit }
            }
        }
        return nil
    }

    /// First string containing an http(s) URL, depth-capped.
    static func firstURLString(in value: Any, depth: Int) -> String? {
        guard depth > 0 else { return nil }
        if let s = value as? String {
            return firstURL(in: s) == nil ? nil : s
        }
        if let dict = value as? [String: Any] {
            for (_, found) in dict {
                if let hit = firstURLString(in: found, depth: depth - 1) { return hit }
            }
            return nil
        }
        if let array = value as? [Any] {
            for element in array {
                if let hit = firstURLString(in: element, depth: depth - 1) { return hit }
            }
        }
        return nil
    }

    /// First `https?://…` substring, cut at whitespace or a JSON/HTML
    /// delimiter. Nil when none is present.
    static func firstURL(in text: String) -> String? {
        var best: String.Index?
        for scheme in ["https://", "http://"] {
            if let r = text.range(of: scheme, options: .caseInsensitive),
               best == nil || r.lowerBound < best!
            {
                best = r.lowerBound
            }
        }
        guard let start = best else { return nil }
        var end = start
        while end < text.endIndex {
            let c = text[end]
            if c.isWhitespace || c == "\"" || c == "'" || c == "}" || c == "]"
                || c == ")" || c == "<" || c == "\\"
            {
                break
            }
            end = text.index(after: end)
        }
        let url = String(text[start ..< end])
        return URL(string: url) == nil ? nil : url
    }
}

/// Shared local-time plumbing (fid-time D8/D9). One locked
/// formatter set for every user-visible clock: ISO parsing mirrors
/// `ConversationStore.messageDate` (fractional + plain + no-offset
/// prefix read as UTC), clocks render the caller's locale short
/// style ("2:12 PM" en_US, "14:12" de_DE) in the caller's zone.
public enum TeamsTime {
    private static let lock = NSLock()

    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoFallback: DateFormatter = {
        let g = DateFormatter()
        g.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        g.timeZone = TimeZone(secondsFromGMT: 0)
        g.locale = Locale(identifier: "en_US_POSIX")
        return g
    }()

    private static let clockFmt: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    private static let dayMonthFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMM"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let dayTimeFmt = DateFormatter()

    private static let dayKeyFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Tolerant server-stamp parse (nil for garbage/empty). Same
    /// inputs as `ConversationStore.messageDate` give the same Dates.
    public static func parseISO(_ s: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        if let d = isoFrac.date(from: s) { return d }
        if let d = isoPlain.date(from: s) { return d }
        guard s.count >= 19 else { return nil }
        return isoFallback.date(from: String(s.prefix(19)))
    }

    /// Locale short clock in `timeZone` ("2:12 PM" en_US).
    public static func clock(
        _ date: Date, timeZone: TimeZone = .current,
        locale: Locale = .current
    ) -> String {
        lock.lock()
        defer { lock.unlock() }
        clockFmt.timeZone = timeZone
        clockFmt.locale = locale
        return clockFmt.string(from: date)
    }

    /// "22 Sep" in `timeZone` (English abbrevs, legacy shape).
    public static func dayMonth(
        _ date: Date, timeZone: TimeZone = .current
    ) -> String {
        lock.lock()
        defer { lock.unlock() }
        dayMonthFmt.timeZone = timeZone
        return dayMonthFmt.string(from: date)
    }

    /// Month-day + short clock, date first ("Sep 27, 4:02 PM" en_US,
    /// "27. Sept., 16:02" de_DE); the year joins outside `now`'s year.
    public static func dayTime(
        _ date: Date, now: Date = Date(), timeZone: TimeZone = .current,
        locale: Locale = .current
    ) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let sameYear = cal.component(.year, from: date) == cal.component(.year, from: now)
        lock.lock()
        dayTimeFmt.locale = locale
        dayTimeFmt.timeZone = timeZone
        dayTimeFmt.setLocalizedDateFormatFromTemplate(sameYear ? "MMMd" : "yMMMd")
        let day = dayTimeFmt.string(from: date)
        lock.unlock()
        // Joined with a comma, not ICU's date-time " at " pattern.
        return "\(day), \(clock(date, timeZone: timeZone, locale: locale))"
    }

    /// "yyyy-MM-dd" in `timeZone`.
    public static func dayKey(
        _ date: Date, timeZone: TimeZone = .current
    ) -> String {
        lock.lock()
        defer { lock.unlock() }
        dayKeyFmt.timeZone = timeZone
        return dayKeyFmt.string(from: date)
    }
}

/// Shared day formatters (om-s6-renderparse). DateFormatter is not
/// thread-safe, so every use runs under the lock with a refreshed
/// timezone (same strings as a fresh formatter, none of the allocs).
private final class DayFormatBox {
    private let lock = NSLock()
    private let parse: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// The app's one absolute day form ("Sep 22, 2026" in en_US): the
    /// locale's medium-style month-day-year, as file dates use.
    private let label: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("yMMMd")
        return f
    }()

    func date(from key: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        parse.timeZone = TimeZone.current
        return parse.date(from: key)
    }

    func print(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        label.timeZone = TimeZone.current
        return label.string(from: date)
    }
}
