// SharedFileLink.swift — om-i1-links lane: copy-link helpers for Shared
// rows. Fetch + pasteboard write live in SharedFilesStore.shareLink
// (injected link/copy seams). ui-purge: the copy-link button view was
// deleted with the old UI.
import Foundation

/// Copy-link helpers. No view or FFI code.
public enum SharedFileLink {
    /// createLink only mints view links (Graph `type: view`; edit links
    /// are not offered), so permission is a fixed key component.
    public static let permission = "view"

    /// Scope normalization (mirrors core `normalize_link_scope`:
    /// `anonymous`/`anyone` stay anonymous, everything else —
    /// including blank/unknown — is organization).
    public static func normalizeScope(_ scope: String) -> String {
        switch scope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "anonymous", "anyone": "anonymous"
        default: "organization"
        }
    }

    /// Scoped cache key: account + drive + item + permission + scope.
    /// Never the bare file id: an anonymous link must not satisfy an
    /// organization ask (or vice versa), nor cross accounts.
    public static func cacheKey(account: String?, drive: String, item: String, scope: String) -> String {
        "\(account ?? "")\n\(drive)\n\(item)\n\(permission)\n\(normalizeScope(scope))"
    }

    /// Stable fabricated link for demo rows (offline, no core).
    public static func demoLink(for fileID: String) -> String {
        "https://demo.sharepoint.local/:i:/r/\(fileID)?sharing=org"
    }
}

