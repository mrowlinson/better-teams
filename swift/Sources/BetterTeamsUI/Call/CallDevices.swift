// CallDevices.swift — the Devices popover (UI-SPEC §8): microphone,
// speaker and camera pickers + input level meter, shared by the
// pre-join step and the in-call Devices toolbar item.
//
// Live: the core A/V model (`AvPanelModel`: device scan, persisted mic
// and speaker choice, level polling), the call slot's speaker reroute
// (`CallStore.setSpeaker`), and `CameraCapture` (camera list + choice).
// Demo: fixed device lists and a fixed level; nothing reads or writes
// the person's device preferences.
import AppKit
import Combine
import Observation
import OstMacCore
import SwiftUI

@Observable
@MainActor
final class CallDevices: NSObject, NSPopoverDelegate {
    /// Distinct leases: the Settings pane and the inline device-test
    /// sheet hold different clients, so closing the sheet never releases
    /// the pane's meter (a shared `.settings` entry collapsed both).
    enum LevelClient: Hashable { case preJoin, popover, settings, settingsTest }

    private(set) var mics: [String] = []
    private(set) var speakers: [String] = []
    private(set) var cameras: [CameraDevice] = []
    private(set) var mic: String?
    /// Effective speaker route (nil = System Default). Written only by
    /// confirmed routes (store or panel sinks) — never by a request.
    private(set) var speaker: String?
    /// In-flight speaker request (nil when settled); the picker keeps
    /// showing the effective route until confirmation lands.
    private(set) var requestedSpeaker: String?
    /// Last speaker-reroute failure from the panel path (nil when healthy).
    private(set) var speakerError: String?
    private(set) var camera: String?
    private(set) var loaded = false
    private(set) var error: String?
    /// Input level 0…1; `levelLive == false` = no input right now.
    private(set) var level = 0.0
    private(set) var levelLive = false
    /// REGFIX-C R3 device tests: a 1 s tone out of the speaker, a 3 s
    /// microphone recording played back. Core runs them live; demo shows
    /// fixed outcomes (no hardware).
    private(set) var speakerPhase = TestPhase.idle
    private(set) var speakerResult = "Not tested"
    private(set) var micPhase = TestPhase.idle
    private(set) var micResult = "Not tested"
    private(set) var micDenied = false

    @ObservationIgnored private let live: Bool
    @ObservationIgnored private let store: CallStore?
    /// The local camera the pickers select (Settings ▸ Calls previews it).
    @ObservationIgnored let capture: CameraCapture?
    @ObservationIgnored private var av: AvPanelModel?
    @ObservationIgnored private var subs: Set<AnyCancellable> = []
    @ObservationIgnored private var levelClients: Set<LevelClient> = []
    @ObservationIgnored private var popover: NSPopover?

    /// Demo fixtures (deterministic evidence).
    static let demoMics = ["MacBook Pro Microphone", "Studio Display Microphone"]
    static let demoSpeakers = ["MacBook Pro Speakers", "Studio Display Speakers"]
    static let demoCameras = [CameraDevice(id: "demo-cam-1", name: "FaceTime HD Camera"),
                              CameraDevice(id: "demo-cam-2", name: "Studio Display Camera")]
    static let demoLevel = 0.42

    init(live: Bool, store: CallStore?, camera: CameraCapture?) {
        self.live = live
        self.store = store
        capture = camera
        super.init()
    }

