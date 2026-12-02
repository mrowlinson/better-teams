// MessageRowView.swift — one timeline message row (UI-SPEC §6.2.1).
//
// Header name (`.headline`) + time (`.caption`); body from MessageRender
// with mentions tinted and code monospaced on `.fill.quaternary`; reply
// quote; images in reserved slots (R13); file chips; adaptive/bot cards with native
// buttons; link preview; reaction chips; edited marker; translation;
// "Seen by …" on the last own message. In chats every message sits on
// a bubble, no tails: own trailing on the accent wash, others leading on
// a neutral fill under avatar + name/time (first of a run only);
// reactions hang under the bubble. Channel posts stay unbubbled. Send state is one cue on its own
// line under the card (symbol + words), so it never shifts the text.
// Rows are values: everything that changes height is in
// `MessageRowData`, whose `extraRevision` feeds the height cache.
import OstMacCore
import SwiftUI

/// Send state of one bubble (reserved slot, R13).
enum SendState: Equatable {
    case none, sending, failed

    static func of(_ m: ChatMessage, failed: Set<String>) -> SendState {
        if failed.contains(m.id) { return .failed }
        return m.isOwn && m.id.hasPrefix("pending-") ? .sending : .none
    }
}

/// Reply-quote block content.
struct QuoteData: Equatable {
    let sender: String
    let preview: String
    /// Parent still in history (click jumps), else nil.
    let jumpID: String?
}

/// Everything one row renders (pure value; `TimelineViewController`
/// builds it from the stores).
struct MessageRowData {
    let message: ChatMessage
    let showsHeader: Bool
    let send: SendState
    let quote: QuoteData?
    let receipt: ReceiptDisplay
    let translation: TranslatedEntry?
    let isPinned: Bool
    let isSaved: Bool
    let ownName: String?
    let chatID: String?
    /// Chat bubble style (Teams chats): own messages trailing on an
    /// accent-tinted bubble, no avatar or name; everyone else leading on
    /// a neutral bubble with avatar + name/time on the first of a run.
    /// Channel posts and threads keep every post leading, unbubbled.
    var bubble: RowBubble = .none
    var ownTrailing: Bool { bubble == .own }
    /// Shared files the message's `<attachment id>` refs resolve to
    /// (file chips); empty until the conversation's files load.
    var docs: [InlineDoc] = []
    /// The server did not confirm this message's delete (MSGDELETE): the
    /// bubble keeps its text and the row shows the error with Retry.
    var deleteFailed = false

    /// Polls lane: vote/close/error state that changes the card's
    /// height (VStack grows a line). Folded into the revision so a vote
    /// re-measures instead of clipping under a stale cached height.
    var pollState: String? = nil
    /// Revision of the row state not covered by `TimelineItem.revision`
    /// (FNV-1a, stable across launches).
    var extraRevision: Int { MessageRowData.extraRevision(send: send, receipt: receipt,
                                                          translation: translation,
                                                          pinned: isPinned, saved: isSaved, docs: docs,
                                                          deleteFailed: deleteFailed, pollState: pollState) }

    static func extraRevision(send: SendState, receipt: ReceiptDisplay, translation: TranslatedEntry?,
                              pinned: Bool, saved: Bool, docs: [InlineDoc] = [],
                              deleteFailed: Bool = false, pollState: String? = nil) -> Int {
        var h: UInt64 = 14_695_981_039_346_656_037
        func mix(_ s: String) {
            for b in s.utf8 { h = (h ^ UInt64(b)) &* 1_099_511_628_211 }
            h = (h ^ 0xff) &* 1_099_511_628_211
        }
        mix("\(send)")
        mix(receipt.accessibilityLabel)
        if let t = translation { mix("\(t.state.rawValue)\(t.isVisible)\(t.text)") } else { mix("-") }
        mix("\(pinned)\(saved)")
        if deleteFailed { mix("deleteFailed") }
        if !docs.isEmpty { mix(docs.map { "\($0.id)|\($0.name)|\($0.file.size)" }.joined(separator: "/")) }
        if let p = pollState { mix(p) }
        return Int(truncatingIfNeeded: h & 0x7fff_ffff_ffff_ffff)
    }
}

