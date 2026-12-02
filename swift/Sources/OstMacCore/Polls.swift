// Polls.swift — polls lane: poll create + vote + results.
//
// Teams posts polls as Forms-backed Adaptive Cards (composeExtension /
// Input.ChoiceSet + Action.Submit on the wire). The chat-service send
// path in this client is text-only (`send_message_body`), so create
// posts a stable text fallback the parser reads back, plus a card-JSON
// builder for the future attachment post. Votes are device-local until
// a server invoke endpoint lands (LIVE-PENDING): the registry + tally
// below are the contract the server vote will feed.
//
// Wire shapes (real, from AdaptiveCard/CardActions mining):
//   - our fallback text: first line "📊 <question>", then "1. <opt>" rows
//   - list-rendered fallback (live): the send pipeline turns those rows
//     into <ol><li>…</li></ol> HTML; the server stores the markup, so
//     read-back parses the raw HTML (`listPoll`), not the text
//   - Forms cards: Input.ChoiceSet with choices[] + Action.Submit
import Combine
import Foundation

/// One poll option. Ids are stable within the poll (`o1`, `o2`, …).
/// `value` is the wire vote value (a Forms choice value when the
/// card carries one, else the display text).
public struct PollOption: Sendable, Equatable, Identifiable {
    public let id: String
    public let text: String
    public let value: String?

    public init(id: String, text: String, value: String? = nil) {
        self.id = id
        self.text = text
        self.value = value
    }
}

/// A poll: question + 2...6 options. `allowMultiple` lets one voter
/// pick several options; `closed` freezes voting.
public struct Poll: Sendable, Equatable, Identifiable {
    public let id: String
    public let question: String
    public let options: [PollOption]
    public let allowMultiple: Bool
    public var closed: Bool

    public init(
        id: String = UUID().uuidString,
        question: String,
        options: [PollOption],
        allowMultiple: Bool = false,
        closed: Bool = false
    ) {
        self.id = id
        self.question = question
        self.options = options
        self.allowMultiple = allowMultiple
        self.closed = closed
    }

    public func option(id: String) -> PollOption? {
        options.first { $0.id == id }
    }
}

/// Validation failures for poll create (guards live on these strings).
public enum PollValidation: Sendable, Equatable {
    /// Question blank, or an option blank.
    public static let emptyQuestion = "Ask a question first."
    public static let emptyOption = "Options can't be blank."
    /// Shape limits.
    public static let tooFewOptions = "Add at least 2 options."
    public static let tooManyOptions = "Keep it to 6 options or fewer."
    public static let questionTooLong = "Keep the question under 256 characters."
    public static let optionTooLong = "Keep each option under 128 characters."
    public static let duplicateOption = "Make each option different."

    public static let maxOptions = 6
    public static let maxQuestionChars = 256
    public static let maxOptionChars = 128

    /// First failure, nil when the draft is postable. Trims whitespace
    /// before every check so "  " counts as blank.
    public static func validate(question: String, options: [String]) -> String? {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return emptyQuestion }
        if q.count > maxQuestionChars { return questionTooLong }
        let texts = options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if texts.count < 2 || texts.filter({ !$0.isEmpty }).count < 2 { return tooFewOptions }
        if texts.count > maxOptions { return tooManyOptions }
        for t in texts {
            if t.isEmpty { return emptyOption }
            if t.count > maxOptionChars { return optionTooLong }
        }
        let lowered = texts.map { $0.lowercased() }
        if Set(lowered).count != lowered.count { return duplicateOption }
        return nil
    }

    /// Build a postable poll from a validated draft (ids `o1…`, values
    /// are the display texts until a Forms card supplies real ones).
    public static func make(question: String, options: [String], allowMultiple: Bool = false) -> Poll {
        let texts = options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let opts = texts.enumerated().map {
            PollOption(id: "o\($0.offset + 1)", text: $0.element, value: $0.element)
        }
        return Poll(
            question: question.trimmingCharacters(in: .whitespacesAndNewlines),
            options: opts, allowMultiple: allowMultiple)
    }
}

