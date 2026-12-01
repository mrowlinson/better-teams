// Av.swift — om-av: A/V models + RustCore wrappers (mic/tone/camera/display/dry-run).
// Blocking calls (micTest, tonePlay) must run off the main thread; the panel
// ViewModel dispatches them with Task.blocking.
import COstMac
import Foundation

// MARK: - Models

public struct AvInfo: Decodable, Sendable {
    public let ok: Bool
    public let mic: String
    public let speaker: String
    public let camera: String
    public let display: String
    public let tone: Bool
    public let packetizer: String
    public let srtp: String
    public let dry_run: Bool
}

public struct MicProbe: Decodable, Sendable {
    public let ok: Bool
    public let input: Bool
    public let output: Bool
}

public struct MicTestResult: Decodable, Sendable {
    public let ok: Bool
    public let frames: Int
    public let seconds: Double
    public let peak_db: Double
    public let played_back: Bool
}

public struct TonePlayResult: Decodable, Sendable {
    public let ok: Bool
    public let frames: Int
}

public struct ToneCheckResult: Decodable, Sendable {
    public let ok: Bool
    public let detected: Bool
    public let delay_ms: Double
    public let correlation_peak: Double
}

public struct CameraBegin: Decodable, Sendable {
    public let ok: Bool
    public let width: Int
    public let height: Int
    public let fps: Int
}

public struct CameraStats: Decodable, Sendable {
    public let ok: Bool
    public let running: Bool
    public let width: Int
    public let height: Int
    public let fps_want: Int
    public let frames: Int
    public let dropped: Int
    public let fps_actual: Double
    public let last_bytes: Int
}

public struct RemoteFrame: Sendable {
    public let width: Int
    public let height: Int
    /// Planar I420 bytes (zero-copy view of the core payload).
    public let data: Data

    public init(width: Int, height: Int, data: Data) {
        self.width = width
        self.height = height
        self.data = data
    }
}

public struct RemotePoll: Sendable {
    public let ok: Bool
    public let frame: RemoteFrame?

    public init(ok: Bool, frame: RemoteFrame?) {
        self.ok = ok
        self.frame = frame
    }
}

public struct BlackIframe: Decodable, Sendable {
    public let ok: Bool
    public let width: Int
    public let height: Int
    /// Raw H.264 NALs (no start codes), base64: [SPS, PPS, IDR].
    public let nals: [String]
}

public struct DryRunResult: Decodable, Sendable {
    public let ok: Bool
    public let audio_sent: Int
    public let audio_received: Int
    public let echo_detected: Bool
    public let echo_delay_ms: Double
    public let echo_correlation: Double
    public let video_packets: Int
    public let video_nals: Int
}

public struct LiveMediaStats: Decodable, Sendable {
    public let running: Bool
    public let audio_sent: Int
    public let audio_recv: Int
    public let video_sent: Int
    public let video_recv: Int
    public let send_queued: Int
    public let send_dropped: Int
    public let recv_pending: Int
    public let recv_dropped: Int
    public let ice_audio: String
    public let ice_video: String
    public let error: String?
    public let started_at: UInt64
    /// Mic mute flag (om-call-ux). Nil on old core builds — treat as unmuted.
    public let muted: Bool?
    /// Effective speaker route, nil = system default (nil on old builds too).
    public let speaker: String?
    /// Last speaker-reroute failure (nil when the route is healthy).
    public let speakerError: String?
    /// MS-RTP video source requests sent / received, picture-loss and
    /// dominant-speaker notifications received, distinct video sources
    /// (MEETVIDEO diagnostics; nil on older core builds).
    public let vsr_sent: Int?
    public let vsr_recv: Int?
    public let pli_recv: Int?
    public let dsh_recv: Int?
    public let video_sources: Int?
    /// Keyframe requests sent (RTCP PLI), screen share leg packets
    /// received and its ICE pair (CALLFIX; nil on older core builds).
    public let pli_sent: Int?
    public let share_recv: Int?
    public let ice_share: String?

