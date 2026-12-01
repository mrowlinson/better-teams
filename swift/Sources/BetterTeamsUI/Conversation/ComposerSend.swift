// ComposerSend.swift — the composer's claimed send request (message §5
// row 3): every user-input path (Send button, Return, ⌘Return, the Send
// Now menu item) funnels through `Composer.submit`, which builds one
// immutable request and claims it. Text and staged files send together:
// the upload finishes before the text posts, so there are no split
// outcomes to reconcile — and the draft/options clear only after the
// send is accepted, never before.
import Foundation
import OstMacCore
import SwiftUI

/// One claimed composer send: owner, target, reply, options and the
/// staged attachment IDs, all frozen at claim time (message §5 row 3).
/// The request is a value: later composer edits cannot mutate it.
struct ComposerSendRequest: Equatable, Sendable {
    /// The window's account key at claim time. The send aborts if the
    /// window has since rebound to another account.
    var accountKey: String
    /// The conversation the composer showed at claim time. The send
    /// aborts if the conversation store has since opened another chat.
    var chatID: String
    var body: String
    var importance: MessageImportance
    var subject: String
    var mentions: [WireMentionRef]
    /// The armed reply at claim time (nil = top-level post).
    var reply: ChatMessage?
    /// Staged attachment IDs at claim time, in pick order.
    var attachmentIDs: [String]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.accountKey == rhs.accountKey
            && lhs.chatID == rhs.chatID
            && lhs.body == rhs.body
            && lhs.importance == rhs.importance
            && lhs.subject == rhs.subject
            && lhs.reply?.id == rhs.reply?.id
            && lhs.attachmentIDs == rhs.attachmentIDs
    }
}

/// Send-eligibility for every composer input path (message §5 row 3).
/// Pure so tests pin it: while an upload or a claimed send is in flight
/// nothing else may start — keyboard submit included, which the old
/// `canSend` never gated.
enum ComposerSendPolicy {
    static func canSend(
        hasBody: Bool, hasStaged: Bool, editing: Bool, uploading: Bool, sendClaimed: Bool
    ) -> Bool {
        guard !uploading, !sendClaimed else { return false }
        if editing { return hasBody }
        return hasBody || hasStaged
    }
}