/// Vote failures (vote guards live on these strings).
public enum PollVoteError: String, Sendable, Equatable, Error {
    case unknownPoll = "That poll is gone."
    case unknownOption = "That option isn't in this poll."
    case closed = "This poll is closed."
    case multiNotAllowed = "This poll takes one choice — change it instead."
}

/// One voter's ballot plus the tally math.
public enum PollTally {
    /// Counts per option id from all ballots.
    public static func count(options: [PollOption], ballots: [[String]]) -> [(option: PollOption, votes: Int)] {
        options.map { opt in
            (option: opt, votes: ballots.filter { $0.contains(opt.id) }.count)
        }
    }

    /// Share of total ballots per option (0 when nobody voted).
    public static func percent(votes: Int, totalBallots: Int) -> Double {
        guard totalBallots > 0 else { return 0 }
        return Double(votes) / Double(totalBallots)
    }
}

/// Device-local votes until the server invoke lands. Keyed by message
/// id (one poll per message); each ballot is one voter's option ids.
/// Single-vote polls replace the ballot on re-vote (change, not add).
@MainActor
public final class PollVoteStore: ObservableObject {
    /// messageID -> voterKey -> option ids.
    private var ballots: [String: [String: Set<String>]] = [:]
    /// messageID -> closed.
    private var closed: [String: Bool] = [:]
    /// This device's voter key (one ballot per poll per device).
    public var voterKey = "me"

    public init() {}

    public func register(poll: Poll, messageID: String) {
        closed[messageID] = poll.closed
        if ballots[messageID] == nil { ballots[messageID] = [:] }
    }

    public func close(messageID: String) { closed[messageID] = true }
    public func reopen(messageID: String) { closed[messageID] = false }
    public func isClosed(messageID: String) -> Bool { closed[messageID] ?? false }

    /// Move one key's ballots and closed state to another key (bubble
    /// settle: votes cast while sending survive under the server id).
    /// A closed source keeps the target closed.
    public func adopt(from: String, to: String, closed wasClosed: Bool) {
        if let b = ballots[from] {
            ballots[to] = b
            ballots[from] = nil
        }
        if wasClosed { closed[to] = true }
        closed[from] = nil
    }

    /// Cast (or change) this device's vote. Throws on closed / unknown
    /// option / second option in a single-choice poll.
    public func vote(messageID: String, poll: Poll, optionIDs: Set<String>) throws {
        if closed[messageID] ?? poll.closed { throw PollVoteError.closed }
        guard !optionIDs.isEmpty else {
            ballots[messageID]?[voterKey] = []
            return
        }
        for id in optionIDs {
            guard poll.option(id: id) != nil else { throw PollVoteError.unknownOption }
        }
        if !poll.allowMultiple, optionIDs.count > 1 { throw PollVoteError.multiNotAllowed }
        if ballots[messageID] == nil { ballots[messageID] = [:] }
        ballots[messageID]?[voterKey] = optionIDs
    }

    public func myVote(messageID: String) -> Set<String> {
        ballots[messageID]?[voterKey] ?? []
    }

    public func allBallots(messageID: String) -> [[String]] {
        guard let byVoter = ballots[messageID] else { return [] }
        return byVoter.values.map { Array($0) }.filter { !$0.isEmpty }
    }

    /// Distinct voters with a non-empty ballot.
    public func ballotCount(messageID: String) -> Int {
        allBallots(messageID: messageID).count
    }

    public func tally(messageID: String, poll: Poll) -> [(option: PollOption, votes: Int)] {
        PollTally.count(options: poll.options, ballots: allBallots(messageID: messageID))
    }
}

