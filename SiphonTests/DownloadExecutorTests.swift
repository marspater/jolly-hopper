//
//  DownloadExecutorTests.swift
//  SiphonTests
//

import XCTest
import Testing
@testable import Siphon
@testable import SiphonCore

@MainActor
final class DownloadExecutorTests: XCTestCase {

    func testThumbnailPreparationDoesNotHideDownloadProgress() {
        XCTAssertFalse(DownloadExecutor.isPostprocessingOutput("[ThumbnailsConvertor] Converting thumbnail to jpg"))
        XCTAssertFalse(DownloadExecutor.isPostprocessingOutput("[download] Destination: [Merger] recording.mp4"))
        XCTAssertFalse(DownloadExecutor.isPostprocessingOutput("SIPHON_PROG:25%|2MiB/s|00:30"))
        XCTAssertTrue(DownloadExecutor.isPostprocessingOutput("[Merger] Merging formats"))
        XCTAssertTrue(DownloadExecutor.isPostprocessingOutput("[EmbedThumbnail] Adding thumbnail"))
        XCTAssertTrue(DownloadExecutor.isPostprocessingOutput("[Metadata] Adding metadata"))
        XCTAssertTrue(DownloadExecutor.isPostprocessingOutput("[ExtractAudio] Destination: song.mp3"))
        XCTAssertTrue(DownloadExecutor.isPostprocessingOutput("[FixupM3u8] Fixing MPEG-TS in MP4 container"))
        XCTAssertFalse(DownloadExecutor.isPostprocessingOutput("[SubtitlesConvertor] Converting subtitles"))

        let merge = "[Merger] Merging formats"
        let nextItem = "[download] Downloading item 2 of 20"
        XCTAssertEqual(DownloadExecutor.statusAfterOutput([merge], current: .downloading), .processing)
        XCTAssertEqual(DownloadExecutor.statusAfterOutput([nextItem], current: .processing), .downloading)
        XCTAssertEqual(DownloadExecutor.statusAfterOutput([nextItem, merge], current: .downloading), .processing)
        XCTAssertNil(DownloadExecutor.statusAfterOutput([merge, nextItem], current: .downloading))
        XCTAssertNil(DownloadExecutor.statusAfterOutput(["[info] sample"], current: .processing))
        XCTAssertNil(DownloadExecutor.statusAfterOutput([merge], current: .fetching))
    }

    func testPeakSpeedParserOrdersUnitsAndRejectsNonRates() {
        let mib = DownloadExecutor.bytesPerSecond("20.00MiB/s")
        let kib = DownloadExecutor.bytesPerSecond("900.00KiB/s")
        XCTAssertNotNil(mib)
        XCTAssertNotNil(kib)
        XCTAssertGreaterThan(mib ?? 0, kib ?? 0)
        XCTAssertEqual(DownloadExecutor.bytesPerSecond("27MiB/s"), 27 * 1_048_576)
        XCTAssertNil(DownloadExecutor.bytesPerSecond("1.5x"))
        XCTAssertNil(DownloadExecutor.bytesPerSecond("N/A"))
        XCTAssertNil(DownloadExecutor.bytesPerSecond("Unknown B/s"))
    }

    func testErrorMappingLocalization() {
        let lang = LanguageService()

        let errNotFound = YtdlpError.notFound
        XCTAssertEqual(DownloadExecutor.errorMessage(for: errNotFound, languageService: lang), lang.s("ytdlp_not_found"))

        let errTooMany = YtdlpError.tooManyRequests
        XCTAssertEqual(DownloadExecutor.errorMessage(for: errTooMany, languageService: lang), lang.s("too_many_requests"))

        let errCloudflare = YtdlpError.downloadFailed("Cloudflare protection 403 Forbidden")
        XCTAssertEqual(DownloadExecutor.errorMessage(for: errCloudflare, languageService: lang), lang.s("cloudflare_blocked"))

        let errDiskFull = NSError(domain: "POSIX", code: 28, userInfo: [NSLocalizedDescriptionKey: "No space left on device"])
        XCTAssertEqual(DownloadExecutor.errorMessage(for: errDiskFull, languageService: lang), lang.s("disk_full"))
    }

    func testRecoveryProgressBucketUsesFivePercentCheckpoints() {
        XCTAssertEqual(DownloadExecutor.recoveryProgressBucket(for: -0.5), 0)
        XCTAssertEqual(DownloadExecutor.recoveryProgressBucket(for: .nan), 0)
        XCTAssertEqual(DownloadExecutor.recoveryProgressBucket(for: 0.0), 0)
        XCTAssertEqual(DownloadExecutor.recoveryProgressBucket(for: 0.049), 0)
        XCTAssertEqual(DownloadExecutor.recoveryProgressBucket(for: 0.05), 1)
        XCTAssertEqual(DownloadExecutor.recoveryProgressBucket(for: 0.249), 4)
        XCTAssertEqual(DownloadExecutor.recoveryProgressBucket(for: 0.25), 5)
        XCTAssertEqual(DownloadExecutor.recoveryProgressBucket(for: 0.999), 19)
        XCTAssertEqual(DownloadExecutor.recoveryProgressBucket(for: 1.0), 20)
        XCTAssertEqual(DownloadExecutor.recoveryProgressBucket(for: 1.5), 20)
    }

    func testCleanupNeverDeletesUnownedSaveFolderPartials() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let partial = tempDir.appendingPathComponent("MyVideo.mp4.part")
        try Data("pre-existing partial".utf8).write(to: partial)

