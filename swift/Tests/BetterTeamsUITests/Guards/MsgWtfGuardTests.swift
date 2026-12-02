// MsgWtfGuardTests.swift — lane msg-wtf: WebKit removeData must run on the
// main thread at every UI removal site (msg-p05 WTFCrash follow-up). The
// view/sink call sites are alert- and window-gated, so no direct unit test
// can observe their executor — these source guards pin the isolation that
// keeps them on main. Pre-fix the pinned text is absent (red).
import XCTest

final class MsgWtfGuardTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/\(path)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// AdvancedPane.resetCaches: the struct is nonisolated, so a bare
    /// Task {} would run WebKit's removeData on the cooperative pool.
    func testResetCachesTaskIsMainActor() throws {
        let src = try source("BetterTeamsUI/Settings/AdvancedPane.swift")
        let start = try XCTUnwrap(src.range(of: "private func resetCaches()"))
        let end = try XCTUnwrap(src.range(of: "maintenanceResult = \"Caches reset.\""))
        let body = src[start.lowerBound..<end.upperBound]
        XCTAssertTrue(
            body.contains("Task { @MainActor in"),
            "resetCaches must hop to MainActor before removeData")
    }

    /// AppState removeCaches hook: the hook is a nonisolated async closure,
    /// so awaiting it from @MainActor still runs its body on the
    /// cooperative pool — the direct removeData call must hop back via
    /// MainActor.run. (A live WebKit crash was not reproducible with a bare
    /// store in this harness, so no direct unit test can observe the
    /// executor here; this guard pins the hop. Executor premise: only the
    /// async hook leaves the actor — the sync hooks run on the caller —
    /// and enqueueTransition's Task { @MainActor } shows the codebase
    /// treats that hop as explicit.)
    func testRemoveCachesPurgeHopsToMainActor() throws {
        let src = try source("OstMacCore/AppState.swift")
        let start = try XCTUnwrap(src.range(of: "removeCaches: { [weak self] record in"))
        let end = try XCTUnwrap(src.range(of: "forgetAccountSettled(record.id)"))
        let body = src[start.lowerBound..<end.upperBound]
        XCTAssertTrue(body.contains("removeData("), "control: the purge call is still there")
        XCTAssertTrue(
            body.contains("await MainActor.run"),
            "purge removeData must hop to MainActor before the call")
    }

    /// ShellWindowController btPurgeWebSession chain: Combine delivers on
    /// the poster's thread and the removal hook posts off-main, so the
    /// chain must hop to the main queue before forgetAccount — otherwise
    /// FrameHost.removeData runs on the cooperative pool despite
    /// FrameHost's @MainActor (unenforced at the call site in Swift 5).
    func testPurgeWebSessionChainReceivesOnMain() throws {
        let src = try source("BetterTeamsUI/Shell/ShellWindowController.swift")
        let start = try XCTUnwrap(src.range(of: ".btPurgeWebSession"))
        let tail = src[start.lowerBound...]
        let sink = try XCTUnwrap(tail.range(of: ".sink"))
        let chain = tail[..<sink.lowerBound]
        XCTAssertTrue(
            chain.contains(".receive(on: DispatchQueue.main)"),
            "purge chain must receive on main before forgetAccount")
    }
}
