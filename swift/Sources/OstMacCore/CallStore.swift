// CallStore.swift — P4 split: verbatim move from CallView.swift.
// Signaling-only call slot + UX phase machine (see CallCenter.swift).
import Combine
import Foundation

@MainActor
public final class CallStore: ObservableObject {
    @Published public private(set) var call: CallInfo?
    @Published public private(set) var busy = false
    @Published public private(set) var error: String?
    @Published public private(set) var lastAction = ""
    @Published public private(set) var media: LiveMediaStats?
    /// UX phase (CallCenter machine). Reduced from feed events and
    /// slot reconciliation — never set from the view layer directly.
    @Published public private(set) var phase: CallPhase = .idle
    /// Call ids the user dismissed (or the timeout retired). The banner
    /// stays hidden for these while the slot still shows them; the set
    /// resets when a new call id arrives.
    @Published public private(set) var dismissedIDs: Set<String> = []
    // -- in-call controls (om-call-ux; the InCallView window binds these)
    @Published public private(set) var muted = false
    @Published public private(set) var cameraOn = false
    /// Server-side capture legs (meetrecord): adopted from the core slot
    /// (`call?.recState/trxState`); the Record/Transcribe controls flip
    /// these through the core, demo flips them locally.
    @Published public private(set) var recording = false
    @Published public private(set) var transcribing = false
    /// Selected speaker route (nil = system default). Persisted under
    /// the A/V panel's key so both surfaces agree.
    @Published public private(set) var speaker: String?
    @Published public private(set) var speakerDevices: [String] = []
    @Published public private(set) var speakersLoaded = false
    @Published public private(set) var controlsError: String?
    /// The incoming call last accepted as a video call (Accept with
    /// Video): the incoming-call host starts a video session for it.
    public private(set) var videoAcceptedCallID: String?
    // -- session counters (Diagnostics only — never in the banner)
    @Published public private(set) var rings = 0
    @Published public private(set) var accepts = 0
    @Published public private(set) var declines = 0
    @Published public private(set) var dismissals = 0
    @Published public private(set) var timeouts = 0
    /// Camera hardware hook, installed by the in-call window (which owns
    /// the AVCapture session). Nil in tests/headless — the toggle still
    /// flips state so it stays exercisable without hardware.
    public var cameraHook: ((Bool) -> Void)?
    /// gap-g3: ring loop, installed by the app (live only). Nil =
    /// silent: headless/tests/demo never make noise.
    public var ringer: (any CallRinging)?
    /// gap-g3: fired once per incoming ring (the app posts the system
    /// banner here). Fires again only for a new call id or a re-ring
    /// after recall — never twice for one ring.
    public var onIncomingRing: ((CallInfo) -> Void)?
    /// gap-g3: fired once when a posted ring ends (answered, declined,
    /// dismissed, timed out — the app withdraws the banner here).
    public var onRingEnded: ((String) -> Void)?
    /// Call id the hooks/ringer currently serve (nil = no live ring).
    private var rungCallID: String?
    private var cancellables = Set<AnyCancellable>()
    private var generation = 0
    /// Speaker-reroute serial: concurrent `setSpeaker` completions drop
    /// unless they are still the newest request.
    private var speakerGen = 0
    private var mediaPolling = false
    /// Slot id the local sets below were recorded against. All three
    /// reset when the slot id changes (track(_:)).
    private var trackedID: String?
    /// Terminal call ids cleared via clearEnded (stay idle locally
    /// until a new call id arrives).
    private var retiredIDs: Set<String> = []
    /// Incoming ring ids already counted (rings counts each ring once).
    private var countedRingIDs: Set<String> = []
    /// Main-actor timer, but deinit is nonisolated: unchecked access is
    /// safe (scheduled/invalidated on the main thread only).
    private nonisolated(unsafe) var timeoutTimer: Timer?
    /// Armed timeout identity (V1): re-arming the same call/deadline is
    /// a no-op — polls must not postpone expiration.
    private var timeoutCallID: String?
    private var timeoutDeadline: TimeInterval = 0
    /// First-observed time of the live ring id (V1): undated rings
    /// (startedAt == 0) expire relative to this, not never.
    private var observedRingSince: (id: String, at: TimeInterval)?
    /// Event-adopted invite id with no slot yet (V2): terminal events
    /// for other ids must not move the machine.
    private var pendingInviteID: String?
    /// Feed-beats-read grace (V2): an invite reduced from an event keeps
    /// the phase until the slot lands or this passes.
    private var inviteGraceUntil: TimeInterval = 0
    /// Serialized command chain (V3): accept/place/end FFIs run one at
    /// a time in call order instead of racing each other.
    private var commandTask: Task<Void, Never>?
    /// Owned media-loop task (V3): cancelling supersedes the loop — no
    /// off-main generation/flag reads.
    private var mediaTask: Task<Void, Never>?
    private let demo: Bool
    /// Injected slot read (perf guards count/coalesce; default hits core).
    public var statusFetcher: @Sendable () throws -> CallInfo? = {
        try RustCore.callStatus().call
    }
    /// Injected media read (default hits core).
    public var mediaFetcher: @Sendable () throws -> LiveMediaStats? = {
        try RustCore.callMedia().media
    }
    /// Refresh coalescing: one in-flight re-read; overlapping
    /// ticks/ingests set the queued flag and drain once.
    private var refreshInflight = false
    private var refreshQueued = false
    /// Slot-write epoch (msg-s4a): bumped by every command completion.
    /// A refresh that started its read before a completion landed holds a
    /// pre-command snapshot — it is discarded in favor of one fresh read,
    /// so a stale slot never overwrites a newer command result.
    private var slotEpoch = 0
    /// In-Call/A-V window open (set by those views' appear/disappear).
    /// The 1s media loop runs only while a media surface is up (the
    /// banner's stats line or one of these windows) — never headless.
    public var callWindowOpen = false {
        didSet { if oldValue != callWindowOpen { syncMediaPoll() } }
    }

