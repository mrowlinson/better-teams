// StateViews.swift — designed pane states (UI-SPEC R18, R12, §6).
//
// Loading = ProgressView only when there is no data; error = inline
// message + Try Again; empty = ContentUnavailableView; no-selection =
// title only (NoSelectionPane), in the same type and place as every
// other pane title.
import SwiftUI

/// First load with nothing on hand: a centered spinner with its label
/// ("Loading Shifts…") underneath, shown only after `delayMilliseconds`
/// so a fast load shows nothing at all. Determinate (a bar) when the
/// step count is known. The spinner stays on the pane's center (the
/// label hangs below it), the point `PaneAnchorLayout` centers on.
struct LoadingPane: View {
    /// A load that lands sooner than this never shows the pane.
    static let delayMilliseconds: UInt64 = 300

    let label: String?
    /// 0…1 when the step count is known; nil = indeterminate spinner.
    let progress: Double?
    /// NOLOAD: list panes show skeleton rows instead of a spinner while
    /// indeterminate (first-ever run, nothing cached). Detail/content
    /// panes (a web page, a transcript, a summary) keep the spinner.
    let rows: Bool
    @Environment(\.windowModel) private var model
    @State private var visible = false
    @State private var delay = Debounce(milliseconds: LoadingPane.delayMilliseconds)

    init(_ label: String? = nil, progress: Double? = nil, rows: Bool = true) {
        self.label = label
        self.progress = progress
        self.rows = rows
    }

    var body: some View {
        if rows && progress == nil {
            SkeletonRows()
                .opacity(visible || model?.options.evidence == true ? 1 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.accessibilityLabel(label))
                .onAppear { delay.schedule { visible = true } }
                .onDisappear { delay.cancel(); visible = false }
        } else {
            spinnerBody
        }
    }

    private var spinnerBody: some View {
        indicator
            .overlay(alignment: .top) {
                if let label {
                    Text(label)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .alignmentGuide(.top) { $0[.top] - 28 }
                }
            }
            .opacity(visible || model?.options.evidence == true ? 1 : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.accessibilityLabel(label))
            .accessibilityValue(Self.accessibilityProgress(progress))
            .onAppear { delay.schedule { visible = true } }
            .onDisappear { delay.cancel(); visible = false }
    }

    @ViewBuilder private var indicator: some View {
        if let progress {
            ProgressView(value: min(max(progress, 0), 1))
                .progressViewStyle(.linear)
                .frame(width: 180)
        } else {
            ProgressView()
                .controlSize(.regular)
        }
    }

    /// "Loading Shifts…" reads "Loading Shifts" (no ellipsis spoken).
    static func accessibilityLabel(_ label: String?) -> String {
        guard let label, !label.isEmpty else { return "Loading" }
        return label.hasSuffix("\u{2026}") ? String(label.dropLast()) : label
    }

    /// Determinate loads expose their percent alongside the label
    /// ("42 percent"); indeterminate loads expose no value.
    static func accessibilityProgress(_ progress: Double?) -> String {
        guard let progress else { return "" }
        return "\(Int((min(max(progress, 0), 1) * 100).rounded())) percent"
    }
}

/// Placeholder row identity: its position in the list (R4).
private struct SkeletonRow: Identifiable { let id: Int }

