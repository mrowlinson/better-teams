// FilesManage.swift — Rename… / Move To… / Copy To… / Delete… (UI-SPEC
// §6.6 context menu). A command resolves its file to the store that
// listed it (the Files index, the channel library, or a conversation's
// Files tab) and acts there; demo acts on the in-memory rows only.
// Rename and the Move/Copy destination picker are section sheets
// (SheetPresenter, R17); Delete… confirms with the stock alert (§9.5).
// Delete / Move / Copy act on every selected item (Finder), one confirm
// naming the count; Rename is single-item. The menu-bar Delete (⌘⌫)
// acts only while the file table has keyboard focus, so ⌘⌫ in a text
// field deletes text.
import AppKit
import OstMacCore
import SwiftUI

extension FilesSection {
    /// The store behind a row: the Files index (Recent / My Files /
    /// Shared in Chats) or a folder listing (channel library, a
    /// conversation's Files tab).
    enum ManageTarget {
        case index(UnifiedFilesStore, UnifiedFileRow)
        case listing(SharedFilesStore, SharedFile)

        var file: SharedFile {
            switch self {
            case .index(_, let r): r.file
            case .listing(_, let f): f
            }
        }

        /// The managed row's unified identity (what `FileItem.id` and
        /// selection args carry): drive-scoped where the file names a drive.
        var itemID: String {
            switch self {
            case .index(_, let r): r.id
            case .listing(_, let f): UnifiedFileRow.key(for: f)
            }
        }
    }

    static let manageCommands: Set<CommandID> = [
        FilesCommands.rename, FilesCommands.moveTo, FilesCommands.copyTo, FilesCommands.delete,
    ]

    func manageTarget(_ it: FileItem, arg: String?, _ m: WindowModel) -> ManageTarget? {
        guard let app = m.app, let row = it.row, row.file.drive_id != nil else { return nil }
        /// Composite match (drive + item): two drives' same item id
        /// must not alias into each other's manage operation.
        func same(_ f: SharedFile) -> Bool {
            f.id == row.file.id && f.drive_id == row.file.drive_id
        }
        if arg?.hasPrefix(Self.conversationPrefix) == true {
            return .listing(app.shared, app.shared.files.first(where: same) ?? row.file)
        }
        if case .channel = Self.source(m) {
            return .listing(library, library.files.first(where: same) ?? row.file)
        }
        return .index(app.unifiedFiles, row)
    }

    /// One command arg naming several items (typed JSON: composite ids
    /// may contain newlines, so no joined-string encoding).
    static func multiArg(_ args: [String]) -> String {
        FilesSelectionArg(ids: args).encoded
    }

    /// A command's items: every id of a multi-item arg, or (menu bar,
    /// arg nil) every selected row of the shown source.
    func items(forArg arg: String?, _ m: WindowModel) -> [FileItem] {
        if let arg, let sel = FilesSelectionArg.decode(arg) {
            return sel.ids.compactMap { item($0, m) }
        }
        if let arg {
            return [item(arg, m)].compactMap { $0 }
        }
        guard m.nav.section == .files, let app = m.app else { return [] }
        let ids = Set(Self.selectedIDs(m))
        return items(Self.source(m), app).filter { ids.contains($0.id) }
    }

    /// The manageable items (drive items) a command acts on.
    func manageTargets(arg: String?, _ m: WindowModel) -> [ManageTarget] {
        guard let arg else {
            return items(forArg: nil, m).compactMap { manageTarget($0, arg: nil, m) }
        }
        let ids = FilesSelectionArg.decode(arg)?.ids ?? [arg]
        return ids.compactMap { id in
            item(id, m).flatMap { manageTarget($0, arg: id, m) }
        }
    }

    /// True while the Files table (the header-bearing table; the source
    /// list and inspector have none) is the window's first responder.
    static func fileTableHasFocus(_ m: WindowModel) -> Bool {
        guard let table = window(m)?.firstResponder as? NSTableView else { return false }
        return table.headerView != nil
    }

