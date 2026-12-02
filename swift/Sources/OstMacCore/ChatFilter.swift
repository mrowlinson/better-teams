// ChatFilter.swift — om-rules lane: notify/skip decision.
//
// Port of TeamsNotifier's TeamsCore/ChatFilter.swift, adapted for OstMac's
// RealtimeMessage (sender/senderID/text/raw/messageType/isEdit) and
// per-chat RulesConfig resolution. Two deliberate improvements over the
// TeamsNotifier semantics:
// - Keywords match whole words (case-insensitive, Unicode word
//   boundaries): "outage" skips "outages". Entries starting with `re:`
//   are raw case-insensitive regexes; invalid regexes never match.
// - Gates resolve per chat from in-scope rules in list order (see
//   RulesConfig.effective(forChat:)); keyword kinds merge in order.
//
// Skipped from the port: observability (no logging — the app decides what
// a skip/notify means for its UI).
import Foundation

/// Notify/skip decision. Pure; every branch covered by tests.
///
/// - Do-Not-Disturb: everything skipped (reason "dnd") — own Teams
///   presence is DoNotDisturb. Beats every gate below, mentions
///   included (no breakthrough). The app passes the live state.
/// - Quiet hours: everything skipped (reason "quiet-hours") inside the
///   local quiet state (schedule or manual DND via QuietHoursStore).
///   Beats every gate below except DND, mentions included (no
///   breakthrough). The app passes the live state.
/// - Muted: everything skipped (reason "muted") EXCEPT elevated
///   @me/@team mentions in otherwise-notifiable bodies, which notify
///   (reason "mention-breakthrough"). The app sets `rules.muted` to
///   the effective value before calling decide.
/// - Teams per-chat mute: chats muted in the Teams client skip with
///   reason "teams-muted" — except elevated mentions, which break
///   through like the global mute. Beats everything below (keywords,
///   meeting signals, plain mentions); DND, quiet hours, the global
///   mute, and the absolute per-chat mute/snooze above keep their
///   reason. (OstMac passes an empty set today — no Teams-side
///   source yet; the gate is ready for one.)
/// - OstMac per-chat mute: chats muted in Settings skip with reason
///   "chat-muted". Same level as the Teams mute (which keeps its
///   reason when both apply): beats keywords, meeting signals and
///   mentions — mentions do NOT break through here (a Settings mute
///   is absolute: never banners, never unread). A muted skip claims
///   no meeting window, so unmuting later still fires
///   meeting-starting for that meeting.
/// - Snoozed chats (d2-send): skip with reason "snoozed", one gate
///   below the Settings mute (a chat both muted and snoozed reports
///   "chat-muted"). Same absolute semantics: beats keywords, meeting
///   signals and mentions — mentions do NOT break through, never
///   banners, never unread. Claims no meeting window, so expiry (or
///   unsnooze) restores normal notify with no retroactive burst.
/// - Breakthrough limits: blocked words, structural bodies, meeting
///   signals, unlisted types, and skipped edits never break through
///   (the unmuted path would skip them too); own messages never break
///   through (self-mentions notify nobody).
/// - Keyword block: a block word in the message plain text forces SKIP
///   (reason "keyword-block"), through any filter notify. Checked first
///   after mute, so it beats the keyword allow below.
/// - Structural bodies (never notifiable, beat keyword-allow but yield
///   to keyword-block above so a blocked word keeps its reason):
///   empty-text, raw JSON ("json-blob"), fenced code ("code-blob"),
///   Facilitator close ("facilitator-close": folds, never opens).
/// - Meeting-start: Play beacons, meeting-metadata blobs, Facilitator
///   opens notify ONCE per chat per activity window (reason
///   "meeting-starting": the caller posts the synthesized "Meeting
///   starting: <chat>" body, never the raw text); repeats skip
///   ("meeting-start-suppressed"). Facilitator closes and
///   meeting-thread empty/JSON/code bodies extend an open window
///   (fold, never notify). The stateful overload below owns the
///   window; the stateless decide always takes the first-signal
///   branch (documented; the app uses the overload).
/// - Keyword allow: an allow word in the message plain text forces
///   NOTIFY (reason "keyword-allow"), through any filter skip (own,
///   type, edit, noisy). Both keyword gates yield to mute.
/// - Keyword match: case-insensitive WHOLE WORDS against the message
///   text, any chat; `re:` entries are case-insensitive regexes.
///   Opposing hits: BLOCK wins.
/// - Own messages: skipped (when skipOwnMessages). Sender match is MRI
///   preferred with a display-name backup (when matchByDisplayName).
/// - Non-text types: skipped unless listed in notifyTypes. A "*" entry
///   (written when the only-these-message-types rule is absent/disabled)
///   allows every type. An UNKNOWN type (core omitted `message_type`)
///   passes the gate — it cannot be classified, and failing closed
///   would silence new installs on old cores.
/// - Edits: skipped unless notifyOnEdit.
/// - Noisy chats (display name contains loudSubstring, case-insensitive):
///   notify ONLY on owner mention (MRI preferred, display-name backup
///   when matchByDisplayName) or — when noisyChannelMentions —
///   channel/Everyone mention.
/// - Mentions-only chats (d2-alerts, per-chat level): same gates and
///   reasons as noisy chats, scoped by chat id instead of name text.
/// - All other chats: notify.
public enum ChatFilter {
    public enum Decision: Sendable, Equatable {
        case notify(reason: String)
        case skip(reason: String)
    }

