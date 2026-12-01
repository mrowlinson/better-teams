// CallStageViewController.swift — the call stage (UI-SPEC §8 shared
// parts): one per call, created by `CallSession`, attached by exactly
// one host at a time through `CallStageHostController` (main window's
// call section, or the call window). Detach never destroys; the stage
// is released with its session at call end.
//
// Body: the pre-join step for meetings (`PreJoinView`), then the stage:
// remote tiles, self view and share tile in `TileGridLayout`; audio
// tiles show avatars with speaking rings. Video: 1:1 is the remote video
// with a self-view picture-in-picture; group chats and meetings use the
// video tile grid (`MeetingVideoStage`). Controls live in the host's
// toolbar and the Call menu, never in the stage (no bottom bar).
import AppKit
import AVFoundation
import Combine
import OstMacCore
import SwiftUI

@MainActor
public final class CallStageViewController: NSViewController {
    weak var session: CallSession?

    /// Weak link the hosted root reads the stage through. The stage
    /// owns its hosting child, the child owns the root: a strong link
    /// back would close a stage → child → root → stage cycle, so the
    /// root holds this box (strong) and the box holds the stage weakly.
    private let stageRef = CallStageRef()

    override public func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        stageRef.stage = self
        let body = Hosting.controller(CallStageRoot(ref: stageRef), role: .pane, model: session?.model)
        addChild(body)
        body.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(body.view)
        NSLayoutConstraint.activate([
            body.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            body.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            body.view.topAnchor.constraint(equalTo: view.topAnchor),
            body.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// Removes the stage from whichever host holds it (never destroys).
    func detachFromHost() {
        guard parent != nil else { return }
        view.removeFromSuperview()
        removeFromParent()
    }
}

/// A host's slot for the stage: embeds the given stage as a child and
/// swaps it when the session changes (new call) or clears it (ended).
@MainActor
final class CallStageHostController: NSViewController {
    private(set) weak var stage: CallStageViewController?

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
    }

    func attach(_ s: CallStageViewController?) {
        guard s !== stage || s?.parent !== self else { return }
        if stage?.parent === self { stage?.detachFromHost() }
        stage = s
        guard let s else { return }
        s.detachFromHost()
        addChild(s)
        let v = s.view
        v.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            v.topAnchor.constraint(equalTo: view.topAnchor),
            v.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }
}

/// SwiftUI bridge for the main window's call section detail pane. A
/// section switch dismantles the slot: the stage detaches (audio and
/// sharing keep running) and the next slot re-attaches the same stage.
struct CallStageSlot: NSViewControllerRepresentable {
    let stage: CallStageViewController?

    func makeNSViewController(context: Context) -> CallStageHostController {
        let c = CallStageHostController()
        c.attach(stage)
        return c
    }

    func updateNSViewController(_ c: CallStageHostController, context: Context) {
        c.attach(stage)
    }

    static func dismantleNSViewController(_ c: CallStageHostController, coordinator: ()) {
        c.attach(nil)
    }
}

// MARK: stage body

/// Weak stage link for the hosted root (see `stageRef`): never a
/// strong stage reference, or the stage/child/root cycle returns.
final class CallStageRef {
    weak var stage: CallStageViewController?
}

private struct CallStageRoot: View {
    let ref: CallStageRef

    var body: some View {
        if let session = ref.stage?.session, let app = session.model?.app {
            CallStageView(session: session, call: app.call, meetings: app.meetings, roster: app.meeting)
        } else {
            EmptyPane("No Call", systemImage: "phone")
        }
    }
}

struct CallStageView: View {
    let session: CallSession
    @ObservedObject var call: CallStore
    @ObservedObject var meetings: MeetingsViewModel
    @ObservedObject var roster: MeetingRosterStore
    @Environment(\.windowModel) private var model
    @Environment(\.contentTextScale) private var scale

    private var captureError: String? { call.controlsError }

