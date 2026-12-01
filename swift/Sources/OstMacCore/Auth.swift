// Auth.swift — om-authux lane: device-code sign-in state machine.
//
// Happy path: signedOut -> starting -> code -> polling -> signedIn.
// The persisted session (tokens on disk) is reused across launches:
// refreshStatus() on appear lands on signedIn without any network.
// Expiry path: signedIn -> expired -> refreshing -> signedIn | refreshFailed.
// Browser fallback (om-pwauth): signedOut/expired/error -> starting ->
// browser -> browserWorking -> signedIn (MFA/SSO tenants where the
// device-code flow fails).
// Any failure -> error, with retry() re-entering the matching step.
//
// All core calls are injected (default = live RustCore) so tests drive the
// full machine without network, browser, or pasteboard.
import AppKit
import Combine
import Foundation

/// Device-code session info from the core's device_start.
public struct AuthCodeInfo: Equatable, Sendable {
    public let session: String
    public let verificationURI: String
    public let userCode: String
    public let message: String
    public let expiresIn: Int
    public let interval: Int

    public init(
        session: String, verificationURI: String, userCode: String,
        message: String, expiresIn: Int, interval: Int
    ) {
        self.session = session
        self.verificationURI = verificationURI
        self.userCode = userCode
        self.message = message
        self.expiresIn = expiresIn
        self.interval = interval
    }

    public init(_ d: DeviceStart) {
        self.init(
            session: d.session, verificationURI: d.verification_uri,
            userCode: d.user_code, message: d.message,
            expiresIn: d.expires_in, interval: d.interval)
    }

    /// Canned info for demo states (screenshots) and previews. Never core.
    public static let demo = AuthCodeInfo(
        session: "dc-demo-1",
        verificationURI: "https://microsoft.com/devicelogin",
        userCode: "ABCD-1234",
        message: "To sign in, use a web browser to open the page and enter the code.",
        expiresIn: 900, interval: 5)
}

/// Browser-capture session info from the core's authcode_start.
public struct AuthBrowserInfo: Equatable, Sendable {
    public let session: String
    public let authorizeURL: String
    public let redirectURI: String

    public init(session: String, authorizeURL: String, redirectURI: String) {
        self.session = session
        self.authorizeURL = authorizeURL
        self.redirectURI = redirectURI
    }

    public init(_ d: AuthCodeStart) {
        self.init(
            session: d.session, authorizeURL: d.authorize_url,
            redirectURI: d.redirect_uri)
    }

    /// Canned info for demo states (screenshots) and previews. Never core.
    /// The authorize URL is fake: the demo webview never loads it.
    public static let demo = AuthBrowserInfo(
        session: "ba-demo-1",
        authorizeURL: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize?demo=1",
        redirectURI: "https://login.microsoftonline.com/common/oauth2/nativeclient")
}

/// Every sign-in UI state. `polling` carries the attempt count for the view.
public enum AuthState: Equatable, Sendable {
    case unknown
    case signedOut
    case starting
    case code(AuthCodeInfo)
    case polling(AuthCodeInfo, attempts: Int)
    case browser(AuthBrowserInfo)
    case browserWorking(AuthBrowserInfo)
    case signedIn
    case signingOut
    case expired
    case refreshing
    case refreshFailed(String)
    case error(String)
}

extension AuthState {
    /// True only for signedIn. The main-window gate, the feed/chats
    /// sequencing, and Settings all key off this (single source).
    public var isSignedIn: Bool {
        if case .signedIn = self { return true }
        return false
    }

    /// Main-window content gate. Demo mode bypasses (caller-side).
    public var allowsContent: Bool { isSignedIn }
}

/// Where error(_)'s "Try again" re-enters. (Refresh failures surface as
/// refreshFailed with their own retry button, never as error.)
public enum AuthRetry: Equatable, Sendable {
    case signIn
    case status
    case signOut
    case browser
}

@MainActor
public final class AuthViewModel: ObservableObject {
    public typealias StatusFn = @Sendable () throws -> StatusResponse
    public typealias StartFn = @Sendable () throws -> DeviceStart
    public typealias PollFn = @Sendable (String) throws -> DevicePoll
    public typealias RefreshFn = @Sendable () throws -> RefreshResponse
    public typealias SignOutFn = @Sendable () throws -> SignOutResponse
    public typealias OpenURLFn = @Sendable (URL) -> Bool
    public typealias CopyFn = @Sendable (String) -> Void
    public typealias BrowserStartFn = @Sendable () throws -> AuthCodeStart
    public typealias BrowserCompleteFn = @Sendable (String, String) throws -> AuthCodeComplete
    public typealias BrowserCancelFn = @Sendable (String) throws -> AuthCodeCancel

