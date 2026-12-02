// SaveDestinations.swift — D13: one contained, exclusive destination
// stack for every default (non-user-picked) save.
//
// Remote names arrive as full path components: `SharedFilesStore`,
// `FileVersionsStore`, the recordings/transcripts stores and
// `CalendarDetailActions` used them verbatim, so `..` / `/` escaped
// the target folder; `freeDestination` checked existence before an
// `.atomic` write (a second writer could still take the name); the
// AppState demo closures used a string `hasPrefix(tmp)` check.
//
// Rules here: sanitize the leaf (no separators, no controls, byte
// cap), prove path-component containment (never a string-prefix
// check), claim the name exclusively (`O_EXCL`: no overwrite, no
// TOCTOU), keep sensitive play/turns bytes in private unique temp
// files, and never reroute an explicit Save As pick.
import Darwin
import Foundation

/// Central leaf validation + containment + exclusive reservation for
/// default save destinations (pure except the reserving calls).
public enum SaveDestinations {
    /// Leaf cap in UTF-8 bytes (NAME_MAX 255 minus room for " N"
    /// suffixes). The extension is preserved when it fits.
    public static let maxLeafBytes = 200

    /// Safe single path component for a remote name: separators and
    /// controls become `_`, blank/`.`/`..` become "download", the
    /// result is capped at `maxLeafBytes` UTF-8 bytes with the
    /// extension preserved. Never empty, never `.`/`..`, never
    /// contains `/`.
    public static func sanitizeLeaf(_ name: String) -> String {
        var leaf = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        leaf = leaf.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init).joined()
        leaf = leaf.trimmingCharacters(in: .whitespacesAndNewlines)
        if leaf.isEmpty || leaf == "." || leaf == ".." { return "download" }
        guard leaf.utf8.count > maxLeafBytes else { return leaf }
        let ns = leaf as NSString
        let ext = ns.pathExtension
        if !ext.isEmpty, ext.utf8.count <= 24, ext.utf8.count + 1 < maxLeafBytes {
            let stem = ns.deletingPathExtension
            let keep = cappedPrefix(stem, bytes: maxLeafBytes - ext.utf8.count - 1)
            return keep + "." + ext
        }
        return cappedPrefix(leaf, bytes: maxLeafBytes)
    }

    /// Longest prefix of `s` fitting `bytes` UTF-8 bytes (never splits
    /// a grapheme cluster).
    static func cappedPrefix(_ s: String, bytes: Int) -> String {
        var out = ""
        for ch in s {
            guard (out + String(ch)).utf8.count <= bytes else { break }
            out.append(ch)
        }
        return out.isEmpty ? "download" : out
    }

    /// `dir` + sanitized `leaf`, or nil when the result escapes `dir`
    /// (path-component comparison, never a string-prefix check).
    public static func containedURL(dir: URL, leaf: String) -> URL? {
        let clean = dir.standardizedFileURL
        let url = clean.appendingPathComponent(sanitizeLeaf(leaf), isDirectory: false)
        let dc = clean.pathComponents
        let uc = url.standardizedFileURL.pathComponents
        guard Array(uc.prefix(dc.count)) == dc else { return nil }
        return url
    }

    /// Claim `leaf` in `dir` exclusively: creates the empty file with
    /// `O_CREAT|O_EXCL` (a racing writer gets EEXIST and takes the
    /// next name), appending " N" before the extension on collision.
    /// Returns the claimed URL with its open handle, or nil when the
    /// directory is unusable. The caller holds the handle for the
    /// flight (it closes when the flight releases it) and either writes
    /// through it or hands the path to the core download, which
    /// overwrites the empty claim; on failure remove the claim.
    /// Creates `dir` (including parents) first.
    public static func reserve(
        dir: URL, leaf: String, maxTries: Int = 100
    ) -> (url: URL, handle: FileHandle)? {
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        // F3: work from ONE sanitized base with suffix space reserved
        // inside the byte cap — re-sanitizing "name 2" at the cap used
        // to truncate the counter away and retry the same name forever.
        let clean = sanitizeLeaf(leaf)
        let cleanNS = clean as NSString
        let ext = cleanNS.pathExtension
        let stem = ext.isEmpty ? clean : cleanNS.deletingPathExtension
        for n in 1 ... max(1, maxTries) {
            let candidate = n == 1 ? clean : numberedLeaf(stem: stem, ext: ext, n: n)
            guard let url = containedURL(dir: dir, leaf: candidate) else { return nil }
            // NUL in the path fails closed (no claim ever created).
            let fd: Int32
            do {
                fd = try url.path.withCheckedCString { ptr in
                    Darwin.open(ptr, O_CREAT | O_EXCL | O_WRONLY, 0o600)
                }
            } catch {
                return nil
            }
            if fd >= 0 {
                return (url, FileHandle(fileDescriptor: fd, closeOnDealloc: true))
            }
            // F3: collision-only retry — any other open error (EACCES,
            // ENOTDIR, ENOSPC, EROFS) fails fast instead of burning
            // retries on a name that can never succeed.
            if errno != EEXIST { return nil }
        }
        return nil
    }

    /// "stem N.ext" (or "stem N" without extension) fitting
    /// `maxLeafBytes` UTF-8 bytes: suffix space comes out of the stem,
    /// so the counter always survives (F3).
    static func numberedLeaf(stem: String, ext: String, n: Int) -> String {
        let suffix = " \(n)"
        if ext.isEmpty {
            return cappedPrefix(stem, bytes: maxLeafBytes - suffix.utf8.count) + suffix
        }
        let keep = cappedPrefix(
            stem, bytes: maxLeafBytes - suffix.utf8.count - 1 - ext.utf8.count)
        return keep + suffix + "." + ext
    }

    /// Reserve, write the full bytes through the claim, close.
    /// Returns the written URL, or nil (nothing written).
    @discardableResult
    public static func reserveAndWrite(
        dir: URL, leaf: String, bytes: Data
    ) -> URL? {
        guard let (url, handle) = reserve(dir: dir, leaf: leaf) else { return nil }
        do {
            try handle.write(contentsOf: bytes)
            try handle.close()
            return url
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    /// Drop an exclusive claim the fetcher did not honor (demo/test
    /// fetchers return their own path; the live core echoes `dest`):
    /// keeps zero-byte litter out of the folder. No-op when the
    /// fetcher wrote the claimed path.
    public static func reconcileClaim(_ claim: URL, returnedPath: String) {
        let got = URL(fileURLWithPath: returnedPath).standardizedFileURL.path
        guard got != claim.standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: claim)
    }

    /// Next free "name", "name 2.ext", … (pure shape for callers that
    /// keep their own existence check, e.g. UI previews). The counter
    /// fits the byte cap (suffix space reserved) and never traps: an
    /// overflowing counter restarts small so the retry still terminates.
    public static func suffixed(_ leaf: String) -> String {
        let ns = sanitizeLeaf(leaf) as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        let base: String
        let n: Int
        // Continue an existing "base N" counter instead of stacking.
        if let m = stem.range(of: #" \d+$"#, options: .regularExpression) {
            base = String(stem[..<m.lowerBound])
            // F3: checked numbering — `Int` is nil past Int.max (and `+1`
            // on Int.max traps), so count overflow restarts instead of
            // crashing or stalling.
            if let cur = Int(stem[m].dropFirst()) {
                let (next, overflow) = cur.addingReportingOverflow(1)
                n = overflow ? 2 : next
            } else {
                n = 2
            }
        } else {
            base = stem
            n = 2
        }
        return numberedLeaf(stem: sanitizeLeaf(base), ext: ext, n: n)
    }

    /// Private unique temp file for sensitive play/turns bytes: one
    /// fresh 0700 subdir per call under the process temp dir, so names
    /// never collide across items and nothing is predictable. The
    /// caller deletes the file (and dir) after use.
    public static func privateTempFile(label: String, leaf: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "\(label)-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        return containedURL(dir: dir, leaf: leaf)
    }

    /// True when `url` is a file this stack created: inside the process
    /// temp dir and directly under a `<label>-<uuid>` dir (label match
    /// only — never a substitute for containment, which is checked
    /// first). Stream URLs, demo caches, and fetcher-chosen paths fail.
    public static func isOwnedTempFile(_ url: URL, label: String) -> Bool {
        guard url.isFileURL, isInTempDir(url) else { return false }
        let parent = url.deletingLastPathComponent().lastPathComponent
        guard parent.hasPrefix(label + "-"), parent.count > label.count + 1 else { return false }
        return UUID(uuidString: String(parent.dropFirst(label.count + 1))) != nil
    }

    /// True when `url` is a file under the process temp dir
    /// (path-component containment, never a string-prefix check).
    public static func isInTempDir(_ url: URL) -> Bool {
        let tmp = FileManager.default.temporaryDirectory.standardizedFileURL
        let tc = tmp.pathComponents
        let uc = url.standardizedFileURL.pathComponents
        return Array(uc.prefix(tc.count)) == tc
    }

    /// Remove a temp file (and its now-empty parent) made by
    /// `privateTempFile`. Refuses anything not strictly inside the process
    /// temp dir (the temp root itself is never removable, and containment
    /// is proven by path components, never a string prefix), and anything
    /// that exists without being a regular file — directories, symlinks
    /// and special files are never touched, because a returned path may
    /// have been replaced mid-flight. A path that no longer exists still
    /// clears its empty parent (callers pass the file before it exists).
    public static func removeTempFile(_ url: URL?) {
        guard let url, url.isFileURL else { return }
        let tmp = FileManager.default.temporaryDirectory.standardizedFileURL
        let target = url.standardizedFileURL
        guard isStrictlyInTempDir(target, tmp: tmp) else { return }
        if FileManager.default.fileExists(atPath: target.path) {
            guard (try? target.resourceValues(forKeys: [.isRegularFileKey]))?
                .isRegularFile == true
            else { return }
        }
        try? FileManager.default.removeItem(at: target)
        let parent = target.deletingLastPathComponent()
        guard isStrictlyInTempDir(parent, tmp: tmp),
              (try? parent.resourceValues(forKeys: [.isDirectoryKey]))?
                  .isDirectory == true,
              (try? FileManager.default.contentsOfDirectory(
                  at: parent, includingPropertiesForKeys: nil))?.isEmpty == true
        else { return }
        try? FileManager.default.removeItem(at: parent)
    }

    /// Strict descendant containment under the process temp dir: the temp
    /// root itself is not "inside" temp (the old prefix check admitted
    /// equality).
    private static func isStrictlyInTempDir(_ url: URL, tmp: URL) -> Bool {
        let tc = tmp.pathComponents
        let uc = url.pathComponents
        return uc.count > tc.count && Array(uc.prefix(tc.count)) == tc
    }

    /// Remove a temp file only when this stack created it under `label`
    /// (P2-B08: ownership travels with the removal — callers never infer it
    /// from a returned pathname alone).
    public static func removeOwnedTempFile(_ url: URL?, label: String) {
        guard let url, isOwnedTempFile(url, label: label) else { return }
        removeTempFile(url)
    }

    /// Demo destination for a caller-supplied path: always inside an
    /// owned temp subdir (per label), using only the sanitized leaf —
    /// a hostile or absolute `dest` can neither escape nor be honored.
    public static func demoDestination(label: String, for dest: String) -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(label, isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let leaf = sanitizeLeaf((dest as NSString).lastPathComponent)
        return (containedURL(dir: dir, leaf: leaf) ?? dir.appendingPathComponent("download")).path
    }
}
