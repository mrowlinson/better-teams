// TokenStore.swift — R13 token-store lane: Swift-owned token store.
//
// Keychain-primary + TOML write-through (same paths/schema/0600 as
// `ost::config`), so the STAY-36 keep riding the TOML files throughout the
// FFI shrink. Read path: keychain first, TOML fallback + import on every
// mtime/size change (same fingerprint rule as Rust `load_cached_for`).
// Auth-critical: fixture tokens in tests ONLY; this file never logs values.
import Foundation
import Security
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Slots (TOML-schema-compatible keys, mirrors `ost::config::Config`)

/// Credential-text rule (msg-p2a row 2/4): blank (empty or
/// whitespace-only) is absence, never a credential. Every presence,
/// signed-in, and grant-input gate in this module funnels through here.
enum CredentialText {
    static func isBlank(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// One stored access token. `expires_at` nil = never expires (matches Rust).
public struct StoredTokenValue: Codable, Sendable, Equatable {
    public var token: String
    public var expiresAt: UInt64?

    enum CodingKeys: String, CodingKey {
        case token
        case expiresAt = "expires_at"
    }

    public init(token: String, expiresAt: UInt64? = nil) {
        self.token = token
        self.expiresAt = expiresAt
    }

    public init(token: String, now: UInt64, expiresIn: UInt64?) {
        self.token = token
        self.expiresAt = expiresIn.map {
            let (sum, overflow) = now.addingReportingOverflow($0)
            // Overflow means a hostile/absurd lifetime: fail closed and
            // treat the token as already expired instead of trapping.
            return overflow ? now : sum
        }
    }

    /// 5-minute skew (matches `StoredToken::is_expired`: now + 300 >= exp).
    /// Overflow-safe: an overflowing now+skew means `now` is astronomically
    /// large, so every real expiry is in the past.
    public func isExpired(now: UInt64) -> Bool {
        guard let exp = expiresAt else { return false }
        let (limit, overflow) = now.addingReportingOverflow(
            TokenSlots.expirySkew
        )
        if overflow { return true }
        return limit >= exp
    }
}

/// 7 token slots + tenant, same keys as the Rust `Config` TOML schema.
public struct TokenSlots: Codable, Sendable, Equatable {
    public static let expirySkew: UInt64 = 300

    public var accessToken: StoredTokenValue?
    public var refreshToken: String?
    public var tenantID: String?
    public var skypeToken: StoredTokenValue?
    public var graphToken: StoredTokenValue?
    public var ic3Token: StoredTokenValue?
    public var recorderToken: StoredTokenValue?
    public var regionGtms: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case tenantID = "tenant_id"
        case skypeToken = "skype_token"
        case graphToken = "graph_token"
        case ic3Token = "ic3_token"
        case recorderToken = "recorder_token"
        case regionGtms = "region_gtms"
    }

    public init(
        accessToken: StoredTokenValue? = nil,
        refreshToken: String? = nil,
        tenantID: String? = nil,
        skypeToken: StoredTokenValue? = nil,
        graphToken: StoredTokenValue? = nil,
        ic3Token: StoredTokenValue? = nil,
        recorderToken: StoredTokenValue? = nil,
        regionGtms: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.tenantID = tenantID
        self.skypeToken = skypeToken
        self.graphToken = graphToken
        self.ic3Token = ic3Token
        self.recorderToken = recorderToken
        self.regionGtms = regionGtms
    }

    /// All slots empty (post-sign-out / never-signed-in shape).
    public static func cleared() -> TokenSlots { TokenSlots() }

    public var hasAnything: Bool {
        accessToken != nil || refreshToken != nil || tenantID != nil
            || skypeToken != nil || graphToken != nil || ic3Token != nil
            || recorderToken != nil || regionGtms != nil
    }
}

// MARK: - Store protocol

public enum TokenStoreError: Error, Sendable, Equatable {
    case io(String)
    case corrupt(String)
}

/// Per-profile token persistence. `status` is a pure read: zero network,
/// never blocks on refresh.
public protocol TokenStore: Sendable {
    func load(profile: String) -> TokenSlots
    func save(_ slots: TokenSlots, profile: String) throws
    /// Sign-out: drop the profile's tokens. Non-default profiles also lose
    /// their TOML file; `default` keeps a cleared file (matches Rust
    /// `sign_out_json_for`). Other profiles are untouched.
    func clear(profile: String) throws
    func status(profile: String) -> StatusResponse
}

// MARK: - Status builder (pure; same envelope as Rust `token_summary`)

public enum TokenStatus {
    public static func nowSecs() -> UInt64 {
        UInt64(Date().timeIntervalSince1970)
    }

