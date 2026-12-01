// MsgS5aRegressionTests — message.md Part 1 §5 High rows 1-3.
//
// Row 1: window-owned services (no static registry), account-transition
// invalidation, cost-limited media caches, sensitive-content clear.
// Row 2: per-chat edit/attachment/poll/focus scope; pre-edit draft
// restored on Save/Cancel.
// Row 3: claimed immutable send request for all input paths; joint
// upload+text outcome; no draft/option clear before acceptance.
import XCTest

@testable import BetterTeamsUI
@testable import OstMacCore

@MainActor
final class MsgS5aRegressionTests: XCTestCase {
    private func msg(_ id: String, content: String = "body", own: Bool = false) -> ChatMessage {
        ChatMessage(
            id: id, sender: own ? "Me" : "Megan Harper", timestamp: "2026-11-01T10:00:00Z",
            content: content, isOwn: own)
    }

    // MARK: row 1 — media caches are cost-limited

    func testImageHandlesEvictOldestPastCap() {
        let media = MediaLoader(demo: true)
        let first = media.image(url: "https://x.test/0", messageID: "m0")
        for i in 1 ... (MediaLoader.maxImages + 100) {
            _ = media.image(url: "https://x.test/\(i)", messageID: "m\(i)")
        }
        XCTAssertEqual(media.imageCount, MediaLoader.maxImages)
        XCTAssertTrue(media.image(url: "https://x.test/0", messageID: "m0") !== first,
                      "the oldest handle must evict past the cap")
    }

    func testPreviewHandlesEvictOldestPastCap() {
        let media = MediaLoader(demo: true)
        let first = media.preview(url: "https://x.test/p0")
        for i in 1 ... (MediaLoader.maxPreviews + 50) {
            _ = media.preview(url: "https://x.test/p\(i)")
        }
        XCTAssertEqual(media.previewCount, MediaLoader.maxPreviews)
        XCTAssertTrue(media.preview(url: "https://x.test/p0") !== first,
                      "the oldest handle must evict past the cap")
    }

    func testMediaResetDropsHandles() {
        let media = MediaLoader(demo: true)
        _ = media.image(url: "https://x.test/a", messageID: "m1")
        _ = media.preview(url: "https://x.test/b")
        media.reset()
        XCTAssertEqual(media.imageCount, 0)
        XCTAssertEqual(media.previewCount, 0)
    }

    // MARK: row 1 — window owns its services; transition invalidates

    func testServicesAreWindowOwned() {
        let (_, model, nav) = GuardSupport.demoModel()
        defer { withExtendedLifetime(nav) {} }
        XCTAssertTrue(ConversationServices.of(model) === model.conversationServices)
        let (_, other, nav2) = GuardSupport.demoModel()
        defer { withExtendedLifetime(nav2) {} }
        XCTAssertTrue(ConversationServices.of(model) !== ConversationServices.of(other),
                      "one window's drafts must never surface in another's")
    }

    func testAccountTransitionInvalidatesServices() {
        let (_, model, nav) = GuardSupport.demoModel()
        defer { withExtendedLifetime(nav) {} }
        let services = ConversationServices.of(model)
        services.composer.setDraft("hello", for: "A")
        services.composer.setImportance(.important, for: "A")
        services.composer.beginEdit(msg("m1", content: "orig", own: true), chatID: "A")
        services.attachments(for: "A").stage(paths: ["/nonexistent/msg-s5a.pdf"])
        services.sendFailures.set(chatID: "A", failed: true)
        XCTAssertEqual(services.attachments(for: "A").attachments.count, 1)
        model.switchToAccount("other")
        XCTAssertEqual(services.composer.draft("A"), "")
        XCTAssertEqual(services.composer.importance(for: "A"), .normal)
        XCTAssertNil(services.composer.edit(for: "A"))
        XCTAssertTrue(services.composer.pollSheetChatID == nil)
        XCTAssertEqual(services.composer.focusRequest(for: "A"), 0)
        XCTAssertTrue(services.attachments(for: "A").attachments.isEmpty,
                      "staged rows must not send as another account")
        XCTAssertEqual(services.media.imageCount, 0)
        XCTAssertEqual(services.media.previewCount, 0)
    }

