// MsgS10dTests.swift — lane msg-s10d regression: chat-scoped poll
// ballots, content/action link split, recipient-keyed quick drafts,
// normalized owner IDs, hr+min offsets, hover identity rules,
// auth-failure categories + redaction, loading-state helpers, and
// marked-text guards in the search delegate.
import AppKit
import OstMacCore
import SwiftUI
import XCTest

@testable import BetterTeamsUI

@MainActor
final class MsgS10dTests: XCTestCase {
    override func setUp() {
        super.setUp()
        PollRegistry.resetForTests()
    }

    // MARK: - Poll ballots are (chat, message) scoped

    func testSameMessageIDInTwoChatsKeepsSeparateBallots() throws {
        let lunch = PollValidation.make(question: "Lunch?", options: ["Pizza", "Salad"])
        let dinner = PollValidation.make(question: "Dinner?", options: ["Pie", "Soup"])
        PollRegistry.register(lunch, messageID: "m1", chatID: "chatA")
        PollRegistry.register(dinner, messageID: "m1", chatID: "chatB")
        try PollRegistry.vote(messageID: "m1", optionIDs: ["o1"], chatID: "chatA")
        XCTAssertEqual(PollRegistry.myVote(messageID: "m1", chatID: "chatA"), ["o1"])
        XCTAssertEqual(PollRegistry.myVote(messageID: "m1", chatID: "chatB"), [],
                       "a vote in one chat must not appear under the same message in another")
        XCTAssertEqual(PollRegistry.resolve(messageID: "m1", content: "x", raw: nil, chatID: "chatB")?.question,
                       "Dinner?")
        XCTAssertNil(PollRegistry.resolve(messageID: "m1", content: "x", raw: nil),
                     "unscoped lookup must not alias a chat-scoped ballot")
    }

    func testBallotModelsResolvePerChat() {
        let lunch = PollValidation.make(question: "Lunch?", options: ["Pizza", "Salad"])
        let dinner = PollValidation.make(question: "Dinner?", options: ["Pie", "Soup"])
        PollRegistry.register(lunch, messageID: "m1", chatID: "chatA")
        PollRegistry.register(dinner, messageID: "m1", chatID: "chatB")
        let a = PollBallotModel(messageID: "m1", content: "x", raw: nil, chatID: "chatA")
        let b = PollBallotModel(messageID: "m1", content: "x", raw: nil, chatID: "chatB")
        XCTAssertEqual(a.poll?.question, "Lunch?")
        XCTAssertEqual(b.poll?.question, "Dinner?")
    }

    func testPollOptionDraftsCarryStableIdentity() {
        let first = PollOptionDraft()
        let second = PollOptionDraft()
        XCTAssertNotEqual(first.id, second.id)
        var options = [first, second]
        options.removeAll { $0.id == first.id }
        XCTAssertEqual(options.map(\.id), [second.id],
                       "removal by identity keeps the surviving row")
    }

    // MARK: - Content/action link split

    func testContentPathBlocksFileAndSettingsLinks() {
        let saved = TeamsLinkRouter.systemOpener
        var opened: [URL] = []
        TeamsLinkRouter.systemOpener = { url in opened.append(url); return true }
        defer { TeamsLinkRouter.systemOpener = saved }
        _ = ContactLinks.open(URL(string: "file:///etc/passwd")!, nil)
        _ = ContactLinks.open(
            URL(string: "x-apple.systempreferences:com.apple.preference.security")!, nil)
        XCTAssertTrue(opened.isEmpty, "untrusted content must never reach file:/Settings handlers")
        _ = ContactLinks.open(URL(string: "https://example.com/x")!, nil)
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.com/x"])
        _ = ContactLinks.open(URL(string: "tel:+15551234567")!, nil)
        XCTAssertEqual(opened.map(\.absoluteString),
                       ["https://example.com/x", "tel:+15551234567"],
                       "ordinary web and tel: content links still route")
    }

    // MARK: - Recipient-keyed quick drafts

    func testDraftResetDropsTextResultAndPendingSend() {
        let draft = QuickMessageDraft()
        draft.text = "half-typed"
        draft.sending = true
        draft.result = false
        draft.sendRef = ContactRef(name: "Ava", userID: "u-ava")
        draft.reset()
        XCTAssertEqual(draft.text, "")
        XCTAssertFalse(draft.sending)
        XCTAssertNil(draft.result)
        XCTAssertNil(draft.sendRef, "a late completion must find no owner")
    }

    func testNormalizedIDMatchesAcrossMRIForms() {
        XCTAssertEqual(ContactActions.normalizedID("8:orgid:ABC-123"), "abc-123")
        XCTAssertEqual(ContactActions.normalizedID("ABC-123"), "abc-123")
        XCTAssertEqual(ContactActions.normalizedID("Ava@Example.com"), "ava@example.com")
    }