/// Poll registry: poll + its local votes per bubble. Keys are scoped
/// by chat (bare message ids repeat across chats and optimistic sends
/// reuse local ids); `chatID` defaults to nil for legacy callers.
/// The timeline reads through here; create registers, vote mutates.
@MainActor
public enum PollRegistry {
    private static var polls: [String: (poll: Poll, chat: String?)] = [:]
    private static var store = PollVoteStore()
    /// Vote/state changes (bubble models refresh on receive).
    public static let votesChanged = PassthroughSubject<Void, Never>()

    public static func resetForTests() {
        polls.removeAll()
        store = PollVoteStore()
    }

    /// Account boundary: votes, closed state and parsed polls are
    /// device-local and keyed (chat, message) only, so a switch must not
    /// carry them into the next account's same-id chats.
    public static func resetForAccount() {
        polls.removeAll()
        store = PollVoteStore()
    }

    private static func key(messageID: String, chatID: String?) -> String {
        guard let chatID, !chatID.isEmpty else { return messageID }
        return chatID + ":" + messageID
    }

    public static func register(_ poll: Poll, messageID: String, chatID: String? = nil) {
        let k = key(messageID: messageID, chatID: chatID)
        polls[k] = (poll, chatID)
        store.register(poll: poll, messageID: k)
        votesChanged.send()
    }

    public static func poll(messageID: String, chatID: String? = nil) -> Poll? {
        polls[key(messageID: messageID, chatID: chatID)]?.poll
    }

    /// Resolve the poll for a bubble: registry first (created or voted
    /// here), else parsed back from the message payload and registered
    /// (own fallback text, our card marker, or a Forms ChoiceSet card).
    /// A parsed poll adopts same-shape votes registered under a pending
    /// key in the same scope (one candidate only — duplicates stay
    /// separate), so ballots cast while sending survive the settle.
    public static func resolve(messageID: String, content: String, raw: String?, chatID: String? = nil) -> Poll? {
        let k = key(messageID: messageID, chatID: chatID)
        if let known = polls[k]?.poll { return known }
        guard let parsed = PollInfo.extract(messageID: messageID, content: content, raw: raw)
        else { return nil }
        register(parsed, messageID: messageID, chatID: chatID)
        adoptSettledVotes(for: parsed, key: k, chatID: chatID)
        return parsed
    }

    /// The pending bubble settled under its server id: move the poll
    /// and every ballot to the stable key. No-op on unknown sources.
    public static func settle(fromMessageID from: String, toMessageID: String, chatID: String? = nil) {
        let oldK = key(messageID: from, chatID: chatID)
        let newK = key(messageID: toMessageID, chatID: chatID)
        guard oldK != newK, let entry = polls[oldK] else { return }
        polls[newK] = entry
        polls[oldK] = nil
        store.adopt(from: oldK, to: newK, closed: entry.poll.closed)
        votesChanged.send()
    }

    private static func adoptSettledVotes(for parsed: Poll, key k: String, chatID: String?) {
        let shape = parsed.options.map(\.text)
        let cands = polls.filter { key, entry in
            key != k && entry.chat == chatID && entry.poll.question == parsed.question
                && entry.poll.options.map(\.text) == shape
                && entry.poll.allowMultiple == parsed.allowMultiple
        }
        guard cands.count == 1, let (oldKey, old) = cands.first else { return }
        polls[oldKey] = nil
        store.adopt(from: oldKey, to: k, closed: old.poll.closed)
        votesChanged.send()
    }

    public static func vote(messageID: String, optionIDs: Set<String>, chatID: String? = nil) throws {
        let k = key(messageID: messageID, chatID: chatID)
        guard let poll = polls[k]?.poll else { throw PollVoteError.unknownPoll }
        try store.vote(messageID: k, poll: poll, optionIDs: optionIDs)
        votesChanged.send()
    }

    public static func myVote(messageID: String, chatID: String? = nil) -> Set<String> {
        store.myVote(messageID: key(messageID: messageID, chatID: chatID))
    }