    var body: some View {
        Group {
            if session.isMeeting, !session.joined {
                PreJoinView(session: session, status: status, canJoin: meetings.pendingJoin != nil)
            } else if let video = session.meetingVideo {
                MeetingVideoStage(session: session, video: video, status: status, captureError: captureError)
            } else if session.video {
                videoStage
            } else {
                stageGrid
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var tiles: [CallTile] {
        let own = model?.ownDisplayName ?? "You"
        return CallTiles.make(
            roster: session.isMeeting ? roster.participants
                : (session.meetingVideo.map(CallTiles.groupRoster) ?? []),
            peer: session.peerName, ownName: own,
            isOwn: { p in model?.isOwnID(p.id) == true },
            muted: session.controls.muted, cameraOn: session.controls.cameraOn, sharing: session.sharing)
    }

    private var stageGrid: some View {
        VStack(spacing: 12) {
            if !session.connected {
                Text(status)
                    .font(AppFont.body(scale))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            // Capture-leg failures from this stage's own toolbar/menu
            // commands (Record/Transcribe) read back here, not just in
            // the meeting details card.
            if let err = call.controlsError {
                Text(err)
                    .font(AppFont.body(scale))
                    .foregroundStyle(Palette.failed)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
            }
            TileGridLayout(spacing: 8) {
                ForEach(tiles) { t in
                    CallTileView(tile: t, camera: session.camera, blurred: session.selfBlur,
                                 effect: session.backgroundEffect,
                                 onToggleBlur: { session.toggleSelfBlur() },
                                 onBackgroundEffect: { session.setBackgroundEffect($0) })
                }
            }
        }
        .padding(16)
    }

    /// 1:1 video call (VIDEO1): the remote video fills the stage, the
    /// self view floats bottom-trailing as a picture-in-picture. A
    /// capture-leg failure from this stage's own Record/Transcribe
    /// commands reads back top-leading.
    private var videoStage: some View {
        let own = tiles.first { $0.kind == .selfView }
        return ZStack(alignment: .bottomTrailing) {
            if let err = captureError {
                Text(err)
                    .font(AppFont.body(scale))
                    .foregroundStyle(Palette.failed)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .zIndex(1)
            }
            // 1:1: the one remote participant (meeting video: a tile per
            // `remoteVideos` entry in the grid).
            RemoteVideoTile(model: session.remoteVideos.values.first, name: session.peerName ?? session.title,
                            demo: session.store?.isDemo == true && session.connected,
                            animated: !session.isEvidence, status: session.connected ? nil : status)
            if let own {
                CallTileView(tile: own, camera: session.camera, blurred: session.selfBlur,
                             effect: session.backgroundEffect,
                             onToggleBlur: { session.toggleSelfBlur() },
                             onBackgroundEffect: { session.setBackgroundEffect($0) })
                    .frame(width: 192, height: 108)
                    .shadow(radius: 4)
                    .padding(12)
                    .animation(VideoFade.animation, value: own.cameraOn)
            }
        }
        .padding(16)
    }

    /// Call state in words (§10: never color alone).
    private var status: String {
        if session.isMeeting {
            if !session.joined {
                if meetings.parsing { return "Getting the meeting ready…" }
                if meetings.pendingJoin != nil { return "Ready to join" }
                return meetings.joinHint ?? "Getting the meeting ready…"
            }
            switch meetings.lobby {
            case .idle, .joining: return "Joining…"
            case .lobby: return "Waiting in the lobby. Someone in the meeting will let you in."
            case .admitted: return "Connected"
            case .failed: return meetings.lobbyDetail.map { "Couldn\u{2019}t join: \($0)" } ?? "Couldn\u{2019}t join"
            }
        }
        switch call.phase {
        case .idle: return call.error.map { "Couldn\u{2019}t call: \($0)" } ?? "Calling…"
        case .inviting: return "Calling…"
        case .active: return "Connected"
        case .ended: return "Call ended"
        }
    }
}

/// One tile: camera (self view), screen share, or avatar with a
/// speaking ring (audio). Name + muted glyph on a label chip. `blurred`
/// effects the self-view background (C2a, on-device: blur, gallery
/// replace, or a custom image); `onToggleBlur` adds the self tile's
/// Blur Background context-menu item, `onBackgroundEffect` the
/// Background menu. Live camera frames process on the camera's effect
/// tap; the raw preview layer stays up until the first processed frame
/// (never a blank tile), labeled as unprocessed while an effect is
/// requested (never a silent raw-frame swap).
/// The effect claim for one self-view tile's accessibility label.
/// Self-preview only (the outgoing media is always the raw frame):
/// claims a processed background only while a processed frame is
/// actually up, says the fallback is unprocessed otherwise, and never
/// claims anything with the camera off. Pure so tests pin it.
func callTileEffectAccessibility(cameraOn: Bool, blurred: Bool, effect: BackgroundEffect,
                                 effectReady: Bool) -> String? {
    guard cameraOn, blurred else { return nil }
    if effectReady {
        return (effect.isReplace ? "background replaced" : "background blurred") + ", self preview only"
    }
    return "background effect unavailable, showing unprocessed preview"
}

struct CallTileView: View {
    let tile: CallTile
    let camera: CameraCapture?
    var blurred = false
    var effect = BackgroundEffect.off
    var onToggleBlur: (() -> Void)? = nil
    var onBackgroundEffect: ((BackgroundEffect) -> Void)? = nil
    @Environment(\.contentTextScale) private var scale
    // Tracks processed-frame presence so the effect claim in
    // `accessibility` flips the moment a frame lands or drops (never
    // a stale "blurred" over the raw fallback, or vice versa). The
    // body also reads the current frame (covers a frame already up at
    // appear); unchanged values never re-render.
    @State private var effectUp = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.fill.tertiary)
            content
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(alignment: .bottomLeading) { nameChip.padding(8) }
        .contextMenu {
            if tile.kind == .selfView, let toggle = onToggleBlur {
                Toggle("Blur Background", isOn: Binding(get: { blurred }, set: { _ in toggle() }))
            }
            if tile.kind == .selfView, let apply = onBackgroundEffect {
                Menu("Background") {
                    Button("Off") { apply(.off) }
                    Button("Blur") { apply(.blur) }
                    ForEach(BuiltInBackground.allCases) { bg in
                        Button(bg.title) { apply(.replace(bg)) }
                    }
                    // The outgoing media is always the raw frame —
                    // effects change only this self preview.
                    Text("Self-view preview only")
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibility)
        .onReceive(effectPublisher) { effectUp = $0 != nil }
    }

    /// Processed-frame presence (nil camera never publishes).
    private var effectPublisher: AnyPublisher<CGImage?, Never> {
        camera?.$effectImage.eraseToAnyPublisher() ?? Just(nil).eraseToAnyPublisher()
    }

    @ViewBuilder
    private var content: some View {
        switch tile.kind {
        case .selfView where tile.cameraOn:
            if let camera {
                LiveSelfTile(camera: camera, blurred: blurred, effect: effect)
            } else if blurred {
                BlurredSelfView(effect: effect.isOn ? effect : .blur)
            } else {
                PlaceholderFeed()
            }
        case .share:
            VStack(spacing: 8) {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("You\u{2019}re sharing your screen")
                    .font(AppFont.body(scale))
                    .foregroundStyle(.secondary)
            }
        default:
            Avatar(name: tile.name, diameter: 72)
                .padding(4)
                .overlay {
                    if tile.speaking {
                        Circle().strokeBorder(.tint, lineWidth: 3)
                    }
                }
        }
    }

    private var nameChip: some View {
        HStack(spacing: 4) {
            if tile.muted {
                Image(systemName: "mic.slash.fill").foregroundStyle(.secondary)
            }
            Text(tile.kind == .selfView ? "You" : tile.name)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(AppFont.subheadline(scale))
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .chromeBackground(.callNameChip, in: RoundedRectangle(cornerRadius: 5, style: .continuous)) {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.85))
        }
    }

    private var accessibility: String {
        var parts = [tile.kind == .selfView ? "You" : tile.name]
        if tile.kind == .share { parts = ["Your screen"] }
        if tile.speaking { parts.append("speaking") }
        if tile.muted { parts.append("muted") }
        if tile.kind == .selfView {
            parts.append(tile.cameraOn ? "camera on" : "camera off")
            // No camera (demo/evidence) renders ground-truth effects in
            // the scene itself; live needs a processed frame up.
            let ready = effectUp || camera?.effectImage != nil || camera == nil
            if let claim = callTileEffectAccessibility(cameraOn: tile.cameraOn, blurred: blurred,
                                                      effect: effect, effectReady: ready) {
                parts.append(claim)
            }
        }
        return parts.joined(separator: ", ")
    }
}

/// Demo self view with a background effect (C2a): blur is the synthetic
/// scene with a heavily blurred, dimmed room and the person sharp; replace
/// is the same person over a sharp gallery room (or the flat custom
/// stand-in). The demo scene is drawn in layers, so these are ground-truth
/// effect renders (Vision cannot segment cartoons — see
/// `PersonBackgroundBlur`). The Vision + Core Image pipeline in OstMacCore
/// is the live-camera path (unit-proven on synthetic frames; the live
/// preview processes on the camera's effect tap — see `CallSession`
/// `backgroundEffect`).
struct BlurredSelfView: View {
    var effect: BackgroundEffect = .blur

    var body: some View {
        switch effect {
        case .replace(let bg):
            DemoReplaceView(wall: bg.palette.wall, floor: bg.palette.floor, accent: bg.palette.accent)
        case .custom:
            DemoReplaceView(wall: (0.15, 0.45, 0.55), floor: (0.10, 0.32, 0.42), accent: (0.35, 0.80, 0.72))
        case .off, .blur:
            DemoRemoteVideo(animated: false, seed: 3, backgroundBlur: true)
        }
    }
}

/// Demo self view with a replaced background: the same demo person over
/// a sharp room (gallery palette, or the flat custom stand-in).
struct DemoReplaceView: View {
    let wall: (Double, Double, Double)
    let floor: (Double, Double, Double)
    let accent: (Double, Double, Double)

    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            guard w > 0, h > 0 else { return }
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
            ctx.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .linearGradient(Gradient(colors: [replaceColor(wall).opacity(0.85),
                                                             replaceColor(floor).opacity(0.75)]),
                                           startPoint: .zero, endPoint: CGPoint(x: w, y: h)))
            // Sharp room (never blurred: this IS the replacement).
            let window = CGRect(x: w * 0.12, y: h * 0.12, width: w * 0.24, height: h * 0.34)
            ctx.fill(Path(roundedRect: window, cornerRadius: w * 0.012), with: .color(.white.opacity(0.3)))
            let shelf = CGRect(x: w * 0.64, y: h * 0.36, width: w * 0.24, height: h * 0.045)
            ctx.fill(Path(roundedRect: shelf, cornerRadius: 2), with: .color(.black.opacity(0.28)))
            ctx.fill(Path(ellipseIn: CGRect(x: w * 0.66, y: h * 0.22, width: w * 0.07, height: h * 0.13)),
                     with: .color(replaceColor(accent).opacity(0.55)))
            drawDemoPerson(&ctx, size: size, seed: 3, time: 0, top: .teal)
        }
    }

