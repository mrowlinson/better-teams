// OutOfOfficeExternalTests.swift — review-sec4 (S12): external reply
// independence, minimal PATCH, bound rejection, explicit choice.
// Covers: parse preserves external audience/message + time zone;
// internal-only non-UTC scheduled replies round-trip without enabling
// external mail; disable sends status only; partial/reversed bounds are
// rejected before any network (never broadened to always-on).
import Foundation
import XCTest

@testable import OstMacCore

@MainActor
final class OutOfOfficeExternalTests: XCTestCase {
    private func mailbox(_ oof: String) -> Data {
        Data("{\"automaticRepliesSetting\":{\(oof)}}".utf8)
    }

    // MARK: - parse independence

    /// External audience + message parse independently of the internal
    /// text (no forced contactsOnly, no internal copy).
    func testParsePreservesExternalChoice() {
        let s = OutOfOfficeSetting.parse(mailbox(
            "\"status\":\"alwaysEnabled\"," +
                "\"internalReplyMessage\":\"gone\"," +
                "\"externalAudience\":\"all\"," +
                "\"externalReplyMessage\":\"traveling\""))
        XCTAssertEqual(s?.enabled, true)
        XCTAssertEqual(s?.message, "gone")
        XCTAssertEqual(s?.external, .all(message: "traveling"))
    }

    /// Explicit "none" parses as none (internal-only stays internal).
    func testParseExternalNoneStaysNone() {
        let s = OutOfOfficeSetting.parse(mailbox(
            "\"status\":\"alwaysEnabled\"," +
                "\"internalReplyMessage\":\"gone\"," +
                "\"externalAudience\":\"none\""))
        // Explicit type: bare `.none` would resolve to Optional.none.
        XCTAssertEqual(s?.external, OutOfOfficeExternal.none)
    }

    /// The scheduled bound time zone parses and round-trips (never
    /// forced to UTC).
    func testParsePreservesBoundTimeZone() throws {
        let s = try XCTUnwrap(OutOfOfficeSetting.parse(mailbox(
            "\"status\":\"scheduled\"," +
                "\"internalReplyMessage\":\"m\"," +
                "\"externalAudience\":\"none\"," +
                "\"scheduledStartDateTime\":{\"dateTime\":\"2026-11-18T09:00:00\",\"timeZone\":\"America/New_York\"}," +
                "\"scheduledEndDateTime\":{\"dateTime\":\"2026-11-19T09:00:00\",\"timeZone\":\"America/New_York\"}")))
        XCTAssertEqual(s.timeZone.identifier, "America/New_York")
        XCTAssertEqual(s.external, .none)
        let oof = try XCTUnwrap(s.patchBody()["automaticRepliesSetting"] as? [String: Any])
        XCTAssertEqual(oof["status"] as? String, "scheduled")
        XCTAssertEqual(
            (oof["scheduledStartDateTime"] as? [String: String])?["timeZone"],
            "America/New_York")
        XCTAssertEqual(oof["externalAudience"] as? String, "none")
        XCTAssertNil(oof["externalReplyMessage"])
        XCTAssertEqual(oof["internalReplyMessage"] as? String, "m")
    }

    /// Round-trip of an internal-only, non-UTC scheduled reply: the
    /// save re-emits the parsed zone and still enables no external mail.
    func testInternalOnlyNonUTCRoundTrip() throws {
        let parsed = try XCTUnwrap(OutOfOfficeSetting.parse(mailbox(
            "\"status\":\"scheduled\"," +
                "\"internalReplyMessage\":\"back soon\"," +
                "\"externalAudience\":\"none\"," +
                "\"scheduledStartDateTime\":{\"dateTime\":\"2026-11-18T09:00:00\",\"timeZone\":\"Europe/Berlin\"}," +
                "\"scheduledEndDateTime\":{\"dateTime\":\"2026-11-19T09:00:00\",\"timeZone\":\"Europe/Berlin\"}")))
        XCTAssertNil(parsed.validationError)
        let oof = try XCTUnwrap(parsed.patchBody()["automaticRepliesSetting"] as? [String: Any])
        XCTAssertEqual(oof["status"] as? String, "scheduled")
        XCTAssertEqual(
            (oof["scheduledEndDateTime"] as? [String: String])?["timeZone"], "Europe/Berlin")
        XCTAssertEqual(oof["externalAudience"] as? String, "none")
        XCTAssertNil(oof["externalReplyMessage"])
    }

