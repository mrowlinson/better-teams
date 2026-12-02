// ApprovalsDetailStateTests.swift — msg-s9a: a selected request the
// store no longer holds (after loading ended) resolves to a missing
// error, never endless loading.
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class ApprovalsDetailStateTests: XCTestCase {
    func testMissingEndedRequestIsNotLoading() {
        XCTAssertEqual(
            ApprovalsDetailState.resolve(
                itemSelected: true, showing: false, loading: false, missing: true,
                error: nil, offline: false),
            .error(title: ApprovalsDetailState.errorTitle,
                   message: "That request is no longer in the list."))
    }

    func testMissingWhileLoadingStaysLoading() {
        XCTAssertEqual(
            ApprovalsDetailState.resolve(
                itemSelected: true, showing: false, loading: true, missing: true,
                error: nil, offline: false),
            .loading)
    }

    func testLegacyResolveStillLoads() {
        // The five-argument form keeps its old contract (guards cover it).
        XCTAssertEqual(
            ApprovalsDetailState.resolve(
                itemSelected: true, showing: false, loading: true, error: nil, offline: false),
            .loading)
    }
}