    private func replaceColor(_ c: (Double, Double, Double)) -> Color {
        Color(red: c.0, green: c.1, blue: c.2)
    }
}

/// The demo person (shared by the blurred and replaced self views so the
/// subject matches across captures). Backlit, slight sway; `top` is the
/// torso gradient head color.
private func drawDemoPerson(_ ctx: inout GraphicsContext, size: CGSize, seed: Int, time: Double, top: Color) {
    let w = size.width, h = size.height
    let left = seed % 2 == 0
    let sway = sin(time * 0.8 + Double(seed)) * w * 0.006
    let bob = sin(time * 1.3 + Double(seed) * 0.7) * h * 0.004
    let cx = w * 0.5 + sway
    let torso = CGRect(x: cx - h * 0.4, y: h * 0.66 + bob, width: h * 0.8, height: h * 0.6)
    ctx.fill(Path(ellipseIn: torso),
             with: .linearGradient(Gradient(colors: [top.opacity(0.85), .black.opacity(0.85)]),
                                   startPoint: CGPoint(x: cx, y: torso.minY),
                                   endPoint: CGPoint(x: cx, y: h)))
    let neck = CGRect(x: cx - h * 0.055, y: h * 0.52 + bob, width: h * 0.11, height: h * 0.18)
    ctx.fill(Path(roundedRect: neck, cornerRadius: h * 0.03), with: .color(.black.opacity(0.6)))
    let head = CGRect(x: cx - h * 0.125, y: h * 0.25 + bob, width: h * 0.25, height: h * 0.31)
    ctx.fill(Path(ellipseIn: head),
             with: .radialGradient(Gradient(colors: [.brown.opacity(0.75), .black.opacity(0.8)]),
                                   center: CGPoint(x: head.midX + (left ? -1 : 1) * h * 0.04,
                                                   y: head.midY - h * 0.03),
                                   startRadius: 0, endRadius: h * 0.2))
}

/// The remote side of a 1:1 video call: decoded frames (live) or the
/// demo sunset feed; the peer's avatar until the first frame arrives.
struct RemoteVideoTile: View {
    /// This participant's decoder (nil: demo, or live media not up yet).
    let model: LiveVideoModel?
    let name: String
    let demo: Bool
    let animated: Bool
    let status: String?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.black)
            if let model {
                LiveRemoteVideo(model: model, name: name, status: status)
            } else if demo {
                DemoRemoteVideo(animated: animated)
            } else {
                RemoteVideoWaiting(name: name, status: status ?? "Waiting for video…")
            }
        }
        // Waiting → first frame crossfades (never a blank flash).
        .animation(VideoFade.animation, value: model == nil && demo)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), video")
    }
}

