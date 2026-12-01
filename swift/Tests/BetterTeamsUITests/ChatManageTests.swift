// ChatManageTests — GAPL2 follow-ups: a cleared group name falls back to
// the other members' first names (Teams), Add People hides current
// members, and after a partial add failure only the people not added
// stay picked. The fake service stands in for the chat service (the
// ost fake-server test pins the per-user outcomes it returns).
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class ChatManageTests: XCTestCase {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [[String]] = []
        func record(_ v: [String]) { lock.lock(); list.append(v); lock.unlock() }
        var all: [[String]] { lock.lock(); defer { lock.unlock() }; return list }
    }

    func testBlankRenameTakesTheOtherMembersFirstNames() async throws {
        let (app, model, nav) = GuardSupport.demoModel()
        defer { withExtendedLifetime((model, nav)) {} }
        let chats = app.chats
        await chats.load()
        let group = try XCTUnwrap(chats.chats.first { $0.is_group })
        let r1 = await chats.renameChat(chatID: group.id, topic: "Launch Crew")
        XCTAssertTrue(r1)
        XCTAssertEqual(chats.chat(id: group.id)?.name, "Launch Crew")

        // Demo, roster not loaded: the demo roster names it, you left out.
        let r2 = await chats.renameChat(chatID: group.id, topic: "   ")
        XCTAssertTrue(r2)
        XCTAssertEqual(chats.chat(id: group.id)?.name, "Megan, Ava and Tom")

        // Live service with the open chat's roster: the name is cleared
        // on the server ("") and the row takes the members' names.
        let calls = Calls()
        chats.manage = ChatManageService(
            isDemo: false,
            rename: { id, topic in calls.record([id, topic]) },
            addMembers: { _, users, _ in users.map { ChatMemberAddResult(user: $0, ok: true) } },
            removeMember: { _, _ in })
        let r3 = await chats.renameChat(chatID: group.id, topic: "Launch Crew")
        XCTAssertTrue(r3)
        let roster = ChatRosterStore(demo: true)
        await roster.load(chatID: group.id)
        roster.applyRemoved(mri: "8:orgid:demo-u-tom")
        let r4 = await chats.renameChat(chatID: group.id, topic: "", roster: roster, ownUserID: "demo-u-me")
        XCTAssertTrue(r4)
        XCTAssertEqual(calls.all.last, [group.id, ""])
        XCTAssertEqual(chats.chat(id: group.id)?.name, "Megan and Ava")
    }

    func testAddPeopleHidesCurrentMembers() {
        let members = DemoChatRoster.members(for: DemoData.standupID)
        let directory = DemoData.peopleSearchResponse(for: "").people
        XCTAssertEqual(ChatManageRule.addable(directory, members: members).map(\.displayName),
                       ["Daniel Brooks", "Olivia Carter", "Priya Nair"])
        // MRI-only and email-only matches hide too; strangers stay.
        let byMRI = ChatMember(mri: "8:orgid:AAAA-1", userId: nil, displayName: "", email: nil)
        let byMail = ChatMember(mri: "8:orgid:bbbb-2", userId: nil, displayName: "", email: "Pat@Example.com")
        let people = [
            TeamMember(id: "aaaa-1", displayName: "Chris Hall", userId: "aaaa-1"),
            TeamMember(id: "x", displayName: "Pat Young", email: "pat@example.com"),
            TeamMember(id: "cccc-3", displayName: "Sam Reed", userId: "cccc-3"),
        ]
        XCTAssertEqual(ChatManageRule.addable(people, members: [byMRI, byMail]).map(\.displayName), ["Sam Reed"])
    }

    func testPartialAddFailureKeepsOnlyThePeopleNotAdded() async throws {
        let (app, model, nav) = GuardSupport.demoModel()
        defer { withExtendedLifetime((model, nav)) {} }
        let chats = app.chats
        await chats.load()
        let group = try XCTUnwrap(chats.chats.first { $0.is_group })
        let okID = "dddddddd-0000-0000-0000-000000000001"
        let noID = "dddddddd-0000-0000-0000-000000000002"
        let calls = Calls()
        chats.manage = ChatManageService(
            isDemo: false,
            rename: { _, _ in },
            addMembers: { _, users, _ in
                calls.record(users)
                return users.map { ChatMemberAddResult(user: $0, ok: $0 != noID, error: $0 == noID ? "403" : nil) }
            },
            removeMember: { _, _ in })
        let chosen = [
            TeamMember(id: okID, displayName: "Chris Hall", userId: okID),
            TeamMember(id: noID, displayName: "Sam Reed", userId: noID),
        ]
        let failed = await chats.addPeople(chatID: group.id, people: chosen, history: .all, roster: nil)
        XCTAssertEqual(failed, [noID])
        XCTAssertEqual(chats.manageError, "Couldn't add 1 person to the chat.")
        let retry = ChatManageRule.notAdded(chosen, failed: failed)
        XCTAssertEqual(retry.map(\.displayName), ["Sam Reed"])

        let again = await chats.addPeople(chatID: group.id, people: retry, history: .all, roster: nil)
        XCTAssertEqual(again, [noID])
        XCTAssertEqual(calls.all, [[okID, noID], [noID]], "the retry sends only the person not added")
    }

    // MARK: - F1 review fixes (row 220, synthetic)

    /// (a) Unknown refs reconcile loudly: a service that answers nothing
    /// (or answers one ref) fails every unanswered ref with a surfaced
    /// unknown count — never a silent empty (false-success) list.
    func testAddPeopleReconcilesUnknownRefsLoudly() async throws {
        let (app, model, nav) = GuardSupport.demoModel()
        defer { withExtendedLifetime((model, nav)) {} }
        let chats = app.chats
        await chats.load()
        let group = try XCTUnwrap(chats.chats.first { $0.is_group })
        let okID = "dddddddd-0000-0000-0000-000000000001"
        let noID = "dddddddd-0000-0000-0000-000000000002"
        let chosen = [
            TeamMember(id: okID, displayName: "Chris Hall", userId: okID),
            TeamMember(id: noID, displayName: "Sam Reed", userId: noID),
        ]
        // Answers nothing: every requested ref fails, count surfaced.
        chats.manage = ChatManageService(
            isDemo: false,
            rename: { _, _ in },
            addMembers: { _, _, _ in [] },
            removeMember: { _, _ in })
        let failed = await chats.addPeople(chatID: group.id, people: chosen, history: .all, roster: nil)
        XCTAssertEqual(failed, [okID, noID])
        XCTAssertTrue(chats.manageError?.contains("no result") ?? false,
                      "unknown count surfaced, got: \(chats.manageError ?? "nil")")
        // Answers one ref: the unanswered ref still fails loudly.
        chats.manage = ChatManageService(
            isDemo: false,
            rename: { _, _ in },
            addMembers: { _, users, _ in users.prefix(1).map { ChatMemberAddResult(user: $0, ok: true) } },
            removeMember: { _, _ in })
        let partial = await chats.addPeople(chatID: group.id, people: chosen, history: .all, roster: nil)
        XCTAssertEqual(partial, [noID])
        XCTAssertTrue(chats.manageError?.contains("no result") ?? false,
                      "unknown count surfaced, got: \(chats.manageError ?? "nil")")
    }

    /// Async gate for the stale-load tests: the fetcher spins on
    /// threads (never the main actor), the test polls with `await`
    /// (never blocking the main thread — blocking it would starve the
    /// MainActor-isolated store under test).
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var v = false
        func open() { lock.lock(); v = true; lock.unlock() }
        var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return v }
    }

    /// (b) A stale load cannot clobber a newer add: the load started
    /// first, the add lands mid-flight, the load's completion drops.
    func testStaleLoadCannotClobberNewerAdd() async {
        let entered = Gate()
        let release = Gate()
        let old = ChatMember(mri: "8:orgid:old", userId: "old", displayName: "Old")
        let store = ChatRosterStore(demo: false, fetcher: { id in
            entered.open()
            while !release.isOpen { Thread.sleep(forTimeInterval: 0.005) }
            return ChatMembersResponse(ok: true, chatId: id, source: "graph", members: [old])
        })
        let pending = Task { await store.load(chatID: "c1") }
        for _ in 0..<10_000 {
            if entered.isOpen { break }
            await Task.yield()
        }
        XCTAssertTrue(entered.isOpen, "fetcher never started")
        let fresh = ChatMember(mri: "8:orgid:new", userId: "new", displayName: "New")
        store.applyAdded([fresh])
        store.applyRemoved(mri: "8:orgid:gone")
        release.open()
        await pending.value
        XCTAssertTrue(store.members.contains(fresh), "stale load clobbered the newer add")
        XCTAssertFalse(store.members.contains(old))
    }

    /// (b) Same guard on the channel roster: a slow load in flight while
    /// an add lands keeps the added row.
    func testChannelStaleLoadCannotClobberNewerAdd() async {
        let entered = Gate()
        let release = Gate()
        let r = ChannelMembersViewModel(
            teamID: "t", channelID: "c",
            listFetcher: { _, _ in
                entered.open()
                while !release.isOpen { Thread.sleep(forTimeInterval: 0.005) }
                return ChannelMembersResponse(ok: true, members: [])
            },
            addFetcher: { _, _, user, _ in
                ChannelMemberAddResponse(
                    ok: true, member: ChannelMember(id: "m-new", displayName: user))
            })
        let pending = Task { await r.load() }
        for _ in 0..<10_000 {
            if entered.isOpen { break }
            await Task.yield()
        }
        XCTAssertTrue(entered.isOpen, "fetcher never started")
        await r.add(user: "new@x.com", owner: false)
        release.open()
        await pending.value
        XCTAssertEqual(r.members.map(\.id), ["m-new"])
    }

    /// (c) A demo roster past the presence cap stays off-network:
    /// canned presence is adopted, the user fetcher never fires.
    func testDemoLargeRosterStaysOffNetwork() async {
        let store = ChatRosterStore(demo: true)
        await store.load(chatID: DemoData.standupID)
        store.applyAdded((0..<25).map {
            ChatMember(mri: "8:orgid:demo-u-x\($0)", userId: "demo-u-x\($0)",
                       displayName: "Extra \($0)")
        })
        XCTAssertGreaterThan(store.members.count, ChatRosterStore.presenceCap)
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func bump() { lock.lock(); n += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return n }
        }
        let calls = Counter()
        let presence = PresenceStore(
            ownFetcher: { throw CoreCallError.failed("off-network") },
            setFetcher: { _ in throw CoreCallError.failed("off-network") },
            userFetcher: { _ in calls.bump(); throw CoreCallError.failed("off-network") },
            resolveFetcher: { _ in throw CoreCallError.failed("off-network") })
        await store.refreshMemberPresence(into: presence)
        XCTAssertEqual(calls.count, 0, "demo presence must not hit the network")
    }

    /// (d) Stable blocking ids: the same mate in a new thread is blocked
    /// by mate id; a namesake (same name, other id) in a second thread
    /// is not. Legacy entries (no stored id) still match by name in
    /// known 1:1 threads, never in group/unknown ones.
    func testNamesakeInSecondThreadNotBlocked() {
        let store = BlockedStore(defaults: nil)
        store.block(chatID: "thread-a", name: "Sam Reed", mateID: "aad-sam-1")
        XCTAssertTrue(store.isBlocked(chatID: "thread-a"))
        XCTAssertTrue(store.isBlocked(chatID: "thread-b", senderName: "Sam Reed",
                                      senderID: "aad-sam-1", isGroup: false),
                      "same mate, new thread: blocked by id")
        XCTAssertFalse(store.isBlocked(chatID: "thread-c", senderName: "Sam Reed",
                                       senderID: "aad-namesake-9", isGroup: false),
                       "namesake must not be blocked by name")
        let legacy = BlockedStore(defaults: nil)
        legacy.block(chatID: "thread-old", name: "Ava Lindqvist")
        XCTAssertTrue(legacy.isBlocked(chatID: "thread-new", senderName: "Ava Lindqvist",
                                       isGroup: false))
        XCTAssertTrue(legacy.isBlocked(chatID: "thread-new", senderName: "Ava Lindqvist",
                                       senderID: nil, isGroup: false),
                      "old cores omit sender ids: legacy name rule still applies")
        XCTAssertFalse(legacy.isBlocked(chatID: "thread-new", senderName: "Ava Lindqvist",
                                        isGroup: true),
                        "group/unknown threads are id-only")
    }
}