    /// Media loop state (perf guards).
    public var isMediaPolling: Bool { mediaPolling }

    /// Refresh in flight (perf guards: cleared after reconcile lands).
    public var isRefreshInflight: Bool { refreshInflight }

    public init(demo: Bool = false) {
        self.demo = demo
        // Demo never reads the real device route (core-b leak sweep).
        self.speaker = demo ? nil : AvPanelModel.defaults.string(forKey: AvPanelModel.speakerKey)
        // gap-g3: every phase/call change re-decides the ring (answer,
        // decline, dismiss, timeout, recall, and the feed-beats-read
        // gap where ingest sets inviting before the slot lands — the
        // $call arm catches that one). The delivered pair drives the
        // decision (NEVER a self re-read: @Published emits in willSet,
        // so self.phase/self.call inside a sink still hold the OLD
        // values). syncRing writes no @Published state — no recursion.
        Publishers.CombineLatest($phase, $call)
            .sink { [weak self] phase, call in
                self?.syncRing(phase: phase, call: call)
            }
            .store(in: &cancellables)
    }

    deinit { timeoutTimer?.invalidate() }

    public var isDemo: Bool { demo }

    /// True when the banner should show (live phase, non-dismissed call).
    public var bannerVisible: Bool {
        CallRingPolicy.bannerVisible(
            phase: phase, call: call, dismissedIDs: dismissedIDs)
    }

    /// Feed hook: a call event landed — reduce the machine, then re-read
    /// the slot. The optimistic reduction keeps the banner responsive;
    /// reconciliation with the parked slot is the authority.
    public func ingest(_ event: CallEvent) {
        lastAction = "event:\(event.kind)"
        if let ev = CallPhaseMapper.event(for: event) {
            if ev == .remoteEnd || ev == .rejected {
                // V2: a stale terminal for another call never moves the
                // machine (or the meeting — see AppState.handleCall).
                let current = call?.id ?? pendingInviteID
                if !event.callID.isEmpty, let cur = current, event.callID != cur {
                    refresh()
                    return
                }
                pendingInviteID = nil
            } else if ev == .invitation, call == nil {
                // The feed beats the read: remember the invite until the
                // slot lands so reconcile(nil) can tell grace from loss.
                pendingInviteID = event.callID.isEmpty ? nil : event.callID
                inviteGraceUntil =
                    Date().timeIntervalSince1970 + CallRingPolicy.inviteGraceSecs
            }
            phase = CallPhaseReducer.next(phase, ev)
        }
        refresh()
    }

    /// Re-read the slot. Single in-flight: overlapping ticks/ingests
    /// collapse — the first runs, the rest set the queued flag, one
    /// drain re-read follows (never N parallel FFIs).
    public func refresh() {
        if demo { return } // demo state is seeded, never re-read
        if refreshInflight {
            refreshQueued = true
            return
        }
        refreshInflight = true
        let fetch = statusFetcher
        let epoch = slotEpoch
        Task { [weak self] in
            let fetched: CallInfo?
            var failed = false
            do {
                fetched = try await Task.blocking { try fetch() }.value
            } catch {
                fetched = nil
                failed = true
            }
            guard let self else { return }
            self.refreshInflight = false
            if !failed, epoch != self.slotEpoch {
                // A command completion landed mid-read: this snapshot
                // predates it. Drop it and take one fresh read at the
                // new epoch (queued coalescing folds into that read).
                self.refreshQueued = false
                self.refresh()
                return
            }
            // V2: a failed observation preserves state — it never
            // reconciles nil (that would clear the slot, mute/ring
            // history and recording indicators).
            if !failed { self.reconcile(fetched) }
            if self.refreshQueued {
                self.refreshQueued = false
                self.refresh()
            }
        }
    }

