// ScheduledSend.swift — d2-send lane: client-side scheduled send.
//
// No server scheduled-send API exists, so the queue lives in the app:
// items fire while the app is running (honest UI copy says so) and
// past-due items (app asleep/quit) fire oldest-first on the next
// launch/tick. NO new FFI: firing posts through the existing send path
// (the app supplies the sender; tests and demo inject one that never
// touches core).
//
// Single-fire: `claimDue` removes due items from the in-memory queue
// AND persists BEFORE the sender runs (claim-then-send), so
// overlapping ticks can never double-send: each item fires at most
// once. Persistence: a JSON file beside rules.json
// (loadBestEffort: corrupt file yields an empty queue, never a crash).
import Combine
import Foundation

/// Delivery state of one outbox item (D2: durable account-scoped outbox).
/// Acknowledged items are removed; nothing else leaves the queue.
public enum ScheduledDeliveryState: String, Codable, Sendable {
    /// Waiting for its fire time.
    case queued
    /// Claimed by a delivery pass and persisted before dispatch; a crash
    /// here retries with verify-first instead of losing or doubling.
    case attempting
    /// A delivery attempt failed (or came back unknown) and is parked for
    /// the user: never auto-fired, cancellable from Settings/queue UI.
    case needsAttention
}

/// One queued send: text-only v1 (attachments + schedule is a composer
/// error, never a silent drop). D2: account-bound (owner profile id),
/// with a stable client message id persisted at enqueue (the dispatch
/// idempotency key) and a durable delivery state.
public struct ScheduledItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var chatID: String
    public var chatName: String
    public var text: String
    public var fireAt: Date
    public var createdAt: Date
    /// Owner profile id (nil = legacy item with no known owner: never
    /// auto-fired, quarantined on load).
    public var accountID: String?
    /// Stable idempotency key, stamped at enqueue and persisted before
    /// the first dispatch; every attempt (and every relaunch retry)
    /// reuses it, so a post whose answer was lost is never doubled.
    public var clientMessageID: String
    public var state: ScheduledDeliveryState
    public var attempts: Int
    public var lastError: String?

    public init(
        id: String = UUID().uuidString,
        chatID: String, chatName: String = "",
        text: String, fireAt: Date, createdAt: Date = Date(),
        accountID: String? = nil,
        clientMessageID: String = SendReconcile.newClientMessageID(),
        state: ScheduledDeliveryState = .queued,
        attempts: Int = 0, lastError: String? = nil
    ) {
        self.id = id
        self.chatID = chatID
        self.chatName = chatName
        self.text = text
        self.fireAt = fireAt
        self.createdAt = createdAt
        self.accountID = accountID
        self.clientMessageID = clientMessageID
        self.state = state
        self.attempts = attempts
        self.lastError = lastError
    }

    private enum CodingKeys: String, CodingKey {
        case id, chatID, chatName, text, fireAt, createdAt
        case accountID, clientMessageID, state, attempts, lastError
    }

    /// Tolerant decode: legacy queue files (no account/client/state
    /// keys) load with the new fields defaulted (owner unknown).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        chatID = try c.decode(String.self, forKey: .chatID)
        chatName = try c.decodeIfPresent(String.self, forKey: .chatName) ?? ""
        text = try c.decode(String.self, forKey: .text)
        fireAt = try c.decode(Date.self, forKey: .fireAt)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? fireAt
        accountID = try c.decodeIfPresent(String.self, forKey: .accountID)
        clientMessageID = try c.decodeIfPresent(String.self, forKey: .clientMessageID)
            ?? SendReconcile.newClientMessageID()
        state = try c.decodeIfPresent(ScheduledDeliveryState.self, forKey: .state) ?? .queued
        attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
    }
}

/// Composer presets (pure date math — pinned by tests).
public enum ScheduledPresets {
    /// Now + 1 hour.
    nonisolated public static func inOneHour(
        now: Date = Date(), calendar: Calendar = .current
    ) -> Date {
        calendar.date(byAdding: .hour, value: 1, to: now) ?? now
    }

