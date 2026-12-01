// ReviewMisc5F3ClientTests.swift — F3 synthetic hammer for the locked
// MockTeamsClient (lives in OstMacMCP, so it cannot be covered from
// OstMacCoreTests). Exact recording counts under contention.
import XCTest

import OstMacCore
import OstMacMCP

final class ReviewMisc5F3ClientTests: XCTestCase {
    func testMockTeamsClientHammer() async {
        let client = MockTeamsClient()
        let chats = 20, messages = 20, sends = 20, reacts = 10
        let activities = 10, files = 10, presences = 10, upresences = 10
        let searches = 10, agendas = 10, teams = 10, catchups = 10
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< chats {
                group.addTask { _ = try? client.chats(limit: 5, pageToken: nil) }
            }
            for _ in 0 ..< messages {
                group.addTask { _ = try? client.messages(chatID: "nope", limit: 5, pageToken: nil) }
            }
            for i in 0 ..< sends {
                group.addTask { _ = try? client.send(chatID: "c", text: "t-\(i)") }
            }
            for _ in 0 ..< reacts {
                group.addTask { _ = try? client.react(chatID: "c", messageID: "m", emoji: "👍", remove: false) }
            }
            for _ in 0 ..< activities {
                group.addTask { _ = try? client.activity(limit: 5, mentionsOnly: false) }
            }
            for _ in 0 ..< files {
                group.addTask { _ = try? client.files(query: "q", chatID: nil, limit: 5) }
            }
            for _ in 0 ..< presences {
                group.addTask { _ = try? client.presence() }
            }
            for _ in 0 ..< upresences {
                // Unknown id throws, but the attempt is still recorded.
                group.addTask { _ = try? client.userPresence(id: "nobody") }
            }
            for _ in 0 ..< searches {
                group.addTask { _ = try? client.searchMessages(query: "q", limit: 5, from: 0) }
            }
            for _ in 0 ..< agendas {
                group.addTask { _ = try? client.agenda(limit: 5) }
            }
            for _ in 0 ..< teams {
                group.addTask { _ = try? client.teams() }
            }
            for _ in 0 ..< catchups {
                group.addTask { _ = try? client.catchUp(limit: 5) }
            }
        }
        XCTAssertEqual(client.sent.count, sends)
        XCTAssertEqual(client.reacted.count, reacts)
        XCTAssertEqual(client.seenChatPageTokens.count, chats)
        XCTAssertEqual(client.seenPageTokens.count, messages)
        XCTAssertEqual(client.seenSearchQueries.count, searches)
        XCTAssertEqual(client.seenSearchFrom.count, searches)
        XCTAssertEqual(client.seenMentionsOnly.count, activities)
        XCTAssertEqual(client.seenFileQueries.count, files)
        XCTAssertEqual(client.seenPresenceIDs.count, presences + upresences)
        XCTAssertEqual(
            client.seenLimits.count,
            chats + messages + searches + activities + agendas + files + catchups)
        // Scripted fixtures untouched by the hammer.
        XCTAssertFalse(client.chatsResponse.chats.isEmpty)
    }
}
