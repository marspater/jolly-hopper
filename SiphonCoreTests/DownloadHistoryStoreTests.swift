//
//  DownloadHistoryStoreTests.swift
//  SiphonTests
//

import XCTest
import Testing
import os
@testable import SiphonCore

@MainActor
final class DownloadHistoryStoreTests: XCTestCase {
    private var testDefaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "test.history.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        testDefaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    func testSaveAndLoadHistory() {
        let store = DownloadHistoryStore(userDefaults: testDefaults, historyKey: "test_history")
        let download = Download(url: "https://example.com/test", options: .default, title: "Test Video")
        var history: [HistoricDownload] = []

        store.addToHistory(download, history: &history)
        XCTAssertEqual(history.count, 1)

        let loaded = store.loadHistory()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.url, "https://example.com/test")
        XCTAssertEqual(loaded.first?.title, "Test Video")
    }

    func testHistoryCapNeverEvictsPausedJobs() {
        let store = DownloadHistoryStore(userDefaults: testDefaults, historyKey: "test_history")
        var history: [HistoricDownload] = []

        let paused = Download(url: "https://example.com/paused", options: .default, title: "Paused")
        paused.status = .paused
        store.addToHistory(paused, history: &history, skipSave: true)
        let collision = Download(url: "https://example.com/collision", options: .default, title: "Collision")
        collision.status = .fileExists
        store.addToHistory(collision, history: &history, skipSave: true)
        for index in 0..<DownloadHistoryStore.maxHistoryCount {
            let done = Download(url: "https://example.com/\(index)", options: .default, title: "Done \(index)")
            done.status = .completed
            store.addToHistory(done, history: &history, skipSave: true)
        }

        XCTAssertEqual(history.count, DownloadHistoryStore.maxHistoryCount)
        XCTAssertTrue(history.contains { $0.id == paused.id }, "The oldest entry was paused, so a finished one must go instead")
        XCTAssertTrue(history.contains { $0.id == collision.id }, "A filename collision still awaits the user's choice")
        XCTAssertFalse(history.contains { $0.url == "https://example.com/1" })
    }

    func testHistoryStripsSecretsFromLogsAndAdvancedArguments() {
        var options = DownloadOptions.default
        options.additionalArguments = "--add-header Authorization:Bearer super_secret --proxy https://user:pass@example.com"
        options.rawCookies = "session=secret"
        options.rawUserAgent = "FixtureBrowser/1.0"
        options.browserCookieSource = "firefox"

        let download = Download(
            url: "https://example.com/video",
            options: options,
            title: "Sensitive"
        )
        download.log = "failed https://cdn.example.com/master.m3u8?token=secret_token&expires=999"
        download.errorMessage = "request token=another_secret"
        download.thumbnailURL = URL(string: "https://cdn.example.com/thumb.jpg?token=thumb_secret")

        let historic = HistoricDownload(download: download)

        XCTAssertNil(historic.options.rawCookies)
        XCTAssertNil(historic.options.rawUserAgent)
        XCTAssertNil(historic.options.browserCookieSource)
        XCTAssertNil(historic.browserCookieSource)
        XCTAssertNil(historic.options.additionalArguments)
        XCTAssertNil(historic.thumbnailURL)
        XCTAssertFalse(historic.log.contains("secret_token"))
        XCTAssertFalse(historic.log.contains("expires=999"))
        XCTAssertFalse(historic.errorMessage?.contains("another_secret") == true)
    }

    func testAddToHistoryCapsAt500() {
        let store = DownloadHistoryStore(userDefaults: testDefaults, historyKey: "test_history")
        var history: [HistoricDownload] = []

        for i in 0..<505 {
            let dl = Download(url: "https://example.com/video/\(i)", options: .default, title: "Video \(i)")
            store.addToHistory(dl, history: &history, skipSave: true)
        }

        XCTAssertEqual(history.count, 500)
        XCTAssertEqual(history.first?.title, "Video 5")
        XCTAssertEqual(history.last?.title, "Video 504")
    }

    func testCorruptedHistoryRepair() throws {
        let key = "test_history_corrupt"
        let store = DownloadHistoryStore(userDefaults: testDefaults, historyKey: key)

        let validDownload = Download(url: "https://example.com/valid", options: .default, title: "Valid")
        let validHistoric = HistoricDownload(download: validDownload)
        let validData = try JSONEncoder().encode(validHistoric)
        let validDict = try JSONSerialization.jsonObject(with: validData)

        let invalidDict: [String: Any] = ["invalid_key": "not a historic download"]

        let rawArray: [Any] = [validDict, invalidDict]
        let serialized = try JSONSerialization.data(withJSONObject: rawArray)
        testDefaults.set(serialized, forKey: key)

        let loaded = store.loadHistory()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.title, "Valid")
    }

    func testNonArrayHistoryJSONLogsWarning() {
        let key = "test_history_non_array"
        let logged = OSAllocatedUnfairLock<[(String, CoreLogLevel)]>(initialState: [])
        let store = DownloadHistoryStore(userDefaults: testDefaults, historyKey: key) { message, level in
            logged.withLock { $0.append((message, level)) }
        }
        testDefaults.set(Data(#"{"unexpected":"object"}"#.utf8), forKey: key)

        let loaded = store.loadHistory()
        XCTAssertTrue(loaded.isEmpty)
        XCTAssertTrue(logged.withLock { $0.contains { $0.1 == .warning } })
    }

    func testRestoreDownloadsDeduplication() {
        let dl1 = Download(url: "https://example.com/1", options: .default, title: "1")
        dl1.status = .completed
        let dl2 = Download(url: "https://example.com/2", options: .default, title: "2")
        dl2.status = .downloading // Should transition to .stopped

        let history = [HistoricDownload(download: dl1), HistoricDownload(download: dl2)]
        let existing = [Download(url: "https://example.com/existing", options: .default, title: "Existing")]

        let restored = DownloadHistoryStore.restoreDownloads(from: history, existingDownloads: existing)
        XCTAssertEqual(restored.count, 3)
        XCTAssertEqual(restored[0].title, "Existing")
        XCTAssertEqual(restored[1].title, "1")
        XCTAssertEqual(restored[1].status, .completed)
        XCTAssertEqual(restored[2].title, "2")
        XCTAssertEqual(restored[2].status, .stopped)
    }

    func testRestoredHistoryKeepsArrivalOrderWithNewJobs() {
        let store = DownloadHistoryStore(userDefaults: testDefaults, historyKey: "test_history_order")
        var history: [HistoricDownload] = []
        for title in ["Old", "Middle", "Newest finished"] {
            let dl = Download(url: "https://example.com/\(title)", options: .default, title: title)
            dl.status = .completed
            store.addToHistory(dl, history: &history, skipSave: true)
        }

        var downloads = DownloadHistoryStore.restoreDownloads(from: history, existingDownloads: [])
        downloads.append(Download(url: "https://example.com/new", options: .default, title: "New job"))

        XCTAssertEqual(downloads.map(\.title), ["Old", "Middle", "Newest finished", "New job"])
    }

    func testRestoreDownloadsCleansesFetchingPlaceholder() {
        let dl = Download(url: "https://www.boyfriendtv.com/videos/999/amazing-clip", options: .default, title: "Custom")
        var historic = HistoricDownload(download: dl)
        historic.title = "___FETCHING___" // simulate legacy corrupted history entry

        let restored = DownloadHistoryStore.restoreDownloads(from: [historic], existingDownloads: [])
        XCTAssertEqual(restored.count, 1)
        XCTAssertNotEqual(restored.first?.title, "___FETCHING___")
        XCTAssertEqual(restored.first?.title, "Amazing Clip")
    }
    func testPausedHistoryPreservesOwnedScratchDirectoryAndCreationDate() throws {
        let store = DownloadHistoryStore(userDefaults: testDefaults, historyKey: "test_history")
        let scratch = ScratchDirectoryPolicy.makeURL()
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let createdAt = Date(timeIntervalSince1970: 1_700_000_123)
        var options = DownloadOptions.default
        options.browserCookieSource = "firefox"
        let download = Download(
            url: "https://example.com/paused",
            options: options,
            title: "Paused",
            createdAt: createdAt
        )
        download.status = .paused
        download.progress = 0.51
        download.scratchDirectory = scratch

        var history: [HistoricDownload] = []
        store.addToHistory(download, history: &history)
        let loaded = store.loadHistory()
        let restored = try XCTUnwrap(
            DownloadHistoryStore.restoreDownloads(from: loaded, existingDownloads: []).first
        )

        XCTAssertEqual(restored.status, .paused)
        XCTAssertEqual(restored.createdAt, createdAt)
        XCTAssertEqual(restored.progress, 0.51)
        XCTAssertEqual(restored.options.browserCookieSource, "firefox")
        XCTAssertEqual(restored.scratchDirectory?.standardizedFileURL.path, scratch.standardizedFileURL.path)
    }

    func testRetryableHistoryPreservesBrowserFamilyWithoutSecrets() {
        for status in [DownloadStatus.failed, .stopped, .fileExists] {
            var options = DownloadOptions.default
            options.browserCookieSource = "chromium-based"
            options.rawCookies = "session=secret"
            options.rawUserAgent = "FixtureBrowser/1.0"
            options.additionalArguments = "--add-header Authorization: secret"

            let download = Download(
                url: "https://example.com/retryable/\(status.rawValue)",
                options: options,
                title: "Retryable"
            )
            download.status = status

            let historic = HistoricDownload(download: download)
            let restored = historic.toDownload()

            XCTAssertEqual(historic.browserCookieSource, "chromium-based")
            XCTAssertEqual(restored.options.browserCookieSource, "chromium-based")
            XCTAssertNil(restored.options.rawCookies)
            XCTAssertNil(restored.options.rawUserAgent)
            XCTAssertNil(restored.options.additionalArguments)
        }
    }

    func testCompletedHistoryDoesNotPersistBrowserFamily() {
        var options = DownloadOptions.default
        options.browserCookieSource = "chromium-based"
        let download = Download(
            url: "https://example.com/completed",
            options: options,
            title: "Completed"
        )
        download.status = .completed

        let historic = HistoricDownload(download: download)

        XCTAssertNil(historic.browserCookieSource)
        XCTAssertNil(historic.toDownload().options.browserCookieSource)
    }

    func testHistoryDoesNotPersistUnownedScratchDirectory() {
        let download = Download(url: "https://example.com/paused", options: .default)
        let unowned = FileManager.default.temporaryDirectory
            .appendingPathComponent("siphon_scratch_not-a-uuid-\(UUID().uuidString)", isDirectory: true)
        download.status = .paused
        download.scratchDirectory = unowned

        let historic = HistoricDownload(download: download)
        XCTAssertNil(historic.scratchDirectoryPath)
    }

    func testTerminalHistoryDoesNotPersistOwnedScratchDirectory() throws {
        let scratch = ScratchDirectoryPolicy.makeURL()
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        for status in [DownloadStatus.stopped, .failed, .completed] {
            let download = Download(
                url: "https://example.com/terminal/\(status.rawValue)",
                options: .default,
                title: "Terminal"
            )
            download.status = status
            download.scratchDirectory = scratch

            let historic = HistoricDownload(download: download)
            XCTAssertNil(
                historic.scratchDirectoryPath,
                "Only paused and file-exists jobs should retain resumable scratch paths in history"
            )
        }

        let collided = Download(url: "https://example.com/terminal/collided", options: .default, title: "Collided")
        collided.status = .fileExists
        collided.scratchDirectory = scratch
        XCTAssertEqual(HistoricDownload(download: collided).scratchDirectoryPath, scratch.path,
                       "Overwrite or New Name resumes the paused attempt's partial data")
    }
}

@MainActor
@Suite struct DownloadHistorySizeLimitTests {
    @Test func oversizedHistoryTrimsOldLogsBelowPreferencesLimit() throws {
        let suiteName = "test.history.size.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = "test_history_oversized"
        let store = DownloadHistoryStore(userDefaults: defaults, historyKey: key)
        var history: [HistoricDownload] = []
        for i in 0..<500 {
            let dl = Download(url: "https://example.com/video/\(i)", options: .default, title: "Video \(i)")
            dl.status = i == 0 ? .paused : .completed
            dl.log = String(repeating: "x", count: 9_000)
            store.addToHistory(dl, history: &history, skipSave: true)
        }
        store.saveHistory(history)

        let data = try #require(defaults.data(forKey: key))
        #expect(data.count < 4_194_304)
        let loaded = store.loadHistory()
        #expect(loaded.count == 500)
        #expect(try #require(loaded.first { $0.status == .paused }).log.isEmpty == false)
    }

    @Test func oversizedLiveEntriesStillPersistWithoutLogs() throws {
        let suiteName = "test.history.size.live.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = "test_history_oversized_live"
        let store = DownloadHistoryStore(userDefaults: defaults, historyKey: key)
        var history: [HistoricDownload] = []
        for i in 0..<150 {
            let dl = Download(url: "https://example.com/video/\(i)", options: .default, title: "Video \(i)")
            dl.status = .paused
            dl.log = String(repeating: "x", count: 30_000)
            store.addToHistory(dl, history: &history, skipSave: true)
        }
        store.saveHistory(history)

        let data = try #require(defaults.data(forKey: key))
        #expect(data.count <= DownloadHistoryStore.maxEncodedHistoryBytes)
        #expect(store.loadHistory().count == 150)
    }

    @Test func oversizedFilePathsDropOldestFinishedEntriesButKeepPaused() throws {
        let suiteName = "test.history.size.paths.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = "test_history_oversized_paths"
        let store = DownloadHistoryStore(userDefaults: defaults, historyKey: key)
        var history: [HistoricDownload] = []
        // Big playlists: path lists alone pass the limit once logs are gone.
        let paths = (0..<3_000).map { URL(fileURLWithPath: "/Users/someone/Movies/Playlist/Entry number \($0) with a long title.mp4") }
        for i in 0..<40 {
            let dl = Download(url: "https://example.com/playlist/\(i)", options: .default, title: "Playlist \(i)")
            dl.status = i == 0 ? .paused : .completed
            dl.filePaths = paths
            store.addToHistory(dl, history: &history, skipSave: true)
        }
        store.saveHistory(history)

        let data = try #require(defaults.data(forKey: key))
        #expect(data.count <= DownloadHistoryStore.maxEncodedHistoryBytes)
        let loaded = store.loadHistory()
        #expect(loaded.contains { $0.status == .paused })
        #expect(loaded.last?.title == "Playlist 39", "Newest entries survive")
        #expect(loaded.count < 40)
    }
}
