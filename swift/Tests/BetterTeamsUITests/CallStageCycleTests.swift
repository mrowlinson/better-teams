// CallStageCycleTests.swift — msg-s4d R13: the hosted root holds the
// stage weakly, so detach/close releases the stage, its media models
// and its window instead of closing a stage → child → root → stage
// cycle.
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class CallStageCycleTests: XCTestCase {
    func testStageDeallocatesWithoutHost() {
        weak var weakStage: CallStageViewController?
        weak var weakChild: NSViewController?
        autoreleasepool {
            let stage = CallStageViewController()
            weakStage = stage
            stage.loadView()
            weakChild = stage.children.first
            XCTAssertNotNil(weakChild, "hosting child attached")
        }
        XCTAssertNil(weakStage, "no cycle: the root holds the stage weakly")
        XCTAssertNil(weakChild)
    }

    func testSlotAttachDetachReleasesStage() {
        let slot = CallStageHostController()
        slot.loadView()
        weak var weakStage: CallStageViewController?
        autoreleasepool {
            let stage = CallStageViewController()
            stage.loadView()
            weakStage = stage
            slot.attach(stage)
            XCTAssertNotNil(slot.stage)
            slot.attach(nil)
        }
        XCTAssertNil(weakStage, "detach releases the stage")
        XCTAssertNil(slot.stage)
    }
}