    /// Today 20:00 local when still ahead, else tomorrow 20:00 (always
    /// future).
    nonisolated public static func tonight8PM(
        now: Date = Date(), calendar: Calendar = .current
    ) -> Date {
        let eight = at(hour: 20, minute: 0, dayOf: now, calendar: calendar)
        if now < eight { return eight }
        return calendar.date(byAdding: .day, value: 1, to: eight) ?? eight
    }

    /// Tomorrow 09:00 local (always the next calendar day).
    nonisolated public static func tomorrow9AM(
        now: Date = Date(), calendar: Calendar = .current
    ) -> Date {
        let nine = at(hour: 9, minute: 0, dayOf: now, calendar: calendar)
        return calendar.date(byAdding: .day, value: 1, to: nine) ?? nine
    }

    /// "Today 8:00 PM" / "Tomorrow 9:00 AM" / "Sep 27, 9:00 AM".
    nonisolated public static func fireLabel(
        for date: Date, now: Date = Date(), calendar: Calendar = .current
    ) -> String {
        let time = timeLabel(for: date, calendar: calendar)
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today \(time)"
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow)
        {
            return "Tomorrow \(time)"
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.calendar = calendar
        fmt.dateFormat = "MMM d, h:mm a"
        return fmt.string(from: date)
    }

    nonisolated private static func at(
        hour: Int, minute: Int, dayOf now: Date, calendar: Calendar
    ) -> Date {
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return calendar.date(from: comps) ?? now
    }

    nonisolated private static func timeLabel(
        for date: Date, calendar: Calendar
    ) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.calendar = calendar
        fmt.dateFormat = "h:mm a"
        return fmt.string(from: date)
    }
}

/// The scheduled-send queue (D2: durable account-scoped outbox).
/// One queue file per account (`scheduled-<account>.json`); the legacy
/// shared `scheduled.json` migrates to quarantine on bind, and items
/// with no known owner live in `scheduled-quarantined.json`, never
/// auto-fired. The app ticks delivery (2s tick + launch catch-up).
@MainActor
public final class ScheduledSendStore: ObservableObject {
    /// Live queue (fire order is by `fireAt`; see `pending`). Acked
    /// items are removed; the rest carry their delivery state.
    @Published public private(set) var items: [ScheduledItem] = []
    /// Ownerless items (legacy file, or loaded without an account):
    /// set aside, never fired. Discardable from Settings.
    @Published public private(set) var quarantined: [ScheduledItem] = []

    /// Queue file path (per-account after `rebind`; tests inject temps).
    public private(set) var path: String
    /// Owner profile id this store is bound to (nil = unbound/demo).
    /// Stamped onto every enqueue; delivery fires one account only.
    public private(set) var accountID: String?

    /// Live claim tokens (in-memory only): ids claimed by a dispatch pass
    /// that has not settled yet. Separate from the persisted `.attempting`
    /// state, which is crash-recovery state: a relaunch starts with an
    /// empty set, so pre-crash `.attempting` rows are reclaimable
    /// verify-first retries, while a pass still holding the live token is
    /// never reclaimed, cancelled, or taken for edit mid-send.
    private var activeClaims: Set<String> = []

