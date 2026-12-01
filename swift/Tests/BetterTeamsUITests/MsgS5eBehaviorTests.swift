// MsgS5eBehaviorTests.swift — lane msg-s5e (§5 Medium rows 15-23):
// behavior-level regressions through APIs that exist before and after
// the lane, so the same file fails pre-fix and passes post-fix.
import AppKit
import XCTest

import OstMacCore
@testable import BetterTeamsUI

/// Counting key store: every load is a keychain hit.
final class MsgS5eCountingKeys: KlipyKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: String?
    var loads = 0
    func load() throws -> String? { lock.withLock { loads += 1; return key } }
    func save(_ key: String) throws { lock.withLock { self.key = key } }
    func clear() throws { lock.withLock { key = nil } }
}

@MainActor
final class MsgS5eBehaviorTests: XCTestCase {
    // MARK: - F1 ComposerFormat

    func testBulletStartsOnEmptyCaretLine() {
        let (t, s) = ComposerFormat.apply(.bulletList, to: "", selection: NSRange(location: 0, length: 0))
        XCTAssertEqual(t, "- ")
        XCTAssertEqual(s, NSRange(location: 2, length: 0))
    }

    func testNumberedStartsOnEmptyCaretLine() {
        let (t, s) = ComposerFormat.apply(.numberedList, to: "hi\n", selection: NSRange(location: 3, length: 0))
        XCTAssertEqual(t, "hi\n1. ")
        XCTAssertEqual(s, NSRange(location: 6, length: 0))
    }

    func testNumberedRenumbersMixedSelections() {
        let (t, _) = ComposerFormat.apply(.numberedList, to: "3. a\nb", selection: NSRange(location: 0, length: 6))
        XCTAssertEqual(t, "1. a\n2. b")
    }

    func testClampSnapsSurrogatePairs() {
        // "a😀b": the emoji spans UTF-16 units 1-2. A range ending
        // mid-pair snaps outward so the wrap never cuts it (pre-fix the
        // same range wrapped a split surrogate into mojibake).
        let (t, _) = ComposerFormat.apply(.bold, to: "a\u{1F600}b",
                                          selection: NSRange(location: 0, length: 2))
        XCTAssertEqual(t, "**a\u{1F600}**b")
    }

    func testShortcutsSurviveCapsLockButNotShift() {
        XCTAssertEqual(ComposerFormat.shortcutAction(keyCode: 11, modifiers: [.command, .capsLock]), .bold)
        XCTAssertEqual(ComposerFormat.shortcutAction(keyCode: 34, modifiers: [.command, .capsLock]), .italic)
        XCTAssertNil(ComposerFormat.shortcutAction(keyCode: 11, modifiers: [.command, .shift]))
        XCTAssertNil(ComposerFormat.shortcutAction(keyCode: 11, modifiers: [.command, .option]))
    }

    // MARK: - F3 GIF key cache

    func testEmptyKeyReadsAreNegativelyCached() throws {
        let services = ConversationServices(demo: false)
        let store = MsgS5eCountingKeys()
        services.keyStore = store
        XCTAssertFalse(services.hasGIFKey)
        XCTAssertFalse(services.hasGIFKey)
        XCTAssertEqual(store.loads, 1, "empty reads must not hit the keychain per body evaluation")
    }

    func testSavedKeyAppliesWithoutRelaunch() throws {
        let services = ConversationServices(demo: false)
        let store = MsgS5eCountingKeys()
        services.keyStore = store
        XCTAssertFalse(services.hasGIFKey)
        try KlipyClient.saveKey("abc123", store: store)
        XCTAssertTrue(services.hasGIFKey, "a later-saved key applies without relaunch")
    }

    // MARK: - F4 single demo stores

    func testComposerUsesTheAppsDemoStores() {
        let (app, model, _) = GuardSupport.demoModel()
        XCTAssertTrue(model.options.demo, "premise: demo model")
        let services = ConversationServices.of(model)
        XCTAssertTrue(services.scheduled(model) === app.scheduled, "one scheduled queue")
        XCTAssertTrue(services.rules(model) === app.rules, "one rules store")
    }

    // MARK: - F6 thread roots

    private func tmsg(_ id: String, parent: String? = nil) -> ChatMessage {
        ChatMessage(id: id, sender: "Ava Lindqvist", timestamp: "2026-09-22T09:00:00Z",
                    content: id, reply_to: parent)
    }

    func testCyclicRepliesBecomeVisibleRoots() {
        let a = tmsg("a", parent: "b")
        let b = tmsg("b", parent: "a")
        let t = ChannelThreads([a, b])
        XCTAssertEqual(t.roots.map(\.id).sorted(), ["a", "b"], "cycles never hide")
        XCTAssertTrue(t.replies.isEmpty)
    }

    func testSelfParentIsItsOwnRoot() {
        let t = ChannelThreads([tmsg("self", parent: "self")])
        XCTAssertEqual(t.roots.map(\.id), ["self"])
    }

    func testDuplicateDeliveriesCollapse() {
        let t = ChannelThreads([tmsg("r1"), tmsg("r1"), tmsg("a", parent: "r1")])
        XCTAssertEqual(t.roots.map(\.id), ["r1"])
        XCTAssertEqual(t.replies["r1"]?.map(\.id), ["a"])
    }

    // MARK: - F8 speech smoke (pin existing contract)

    func testSpeakStopRoundTrip() {
        defer {
            SpeechReader.testHook = nil
            SpeechReader.stop()
        }
        var heard: [String] = []
        SpeechReader.testHook = { heard.append($0) }
        SpeechReader.speak("hello")
        XCTAssertTrue(SpeechReader.speaking)
        XCTAssertEqual(heard, ["hello"])
        SpeechReader.stop()
        XCTAssertFalse(SpeechReader.speaking)
    }
}
