// CallVideoPlanTests.swift — MEETVIDEO: the core roster payload decodes,
// tiles keep roster order with the pinned person first and unclaimed
// sources as their own tiles, subscriptions put pinned then the dominant
// speaker first under the cap, and slots stay put across changes.
import XCTest

@testable import OstMacCore

final class CallVideoPlanTests: XCTestCase {
    func testRosterTilesSubscriptionsAndStableSlots() throws {
        // `ostmac_call_roster` shape (optional MSIs omitted when unknown).
        let json = """
        {"ok":true,"call_id":"c1","updates":3,"participants":[
          {"id":"8:orgid:ann","name":"Ann Ross","audio_msi":11,"video_msi":12,"video_on":true,
           "screen_on":false,"muted":false,"is_self":false},
          {"id":"8:orgid:me","name":"Me","audio_msi":21,"video_msi":22,"video_on":true,
           "screen_on":false,"is_self":true},
          {"id":"8:orgid:bob","name":"Bob Hale","audio_msi":31,"video_on":false,"screen_on":false,
           "muted":true,"is_self":false},
          {"id":"8:orgid:cara","name":"Cara Webb","audio_msi":41,"video_msi":42,"video_on":true,
           "screen_msi":43,"screen_on":true,"is_self":false}],
         "dominant_msi":41,"dominant_id":"8:orgid:cara","log":["rosterUpdate: {}"]}
        """
        let poll = try JSONDecoder().decode(CallRosterPoll.self, from: Data(json.utf8))
        XCTAssertEqual(poll.dominantId, "8:orgid:cara")
        XCTAssertEqual(poll.participants[3].screenMsi, 43)
        XCTAssertNil(poll.participants[2].videoMsi)
        let roster = poll.participants

        // Self is never a remote tile; source 99 (no roster row) is its own tile.
        let tiles = MeetingVideoPlan.tiles(roster: roster, sources: [12, 99], pinned: nil, dominant: "8:orgid:cara")
        XCTAssertEqual(tiles.map(\.id), ["8:orgid:ann", "8:orgid:bob", "8:orgid:cara", "msi:99"])
        XCTAssertEqual(tiles.map(\.speaking), [false, false, true, false])
        XCTAssertEqual(tiles.map(\.source), [12, nil, 42, 99])
        XCTAssertEqual(tiles[1].muted, true)
        let pinned = MeetingVideoPlan.tiles(roster: roster, sources: [], pinned: "8:orgid:cara", dominant: nil)
        XCTAssertEqual(pinned.map(\.id), ["8:orgid:cara", "8:orgid:ann", "8:orgid:bob"])

        // Priority: pinned, dominant, then camera-on roster order; capped.
        XCTAssertEqual(MeetingVideoPlan.wanted(roster: roster, pinned: nil, dominant: "8:orgid:cara"), [42, 12])
        XCTAssertEqual(MeetingVideoPlan.wanted(roster: roster, pinned: "8:orgid:ann", dominant: "8:orgid:cara",
                                               cap: 1), [12])
        XCTAssertEqual(MeetingVideoPlan.wanted(roster: roster, pinned: "8:orgid:bob", dominant: nil), [12, 42])

        // Stable slots: kept sources stay; a freed slot takes a new one;
        // a hole with nothing new takes the last slot; lead goes to slot 0.
        XCTAssertEqual(MeetingVideoPlan.assignSlots(previous: [], wanted: [42, 12], lead: nil), [42, 12])
        XCTAssertEqual(MeetingVideoPlan.assignSlots(previous: [1, 2, 3], wanted: [3, 9, 1], lead: nil), [1, 9, 3])
        XCTAssertEqual(MeetingVideoPlan.assignSlots(previous: [1, 2, 3, 4], wanted: [1, 3, 4], lead: nil), [1, 4, 3])
        XCTAssertEqual(MeetingVideoPlan.assignSlots(previous: [1, 2, 3], wanted: [1, 2], lead: nil), [1, 2])
        XCTAssertEqual(MeetingVideoPlan.assignSlots(previous: [1, 2, 3], wanted: [1, 2, 3], lead: 3), [3, 2, 1])
        XCTAssertEqual(MeetingVideoPlan.assignSlots(previous: [5], wanted: [], lead: nil), [])
    }

    // MARK: - review-vid2 V8 (model behavior; synthetic polls only)

