// AccountStore.swift — d1-accounts: multi-account list, switch, remove.
//
// One VM per account (AuthViewModel(profile:)); the core holds one
// token file per profile (config-<id>.toml, "default" = legacy
// config.toml). Only the active account streams realtime; background
// accounts serve status reads + refresh without switching.
import Combine
import Foundation

/// Cross-lane per-account namespacing contract (d1-accounts design §4):
/// every per-account store appends `.<accountId>` to its UserDefaults
/// key or nests `<accountId>/` in its disk dir. Device-scoped keys
/// (`om.av.*`, picker flags) stay global.
public enum AccountProfile {
    /// Legacy single-account profile (= legacy config.toml + unmigrated keys).
    public static let defaultID = "default"

    /// UserDefaults key for one account (`base` untouched for default).
    public static func key(_ base: String, for accountID: String) -> String {
        accountID == defaultID ? base : "\(base).\(accountID)"
    }

    /// Disk dir for one account (`base` untouched for default).
    public static func dir(_ base: URL, for accountID: String) -> URL {
        accountID == defaultID ? base : base.appendingPathComponent(sanitized(accountID), isDirectory: true)
    }

    /// Flat filename-safe path segment (never empty, no separators).
    /// Collision-resistant (msg-b07 B13): the old punctuation-strip
    /// scheme was many-to-one (periods kept, 64-char truncation, and
    /// reserved `.`/`..` passed through), so distinct profiles shared
    /// one dir and recursively removing one deleted the other's caches.
    /// The mapping is now `<base44>-<12-hex-sha256-of-full-id>`: stable,
    /// injective in practice (48-bit digest over the full id, so case
    /// and truncation collisions separate too), and reserved-safe (the
    /// digest suffix is always present). `legacySanitized` preserves the
    /// old output for the one-time migration of surviving installs.
    public static func sanitized(_ id: String) -> String {
        let clean = id.unicodeScalars.map { scalar -> String in
            if CharacterSet.alphanumerics.contains(scalar) { return String(scalar) }
            if scalar == UnicodeScalar(".") || scalar == UnicodeScalar("_")
                || scalar == UnicodeScalar("-")
            {
                return String(scalar)
            }
            return "_"
        }.joined()
        let digest = String(ImageDecode.bytesHex(Data(id.utf8)).prefix(12))
        let base = String(clean.prefix(44))
        if base.isEmpty { return "acct-" + digest }
        return base + "-" + digest
    }

    /// Pre-B13 mapping (punctuation-strip, 64-cap). Read-only: resolves
    /// the legacy dir for the one-time migration; never written.
    static func legacySanitized(_ id: String) -> String {
        let clean = id.unicodeScalars.map { scalar -> String in
            if CharacterSet.alphanumerics.contains(scalar) { return String(scalar) }
            if scalar == UnicodeScalar(".") || scalar == UnicodeScalar("_")
                || scalar == UnicodeScalar("-")
            {
                return String(scalar)
            }
            return "_"
        }.joined()
        let trimmed = String(clean.prefix(64))
        return trimmed.isEmpty ? "_" : trimmed
    }

    /// `dir` plus the one-time legacy-mapping migration (msg-b07 B13):
    /// moves the legacy dir onto the new mapping when the new dir is
    /// absent and the legacy one exists. Never deletes; no-op for the
    /// default account (both mappings are the base) and when there is
    /// nothing to move. Call at every account-dir choke point instead
    /// of `dir` (same shape, injectable manager for tests).
    public static func resolvedDir(
        _ base: URL, for accountID: String, fileManager: FileManager = .default
    ) -> URL {
        if accountID != defaultID {
            migrateDirMapping(base: base, for: accountID, fileManager: fileManager)
        }
        return dir(base, for: accountID)
    }

