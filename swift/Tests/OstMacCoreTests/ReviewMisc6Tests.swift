// ReviewMisc6Tests.swift — review-misc6 lane: §8 P3 regression tests.
//
// One file (sibling-lane merge hygiene) covering all six finding groups.
// Each test fails on the unfixed code and passes after the fix, except
// pins that document already-correct behavior.
import AppKit
import CryptoKit
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewMisc6Tests: XCTestCase {
    // MARK: - G1: shared tokenizer + CRLF

    func testTokenizerCRLFFencesParse() {
        let text = "hi\r\n```swift\r\nlet x = 1\r\n```\r\nbye\r\n"
        XCTAssertTrue(CodeBlocks.containsFence(in: text))
        let segs = CodeBlocks.segments(in: text)
        XCTAssertEqual(segs.count, 3)
        guard segs.count == 3 else { return }
        XCTAssertEqual(segs[1].kind, .code)
        XCTAssertEqual(segs[1].text, "let x = 1")
        XCTAssertEqual(segs[1].language, "swift")
        // Ranges cover the fenced block including fence lines.
        let ranges = CodeBlocks.codeRanges(in: text)
        XCTAssertEqual(ranges.count, 1)
        guard ranges.count == 1 else { return }
        XCTAssertEqual(String(text[ranges[0]]), "```swift\r\nlet x = 1\r\n```\r\n")
    }

    func testTokenizerWalksAgree() {
        let text = "a\n```py\nx = 1\n```\nmid\n```\ny\n```\nz"
        XCTAssertTrue(CodeBlocks.containsFence(in: text))
        XCTAssertEqual(CodeBlocks.segments(in: text).filter { $0.kind == .code }.count, 2)
        XCTAssertEqual(CodeBlocks.codeRanges(in: text).count, 2)
        XCTAssertFalse(CodeBlocks.containsFence(in: "plain\ntext\n"))
        XCTAssertTrue(CodeBlocks.segments(in: "plain\ntext\n").allSatisfy { $0.kind == .prose })
    }

    func testHighlightByteCapRefusesMultibyteOversize() {
        // 17.6k chars (under the 20k char cap) but ~20.8k UTF-8 bytes
        // (over the 20k byte cap): chars alone do not bound engine cost.
        let code = String(repeating: "let xあ = 1\n", count: 1600)
        XCTAssertLessThanOrEqual(code.count, CodeHighlight.maxCodeChars)
        XCTAssertGreaterThan(code.utf8.count, CodeHighlight.maxCodeBytes)
        let runs = CodeHighlight.runs(code: code, language: "swift")
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.token, .plain)
        XCTAssertEqual(runs.first?.text, code)
    }

    func testVendoredDigestMatchesPin() throws {
        let script = try XCTUnwrap(HighlightJSSource.script())
        XCTAssertTrue(script.contains("11.10.0"))
        let digest = SHA256.hash(data: Data(script.utf8))
        XCTAssertEqual(
            digest.map { String(format: "%02x", $0) }.joined(),
            HighlightJSSource.sha256)
        XCTAssertEqual(HighlightJSSource.version, "11.10.0")
    }

    // MARK: - G2: DSP + gates

    func testDetectEchoIncludesFinalOffset() {
        // One-period sine delayed by exactly maxOffset (8 samples).
        let period = 8
        let sine = (0 ..< period).map { i in
            Int16((sin(2.0 * Double.pi * Double(i) / 8.0) * 30000).rounded())
        }
        let received = [Int16](repeating: 0, count: period) + sine
        let r = ToneDsp.detectEcho(received: received, toneFreq: 1000, sampleRate: 8000)
        XCTAssertTrue(r.detected)
        XCTAssertEqual(r.delayMs, 1.0, accuracy: 0.01)
    }

    func testDetectEchoZeroRateTraps() {
        // Unvalidated rate/frequency reaches the Int conversion and traps
        // pre-fix (run solo: it crashes the process); must fail closed.
        for (freq, rate) in [(0.0, 8000.0), (-1000.0, 8000.0), (1000.0, -8000.0)] {
            let r = ToneDsp.detectEcho(
                received: [Int16](repeating: 0, count: 32), toneFreq: freq, sampleRate: rate)
            XCTAssertFalse(r.detected, "freq=\(freq) rate=\(rate)")
            XCTAssertEqual(r.correlationPeak, 0)
        }
    }

    func testDetectEchoRejectsInvalidRates() {
        // Degenerate zero-period input fails closed without trapping
        // (pins the no-crash path; trapping inputs live in the trap test).
        let r = ToneDsp.detectEcho(
            received: [Int16](repeating: 0, count: 64), toneFreq: 1000, sampleRate: 0)
        XCTAssertFalse(r.detected)
        XCTAssertEqual(r.correlationPeak, 0)
    }

    func testGatesSuppressBackwardsClock() {
        // A backwards clock is not a long interval: no publish.
        XCTAssertFalse(CameraStatsGate.shouldPublish(nowMs: 100, lastMs: 5_000))
        XCTAssertFalse(SharePreviewGate.shouldPublish(nowMs: 100, lastMs: 5_000))
        // Forward behavior unchanged.
        XCTAssertTrue(CameraStatsGate.shouldPublish(nowMs: 10_000, lastMs: nil))
        XCTAssertFalse(CameraStatsGate.shouldPublish(nowMs: 10_500, lastMs: 10_000))
        XCTAssertTrue(CameraStatsGate.shouldPublish(nowMs: 11_000, lastMs: 10_000))
    }

    // MARK: - G3: contacts + typing + mentions

    func testWorkPhoneFallsBackToMobile() {
        let mobileOnly = ContactProfile(id: "u1", mobilePhone: "+1 555")
        XCTAssertEqual(mobileOnly.workPhone, "+1 555")
        let both = ContactProfile(
            id: "u2", businessPhones: ["+1 556"], mobilePhone: "+1 557")
        XCTAssertEqual(both.workPhone, "+1 556")
        XCTAssertNil(ContactProfile(id: "u3").workPhone)
    }

    func testUserRefTrimsWhitespace() {
        let padded = TeamMember(
            id: "r1", displayName: "A", userId: "  aad-1  ", email: "  ava@x  ")
        XCTAssertEqual(PersonChat.userRef(for: padded), "aad-1")
        let emailOnly = TeamMember(
            id: "r2", displayName: "A", userId: "   ", email: " ava@x ")
        XCTAssertEqual(PersonChat.userRef(for: emailOnly), "ava@x")
    }

    func testMessageClearsOnlyMatchingSenderID() {
        let store = TypingStore()
        let now = Date()
        store.ingest(TypingEvent(chatID: "c", sender: "Sam", senderID: "mri-1"), at: now)
        store.ingest(TypingEvent(chatID: "c", sender: "Sam", senderID: "mri-2"), at: now)
        // One sender's message must not clear a distinct same-name sender.
        store.noteMessage(chatID: "c", sender: "Sam", senderID: "mri-1")
        XCTAssertEqual(store.typists(chatID: "c", at: now), ["Sam"])
        store.noteMessage(chatID: "c", sender: "Sam", senderID: "mri-2")
        XCTAssertNil(store.line(chatID: "c", at: now))
    }

    func testNoteThreadExcludesOwnMessages() {
        let store = MentionStore()
        let own: [ChatMessage] = [
            ChatMessage(
                id: "1", sender: "Jordan Fox", timestamp: "2026-09-23T10:00:00Z",
                content: "hi @Jordan Fox",
                raw: #"<p>hi <at id="8:me">@Jordan Fox</at></p>"#),
        ]
        store.noteThread(chatID: "t", messages: own, ownName: "Jordan Fox")
        XCTAssertFalse(store.contains(chatID: "t"))
        // Someone else's mention still flags.
        let other: [ChatMessage] = [
            ChatMessage(
                id: "2", sender: "Megan Harper", timestamp: "2026-09-23T10:00:00Z",
                content: "hi @Jordan Fox",
                raw: #"<p>hi <at id="8:me">@Jordan Fox</at></p>"#),
        ]
        store.noteThread(chatID: "u", messages: other, ownName: "Jordan Fox")
        XCTAssertTrue(store.contains(chatID: "u"))
    }

    // MARK: - G4: composer + parking + tags + recents

    func testSummonPreservesVisibleText() {
        var model = QuickComposerModel()
        model.summon()
        model.message = "draft"
        model.targetQuery = "ava"
        model.summon()
        XCTAssertTrue(model.isVisible)
        XCTAssertEqual(model.message, "draft")
        XCTAssertEqual(model.targetQuery, "ava")
    }

    func testOverlongPickupCodeRefused() {
        XCTAssertFalse(CallParkCode.isRetrievable("123456789"))
        XCTAssertFalse(CallParkCode.isRetrievable("1234567890123"))
        XCTAssertTrue(CallParkCode.isRetrievable("45281234"))
        // normalize still truncates for the field mask (DialPad precedent).
        XCTAssertEqual(CallParkCode.normalize("123456789").count, 8)
    }

    func testTagCreationRefusesOver25Members() {
        let store = TeamTagsStore(teamID: "t1", demo: true)
        let before = store.tags.count
        let many = (0 ..< 26).map { "demo-u-\($0)" }
        XCTAssertFalse(store.create(name: "Big", description: nil, memberIDs: many))
        XCTAssertNotNil(store.error)
        // Refused means nothing added (the demo seed stays untouched).
        XCTAssertEqual(store.tags.count, before)
        XCTAssertNil(store.tags.first { $0.displayName == "Big" })
        let ok = (0 ..< 25).map { "demo-u-\($0)" }
        XCTAssertTrue(store.create(name: "OK", description: nil, memberIDs: ok))
        XCTAssertEqual(store.tags.last?.memberIDs.count, 25)
    }

    func testTagSetMembersRefusesOver25() {
        let store = TeamTagsStore(teamID: "t1", demo: true)
        XCTAssertTrue(store.create(name: "T", description: nil, memberIDs: ["a"]))
        let id = store.tags.last!.id
        XCTAssertFalse(store.setMembers(id: id, memberIDs: (0 ..< 30).map { "u\($0)" }))
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.tags.last?.memberIDs, ["a"])
    }

    func testSeedDemoIsMemoryOnly() {
        let name = "test-misc6-seed-\(UUID().uuidString)"
        let store = SearchRecentsStore(defaults: UserDefaults(suiteName: name)!)
        store.seedDemo(["ship", "release"])
        XCTAssertTrue(store.recents.isEmpty)
        UserDefaults(suiteName: name)!.removePersistentDomain(forName: name)
    }

    func testRestoreRejectsInvalidScope() {
        let name = "test-misc6-scope-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.set("bogus", forKey: SearchRecentsStore.scopeKey)
        let store = SearchRecentsStore(defaults: d)
        XCTAssertEqual(store.lastScope, "chats")
        d.removePersistentDomain(forName: name)
    }

    func testRecentsAreDeviceWide() {
        // Classification pin: the default store shares one suite across
        // profiles (device-wide, not account-private).
        let name = "test-misc6-wide-\(UUID().uuidString)"
        let first = SearchRecentsStore(defaults: UserDefaults(suiteName: name)!)
        first.record("ship")
        let second = SearchRecentsStore(defaults: UserDefaults(suiteName: name)!)
        XCTAssertEqual(second.recents, ["ship"])
        UserDefaults(suiteName: name)!.removePersistentDomain(forName: name)
    }

    // MARK: - G5: demo fixture ledger

    func testRejoinClearsLeftTeams() throws {
        let ledger = DemoTeams.Ledger()
        let target = try XCTUnwrap(DemoTeams.joinable.first)
        _ = try DemoTeams.join(target.teamId, ledger: ledger)
        ledger.leaveTeam(target.teamId)
        XCTAssertFalse(DemoTeams.response(ledger: ledger).teams.contains {
            $0.teamId == target.teamId
        })
        // Rejoining the same team restores it (no stale left flag).
        _ = try DemoTeams.join(target.teamId, ledger: ledger)
        XCTAssertTrue(DemoTeams.response(ledger: ledger).teams.contains {
            $0.teamId == target.teamId
        })
    }

    func testCreatedTeamIDsDoNotCollide() {
        let ledger = DemoTeams.Ledger()
        let a = DemoTeams.create("Foo Bar", ledger: ledger)
        let b = DemoTeams.create("Foo-Bar", ledger: ledger)
        XCTAssertNotEqual(a.team.teamId, b.team.teamId)
        let ids = DemoTeams.response(ledger: ledger).teams.map(\.teamId)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testAvaPeerIDMatchesDirectory() {
        let peer = DemoData.peerPresence()[DemoData.avaID]
        XCTAssertEqual(peer?.id, "demo-u-ava")
    }

    func testNonAvaOneOnOnesIncludePeer() {
        for (chatID, userID) in [
            (DemoData.tomID, "demo-u-tom"), (DemoData.meganID, "demo-u-megan"),
        ] {
            let members = DemoChatRoster.members(for: chatID)
            XCTAssertTrue(members.contains { $0.userId == "demo-u-me" }, chatID)
            XCTAssertTrue(members.contains { $0.userId == userID }, chatID)
        }
        let ava = DemoChatRoster.members(for: DemoData.avaID)
        XCTAssertTrue(ava.contains { $0.userId == "demo-u-ava" })
    }

    func testShiftUpdateMergesPriorBase() throws {
        let session = ShiftsDemoSession()
        let writer = ShiftsWriter.demo(session)
        let team = "team-a"
        let canned = try XCTUnwrap(
            ShiftsDemo.response(teamID: team).shifts.first {
                $0.id == "demo-shift-megan-mon"
            })
        // Edit-then-reload: the note lands, the canned base survives.
        try writer.shiftUpdate(team, canned.id, nil, nil, nil, nil, "cover please")
        let reloaded = try XCTUnwrap(
            session.response(teamID: team).shifts.first { $0.id == canned.id })
        XCTAssertEqual(reloaded.notes, "cover please")
        XCTAssertEqual(reloaded.userId, canned.userId)
        XCTAssertEqual(reloaded.start, canned.start)
        XCTAssertEqual(reloaded.end, canned.end)
        XCTAssertEqual(reloaded.theme, canned.theme)
        XCTAssertTrue(reloaded.isDraft)
        // A second edit merges the first overlay instead of resetting it.
        try writer.shiftUpdate(team, canned.id, nil, nil, "Front Desk+", nil, nil)
        let twice = try XCTUnwrap(
            session.response(teamID: team).shifts.first { $0.id == canned.id })
        XCTAssertEqual(twice.displayName, "Front Desk+")
        XCTAssertEqual(twice.notes, "cover please")
        XCTAssertEqual(twice.userId, canned.userId)
    }

    func testShiftDraftsAreTeamScoped() throws {
        let session = ShiftsDemoSession()
        let writer = ShiftsWriter.demo(session)
        let id = try writer.shiftCreate(
            "team-a", nil, "2026-01-05T09:00:00", "2026-01-05T17:00:00",
            "Only A", nil, nil)
        XCTAssertTrue(session.response(teamID: "team-a").shifts.contains { $0.id == id })
        XCTAssertFalse(session.response(teamID: "team-b").shifts.contains { $0.id == id })
    }

    // MARK: - G6: copy RTF mapping

    func testCopyPayloadMapsSemanticsToAppKit() throws {
        let message = ChatMessage(
            id: "m1", sender: "Megan Harper", timestamp: "2026-09-23T10:00:00Z",
            content: "hi @Jordan Fox, run `let x = 1` per https://example.com/a",
            raw: #"<p>hi <at id="8:me">@Jordan Fox</at>, run <code>let x = 1</code> per <a href="https://example.com/a">https://example.com/a</a></p>"#)
        let payload = MessageActions.copyPayload(for: message, highlighting: "Jordan Fox")
        XCTAssertFalse(payload.text.isEmpty)
        let rtf = try XCTUnwrap(payload.rtf)
        // Real-bytes verification: parse the exported RTF back.
        let back = try XCTUnwrap(NSAttributedString(
            data: rtf,
            options: [.documentType: NSAttributedString.DocumentType.rtf],
            documentAttributes: nil))
        let plain = back.string
        var sawBold = false
        var sawMono = false
        var sawLink = false
        back.enumerateAttributes(
            in: NSRange(location: 0, length: back.length), options: []) { attrs, _, _ in
                if let font = attrs[.font] as? NSFont {
                    let traits = NSFontManager.shared.traits(of: font)
                    if traits.contains(.boldFontMask) { sawBold = true }
                    if font.isFixedPitch { sawMono = true }
                }
                if attrs[.link] != nil { sawLink = true }
        }
        XCTAssertTrue(plain.contains("Jordan Fox"))
        XCTAssertTrue(sawBold, "mention run must export bold")
        XCTAssertTrue(sawMono, "code run must export monospaced")
        XCTAssertTrue(sawLink, "url run must export a link")
    }
}