    /// Adopt a freshly read slot: reset per-call sets on id change,
    /// honor dismiss/retire for the current id, else adopt the mapped
    /// phase (counting each incoming ring once, arming the timeout).
    private func reconcile(_ slot: CallInfo?) {
        resetMuteIfCallEnded(previous: call, slot: slot)
        track(slot?.id)
        guard let slot else {
            // V2: authoritative nil (the slot really is empty) — failed
            // reads never reach here. An event-adopted invite survives
            // the short feed-beats-read grace; a vanished live slot is
            // terminal truth, never a silent return to idle.
            cancelTimeout()
            let hadCall = call != nil
            if hadCall { call = nil }
            adoptRecordingLegs(nil)
            if phase == .ended {
                phase = .idle
                pendingInviteID = nil
            } else if phase == .inviting || phase == .active {
                if phase == .inviting, !hadCall,
                    Date().timeIntervalSince1970 < inviteGraceUntil
                {
                    // The feed beat the read — keep inviting; the next
                    // refresh adopts the slot.
                } else {
                    phase = .ended
                    pendingInviteID = nil
                }
            } else {
                pendingInviteID = nil
            }
            syncMediaPoll()
            return
        }
        pendingInviteID = nil
        if retiredIDs.contains(slot.id) {
            // Cleared locally: stay idle until a new call id arrives.
            call = nil
            adoptRecordingLegs(nil)
            phase = .idle
            cancelTimeout()
            syncMediaPoll()
            return
        }
        if call != slot { call = slot }
        adoptRecordingLegs(slot)
        if dismissedIDs.contains(slot.id) {
            // Hidden by dismiss/timeout: presentation only — the banner
            // stays down for this id. A subsequently connected slot still
            // becomes active locally (msg-s4a: dismissal ends the banner,
            // not the call); anything else keeps its local terminal state
            // so a missed call / failed placement stands for clearEnded.
            if slot.state == "ended" || slot.state == "failed" {
                phase = .ended
            } else if slot.state == "connected", phase != .active {
                phase = .active
            }
            cancelTimeout()
            syncMediaPoll()
            return
        }
        let mapped = CallPhaseMapper.phase(for: slot)
        if mapped == .inviting, slot.dir == "in", !countedRingIDs.contains(slot.id) {
            countedRingIDs.insert(slot.id)
            rings += 1
        }
        // Adopt the phase before arming: an already-overdue ring expires
        // inside armTimeout, which requires the inviting phase to act.
        if phase != mapped { phase = mapped }
        if mapped == .inviting { armTimeout(for: slot) } else { cancelTimeout() }
        syncMediaPoll()
    }

    /// Adopt the server-side capture legs from the slot (meetrecord).
    /// A call with no faces reads back idle — never a stuck indicator.
    private func adoptRecordingLegs(_ slot: CallInfo?) {
        let rec = slot?.isRecording == true
        let trx = slot?.isTranscribing == true
        if recording != rec { recording = rec }
        if transcribing != trx { transcribing = trx }
    }

    /// Mirror of core `reset_call_mute`: an active call that ends/fails
    /// (or vanishes) clears the mic mute, so the next call starts
    /// unmuted. A toggle made between calls (no active call) is kept.
    private func resetMuteIfCallEnded(previous: CallInfo?, slot: CallInfo?) {
        guard muted, let previous, previous.isActive else { return }
        if slot?.id != previous.id || slot?.isActive != true { muted = false }
    }

    /// Duration origin for the live call: core `connected_at` (nil while
    /// placing/ringing or when no call). Count call duration from this,
    /// not from `startedAt` (ring/placement) or a UI-observed connect.
    public var connectedSince: Date? { call?.connectedDate }

    /// Reset per-call local sets when the slot id changes. A new slot id
    /// is a new call: nothing recorded against the old one (dismissals,
    /// retirements, ring counts, and the video-accepted id) carries over.
    private func track(_ id: String?) {
        if trackedID != id {
            trackedID = id
            dismissedIDs.removeAll()
            retiredIDs.removeAll()
            countedRingIDs.removeAll()
            videoAcceptedCallID = nil
        }
    }

    // MARK: - Never-trap paths (dismiss + ring timeout)

    /// Hide the banner for the current call. The call keeps its server
    /// state (a ring keeps ringing — answer it from Diagnostics); only
    /// the banner goes away. Recall() brings it back.
    public func dismiss() {
        guard let c = call, phase == .inviting || phase == .active else { return }
        dismissedIDs.insert(c.id)
        dismissals += 1
        lastAction = "dismiss"
        phase = CallPhaseReducer.next(phase, .dismissed)
        cancelTimeout()
        syncMediaPoll() // banner surface gone (window may keep the loop)
    }

    /// Re-show a dismissed banner (Diagnostics escape hatch).
    /// Re-adopts the live slot phase (a dismissed ring invites again).
    public func recall() {
        guard let c = call, dismissedIDs.contains(c.id), c.isActive else { return }
        dismissedIDs.remove(c.id)
        lastAction = "recall"
        phase = CallPhaseMapper.phase(for: c)
        if phase == .inviting { armTimeout(for: c) }
        syncMediaPoll() // banner surface back (restarts a live loop)
    }

    /// Retire a ringing banner whose time is up (missed call) or an
    /// outgoing placement that never connected (failed placement).
    /// Called by the armed timer and directly by tests with a synthetic
    /// clock. Inbound and outbound use distinct budgets (msg-s4a).
    public func checkTimeout(now: TimeInterval, expectedID: String? = nil) {
        guard phase == .inviting, let c = call, !dismissedIDs.contains(c.id) else { return }
        // V1: the callback carries the armed call id — a stale timer for
        // a superseded ring can never retire the current one.
        if let expectedID, expectedID != c.id { return }
        guard now >= ringDeadline(for: c, now: now) else { return }
        dismissedIDs.insert(c.id)
        phase = CallPhaseReducer.next(phase, .timedOut)
        if c.dir == "in" {
            timeouts += 1
            lastAction = "timeout"
        } else {
            // No missed call to count — the placement failed. Surface it
            // so the UI reports failure instead of ringing forever.
            if error == nil { error = "Couldn't place the call" }
            lastAction = "place-timeout"
        }
        cancelTimeout()
    }

    /// Clear a terminal call record back to idle (Diagnostics button).
    /// The slot's ended record stays server-side; locally we retire the
    /// id so refresh() stops re-adopting it. Refuses live slots (a
    /// dismissed ring is ended locally but still ringing — end it,
    /// don't clear it).
    public func clearEnded() {
        guard phase == .ended else { return }
        if let c = call, c.isActive { return }
        if let c = call {
            retiredIDs.insert(c.id)
            dismissedIDs.remove(c.id)
        }
        call = nil
        phase = .idle
        lastAction = "clear"
        cancelTimeout()
        syncMediaPoll()
    }