    /// Scans devices once per call (the session calls this at start).
    func load() {
        guard !loaded, av == nil else { return }
        guard live else {
            mics = Self.demoMics
            speakers = Self.demoSpeakers
            cameras = Self.demoCameras
            mic = mics.first
            speaker = speakers.first
            camera = cameras.first?.id
            level = Self.demoLevel
            levelLive = true
            loaded = true
            return
        }
        let a = AvPanelModel()
        av = a
        a.$micDevices.sink { [weak self] v in self?.mics = v }.store(in: &subs)
        a.$speakerDevices.sink { [weak self] v in self?.speakers = v }.store(in: &subs)
        a.$micDevice.sink { [weak self] v in self?.mic = v }.store(in: &subs)
        // Speaker heal/default changes land here; requests never write
        // `speaker` directly (the picker shows the effective route only).
        a.$speakerDevice.sink { [weak self] v in self?.speaker = v }.store(in: &subs)
        a.$requestedSpeaker.sink { [weak self] v in self?.requestedSpeaker = v }.store(in: &subs)
        a.$speakerError.sink { [weak self] v in self?.speakerError = v }.store(in: &subs)
        if let store {
            store.$speaker.sink { [weak self] v in self?.speaker = v }.store(in: &subs)
        }
        a.$devicesLoaded.sink { [weak self] v in self?.loaded = v }.store(in: &subs)
        a.$devicesError.sink { [weak self] v in self?.error = v }.store(in: &subs)
        a.$level.sink { [weak self] v in self?.level = v }.store(in: &subs)
        a.$levelLive.sink { [weak self] v in self?.levelLive = v }.store(in: &subs)
        a.$speakerPhase.sink { [weak self] v in self?.speakerPhase = v }.store(in: &subs)
        a.$speakerResult.sink { [weak self] v in self?.speakerResult = v }.store(in: &subs)
        a.$micPhase.sink { [weak self] v in self?.micPhase = v }.store(in: &subs)
        a.$micResult.sink { [weak self] v in self?.micResult = v }.store(in: &subs)
        a.$micDenied.sink { [weak self] v in self?.micDenied = v }.store(in: &subs)
        speaker = store?.speaker ?? a.speakerDevice
        cameras = CameraCapture.videoDevices()
        camera = capture?.selectedDeviceID ?? cameras.first?.id
        a.refreshDevices()
    }

    func selectMic(_ name: String?) {
        mic = name
        av?.micDevice = name
    }

    /// Requests the speaker route. Confirm-first: the display and the
    /// persisted default change only when the core confirms the reroute
    /// (a denied reroute keeps the effective route and reports its
    /// error); nothing here writes or persists a requested route.
    func selectSpeaker(_ name: String?) {
        guard live else {
            speaker = name // demo fixtures stay local (no prefs, no core)
            return
        }
        if let store {
            store.setSpeaker(name) // publishes the effective route on confirm
        } else {
            av?.requestSpeaker(name) // Settings: same confirm-first path
        }
    }

    /// Real rescan for the timeout/empty-list states (coalesces while a
    /// scan is wedged; the queued rescan runs when the worker drains).
    func rescan() {
        av?.rescanDevices()
    }

    /// Plays the test tone on the picked speaker.
    func testSpeaker() {
        guard live else {
            speakerPhase = .done
            speakerResult = "Played a test tone."
            return
        }
        av?.runTonePlay()
    }

    /// Records 3 s from the picked microphone and plays it back.
    func testMicrophone() {
        guard live else {
            micPhase = .done
            micResult = "Recorded 3 s and played it back."
            return
        }
        av?.runMicTest()
    }

    func selectCamera(_ id: String?) {
        camera = id
        capture?.selectedDeviceID = id
    }

    /// Camera permission probe for the Settings preview (default hits
    /// hardware; tests inject).
    @ObservationIgnored var previewAccess: () async -> Bool = { await CameraCapture.requestAccess() }
    /// Capture starter for the Settings preview (default starts the
    /// camera; tests inject a recorder so no hardware runs headless).
    @ObservationIgnored var previewStarter: (CameraCapture) -> Void = { $0.start() }
    /// Preview intent (the Settings toggle binds here, so a later
    /// denial flips the toggle back instead of leaving an "on" with
    /// no stream). Tracked: the toggle observes it.
    private(set) var previewWanted = false