    enum CodingKeys: String, CodingKey {
        case running, audio_sent, audio_recv, video_sent, video_recv
        case send_queued, send_dropped, recv_pending, recv_dropped
        case ice_audio, ice_video, error, started_at, muted, speaker
        case speakerError = "speaker_error"
        case vsr_sent, vsr_recv, pli_recv, dsh_recv, video_sources
        case pli_sent, share_recv, ice_share
    }
}

public struct LiveMediaPoll: Decodable, Sendable {
    public let ok: Bool
    public let media: LiveMediaStats
}

public struct IncomingAu: Sendable {
    /// Raw H.264 NALs (no start codes). First AU carries SPS+PPS.
    /// Zero-copy slices of the polled core payload.
    public let nals: [Data]

    public init(nals: [Data]) {
        self.nals = nals
    }
}

public struct IncomingPoll: Sendable {
    public let ok: Bool
    public let au: IncomingAu?
    public let dropped: Int

    public init(ok: Bool, au: IncomingAu?, dropped: Int) {
        self.ok = ok
        self.au = au
        self.dropped = dropped
    }
}

/// Length-prefixed NAL framing for the byte+len FFI ABI (om-s3-mediahot):
/// `u32LE nal_count (1..=32)`, then per NAL `u32LE len + raw bytes`.
/// Mirrors `frame_nals`/`unframe_nals` in core. Decode slices the payload
/// without copying (Data slicing shares storage).
///
/// 4 MiB semantics (both directions): `maxBytes` caps the summed NAL
/// payload bytes. Framing overhead (`4 + 4 * count`) sits outside the
/// cap — the same answer as Rust `unframe_nals` (`MAX_SEND_BYTES`:
/// "Total payload must fit"). `encode` and `decode` enforce identical
/// limits (count range, per-NAL range, payload-sum cap, no trailing
/// bytes) so a unit one side accepts is one the other side accepts.
public enum NalFraming {
    public static let maxNALs = 32
    public static let maxBytes = 4 * 1024 * 1024

    /// Frame NALs for `videoSendPush`. Nil when the unit is out of limits.
    public static func encode(_ nals: [Data]) -> Data? {
        guard !nals.isEmpty, nals.count <= maxNALs else { return nil }
        var total = 0
        for n in nals {
            guard !n.isEmpty, n.count <= maxBytes else { return nil }
            total += n.count
            guard total <= maxBytes else { return nil }
        }
        var out = Data()
        out.reserveCapacity(4 + 4 * nals.count + total)
        var count = UInt32(nals.count).littleEndian
        out.append(Data(bytes: &count, count: 4))
        for n in nals {
            var len = UInt32(n.count).littleEndian
            out.append(Data(bytes: &len, count: 4))
            out.append(n)
        }
        return out
    }

    /// Parse a polled payload into NAL slices. Nil when malformed.
    /// Index math is relative to `data.startIndex`: slices (nonzero
    /// `startIndex`) decode exactly like whole buffers instead of
    /// trapping on integer indexing.
    public static func decode(_ data: Data) -> [Data]? {
        guard data.count >= 4 else { return nil }
        let base = data.startIndex
        guard let rawN = u32LE(data, at: 0, base: base),
              rawN >= 1, rawN <= UInt32(maxNALs) else { return nil }
        let n = Int(rawN)
        var nals: [Data] = []
        nals.reserveCapacity(n)
        var off = 4
        var total = 0
        for _ in 0 ..< n {
            guard let rawLen = u32LE(data, at: off, base: base),
                  rawLen >= 1, rawLen <= UInt32(maxBytes) else { return nil }
            let len = Int(rawLen)
            off += 4
            guard len <= data.count - off else { return nil }
            total += len
            guard total <= maxBytes else { return nil }
            let lo = data.index(base, offsetBy: off)
            let hi = data.index(lo, offsetBy: len)
            nals.append(data[lo ..< hi])
            off += len
        }
        guard off == data.count else { return nil }
        return nals
    }
}