    private func v8roster(_ callID: String, _ parts: [CallRosterParticipant],
                          lobby: [CallLobbyParticipant]? = nil) -> CallRosterPoll {
        CallRosterPoll(ok: true, callId: callID, updates: 1, participants: parts,
                       dominantMsi: nil, dominantId: nil, log: [], lobby: lobby)
    }

    private func v8person(_ id: String, msi: UInt32?, videoOn: Bool = true) -> CallRosterParticipant {
        CallRosterParticipant(id: id, name: id, audioMsi: (msi ?? 0) + 100,
                              videoMsi: msi, videoOn: videoOn)
    }

    private func v8sources(_ msis: [UInt32], ageMs: UInt64 = 10) -> VideoSourcesPoll {
        VideoSourcesPoll(ok: true, sources: msis.map { .init(id: $0, frames: 5, ageMs: ageMs) })
    }

    /// V8: the cap clamps to 9; slots move only on subscribe success
    /// (commit-or-retry) while decoders run off the staged plan at once.
    @MainActor
    func testV8CapClampedAndSubscribeCommits() async {
        XCTAssertEqual(MeetingVideoModel(demo: false, cap: 99).cap, 9)
        XCTAssertEqual(MeetingVideoModel(demo: false, cap: 0).cap, 1)
        let m = MeetingVideoModel(demo: false)
        m.running = true
        m.apply(roster: v8roster("c1", [v8person("a", msi: 12), v8person("b", msi: 22)]),
                sources: v8sources([12, 22]), media: nil)
        XCTAssertEqual(m.videos.values.filter(\.running).count, 2,
                       "decoders run off the staged plan at once")
        XCTAssertTrue(m.slots.isEmpty, "slots wait for the subscribe ack")
        var waited = 0
        while m.slots != [12, 22], waited < 200 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        XCTAssertEqual(m.slots, [12, 22], "staged plan committed on success")
        m.stop()
    }

    /// V8: a source that stops flowing (ageMs past the freshness bound)
    /// stops its decoder even while still subscribed.
    @MainActor
    func testV8StaleSourceStopsDecoder() {
        let m = MeetingVideoModel(demo: false)
        m.running = true
        let a = v8person("a", msi: 12)
        m.apply(roster: v8roster("c1", [a]), sources: v8sources([12]), media: nil)
        XCTAssertEqual(m.videos.values.filter(\.running).count, 1)
        m.apply(roster: v8roster("c1", [a]), sources: v8sources([12], ageMs: 60_000), media: nil)
        XCTAssertTrue(m.videos.isEmpty, "stale subscribed source: decoder dropped")
        m.stop()
    }

    /// V8: a video-on tile whose source changed to nil stops its decoder.
    @MainActor
    func testV8NilSourceStopsDecoder() {
        let m = MeetingVideoModel(demo: false)
        m.running = true
        m.apply(roster: v8roster("c1", [v8person("a", msi: 12)]), sources: v8sources([12]), media: nil)
        XCTAssertEqual(m.videos.values.filter(\.running).count, 1)
        m.apply(roster: v8roster("c1", [v8person("a", msi: nil)]), sources: v8sources([]), media: nil)
        XCTAssertTrue(m.videos.isEmpty, "sourceless tile: decoder dropped")
        m.stop()
    }

    /// V8: live decoders are bounded by the cap, independent of how many
    /// subscriptions are out (12 cameras, 9 decode).
    @MainActor
    func testV8DecoderBoundIndependentOfSubs() {
        let m = MeetingVideoModel(demo: false)
        m.running = true
        let msis = (1 ... 12).map { UInt32($0 * 10 + 2) }
        let parts = msis.enumerated().map { e in v8person("p\(e.offset)", msi: e.element) }
        m.apply(roster: v8roster("c1", parts), sources: v8sources(msis), media: nil)
        XCTAssertEqual(m.videos.count, 9, "only the cap's worth of tiles decode")
        XCTAssertEqual(m.videos.values.filter(\.running).count, 9,
                       "decoder bound is the cap, not the subscription count")
        m.stop()
    }

    /// V8: a new call id resets the room — the lobby announces again
    /// instead of inheriting the old call's seen set.
    @MainActor
    func testV8CallChangeResetsRoom() {
        let m = MeetingVideoModel(demo: false)
        m.running = true
        var arrivals: [String] = []
        m.lobbyQueue.onArrival = { arrivals.append($0.id) }
        let waiter = [CallLobbyParticipant(id: "g", name: "test")]
        m.apply(roster: v8roster("c1", [v8person("a", msi: 12)], lobby: waiter),
                sources: v8sources([12]), media: nil)
        XCTAssertEqual(arrivals, ["g"])
        m.apply(roster: v8roster("c2", [v8person("b", msi: 22)], lobby: waiter),
                sources: v8sources([22]), media: nil)
        XCTAssertEqual(arrivals, ["g", "g"], "new call: waiter announces again")
        XCTAssertEqual(m.roster.map(\.id), ["b"])
        XCTAssertEqual(m.videos["b"]?.running, true, "new call's flowing tile decodes")
        m.stop()
    }