    public static func summarize(_ slots: TokenSlots, now: UInt64) -> StatusResponse {
        func slot(_ t: StoredTokenValue?) -> TokenSlot {
            switch t {
            case .none:
                TokenSlot(present: false, expired: false)
            // A blank token string is absence, not a credential: it must
            // never report present (and therefore never signed_in).
            case .some(let tok)
                where !CredentialText.isBlank(tok.token) && !tok.isExpired(now: now):
                TokenSlot(present: true, expired: false)
            case .some(let tok) where !CredentialText.isBlank(tok.token):
                TokenSlot(present: true, expired: true)
            case .some:
                TokenSlot(present: false, expired: false)
            }
        }
        let aad = slot(slots.accessToken)
        return StatusResponse(
            ok: true,
            signed_in: aad.present && !aad.expired,
            tokens: TokenSummary(
                aad: aad,
                refresh_present: slots.refreshToken.map { !CredentialText.isBlank($0) } ?? false,
                graph: slot(slots.graphToken),
                ic3: slot(slots.ic3Token),
                recorder: slot(slots.recorderToken),
                skype: slot(slots.skypeToken),
                region_gtms_present: slots.regionGtms.map { !CredentialText.isBlank($0) } ?? false
            )
        )
    }
}

// MARK: - In-memory store (tests / previews; never the real keychain)

/// In-memory slots keyed by normalized profile. All tests use this (or a
/// `PersistentTokenStore` over it) — the Klipy/CatchUp precedent.
public final class MemoryTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var slots: [String: TokenSlots] = [:]
    private let now: @Sendable () -> UInt64

    public init(now: (@Sendable () -> UInt64)? = nil) {
        self.now = now ?? { TokenStatus.nowSecs() }
    }

    private func key(_ profile: String) -> String {
        // File identity, not the display name: aliases share one TOML
        // file, so they must share one memory slot too.
        TomlConfig.fileKey(profile: profile)
    }

    public func load(profile: String) -> TokenSlots {
        lock.lock(); defer { lock.unlock() }
        return slots[key(profile)] ?? TokenSlots()
    }

    public func save(_ slots: TokenSlots, profile: String) throws {
        lock.lock(); defer { lock.unlock() }
        self.slots[key(profile)] = slots
    }

    public func clear(profile: String) throws {
        lock.lock(); defer { lock.unlock() }
        slots.removeValue(forKey: key(profile))
    }

    public func status(profile: String) -> StatusResponse {
        TokenStatus.summarize(load(profile: profile), now: now())
    }
}

// MARK: - Keychain store (Klipy/CatchUp pattern, per-profile JSON blob)

// swiftlint:disable:next type_name
/// macOS keychain items: service `dev.ostmac.OstMac.tokens`, account
/// `profile:<sanitized>` (`profile:default` for the legacy profile). Own
/// service — KLIPY (`…klipy`) and CatchUp (`…catchup`) items are never
/// touched. The `SecItemDelete` in `clear` is scoped to service+account
/// (same precedent as Klipy/CatchUp); no blanket delete exists here.
public struct KeychainTokenStore: TokenStore {
    public static let service = "dev.ostmac.OstMac.tokens"