/// Bubble a timeline row sits on.
enum RowBubble: Equatable {
    /// Channel posts and thread replies: plain leading rows.
    case none
    /// Own chat message: trailing, accent-tinted.
    case own
    /// Someone else's chat message: leading, neutral fill.
    case other

    static func of(_ m: ChatMessage, scope: TimelineScope) -> RowBubble {
        guard scope == .conversation else { return .none }
        return m.isOwn ? .own : .other
    }
}

/// One body segment: prose (inline code stays inline) or a code block.
struct BodySegment: Identifiable {
    let id: Int
    let text: AttributedString
    let isBlock: Bool
}

/// "Not Sent" + a Retry button on the bubble (a7d8375). Messages-style: a
/// short status, no trailing period; a failed delete ("Couldn't Delete")
/// uses the same glyph and the same bordered Retry control. The sentence
/// stays as the tooltip / VoiceOver text.
struct FailedSendStatus: View {
    static let text = "Message failed to send."
    static let visibleTitle = "Not Sent"
    static let deleteFailedTitle = "Couldn't Delete"
    static let retryTitle = "Retry"
    let retry: (() -> Void)?

    /// The Retry action for a failed bubble: re-sends in place through the
    /// timeline's actions (nil without them, e.g. a read-only render).
    static func retryAction(_ actions: TimelineActions?, _ message: ChatMessage) -> (() -> Void)? {
        actions.map { a in { a.retry(message) } }
    }
    @Environment(\.contentTextScale) private var scale

    var body: some View {
        HStack(spacing: 8) {
            Label(Self.visibleTitle, systemImage: "exclamationmark.circle")
                .font(AppFont.caption(scale))
                .foregroundStyle(Palette.failed)
                .help(Self.text)
                .accessibilityLabel(Self.text)
            if let retry {
                Button(Self.retryTitle, action: retry)
                    .controlSize(.small)
                    .help("Send this message again.")
                    .accessibilityLabel("Retry sending")
            }
        }
    }
}

struct MessageRowView: View {
    let row: MessageRowData
    let highlighted: Bool
    let staticHighlight: Bool
    let actions: TimelineActions?
    @Environment(\.contentTextScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.windowModel) private var model
    @Environment(\.messageDensity) private var density