    // MARK: - minimal PATCH

    /// Disable sends status only: no internal text, no external copy.
    func testOffBodyCarriesNoMessages() {
        let oof = OutOfOfficeSetting.off.patchBody()["automaticRepliesSetting"] as? [String: Any]
        XCTAssertEqual(oof?["status"] as? String, "disabled")
        XCTAssertNil(oof?["internalReplyMessage"])
        XCTAssertNil(oof?["externalReplyMessage"])
        XCTAssertNil(oof?["externalAudience"])
    }

    /// Explicit external choice is honored verbatim (contacts + all).
    func testExplicitExternalChoiceRoundTrips() throws {
        for external in [OutOfOfficeExternal.contactsOnly(message: "c"), .all(message: "e")] {
            let s = OutOfOfficeSetting(enabled: true, message: "m", external: external)
            let inner = try XCTUnwrap(s.patchBody()["automaticRepliesSetting"])
            let reparsed = OutOfOfficeSetting.parse(try JSONSerialization.data(
                withJSONObject: ["automaticRepliesSetting": inner]))
            XCTAssertEqual(reparsed, s)
        }
    }

    // MARK: - bound rejection

    /// A partially parsed schedule (one bound) is invalid: the body
    /// keeps the scheduled shape (never always-on) and the save paths
    /// refuse it before any network.
    func testPartialScheduleRejectedBeforeNetwork() throws {
        let s = try XCTUnwrap(OutOfOfficeSetting.parse(mailbox(
            "\"status\":\"scheduled\"," +
                "\"internalReplyMessage\":\"m\"," +
                "\"scheduledStartDateTime\":{\"dateTime\":\"2026-11-18T09:00:00\",\"timeZone\":\"UTC\"}")))
        XCTAssertNotNil(s.validationError)
        let oof = try XCTUnwrap(s.patchBody()["automaticRepliesSetting"] as? [String: Any])
        XCTAssertEqual(oof["status"] as? String, "scheduled")
        XCTAssertNotEqual(oof["status"] as? String, "alwaysEnabled")
        // Graph client: no PATCH leaves the stub.
        let stub = OOOStubHTTP()
        XCTAssertThrowsError(try oooClient(stub).save(s)) { e in
            XCTAssertTrue(String(describing: e).contains("both a start and an end"))
        }
        XCTAssertTrue(stub.calls.isEmpty)
        // Store: no network, error recorded, previous setting kept.
        let store = OutOfOfficeStore(client: oooClient(OOOStubHTTP()))
        store.save(s)
        XCTAssertEqual(store.setting, .off)
        XCTAssertEqual(store.error, s.validationError)
    }

    /// Reversed bounds are rejected the same way (no network).
    func testReversedScheduleRejectedBeforeNetwork() throws {
        let start = Date(timeIntervalSince1970: 1_764_000_000)
        let s = OutOfOfficeSetting(
            enabled: true, start: start, end: start.addingTimeInterval(-60),
            message: "m", external: .none)
        XCTAssertNotNil(s.validationError)
        let stub = OOOStubHTTP()
        XCTAssertThrowsError(try oooClient(stub).save(s))
        XCTAssertTrue(stub.calls.isEmpty)
    }

    /// Valid settings still validate clean and save over PATCH.
    func testValidScheduleSaves() throws {
        let start = Date(timeIntervalSince1970: 1_764_000_000)
        let s = OutOfOfficeSetting(
            enabled: true, start: start, end: start.addingTimeInterval(3600),
            message: "m", external: .none)
        XCTAssertNil(s.validationError)
        let stub = OOOStubHTTP()
        try oooClient(stub).save(s)
        XCTAssertEqual(stub.calls.count, 1)
        XCTAssertEqual(stub.calls[0].method, "PATCH")
    }
}
