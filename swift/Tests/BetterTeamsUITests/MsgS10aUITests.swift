// MsgS10aUITests.swift — lane msg-s10a regressions (BetterTeamsUI).
// F2: thread post state split + displayed-channel thread selection.
// F3: lastRun honors the injected clock. F4: hidden precedence +
// rules-source observation. F5: shared moderation rule. F6: tag
// management owner gating.
import XCTest

@testable import BetterTeamsUI
@testable import OstMacCore

@MainActor
final class MsgS10aUITests: XCTestCase {
    private nonisolated static func ch(_ id: String, _ name: String) -> TeamChannel {
        TeamChannel(channelId: id, name: name)
    }

    private nonisolated static func team(_ id: String, _ channels: [TeamChannel]) -> TeamItem {
        TeamItem(teamId: id, name: id, channels: channels)
    }

    private func demoPrefs() -> ChannelPrefs {
        ChannelPrefs(pins: PinnedChannelStore(accountKey: "msg-s10a", defaults: nil),
                     rules: nil, demo: true)
    }

    // MARK: - F2: thread post states

    func testThreadPostStateSplit() {
        // No conversation (or still loading empty) → loading.
        XCTAssertEqual(ThreadPostState.state(chatMatch: false, loading: false,
                                             messagesEmpty: true, error: nil, rootFound: false), .loading)
        XCTAssertEqual(ThreadPostState.state(chatMatch: true, loading: true,
                                             messagesEmpty: true, error: nil, rootFound: false), .loading)
        // A failed load with nothing to show → failed (retryable), never
        // "no longer available".
        XCTAssertEqual(ThreadPostState.state(chatMatch: true, loading: false,
                                             messagesEmpty: true, error: "boom", rootFound: false),
                       .failed("boom"))
        // Loaded without the root → genuinely missing.
        XCTAssertEqual(ThreadPostState.state(chatMatch: true, loading: false,
                                             messagesEmpty: false, error: nil, rootFound: false), .missing)
        // Loaded with the root → the thread.
        XCTAssertEqual(ThreadPostState.state(chatMatch: true, loading: false,
                                             messagesEmpty: false, error: nil, rootFound: true), .ready)
    }

    func testThreadSelectionBindsDisplayedChannel() {
        let sel = ThreadSummaryRow.threadSelection(teamID: "t", channelID: "c", rootID: "r")
        let parsed = TeamsSelection(sel)
        XCTAssertEqual(parsed?.teamID, "t")
        XCTAssertEqual(parsed?.channelID, "c")
        XCTAssertEqual(parsed?.threadID, "r")
    }

    // MARK: - F3: injected clock

    func testLastRunHonorsInjectedClock() {
        let at = Date(timeIntervalSince1970: 1_000_000)
        let w = ChannelWorkflow(id: "w", name: "n", trigger: "t",
                                lastRun: at, lastRunSucceeded: true)
        let near = ChannelWorkflowsInfo.lastRun(w, now: at.addingTimeInterval(60))
        let far = ChannelWorkflowsInfo.lastRun(w, now: at.addingTimeInterval(3600 * 24 * 30))
        XCTAssertNotEqual(near, far, "the injected now must move the relative wording")
        XCTAssertEqual(ChannelWorkflowsInfo.lastRun(
            ChannelWorkflow(id: "w", name: "n", trigger: "t")), "Never run")
    }

    // MARK: - F4: hidden precedence + source observation

    func testPinnedAndFolderHiddenPrecedence() {
        let all = [Self.team("hidden-team", [Self.ch("hc1", "One")]),
                   Self.team("open-team", [Self.ch("oc-hidden", "H"), Self.ch("oc-seen", "S"),
                                            Self.ch("oc-f", "F")])]
        let prefs = demoPrefs()
        prefs.seedDemo(pinned: ["hc1", "oc-hidden", "oc-seen"], hidden: ["oc-hidden"])
        prefs.setHidden("hidden-team", true)
        // A hidden team hides its channels from Pinned; a pin keeps a
        // hidden channel visible.
        XCTAssertEqual(Self.ids(TeamsListPane.pinnedRows(all: all, prefs: prefs)),
                       ["oc-hidden", "oc-seen"])
        // Folder sections exclude hidden teams, hidden channels and
        // pins (pinned wins over folder placement).
        let rows = TeamsListPane.folderRows(all: all, folderID: "f",
                                            overrides: ["hc1": "f", "oc-hidden": "f",
                                                      "oc-seen": "f", "oc-f": "f"],
                                            prefs: prefs)
        XCTAssertEqual(Self.ids(rows), ["oc-f"])
    }