/// Little-endian u32 at `base + off`. Nil when the field would run past
/// the end. Relative to `base` so Data slices decode safely.
private func u32LE(_ data: Data, at off: Int, base: Data.Index) -> UInt32? {
    guard off >= 0, off <= data.count - 4 else { return nil }
    let i = data.index(base, offsetBy: off)
    return UInt32(data[i]) | (UInt32(data[i + 1]) << 8)
        | (UInt32(data[i + 2]) << 16) | (UInt32(data[i + 3]) << 24)
}

public struct SendPushResult: Decodable, Sendable {
    public let ok: Bool
    public let queued: Int
}

public struct LoopbackResult: Decodable, Sendable {
    public let ok: Bool
    public let units: Int
    public let packets: Int
    public let aus: Int
    public let nals: Int
}

public struct AudioDevices: Decodable, Sendable {
    public let ok: Bool
    public let inputs: [String]
    public let outputs: [String]
    public let default_input: String?
    public let default_output: String?
}

public struct MicLevel: Decodable, Sendable {
    public let ok: Bool
    public let peak_db: Double
    public let has_input: Bool
}

/// `{ok, muted}` from `ostmac_call_mute` (om-call-ux in-call window).
public struct MuteResult: Decodable, Sendable {
    public let ok: Bool
    public let muted: Bool
}

/// `{ok, speaker?}` from `ostmac_call_speaker` (nil = system default).
public struct SpeakerResult: Decodable, Sendable {
    public let ok: Bool
    public let speaker: String?
}

// MARK: - RustCore wrappers

/// Optional C string arg: nil/empty Swift string passes NULL (= default device).
func withOptCString<T>(_ s: String?, _ body: (UnsafePointer<CChar>?) throws -> T) throws -> T {
    guard let s, !s.isEmpty else { return try body(nil) }
    return try s.withCheckedCString { try body($0) }
}

/// Central byte+len poll contract for `videoPollRemote`, `videoPollIncoming`
/// and `videoPollSource` (C header: 1 = present, 0 = none with `*out` NULL,
/// -1 = null out-param). `0` = valid absence (nil); `1` with a non-null
/// pointer and positive length = adopted payload (freed back to core when
/// the Data dies); anything else = error. Exactly one ownership outcome
/// runs on every path: the buffer is adopted once or freed once
/// (`ostmac_bytes_free` is null-safe), so a buffer handed back on a
/// non-adopted branch is never leaked, and an unexpected positive code or
/// malformed success tuple never reads as clean absence.
extension RustCore {
    static func adoptPolledBytes(
        out: UnsafeMutablePointer<UInt8>?, len: Int, rc: Int32, what: String
    ) throws -> Data? {
        guard rc == 0 || rc == 1 else {
            ostmac_bytes_free(out, len)
            throw CoreCallError.failed("\(what) failed")
        }
        guard rc == 1, let ptr = out, len > 0 else {
            ostmac_bytes_free(out, len)
            return nil
        }
        let count = len
        return Data(
            bytesNoCopy: ptr, count: count,
            deallocator: .custom({ _, _ in ostmac_bytes_free(ptr, count) }))
    }
}

/// Checked I420 byte count (`w*h*3/2`). Nil on overflow or when the
/// halving is inexact (callers pre-check even dims; this stays defensive).
func i420ByteCount(width w: Int, height h: Int) -> Int? {
    let (wh, m1) = w.multipliedReportingOverflow(by: h)
    guard !m1 else { return nil }
    let (q, r) = wh.quotientAndRemainder(dividingBy: 2)
    guard r == 0 else { return nil }
    let (need, m2) = q.multipliedReportingOverflow(by: 3)
    guard !m2 else { return nil }
    return need
}

/// Push-side frame cap: convert failures are counted drops, but absurd
/// sizes never reach the core (matches the documented 16 MiB rejection).
private let maxPushBytes = 16 * 1024 * 1024

private func planar420Format(_ fmt: String) -> Bool {
    switch fmt.lowercased() {
    case "i420", "yu12", "yuv420", "nv12", "420v": return true
    default: return false
    }
}