    /// Root name in the destination picker: a channel's SharePoint
    /// library, else the OneDrive the file lives in.
    static func rootName(_ t: ManageTarget) -> String {
        switch t {
        case .index(_, let row): row.source == .channel ? "Documents" : "OneDrive"
        case .listing(let store, _): ChannelTabsStore.isChannelID(store.chatID ?? "") ? "Documents" : "OneDrive"
        }
    }

    /// The full resolved selection behind `arg` (nil arg = current
    /// table selection). Manage validation is exact-set: every
    /// selected item must be manageable, or the command stays off —
    /// a mixed selection no longer silently acts on a subset.
    func validateManage(_ c: CommandID, arg: String?, _ m: WindowModel) -> CommandValidation {
        // msg-s2a: rename/move/copy/delete act on cached rows — a
        // signed-in session is required, not merely an app graph.
        guard m.app?.mutationsAllowed == true else { return .disabled }
        let all = items(forArg: arg, m)
        let targets = manageTargets(arg: arg, m)
        guard !targets.isEmpty, all.count == targets.count,
              Set(all.map(\.id)) == Set(targets.map(\.itemID)) else { return .disabled }
        switch c {
        case FilesCommands.rename:
            return CommandValidation(enabled: targets.count == 1)
        case FilesCommands.moveTo, FilesCommands.copyTo:
            // Graph moves and copies within one drive.
            return CommandValidation(enabled: Set(targets.compactMap(\.file.drive_id)).count == 1)
        case FilesCommands.delete:
            // The menu-bar item (⌘⌫) only while the table has focus.
            return CommandValidation(enabled: arg != nil || Self.fileTableHasFocus(m))
        default:
            return .enabled
        }
    }

    func performManage(_ c: CommandID, arg: String?, _ m: WindowModel) -> Bool {
        guard validateManage(c, arg: arg, m).enabled else { return false }
        let targets = manageTargets(arg: arg, m)
        // Sheets re-resolve their items from this typed arg (account
        // included for commit-time revalidation).
        let account = m.app?.accounts.activeID
        let key = arg ?? Self.multiArg(items(forArg: nil, m).map(\.id))
        let ids = FilesSelectionArg.decode(key)?.ids ?? (arg.map { [$0] } ?? [])
        let typed = FilesSelectionArg(ids: ids, account: account).encoded
        switch c {
        case FilesCommands.rename:
            m.presentSheet(SheetRequest(FilesCommands.renameSheet, in: .files, arg: typed))
        case FilesCommands.moveTo:
            m.presentSheet(SheetRequest(
                FilesCommands.destinationSheet, in: .files,
                arg: FilesSelectionArg(ids: ids, op: .move, account: account).encoded))
        case FilesCommands.copyTo:
            m.presentSheet(SheetRequest(
                FilesCommands.destinationSheet, in: .files,
                arg: FilesSelectionArg(ids: ids, op: .copy, account: account).encoded))
        case FilesCommands.delete:
            let title: String
            let what: String
            if targets.count == 1, let t = targets.first {
                title = "Delete \u{201C}\(t.file.name)\u{201D}?"
                what = t.file.isFolder ? "The folder and everything in it" : "The file"
            } else {
                title = "Delete \(targets.count) items?"
                what = "The items"
            }
            m.confirm(title: title, message: "\(what) moves to the OneDrive or SharePoint recycle bin.",
                      action: "Delete") { [weak self] in
                guard let self else { return }
                // Commit-time revalidation: the exact presented set must
                // still resolve, be manageable, and belong to this account.
                guard self.validCommit(ids: ids, account: account, m) else { return }
                for t in self.manageTargets(arg: FilesSelectionArg(ids: ids).encoded, m) {
                    switch t {
                    case .index(let store, let row): store.delete(row)
                    case .listing(let store, let file): store.delete(file)
                    }
                }
            }
        default:
            return false
        }
        return true
    }

    /// Commit-time revalidation for a presented selection: the account
    /// is unchanged and every presented id still resolves to a
    /// manageable target (same countable set the sheet was built for).
    private func validCommit(ids: [String], account: String?, _ m: WindowModel) -> Bool {
        guard m.app?.accounts.activeID == account else { return false }
        let targets = manageTargets(arg: FilesSelectionArg(ids: ids).encoded, m)
        return !ids.isEmpty && targets.count == ids.count
            && Set(targets.map(\.itemID)) == Set(ids)
    }

