// EvidenceActivation.swift — the one activation policy for passive
// captures (message.md §10, §11.4): a window shown for a capture is
// ordered front WITHOUT activating the app or taking key. Live paths
// keep makeKeyAndOrderFront; evidence routes use this at every site
// (pop-outs, Catch Up window, image viewer).
import AppKit

@MainActor
enum EvidenceActivation {
    /// Orders `window` front regardless, never key, never activating.
    static func present(_ window: NSWindow?) {
        window?.orderFrontRegardless()
    }

    /// Same for a window controller.
    static func present(_ controller: NSWindowController) {
        present(controller.window)
    }
}

/// Account-qualified pop-out key (message.md §10): two accounts may share
/// a chat/channel/event/file id, so the native registries key by account
/// + id. Single-id lookups (`window(for:)`) return the first match.
struct PopoutKey: Hashable {
    let account: String
    let id: String
}