    @Published public private(set) var state: AuthState = .unknown
    @Published public private(set) var copied = false
    @Published public private(set) var status: StatusResponse?
    public private(set) var isDemo = false
    /// Account profile this VM signs in (d1-accounts: one VM per
    /// account). "default" = the legacy single-account profile.
    public private(set) var profile: String
    /// Where error(_)'s retry goes. Updated on every failure.
    public private(set) var errorRetry: AuthRetry = .signIn
    /// Gate mirror of state (single source; AppState subscribes to $state).
    public var isSignedIn: Bool { state.isSignedIn }
    /// Overrides the core's poll interval (tests set 3600 + drive pollOnce).
    public var pollIntervalOverride: TimeInterval?

    private var statusFn: StatusFn
    private var startFn: StartFn
    private var pollFn: PollFn
    private var refreshFn: RefreshFn
    private var signOutFn: SignOutFn
    private var openURLFn: OpenURLFn
    private var copyFn: CopyFn
    private var browserStartFn: BrowserStartFn
    private var browserCompleteFn: BrowserCompleteFn
    private var browserCancelFn: BrowserCancelFn
    private var pollTask: Task<Void, Never>?
    private var stateBeforeSignIn: AuthState?
    /// Session ownership: bumped on every cancel/repoint/replace so a
    /// late completion from a superseded profile or attempt never
    /// publishes. Each async flow captures the generation before its
    /// first await and re-checks it before touching published state.
    private var flowGeneration = 0

    /// Default URL opener. No-op (returns false) under XCTest so tests never
    /// launch the owner's real browser; NSWorkspace.shared.open in production.
    /// Public: Swift requires default-argument callees of a public init to be public.
    public nonisolated static let defaultOpenURL: OpenURLFn = { url in
        if NSClassFromString("XCTestCase") != nil { return false }
        return TeamsLinkRouter.open(url)
    }

    public init(
        profile: String = AccountProfile.defaultID,
        status: StatusFn? = nil,
        start: StartFn? = nil,
        poll: PollFn? = nil,
        refresh: RefreshFn? = nil,
        signOut: SignOutFn? = nil,
        openURL: OpenURLFn? = nil,
        copy: CopyFn? = nil,
        browserStart: BrowserStartFn? = nil,
        browserComplete: BrowserCompleteFn? = nil,
        browserCancel: BrowserCancelFn? = nil
    ) {
        let p = profile
        self.profile = p
        self.statusFn = status ?? { try RustCore.status(profile: p) }
        self.startFn = start ?? { try RustCore.deviceStart(profile: p) }
        self.pollFn = poll ?? { try RustCore.devicePoll(session: $0) }
        self.refreshFn = refresh ?? { try RustCore.refresh(profile: p) }
        self.signOutFn = signOut ?? { try RustCore.signOut(profile: p) }
        self.openURLFn = openURL ?? AuthViewModel.defaultOpenURL
        self.copyFn = copy ?? { code in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        }
        self.browserStartFn = browserStart ?? { try RustCore.browserStart(profile: p) }
        self.browserCompleteFn = browserComplete ?? {
            try RustCore.browserComplete(session: $0, callback: $1)
        }
        self.browserCancelFn = browserCancel ?? {
            try RustCore.browserCancel(session: $0)
        }
    }

    /// Read-only status check (no network): reuses the persisted session.
    /// Never clobbers a sign-in flow in progress on this VM (an
    /// account-wide `refreshAll` sweep hits every VM, including one
    /// showing a device code or a browser page). Flow completions land
    /// through `refreshStatusAfterFlow`, which skips this gate.
    public func refreshStatus() async {
        if isDemo { return }
        guard !isFlowActive else { return }
        await refreshStatusAfterFlow()
    }

    /// An in-progress sign-in/out/refresh operation owns `state` until
    /// it lands; an external status read must not publish over it.
    private var isFlowActive: Bool {
        switch state {
        case .starting, .code, .polling, .browser, .browserWorking,
             .signingOut, .refreshing:
            return true
        default:
            return false
        }
    }