    private let now: @Sendable () -> UInt64

    public init(now: (@Sendable () -> UInt64)? = nil) {
        self.now = now ?? { TokenStatus.nowSecs() }
    }

    public static func account(profile: String) -> String {
        TomlConfig.keychainAccount(profile: profile)
    }

    private static func query(profile: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(profile: profile),
        ]
    }

    public func load(profile: String) -> TokenSlots {
        var q = Self.query(profile: profile)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let slots = try? JSONDecoder().decode(TokenSlots.self, from: data)
        else { return TokenSlots() }
        return slots
    }

    public func save(_ slots: TokenSlots, profile: String) throws {
        let data = try JSONEncoder().encode(slots)
        let q = Self.query(profile: profile)
        if SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess {
            let st = SecItemUpdate(
                q as CFDictionary, [kSecValueData as String: data] as CFDictionary
            )
            guard st == errSecSuccess else {
                throw TokenStoreError.io("keychain update failed (\(st))")
            }
        } else {
            var add = q
            add[kSecValueData as String] = data
            let st = SecItemAdd(add as CFDictionary, nil)
            guard st == errSecSuccess else {
                throw TokenStoreError.io("keychain add failed (\(st))")
            }
        }
    }

    public func clear(profile: String) throws {
        let status = SecItemDelete(Self.query(profile: profile) as CFDictionary)
        // Only "not found" is a successful sign-out with nothing to drop.
        // Any other failure (e.g. auth denied, interaction not allowed)
        // leaves credentials readable, so it must fail loudly.
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw TokenStoreError.io("keychain delete failed (\(status))")
        }
    }

    public func status(profile: String) -> StatusResponse {
        TokenStatus.summarize(load(profile: profile), now: now())
    }
}

// MARK: - TOML codec (same schema as `ost::config::Config`)

// swiftlint:disable:next type_name
/// Minimal TOML reader/writer for machine-written config files. Validation
/// is delegated to the strict `TomlConfig.parse` (same accept/reject as the
/// R12 status path); this layer only extracts values from valid docs and
/// serializes bytes the Rust `toml` crate parses back.
public enum TokenTOML {
    /// Parse full slot values. Unknown keys ignored (serde parity);
    /// wrong-typed known keys throw (serde parity). Missing file is the
    /// caller's `TokenSlots()` (matches Rust `load_for`).
    public static func parse(_ text: String) throws -> TokenSlots {
        _ = try TomlConfig.parse(text) // strict validation first
        var slots = TokenSlots()
        var table: String?
        let body = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        let norm = body.replacingOccurrences(of: "\r\n", with: "\n")
        for rawLine in norm.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = TomlConfig.stripComment(String(rawLine))
                .trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if t.hasPrefix("[") {
                table = String(t.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
                continue
            }
            guard let eq = TomlConfig.indexOfEquals(t) else { continue }
            let rawKey = String(t[t.startIndex ..< eq])
                .trimmingCharacters(in: .whitespaces)
            let rawVal = String(t[t.index(after: eq)...])
                .trimmingCharacters(in: .whitespaces)
            let segments = (try? TomlConfig.parseKey(rawKey)) ?? []
            guard let key = segments.last else { continue }
            var parents = table.map { [$0] } ?? []
            parents.append(contentsOf: segments.dropLast())
            setValue(&slots, parents: parents, key: key, rawVal: rawVal)
        }
        return slots
    }