    func testLocalTimeUsesHoursAndMinutes() {
        let card = ContactCard(
            profile: ContactProfile(id: "u"), schedule: ContactSchedule(timeZoneID: "Asia/Kolkata"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let gmt = TimeZone(secondsFromGMT: 0)!
        let line = ContactActions.localTime(for: card, now: now, viewer: gmt)
        XCTAssertTrue(line?.contains("5 hr 30 min ahead of you") ?? false, "got: \(line ?? "nil")")
        XCTAssertFalse(line?.contains(".5") ?? true, "no fractional hours: \(line ?? "nil")")

        let ny = ContactCard(
            profile: ContactProfile(id: "u"), schedule: ContactSchedule(timeZoneID: "America/New_York"))
        let winter = Date(timeIntervalSince1970: 1_704_067_200) // 2024-01-01Z, EST (-5)
        let nyLine = ContactActions.localTime(for: ny, now: winter, viewer: gmt)
        XCTAssertTrue(nyLine?.contains("5 hr behind you") ?? false, "got: \(nyLine ?? "nil")")
    }

    // MARK: - Hover identity rules

    func testSingleLetterNamesGetACard() {
        XCTAssertTrue(ContactHoverRules.isPerson("Q"))
        XCTAssertFalse(ContactHoverRules.isPerson(""))
        XCTAssertFalse(ContactHoverRules.isPerson("?"))
        XCTAssertFalse(ContactHoverRules.isPerson("Build Bot"))
    }

    func testMentionHitComparesRects() {
        let range = NSRange(location: 4, length: 5)
        let upper = MentionHit(name: "Ava", range: range, rect: CGRect(x: 0, y: 0, width: 40, height: 12))
        let wrapped = MentionHit(name: "Ava", range: range, rect: CGRect(x: 0, y: 14, width: 40, height: 12))
        XCTAssertNotEqual(upper, wrapped, "same range on a new line moves the card anchor")
        XCTAssertEqual(upper, upper)
    }

    // MARK: - Auth-failure categories and redaction

    func testClassifySeparatesExpiredConsentAndPolicy() {
        XCTAssertEqual(
            ReauthPrompt.classify("stored session expired (refresh token rejected: invalid_grant)"),
            .expiredCredentials)
        XCTAssertEqual(
            ReauthPrompt.classify("failed(messages: Stored session expired (refresh token rejected: AADSTS70043))"),
            .expiredCredentials)
        XCTAssertTrue(ReauthPrompt.isReauth("Token refresh failed: invalid_grant."))
        XCTAssertEqual(
            ReauthPrompt.classify("invalid_grant: AADSTS65001 consent_required for resource"),
            .needsConsent)
        XCTAssertEqual(ReauthPrompt.classify("AADSTS50105: user is not assigned to the app"), .accessDenied)
        XCTAssertEqual(ReauthPrompt.classify("AADSTS99999: something unrecognized"), .other)
        XCTAssertFalse(ReauthPrompt.isReauth("AADSTS65001: needs consent"),
                       "consent must not prompt a sign-in")
        XCTAssertFalse(ReauthPrompt.isReauth("network timeout"))
    }

    func testSanitizedStripsProtocolDetails() {
        let raw = "failed: AADSTS70043 rejected Trace ID: abc123-def456-ghi789 "
            + "Correlation ID: 01234567-89ab-cdef-0123-456789abcdef run `teams-cli login` now"
        let clean = ReauthPrompt.sanitized(raw)
        XCTAssertFalse(clean.contains("AADSTS70043"))
        XCTAssertFalse(clean.contains("Trace ID"))
        XCTAssertFalse(clean.contains("Correlation ID"))
        XCTAssertFalse(clean.contains("teams-cli"))
        XCTAssertFalse(clean.contains("  "), "no gaps left behind")
    }

    func testRefreshHelpUsesCategoryCopy() {
        XCTAssertEqual(
            RefreshStatus.failureHelp("stored session expired: invalid_grant"), ReauthPrompt.message)
        XCTAssertEqual(
            RefreshStatus.failureHelp("AADSTS65001 consent_required"), ReauthPrompt.needsConsentMessage)
        XCTAssertEqual(
            RefreshStatus.failureHelp("AADSTS53003 blocked"), ReauthPrompt.accessDeniedMessage)
        let other = RefreshStatus.failureHelp("AADSTS99999: odd failure")
        XCTAssertTrue(other.hasPrefix("Couldn\u{2019}t refresh: "))
        XCTAssertFalse(other.contains("AADSTS99999"))
    }

    // MARK: - Loading-state helpers

    func testAccessibilityProgressReadsPercent() {
        XCTAssertEqual(LoadingPane.accessibilityProgress(0.424), "42 percent")
        XCTAssertEqual(LoadingPane.accessibilityProgress(nil), "")
    }

    // MARK: - Marked-text guard

    func testSearchFieldYieldsMarkedTextToTheIME() {
        var submitted = 0
        var text = ""
        let coordinator = SearchField.Coordinator(
            text: Binding(get: { text }, set: { text = $0 }))
        coordinator.onSubmit = { submitted += 1 }
        coordinator.onMove = { _, _ in true }
        let field = NSSearchField()
        let ime = NSTextView()
        ime.setMarkedText(
            "ni" as NSString, selectedRange: NSRange(location: 0, length: 2),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(ime.hasMarkedText())
        XCTAssertFalse(
            coordinator.control(field, textView: ime, doCommandBy: #selector(NSResponder.insertNewline(_:))),
            "Return over marked text belongs to the IME, not submit")
        XCTAssertFalse(
            coordinator.control(field, textView: ime, doCommandBy: #selector(NSResponder.moveDown(_:))),
            "arrows over marked text belong to the IME, not result navigation")
        XCTAssertEqual(submitted, 0)
        ime.unmarkText()
        XCTAssertTrue(
            coordinator.control(field, textView: ime, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(submitted, 1)
    }
}
