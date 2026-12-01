// SharedFileLinkScopeTests.swift — review-sec4 (S11): sharing-link
// cache is keyed by account/drive/item/permission/scope, the returned
// scope is validated, and late completions never copy cross-account.
// Synthetic fetchers only; never the network or pasteboard.
import XCTest

@testable import OstMacCore

@MainActor
final class SharedFileLinkScopeTests: XCTestCase {
    private func file(_ id: String = "i1") -> SharedFile {
        SharedFile(id: id, name: "\(id).docx", size: 10, drive_id: "D1")
    }

    private func row(_ id: String = "i1") -> UnifiedFileRow {
        UnifiedFileRow(file: file(id), source: .chat, sourceName: "C")
    }

    // MARK: - scope separation (SharedFilesStore)

    /// A cached anonymous link must not satisfy an organization ask
    /// (or vice versa): each scope refetches and caches separately.
    func testAnonymousCachedLinkNotReusedForOrganization() async {
        let copied = LockedBox<[String]>([])
        let calls = LockedBox<[String]>([])
        let store = SharedFilesStore(
            link: { _, _, scope in
                calls.mutate { $0.append(scope) }
                return SharedFileLinkResponse(ok: true, link: "https://sp/share/\(scope)", scope: scope)
            },
            copyLink: { s in copied.mutate { $0.append(s) } }
        )
        store.shareLink(file(), scope: "anonymous")
        await TestWait.until { store.link(for: self.file(), scope: "anonymous") != nil }
        XCTAssertEqual(store.link(for: file(), scope: "anonymous"), "https://sp/share/anonymous")
        XCTAssertNil(store.link(for: file(), scope: "organization"))
        // Organization ask refetches (no reuse of the anonymous link).
        store.shareLink(file(), scope: "organization")
        await TestWait.until { store.link(for: self.file(), scope: "organization") != nil }
        XCTAssertEqual(calls.value, ["anonymous", "organization"])
        XCTAssertEqual(store.link(for: file(), scope: "organization"), "https://sp/share/organization")
        XCTAssertEqual(
            copied.value,
            ["https://sp/share/anonymous", "https://sp/share/organization"])
    }

    /// Scope strings normalize like core (`anyone` → anonymous, blank →
    /// organization) so equivalent asks share one cache entry.
    func testScopeNormalizationSharesCacheEntry() async {
        let calls = LockedBox(0)
        let store = SharedFilesStore(
            link: { _, _, _ in
                calls.mutate { $0 += 1 }
                return SharedFileLinkResponse(ok: true, link: "https://sp/share/anon", scope: "anonymous")
            },
            copyLink: { _ in }
        )
        store.shareLink(file(), scope: "anyone")
        await TestWait.until { store.link(for: self.file(), scope: "anonymous") != nil }
        store.shareLink(file(), scope: " anonymous ")
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(store.link(for: file(), scope: "anonymous"), "https://sp/share/anon")
    }

    // MARK: - returned-scope validation

    /// A broader link than asked for is never cached or copied; the
    /// failure surfaces instead.
    func testScopeMismatchRejected() async {
        let copied = LockedBox<[String]>([])
        let store = SharedFilesStore(
            link: { _, _, _ in
                SharedFileLinkResponse(ok: true, link: "https://sp/share/anon", scope: "anonymous")
            },
            copyLink: { s in copied.mutate { $0.append(s) } }
        )
        store.shareLink(file(), scope: "organization")
        await TestWait.until { if case .error = store.state { return true } else { return false } }
        XCTAssertNil(store.link(for: file(), scope: "organization"))
        XCTAssertNil(store.link(for: file(), scope: "anonymous"))
        XCTAssertTrue(copied.value.isEmpty)
        if case let .error(m) = store.state {
            XCTAssertTrue(m.contains("scope mismatch"), "got: \(m)")
        } else {
            XCTFail("expected scope-mismatch error")
        }
    }

    /// A response with no scope (legacy core/Graph responses without
    /// one) is trusted under the REQUESTED scope: cross-scope safety
    /// comes from the cache key, so there is still no leak — and old
    /// servers keep working.
    func testMissingScopeAcceptedUnderRequestedScope() async {
        let copied = LockedBox<[String]>([])
        let store = SharedFilesStore(
            link: { _, _, _ in SharedFileLinkResponse(ok: true, link: "https://sp/share/x") },
            copyLink: { s in copied.mutate { $0.append(s) } }
        )
        store.shareLink(file(), scope: "anonymous")
        await TestWait.until(ceiling: 5) { store.link(for: self.file(), scope: "anonymous") != nil }
        XCTAssertEqual(copied.value, ["https://sp/share/x"])
        // Still scoped: the unlabeled link does not satisfy other asks.
        XCTAssertNil(store.link(for: file(), scope: "organization"))
        if case .error = store.state { XCTFail("legacy response must not error") }
    }

    // MARK: - late / cross-account completion

