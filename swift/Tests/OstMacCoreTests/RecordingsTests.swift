// RecordingsTests.swift — om-recordings lane: wire decode, ViewModel, demo.
import AVKit
import XCTest

@testable import OstMacCore

@MainActor
final class RecordingsTests: XCTestCase {
    // MARK: - Fixtures

    nonisolated static func listJSON() -> Data {
        """
        {"ok":true,"recordings":[
          {"id":"r1","name":"Weekly Sync-20260924.mp4","size":48211300,
           "mime":"video/mp4","web_url":"https://x/r1",
           "download_url":"https://x/dl1","drive_id":"d1",
           "created":"2026-09-24T09:00:00Z",
           "modified":"2026-09-24T10:00:00Z",
           "duration_ms":3723000,"source":"OneDrive"},
          {"id":"r2","name":"Q3 Review.mp4","size":128440100,
           "source":"Engineering > #general"}
        ]}
        """.data(using: .utf8)!
    }

    nonisolated static func searchJSON() -> Data {
        """
        {"ok":true,"query":"sync","recordings":[
          {"id":"r1","name":"Weekly Sync-20260924.mp4","size":48211300,
           "duration_ms":3723000,"source":"OneDrive"}
        ]}
        """.data(using: .utf8)!
    }

    nonisolated static func items() -> [RecordingItem] {
        try! JSONDecoder().decode(RecordingsResponse.self, from: listJSON()).recordings
    }

    static func model(
        list: @escaping RecordingsViewModel.ListFetcher,
        search: @escaping RecordingsViewModel.SearchFetcher =
            { q in RecordingsSearchResponse(ok: true, query: q, recordings: []) },
        download: @escaping RecordingsViewModel.DownloadFetcher =
            { _, _, dest in dest },
        opened: Box<[String]>? = nil
    ) -> RecordingsViewModel {
        RecordingsViewModel(
            listFetcher: list,
            searchFetcher: search,
            downloadFetcher: download,
            playerFactory: { _ in AVPlayer() },
            openURL: {
                opened?.value.append($0.absoluteString)
                return true
            })
    }

