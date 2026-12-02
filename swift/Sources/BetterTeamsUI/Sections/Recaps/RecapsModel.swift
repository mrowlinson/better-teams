// RecapsModel.swift — Recaps rows and pane states (UI-SPEC §6.7, R18).
// Pure values: one row per meeting, merging the recording and the
// transcript Teams writes side by side (same file stem).
import Foundation
import OstMacCore

/// One meeting's recap: its recording, its transcript, or both.
struct Recap: Identifiable, Equatable {
    /// Recording id when there is one, else the transcript id (route key).
    let id: String
    let title: String
    let recording: RecordingItem?
    let transcript: TranscriptItem?
    let date: Date?
    /// RECAP2: the meeting chat this recap belongs to (read the way Teams
    /// reads it); nil for drive files with no matched meeting chat.
    var threadID: String? = nil

    var source: String? { recording?.source ?? transcript?.source }
    var webURL: String? { recording?.web_url ?? transcript?.web_url }

    /// "Recording and Transcript", "Recording", "Transcript", or
    /// "Meeting" (a meeting chat, parts read when opened).
    var kind: String {
        switch (recording != nil, transcript != nil) {
        case (true, true): "Recording and Transcript"
        case (true, false): "Recording"
        case (false, true): "Transcript"
        default: "Meeting"
        }
    }

    var symbol: String {
        if recording != nil { return "film" }
        return transcript != nil ? "doc.text" : "person.2.wave.2"
    }

    func matches(_ filter: String) -> Bool {
        filter.isEmpty || title.localizedCaseInsensitiveContains(filter)
            || (source?.localizedCaseInsensitiveContains(filter) ?? false)
    }

