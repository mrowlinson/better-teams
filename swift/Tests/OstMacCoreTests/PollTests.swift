// PollTests.swift — polls lane: create validation, payload
// round-trips, vote guards, and results math.
import XCTest

@testable import OstMacCore

@MainActor
final class PollTests: XCTestCase {
    override func setUp() {
        super.setUp()
        PollRegistry.resetForTests()
    }

    // MARK: - Validation

    func testBlankQuestionRejected() {
        XCTAssertEqual(
            PollValidation.validate(question: "   ", options: ["A", "B"]),
            PollValidation.emptyQuestion)
    }

    func testOneOptionRejected() {
        XCTAssertEqual(
            PollValidation.validate(question: "Lunch?", options: ["Pizza"]),
            PollValidation.tooFewOptions)
    }

    func testBlankOptionRejected() {
        XCTAssertEqual(
            PollValidation.validate(question: "Lunch?", options: ["Pizza", "  "]),
            PollValidation.tooFewOptions)
    }

    func testSevenOptionsRejected() {
        XCTAssertEqual(
            PollValidation.validate(
                question: "Lunch?", options: ["1", "2", "3", "4", "5", "6", "7"]),
            PollValidation.tooManyOptions)
    }

    func testDuplicateOptionsRejected() {
        XCTAssertEqual(
            PollValidation.validate(question: "Lunch?", options: ["Pizza", " pizza "]),
            PollValidation.duplicateOption)
    }

    func testLongQuestionRejected() {
        XCTAssertEqual(
            PollValidation.validate(question: String(repeating: "q", count: 257), options: ["A", "B"]),
            PollValidation.questionTooLong)
    }

    func testLongOptionRejected() {
        XCTAssertEqual(
            PollValidation.validate(question: "Lunch?", options: ["A", String(repeating: "o", count: 129)]),
            PollValidation.optionTooLong)
    }

    func testValidDraftPasses() {
        XCTAssertNil(PollValidation.validate(question: "Lunch?", options: ["Pizza", "Salad"]))
    }

    func testMakeTrimsAndNumbersIDs() {
        let poll = PollValidation.make(question: "  Lunch?  ", options: [" Pizza ", "Salad"])
        XCTAssertEqual(poll.question, "Lunch?")
        XCTAssertEqual(poll.options.map(\.id), ["o1", "o2"])
        XCTAssertEqual(poll.options.map(\.text), ["Pizza", "Salad"])
        XCTAssertFalse(poll.allowMultiple)
    }

    // MARK: - Payload round-trips

    func testFallbackTextRoundTrips() {
        let poll = PollValidation.make(question: "Lunch?", options: ["Pizza", "Salad"])
        let text = PollPayload.fallbackText(poll: poll)
        let back = PollInfo.extract(messageID: "m1", content: text, raw: nil)
        XCTAssertEqual(back?.question, "Lunch?")
        XCTAssertEqual(back?.options.map(\.text), ["Pizza", "Salad"])
        XCTAssertEqual(back?.allowMultiple, false)
    }

    func testFallbackTextMarksMulti() {
        let poll = PollValidation.make(question: "Days?", options: ["Mon", "Tue"], allowMultiple: true)
        let back = PollInfo.extract(
            messageID: "m2", content: PollPayload.fallbackText(poll: poll), raw: nil)
        XCTAssertEqual(back?.allowMultiple, true)
    }

    func testPlainTextIsNotAPoll() {
        XCTAssertNil(PollInfo.extract(messageID: "m3", content: "Hello team", raw: nil))
        XCTAssertNil(PollInfo.extract(messageID: "m4", content: "📊 Only a question", raw: nil))
    }

    func testCardJSONRoundTrips() throws {
        let poll = PollValidation.make(question: "Lunch?", options: ["Pizza", "Salad"])
        let json = PollPayload.cardJSON(poll: poll)
        let raw = "{\"attachments\":[{\"contentType\":\"application/vnd.microsoft.card.adaptive\","
            + "\"content\":\(json)}]}"
        let back = PollInfo.extract(messageID: "m5", content: "", raw: raw)
        XCTAssertEqual(back?.question, "Lunch?")
        XCTAssertEqual(back?.options.map(\.text), ["Pizza", "Salad"])
        XCTAssertEqual(back?.id, poll.id)
    }

    func testFormsChoiceSetParses() {
        let raw = """
            {"type":"AdaptiveCard","version":"1.4","body":[\
            {"type":"TextBlock","text":"Pick a slot"},\
            {"type":"Input.ChoiceSet","id":"slot","isMultiSelect":false,\
            "choices":[{"title":"Morning","value":"am"},{"title":"Evening","value":"pm"}]}],\
            "actions":[{"type":"Action.Submit","title":"Vote"}]}
            """
        let back = PollInfo.extract(messageID: "m6", content: "", raw: raw)
        XCTAssertEqual(back?.question, "Pick a slot")
        XCTAssertEqual(back?.options.map(\.text), ["Morning", "Evening"])
    }

