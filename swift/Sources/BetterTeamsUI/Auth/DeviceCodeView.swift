// DeviceCodeView.swift — device-code sign-in (UI-SPEC §5.7): the code
// in large monospaced type, Copy Code, Open Browser, a waiting status.
import OstMacCore
import SwiftUI

struct DeviceCodeView: View {
    let code: AuthCodeInfo
    @ObservedObject var auth: AuthViewModel
    let isEvidence: Bool
    /// Also closes the Sign In Again sheet.
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            // The address is a link (opens the default browser) — plain
            // text in evidence, where no tap may reach the live web.
            Text(Self.instruction(code.verificationURI, linked: !isEvidence))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            // Exactly as Microsoft issued it; Copy Code copies the same string.
            GroupBox {
                Text(code.userCode)
                    .font(AppFont.deviceCode)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
                .accessibilityLabel("Code \(code.userCode.map(String.init).joined(separator: " "))")
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for you to sign in…").foregroundStyle(.secondary)
            }
            // The opener refused (no browser): say so instead of
            // waiting silently — the link above still works by hand.
            if auth.browserOpenFailed {
                Text("Couldn't open the browser. Use the link above, then wait here.")
                    .foregroundStyle(.secondary)
            }
            // HIG button order: the auxiliary action (Copy Code) at the
            // leading edge, Cancel just left of the default button.
            HStack(spacing: 10) {
                Button("Copy Code") { if !isEvidence { auth.copyCode() } }
                    .controlSize(.large)
                Spacer(minLength: 20)
                Button("Cancel", role: .cancel) {
                    if !isEvidence { auth.cancel() }
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)
                Button("Open Browser") { if !isEvidence { auth.openBrowser() } }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .onAppear {
            // Poll when the code exists, not as a side effect of the
            // Open Browser button: link and another-device users wait
            // on this screen without ever pressing it. Evidence stays
            // inert (its code screen is static).
            if !isEvidence { auth.startChecking() }
        }
    }

    /// "Open ‹address› in your browser and enter:", the address linked
    /// (plain text when `linked` is false: evidence never taps out).
    static func instruction(_ uri: String, linked: Bool = true) -> AttributedString {
        var link = AttributedString(uri.replacingOccurrences(of: "https://", with: ""))
        if linked { link.link = URL(string: uri) }
        return AttributedString("Open ") + link + AttributedString(" in your browser and enter:")
    }
}

/// The one sign-in header (§5.7): app icon over the title. `SignInView`
/// owns it at a fixed top position so it never moves between the start
/// and device-code screens.
struct SignInHeader: View {
    let title: String

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            Text(title)
                .font(.title.weight(.semibold))
        }
    }
}