    public static func tally(messageID: String, chatID: String? = nil) -> [(option: PollOption, votes: Int)]? {
        let k = key(messageID: messageID, chatID: chatID)
        guard let poll = polls[k]?.poll else { return nil }
        return store.tally(messageID: k, poll: poll)
    }

    /// Distinct voters with a non-empty ballot (exact total).
    public static func ballotCount(messageID: String, chatID: String? = nil) -> Int {
        store.ballotCount(messageID: key(messageID: messageID, chatID: chatID))
    }

    /// Freeze voting. False when the poll is unknown (invalid
    /// transition — callers must resolve or create first).
    @discardableResult
    public static func close(messageID: String, chatID: String? = nil) -> Bool {
        let k = key(messageID: messageID, chatID: chatID)
        guard var entry = polls[k] else { return false }
        store.close(messageID: k)
        entry.poll.closed = true
        polls[k] = entry
        votesChanged.send()
        return true
    }

    /// Reopen voting. False when the poll is unknown.
    @discardableResult
    public static func reopen(messageID: String, chatID: String? = nil) -> Bool {
        let k = key(messageID: messageID, chatID: chatID)
        guard var entry = polls[k] else { return false }
        store.reopen(messageID: k)
        entry.poll.closed = false
        polls[k] = entry
        votesChanged.send()
        return true
    }
}

/// Card payload builders: text fallback (posted today) + Adaptive
/// Card JSON (posted once the attachment path exists).
public enum PollPayload {
    /// Stable text fallback. First line carries the question so the
    /// parser reads the poll back from any bubble. Newlines inside
    /// questions/options fold to spaces: the grammar is line-based, so
    /// a raw newline would split one option into two rows.
    public static func fallbackText(poll: Poll) -> String {
        var lines = ["📊 \(sanitize(poll.question))"]
        for (i, opt) in poll.options.enumerated() {
            lines.append("\(i + 1). \(sanitize(opt.text))")
        }
        lines.append(poll.allowMultiple ? "Pick as many as you like." : "Pick one.")
        return lines.joined(separator: "\n")
    }

    private static func sanitize(_ s: String) -> String {
        s.components(separatedBy: .newlines).joined(separator: " ")
    }

    private struct SubmitData: Encodable {
        let btPoll: String
        let option: String
        let value: String
        let multi: Bool
    }

    private struct SubmitAction: Encodable {
        let type = "Action.Submit"
        let title: String
        let data: SubmitData
    }

    private struct TextBlock: Encodable {
        let type = "TextBlock"
        let text: String
        let size = "Medium"
        let weight = "Bolder"
        let wrap = true
    }

    private struct Card: Encodable {
        let type = "AdaptiveCard"
        let version = "1.4"
        let body: [TextBlock]
        let actions: [SubmitAction]
    }

    /// Adaptive Card JSON for the poll (question + per-option Submit).
    /// Carries a `btPoll` marker so the parser claims our cards.
    /// Encoded (never hand-escaped): control characters, quotes and
    /// Unicode all survive the round trip.
    public static func cardJSON(poll: Poll) -> String {
        let actions = poll.options.map { opt in
            SubmitAction(
                title: opt.text,
                data: SubmitData(
                    btPoll: poll.id, option: opt.id,
                    value: opt.value ?? opt.text, multi: poll.allowMultiple))
        }
        let card = Card(body: [TextBlock(text: poll.question)], actions: actions)
        guard let data = try? JSONEncoder().encode(card),
              let json = String(data: data, encoding: .utf8)
        else { return "{\"type\":\"AdaptiveCard\",\"version\":\"1.4\"}" }
        return json
    }
}

/// Read polls back from message payloads: our fallback text, our card
/// marker, and best-effort Forms shapes (question TextBlock +
/// Input.ChoiceSet choices). Nil when the message holds no poll.
public enum PollInfo {
    public static func extract(messageID: String, content: String, raw: String?) -> Poll? {
        if let fromRaw = extractFromRaw(raw, messageID: messageID) { return fromRaw }
        return extractFromText(content, messageID: messageID)
    }

