// SheetPresenter.swift — the one sheet presenter (UI-SPEC §9.5, R17).
//
// Requests are `SheetRequest` values declared in each section's folder.
// A request while a sheet is up is refused and logged, never stacked.
//
// Every presentation mints a generation token. `dismiss()` with no token
// dismisses the visible sheet (Cancel/Done buttons); an async completion
// captures its token at action start and dismisses only if that same
// presentation is still current — a late write must never close a
// newer sheet. `present` also refuses while a native sheet is attached
// outside the presenter, so nothing ever stacks. Native ends that
// bypass `dismiss()` clear bookkeeping and run the presentation's
// `onExternalClose`, so popups resolve their continuations and clear
// `FrameHost.popup`.
import AppKit
import SwiftUI

public struct SheetRequest: Hashable, Sendable {
    public var name: String
    public var section: SectionID
    public var arg: String?

    public init(_ name: String, in section: SectionID, arg: String? = nil) {
        self.name = name
        self.section = section
        self.arg = arg
    }
}

@MainActor
final class SheetPresenter {
    /// The window's current content controller (shell or sign-in).
    private let host: () -> NSViewController?
    private let model: WindowModel
    private var presented: (vc: NSViewController, generation: Int, onExternalClose: (() -> Void)?)?
    private weak var presenter: NSViewController?
    private var nextGeneration = 0

    init(model: WindowModel, host: @escaping () -> NSViewController?) {
        self.host = host
        self.model = model
        // Weak self: no removal needed, the block no-ops after dealloc.
        _ = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification, object: nil, queue: .main) { [weak self] note in
                self?.sheetDidEnd(note)
            }
    }

    var isPresenting: Bool { presented != nil }

    /// The token of the current presentation (nil when none is up).
    /// Sheets capture it at action start and dismiss with it on async
    /// completion.
    var currentGeneration: Int? { presented?.generation }

    /// Presents a section-declared sheet. Returns its generation token,
    /// or nil when refused. A natively attached sheet outside this
    /// presenter (alert, save panel) refuses too: AppKit allows only one
    /// attached sheet per window.
    @discardableResult
    func present(_ r: SheetRequest) -> Int? {
        guard presented == nil, let window = host()?.view.window, window.attachedSheet == nil else {
            NSLog("[sheet] refused %@ (a sheet is already up)", r.name)
            return nil
        }
        guard let body = model.provider(r.section).sheet(r, model) else { return nil }
        let vc = Hosting.controller(body, role: .sheet, model: model)
        return present(vc, request: r, onExternalClose: nil)
    }

    /// Presents an AppKit sheet controller (web sign-in). `onExternalClose`
    /// runs when the native sheet ends without `dismiss(_:)` (a popup's
    /// continuation resolves and `FrameHost.popup` clears there).
    @discardableResult
    func present(_ vc: NSViewController, request: SheetRequest,
                 onExternalClose: (() -> Void)? = nil) -> Int? {
        guard presented == nil, let host = host(), let window = host.view.window,
              window.attachedSheet == nil else {
            NSLog("[sheet] refused %@ (a sheet is already up)", request.name)
            return nil
        }
        nextGeneration += 1
        presented = (vc, nextGeneration, onExternalClose)
        presenter = host
        model.setSheet(request)
        host.presentAsSheet(vc)
        return nextGeneration
    }

    /// Destructive confirmation (§9.5 alert): a stock `NSAlert` sheet
    /// with the app icon, the destructive action (default button, marked
    /// destructive) and Cancel. Refused while a sheet is up. `finished`
    /// runs once the alert is gone, whatever the answer (or refusal).
    /// Alerts interoperate with sheets explicitly: they never set
    /// presenter bookkeeping, and both sides check the native
    /// `attachedSheet`, so neither stacks on the other.
    func confirm(title: String, message: String, action: String, perform: @escaping () -> Void,
                 finished: (() -> Void)? = nil) {
        guard presented == nil, let window = host()?.view.window, window.attachedSheet == nil else {
            NSLog("[sheet] refused alert %@ (a sheet is already up)", title)
            finished?()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        let ok = alert.addButton(withTitle: action)
        ok.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { perform() }
            finished?()
        }
    }

    /// Dismisses the visible sheet (nil token: Cancel/Done buttons), or
    /// only the presentation matching `generation` (async completions).
    /// Bookkeeping clears with the dismissal (`NSViewController.dismiss`
    /// ends the sheet synchronously, so a same-turn re-present works);
    /// the `present` gate on the native `attachedSheet` — not deferred
    /// clearing — is what keeps a late present from stacking on a sheet
    /// that is still attached. The didEndSheet observer covers only
    /// native ends that bypass `dismiss`, where it also runs the
    /// external-close hook.
    func dismiss(generation: Int? = nil) {
        guard let current = presented else { return }
        if let generation, generation != current.generation { return }
        presented = nil
        model.setSheet(nil)
        presenter?.dismiss(current.vc)
    }

    /// A native sheet ended (`didEndSheet`, object = the sheet window):
    /// drop bookkeeping for our sheet and run its external-close hook
    /// unless `dismiss` already ran. Foreign sheets never match.
    private func sheetDidEnd(_ note: Notification) {
        guard let sheetWindow = note.object as? NSWindow,
              let vc = sheetWindow.contentViewController else { return }
        sheetDidEnd(vc: vc)
    }

    /// Test seam + didEnd path.
    func sheetDidEnd(vc: NSViewController) {
        guard let current = presented, current.vc === vc else { return }
        presented = nil
        model.setSheet(nil)
        current.onExternalClose?()
    }
}
