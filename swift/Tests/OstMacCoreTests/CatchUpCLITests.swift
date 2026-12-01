// CatchUpCLITests.swift — om-catchup-cli lane: opencode-CLI provider
// path. Mock CLI runner seam (never spawns); one test per mode:
// success/parse, CLI missing, auth expiry, timeout, bad output,
// plus provider select (CLI default, CLI-only even with a key set).
import XCTest

@testable import OstMacCore

@MainActor
final class CatchUpCLITests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "test-catchup-cli-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        // S9: the CLI provider executes only behind the hidden key.
        defaults.set(true, forKey: CatchUp.deprecatedProvidersKey)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func thread(_ n: Int) -> [ChatMessage] {
        (1 ... n).map {
            ChatMessage(
                id: "m\($0)", sender: "User \($0 % 3)",
                timestamp: "2026-09-23T09:0\($0 % 10):00Z",
                content: "message number \($0)")
        }
    }

    private func cliStore(
        direct: CatchUpCannedTransport,
        runner: CatchUpMockCLIRunner
    ) -> CatchUpStore {
        CatchUpStore(
            transport: direct,
            cliTransport: OpenCodeCLICatchUpTransport(runner: runner),
            defaults: defaults,
            keyStore: CatchUpMemoryKeyStore())
    }

    func testCLIArgumentsShape() {
        // Flags only: the prompt travels on stdin, never argv (ps-visible).
        let args = CatchUpCLI.arguments(model: "m1")
        XCTAssertEqual(args, ["run", "--format", "json", "--model", "m1"])
    }

    func testParseOutputFindsLastAssistantMessage() throws {
        let stdout = """
        {"type":"message","role":"user","content":"ignore me"}
        {"type":"message","role":"assistant","content":"TL;DR: cli works."}
        """
        XCTAssertEqual(try CatchUpCLI.parseOutput(stdout), "TL;DR: cli works.")
    }

    func testParseOutputRejectsNonJSON() {
        XCTAssertThrowsError(try CatchUpCLI.parseOutput("THIS IS NOT JSON {{{")) { error in
            XCTAssertEqual(error as? CatchUpError, .cliBadOutput)
        }
    }

    func testNoKeyRoutesToCLIDefault() async {
        let direct = CatchUpCannedTransport(stub: "SHOULD NOT APPEAR")
        let runner = CatchUpMockCLIRunner(result: CatchUpCLIResult(
            stdout: #"{"type":"message","role":"assistant","content":"TL;DR: cli works."}"#,
            stderr: "", exitCode: 0))
        let store = cliStore(direct: direct, runner: runner)
        store.adopt(CatchUpConfig(provider: .openCodeCLI, enabled: true, apiKey: ""))
        await store.summarize(messages: thread(25))
        XCTAssertTrue(direct.prompts.isEmpty)
        XCTAssertEqual(runner.calls.count, 1)
        XCTAssertEqual(runner.calls[0].model, "opencode/muse-spark-1.3-contributor-free")
        XCTAssertTrue(runner.calls[0].prompt.contains("TL;DR"))
        XCTAssertEqual(store.state, .loaded("TL;DR: cli works."))
    }

    func testKeyConfiguredStillUsesCLIOnly() async {
        // om-catchup-fallback: CLI-selected => CLI ONLY. A configured
        // key no longer reroutes to HTTPS; it is only used when a
        // direct provider is selected.
        let direct = CatchUpCannedTransport(stub: "SHOULD NOT APPEAR")
        let runner = CatchUpMockCLIRunner(result: CatchUpCLIResult(
            stdout: #"{"content":"TL;DR: cli works."}"#, stderr: "", exitCode: 0))
        let store = cliStore(direct: direct, runner: runner)
        store.adopt(CatchUpConfig(provider: .openCodeCLI, enabled: true, apiKey: "k"))
        await store.summarize(messages: thread(25))
        XCTAssertTrue(direct.prompts.isEmpty)
        XCTAssertEqual(runner.calls.count, 1)
        XCTAssertEqual(store.state, .loaded("TL;DR: cli works."))
    }

    func testCLIMissingSurfacesFailed() async {
        let direct = CatchUpCannedTransport(stub: "SHOULD NOT APPEAR")
        let runner = CatchUpMockCLIRunner(failure: CatchUpError.cliMissing)
        let store = cliStore(direct: direct, runner: runner)
        store.adopt(CatchUpConfig(provider: .openCodeCLI, enabled: true, apiKey: ""))
        await store.summarize(messages: thread(25))
        XCTAssertTrue(direct.prompts.isEmpty)
        XCTAssertEqual(store.state, .failed(CatchUpError.cliMissing.message))
    }

    func testCLIAuthExpirySurfacesFailed() async {
        let direct = CatchUpCannedTransport(stub: "SHOULD NOT APPEAR")
        let runner = CatchUpMockCLIRunner(result: CatchUpCLIResult(
            stdout: "", stderr: "error: not authenticated, run `opencode auth login`", exitCode: 1))
        let store = cliStore(direct: direct, runner: runner)
        store.adopt(CatchUpConfig(provider: .openCodeCLI, enabled: true, apiKey: ""))
        await store.summarize(messages: thread(25))
        XCTAssertTrue(direct.prompts.isEmpty)
        XCTAssertEqual(store.state, .failed(CatchUpError.cliAuthExpired.message))
    }

    func testCLITimeoutSurfacesFailed() async {
        let direct = CatchUpCannedTransport(stub: "SHOULD NOT APPEAR")
        let runner = CatchUpMockCLIRunner(failure: CatchUpError.cliTimeout)
        let store = cliStore(direct: direct, runner: runner)
        store.adopt(CatchUpConfig(provider: .openCodeCLI, enabled: true, apiKey: ""))
        await store.summarize(messages: thread(25))
        XCTAssertTrue(direct.prompts.isEmpty)
        XCTAssertEqual(store.state, .failed(CatchUpError.cliTimeout.message))
    }

    func testCLIBadOutputSurfacesFailed() async {
        let direct = CatchUpCannedTransport(stub: "SHOULD NOT APPEAR")
        let runner = CatchUpMockCLIRunner(result: CatchUpCLIResult(
            stdout: "THIS IS NOT JSON {{{", stderr: "", exitCode: 0))
        let store = cliStore(direct: direct, runner: runner)
        store.adopt(CatchUpConfig(provider: .openCodeCLI, enabled: true, apiKey: ""))
        await store.summarize(messages: thread(25))
        XCTAssertTrue(direct.prompts.isEmpty)
        XCTAssertEqual(store.state, .failed(CatchUpError.cliBadOutput.message))
    }

    // MARK: - om-catchup-clifix: qualified CLI model id

    func testCLIDefaultModelIsQualified() {
        // `opencode run` rejects the bare id (exit 1 +
        // {"type":"error",...}); only provider/model succeeds.
        XCTAssertEqual(
            CatchUpProvider.openCodeCLI.defaultModel,
            "opencode/muse-spark-1.3-contributor-free")
        XCTAssertEqual(
            CatchUpConfig(provider: .openCodeCLI).model, "opencode/muse-spark-1.3-contributor-free")
    }

    func testSelectProviderCLIPreloadsQualifiedModel() {
        let direct = CatchUpCannedTransport(stub: "ok")
        let runner = CatchUpMockCLIRunner()
        let store = cliStore(direct: direct, runner: runner)
        store.selectProvider(.openCodeCLI)
        XCTAssertEqual(store.config.model, "opencode/muse-spark-1.3-contributor-free")
    }

    // MARK: - om-catchup-clifix: type:text parts + type:error blobs

    func testParseOutputFindsTextPart() throws {
        // Live `opencode run --format json` shape (probed 2026-09-24).
        let stdout = """
        {"type":"step_start","part":{"type":"step-start"}}
        {"type":"text","part":{"type":"text","text":"Hi, great to meet you."}}
        {"type":"step_finish","part":{"type":"step-finish","reason":"stop"}}
        """
        XCTAssertEqual(try CatchUpCLI.parseOutput(stdout), "Hi, great to meet you.")
    }

    func testParseOutputTypeErrorThrowsServerWithMessage() {
        let stdout = """
        {"type":"error","error":{"name":"UnknownError","data":{"message":"Unexpected server error. Check server logs for details."}}}
        """
        XCTAssertThrowsError(try CatchUpCLI.parseOutput(stdout)) { error in
            guard case let .server(detail) = error as? CatchUpError else {
                return XCTFail("expected .server, got \(error)")
            }
            XCTAssertTrue(detail.contains("Unexpected server error"))
        }
    }

    // MARK: - review-ai2 (I5): auth sniffing is phrase-based

    func testAuthSniffRejectsBareAuthSubstring() {
        // "Author"/"authentic" contain "auth" but are not auth failures.
        XCTAssertFalse(CatchUpCLI.isAuthFailure(
            stderr: "Author of the message: authentic voices", stdout: ""))
        XCTAssertFalse(CatchUpCLI.isAuthFailure(
            stderr: "exit 1", stdout: "login screen snapshot saved"))
    }

    func testAuthSniffKeepsTrueFailures() {
        XCTAssertTrue(CatchUpCLI.isAuthFailure(
            stderr: "error: not authenticated, run `opencode auth login`", stdout: ""))
        XCTAssertTrue(CatchUpCLI.isAuthFailure(
            stderr: "HTTP 401", stdout: ""))
        XCTAssertTrue(CatchUpCLI.isAuthFailure(
            stderr: "", stdout: "invalid api key"))
        XCTAssertTrue(CatchUpCLI.isAuthFailure(
            stderr: "session expired", stdout: ""))
    }

    // MARK: - review-ai2 (I5): live drain + cancellation (PATH seam)

    /// Install a fake `opencode` at the head of PATH (restored after).
    /// Returns the dir holding the fake.
    private func installFakeOpenCode(script: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-opencode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let exe = dir.appendingPathComponent("opencode")
        try "#!/bin/sh\n\(script)\n".write(
            to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: exe.path)
        let old = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PATH", "\(dir.path):\(old)", 1)
        return old
    }

    private func restorePATH(_ old: String, dirPrefix: String) {
        setenv("PATH", old, 1)
        if let dir = try? FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory,
            includingPropertiesForKeys: nil)
            .first(where: { $0.lastPathComponent.hasPrefix(dirPrefix) })
        {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// 300KB stdout + 200KB stderr: the child would block on full pipes
    /// if the parent waited for exit before reading.
    func testLargeOutputDrainsConcurrently() async throws {
        let old = try installFakeOpenCode(script: "jot -s '' -b B 300000\njot -s '' -b C 200000 >&2")
        defer { restorePATH(old, dirPrefix: "fake-opencode-") }
        let runner = ProcessCatchUpCLIRunner()
        let res = try await runner.run(model: "m", prompt: "p", timeoutSeconds: 10)
        XCTAssertEqual(res.exitCode, 0)
        XCTAssertGreaterThanOrEqual(res.stdout.count, 300_000)
        XCTAssertGreaterThanOrEqual(res.stderr.count, 200_000)
    }

    /// The prompt travels on stdin; argv carries flags only (a `ps`
    /// listing must never show conversation text).
    func testPromptTravelsOnStdinNeverArgv() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-opencode-argv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let argvFile = dir.appendingPathComponent("argv.txt").path
        let stdinFile = dir.appendingPathComponent("stdin.txt").path
        let exe = dir.appendingPathComponent("opencode")
        try """
        #!/bin/sh
        echo "$*" > "\(argvFile)"
        cat > "\(stdinFile)"
        echo '{"type":"message","role":"assistant","content":"SUMMARY: stdin ok"}'
        """.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        let oldPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PATH", "\(dir.path):\(oldPath)", 1)
        defer { setenv("PATH", oldPath, 1) }
        let prompt = "MARKER-secret-transcript-PROMPT-xyz"
        let runner = ProcessCatchUpCLIRunner()
        let res = try await runner.run(model: "m", prompt: prompt, timeoutSeconds: 10)
        XCTAssertEqual(res.exitCode, 0)
        let argv = (try? String(contentsOfFile: argvFile, encoding: .utf8)) ?? ""
        XCTAssertFalse(argv.contains("MARKER-secret-transcript-PROMPT-xyz"), "prompt must not appear in argv: \(argv)")
        let stdin = (try? String(contentsOfFile: stdinFile, encoding: .utf8)) ?? ""
        XCTAssertEqual(stdin, prompt, "prompt must arrive whole on stdin")
        XCTAssertEqual(res.stdout.contains("SUMMARY: stdin ok"), true)
    }

    /// Cancelling the run task must terminate the child and surface
    /// cancellation, not swallow it until the timeout.
    func testCancellationTerminatesChild() async throws {
        let old = try installFakeOpenCode(script: "sleep 30")
        defer { restorePATH(old, dirPrefix: "fake-opencode-") }
        let runner = ProcessCatchUpCLIRunner()
        let task = Task {
            try await runner.run(model: "m", prompt: "p", timeoutSeconds: 4)
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        let start = ProcessInfo.processInfo.systemUptime
        do {
            let res = try await task.value
            XCTFail("expected cancellation, got exit \(res.exitCode)")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 4)
    }

    func testErrorMessageExtraction() {
        XCTAssertEqual(
            CatchUpCLI.errorMessage(in: #"{"type":"error","error":{"name":"N","data":{"message":"M"}}}"#),
            "M")
        // Fallbacks: error.message, then error.name.
        XCTAssertEqual(
            CatchUpCLI.errorMessage(in: #"{"type":"error","error":{"message":"M2"}}"#),
            "M2")
        XCTAssertEqual(
            CatchUpCLI.errorMessage(in: #"{"type":"error","error":{"name":"N3"}}"#),
            "N3")
        XCTAssertNil(CatchUpCLI.errorMessage(in: #"{"content":"ok"}"#))
        XCTAssertNil(CatchUpCLI.errorMessage(in: ""))
    }

    func testCLIFailureSurfacesStdoutAndStderr() async {
        let direct = CatchUpCannedTransport(stub: "SHOULD NOT APPEAR")
        let runner = CatchUpMockCLIRunner(result: CatchUpCLIResult(
            stdout: #"{"type":"error","error":{"name":"N","data":{"message":"bad model"}}}"#,
            stderr: "warn: something",
            exitCode: 1))
        let store = cliStore(direct: direct, runner: runner)
        store.adopt(CatchUpConfig(provider: .openCodeCLI, enabled: true, apiKey: ""))
        await store.summarize(messages: thread(25))
        XCTAssertTrue(direct.prompts.isEmpty)
        guard case let .failed(detail) = store.state else {
            return XCTFail("expected .failed, got \(store.state)")
        }
        XCTAssertTrue(detail.contains("bad model"), detail)
        XCTAssertTrue(detail.contains("warn: something"), detail)
    }

    func testCLIFailureStdoutOnlyKeepsCLIMessage() async {
        // Bare-model-id shape: exit 1, stderr empty, error blob on
        // stdout. Must not collapse to opaque "exit 1".
        let direct = CatchUpCannedTransport(stub: "SHOULD NOT APPEAR")
        let runner = CatchUpMockCLIRunner(result: CatchUpCLIResult(
            stdout: #"{"type":"error","error":{"name":"UnknownError","data":{"message":"Unexpected server error."}}}"#,
            stderr: "",
            exitCode: 1))
        let store = cliStore(direct: direct, runner: runner)
        store.adopt(CatchUpConfig(provider: .openCodeCLI, enabled: true, apiKey: ""))
        await store.summarize(messages: thread(25))
        guard case let .failed(detail) = store.state else {
            return XCTFail("expected .failed, got \(store.state)")
        }
        XCTAssertTrue(detail.contains("Unexpected server error"), detail)
    }
}