    /// Same claim through pre-existing APIs only (no new symbols): on
    /// the pre-fix tree this compiles and FAILS (the draft survives the
    /// transition); post-fix it passes.
    func testAccountTransitionClearsDraftsLegacyAPI() {
        let (_, model, nav) = GuardSupport.demoModel()
        defer { withExtendedLifetime(nav) {} }
        let services = ConversationServices.of(model)
        services.composer.setDraft("hello", for: "A")
        model.switchToAccount("other")
        XCTAssertEqual(services.composer.draft("A"), "")
    }

    func testTranslationResetForAccountDropsEntries() async {
        let store = TranslationStore(defaults: MemoryDefaults(), availability: false)
        await store.translate(msg("m1"))
        XCTAssertFalse(store.entries.isEmpty)
        store.resetForAccount()
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertNil(store.lastFailure)
    }

    // MARK: row 2 — per-chat scope, pre-edit draft preserved

    func testEndEditRestoresPreEditDraft() {
        let composer = ConversationServices(demo: true).composer
        composer.setDraft("hello", for: "A")
        composer.beginEdit(msg("m1", content: "orig", own: true), chatID: "A")
        XCTAssertEqual(composer.draft("A"), "orig")
        composer.endEdit(chatID: "A")
        XCTAssertEqual(composer.draft("A"), "hello",
                       "Save/Cancel must preserve the pre-edit draft")
    }

    func testEditSessionsArePerChat() {
        let composer = ConversationServices(demo: true).composer
        composer.setDraft("draft-a", for: "A")
        composer.setDraft("draft-b", for: "B")
        composer.beginEdit(msg("m1", content: "a1", own: true), chatID: "A")
        composer.beginEdit(msg("m2", content: "b1", own: true), chatID: "B")
        XCTAssertEqual(composer.edit(for: "A")?.id, "m1")
        XCTAssertEqual(composer.edit(for: "B")?.id, "m2")
        composer.endEdit(chatID: "A")
        XCTAssertNil(composer.edit(for: "A"))
        XCTAssertEqual(composer.draft("A"), "draft-a")
        XCTAssertEqual(composer.edit(for: "B")?.id, "m2",
                       "ending A's edit must not disturb B's")
    }

    func testCancelEditRestoresDraft() {
        let composer = ConversationServices(demo: true).composer
        composer.setDraft("keep me", for: "A")
        composer.beginEdit(msg("m1", content: "orig", own: true), chatID: "A")
        composer.cancelEdit(chatID: "A")
        XCTAssertNil(composer.edit(for: "A"))
        XCTAssertEqual(composer.draft("A"), "keep me")
    }

    func testAttachmentStoresArePerChat() {
        let services = ConversationServices(demo: true)
        services.attachments(for: "A").stage(paths: ["/nonexistent/a.pdf"])
        XCTAssertEqual(services.attachments(for: "A").attachments.count, 1)
        XCTAssertTrue(services.attachments(for: "B").attachments.isEmpty,
                      "files staged in A must never send from B")
        XCTAssertTrue(services.attachments(for: "A") === services.attachments(for: "A"))
    }

    func testPollSheetIsPerChat() {
        let composer = ConversationServices(demo: true).composer
        composer.openPoll(for: "A")
        XCTAssertEqual(composer.pollSheetChatID, "A")
        composer.closePoll(for: "B")
        XCTAssertEqual(composer.pollSheetChatID, "A",
                       "closing B's sheet must not close A's")
        composer.closePoll(for: "A")
        XCTAssertNil(composer.pollSheetChatID)
    }