    /// V8: stop clears roster, pins, slots, decoders, share, and lobby.
    @MainActor
    func testV8StopResetsRoom() {
        let m = MeetingVideoModel(demo: false)
        m.running = true
        m.apply(roster: v8roster("c1", [v8person("a", msi: 12)],
                                 lobby: [CallLobbyParticipant(id: "g", name: "test")]),
                sources: v8sources([12]), media: nil)
        m.pin("a")
        XCTAssertFalse(m.roster.isEmpty)
        m.stop()
        XCTAssertTrue(m.roster.isEmpty, "stop clears the roster")
        XCTAssertTrue(m.slots.isEmpty, "stop clears the request")
        XCTAssertNil(m.pinnedID, "stop clears the pin")
        XCTAssertTrue(m.videos.isEmpty, "stop removes the decoders")
        XCTAssertNil(m.shareVideo, "stop clears the share")
        XCTAssertTrue(m.lobbyQueue.waiting.isEmpty, "stop clears the lobby")
        XCTAssertFalse(m.running)
    }

    /// msg-s4d R12: stale camera deliveries age out of the plan; the
    /// retry backs off 1s/2s/4s/8s.
    func testStaleSourcesAgeOutAndRetryBacksOff() {
        let fresh = VideoSourcesPoll.Source(id: 7, frames: 3, ageMs: 10)
        let stale = VideoSourcesPoll.Source(id: 9, frames: 3, ageMs: 60_000)
        XCTAssertEqual(MeetingVideoPlan.freshSourceIDs([fresh, stale]), [7])
        XCTAssertEqual(MeetingVideoPlan.freshSourceIDs([stale]), [])
        XCTAssertEqual(MeetingVideoPlan.freshSourceIDs([]), [])
        XCTAssertEqual(MeetingVideoPlan.retryDelay(attempt: 1), 1_000_000_000)
        XCTAssertEqual(MeetingVideoPlan.retryDelay(attempt: 2), 2_000_000_000)
        XCTAssertEqual(MeetingVideoPlan.retryDelay(attempt: 3), 4_000_000_000)
        XCTAssertEqual(MeetingVideoPlan.retryDelay(attempt: 9), 8_000_000_000)
    }

    /// CALLFIX: a remote screen share is up while the roster names a
    /// presenter (or, with no screen streams in the roster, while share
    /// frames are fresh); the share leg's queue is never a camera tile.
    @MainActor
    func testRemoteScreenShareTakesTheStageNotATile() {
        let ann = CallRosterParticipant(id: "8:orgid:ann", name: "Ann Ross", audioMsi: 11, videoMsi: 12,
                                        videoOn: true, screenMsi: 13, screenOn: false)
        let presenting = CallRosterParticipant(id: "8:orgid:ann", name: "Ann Ross", audioMsi: 11, videoMsi: 12,
                                               videoOn: true, screenMsi: 13, screenOn: true)
        let me = CallRosterParticipant(id: "8:orgid:me", name: "Me", screenMsi: 23, screenOn: true, isSelf: true)
        XCTAssertFalse(MeetingVideoPlan.shareActive(roster: [ann, me], shareAgeMs: 100),
                       "the roster says nobody else presents; own share never counts")
        XCTAssertTrue(MeetingVideoPlan.shareActive(roster: [presenting, me], shareAgeMs: nil))
        XCTAssertEqual(MeetingVideoPlan.presenter(roster: [me, presenting])?.name, "Ann Ross")
        let plain = CallRosterParticipant(id: "8:orgid:bob", name: "Bob Hale", audioMsi: 31)
        XCTAssertTrue(MeetingVideoPlan.shareActive(roster: [plain], shareAgeMs: 900), "no screen streams: frames decide")
        XCTAssertFalse(MeetingVideoPlan.shareActive(roster: [plain], shareAgeMs: MeetingVideoPlan.shareFreshMs))
        XCTAssertFalse(MeetingVideoPlan.shareActive(roster: [plain], shareAgeMs: nil))

        let m = MeetingVideoModel(demo: false)
        m.apply(roster: nil, sources: VideoSourcesPoll(ok: true, sources: [
            .init(id: 12, frames: 5, ageMs: 10), .init(id: MeetingVideoPlan.shareSource, frames: 3, ageMs: 10)]),
                media: nil)
        XCTAssertEqual(m.sources, [12], "the share queue is not a camera source")
        XCTAssertFalse(m.tiles.contains { $0.source == MeetingVideoPlan.shareSource })
        XCTAssertNil(m.shareVideo, "not started: no decoders")
    }

