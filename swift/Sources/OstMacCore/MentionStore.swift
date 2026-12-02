// MentionStore.swift — om-mentions lane: threads that mention the owner.
//
// Membership accrues ONLY on owner mentions mined from the event's
// unstripped raw (Mention spans + `<at>` tags, MRI preferred with a
// display-name backup — same gate as the noisy-chat rules), plus
// @everyone in chats (never channel blasts). Own
// messages never accrue (self-mentions notify nobody); the open chat
// never accrues (its bubbles are already visible); opening a chat
// clears it. The sidebar's Mentions row filters to these ids.
//
// om-mention-alerts: the flag count drives the Dock tile (nil at zero).
// Mute/DND/quiet never stop flagging (the row is the review queue, not
// an interruption — banners/sounds are what those suppress).
//
//   let mentions = MentionStore() // live dock badge
//   mentions.ingest(realtime: msg, ownName: conv.ownDisplayName,
//                   ownerMRI: mri, openChatID: openChatID)
//   mentions.markRead(chatID: id) // on open
//
// Threading: @MainActor (ObservableObject for the sidebar + NSApp dock).
// Mentions made before launch come from the activity feed: every chat
// list fetch reads it and `seed(_:)` adopts its unreviewed chat
// mentions (ChatListSeed). `noteThread(chatID:messages:ownName:)` stays
// the seam for callers that already hold history.
// The dock sink is injectable for tests (FakeDockBadge records labels).
import Foundation

/// Chat ids with an unreviewed owner mention (sidebar filter source).
@MainActor
public final class MentionStore: ObservableObject {
    /// Mentioning chat ids. Cleared ids are absent, never stored empty.
    @Published public private(set) var mentionedIDs: Set<String> = []

    /// Ids flagged by a server seed (activity feed), not a live event:
    /// a later seed that no longer lists one clears only these.
    private var seededIDs: Set<String> = []
    /// When each chat was last opened here: a seed never re-flags a
    /// mention the owner already saw in this app.
    private var readAt: [String: Date] = [:]

    private let dock: any DockBadging

    /// Nonisolated so views can take a default `MentionStore()` in
    /// their (nonisolated) inits; all members stay main-actor-isolated.
    public nonisolated init(dock: (any DockBadging)? = nil) {
        self.dock = dock ?? SystemDockBadge()
    }

    /// Mentioning-thread count (the Mentions row badge).
    public var count: Int {
        mentionedIDs.count
    }

    /// Dock label for the current count: nil at zero (clears the tile).
    public var badgeLabel: String? {
        Self.badgeLabel(forCount: count)
    }

    /// Pure label: nil at zero, else the decimal count.
    nonisolated public static func badgeLabel(forCount count: Int) -> String? {
        count > 0 ? "\(count)" : nil
    }

    /// True when the chat is currently flagged.
    public func contains(chatID: String) -> Bool {
        mentionedIDs.contains(chatID)
    }

    /// Pure accrual gate: the event must mine an owner mention, must
    /// not be the owner's own message, must carry a non-blank chat id,
    /// and must not belong to the open chat. MRI matching prefers
    /// `ownerMRI` with a display-name backup (`ownName`); both blank
    /// still match nothing (fail closed — never flag the world when
    /// identity is unresolved).
    nonisolated public static func shouldFlag(
        message: RealtimeMessage, ownName: String?,
        ownerMRI: String?, openChatID: String?,
        visibleChatIDs: Set<String> = []
    ) -> Bool {
        let own = ownName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !message.chatID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if visibleChatIDs.contains(message.chatID) { return false }
        if let open = openChatID, open == message.chatID { return false }
        if isOwnMessage(message, ownerMRI: ownerMRI, ownName: own) { return false }
        // One parse, one gate: split-name joins need adjacent spans, so
        // unrelated mentions in different parts never join (same gate as
        // history, notifications and catch-up).
        let spans = Mentions.parseSpans(content: message.raw ?? "")
        if Mentions.mentionsOwner(
            spans: spans, ownerMRI: ownerMRI, ownerDisplayName: own) { return true }
        // @everyone in a chat is a mention too (Teams files it in the
        // activity feed as mentionInChat/everyone, which seeds this
        // store); channel/team blasts stay out.
        return isChat(message.chatID)
            && Mentions.mentionsChannelOrEveryone(spans.map(\.mention))
    }

    /// Flag one live event's chat when it mentions the owner. Own
    /// messages, open-chat events, and non-mentions are no-ops (no dock
    /// write); re-flagging an already-flagged chat is a no-op too.
    public func ingest(
        realtime message: RealtimeMessage, ownName: String?,
        ownerMRI: String?, openChatID: String?,
        visibleChatIDs: Set<String> = []
    ) {
        guard Self.shouldFlag(
            message: message, ownName: ownName,
            ownerMRI: ownerMRI, openChatID: openChatID,
            visibleChatIDs: visibleChatIDs)
        else { return }
        seededIDs.remove(message.chatID)
        if mentionedIDs.insert(message.chatID).inserted {
            syncDock()
        }
    }