    /// Move the legacy-mapping dir onto the new mapping when the new
    /// dir is absent (see `resolvedDir`). Never deletes.
    @discardableResult
    static func migrateDirMapping(
        base: URL, for accountID: String, fileManager: FileManager = .default
    ) -> Bool {
        let legacy = base.appendingPathComponent(legacySanitized(accountID), isDirectory: true)
        let fresh = dir(base, for: accountID)
        // Containment (B13): a hostile legacy leaf (e.g. `..`) must never
        // redirect the move at the base itself or outside it.
        let root = base.standardizedFileURL
        let legacyStd = legacy.standardizedFileURL
        guard legacyStd.path != root.path,
              legacyStd.path.hasPrefix(root.path + "/"),
              legacyStd != fresh.standardizedFileURL,
              fileManager.fileExists(atPath: legacy.path),
              !fileManager.fileExists(atPath: fresh.path)
        else { return false }
        do {
            try fileManager.moveItem(at: legacy, to: fresh)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Single per-account UserDefaults manifest (msg-b07 B13)

    /// Every per-account UserDefaults key, including UI-owned families.
    /// UI call sites delegate to these builders so the strings cannot
    /// drift from removal (`AccountCaches.keys`).
    public static func navKey(for accountID: String) -> String { "bt.nav.\(accountID)" }
    public static func webLinksKey(for accountID: String) -> String { "bt.webLinks.\(accountID)" }
    public static func railKey(for accountID: String) -> String { "bt.rail.\(accountID)" }
    public static func railCatalogSeededKey(for accountID: String) -> String {
        "bt.rail.catalogSeeded.\(accountID)"
    }
    public static func railChannelTabPinsKey(for accountID: String) -> String {
        "bt.rail.channelTabPins.\(accountID)"
    }
    public static func webStoreKey(for accountID: String) -> String { "bt.webStore.\(accountID)" }
    public static func webStoreSSOMigratedKey(for accountID: String) -> String {
        "bt.webStore.ssoMigrated.\(accountID)"
    }
    public static func teamsCollapsedKey(for accountID: String) -> String {
        "bt.teams.collapsed.\(accountID)"
    }
    public static func chatCollapsedKey(for accountID: String) -> String {
        "bt.chat.collapsed.\(accountID)"
    }

    /// Fresh profile id for add-account (stable afterwards; the token
    /// file + cache namespaces key off it permanently). Full UUID
    /// entropy (msg-s2d M15): eight hex digits collide across stored
    /// and pending ids and `beginAdd` then reused the colliding VM.
    public static func freshID() -> String {
        "acct-" + UUID().uuidString.lowercased()
    }
}

/// Ordered switch stages the app fills in (AccountStore runs them in
/// one MainActor transaction; each stage is sync, reloads kick async
/// work internally so the switch never blocks on network).
public struct AccountSwitchHooks {
    /// Trouter stop + event drain (before the profile flips).
    public var drainRealtime: () -> Void
    /// Conversation reset + ownership re-stamp + cache re-point.
    public var resetForAccount: (AccountRecord) -> Void
    /// Trouter start + list/conversation/teams/presence reload kick.
    public var resume: () -> Void
    /// Delete one account's namespaced caches (remove-account). Async so
    /// the account is declared cleared only after async removals (e.g.
    /// WebKit website data) settle (P2-B09).
    public var removeCaches: (AccountRecord) async -> Void
    /// Last account removed (re-read gate status → gate closes).
    public var emptied: () -> Void

    public init(
        drainRealtime: @escaping () -> Void = {},
        resetForAccount: @escaping (AccountRecord) -> Void = { _ in },
        resume: @escaping () -> Void = {},
        removeCaches: @escaping (AccountRecord) async -> Void = { _ in },
        emptied: @escaping () -> Void = {}
    ) {
        self.drainRealtime = drainRealtime
        self.resetForAccount = resetForAccount
        self.resume = resume
        self.removeCaches = removeCaches
        self.emptied = emptied
    }
}

/// Account list + active id + per-account VMs. Persists to
/// `om.accounts.v1.*` (injected defaults; tests use a suite).
@MainActor
public final class AccountStore: ObservableObject {
    public nonisolated static let listKey = "om.accounts.v1.list"
    public nonisolated static let activeKey = "om.accounts.v1.active"

    public typealias ProfileSetFn = @Sendable (String) throws -> ProfileResponse
    public typealias SignOutFn = @Sendable (String) throws -> SignOutResponse
    public typealias MakeVM = @MainActor (String) -> AuthViewModel

    @Published public private(set) var accounts: [AccountRecord] = []
    @Published public private(set) var activeID: String?

    /// The account the last transition failed to verify: the record is
    /// kept, the core profile is unconfirmed (the gate refuses ops), and
    /// a later `switchTo` to this id retries verification. Cleared when
    /// its own transition verifies, or when the record is removed.
    @Published public private(set) var unconfirmedID: String?

    /// Serializes whole account transitions: `switchTo`, `completeAdd`
    /// and `removeAccount` suspend on a worker mid-transition (the Main
    /// actor is released), so without this two transitions interleave
    /// the flip/commit/reset/resume stages. Each transition awaits the
    /// previous tail before starting; sync fast-path no-ops never enter.
    private var transitionTail: Task<Bool, Never>?
    private var transitionSeq: UInt64 = 0

    private func enqueueTransition(
        _ work: @MainActor @escaping () async -> Bool
    ) async -> Bool {
        let prior = transitionTail
        transitionSeq &+= 1
        let mine = transitionSeq
        let task = Task<Bool, Never> { @MainActor in
            if let prior { _ = await prior.value }
            return await work()
        }
        transitionTail = task
        let result = await task.value
        // Clear only when no newer transition has chained behind us.
        if mine == transitionSeq { transitionTail = nil }
        return result
    }

    public private(set) var vms: [String: AuthViewModel] = [:]
    public var hooks = AccountSwitchHooks()

    private let defaults: UserDefaults
    private let profileSetFn: ProfileSetFn
    private let signOutFn: SignOutFn
    private let makeVM: MakeVM

    public var activeAccount: AccountRecord? {
        guard let id = activeID else { return nil }
        return accounts.first { $0.id == id }
    }

    public var activeVM: AuthViewModel? {
        guard let id = activeID else { return nil }
        return vm(for: id)
    }

    public init(
        defaults: UserDefaults = .standard,
        profileSet: ProfileSetFn? = nil,
        signOut: SignOutFn? = nil,
        makeVM: MakeVM? = nil
    ) {
        self.defaults = defaults
        self.profileSetFn = profileSet ?? { try RustCore.profileSet($0) }
        self.signOutFn = signOut ?? { try RustCore.signOut(profile: $0) }
        self.makeVM = makeVM ?? { AuthViewModel(profile: $0) }
        let list: [AccountRecord] =
            defaults.data(forKey: Self.listKey).flatMap {
                try? JSONDecoder().decode([AccountRecord].self, from: $0)
            } ?? []
        _accounts = Published(initialValue: list)
        let active = defaults.string(forKey: Self.activeKey)
        _activeID = Published(
            initialValue: list.contains { $0.id == active } ? active : list.first?.id)
        // VMs are created lazily via vm(for:).
    }

    /// Per-account VM, created on first use (lazy: init builds none).
    public func vm(for id: String) -> AuthViewModel {
        if let vm = vms[id] { return vm }
        let vm = makeVM(id)
        vms[id] = vm
        return vm
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(accounts) {
            defaults.set(data, forKey: Self.listKey)
        }
        defaults.set(activeID, forKey: Self.activeKey)
    }

    /// Adopt the legacy single-account session as the default account
    /// (first launch after upgrade). No-op when accounts exist.
    public func adoptLegacy(displayName: String, upn: String? = nil, userID: String? = nil) {
        guard accounts.isEmpty else { return }
        let record = AccountRecord(
            id: AccountProfile.defaultID, displayName: displayName,
            upn: upn, userID: userID, addedAt: Date().timeIntervalSince1970)
        accounts = [record]
        activeID = record.id
        _ = vm(for: record.id)
        persist()
    }

    /// Test/evidence seam: append an account record WITHOUT flipping the core
    /// profile (`completeAdd` calls the real core). Unknown ids only; the
    /// active account is unchanged.
    public func appendRecordWithoutProfileFlip(
        profile: String, displayName: String, upn: String? = nil, userID: String? = nil
    ) {
        guard !accounts.contains(where: { $0.id == profile }) else { return }
        accounts.append(AccountRecord(
            id: profile, displayName: displayName, upn: upn,
            userID: userID, addedAt: Date().timeIntervalSince1970))
        _ = vm(for: profile)
        persist()
    }

    /// Fresh profile id for an add-account flow (VM created
    /// immediately so the sign-in UI binds to it). The id is unused by
    /// every stored account and pending VM (msg-s2d M15): a colliding
    /// fresh id is re-rolled instead of reusing that VM.
    @discardableResult
    public func beginAdd() -> AuthViewModel {
        vm(for: nextAddID())
    }

    /// An unused profile id for an add flow. `make` is the id source
    /// (a stubbed sequence proves the skip-taken loop in tests).
    func nextAddID(make: () -> String = AccountProfile.freshID) -> String {
        var id = make()
        while accounts.contains(where: { $0.id == id }) || vms[id] != nil {
            id = make()
        }
        return id
    }

    /// Drop an add-account VM that never signed in (sheet cancelled or
    /// presentation refused): its fresh profile must not linger in the
    /// registry. Never touches recorded accounts.
    public func pruneUnactivated(_ profile: String) {
        guard !accounts.contains(where: { $0.id == profile }) else { return }
        vms.removeValue(forKey: profile)
    }

    /// Record a completed sign-in: appends the account (unknown
    /// profiles only), activates it, flips the core profile.
    /// Returns false when the core profile flip fails (record kept,
    /// active unchanged; the gate desynchronizes via the throw, so
    /// gated ops refuse until a later switch succeeds).
    /// Async: the flip suspends on a worker (Task.blocking) instead
    /// of parking MainActor on the profile gate (review-acc1 A2).
    @discardableResult
    public func completeAdd(
        profile: String, displayName: String, upn: String? = nil, userID: String? = nil
    ) async -> Bool {
        await enqueueTransition { await self.runCompleteAdd(
            profile: profile, displayName: displayName, upn: upn, userID: userID) }
    }

    private func runCompleteAdd(
        profile: String, displayName: String, upn: String?, userID: String?
    ) async -> Bool {
        if !accounts.contains(where: { $0.id == profile }) {
            accounts.append(AccountRecord(
                id: profile, displayName: displayName, upn: upn,
                userID: userID, addedAt: Date().timeIntervalSince1970))
        }
        _ = vm(for: profile)
        let flip = profileSetFn
        do {
            _ = try await Task.blocking { try flip(profile) }.value
        } catch {
            persist()
            unconfirmedID = profile
            return false
        }
        activeID = profile
        if unconfirmedID == profile { unconfirmedID = nil }
        persist()
        refreshAll()
        return true
    }

    /// Reorder accounts (Settings ▸ Accounts drag; the account menu
    /// lists them in this order). Same offsets
    /// contract as `List.onMove`; out-of-range offsets are a no-op.
    public func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty, source.allSatisfy({ accounts.indices.contains($0) }),
              (0...accounts.count).contains(destination) else { return }
        let moving = source.map { accounts[$0] }
        var rest = accounts.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        let at = destination - source.filter { $0 < destination }.count
        rest.insert(contentsOf: moving, at: at)
        guard rest != accounts else { return }
        accounts = rest
        persist()
    }

    /// Switch accounts in one transaction: drain realtime → flip core
    /// profile → re-stamp UI state → resume. Unknown ids and the
    /// current active id are no-ops (true). A failed core flip leaves
    /// everything untouched and returns false WITHOUT resuming: the
    /// profile is unconfirmed (the gate desynchronizes via the throw),
    /// so repointing auth or restarting reads would claim the wrong
    /// identity (review-acc1 A2). Async: the flip suspends on a worker
    /// (Task.blocking) instead of parking MainActor on the profile
    /// gate while a window op holds it.
    @discardableResult
    public func switchTo(_ id: String) async -> Bool {
        guard accounts.contains(where: { $0.id == id }) else { return true }
        guard id != activeID else { return true }
        return await enqueueTransition { await self.runSwitchTo(id) }
    }

    private func runSwitchTo(_ id: String) async -> Bool {
        guard let record = accounts.first(where: { $0.id == id }) else { return true }
        hooks.drainRealtime()
        let flip = profileSetFn
        do {
            _ = try await Task.blocking { try flip(id) }.value
        } catch {
            unconfirmedID = id
            return false
        }
        activeID = id
        if unconfirmedID == id { unconfirmedID = nil }
        persist()
        hooks.resetForAccount(record)
        refreshAll()
        hooks.resume()
        return true
    }

    /// Remove one account: its core tokens/profile file go, its
    /// namespaced caches go, its VM goes. Removing the active account
    /// falls through to the next account (or clears all when last).
    /// Unknown ids are a no-op (true). A failed fallthrough flip
    /// returns false (no silent swallow — the UI re-stamped, but the
    /// profile is unconfirmed and the gate refuses ops until a later
    /// switch succeeds). Async: core calls suspend on a worker
    /// (Task.blocking) instead of parking MainActor (review-acc1 A2).
    @discardableResult
    public func removeAccount(_ id: String) async -> Bool {
        guard accounts.contains(where: { $0.id == id }) else { return true }
        return await enqueueTransition { await self.runRemoveAccount(id) }
    }

    private func runRemoveAccount(_ id: String) async -> Bool {
        guard let record = accounts.first(where: { $0.id == id }) else { return true }
        let wasActive = (id == activeID)
        if wasActive { hooks.drainRealtime() }
        let signOut = signOutFn
        do {
            _ = try await Task.blocking { try signOut(id) }.value
        } catch {
            if wasActive { hooks.resume() }
            return false
        }
        await hooks.removeCaches(record)
        vms.removeValue(forKey: id)
        accounts.removeAll { $0.id == id }
        if unconfirmedID == id { unconfirmedID = nil }
        if wasActive {
            if let next = accounts.first {
                // Verify the fallthrough flip BEFORE publishing: the
                // new account goes live only on a confirmed profile.
                let flip = profileSetFn
                let target = next.id
                do {
                    _ = try await Task.blocking { try flip(target) }.value
                } catch {
                    // The removed id is gone but the new one is
                    // unverified: publish neither (activeID = nil, not
                    // the removed id and not the unconfirmed target).
                    activeID = nil
                    unconfirmedID = target
                    persist()
                    // Rebuild stores onto the target namespace so no
                    // removed-account content stays on screen, but do
                    // NOT resume: the profile is unconfirmed (fail
                    // closed; switchTo retries verification).
                    hooks.resetForAccount(next)
                    refreshAll()
                    return false
                }
                activeID = target
                if unconfirmedID == target { unconfirmedID = nil }
                persist()
                hooks.resetForAccount(next)
                refreshAll()
                hooks.resume()
            } else {
                activeID = nil
                let flip = profileSetFn
                do {
                    _ = try await Task.blocking {
                        try flip(AccountProfile.defaultID)
                    }.value
                } catch {
                    persist()
                    return false
                }
                hooks.emptied()
            }
        }
        persist()
        return true
    }

    /// Refresh every account's status (pure core reads; per-account
    /// AuthState for the switcher; relaunch restore).
    public func refreshAll() {
        for vm in vms.values {
            Task { await vm.refreshStatus() }
        }
    }
}
