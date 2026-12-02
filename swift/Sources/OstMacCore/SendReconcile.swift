// SendReconcile.swift — §106 (SENDFIX): one logical send settles its
// optimistic bubble exactly once, and a retry never blindly re-posts.
//
// Every own send carries a client message id (`clientmessageid`, the
// idempotency key). The bubble starts as `pending-<cmid>` ("Sending…")
// and settles on whichever lands first:
//   1. the POST answer (2xx + server id)            → bubble takes the id
//   2. the echo (live push or poll) carrying the cmid → bubble := server row
//   3. a failed/timed-out POST → VERIFY: newest page searched by cmid;
//      found → sent; not found in the window → Failed (Retry);
//      unreadable page → Unknown (Retry, never failed).
// A newest-page miss is not proof of nondelivery (a busy chat can move
// past the row), so Retry re-verifies first, then re-posts with the SAME
// cmid. Whether the server dedupes by that key is a backend guarantee,
// not something this layer can prove — the client side only promises no
// blind second post. A 2xx without a named id verifies once; still
// unnamed → `sent-<cmid>` (settled, reconciled by the next page/echo).
import Foundation

/// Sticker payload for one logical send (lane stickers): a local PNG
/// plus its label. The wire (AMS upload + sticker message) runs in
/// `SendTransport.live.post`; text stays the "[Sticker: label]"
/// placeholder the optimistic bubble shows.
public struct StickerSendRef: Sendable, Equatable {
    public let pngPath: String
    public let label: String

    public init(pngPath: String, label: String) {
        self.pngPath = pngPath
        self.label = label
    }
}

/// One logical send's wire request (the route is resolved by the store).
public struct OutgoingSend: Sendable, Equatable {
    public enum Route: Sendable, Equatable {
        case plain
        case reply(parentID: String, parentSender: String, parentText: String)
        case thread(rootID: String)
        /// PRAISE: a Praise card post (badge = wire token).
        case praise(badge: String, recipient: String, note: String, sender: String)
        /// LOOPBUILD: a Loop embed post (E1, cards-first).
        case loopComponent(componentURL: String, text: String)
    }

    public let chatID: String
    public let text: String
    public let route: Route
    public let clientMessageID: String
    /// COMPOSER-B: importance level (normal = legacy wire, never sent).
    public let importance: MessageImportance
    /// COMPOSER-B: announcement subject (channel posts; blank = absent).
    public let subject: String
    /// COMPOSER-B: resolved broadcast mentions (empty = none).
    public let mentions: [WireMentionRef]
    /// Stickers: local PNG + label (nil = text send).
    public let sticker: StickerSendRef?

    public init(chatID: String, text: String, route: Route = .plain, clientMessageID: String,
                importance: MessageImportance = .normal, subject: String = "",
                mentions: [WireMentionRef] = [], sticker: StickerSendRef? = nil) {
        self.chatID = chatID
        self.text = text
        self.route = route
        self.clientMessageID = clientMessageID
        self.importance = importance
        self.subject = subject
        self.mentions = mentions
        self.sticker = sticker
    }
}

/// Injectable send wire (tests fake it). Both calls block: run off-main.
public struct SendTransport: Sendable {
    /// POST once; returns the server id when the answer named it.
    public var post: @Sendable (OutgoingSend) throws -> String?
    /// Newest-page lookup by client message id (nil = not posted).
    public var find: @Sendable (_ chatID: String, _ clientMessageID: String) throws -> ChatMessage?

    public init(
        post: @escaping @Sendable (OutgoingSend) throws -> String?,
        find: @escaping @Sendable (_ chatID: String, _ clientMessageID: String) throws -> ChatMessage?
    ) {
        self.post = post
        self.find = find
    }

