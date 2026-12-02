// DemoUIStorage.swift — one injected UI-layer defaults for `--demo`.
//
// The core's stores already take an injected `UserDefaults` (AppState
// hands them one shared `MemoryDefaults` in demo). The UI layer kept
// reading `.standard` directly: calendar view memory, navigator
// persistence, rail pins, catalog seed flags, reaction recents, and
// window frame autosaves. Every site below reads `DemoUIStorage.shared`
// instead: `.standard` in live runs, one process-local `MemoryDefaults`
// in demo (installed once by `AppSettings.useDemoStorage()`), so demo
// and evidence runs never read or write the person's real domain —
// including child windows. `reactionsAccountID` matches the recorder
// the demo core installs (`"demo"`; live keeps the legacy default).
import Foundation

/// UI-layer defaults routing (demo isolation, message §10).
public enum DemoUIStorage {
    /// The defaults UI persistence sites use: `.standard` live, one
    /// in-memory `MemoryDefaults` for the whole demo run.
    public static var shared: UserDefaults = .standard
    /// True once demo storage is installed (tests set it directly).
    public static var inDemo: Bool = false
    /// Account ID reaction recents load/record under (`"demo"` in demo).
    public static var reactionsAccountID: String = AccountProfile.defaultID

    /// Install the demo stores (idempotent; called once per launch).
    public static func activateDemo() {
        if !inDemo {
            shared = MemoryDefaults()
            inDemo = true
            reactionsAccountID = "demo"
        }
    }

    /// Restore live routing (tests only).
    public static func reset() {
        shared = .standard
        inDemo = false
        reactionsAccountID = AccountProfile.defaultID
    }
}
