// CallVideo.swift — group and meeting video (MEETVIDEO): the core's call
// roster, per-source video queues and source subscriptions, the pure tile
// / subscription plan, and the model the call stage observes.
//
// Live: a 1 s off-main poll reads the roster (`ostmac_call_roster`) and
// the video sources that delivered frames (`ostmac_video_sources`); the
// plan picks which camera sources to request (pinned, then the dominant
// speaker, then camera-on people in roster order, capped) and keeps each
// source in its slot across changes; one `LiveVideoModel` per tile
// decodes that source's queue. Demo seeds a fixed roster and never
// touches the core. Diagnostics go to the unified log (category
// `call-video`), which Settings ▸ Advanced ▸ Open Logs Folder exports.
import COstMac
import Combine
import Foundation
import os

// MARK: - core payloads

/// One roster row from the core (`ostmac_call_roster`).
public struct CallRosterParticipant: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let audioMsi: UInt32?
    public let videoMsi: UInt32?
    /// The camera stream is sending (not server-muted).
    public let videoOn: Bool
    public let screenMsi: UInt32?
    public let screenOn: Bool
    public let muted: Bool?
    public let isSelf: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, muted
        case audioMsi = "audio_msi", videoMsi = "video_msi", videoOn = "video_on"
        case screenMsi = "screen_msi", screenOn = "screen_on", isSelf = "is_self"
    }

    public init(id: String, name: String, audioMsi: UInt32? = nil, videoMsi: UInt32? = nil, videoOn: Bool = false,
                screenMsi: UInt32? = nil, screenOn: Bool = false, muted: Bool? = nil, isSelf: Bool = false) {
        self.id = id
        self.name = name
        self.audioMsi = audioMsi
        self.videoMsi = videoMsi
        self.videoOn = videoOn
        self.screenMsi = screenMsi
        self.screenOn = screenOn
        self.muted = muted
        self.isSelf = isSelf
    }
}

/// `ostmac_call_roster`: the active call's roster plus drained diagnostics.
public struct CallRosterPoll: Decodable, Sendable {
    public let ok: Bool
    public let callId: String
    public let updates: Int
    public let participants: [CallRosterParticipant]
    public let dominantMsi: UInt32?
    public let dominantId: String?
    public let log: [String]
    /// Meeting lobby waiters (not in the call); nil from older cores.
    public let lobby: [CallLobbyParticipant]?

    enum CodingKeys: String, CodingKey {
        case ok, updates, participants, log, lobby
        case callId = "call_id", dominantMsi = "dominant_msi", dominantId = "dominant_id"
    }
}

/// `ostmac_video_sources`: sources (MSI, or SSRC before the mixer names
/// one) that delivered video this call.
public struct VideoSourcesPoll: Decodable, Sendable {
    public struct Source: Decodable, Sendable, Equatable {
        public let id: UInt32
        public let frames: UInt64
        public let ageMs: UInt64

        enum CodingKeys: String, CodingKey {
            case id, frames
            case ageMs = "age_ms"
        }
    }

    public let ok: Bool
    public let sources: [Source]
}

public struct VideoSubscribeResult: Decodable, Sendable {
    public let ok: Bool
    public let subscribed: [UInt32]?
}

public extension RustCore {
    /// The active call's roster (empty rows when no call is active).
    static func callRoster() throws -> CallRosterPoll {
        try call(ostmac_call_roster(), as: CallRosterPoll.self)
    }

    static func videoSources() throws -> VideoSourcesPoll {
        try call(ostmac_video_sources(), as: VideoSourcesPoll.self)
    }

    /// Requested video sources, slot order (empty = the server picks).
    @discardableResult
    static func videoSubscribe(_ msis: [UInt32]) throws -> VideoSubscribeResult {
        let json = "[" + msis.map(String.init).joined(separator: ",") + "]"
        return try json.withCheckedCString { try call(ostmac_video_subscribe($0), as: VideoSubscribeResult.self) }
    }