    /// True when content is our fallback text (the bubble renders the
    /// card instead of the raw lines).
    public static func isFallbackText(_ content: String) -> Bool {
        extractFromText(content, messageID: "") != nil
    }

    /// Our fallback text: "📊 question" + "N. option" rows.
    static func extractFromText(_ content: String, messageID: String) -> Poll? {
        let lines = content.components(separatedBy: "\n").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        guard lines.count >= 3,
              let first = lines.first, first.hasPrefix("📊 ")
        else { return nil }
        let question = String(first.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        guard !question.isEmpty else { return nil }
        var options: [PollOption] = []
        var idx = 0
        for line in lines.dropFirst() {
            guard let dot = line.firstIndex(of: ".") else { break }
            let num = line[..<dot].trimmingCharacters(in: .whitespaces)
            guard Int(num) == idx + 1 else { break }
            let text = line[line.index(after: dot)...].trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { break }
            idx += 1
            options.append(PollOption(id: "o\(idx)", text: text, value: text))
        }
        guard options.count >= 2 else { return nil }
        let multi = lines.last == "Pick as many as you like."
        return Poll(id: messageID, question: question, options: options, allowMultiple: multi)
    }

    /// Card JSON (our `btPoll` marker or a Forms ChoiceSet shape), or
    /// our own list-rendered fallback HTML (see `listPoll`).
    static func extractFromRaw(_ raw: String?, messageID: String) -> Poll? {
        guard let raw else { return nil }
        if MessageRender.looksLikeJSONObject(raw),
           let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data)
        {
            return formsPoll(from: json, messageID: messageID)
        }
        return listPoll(fromHTML: raw, messageID: messageID)
    }