    /// msg-s4d R12: another call's poll resets the plan instead of
    /// mixing it in; an empty call id (older core) applies without
    /// adopting or verifying a call.
    @MainActor
    func testNewCallResetsAndEmptyIDAppliesUntracked() {
        let m = MeetingVideoModel(demo: false)
        let row = CallRosterParticipant(id: "8:orgid:ann", name: "Ann Ross",
                                        audioMsi: 11, videoMsi: 12, videoOn: false)
        let empty = CallRosterPoll(ok: true, callId: "", updates: 1, participants: [row],
                                   dominantMsi: nil, dominantId: nil, log: [], lobby: nil)
        m.apply(roster: empty, sources: nil, media: nil)
        XCTAssertEqual(m.roster.map(\.id), ["8:orgid:ann"], "older cores still apply")
        let c1 = CallRosterPoll(ok: true, callId: "c1", updates: 1, participants: [row],
                                dominantMsi: nil, dominantId: "8:orgid:ann", log: [], lobby: nil)
        m.apply(roster: c1, sources: nil, media: nil)
        m.pin("8:orgid:ann")
        XCTAssertEqual(m.pinnedID, "8:orgid:ann")
        let c2 = CallRosterPoll(ok: true, callId: "c2", updates: 1, participants: [],
                                dominantMsi: nil, dominantId: nil, log: [], lobby: nil)
        m.apply(roster: c2, sources: nil, media: nil)
        XCTAssertTrue(m.roster.isEmpty, "a new call resets the plan")
        XCTAssertNil(m.pinnedID)
    }

    /// msg-s4d R12: stale deliveries never enter the source set, so no
    /// decoder plan can bind them.
    @MainActor
    func testStaleDeliveryNeverEntersSources() {
        let m = MeetingVideoModel(demo: false)
        let row = CallRosterParticipant(id: "8:orgid:ann", name: "Ann Ross",
                                        audioMsi: 11, videoMsi: 12, videoOn: false)
        let r = CallRosterPoll(ok: true, callId: "c1", updates: 1, participants: [row],
                               dominantMsi: nil, dominantId: nil, log: [], lobby: nil)
        m.apply(roster: r, sources: VideoSourcesPoll(ok: true, sources: [
            .init(id: 12, frames: 1, ageMs: 60_000)]), media: nil)
        XCTAssertEqual(m.sources, [])
        m.apply(roster: r, sources: VideoSourcesPoll(ok: true, sources: [
            .init(id: 12, frames: 1, ageMs: 10)]), media: nil)
        XCTAssertEqual(m.sources, [12])
    }

    /// msg-s4d R12: a tile whose source leaves the active plan loses
    /// its decoder (superseded and stale decoders stop).
    @MainActor
    func testSupersededDecoderStops() {
        let m = MeetingVideoModel(demo: false)
        m.start()
        defer { m.stop() }
        let on = CallRosterParticipant(id: "8:orgid:ann", name: "Ann Ross",
                                       audioMsi: 11, videoMsi: 12, videoOn: true)
        let r = CallRosterPoll(ok: true, callId: "c1", updates: 1, participants: [on],
                               dominantMsi: nil, dominantId: nil, log: [], lobby: nil)
        m.apply(roster: r, sources: VideoSourcesPoll(ok: true, sources: [
            .init(id: 12, frames: 1, ageMs: 10)]), media: nil)
        XCTAssertNotNil(m.videos["8:orgid:ann"], "planned source decodes")
        let off = CallRosterParticipant(id: "8:orgid:ann", name: "Ann Ross",
                                        audioMsi: 11, videoMsi: 12, videoOn: false)
        let r2 = CallRosterPoll(ok: true, callId: "c1", updates: 2, participants: [off],
                                dominantMsi: nil, dominantId: nil, log: [], lobby: nil)
        m.apply(roster: r2, sources: VideoSourcesPoll(ok: true, sources: []), media: nil)
        XCTAssertNil(m.videos["8:orgid:ann"], "unplanned tile stops")
    }
}