    /// Core-backed wire (active profile; the store wraps calls in its
    /// account hop).
    public static let live = SendTransport(
        post: { r in
            // Stickers ride AMS (upload + sticker message), not the text
            // post path; retries reuse the same client message id.
            if let s = r.sticker {
                let resp = try RustCore.stickerSend(
                    chatID: r.chatID, pngPath: s.pngPath, label: s.label,
                    clientMessageID: r.clientMessageID)
                MeetingChatUnmute.after(.send, chatID: r.chatID) // CHATSYNC3 R1
                return resp.id
            }
            // COMPOSER-B: the additive `_opts` FFI always (empty opts
            // render the legacy body bit-identical — unit-tested in ost).
            // ECHO-FIX: broadcasts ride the conversation id as entity mri
            // (channel thread id live-proven M3); caller-set mris win.
            let imp = r.importance.wireValue
            let men = WireMentionRef.json(for: r.mentions.map { $0.with(mri: r.chatID) })
            switch r.route {
            case .plain:
                let id = try RustCore.sendIdemOpts(
                    chatID: r.chatID, text: r.text, clientMessageID: r.clientMessageID,
                    importance: imp, subject: r.subject, mentionsJSON: men).id
                MeetingChatUnmute.after(.send, chatID: r.chatID) // CHATSYNC3 R1
                return id
            case .reply(let pid, let sender, let ptext):
                let id = try RustCore.replyIdemOpts(
                    chatID: r.chatID, parentID: pid, parentSender: sender, parentText: ptext,
                    text: r.text, clientMessageID: r.clientMessageID,
                    importance: imp, subject: r.subject, mentionsJSON: men).id
                MeetingChatUnmute.after(.send, chatID: r.chatID) // CHATSYNC3 R1
                return id
            case .thread(let root):
                return try RustCore.threadReplyIdemOpts(
                    channelID: r.chatID, rootID: root, text: r.text,
                    clientMessageID: r.clientMessageID,
                    importance: imp, subject: r.subject, mentionsJSON: men).id
            case .praise(let badge, let recipient, let note, let sender):
                let id = try RustCore.sendPraiseIdem(
                    chatID: r.chatID, badge: badge, recipient: recipient, note: note,
                    sender: sender, clientMessageID: r.clientMessageID).id
                MeetingChatUnmute.after(.send, chatID: r.chatID) // CHATSYNC3 R1
                return id
            case .loopComponent(let componentURL, let text):
                let id = try RustCore.sendLoopIdem(
                    chatID: r.chatID, componentURL: componentURL, text: text,
                    clientMessageID: r.clientMessageID).id
                MeetingChatUnmute.after(.send, chatID: r.chatID) // CHATSYNC3 R1
                return id
            }
        },
        find: { chat, cmid in
            let r = try RustCore.findClientMessage(chatID: chat, clientMessageID: cmid)
            guard r.found else { return nil }
            // found:true with no message is malformed, not a miss — a
            // silent nil here would read as verified absence and fail a
            // send that may have landed. Throw so the caller reports
            // unknown instead.
            guard let row = r.message else {
                throw CoreCallError.unknown("verify found no message", clientMessageID: cmid)
            }
            return row
        })

    /// Diagnostics shim (`--send-timeout-shim`): the first post really
    /// goes out, then reports a timeout as if the answer was lost — the
    /// verify path must settle it without a second post.
    public func losingFirstAnswer() -> SendTransport {
        let armed = ShimLatch()
        let base = self
        return SendTransport(
            post: { r in
                let id = try base.post(r)
                if armed.fire() { throw URLError(.timedOut) }
                return id
            },
            find: base.find)
    }
}

/// One-shot latch (thread-safe) for the timeout shim.
final class ShimLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

/// Newest-page verify read (D4): a failed read is not proof of
/// absence — the lookup only covers the newest page and can error
/// while the send landed.
public enum VerifyRead: Sendable, Equatable {
    case found(ChatMessage)
    case notFoundInWindow
    case unknown(String)
}

/// How one delivery attempt settled.
public enum SendOutcome: Sendable, Equatable {
    /// Posted. `serverID` when known; `row` when a verify read it back.
    case sent(serverID: String?, row: ChatMessage?, via: Via)
    /// The verify read showed the send did not land.
    case failed(String)
    /// The verify read itself failed: the send may or may not have
    /// landed. Never re-posted blindly (a retry re-verifies first, on
    /// the same client message id, under the server idempotency key).
    case unknown(String)

    public enum Via: String, Sendable, Equatable {
        case post, verify
    }
}

public enum SendPipeline {
    /// One blocking delivery attempt (call off-main). `verifyFirst`
    /// (retries): a copy that landed late settles without re-posting.
    /// Any POST error verifies before it can count as failed.
    /// One verify read, with the miss/error distinction kept: only
    /// `.notFoundInWindow` proves absence.
    public static func verify(
        _ r: OutgoingSend, transport: SendTransport
    ) -> VerifyRead {
        do {
            guard let row = try transport.find(r.chatID, r.clientMessageID) else {
                return .notFoundInWindow
            }
            // Response invariant: the read-back row must carry the
            // logical key that was looked up. A foreign row (wrong key)
            // settles nothing — report unknown, never failed, never sent.
            guard row.clientMessageID == r.clientMessageID else {
                return .unknown("verify key mismatch")
            }
            return .found(row)
        } catch {
            return .unknown(String(describing: error))
        }
    }

