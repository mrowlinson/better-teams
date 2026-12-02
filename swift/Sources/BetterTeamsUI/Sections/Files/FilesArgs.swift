// FilesArgs.swift — typed file-command args (message.md Part 1 §7 rows 1+3).
//
// Row ids are composite (drive-scoped, newline-bearing: see
// `UnifiedFileRow.key`), so newline-/pipe-joined id strings cannot
// carry a selection: a composite id would split into pieces and
// resolve to the wrong file (or nothing). Every multi-item command
// and every manage sheet encodes a `FilesSelectionArg` (JSON) instead.
// An unknown operation decodes to nil (rejected) instead of
// defaulting to a move.
import Foundation

/// One file command's targets (+ sheet operation/owner). JSON-encoded
/// into the command/sheet `arg` string.
struct FilesSelectionArg: Codable, Equatable {
    enum Op: String, Codable {
        case move
        case copy
    }

    /// Row ids (`FileItem.id`; `c:`-prefixed inside conversation tabs).
    var ids: [String]
    /// Manage-sheet operation (nil for immediate multi-item commands).
    var op: Op?
    /// Owning account at presentation time (commit-time revalidation).
    var account: String?

    /// Encode for a command/sheet `arg`. Never emits newlines or pipes
    /// as structure (ids may contain them; JSON quoting protects them).
    var encoded: String {
        // JSONEncoder never emits pretty whitespace: no literal
        // newlines outside string values.
        String(data: (try? JSONEncoder().encode(self)) ?? Data("{\"ids\":[]}".utf8), encoding: .utf8) ?? "{\"ids\":[]}"
    }

    /// Decode a command/sheet `arg`. Nil for anything that is not an
    /// encoded selection (legacy bare single ids fall through to the
    /// single-id path in `FilesSection.item`).
    static func decode(_ arg: String) -> FilesSelectionArg? {
        guard arg.first == "{" else { return nil }
        return try? JSONDecoder().decode(FilesSelectionArg.self, from: Data(arg.utf8))
    }
}

/// New Folder sheet arg: the target source + owning account (commit
/// revalidates both before creating).
struct FilesNewFolderArg: Codable, Equatable {
    var source: String
    var account: String?

    var encoded: String {
        String(data: (try? JSONEncoder().encode(self)) ?? Data("{}".utf8), encoding: .utf8) ?? "{}"
    }

    static func decode(_ arg: String) -> FilesNewFolderArg? {
        guard arg.first == "{" else { return nil }
        return try? JSONDecoder().decode(FilesNewFolderArg.self, from: Data(arg.utf8))
    }
}
