// DemoGate.swift — keeps demo fixtures out of live mode.
//
// Two halves:
// - `DemoGate` is a capability only a `--demo` launch can mint (its
//   init is fileprivate). Demo seeding entry points that write into a
//   store the live app also uses take one, so live code cannot call
//   them without first claiming a demo launch.
// - `DemoFixture.scrubLive` removes demo fixture ids that earlier demo
//   runs persisted into the real defaults domain (before demo moved to
//   in-memory defaults). A live launch runs it once before any store
//   loads, so no section can restore a stale demo row, selection or pin.
//
// Threading: pure values; `scrubLive` touches only the defaults passed.
import Foundation

/// Proof that this process launched in demo mode.
public struct DemoGate: Sendable, Equatable {
    fileprivate init() {}

    /// The gate for a launch: non-nil only when `args` carry `--demo`.
    public static func launch(args: [String]) -> DemoGate? {
        args.contains("--demo") ? DemoGate() : nil
    }
}

public enum DemoFixture {
    /// Demo chat/channel name for display fallbacks; always nil in live
    /// mode (a live id never resolves through fixtures).
    public static func name(for id: String, demo: Bool) -> String? {
        demo ? DemoData.name(for: id) : nil
    }

    /// Demo chat group flag for display fallbacks; nil in live mode.
    public static func isGroup(_ id: String, demo: Bool) -> Bool? {
        demo ? DemoData.chats.first { $0.id == id }?.is_group : nil
    }

    /// True for a demo fixture id: a whole id (no whitespace) with a
    /// `:`/`/`-separated component that starts with `demo-`
    /// (`demo-2`, `mention:demo-showcase:sc-1`, `missedCall:-:demo-missed`).
    /// Real Teams ids (`19:…`, `48:…`, `8:orgid:…`, GUIDs) never match.
    public static func isFixtureID(_ s: String) -> Bool {
        guard s.count <= 256, s.contains("demo-"),
              !s.contains(where: { $0.isWhitespace })
        else { return false }
        return s.split(whereSeparator: { $0 == ":" || $0 == "/" }).contains { part in
            part.hasPrefix("demo-") && part.count > 5
        }
    }

    /// True for a fixtures identity value: a whole id with no
    /// whitespace that is fixture-shaped (`isFixtureID`) or one of
    /// the fixture ids the shape check misses — the exact `demo`
    /// root and the special churn meeting id (`DemoData.isDemoID`
    /// covers both). Free text (`demo-day notes`, a `demo-plan`
    /// template title) never matches: identity fields only.
    public static func isIdentityFixture(_ s: String) -> Bool {
        guard !s.isEmpty, !s.contains(where: { $0.isWhitespace }) else { return false }
        return isFixtureID(s) || DemoData.isDemoID(s)
    }

    // MARK: - A12 versioned live-fixture migration

    /// Current migration version. Bump when the known-keys table or
    /// an identity rule changes; the migration re-runs once per
    /// version. History: v1 replaces the generic scan-all scrub,
    /// which deleted real content (any nested `demo-` string dropped
    /// a whole row) and missed exact fixture ids.
    public static let liveFixtureMigrationVersion = 1
    static let migrationVersionKey = "om.liveFixtureMigration"
    static let migrationBackupKeyPrefix = "om.liveFixtureBackup."
    static func backupKey(for key: String) -> String {
        "\(migrationBackupKeyPrefix)v\(liveFixtureMigrationVersion).\(key)"
    }

    enum LiveMigrationRule: Sendable {
        /// A bare stored id: remove the key when the value is a fixture.
        case bareID
        /// A plist id array: strip fixture ids, keep the rest.
        case idArray
        /// A JSON/plist row array: drop rows whose identity field is
        /// a fixture id; rows are otherwise preserved byte-for-byte
        /// (unrelated text never drops a row).
        case rowArray(idFields: [String])
        /// A JSON nav snapshot: strip fixture ids from `path` arrays
        /// only; every other value is preserved.
        case navPaths
    }

    struct LiveMigrationSpec: Sendable {
        /// Base key; matches the key itself and per-account suffixed
        /// variants (`base` + `.` + account id).
        let baseKey: String
        let rule: LiveMigrationRule
    }

    /// Known keys that may hold stale demo ids from old demo runs
    /// (before demo moved to in-memory defaults). Unknown keys are
    /// never touched. Extend with a version bump, never silently.
    static let liveMigrationSpecs: [LiveMigrationSpec] = [
        .init(baseKey: ActivityStore.defaultsKey, rule: .rowArray(idFields: ["chatID", "id"])),
        .init(baseKey: SavedMessages.defaultsKey, rule: .rowArray(idFields: ["chatID", "id"])),
        .init(baseKey: UserPinStore.defaultsKey, rule: .idArray),
        .init(baseKey: "bt.nav", rule: .navPaths),
        .init(baseKey: "selectedChatID", rule: .bareID),
    ]

    static func migrationSpec(for key: String) -> LiveMigrationSpec? {
        liveMigrationSpecs.first {
            key == $0.baseKey || key.hasPrefix($0.baseKey + ".")
        }
    }