/// The one crossfade video views use for state changes (a fade, so it
/// stays under Reduce Motion; never a blank frame between states).
enum VideoFade {
    static let animation = Animation.easeInOut(duration: 0.25)
}

/// Live remote frames (`LiveVideoModel`: core AU queue → VT decode).
private struct LiveRemoteVideo: View {
    @ObservedObject var model: LiveVideoModel
    let name: String
    let status: String?

    var body: some View {
        // The last decoded frame stays up through stalls and camera-off
        // (the peer's black frames are content); the model never clears it.
        ZStack {
            if let img = model.remoteImage {
                Image(decorative: img, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                RemoteVideoWaiting(name: name, status: status ?? "Waiting for video…")
            }
        }
        .animation(VideoFade.animation, value: model.remoteImage == nil)
    }
}

private struct RemoteVideoWaiting: View {
    let name: String
    let status: String?
    @Environment(\.contentTextScale) private var scale

    var body: some View {
        VStack(spacing: 12) {
            Avatar(name: name, diameter: 96)
            if let status {
                Text(status)
                    .font(AppFont.body(scale))
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
            }
        }
    }
}

/// Demo remote video: a softly lit room with a person in it, gently
/// moving (demo never touches the network or the core video queues).
/// `seed` gives each participant their own room. Evidence shows one
/// fixed frame. Drawn in a `Canvas`, so it always takes exactly the
/// proposed size (never widens the stage).
struct DemoRemoteVideo: View {
    let animated: Bool
    var seed = 0
    /// C2a: background-only blur (the room goes soft, the person stays
    /// sharp). Demo and evidence only.
    var backgroundBlur = false

