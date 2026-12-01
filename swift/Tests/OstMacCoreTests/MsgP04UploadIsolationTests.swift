// MsgP04UploadIsolationTests.swift — lane msg-p04 (P2-B07): queued uploads and
// attachment lookups must not cross the account boundary. Uses only the
// pre-existing public API so each test also runs against the unfixed tree.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP04UploadIsolationTests: XCTestCase {
    /// An account switch must cancel queued-but-unstarted uploads: the
    /// second upload belongs to the old context and must never run.
    func testSwitchCancelsForeignQueuedUploads() async {
        let seen = LockedBox<[String]>([])
        let gate = DispatchSemaphore(value: 0)
        let store = SharedFilesStore(
            list: { _, _ in SharedFilesResponse(ok: true, files: []) },
            upload: { _, path in
                seen.mutate { $0.append(path) }
                if path.hasSuffix("a.pdf") {
                    _ = gate.wait(timeout: .now() + TestWait.hangCeiling)
                }
                return SharedFileUploadResponse(
                    ok: true, file: SharedFile(id: "u-\(path)", name: "f", size: 1))
            })
        store.open(chatID: "c")
        let listed = await settle { store.state == .empty }
        XCTAssertTrue(listed)
        store.upload(paths: ["/tmp/a.pdf", "/tmp/b.pdf"])
        let firstLanded = await settle { seen.value.count == 1 }
        XCTAssertTrue(firstLanded)
        store.accountID = "B"
        store.resetForAccount()
        gate.signal()
        let drained = await settle { !store.uploading }
        XCTAssertTrue(drained)
        XCTAssertEqual(seen.value, ["/tmp/a.pdf"])
        XCTAssertTrue(store.files.isEmpty)
    }

    /// resetForAccount must drop attachment-lookup state (rows the old
    /// account resolved must not linger for the new one).
    func testResetClearsAttachmentLookups() async {
        let store = SharedFilesStore(
            messageFiles: { _, _ in
                SharedFilesResponse(
                    ok: true,
                    files: [SharedFile(id: "m1", name: "a.pdf", size: 1)])
            })
        store.resolveAttachments(chatID: "c", messageID: "m")
        let lookedUp = await settle { !store.attachmentFiles.isEmpty }
        XCTAssertTrue(lookedUp)
        XCTAssertTrue(store.hasLookedUp(chatID: "c", messageID: "m"))
        store.resetForAccount()
        XCTAssertTrue(store.attachmentFiles.isEmpty)
        XCTAssertNil(store.attachmentsChatID)
        XCTAssertFalse(store.hasLookedUp(chatID: "c", messageID: "m"))
    }

    /// An upload bound to an account must not run on the ambient profile
    /// when no runner can bind it: fail closed, never call the transport.
    func testBoundUploadFailsClosedWithoutRunner() async {
        let seen = LockedBox<[String]>([])
        let store = SharedFilesStore(
            list: { _, _ in SharedFilesResponse(ok: true, files: []) },
            upload: { _, path in
                seen.mutate { $0.append(path) }
                return SharedFileUploadResponse(
                    ok: true, file: SharedFile(id: "u", name: "f", size: 1))
            })
        store.accountID = "A"
        store.open(chatID: "c")
        let listed = await settle { store.state == .empty }
        XCTAssertTrue(listed)
        store.upload(paths: ["/tmp/a.pdf"])
        let failedClosed = await settle {
            if case .error = store.state { return true }
            return false
        }
        XCTAssertTrue(failedClosed)
        XCTAssertTrue(seen.value.isEmpty)
        XCTAssertFalse(store.uploading)
    }

    private func settle(_ cond: @MainActor () -> Bool) async -> Bool {
        await TestWait.until { cond() }
    }
}