    /// Versioned, run-once migration over known keys and identity
    /// fields only. Backs up each present known key before rewriting
    /// it (recoverable), then stamps the version. Returns the keys
    /// it rewrote or removed.
    @discardableResult
    public static func migrateLiveFixtures(_ defaults: UserDefaults) -> [String] {
        if defaults.integer(forKey: migrationVersionKey) >= liveFixtureMigrationVersion { return [] }
        defer { defaults.set(liveFixtureMigrationVersion, forKey: migrationVersionKey) }
        var touched: [String] = []
        for key in defaults.dictionaryRepresentation().keys.sorted() {
            guard let spec = migrationSpec(for: key),
                  let value = defaults.object(forKey: key),
                  let clean = scrubbedKnownValue(value, rule: spec.rule),
                  !plistEqual(clean, value)
            else { continue }
            // Recoverable backup: the pre-migration value, kept once.
            if defaults.object(forKey: backupKey(for: key)) == nil {
                defaults.set(value, forKey: backupKey(for: key))
            }
            if clean is NSNull {
                defaults.removeObject(forKey: key)
            } else {
                defaults.set(clean, forKey: key)
            }
            touched.append(key)
        }
        return touched.sorted()
    }

    /// Scrub one known-key value; nil-wrapped `NSNull` = remove the
    /// key. Returns nil when the value is already clean (byte-identical
    /// keys are never rewritten, so `touched` stays exact).
    static func scrubbedKnownValue(_ value: Any, rule: LiveMigrationRule) -> Any? {
        switch rule {
        case .bareID:
            guard let s = value as? String, isIdentityFixture(s) else { return nil }
            return NSNull()
        case .idArray:
            guard let a = value as? [String] else { return nil }
            let clean = a.filter { !isIdentityFixture($0) }
            return clean.count == a.count ? nil : clean
        case .rowArray(let idFields):
            return scrubbedRowArray(value, idFields: idFields)
        case .navPaths:
            return scrubbedNavPaths(value)
        }
    }

    /// Drop rows whose identity field is a fixture id. JSON
    /// `Data`/`String` payloads decode, scrub, and re-encode (the
    /// original bytes are kept when nothing changes); plist arrays
    /// scrub in place.
    static func scrubbedRowArray(_ value: Any, idFields: [String]) -> Any? {
        if let data = value as? Data {
            guard let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
                  let rows = json as? [Any]
            else { return nil }
            let clean = rows.filter { !rowIsFixture($0, idFields: idFields) }
            guard clean.count != rows.count else { return nil }
            return (try? JSONSerialization.data(withJSONObject: clean, options: [.fragmentsAllowed])) ?? data
        }
        if let s = value as? String, let data = s.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
           let rows = json as? [Any]
        {
            let clean = rows.filter { !rowIsFixture($0, idFields: idFields) }
            guard clean.count != rows.count else { return nil }
            guard let out = try? JSONSerialization.data(withJSONObject: clean, options: [.fragmentsAllowed]),
                  let text = String(data: out, encoding: .utf8)
            else { return nil }
            return text
        }
        if let rows = value as? [Any] {
            let clean = rows.filter { !rowIsFixture($0, idFields: idFields) }
            guard clean.count != rows.count else { return nil }
            return clean
        }
        return nil
    }

    /// True when one of the row's identity fields holds a fixture
    /// id (activity rows: the thread `chatID` and the stable row `id`;
    /// threadless demo rows carry the fixture in `id`). Rows without
    /// those fields (or non-string values) are real — identity fields
    /// only, never nested text.
    static func rowIsFixture(_ row: Any, idFields: [String]) -> Bool {
        guard let d = row as? [String: Any] else { return false }
        return idFields.contains {
            guard let id = d[$0] as? String else { return false }
            return isIdentityFixture(id)
        }
    }

    /// Strip fixture ids from `path` arrays in a nav snapshot; every
    /// other value passes through untouched.
    static func scrubbedNavPaths(_ value: Any) -> Any? {
        let data: Data? = {
            if let d = value as? Data { return d }
            if let s = value as? String { return s.data(using: .utf8) }
            return nil
        }()
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return nil }
        let (clean, changed) = scrubbedNavJSON(json)
        guard changed else { return nil }
        guard let out = try? JSONSerialization.data(withJSONObject: clean, options: [.fragmentsAllowed]) else { return nil }
        if value is String {
            return String(data: out, encoding: .utf8) ?? out
        }
        return out
    }

    static func scrubbedNavJSON(_ json: Any) -> (Any, Bool) {
        switch json {
        case let s as String:
            return (s, false) // bare strings are judged by the caller
        case let a as [Any]:
            var changed = false
            let clean = a.map { (e: Any) -> Any in
                let (c, ch) = scrubbedNavJSON(e)
                changed = changed || ch
                return c
            }
            return (clean, changed)
        case let d as [String: Any]:
            var changed = false
            var out: [String: Any] = [:]
            for (k, v) in d {
                if k == "path", let ids = v as? [String] {
                    let clean = ids.filter { !isIdentityFixture($0) }
                    changed = changed || clean.count != ids.count
                    out[k] = clean
                } else {
                    let (c, ch) = scrubbedNavJSON(v)
                    changed = changed || ch
                    out[k] = c
                }
            }
            return (out, changed)
        default:
            return (json, false)
        }
    }

    /// Plist structural equality (byte-identical keys stay untouched).
    static func plistEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        switch (lhs, rhs) {
        case (let l as String, let r as String): return l == r
        case (let l as Data, let r as Data): return l == r
        case (let l as [Any], let r as [Any]):
            guard l.count == r.count else { return false }
            return zip(l, r).allSatisfy(plistEqual)
        case (let l as [String: Any], let r as [String: Any]):
            guard Set(l.keys) == Set(r.keys) else { return false }
            return l.keys.allSatisfy { plistEqual(l[$0]!, r[$0]!) }
        case (let l as NSNumber, let r as NSNumber): return l == r
        default: return false
        }
    }
}