    private var message: ChatMessage { row.message }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if row.ownTrailing {
                Spacer(minLength: Self.ownGutter)
                VStack(alignment: .trailing, spacing: 4) {
                    lane(ownHeader, slack: Self.ownGutter)
                    bubbleReactions
                    sendStatus
                    if row.receipt.isVisible { receipt }
                }
            } else {
                Group {
                    // Own posts (channels, threads): initials from the owner's name.
                    if row.showsHeader {
                        Avatar(name: message.isOwn ? (model?.ownDisplayName ?? message.sender) : message.sender)
                            .contactHover(name: message.isOwn ? (model?.ownDisplayName ?? message.sender) : message.sender,
                                          claimsEvidencePin: false) // the sender name below claims the pin
                    } else { Color.clear }
                }
                .frame(width: 28, height: row.showsHeader ? 28 : 1)
                VStack(alignment: .leading, spacing: 4) {
                    lane(header, slack: Self.otherGutter)
                    bubbleReactions
                    sendStatus
                    if row.receipt.isVisible { receipt }
                }
                Spacer(minLength: Self.otherGutter)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, row.showsHeader ? density.metrics.headerTop : density.metrics.continuationTop)
        .padding(.bottom, density.metrics.rowBottom)
        .background { highlight }
        .contextMenu { if let actions { MessageContextMenu(row: row, actions: actions) } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .modifier(MessageAccessibilityActions(row: row, actions: actions))
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(message.isOwn ? "You" : message.sender)
                .font(AppFont.headline(scale))
                .lineLimit(1)
                .contactHover(name: message.isOwn ? (model?.ownDisplayName ?? message.sender) : message.sender)
            Text(Self.time(message.timestamp))
                .font(AppFont.caption(scale))
                .foregroundStyle(.secondary)
                .fixedSize()
            if message.edited && !message.deleted {
                Text("Edited").font(AppFont.caption(scale)).foregroundStyle(.secondary).fixedSize()
            }
            if row.isPinned {
                Image(systemName: "pin.fill").font(AppFont.caption(scale)).foregroundStyle(.secondary)
                    .accessibilityLabel("Pinned")
            }
        }
    }

    /// Own chat messages: time (and Edited, pin) over the card, no name.
    private var ownHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if row.isPinned {
                Image(systemName: "pin.fill").font(AppFont.caption(scale)).foregroundStyle(.secondary)
                    .accessibilityLabel("Pinned")
            }
            if message.edited && !message.deleted {
                Text("Edited").font(AppFont.caption(scale)).foregroundStyle(.secondary).fixedSize()
            }
            Text(Self.time(message.timestamp))
                .font(AppFont.caption(scale))
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    /// The message content. Chat messages sit on a bubble — own on the
    /// accent tint, others on a neutral fill — with one set of metrics
    /// (padding, radius, max width) so both read as one design.
    private var card: some View {
        VStack(alignment: .leading, spacing: 6) {
            banner
            // msg-s10c: tombstoned messages render the tombstone only —
            // quote and translation are content that deletion removes.
            if !message.deleted, let q = row.quote { QuoteBlock(quote: q, jump: { actions?.jump(to: $0) }) }
            content
            if !message.deleted, let t = row.translation, t.isVisible { translation(t) }
            if !row.showsHeader && message.edited && !message.deleted {
                Text("Edited").font(AppFont.caption(scale)).foregroundStyle(.secondary)
            }
            if row.bubble == .none { reactions }
        }
        .padding(.horizontal, row.bubble == .none ? 0 : density.metrics.bubbleHorizontal)
        .padding(.vertical, row.bubble == .none ? 0 : density.metrics.bubbleVertical)
        .background {
            switch row.bubble {
            case .none: EmptyView()
            case .own: RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.ownCard)
            case .other: RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.otherCard)
            }
        }
        .overlay {
            // Increased contrast: an edge, so the bubble never rests on fill alone.
            if row.bubble != .none && contrast == .increased {
                RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.separator)
            }
        }
        // HOVER-SCOPE: only the bubble arms the hover menu — the row's
        // whitespace (spacers, gutters, padding) reports nothing.
        .contentShape(Rectangle())
        .onHover { inside in actions?.hover.pointer(inside, id: message.id) }
    }

    /// Empty row width beside own / others' bubbles (the free side).
    static let ownGutter: CGFloat = 78
    static let otherGutter: CGFloat = 40

    /// Header + bubble, with the hover toolbar's slot in empty space of
    /// this row (beside the bubble, in the header line, or a reserved
    /// strip). The slot is laid out whether or not the bar shows, so it
    /// never covers content and nothing moves when it appears.
    private func lane(_ head: some View, slack: CGFloat) -> some View {
        let toolbar = actions != nil && HoverToolbarRules.isAvailable(row)
            ? HoverToolbarRules.size(scale: scale) : nil
        return BubbleLane(ownTrailing: row.ownTrailing, hasHeader: row.showsHeader, toolbar: toolbar,
                          slack: slack, topPadding: row.showsHeader ? 8 : 2) {
            if row.showsHeader { head }
            card
            if let actions, toolbar != nil { HoverToolbarSlot(row: row, actions: actions) }
        }
    }

    /// Reaction chips: under a chat bubble (Teams), inside a plain post.
    @ViewBuilder
    private var reactions: some View {
        if !message.reactions.isEmpty && !message.deleted {
            ReactionChips(reactions: message.reactions) { actions?.toggleReaction(message, $0) }
        }
    }

    @ViewBuilder
    private var bubbleReactions: some View {
        if row.bubble != .none { reactions }
    }

    /// Banner inputs, pure for tests: importance level + trimmed
    /// subject ("" when absent — the banner then renders nothing).
    static func bannerCells(for message: ChatMessage) -> (MessageImportance, String) {
        (MessageImportance.parse(message.importance ?? ""),
         (message.subject ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// ECHO-FIX: announcement banner above the body (Mail-style: red
    /// Important/Urgent label + bold subject line). Deleted tombstones
    /// render no banner. Mention entities tint inside the body via the
    /// existing `raw`-span path, not here.
    @ViewBuilder
    private var banner: some View {
        if !message.deleted {
            let cells = Self.bannerCells(for: message)
            if cells.0 != .normal {
                Label(cells.0.label,
                      systemImage: cells.0 == .urgent ? "bell.fill" : "exclamationmark.circle.fill")
                    .font(AppFont.headline(scale))
                    .foregroundStyle(Palette.failed)
                    .accessibilityLabel(cells.0.label)
            }
            if !cells.1.isEmpty {
                Text(cells.1)
                    .font(AppFont.headline(scale))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if message.deleted {
            Text("This message has been deleted.")
                .font(AppFont.body(scale))
                .italic()
                .foregroundStyle(.secondary)
        } else {
            let text = MessageRender.bubbleText(for: message)
            // Own polls render as the vote card, not the raw lines — but
            // only when the fallback actually resolves to a poll. An
            // unresolvable poll-looking shape keeps its ordinary text so
            // the message is never blanked by a failed parse.
            let pollText = PollInfo.isFallbackText(text)
            let poll = pollText
                ? PollRegistry.resolve(messageID: message.id, content: text, raw: message.raw, chatID: row.chatID)
                : nil
            if (!pollText || poll == nil), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ForEach(Self.segments(MessageRender.attributedBody(text: text, raw: message.raw,
                                                                   highlighting: row.ownName),
                                      scale: scale)) { seg in
                    if seg.isBlock {
                        CodeBlockView(text: seg.text)
                    } else {
                        Text(seg.text)
                            .font(AppFont.body(scale))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .mentionHover(seg.text, scale: scale) // hover card on @mentions
                            .environment(\.openURL, OpenURLAction { url in ContactLinks.open(url, model) })
                    }
                }
            }
            let images = MessageRender.images(fromRaw: message.raw).filter { !$0.isEmoticon }
            if !images.isEmpty, let actions {
                MessageImages(images: images, messageID: message.id, media: actions.media,
                              open: { actions.preview(image: $0) },
                              save: { actions.save(image: $0, alt: $1, choose: $2) })
            }
            // Stickers name their label under the image (plain photos
            // stay captionless; alt text remains the accessibility label).
            if let sticker = MessageRender.sticker(fromRaw: message.raw), !images.isEmpty {
                Text(sticker.label)
                    .font(AppFont.caption(scale))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Sticker: \(sticker.label)")
            }
            if !row.docs.isEmpty {
                FileChips(docs: row.docs, actions: actions)
            }
            // LOOPBUILD: a mined Loop embed renders natively
            // (component card), never as generic rows.
            if let loop = LoopComponent.first(fromCards: message.loopCards) {
                LoopComponentView(embed: loop)
            } else if let praise = PraiseCard.mine(fromRaw: message.raw ?? message.content) {
                // PRAISE: a mined Praise post renders natively (badge card),
                // never as a generic card + fallback rows.
                PraiseCardView(post: praise)
            } else {
                let cards = MessageBubbleState.cards(for: message)
                ForEach(Indexed.wrap(cards)) { c in
                    AdaptiveCardView(card: c.value, media: actions?.media, messageID: message.id,
                                     open: actions.map { a in { a.preview(image: $0) } },
                                     openApproval: actions.map { a in { a.openApproval(id: $0) } })
                }
                // Identity per message: the ballot model is row state, so a
                // recycled cell or the shared measure host must not reuse
                // another message's model (stale poll, stale vote).
                PollCardBlock(messageID: message.id, content: text, raw: message.raw, chatID: row.chatID)
                    .id("poll-\(row.chatID ?? "-")-\(message.id)")
                let posts = MessageRender.botPosts(fromRaw: message.raw ?? message.content)
                if MessageBubbleState.shouldShowFallbackRows(posts: posts, cards: cards) {
                    BotPostRows(posts: posts)
                }
            }
            if let url = LinkPreviewRules.previewURL(for: message), let actions {
                LinkPreviewCard(model: actions.media.preview(url: url))
            }
            if row.docs.isEmpty && MessageRender.showsPlaceholder(for: message) {
                HStack(spacing: 8) {
                    Text("This message can't be shown here.")
                        .font(AppFont.body(scale))
                        .foregroundStyle(.secondary)
                    Button("Open in Teams") {
                        CardLinks.open(CardActions.fallbackURL(chatID: row.chatID, messageID: message.id).absoluteString)
                    }
                    .buttonStyle(.link)
                    .font(AppFont.body(scale))
                }
            }
        }
    }

    private func translation(_ t: TranslatedEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            switch t.state {
            case .pending:
                Text("Translating…").font(AppFont.caption(scale)).foregroundStyle(.secondary)
            case .failed:
                Text("Couldn't translate this message.").font(AppFont.caption(scale))
                    .foregroundStyle(.secondary)
            case .sameLanguage:
                Text("Already in \(MessageTranslation.displayName(for: t.targetCode)).")
                    .font(AppFont.caption(scale)).foregroundStyle(.secondary)
            case .translated:
                Label("Translated from \(t.sourceCode.map(MessageTranslation.displayName(for:)) ?? "another language")",
                      systemImage: "translate")
                    .font(AppFont.caption(scale))
                    .foregroundStyle(.secondary)
                Text(t.text)
                    .font(AppFont.body(scale))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.leading, 8)
        .overlay(alignment: .leading) {
            Rectangle().fill(.separator).frame(width: 2)
        }
    }

    private var receipt: some View {
        HStack(spacing: 4) {
            switch row.receipt {
            case .none: EmptyView()
            case .sent:
                Image(systemName: "checkmark")
                Text("Sent")
            case .seen:
                Image(systemName: "eye")
                Text("Seen")
            case .seenBy(let readers):
                Image(systemName: "eye")
                Text("Seen by \(readers.count)")
            }
        }
        .font(AppFont.caption(scale))
        .foregroundStyle(.secondary)
        .help(Self.readersHelp(row.receipt))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.receipt.accessibilityLabel)
    }

    static func readersHelp(_ r: ReceiptDisplay) -> String {
        if case .seenBy(let readers) = r { return "Seen by " + readers.joined(separator: ", ") }
        return r.accessibilityLabel
    }

    /// Send state (§6.2.1, R13): one cue — symbol and words together —
    /// on its own line under the card, leading-aligned with it, so the
    /// message text never moves when the state changes.
    @ViewBuilder
    private var sendStatus: some View {
        if row.deleteFailed {
            HStack(spacing: 6) {
                Label(FailedSendStatus.deleteFailedTitle, systemImage: "exclamationmark.circle")
                    .font(AppFont.caption(scale))
                    .foregroundStyle(Palette.failed)
                Button(FailedSendStatus.retryTitle) { actions?.retryDelete(message) }
                    .controlSize(.small)
                    .accessibilityLabel("Retry deleting")
            }
            .help("The message was not deleted. Retry, or choose Retry Delete from its context menu.")
        } else {
            sendStatusBySend
        }
    }

    @ViewBuilder
    private var sendStatusBySend: some View {
        switch row.send {
        case .none: EmptyView()
        case .sending:
            Label("Sending…", systemImage: "clock")
                .font(AppFont.caption(scale))
                .foregroundStyle(.secondary)
                .help("Sending")
        case .failed:
            FailedSendStatus(retry: FailedSendStatus.retryAction(actions, message))
        }
    }

    @ViewBuilder
    private var highlight: some View {
        if highlighted {
            if staticHighlight || reduceMotion {
                Rectangle().fill(Palette.messageHighlight)
            } else {
                Rectangle().fill(Palette.messageHighlight)
                    .keyframeAnimator(initialValue: 1.0, repeating: false) { v, opacity in
                        v.opacity(opacity)
                    } keyframes: { _ in
                        LinearKeyframe(1.0, duration: 0.6)
                        LinearKeyframe(0.0, duration: 0.9)
                    }
            }
        }
    }

    /// VoiceOver label inputs, pure for tests. msg-s10c: tombstoned
    /// messages announce sender + time + the tombstone only — never
    /// subject, body, files or reactions (deletion removes content).
    /// Row states (send/delete-failed/sending) still announce: they
    /// describe the row, not the removed content.
    static func accessibilityParts(
        isOwn: Bool, sender: String, timestamp: String, deleted: Bool,
        importanceLabel: String?, subject: String, body: String,
        docs: [(name: String, sizeLabel: String)], reactionCount: Int,
        sendFailed: Bool, deleteFailed: Bool, sending: Bool
    ) -> [String] {
        var parts = [isOwn ? "You" : sender, timestamp]
        if deleted {
            parts.append("Deleted message")
        } else {
            if let l = importanceLabel { parts.append(l) }
            if !subject.isEmpty { parts.append("Subject: \(subject)") }
            parts.append(body)
            for d in docs { parts.append("File \(d.name), \(d.sizeLabel)") }
            if reactionCount > 0 {
                parts.append(reactionCount == 1 ? "1 reaction" : "\(reactionCount) reactions")
            }
        }
        if sendFailed { parts.append("Not Sent") }
        if deleteFailed { parts.append("Couldn't delete, retry available") }
        if sending { parts.append("Sending") }
        return parts
    }

    private var accessibilityText: String {
        let cells = Self.bannerCells(for: message)
        return Self.accessibilityParts(
            isOwn: message.isOwn, sender: message.sender,
            timestamp: Self.time(message.timestamp), deleted: message.deleted,
            importanceLabel: cells.0 == .normal ? nil : cells.0.label,
            subject: cells.1, body: MessageRender.bubbleText(for: message),
            docs: row.docs.map { (name: $0.name, sizeLabel: $0.sizeLabel) },
            reactionCount: message.reactions.reduce(0) { $0 + $1.count },
            sendFailed: row.send == .failed, deleteFailed: row.deleteFailed,
            sending: row.send == .sending
        ).joined(separator: ", ")
    }

    /// Splits the semantic body into prose and code-block segments and
    /// maps runs to the palette: mentions tinted (own: tinted
    /// background too), inline code monospaced on `.fill.quaternary`.
    /// AppKit font for selectable text. `NSFont` is not `Sendable`, so
    /// the typed `appKit.font` setter (which requires a `Sendable` value)
    /// warns; the attribute-dictionary container sets the same `.font`
    /// attribute without that requirement (NSFont is immutable and
    /// thread-safe).
    private static func setAppKitFont(_ font: NSFont, on piece: inout AttributedString) {
        piece.mergeAttributes(AttributeContainer([.font: font]))
    }

    static func segments(_ s: AttributedString, scale: Double) -> [BodySegment] {
        var out: [BodySegment] = []
        var current = AttributedString()
        var currentIsBlock = false
        func flush() {
            var t = current
            // Trim the newline that separated a block from prose.
            while t.characters.last == "\n" { t.removeSubrange(t.characters.index(before: t.endIndex)..<t.endIndex) }
            while t.characters.first == "\n" { t.removeSubrange(t.startIndex..<t.characters.index(after: t.startIndex)) }
            if !t.characters.isEmpty { out.append(BodySegment(id: out.count, text: t, isBlock: currentIsBlock)) }
            current = AttributedString()
        }
        for run in s.runs {
            let role = run[MessageTextAttributes.CodeRoleAttribute.self]
            let isBlock = role == .block || role == .preformatted
            if isBlock != currentIsBlock {
                flush()
                currentIsBlock = isBlock
            }
            var piece = AttributedString(s[run.range])
            // Both scopes: SwiftUI draws `swiftUI` runs; selectable text
            // (`textSelection`) draws through the AppKit attributes.
            if let m = run[MessageTextAttributes.MentionAttribute.self] {
                piece.swiftUI.foregroundColor = Palette.mention
                piece.swiftUI.font = AppFont.bodyEmphasized(scale)
                piece.appKit.foregroundColor = Palette.mentionNS
                setAppKitFont(AppFont.nsBodyEmphasized(scale), on: &piece)
                if m != .own {
                    // Click a mention: that person's contact card.
                    piece.link = ContactLinks.url(name: String(piece.characters))
                }
                if m == .own {
                    piece.swiftUI.foregroundColor = Palette.ownMentionText
                    piece.appKit.foregroundColor = Palette.ownMentionTextNS
                    piece.swiftUI.backgroundColor = Palette.ownMentionBackground
                    piece.appKit.backgroundColor = Palette.ownMentionBackgroundNS
                }
            }
            if role == .inline {
                piece.swiftUI.font = AppFont.code(scale)
                piece.swiftUI.backgroundColor = Palette.blockFill
                setAppKitFont(AppFont.nsCode(scale), on: &piece)
                piece.appKit.backgroundColor = Palette.inlineCodeBackgroundNS
            } else if isBlock {
                piece.swiftUI.font = AppFont.code(scale)
                setAppKitFont(AppFont.nsCode(scale), on: &piece)
            }
            // Syntax color (research #8): the bucket highlight.js found.
            if role != nil, let token = run[MessageTextAttributes.CodeTokenAttribute.self],
               let color = Palette.codeTokenNS(token)
            {
                piece.appKit.foregroundColor = color
                piece.swiftUI.foregroundColor = Color(nsColor: color)
            }
            // Composer emphasis (COMPOSER-A): style only, never color —
            // mentions keep their own font (brand color + wash intact).
            if let e = run[MessageTextAttributes.EmphAttribute.self] {
                let hasMention = run[MessageTextAttributes.MentionAttribute.self] != nil
                switch e {
                case .bold:
                    if !hasMention {
                        piece.swiftUI.font = AppFont.bodyEmphasized(scale)
                        Self.setAppKitFont(AppFont.nsBodyEmphasized(scale), on: &piece)
                    }
                case .italic:
                    if !hasMention {
                        piece.swiftUI.font = AppFont.bodyItalic(scale)
                        Self.setAppKitFont(AppFont.nsBodyItalic(scale), on: &piece)
                    }
                case .underline:
                    piece.appKit.underlineStyle = NSUnderlineStyle.single
                case .strike:
                    piece.appKit.strikethroughStyle = NSUnderlineStyle.single
                }
            }
            current.append(piece)
        }
        flush()
        return out
    }

    /// P1 name kept for callers: the whole body styled as one string.
    static func styled(_ s: AttributedString, scale: Double) -> AttributedString {
        segments(s, scale: scale).reduce(into: AttributedString()) { acc, seg in
            if !acc.characters.isEmpty { acc.append(AttributedString("\n")) }
            acc.append(seg.text)
        }
    }

    static func time(_ iso: String) -> String {
        guard let d = TeamsTime.parseISO(iso) else { return "" }
        return TeamsTime.clock(d)
    }
}

/// Stable positional identity for bounded, immutable per-message lists
/// (cards, facts): the list only changes with the message revision.
struct Indexed<T>: Identifiable {
    let id: Int
    let value: T

    static func wrap(_ list: [T]) -> [Indexed<T>] {
        var out: [Indexed<T>] = []
        out.reserveCapacity(list.count)
        for v in list { out.append(Indexed(id: out.count, value: v)) }
        return out
    }
}

/// VoiceOver: the context menu's actions as accessibility actions, from
/// the same capability model (`MessageCapabilities`) — failed and
/// deleted rows offer only their real actions, and nothing real is
/// omitted.
private struct MessageAccessibilityActions: ViewModifier {
    let row: MessageRowData
    let actions: TimelineActions?

    func body(content: Content) -> some View {
        if let a = actions {
            let m = row.message
            let caps = MessageCapabilities.of(row)
            switch caps.mode {
            case .failedSend:
                content
                    .accessibilityAction(named: "Retry") { a.retry(m) }
                    .accessibilityAction(named: "Copy") { a.copy(m) }
                    .accessibilityAction(named: "Delete") { a.discard(m) }
            case .deletedStub:
                content.accessibilityAction(named: "Copy Link") { a.copyLink(m) }
            case .full:
                content
                    .accessibilityAction(named: "Reply") { a.reply(m) }
                    .accessibilityAction(named: "React") { a.moreReactions(m) }
                    .accessibilityAction(named: "Copy") { a.copy(m) }
                    .accessibilityAction(named: "Copy Link") { a.copyLink(m) }
                    .accessibilityAction(named: "Forward") { a.forward(m) }
                    .accessibilityAction(named: "Share to Outlook") { a.shareOutlook(m) }
                    .accessibilityAction(named: SavedMessages.menuTitle(isSaved: row.isSaved)) { a.toggleSave(m) }
                    .accessibilityAction(named: PinnedMessages.menuTitle(isPinned: row.isPinned)) { a.togglePin(m) }
                    // No mark-unread action here: ChatSyncTests pins
                    // read-state actions to the row-menu files (the chat
                    // view carries none), so VoiceOver stays silent on it
                    // even though the capability model offers it to the menu.
                    .accessibilityActionIf(caps.edit, named: "Edit") { a.edit(m) }
                    .accessibilityActionIf(caps.delete, named: "Delete") { a.delete(m) }
                    .accessibilityActionIf(caps.retryDelete, named: "Retry Delete") { a.retryDelete(m) }
                    .accessibilityActionIf(caps.translate, named: a.translateTitle(m)) { a.translate(m) }
                    .accessibilityActions {
                        // The hover toolbar's quick reactions.
                        if caps.quickReact {
                            ForEach(Indexed.wrap(HoverToolbarRules.quickReactions)) { r in
                                Button("React \(r.value.name)") { a.toggleReaction(m, r.value.emoji) }
                            }
                        }
                    }
            }
        } else {
            content
        }
    }
}

private extension View {
    /// An accessibility action gated on the row's capabilities (the
    /// menu's branches have no ViewBuilder-friendly conditional form).
    @ViewBuilder
    func accessibilityActionIf(_ condition: Bool, named name: String, _ run: @escaping () -> Void) -> some View {
        if condition {
            accessibilityAction(named: name, run)
        } else {
            self
        }
    }
}

/// Pure row-state rules (unit-tested).
@MainActor
enum TimelineRowState {
    /// "Seen by …" sits on the last own message only (§6.2.1): while
    /// that message is still sending or failed, no row shows a receipt
    /// (an older message's receipt would read as this one's).
    static func receiptTarget(_ messages: [ChatMessage], failed: Set<String>) -> String? {
        guard let last = messages.last(where: { $0.isOwn && !$0.deleted }),
              SendState.of(last, failed: failed) == .none else { return nil }
        return last.id
    }

    /// Quote for a reply: the parent from history (click jumps), else
    /// the author + text of the raw `<quote>` block, else a neutral stub.
    static func quote(for m: ChatMessage, in byID: [String: ChatMessage]) -> QuoteData? {
        guard let parentID = m.reply_to?.trimmingCharacters(in: .whitespacesAndNewlines),
              !parentID.isEmpty else { return nil }
        if let p = byID[parentID] {
            let text = p.deleted ? "This message has been deleted." : MessageRender.bubbleText(for: p)
            return QuoteData(sender: p.isOwn ? "You" : p.sender,
                             preview: ConversationStore.quotePreview(text), jumpID: p.id)
        }
        if let raw = m.raw, let q = rawQuote(raw) {
            return QuoteData(sender: q.author, preview: ConversationStore.quotePreview(q.text), jumpID: nil)
        }
        return QuoteData(sender: "Earlier message", preview: "Not loaded", jumpID: nil)
    }

    /// `<quote author="X" …>text</quote>` → (X, stripped text).
    static func rawQuote(_ raw: String) -> (author: String, text: String)? {
        guard let open = raw.range(of: "<quote", options: .caseInsensitive),
              let gt = raw[open.upperBound...].firstIndex(of: ">"),
              let close = raw[gt...].range(of: "</quote>", options: .caseInsensitive)
        else { return nil }
        let attrs = raw[open.upperBound..<gt]
        var author = "Earlier message"
        if let a = attrs.range(of: "author=\"") , let end = attrs[a.upperBound...].firstIndex(of: "\"") {
            author = MessageRender.decodeEntities(String(attrs[a.upperBound..<end]))
        }
        let inner = String(raw[raw.index(after: gt)..<close.lowerBound])
        let text = MessageRender.decodeEntities(MessageRender.stripTags(inner))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (author, text)
    }

    /// Item revision ⊕ row-state revision (FNV-1a mix, stable).
    static func combine(_ a: Int, _ b: Int) -> Int {
        var h = UInt64(bitPattern: Int64(a))
        h = (h ^ UInt64(bitPattern: Int64(b))) &* 1_099_511_628_211
        return Int(truncatingIfNeeded: h & 0x7fff_ffff_ffff_ffff)
    }
}