    /// Explicit history seam: flag `chatID` when any loaded message
    /// mines an owner mention. Blank ids and blank owners are no-ops
    /// (no dock write). Own messages never accrue (review-misc6: the
    /// live path excluded them, the history path did not — self-mentions
    /// notify nobody), matching the live parity rule below. A confirmed
    /// history mention promotes a seed-owned flag to live (ingest()
    /// parity: a later seed that no longer lists the chat never clears
    /// it). A chat opened after its newest mentioning message holds
    /// nothing unseen (read-watermark check).
    public func noteThread(chatID: String, messages: [ChatMessage], ownName: String?) {
        guard !chatID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var latest: Date? = nil
        var found = false
        for m in messages {
            guard !Self.isOwnHistoryMessage(m, ownName: ownName),
                  m.mentionsOwner(ownName: ownName)
            else { continue }
            found = true
            if let d = TeamsTime.parseISO(m.timestamp),
               latest == nil || d > latest!
            {
                latest = d
            }
        }
        guard found else { return }
        // Unparseable stamps fail open (flag): only a verified newer
        // read suppresses the flag, never a missing clock.
        if let opened = readAt[chatID], opened >= (latest ?? Date()) { return }
        seededIDs.remove(chatID)
        if mentionedIDs.insert(chatID).inserted {
            syncDock()
        }
    }

    /// History own-message check: the stamped `isOwn` flag, or a sender
    /// matching the owner name (trimmed, case-insensitive, blank never
    /// matches — the live name-backup parity).
    nonisolated static func isOwnHistoryMessage(_ message: ChatMessage, ownName: String?) -> Bool {
        if message.isOwn { return true }
        guard let own = ownName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !own.isEmpty
        else { return false }
        let sender = message.sender.trimmingCharacters(in: .whitespacesAndNewlines)
        return !sender.isEmpty && sender.caseInsensitiveCompare(own) == .orderedSame
    }

    /// Opening a chat clears its flag (mentions now visible).
    /// Unknown ids are a no-op (no dock write).
    public func markRead(chatID: String) {
        readAt[chatID] = Date()
        seededIDs.remove(chatID)
        guard mentionedIDs.remove(chatID) != nil else { return }
        syncDock()
    }

    /// Re-flag one chat cleared by a batch mark-read whose server write
    /// then failed (msg-s2b F2): the exact inverse of `markRead` for a
    /// chat this batch cleared. Already-flagged ids are a no-op (no dock
    /// write). Callers restore only when nothing newer superseded the
    /// clear, so this never revives a reviewed mention.
    public func restoreFlag(chatID: String) {
        guard mentionedIDs.insert(chatID).inserted else { return }
        syncDock()
    }

    /// Clear every flag (sign-out). Empty is a no-op (no dock write).
    public func markAllRead() {
        seededIDs.removeAll()
        readAt.removeAll()
        guard !mentionedIDs.isEmpty else { return }
        mentionedIDs.removeAll()
        syncDock()
    }

    /// Demo/test seeding: adopt a canned flag set wholesale. Adopting
    /// the current set is a no-op (no dock write).
    public func adopt(_ ids: Set<String>) {
        guard mentionedIDs != ids else { return }
        mentionedIDs = ids
        syncDock()
    }

    /// Demo seed: flags the demo chats ALONGSIDE whatever is already
    /// flagged — a wholesale `adopt` here would wipe mentions accrued
    /// before the first selection change. Re-seeding is a no-op.
    public func seedDemo(_ ids: Set<String>) {
        let next = mentionedIDs.union(ids)
        guard next != mentionedIDs else { return }
        mentionedIDs = next
        syncDock()
    }

    /// Adopt the activity feed's unreviewed chat mentions (chat id →
    /// newest mention time, ChatListSeed.mentionedChats) so the Mentions
    /// filter is right after launch. Seeded flags the feed no longer
    /// lists clear; live flags and chats opened here since the mention
    /// stay as they are. Publishes and writes the dock only on a change.
    public func seed(_ flagged: [String: Date]) {
        var next = mentionedIDs
        var seeded = seededIDs
        for (id, at) in flagged where !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let opened = readAt[id], opened >= at { continue }
            if next.insert(id).inserted { seeded.insert(id) }
        }
        for id in seeded where flagged[id] == nil {
            next.remove(id)
            seeded.remove(id)
        }
        seededIDs = seeded
        guard next != mentionedIDs else { return }
        mentionedIDs = next
        syncDock()
    }

    /// Chat (not channel) thread id: channel @team/@channel blasts
    /// never flag. One channel policy (ConversationStore parity): live
    /// `19:…@thread.tacv2`/legacy `@thread.skype` plus demo `demo-chan-…`
    /// channels all count as channels, so an @everyone there never flags.
    nonisolated static func isChat(_ id: String) -> Bool {
        !ConversationStore.isChannelConversation(id)
    }

    private func syncDock() {
        dock.setBadge(badgeLabel)
    }

    /// Owner's own message? MRI preferred; display-name backup when the
    /// event carried no sender MRI. Blank identities never match
    /// (ChatFilter.isOwnMessage parity minus the configurable gate —
    /// the mention tracker always name-matches, like the mine gate).
    nonisolated static func isOwnMessage(
        _ message: RealtimeMessage, ownerMRI: String?, ownName: String
    ) -> Bool {
        if let ownerMRI, !ownerMRI.isEmpty,
           let sender = message.senderID, !sender.isEmpty
        {
            return sender.caseInsensitiveCompare(ownerMRI) == .orderedSame
        }
        let a = message.sender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let b = ownName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !a.isEmpty && !b.isEmpty && a == b
    }
}