    private func refreshStatusAfterFlow() async {
        if isDemo { return }
        let fn = statusFn
        let gen = flowGeneration
        do {
            let st = try await Task.blocking { try fn() }.value
            guard gen == flowGeneration else { return }
            status = st
            state = Self.classify(st)
        } catch {
            guard gen == flowGeneration else { return }
            errorRetry = .status
            state = .error(Self.message(for: error))
        }
    }

    public static func classify(_ st: StatusResponse) -> AuthState {
        if st.signed_in { return .signedIn }
        if st.tokens.aad.present, st.tokens.aad.expired { return .expired }
        return .signedOut
    }

    /// Begin device-code flow: starting -> code | error.
    public func signIn() async {
        if isDemo { return }
        switch state {
        case .starting, .code, .polling, .browser, .browserWorking,
             .refreshing, .signingOut: return
        default: break
        }
        stopPolling()
        flowGeneration += 1
        let gen = flowGeneration
        stateBeforeSignIn = state
        state = .starting
        copied = false
        browserOpenFailed = false
        let fn = startFn
        do {
            let d = try await Task.blocking { try fn() }.value
            guard gen == flowGeneration else {
                // A superseded start still allocated a live pending
                // session: drop it so it can never complete late into
                // the replacement.
                DeviceAuth.Sessions.remove(d.session)
                return
            }
            state = .code(AuthCodeInfo(d))
        } catch {
            guard gen == flowGeneration else { return }
            errorRetry = .signIn
            state = .error(Self.message(for: error))
        }
    }

    /// Open the verification page in the browser and start polling.
    /// No-op outside code/polling (polling re-opens without resetting).
    /// A refused open still starts polling (the user may have opened
    /// the link by hand) but records `browserOpenFailed` so the view
    /// can say so explicitly instead of waiting silently.
    public func openBrowser() {
        if isDemo { return }
        switch state {
        case let .code(info):
            browserOpenFailed = !open(info.verificationURI)
            startPolling(info)
        case let .polling(info, _):
            browserOpenFailed = !open(info.verificationURI)
        default: break
        }
    }

    /// Start polling without opening the browser (user opened it manually).
    public func startChecking() {
        if isDemo { return }
        guard case let .code(info) = state else { return }
        startPolling(info)
    }

    public func copyCode() {
        let code: String? = switch state {
        case let .code(info): info.userCode
        case let .polling(info, _): info.userCode
        default: nil
        }
        guard let code else { return }
        copyFn(code)
        copied = true
    }

    /// Delay before the next poll iteration. Seeded from the start
    /// response, then updated from every pending response so backoff
    /// (slow_down / timeouts) actually slows the loop. The test override
    /// wins while set (tests drive pollOnce manually).
    private(set) var currentPollDelay: TimeInterval = 5

    /// True after `openBrowser` when the opener refused (no browser,
    /// no helper): the view says so instead of waiting silently.
    /// Cleared by every new flow and every cancel.
    @Published public private(set) var browserOpenFailed = false

    /// Single poll step. The loop calls it; tests call it directly.
    /// pending -> polling(+1); complete -> refreshStatus; fatal -> error.
    /// An expired code lands an explicit expired error (retry starts a
    /// new code), never another silent wait or a generic failure.
    public func pollOnce() async {
        if isDemo { return }
        guard case let .polling(info, attempts) = state else { return }
        if let expiry = codeExpiry, Date() >= expiry {
            stopPolling()
            codeExpiry = nil
            errorRetry = .signIn
            state = .error("That code expired. Start over for a new one.")
            return
        }
        let fn = pollFn
        let gen = flowGeneration
        do {
            let p = try await Task.blocking { try fn(info.session) }.value
            guard gen == flowGeneration,
                  case let .polling(current, _) = state,
                  current.session == info.session
            else { return }
            if p.status == "complete" {
                stopPolling()
                await refreshStatusAfterFlow()
            } else {
                if pollIntervalOverride == nil, let iv = p.interval {
                    // Per-iteration cadence (RFC 8628 §3.5): the server's
                    // latest interval — including slow_down backoff — sets
                    // the next sleep. Clamped so a hostile value cannot
                    // stall the loop past the code's own expiry handling.
                    currentPollDelay = min(max(TimeInterval(iv), 1), 300)
                }
                state = .polling(info, attempts: attempts + 1)
            }
        } catch {
            guard gen == flowGeneration,
                  case let .polling(current, _) = state,
                  current.session == info.session
            else { return }
            stopPolling()
            errorRetry = .signIn
            state = .error(Self.message(for: error))
        }
    }