    private static func setValue(
        _ slots: inout TokenSlots, parents: [String], key: String, rawVal: String
    ) {
        if parents.isEmpty {
            switch key {
            case "refresh_token":
                slots.refreshToken = decodeString(rawVal)
            case "tenant_id":
                slots.tenantID = decodeString(rawVal)
            case "region_gtms":
                slots.regionGtms = decodeString(rawVal)
            default:
                break
            }
            return
        }
        guard parents.count == 1 else { return }
        switch (parents[0], key) {
        case ("access_token", "token"):
            var s = slots.accessToken ?? StoredTokenValue(token: "")
            s.token = decodeString(rawVal) ?? ""
            slots.accessToken = s
        case ("access_token", "expires_at"):
            var s = slots.accessToken ?? StoredTokenValue(token: "")
            s.expiresAt = TomlConfig.parseInt(rawVal)
            slots.accessToken = s
        case ("skype_token", "token"):
            var s = slots.skypeToken ?? StoredTokenValue(token: "")
            s.token = decodeString(rawVal) ?? ""
            slots.skypeToken = s
        case ("skype_token", "expires_at"):
            var s = slots.skypeToken ?? StoredTokenValue(token: "")
            s.expiresAt = TomlConfig.parseInt(rawVal)
            slots.skypeToken = s
        case ("graph_token", "token"):
            var s = slots.graphToken ?? StoredTokenValue(token: "")
            s.token = decodeString(rawVal) ?? ""
            slots.graphToken = s
        case ("graph_token", "expires_at"):
            var s = slots.graphToken ?? StoredTokenValue(token: "")
            s.expiresAt = TomlConfig.parseInt(rawVal)
            slots.graphToken = s
        case ("ic3_token", "token"):
            var s = slots.ic3Token ?? StoredTokenValue(token: "")
            s.token = decodeString(rawVal) ?? ""
            slots.ic3Token = s
        case ("ic3_token", "expires_at"):
            var s = slots.ic3Token ?? StoredTokenValue(token: "")
            s.expiresAt = TomlConfig.parseInt(rawVal)
            slots.ic3Token = s
        case ("recorder_token", "token"):
            var s = slots.recorderToken ?? StoredTokenValue(token: "")
            s.token = decodeString(rawVal) ?? ""
            slots.recorderToken = s
        case ("recorder_token", "expires_at"):
            var s = slots.recorderToken ?? StoredTokenValue(token: "")
            s.expiresAt = TomlConfig.parseInt(rawVal)
            slots.recorderToken = s
        default:
            break
        }
    }

    /// Decode a TOML basic or literal string value (already validated).
    static func decodeString(_ raw: String) -> String? {
        if raw.hasPrefix("\"") {
            guard let inner = basicInner(raw) else { return nil }
            return unescape(inner)
        }
        if raw.hasPrefix("'"), let end = raw.dropFirst().firstIndex(of: "'") {
            return String(raw[raw.index(after: raw.startIndex) ..< end])
        }
        return nil
    }

    /// Body between the outer basic-string quotes (escapes intact).
    private static func basicInner(_ raw: String) -> String? {
        var i = raw.index(after: raw.startIndex)
        var body = ""
        while i != raw.endIndex {
            let ch = raw[i]
            if ch == "\\" {
                let n = raw.index(after: i)
                guard n != raw.endIndex else { return nil }
                body.append(ch)
                body.append(raw[n])
                i = raw.index(after: n)
                continue
            }
            if ch == "\"" { return body }
            body.append(ch)
            i = raw.index(after: i)
        }
        return nil
    }

    /// Process TOML basic-string escapes (`\" \\ \b \f \n \r \t \u \U`).
    static func unescape(_ body: String) -> String? {
        var out = ""
        var i = body.startIndex
        while i != body.endIndex {
            let ch = body[i]
            i = body.index(after: i)
            guard ch == "\\" else {
                out.append(ch)
                continue
            }
            guard i != body.endIndex else { return nil }
            let e = body[i]
            i = body.index(after: i)
            switch e {
            case "\"": out.append("\"")
            case "\\": out.append("\\")
            case "b": out.append("\u{08}")
            case "f": out.append("\u{0C}")
            case "n": out.append("\n")
            case "r": out.append("\r")
            case "t": out.append("\t")
            case "u":
                guard let s = hexScalar(body, &i, 4) else { return nil }
                out.append(Character(s))
            case "U":
                guard let s = hexScalar(body, &i, 8) else { return nil }
                out.append(Character(s))
            default:
                return nil
            }
        }
        return out
    }

