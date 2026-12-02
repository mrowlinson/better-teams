// MsgP4aManageScopeTests.swift — lane msg-p4a F4: manage completions bind
// to (account, chat, generation); stale failures never paint the new view.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP4aManageScopeTests: XCTestCase {
    private nonisolated func file(_ id: String, _ name: String) -> SharedFile {
        SharedFile(id: id, name: name, size: 100, drive_id: "D1")
    }

    private func settle(
        _ what: String = "", timeout: Double = 5,
        file: StaticString = #filePath, line: UInt = #line,
        cond: @escaping () -> Bool
    ) async {
        await TestWait.until(ceiling: max(timeout, TestWait.hangCeiling), interval: 0.02) { cond() }
        XCTAssertTrue(cond(), "settle timeout: \(what)", file: file, line: line)
    }

    /// A rename in flight when the account switches (same chat id, no
    /// reset) must not patch the new account's list with the old row.
    func testRenameCompletionDroppedAfterAccountSwitch() async {
        let gate = DispatchSemaphore(value: 0)
        let f = file("f1", "old.pdf")
        let renamed = file("f1", "new.pdf")
        let store = SharedFilesStore(
            list: { _, _ in SharedFilesResponse(ok: true, files: [f]) },
            rename: { _, _, _ in
                _ = gate.wait(timeout: .now() + TestWait.hangCeiling)
                return SharedFileManageResponse(ok: true, file: renamed)
            })
        store.accountID = "A"
        store.open(chatID: "c")
        await settle("root") { store.state == .loaded }
        store.rename(f, to: "new.pdf")
        await settle("flight") { store.managingIDs.contains("f1") }
        // Same chat id under a new account, no generation reset: the
        // completion must still be recognized as foreign.
        store.accountID = "B"
        gate.signal()
        await settle("drain") { !store.managingIDs.contains("f1") }
        XCTAssertEqual(
            store.files.map(\.name), ["old.pdf"],
            "another account's completion must not rename this view")
    }

    /// A rename that fails after navigating to another chat must not
    /// paint the new chat's state with the old chat's error.
    func testManageErrorStaysWithOwningChat() async {
        let gate = DispatchSemaphore(value: 0)
        let f = file("f1", "old.pdf")
        let store = SharedFilesStore(
            list: { _, _ in SharedFilesResponse(ok: true, files: [f]) },
            rename: { _, _, _ in
                _ = gate.wait(timeout: .now() + TestWait.hangCeiling)
                throw CoreCallError.failed("rename down")
            })
        store.open(chatID: "chatA")
        await settle("root A") { store.state == .loaded }
        store.rename(f, to: "new.pdf")
        await settle("flight") { store.managingIDs.contains("f1") }
        store.open(chatID: "chatB")
        await settle("root B") { store.chatID == "chatB" && store.state == .loaded }
        gate.signal()
        await settle("drain") { !store.managingIDs.contains("f1") }
        if case .error(let m) = store.state {
            XCTFail("stale failure painted the new view: \(m)")
        }
        XCTAssertEqual(store.chatID, "chatB")
    }
}
