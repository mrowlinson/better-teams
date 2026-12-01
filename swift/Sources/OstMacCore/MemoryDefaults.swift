// MemoryDefaults.swift — core-b demo-leak sweep: a process-local,
// in-memory `UserDefaults` for `--demo`.
//
// Demo mode must never read or write the person's real preferences.
// Most stores already take `defaults: UserDefaults`; AppState hands every
// one of them the same `MemoryDefaults` instance in demo, so demo state
// behaves like real defaults for the run (stores sharing a key see each
// other's writes) and vanishes on quit. Nothing is ever written to disk:
// the backing suite is a unique throwaway name that no override lets a
// write reach, and every read/write accessor is overridden.
import Foundation

/// In-memory `UserDefaults`: reads and writes a dictionary, never the
/// preferences daemon. Thread-safe by lock (stores read it from detached
/// tasks), but deliberately NOT `Sendable`: `UserDefaults` inheritance
/// makes that conformance unavailable, and re-declaring it risks races.
///
/// Aliasing is closed on both sides: every stored value is an immutable
/// shallow snapshot (copy-on-store), every returned collection is copied
/// again (copy-on-return), non-plist values are rejected, and the
/// remaining mutating `UserDefaults` entry points (KVC `setValue`,
/// volatile/persistent domains, suites, `synchronize`) are overridden so
/// they cannot bypass the lock or reach the real suite.
public final class MemoryDefaults: UserDefaults {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var registered: [String: Any] = [:]

    /// Suite name marker (tests assert demo stores carry it).
    public static let suitePrefix = "bt.demo.memory."

    public init() {
        // A unique suite so any accessor Foundation adds later reads an
        // empty domain, never `.standard`. Writes never reach it.
        super.init(suiteName: Self.suitePrefix + UUID().uuidString)!
    }

    /// True for the in-memory demo defaults (test + audit helper).
    public static func isMemory(_ defaults: UserDefaults?) -> Bool {
        defaults == nil || defaults is MemoryDefaults
    }

    // MARK: - Snapshot helper

    /// Immutable shallow snapshot of a plist value; nil when non-plist
    /// (the write is then rejected). Scalars are value types (already
    /// copied on store); `URL` folds to its string form like the typed
    /// setter; collections go through `.copy()` so a caller-held
    /// `NSMutableArray`/`NSMutableDictionary` cannot alias the store.
    private static func frozenCopy(_ value: Any) -> Any? {
        if let url = value as? URL { return url.absoluteString }
        switch value {
        case is String, is NSNumber, is Date, is Data:
            return value
        case let v as NSArray:
            return v.copy()
        case let v as NSDictionary:
            guard v.allKeys.allSatisfy({ $0 is String }) else { return nil }
            return v.copy()
        default:
            return nil
        }
    }

    // MARK: - Core accessors

    public override func object(forKey defaultName: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        guard let v = values[defaultName] ?? registered[defaultName] else { return nil }
        // Copy-on-return: a stored collection never escapes by reference.
        return Self.frozenCopy(v) ?? v
    }

    public override func set(_ value: Any?, forKey defaultName: String) {
        lock.lock()
        defer { lock.unlock() }
        // Copy-on-store: the store never keeps a caller-owned reference.
        guard let value else { values.removeValue(forKey: defaultName); return }
        guard let frozen = Self.frozenCopy(value) else { return } // reject non-plist
        values[defaultName] = frozen
    }

    public override func removeObject(forKey defaultName: String) {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: defaultName)
    }

    public override func register(defaults registrationDictionary: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        for (k, v) in registrationDictionary {
            if let frozen = Self.frozenCopy(v) { registered[k] = frozen }
        }
    }

    public override func dictionaryRepresentation() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var out: [String: Any] = [:]
        for (k, v) in registered.merging(values, uniquingKeysWith: { _, new in new }) {
            out[k] = Self.frozenCopy(v) ?? v
        }
        return out
    }

    // MARK: - Bypass blockers (all other mutating entry points)

    /// KVC writes route through the locked `set` (nil removes).
    public override func setValue(_ value: Any?, forKey key: String) {
        set(value, forKey: key)
    }

    /// Volatile/persistent domains and suites are blocked: demo state
    /// lives only in `values`/`registered`, never in a real domain.
    public override func setVolatileDomain(_ domain: [String: Any], forName domainName: String) {}
    public override func removeVolatileDomain(forName domainName: String) {}
    public override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {}
    public override func removePersistentDomain(forName domainName: String) {}
    public override func addSuite(named suiteName: String) {}
    public override func removeSuite(named suiteName: String) {}

    /// Nothing to flush (in-memory); report success.
    @discardableResult
    public override func synchronize() -> Bool { true }

    // MARK: - Typed setters (route through set(_:forKey:))

    public override func set(_ value: Int, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    public override func set(_ value: Float, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    public override func set(_ value: Double, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    public override func set(_ value: Bool, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    public override func set(_ url: URL?, forKey defaultName: String) { set(url?.absoluteString as Any?, forKey: defaultName) }

    // MARK: - Typed getters (route through object(forKey:))

    public override func string(forKey defaultName: String) -> String? {
        switch object(forKey: defaultName) {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    public override func array(forKey defaultName: String) -> [Any]? {
        object(forKey: defaultName) as? [Any]
    }

    public override func dictionary(forKey defaultName: String) -> [String: Any]? {
        object(forKey: defaultName) as? [String: Any]
    }

    public override func data(forKey defaultName: String) -> Data? {
        object(forKey: defaultName) as? Data
    }

    public override func stringArray(forKey defaultName: String) -> [String]? {
        object(forKey: defaultName) as? [String]
    }

    public override func integer(forKey defaultName: String) -> Int {
        number(defaultName)?.intValue ?? 0
    }

    public override func float(forKey defaultName: String) -> Float {
        number(defaultName)?.floatValue ?? 0
    }

    public override func double(forKey defaultName: String) -> Double {
        number(defaultName)?.doubleValue ?? 0
    }

    public override func bool(forKey defaultName: String) -> Bool {
        if let s = object(forKey: defaultName) as? String {
            return ["yes", "true", "1"].contains(s.lowercased())
        }
        return number(defaultName)?.boolValue ?? false
    }

    public override func url(forKey defaultName: String) -> URL? {
        switch object(forKey: defaultName) {
        case let u as URL: return u
        case let s as String: return URL(string: s)
        default: return nil
        }
    }

    private func number(_ key: String) -> NSNumber? {
        switch object(forKey: key) {
        case let n as NSNumber: return n
        case let s as String: return Double(s).map { NSNumber(value: $0) }
        default: return nil
        }
    }
}