private func packedBGRAFormat(_ fmt: String) -> Bool {
    switch fmt.lowercased() {
    case "bgra", "32bgra": return true
    default: return false
    }
}

/// Camera-push validation: known layout, `Int32(exactly:)` positive dims
/// (even for 4:2:0), exact layout byte count, 16 MiB cap. An empty
/// payload keeps the NULL-borrow path (count check skipped). Returns the
/// exact `Int32` dims for the FFI call.
private func validatedPushDims(
    pixelCount: Int, width: Int, height: Int, fmt: String, what: String
) throws -> (Int32, Int32) {
    let planar = planar420Format(fmt)
    guard planar || packedBGRAFormat(fmt) else {
        throw CoreCallError.failed("\(what): unknown pixel format")
    }
    guard width > 0, height > 0,
          let w32 = Int32(exactly: width),
          let h32 = Int32(exactly: height) else {
        throw CoreCallError.failed("\(what): bad dimensions \(width)x\(height)")
    }
    if planar {
        guard width % 2 == 0, height % 2 == 0 else {
            throw CoreCallError.failed("\(what): 4:2:0 needs even dims \(width)x\(height)")
        }
    }
    let need: Int
    if planar {
        guard let n = i420ByteCount(width: width, height: height) else {
            throw CoreCallError.failed("\(what): bad dimensions \(width)x\(height)")
        }
        need = n
    } else {
        let (wh, m1) = width.multipliedReportingOverflow(by: height)
        let (b, m2) = wh.multipliedReportingOverflow(by: 4)
        guard !m1, !m2 else {
            throw CoreCallError.failed("\(what): bad dimensions \(width)x\(height)")
        }
        need = b
    }
    guard need <= maxPushBytes else {
        throw CoreCallError.failed("\(what): frame over 16 MiB")
    }
    if pixelCount > 0 {
        guard pixelCount == need else {
            throw CoreCallError.failed("\(what): byte-count mismatch \(pixelCount) != \(need)")
        }
    }
    return (w32, h32)
}

/// Remote-push validation: always I420, so dims are additionally
/// display-capped (anything pushed must be displayable by `YUVConvert`).
private func validatedRemoteDims(
    pixelCount: Int, width: Int, height: Int, what: String
) throws -> (Int32, Int32) {
    guard width > 0, height > 0, width % 2 == 0, height % 2 == 0,
          width <= YUVConvert.maxDimension, height <= YUVConvert.maxDimension,
          let w32 = Int32(exactly: width),
          let h32 = Int32(exactly: height),
          let need = i420ByteCount(width: width, height: height),
          need <= maxPushBytes, pixelCount == need else {
        throw CoreCallError.failed("\(what): bad frame \(width)x\(height) bytes=\(pixelCount)")
    }
    return (w32, h32)
}

public extension RustCore {
    /// Swift-native (R12 ffi-move-now B1; was `ostmac_av_info`).
    static func avInfo() throws -> AvInfo {
        try CoreLocal.avInfo()
    }

    static func micProbe() throws -> MicProbe {
        try call(ostmac_mic_probe(), as: MicProbe.self)
    }

    /// Blocks ~`seconds` + playback. Call off-main.
    static func micTest(seconds: Int32 = 3) throws -> MicTestResult {
        try call(ostmac_mic_test(seconds), as: MicTestResult.self)
    }

    /// Blocks ~`msecs` while the tone plays. Call off-main.
    static func tonePlay(msecs: Int32 = 1000) throws -> TonePlayResult {
        try call(ostmac_tone_play(msecs), as: TonePlayResult.self)
    }

    /// Swift-native (R12 ffi-move-now B2; was `ostmac_tone_check`).
    static func toneCheck() throws -> ToneCheckResult {
        try CoreLocal.toneCheck()
    }

    static func audioDevices() throws -> AudioDevices {
        try call(ostmac_audio_devices(), as: AudioDevices.self)
    }