    /// A completion landing after an account switch is dropped: no
    /// cache write, no row stamp, no pasteboard copy, no error state.
    func testLateCompletionAfterAccountSwitchDropped() async {
        let copied = LockedBox<[String]>([])
        let store = SharedFilesStore(
            link: { _, _, scope in
                Thread.sleep(forTimeInterval: 0.3)
                return SharedFileLinkResponse(ok: true, link: "https://sp/share/\(scope)", scope: scope)
            },
            copyLink: { s in copied.mutate { $0.append(s) } }
        )
        store.accountID = "A"
        store.shareLink(file())
        store.accountID = "B" // switch while the fetch is in flight
        await TestWait.until(ceiling: 5) { store.linkingIDs.isEmpty }
        XCTAssertNil(store.link(for: file()))
        XCTAssertTrue(copied.value.isEmpty)
        XCTAssertTrue(store.files.allSatisfy { $0.share_url == nil })
    }

    /// Switching accounts drops already-cached links (they stay
    /// unreachable rather than reusable under the new account).
    func testAccountSwitchDropsCachedLinks() async {
        let store = SharedFilesStore(
            link: { _, _, scope in
                SharedFileLinkResponse(ok: true, link: "https://sp/share/\(scope)", scope: scope)
            },
            copyLink: { _ in }
        )
        store.accountID = "A"
        store.shareLink(file())
        await TestWait.until { store.link(for: self.file()) != nil }
        store.accountID = "B"
        XCTAssertNil(store.link(for: file()))
        // …and the new account refetches rather than reusing A's link.
        store.shareLink(file())
        await TestWait.until { store.link(for: self.file()) != nil }
        XCTAssertEqual(store.link(for: file()), "https://sp/share/organization")
    }

    // MARK: - UnifiedFilesStore mirror

    /// The unified store enforces the same scope separation.
    func testUnifiedScopeSeparation() async {
        let copied = LockedBox<[String]>([])
        let calls = LockedBox<[String]>([])
        let store = UnifiedFilesStore(
            link: { _, _, scope in
                calls.mutate { $0.append(scope) }
                return SharedFileLinkResponse(ok: true, link: "https://u/\(scope)", scope: scope)
            },
            copyLink: { s in copied.mutate { $0.append(s) } }
        )
        store.shareLink(row(), scope: "anonymous")
        await TestWait.until { store.link(for: self.row(), scope: "anonymous") != nil }
        XCTAssertNil(store.link(for: row(), scope: "organization"))
        store.shareLink(row(), scope: "organization")
        await TestWait.until { store.link(for: self.row(), scope: "organization") != nil }
        XCTAssertEqual(calls.value, ["anonymous", "organization"])
        XCTAssertEqual(copied.value, ["https://u/anonymous", "https://u/organization"])
    }

    /// The unified store rejects a mismatched returned scope and drops
    /// late completions after a reload.
    func testUnifiedMismatchAndLateDrop() async {
        let copied = LockedBox<[String]>([])
        let bad = UnifiedFilesStore(
            link: { _, _, _ in
                SharedFileLinkResponse(ok: true, link: "https://u/anon", scope: "anonymous")
            },
            copyLink: { s in copied.mutate { $0.append(s) } }
        )
        bad.shareLink(row(), scope: "organization")
        await TestWait.until { if case .error = bad.state { return true } else { return false } }
        XCTAssertNil(bad.link(for: row(), scope: "organization"))
        XCTAssertTrue(copied.value.isEmpty)

        let slow = UnifiedFilesStore(
            link: { _, _, scope in
                Thread.sleep(forTimeInterval: 0.3)
                return SharedFileLinkResponse(ok: true, link: "https://u/\(scope)", scope: scope)
            },
            copyLink: { s in copied.mutate { $0.append(s) } }
        )
        slow.shareLink(row())
        slow.showDemo(specs: [], rows: []) // context switch mid-flight
        await TestWait.until(ceiling: 5) { slow.linkingIDs.isEmpty }
        XCTAssertNil(slow.link(for: row()))
        XCTAssertTrue(copied.value.isEmpty)
    }

    // MARK: - multi-copy

    /// Multi-copy creates one scoped link per row and writes a single
    /// joined pasteboard entry.
    func testShareLinksJoinsScopedLinks() async {
        let copied = LockedBox<[String]>([])
        let store = UnifiedFilesStore(
            link: { _, item, scope in
                SharedFileLinkResponse(ok: true, link: "https://u/\(item)/\(scope)", scope: scope)
            },
            copyLink: { s in copied.mutate { $0.append(s) } }
        )
        store.shareLinks([row("i1"), row("i2")], scope: "anonymous")
        await TestWait.until(ceiling: 5) { copied.value.count == 1 }
        XCTAssertEqual(copied.value, ["https://u/i1/anonymous\nhttps://u/i2/anonymous"])
        XCTAssertEqual(store.link(for: row("i1"), scope: "anonymous"), "https://u/i1/anonymous")
        XCTAssertNil(store.link(for: row("i1"), scope: "organization"))
    }
}