    var body: some View {
        if animated {
            TimelineView(.periodic(from: .now, by: 1.0 / 12)) { ctx in
                DemoCameraScene(seed: seed, time: ctx.date.timeIntervalSinceReferenceDate,
                                backgroundBlur: backgroundBlur)
            }
        } else {
            DemoCameraScene(seed: seed, time: 0, backgroundBlur: backgroundBlur)
        }
    }
}

private struct DemoCameraScene: View {
    let seed: Int
    let time: Double
    var backgroundBlur = false

    private static let rooms: [(wall: Color, floor: Color, top: Color)] = [
        (.teal, .indigo, .blue), (.orange, .brown, .red), (.gray, .blue, .indigo),
        (.mint, .green, .teal), (.pink, .purple, .indigo), (.yellow, .orange, .brown),
    ]

    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            guard w > 0, h > 0 else { return }
            let room = Self.rooms[abs(seed) % Self.rooms.count]
            let left = seed % 2 == 0
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
            ctx.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .linearGradient(Gradient(colors: [room.wall.opacity(0.62), room.floor.opacity(0.42)]),
                                           startPoint: .zero, endPoint: CGPoint(x: w, y: h)))
            // Out-of-focus background: window light and a shelf.
            var back = ctx
            back.addFilter(.blur(radius: backgroundBlur ? max(8, w / 10) : max(3, w / 55)))
            let window = CGRect(x: left ? w * 0.05 : w * 0.67, y: h * 0.08, width: w * 0.28, height: h * 0.5)
            back.fill(Path(roundedRect: window, cornerRadius: w * 0.012), with: .color(.white.opacity(0.3)))
            let shelf = CGRect(x: left ? w * 0.7 : w * 0.06, y: h * 0.34, width: w * 0.22, height: h * 0.045)
            back.fill(Path(roundedRect: shelf, cornerRadius: 2), with: .color(.black.opacity(0.3)))
            back.fill(Path(ellipseIn: CGRect(x: left ? w * 0.72 : w * 0.08, y: h * 0.22, width: w * 0.06,
                                             height: h * 0.12)), with: .color(room.top.opacity(0.55)))
            if backgroundBlur {
                // Blur mode: the room dims further; the person below
                // stays sharp (ground-truth background-only blur).
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black.opacity(0.22)))
            }
            // The person (shared helper, same subject as the replace view).
            drawDemoPerson(&ctx, size: size, seed: seed, time: time, top: room.top)
        }
    }
}