    func testFocusGenerationsArePerChat() {
        let composer = ConversationServices(demo: true).composer
        let before = composer.focusRequest
        composer.requestFocus(chatID: "A")
        XCTAssertEqual(composer.focusRequest, before + 1)
        XCTAssertEqual(composer.focusRequest(for: "A"), before + 1)
        XCTAssertEqual(composer.focusRequest(for: "B"), 0,
                       "a popout's focus request must not fire the main composer")
    }

    // MARK: row 3 — claimed immutable send, joint outcome, no early clear

    func testSendPolicyMatrix() {
        // Plain send.
        XCTAssertTrue(ComposerSendPolicy.canSend(
            hasBody: true, hasStaged: false, editing: false, uploading: false, sendClaimed: false))
        // Staged files send with an empty draft.
        XCTAssertTrue(ComposerSendPolicy.canSend(
            hasBody: false, hasStaged: true, editing: false, uploading: false, sendClaimed: false))
        // Nothing to send.
        XCTAssertFalse(ComposerSendPolicy.canSend(
            hasBody: false, hasStaged: false, editing: false, uploading: false, sendClaimed: false))
        // An upload or claimed send in flight blocks every path —
        // keyboard submit included.
        XCTAssertFalse(ComposerSendPolicy.canSend(
            hasBody: true, hasStaged: false, editing: false, uploading: true, sendClaimed: false))
        XCTAssertFalse(ComposerSendPolicy.canSend(
            hasBody: true, hasStaged: false, editing: false, uploading: false, sendClaimed: true))
        // Edit save needs a body; it too waits out uploads.
        XCTAssertTrue(ComposerSendPolicy.canSend(
            hasBody: true, hasStaged: false, editing: true, uploading: false, sendClaimed: false))
        XCTAssertFalse(ComposerSendPolicy.canSend(
            hasBody: false, hasStaged: true, editing: true, uploading: false, sendClaimed: false))
        XCTAssertFalse(ComposerSendPolicy.canSend(
            hasBody: true, hasStaged: false, editing: true, uploading: true, sendClaimed: false))
    }

    func testSendClaimIsSinglePerChat() {
        let composer = ConversationServices(demo: true).composer
        XCTAssertTrue(composer.claimSend(chatID: "A"))
        XCTAssertFalse(composer.claimSend(chatID: "A"))
        XCTAssertTrue(composer.claimSend(chatID: "B"),
                      "claims are per chat")
        composer.releaseSend(chatID: "A")
        XCTAssertTrue(composer.claimSend(chatID: "A"))
    }

    /// Mirrors Composer.submit's post-acceptance block (guard
    /// ComposerOptionsGuardTests pins that block to the view): options
    /// reset, an untouched draft clears, the popover closes. Tests call
    /// `performSend` directly, so they apply this helper on `true`
    /// exactly like the view does.
    private func applyAcceptedSend(_ request: ComposerSendRequest, in services: ConversationServices) {
        services.composer.resetSendOptions(chatID: request.chatID)
        if services.composer.draft(request.chatID) == request.body {
            services.composer.setDraft("", for: request.chatID)
        }
        services.composer.popover = nil
    }

    /// Text posts and the draft/options clear only after acceptance; a
    /// failing upload keeps its row for Retry under the error banner
    /// (independent outcomes, explicitly reported).
    func testPerformSendPostsTextAndReportsFailedFiles() async {
        struct Boom: Error {}
        let services = ConversationServices(demo: false)
        services.makeAttachmentStore = {
            ComposeAttachmentsStore(upload: { _, _ in throw Boom() }, sizeProbe: { _ in 10 })
        }
        let store = services.attachments(for: "A")
        store.stage(paths: ["/nonexistent/f.pdf"])
        let ids = store.pendingUploads.map(\.id)
        XCTAssertEqual(ids.count, 1)
        let conv = ConversationStore()
        conv.showDemo(chatID: "A", chatName: "A", messages: [])
        services.composer.setDraft("hi", for: "A")
        services.composer.setImportance(.important, for: "A")
        let request = ComposerSendRequest(
            accountKey: "acct", chatID: "A", body: "hi", importance: .important,
            subject: "", mentions: [], reply: nil, attachmentIDs: ids)
        let acceptedTrue = await services.performSend(request, conv: conv, currentAccountKey: "acct")
        XCTAssertTrue(acceptedTrue)
        applyAcceptedSend(request, in: services)
        XCTAssertEqual(conv.messages.map(\.content), ["hi"],
                       "the accepted text posts even though its files failed")
        XCTAssertEqual(services.composer.draft("A"), "",
                       "the accepted draft clears")
        XCTAssertEqual(services.composer.importance(for: "A"), .normal)
        XCTAssertEqual(store.attachments.count, 1,
                       "the failed row stays for Retry")
        XCTAssertNotNil(store.error)
    }

