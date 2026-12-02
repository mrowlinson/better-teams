// TranslationStore.swift — e1-translation lane: per-message translation
// state (bubble-local updates only; cached entries re-render instantly,
// no timeline refresh). Live provider is the on-device Apple Translation
// framework (macOS 15+, session supplied by SwiftUI translationTask);
// tests inject StubMessageTranslator. No network (grep-pinned by test).
import Foundation
import Combine
import Translation

/// One bubble's translation: cached text + visibility toggle.
public struct TranslatedEntry: Equatable, Sendable {
    public enum State: String, Equatable, Sendable {
        case pending
        case translated
        case sameLanguage
        case failed
    }

    /// Translated text (original input when state is .sameLanguage).
    public var text: String
    /// Source language code (detected or provider-reported).
    public var sourceCode: String?
    public var targetCode: String
    /// Input the translation was made from (edit → retranslate).
    public var sourceText: String
    public var state: State
    public var isVisible: Bool

    public init(
        text: String, sourceCode: String? = nil, targetCode: String,
        sourceText: String, state: State, isVisible: Bool = true
    ) {
        self.text = text
        self.sourceCode = sourceCode
        self.targetCode = targetCode
        self.sourceText = sourceText
        self.state = state
        self.isVisible = isVisible
    }
}

/// On-device session hub (macOS 15+): the translationTask modifier in
/// the timeline attaches the live TranslationSession; translate calls
/// await it. Never attached → fail fast (`sessionNotAttached`);
/// re-attach pending after `invalidate` → bounded wait (30 s).
///
/// Every waiter carries its expected target and is resumed exactly
/// once: whichever path (attach / detach / task cancel) removes it
/// from the list first owns the single resume, so a torn-down view
/// or a cancelled wait can never strand or double-resume one.
@available(macOS 15, *)
final class TranslationSessionHub: @unchecked Sendable {
    private final class Waiter {
        let id: UUID
        let target: String
        let cont: CheckedContinuation<TranslationSession, Error>
        init(id: UUID, target: String, cont: CheckedContinuation<TranslationSession, Error>) {
            self.id = id
            self.target = target
            self.cont = cont
        }
    }

    private let lock = NSLock()
    private var session: TranslationSession?
    /// Target the live session was attached for (the store binds each
    /// attach to the target in force at attach time).
    private var boundTarget: String?
    private var everAttached = false
    private var waiters: [Waiter] = []

    /// Attach the live session for `target`, resuming only the waiters
    /// bound to it. Waiters for another target stay queued: their
    /// session has not arrived yet (cancel bounds the wait).
    func attach(_ session: TranslationSession, target: String) {
        lock.lock()
        self.session = session
        self.boundTarget = target
        everAttached = true
        var hit: [Waiter] = []
        waiters = waiters.filter {
            if $0.target == target { hit.append($0); return false }
            return true
        }
        lock.unlock()
        for w in hit { w.cont.resume(returning: session) }
    }

    /// Invalidate on config change (target switch): the live session is
    /// dropped and its target binding cleared. Queued waiters stay —
    /// the next translate awaits the fresh session the new task
    /// provides (bounded by the caller's timeout/cancel).
    func invalidate() {
        lock.lock()
        session = nil
        boundTarget = nil
        lock.unlock()
    }

    /// Detach (host going away): drop the session, forget the
    /// ever-attached fast-path gate, and fail every queued waiter so
    /// nothing strands on a session that will never arrive.
    func detach() {
        lock.lock()
        session = nil
        boundTarget = nil
        everAttached = false
        let pending = waiters
        waiters = []
        lock.unlock()
        for w in pending { w.cont.resume(throwing: TranslationFailure.sessionNotAttached) }
    }

    func current() -> TranslationSession? {
        lock.lock(); defer { lock.unlock() }
        return session
    }

    /// True while a live session is attached (a past attach that was
    /// invalidated or detached reads false).
    var isAttached: Bool {
        lock.lock(); defer { lock.unlock() }
        return session != nil
    }

    /// The session bound to `target`, or the wait for the fresh one.
    /// Cancelling the awaiting task removes its waiter and resumes it
    /// with `CancellationError` — exactly once, never stranded.
    func awaitSession(target: String) async throws -> TranslationSession {
        if let s = current(), boundTargetIfCurrent() == target { return s }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if let s = session, boundTarget == target {
                    lock.unlock()
                    cont.resume(returning: s)
                } else if !everAttached {
                    lock.unlock()
                    cont.resume(throwing: TranslationFailure.sessionNotAttached)
                } else {
                    waiters.append(Waiter(id: id, target: target, cont: cont))
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            guard let i = waiters.firstIndex(where: { $0.id == id }) else {
                lock.unlock()
                return
            }
            let w = waiters.remove(at: i)
            lock.unlock()
            w.cont.resume(throwing: CancellationError())
        }
    }