    /// V1: arm once per call/deadline, with the REMAINING duration — a
    /// poll that re-adopts an unchanged ring must not postpone expiry.
    /// An already-overdue ring expires now instead of scheduling.
    private func armTimeout(for slot: CallInfo) {
        let now = Date().timeIntervalSince1970
        if slot.startedAt == 0, observedRingSince?.id != slot.id {
            observedRingSince = (slot.id, now)
        }
        let deadline = ringDeadline(for: slot, now: now)
        if timeoutCallID == slot.id, timeoutDeadline == deadline { return }
        timeoutCallID = slot.id
        timeoutDeadline = deadline
        let remaining = deadline - now
        if remaining <= 0 {
            checkTimeout(now: now, expectedID: slot.id)
            return
        }
        timeoutTimer?.invalidate()
        timeoutTimer = Timer.scheduledTimer(
            withTimeInterval: remaining, repeats: false
        ) { [weak self, id = slot.id] _ in
            self?.checkTimeout(now: Date().timeIntervalSince1970, expectedID: id)
        }
    }

    /// V1: expiry origin for a ring — dated rings use startedAt, undated
    /// rings the first-observed time. Incoming rings use the missed-call
    /// budget; outgoing placements the shorter place budget (msg-s4a).
    private func ringDeadline(for slot: CallInfo, now: TimeInterval) -> TimeInterval {
        let observed = observedRingSince?.id == slot.id ? observedRingSince!.at : now
        let timeout = slot.dir == "in"
            ? CallRingPolicy.timeoutSecs : CallRingPolicy.outgoingTimeoutSecs
        return CallRingPolicy.deadline(
            startedAt: slot.startedAt, observedAt: observed, timeout: timeout)
    }

    private func cancelTimeout() {
        timeoutTimer?.invalidate()
        timeoutTimer = nil
        timeoutCallID = nil
    }

    /// gap-g3: ring follows the phase machine — an incoming inviting
    /// phase rings (banner hook + ringer loop), anything else silences.
    /// Outgoing legs never ring locally; a dismissed ring stays silent
    /// until recall re-rings it. Answer and the ring-timeout path both
    /// leave inviting, so both stop the ring by construction.
    private func syncRing(phase: CallPhase, call: CallInfo?) {
        if phase == .inviting, let c = call,
           c.dir == "in", !dismissedIDs.contains(c.id)
        {
            ringer?.start()
            if rungCallID != c.id {
                // A second ring superseding the first ends the old one
                // (its banner withdraws; the loop keeps ringing for B).
                if let old = rungCallID { onRingEnded?(old) }
                rungCallID = c.id
                onIncomingRing?(c)
            }
            return
        }
        ringer?.stop()
        if let rung = rungCallID {
            rungCallID = nil
            onRingEnded?(rung)
        }
    }

    // MARK: - In-call controls

    /// Mute/unmute the live-call mic (stored when idle and applied to the
    /// next call; core clears it when an active call ends — per call).
    /// Mute FFIs serialize in call order behind `muteTask`, so a rapid
    /// off→on can never land as a stale mute after the unmute.
    public func setMuted(_ on: Bool) {
        if demo {
            muted = on
            lastAction = on ? "demo:mute" : "demo:unmute"
            return
        }
        let prior = muteTask
        muteTask = Task { [weak self, on] in
            _ = await prior?.value
            _ = await self?.applyMuteFFI(on: on)
            return true
        }
    }

    /// Injected mute FFI (default hits core; tests inject a fake).
    public var mutePerformer: @Sendable (Bool) throws -> MuteResult = { on in
        try RustCore.callMute(muted: on)
    }

    /// Owned mute-task chain: each mute awaits the previous mute's full
    /// completion (FFI + published state) before running its own, so the
    /// newest request always wins. Serialization only — never the slot.
    private var muteTask: Task<Bool, Never>?

    /// Apply one mic-mute change and confirm the core echo, serialized
    /// against other mutes. Returns true only when the core confirms the
    /// requested state — callers that must not send live audio (pre-join
    /// mic-off) await this BEFORE dialing and abort on false. Never throws.
    public func confirmMute(_ on: Bool) async -> Bool {
        if demo {
            muted = on
            lastAction = on ? "demo:mute" : "demo:unmute"
            return true
        }
        // Adopt the tail before awaiting: a later mute queues behind our
        // whole FFI, not just behind this wait.
        let prior = muteTask
        let mine: Task<Bool, Never> = Task { [weak self, on] in
            _ = await prior?.value
            guard let self else { return false }
            return await self.applyMuteFFI(on: on)
        }
        muteTask = mine
        return await mine.value
    }

    /// One mute FFI plus echo verification. Only runs serialized behind
    /// `muteTask` (via `setMuted`/`confirmMute`), never directly.
    private func applyMuteFFI(on: Bool) async -> Bool {
        do {
            let performer = mutePerformer
            let r = try await Task.blocking { try performer(on) }.value
            guard r.muted == on else {
                controlsError = "Mute not confirmed by core"
                return false
            }
            muted = on
            controlsError = nil
            return true
        } catch {
            controlsError = "Mute failed: \(error)"
            return false
        }
    }