    func sheet(_ r: SheetRequest, _ m: WindowModel) -> AnyView? {
        switch r.name {
        case FilesCommands.renameSheet:
            // Exact single manageable item: a mixed selection's arg no
            // longer renames its first resolvable id.
            guard let arg = r.arg, let sel = FilesSelectionArg.decode(arg),
                  sel.ids.count == 1, let id = sel.ids.first,
                  let it = item(id, m), it.id == id,
                  manageTarget(it, arg: id, m) != nil
            else { return nil }
            return AnyView(RenameFileSheet(name: it.name) { [weak self, id, account = sel.account] name in
                guard let self else { return }
                // Commit-time revalidation: still the same manageable
                // target, still this account, name still valid.
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard m.app?.accounts.activeID == account,
                      let cur = self.item(id, m), cur.id == id,
                      let fresh = self.manageTarget(cur, arg: id, m),
                      !trimmed.isEmpty, trimmed != cur.name
                else { return }
                switch fresh {
                case .index(let store, let row): store.rename(row, to: trimmed)
                case .listing(let store, let file): store.rename(file, to: trimmed)
                }
            })
        case FilesCommands.newFolderSheet:
            guard let raw = r.arg, let req = FilesNewFolderArg.decode(raw),
                  let source = FilesSource(key: req.source) else { return nil }
            return AnyView(FileNewFolderSheet { [weak self, account = req.account] name in
                self?.mkdir(name, in: source, account: account, m)
            })
        case FilesCommands.destinationSheet:
            // Typed op: anything but an explicit move/copy rejects the
            // sheet (no prefix-sniffing default to move).
            guard let raw = r.arg, let sel = FilesSelectionArg.decode(raw),
                  let op = sel.op else { return nil }
            let copy = op == .copy
            let targets = manageTargets(arg: FilesSelectionArg(ids: sel.ids).encoded, m)
            guard targets.count == sel.ids.count, !targets.isEmpty,
                  let first = targets.first, let drive = first.file.drive_id,
                  Set(targets.compactMap(\.file.drive_id)) == [drive] else { return nil }
            let picker = FolderPickerStore(driveID: drive, rootName: Self.rootName(first),
                                           excluding: Set(targets.map(\.file.id)), demo: m.options.demo)
            let title = targets.count == 1 ? "\u{201C}\(first.file.name)\u{201D}" : "\(targets.count) Items"
            return AnyView(FileDestinationSheet(copy: copy, title: title, picker: picker) {
                [weak self, ids = sel.ids, account = sel.account] dest in
                guard let self else { return }
                // Commit-time revalidation: same account, same exact
                // set, still one drive, and it is still the picker's.
                guard m.app?.accounts.activeID == account else { return }
                let fresh = self.manageTargets(arg: FilesSelectionArg(ids: ids).encoded, m)
                guard fresh.count == ids.count,
                      Set(fresh.map(\.itemID)) == Set(ids),
                      Set(fresh.compactMap(\.file.drive_id)) == [dest.driveID],
                      dest.driveID == drive else { return }
                for t in fresh { self.place(t, in: dest, copy: copy, m) }
            })
        default:
            return nil
        }
    }

    /// New Folder in the store behind `source` (channel library vs the
    /// Files index). The commit revalidates the source binding and the
    /// presenting account before creating.
    private func mkdir(_ name: String, in source: FilesSource, account: String?, _ m: WindowModel) {
        guard let app = m.app, m.app?.accounts.activeID == account else { return }
        switch source {
        case .channel(let id):
            guard library.chatID == id else { return }
            library.mkdir(name)
        default:
            app.unifiedFiles.mkdir(name)
        }
    }