    /// Skip reason used for the mute gate.
    public static let mutedReason = "muted"

    /// Skip reason for chats muted in the Teams client. Beats every gate
    /// below the global mute, including meeting-starting and
    /// keyword-allow.
    public static let teamsMutedReason = "teams-muted"

    /// Skip reason for chats muted in OstMac Settings. Same level as
    /// the Teams mute (checked just after it, so a chat muted on both
    /// sides reports "teams-muted").
    public static let chatMutedReason = "chat-muted"

    /// Skip reason for snoozed chats (d2-send). Same level as the
    /// Settings mute (checked just after it, so a chat both muted and
    /// snoozed reports "chat-muted").
    public static let snoozedReason = "snoozed"

    /// Notify reason for the meeting-start gate. The caller posts the
    /// synthesized "Meeting starting: <chat>" body for this reason,
    /// never the triggering message's raw text.
    public static let meetingStartingReason = "meeting-starting"

    /// Stateless decide: meeting open-signals (Play beacons, meeting
    /// blobs, Facilitator opens) always take the first-signal branch
    /// (notify "meeting-starting"). Prefer the stateful overload: it
    /// suppresses repeats within the per-chat window.
    public static func decide(
        message: RealtimeMessage,
        chatDisplayName: String,
        ownerMRI: String?,
        rules: RulesConfig,
        teamsMutedChatIDs: Set<String> = [],
        dndActive: Bool = false,
        quietActive: Bool = false,
        snoozedChatIDs: Set<String> = []
    ) -> Decision {
        decideCore(
            message: message, chatDisplayName: chatDisplayName,
            ownerMRI: ownerMRI, eff: rules.effective(forChat: chatDisplayName),
            teamsMutedChatIDs: teamsMutedChatIDs,
            dndActive: dndActive, quietActive: quietActive,
            snoozedChatIDs: snoozedChatIDs,
            claimMeetingStart: { _ in true },
            noteMeetingActivity: { _ in }
        )
    }

    /// Stateful decide: first meeting signal per chat notifies
    /// ("meeting-starting"); repeats within the per-chat window skip
    /// ("meeting-start-suppressed"); a later meeting (gap > window)
    /// notifies again. The app keeps one MeetingStartDedup for the
    /// process and passes `now` per message.
    public static func decide(
        message: RealtimeMessage,
        chatDisplayName: String,
        ownerMRI: String?,
        rules: RulesConfig,
        meetingDedup: inout MeetingStartDedup,
        now: Date,
        teamsMutedChatIDs: Set<String> = [],
        dndActive: Bool = false,
        quietActive: Bool = false,
        snoozedChatIDs: Set<String> = []
    ) -> Decision {
        decideCore(
            message: message, chatDisplayName: chatDisplayName,
            ownerMRI: ownerMRI, eff: rules.effective(forChat: chatDisplayName),
            teamsMutedChatIDs: teamsMutedChatIDs,
            dndActive: dndActive, quietActive: quietActive,
            snoozedChatIDs: snoozedChatIDs,
            claimMeetingStart: { chatID in meetingDedup.shouldNotify(chatID: chatID, date: now) },
            noteMeetingActivity: { chatID in meetingDedup.observe(chatID: chatID, date: now) }
        )
    }