    /// Start/stop the server-side recording leg (meetrecord): the full
    /// flow (recorder bot + transcription + recording). Stopping ends
    /// both legs. The core is the authority — success re-reads the slot.
    /// `forCallID` binds the tap to the exact call the button rendered
    /// for: a different (or ended) call at dispatch refuses instead of
    /// driving the wrong call's legs.
    public func setRecording(_ on: Bool, forCallID expectedID: String? = nil) {
        setCaptureLeg(recording: on, transcribing: on ? true : nil, forCallID: expectedID)
    }

    /// Start/stop the server-side transcription leg only (meetrecord).
    /// Starting while recording runs adds transcription to the live
    /// session; stopping leaves a running recording untouched.
    /// `forCallID` binds the tap like `setRecording(_:forCallID:)`.
    public func setTranscribing(_ on: Bool, forCallID expectedID: String? = nil) {
        setCaptureLeg(recording: nil, transcribing: on, forCallID: expectedID)
    }

    /// The capture refusal for `call` against the expected call id.
    /// Nil = the legs may run. Pure so guard tests pin it.
    nonisolated static func captureRefusal(
        call: CallInfo?, expectedID: String?
    ) -> String? {
        guard let call, call.isActive, call.state == "connected" else {
            return "Recording needs a connected call"
        }
        guard expectedID.map({ $0 == call.id }) ?? true else {
            return "That call already ended — rejoin to control recording"
        }
        return nil
    }

    /// Injected capture FFIs (default hits core; tests inject fakes).
    /// The Bool is transcriptionOnly, mirroring the core's record legs.
    public var captureStartPerformer: @Sendable (Bool) throws -> Void = { transcriptionOnly in
        if transcriptionOnly { try RustCore.callRecordStart(transcriptionOnly: true) }
        else { try RustCore.callRecordStart() }
    }
    public var captureStopPerformer: @Sendable (Bool) throws -> Void = { transcriptionOnly in
        if transcriptionOnly { try RustCore.callRecordStop(transcriptionOnly: true) }
        else { try RustCore.callRecordStop() }
    }

    /// Serialized capture chain: each leg change runs only after the
    /// prior one lands, so rapid toggles can never run concurrent
    /// start/stop FFIs for the same leg (the newest request still wins
    /// — it runs last, against the then-current slot).
    private var captureTask: Task<Void, Never>?

    /// One capture-leg change through the core. A nil leg is untouched
    /// (record-stop passes recording:false + transcribing:false; the bare
    /// transcription toggle passes transcribing only).
    private func setCaptureLeg(recording rec: Bool?, transcribing trx: Bool?, forCallID expectedID: String? = nil) {
        if demo {
            if let rec { recording = rec }
            if let trx { transcribing = trx }
            // Record always carries transcription (the full flow starts it).
            if rec == true { transcribing = true }
            if rec == false { transcribing = trx ?? false }
            lastAction = "demo:capture"
            return
        }
        guard Self.captureRefusal(call: call, expectedID: expectedID) == nil else {
            controlsError = Self.captureRefusal(call: call, expectedID: expectedID)
            return
        }
        let prior = captureTask
        captureTask = Task { [weak self, rec, trx, expectedID] in
            await prior?.value
            await self?.runCaptureLeg(recording: rec, transcribing: trx, forCallID: expectedID)
        }
    }

    /// One serialized capture-leg change, on the main actor: rechecks
    /// the refusal against the then-current slot (a prior leg in the
    /// chain may have changed it) before running the FFI.
    private func runCaptureLeg(recording rec: Bool?, transcribing trx: Bool?, forCallID expectedID: String?) async {
        guard Self.captureRefusal(call: call, expectedID: expectedID) == nil else {
            controlsError = Self.captureRefusal(call: call, expectedID: expectedID)
            return
        }
        do {
            let start = captureStartPerformer
            let stop = captureStopPerformer
            if let rec {
                if rec {
                    _ = try await Task.blocking { try start(false) }.value
                } else {
                    _ = try await Task.blocking { try stop(false) }.value
                }
            } else if let trx = trx {
                _ = try await Task.blocking { try (trx ? start(true) : stop(true)) }.value
            }
            controlsError = nil
            refresh()
        } catch {
            controlsError = "Capture failed: \(error)"
        }
    }

    /// Records an external capture/camera failure on the shared error
    /// channel (surfaced on the invoking stage). Main actor.
    public func noteCameraFailure(_ detail: String) {
        controlsError = detail
    }

    /// Camera on/off. Flips state always; the in-call window's hook
    /// starts/stops capture (nil headless — the toggle still works).
    public func setCameraOn(_ on: Bool) {
        cameraOn = on
        lastAction = on ? "camera-on" : "camera-off"
        cameraHook?(on)
    }

    /// Select the speaker route (nil = system default). Adopted and
    /// persisted under the shared A/V key only once the core confirms —
    /// a failed reroute must not display or store an unadopted route.
    public func setSpeaker(_ name: String?) {
        if demo {
            speaker = name
            return // never persists the real route
        }
        // Concurrent reroutes serialize on this generation: a superseded
        // completion drops instead of showing a stale route as active.
        speakerGen += 1
        let gen = speakerGen
        Task { [name] in
            do {
                _ = try await Task.blocking { try RustCore.callSpeaker(name: name) }.value
                guard gen == self.speakerGen else { return }
                self.speaker = name
                AvPanelModel.defaults.set(name, forKey: AvPanelModel.speakerKey)
                self.controlsError = nil
            } catch {
                guard gen == self.speakerGen else { return }
                self.controlsError = "Speaker select failed: \(error)"
            }
        }
    }