    /// Drain the newest access unit of one source (same contract as
    /// `videoPollIncoming`). Exact outputs: 1 = AU present (`out` adopted,
    /// freed with the reported length exactly once); 0 = none (`out` NULL,
    /// length 0); anything else throws. An allocated pointer on a
    /// non-adopted branch is released, never leaked or adopted.
    internal static func videoPollSource(_ source: UInt32) throws -> IncomingPoll {
        var out: UnsafeMutablePointer<UInt8>?
        var outLen = 0
        var dropped: Int32 = 0
        let rc = ostmac_video_poll_source_bytes(source, &out, &outLen, &dropped)
        guard rc >= 0 else { throw CoreCallError.failed("source poll failed") }
        guard rc == 1, let ptr = out, outLen > 0 else {
            // Defensive: the contract promises NULL on absence, but never
            // adopt-or-leak — release anything handed back, exactly once.
            ostmac_bytes_free(out, outLen)
            return IncomingPoll(ok: true, au: nil, dropped: Int(dropped))
        }
        let count = outLen
        let payload = Data(
            bytesNoCopy: ptr, count: count,
            deallocator: .custom({ _, _ in ostmac_bytes_free(ptr, count) }))
        guard let nals = NalFraming.decode(payload) else {
            throw CoreCallError.failed("source framing corrupt")
        }
        return IncomingPoll(ok: true, au: IncomingAu(nals: nals), dropped: Int(dropped))
    }
}

/// Call threads that are not 1:1: meeting threads and group chats (1:1
/// chat threads end in `@unq.gbl.spaces`). An empty thread is not a group.
public enum CallGroup {
    public static func isGroupThread(_ thread: String) -> Bool {
        guard !thread.isEmpty else { return false }
        return thread.hasPrefix("19:meeting_") || !thread.hasSuffix("@unq.gbl.spaces")
    }
}

/// Unified-log diagnostics for call video (no URLs, no tokens: the core
/// sanitizes its excerpts; host lines carry ids and counts only).
public enum CallVideoLog {
    static let logger = Logger(subsystem: AppIdentity.bundleID, category: "call-video")

    public static func note(_ line: String) {
        logger.notice("\(line, privacy: .public)")
    }
}

// MARK: - plan (pure)

public enum MeetingVideoPlan {
    /// Remote camera tiles with live video at once (core cap: 9).
    public static let maxVideoTiles = 9

