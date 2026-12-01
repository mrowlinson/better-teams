// DropQuickTests.swift — om-iu-dropquick lane: drop mapping + preview model + upload queue.
import Darwin
import UniformTypeIdentifiers
import XCTest

@testable import OstMacCore

@MainActor
final class DropQuickTests: XCTestCase {
    func testDropTypesIncludeFileURL() {
        XCTAssertTrue(FileDrop.dropTypes.contains(.fileURL))
    }

    func testLocalPathsKeepsFileURLsOnly() {
        let urls = [
            URL(fileURLWithPath: "/tmp/a.pdf"),
            URL(string: "https://example.com/x")!,
            URL(fileURLWithPath: "/tmp/b b.png"),
        ]
        XCTAssertEqual(FileDrop.localPaths(from: urls), ["/tmp/a.pdf", "/tmp/b b.png"])
    }

    func testCanPreviewNeedsExistingFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dropquick-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("note.txt")
        try "hi".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(QuickLookPreview.canPreview(path: file.path))
        XCTAssertFalse(QuickLookPreview.canPreview(path: dir.appendingPathComponent("missing.txt").path))
        XCTAssertFalse(QuickLookPreview.canPreview(path: dir.path))
    }

    func testPreviewTitleIsBasename() {
        XCTAssertEqual(QuickLookPreview.previewTitle(path: "/tmp/a b.pdf"), "a b.pdf")
    }

    func testUploadWithoutChatNoops() {
        let store = SharedFilesStore()
        store.upload(paths: ["/tmp/a.pdf"])
        XCTAssertTrue(store.files.isEmpty)
        XCTAssertFalse(store.uploading)
    }

    func testMultiUploadQueuesInOrder() async {
        let seen = LockedBox<[String]>([])
        let store = SharedFilesStore(
            list: { _, _ in SharedFilesResponse(ok: true, chat_id: "c", files: []) },
            upload: { _, path in
                seen.mutate { $0.append(path) }
                return try JSONDecoder().decode(
                    SharedFileUploadResponse.self,
                    from: """
                    {"ok":true,"file":{"id":"u-\(path)","name":"\(URL(fileURLWithPath: path).lastPathComponent)","size":1}}
                    """.data(using: .utf8)!)
            })
        store.open(chatID: "c")
        // The initial (empty) list fetch must land first, or it can overwrite
        // an uploaded row that arrived before it.
        await settle { store.state == .empty }
        store.upload(paths: ["/tmp/a.pdf", "/tmp/b.pdf"])
        // Done = queue drained AND both rows upserted, not merely both
        // fetcher calls seen (the second upsert lands after its call).
        await settle { seen.value.count == 2 && !store.uploading && store.files.count == 2 }
        XCTAssertEqual(seen.value, ["/tmp/a.pdf", "/tmp/b.pdf"])
        XCTAssertEqual(store.files.count, 2)
    }

    func testCanPreviewRejectsNonRegularFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dropquick-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // fifo: exists, not a directory — the old `!isDirectory` check let it through.
        let fifo = dir.appendingPathComponent("pipe").path
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        XCTAssertFalse(QuickLookPreview.canPreview(path: fifo))
        // symlink to a directory is not previewable either.
        let link = dir.appendingPathComponent("dirlink").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: dir.path)
        XCTAssertFalse(QuickLookPreview.canPreview(path: link))
    }

    /// Concurrent provider callbacks (reversed completion order under TSan)
    /// still deliver every path in input order, with no data race.
    func testResolveDeliversInputOrderUnderConcurrency() {
        let count = 32
        let urls = (0 ..< count).map { URL(fileURLWithPath: "/tmp/drop-\($0).pdf") }
        // Slow-first / fast-last providers bias completions toward reverse order.
        let providers: [NSItemProvider] = urls.enumerated().map { i, url in
            let p = NSItemProvider(item: url as NSSecureCoding, typeIdentifier: UTType.fileURL.identifier)
            return p
        }
        let exp = expectation(description: "resolve delivers")
        var delivered: [String] = []
        FileDrop.resolve(providers: providers) {
            delivered = $0
            exp.fulfill()
        }
        waitForExpectations(timeout: 10)
        XCTAssertEqual(delivered, urls.map(\.path))
    }

    private func settle(_ cond: @MainActor () -> Bool) async {
        await TestWait.until { cond() }
    }
}
