// ReauthPrompt.swift — one expired-session prompt for every surface
// (UI-SPEC §6 error panes; AUTH-UX). The core reports an expired
// session as a raw string (`failed("messages: Stored session expired
// (stored session expired (refresh token rejected: AADSTS...); ...");
// Trace ID ... Correlation ID ...`) built for logs and the CLI, never
// for the screen. These panes show a short human sentence plus the
// app's existing sign-in flow instead. Nothing here prints tokens:
// the raw text is matched, never rendered.
import Foundation

/// What a core/auth error string reports, classified for recovery UI.
/// Re-sign-in fixes only expired credentials: consent and policy
/// failures arrive in the same FFI string shape (and consent failures
/// even share the `invalid_grant` code), so they are told apart here
/// instead of sending every AADSTS code to the sign-in sheet.
enum AuthFailure: Equatable, Sendable {
    /// Credentials are gone (expired/revoked refresh): sign in again.
    case expiredCredentials
    /// A grant is missing (user or admin consent): signing in again
    /// changes nothing; the grant must land first.
    case needsConsent
    /// Policy denies it (assignment, device, conditional access, MFA):
    /// retrying the same call cannot succeed.
    case accessDenied
    /// Anything else: a generic, redacted error.
    case other
}

/// The expired-session prompt shared by every error pane.
enum ReauthPrompt {
    /// Short human sentence shown in place of the raw core error.
    static let message = "Your sign-in expired. Sign in again to continue."
    /// Launches the app's existing sign-in sheet (device-code flow).
    static let signInTitle = "Sign In Again"
    /// Retried load, unchanged.
    static let retryTitle = "Try Again"
    /// A grant is missing: re-sign-in is not the fix.
    static let needsConsentMessage =
        "This needs extra permission first (your admin may have to approve it). Try again after it is granted."
    /// Policy denies the call: retrying it cannot succeed.
    static let accessDeniedMessage =
        "Your account isn't allowed to do this. Contact your admin, then try again."

    /// Classify a core/auth error string for recovery UI. Consent and
    /// policy arms run first: those failures can also carry
    /// `invalid_grant` (consent) or an `AADSTS` subcode, so testing the
    /// expired arms first would misroute them to the sign-in sheet.
    /// The match is deliberately textual: the FFI envelope carries the
    /// error as a plain string, so the typed `ReauthRequired` marker
    /// cannot cross it.
    static func classify(_ text: String) -> AuthFailure {
        let t = text.lowercased()
        if t.contains("aadsts65001") || t.contains("aadsts90094") || t.contains("aadsts90095")
            || t.contains("consent_required") || t.contains("admin_consent")
        {
            return .needsConsent
        }
        if t.contains("aadsts50105") || t.contains("aadsts53003")
            || t.contains("aadsts50076") || t.contains("aadsts50079") || t.contains("aadsts700016")
        {
            return .accessDenied
        }
        if t.contains("session expired") || t.contains("invalid_grant")
            || Self.expiredCode(in: t)
        {
            return .expiredCredentials
        }
        return .other
    }

    /// True when a core error string is an expired-session report.
    /// Each expired arm names a distinct producer:
    /// - "session expired": the Rust wrap chain (single-wrapped since
    ///   AUTH-UX; matched loosely so a future re-wrap still prompts
    ///   instead of leaking).
    /// - "invalid_grant": the `is_reauth_required` substring fallback
    ///   in `rust/ost/src/auth/oauth.rs`.
    /// - expired IdP codes (e.g. AADSTS70043): a rejected refresh
    ///   detail. Consent/policy codes are classified before this arm,
    ///   so they never prompt.
    static func isReauth(_ text: String) -> Bool {
        classify(text) == .expiredCredentials
    }

    /// Known expired/revoked-credential IdP codes: dead refresh tokens
    /// (70043/70044/70008), an expired grant the user must renew
    /// interactively (50058/50173), and an expired token signature
    /// (700082). Unknown codes stay `.other` (redacted, not prompted).
    private static let expiredCodes = ["aadsts70043", "aadsts70044", "aadsts70008",
                                       "aadsts50058", "aadsts50173", "aadsts700082"]

    private static func expiredCode(in lowercased: String) -> Bool {
        expiredCodes.contains { lowercased.contains($0) }
    }

    /// Protocol/session fragments that must never reach the screen.
    /// The prompt renders only `message`; this list pins what it
    /// replaces (guard: ReauthPromptGuardTests).
    /// - AADSTS: raw IdP error codes with tenant detail.
    /// - Trace ID / Correlation ID: log correlation, not user text.
    /// - teams-cli: a CLI command, meaningless in the app.
    static let neverRender = ["AADSTS", "Trace ID", "Correlation ID", "teams-cli"]

    /// Redact a non-expired error for display, independently of which
    /// recovery UI it gets: IdP codes become a plain phrase, log
    /// correlation IDs are dropped, and CLI invocations read as the app.
    static func sanitized(_ text: String) -> String {
        var out = text
        func replace(_ pattern: String, with template: String) {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return }
            let range = NSRange(out.startIndex ..< out.endIndex, in: out)
            out = re.stringByReplacingMatches(in: out, range: range, withTemplate: template)
        }
        replace(#"\baadsts[0-9]*\b"#, with: "a sign-in error")
        replace(#"\b(trace|correlation)[\s_]*id\s*:?\s*[0-9a-f\-]{8,}\b"#, with: "")
        replace(#"\bteams-cli\b"#, with: "the app")
        // Collapse gaps the dropped IDs leave behind.
        if let re = try? NSRegularExpression(pattern: #"[ \t]{2,}"#) {
            let range = NSRange(out.startIndex ..< out.endIndex, in: out)
            out = re.stringByReplacingMatches(in: out, range: range, withTemplate: " ")
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Posts when a pane's Sign In Again button fires; the shell observes
/// it and presents the existing sign-in sheet. A notification (not a
/// sheet request) because the sign-in sheet is an AppKit controller
/// owned by the window controller, outside section-sheet routing.
extension Notification.Name {
    static let showSignIn = Notification.Name("bt.showSignIn")
}