    /// Named-device mic test (nil/"" = default). Blocks ~`seconds` + playback. Call off-main.
    static func micTestOn(seconds: Int32 = 3, input: String?, output: String?) throws -> MicTestResult {
        try withOptCString(input) { inPtr in
            try withOptCString(output) { outPtr in
                try call(ostmac_mic_test_on(seconds, inPtr, outPtr), as: MicTestResult.self)
            }
        }
    }

    /// Named-device tone play (nil/"" = default). Blocks ~`msecs`. Call off-main.
    static func tonePlayOn(msecs: Int32 = 1000, output: String?) throws -> TonePlayResult {
        try withOptCString(output) { outPtr in
            try call(ostmac_tone_play_on(msecs, outPtr), as: TonePlayResult.self)
        }
    }

    /// Short mic level sample for a live meter (nil/"" = default).
    /// Never throws for missing hardware (`has_input` tells). Call off-main.
    static func micLevel(msecs: Int32 = 150, input: String?) throws -> MicLevel {
        try withOptCString(input) { inPtr in
            try call(ostmac_mic_level(msecs, inPtr), as: MicLevel.self)
        }
    }

    static func cameraBegin(width: Int32, height: Int32, fps: Int32) throws -> CameraBegin {
        try call(ostmac_camera_begin(width, height, fps), as: CameraBegin.self)
    }

