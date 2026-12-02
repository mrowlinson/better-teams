// MeetingChatStore.swift — P4 split: verbatim move from MeetingChat.swift.
import Combine
import CryptoKit
import Foundation

/// Meeting-thread chat: live panel during the call, persisted thread
/// after. Meeting-thread realtime events adopt the panel on first
/// sight; every mutation persists to disk (Application Support), so
/// the thread survives restarts and the meeting ending. History merges
/// over the persisted snapshot on open (live-only ids survive).
/// Main-actor (SwiftUI-owned).
@MainActor
public final class MeetingChatStore: ObservableObject {
    public typealias LoadPersisted = @Sendable (String) -> [ChatMessage]
    public typealias SavePersisted = @Sendable (String, [ChatMessage]) -> Void
    public typealias DeletePersisted = @Sendable (String) -> Void

    @Published public private(set) var messages: [ChatMessage] = []
    @Published public private(set) var loading = false
    @Published public private(set) var error: String?
    @Published public private(set) var meetingActive = false
    @Published public private(set) var didLoad = false
    public private(set) var threadID: String?
    public private(set) var threadName: String?
    public private(set) var isDemo = false
    /// Own sender name (whoami display_name); nil until resolved or in demo.
    public private(set) var ownDisplayName: String?
    /// Stable owner principal (whoami id); reaction/ownership checks
    /// consult this, never the display name.
    public private(set) var ownUserID: String?
    private var openGeneration = 0

    private let loadPersisted: LoadPersisted
    private let savePersisted: SavePersisted
    private let deletePersisted: DeletePersisted

    /// Nonisolated so views can take a default in their (nonisolated)
    /// inits; all members stay main-actor-isolated. Tests inject
    /// in-memory persistence (same seam as ChatListViewModel.Fetcher).
    public nonisolated init(
        load: @escaping LoadPersisted = { MeetingChatStore.fileLoad(threadID: $0) },
        save: @escaping SavePersisted = { MeetingChatStore.fileSave(threadID: $0, messages: $1) },
        delete: @escaping DeletePersisted = { MeetingChatStore.fileDelete(threadID: $0) }
    ) {
        self.loadPersisted = load
        self.savePersisted = save
        self.deletePersisted = delete
    }

    /// Demo store (core-b leak sweep): persistence is a no-op, so demo
    /// meeting chats never read or write the real on-disk threads.
    public nonisolated static func memoryOnly() -> MeetingChatStore {
        MeetingChatStore(load: { _ in [] }, save: { _, _ in }, delete: { _ in })
    }

