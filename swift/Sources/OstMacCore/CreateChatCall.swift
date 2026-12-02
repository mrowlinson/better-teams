// CreateChatCall.swift — core-c: create-chat-then-call. New Call can pick
// people who have no chat thread yet: resolve (or create) the 1:1 / group
// chat for them, then dial it (`AppState.startCall(with:)`). The resolver
// is pure over injected creators so tests need no FFI or network.
import Foundation

/// The chat a call is placed on, plus its display name for the call UI.
public struct CallTarget: Equatable, Sendable {
    public let threadID: String
    public let name: String

    public init(threadID: String, name: String) {
        self.threadID = threadID
        self.name = name
    }
}

public enum CallTargetResolver {
    /// Sync creators (run off-main). 1:1 = Graph `POST /chats` oneOnOne,
    /// which returns the existing chat when there is one; group = Graph
    /// `POST /chats` group (Graph has no find-existing-group lookup, so a
    /// group call always starts a new group chat, as Teams does for an
    /// untitled multi-person call from New Call).
    public typealias OneToOneCreator = @Sendable (String) throws -> ChatCreateResponse
    public typealias GroupCreator = @Sendable ([String]) throws -> ChatCreateResponse

    public enum Failure: Error, Equatable {
        /// None of the people has a usable user ref (AAD id / email).
        case noOne
        /// The chat create failed; the core detail.
        case create(String)
    }

    /// Resolve the call target for `people`, reporting anyone picked
    /// without a usable ref: callers reject (or disclose) the partial
    /// set instead of silently downgrading a multi-person pick to a 1:1.
    public static func resolveReporting(
        people: [TeamMember], demo: Bool,
        oneToOne: @escaping OneToOneCreator = { try RustCore.chatCreateOneToOne(user: $0) },
        group: @escaping GroupCreator = { try RustCore.chatCreateGroup(users: $0, topic: nil) }
    ) async throws -> (target: CallTarget, dropped: [TeamMember]) {
        let refs = GroupChat.userRefs(for: people)
        guard !refs.isEmpty else { throw Failure.noOne }
        let named = people.filter { PersonChat.userRef(for: $0) != nil }
        let dropped = people.filter { PersonChat.userRef(for: $0) == nil }
        if refs.count == 1, let person = named.first {
            let name = person.displayName
            if demo { return (CallTarget(threadID: PersonChat.demoChatID(for: person), name: name), dropped) }
            let ref = refs[0]
            do {
                let created = try await Task.blocking { try oneToOne(ref) }.value
                return (CallTarget(threadID: created.chat.chatId, name: name), dropped)
            } catch {
                throw Failure.create(String(describing: error))
            }
        }
        let name = GroupChat.defaultName(for: named)
        if demo { return (CallTarget(threadID: GroupChat.demoChatID(refs: refs, topic: nil), name: name), dropped) }
        do {
            let created = try await Task.blocking { try group(refs) }.value
            let chatName = created.chat.name.isEmpty ? name : created.chat.name
            return (CallTarget(threadID: created.chat.chatId, name: chatName), dropped)
        } catch {
            throw Failure.create(String(describing: error))
        }
    }

    /// Resolve the call target for `people`: one ref → the 1:1, two or
    /// more → a group chat. Demo resolves the in-memory ids the chat
    /// paths use (`PersonChat` / `GroupChat.demoChatID`), no creators.
    /// (Partial sets are reported by `resolveReporting`; this overload
    /// keeps the historical silent behavior for existing callers.)
    public static func resolve(
        people: [TeamMember], demo: Bool,
        oneToOne: @escaping OneToOneCreator = { try RustCore.chatCreateOneToOne(user: $0) },
        group: @escaping GroupCreator = { try RustCore.chatCreateGroup(users: $0, topic: nil) }
    ) async throws -> CallTarget {
        try await resolveReporting(people: people, demo: demo, oneToOne: oneToOne, group: group).target
    }
}
