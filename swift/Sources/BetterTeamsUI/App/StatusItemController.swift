// StatusItemController.swift — the menu bar extra (UI-SPEC §9.2):
// Settings ▸ General ▸ "Show in menu bar", on by default. An
// `NSStatusItem` with `bubble.left.and.bubble.right`, plus a dot when a
// chat is unread. It opens an NSMenu, not a popover: Presence ▸, up to
// five unread chats, New Chat, Open Better Teams, Quit. Evidence runs
// never add a status item to the owner's menu bar.
import AppKit
import Combine
import OstMacCore

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private weak var shell: ShellWindowController?
    private var item: NSStatusItem?
    private var subs: Set<AnyCancellable> = []
    private var queued = false

    init(shell: ShellWindowController) {
        self.shell = shell
        super.init()
        guard !shell.model.options.evidence else { return }
        subscribe()
        // B01 verified account transition: the unread store is replaced.
        NotificationCenter.default.publisher(for: .accountStoresDidReset)
            .sink { [weak self] _ in self?.rebind() }
            .store(in: &subs)
        sync()
    }

    private func subscribe() {
        guard let shell else { return }
        AppSettings.shared.changes.sink { [weak self] in self?.queueSync() }.store(in: &subs)
        shell.model.graph.unread.objectWillChange.sink { [weak self] _ in self?.queueSync() }.store(in: &subs)
    }

    /// B01: the unread store was replaced by the reset — re-subscribe to
    /// the new account's store (and keep the reset observer itself).
    private func rebind() {
        guard let shell, !shell.model.options.evidence else { return }
        subs = Set<AnyCancellable>()
        subscribe()
        NotificationCenter.default.publisher(for: .accountStoresDidReset)
            .sink { [weak self] _ in self?.rebind() }
            .store(in: &subs)
        sync()
    }

    private func queueSync() {
        guard !queued else { return }
        queued = true
        DispatchQueue.main.async { [weak self] in
            self?.queued = false
            self?.sync()
        }
    }

    private func sync() {
        guard AppSettings.shared.showInMenuBar, let wc = shell else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        let it = item ?? {
            let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let menu = NSMenu(title: "Better Teams")
            menu.delegate = self
            i.menu = menu
            item = i
            return i
        }()
        let unread = wc.model.graph.unread.chatCount > 0
        it.button?.image = Self.image(unread: unread)
        it.button?.setAccessibilityLabel(unread ? "Better Teams, unread messages" : "Better Teams")
    }

    /// The two status item images, built once (message.md §10): sync()
    /// runs on every settings change, and rebuilding the dot composite
    /// per unrelated change is pure waste.
    private static let plainImage: NSImage? = {
        guard let symbol = NSImage(systemSymbolName: "bubble.left.and.bubble.right",
                                   accessibilityDescription: "Better Teams") else { return nil }
        symbol.isTemplate = true
        return symbol
    }()

    private static let unreadImage: NSImage? = {
        guard let symbol = NSImage(systemSymbolName: "bubble.left.and.bubble.right",
                                   accessibilityDescription: "Better Teams") else { return nil }
        let size = NSSize(width: symbol.size.width + 3, height: symbol.size.height)
        let img = NSImage(size: size, flipped: false) { r in
            symbol.draw(in: NSRect(x: 0, y: 0, width: symbol.size.width, height: symbol.size.height))
            NSBezierPath(ovalIn: NSRect(x: r.maxX - 6, y: r.maxY - 6, width: 6, height: 6)).fill()
            return true
        }
        img.isTemplate = true
        return img
    }()

    /// Template symbol, with a dot at the top trailing corner when unread.
    static func image(unread: Bool) -> NSImage? {
        unread ? unreadImage : plainImage
    }

    /// Contents, in order (§9.2); rebuilt each time the menu opens.
    /// msg-s2a: without a signed-in session the menu offers no
    /// presence/unread/New Chat actions built on a sign-in window —
    /// only Open and Quit.
    static func build(_ menu: NSMenu, _ wc: ShellWindowController) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let open = NSMenuItem(title: "Open Better Teams", action: #selector(AppMenuActions.openApp(_:)), keyEquivalent: "")
        open.target = AppMenuActions.shared
        guard (wc.model.graph as? AppState)?.signedIn != false else {
            menu.addItem(open)
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: "Quit Better Teams", action: #selector(NSApplication.terminate(_:)),
                                    keyEquivalent: "q"))
            return
        }
        menu.addItem(AppMenuActions.statusItem("Presence", wc))
        AppMenuActions.addUnreadChats(to: menu, wc.model)
        menu.addItem(.separator())
        menu.addItem(AppMenuActions.newChatItem())
        menu.addItem(open)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Better Teams", action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let wc = shell else { return }
        Self.build(menu, wc)
    }
}