    private static func hexScalar(
        _ s: String, _ i: inout String.Index, _ n: Int
    ) -> Unicode.Scalar? {
        var v: UInt32 = 0
        for _ in 0 ..< n {
            guard i != s.endIndex, let d = s[i].hexDigitValue else { return nil }
            v = v * 16 + UInt32(d)
            i = s.index(after: i)
        }
        return Unicode.Scalar(v)
    }

    /// Serialize slots to TOML the Rust `toml` crate parses back into
    /// `Config` (scalars then one `[table]` per present token slot).
    public static func serialize(_ slots: TokenSlots) -> String {
        var out = ""
        if let s = slots.refreshToken {
            out += "refresh_token = \(encode(s))\n"
        }
        if let s = slots.tenantID {
            out += "tenant_id = \(encode(s))\n"
        }
        if let s = slots.regionGtms {
            out += "region_gtms = \(encode(s))\n"
        }
        table(&out, name: "access_token", slots.accessToken)
        table(&out, name: "skype_token", slots.skypeToken)
        table(&out, name: "graph_token", slots.graphToken)
        table(&out, name: "ic3_token", slots.ic3Token)
        table(&out, name: "recorder_token", slots.recorderToken)
        return out
    }

    private static func table(
        _ out: inout String, name: String, _ tok: StoredTokenValue?
    ) {
        guard let tok else { return }
        out += "[\(name)]\n"
        out += "token = \(encode(tok.token))\n"
        if let exp = tok.expiresAt {
            out += "expires_at = \(exp)\n"
        }
    }

    /// TOML basic-string encoding (JSON-compatible escaping).
    static func encode(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            case 0x00 ..< 0x20, 0x7F:
                out += String(format: "\\u%04X", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }
}

// MARK: - Persistent store (keychain-primary + TOML write-through)

// swiftlint:disable:next type_name
/// Production store: keychain blob first, TOML fallback + re-import on
/// every (size, mtime) change (same fingerprint rule as Rust
/// `load_cached_for`, so Rust saves show up on the next Swift read).
/// Every save writes both (TOML 0600, atomic rename = mtime bump, so
/// Rust reads stay fresh for the STAY-36).
///
/// SECURITY: the TOML mirror contains the same real secrets as the
/// keychain blob (refresh + access tokens in cleartext). It exists only
/// for the STAY-36 interop window — retire it (keychain-only) as soon as
/// the last Rust-side TOML reader/writer is gone.
public final class PersistentTokenStore: TokenStore, @unchecked Sendable {
    private struct Fingerprint: Equatable {
        let size: UInt64
        let mtime: Date
    }

    /// One TOML read outcome. Absent/corrupt/unreadable are distinct:
    /// only a successfully parsed document may replace the blob.
    private enum TOMLRead {
        case absent
        case unreadable
        case corrupt
        case present(TokenSlots)
    }

    /// Logout tombstone: the (size, mtime) the TOML had when this profile
    /// was cleared, plus a generation that survives process restarts.
    /// While the file still matches, no import may resurrect credentials
    /// (stale Rust-side rewrites of the same bytes included). Any *change*
    /// releases the tombstone, so a genuine later login still imports.
    /// An unparseable sidecar is treated as absent (never bricks login).
    private struct Tombstone {
        let generation: UInt64
        let size: UInt64?
        let mtime: Double?

        func matches(_ fp: Fingerprint?) -> Bool {
            switch (size, mtime, fp) {
            case (.none, .none, .none):
                return true
            case let (.some(s), .some(m), .some(f)):
                return s == f.size
                    && abs(m - f.mtime.timeIntervalSince1970) < 0.000_001
            default:
                return false
            }
        }
    }