/// Demo self view: a synthetic camera scene (demo never opens the camera).
struct PlaceholderFeed: View {
    var body: some View {
        DemoRemoteVideo(animated: false, seed: 3)
    }
}

/// Live self view: the capture session's preview layer while the effect
/// tap warms up, then the processed frame (blur / replace / custom).
/// Falls back to the raw preview whenever a pass yields nothing — the
/// tile never blanks — but never silently: when an effect is requested
/// and no processed frame exists yet, the raw preview carries an
/// explicit "effect unavailable" label (effects are cosmetic, never a
/// privacy guarantee). Observes the camera so each processed frame
/// repaints just this tile.
struct LiveSelfTile: View {
    @ObservedObject var camera: CameraCapture
    var blurred = false
    var effect = BackgroundEffect.off

    /// An effect is requested but no processed frame exists: the raw
    /// preview below is unprocessed and must say so.
    private var showsRawFallback: Bool {
        (blurred || effect.isOn) && camera.effectImage == nil
    }

    var body: some View {
        Group {
            if blurred, let fx = camera.effectImage {
                Image(decorative: fx, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                CameraPreview(camera: camera)
            }
        }
        .overlay(alignment: .topLeading) {
            if showsRawFallback {
                Text("Background effect unavailable — showing camera")
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        .black.opacity(0.6),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(8)
                    .accessibilityLabel(
                        "Background effect unavailable. Showing the unprocessed camera preview.")
            }
        }
    }
}

/// Live self view: the capture session's preview layer. The layer is
/// created once per tile and moves with the stage (never recreated
/// during a call).
struct CameraPreview: NSViewRepresentable {
    let camera: CameraCapture

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: camera.session)
        layer.videoGravity = .resizeAspectFill
        v.layer = layer
        v.wantsLayer = true
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {}
}
