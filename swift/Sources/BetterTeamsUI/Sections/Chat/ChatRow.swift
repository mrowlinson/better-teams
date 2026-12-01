// ChatRow.swift — one chat list row (UI-SPEC §6.2, R13).
//
// Reserved unread slot, avatar (presence / mute badges), name (bold when
// unread, with bold preview and time — ChatRowStyle) and time on
// line 1; line 2 "Sender: preview" with the reserved status slots (pin,
// mute, snooze, mention) trailing. Toggling any indicator never shifts
// text.
import OstMacCore
import SwiftUI

struct ChatRow: View {
    let chat: ChatItem
    let unread: Bool
    let pinned: Bool
    let mentioned: Bool
    /// Unread count for the mention badge (§6.2: mention count via
    /// stock `.badge(n)`); 0 (or unmentioned) shows no count badge.
    var mentionCount = 0
    /// Notifications off / snoozed (§6.2 row indicators).
    var muted = false
    var snoozed = false
    /// The newest message failed to send (same mark as the timeline).
    var notSent = false
    /// The other person's status in a 1:1 chat (badge on the avatar).
    var presence: PresenceStatus?
    /// The open conversation: an empty row defers to it while it loads
    /// or fails (never "No messages yet" beside a spinner or an error).
    var conv: ConversationStore?
    let now: Date
    @Environment(\.contentTextScale) private var scale
    @Environment(\.messageDensity) private var density

    private var style: ChatRowStyle {
        ChatRowStyle(unread: unread, muted: muted, hasPresence: presence != nil)
    }