    /// Process-wide per-profile locks: load/save/clear hold the profile's
    /// lock for the whole transaction, so concurrent Swift store instances
    /// (and interleaved Rust-side file writes landing between our check
    /// and our write) serialize per profile. Cross-process races with Rust
    /// writers are bounded by atomic rename + the tombstone, not removed.
    private static let registryLock = NSLock()
    private static var profileLocks: [String: NSLock] = [:]

    private static func profileLock(_ name: String) -> NSLock {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let locked = profileLocks[name] { return locked }
        let fresh = NSLock()
        profileLocks[name] = fresh
        return fresh
    }

    private let blob: any TokenStore
    private let configDir: URL
    private let now: @Sendable () -> UInt64
    private let lock = NSLock()
    private var lastSeen: [String: Fingerprint?] = [:]

    /// - Parameter blob: keychain in production, memory in tests.
    /// - Parameter configDir: nil = real `ost::config` dir; tests inject tmp.
    public init(
        blob: any TokenStore,
        configDir: URL? = nil,
        now: (@Sendable () -> UInt64)? = nil
    ) throws {
        self.blob = blob
        if let configDir {
            self.configDir = configDir
        } else {
            self.configDir = try TomlConfig.defaultDir()
        }
        self.now = now ?? { TokenStatus.nowSecs() }
    }

    private func fileURL(profile: String) -> URL {
        configDir.appendingPathComponent(TomlConfig.fileName(profile: profile))
    }

    private func fingerprint(profile: String) -> Fingerprint? {
        let path = fileURL(profile: profile).path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? UInt64,
              let mtime = attrs[.modificationDate] as? Date
        else { return nil }
        return Fingerprint(size: size, mtime: mtime)
    }

    public func load(profile: String) -> TokenSlots {
        let name = TomlConfig.normalize(profile)
        // Lock and fingerprint state key on the FILE, not the display
        // name: aliased profiles ("a/b" vs "a_b") share one TOML file,
        // so they must serialize on one lock and share one lastSeen.
        let key = TomlConfig.fileKey(profile: name)
        let guardLock = Self.profileLock(key)
        guardLock.lock()
        defer { guardLock.unlock() }
        let fp = fingerprint(profile: name)
        // A matching logout tombstone means this exact file state was
        // already cleared: never resurrect it into the blob.
        if let tomb = readTombstone(profile: name), tomb.matches(fp) {
            return blob.load(profile: name)
        }
        lock.lock()
        let seen = lastSeen[key] ?? nil
        lock.unlock()
        if fp != seen {
            // TOML changed (or first sight): a *parsed* document wins and
            // the keychain follows. Absent/corrupt/unreadable TOML fails
            // closed to the blob: the last valid copy is never destroyed
            // by a blank save.
            switch readTOML(profile: name) {
            case .present(let imported):
                // Never mark a failed import synchronized: if the blob
                // save is denied, the next load must retry the import
                // instead of serving the stale blob as current.
                if (try? blob.save(imported, profile: name)) != nil {
                    lock.lock()
                    lastSeen[key] = fp
                    lock.unlock()
                }
                // The file changed since logout: a new login owns it.
                removeTombstone(profile: name)
                return imported
            case .absent, .unreadable, .corrupt:
                lock.lock()
                lastSeen[key] = fp
                lock.unlock()
                return blob.load(profile: name)
            }
        }
        let cached = blob.load(profile: name)
        if !cached.hasAnything, fp != nil,
           case .present(let fresh) = readTOML(profile: name),
           fresh.hasAnything
        {
            // Blob lost (fresh keychain) but TOML has data: one-time import.
            try? blob.save(fresh, profile: name)
            return fresh
        }
        return cached
    }