    /// Leave code/polling, back to wherever sign-in started. The Swift
    /// pending session is removed so a cancelled flow cannot complete
    /// late (abandoned entries are also pruned by start/poll).
    public func cancel() {
        removeDeviceSession()
        stopPolling()
        flowGeneration += 1
        copied = false
        browserOpenFailed = false
        state = stateBeforeSignIn ?? .signedOut
        stateBeforeSignIn = nil
    }

    /// Drop this VM's device-code pending session, if any. Live map
    /// (DeviceAuth.Sessions), so a repointed/replaced/cancelled flow
    /// can never complete late into the wrong profile.
    private func removeDeviceSession() {
        switch state {
        case let .code(info):
            DeviceAuth.Sessions.remove(info.session)
        case let .polling(info, _):
            DeviceAuth.Sessions.remove(info.session)
        default:
            break
        }
    }

    /// Retry a token refresh from expired/refreshFailed/error.
    public func retryRefresh() async {
        if isDemo { return }
        switch state {
        case .expired, .refreshFailed, .error: break
        default: return
        }
        state = .refreshing
        let fn = refreshFn
        let gen = flowGeneration
        do {
            let r = try await Task.blocking { try fn() }.value
            guard gen == flowGeneration else { return }
            if r.refreshed {
                await refreshStatusAfterFlow()
            } else {
                state = .refreshFailed("No refresh token stored. Sign in again.")
            }
        } catch {
            guard gen == flowGeneration else { return }
            state = .refreshFailed(Self.message(for: error))
        }
    }

    public func signOut() async {
        if isDemo { return }
        guard state != .signingOut else { return }
        // A sign-out abandons every pending session on this VM: drop
        // the device entry and best-effort-cancel the browser session
        // so neither can land after the tokens are gone.
        removeDeviceSession()
        disposeBrowserSession()
        stopPolling()
        flowGeneration += 1
        browserOpenFailed = false
        let gen = flowGeneration
        state = .signingOut
        let fn = signOutFn
        do {
            _ = try await Task.blocking { try fn() }.value
            guard gen == flowGeneration else { return }
            status = nil
            state = .signedOut
        } catch {
            guard gen == flowGeneration else { return }
            errorRetry = .signOut
            state = .error(Self.message(for: error))
        }
    }

    /// error(_)'s "Try again": re-enter the step that failed.
    public func retry() async {
        switch errorRetry {
        case .signIn: await signIn()
        case .status: await refreshStatus()
        case .signOut: await signOut()
        case .browser: await startBrowserSignIn()
        }
    }

    // MARK: - Browser-capture fallback (om-pwauth)

    /// Begin browser-capture flow: starting -> browser | error.
    /// Entry from signedOut/expired/refreshFailed/error, or as a
    /// replacement from .browser/.browserWorking (the old core session
    /// is cancelled first, below). Never from inside the device flow:
    /// cancel that first. From error the pre-failure origin is kept so
    /// cancel skips the error screen.
    public func startBrowserSignIn() async {
        if isDemo { return }
        switch state {
        case .starting, .code, .polling, .refreshing, .signingOut:
            return
        case .browser, .browserWorking:
            break // replace: dispose the prior session, then restart
        default:
            break
        }
        stopPolling()
        // Replacing a retryable browser session: drop the old core
        // session first (best-effort) so it can never complete late
        // into the replacement.
        disposeBrowserSession()
        browserOpenFailed = false
        flowGeneration += 1
        let gen = flowGeneration
        if case .error = state {
            if stateBeforeSignIn == nil { stateBeforeSignIn = .signedOut }
        } else {
            stateBeforeSignIn = state
        }
        state = .starting
        let fn = browserStartFn
        do {
            let d = try await Task.blocking { try fn() }.value
            guard gen == flowGeneration else { return }
            state = .browser(AuthBrowserInfo(d))
        } catch {
            guard gen == flowGeneration else { return }
            errorRetry = .browser
            state = .error(Self.message(for: error))
        }
    }

