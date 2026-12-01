// MsgP04UploadBindingTests.swift — lane msg-p04 (P2-B07): the upload and
// attachment transports run under the captured account (RecordingAccountCore
// Runner records the account each op ran under). Green-only: these use the
// coreRunner seam the fix introduces; red-proof via selective revert of the
// runner call site (see REPORT.md).
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP04UploadBindingTests: XCTestCase {
    /// The FFI upload runs under the initiation-time account, even when the
    /// switch lands mid-flight; the late completion never paints the new
    /// account's view.
    func testInFlightUploadCompletesUnderCapturedAccount() async {
        let runner = RecordingAccountCoreRunner()
        let gate = DispatchSemaphore(value: 0)
        let store = SharedFilesStore(
            list: { _, _ in SharedFilesResponse(ok: true, files: []) },
            upload: { _, _ in
                _ = gate.wait(timeout: .now() + TestWait.hangCeiling)
                return SharedFileUploadResponse(
                    ok: true, file: SharedFile(id: "u", name: "f", size: 1))
            })
        store.coreRunner = runner
        store.accountID = "A"
        store.open(chatID: "c")
        let listed = await TestWait.until { store.state == .empty }
        XCTAssertTrue(listed)
        store.upload(paths: ["/tmp/a.pdf"])
        let bound = await TestWait.until(ceiling: 5) { runner.accounts == ["A"] }
        XCTAssertTrue(bound)
        store.accountID = "B"
        store.resetForAccount()
        gate.signal()
        let drained = await TestWait.until { !store.uploading }
        XCTAssertTrue(drained)
        XCTAssertEqual(runner.accounts, ["A"])
        XCTAssertTrue(store.files.isEmpty)
    }

    /// Completed rows are keyed by (account, chat): reopening the same chat
    /// under another account shows only that account's rows.
    func testCompletedRowsStayWithOwningAccount() async {
        let runner = RecordingAccountCoreRunner()
        let store = SharedFilesStore(
            list: { _, _ in SharedFilesResponse(ok: true, files: []) },
            upload: { _, _ in
                SharedFileUploadResponse(
                    ok: true, file: SharedFile(id: "u", name: "f", size: 1))
            })
        store.coreRunner = runner
        store.accountID = "A"
        store.open(chatID: "c")
        let listed = await TestWait.until { store.state == .empty }
        XCTAssertTrue(listed)
        store.upload(paths: ["/tmp/a.pdf"])
        let painted = await TestWait.until { store.files.count == 1 }
        XCTAssertTrue(painted)
        store.accountID = "B"
        store.resetForAccount()
        store.open(chatID: "c")
        let relisted = await TestWait.until { store.state == .empty }
        XCTAssertTrue(relisted)
        XCTAssertTrue(store.files.isEmpty)
        XCTAssertEqual(runner.accounts, ["A"])
    }
}