    /// Load best-effort: a missing or corrupt file yields an empty queue
    /// (same fallback shape as RulesConfig.loadBestEffort). Ownerless
    /// entries in an owned store (or in the legacy shared file) move to
    /// quarantine instead of the live queue.
    ///
    /// Main-actor init (Swift 6): View inits are main-actor, so views
    /// can still take a default; the stored state is main-actor-isolated.
    public init(path: String = ScheduledSendStore.defaultPath, accountID: String? = nil) {
        let expanded = NSString(string: path).expandingTildeInPath
        self.accountID = accountID
        // A bound store always owns its account's file (never the
        // passed/shared one): the queue is per-account on disk too.
        if let accountID {
            self.path = Self.queuePath(for: accountID, siblingOf: expanded)
            Self.migrateLegacyQueueFile(newPath: self.path, accountID: accountID)
        } else {
            self.path = expanded
        }
        let strict = accountID != nil || self.path == Self.defaultPath
        // NOTE: self.path (the account's file), not the `path`
        // parameter it was derived from.
        let (liveLoaded, _) = Self.loadLiveFile(from: self.path)
        let (quarLoaded, _) = Self.loadLiveFile(from: Self.quarantinePath(siblingOf: self.path))
        let split = Self.split(liveLoaded, strict: strict, owner: accountID, keeping: quarLoaded)
        _items = Published(initialValue: split.live)
        _quarantined = Published(initialValue: split.quarantined)
        if split.pruned {
            // Quarantined/discarded rows leave the source file: without
            // this rewrite they reload live on every launch.
            save(split.live, to: self.path)
        }
        persistQuarantine()
    }

    nonisolated public static var defaultPath: String {
        UnixConfig.defaultPath(for: "scheduled.json")
    }

    /// Per-account queue file next to `sibling` (same directory).
    /// Canonical opaque id (msg-p2a row 1): the old sanitize was
    /// many-to-one ("a/b" vs "a_b" shared one queue file across
    /// accounts) and the reserved name "quarantined" generated the
    /// shared quarantine filename itself. The digest suffix keeps every
    /// account distinct and reserved-safe.
    nonisolated public static func queuePath(for accountID: String, siblingOf sibling: String) -> String {
        let dir = (sibling as NSString).deletingLastPathComponent
        return ((dir as NSString).appendingPathComponent("scheduled-\(AccountProfile.sanitized(accountID)).json") as NSString).expandingTildeInPath
    }

    /// Shared quarantine file next to `sibling` (same directory).
    /// Ownerless by design (legacy items have no account), so one file
    /// stays correct here; per-account queues above can no longer
    /// collide with it.
    nonisolated public static func quarantinePath(siblingOf sibling: String) -> String {
        let dir = (sibling as NSString).deletingLastPathComponent
        return ((dir as NSString).appendingPathComponent("scheduled-quarantined.json") as NSString).expandingTildeInPath
    }

    /// Pre-digest queue filename token (punctuation-keep, uncapped).
    /// Read-only: resolves the legacy queue file for the one-time
    /// migration; never written.
    nonisolated static func legacyQueueToken(_ accountID: String) -> String {
        let ok = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return accountID.unicodeScalars.map { ok.contains($0) ? String($0) : "_" }.joined()
    }

    /// One-time legacy queue migration: move the legacy per-account
    /// file onto the canonical path when the canonical file is absent
    /// and the legacy one exists. Merge-free: a move, never a copy.
    nonisolated private static func migrateLegacyQueueFile(newPath: String, accountID: String) {
        let dir = (newPath as NSString).deletingLastPathComponent
        let legacy = ((dir as NSString).appendingPathComponent("scheduled-\(legacyQueueToken(accountID)).json") as NSString).expandingTildeInPath
        guard legacy != newPath,
              !FileManager.default.fileExists(atPath: newPath),
              FileManager.default.fileExists(atPath: legacy)
        else { return }
        try? FileManager.default.moveItem(atPath: legacy, toPath: newPath)
    }

    /// Bind to an account (sign-in / account switch): switch to its
    /// queue file, migrate the legacy shared file once, reload.
    public func rebind(accountID: String?) {
        guard accountID != self.accountID else { return }
        self.accountID = accountID
        // Live claims belong to passes bound to the previous owner;
        // they must not suppress the new owner's crash-retry reclaim.
        activeClaims.removeAll()
        if let accountID {
            path = Self.queuePath(for: accountID, siblingOf: path)
            Self.migrateLegacyQueueFile(newPath: path, accountID: accountID)
        } else {
            path = Self.defaultPath
        }
        drainLegacyFileIfPresent()
        let strict = accountID != nil
        let (liveLoaded, _) = Self.loadLiveFile(from: self.path)
        let (quarLoaded, _) = Self.loadLiveFile(from: Self.quarantinePath(siblingOf: self.path))
        let keeping = quarLoaded
            .filter { q in !quarantined.contains { $0.id == q.id } } + quarantined
        let split = Self.split(liveLoaded, strict: strict, owner: accountID, keeping: keeping)
        items = split.live
        quarantined = split.quarantined
        if split.pruned {
            save(items, to: path)
        }
        persistQuarantine()
    }