    /// List-rendered fallback (live shape): our send pipeline renders the
    /// "N. <opt>" fallback rows as `<ol><li>…</li></ol>` HTML and the
    /// server stores that markup, so the "N. " prefixes the text parser
    /// needs are gone on read-back (pollslive live P1: text shape lost,
    /// options intact in raw HTML). Claims only our own shape: a
    /// "📊 <question>" paragraph, one list of ≥2 options, and the
    /// trailing mode paragraph ("Pick one." / "Pick as many as you
    /// like."). Anything else stays nil.
    static func listPoll(fromHTML raw: String, messageID: String) -> Poll? {
        let paras = MessageRender.innerTexts(of: "p", in: raw).map {
            MessageRender.decodeEntities(MessageRender.stripTags($0))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let first = paras.first, first.hasPrefix("📊 ") else { return nil }
        let question = String(first.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        guard !question.isEmpty else { return nil }
        let options = MessageRender.innerTexts(of: "li", in: raw).map {
            MessageRender.decodeEntities(MessageRender.stripTags($0))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        guard options.count >= 2 else { return nil }
        let multi = paras.last == "Pick as many as you like."
        guard multi || paras.last == "Pick one." else { return nil }
        let opts = options.prefix(PollValidation.maxOptions).enumerated().map {
            PollOption(id: "o\($0.offset + 1)", text: $0.element, value: $0.element)
        }
        return Poll(
            id: messageID, question: question, options: Array(opts),
            allowMultiple: multi)
    }

    /// Forms shape: any Input.ChoiceSet choices[] + a question TextBlock.
    /// Our own cardJSON matches too: per-option Action.Submit titles
    /// read back as choices, with the poll id from data.btPoll — but
    /// ONLY when the marker is present (ADAPTIVE-ACTIONS: unmarked
    /// Submit cards are booking/approval/etc. cards, never polls; the
    /// unmarked path rendered phantom ballots on every 2-submit card).
    /// Choice values and the multi-select mode survive the round trip.
    static func formsPoll(from json: Any, messageID: String) -> Poll? {
        var questions: [String] = []
        var choices: [[(title: String, value: String)]] = []
        var markedIDs: [String] = []
        var submits: [(title: String, option: String?, value: String?, multi: Bool)] = []
        var multiSelect = false
        scan(
            json, depth: 8, questions: &questions, choices: &choices,
            markedIDs: &markedIDs, submits: &submits, multiSelect: &multiSelect)
        if choices.isEmpty, !markedIDs.isEmpty {
            let pairs = submits.map { ($0.title, $0.value ?? $0.title) }.filter { !$0.0.isEmpty }
            if pairs.count >= 2 { choices.append(pairs) }
            multiSelect = multiSelect || submits.contains { $0.multi }
        }
        guard let question = questions.first, !question.isEmpty,
              let first = choices.first, first.count >= 2
        else { return nil }
        let opts = first.prefix(PollValidation.maxOptions).enumerated().map {
            PollOption(id: "o\($0.offset + 1)", text: $0.element.title, value: $0.element.value)
        }
        return Poll(
            id: markedIDs.first ?? messageID, question: question, options: Array(opts),
            allowMultiple: multiSelect)
    }

    private static func scan(
        _ value: Any, depth: Int,
        questions: inout [String], choices: inout [[(title: String, value: String)]],
        markedIDs: inout [String],
        submits: inout [(title: String, option: String?, value: String?, multi: Bool)],
        multiSelect: inout Bool
    ) {
        guard depth > 0 else { return }
        if let dict = value as? [String: Any] {
            let type = (dict["type"] as? String) ?? ""
            if type == "Input.ChoiceSet",
               let rawChoices = dict["choices"] as? [[String: Any]]
            {
                if (dict["isMultiSelect"] as? Bool) == true { multiSelect = true }
                let pairs = rawChoices.compactMap { c -> (String, String)? in
                    guard let title = (c["title"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                        !title.isEmpty
                    else { return nil }
                    let value = (c["value"] as? String) ?? title
                    return (title, value)
                }
                if pairs.count >= 2 { choices.append(pairs) }
            }
            if type == "Action.Submit",
               let title = dict["title"] as? String
            {
                let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty {
                    let data = dict["data"] as? [String: Any]
                    submits.append((
                        title: t, option: data?["option"] as? String,
                        value: data?["value"] as? String,
                        multi: (data?["multi"] as? Bool) ?? false))
                }
            }
            if type == "TextBlock",
               let text = dict["text"] as? String
            {
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty, !t.hasPrefix("📊") { questions.append(t) }
            }
            if let data = dict["data"] as? [String: Any],
               let id = data["btPoll"] as? String, !id.isEmpty
            {
                markedIDs.append(id)
            }
            for child in dict.values {
                scan(
                    child, depth: depth - 1, questions: &questions, choices: &choices,
                    markedIDs: &markedIDs, submits: &submits, multiSelect: &multiSelect)
            }
        } else if let array = value as? [Any] {
            for child in array {
                scan(
                    child, depth: depth - 1, questions: &questions, choices: &choices,
                    markedIDs: &markedIDs, submits: &submits, multiSelect: &multiSelect)
            }
        }
    }
}

// MARK: - Create (ConversationStore)

public extension ConversationStore {
    /// Post a poll: validates the draft, sends the text fallback through
    /// the existing send path, and registers the poll on the optimistic
    /// bubble (same tick on this actor, so `messages.last` is ours).
    /// Returns the posted poll, or nil when the draft is invalid or the
    /// send appended nothing (no chat, empty body): a failed append
    /// registers nothing, so no phantom poll outlives it.
    @discardableResult
    func sendPoll(question: String, options: [String], allowMultiple: Bool = false) -> Poll? {
        guard PollValidation.validate(question: question, options: options) == nil else { return nil }
        let poll = PollValidation.make(question: question, options: options, allowMultiple: allowMultiple)
        let before = messages.last?.id
        send(text: PollPayload.fallbackText(poll: poll))
        guard let last = messages.last, last.id != before else { return nil }
        PollRegistry.register(poll, messageID: last.id, chatID: chatID)
        return poll
    }
}