    /// Finish browser-capture with the intercepted callback URL:
    /// browser -> browserWorking -> refreshStatus | error.
    /// No-op outside .browser (double-redirects, late callbacks).
    public func completeBrowserSignIn(callbackURL: String) async {
        if isDemo { return }
        guard case let .browser(info) = state else { return }
        state = .browserWorking(info)
        let fn = browserCompleteFn
        let gen = flowGeneration
        do {
            let r = try await Task.blocking { try fn(info.session, callbackURL) }.value
            guard gen == flowGeneration,
                  case let .browserWorking(current) = state,
                  current.session == info.session
            else {
                // Superseded after cancel/repoint/replace: dispose the
                // returned session (best-effort) and publish nothing.
                disposeBrowserSession(session: info.session)
                return
            }
            if r.status == "complete" {
                await refreshStatusAfterFlow()
            } else {
                // The flow left .browserWorking for .error, so no
                // cancel path will ever see this session: dispose it
                // here (best-effort; the ABI keeps some failed
                // sessions alive server-side).
                disposeBrowserSession(session: info.session)
                errorRetry = .browser
                state = .error("browser sign-in returned \(r.status)")
            }
        } catch {
            guard gen == flowGeneration,
                  case let .browserWorking(current) = state,
                  current.session == info.session
            else { return }
            disposeBrowserSession(session: info.session)
            errorRetry = .browser
            state = .error(Self.message(for: error))
        }
    }

    /// The last best-effort core cancel `cancelBrowser` started. Runs on the
    /// blocking executor, so callers that need it done await this instead
    /// of guessing how long it takes.
    public private(set) var browserCancelTask: Task<Void, Never>?

    /// Leave browser/browserWorking: drop the core session (best-effort),
    /// back to wherever sign-in started.
    public func cancelBrowser() {
        switch state {
        case .browser, .browserWorking:
            disposeBrowserSession()
            flowGeneration += 1
            state = stateBeforeSignIn ?? .signedOut
            stateBeforeSignIn = nil
        default: break
        }
    }

    /// Best-effort core cancel of this VM's browser session, if any.
    /// Overload takes an explicit session for flows that already left
    /// `.browserWorking` (failure paths no cancel will ever see).
    private func disposeBrowserSession() {
        switch state {
        case let .browser(info), let .browserWorking(info):
            disposeBrowserSession(session: info.session)
        default:
            break
        }
    }

    private func disposeBrowserSession(session: String) {
        let fn = browserCancelFn
        browserCancelTask = Task.blocking { _ = try? fn(session) }
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        codeExpiry = nil
    }

    /// Account switch (d1-accounts): rebind this VM to another profile.
    /// Live core closures follow the new profile; injected test fns are
    /// left alone (tests repoint only live VMs). State resets to
    /// `.unknown` (never a stale sibling-account state); the caller
    /// follows with `refreshStatus()`.
    public func repoint(profile newProfile: String, live: Bool = true) {
        // Every pending session belongs to the old profile: drop the
        // device entry and best-effort-cancel the browser session so
        // neither can publish into the new one.
        removeDeviceSession()
        disposeBrowserSession()
        stopPolling()
        flowGeneration += 1
        stateBeforeSignIn = nil
        state = .unknown
        status = nil
        copied = false
        browserOpenFailed = false
        errorRetry = .signIn
        profile = newProfile
        if live {
            let p = newProfile
            statusFn = { try RustCore.status(profile: p) }
            startFn = { try RustCore.deviceStart(profile: p) }
            refreshFn = { try RustCore.refresh(profile: p) }
            signOutFn = { try RustCore.signOut(profile: p) }
            browserStartFn = { try RustCore.browserStart(profile: p) }
        }
    }

    private func open(_ raw: String) -> Bool {
        guard let url = URL(string: raw) else { return false }
        return openURLFn(url)
    }

    /// When the current polling code lapses (RFC 8628 `expires_in`).
    /// Checked at the top of every `pollOnce`.
    private var codeExpiry: Date?

    private func startPolling(_ info: AuthCodeInfo) {
        stopPolling()
        codeExpiry = Date().addingTimeInterval(TimeInterval(max(info.expiresIn, 0)))
        state = .polling(info, attempts: 0)
        // Seed cadence from the start response (RFC 8628 §3.5: never poll
        // faster than the server's interval); each pending response then
        // re-seeds it via pollOnce.
        currentPollDelay = TimeInterval(max(info.interval, 5))
        pollTask = Task { @MainActor in
            while !Task.isCancelled {
                let delay = self.pollIntervalOverride ?? self.currentPollDelay
                try? await Task.sleep(for: .seconds(delay))
                if Task.isCancelled { break }
                await self.pollOnce()
                if case .polling = self.state { continue }
                break
            }
        }
    }

