// AbiOwnershipTests.swift — review-abi2 B4: byte-ownership and media
// layout contract, covered against the linked core (staticlib in the
// test bundle). Offline only: no network, no sign-in, no hardware.
// Queue tests drain first (precedent: LiveAvTests), so adjacent queue
// users cannot flake them; XCTest runs serially.
import XCTest

@testable import OstMacCore

final class AbiOwnershipTests: XCTestCase {
    // MARK: - NUL rejection (B4)

    func testCheckedCStringPassesOrdinaryContent() throws {
        let seen = try "hello wörld 🎉".withCheckedCString { String(cString: $0) }
        XCTAssertEqual(seen, "hello wörld 🎉")
        let empty = try "".withCheckedCString { String(cString: $0) }
        XCTAssertEqual(empty, "")
    }

    func testCheckedCStringRejectsEmbeddedNUL() {
        XCTAssertThrowsError(try "ab\0cd".withCheckedCString { _ in })
        XCTAssertThrowsError(try "\0".withCheckedCString { _ in })
        XCTAssertThrowsError(try "trailing\0".withCheckedCString { _ in })
    }

    /// The optional-string routers every FFI call site funnels through
    /// must reject NUL too. Red pre-fix (routers used `withCString`),
    /// green post-fix.
    func testOptionalCStringRoutersRejectEmbeddedNUL() {
        XCTAssertThrowsError(try withOptCString("ab\0cd") { _ in })
        XCTAssertNoThrow(try withOptCString("plain") { _ in })
        XCTAssertNoThrow(try withOptCString(nil) { _ in })
    }

    /// Documents the platform hazard the checked API closes: a NUL
    /// inside the Swift string truncates at the FFI boundary with no
    /// error. Passes pre- and post-fix by design (the rejection tests
    /// above are the regression proof for the fix).
    func testWithCStringTruncatesAtEmbeddedNUL() {
        let readBack = "ab\0cd".withCString { String(cString: $0) }
        XCTAssertEqual(readBack, "ab")
    }

    // MARK: - base64 pre-expansion caps (msg-p2d M15)

    func testValidatedMediaBytesAdmitsExactCap() throws {
        // 3 bytes -> exactly 4 chars; the bound admits the edge.
        let data = try RustCore.validatedMediaBytes("AQID", maxBytes: 3)
        XCTAssertEqual(data, Data([1, 2, 3]))
        // Padded form of 1 byte under a 1-byte cap.
        XCTAssertEqual(try RustCore.validatedMediaBytes("QQ==", maxBytes: 1), Data([65]))
    }

    func testValidatedMediaBytesRejectsOversizeBeforeExpansion() {
        // 12 chars decode to 9 bytes; both over a 3-byte cap.
        XCTAssertThrowsError(try RustCore.validatedMediaBytes("AQIDBAUGBwgJ", maxBytes: 3))
        // Garbage is still reported as bad base64, not as oversize.
        XCTAssertThrowsError(try RustCore.validatedMediaBytes("!!!", maxBytes: 3))
    }

    // MARK: - Linked poll contract (B4)

    private func drainIncoming() throws {
        var n = 0
        while try RustCore.videoPollIncoming().au != nil, n < 128 { n += 1 }
        XCTAssertLessThan(n, 128)
    }

    /// Absent paths report none (0 = `out` NULL): unknown source and
    /// an undriven remote slot. Exercises the non-adopted branch of
    /// all three poll wrappers.
    func testAbsentPollsReportNone() throws {
        try drainIncoming()
        let quiet = try RustCore.videoPollSource(0xDEAD_BEEF)
        XCTAssertNil(quiet.au)
        var n = 0
        while try RustCore.videoPollRemote().frame != nil, n < 8 { n += 1 }
        XCTAssertNil(try RustCore.videoPollRemote().frame)
    }

    /// Adopt path: pushed NALs round-trip bit-identical through the
    /// engine (adopt with the reported length, free exactly once —
    /// a mismatch here would corrupt or crash, not just mismatch).
    func testSendPushPollAdoptsFreesExactLength() throws {
        try drainIncoming()
        let nals = [Data([0x65, 0x00, 0x01]), Data([0x41, 0x02, 0x03, 0x04])]
        let push = try RustCore.videoSendPush(nals: nals)
        XCTAssertGreaterThanOrEqual(push.queued, 1)
        let lb = try RustCore.liveLoopback()
        XCTAssertGreaterThanOrEqual(lb.aus, 1)
        XCTAssertEqual(lb.nals, nals.count)
        let poll = try RustCore.videoPollIncoming()
        XCTAssertEqual(try XCTUnwrap(poll.au).nals, nals)
        XCTAssertNil(try RustCore.videoPollIncoming().au) // drained
    }
}