    /// One remote tile.
    public struct Tile: Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let videoOn: Bool
        public let muted: Bool
        public let speaking: Bool
        /// The source (MSI) whose frames this tile shows.
        public let source: UInt32?
    }

    /// Tile id for a source no roster row claims.
    public static func sourceTileID(_ msi: UInt32) -> String { "msi:\(msi)" }

    /// The core's queue key for someone else's shared screen (the
    /// applicationsharing-video leg; core `SOURCE_SHARE`). Never a camera
    /// source and never subscribed.
    public static let shareSource: UInt32 = 0xFFFF_FFFD

    /// Screen share frames this recent count as a live share.
    public static let shareFreshMs: UInt64 = 10_000

    /// Camera deliveries older than this carry no live picture: the
    /// decoder plan drops them (stale age-out). Polls run every second,
    /// so a live source is far fresher than this bound.
    public static let sourceStaleMs: UInt64 = 5_000

    /// Fresh camera source ids in poll order (share leg included: the
    /// caller filters it). Pure, so tests pin the age gate.
    public static func freshSourceIDs(_ sources: [VideoSourcesPoll.Source]) -> [UInt32] {
        sources.filter { $0.ageMs < sourceStaleMs }.map(\.id)
    }

    /// Subscribe retry backoff: 1s, 2s, 4s, then 8s. Pure, pinned.
    public static func retryDelay(attempt: Int) -> UInt64 {
        let shift = min(max(0, attempt - 1), 3)
        return UInt64(1_000_000_000) << shift
    }

    /// The person presenting: the first other participant whose
    /// applicationsharing-video stream is sending.
    public static func presenter(roster: [CallRosterParticipant]) -> CallRosterParticipant? {
        roster.first { !$0.isSelf && $0.screenOn }
    }

    /// A remote screen share is up: the roster names a presenter; or,
    /// when the roster carries no screen streams at all, share frames
    /// arrived recently (`shareAgeMs`: age of the newest, nil = none).
    public static func shareActive(roster: [CallRosterParticipant], shareAgeMs: UInt64?) -> Bool {
        if presenter(roster: roster) != nil { return true }
        let rosterKnowsScreens = roster.contains { !$0.isSelf && $0.screenMsi != nil }
        guard !rosterKnowsScreens, let age = shareAgeMs else { return false }
        return age < shareFreshMs
    }

    /// Remote tiles: the pinned person first, then roster order (the
    /// signed-in user is the self view, never a remote tile). Sources
    /// that match no roster row (roster missing, or shaped differently)
    /// become their own camera-on tiles, so received video always shows.
    public static func tiles(roster: [CallRosterParticipant], sources: [UInt32], pinned: String?,
                             dominant: String?) -> [Tile] {
        var out: [Tile] = []
        var claimed = Set<UInt32>()
        for p in roster where !p.isSelf {
            if let m = p.videoMsi { claimed.insert(m) }
            if let m = p.audioMsi { claimed.insert(m) }
            out.append(Tile(id: p.id, name: p.name, videoOn: p.videoOn, muted: p.muted ?? false,
                            speaking: p.id == dominant, source: p.videoOn ? p.videoMsi : nil))
        }
        for p in roster where p.isSelf {
            if let m = p.videoMsi { claimed.insert(m) }
            if let m = p.audioMsi { claimed.insert(m) }
        }
        for m in sources where !claimed.contains(m) {
            out.append(Tile(id: sourceTileID(m), name: "Participant", videoOn: true, muted: false,
                            speaking: false, source: m))
        }
        if let pinned, let i = out.firstIndex(where: { $0.id == pinned }), i > 0 {
            out.insert(out.remove(at: i), at: 0)
        }
        return out
    }

    /// Camera sources to request, priority order: pinned, the dominant
    /// speaker, then camera-on people in roster order; capped.
    public static func wanted(roster: [CallRosterParticipant], pinned: String?, dominant: String?,
                              cap: Int = maxVideoTiles) -> [UInt32] {
        var out: [UInt32] = []
        func add(_ p: CallRosterParticipant?) {
            guard let p, !p.isSelf, p.videoOn, let m = p.videoMsi, !out.contains(m), out.count < cap else { return }
            out.append(m)
        }
        add(roster.first { $0.id == pinned })
        add(roster.first { $0.id == dominant })
        for p in roster { add(p) }
        return out
    }

    /// Slot order for `wanted`: sources already requested keep their
    /// slot (no re-request, no decoder restart); new sources fill freed
    /// slots, then append; a remaining hole takes the last slot's source
    /// (one move, never a shift of every slot). `lead` (the pinned
    /// source) takes slot 0, which the core requests at the higher
    /// resolution.
    public static func assignSlots(previous: [UInt32], wanted: [UInt32], lead: UInt32?) -> [UInt32] {
        let want = Set(wanted)
        var slots: [UInt32?] = previous.map { want.contains($0) ? $0 : nil }
        var fresh = wanted.filter { !previous.contains($0) }
        for i in slots.indices where slots[i] == nil && !fresh.isEmpty {
            slots[i] = fresh.removeFirst()
        }
        var i = 0
        while i < slots.count {
            if slots[i] == nil {
                while let last = slots.last, last == nil { slots.removeLast() }
                if i < slots.count { slots[i] = slots.removeLast() }
            }
            i += 1
        }
        var out = slots.compactMap { $0 } + fresh
        if let lead, let j = out.firstIndex(of: lead), j > 0 { out.swapAt(0, j) }
        return out
    }
}