    /// Reload output devices (always completes; empty list headless).
    public func refreshSpeakers() {
        if demo {
            speakerDevices = ["Demo Speaker"]
            speakersLoaded = true
            return
        }
        Task {
            do {
                let d = try await Task.blocking { try RustCore.audioDevices() }.value
                await MainActor.run {
                    self.speakerDevices = d.outputs
                    self.speakersLoaded = true
                    // The unset speaker stays nil ("System Default"): the
                    // OS default is followed live instead of freezing the
                    // current device's name.
                    self.controlsError = nil
                }
            } catch {
                await MainActor.run {
                    self.speakerDevices = []
                    self.speakersLoaded = true
                    self.controlsError = "Speaker list unavailable: \(error)"
                }
            }
        }
    }

    public func dismissControlsError() { controlsError = nil }

    /// True while a live call is up AND a media surface reads it (the
    /// banner's stats line or the In-Call/A-V window).
    private var mediaWanted: Bool {
        guard call?.liveMedia == true, call?.isActive == true else { return false }
        return bannerVisible || callWindowOpen
    }

    /// Run the 1s media-stats loop exactly while a live call is up AND
    /// a media surface is visible. Stopping for a lost surface keeps
    /// the last stats (repopulated ≤1s after return); stopping for a
    /// dead call clears them.
    /// V3: one owned cancellable task — cancelling supersedes the loop,
    /// so no state is ever read off-main and only @Sendable FFI work
    /// leaves the actor.
    private func syncMediaPoll() {
        if demo { return } // demo never touches core (no stats line)
        let want = mediaWanted
        if want, mediaTask == nil {
            mediaPolling = true
            let fetch = mediaFetcher
            mediaTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled, let self else { break }
                    do {
                        let m = try await Task.blocking { try fetch() }.value
                        self.media = m
                    } catch {
                        // Transient; next tick retries.
                    }
                }
            }
        } else if !want, let running = mediaTask {
            mediaTask = nil
            running.cancel()
            mediaPolling = false
            if !(call?.liveMedia == true && (call?.isActive ?? false)) {
                media = nil
            }
        }
    }

    /// Seed offline demo state (shot hook: --show-call incoming|active).
    /// `startedAt` dates the seeded ring for timeout shots/tests.
    /// Seeds a fresh world: per-call local sets reset first so shots
    /// and tests are deterministic.
    public func seedDemo(state: String, startedAt: UInt64 = 0) {
        cancelTimeout()
        dismissedIDs.removeAll()
        retiredIDs.removeAll()
        countedRingIDs.removeAll()
        pendingInviteID = nil
        inviteGraceUntil = 0
        observedRingSince = nil
        switch state {
        case "incoming":
            call = CallInfo(
                id: "demo-call", dir: "in", peer: "8:orgid:demo",
                peerName: "Doe, Jane", thread: "", state: "ringing",
                startedAt: startedAt,
                detail: "modalities: Audio")
        case "active":
            call = CallInfo(
                id: "demo-call", dir: "out", peer: "8:orgid:demo",
                peerName: "Doe, Jane", thread: "19:demo@thread.v2",
                state: "connected", controller: "https://demo/conv/x",
                startedAt: 1, detail: "outgoing leg · ● Rec injects recorder")
        case "live":
            call = CallInfo(
                id: "demo-call", dir: "out", peer: "8:orgid:demo",
                peerName: "Doe, Jane", thread: "19:demo@thread.v2",
                state: "connected", controller: "https://demo/conv/x",
                startedAt: 1, detail: "echo bot · a/v flowing",
                liveMedia: true)
        case "ended":
            call = CallInfo(
                id: "demo-call", dir: "in", peer: "8:orgid:demo",
                peerName: "Doe, Jane", thread: "", state: "ended",
                startedAt: 1, detail: "Call ended")
        default:
            call = nil
        }
        track(call?.id)
        phase = CallPhaseMapper.phase(for: call)
        if let c = call, phase == .inviting, c.dir == "in",
            !countedRingIDs.contains(c.id)
        {
            countedRingIDs.insert(c.id)
            rings += 1
            armTimeout(for: c)
        }
        syncMediaPoll()
    }

    private func run(
        _ label: String, _ work: @Sendable @escaping () throws -> CallResult,
        after: (@Sendable () -> Void)? = nil,
        expectation: CallExpectation? = nil, interrupt: Bool = false
    ) {
        let wasIncomingRing = call?.dir == "in" && call?.state == "ringing"
        if demo {
            // Offline echo: flip local state so the banner is exercisable.
            lastAction = "demo:\(label)"
            switch label {
            case "accept", "place", "echo", "accept-live", "place-live", "echo-live", "place-video", "accept-video":
                let live = label.hasSuffix("-live") || label.hasSuffix("-video")
                let now = UInt64(Date().timeIntervalSince1970)
                if var c = call { c = CallInfo(id: c.id, dir: c.dir, peer: c.peer, peerName: c.peerName, thread: c.thread, state: "connected", controller: c.controller, startedAt: c.startedAt, detail: c.detail, liveMedia: live ? true : c.liveMedia, connectedAt: c.connectedAt ?? now); call = c }
                else { call = CallInfo(id: "demo-call", dir: "out", peer: "", peerName: "Doe, Jane", state: "connected", liveMedia: live ? true : nil, connectedAt: now) }
                if label.hasPrefix("accept") { accepts += 1 }
            case "end":
                if call?.isActive == true { muted = false } // mute is per call
                call = nil
                if wasIncomingRing { declines += 1 }
            default:
                break
            }
            track(call?.id)
            phase = CallPhaseMapper.phase(for: call)
            if phase == .inviting, let c = call { armTimeout(for: c) }
            else { cancelTimeout() }
            syncMediaPoll()
            if label == "accept-video" { videoAcceptedCallID = call?.id }
            return
        }
        // V3: reserve the slot before placing — the phase moves now so a
        // competing refresh cannot interleave an idle. The grace covers
        // the slot until the FFI lands or fails.
        if label.hasPrefix("place") || label.hasPrefix("echo") {
            if call == nil {
                pendingInviteID = nil
                inviteGraceUntil =
                    Date().timeIntervalSince1970 + CallRingPolicy.inviteGraceSecs
            }
            phase = CallPhaseReducer.next(phase, .placed)
        }
        busy = true
        error = nil
        generation += 1
        let gen = generation
        // V3: serialize commands — each FFI runs only after the prior
        // command's completion lands, in call order. An interrupting end
        // skips the wait (msg-s4a): a blocking place must not delay
        // termination; the generation bump drops its late completion.
        let prior: Task<Void, Never>? = interrupt ? nil : commandTask
        commandTask = Task { [weak self, work, after] in
            await prior?.value
            await self?.executeCommand(
                label: label, work: work, gen: gen,
                wasIncomingRing: wasIncomingRing, after: after,
                expectation: expectation)
        }
    }

    /// One serialized command completion, on the main actor.
    private func executeCommand(
        label: String, work: @Sendable @escaping () throws -> CallResult,
        gen: Int, wasIncomingRing: Bool, after: (@Sendable () -> Void)? = nil,
        expectation: CallExpectation? = nil
    ) async {
        // Revalidate before touching the ID-less core op (msg-s4a): the
        // slot may have moved on while this command was queued.
        if let expectation {
            guard Self.commandStillBound(
                expectation: expectation, call: call, phase: phase,
                activeAccountID: activeAccountID?()
            ) else {
                lastAction = "stale:\(label)"
                if gen == generation { busy = false }
                return
            }
        }
        let result: Result<CallResult, Error>
        do {
            result = try .success(await Task.blocking { try work() }.value)
        } catch {
            result = .failure(error)
        }
        guard gen == generation else { return } // superseded
        slotEpoch += 1 // completions are newer than in-flight reads
        busy = false
        switch result {
        case let .success(r):
            lastAction = label
            // V3: count only actual accepts — accepted == false is a
            // rejection, not an accept.
            if label.hasPrefix("accept"), r.accepted != false { accepts += 1 }
            // V3: commit the video-accepted id only on success — a
            // failed accept must not claim the call.
            if label == "accept-video", r.accepted != false {
                videoAcceptedCallID = r.call?.id ?? call?.id
            }
            if label == "end", wasIncomingRing { declines += 1 }
            if let c = r.call {
                reconcile(c)
            } else { refresh() }
            if let rej = r.rejection, r.accepted == false { error = rej }
            // Post-join hook (placeLive unmutes only after the confirmed join).
            after?()
        case let .failure(e):
            error = String(describing: e)
            refresh()
        }
    }

    /// Place a call with live audio media (as `placeLive`): the core's
    /// signaling-only place connected without audio, so no app path uses it.
    public func place(threadID: String, timeoutSecs: Int32 = 30) {
        placeLive(threadID: threadID, timeoutSecs: timeoutSecs)
    }

    public func placeLive(threadID: String, timeoutSecs: Int32 = 30) {
        // CHATSYNC3 R1: unmute only after the join is confirmed (before,
        // the unmute fired while dialing and lost the race).
        run("place-live", {
            try RustCore.callPlaceLive(threadID: threadID, timeoutSecs: timeoutSecs)
        }, after: { MeetingChatUnmute.after(.join, chatID: threadID) })
    }

    /// 1:1 video call with live media (VIDEO1): the invitation carries
    /// Audio + Video; the host pushes camera NALs and decodes remote AUs.
    public func placeLiveVideo(threadID: String, timeoutSecs: Int32 = 30) {
        run("place-video", {
            try RustCore.callPlaceLiveVideo(threadID: threadID, timeoutSecs: timeoutSecs)
        }, after: { MeetingChatUnmute.after(.join, chatID: threadID) })
    }

    public func echo(timeoutSecs: Int32 = 30) {
        run("echo") { try RustCore.callEcho(timeoutSecs: timeoutSecs) }
    }

    public func echoLive(timeoutSecs: Int32 = 30) {
        run("echo-live") { try RustCore.callEchoLive(timeoutSecs: timeoutSecs) }
    }

    /// Accept the ringing call with live audio media (as `acceptLive`):
    /// the banner's plain Accept and every other accept path. The core's
    /// signaling-only accept connected without audio, so no app path uses it.
    public func accept() {
        acceptLive()
    }

    /// What a queued command must still name at execution (msg-s4a).
    /// The check at action time is not enough: a serialized command runs
    /// after earlier commands complete, and the slot may have moved on.
    public struct CallExpectation: Sendable {
        /// The slot id the action was bound to.
        var id: String
        /// The account that owned the banner (nil = pre-account banner).
        var accountID: String?
        /// Ringing actions (accept/decline) require the live incoming
        /// ring; termination only requires the same slot.
        var requireRinging: Bool
    }

    /// The account currently active in the app (wired by AppState;
    /// nil = unwired, e.g. unit tests — the account check is skipped).
    /// Read on the main actor only.
    public var activeAccountID: (() -> String?)?

    /// Execution-time revalidation (msg-s4a): a queued command confirms
    /// the slot still names the call it was bound to before touching the
    /// ID-less core op. Pure, so the matrix stays unit-testable.
    static func commandStillBound(
        expectation: CallExpectation?, call: CallInfo?, phase: CallPhase,
        activeAccountID: String?
    ) -> Bool {
        guard let expectation else { return true } // unbound UI op: runs
        if expectation.requireRinging {
            return bindingMatches(
                call: call, phase: phase, expectedID: expectation.id,
                expectedAccountID: expectation.accountID,
                activeAccountID: activeAccountID)
        }
        if let call, call.id != expectation.id {
            return false // replacement slot: never end another call
        }
        if let expected = expectation.accountID, let active = activeAccountID,
            expected != active
        {
            return false
        }
        return true // same call, or the slot already gone (idempotent)
    }

    /// Notification-action binding (a9, tightened msg-s4a): an
    /// Accept/Decline acts only on the ringing incoming slot it names.
    /// A stale banner (answered, replaced, outgoing, or idle) and a
    /// foreign account are rejected — never acted on. Pure, so
    /// notification routing stays unit-testable.
    public static func bindingMatches(
        call: CallInfo?, phase: CallPhase, expectedID: String,
        expectedAccountID: String? = nil, activeAccountID: String? = nil
    ) -> Bool {
        guard !expectedID.isEmpty else { return false }
        guard phase == .inviting else { return false }
        guard let call, call.id == expectedID else { return false }
        guard call.dir == "in", call.state == "ringing" else { return false }
        if let expectedAccountID, let activeAccountID,
            expectedAccountID != activeAccountID
        {
            return false
        }
        return true
    }

    /// Accept only the named live call. False (with `error` set) when
    /// the banner is stale.
    @discardableResult
    public func acceptCall(expectedID: String, expectedAccountID: String? = nil) -> Bool {
        guard Self.bindingMatches(
            call: call, phase: phase, expectedID: expectedID,
            expectedAccountID: expectedAccountID,
            activeAccountID: activeAccountID?()
        ) else {
            error = "call action ignored: banner is stale"
            return false
        }
        accept(expectedID: expectedID, expectedAccountID: expectedAccountID)
        return true
    }

    /// Accept-with-video only for the named live call. False (with
    /// `error` set) when the banner is stale.
    @discardableResult
    public func acceptCallVideo(expectedID: String, expectedAccountID: String? = nil) -> Bool {
        guard Self.bindingMatches(
            call: call, phase: phase, expectedID: expectedID,
            expectedAccountID: expectedAccountID,
            activeAccountID: activeAccountID?()
        ) else {
            error = "call action ignored: banner is stale"
            return false
        }
        acceptLiveVideo(expectedID: expectedID, expectedAccountID: expectedAccountID)
        return true
    }

    /// Decline/end only the named live call. False (with `error` set)
    /// when the banner is stale.
    @discardableResult
    public func declineCall(expectedID: String, expectedAccountID: String? = nil) -> Bool {
        guard Self.bindingMatches(
            call: call, phase: phase, expectedID: expectedID,
            expectedAccountID: expectedAccountID,
            activeAccountID: activeAccountID?()
        ) else {
            error = "call action ignored: banner is stale"
            return false
        }
        end(expectedID: expectedID, expectedAccountID: expectedAccountID, requireRinging: true)
        return true
    }

    public func accept(
        expectedID: String? = nil, expectedAccountID: String? = nil
    ) {
        acceptLive(expectedID: expectedID, expectedAccountID: expectedAccountID)
    }

    public func acceptLive(
        expectedID: String? = nil, expectedAccountID: String? = nil
    ) {
        run("accept-live", { try RustCore.callAcceptLive() },
            expectation: expectedID.map {
                CallExpectation(id: $0, accountID: expectedAccountID, requireRinging: true)
            })
    }

    /// Accept the ringing call as a video call with live media (VIDEO1).
    /// The accepted id commits only on success (see executeCommand).
    public func acceptLiveVideo(
        expectedID: String? = nil, expectedAccountID: String? = nil
    ) {
        run("accept-video", { try RustCore.callAcceptLiveVideo() },
            expectation: expectedID.map {
                CallExpectation(id: $0, accountID: expectedAccountID, requireRinging: true)
            })
    }

    /// End the call. Interrupts a blocking place/echo instead of queuing
    /// behind it (msg-s4a): the generation bump supersedes the pending
    /// completion, and the end FFI runs without awaiting the prior task.
    /// With an `expectedID`, the end is dropped at execution unless the
    /// slot still names that call — a stale Leave never ends a
    /// replacement call.
    public func end(
        expectedID: String? = nil, expectedAccountID: String? = nil,
        requireRinging: Bool = false
    ) {
        run("end", { try RustCore.callEnd() },
            expectation: expectedID.map {
                CallExpectation(id: $0, accountID: expectedAccountID, requireRinging: requireRinging)
            }, interrupt: true)
    }

    public func injectRecorder() {
        run("record") { try RustCore.callRecordInject() }
    }

    public func dismissError() { error = nil }
}