    /// The text waits for the upload: nothing posts and the draft stays
    /// until the files finish (joint outcome, no early clear).
    func testPerformSendHoldsTextUntilUploadFinishes() async {
        let entered = expectation(description: "upload started")
        let release = DispatchSemaphore(value: 0)
        // Live path (demo fabricates uploads without calling the seam).
        let services = ConversationServices(demo: false)
        services.makeAttachmentStore = {
            ComposeAttachmentsStore(
                upload: { _, path in
                    entered.fulfill()
                    release.wait()
                    return SharedFileUploadResponse(
                        ok: true, file: SharedFile(id: "u1", name: "a.pdf", size: 10))
                },
                sizeProbe: { _ in 10 })
        }
        let store = services.attachments(for: "A")
        store.stage(paths: ["/tmp/msg-s5a-a.pdf"])
        let conv = ConversationStore()
        conv.showDemo(chatID: "A", chatName: "A", messages: [])
        services.composer.setDraft("hi", for: "A")
        let request = ComposerSendRequest(
            accountKey: "acct", chatID: "A", body: "hi", importance: .normal,
            subject: "", mentions: [], reply: nil,
            attachmentIDs: store.pendingUploads.map(\.id))
        let task = Task { await services.performSend(
            request, conv: conv, currentAccountKey: "acct") }
        await fulfillment(of: [entered], timeout: 10)
        XCTAssertTrue(conv.messages.isEmpty,
                      "the text must not post before its files finish")
        XCTAssertEqual(services.composer.draft("A"), "hi",
                       "the draft must not clear before acceptance")
        release.signal()
        let acceptedTrue = await task.value
        XCTAssertTrue(acceptedTrue)
        applyAcceptedSend(request, in: services)
        XCTAssertEqual(conv.messages.map(\.content), ["hi"])
        XCTAssertEqual(services.composer.draft("A"), "")
        XCTAssertTrue(store.attachments.isEmpty)
    }

    /// Navigating mid-upload never posts into the wrong conversation:
    /// the text is restored, nothing is sent.
    func testPerformSendAbortsWhenTargetMoves() async {
        let entered = expectation(description: "upload started")
        let release = DispatchSemaphore(value: 0)
        // Live path (demo fabricates uploads without calling the seam).
        let services = ConversationServices(demo: false)
        services.makeAttachmentStore = {
            ComposeAttachmentsStore(
                upload: { _, _ in
                    entered.fulfill()
                    release.wait()
                    return SharedFileUploadResponse(
                        ok: true, file: SharedFile(id: "u1", name: "a.pdf", size: 10))
                },
                sizeProbe: { _ in 10 })
        }
        let store = services.attachments(for: "A")
        store.stage(paths: ["/tmp/msg-s5a-a.pdf"])
        let conv = ConversationStore()
        conv.showDemo(chatID: "A", chatName: "A", messages: [])
        services.composer.setDraft("hi", for: "A")
        let request = ComposerSendRequest(
            accountKey: "acct", chatID: "A", body: "hi", importance: .normal,
            subject: "", mentions: [], reply: nil,
            attachmentIDs: store.pendingUploads.map(\.id))
        let task = Task { await services.performSend(
            request, conv: conv, currentAccountKey: "acct") }
        await fulfillment(of: [entered], timeout: 10)
        conv.showDemo(chatID: "B", chatName: "B", messages: [])
        release.signal()
        let acceptedFalse = await task.value
        XCTAssertFalse(acceptedFalse)
        XCTAssertTrue(conv.messages.isEmpty,
                      "nothing may post into the moved-away conversation")
        XCTAssertEqual(services.composer.draft("A"), "hi",
                       "the unposted text is restored, not lost")
    }

