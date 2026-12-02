// MsgS10bUITests — message.md §10.7 (photo pick) + §10.11 (reaction rows).
import AppKit
import UniformTypeIdentifiers
import XCTest

@testable import BetterTeamsUI
@testable import OstMacCore

@MainActor
final class MsgS10bUITests: XCTestCase {
    // MARK: - TeamPhotoPick (§10.7)

    func testPhotoTypeGateAcceptsOnlyJPEGPNG() {
        XCTAssertNil(TeamPhotoPick.checkType(.jpeg))
        XCTAssertNil(TeamPhotoPick.checkType(.png))
        XCTAssertNotNil(TeamPhotoPick.checkType(.gif))
        XCTAssertNotNil(TeamPhotoPick.checkType(.tiff))
        XCTAssertNotNil(TeamPhotoPick.checkType(nil))
    }

    func testPhotoSizePrecheck() {
        XCTAssertNil(TeamPhotoPick.checkSize(TeamPhotoPick.maxPhotoBytes))
        XCTAssertNil(TeamPhotoPick.checkSize(nil), "unknown size defers to the bounded read")
        XCTAssertNotNil(TeamPhotoPick.checkSize(TeamPhotoPick.maxPhotoBytes + 1))
    }

    func testPhotoValidateRejectsEmptyOversizeAndNonImage() {
        if case .failure(.unreadable) = TeamPhotoPick.validate(data: Data(), type: .png) {
        } else { XCTFail("empty data is unreadable") }
        let big = Data(repeating: 0, count: TeamPhotoPick.maxPhotoBytes + 1)
        if case .failure(.tooLarge) = TeamPhotoPick.validate(data: big, type: .png) {
        } else { XCTFail("oversize data is tooLarge even before decode") }
        let garbage = Data([0x00, 0x01, 0x02, 0x03, 0x04])
        if case .failure(.notAnImage) = TeamPhotoPick.validate(data: garbage, type: .png) {
        } else { XCTFail("non-image bytes are notAnImage") }
        if case .failure(.unsupportedType) = TeamPhotoPick.validate(data: garbage, type: .gif) {
        } else { XCTFail("type is checked before content") }
    }

    func testPhotoValidateAcceptsRealPNG() throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 4, bitsPerPixel: 32))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        if case .success(let data) = TeamPhotoPick.validate(data: png, type: .png) {
            XCTAssertEqual(data, png)
        } else { XCTFail("valid PNG passes") }
    }

    func testPhotoReadIsBounded() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("s10b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("big.bin")
        try Data(repeating: 0xAB, count: 100).write(to: url)
        XCTAssertThrowsError(try TeamPhotoPick.readBounded(from: url, limit: 10))
        let round = try TeamPhotoPick.readBounded(from: url, limit: 100)
        XCTAssertEqual(round.count, 100)
    }

    func testPhotoFailureMessagesAreShown() {
        for failure: TeamPhotoPick.Failure in [
            .tooLarge(1), .unsupportedType("gif"), .unreadable, .notAnImage,
        ] {
            XCTAssertFalse(TeamPhotoPick.message(for: failure).isEmpty)
        }
    }

    // MARK: - Reaction rows (§10.11)

    private func reactionItem(actor: String) -> ActivityItem {
        ActivityItem(
            kind: .reaction, chatID: "19:c@thread.v2", messageID: "m1",
            actor: actor, chatName: "General", snippet: "s", at: 1)
    }

    func testReactionRowPrefersKnownReactor() {
        XCTAssertEqual(ActivityRowModel(reactionItem(actor: "Ava")).person, "Ava")
    }

    func testReactionRowFallsBackToChatWhenReactorUnknown() {
        XCTAssertEqual(ActivityRowModel(reactionItem(actor: "")).person, "General")
    }

    func testNonReactionRowUsesActor() {
        let item = ActivityItem(
            kind: .mention, chatID: "19:c@thread.v2", messageID: "m1",
            actor: "Ava", chatName: "General", snippet: "s", at: 1)
        XCTAssertEqual(ActivityRowModel(item).person, "Ava")
    }
}