    /// Recordings and transcripts merged per meeting (file stem), newest
    /// first; undated rows keep their service order after dated ones.
    /// One-to-one: every transcript is consumed at most once, so a
    /// recurring title never shows one meeting's transcript on every
    /// same-stem recording. Ranked by verified drive identity, then
    /// nearest instant, then list order.
    static func merge(recordings: [RecordingItem], transcripts: [TranscriptItem]) -> [Recap] {
        var pool: [String: [TranscriptItem]] = [:]
        for t in transcripts { pool[t.stem, default: []].append(t) }
        var out: [Recap] = []
        for r in recordings {
            let stem = TranscriptItem.stem(of: r.name)
            var t: TranscriptItem?
            if let candidates = pool[stem] {
                t = bestTranscript(for: r, in: candidates)
                if let t {
                    pool[stem] = candidates.filter { $0.id != t.id }
                    if pool[stem]?.isEmpty == true { pool.removeValue(forKey: stem) }
                }
            }
            out.append(Recap(id: r.id, title: r.displayName, recording: r, transcript: t,
                             date: PlannerFormat.dueDate(r.created ?? r.modified)))
        }
        for t in transcripts where pool[t.stem]?.contains(where: { $0.id == t.id }) == true {
            out.append(Recap(id: t.id, title: t.displayName, recording: nil, transcript: t,
                             date: PlannerFormat.dueDate(t.created ?? t.modified)))
        }
        return out.enumerated().sorted { a, b in
            switch (a.element.date, b.element.date) {
            case let (x?, y?) where x != y: return x > y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// Best same-stem transcript for a recording (nil when empty):
    /// verified drive identity first, then nearest instant, then list
    /// order. Pure for tests.
    static func bestTranscript(for r: RecordingItem,
                               in candidates: [TranscriptItem]) -> TranscriptItem? {
        candidates.enumerated().min {
            rank(recording: r, transcript: $0.element, index: $0.offset)
                < rank(recording: r, transcript: $1.element, index: $1.offset)
        }?.element
    }

    private static func rank(recording r: RecordingItem, transcript t: TranscriptItem,
                             index: Int) -> (Int, Double, Int) {
        let driveMiss = (r.drive_id != nil && r.drive_id == t.drive_id) ? 0 : 1
        let distance: Double
        if let rd = PlannerFormat.dueDate(r.created ?? r.modified),
           let td = PlannerFormat.dueDate(t.created ?? t.modified) {
            distance = abs(rd.timeIntervalSince(td))
        } else {
            distance = .infinity
        }
        return (driveMiss, distance, index)
    }
}

extension Recap {
    /// RECAP2: meeting chats join the drive recaps (Recaps app), so a
    /// meeting whose recording and transcript live in the ORGANIZER's
    /// OneDrive (never in the signed-in user's drive lists) is listed
    /// too. A drive recap whose name matches a meeting chat takes the
    /// chat's thread (one row per meeting); other meeting chats active in
    /// the last `days` days add a row each (newest `limit`).
    static func withMeetingChats(_ recaps: [Recap], chats: [ChatItem], now: Date = Date(),
                                 days: Int = 90, limit: Int = 60) -> [Recap] {
        let meetings = chats.filter { ChatKind.of(chatID: $0.chatId, isGroup: $0.is_group) == .meeting }
        guard !meetings.isEmpty else { return recaps }
        var out = recaps
        var claimed = Set<Int>()
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        var extra: [Recap] = []
        for chat in meetings {
            let key = ChatRecapMatch.meetingKey(chat.name)
            if !key.isEmpty {
                let candidates = out.indices.filter { !claimed.contains($0) && out[$0].threadID == nil
                    && [out[$0].recording?.name, out[$0].transcript?.name, out[$0].title].compactMap { $0 }
                        .contains { ChatRecapMatch.meetingKey($0) == key } }
                if let i = Self.claim(candidates, in: out,
                                      chatDate: PlannerFormat.dueDate(chat.last_message_time)) {
                    out[i].threadID = chat.chatId
                    claimed.insert(i)
                    continue
                }
            }
            let date = PlannerFormat.dueDate(chat.last_message_time)
            guard let date, date >= cutoff else { continue }
            extra.append(Recap(id: chat.chatId, title: chat.name, recording: nil, transcript: nil,
                               date: date, threadID: chat.chatId))
        }
        extra.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        let all = out + extra.prefix(limit)
        return all.enumerated().sorted { a, b in
            switch (a.element.date, b.element.date) {
            case let (x?, y?) where x != y: return x > y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// The one recap a meeting chat may take (nil = decline): single
    /// title match wins outright; several match only with a strictly
    /// nearest date to the chat (time disambiguation); ties, dateless
    /// multiples and mixed dated/undated sets decline, so a recurring
    /// or identically named meeting never shows another meeting's
    /// files. Pure for tests.
    static func claim(_ candidates: [Int], in recaps: [Recap], chatDate: Date?) -> Int? {
        guard let first = candidates.first else { return nil }
        guard candidates.count > 1 else { return first }
        guard let chatDate else { return nil }
        let dated = candidates.compactMap { i -> (Int, TimeInterval)? in
            guard let d = recaps[i].date else { return nil }
            return (i, abs(d.timeIntervalSince(chatDate)))
        }
        guard dated.count == candidates.count,
              let best = dated.min(by: { $0.1 < $1.1 }),
              dated.filter({ $0.1 == best.1 }).count == 1 else { return nil }
        return best.0
    }
}

/// A meeting chat's recap (chat Recap tab): the newest recap whose
/// meeting title is the chat's name. Teams names the recording and the
/// transcript after the meeting (`<title>-<yyyyMMdd_HHmmss>-Meeting
/// Recording.mp4`), and the meeting chat after the meeting too.
enum ChatRecapMatch {
    static func recap(forChatNamed name: String, in recaps: [Recap]) -> Recap? {
        let want = key(name)
        guard !want.isEmpty else { return nil }
        return recaps.first { r in
            [r.recording?.name, r.transcript?.name, r.title].compactMap { $0 }.contains { meetingKey($0) == want }
        }
    }

    /// The drive files for one meeting chat's viewer: the title match
    /// only when it is unambiguous (exactly one). An ambiguous match
    /// declines (nil) rather than showing another meeting's files in
    /// this meeting's viewer.
    static func uniqueRecap(forChatNamed name: String, in recaps: [Recap]) -> Recap? {
        let want = key(name)
        guard !want.isEmpty else { return nil }
        let hits = recaps.filter { r in
            [r.recording?.name, r.transcript?.name, r.title].compactMap { $0 }.contains { meetingKey($0) == want }
        }
        return hits.count == 1 ? hits.first : nil
    }

    /// The meeting-title part of a recording/transcript file name or a
    /// recap title: extension, ` · date`, and the Teams
    /// `-<date>_<time>-Meeting Recording|Transcript` tail dropped.
    static func meetingKey(_ raw: String) -> String {
        var s = raw
        if let dot = s.range(of: ".", options: .backwards), s[dot.upperBound...].count <= 4 { s = String(s[..<dot.lowerBound]) }
        if let mid = s.range(of: " \u{00B7} ") { s = String(s[..<mid.lowerBound]) }
        if let tail = s.range(of: #"-\d{8}_\d{6}.*$"#, options: .regularExpression) { s = String(s[..<tail.lowerBound]) }
        return key(s)
    }

    private static func key(_ s: String) -> String {
        s.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(String.init).joined()
    }
}

/// What the recaps list shows. Titles state the condition (R18).
enum RecapsListState: Equatable {
    case loading
    case error(title: String, message: String)
    case empty
    case recaps

    static let emptyTitle = "No Recaps"
    static let emptyMessage = "Meeting recordings and transcripts appear here."
    static let errorTitle = "Couldn\u{2019}t Load Recaps"
    static let offlineTitle = "You\u{2019}re Offline"
    static let offlineMessage = "Your recaps appear when you\u{2019}re back online."

    /// Either source loading or failing counts only while nothing is
    /// listed (R12: rows on screen stay).
    static func resolve(recordings: RecordingsState, transcripts: TranscriptsState, count: Int,
                        forced: ForcedPaneState?, offline: Bool, chatsLoading: Bool = false,
                        chatsError: String? = nil) -> RecapsListState {
        func failed(_ m: String) -> RecapsListState {
            offline ? .error(title: offlineTitle, message: offlineMessage) : .error(title: errorTitle, message: m)
        }
        switch forced {
        case .loading: return .loading
        case .empty: return .empty
        case .error: return failed("Something went wrong.")
        case nil: break
        }
        if count > 0 { return .recaps }
        // RECAP2: meeting chats are rows too; "No Recaps" waits for them.
        if recordings == .loading || transcripts == .loading || chatsLoading { return .loading }
        if case .error(let m) = recordings { return failed(m) }
        if case .error(let m) = transcripts { return failed(m) }
        if let m = chatsError { return failed(m) }
        return .empty
    }

    /// A failed list refresh behind the rows on screen (quiet notice).
    static func failure(_ recordings: RecordingsState, _ transcripts: TranscriptsState) -> String? {
        if case .error(let m) = recordings { return m }
        if case .error(let m) = transcripts { return m }
        return nil
    }
}

/// The transcript turn under the playhead (Recaps highlights it).
enum TranscriptPlayhead {
    /// The most recent turn still active at `ms` (started at or before
    /// it, ending after it); nil between turns, before the first, or
    /// without a playhead. Overlapping cues highlight the latest live
    /// one, not a turn that already ended.
    static func currentCueID(_ cues: [TranscriptCue], at ms: Int?) -> Int? {
        guard let ms else { return nil }
        return cues.last(where: { $0.startMs <= ms && ms < $0.endMs })?.id
    }
}

/// Memoized recaps rows: merge+join+sort recompute only when their
/// inputs change, never on player-tick publications (twice a second)
/// that merely re-evaluate bodies. Single-entry, main-actor.
@MainActor
enum RecapListMemo {
    private static var mergeSig = ""
    private static var merged: [Recap] = []
    private static var joinSig = ""
    private static var joined: [Recap] = []
    /// Five-minute time bucket: the 90-day meeting-chat cutoff refreshes
    /// on time grounds without busting the cache every tick.
    static func bucketed(_ now: Date = Date()) -> Date {
        Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 300).rounded(.down) * 300)
    }

    /// `Recap.merge` cached by recording/transcript identity + revision.
    static func merged(recordings: [RecordingItem], transcripts: [TranscriptItem]) -> [Recap] {
        let sig = recordings.map {
            "\($0.id)|\($0.name)|\($0.drive_id ?? "")|\($0.source ?? "")|\($0.created ?? "")|\($0.modified ?? "")"
        }.joined(separator: "\u{1F}") + "\u{1E}"
            + transcripts.map {
                "\($0.id)|\($0.name)|\($0.drive_id ?? "")|\($0.source ?? "")|\($0.created ?? "")|\($0.modified ?? "")"
            }.joined(separator: "\u{1F}")
        if sig == mergeSig { return merged }
        mergeSig = sig
        merged = Recap.merge(recordings: recordings, transcripts: transcripts)
        return merged
    }

    /// Merge + meeting-chat join cached by the same inputs plus chats
    /// and the time bucket.
    static func rows(recordings: [RecordingItem], transcripts: [TranscriptItem],
                     chats: [ChatItem], now: Date = Date()) -> [Recap] {
        let list = merged(recordings: recordings, transcripts: transcripts)
        let bucket = bucketed(now)
        let sig = mergeSig + "\u{1E}" + bucket.timeIntervalSince1970.description + "\u{1E}"
            + chats.map { "\($0.chatId)|\($0.name)|\($0.last_message_time ?? "")" }
            .joined(separator: "\u{1F}")
        if sig == joinSig { return joined }
        joinSig = sig
        joined = Recap.withMeetingChats(list, chats: chats, now: bucket)
        return joined
    }

    /// Test hook: drop the cached entries.
    static func resetForTests() {
        mergeSig = ""
        merged = []
        joinSig = ""
        joined = []
    }
}

/// Meetings (Recaps) list filter: the Filter Meetings pull-down. Pure
/// rules shared by the list and the tests.
enum RecapFilter: Equatable, CaseIterable {
    case all, recordings, transcripts, meetingChats

    var title: String {
        switch self {
        case .all: "All Meetings"
        case .recordings: "With Recording"
        case .transcripts: "With Transcript"
        case .meetingChats: "With Meeting Chat"
        }
    }

    var arg: String {
        switch self {
        case .all: "all"
        case .recordings: "recordings"
        case .transcripts: "transcripts"
        case .meetingChats: "chats"
        }
    }

    init(arg: String) { self = Self.allCases.first { $0.arg == arg } ?? .all }

    var emptyTitle: String { self == .all ? "No Meetings" : "No Meetings \(title)" }

    var emptyMessage: String {
        switch self {
        case .all: "Meetings you attend appear here."
        case .recordings: "Meetings that were recorded appear here."
        case .transcripts: "Meetings with a transcript appear here."
        case .meetingChats: "Meetings whose chat is in your list appear here."
        }
    }

    func matches(_ r: Recap) -> Bool {
        switch self {
        case .all: true
        case .recordings: r.recording != nil
        case .transcripts: r.transcript != nil
        case .meetingChats: r.threadID != nil
        }
    }
}

/// Active Meetings filter (per window; not persisted).
@Observable
@MainActor
final class RecapsFilterState {
    private(set) var filter: RecapFilter = .all

    /// The active filter again turns it off; another switches to it.
    func toggle(_ f: RecapFilter) { filter = (f == filter || f == .all) ? .all : f }
    func clear() { filter = .all }
}