    /// Push one camera frame by pointer+len (no encode; core borrows).
    /// Layout is tightly packed, no strides: I420 planar
    /// (`width*height*3/2` bytes: Y then U then V); NV12 Y plus
    /// interleaved UV (`width*height*3/2`); BGRA `width*height*4`.
    /// `fmt` (case-insensitive): i420|yu12|yuv420|nv12|420v|bgra|32bgra —
    /// anything else is a domain error. 420 formats need even nonzero
    /// dims; frames over 16 MiB are rejected; convert failures count as
    /// drops (`{ok:true}` + stats), never throws. A NULL pointer at zero
    /// length borrows as empty (convert failure → counted drop with
    /// `{ok:true}`, never a crash); NULL with nonzero length is an
    /// error. `fmt` must be valid UTF-8 without embedded NUL (rejected
    /// here before `withCString`). Dims are `Int32(exactly:)`-checked and
    /// the byte count must match the layout exactly; violations throw
    /// before any FFI call.
    static func cameraPush(pixels: Data, width: Int, height: Int, fmt: String) throws -> CameraStats {
        let dims = try validatedPushDims(
            pixelCount: pixels.count, width: width, height: height, fmt: fmt, what: "camera")
        return try fmt.withCheckedCString { fmtPtr in
            try pixels.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                // Empty Data has no base address; core treats len 0 as empty.
                let ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                return try call(
                    ostmac_camera_push_bytes(
                        ptr, pixels.count, dims.0, dims.1, fmtPtr),
                    as: CameraStats.self)
            }
        }
    }

    static func cameraStats() throws -> CameraStats {
        try call(ostmac_camera_stats(), as: CameraStats.self)
    }

    static func cameraEnd() throws {
        struct OkOnly: Decodable { let ok: Bool }
        let _: OkOnly = try call(ostmac_camera_end(), as: OkOnly.self)
    }

    /// Push one decoded remote I420 frame. Dims are
    /// `Int32(exactly:)`-checked, positive, even (4:2:0), display-capped,
    /// and the byte count must equal `w*h*3/2` exactly; violations throw
    /// before any FFI call.
    static func videoPushRemote(i420: Data, width: Int, height: Int) throws {
        struct OkBytes: Decodable { let ok: Bool; let bytes: Int }
        let dims = try validatedRemoteDims(
            pixelCount: i420.count, width: width, height: height, what: "remote")
        let _: OkBytes = try i420.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            try call(
                ostmac_video_push_remote_bytes(
                    buf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    i420.count, dims.0, dims.1),
                as: OkBytes.self)
        }
    }

    /// Drain the latest remote frame. The payload is adopted without
    /// copying (freed back to core when the Data dies). Central poll
    /// contract (`adoptPolledBytes`): 0 = valid absence, 1 = validated
    /// payload, anything else = error with exactly one free. The remote
    /// dims are validated against the adopted byte count (exact I420
    /// size) before the frame is exposed — a mismatch frees via the
    /// adopted Data and throws, never a corrupt `RemoteFrame`.
    static func videoPollRemote() throws -> RemotePoll {
        var w: Int32 = 0
        var h: Int32 = 0
        var out: UnsafeMutablePointer<UInt8>?
        var outLen = 0
        let rc = ostmac_video_poll_remote_bytes(&w, &h, &out, &outLen)
        guard let payload = try adoptPolledBytes(out: out, len: outLen, rc: rc, what: "remote poll") else {
            return RemotePoll(ok: true, frame: nil)
        }
        let wi = Int(w), hi = Int(h)
        guard wi > 0, hi > 0, wi % 2 == 0, hi % 2 == 0,
              wi <= YUVConvert.maxDimension, hi <= YUVConvert.maxDimension,
              let need = i420ByteCount(width: wi, height: hi),
              need == payload.count else {
            throw CoreCallError.failed("remote frame size mismatch")
        }
        return RemotePoll(
            ok: true,
            frame: RemoteFrame(width: wi, height: hi, data: payload))
    }

    static func avBlackIframe() throws -> BlackIframe {
        try call(ostmac_av_black_iframe(), as: BlackIframe.self)
    }

    static func callDryRun() throws -> DryRunResult {
        try call(ostmac_call_dry_run(), as: DryRunResult.self)
    }

    static func callMedia() throws -> LiveMediaPoll {
        try call(ostmac_call_media(), as: LiveMediaPoll.self)
    }

    static func callMediaStop() throws -> LiveMediaPoll {
        try call(ostmac_call_media_stop(), as: LiveMediaPoll.self)
    }

    /// Set live-call mic mute (sticky; stored when idle). Fast, but call
    /// off-main with the other core calls.
    static func callMute(muted: Bool) throws -> MuteResult {
        try call(ostmac_call_mute(muted ? 1 : 0), as: MuteResult.self)
    }

    /// Select the call speaker route (nil/"" = system default). Stored
    /// always; reroutes a live call without dropping audio on failure.
    static func callSpeaker(name: String?) throws -> SpeakerResult {
        try withOptCString(name) { ptr in
            try call(ostmac_call_speaker(ptr), as: SpeakerResult.self)
        }
    }

    /// Push one send-side access unit (raw NALs, no start codes),
    /// framed once; core borrows the bytes.
    static func videoSendPush(nals: [Data]) throws -> SendPushResult {
        guard let framed = NalFraming.encode(nals) else {
            throw CoreCallError.failed("send unit out of limits")
        }
        return try framed.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            try call(
                ostmac_video_send_push_bytes(
                    buf.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    framed.count),
                as: SendPushResult.self)
        }
    }

    /// Drain the newest incoming access unit. NALs slice the adopted
    /// core payload without copying. Central poll contract
    /// (`adoptPolledBytes`): 1 = AU present, 0 = valid absence, anything
    /// else = error with exactly one free. Framing corruption frees via
    /// the adopted Data and throws.
    static func videoPollIncoming() throws -> IncomingPoll {
        var out: UnsafeMutablePointer<UInt8>?
        var outLen = 0
        var dropped: Int32 = 0
        let rc = ostmac_video_poll_incoming_bytes(&out, &outLen, &dropped)
        guard let payload = try adoptPolledBytes(out: out, len: outLen, rc: rc, what: "incoming poll") else {
            return IncomingPoll(ok: true, au: nil, dropped: Int(dropped))
        }
        guard let nals = NalFraming.decode(payload) else {
            throw CoreCallError.failed("incoming framing corrupt")
        }
        return IncomingPoll(ok: true, au: IncomingAu(nals: nals), dropped: Int(dropped))
    }

    /// Offline join check: queued send units through packetize -> SRTP ->
    /// depacketize -> incoming queue. No network/auth/hardware.
    static func liveLoopback() throws -> LoopbackResult {
        try call(ostmac_live_loopback(), as: LoopbackResult.self)
    }
}