    var body: some View {
        let style = style
        HStack(spacing: 8) {
            Circle()
                .fill(.tint)
                .frame(width: 7, height: 7)
                .opacity(style.showsUnreadDot ? 1 : 0)
                .accessibilityHidden(true)
            Avatar(name: chat.name, isGroup: chat.is_group, diameter: density.metrics.chatAvatar)
                .contactHover(name: chat.is_group ? "" : chat.name, arrowEdge: .bottom, claimsEvidencePin: false)
                .overlay(alignment: .bottomTrailing) {
                    // 4 pt out, as in Search People: at 2 pt the ring
                    // clipped the monogram's trailing letter.
                    if let presence {
                        PresenceBadge(status: presence, size: ChatRowStyle.badgeSize).offset(x: 4, y: 4)
                    } else if style.muteCorner == .bottomTrailing {
                        MuteBadge(size: ChatRowStyle.badgeSize).offset(x: 4, y: 4)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if style.muteCorner == .topTrailing {
                        MuteBadge(size: ChatRowStyle.badgeSize).offset(x: 4, y: -4)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(chat.name)
                        .font(AppFont.body(scale).weight(style.nameWeight))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text(ChatListFormat.previewTime(chat.last_message_time, now: now))
                        .font(AppFont.caption(scale).weight(style.timeWeight))
                        .foregroundStyle(style.previewPrimary ? .primary : .secondary)
                        .fixedSize()
                }
                // Send state leads line 2 in a reserved slot (R13): the
                // preview starts at the same x whether or not the newest
                // message failed. Trailing status indicators sit on line 2,
                // off the name line, laid out only when present.
                HStack(spacing: 2) {
                    Image(systemName: "exclamationmark.circle")
                        .font(AppFont.caption(scale).weight(.semibold))
                        .foregroundStyle(Palette.failed)
                        .frame(width: Self.sendStateSlot * scale, alignment: .leading)
                        .opacity(notSent ? 1 : 0)
                        .accessibilityHidden(true)
                    Group {
                        if let conv, previewLine.isEmpty {
                            EmptyChatPreview(conv: conv, chatID: chat.id,
                                             hadMessages: chat.last_message_time != nil)
                        } else {
                            Text(preview)
                        }
                    }
                    .font(AppFont.subheadline(scale).weight(style.previewWeight))
                    .foregroundStyle(style.previewPrimary ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if pinned { slot("pin.fill") }
                    if muted { slot("bell.slash") }
                    if snoozed { slot("moon.zzz") }
                    if mentioned { slot("at") }
                }
            }
        }
        .padding(.vertical, density.metrics.chatRowVertical)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibility)
        .badge(Self.mentionBadge(mentioned: mentioned, unreadCount: mentionCount).map { Text($0) })
    }

    /// Stock List-row badge for a mentioned chat (§6.2): the unread
    /// count, or "@" when flagged with nothing counted. Nil unless
    /// mentioned, so plain unread rows badge nothing.
    static func mentionBadge(mentioned: Bool, unreadCount: Int) -> String? {
        guard mentioned else { return nil }
        return unreadCount > 0 ? "\(unreadCount)" : "@"
    }

    /// Leading send-state slot on line 2 (R13), at text scale 1.
    static let sendStateSlot: CGFloat = 14

    private var preview: String {
        let line = previewLine
        return line.isEmpty ? EmptyChatPreview.noMessages : line
    }

    private var previewLine: String {
        // A 1:1 row names the other person already: no "Name:" prefix
        // when they sent the newest message.
        let sender = chat.last_message_sender
        let shown = !chat.is_group && sender?.trimmingCharacters(in: .whitespaces) == chat.name ? nil : sender
        return ChatListFormat.previewLine(sender: shown, preview: chat.last_message_preview)
    }

    private func slot(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(AppFont.caption(scale))
            .foregroundStyle(.secondary)
            .frame(width: 12)
            .accessibilityHidden(true)
    }

    /// VoiceOver preview line: the same blank-vs-text rule the row draws
    /// (never "No messages yet" where the row intentionally shows blank
    /// while the open chat loads, fails, or already shows messages).
    private var accessibilityPreview: String {
        let line = previewLine
        guard line.isEmpty, let conv else { return EmptyChatPreview.noMessages }
        let text = EmptyChatPreview.line(open: conv.chatID == chat.id,
                                         loading: conv.loading || !conv.didLoad,
                                         failed: conv.error != nil, hasMessages: !conv.messages.isEmpty,
                                         hadMessages: chat.last_message_time != nil)
        return text.trimmingCharacters(in: .whitespaces).isEmpty ? "" : text
    }

    private var accessibility: String {
        Self.accessibilityLabel(name: chat.name, presence: presence?.availabilityTitle,
                                unread: unread, mentioned: mentioned, mentionCount: mentionCount,
                                pinned: pinned, muted: muted, snoozed: snoozed, notSent: notSent,
                                preview: accessibilityPreview)
    }

    /// Pure row VoiceOver label (unit-tested): the mention badge carries
    /// the UNREAD count, so it reads as unread — never as mentions —
    /// and a blank preview stays out of the label entirely.
    static func accessibilityLabel(name: String, presence: String?, unread: Bool, mentioned: Bool,
                                   mentionCount: Int, pinned: Bool, muted: Bool, snoozed: Bool,
                                   notSent: Bool, preview: String) -> String {
        var parts = [name]
        if let presence { parts.append(presence) }
        if unread && !(mentioned && mentionCount > 0) { parts.append("unread") }
        if mentioned {
            parts.append(mentionCount > 0 ? "\(mentionCount) unread" : "mentions you")
        }
        if pinned { parts.append("pinned") }
        if muted { parts.append("muted") }
        if snoozed { parts.append("snoozed") }
        if notSent { parts.append("not sent") }
        if !preview.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(preview) }
        return parts.joined(separator: ", ")
    }
}

/// Line 2 of a row with no preview: "No messages yet", unless this chat
/// is the open conversation and its messages are still loading or
/// failed to load; then the line stays blank (reserved, R13) so the list
/// never contradicts the detail pane. Observes the conversation only for
/// the rare empty row.
private struct EmptyChatPreview: View {
    static let noMessages = "No messages yet"
    @ObservedObject var conv: ConversationStore
    let chatID: String
    /// The list row has a last message whose text is empty (deleted,
    /// CHATSYNC S2): Teams leaves the line blank, never "No messages yet".
    var hadMessages = false

    var body: some View {
        // A space, not "", keeps the line's height when blank.
        Text(Self.line(open: conv.chatID == chatID, loading: conv.loading || !conv.didLoad,
                       failed: conv.error != nil, hasMessages: !conv.messages.isEmpty,
                       hadMessages: hadMessages))
    }

    /// Blank while the open chat is unsettled (loading, failed) or already
    /// shows messages the list row hasn't caught up with, and for a chat
    /// whose last message has no preview text.
    static func line(open: Bool, loading: Bool, failed: Bool, hasMessages: Bool, hadMessages: Bool = false) -> String {
        hadMessages || (open && (loading || failed || hasMessages)) ? " " : noMessages
    }
}
