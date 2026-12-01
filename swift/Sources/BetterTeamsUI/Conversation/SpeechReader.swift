// SpeechReader.swift — Read Aloud (C8d, MSG-13/ACC-01): speaks the
// keyboard-selected message (Edit ▸ Speech ▸ Start/Stop Speaking).
// AVSpeechSynthesizer; `testHook` captures text in tests so the suite
// never speaks aloud.
import AVFoundation
import Foundation

/// One shared speaker (Stop cuts the current utterance). The synthesizer
/// delegate clears the retained text when the utterance finishes or is
/// cancelled anywhere (natural completion included), so `speaking` —
/// and the Stop Speaking validation reading it — never sticks on.
@MainActor
public enum SpeechReader {
    private static let synth: AVSpeechSynthesizer = {
        let s = AVSpeechSynthesizer()
        s.delegate = SpeechDelegate.shared
        return s
    }()
    /// Tests set this: text is captured, never spoken.
    public static var testHook: ((String) -> Void)?
    /// The utterance Start Speaking read last (nil after Stop, finish,
    /// or cancel).
    public private(set) static var lastSpoken: String?

    public static var speaking: Bool { lastSpoken != nil }

    public static func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if let hook = testHook {
            lastSpoken = t
            hook(t)
            return
        }
        stopSynth()
        lastSpoken = t
        synth.speak(AVSpeechUtterance(string: t))
    }

    public static func stop() {
        stopSynth()
        speechEnded()
    }

    /// The utterance is over (finish, cancel, Stop): forget the text so
    /// `speaking` clears and Stop Speaking disables.
    static func speechEnded() {
        lastSpoken = nil
    }

    private static func stopSynth() {
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
    }
}

/// Forwards finish/cancel to the reader (the one shared delegate).
private final class SpeechDelegate: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = SpeechDelegate()

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in SpeechReader.speechEnded() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in SpeechReader.speechEnded() }
    }
}