    public static func run(
        _ r: OutgoingSend, transport: SendTransport, verifyFirst: Bool = false
    ) -> SendOutcome {
        if verifyFirst {
            // Retry: a copy that landed late settles without re-posting.
            // An unreadable page is not absence — report unknown rather
            // than risk a duplicate post.
            switch verify(r, transport: transport) {
            case .found(let row):
                return .sent(serverID: row.id, row: row, via: .verify)
            case .notFoundInWindow:
                break
            case .unknown(let err):
                return .unknown(err)
            }
        }
        do {
            // Response invariant: an empty answer id names nothing.
            if let id = try transport.post(r), !id.isEmpty {
                return .sent(serverID: id, row: nil, via: .post)
            }
            // 2xx without a named id: read it back once (best effort).
            // The POST succeeded, so this stays `.sent` either way.
            if case .found(let row) = verify(r, transport: transport) {
                return .sent(serverID: row.id, row: row, via: .post)
            }
            return .sent(serverID: nil, row: nil, via: .post)
        } catch {
            let postErr = String(describing: error)
            switch verify(r, transport: transport) {
            case .found(let row):
                return .sent(serverID: row.id, row: row, via: .verify)
            case .notFoundInWindow:
                return .failed(postErr)
            case .unknown:
                // The post failed AND the read failed: the send may have
                // landed. Report unknown, never failed.
                return .unknown(postErr)
            }
        }
    }
}

public enum SendReconcile {
    /// Fresh 19-digit decimal client message id (Teams' shape).
    public static func newClientMessageID() -> String {
        let hi = UInt64.random(in: 100_000_000...999_999_999)
        let lo = UInt64.random(in: 0...9_999_999_999)
        return String(hi) + String(format: "%010llu", lo)
    }

    public static func pendingID(for cmid: String) -> String { "pending-\(cmid)" }
    public static func settledID(for cmid: String) -> String { "sent-\(cmid)" }

    /// Local own-send rows the server can't have named yet.
    public static func isLocalRow(_ m: ChatMessage) -> Bool {
        m.id.hasPrefix("pending-") || m.id.hasPrefix("sent-")
    }

    /// Pure: the row `localID` becomes `server` in place (position kept,
    /// so the timeline never jumps). A row already carrying `server.id`
    /// elsewhere wins and the local row drops (no duplicate). Unknown
    /// `localID` = unchanged.
    public static func replacing(
        _ localID: String, with server: ChatMessage, in list: [ChatMessage]
    ) -> [ChatMessage] {
        guard let i = list.firstIndex(where: { $0.id == localID }) else { return list }
        var out = list
        if server.id != localID, list.contains(where: { $0.id == server.id }) {
            out.remove(at: i)
            return out
        }
        out[i] = server
        return out
    }
}

public extension SendPipeline {
    /// What one verified non-bubble send settled to: the server id when
    /// the answer named it, and always the logical (idempotency) key —
    /// a retry or a reconcile passes it back so the same logical send is
    /// never posted twice.
    struct PostReceipt: Sendable, Equatable {
        public let serverID: String?
        public let clientMessageID: String

        public init(serverID: String?, clientMessageID: String) {
            self.serverID = serverID
            self.clientMessageID = clientMessageID
        }
    }

    /// Surfaces without a bubble (quick send, contact card, notification
    /// reply, scheduled, forward): ONE idempotent post, verified on error
    /// (a post whose answer was lost counts as sent, so nobody re-sends a
    /// copy). Throws only when the verify read shows it did not land
    /// (`.failed`) or the read itself failed (`.unknown` — the send may
    /// have landed; the receipt's key lets the caller reconcile or retry
    /// the SAME logical send). Blocking: call off-main.
    /// `clientMessageID`: pass the receipt's key back on retry — a fresh
    /// key per call would defeat the server idempotency key and post a
    /// second copy. Nil mints one (first attempt). A passed-back key is
    /// a retry, so it verifies first on that same key (never a blind
    /// re-post of a send whose answer was lost).
    @discardableResult
    static func postVerified(
        chatID: String, text: String, clientMessageID: String? = nil,
        transport: SendTransport = .live
    ) throws -> PostReceipt {
        let r = OutgoingSend(
            chatID: chatID, text: text,
            clientMessageID: clientMessageID ?? SendReconcile.newClientMessageID())
        switch run(r, transport: transport, verifyFirst: clientMessageID != nil) {
        case .sent(let id, _, _):
            return PostReceipt(serverID: id, clientMessageID: r.clientMessageID)
        case .failed(let err):
            throw CoreCallError.failed(err)
        case .unknown(let err):
            throw CoreCallError.unknown(err, clientMessageID: r.clientMessageID)
        }
    }
}
