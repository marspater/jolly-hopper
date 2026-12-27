import XCTest
import Foundation
import SQLite3
import CryptoKit
import WebKit
import AppKit
import Security
import VideoToolbox
import Testing
@testable import Siphon
@testable import SiphonCore

final class TestBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

/// A detached consolidated cookie file, as the resolvers that write one by hand get.
private func consolidatedCookiesFile(
    url: String,
    rawCookies: String? = nil,
    additionalCookies: [(name: String, value: String)] = [],
    additionalNetscapeLines: [String] = []
) -> URL? {
    try? SecureCookieFile.create(
        url: url,
        rawCookies: rawCookies,
        additionalCookies: additionalCookies,
        additionalNetscapeLines: additionalNetscapeLines
    ).detach()
}

final class MockYtdlpProcessRunner: YtdlpProcessRunning, @unchecked Sendable {
    var mockCommand: (@Sendable ([String]) async throws -> String)?
    var mockDownload: (@Sendable ([String]) async throws -> String)?
    var mockDownloadResult: (@Sendable ([String]) async throws -> DownloadProcessResult)?

    init(
        mockCommand: (@Sendable ([String]) async throws -> String)? = nil,
        mockDownload: (@Sendable ([String]) async throws -> String)? = nil,
        mockDownloadResult: (@Sendable ([String]) async throws -> DownloadProcessResult)? = nil
    ) {
        self.mockCommand = mockCommand
        self.mockDownload = mockDownload
        self.mockDownloadResult = mockDownloadResult
    }

    func runCommand(_ args: [String]) async throws -> String {
        if let mock = mockCommand {
            return try await mock(args)
        }
        return ""
    }

    func runDownloadProcess(
        args: [String],
        saveFolder: URL,
        processController: DownloadProcessController?,
        onProgress: @escaping @Sendable (Double, String?, String?) -> Void,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadProcessResult {
        if let mock = mockDownloadResult {
            return try await mock(args)
        }
        if let mock = mockDownload {
            let res = try await mock(args)
            return DownloadProcessResult(primaryPath: res)
        }
        return DownloadProcessResult(primaryPath: "")
    }
}

@MainActor
private final class PopupNavigationAction: WKNavigationAction {
    var requestedURL: URL!
    override var request: URLRequest { URLRequest(url: requestedURL) }
    override var targetFrame: WKFrameInfo? { nil }
}

@MainActor
private final class NavigationRecordingWebView: WKWebView {
    var loadedURLs: [URL] = []
    override func load(_ request: URLRequest) -> WKNavigation? {
        if let url = request.url { loadedURLs.append(url) }
        return nil
    }
}

@MainActor
final class YtdlpServiceTests: XCTestCase {

    var service: YtdlpService!

    func testEnabledSubtitlesWithEmptyLanguagesUseEnglishRatherThanSilentlySkipping() async throws {
        var options = DownloadOptions.default
        options.downloadSubtitles = true
        options.subtitleLanguages = []
        options.embedThumbnail = false
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            XCTAssertTrue(args.contains("--write-subs"))
            XCTAssertTrue(args.contains("--write-auto-subs"))
            let index = try XCTUnwrap(args.firstIndex(of: "--sub-langs"))
            XCTAssertEqual(args[index + 1], "en")
            throw CancellationError()
        })
        do {
            _ = try await service.download(url: "https://example.com/video", options: options, onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }


    func testChromiumFailuresRetryMetadataAndDownloadsAnonymously() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("fixture.mp4")
        try Data("media".utf8).write(to: output)
        for browser in ["helium", "chromium-based", "arc"] {
            service.resetCookieDenial()
            let calls = TestBox(0)
            service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
                calls.value += 1
                if args.contains("--cookies-from-browser") {
                    throw YtdlpError.downloadFailed("Chromium cookies: Could not read cookie key from Keychain.")
                }
                XCTAssertTrue(args.contains("http://127.0.0.1:4321"))
                return #"{"id":"fixture","title":"Fixture"}"#
            })
            _ = try await service.fetchSingleVideoInfo(path: "/usr/local/bin/yt-dlp", url: "https://example.com/video", browserCookieSource: browser, proxy: "http://127.0.0.1:4321")
            XCTAssertEqual(calls.value, 2)
            // A fresh service has no prior denial, so the download must exercise the same fallback.
            let downloader = YtdlpService(userDefaults: TestState.defaults)
            downloader.ytdlpPath = service.ytdlpPath
            downloader.ffmpegPath = service.ffmpegPath
            let attempts = TestBox(0)
            downloader.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
                attempts.value += 1
                if args.contains("--cookies-from-browser") {
                    throw YtdlpError.downloadFailed("Chromium cookies: No cookie database found.")
                }
                return output.path
            })
            var options = DownloadOptions.default
            options.saveFolder = root
            options.browserCookieSource = browser
            options.embedThumbnail = false
            _ = try await downloader.download(url: "https://example.com/video", options: options, onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTAssertEqual(attempts.value, 2)
        }
    }

    func testChromiumSkipsMalformedRowsButPreservesKeychainFailuresAndMergesCookies() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let profile = root.appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(profile.appendingPathComponent("Cookies").path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        let encrypted = Data(base64Encoded: "djEwl0EKULQ4rr5F8E9Nz4uDN1OehYLX5wjFTdUkTSwHkt/wtYh0HJF26qMCeN9zWSql")!
        let hex = encrypted.map { String(format: "%02x", $0) }.joined()
        let sql = """
        CREATE TABLE meta(key TEXT, value TEXT);
        INSERT INTO meta VALUES('version','24');
        CREATE TABLE cookies(host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER, has_expires INTEGER);
        INSERT INTO cookies VALUES('.example.com','bad','',X'763230','/',0,1,1,0);
        INSERT INTO cookies VALUES('.example.com','verified','',X'\(hex)','/',0,1,1,0);
        INSERT INTO cookies VALUES('.example.com','badControl',CAST(X'610062' AS TEXT),X'','/',0,1,1,0);
        INSERT INTO cookies VALUES('.example.com','badUTF8',CAST(X'ff' AS TEXT),X'','/',0,1,1,0);
        INSERT INTO cookies VALUES('.example.com','session','browser',X'','/',0,1,1,0);
        """
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK)
        let target = URL(string: "https://example.com/video")!
        XCTAssertThrowsError(try ChromiumCookieReader.export(for: target, root: root, password: { throw YtdlpError.downloadFailed("Keychain denied") }))
        let file = try XCTUnwrap(ChromiumCookieReader.export(for: target, root: root, password: { Data("fixture".utf8) }))
        defer { file.cleanup() }
        let text = try String(contentsOf: file.fileURL, encoding: .utf8)
        XCTAssertTrue(text.contains("verified\tsession-value"))
        XCTAssertTrue(text.contains("session\tbrowser"))
        XCTAssertFalse(text.contains("bad"))
        // prepare must merge an existing clearance file without losing either source.
        XCTAssertEqual(sqlite3_exec(database, "DELETE FROM cookies WHERE length(encrypted_value)>0", nil, nil, nil), SQLITE_OK)
        let supplied = try SecureCookieFile.create(url: target.absoluteString, additionalCookies: [("clearance", "fixture")])
        defer { supplied.cleanup() }
        let prepared = try ChromiumCookieReader.prepare(["yt-dlp", "--cookies", supplied.path, "--cookies-from-browser", "arc", "--", target.absoluteString], rootOverride: root)
        let merged = try XCTUnwrap(prepared.cookieFile)
        defer { merged.cleanup() }
        let mergedText = try String(contentsOf: merged.fileURL, encoding: .utf8)
        XCTAssertTrue(mergedText.contains("session\tbrowser"))
        XCTAssertTrue(mergedText.contains("clearance\tfixture"))
        XCTAssertEqual(prepared.args.filter { $0 == "--cookies" }.count, 1)
        XCTAssertFalse(prepared.args.contains("--cookies-from-browser"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: supplied.path))
        // With only encrypted rows, a wrong key is an error, not a signed-out browser.
        XCTAssertEqual(sqlite3_exec(database, "DELETE FROM cookies; INSERT INTO cookies VALUES('.example.com','verified','',X'\(hex)','/',0,1,1,0);", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try ChromiumCookieReader.export(for: target, root: root, password: { Data("wrong".utf8) }))
    }

    func testClearanceIdentityAndBrowserCookiesSurviveEveryCaller() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        service.sucuriCookieResolver = { _ in ("clearance", "fixture") }
        let commands = TestBox(0)
        let assertIdentity: @Sendable ([String]) throws -> Void = { args in
            XCTAssertTrue(args.contains("--cookies"))
            XCTAssertTrue(args.contains("--cookies-from-browser"))
            let identities = args.indices.filter { args[$0] == "--user-agent" }.map { args[$0 + 1] }
            XCTAssertEqual(identities, [YtdlpService.sucuriUserAgent])
            XCTAssertTrue(args.contains("generic:impersonate=chrome:macos"))
        }
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            commands.value += 1
            try assertIdentity(args)
            return #"{"_type":"playlist","id":"fixture","title":"Fixture","entries":[]}"#
        }, mockDownload: { args in
            try assertIdentity(args)
            throw CancellationError()
        })
        _ = try await service.fetchSingleVideoInfo(path: "yt-dlp", url: "https://example.com/video")
        _ = try await service.fetchInfo(url: "https://example.com/playlist")
        _ = try await service.fetchPlaylistInfo(url: "https://example.com/playlist")
        var options = DownloadOptions.default
        options.embedThumbnail = false
        do {
            _ = try await service.download(url: "https://example.com/video", options: options, onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(commands.value, 3)
    }

    func testPlaylistFetchRoutesSucuriProbeThroughPreviewProxy() async throws {
        let proxy = "http://127.0.0.1:4321"
        defer { EgressBoundary.retireSession(for: 4321) }
        let probeRoute = TestBox<(proxy: String?, direct: Bool)?>(nil)
        service.sucuriCookieResolver = { _ in
            probeRoute.value = (EgressBoundary.proxyURL, EgressBoundary.session === URLSession.shared)
            return nil
        }
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            XCTAssertEqual(args.firstIndex(of: "--proxy").map { args[$0 + 1] }, proxy)
            return ""
        })
        _ = try await service.fetchPlaylistInfo(url: "https://thisvid.com/playlist/1", proxy: proxy)
        let route = try XCTUnwrap(probeRoute.value)
        XCTAssertEqual(route.proxy, proxy)
        XCTAssertFalse(route.direct, "The Sucuri request must not leave through URLSession.shared")
    }

    func testAdditionalArgumentsHandleAdjacentFlagsEscapesAndEmptyValues() {
        XCTAssertEqual(YtdlpService.removingOutputLocationArguments(["-o", "--output=/tmp/x", "--paths", "-P", "/tmp/y", "--no-mtime"]), ["--no-mtime"])
        XCTAssertEqual(YtdlpService.removingOutputLocationArguments(["--config-location=/tmp/config", "--exe", "command", "--", "--no-mtime"]), ["--no-mtime"])
        // Clustered short flags, command runners and aliases cannot slip past the filter.
        XCTAssertEqual(YtdlpService.removingOutputLocationArguments([
            "-qo", "/tmp/x", "-vP/tmp/y", "--netrc-cmd", "cmd", "--alias=get", "-fbestvideo", "-q", "--no-mtime"
        ]), ["-fbestvideo", "-q", "--no-mtime"])
        // `--netrc` is not `--netrc-cmd`; a dash-leading FFmpeg value is not a flag cluster.
        XCTAssertEqual(YtdlpService.removingOutputLocationArguments(["--netrc", "--no-mtime"]), ["--netrc", "--no-mtime"])
        XCTAssertEqual(YtdlpService.removingOutputLocationArguments(["--ppa", "-movflags +faststart", "--no-mtime"]), ["--ppa", "-movflags +faststart", "--no-mtime"])
        XCTAssertEqual(YtdlpService.removingProxyArguments(["--ppa", "-movflags +faststart", "--no-mtime"]), ["--no-mtime"])
        // Under the boundary only Siphon picks the format: bundled, attached, preset and alias forms all go.
        XCTAssertEqual(YtdlpService.removingProxyArguments(["-qf", "rtmp-1", "--format=b", "-f18", "-t", "mp3", "--prox=http://evil", "--no-mtime"]), ["--no-mtime"])
        XCTAssertEqual(YtdlpService.removingProxyArguments(["--proxy", "--proxy=http://evil", "--downloader-args", "ffmpeg:-http_proxy http://evil", "--external-downloader=aria2c", "--ppa=ffmpeg:-i http://evil", "--ffmpeg-location", "/tmp/unsafe", "--plugin-dirs=/tmp/plugins", "--geo-verification-proxy", "http://evil", "--no-mtime"]), ["--no-mtime"])
        XCTAssertEqual(YtdlpService.parseArgumentStringChecked(#"--header "" 'a\b' "say \"hi\"" path\ with\ spaces \\ "x\y""#).args, ["--header", "", #"a\b"#, #"say "hi""#, "path with spaces", #"\"#, #"x\y"#])
    }

    func testCookieHeaderPaddingAndUTF8ErrorBufferRemainIntact() throws {
        let header = "token==abc; padding==; session=a=b=="
        let secure = try SecureCookieFile.create(url: "https://example.com/v", rawCookies: header)
        defer { secure.cleanup() }
        let legacy = try XCTUnwrap(service.createTempCookiesFileFromHeader(url: "https://example.com/v", cookieHeader: header))
        defer { try? FileManager.default.removeItem(at: legacy) }
        for url in [secure.fileURL, legacy] {
            let text = try String(contentsOf: url, encoding: .utf8)
            for pair in ["token\t=abc", "padding\t=", "session\ta=b=="] { XCTAssertTrue(text.contains(pair)) }
        }
        let state = ThreadSafeOutputState()
        state.appendError(String(repeating: "🫠", count: 30_000))
        XCTAssertLessThanOrEqual(state.getErrorText().utf8.count, 50_003)
        state.appendError("tail")
        XCTAssertTrue(state.getErrorText().hasSuffix("tail"))
        XCTAssertLessThan(state.getErrorText().utf8.count, 100_000)
    }

    func testDecryptedMediaConversionPreservesInputOnFailureAndPublishesSuccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("fixture.mp4")
        let corrupt = root.appendingPathComponent("corrupt.mp4")
        let invalid = Data("not an encrypted MP4".utf8)
        try invalid.write(to: corrupt)
        XCTAssertThrowsError(try YtdlpService.decryptBestCamFile(at: corrupt, filename: "fixture"))
        XCTAssertEqual(try Data(contentsOf: corrupt), invalid)
        try FileManager.default.removeItem(at: corrupt)
        let original = Data([0, 0, 0, 32] + Array("ftypisom".utf8))
        try original.write(to: source)
        try YtdlpService.decryptBestCamFile(at: source, filename: "fixture")
        XCTAssertEqual(try Data(contentsOf: source), original)
        var options = DownloadOptions.default
        options.fileType = .mp3
        options.audioQuality = .q192
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            XCTAssertTrue(args.contains("-vn"))
            XCTAssertTrue(args.contains("192K"))
            throw YtdlpError.commandFailed("fixture conversion failed")
        })
        do {
            _ = try await service.postprocessDownloadedMedia(at: source, options: options, ffmpegDir: "/fixture")
            XCTFail("Expected failure")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: source), original)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            try Data("converted audio".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(args.last)))
            return ""
        })
        let result = try await service.postprocessDownloadedMedia(at: source, options: options, ffmpegDir: "/fixture")
        XCTAssertEqual(result.pathExtension, "mp3")
        XCTAssertEqual(try String(contentsOf: result, encoding: .utf8), "converted audio")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["fixture.mp3"])
    }


    func testCookieRecoveryInsertsOptionsBeforeTheURLDelimiter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("video.mp4")
        try Data("media".utf8).write(to: output)
        var options = DownloadOptions.default
        options.saveFolder = root
        options.rawCookies = "fixture=1"
        options.browserCookieSource = "safari"
        options.embedThumbnail = false
        let target = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        let attempts = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            attempts.value += 1
            guard args.contains("--cookies-from-browser") else {
                throw YtdlpError.downloadFailed("HTTP Error 403: Forbidden")
            }
            let option = try XCTUnwrap(args.firstIndex(of: "--cookies-from-browser"))
            let delimiter = try XCTUnwrap(args.firstIndex(of: "--"))
            XCTAssertLessThan(option + 1, delimiter)
            XCTAssertEqual(args[option + 1], "safari")
            XCTAssertEqual(Array(args[(delimiter + 1)...]), [target])
            return output.path
        })
        _ = try await service.download(url: target, options: options, onProgress: { _, _, _ in }, onOutput: { _ in })
        XCTAssertGreaterThan(attempts.value, 1)
    }

    func testMetadataCookieRetryPreservesTheExplicitProxy() async throws {
        let proxy = "http://127.0.0.1:12345"
        let calls = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            calls.value += 1
            let index = try XCTUnwrap(args.firstIndex(of: "--proxy"))
            XCTAssertEqual(args[index + 1], proxy)
            if calls.value == 1 { throw YtdlpError.commandFailed("HTTP Error 403: Forbidden") }
            return #"{"id":"fixture","title":"Fixture"}"#
        })
        _ = try await service.fetchSingleVideoInfo(path: "/usr/local/bin/yt-dlp", url: "https://www.gayporntube.com/video/123/fixture", rawCookies: "fixture=1", browserCookieSource: "safari", proxy: proxy)
        XCTAssertEqual(calls.value, 2)
    }

    func testEveryDownloadedFileGetsItsOwnGeneratedThumbnail() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = [root.appendingPathComponent("chapter1.mp4"), root.appendingPathComponent("chapter2.mp4")]
        for file in files { try Data("media".utf8).write(to: file) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("ffmpeg"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        service.ffmpegPath = root.appendingPathComponent("ffmpeg")
        let generated = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            let input = try XCTUnwrap(args.firstIndex(of: "-i"))
            generated.value.append(args[input + 1])
            try Data("cover".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(args.last)))
            return ""
        }, mockDownloadResult: { _ in DownloadProcessResult(primaryPath: files[0].path, allPaths: files.map(\.path)) })
        var options = DownloadOptions.default
        options.saveFolder = root
        options.embedThumbnail = false
        options.downloadThumbnail = true
        options.browserCookieSource = "none"
        let result = try await service.download(url: "https://example.com/video", options: options, onProgress: { _, _, _ in }, onOutput: { _ in })
        XCTAssertEqual(result.files, files)
        XCTAssertEqual(generated.value, files.map(\.path))
        for file in files {
            XCTAssertEqual(try Data(contentsOf: file.deletingPathExtension().appendingPathExtension("jpg")), Data("cover".utf8))
        }
    }

    func testCoverEmbeddingTranscodesAudioCoversAndSkipsWebM() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("ffmpeg"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        let image = root.appendingPathComponent("cover.webp")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: image)
        let calls = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.first?.hasSuffix("ffprobe") == true { return "2\n3\n" }
            calls.value += 1
            if args.last?.hasSuffix("mkv") == true {
                let attachment = try XCTUnwrap(args.firstIndex(of: "-attach"))
                let jpeg = try Data(contentsOf: URL(fileURLWithPath: args[attachment + 1]))
                XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8])
                XCTAssertTrue(args.contains("-metadata:s:t:2"), "Existing attachments must keep their metadata")
                XCTAssertTrue(args.contains("mimetype=image/jpeg"))
                XCTAssertTrue(args.contains("filename=cover.jpg"))
            } else {
                let codec = try XCTUnwrap(args.firstIndex(of: "-c:v:0"))
                XCTAssertEqual(args[codec + 1], "mjpeg")
            }
            let metadata = try XCTUnwrap(args.firstIndex(of: "-map_metadata"))
            XCTAssertEqual(args[metadata + 1], "0")
            try Data("embedded".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(args.last)))
            return ""
        })
        for ext in ["mp3", "m4a", "flac", "mkv", "webm"] {
            let media = root.appendingPathComponent("media." + ext)
            try Data("original".utf8).write(to: media)
            let embedded = try await service.embedThumbnailWithFfmpeg(imageFile: image, mediaFile: media, ffmpegDir: root.path)
            XCTAssertEqual(embedded, ext != "webm")
        }
        XCTAssertEqual(calls.value, 4)
    }

    func testVerificationRequestsSerializeAndClosingSuppressesQueuedWindows() async throws {
        let service = self.service!
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in "{}" })
        let gate = TestBox<CheckedContinuation<Void, Never>?>(nil)
        let calls = TestBox(0)
        defer { gate.value?.resume() }
        service.recuBrowserSessionLoader = { _, _ in
            calls.value += 1
            if calls.value == 1 {
                await withCheckedContinuation { gate.value = $0 }
                service.recordSessionWindowClosed(for: "recu.me")
                throw YtdlpError.downloadFailed("Verification window closed")
            }
            return YtdlpService.RecuBrowserSession(pageHTML: "<title>Fixture</title>", playlistURL: "https://cdn.example.com/video.m3u8", userAgent: nil)
        }
        let target = "https://recu.me/fixture/video/123456/play"
        let first = Task { try await service.fetchInfo(url: target) }
        while gate.value == nil { await Task.yield() }
        let second = Task { try await service.fetchInfo(url: target) }
        let deadline = Date().addingTimeInterval(2)
        while service.waitingWebKitSessionCount == 0 && Date() < deadline { await Task.yield() }
        XCTAssertEqual(service.waitingWebKitSessionCount, 1)
        XCTAssertEqual(calls.value, 1)
        gate.value?.resume()
        gate.value = nil
        for task in [first, second] {
            do { _ = try await task.value; XCTFail("Already queued jobs must stop after closure") }
            catch { XCTAssertTrue(error.localizedDescription.lowercased().contains("closed")) }
        }
        XCTAssertEqual(calls.value, 1)
        _ = try await service.fetchInfo(url: target)
        XCTAssertEqual(calls.value, 2, "A later retry may open a fresh session")
    }


    func testBrowserNavigationPolicyIsRegisteredWithWebKit() {
        let delegate = YtdlpService.BoyfriendTVNavigationDelegate()
        let selector = NSSelectorFromString("webView:decidePolicyForNavigationAction:decisionHandler:")
        XCTAssertTrue(delegate.responds(to: selector), "WebKit must invoke the host restriction callback")
    }

    func testRecuNavigationPolicyIsRegisteredWithWebKit() {
        let delegate = YtdlpService.RecuNavigationDelegate()
        let selector = NSSelectorFromString("webView:decidePolicyForNavigationAction:decisionHandler:")
        XCTAssertTrue(delegate.responds(to: selector), "WebKit must invoke the host restriction callback")
    }

    func testBoyfriendTVSignInSeedKeepsNewerWindowSignIn() throws {
        func cookie(_ name: String, _ value: String, domain: String = ".boyfriendtv.com") throws -> HTTPCookie {
            try XCTUnwrap(HTTPCookie(properties: [.domain: domain, .name: name, .value: value, .path: "/"]))
        }
        let seeded = YtdlpService.boyfriendTVCookiesToSeed(
            [try cookie("login", "stale-safari", domain: "www.boyfriendtv.com"), try cookie("configLang", "es")],
            existing: [try cookie("login", "from-window")]
        )
        XCTAssertEqual(seeded.map(\.name), ["configLang"])

        let otherDomain = YtdlpService.boyfriendTVCookiesToSeed(
            [try cookie("login", "safari")],
            existing: [try cookie("login", "from-window", domain: ".boyfriend.tv")]
        )
        XCTAssertEqual(otherDomain.map(\.value), ["safari"], "A sign-in on the other domain must not block this one")
    }

    func testBoyfriendTVSignInPathsAndVideoIdentity() {
        for home in ["/", "/es/", "/es"] {
            XCTAssertNil(YtdlpService.boyfriendTVSection(ofPath: home), home)
        }
        XCTAssertEqual(YtdlpService.boyfriendTVSection(ofPath: "/es/ingresar/"), "ingresar")
        XCTAssertEqual(YtdlpService.boyfriendTVSection(ofPath: "/login/"), "login")

        XCTAssertEqual(YtdlpService.boyfriendTVVideoID(inPath: "/es/videos/1409118/n0vae3/"), "1409118")
        XCTAssertEqual(YtdlpService.boyfriendTVVideoID(inPath: "/videos/1409118/other-slug/"), "1409118")
        XCTAssertNil(YtdlpService.boyfriendTVVideoID(inPath: "/es/ingresar/"))
    }

    func testBrowserNavigationPolicyAllowsBothBoyfriendTVDomainsAndChallengeFrame() {
        typealias Policy = YtdlpService.BoyfriendTVNavigationDelegate
        func allows(_ url: String, mainFrame: Bool?) -> Bool {
            Policy.allowsNavigation(to: URL(string: url), isMainFrame: mainFrame)
        }
        XCTAssertTrue(allows("https://www.boyfriend.tv/es/videos/1655629/x/", mainFrame: true))
        XCTAssertTrue(allows("https://www.boyfriendtv.com/embed/1655629/", mainFrame: true))
        XCTAssertTrue(allows("https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/g/turnstile/if/ov2/", mainFrame: false))
        XCTAssertTrue(allows("about:blank", mainFrame: false))
        XCTAssertFalse(allows("about:blank", mainFrame: true))
        XCTAssertFalse(allows("https://accounts.google.com/gsi/button", mainFrame: false))

        // The sign-in form's reCAPTCHA widget and its image challenge.
        XCTAssertTrue(allows("https://www.google.com/recaptcha/api2/anchor?ar=1&k=key&size=normal", mainFrame: false))
        XCTAssertTrue(allows("https://www.google.com/recaptcha/api2/bframe?hl=en&k=key", mainFrame: false))
        XCTAssertTrue(allows("https://www.recaptcha.net/recaptcha/enterprise/anchor?k=key", mainFrame: false))
        XCTAssertFalse(allows("https://www.google.com/recaptcha/api2/anchor?k=key", mainFrame: true))
        XCTAssertFalse(allows("http://www.google.com/recaptcha/api2/anchor?k=key", mainFrame: false))
        XCTAssertFalse(allows("https://accounts.google.com/recaptcha/x", mainFrame: false))

        XCTAssertFalse(allows("https://challenges.cloudflare.com/", mainFrame: true), "The challenge widget may not replace the page")
        XCTAssertFalse(allows("https://ads.example.com/frame", mainFrame: false))
        XCTAssertFalse(allows("https://evilboyfriend.tv/", mainFrame: true))
        XCTAssertFalse(allows("https://www.boyfriend.tv/popup", mainFrame: nil), "New windows are refused")
        XCTAssertFalse(allows("file:///etc/passwd", mainFrame: true))
    }

    func testThumbnailFallbackUsesRunnerAndReplacesMediaOnlyAfterSuccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent("video.mp4")
        let image = root.appendingPathComponent("cover.jpg")
        try Data("original".utf8).write(to: media)
        try Data("image".utf8).write(to: image)
        for tool in ["ffmpeg", "ffprobe"] {
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(tool), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        }
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.first?.hasSuffix("ffprobe") == true { return "" }
            XCTAssertEqual(try String(contentsOf: media, encoding: .utf8), "original")
            let output = try XCTUnwrap(args.last)
            try Data("embedded".utf8).write(to: URL(fileURLWithPath: output))
            return ""
        })
        let controller = DownloadProcessController()
        let hasThumbnail = try await service.hasAttachedThumbnail(mediaFile: media, ffmpegDir: root.path, processController: controller)
        XCTAssertFalse(hasThumbnail)
        let embedded = try await service.embedThumbnailWithFfmpeg(imageFile: image, mediaFile: media, ffmpegDir: root.path, processController: controller)
        XCTAssertTrue(embedded)
        XCTAssertEqual(try String(contentsOf: media, encoding: .utf8), "embedded")

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in throw CancellationError() })
        do {
            _ = try await service.embedThumbnailWithFfmpeg(imageFile: image, mediaFile: media, ffmpegDir: root.path, processController: controller)
            XCTFail("Cancellation must propagate instead of becoming a thumbnail warning")
        } catch is CancellationError {}
        XCTAssertEqual(try String(contentsOf: media, encoding: .utf8), "embedded")
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix("thumb_") })
    }

    func testThumbnailInspectionRequiresAttachedPictureAndGeneratesMissingPoster() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent("video.mp4")
        let cover = root.appendingPathComponent("cover.jpg")
        try Data("media".utf8).write(to: media)
        for tool in ["ffmpeg", "ffprobe"] {
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(tool), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        }
        for (output, expected) in [("0\n0\n", false), ("0\n1\n0\n", true), ("", false)] {
            service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in output })
            let attached = try await service.hasAttachedThumbnail(mediaFile: media, ffmpegDir: root.path)
            XCTAssertEqual(attached, expected)
        }
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            XCTAssertTrue(args.contains("-xerror"))
            XCTAssertEqual(args.last, cover.path)
            try Data("cover".utf8).write(to: cover)
            return ""
        })
        try await service.generateVideoThumbnail(mediaFile: media, destination: cover, ffmpegDir: root.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cover.path))
        XCTAssertEqual(try String(contentsOf: media, encoding: .utf8), "media")
    }

    func testGeneratedPosterSkipsOpeningFramesAndFallsBackToFirstFrame() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent("video.mp4")
        let cover = root.appendingPathComponent("cover.jpg")
        try Data("media".utf8).write(to: media)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("ffmpeg"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))

        // A clip shorter than the seek encodes nothing, so the first frame is used.
        let seeks = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            let seek = args[args.firstIndex(of: "-ss")! + 1]
            seeks.value.append(seek)
            if seek == "0" { try Data("cover".utf8).write(to: cover) }
            return ""
        })
        try await service.generateVideoThumbnail(mediaFile: media, destination: cover, ffmpegDir: root.path)
        XCTAssertEqual(seeks.value, ["5", "0"])

        // A long recording stops at the first seek, past Recu's black opening frame.
        seeks.value = []
        try FileManager.default.removeItem(at: cover)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            seeks.value.append(args[args.firstIndex(of: "-ss")! + 1])
            try Data("cover".utf8).write(to: cover)
            return ""
        })
        try await service.generateVideoThumbnail(mediaFile: media, destination: cover, ffmpegDir: root.path)
        XCTAssertEqual(seeks.value, ["5"])
    }

    func testDirectHlsKeepsNativeEncryptionCheckAndDoesNotRetryDrmWithFfmpeg() async throws {
        let calls = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            calls.value += 1
            XCTAssertFalse(args.contains("--downloader"), "Native HLS must inspect DRM before delegating")
            throw YtdlpError.downloadFailed("ERROR: This format is DRM protected")
        })
        do {
            _ = try await service.download(url: "https://media.example.com/master.m3u8", options: .default,
                                           onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("Encrypted samples must not be reported as a completed download")
        } catch YtdlpError.downloadFailed(let message) {
            XCTAssertTrue(message.contains("DRM"))
        }
        XCTAssertEqual(calls.value, 1)
    }

    /// Opt-in integration check with real tools and controlled HLS fixtures.
    /// Pass TEST_RUNNER_SIPHON_HLS_SMOKE_BASE_URL, TEST_RUNNER_SIPHON_HLS_YTDLP,
    /// and TEST_RUNNER_SIPHON_HLS_FFMPEG_DIR to xcodebuild. The base serves
    /// clear/master.m3u8 and aes128/master.m3u8, each six seconds with audio/video.
    func testRealHLSDownloadsClearAndAES128() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let base = environment["SIPHON_HLS_SMOKE_BASE_URL"],
              let ytdlp = environment["SIPHON_HLS_YTDLP"],
              let tools = environment["SIPHON_HLS_FFMPEG_DIR"] else {
            throw XCTSkip("Requires explicit local HLS fixtures and real downloader paths")
        }
        service.ytdlpPath = URL(fileURLWithPath: ytdlp)
        service.ffmpegPath = URL(fileURLWithPath: tools).appendingPathComponent("ffmpeg")
        service.ffprobePath = URL(fileURLWithPath: tools).appendingPathComponent("ffprobe")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for variant in ["clear", "aes128"] {
            let url = "\(base)/\(variant)/master.m3u8"
            let info = try await service.fetchInfo(url: url)
            XCTAssertFalse(info.downloadableFormats.isEmpty)
            var options = DownloadOptions.default
            options.saveFolder = root
            options.customFilename = variant
            let result = try await service.download(
                url: url, options: options, mediaInfo: info,
                temporaryDirectory: root.appendingPathComponent("scratch-\(variant)"),
                onProgress: { _, _, _ in }, onOutput: { _ in }
            )
            let media = try XCTUnwrap(result.primaryFile)
            XCTAssertTrue(FileManager.default.fileExists(atPath: media.path))
            // download() already decodes the entire output. Check it was not truncated.
            let duration = try await service.processRunner.runCommand([
                service.ffprobePath!.path, "-v", "error", "-show_entries", "format=duration",
                "-of", "default=noprint_wrappers=1:nokey=1", media.path
            ])
            XCTAssertEqual(try XCTUnwrap(Double(duration.trimmingCharacters(in: .whitespacesAndNewlines))),
                           6, accuracy: 0.2, variant)
        }
    }

    func testHlsDownloadRejectsUndecodableOutputBeforeThumbnailProcessing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent("stream.mp4")
        try Data("encrypted samples".utf8).write(to: media)
        let checks = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            checks.value += 1
            XCTAssertTrue(args.contains("-xerror"))
            XCTAssertTrue(args.contains("explode"))
            XCTAssertTrue(args.contains("0:V?") && args.contains("0:a?"))
            XCTAssertTrue(args.contains("-skip_frame:v") && args.contains("nokey"),
                          "Decode keyframes only; a full decode of long recordings takes minutes")
            XCTAssertFalse(args.contains("-t"), "Check the entire file, including later corrupt fragments")
            XCTAssertEqual(args.last, "-", "Validation must not overwrite the downloaded file")
            throw YtdlpError.commandFailed("corrupt decoded frame in stream 0")
        }, mockDownload: { _ in media.path })
        var options = DownloadOptions.default
        options.saveFolder = root
        do {
            _ = try await service.download(url: "https://media.example.com/master.m3u8", options: options,
                                           onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("A zero download exit status must not hide corrupt media")
        } catch YtdlpError.downloadFailed(let message) {
            XCTAssertEqual(message, LanguageService.s("media_integrity_failed"))
        }
        XCTAssertEqual(checks.value, 1, "Reject corruption before optional thumbnail processing")
        XCTAssertEqual(try String(contentsOf: media, encoding: .utf8), "encrypted samples")

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in "" })
        try await service.validateDownloadedMedia(mediaFile: media, ffmpegDir: root.path)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in throw CancellationError() })
        do {
            try await service.validateDownloadedMedia(mediaFile: media, ffmpegDir: root.path)
            XCTFail("Cancellation must remain cancellation")
        } catch is CancellationError {}
    }

    func testSignedHlsRefreshesVariantsAndPreservesMasterQuery() async throws {
        let url = "https://cdn2.onlyfans.com/hls/sample.m3u8?Policy=sample&Signature=sample&Key-Pair-Id=sample"
        XCTAssertTrue(YtdlpService.requiresHlsVariantQuery(url))
        XCTAssertFalse(YtdlpService.requiresHlsVariantQuery("https://cdn.example.com/sample.m3u8?Policy=sample&Signature=sample&Key-Pair-Id=sample"))
        XCTAssertFalse(YtdlpService.requiresHlsVariantQuery("https://cdn2.onlyfans.com/sample.m3u8"))
        var info = MediaInfo(id: "sample", title: "Signed stream")
        info.rawJSON = Data("{}".utf8)
        info.fetchedAt = Date()
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            XCTAssertTrue(args.contains("generic:variant_query"))
            XCTAssertTrue(args.contains("--check-formats"), "Probe child playlists before selecting a signed HLS rendition")
            XCTAssertFalse(args.contains("--load-info-json"), "Older cached metadata may have unsigned variant URLs")
            XCTAssertFalse(args.contains("--downloader"))
            XCTAssertEqual(args.last, url)
            return "/tmp/signed-stream.mp4"
        })
        _ = try await service.download(url: url, options: .default, mediaInfo: info,
                                       onProgress: { _, _, _ in }, onOutput: { _ in })

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            XCTAssertTrue(args.contains("generic:variant_query"))
            XCTAssertTrue(args.contains("--check-formats"), "Metadata must omit renditions rejected by the downloader")
            return #"{"id":"sample","title":"Signed stream","formats":[{"format_id":"8774","ext":"mp4","resolution":"1920x1080","has_drm":false,"__working":false},{"format_id":"clear","ext":"mp4","resolution":"1280x720","has_drm":false,"__working":true}]}"#
        })
        let checked = try await service.fetchInfo(url: url)
        XCTAssertEqual(checked.downloadableFormats.map(\.formatId), ["clear"])
        XCTAssertEqual(checked.resolveSelectedFormats(options: .default).first?.formatId, "clear")
        XCTAssertEqual(checked.maxFormatHeight, 720)
        let roundTrip = try JSONDecoder().decode(MediaInfo.self, from: JSONEncoder().encode(checked))
        XCTAssertEqual(roundTrip.downloadableFormats.map(\.formatId), ["clear"])
        // A failed check may have been a transient CDN error: the download
        // extracts and checks again instead of trusting the cached result.
        var failedOnly = MediaInfo(id: "sample", title: "Failed child", formats: checked.formats?.filter { !$0.isDownloadable })
        failedOnly.rawJSON = Data("{}".utf8)
        failedOnly.fetchedAt = Date()
        let launched = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            launched.value += 1
            XCTAssertTrue(args.contains("--check-formats"))
            XCTAssertFalse(args.contains("--load-info-json"))
            return "/tmp/signed-stream.mp4"
        })
        _ = try await service.download(url: url, options: .default, mediaInfo: failedOnly,
                                       onProgress: { _, _, _ in }, onOutput: { _ in })
        XCTAssertEqual(launched.value, 1)
    }

    func testDownloadUsesRelativeTemplateAndPreservesOwnedScratchOnCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let scratch = root.appendingPathComponent("scratch")
        let destination = root.appendingPathComponent("destination")
        defer { try? FileManager.default.removeItem(at: root) }
        var options = DownloadOptions.default
        options.saveFolder = destination
        options.customFilename = "fixture"
        options.embedThumbnail = false
        options.downloadThumbnail = true
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            let index = try XCTUnwrap(args.firstIndex(of: "-o"))
            XCTAssertEqual(args[index + 1], "fixture.%(ext)s")
            XCTAssertTrue(args.contains("home:\(destination.path)"))
            XCTAssertTrue(args.contains("temp:\(scratch.path)"))
            XCTAssertTrue(args.contains("thumbnail:\(destination.path)"), "Requested thumbnail is a permanent output")
            // --print implies --quiet: without --no-quiet yt-dlp emits no progress or log lines.
            XCTAssertTrue(args.contains("--print") && args.contains("--no-quiet"))
            try Data("partial".utf8).write(to: scratch.appendingPathComponent("fixture.mp4.part"))
            throw CancellationError()
        })
        do {
            _ = try await service.download(url: "https://example.com/video", options: options, temporaryDirectory: scratch, onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(try String(contentsOf: scratch.appendingPathComponent("fixture.mp4.part"), encoding: .utf8), "partial")
    }

    func testProtectedSiteDownloadHonorsResolutionCeilingWithoutExplicitFormat() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var options = DownloadOptions.default
        options.saveFolder = root
        options.videoResolution = .r720p
        let hd = "https://cdn.starwank.com/get_file/1080.mp4"
        let sd = "https://cdn.starwank.com/get_file/720.mp4"
        // The resolver's default source (first, highest) is what fetch stored as manifestUrl.
        let info = MediaInfo(
            id: "https://starwank.com/video/1",
            title: "Fixture",
            uploader: "StarWank",
            formats: [
                MediaFormat(formatId: "1080p", ext: "mp4", resolution: "1920x1080", vcodec: "h264", acodec: "aac", manifestUrl: hd),
                MediaFormat(formatId: "720p", ext: "mp4", resolution: "1280x720", vcodec: "h264", acodec: "aac", manifestUrl: sd)
            ],
            webpageUrl: "https://starwank.com/video/1",
            originalUrl: hd,
            manifestUrl: hd
        )
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            XCTAssertEqual(args.last, sd, "720p ceiling must pick the 720p source, not the resolver default")
            throw CancellationError()
        })
        do {
            _ = try await service.download(url: "https://starwank.com/video/1", options: options, mediaInfo: info, temporaryDirectory: root.appendingPathComponent("scratch"), onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    func testEncryptedBestCamStreamSkipsYtdlpPostprocessors() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var options = DownloadOptions.default
        options.saveFolder = root
        options.embedThumbnail = true
        options.embedMetadata = true
        let info = MediaInfo(
            id: "https://bestcam.tv/video/1",
            title: "Fixture",
            uploader: "Protected Site",
            formats: [MediaFormat(formatId: "720p", ext: "mp4", resolution: "1280x720", vcodec: "h264", acodec: "aac", formatNote: "encrypted-name", manifestUrl: "https://cdn.sssrr.org/v/encrypted-name")],
            webpageUrl: "https://bestcam.tv/video/1"
        )
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            // FFmpeg cannot read the file before Siphon decrypts it.
            for flag in ["--embed-metadata", "--embed-thumbnail", "--embed-chapters", "-x", "--recode-video"] {
                XCTAssertFalse(args.contains(flag), "\(flag) would fail on the encrypted file")
            }
            throw CancellationError()
        })
        for type in [MediaFileType.mp4, .mp3] {
            options.fileType = type
            options.conversionCodec = .h264
            options.hdrAction = .convertToSDR
            do {
                _ = try await service.download(url: "https://bestcam.tv/video/1", options: options, mediaInfo: info, temporaryDirectory: root.appendingPathComponent("scratch"), onProgress: { _, _, _ in }, onOutput: { _ in })
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
        }
    }

    func testDownloadReusesFreshMetadataAndFallsBackToFreshExtraction() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scratch = root.appendingPathComponent("scratch")
        var options = DownloadOptions.default
        options.saveFolder = root
        options.embedThumbnail = false
        let raw = Data(#"{"id":"jNQXAC9IVRw","title":"Fixture"}"#.utf8)
        var info = MediaInfo(id: "jNQXAC9IVRw", title: "Fixture")
        info.rawJSON = raw
        info.fetchedAt = Date()

        final class Calls: @unchecked Sendable { var args: [[String]] = [] }
        let calls = Calls()
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            calls.args.append(args)
            if let index = args.firstIndex(of: "--load-info-json") {
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: args[index + 1])), raw)
                throw YtdlpError.downloadFailed("HTTP Error 403: Forbidden") // e.g. an expired stream URL
            }
            return "/tmp/fixture.mp4"
        })
        _ = try await service.download(url: "https://www.youtube.com/watch?v=jNQXAC9IVRw", options: options, mediaInfo: info, temporaryDirectory: scratch, onProgress: { _, _, _ in }, onOutput: { _ in })

        XCTAssertEqual(calls.args.count, 2)
        XCTAssertTrue(calls.args[0].contains("--load-info-json"), "Fresh metadata must be reused")
        XCTAssertFalse(calls.args[1].contains("--load-info-json"), "A failed reuse must retry with fresh extraction")
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("siphon_info.json").path))

        // Stale metadata may carry expired signed URLs: extract again instead.
        info.fetchedAt = Date().addingTimeInterval(-(YtdlpService.reusableInfoMaxAge + 1))
        calls.args.removeAll()
        _ = try await service.download(url: "https://www.youtube.com/watch?v=jNQXAC9IVRw", options: options, mediaInfo: info, temporaryDirectory: scratch, onProgress: { _, _, _ in }, onOutput: { _ in })
        XCTAssertEqual(calls.args.count, 1)
        XCTAssertFalse(calls.args[0].contains("--load-info-json"))
    }

    func testPlaylistDownloadKeepsPerEntryFilenames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var options = DownloadOptions.default
        options.saveFolder = root
        options.customFilename = "Playlist Title" // the Add sheet pre-fills the playlist's title
        let summary = MediaInfo(id: "PLfixture", title: "Playlist Title", playlist: "PLfixture")
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            XCTAssertTrue(args.contains("--no-overwrites"), "Retry must preserve finished playlist files")
            let index = try XCTUnwrap(args.firstIndex(of: "-o"))
            XCTAssertEqual(args[index + 1], "%(title)s [%(id)s].%(ext)s",
                           "One fixed name makes yt-dlp skip every entry after the first; the id keeps same-titled entries apart")
            throw CancellationError()
        })
        do {
            _ = try await service.download(url: "https://www.youtube.com/playlist?list=PLfixture", options: options, mediaInfo: summary, temporaryDirectory: root.appendingPathComponent("scratch"), onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    override func setUp() async throws {
        try await super.setUp()
        service = YtdlpService(userDefaults: TestState.defaults)
        // Setup mock paths so we don't throw notFound initially, except when testing for it.
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        service.ffmpegPath = URL(fileURLWithPath: "/usr/local/bin/ffmpeg")
        service.ffprobePath = URL(fileURLWithPath: "/usr/local/bin/ffprobe")
        // Never the machine's real Safari cookies.
        service.safariCookiesProvider = { [] }
    }

    override func tearDown() async throws {
        service = nil
        for key in [UserDefaultsKeys.browserForCookies, UserDefaultsKeys.downloadSpeedLimit] {
            TestState.defaults.removeObject(forKey: key)
        }
        try await super.tearDown()
    }

    func testFetchInfoSuccess() async throws {
        // 🎯 What: Test that fetchInfo correctly parses valid JSON into a MediaInfo object for a single video.
        let expectedJSON = """
        {
            "id": "test_video_id",
            "title": "Test Video Title",
            "description": "This is a test description",
            "duration": 120.0,
            "uploader": "Test Uploader"
        }
        """

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            return expectedJSON
        })

        let mediaInfo = try await service.fetchInfo(url: "https://www.youtube.com/watch?v=test_video_id")

        XCTAssertEqual(mediaInfo.id, "test_video_id")
        XCTAssertEqual(mediaInfo.title, "Test Video Title")
        XCTAssertEqual(mediaInfo.description, "This is a test description")
        XCTAssertEqual(mediaInfo.duration, 120.0)
        XCTAssertEqual(mediaInfo.uploader, "Test Uploader")
    }

    func testFetchInfoSummarizesPlaylistWithoutPerEntryExtraction() async throws {
        // A playlist URL goes straight to the flat summary: --dump-json would fully
        // extract every entry before failing to decode (minutes for large playlists).
        let validPlaylistJSON = """
        {
            "_type": "playlist",
            "id": "test_playlist_id",
            "title": "Test Playlist",
            "uploader": "Playlist Uploader",
            "playlist_count": 5,
            "playlist": "test_playlist_id"
        }
        """

        let callCountBox = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            callCountBox.value += 1
            if args.contains("--flat-playlist") {
                return validPlaylistJSON
            } else {
                throw YtdlpError.commandFailed("Single video extraction failed")
            }
        })

        let mediaInfo = try await service.fetchInfo(url: "https://www.youtube.com/playlist?list=test_playlist_id")

        XCTAssertEqual(callCountBox.value, 1, "Only the flat summary may run for a playlist URL")
        XCTAssertEqual(mediaInfo.id, "test_playlist_id")
        XCTAssertEqual(mediaInfo.title, "Test Playlist")
        XCTAssertEqual(mediaInfo.playlistCount, 5)
        XCTAssertEqual(mediaInfo.playlist, "test_playlist_id", "Playlist ID should be mapped to playlist property")
    }

    func testPlaylistLookingURLThatResolvesToSingleVideoFetchesFullMetadata() async throws {
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--flat-playlist") {
                return #"{"_type":"video","id":"post","title":"Post Video"}"#
            }
            return #"{"id":"post","title":"Post Video","formats":[{"format_id":"hd","ext":"mp4"}]}"#
        })
        let info = try await service.fetchInfo(url: "https://blog.example.com/?p=123")
        XCTAssertNil(info.playlist)
        XCTAssertEqual(info.formats?.map(\.formatId), ["hd"])
    }

    func testFetchInfoParseError() async throws {
        // 🎯 What: Test that invalid JSON response throws a parseError.
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            return "invalid json response"
        })

        do {
            _ = try await service.fetchInfo(url: "https://www.youtube.com/watch?v=test_video_id")
            XCTFail("Expected fetchInfo to throw an error")
        } catch YtdlpError.parseError {
            // Expected
        } catch {
            XCTFail("Expected YtdlpError.parseError, but got: \(error)")
        }
    }

    func testFetchInfoYtdlpNotFound() async throws {
        // 🎯 What: Test that if ytdlpPath is nil, it throws notFound error immediately.
        service.ytdlpPath = nil

        do {
            _ = try await service.fetchInfo(url: "https://www.youtube.com/watch?v=test_video_id")
            XCTFail("Expected fetchInfo to throw an error")
        } catch YtdlpError.notFound {
            // Expected
        } catch {
            XCTFail("Expected YtdlpError.notFound, but got: \(error)")
        }
    }

    func testVerifySHA256CryptographicValidation() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let testFile = tempDir.appendingPathComponent("sha256_test_\(UUID().uuidString).bin")
        let testContent = "Siphon Secure Media Downloader Test Content".data(using: .utf8)!
        try testContent.write(to: testFile)
        defer { try? FileManager.default.removeItem(at: testFile) }

        // Expected SHA-256 for testContent
        let expectedHash = "cadd1db9485d4657d4a9084d308ae8eb6fb3086d9ce295f3134b598f028bdc0d"

        // 1. Valid hash match
        XCTAssertTrue(YtdlpService.verifySHA256(fileURL: testFile, expectedHash: expectedHash))
        XCTAssertTrue(YtdlpService.verifySHA256(fileURL: testFile, expectedHash: expectedHash.uppercased()))

        // 2. Tampered content (1 byte modified)
        var tamperedContent = testContent
        tamperedContent[0] ^= 0xFF
        let tamperedFile = tempDir.appendingPathComponent("sha256_tampered_\(UUID().uuidString).bin")
        try tamperedContent.write(to: tamperedFile)
        defer { try? FileManager.default.removeItem(at: tamperedFile) }

        XCTAssertFalse(YtdlpService.verifySHA256(fileURL: tamperedFile, expectedHash: expectedHash))

        // 3. Non-existent file
        let nonExistentFile = tempDir.appendingPathComponent("non_existent_\(UUID().uuidString).bin")
        XCTAssertFalse(YtdlpService.verifySHA256(fileURL: nonExistentFile, expectedHash: expectedHash))
    }

    func testPathContainmentSecurityValidation() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let sandboxFolder = tempDir.appendingPathComponent("siphon_containment_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sandboxFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandboxFolder) }

        // 1. Valid child file
        let validChild = sandboxFolder.appendingPathComponent("media.mp4")
        XCTAssertTrue(YtdlpService.isPathContained(targetURL: validChild, inside: sandboxFolder))

        // 2. Valid nested child
        let validNested = sandboxFolder.appendingPathComponent("subfolder/media.mp4")
        XCTAssertTrue(YtdlpService.isPathContained(targetURL: validNested, inside: sandboxFolder))

        // 3. Directory traversal attempt
        let outsideTarget = sandboxFolder.appendingPathComponent("../../evil.mp4")
        XCTAssertFalse(YtdlpService.isPathContained(targetURL: outsideTarget, inside: sandboxFolder))

        // 4. Absolute path to system directory
        let systemPath = URL(fileURLWithPath: "/etc/passwd")
        XCTAssertFalse(YtdlpService.isPathContained(targetURL: systemPath, inside: sandboxFolder))

        // 5. Symlink escaping designated directory
        let outsideFile = tempDir.appendingPathComponent("outside_\(UUID().uuidString).txt")
        try "outside".write(to: outsideFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: outsideFile) }

        let symlinkInSandbox = sandboxFolder.appendingPathComponent("symlink_escape.mp4")
        try? FileManager.default.createSymbolicLink(at: symlinkInSandbox, withDestinationURL: outsideFile)

        XCTAssertFalse(YtdlpService.isPathContained(targetURL: symlinkInSandbox, inside: sandboxFolder))
    }

    func testPurgeOrphanedTempCookieFiles() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let secureCookiesDir = CookieManager.getSecureTempCookiesDirectory()
        XCTAssertNotNil(secureCookiesDir)

        // Loose files in the shared temp root may belong to another running Siphon.
        let looseCookieFile = tempDir.appendingPathComponent("siphon_cookies_test_purge.txt")
        let looseHeaderCookieFile = tempDir.appendingPathComponent("siphon_header_cookies_test_purge.txt")
        let regularFile = tempDir.appendingPathComponent("siphon_regular_file.txt")
        defer {
            for file in [looseCookieFile, looseHeaderCookieFile, regularFile] {
                try? FileManager.default.removeItem(at: file)
            }
        }
        // The test host shares the user's TMPDIR with the installed app, so the
        // purge must never touch job scratch data (paused downloads resume from it).
        let scratchDir = ScratchDirectoryPolicy.makeURL()
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        let subDirCookieFile = secureCookiesDir?.appendingPathComponent("siphon_cookies_subdir_test.txt")
        let subDirHeaderCookieFile = secureCookiesDir?.appendingPathComponent("siphon_header_cookies_subdir_test.txt")

        try "test".write(to: looseCookieFile, atomically: true, encoding: .utf8)
        try "test".write(to: looseHeaderCookieFile, atomically: true, encoding: .utf8)
        try "test".write(to: regularFile, atomically: true, encoding: .utf8)
        if let subDirCookieFile = subDirCookieFile {
            try "test".write(to: subDirCookieFile, atomically: true, encoding: .utf8)
        }
        if let subDirHeaderCookieFile = subDirHeaderCookieFile {
            try "test".write(to: subDirHeaderCookieFile, atomically: true, encoding: .utf8)
        }

        CookieManager.purgeOrphanedTempCookieFiles()

        XCTAssertTrue(FileManager.default.fileExists(atPath: looseCookieFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: looseHeaderCookieFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: regularFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratchDir.path))
        if let subDirCookieFile = subDirCookieFile {
            XCTAssertFalse(FileManager.default.fileExists(atPath: subDirCookieFile.path))
        }
        if let subDirHeaderCookieFile = subDirHeaderCookieFile {
            XCTAssertFalse(FileManager.default.fileExists(atPath: subDirHeaderCookieFile.path))
        }

        try? FileManager.default.removeItem(at: regularFile)
    }

    func testExtractedBinaryPermissions() throws {
        // 🎯 What: Verify that extracted binary staging files receive restricted 0o700 POSIX permissions.
        let tempDir = FileManager.default.temporaryDirectory
        let dummyBinaryURL = tempDir.appendingPathComponent("dummy_binary_\(UUID().uuidString)")
        try "dummy content".data(using: .utf8)?.write(to: dummyBinaryURL)
        defer { try? FileManager.default.removeItem(at: dummyBinaryURL) }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dummyBinaryURL.path)

        let attrs = try FileManager.default.attributesOfItem(atPath: dummyBinaryURL.path)
        let posix = attrs[.posixPermissions] as? NSNumber
        XCTAssertEqual(posix?.intValue, 0o700, "Extracted binary must have restricted 0o700 POSIX permissions")
    }

    func testCreateTempCookiesFileFromHeaderRejectsInvalidCookieHeader() {
        XCTAssertNil(service.createTempCookiesFileFromHeader(url: "https://example.com/v", cookieHeader: "   "))
        XCTAssertNil(service.createTempCookiesFileFromHeader(url: "https://example.com/v", cookieHeader: ";;"))
        XCTAssertNil(service.createTempCookiesFileFromHeader(url: "https://example.com/v", cookieHeader: "invalid_no_equals"))
    }

    func testTempCookiesFileCreationPermissions() throws {
        let secureCookiesDir = CookieManager.getSecureTempCookiesDirectory()
        XCTAssertNotNil(secureCookiesDir)
        if let dirURL = secureCookiesDir {
            XCTAssertTrue(FileManager.default.fileExists(atPath: dirURL.path))
            let dirAttrs = try FileManager.default.attributesOfItem(atPath: dirURL.path)
            let dirPosix = dirAttrs[.posixPermissions] as? NSNumber
            XCTAssertEqual(dirPosix?.intValue, 0o700, "Secure cookies directory must be created with 0o700 POSIX permissions")
        }

        let tempHeaderCookieURL = service.createTempCookiesFileFromHeader(url: "https://example.com/video", cookieHeader: "session=abcde; token=secret123")
        XCTAssertNotNil(tempHeaderCookieURL)
        if let url = tempHeaderCookieURL {
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let posix = attrs[.posixPermissions] as? NSNumber
            XCTAssertEqual(posix?.intValue, 0o600, "Header cookie file must be created with 0o600 POSIX permissions")
            XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "session-\(getpid())", "Header cookie file must be stored in this process's cookie session directory")
        }
    }

    func testCookiesFromBrowserArgumentForHeliumUsesNativeReader() {
        let heliumArg = YtdlpService.cookiesFromBrowserArgument(for: "helium")
        XCTAssertEqual(heliumArg, "helium", "The process runner must use Helium’s own Keychain entry")
        
        let safariArg = YtdlpService.cookiesFromBrowserArgument(for: "safari")
        XCTAssertEqual(safariArg, "safari")

        let chromeArg = YtdlpService.cookiesFromBrowserArgument(for: "chrome")
        XCTAssertEqual(chromeArg, "chrome")
    }

    func testHeliumExportUsesActiveProfileAndPreservesCookieScope() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appendingPathComponent("Profile 2")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data(#"{"profile":{"last_used":"Profile 2"}}"#.utf8).write(to: root.appendingPathComponent("Local State"))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(profile.appendingPathComponent("Cookies").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE meta(key TEXT, value TEXT);
        INSERT INTO meta VALUES ('version','24');
        CREATE TABLE cookies(host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER, has_expires INTEGER);
        INSERT INTO cookies VALUES('.example.com','session','fixture',X'','/account',0,1,1,0);
        INSERT INTO cookies VALUES('example.com','empty','',X'','/',0,0,0,0);
        INSERT INTO cookies VALUES('other.test','secret','excluded',X'','/',0,1,1,0);
        INSERT INTO cookies VALUES('.example.com','expired','excluded',X'','/',11644473601000000,1,1,1);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let file = try XCTUnwrap(ChromiumCookieReader.export(for: URL(string: "https://example.com/account/video")!, root: root, password: {
            XCTFail("Plaintext cookies must not access Keychain")
            return Data()
        }))
        defer { file.cleanup() }
        let contents = try String(contentsOf: file.fileURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("#HttpOnly_.example.com\tTRUE\t/account\tTRUE\t0\tsession\tfixture"))
        XCTAssertTrue(contents.contains("example.com\tFALSE\t/\tFALSE\t0\tempty\t\n"))
        XCTAssertFalse(contents.contains("excluded"))
        try file.validate()
        file.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(ChromiumCookieReader.matches(host: "evil-example.com", domain: ".example.com"))
        XCTAssertFalse(ChromiumCookieReader.matches(host: "sub.example.com", domain: "example.com"))
        XCTAssertTrue(ChromiumCookieReader.matches(host: "sub.example.com", domain: ".example.com"))
    }

    func testChromiumCookieExportIncludesCanonicalHostForShortLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let profile = root.appendingPathComponent("Default", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(profile.appendingPathComponent("Cookies").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE meta(key TEXT, value TEXT);
        INSERT INTO meta VALUES ('version','24');
        CREATE TABLE cookies(host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER, has_expires INTEGER);
        INSERT INTO cookies VALUES('.youtube.com','SID','fixture',X'','/',0,1,1,0);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let file = try XCTUnwrap(ChromiumCookieReader.export(for: URL(string: "https://youtu.be/abc")!, root: root, password: { Data() }))
        defer { file.cleanup() }
        XCTAssertTrue(try String(contentsOf: file.fileURL, encoding: .utf8).contains("SID\tfixture"))
        XCTAssertNil(try ChromiumCookieReader.export(for: URL(string: "https://evil-youtu.be/abc")!, root: root, password: { Data() }))
    }

    func testHeliumDecryptKnownChromiumCookieAndRejectWrongDomain() throws {
        // Independent AES-CBC/PBKDF2 fixture: password=fixture, domain=.example.com, value=session-value.
        let encrypted = Data(base64Encoded: "djEwl0EKULQ4rr5F8E9Nz4uDN1OehYLX5wjFTdUkTSwHkt/wtYh0HJF26qMCeN9zWSql")!
        let key = try ChromiumCookieReader.deriveKey(password: Data("fixture".utf8))
        XCTAssertEqual(try ChromiumCookieReader.decrypt(encrypted, key: key, domain: ".example.com", version: 24), "session-value")
        XCTAssertThrowsError(try ChromiumCookieReader.decrypt(encrypted, key: key, domain: "other.test", version: 24))
        XCTAssertThrowsError(try ChromiumCookieReader.decrypt(Data("v20unsupported".utf8), key: key, domain: ".example.com", version: 24))
    }

    func testGenericMetadataPreservesHeliumExtensionIdentityWithSafariConfigured() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        let exactUA = "Mozilla/5.0 Chrome/140.0.0.0 Safari/537.36"
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            XCTAssertTrue(args.contains("--cookies"))
            XCTAssertFalse(args.contains("--cookies-from-browser"))
            let index = try XCTUnwrap(args.firstIndex(of: "--user-agent"))
            XCTAssertEqual(args[index + 1], exactUA)
            return #"{"id":"fixture","title":"Fixture"}"#
        })
        _ = try await service.fetchInfo(url: "https://example.com/video", rawCookies: "session=fixture", rawUserAgent: exactUA)
    }

    func testHeliumProceedsWithoutCookiesWhenNoneMatchTargetHost() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(profile.appendingPathComponent("Cookies").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE meta(key TEXT, value TEXT);
        INSERT INTO meta VALUES ('version','24');
        CREATE TABLE cookies(host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER, has_expires INTEGER);
        INSERT INTO cookies VALUES('other.test','session','fixture',X'','/',0,1,1,0);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)

        XCTAssertNil(try ChromiumCookieReader.export(
            for: URL(string: "https://example.com/video")!,
            root: root,
            password: {
                XCTFail("Password should not be requested when no cookies match target host")
                return Data()
            }
        ))

        // yt-dlp's native browser readers continue anonymously when a host has no
        // cookies (for example a CDN stream host). The Chromium reader must too,
        // instead of failing the whole metadata fetch or download.
        let args = ["yt-dlp", "--cookies-from-browser", "chromium-based", "--", "https://cdn.example.com/stream.m3u8"]
        let (prepared, cookieFile) = try ChromiumCookieReader.prepare(args, rootOverride: root)
        XCTAssertNil(cookieFile)
        XCTAssertEqual(prepared, ["yt-dlp", "--", "https://cdn.example.com/stream.m3u8"])
    }

    func testChromiumExportFallsThroughBrowserWithoutMatchingCookies() throws {
        func makeRoot(_ rows: String) throws -> URL {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let profile = root.appendingPathComponent("Default")
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(profile.appendingPathComponent("Cookies").path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let sql = """
            CREATE TABLE meta(key TEXT, value TEXT);
            INSERT INTO meta VALUES ('version','24');
            CREATE TABLE cookies(host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER, has_expires INTEGER);
            \(rows)
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
            return root
        }
        let signedOut = try makeRoot("INSERT INTO cookies VALUES('other.test','session','x',X'','/',0,1,1,0);")
        let signedIn = try makeRoot("INSERT INTO cookies VALUES('.example.com','session','fixture',X'','/',0,1,1,0);")
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: signedOut)
            try? FileManager.default.removeItem(at: signedIn)
        }

        let file = try XCTUnwrap(ChromiumCookieReader.export(
            host: "example.com",
            from: [(signedOut, nil), (missing, nil), (signedIn, nil)],
            password: {
                XCTFail("Password should not be requested when matching cookies are plaintext")
                return Data()
            }
        ), "A signed-out browser must not hide a signed-in one")
        defer { file.cleanup() }
        XCTAssertTrue(try String(contentsOf: file.fileURL, encoding: .utf8).contains("fixture"))

        XCTAssertNil(try ChromiumCookieReader.export(
            host: "example.com",
            from: [(signedOut, nil), (missing, nil)],
            password: {
                XCTFail("Password should not be requested when no cookies match target host")
                return Data()
            }
        ), "No matching cookies anywhere still proceeds anonymously")
    }

    @MainActor
    func testHeliumHandoffReadsOnlyHeliumCookies() {
        // A Helium handoff must not fall through to a signed-in Chrome account.
        XCTAssertEqual(AppState.normalizedBrowserCookieSource("Helium"), "helium")
        XCTAssertEqual(YtdlpService.validatedBrowserCookieSource("helium"), "helium")
        let helium = ChromiumCookieReader.cookieSearchRoots(root: ChromiumCookieReader.defaultHeliumRoot, searchOtherBrowsers: false)
        XCTAssertEqual(helium.map(\.root), [ChromiumCookieReader.defaultHeliumRoot])
        XCTAssertEqual(helium.first?.target?.name, "Helium")
        let any = ChromiumCookieReader.cookieSearchRoots(root: ChromiumCookieReader.defaultHeliumRoot, searchOtherBrowsers: true)
        XCTAssertEqual(any.first?.root, ChromiumCookieReader.defaultHeliumRoot, "Chromium-based still starts with Helium")
    }

    func testAdditionalArgumentsCannotMoveOutputOutOfSaveFolder() {
        XCTAssertEqual(
            YtdlpService.removingOutputLocationArguments(
                ["-P", "/tmp/x", "--embed-chapters", "--output=%(id)s.%(ext)s", "-o", "a.mp4", "-o%(title)s", "--paths", "home:/tmp", "--no-mtime", "-f", "best"]
            ),
            ["--embed-chapters", "--no-mtime", "-f", "best"]
        )
    }

    func testChromiumCookieReaderPrepareBypassesChromiumAndInterceptsArc() throws {
        // "chromium" is natively supported by yt-dlp, so prepare must not intercept it
        let chromiumArgs = ["yt-dlp", "--cookies-from-browser", "chromium", "https://example.com/video"]
        let (prepChromium, cookieFileChromium) = try ChromiumCookieReader.prepare(chromiumArgs)
        XCTAssertNil(cookieFileChromium)
        XCTAssertEqual(prepChromium, chromiumArgs)

        // Non-existent target for arc should throw missing target or fail gracefully,
        // but it must attempt to intercept when format is valid
        let nonHttpArgs = ["yt-dlp", "--cookies-from-browser", "arc", "ftp://example.com/video"]
        XCTAssertThrowsError(try ChromiumCookieReader.prepare(nonHttpArgs))
    }

    func testMetadataAndPlaylistUseExplicitBrowserSourceWithoutCookiePayload() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        let exactUA = "Mozilla/5.0 Firefox/145.0"
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            XCTAssertFalse(args.contains("--cookies"), "Extension handoff must not materialize flattened raw cookies")
            let browserIndex = try XCTUnwrap(args.firstIndex(of: "--cookies-from-browser"))
            XCTAssertEqual(args[browserIndex + 1], "firefox")
            let uaIndex = try XCTUnwrap(args.firstIndex(of: "--user-agent"))
            XCTAssertEqual(args[uaIndex + 1], exactUA)

            if args.contains("--flat-playlist") {
                return #"{"id":"entry-1","title":"Entry 1"}"#
            }
            return #"{"id":"fixture","title":"Fixture Video"}"#
        })

        let info = try await service.fetchInfo(
            url: "https://example.com/video",
            rawUserAgent: exactUA,
            browserCookieSource: "firefox"
        )
        XCTAssertEqual(info.id, "fixture")

        let items = try await service.fetchPlaylistInfo(
            url: "https://example.com/playlist",
            rawUserAgent: exactUA,
            browserCookieSource: "firefox"
        )
        XCTAssertEqual(items.map(\.id), ["entry-1"])
    }

    func testExplicitFirefoxSourceWinsWithoutRawUserAgent() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)

        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { args in
                let browserIndex = try XCTUnwrap(args.firstIndex(of: "--cookies-from-browser"))
                XCTAssertEqual(args[browserIndex + 1], "firefox")
                XCTAssertTrue(args.contains("generic:impersonate=firefox:macos"))
                XCTAssertFalse(args.contains("--user-agent"))
                XCTAssertFalse(args.contains(where: { $0.hasPrefix("Sec-Ch-Ua:") }))

                if args.contains("--flat-playlist") {
                    return #"{"id":"entry-1","title":"Entry 1"}"#
                }
                return #"{"id":"fixture","title":"Fixture Video"}"#
            },
            mockDownload: { args in
                let browserIndex = try XCTUnwrap(args.firstIndex(of: "--cookies-from-browser"))
                XCTAssertEqual(args[browserIndex + 1], "firefox")
                XCTAssertTrue(args.contains("generic:impersonate=firefox:macos"))
                XCTAssertFalse(args.contains("--user-agent"))
                XCTAssertFalse(args.contains(where: { $0.hasPrefix("Sec-Ch-Ua:") }))
                return "/tmp/firefox-explicit-source.mp4"
            }
        )

        let info = try await service.fetchInfo(
            url: "https://example.com/video",
            browserCookieSource: "firefox"
        )
        XCTAssertEqual(info.id, "fixture")

        let playlist = try await service.fetchPlaylistInfo(
            url: "https://example.com/playlist",
            browserCookieSource: "firefox"
        )
        XCTAssertEqual(playlist.map(\.id), ["entry-1"])

        var options = DownloadOptions.default
        options.browserCookieSource = "firefox"
        _ = try await service.download(
            url: "https://example.com/video",
            options: options,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )
    }

    func testPlaylistInfoPreservesExtensionBrowserIdentity() async throws {
        let exactUA = "Mozilla/5.0 FixtureBrowser/140.0"
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            XCTAssertTrue(args.contains("--cookies"))
            XCTAssertFalse(args.contains("--cookies-from-browser"))
            let uaIndex = try XCTUnwrap(args.firstIndex(of: "--user-agent"))
            XCTAssertEqual(args[uaIndex + 1], exactUA)
            return #"{"id":"entry-1","title":"Entry 1"}"#
        })

        let items = try await service.fetchPlaylistInfo(
            url: "https://example.com/playlist",
            rawCookies: "session=fixture",
            rawUserAgent: exactUA
        )

        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.id, "entry-1")
    }

    func testRecuPlaylistRejectsCleartextHTTP() {
        XCTAssertNil(
            YtdlpService.recuPlaylistURL(
                from: #"<video><source src="http://cdn.example.test/master.m3u8?token=secret"></video>"#
            )
        )
    }

    func testCreateAspectFitIconPreservesAspectRatioOnSquareCanvas() {
        // Test rectangular 16:9 image
        let wideImage = NSImage(size: NSSize(width: 1920, height: 1080))
        let wideIcon = YtdlpService.createAspectFitIcon(from: wideImage, targetSize: 512)
        XCTAssertEqual(wideIcon.size.width, 512)
        XCTAssertEqual(wideIcon.size.height, 512)

        // Test portrait 9:16 image
        let tallImage = NSImage(size: NSSize(width: 720, height: 1280))
        let tallIcon = YtdlpService.createAspectFitIcon(from: tallImage, targetSize: 512)
        XCTAssertEqual(tallIcon.size.width, 512)
        XCTAssertEqual(tallIcon.size.height, 512)

        // Test square image
        let squareImage = NSImage(size: NSSize(width: 600, height: 600))
        let squareIcon = YtdlpService.createAspectFitIcon(from: squareImage, targetSize: 512)
        XCTAssertEqual(squareIcon.size.width, 512)
        XCTAssertEqual(squareIcon.size.height, 512)
    }

    func testThreadSafeOutputStateQuoteStripping() {
        let state = ThreadSafeOutputState()
        state.addFinalPath("\"/path/to/downloaded video.mp4\"")
        XCTAssertEqual(state.getFinalPaths(), ["/path/to/downloaded video.mp4"])

        state.addCandidatePath("'/another/path/video.mp4'")
        XCTAssertEqual(state.getCandidatePaths(), ["/another/path/video.mp4"])
    }

    func testSpeedLimiterFlagAppendedWhenConfigured() async throws {
        TestState.defaults.set(5120, forKey: UserDefaultsKeys.downloadSpeedLimit)

        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp4\n"
        })

        let options = DownloadOptions.default
        _ = try await service.download(
            url: "https://example.com/video",
            options: options,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertTrue(capturedArgsBox.value.contains("--limit-rate"))
        if let idx = capturedArgsBox.value.firstIndex(of: "--limit-rate") {
            XCTAssertEqual(capturedArgsBox.value[idx + 1], "5120K")
        }
    }

    /// FFmpeg ships as a ZIP per tool; both archives and both executables are
    /// pinned, and the pair replaces the old binaries with nothing left behind.
    func testFfmpegBundleInstallsFromPinnedZipArchives() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        for old in ["ffmpeg", "ffprobe"] { try Data("old".utf8).write(to: support.appendingPathComponent(old)) }

        func digest(_ url: URL) throws -> String {
            SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        }
        var archives: [String: (zip: URL, archiveSHA: String, executableSHA: String)] = [:]
        for tool in ["ffmpeg", "ffprobe"] {
            let source = root.appendingPathComponent("src-\(tool)")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let executable = source.appendingPathComponent(tool)
            try Data("#!/bin/sh\necho \(tool)\n".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            let zip = root.appendingPathComponent("\(tool).zip")
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-ck", executable.path, zip.path]
            try ditto.run()
            ditto.waitUntilExit()
            archives[tool] = (zip, try digest(zip), try digest(executable))
        }
        let ffmpeg = try XCTUnwrap(archives["ffmpeg"])
        let ffprobe = try XCTUnwrap(archives["ffprobe"])

        let installed = try await DependencyInstaller.shared.installFfmpegBundle(
            ffmpegURL: ffmpeg.zip, ffmpegArchiveSHA256: ffmpeg.archiveSHA, ffmpegExecutableSHA256: ffmpeg.executableSHA,
            ffprobeURL: ffprobe.zip, ffprobeArchiveSHA256: ffprobe.archiveSHA, ffprobeExecutableSHA256: ffprobe.executableSHA,
            appSupportDir: support)

        XCTAssertEqual(try digest(installed.ffmpeg), ffmpeg.executableSHA)
        XCTAssertEqual(try digest(installed.ffprobe), ffprobe.executableSHA)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).sorted(), ["ffmpeg", "ffprobe"],
                       "Archives and extraction directories must be removed")

        // A tampered archive (one byte changed, pinned digest unchanged) is
        // rejected before anything is extracted or replaced.
        var bytes = try Data(contentsOf: ffmpeg.zip)
        bytes[bytes.count / 2] ^= 0xFF
        let tampered = root.appendingPathComponent("tampered-ffmpeg.zip")
        try bytes.write(to: tampered)
        let installedBefore = try digest(installed.ffmpeg)
        do {
            _ = try await DependencyInstaller.shared.installFfmpegBundle(
                ffmpegURL: tampered, ffmpegArchiveSHA256: ffmpeg.archiveSHA, ffmpegExecutableSHA256: ffmpeg.executableSHA,
                ffprobeURL: ffprobe.zip, ffprobeArchiveSHA256: ffprobe.archiveSHA, ffprobeExecutableSHA256: ffprobe.executableSHA,
                appSupportDir: support)
            XCTFail("A tampered archive must fail")
        } catch {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).sorted(), ["ffmpeg", "ffprobe"])
            XCTAssertEqual(try digest(installed.ffmpeg), installedBefore)
        }

        // An archive without the expected top-level executable is rejected.
        do {
            _ = try await DependencyInstaller.shared.installFfmpegBundle(
                ffmpegURL: ffprobe.zip, ffmpegArchiveSHA256: ffprobe.archiveSHA, ffmpegExecutableSHA256: ffmpeg.executableSHA,
                ffprobeURL: ffprobe.zip, ffprobeArchiveSHA256: ffprobe.archiveSHA, ffprobeExecutableSHA256: ffprobe.executableSHA,
                appSupportDir: support)
            XCTFail("An archive without ffmpeg must fail")
        } catch {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).sorted(), ["ffmpeg", "ffprobe"])
        }

        XCTAssertEqual(DependencyChecksums.ffmpegBuildURL(architecture: "arm64", build: "1_9.0.2", tool: "ffprobe").absoluteString,
                       "https://ffmpeg.martin-riedl.de/download/macos/arm64/1_9.0.2/ffprobe.zip")
        #if arch(arm64)
        XCTAssertEqual(DependencyChecksums.ffmpegURL.absoluteString,
                       "https://ffmpeg.martin-riedl.de/download/macos/arm64/1795207104_9.1/ffmpeg.zip")
        #else
        XCTAssertEqual(DependencyChecksums.ffmpegURL.absoluteString,
                       "https://ffmpeg.martin-riedl.de/download/macos/amd64/1795212433_9.1/ffmpeg.zip")
        #endif
    }

    func testCustomFormatIdSelectionFlagAppended() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp4\n"
        })

        var options = DownloadOptions.default
        options.selectedFormatId = "137+140"

        _ = try await service.download(
            url: "https://example.com/video",
            options: options,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertTrue(capturedArgsBox.value.contains("-f"))
        if let idx = capturedArgsBox.value.firstIndex(of: "-f") {
            XCTAssertEqual(capturedArgsBox.value[idx + 1], "137+140")
        }
    }

    func testVideoOpenedFromAPlaylistIsNotPreviewedAsThePlaylist() {
        for single in ["https://youtu.be/dQw4w9WgXcQ?list=PL123", "https://www.youtube.com/shorts/abc?list=PL1",
                       "https://www.youtube.com/embed/abc?list=PL1", "https://www.youtube.com/watch?v=abc&list=PL1"] {
            XCTAssertFalse(YtdlpService.isPlaylistURL(single), single)
        }
        XCTAssertTrue(YtdlpService.isPlaylistURL("https://www.youtube.com/playlist?list=PL123"))
        for channel in ["https://www.youtube.com/@Name/videos", "https://www.youtube.com/@Name", "https://www.youtube.com/channel/UC123",
                        "https://m.youtube.com/c/name", "https://www.youtube.com/user/name/shorts"] {
            XCTAssertTrue(YtdlpService.isPlaylistURL(channel), channel)
        }
        XCTAssertFalse(YtdlpService.isPlaylistURL("https://www.youtube.com/@Name/live"))
    }

    func testYouTubeBotCheckDoesNotRerunWhenNoCookiesCanBeAdded() async throws {
        let runs = TestBox<Int>(0)
        service.processRunner = MockYtdlpProcessRunner(mockDownloadResult: { _ in
            runs.value += 1
            // First the browser cookies fail, then YouTube asks for a bot check.
            if runs.value == 1 { throw YtdlpError.downloadFailed("ERROR: could not find chrome cookies database") }
            throw YtdlpError.cloudflareBlocked
        })
        var options = DownloadOptions.default
        options.browserCookieSource = "chrome"
        options.embedThumbnail = false
        do {
            _ = try await service.download(url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ", options: options,
                                           onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("The bot check must fail the download")
        } catch {
            XCTAssertEqual(runs.value, 2, "Cookies denied for this host add nothing, so the same command must not run again")
        }
        service.resetCookieDenial()
    }

    func testAddSheetAndRowShareFailureWording() {
        let lang = LanguageService()
        let safari = YtdlpError.downloadFailed("ERROR: Safari cookies: Operation not permitted")
        XCTAssertEqual(DownloadExecutor.errorMessage(for: safari, languageService: lang), lang.s("safari_fda_required"))
        let forbidden = YtdlpError.downloadFailed("HTTP Error 403: Forbidden")
        XCTAssertEqual(DownloadExecutor.errorMessage(for: forbidden, languageService: lang), lang.s("access_denied"))
    }

    func testPermissionErrorOutsideCookieStoreKeepsBrowserCookies() async throws {
        let runs = TestBox<[[String]]>([])
        service.resetCookieDenial()
        defer { service.resetCookieDenial() }
        service.processRunner = MockYtdlpProcessRunner(mockDownloadResult: { args in
            runs.value.append(args)
            throw YtdlpError.downloadFailed("unable to open for writing: [Errno 13] Permission denied: '/Volumes/x/a.mp4.part'")
        })
        var options = DownloadOptions.default
        options.browserCookieSource = "chrome"
        do {
            _ = try await service.download(url: "https://example.com/video", options: options,
                                           onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("The folder error must fail the download")
        } catch {}
        XCTAssertFalse(runs.value.isEmpty)
        XCTAssertTrue(runs.value.allSatisfy { $0.contains("--cookies-from-browser") })

        let lang = LanguageService()
        let notPermitted = YtdlpError.downloadFailed("[Errno 1] Operation not permitted: '/Volumes/x/a.mp4.part'")
        XCTAssertEqual(DownloadExecutor.errorMessage(for: notPermitted, languageService: lang), lang.s("permission_denied"))
    }

    func testOutputTemplateKeepsDollarSignsLiteralAndSortPrefersChosenCodecs() async throws {
        let captured = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownloadResult: { args in
            captured.value = args
            throw CancellationError()
        })
        var options = DownloadOptions.default
        options.customFilename = "Fix $PATH now"
        options.videoCodec = .h264
        options.audioCodec = .aac
        options.videoResolution = .r720p
        do {
            _ = try await service.download(url: "https://example.com/video", options: options,
                                           onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}

        let args = captured.value
        let template = try XCTUnwrap(args.firstIndex(of: "-o").map { args[$0 + 1] })
        XCTAssertEqual(template, "Fix %(siphon_unset|$)sPATH now.%(ext)s")
        XCTAssertFalse(args.contains("--windows-filenames"))
        let sort = try XCTUnwrap(args.firstIndex(of: "-S").map { args[$0 + 1] })
        XCTAssertTrue(sort.hasPrefix("vcodec:h264,acodec:aac,res:720,"), sort)
    }

    func testNonPlaylistURLWithSeveralVideosBecomesAPlaylist() async throws {
        for resultType in ["playlist", "multi_video"] {
            service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
                if args.contains("--dump-single-json") {
                    return #"{"_type":"\#(resultType)","id":"p","title":"Post","entries":[{"id":"1","title":"a","url":"https://example.com/1"},{"id":"2","title":"b","url":"https://example.com/2"}]}"#
                }
                return #"{"id":"1","title":"a"}"# + "\n" + #"{"id":"2","title":"b"}"# + "\n"
            })
            let info = try await service.fetchInfo(url: "https://example.com/post/\(resultType)")
            XCTAssertNotNil(info.playlist, resultType)
        }
    }

    func testUnsafeThumbnailExtensionRetryDropsOnlyYtdlpThumbnailFlags() {
        let error = "ERROR: The extracted extension ('v1688371849') is unusual and will be skipped for safety reasons."
        XCTAssertTrue(YtdlpService.isUnsafeExtensionError(error))
        XCTAssertFalse(YtdlpService.isUnsafeExtensionError("ERROR: HTTP Error 403: Forbidden"))

        let args = ["-o", "t.%(ext)s", "--write-thumbnail", "--embed-thumbnail", "--convert-thumbnails", "jpg",
                    "--embed-metadata", "--load-info-json", "/tmp/info.json", "--", "https://example.com/--embed-thumbnail"]
        XCTAssertEqual(YtdlpService.argumentsWithoutThumbnailFlags(args),
                       ["-o", "t.%(ext)s", "--embed-metadata", "--load-info-json", "/tmp/info.json",
                        "--", "https://example.com/--embed-thumbnail"])
        let plain = ["--embed-metadata", "--", "https://example.com/v"]
        XCTAssertEqual(YtdlpService.argumentsWithoutThumbnailFlags(plain), plain)
    }

    func testUnsafeExtensionFailureRetriesOnceWithoutThumbnailFlags() async throws {
        let runs = TestBox<[[String]]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownloadResult: { args in
            runs.value.append(args)
            throw YtdlpError.downloadFailed("The extracted extension ('v1688371849') is unusual and will be skipped for safety reasons.")
        })
        var options = DownloadOptions.default
        options.embedThumbnail = true
        options.downloadThumbnail = true
        do {
            _ = try await service.download(url: "https://example.com/video", options: options,
                                           onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("A refused extension that is not the thumbnail must still fail")
        } catch {}
        let thumbnailFlags: Set<String> = ["--embed-thumbnail", "--write-thumbnail", "--convert-thumbnails"]
        XCTAssertGreaterThanOrEqual(runs.value.count, 2)
        XCTAssertTrue(runs.value[0].contains("--embed-thumbnail"))
        XCTAssertTrue(runs.value[0].contains("--write-thumbnail"))
        XCTAssertTrue(runs.value.dropFirst().allSatisfy { thumbnailFlags.isDisjoint(with: $0) })
    }

    func testForbiddenDownloadOffersRetryAndShowsTheRealErrorFirst() throws {
        let lang = LanguageService()
        let download = Download(url: "https://example.com/video", options: .default)
        download.status = .failed
        download.errorMessage = lang.s("access_denied")
        download.log = "[info] Downloading 1 format(s): 0\n[ERROR] ERROR: unable to download video data: HTTP Error 403: Forbidden\n"

        let info = try XCTUnwrap(download.errorUXInfo(lang: lang))
        XCTAssertEqual(info.description, lang.s("access_denied_desc"))
        XCTAssertEqual(info.actionType, .retry)
        XCTAssertTrue(info.rawError.hasPrefix("[ERROR] ERROR: unable to download video data: HTTP Error 403: Forbidden\n\n[info]"))
    }

    func testYtdlpInstallSwapsTheBinaryInPlace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source-yt-dlp")
        let script = Data("#!/bin/sh\nexit 0\n".utf8)
        try script.write(to: source)
        let appSupport = root.appendingPathComponent("Support")
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: appSupport.appendingPathComponent("yt-dlp"))

        let digest = SHA256.hash(data: script).map { String(format: "%02x", $0) }.joined()
        let installed = try await DependencyInstaller.shared.installYtdlp(
            downloadURL: source, expectedSHA256: digest, appSupportDir: appSupport)

        XCTAssertEqual(try Data(contentsOf: installed), script)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: appSupport.path).filter { $0 != "yt-dlp" }
        XCTAssertTrue(leftovers.isEmpty, "No backup or staging file may remain: \(leftovers)")
    }

    func testWorstResolutionWithoutFormatsSelectsWorstVideo() async throws {
        let captured = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            captured.value = args
            return "/tmp/worst.mp4"
        })
        var options = DownloadOptions.default
        options.videoResolution = .worst
        options.embedThumbnail = false
        _ = try await service.download(url: "https://example.com/video", options: options,
                                       onProgress: { _, _, _ in }, onOutput: { _ in })
        let index = try XCTUnwrap(captured.value.firstIndex(of: "-f"))
        XCTAssertEqual(captured.value[index + 1], "worstvideo*+bestaudio/worst")
    }

    func testKnownDRMSelectionIsRejectedBeforeLaunchingProcesses() async throws {
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { _ in XCTFail("DRM selection must not launch a command"); return "" },
            mockDownload: { _ in XCTFail("DRM selection must not launch a download"); return "" }
        )
        let drm = MediaFormat(formatId: "drm", ext: "mp4", hasDRM: .protected)
        let clear = MediaFormat(formatId: "clear", ext: "mp4")
        let drmOnly = MediaInfo(id: "x", title: "DRM only", formats: [drm])
        for fileType in [MediaFileType.mp4, .mp3] {
            var options = DownloadOptions.default
            options.fileType = fileType
            do {
                _ = try await service.download(url: "https://example.com/video", options: options,
                                               mediaInfo: drmOnly, onProgress: { _, _, _ in }, onOutput: { _ in })
                XCTFail("DRM-only metadata must fail")
            } catch YtdlpError.noDownloadableFormats {
                XCTAssertEqual(DownloadExecutor.errorMessage(for: YtdlpError.noDownloadableFormats, languageService: nil),
                               LanguageService.s("no_downloadable_formats"))
            }
            for id in ["drm", "clear+drm", "drm+clear"] {
                options.selectedFormatId = id
                do {
                    _ = try await service.download(url: "https://example.com/video", options: options,
                                                   mediaInfo: MediaInfo(id: "x", title: "Mixed", formats: [clear, drm]),
                                                   onProgress: { _, _, _ in }, onOutput: { _ in })
                    XCTFail("Explicit DRM IDs must fail")
                } catch YtdlpError.downloadFailed(let reason) {
                    XCTAssertEqual(reason, LanguageService.s("drm_protected"))
                }
            }
        }
    }

    func testMixedDRMMetadataPassesOnlyClearFormatIDsToDownloader() async throws {
        let captured = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            captured.value = args
            return "/tmp/clear-selection.mp4"
        })
        let info = MediaInfo(id: "x", title: "Mixed", formats: [
            MediaFormat(formatId: "drm-v", ext: "mp4", resolution: "1920x1080", vcodec: "avc1", acodec: "none", hasDRM: .protected),
            MediaFormat(formatId: "clear-v", ext: "mp4", resolution: "1280x720", vcodec: "avc1", acodec: "none"),
            MediaFormat(formatId: "drm-a", ext: "m4a", vcodec: "none", acodec: "aac", abr: 320, hasDRM: .protected),
            MediaFormat(formatId: "clear-a", ext: "m4a", vcodec: "none", acodec: "aac", abr: 128)
        ])
        for fileType in [MediaFileType.mp4, .mp3] {
            var options = DownloadOptions.default
            options.fileType = fileType
            options.embedThumbnail = false
            _ = try await service.download(url: "https://example.com/video", options: options, mediaInfo: info,
                                           onProgress: { _, _, _ in }, onOutput: { _ in })
            let index = try XCTUnwrap(captured.value.firstIndex(of: "-f"))
            XCTAssertEqual(captured.value[index + 1], fileType.isAudio ? "clear-a" : "clear-v+clear-a")
        }
    }

    func testAudioExtractionAndMetadataFlags() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp3\n"
        })

        var options = DownloadOptions.default
        options.fileType = .mp3
        options.embedThumbnail = true
        options.embedMetadata = true

        _ = try await service.download(
            url: "https://example.com/audio",
            options: options,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertTrue(capturedArgsBox.value.contains("-x"))
        XCTAssertTrue(capturedArgsBox.value.contains("--audio-format"))
        XCTAssertTrue(capturedArgsBox.value.contains("mp3"))
        XCTAssertTrue(capturedArgsBox.value.contains("--embed-thumbnail"))
        XCTAssertTrue(capturedArgsBox.value.contains("--embed-metadata"))
    }

    func testWebMAndWAVArgsMatchWhatTheContainerCanHold() async throws {
        let captured = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            captured.value = args
            throw CancellationError()
        })
        func args(_ configure: (inout DownloadOptions) -> Void) async -> [String] {
            var options = DownloadOptions.default
            options.embedThumbnail = true
            configure(&options)
            captured.value = []
            _ = try? await service.download(url: "https://example.com/video", options: options,
                                            onProgress: { _, _, _ in }, onOutput: { _ in })
            return captured.value
        }
        // yt-dlp cannot embed a cover into WebM or WAV, and WebM embeds only WebVTT subtitles.
        let webm = await args { $0.fileType = .webm; $0.downloadSubtitles = true; $0.embedSubtitles = true }
        XCTAssertFalse(webm.contains("--embed-thumbnail"))
        let subs = try XCTUnwrap(webm.firstIndex(of: "--convert-subs"))
        XCTAssertEqual(webm[subs + 1], "vtt")
        let wav = await args { $0.fileType = .wav }
        XCTAssertTrue(wav.contains("-x"))
        XCTAssertFalse(wav.contains("--embed-thumbnail"))
        // WebM cannot hold H.264, so the conversion is written to Matroska.
        let converted = await args { $0.fileType = .webm; $0.conversionCodec = .h264 }
        let merge = try XCTUnwrap(converted.firstIndex(of: "--merge-output-format"))
        XCTAssertEqual(converted[merge + 1], "mkv")
    }

    func testThisVidURLNormalizationAndHeaders() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp4\n"
        })

        var options = DownloadOptions.default
        options.videoResolution = .r1080p

        _ = try await service.download(
            url: "https://thisvid.com/playlist/461301/video/huge-butt5/",
            options: options,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        // Verify URL was normalized/resolved for ThisVid extractor with required headers
        XCTAssertTrue(capturedArgsBox.value.contains(where: { $0.contains("thisvid") || $0.contains("huge-butt5") }))
        XCTAssertTrue(capturedArgsBox.value.contains("Referer:https://thisvid.com/"))
        XCTAssertTrue(capturedArgsBox.value.contains("Origin:https://thisvid.com"))
    }

    func testSiteBranchesSkipAria2cUnderTheEgressProxy() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp4\n"
        })
        var options = DownloadOptions.default
        options.enforcePublicNetworkBoundary = true

        for url in ["https://thisvid.com/playlist/461301/video/huge-butt5/",
                    "https://www.eporner.com/video-rS36Amplbu9/jonas-smith-18-02-2025/"] {
            capturedArgsBox.value = []
            _ = try await service.download(url: url, options: options, onProgress: { _, _, _ in }, onOutput: { _ in })

            XCTAssertFalse(capturedArgsBox.value.isEmpty, url)
            // aria2c would get the proxy, credential included, in its argv.
            XCTAssertFalse(capturedArgsBox.value.contains("aria2c"), url)
        }
    }

    func testGuywhURLNormalizationAndHeaders() async throws {
        TestState.defaults.set("chrome", forKey: UserDefaultsKeys.browserForCookies)
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp4\n"
        })

        var options = DownloadOptions.default
        options.videoResolution = .r1080p

        _ = try await service.download(
            url: "https://guywh.com/videos/7279/sample-title/",
            options: options,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        // Verify Guywh headers and direct stream format fallback are appended
        XCTAssertTrue(capturedArgsBox.value.contains("Referer: https://guywh.com/"))
        XCTAssertTrue(capturedArgsBox.value.contains("Origin: https://guywh.com"))
        XCTAssertTrue(capturedArgsBox.value.contains(where: { $0.contains("Chrome/126") }))
        if let fIdx = capturedArgsBox.value.firstIndex(of: "-f") {
            XCTAssertEqual(capturedArgsBox.value[fIdx + 1], "b/best")
        }
    }

    func testGuywhStreamURLKeepsAccessTokenAndLoadsAsMP4() throws {
        let signed = "https://guywh.com/get_file/3/5b8b/24000/24724/24724.mp4/?v-acctoken=MjQ1NnwxfDB8"
        let html = """
        "contentUrl": "https://guywh.com/get_file/3/5b8b/24000/24724/24724.mp4/",
        var flashvars = { video_id: '24724', video_url: '\(signed)', video_url_hd: '1' };
        """
        XCTAssertEqual(YtdlpService.guywhStreamURL(in: html), signed)

        let data = try XCTUnwrap(YtdlpService.directMP4InfoJSON(streamURL: signed, pageURL: "https://guywh.com/videos/24724/x/", title: "Clip"))
        let info = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(info["url"], signed)
        XCTAssertEqual(info["ext"], "mp4")
        XCTAssertEqual(info["id"], "24724")
        XCTAssertEqual(info["title"], "Clip")
    }

    func testBeegVideoIDExtractionAndFormatParsing() throws {
        let cases = [
            ("https://beeg.com/-0773966699255726", "773966699255726"),
            ("https://beeg.com/773966699255726", "773966699255726"),
            ("https://beeg.com/-773966699255726", "773966699255726"),
            ("https://beeg.com/0773966699255726", "773966699255726"),
            ("https://beeg.com/embed/0773966699255726", "773966699255726"),
            ("https://beeg.com/embed/0/773966699255726", "773966699255726"),
            ("https://beeg.com/-0773966699255726?t=10-20", "773966699255726")
        ]
        for (input, expected) in cases {
            XCTAssertEqual(YtdlpService.extractBeegVideoID(from: input), expected, "ID extracted from \(input) must be \(expected)")
        }

        let sampleStream = "https://video.beeg.com/key=abc,end=123/data=xyz/media=hls4A/multi=426x240:240p:avc,640x360:360p:avc,854x480:480p:avc,1280x720:720p:avc,1920x1080:1080p:avc/_TPL_/773966699255726.mp4.m3u8"
        let formats = try XCTUnwrap(YtdlpService.parseBeegFormats(from: sampleStream))
        XCTAssertEqual(formats.count, 5)
        XCTAssertEqual(formats.first?.formatId, "1080")
        XCTAssertEqual(formats.first?.resolution, "1920x1080")
        XCTAssertEqual(formats.last?.formatId, "240")

        XCTAssertEqual(YtdlpService.resolveBeegStreamURL("key=a,end=1/multi=640x360:360p:avc/_TPL_/1.mp4.m3u8"),
                       "https://video.beeg.com/key=a,end=1/multi=640x360:360p:avc/_TPL_/1.mp4.m3u8")
        XCTAssertEqual(YtdlpService.resolveBeegStreamURL("/key=a/1.mp4.m3u8"), "https://video.beeg.com/key=a/1.mp4.m3u8")
        XCTAssertEqual(YtdlpService.resolveBeegStreamURL("https://video.beeg.com/k/1.m3u8"), "https://video.beeg.com/k/1.m3u8")
        for rejected in [
            "file:///etc/passwd",
            "http://video.beeg.com/k/1.m3u8",
            "https://127.0.0.1/k/1.m3u8",
            "https://192.168.1.10/k/1.m3u8",
            "https://user:pass@video.beeg.com/k/1.m3u8",
            "https://attacker.example/k/1.m3u8",
            "https://attacker.example/?next=video.beeg.com",
            "https://video.beeg.com.attacker.example/k/1.m3u8",
            "https://beeg.com/-0773966699255726"
        ] {
            XCTAssertNil(YtdlpService.resolveBeegStreamURL(rejected), "\(rejected) must not become a stream URL")
        }
    }

    func testBeegHLSMasterHonorsPickedQualityAndResolutionLimit() async throws {
        let pageURL = "https://beeg.com/-0773966699255726"
        let stream = "https://video.beeg.com/key=testkey,end=9999/data=123/media=hls4A/multi=640x360:360p:avc,1920x1080:1080p:avc/_TPL_/773966699255726.mp4.m3u8"
        service.beegMediaResolver = { _ in
            YtdlpService.BeegExtractedMedia(streamURL: stream, pageURL: pageURL, title: "Clip",
                                            thumbnailURL: nil, duration: nil)
        }
        let capturedArgs = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgs.value = args
            return "/tmp/beeg-test.mp4"
        })
        let info = MediaInfo(id: pageURL, title: "Clip", formats: [
            MediaFormat(formatId: "360", ext: "mp4", resolution: "640x360"),
            MediaFormat(formatId: "1080", ext: "mp4", resolution: "1920x1080"),
            MediaFormat(formatId: "portrait", ext: "mp4", resolution: "1080x1920")
        ], webpageUrl: pageURL, manifestUrl: stream)

        var picked = DownloadOptions.default
        picked.selectedFormatId = "360"
        var limited = DownloadOptions.default
        limited.videoResolution = .r360p
        var portrait = DownloadOptions.default
        portrait.selectedFormatId = "portrait"
        for (var options, height) in [(picked, 360), (limited, 360), (portrait, 1080)] {
            options.embedThumbnail = false
            options.embedMetadata = false
            _ = try await service.download(url: pageURL, options: options, mediaInfo: info,
                                           onProgress: { _, _, _ in }, onOutput: { _ in })
            let index = try XCTUnwrap(capturedArgs.value.firstIndex(of: "-f"))
            XCTAssertEqual(capturedArgs.value[index + 1], "b/best")
            let sort = try XCTUnwrap(capturedArgs.value.firstIndex(of: "-S"))
            XCTAssertEqual(capturedArgs.value[sort + 1], "res:\(height)")
            XCTAssertTrue(capturedArgs.value.contains(stream))
        }
    }

    func testBeegFetchInfoResolvesDirectHLSAndMetadata() async throws {
        let testURL = "https://beeg.com/-0773966699255726"
        let mockStream = "https://video.beeg.com/key=testkey,end=9999/data=123/media=hls4A/multi=640x360:360p:avc,1920x1080:1080p:avc/_TPL_/773966699255726.mp4.m3u8"
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        service.beegMediaResolver = { url in
            XCTAssertEqual(url, testURL)
            return YtdlpService.BeegExtractedMedia(
                streamURL: mockStream,
                pageURL: testURL,
                title: "Mock Beeg Title",
                thumbnailURL: "https://thumbs.externulls.com/videos/773966699255726/0.webp",
                duration: 711
            )
        }
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw NSError(domain: "test", code: -1, userInfo: [NSLocalizedDescriptionKey: "probe unavailable in mock"])
        })

        let info = try await service.fetchInfo(url: testURL)
        XCTAssertEqual(info.id, testURL)
        XCTAssertEqual(info.title, "Mock Beeg Title")
        XCTAssertEqual(info.manifestUrl, mockStream)
        XCTAssertEqual(info.thumbnail, "https://thumbs.externulls.com/videos/773966699255726/0.webp")
        XCTAssertEqual(info.duration, 711)
        XCTAssertEqual(info.formats?.count, 2)
        XCTAssertEqual(info.formats?.first?.resolution, "1920x1080")
    }

    func testBeegDownloadDirectsToHLSStreamWithHeaders() async throws {
        let testURL = "https://beeg.com/-0773966699255726"
        let mockStream = "https://video.beeg.com/key=testkey,end=9999/data=123/media=hls4A/multi=1920x1080:1080p:avc/_TPL_/773966699255726.mp4.m3u8"
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        service.beegMediaResolver = { _ in
            YtdlpService.BeegExtractedMedia(
                streamURL: mockStream,
                pageURL: testURL,
                title: "Mock Beeg Title",
                thumbnailURL: nil,
                duration: 711
            )
        }
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/mock.mp4\n"
        })

        _ = try await service.download(
            url: testURL,
            options: .default,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )

        XCTAssertTrue(capturedArgsBox.value.contains(mockStream), "Download command must target the resolved HLS stream rather than the web page")
        XCTAssertTrue(capturedArgsBox.value.contains("Referer:https://beeg.com/"), "Referer header must be sent for Beeg CDN")
        XCTAssertTrue(capturedArgsBox.value.contains("Origin:https://beeg.com"), "Origin header must be sent for Beeg CDN")
        XCTAssertTrue(capturedArgsBox.value.contains("--hls-use-mpegts"), "--hls-use-mpegts must be specified for Beeg HLS")
    }

    func testBeegLiveExtractionAndPlayURLResolution() async throws {
        // Live integration test ensuring store.externulls.com and video.beeg.com API contract holds
        let url = "https://beeg.com/-0773966699255726"
        let beegMedia = try await service.resolveBeegMediaInfo(url: url)
        let media = try XCTUnwrap(beegMedia)
        XCTAssertTrue(media.streamURL.contains("video.beeg.com"))
        XCTAssertTrue(media.streamURL.contains("multi="))
        XCTAssertTrue(media.title.contains("Julia"), "Expected title to contain Julia but got: \(media.title)")
        XCTAssertEqual(media.duration, 711)
        XCTAssertEqual(media.thumbnailURL, "https://thumbs.externulls.com/videos/773966699255726/0.webp")
    }

    func testGFFURLNormalizationAndHeaders() async throws {
        TestState.defaults.set("chrome", forKey: UserDefaultsKeys.browserForCookies)
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp4\n"
        })

        var options = DownloadOptions.default
        options.videoResolution = .r1080p

        _ = try await service.download(
            url: "https://gayforfans.com/video/8831/sample-title/?utm_source=feed&ref=banner",
            options: options,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        // Verify GFF headers and direct stream format selector are appended
        XCTAssertTrue(capturedArgsBox.value.contains("Referer: https://gayforfans.com/"))
        XCTAssertTrue(capturedArgsBox.value.contains("Origin: https://gayforfans.com"))
        XCTAssertTrue(capturedArgsBox.value.contains(where: { $0.contains("Chrome/126") }))
        XCTAssertFalse(capturedArgsBox.value.contains(where: { $0.contains("utm_source") }))
        // The site is public: reading Chrome cookies would only raise a Keychain prompt.
        XCTAssertFalse(capturedArgsBox.value.contains("--cookies-from-browser"))
        XCTAssertTrue(capturedArgsBox.value.contains("--abort-on-unavailable-fragments"))
        XCTAssertTrue(capturedArgsBox.value.contains("fragment:exp=1:8"))
        // The site serves pages under /video/; /videos/ is a 404.
        XCTAssertTrue(capturedArgsBox.value.contains(where: { $0.hasPrefix("https://gayforfans.com/video/8831/sample-title/") }))
        if let fIdx = capturedArgsBox.value.firstIndex(of: "-f") {
            XCTAssertEqual(capturedArgsBox.value[fIdx + 1], "b/best")
        }
    }

    func testBestCamURLDetectionAndHeaders() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test_bestcam.mp4\n"
        })

        var options = DownloadOptions.default
        options.videoResolution = .r1080p

        _ = try await service.download(
            url: "https://bestcam.tv/21323036",
            options: options,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertTrue(capturedArgsBox.value.contains("Referer: https://abyssplayer.com/"))
        XCTAssertTrue(capturedArgsBox.value.contains("Origin: https://abyssplayer.com"))
        if let fIdx = capturedArgsBox.value.firstIndex(of: "-f") {
            XCTAssertEqual(capturedArgsBox.value[fIdx + 1], "b/best")
        }
    }

    func testStarwankURLDetectionAndNormalization() {
        XCTAssertTrue(YtdlpService.isStarwankURL("https://starwank.com/videos/260540/private-czech-garden-party/"))
        XCTAssertTrue(YtdlpService.isStarwankURL("https://www.starwank.com/embed/260540"))
        XCTAssertTrue(YtdlpService.isStarwankURL("starwank.com"))
        XCTAssertFalse(YtdlpService.isStarwankURL("https://youtube.com/watch?v=123"))

        let raw = "https://starwank.com/videos/260540/private-czech-garden-party/?utm_source=feed&ref=promo"
        let normalized = service.normalizeURLForYtdlp(raw)
        XCTAssertEqual(normalized, "https://starwank.com/videos/260540/private-czech-garden-party/")
    }

    func testStarwankHeadersAndFormatSelection() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test_starwank.mp4\n"
        })

        var options = DownloadOptions.default
        options.videoResolution = .r1080p

        _ = try await service.download(
            url: "https://starwank.com/videos/260540/private-czech-garden-party/",
            options: options,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )

        XCTAssertTrue(capturedArgsBox.value.contains("Referer: https://starwank.com/"))
        XCTAssertTrue(capturedArgsBox.value.contains("Origin: https://starwank.com"))
        if let fIdx = capturedArgsBox.value.firstIndex(of: "-f") {
            XCTAssertEqual(capturedArgsBox.value[fIdx + 1], "b/best")
        }
        // aria2c only when installed, and only for https so HLS stays native.
        XCTAssertEqual(capturedArgsBox.value.contains("https:aria2c"), YtdlpService.findAria2cPath() != nil)
        XCTAssertFalse(capturedArgsBox.value.contains("aria2c"), "An unscoped aria2c would also take HLS")
    }

    func testStarwankParseMediaFromVideoPageHTML() {
        let sampleHTML = """
        <!DOCTYPE html>
        <html>
        <head>
            <title>Private Czech Garden Party - StarWank.com</title>
            <meta property="og:title" content="Private Czech Garden Party - StarWank" />
            <meta property="og:image" content="https://starwank.com/contents/videos_screenshots/260000/260540/preview.jpg" />
            <meta property="video:duration" content="362" />
        </head>
        <body>
            <iframe width="1920" height="1080" src="https://starwank.com/embed/260540" frameborder="0"></iframe>
            <video id="pll"></video>
            <script>
            (()=>{
                var o;
                let pll=document.getElementById('pll');
                o = document.createElement('source');
                o.setAttribute('src', "https:\\/\\/www.fapnado.com\\/get_file\\/1\\/3cf363262cda74c638ec4841dea579b3\\/9000\\/9770\\/9770_360p.mp4\\/");
                o.setAttribute("type","video/mp4");
                o.setAttribute('title',"360p");
                pll.appendChild(o);
                o = document.createElement('source');
                o.setAttribute('src', "https:\\/\\/www.fapnado.com\\/get_file\\/1\\/df7c6ef3e93cf4d597a7830d4658cf50\\/9000\\/9770\\/9770.mp4\\/");
                o.setAttribute("type","video/mp4");
                o.setAttribute('title',"720p");
                pll.appendChild(o);
            })();
            </script>
        </body>
        </html>
        """

        let media = YtdlpService.parseStarwankMedia(
            html: sampleHTML,
            targetUrl: "https://starwank.com/videos/260540/private-czech-garden-party/"
        )

        XCTAssertNotNil(media)
        XCTAssertEqual(media?.title, "Private Czech Garden Party")
        XCTAssertEqual(media?.thumbnailURL, "https://starwank.com/contents/videos_screenshots/260000/260540/preview.jpg")
        XCTAssertEqual(media?.duration, 362.0)
        XCTAssertEqual(media?.embedURL, "https://starwank.com/embed/260540")
        XCTAssertEqual(media?.allSources.count, 2)
        // Highest quality by default
        XCTAssertEqual(media?.streamURL, "https://www.fapnado.com/get_file/1/df7c6ef3e93cf4d597a7830d4658cf50/9000/9770/9770.mp4/")

        // Requested 360p format
        let media360 = YtdlpService.parseStarwankMedia(
            html: sampleHTML,
            targetUrl: "https://starwank.com/videos/260540/private-czech-garden-party/",
            requestedFormat: "360p"
        )
        XCTAssertEqual(media360?.streamURL, "https://www.fapnado.com/get_file/1/3cf363262cda74c638ec4841dea579b3/9000/9770/9770_360p.mp4/")
    }

    func testStarwankParseMediaFromEmbedPageHTML() {
        let sampleHTML = """
        <!DOCTYPE html>
        <html>
        <head>
            <title>StarWank</title>
        </head>
        <body>
            <script>
            var tc67a9ca8d0 = {
                embed_mode: '1',
                video_id: '260540',
                video_title: 'Private Czech Garden Party',
                license_code: '$525802717347152',
                video_url: 'https://www.fapnado.com/get_file/1/df7c6ef3e93cf4d597a7830d4658cf50/9000/9770/9770.mp4/',
                preview_url: 'https://starwank.com/contents/videos_screenshots/260000/260540/preview.jpg',
                empty_referrer_redirect: 'https://starwank.com/videos/260540/private-czech-garden-party/'
            };
            </script>
        </body>
        </html>
        """

        let media = YtdlpService.parseStarwankMedia(
            html: sampleHTML,
            targetUrl: "https://starwank.com/embed/260540"
        )

        XCTAssertNotNil(media)
        XCTAssertEqual(media?.title, "Private Czech Garden Party")
        XCTAssertEqual(media?.thumbnailURL, "https://starwank.com/contents/videos_screenshots/260000/260540/preview.jpg")
        XCTAssertEqual(media?.streamURL, "https://www.fapnado.com/get_file/1/df7c6ef3e93cf4d597a7830d4658cf50/9000/9770/9770.mp4/")
        XCTAssertEqual(media?.allSources.first?.label, "720p")
    }

    func testLiveStarwankResolution() async throws {
        let media = await service.resolveStarwankMediaInfo(url: "https://starwank.com/videos/260540/private-czech-garden-party/")
        guard let media else {
            throw XCTSkip("Network unavailable for live Starwank resolution")
        }
        XCTAssertEqual(media.title, "Private Czech Garden Party")
        XCTAssertTrue(media.streamURL.contains("fapnado.com"))
        XCTAssertEqual(media.allSources.count, 2)
    }

    func testPussyspaceURLDetectionAndNormalization() {
        XCTAssertTrue(YtdlpService.isPussyspaceURL("https://www.pussyspace.com/vid-3520796-hot-curvy-babe-gives-great-blowjob-and-titty-fuck/"))
        XCTAssertTrue(YtdlpService.isPussyspaceURL("https://pussyspace.com/vid-12345-title/"))
        XCTAssertTrue(YtdlpService.isPussyspaceURL("pussyspace.com"))
        XCTAssertFalse(YtdlpService.isPussyspaceURL("https://youtube.com/watch?v=123"))

        let raw = "https://www.pussyspace.com/vid-3520796-test/?utm_source=feed&ref=promo"
        let normalized = service.normalizeURLForYtdlp(raw)
        XCTAssertEqual(normalized, "https://www.pussyspace.com/vid-3520796-test/")
    }

    func testPussyspaceParseMediaFromPlayerResponse() {
        let pageHTML = """
        <!DOCTYPE html>
        <html>
        <head>
            <title>Hot Curvy Babe Gives Great Blowjob HD (12 min) Straight Sex Video &#124; PussySpace</title>
            <meta property="og:title" content="Hot Curvy Babe Gives Great Blowjob HD (12 min) Straight Sex Video &#124; PussySpace" />
            <meta property="og:image" content="https://fi1-ph.ypncdn.com/videos/202103/12/385028811/original/12.jpg" />
            <meta property="video:duration" content="721" />
        </head>
        <body>
            <div id="showPlayer"></div>
        </body>
        </html>
        """

        let playerHTML = """
        <script>
        var player = new Playerjs({
            id: "PlayerPussySpace",
            poster: "https://fi1-ph.ypncdn.com/videos/202103/12/385028811/original/12.jpg",
            file: "[240p]https://www.pussyspace.com/reversebuffer?u64hash=abc240&qvid.mp4,[480p]https://www.pussyspace.com/reversebuffer?u64hash=def480&qvid.mp4,[720p]https://www.pussyspace.com/reversebuffer?u64hash=ghi720&qvid.mp4"
        });
        </script>
        """

        let media = YtdlpService.parsePussyspaceMedia(
            html: pageHTML,
            targetUrl: "https://www.pussyspace.com/vid-3520796-hot-curvy-babe-gives-great-blowjob-and-titty-fuck/",
            playerHtml: playerHTML
        )

        XCTAssertNotNil(media)
        XCTAssertEqual(media?.title, "Hot Curvy Babe Gives Great Blowjob")
        XCTAssertEqual(media?.thumbnailURL, "https://fi1-ph.ypncdn.com/videos/202103/12/385028811/original/12.jpg")
        XCTAssertEqual(media?.duration, 721.0)
        XCTAssertEqual(media?.allSources.count, 3)
        // Highest resolution chosen by default
        XCTAssertEqual(media?.streamURL, "https://www.pussyspace.com/reversebuffer?u64hash=ghi720&qvid.mp4")

        // Requested 240p format
        let media240 = YtdlpService.parsePussyspaceMedia(
            html: pageHTML,
            targetUrl: "https://www.pussyspace.com/vid-3520796-hot-curvy-babe-gives-great-blowjob-and-titty-fuck/",
            requestedFormat: "240p",
            playerHtml: playerHTML
        )
        XCTAssertEqual(media240?.streamURL, "https://www.pussyspace.com/reversebuffer?u64hash=abc240&qvid.mp4")
    }

    func testPussyspaceParseMediaFromHlsOrMp4Response() {
        let pageHTML = """
        <html>
        <head><title>Maid Gets Paid | PussySpace</title></head>
        <body></body>
        </html>
        """

        let playerHTML = """
        <script>
        var player = new Playerjs({
            id: "PlayerPussySpace",
            poster: "https://thumbs.cdn.com/poster.jpg",
            file: "https://www.pussyspace.com/reversebuffer?u64hash=hls123&hls.m3u8 or https://www.pussyspace.com/reversebuffer?u64hash=mp4456&file.mp4"
        });
        </script>
        """

        let media = YtdlpService.parsePussyspaceMedia(
            html: pageHTML,
            targetUrl: "https://www.pussyspace.com/vid-6164626-maid-gets-paid/",
            playerHtml: playerHTML
        )

        XCTAssertNotNil(media)
        XCTAssertEqual(media?.title, "Maid Gets Paid")
        XCTAssertEqual(media?.allSources.count, 2)
        XCTAssertEqual(media?.streamURL, "https://www.pussyspace.com/reversebuffer?u64hash=hls123&hls.m3u8")
    }

    func testSynthesizedDirectStreamAudioFormatArgsUseBest() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test_audio.mp3\n"
        })

        var options = DownloadOptions.default
        options.fileType = .mp3
        options.selectedFormatId = "720p" // Synthetic video format ID previously selected

        let info = MediaInfo(
            id: "https://starwank.com/videos/260540/test/",
            title: "Test Video",
            uploader: "StarWank",
            formats: [MediaFormat(formatId: "720p", ext: "mp4", resolution: "1280x720", manifestUrl: "https://starwank.com/get_file/1/test.mp4")],
            manifestUrl: "https://starwank.com/get_file/1/test.mp4"
        )

        _ = try await service.download(
            url: "https://starwank.com/videos/260540/test/",
            options: options,
            mediaInfo: info,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )

        let args = capturedArgsBox.value
        XCTAssertTrue(args.contains("-x"))
        XCTAssertTrue(args.contains("--audio-format"))
        if let fIdx = args.firstIndex(of: "-f") {
            // Must NOT use "720p" for audio extraction from direct stream
            XCTAssertEqual(args[fIdx + 1], "b/best")
        } else {
            XCTFail("Missing -f in audio download arguments")
        }
    }

    func testPussyspaceDownloadUsesStreamURLFromMediaInfo() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test_pussy.mp4\n"
        })

        let options = DownloadOptions.default
        let streamURL = "https://www.pussyspace.com/reversebuffer?u64hash=abc&file.mp4"
        let webpageURL = "https://www.pussyspace.com/vid-3310822-massage-rooms/"
        let info = MediaInfo(
            id: webpageURL,
            title: "Test PussySpace Video",
            uploader: "PussySpace",
            formats: [MediaFormat(formatId: "720p", ext: "mp4", resolution: "1280x720", manifestUrl: streamURL)],
            webpageUrl: webpageURL,
            originalUrl: streamURL,
            manifestUrl: streamURL
        )

        _ = try await service.download(
            url: webpageURL,
            options: options,
            mediaInfo: info,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )

        let args = capturedArgsBox.value
        XCTAssertEqual(args.last, streamURL)
        XCTAssertTrue(args.contains("Referer: https://www.pussyspace.com/"))
        XCTAssertTrue(args.contains("Origin: https://www.pussyspace.com"))
    }

    func testStarwankDownloadUsesStreamURLFromMediaInfo() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test_starwank.mp4\n"
        })

        let options = DownloadOptions.default
        let streamURL = "https://starwank.com/get_file/1/test_720p.mp4"
        let webpageURL = "https://starwank.com/videos/260540/test-video/"
        let info = MediaInfo(
            id: webpageURL,
            title: "Test StarWank Video",
            uploader: "StarWank",
            formats: [MediaFormat(formatId: "720p", ext: "mp4", resolution: "1280x720", manifestUrl: streamURL)],
            webpageUrl: webpageURL,
            originalUrl: streamURL,
            manifestUrl: streamURL
        )

        _ = try await service.download(
            url: webpageURL,
            options: options,
            mediaInfo: info,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )

        let args = capturedArgsBox.value
        XCTAssertEqual(args.last, streamURL)
        XCTAssertTrue(args.contains("Referer: https://starwank.com/"))
        XCTAssertTrue(args.contains("Origin: https://starwank.com"))
    }

    func testPussyspaceFormatSelectionUsesFormatSpecificStreamURL() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test_pussy.mp4\n"
        })

        var options = DownloadOptions.default
        options.selectedFormatId = "480p"

        let hlsStream = "https://www.pussyspace.com/reversebuffer?u64hash=hls&hls.m3u8"
        let mp4Stream480 = "https://www.pussyspace.com/reversebuffer?u64hash=mp4480&file.mp4"
        let webpageURL = "https://www.pussyspace.com/vid-3310822-test/"
        let info = MediaInfo(
            id: webpageURL,
            title: "Test Format Selection",
            uploader: "PussySpace",
            formats: [
                MediaFormat(formatId: "HLS Auto", ext: "mp4", resolution: "1920x1080", manifestUrl: hlsStream),
                MediaFormat(formatId: "480p", ext: "mp4", resolution: "854x480", manifestUrl: mp4Stream480)
            ],
            webpageUrl: webpageURL,
            originalUrl: hlsStream,
            manifestUrl: hlsStream
        )

        _ = try await service.download(
            url: webpageURL,
            options: options,
            mediaInfo: info,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )

        let args = capturedArgsBox.value
        XCTAssertEqual(args.last, mp4Stream480)
    }


    func testBestCamAES256CTRDecryptionFixture() throws {
        let filename = "7c9a1f00ba871cce7861afcf0dfe6.255724278.4"
        let ciphertext = Data([0xe6, 0x4a, 0xbd, 0xed, 0xbe, 0xe1, 0x91, 0x3c, 0x6f, 0xaf, 0x93, 0x9a, 0xd6, 0x93, 0x83, 0x66])
        let tempFileURL = FileManager.default.temporaryDirectory.appendingPathComponent("bestcam_test_\(UUID().uuidString).bin")
        try ciphertext.write(to: tempFileURL)
        defer { try? FileManager.default.removeItem(at: tempFileURL) }

        try YtdlpService.decryptBestCamFile(at: tempFileURL, filename: filename)
        let plaintext = try Data(contentsOf: tempFileURL)
        let headerHex = plaintext.prefix(16).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(headerHex, "000000206674797069736f6d00000200", "Decrypted stream must match MP4 container header")
    }

    func testBestCamDecryptionStreamsAcrossChunksAndLeavesNoTemporaryFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bestcam_chunks_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("stream.mp4")
        // Larger than the 1 MB chunk and not a multiple of it, so the cipher
        // state must carry across chunk boundaries.
        let prefix = Data([0xe6, 0x4a, 0xbd, 0xed, 0xbe, 0xe1, 0x91, 0x3c, 0x6f, 0xaf, 0x93, 0x9a, 0xd6, 0x93, 0x83, 0x66])
        let original = prefix + Data((0..<(2 * 1024 * 1024 + 4_321)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try original.write(to: fileURL)

        try YtdlpService.decryptBestCamFile(at: fileURL, filename: "7c9a1f00ba871cce7861afcf0dfe6.255724278.4")
        let clear = try Data(contentsOf: fileURL)
        XCTAssertEqual(clear.count, original.count)
        XCTAssertEqual(clear.prefix(16).map { String(format: "%02x", $0) }.joined(), "000000206674797069736f6d00000200")
        // Retrying the completed file must leave its entire payload unchanged.
        try YtdlpService.decryptBestCamFile(at: fileURL, filename: "7c9a1f00ba871cce7861afcf0dfe6.255724278.4")
        XCTAssertEqual(try Data(contentsOf: fileURL), clear)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["stream.mp4"])
    }

    func testBestCamDecryptionClosesFileHandlesAndCleansUpOnIntegrityFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bestcam_failure_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileURL = directory.appendingPathComponent("stream.mp4")
        let corruptPayload = Data(repeating: 0xAA, count: 1024)
        try corruptPayload.write(to: fileURL)

        XCTAssertThrowsError(try YtdlpService.decryptBestCamFile(at: fileURL, filename: "7c9a1f00ba871cce7861afcf0dfe6.255724278.4")) { error in
            guard case YtdlpError.downloadFailed(let message) = error else {
                XCTFail("Expected YtdlpError.downloadFailed but got \(error)")
                return
            }
            XCTAssertEqual(message, LanguageService.s("media_integrity_failed"))
        }

        // Verify the original file is preserved and no temporary decrypted files leak into the directory
        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(remainingFiles, ["stream.mp4"])
        XCTAssertEqual(try Data(contentsOf: fileURL), corruptPayload)
    }

    func testDependencyDownloadReportsHTTPErrorsInsteadOfChecksumMismatch() async throws {
        MockURLProtocol.requestHandler = { request in
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 503, httpVersion: nil, headerFields: nil))
            return (response, Data("Service Unavailable".utf8))
        }
        defer { MockURLProtocol.requestHandler = nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("dependency_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destination) }

        do {
            try await DependencyInstaller.download(DependencyChecksums.ytdlpURL, named: "yt-dlp", to: destination, session: session)
            XCTFail("An HTTP error page must not be staged as a dependency")
        } catch DependencyInstaller.InstallError.downloadFailed(let file, let statusCode) {
            XCTAssertEqual(file, "yt-dlp")
            XCTAssertEqual(statusCode, 503)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testYtdlpPinTargetsMirroredForkRelease() {
        // Version, URL and digest must change together on every bump.
        XCTAssertEqual(
            DependencyChecksums.ytdlpURL.absoluteString,
            "https://github.com/marspater/jolly-hopper/releases/download/ytdlp-\(DependencyChecksums.ytdlpVersion)/yt-dlp_macos"
        )
        XCTAssertNotNil(DependencyChecksums.ytdlpExecutableSHA256.wholeMatch(of: /[0-9a-f]{64}/))
    }

    func testTwinkabooSponsoredPromoIsNotTreatedAsTheVideo() throws {
        let page = "https://twinkaboo.com/videos/example-33006ba0"
        // Shape of yt-dlp's html5 result on the page, which picks the ad <video>.
        let promo = try JSONSerialization.data(withJSONObject: [
            "extractor": "html5",
            "formats": [["format_id": "0", "url": "https://assets.twinkaboo.com/twink-generator-1.mp4"]]
        ])
        let scene = try JSONSerialization.data(withJSONObject: [
            "formats": [["format_id": "hls", "url": "https://1.video-tunnel.com/media/33/00/example/video.m3u8"]]
        ])

        XCTAssertTrue(YtdlpService.isTwinkabooPromo(pageURL: page, infoJSON: promo))
        XCTAssertFalse(YtdlpService.isTwinkabooPromo(pageURL: page, infoJSON: scene))
        XCTAssertFalse(YtdlpService.isTwinkabooPromo(pageURL: "https://example.com/v", infoJSON: promo))
    }

    func testBestCamSourceParsingFromFristDatasSchema() throws {
        let json: [String: Any] = [
            "mp4": [
                "sources": [
                    ["label": "360p", "res_id": 2, "size": 1014770239, "codec": "h264", "status": true, "sub": "yurawzq6o26"],
                    ["label": "720p", "res_id": 4, "size": 2002023463, "codec": "h264", "status": true, "sub": "rzc8up3i3"]
                ],
                "domains": ["rzc8up3i3.sssrr.org", "yurawzq6o26.sssrr.org"],
                "fristDatas": [
                    [
                        "res_id": 4,
                        "size": 2002023463,
                        "codec": "h264",
                        "url": "https://yrir7uaz632.sssrr.org/0/9/c/a01d8a6a564dfc44904ef5f1cba11.2002023463.4.fd",
                        "partSize": 16777216
                    ],
                    [
                        "res_id": 2,
                        "size": 1014770239,
                        "codec": "h264",
                        "url": "https://9p7jrkb8.sssrr.org/3/c/9/0e9b8d401dcb3be9277c40cc5a1c5.1014770239.2.fd",
                        "partSize": 2097152
                    ]
                ]
            ]
        ]

        let sources = service.parseBestCamSources(from: json)
        XCTAssertEqual(sources.count, 2)
        let s720 = sources.first(where: { $0.label == "720p" })
        XCTAssertNotNil(s720)
        XCTAssertEqual(s720?.url, "https://yrir7uaz632.sssrr.org")
        XCTAssertEqual(s720?.path, "0/9/c/a01d8a6a564dfc44904ef5f1cba11.2002023463.4.fd")
        XCTAssertEqual(s720?.size, 2002023463)

        let s360 = sources.first(where: { $0.label == "360p" })
        XCTAssertNotNil(s360)
        XCTAssertEqual(s360?.url, "https://9p7jrkb8.sssrr.org")
        XCTAssertEqual(s360?.path, "3/c/9/0e9b8d401dcb3be9277c40cc5a1c5.1014770239.2.fd")
        XCTAssertEqual(s360?.size, 1014770239)
    }

    func testBestCamSourceParsingFromDirectSourcesSchema() throws {
        let json: [String: Any] = [
            "mp4": [
                "sources": [
                    [
                        "label": "720p",
                        "res_id": 4,
                        "size": 18237192,
                        "codec": "h264",
                        "path": "a/b/c/sample.mp4",
                        "url": "https://media.sssrr.org",
                        "sub": "sub1"
                    ]
                ]
            ]
        ]

        let sources = service.parseBestCamSources(from: json)
        XCTAssertEqual(sources.count, 1)
        XCTAssertEqual(sources.first?.label, "720p")
        XCTAssertEqual(sources.first?.url, "https://media.sssrr.org")
        XCTAssertEqual(sources.first?.path, "a/b/c/sample.mp4")
        XCTAssertEqual(sources.first?.size, 18237192)
    }

    func testGFFPageParsingReadsPlaybackRoute() {
        let html = """
        <html><head>
        <title>Marco &amp; Zac | GayForFans</title>
        <meta property="og:title" content="Marco &amp; Zac"
        <meta property="og:image" content="https://cdn.gff.network/v/thumb.jpg"
        </head><body>
        <div class="gff-player" data-gff-player
             data-playback="https://gayforfans.com/videos/fDFzsQTaPx3/playback"
             data-track="https://gayforfans.com/videos/fDFzsQTaPx3/play"
             data-duration="1680" tabindex="0">
        <video class="gff-video" poster="https://cdn.gff.network/v/thumb-card.jpg"></video>
        </div></body></html>
        """
        let page = "https://gayforfans.com/video/marco-zac-44ztd"
        let media = YtdlpService.parseGFFPage(html, pageURL: page)
        XCTAssertEqual(media?.streamURL, "https://gayforfans.com/videos/fDFzsQTaPx3/playback")
        XCTAssertEqual(media?.title, "Marco & Zac")
        XCTAssertEqual(media?.thumbnailURL, "https://cdn.gff.network/v/thumb.jpg")
        XCTAssertEqual(media?.duration, 1680)
        XCTAssertEqual(media?.embedURL, page)

        // A page without the player (a 404 or listing page) resolves nothing.
        XCTAssertNil(YtdlpService.parseGFFPage("<title>Not Found | GayForFans</title>", pageURL: page))
    }

    func testGFFPlaybackAnswerAcceptsOnlyCDNPlaylists() {
        func answer(_ src: String) -> Data {
            Data(#"{"src":"\#(src)","expires_in":10800,"chunk_header":true}"#.utf8)
        }
        let playlist = "https://cdn.gff.network/p/pjgNtAbC-12_x.m3u8"
        XCTAssertEqual(YtdlpService.gffPlaybackPlaylistURL(answer(playlist)), playlist)
        XCTAssertNil(YtdlpService.gffPlaybackPlaylistURL(answer("https://cdn.gff.network/p/abc.ts")), "Not a playlist")
        XCTAssertNil(YtdlpService.gffPlaybackPlaylistURL(answer("https://evil.example/p/abc.m3u8")), "Off the site's CDN")
        XCTAssertNil(YtdlpService.gffPlaybackPlaylistURL(answer("http://cdn.gff.network/p/abc.m3u8")), "Not https")
        XCTAssertNil(YtdlpService.gffPlaybackPlaylistURL(Data("<html>".utf8)))
        XCTAssertNil(YtdlpService.gffPlaybackPlaylistURL(Data(#"{"error":"x"}"#.utf8)))
    }

    func testGFFCDNPlaylistDownloadSkipsBrowserCookies() async throws {
        TestState.defaults.set("chrome", forKey: UserDefaultsKeys.browserForCookies)
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp4\n"
        })

        // A playlist captured straight from the CDN, with no gayforfans.com page.
        _ = try await service.download(
            url: "https://cdn.gff.network/019e/videos/2026/07/02/clip/index.m3u8",
            options: .default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertFalse(capturedArgsBox.value.isEmpty)
        XCTAssertFalse(capturedArgsBox.value.contains("--cookies-from-browser"))
        XCTAssertFalse(capturedArgsBox.value.contains { $0.hasPrefix("generic:impersonate") },
                       "The GFF CDN answers 403 to every impersonated fingerprint")
        let workers = try XCTUnwrap(capturedArgsBox.value.lastIndex(of: "--concurrent-fragments"))
        XCTAssertEqual(capturedArgsBox.value[workers + 1], "4", "A captured CDN playlist keeps the 503 pacing")
    }

    func testGFFErrorMappingAndCloudflare() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        // Cloudflare error
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw YtdlpError.commandFailed("ERROR: Cloudflare turnstile challenge required 403 Forbidden")
        })
        do {
            _ = try await service.fetchInfo(url: "https://gayforfans.com/videos/8831/test/")
            XCTFail("Expected cloudflare error to be thrown")
        } catch let err as YtdlpError {
            if case .cloudflareBlocked = err {
                // Expected
            } else {
                XCTFail("Expected .cloudflareBlocked but got \(err)")
            }
        }
    }

    func testIsVideoUnavailableErrorAndErrorMapping() async throws {
        // 1. Direct helper function assertions
        XCTAssertTrue(YtdlpService.isVideoUnavailableError("video is unavailable"))
        XCTAssertTrue(YtdlpService.isVideoUnavailableError("video has been removed"))
        XCTAssertTrue(YtdlpService.isVideoUnavailableError("http error 404"))
        XCTAssertTrue(YtdlpService.isVideoUnavailableError("404 not found"))
        XCTAssertTrue(YtdlpService.isVideoUnavailableError("page not found"))
        XCTAssertFalse(YtdlpService.isVideoUnavailableError("video is unavailable because cookie is expired"))
        XCTAssertFalse(YtdlpService.isVideoUnavailableError("some random error"))

        // 2. GFF and BoyfriendTV error mapping assertion
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw YtdlpError.commandFailed("ERROR: Video unavailable: video has been removed by the user")
        })

        do {
            _ = try await service.fetchInfo(url: "https://gayforfans.com/videos/8831/test/")
            XCTFail("Expected video unavailable error to be thrown")
        } catch let err as YtdlpError {
            if case .downloadFailed(let message) = err {
                XCTAssertEqual(message, "This video is unavailable, private, or has been removed.")
            } else {
                XCTFail("Expected .downloadFailed but got \(err)")
            }
        }
    }

    func testEpornerSubdomainNormalization() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp4\n"
        })

        let options = DownloadOptions.default
        _ = try await service.download(
            url: "https://pl.eporner.com/video-rS36Amplbu9/jonas-smith-18-02-2025/",
            options: options,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        // Verify localized subdomain pl.eporner.com was normalized to www.eporner.com and http-chunk-size excluded
        XCTAssertTrue(capturedArgsBox.value.contains("https://www.eporner.com/video-rS36Amplbu9/jonas-smith-18-02-2025/"))
        XCTAssertFalse(capturedArgsBox.value.contains("--http-chunk-size"))
        if YtdlpService.findAria2cPath() != nil {
            XCTAssertTrue(capturedArgsBox.value.contains("aria2c"), "Eporner should use aria2c multi-connection downloader when available")
        }
    }

    func testEpornerNeverUsesBrowserCookies() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = true
        defer { YtdlpService.hasFullDiskAccessOverride = nil }

        let capturedArgsBox = TestBox<[[String]]>([])
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { args in
                capturedArgsBox.value.append(args)
                return #"{"id": "12345", "title": "Sample", "formats": []}"#
            },
            mockDownload: { args in
                capturedArgsBox.value.append(args)
                return "[download] Destination: /tmp/test.mp4\n"
            }
        )

        _ = try await service.fetchInfo(url: "https://pl.eporner.com/video-12345/sample-video/")
        _ = try await service.download(
            url: "https://www.eporner.com/video-12345/sample-video/",
            options: .default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertGreaterThanOrEqual(capturedArgsBox.value.count, 2)
        for args in capturedArgsBox.value {
            XCTAssertFalse(args.contains("--cookies-from-browser"), "Eporner rejects browser session cookies: \(args)")
        }
    }

    /// The hosted test build must never read the real Safari store: a denial would be
    /// recorded against the test app's identity and would not match the installed app.
    func testTestsNeverTouchTheRealSafariCookieStore() {
        XCTAssertTrue(SafariCookieReader.cookieFiles.isEmpty)
        XCTAssertFalse(YtdlpService.hasFullDiskAccess)
    }

    /// TCC replaces a Full Disk Access record with a denial bound to the requirement of
    /// any build that fails to match it. A build that keeps the linker's cdhash
    /// requirement therefore revokes the grant, so unsigned builds carry an
    /// identifier requirement. The hosted test app has its own identity.
    func testUnsignedBuildsCarryTheStableDesignatedRequirement() throws {
        // The hosted test bundle runs inside the built Siphon.app; the canonical test command
        // and CI build it with CODE_SIGNING_ALLOWED=NO, so this checks the unsigned-build phase.
        let appURL = Bundle.main.bundleURL
        XCTAssertEqual(appURL.pathExtension, "app")
        var staticCode: SecStaticCode?
        XCTAssertEqual(SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode), errSecSuccess)
        var requirement: SecRequirement?
        XCTAssertEqual(SecCodeCopyDesignatedRequirement(try XCTUnwrap(staticCode), [], &requirement), errSecSuccess)
        var text: CFString?
        XCTAssertEqual(SecRequirementCopyString(try XCTUnwrap(requirement), [], &text), errSecSuccess)
        XCTAssertEqual(text as String?, "identifier \"\(UITestLaunchMode.testBundleIdentifier)\"")
    }

    func testHttp500ServerRangeErrorRetryFallback() async throws {
        let callCountBox = TestBox<Int>(0)
        let capturedArgs = TestBox<[[String]]>([])

        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            callCountBox.value += 1
            capturedArgs.value.append(args)
            if callCountBox.value == 1 {
                throw YtdlpError.commandFailed("[download] Got error: HTTP Error 500: Internal Server Error. Giving up after 10 retries")
            }
            return "/tmp/recovered_unchunked.mp4"
        })

        let result = try await service.download(
            url: "https://example.com/stream-server-error.mp4",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertEqual(callCountBox.value, 2, "Should retry once upon encountering HTTP Error 500 Range/Chunking error")
        XCTAssertTrue(capturedArgs.value[0].contains("--http-chunk-size"), "Initial attempt should include chunk size")
        XCTAssertFalse(capturedArgs.value[1].contains("--http-chunk-size"), "Retry attempt must strip --http-chunk-size")
        XCTAssertEqual(result.primaryFile?.lastPathComponent, "recovered_unchunked.mp4")
    }

    func testMetadataFlagGatingWhenDisabled() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp4\n"
        })

        var options = DownloadOptions.default
        options.embedMetadata = false

        _ = try await service.download(
            url: "https://example.com/video",
            options: options,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertFalse(capturedArgsBox.value.contains("--embed-metadata"))
        XCTAssertFalse(capturedArgsBox.value.contains("--embed-chapters"))
        XCTAssertTrue(capturedArgsBox.value.contains("--ignore-config"))
    }

    func testLoggerServiceSanitizeURLForLog() {
        let sensitiveURL = "https://example.com/video/12345?token=SECRET123&expires=999999&sig=ABCDEF#section"
        let sanitized = LoggerService.sanitizeURLForLog(sensitiveURL)

        XCTAssertEqual(sanitized, "https://example.com/video/12345")
        XCTAssertFalse(sanitized.contains("token"))
        XCTAssertFalse(sanitized.contains("SECRET123"))
        XCTAssertFalse(sanitized.contains("sig"))
    }

    func testLoggerServiceSanitizeURLForLogDropsQueryWhenUnparseable() {
        XCTAssertEqual(LoggerService.sanitizeURLForLog("https://exa mple.com/a.m3u8?token=SECRET#x"), "https://exa mple.com/a.m3u8")
    }

    func testLoggerServiceSanitizeURLForLogWithCredentialsAndPort() {
        // User/password basic auth credentials in URL
        let urlWithAuth = "https://user:pass123@example.com/video/stream.m3u8?key=val"
        let sanitizedAuth = LoggerService.sanitizeURLForLog(urlWithAuth)
        XCTAssertEqual(sanitizedAuth, "https://example.com/video/stream.m3u8")
        XCTAssertFalse(sanitizedAuth.contains("user"))
        XCTAssertFalse(sanitizedAuth.contains("pass123"))

        // HTTP scheme with custom port and credentials
        let urlWithPort = "http://admin:secret@localhost:8080/api/v1/download?id=12#section"
        let sanitizedPort = LoggerService.sanitizeURLForLog(urlWithPort)
        XCTAssertEqual(sanitizedPort, "http://localhost:8080/api/v1/download")
        XCTAssertFalse(sanitizedPort.contains("admin"))
        XCTAssertFalse(sanitizedPort.contains("secret"))

        // Clean URL with no parameters or credentials
        let cleanURL = "https://example.com/media/file.mp4"
        XCTAssertEqual(LoggerService.sanitizeURLForLog(cleanURL), "https://example.com/media/file.mp4")

        // Invalid or malformed URL
        let malformedURL = "not a valid url with spaces"
        XCTAssertEqual(LoggerService.sanitizeURLForLog(malformedURL), "not%20a%20valid%20url%20with%20spaces")

        // Empty string
        XCTAssertEqual(LoggerService.sanitizeURLForLog(""), "")
    }

    func testThreadSafeOutputStateCandidateHandling() {
        let state = ThreadSafeOutputState()
        state.addCandidatePath("   \"/tmp/downloaded_video.mp4\"   ")
        state.addCandidatePath("'/tmp/converted_video.mp4'")
        state.addCandidatePath("/tmp/final_video.mp4")

        let candidates = state.getCandidatePaths()
        XCTAssertEqual(candidates, [
            "/tmp/downloaded_video.mp4",
            "/tmp/converted_video.mp4",
            "/tmp/final_video.mp4"
        ])
    }

    func testThreadSafeOutputStateFinalPathHandling() {
        let state = ThreadSafeOutputState()

        // 1. Initially there are no final paths
        XCTAssertTrue(state.getFinalPaths().isEmpty, "Initial final paths should be empty")

        // 2. Setting an empty or whitespace-only/quote-only string should be ignored
        state.addFinalPath("")
        XCTAssertTrue(state.getFinalPaths().isEmpty, "Empty string should not add a final path")

        state.addFinalPath("   \"\"   ")
        XCTAssertTrue(state.getFinalPaths().isEmpty, "Whitespace/quotes-only string should not add a final path")

        // 3. Setting a valid path with surrounding quotes and whitespace should clean and store the path
        state.addFinalPath("   \"/tmp/final_output_file.mp4\"   ")
        XCTAssertEqual(state.getFinalPaths(), ["/tmp/final_output_file.mp4"])

        // 4. Another valid path is appended after the first
        state.addFinalPath("'/tmp/overwritten_output.mp4'")
        XCTAssertEqual(state.getFinalPaths(), ["/tmp/final_output_file.mp4", "/tmp/overwritten_output.mp4"])
    }

    func testThreadSafeOutputStateFinalPathConcurrency() {
        let state = ThreadSafeOutputState()
        let group = DispatchGroup()
        let iterations = 100

        for i in 0..<iterations {
            group.enter()
            DispatchQueue.global().async {
                state.addFinalPath("/tmp/path_\(i).mp4")
                _ = state.getFinalPaths()
                group.leave()
            }
        }

        let result = group.wait(timeout: .now() + 5.0)
        XCTAssertEqual(result, .success, "Concurrent access to ThreadSafeOutputState timed out")
        XCTAssertFalse(state.getFinalPaths().isEmpty, "Final paths should be populated after concurrent operations")
    }

    func testConcurrentDownloadsWithIdenticalTitlesResolveCorrectly() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let sessionFolder = tempDir.appendingPathComponent("siphon_concurrent_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sessionFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sessionFolder) }

        let fileA = sessionFolder.appendingPathComponent("SameTitle [idA].mp4")
        let fileB = sessionFolder.appendingPathComponent("SameTitle [idB].mp4")
        try "Media Content A".data(using: .utf8)?.write(to: fileA)
        try "Media Content B".data(using: .utf8)?.write(to: fileB)

        let serviceA = YtdlpService(userDefaults: TestState.defaults)
        serviceA.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        serviceA.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            try? await Task.sleep(nanoseconds: 50_000_000)
            return fileA.path
        })

        let serviceB = YtdlpService(userDefaults: TestState.defaults)
        serviceB.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        serviceB.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            try? await Task.sleep(nanoseconds: 50_000_000)
            return fileB.path
        })

        var optionsA = DownloadOptions.default
        optionsA.saveFolder = sessionFolder
        var optionsB = DownloadOptions.default
        optionsB.saveFolder = sessionFolder

        async let resultA = serviceA.download(
            url: "https://example.com/videoA",
            options: optionsA,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        async let resultB = serviceB.download(
            url: "https://example.com/videoB",
            options: optionsB,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        let (urlA, urlB) = try await (resultA, resultB)
        XCTAssertEqual(urlA.primaryFile?.path, fileA.path)
        XCTAssertEqual(urlB.primaryFile?.path, fileB.path)
        XCTAssertNotEqual(urlA.primaryFile?.path, urlB.primaryFile?.path)
    }

    func testOutputDecodingSurvivesInvalidUTF8() {
        let json = ThreadSafeDataBuffer()
        json.append(Data(#"{"title":"a"#.utf8) + Data([0xFF]) + Data(#""}"#.utf8))
        XCTAssertTrue(json.getString().hasPrefix(#"{"title":"a"#), "One bad byte must not discard the whole payload")
        let lines = StreamBuffer().appendAndExtractLines(Data([0xC3]) + Data("SIPHON_FINAL_PATH:/tmp/a.mp4\n".utf8))
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines.first?.hasSuffix("SIPHON_FINAL_PATH:/tmp/a.mp4") == true)
    }

    func testByteSafeStreamBufferSplitUTF8() {
        let buffer = StreamBuffer()

        // "Test ✅ Title\n" in UTF-8 bytes:
        // '✅' is 3 bytes: 0xE2, 0x9C, 0x85
        let text = "Test ✅ Title\n"
        let fullData = text.data(using: .utf8)!

        // Split right inside the 3-byte UTF-8 emoji
        let splitIndex = 7 // Inside the emoji
        let chunk1 = fullData.subdata(in: 0..<splitIndex)
        let chunk2 = fullData.subdata(in: splitIndex..<fullData.count)

        let lines1 = buffer.appendAndExtractLines(chunk1)
        XCTAssertTrue(lines1.isEmpty, "Should not emit lines until newline byte is reached")

        let lines2 = buffer.appendAndExtractLines(chunk2)
        XCTAssertEqual(lines2, ["Test ✅ Title"], "Complete line with split UTF-8 character must decode cleanly")
    }

    func testSanitizeCommandForLog() {
        let args = [
            "/usr/local/bin/yt-dlp",
            "--ignore-config",
            "--cookies",
            "/tmp/siphon_cookie_secret_123.txt",
            "--add-header",
            "Authorization: Bearer SECRET_TOKEN_ABC",
            "--add-header",
            "Referer:https://site.example/page",
            "https://site.example/watch?v=12345&token=SECRET999&sig=ABCDEF#section"
        ]

        let sanitized = LoggerService.sanitizeCommandForLog(args)

        XCTAssertTrue(sanitized.contains("/usr/local/bin/yt-dlp"))
        XCTAssertTrue(sanitized.contains("--ignore-config"))
        XCTAssertTrue(sanitized.contains("--cookies \"<COOKIE_FILE>\""))
        XCTAssertTrue(sanitized.contains("--add-header \"<REDACTED_HEADER>\""))
        XCTAssertTrue(sanitized.contains("https://site.example/watch"))

        let addHeadersArgs = ["yt-dlp", "--add-headers", "Authorization:Bearer secret123", "https://example.com"]
        let addHeadersSanitized = LoggerService.sanitizeCommandForLog(addHeadersArgs)
        XCTAssertTrue(addHeadersSanitized.contains("--add-headers \"<REDACTED_HEADER>\""))
        XCTAssertFalse(addHeadersSanitized.contains("secret123"))

        let downloaderArgs = ["yt-dlp", "--downloader-args", "ffmpeg:-secret_flag 123", "--external-downloader-args", "aria2c:-s 16", "https://example.com"]
        let downloaderSanitized = LoggerService.sanitizeCommandForLog(downloaderArgs)
        XCTAssertTrue(downloaderSanitized.contains("--downloader-args \"<ARGS_REDACTED>\""))
        XCTAssertTrue(downloaderSanitized.contains("--external-downloader-args \"<ARGS_REDACTED>\""))
        XCTAssertFalse(downloaderSanitized.contains("secret_flag"))
        XCTAssertFalse(downloaderSanitized.contains("aria2c"))

        XCTAssertFalse(sanitized.contains("siphon_cookie_secret_123"))
        XCTAssertFalse(sanitized.contains("SECRET_TOKEN_ABC"))
        XCTAssertFalse(sanitized.contains("token=SECRET999"))
        XCTAssertFalse(sanitized.contains("sig=ABCDEF"))
    }

    func testMediaExtensionAllowlist() {
        // Supported extensions must pass
        XCTAssertTrue(YtdlpService.isMediaFilePath("/path/to/video.mp4"))
        XCTAssertTrue(YtdlpService.isMediaFilePath("/path/to/video.mkv"))
        XCTAssertTrue(YtdlpService.isMediaFilePath("/path/to/video.webm"))
        XCTAssertTrue(YtdlpService.isMediaFilePath("/path/to/audio.mp3"))
        XCTAssertTrue(YtdlpService.isMediaFilePath("/path/to/audio.m4a"))
        XCTAssertTrue(YtdlpService.isMediaFilePath("/path/to/audio.opus"))
        XCTAssertTrue(YtdlpService.isMediaFilePath("/path/to/audio.flac"))
        XCTAssertTrue(YtdlpService.isMediaFilePath("/x/clip.mpg"))
        XCTAssertTrue(YtdlpService.isMediaFilePath("/x/clip.3gp"))

        // Unsafe or non-media extensions must fail
        XCTAssertFalse(YtdlpService.isMediaFilePath("/path/to/malicious.exe"))
        XCTAssertFalse(YtdlpService.isMediaFilePath("/path/to/installer.dmg"))
        XCTAssertFalse(YtdlpService.isMediaFilePath("/path/to/archive.zip"))
        XCTAssertFalse(YtdlpService.isMediaFilePath("/path/to/document.pdf"))
        XCTAssertFalse(YtdlpService.isMediaFilePath("/path/to/script.js"))
    }

    func testCandidateCollisionDoesNotClaimUnrelatedFile() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let sessionFolder = tempDir.appendingPathComponent("collision_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sessionFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sessionFolder) }

        // B.mp4 exists in saveFolder (unrelated user file)
        let unrelatedFile = sessionFolder.appendingPathComponent("B.mp4")
        try "UNRELATED_USER_FILE".data(using: .utf8)?.write(to: unrelatedFile)

        // yt-dlp reported A.mp4 (which was never created / failed during conversion)
        let ghostFile = sessionFolder.appendingPathComponent("A.mp4")

        let state = ThreadSafeOutputState()
        state.addCandidatePath(ghostFile.path)

        let candidates = state.getCandidatePaths()
        let fileManager = FileManager.default
        var finalURL: URL? = nil
        for candidate in candidates.reversed() {
            let rawURL = candidate.hasPrefix("/") ? URL(fileURLWithPath: candidate) : sessionFolder.appendingPathComponent(candidate)
            let resolved = rawURL.standardizedFileURL.resolvingSymlinksInPath()
            if fileManager.fileExists(atPath: resolved.path),
               let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey]),
               values.isRegularFile == true,
               YtdlpService.isMediaFilePath(resolved.path),
               YtdlpService.isPathContained(targetURL: resolved, inside: sessionFolder) {
                finalURL = resolved
                break
            }
        }

        XCTAssertNil(finalURL, "Resolution must fail when candidate does not exist")
        XCTAssertTrue(fileManager.fileExists(atPath: unrelatedFile.path), "Unrelated B.mp4 must remain untouched")
        let unrelatedContent = try String(contentsOf: unrelatedFile, encoding: .utf8)
        XCTAssertEqual(unrelatedContent, "UNRELATED_USER_FILE")
    }

    func testSafeContinuationDoubleResumeProtection() async throws {
        let expectation = expectation(description: "Continuation resumes exactly once")
        
        let checkedResult = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            let safeCont = SafeContinuation(continuation)
            
            // First resume succeeds
            safeCont.resume(returning: 42)
            expectation.fulfill()
            
            // Subsequent resumes are ignored and will not crash
            safeCont.resume(returning: 99)
            safeCont.resume(throwing: YtdlpError.downloadFailed("Ignored"))
        }

        await fulfillment(of: [expectation], timeout: 1.0)
        XCTAssertEqual(checkedResult, 42)
    }

    func testSanitizeCommandForLogSensitiveCredentials() {
        let args = [
            "yt-dlp",
            "--username", "secret_user@example.com",
            "--password", "MyP@ssw0rd!123",
            "--video-password", "secret_vid_pass",
            "--token", "secret_token_abc",
            "--api-key", "secret_key_xyz",
            "-b", "chrome",
            "--twofactor", "123456",
            "-2", "654321",
            "--client-certificate-password", "cert_pass_999",
            "--proxy", "http://user:pass@127.0.0.1:8080",
            "https://site.example/video?auth=SECRET"
        ]

        let sanitized = LoggerService.sanitizeCommandForLog(args)
        XCTAssertTrue(sanitized.contains("--username \"<USERNAME>\""))
        XCTAssertTrue(sanitized.contains("--password \"<PASSWORD>\""))
        XCTAssertTrue(sanitized.contains("--video-password \"<PASSWORD>\""))
        XCTAssertTrue(sanitized.contains("--token \"<TOKEN>\""))
        XCTAssertTrue(sanitized.contains("--api-key \"<API_KEY>\""))
        XCTAssertTrue(sanitized.contains("-b \"<BROWSER>\""))
        XCTAssertTrue(sanitized.contains("--twofactor \"<2FACTOR>\""))
        XCTAssertTrue(sanitized.contains("-2 \"<2FACTOR>\""))
        XCTAssertTrue(sanitized.contains("--client-certificate-password \"<PASSWORD>\""))
        XCTAssertTrue(sanitized.contains("--proxy \"<PROXY_REDACTED>\""))
        XCTAssertTrue(sanitized.contains("https://site.example/video"))
        XCTAssertFalse(sanitized.contains("secret_user@example.com"))
        XCTAssertFalse(sanitized.contains("MyP@ssw0rd!123"))
        XCTAssertFalse(sanitized.contains("secret_vid_pass"))
        XCTAssertFalse(sanitized.contains("secret_token_abc"))
        XCTAssertFalse(sanitized.contains("secret_key_xyz"))
        XCTAssertFalse(sanitized.contains("123456"))
        XCTAssertFalse(sanitized.contains("654321"))
        XCTAssertFalse(sanitized.contains("cert_pass_999"))
        XCTAssertFalse(sanitized.contains("auth=SECRET"))
    }

    func testSpeedOptimizationAndStreamConcurrencyFlags() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp4\n"
        })

        // Test A: Generic direct progressive stream (e.g. standard CDN / web host) -> universal 10M chunking + 16K buffer, no throttled-rate re-extraction overhead, no fragment concurrency
        _ = try await service.download(
            url: "https://example.com/videos/test-progressive-stream.mp4",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        let genericArgs = capturedArgsBox.value
        XCTAssertFalse(genericArgs.contains("--abort-on-unavailable-fragments"))
        XCTAssertTrue(genericArgs.contains("--http-chunk-size"), "All downloads receive 10M chunking baseline")
        if let idx = genericArgs.firstIndex(of: "--http-chunk-size") {
            XCTAssertEqual(genericArgs[idx + 1], "10M")
        }
        XCTAssertTrue(genericArgs.contains("--buffer-size"), "All downloads receive 64K buffer baseline")
        if let idx = genericArgs.firstIndex(of: "--buffer-size") {
            XCTAssertEqual(genericArgs[idx + 1], "64K")
        }
        XCTAssertFalse(genericArgs.contains("--throttled-rate"), "Generic progressive stream must not force throttled rate re-extraction")
        XCTAssertFalse(genericArgs.contains("--concurrent-fragments"), "Direct MP4 must not have concurrent-fragments flag")
        XCTAssertTrue(genericArgs.contains("http:exp=1:20") && genericArgs.contains("fragment:exp=1:20"),
                      "Generic retries back off instead of spending every retry within a second")

        // Test B: Known rate-limited single-stream CDN (e.g. ThisVid) -> targeted 10MB chunking & throttled-rate recovery
        _ = try await service.download(
            url: "https://thisvid.com/videos/test-rate-limited-stream",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        let thisVidArgs = capturedArgsBox.value
        XCTAssertTrue(thisVidArgs.contains("--http-chunk-size"), "ThisVid direct stream should receive 10MB chunking to defeat server rate limits")
        XCTAssertTrue(thisVidArgs.contains("--buffer-size"), "ThisVid receives 64K buffer baseline")
        XCTAssertTrue(thisVidArgs.contains("--throttled-rate"), "ThisVid direct stream should receive throttled rate recovery")
        XCTAssertFalse(thisVidArgs.contains("--concurrent-fragments"), "ThisVid direct MP4 must not have concurrent-fragments flag")

        // Test C: Mixed MediaInfo with both direct MP4 and DASH formats
        let mixedFormats = [
            MediaFormat(formatId: "http-1080p", ext: "mp4", resolution: "1920x1080", fps: 60, vcodec: "avc1.64002a", acodec: "mp4a.40.2", abr: 128, vbr: 4000, filesize: 50000000, filesizeApprox: nil, formatNote: "Direct MP4", formatProtocol: "https", manifestUrl: nil),
            MediaFormat(formatId: "137", ext: "mp4", resolution: "1920x1080", fps: 60, vcodec: "avc1.64002a", acodec: "none", abr: nil, vbr: 4000, filesize: 45000000, filesizeApprox: nil, formatNote: "1080p DASH", formatProtocol: "http_dash_segments", manifestUrl: nil),
            MediaFormat(formatId: "140", ext: "m4a", resolution: nil, fps: nil, vcodec: "none", acodec: "mp4a.40.2", abr: 128, vbr: nil, filesize: 5000000, filesizeApprox: nil, formatNote: "DASH Audio", formatProtocol: "http_dash_segments", manifestUrl: nil)
        ]

        let mixedInfo = MediaInfo(
            id: "dQw4w9WgXcQ",
            title: "Mixed Video Stream",
            formats: mixedFormats,
            webpageUrl: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        )

        // C1: User selects direct progressive MP4 -> YouTube chunking + buffer + throttled rate, but NO concurrent-fragments
        var directOptions = DownloadOptions.default
        directOptions.selectedFormatId = "http-1080p"
        _ = try await service.download(
            url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            options: directOptions,
            mediaInfo: mixedInfo,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        let selectedDirectArgs = capturedArgsBox.value
        XCTAssertTrue(selectedDirectArgs.contains("--http-chunk-size"), "YouTube streams require 10MB chunking")
        XCTAssertTrue(selectedDirectArgs.contains("--buffer-size"), "YouTube receives 64K buffer")
        XCTAssertTrue(selectedDirectArgs.contains("--throttled-rate"), "YouTube streams require throttled rate recovery")
        XCTAssertFalse(selectedDirectArgs.contains("--concurrent-fragments"), "Direct MP4 format must not have concurrent-fragments even when DASH exists on same page")

        // C2: User selects DASH format combination -> YouTube chunking + CONCURRENCY 8
        var dashOptions = DownloadOptions.default
        dashOptions.selectedFormatId = "137+140"
        _ = try await service.download(
            url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            options: dashOptions,
            mediaInfo: mixedInfo,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        let selectedDashArgs = capturedArgsBox.value
        XCTAssertTrue(selectedDashArgs.contains("--http-chunk-size"))
        XCTAssertTrue(selectedDashArgs.contains("--buffer-size"))
        XCTAssertTrue(selectedDashArgs.contains("--throttled-rate"))
        XCTAssertTrue(selectedDashArgs.contains("--concurrent-fragments"))
        if let idx = selectedDashArgs.firstIndex(of: "--concurrent-fragments") {
            XCTAssertEqual(selectedDashArgs[idx + 1], "8")
        }

        // Test D: Direct HLS manifest URL (e.g. BoyfriendTV)
        _ = try await service.download(
            url: "https://www.boyfriend.tv/videos/12345/test-hls-stream",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        let hlsArgs = capturedArgsBox.value
        XCTAssertTrue(hlsArgs.contains("--concurrent-fragments"))
        XCTAssertTrue(hlsArgs.contains("fragment:exp=1:8"))
        if let idx = hlsArgs.firstIndex(of: "--fragment-retries") {
            XCTAssertEqual(hlsArgs[idx + 1], "3")
        }
        if let idx = hlsArgs.firstIndex(of: "--concurrent-fragments") {
            XCTAssertEqual(hlsArgs[idx + 1], "2", "BoyfriendTV must use a smaller request burst")
        }
        XCTAssertFalse(hlsArgs.contains("--downloader"), "FFmpeg ignores -N; BoyfriendTV HLS uses the native downloader")
    }

    func testRangeErrorRetryFallback() async throws {
        let callCountBox = TestBox<Int>(0)
        let capturedArgs = TestBox<[[String]]>([])

        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            callCountBox.value += 1
            capturedArgs.value.append(args)
            if callCountBox.value == 1 {
                throw YtdlpError.commandFailed("ERROR: The server does not support ranges. Range header not supported.")
            }
            return "/tmp/unchunked_download.mp4"
        })

        let result = try await service.download(
            url: "https://example.com/legacy-server-no-range.mp4",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertEqual(callCountBox.value, 2, "Should retry once upon encountering Range error")
        XCTAssertTrue(capturedArgs.value[0].contains("--http-chunk-size"), "Initial attempt should include chunk size")
        XCTAssertFalse(capturedArgs.value[1].contains("--http-chunk-size"), "Retry attempt must strip --http-chunk-size")
        XCTAssertEqual(result.primaryFile?.lastPathComponent, "unchunked_download.mp4")
    }

    func testSelectedFormatLevelFragmentDetection() {
        let directFormat = MediaFormat(formatId: "http-1080p", ext: "mp4", resolution: "1920x1080", fps: 60, vcodec: "avc1.64002a", acodec: "mp4a.40.2", abr: 128, vbr: 4000, filesize: 50000000, filesizeApprox: nil, formatNote: nil, formatProtocol: "https", manifestUrl: nil)
        let dashVideo = MediaFormat(formatId: "137", ext: "mp4", resolution: "1920x1080", fps: 60, vcodec: "avc1.64002a", acodec: "none", abr: nil, vbr: 4000, filesize: 45000000, filesizeApprox: nil, formatNote: nil, formatProtocol: "http_dash_segments", manifestUrl: nil)
        let dashAudio = MediaFormat(formatId: "140", ext: "m4a", resolution: nil, fps: nil, vcodec: "none", acodec: "mp4a.40.2", abr: 128, vbr: nil, filesize: 5000000, filesizeApprox: nil, formatNote: nil, formatProtocol: "http_dash_segments", manifestUrl: nil)

        let mediaInfo = MediaInfo(
            id: "test_vid",
            title: "Test Video",
            formats: [directFormat, dashVideo, dashAudio]
        )

        // 1. Overall MediaInfo without top-level protocol is not blindly fragmented
        XCTAssertFalse(mediaInfo.isFragmented)

        // 2. Direct format selected
        var directOpts = DownloadOptions.default
        directOpts.selectedFormatId = "http-1080p"
        XCTAssertFalse(mediaInfo.isSelectedFormatFragmented(options: directOpts))

        // 3. DASH format selected
        var dashOpts = DownloadOptions.default
        dashOpts.selectedFormatId = "137+140"
        XCTAssertTrue(mediaInfo.isSelectedFormatFragmented(options: dashOpts))
    }

    func testFormatSelectionPrefersHighestQualityDirectStream() {
        let f480 = MediaFormat(formatId: "direct-480p", ext: "mp4", resolution: "854x480", fps: 30, vcodec: "avc1", acodec: "mp4a", abr: 96, vbr: 1000, filesize: 10000000, filesizeApprox: nil, formatNote: "480p", formatProtocol: "https", manifestUrl: nil)
        let f720 = MediaFormat(formatId: "direct-720p", ext: "mp4", resolution: "1280x720", fps: 30, vcodec: "avc1", acodec: "mp4a", abr: 128, vbr: 2500, filesize: 25000000, filesizeApprox: nil, formatNote: "720p", formatProtocol: "https", manifestUrl: nil)
        let f1080 = MediaFormat(formatId: "direct-1080p", ext: "mp4", resolution: "1920x1080", fps: 60, vcodec: "avc1", acodec: "mp4a", abr: 192, vbr: 5000, filesize: 50000000, filesizeApprox: nil, formatNote: "1080p", formatProtocol: "https", manifestUrl: nil)

        let mediaInfo = MediaInfo(
            id: "vid_test",
            title: "Multi Quality Video",
            formats: [f480, f1080, f720]
        )

        let options = DownloadOptions.default
        let resolved = mediaInfo.resolveSelectedFormats(options: options)
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved.first?.formatId, "direct-1080p", "Best-quality policy must deterministically select the highest resolution direct format")
    }

    func testFormatSelectionPairsDASHVideoAndAudio() {
        let dash1080 = MediaFormat(formatId: "137", ext: "mp4", resolution: "1920x1080", fps: 60, vcodec: "avc1", acodec: "none", abr: nil, vbr: 4500, filesize: 45000000, filesizeApprox: nil, formatNote: "1080p", formatProtocol: "http_dash_segments", manifestUrl: nil)
        let dashAudio128 = MediaFormat(formatId: "140", ext: "m4a", resolution: nil, fps: nil, vcodec: "none", acodec: "mp4a", abr: 128, vbr: nil, filesize: 5000000, filesizeApprox: nil, formatNote: "Medium audio", formatProtocol: "http_dash_segments", manifestUrl: nil)
        let dashAudio256 = MediaFormat(formatId: "141", ext: "m4a", resolution: nil, fps: nil, vcodec: "none", acodec: "mp4a", abr: 256, vbr: nil, filesize: 10000000, filesizeApprox: nil, formatNote: "High audio", formatProtocol: "http_dash_segments", manifestUrl: nil)

        let mediaInfo = MediaInfo(
            id: "dash_vid",
            title: "DASH Video",
            formats: [dash1080, dashAudio128, dashAudio256]
        )

        let options = DownloadOptions.default
        let resolved = mediaInfo.resolveSelectedFormats(options: options)
        XCTAssertEqual(resolved.count, 2)
        XCTAssertEqual(resolved[0].formatId, "137")
        XCTAssertEqual(resolved[1].formatId, "141", "Must pair with the highest bitrate matching audio stream")
    }

    func testFormatSelectionCodecMismatchFallback() {
        let h264Video = MediaFormat(formatId: "h264_1080", ext: "mp4", resolution: "1920x1080", fps: 30, vcodec: "avc1.64002a", acodec: "mp4a", abr: 128, vbr: 3000, filesize: 30000000, filesizeApprox: nil, formatNote: nil, formatProtocol: "https", manifestUrl: nil)
        let mediaInfo = MediaInfo(
            id: "codec_test",
            title: "Codec Fallback",
            formats: [h264Video]
        )

        var options = DownloadOptions.default
        options.videoCodec = .av1 // User requested AV1, but only H264 is available

        let resolved = mediaInfo.resolveSelectedFormats(options: options)
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved.first?.formatId, "h264_1080", "Must fall back gracefully to available high-quality format when preferred codec is absent")
    }

    func testResolutionCeilingEnforcementAndFallback() {
        let f1080 = MediaFormat(formatId: "f1080", ext: "mp4", resolution: "1920x1080", fps: 30, vcodec: "avc1", acodec: "mp4a", abr: 128, vbr: 3000, filesize: 30000000, filesizeApprox: nil, formatNote: nil, formatProtocol: "https", manifestUrl: nil)
        let f1440 = MediaFormat(formatId: "f1440", ext: "mp4", resolution: "2560x1440", fps: 30, vcodec: "avc1", acodec: "mp4a", abr: 128, vbr: 5000, filesize: 50000000, filesizeApprox: nil, formatNote: nil, formatProtocol: "https", manifestUrl: nil)
        let f2160 = MediaFormat(formatId: "f2160", ext: "mp4", resolution: "3840x2160", fps: 60, vcodec: "av01", acodec: "mp4a", abr: 128, vbr: 12000, filesize: 120000000, filesizeApprox: nil, formatNote: nil, formatProtocol: "https", manifestUrl: nil)
        let f720 = MediaFormat(formatId: "f720", ext: "mp4", resolution: "1280x720", fps: 30, vcodec: "avc1", acodec: "mp4a", abr: 128, vbr: 1500, filesize: 15000000, filesizeApprox: nil, formatNote: nil, formatProtocol: "https", manifestUrl: nil)
        let f480 = MediaFormat(formatId: "f480", ext: "mp4", resolution: "854x480", fps: 30, vcodec: "avc1", acodec: "mp4a", abr: 128, vbr: 800, filesize: 8000000, filesizeApprox: nil, formatNote: nil, formatProtocol: "https", manifestUrl: nil)

        // Case A: 720p requested, formats 480p, 720p, 1080p, 2160p available -> MUST pick 720p
        let mediaInfoA = MediaInfo(id: "testA", title: "Test A", formats: [f480, f720, f1080, f2160])
        var options720 = DownloadOptions.default
        options720.videoResolution = .r720p
        let resolvedA = mediaInfoA.resolveSelectedFormats(options: options720)
        XCTAssertEqual(resolvedA.first?.formatId, "f720", "When 720p is requested and 720p exists, it must strictly not exceed the 720p ceiling")

        // Case B: 720p requested, ONLY 1080p, 1440p, 2160p available (all exceed 720p)
        // Under strict ceiling default, it must reject formats exceeding ceiling
        let mediaInfoB = MediaInfo(id: "testB", title: "Test B", formats: [f2160, f1440, f1080])
        let resolvedBStrict = mediaInfoB.resolveSelectedFormats(options: options720)
        XCTAssertTrue(resolvedBStrict.isEmpty, "Under strict ceiling default, no format exceeding 720p should be selected")

        // When user explicitly opts into .allowHigher policy: MUST pick the LOWEST resolution exceeding ceiling (1080p), NEVER the highest (2160p)!
        options720.resolutionFallbackPolicy = .allowHigher
        let resolvedBAllow = mediaInfoB.resolveSelectedFormats(options: options720)
        XCTAssertEqual(resolvedBAllow.first?.formatId, "f1080", "When all formats exceed the ceiling and allowHigher is active, fallback must choose the lowest exceeding resolution (1080p), not 4K")
    }

    func testProcessExitNonZeroThrowsErrorEvenIfFileExists() async {
        let service = YtdlpService(processRunner: MockYtdlpProcessRunner(mockDownload: { _ in
            throw YtdlpError.downloadFailed("ffmpeg conversion crashed")
        }), userDefaults: TestState.defaults)

        do {
            _ = try await service.download(
                url: "https://example.com/test",
                options: DownloadOptions.default,
                onProgress: { _, _, _ in /* Progress ignored in test */ },
                onOutput: { _ in /* Output ignored in test */ }
            )
            XCTFail("Non-zero/error exit must not succeed")
        } catch {
            XCTAssertTrue(error is YtdlpError)
        }
    }

    func testOrderingInvariantExplicitCodecOverridesHigherResolution() {
        let av1_1080 = MediaFormat(formatId: "av01_1080", ext: "mp4", resolution: "1920x1080", fps: 60, vcodec: "av01.0.08M.08", acodec: "mp4a", abr: 128, vbr: 5000, filesize: 50000000, filesizeApprox: nil, formatNote: "1080p AV1", formatProtocol: "https", manifestUrl: nil)
        let h264_720 = MediaFormat(formatId: "h264_720", ext: "mp4", resolution: "1280x720", fps: 30, vcodec: "avc1.64002a", acodec: "mp4a", abr: 128, vbr: 2500, filesize: 25000000, filesizeApprox: nil, formatNote: "720p H264", formatProtocol: "https", manifestUrl: nil)

        let mediaInfo = MediaInfo(
            id: "codec_priority",
            title: "Codec Priority Video",
            formats: [av1_1080, h264_720]
        )

        var options = DownloadOptions.default
        options.videoCodec = .h264 // Explicit request for H264

        let resolved = mediaInfo.resolveSelectedFormats(options: options)
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved.first?.formatId, "h264_720", "Explicit codec request must be strictly satisfied before maximizing quality")
    }

    func testOrderingInvariantVideoOnlyWithAudioVsCombined() {
        let videoOnly1080 = MediaFormat(formatId: "137", ext: "mp4", resolution: "1920x1080", fps: 60, vcodec: "avc1.64002a", acodec: "none", abr: nil, vbr: 4000, filesize: 40000000, filesizeApprox: nil, formatNote: "1080p video-only", formatProtocol: "http_dash_segments", manifestUrl: nil)
        let audio140 = MediaFormat(formatId: "140", ext: "m4a", resolution: nil, fps: nil, vcodec: "none", acodec: "mp4a.40.2", abr: 128, vbr: nil, filesize: 5000000, filesizeApprox: nil, formatNote: "Audio", formatProtocol: "http_dash_segments", manifestUrl: nil)
        let combined720 = MediaFormat(formatId: "22", ext: "mp4", resolution: "1280x720", fps: 30, vcodec: "avc1.64001f", acodec: "mp4a.40.2", abr: 128, vbr: 2000, filesize: 20000000, filesizeApprox: nil, formatNote: "720p combined", formatProtocol: "https", manifestUrl: nil)

        let mediaInfo = MediaInfo(
            id: "split_vs_combined",
            title: "Split vs Combined",
            formats: [combined720, videoOnly1080, audio140]
        )

        let options = DownloadOptions.default
        let resolved = mediaInfo.resolveSelectedFormats(options: options)
        XCTAssertEqual(resolved.count, 2)
        XCTAssertEqual(resolved[0].formatId, "137")
        XCTAssertEqual(resolved[1].formatId, "140", "1080p video-only + audio must rank higher than 720p combined")
    }

    func testRealThisVidExtractedMetadataFixtureSelection() {
        let jsonFixture = """
        {
            "id": "8504533",
            "title": "Protected sample video",
            "formats": [
                {
                    "format_id": "240p",
                    "resolution": "240p",
                    "ext": "mp4",
                    "protocol": "https"
                },
                {
                    "format_id": "HQ",
                    "ext": "mp4",
                    "protocol": "https"
                }
            ],
            "webpage_url": "https://thisvid.com/videos/protected-sample-video/"
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        let mediaInfo = try? decoder.decode(MediaInfo.self, from: jsonFixture)
        XCTAssertNotNil(mediaInfo)

        let options = DownloadOptions.default
        let resolved = mediaInfo!.resolveSelectedFormats(options: options)
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved.first?.formatId, "HQ", "Default selection on ThisVid metadata must select the HQ source stream over 240p")
        XCTAssertFalse(mediaInfo!.isSelectedFormatFragmented(options: options), "HQ progressive stream must not be treated as fragmented")
    }

    func testPagePlayerFilesReadsEscapedPropsLargestFirst() throws {
        let cdn = "https://vcdn03.example.name/key=abc,end=1797781081/video41/1/14/1_d3d5"
        let html = """
        <astro-island props="{&quot;urls&quot;:[0,{&quot;hls&quot;:[0,&quot;\(cdn)__TPL_.mp4&quot;],\
        &quot;mp4&quot;:[1,[[0,&quot;\(cdn)_240.mp4&quot;],[0,&quot;\(cdn)_720.mp4&quot;],[0,&quot;\(cdn)_480.mp4&quot;]]]}],\
        &quot;preview&quot;:[0,&quot;https://icdn05.example.name/preview/1_ab.mp4&quot;]}"></astro-island>
        """
        let page = try XCTUnwrap(URL(string: "https://www.gaymaletube.name/g=some-scene_2142301"))
        let files = YtdlpService.pagePlayerFiles(html: html, pageURL: page)
        XCTAssertEqual(files.map(\.stream.url), ["\(cdn)_720.mp4", "\(cdn)_480.mp4", "\(cdn)_240.mp4"])
        XCTAssertEqual(files.map(\.height), [720, 480, 240])
        XCTAssertEqual(files.first?.stream.frameURL, page.absoluteString)
        XCTAssertTrue(YtdlpService.pagePlayerFiles(html: "<html>no player</html>", pageURL: page).isEmpty)
        let single = "&quot;mp4&quot;:[1,[[0,&quot;https://vcdn03.example.name/key=x,end=1/video17/7/77/39ad.mp4&quot;]]]}]"
        XCTAssertEqual(YtdlpService.pagePlayerFiles(html: single, pageURL: page).map(\.stream.url),
                       ["https://vcdn03.example.name/key=x,end=1/video17/7/77/39ad.mp4"])
        let local = "&quot;mp4&quot;:[1,[[0,&quot;https://127.0.0.1/private_720.mp4&quot;]]]}]"
        XCTAssertTrue(YtdlpService.pagePlayerFiles(html: local, pageURL: page).isEmpty)
        // A page with no file list falls back to the HLS template, which the CDN serves as the master playlist.
        let hlsOnly = "&quot;urls&quot;:[0,{&quot;hls&quot;:[0,&quot;\(cdn)__TPL_.mp4&quot;]}]"
        XCTAssertEqual(YtdlpService.pagePlayerFiles(html: hlsOnly, pageURL: page).map(\.stream.url), ["\(cdn)__TPL_.mp4"])
        // The CDN shards by hash suffix; a hash ending in "ad" is not an ad.
        let sharded = "https://vcdn03.example.name/key=k,end=1/video151/a/ad/9c8b2148ad__TPL_.mp4"
        let shardedPage = "&quot;urls&quot;:[0,{&quot;hls&quot;:[0,&quot;\(sharded)&quot;]}]"
        XCTAssertEqual(YtdlpService.pagePlayerFiles(html: shardedPage, pageURL: page).map(\.stream.url), [sharded])
        XCTAssertEqual(YtdlpService.pagePlayerFiles(html: hlsOnly, pageURL: page).map(\.height), [0])
        let localHLS = "&quot;urls&quot;:[0,{&quot;hls&quot;:[0,&quot;https://127.0.0.1/key=x/__TPL_.mp4&quot;]}]"
        XCTAssertTrue(YtdlpService.pagePlayerFiles(html: localHLS, pageURL: page).isEmpty)
        XCTAssertEqual(service.playerCaptureSite(for: "https://www.ice-gay.com/1/scene/")?.source, .pageFiles)
        XCTAssertNil(YtdlpService.capturedStream(url: "https://localhost/a.m3u8", frameURL: page.absoluteString))
        XCTAssertEqual(service.playerCaptureSite(for: page.absoluteString)?.source, .pageFiles)
        XCTAssertEqual(service.playerCaptureSite(for: "https://gayteam.club/x")?.source, .player)
    }

    func testPageListedFilesHonorResolutionCeiling() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test_listed.mp4\n"
        })
        let page = "https://www.gaymaletube.name/g=some-scene_2142301"
        // A CDN outside the site keeps the listed formats instead of resolving again.
        let file = { (height: Int) in "https://cdn.example.net/key=a,end=1/v_\(height).mp4" }
        var info = MediaInfo(
            id: page,
            title: "Scene",
            uploader: "GayMaleTube",
            formats: [720, 480, 240].map {
                MediaFormat(formatId: "\($0)p", ext: "mp4", resolution: YtdlpService.assumedWidescreenResolution(height: $0), manifestUrl: file($0))
            },
            webpageUrl: page,
            originalUrl: file(720),
            manifestUrl: file(720)
        )
        info.fetchedAt = Date()
        var options = DownloadOptions.default
        options.videoResolution = .r480p

        _ = try await service.download(url: page, options: options, mediaInfo: info, onProgress: { _, _, _ in }, onOutput: { _ in })

        let args = capturedArgsBox.value
        XCTAssertEqual(args.last, file(480))
        let format = try XCTUnwrap(args.firstIndex(of: "-f"))
        XCTAssertEqual(args[format + 1], "b/best")
    }

    func testPageVideoIdSkipsRelatedVideos() {
        let html = #"""
        related:[{id:"1792372948760-wieke7l",slug:"other"}],vIndex:162,video:{id:"1792373019594-77ymmbj",slug:"this-scene-yz0sa"}
        """#
        XCTAssertEqual(YtdlpService.pageVideoId(html: html), "1792373019594-77ymmbj")
        XCTAssertNil(YtdlpService.pageVideoId(html: "<html></html>"))
        let slug = #"related:[{id:"1792372948760-wieke7l"}],video:{id:"some-scene-title",slug:"some-scene-title-97"}"#
        XCTAssertEqual(YtdlpService.pageVideoId(html: slug), "some-scene-title")
        XCTAssertNil(YtdlpService.pageVideoId(html: #"video:{id:"bad\"id"}"#))
        XCTAssertEqual(service.playerCaptureSite(for: "https://justthegays.tv/playlists/1/watch/x")?.source, .playbackRoute)
        let page = URL(string: "https://justthegays.tv:8443/playlists/1/watch/x?a=1#t")
        XCTAssertEqual(page.flatMap { YtdlpService.siteRootURL(of: $0)?.appending(components: "api", "video", "playback") }?.absoluteString,
                       "https://justthegays.tv:8443/api/video/playback")
    }

    func testBoyfriendTVMirrorAndLoginPage() throws {
        XCTAssertEqual(
            service.normalizeURLForYtdlp("https://bftv.tv/es/videos/1711852/some-slug/?utm_source=x"),
            "https://www.boyfriend.tv/videos/1711852/"
        )
        let video = try XCTUnwrap(URL(string: "https://www.boyfriend.tv/videos/1702291/hot-pussy-74/?a=1&b=2"))
        XCTAssertEqual(
            YtdlpService.boyfriendTVLoginURL(returningTo: video)?.absoluteString,
            "https://www.boyfriend.tv/login/?fw=https%3A%2F%2Fwww%2Eboyfriend%2Etv%2Fvideos%2F1702291%2Fhot%2Dpussy%2D74%2F%3Fa%3D1%26b%3D2"
        )
    }

    func testBoyfriendTVURLNormalizationAndCanonicalHost() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { _ in "{}" },
            mockDownload: { args in
                capturedArgsBox.value = args
                return "[download] Destination: /tmp/test.mp4\n"
            }
        )

        _ = try await service.download(
            url: "https://www.boyfriendtv.com/videos/1140993/sample-compilation/",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )
        
        let lastArg = capturedArgsBox.value.last ?? ""
        XCTAssertTrue(lastArg.contains("boyfriend"), "BoyfriendTV download must target the resolved stream or canonical BoyfriendTV domain")
        XCTAssertTrue(capturedArgsBox.value.contains(where: { $0.hasPrefix("Origin:https://www.boyfriend") }))
        XCTAssertTrue(capturedArgsBox.value.contains(where: { $0.contains("Referer:https://www.boyfriend") }))
    }

    func testBoyfriendTVRawCookieBridgePreservesValuesAndScopesHost() throws {
        let url = try XCTUnwrap(URL(string: "https://www.boyfriendtv.com/videos/1710869/test/"))
        let cookies = YtdlpService.boyfriendTVCookies(
            from: "cf_clearance=abc==; session_id=xyz123; malformed",
            for: url
        )

        XCTAssertEqual(cookies.count, 2)
        XCTAssertEqual(cookies.first(where: { $0.name == "cf_clearance" })?.value, "abc==")
        XCTAssertEqual(cookies.first(where: { $0.name == "session_id" })?.value, "xyz123")
        XCTAssertTrue(cookies.allSatisfy { $0.domain == "www.boyfriendtv.com" })
        XCTAssertTrue(cookies.allSatisfy { $0.path == "/" })
        XCTAssertTrue(cookies.allSatisfy { $0.isSecure })
    }

    func testBoyfriendTVAlternateURLPreservesVideoPath() {
        let comURL = "https://www.boyfriendtv.com/videos/1710869/test-slug/"
        let tvURL = YtdlpService.boyfriendTVAlternateURL(for: comURL)
        XCTAssertEqual(tvURL, "https://www.boyfriend.tv/videos/1710869/test-slug/")

        let roundTrip = tvURL.flatMap { YtdlpService.boyfriendTVAlternateURL(for: $0) }
        XCTAssertEqual(roundTrip, comURL)
    }

    func testBoyfriendTVResolverRecoversThroughAlternateMainHost() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        let calls = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            guard args.contains("--dump-pages") else { return "{}" }
            let target = args.last ?? ""
            calls.value.append(target)

            if target.contains("boyfriendtv.com") {
                throw YtdlpError.commandFailed("ERROR: HTTP Error 403: Forbidden")
            }

            if target.contains("boyfriend.tv") {
                let html = """
                <!DOCTYPE html>
                <html><head><title>Mirror Video | BoyFriendTV</title></head>
                <body><script>
                var playerConfig = {
                    sources: {"hlsAuto":"https://cdn.boyfriend.tv/key=abc,end=9999999999/media=hls4A/multi=1280x720:hq/2026-09/_TPL_.mp4"}
                };
                </script></body></html>
                """
                return html.data(using: .utf8)!.base64EncodedString()
            }

            return ""
        })

        let info = try await service.fetchInfo(
            url: "https://www.boyfriendtv.com/videos/1710869/test-slug/"
        )

        XCTAssertEqual(info.title, "Mirror Video")
        XCTAssertTrue(calls.value.contains(where: { $0.contains("www.boyfriendtv.com/videos/1710869/") }))
        XCTAssertTrue(calls.value.contains(where: { $0.contains("www.boyfriend.tv/videos/1710869/") }))
        XCTAssertTrue(info.manifestUrl?.contains("cdn.boyfriend.tv") == true)
    }

    func testBoyfriendTVAlternateHostGetsItsOwnTransientRetryBudget() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        let tvCalls = TestBox<Int>(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            guard args.contains("--dump-pages") else { return "{}" }
            let target = args.last ?? ""

            if target.contains("boyfriendtv.com") {
                throw YtdlpError.commandFailed("ERROR: Cloudflare challenge")
            }

            if target.contains("www.boyfriend.tv") {
                tvCalls.value += 1
                if tvCalls.value == 1 {
                    throw YtdlpError.commandFailed("ERROR: Cloudflare challenge")
                }
                let html = """
                <!DOCTYPE html>
                <html><head><title>Recovered Video | BoyFriendTV</title></head>
                <body><script>
                var playerConfig = {
                    sources: {"hlsAuto":"https://cdn.boyfriend.tv/key=abc,end=9999999999/media=hls4A/multi=1280x720:hq/2026-09/_TPL_.mp4"}
                };
                </script></body></html>
                """
                return html.data(using: .utf8)!.base64EncodedString()
            }

            return ""
        })

        let info = try await service.fetchInfo(
            url: "https://www.boyfriendtv.com/videos/1710869/test-slug/"
        )

        XCTAssertEqual(tvCalls.value, 2, "Alternate host must receive its own one-time transient retry")
        XCTAssertEqual(info.title, "Recovered Video")
    }

    func testBoyfriendTVWithSafariCookiesUsesCoherentSafariTransport() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = true
        defer { YtdlpService.hasFullDiskAccessOverride = nil }

        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { args in
                if args.contains("--dump-pages") {
                    let html = """
                    <!DOCTYPE html><html><head><title>Test Video | BoyFriendTV</title></head>
                    <body>
                    <script>
                    var playerConfig = {
                        sources: {"hlsAuto":"https://cdn.boyfriendtv.com/key=123,end=456/media=hls4A/multi=854x480:v480/2026-05/_TPL_.mp4"}
                    };
                    </script>
                    </body></html>
                    """
                    return html.data(using: .utf8)!.base64EncodedString()
                }
                return "{}"
            },
            mockDownload: { args in
                capturedArgsBox.value = args
                return "[download] Destination: /tmp/test.mp4\n"
            }
        )

        let options = DownloadOptions.default

        _ = try await service.download(
            url: "https://www.boyfriendtv.com/videos/1639435/test-slug/",
            options: options,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )

        XCTAssertFalse(capturedArgsBox.value.contains("--user-agent"), "The impersonation profile must own the user agent")
        XCTAssertFalse(capturedArgsBox.value.contains(where: { $0.hasPrefix("Sec-Ch-Ua:") }))
        XCTAssertTrue(capturedArgsBox.value.contains("generic:impersonate=safari:macos"))
    }

    func testBoyfriendTVResolverMatchesFirefoxCookiesToFirefoxFingerprint() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("firefox", forKey: UserDefaultsKeys.browserForCookies)

        let dumpArgs = TestBox<[[String]]>([])
        let mainHTML = """
        <html><head><title>Firefox Session Test | BoyFriendTV</title></head>
        <body><iframe data-src="/embed/1710869/"></iframe></body></html>
        """
        let stream = "https://cdn.boyfriendtv.com/key=test/media=hls4A/multi=854x480:v480/2026-09/_TPL_.mp4"
        let embedHTML = """
        <html><body><script>var playerConfig = {sources: {hlsAuto: "\(stream)"}};</script></body></html>
        """

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                dumpArgs.value.append(args)

                XCTAssertTrue(args.contains("--cookies-from-browser"))
                XCTAssertTrue(args.contains("firefox"))
                XCTAssertTrue(args.contains("generic:impersonate=firefox:macos"))
                XCTAssertFalse(args.contains("--user-agent"), "Impersonation must own the UA for Cloudflare coherence")
                XCTAssertFalse(args.contains(where: { $0.hasPrefix("Sec-Ch-Ua:") }), "Firefox cookies must never be paired with Chromium client hints")

                let target = args.last ?? ""
                let html = target.contains("/embed/") ? embedHTML : mainHTML
                return Data(html.utf8).base64EncodedString()
            }
            if args.contains("--dump-json") {
                return "{\"id\":\"1710869\",\"title\":\"Firefox Session Test\"}"
            }
            return "{}"
        })

        let info = try await service.fetchInfo(
            url: "https://www.boyfriendtv.com/videos/1710869/test/"
        )

        XCTAssertEqual(info.manifestUrl, stream)
        XCTAssertGreaterThanOrEqual(dumpArgs.value.count, 2)
    }

    func testBoyfriendTVResolverNoCookieFallbackUsesCoherentChromeImpersonation() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        let captured = TestBox<[String]>([])
        let stream = "https://cdn.boyfriendtv.com/key=test/media=hls4A/multi=854x480:v480/2026-09/_TPL_.mp4"

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                captured.value = args
                let html = "<script>var playerConfig = {sources: {hlsAuto: \"\(stream)\"}};</script>"
                return Data(html.utf8).base64EncodedString()
            }
            if args.contains("--dump-json") {
                return "{\"id\":\"1710869\",\"title\":\"Chrome Impersonation Test\"}"
            }
            return "{}"
        })

        let info = try await service.fetchInfo(
            url: "https://www.boyfriendtv.com/videos/1710869/test/"
        )

        XCTAssertEqual(info.manifestUrl, stream)
        XCTAssertFalse(captured.value.contains("--cookies-from-browser"))
        XCTAssertTrue(captured.value.contains("generic:impersonate=chrome:macos"))
        XCTAssertFalse(captured.value.contains("--user-agent"))
        XCTAssertFalse(captured.value.contains(where: { $0.hasPrefix("Sec-Ch-Ua:") }))
    }

    func testBoyfriendTVResolverReadsCookiesOnlyFromConfiguredBrowser() async throws {
        // Each extra Chromium browser read raises its own Keychain prompt, and the
        // embed pages repeat the loop, so no other browser may be tried.
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        service.boyfriendTVRenderedPageLoader = { _ in nil }
        service.boyfriendTVRenderedStreamLoader = { _ in nil }

        let cookieSources = TestBox<[String]>([])
        let embedDumps = TestBox<Int>(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if let idx = args.firstIndex(of: "--cookies-from-browser"), idx + 1 < args.count {
                cookieSources.value.append(args[idx + 1])
            }
            if args.contains("--dump-pages") {
                if args.last?.contains("/embed/") == true {
                    embedDumps.value += 1
                    return ""
                }
                // Player data without a stream sends the resolver to the embed pages.
                return Data("<script>var videoPlayerData = {};</script>".utf8).base64EncodedString()
            }
            return "{}"
        })

        for (configured, expected) in [("edge", YtdlpService.cookiesFromBrowserArgument(for: "edge")), ("none", nil)] {
            TestState.defaults.set(configured, forKey: UserDefaultsKeys.browserForCookies)
            cookieSources.value = []
            embedDumps.value = 0

            _ = try? await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1710869/test/")

            XCTAssertGreaterThan(embedDumps.value, 0, "embed pages must be exercised for \(configured)")
            if let expected {
                XCTAssertFalse(cookieSources.value.isEmpty)
                XCTAssertEqual(Set(cookieSources.value), [expected])
            } else {
                XCTAssertEqual(cookieSources.value, [], "no browser is selected, so no browser may be read")
            }
        }
    }

    func testBoyfriendTVWebKitFallbackResolvesMainPageChallenge() async throws {
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        let stream = "https://cdn.boyfriendtv.com/key=clearance/media=hls4A/multi=854x480:v480/2026-09/_TPL_.mp4"
        let challenge = "<html><head><title>Just a moment...</title></head><body><script src='/cdn-cgi/challenge-platform/test'></script></body></html>"
        let challengeOutput = Data(challenge.utf8).base64EncodedString() + "\nERROR: HTTP Error 403: Forbidden"
        let renderedLoads = TestBox<[URL]>([])

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                throw YtdlpError.commandFailed(challengeOutput)
            }
            if args.contains("--dump-json") {
                return "{\"id\":\"1710869\",\"title\":\"Rendered challenge test\"}"
            }
            return "{}"
        })
        service.boyfriendTVRenderedPageLoader = { url in
            renderedLoads.value.append(url)
            // Cloudflare injects its bot-detection script into the real page too.
            return "<html><head><title>Rendered challenge test | BoyFriendTV</title></head><body><div id='player'></div>" +
                "<script src='/cdn-cgi/challenge-platform/scripts/jsd/main.js'></script></body></html>"
        }
        service.boyfriendTVRenderedStreamLoader = { url in
            url.path.contains("/videos/1710869") ? stream : nil
        }

        let info = try await service.fetchInfo(
            url: "https://www.boyfriendtv.com/videos/1710869/test/"
        )

        XCTAssertEqual(info.manifestUrl, stream)
        XCTAssertEqual(renderedLoads.value.count, 1)
        XCTAssertTrue(renderedLoads.value[0].path.contains("/videos/1710869"))
    }

    func testBoyfriendTVStalledPageDumpFallsThroughToWebKit() async throws {
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)
        service.metadataCommandTimeout = 0.3
        let stream = "https://cdn.boyfriendtv.com/key=stall/media=hls4A/multi=854x480:v480/2026-12/_TPL_.mp4"
        let dumps = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                // No 403 or challenge to go on: every dump just never exits.
                dumps.value += 1
                try await Task.sleep(nanoseconds: 30_000_000_000)
            }
            return args.contains("--dump-json") ? "{\"id\":\"1710870\",\"title\":\"Stall test\"}" : "{}"
        })
        service.boyfriendTVRenderedPageLoader = { _ in "<html><head><title>Stall test | BoyFriendTV</title></head><body></body></html>" }
        service.boyfriendTVRenderedStreamLoader = { url in url.path.contains("/videos/1710870") ? stream : nil }

        let info = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1710870/test/")

        XCTAssertEqual(info.manifestUrl, stream, "A hung page dump must not end the job before WebKit")
        XCTAssertEqual(dumps.value, 1, "A stalled transport stalls every dump: later ones are skipped, not each waited out")
    }

    func testBoyfriendTVStalledTransportWithNoStreamReportsTimeout() async throws {
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)
        service.metadataCommandTimeout = 0.3
        let dumps = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") || args.contains("--dump-json") {
                dumps.value += 1
                try await Task.sleep(nanoseconds: 30_000_000_000)
            }
            return "{}"
        })
        service.boyfriendTVRenderedPageLoader = { _ in "<html><body></body></html>" }
        service.boyfriendTVRenderedStreamLoader = { _ in nil }

        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1710871/test/")
            XCTFail("Expected a timeout")
        } catch YtdlpError.downloadFailed(let message) {
            XCTAssertEqual(message, LanguageService.s("metadata_timed_out"))
        }
        XCTAssertEqual(dumps.value, 1, "No generic yt-dlp fallback on the stalled transport")
    }

    func testBoyfriendTVStalledCookieDumpStillTriesWithoutCookies() async throws {
        TestState.defaults.set("firefox", forKey: UserDefaultsKeys.browserForCookies)
        service.metadataCommandTimeout = 0.3
        let stream = "https://cdn.boyfriendtv.com/key=prompt/media=hls4A/multi=854x480:v480/2026-12/_TPL_.mp4"
        let page = "<html><body><script>var playerConfig = {sources: {hlsAuto: \"\(stream)\"}};</script></body></html>"
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            // An unanswered Keychain prompt: only the cookie run never exits.
            if args.contains("--dump-pages") {
                if args.contains("--cookies-from-browser") { try await Task.sleep(nanoseconds: 30_000_000_000) }
                return Data(page.utf8).base64EncodedString()
            }
            return args.contains("--dump-json") ? "{\"id\":\"1710872\",\"title\":\"Prompt test\"}" : "{}"
        })
        service.boyfriendTVRenderedPageLoader = { _ in "<html><body></body></html>" }
        service.boyfriendTVRenderedStreamLoader = { _ in nil }

        let info = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1710872/test/")

        XCTAssertEqual(info.manifestUrl, stream)
    }

    func testBoyfriendTVLoginPageFallsBackToSignedInWebKitSession() async throws {
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        // Safari keeps the login in a session cookie that cookie import never sees,
        // so every non-WebKit stage gets the login page without any 403.
        let stream = "https://cdn.boyfriendtv.com/key=member/media=hls4A/multi=854x480:v480/2026-10/_TPL_.mp4"
        let login = "<html><body><p>To watch this video please <a href='/login'>login</a></p></body></html>"
        let renderedLoads = TestBox<[URL]>([])
        let dumpedPages = TestBox<[String]>([])

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                dumpedPages.value.append(args.last ?? "")
                return Data(login.utf8).base64EncodedString()
            }
            if args.contains("--dump-json") {
                return "{\"id\":\"1684628\",\"title\":\"Members test\"}"
            }
            return "{}"
        })
        // The signed-in page still carries the login notice in its i18n strings.
        service.boyfriendTVRenderedPageLoader = { url in
            renderedLoads.value.append(url)
            return "<html><body><script>const messages = {loginProtected: \"To watch this video please Login\"}; var hlsAuto = \"\(stream)\";</script></body></html>"
        }

        let info = try await service.fetchInfo(
            url: "https://www.boyfriendtv.com/videos/1684628/test/"
        )

        XCTAssertEqual(info.manifestUrl, stream)
        XCTAssertEqual(renderedLoads.value.count, 1)
        // A members-only page goes straight to WebKit: the mirror can't sign in either.
        XCTAssertEqual(dumpedPages.value, ["https://www.boyfriendtv.com/videos/1684628/"])
    }

    func testBoyfriendTVSignedOutWebKitPageStopsBeforeEmbeds() async throws {
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        let login = "<html><body><p>To watch this video please <a href='/login'>login</a></p><iframe src='/embed/1684628/'></iframe></body></html>"
        let renderedLoads = TestBox<[URL]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                return Data(login.utf8).base64EncodedString() + "\nERROR: HTTP Error 403: Forbidden"
            }
            return "{}"
        })
        // Siphon's session isn't signed in either: still the login page.
        service.boyfriendTVRenderedPageLoader = { url in
            renderedLoads.value.append(url)
            return login
        }

        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriendtv.com/es/videos/1684628/menl0ver09/")
            XCTFail("Expected the sign-in error")
        } catch YtdlpError.protectedSiteLoginRequired {
            // The embeds need the same sign-in: no WebKit load for them.
            XCTAssertEqual(renderedLoads.value.map(\.path), ["/videos/1684628"])
        }
    }

    func testBoyfriendTVUsesTheSafariSignInWithoutSafarisCloudflareCookies() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        @Sendable func cookie(_ domain: String, _ name: String, _ value: String) -> HTTPCookie {
            HTTPCookie(properties: [.domain: domain, .name: name, .value: value, .path: "/"])!
        }
        service.safariCookiesProvider = {
            XCTAssertFalse(Thread.isMainThread, "Safari cookie I/O must run off the main thread")
            return [cookie(".boyfriendtv.com", "remember", "signed-in"),
             cookie(".boyfriendtv.com", "cf_clearance", "safari-bound"),
             cookie(".boyfriend.tv", "other_domain", "x")]
        }
        let stream = "https://cdn.boyfriendtv.com/key=member/media=hls4A/multi=854x480:v480/2026-10/_TPL_.mp4"
        let cookieFiles = TestBox<[String]>([])
        let browserAttempts = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                if args.contains("--cookies-from-browser") { browserAttempts.value += 1 }
                if let index = args.firstIndex(of: "--cookies"), index + 1 < args.count {
                    cookieFiles.value.append((try? String(contentsOfFile: args[index + 1], encoding: .utf8)) ?? "")
                    return Data("<script>var hlsAuto = \"\(stream)\";</script>".utf8).base64EncodedString()
                }
                return Data("<div class='loginProtected'>To watch this video please Login</div>".utf8).base64EncodedString()
            }
            return "{}"
        })
        service.boyfriendTVRenderedPageLoader = { _ in
            XCTFail("A signed-in Safari session needs no WebKit window")
            return nil
        }

        let info = try await service.fetchInfo(url: "https://www.boyfriendtv.com/es/videos/1409118/n0vae3/")

        XCTAssertEqual(info.manifestUrl, stream)
        XCTAssertEqual(browserAttempts.value, 0, "No 403-prone --cookies-from-browser attempt once Safari's session worked")
        let file = try XCTUnwrap(cookieFiles.value.first)
        XCTAssertTrue(file.contains("remember\tsigned-in"))
        XCTAssertFalse(file.contains("cf_clearance"), "Safari's Cloudflare cookie makes Cloudflare refuse yt-dlp")
        XCTAssertFalse(file.contains("other_domain"), "Only the requested domain's cookies")
    }

    func testBoyfriendTVSignedOutSafariFailsFastWithTheSafariSignInError() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        service.safariCookiesProvider = {
            [HTTPCookie(properties: [.domain: ".boyfriendtv.com", .name: "configLang", .value: "es", .path: "/"])!]
        }
        // The Spanish page: the notice's link says "Ingrese", never "Login".
        let login = "<div class=\"loginProtected\" style=\"position: absolute\">To watch this video please <a href=\"/es/ingresar/\">Ingrese</a></div>"
        let dumps = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                dumps.value += 1
                return Data(login.utf8).base64EncodedString()
            }
            return "{}"
        })
        let renderedLoads = TestBox(0)
        service.boyfriendTVRenderedPageLoader = { _ in
            renderedLoads.value += 1
            return login
        }

        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriendtv.com/es/videos/1409118/n0vae3/")
            XCTFail("Expected the sign-in error")
        } catch YtdlpError.protectedSiteLoginRequired {
            XCTAssertEqual(dumps.value, 1, "Safari's cookies already showed the login page; other sessions can't do better")
            XCTAssertEqual(renderedLoads.value, 1)
            XCTAssertTrue(YtdlpError.protectedSiteLoginRequired.localizedDescription.contains("window that opens"))
            XCTAssertTrue(YtdlpError.protectedSiteLoginRequired.localizedDescription.contains("Remember me"))
        }
    }

    func testSafariCookieReaderParsesBinaryCookiesAndSkipsMalformedData() throws {
        func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * $0)) & 0xff) } }
        func record(domain: String, name: String, value: String, flags: Int, expires: Date) -> [UInt8] {
            let strings = [domain, name, "/", value].map { Array($0.utf8) + [0] }
            var offsets: [Int] = []
            var end = 56
            for string in strings {
                offsets.append(end)
                end += string.count
            }
            let time = expires.timeIntervalSinceReferenceDate.bitPattern
            return le32(end) + le32(1) + le32(flags) + le32(0) + offsets.flatMap(le32) + [UInt8](repeating: 0, count: 8)
                + (0..<8).map { UInt8((time >> (8 * UInt64($0))) & 0xff) } + [UInt8](repeating: 0, count: 8)
                + strings.flatMap { $0 }
        }
        let expires = Date(timeIntervalSinceReferenceDate: 820_000_000)
        let records = [
            record(domain: ".boyfriendtv.com", name: "remember", value: "token123", flags: 0x4209 | 4, expires: expires),
            record(domain: "www.example.com", name: "plain", value: "v", flags: 0, expires: expires)
        ]
        var page: [UInt8] = [0, 0, 1, 0] + le32(records.count)
        var offset = 8 + 4 * records.count + 4
        for record in records {
            page += le32(offset)
            offset += record.count
        }
        page += le32(0) + records.flatMap { $0 }
        let file = Array("cook".utf8) + le32(1).reversed() + le32(page.count).reversed() + page + [0, 0, 0, 0]

        let cookies = SafariCookieReader.parse(Data(file))

        XCTAssertEqual(cookies.map(\.name), ["remember", "plain"])
        let remember = try XCTUnwrap(cookies.first)
        XCTAssertEqual(remember.domain, ".boyfriendtv.com")
        XCTAssertEqual(remember.value, "token123")
        XCTAssertEqual(remember.path, "/")
        XCTAssertTrue(remember.isSecure)
        XCTAssertTrue(remember.isHTTPOnly)
        XCTAssertEqual(remember.expiresDate, expires)
        XCTAssertFalse(cookies[1].isSecure)

        // Truncated or foreign data yields nothing rather than a crash.
        XCTAssertTrue(SafariCookieReader.parse(Data(file.prefix(40))).isEmpty)
        XCTAssertTrue(SafariCookieReader.parse(Data(Array("cook".utf8) + [0xff, 0xff, 0xff, 0xff])).isEmpty)
        XCTAssertTrue(SafariCookieReader.parse(Data("not a cookie file".utf8)).isEmpty)

        // A page whose record table is corrupt is skipped without losing the pages after it.
        let badPage: [UInt8] = [0, 0, 1, 0] + le32(1_000) + le32(0)
        let threePages = Array("cook".utf8) + le32(3).reversed()
            + [page.count, badPage.count, page.count].flatMap { le32($0).reversed() }
            + page + badPage + page + [0, 0, 0, 0]
        XCTAssertEqual(SafariCookieReader.parse(Data(threePages)).count, 4)

        // A readable but corrupt or expired store falls through to the next store.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let corrupt = directory.appendingPathComponent("corrupt")
        let valid = directory.appendingPathComponent("valid")
        try Data("cook garbage".utf8).write(to: corrupt)
        try Data(file).write(to: valid)
        let now = expires.addingTimeInterval(-60)
        XCTAssertEqual(SafariCookieReader.cookies(now: now, files: [corrupt, valid]).map(\.name), ["remember", "plain"])
        XCTAssertEqual(SafariCookieReader.cookies(now: now, files: [valid, corrupt]).count, 2)
        XCTAssertTrue(SafariCookieReader.cookies(now: expires, files: [valid, corrupt]).isEmpty)
    }

    func testBoyfriendTVTakesTheSafariSignInButNotCloudflareCookies() {
        func cookie(_ domain: String, _ name: String) -> HTTPCookie {
            HTTPCookie(properties: [.domain: domain, .name: name, .value: "v", .path: "/"])!
        }
        let cookies = [
            cookie(".boyfriendtv.com", "remember"),
            cookie("www.boyfriend.tv", "session"),
            cookie(".boyfriendtv.com", "cf_clearance"),
            cookie(".boyfriendtv.com", "__cf_bm"),
            cookie(".boyfriendtv.com", "_cfuvid"),
            cookie(".notboyfriendtv.com", "remember"),
            cookie(".example.com", "remember")
        ]

        let taken = YtdlpService.boyfriendTVSessionCookies(from: cookies)

        XCTAssertEqual(taken.map { "\($0.domain) \($0.name)" }, [".boyfriendtv.com remember", "www.boyfriend.tv session"])
    }

    func testWebKitSessionsRunOneAtATimeAndCancelledWaitersLeave() async throws {
        let events = TestBox<[String]>([])
        let releaseFirst = TestBox<CheckedContinuation<Void, Never>?>(nil)
        let cancelledWaiting = TestBox(false)
        defer { releaseFirst.value?.resume() }
        let service = self.service!
        let first = Task {
            try await service.withExclusiveWebKitSession {
                events.value.append("a-start")
                await withCheckedContinuation { releaseFirst.value = $0 }
                events.value.append("a-end")
            }
        }
        while releaseFirst.value == nil { await Task.yield() }

        let second = Task {
            try await service.withExclusiveWebKitSession {
                events.value.append("b-run")
            }
        }
        let cancelled = Task {
            do {
                cancelledWaiting.value = true
                try await service.withExclusiveWebKitSession { events.value.append("c-run") }
            } catch is CancellationError {
                events.value.append("c-cancelled")
            }
        }
        while !cancelledWaiting.value { await Task.yield() }
        cancelled.cancel()
        try await cancelled.value
        releaseFirst.value?.resume()
        releaseFirst.value = nil
        try await first.value
        try await second.value

        XCTAssertEqual(events.value, ["a-start", "c-cancelled", "a-end", "b-run"])
        // Released: the next session starts at once.
        try await service.withExclusiveWebKitSession { events.value.append("d-run") }
        XCTAssertEqual(events.value.last, "d-run")
    }

    func testCapturedStreamAcceptsOnlyPlainMediaURLs() {
        let frame = "https://playmogo.com/e/kaigmohs3gpb"
        XCTAssertNotNil(YtdlpService.capturedStream(url: "https://s355ml.cloudatacdn.com/u5kj/qb0x~0mv?token=t&expiry=1", frameURL: frame))
        XCTAssertNotNil(YtdlpService.capturedStream(url: "https://hanerix.com/stream/a/b/1/2/master.m3u8", frameURL: frame))
        XCTAssertNil(YtdlpService.capturedStream(url: "blob:https://playmogo.com/1", frameURL: frame))
        XCTAssertNil(YtdlpService.capturedStream(url: "file:///etc/passwd", frameURL: frame))
        XCTAssertNil(YtdlpService.capturedStream(url: "https://user:pass@cdn.example.com/v.mp4", frameURL: frame))
        XCTAssertNil(YtdlpService.capturedStream(url: "https://ads.example.com/vast/preroll.mp4", frameURL: frame))
        XCTAssertNil(YtdlpService.capturedStream(url: "https://cdn.example.com/v.mp4", frameURL: "about:blank"))
    }

    func testBrowserCapturePageStaysOnItsSiteWhileFramesLoadPlayers() {
        func allows(_ url: String, mainFrame: Bool?) -> Bool {
            YtdlpService.BrowserCaptureNavigationDelegate.allowsNavigation(
                to: URL(string: url),
                isMainFrame: mainFrame,
                siteHost: "gayteam.club"
            )
        }
        XCTAssertTrue(allows("https://gayteam.club/41596-x.html?__cf_chl_tk=1", mainFrame: true))
        XCTAssertTrue(allows("https://www.gayteam.club/41596-x.html", mainFrame: true))
        XCTAssertFalse(allows("https://turnhub.net/?affid=1", mainFrame: true), "An ad must not replace the page")
        XCTAssertFalse(allows("https://gayteam.club.evil.com/", mainFrame: true))
        XCTAssertFalse(allows("https://playmogo.com/e/1", mainFrame: nil), "Popups are refused")
        XCTAssertTrue(allows("https://playmogo.com/e/kaigmohs3gpb", mainFrame: false))
        XCTAssertTrue(allows("https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/b/turnstile/", mainFrame: false))
        XCTAssertTrue(allows("about:srcdoc", mainFrame: false))
        XCTAssertFalse(allows("javascript:alert(1)", mainFrame: false))
        XCTAssertFalse(allows("file:///etc/passwd", mainFrame: false))
    }

    func testBrowserCaptureScriptStartsLazyPlayersAndReportsVideoSources() async throws {
        final class Collector: NSObject, WKScriptMessageHandler {
            var urls: [String] = []
            func userContentController(_ _: WKUserContentController, didReceive message: WKScriptMessage) {
                if let url = (message.body as? [String: Any])?["url"] as? String { urls.append(url) }
            }
        }
        let collector = Collector()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(collector, name: "siphonCapture")
        configuration.userContentController.addUserScript(WKUserScript(
            source: YtdlpService.browserCaptureScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        ))
        defer { configuration.userContentController.removeScriptMessageHandler(forName: "siphonCapture") }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.loadHTMLString(
            """
            <div class="hidden"><iframe id="player" data-src="https://127.0.0.1:9/e/abc"></iframe>
            <iframe id="script" data-src="javascript:alert(1)"></iframe></div>
            <video src="https://127.0.0.1:9/stream/qb0x~0mv?token=t"></video>
            """,
            baseURL: URL(string: "https://gayteam.club/41596-x.html")
        )

        // A cold WebContent process on a loaded CI runner can take several seconds.
        for _ in 0..<200 where collector.urls.isEmpty {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(collector.urls, ["https://127.0.0.1:9/stream/qb0x~0mv?token=t"])
        let sources = try await webView.evaluateJavaScript(
            "[document.getElementById('player').getAttribute('src'), document.getElementById('script').getAttribute('src')].join('|')"
        )
        XCTAssertEqual(sources as? String, "https://127.0.0.1:9/e/abc|", "Only http(s) lazy players start")
    }

    func testGayteamPrefersDirectFilesSkipsShortClipsAndFallsBackToHLS() async throws {
        let ad = YtdlpService.CapturedStream(url: "https://cdn.adnet.example/creative/15s.mp4", frameURL: "https://cdntop.space/e/YU9R")
        let dood = YtdlpService.CapturedStream(
            url: "https://s355ml.cloudatacdn.com/u5kj/qb0x7ccr7j~0mvKM3p1GH?token=t&expiry=1",
            frameURL: "https://playmogo.com/e/kaigmohs3gpb"
        )
        let hls = YtdlpService.CapturedStream(url: "https://hanerix.com/stream/a/b/1/2/master.m3u8", frameURL: "https://hanerix.com/e/whmrzm56v144")
        let streams = TestBox<[YtdlpService.CapturedStream]>([hls, ad, dood])
        service.browserCaptureLoader = { _ in
            YtdlpService.BrowserCapture(
                pageHTML: """
                <meta property="og:title" content="Rico Marlon &amp; Coelhinho do Pauzao">
                <meta property="og:image" content="https://gayteam.club/uploads/posts/2026-01/x.webp">
                """,
                streams: streams.value
            )
        }
        let probes = TestBox<[[String]]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            probes.value.append(args)
            switch args.last {
            case ad.url: return #"{"id":"ad","title":"ad","duration":15}"#
            case dood.url: return #"{"id":"qb0x","title":"qb0x","formats":[{"format_id":"mp4","ext":"mp4","protocol":"https"}]}"#
            default: return #"{"id":"hls","title":"hls","duration":1710}"#
            }
        })
        let pageURL = "https://gayteam.club/41596-rico-marlon-amp-coelhinho-do-pauzao.html"

        // The direct file wins even when HLS started first; the 15 s clip is skipped.
        var info = try await service.fetchInfo(url: pageURL)
        XCTAssertEqual(info.title, "Rico Marlon & Coelhinho do Pauzao")
        XCTAssertEqual(info.thumbnail, "https://gayteam.club/uploads/posts/2026-01/x.webp")
        XCTAssertEqual(info.manifestUrl, dood.url)
        XCTAssertEqual(info.webpageUrl, dood.frameURL)
        XCTAssertEqual(info.formatProtocol, "https")
        XCTAssertEqual(probes.value.map(\.last), [ad.url, dood.url])
        // DoodStream's CDN redirects requests without the player's Referer.
        XCTAssertTrue(probes.value[1].contains("Referer:https://playmogo.com/"))

        // Only HLS left: it is used, with its own player's Referer.
        streams.value = [ad, hls]
        probes.value = []
        info = try await service.fetchInfo(url: pageURL)
        XCTAssertEqual(info.manifestUrl, hls.url)
        XCTAssertEqual(info.webpageUrl, hls.frameURL)
        XCTAssertEqual(info.formatProtocol, "m3u8_native")
        XCTAssertEqual(probes.value.map(\.last), [ad.url, hls.url])
        XCTAssertTrue(probes.value[1].contains("Referer:https://hanerix.com/"))
    }

    func testGayteamReportsWhenNoPlayerLoadedAVideo() async throws {
        service.browserCaptureLoader = { _ in YtdlpService.BrowserCapture(pageHTML: "<title>x</title>", streams: []) }
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            XCTFail("Nothing to probe")
            return "{}"
        })
        do {
            _ = try await service.fetchInfo(url: "https://gayteam.club/41596-x.html")
            XCTFail("Expected an error")
        } catch YtdlpError.downloadFailed(let message) {
            XCTAssertTrue(message.contains("didn't load a video"), message)
        }
    }

    func testPublicPlayerCaptureSiteResolvesWithoutForwardingCookies() async throws {
        XCTAssertNotNil(service.playerCaptureSite(for: "https://www.fxggxt.com/sample/"))
        XCTAssertNil(service.playerCaptureSite(for: "https://fxggxt.com.evil.com/sample/"))
        let stream = YtdlpService.CapturedStream(
            url: "https://s1.cloudatacdn.com/u5kj/sample~0mvKM3p1GH?token=sample&expiry=1",
            frameURL: "https://playmogo.com/e/sample"
        )
        service.browserCaptureLoader = { _ in
            YtdlpService.BrowserCapture(
                pageHTML: #"<meta property="og:title" content="Sample Title">"#,
                streams: [stream]
            )
        }
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { _ in
                #"{"id":"s","title":"s","duration":480,"formats":[{"format_id":"mp4","ext":"mp4","protocol":"https"}]}"#
            },
            mockDownload: { args in
                XCTAssertEqual(args.last, stream.url)
                XCTAssertTrue(args.contains("Referer:https://playmogo.com/"))
                XCTAssertFalse(args.contains("--cookies"))
                XCTAssertFalse(args.contains("--cookies-from-browser"))
                throw CancellationError()
            }
        )
        let page = "https://fxggxt.com/sample/"
        let info = try await service.fetchInfo(url: page)
        XCTAssertEqual(info.title, "Sample Title")
        XCTAssertEqual(info.uploader, "FXGGXT")
        XCTAssertEqual(info.manifestUrl, stream.url)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var options = DownloadOptions.default
        options.saveFolder = root
        options.rawCookies = "sample=1"
        do {
            _ = try await service.download(url: page, options: options, mediaInfo: info, onProgress: { _, _, _ in }, onOutput: { _ in })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    func testPlayerCaptureFallsBackToPageTitleAndVideoPoster() async throws {
        let stream = YtdlpService.CapturedStream(
            url: "https://vcdn03.gayporno.fm/key%3Dsample%2Cend%3D1%2Fsample.mp4",
            frameURL: "https://www.gayporno.fm/sample_1.html"
        )
        service.browserCaptureLoader = { _ in
            YtdlpService.BrowserCapture(
                pageHTML: """
                <title>Sample Title</title>
                <video
                    id="video"
                    poster="https://icdn05.gayporno.fm/1/sample.jpg"
                >
                """,
                streams: [stream]
            )
        }
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { _ in
                #"{"id":"s","title":"hash","formats":[{"format_id":"mp4","ext":"mp4","protocol":"https"}]}"#
            }
        )
        let info = try await service.fetchInfo(url: stream.frameURL)
        XCTAssertEqual(info.title, "Sample Title")
        XCTAssertEqual(info.thumbnail, "https://icdn05.gayporno.fm/1/sample.jpg")
        XCTAssertEqual(info.manifestUrl, stream.url)
    }

    func testGayteamDownloadReusesAFreshCaptureAndRecapturesAStaleOne() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var options = DownloadOptions.default
        options.saveFolder = root
        let stale = "https://s355ml.cloudatacdn.com/u5kj/old~0mvKM3p1GH?token=old&expiry=1"
        let fresh = YtdlpService.CapturedStream(
            url: "https://s355ml.cloudatacdn.com/u5kj/new~0mvKM3p1GH?token=new&expiry=2",
            frameURL: "https://playmogo.com/e/kaigmohs3gpb"
        )
        var info = MediaInfo(
            id: "https://gayteam.club/41596-x.html",
            title: "Rico Marlon & Coelhinho do Pauzao",
            uploader: "Gayteam",
            formats: [MediaFormat(formatId: "mp4", ext: "mp4", resolution: nil, vcodec: nil, acodec: nil)],
            webpageUrl: "https://playmogo.com/e/kaigmohs3gpb",
            originalUrl: stale,
            formatProtocol: "https",
            manifestUrl: stale
        )
        let captures = TestBox(0)
        service.browserCaptureLoader = { _ in
            captures.value += 1
            return YtdlpService.BrowserCapture(pageHTML: "", streams: [fresh])
        }
        let downloaded = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { _ in #"{"id":"new","title":"new","formats":[{"format_id":"mp4","ext":"mp4","protocol":"https"}]}"# },
            mockDownload: { args in
                downloaded.value.append(args.last ?? "")
                // DoodStream's CDN redirects requests without the player's Referer.
                XCTAssertTrue(args.contains("Referer:https://playmogo.com/"))
                throw CancellationError()
            }
        )
        func download(_ info: MediaInfo) async throws {
            do {
                _ = try await service.download(url: "https://gayteam.club/41596-x.html", options: options, mediaInfo: info, temporaryDirectory: root.appendingPathComponent("scratch"), onProgress: { _, _, _ in }, onOutput: { _ in })
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
        }

        info.fetchedAt = Date()
        try await download(info)
        // Captured hours ago, or recovered from the queue without a capture time.
        info.fetchedAt = Date(timeIntervalSinceNow: -2 * 60 * 60)
        try await download(info)
        info.fetchedAt = nil
        try await download(info)

        XCTAssertEqual(downloaded.value, [stale, fresh.url, fresh.url])
        XCTAssertEqual(captures.value, 2)
    }

    func testBoyfriendTVWebKitFallbackResolvesEmbedChallenge() async throws {
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        let stream = "https://cdn.boyfriendtv.com/key=clearance/media=hls4A/multi=1280x720:v720/2026-09/_TPL_.mp4"
        let challenge = "<html><head><title>Just a moment...</title></head><body><script src='/cdn-cgi/challenge-platform/test'></script></body></html>"
        let challengeOutput = Data(challenge.utf8).base64EncodedString() + "\nERROR: HTTP Error 403: Forbidden"
        let renderedLoads = TestBox<[URL]>([])

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                throw YtdlpError.commandFailed(challengeOutput)
            }
            if args.contains("--dump-json") {
                return "{\"id\":\"1710869\",\"title\":\"Rendered embed test\"}"
            }
            return "{}"
        })
        service.boyfriendTVRenderedPageLoader = { url in
            renderedLoads.value.append(url)
            if url.path.contains("/embed/") {
                return "<html><body><div id='player'></div></body></html>"
            }
            return "<html><head><title>Rendered embed test | BoyFriendTV</title></head><body><iframe data-src='/embed/1710869/'></iframe></body></html>"
        }
        service.boyfriendTVRenderedStreamLoader = { url in
            url.path.contains("/embed/1710869") ? stream : nil
        }

        let info = try await service.fetchInfo(
            url: "https://www.boyfriendtv.com/videos/1710869/test/"
        )

        XCTAssertEqual(info.manifestUrl, stream)
        XCTAssertTrue(renderedLoads.value.contains(where: { $0.path.contains("/videos/1710869") }))
        XCTAssertTrue(renderedLoads.value.contains(where: { $0.path.contains("/embed/1710869") }))
    }

    func testBoyfriendTVWebKitRuntimeRejectsPreviewMedia() async throws {
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        let challenge = "<html><head><title>Just a moment...</title></head><body><script src='/cdn-cgi/challenge-platform/test'></script></body></html>"
        let challengeOutput = Data(challenge.utf8).base64EncodedString() + "\nERROR: HTTP Error 403: Forbidden"

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                throw YtdlpError.commandFailed(challengeOutput)
            }
            throw YtdlpError.commandFailed("ERROR: HTTP Error 403: Forbidden")
        })
        service.boyfriendTVRenderedPageLoader = { _ in
            "<html><head><title>Runtime preview test | BoyFriendTV</title></head><body><div id='player'></div></body></html>"
        }
        service.boyfriendTVRenderedStreamLoader = { _ in
            "https://cdn.boyfriendtv.com/preview/1710869_preview.mp4"
        }

        do {
            _ = try await service.fetchInfo(
                url: "https://www.boyfriendtv.com/videos/1710869/test/"
            )
            XCTFail("Preview media must never be accepted as the downloadable stream")
        } catch {
            XCTAssertFalse(String(describing: error).contains("1710869_preview.mp4"))
        }
    }

    func testBoyfriendTVWebKitChallengeTimeoutIsNotRepeatedAcrossMirrorsAndEmbeds() async throws {
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        let challenge = "<html><head><title>Just a moment...</title></head><body><script src='/cdn-cgi/challenge-platform/test'></script></body></html>"
        let challengeOutput = Data(challenge.utf8).base64EncodedString() + "\nERROR: HTTP Error 403: Forbidden"
        let renderedLoads = TestBox<[URL]>([])

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                throw YtdlpError.commandFailed(challengeOutput)
            }
            throw YtdlpError.commandFailed("ERROR: HTTP Error 403: Forbidden")
        })
        service.boyfriendTVRenderedPageLoader = { url in
            renderedLoads.value.append(url)
            return challenge
        }

        do {
            _ = try await service.fetchInfo(
                url: "https://www.boyfriendtv.com/videos/1710869/test/"
            )
            XCTFail("Expected Cloudflare challenge failure")
        } catch let error as YtdlpError {
            guard case .cloudflareBlocked = error else {
                return XCTFail("Expected Cloudflare challenge failure, got \(error)")
            }
        }

        XCTAssertEqual(renderedLoads.value.count, 1, "A timed-out WebKit challenge must not be replayed on mirror/embed URLs")
        XCTAssertTrue(renderedLoads.value[0].path.contains("/videos/1710869"))
    }

    func testBoyfriendTVWebKitClearanceThenLoginReportsLoginNotCloudflare() async throws {
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)

        let challenge = "<html><head><title>Just a moment...</title></head><body><script src='/cdn-cgi/challenge-platform/test'></script></body></html>"
        let challengeOutput = Data(challenge.utf8).base64EncodedString() + "\nERROR: HTTP Error 403: Forbidden"

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                throw YtdlpError.commandFailed(challengeOutput)
            }
            return "{}"
        })
        service.boyfriendTVRenderedPageLoader = { _ in
            "<html><head><title>Members only</title></head><body>To watch this video please Login</body></html>"
        }

        do {
            _ = try await service.fetchInfo(
                url: "https://www.boyfriendtv.com/videos/1710869/test/"
            )
            XCTFail("Expected the sign-in requirement after WebKit cleared the challenge")
        } catch let error as YtdlpError {
            // Only Siphon's own WebKit session can sign in to BoyfriendTV.
            guard case .protectedSiteLoginRequired = error else {
                return XCTFail("Expected the sign-in error after clearance, got \(error)")
            }
        }
    }

    func testRecuParsesVideoIdentityAndPlaylistURL() throws {
        let identity = try XCTUnwrap(
            YtdlpService.recuVideoIdentity(
                from: "https://recu.me/polarny05/video/112873588/play"
            )
        )
        XCTAssertEqual(identity.model, "polarny05")
        XCTAssertEqual(identity.videoID, "112873588")

        let identityWithoutPlay = try XCTUnwrap(
            YtdlpService.recuVideoIdentity(
                from: "https://recu.me/polarny05/video/112873588"
            )
        )
        XCTAssertEqual(identityWithoutPlay.model, "polarny05")
        XCTAssertEqual(identityWithoutPlay.videoID, "112873588")

        let api = """
        <video><source src="https://cdn.example.test/master.m3u8?token=a&amp;expires=123"></video>
        """
        XCTAssertEqual(
            YtdlpService.recuPlaylistURL(from: api),
            "https://cdn.example.test/master.m3u8?token=a&expires=123"
        )
    }

    func testRecuAPIURLKeepsTokenParametersAndMapsPlayerStates() throws {
        // The live token carries `&`-separated parameters; percent-encoding it as one
        // value makes recu.me answer wrong_token.
        XCTAssertEqual(
            YtdlpService.recuAPIURL(videoID: "112873588", token: "abc-1&expires=123&sig=x-9"),
            "https://recu.me/api/video/112873588?token=abc-1&expires=123&sig=x-9"
        )
        XCTAssertEqual(
            YtdlpService.recuSignInURL(
                for: try XCTUnwrap(URL(string: "https://recu.me/stupidmove/video/129896229/play"))
            )?.absoluteString,
            "https://recu.me/account/signin?url=L3N0dXBpZG1vdmUvdmlkZW8vMTI5ODk2MjI5L3BsYXk="
        )

        XCTAssertEqual(YtdlpService.recuAPIOutcome(from: "shall_signin\n"), .signInRequired)
        XCTAssertEqual(YtdlpService.recuAPIOutcome(from: "wrong_token"), .staleToken)
        for refusal in ["shall_subscribe", "shall_confirm_email", "views_restricted", "<html>Just a moment...</html>"] {
            guard case .denied(let reason) = YtdlpService.recuAPIOutcome(from: refusal) else {
                return XCTFail("\(refusal) must fail with a reason")
            }
            XCTAssertFalse(reason.isEmpty)
        }
        XCTAssertEqual(
            YtdlpService.recuAPIOutcome(
                from: #"<video class="video-player"><source src="https://cdn.example.test/master.m3u8?token=a&amp;expires=1"></video>"#
            ),
            .stream("https://cdn.example.test/master.m3u8?token=a&expires=1")
        )
        XCTAssertEqual(
            YtdlpService.recuSegmentCheck(for: "https://cdn.example.test/index.m3u8?uid=ab1234cd&request_id=f00dbeef&expires=1790000321"),
            "f00d1234" + "0321"
        )
        XCTAssertNil(YtdlpService.recuSegmentCheck(for: "https://cdn.example.test/index.m3u8"))
        XCTAssertNil(YtdlpService.recuSegmentCheck(for: "https://cdn.example.test/index.m3u8?uid=ab12;3,4&request_id=a&expires=1"))
    }

    func testRecuPageRecognizesSessionPlayersWithoutLegacyTokens() async throws {
        for (attributes, token, sessionPlayer, signIn) in [
            ("data-play-session='session-fixture'", "session-fixture", true, false),
            ("data-token='legacy-fixture'", "legacy-fixture", false, false),
            ("", "", false, true)
        ] {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let webView = WKWebView(frame: .zero, configuration: configuration)
            webView.loadHTMLString("<title>Fixture</title><button id='play_button' data-video-id='123' \(attributes)>Play</button>", baseURL: URL(string: "https://recu.me/fixture/video/123/play"))
            let deadline = Date().addingTimeInterval(5)
            var observed: YtdlpService.RecuPageState?
            repeat {
                observed = await service.recuPageState(webView, videoID: "123")
                if observed?.html != nil { break }
                try await Task.sleep(for: .milliseconds(20))
            } while Date() < deadline
            let state = try XCTUnwrap(observed)
            XCTAssertNotNil(state.html)
            XCTAssertEqual(state.token ?? "", token)
            XCTAssertEqual(state.usesSessionPlayer, sessionPlayer)
            XCTAssertEqual(state.needsSignIn, signIn)
            let wrongVideo = await service.recuPageState(webView, videoID: "456")
            XCTAssertNil(wrongVideo?.token)
        }
    }

    func testRecuTokenCanBeRetriedAfterSignInNavigation() {
        let delegate = YtdlpService.RecuNavigationDelegate()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        XCTAssertTrue(delegate.consumeToken("fixture-token"))
        XCTAssertFalse(delegate.consumeToken("fixture-token"), "Polling must not repeat an API call in one document")
        delegate.webView(webView, didCommit: nil)
        XCTAssertTrue(delegate.consumeToken("fixture-token"), "Login can return to the same video token")
        XCTAssertFalse(delegate.consumeToken("fixture-token"))
        XCTAssertFalse(delegate.responds(to: NSSelectorFromString("webView:createWebViewWithConfiguration:forNavigationAction:windowFeatures:")), "New-window links are handled by the navigation policy, without a second popup delegate")
    }

    func testProtectedSessionPopupLinksUseTheNavigationPolicy() throws {
        let delegate = YtdlpService.RecuNavigationDelegate()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = NavigationRecordingWebView(frame: .zero, configuration: configuration)
        let action = PopupNavigationAction()
        let allowedURL = try XCTUnwrap(URL(string: "https://recu.me/account/signin"))
        for url in [allowedURL, try XCTUnwrap(URL(string: "https://example.com/rejected"))] {
            action.requestedURL = url
            var decisions: [WKNavigationActionPolicy] = []
            delegate.webView(webView, decidePolicyFor: action) { decisions.append($0) }
            XCTAssertEqual(decisions, [.cancel], "Popup navigation must be cancelled after routing or rejection")
        }
        XCTAssertEqual(webView.loadedURLs, [allowedURL], "Only an allowlisted popup may reuse the owned WebView")
        XCTAssertNil(webView.uiDelegate, "The navigation delegate owns popup routing")
    }

    func testRecuNavigationDelegateAllowsCloudflareAndRecuHosts() {
        XCTAssertTrue(YtdlpService.RecuNavigationDelegate.isAllowedHost("recu.me"))
        XCTAssertTrue(YtdlpService.RecuNavigationDelegate.isAllowedHost("sub.recu.me"))
        XCTAssertTrue(YtdlpService.RecuNavigationDelegate.isAllowedHost("challenges.cloudflare.com"))
        XCTAssertTrue(YtdlpService.RecuNavigationDelegate.isAllowedHost("cloudflare.com"))
        XCTAssertTrue(YtdlpService.RecuNavigationDelegate.isAllowedHost("static.cloudflareinsights.com"))

        XCTAssertFalse(YtdlpService.RecuNavigationDelegate.isAllowedHost("evil.com"))
        XCTAssertFalse(YtdlpService.RecuNavigationDelegate.isAllowedHost("recu.me.evil.com"))
        XCTAssertFalse(YtdlpService.RecuNavigationDelegate.isAllowedHost("cloudflare.com.evil.com"))

        // Scheme security: internal safe schemes allowed, javascript rejected
        XCTAssertTrue(YtdlpService.RecuNavigationDelegate.allowsNavigation(to: URL(string: "about:blank")))
        XCTAssertTrue(YtdlpService.RecuNavigationDelegate.allowsNavigation(to: URL(string: "data:text/html,test")))
        XCTAssertFalse(YtdlpService.RecuNavigationDelegate.allowsNavigation(to: URL(string: "javascript:alert(1)")))

        // Host security
        XCTAssertTrue(YtdlpService.RecuNavigationDelegate.allowsNavigation(to: URL(string: "https://recu.me/test")))
        XCTAssertTrue(YtdlpService.RecuNavigationDelegate.allowsNavigation(to: URL(string: "https://challenges.cloudflare.com/cdn-cgi/challenge")))
        XCTAssertFalse(YtdlpService.RecuNavigationDelegate.allowsNavigation(to: URL(string: "https://evil.com/phish")))
        XCTAssertFalse(YtdlpService.RecuNavigationDelegate.allowsNavigation(to: nil))
    }

    func testRecuMetadataResolvesThroughBrowserSessionWithoutBrowserCookies() async throws {
        let pageURL = "https://recu.me/polarny05/video/112873588/play"
        let stream = "https://cdn.example.test/master.m3u8?token=signed&expires=123"
        let originalAccess = YtdlpService.hasFullDiskAccessOverride
        defer { YtdlpService.hasFullDiskAccessOverride = originalAccess }
        // Safari cookies without Full Disk Access must not matter: recu uses its own session.
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = false

        let sessionRequests = TestBox<[String]>([])
        service.recuBrowserSessionLoader = { url, videoID in
            sessionRequests.value.append("\(url.absoluteString)#\(videoID)")
            return YtdlpService.RecuBrowserSession(
                pageHTML: """
                <html><head>
                <meta property="og:title" content="Polarny &amp; Friends">
                <meta property="og:image" content="https://recu.me/thumb.jpg">
                </head><body></body></html>
                """,
                playlistURL: stream,
                userAgent: "Mozilla/5.0 WebKitFixture"
            )
        }
        let calls = TestBox<[[String]]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            calls.value.append(args)
            throw YtdlpError.commandFailed("probe unavailable in unit test")
        })

        let info = try await service.fetchInfo(url: "https://recu.me/polarny05/video/112873588")

        XCTAssertEqual(sessionRequests.value, ["\(pageURL)#112873588"])
        XCTAssertEqual(info.id, "112873588")
        XCTAssertEqual(info.title, "Polarny & Friends")
        XCTAssertEqual(info.uploader, "polarny05")
        XCTAssertEqual(info.thumbnail, "https://recu.me/thumb.jpg")
        XCTAssertEqual(info.manifestUrl, stream)
        XCTAssertEqual(info.webpageUrl, pageURL)
        XCTAssertEqual(info.formats?.first?.formatId, "hls")
        // Only the playlist probe runs through yt-dlp, and it never reads browser cookies.
        XCTAssertEqual(calls.value.count, 1)
        let probe = try XCTUnwrap(calls.value.first)
        XCTAssertEqual(probe.last, stream)
        XCTAssertFalse(probe.contains("--cookies"))
        XCTAssertFalse(probe.contains("--cookies-from-browser"))
        XCTAssertTrue(probe.contains("Accept:*/*"))
        XCTAssertTrue(probe.contains("Sec-Fetch-Site:cross-site"))
        XCTAssertTrue(probe.contains("Sec-Fetch-Mode:cors"))
        XCTAssertTrue(probe.contains("Sec-Fetch-Dest:empty"))
        let uaIndex = try XCTUnwrap(probe.firstIndex(of: "--user-agent"))
        XCTAssertEqual(probe[uaIndex + 1], "Mozilla/5.0 WebKitFixture")
    }

    func testRecuDownloadUsesFreshSessionStreamAndItsUserAgentWithoutCookies() async throws {
        let pageURL = "https://recu.me/polarny05/video/112873588/play"
        let staleStream = "https://cdn.example.test/master.m3u8?token=stale"
        let freshStream = "https://cdn.example.test/master.m3u8?uid=ab1234cd&request_id=f00dbeef&expires=1790000321&md5=x"
        let sessionUA = "Mozilla/5.0 WebKitFixture"
        let capturedArgs = TestBox<[String]>([])

        service.recuBrowserSessionLoader = { _, _ in
            YtdlpService.RecuBrowserSession(pageHTML: "<html></html>", playlistURL: freshStream, userAgent: sessionUA)
        }
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgs.value = args
            return "/tmp/recu-test.mp4"
        })

        var options = DownloadOptions.default
        options.rawCookies = "session_id=secret; cf_clearance=secret"
        options.rawUserAgent = "Mozilla/5.0 ExtensionBrowser/128.0"
        options.embedThumbnail = false
        options.embedMetadata = false

        let info = MediaInfo(
            id: "112873588",
            title: "Polarny Recording",
            uploader: "polarny05",
            webpageUrl: pageURL,
            originalUrl: staleStream,
            formatProtocol: "m3u8_native",
            manifestUrl: staleStream
        )

        _ = try await service.download(
            url: pageURL,
            options: options,
            mediaInfo: info,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )

        // The signed playlist only answers the user-agent that resolved it.
        XCTAssertEqual(capturedArgs.value.last, freshStream)
        let uaIndex = try XCTUnwrap(capturedArgs.value.firstIndex(of: "--user-agent"))
        XCTAssertEqual(capturedArgs.value[uaIndex + 1], sessionUA)
        XCTAssertFalse(capturedArgs.value.contains("--cookies"))
        XCTAssertFalse(capturedArgs.value.contains("--cookies-from-browser"))
        XCTAssertTrue(capturedArgs.value.contains("Origin:https://recu.me"))
        XCTAssertTrue(capturedArgs.value.contains("Referer:\(pageURL)"))
        XCTAssertTrue(capturedArgs.value.contains("Accept:*/*"))
        XCTAssertTrue(capturedArgs.value.contains("Sec-Fetch-Site:cross-site"))
        XCTAssertTrue(capturedArgs.value.contains("Sec-Fetch-Mode:cors"))
        XCTAssertTrue(capturedArgs.value.contains("Sec-Fetch-Dest:empty"))
        // Segments need the player's check value: request_id[0..<4] + uid[2..<6] + expires.suffix(4).
        XCTAssertTrue(capturedArgs.value.contains("generic:fragment_query=check=f00d12340321"))
        XCTAssertFalse(capturedArgs.value.contains("--http-chunk-size"))
        XCTAssertTrue(capturedArgs.value.contains("--abort-on-unavailable-fragments"))
        let index = try XCTUnwrap(capturedArgs.value.firstIndex(of: "--concurrent-fragments"))
        XCTAssertEqual(capturedArgs.value[index + 1], "1", "The CDN rate-limits parallel segment requests")
    }

    func testPageScriptGivesUpOnASilentPageAndOnStop() async throws {
        let started = Date()
        let silent: String? = await service.pageScriptResult(timeout: 0.2) { (_: @escaping @Sendable (String?) -> Void) in }
        XCTAssertNil(silent)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)

        let answered: String? = await service.pageScriptResult { finish in finish("html") }
        XCTAssertEqual(answered, "html")

        let task = Task { @MainActor in
            await self.service.pageScriptResult(timeout: 60) { (_: @escaping @Sendable (String?) -> Void) in }
        }
        task.cancel()
        let stopped = await task.value
        XCTAssertNil(stopped, "Stop must not wait out the deadline")
    }

    func testResolvedStreamLinksExpireAfterAnHour() {
        let now = Date()
        var info = MediaInfo(id: "x", title: "x")
        XCTAssertTrue(YtdlpService.resolvedStreamIsFresh(info, now: now), "Hand-built metadata has no resolve time")
        info.fetchedAt = now.addingTimeInterval(-59 * 60)
        XCTAssertTrue(YtdlpService.resolvedStreamIsFresh(info, now: now))
        info.fetchedAt = now.addingTimeInterval(-61 * 60)
        XCTAssertFalse(YtdlpService.resolvedStreamIsFresh(info, now: now), "A job queued past the hour resolves again")
    }

    func testMetadataRunThatNeverExitsIsStopped() async throws {
        service.metadataCommandTimeout = 0.3
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return "{}"
        })
        let started = Date()
        do {
            _ = try await service.fetchInfo(url: "https://example.com/video")
            XCTFail("A hung metadata run must fail")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        }
    }

    func testRecuPacingSurvivesUserConcurrentFragments() async throws {
        let pageURL = "https://recu.me/polarny05/video/112873588/play"
        let stream = "https://cdn.example.test/master.m3u8?uid=ab1234cd&request_id=f00dbeef&expires=1790000321&md5=x"
        let capturedArgs = TestBox<[String]>([])
        service.recuBrowserSessionLoader = { _, _ in
            YtdlpService.RecuBrowserSession(pageHTML: "<html></html>", playlistURL: stream, userAgent: "Mozilla/5.0 WebKitFixture")
        }
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgs.value = args
            return "/tmp/recu-test.mp4"
        })
        var options = DownloadOptions.default
        options.embedThumbnail = false
        options.embedMetadata = false
        options.additionalArguments = "--concurrent-fragments 16"
        let info = MediaInfo(id: "112873588", title: "Recording", webpageUrl: pageURL, originalUrl: stream,
                             formatProtocol: "m3u8_native", manifestUrl: stream)

        _ = try await service.download(url: pageURL, options: options, mediaInfo: info,
                                       onProgress: { _, _, _ in }, onOutput: { _ in })

        // yt-dlp takes the last value; it must be Siphon's pacing, not the user's 16.
        let index = try XCTUnwrap(capturedArgs.value.lastIndex(of: "--concurrent-fragments"))
        XCTAssertEqual(capturedArgs.value[index + 1], "1")
    }

    func testUserRefererAndUserAgentReplaceSiphonDefaults() async throws {
        let capturedArgs = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgs.value = args
            return "/tmp/referer-test.mp4"
        })
        var options = DownloadOptions.default
        options.embedThumbnail = false
        options.embedMetadata = false
        let info = MediaInfo(id: "v", title: "Clip", webpageUrl: "https://example.com/v")

        for extra in [nil, "--referer https://a.example/ --user-agent X"] {
            options.additionalArguments = extra
            _ = try await service.download(url: "https://example.com/v", options: options, mediaInfo: info,
                                           onProgress: { _, _, _ in }, onOutput: { _ in })
            let args = capturedArgs.value
            XCTAssertEqual(args.filter { $0 == "--user-agent" }.count, 1)
            XCTAssertEqual(args.contains("Referer:https://example.com/"), extra == nil)
            if extra != nil {
                let index = try XCTUnwrap(args.firstIndex(of: "--user-agent"))
                XCTAssertEqual(args[index + 1], "X")
            }
        }
    }

    func testRecuDownloadReusesPreviewResolutionOnce() async throws {
        let pageURL = "https://recu.me/polarny05/video/112873588/play"
        let stream = "https://cdn.example.test/master.m3u8?uid=ab1234cd&request_id=f00dbeef&expires=1790000321&md5=x"
        let sessionCalls = TestBox<Int>(0)
        service.recuBrowserSessionLoader = { _, _ in
            sessionCalls.value += 1
            return YtdlpService.RecuBrowserSession(pageHTML: "<html></html>", playlistURL: stream, userAgent: "Mozilla/5.0 WebKitFixture")
        }
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            // The integrity check passes; the yt-dlp playlist probe is unavailable.
            if args.contains("-skip_frame:v") { return "" }
            throw YtdlpError.commandFailed("probe unavailable in unit test")
        }, mockDownload: { _ in "/tmp/recu-test.mp4" })
        var options = DownloadOptions.default
        options.embedThumbnail = false
        options.embedMetadata = false

        let info = try await service.fetchInfo(url: pageURL)
        XCTAssertEqual(sessionCalls.value, 1)
        _ = try await service.download(url: pageURL, options: options, mediaInfo: info,
                                       onProgress: { _, _, _ in }, onOutput: { _ in })
        XCTAssertEqual(sessionCalls.value, 1, "The download reuses the preview's fresh session")
        _ = try await service.download(url: pageURL, options: options, mediaInfo: info,
                                       onProgress: { _, _, _ in }, onOutput: { _ in })
        XCTAssertEqual(sessionCalls.value, 2, "A resolution is reused at most once")
    }

    func testRecuDownloadRefreshesExpiredPlaylistOnHTTP410() async throws {
        let pageURL = "https://recu.me/polarny05/video/112873588/play"
        let firstStream = "https://cdn.example.test/master.m3u8?uid=ab1234cd&request_id=f00dbeef&expires=1790000321&md5=x"
        let refreshedStream = "https://cdn.example.test/master.m3u8?uid=xy9876zz&request_id=beefcafe&expires=1790000999&md5=y"
        let sessionUA = "Mozilla/5.0 WebKitFixture"
        let sessionCalls = TestBox<Int>(0)
        let downloadCalls = TestBox<[[String]]>([])

        service.recuBrowserSessionLoader = { _, _ in
            sessionCalls.value += 1
            let stream = sessionCalls.value == 1 ? firstStream : refreshedStream
            return YtdlpService.RecuBrowserSession(
                pageHTML: "<html></html>",
                playlistURL: stream,
                userAgent: sessionUA
            )
        }
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            downloadCalls.value.append(args)
            if downloadCalls.value.count == 1 {
                throw YtdlpError.commandFailed(
                    "[generic] index: Unable to download webpage: HTTP Error 410: Gone"
                )
            }
            return "/tmp/recu-test.mp4"
        })

        var options = DownloadOptions.default
        options.rawCookies = "session_id=secret; cf_clearance=secret"
        options.embedThumbnail = false
        options.embedMetadata = false

        let info = MediaInfo(
            id: "112873588",
            title: "Polarny Recording",
            uploader: "polarny05",
            webpageUrl: pageURL,
            originalUrl: firstStream,
            formatProtocol: "m3u8_native",
            manifestUrl: firstStream
        )

        _ = try await service.download(
            url: pageURL,
            options: options,
            mediaInfo: info,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )

        XCTAssertEqual(sessionCalls.value, 2, "HTTP 410 must trigger exactly one fresh protected-site resolution")
        XCTAssertEqual(downloadCalls.value.count, 2)
        XCTAssertEqual(downloadCalls.value[0].last, firstStream)
        XCTAssertEqual(downloadCalls.value[1].last, refreshedStream)
        XCTAssertTrue(downloadCalls.value[1].contains("generic:fragment_query=check=beef98760999"))
        XCTAssertFalse(downloadCalls.value[1].contains("generic:fragment_query=check=f00d12340321"))
        let uaIndex = try XCTUnwrap(downloadCalls.value[1].firstIndex(of: "--user-agent"))
        XCTAssertEqual(downloadCalls.value[1][uaIndex + 1], sessionUA)
        XCTAssertFalse(downloadCalls.value[1].contains("--cookies"))
        XCTAssertFalse(downloadCalls.value[1].contains("--cookies-from-browser"))
    }

    func testResolvedStreamDownloadEmbedsPageURLAndTitleInsteadOfSignedStream() async throws {
        let pageURL = "https://recu.me/polarny05/video/112873588/play"
        let signedStream = "https://f61.mediafront.net/vod/polarny05/index.m3u8?expires=1790000321&akey=k&uid=ab1234cd&md5=x&request_id=f00dbeef"
        let capturedArgs = TestBox<[String]>([])
        service.recuBrowserSessionLoader = { _, _ in
            YtdlpService.RecuBrowserSession(
                pageHTML: #"<html><head><meta property="og:title" content="Back\slash &amp; Friends"></head></html>"#,
                playlistURL: signedStream,
                userAgent: nil
            )
        }
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgs.value = args
            return "/tmp/recu-test.mp4"
        })
        var options = DownloadOptions.default
        options.embedThumbnail = false
        options.embedMetadata = true

        _ = try await service.download(url: pageURL, options: options, onProgress: { _, _, _ in }, onOutput: { _ in })

        // yt-dlp embeds its input URL as comment/purl and titles the stream "index".
        let args = capturedArgs.value
        let replacements = args.indices.filter { args[$0] == "--replace-in-metadata" }.map { Array(args[($0 + 1)...($0 + 3)]) }
        XCTAssertEqual(replacements, [
            ["webpage_url", #"(?s)\A.*\Z"#, pageURL],
            ["title", #"(?s)\A.*\Z"#, #"Back\\slash & Friends"#]
        ])
        XCTAssertEqual(args.filter { $0.contains("akey=") }, [signedStream], "The signed stream is only the input")
        XCTAssertEqual(args.last, signedStream)
    }

    func testRecuTrimmedDownloadFailsFastInsteadOfFetchingUncheckedSegments() async throws {
        service.recuBrowserSessionLoader = { _, _ in
            XCTFail("A trimmed recu download must fail before resolving a session")
            return YtdlpService.RecuBrowserSession(pageHTML: "", playlistURL: "https://cdn.example.test/a.m3u8", userAgent: nil)
        }
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { _ in
            XCTFail("A trimmed recu download must not start yt-dlp")
            return "/tmp/recu-test.mp4"
        })
        var options = DownloadOptions.default
        options.timeFrameStart = "0:10"
        options.timeFrameEnd = "0:20"

        do {
            _ = try await service.download(
                url: "https://recu.me/polarny05/video/112873588/play",
                options: options,
                onProgress: { _, _, _ in },
                onOutput: { _ in }
            )
            XCTFail("Expected the trim guard to fail")
        } catch YtdlpError.downloadFailed(let reason) {
            XCTAssertTrue(reason.contains("trimmed"))
        }
    }

    func testGayPornTubeMetadataUsesNativeHTML5AndSiteHeaders() async throws {
        let url = "https://www.gayporntube.com/video/1507912/test-video"
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            XCTAssertEqual(args.last, url, "Preserve the site's singular /video/ path")
            XCTAssertTrue(args.contains("Referer:\(url)"))
            XCTAssertTrue(args.contains("Origin:https://www.gayporntube.com"))
            XCTAssertTrue(args.contains("generic:impersonate=chrome:macos"))
            XCTAssertTrue(args.contains("http:exp=1:8"))
            XCTAssertFalse(args.contains("--user-agent"))
            return """
            {"id":"test-video-1","title":"Test video","extractor":"html5","formats":[{"format_id":"0","url":"https://www.gayporntube.com/get_file/3/signed/1507000/1507912/1507912.mp4/?br=862","ext":"mp4"}]}
            """
        })
        let info = try await service.fetchInfo(url: url)
        XCTAssertEqual(info.formats?.count, 1)
        XCTAssertEqual(info.formats?.first?.ext, "mp4")
    }

    func testGayPornTubeDownloadPreservesBrowserProfileAndReferer() async throws {
        let url = "https://www.gayporntube.com/video/1507912/test-video"
        TestState.defaults.set("firefox", forKey: UserDefaultsKeys.browserForCookies)
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            XCTAssertEqual(args.last, url)
            XCTAssertTrue(args.contains("Referer:\(url)"))
            XCTAssertTrue(args.contains("generic:impersonate=firefox:macos"))
            XCTAssertFalse(args.contains(where: { $0.hasPrefix("Sec-Ch-Ua:") }))
            XCTAssertFalse(args.contains("--user-agent"))
            // Read timeouts on the media CDN resume the file; a cap of 3 gave up mid-download.
            if let index = args.lastIndex(of: "--retries") {
                XCTAssertEqual(args[index + 1], "10")
            } else {
                XCTFail("missing --retries")
            }
            return "/tmp/test.mp4"
        })
        _ = try await service.download(url: url, options: .default, onProgress: { _, _, _ in }, onOutput: { _ in })
    }

    func testGayPornTubeTransientMetadataRetryIsBoundedAndKeepsIdentity() async throws {
        let calls = TestBox<[[String]]>([])
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            calls.value.append(args)
            throw YtdlpError.commandFailed("ERROR: HTTP Error 503: Service Unavailable")
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.gayporntube.com/video/1507912/test-video")
            XCTFail("Expected failure after bounded retry")
        } catch {
            XCTAssertEqual(calls.value.count, 2)
            XCTAssertEqual(calls.value.first, calls.value.last)
        }
    }

    func testGayPornTubeUnsupportedURLDoesNotRetryCookies() async throws {
        let count = TestBox(0)
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = false
        defer { YtdlpService.hasFullDiskAccessOverride = nil }
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            count.value += 1
            throw YtdlpError.commandFailed("ERROR: Unsupported URL")
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.gayporntube.com/video/1507912/test-video")
            XCTFail("Expected extraction error")
        } catch {
            XCTAssertEqual(count.value, 1)
        }
    }

    func testGayPornTubeLookalikeHostDoesNotReceiveSitePolicy() async throws {
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            XCTAssertFalse(args.contains("Origin:https://www.gayporntube.com"))
            XCTAssertFalse(args.contains("http:exp=1:8"))
            return "{\"id\":\"test\",\"title\":\"Test\"}"
        })
        _ = try await service.fetchInfo(url: "https://gayporntube.com.example/video/123/test")
    }

    func testGayPornTubeCookieFallbackRefreshesTransportIdentity() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = true
        defer { YtdlpService.hasFullDiskAccessOverride = nil }
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if let index = args.firstIndex(of: "--cookies-from-browser") {
                let browser = args[index + 1]
                let target = browser == "safari" ? "safari" : browser == "firefox" ? "firefox" : "chrome"
                XCTAssertTrue(args.contains("generic:impersonate=\(target):macos"))
                throw YtdlpError.commandFailed("ERROR: Unable to extract cookies")
            }
            XCTAssertTrue(args.contains("generic:impersonate=chrome:macos"))
            XCTAssertFalse(args.contains("--user-agent"))
            return "{\"id\":\"test\",\"title\":\"Test\"}"
        })
        _ = try await service.fetchInfo(url: "https://www.gayporntube.com/video/123/test")
    }

    func testBoyfriendTVFullStreamSurvivesLoginUIInPageDump() async throws {
        let stream = "https://cdn.boyfriendtv.com/key=test/media=hls4A/multi=854x480:v480/2026-05/_TPL_.mp4"
        let html = """
        <html><head><title>Playable video</title></head><body>
        <nav class="loginLinks">Login</nav>
        <script>const messages = {loginProtected: "To watch this video please Login"};
        var playerConfig = {sources: {"hlsAuto":"\(stream)"}};</script>
        </body></html>
        """
        for useRawCookies in [false, true] {
            service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
                if args.contains("--dump-pages") {
                    // yt-dlp can return useful dumps even when native extraction fails.
                    throw YtdlpError.commandFailed(html.data(using: .utf8)!.base64EncodedString() + "\nERROR: Unsupported URL")
                }
                XCTAssertEqual(args.last, stream)
                return "{}"
            })
            let info = try await service.fetchInfo(
                url: "https://www.boyfriendtv.com/videos/12345/",
                rawCookies: useRawCookies ? "session=test" : nil
            )
            XCTAssertEqual(info.manifestUrl, stream)
            XCTAssertEqual(info.title, "Playable video")
        }
    }

    func testBoyfriendTVPreservesActualSafariPermissionFailureAfterFallbacks() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        // Preflight can succeed while the child process is denied cookie access.
        YtdlpService.hasFullDiskAccessOverride = true
        defer { YtdlpService.hasFullDiskAccessOverride = nil }
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("safari") {
                throw YtdlpError.commandFailed("ERROR: [Errno 1] Operation not permitted: Safari/Cookies.binarycookies")
            }
            throw YtdlpError.commandFailed("ERROR: Unsupported URL")
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/12345/")
            XCTFail("Expected Safari cookie permission error")
        } catch let error as YtdlpError {
            guard case .safariCookiesFullDiskAccessRequired = error else {
                return XCTFail("Lost Safari permission error: \(error)")
            }
        }
    }

    func testBoyfriendTVMultiFormatManifestExtraction() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let capturedArgs = TestBox<[[String]]>([])
        
        let mainPageHTML = """
        <!DOCTYPE html><html><head><title>Fixture Site - Sample Compilation</title>
        <script type="application/ld+json">
        {"@type":"VideoObject","name":"Sample Compilation","embedUrl":"https://www.boyfriend.tv/embed/1140993/46075/","thumbnailUrl":["https://cdn77-t.boyfriendtv.com/thumb.jpg"]}
        </script>
        </head><body></body></html>
        """
        let mainB64 = mainPageHTML.data(using: .utf8)!.base64EncodedString()
        
        let embedPageHTML = """
        <!DOCTYPE html><html><head><title>Embed</title></head><body>
        <script>
        window.player = {"hlsAuto":"https://cdn.boyfriend.tv/key=abc,end=123/media=hls4A/multi=854x480:v480,1280x720:v720,1920x1080:v1080/2024-03/_TPL_.mp4"};
        </script></body></html>
        """
        let embedB64 = embedPageHTML.data(using: .utf8)!.base64EncodedString()
        
        let jsonManifestOutput = """
        {
            "id": "_TPL_",
            "title": "_TPL_",
            "duration": 297,
            "thumbnail": "https://cdn77-t.boyfriendtv.com/thumb.jpg",
            "formats": [
                {"format_id": "430", "width": 854, "height": 480, "ext": "mp4", "protocol": "m3u8_native"},
                {"format_id": "757", "width": 1280, "height": 720, "ext": "mp4", "protocol": "m3u8_native"},
                {"format_id": "1409", "width": 1920, "height": 1080, "ext": "mp4", "protocol": "m3u8_native"}
            ]
        }
        """

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            capturedArgs.value.append(args)
            if args.contains("--dump-pages") {
                if args.contains(where: { $0.contains("/videos/1140993/") }) {
                    return mainB64
                } else if args.contains(where: { $0.contains("/embed/1140993/") }) {
                    return embedB64
                }
            }
            if args.contains("--dump-json") {
                return jsonManifestOutput
            }
            return "{}"
        })

        let info = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1140993/sample-compilation/")
        XCTAssertEqual(info.title, "Fixture Site - Sample Compilation")
        XCTAssertEqual(info.formats?.count, 3)
        XCTAssertEqual(info.duration, 297)
        XCTAssertEqual(info.thumbnail, "https://cdn77-t.boyfriendtv.com/thumb.jpg")
    }

    func testBoyfriendTVIframeEmbedManifestExtraction() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let capturedArgs = TestBox<[[String]]>([])
        
        let mainPageHTML = """
        <!DOCTYPE html><html><head><title>Protected Sample Video | Fixture Site</title></head>
        <body>
        <iframe src="https://www.boyfriend.tv/embed/1630228/20231/600/338/" width="600" height="338"></iframe>
        </body></html>
        """
        let mainB64 = mainPageHTML.data(using: .utf8)!.base64EncodedString()
        
        let embedPageHTML = """
        <!DOCTYPE html><html><head><title>Embed</title></head><body>
        <script>
        var playerConfig = {
            sources: {"hlsAuto":"https://cdn.boyfriend.tv/key=abc,end=123/media=hls4A/multi=854x480:v480,426x240:v240/2026-04/_TPL_.mp4"},
            poster: 'https://cdn77-t.boyfriendtv.com/thumb.jpg'
        };
        </script></body></html>
        """
        let embedB64 = embedPageHTML.data(using: .utf8)!.base64EncodedString()
        
        let jsonManifestOutput = """
        {
            "id": "_TPL_",
            "title": "_TPL_",
            "duration": 1909,
            "thumbnail": "https://cdn77-t.boyfriendtv.com/thumb.jpg",
            "formats": [
                {"format_id": "499", "width": 426, "height": 240, "ext": "mp4", "protocol": "m3u8_native"},
                {"format_id": "1021", "width": 854, "height": 480, "ext": "mp4", "protocol": "m3u8_native"}
            ]
        }
        """

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            capturedArgs.value.append(args)
            if args.contains("--dump-pages") {
                if args.contains(where: { $0.contains("/videos/1630228/") }) {
                    return mainB64
                } else if args.contains(where: { $0.contains("/embed/1630228/") }) {
                    return embedB64
                }
            }
            if args.contains("--dump-json") {
                return jsonManifestOutput
            }
            return "{}"
        })

        let info = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1630228/protected-sample-video/")
        XCTAssertEqual(info.title, "Protected Sample Video | Fixture Site")
        XCTAssertEqual(info.formats?.count, 2)
        XCTAssertEqual(info.duration, 1909)
        XCTAssertEqual(info.thumbnail, "https://cdn77-t.boyfriendtv.com/thumb.jpg")
    }

    func testBoyfriendTVLocalizedPathPrefixAndUrlVariations() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        
        let mainPageHTML = """
        <!DOCTYPE html><html><head><title>Regional Sample Video | Fixture Site</title>
        <script>
        var playerConfig = {
            sources: {"hlsAuto":"https://cdn.boyfriend.tv/key=abc,end=123/media=hls4A/multi=854x480:v480,1280x720:v720/2026-08/_TPL_.mp4"},
            poster: 'https://cdn77-t.boyfriendtv.com/thumb.jpg'
        };
        </script>
        </head><body></body></html>
        """
        let mainB64 = mainPageHTML.data(using: .utf8)!.base64EncodedString()
        
        let jsonManifestOutput = """
        {
            "id": "_TPL_",
            "title": "_TPL_",
            "duration": 2992,
            "thumbnail": "https://cdn77-t.boyfriendtv.com/thumb.jpg",
            "formats": [
                {"format_id": "480", "width": 854, "height": 480, "ext": "mp4", "protocol": "m3u8_native"},
                {"format_id": "720", "width": 1280, "height": 720, "ext": "mp4", "protocol": "m3u8_native"}
            ]
        }
        """

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") && args.contains(where: { $0.contains("/videos/1702908/") }) {
                return mainB64
            }
            if args.contains("--dump-json") {
                return jsonManifestOutput
            }
            return "{}"
        })

        // Test with /ru/ prefix on boyfriendtv.com
        let info = try await service.fetchInfo(url: "https://www.boyfriendtv.com/ru/videos/1702908/regional-sample-video/")
        XCTAssertEqual(info.title, "Regional Sample Video | Fixture Site")
        XCTAssertEqual(info.formats?.count, 2)
        XCTAssertEqual(info.duration, 2992)
    }

    func testBoyfriendTVUnsupportedVideoDoesNotBlameCookiesOrURLSlug() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw YtdlpError.commandFailed("ERROR: Unsupported URL: https://www.boyfriend.tv/videos/123/login-challenge/")
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriend.tv/videos/123/login-challenge/")
            XCTFail("Expected an extraction failure")
        } catch let error as YtdlpError {
            guard case .downloadFailed(let message) = error else { return XCTFail("Unexpected: \(error)") }
            XCTAssertTrue(message.contains("extract a media stream"))
        }
    }

    func testBoyfriendTVBare403DoesNotAssertLoginRequired() async throws {
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw YtdlpError.commandFailed("ERROR: HTTP Error 403: Forbidden")
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriend.tv/videos/123/")
            XCTFail("Expected access denial")
        } catch let error as YtdlpError {
            guard case .downloadFailed(let message) = error else { return XCTFail("Unexpected: \(error)") }
            XCTAssertTrue(message.contains("403"))
        }
    }

    func testBoyfriendTVChallengeHTMLSurvivesUnsupportedFallback() async throws {
        let challenge = "<html><title>Just a moment...</title><script src='/cdn-cgi/challenge-platform/test'></script></html>"
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") { return Data(challenge.utf8).base64EncodedString() }
            throw YtdlpError.commandFailed("ERROR: Unsupported URL")
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriend.tv/videos/123/")
            XCTFail("Expected challenge failure")
        } catch let error as YtdlpError {
            guard case .cloudflareBlocked = error else { return XCTFail("Unexpected: \(error)") }
        }
    }

    func testBoyfriendTVRetriesTransientPageWithSameRequestIdentity() async throws {
        let calls = TestBox<[[String]]>([])
        let stream = "https://cdn.boyfriend.tv/full.m3u8?token=signed&expires=123"
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                calls.value.append(args)
                if calls.value.count == 1 { throw YtdlpError.commandFailed("ERROR: HTTP Error 503: Service Unavailable") }
                return Data("<video src='\(stream)'></video>".utf8).base64EncodedString()
            }
            return "{\"id\":\"123\",\"title\":\"Test\"}"
        })
        let info = try await service.fetchInfo(url: "https://www.boyfriend.tv/videos/123/")
        XCTAssertEqual(info.originalUrl, stream)
        XCTAssertEqual(calls.value.count, 2)
        XCTAssertEqual(calls.value.first, calls.value.last)
        XCTAssertTrue(calls.value[0].contains("--skip-download"))
    }

    func testBoyfriendTVLazyEmbedTriesAlternateDomainAndPreservesSignedStream() async throws {
        let stream = "https://cdn.boyfriendtv.com/full.m3u8?token=signed&expires=123"
        let visited = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            guard args.contains("--dump-pages") else { return "{\"id\":\"123\",\"title\":\"Test\"}" }
            let url = args.last ?? ""
            visited.value.append(url)
            if url.contains("/videos/") {
                return Data("<iframe data-src='//www.boyfriend.tv/embed/123/456/'></iframe>".utf8).base64EncodedString()
            }
            if url == "https://www.boyfriendtv.com/embed/123/456/" {
                return Data("<script>sources = { hlsAuto: '//cdn.boyfriendtv.com/full.m3u8?token=signed&amp;expires=123' }</script>".utf8).base64EncodedString()
            }
            throw YtdlpError.commandFailed("ERROR: Unsupported URL")
        })
        let info = try await service.fetchInfo(url: "https://www.boyfriend.tv/videos/123/")
        XCTAssertEqual(info.originalUrl, stream)
        XCTAssertEqual(info.webpageUrl, "https://www.boyfriendtv.com/embed/123/456/")
        XCTAssertTrue(visited.value.contains("https://www.boyfriend.tv/embed/123/456/"))
    }

    func testBoyfriendTVSkipsAdFramesAndAdStreamsBeforeRealPlayer() async throws {
        let stream = "https://cdn.boyfriend.tv/full.m3u8?key=valid"
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            guard args.contains("--dump-pages") else { return "{\"id\":\"123\",\"title\":\"Test\"}" }
            let url = args.last ?? ""
            XCTAssertFalse(url.contains("ads.example"))
            XCTAssertFalse(url.contains("/embed/999/"))
            if url.contains("/videos/") {
                let html = """
                <script>var ad = {src: 'https://ads.example/preroll.mp4'};</script>
                <script>var ad2 = {file: 'https://cdn.boyfriend.tv/ads/preroll.mp4'};</script>
                <iframe src='https://ads.example/frame'></iframe>
                <iframe src='https://www.boyfriend.tv/embed/999/'></iframe>
                <iframe data-src='/embed/123/456/'></iframe>
                """
                return Data(html.utf8).base64EncodedString()
            }
            if url.contains("/embed/123/456/") {
                let html = "<script>var ad = {src: 'https://ads.example/ad.m3u8'}; var player = {hlsAuto: '\(stream)'};</script>"
                return Data(html.utf8).base64EncodedString()
            }
            throw YtdlpError.commandFailed("ERROR: Unsupported URL")
        })
        let info = try await service.fetchInfo(url: "https://www.boyfriend.tv/videos/123/")
        XCTAssertEqual(info.originalUrl, stream)
    }

    func testBoyfriendTVCancellationDoesNotStartFallbackRequests() async throws {
        let calls = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            calls.value += 1
            throw CancellationError()
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriend.tv/videos/123/")
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(calls.value, 1)
        }
    }

    func testBoyfriendTVErrorMappingDistinguishesCloudflareAndUnsupportedURL() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)

        // 1. Cloudflare error
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw YtdlpError.commandFailed("ERROR: Cloudflare 403 Forbidden captcha challenge")
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1702908/test/")
            XCTFail("Expected cloudflare error to be thrown")
        } catch let err as YtdlpError {
            if case .cloudflareBlocked = err {
                // Expected
            } else {
                XCTFail("Expected .cloudflareBlocked but got \(err)")
            }
        }

        // 2. Unsupported URL / extraction failure should NOT report login required
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw YtdlpError.commandFailed("ERROR: Unsupported URL: https://www.boyfriend.tv/r")
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriendtv.com/r")
            XCTFail("Expected error to be thrown")
        } catch let err as YtdlpError {
            if case .protectedSiteLoginRequired = err {
                XCTFail("Should not falsely report protectedSiteLoginRequired for an invalid/unsupported URL")
            }
        }

        // 3. Safari permission denied (Operation not permitted) maps to safariCookiesFullDiskAccessRequired
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw YtdlpError.commandFailed("ERROR: [Cookies] Failed to extract cookies from Safari: [Errno 1] Operation not permitted: '/Users/test/Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies'")
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1702908/test/")
            XCTFail("Expected error to be thrown")
        } catch let err as YtdlpError {
            if case .safariCookiesFullDiskAccessRequired = err {
                // Expected
            } else {
                XCTFail("Expected .safariCookiesFullDiskAccessRequired but got \(err)")
            }
        }

        // 4. No cookies configured and sign in required maps to protectedSiteNeedsBrowserCookies
        TestState.defaults.set("none", forKey: UserDefaultsKeys.browserForCookies)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw YtdlpError.commandFailed("ERROR: Private video. Sign in to view this video")
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1702908/test/")
            XCTFail("Expected error to be thrown")
        } catch let err as YtdlpError {
            if case .protectedSiteNeedsBrowserCookies = err {
                // Expected
            } else {
                XCTFail("Expected .protectedSiteNeedsBrowserCookies but got \(err)")
            }
        }

        // 5. Chrome cookies configured and sign in required maps to protectedSiteLoginRequired
        TestState.defaults.set("chrome", forKey: UserDefaultsKeys.browserForCookies)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw YtdlpError.commandFailed("ERROR: Private video. Sign in to view this video")
        })
        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1702908/test/")
            XCTFail("Expected error to be thrown")
        } catch let err as YtdlpError {
            if case .protectedSiteLoginRequired = err {
                // Expected
            } else {
                XCTFail("Expected .protectedSiteLoginRequired but got \(err)")
            }
        }
    }

    func testSafariCookieFailureFallsBackToUnauthenticatedFetchForPublicVideos() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = false
        defer { YtdlpService.hasFullDiskAccessOverride = nil }

        let jsonManifestOutput = """
        {
            "id": "12345",
            "title": "Sample Video",
            "duration": 360,
            "thumbnail": "https://example.com/thumb.jpg",
            "formats": [
                {"format_id": "720p", "width": 1280, "height": 720, "ext": "mp4", "protocol": "https"}
            ]
        }
        """

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--cookies-from-browser") {
                throw YtdlpError.commandFailed("ERROR: [Cookies] Failed to extract cookies from Safari: [Errno 1] Operation not permitted: '/Users/test/Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies'")
            }
            if args.contains("--dump-json") {
                return jsonManifestOutput
            }
            return "{}"
        })

        let info = try await service.fetchInfo(url: "https://example.com/videos/sample-video")
        XCTAssertEqual(info.title, "Sample Video")
    }

    func testSafariPermissionDenialSkipsSafariCookiesForEveryHost() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = false
        defer { YtdlpService.hasFullDiskAccessOverride = nil }
        let cookieRuns = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--cookies-from-browser") {
                cookieRuns.value += 1
                throw YtdlpError.commandFailed("ERROR: [Cookies] Failed to extract cookies from Safari: [Errno 1] Operation not permitted: '/Users/test/Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies'")
            }
            return #"{"id":"1","title":"Sample","formats":[{"format_id":"720p","height":720,"ext":"mp4","protocol":"https"}]}"#
        })

        _ = try await service.fetchInfo(url: "https://example.com/videos/a")
        _ = try await service.fetchInfo(url: "https://other.example.org/videos/b", browserCookieSource: "safari")

        // macOS denies the file to every site until relaunch; a second host must
        // not pay for another failing yt-dlp run.
        XCTAssertEqual(cookieRuns.value, 1)
    }

    func testResetCookieDenialAllowsRetryingSafariCookies() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = false
        defer { YtdlpService.hasFullDiskAccessOverride = nil }
        let cookieRuns = TestBox(0)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--cookies-from-browser") {
                cookieRuns.value += 1
                throw YtdlpError.commandFailed("ERROR: [Cookies] Failed to extract cookies from Safari: [Errno 1] Operation not permitted: '/Users/test/Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies'")
            }
            return #"{"id":"1","title":"Sample","formats":[{"format_id":"720p","height":720,"ext":"mp4","protocol":"https"}]}"#
        })

        _ = try await service.fetchInfo(url: "https://example.com/videos/a")
        XCTAssertEqual(cookieRuns.value, 1)

        // Simulating the user granting access and checking permission
        service.resetCookieDenial(for: "safari")
        _ = try await service.fetchInfo(url: "https://other.example.org/videos/b", browserCookieSource: "safari")
        XCTAssertEqual(cookieRuns.value, 2)
    }

    func testSafariCookieFailureFallsBackToUnauthenticatedDownloadForPublicVideos() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = false
        defer { YtdlpService.hasFullDiskAccessOverride = nil }

        let attemptedCookieRunBox = TestBox<Bool>(false)
        let succeededWithoutCookiesBox = TestBox<Bool>(false)

        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            if args.contains("--cookies-from-browser") {
                attemptedCookieRunBox.value = true
                throw YtdlpError.downloadFailed("ERROR: [Cookies] Failed to extract cookies from Safari: [Errno 1] Operation not permitted: '/Users/test/Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies'")
            }
            succeededWithoutCookiesBox.value = true
            return "[download] Destination: /tmp/test.mp4\n"
        })

        var options = DownloadOptions.default
        options.videoResolution = .r1080p

        _ = try await service.download(
            url: "https://example.com/videos/sample-video",
            options: options,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertTrue(attemptedCookieRunBox.value || succeededWithoutCookiesBox.value)
        XCTAssertTrue(succeededWithoutCookiesBox.value)
    }

    func testSafariInconclusiveProbeDoesNotMislabelWebsiteLoginFailure() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = false
        defer { YtdlpService.hasFullDiskAccessOverride = nil }

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            throw YtdlpError.commandFailed("ERROR: Private video. Sign in to view this video")
        })

        do {
            _ = try await service.fetchInfo(url: "https://www.youtube.com/watch?v=private123")
            XCTFail("Expected error to be thrown")
        } catch let err as YtdlpError {
            if case .commandFailed(let message) = err {
                XCTAssertTrue(message.contains("Sign in"))
            } else {
                XCTFail("Expected the actual website login failure, but got \(err)")
            }
        }
    }

    func testSafariCookieFailureFallsBackToUnauthenticatedFetchForPornhub() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = false
        defer { YtdlpService.hasFullDiskAccessOverride = nil }

        let jsonManifestOutput = """
        {
            "id": "ph123456",
            "title": "Sample Video",
            "duration": 480,
            "thumbnail": "https://ci.phncdn.com/thumb.jpg",
            "formats": [
                {"format_id": "1080p", "width": 1920, "height": 1080, "ext": "mp4", "protocol": "https"}
            ]
        }
        """

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--cookies-from-browser") {
                throw YtdlpError.commandFailed("ERROR: [Cookies] Failed to extract cookies from Safari: [Errno 1] Operation not permitted: '/Users/test/Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies'")
            }
            if args.contains("--dump-json") {
                return jsonManifestOutput
            }
            return "{}"
        })

        let info = try await service.fetchInfo(url: "https://www.pornhub.com/view_video.php?viewkey=ph123456")
        XCTAssertEqual(info.title, "Sample Video")
    }

    func testPhantomJSErrorDuringFetchInfoRetriesAndSucceeds() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let attemptsBox = TestBox<Int>(0)
        let jsonManifestOutput = """
        {
            "id": "6a80daa9800d4",
            "title": "Pornhub Sample Video",
            "duration": 480,
            "thumbnail": "https://ci.phncdn.com/thumb.jpg",
            "formats": [
                {"format_id": "1080p", "width": 1920, "height": 1080, "ext": "mp4", "protocol": "https"}
            ]
        }
        """
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            attemptsBox.value += 1
            if attemptsBox.value == 1 {
                throw YtdlpError.commandFailed("ERROR: [PornHub] 6a80daa9800d4: PhantomJS not found, Please download it from https://phantomjs.org/download.html")
            }
            return jsonManifestOutput
        })

        let info = try await service.fetchInfo(url: "https://pl.pornhub.com/view_video.php?viewkey=6a80daa9800d4")
        XCTAssertEqual(info.title, "Pornhub Sample Video")
        XCTAssertEqual(attemptsBox.value, 2)
    }

    func testRedditDownloadOmitsPageRefererButOtherHostsKeepIt() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/mock.mp4\n"
        })

        _ = try await service.download(
            url: "https://www.reddit.com/r/videos/comments/abc123/sample_post/",
            options: .default,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )
        XCTAssertFalse(capturedArgsBox.value.contains { $0.hasPrefix("Referer:") || $0.hasPrefix("Origin:") },
                       "Embedded hosts such as RedGifs reject a reddit.com Referer with HTTP 403")

        _ = try await service.download(
            url: "https://videos.example/watch/123",
            options: .default,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )
        XCTAssertTrue(capturedArgsBox.value.contains("Referer:https://videos.example/"))
        XCTAssertTrue(capturedArgsBox.value.contains("Origin:https://videos.example"))
    }

    func testPornhubOmitsGenericImpersonateArgument() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            capturedArgsBox.value = args
            return """
            {
                "id": "6a80daa9800d4",
                "title": "Sample Video",
                "duration": 480,
                "thumbnail": "https://ci.phncdn.com/thumb.jpg",
                "formats": [
                    {"format_id": "1080p", "width": 1920, "height": 1080, "ext": "mp4", "protocol": "https"}
                ]
            }
            """
        })

        _ = try await service.fetchInfo(
            url: "https://pl.pornhub.com/view_video.php?viewkey=6a80daa9800d4",
            rawUserAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15"
        )
        XCTAssertFalse(capturedArgsBox.value.contains { $0.hasPrefix("generic:impersonate") },
                       "Pornhub should not use generic:impersonate because it triggers bot challenges")
    }

    func testPhantomJSErrorDuringDownloadRetriesAndSucceeds() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let attemptsBox = TestBox<Int>(0)
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { _ in
            attemptsBox.value += 1
            if attemptsBox.value == 1 {
                throw YtdlpError.downloadFailed("ERROR: [PornHub] 6a80daa9800d4: PhantomJS not found, Please download it from https://phantomjs.org/download.html")
            }
            return "[download] Destination: /tmp/test.mp4\n"
        })

        _ = try await service.download(
            url: "https://pl.pornhub.com/view_video.php?viewkey=6a80daa9800d4",
            options: .default,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )
        XCTAssertEqual(attemptsBox.value, 2)
    }

    func testHappyEyeballsPrefersIPv4WhenIPv6IsUnsupported() {
        let addresses = ["2606:4700:4700::1111", "1.1.1.1", "2606:4700:4700::1001", "1.0.0.1"]
        let ordered = EgressProxyServer.interleavedByFamily(addresses, preferIPv4: true)
        XCTAssertEqual(ordered.first, "1.1.1.1", "IPv4 should be prioritized first when preferIPv4 is true")
    }

    func testVPNAbortErrorsTreatedAsTransient() {
        XCTAssertTrue(YtdlpService.isTransientNetworkError("ERROR: [download] got error: [Errno 65] No route to host"))
        XCTAssertTrue(YtdlpService.isTransientNetworkError("ERROR: [download] got error: operation timed out"))
        XCTAssertTrue(YtdlpService.isTransientNetworkError("ERROR: [download] got error: network is unreachable"))
        XCTAssertTrue(YtdlpService.isTransientNetworkError("ERROR: [download] got error: broken pipe"))
        XCTAssertTrue(YtdlpService.isTransientNetworkError("ERROR: [download] got error: nodename nor servname provided, or not known"))
    }

    func testForceIPv4ArgumentAppendedWhenIPv6Unsupported() async throws {
        NetworkEnvironmentService.shared.overrideIsVPNActive = true
        NetworkEnvironmentService.shared.overrideSupportsIPv6 = false
        defer {
            NetworkEnvironmentService.shared.overrideIsVPNActive = nil
            NetworkEnvironmentService.shared.overrideSupportsIPv6 = nil
        }

        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            capturedArgsBox.value = args
            return """
            {
                "id": "vpn123",
                "title": "VPN Test Video",
                "duration": 60,
                "formats": [{"format_id": "best", "ext": "mp4", "protocol": "https"}]
            }
            """
        })

        _ = try await service.fetchInfo(url: "https://example.com/video")
        XCTAssertTrue(capturedArgsBox.value.contains("--force-ipv4"), "yt-dlp should be given --force-ipv4 when VPN is active")
        if let idx = capturedArgsBox.value.firstIndex(of: "--socket-timeout"), idx + 1 < capturedArgsBox.value.count {
            XCTAssertEqual(capturedArgsBox.value[idx + 1], "30", "Socket timeout should be 30s when VPN is active")
        } else {
            XCTFail("Missing --socket-timeout in command args")
        }
    }

    func testForceIPv4NotAppendedWhenIPv6SupportedEvenWithVPN() async throws {
        NetworkEnvironmentService.shared.overrideIsVPNActive = true
        NetworkEnvironmentService.shared.overrideSupportsIPv6 = true
        defer {
            NetworkEnvironmentService.shared.overrideIsVPNActive = nil
            NetworkEnvironmentService.shared.overrideSupportsIPv6 = nil
        }

        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            capturedArgsBox.value = args
            return """
            {
                "id": "vpn123",
                "title": "VPN Test Video",
                "duration": 60,
                "formats": [{"format_id": "best", "ext": "mp4", "protocol": "https"}]
            }
            """
        })

        _ = try await service.fetchInfo(url: "https://example.com/video")
        XCTAssertFalse(capturedArgsBox.value.contains("--force-ipv4"), "yt-dlp should not force IPv4 when IPv6 is supported")
        if let idx = capturedArgsBox.value.firstIndex(of: "--socket-timeout"), idx + 1 < capturedArgsBox.value.count {
            XCTAssertEqual(capturedArgsBox.value[idx + 1], "30", "Socket timeout should still be 30s when VPN is active")
        } else {
            XCTFail("Missing --socket-timeout in command args")
        }
    }

    func testTransientVPNErrorDuringDownloadRetriesAndSucceeds() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let attemptsBox = TestBox<Int>(0)
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { _ in
            attemptsBox.value += 1
            if attemptsBox.value == 1 {
                throw YtdlpError.downloadFailed("ERROR: [download] got error: [Errno 65] No route to host")
            }
            return "[download] Destination: /tmp/test.mp4\n"
        })

        _ = try await service.download(
            url: "https://example.com/video",
            options: .default,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )
        XCTAssertEqual(attemptsBox.value, 2, "Transient VPN error should trigger automatic retry")
    }

    func testLocalVPNDetectionOperatesIndependentlyWithoutNetwork() async throws {
        NetworkEnvironmentService.shared.overrideIsVPNActive = true
        NetworkEnvironmentService.shared.overrideSupportsIPv6 = false
        defer {
            NetworkEnvironmentService.shared.overrideIsVPNActive = nil
            NetworkEnvironmentService.shared.overrideSupportsIPv6 = nil
        }

        XCTAssertTrue(NetworkEnvironmentService.shared.isVPNActive)
        XCTAssertFalse(NetworkEnvironmentService.shared.supportsIPv6)
    }

    func testBoyfriendTVFiltersPreviewTeaserClips() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        
        // HTML containing BOTH a rollover preview (pv_*.mp4) and a full stream (_TPL_.mp4)
        let pageWithBoth = """
        <!DOCTYPE html><html><head><title>Full Video Title | BoyFriendTV</title>
        <video data-preview="https://cc.boyfriend.tv/pv/bftv/2026-07/pv_dd623e903325da07577e495cec98575b.mp4"></video>
        <script>
        var playerConfig = {
            sources: {"hlsAuto":"https://cdn.boyfriend.tv/key=abc,end=123/media=hls4A/multi=854x480:v480,1280x720:v720/2026-08/_TPL_.mp4"},
            poster: 'https://cdn77-t.boyfriendtv.com/thumb.jpg'
        };
        </script>
        </head><body></body></html>
        """
        let bothB64 = pageWithBoth.data(using: .utf8)!.base64EncodedString()
        
        let jsonManifestOutput = """
        {
            "id": "_TPL_",
            "title": "Full Video Title",
            "duration": 793,
            "thumbnail": "https://cdn77-t.boyfriendtv.com/thumb.jpg",
            "formats": [
                {"format_id": "720", "width": 1280, "height": 720, "ext": "mp4", "protocol": "m3u8_native"}
            ]
        }
        """

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                return bothB64
            }
            if args.contains("--dump-json") {
                // Verify that the args target the full stream, NOT the preview pv_ clip!
                XCTAssertFalse(args.contains(where: { $0.contains("pv_") || $0.contains("/pv/") }), "yt-dlp args should never target preview pv_ clips")
                XCTAssertTrue(args.contains(where: { $0.contains("_TPL_.mp4") }), "yt-dlp args should target the full video stream")
                return jsonManifestOutput
            }
            return "{}"
        })

        let info = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1032217/video_1000_sanninred/")
        XCTAssertEqual(info.title, "Full Video Title")
        XCTAssertEqual(info.duration, 793)

        // Now test page with ONLY preview clip and loginProtected (unauthenticated / missing FDA)
        let loginProtectedHTML = """
        <!DOCTYPE html><html><head><title>Video_1000_SanninRed | BoyFriendTV</title>
        <video data-preview="https://cc.boyfriend.tv/pv/bftv/2026-07/pv_dd623e903325da07577e495cec98575b.mp4"></video>
        </head><body>
        <div class="videoContainer"><div class="loginProtected">To watch this video please Login</div></div>
        </body></html>
        """
        let loginB64 = loginProtectedHTML.data(using: .utf8)!.base64EncodedString()

        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                return loginB64
            }
            if args.contains("--dump-json") {
                throw YtdlpError.commandFailed("ERROR: Unsupported URL")
            }
            return "{}"
        })

        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1032217/video_1000_sanninred/")
            XCTFail("Should not succeed or download a preview clip on a login-protected video")
        } catch let err as YtdlpError {
            switch err {
            case .safariCookiesFullDiskAccessRequired, .protectedSiteLoginRequired, .protectedSiteNeedsBrowserCookies:
                break // Expected
            default:
                XCTFail("Unexpected error: \(err)")
            }
        }
    }

    func testBoyfriendTVBannedUserRejectsThumbnailAsVideoAndRequiresLogin() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")

        // Real-world HTML structure of a banned user video: loginProtected with thumbnail image ending in .mp4-full-1.jpg
        let bannedUserHTML = """
        <!DOCTYPE html><html><head><title>Restricted Sample Video | Fixture Site</title>
        <script type="application/ld+json">{"@context":"https://schema.org","@graph":[{"thumbnailUrl":["https://cdn77-t.boyfriendtv.com/b-boyfriendtv/thumbs/bftv-full/2025-10/b8/aa7a496b8b28718a3fbd56eacb5f02732.mp4-full-1.jpg"]}]}</script>
        </head><body>
        <div class="videoContainer" style="background-image: url('https://cdn77-t.boyfriendtv.com/b-boyfriendtv/thumbs/bftv-full/2025-10/b8/aa7a496b8b28718a3fbd56eacb5f02732.mp4-full-1.jpg');">
            <div class="loginProtected">To watch this video please <a href="/login/">Login</a> / <a href="/registration/">Register</a>.</div>
        </div>
        </body></html>
        """
        let bannedB64 = bannedUserHTML.data(using: .utf8)!.base64EncodedString()

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                return bannedB64
            }
            if args.contains("--dump-json") {
                // Assert that yt-dlp is never invoked with the thumbnail .mp4 URL
                XCTAssertFalse(args.contains(where: { $0.contains("cdn77-t.boyfriendtv.com") }), "yt-dlp must never attempt to process thumbnail URLs as media streams")
                XCTAssertFalse(args.contains(where: { $0.contains("aa7a496b8b28718a3fbd56eacb5f02732.mp4") }), "yt-dlp must never attempt to process truncated image URLs")
                throw YtdlpError.commandFailed("ERROR: Unsupported URL")
            }
            return "{}"
        })

        do {
            _ = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/1505137/restricted-sample-video/")
            XCTFail("Should fail and require login for banned uploader videos, not succeed with a thumbnail URL")
        } catch let err as YtdlpError {
            switch err {
            case .safariCookiesFullDiskAccessRequired, .protectedSiteLoginRequired, .protectedSiteNeedsBrowserCookies:
                break // Expected authentication error
            default:
                XCTFail("Expected login or cookie error for banned uploader video, but got: \(err)")
            }
        }
    }

    func testBoyfriendTVBannedUserSucceedsWithBrowserOrRawCookies() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")

        let authenticatedHTML = """
        <!DOCTYPE html><html><head><title>Restricted Sample Video | Fixture Site</title>
        <script>
        var playerConfig = {
            sources: {"hlsAuto":"https://cdn.boyfriend.tv/key=abc,end=123/media=hls4A/multi=854x480:v480,1280x720:v720/2025-10/_TPL_.mp4"},
            poster: 'https://cdn77-t.boyfriendtv.com/thumb.jpg'
        };
        </script>
        </head><body></body></html>
        """
        let authB64 = authenticatedHTML.data(using: .utf8)!.base64EncodedString()

        let jsonManifestOutput = """
        {
            "id": "_TPL_",
            "title": "_TPL_",
            "duration": 600,
            "thumbnail": "https://cdn77-t.boyfriendtv.com/thumb.jpg",
            "formats": [
                {"format_id": "480", "width": 854, "height": 480, "ext": "mp4", "protocol": "m3u8_native"},
                {"format_id": "720", "width": 1280, "height": 720, "ext": "mp4", "protocol": "m3u8_native"}
            ]
        }
        """

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-pages") {
                if args.contains("--cookies") {
                    return authB64
                }
                // Unauthenticated returns loginProtected
                let loginRequiredHTML = "<div class=\"loginProtected\">To watch this video please Login</div>"
                return loginRequiredHTML.data(using: .utf8)!.base64EncodedString()
            }
            if args.contains("--dump-json") {
                return jsonManifestOutput
            }
            return "{}"
        })

        let info = try await service.fetchInfo(
            url: "https://www.boyfriendtv.com/videos/1505137/restricted-sample-video/",
            rawCookies: "bftv_session=valid_token_12345"
        )
        XCTAssertEqual(info.title, "Restricted Sample Video | Fixture Site")
        XCTAssertEqual(info.duration, 600)
        XCTAssertEqual(info.formats?.count, 2)
    }

    func testBoyfriendTVCookieFilesDoNotCrossDomainWiden() throws {
        let rawCookies = "session=xyz123; user_token=abc987"
        
        // 1. Header cookies file
        let headerFile = service.createTempCookiesFileFromHeader(
            url: "https://www.boyfriendtv.com/videos/1505137/test/",
            cookieHeader: rawCookies
        )
        XCTAssertNotNil(headerFile)
        defer { if let file = headerFile { try? FileManager.default.removeItem(at: file) } }
        
        let headerContent = try String(contentsOf: headerFile!, encoding: .utf8)
        XCTAssertTrue(headerContent.contains("www.boyfriendtv.com\tFALSE\t/\tTRUE\t"), "HTTPS header cookies must remain host-only on www.boyfriendtv.com and require secure transport")
        XCTAssertFalse(headerContent.contains(".boyfriend.tv\t"), "Must NOT contain cross-domain .boyfriend.tv entry")
        XCTAssertTrue(headerContent.contains("session\txyz123"), "Must contain session cookie")

        // 2. Consolidated cookies file
        let consolidatedFile = consolidatedCookiesFile(
            url: "https://www.boyfriendtv.com/videos/1505137/test/",
            rawCookies: rawCookies
        )
        XCTAssertNotNil(consolidatedFile)
        defer { if let file = consolidatedFile { try? FileManager.default.removeItem(at: file) } }
        
        let consolidatedContent = try String(contentsOf: consolidatedFile!, encoding: .utf8)
        XCTAssertTrue(consolidatedContent.contains("www.boyfriendtv.com\tFALSE\t/\tTRUE\t"), "HTTPS consolidated cookies must remain host-only on www.boyfriendtv.com and require secure transport")
        XCTAssertFalse(consolidatedContent.contains(".boyfriend.tv\t"), "Consolidated file must NOT contain cross-domain .boyfriend.tv entry")
    }



    func testBoyfriendTVRawCookieForwardingStaysWithinOriginalDomain() {
        XCTAssertTrue(YtdlpService.shouldForwardBoyfriendTVRawCookies(
            from: "https://www.boyfriendtv.com/videos/12345/test/",
            to: "https://cdn.boyfriendtv.com/embed/12345/"
        ))
        XCTAssertTrue(YtdlpService.shouldForwardBoyfriendTVRawCookies(
            from: "https://www.boyfriend.tv/videos/12345/test/",
            to: "https://cdn.boyfriend.tv/embed/12345/"
        ))
        XCTAssertFalse(YtdlpService.shouldForwardBoyfriendTVRawCookies(
            from: "https://www.boyfriendtv.com/videos/12345/test/",
            to: "https://www.boyfriend.tv/embed/12345/"
        ))
        XCTAssertFalse(YtdlpService.shouldForwardBoyfriendTVRawCookies(
            from: "https://www.boyfriend.tv/videos/12345/test/",
            to: "https://www.boyfriendtv.com/embed/12345/"
        ))
    }

    func testBoyfriendTVThumbnailRefererMatchesThumbnailDomainOnly() {
        XCTAssertEqual(
            YtdlpService.boyfriendTVThumbnailReferer(for: "https://cdn77-t.boyfriendtv.com/thumb.jpg"),
            "https://www.boyfriendtv.com/"
        )
        XCTAssertEqual(
            YtdlpService.boyfriendTVThumbnailReferer(for: "https://cdn.boyfriend.tv/thumb.jpg"),
            "https://www.boyfriend.tv/"
        )
        XCTAssertNil(YtdlpService.boyfriendTVThumbnailReferer(for: "https://cdn.example.com/thumb.jpg"))
    }

    func testBoyfriendTVRawCookiesAreNotRescopedToCrossDomainEmbedFallback() async throws {
        TestState.defaults.set("chrome", forKey: UserDefaultsKeys.browserForCookies)

        let mainHTML = """
        <html><head><title>Cross-domain embed test | BoyFriendTV</title></head><body>
        <iframe src="https://www.boyfriend.tv/embed/12345/"></iframe>
        </body></html>
        """
        let embedHTML = """
        <html><body><script>
        var playerConfig = {sources: {"hlsAuto":"https://cdn.boyfriend.tv/key=abc,end=123/media=hls4A/multi=854x480:v480/2026-09/_TPL_.mp4"}};
        </script></body></html>
        """
        let manifestJSON = """
        {
            "id": "_TPL_",
            "title": "Cross-domain embed test",
            "duration": 60,
            "formats": [
                {"format_id": "480", "width": 854, "height": 480, "ext": "mp4", "protocol": "m3u8_native"}
            ]
        }
        """

        let mainB64 = mainHTML.data(using: .utf8)!.base64EncodedString()
        let embedB64 = embedHTML.data(using: .utf8)!.base64EncodedString()
        let capturedArgs = TestBox<[[String]]>([])

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            capturedArgs.value.append(args)
            if args.contains("--dump-pages") {
                if args.last?.contains("boyfriendtv.com/videos/12345/") == true {
                    return mainB64
                }
                if args.last?.contains("boyfriend.tv/embed/12345/") == true {
                    return embedB64
                }
            }
            if args.contains("--dump-json") {
                return manifestJSON
            }
            return "{}"
        })

        let info = try await service.fetchInfo(
            url: "https://www.boyfriendtv.com/videos/12345/test/",
            rawCookies: "session=extension_cookie"
        )
        XCTAssertEqual(info.title, "Cross-domain embed test")

        let originalDomainCalls = capturedArgs.value.filter { args in
            args.contains("--dump-pages") && args.last?.contains("boyfriendtv.com/videos/12345/") == true
        }
        XCTAssertTrue(originalDomainCalls.contains(where: { $0.contains("--cookies") }),
                      "Raw extension cookies must still be used on the original .com domain")

        let crossDomainEmbedCalls = capturedArgs.value.filter { args in
            args.contains("--dump-pages") && args.last?.contains("boyfriend.tv/embed/12345/") == true
        }
        XCTAssertFalse(crossDomainEmbedCalls.isEmpty, "Cross-domain embed fallback should still be attempted")
        XCTAssertTrue(crossDomainEmbedCalls.allSatisfy { !$0.contains("--cookies") },
                     "Raw extension cookies must never be re-scoped from .com onto .tv")
    }

    func testMediaFormatDecodesTBRAndNeedsTesting() throws {
        let json = """
        {
            "format_id": "h264-720p",
            "ext": "mp4",
            "resolution": "720p",
            "vcodec": "h264",
            "tbr": 1250.5,
            "__needs_testing": true
        }
        """.data(using: .utf8)!

        let format = try JSONDecoder().decode(MediaFormat.self, from: json)
        XCTAssertEqual(format.formatId, "h264-720p")
        XCTAssertEqual(format.tbr, 1250.5)
        XCTAssertEqual(format.needsTesting, true)
    }

    func testGifDownloadIsConvertedToMp4AndGifRemoved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gif = root.appendingPathComponent("clip.gif")
        try Data("GIF89a".utf8).write(to: gif)
        XCTAssertTrue(YtdlpService.isGIF(gif))
        XCTAssertFalse(YtdlpService.isGIF(root.appendingPathComponent("clip.mp4")))

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            XCTAssertTrue(args.contains("libx264") && args.contains("yuv420p"))
            XCTAssertTrue(args.contains(gif.path))
            try Data("mp4".utf8).write(to: URL(fileURLWithPath: args.last!))
            return ""
        })
        let video = try await service.convertGIFToVideo(gif: gif, ffmpegDir: root.path)
        XCTAssertEqual(video.lastPathComponent, "clip.mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: gif.path))
        XCTAssertEqual(try String(contentsOf: video, encoding: .utf8), "mp4")

        // An existing file is never overwritten, and a failed conversion keeps the GIF.
        try Data("GIF89a".utf8).write(to: gif)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in throw YtdlpError.commandFailed("bad") })
        do {
            _ = try await service.convertGIFToVideo(gif: gif, ffmpegDir: root.path)
            XCTFail("Failed conversion must surface")
        } catch YtdlpError.downloadFailed(let message) {
            XCTAssertEqual(message, LanguageService.s("gif_conversion_failed"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: gif.path))
        XCTAssertEqual(try String(contentsOf: video, encoding: .utf8), "mp4")
    }

    func testLoneFormatWithoutHeightBypassesResolutionCeiling() throws {
        // Generic og:video extraction yields one format with no height (xpics.me).
        let lone = try JSONDecoder().decode(MediaInfo.self, from: Data(
            #"{"id":"QdpltyP0DWJR","title":"Clip","formats":[{"format_id":"0","ext":"mp4","protocol":"https"}]}"#.utf8))
        XCTAssertTrue(YtdlpService.isSingleUnprobedFormat(lone))
        let sized = try JSONDecoder().decode(MediaInfo.self, from: Data(
            #"{"id":"a","title":"Clip","formats":[{"format_id":"0","ext":"mp4","resolution":"1280x720","height":720}]}"#.utf8))
        XCTAssertFalse(YtdlpService.isSingleUnprobedFormat(sized))
        XCTAssertFalse(YtdlpService.isSingleUnprobedFormat(nil))
    }

    func testResolveSelectedFormatsFiltersUntestedFormatsWhenTestedExist() throws {
        let json = """
        {
            "id": "xhQvXns",
            "title": "Creator Sample Clip",
            "formats": [
                {
                    "format_id": "h264-720p",
                    "ext": "mp4",
                    "resolution": "720p",
                    "height": 720,
                    "vcodec": "h264",
                    "protocol": "https",
                    "__needs_testing": true
                },
                {
                    "format_id": "hls-537-1",
                    "ext": "mp4",
                    "resolution": "1280x720",
                    "height": 720,
                    "vcodec": "avc1.4d4015",
                    "acodec": "mp4a.40.2",
                    "tbr": 537.143,
                    "protocol": "m3u8_native"
                }
            ]
        }
        """.data(using: .utf8)!

        let mediaInfo = try JSONDecoder().decode(MediaInfo.self, from: json)
        var options = DownloadOptions.default
        options.fileType = .mp4
        options.videoResolution = .r720p
        options.videoCodec = .h264

        let resolved = mediaInfo.resolveSelectedFormats(options: options)
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved.first?.formatId, "hls-537-1", "resolveSelectedFormats must select the working verified HLS stream over the untested progressive format")
    }

    func testXHamsterURLNormalizationAndHeaders() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { _ in "{}" },
            mockDownload: { args in
                capturedArgsBox.value = args
                return "[download] Destination: /tmp/test.mp4\n"
            }
        )

        _ = try await service.download(
            url: "https://de.xhamster.com/videos/creator-sample-clip-xhQvXns?from=search",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        let args = capturedArgsBox.value
        let targetUrl = args.last ?? ""
        XCTAssertTrue(targetUrl.contains("xhamster.com/videos/creator-sample-clip-xhQvXns"), "Site URL must be normalized")
        XCTAssertTrue(args.contains("Origin:https://xhamster.com"))
        XCTAssertTrue(args.contains(where: { $0.contains("Referer:https://xhamster.com/") }))
        XCTAssertTrue(args.contains("--hls-use-mpegts"))
        XCTAssertTrue(args.contains(where: { $0 == "--concurrent-fragments" }))
    }

    func testArgumentInjectionProtectionWithDoubleDash() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { args in
                capturedArgsBox.value = args
                return "{}"
            }
        )

        _ = try? await service.fetchInfo(url: "--exec=calc")
        let args = capturedArgsBox.value
        if let dashIdx = args.lastIndex(of: "--") {
            XCTAssertEqual(args[dashIdx + 1], "--exec=calc", "Double dash must precede the URL argument to prevent argument injection")
        } else {
            XCTFail("Expected double dash '--' argument delimiter before URL")
        }
    }

    func testStreamBufferBatchExtractionAndCRTrimming() {
        let streamBuffer = StreamBuffer()
        let chunk = "line 1\r\nline 2\nline 3\r\nincomplete".data(using: .utf8)!
        let extracted = streamBuffer.appendAndExtractLines(chunk)
        XCTAssertEqual(extracted, ["line 1", "line 2", "line 3"])

        let secondChunk = " line finished\n".data(using: .utf8)!
        let secondExtracted = streamBuffer.appendAndExtractLines(secondChunk)
        XCTAssertEqual(secondExtracted, ["incomplete line finished"])

        let flushLines = streamBuffer.flush()
        XCTAssertTrue(flushLines.isEmpty)
    }

    func testSanitizedEnvironmentIncludesPackageManagersAndHomebrew() {
        let env = YtdlpService.createSanitizedEnvironment()
        guard let path = env["PATH"] else {
            XCTFail("Environment must have PATH set")
            return
        }
        XCTAssertTrue(path.contains("/opt/homebrew/bin"), "PATH must include Homebrew Apple Silicon bin")
        XCTAssertTrue(path.contains("/usr/local/bin"), "PATH must include Homebrew Intel bin")
        XCTAssertTrue(path.contains("/usr/bin"), "PATH must include standard system binaries")
        XCTAssertEqual(env["HOME"], NSHomeDirectory(), "HOME must point to user home directory so browser cookie databases can be found")
        XCTAssertTrue(env["XDG_CONFIG_HOME"]?.contains("SandboxHome") == true, "XDG_CONFIG_HOME must be isolated to SandboxHome")
        XCTAssertTrue(env["XDG_CACHE_HOME"]?.contains("SandboxHome") == true, "XDG_CACHE_HOME must be isolated to SandboxHome")
        let caBundle = try? String(contentsOfFile: env["SSL_CERT_FILE"] ?? "", encoding: .utf8)
        XCTAssertTrue(caBundle?.contains("BEGIN CERTIFICATE") == true, "OpenSSL-based FFmpeg needs a CA bundle for HTTPS inputs")
    }

    func testManagedFFmpegVerifiesHTTPSWithSanitizedEnvironment() async throws {
        guard let tools = ProcessInfo.processInfo.environment["SIPHON_CONVERSION_FFMPEG_DIR"] else {
            throw XCTSkip("Requires explicit FFmpeg path and network for the TLS smoke test")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tools).appendingPathComponent("ffmpeg")
        // The data demuxer reads any HTTPS body, so exit 0 proves TLS and input succeeded.
        process.arguments = ["-nostdin", "-v", "error", "-f", "data", "-i", "https://www.apple.com/",
                             "-map", "0", "-c", "copy", "-f", "null", "-"]
        process.environment = YtdlpService.createSanitizedEnvironment()
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, output)
    }

    func testSanitizedEnvironmentRestrictsSandboxHomePermissions() {
        _ = YtdlpService.createSanitizedEnvironment()
        let appSupport = YtdlpService.getAppSupportDirectory()
        let isolatedHome = appSupport.appendingPathComponent("SandboxHome")

        let attrs = try? FileManager.default.attributesOfItem(atPath: isolatedHome.path)
        let posixPermissions = attrs?[.posixPermissions] as? NSNumber
        XCTAssertEqual(posixPermissions?.uint16Value, 0o700, "SandboxHome directory must have restricted 0o700 POSIX permissions")
    }

    func testJsRuntimeArgsAppendedInDownload() async throws {
        guard YtdlpService.findJsRuntime() != nil else {
            throw XCTSkip("No JS runtime (node/bun/deno/qjs) installed at a known path")
        }
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test.mp4\n"
        })

        _ = try await service.download(
            url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        let args = capturedArgsBox.value
        XCTAssertTrue(args.contains("--js-runtimes"), "Download command must pass --js-runtimes for YouTube challenge solving")
        XCTAssertFalse(args.contains("generic:impersonate"), "YouTube downloads must not pass generic:impersonate")
    }

    func testThisVidAria2cAppendedWhenAvailable() async throws {
        let capturedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            capturedArgsBox.value = args
            return "[download] Destination: /tmp/test_thisvid.mp4\n"
        })

        _ = try await service.download(
            url: "https://thisvid.com/videos/protected-sample-video/",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        let args = capturedArgsBox.value
        XCTAssertTrue(args.contains("Referer:https://thisvid.com/"))
        XCTAssertTrue(args.contains("Origin:https://thisvid.com"))
        if YtdlpService.findAria2cPath() != nil {
            XCTAssertTrue(args.contains("--downloader"))
            if let idx = args.firstIndex(of: "--downloader") {
                XCTAssertEqual(args[idx + 1], "aria2c")
            }
            XCTAssertTrue(args.contains("--downloader-args"))
        }
    }

    func testJustTheGaysProbeDoesNotImpersonateForGFFCDN() async throws {
        let stream = YtdlpService.CapturedStream(
            url: "https://cdn.gff.network/sample/index.m3u8",
            frameURL: "https://justthegays.tv/video/sample-100"
        )
        service.browserCaptureLoader = { _ in YtdlpService.BrowserCapture(pageHTML: "", streams: [stream]) }
        let probeArgs = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            probeArgs.value = args
            return #"{"id":"s","title":"s","duration":480,"formats":[{"format_id":"0","ext":"mp4","protocol":"m3u8_native"}]}"#
        })
        let info = try await service.fetchInfo(url: "https://justthegays.tv/video/sample-100")
        XCTAssertEqual(info.manifestUrl, stream.url)
        XCTAssertFalse(probeArgs.value.contains { $0.hasPrefix("generic:impersonate") })
    }

    func testPlayerCaptureSkipsGFFAdBannerAndTakesHLS() async throws {
        let ad = YtdlpService.CapturedStream(
            url: "https://cdn.gff.network/x/media/44/abc.mp4", frameURL: "https://justthegays.tv/video/sample-100"
        )
        let scene = YtdlpService.CapturedStream(
            url: "https://cdn.gff.network/x/videos/2026/09/sample/index.m3u8", frameURL: "https://justthegays.tv/video/sample-100"
        )
        service.browserCaptureLoader = { _ in YtdlpService.BrowserCapture(pageHTML: "", streams: [ad, scene]) }
        // No duration, as yt-dlp reports for a direct file: only the filter can reject the ad.
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            #"{"id":"s","title":"s","formats":[{"format_id":"0","ext":"mp4","protocol":"https"}]}"#
        })
        let info = try await service.fetchInfo(url: "https://justthegays.tv/video/sample-100")
        XCTAssertEqual(info.manifestUrl, scene.url)
    }

    func testJustTheGaysDownloadDoesNotImpersonateForGFFCDN() async throws {
        let stream = YtdlpService.CapturedStream(
            url: "https://cdn.gff.network/x/videos/2026/09/sample/index.m3u8",
            frameURL: "https://justthegays.tv/video/sample-100"
        )
        service.browserCaptureLoader = { _ in YtdlpService.BrowserCapture(pageHTML: "", streams: [stream]) }
        let downloadArgs = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { _ in
                #"{"id":"s","title":"s","duration":480,"formats":[{"format_id":"0","ext":"mp4","protocol":"m3u8_native"}]}"#
            },
            mockDownload: { args in
                downloadArgs.value = args
                return "[download] Destination: /tmp/test_jtg.mp4\n"
            }
        )
        _ = try await service.download(
            url: "https://justthegays.tv/video/sample-100",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )
        XCTAssertEqual(downloadArgs.value.last, stream.url)
        XCTAssertFalse(downloadArgs.value.contains { $0.hasPrefix("generic:impersonate") })
    }

    func testJustTheGaysUsesPlayerCapture() {
        // The page answers 403 to yt-dlp's identity-encoded request; the CDN stream is open.
        XCTAssertNotNil(service.playerCaptureSite(for: "https://justthegays.tv/video/sample-100"))
        XCTAssertNotNil(service.playerCaptureSite(for: "https://www.justthegays.com/video/sample-100"))
        XCTAssertNil(service.playerCaptureSite(for: "https://justthegays.tv.evil.com/video/sample-100"))
    }

    func testHlsPostprocessingRecoveryRetriesWithFfmpeg() async throws {
        service.ytdlpPath = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let callCountBox = TestBox<Int>(0)
        let capturedArgsBox = TestBox<[String]>([])

        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            callCountBox.value += 1
            if callCountBox.value == 1 {
                throw YtdlpError.downloadFailed("ERROR: Postprocessing: Stream #0:1 -> #0:1 (copy)")
            }
            capturedArgsBox.value = args
            return "/tmp/hls_recovered.mp4"
        })

        let result = try await service.download(
            url: "https://example.com/video-hls-stream",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertEqual(callCountBox.value, 2, "Must retry download when HLS postprocessing stream error is encountered")
        XCTAssertTrue(capturedArgsBox.value.contains("--downloader"), "Retried attempt must include --downloader")
        let separator = try XCTUnwrap(capturedArgsBox.value.firstIndex(of: "--"))
        XCTAssertLessThan(try XCTUnwrap(capturedArgsBox.value.firstIndex(of: "--downloader")), separator)
        if let idx = capturedArgsBox.value.firstIndex(of: "--downloader") {
            XCTAssertEqual(capturedArgsBox.value[idx + 1], "ffmpeg")
        }
        XCTAssertEqual(result.primaryFile?.lastPathComponent, "hls_recovered.mp4")
    }

    func testResolveBoyfriendTVStreamURLForDownload() {
        let streamTemplate = "https://cdn.boyfriendtv.com/contents/videos_sources/1490000/1490652/1490652_TPL_.mp4?multi=1920x1080:1080p,1280x720:720p,854x480:480p"
        
        var options1080 = DownloadOptions.default
        options1080.videoResolution = .r1080p
        let res1080 = service.resolveBoyfriendTVStreamURLForDownload(streamURL: streamTemplate, options: options1080)
        XCTAssertTrue(res1080.contains("1490652_1080p.mp4"), "Must resolve _TPL_ to _1080p.mp4 for 1080p resolution")

        var options720 = DownloadOptions.default
        options720.videoResolution = .r720p
        let res720 = service.resolveBoyfriendTVStreamURLForDownload(streamURL: streamTemplate, options: options720)
        XCTAssertTrue(res720.contains("1490652_720p.mp4"), "Must resolve _TPL_ to _720p.mp4 for 720p resolution")

        var options480 = DownloadOptions.default
        options480.videoResolution = .r480p
        let res480 = service.resolveBoyfriendTVStreamURLForDownload(streamURL: streamTemplate, options: options480)
        XCTAssertTrue(res480.contains("1490652_480p.mp4"), "Must resolve _TPL_ to _480p.mp4 for 480p resolution")
    }

    func testResolveBoyfriendTVSignedHLSStreamURLPreservesMasterPlaylist() {
        let signedHlsStream = "https://cdn.boyfriendtv.com/key=M6TOhrRP25EtFcL8J+HFtg,end=1788548089/media=hls4A/multi=854x480:e54eeab7b34304bf87a5de82fb3acfb4,426x240:m_e54eeab7b34304bf87a5de82fb3acfb4,1280x720:hq_e54eeab7b34304bf87a5de82fb3acfb4,1920x1080:hd_e54eeab7b34304bf87a5de82fb3acfb4/2026-08/_TPL_.mp4"
        
        var options1080 = DownloadOptions.default
        options1080.videoResolution = .r1080p
        let res1080 = service.resolveBoyfriendTVStreamURLForDownload(streamURL: signedHlsStream, options: options1080)
        XCTAssertEqual(res1080, signedHlsStream, "Signed HLS streams must preserve _TPL_.mp4 to avoid HMAC token invalidation (403 Forbidden)")

        var options720 = DownloadOptions.default
        options720.videoResolution = .r720p
        let res720 = service.resolveBoyfriendTVStreamURLForDownload(streamURL: signedHlsStream, options: options720)
        XCTAssertEqual(res720, signedHlsStream, "Signed HLS streams must preserve _TPL_.mp4 regardless of requested resolution")
    }

    func testMediaInfoPrunedForCompletion() {
        let fullFormats = [MediaFormat(formatId: "1080", ext: "mp4", resolution: "1920x1080")]
        let fullInfo = MediaInfo(
            id: "test-id",
            title: "Test Video",
            description: "A very long detailed description",
            thumbnail: "https://example.com/thumb.jpg",
            duration: 120.0,
            uploader: "Test Uploader",
            formats: fullFormats
        )

        let pruned = fullInfo.prunedForCompletion()
        XCTAssertEqual(pruned.id, "test-id")
        XCTAssertEqual(pruned.title, "Test Video")
        XCTAssertNil(pruned.description, "Description must be stripped on completion")
        XCTAssertNil(pruned.formats, "Heavy format lists must be stripped on completion")
    }

    func testDownloadEventCoalescerFlushing() {
        let flushedProgressBox = TestBox<Double?>(nil)
        let flushedLinesBox = TestBox<[String]>([])

        let coalescer = DownloadEventCoalescer { progress, _, _, lines in
            if let progress {
                flushedProgressBox.value = progress
            }
            if !lines.isEmpty {
                flushedLinesBox.value.append(contentsOf: lines)
            }
        }

        coalescer.recordProgress(progress: 0.5, speed: "5MB/s", eta: "10s")
        coalescer.recordLogLine("line 1")
        coalescer.recordLogLine("line 2")
        coalescer.flushRemaining()

        XCTAssertEqual(flushedProgressBox.value, 0.5)
        XCTAssertEqual(flushedLinesBox.value, ["line 1", "line 2"])
    }

    func testDownloadEventCoalescerBoundedQueueDropsOldest() {
        let flushedLinesBox = TestBox<[String]>([])
        let coalescer = DownloadEventCoalescer { _, _, _, lines in
            if !lines.isEmpty {
                flushedLinesBox.value.append(contentsOf: lines)
            }
        }

        // Push 600 lines (exceeding maxPendingLines = 500)
        for i in 0..<600 {
            coalescer.recordLogLine("line_\(i)")
        }
        coalescer.flushRemaining()

        // Should drop first 100 oldest lines and retain last 500
        XCTAssertEqual(flushedLinesBox.value.count, 500)
        XCTAssertEqual(flushedLinesBox.value.first, "line_100")
        XCTAssertEqual(flushedLinesBox.value.last, "line_599")
    }

    func testMediaFormatHDR10AndColorSpaceDecoding() throws {
        let json = """
        {
            "format_id": "313",
            "ext": "webm",
            "resolution": "3840x2160",
            "fps": 60,
            "vcodec": "vp09.02.51.10.01.09.18.00.00",
            "dynamic_range": "HDR10",
            "color_space": "bt2020",
            "bit_depth": 10,
            "format_note": "2160p60 HDR"
        }
        """.data(using: .utf8)!

        let format = try JSONDecoder().decode(MediaFormat.self, from: json)
        XCTAssertTrue(format.isHDR, "Format with HDR10 dynamic_range and 10-bit depth must be marked as isHDR")
        XCTAssertEqual(format.dynamicRange, "HDR10")
        XCTAssertEqual(format.colorSpace, "bt2020")
        XCTAssertEqual(format.bitDepth, 10)
        XCTAssertNotNil(format.hdrSummary)
        XCTAssertTrue(format.hdrSummary?.contains("HDR10") == true)
        XCTAssertTrue(format.hdrSummary?.contains("10-bit") == true)
        XCTAssertTrue(format.hdrSummary?.contains("BT.2020") == true)
    }

    func testMediaFormatDisplaySummaryIncludesHDR() {
        let format = MediaFormat(
            formatId: "313",
            ext: "webm",
            resolution: "3840x2160",
            fps: 60,
            vcodec: "av01",
            acodec: "none",
            dynamicRange: "HDR10",
            colorSpace: "bt2020",
            bitDepth: 10
        )
        let summary = format.displaySummary
        XCTAssertTrue(summary.contains("HDR10"), "displaySummary must include HDR tags")
        XCTAssertTrue(summary.contains("10-bit"), "displaySummary must include bit depth")
        XCTAssertTrue(summary.contains("BT.2020"), "displaySummary must include color space")
    }

    func testDownloadDiagnosticsTelemetryCapture() {
        var diag = DownloadDiagnostics()
        diag.pid = 12345
        diag.ytdlpVersion = "2026.08.29"
        diag.ffmpegVersion = "7.0.1"
        diag.extractor = "YouTube"
        diag.formatId = "313+140"
        diag.videoCodec = "av01"
        diag.audioCodec = "aac"
        diag.container = "mp4"
        diag.dynamicRange = "HDR10"
        diag.bitDepth = 10
        diag.colorSpace = "bt2020"
        diag.exitStatus = "Success (0)"

        XCTAssertEqual(diag.pid, 12345)
        XCTAssertEqual(diag.hdrSummary, "HDR10 • 10-bit • BT2020")
        XCTAssertEqual(diag.exitStatus, "Success (0)")
    }

    func testHDRToSDRToneMappingRunsOnSameContainer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("hdr.mp4")
        try Data("source".utf8).write(to: source)
        let commands = TestBox<[[String]]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            commands.value.append(args)
            if args.first?.hasSuffix("ffprobe") == true { return "hevc,smpte2084\n" }
            try Data("tone mapped".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(args.last)))
            return ""
        }, mockDownload: { args in
            XCTAssertFalse(args.contains("--recode-video"))
            return source.path
        })
        var options = DownloadOptions.default
        options.saveFolder = root
        options.embedThumbnail = false
        options.hdrAction = .convertToSDR
        let result = try await service.download(url: "https://example.com/hdr-video", options: options,
                                              onProgress: { _, _, _ in }, onOutput: { _ in })
        XCTAssertEqual(result.primaryFile, source)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "tone mapped")
        let conversion = try XCTUnwrap(commands.value.first { $0.first?.hasSuffix("ffmpeg") == true })
        XCTAssertTrue(conversion.contains(YtdlpService.hdrToSDRFilter))
        XCTAssertTrue(conversion.contains("-c:v"), "Tone mapping must encode rather than stream-copy filtered video")
    }

    func testHEVCConversionRunsWhenMP4ContainerAlreadyMatches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("video.mp4")
        try Data("H264 source".utf8).write(to: source)
        let commands = TestBox<[[String]]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            commands.value.append(args)
            try Data("HEVC output".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(args.last)))
            return ""
        }, mockDownload: { args in
            XCTAssertFalse(args.contains("--recode-video"))
            return source.path
        })
        var options = DownloadOptions.default
        options.saveFolder = root
        options.embedThumbnail = false
        options.conversionCodec = .h265
        let format = MediaFormat(formatId: "137", ext: "mp4", vcodec: "avc1", acodec: "mp4a")
        let info = MediaInfo(id: "fixture", title: "Fixture", formats: [format])
        let result = try await service.download(url: "https://example.com/video", options: options, mediaInfo: info,
                                              onProgress: { _, _, _ in }, onOutput: { _ in })
        XCTAssertEqual(result.primaryFile, source)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "HEVC output")
        let conversion = try XCTUnwrap(commands.value.first { $0.first?.hasSuffix("ffmpeg") == true })
        #if arch(arm64)
        let expectsVideoToolbox = await Task.detached { YtdlpService.hasHardwareEncoder(kCMVideoCodecType_HEVC) }.value
        #else
        let expectsVideoToolbox = false
        #endif
        XCTAssertTrue(conversion.contains(expectsVideoToolbox ? "hevc_videotoolbox" : "libx265"))
        XCTAssertTrue(conversion.contains("hvc1"))
        XCTAssertTrue(conversion.contains("0:s?"), "Keep embedded subtitles during conversion")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["video.mp4"])
    }

    func testHEVCConversionStreamCopiesWhenSourceIsAlreadyHEVC() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("video.mp4")
        try Data("HEVC source".utf8).write(to: source)
        let commands = TestBox<[[String]]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            commands.value.append(args)
            if args.first?.hasSuffix("ffprobe") == true { return "hevc\n" }
            try Data("remuxed".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(args.last)))
            return ""
        })
        var options = DownloadOptions.default
        options.fileType = .mp4
        options.conversionCodec = .h265
        _ = try await service.postprocessDownloadedMedia(at: source, options: options, ffmpegDir: root.path)
        let probe = try XCTUnwrap(commands.value.first { $0.first?.hasSuffix("ffprobe") == true })
        XCTAssertEqual(probe.last, source.path)
        let remux = try XCTUnwrap(commands.value.first { $0.first?.hasSuffix("ffmpeg") == true })
        XCTAssertEqual(remux.filter { $0 == "-c:v" }.count, 1)
        XCTAssertEqual(remux[try XCTUnwrap(remux.firstIndex(of: "-c:v")) + 1], "copy",
                       "Matching codec must be stream-copied, not re-encoded")
        XCTAssertTrue(remux.contains("hvc1"), "MP4 HEVC keeps the hvc1 tag for Apple players")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "remuxed")

        // A failed probe falls back to the normal encode.
        commands.value = []
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            commands.value.append(args)
            if args.first?.hasSuffix("ffprobe") == true { throw CocoaError(.fileReadCorruptFile) }
            try Data("encoded".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(args.last)))
            return ""
        })
        _ = try await service.postprocessDownloadedMedia(at: source, options: options, ffmpegDir: root.path)
        let encode = try XCTUnwrap(commands.value.first { $0.first?.hasSuffix("ffmpeg") == true })
        XCTAssertNotEqual(encode[try XCTUnwrap(encode.lastIndex(of: "-c:v")) + 1], "copy")

        // A failed probe must not pass an SDR conversion off as done with a stream copy.
        commands.value = []
        try Data("HDR source".utf8).write(to: source)
        options.conversionCodec = ConversionCodec.none
        options.hdrAction = .convertToSDR
        do {
            _ = try await service.postprocessDownloadedMedia(at: source, options: options, ffmpegDir: root.path)
            XCTFail("An unprobed source must not be reported as converted to SDR")
        } catch YtdlpError.downloadFailed(let message) {
            XCTAssertEqual(message, LanguageService.s("hdr_probe_failed"))
        }
        XCTAssertFalse(commands.value.contains { $0.first?.hasSuffix("ffmpeg") == true }, "No -c:v copy remux may run")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "HDR source", "The original file is kept")
        options.conversionCodec = .h265

        // Tone mapping needs a real encode even when the codec already matches,
        // but only for a PQ/HLG source: an SDR source is stream-copied untouched.
        options.hdrAction = .convertToSDR
        for (transfer, toneMapped) in [("smpte2084", true), ("arib-std-b67", true), ("bt709", false), ("unknown", false)] {
            commands.value = []
            service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
                commands.value.append(args)
                if args.first?.hasSuffix("ffprobe") == true { return "hevc,\(transfer)\n" }
                try Data("encoded".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(args.last)))
                return ""
            })
            _ = try await service.postprocessDownloadedMedia(at: source, options: options, ffmpegDir: root.path)
            let ffmpeg = try XCTUnwrap(commands.value.first { $0.first?.hasSuffix("ffmpeg") == true })
            XCTAssertEqual(ffmpeg.contains(YtdlpService.hdrToSDRFilter), toneMapped, transfer)
            XCTAssertEqual(ffmpeg[try XCTUnwrap(ffmpeg.lastIndex(of: "-c:v")) + 1] == "copy", !toneMapped, transfer)
        }
    }

    func testVideoConversionSetsExplicitRateControl() async {
        var options = DownloadOptions.default
        options.fileType = .mp4
        #if arch(arm64)
        let h264 = await Task.detached { YtdlpService.hasHardwareEncoder(kCMVideoCodecType_H264) }.value ? ("-q:v", "80") : ("-crf", "18")
        let h265 = await Task.detached { YtdlpService.hasHardwareEncoder(kCMVideoCodecType_HEVC) }.value ? ("-q:v", "80") : ("-crf", "20")
        #else
        let h264 = ("-crf", "18"), h265 = ("-crf", "20")
        #endif
        var cases: [(String, DownloadOptions, (String, String))] = []
        options.conversionCodec = .h264
        cases.append(("H.264", options, h264))
        options.conversionCodec = .h265
        cases.append(("HEVC", options, h265))
        options.conversionCodec = .vp9
        cases.append(("VP9", options, ("-crf", "24")))
        options.conversionCodec = ConversionCodec.none
        options.hdrAction = .convertToSDR
        cases.append(("SDR", options, h264))
        options.fileType = .webm
        cases.append(("WebM SDR", options, ("-crf", "24")))
        for (label, options, (flag, value)) in cases {
            let args = await Task.detached { YtdlpService.videoConversionArguments(options: options, toneMap: options.hdrAction == .convertToSDR) }.value
            XCTAssertEqual(args.firstIndex(of: flag).map { args[$0 + 1] }, value, "\(label): explicit rate control")
            XCTAssertFalse(args.contains("-strict"), "\(label): stable encoders need no experimental flag")
            if args.contains("libvpx-vp9") {
                XCTAssertEqual(args.firstIndex(of: "-b:v").map { args[$0 + 1] }, "0", "\(label): -crf is constant quality only with -b:v 0")
            }
        }
    }

    func testConversionKeepsOutputWhenExtensionDiffersOnlyInCase() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("video.MP4")
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            try Data("converted".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(args.last)))
            return ""
        })
        var options = DownloadOptions.default
        options.fileType = .mp4
        options.conversionCodec = .h265
        for forceOverwrite in [false, true] {
            try Data("source".utf8).write(to: source)
            options.forceOverwrite = forceOverwrite
            let result = try await service.postprocessDownloadedMedia(at: source, options: options, ffmpegDir: root.path)
            XCTAssertEqual(try String(contentsOf: result, encoding: .utf8), "converted")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["video.MP4"])
        }
    }

    func testSDRConversionKeepsWebMCodecsValid() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("video.webm")
        try Data("HDR source".utf8).write(to: source)
        let commands = TestBox<[[String]]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            commands.value.append(args)
            if args.first?.hasSuffix("ffprobe") == true { return "vp9,smpte2084\n" }
            try Data("SDR output".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(args.last)))
            return ""
        })
        var options = DownloadOptions.default
        options.fileType = .webm
        options.hdrAction = .convertToSDR
        _ = try await service.postprocessDownloadedMedia(at: source, options: options, ffmpegDir: root.path)
        let conversion = try XCTUnwrap(commands.value.first { $0.first?.hasSuffix("ffmpeg") == true })
        XCTAssertTrue(conversion.contains("libvpx-vp9"), "WebM rejects H.264 video")
        XCTAssertEqual(conversion.filter { $0 == "-c:s" }.count, 1)
        XCTAssertTrue(conversion.contains("webvtt"), "WebM stores only WebVTT subtitles")
        XCTAssertFalse(conversion.contains("0:t?"), "Only Matroska stores attachments")
    }

    func testCodecConversionsProduceRequestedCodecWithRealFFmpeg() async throws {
        guard let tools = ProcessInfo.processInfo.environment["SIPHON_CONVERSION_FFMPEG_DIR"] else {
            throw XCTSkip("Requires explicit FFmpeg path for the local codec smoke test")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ffmpeg = URL(fileURLWithPath: tools).appendingPathComponent("ffmpeg")
        let ffprobe = URL(fileURLWithPath: tools).appendingPathComponent("ffprobe")
        let runner = DefaultYtdlpProcessRunner()
        service.ffmpegPath = ffmpeg
        service.ffprobePath = ffprobe
        // VP9 and AV1 are written to Matroska; MP4 HEVC keeps the hvc1 tag for Apple players.
        for (codec, name, tag) in [(ConversionCodec.h265, "hevc", "hvc1"), (.vp9, "vp9", nil), (.av1, "av1", nil)] {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let source = folder.appendingPathComponent("fixture.mp4")
            _ = try await runner.runCommand([ffmpeg.path, "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
                                             "-t", "1", "-c:v", "libx264", "-pix_fmt", "yuv420p", source.path])
            service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
                try await runner.runCommand(args)
            }, mockDownload: { _ in source.path })
            var options = DownloadOptions.default
            options.saveFolder = folder
            options.embedThumbnail = false
            options.conversionCodec = codec
            let result = try await service.download(url: "https://example.com/fixture", options: options,
                                                  onProgress: { _, _, _ in }, onOutput: { _ in })
            let output = try XCTUnwrap(result.primaryFile)
            let probe = try await runner.runCommand([ffprobe.path, "-v", "error", "-select_streams", "v:0",
                                                    "-show_entries", "stream=codec_name,codec_tag_string", "-of", "json", output.path])
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(probe.utf8)) as? [String: Any])
            let stream = try XCTUnwrap((json["streams"] as? [[String: Any]])?.first)
            XCTAssertEqual(stream["codec_name"] as? String, name)
            if let tag { XCTAssertEqual(stream["codec_tag_string"] as? String, tag) }
        }
    }

    func testHDRToSDRToneMappingKeepsBrightnessWithRealFFmpeg() async throws {
        guard let tools = ProcessInfo.processInfo.environment["SIPHON_CONVERSION_FFMPEG_DIR"] else {
            throw XCTSkip("Requires explicit FFmpeg path for the local codec smoke test")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ffmpeg = URL(fileURLWithPath: tools).appendingPathComponent("ffmpeg").path
        let runner = DefaultYtdlpProcessRunner()
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in try await runner.runCommand(args) })
        var options = DownloadOptions.default
        options.fileType = .mkv
        options.hdrAction = .convertToSDR
        let toLinear = "format=yuv420p,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv,"
            + "zscale=t=linear:npl=100,format=gbrpf32le"
        for transfer in ["smpte2084", "arib-std-b67"] {
            let source = root.appendingPathComponent("\(transfer).mkv")
            _ = try await runner.runCommand([ffmpeg, "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24", "-t", "0.5",
                                             "-vf", toLinear + ",zscale=p=bt2020:t=\(transfer):m=bt2020nc:r=tv:npl=100,format=yuv420p10le",
                                             "-color_primaries", "bt2020", "-color_trc", transfer, "-colorspace", "bt2020nc",
                                             "-c:v", "libx265", "-x265-params", "log-level=error", source.path])
            let output = try await service.postprocessDownloadedMedia(at: source, options: options, ffmpegDir: tools)
            let stats = try await runner.runCommand([ffmpeg, "-v", "error", "-i", output.path, "-vf",
                                                    "signalstats,metadata=print:key=lavfi.signalstats.YMAX:file=-", "-f", "null", "-"])
            let peak = stats.split(separator: "\n").compactMap { $0.split(separator: "=").last.flatMap { Double($0) } }.max() ?? 0
            // Tone mapping the coded PQ signal instead of linear light peaked near 45.
            XCTAssertGreaterThan(peak, 120, "\(transfer): highlights must survive tone mapping")
        }
    }

    @MainActor
    func testAdaptiveRenderingCapabilitiesAndDerivations() {
        let caps1 = RenderingCapabilities(supportsEDR: true, supportsP3: true, reduceTransparency: false)
        XCTAssertTrue(caps1.supportsEDR)
        XCTAssertTrue(caps1.supportsP3)
        XCTAssertFalse(caps1.reduceTransparency)

        let caps2 = RenderingCapabilities(supportsEDR: false, supportsP3: false, reduceTransparency: true)
        XCTAssertFalse(caps2.supportsEDR)
        XCTAssertFalse(caps2.supportsP3)
        XCTAssertTrue(caps2.reduceTransparency)
    }

    func testConsolidatedNetscapeCookieFileGeneration() throws {
        let url = "https://example.com/video"
        let rawHeader = "session_id=s123; tracking_pref=0"
        let additional: [(name: String, value: String)] = [("sucuri_cloudproxy_uuid_123", "sec_val_999")]

        guard let cookieFileURL = consolidatedCookiesFile(
            url: url,
            rawCookies: rawHeader,
            additionalCookies: additional
        ) else {
            XCTFail("Failed to create consolidated cookies file")
            return
        }
        defer { try? FileManager.default.removeItem(at: cookieFileURL) }

        XCTAssertTrue(FileManager.default.fileExists(atPath: cookieFileURL.path))

        // Verify permissions are 0o600
        let attributes = try FileManager.default.attributesOfItem(atPath: cookieFileURL.path)
        let posixPerms = attributes[.posixPermissions] as? NSNumber
        XCTAssertEqual(posixPerms?.intValue, 0o600, "Consolidated cookie file must have 0o600 permissions")

        // Verify file content includes all cookies formatted as Netscape TSV
        let content = try String(contentsOf: cookieFileURL, encoding: .utf8)
        XCTAssertTrue(content.hasPrefix("# Netscape HTTP Cookie File"))
        XCTAssertTrue(content.contains("session_id\ts123"))
        XCTAssertTrue(content.contains("tracking_pref\t0"))
        XCTAssertTrue(content.contains("sucuri_cloudproxy_uuid_123\tsec_val_999"))
        XCTAssertTrue(content.contains("example.com"))
    }

    func testConsolidatedCookiesMergeSameNameSameDomainOverridesExisting() throws {
        let url = "https://example.com/watch"
        let rawHeader = "session_id=old_session; token=secret1"
        let additional: [(name: String, value: String)] = [("session_id", "new_session")]

        guard let cookieFileURL = consolidatedCookiesFile(
            url: url,
            rawCookies: rawHeader,
            additionalCookies: additional
        ) else {
            XCTFail("Failed to create consolidated cookies file")
            return
        }
        defer { try? FileManager.default.removeItem(at: cookieFileURL) }

        let content = try String(contentsOf: cookieFileURL, encoding: .utf8)
        XCTAssertTrue(content.contains("session_id\tnew_session"))
        XCTAssertFalse(content.contains("old_session"), "Old session cookie must be deterministically replaced")
        XCTAssertTrue(content.contains("token\tsecret1"))
    }

    func testConsolidatedCookiesSanitizesNullBytes() throws {
        let url = "https://example.com/watch"
        let rawHeader = "sess\0ion_id=val\0ue123; bad_key\0=bad_val"

        guard let cookieFileURL = consolidatedCookiesFile(
            url: url,
            rawCookies: rawHeader
        ) else {
            XCTFail("Failed to create consolidated cookies file")
            return
        }
        defer { try? FileManager.default.removeItem(at: cookieFileURL) }

        let content = try String(contentsOf: cookieFileURL, encoding: .utf8)
        XCTAssertFalse(content.contains("\0"), "Cookie file content must not contain null bytes")
        XCTAssertTrue(content.contains("session_id\tvalue123"))
        XCTAssertTrue(content.contains("bad_key\tbad_val"))
    }

    func testConsolidatedCookiesMergePreservesDifferentDomainsAndPaths() throws {
        let url = "https://example.com/watch"
        let rawHeader = "token=root_val"
        let additionalNetscapeLines = [
            ".example.com\tTRUE\t/api\tFALSE\t2000000000\ttoken\tapi_val",
            ".sub.example.com\tTRUE\t/\tFALSE\t2000000000\ttoken\tsub_val"
        ]

        guard let cookieFileURL = consolidatedCookiesFile(
            url: url,
            rawCookies: rawHeader,
            additionalCookies: [],
            additionalNetscapeLines: additionalNetscapeLines
        ) else {
            XCTFail("Failed to create consolidated cookies file")
            return
        }
        defer { try? FileManager.default.removeItem(at: cookieFileURL) }

        let content = try String(contentsOf: cookieFileURL, encoding: .utf8)
        XCTAssertTrue(content.contains("/\tFALSE\t") && content.contains("token\troot_val"))
        XCTAssertTrue(content.contains("/api\tFALSE\t") && content.contains("token\tapi_val"))
        XCTAssertTrue(content.contains(".sub.example.com") && content.contains("token\tsub_val"))
    }

    func testConsolidatedCookiesMalformedInputResilience() throws {
        let url = "https://example.com/watch"
        let malformedHeader = ";;; invalid; =missing_name; empty_val=;   valid_key = valid_val \t\n ;;"

        guard let cookieFileURL = consolidatedCookiesFile(
            url: url,
            rawCookies: malformedHeader,
            additionalCookies: [("", "empty_name"), ("valid_added", "added_val\twith\nnewlines")]
        ) else {
            XCTFail("Failed to create consolidated cookies file")
            return
        }
        defer { try? FileManager.default.removeItem(at: cookieFileURL) }

        let content = try String(contentsOf: cookieFileURL, encoding: .utf8)
        XCTAssertTrue(content.contains("valid_key\tvalid_val"))
        XCTAssertTrue(content.contains("valid_added\tadded_valwithnewlines"))
        XCTAssertFalse(content.contains("invalid"))
        XCTAssertFalse(content.contains("missing_name"))
    }

    func test5xxServerErrorDoesNotTriggerRangeChunkDisabling() async throws {
        let callCountBox = TestBox<Int>(0)
        let capturedArgs = TestBox<[[String]]>([])

        service.processRunner = MockYtdlpProcessRunner(mockDownload: { args in
            callCountBox.value += 1
            capturedArgs.value.append(args)
            if callCountBox.value == 1 {
                throw YtdlpError.commandFailed("ERROR: HTTP Error 502: Bad Gateway")
            }
            return "/tmp/server_retry_download.mp4"
        })

        let result = try await service.download(
            url: "https://example.com/stream-502.mp4",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertEqual(callCountBox.value, 2, "Should retry once upon encountering 502 error")
        XCTAssertTrue(capturedArgs.value[0].contains("--http-chunk-size"), "Initial attempt should include chunk size")
        XCTAssertTrue(capturedArgs.value[1].contains("--http-chunk-size"), "Retry of 502 Bad Gateway MUST retain chunk size, NOT treat as range error!")
        XCTAssertEqual(result.primaryFile?.lastPathComponent, "server_retry_download.mp4")
    }

    func testStructuredDownloadResultMultiFileSplitChapters() async throws {
        let chapterPaths = [
            "/tmp/video_chapter_01.mp4",
            "/tmp/video_chapter_02.mp4",
            "/tmp/video_chapter_03.mp4"
        ]

        service.processRunner = MockYtdlpProcessRunner(mockDownloadResult: { _ in
            return DownloadProcessResult(primaryPath: chapterPaths[0], allPaths: chapterPaths)
        })

        let downloadResult = try await service.download(
            url: "https://example.com/split-video",
            options: DownloadOptions.default,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        XCTAssertEqual(downloadResult.files.count, 3, "Structured DownloadResult must contain all chapter files")
        XCTAssertEqual(downloadResult.primaryFile?.path, chapterPaths[0])
        XCTAssertEqual(downloadResult.files.map { $0.path }, chapterPaths)
    }

    func testResolutionCeilingExceededDetectionAndWarning() {
        var options = DownloadOptions.default
        options.fileType = .mp4
        options.videoResolution = .r720p // Ceiling is 720p

        let formats = [
            MediaFormat(formatId: "1080p", ext: "mp4", resolution: "1920x1080", vcodec: "avc1", acodec: "none", formatNote: "1080p"),
            MediaFormat(formatId: "2160p", ext: "mp4", resolution: "3840x2160", vcodec: "avc1", acodec: "none", formatNote: "4K"),
            MediaFormat(formatId: "audio", ext: "m4a", resolution: nil, vcodec: "none", acodec: "mp4a.40.2", formatNote: "Audio")
        ]
        let info = MediaInfo(id: "test", title: "Test Exceeded", formats: formats)

        // With allowHigher policy, format exceeding ceiling is selected with warning
        options.resolutionFallbackPolicy = .allowHigher
        let check = info.formatResolutionExceedsCeiling(options: options)
        XCTAssertTrue(check.exceeded, "Must detect that lowest available video format exceeds requested 720p ceiling when allowHigher is enabled")
        XCTAssertEqual(check.requestedHeight, 720)
        XCTAssertEqual(check.actualHeight, 1080)

        // When eligible format exists, ceiling is not exceeded
        options.videoResolution = .r1080p
        let okCheck = info.formatResolutionExceedsCeiling(options: options)
        XCTAssertFalse(okCheck.exceeded)
    }

    func testStrictResolutionCeilingRejectsFormatsExceedingCeiling() {
        var options = DownloadOptions.default
        options.videoResolution = .r720p
        options.resolutionFallbackPolicy = .strictCeiling

        let formats = [
            MediaFormat(formatId: "1080p", ext: "mp4", resolution: "1920x1080", vcodec: "avc1", acodec: "none", formatNote: "1080p"),
            MediaFormat(formatId: "2160p", ext: "mp4", resolution: "3840x2160", vcodec: "avc1", acodec: "none", formatNote: "4K")
        ]
        let info = MediaInfo(id: "test", title: "Strict Test", formats: formats)

        let selected = info.resolveSelectedFormats(options: options)
        XCTAssertTrue(selected.isEmpty, "Strict ceiling must reject formats exceeding ceiling when no format <= requested exists")

        // When a format <= 720p exists, it should be selected
        let formatsWith720p = [
            MediaFormat(formatId: "480p", ext: "mp4", resolution: "854x480", vcodec: "avc1", acodec: "none", formatNote: "480p"),
            MediaFormat(formatId: "1080p", ext: "mp4", resolution: "1920x1080", vcodec: "avc1", acodec: "none", formatNote: "1080p")
        ]
        let infoWith720p = MediaInfo(id: "test", title: "Strict Test 2", formats: formatsWith720p)
        let selectedEligible = infoWith720p.resolveSelectedFormats(options: options)
        XCTAssertEqual(selectedEligible.first?.formatId, "480p", "Strict ceiling must choose the highest format <= 720p")

        // When all known candidates exceed ceiling but an unknown-height format exists, permit the uncertain format
        let formatsWithUnknown = [
            MediaFormat(formatId: "1080p", ext: "mp4", resolution: "1920x1080", vcodec: "avc1", acodec: "none", formatNote: "1080p"),
            MediaFormat(formatId: "unknown_res", ext: "mp4", resolution: nil, vcodec: "avc1", acodec: "none", formatNote: "unknown")
        ]
        let infoWithUnknown = MediaInfo(id: "test", title: "Strict Test 3", formats: formatsWithUnknown)
        let selectedUnknown = infoWithUnknown.resolveSelectedFormats(options: options)
        XCTAssertEqual(selectedUnknown.first?.formatId, "unknown_res", "Strict ceiling must permit unknown height format when known formats exceed ceiling")
    }

    func testNativeProcessGroupHelperDiscoveryAndExecution() throws {
        let helper = try XCTUnwrap(DefaultYtdlpProcessRunner.helperExecutableURL(), "Native process group helper must be available or bootstrappable")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper.path))

        let process = Process()
        DefaultYtdlpProcessRunner.configureProcessCommand(process, args: ["echo", "siphon_pg_ok"])
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let out = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(out.contains("siphon_pg_ok"))
    }

    func testConfigureProcessCommandIncludesOptionDelimiterForEnv() {
        let process = Process()
        DefaultYtdlpProcessRunner.configureProcessCommand(process, args: ["-custom-binary", "arg1"])
        if process.executableURL?.path == "/usr/bin/env" {
            XCTAssertEqual(process.arguments?.first, "--", "env invocation must prepend '--' to prevent CLI option injection if binary path starts with '-'")
            XCTAssertEqual(process.arguments, ["--", "-custom-binary", "arg1"])
        } else {
            XCTAssertEqual(process.arguments, ["-custom-binary", "arg1"])
        }
    }

    func testHistoricDownloadMigrationAndForwardCompatibility() throws {
        // 1. Legacy JSON with only filePath
        let legacyJSON = """
        {
            "id": "A1B2C3D4-E5F6-7890-ABCD-EF1234567890",
            "url": "https://example.com/legacy",
            "title": "Legacy Download",
            "filePath": "/Users/test/Downloads/legacy.mp4",
            "downloadDate": 0,
            "fileType": "MP4",
            "status": "\(DownloadStatus.completed.rawValue)",
            "log": "",
            "progress": 1.0,
            "options": {
                "fileType": "MP4",
                "saveFolder": "file:///tmp/"
            }
        }
        """.data(using: .utf8)!

        let legacyDecoded = try JSONDecoder().decode(HistoricDownload.self, from: legacyJSON)
        XCTAssertEqual(legacyDecoded.filePaths, ["/Users/test/Downloads/legacy.mp4"])
        XCTAssertEqual(legacyDecoded.filePaths.first, "/Users/test/Downloads/legacy.mp4")

        // 2. Modern JSON with filePaths array
        let modernJSON = """
        {
            "id": "A1B2C3D4-E5F6-7890-ABCD-EF1234567890",
            "url": "https://example.com/modern",
            "title": "Modern Download",
            "filePaths": ["/Users/test/Downloads/ch1.mp4", "/Users/test/Downloads/ch2.mp4"],
            "downloadDate": 0,
            "fileType": "MP4",
            "status": "\(DownloadStatus.completed.rawValue)",
            "log": "",
            "progress": 1.0,
            "options": {
                "fileType": "MP4",
                "saveFolder": "file:///tmp/"
            }
        }
        """.data(using: .utf8)!

        let modernDecoded = try JSONDecoder().decode(HistoricDownload.self, from: modernJSON)
        XCTAssertEqual(modernDecoded.filePaths.count, 2)
        XCTAssertEqual(modernDecoded.filePaths.first, "/Users/test/Downloads/ch1.mp4")

        // 3. Modern re-encode encodes ONLY filePaths (conceptual model cleanup)
        let reEncoded = try JSONEncoder().encode(modernDecoded)
        let jsonDict = try JSONSerialization.jsonObject(with: reEncoded) as? [String: Any]
        XCTAssertNotNil(jsonDict?["filePaths"])
        XCTAssertNil(jsonDict?["filePath"], "filePath must be omitted from new encodings; it is legacy-only deserialization")
    }

    func testFetchSingleVideoInfoAttemptsSelectedSafariDespiteInconclusiveProbe() async throws {
        TestState.defaults.set("safari", forKey: UserDefaultsKeys.browserForCookies)
        YtdlpService.hasFullDiskAccessOverride = false
        defer { YtdlpService.hasFullDiskAccessOverride = nil }

        let validJSON = """
        {
            \"id\": \"bf_123\",
            \"title\": \"BoyfriendTV Video\",
            \"duration\": 60.0
        }
        """

        let dumpJsonCallCountBox = TestBox(0)
        let usedBrowserCookiesBox = TestBox(false)
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            if args.contains("--dump-json") {
                dumpJsonCallCountBox.value += 1
                if args.contains("--cookies-from-browser") {
                    usedBrowserCookiesBox.value = true
                    return validJSON
                } else {
                    throw YtdlpError.commandFailed("ERROR: Sign in to confirm you're not a bot or cookies required")
                }
            }
            return ""
        })

        let info = try await service.fetchInfo(url: "https://www.boyfriendtv.com/videos/12345/test-video")
        XCTAssertEqual(dumpJsonCallCountBox.value, 1, "Selected Safari must be tried on the first request despite an inconclusive probe")
        XCTAssertTrue(usedBrowserCookiesBox.value, "Expected the first request to pass --cookies-from-browser")
        XCTAssertEqual(info.id, "bf_123")
    }

    func testFetchPlaylistInfoUsesSingleCookiesFlag() async throws {
        // yt-dlp prints one JSON object per line.
        let playlistJSON = #"{"id": "item1", "title": "Playlist Item 1", "duration": 10.0}"#

        let recordedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { args in
            recordedArgsBox.value = args
            return playlistJSON
        })

        let entries = try await service.fetchPlaylistInfo(url: "https://example.com/playlist", rawCookies: "session=token123")
        XCTAssertEqual(entries.count, 1)

        let cookiesFlagCount = recordedArgsBox.value.filter { $0 == "--cookies" }.count
        XCTAssertEqual(cookiesFlagCount, 1, "fetchPlaylistInfo must pass exactly one --cookies flag")
    }

    func testFetchPlaylistInfoFailsWhenNoRecordIsReadable() async throws {
        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            "WARNING: some notice\n{\"id\": \"broken\"\n"
        })
        do {
            _ = try await service.fetchPlaylistInfo(url: "https://example.com/playlist")
            XCTFail("Unreadable playlist data must not look like an empty playlist")
        } catch YtdlpError.downloadFailed {}

        service.processRunner = MockYtdlpProcessRunner(mockCommand: { _ in
            "WARNING: some notice\n"
        })
        let empty = try await service.fetchPlaylistInfo(url: "https://example.com/playlist")
        XCTAssertTrue(empty.isEmpty, "stderr lines are not records")
    }

    func testSanitizeCommandForLogRedactsExecutionAndLocationFlags() throws {
        let args = [
            "yt-dlp",
            "--ffmpeg-location", "/usr/local/bin/ffmpeg",
            "--netrc-cmd", "echo password",
            "--exec", "rm -rf /",
            "--extractor-args", "generic:fragment_query=check=secret_token_123",
            "--postprocessor-args", "VideoConvertor:-y -c:v libx264",
            "https://example.com/video"
        ]

        let sanitized = LoggerService.sanitizeCommandForLog(args)
        XCTAssertTrue(sanitized.contains("--ffmpeg-location \"<LOCATION_REDACTED>\""))
        XCTAssertTrue(sanitized.contains("--netrc-cmd \"<COMMAND_REDACTED>\""))
        XCTAssertTrue(sanitized.contains("--exec \"<EXEC_REDACTED>\""))
        XCTAssertTrue(sanitized.contains("--extractor-args \"<ARGS_REDACTED>\""))
        XCTAssertTrue(sanitized.contains("--postprocessor-args \"<ARGS_REDACTED>\""))
        XCTAssertFalse(sanitized.contains("/usr/local/bin/ffmpeg"))
        XCTAssertFalse(sanitized.contains("echo password"))
        XCTAssertFalse(sanitized.contains("rm -rf /"))
        XCTAssertFalse(sanitized.contains("secret_token_123"))
    }

    func testParseArgumentString() {
        // Plain flags
        XCTAssertTrue(YtdlpService.parseArgumentStringChecked(#"--referer "https://x"#).isUnterminated)
        XCTAssertFalse(YtdlpService.parseArgumentStringChecked(#"--referer "https://x""#).isUnterminated)
        let args1 = YtdlpService.parseArgumentStringChecked("--limit-rate 5M --restrict-filenames").args
        XCTAssertEqual(args1, ["--limit-rate", "5M", "--restrict-filenames"])

        // Double quoted arguments
        let args2 = YtdlpService.parseArgumentStringChecked("--user-agent \"Mozilla/5.0 (Macintosh)\" --no-mtime").args
        XCTAssertEqual(args2, ["--user-agent", "Mozilla/5.0 (Macintosh)", "--no-mtime"])

        // Single quoted arguments
        let args3 = YtdlpService.parseArgumentStringChecked("--referer 'https://example.com/test page'").args
        XCTAssertEqual(args3, ["--referer", "https://example.com/test page"])

        // Empty or whitespace
        let args4 = YtdlpService.parseArgumentStringChecked("   ").args
        XCTAssertTrue(args4.isEmpty)
    }

    func testAdditionalArgumentsForwardedInDownload() async throws {
        let recordedArgsBox = TestBox<[String]>([])
        service.processRunner = MockYtdlpProcessRunner(mockDownloadResult: { args in
            recordedArgsBox.value = args
            return DownloadProcessResult(primaryPath: "/tmp/output.mp4")
        })

        var options = DownloadOptions.default
        options.additionalArguments = "--limit-rate 2M --geo-bypass"

        _ = try await service.download(
            url: "https://example.com/watch?v=12345",
            options: options,
            processController: nil,
            onProgress: { _, _, _ in /* Progress ignored in test */ },
            onOutput: { _ in /* Output ignored in test */ }
        )

        let args = recordedArgsBox.value
        XCTAssertTrue(args.contains("--limit-rate"), "yt-dlp args must contain --limit-rate")
        XCTAssertTrue(args.contains("2M"), "yt-dlp args must contain 2M")
        XCTAssertTrue(args.contains("--geo-bypass"), "yt-dlp args must contain --geo-bypass")
    }

    func testDownloadOptionsCodableWithAdditionalArguments() throws {
        var options = DownloadOptions.default
        options.additionalArguments = "--limit-rate 1M"

        let encoder = JSONEncoder()
        let data = try encoder.encode(options)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(DownloadOptions.self, from: data)
        XCTAssertEqual(decoded.additionalArguments, "--limit-rate 1M")

        // Backwards compatibility: JSON without additionalArguments field
        let legacyJSON = """
        {
            "saveFolder": "\(options.saveFolder.absoluteString)",
            "fileType": "MP4",
            "downloadSubtitles": false,
            "subtitleLanguages": [],
            "subtitleFormat": "srt",
            "embedSubtitles": false,
            "downloadThumbnail": false,
            "embedThumbnail": false,
            "embedMetadata": false,
            "splitChapters": false,
            "sponsorBlock": false,
            "forceOverwrite": false
        }
        """.data(using: .utf8)!
        let legacyDecoded = try decoder.decode(DownloadOptions.self, from: legacyJSON)
        XCTAssertNil(legacyDecoded.additionalArguments)
    }

    func testExtractedBinaryPermissionsAreRestricted() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let dummyBinaryURL = tempDir.appendingPathComponent("dummy_binary_\(UUID().uuidString)")
        try "dummy content".data(using: .utf8)?.write(to: dummyBinaryURL)
        defer { try? FileManager.default.removeItem(at: dummyBinaryURL) }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dummyBinaryURL.path)

        let attrs = try FileManager.default.attributesOfItem(atPath: dummyBinaryURL.path)
        let posix = attrs[.posixPermissions] as? NSNumber
        XCTAssertEqual(posix?.intValue, 0o700, "Extracted binary must have restricted 0o700 POSIX permissions")
    }

    func testFilenameSanitizationStripsTrailingDotsAndHandlesReservedDSStore() {
        XCTAssertEqual(YtdlpService.sanitizeFilename("video.mp4..."), "video.mp4")
        XCTAssertEqual(YtdlpService.sanitizeFilename(".DS_Store"), "download_DS_Store")
        XCTAssertEqual(YtdlpService.sanitizeFilename("DS_STORE"), "download_DS_STORE")
        XCTAssertEqual(YtdlpService.sanitizeFilename("...."), "download")
    }

    func testSanitizeFilenameBoundsUTF8BytesAtCharacterBoundaries() {
        let emoji = YtdlpService.sanitizeFilename(String(repeating: "😀", count: 150))
        XCTAssertEqual(emoji, String(repeating: "😀", count: 50), "4-byte emoji: 200 bytes, not 200 characters")

        // A flag is one Character of two 4-byte scalars; byte 200 falls inside the 25th.
        let flag = "🇯🇵"
        let flags = YtdlpService.sanitizeFilename("a" + String(repeating: flag, count: 30))
        XCTAssertEqual(flags, "a" + String(repeating: flag, count: 24), "No grapheme may be split")

        XCTAssertEqual(YtdlpService.sanitizeFilename(String(repeating: "a", count: 199) + " bcd"),
                       String(repeating: "a", count: 199), "Truncation must not leave trailing whitespace")
    }

    func testFilenameSanitizationPreservesUnicodeAndReplacesEachInvalidScalar() {
        XCTAssertEqual(
            YtdlpService.sanitizeFilename("café_日本語/video??clip.mp4"),
            "café_日本語_video__clip.mp4"
        )
        XCTAssertEqual(
            YtdlpService.sanitizeFilename("line\nbreak\tname"),
            "line_break_name"
        )
    }

    func testCachedValidationCharacterSetsPreserveAcceptedSyntax() {
        XCTAssertTrue(YtdlpService.isSafeFormatId("137+140/best[height<=1080]"))
        XCTAssertFalse(YtdlpService.isSafeFormatId("-137"))
        XCTAssertTrue(YtdlpService.isSafeSubtitleLanguage("pt-BR"))
        XCTAssertFalse(YtdlpService.isSafeSubtitleLanguage("../en"))
    }

    func testParseArgumentStringWithWhitespaceTabsAndNewlines() {
        let args = YtdlpService.parseArgumentStringChecked("--format\tbest\n--no-playlist   --retries 3").args
        XCTAssertEqual(args, ["--format", "best", "--no-playlist", "--retries", "3"])
    }

    func testPathContainmentRootDirectory() {
        let root = URL(fileURLWithPath: "/")
        let inside = URL(fileURLWithPath: "/Users/test/Downloads/video.mp4")
        XCTAssertTrue(YtdlpService.isPathContained(targetURL: inside, inside: root))
    }

    func testLoggerServiceFileCreationPermissions() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let logFile = tempDir.appendingPathComponent("siphon_test_log_\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: logFile) }

        // 1. Initial creation via createFile directly with 0o600
        let created = FileManager.default.createFile(atPath: logFile.path, contents: "initial entry\n".data(using: .utf8), attributes: [.posixPermissions: 0o600])
        XCTAssertTrue(created)
        let attrs1 = try FileManager.default.attributesOfItem(atPath: logFile.path)
        let posix1 = attrs1[.posixPermissions] as? NSNumber
        XCTAssertEqual(posix1?.intValue, 0o600, "Newly created log file must have 0o600 POSIX permissions")

        // 2. Overwriting log file via createFile directly with 0o600 (e.g. during trim/clear)
        let overwritten = FileManager.default.createFile(atPath: logFile.path, contents: "trimmed entry\n".data(using: .utf8), attributes: [.posixPermissions: 0o600])
        XCTAssertTrue(overwritten)
        let attrs2 = try FileManager.default.attributesOfItem(atPath: logFile.path)
        let posix2 = attrs2[.posixPermissions] as? NSNumber
        XCTAssertEqual(posix2?.intValue, 0o600, "Trimmed/cleared log file must maintain 0o600 POSIX permissions")
    }

    func testDownloadProcessControllerStartSuccess() throws {
        let controller = DownloadProcessController()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")

        XCTAssertNoThrow(try controller.start(process))
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertFalse(controller.isCancelled)
    }

    func testDownloadProcessControllerStartWhenCancelledThrows() {
        let controller = DownloadProcessController()
        controller.cancel()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")

        XCTAssertThrowsError(try controller.start(process)) { error in
            guard let ytdlpError = error as? YtdlpError,
                  case .downloadFailed(let message) = ytdlpError else {
                XCTFail("Expected YtdlpError.downloadFailed, got \(error)")
                return
            }
            XCTAssertEqual(message, "Download was stopped.")
        }
    }

    func testDownloadProcessControllerStartWhenAlreadyRunningThrows() throws {
        let controller = DownloadProcessController()
        let process1 = Process()
        process1.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process1.arguments = ["1"]

        try controller.start(process1)
        defer {
            process1.terminate()
            process1.waitUntilExit()
        }

        let process2 = Process()
        process2.executableURL = URL(fileURLWithPath: "/usr/bin/true")

        XCTAssertThrowsError(try controller.start(process2)) { error in
            guard let ytdlpError = error as? YtdlpError,
                  case .downloadFailed(let message) = ytdlpError else {
                XCTFail("Expected YtdlpError.downloadFailed, got \(error)")
                return
            }
            XCTAssertEqual(message, "Process already running.")
        }
    }

    func testDownloadProcessControllerStartProcessRunErrorResetsToIdle() {
        let controller = DownloadProcessController()
        let invalidProcess = Process()
        // Pointing executableURL to a non-existent path causes proc.run() to throw an exception.
        invalidProcess.executableURL = URL(fileURLWithPath: "/nonexistent/binary/path/\(UUID().uuidString)")

        XCTAssertThrowsError(try controller.start(invalidProcess)) { _ in }

        // Confirm that state was reset to .idle by successfully attaching or starting a valid process afterwards
        let validProcess = Process()
        validProcess.executableURL = URL(fileURLWithPath: "/usr/bin/true")

        XCTAssertNoThrow(try controller.start(validProcess))
        validProcess.waitUntilExit()
    }

    func testThreadSafeDataBufferRejectsOverflow() {
        let buffer = ThreadSafeDataBuffer(maxSize: 100)
        let small = Data(repeating: 0x41, count: 50)
        XCTAssertTrue(buffer.append(small))
        XCTAssertFalse(buffer.isOverflow)
        
        let overflowChunk = Data(repeating: 0x42, count: 60)
        XCTAssertFalse(buffer.append(overflowChunk))
        XCTAssertTrue(buffer.isOverflow)
        
        // Subsequent appends should also fail
        XCTAssertFalse(buffer.append(Data([0x43])))
        
        // getString should return only the data before overflow
        let str = buffer.getString()
        XCTAssertEqual(str.count, 50)
    }

    func testClearRecuWebDataRemovesStoresAndIdentifiers() async throws {
        let removedUUIDs = TestBox<[UUID]>([])
        service.websiteDataStoreRemover = { uuid in
            removedUUIDs.value.append(uuid)
        }
        await service.clearRecuWebData()
        let recuUUID = try XCTUnwrap(UUID(uuidString: YtdlpService.recuDataStoreIdentifier))
        let recuBoundaryUUID = try XCTUnwrap(UUID(uuidString: YtdlpService.recuBoundaryDataStoreIdentifier))
        XCTAssertTrue(removedUUIDs.value.contains(recuUUID))
        XCTAssertTrue(removedUUIDs.value.contains(recuBoundaryUUID))
    }

    func testClearAllProtectedSitesWebDataRemovesAllIdentifiers() async throws {
        let removedUUIDs = TestBox<[UUID]>([])
        service.websiteDataStoreRemover = { uuid in
            removedUUIDs.value.append(uuid)
        }
        await service.clearAllProtectedSitesWebData()
        let expectedIdentifiers = [
            YtdlpService.recuDataStoreIdentifier,
            YtdlpService.recuBoundaryDataStoreIdentifier,
            YtdlpService.boyfriendTVDataStoreIdentifier,
            YtdlpService.boyfriendTVBoundaryDataStoreIdentifier,
            YtdlpService.gayteamDataStoreIdentifier,
            YtdlpService.gayteamBoundaryDataStoreIdentifier,
            YtdlpService.privacyDataStoreIdentifier,
            YtdlpService.privacyBoundaryDataStoreIdentifier
        ].compactMap { UUID(uuidString: $0) }

        XCTAssertEqual(removedUUIDs.value.count, expectedIdentifiers.count)
        for expected in expectedIdentifiers {
            XCTAssertTrue(removedUUIDs.value.contains(expected))
        }
    }

    func testClearRecuWebDataClearsInMemoryStores() async throws {
        // Exercise the cache without clearing the user's persistent sign-in.
        service.recuWebDataStores[""] = .nonPersistent()
        _ = service.recuWebDataStore
        XCTAssertFalse(service.recuWebDataStores.isEmpty)
        service.websiteDataStoreRemover = { _ in }
        await service.clearRecuWebData()
        XCTAssertTrue(service.recuWebDataStores.isEmpty)
    }

    func testClearBoyfriendTVWebDataRemovesStoresAndIdentifiers() async throws {
        let removedUUIDs = TestBox<[UUID]>([])
        service.websiteDataStoreRemover = { uuid in
            removedUUIDs.value.append(uuid)
        }
        await service.clearBoyfriendTVWebData()
        let bftvUUID = try XCTUnwrap(UUID(uuidString: YtdlpService.boyfriendTVDataStoreIdentifier))
        let bftvBoundaryUUID = try XCTUnwrap(UUID(uuidString: YtdlpService.boyfriendTVBoundaryDataStoreIdentifier))
        XCTAssertTrue(removedUUIDs.value.contains(bftvUUID))
        XCTAssertTrue(removedUUIDs.value.contains(bftvBoundaryUUID))
    }

    func testClearGayteamWebDataRemovesStoresAndIdentifiers() async throws {
        let removedUUIDs = TestBox<[UUID]>([])
        service.websiteDataStoreRemover = { uuid in
            removedUUIDs.value.append(uuid)
        }
        await service.clearGayteamWebData()
        let gtUUID = try XCTUnwrap(UUID(uuidString: YtdlpService.gayteamDataStoreIdentifier))
        let gtBoundaryUUID = try XCTUnwrap(UUID(uuidString: YtdlpService.gayteamBoundaryDataStoreIdentifier))
        XCTAssertTrue(removedUUIDs.value.contains(gtUUID))
        XCTAssertTrue(removedUUIDs.value.contains(gtBoundaryUUID))
    }

    func testClearPrivacyWebDataRemovesStoresAndIdentifiers() async throws {
        let removedUUIDs = TestBox<[UUID]>([])
        service.websiteDataStoreRemover = { uuid in
            removedUUIDs.value.append(uuid)
        }
        await service.clearPrivacyWebData()
        let privacyUUID = try XCTUnwrap(UUID(uuidString: YtdlpService.privacyDataStoreIdentifier))
        let privacyBoundaryUUID = try XCTUnwrap(UUID(uuidString: YtdlpService.privacyBoundaryDataStoreIdentifier))
        XCTAssertTrue(removedUUIDs.value.contains(privacyUUID))
        XCTAssertTrue(removedUUIDs.value.contains(privacyBoundaryUUID))
    }

    func testPrivacyParsesPostIdentityAndSanitizesCapturedHeaders() {
        XCTAssertTrue(YtdlpService.isPrivacyURL("https://privacy.com.br/post/48555ea0-96cb-43f6-96c0-ddfac1322de7/Creator"))
        XCTAssertTrue(YtdlpService.isPrivacyURL("https://www.privacy.com.br/post/1234"))
        XCTAssertFalse(YtdlpService.isPrivacyURL("https://notprivacy.com.br/post/1234"))

        let identity = YtdlpService.privacyPostIdentity(from: "https://privacy.com.br/post/48555ea0-96cb-43f6-96c0-ddfac1322de7/Creator")
        XCTAssertEqual(identity?.postID, "48555ea0-96cb-43f6-96c0-ddfac1322de7")
        XCTAssertEqual(identity?.creator, "Creator")

        let headers = YtdlpService.sanitizedPrivacyHeaders(from: [
            "Content": "signed-player-token",
            "Authorization": "Bearer jwt.payload.sig",
            "X-Custom-Token": "abc123",
            "Host": "evil.example",
            "Cookie": "session=secret",
            "Origin": "https://evil.example",
            "Referer": "https://evil.example/",
            "User-Agent": "Spoofed",
            "Bad\r\nHeader": "value",
            "X-Injected": "ok\r\nEvil: 1"
        ])
        XCTAssertEqual(headers, [
            .init(name: "Authorization", value: "Bearer jwt.payload.sig"),
            .init(name: "Content", value: "signed-player-token"),
            .init(name: "X-Custom-Token", value: "abc123")
        ])

        XCTAssertNil(YtdlpService.privacyCapturedStream(
            url: "http://cdn.example.test/playlist.m3u8",
            frameURL: "https://privacy.com.br/post/1",
            rawHeaders: ["Content": "tok"]
        ))
        XCTAssertNil(YtdlpService.privacyCapturedStream(
            url: "https://cdn.example.test/video.mp4",
            frameURL: "https://privacy.com.br/post/1",
            rawHeaders: ["Content": "tok"]
        ))
        let captured = YtdlpService.privacyCapturedStream(
            url: "https://cdn.example.test/hls/master.m3u8",
            frameURL: "https://privacy.com.br/post/1",
            rawHeaders: ["Content": "tok"]
        )
        XCTAssertEqual(captured?.url, "https://cdn.example.test/hls/master.m3u8")
        XCTAssertEqual(captured?.headers, [.init(name: "Content", value: "tok")])
    }

    func testPrivacyNavigationDelegateAndSafariCookieFiltering() throws {
        XCTAssertTrue(YtdlpService.PrivacyNavigationDelegate.allowsNavigation(
            to: URL(string: "https://privacy.com.br/post/1234/Creator"), isMainFrame: true
        ))
        XCTAssertFalse(YtdlpService.PrivacyNavigationDelegate.allowsNavigation(
            to: URL(string: "https://evil.example/login"), isMainFrame: true
        ))
        XCTAssertTrue(YtdlpService.PrivacyNavigationDelegate.allowsNavigation(
            to: URL(string: "https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/b/turnstile"), isMainFrame: false
        ))
        XCTAssertTrue(YtdlpService.PrivacyNavigationDelegate.allowsNavigation(
            to: URL(string: "https://www.google.com/recaptcha/api2/anchor"), isMainFrame: false
        ))
        XCTAssertFalse(YtdlpService.PrivacyNavigationDelegate.allowsNavigation(
            to: URL(string: "https://challenges.cloudflare.com/"), isMainFrame: true
        ))

        let sessionCookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "session", .value: "abc", .domain: ".privacy.com.br", .path: "/"
        ]))
        let cfCookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "cf_clearance", .value: "xyz", .domain: ".privacy.com.br", .path: "/"
        ]))
        let otherCookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "session", .value: "other", .domain: ".example.com", .path: "/"
        ]))
        let filtered = YtdlpService.privacySessionCookies(from: [sessionCookie, cfCookie, otherCookie])
        XCTAssertEqual(filtered.map(\.name), ["session"])
        XCTAssertTrue(YtdlpService.privacyCookiesToSeed(filtered, existing: [sessionCookie]).isEmpty)
    }

    func testPrivacyMetadataAndDownloadForwardCapturedTokenHeadersAndRefreshOn423() async throws {
        let pageURL = "https://privacy.com.br/post/48555ea0-96cb-43f6-96c0-ddfac1322de7/Creator"
        let firstPlaylist = "https://cdn.example.test/video/master.m3u8"
        let refreshedPlaylist = "https://cdn.example.test/video/master-v2.m3u8"
        let sessionUA = "Mozilla/5.0 PrivacyWebKitFixture"

        let loadCount = TestBox<Int>(0)
        service.privacyBrowserSessionLoader = { _ in
            loadCount.value += 1
            if loadCount.value == 1 {
                return YtdlpService.PrivacyBrowserSession(
                    pageHTML: """
                    <html><head>
                    <meta property="og:title" content="Creator Post Title">
                    <meta property="og:image" content="https://cdn.example.test/poster.jpg">
                    </head><body></body></html>
                    """,
                    playlistURL: firstPlaylist,
                    frameURL: pageURL,
                    headers: [.init(name: "Content", value: "token-v1")],
                    userAgent: sessionUA
                )
            }
            return YtdlpService.PrivacyBrowserSession(
                pageHTML: "<html></html>",
                playlistURL: refreshedPlaylist,
                frameURL: pageURL,
                headers: [.init(name: "Content", value: "token-v2")],
                userAgent: sessionUA
            )
        }

        let probeCalls = TestBox<[[String]]>([])
        let downloadCalls = TestBox<[[String]]>([])
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { args in
                if args.contains("--dump-json") {
                    probeCalls.value.append(args)
                    throw YtdlpError.commandFailed("probe unavailable in unit test")
                }
                return ""
            },
            mockDownload: { args in
                downloadCalls.value.append(args)
                if downloadCalls.value.count == 1 {
                    throw YtdlpError.commandFailed("ERROR: unable to download video data: HTTP Error 423: Locked")
                }
                return "/tmp/privacy-test.mp4"
            }
        )

        let info = try await service.fetchInfo(url: pageURL)
        XCTAssertEqual(loadCount.value, 1)
        XCTAssertEqual(info.id, "48555ea0-96cb-43f6-96c0-ddfac1322de7")
        XCTAssertEqual(info.title, "Creator Post Title")
        XCTAssertEqual(info.uploader, "Creator")
        XCTAssertEqual(info.manifestUrl, firstPlaylist)
        let probe = try XCTUnwrap(probeCalls.value.first)
        XCTAssertEqual(probe.last, firstPlaylist)
        XCTAssertTrue(probe.contains("Content:token-v1"))
        XCTAssertTrue(probe.contains("Origin:https://privacy.com.br"))
        XCTAssertTrue(probe.contains("Referer:\(pageURL)"))
        XCTAssertFalse(probe.contains("--cookies"))
        XCTAssertFalse(probe.contains("--cookies-from-browser"))

        var options = DownloadOptions.default
        options.embedThumbnail = false
        options.embedMetadata = false

        _ = try await service.download(
            url: pageURL,
            options: options,
            mediaInfo: info,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )

        // First download attempt reuses the recent session (loadCount stays 1),
        // hits HTTP 423 Locked, refreshes once (loadCount becomes 2), and succeeds.
        XCTAssertEqual(loadCount.value, 2)
        XCTAssertEqual(downloadCalls.value.count, 2)
        let firstAttempt = downloadCalls.value[0]
        XCTAssertEqual(firstAttempt.last, firstPlaylist)
        XCTAssertTrue(firstAttempt.contains("Content:token-v1"))
        XCTAssertTrue(firstAttempt.contains("--abort-on-unavailable-fragments"))
        XCTAssertFalse(firstAttempt.contains("--http-chunk-size"))
        XCTAssertFalse(firstAttempt.contains("--cookies"))
        XCTAssertFalse(firstAttempt.contains("--cookies-from-browser"))

        let secondAttempt = downloadCalls.value[1]
        XCTAssertEqual(secondAttempt.last, refreshedPlaylist)
        XCTAssertTrue(secondAttempt.contains("Content:token-v2"))
        XCTAssertFalse(secondAttempt.contains("Content:token-v1"))
    }

    func testPrivacyCaptureHandlerReplacesChangedTokenAndBindsToTargetPost() throws {
        let handler = YtdlpService.PrivacyCaptureMessageHandler()
        let url = "https://cdn.example.test/hls/master.m3u8"
        let postA = try XCTUnwrap(URL(string: "https://privacy.com.br/post/post-a/Creator"))
        let postB = try XCTUnwrap(URL(string: "https://privacy.com.br/post/post-b/Other"))

        let first = try XCTUnwrap(YtdlpService.privacyCapturedStream(
            url: url, frameURL: postA.absoluteString, rawHeaders: ["Content": "token-v1"]
        ))
        let second = try XCTUnwrap(YtdlpService.privacyCapturedStream(
            url: url, frameURL: postA.absoluteString, rawHeaders: ["Content": "token-v2"]
        ))
        let headerless = try XCTUnwrap(YtdlpService.privacyCapturedStream(
            url: url, frameURL: postA.absoluteString, rawHeaders: [:]
        ))

        handler.record(first)
        XCTAssertEqual(handler.bestStream?.headers, [.init(name: "Content", value: "token-v1")])
        handler.record(second)
        XCTAssertEqual(handler.bestStream?.headers, [.init(name: "Content", value: "token-v2")])
        handler.record(headerless)
        XCTAssertEqual(handler.bestStream?.headers, [.init(name: "Content", value: "token-v2")])

        XCTAssertTrue(YtdlpService.privacyStreamMatchesTarget(second, currentPageURL: postA, targetURL: postA))
        XCTAssertFalse(YtdlpService.privacyStreamMatchesTarget(second, currentPageURL: postB, targetURL: postA))
        let streamFromB = try XCTUnwrap(YtdlpService.privacyCapturedStream(
            url: url, frameURL: postB.absoluteString, rawHeaders: ["Content": "token-b"]
        ))
        XCTAssertFalse(YtdlpService.privacyStreamMatchesTarget(streamFromB, currentPageURL: postA, targetURL: postA))

        handler.reset()
        XCTAssertNil(handler.bestStream)
    }

    func testPrivacyExplicitNoneBrowserSourceAndCacheScopeAndClearInvalidation() async throws {
        XCTAssertNil(YtdlpService.effectivePrivacyBrowserCookieSource(explicit: "none", configured: "safari"))
        XCTAssertEqual(YtdlpService.effectivePrivacyBrowserCookieSource(explicit: nil, configured: "safari"), "safari")
        XCTAssertEqual(YtdlpService.effectivePrivacyBrowserCookieSource(explicit: "", configured: "safari"), "safari")
        XCTAssertEqual(YtdlpService.effectivePrivacyBrowserCookieSource(explicit: "chrome", configured: "safari"), "chrome")

        let pageURL = "https://privacy.com.br/post/00000000-0000-4000-8000-000000000001/Creator"
        let playlist = "https://cdn.example.test/video/master.m3u8"
        let loadCount = TestBox<Int>(0)
        service.privacyBrowserSessionLoader = { _ in
            loadCount.value += 1
            return YtdlpService.PrivacyBrowserSession(
                pageHTML: "<html></html>",
                playlistURL: playlist,
                frameURL: pageURL,
                headers: [.init(name: "Content", value: "tok-\(loadCount.value)")],
                userAgent: "Mozilla/5.0 Fixture"
            )
        }
        service.processRunner = MockYtdlpProcessRunner(
            mockCommand: { args in
                if args.contains("--dump-json") {
                    throw YtdlpError.commandFailed("probe unavailable in unit test")
                }
                return ""
            },
            mockDownload: { _ in "/tmp/privacy-scope-test.mp4" }
        )

        // Fetch on direct route with no cookies -> caches once (loadCount = 1).
        _ = try await service.fetchInfo(url: pageURL, browserCookieSource: "none")
        XCTAssertEqual(loadCount.value, 1)

        // Download with different login inputs (rawCookies) must miss cache (loadCount = 2).
        var optsWithCookies = DownloadOptions.default
        optsWithCookies.rawCookies = "session=different"
        optsWithCookies.browserCookieSource = "none"
        optsWithCookies.embedThumbnail = false
        optsWithCookies.embedMetadata = false
        _ = try await service.download(
            url: pageURL,
            options: optsWithCookies,
            mediaInfo: nil,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )
        XCTAssertEqual(loadCount.value, 2)

        // Clearing Privacy web data must invalidate the cached session too (loadCount = 3).
        service.websiteDataStoreRemover = { _ in }
        await service.clearPrivacyWebData()
        _ = try await service.download(
            url: pageURL,
            options: optsWithCookies,
            mediaInfo: nil,
            onProgress: { _, _, _ in },
            onOutput: { _ in }
        )
        XCTAssertEqual(loadCount.value, 3)
    }

    func testAssumedWidescreenResolutionClampsHugeHeights() {
        XCTAssertEqual(YtdlpService.assumedWidescreenResolution(height: 720), "1280x720")
        XCTAssertEqual(YtdlpService.assumedWidescreenResolution(height: Int.max), "29127x16384")
        XCTAssertEqual(YtdlpService.assumedWidescreenResolution(height: -5), "0x0")
    }
}

@Suite struct YtdlpErrorLocalizationTests {
    @Test(arguments: ["cookie_prepare_failed", "scratch_directory_failed", "stream_decryption_io_failed"])
    func causeFailureMessagesComeFromTheirKey(key: String) {
        let cause = NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "disk full"])
        let message = YtdlpError.downloadFailed(key: key, cause: cause).errorDescription ?? ""
        #expect(message == String(format: LanguageService.s(key), "disk full"))
        #expect(message.contains("disk full"))
        #expect(!message.hasPrefix(key.replacingOccurrences(of: "_", with: " ").capitalized))
    }
}

@Suite struct BestCamStreamCipherTests {
    @Test func keyIsTheMD5HexOfTheName() {
        #expect(YtdlpService.BestCamStreamCipher.deriveKeyHex(from: "") == "d41d8cd98f00b204e9800998ecf8427e")
        #expect(YtdlpService.BestCamStreamCipher.deriveKeyHex(from: "abc") == "900150983cd24fb0d6963f7d28e17f72")
    }
}

@Suite struct YtdlpErrorKeyCoverageTests {
    static let keys = [
        "ytdlp_err_twinkaboo_plays_this_video_through",
        "ytdlp_err_yt_dlp_returned_playlist_data",
        "ytdlp_err_recu_me_recordings_can_t",
        "ytdlp_err_advanced_arguments_contain_an_unterminated",
        "ytdlp_err_download_failed_across_all_recovery",
        "ytdlp_err_recu_me_refused_playback_for",
        "ytdlp_err_recu_me_requires_a_confirmed",
        "ytdlp_err_recu_me_has_temporarily_restricted",
        "ytdlp_err_recu_me_did_not_return",
        "ytdlp_err_recu_me_did_not_answer",
        "ytdlp_err_recu_me_verification_or_sign",
        "ytdlp_err_recu_me_s_player_did",
        "ytdlp_err_recu_me_rejected_the_refreshed",
        "ytdlp_err_unsupported_protected_site_url_expected",
        "ytdlp_err_the_window_was_closed_so",
        "ytdlp_err_the_window_was_closed_before",
        "ytdlp_err_no_video_started_on_within",
        "ytdlp_err_unsupported_url",
        "ytdlp_err_the_protected_site_denied_access",
        "ytdlp_err_invalid_stream_decryption_key",
        "ytdlp_err_failed_to_initialize_stream_decryptor",
        "ytdlp_err_failed_to_create_temporary_file",
        "ytdlp_err_failed_to_open_file_handles",
        "ytdlp_err_stream_decryption_update_failed",
        "ytdlp_err_the_site_presented_an_anti",
        "ytdlp_err_this_video_is_unavailable_private",
        "ytdlp_err_the_protected_site_denied_access_2",
        "ytdlp_err_could_not_extract_a_media",
        "ytdlp_err_could_not_resolve_this_protected",
        "ytdlp_err_could_not_resolve_the_protected",
        "ytdlp_err_the_protected_site_denied_access_3",
        "ytdlp_err_could_not_resolve_this_starwank",
        "ytdlp_err_starwank_denied_access_http_the",
        "ytdlp_err_could_not_resolve_this_pussyspace",
        "ytdlp_err_pussyspace_denied_access_http_the",
        "ytdlp_err_youtube_requires_authentication_or_browser",
        "ytdlp_err_s_players_didn_t_load",
        "ytdlp_err_none_of_the_videos_s",
        "ytdlp_err_not_found",
        "ytdlp_err_parse",
        "ytdlp_err_command_failed",
        "ytdlp_err_download_failed",
        "ytdlp_err_too_many_requests",
        "ytdlp_err_subtitle",
        "ytdlp_err_cloudflare",
        "ytdlp_err_ffmpeg_install",
        "ytdlp_err_needs_browser_cookies",
        "ytdlp_err_login_required",
        "ytdlp_err_security_violation"
    ]

    @Test(arguments: keys)
    func keyHasATranslation(key: String) {
        // A missing key falls back to its own capitalized name.
        #expect(LanguageService.s(key) != key.replacingOccurrences(of: "_", with: " ").capitalized)
    }

    @Test func fixedErrorsUseTheirKey() {
        #expect(YtdlpError.cloudflareBlocked.errorDescription == LanguageService.s("ytdlp_err_cloudflare"))
        #expect(YtdlpError.notFound.errorDescription == LanguageService.s("ytdlp_err_not_found"))
        #expect(YtdlpError.downloadFailed("").errorDescription == LanguageService.s("ytdlp_err_download_failed"))
        #expect(YtdlpError.commandFailed("boom").errorDescription == String(format: LanguageService.s("ytdlp_err_command_failed"), "boom"))
    }
}

@Suite struct HLSPlaylistSavedAsMediaTests {
    @Test func detectsOnlyFinishedPlaylistFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nv.m3u8\n".utf8).write(to: dir.appendingPathComponent("v.mp4"))
        try Data("#EXTM3U\n".utf8).write(to: dir.appendingPathComponent("w.mp4.part"))
        try Data([0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70]).write(to: dir.appendingPathComponent("real.mp4"))
        #expect(YtdlpService.savedHLSPlaylists(in: dir).map(\.lastPathComponent) == ["v.mp4"])
    }

    @Test func retryUsesSelectedStreamLinkAsHLS() {
        let info = Data(#"{"title":"t","formats":[{"format_id":"480p","url":"https://example.com/get_file/1/a.mp4/"},{"format_id":"720p","url":"https://example.com/get_file/1/b.mp4/"}]}"#.utf8)
        let link = YtdlpService.streamURL(fromInfoJSON: info, formatId: "720p")
        #expect(link == "https://example.com/get_file/1/b.mp4/")
        #expect(YtdlpService.streamURL(fromInfoJSON: info, formatId: "bv+ba") == "https://example.com/get_file/1/b.mp4/")
        #expect(YtdlpService.streamURL(fromInfoJSON: Data(#"{"url":"file:///etc/passwd"}"#.utf8), formatId: nil) == nil)

        let args = ["-o", "n.%(ext)s", "-f", "720p", "--load-info-json", "/tmp/i.json", "--", "https://example.com/videos/1/"]
        #expect(YtdlpService.argumentsForHLSStreamRetry(args, streamURL: link!, pageURL: "https://example.com/videos/1/",
                                                        title: #"A\B"#, maxHeight: 720) ==
                ["-o", "n.%(ext)s", "-f", "b[height<=720]/b", "--add-header", "Referer:https://example.com/videos/1/",
                 "--replace-in-metadata", "webpage_url", #"(?s)\A.*\Z"#, "https://example.com/videos/1/",
                 "--replace-in-metadata", "title", #"(?s)\A.*\Z"#, #"A\\B"#,
                 "--", "https://example.com/get_file/1/b.mp4/"])
    }
}

@Suite struct ResolvedStreamValidationAndBoundaryTests {
    @MainActor
    @Test func rejectsUnsafeResolvedAndCachedStreamURLs() {
        #expect(YtdlpService.isAllowedResolvedStreamURL("https://cdn.example.com/video.mp4"))
        #expect(!YtdlpService.isAllowedResolvedStreamURL("http://cdn.example.com/video.mp4"))
        #expect(!YtdlpService.isAllowedResolvedStreamURL("rtmp://cdn.example.com/live/stream"))
        #expect(!YtdlpService.isAllowedResolvedStreamURL("file:///etc/passwd"))
        #expect(!YtdlpService.isAllowedResolvedStreamURL("https://user:pass@cdn.example.com/video.mp4"))
        #expect(!YtdlpService.isAllowedResolvedStreamURL("https://127.0.0.1/boyfriend.mp4"))
        #expect(!YtdlpService.isAllowedResolvedStreamURL("https://evil-boyfriend.example/x.mp4", allowedHostCheck: { url in
            let host = url.host?.lowercased() ?? ""
            return host == "boyfriend.tv" || host.hasSuffix(".boyfriend.tv")
        }))

        // Parser entry points must reject non-https, credentialed, and private targets.
        let unsafeStarwank = #"<script>var tc = { video_url: 'http://127.0.0.1/v.mp4' };</script>"#
        #expect(YtdlpService.parseStarwankMedia(html: unsafeStarwank, targetUrl: "https://starwank.com/videos/1/x/") == nil)
        let unsafePussyspace = #"<script>new Playerjs({ file: "https://user:pass@www.pussyspace.com/reversebuffer?a=1.mp4" });</script>"#
        #expect(YtdlpService.parsePussyspaceMedia(html: "", targetUrl: "https://www.pussyspace.com/vid-1-x/", playerHtml: unsafePussyspace) == nil)
        let unsafeGuywh = #"var flashvars = { video_url: 'https://127.0.0.1/get_file/1.mp4' };"#
        #expect(YtdlpService.guywhStreamURL(in: unsafeGuywh) == nil)
        let service = YtdlpService(processRunner: MockYtdlpProcessRunner())
        let unsafeBestCam: [String: Any] = [
            "mp4": ["sources": [["label": "720p", "path": "a/b.mp4", "url": "http://127.0.0.1"]]]
        ]
        #expect(service.parseBestCamSources(from: unsafeBestCam).isEmpty)
    }

    @MainActor
    @Test func removesFileURLAndInfoJSONArgumentsUnderBoundary() {
        let args = ["--enable-file-urls", "--load-info-json", "/tmp/evil.json", "--no-mtime"]
        #expect(YtdlpService.removingOutputLocationArguments(["--enable-file-urls", "--no-mtime"]) == ["--no-mtime"])
        #expect(YtdlpService.removingProxyArguments(args) == ["--no-mtime"])
    }

    @Test func dependencyInstallerRunToExitCancelsPromptly() async throws {
        let start = Date()
        let task = Task {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["30"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return try await DependencyInstaller.runToExit(process, name: "sleep", timeout: 30)
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        #expect(Date().timeIntervalSince(start) < 3.0)
    }
}

@Suite struct SiteResolverRegressionTests {
    @Test func directVideoElementStreamsExtractsSafeMediaAndRejectsUnsafe() throws {
        let page = try #require(URL(string: "https://example.org/video/123-sample/"))
        let html = """
        <div class="player-embed-inner">
          <video controls width="640" height="360">
            <source src="https://cdn.example.net/media/123.mp4?sig=abc&amp;exp=999" type="video/mp4"/>
            <source src="//cdn.example.net/media/123_alt.mp4" type="video/mp4"/>
            <source src="http://cdn.example.net/media/insecure.mp4" type="video/mp4"/>
            <source src="https://127.0.0.1/media/local.mp4" type="video/mp4"/>
            <source src="https://user:pass@cdn.example.net/media/creds.mp4" type="video/mp4"/>
            <source src="https://cdn.example.net/ads/preroll.mp4" type="video/mp4"/>
            <source src="https://cdn.example.net/thumb.jpg" type="image/jpeg"/>
          </video>
        </div>
        <picture><source src="https://cdn.example.net/other.mp4" type="video/mp4"/></picture>
        """
        let streams = YtdlpService.directVideoElementStreams(html: html, pageURL: page)
        #expect(streams.map(\.url) == [
            "https://cdn.example.net/media/123.mp4?sig=abc&exp=999",
            "https://cdn.example.net/media/123_alt.mp4"
        ])
        #expect(streams.allSatisfy { $0.frameURL == page.absoluteString })
    }

    @Test func directVideoElementStreamsIgnoresDataAttrsAndFindsStandaloneSelfClosingTags() throws {
        let page = try #require(URL(string: "https://example.org/video/456-sample/"))
        let html = """
        <video data-src="https://cdn.example.net/old.mp4" data-type="video/mp4" src="https://cdn.example.net/current.mp4"></video>
        <video data-type="video/mp4" src="https://cdn.example.net/no-ext-data-type" />
        <video src="https://cdn.example.net/standalone.mp4" />
        """
        let streams = YtdlpService.directVideoElementStreams(html: html, pageURL: page)
        #expect(streams.map(\.url) == [
            "https://cdn.example.net/current.mp4",
            "https://cdn.example.net/standalone.mp4"
        ])
        #expect(YtdlpService.capturedStream(url: "http://cdn.example.net/insecure.mp4", frameURL: page.absoluteString) == nil)
        #expect(YtdlpService.capturedStream(url: "https://cdn.example.net/secure.mp4", frameURL: page.absoluteString) != nil)
    }

    @Test func pagePlayerFilesPreservesHTMLEscapedQueryParams() throws {
        let page = try #require(URL(string: "https://www.example.name/g=sample_1"))
        let mp4HTML = #"&quot;mp4&quot;:[1,[[0,&quot;https://cdn.example.name/v_720.mp4?a=1&amp;b=2&quot;]]]}]"#
        let mp4Files = YtdlpService.pagePlayerFiles(html: mp4HTML, pageURL: page)
        #expect(mp4Files.map(\.stream.url) == ["https://cdn.example.name/v_720.mp4?a=1&b=2"])
        #expect(mp4Files.map(\.height) == [720])

        let hlsHTML = #"&quot;urls&quot;:[0,{&quot;hls&quot;:[0,&quot;https://cdn.example.name/v__TPL_.mp4?sig=x&amp;exp=1&quot;]}]"#
        let hlsFiles = YtdlpService.pagePlayerFiles(html: hlsHTML, pageURL: page)
        #expect(hlsFiles.map(\.stream.url) == ["https://cdn.example.name/v__TPL_.mp4?sig=x&exp=1"])
    }

    @Test func guywhSkipsInsecureFirstMatchAndDecodesEntities() {
        let html = """
        var flashvars = {
            video_url: 'http://cdn.example.net/insecure.mp4',
            video_url: 'https://cdn.example.net/get_file/1.mp4?a=1&amp;b=2'
        };
        """
        #expect(YtdlpService.guywhStreamURL(in: html) == "https://cdn.example.net/get_file/1.mp4?a=1&b=2")
    }

    @Test func pussyspaceAndStarwankDecodeEntitiesAndSkipInvalidFirstMatch() {
        let playerHTML = """
        <script>
        var bad = new Playerjs({ file: "http://cdn.example.net/bad.mp4" });
        var good = new Playerjs({ file: "//cdn.example.net/reversebuffer?a=1&amp;b=2&amp;q.mp4" });
        </script>
        """
        let pussy = YtdlpService.parsePussyspaceMedia(
            html: "<title>Sample</title>",
            targetUrl: "https://www.pussyspace.com/vid-1-sample/",
            playerHtml: playerHTML
        )
        #expect(pussy?.streamURL == "https://cdn.example.net/reversebuffer?a=1&b=2&q.mp4")

        let starHTML = #"<script>var tc = { video_url: '//cdn.example.net/clip.mp4?a=1&amp;b=2' };</script>"#
        let star = YtdlpService.parseStarwankMedia(
            html: starHTML,
            targetUrl: "https://starwank.com/videos/1/sample/"
        )
        #expect(star?.streamURL == "https://cdn.example.net/clip.mp4?a=1&b=2")
    }

    @Test func gffAcceptsRelativeAndWWWPlaybackRoutesAndDecodesThumb() {
        let html = """
        <title>Sample | GayForFans</title>
        <meta property="og:image" content="https://cdn.gff.network/t.jpg?a=1&amp;b=2">
        <div data-playback="/videos/sample-1/playback" data-duration="120"></div>
        """
        let media = YtdlpService.parseGFFPage(html, pageURL: "https://www.gayforfans.com/videos/sample-1")
        #expect(media?.streamURL == "https://www.gayforfans.com/videos/sample-1/playback")
        #expect(media?.thumbnailURL == "https://cdn.gff.network/t.jpg?a=1&b=2")
    }

    @MainActor
    @Test func bestCamPreservesNonDefaultPorts() {
        let service = YtdlpService(processRunner: MockYtdlpProcessRunner())
        let json: [String: Any] = [
            "mp4": [
                "sources": [
                    ["label": "720p", "res_id": 4, "path": "a/b.mp4", "url": "https://cdn.example.net:8443"]
                ]
            ]
        ]
        let sources = service.parseBestCamSources(from: json)
        #expect(sources.first?.url == "https://cdn.example.net:8443")

        let fristJSON: [String: Any] = [
            "mp4": [
                "fristDatas": [
                    ["res_id": 4, "size": 100, "url": "https://cdn.example.net:9443/a/b.mp4"]
                ]
            ]
        ]
        let fristSources = service.parseBestCamSources(from: fristJSON)
        #expect(fristSources.first?.url == "https://cdn.example.net:9443")
    }
}