    func testBotCardWithoutPollIsNil() {
        XCTAssertNil(PollInfo.extract(messageID: "m7", content: "", raw: AdaptiveCardsTests.bareCard))
    }

    func testListRenderedFallbackParses() {
        // Exact live bytes: trial General read-back of a posted fallback
        // poll (pollslive P1). Text shape lost ("N. " prefixes gone);
        // options intact in raw HTML.
        let raw = "<p>📊 Friday lunch? (BetterTeams lane poll, will delete)</p>\r\n"
            + "<ol>\r\n<li>Pizza</li><li>Sushi</li><li>Salads</li></ol>\r\n<p>Pick one.</p>"
        let back = PollInfo.extract(messageID: "m8", content: "", raw: raw)
        XCTAssertEqual(back?.question, "Friday lunch? (BetterTeams lane poll, will delete)")
        XCTAssertEqual(back?.options.map(\.text), ["Pizza", "Sushi", "Salads"])
        XCTAssertEqual(back?.options.map(\.id), ["o1", "o2", "o3"])
        XCTAssertEqual(back?.allowMultiple, false)
        XCTAssertEqual(back?.id, "m8")
    }

    func testListRenderedFallbackMarksMulti() {
        let raw = "<p>📊 Days?</p><ul><li>Mon</li><li>Tue</li></ul><p>Pick as many as you like.</p>"
        let back = PollInfo.extract(messageID: "m9", content: "", raw: raw)
        XCTAssertEqual(back?.options.map(\.text), ["Mon", "Tue"])
        XCTAssertEqual(back?.allowMultiple, true)
    }

    func testListWithoutMarkerIsNil() {
        let raw = "<p>Hello</p><ol><li>A</li><li>B</li></ol><p>Pick one.</p>"
        XCTAssertNil(PollInfo.extract(messageID: "m10", content: "", raw: raw))
    }

    func testListWithoutModeIsNil() {
        let raw = "<p>📊 Lunch?</p><ol><li>Pizza</li><li>Salad</li></ol>"
        XCTAssertNil(PollInfo.extract(messageID: "m11", content: "", raw: raw))
    }

    func testListWithOneOptionIsNil() {
        let raw = "<p>📊 Lunch?</p><ol><li>Pizza</li></ol><p>Pick one.</p>"
        XCTAssertNil(PollInfo.extract(messageID: "m12", content: "", raw: raw))
    }

    // MARK: - Votes

    private func registeredPoll(multi: Bool = false) -> Poll {
        let poll = PollValidation.make(question: "Lunch?", options: ["Pizza", "Salad"], allowMultiple: multi)
        PollRegistry.register(poll, messageID: "mv")
        return poll
    }

    func testVoteAndChange() throws {
        let poll = registeredPoll()
        try PollRegistry.vote(messageID: "mv", optionIDs: ["o1"])
        XCTAssertEqual(PollRegistry.myVote(messageID: "mv"), ["o1"])
        try PollRegistry.vote(messageID: "mv", optionIDs: ["o2"])
        XCTAssertEqual(PollRegistry.myVote(messageID: "mv"), ["o2"])
        let tally = PollRegistry.tally(messageID: "mv")
        XCTAssertEqual(tally?.map(\.votes), [0, 1])
        XCTAssertEqual(PollRegistry.ballotCount(messageID: "mv"), 1)
    }

    func testSecondOptionInSinglePollRejected() {
        _ = registeredPoll()
        XCTAssertThrowsError(try PollRegistry.vote(messageID: "mv", optionIDs: ["o1", "o2"])) { error in
            XCTAssertEqual(error as? PollVoteError, .multiNotAllowed)
        }
    }

    func testMultiPollTakesSeveral() throws {
        _ = registeredPoll(multi: true)
        try PollRegistry.vote(messageID: "mv", optionIDs: ["o1", "o2"])
        XCTAssertEqual(PollRegistry.myVote(messageID: "mv"), ["o1", "o2"])
    }

    func testUnknownOptionRejected() {
        _ = registeredPoll()
        XCTAssertThrowsError(try PollRegistry.vote(messageID: "mv", optionIDs: ["o9"])) { error in
            XCTAssertEqual(error as? PollVoteError, .unknownOption)
        }
    }

    func testUnknownPollRejected() {
        XCTAssertThrowsError(try PollRegistry.vote(messageID: "nope", optionIDs: ["o1"])) { error in
            XCTAssertEqual(error as? PollVoteError, .unknownPoll)
        }
    }