    private func boundTargetIfCurrent() -> String? {
        lock.lock(); defer { lock.unlock() }
        return session == nil ? nil : boundTarget
    }
}

/// Per-message translation state. One store per timeline (default param,
/// pins/receipts precedent); UserDefaults is the target-lang source of
/// truth so the Settings picker and every store stay in sync.
@MainActor
public final class TranslationStore: ObservableObject {
    /// Cached entries by message id (bubble-local reads only).
    @Published public private(set) var entries: [String: TranslatedEntry] = [:]

    /// Why the most recent translate failed (nil after a success).
    /// `.sessionNotAttached` means the UI never called `attached(_:)`.
    @Published public private(set) var lastFailure: TranslationFailure?

    /// Target language code (UserDefaults-backed, default = system).
    /// A switch invalidates the live session (the timeline attaches a
    /// fresh one for the new target) and retires in-flight translates:
    /// their responses land against a stale generation and are dropped
    /// instead of overwriting the new target's entries.
    @Published public var targetLanguageCode: String {
        didSet {
            defaults.set(targetLanguageCode, forKey: MessageTranslation.targetDefaultsKey)
            translateGeneration &+= 1
            if #available(macOS 15, *) {
                (hub as? TranslationSessionHub)?.invalidate()
            }
        }
    }

    /// Bumped on every target switch; an async translate whose captured
    /// generation no longer matches drops its response (stale target or
    /// stale session) instead of writing it over the new target's entry.
    private var translateGeneration = 0

    private let defaults: UserDefaults
    private let providerOverride: MessageTranslator?
    /// Per-store availability injection (nil = read the global gate).
    /// Lets tests isolate availability per store instead of flipping
    /// the process-wide `MessageTranslation.availabilityOverride`.
    private let availability: Bool?
    /// Type-erased TranslationSessionHub (macOS 15+): AnyObject so this
    /// ungated store loads on macOS 14 (cast only inside #available).
    private var hub: AnyObject?
    private var defaultsObserver: NSObjectProtocol?

    public init(
        provider: MessageTranslator? = nil,
        defaults: UserDefaults = .standard,
        availability: Bool? = nil
    ) {
        self.providerOverride = provider
        self.defaults = defaults
        self.availability = availability
        self.targetLanguageCode =
            defaults.string(forKey: MessageTranslation.targetDefaultsKey)
                ?? MessageTranslation.defaultTargetCode()
        if #available(macOS 15, *) {
            self.hub = TranslationSessionHub()
        }
        self.defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults,
            queue: .main
        ) { [weak self] _ in
            // queue: .main runs this block on the main thread, so
            // main-actor isolation provably holds (no hop, same timing).
            MainActor.assumeIsolated {
                guard let self else { return }
                // Adopt external writes (Settings picker); ignore removals
                // (test teardown) so the default survives.
                if let code = self.defaults.string(
                    forKey: MessageTranslation.targetDefaultsKey),
                    code != self.targetLanguageCode
                {
                    self.targetLanguageCode = code
                }
            }
        }
    }

    deinit {
        if let o = defaultsObserver {
            NotificationCenter.default.removeObserver(o)
        }
    }

    // MARK: - Reads

    /// This bubble's entry (nil = never translated).
    public func entry(for messageID: String) -> TranslatedEntry? {
        entries[messageID]
    }

    /// Validated read for the render/menu paths: the entry only when it
    /// still belongs to this target and this input. A message edit or a
    /// target switch otherwise leaves a stale entry that must not paint
    /// (toggle/translate re-derive it on demand).
    public func entry(for message: ChatMessage) -> TranslatedEntry? {
        guard let e = entries[message.id],
              e.targetCode == targetLanguageCode,
              e.sourceText == MessageTranslation.inputText(for: message)
        else { return nil }
        return e
    }

    // MARK: - Writes

    /// Menu action: translate, toggle visibility, or retry a failure.
    /// A cached entry only flips visibility when it still belongs to
    /// this target and this input — a target switch or an edit
    /// retranslates instead of showing a stale entry.
    public func toggle(_ message: ChatMessage) async {
        if let e = entries[message.id] {
            switch e.state {
            case .failed:
                await translate(message)
            case .pending:
                // A pending entry for another target is orphaned (its
                // response drops on the generation gate) — restart it;
                // a live one just shows the quiet caption.
                if e.targetCode != targetLanguageCode {
                    await translate(message)
                }
                break
            case .translated, .sameLanguage:
                let input = MessageTranslation.inputText(for: message)
                if e.targetCode == targetLanguageCode, e.sourceText == input {
                    var next = e
                    next.isVisible.toggle()
                    entries[message.id] = next
                } else {
                    await translate(message)
                }
            }
            return
        }
        await translate(message)
    }

    /// Translate one bubble (cache-aware, same-language no-op).
    public func translate(_ message: ChatMessage) async {
        let input = MessageTranslation.inputText(for: message)
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = targetLanguageCode
        guard availability ?? MessageTranslation.isAvailable else {
            entries[message.id] = TranslatedEntry(
                text: "", targetCode: target, sourceText: input,
                state: .failed)
            lastFailure = .unavailable
            return
        }
        guard !trimmed.isEmpty else { return }
        // Cache hit: same target + same input re-renders instantly.
        if let e = entries[message.id], e.targetCode == target,
           e.sourceText == input, e.state == .translated || e.state == .sameLanguage
        {
            var next = e
            next.isVisible = true
            entries[message.id] = next
            return
        }
        let detected = MessageTranslation.detectedLanguage(for: input)
        if let detected, MessageTranslation.sameLanguage(detected, target) {
            entries[message.id] = TranslatedEntry(
                text: input, sourceCode: detected, targetCode: target,
                sourceText: input, state: .sameLanguage)
            return
        }
        // Quiet inline pending (caption text only — never a spinner).
        entries[message.id] = TranslatedEntry(
            text: "", sourceCode: detected, targetCode: target,
            sourceText: input, state: .pending)
        let gen = translateGeneration
        do {
            let out: TranslatedText
            if let provider = providerOverride {
                out = try await provider.translate(
                    input, from: detected, to: target)
            } else if #available(macOS 15, *) {
                out = try await appleTranslate(
                    input, source: detected, target: target)
            } else {
                throw TranslationFailure.unavailable
            }
            // A target switch retired this translate while it was in
            // flight: drop the stale response (bound to the old
            // target/source/generation), never write it over the new
            // target's entry.
            guard gen == translateGeneration else { return }
            entries[message.id] = TranslatedEntry(
                text: out.text, sourceCode: out.sourceCode ?? detected,
                targetCode: target, sourceText: input, state: .translated)
            lastFailure = nil
        } catch {
            guard gen == translateGeneration else { return }
            entries[message.id] = TranslatedEntry(
                text: "", sourceCode: detected, targetCode: target,
                sourceText: input, state: .failed)
            lastFailure = (error as? TranslationFailure)
                ?? .provider(error.localizedDescription)
        }
    }

    // MARK: - Apple on-device provider (macOS 15+)

    /// Live translation through the attached TranslationSession.
    /// On-device only (downloaded models); airplane-mode green.
    @available(macOS 15, *)
    private func appleTranslate(
        _ text: String, source: String?, target: String
    ) async throws -> TranslatedText {
        guard let hub = hub as? TranslationSessionHub else {
            throw TranslationFailure.unavailable
        }
        let session = try await withThrowingTaskGroup(of: TranslationSession.self) { group in
            group.addTask { try await hub.awaitSession(target: target) }
            group.addTask {
                try await Task.sleep(for: .seconds(30))
                throw TranslationFailure.provider("translation session timed out")
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
        let response = try await session.translate(text)
        return TranslatedText(
            text: response.targetText,
            sourceCode: source ?? response.sourceLanguage.minimalIdentifier)
    }

    /// True while the UI's session is attached (`attached(_:)`). A
    /// switch or detach drops it (reads false) until the fresh session
    /// lands; until the first attach live translates fail immediately
    /// with `.sessionNotAttached`.
    public var isSessionAttached: Bool {
        guard #available(macOS 15, *) else { return false }
        return (hub as? TranslationSessionHub)?.isAttached ?? false
    }

    /// Called by the timeline's translationTask with the live session.
    /// The session is bound to the target in force at attach time, so
    /// waiters for a previous target are never resumed with it.
    @available(macOS 15, *)
    public func attached(_ session: TranslationSession) {
        (hub as? TranslationSessionHub)?.attach(session, target: targetLanguageCode)
    }

    /// Called when the host goes away: drops the live session and fails
    /// queued waiters fast instead of stranding them on a session that
    /// will never arrive.
    @available(macOS 15, *)
    public func detached() {
        (hub as? TranslationSessionHub)?.detach()
    }

    /// Account boundary (switch/logout): drops cached entries and the
    /// last failure, and retires in-flight translates — their responses
    /// land against a stale generation and are dropped instead of
    /// overwriting the new account's entries (message §5 row 1).
    public func resetForAccount() {
        entries = [:]
        lastFailure = nil
        translateGeneration &+= 1
        if #available(macOS 15, *) {
            (hub as? TranslationSessionHub)?.invalidate()
        }
    }

    /// Session target for the timeline's translationTask (re-evaluated
    /// when the published target changes → fresh session per language).
    @available(macOS 15, *)
    public var sessionTarget: Locale.Language {
        Locale.Language(identifier: targetLanguageCode)
    }
}

// MARK: - Timeline wiring