    /// Settings ▸ Calls camera preview: the person turns it on; it stops
    /// when turned off or the pane closes. Denial reverts the intent and
    /// records the failure on `error` instead of leaving an "on" with no
    /// stream. Live only (demo keeps the intent for its placeholder
    /// feed and never touches hardware). Never runs against a live call
    /// — the call owns the one shared global core camera while it is up
    /// (the pane disables the toggle and stops the preview then).
    @discardableResult
    func setSettingsPreview(_ on: Bool) -> Bool {
        previewWanted = on
        error = nil
        guard live, let capture else { return on }
        guard on else { capture.stop(); return false }
        let access = previewAccess
        let starter = previewStarter
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await access(), self.previewWanted else {
                self.previewWanted = false
                self.error = "Camera access denied — allow camera access to preview video."
                return
            }
            starter(capture)
        }
        return true
    }

    /// Level polling runs only while someone shows the meter (pre-join
    /// step, open popover, Settings ▸ Calls, device-test sheet). Each
    /// surface holds its own lease; the panel arms the meter only on top
    /// of a successful scan.
    func setLevelWanted(_ on: Bool, by client: LevelClient) {
        if on { levelClients.insert(client) } else { levelClients.remove(client) }
        guard let av else { return }
        av.setLevelDemand(!levelClients.isEmpty)
    }

    // MARK: popover

    func present(from view: NSView, session: CallSession) {
        if let p = popover, p.isShown {
            p.performClose(nil)
            return
        }
        let p = NSPopover()
        p.behavior = .transient
        p.delegate = self
        p.contentViewController = Hosting.controller(CallDevicesForm(devices: self).padding(16).frame(width: 340),
                                                     role: .popover, model: session.model)
        popover = p
        setLevelWanted(true, by: .popover)
        p.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    func close() {
        popover?.performClose(nil)
        popover = nil
        levelClients.removeAll()
        // Teardown: drop in-flight scan results (worker, pending, and
        // timeout arms) so a late landing can't resurrect the UI after
        // close; the meter stops with it.
        av?.invalidate()
    }

    var isShown: Bool { popover?.isShown == true }

    func popoverDidClose(_ notification: Notification) {
        setLevelWanted(false, by: .popover)
        popover = nil
    }
}

/// Mic / speaker / camera pickers + level meter (pre-join and popover).
struct CallDevicesForm: View {
    let devices: CallDevices

    var body: some View {
        Form { CallDevicesRows(devices: devices) }
            .formStyle(.columns)
    }
}

/// Rows only (no Form), so Settings can place them in its own grouped Form.
struct CallDevicesRows: View {
    let devices: CallDevices

    var body: some View {
        Group {
            Picker("Microphone", selection: Binding(get: { devices.mic ?? "" },
                                                    set: { devices.selectMic($0.isEmpty ? nil : $0) })) {
                if devices.mics.isEmpty { Text("No Microphone").tag("") }
                ForEach(devices.mics, id: \.description) { Text($0).tag($0) }
            }
            LabeledContent("Input Level") {
                Gauge(value: devices.levelLive ? devices.level : 0) { EmptyView() }
                    .gaugeStyle(.accessoryLinearCapacity)
                    .frame(maxWidth: 160)
                    .accessibilityLabel(devices.levelLive ? "Input level" : "No input")
            }
            Picker("Speaker", selection: Binding(get: { devices.speaker ?? "" },
                                                 set: { devices.selectSpeaker($0.isEmpty ? nil : $0) })) {
                Text("System Default").tag("")
                ForEach(devices.speakers, id: \.description) { Text($0).tag($0) }
            }
            if devices.requestedSpeaker != nil {
                Text("Switching…").font(.caption).foregroundStyle(.secondary)
            } else if let se = devices.speakerError {
                Text(se).font(.caption).foregroundStyle(.red)
            }
            Picker("Camera", selection: Binding(get: { devices.camera ?? "" },
                                                set: { devices.selectCamera($0.isEmpty ? nil : $0) })) {
                if devices.cameras.isEmpty { Text("No Camera").tag("") }
                ForEach(devices.cameras) { Text($0.name).tag($0.id) }
            }
            if let e = devices.error {
                Text(e).font(.caption).foregroundStyle(.secondary)
                Button("Rescan") { devices.rescan() }
            }
        }
        .disabled(!devices.loaded)
    }
}