    /// Main-actor test box (fetchers hop threads; NSLock keeps it safe).
    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var inner: T
        init(_ v: T) { inner = v }
        var value: T {
            get { lock.withLock { inner } }
            set { lock.withLock { inner = newValue } }
        }
    }

    func waitFor(
        _ cond: @escaping @MainActor () -> Bool,
        timeout: TimeInterval = 5
    ) async -> Bool {
        await TestWait.until(ceiling: max(timeout, TestWait.hangCeiling)) { cond() }
    }

    // MARK: - Decode

    func testListResponseDecodesRows() throws {
        let resp = try JSONDecoder().decode(
            RecordingsResponse.self, from: Self.listJSON())
        XCTAssertEqual(resp.recordings.count, 2)
        let r = resp.recordings[0]
        XCTAssertEqual(r.name, "Weekly Sync-20260924.mp4")
        XCTAssertEqual(r.duration_ms, 3_723_000)
        XCTAssertEqual(r.source, "OneDrive")
        XCTAssertEqual(r.sizeLabel, "48.2 MB")
        XCTAssertEqual(r.durationLabel, "1:02:03")
        XCTAssertEqual(r.iconName, "film")
        // Sparse rows decode (all optionals missing but source).
        XCTAssertNil(resp.recordings[1].duration_ms)
        XCTAssertEqual(resp.recordings[1].detailLine, "")
    }

    func testSearchResponseDecodesRows() throws {
        let resp = try JSONDecoder().decode(
            RecordingsSearchResponse.self, from: Self.searchJSON())
        XCTAssertEqual(resp.query, "sync")
        XCTAssertEqual(resp.recordings.count, 1)
        XCTAssertEqual(resp.recordings[0].durationLabel, "1:02:03")
    }

    func testDurationLabelMatrix() {
        XCTAssertEqual(RecordingItem.durationLabel(0), "0:00")
        XCTAssertEqual(RecordingItem.durationLabel(43_000), "0:43")
        XCTAssertEqual(RecordingItem.durationLabel(754_000), "12:34")
        XCTAssertEqual(RecordingItem.durationLabel(3_723_000), "1:02:03")
    }

    func testDisplayDateFallsBackToRaw() {
        XCTAssertEqual(
            RecordingItem.displayDate("2026-09-24T10:00:00Z"), "Sep 24, 2026")
        XCTAssertEqual(RecordingItem.displayDate("not-a-date"), "not-a-date")
    }

    // MARK: review-misc4 group 3 (shared ISO parser)

    /// Fractional-second stamps parse (the plain-only formatter
    /// dropped them to raw text).
    func testDisplayDateParsesFractionalSeconds() {
        XCTAssertEqual(
            RecordingItem.displayDate("2026-09-24T10:00:00.1234567Z"), "Sep 24, 2026")
    }

    // MARK: - Load

    func testLoadPopulatesRows() async throws {
        let m = Self.model(list: {
            try JSONDecoder().decode(
                RecordingsResponse.self, from: Self.listJSON())
        })
        await m.load()
        XCTAssertEqual(m.state, .loaded)
        XCTAssertEqual(m.items.count, 2)
    }

    func testLoadEmptyYieldsEmpty() async {
        let m = Self.model(list: { RecordingsResponse(ok: true, recordings: []) })
        await m.load()
        XCTAssertEqual(m.state, .empty)
    }

    func testLoadFailureSurfacesError() async {
        let m = Self.model(list: { throw CoreCallError.failed("signed out") })
        await m.load()
        XCTAssertEqual(m.state, .error("signed out"))
    }

    // MARK: - Search

    func testSearchReplacesRows() async throws {
        let m = Self.model(
            list: {
                try JSONDecoder().decode(
                    RecordingsResponse.self, from: Self.listJSON())
            },
            search: { q in
                try JSONDecoder().decode(
                    RecordingsSearchResponse.self, from: Self.searchJSON())
            })
        await m.load()
        await m.search(query: "sync")
        XCTAssertTrue(m.isSearchResults)
        XCTAssertEqual(m.lastQuery, "sync")
        XCTAssertEqual(m.items.count, 1)
        XCTAssertEqual(m.state, .loaded)
    }

    func testBlankSearchRestoresListWithoutCore() async throws {
        let calls = Box(0)
        let m = Self.model(
            list: {
                try JSONDecoder().decode(
                    RecordingsResponse.self, from: Self.listJSON())
            },
            search: { q in
                calls.value += 1
                return RecordingsSearchResponse(
                    ok: true, query: q, recordings: [])
            })
        await m.load()
        await m.search(query: "sync")
        XCTAssertTrue(m.isSearchResults)
        await m.search(query: "   ")
        XCTAssertFalse(m.isSearchResults)
        XCTAssertEqual(m.items.count, 2)
        XCTAssertEqual(calls.value, 1) // blank never touches core
    }

    func testSearchFailureKeepsRowsAndSurfacesError() async throws {
        let m = Self.model(
            list: {
                try JSONDecoder().decode(
                    RecordingsResponse.self, from: Self.listJSON())
            },
            search: { _ in throw CoreCallError.failed("drive 403") })
        await m.load()
        await m.search(query: "sync")
        XCTAssertEqual(m.items.count, 2) // rows kept
        XCTAssertEqual(m.searchError, "drive 403")
        XCTAssertFalse(m.isSearching)
    }

    func testClearSearchRestoresList() async throws {
        let m = Self.model(
            list: {
                try JSONDecoder().decode(
                    RecordingsResponse.self, from: Self.listJSON())
            },
            search: { q in
                RecordingsSearchResponse(ok: true, query: q, recordings: [])
            })
        await m.load()
        await m.search(query: "zzz-no-hits")
        XCTAssertEqual(m.state, .empty)
        m.clearSearch()
        XCTAssertFalse(m.isSearchResults)
        XCTAssertEqual(m.items.count, 2)
        XCTAssertEqual(m.state, .loaded)
    }

    // MARK: - Playback

    func testPlayStreamsDownloadURL() async throws {
        let downloads = Box(0)
        let m = Self.model(
            list: {
                try JSONDecoder().decode(
                    RecordingsResponse.self, from: Self.listJSON())
            },
            download: { _, _, dest in
                downloads.value += 1
                return dest
            })
        await m.load()
        m.play(m.items[0]) // carries download_url
        let ok = await waitFor { m.playback == .playing }
        XCTAssertTrue(ok)
        XCTAssertEqual(m.playURL?.absoluteString, "https://x/dl1")
        XCTAssertEqual(downloads.value, 0) // streamed, not downloaded
        XCTAssertNotNil(m.player)
    }

    func testPlayDownloadsWhenURLExpired() async throws {
        let m = Self.model(
            list: {
                var items = Self.items()
                // Expired URL + known drive: files-stack fallback.
                items[1] = RecordingItem(
                    id: "r2", name: "Q3 Review.mp4", drive_id: "d9")
                return RecordingsResponse(ok: true, recordings: items)
            },
            download: { drive, item, dest in
                XCTAssertEqual(drive, "d9")
                XCTAssertEqual(item, "r2")
                return "/tmp/om-test-\(item).mp4"
            })
        await m.load()
        m.play(m.items[1])
        let ok = await waitFor { m.playback == .playing }
        XCTAssertTrue(ok)
        XCTAssertEqual(m.playURL?.path, "/tmp/om-test-r2.mp4")
    }

    func testPlayWithoutURLOrDriveFails() async throws {
        let m = Self.model(list: {
            try JSONDecoder().decode(
                RecordingsResponse.self, from: Self.listJSON())
        })
        await m.load()
        m.play(m.items[1]) // no download_url, no drive_id
        let ok = await waitFor {
            if case .failed = m.playback { return true }
            return false
        }
        XCTAssertTrue(ok)
        XCTAssertNil(m.player)
    }

    func testSupersededPlayDropsFirst() async throws {
        let gate = DispatchSemaphore(value: 0)
        let aEntered = Box<Bool>(false)
        let m = Self.model(
            list: {
                RecordingsResponse(ok: true, recordings: [
                    RecordingItem(id: "a", name: "a.mp4", drive_id: "d"),
                    RecordingItem(id: "b", name: "b.mp4", drive_id: "d"),
                ])
            },
            download: { _, item, _ in
                if item == "a" { aEntered.value = true; gate.wait() } // first stalls…
                return "/tmp/om-test-\(item).mp4"
            })
        await m.load()
        m.play(m.items[0])
        // First download must be in flight (stalled) before the second play.
        let stalled = await waitFor({ aEntered.value })
        XCTAssertTrue(stalled)
        m.play(m.items[1]) // …second wins before it lands
        gate.signal()
        let ok = await waitFor { m.playback == .playing }
        XCTAssertTrue(ok)
        XCTAssertEqual(m.playURL?.path, "/tmp/om-test-b.mp4")
    }

    // MARK: review-misc2 group 3 (split generations, identity, item end)

    func testSearchDoesNotStrandPlayback() async throws {
        let gate = DispatchSemaphore(value: 0)
        let m = Self.model(
            list: {
                RecordingsResponse(ok: true, recordings: [
                    RecordingItem(id: "a", name: "a.mp4", drive_id: "d"),
                ])
            },
            search: { q in
                RecordingsSearchResponse(ok: true, query: q, recordings: [
                    RecordingItem(id: "a", name: "a.mp4", drive_id: "d"),
                ])
            },
            download: { _, item, _ in
                gate.wait()
                return "/tmp/om-test-\(item).mp4"
            })
        await m.load()
        m.play(m.items[0])
        let loading = await TestWait.until(ceiling: 5) { m.playback == .loading }
        XCTAssertTrue(loading)
        // A search resolving mid-play clears its own flag and leaves
        // the play alone (split generations: no cross-invalidation).
        await m.search(query: "a")
        XCTAssertFalse(m.isSearching)
        XCTAssertTrue(m.isSearchResults)
        gate.signal()
        let playing = await TestWait.until(ceiling: 5) { m.playback == .playing }
        XCTAssertTrue(playing)
        XCTAssertEqual(m.playURL?.path, "/tmp/om-test-a.mp4")
    }

    func testClosePlayerInvalidatesPendingPlay() async throws {
        let gate = DispatchSemaphore(value: 0)
        let m = Self.model(
            list: {
                RecordingsResponse(ok: true, recordings: [
                    RecordingItem(id: "a", name: "a.mp4", drive_id: "d"),
                ])
            },
            download: { _, item, _ in
                gate.wait()
                return "/tmp/om-test-\(item).mp4"
            })
        await m.load()
        m.play(m.items[0])
        let loading = await TestWait.until(ceiling: 5) { m.playback == .loading }
        XCTAssertTrue(loading)
        m.closePlayer()
        gate.signal()
        // No player may start after the close (short ceiling: the bug
        // would publish within a hop; green waits it out).
        let started = await TestWait.until(ceiling: 2) { m.player != nil }
        XCTAssertFalse(started)
        XCTAssertEqual(m.playback, .idle)
        XCTAssertNil(m.selectedID)
    }

    func testReselectWithoutPlayDropsPendingPlay() async throws {
        let gate = DispatchSemaphore(value: 0)
        let m = Self.model(
            list: {
                RecordingsResponse(ok: true, recordings: [
                    RecordingItem(id: "a", name: "a.mp4", drive_id: "d"),
                    RecordingItem(id: "b", name: "b.mp4", drive_id: "d"),
                ])
            },
            download: { _, item, _ in
                if item == "a" { gate.wait() }
                return "/tmp/om-test-\(item).mp4"
            })
        await m.load()
        m.play(m.items[0])
        let loading = await TestWait.until(ceiling: 5) { m.playback == .loading }
        XCTAssertTrue(loading)
        m.select(m.items[1]) // no play: card for B, A's resolve pending
        gate.signal()
        let started = await TestWait.until(ceiling: 2) { m.player != nil }
        XCTAssertFalse(started, "A's late resolve must not start under B's selection")
        XCTAssertEqual(m.selectedID, "b")
        XCTAssertEqual(m.playback, .idle)
    }

    func testItemFailureSurfacesFailed() async throws {
        let m = Self.model(list: {
            try JSONDecoder().decode(
                RecordingsResponse.self, from: Self.listJSON())
        })
        await m.load()
        m.play(m.items[0]) // carries download_url: streams, no download
        let playing = await TestWait.until(ceiling: 5) { m.playback == .playing }
        XCTAssertTrue(playing)
        XCTAssertNotNil(m.player)
        // A valid-looking URL that fails late, at the item.
        NotificationCenter.default.post(
            name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
        let failed = await TestWait.until(ceiling: 5) {
            if case .failed = m.playback { return true }
            return false
        }
        XCTAssertTrue(failed, "late item failure must surface .failed")
    }

    func testItemEndPausesAndRewinds() async throws {
        let m = Self.model(list: {
            try JSONDecoder().decode(
                RecordingsResponse.self, from: Self.listJSON())
        })
        await m.load()
        m.play(m.items[0])
        let playing = await TestWait.until(ceiling: 5) { m.playback == .playing }
        XCTAssertTrue(playing)
        NotificationCenter.default.post(
            name: .AVPlayerItemDidPlayToEndTime, object: nil)
        let paused = await TestWait.until(ceiling: 5) { m.playback == .paused }
        XCTAssertTrue(paused)
    }

    func testTogglePausesAndResumes() async throws {
        let m = Self.model(list: {
            try JSONDecoder().decode(
                RecordingsResponse.self, from: Self.listJSON())
        })
        await m.load()
        m.toggle() // no player: no-op
        XCTAssertEqual(m.playback, .idle)
        m.play(m.items[0])
        let reachedPlaying = await waitFor({ m.playback == .playing })
        XCTAssertTrue(reachedPlaying)
        m.toggle()
        XCTAssertEqual(m.playback, .paused)
        m.toggle()
        XCTAssertEqual(m.playback, .playing)
    }

    func testSelectAndPlayFirst() async throws {
        let m = Self.model(list: {
            try JSONDecoder().decode(
                RecordingsResponse.self, from: Self.listJSON())
        })
        await m.load()
        m.selectAndPlayFirst()
        let reachedPlaying = await waitFor({ m.playback == .playing })
        XCTAssertTrue(reachedPlaying)
        XCTAssertEqual(m.selectedID, "r1")
    }

    func testSelectThenCloseResetsPlayer() async throws {
        let m = Self.model(list: {
            try JSONDecoder().decode(
                RecordingsResponse.self, from: Self.listJSON())
        })
        await m.load()
        m.select(m.items[0])
        XCTAssertEqual(m.selectedID, "r1")
        XCTAssertEqual(m.playback, .idle) // select never autoplays
        m.closePlayer()
        XCTAssertNil(m.selectedID)
    }

    func testResolveURLMatrix() throws {
        // https streams.
        let stream = try RecordingsViewModel.resolveURL(
            for: RecordingItem(
                id: "s", name: "s.mp4",
                download_url: "https://x/dl"),
            download: { _, _, _ in XCTFail("must stream"); return "" })
        XCTAssertEqual(stream.absoluteString, "https://x/dl")
        // Non-http schemes fall through to download, not a crash.
        let file = try RecordingsViewModel.resolveURL(
            for: RecordingItem(
                id: "f", name: "f.mp4", download_url: "ftp://x/f",
                drive_id: "d"),
            download: { _, _, dest in dest })
        XCTAssertTrue(file.isFileURL)
        // Nothing playable throws.
        XCTAssertThrowsError(try RecordingsViewModel.resolveURL(
            for: RecordingItem(id: "n", name: "n.mp4"),
            download: { _, _, dest in dest }))
    }

    func testDestPaths() throws {
        let item = RecordingItem(id: "r/1", name: "a.mp4")
        let play = try RecordingsViewModel.playDest(for: item)
        XCTAssertTrue(play.hasPrefix(FileManager.default.temporaryDirectory.path))
        XCTAssertTrue(play.hasSuffix("r_1-a.mp4")) // id sanitized
        let save = RecordingsViewModel.downloadsDest(for: item)
        XCTAssertTrue(save.hasSuffix("/Downloads/a.mp4"))
    }

    // MARK: - Open / save

    func testOpenUsesWebURL() async throws {
        let opened = Box<[String]>([])
        let m = Self.model(
            list: {
                try JSONDecoder().decode(
                    RecordingsResponse.self, from: Self.listJSON())
            },
            opened: opened)
        await m.load()
        m.open(m.items[0])
        XCTAssertEqual(opened.value, ["https://x/r1"])
        m.open(m.items[1]) // no web_url: no call
        XCTAssertEqual(opened.value, ["https://x/r1"])
    }

    func testOpenRefusesNonHTTPSWebURL() {
        let opened = Box<[String]>([])
        let m = Self.model(
            list: { RecordingsResponse(ok: true, recordings: []) },
            opened: opened)
        m.open(RecordingItem(id: "e", name: "e", web_url: "javascript:alert(1)"))
        m.open(RecordingItem(id: "f", name: "f", web_url: "http://example.com/r"))
        m.open(RecordingItem(id: "g", name: "g"))
        XCTAssertTrue(opened.value.isEmpty)
    }

    func testSavePublishesPath() async throws {
        let m = Self.model(
            list: {
                RecordingsResponse(ok: true, recordings: [
                    RecordingItem(
                        id: "r1", name: "a.mp4", drive_id: "d1")
                ])
            },
            download: { _, _, dest in dest })
        await m.load()
        m.save(m.items[0])
        let saved = await waitFor({ m.savedPath != nil })
        XCTAssertTrue(saved)
        XCTAssertTrue(m.savedPath?.hasSuffix("/Downloads/a.mp4") ?? false)
        if let p = m.savedPath { try? FileManager.default.removeItem(atPath: p) }
    }

    func testSaveWithoutDriveErrors() async throws {
        let m = Self.model(list: {
            try JSONDecoder().decode(
                RecordingsResponse.self, from: Self.listJSON())
        })
        await m.load()
        m.save(m.items[1])
        XCTAssertEqual(m.actionError, "No drive id for this recording.")
        XCTAssertNil(m.savedPath)
    }

    // MARK: - Demo

    func testDemoResponseHasFiveRows() {
        let resp = RecordingsDemo.response()
        XCTAssertEqual(resp.recordings.count, 5)
        XCTAssertTrue(resp.recordings.allSatisfy {
            $0.duration_ms != nil && $0.source != nil
        })
        // Demo rows play via the files-download fallback (clip writer),
        // so every row needs a drive id (else "No playable URL").
        XCTAssertTrue(resp.recordings.allSatisfy {
            ($0.drive_id?.isEmpty ?? true) == false
        })
    }

    func testDemoRowsPlayThroughClip() async throws {
        let m = Self.model(
            list: { RecordingsDemo.response() },
            download: { _, _, _ in try DemoClip.url().path })
        await m.load()
        m.selectAndPlayFirst()
        let reachedPlaying = await waitFor({ m.playback == .playing })
        XCTAssertTrue(reachedPlaying)
        XCTAssertEqual(m.playURL?.pathExtension, "mp4")
    }

    func testDemoSearchFilters() {
        let hits = RecordingsDemo.searchResponse(for: "megan")
        XCTAssertEqual(hits.recordings.count, 1)
        XCTAssertTrue(hits.recordings[0].name.contains("Megan Harper"))
        let channel = RecordingsDemo.searchResponse(for: "engineering")
        XCTAssertEqual(channel.recordings.count, 1)
        XCTAssertTrue(RecordingsDemo.searchResponse(for: "zzz").recordings.isEmpty)
    }

    func testDemoClipRendersPlayableFile() throws {
        let url = try DemoClip.url()
        XCTAssertEqual(url.pathExtension, "mp4")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertGreaterThan((attrs[.size] as? UInt64) ?? 0, 0)
        // Second call hits the cache (same path, no re-encode).
        XCTAssertEqual(try DemoClip.url(), url)
    }

    // MARK: - Demo render bounds (review-vid3 V10)

    func testConcurrentUrlCallsJoinOneRender() throws {
        // Fresh render, then two racing callers: the second joins the
        // in-flight render instead of racing a second writer at the path.
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("om-recordings-demo", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.removeItem(at: dir.appendingPathComponent("demo-meeting.mp4"))
        let got = LockedBox<[URL]>([])
        let errs = LockedBox<[Error]>([])
        let g = DispatchGroup()
        for _ in 0 ..< 2 {
            g.enter()
            DispatchQueue.global().async {
                defer { g.leave() }
                do { try got.mutate { $0.append(try DemoClip.url()) } } catch {
                    try? errs.mutate { $0.append(error) }
                }
            }
        }
        XCTAssertEqual(g.wait(timeout: .now() + TestWait.hangCeiling), .success)
        XCTAssertTrue(errs.value.isEmpty, "\(errs.value)")
        XCTAssertEqual(got.value.count, 2)
        XCTAssertEqual(got.value[0], got.value[1])
        XCTAssertTrue(DemoClip.isCompleteClip(at: got.value[0]))
    }

    func testIsCompleteClipRejectsGarbage() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("demo-clip-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertFalse(DemoClip.isCompleteClip(
            at: dir.appendingPathComponent("missing.mp4")))
        let empty = dir.appendingPathComponent("empty.mp4")
        XCTAssertTrue(FileManager.default.createFile(
            atPath: empty.path, contents: Data()))
        XCTAssertFalse(DemoClip.isCompleteClip(at: empty))
        let junk = dir.appendingPathComponent("junk.mp4")
        try Data("not a clip".utf8).write(to: junk)
        XCTAssertFalse(DemoClip.isCompleteClip(at: junk))
        XCTAssertTrue(DemoClip.isCompleteClip(at: try DemoClip.url()))
    }

    func testCorruptCacheEntryReRenders() throws {
        // A corrupt file at the published path (failed render, legacy
        // partial) must be replaced, never returned.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("om-recordings-demo", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("demo-meeting.mp4")
        try Data("corrupt partial".utf8).write(to: out)
        XCTAssertFalse(DemoClip.isCompleteClip(at: out))
        let url = try DemoClip.url()
        XCTAssertEqual(url, out)
        XCTAssertTrue(DemoClip.isCompleteClip(at: url))
        let size = (try? FileManager.default.attributesOfItem(
            atPath: url.path)[.size] as? UInt64) ?? 0
        XCTAssertGreaterThan(size, 15, "corrupt entry must be replaced")
    }
}
