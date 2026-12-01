// ComposerPasteTests.swift — msg-s5d High-11 pure-logic tests: every
// paste/share lands in a unique private op dir (no aliased paths),
// pasted images decode bounded, and owned temp files clean up.
import AppKit
import ImageIO
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class ComposerPasteTests: XCTestCase {
    /// Solid TIFF fixture (no display needed).
    private func tiff(width: Int, height: Int, color: NSColor = .red) throws -> Data {
        let img = NSImage(size: NSSize(width: width, height: height))
        img.lockFocus()
        color.setFill()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: width, height: height))
        img.unlockFocus()
        return try XCTUnwrap(img.tiffRepresentation)
    }

    private func pixelSize(_ png: Data) throws -> (Int, Int) {
        let src = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        return (cg.width, cg.height)
    }

    /// Two pastes never alias one path: unique private dirs, both files
    /// intact side by side (the old second-precision shared-temp name
    /// overwrote the first paste's bytes).
    func testConvertAndWriteUsesUniquePrivateDirs() throws {
        let red = try tiff(width: 24, height: 24, color: .red)
        let blue = try tiff(width: 24, height: 24, color: .blue)
        let first = try XCTUnwrap(ComposerPaste.convertAndWrite(data: red))
        let second = try XCTUnwrap(ComposerPaste.convertAndWrite(data: blue))
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(second.count, 1)
        XCTAssertNotEqual(first[0], second[0], "two pastes must not share a path")
        XCTAssertNotEqual(first[0].deletingLastPathComponent(),
                          second[0].deletingLastPathComponent(), "one private dir per paste")
        let back1 = try Data(contentsOf: first[0])
        let back2 = try Data(contentsOf: second[0])
        XCTAssertNotEqual(back1, back2, "second paste must not overwrite the first")
        XCTAssertTrue(SaveDestinations.isOwnedTempFile(first[0], label: ComposerPaste.tempLabel))
        // Last-consumer cleanup removes both files and their parents.
        SaveDestinations.removeOwnedTempFile(first[0], label: ComposerPaste.tempLabel)
        SaveDestinations.removeOwnedTempFile(second[0], label: ComposerPaste.tempLabel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first[0].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second[0].path))
    }

    /// The decode is bounded: a 6000 px-wide paste decodes at most
    /// `maxPixelSize` on the long side.
    func testConvertAndWriteBoundsLongSide() throws {
        let wide = try tiff(width: 6000, height: 100)
        let urls = try XCTUnwrap(ComposerPaste.convertAndWrite(data: wide))
        let png = try Data(contentsOf: urls[0])
        let (w, h) = try pixelSize(png)
        XCTAssertLessThanOrEqual(max(w, h), ComposerPaste.maxPixelSize)
        XCTAssertEqual(Double(min(w, h)) * 6000 / Double(max(w, h)), 100, accuracy: 2.0,
                           "aspect preserved")
        SaveDestinations.removeOwnedTempFile(urls[0], label: ComposerPaste.tempLabel)
    }

    /// Garbage bytes paste nothing (nil, no file claimed).
    func testConvertAndWriteRejectsNonImage() {
        XCTAssertNil(ComposerPaste.convertAndWrite(data: Data("not an image".utf8)))
    }
}