    static func decideCore(
        message: RealtimeMessage,
        chatDisplayName: String,
        ownerMRI: String?,
        eff: EffectiveRules,
        teamsMutedChatIDs: Set<String>,
        dndActive: Bool,
        quietActive: Bool,
        snoozedChatIDs: Set<String>,
        claimMeetingStart: (String) -> Bool,
        noteMeetingActivity: (String) -> Void
    ) -> Decision {
        // DND + quiet hours first: suppress everything, mentions
        // included (no breakthrough — stronger than mute). C6 priority
        // access: priority chats skip only these two gates (mutes,
        // snooze and blocks below still hold).
        let priority = eff.priorityChatIDs.contains(message.chatID)
        if dndActive, !priority {
            return .skip(reason: MentionAlert.dndReason)
        }
        if quietActive, !priority {
            return .skip(reason: MentionAlert.quietReason)
        }
        // Classified once up front: the mute gates read it for the
        // breakthrough check (no window claim there — the switch below
        // stays the single claim site), then the normal path reuses it.
        let text = message.text
        let signal = MeetingSignal.classify(
            text: text, content: message.raw ?? text,
            chatID: message.chatID, senderName: message.sender,
            chatDisplayName: chatDisplayName
        )
        // Absolute per-chat silence (Settings mute + snooze): resolved
        // FIRST so a breakthrough below can never revive a silenced
        // chat — one precedence for banner, unread and review. Labels
        // preserve every legacy order: the snooze keeps its own reason
        // under any mute above (its zero-unread contract never accrues,
        // not even to the muted bucket); a both-muted-and-snoozed chat
        // still reports chat-muted; the Settings mute keeps
        // global > Teams > per-chat. Claims no meeting window.
        let perChatMuted = eff.mutedChatIDs.contains(message.chatID)
        let snoozed = snoozedChatIDs.contains(message.chatID)
        if snoozed, !perChatMuted {
            return .skip(reason: snoozedReason)
        }
        let silenced = perChatMuted || snoozed
        // Mute gate: suppresses all message notifications except
        // elevated mentions (breakthrough) — never through absolute
        // per-chat silence.
        if eff.muted {
            if !silenced,
               breaksThrough(
                   message: message, text: text, signal: signal,
                   ownerMRI: ownerMRI, eff: eff)
            {
                return .notify(reason: MentionAlert.breakthroughReason)
            }
            return .skip(reason: mutedReason)
        }
        // Teams per-chat mute: beats everything below (keyword gates,
        // meeting signals, plain mentions) except elevated mentions —
        // never through absolute per-chat silence. Above the meeting
        // branch on purpose: a muted skip claims no window, so
        // unmuting later still fires meeting-starting for that meeting.
        if teamsMutedChatIDs.contains(message.chatID) {
            if !silenced,
               breaksThrough(
                   message: message, text: text, signal: signal,
                   ownerMRI: ownerMRI, eff: eff)
            {
                return .notify(reason: MentionAlert.breakthroughReason)
            }
            return .skip(reason: teamsMutedReason)
        }
        if silenced {
            return .skip(reason: chatMutedReason)
        }
        // Keyword block beats everything below (keeps its reason even
        // on structural/meeting bodies).
        if eff.blockMatcher.contains(text) {
            return .skip(reason: "keyword-block")
        }
        // Structural bodies: never notifiable, beat keyword-allow.
        // Meeting-thread folds extend an open window (never open one).
        switch signal {
        case .emptyText:
            if MeetingSignal.isMeetingThread(message.chatID) { noteMeetingActivity(message.chatID) }
            return .skip(reason: "empty-text")
        case .jsonBlob:
            if MeetingSignal.isMeetingThread(message.chatID) { noteMeetingActivity(message.chatID) }
            return .skip(reason: "json-blob")
        case .codeBlob:
            if MeetingSignal.isMeetingThread(message.chatID) { noteMeetingActivity(message.chatID) }
            return .skip(reason: "code-blob")
        case .facilitatorClose:
            noteMeetingActivity(message.chatID)
            return .skip(reason: "facilitator-close")
        case .playBeacon, .meetingBlob, .facilitatorOpen:
            if claimMeetingStart(message.chatID) {
                return .notify(reason: meetingStartingReason)
            }
            return .skip(reason: "meeting-start-suppressed")
        case .normal:
            break
        }
        if eff.allowMatcher.contains(text) {
            return .notify(reason: "keyword-allow")
        }
        // Own message?
        if eff.skipOwnMessages, isOwnMessage(
            senderMRI: message.senderID, senderName: message.sender,
            ownerMRI: ownerMRI, ownerDisplayName: eff.ownerDisplayName,
            matchByName: eff.matchByDisplayName
        ) {
            return .skip(reason: "own-message")
        }
        // Type gate on first messagetype segment (Text, RichText, ...).
        // Unknown (core omitted it): pass — unclassifiable, never skip.
        let rawType = (message.messageType ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawType.isEmpty {
            let head = rawType.split(separator: "/").first.map(String.init) ?? rawType
            if !eff.notifyTypes.contains(NotifyRule.allowAllMarker),
               !eff.notifyTypes.contains(where: { $0.caseInsensitiveCompare(head) == .orderedSame })
            {
                return .skip(reason: "type:\(head)")
            }
        }
        // Edits.
        if message.isEdit, !eff.notifyOnEdit {
            return .skip(reason: "edit")
        }
        // Noisy-chat rule, plus per-chat mentions-only (d2-alerts):
        // a mentions-only chat runs the SAME mention gates as a loud
        // chat (same reasons), scoped by chat id instead of name text.
        // Keyword-allow already notified above (noisy parity); block
        // likewise already skipped.
        if eff.mentionOnlyChatIDs.contains(message.chatID)
            || isLoudChat(chatDisplayName, substring: eff.loudSubstring)
        {
            if Mentions.mentionsOwner(message.mentions, ownerMRI: ownerMRI, ownerDisplayName: eff.ownerDisplayName, matchByName: eff.matchByDisplayName) {
                return .notify(reason: "loud-owner-mention")
            }
            if eff.noisyChannelMentions, Mentions.mentionsChannelOrEveryone(message.mentions) {
                return .notify(reason: "loud-channel-mention")
            }
            return .skip(reason: "loud-no-mention")
        }
        return .notify(reason: "chat-message")
    }

    /// Mute-breakthrough gate: true only for a normal-body elevated
    /// mention that the unmuted path would notify — not blocked, not
    /// structural/meeting, type + edit gates pass, and not the owner's
    /// own message. Meeting open-signals never break through (beacons
    /// carry no mentions; the window claim stays single-owner below).
    static func breaksThrough(
        message: RealtimeMessage, text: String,
        signal: MeetingSignal, ownerMRI: String?, eff: EffectiveRules
    ) -> Bool {
        guard signal == .normal else { return false }
        if eff.blockMatcher.contains(text) { return false }
        if isOwnMessage(
            senderMRI: message.senderID, senderName: message.sender,
            ownerMRI: ownerMRI, ownerDisplayName: eff.ownerDisplayName,
            matchByName: eff.matchByDisplayName
        ) { return false }
        guard MentionAlert.isElevated(
            mentions: message.mentions, ownerMRI: ownerMRI,
            ownerDisplayName: eff.ownerDisplayName,
            matchByName: eff.matchByDisplayName)
        else { return false }
        return passesTypeAndEditGates(message: message, eff: eff)
    }

    /// Type + edit gates as a predicate (mirror of the gates below:
    /// unknown types pass, edits need notifyOnEdit).
    static func passesTypeAndEditGates(message: RealtimeMessage, eff: EffectiveRules) -> Bool {
        let rawType = (message.messageType ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawType.isEmpty {
            let head = rawType.split(separator: "/").first.map(String.init) ?? rawType
            if !eff.notifyTypes.contains(NotifyRule.allowAllMarker),
               !eff.notifyTypes.contains(where: { $0.caseInsensitiveCompare(head) == .orderedSame })
            {
                return false
            }
        }
        if message.isEdit, !eff.notifyOnEdit { return false }
        return true
    }

    static func isOwnMessage(senderMRI: String?, senderName: String, ownerMRI: String?, ownerDisplayName: String, matchByName: Bool = true) -> Bool {
        if let ownerMRI, !ownerMRI.isEmpty, let sender = senderMRI, !sender.isEmpty {
            return sender.caseInsensitiveCompare(ownerMRI) == .orderedSame
        }
        // MRI unknown: fall back to sender display-name match (unless the
        // name-backup gate is off: IDs only). Empty names never match
        // (avoid muting everything when unconfigured).
        guard matchByName else { return false }
        let a = senderName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let b = ownerDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !a.isEmpty && a == b
    }

    static func isLoudChat(_ name: String, substring: String) -> Bool {
        guard !substring.isEmpty else { return false }
        return name.range(of: substring, options: .caseInsensitive) != nil
    }
}

/// Keyword matching with whole-word boundaries plus opt-in regex.
///
/// - Plain entries match case-insensitively on word boundaries
///   ("outage" hits "OUTAGE in prod", misses "outages"). Boundary
///   markers attach only where the phrase edge is a word char, so
///   symbol-heavy entries ("c++", "#release") still match.
/// - `re:`-prefixed entries are raw case-insensitive regexes
///   ("re:sev-?\\d+" hits "sev123"). Invalid regexes never match.
/// - Empty lists never hit; blank entries are skipped.
public enum KeywordMatch {
    /// Prefix marking a raw-regex keyword.
    public static let regexPrefix = "re:"

    public static func contains(_ text: String, _ keywords: [String]) -> Bool {
        KeywordMatcher.cached(keywords: keywords).contains(text)
    }

    /// The `re:` entries that can never match (empty pattern or
    /// uncompilable). Plain entries are always valid (escaped
    /// literally). Used by normalizeRules() to warn instead of
    /// silently dropping.
    public static func invalidRegexEntries(in keywords: [String]) -> [String] {
        keywords.filter {
            let kw = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            guard kw.hasPrefix(regexPrefix) else { return false }
            let pattern = String(kw.dropFirst(regexPrefix.count))
            guard !pattern.isEmpty else { return true }
            return (try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)) == nil
        }
    }

    /// Escaped literal with `\b` where the phrase edge is a word char.
    static func wordPattern(for phrase: String) -> String {
        let esc = NSRegularExpression.escapedPattern(for: phrase)
        let pre = phrase.first.map(isWordChar) == true ? "\\b" : ""
        let suf = phrase.last.map(isWordChar) == true ? "\\b" : ""
        return pre + esc + suf
    }

    static func isWordChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_"
    }
}

