// CodePaste.swift — top10-code lane: plain-text-first paste for the composer.
//
// Demand (#8 code-first): TechCommunity 2349812 — pasting from VS Code
// strips indentation because the composer consumes the styled clipboard
// flavor. Rule: the `.string` flavor always wins; styled flavors (RTF/HTML)
// are fallback-only and convert without collapsing whitespace. Both
// composers are plain TextFields (stock paste already takes `.string`),
// so the wired fallback only fires when NO string flavor exists — stock
// behavior is never overridden, only rescued.
import AppKit
import Combine

/// Plain-text-first paste resolution. Pure except the live-pasteboard
/// convenience (which tests never touch — they inject flavors).
public enum CodePaste {
    /// Line-ending normalization: CRLF/CR → LF. Nothing else changes —
    /// tabs, leading spaces, and blank lines survive verbatim.
    public static func normalize(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "\r\n", with: "\n")
        out = out.replacingOccurrences(of: "\r", with: "\n")
        return out
    }

    /// Pick paste text from clipboard flavors: `.string` first; else RTF
    /// converted to plain; else HTML converted to plain (block boundaries
    /// become newlines, never spaces — indent survives). Nil when no
    /// usable flavor exists. Never trims: the caller owns edge policy.
    public static func resolve(string: String?, rtf: Data?, html: String?) -> String? {
        if let string { return normalize(string) }
        if let rtf, let converted = plainFromRTF(rtf) { return normalize(converted) }
        if let html { return normalize(plainFromHTML(html)) }
        return nil
    }

    /// RTF data → plain string. Nil on unparseable input.
    public static func plainFromRTF(_ data: Data) -> String? {
        guard let attr = try? NSAttributedString(
            data: data,
            options: [.documentType: NSAttributedString.DocumentType.rtf],
            documentAttributes: nil)
        else { return nil }
        return attr.string
    }

    /// Block tags whose close (plus `<br>` opens) marks a newline.
    static let pasteBlockTags: Set<String> = [
        "p", "div", "pre", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6",
        "blockquote", "section", "article", "header", "footer", "ul", "ol",
    ]

    /// HTML → plain string, indent-preserving: block closes and `<br>`
    /// become newlines BEFORE tags strip (the bubble stripper maps them
    /// to spaces instead — wrong for paste). Tags match exactly
    /// (case-insensitive name + boundary): `</pre>` never matches `</p`
    /// first, and `<picture>` is not a block. Entities decoded.
    public static func plainFromHTML(_ html: String) -> String {
        var out = ""
        out.reserveCapacity(html.count)
        var i = html.startIndex
        while i < html.endIndex {
            guard html[i] == "<" else {
                out.append(html[i])
                i = html.index(after: i)
                continue
            }
            // Tag open: exact name, quote-aware end (shared miner).
            var j = html.index(after: i)
            var isClose = false
            if j < html.endIndex, html[j] == "/" {
                isClose = true
                j = html.index(after: j)
            }
            let ns = j
            while j < html.endIndex, html[j].isLetter || html[j].isNumber {
                j = html.index(after: j)
            }
            let name = String(html[ns ..< j]).lowercased()
            let boundary = j < html.endIndex
                && (html[j] == ">" || html[j].isWhitespace || html[j] == "/")
            guard !name.isEmpty, boundary,
                  let gt = MessageRender.tagEnd(in: html[i...], open: i)
            else {
                // Not a tag (lone `<`): keep it as text; unterminated
                // tails drop (stripTags parity).
                if name.isEmpty, !boundary {
                    out.append(html[i])
                    i = html.index(after: i)
                    continue
                }
                break
            }
            if (isClose && pasteBlockTags.contains(name))
                || (!isClose && name == "br")
            {
                out.append("\n")
            }
            i = html.index(after: gt)
        }
        return MessageRender.decodeEntities(MessageRender.stripTags(out))
    }

    /// Live flavors → paste text. Tests inject flavors into `resolve`
    /// instead; this is the only live-pasteboard read. Plain text is
    /// read first and styled flavors ONLY when no `.string` exists
    /// (review-misc6: was eager — RTF/HTML reads even with plain text
    /// available, same result, wasted work and wider failure surface).
    public static func resolvedPaste(from pb: NSPasteboard = .general) -> String? {
        if let string = pb.string(forType: .string) { return normalize(string) }
        if let rtf = pb.data(forType: .rtf), let converted = plainFromRTF(rtf) {
            return normalize(converted)
        }
        if let html = pb.string(forType: .html) { return normalize(plainFromHTML(html)) }
        return nil
    }

    /// True when stock paste would insert nothing useful but a styled
    /// flavor exists to rescue: no `.string`, but RTF or HTML present.
    /// The ONLY case the composer intercepts (append-at-end; the
    /// alternative is an empty paste).
    public static func shouldInterceptPaste(from pb: NSPasteboard = .general) -> Bool {
        guard pb.string(forType: .string) == nil else { return false }
        return pb.data(forType: .rtf) != nil || pb.string(forType: .html) != nil
    }
}