/// Placeholder rows (avatar + two text bars) for a list with nothing to
/// show yet. Tinted with the quaternary label color so it follows the
/// theme; a slow opacity pulse unless Reduce Motion is on. Evidence
/// captures never pulse (deterministic stills).
struct SkeletonRows: View {
    var count = 9
    private static let titleWidths: [CGFloat] = [210, 160, 240, 180, 140, 225, 170]
    private static let detailWidths: [CGFloat] = [150, 110, 180, 90, 130, 160, 120]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.windowModel) private var model
    @State private var dim = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach((0 ..< count).map(SkeletonRow.init)) { row in
                let i = row.id
                HStack(spacing: 10) {
                    Circle()
                        .frame(width: 26, height: 26)
                    VStack(alignment: .leading, spacing: 6) {
                        RoundedRectangle(cornerRadius: 3)
                            .frame(maxWidth: Self.titleWidths[i % Self.titleWidths.count], maxHeight: 10)
                        RoundedRectangle(cornerRadius: 3)
                            .frame(maxWidth: Self.detailWidths[i % Self.detailWidths.count], maxHeight: 8)
                            .opacity(0.7)
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 30)
            }
        }
        .foregroundStyle(.quaternary)
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .opacity(dim ? 0.5 : 1)
        .onAppear { updatePulse() }
        .onChange(of: reduceMotion) { _, _ in updatePulse() }
        .accessibilityHidden(true)
    }

    /// The pulse runs only with motion allowed and outside evidence
    /// captures. Turning Reduce Motion back off restarts it (the old
    /// code parked at full opacity forever); turning it on — or
    /// capturing — parks at full.
    private func updatePulse() {
        guard !reduceMotion, model?.options.evidence != true else {
            dim = false
            return
        }
        withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
    }
}

/// A refresh running behind content already on screen (R12: the rows
/// never change for it). A small spinner in the pane's bottom-trailing
/// corner while `refreshing` (after the same delay as `LoadingPane`, so a
/// fast refresh shows nothing), or — when the last refresh failed — a
/// quiet warning glyph: tooltip = the error, click = Try Again.
struct RefreshStatus: ViewModifier {
    let refreshing: Bool
    let failure: String?
    let label: String
    let retry: (() -> Void)?
    var alignment: Alignment = .bottomTrailing
    @State private var visible = false
    @State private var delay = Debounce(milliseconds: LoadingPane.delayMilliseconds)

    /// The visible caption beside the spinner: "Updating Chats" reads
    /// "Updating Chats\u{2026}" (same style as LoadingPane's labels).
    static func caption(_ label: String) -> String {
        label.hasSuffix("\u{2026}") ? label : label + "\u{2026}"
    }

    /// Failure tooltip: the typed recovery copy per category, redacted
    /// for anything else — never the raw core string.
    static func failureHelp(_ failure: String) -> String {
        switch ReauthPrompt.classify(failure) {
        case .expiredCredentials: return ReauthPrompt.message
        case .needsConsent: return ReauthPrompt.needsConsentMessage
        case .accessDenied: return ReauthPrompt.accessDeniedMessage
        case .other: return "Couldn\u{2019}t refresh: \(ReauthPrompt.sanitized(failure))"
        }
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: alignment) {
                Group {
                    if refreshing {
                        // Spinner + visible caption (R22.4: never a bare glyph).
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text(Self.caption(label))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                        .opacity(visible ? 1 : 0)
                        .help(label)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(label)
                        .accessibilityHidden(!visible)
                    } else if let failure {
                        // No dead buttons: without a retry action the
                        // glyph is informational only, never a control.
                        if let retry {
                            Button(action: retry) {
                                Image(systemName: "exclamationmark.triangle")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            // AUTH-UX: an expired session reads as the short
                            // prompt here too, never the raw core string.
                            .help(Self.failureHelp(failure))
                            .accessibilityLabel("Couldn\u{2019}t Refresh")
                        } else {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.secondary)
                                .help(Self.failureHelp(failure))
                                .accessibilityHidden(true)
                        }
                    }
                }
                .padding(10)
            }
            .onChange(of: refreshing, initial: true) { _, now in
                if now {
                    delay.schedule { visible = true }
                } else {
                    delay.cancel()
                    visible = false
                }
            }
    }
}

extension View {
    /// Background-refresh status over this content (see `RefreshStatus`).
    func refreshStatus(_ refreshing: Bool, failure: String? = nil, label: String,
                       retry: (() -> Void)? = nil, alignment: Alignment = .bottomTrailing) -> some View {
        modifier(RefreshStatus(refreshing: refreshing, failure: failure, label: label, retry: retry,
                               alignment: alignment))
    }
}

struct ErrorPane: View {
    let title: String
    let message: String
    let retry: () -> Void