    /// A reply cancelled mid-upload aborts the claimed send: the stored
    /// reply no longer matches user intent, so nothing posts.
    func testPerformSendAbortsWhenReplyChanges() async {
        let entered = expectation(description: "upload started")
        let release = DispatchSemaphore(value: 0)
        // Live path (demo fabricates uploads without calling the seam).
        let services = ConversationServices(demo: false)
        services.makeAttachmentStore = {
            ComposeAttachmentsStore(
                upload: { _, _ in
                    entered.fulfill()
                    release.wait()
                    return SharedFileUploadResponse(
                        ok: true, file: SharedFile(id: "u1", name: "a.pdf", size: 10))
                },
                sizeProbe: { _ in 10 })
        }
        let store = services.attachments(for: "A")
        store.stage(paths: ["/tmp/msg-s5a-a.pdf"])
        let parent = msg("p1", content: "quoted")
        let conv = ConversationStore()
        conv.showDemo(chatID: "A", chatName: "A", messages: [parent])
        conv.beginReply(to: parent)
        services.composer.setDraft("answer", for: "A")
        let request = ComposerSendRequest(
            accountKey: "acct", chatID: "A", body: "answer", importance: .normal,
            subject: "", mentions: [], reply: parent,
            attachmentIDs: store.pendingUploads.map(\.id))
        let task = Task { await services.performSend(
            request, conv: conv, currentAccountKey: "acct") }
        await fulfillment(of: [entered], timeout: 10)
        conv.cancelReply()
        release.signal()
        let acceptedFalse = await task.value
        XCTAssertFalse(acceptedFalse)
        XCTAssertTrue(conv.messages.count == 1,
                      "a reply cancelled mid-upload must not post")
        XCTAssertEqual(services.composer.draft("A"), "answer")
    }

    /// Typing during the upload is preserved: the claimed body sends,
    /// the newer draft survives the post-send clear.
    func testPerformSendKeepsMidUploadDraftEdits() async {
        let entered = expectation(description: "upload started")
        let release = DispatchSemaphore(value: 0)
        // Live path (demo fabricates uploads without calling the seam).
        let services = ConversationServices(demo: false)
        services.makeAttachmentStore = {
            ComposeAttachmentsStore(
                upload: { _, _ in
                    entered.fulfill()
                    release.wait()
                    return SharedFileUploadResponse(
                        ok: true, file: SharedFile(id: "u1", name: "a.pdf", size: 10))
                },
                sizeProbe: { _ in 10 })
        }
        let store = services.attachments(for: "A")
        store.stage(paths: ["/tmp/msg-s5a-a.pdf"])
        let conv = ConversationStore()
        conv.showDemo(chatID: "A", chatName: "A", messages: [])
        services.composer.setDraft("hi", for: "A")
        let request = ComposerSendRequest(
            accountKey: "acct", chatID: "A", body: "hi", importance: .normal,
            subject: "", mentions: [], reply: nil,
            attachmentIDs: store.pendingUploads.map(\.id))
        let task = Task { await services.performSend(
            request, conv: conv, currentAccountKey: "acct") }
        await fulfillment(of: [entered], timeout: 10)
        services.composer.setDraft("hi!!", for: "A")
        release.signal()
        let acceptedTrue = await task.value
        XCTAssertTrue(acceptedTrue)
        applyAcceptedSend(request, in: services)
        XCTAssertEqual(conv.messages.map(\.content), ["hi"])
        XCTAssertEqual(services.composer.draft("A"), "hi!!",
                       "newer typing must survive the claimed send's clear")
    }
}