/// Precompiled keyword matcher: every entry compiled ONCE (plain
/// entries via the word-boundary pattern, `re:` entries raw), then
/// reused per message. resolve() builds one per keyword gate, so
/// the filter never recompiles per event. Caps: the first 50
/// entries compile (the rest are dropped); matching scans the
/// first 4096 input chars. Invalid `re:` entries compile to
/// nothing (never match — normalizeRules() flags them at load).
///
/// `EffectiveRules` is rebuilt per message, so its init takes the
/// matcher from the shared cache below: identical keyword lists
/// reuse one compilation, and a rule change compiles once, then
/// reuses. Use `cached(keywords:)` for any per-event construction.
public struct KeywordMatcher: Sendable, Equatable {
    /// Max entries compiled (first N win, in list order).
    public static let maxPatterns = 50
    /// Max input chars scanned per contains().
    public static let maxInputChars = 4096

    /// Source entries, trimmed (the compared identity: same sources
    /// = same matcher; compiled forms derive from these).
    public let sources: [String]
    /// Compiled forms, in source order (invalid entries omitted).
    let regexes: [NSRegularExpression]

    public init(keywords: [String]) {
        var sources: [String] = []
        var regexes: [NSRegularExpression] = []
        sources.reserveCapacity(min(keywords.count, Self.maxPatterns))
        regexes.reserveCapacity(min(keywords.count, Self.maxPatterns))
        for raw in keywords.prefix(Self.maxPatterns) {
            let kw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !kw.isEmpty else { continue }
            sources.append(kw)
            if kw.hasPrefix(KeywordMatch.regexPrefix) {
                let pattern = String(kw.dropFirst(KeywordMatch.regexPrefix.count))
                if !pattern.isEmpty,
                   let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
                {
                    regexes.append(re)
                }
            } else if let re = try? NSRegularExpression(
                pattern: KeywordMatch.wordPattern(for: kw), options: .caseInsensitive)
            {
                regexes.append(re)
            }
        }
        self.sources = sources
        self.regexes = regexes
    }