// MARK: - model

/// Group / meeting video state for one call (main actor; the stage
/// observes it). Updates are diffed: rows, sources and decoders are
/// replaced only when they change, and a decoder outlives camera-off so
/// its tile keeps the last frame while it crossfades to the avatar.
@MainActor
public final class MeetingVideoModel: ObservableObject {
    @Published public private(set) var roster: [CallRosterParticipant] = []
    /// Camera sources that delivered frames (MSI / SSRC; never the share).
    @Published public private(set) var sources: [UInt32] = []
    @Published public private(set) var dominantID: String?
    @Published public private(set) var pinnedID: String?
    /// Decoders keyed by tile id (participant MRI, or `msi:<n>`).
    @Published public private(set) var videos: [String: LiveVideoModel] = [:]
    /// Someone else's shared screen while a share is up (live only): the
    /// stage shows it large with the people in a strip.
    @Published public private(set) var shareVideo: LiveVideoModel?
    /// Demo: someone presents (`startDemoPresentation`).
    @Published public private(set) var demoPresenting = false
    /// Age of the newest share frame (nil: none this call).
    private var shareAgeMs: UInt64?
    public let demo: Bool
    /// Internal setter for tests (production toggles via start/stop).
    public internal(set) var running = false
    /// Requested sources in slot order (live only).
    public private(set) var slots: [UInt32] = []
    /// Subscribed-but-unconfirmed plan (commit-or-retry: `slots` only
    /// moves on a successful subscribe).
    private var pendingSlots: [UInt32]?
    /// Consecutive subscribe failures (drives the retry backoff).
    private var subscribeAttempt = 0
    /// Bumped by stop/reset: stale subscribe completions and retries
    /// apply only when they still match.
    private var subscribeGen = 0
    /// Verified roster call (nil until the first verified poll): polls
    /// for another call reset the plan instead of mixing it in.
    private var activeCallID: String?
    /// Remote-camera cap, clamped to `maxVideoTiles` in init.
    /// Internal for tests.
    let cap: Int
    private var demoTurn = 0
    private var tick = 0
    private nonisolated let loopToken = LiveLoopToken()

    /// Meeting lobby (organizer admit / deny), fed by each roster poll.
    public let lobbyQueue: MeetingLobbyModel

    public init(demo: Bool, cap: Int = MeetingVideoPlan.maxVideoTiles, lobby: MeetingLobbyModel? = nil) {
        self.demo = demo
        self.cap = min(max(1, cap), MeetingVideoPlan.maxVideoTiles)
        self.lobbyQueue = lobby ?? MeetingLobbyModel()
    }

    deinit {
        _ = loopToken.next()
    }

    /// The person whose screen `shareVideo` shows (nil until the roster
    /// names one).
    public var presenter: CallRosterParticipant? { MeetingVideoPlan.presenter(roster: roster) }

    /// Remote tiles in display order.
    public var tiles: [MeetingVideoPlan.Tile] {
        MeetingVideoPlan.tiles(roster: roster, sources: sources, pinned: pinnedID, dominant: dominantID)
    }