    /// One Move/Copy. Demo mirrors a folder listing's move or copy into
    /// the Files index (same file) so Recent and My Files follow.
    private func place(_ t: ManageTarget, in dest: SharedFolderCrumb, copy: Bool, _ m: WindowModel) {
        switch t {
        case .index(let store, let row):
            if copy {
                store.copy(row, toFolder: dest.itemID, folderName: dest.name)
            } else {
                store.move(row, toFolder: dest.itemID, folderName: dest.name)
            }
        case .listing(let store, let file):
            if copy { store.copy(file, toFolder: dest.itemID) } else { store.move(file, toFolder: dest.itemID) }
            guard m.options.demo, let index = m.app?.unifiedFiles,
                  let row = index.rows.first(where: { $0.id == UnifiedFileRow.key(for: file) }) else { return }
            place(.index(index, row), in: dest, copy: copy, m)
        }
    }
}

/// Rename… sheet: one name field; Rename is the default button and
/// stays off while the name is blank or unchanged.
struct RenameFileSheet: View {
    let name: String
    let commit: (String) -> Void
    @State private var text: String
    @Environment(\.windowModel) private var model

    init(name: String, commit: @escaping (String) -> Void) {
        self.name = name
        self.commit = commit
        _text = State(initialValue: name)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename \u{201C}\(name)\u{201D}").font(.headline).lineLimit(1).truncationMode(.middle)
            Form {
                TextField("Name", text: $text)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel) { model?.dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                Button("Rename") {
                    commit(trimmed)
                    model?.dismissSheet()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmed.isEmpty || trimmed == name)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

/// New Folder sheet: one name field; Create is the default button and
/// stays off while the name is blank (mirrors Rename…).
struct FileNewFolderSheet: View {
    let commit: (String) -> Void
    @State private var text = ""
    @Environment(\.windowModel) private var model

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Folder").font(.headline).lineLimit(1).truncationMode(.middle)
            Form {
                TextField("Name", text: $text)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel) { model?.dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                Button("Create") {
                    commit(trimmed)
                    model?.dismissSheet()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

/// Move To… / Copy To… destination picker, browser style: Back + the
/// path pop-up over the open folder's subfolders (double-click or
/// Return opens one). The action goes to the selected subfolder, else
/// to the open folder (the drive root included).
struct FileDestinationSheet: View {
    let copy: Bool
    /// "“Name”" or "3 Items".
    let title: String
    @ObservedObject var picker: FolderPickerStore
    let commit: (SharedFolderCrumb) -> Void
    @State private var picked: String?
    @Environment(\.windowModel) private var model

    private var action: String { copy ? "Copy" : "Move" }
    private var target: SharedFolderCrumb { picker.folders.first { $0.itemID == picked } ?? picker.current }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(action) \(title) To").font(.headline).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 6) {
                Button {
                    go(to: picker.path.count - 2)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(picker.path.count < 2)
                .help("Back")
                .accessibilityLabel("Back")
                Picker("Folder", selection: pathSelection) {
                    ForEach(Indexed.wrap(picker.path)) { p in
                        Label(p.value.name, systemImage: p.id == 0 ? "externaldrive" : "folder").tag(p.id)
                    }
                }
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 0)
            }
            List(picker.folders, id: \.itemID, selection: $picked) { f in
                HStack(spacing: 6) {
                    Label(f.name, systemImage: "folder").lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }
            .contextMenu(forSelectionType: String.self) { _ in
                EmptyView()
            } primaryAction: { ids in
                guard let id = ids.first, let f = picker.folders.first(where: { $0.itemID == id }) else { return }
                picked = nil
                picker.enter(f)
            }
            .listStyle(.bordered)
            .frame(height: 200)
            .overlay { placeholder }
            HStack(spacing: 8) {
                Text("To: \(target.name)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel) { model?.dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                Button(action) {
                    commit(target)
                    model?.dismissSheet()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var pathSelection: Binding<Int> {
        Binding(get: { picker.path.count - 1 }, set: { go(to: $0) })
    }

    private func go(to index: Int) {
        picked = nil
        picker.goTo(index: index)
    }

    @ViewBuilder
    private var placeholder: some View {
        switch picker.state {
        case .loading:
            ProgressView().controlSize(.small)
        case .empty:
            Text("No Folders").foregroundStyle(.secondary)
        case .error(let message):
            Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
        case .loaded:
            EmptyView()
        }
    }
}