    static func message(for error: Error) -> String {
        if case CoreCallError.failed(let m) = error { return m }
        return String(describing: error)
    }

    // MARK: - Demo (canned states for screenshots; never touches core)

    public static func demo(_ state: AuthState) -> AuthViewModel {
        let vm = AuthViewModel(
            status: { throw CoreCallError.failed("demo") },
            start: { throw CoreCallError.failed("demo") },
            poll: { _ in throw CoreCallError.failed("demo") },
            refresh: { throw CoreCallError.failed("demo") },
            signOut: { throw CoreCallError.failed("demo") },
            openURL: { _ in false },
            copy: { _ in },
            browserStart: { throw CoreCallError.failed("demo") },
            browserComplete: { _, _ in throw CoreCallError.failed("demo") },
            browserCancel: { _ in throw CoreCallError.failed("demo") })
        vm.isDemo = true
        vm.state = state
        return vm
    }
}

/// AuthState → status label (moved verbatim from
/// AccountSwitcherView.swift in the scratch-ui rebuild; shared by the
/// switcher + Settings).
public enum AccountStateDot {
    public static func label(for state: AuthState) -> String {
        switch state {
        case .unknown: "Checking…"
        case .signedOut: "Signed out"
        case .starting: "Starting…"
        case .code, .polling: "Waiting for browser sign-in…"
        case .browser, .browserWorking: "Browser sign-in…"
        case .signedIn: "Signed in"
        case .signingOut: "Signing out…"
        case .expired: "Expired"
        case .refreshing: "Refreshing…"
        case .refreshFailed(let message): "Refresh failed: \(message)"
        case .error(let message): message
        }
    }
}

/// Initials for the switcher/avatar label (moved verbatim from
/// AccountSwitcherView.swift in the scratch-ui rebuild): first letters
/// of the first two words, uppercased; "?" when blank.
public enum AccountInitials {
    public static func of(_ displayName: String) -> String {
        let parts = displayName.split(whereSeparator: \.isWhitespace)
        let letters = parts.prefix(2).compactMap { $0.first }
        guard !letters.isEmpty else { return "?" }
        return String(letters).uppercased()
    }
}

/// Redirect-hit test: the callback URL must match the registered
/// redirect URI's components exactly. Scheme + host compare
/// case-insensitively (login flows vary the case); the path compares
/// case-sensitively against the RAW path text (Foundation's
/// `URL.path` strips a trailing `/`, which must not match) and must
/// be identical — no `/` suffix, no child path; only the
/// query/fragment (the response parameters) may vary. Userinfo, ports
/// and hosts must match too, so a host-suffix game or a
/// differently-cased path never counts as a hit. The code/state
/// parse + state verify happen in core, never here.
/// Whether a navigation finishes an auth-web flow (sign-in, consent,
/// auth window) with the redirect URL: the URL must match the
/// registered redirect AND the navigation must be the main frame.
/// A subframe/iframe hit never ends the flow (msg-s2d M14).
public func shouldInterceptAuthRedirect(
    url: String, redirectURI: String, isMainFrame: Bool
) -> Bool {
    isMainFrame && isBrowserRedirect(url, redirectURI: redirectURI)
}

public func isBrowserRedirect(_ urlString: String, redirectURI: String) -> Bool {
    guard let url = URL(string: urlString), let redir = URL(string: redirectURI),
          let scheme = url.scheme?.lowercased(), let rscheme = redir.scheme?.lowercased(),
          scheme == rscheme, !scheme.isEmpty
    else { return false }
    guard (url.host?.lowercased() ?? "") == (redir.host?.lowercased() ?? ""),
          !(url.host?.isEmpty ?? true),
          url.port == redir.port, url.user == nil, redir.user == nil,
          let path = browserRedirectRawPath(of: urlString),
          let rpath = browserRedirectRawPath(of: redirectURI)
    else { return false }
    return path == rpath
}

/// Path text before any `?`/`#`, case and trailing slash preserved
/// (unlike `URL.path`). Returns nil when there is no hierarchical
/// path to compare.
private func browserRedirectRawPath(of s: String) -> String? {
    var t = s
    if let h = t.firstIndex(of: "#") { t = String(t[..<h]) }
    if let q = t.firstIndex(of: "?") { t = String(t[..<q]) }
    guard let r = t.range(of: "://") else { return nil }
    let after = t[r.upperBound...]
    guard let slash = after.firstIndex(of: "/") else { return "/" }
    return String(after[slash...])
}
