// MsgP3dRegressionTests.swift — lane msg-p3d (message.md Part 2 §3,
// rows 10-15): scheduled-send claims, roster outcomes, delete policy,
// tab kinds, resolver/names/MRI, prepend/quote/poll/park.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP3dRegressionTests: XCTestCase {
    // MARK: helpers

    func fixedCalendar() -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }

    func dt(_ day: Int, _ hour: Int, _ minute: Int = 0, _ cal: Calendar) -> Date {
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 9
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        return cal.date(from: comps)!
    }

    func tempPath(named: String = "scheduled.json") -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ostmac-msgp3d-\(UUID().uuidString)")
            .appendingPathComponent(named).path
    }

    func cleanup(_ path: String) {
        try? FileManager.default.removeItem(
            at: URL(fileURLWithPath: path).deletingLastPathComponent())
    }

    func seedFile(_ path: String, _ items: [ScheduledItem]) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(items).write(to: url, options: .atomic)
    }

    // MARK: - F1: live claim tokens (mid-send reclaim)

    func testLiveClaimSuppressesMidSendReclaim() async {
        let cal = fixedCalendar()
        let path = tempPath()
        defer { cleanup(path) }
        let store = await ScheduledSendStore(path: path, accountID: "A")
        await MainActor.run {
            _ = store.enqueue(chatID: "19:c", text: "x",
                              fireAt: dt(24, 9, 0, cal), now: dt(24, 8, 0, cal))
        }
        let first = await MainActor.run {
            store.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "A")
        }
        XCTAssertEqual(first.count, 1)
        // A live pass still holds the token: no reclaim mid-send.
        let second = await MainActor.run {
            store.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "A")
        }
        XCTAssertTrue(second.isEmpty)
        // Settle releases the token.
        await MainActor.run { store.acknowledge(id: first[0].id) }
    }

    func testCrashClaimReclaimedByFreshStore() async {
        let cal = fixedCalendar()
        let path = tempPath()
        defer { cleanup(path) }
        let first = await ScheduledSendStore(path: path, accountID: "A")
        await MainActor.run {
            _ = first.enqueue(chatID: "19:c", text: "fragile",
                              fireAt: dt(24, 9, 0, cal), now: dt(24, 8, 0, cal))
        }
        _ = await MainActor.run {
            first.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "A")
        }
        // "Crash": a fresh store holds no live tokens, so the stranded
        // `.attempting` row is reclaimable verify-first.
        let second = await ScheduledSendStore(path: path, accountID: "A")
        let retry = await MainActor.run {
            second.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "A")
        }
        XCTAssertEqual(retry.count, 1)
        XCTAssertEqual(retry.first?.attempts, 2)
    }

    func testClaimSingleGuardsSendNow() async {
        let cal = fixedCalendar()
        let path = tempPath()
        defer { cleanup(path) }
        let store = await ScheduledSendStore(path: path, accountID: "A")
        let item = await MainActor.run {
            store.enqueue(chatID: "19:c", text: "now",
                          fireAt: dt(24, 9, 0, cal), now: dt(24, 8, 0, cal))!
        }
        let claimed = await MainActor.run { store.claimSingle(id: item.id, accountID: "A") }
        XCTAssertNotNil(claimed)
        // A timer batch or a second Send Now finds nothing mid-flight.
        let __p3d1 = await MainActor.run { store.claimSingle(id: item.id, accountID: "A") }
        XCTAssertNil(__p3d1)
        let __p3d2 = await MainActor.run { store.claimSingle(id: item.id, accountID: "B") }
        XCTAssertNil(__p3d2)
        let __p3d3 = await MainActor.run { store.claimSingle(id: "missing", accountID: "A") }
        XCTAssertNil(__p3d3)
        await MainActor.run { store.releaseClaim(id: item.id) }
        let __p3d4 = await MainActor.run { store.claimSingle(id: item.id, accountID: "A") }
        XCTAssertNotNil(__p3d4)
    }

    func testCancelAndTakeForEditRefuseLiveClaims() async {
        let cal = fixedCalendar()
        let path = tempPath()
        defer { cleanup(path) }
        let store = await ScheduledSendStore(path: path, accountID: "A")
        let item = await MainActor.run {
            store.enqueue(chatID: "19:c", text: "hold",
                          fireAt: dt(24, 9, 0, cal), now: dt(24, 8, 0, cal))!
        }
        _ = await MainActor.run {
            store.claimForDelivery(now: dt(24, 10, 0, cal), accountID: "A")
        }
        await MainActor.run { store.cancel(id: item.id) }
        let __p3d5 = await MainActor.run { store.items.count }
        XCTAssertEqual(__p3d5, 1, "cancel must not kill a live claim")
        let __p3d6 = await MainActor.run { store.takeForEdit(id: item.id) }
        XCTAssertNil(__p3d6, "edit mid-flight would double-send")
        await MainActor.run { store.acknowledge(id: item.id) }
        let __p3d7 = await MainActor.run { store.items.isEmpty }
        XCTAssertTrue(__p3d7)
    }

    func testClaimDueIgnoresForeignOwner() async {
        let cal = fixedCalendar()
        let path = tempPath()
        defer { cleanup(path) }
        // Seed the account's own queue file (a bound store derives it
        // from the passed path).
        try! seedFile(ScheduledSendStore.queuePath(for: "A", siblingOf: path), [ScheduledItem(
            id: "foreign", chatID: "19:c", text: "not mine",
            fireAt: dt(24, 9, 0, cal), createdAt: dt(24, 8, 0, cal),
            accountID: "B")])
        let store = await ScheduledSendStore(path: path, accountID: "A")
        let __p3d8 = await MainActor.run { store.items.isEmpty }
        XCTAssertTrue(__p3d8, "foreign rows quarantine at load")
        let due = await MainActor.run { store.claimDue(now: dt(24, 10, 0, cal)) }
        XCTAssertTrue(due.isEmpty)
    }

    func testSplitRewritesSourceFile() async {
        let cal = fixedCalendar()
        let path = tempPath()
        defer { cleanup(path) }
        try! seedFile(ScheduledSendStore.queuePath(for: "A", siblingOf: path), [
            ScheduledItem(id: "mine", chatID: "19:c", text: "keep",
                          fireAt: dt(24, 9, 0, cal), createdAt: dt(24, 8, 0, cal),
                          accountID: "A"),
            ScheduledItem(id: "stray", chatID: "19:c", text: "quarantine me",
                          fireAt: dt(24, 9, 0, cal), createdAt: dt(24, 8, 0, cal),
                          accountID: nil),
        ])
        let store = await ScheduledSendStore(path: path, accountID: "A")
        let __p3d9 = await MainActor.run { store.items.map(\.id) }
        XCTAssertEqual(__p3d9, ["mine"])
        let __p3d10 = await MainActor.run { store.quarantined.map(\.id) }
        XCTAssertEqual(__p3d10, ["stray"])
        // The source file itself no longer carries the quarantined row.
        let onDisk = try! JSONDecoder().decode([ScheduledItem].self, from: Data(contentsOf: URL(fileURLWithPath: ScheduledSendStore.queuePath(for: "A", siblingOf: path))))
        XCTAssertEqual(onDisk.map(\.id), ["mine"])
        // …so the next launch must not see it live again.
        let reloaded = await ScheduledSendStore(path: path, accountID: "A")
        let __p3dR1 = await MainActor.run { reloaded.items.map(\.id) }
        XCTAssertEqual(__p3dR1, ["mine"])
        let __p3dR2 = await MainActor.run { reloaded.quarantined.map(\.id) }
        XCTAssertEqual(__p3dR2, ["stray"])
    }

    func testCorruptFileMovesAsideAndLoadsEmpty() async {
        let path = tempPath()
        defer { cleanup(path) }
        let url = URL(fileURLWithPath: path)
        try! FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! "not json{{{".write(to: url, atomically: true, encoding: .utf8)
        let store = await ScheduledSendStore(path: path)
        let __p3d11 = await MainActor.run { store.items.isEmpty }
        XCTAssertTrue(__p3d11)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: url.appendingPathExtension("corrupt").path),
            "corrupt bytes are preserved beside the queue, not mistaken for an authoritative empty")
    }

    func testFireDueFalseParksInsteadOfAcking() async {
        let cal = fixedCalendar()
        let path = tempPath()
        defer { cleanup(path) }
        let store = await ScheduledSendStore(path: path)
        await MainActor.run {
            _ = store.enqueue(chatID: "19:c", text: "flaky",
                              fireAt: dt(24, 9, 0, cal), now: dt(24, 8, 0, cal))
        }
        let fired = await MainActor.run { store.fireDue(now: dt(24, 10, 0, cal)) { _ in false } }
        XCTAssertEqual(fired.count, 1)
        let states = await MainActor.run { store.items.map(\.state) }
        XCTAssertEqual(states, [.needsAttention])
        // Parked rows never auto-fire afterwards.
        let refire = await MainActor.run { store.fireDue(now: dt(24, 11, 0, cal)) { _ in true } }
        XCTAssertTrue(refire.isEmpty)
    }

    // MARK: - F2: roster outcomes

    func testReconcileDedupesToOneOutcomePerUser() {
        let out = RustCore.reconcileAddResults(
            [.init(user: "a@x.io", ok: true), .init(user: "A@X.IO", ok: false, error: "denied")],
            for: ["a@x.io", "b@x.io"])
        XCTAssertEqual(out.count, 2, "duplicate answers collapse (first wins); missing fails unknown")
        XCTAssertEqual(out[0], .init(user: "a@x.io", ok: true))
        XCTAssertEqual(out[1].ok, false)
    }

    func testAddPeopleRejectsPartialSet() async {
        let group = ChatItem(chatId: "19:g@thread.v2", name: "G", is_group: true)
        let model = ChatListViewModel(fetcher: { _ in ChatsResponse(ok: true, chats: [group]) })
        await MainActor.run { model.manage = .demo }
        await model.load()
        let ok = TeamMember(id: "p-1", displayName: "Grace Walker", userId: "11111111-2222-3333-4444-555555555555")
        let noRef = TeamMember(id: "p-2", displayName: "No Ref")
        let failed = await model.addPeople(chatID: group.id, people: [ok, noRef], history: .none, roster: nil)
        XCTAssertFalse(failed.isEmpty, "nothing was attempted: every requested ref failed")
        let __p3d12 = await MainActor.run { model.manageError }
        XCTAssertNotNil(__p3d12, "partial set is rejected, not silently dropped")
    }

    func testRemoveMemberEnforcesNonSelfRule() async {
        let group = ChatItem(chatId: "19:g@thread.v2", name: "G", is_group: true)
        let model = ChatListViewModel(fetcher: { _ in ChatsResponse(ok: true, chats: [group]) })
        await MainActor.run { model.manage = .demo }
        await model.load()
        let roster = ChatRosterStore(demo: true)
        await roster.load(chatID: group.id)
        let me = await MainActor.run { roster.members.first { $0.userId == "demo-u-me" }! }
        let removed = await model.removeMember(
            chatID: group.id, member: me, roster: roster, ownUserID: "demo-u-me")
        XCTAssertFalse(removed, "removing yourself is Leave, never Remove")
        let __p3d13 = await MainActor.run { model.manageError }
        XCTAssertNotNil(__p3d13)
    }

    func testDemoLedgerSurvivesReseed() async {
        let roster = ChatRosterStore(demo: true)
        await roster.load(chatID: "19:g@thread.v2")
        let before = await MainActor.run { roster.members.count }
        let extra = ChatMember(mri: "8:orgid:newbie", userId: "newbie", displayName: "New Bie")
        await MainActor.run { roster.applyAdded([extra]) }
        let __p3d14 = await MainActor.run { roster.members.count }
        XCTAssertEqual(__p3d14, before + 1)
        await roster.load(chatID: "19:g@thread.v2")
        let __p3dL1 = await MainActor.run { roster.members.contains { $0.mri == "8:orgid:newbie" } }
        XCTAssertTrue(__p3dL1,
            "a reseed must replay the per-chat ledger, not erase the add")
        await MainActor.run { roster.applyRemoved(mri: "8:orgid:newbie") }
        await roster.load(chatID: "19:g@thread.v2")
        let __p3dL2 = await MainActor.run { roster.members.contains { $0.mri == "8:orgid:newbie" } }
        XCTAssertFalse(__p3dL2)
    }

    // MARK: - F3/F5: policy, names, MRI

    func testPolicyFailureResultCodeStaysUnknown() {
        func policy(_ status: Int, _ body: String) -> ChatDeleteRule.Policy {
            MessagingPolicyReader.policy(MessagingPolicyReader.parse(status: status, data: Data(body.utf8)))
        }
        XCTAssertEqual(policy(200, #"{"messagingPolicy":{"value":{"allowUserDeleteChat":true},"resultCode":"Failure"}}"#), .unknown)
        XCTAssertEqual(policy(200, #"{"messagingPolicy":{"value":{"allowUserDeleteChat":true},"resultCode":"Success"}}"#), .allowed)
    }

    func testUnknownPolicyEnablesVerifiedOneToOneOnly() {
        XCTAssertTrue(ChatDeleteRule.canDelete(chatID: "19:a_b@unq.gbl.spaces", isGroup: false, isMeetingOrganizer: false, policy: .unknown))
        XCTAssertFalse(ChatDeleteRule.canDelete(chatID: "19:meeting_x@thread.v2", isGroup: false, isMeetingOrganizer: false, policy: .unknown),
                       "an ungrouped meeting chat is not a verified ordinary 1:1")
        XCTAssertFalse(ChatDeleteRule.canDelete(chatID: "19:grp@thread.v2", isGroup: true, isMeetingOrganizer: false, policy: .unknown))
    }

    func testNormalizedLowercasesBeforeStrippingPrefix() {
        XCTAssertEqual(RosterOwnership.normalized("8:ORGID:ABC"), RosterOwnership.normalized("8:orgid:abc"))
        XCTAssertEqual(RosterOwnership.normalized("8:ORGID:ABC"), "abc")
    }

    func testDefaultNameDedupesRepeatedPicks() {
        let ava = TeamMember(id: "1", displayName: "Ava Stone")
        let avaAgain = TeamMember(id: "1", displayName: "ava stone")
        let tom = TeamMember(id: "2", displayName: "Tom Becker")
        XCTAssertEqual(GroupChat.defaultName(for: [ava, avaAgain, tom]), "Ava and Tom")
    }

    func testResolverReportsDroppedRecipients() async throws {
        let valid = TeamMember(id: "m1", displayName: "Ava Stone", userId: "u-ava")
        let nobody = TeamMember(id: "m3", displayName: "No Ref")
        let resolved = try await CallTargetResolver.resolveReporting(people: [valid, nobody], demo: true)
        XCTAssertEqual(resolved.dropped.map(\.id), ["m3"])
    }

    // MARK: - F4: tabs

    func testChatKindCoversAllMeetingClouds() {
        XCTAssertEqual(ChatKind.of(chatID: "19:gcch:meeting_abc@thread.v2", isGroup: true), .meeting)
        XCTAssertEqual(ChatKind.of(chatID: "19:dod:meeting_abc@thread.v2", isGroup: true), .meeting)
        XCTAssertEqual(ChatKind.of(chatID: "19:abc@thread.v2", isGroup: true), .group)
    }

    func testTabKindPrefersAuthoritativeAppID() {
        let websiteNamedDoc = ChannelTab(id: "w", name: "Launch Plan.xlsx",
                                         appID: ChatTabCatalog.websiteAppID,
                                         contentURL: "https://example.com/plan")
        XCTAssertEqual(ChatTabCatalog.kind(of: websiteNamedDoc), .website)
        let fileTab = ChannelTab(id: "f", name: "Roster",
                                 appID: ChatTabCatalog.officeFileAppID,
                                 contentURL: "https://www.microsoft365.com/x")
        XCTAssertEqual(ChatTabCatalog.kind(of: fileTab), .file)
    }

    func testTabAddUpsertsByID() async {
        let chatID = "19:abc@thread.v2"
        let tab = ChannelTab(id: "c1", name: "Board", appID: ChatTabCatalog.websiteAppID,
                             contentURL: "https://example.com/b")
        let store = ChatTabsStore(add: { _, name, _, _ in
            TabManageResponse(ok: true, tab: ChannelTab(
                id: "c1", name: name, appID: ChatTabCatalog.websiteAppID,
                contentURL: "https://example.com/b"))
        })
        await store.add(chatID: chatID, name: "Board", url: "https://example.com/b")
        await store.add(chatID: chatID, name: "Board", url: "https://example.com/b")
        let __p3d15 = await MainActor.run { store.tabs(for: chatID) }
        XCTAssertEqual(__p3d15, [tab],
                       "an idempotent retry must not duplicate the row")
    }

    func testTabCacheIsAccountBound() async {
        let chatID = "19:abc@thread.v2"
        let resp = TabsResponse(ok: true, tabs: [
            ChannelTab(id: "t1", name: "W", appID: ChatTabCatalog.websiteAppID,
                       contentURL: "https://example.com/w"),
        ])
        final class FailBox: @unchecked Sendable { var fail = false }
        let failReads = FailBox()
        let store = ChatTabsStore(list: { _ in
            if failReads.fail { throw CoreCallError.failed("offline") }
            return resp
        })
        await store.load(chatID: chatID, demo: false, accountID: "A")
        let __p3d16 = await MainActor.run { store.tabs(for: chatID).count }
        XCTAssertEqual(__p3d16, 1)
        // B's read fails: B must see an empty row, never A's stale tabs.
        failReads.fail = true
        await store.load(chatID: chatID, demo: false, accountID: "B")
        let __p3d17 = await MainActor.run { store.ownerAccountID }
        XCTAssertEqual(__p3d17, "B")
        let __p3d18 = await MainActor.run { store.tabs(for: chatID).isEmpty }
        XCTAssertTrue(__p3d18,
                      "a switch drops the previous account's rows")
    }

    // MARK: - F6: prepend, preview, poll, park

    func testPrependCollapsesInPageDupes() {
        let a = ChatMessage(id: "a", sender: "Me", timestamp: "t", content: "a", isOwn: true)
        let b = ChatMessage(id: "b", sender: "Me", timestamp: "t", content: "b", isOwn: true)
        let out = ConversationStore.prepend([a, b, a], to: [b])
        XCTAssertEqual(out.map(\.id), ["a", "b"], "existing ids win; in-page repeats collapse")
    }

    func testQuotePreviewRejectsNonPositiveBounds() {
        XCTAssertEqual(ConversationStore.quotePreview("hello", max: 0), "")
        XCTAssertEqual(ConversationStore.quotePreview("hello", max: -5), "")
        XCTAssertEqual(ConversationStore.quotePreview("hi"), "hi")
    }

    func testPollerClampsBackwardClockJumps() async {
        var t = Date(timeIntervalSince1970: 1_000_000)
        let poller = await MainActor.run {
            OpenChatPoller(policy: OpenChatPollPolicy(), now: { t })
        }
        let __p3d19 = await MainActor.run { poller.shouldPoll(chatOpen: true, visible: true, busy: false) }
        XCTAssertTrue(__p3d19)
        t = t.addingTimeInterval(1)
        let __p3d20 = await MainActor.run { poller.shouldPoll(chatOpen: true, visible: true, busy: false) }
        XCTAssertFalse(__p3d20)
        t = t.addingTimeInterval(-3_600)
        let __p3d21 = await MainActor.run { poller.shouldPoll(chatOpen: true, visible: true, busy: false) }
        XCTAssertFalse(__p3d21,
                       "a backward jump is clamped, never a burst")
        t = t.addingTimeInterval(3_600 + 3)
        let __p3d22 = await MainActor.run { poller.shouldPoll(chatOpen: true, visible: true, busy: false) }
        XCTAssertTrue(__p3d22,
                      "forward time resumes the cadence (no stall)")
    }

    func testParkedPendingRestoresOnSameChatSameAccount() async {
        let store = await MainActor.run { ConversationStore() }
        await MainActor.run {
            store.accountID = "A"
            store.attachLiveForTesting(
                chatID: "19:a@thread.v2",
                messages: [ChatMessage(
                    id: "pending-1", sender: "Me", timestamp: "t",
                    content: "unsent", isOwn: true,
                    clientMessageID: "cmid-1")],
                ownName: "Me", ownID: "u-me")
            store.noteSendFailed(id: "pending-1")
            // Leaving the chat parks (never leaks into the next thread).
            store.close()
        }
        let __p3d23 = await MainActor.run { store.messages.isEmpty }
        XCTAssertTrue(__p3d23)
        await MainActor.run { store.open(chatID: "19:a@thread.v2") }
        let __p3d24 = await MainActor.run { store.messages.map(\.id) }
        XCTAssertEqual(__p3d24, ["pending-1"])
        let __p3d25 = await MainActor.run { store.failedIDs.contains("pending-1") }
        XCTAssertTrue(__p3d25,
                      "retry metadata survives the switch")
    }

    func testParkedPendingNeverCrossesAccountOrChat() async {
        let store = await MainActor.run { ConversationStore() }
        await MainActor.run {
            store.accountID = "A"
            store.attachLiveForTesting(
                chatID: "19:a@thread.v2",
                messages: [ChatMessage(
                    id: "pending-1", sender: "Me", timestamp: "t",
                    content: "unsent", isOwn: true,
                    clientMessageID: "cmid-1")],
                ownName: "Me", ownID: "u-me")
            store.noteSendFailed(id: "pending-1")
            store.close()
            store.accountID = "B"
            store.open(chatID: "19:a@thread.v2")
        }
        let __p3d26 = await MainActor.run { store.messages.isEmpty }
        XCTAssertTrue(__p3d26,
                      "another account must never see the parked row")
        await MainActor.run {
            store.accountID = "A"
            store.open(chatID: "19:other@thread.v2")
        }
        let __p3d27 = await MainActor.run { store.messages.isEmpty }
        XCTAssertTrue(__p3d27,
                      "another chat must never see the parked row")
    }

    func testOpenNewChatRejectsPartialSet() async {
        let app = AppState(args: ["--demo"])
        let ok = TeamMember(id: "p-1", displayName: "Ava Stone", userId: "u-ava")
        let noRef = TeamMember(id: "p-2", displayName: "No Ref")
        let done = await app.openNewChat(people: [ok, noRef], topic: nil)
        XCTAssertNil(done, "a partial set is rejected, not downgraded to a 1:1")
        XCTAssertNotNil(app.newChatError)
    }
}
