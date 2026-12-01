// ReviewDel1CompatTests.swift — review-del1 regression tests.
//
// Old-public-API-only: every test here compiles AND runs against the
// UNFIXED tree (proving each catches its bug), then passes post-fix.
// New-API coverage (quarantine contents, account-scoped claim,
// attempting retry, rebind) lives in ReviewDel1OutboxTests.
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewDel1CompatTests: XCTestCase {
    private func tempDir() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ostmac-del1-\(UUID().uuidString)").path
    }

    // MARK: - D1: upload destination bound at enqueue

    /// Suspending uploader: blocks until `release` is signalled.
    private func heldUpload(
        _ hold: DispatchSemaphore, calls: LockedBox<[(String, String)]> = LockedBox([]),
        file: @escaping (String) -> SharedFile = { SharedFile(id: "up-\($0)", name: "a.pdf", size: 10) }
    ) -> SharedFilesStore.UploadFetcher {
        { chat, path in
            calls.mutate { $0.append((chat, path)) }
            _ = hold.wait(timeout: .now() + TestWait.hangCeiling)
            return SharedFileUploadResponse(ok: true, file: file(path))
        }
    }

    private func openedStore(
        upload: SharedFilesStore.UploadFetcher? = nil
    ) async -> SharedFilesStore {
        let store = SharedFilesStore(
            list: { _, _ in SharedFilesResponse(ok: true, files: []) },
            upload: upload ?? { _, path in
                SharedFileUploadResponse(
                    ok: true, file: SharedFile(id: "up-\(path)", name: "n", size: 10))
            })
        store.open(chatID: "19:x")
        _ = await TestWait.until { store.state == .loaded || store.state == .empty }
        return store
    }

    /// D1: two files picked in A, navigate to B mid-flight. The first
    /// completion must not paint B; reopening A shows its row.
    func testUploadCompletionStaysWithOwningChat() async {
        let hold = DispatchSemaphore(value: 0)
        let store = await openedStore(upload: heldUpload(hold))
        store.upload(paths: ["/tmp/a.pdf"])
        _ = await TestWait.until { store.uploading }
        store.open(chatID: "19:y") // navigate away mid-upload
        _ = await TestWait.until { store.state == .loaded || store.state == .empty }
        hold.signal()
        _ = await TestWait.until { !store.uploading }
        XCTAssertFalse(
            store.files.contains { $0.id == "up-/tmp/a.pdf" },
            "B's view must not show A's upload")
        store.open(chatID: "19:x")
        _ = await TestWait.until { store.files.contains { $0.id == "up-/tmp/a.pdf" } }
        XCTAssertTrue(store.files.contains { $0.id == "up-/tmp/a.pdf" })
    }

    /// D1: the FFI takes no destination folder, so a completion must
    /// never land in an arbitrary drilled folder — the row belongs to
    /// the chat root.
    func testUploadCompletionSkipsDrilledFolder() async {
        let hold = DispatchSemaphore(value: 0)
        let folder = SharedFile(id: "fld", name: "Design", size: 0, drive_id: "d1", is_folder: true)
        let store = SharedFilesStore(
            list: { _, _ in SharedFilesResponse(ok: true, files: [folder]) },
            children: { _, _, _ in SharedFileChildrenResponse(ok: true, files: []) },
            upload: heldUpload(hold))
        store.open(chatID: "19:x")
        _ = await TestWait.until { store.state == .loaded }
        store.drill(folder)
        _ = await TestWait.until { store.state == .empty && store.files.isEmpty }
        store.upload(paths: ["/tmp/a.pdf"])
        hold.signal()
        _ = await TestWait.until { !store.uploading }
        XCTAssertTrue(
            store.files.isEmpty,
            "drilled folder view must not show the chat-root upload")
        store.back()
        _ = await TestWait.until { store.files.contains { $0.id == "up-/tmp/a.pdf" } }
        XCTAssertTrue(store.files.contains { $0.id == "up-/tmp/a.pdf" })
    }

    // MARK: - D3: removed upload still runs

    /// D3: removing a waiting row while an earlier file uploads must
    /// keep the removed file from ever dispatching.
    func testRemovedRowNeverDispatches() async {
        let calls = LockedBox<[String]>([])
        let hold = DispatchSemaphore(value: 0)
        let store = ComposeAttachmentsStore(
            upload: { _, path in
                if path == "/tmp/a.pdf" {
                    _ = hold.wait(timeout: .now() + TestWait.hangCeiling)
                }
                calls.mutate { $0.append(path) }
                return SharedFileUploadResponse(
                    ok: true, file: SharedFile(id: "f-\(path)", name: "n", size: 1))
            },
            sizeProbe: { _ in 100 })
        store.stage(paths: ["/tmp/a.pdf", "/tmp/b.pdf"])
        let flight = Task { await store.uploadPending(chatID: "19:x") }
        _ = await TestWait.until { store.attachments.first?.state == .uploading }
        store.remove(id: store.attachments[1].id)
        hold.signal()
        let done = await flight.value
        XCTAssertEqual(calls.value, ["/tmp/a.pdf"])
        XCTAssertEqual(done.count, 1)
    }

    /// D3: with the process-wide gauge lease, two stores uploading at
    /// once never overlap in the core — recorded enter/exit windows are
    /// disjoint.
    func testConcurrentUploadsNeverOverlap() async {
        let events = LockedBox<[(String, Date, Date)]>([])
        func tracked(_ owner: String) -> SharedFilesStore.UploadFetcher {
            { _, path in
                let enter = Date()
                Thread.sleep(forTimeInterval: 0.3)
                let exit = Date()
                events.mutate { $0.append((owner, enter, exit)) }
                return SharedFileUploadResponse(
                    ok: true, file: SharedFile(id: "g-\(owner)", name: "n", size: 1))
            }
        }
        let tab = SharedFilesStore(
            list: { _, _ in SharedFilesResponse(ok: true, files: []) },
            upload: tracked("tab"))
        tab.open(chatID: "19:x")
        _ = await TestWait.until { tab.state == .loaded || tab.state == .empty }
        tab.upload(paths: ["/tmp/t.pdf"])
        let composer = ComposeAttachmentsStore(
            upload: tracked("composer"), sizeProbe: { _ in 100 })
        composer.stage(paths: ["/tmp/c.pdf"])
        await composer.uploadPending(chatID: "19:x")
        _ = await TestWait.until { !tab.uploading }
        let windows = events.value
        XCTAssertEqual(windows.count, 2)
        let a = windows[0], b = windows[1]
        XCTAssertTrue(
            a.2 <= b.1 || b.2 <= a.1,
            "upload windows overlapped: \(windows)")
    }

    // MARK: - D2: stable client id persisted before dispatch

    /// D2: enqueue persists a stable client message id (the dispatch
    /// idempotency key) that survives a relaunch. The unfixed tree
    /// writes no such key.
    func testEnqueuePersistsStableClientID() async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("scheduled.json")
        let now = Date()
        let store = await ScheduledSendStore(path: path)
        let item = await MainActor.run {
            store.enqueue(chatID: "19:c", chatName: "C", text: "hi",
                          fireAt: now.addingTimeInterval(3600), now: now)
        }
        XCTAssertNotNil(item)
        let raw = try! String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(raw.contains("clientMessageID"), "queue file must carry the stable client id")
        // Stability across relaunch (member-level) is pinned in
        // ReviewDel1OutboxTests; the file key alone proves the fix here.
        let second = await ScheduledSendStore(path: path)
        let pending = await MainActor.run { second.pending(for: "19:c") }
        XCTAssertEqual(pending.count, 1)
    }
}
