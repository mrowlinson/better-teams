// SettingsWindowController.swift — the Settings window (UI-SPEC §9.4):
// an `NSTabViewController` with `tabStyle = .toolbar` (non-customizable
// toolbar of labeled panes), window title follows the pane, last pane
// restored, minimize and zoom disabled. Each pane is a `Hosting`
// controller (R22, role `.settings`) around a grouped `Form`; changes
// apply immediately.
//
// Panes are listed in the spec's order, one file per pane. Panes bind
// to the core stores of the main window's account (`model`, set by the
// app delegate); demo runs bind to the demo stores (in-memory
// defaults), so a demo session never reads or writes real settings.
import AppKit
import Combine
import SwiftUI

@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    public static let shared = SettingsWindowController()

    /// One pane: id (route `settings/<id>`), label, symbol, body.
    struct Pane {
        let id: String
        let label: String
        let symbol: String
        let make: @MainActor () -> NSViewController
    }

    /// Every pane's width: wide enough for the whole toolbar, so no tab
    /// hides behind the overflow chevron.
    static let paneWidth: CGFloat = 700

    /// The main window whose account the panes edit (weak; set at launch).
    static weak var model: WindowModel?

    static let panes: [Pane] = [
        Pane(id: "general", label: "General", symbol: "gearshape") {
            host(GeneralPane(settings: .shared, login: model?.options.demo == false ? model?.app?.loginItems : nil))
        },
        Pane(id: "appearance", label: "Appearance", symbol: "circle.lefthalf.filled") {
            host(AppearancePane(settings: .shared))
        },
        Pane(id: "accounts", label: "Accounts", symbol: "person.crop.circle") {
            host(AccountsPane.make(model))
        },
        Pane(id: "notifications", label: "Notifications", symbol: "bell.badge") {
            host(NotificationsPane.make(model))
        },
        Pane(id: "chats", label: "Chats", symbol: "bubble.left") {
            host(ChatsPane.make(model))
        },
        Pane(id: "calls", label: "Calls", symbol: "video") {
            host(CallsSettingsPane(settings: .shared, devices: CallsSettingsPane.devices(model), model: model))
        },
        Pane(id: "apps", label: "Apps", symbol: "square.grid.2x2") {
            host(AppsPane.make(model))
        },
        Pane(id: "ai", label: "AI", symbol: "sparkles") {
            host(AIPane.make(model))
        },
        Pane(id: "advanced", label: "Advanced", symbol: "wrench.and.screwdriver") {
            host(AdvancedPane.make(model))
        },
        // C8d: search lives last, so the spec'd pane order is untouched.
        Pane(id: "search", label: "Search", symbol: "magnifyingglass") {
            host(SettingsSearchPane(open: { SettingsWindowController.shared.show(pane: $0) }))
        },
    ]

    private static func host<V: View>(_ v: V) -> NSViewController {
        Hosting.controller(v, role: .settings, model: model)
    }

    /// Evidence: the Settings window if it was ever created (never
    /// creates it).
    private(set) static weak var loaded: SettingsWindowController?

    private static let lastPaneKey = "bt.settings.lastPane"
    private let tabs = SettingsTabs()
    /// Evidence and demo runs never read or write the last-pane
    /// preference. Static so setting it never creates the window: panes
    /// are built on first use, after the app sets `model`.
    static var persists = true
    private var persists: Bool { Self.persists }

    /// Panes already instantiated (bound to `builtModel`).
    private var built: Set<String> = []
    /// The model the materialized panes were bound to.
    private weak var builtModel: WindowModel?
    private var subs = Set<AnyCancellable>()

    private init() {
        tabs.tabStyle = .toolbar
        tabs.transitionOptions = []
        for p in Self.panes {
            // Placeholder: the pane instantiates on first show/select,
            // bound to the then-current model (message.md §10) — never to
            // the sign-in-time or pre-switch stores.
            let item = NSTabViewItem(viewController: NSViewController())
            item.identifier = p.id
            item.label = p.label
            item.image = NSImage(systemSymbolName: p.symbol, accessibilityDescription: p.label)
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.toolbarStyle = .preference
        window.toolbar?.allowsUserCustomization = false
        super.init(window: window)
        window.delegate = self
        tabs.onSelect = { [weak self] in
            self?.materializeSelected()
            self?.syncTitle()
        }
        // Session transition (switch, add, removal, restore, sign-in):
        // drop materialized panes so they rebuild bound to the new
        // account's stores instead of editing stale ones.
        NotificationCenter.default.publisher(for: .accountStoresDidReset)
            .sink { [weak self] _ in self?.rebind() }
            .store(in: &subs)
        Self.loaded = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    /// Shows Settings on `pane` (else the last pane). Evidence orders the
    /// window in without activating the app or taking key (§11.4).
    public func show(pane: String? = nil, evidence: Bool = false) {
        ensureCurrent()
        let saved = persists ? UserDefaults.standard.string(forKey: Self.lastPaneKey) : nil
        let id = pane ?? saved ?? Self.panes.first?.id
        if let i = Self.panes.firstIndex(where: { $0.id == id }) {
            materialize(id: Self.panes[i].id)
            tabs.selectedTabViewItemIndex = i
        }
        syncTitle()
        if evidence {
            window?.center()
            window?.orderFrontRegardless()
        } else {
            if window?.isVisible != true { window?.center() }
            showWindow(nil)
            window?.makeKeyAndOrderFront(nil)
        }
    }

    /// Instantiates `id`'s pane bound to the current model (once).
    private func materialize(id: String) {
        guard let i = Self.panes.firstIndex(where: { $0.id == id }), !built.contains(id) else { return }
        let vc = Self.panes[i].make()
        vc.title = Self.panes[i].label
        tabs.tabViewItems[i].viewController = vc
        built.insert(id)
        builtModel = Self.model
    }

    /// Materializes the toolbar-selected tab (tabs are placeholders until
    /// shown, so toolbar clicks must instantiate too).
    private func materializeSelected() {
        let i = tabs.selectedTabViewItemIndex
        guard Self.panes.indices.contains(i) else { return }
        materialize(id: Self.panes[i].id)
    }

    /// The model moved (or the first show after it was set): drop
    /// materialized panes and rebuild the visible one bound to it.
    private func ensureCurrent() {
        if builtModel !== Self.model { rebind() }
    }

    private func rebind() {
        for id in built {
            guard let i = Self.panes.firstIndex(where: { $0.id == id }) else { continue }
            tabs.tabViewItems[i].viewController = NSViewController()
        }
        built.removeAll()
        builtModel = Self.model
        materializeSelected()
    }

    private func syncTitle() {
        let i = tabs.selectedTabViewItemIndex
        guard Self.panes.indices.contains(i) else { return }
        window?.title = Self.panes[i].label
        if persists { UserDefaults.standard.set(Self.panes[i].id, forKey: Self.lastPaneKey) }
    }
}

/// Title follows the pane (§9.4): the tab controller reports selection.
@MainActor
private final class SettingsTabs: NSTabViewController {
    var onSelect: (() -> Void)?

    override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
        super.tabView(tabView, didSelect: item)
        onSelect?()
    }
}