    func testClosedPollRejectsVotes() {
        let poll = registeredPoll()
        PollRegistry.close(messageID: "mv")
        XCTAssertThrowsError(try PollRegistry.vote(messageID: "mv", optionIDs: ["o1"])) { error in
            XCTAssertEqual(error as? PollVoteError, .closed)
        }
        XCTAssertEqual(PollRegistry.poll(messageID: "mv")?.closed, true)
        XCTAssertEqual(poll.closed, false)
    }

    func testResolveParsesAndRegisters() {
        let poll = PollValidation.make(question: "Lunch?", options: ["Pizza", "Salad"])
        let text = PollPayload.fallbackText(poll: poll)
        let resolved = PollRegistry.resolve(messageID: "mr", content: text, raw: nil)
        XCTAssertEqual(resolved?.question, "Lunch?")
        XCTAssertNotNil(PollRegistry.poll(messageID: "mr"))
    }

    // MARK: - review-misc4 group 4 (Encodable, grammar, identity, transitions)

    /// Control characters, quotes and Unicode survive the card JSON
    /// (the hand-rolled escaper dropped tabs, returns and controls).
    func testCardJSONEscapesControls() throws {
        let poll = Poll(
            question: "Q\"uote\"\nnewline\ttab🎉",
            options: [
                PollOption(id: "o1", text: "back\\slash", value: "v1"),
                PollOption(id: "o2", text: "uni—code\rreturn", value: "v2"),
            ],
            allowMultiple: true)
        let json = PollPayload.cardJSON(poll: poll)
        let data = try XCTUnwrap(json.data(using: .utf8))
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: data))
        let raw = "{\"attachments\":[{\"contentType\":\"application/vnd.microsoft.card.adaptive\","
            + "\"content\":\(json)}]}"
        let back = try XCTUnwrap(PollInfo.extract(messageID: "mx", content: "", raw: raw))
        XCTAssertEqual(back.question, poll.question)
        XCTAssertEqual(back.options.map(\.text), poll.options.map(\.text))
        XCTAssertEqual(back.options.map(\.value), ["v1", "v2"] as [String?])
        XCTAssertEqual(back.allowMultiple, true)
        XCTAssertEqual(back.id, poll.id)
    }

    /// Multiline questions/options fold to spaces in the fallback so
    /// the line grammar survives; Unicode passes through untouched.
    func testFallbackMultilineAndUnicodeRoundTrips() throws {
        let poll = PollValidation.make(
            question: "Lunch? 🍕\nTonight?", options: ["a\nb", "c\rd"], allowMultiple: true)
        let text = PollPayload.fallbackText(poll: poll)
        let back = try XCTUnwrap(PollInfo.extract(messageID: "mu", content: text, raw: nil))
        XCTAssertEqual(back.question, "Lunch? 🍕 Tonight?")
        XCTAssertEqual(back.options.map(\.text), ["a b", "c d"])
        XCTAssertEqual(back.allowMultiple, true)
    }

    /// Forms cards keep multi-select mode and per-choice values.
    func testFormsChoiceSetKeepsMultiAndValues() throws {
        let raw = "{\"type\":\"AdaptiveCard\",\"version\":\"1.4\",\"body\":["
            + "{\"type\":\"TextBlock\",\"text\":\"Pick\"},"
            + "{\"type\":\"Input.ChoiceSet\",\"id\":\"s\",\"isMultiSelect\":true,"
            + "\"choices\":[{\"title\":\"Morning\",\"value\":\"am\"},{\"title\":\"Evening\",\"value\":\"pm\"}]}],"
            + "\"actions\":[{\"type\":\"Action.Submit\",\"title\":\"Vote\"}]}"
        let back = try XCTUnwrap(PollInfo.extract(messageID: "mvs", content: "", raw: raw))
        XCTAssertEqual(back.allowMultiple, true)
        XCTAssertEqual(back.options.map(\.text), ["Morning", "Evening"])
        XCTAssertEqual(back.options.map(\.value), ["am", "pm"] as [String?])
    }

    /// Same bare message id in two chats: votes stay separate.
    func testRegistryScopesVotesByChat() throws {
        let poll = PollValidation.make(question: "Lunch?", options: ["Pizza", "Salad"])
        PollRegistry.register(poll, messageID: "m", chatID: "chatA")
        PollRegistry.register(poll, messageID: "m", chatID: "chatB")
        try PollRegistry.vote(messageID: "m", optionIDs: ["o1"], chatID: "chatA")
        XCTAssertEqual(PollRegistry.myVote(messageID: "m", chatID: "chatA"), ["o1"])
        XCTAssertEqual(PollRegistry.myVote(messageID: "m", chatID: "chatB"), [])
    }

    /// Settle migrates the pending bubble's ballots to the server id.
    func testSettleMigratesVotes() throws {
        let poll = PollValidation.make(question: "Lunch?", options: ["Pizza", "Salad"])
        PollRegistry.register(poll, messageID: "pend", chatID: "c")
        try PollRegistry.vote(messageID: "pend", optionIDs: ["o1"], chatID: "c")
        PollRegistry.settle(fromMessageID: "pend", toMessageID: "srv", chatID: "c")
        XCTAssertEqual(PollRegistry.myVote(messageID: "srv", chatID: "c"), ["o1"])
        XCTAssertEqual(PollRegistry.myVote(messageID: "pend", chatID: "c"), [])
        XCTAssertNotNil(PollRegistry.poll(messageID: "srv", chatID: "c"))
        XCTAssertNil(PollRegistry.poll(messageID: "pend", chatID: "c"))
    }

    /// Resolving the settled bubble adopts the pending ballot, so a
    /// vote cast while sending is not lost.
    func testResolveAdoptsPendingVotes() throws {
        let poll = PollValidation.make(question: "Lunch?", options: ["Pizza", "Salad"])
        PollRegistry.register(poll, messageID: "pending1")
        try PollRegistry.vote(messageID: "pending1", optionIDs: ["o2"])
        let text = PollPayload.fallbackText(poll: poll)
        let resolved = try XCTUnwrap(PollRegistry.resolve(messageID: "srv1", content: text, raw: nil))
        XCTAssertEqual(resolved.question, "Lunch?")
        XCTAssertEqual(PollRegistry.myVote(messageID: "srv1"), ["o2"])
        XCTAssertEqual(PollRegistry.myVote(messageID: "pending1"), [])
    }

    /// Close/reopen validate registration (unknown polls refuse).
    func testCloseRejectsUnknownPoll() throws {
        XCTAssertFalse(PollRegistry.close(messageID: "ghost"))
        XCTAssertFalse(PollRegistry.reopen(messageID: "ghost"))
        _ = registeredPoll()
        XCTAssertTrue(PollRegistry.close(messageID: "mv"))
        XCTAssertThrowsError(try PollRegistry.vote(messageID: "mv", optionIDs: ["o1"]))
        XCTAssertTrue(PollRegistry.reopen(messageID: "mv"))
        try PollRegistry.vote(messageID: "mv", optionIDs: ["o1"])
    }

    /// Vote/state changes publish (bubble models refresh on receive).
    func testVotesAreObservable() throws {
        _ = registeredPoll()
        let exp = expectation(description: "vote published")
        let cancellable = PollRegistry.votesChanged.sink { _ in exp.fulfill() }
        try PollRegistry.vote(messageID: "mv", optionIDs: ["o1"])
        wait(for: [exp], timeout: 5)
        withExtendedLifetime(cancellable) {}
    }

    // MARK: - Results math

    func testTallyCountsBallots() {
        let poll = PollValidation.make(question: "Lunch?", options: ["Pizza", "Salad"])
        let counts = PollTally.count(options: poll.options, ballots: [["o1"], ["o1", "o2"], []])
        XCTAssertEqual(counts.map(\.votes), [2, 1])
    }

    func testPercentNeedsNoVotes() {
        XCTAssertEqual(PollTally.percent(votes: 0, totalBallots: 0), 0)
        XCTAssertEqual(PollTally.percent(votes: 1, totalBallots: 4), 0.25)
    }

    // MARK: - msg-p5c: failed sends + account boundary

    /// No chat, no append: the failed send returns nil and registers no
    /// phantom poll (was: registered under the unsent poll id).
    func testSendPollWithoutChatReturnsNilAndRegistersNothing() {
        let conv = ConversationStore()
        XCTAssertNil(conv.chatID)
        XCTAssertNil(
            conv.sendPoll(question: "Lunch?", options: ["Pizza", "Salad"]))
        XCTAssertTrue(conv.messages.isEmpty)
        XCTAssertNil(PollRegistry.poll(messageID: "m", chatID: "c"))
    }

    /// Same (chat, message) in the next account starts clean: votes,
    /// ballots and closed state never cross the switch.
    func testResetForAccountDropsVotesAndClosed() throws {
        let poll = PollValidation.make(question: "Lunch?", options: ["Pizza", "Salad"])
        PollRegistry.register(poll, messageID: "m", chatID: "c")
        try PollRegistry.vote(messageID: "m", optionIDs: ["o1"], chatID: "c")
        XCTAssertEqual(PollRegistry.ballotCount(messageID: "m", chatID: "c"), 1)
        PollRegistry.close(messageID: "m", chatID: "c")
        PollRegistry.resetForAccount()
        XCTAssertNil(PollRegistry.poll(messageID: "m", chatID: "c"))
        XCTAssertEqual(PollRegistry.ballotCount(messageID: "m", chatID: "c"), 0)
        XCTAssertThrowsError(try PollRegistry.vote(messageID: "m", optionIDs: ["o1"], chatID: "c"))
    }
}