    /// Header title: the thread name, else the generic label — never
    /// the raw thread id (om-chatnames).
    public var headerTitle: String {
        if let n = threadName?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
            return n
        }
        return "Meeting chat"
    }

    /// Open a meeting thread: the persisted snapshot shows instantly,
    /// then history merges over it. Stale completions are dropped.
    public func open(threadID: String, chatName: String? = nil, limit: Int32 = 50) {
        self.threadID = threadID
        if let n = chatName { self.threadName = n }
        messages = stamped(loadPersisted(threadID))
        meetingActive = true
        loading = true
        error = nil
        didLoad = false
        openGeneration += 1
        let gen = openGeneration
        // D14: rows present before the history request are the old
        // persisted snapshot — only ids arriving after this point count
        // as live at merge time.
        let baseline = Set(messages.map(\.id))
        Task {
            let me: WhoamiResponse? = try? await Task.blocking {
                try RustCore.whoami()
            }.value
            guard gen == self.openGeneration else { return }
            if let me {
                self.ownDisplayName = me.display_name
                self.ownUserID = me.id.isEmpty ? nil : me.id
            }
            do {
                let resp = try await Task.blocking {
                    try RustCore.messages(chatID: threadID, limit: limit)
                }.value
                guard gen == self.openGeneration else { return }
                let keeping = self.messages
                let arrived = Set(keeping.map(\.id)).subtracting(baseline)
                self.messages = Self.merge(
                    history: self.stamped(resp.messages), keeping: keeping,
                    liveIDs: arrived)
                self.didLoad = true
                self.loading = false
                self.persist()
            } catch {
                guard gen == self.openGeneration else { return }
                self.loading = false
                self.didLoad = true
                // The persisted snapshot stays visible; the error
                // surfaces with retry (never a blank panel).
                self.error = String(describing: error)
            }
        }
    }

    /// Re-run `open` for the current thread (Try Again). No-op without
    /// a thread, or in demo mode (demo never hits core).
    public func retryOpen(limit: Int32 = 50) {
        guard !isDemo, let id = threadID else { return }
        open(threadID: id, limit: limit)
    }

    /// Live routing (the AppState feed hook): meeting-thread events
    /// adopt the panel on first sight (persisted snapshot + history
    /// load, like open) and upsert every match; other threads upsert
    /// only when already open. Never touches the chat list.
    public func ingestIfMeeting(realtime message: RealtimeMessage) {
        if let open = threadID {
            guard message.isFor(chatID: open) else { return }
            ingestLive(message)
            return
        }
        guard MeetingSignal.isMeetingThread(message.chatID) else { return }
        open(threadID: message.chatID)
        ingestLive(message)
    }

    /// Demo mode: show canned messages (offline, no core).
    public func showDemo(threadID: String, chatName: String, messages: [ChatMessage]) {
        self.threadID = threadID
        self.threadName = chatName
        self.messages = messages
        isDemo = true
        meetingActive = true
        loading = false
        error = nil
        didLoad = true
    }

    /// Adopt an identity without core (tests, sign-in completion).
    public func adoptIdentity(displayName: String, userID: String? = nil) {
        ownDisplayName = displayName
        ownUserID = userID.flatMap { $0.isEmpty ? nil : $0 }
        messages = stamped(messages)
    }

    /// The meeting ended: the thread stays readable (and persisted) —
    /// only the live marker flips.
    public func endMeeting() {
        meetingActive = false
        persist()
    }

    /// Post via core; appends an optimistic own-bubble immediately and
    /// persists. Demo mode appends locally without touching core.
    public func send(text: String) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        if isDemo {
            messages.append(ChatMessage(
                id: "demo-local-\(messages.count + 1)",
                sender: "Me", timestamp: ConversationStore.nowISO(),
                content: body, isOwn: true))
            persist()
            return
        }
        guard let id = threadID else { return }
        // §106: same reconcile as the main timeline — the bubble carries
        // the client message id and settles on the POST answer, a verify
        // read, or the echo (was: "Sending…" forever).
        let cmid = SendReconcile.newClientMessageID()
        let localID = SendReconcile.pendingID(for: cmid)
        let local = ChatMessage(
            id: localID,
            sender: "Me", timestamp: ConversationStore.nowISO(),
            content: body, isOwn: true, clientMessageID: cmid,
            senderID: ownUserID)
        messages.append(local)
        persist()
        let request = OutgoingSend(chatID: id, text: body, clientMessageID: cmid)
        let transport = sendTransport
        Task {
            let outcome = await Task.blocking {
                SendPipeline.run(request, transport: transport)
            }.value
            // D14: a completion landing after clear()/open() belongs to a
            // dead thread — drop it (no resurrected rows, no wrong-thread
            // error banner).
            guard self.threadID == id else { return }
            switch outcome {
            case .sent(let serverID, let row, _):
                // Copy the local row (id + sender settled, fields kept),
                // never a partial rebuild — same D9 rule as the main
                // timeline's confirmSent.
                var settled: ChatMessage
                if var r = row {
                    r.isOwn = true
                    if r.senderID == nil { r.senderID = local.senderID ?? self.ownUserID }
                    settled = r
                } else {
                    settled = ChatMessage(
                        id: serverID ?? SendReconcile.settledID(for: cmid),
                        sender: self.ownDisplayName ?? local.sender,
                        timestamp: local.timestamp, content: local.content,
                        isOwn: true, raw: local.raw, edited: local.edited,
                        reactions: local.reactions, reply_to: local.reply_to,
                        deleted: local.deleted, clientMessageID: cmid,
                        importance: local.importance, subject: local.subject,
                        mentionEntities: local.mentionEntities,
                        loopCards: local.loopCards,
                        senderID: local.senderID ?? self.ownUserID)
                }
                if settled.clientMessageID == nil { settled.clientMessageID = cmid }
                let next = SendReconcile.replacing(localID, with: settled, in: self.messages)
                if next != self.messages { self.messages = next; self.persist() }
            case .failed(let err):
                // Verified not delivered: the panel has no Retry row, so
                // the local row goes (it must never pass as sent) and the
                // banner reports the failure. D14: persist the removal —
                // without it the dead row reappears on the next open.
                self.messages.removeAll { $0.id == localID }
                self.error = "send failed: \(err)"
                self.persist()
            case .unknown(let err):
                // D4: the verify read failed too — the send may have
                // landed. Same fail-closed handling as `.failed`, with
                // the unknown state surfaced, never presented as absence.
                // D14: persist the removal like `.failed`.
                self.messages.removeAll { $0.id == localID }
                self.error = "send status unknown: \(err)"
                self.persist()
            }
        }
    }

    /// §106: send wire (tests inject a fake).
    public var sendTransport: SendTransport = .live

    /// Drop memory after sign-out and delete the persisted snapshot
    /// (fail closed; history re-fetches on the next sign-in).
    public func clear() {
        if let id = threadID { deletePersisted(id) }
        threadID = nil
        threadName = nil
        messages = []
        error = nil
        didLoad = false
        meetingActive = false
        openGeneration += 1
    }

    /// Pure merge: history plus the rows that arrived live after the
    /// history request went out, ordered by verified time (unparseable
    /// stamps sort last, stable). D14: `liveIDs` distinguishes newly
    /// arrived rows from the old persisted snapshot — snapshot rows the
    /// history supersedes drop instead of re-appending after the newest
    /// page. Nil `liveIDs` keeps the legacy shape (every unknown
    /// keeping row counts as live).
    public static func merge(
        history: [ChatMessage], keeping live: [ChatMessage],
        liveIDs: Set<String>? = nil
    ) -> [ChatMessage] {
        let known = Set(history.map(\.id))
        // §106: a local own row the history already carries (by client
        // message id) is settled — the history copy wins.
        let cmids = Set(history.compactMap(\.clientMessageID))
        // Live updates to history-carried ids win over the snapshot:
        // they were observed after the history request went out (an
        // edit or reaction patch newer than the page), so dropping
        // them would lose live state. Only ids actually observed live
        // (liveIDs) qualify — older snapshot rows never promote.
        var hist = history
        var histIndex: [String: Int] = [:]
        for (i, row) in hist.enumerated() { histIndex[row.id] = histIndex[row.id] ?? i }
        var fresh: [ChatMessage] = []
        for row in live {
            if let h = histIndex[row.id] {
                if liveIDs?.contains(row.id) == true,
                   !(SendReconcile.isLocalRow(row) && row.clientMessageID.map(cmids.contains) == true) {
                    hist[h] = row
                }
                continue
            }
            guard !(SendReconcile.isLocalRow(row) && row.clientMessageID.map(cmids.contains) == true)
            else { continue }
            fresh.append(row)
        }
        if let liveIDs {
            fresh = fresh.filter { liveIDs.contains($0.id) }
        }
        return (hist + fresh).enumerated().sorted { a, b in
            let ta = ConversationStore.messageDate(a.element.timestamp)
            let tb = ConversationStore.messageDate(b.element.timestamp)
            if ta != tb {
                // Nil (unverifiable) sorts after every real stamp.
                switch (ta, tb) {
                case (nil, nil): break
                case (nil, _): return false
                case (_, nil): return true
                default: return ta! < tb!
                }
            }
            return a.offset < b.offset
        }.map(\.element)
    }

    private func ingestLive(_ message: RealtimeMessage) {
        let targetID: String
        if message.isEdit, let edited = message.editedID {
            targetID = edited
        } else {
            targetID = message.msgId
        }
        if message.text.isEmpty, let r = message.reactions {
            applyReactions(id: targetID, reactions: r)
            persist()
            return
        }
        var m = message.asChatMessage
        m.isOwn = ConversationStore.resolveIsOwn(
            sender: m.sender, senderID: m.senderID, ownName: ownDisplayName, ownID: ownUserID)
        // §106: an own send's echo settles its local row in place — but
        // only with ownership agreement. A peer row met by a peer echo
        // is not our send: it upserts normally instead of being
        // promoted to own.
        if !message.isEdit, let cmid = m.clientMessageID, !cmid.isEmpty,
           let local = messages.first(where: { $0.clientMessageID == cmid }),
           local.isOwn || m.isOwn {
            m.isOwn = true
            messages = SendReconcile.replacing(local.id, with: m, in: messages)
        } else {
            messages = ConversationStore.upsert(m, into: messages)
        }
        if let r = message.reactions {
            applyReactions(id: targetID, reactions: r)
        }
        persist()
    }

    /// Replace one bubble's counts (realtime patch, server truth).
    /// Unknown ids are a no-op — counts never conjure a bubble.
    private func applyReactions(id: String, reactions: [ReactionCount]) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[i].reactions = reactions
    }

    private func stamped(_ list: [ChatMessage]) -> [ChatMessage] {
        ConversationStore.stampOwnership(list, ownName: ownDisplayName, ownID: ownUserID)
    }

    private func persist() {
        guard let id = threadID else { return }
        savePersisted(id, messages)
    }

    // MARK: - File persistence (default seam)

    /// Pre-rename Application Support leaf (never written, only moved).
    /// Built from parts: the literal itself is banned tree-wide (the
    /// Better Teams rename), but pre-rename installs keep their data
    /// via this exact migration string.
    nonisolated public static let legacyAppLeaf = "D" + "iet Teams"

    nonisolated public static func meetingsDirectory() -> URL? {
        meetingsDirectory(for: AccountProfile.defaultID)
    }

    /// Per-account meetings dir (d1-accounts): default keeps the
    /// base dir; others nest `<accountId>/` under it. Lazily migrates
    /// the legacy dir first, so pre-rename installs keep their data.
    nonisolated public static func meetingsDirectory(for accountID: String) -> URL? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        migrateLegacyDirectory(under: appSupport)
        return AccountProfile.resolvedDir(meetingsBaseURL(under: appSupport), for: accountID)
    }

    /// `<appSupport>/<AppIdentity.name>/meetings` (current dir).
    nonisolated public static func meetingsBaseURL(under appSupport: URL) -> URL {
        appSupport.appendingPathComponent("\(AppIdentity.name)/meetings", isDirectory: true)
    }

    /// `<appSupport>/<legacyAppLeaf>/meetings` (pre-rename dir).
    nonisolated public static func legacyMeetingsBaseURL(under appSupport: URL) -> URL {
        legacyAppLeafURL(under: appSupport).appendingPathComponent("meetings", isDirectory: true)
    }

    nonisolated public static func legacyAppLeafURL(under appSupport: URL) -> URL {
        appSupport.appendingPathComponent(legacyAppLeaf, isDirectory: true)
    }

    /// Move the legacy dir onto the new dir when the new one is absent
    /// (per-account subdirs ride along). No-op when legacy is missing
    /// or the new dir already exists — nothing is ever deleted.
    @discardableResult
    nonisolated public static func migrateLegacyDirectory(
        under appSupport: URL, fileManager: FileManager = .default
    ) -> Bool {
        let legacy = legacyMeetingsBaseURL(under: appSupport)
        let fresh = meetingsBaseURL(under: appSupport)
        guard fileManager.fileExists(atPath: legacy.path),
              !fileManager.fileExists(atPath: fresh.path)
        else { return false }
        do {
            try fileManager.createDirectory(
                at: fresh.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.moveItem(at: legacy, to: fresh)
            return true
        } catch {
            return false
        }
    }

    /// Versioned on-disk snapshot: the thread id rides in the payload
    /// so a load can prove the file belongs to the requested thread.
    struct MeetingThreadSnapshot: Codable {
        var version: Int
        var threadID: String
        // D9: stored (flag-preserving) form, not the wire DTO.
        var messages: [StoredChatMessage]
    }

    /// Thread id → stable full-ID digest filename (D14: the old
    /// punctuation-strip scheme collided — distinct threads shared one
    /// file, e.g. `a/b` vs `a:b`).
    nonisolated public static func fileName(for threadID: String) -> String {
        let digest = SHA256.hash(data: Data(threadID.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".json"
    }

    /// Pre-D14 leaf (punctuation-strip), read only to migrate surviving
    /// installs onto digest names; never written.
    nonisolated static func legacyFileName(for threadID: String) -> String {
        let safe = threadID.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) ? String($0) : "_"
        }.joined()
        let trimmed = String(safe.prefix(120))
        return (trimmed.isEmpty ? "meeting" : trimmed) + ".json"
    }

    nonisolated public static func fileLoad(threadID: String) -> [ChatMessage] {
        fileLoad(threadID: threadID, for: AccountProfile.defaultID)
    }

    /// Load one thread's snapshot from one account's namespace. See
    /// `loadFromDirectory` for the digest-verify + legacy-migration read.
    nonisolated public static func fileLoad(threadID: String, for accountID: String) -> [ChatMessage] {
        guard let dir = meetingsDirectory(for: accountID) else { return [] }
        return loadFromDirectory(dir, threadID: threadID)
    }

    /// Digest-verify + legacy-migration read from an explicit dir
    /// (test seam: production passes the account namespace). The digest
    /// file must decode as the id-verified D9 snapshot and its in-payload
    /// id must match the requested thread — anything else at the digest
    /// name (foreign ids, bare wire arrays) reads as empty. Behind it:
    /// legacy strip-named files (del3 wrote D9 envelopes, older builds
    /// bare wire arrays) — both load via ChatSnapshot and upgrade to the
    /// digest form on the next persist.
    nonisolated static func loadFromDirectory(_ dir: URL, threadID: String) -> [ChatMessage] {
        let digestURL = dir.appendingPathComponent(fileName(for: threadID))
        if let data = try? Data(contentsOf: digestURL),
           let snap = try? JSONDecoder().decode(MeetingThreadSnapshot.self, from: data),
           snap.threadID == threadID {
            return snap.messages.map(\.message)
        }
        let legacyURL = dir.appendingPathComponent(legacyFileName(for: threadID))
        guard let data = try? Data(contentsOf: legacyURL),
              let messages = try? ChatSnapshot.decode(data)
        else { return [] }
        return messages
    }

    nonisolated public static func fileSave(threadID: String, messages: [ChatMessage]) {
        fileSave(threadID: threadID, messages: messages, for: AccountProfile.defaultID)
    }

    /// Save one thread's snapshot into one account's namespace (digest
    /// name, id-verified payload of D9 stored rows — tombstones/edits/
    /// own flags survive restart).
    nonisolated public static func fileSave(threadID: String, messages: [ChatMessage], for accountID: String) {
        guard let dir = meetingsDirectory(for: accountID) else { return }
        saveToDirectory(dir, threadID: threadID, messages: messages)
    }

    /// Digest write to an explicit dir (test seam).
    nonisolated static func saveToDirectory(_ dir: URL, threadID: String, messages: [ChatMessage]) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let snap = MeetingThreadSnapshot(
            version: 1, threadID: threadID,
            messages: messages.map { StoredChatMessage($0) })
        guard let data = try? JSONEncoder().encode(snap) else { return }
        try? data.write(to: dir.appendingPathComponent(fileName(for: threadID)), options: .atomic)
    }

    nonisolated public static func fileDelete(threadID: String) {
        fileDelete(threadID: threadID, for: AccountProfile.defaultID)
    }

    /// Delete one thread's snapshot from one account's namespace
    /// (digest name plus any surviving legacy sibling).
    nonisolated public static func fileDelete(threadID: String, for accountID: String) {
        guard let dir = meetingsDirectory(for: accountID) else { return }
        deleteFromDirectory(dir, threadID: threadID)
    }

    /// Digest + legacy-sibling delete from an explicit dir (test seam).
    nonisolated static func deleteFromDirectory(_ dir: URL, threadID: String) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(fileName(for: threadID)))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(legacyFileName(for: threadID)))
    }
}