    /// Starts the roster/source poll (live) or seeds the demo roster.
    public func start() {
        guard !running else { return }
        running = true
        if demo {
            roster = Self.demoRoster
            dominantID = Self.demoRoster.first?.id
            return
        }
        CallVideoLog.note("meeting video: start")
        let gen = loopToken.next()
        let token = loopToken
        Task.blocking(priority: .utility) { [weak self] in
            var n = 0
            while token.alive(gen) {
                let roster = try? RustCore.callRoster()
                let sources = try? RustCore.videoSources()
                let media = n % 5 == 0 ? (try? RustCore.callMedia())?.media : nil
                n += 1
                await MainActor.run { [weak self] in
                    guard let self, token.alive(gen) else { return }
                    self.apply(roster: roster, sources: sources, media: media)
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    /// Stops polling and resets the room (decoders, share, roster, pins,
    /// slots, lobby); clears the core subscription.
    public func stop() {
        _ = loopToken.next()
        subscribeGen &+= 1
        pendingSlots = nil
        subscribeAttempt = 0
        guard running else { return }
        running = false
        resetRoom()
        CallVideoLog.note("meeting video: stop")
    }

    /// Clears every per-call room state. Stop and call-ID change share
    /// it; the poll loop and `running` are untouched (callers already
    /// bumped the subscribe generation, so in-flight subscribes cannot
    /// land after this).
    private func resetRoom() {
        pendingSlots = nil
        subscribeAttempt = 0
        for v in videos.values { v.stop() }
        videos = [:]
        shareVideo?.stop()
        shareVideo = nil
        roster = []
        sources = []
        slots = []
        pinnedID = nil
        dominantID = nil
        shareAgeMs = nil
        lobbyQueue.update([])
        guard !demo else { return }
        _ = try? RustCore.videoSubscribe([])
        CallVideoLog.note("meeting video: reset")
    }

    /// Pin (spotlight) a tile, or unpin with nil.
    public func pin(_ id: String?) {
        guard pinnedID != id else { return }
        pinnedID = id
        replan()
    }

    /// Demo: the next unmuted person becomes the active speaker.
    public func advanceDemo() {
        guard demo, running else { return }
        let talkers = roster.filter { !$0.isSelf && $0.muted != true }
        guard !talkers.isEmpty else { return }
        demoTurn = (demoTurn + 1) % talkers.count
        dominantID = talkers[demoTurn].id
    }

    /// Demo: the first person presents their screen (the stage shows a
    /// demo slide with the people in the strip), everyone camera-off.
    public func startDemoPresentation() {
        guard demo, running else { return }
        roster = Self.demoRoster.enumerated().map { i, p in
            CallRosterParticipant(id: p.id, name: p.name, audioMsi: p.audioMsi, videoMsi: p.videoMsi,
                                  videoOn: false, screenMsi: i == 0 ? 13 : nil, screenOn: i == 0, muted: p.muted)
        }
        dominantID = roster.first?.id
        demoPresenting = true
    }

    /// A new call id: drop every decoder, subscription, tile, and lobby
    /// waiter so the next poll cannot mix two calls' plans (a waiter
    /// from the old call must announce again to banner anew).
    private func resetForCall(_ callID: String) {
        subscribeGen &+= 1
        resetRoom()
        activeCallID = callID
        CallVideoLog.note("meeting video: new call")
    }

    /// One poll's results (live; internal for tests).
    func apply(roster r: CallRosterPoll?, sources s: VideoSourcesPoll?, media: LiveMediaStats?) {
        tick += 1
        if let r, !demo, !r.callId.isEmpty {
            // Bind the poll to its verified call: another call's poll
            // resets the plan instead of mixing it in. An empty id is
            // an older core without call tracking: the poll applies
            // without adopting or verifying a call.
            if r.callId != activeCallID { resetForCall(r.callId) }
        }
        if let r {
            // Count only: raw core lines can carry user content, so they
            // stay out of the (public) unified log.
            if !r.log.isEmpty { CallVideoLog.note("core: lines=\(r.log.count)") }
            lobbyQueue.update(r.lobby ?? [])
            if r.participants != roster {
                roster = r.participants
                CallVideoLog.note("roster: updates=\(r.updates) " + roster.map(Self.describe).joined(separator: " "))
            }
            if r.dominantId != dominantID {
                dominantID = r.dominantId
                CallVideoLog.note("dominant: msi=\(r.dominantMsi.map(String.init) ?? "-") tile=\(Self.short(r.dominantId))")
            }
        }
        if let s {
            // The share leg's frames are the stage, never a camera tile;
            // stale camera deliveries age out of the decoder plan here.
            let ids = MeetingVideoPlan.freshSourceIDs(s.sources)
                .filter { $0 != MeetingVideoPlan.shareSource }
            if ids != sources {
                sources = ids
                CallVideoLog.note("sources: " + s.sources.map { "\($0.id)/\($0.frames)f" }.joined(separator: " "))
            }
            shareAgeMs = s.sources.first { $0.id == MeetingVideoPlan.shareSource }?.ageMs
        }
        if let m = media {
            CallVideoLog.note("media: video_sent=\(m.video_sent) video_recv=\(m.video_recv) vsr_sent=\(m.vsr_sent ?? -1)"
                + " vsr_recv=\(m.vsr_recv ?? -1) pli_recv=\(m.pli_recv ?? -1) dsh_recv=\(m.dsh_recv ?? -1)"
                + " pli_sent=\(m.pli_sent ?? -1) share_recv=\(m.share_recv ?? -1)"
                + " recv_dropped=\(m.recv_dropped) ice_video=\(m.ice_video) ice_share=\(m.ice_share ?? "-")")
        }
        if let p = pinnedID, !tiles.contains(where: { $0.id == p }) { pinnedID = nil }
        syncShare()
        replan()
    }

    /// Plans the requested sources and matches the decoders to the
    /// tiles. A plan change stages a commit-or-retry subscribe; `slots`
    /// only moves on success (see `subscribeNow`).
    private func replan() {
        guard !demo, running else { return }
        let wanted = MeetingVideoPlan.wanted(roster: roster, pinned: pinnedID, dominant: dominantID, cap: cap)
        let lead = pinnedID.flatMap { id in roster.first { $0.id == id && $0.videoOn }?.videoMsi }
        let next = MeetingVideoPlan.assignSlots(previous: slots, wanted: wanted, lead: lead)
        if next != slots, next != pendingSlots {
            pendingSlots = next
            subscribeAttempt = 0
            subscribeNow(gen: subscribeGen)
        }
        syncDecoders()
    }

    /// Commit-or-retry subscribe, off the main actor: the contended
    /// core call runs on a worker, and `slots` only moves on success.
    /// A failure retries with backoff; a newer plan, stop or reset
    /// (generation) supersedes the attempt.
    private func subscribeNow(gen: Int) {
        guard let next = pendingSlots else { return }
        Task {
            let result = await Task.blocking { Result { try RustCore.videoSubscribe(next) } }.value
            await MainActor.run { [weak self] in
                guard let self, gen == self.subscribeGen, self.running, !self.demo else { return }
                guard self.pendingSlots == next else { return }
                switch result {
                case .success:
                    self.slots = next
                    self.pendingSlots = nil
                    self.subscribeAttempt = 0
                    CallVideoLog.note("subscribe: [" + next.map(String.init).joined(separator: ",") + "]")
                    self.syncDecoders()
                case .failure:
                    self.subscribeAttempt += 1
                    CallVideoLog.note("subscribe failed, retrying")
                    let delay = MeetingVideoPlan.retryDelay(attempt: self.subscribeAttempt)
                    Task {
                        try? await Task.sleep(nanoseconds: delay)
                        await MainActor.run { [weak self] in
                            guard let self, gen == self.subscribeGen, self.running,
                                  self.pendingSlots == next else { return }
                            self.subscribeNow(gen: gen)
                        }
                    }
                }
            }
        }
    }

    /// Starts the share decoder when a remote share comes up and stops it
    /// when the share ends (the stage returns to the grid).
    private func syncShare() {
        guard !demo, running else { return }
        let active = MeetingVideoPlan.shareActive(roster: roster, shareAgeMs: shareAgeMs)
        if active, let v = shareVideo {
            v.start() // idempotent; resumes after a model restart
        } else if active {
            let v = LiveVideoModel(source: MeetingVideoPlan.shareSource)
            v.start()
            shareVideo = v
            CallVideoLog.note("share: start presenter=\(Self.short(presenter?.id))")
        } else if let v = shareVideo {
            v.stop()
            shareVideo = nil
            CallVideoLog.note("share: end")
        }
    }

    /// Matches decoders to tiles. A decoder outside the active-source
    /// plan is superseded (plan moved on) or stale (aged out) and stops.
    /// review-vid2 (V8): a planned source that is not freshly flowing
    /// still runs no decoder — decoders follow flow, not subscriptions —
    /// and at most `cap` run at once, in tile priority order.
    private func syncDecoders() {
        // The explicit active-source plan: confirmed subscriptions, the
        // in-flight request, and fresh deliveries. A decoder outside it
        // is superseded (plan moved on) or stale (aged out) and stops.
        let planned = Set(slots).union(pendingSlots ?? []).union(sources)
        let current = tiles
        let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        var next = videos
        var changed = false
        var drop: [String] = []
        var budget = cap
        for t in current {
            // Flow gate (V8): `sources` holds only fresh deliveries, so a
            // subscribed-but-silent source runs no decoder; the budget
            // bounds live decoding independently of subscriptions.
            var runnable = false
            if t.videoOn, let src = t.source, planned.contains(src), sources.contains(src), budget > 0 {
                runnable = true
                budget -= 1
            }
            if runnable {
                if let v = next[t.id], v.source == t.source {
                    v.start() // idempotent; resumes after camera-off
                    continue
                }
                next[t.id]?.stop()
                let v = LiveVideoModel(source: t.source)
                v.start()
                next[t.id] = v
                changed = true
            } else if let v = next[t.id] {
                v.stop()
                drop.append(t.id)
            }
        }
        for (id, v) in next where byID[id] == nil {
            v.stop()
            drop.append(id)
        }
        for id in drop where next[id] != nil {
            next[id] = nil
            changed = true
        }
        for (id, v) in next where byID[id]?.videoOn == false {
            v.stop() // keeps its last frame for the crossfade
        }
        if changed { videos = next }
    }

    private static func short(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "-" }
        return "…" + id.suffix(6)
    }

    private static func describe(_ p: CallRosterParticipant) -> String {
        "\(short(p.id))\(p.isSelf ? "(self)" : "")[a=\(p.audioMsi.map(String.init) ?? "-")"
            + " v=\(p.videoMsi.map(String.init) ?? "-")\(p.videoOn ? "+" : "")"
            + " s=\(p.screenMsi.map(String.init) ?? "-")\(p.screenOn ? "+" : "")"
            + " m=\(p.muted.map { $0 ? "1" : "0" } ?? "-")]"
    }

    /// Demo meeting: fixed people, some cameras on (never the network).
    public static let demoRoster: [CallRosterParticipant] = [
        CallRosterParticipant(id: "8:orgid:ava", name: "Ava Lindqvist", audioMsi: 11, videoMsi: 12, videoOn: true,
                              muted: false),
        CallRosterParticipant(id: "8:orgid:hannah", name: "Hannah Clarke", audioMsi: 21, videoMsi: 22, videoOn: true,
                              muted: true),
        CallRosterParticipant(id: "8:orgid:tom", name: "Tom Becker", audioMsi: 31, videoMsi: 32, videoOn: false,
                              muted: false),
        CallRosterParticipant(id: "8:orgid:megan", name: "Megan Harper", audioMsi: 41, videoMsi: 42, videoOn: true,
                              muted: false),
        CallRosterParticipant(id: "8:orgid:oliver", name: "Oliver Grant", audioMsi: 51, videoMsi: 52,
                              videoOn: false, muted: true),
    ]
}