    /// Move the legacy shared queue (no known owner per item) into
    /// quarantine and remove the file — once. Only when this store no
    /// longer reads that path (an account is bound).
    private func drainLegacyFileIfPresent() {
        drainLegacyFile(at: Self.defaultPath)
    }

    /// Drain one legacy shared-queue file into quarantine (test seam;
    /// production passes the default path).
    func drainLegacyFile(at legacy: String) {
        guard path != legacy else { return }
        let url = URL(fileURLWithPath: legacy)
        guard let data = try? Data(contentsOf: url),
              let legacyItems = try? JSONDecoder().decode([ScheduledItem].self, from: data)
        else { return }
        // Legacy items have no known owner by definition (the old
        // shape had no account field): all quarantine, never go live.
        let known = Set(quarantined.map(\.id) + items.map(\.id))
        for item in legacyItems where !known.contains(item.id) {
            quarantined.append(item)
        }
        if save(quarantined, to: Self.quarantinePath(siblingOf: path)) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Split loaded entries when `strict` (owned store or the legacy
    /// shared file): any row not owned by `owner` — ownerless rows and
    /// rows stamped by a different account — moves to quarantine instead
    /// of the live queue. Previously quarantined entries survive
    /// (`keeping`). Duplicate ids collapse (first wins), so a doubled
    /// write can never double-fire. `pruned` is true when any loaded row
    /// did not stay live: the caller rewrites the source file so the
    /// quarantined/discarded rows do not return on the next launch.
    private static func split(
        _ loaded: [ScheduledItem], strict: Bool, owner: String?,
        keeping: [ScheduledItem] = []
    ) -> (live: [ScheduledItem], quarantined: [ScheduledItem], pruned: Bool) {
        var live: [ScheduledItem] = []
        var quar = keeping
        var pruned = false
        var seen = Set(keeping.map(\.id))
        for item in loaded {
            guard seen.insert(item.id).inserted else { pruned = true; continue }
            if strict, item.accountID != owner {
                quar.append(item)
                pruned = true
            } else {
                live.append(item)
            }
        }
        return (live, quar, pruned)
    }

    /// Drop one quarantined item (user reviewed; never sent).
    public func discardQuarantined(id: String) {
        quarantined.removeAll { $0.id == id }
        persistQuarantine()
    }

    /// Enqueue one text send. Nil (no-op) on blank text, blank chat, a
    /// non-future fire time, or a persistence failure (the item is NOT
    /// kept in memory then: disk and memory stay consistent, so a
    /// failed save can never leave a callable copy for next launch).
    /// Stamps the bound account and a stable client message id.
    @discardableResult
    public func enqueue(
        chatID: String, chatName: String = "", text: String,
        fireAt: Date, now: Date = Date()
    ) -> ScheduledItem? {
        let id = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = CodeBlocks.sendBody(for: text)
        guard !id.isEmpty, !body.isEmpty, fireAt > now else { return nil }
        let item = ScheduledItem(
            chatID: id, chatName: chatName, text: body,
            fireAt: fireAt, createdAt: now, accountID: accountID)
        guard save(items + [item], to: path) else { return nil }
        items.append(item)
        return item
    }

    /// Drop one queued item without sending. Unknown ids are a no-op.
    /// Persists immediately (a cancelled item stays cancelled). Refuses
    /// an id a dispatch pass still holds: killing a live claim would
    /// orphan the in-flight outcome (the later settle must find its row).
    public func cancel(id: String) {
        guard !activeClaims.contains(id),
              let i = items.firstIndex(where: { $0.id == id }) else { return }
        var next = items
        next.remove(at: i)
        guard save(next, to: path) else { return }
        items = next
    }

    /// Pull one queued item back for editing: removes it (persisted) and
    /// returns it so the composer can restore the text to the draft.
    /// Unknown ids yield nil, as do ids a dispatch pass still holds
    /// (editing mid-flight would double-send: the in-flight post plus
    /// the re-sent edit).
    public func takeForEdit(id: String) -> ScheduledItem? {
        guard !activeClaims.contains(id),
              let i = items.firstIndex(where: { $0.id == id }) else { return nil }
        var next = items
        let item = next.remove(at: i)
        guard save(next, to: path) else { return nil }
        items = next
        return item
    }

    /// One chat's queued items, oldest fire time first.
    public func pending(for chatID: String) -> [ScheduledItem] {
        items.filter { $0.chatID == chatID }.sorted { $0.fireAt < $1.fireAt }
    }

    /// Claim every QUEUED item due at `now` for this store's owner (and
    /// matching `matching`), oldest fire time first: marks them
    /// `.attempting` AND persists BEFORE returning, so each item fires
    /// at most once no matter how the ticks overlap, and a crash after
    /// the claim retries instead of losing the send. The app's demo mode
    /// matches the open chat only (non-open demo items wait for their
    /// chat to open instead of being claimed into the void — there is no
    /// server to hold them).
    public func claimDue(
        now: Date = Date(), matching: (ScheduledItem) -> Bool = { _ in true }
    ) -> [ScheduledItem] {
        let due = items.filter {
            $0.state == .queued && $0.accountID == accountID && $0.fireAt <= now && matching($0)
        }.sorted { $0.fireAt < $1.fireAt }
        guard !due.isEmpty else { return [] }
        let ids = Set(due.map(\.id))
        var next = items
        for i in next.indices where ids.contains(next[i].id) {
            next[i].state = .attempting
            next[i].attempts += 1
        }
        guard save(next, to: path) else { return [] }
        items = next
        activeClaims.formUnion(ids)
        // Return the marked (persisted) items, not the pre-mark snapshot.
        return next.filter { ids.contains($0.id) }.sorted { $0.fireAt < $1.fireAt }
    }

    /// Claim due items and deliver each through `sender` (tests/demo
    /// inject a recorder that never touches core): `true` acknowledges
    /// the item (removes + persists), `false` parks it for the user
    /// (`.needsAttention`, never silently retried or dropped). The old
    /// Void-sender form acked regardless of delivery; the outcome is the
    /// commit signal now. Returns the delivered items, oldest first.
    @discardableResult
    public func fireDue(
        now: Date = Date(), sender: (ScheduledItem) -> Bool
    ) -> [ScheduledItem] {
        let due = claimDue(now: now)
        for item in due {
            if sender(item) {
                acknowledge(id: item.id)
            } else {
                noteFailure(id: item.id, message: "delivery failed")
            }
        }
        return due
    }

    /// Live delivery claim: every QUEUED item due at `now` for
    /// `accountID`, plus every `.attempting` one whose pass is gone (a
    /// crash between claim and dispatch — a live pass still holding the
    /// token is never reclaimed mid-send), retried verify-first — oldest
    /// first. Marks `.attempting` and persists before returning; a
    /// persistence failure claims nothing (both sides stay queued for
    /// next tick). Never claims another account's items, paused or
    /// signed out.
    public func claimForDelivery(now: Date, accountID: String) -> [ScheduledItem] {
        let due = items.filter {
            $0.accountID == accountID
                && ($0.state == .queued
                    || ($0.state == .attempting && !activeClaims.contains($0.id)))
                && $0.fireAt <= now
        }.sorted { $0.fireAt < $1.fireAt }
        guard !due.isEmpty else { return [] }
        let ids = Set(due.map(\.id))
        var next = items
        for i in next.indices where ids.contains(next[i].id) {
            next[i].state = .attempting
            next[i].attempts += 1
        }
        guard save(next, to: path) else { return [] }
        items = next
        activeClaims.formUnion(ids)
        // Return the marked (persisted) items, not the pre-mark snapshot.
        return next.filter { ids.contains($0.id) }.sorted { $0.fireAt < $1.fireAt }
    }

    /// Claim one item by id for the owning account (the Send Now path):
    /// marks `.attempting` + persists + holds the live token, so an
    /// in-flight timer batch can neither reclaim it nor double it, and a
    /// second Send Now finds nothing. Nil for unknown, foreign-owned, or
    /// already-claimed ids.
    public func claimSingle(id: String, accountID: String) -> ScheduledItem? {
        guard let i = items.firstIndex(where: { $0.id == id }),
              items[i].accountID == accountID,
              !activeClaims.contains(id) else { return nil }
        var next = items
        next[i].state = .attempting
        next[i].attempts += 1
        guard save(next, to: path) else { return nil }
        items = next
        activeClaims.insert(id)
        return next[i]
    }

    /// Release one live claim without settling (a dispatch pass that
    /// parked before sending, or an owner-file settle done elsewhere):
    /// the item stays `.attempting` for its owner's verify-first retry.
    public func releaseClaim(id: String) {
        activeClaims.remove(id)
    }

    /// Delivery landed: remove the item (persisted). Unknown ids are a
    /// no-op (e.g. an account switch rebound the store mid-flight; the
    /// next switch-back retries verify-first and settles it there).
    public func acknowledge(id: String) {
        activeClaims.remove(id)
        guard items.contains(where: { $0.id == id }) else { return }
        let next = items.filter { $0.id != id }
        guard save(next, to: path) else { return }
        items = next
    }

    /// Delivery failed or came back unknown: park the item for the user
    /// (`.needsAttention`, persisted with the error). Never auto-fired
    /// afterwards; the user cancels or sends it manually. On a
    /// persistence failure the item stays `.attempting` (next tick
    /// retries verify-first instead of losing the outcome).
    public func noteFailure(id: String, message: String) {
        activeClaims.remove(id)
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        var next = items
        next[i].state = .needsAttention
        next[i].lastError = message
        guard save(next, to: path) else { return }
        items = next
    }

    /// Load the queue file; missing or corrupt yields [] (never throws).
    nonisolated public static func loadBestEffort(from path: String) -> [ScheduledItem] {
        loadLiveFile(from: path).items
    }

    /// Load one queue file, distinguishing the three outcomes a plain []
    /// cannot: missing (no file — a fresh queue), corrupt (undecodable
    /// bytes — moved aside to `<path>.corrupt` so the evidence survives
    /// and the next launch starts clean), and loaded. Callers must not
    /// treat corrupt like an authoritative empty: the rows are unknown,
    /// not known-absent.
    nonisolated static func loadLiveFile(from path: String) -> (items: [ScheduledItem], corrupt: Bool) {
        let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        guard let data = try? Data(contentsOf: url) else { return ([], false) }
        if let items = try? JSONDecoder().decode([ScheduledItem].self, from: data) {
            return (items, false)
        }
        // Present but undecodable (torn write, foreign bytes): preserve
        // the bytes beside the file and load empty.
        let backup = url.appendingPathExtension("corrupt")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: url, to: backup)
        return ([], true)
    }

    /// Encode `items` to `filePath` (atomic write, parents created).
    /// False on any failure: the caller must NOT commit the mutation.
    @discardableResult
    private func save(_ items: [ScheduledItem], to filePath: String) -> Bool {
        let url = URL(fileURLWithPath: filePath)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(items)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func persist() {
        save(items, to: path)
    }

    /// Persist the quarantine file (best-effort: quarantine is a safe
    /// holding area, and the legacy file is only removed after its save
    /// lands).
    @discardableResult
    private func persistQuarantine() -> Bool {
        save(quarantined, to: Self.quarantinePath(siblingOf: path))
    }
}