    var body: some View {
        if ReauthPrompt.isReauth(message) {
            // Expired session (AUTH-UX): a clean prompt, never the raw
            // core string — IdP codes, trace IDs, and CLI commands stay
            // in the logs. Sign In Again opens the app's sign-in sheet;
            // Try Again is retained for after signing in elsewhere.
            EmptyPane(title, systemImage: "exclamationmark.triangle", message: ReauthPrompt.message) {
                Button(ReauthPrompt.signInTitle) {
                    NotificationCenter.default.post(name: .showSignIn, object: nil)
                }
                Button(ReauthPrompt.retryTitle, action: retry)
            }
        } else {
            // Consent/policy failures get their own recovery copy (a
            // sign-in prompt would mislead: signing in again changes
            // nothing). Anything else renders redacted, never raw —
            // redaction is independent of the recovery choice.
            let copy: String = switch ReauthPrompt.classify(message) {
            case .needsConsent: ReauthPrompt.needsConsentMessage
            case .accessDenied: ReauthPrompt.accessDeniedMessage
            case .expiredCredentials: ReauthPrompt.message // unreachable: branched above
            case .other: ReauthPrompt.sanitized(message)
            }
            EmptyPane(title, systemImage: "exclamationmark.triangle", message: copy) {
                Button(ReauthPrompt.retryTitle, action: retry)
            }
        }
    }
}

/// Empty, error and not-yet-available panes (R18, §6): a stock
/// `ContentUnavailableView` (label + description + actions), centered
/// on the pane's vertical center by `PaneAnchorLayout`, the same center
/// `LoadingPane`'s spinner sits on, so a loading → empty/error swap
/// keeps one center. The icon sits in a fixed-height slot so symbols of
/// different heights never change the group's height.
struct EmptyPane<Actions: View>: View {
    let title: String
    /// Nil keeps the icon slot empty (title-only panes).
    let symbol: String?
    let message: String?
    let actions: Actions

    init(_ title: String, systemImage: String?, message: String? = nil,
         @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.symbol = systemImage
        self.message = message
        self.actions = actions()
    }

    var body: some View {
        PaneAnchorLayout {
            ContentUnavailableView {
                Label {
                    Text(title).foregroundStyle(.primary)
                } icon: {
                    if let symbol {
                        Image(systemName: symbol)
                            .frame(height: PaneAnchorLayout.iconSlot)
                    }
                }
            } description: {
                if let message { Text(message) }
            } actions: {
                actions
            }
        }
    }
}

/// Detail pane with nothing selected (§6 "No ‹Item› Selected"): the
/// macOS idiom (Mail, Notes) is the title alone, no symbol, so it never
/// repeats the list pane's empty state beside it. It is an `EmptyPane`
/// without an icon: same title type and color as the list pane's empty
/// or error title beside it (one style, R14 `.primary`), centered.
struct NoSelectionPane: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        EmptyPane(title, systemImage: nil)
    }
}

/// Fills the pane and centers its one subview at its ideal height on
/// the pane's center (clamped inside the pane): the point where
/// `LoadingPane` puts its spinner. Both fill the same safe-area region
/// (below the toolbar), so the two centers coincide.
struct PaneAnchorLayout: Layout {
    /// Icon slot height inside `EmptyPane` (fits every SF Symbol at the
    /// `ContentUnavailableView` icon size).
    static let iconSlot: CGFloat = 48

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let v = subviews.first else { return }
        let size = v.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        let top = Self.top(for: size.height, in: bounds)
        v.place(at: CGPoint(x: bounds.midX, y: top), anchor: .top,
                proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }

    /// Top of a `height`-tall subview centered in `bounds`, kept inside.
    static func top(for height: CGFloat, in bounds: CGRect) -> CGFloat {
        max(bounds.minY, min(bounds.midY - height / 2, bounds.maxY - height))
    }
}

extension EmptyPane where Actions == EmptyView {
    init(_ title: String, systemImage: String?, message: String? = nil) {
        self.init(title, systemImage: systemImage, message: message) { EmptyView() }
    }
}
