// MsgP5bTests.swift — lane msg-p5b: message.md Part 2 §5 regression tests.
//
// Covers: integral-ID decode + wire principal (F1), eligible-range sends +
// history/live alignment (F1), token boundaries + cache keys (F2),
// typed-structure card classification (F3), source-order/adjacency spans +
// typed broadcast gate + compose roster (F4), exact paste tags + filename
// bytes (F5). Pure synthetic fixtures only.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP5bTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MessageRender.resetRenderCaches()
    }

    override func tearDown() {
        MessageRender.resetRenderCaches()
        super.tearDown()
    }

    static func bubble(
        id: String = "p5b-m", sender: String = "Megan Harper",
        content: String = "", raw: String? = nil,
        ts: String = "2026-09-23T10:00:00Z", reply: String? = nil
    ) -> ChatMessage {
        ChatMessage(
            id: id, sender: sender, timestamp: ts,
            content: content, raw: raw, reply_to: reply)
    }

    static func event(
        chatID: String = "19:chat@thread.v2", sender: String = "Megan Harper",
        senderID: String? = nil, text: String = "hello",
        raw: String? = nil
    ) -> RealtimeMessage {
        RealtimeMessage(
            chatID: chatID, msgId: "p5b-e", sender: sender,
            senderID: senderID, text: text,
            time: "2026-09-23T10:00:00Z", isEdit: false, raw: raw)
    }

    // MARK: - F1: integral-ID decode + wire principal

    func testParsePropertiesExactIntegralIDs() {
        func ids(_ value: Any) -> [String] {
            Mentions.parseFromProperties(["mentions": [["itemid": value, "displayName": "Me"]]])
                .map(\.id)
        }
        XCTAssertEqual(ids(3), ["3"]) // control: intact ints pass
        XCTAssertEqual(ids(3.0), ["3"]) // integral doubles pass exactly
        XCTAssertEqual(ids(" 12 "), ["12"]) // strings trim
        XCTAssertEqual(ids(1.5), []) // fractionals are not ids
        XCTAssertEqual(ids(true), []) // booleans are never ids
        XCTAssertEqual(ids(""), []) // blanks are never ids
        XCTAssertEqual(ids("  "), [])
    }

    func testParsePropertiesPreservesWirePrincipal() {
        let ms = Mentions.parseFromProperties([
            "mentions": [[
                "itemid": "0", "mri": "8:orgid:abc",
                "mentionType": "person", "displayName": "Me",
            ]],
        ])
        XCTAssertEqual(ms.count, 1)
        XCTAssertEqual(ms.first?.mri, "8:orgid:abc")
        XCTAssertEqual(ms.first?.mentionType, "person")
    }

    // MARK: - F1: eligible-range sends

    func testResolveSkipsFencedCode() {
        let refs = MentionWire.resolve(
            in: "hey @channel\n```\n@team\n```\ntail", channel: true)
        XCTAssertEqual(refs.map(\.kind), ["channel"])
    }

    func testResolveSkipsInlineCode() {
        let refs = MentionWire.resolve(
            in: "`@team` and @channel", channel: true)
        XCTAssertEqual(refs.map(\.kind), ["channel"])
    }

    // MARK: - F1: history/live alignment

    func testNoteThreadPromotesSeedToLive() {
        let store = MentionStore()
        store.seed(["c": Date()])
        XCTAssertTrue(store.contains(chatID: "c"))
        store.noteThread(
            chatID: "c",
            messages: [Self.bubble(
                content: "hi @Me",
                raw: "<p>hi <at id=\"0\">@Me</at></p>")],
            ownName: "Me")
        // A later seed that no longer lists c must not clear the
        // history-confirmed flag (live promotion, ingest() parity).
        store.seed([:])
        XCTAssertTrue(store.contains(chatID: "c"))
    }

    func testNoteThreadHonorsReadWatermark() {
        let store = MentionStore()
        let old = Self.bubble(
            content: "hi @Me",
            raw: "<p>hi <at id=\"0\">@Me</at></p>",
            ts: "2020-01-01T00:00:00Z")
        store.markRead(chatID: "c") // read now, after the 2020 mention
        store.noteThread(chatID: "c", messages: [old], ownName: "Me")
        XCTAssertFalse(store.contains(chatID: "c"))
    }

    func testDemoChannelIDsAreNotChats() {
        XCTAssertFalse(MentionStore.isChat("demo-chan-general"))
        XCTAssertFalse(MentionStore.isChat("19:x@thread.tacv2"))
        XCTAssertFalse(MentionStore.isChat("19:x@thread.skype"))
        XCTAssertTrue(MentionStore.isChat("19:chat@thread.v2"))
    }

    func testTypedPersonNeverBroadcastsByName() {
        // A person literally named "Channel" is not a channel blast.
        XCTAssertFalse(Mentions.mentionsChannelOrEveryone(
            [Mention(id: "1", mri: "8:orgid:x", mentionType: "person", displayName: "Channel")]))
        XCTAssertFalse(Mentions.mentionsChannelOrEveryone(
            [Mention(id: "1", mri: "8:orgid:x", mentionType: "person", displayName: "Everyone")]))
        // Untyped spellings still broadcast (existing contract).
        XCTAssertTrue(Mentions.mentionsChannelOrEveryone(
            [Mention(id: "0", mri: nil, displayName: "Everyone")]))
        XCTAssertTrue(Mentions.mentionsChannelOrEveryone(
            [Mention(id: "0", mri: nil, mentionType: "channel", displayName: "x")]))
    }

    func testNoJoinAcrossProse() {
        let raw = "<span itemtype=\"http://schema.skype.com/Mention\" itemid=\"0\">Ann</span>"
            + " met yesterday with Tom Becker and others "
            + "<span itemtype=\"http://schema.skype.com/Mention\" itemid=\"1\">Lee</span>"
        let far = Self.event(raw: raw)
        XCTAssertFalse(MentionStore.shouldFlag(
            message: far, ownName: "Ann Lee", ownerMRI: nil, openChatID: nil))
        // Adjacent split spans still join (existing contract).
        let near = Self.event(raw:
            "<span itemtype=\"http://schema.skype.com/Mention\" itemid=\"0\">Rowlinson,</span>"
                + " <span itemtype=\"http://schema.skype.com/Mention\" itemid=\"1\">Michael</span> hi")
        XCTAssertTrue(MentionStore.shouldFlag(
            message: near, ownName: "Michael Rowlinson", ownerMRI: nil, openChatID: nil))
    }

    func testNestedSpansKeepOuter() {
        // An `<at>` nested inside a Mention span mines once (the outer
        // span); ranges never nest, so gap math cannot invert.
        let raw = "<span itemtype=\"http://schema.skype.com/Mention\" itemid=\"0\">Hi <at id=\"a\">Bo</at></span> tail"
        XCTAssertEqual(Mentions.parse(content: raw).map(\.displayName), ["Hi Bo"])
    }

    func testParseSourceOrder() {
        let raw = "<at id=\"a\">Zed</at> hey "
            + "<span itemtype=\"http://schema.skype.com/Mention\" itemid=\"1\">Amy</span>"
        XCTAssertEqual(
            Mentions.parse(content: raw).map(\.displayName), ["Zed", "Amy"])
        XCTAssertEqual(
            MessageRender.mentions(fromRaw: raw), ["Zed", "Amy"])
    }

    // MARK: - F2: token boundaries

    func testInnerTextsRejectsPrefixTags() {
        // `<attachment` is not `<at>`: file-ref text never leaks into
        // mention mining even when a real tag follows.
        XCTAssertEqual(
            MessageRender.innerTexts(
                of: "at",
                in: "<attachment>file</attachment><at id=\"0\">Bo</at>"),
            ["Bo"])
        XCTAssertEqual(
            MessageRender.innerTexts(of: "at", in: "<at id=\"0\">Bo</at>"), ["Bo"])
    }

    func testInnerTextsIgnoresGTInQuotes() {
        XCTAssertEqual(
            MessageRender.innerTexts(of: "at", in: "<at title=\"a>b\">Bo</at>"), ["Bo"])
    }

    func testAttributesKeepsUnquotedSlashPath() {
        XCTAssertEqual(
            MessageRender.attributes(of: "<img src=/path/x>")["src"], "/path/x")
        XCTAssertEqual(
            MessageRender.attributes(of: "<img src=\"a/b\"/>")["src"], "a/b")
    }

    func testImgTagsExactBoundary() {
        // Unknown `<imgx>` tags are not images.
        XCTAssertEqual(
            MessageRender.imgTags(in: "<imgx src=\"x\"><img src=\"y\">").count, 1)
        XCTAssertTrue(MessageRender.imgTags(in: "<IMG SRC=\"y\">").count == 1)
    }

    func testHasImageHTMLExactBoundary() {
        XCTAssertTrue(SidebarIngest.hasImageHTML("<p><img src=\"x\"></p>"))
        XCTAssertFalse(SidebarIngest.hasImageHTML("<p><imgx src=\"x\"></p>"))
    }

    func testStickerUsesMarkerBlock() {
        let raw = "<readonly><img src=\"https://h/photo.jpg\" alt=\"pic\"></readonly>"
            + "<readonly itemtype=\"http://schema.skype.com/Sticker\">"
            + "<img src=\"https://h/sticker.png\" alt=\"Party!\"></readonly>"
        let s = MessageRender.sticker(fromRaw: raw)
        XCTAssertEqual(s?.url, "https://h/sticker.png")
        XCTAssertEqual(s?.label, "Party!")
    }

    // MARK: - F2: cache keys

    func testBubbleTextInvalidatesOnReplyChange() {
        let raw = "<p>digest:</p><attachment><p><a href=\"https://h/a\">Post A</a></p></attachment>"
        let base = Self.bubble(id: "p5b-r", content: "digest:Post A", raw: raw)
        XCTAssertEqual(MessageRender.bubbleText(for: base), "digest:")
        // Same id/content/raw but a reply: renderText owns the body.
        let replied = Self.bubble(id: "p5b-r", content: "digest:Post A", raw: raw, reply: "p")
        XCTAssertEqual(MessageRender.bubbleText(for: replied), "digest:Post A")
    }

    func testStyledInvalidatesOnKnownNames() {
        let text = "hi @Zed Qoxwobble here"
        let before = MessageRender.attributedBody(text: text, raw: nil)
        XCTAssertEqual(
            before.runs.filter { $0.mention != nil }.map { String(before[$0.range].characters) },
            ["Zed"])
        MessageRender.registerKnownNames(["Zed Qoxwobble"])
        let after = MessageRender.attributedBody(text: text, raw: nil)
        XCTAssertEqual(
            after.runs.filter { $0.mention != nil }.map { String(after[$0.range].characters) },
            ["Zed Qoxwobble"])
    }

    // MARK: - F3: typed-structure cards

    func testPlainJSONWithTitleIsNotACard() {
        let json = #"{"title": "x", "text": "y"}"#
        XCTAssertFalse(MessageRender.isCardPayload(json))
        XCTAssertEqual(MessageRender.botPosts(fromRaw: json), [])
        XCTAssertFalse(MessageRender.suppressText(content: json, posts: []))
        let m = Self.bubble(id: "p5b-j", content: json, raw: json)
        XCTAssertEqual(MessageRender.bubbleText(for: m), json)
    }

    func testCardJSONByteCapped() {
        let pad = String(repeating: "x", count: 300_000)
        let json = #"{"@type": "MessageCard", "title": "T", "pad": "\#(pad)"}"#
        XCTAssertGreaterThan(json.utf8.count, 262_144)
        XCTAssertEqual(MessageRender.botPosts(fromRaw: json), [])
    }

    func testPreShortcodeStaysLiteral() {
        let m = Self.bubble(
            id: "p5b-pre", content: "x (smile) y",
            raw: "<p>x (smile) y</p><pre>(smile)</pre>")
        XCTAssertEqual(MessageRender.renderText(for: m), "x (smile) y")
    }

    // MARK: - F4: compose roster

    func testRosterDropsNonNames() {
        XCTAssertEqual(
            MentionCompose.roster(from: [Self.bubble(sender: "?"), Self.bubble(sender: "Bo")]),
            ["Bo"])
        XCTAssertTrue(MentionCompose.roster(from: [Self.bubble(sender: "?!")]).isEmpty)
    }

    // MARK: - F5: paste tags + filenames

    func testPlainFromHTMLExactTags() {
        // `</pre>` must not match `</p` first (was "a\n\n").
        XCTAssertEqual(CodePaste.plainFromHTML("<pre>a</pre>"), "a\n")
        // `<picture>` is not `<p>`: no block newline.
        XCTAssertEqual(CodePaste.plainFromHTML("<picture>x</picture>"), "x")
        // Pinned contract: br + block closes still newline.
        XCTAssertEqual(CodePaste.plainFromHTML("<p>hi</p>"), "hi\n")
    }

    func testSanitizedFilenameASCIIAndBytes() {
        XCTAssertEqual(MessageActions.sanitizedFilename("müssage-üü"), "m-ssage")
        let uni = String(repeating: "ü", count: 100)
        let capped = MessageActions.sanitizedFilename(uni)
        XCTAssertLessThanOrEqual(capped.utf8.count, 60)
        let ascii = String(repeating: "a", count: 100)
        XCTAssertEqual(MessageActions.sanitizedFilename(ascii).count, 60)
    }
}