    private func readTOML(profile: String) -> TOMLRead {
        let url = fileURL(profile: profile)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .absent
        }
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            return .unreadable
        }
        do {
            return .present(try TokenTOML.parse(text))
        } catch {
            return .corrupt
        }
    }

    public func save(_ slots: TokenSlots, profile: String) throws {
        let name = TomlConfig.normalize(profile)
        let key = TomlConfig.fileKey(profile: name)
        let guardLock = Self.profileLock(key)
        guardLock.lock()
        defer { guardLock.unlock() }
        // TOML first: write-through failure must fail loudly (STAY-36 ride
        // the TOML), and only then does the blob follow. If the blob save
        // fails, the throw below leaves lastSeen unmarked, so the next
        // load re-reads the newer TOML instead of trusting the stale blob.
        // (Crash-restart converges the same way: TOML is the interop
        // source of truth and wins on any fingerprint change.)
        try writeTOML(slots, profile: name)
        try blob.save(slots, profile: name)
        // A successful login owns the file again: drop any logout marker.
        removeTombstone(profile: name)
        lock.lock()
        lastSeen[key] = fingerprint(profile: name)
        lock.unlock()
    }

    /// Credential bytes hit the disk private from the first byte: the temp
    /// file is created 0600 via O_CREAT|O_EXCL (no pre-chmod window where
    /// the file is group/world-readable), then atomically renamed over the
    /// destination (rename preserves the temp file's mode).
    private func writeTOML(_ slots: TokenSlots, profile: String) throws {
        let dir = configDir
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true
        )
        let url = fileURL(profile: profile)
        let data = Data(TokenTOML.serialize(slots).utf8)
        do {
            try writePrivateAtomically(data, to: url)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path
            )
        } catch let e as TokenStoreError {
            throw e
        } catch {
            throw TokenStoreError.io("toml write failed: \(error)")
        }
    }

    private func writePrivateAtomically(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        let tmpURL = dir.appendingPathComponent(".tmp-\(UUID().uuidString)")
        let tmpPath = tmpURL.path
        let fd: Int32 = try tmpPath.withCheckedCString {
            open($0, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        }
        guard fd >= 0 else {
            throw TokenStoreError.io(
                "toml temp create failed (\(String(cString: strerror(errno))))"
            )
        }
        var writeError: TokenStoreError?
        data.withUnsafeBytes { raw in
            guard var ptr = raw.baseAddress, raw.count > 0 else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = write(fd, ptr, remaining)
                if written > 0 {
                    remaining -= written
                    ptr = ptr.advanced(by: written)
                    continue
                }
                // EINTR is a retry, not a failure (signals during a
                // blocking write must not surface as a torn credential).
                if written < 0, errno == EINTR { continue }
                writeError = TokenStoreError.io(
                    "toml temp write failed (\(String(cString: strerror(errno))))"
                )
                break
            }
        }
        // Durability before the rename: a crash after rename must find
        // complete bytes, so fsync the temp file and check it. A failed
        // fsync fails the save loudly rather than risking a truncated
        // credential file after a crash.
        if writeError == nil, fsync(fd) != 0 {
            writeError = TokenStoreError.io(
                "toml temp fsync failed (\(String(cString: strerror(errno))))"
            )
        }
        // A failed close can mean buffered data never landed: check it.
        if writeError == nil {
            if close(fd) != 0 {
                let err = String(cString: strerror(errno))
                try? FileManager.default.removeItem(at: tmpURL)
                throw TokenStoreError.io("toml temp close failed (\(err))")
            }
        } else {
            close(fd)
        }
        if let writeError {
            try? FileManager.default.removeItem(at: tmpURL)
            throw writeError
        }
        let renamed = try tmpPath.withCheckedCString { tmp in
            try url.path.withCheckedCString { dst in rename(tmp, dst) }
        }
        guard renamed == 0 else {
            let err = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: tmpURL)
            throw TokenStoreError.io("toml replace failed (\(err))")
        }
        // Best-effort directory fsync so the rename itself survives a
        // crash (failure here is not fatal: the file bytes are already
        // durable, only the directory entry could roll back to the
        // previous — also valid — credential generation).
        dir.path.withCString { cDir in
            let dfd = open(cDir, O_RDONLY)
            if dfd >= 0 {
                _ = fsync(dfd)
                close(dfd)
            }
        }
    }

    private func tombstoneURL(profile: String) -> URL {
        configDir.appendingPathComponent(
            TomlConfig.fileName(profile: profile) + ".logout"
        )
    }

    private func readTombstone(profile: String) -> Tombstone? {
        guard let text = try? String(
            contentsOf: tombstoneURL(profile: profile), encoding: .utf8
        ) else { return nil }
        // "v1 <generation> absent" | "v1 <generation> <size> <mtime>"
        let parts = text.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).split(separator: " ")
        guard parts.count >= 3, parts[0] == "v1",
              let gen = UInt64(parts[1])
        else { return nil }
        if parts[2] == "absent", parts.count == 3 {
            return Tombstone(generation: gen, size: nil, mtime: nil)
        }
        guard parts.count == 4,
              let size = UInt64(parts[2]),
              let mtime = Double(parts[3])
        else { return nil }
        return Tombstone(generation: gen, size: size, mtime: mtime)
    }

    private func writeTombstone(profile: String, fp: Fingerprint?) throws {
        // The config dir may never have existed (a never-created
        // nondefault profile has no parent dir): create it so sign-out
        // never reports failure with credentials already dropped.
        try FileManager.default.createDirectory(
            at: configDir, withIntermediateDirectories: true
        )
        let prior = readTombstone(profile: profile)?.generation ?? 0
        let (gen, overflow) = prior.addingReportingOverflow(1)
        let generation = overflow ? UInt64.max : gen
        let body: String
        if let fp {
            body = "v1 \(generation) \(fp.size) \(fp.mtime.timeIntervalSince1970)"
        } else {
            body = "v1 \(generation) absent"
        }
        do {
            try Data(body.utf8).write(
                to: tombstoneURL(profile: profile), options: .atomic
            )
        } catch {
            throw TokenStoreError.io("logout marker write failed: \(error)")
        }
    }

    private func removeTombstone(profile: String) {
        try? FileManager.default.removeItem(at: tombstoneURL(profile: profile))
    }

    private func isNotFound(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain,
           ns.code == NSFileNoSuchFileError
        {
            return true
        }
        return ns.domain == NSPOSIXErrorDomain && ns.code == ENOENT
    }

    public func clear(profile: String) throws {
        let name = TomlConfig.normalize(profile)
        let key = TomlConfig.fileKey(profile: name)
        let guardLock = Self.profileLock(key)
        guardLock.lock()
        defer { guardLock.unlock() }
        try blob.clear(profile: name)
        if name.compare(
            TomlConfig.defaultProfile, options: .caseInsensitive
        ) == .orderedSame {
            // Default keeps a cleared file (matches Rust sign-out).
            try writeTOML(TokenSlots.cleared(), profile: name)
        } else if FileManager.default.fileExists(
            atPath: fileURL(profile: name).path
        ) {
            do {
                try FileManager.default.removeItem(at: fileURL(profile: name))
            } catch {
                // Only "already gone" is a success; anything else (denied,
                // locked) must fail loudly so sign-out never reports clean
                // with credentials still on disk.
                if !isNotFound(error) {
                    throw TokenStoreError.io("toml delete failed: \(error)")
                }
            }
        }
        // Record what the file looked like at logout so an identical stale
        // copy can never be re-imported; any later change releases it.
        try writeTombstone(profile: name, fp: fingerprint(profile: name))
        lock.lock()
        lastSeen[key] = fingerprint(profile: name)
        lock.unlock()
    }

    public func status(profile: String) -> StatusResponse {
        TokenStatus.summarize(load(profile: profile), now: now())
    }
}