    func testChannelPrefsObservesRulesSource() {
        let rules = RulesStore(path: FileManager.default.temporaryDirectory
            .appendingPathComponent("msg-s10a-rules-\(UUID().uuidString).json").path)
        let prefs = ChannelPrefs(pins: PinnedChannelStore(accountKey: "msg-s10a", defaults: nil),
                                 rules: rules, demo: false)
        var published = 0
        let cancellable = prefs.objectWillChange.sink { _ in published += 1 }
        defer { _ = cancellable }
        // A Settings/server-side change touches the rules store, not the
        // wrapper: the wrapper must still publish.
        rules.setHidden(chatID: "chan-x", hidden: true)
        XCTAssertTrue(prefs.isHidden("chan-x"))
        XCTAssertGreaterThanOrEqual(published, 1)
    }

    // MARK: - F5: shared moderation rule

    func testModerationAccessHoldsUntilBaseline() {
        XCTAssertEqual(ManageChannelInfo.moderationAccess(isGeneral: false, canEdit: true,
                                                          baselineLoaded: false), .loading)
        XCTAssertEqual(ManageChannelInfo.moderationAccess(isGeneral: false, canEdit: true,
                                                          baselineLoaded: true), .editable)
        XCTAssertEqual(ManageChannelInfo.moderationAccess(isGeneral: true, canEdit: true,
                                                          isPrivateOrShared: false, baselineLoaded: true),
                       .denied("The General channel's moderation can't be changed (Teams allows it only on standard channels)."))
        XCTAssertEqual(ManageChannelInfo.moderationAccess(isGeneral: false, canEdit: true,
                                                          isPrivateOrShared: true, baselineLoaded: true),
                       .denied("Moderation can't be changed on private or shared channels (Teams allows it only on standard channels)."))
        XCTAssertEqual(ManageChannelInfo.moderationAccess(isGeneral: false, canEdit: false,
                                                          baselineLoaded: true),
                       .denied("Only team owners can change moderation settings."))
    }

    // MARK: - F6: tag management owner gating

    func testManageTagsRequiresOwner() async throws {
        let (app, model, nav) = GuardSupport.demoModel()
        defer { withExtendedLifetime(nav) {} }
        await app.teams.load()
        await app.teams.refreshOwnership()
        let teams = try XCTUnwrap(model.provider(.teams) as? TeamsSection)
        // Demo fixture: every team owned except Marketing.
        XCTAssertFalse(app.teams.canAdminTeam(teamID: "demo-team-mkt"))
        XCTAssertFalse(teams.perform(TeamsCommands.manageTags, arg: "demo-team-mkt", model))
        XCTAssertFalse(teams.validate(TeamsCommands.manageTags, arg: "demo-team-mkt", model).enabled)
        XCTAssertNil(teams.sheet(SheetRequest(TeamsCommands.manageTagsSheet, in: .teams,
                                              arg: "demo-team-mkt"), model))
        // Control: an owned team still resolves.
        let owned = try XCTUnwrap(app.teams.teams.first {
            app.teams.canAdminTeam(teamID: $0.teamId) && !$0.channels.isEmpty
        })
        XCTAssertTrue(teams.validate(TeamsCommands.manageTags, arg: owned.teamId, model).enabled)
        XCTAssertNotNil(teams.sheet(SheetRequest(TeamsCommands.manageTagsSheet, in: .teams,
                                                 arg: owned.teamId), model))
    }

    // MARK: - helpers

    private nonisolated static func ids(_ rows: [PinnedChannel]) -> [String] {
        rows.map(\.id)
    }
}