        var options = DownloadOptions.default
        options.saveFolder = tempDir
        options.customFilename = "MyVideo"
        let download = Download(url: "https://example.com/video", options: options, title: "MyVideo")
        download.status = .failed

        DownloadExecutor.cleanupTemporaryFiles(for: download)

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: partial.path),
            "Cleanup must not infer ownership from a filename and delete another process's partial"
        )
    }

    final class ResultBox: @unchecked Sendable {
        var progress: Double?
        var speed: String?
        var lines: [String] = []
    }

    func testCoalescerFlushesProperly() async {
        let box = ResultBox()

        let coalescer = DownloadEventCoalescer { prog, speed, _, lines in
            box.progress = prog
            box.speed = speed
            box.lines = lines
        }

        coalescer.recordProgress(progress: 0.25, speed: "5MB/s", eta: "01:00")
        coalescer.recordLogLine("line 1")
        coalescer.recordLogLine("line 2")
        coalescer.recordProgress(progress: 0.50, speed: "10MB/s", eta: "00:30")

        coalescer.flushRemaining()

        XCTAssertEqual(box.progress, 0.50)
        XCTAssertEqual(box.speed, "10MB/s")
        XCTAssertEqual(box.lines, ["line 1", "line 2"])
    }

    func testCoalescerNeverDeliversAfterFinalMainThreadFlush() async throws {
        final class DeliveryBox: @unchecked Sendable {
            let lock = NSLock()
            var deliveries: [(lines: [String], onMain: Bool)] = []
        }
        let box = DeliveryBox()
        let coalescer = DownloadEventCoalescer { _, _, _, lines in
            box.lock.lock()
            box.deliveries.append((lines, Thread.isMainThread))
            box.lock.unlock()
        }

        // Past every throttle window, a background producer used to hand its
        // batch to the main queue itself, racing the executor's final flush.
        try await Task.sleep(nanoseconds: 250_000_000)
        await Task.detached {
            coalescer.recordLogLine("last line")
        }.value
        coalescer.flushRemaining()
        try await Task.sleep(nanoseconds: 250_000_000)

        let deliveries = box.lock.withLock { box.deliveries }
        XCTAssertEqual(deliveries.count, 1)
        XCTAssertEqual(deliveries.first?.lines, ["last line"])
        XCTAssertEqual(deliveries.first?.onMain, true)
    }

    private func thumbnailSession(body: Data) -> URLSession {
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, body)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func pngData(width: Int, height: Int) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    func testThumbnailFetchRejectsPrivateOversizedAndHugeImages() async throws {
        defer { MockURLProtocol.requestHandler = nil }
        let publicURL = try XCTUnwrap(URL(string: "http://93.184.215.14/thumb.png"))
        let small = try pngData(width: 8, height: 8)

        let fetched = await DownloadExecutor.fetchThumbnailData(from: publicURL, session: thumbnailSession(body: small))
        XCTAssertEqual(fetched, small)

        for privateTarget in ["http://127.0.0.1/thumb.png", "http://169.254.169.254/latest", "http://192.168.1.1/thumb.png"] {
            let url = try XCTUnwrap(URL(string: privateTarget))
            let result = await DownloadExecutor.fetchThumbnailData(from: url, session: thumbnailSession(body: small))
            XCTAssertNil(result, "\(privateTarget) must not be fetched")
        }

        let oversized = Data(count: DownloadExecutor.maxThumbnailBytes + 1)
        let oversizedResult = await DownloadExecutor.fetchThumbnailData(from: publicURL, session: thumbnailSession(body: oversized))
        XCTAssertNil(oversizedResult)

        let huge = try pngData(width: DownloadExecutor.maxThumbnailPixelDimension + 1, height: 1)
        let hugeResult = await DownloadExecutor.fetchThumbnailData(from: publicURL, session: thumbnailSession(body: huge))
        XCTAssertNil(hugeResult)

        // Scratch files (written by yt-dlp) are held to the same limits before decoding.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("thumb_files_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let smallFile = dir.appendingPathComponent("small.png")
        let hugeFile = dir.appendingPathComponent("huge.png")
        try small.write(to: smallFile)
        try huge.write(to: hugeFile)
        XCTAssertNotNil(DownloadExecutor.loadThumbnailImage(at: smallFile))
        XCTAssertNil(DownloadExecutor.loadThumbnailImage(at: hugeFile))
    }

    func testOwnedScratchSurvivesPauseAndIsCleanedOnStopOrCompletion() throws {
        let unrelatedRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: unrelatedRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: unrelatedRoot) }
        let unrelated = unrelatedRoot.appendingPathComponent("unrelated.part")
        try Data("keep".utf8).write(to: unrelated)

        for terminalStatus in [DownloadStatus.stopped, .completed, .failed] {
            let download = Download(url: "https://example.com/video", options: .default)
            let scratch = ScratchDirectoryPolicy.makeURL()
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let partial = scratch.appendingPathComponent("video.mp4.part")
            try Data("partial".utf8).write(to: partial)
            download.scratchDirectory = scratch
            for status in [DownloadStatus.paused, .queued] {
                download.status = status
                DownloadExecutor.cleanupTemporaryFiles(for: download)
                XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
                XCTAssertEqual(download.scratchDirectory, scratch)
            }
            download.status = terminalStatus
            DownloadExecutor.cleanupTemporaryFiles(for: download)
            XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
            XCTAssertNil(download.scratchDirectory)
            DownloadExecutor.cleanupTemporaryFiles(for: download)
            XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        }
    }

    func testCleanupRefusesUnownedScratchDirectory() throws {
        let unowned = FileManager.default.temporaryDirectory
            .appendingPathComponent("siphon_scratch_not-a-uuid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: unowned, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: unowned) }

        let marker = unowned.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: marker)
        let download = Download(url: "https://example.com/video", options: .default)
        download.status = .failed
        download.scratchDirectory = unowned

        DownloadExecutor.cleanupTemporaryFiles(for: download)

        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertNil(download.scratchDirectory)
    }

    func testExecutorDelegateInvocations() {
        class MockDelegate: DownloadExecutorDelegate {
            var updatedStatuses: [(Download, DownloadStatus)] = []
            var historyDownloads: [Download] = []
            var finishedCount = 0
            var broadcastCount = 0

            func executorDidUpdateStatus(for download: Download, to status: DownloadStatus) {
                updatedStatuses.append((download, status))
            }
            func executorDidRequestAddToHistory(_ download: Download, skipSave: Bool) {
                historyDownloads.append(download)
            }
            func executorDidRequestRecoveryPersist() {}
            func executorDidFinishDownload() {
                finishedCount += 1
            }
            func executorDidRequestBroadcast() {
                broadcastCount += 1
            }
        }

        let mockDelegate = MockDelegate()
        let service = YtdlpService()
        let executor = DownloadExecutor(ytdlpService: service, delegate: mockDelegate)
        let queue = DownloadQueue()
        let download = Download(url: "https://example.com/test", options: .default)

        download.status = .downloading
        executor.pauseDownload(download, queue: queue)

        XCTAssertEqual(mockDelegate.updatedStatuses.count, 1)
        XCTAssertEqual(mockDelegate.updatedStatuses.first?.1, .paused)
        XCTAssertEqual(mockDelegate.broadcastCount, 1)
    }

    func testStoppingActiveFetchKeepsOwnershipUntilTaskTeardown() async {
        final class MockDelegate: DownloadExecutorDelegate {
            var finishedCount = 0

            func executorDidUpdateStatus(for download: Download, to status: DownloadStatus) {
                download.status = status
            }

            func executorDidRequestAddToHistory(_ download: Download, skipSave: Bool) {}
            func executorDidRequestRecoveryPersist() {}

            func executorDidFinishDownload() {
                finishedCount += 1
            }

            func executorDidRequestBroadcast() {}
        }

        let delegate = MockDelegate()
        let executor = DownloadExecutor(ytdlpService: YtdlpService(), delegate: delegate)
        let queue = DownloadQueue()
        let download = Download(url: "https://example.com/fetching", options: .default)
        download.status = .queued

        XCTAssertTrue(queue.reserveSlot(for: download.id))
        executor.startDownloadTask(
            download,
            queue: queue,
            ytdlpVersion: nil,
            languageService: nil
        )
        XCTAssertEqual(executor.executionState(for: download.id), .active)

        executor.stopDownload(
            download,
            queue: queue,
            languageService: nil,
            suppressNotification: true,
            skipSaveAndBroadcast: true
        )

        XCTAssertEqual(download.status, .stopped)
        XCTAssertEqual(executor.executionState(for: download.id), .cancelling, "Cancellation must not drop task ownership before teardown")
        XCTAssertTrue(queue.isSlotReserved(for: download.id), "Concurrency slot must remain reserved until teardown")
        XCTAssertEqual(delegate.finishedCount, 0, "Finish callback belongs to task teardown, not the cancellation request")

        for _ in 0..<50 {
            if executor.executionState(for: download.id) == .idle { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(executor.executionState(for: download.id), .idle)
        XCTAssertFalse(queue.isSlotReserved(for: download.id))
        XCTAssertEqual(delegate.finishedCount, 1)
    }

    func testShutdownRequestsCancellationWithoutDroppingOwnership() async {
        final class MockDelegate: DownloadExecutorDelegate {
            func executorDidUpdateStatus(for download: Download, to status: DownloadStatus) {
                download.status = status
            }

            func executorDidRequestAddToHistory(_ download: Download, skipSave: Bool) {}
            func executorDidRequestRecoveryPersist() {}
            func executorDidFinishDownload() {}
            func executorDidRequestBroadcast() {}
        }

        let metadataJSON = """
        {
            "id": "shutdown-test",
            "title": "Shutdown Test",
            "duration": 10.0,
            "uploader": "Test"
        }
        """
        let runner = MockYtdlpProcessRunner(
            mockCommand: { _ in metadataJSON },
            mockDownloadResult: { _ in
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return DownloadProcessResult(primaryPath: "/tmp/shutdown-test.mp4")
            }
        )
        let service = YtdlpService(processRunner: runner)
        service.ytdlpPath = URL(fileURLWithPath: "/usr/bin/true")
        service.ffmpegPath = URL(fileURLWithPath: "/usr/bin/true")
        service.ffprobePath = URL(fileURLWithPath: "/usr/bin/true")

        let delegate = MockDelegate()
        let executor = DownloadExecutor(ytdlpService: service, delegate: delegate)
        let queue = DownloadQueue()
        let download = Download(url: "https://example.com/shutdown-test", options: .default)
        download.mediaInfo = MediaInfo(id: "shutdown-test", title: "Shutdown Test")

        XCTAssertTrue(queue.reserveSlot(for: download.id))
        executor.startDownloadTask(
            download,
            queue: queue,
            ytdlpVersion: "test",
            languageService: nil
        )

        for _ in 0..<100 {
            if executor.activeControllers[download.id] != nil { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        guard let controller = executor.activeControllers[download.id] else {
            XCTFail("Expected executor to own the process controller before shutdown")
            executor.shutdown()
            return
        }

        executor.shutdown()

        XCTAssertEqual(executor.executionState(for: download.id), .cancelling)
        XCTAssertNotNil(executor.activeTasks[download.id])
        XCTAssertNotNil(executor.activeControllers[download.id])
        XCTAssertTrue(controller.isCancelled)
        XCTAssertTrue(queue.isSlotReserved(for: download.id), "Shutdown must not release capacity before task teardown")

        for _ in 0..<100 {
            if executor.executionState(for: download.id) == .idle { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(executor.executionState(for: download.id), .idle)
        XCTAssertNil(executor.activeTasks[download.id])
        XCTAssertNil(executor.activeControllers[download.id])
        XCTAssertFalse(queue.isSlotReserved(for: download.id))
    }

    /// Cancels at varying points of start-up: every interleaving must end idle with capacity released.
    func testCancellationAtVaryingStartupPointsAlwaysReleasesOwnership() async {
        final class MockDelegate: DownloadExecutorDelegate {
            func executorDidUpdateStatus(for download: Download, to status: DownloadStatus) { download.status = status }
            func executorDidRequestAddToHistory(_ download: Download, skipSave: Bool) {}
            func executorDidRequestRecoveryPersist() {}
            func executorDidFinishDownload() {}
            func executorDidRequestBroadcast() {}
        }
        let metadataJSON = #"{"id":"s","title":"S","duration":10.0,"uploader":"T"}"#
        let runner = MockYtdlpProcessRunner(
            mockCommand: { _ in metadataJSON },
            mockDownloadResult: { _ in
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return DownloadProcessResult(primaryPath: "/tmp/s.mp4")
            }
        )
        let service = YtdlpService(processRunner: runner)
        service.ytdlpPath = URL(fileURLWithPath: "/usr/bin/true")
        service.ffmpegPath = URL(fileURLWithPath: "/usr/bin/true")
        service.ffprobePath = URL(fileURLWithPath: "/usr/bin/true")
        let delegate = MockDelegate()
        let executor = DownloadExecutor(ytdlpService: service, delegate: delegate)
        let queue = DownloadQueue()

        for round in 0..<30 {
            let download = Download(url: "https://example.com/stress-\(round)", options: .default)
            download.mediaInfo = MediaInfo(id: "s\(round)", title: "S")
            XCTAssertTrue(queue.reserveSlot(for: download.id))
            executor.startDownloadTask(download, queue: queue, ytdlpVersion: "test", languageService: nil)
            try? await Task.sleep(nanoseconds: UInt64(round % 6) * 3_000_000)
            executor.shutdown()
            for _ in 0..<300 {
                if executor.executionState(for: download.id) == .idle { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(executor.executionState(for: download.id), .idle, "round \(round)")
            XCTAssertNil(executor.activeTasks[download.id], "round \(round)")
            XCTAssertNil(executor.activeControllers[download.id], "round \(round)")
            XCTAssertFalse(queue.isSlotReserved(for: download.id), "round \(round)")
        }
    }

    func testSuccessfulCompletionRespectsCancellationAndUserStatus() {
        XCTAssertTrue(DownloadExecutor.shouldFinalizeSuccessfulDownload(
            taskIsCancelled: false,
            status: .downloading
        ))
        XCTAssertTrue(DownloadExecutor.shouldFinalizeSuccessfulDownload(
            taskIsCancelled: false,
            status: .processing
        ))

        XCTAssertFalse(DownloadExecutor.shouldFinalizeSuccessfulDownload(
            taskIsCancelled: true,
            status: .downloading
        ))
        XCTAssertFalse(DownloadExecutor.shouldFinalizeSuccessfulDownload(
            taskIsCancelled: false,
            status: .paused
        ))
        XCTAssertFalse(DownloadExecutor.shouldFinalizeSuccessfulDownload(
            taskIsCancelled: false,
            status: .stopped
        ))
    }

    func testErrorMessagesSanitizeSignedURLs() {
        let lang = LanguageService()
        let error = YtdlpError.downloadFailed(
            "request failed https://cdn.example.com/video.m3u8?token=top_secret&expires=123"
        )
        let message = DownloadExecutor.errorMessage(for: error, languageService: lang)

        XCTAssertFalse(message.contains("top_secret"))
        XCTAssertFalse(message.contains("expires=123"))
        XCTAssertTrue(message.contains("https://cdn.example.com/video.m3u8"))
    }

    func testFailedDownloadPopulatesDownloadLog() async {
        final class MockDelegate: DownloadExecutorDelegate {
            func executorDidUpdateStatus(for download: Download, to status: DownloadStatus) {
                download.status = status
            }
            func executorDidRequestAddToHistory(_ download: Download, skipSave: Bool) {}
            func executorDidRequestRecoveryPersist() {}
            func executorDidFinishDownload() {}
            func executorDidRequestBroadcast() {}
        }

        let runner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw YtdlpError.commandFailed("ERROR: [generic] Got HTTP Error 403 caused by Cloudflare anti-bot challenge")
        })
        let service = YtdlpService(processRunner: runner)
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let delegate = MockDelegate()
        let executor = DownloadExecutor(ytdlpService: service, delegate: delegate)
        let queue = DownloadQueue()
        let download = Download(url: "https://example.com/blocked", options: .default)

        XCTAssertTrue(download.log.isEmpty)

        await executor.executeDownload(
            download,
            queue: queue,
            ytdlpVersion: "2026.09.01",
            languageService: LanguageService()
        )

        XCTAssertEqual(download.status, .failed)
        XCTAssertFalse(download.log.isEmpty, "Download log must be populated on failure")
        XCTAssertTrue(download.log.contains("[INFO] Initializing metadata extraction"), "Log should contain initialization line")
        XCTAssertTrue(download.log.contains("[ERROR]"), "Log should contain error line")
        XCTAssertTrue(download.log.contains("Cloudflare"), "Log should contain diagnostic output")
    }

    func testFinishedFileHeightReplacesRequestedResolutionInRow() async throws {
        final class MockDelegate: DownloadExecutorDelegate {
            func executorDidUpdateStatus(for download: Download, to status: DownloadStatus) {
                download.status = status
            }
            func executorDidRequestAddToHistory(_ download: Download, skipSave: Bool) {}
            func executorDidRequestRecoveryPersist() {}
            func executorDidFinishDownload() {}
            func executorDidRequestBroadcast() {}
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent("Clip.mp4")

        let runner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.first?.hasSuffix("/ffprobe") == true, args.contains("stream=width,height") {
                return "852,480\n"
            }
            return #"{"id":"a","title":"Clip","formats":[{"format_id":"0","ext":"mp4","protocol":"https"}]}"#
        }, mockDownload: { _ in
            try Data("mp4".utf8).write(to: media)
            return media.path
        })
        let service = YtdlpService(processRunner: runner)
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        service.ffmpegPath = URL(fileURLWithPath: "/usr/local/bin/ffmpeg")
        let delegate = MockDelegate()
        let executor = DownloadExecutor(ytdlpService: service, delegate: delegate)
        var options = DownloadOptions.default
        options.saveFolder = root
        options.embedThumbnail = false
        options.videoResolution = .r1080p
        let download = Download(url: "https://example.com/clip", options: options)
        let lang = LanguageService()

        await executor.executeDownload(download, queue: DownloadQueue(), ytdlpVersion: "test", languageService: lang)

        XCTAssertEqual(download.status, .completed, download.log)
        XCTAssertEqual(download.diagnostics.resolvedHeight, 480)
        XCTAssertTrue(download.formatSubtitle(lang: lang).contains("480p"))
        XCTAssertFalse(download.formatSubtitle(lang: lang).contains("1080"))
    }

    func testHungHeightProbeStopsWithoutFailingTheDownload() async {
        let service = YtdlpService(processRunner: MockYtdlpProcessRunner(mockCommand: { _ in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return "852,480"
        }))
        service.metadataCommandTimeout = 0.05
        let height = await service.probeVideoHeight(URL(fileURLWithPath: "/tmp/Clip.mp4"))
        XCTAssertNil(height)
    }

    func testFinalOutputLinesReachJobLogOnSuccessAndFailure() async {
        final class MockDelegate: DownloadExecutorDelegate {
            func executorDidUpdateStatus(for download: Download, to status: DownloadStatus) {
                download.status = status
            }
            func executorDidRequestAddToHistory(_ download: Download, skipSave: Bool) {}
            func executorDidRequestRecoveryPersist() {}
            func executorDidFinishDownload() {}
            func executorDidRequestBroadcast() {}
        }
        // Emits its last lines within the coalescer's 200 ms window, then ends.
        struct TailRunner: YtdlpProcessRunning {
            let fails: Bool
            func runCommand(_ args: [String]) async throws -> String {
                #"{"id":"tail","title":"Tail Fixture"}"#
            }
            func runDownloadProcess(
                args: [String],
                saveFolder: URL,
                processController: DownloadProcessController?,
                onProgress: @escaping @Sendable (Double, String?, String?) -> Void,
                onOutput: @escaping @Sendable (String) -> Void
            ) async throws -> DownloadProcessResult {
                onOutput("[Merger] Merging formats into \"Tail Fixture.mp4\"")
                onOutput("TAIL-MARKER final line")
                if fails { throw YtdlpError.downloadFailed("boom") }
                return DownloadProcessResult(primaryPath: "/tmp/Tail Fixture.mp4")
            }
        }

        let delegate = MockDelegate() // the executor holds its delegate weakly
        for fails in [false, true] {
            let service = YtdlpService(processRunner: TailRunner(fails: fails))
            service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
            let executor = DownloadExecutor(ytdlpService: service, delegate: delegate)
            var options = DownloadOptions.default
            options.embedThumbnail = false
            let download = Download(url: "https://example.com/tail-\(fails)", options: options)

            await executor.executeDownload(download, queue: DownloadQueue(), ytdlpVersion: "test", languageService: LanguageService())

            XCTAssertEqual(download.status, fails ? .failed : .completed)
            XCTAssertTrue(download.log.contains("TAIL-MARKER"), "Last output lines were dropped (fails: \(fails))")
        }
    }

    func testPartialPlaylistFailureIsNotReportedAsCleanSuccess() async {
        struct PartialRunner: YtdlpProcessRunning {
            func runCommand(_ args: [String]) async throws -> String {
                #"{"id":"partial","title":"Partial Fixture"}"#
            }
            func runDownloadProcess(
                args: [String],
                saveFolder: URL,
                processController: DownloadProcessController?,
                onProgress: @escaping @Sendable (Double, String?, String?) -> Void,
                onOutput: @escaping @Sendable (String) -> Void
            ) async throws -> DownloadProcessResult {
                DownloadProcessResult(
                    primaryPath: "/tmp/One [a1].mp4",
                    allPaths: ["/tmp/One [a1].mp4"],
                    partialFailure: "[youtube] c3: Private video"
                )
            }
        }

        let delegate = TestExecutorDelegate()
        let service = YtdlpService(processRunner: PartialRunner())
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let executor = DownloadExecutor(ytdlpService: service, delegate: delegate)
        var options = DownloadOptions.default
        options.embedThumbnail = false
        let download = Download(url: "https://example.com/partial", options: options)
        let lang = LanguageService()

        await executor.executeDownload(download, queue: DownloadQueue(), ytdlpVersion: "test", languageService: lang)

        XCTAssertEqual(download.status, .failed, "Partial jobs must appear in Failed with retry available")
        XCTAssertTrue(download.hasPartialFailure)
        XCTAssertEqual(download.filePaths.map(\.path), ["/tmp/One [a1].mp4"], "Finished entries are kept")
        XCTAssertNotEqual(download.progress, 1.0, "A partial job must not be forced to 100%")
        XCTAssertEqual(download.errorMessage, "[youtube] c3: Private video")
        XCTAssertEqual(download.diagnostics.exitStatus, "Completed with failed items")
        XCTAssertEqual(download.errorUXInfo(lang: lang)?.headline, lang.s("some_items_failed"))
        XCTAssertEqual(download.errorUXInfo(lang: lang)?.actionType, .retry)
        let manager = DownloadManager.forTesting()
        manager.ytdlpService.isUpdating = true
        defer { manager.shutdown() }
        manager.downloads = [download]
        XCTAssertEqual(manager.failedDownloads.map(\.id), [download.id])
        XCTAssertTrue(manager.completedDownloads.isEmpty)
        manager.retryDownload(download)
        XCTAssertEqual(download.status, .queued)
        XCTAssertEqual(download.filePaths.map(\.path), ["/tmp/One [a1].mp4"])
        XCTAssertEqual(download.options.forceOverwrite, false)
        XCTAssertFalse(download.hasPartialFailure, "A hard failure on retry must not read as 'some items failed'")
    }

    func testErrorMessageDoesNotMisclassifySubstrings() {
        let lang = LanguageService()

        // Bare number 403 in an ID or port should NOT match Cloudflare
        let errId403 = YtdlpError.downloadFailed("ERROR: Video 40392 could not be loaded")
        XCTAssertNotEqual(DownloadExecutor.errorMessage(for: errId403, languageService: lang), lang.s("cloudflare_blocked"))

        // Bare "protected" in site resolver should NOT match DRM
        let errProtectedSite = YtdlpError.downloadFailed("ERROR: Protected Site resolver failed")
        XCTAssertNotEqual(DownloadExecutor.errorMessage(for: errProtectedSite, languageService: lang), lang.s("drm_protected"))

        // Bare "404" in an offset or id should NOT match unavailable
        let errByte404 = YtdlpError.downloadFailed("ERROR: stream read failed at byte 4048")
        XCTAssertNotEqual(DownloadExecutor.errorMessage(for: errByte404, languageService: lang), lang.s("video_unavailable"))
    }
    private final class TestExecutorDelegate: DownloadExecutorDelegate {
        func executorDidUpdateStatus(for download: Download, to status: DownloadStatus) {
            download.status = status
        }
        func executorDidRequestAddToHistory(_ download: Download, skipSave: Bool) {}
        func executorDidRequestRecoveryPersist() {}
        func executorDidFinishDownload() {}
        func executorDidRequestBroadcast() {}
    }

    func testFileExistsDetectedBeforeIncrement() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let existingVideo = tempDir.appendingPathComponent("SampleVideo.mp4")
        try Data("dummy".utf8).write(to: existingVideo)

        let runner = MockYtdlpProcessRunner(mockCommand: { _ in
            #"{"id":"sample_id","title":"SampleVideo"}"#
        })
        let service = YtdlpService(processRunner: runner)
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let delegate = TestExecutorDelegate()
        let executor = DownloadExecutor(ytdlpService: service, delegate: delegate)
        let queue = DownloadQueue()

        var options = DownloadOptions.default
        options.saveFolder = tempDir
        options.forceOverwrite = false
        let download = Download(url: "https://example.com/video", options: options, title: "SampleVideo")

        await executor.executeDownload(
            download,
            queue: queue,
            ytdlpVersion: "2026.09.01",
            languageService: LanguageService()
        )

        // Status must be .fileExists
        XCTAssertEqual(download.status, .fileExists)
        // customFilename must NOT have been prematurely renamed to "SampleVideo (1)"
        XCTAssertNotEqual(download.options.customFilename, "SampleVideo (1)")
    }

    /// yt-dlp moves the file into the save folder before Siphon's own
    /// post-processing (conversion, integrity check). A pause there must resume
    /// on that file, not stop at "file exists" or rename to "Title (1)".
    func testResumeAfterPauseInPostProcessingReusesOwnOutput() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("Post Fixture.mp4")

        let hook = PauseHook()
        let delegate = TestExecutorDelegate()
        let service = YtdlpService(processRunner: PausingRunner(hook: hook, output: output))
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let executor = DownloadExecutor(ytdlpService: service, delegate: delegate)
        let queue = DownloadQueue()
        var options = DownloadOptions.default
        options.saveFolder = folder
        options.embedThumbnail = false
        let download = Download(url: "https://example.com/post", options: options)
        hook.pause = { executor.pauseDownload(download, queue: queue) }

        await executor.executeDownload(download, queue: queue, ytdlpVersion: "test", languageService: LanguageService())
        XCTAssertEqual(download.status, .paused)
        XCTAssertEqual(Array(download.ownedOutputFiles.keys), [output], "The finished file is recorded as the job's own")

        download.status = .queued // as resumeDownload does
        hook.pause = nil
        await executor.executeDownload(download, queue: queue, ytdlpVersion: "test", languageService: LanguageService())
        XCTAssertEqual(download.status, .completed)
        XCTAssertEqual(hook.runs, 2)
        XCTAssertEqual(download.resolvedOutputBaseName, "Post Fixture")

        // Replaced under the same name (say, another job's output), it is a collision again.
        try FileManager.default.removeItem(at: output)
        try Data("other".utf8).write(to: output)
        XCTAssertEqual(queue.planUniqueOutputPath(for: download).resolvedBaseName, "Post Fixture (1)")

        // A retry must not reuse a file a failed attempt left behind.
        let manager = DownloadManager.forTesting()
        manager.ytdlpService.isUpdating = true
        defer { manager.shutdown() }
        manager.downloads = [download]
        download.status = .failed
        manager.retryDownload(download)
        XCTAssertTrue(download.ownedOutputFiles.isEmpty)
    }

    /// Stop then Retry clears ownership while the stopped attempt still unwinds;
    /// that attempt must not claim its possibly broken file afterwards.
    func testStoppedAttemptDoesNotClaimItsFinishedOutput() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("Post Fixture.mp4")

        let hook = PauseHook()
        let delegate = TestExecutorDelegate()
        let service = YtdlpService(processRunner: PausingRunner(hook: hook, output: output))
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let executor = DownloadExecutor(ytdlpService: service, delegate: delegate)
        let queue = DownloadQueue()
        var options = DownloadOptions.default
        options.saveFolder = folder
        options.embedThumbnail = false
        let download = Download(url: "https://example.com/post", options: options)
        hook.pause = { executor.stopDownload(download, queue: queue, suppressNotification: true, skipSaveAndBroadcast: true) }

        download.status = .queued
        XCTAssertTrue(queue.reserveSlot(for: download.id))
        executor.startDownloadTask(download, queue: queue, ytdlpVersion: "test", languageService: LanguageService())
        for _ in 0..<300 where hook.runs == 0 || executor.executionState(for: download.id) != .idle {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(hook.runs, 1)
        XCTAssertEqual(executor.executionState(for: download.id), .idle)
        XCTAssertEqual(download.status, .stopped)
        XCTAssertTrue(download.ownedOutputFiles.isEmpty, "A stopped attempt must not claim its output")
        withExtendedLifetime(delegate) {}
    }

    private final class PauseHook: @unchecked Sendable {
        var pause: (@MainActor @Sendable () -> Void)?
        var runs = 0
    }

    /// Writes the output and prints yt-dlp's after_move line, then pauses the
    /// job while `hook.pause` is set, as a user would during post-processing.
    private struct PausingRunner: YtdlpProcessRunning {
        let hook: PauseHook
        let output: URL

        func runCommand(_ args: [String]) async throws -> String {
            #"{"id":"post","title":"Post Fixture"}"#
        }

        func runDownloadProcess(
            args: [String],
            saveFolder: URL,
            processController: DownloadProcessController?,
            onProgress: @escaping @Sendable (Double, String?, String?) -> Void,
            onOutput: @escaping @Sendable (String) -> Void
        ) async throws -> DownloadProcessResult {
            hook.runs += 1
            let template = args.firstIndex(of: "-o").map { args[$0 + 1] }
            XCTAssertEqual(template, "Post Fixture.%(ext)s", "Run \(hook.runs) must keep the job's own name")
            try Data("media".utf8).write(to: output)
            onOutput("SIPHON_FINAL_PATH:\(output.path)")
            let hook = hook
            if let pause = await MainActor.run(body: { hook.pause }) {
                await pause() // no delay: the recorded path must not depend on timing
                throw YtdlpError.downloadFailed("Download was stopped.")
            }
            return DownloadProcessResult(primaryPath: output.path)
        }
    }

    func testRetryDuringStopUnwindStillDiscardsStoppedAttemptFiles() async throws {
        final class MockDelegate: DownloadExecutorDelegate {
            func executorDidUpdateStatus(for download: Download, to status: DownloadStatus) { download.status = status }
            func executorDidRequestAddToHistory(_ download: Download, skipSave: Bool) {}
            func executorDidRequestRecoveryPersist() {}
            func executorDidFinishDownload() {}
            func executorDidRequestBroadcast() {}
        }
        let delegate = MockDelegate()
        let executor = DownloadExecutor(ytdlpService: YtdlpService(), delegate: delegate)
        let queue = DownloadQueue()
        let download = Download(url: "https://example.com/retried", options: .default)
        // Two overlapping stop/retry cycles: each attempt discards only its own files.
        for cycle in 0..<2 {
            let scratch = ScratchDirectoryPolicy.makeURL()
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            try Data("partial".utf8).write(to: scratch.appendingPathComponent("video.mp4.part"))
            download.scratchDirectory = scratch
            download.status = .queued
            XCTAssertTrue(queue.reserveSlot(for: download.id))
            executor.startDownloadTask(download, queue: queue, ytdlpVersion: nil, languageService: nil)

            executor.stopDownload(download, queue: queue, suppressNotification: true, skipSaveAndBroadcast: true)
            // Retry re-queues the job before the stopped attempt has unwound, and
            // cannot start a newer attempt while the old one still owns the ID.
            download.status = .queued
            executor.startDownloadTask(download, queue: queue, ytdlpVersion: nil, languageService: nil)
            XCTAssertEqual(executor.executionState(for: download.id), .cancelling, "Cycle \(cycle)")

            for _ in 0..<50 where executor.executionState(for: download.id) != .idle {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(executor.executionState(for: download.id), .idle)
            XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path), "The stopped attempt's files must not leak into the retry")
            XCTAssertNil(download.scratchDirectory)
            XCTAssertEqual(download.status, .queued)
        }
    }

    func testStopDownloadWithFetchingPlaceholderUsesSanitizedURL() {
        let options = DownloadOptions.default
        let download = Download(
            url: "https://example.com/watch?v=xyz",
            options: options,
            title: Download.fetchingPlaceholder
        )
        let delegate = TestExecutorDelegate()
        let service = YtdlpService(processRunner: MockYtdlpProcessRunner())
        let executor = DownloadExecutor(ytdlpService: service, delegate: delegate)

        // Stopping this download must not crash or output ___FETCHING___
        executor.stopDownload(download, queue: DownloadQueue(), suppressNotification: false)
        XCTAssertEqual(download.status, .stopped)
    }
}

@MainActor
@Suite("Download activity assertion")
struct DownloadActivityAssertionTests {
    @Test func assertionIsHeldUntilEndedAndEndingIsIdempotent() {
        let executor = DownloadExecutor(ytdlpService: YtdlpService(processRunner: MockYtdlpProcessRunner()))
        let id = UUID()
        #expect(!executor.hasActivityAssertion(for: id))
        executor.beginActivityAssertion(for: id)
        executor.beginActivityAssertion(for: id)
        #expect(executor.hasActivityAssertion(for: id))
        executor.endActivityAssertion(for: id)
        executor.endActivityAssertion(for: id)
        #expect(!executor.hasActivityAssertion(for: id))
    }

    @Test func assertionIsReleasedWhenAnAttemptEndsWithoutRunning() async {
        let executor = DownloadExecutor(ytdlpService: YtdlpService(processRunner: MockYtdlpProcessRunner()))
        let download = Download(url: "https://example.com/v", options: .default, title: "t")
        download.status = .completed
        await executor.executeDownload(download, queue: DownloadQueue(), ytdlpVersion: nil, languageService: nil)
        #expect(!executor.hasActivityAssertion(for: download.id))
    }

    @Test func finishedOutputFileRejectsPathsOutsideSaveFolder() throws {
        let saveFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("siphon-finished-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: saveFolder) }

        let inside = saveFolder.appendingPathComponent("clip.mp4")
        #expect(DownloadExecutor.finishedOutputFile(in: "SIPHON_FINAL_PATH:\(inside.path)", saveFolder: saveFolder) == inside.standardizedFileURL.resolvingSymlinksInPath())
        #expect(DownloadExecutor.finishedOutputFile(in: "SIPHON_FINAL_PATH:../escape.mp4", saveFolder: saveFolder) == nil)
        #expect(DownloadExecutor.finishedOutputFile(in: "SIPHON_FINAL_PATH:/tmp/other.mp4", saveFolder: saveFolder) == nil)
        #expect(DownloadExecutor.finishedOutputFile(in: "SIPHON_FINAL_PATH:\(saveFolder.appendingPathComponent("note.txt").path)", saveFolder: saveFolder) == nil)
    }

    @Test func unwindingCancelledAttemptDoesNotOverwriteRetriedExitStatus() async {
        final class CancellingRunner: YtdlpProcessRunning, @unchecked Sendable {
            var onStart: (@Sendable () -> Void)?
            func runCommand(_ args: [String]) async throws -> String {
                throw CancellationError()
            }
            func runDownloadProcess(
                args: [String],
                saveFolder: URL,
                processController: DownloadProcessController?,
                onProgress: @escaping @Sendable (Double, String?, String?) -> Void,
                onOutput: @escaping @Sendable (String) -> Void
            ) async throws -> DownloadProcessResult {
                onStart?()
                throw YtdlpError.downloadFailed("Download was stopped.")
            }
        }
        let runner = CancellingRunner()
        let service = YtdlpService(processRunner: runner)
        service.ytdlpPath = URL(fileURLWithPath: "/usr/bin/true")
        let executor = DownloadExecutor(ytdlpService: service)
        let download = Download(url: "https://example.com/v", options: .default, title: "t")
        download.mediaInfo = MediaInfo(id: "1", title: "t", formats: [
            MediaFormat(formatId: "18", ext: "mp4", resolution: "640x360", vcodec: "avc1", acodec: "mp4a")
        ])
        download.status = .queued
        download.diagnostics.exitStatus = "pending"
        let task = Task {
            await executor.executeDownload(download, queue: DownloadQueue(), ytdlpVersion: "1.0", languageService: nil)
        }
        runner.onStart = {
            task.cancel()
        }
        await task.value
        #expect(download.diagnostics.exitStatus == "pending")
    }
}