    public static func == (lhs: KeywordMatcher, rhs: KeywordMatcher) -> Bool {
        lhs.sources == rhs.sources
    }

    public func contains(_ text: String) -> Bool {
        guard !regexes.isEmpty, !text.isEmpty else { return false }
        let head = text.count > Self.maxInputChars ? String(text.prefix(Self.maxInputChars)) : text
        let range = NSRange(head.startIndex..<head.endIndex, in: head)
        for re in regexes where re.firstMatch(in: head, range: range) != nil {
            return true
        }
        return false
    }

    /// Shared compiled matcher for per-event construction
    /// (EffectiveRules, KeywordMatch.contains): identical keyword
    /// lists reuse one compilation.
    public static func cached(keywords: [String]) -> KeywordMatcher {
        KeywordMatcherCache.shared.matcher(for: keywords)
    }
}

/// Lock-guarded compiled-matcher cache: rule changes compile once
/// (new source list), steady-state messages reuse. Bounded (8
/// entries): keyword churn cannot grow it without limit.
private final class KeywordMatcherCache: @unchecked Sendable {
    static let shared = KeywordMatcherCache()
    private let lock = NSLock()
    private var bySources: [[String]: KeywordMatcher] = [:]

    func matcher(for keywords: [String]) -> KeywordMatcher {
        lock.lock()
        defer { lock.unlock() }
        if let hit = bySources[keywords] { return hit }
        let built = KeywordMatcher(keywords: keywords)
        if bySources.count >= 8 { bySources.removeAll() }
        bySources[keywords] = built
        return built
    }
}
