import Foundation
import CryptoKit
import CommonCrypto
import AppKit
import WebKit
import VideoToolbox
import Synchronization
import SiphonCore
import Combine

struct DependencyChecksums {
    /// Siphon downloads and pins the Siphon build of yt-dlp (marspater/yt-dlp,
    /// VARIANT "siphon").
    ///
    /// The fork repository is private, so its `yt-dlp_macos` is mirrored to a
    /// public `ytdlp-<version>` prerelease of this repository. To bump, mirror
    /// the new fork asset there and change version, URL and SHA-256 together.
    static let ytdlpVersion = "2026.11.23.2"

    static func ytdlpBuildURL(version: String = ytdlpVersion) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "github.com"
        let site = components.url ?? URL(fileURLWithPath: NSOpenStepRootDirectory())
        return site.appending(components: "marspater", "jolly-hopper", "releases", "download", "ytdlp-\(version)", "yt-dlp_macos")
    }
    static let ytdlpURL = ytdlpBuildURL()
    static let ytdlpExecutableSHA256 = "054fa2dd791a34c521b0a897d3261a2138320623c1a7ed1380a896ff6a4b7a4b"

    /// FFmpeg/FFprobe 9.1 release builds by Martin Riedl (ffmpeg.martin-riedl.de),
    /// static, GPL, signed with Developer ID KU3N25YGLU. Versioned URLs never
    /// change. To bump, take the new release's per-architecture ZIP URLs, check
    /// the archive SHA-256 against the published `.sha256` files, and pin the
    /// SHA-256 of each extracted executable. Intel release builds end January 2027.
    static func ffmpegBuildURL(architecture: String, build: String, tool: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "ffmpeg.martin-riedl.de"
        let site = components.url ?? URL(fileURLWithPath: NSOpenStepRootDirectory())
        return site.appending(components: "download", "macos", architecture, build, "\(tool).zip")
    }

    #if arch(arm64)
    static let ffmpegURL = ffmpegBuildURL(architecture: "arm64", build: "1795207104_9.1", tool: "ffmpeg")
    static let ffmpegArchiveSHA256 = "1f66e9a690a7f1c9e60b012379f8869c11818d1797f45b21dbb2f2564ba61ae1"
    static let ffmpegExecutableSHA256 = "bc18dd239c4e699e080f0d92d3707004a160da54e12f8d4946e4145080143d40"

    static let ffprobeURL = ffmpegBuildURL(architecture: "arm64", build: "1795207104_9.1", tool: "ffprobe")
    static let ffprobeArchiveSHA256 = "6ef2df5f575042923a28537ab37adf936f28bf3e7b85de23a1447ed447ec1dbd"
    static let ffprobeExecutableSHA256 = "9f0f5582b5d59c26279309b71fa8d7e2cec23910a2dfb0212e6724f2e18a521d"
    #else
    static let ffmpegURL = ffmpegBuildURL(architecture: "amd64", build: "1795212433_9.1", tool: "ffmpeg")
    static let ffmpegArchiveSHA256 = "35b3d82cccc2c1d644d49d15f5e57eb913a08ef68f798042c90eecec62c51f1e"
    static let ffmpegExecutableSHA256 = "1d6e304464619a50c36dfc9a6a2f08bc124cef7f7901fa66158b9d5df1da9be2"

    static let ffprobeURL = ffmpegBuildURL(architecture: "amd64", build: "1795212433_9.1", tool: "ffprobe")
    static let ffprobeArchiveSHA256 = "41ca7b7cba7992e33f1da3f1bf54db8ec103a4d387b1bfac3162062e8b1074ad"
    static let ffprobeExecutableSHA256 = "08628babfba2b69c83f5071586d75207feb698594304e4bee0c5c134a258f1d1"
    #endif
}

actor DependencyInstaller {
    static let shared = DependencyInstaller()

    enum InstallError: LocalizedError {
        case sha256Mismatch(file: String, expected: String)
        case executionFailed(binary: String, message: String)
        case rollbackFailed(destination: String, underlyingError: Error)
        case installationFailed(destination: String, underlyingError: Error)
        case downloadFailed(file: String, statusCode: Int)

        var errorDescription: String? {
            switch self {
            case .downloadFailed(let file, let statusCode):
                return "\(file) download failed: the server returned HTTP \(statusCode)."
            case .sha256Mismatch(let file, let exp):
                return "\(file) failed SHA-256 verification. Expected: \(exp)"
            case .executionFailed(let bin, let msg):
                return "\(bin) execution validation failed: \(msg)"
            case .rollbackFailed(let dest, let err):
                return "CRITICAL: Rollback failed for \(dest): \(err.localizedDescription)"
            case .installationFailed(let dest, let err):
                return "Installation failed for \(dest): \(err.localizedDescription)"
            }
        }
    }

    /// A stalled transfer would otherwise keep `isUpdating` set, and with it
    /// every queued download, until the app quits.
    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 15 * 60
        return URLSession(configuration: configuration)
    }()

    /// Runs a trial invocation off the actor's thread. A binary that never
    /// exits is killed after `timeout` instead of blocking installation forever.
    static func runToExit(_ process: Process, name: String, timeout: TimeInterval = 60) async throws -> Int32 {
        enum RunOutcome: Sendable {
            case exited
            case timedOut
            case cancelled
        }
        struct LaunchState: Sendable {
            var pid: pid_t = 0
            var startTime: UInt64?
            var cancelled = false
        }
        let launchState = Mutex(LaunchState())
        let killIfOwned: @Sendable () -> Void = {
            let snapshot = launchState.withLock { $0 }
            guard snapshot.pid > 0, let startTime = snapshot.startTime,
                  DownloadProcessController.processStartTime(snapshot.pid) == startTime else { return }
            kill(snapshot.pid, SIGKILL)
        }
        let exited = ResumeOnce<RunOutcome>()
        process.terminationHandler = { _ in exited.resume(.exited) }
        defer { process.terminationHandler = nil }

        let outcome = try await withTaskCancellationHandler {
            if launchState.withLock({ $0.cancelled }) || Task.isCancelled {
                throw CancellationError()
            }
            try process.run()
            let pid = process.processIdentifier
            let startTime = DownloadProcessController.processStartTime(pid)
            let cancelledDuringLaunch = launchState.withLock { state -> Bool in
                state.pid = pid
                state.startTime = startTime
                return state.cancelled
            }
            if cancelledDuringLaunch {
                killIfOwned()
                return RunOutcome.cancelled
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                exited.resume(.timedOut)
            }
            return await withCheckedContinuation { exited.attach($0) }
        } onCancel: {
            launchState.withLock { $0.cancelled = true }
            killIfOwned()
            exited.resume(.cancelled)
        }

        switch outcome {
        case .exited:
            return process.terminationStatus
        case .cancelled:
            if process.isRunning { killIfOwned() }
            throw CancellationError()
        case .timedOut:
            if process.isRunning { killIfOwned() }
            throw InstallError.executionFailed(binary: name, message: "Timed out after \(Int(timeout)) seconds")
        }
    }

    /// URLSession treats an HTTP error page as a successful download, which
    /// would otherwise surface as a misleading SHA-256 mismatch.
    static func download(_ url: URL, named file: String, to destination: URL,
                         session: URLSession = defaultSession) async throws {
        let (temporaryURL, response) = try await session.download(from: url)
        if let statusCode = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(statusCode) {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw InstallError.downloadFailed(file: file, statusCode: statusCode)
        }
        do {
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    /// Unzips a verified archive with `ditto` and returns the regular file
    /// `name` at its top level. The executable digest is checked by the caller.
    static func extractExecutable(named name: String, from archive: URL, into directory: URL) async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: NSOpenStepRootDirectory()).appending(components: "usr", "bin", "ditto")
        process.arguments = ["-xk", "--", archive.path, directory.path]
        process.environment = YtdlpService.createSanitizedEnvironment()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard try await runToExit(process, name: "ditto", timeout: 120) == 0 else {
            throw InstallError.executionFailed(binary: "ditto", message: "Failed to extract \(archive.lastPathComponent)")
        }
        let executable = directory.appendingPathComponent(name)
        let values = try? executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values?.isRegularFile == true, values?.isSymbolicLink != true else {
            throw InstallError.executionFailed(binary: name, message: "\(archive.lastPathComponent) has no \(name) executable")
        }
        return executable
    }

    static func prepareVerifiedExecutable(at url: URL, expectedSHA256: String, name: String) throws {
        guard YtdlpService.verifySHA256(fileURL: url, expectedHash: expectedSHA256) else {
            throw InstallError.sha256Mismatch(file: name, expected: expectedSHA256)
        }
        // Preserve the pinned bytes, including the upstream signature. Permissions
        // are metadata; ad-hoc signing would invalidate the pinned executable hash.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    func installYtdlp(
        downloadURL: URL,
        expectedSHA256: String,
        appSupportDir: URL,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let destination = appSupportDir.appendingPathComponent("yt-dlp")
        let tempStaging = appSupportDir.appendingPathComponent("yt-dlp.tmp_\(UUID().uuidString)")

        var installedSuccessfully = false
        defer {
            if !installedSuccessfully {
                try? FileManager.default.removeItem(at: tempStaging)
            }
        }

        try await Self.download(downloadURL, named: "yt-dlp", to: tempStaging)
        onProgress?(0.65)

        try Self.prepareVerifiedExecutable(at: tempStaging, expectedSHA256: expectedSHA256, name: "yt-dlp")

        // 3. Dry-run execution test
        let process = Process()
        process.executableURL = tempStaging
        process.arguments = ["--ignore-config", "--version"]
        // Output is never read; an unread pipe can fill and block the child.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.environment = YtdlpService.createSanitizedEnvironment()
        do {
            let status = try await Self.runToExit(process, name: "yt-dlp")
            guard status == 0 else {
                throw InstallError.executionFailed(binary: "yt-dlp", message: "Exited with code \(status)")
            }
        } catch let error as InstallError {
            throw error
        } catch {
            throw InstallError.executionFailed(binary: "yt-dlp", message: error.localizedDescription)
        }

        // 4. Atomic replace: a crash leaves the old or the new binary, never neither.
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: tempStaging, options: .usingNewMetadataOnly)
            } else {
                try FileManager.default.moveItem(at: tempStaging, to: destination)
            }
            installedSuccessfully = true
            onProgress?(0.9)
            return destination
        } catch {
            throw InstallError.installationFailed(destination: destination.path, underlyingError: error)
        }
    }

    func installFfmpegBundle(
        ffmpegURL: URL,
        ffmpegArchiveSHA256: String,
        ffmpegExecutableSHA256: String,
        ffprobeURL: URL,
        ffprobeArchiveSHA256: String,
        ffprobeExecutableSHA256: String,
        appSupportDir: URL
    ) async throws -> (ffmpeg: URL, ffprobe: URL) {
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let ffmpegFinal = appSupportDir.appendingPathComponent("ffmpeg")
        let ffprobeFinal = appSupportDir.appendingPathComponent("ffprobe")

        let staging = appSupportDir.appendingPathComponent("ffmpeg_install_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // Removes both archives, both extractions and anything left unmoved.
        defer { try? FileManager.default.removeItem(at: staging) }
        let ffmpegZip = staging.appendingPathComponent("ffmpeg.zip")
        let ffprobeZip = staging.appendingPathComponent("ffprobe.zip")

        // 1. Download both archives.
        try await Self.download(ffmpegURL, named: "FFmpeg", to: ffmpegZip)
        try await Self.download(ffprobeURL, named: "FFprobe", to: ffprobeZip)

        // 2. Verify both archive SHA-256 values before extracting anything.
        guard YtdlpService.verifySHA256(fileURL: ffmpegZip, expectedHash: ffmpegArchiveSHA256) else {
            throw InstallError.sha256Mismatch(file: "FFmpeg archive", expected: ffmpegArchiveSHA256)
        }
        guard YtdlpService.verifySHA256(fileURL: ffprobeZip, expectedHash: ffprobeArchiveSHA256) else {
            throw InstallError.sha256Mismatch(file: "FFprobe archive", expected: ffprobeArchiveSHA256)
        }

        // 3. Extract each into its own directory.
        let extractedFfmpeg = try await Self.extractExecutable(named: "ffmpeg", from: ffmpegZip,
                                                               into: staging.appendingPathComponent("ffmpeg-x", isDirectory: true))
        let extractedFfprobe = try await Self.extractExecutable(named: "ffprobe", from: ffprobeZip,
                                                                into: staging.appendingPathComponent("ffprobe-x", isDirectory: true))

        try Self.prepareVerifiedExecutable(at: extractedFfmpeg, expectedSHA256: ffmpegExecutableSHA256, name: "FFmpeg executable")
        try Self.prepareVerifiedExecutable(at: extractedFfprobe, expectedSHA256: ffprobeExecutableSHA256, name: "FFprobe executable")

        // 6. Test both binaries
        let testVersion: (URL) async throws -> Void = { binURL in
            let proc = Process()
            proc.executableURL = binURL
            proc.arguments = ["-version"]
            proc.environment = YtdlpService.createSanitizedEnvironment()
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            let status = try await Self.runToExit(proc, name: binURL.lastPathComponent)
            guard status == 0 else {
                throw InstallError.executionFailed(binary: binURL.lastPathComponent, message: "Exited with code \(status)")
            }
        }
        try await testVersion(extractedFfmpeg)
        try await testVersion(extractedFfprobe)

        // 7. Atomic Pair Transaction: move both into place
        let ffmpegBackup = appSupportDir.appendingPathComponent("ffmpeg.backup_\(UUID().uuidString)")
        let ffprobeBackup = appSupportDir.appendingPathComponent("ffprobe.backup_\(UUID().uuidString)")
        let hadOldFfmpeg = FileManager.default.fileExists(atPath: ffmpegFinal.path)
        let hadOldFfprobe = FileManager.default.fileExists(atPath: ffprobeFinal.path)

        var ffmpegMovedToBackup = false
        var ffprobeMovedToBackup = false

        do {
            if hadOldFfmpeg {
                try FileManager.default.moveItem(at: ffmpegFinal, to: ffmpegBackup)
                ffmpegMovedToBackup = true
            }
            if hadOldFfprobe {
                try FileManager.default.moveItem(at: ffprobeFinal, to: ffprobeBackup)
                ffprobeMovedToBackup = true
            }

            try FileManager.default.moveItem(at: extractedFfmpeg, to: ffmpegFinal)
            try FileManager.default.moveItem(at: extractedFfprobe, to: ffprobeFinal)

            if ffmpegMovedToBackup { try? FileManager.default.removeItem(at: ffmpegBackup) }
            if ffprobeMovedToBackup { try? FileManager.default.removeItem(at: ffprobeBackup) }

            return (ffmpeg: ffmpegFinal, ffprobe: ffprobeFinal)
        } catch {
            // Atomic rollback of both binaries
            try? FileManager.default.removeItem(at: ffmpegFinal)
            try? FileManager.default.removeItem(at: ffprobeFinal)

            var rollbackErrors: [Error] = []
            if ffmpegMovedToBackup {
                do {
                    try FileManager.default.moveItem(at: ffmpegBackup, to: ffmpegFinal)
                } catch {
                    rollbackErrors.append(error)
                }
            }
            if ffprobeMovedToBackup {
                do {
                    try FileManager.default.moveItem(at: ffprobeBackup, to: ffprobeFinal)
                } catch {
                    rollbackErrors.append(error)
                }
            }

            if !rollbackErrors.isEmpty {
                await MainActor.run {
                    LoggerService.shared.log("Critical: Rollback error during FFmpeg installation: \(rollbackErrors)", level: .error)
                }
            }
            throw InstallError.installationFailed(destination: "\(ffmpegFinal.path) + \(ffprobeFinal.path)", underlyingError: error)
        }
    }
}

@MainActor
class YtdlpService: ObservableObject {
    @Published var isAvailable: Bool = false
    /// False until the first binary setup finishes. A deep link that cold-launches
    /// the app queues its job before yt-dlp is located; the queue waits for this.
    @Published private(set) var hasCompletedInitialSetup = false
    var queueWaitsForInitialSetup: Bool {
        !hasCompletedInitialSetup && processRunner is DefaultYtdlpProcessRunner && !NotificationService.isRunningTests
    }
    @Published var version: String?
    @Published var isUpdating: Bool = false
    @Published var updateProgress: Double = 0

    var ytdlpPath: URL?
    var ffmpegPath: URL?
    var ffprobePath: URL?
    private var deniedCookieSources: Set<String> = []
    private var activeSetupTask: Task<Void, Never>?
    /// The yt-dlp half of the first setup, so metadata never waits on an FFmpeg download.
    private var ytdlpSetupTask: Task<Void, Never>?
    private var activeFfmpegSetupTask: Task<Void, Never>?

    var processRunner: YtdlpProcessRunning
    var updateYtdlpHandler: (() async throws -> String)?

    public static let boyfriendTVDataStoreIdentifier = "F2F923A6-E203-4927-88BB-CCB9DF9DF651"
    public static let boyfriendTVBoundaryDataStoreIdentifier = "550F3EA0-3E13-4475-B62F-146DC44E6700"
    public static let recuDataStoreIdentifier = "6F1E2B7C-3A4D-4E5F-9A8B-7C6D5E4F3A2B"
    public static let recuBoundaryDataStoreIdentifier = "0C494988-0FFE-497D-904A-DCC4E85842B7"
    public static let gayteamDataStoreIdentifier = "3B8E6C1D-7F2A-4E95-B0C4-9D1A6E5F2C83"
    public static let gayteamBoundaryDataStoreIdentifier = "A4D2F7E9-1C6B-4A38-8E5D-2F9B7C3A6D14"
    public static let privacyDataStoreIdentifier = "9C4E1A2D-8B6F-4D7E-A3C1-5F8E2B4D9A10"
    public static let privacyBoundaryDataStoreIdentifier = "2E7B5D9A-4C1F-48A3-9E6B-1D4F8C2A7E35"

    // Test seam for WebKit website data store removal.
    var websiteDataStoreRemover: ((UUID) async throws -> Void)?

    // Persistent, so a BoyfriendTV sign-in survives relaunches. Safari keeps the
    // site's login in a session cookie it never writes to disk, so browser-cookie
    // import cannot see it; the user signs in once in Siphon's window instead.
    // Boundary-enforced jobs keep theirs in a second store, signed in separately.
    private var boyfriendTVWebDataStores: [String: WKWebsiteDataStore] = [:]
    var boyfriendTVWebDataStore: WKWebsiteDataStore {
        webDataStore(in: &boyfriendTVWebDataStores) {
            let identifier = EgressBoundary.proxyURL == nil
                ? Self.boyfriendTVDataStoreIdentifier
                : Self.boyfriendTVBoundaryDataStoreIdentifier
            return WKWebsiteDataStore(forIdentifier: UUID(uuidString: identifier)!)
        }
    }
    // Test seam for the browser-engine fallback. Production uses WKWebView.
    var boyfriendTVRenderedPageLoader: ((URL) async throws -> String?)?
    // Test seam for media URLs that only exist in the live browser runtime.
    var boyfriendTVRenderedStreamLoader: ((URL) async throws -> String?)?
    // Persistent, so the user's recu.me clearance and sign-in survive relaunches.
    // Boundary-enforced jobs keep theirs in a second store, signed in separately.
    var recuWebDataStores: [String: WKWebsiteDataStore] = [:]
    var recuWebDataStore: WKWebsiteDataStore {
        webDataStore(in: &recuWebDataStores) {
            let identifier = EgressBoundary.proxyURL == nil
                ? Self.recuDataStoreIdentifier
                : Self.recuBoundaryDataStoreIdentifier
            return WKWebsiteDataStore(forIdentifier: UUID(uuidString: identifier)!)
        }
    }
    // Test seam for the recu.me WebKit session. Production uses WKWebView.
    var recuBrowserSessionLoader: ((URL, String) async throws -> RecuBrowserSession)?
    // Persistent, so Cloudflare clearance survives relaunches. Every player capture
    // site shares it: the clearance belongs to the player hosts they have in common.
    private var gayteamWebDataStores: [String: WKWebsiteDataStore] = [:]
    private var gayteamWebDataStore: WKWebsiteDataStore {
        webDataStore(in: &gayteamWebDataStores) {
            let identifier = EgressBoundary.proxyURL == nil
                ? Self.gayteamDataStoreIdentifier
                : Self.gayteamBoundaryDataStoreIdentifier
            return WKWebsiteDataStore(forIdentifier: UUID(uuidString: identifier)!)
        }
    }
    // Persistent, so a privacy.com.br sign-in survives relaunches.
    // Boundary-enforced jobs keep theirs in a second store, signed in separately.
    var privacyWebDataStores: [String: WKWebsiteDataStore] = [:]
    var privacyWebDataStore: WKWebsiteDataStore {
        webDataStore(in: &privacyWebDataStores) {
            let identifier = EgressBoundary.proxyURL == nil
                ? Self.privacyDataStoreIdentifier
                : Self.privacyBoundaryDataStoreIdentifier
            return WKWebsiteDataStore(forIdentifier: UUID(uuidString: identifier)!)
        }
    }
    // Test seam for the privacy.com.br WebKit session. Production uses WKWebView.
    var privacyBrowserSessionLoader: ((URL) async throws -> PrivacyBrowserSession)?

    /// Returns false when a store could not be removed. Its data is wiped
    /// through `removeData` first; WebKit refuses to remove a store in use.
    @discardableResult
    private func clearWebsiteDataStores(
        _ stores: ReferenceWritableKeyPath<YtdlpService, [String: WKWebsiteDataStore]>,
        identifiers: [String],
        siteName: String
    ) async -> Bool {
        do {
            let activeStores = Array(self[keyPath: stores].values)
            self[keyPath: stores].removeAll()
            for store in activeStores {
                await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            }
        } // The last references to the stores end here, before removal.
        var removedAll = true
        for identifier in identifiers {
            guard let uuid = UUID(uuidString: identifier) else { continue }
            do {
                if let remover = websiteDataStoreRemover {
                    try await remover(uuid)
                } else {
                    // remove(forIdentifier:) alone does not start WebKit. With no
                    // store or web view created since launch, its completion runs
                    // on a missing main run loop and crashes. Any WebKit object
                    // starts it; an ephemeral store touches nothing on disk.
                    _ = WKWebsiteDataStore.nonPersistent()
                    try await WKWebsiteDataStore.remove(forIdentifier: uuid)
                    Self.removeWebsiteDataStoreDirectory(for: identifier)
                }
            } catch {
                removedAll = false
                LoggerService.shared.log("[ProtectedSite] Could not remove a \(siteName) data store: \(error.localizedDescription)", level: .warning)
            }
        }
        if removedAll {
            LoggerService.shared.log("[ProtectedSite] Cleared \(siteName) cookies, session tokens, and cache.", level: .info)
        }
        return removedAll
    }

    static func removeWebsiteDataStoreDirectory(for identifier: String) {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.marspater.siphon"
        let baseDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/WebKit/\(bundleID)/WebsiteDataStore")
        let storeDirLower = baseDir.appendingPathComponent(identifier.lowercased())
        let storeDirUpper = baseDir.appendingPathComponent(identifier.uppercased())
        try? FileManager.default.removeItem(at: storeDirLower)
        try? FileManager.default.removeItem(at: storeDirUpper)
    }

    @discardableResult
    func clearRecuWebData() async -> Bool {
        await clearWebsiteDataStores(\.recuWebDataStores, identifiers: [Self.recuDataStoreIdentifier, Self.recuBoundaryDataStoreIdentifier], siteName: "recu.me")
    }

    @discardableResult
    func clearBoyfriendTVWebData() async -> Bool {
        await clearWebsiteDataStores(\.boyfriendTVWebDataStores, identifiers: [Self.boyfriendTVDataStoreIdentifier, Self.boyfriendTVBoundaryDataStoreIdentifier], siteName: "boyfriend.tv")
    }

    @discardableResult
    func clearGayteamWebData() async -> Bool {
        await clearWebsiteDataStores(\.gayteamWebDataStores, identifiers: [Self.gayteamDataStoreIdentifier, Self.gayteamBoundaryDataStoreIdentifier], siteName: "gayteam")
    }

    @discardableResult
    func clearPrivacyWebData() async -> Bool {
        recentPrivacyMedia.removeAll()
        return await clearWebsiteDataStores(\.privacyWebDataStores, identifiers: [Self.privacyDataStoreIdentifier, Self.privacyBoundaryDataStoreIdentifier], siteName: "privacy.com.br")
    }

    /// Refuses while a site window is open: WebKit will not remove a store
    /// in use, and clearing under a live sign-in would break that job.
    @discardableResult
    func clearAllProtectedSitesWebData() async -> Bool {
        guard !UITestLaunchMode.isActive else { return true }
        guard !webKitSessionBusy, webDataClearTask == nil else {
            LoggerService.shared.log("[ProtectedSite] Not clearing site data while a site window is in use.", level: .warning)
            return false
        }
        // Held until every store is gone: a session starting at one of the
        // awaits below would recreate its store and have it wiped under it.
        let clear = Task<Bool, Never> { @MainActor in
            defer { self.webDataClearTask = nil }
            let recu = await self.clearRecuWebData()
            let boyfriendTV = await self.clearBoyfriendTVWebData()
            let gayteam = await self.clearGayteamWebData()
            let privacy = await self.clearPrivacyWebData()
            return recu && boyfriendTV && gayteam && privacy
        }
        webDataClearTask = clear
        return await clear.value
    }
    private var webDataClearTask: Task<Bool, Never>?
    // Test seam for Safari's saved cookies. Production reads Safari's cookie store.
    var safariCookiesProvider: @Sendable () -> [HTTPCookie] = { SafariCookieReader.cookies() }
    // Test seam for the player capture session. Production uses WKWebView.
    var browserCaptureLoader: ((URL) async throws -> BrowserCapture)?
    // One WebKit page session at a time per site. Parallel jobs would each open
    // their own sign-in or verification window; queued, they reuse the first
    // one's result. Sites have separate stores, so one site's wait for the user
    // (a Gayteam capture can take minutes) never holds up another's.
    private var busyWebKitSites: Set<String> = []
    private var webKitSessionBusy: Bool { !busyWebKitSites.isEmpty }
    private var webKitSessionWaiters: [(id: UUID, site: String, continuation: CheckedContinuation<Void, Error>)] = []
    // When the user closes a site's window, jobs already queued for that site stop
    // without opening one each. A later retry opens it again.
    private var sessionWindowClosedAt: [String: Date] = [:]
    var waitingWebKitSessionCount: Int { webKitSessionWaiters.count }
    private let userDefaults: UserDefaults

    init(processRunner: YtdlpProcessRunning = DefaultYtdlpProcessRunner(), userDefaults: UserDefaults = UITestLaunchMode.storage) {
        self.processRunner = processRunner
        self.userDefaults = userDefaults
    }

    /// The store for the current job's egress route. A store's proxy is store-wide,
    /// so jobs on different routes never share a store, and each store's proxy is
    /// set once, at creation: a concurrent job can never change another's route.
    private func webDataStore(
        in stores: inout [String: WKWebsiteDataStore],
        make: () -> WKWebsiteDataStore
    ) -> WKWebsiteDataStore {
        let route = EgressBoundary.proxyURL ?? ""
        if let store = stores[route] { return store }
        if !route.isEmpty {
            // A restarted proxy listens on a new port; the entry for the dead
            // one is never used again. (WebKit hands back the same object per
            // identifier, so the new entry's proxy setting replaces the old.)
            stores = stores.filter { $0.key.isEmpty }
        }
        let store = make()
        store.proxyConfigurations = EgressBoundary.webKitProxyConfigurations
        stores[route] = store
        return store
    }

    func withExclusiveWebKitSession<T>(site: String = "", _ body: () async throws -> T) async throws -> T {
        // The clear task resets this before it completes, so the loop ends.
        while let clear = webDataClearTask {
            _ = await clear.value
            try Task.checkCancellation()
        }
        if busyWebKitSites.contains(site) {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    webKitSessionWaiters.append((id, site, continuation))
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.cancelWebKitSessionWait(id) }
            }
        } else {
            busyWebKitSites.insert(site)
        }
        // The session passes straight to the site's next waiter, so it is never free in between.
        defer {
            if let next = webKitSessionWaiters.firstIndex(where: { $0.site == site }) {
                webKitSessionWaiters.remove(at: next).continuation.resume()
            } else {
                busyWebKitSites.remove(site)
            }
        }
        return try await body()
    }

    private func cancelWebKitSessionWait(_ id: UUID) {
        guard let index = webKitSessionWaiters.firstIndex(where: { $0.id == id }) else { return }
        webKitSessionWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    func recordSessionWindowClosed(for site: String) {
        sessionWindowClosedAt[site] = Date()
    }

    private func mayOpenSessionWindow(for site: String, requestedAt: Date) -> Bool {
        (sessionWindowClosedAt[site] ?? .distantPast) < requestedAt
    }

    nonisolated static func verifySHA256(fileURL: URL, expectedHash: String) -> Bool {
        guard let fileHandle = try? FileHandle(forReadingFrom: fileURL) else { return false }
        defer { try? fileHandle.close() }

        var hasher = SHA256()
        let bufferSize = 1024 * 1024 // 1 MB buffer for streaming hash calculation
        while true {
            guard let data = try? fileHandle.read(upToCount: bufferSize), !data.isEmpty else {
                break
            }
            hasher.update(data: data)
        }
        let digest = hasher.finalize()
        let hashString = digest.map { String(format: "%02x", $0) }.joined()
        return hashString.caseInsensitiveCompare(expectedHash) == .orderedSame
    }

    /// Hashes off the main actor: the three pinned binaries are ~130 MB, which
    /// stalled the UI for ~0.3 s at launch when verified inline.
    nonisolated static func verifySHA256Detached(fileURL: URL, expectedHash: String) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            verifySHA256(fileURL: fileURL, expectedHash: expectedHash)
        }.value
    }

    /// Signed stream URLs in reused metadata must still be valid when the
    /// download starts; YouTube's last hours, other CDNs much less.
    static let reusableInfoMaxAge: TimeInterval = 10 * 60

    /// How long a site resolver's stream link is reused. A job that waited
    /// longer in the queue resolves again rather than failing with 403/410
    /// until the user retries; signed links here last an hour or more.
    nonisolated static let resolvedStreamMaxAge: TimeInterval = 60 * 60

    /// False once a resolved stream link is older than `resolvedStreamMaxAge`.
    /// Metadata without a resolve time (built by hand) counts as fresh.
    nonisolated static func resolvedStreamIsFresh(_ mediaInfo: MediaInfo?, now: Date = Date()) -> Bool {
        guard let fetchedAt = mediaInfo?.fetchedAt else { return true }
        return now.timeIntervalSince(fetchedAt) < resolvedStreamMaxAge
    }

    nonisolated static func isPathContained(targetURL: URL, inside parentDirectoryURL: URL) -> Bool {
        let root = parentDirectoryURL.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = targetURL.standardizedFileURL.resolvingSymlinksInPath()
        if root.path == "/" {
            return candidate.path.hasPrefix("/")
        }
        return candidate.path == root.path || candidate.path.hasPrefix(root.path + "/")
    }


    nonisolated static func isMediaFilePath(_ path: String) -> Bool {
        MediaFileRules.isMediaFilePath(path)
    }

    nonisolated static func findAria2cPath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/aria2c",
            "/usr/local/bin/aria2c",
            "/usr/bin/aria2c"
        ]
        for candidate in candidates {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private func isExecutableBinary(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) && FileManager.default.isExecutableFile(atPath: url.path)
    }

    private func repairAppSupportFfmpegPair(ffmpeg: URL, ffprobe: URL) async {
        let ffmpegValid = await Self.verifySHA256Detached(fileURL: ffmpeg, expectedHash: DependencyChecksums.ffmpegExecutableSHA256)
        let ffprobeValid = await Self.verifySHA256Detached(fileURL: ffprobe, expectedHash: DependencyChecksums.ffprobeExecutableSHA256)
        if !isExecutableBinary(at: ffmpeg) || !isExecutableBinary(at: ffprobe) || !ffmpegValid || !ffprobeValid {
            LoggerService.shared.log("Downloading atomic FFmpeg and FFprobe bundle in \(ffmpeg.deletingLastPathComponent().path)", level: .info)
            await downloadFfmpegAndFfprobeBundle()
        }
    }

    nonisolated static func createSanitizedEnvironment() -> [String: String] {
        let appSupport = Self.getAppSupportDirectory()
        let isolatedHome = appSupport.appendingPathComponent("SandboxHome")
        if !FileManager.default.fileExists(atPath: isolatedHome.path) {
            try? FileManager.default.createDirectory(at: isolatedHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } else {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: isolatedHome.path)
        }

        let homeDir = NSHomeDirectory()
        let searchPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(homeDir)/.bun/bin",
            "\(homeDir)/.deno/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]

        var env: [String: String] = [:]
        env["PATH"] = searchPaths.joined(separator: ":")
        env["HOME"] = homeDir
        env["TMPDIR"] = FileManager.default.temporaryDirectory.path
        env["XDG_CONFIG_HOME"] = isolatedHome.appendingPathComponent(".config").path
        env["XDG_CACHE_HOME"] = isolatedHome.appendingPathComponent(".cache").path
        env["LANG"] = "en_US.UTF-8"
        env["LC_ALL"] = "en_US.UTF-8"
        // The managed FFmpeg uses OpenSSL, which ignores the macOS keychain and
        // ships no trust store; without this every HTTPS input fails verification.
        env["SSL_CERT_FILE"] = NSString.path(withComponents: ["/", "etc", "ssl", "cert.pem"])
        return env
    }

    private func cleanStaleArtifacts() {
        let appSupport = Self.getAppSupportDirectory()
        guard let files = try? FileManager.default.contentsOfDirectory(at: appSupport, includingPropertiesForKeys: nil) else { return }
        for file in files {
            let name = file.lastPathComponent
            if name.hasPrefix("yt-dlp.tmp_") || name.hasPrefix("ffmpeg_") || name.hasPrefix("ffprobe_") || name.contains(".backup_") {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    func setupBinaries() async {
        await startSetup().value
    }

    /// Starts setup, or joins the run in progress, without waiting for it.
    @discardableResult
    private func startSetup() -> Task<Void, Never> {
        if let activeSetupTask { return activeSetupTask }
        let ytdlpStep = Task { @MainActor in
            cleanStaleArtifacts()
            await findYtdlp()
            await getVersion()
        }
        ytdlpSetupTask = ytdlpStep
        let task = Task { @MainActor in
            await ytdlpStep.value
            await findFfmpeg()
            activeSetupTask = nil
            hasCompletedInitialSetup = true
        }
        activeSetupTask = task
        return task
    }

    /// The yt-dlp every code path must run: only the validated `ytdlpPath`. A
    /// bundled or App Support copy that failed (or has not had) its checksum or
    /// version check never runs.
    var resolvedYtdlpBinary: URL? { ytdlpPath }

    func findYtdlp() async {
        if ytdlpPath != nil && !(processRunner is DefaultYtdlpProcessRunner) {
            return
        }
        let appSupport = Self.getAppSupportDirectory()
        let invalidBackup = appSupport.appendingPathComponent("yt-dlp.invalid-backup")

        if let bundledPath = Bundle.main.url(forResource: "yt-dlp", withExtension: nil),
           await Self.verifySHA256Detached(fileURL: bundledPath, expectedHash: DependencyChecksums.ytdlpExecutableSHA256) {
            ytdlpPath = bundledPath
            isAvailable = true
            try? FileManager.default.removeItem(at: invalidBackup)
            return
        }

        let ytdlpInSupport = appSupport.appendingPathComponent("yt-dlp")

        if FileManager.default.fileExists(atPath: ytdlpInSupport.path) {
            if await Self.verifySHA256Detached(fileURL: ytdlpInSupport, expectedHash: DependencyChecksums.ytdlpExecutableSHA256) {
                ytdlpPath = ytdlpInSupport
                isAvailable = true
                try? FileManager.default.removeItem(at: invalidBackup)
                return
            } else {
                // Leave it in place: the installer swaps atomically and rolls back to it on failure.
                LoggerService.shared.log("yt-dlp binary in App Support does not match the pinned SHA-256. Downloading pinned version.", level: .warning)
            }
        }

        await downloadYtdlp()
    }

    func downloadYtdlp() async {
        do {
            _ = try await updateYtdlp()
        } catch {
            LoggerService.shared.log("Failed to update yt-dlp: \(error.localizedDescription)", level: .error)
        }
    }

    func findFfmpeg() async {
        // A selected binary deleted while the app runs must be repaired, not trusted.
        if !(processRunner is DefaultYtdlpProcessRunner) || ffmpegPath.map({ FileManager.default.fileExists(atPath: $0.path) }) == true {
            return
        }
        // Concurrent jobs share one repair instead of each downloading the bundle.
        if let existing = activeFfmpegSetupTask {
            await existing.value
            return
        }
        let task = Task { @MainActor in
            await locateOrRepairFfmpeg()
        }
        activeFfmpegSetupTask = task
        await task.value
        activeFfmpegSetupTask = nil
    }

    private func locateOrRepairFfmpeg() async {
        let appSupport = Self.getAppSupportDirectory()
        let ffmpegInSupport = appSupport.appendingPathComponent("ffmpeg")
        let ffprobeInSupport = appSupport.appendingPathComponent("ffprobe")

        ffmpegPath = nil
        ffprobePath = nil

        let bundledFfmpeg = Bundle.main.url(forResource: "ffmpeg", withExtension: nil)
        let bundledFfprobe = Bundle.main.url(forResource: "ffprobe", withExtension: nil)
        if let bundledFfmpeg,
           let bundledFfprobe,
           await validateFfmpegPair(ffmpeg: bundledFfmpeg, ffprobe: bundledFfprobe, context: "bundled") {
            setFfmpegPaths(ffmpeg: bundledFfmpeg, ffprobe: bundledFfprobe, source: "bundled")
            return
        } else if bundledFfmpeg != nil || bundledFfprobe != nil {
            LoggerService.shared.log("Bundled FFmpeg/FFprobe pair is incomplete or invalid; repairing app-support binaries.", level: .warning)
            await repairAppSupportFfmpegPair(ffmpeg: ffmpegInSupport, ffprobe: ffprobeInSupport)
        }

        if await validateFfmpegPair(ffmpeg: ffmpegInSupport, ffprobe: ffprobeInSupport, context: "app-support") {
            setFfmpegPaths(ffmpeg: ffmpegInSupport, ffprobe: ffprobeInSupport, source: "app-support")
            return
        }

        await repairAppSupportFfmpegPair(ffmpeg: ffmpegInSupport, ffprobe: ffprobeInSupport)
        if await validateFfmpegPair(ffmpeg: ffmpegInSupport, ffprobe: ffprobeInSupport, context: "app-support repaired") {
            setFfmpegPaths(ffmpeg: ffmpegInSupport, ffprobe: ffprobeInSupport, source: "app-support repaired")
            return
        }

        LoggerService.shared.log("FFmpeg installation failed. Attempted path: \(appSupport.path)", level: .error)
    }

    private func validateBinary(_ url: URL, name: String, expectedSHA256: String, context: String) async -> Bool {
        guard isExecutableBinary(at: url) else {
            LoggerService.shared.log("\(name) at \(url.path) is missing or not executable for \(context).", level: .warning)
            return false
        }

        guard await Self.verifySHA256Detached(fileURL: url, expectedHash: expectedSHA256) else {
            LoggerService.shared.log("\(name) at \(url.path) failed SHA-256 checksum verification for \(context). Expected: \(expectedSHA256)", level: .error)
            return false
        }

        do {
            _ = try await runCommand([url.path, "-version"])
            LoggerService.shared.log("Cryptographically validated \(name) at \(url.path) for \(context).", level: .info)
            return true
        } catch {
            LoggerService.shared.log("Failed to validate \(name) at \(url.path) for \(context): \(error.localizedDescription)", level: .error)
            return false
        }
    }

    private func validateFfmpegPair(ffmpeg: URL, ffprobe: URL, context: String) async -> Bool {
        let ffmpegValid = await validateBinary(ffmpeg, name: "FFmpeg", expectedSHA256: DependencyChecksums.ffmpegExecutableSHA256, context: context)
        let ffprobeValid = await validateBinary(ffprobe, name: "FFprobe", expectedSHA256: DependencyChecksums.ffprobeExecutableSHA256, context: context)
        return ffmpegValid && ffprobeValid
    }

    private func setFfmpegPaths(ffmpeg: URL, ffprobe: URL, source: String) {
        ffmpegPath = ffmpeg
        ffprobePath = ffprobe
        LoggerService.shared.log("Selected \(source) FFmpeg path: \(ffmpeg.path)", level: .info)
        LoggerService.shared.log("Selected \(source) FFprobe path: \(ffprobe.path)", level: .info)
    }

    func downloadFfmpegAndFfprobeBundle() async {
        let appSupport = Self.getAppSupportDirectory()
        LoggerService.shared.log("Safely downloading atomic FFmpeg + FFprobe bundle from \(DependencyChecksums.ffmpegURL) and \(DependencyChecksums.ffprobeURL)", level: .info)
        do {
            let (ffmpegURL, ffprobeURL) = try await DependencyInstaller.shared.installFfmpegBundle(
                ffmpegURL: DependencyChecksums.ffmpegURL,
                ffmpegArchiveSHA256: DependencyChecksums.ffmpegArchiveSHA256,
                ffmpegExecutableSHA256: DependencyChecksums.ffmpegExecutableSHA256,
                ffprobeURL: DependencyChecksums.ffprobeURL,
                ffprobeArchiveSHA256: DependencyChecksums.ffprobeArchiveSHA256,
                ffprobeExecutableSHA256: DependencyChecksums.ffprobeExecutableSHA256,
                appSupportDir: appSupport
            )
            setFfmpegPaths(ffmpeg: ffmpegURL, ffprobe: ffprobeURL, source: "downloaded bundle")
        } catch {
            LoggerService.shared.log("Failed to download atomic FFmpeg/FFprobe bundle: \(error.localizedDescription)", level: .error)
        }
    }

    func updateYtdlp() async throws -> String {
        guard !isUpdating else {
            throw YtdlpUpdateError.alreadyInProgress
        }
        isUpdating = true
        updateProgress = 0.1
        defer {
            updateProgress = 1.0
            isUpdating = false
        }

        if let handler = updateYtdlpHandler {
            let installedVersion = try await handler()
            version = installedVersion
            return installedVersion
        }

        // The pin is the newest yt-dlp Siphon has verified. When that build is
        // already installed, downloading it again cannot produce a newer one.
        if let currentPath = ytdlpPath,
           await Self.verifySHA256Detached(fileURL: currentPath, expectedHash: DependencyChecksums.ytdlpExecutableSHA256) {
            if version == nil {
                await getVersion()
            }
            return version ?? DependencyChecksums.ytdlpVersion
        }

        let downloadURL = DependencyChecksums.ytdlpURL
        let appSupport = Self.getAppSupportDirectory()

        LoggerService.shared.log("Safely downloading yt-dlp binary from \(downloadURL)", level: .info)

        do {
            let installedURL = try await DependencyInstaller.shared.installYtdlp(
                downloadURL: downloadURL,
                expectedSHA256: DependencyChecksums.ytdlpExecutableSHA256,
                appSupportDir: appSupport,
                onProgress: { [weak self] p in
                    Task { @MainActor [weak self] in
                        self?.updateProgress = p
                    }
                }
            )
            ytdlpPath = installedURL
            isAvailable = true
            updateProgress = 0.9
            await getVersion()
            let installedVersion = version ?? "unknown"
            LoggerService.shared.log("yt-dlp verified and updated successfully to version \(installedVersion)", level: .info)
            return installedVersion
        } catch {
            // A verified current binary returned above, so what remains (the
            // rolled-back copy included) failed verification and must not run.
            ytdlpPath = nil
            version = nil
            isAvailable = false
            LoggerService.shared.log("Failed to update yt-dlp: \(error.localizedDescription)", level: .error)
            throw error
        }
    }

    func getVersion() async {
        guard let path = ytdlpPath else { return }

        do {
            let output = try await runCommand([path.path, "--ignore-config", "--version"])
            version = output.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            LoggerService.shared.log("Failed to get yt-dlp version: \(error)", level: .warning)
        }
    }

    nonisolated static func isPlaylistURL(_ urlString: String) -> Bool {
        guard let components = URLComponents(string: urlString) else {
            return (urlString.contains("list=") || urlString.contains("/playlist/")) && !urlString.contains("/videos/")
        }
        let path = components.path.lowercased()
        // A video opened from a playlist (`youtu.be/ID?list=…`, `/shorts/ID?list=…`)
        // downloads only that video (`--no-playlist`), so preview it as one.
        let host = components.host?.lowercased() ?? ""
        let segments = path.split(separator: "/").map(String.init)
        let firstSegment = segments.first ?? ""
        if host == "youtu.be" || ["shorts", "embed", "live"].contains(firstSegment) {
            return false
        }
        // A channel and its tabs list many videos; its `/live` tab is one stream.
        if host == "youtube.com" || host.hasSuffix(".youtube.com"),
           firstSegment.hasPrefix("@") || ["channel", "c", "user"].contains(firstSegment),
           segments.last != "live" {
            return true
        }
        if path.contains("/playlist") || path.contains("/sets/") || path.contains("/album/") {
            return !path.contains("/videos/")
        }
        if let queryItems = components.queryItems {
            let hasListQuery = queryItems.contains(where: { $0.name.lowercased() == "list" || $0.name.lowercased() == "p" })
            let isSingleVideoPath = path.contains("/watch") || path.contains("/videos/") || path.contains("/video/")
            return hasListQuery && !isSingleVideoPath
        }
        return false
    }

    func fetchInfo(
        url: String,
        rawCookies: String? = nil,
        rawUserAgent: String? = nil,
        browserCookieSource: String? = nil,
        proxy: String? = nil
    ) async throws -> MediaInfo {
        let signpost = Signposts.begin("Metadata extraction")
        defer { Signposts.end("Metadata extraction", signpost) }
        // Site resolvers make their own requests; the binding routes those too.
        return try await EgressBoundary.$ytdlpExecutablePath.withValue(resolvedYtdlpBinary?.path) {
            try await EgressBoundary.$proxyURL.withValue(proxy ?? EgressBoundary.proxyURL) {
                try await fetchInfoWithinBoundary(
                    url: url,
                    rawCookies: rawCookies,
                    rawUserAgent: rawUserAgent,
                    browserCookieSource: browserCookieSource,
                    proxy: proxy
                )
            }
        }
    }

    private func fetchInfoWithinBoundary(
        url: String,
        rawCookies: String?,
        rawUserAgent: String?,
        browserCookieSource: String?,
        proxy: String?
    ) async throws -> MediaInfo {
        let path = try await validatedYtdlpPath()

        let normalizedURL = normalizeURLForYtdlp(url)
        // Try the flat summary first: --dump-json on a playlist URL fully extracts
        // every entry (about 1.4 s per YouTube video) before failing to decode.
        if Self.isPlaylistURL(normalizedURL) {
            do {
                return try await fetchPlaylistSummaryInfo(
                    path: path.path,
                    url: normalizedURL,
                    rawCookies: rawCookies,
                    rawUserAgent: rawUserAgent,
                    browserCookieSource: browserCookieSource,
                    proxy: proxy
                )
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                LoggerService.shared.log("Playlist summary unavailable for \(hostForLog(normalizedURL)) (\(error.localizedDescription)); trying single-video metadata", level: .info)
            }
        }
        var info: MediaInfo
        do {
            info = try await fetchSingleVideoInfo(
                path: path.path,
                url: normalizedURL,
                rawCookies: rawCookies,
                rawUserAgent: rawUserAgent,
                browserCookieSource: browserCookieSource,
                proxy: proxy
            )
        } catch {
            throw mapSiteSpecificError(
                error,
                url: normalizedURL,
                browserCookieSource: browserCookieSource
            )
        }
        // Site resolvers return signed or session-bound stream links; the
        // download checks their age before reusing them.
        if info.fetchedAt == nil { info.fetchedAt = Date() }
        if let json = info.rawJSON, Self.isTwinkabooPromo(pageURL: normalizedURL, infoJSON: json) {
            LoggerService.shared.log("[ProtectedSite] twinkaboo returned only its sponsored promo; not saving it as the video", level: .warning)
            throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_twinkaboo_plays_this_video_through"))
        }
        return info
    }

    /// Twinkaboo's player loads the scene from an encrypted playlist. yt-dlp's
    /// generic extractor then falls through to the only plain <video> on the
    /// page: a sponsored promo served from the site's asset host.
    nonisolated static func isTwinkabooPromo(pageURL: String, infoJSON: Data) -> Bool {
        guard let host = URL(string: pageURL)?.host?.lowercased(),
              host == "twinkaboo.com" || host.hasSuffix(".twinkaboo.com"),
              let json = try? JSONSerialization.jsonObject(with: infoJSON) as? [String: Any] else {
            return false
        }
        let formats = (json["formats"] as? [[String: Any]]) ?? [json]
        let mediaHosts = formats.compactMap { ($0["url"] as? String).flatMap { URL(string: $0)?.host?.lowercased() } }
        return !mediaHosts.isEmpty && mediaHosts.allSatisfy { $0 == "assets.twinkaboo.com" }
    }

    struct SingleVideoFetchOptions: Sendable {
        var forceBrowserCookies: Bool = false
        var rawCookies: String? = nil
        var rawUserAgent: String? = nil
        var browserCookieSource: String? = nil
        var proxy: String? = nil
        var allowPhantomJSRetry: Bool = true
    }

    func fetchSingleVideoInfo(
        path: String,
        url: String,
        forceBrowserCookies: Bool = false,
        rawCookies: String? = nil,
        rawUserAgent: String? = nil,
        browserCookieSource: String? = nil,
        proxy: String? = nil
    ) async throws -> MediaInfo {
        try await fetchSingleVideoInfo(
            path: path,
            url: url,
            options: SingleVideoFetchOptions(
                forceBrowserCookies: forceBrowserCookies,
                rawCookies: rawCookies,
                rawUserAgent: rawUserAgent,
                browserCookieSource: browserCookieSource,
                proxy: proxy
            )
        )
    }

    func fetchSingleVideoInfo(
        path: String,
        url: String,
        options: SingleVideoFetchOptions
    ) async throws -> MediaInfo {
        let forceBrowserCookies = options.forceBrowserCookies
        let rawCookies = options.rawCookies
        let rawUserAgent = options.rawUserAgent
        let browserCookieSource = options.browserCookieSource
        let proxy = options.proxy
        let allowPhantomJSRetry = options.allowPhantomJSRetry
        if isRecuURL(url) {
            let recuMedia = try await resolveRecuMediaInfo(url: url)
            return try await probeSignedHLSPlaylistMediaInfo(
                path: path,
                playlistURL: recuMedia.playlistURL,
                origin: "https://recu.me",
                referer: recuMedia.pageURL,
                userAgent: recuMedia.userAgent,
                extraHeaderArgs: [],
                proxy: proxy,
                id: recuMedia.videoID,
                title: recuMedia.title,
                thumbnailURL: recuMedia.thumbnailURL,
                uploader: recuMedia.model
            )
        }

        if isPrivacyURL(url) {
            let privacyMedia = try await resolvePrivacyMediaInfo(
                url: url,
                rawCookies: rawCookies,
                browserCookieSource: browserCookieSource
            )
            let origin = URL(string: privacyMedia.frameURL).flatMap { Self.siteRootURL(of: $0)?.absoluteString } ?? "https://privacy.com.br"
            return try await probeSignedHLSPlaylistMediaInfo(
                path: path,
                playlistURL: privacyMedia.playlistURL,
                origin: origin,
                referer: privacyMedia.frameURL,
                userAgent: privacyMedia.userAgent,
                extraHeaderArgs: Self.privacyHeaderArguments(for: privacyMedia.headers),
                proxy: proxy,
                id: privacyMedia.postID,
                title: privacyMedia.title,
                thumbnailURL: privacyMedia.thumbnailURL,
                uploader: privacyMedia.creator
            )
        }

        if let captureSite = playerCaptureSite(for: url) {
            return try await resolvePlayerCaptureMediaInfo(url: url, site: captureSite, path: path, proxy: proxy)
        }

        if isBoyfriendTVURL(url),
           let btvMedia = try await resolveBoyfriendTVMediaInfo(
               url: url,
               rawCookies: rawCookies,
               rawUserAgent: rawUserAgent,
               browserCookieSource: browserCookieSource
           ) {
                var btvArgs = [
                    path,
                    "--ignore-config",
                    "--dump-json",
                    "--no-playlist",
                    "--no-warnings"
                ]
                appendSiteSpecificArgs(for: btvMedia.embedURL, to: &btvArgs)
                if let proxy = proxy, !proxy.isEmpty {
                    btvArgs.append(contentsOf: ["--proxy", proxy])
                }
                btvArgs.append("--")
                btvArgs.append(btvMedia.streamURL)

                var parsedInfo: MediaInfo? = nil
                do {
                    let output = try await runCommand(btvArgs)
                    if let data = output.data(using: .utf8) {
                        parsedInfo = try? JSONDecoder().decode(MediaInfo.self, from: data)
                    }
                } catch {
                    if error is CancellationError { throw error }
                    try Task.checkCancellation()
                    LoggerService.shared.log("BoyfriendTV stream metadata probe failed: \(error.localizedDescription); synthesizing MediaInfo directly", level: .debug)
                }
                try Task.checkCancellation()

                let synthesizedFormats = parseBoyfriendTVFormats(from: btvMedia.streamURL)
                let resolvedFormats = (parsedInfo?.formats?.isEmpty == false) ? parsedInfo?.formats : synthesizedFormats

                return MediaInfo(
                    id: url,
                    title: btvMedia.title,
                    description: parsedInfo?.description,
                    thumbnail: parsedInfo?.thumbnail ?? btvMedia.thumbnailURL,
                    duration: parsedInfo?.duration,
                    uploader: parsedInfo?.uploader ?? "Protected Site",
                    uploadDate: parsedInfo?.uploadDate,
                    viewCount: parsedInfo?.viewCount,
                    likeCount: parsedInfo?.likeCount,
                    formats: resolvedFormats,
                    subtitles: parsedInfo?.subtitles,
                    automaticCaptions: parsedInfo?.automaticCaptions,
                    chapters: parsedInfo?.chapters,
                    playlist: nil,
                    playlistIndex: nil,
                    playlistCount: nil,
                    webpageUrl: btvMedia.embedURL,
                    originalUrl: btvMedia.streamURL,
                    formatProtocol: "m3u8_native",
                    manifestUrl: btvMedia.streamURL
                )
        }

        if isBeegURL(url),
           let beegMedia = try await resolveBeegMediaInfo(url: url, proxy: proxy) {
            var beegArgs = [
                path,
                "--ignore-config",
                "--dump-json",
                "--no-playlist",
                "--no-warnings"
            ]
            appendSiteSpecificArgs(for: beegMedia.streamURL, to: &beegArgs)
            if let proxy = proxy, !proxy.isEmpty {
                beegArgs.append(contentsOf: ["--proxy", proxy])
            }
            beegArgs.append("--")
            beegArgs.append(beegMedia.streamURL)

            var parsedInfo: MediaInfo? = nil
            do {
                let output = try await runCommand(beegArgs)
                if let data = output.data(using: .utf8) {
                    parsedInfo = try? JSONDecoder().decode(MediaInfo.self, from: data)
                }
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                LoggerService.shared.log("Beeg stream metadata probe failed: \(error.localizedDescription); synthesizing MediaInfo directly", level: .debug)
            }
            try Task.checkCancellation()

            let synthesizedFormats = Self.parseBeegFormats(from: beegMedia.streamURL)
            let resolvedFormats = (parsedInfo?.formats?.isEmpty == false) ? parsedInfo?.formats : synthesizedFormats
            let resolvedDuration: Double? = {
                if let dur = beegMedia.duration, dur > 0 {
                    return Double(dur)
                }
                return parsedInfo?.duration
            }()
            let resolvedThumbnail: String? = beegMedia.thumbnailURL ?? parsedInfo?.thumbnail
            let resolvedUploader: String = parsedInfo?.uploader ?? "Beeg"

            var media = MediaInfo(
                id: url,
                title: beegMedia.title,
                description: parsedInfo?.description,
                thumbnail: resolvedThumbnail,
                duration: resolvedDuration,
                uploader: resolvedUploader,
                uploadDate: parsedInfo?.uploadDate,
                viewCount: parsedInfo?.viewCount,
                likeCount: parsedInfo?.likeCount,
                formats: resolvedFormats,
                subtitles: parsedInfo?.subtitles,
                automaticCaptions: parsedInfo?.automaticCaptions,
                chapters: parsedInfo?.chapters,
                playlist: nil,
                playlistIndex: nil,
                playlistCount: nil,
                webpageUrl: url,
                originalUrl: beegMedia.streamURL,
                formatProtocol: "m3u8_native",
                manifestUrl: beegMedia.streamURL
            )
            media.fetchedAt = Date()
            return media
        }

        if isGuywhURL(url),
           let guywhMedia = await resolveGuywhMediaInfo(url: url, rawCookies: rawCookies) {
                let quality = guywhMedia.quality ?? "720p"
                let height = Int(quality.replacingOccurrences(of: "p", with: "")) ?? 720
                let format = MediaFormat(
                    formatId: quality,
                    ext: "mp4",
                    resolution: Self.assumedWidescreenResolution(height: height),
                    fps: 30.0,
                    vcodec: "h264",
                    acodec: "aac",
                    tbr: 2500,
                    manifestUrl: guywhMedia.streamURL
                )
                return MediaInfo(
                    id: url,
                    title: guywhMedia.title,
                    thumbnail: guywhMedia.thumbnailURL,
                    duration: guywhMedia.duration,
                    uploader: "Protected Site",
                    formats: [format],
                    webpageUrl: guywhMedia.embedURL,
                    originalUrl: guywhMedia.streamURL,
                    formatProtocol: guywhMedia.streamURL.contains(".m3u8") ? "m3u8_native" : "https",
                    manifestUrl: guywhMedia.streamURL
                )
        }

        if isGFFURL(url) {
            LoggerService.shared.log("Initiating protected-site media info resolution for: \(LoggerService.sanitizeURLForLog(url))", level: .info)
            if let gffMedia = try await resolveGFFMediaInfo(url: url) {
                LoggerService.shared.log("Protected-site media successfully extracted: '\(gffMedia.title)' with stream: \(LoggerService.sanitizeURLForLog(gffMedia.streamURL))", level: .info)
                let quality = gffMedia.quality ?? "720p"
                let height = Int(quality.replacingOccurrences(of: "p", with: "")) ?? 720
                let format = MediaFormat(
                    formatId: quality,
                    ext: "mp4",
                    resolution: Self.assumedWidescreenResolution(height: height),
                    fps: 30.0,
                    vcodec: "h264",
                    acodec: "aac",
                    tbr: 2500,
                    manifestUrl: gffMedia.streamURL
                )
                return MediaInfo(
                    id: url,
                    title: gffMedia.title,
                    thumbnail: gffMedia.thumbnailURL,
                    duration: gffMedia.duration,
                    uploader: "Protected Site",
                    formats: [format],
                    webpageUrl: gffMedia.embedURL,
                    originalUrl: gffMedia.streamURL,
                    formatProtocol: gffMedia.streamURL.contains(".m3u8") ? "m3u8_native" : "https",
                    manifestUrl: gffMedia.streamURL
                )
            } else {
                LoggerService.shared.log("Protected-site resolver could not resolve media directly. Falling back to yt-dlp native extraction...", level: .warning)
            }
        }

        if isBestCamURL(url) {
            LoggerService.shared.log("Initiating protected-site media info resolution for: \(LoggerService.sanitizeURLForLog(url))", level: .info)
            if let bestCamMedia = await resolveBestCamMediaInfo(url: url, rawCookies: rawCookies) {
                LoggerService.shared.log("Protected-site media successfully extracted: '\(bestCamMedia.title)' with \(bestCamMedia.allSources.count) format(s)", level: .info)
                let formats: [MediaFormat] = bestCamMedia.allSources.map { src in
                    let quality = src.label
                    let height = Int(quality.replacingOccurrences(of: "p", with: "")) ?? 720
                    return MediaFormat(
                        formatId: quality,
                        ext: "mp4",
                        resolution: Self.assumedWidescreenResolution(height: height),
                        fps: 30.0,
                        vcodec: src.codec.isEmpty ? "h264" : src.codec,
                        acodec: "aac",
                        tbr: nil,
                        filesize: src.size > 0 ? src.size : nil,
                        formatNote: src.path.components(separatedBy: "/").last,
                        manifestUrl: "\(src.url)/\(src.path)"
                    )
                }
                return MediaInfo(
                    id: url,
                    title: bestCamMedia.title,
                    thumbnail: bestCamMedia.thumbnailURL,
                    duration: bestCamMedia.duration,
                    uploader: "Protected Site",
                    formats: formats.isEmpty ? nil : formats,
                    webpageUrl: bestCamMedia.embedURL,
                    originalUrl: bestCamMedia.streamURL,
                    formatProtocol: bestCamMedia.streamURL.contains(".m3u8") ? "m3u8_native" : "https",
                    manifestUrl: bestCamMedia.streamURL
                )
            } else {
                LoggerService.shared.log("Protected-site resolver could not resolve media directly. Falling back to yt-dlp native extraction...", level: .warning)
            }
        }

        if isStarwankURL(url) {
            LoggerService.shared.log("Initiating protected-site media info resolution for: \(LoggerService.sanitizeURLForLog(url))", level: .info)
            if let starwankMedia = await resolveStarwankMediaInfo(url: url, rawCookies: rawCookies) {
                LoggerService.shared.log("Protected-site media successfully extracted: '\(starwankMedia.title)' with \(starwankMedia.allSources.count) format(s)", level: .info)
                let formats = Self.protectedSiteFormats(
                    from: starwankMedia.allSources.map { ($0.label, $0.url, $0.height) }
                )
                return MediaInfo(
                    id: url,
                    title: starwankMedia.title,
                    thumbnail: starwankMedia.thumbnailURL,
                    duration: starwankMedia.duration,
                    uploader: "StarWank",
                    formats: formats.isEmpty ? nil : formats,
                    webpageUrl: starwankMedia.embedURL,
                    originalUrl: starwankMedia.streamURL,
                    formatProtocol: starwankMedia.streamURL.contains(".m3u8") ? "m3u8_native" : "https",
                    manifestUrl: starwankMedia.streamURL
                )
            } else {
                LoggerService.shared.log("Starwank resolver could not resolve media directly. Falling back to yt-dlp native extraction...", level: .warning)
            }
        }

        if isPussyspaceURL(url) {
            LoggerService.shared.log("Initiating PussySpace media info resolution for: \(LoggerService.sanitizeURLForLog(url))", level: .info)
            if let pussyMedia = await resolvePussyspaceMediaInfo(url: url, rawCookies: rawCookies) {
                LoggerService.shared.log("PussySpace media successfully extracted: '\(pussyMedia.title)' with \(pussyMedia.allSources.count) format(s)", level: .info)
                let formats = Self.protectedSiteFormats(
                    from: pussyMedia.allSources.map { ($0.label, $0.url, $0.height) }
                )
                return MediaInfo(
                    id: url,
                    title: pussyMedia.title,
                    thumbnail: pussyMedia.thumbnailURL,
                    duration: pussyMedia.duration,
                    uploader: "PussySpace",
                    formats: formats.isEmpty ? nil : formats,
                    webpageUrl: pussyMedia.embedURL,
                    originalUrl: pussyMedia.streamURL,
                    formatProtocol: pussyMedia.streamURL.contains(".m3u8") ? "m3u8_native" : "https",
                    manifestUrl: pussyMedia.streamURL
                )
            } else {
                LoggerService.shared.log("PussySpace resolver could not resolve media directly. Falling back to yt-dlp native extraction...", level: .warning)
            }
        }

        var args = [
            path,
            "--ignore-config",
            "--dump-json",
            "--no-playlist",
            "--no-warnings"
        ]
        appendJsRuntimeArgs(to: &args)
        if let proxy = proxy, !proxy.isEmpty {
            args.append(contentsOf: ["--proxy", proxy])
        }

        var secureCookieFile: SecureCookieFile? = nil
        defer {
            secureCookieFile?.cleanup()
        }

        let sucuriCookie = await resolveSucuriCookie(for: url)
        let requestUserAgent = sucuriCookie == nil ? rawUserAgent : Self.sucuriUserAgent
        var additionalCookies: [(name: String, value: String)] = []
        if let sc = sucuriCookie {
            additionalCookies.append((name: sc.name, value: sc.value))
        }

        if (rawCookies?.isEmpty == false) || !additionalCookies.isEmpty,
           let cookieFile = try requiredCookieFile(url: url, rawCookies: rawCookies, additionalCookies: additionalCookies) {
            secureCookieFile = cookieFile
            args.append(contentsOf: ["--cookies", cookieFile.path])
            if sucuriCookie != nil {
                LoggerService.shared.log("Using temporary Sucuri cookie in consolidated file for \(hostForLog(url)) (cookie values not logged)", level: .info)
            }
            if let raw = rawCookies, !raw.isEmpty {
                LoggerService.shared.log("Using session cookies passed from browser extension for \(hostForLog(url))", level: .info)
            }
        }
        if rawCookies?.isEmpty != false {
            let usingBrowserCookies = appendCookieArgs(
                for: url,
                to: &args,
                force: forceBrowserCookies,
                browserOverride: browserCookieSource
            )
            logCookieUsage(for: url, usingBrowserCookies: usingBrowserCookies)
        }

        appendSiteSpecificArgs(for: url, rawUserAgent: requestUserAgent, to: &args)
        args.append("--")
        args.append(url)

        do {
            let output = try await runCommand(args)
            guard let data = output.data(using: .utf8) else { throw YtdlpError.parseError }
            do {
                var info = try JSONDecoder().decode(MediaInfo.self, from: data)
                info.rawJSON = data
                info.fetchedAt = Date()
                return info
            } catch {
                // A post with several videos: --dump-json prints one object per video.
                if output.split(whereSeparator: \.isNewline).filter({ $0.hasPrefix("{") }).count > 1 {
                    LoggerService.shared.log("Metadata has several JSON objects (\(error)); trying the playlist summary", level: .info)
                    return try await fetchPlaylistSummaryInfo(
                        path: path,
                        url: url,
                        rawCookies: rawCookies,
                        rawUserAgent: rawUserAgent,
                        browserCookieSource: browserCookieSource,
                        proxy: proxy
                    )
                }
                LoggerService.shared.log("Failed to decode MediaInfo JSON: \(error)", level: .error)
                throw YtdlpError.parseError
            }
        } catch {
            let usingBrowserCookies = args.contains("--cookies-from-browser")
            if shouldRetryWithBrowserCookies(
                error: error,
                url: url,
                usingBrowserCookies: usingBrowserCookies,
                forceBrowserCookies: forceBrowserCookies,
                browserCookieSource: browserCookieSource
            ) {
                LoggerService.shared.log("Retrying metadata extraction with configured browser cookies", level: .info)
                var retryOptions = options
                retryOptions.forceBrowserCookies = true
                // Extension cookies skip browser cookies entirely; the retry uses the browser's instead.
                retryOptions.rawCookies = nil
                return try await fetchSingleVideoInfo(path: path, url: url, options: retryOptions)
            }
            let isTransientNet = !usesBrowserTransport(url) && Self.isTransientNetworkError(String(describing: error))
            if allowPhantomJSRetry && (Self.isPhantomJSError(error) || isTransientNet) {
                let reason = Self.isPhantomJSError(error) ? "Anti-bot challenge / PhantomJS error" : "Transient network/VPN error"
                LoggerService.shared.log("\(reason) encountered. Retrying metadata extraction with fresh connection...", level: .warning)
                if processRunner is DefaultYtdlpProcessRunner {
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                }
                var retryOptions = options
                retryOptions.allowPhantomJSRetry = false
                return try await fetchSingleVideoInfo(path: path, url: url, options: retryOptions)
            }
            throw mapSiteSpecificError(
                error,
                url: url,
                browserCookieSource: browserCookieSource
            )
        }
    }

    private func fetchPlaylistSummaryInfo(
        path: String,
        url: String,
        rawCookies: String? = nil,
        rawUserAgent: String? = nil,
        browserCookieSource: String? = nil,
        proxy: String? = nil
    ) async throws -> MediaInfo {
        var args = [
            path,
            "--ignore-config",
            "--dump-single-json",
            "--flat-playlist",
            "--no-warnings"
        ]
        appendJsRuntimeArgs(to: &args)
        if let proxy = proxy, !proxy.isEmpty {
            args.append(contentsOf: ["--proxy", proxy])
        }

        var secureCookieFile: SecureCookieFile? = nil
        defer {
            secureCookieFile?.cleanup()
        }

        let sucuriCookie = await resolveSucuriCookie(for: url)
        let requestUserAgent = sucuriCookie == nil ? rawUserAgent : Self.sucuriUserAgent
        var additionalCookies: [(name: String, value: String)] = []
        if let sc = sucuriCookie {
            additionalCookies.append((name: sc.name, value: sc.value))
        }

        if (rawCookies?.isEmpty == false) || !additionalCookies.isEmpty,
           let cookieFile = try requiredCookieFile(url: url, rawCookies: rawCookies, additionalCookies: additionalCookies) {
            secureCookieFile = cookieFile
            args.append(contentsOf: ["--cookies", cookieFile.path])
            if sucuriCookie != nil {
                LoggerService.shared.log("Using temporary Sucuri cookie in consolidated file for \(hostForLog(url)) (cookie values not logged)", level: .info)
            }
            if let raw = rawCookies, !raw.isEmpty {
                LoggerService.shared.log("Using session cookies passed from browser extension for \(hostForLog(url))", level: .info)
            }
        }
        if rawCookies?.isEmpty != false {
            let usingBrowserCookies = appendCookieArgs(for: url, to: &args, browserOverride: browserCookieSource)
            logCookieUsage(for: url, usingBrowserCookies: usingBrowserCookies)
        }

        if let exactUA = requestUserAgent?.trimmingCharacters(in: .whitespacesAndNewlines), !exactUA.isEmpty {
            args.append(contentsOf: ["--user-agent", exactUA])
            args.append(contentsOf: [
                "--extractor-args",
                "generic:impersonate=\(recuImpersonationTarget(rawUserAgent: exactUA, browserCookieSource: browserCookieSource))"
            ])
        } else {
            args.append(contentsOf: [
                "--extractor-args",
                "generic:impersonate=\(recuImpersonationTarget(rawUserAgent: nil, browserCookieSource: browserCookieSource))"
            ])
        }
        args.append("--")
        args.append(url)

        let output = try await runCommand(args)
        guard let data = output.data(using: .utf8) else { throw YtdlpError.parseError }

        let decoder = JSONDecoder()
        // A playlist-looking URL (for example a "?p=" post link) can resolve to a
        // single video; only a real multi-entry result may be summarized without formats.
        struct ResultKind: Decodable {
            let type: String?
            enum CodingKeys: String, CodingKey {
                case type = "_type"
            }
        }
        let resultType = (try? decoder.decode(ResultKind.self, from: data))?.type
        guard resultType == "playlist" || resultType == "multi_video" else {
            throw YtdlpError.parseError
        }
        let info = try decoder.decode(MediaInfo.self, from: data)

        return MediaInfo(
            id: info.id,
            title: info.title,
            description: info.description,
            thumbnail: info.thumbnail, // Bazen playlist thumbnail gelir
            duration: nil,
            uploader: info.uploader,
            uploadDate: nil,
            viewCount: info.viewCount,
            likeCount: nil,
            formats: nil,
            subtitles: nil,
            automaticCaptions: nil,
            chapters: nil,
            playlist: info.id, // Playlist olduğunu belirtmek için ID'yi buraya da koyuyoruz
            playlistIndex: nil,
            playlistCount: info.playlistCount ?? info.viewCount // Bazen viewCount yerine entry count gelebilir
        )
    }

    func fetchPlaylistInfo(
        url: String,
        rawCookies: String? = nil,
        rawUserAgent: String? = nil,
        browserCookieSource: String? = nil,
        proxy: String? = nil
    ) async throws -> [MediaInfo] {
        let signpost = Signposts.begin("Metadata extraction")
        defer { Signposts.end("Metadata extraction", signpost) }
        // The Sucuri probe makes its own request; the binding routes it too.
        return try await EgressBoundary.$ytdlpExecutablePath.withValue(resolvedYtdlpBinary?.path) {
            try await EgressBoundary.$proxyURL.withValue(proxy ?? EgressBoundary.proxyURL) {
                try await fetchPlaylistInfoWithinBoundary(
                    url: url,
                    rawCookies: rawCookies,
                    rawUserAgent: rawUserAgent,
                    browserCookieSource: browserCookieSource,
                    proxy: proxy
                )
            }
        }
    }

    private func fetchPlaylistInfoWithinBoundary(
        url: String,
        rawCookies: String?,
        rawUserAgent: String?,
        browserCookieSource: String?,
        proxy: String?
    ) async throws -> [MediaInfo] {
        let path = try await validatedYtdlpPath()

        var args = [
            path.path,
            "--ignore-config",
            "--dump-json",
            "--flat-playlist",
            "--no-warnings"
        ]
        appendJsRuntimeArgs(to: &args)
        if let proxy = proxy, !proxy.isEmpty {
            args.append(contentsOf: ["--proxy", proxy])
        }

        var secureCookieFile: SecureCookieFile? = nil
        defer {
            secureCookieFile?.cleanup()
        }

        let sucuriCookie = await resolveSucuriCookie(for: url)
        let requestUserAgent = sucuriCookie == nil ? rawUserAgent : Self.sucuriUserAgent
        var additionalCookies: [(name: String, value: String)] = []
        if let sc = sucuriCookie {
            additionalCookies.append((name: sc.name, value: sc.value))
        }

        if (rawCookies?.isEmpty == false) || !additionalCookies.isEmpty,
           let cookieFile = try requiredCookieFile(url: url, rawCookies: rawCookies, additionalCookies: additionalCookies) {
            secureCookieFile = cookieFile
            args.append(contentsOf: ["--cookies", cookieFile.path])
            if sucuriCookie != nil {
                LoggerService.shared.log("Using temporary Sucuri cookie in consolidated file for \(hostForLog(url)) (cookie values not logged)", level: .info)
            }
            if let raw = rawCookies, !raw.isEmpty {
                LoggerService.shared.log("Using session cookies passed from browser extension for \(hostForLog(url))", level: .info)
            }
        }
        if rawCookies?.isEmpty != false {
            let usingBrowserCookies = appendCookieArgs(for: url, to: &args, browserOverride: browserCookieSource)
            logCookieUsage(for: url, usingBrowserCookies: usingBrowserCookies)
        }

        let parsedHost = (URL(string: url)?.host ?? url).lowercased()
        let isYouTube = parsedHost == "youtube.com" || parsedHost.hasSuffix(".youtube.com") || parsedHost == "youtu.be" || parsedHost.hasSuffix(".youtu.be")
        if let exactUA = requestUserAgent?.trimmingCharacters(in: .whitespacesAndNewlines), !exactUA.isEmpty {
            args.append(contentsOf: ["--user-agent", exactUA])
            args.append(contentsOf: ["--add-header", "Accept-Language:en-US,en;q=0.9"])
            if !isYouTube {
                args.append(contentsOf: [
                    "--extractor-args",
                    "generic:impersonate=\(recuImpersonationTarget(rawUserAgent: exactUA, browserCookieSource: browserCookieSource))"
                ])
            }
        } else if !isYouTube {
            args.append(contentsOf: [
                "--extractor-args",
                "generic:impersonate=\(recuImpersonationTarget(rawUserAgent: nil, browserCookieSource: browserCookieSource))"
            ])
        }
        args.append("--")
        args.append(url)

        let output = try await runCommand(args)

        var results: [MediaInfo] = []
        var malformed = 0
        var firstError: Error?
        let decoder = JSONDecoder()

        // Bolt Performance Optimization: Avoid intermediate String allocations when splitting
        if let data = output.data(using: .utf8) {
            let newline = UInt8(ascii: "\n")
            // stderr shares the pipe, so only lines that open a JSON object are records.
            for lineData in data.split(separator: newline) where lineData.first == UInt8(ascii: "{") {
                do {
                    results.append(try decoder.decode(MediaInfo.self, from: Data(lineData)))
                } catch {
                    malformed += 1
                    firstError = firstError ?? error
                }
            }
        }
        if malformed > 0 {
            LoggerService.shared.log(
                "[Playlist] stage=metadata skipped \(malformed) unreadable entries, kept \(results.count): \(firstError?.localizedDescription ?? "")",
                level: .warning
            )
            if results.isEmpty {
                throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_yt_dlp_returned_playlist_data"))
            }
        }

        return results
    }

    /// Add Download can ask for metadata while launch setup is still validating
    /// yt-dlp; wait for that instead of reporting it missing.
    private func validatedYtdlpPath() async throws -> URL {
        if ytdlpPath == nil, queueWaitsForInitialSetup {
            startSetup()
            await ytdlpSetupTask?.value
        }
        guard let path = ytdlpPath else { throw YtdlpError.notFound }
        return path
    }

    /// Supplied cookies are what makes the request authenticated; a file that
    /// can't be written must fail here, not turn into a misleading sign-in error.
    private func requiredCookieFile(
        url: String,
        rawCookies: String?,
        additionalCookies: [(name: String, value: String)]
    ) throws -> SecureCookieFile? {
        do {
            return try SecureCookieFile.create(url: url, rawCookies: rawCookies, additionalCookies: additionalCookies)
        } catch {
            LoggerService.shared.log("Could not prepare session cookies for \(hostForLog(url)): \(error.localizedDescription)", level: .error)
            throw YtdlpError.downloadFailed(key: "cookie_prepare_failed", cause: error)
        }
    }

public struct DownloadResult: Sendable {
    public let files: [URL]
    public let primaryFile: URL?
    /// yt-dlp failed some playlist entries after others finished.
    public let partialFailure: String?

    public init(files: [URL], primaryFile: URL? = nil, partialFailure: String? = nil) {
        self.files = files
        self.primaryFile = primaryFile ?? files.first
        self.partialFailure = partialFailure
    }

}

    private struct ReusedDirectMedia {
        let streamURL: String
        let title: String?
        let embedURL: String?
        let thumbnailURL: String?
        let formatNote: String?
    }

    /// Validates a stream URL returned by a site resolver or cached metadata before
    /// passing it to yt-dlp. Requires `https`, no embedded credentials, and a host that is not
    /// a private name or address literal. It does not resolve DNS: only the egress proxy
    /// guarantees a public destination, and only for `enforcePublicNetworkBoundary` jobs.
    nonisolated static func isAllowedResolvedStreamURL(
        _ rawValue: String,
        allowedHostCheck: ((URL) -> Bool)? = nil
    ) -> Bool {
        guard let url = URL(string: rawValue),
              url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              ExternalDownloadTargetPolicy.isAllowed(url, resolveDNS: false) else {
            return false
        }
        if let allowedHostCheck {
            return allowedHostCheck(url)
        }
        return true
    }

    private func reusedDirectMedia(
        mediaInfo: MediaInfo?,
        selectedFormatId: String?,
        normalizedURL: String,
        fallbackEmbedURL: String,
        fallbackIsAllowed: (String) -> Bool = { _ in true }
    ) -> ReusedDirectMedia? {
        guard Self.resolvedStreamIsFresh(mediaInfo) else { return nil }
        if let selectedId = selectedFormatId,
           let matched = mediaInfo?.formats?.first(where: {
               $0.formatId.lowercased() == selectedId.lowercased() ||
               $0.formatId.replacingOccurrences(of: "p", with: "").lowercased() ==
                   selectedId.replacingOccurrences(of: "p", with: "").lowercased()
           }),
           let streamURL = matched.manifestUrl,
           !streamURL.isEmpty,
           Self.isAllowedResolvedStreamURL(streamURL) {
            return ReusedDirectMedia(
                streamURL: streamURL,
                title: mediaInfo?.title,
                embedURL: mediaInfo?.webpageUrl ?? fallbackEmbedURL,
                thumbnailURL: mediaInfo?.thumbnail,
                formatNote: matched.formatNote
            )
        }

        if let streamURL = mediaInfo?.manifestUrl ?? mediaInfo?.originalUrl,
           !streamURL.isEmpty,
           streamURL != normalizedURL,
           Self.isAllowedResolvedStreamURL(streamURL),
           fallbackIsAllowed(streamURL) {
            return ReusedDirectMedia(
                streamURL: streamURL,
                title: mediaInfo?.title,
                embedURL: mediaInfo?.webpageUrl ?? fallbackEmbedURL,
                thumbnailURL: mediaInfo?.thumbnail,
                formatNote: nil
            )
        }

        return nil
    }

    /// Heights come from page text; a huge one must not trap the Int conversion.
    nonisolated static func assumedWidescreenResolution(height: Int) -> String {
        let clamped = min(max(height, 0), 16_384)
        return "\(clamped * 16 / 9)x\(clamped)"
    }

    private static func protectedSiteFormats(
        from sources: [(label: String, url: String, height: Int)]
    ) -> [MediaFormat] {
        sources.map { source in
            MediaFormat(
                formatId: source.label,
                ext: "mp4",
                resolution: Self.assumedWidescreenResolution(height: source.height),
                fps: 30.0,
                vcodec: "h264",
                acodec: "aac",
                tbr: nil,
                filesize: nil,
                manifestUrl: source.url
            )
        }
    }

    func download(
        url: String,
        options: DownloadOptions,
        mediaInfo: MediaInfo? = nil,
        processController: DownloadProcessController? = nil,
        temporaryDirectory: URL? = nil,
        onProgress: @escaping @Sendable (Double, String?, String?) -> Void,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadResult {
        // Only DRM is final. A failed format check may be a transient CDN error,
        // and signed streams are extracted and checked again by the download.
        if let formats = mediaInfo?.formats, !formats.isEmpty {
            if formats.allSatisfy(\.isKnownDRM) { throw YtdlpError.noDownloadableFormats }
            if let selection = options.selectedFormatId {
                let ids = selection.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
                if formats.contains(where: { $0.isKnownDRM && ids.contains($0.formatId) }) {
                    throw YtdlpError.downloadFailed(LanguageService.s("drm_protected"))
                }
            }
        }
        let boundaryProxy = options.enforcePublicNetworkBoundary ? try await egressProxyURL() : nil
        return try await EgressBoundary.$ytdlpExecutablePath.withValue(resolvedYtdlpBinary?.path) {
            try await EgressBoundary.$proxyURL.withValue(boundaryProxy) {
                try await downloadWithinBoundary(
                    url: url,
                    options: options,
                    mediaInfo: mediaInfo,
                    processController: processController,
                    temporaryDirectory: temporaryDirectory,
                    onProgress: onProgress,
                    onOutput: onOutput
                )
            }
        }
    }

    private func downloadWithinBoundary(
        url: String,
        options: DownloadOptions,
        mediaInfo: MediaInfo?,
        processController: DownloadProcessController?,
        temporaryDirectory: URL?,
        onProgress: @escaping @Sendable (Double, String?, String?) -> Void,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadResult {
        guard let path = ytdlpPath else {
            throw YtdlpError.notFound
        }
        let normalizedURL = normalizeURLForYtdlp(url)
        var targetURL = normalizedURL
        var formatOptions = options
        var formatMediaInfo = mediaInfo
        var customResolvedTitle: String? = nil
        var customEmbedURL: String? = nil
        var customThumbnailURL: String? = nil
        var bestCamDecryptionKey: String? = nil
        // Protected-site resolvers default to their first source. Without an
        // explicit pick, reuse the source the selection logic chose so the
        // resolution ceiling applies to the stream actually downloaded.
        let protectedFormatId = options.selectedFormatId
            ?? mediaInfo?.resolveSelectedFormats(options: options).first(where: { !$0.isAudioOnly })?.formatId

        var recuUserAgent: String?
        var privacyUserAgent: String?
        var privacyHeaders: [PrivacyCapturedHeader] = []
        if isRecuURL(url) {
            // Time ranges download through ffmpeg, which cannot add the segment `check`
            // parameter below, so every segment would fail with 422.
            if let start = options.timeFrameStart, let end = options.timeFrameEnd,
               Self.isValidTimeFrame(start), Self.isValidTimeFrame(end) {
                throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_recu_me_recordings_can_t"))
            }
            // Recu signs the playlist for the user-agent of the session that resolved
            // it (any other agent gets 404), so resolve fresh and download with it.
            let recuMedia = try await resolveRecuMediaInfo(url: normalizedURL)
            targetURL = recuMedia.playlistURL
            customResolvedTitle = recuMedia.title
            customEmbedURL = recuMedia.pageURL
            customThumbnailURL = recuMedia.thumbnailURL
            recuUserAgent = recuMedia.userAgent
        } else if isPrivacyURL(url) {
            let privacyMedia = try await resolvePrivacyMediaInfo(
                url: normalizedURL,
                rawCookies: options.rawCookies,
                browserCookieSource: options.browserCookieSource
            )
            targetURL = privacyMedia.playlistURL
            customResolvedTitle = privacyMedia.title
            customEmbedURL = privacyMedia.frameURL
            customThumbnailURL = privacyMedia.thumbnailURL
            privacyUserAgent = privacyMedia.userAgent
            privacyHeaders = privacyMedia.headers
        } else if isBoyfriendTVURL(url) {
            if let streamURL = mediaInfo?.manifestUrl ?? mediaInfo?.originalUrl, !streamURL.isEmpty,
               Self.isAllowedResolvedStreamURL(streamURL, allowedHostCheck: { self.isBoyfriendTVURL($0.absoluteString) }),
               Self.resolvedStreamIsFresh(mediaInfo) {
                targetURL = resolveBoyfriendTVStreamURLForDownload(streamURL: streamURL, options: options)
                customResolvedTitle = mediaInfo?.title
                customEmbedURL = mediaInfo?.webpageUrl
                customThumbnailURL = mediaInfo?.thumbnail
            } else if let btvMedia = try await resolveBoyfriendTVMediaInfo(
                url: url,
                rawCookies: options.rawCookies,
                rawUserAgent: options.rawUserAgent,
                browserCookieSource: options.browserCookieSource
            ) {
                targetURL = resolveBoyfriendTVStreamURLForDownload(streamURL: btvMedia.streamURL, options: options)
                customResolvedTitle = btvMedia.title
                customEmbedURL = btvMedia.embedURL
                customThumbnailURL = btvMedia.thumbnailURL
            }
        } else if isBeegURL(url) {
            if let streamURL = mediaInfo?.manifestUrl ?? mediaInfo?.originalUrl,
               let parsedStream = URL(string: streamURL), Self.isBeegStreamURL(parsedStream),
               Self.resolvedStreamIsFresh(mediaInfo) {
                targetURL = streamURL
                customResolvedTitle = mediaInfo?.title
                customEmbedURL = mediaInfo?.webpageUrl
                customThumbnailURL = mediaInfo?.thumbnail
            } else if let beegMedia = try await resolveBeegMediaInfo(url: url, proxy: EgressBoundary.proxyURL) {
                targetURL = beegMedia.streamURL
                customResolvedTitle = beegMedia.title
                customEmbedURL = beegMedia.pageURL
                customThumbnailURL = beegMedia.thumbnailURL
            }
        } else if let captureSite = playerCaptureSite(for: url) {
            // The captured stream while its player token is surely valid; else (also
            // for a recovered queue item, which has no capture time) capture again.
            let media: MediaInfo
            if let mediaInfo, let stream = mediaInfo.manifestUrl, !stream.isEmpty, playerCaptureSite(for: stream) == nil,
               Self.isAllowedResolvedStreamURL(stream),
               let fetchedAt = mediaInfo.fetchedAt, Date().timeIntervalSince(fetchedAt) < Self.resolvedStreamMaxAge {
                media = mediaInfo
            } else {
                media = try await resolvePlayerCaptureMediaInfo(
                    url: normalizedURL, site: captureSite, path: path.path, proxy: EgressBoundary.proxyURL
                )
                // A new capture may come from another player: pick formats from it,
                // and drop a chosen format id that this stream doesn't offer.
                formatMediaInfo = media
                let offered = Set(media.formats?.map(\.formatId) ?? [])
                if let chosen = formatOptions.selectedFormatId,
                   !chosen.split(separator: "+").allSatisfy({ offered.contains(String($0)) }) {
                    formatOptions.selectedFormatId = nil
                }
            }
            var stream = media.manifestUrl.flatMap { Self.isAllowedResolvedStreamURL($0) ? $0 : nil }
            if captureSite.source == .pageFiles {
                let pick = formatOptions.selectedFormatId
                    ?? media.resolveSelectedFormats(options: formatOptions).first(where: { !$0.isAudioOnly })?.formatId
                if let chosenStream = media.formats?.first(where: { $0.formatId == pick })?.manifestUrl,
                   Self.isAllowedResolvedStreamURL(chosenStream) {
                    stream = chosenStream
                }
            }
            targetURL = stream ?? targetURL
            customResolvedTitle = media.title
            customEmbedURL = media.webpageUrl
            customThumbnailURL = media.thumbnail
        } else if isGuywhURL(url) {
            if let reused = reusedDirectMedia(
                mediaInfo: mediaInfo,
                selectedFormatId: protectedFormatId,
                normalizedURL: normalizedURL,
                fallbackEmbedURL: url
            ) {
                (targetURL, customResolvedTitle, customEmbedURL, customThumbnailURL) =
                    (reused.streamURL, reused.title, reused.embedURL, reused.thumbnailURL)
            } else if let guywhMedia = await resolveGuywhMediaInfo(url: url, rawCookies: options.rawCookies) {
                targetURL = guywhMedia.streamURL
                customResolvedTitle = guywhMedia.title
                customEmbedURL = guywhMedia.embedURL
                customThumbnailURL = guywhMedia.thumbnailURL
            }
        } else if isGFFURL(url) {
            if let reused = reusedDirectMedia(
                mediaInfo: mediaInfo,
                selectedFormatId: protectedFormatId,
                normalizedURL: normalizedURL,
                fallbackEmbedURL: url
            ) {
                (targetURL, customResolvedTitle, customEmbedURL, customThumbnailURL) =
                    (reused.streamURL, reused.title, reused.embedURL, reused.thumbnailURL)
            } else if let gffMedia = try await resolveGFFMediaInfo(url: url) {
                targetURL = gffMedia.streamURL
                customResolvedTitle = gffMedia.title
                customEmbedURL = gffMedia.embedURL
                customThumbnailURL = gffMedia.thumbnailURL
            }
        } else if isBestCamURL(url) {
            if let reused = reusedDirectMedia(
                mediaInfo: mediaInfo,
                selectedFormatId: protectedFormatId,
                normalizedURL: normalizedURL,
                fallbackEmbedURL: url
            ) {
                (targetURL, customResolvedTitle, customEmbedURL, customThumbnailURL) =
                    (reused.streamURL, reused.title, reused.embedURL, reused.thumbnailURL)
                bestCamDecryptionKey = reused.formatNote ?? URL(string: reused.streamURL)?.lastPathComponent
            } else if let bestCamMedia = await resolveBestCamMediaInfo(
                url: url,
                rawCookies: options.rawCookies,
                requestedFormat: protectedFormatId
            ) {
                targetURL = bestCamMedia.streamURL
                customResolvedTitle = bestCamMedia.title
                customEmbedURL = bestCamMedia.embedURL
                customThumbnailURL = bestCamMedia.thumbnailURL
                bestCamDecryptionKey = bestCamMedia.encryptedFilename
            }
        } else if isStarwankURL(url) {
            if let reused = reusedDirectMedia(
                mediaInfo: mediaInfo,
                selectedFormatId: protectedFormatId,
                normalizedURL: normalizedURL,
                fallbackEmbedURL: url,
                fallbackIsAllowed: { stream in
                    stream.contains(".m3u8") || stream.contains(".mp4") || stream.contains("get_file")
                }
            ) {
                (targetURL, customResolvedTitle, customEmbedURL, customThumbnailURL) =
                    (reused.streamURL, reused.title, reused.embedURL, reused.thumbnailURL)
            } else if let starwankMedia = await resolveStarwankMediaInfo(
                url: url,
                rawCookies: options.rawCookies,
                requestedFormat: protectedFormatId
            ) {
                targetURL = starwankMedia.streamURL
                customResolvedTitle = starwankMedia.title
                customEmbedURL = starwankMedia.embedURL
                customThumbnailURL = starwankMedia.thumbnailURL
            }
        } else if isPussyspaceURL(url) {
            if let reused = reusedDirectMedia(
                mediaInfo: mediaInfo,
                selectedFormatId: protectedFormatId,
                normalizedURL: normalizedURL,
                fallbackEmbedURL: url,
                fallbackIsAllowed: { stream in
                    stream.contains(".m3u8") || stream.contains(".mp4") || stream.contains("reversebuffer")
                }
            ) {
                (targetURL, customResolvedTitle, customEmbedURL, customThumbnailURL) =
                    (reused.streamURL, reused.title, reused.embedURL, reused.thumbnailURL)
            } else if let pussyMedia = await resolvePussyspaceMediaInfo(
                url: url,
                rawCookies: options.rawCookies,
                requestedFormat: protectedFormatId
            ) {
                targetURL = pussyMedia.streamURL
                customResolvedTitle = pussyMedia.title
                customEmbedURL = pussyMedia.embedURL
                customThumbnailURL = pussyMedia.thumbnailURL
            }
        }

        var args = [path.path, "--ignore-config"]
        appendJsRuntimeArgs(to: &args)
        if ffmpegPath == nil || !FileManager.default.fileExists(atPath: ffmpegPath?.path ?? "") {
            await findFfmpeg()
        }

        // Only a verified pair may run: never fall back to unverified App Support binaries.
        // Injected test runners execute nothing, and findFfmpeg skips them too.
        let ffmpegDir: String
        if let loc = ffmpegPath?.deletingLastPathComponent().path, FileManager.default.fileExists(atPath: loc + "/ffmpeg") {
            ffmpegDir = loc
        } else if !(processRunner is DefaultYtdlpProcessRunner) {
            ffmpegDir = Self.getAppSupportDirectory().path
        } else {
            throw YtdlpError.ffmpegInstallationFailed(Self.getAppSupportDirectory().path)
        }
        args.append(contentsOf: ["--ffmpeg-location", ffmpegDir])

        // Safe per-download isolated scratch directory for temporary chunks and thumbnail conversions
        let scratchDirectory = temporaryDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("siphon_scratch_\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            ScratchDirectoryPolicy.markOwner(scratchDirectory)
        } catch {
            LoggerService.shared.log("Failed to create temporary scratch directory at \(scratchDirectory.path): \(error.localizedDescription)", level: .error)
            throw YtdlpError.downloadFailed(key: "scratch_directory_failed", cause: error)
        }
        // Registered before any later throw (argument parsing, cookie files) so none leaks it.
        defer {
            // Executor-owned directories survive a pause and are cleaned at job teardown.
            if temporaryDirectory == nil {
                do { try FileManager.default.removeItem(at: scratchDirectory) }
                catch { LoggerService.shared.log("Could not remove download scratch directory: \(error.localizedDescription)", level: .warning) }
            }
        }
        args.append(contentsOf: ["--paths", "home:\(options.saveFolder.path)"])
        args.append(contentsOf: ["--paths", "temp:\(scratchDirectory.path)"])
        let thumbnailDirectory = options.downloadThumbnail ? options.saveFolder : scratchDirectory
        args.append(contentsOf: ["--paths", "thumbnail:\(thumbnailDirectory.path)"])
        args.append("--no-playlist")

        let outputTemplate: String
        // A playlist URL expands to many entries (--no-playlist does not apply to
        // it). One fixed name would make yt-dlp skip every entry after the first
        // as "already downloaded". The queue reserves one path per job, so it
        // cannot protect the entries: the video id keeps distinct entries from
        // colliding with each other or with another job's output.
        let isPlaylist = mediaInfo?.playlist != nil
        if isPlaylist {
            outputTemplate = "%(title)s [%(id)s].%(ext)s"
        } else if let customFilename = options.customFilename ?? customResolvedTitle, !customFilename.isEmpty {
            let safeName = Self.sanitizeFilename(customFilename)
            outputTemplate = "\(Self.literalOutputTemplateText(safeName)).%(ext)s"
        } else {
            outputTemplate = "%(title)s.%(ext)s"
        }
        args.append("--continue")
        args.append(contentsOf: ["-o", outputTemplate])
        args.append(contentsOf: ["--print", "after_move:SIPHON_FINAL_PATH:%(filepath)s"])
        // --print implies --quiet, which silences progress and every log line
        // the runner parses. --no-quiet keeps the normal output alongside it.
        args.append("--no-quiet")

        // Let yt-dlp inspect HLS encryption before choosing a downloader.
        // Forcing FFmpeg skips its FairPlay/DRM rejection and can copy encrypted samples.

        args.append(contentsOf: buildFormatArgs(url: url, targetURL: targetURL, options: formatOptions, mediaInfo: formatMediaInfo, deferPostprocessing: bestCamDecryptionKey != nil))
        let codecFallbackWarnings = codecFallbackOutputWarnings(options: options)
        if options.downloadSubtitles {
            let subFormat = options.subtitleFormat?.ytdlpValue ?? "srt"
            args.append(contentsOf: ["--sub-format", "\(subFormat)/best"])
            let requestedLanguages = options.subtitleLanguages.isEmpty ? ["en"] : options.subtitleLanguages
            let safeLangs = requestedLanguages.filter { Self.isSafeSubtitleLanguage($0) }
            if !safeLangs.isEmpty {
                let langList = safeLangs.joined(separator: ",")
                args.append(contentsOf: ["--sub-langs", langList])
            }

            args.append("--write-subs")
            args.append("--write-auto-subs")

            if options.embedSubtitles && options.fileType.isVideo && bestCamDecryptionKey == nil {
                // WebM embeds only WebVTT; yt-dlp skips any other track with a warning.
                let embedFormat = Self.resolvedOutputFileExtension(for: options) == "webm" ? "vtt" : subFormat
                args.append("--embed-subs")
                args.append(contentsOf: ["--convert-subs", embedFormat])
            }
        }

        if options.downloadThumbnail {
            args.append("--write-thumbnail")
        }
        // An encrypted stream stays unreadable until Siphon decrypts it after
        // yt-dlp exits, so FFmpeg postprocessors would fail on it. The cover is
        // embedded by the post-decryption fallback below instead.
        let isEncryptedStream = bestCamDecryptionKey != nil
        // yt-dlp cannot embed a cover into WebM or WAV and fails the whole job
        // after the download; the Finder icon still comes from embedThumbnail.
        let ytdlpCanEmbedCover = !["webm", "wav"].contains(Self.resolvedOutputFileExtension(for: options))
        if options.embedThumbnail && !isEncryptedStream && ytdlpCanEmbedCover {
            args.append("--embed-thumbnail")
            args.append(contentsOf: ["--convert-thumbnails", "jpg"])
        }

        if options.embedMetadata && !isEncryptedStream {
            args.append("--embed-metadata")
            args.append("--embed-chapters")
        }
        // A resolved stream URL carries the user's signed session tokens. yt-dlp
        // embeds its input URL as the file's source (comment/purl) and titles a
        // bare stream after its file name ("index"), so give it the page instead.
        if targetURL != normalizedURL {
            args.append(contentsOf: Self.metadataReplacementArgs(field: "webpage_url", value: normalizedURL))
            if let title = customResolvedTitle, !title.isEmpty {
                args.append(contentsOf: Self.metadataReplacementArgs(field: "title", value: title))
            }
        }

        if options.splitChapters && !isEncryptedStream {
            args.append("--split-chapters")
        }

        if options.sponsorBlock && !isEncryptedStream {
            args.append(contentsOf: ["--sponsorblock-remove", "all"])
        }

        if let start = options.timeFrameStart, let end = options.timeFrameEnd,
           Self.isValidTimeFrame(start), Self.isValidTimeFrame(end) {
            args.append(contentsOf: ["--download-sections", "*\(start)-\(end)"])
        }

        if options.forceOverwrite == true {
            args.append("--force-overwrites")
        } else if isPlaylist {
            // Playlist retries revisit all entries; finished files must survive.
            args.append("--no-overwrites")
        }

        let speedLimit = userDefaults.integer(forKey: UserDefaultsKeys.downloadSpeedLimit)
        if speedLimit > 0 {
            args.append(contentsOf: ["--limit-rate", "\(speedLimit)K"])
        }

        if let extra = options.additionalArguments?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
            let parsed = Self.parseArgumentStringChecked(extra)
            if parsed.isUnterminated {
                throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_advanced_arguments_contain_an_unterminated"))
            }
            var extraArgs = Self.removingOutputLocationArguments(parsed.args)
            if options.enforcePublicNetworkBoundary {
                extraArgs = Self.removingProxyArguments(extraArgs)
            }
            args.append(contentsOf: extraArgs)
        }

        // The boundary proxy is added at launch by EgressBoundary.applying, ahead of
        // these user arguments, so a dangling option cannot swallow it.

        // Reuse the metadata fetched moments ago instead of extracting again
        // (saves a round of site requests and ~1-2 s). Only for the URL it was
        // fetched from, only while its signed stream URLs are surely fresh.
        var infoJSONFile: URL?
        var infoJSON: Data?
        let isDirectMP4Info = isGuywhURL(url) && targetURL != normalizedURL && !targetURL.lowercased().contains(".m3u8")
        if isDirectMP4Info {
            infoJSON = Self.directMP4InfoJSON(streamURL: targetURL, pageURL: normalizedURL, title: customResolvedTitle)
        } else if targetURL == normalizedURL,
           !Self.requiresHlsVariantQuery(targetURL),
           mediaInfo?.playlist == nil,
           let raw = mediaInfo?.rawJSON,
           let fetchedAt = mediaInfo?.fetchedAt,
           Date().timeIntervalSince(fetchedAt) < Self.reusableInfoMaxAge {
            infoJSON = raw
        }
        if let infoJSON {
            let file = scratchDirectory.appendingPathComponent("siphon_info.json")
            if FileManager.default.createFile(atPath: file.path, contents: infoJSON, attributes: [.posixPermissions: 0o600]) {
                infoJSONFile = file
                args.append(contentsOf: ["--load-info-json", file.path])
            }
        }

        var secureCookieFiles: [SecureCookieFile] = []
        defer {
            for file in secureCookieFiles {
                file.cleanup()
            }
            if let infoJSONFile {
                try? FileManager.default.removeItem(at: infoJSONFile)
            }
        }

        let sucuriCookie = await resolveSucuriCookie(for: normalizedURL)
        var additionalCookies: [(name: String, value: String)] = []
        if let sc = sucuriCookie {
            additionalCookies.append((name: sc.name, value: sc.value))
        }

        // Recu session cookies are only for resolving the signed playlist URL.
        // GayForFans is public. Their CDN playlist/segments are intentionally
        // fetched without account cookies, so no browser Keychain prompt runs.
        // A captured player stream lives on a CDN the page's cookies don't cover.
        let skipsAccountCookies = isRecuURL(normalizedURL) || isPrivacyURL(normalizedURL) || isGFFURL(normalizedURL)
            || Self.isGFFMediaURL(normalizedURL) || Self.isGFFMediaURL(targetURL)
            || playerCaptureSite(for: normalizedURL) != nil
        if skipsAccountCookies {
            LoggerService.shared.log("Protected-site stream download uses the resolved CDN URL without forwarding account cookies", level: .debug)
        } else if (options.rawCookies?.isEmpty == false) || !additionalCookies.isEmpty,
                  let cookieFile = try requiredCookieFile(
                      url: targetURL,
                      rawCookies: options.rawCookies,
                      additionalCookies: additionalCookies
                  ) {
            secureCookieFiles.append(cookieFile)
            args.append(contentsOf: ["--cookies", cookieFile.path])
            if sucuriCookie != nil {
                LoggerService.shared.log("Using temporary Sucuri cookie in consolidated file for \(hostForLog(normalizedURL)) (cookie values not logged)", level: .info)
            }
            if let raw = options.rawCookies, !raw.isEmpty {
                LoggerService.shared.log("Using session cookies passed from browser extension for \(hostForLog(targetURL))", level: .info)
            }
        }
        if !skipsAccountCookies, options.rawCookies?.isEmpty != false {
            let usingBrowserCookies = appendCookieArgs(
                for: normalizedURL,
                to: &args,
                browserOverride: options.browserCookieSource
            )
            logCookieUsage(for: normalizedURL, usingBrowserCookies: usingBrowserCookies)
        }

        // Prepare local scratch thumbnail if available to guarantee embedding for direct stream downloads
        // A playlist's own thumbnail is not any entry's cover; entries keep theirs.
        let thumbnailCandidateURL = customThumbnailURL ?? (isPlaylist ? nil : mediaInfo?.thumbnail)
        let scratchThumbnailURL = scratchDirectory.appendingPathComponent("custom_cover.jpg")
        // Fetched alongside yt-dlp (up to 15 s) instead of before it; the
        // poster is only needed after the download. Inherits the egress binding.
        var thumbnailTask: Task<Bool, Never>?
        let sessionUserAgent = recuUserAgent ?? privacyUserAgent
        if (options.embedThumbnail || options.downloadThumbnail), let thumbStr = thumbnailCandidateURL, !thumbStr.isEmpty {
            let thumbnailReferer = sessionUserAgent == nil ? nil : customEmbedURL
            thumbnailTask = Task { [sessionUserAgent] in
                // Signed protected-site posters expect the session's user-agent, like the playlist.
                await self.downloadThumbnailLocally(from: thumbStr, to: scratchThumbnailURL,
                                                    userAgent: sessionUserAgent, referer: thumbnailReferer)
            }
        }
        defer { thumbnailTask?.cancel() }

        // A stream on the GayForFans CDN gets that CDN's rules (no impersonation, which it
        // answers with 403) even when a different site's page embedded it.
        appendSiteSpecificArgs(for: Self.isGFFMediaURL(targetURL) ? targetURL : (customEmbedURL ?? targetURL), options: formatOptions, mediaInfo: formatMediaInfo, rawUserAgent: sucuriCookie == nil ? sessionUserAgent : Self.sucuriUserAgent, to: &args)
        // Recu and Privacy recordings are signed/token-gated VOD streams; a skipped
        // segment would leave a corrupt recording. Live streams elsewhere may legitimately
        // rotate unavailable fragments, so keep yt-dlp's default behavior there.
        if isRecuURL(url) || isPrivacyURL(url) {
            args.append("--abort-on-unavailable-fragments")
        }
        if isPrivacyURL(url), !privacyHeaders.isEmpty {
            args.append(contentsOf: Self.privacyHeaderArguments(for: privacyHeaders))
        }
        if isRecuURL(url), let check = Self.recuSegmentCheck(for: targetURL) {
            args.append(contentsOf: ["--extractor-args", "generic:fragment_query=check=\(check)"])
        }

        // Some HLS streams carry their first video parameter sets deep into the file;
        // FFmpeg's default 5 MB probe then misses the video size and the MP4 rewrap fails.
        args.append(contentsOf: ["--postprocessor-args", "FixupM3u8+ffmpeg_i1:-analyzeduration 100M -probesize 100M"])
        args.append("--no-color")
        args.append("--newline")
        args.append(contentsOf: ["--progress-template", "download:SIPHON_PROG:%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s"])
        args.append("--")
        args.append(targetURL)

        let sanitizedCommand = LoggerService.sanitizeCommandForLog(args)
        for warning in codecFallbackWarnings {
            onOutput("\(warning)\n")
        }
        onOutput("[COMMAND] \(sanitizedCommand)\n")
        LoggerService.shared.log(sanitizedCommand, level: .command)

        // Structured bounded recovery state machine
        enum DownloadRecoveryStrategy: Hashable {
            case freshExtraction
            case refreshRecuStream
            case refreshPrivacyStream
            case stripCookies
            case disableRangeChunking
            case useFfmpegHls
            case injectBrowserCookies(browser: String)
            case retryTransientNetworkError
            case disableAria2c
            case retryPhantomJSChallenge
            case dropYtdlpThumbnails
            case hlsPlaylistSavedAsMedia
        }

        var triedStrategies = Set<DownloadRecoveryStrategy>()
        // Extracting the stream link again only reaches the extension yt-dlp refuses.
        if isDirectMP4Info { triedStrategies.insert(.freshExtraction) }
        var currentArgs = args
        // The URL stays in the arguments (cookie export and the fresh-extraction
        // fallback need it), so yt-dlp's expected notice about it is not job output.
        let reusesInfo = infoJSONFile != nil
        let processOutput: @Sendable (String) -> Void = { line in
            if reusesInfo, line.contains("URLs are ignored due to --load-info-json") { return }
            onOutput(line)
        }
        var processResult: DownloadProcessResult? = nil

        while processResult == nil {
            try Task.checkCancellation()
            if processController?.isCancelled == true { throw CancellationError() }
            do {
                processResult = try await runDownloadProcess(
                    args: currentArgs,
                    saveFolder: options.saveFolder,
                    processController: processController,
                    onProgress: onProgress,
                    onOutput: processOutput
                )
            } catch let error as YtdlpError {
                let errText: String
                switch error {
                case .commandFailed(let msg), .downloadFailed(let msg):
                    errText = msg
                default:
                    errText = ""
                }

                // A cover URL with a cache-buster suffix (".jpg.v123") makes yt-dlp
                // refuse the guessed extension and abort before the video starts.
                // Fresh extraction returns the same URL, so let Siphon's own poster
                // fetch handle the cover, embed and sidecar instead.
                if Self.isUnsafeExtensionError(errText),
                   !triedStrategies.contains(.dropYtdlpThumbnails) {
                    let withoutThumbnails = Self.argumentsWithoutThumbnailFlags(currentArgs)
                    if withoutThumbnails != currentArgs {
                        triedStrategies.insert(.dropYtdlpThumbnails)
                        LoggerService.shared.log("yt-dlp refused an unusual extension; retrying without its thumbnail handling", level: .info)
                        onOutput("[Siphon Info] Retrying without yt-dlp's thumbnail step...\n")
                        currentArgs = withoutThumbnails
                        continue
                    }
                }

                // The stream link redirected to an HLS playlist and yt-dlp saved the
                // playlist as the video. Fresh extraction returns the same link, so
                // remove the bogus file (yt-dlp would reuse it as already downloaded)
                // and download the link itself, which yt-dlp then reads as HLS.
                if !triedStrategies.contains(.hlsPlaylistSavedAsMedia) {
                    let playlists = Self.savedHLSPlaylists(in: scratchDirectory)
                    let formatId = currentArgs.firstIndex(of: "-f").flatMap { $0 + 1 < currentArgs.count ? currentArgs[$0 + 1] : nil }
                    if !playlists.isEmpty,
                       let streamURL = Self.streamURL(fromInfoJSON: mediaInfo?.rawJSON, formatId: formatId) {
                        triedStrategies.insert(.hlsPlaylistSavedAsMedia)
                        for file in playlists { try? FileManager.default.removeItem(at: file) }
                        let height = mediaInfo?.formats?.first { $0.formatId == formatId }?.parsedHeight
                        LoggerService.shared.log("Stream link served an HLS playlist; retrying it as HLS", level: .info)
                        onOutput("[Siphon Info] The video link returned a stream playlist. Retrying as a stream...\n")
                        currentArgs = Self.argumentsForHLSStreamRetry(currentArgs, streamURL: streamURL, pageURL: normalizedURL,
                                                                      title: mediaInfo?.title, maxHeight: height)
                        continue
                    }
                }

                // Strategy 0: Reused metadata failed (for example an expired stream URL)
                // -> extract again. yt-dlp ignores the trailing URL while --load-info-json is set.
                if let index = currentArgs.firstIndex(of: "--load-info-json"), index + 1 < currentArgs.count,
                   !triedStrategies.contains(.freshExtraction) {
                    triedStrategies.insert(.freshExtraction)
                    LoggerService.shared.log("Download with reused metadata failed; retrying with fresh extraction", level: .info)
                    onOutput("[Siphon Info] Refreshing video information and retrying...\n")
                    currentArgs.removeSubrange(index...index + 1)
                    // A postprocessor rejected a finished download; without this
                    // yt-dlp keeps that file as "already downloaded" and fails again.
                    if errText.contains("Postprocessing:"), !currentArgs.contains("--force-overwrites"),
                       !currentArgs.contains("--no-overwrites"), let separator = currentArgs.lastIndex(of: "--") {
                        currentArgs.insert("--force-overwrites", at: separator)
                    }
                    continue
                }

                // Recu's CDN can invalidate a signed playlist after the browser/API
                // resolution succeeded. Refresh the protected browser session once,
                // then replace only the CDN URL and identity derived from that session.
                // Account cookies remain scoped to recu.me and are never forwarded.
                let lowerErrText = errText.lowercased()
                if isRecuURL(normalizedURL),
                   (lowerErrText.contains("http error 410") ||
                    lowerErrText.contains("410: gone") ||
                    lowerErrText.contains("410 gone")),
                   !triedStrategies.contains(.refreshRecuStream) {
                    triedStrategies.insert(.refreshRecuStream)
                    LoggerService.shared.log("Recu CDN link returned HTTP 410; refreshing the protected-site session once", level: .info)
                    onOutput("[Siphon Info] Recu media link expired. Refreshing the protected-site session and retrying...\n")

                    let refreshed = try await resolveRecuMediaInfo(url: normalizedURL, reuseRecent: false)
                    var refreshedArgs = currentArgs

                    if let separator = refreshedArgs.lastIndex(of: "--"), separator + 1 < refreshedArgs.count {
                        refreshedArgs[separator + 1] = refreshed.playlistURL
                    }

                    if let userAgent = refreshed.userAgent?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !userAgent.isEmpty {
                        if let userAgentIndex = refreshedArgs.firstIndex(of: "--user-agent"),
                           userAgentIndex + 1 < refreshedArgs.count {
                            refreshedArgs[userAgentIndex + 1] = userAgent
                        } else if let separator = refreshedArgs.lastIndex(of: "--") {
                            refreshedArgs.insert(contentsOf: ["--user-agent", userAgent], at: separator)
                        }

                        let impersonation = "generic:impersonate=\(recuImpersonationTarget(rawUserAgent: userAgent, browserCookieSource: options.browserCookieSource))"
                        if let impersonationIndex = refreshedArgs.indices.first(where: {
                            refreshedArgs[$0].hasPrefix("generic:impersonate=")
                        }) {
                            refreshedArgs[impersonationIndex] = impersonation
                        } else if let separator = refreshedArgs.lastIndex(of: "--") {
                            refreshedArgs.insert(contentsOf: ["--extractor-args", impersonation], at: separator)
                        }
                    }

                    let refreshedCheck = Self.recuSegmentCheck(for: refreshed.playlistURL)
                    if let fragmentIndex = refreshedArgs.indices.first(where: {
                        refreshedArgs[$0].hasPrefix("generic:fragment_query=")
                    }) {
                        if let refreshedCheck {
                            refreshedArgs[fragmentIndex] = "generic:fragment_query=check=\(refreshedCheck)"
                        } else if fragmentIndex > refreshedArgs.startIndex,
                                  refreshedArgs[fragmentIndex - 1] == "--extractor-args" {
                            refreshedArgs.removeSubrange((fragmentIndex - 1)...fragmentIndex)
                        } else {
                            refreshedArgs.remove(at: fragmentIndex)
                        }
                    } else if let refreshedCheck,
                              let separator = refreshedArgs.lastIndex(of: "--") {
                        refreshedArgs.insert(
                            contentsOf: ["--extractor-args", "generic:fragment_query=check=\(refreshedCheck)"],
                            at: separator
                        )
                    }

                    currentArgs = refreshedArgs
                    continue
                }

                // Privacy's player token can expire between metadata extraction and
                // download, returning HTTP 423 Locked (or 401/403/410) for the playlist,
                // segments, or decryption key. Refresh the browser session once.
                if isPrivacyURL(normalizedURL),
                   (lowerErrText.contains("http error 423") ||
                    lowerErrText.contains("423: locked") ||
                    lowerErrText.contains("423 locked") ||
                    lowerErrText.contains("http error 401") ||
                    lowerErrText.contains("http error 403") ||
                    lowerErrText.contains("http error 410")),
                   !triedStrategies.contains(.refreshPrivacyStream) {
                    triedStrategies.insert(.refreshPrivacyStream)
                    LoggerService.shared.log("[ProtectedSite] stream returned locked/expired status; refreshing session once", level: .info)
                    onOutput("[Siphon Info] Protected stream token expired. Refreshing the session and retrying...\n")

                    let refreshed = try await resolvePrivacyMediaInfo(
                        url: normalizedURL,
                        rawCookies: options.rawCookies,
                        browserCookieSource: options.browserCookieSource,
                        reuseRecent: false
                    )
                    var refreshedArgs = Self.replacingPrivacyHeaders(
                        in: currentArgs,
                        oldHeaders: privacyHeaders,
                        newHeaders: refreshed.headers
                    )
                    privacyHeaders = refreshed.headers

                    if let separator = refreshedArgs.lastIndex(of: "--"), separator + 1 < refreshedArgs.count {
                        refreshedArgs[separator + 1] = refreshed.playlistURL
                    }

                    if let userAgent = refreshed.userAgent?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !userAgent.isEmpty {
                        if let userAgentIndex = refreshedArgs.firstIndex(of: "--user-agent"),
                           userAgentIndex + 1 < refreshedArgs.count {
                            refreshedArgs[userAgentIndex + 1] = userAgent
                        } else if let separator = refreshedArgs.lastIndex(of: "--") {
                            refreshedArgs.insert(contentsOf: ["--user-agent", userAgent], at: separator)
                        }
                    }

                    currentArgs = refreshedArgs
                    continue
                }

                // Strategy 1: Cookie failure -> try alternate browser or strip browser cookies
                if !errText.isEmpty, isCookieFailureError(errText), currentArgs.contains("--cookies-from-browser"), !triedStrategies.contains(.stripCookies) {
                    if let idx = currentArgs.firstIndex(of: "--cookies-from-browser"), idx + 1 < currentArgs.count {
                        let failedBrowser = currentArgs[idx + 1]
                        LoggerService.shared.log(
                            "Browser cookie access failed for '\(failedBrowser)'. Unrelated browser profiles will not be probed.",
                            level: .info
                        )
                    }
                    triedStrategies.insert(.stripCookies)
                    LoggerService.shared.log("Browser cookie access failed or database missing (\(errText.trimmingCharacters(in: .whitespacesAndNewlines))). Retrying download without browser cookies...", level: .warning)
                    if let browser = Self.validatedBrowserCookieSource(options.browserCookieSource) ?? configuredBrowserCookieSource() {
                        recordCookieDenial(browser: browser, url: normalizedURL, errorOutput: errText)
                    }
                    onOutput("[Siphon Info] Browser cookies unavailable. Retrying download directly without browser cookies...\n")
                    currentArgs = stripCookieArgs(from: currentArgs)
                    refreshBrowserTransportIdentity(for: normalizedURL, args: &currentArgs)
                    continue
                }

                // Strategy 2: HTTP Range chunk failure -> disable chunking
                if !errText.isEmpty, isRangeError(errText), currentArgs.contains("--http-chunk-size"), !triedStrategies.contains(.disableRangeChunking) {
                    triedStrategies.insert(.disableRangeChunking)
                    LoggerService.shared.log("Server range request error encountered (\(errText.trimmingCharacters(in: .whitespacesAndNewlines))). Retrying download without HTTP chunking...", level: .warning)
                    onOutput("[Siphon Info] Server does not support HTTP Range chunks. Retrying download directly as continuous stream...\n")
                    var unchunkedArgs = currentArgs
                    if let idx = unchunkedArgs.firstIndex(of: "--http-chunk-size") {
                        unchunkedArgs.remove(at: idx)
                        if idx < unchunkedArgs.count {
                            unchunkedArgs.remove(at: idx)
                        }
                    }
                    currentArgs = unchunkedArgs
                    continue
                }

                // Strategy 3: HLS / stream error -> FFmpeg downloader
                // Skip under the egress boundary: FFmpeg ignores yt-dlp's --proxy.
                if EgressBoundary.proxyURL == nil, !errText.isEmpty, isLiveHlsError(errText), !currentArgs.contains("--downloader"), !triedStrategies.contains(.useFfmpegHls) {
                    triedStrategies.insert(.useFfmpegHls)
                    LoggerService.shared.log("Live HLS / stream format detected (\(errText.trimmingCharacters(in: .whitespacesAndNewlines))). Retrying download with FFmpeg downloader...", level: .warning)
                    onOutput("[Siphon Info] HLS stream requires FFmpeg downloader. Retrying with FFmpeg downloader...\n")
                    var ffmpegArgs = currentArgs
                    var recoveryArgs = ["--downloader", "ffmpeg"]
                    if !ffmpegArgs.contains("--downloader-args") {
                        recoveryArgs.append(contentsOf: ["--downloader-args", "ffmpeg_i:-analyzeduration 20M -probesize 20M"])
                    }
                    if !ffmpegArgs.contains("--hls-use-mpegts") {
                        recoveryArgs.append("--hls-use-mpegts")
                    }
                    ffmpegArgs.insert(contentsOf: recoveryArgs, at: ffmpegArgs.lastIndex(of: "--") ?? ffmpegArgs.endIndex)
                    currentArgs = ffmpegArgs
                    continue
                }

                // Strategy 4: YouTube 403 / bot challenge -> Inject browser cookies
                // The bot check itself arrives as .cloudflareBlocked, which has no text.
                let isYouTubeChallenge: Bool = {
                    if case .cloudflareBlocked = error { return true }
                    return errText.contains("403") || errText.contains("Sign in") ||
                        DefaultYtdlpProcessRunner.mentionsBot(errText) || errText.contains("login_required")
                }()
                if isYouTubeChallenge, (normalizedURL.contains("youtube.com") || normalizedURL.contains("youtu.be")),
                   !currentArgs.contains("--cookies-from-browser"),
                   let browser = Self.validatedBrowserCookieSource(options.browserCookieSource) ?? configuredBrowserCookieSource(),
                   !triedStrategies.contains(.injectBrowserCookies(browser: browser)) {
                    triedStrategies.insert(.injectBrowserCookies(browser: browser))
                    var cookieArgs = currentArgs
                    // A browser denied earlier adds nothing; rerunning the same command would only fail again.
                    if appendCookieArgs(for: normalizedURL, to: &cookieArgs, force: true, browserOverride: options.browserCookieSource) {
                        LoggerService.shared.log("YouTube 403 / bot challenge encountered. Retrying download with browser cookies from \(browser)...", level: .warning)
                        onOutput("[Siphon Info] YouTube authentication required. Retrying download with browser cookies from \(browser)...\n")
                        currentArgs = cookieArgs
                        continue
                    }
                }

                // Strategy 5: Transient CDN connection refusal / server error -> Retry with fresh connection
                if !errText.isEmpty, isTransientServerError(errText), !triedStrategies.contains(.retryTransientNetworkError) {
                    triedStrategies.insert(.retryTransientNetworkError)
                    LoggerService.shared.log("Transient server or network error encountered (\(errText.trimmingCharacters(in: .whitespacesAndNewlines))). Retrying download with fresh connection...", level: .warning)
                    onOutput("[Siphon Info] Server or network error encountered. Retrying stream download...\n")
                    if processRunner is DefaultYtdlpProcessRunner {
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                    continue
                }

                // Strategy 6: aria2c download error -> Fallback to native downloader
                if !errText.isEmpty, (errText.contains("aria2c") || errText.contains("aria2")), currentArgs.contains(where: { $0.hasSuffix("aria2c") }), !triedStrategies.contains(.disableAria2c) {
                    triedStrategies.insert(.disableAria2c)
                    LoggerService.shared.log("Aria2c multi-connection download error encountered (\(errText.trimmingCharacters(in: .whitespacesAndNewlines))). Falling back to native downloader...", level: .warning)
                    onOutput("[Siphon Info] Aria2c multi-connection unavailable. Retrying with native downloader...\n")
                    var cleanArgs = currentArgs
                    if let idx = cleanArgs.firstIndex(of: "--downloader"), idx + 1 < cleanArgs.count, cleanArgs[idx + 1].hasSuffix("aria2c") {
                        cleanArgs.remove(at: idx + 1)
                        cleanArgs.remove(at: idx)
                    }
                    if let idx = cleanArgs.firstIndex(of: "--downloader-args") {
                        cleanArgs.remove(at: idx + 1)
                        cleanArgs.remove(at: idx)
                    }
                    currentArgs = cleanArgs
                    continue
                }

                // Strategy 7: Anti-bot challenge / PhantomJS fallback -> Retry with fresh connection
                if !errText.isEmpty, Self.isPhantomJSError(errText), !triedStrategies.contains(.retryPhantomJSChallenge) {
                    triedStrategies.insert(.retryPhantomJSChallenge)
                    LoggerService.shared.log("Anti-bot challenge / PhantomJS error encountered (\(errText.trimmingCharacters(in: .whitespacesAndNewlines))). Retrying download with fresh connection...", level: .warning)
                    onOutput("[Siphon Info] Site anti-bot challenge encountered. Retrying download stream with fresh connection...\n")
                    if processRunner is DefaultYtdlpProcessRunner {
                        try await Task.sleep(nanoseconds: 1_500_000_000)
                    }
                    continue
                }

                throw mapSiteSpecificError(
                    error,
                    url: normalizedURL,
                    browserCookieSource: options.browserCookieSource
                )
            }
        }

        guard let finalResult = processResult else {
            throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_download_failed_across_all_recovery"))
        }
        if let partialFailure = finalResult.partialFailure {
            onOutput("[WARNING] \(finalResult.allPaths.count) item(s) finished; others failed: \(partialFailure)\n")
            LoggerService.shared.log("Download finished with failed items (\(hostForLog(normalizedURL))): \(partialFailure)", level: .warning)
        }
        var finalFileURL = URL(fileURLWithPath: finalResult.primaryPath, relativeTo: options.saveFolder).absoluteURL
        var allFileURLs = finalResult.allPaths.map { URL(fileURLWithPath: $0, relativeTo: options.saveFolder).absoluteURL }

        if let key = bestCamDecryptionKey {
            onOutput("[Siphon Info] Decrypting downloaded stream...\n")
            for index in allFileURLs.indices {
                let encryptedFile = allFileURLs[index]
                let decryption = Task.detached(priority: .utility) {
                    try Task.checkCancellation()
                    try Self.decryptBestCamFile(at: encryptedFile, filename: key)
                }
                try await withTaskCancellationHandler {
                    try await decryption.value
                } onCancel: {
                    decryption.cancel()
                }
            }
        }

        // yt-dlp skips --recode-video when the container already matches,
        // even if a different codec or tone mapping was explicitly requested.
        if bestCamDecryptionKey != nil ||
           (options.fileType.isVideo && ((options.conversionCodec ?? .none) != .none || options.hdrAction == .convertToSDR)) {
            onOutput("[VideoConvertor] Converting downloaded media...\n")
            for index in allFileURLs.indices {
                let source = allFileURLs[index]
                let conversion = Signposts.begin("FFmpeg conversion")
                defer { Signposts.end("FFmpeg conversion", conversion) }
                let processed = try await postprocessDownloadedMedia(
                    at: source, options: options, ffmpegDir: ffmpegDir,
                    processController: processController
                )
                allFileURLs[index] = processed
                if finalFileURL == source { finalFileURL = processed }
                // Same line yt-dlp prints: a resume must see the new name as this job's file.
                onOutput("SIPHON_FINAL_PATH:\(processed.path)\n")
            }
        }

        // yt-dlp saves GIF links and GIF pages as .gif; a video download must end as video.
        if options.fileType.isVideo, allFileURLs.contains(where: Self.isGIF) {
            onOutput("[Siphon Info] \(LanguageService.s("converting_gif_to_video"))\n")
            let primary = finalFileURL
            for index in allFileURLs.indices where Self.isGIF(allFileURLs[index]) {
                let gif = allFileURLs[index]
                let video = try await convertGIFToVideo(gif: gif, ffmpegDir: ffmpegDir,
                                                        processController: processController)
                allFileURLs[index] = video
                if gif == primary { finalFileURL = video }
                onOutput("SIPHON_FINAL_PATH:\(video.path)\n")
            }
        }

        // A successful remux does not prove that fragmented media can be decoded.
        // Custom downloaders can return success after copying encrypted samples.
        // A re-capture replaced the metadata; the HLS retry swapped the target for a playlist.
        let selectedFormats = formatMediaInfo?.resolveSelectedFormats(options: formatOptions) ?? []
        if URL(string: targetURL)?.pathExtension.lowercased() == "m3u8" ||
           URL(string: targetURL)?.pathExtension.lowercased() == "mpd" ||
           formatMediaInfo?.isFragmented == true || selectedFormats.contains(where: \.isFragmented) ||
           triedStrategies.contains(.hlsPlaylistSavedAsMedia) {
            onOutput("[Siphon Info] \(LanguageService.s("checking_media_integrity"))\n")
            for file in allFileURLs {
                try await validateDownloadedMedia(mediaFile: file, ffmpegDir: ffmpegDir,
                                                  processController: processController)
            }
        }

        _ = await thumbnailTask?.value
        let providedThumbnail = FileManager.default.fileExists(atPath: scratchThumbnailURL.path) ? scratchThumbnailURL : nil
        let scratchFiles = options.embedThumbnail
            ? ((try? FileManager.default.contentsOfDirectory(at: scratchDirectory, includingPropertiesForKeys: nil)) ?? [])
            : []
        let otherThumbnails = scratchFiles.filter { ["jpg", "jpeg", "png", "webp"].contains($0.pathExtension.lowercased()) }

        for (index, file) in allFileURLs.enumerated() {
            try Task.checkCancellation()
            let coverURL = providedThumbnail ?? scratchDirectory.appendingPathComponent("cover_\(index).jpg")
            // Without a supplied poster, each chapter/playlist entry gets its own frame.
            if (options.embedThumbnail || options.downloadThumbnail), options.fileType.isVideo,
               !FileManager.default.fileExists(atPath: coverURL.path) {
                try await generateVideoThumbnail(mediaFile: file, destination: coverURL,
                                                 ffmpegDir: ffmpegDir, processController: processController)
            }

            // WebM has no cover-art video stream; it still receives a Finder icon.
            if options.embedThumbnail, file.pathExtension.lowercased() != "webm",
               FileManager.default.fileExists(atPath: coverURL.path) {
                let hasThumb = try await hasAttachedThumbnail(mediaFile: file, ffmpegDir: ffmpegDir, processController: processController)
                if !hasThumb {
                    let embedded = try await embedThumbnailWithFfmpeg(imageFile: coverURL, mediaFile: file, ffmpegDir: ffmpegDir, processController: processController)
                    if !embedded {
                        onOutput("[WARNING] Thumbnail embedding was requested, but FFmpeg could not embed the cover art into \(file.lastPathComponent).\n")
                        LoggerService.shared.log("Thumbnail embedding failed for \(file.lastPathComponent)", level: .warning)
                    }
                }
            }

            if options.embedThumbnail {
                for thumbURL in [coverURL] + otherThumbnails {
                    if let img = DownloadExecutor.loadThumbnailImage(at: thumbURL) {
                        let squareIcon = Self.createAspectFitIcon(from: img)
                        if NSWorkspace.shared.setIcon(squareIcon, forFile: file.path, options: []) {
                            LoggerService.shared.log("Attached custom Finder thumbnail icon to \(file.lastPathComponent)", level: .info)
                            break
                        }
                    }
                }
            }

            if options.downloadThumbnail && FileManager.default.fileExists(atPath: coverURL.path) {
                let standaloneThumbURL = file.deletingPathExtension().appendingPathExtension("jpg")
                if !FileManager.default.fileExists(atPath: standaloneThumbURL.path) {
                    do { try FileManager.default.copyItem(at: coverURL, to: standaloneThumbURL) }
                    catch { LoggerService.shared.log("Could not save thumbnail: \(error.localizedDescription)", level: .warning) }
                }
            }
        }

        return DownloadResult(files: allFileURLs, primaryFile: finalFileURL, partialFailure: finalResult.partialFailure)
    }

    static func jpegThumbnailData(_ data: Data) -> Data? {
        NSBitmapImageRep(data: data)?.representation(using: .jpeg, properties: [:])
    }

    private func downloadThumbnailLocally(from urlString: String, to destinationURL: URL,
                                          userAgent: String? = nil, referer: String? = nil) async -> Bool {
        guard let url = URL(string: urlString) else { return false }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(userAgent ?? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        if let referer = referer ?? Self.boyfriendTVThumbnailReferer(for: urlString) {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }

        guard let data = await DownloadExecutor.fetchThumbnailData(for: request),
              let jpeg = Self.jpegThumbnailData(data) else { return false }
        return (try? jpeg.write(to: destinationURL, options: .atomic)) != nil
    }

    nonisolated static func isGIF(_ file: URL) -> Bool { file.pathExtension.lowercased() == "gif" }

    /// Re-encodes an animated GIF as H.264 MP4 beside it, then removes the GIF.
    /// The GIF is kept if conversion fails. Even dimensions and yuv420p keep the MP4 playable everywhere.
    func convertGIFToVideo(gif: URL, ffmpegDir: String,
                           processController: DownloadProcessController? = nil) async throws -> URL {
        let signpost = Signposts.begin("FFmpeg conversion")
        defer { Signposts.end("FFmpeg conversion", signpost) }
        try Task.checkCancellation()
        guard processController?.isCancelled != true else { throw CancellationError() }
        let ffmpeg = URL(fileURLWithPath: ffmpegDir).appendingPathComponent("ffmpeg")
        let fileManager = FileManager.default
        let directory = gif.deletingLastPathComponent()
        let base = gif.deletingPathExtension().lastPathComponent
        var destination = directory.appendingPathComponent(base + ".mp4")
        var copy = 1
        while fileManager.fileExists(atPath: destination.path) {
            copy += 1
            destination = directory.appendingPathComponent("\(base) (\(copy)).mp4")
        }
        let partial = ScratchDirectoryPolicy.siblingTempURL(beside: gif, extension: "mp4")
        defer { try? fileManager.removeItem(at: partial) }
        do {
            _ = try await processRunner.runCommand([
                ffmpeg.path, "-nostdin", "-v", "error", "-y", "-i", gif.path,
                "-an", "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
                "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "18", "-preset", "medium",
                "-movflags", "+faststart", "-f", "mp4", partial.path
            ], processController: processController)
            try fileManager.moveItem(at: partial, to: destination)
        } catch {
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            LoggerService.shared.log("GIF to video conversion failed: \(error.localizedDescription)", level: .error)
            throw YtdlpError.downloadFailed(LanguageService.s("gif_conversion_failed"))
        }
        try? fileManager.removeItem(at: gif)
        return destination
    }

    func postprocessDownloadedMedia(at source: URL, options: DownloadOptions, ffmpegDir: String,
                                  processController: DownloadProcessController? = nil) async throws -> URL {
        let targetExtension = Self.resolvedOutputFileExtension(for: options)
        let needsRecode = options.fileType.isAudio || (options.conversionCodec ?? .none) != .none || options.hdrAction == .convertToSDR
        // APFS is case-insensitive by default: `video.MP4` and `video.mp4` are one
        // file, so a case-only difference must not be treated as a new destination.
        let sameExtension = source.pathExtension.lowercased() == targetExtension.lowercased()
        guard needsRecode || !sameExtension else { return source }
        try Task.checkCancellation()
        guard processController?.isCancelled != true else { throw CancellationError() }
        let destination = sameExtension ? source : source.deletingPathExtension().appendingPathExtension(targetExtension)
        let partial = ScratchDirectoryPolicy.siblingTempURL(beside: source, extension: targetExtension)
        defer { try? FileManager.default.removeItem(at: partial) }
        var args = [URL(fileURLWithPath: ffmpegDir).appendingPathComponent("ffmpeg").path,
                    "-nostdin", "-v", "error", "-y", "-i", source.path, "-map_metadata", "0"]
        if options.fileType.isAudio {
            args += ["-map", "0:a:0", "-vn"]
            if ![MediaFileType.flac, .wav].contains(options.fileType), let quality = options.audioQuality, quality != .best {
                args += ["-b:a", quality.ytdlpValue]
            } else if options.fileType == .mp3 {
                args += ["-q:a", "0"]
            }
        } else {
            // Preserve audio, subtitles, chapters and attachments. Cover art is
            // restored below; it must not be sent through the video encoder.
            args += ["-map", "0:V:0", "-map", "0:a?", "-map", "0:s?", "-c", "copy"]
            // A single-file format can arrive in another container. Only
            // Matroska stores attachments; MP4/WebM need their own text codec.
            switch targetExtension {
            case "mkv":
                args += ["-map", "0:t?"]
                // Matroska has no codec id for MP4's mov_text subtitles.
                if ["mp4", "m4v", "mov"].contains(source.pathExtension.lowercased()) { args += ["-c:s", "subrip"] }
            case "webm": args += ["-c:s", "webvtt"]
            default: args += ["-c:s", "mov_text"]
            }
            if needsRecode {
                let stream = try await probeVideoStream(source, ffmpegDir: ffmpegDir, processController: processController)
                // An unprobed source may be HDR: copying it would report an SDR
                // conversion that never happened.
                if stream == nil && options.hdrAction == .convertToSDR {
                    throw YtdlpError.downloadFailed(LanguageService.s("hdr_probe_failed"))
                }
                // Tone mapping needs a PQ or HLG source: on SDR video it only darkens
                // the picture, and zscale cannot linearize an untagged transfer.
                let toneMap = options.hdrAction == .convertToSDR && ["smpte2084", "arib-std-b67"].contains(stream?.transfer)
                let codec = options.conversionCodec ?? .none
                if !toneMap && (codec == .none || stream?.codec == codec.ffprobeCodecName) {
                    // Re-encoding a stream already in the target codec only costs a lossy generation.
                    args += ["-c:v", "copy"]
                    if codec == .h265 && targetExtension == "mp4" { args += ["-tag:v", "hvc1"] }
                } else {
                    // Probing the hardware encoders opens a VideoToolbox session, which blocks.
                    args += await Task.detached { Self.videoConversionArguments(options: options, toneMap: toneMap) }.value
                }
            }
        }
        args.append(partial.path)
        _ = try await processRunner.runCommand(args, processController: processController)
        try Task.checkCancellation()
        guard processController?.isCancelled != true else { throw CancellationError() }
        guard FileManager.default.fileExists(atPath: partial.path) else {
            throw YtdlpError.downloadFailed(LanguageService.s("media_integrity_failed"))
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            guard destination == source || options.forceOverwrite == true else {
                throw CocoaError(.fileWriteFileExists)
            }
            try await Self.replaceItemOffMainActor(destination, with: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: destination)
        }
        if destination != source {
            do { try FileManager.default.removeItem(at: source) }
            catch { LoggerService.shared.log("Could not remove the source after conversion: \(error.localizedDescription)", level: .warning) }
        }
        return destination
    }

    /// Atomically swaps in a finished file. The replace blocks on disk I/O, so it
    /// must not run on the main actor.
    nonisolated private static func replaceItemOffMainActor(
        _ destination: URL,
        with replacement: URL,
        options: FileManager.ItemReplacementOptions = []
    ) async throws {
        _ = try await Task.detached {
            try FileManager.default.replaceItemAt(destination, withItemAt: replacement, options: options)
        }.value
    }

    /// The first video stream's codec and transfer function, or nil when ffprobe fails.
    private func probeVideoStream(_ source: URL, ffmpegDir: String,
                                  processController: DownloadProcessController?) async throws -> (codec: String, transfer: String)? {
        let ffprobe = URL(fileURLWithPath: ffmpegDir).appendingPathComponent("ffprobe")
        do {
            let output = try await processRunner.runCommand([
                ffprobe.path, "-v", "error", "-select_streams", "V:0", "-show_entries", "stream=codec_name,color_transfer",
                "-of", "csv=p=0", source.path
            ], processController: processController)
            let fields = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",", omittingEmptySubsequences: false)
            return (fields.first.map(String.init) ?? "", fields.count > 1 ? String(fields[1]) : "")
        } catch {
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            guard processController?.isCancelled != true else { throw CancellationError() }
            LoggerService.shared.log("Video stream probe failed: \(error.localizedDescription)", level: .warning)
            return nil
        }
    }

    /// A finished file's video height, for sources whose metadata has none, or
    /// nil when ffprobe fails. The short side, matching `MediaFormat.parsedHeight`.
    func probeVideoHeight(_ file: URL) async -> Int? {
        guard let ffmpegDir = ffmpegPath?.deletingLastPathComponent() else { return nil }
        do {
            // Bounded: a hung probe must not keep a finished download in its slot.
            let output = try await runMetadataCommand([
                ffmpegDir.appendingPathComponent("ffprobe").path, "-v", "error", "-select_streams", "V:0",
                "-show_entries", "stream=width,height", "-of", "csv=p=0", file.path
            ])
            let sides = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").compactMap { Int($0) }
            guard sides.count == 2, let height = sides.min(), height > 0 else { return nil }
            return height
        } catch {
            if !(error is CancellationError) {
                LoggerService.shared.log("Video height probe failed: \(error.localizedDescription)", level: .warning)
            }
            return nil
        }
    }

    func validateDownloadedMedia(mediaFile: URL, ffmpegDir: String,
                                 processController: DownloadProcessController? = nil) async throws {
        try Task.checkCancellation()
        guard processController?.isCancelled != true else { throw CancellationError() }
        let ffmpeg = URL(fileURLWithPath: ffmpegDir).appendingPathComponent("ffmpeg")
        do {
            _ = try await processRunner.runCommand([
                // Keyframes only: encrypted or garbage samples still fail to
                // decode, without a full software decode of hours of video.
                ffmpeg.path, "-nostdin", "-v", "error", "-xerror", "-err_detect", "explode",
                "-skip_frame:v", "nokey",
                "-i", mediaFile.path, "-map", "0:V?", "-map", "0:a?",
                "-abort_on", "empty_output_stream", "-f", "null", "-"
            ], processController: processController)
        } catch {
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            guard processController?.isCancelled != true else { throw CancellationError() }
            LoggerService.shared.log("Downloaded media failed its decode check: \(error.localizedDescription)", level: .error)
            throw YtdlpError.downloadFailed(LanguageService.s("media_integrity_failed"))
        }
        try Task.checkCancellation()
        guard processController?.isCancelled != true else { throw CancellationError() }
    }

    nonisolated static let videoThumbnailSeekSeconds = ["5", "0"]

    func generateVideoThumbnail(mediaFile: URL, destination: URL, ffmpegDir: String,
                                processController: DownloadProcessController? = nil) async throws {
        let ffmpeg = URL(fileURLWithPath: ffmpegDir).appendingPathComponent("ffmpeg")
        guard FileManager.default.isExecutableFile(atPath: ffmpeg.path),
              FileManager.default.fileExists(atPath: mediaFile.path) else { return }
        // Recordings often open on black frames (Recu's start with a black one), so
        // take the cover a few seconds in. A clip shorter than that falls back to frame 0.
        for seek in Self.videoThumbnailSeekSeconds {
            do {
                _ = try await processRunner.runCommand([
                    ffmpeg.path, "-nostdin", "-y", "-v", "error", "-xerror", "-ss", seek, "-i", mediaFile.path,
                    "-map", "0:v:0", "-frames:v", "1", "-vf", "scale=512:512:force_original_aspect_ratio=decrease",
                    destination.path
                ], processController: processController)
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                guard processController?.isCancelled != true else { throw CancellationError() }
                LoggerService.shared.log("Video thumbnail generation at \(seek)s failed: \(error.localizedDescription)", level: .warning)
            }
            if FileManager.default.fileExists(atPath: destination.path) { return }
        }
    }

    func embedThumbnailWithFfmpeg(imageFile: URL, mediaFile: URL, ffmpegDir: String, processController: DownloadProcessController? = nil) async throws -> Bool {
        try Task.checkCancellation()
        let ext = mediaFile.pathExtension.lowercased()
        guard ext != "webm" else { return false }
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: mediaFile.path), fileManager.fileExists(atPath: imageFile.path) else { return false }

        let ffmpegBin = URL(fileURLWithPath: ffmpegDir).appendingPathComponent("ffmpeg")
        guard fileManager.isExecutableFile(atPath: ffmpegBin.path) else { return false }

        let tempOutput = ScratchDirectoryPolicy.siblingTempURL(beside: mediaFile, extension: ext)

        let coverAttachment = ext == "mkv" ? tempOutput.deletingPathExtension().appendingPathExtension("jpg") : nil
        var procArgs = [
            "-nostdin",
            "-y",
            "-i", mediaFile.path,
            "-i", imageFile.path,
            "-map_metadata", "0"
        ]

        if ext == "mp4" || ext == "m4v" || ext == "mov" {
            procArgs.append(contentsOf: [
                "-map", "0",
                "-map", "1",
                "-c", "copy",
                "-c:v:1", "mjpeg",
                "-disposition:v:1", "attached_pic",
                "-movflags", "+faststart",
                tempOutput.path
            ])
        } else if let coverAttachment {
            // Matroska cover art is an attachment, not a second video track.
            procArgs = ["-nostdin", "-y", "-i", mediaFile.path, "-map_metadata", "0",
                        "-map", "0", "-c", "copy", "-attach", coverAttachment.path, tempOutput.path]
        } else if ext == "mp3" || ext == "m4a" || ext == "flac" {
            procArgs.append(contentsOf: [
                "-map", "0:a",
                "-map", "1",
                "-c", "copy",
                "-c:v:0", "mjpeg",
                "-disposition:v:0", "attached_pic",
                tempOutput.path
            ])
        } else {
            return false
        }

        defer {
            for file in [tempOutput] + [coverAttachment].compactMap({ $0 }) where fileManager.fileExists(atPath: file.path) {
                do { try fileManager.removeItem(at: file) }
                catch { LoggerService.shared.log("Could not remove thumbnail staging file: \(error.localizedDescription)", level: .warning) }
            }
        }
        do {
            if let coverAttachment {
                guard let jpeg = Self.jpegThumbnailData(try Data(contentsOf: imageFile)) else { return false }
                try jpeg.write(to: coverAttachment, options: .atomic)
                let ffprobe = URL(fileURLWithPath: ffmpegDir).appendingPathComponent("ffprobe")
                let attachments = try await processRunner.runCommand([
                    ffprobe.path, "-v", "error", "-select_streams", "t", "-show_entries", "stream=index", "-of", "csv=p=0", mediaFile.path
                ], processController: processController)
                let index = attachments.split(whereSeparator: \.isNewline).count
                procArgs.insert(contentsOf: ["-metadata:s:t:\(index)", "mimetype=image/jpeg",
                                            "-metadata:s:t:\(index)", "filename=cover.jpg"], at: procArgs.count - 1)
            }
            _ = try await processRunner.runCommand([ffmpegBin.path] + procArgs, processController: processController)
            try Task.checkCancellation()
            guard processController?.isCancelled != true else { throw CancellationError() }
            if fileManager.fileExists(atPath: tempOutput.path), ((try? tempOutput.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) > 0 {
                // One atomic swap: a crash never leaves the media under a temporary name.
                try await Self.replaceItemOffMainActor(mediaFile, with: tempOutput, options: .usingNewMetadataOnly)
                return true
            }
            return false
        } catch {
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            guard processController?.isCancelled != true else { throw CancellationError() }
            LoggerService.shared.log("Thumbnail post-processing failed: \(error.localizedDescription)", level: .warning)
            return false
        }
    }

    nonisolated public static func createAspectFitIcon(from image: NSImage, targetSize: CGFloat = 512) -> NSImage {
        ImageUtilities.createAspectFitIcon(from: image, targetSize: targetSize)
    }

    func hasAttachedThumbnail(mediaFile: URL, ffmpegDir: String, processController: DownloadProcessController? = nil) async throws -> Bool {
        try Task.checkCancellation()
        let ffprobeBin = URL(fileURLWithPath: ffmpegDir).appendingPathComponent("ffprobe")
        guard FileManager.default.isExecutableFile(atPath: ffprobeBin.path) else { return false }

        let args = [
            ffprobeBin.path,
            "-v", "error",
            "-show_entries", "stream_disposition=attached_pic",
            "-of", "csv=p=0",
            mediaFile.path
        ]
        do {
            let output = try await processRunner.runCommand(args, processController: processController)
            try Task.checkCancellation()
            guard processController?.isCancelled != true else { throw CancellationError() }
            return output.split(whereSeparator: \.isNewline).contains { line in
                line.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            }
        } catch {
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            guard processController?.isCancelled != true else { throw CancellationError() }
            LoggerService.shared.log("Thumbnail inspection failed: \(error.localizedDescription)", level: .warning)
            return false
        }
    }

    private func isLiveHlsError(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("live hls") ||
               lower.contains("livestream") ||
               lower.contains("native downloader") ||
               lower.contains("postprocessing: stream") ||
               lower.contains("could not find codec parameters") ||
               lower.contains("malformed aac bitstream") ||
               lower.contains("hlsnative")
    }

    /// Generic page extractors (og:video, <video> tags) return one format with no height.
    /// Any `[height<=N]` selector rejects it, so such a lone format is taken as-is.
    static func isSingleUnprobedFormat(_ info: MediaInfo?) -> Bool {
        guard let formats = info?.formats, formats.count == 1 else { return false }
        return formats[0].isDownloadable && (formats[0].resolution == nil || formats[0].resolution == "unknown")
    }

    private func buildFormatArgs(url: String? = nil, targetURL: String? = nil, options: DownloadOptions, mediaInfo: MediaInfo? = nil, deferPostprocessing: Bool = false) -> [String] {
        var args: [String] = []

        let isSynthesizedDirectStream: Bool = {
            if mediaInfo?.uploader == "Protected Site" || mediaInfo?.uploader == "StarWank" || mediaInfo?.uploader == "PussySpace" {
                return true
            }
            let infoId = mediaInfo?.id ?? ""
            if isGuywhURL(infoId) || isGFFURL(infoId) || isBoyfriendTVURL(infoId) || isBeegURL(infoId) {
                return true
            }
            if isBestCamURL(infoId) || isStarwankURL(infoId) || isPussyspaceURL(infoId) {
                return true
            }
            if let u = url {
                if isGuywhURL(u) || isGFFURL(u) || isBoyfriendTVURL(u) || isBeegURL(u) ||
                    playerCaptureSite(for: u)?.source == .pageFiles {
                    return true
                }
                if isBestCamURL(u) || isStarwankURL(u) || isPussyspaceURL(u) {
                    return true
                }
            }
            return Self.isSingleUnprobedFormat(mediaInfo)
        }()

        if deferPostprocessing { return ["-f", "b/best"] }

        // 1. Audio downloads: return early with audio extraction and quality options
        if options.fileType.isAudio {
            let formatId: String
            if isSynthesizedDirectStream {
                formatId = "b/best"
            } else if let customFormatId = options.selectedFormatId, !customFormatId.isEmpty, Self.isSafeFormatId(customFormatId) {
                formatId = customFormatId
            } else if let info = mediaInfo, let firstAudio = info.resolveSelectedFormats(options: options).first {
                formatId = firstAudio.formatId
            } else {
                formatId = "bestaudio/best"
            }
            args.append(contentsOf: ["-x", "--audio-format", options.fileType.fileExtension, "-f", formatId])
            if let quality = options.audioQuality {
                args.append(contentsOf: ["--audio-quality", quality.ytdlpValue])
            }
            return args
        }

        // 2. Video format selection
        // Beeg and BoyfriendTV hand yt-dlp the signed HLS master, so the picked quality
        // is a height limit; their synthesized format ids mean nothing to yt-dlp.
        let isSiteHLSMaster = [url, mediaInfo?.id].compactMap { $0 }.contains { isBeegURL($0) || isBoyfriendTVURL($0) }
            && targetURL.map { $0.contains(".m3u8") || $0.contains("media=hls") } == true
        if isSiteHLSMaster {
            let picked = options.selectedFormatId.flatMap { id in mediaInfo?.formats?.first { $0.formatId == id } }
            if picked == nil && options.videoResolution == .worst {
                args.append(contentsOf: ["-f", "w/b/best"])
            } else {
                args.append(contentsOf: ["-f", "b/best"])
                // `res` is the short side, as parsedHeight is (a `height<=` filter would
                // misread portrait video), and takes the nearest above when nothing fits.
                if let height = picked?.parsedHeight ?? options.videoResolution?.maxHeight {
                    args.append(contentsOf: ["-S", "res:\(height)"])
                }
            }
        } else if let customFormatId = options.selectedFormatId, !customFormatId.isEmpty, Self.isSafeFormatId(customFormatId) {
            let formatId: String
            if isSynthesizedDirectStream {
                formatId = "b/best"
            } else if !customFormatId.contains("+") {
                // If the selected format is video-only, automatically append best audio (+ba/b)
                if let info = mediaInfo,
                   let matchedFmt = info.formats?.first(where: { $0.formatId == customFormatId }),
                   matchedFmt.isVideoOnly {
                    formatId = "\(customFormatId)+ba/b"
                } else {
                    formatId = customFormatId
                }
            } else {
                formatId = customFormatId
            }
            args.append(contentsOf: ["-f", formatId])
        } else if let resolved = mediaInfo?.resolveSelectedFormats(options: options), !resolved.isEmpty {
            let formatId: String
            if isSynthesizedDirectStream {
                formatId = "b/best"
            } else if resolved.count == 2 {
                formatId = "\(resolved[0].formatId)+\(resolved[1].formatId)"
            } else {
                formatId = resolved[0].formatId
            }
            args.append(contentsOf: ["-f", formatId])
        } else {
            let maxH = options.videoResolution?.maxHeight
            let selector: String
            if isSynthesizedDirectStream {
                selector = "b/best"
            } else if options.videoResolution == .worst {
                selector = "worstvideo*+bestaudio/worst"
            } else if let h = maxH {
                if options.resolutionFallbackPolicy == .allowHigher {
                    selector = "bestvideo[height<=\(h)]+bestaudio/best[height<=\(h)]/bestvideo[height>\(h)]+bestaudio/best[height>\(h)]/best"
                } else {
                    // Strict ceiling: Best available ≤ requested height (e.g. 720p requested -> best <= 720p)
                    selector = "bestvideo[height<=\(h)]+bestaudio/best[height<=\(h)]"
                }
            } else {
                selector = "bestvideo+bestaudio/best"
            }

            args.append(contentsOf: ["-f", selector])
            // Without formats to rank (a playlist), yt-dlp must apply the chosen codecs,
            // ahead of resolution as `compareVideoFormats` does. These keys only prefer,
            // so a video without that codec still downloads.
            let codecSort = options.videoResolution == .worst ? "" : [
                options.videoCodec.flatMap { $0 == .auto ? nil : "vcodec:\($0.rawValue)," },
                options.audioCodec.flatMap { $0 == .auto ? nil : "acodec:\($0.rawValue)," }
            ].compactMap { $0 }.joined()
            if let h = maxH {
                args.append(contentsOf: ["-S", "\(codecSort)res:\(h),lang,quality,fps,hdr:12,vbr,abr,filesize"])
            } else {
                args.append(contentsOf: ["-S", "\(codecSort)lang,quality,res,height,fps,hdr:12,vbr,abr,filesize"])
            }
        }

        // 3. Common video postprocessing: container selection, codec conversion, and tone mapping
        if let mergeOutputFormat = Self.compatibleMergeOutputFormat(for: options) {
            args.append(contentsOf: ["--merge-output-format", mergeOutputFormat])
        }

        return args
    }

    /// `tonemap` works on linear light, so PQ/HLG is linearized first; feeding it
    /// the coded signal leaves a dark, desaturated picture.
    nonisolated static let hdrToSDRFilter =
        "zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p"

    /// Encoder arguments for a conversion; `toneMap` only for a PQ or HLG source.
    nonisolated static func videoConversionArguments(options: DownloadOptions, toneMap: Bool) -> [String] {
        let conversionCodec = options.conversionCodec ?? .none
        var videoConvertorArgs: [String] = ["-y"]
        if toneMap {
            videoConvertorArgs.append(contentsOf: ["-vf", hdrToSDRFilter])
        }

        // Every encoder needs explicit rate control: without it VideoToolbox
        // falls back to a low default bitrate (~2 Mb/s HEVC, ~1.3 Mb/s H.264
        // at 1080p) and x265 to CRF 28, visibly degrading the source.
        // libvpx-vp9 needs -b:v 0 for -crf to mean constant quality; its default
        // output measured far worse (SSIM 0.83 at a higher bitrate than CRF 24).
        // VideoToolbox constant quality (-q:v) is supported on Apple Silicon
        // hardware encoders only; Intel Macs and VMs without a media engine use x264/x265.
        #if arch(arm64)
        let h264Encoder = Self.hasHardwareEncoder(kCMVideoCodecType_H264)
            ? ["-c:v", "h264_videotoolbox", "-q:v", "80"] : ["-c:v", "libx264", "-crf", "18"]
        let h265Encoder = Self.hasHardwareEncoder(kCMVideoCodecType_HEVC)
            ? ["-c:v", "hevc_videotoolbox", "-q:v", "80"] : ["-c:v", "libx265", "-crf", "20"]
        #else
        let h264Encoder = ["-c:v", "libx264", "-crf", "18"]
        let h265Encoder = ["-c:v", "libx265", "-crf", "20"]
        #endif
        let vp9Encoder = ["-c:v", "libvpx-vp9", "-crf", "24", "-b:v", "0", "-row-mt", "1"]

        switch conversionCodec {
        case .av1:
            videoConvertorArgs.append(contentsOf: ["-c:v", "libsvtav1", "-preset", "8", "-crf", "28", "-strict", "experimental"])
        case .h265:
            videoConvertorArgs += h265Encoder
            if options.fileType == .mp4 {
                videoConvertorArgs += ["-tag:v", "hvc1"]
            }
        case .vp9:
            videoConvertorArgs += vp9Encoder
        case .h264:
            videoConvertorArgs += h264Encoder
        case .none:
            if toneMap && resolvedOutputFileExtension(for: options) == "webm" {
                // WebM accepts only VP8/VP9/AV1 video.
                videoConvertorArgs += vp9Encoder
            } else if toneMap {
                videoConvertorArgs += h264Encoder
            }
        }

        return videoConvertorArgs
    }

    nonisolated static func resolvedOutputFileExtension(for options: DownloadOptions) -> String {
        MediaFileRules.resolvedOutputFileExtension(for: options)
    }

    nonisolated static func compatibleMergeOutputFormat(for options: DownloadOptions) -> String? {
        MediaFileRules.compatibleMergeOutputFormat(for: options)
    }

    private func codecFallbackOutputWarnings(options: DownloadOptions) -> [String] {
        var warnings: [String] = []

        if let videoCodec = options.videoCodec, videoCodec != .auto {
            warnings.append("[Siphon] WARNING: Requested video codec \(videoCodec.rawValue) will fall back to the best available video codec if no matching format is available.")
        }

        if let audioCodec = options.audioCodec, audioCodec != .auto {
            warnings.append("[Siphon] WARNING: Requested audio codec \(audioCodec.rawValue) will fall back to the best available audio codec if no matching format is available.")
        }

        return warnings
    }

    private func cookieScopeKey(browser: String, url: String) -> String {
        let host = URL(string: url)?.host?.lowercased() ?? "global"
        return "\(browser):\(host)"
    }

    private func isCookieDenied(browser: String, url: String) -> Bool {
        let key = cookieScopeKey(browser: browser, url: url)
        return deniedCookieSources.contains(key) || deniedCookieSources.contains(browser)
    }

    private func recordCookieDenial(browser: String, url: String, errorOutput: String) {
        // Without Full Disk Access macOS denies Safari's cookie file for every
        // site until Siphon relaunches. A per-host entry re-ran a failing yt-dlp
        // (about 4 s) for each new host, and again for its CDN host.
        if browser == "safari" && isSafariPermissionError(errorOutput) {
            deniedCookieSources.insert(browser)
        } else {
            deniedCookieSources.insert(cookieScopeKey(browser: browser, url: url))
        }
    }

    func resetCookieDenial(for browser: String? = nil) {
        if let browser {
            deniedCookieSources.remove(browser)
            deniedCookieSources = deniedCookieSources.filter { !$0.hasPrefix("\(browser):") }
        } else {
            deniedCookieSources.removeAll()
        }
    }

    nonisolated static func cookiesFromBrowserArgument(for browser: String) -> String {
        return browser
    }

    private func appendCookieArgs(
        for url: String,
        to args: inout [String],
        force: Bool = false,
        browserOverride: String? = nil
    ) -> Bool {
        // Eporner videos are public, and its video API rejects a browser's
        // PHPSESSID with "Authorization failed. Try to reload page."
        if isEpornerURL(url) { return false }
        let browser: String?
        if browserOverride != nil {
            browser = Self.validatedBrowserCookieSource(browserOverride)
        } else {
            browser = configuredBrowserCookieSource()
        }
        guard let browser else { return false }
        if isCookieDenied(browser: browser, url: url) { return false }
        if force || !args.contains("--cookies-from-browser") {
            let cookieArg = Self.cookiesFromBrowserArgument(for: browser)
            args.insert(contentsOf: ["--cookies-from-browser", cookieArg], at: args.firstIndex(of: "--") ?? args.endIndex)
        }
        return true
    }

    nonisolated static func validatedBrowserCookieSource(_ raw: String?) -> String? {
        guard !UITestLaunchMode.isActive else { return nil }
        guard let raw else { return nil }
        let browser = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if browser == "none" || browser.isEmpty { return nil }
        // A Helium handoff reads Helium only; "chromium-based" searches every Chromium browser.
        if browser == "helium" { return browser }
        return SupportedBrowser.allowedRawValues.contains(browser) ? browser : nil
    }

    func configuredBrowserCookieSource() -> String? {
        guard !UITestLaunchMode.isActive else { return nil }
        let raw = userDefaults.string(forKey: UserDefaultsKeys.browserForCookies) ?? "safari"
        guard let browser = Self.validatedBrowserCookieSource(raw) else {
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "none" {
                LoggerService.shared.log("Invalid or unrecognized browserForCookies setting '\(raw)', falling back to none", level: .warning)
            }
            return nil
        }
        return browser
    }

    private func logCookieUsage(for url: String, usingBrowserCookies: Bool) {
        LoggerService.shared.log("yt-dlp request for \(hostForLog(url)) using browser cookies: \(usingBrowserCookies ? "yes" : "no")", level: .info)
    }

    private func hostForLog(_ url: String) -> String {
        URL(string: url)?.host ?? "unknown host"
    }

    private func appendJsRuntimeArgs(to args: inout [String]) {
        guard !args.contains("--js-runtimes"), let runtime = Self.findJsRuntime() else { return }
        args.append(contentsOf: ["--js-runtimes", "\(runtime.engine):\(runtime.path)"])
    }

    /// Opens a hardware-only compression session: virtual machines list VideoToolbox
    /// hardware encoders but fail to open them (-12903), so the encoder list is not enough.
    nonisolated static func hasHardwareEncoder(_ codec: CMVideoCodecType) -> Bool {
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 1280, height: 720, codecType: codec, encoderSpecification: spec,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &session)
        guard status == noErr, let session else { return false }
        VTCompressionSessionInvalidate(session)
        return true
    }

    nonisolated static func findJsRuntime() -> (engine: String, path: String)? {
        let fileManager = FileManager.default
        let homeDir = NSHomeDirectory()

        // Discover JS runtimes in order of preference for yt-dlp EJS challenge solving
        let candidatePaths: [(engine: String, path: String)] = [
            ("node", "/opt/homebrew/bin/node"),
            ("node", "/usr/local/bin/node"),
            ("bun", "\(homeDir)/.bun/bin/bun"),
            ("bun", "/opt/homebrew/bin/bun"),
            ("bun", "/usr/local/bin/bun"),
            ("deno", "/opt/homebrew/bin/deno"),
            ("deno", "/usr/local/bin/deno"),
            ("deno", "\(homeDir)/.deno/bin/deno"),
            ("quickjs", "/opt/homebrew/bin/qjs"),
            ("quickjs", "/usr/local/bin/qjs")
        ]

        return candidatePaths.first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    private func isRecuURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "recu.me" || host.hasSuffix(".recu.me")
    }

    private struct RecuExtractedMedia {
        let videoID: String
        let model: String
        let playlistURL: String
        let pageURL: String
        let title: String
        let thumbnailURL: String?
        let userAgent: String?
    }

    nonisolated static func recuVideoIdentity(from urlString: String) -> (model: String, videoID: String)? {
        guard let url = URL(string: urlString),
              let host = url.host?.lowercased(),
              host == "recu.me" || host.hasSuffix(".recu.me") else {
            return nil
        }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 3,
              parts[1].lowercased() == "video",
              !parts[0].isEmpty,
              !parts[2].isEmpty,
              parts[2].allSatisfy(\.isNumber) else {
            return nil
        }
        if parts.count >= 4 && parts[3].lowercased() != "play" {
            return nil
        }
        return (model: parts[0], videoID: parts[2])
    }

    nonisolated static func recuPlaylistURL(from apiResponse: String) -> String? {
        let decoded = apiResponse.decodingHTMLEntities()
            .replacingOccurrences(of: "\\/", with: "/")
        for regex in recuPlaylistRegexes {
            guard let match = regex.firstMatch(in: decoded, range: NSRange(decoded.startIndex..., in: decoded)),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: decoded) else {
                continue
            }
            let value = String(decoded[range]).replacingOccurrences(of: "&amp;", with: "&")
            guard let url = URL(string: value),
                  url.scheme?.lowercased() == "https",
                  url.user == nil,
                  url.password == nil else {
                continue
            }
            return url.absoluteString
        }
        return nil
    }

    private func recuImpersonationTarget(
        rawUserAgent: String?,
        browserCookieSource: String? = nil
    ) -> String {
        let ua = rawUserAgent?.lowercased() ?? ""
        if ua.contains("firefox/") { return "firefox:macos" }
        if ua.contains("safari/") && !ua.contains("chrome/") && !ua.contains("chromium/") {
            return "safari:macos"
        }
        if ua.contains("chrome/") || ua.contains("chromium/") { return "chrome:macos" }
        switch Self.validatedBrowserCookieSource(browserCookieSource) ?? configuredBrowserCookieSource() {
        case "firefox": return "firefox:macos"
        case "safari": return "safari:macos"
        default: return "chrome:macos"
        }
    }

    /// Recu's player appends the page token verbatim. The token carries its own
    /// `&`-separated parameters, so percent-encoding it as one value makes the API
    /// answer `wrong_token`.
    nonisolated static func recuAPIURL(videoID: String, token: String) -> String {
        "https://recu.me/api/video/\(videoID)?token=\(token)"
    }

    /// Recu's player adds `check` to every segment request (`window.__hlsCheck`);
    /// the CDN answers 422 without it. The value derives from the signed playlist query.
    nonisolated static func recuSegmentCheck(for playlistURL: String) -> String? {
        guard let items = URLComponents(string: playlistURL)?.queryItems else { return nil }
        func value(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
        let check = String(value("request_id").prefix(4))
            + String(value("uid").dropFirst(2).prefix(4))
            + String(value("expires").suffix(4))
        // Keep it a single safe token inside yt-dlp's `--extractor-args` syntax.
        guard !check.isEmpty, check.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            return nil
        }
        return check
    }

    nonisolated static let defaultRecuSignInPath = ["", "account", "signin"].joined(separator: "/")

    /// Mirrors Recu's own sign-in redirect, which returns to the video afterwards.
    nonisolated static func recuSignInURL(
        for pageURL: URL,
        signInPath: String = defaultRecuSignInPath
    ) -> URL? {
        guard var components = URLComponents(url: pageURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.path = signInPath
        components.percentEncodedQuery = "url=\(Data(pageURL.path.utf8).base64EncodedString())"
        return components.url
    }

    nonisolated static func isRecuSignInURL(_ url: URL?, signInPath: String = defaultRecuSignInPath) -> Bool {
        url?.path.starts(with: signInPath) == true
    }

    enum RecuAPIOutcome: Equatable {
        case stream(String)
        case signInRequired
        case staleToken
        case denied(String)
    }

    /// Maps the exact state strings that Recu's own player handles.
    nonisolated static func recuAPIOutcome(from response: String) -> RecuAPIOutcome {
        switch response.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "shall_signin":
            return .signInRequired
        case "wrong_token":
            return .staleToken
        case "shall_subscribe":
            return .denied(LanguageService.s("ytdlp_err_recu_me_refused_playback_for"))
        case "shall_confirm_email":
            return .denied(LanguageService.s("ytdlp_err_recu_me_requires_a_confirmed"))
        case "views_restricted":
            return .denied(LanguageService.s("ytdlp_err_recu_me_has_temporarily_restricted"))
        default:
            if let playlistURL = recuPlaylistURL(from: response) {
                return .stream(playlistURL)
            }
            return .denied(LanguageService.s("ytdlp_err_recu_me_did_not_return"))
        }
    }

    struct RecuBrowserSession: Sendable {
        let pageHTML: String
        let playlistURL: String
        let userAgent: String?
    }

    struct RecuPageState: Decodable {
        let challenge: Bool
        let token: String?
        let needsSignIn: Bool
        let usesSessionPlayer: Bool
        let html: String?
        let userAgent: String?
    }

    final class RecuNavigationDelegate: NSObject, WKNavigationDelegate {
        private var lastToken: String?

        /// A sign-in redirect may render the same token in a new document.
        /// Suppress duplicate polling only until the next navigation commits.
        func consumeToken(_ token: String) -> Bool {
            guard token != lastToken else { return false }
            lastToken = token
            return true
        }

        func webView(_ _: WKWebView, didCommit _: WKNavigation!) {
            lastToken = nil
        }

        nonisolated static func isAllowedHost(_ host: String) -> Bool {
            let h = host.lowercased()
            return h == "recu.me" || h.hasSuffix(".recu.me") ||
                   h == "challenges.cloudflare.com" || h.hasSuffix(".challenges.cloudflare.com") ||
                   h == "cloudflare.com" || h.hasSuffix(".cloudflare.com") ||
                   h == "cloudflareinsights.com" || h.hasSuffix(".cloudflareinsights.com")
        }

        nonisolated static func allowsNavigation(to url: URL?) -> Bool {
            guard let url, let scheme = url.scheme?.lowercased() else { return false }
            if ["about", "data", "blob"].contains(scheme) {
                return true
            }
            guard scheme == "https" || scheme == "http", let host = url.host?.lowercased() else {
                return false
            }
            return isAllowedHost(host)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard Self.allowsNavigation(to: navigationAction.request.url) else {
                decisionHandler(.cancel)
                return
            }
            if navigationAction.targetFrame == nil {
                // Reuse this policy-checked session for new-window links.
                // No UI delegate or separate popup WebView is needed.
                webView.load(navigationAction.request)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }

    /// A real close, unlike `isVisible`, which is also false while Siphon is hidden (Cmd-H).
    @MainActor
    final class BrowserSessionWindowDelegate: NSObject, NSWindowDelegate {
        private(set) var didClose = false

        func windowWillClose(_ _: Notification) {
            didClose = true
        }
    }

    /// Shows a WebKit session so the user can complete a site's check or sign-in.
    /// A hidden, windowless WKWebView reports `document.visibilityState == "hidden"`,
    /// and Cloudflare's managed challenge never completes there.
    private func presentBrowserSessionWindow(
        _ webView: WKWebView,
        title: String,
        delegate: BrowserSessionWindowDelegate
    ) -> NSWindow {
        let window = NSWindow(
            contentRect: webView.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.delegate = delegate
        window.title = title
        window.contentView = webView
        window.level = .floating
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate()
        NSApp.requestUserAttention(.criticalRequest)
        NotificationService.shared.sendAppUpdateNotification(
            title: title,
            body: LanguageService.s("site_verification_needed")
        )
        return window
    }

    func recuPageState(_ webView: WKWebView, videoID: String) async -> RecuPageState? {
        let script = """
        const playBtn = document.querySelector('#play_button');
        const playBtnToken = playBtn?.getAttribute('data-token');
        const playSession = playBtn?.getAttribute('data-play-session');
        const matchesVideo = playBtn?.getAttribute('data-video-id') === videoID;
        const playbackToken = matchesVideo ? (playBtnToken || playSession || null) : null;
        const hasSignInButton = !!document.querySelector('#top-signin-signin-button, a[href*="/account/signin"]');
        const isSignInPage = window.location.pathname.startsWith('/account/signin');

        return JSON.stringify({
            challenge: !!document.getElementById('challenge-error-text') || /^just a moment/i.test(document.title),
            token: playbackToken,
            needsSignIn: isSignInPage || hasSignInButton || (matchesVideo && !playbackToken),
            usesSessionPlayer: matchesVideo && !!playSession && !playBtnToken,
            html: matchesVideo ? document.documentElement.outerHTML : null,
            userAgent: navigator.userAgent
        });
        """
        let json: String? = await pageScriptResult { finish in
            webView.callAsyncJavaScript(script, arguments: ["videoID": videoID], in: nil, in: .defaultClient) { result in
                finish((try? result.get()) as? String)
            }
        }
        guard let data = json?.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RecuPageState.self, from: data)
    }

    /// The page's fetch has no deadline of its own and WebKit ignores task
    /// cancellation, so a stalled request would hold the job (and its slot) after
    /// Stop. It aborts after `recuAPITimeoutMs` or as soon as the task is cancelled.
    private static let recuAPITimeoutMs = 20_000

    private func recuAPIResponse(_ webView: WKWebView, url: String) async throws -> String {
        let script = """
        const controller = new AbortController();
        window.__siphonRecuAbort = controller;
        const timer = setTimeout(() => controller.abort(), timeoutMs);
        try {
            const response = await fetch(apiURL, { credentials: 'same-origin', headers: { 'X-Requested-With': 'XMLHttpRequest' }, signal: controller.signal });
            return await response.text();
        } finally {
            clearTimeout(timer);
        }
        """
        // The Swift-side deadline outlasts the page's own abort, in case WebKit
        // never delivers the callback at all.
        let response: String? = await withTaskCancellationHandler {
            await pageScriptResult(timeout: TimeInterval(Self.recuAPITimeoutMs) / 1000 + 5) { finish in
                webView.callAsyncJavaScript(
                    script,
                    arguments: ["apiURL": url, "timeoutMs": Self.recuAPITimeoutMs],
                    in: nil,
                    in: .defaultClient
                ) { result in
                    finish((try? result.get()) as? String)
                }
            }
        } onCancel: {
            Task { @MainActor [weak webView] in
                webView?.evaluateJavaScript("window.__siphonRecuAbort?.abort()", in: nil, in: .defaultClient) { _ in
                    // The aborted fetch resumes the waiting request above.
                }
            }
        }
        try Task.checkCancellation()
        guard let response else {
            LoggerService.shared.log("[ProtectedSite] stage=api result=request-failed", level: .debug)
            throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_recu_me_did_not_answer"))
        }
        return response
    }

    /// Recu sits behind a Cloudflare managed challenge and plays only for signed-in
    /// accounts, which a plain HTTP client cannot satisfy. Siphon resolves it in its own
    /// WebKit session: hidden while that session's clearance and sign-in are valid, and
    /// shown in a window only when the user must complete Cloudflare's check or sign in.
    /// Siphon never completes either step itself.
    private func loadRecuBrowserSession(pageURL: URL, videoID: String, requestedAt: Date) async throws -> RecuBrowserSession {
        if let loader = recuBrowserSessionLoader {
            return try await loader(pageURL, videoID)
        }
        guard processRunner is DefaultYtdlpProcessRunner else {
            throw YtdlpError.cloudflareBlocked
        }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = recuWebDataStore
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let messageHandler = BrowserCaptureMessageHandler()
        configuration.userContentController.add(messageHandler, name: "siphonCapture")
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.browserCaptureScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 760), configuration: configuration)
        webView.customUserAgent = Self.safariUserAgent
        let navigationDelegate = RecuNavigationDelegate()
        webView.navigationDelegate = navigationDelegate
        webView.load(URLRequest(url: pageURL))

        var window: NSWindow?
        let windowDelegate = BrowserSessionWindowDelegate()
        defer {
            _ = navigationDelegate
            _ = windowDelegate
            configuration.userContentController.removeScriptMessageHandler(forName: "siphonCapture")
            webView.stopLoading()
            webView.navigationDelegate = nil
            window?.contentView = nil
            window?.delegate = nil
            window?.close()
        }

        var deadline = Date().addingTimeInterval(15)
        var reloadedStaleToken = false
        var redirectedToSignIn = false
        var sessionPageHTML: String?
        var sessionUserAgent: String?

        func presentWindow(reason: String) throws {
            guard window == nil else { return }
            guard mayOpenSessionWindow(for: "recu.me", requestedAt: requestedAt) else {
                throw YtdlpError.downloadFailed(LanguageService.s("verification_window_closed"))
            }
            LoggerService.shared.log("[ProtectedSite] stage=browser-session result=\(reason); waiting for the user", level: .info)
            window = presentBrowserSessionWindow(
                webView,
                title: LanguageService.s("recu_verification_title"),
                delegate: windowDelegate
            )
            deadline = Date().addingTimeInterval(300)
        }

        while true {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 500_000_000)
            try Task.checkCancellation()

            if windowDelegate.didClose {
                recordSessionWindowClosed(for: "recu.me")
                throw YtdlpError.downloadFailed(LanguageService.s("verification_window_closed"))
            }
            if Date() > deadline {
                guard window != nil else {
                    try presentWindow(reason: "page-timeout")
                    continue
                }
                throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_recu_me_verification_or_sign"))
            }

            guard let state = await recuPageState(webView, videoID: videoID) else { continue }
            if state.challenge {
                try presentWindow(reason: "challenge")
                continue
            }

            if let html = state.html {
                sessionPageHTML = html
                sessionUserAgent = state.userAgent
            }
            // Starting the player can remove #play_button. Completion must
            // depend on the captured request, not on that button remaining.
            if let html = sessionPageHTML,
               let stream = messageHandler.streams.first(where: {
                    guard let url = URL(string: $0.url), let frame = URL(string: $0.frameURL) else { return false }
                    let framePath = frame.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    let targetPath = pageURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    return url.scheme == "https" && url.pathExtension.lowercased() == "m3u8"
                        && frame.host == pageURL.host && framePath == targetPath
               }) {
                return RecuBrowserSession(pageHTML: html, playlistURL: stream.url, userAgent: sessionUserAgent)
            }

            if state.needsSignIn && state.token == nil {
                if !redirectedToSignIn {
                    redirectedToSignIn = true
                    if let currentWindow = window {
                        currentWindow.orderFrontRegardless()
                        NSApp.requestUserAttention(.criticalRequest)
                    } else {
                        try presentWindow(reason: "sign-in-required")
                    }
                    deadline = Date().addingTimeInterval(300)
                    if let currentURL = webView.url, !Self.isRecuSignInURL(currentURL),
                       let signInURL = Self.recuSignInURL(for: pageURL) {
                        LoggerService.shared.log("[ProtectedSite] stage=browser-session result=redirecting-to-signin", level: .info)
                        webView.load(URLRequest(url: signInURL))
                    }
                }
                continue
            }

            if state.usesSessionPlayer, let token = state.token {
                // Current players own the session API. Capture the HLS request
                // they authorize instead of treating a play-session as a legacy token.
                if navigationDelegate.consumeToken(token) {
                    let clicked: Bool? = await pageScriptResult { finish in
                        webView.callAsyncJavaScript(
                            "const button = document.querySelector('#play_button'); if (!button) return false; button.click(); return true;",
                            arguments: [:], in: nil, in: .page
                        ) { result in
                            finish((try? result.get()) as? Bool)
                        }
                    }
                    try Task.checkCancellation()
                    guard let clicked else {
                        throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_recu_me_s_player_did"))
                    }
                    // A button gone since the state check may mean the player already
                    // started; polling continues and the page deadline still applies.
                    if !clicked {
                        LoggerService.shared.log("[ProtectedSite] stage=browser-session result=play-button-missing", level: .debug)
                    }
                }
                continue
            }

            // Retry a repeated token after sign-in commits a new document.
            guard let token = state.token, let html = state.html,
                  navigationDelegate.consumeToken(token) else { continue }

            let response = try await recuAPIResponse(webView, url: Self.recuAPIURL(videoID: videoID, token: token))
            switch Self.recuAPIOutcome(from: response) {
            case .stream(let playlistURL):
                LoggerService.shared.log("[ProtectedSite] stage=api result=stream-found", level: .debug)
                return RecuBrowserSession(pageHTML: html, playlistURL: playlistURL, userAgent: state.userAgent)
            case .signInRequired:
                redirectedToSignIn = true
                if let currentWindow = window {
                    currentWindow.orderFrontRegardless()
                    NSApp.requestUserAttention(.criticalRequest)
                } else {
                    try presentWindow(reason: "sign-in-required")
                }
                deadline = Date().addingTimeInterval(300)
                if let signInURL = Self.recuSignInURL(for: pageURL) {
                    webView.load(URLRequest(url: signInURL))
                }
            case .staleToken:
                guard !reloadedStaleToken else {
                    throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_recu_me_rejected_the_refreshed"))
                }
                reloadedStaleToken = true
                LoggerService.shared.log("[ProtectedSite] stage=api result=stale-token; reloading once", level: .info)
                webView.reload()
            case .denied(let message):
                LoggerService.shared.log("[ProtectedSite] stage=api result=denied bytes=\(response.utf8.count)", level: .debug)
                throw YtdlpError.downloadFailed(message)
            }
        }
    }

    // Preview and download each resolved recu through a full WebKit page load
    // and an API call. The download reuses the preview's result once; a stale
    // playlist still gets the HTTP 410 refresh, which bypasses this.
    private static let recuMediaReuseInterval: TimeInterval = 5 * 60
    private var recentRecuMedia: [String: (media: RecuExtractedMedia, resolvedAt: Date)] = [:]

    private func resolveRecuMediaInfo(url: String, reuseRecent: Bool = true) async throws -> RecuExtractedMedia {
        guard let identity = Self.recuVideoIdentity(from: url),
              let pageURL = URL(string: "https://recu.me/\(identity.model)/video/\(identity.videoID)/play") else {
            throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_unsupported_protected_site_url_expected"))
        }
        if let recent = recentRecuMedia.removeValue(forKey: identity.videoID), reuseRecent,
           Date().timeIntervalSince(recent.resolvedAt) < Self.recuMediaReuseInterval {
            return recent.media
        }
        let media = try await resolveRecuMediaUncached(identity: identity, pageURL: pageURL)
        let now = Date()
        // ponytail: expiry is the bound. Each entry costs a full WebKit page load,
        // so five minutes holds only a handful; add a count cap if that changes.
        recentRecuMedia = recentRecuMedia.filter { now.timeIntervalSince($0.value.resolvedAt) < Self.recuMediaReuseInterval }
        recentRecuMedia[identity.videoID] = (media, now)
        return media
    }

    private func resolveRecuMediaUncached(
        identity: (model: String, videoID: String),
        pageURL: URL
    ) async throws -> RecuExtractedMedia {
        let requestedAt = Date()
        let session = try await withExclusiveWebKitSession(site: "recu.me") {
            try Task.checkCancellation()
            guard mayOpenSessionWindow(for: "recu.me", requestedAt: requestedAt) else {
                throw YtdlpError.downloadFailed(LanguageService.s("verification_window_closed"))
            }
            return try await loadRecuBrowserSession(pageURL: pageURL, videoID: identity.videoID, requestedAt: requestedAt)
        }
        let lastPageHTML = session.pageHTML

        let title: String = {
            for regex in Self.ogTitleRegexes {
                guard let match = regex.firstMatch(in: lastPageHTML, range: NSRange(lastPageHTML.startIndex..., in: lastPageHTML)),
                      match.numberOfRanges > 1,
                      let range = Range(match.range(at: 1), in: lastPageHTML) else {
                    continue
                }
                var value = String(lastPageHTML[range])
                if let stripRegex = Self.htmlTagStripRegex {
                    value = stripRegex.stringByReplacingMatches(in: value, options: [], range: NSRange(location: 0, length: (value as NSString).length), withTemplate: "")
                }
                value = value.decodingHTMLEntities().trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
            return "\(identity.model) - \(identity.videoID)"
        }()

        let thumbnail: String? = {
            for regex in Self.ogImageRegexes {
                guard let match = regex.firstMatch(in: lastPageHTML, range: NSRange(lastPageHTML.startIndex..., in: lastPageHTML)),
                      match.numberOfRanges > 1,
                      let range = Range(match.range(at: 1), in: lastPageHTML) else {
                    continue
                }
                let value = String(lastPageHTML[range]).decodingHTMLEntities()
                if let candidate = URL(string: value),
                   ["http", "https"].contains(candidate.scheme?.lowercased() ?? "") {
                    return candidate.absoluteString
                }
            }
            return nil
        }()

        return RecuExtractedMedia(
            videoID: identity.videoID,
            model: identity.model,
            playlistURL: session.playlistURL,
            pageURL: pageURL.absoluteString,
            title: title,
            thumbnailURL: thumbnail,
            userAgent: session.userAgent
        )
    }

    // MARK: - Privacy.com.br Extractor

    nonisolated static func isPrivacyURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "privacy.com.br" || host.hasSuffix(".privacy.com.br")
    }

    private func isPrivacyURL(_ urlOrHost: String) -> Bool {
        Self.isPrivacyURL(urlOrHost)
    }

    nonisolated static func privacyPostIdentity(from urlString: String) -> (postID: String, creator: String?)? {
        guard let url = URL(string: urlString),
              isPrivacyURL(urlString) else {
            return nil
        }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2,
              parts[0].lowercased() == "post",
              !parts[1].isEmpty else {
            return nil
        }
        let creator = parts.count >= 3 && !parts[2].isEmpty ? parts[2] : nil
        return (postID: parts[1], creator: creator)
    }

    struct PrivacyCapturedHeader: Sendable, Equatable {
        let name: String
        let value: String
    }

    struct PrivacyCapturedStream: Sendable, Equatable {
        let url: String
        let frameURL: String
        let headers: [PrivacyCapturedHeader]
    }

    struct PrivacyBrowserSession: Sendable {
        let pageHTML: String
        let playlistURL: String
        let frameURL: String
        let headers: [PrivacyCapturedHeader]
        let userAgent: String?
    }

    private struct PrivacyExtractedMedia {
        let postID: String
        let creator: String?
        let playlistURL: String
        let pageURL: String
        let frameURL: String
        let title: String
        let thumbnailURL: String?
        let headers: [PrivacyCapturedHeader]
        let userAgent: String?
    }

    private struct PrivacyPageState: Decodable {
        let challenge: Bool
        let needsSignIn: Bool
        let html: String?
        let userAgent: String?
    }

    nonisolated private static let blockedPrivacyHeaderNames: Set<String> = [
        "host", "content-length", "transfer-encoding", "connection", "keep-alive",
        "upgrade", "proxy-authorization", "proxy-connection", "te", "trailer",
        "accept-encoding", "range", "if-range", "if-modified-since", "if-none-match",
        "cookie", "user-agent", "origin", "referer", "accept",
        "sec-fetch-site", "sec-fetch-mode", "sec-fetch-dest",
        "sec-ch-ua", "sec-ch-ua-mobile", "sec-ch-ua-platform"
    ]

    nonisolated private static func isValidHTTPToken(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 128 else { return false }
        for byte in name.utf8 {
            let isAlphaNum = (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
            let isSymbol: Bool
            switch byte {
            case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, 0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:
                isSymbol = true
            default:
                isSymbol = false
            }
            if !isAlphaNum && !isSymbol { return false }
        }
        return true
    }

    nonisolated private static func isValidHTTPHeaderValue(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 8192 else { return false }
        for scalar in value.unicodeScalars {
            let v = scalar.value
            if v == 0x09 { continue } // horizontal tab
            if v < 0x20 || v > 0x7E { return false }
        }
        return true
    }

    /// Validates and filters request headers captured from the page's HLS player.
    /// Keeps custom authorization/token headers (such as `Content` or `Authorization`)
    /// while dropping hop-by-hop, transport, and explicitly managed headers.
    nonisolated static func sanitizedPrivacyHeaders(from raw: [String: String]) -> [PrivacyCapturedHeader] {
        var deduped: [String: PrivacyCapturedHeader] = [:]
        for (rawName, rawValue) in raw {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = name.lowercased()
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !blockedPrivacyHeaderNames.contains(lower),
                  isValidHTTPToken(name),
                  isValidHTTPHeaderValue(value) else {
                continue
            }
            deduped[lower] = PrivacyCapturedHeader(name: name, value: value)
        }
        return deduped.values
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
            .prefix(16)
            .map { $0 }
    }

    nonisolated static func privacyCapturedStream(
        url: String,
        frameURL: String,
        rawHeaders: [String: String]
    ) -> PrivacyCapturedStream? {
        guard let base = capturedStream(url: url, frameURL: frameURL, filterAds: false),
              let parsed = URL(string: base.url),
              parsed.path.lowercased().contains(".m3u8") else {
            return nil
        }
        return PrivacyCapturedStream(
            url: base.url,
            frameURL: base.frameURL,
            headers: sanitizedPrivacyHeaders(from: rawHeaders)
        )
    }

    nonisolated static func privacyHeaderArguments(for headers: [PrivacyCapturedHeader]) -> [String] {
        headers.flatMap { ["--add-header", "\($0.name):\($0.value)"] }
    }

    nonisolated static func replacingPrivacyHeaders(
        in args: [String],
        oldHeaders: [PrivacyCapturedHeader],
        newHeaders: [PrivacyCapturedHeader]
    ) -> [String] {
        let oldEntries = Set(oldHeaders.map { "\($0.name):\($0.value)" })
        var result: [String] = []
        var index = 0
        while index < args.count {
            if args[index] == "--add-header",
               index + 1 < args.count,
               oldEntries.contains(args[index + 1]) {
                index += 2
                continue
            }
            result.append(args[index])
            index += 1
        }
        let newArgs = privacyHeaderArguments(for: newHeaders)
        if !newArgs.isEmpty {
            if let separator = result.lastIndex(of: "--") {
                result.insert(contentsOf: newArgs, at: separator)
            } else {
                result.append(contentsOf: newArgs)
            }
        }
        return result
    }

    nonisolated private static func appendCORSFetchHeaders(origin: String, referer: String, to args: inout [String]) {
        args.append(contentsOf: ["--add-header", "Origin:\(origin)"])
        args.append(contentsOf: ["--add-header", "Referer:\(referer)"])
        args.append(contentsOf: ["--add-header", "Accept:*/*"])
        args.append(contentsOf: ["--add-header", "Sec-Fetch-Site:cross-site"])
        args.append(contentsOf: ["--add-header", "Sec-Fetch-Mode:cors"])
        args.append(contentsOf: ["--add-header", "Sec-Fetch-Dest:empty"])
    }

    private func probeSignedHLSPlaylistMediaInfo(
        path: String,
        playlistURL: String,
        origin: String,
        referer: String,
        userAgent: String?,
        extraHeaderArgs: [String],
        proxy: String?,
        id: String,
        title: String,
        thumbnailURL: String?,
        uploader: String?
    ) async throws -> MediaInfo {
        var parsedInfo: MediaInfo?
        var probeArgs = [
            path,
            "--ignore-config",
            "--dump-json",
            "--no-playlist",
            "--no-warnings"
        ]
        if let userAgent, !userAgent.isEmpty {
            probeArgs.append(contentsOf: ["--user-agent", userAgent])
        }
        Self.appendCORSFetchHeaders(origin: origin, referer: referer, to: &probeArgs)
        probeArgs.append(contentsOf: extraHeaderArgs)
        if let proxy, !proxy.isEmpty {
            probeArgs.append(contentsOf: ["--proxy", proxy])
        }
        probeArgs.append("--")
        probeArgs.append(playlistURL)

        do {
            let output = try await runCommand(probeArgs)
            if let data = output.data(using: .utf8) {
                parsedInfo = try? JSONDecoder().decode(MediaInfo.self, from: data)
            }
        } catch {
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            LoggerService.shared.log("[ProtectedSite] playlist metadata probe failed; using synthesized HLS metadata", level: .debug)
        }

        let fallbackFormat = MediaFormat(
            formatId: "hls",
            ext: "mp4",
            resolution: nil,
            fps: nil,
            vcodec: nil,
            acodec: nil,
            tbr: nil
        )
        return MediaInfo(
            id: id,
            title: title,
            description: parsedInfo?.description,
            thumbnail: parsedInfo?.thumbnail ?? thumbnailURL,
            duration: parsedInfo?.duration,
            uploader: parsedInfo?.uploader ?? uploader,
            uploadDate: parsedInfo?.uploadDate,
            viewCount: parsedInfo?.viewCount,
            likeCount: parsedInfo?.likeCount,
            formats: parsedInfo?.formats?.isEmpty == false ? parsedInfo?.formats : [fallbackFormat],
            subtitles: parsedInfo?.subtitles,
            automaticCaptions: parsedInfo?.automaticCaptions,
            chapters: parsedInfo?.chapters,
            playlist: nil,
            playlistIndex: nil,
            playlistCount: nil,
            webpageUrl: referer,
            originalUrl: playlistURL,
            formatProtocol: "m3u8_native",
            manifestUrl: playlistURL
        )
    }

    nonisolated static func httpCookies(from cookieHeader: String, for url: URL) -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else { return [] }
        return cookieHeader.split(separator: ";", omittingEmptySubsequences: true).compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let name = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty,
                  !name.contains("\r"), !name.contains("\n"),
                  !value.contains("\r"), !value.contains("\n") else {
                return nil
            }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: host,
                .path: "/"
            ]
            if url.scheme?.lowercased() == "https" {
                properties[.secure] = "TRUE"
            }
            return HTTPCookie(properties: properties)
        }
    }

    private func setWebKitCookies(_ cookies: [HTTPCookie], in store: WKHTTPCookieStore) async {
        for cookie in cookies {
            guard !Task.isCancelled else { return }
            await withCheckedContinuation { continuation in
                store.setCookie(cookie) { continuation.resume() }
            }
        }
    }

    nonisolated static func privacyCookies(from cookieHeader: String, for url: URL) -> [HTTPCookie] {
        guard isPrivacyURL(url.absoluteString) else { return [] }
        return httpCookies(from: cookieHeader, for: url)
    }

    nonisolated static func privacySessionCookies(from cookies: [HTTPCookie]) -> [HTTPCookie] {
        cookies.filter { cookie in
            let name = cookie.name.lowercased()
            let host = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return isPrivacyURL(host) &&
                !name.hasPrefix("cf_") && !name.hasPrefix("__cf") && name != "_cfuvid"
        }
    }

    nonisolated static func privacyCookiesToSeed(_ cookies: [HTTPCookie], existing: [HTTPCookie]) -> [HTTPCookie] {
        func key(_ cookie: HTTPCookie) -> String {
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return "\(domain)\n\(cookie.name)"
        }
        let existingKeys = Set(existing.map(key))
        return cookies.filter { !existingKeys.contains(key($0)) }
    }

    private func seedPrivacyWebKitCookies(_ rawCookies: String?, for url: URL) async {
        guard let rawCookies, !rawCookies.isEmpty else { return }
        let cookies = Self.privacyCookies(from: rawCookies, for: url)
        guard !cookies.isEmpty else { return }
        await setWebKitCookies(cookies, in: privacyWebDataStore.httpCookieStore)
        LoggerService.shared.log("[ProtectedSite] stage=privacy-webkit cookies-seeded=\(cookies.count)", level: .debug)
    }

    private func seedPrivacySafariSession() async {
        let provider = safariCookiesProvider
        let safariCookies = await Task.detached {
            Self.privacySessionCookies(from: provider())
        }.value
        let store = privacyWebDataStore.httpCookieStore
        let cookies = Self.privacyCookiesToSeed(safariCookies, existing: await store.allCookies())
        guard !Task.isCancelled, !cookies.isEmpty else { return }
        await setWebKitCookies(cookies, in: store)
        LoggerService.shared.log("[ProtectedSite] stage=privacy-webkit safari-cookies=\(cookies.count)", level: .debug)
    }

    /// Injected at document start in every frame so XHR/fetch wrappers are in place
    /// before the player loads its `.m3u8` playlist with its custom token header.
    nonisolated static let privacyCaptureScript = #"""
    (() => {
        if (window.__siphonPrivacyCapture) return;
        window.__siphonPrivacyCapture = true;
        const reported = new Set();
        const isHLS = (u) => typeof u === 'string' && /\.m3u8(?:[?#]|$)/i.test(u);
        const resolveURL = (u) => {
            try { return new URL(String(u), location.href).href; } catch (_) { return ''; }
        };
        const report = (rawURL, headers) => {
            const url = resolveURL(rawURL);
            if (!isHLS(url)) return;
            const cleanHeaders = {};
            if (headers && typeof headers === 'object') {
                for (const [k, v] of Object.entries(headers)) {
                    if (typeof k === 'string' && typeof v === 'string' && k && v) {
                        cleanHeaders[k] = v;
                    }
                }
            }
            const sig = url + '|' + Object.keys(cleanHeaders).sort().map((k) => k + ':' + cleanHeaders[k]).join('\n');
            if (reported.has(sig)) return;
            reported.add(sig);
            try {
                window.webkit.messageHandlers.siphonPrivacyCapture.postMessage({
                    url,
                    frame: location.href,
                    headers: cleanHeaders
                });
            } catch (_) {}
        };
        const collectHeaders = (source, target) => {
            if (!source) return;
            if (typeof Headers !== 'undefined' && source instanceof Headers) {
                source.forEach((v, k) => { target[k] = v; });
            } else if (Array.isArray(source)) {
                for (const pair of source) {
                    if (Array.isArray(pair) && pair.length >= 2) target[String(pair[0])] = String(pair[1]);
                }
            } else if (typeof source === 'object') {
                for (const [k, v] of Object.entries(source)) {
                    if (v != null) target[k] = String(v);
                }
            }
        };

        const origOpen = XMLHttpRequest.prototype.open;
        const origSetHeader = XMLHttpRequest.prototype.setRequestHeader;
        const origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(method, url) {
            this.__siphonURL = url;
            this.__siphonHeaders = {};
            return origOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.setRequestHeader = function(name, value) {
            if (this.__siphonHeaders && typeof name === 'string') {
                const existing = this.__siphonHeaders[name];
                this.__siphonHeaders[name] = existing ? (existing + ', ' + String(value)) : String(value);
            }
            return origSetHeader.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function() {
            try {
                if (this.__siphonURL) report(this.__siphonURL, this.__siphonHeaders || {});
            } catch (_) {}
            return origSend.apply(this, arguments);
        };

        if (typeof window.fetch === 'function') {
            const origFetch = window.fetch.bind(window);
            window.fetch = function(input, init) {
                try {
                    const url = typeof input === 'string'
                        ? input
                        : (input instanceof URL ? input.href : (input && input.url ? input.url : ''));
                    const headers = {};
                    if (input && typeof Request !== 'undefined' && input instanceof Request) {
                        collectHeaders(input.headers, headers);
                    }
                    if (init && init.headers) {
                        collectHeaders(init.headers, headers);
                    }
                    if (url) report(url, headers);
                } catch (_) {}
                return origFetch(input, init);
            };
        }

        try {
            new PerformanceObserver((list) => list.getEntries().forEach((entry) => {
                if (isHLS(entry.name)) report(entry.name, {});
            })).observe({ type: 'resource', buffered: true });
        } catch (_) {}
    })();
    """#

    @MainActor
    final class PrivacyCaptureMessageHandler: NSObject, WKScriptMessageHandler {
        private(set) var streams: [PrivacyCapturedStream] = []

        var bestStream: PrivacyCapturedStream? {
            streams.first(where: { !$0.headers.isEmpty }) ?? streams.first
        }

        func reset() {
            streams.removeAll()
        }

        func record(_ stream: PrivacyCapturedStream) {
            if let existingIndex = streams.firstIndex(where: { $0.url == stream.url }) {
                if !stream.headers.isEmpty && stream.headers != streams[existingIndex].headers {
                    streams[existingIndex] = stream
                }
                return
            }
            guard streams.count < 32 else { return }
            streams.append(stream)
        }

        func userContentController(_ _: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let url = body["url"] as? String,
                  let frameURL = body["frame"] as? String else {
                return
            }
            let rawHeaders = body["headers"] as? [String: String] ?? [:]
            guard let stream = YtdlpService.privacyCapturedStream(
                url: url,
                frameURL: frameURL,
                rawHeaders: rawHeaders
            ) else {
                return
            }
            record(stream)
        }
    }

    final class PrivacyNavigationDelegate: NSObject, WKNavigationDelegate {
        private let onMainFrameCommit: (@MainActor () -> Void)?

        init(onMainFrameCommit: (@MainActor () -> Void)? = nil) {
            self.onMainFrameCommit = onMainFrameCommit
        }

        nonisolated static func allowsNavigation(to url: URL?, isMainFrame: Bool?) -> Bool {
            guard let isMainFrame, let url, let scheme = url.scheme?.lowercased() else { return false }
            if ["about", "data", "blob"].contains(scheme) {
                return true
            }
            guard scheme == "https" || scheme == "http", let host = url.host?.lowercased() else {
                return false
            }
            if YtdlpService.isPrivacyURL(host) {
                return true
            }
            guard !isMainFrame, scheme == "https" else { return false }
            let isCloudflare = host == "challenges.cloudflare.com" || host.hasSuffix(".challenges.cloudflare.com")
                || host == "cloudflare.com" || host.hasSuffix(".cloudflare.com")
                || host == "cloudflareinsights.com" || host.hasSuffix(".cloudflareinsights.com")
            let isReCAPTCHA = ["www.google.com", "www.recaptcha.net"].contains(host)
                && url.pathComponents.dropFirst().first == "recaptcha"
            let isHCaptcha = host == "hcaptcha.com" || host.hasSuffix(".hcaptcha.com")
            return isCloudflare || isReCAPTCHA || isHCaptcha
        }

        func webView(_ _: WKWebView, didCommit _: WKNavigation!) {
            onMainFrameCommit?()
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            guard Self.allowsNavigation(to: navigationAction.request.url, isMainFrame: isMainFrame) else {
                decisionHandler(.cancel)
                return
            }
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }

    nonisolated static func isPrivacySignInURL(_ url: URL?) -> Bool {
        guard let path = url?.path.lowercased() else { return false }
        let prefixes = ["/auth", "/login", "/signin", "/sign-in", "/entrar", "/account/login"]
        return prefixes.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    private func privacyPageState(_ webView: WKWebView) async -> PrivacyPageState? {
        let script = """
        const path = (window.location.pathname || '').toLowerCase();
        const isAuthPath = /^\\/(auth|login|signin|sign-in|entrar|account\\/login)(\\/|$)/.test(path);
        const hasPasswordInput = !!document.querySelector('input[type="password"]');
        const isChallenge = !!document.getElementById('challenge-error-text')
            || !!document.querySelector('.cf-turnstile, #cf-chl-widget')
            || /^just a moment/i.test(document.title || '');
        return JSON.stringify({
            challenge: isChallenge,
            needsSignIn: isAuthPath || (hasPasswordInput && !path.startsWith('/post/')),
            html: document.documentElement ? document.documentElement.outerHTML : null,
            userAgent: navigator.userAgent
        });
        """
        let json: String? = await pageScriptResult { finish in
            webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) { result in
                finish((try? result.get()) as? String)
            }
        }
        guard let data = json?.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PrivacyPageState.self, from: data)
    }

    nonisolated static func effectivePrivacyBrowserCookieSource(
        explicit: String?,
        configured: String?
    ) -> String? {
        let trimmed = explicit?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            return validatedBrowserCookieSource(trimmed)
        }
        return configured
    }

    nonisolated static func privacyURLMatchesTarget(_ currentURL: URL?, targetURL: URL) -> Bool {
        guard let currentURL, isPrivacyURL(currentURL.absoluteString) else { return false }
        if let targetPostID = privacyPostIdentity(from: targetURL.absoluteString)?.postID.lowercased() {
            return privacyPostIdentity(from: currentURL.absoluteString)?.postID.lowercased() == targetPostID
        }
        let currentPath = currentURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let targetPath = targetURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        return currentPath == targetPath
    }

    nonisolated static func privacyStreamMatchesTarget(
        _ stream: PrivacyCapturedStream,
        currentPageURL: URL?,
        targetURL: URL
    ) -> Bool {
        guard privacyURLMatchesTarget(currentPageURL, targetURL: targetURL) else { return false }
        if let frameURL = URL(string: stream.frameURL),
           privacyPostIdentity(from: frameURL.absoluteString) != nil {
            return privacyURLMatchesTarget(frameURL, targetURL: targetURL)
        }
        return true
    }

    private func loadPrivacyBrowserSession(
        pageURL: URL,
        rawCookies: String?,
        effectiveBrowserSource: String?,
        requestedAt: Date
    ) async throws -> PrivacyBrowserSession {
        if let loader = privacyBrowserSessionLoader {
            return try await loader(pageURL)
        }
        guard processRunner is DefaultYtdlpProcessRunner else {
            throw YtdlpError.cloudflareBlocked
        }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = privacyWebDataStore
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true

        await seedPrivacyWebKitCookies(rawCookies, for: pageURL)
        if effectiveBrowserSource == "safari" {
            await seedPrivacySafariSession()
        }

        let messageHandler = PrivacyCaptureMessageHandler()
        configuration.userContentController.add(messageHandler, name: "siphonPrivacyCapture")
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.privacyCaptureScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))

        var firstHeaderlessStreamAt: Date?
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 800), configuration: configuration)
        let navigationDelegate = PrivacyNavigationDelegate {
            messageHandler.reset()
            firstHeaderlessStreamAt = nil
        }
        webView.navigationDelegate = navigationDelegate
        webView.load(URLRequest(url: pageURL))

        var window: NSWindow?
        let windowDelegate = BrowserSessionWindowDelegate()
        defer {
            _ = navigationDelegate
            _ = windowDelegate
            configuration.userContentController.removeScriptMessageHandler(forName: "siphonPrivacyCapture")
            webView.stopLoading()
            webView.navigationDelegate = nil
            window?.contentView = nil
            window?.delegate = nil
            window?.close()
        }

        var deadline = Date().addingTimeInterval(15)
        var awaitingSignIn = false
        var returnedToPostAfterSignIn = false
        var lastHTML = ""
        var lastUserAgent: String?

        func presentWindow(reason: String) throws {
            guard window == nil else { return }
            guard mayOpenSessionWindow(for: "privacy.com.br", requestedAt: requestedAt) else {
                throw YtdlpError.downloadFailed(LanguageService.s("verification_window_closed"))
            }
            LoggerService.shared.log("[ProtectedSite] stage=privacy-session result=\(reason); waiting for the user", level: .info)
            window = presentBrowserSessionWindow(
                webView,
                title: LanguageService.s("privacy_verification_title"),
                delegate: windowDelegate
            )
            deadline = Date().addingTimeInterval(300)
        }

        while true {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 500_000_000)
            try Task.checkCancellation()

            if windowDelegate.didClose {
                recordSessionWindowClosed(for: "privacy.com.br")
                throw YtdlpError.downloadFailed(LanguageService.s("verification_window_closed"))
            }

            if let state = await privacyPageState(webView) {
                if let html = state.html, !html.isEmpty { lastHTML = html }
                if let ua = state.userAgent, !ua.isEmpty { lastUserAgent = ua }

                if state.challenge {
                    try presentWindow(reason: "challenge")
                } else if state.needsSignIn || Self.isPrivacySignInURL(webView.url) {
                    awaitingSignIn = true
                    returnedToPostAfterSignIn = false
                    try presentWindow(reason: "sign-in-required")
                } else if awaitingSignIn, !returnedToPostAfterSignIn, !webView.isLoading {
                    if !Self.privacyURLMatchesTarget(webView.url, targetURL: pageURL) {
                        returnedToPostAfterSignIn = true
                        LoggerService.shared.log("[ProtectedSite] stage=privacy-session result=returning-to-post", level: .debug)
                        webView.load(URLRequest(url: pageURL))
                        continue
                    }
                }
            }

            if let stream = messageHandler.bestStream {
                guard Self.privacyStreamMatchesTarget(stream, currentPageURL: webView.url, targetURL: pageURL) else {
                    messageHandler.reset()
                    firstHeaderlessStreamAt = nil
                    continue
                }
                if !stream.headers.isEmpty {
                    LoggerService.shared.log("[ProtectedSite] stage=privacy-session result=stream-found headers=\(stream.headers.count)", level: .debug)
                    return PrivacyBrowserSession(
                        pageHTML: lastHTML,
                        playlistURL: stream.url,
                        frameURL: stream.frameURL,
                        headers: stream.headers,
                        userAgent: lastUserAgent
                    )
                }
                let first = firstHeaderlessStreamAt ?? Date()
                firstHeaderlessStreamAt = first
                if Date().timeIntervalSince(first) >= 1.5 {
                    LoggerService.shared.log("[ProtectedSite] stage=privacy-session result=stream-found headers=0", level: .debug)
                    return PrivacyBrowserSession(
                        pageHTML: lastHTML,
                        playlistURL: stream.url,
                        frameURL: stream.frameURL,
                        headers: [],
                        userAgent: lastUserAgent
                    )
                }
                continue
            }

            if Date() > deadline {
                guard window != nil else {
                    try presentWindow(reason: "no-stream")
                    continue
                }
                throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_privacy_verification_or_sign"))
            }
        }
    }

    private struct PrivacySessionCacheKey: Hashable {
        let postKey: String
        let route: String
        let rawCookiesHash: String
        let browserSource: String
    }

    private static let privacyMediaReuseInterval: TimeInterval = 5 * 60
    private var recentPrivacyMedia: [PrivacySessionCacheKey: (media: PrivacyExtractedMedia, resolvedAt: Date)] = [:]

    private func resolvePrivacyMediaInfo(
        url: String,
        rawCookies: String?,
        browserCookieSource: String?,
        reuseRecent: Bool = true
    ) async throws -> PrivacyExtractedMedia {
        guard let pageURL = URL(string: url),
              Self.isPrivacyURL(url),
              ["http", "https"].contains(pageURL.scheme?.lowercased() ?? "") else {
            throw YtdlpError.downloadFailed(String(format: LanguageService.s("ytdlp_err_unsupported_url"), "Privacy"))
        }
        let identity = Self.privacyPostIdentity(from: url)
        let effectiveBrowser = Self.effectivePrivacyBrowserCookieSource(
            explicit: browserCookieSource,
            configured: configuredBrowserCookieSource()
        )
        let cookiesDigest: String = {
            guard let rawCookies, !rawCookies.isEmpty else { return "" }
            return SHA256.hash(data: Data(rawCookies.utf8)).map { String(format: "%02x", $0) }.joined()
        }()
        let cacheKey = PrivacySessionCacheKey(
            postKey: identity?.postID.lowercased() ?? pageURL.path.lowercased(),
            route: EgressBoundary.proxyURL ?? "",
            rawCookiesHash: cookiesDigest,
            browserSource: effectiveBrowser ?? ""
        )
        if let recent = recentPrivacyMedia.removeValue(forKey: cacheKey), reuseRecent,
           Date().timeIntervalSince(recent.resolvedAt) < Self.privacyMediaReuseInterval {
            return recent.media
        }
        let requestedAt = Date()
        let session = try await withExclusiveWebKitSession(site: "privacy.com.br") {
            try Task.checkCancellation()
            guard mayOpenSessionWindow(for: "privacy.com.br", requestedAt: requestedAt) else {
                throw YtdlpError.downloadFailed(LanguageService.s("verification_window_closed"))
            }
            return try await loadPrivacyBrowserSession(
                pageURL: pageURL,
                rawCookies: rawCookies,
                effectiveBrowserSource: effectiveBrowser,
                requestedAt: requestedAt
            )
        }

        let fallbackTitle: String = {
            if let creator = identity?.creator, let postID = identity?.postID {
                return "\(creator) - \(String(postID.prefix(8)))"
            }
            if let postID = identity?.postID {
                return "Privacy - \(String(postID.prefix(8)))"
            }
            return "Privacy Video"
        }()

        let title = Self.firstRegexCapture(in: session.pageHTML, regexes: Self.ogTitleRegexes) { raw in
            var value = raw
            if let stripRegex = Self.htmlTagStripRegex {
                value = stripRegex.stringByReplacingMatches(
                    in: value,
                    options: [],
                    range: NSRange(location: 0, length: (value as NSString).length),
                    withTemplate: ""
                )
            }
            value = value.decodingHTMLEntities().trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty || value.lowercased() == "privacy" || value.lowercased() == "privacy.com.br" {
                return nil
            }
            return value
        } ?? fallbackTitle

        let thumbnail = Self.protectedThumbnail(in: session.pageHTML, regexes: Self.ogImageRegexes)

        let media = PrivacyExtractedMedia(
            postID: identity?.postID ?? url,
            creator: identity?.creator ?? "Privacy",
            playlistURL: session.playlistURL,
            pageURL: pageURL.absoluteString,
            frameURL: session.frameURL,
            title: title,
            thumbnailURL: thumbnail,
            headers: session.headers,
            userAgent: session.userAgent
        )
        let now = Date()
        recentPrivacyMedia = recentPrivacyMedia.filter { now.timeIntervalSince($0.value.resolvedAt) < Self.privacyMediaReuseInterval }
        recentPrivacyMedia[cacheKey] = (media, now)
        return media
    }

    // MARK: - Player capture

    /// A site whose video exists only in a third-party player, with the name
    /// shown as the uploader and in error messages.
    struct PlayerCaptureSite: Sendable, Equatable {
        let host: String
        let name: String
        /// Where the stream comes from when it needn't be captured in WebKit.
        enum Source: Sendable, Equatable {
            case player
            /// The page lists the player's files.
            case pageFiles
            /// The page names a video that the platform's playback route resolves.
            case playbackRoute
        }
        var source = Source.player
    }

    /// The capture site for a URL or bare host, matching the host or a subdomain.
    func playerCaptureSite(for urlOrHost: String) -> PlayerCaptureSite? {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return [
            PlayerCaptureSite(host: "gayteam.club", name: "Gayteam"),
            PlayerCaptureSite(host: "fxggxt.com", name: "FXGGXT"),
            // yt-dlp's generic extractor always sends Accept-Encoding: identity. The site
            // caches that variant for days, so its signed video URL has already expired.
            PlayerCaptureSite(host: "gayporno.fm", name: "GayPorno.fm"),
            // The site answers 403 to that same identity request, before any media is found.
            // In WebKit its player gets the 5-minute playlist whose segments need X-Chunk.
            PlayerCaptureSite(host: "justthegays.tv", name: "JustTheGays", source: .playbackRoute),
            PlayerCaptureSite(host: "justthegays.com", name: "JustTheGays", source: .playbackRoute),
            // yt-dlp follows the page's JSON-LD embedUrl, which it doesn't support either.
            PlayerCaptureSite(host: "gaymaletube.name", name: "GayMaleTube", source: .pageFiles),
            PlayerCaptureSite(host: "ice-gay.com", name: "Ice Gay", source: .pageFiles)
        ].first { host == $0.host || host.hasSuffix("." + $0.host) }
    }

    /// A stream a player loaded, and the player page that loaded it. That page's
    /// host is the Referer the stream's CDN expects (DoodStream redirects without it).
    struct CapturedStream: Sendable, Equatable {
        let url: String
        let frameURL: String
    }

    struct BrowserCapture: Sendable {
        let pageHTML: String
        let streams: [CapturedStream]
    }

    /// Page scripts report these, so only plain https URLs pass. Ads are dropped
    /// by name here and, like previews, by duration when the stream is probed.
    /// `filterAds` drops preroll-looking URLs a WebKit player loaded. A page's own player
    /// props skip it: their CDN shards by hash suffix, so a path can contain `/ad/`.
    nonisolated static func capturedStream(url: String, frameURL: String, filterAds: Bool = true) -> CapturedStream? {
        guard url.count < 4096,
              let stream = URL(string: url),
              let frame = URL(string: frameURL),
              stream.scheme?.lowercased() == "https",
              ["http", "https"].contains(frame.scheme?.lowercased() ?? ""),
              stream.host?.isEmpty == false,
              stream.user == nil,
              stream.password == nil,
              // Page text picks these; jobs without the egress proxy must not reach local hosts.
              ExternalDownloadTargetPolicy.isAllowed(stream, resolveDNS: false) else {
            return nil
        }
        let lower = url.lowercased()
        guard !filterAds || !["/vast", "preroll", "/ads/", "/ad/"].contains(where: { lower.contains($0) }) else { return nil } // NOSONAR
        return CapturedStream(url: url, frameURL: frameURL)
    }

    /// The scheme, host and port of `url`, with no path.
    nonisolated static func siteRootURL(of url: URL) -> URL? {
        var root = URLComponents()
        root.scheme = url.scheme
        root.host = url.host
        root.port = url.port
        return root.url
    }

    nonisolated private static let pageFileListRegex = try? NSRegularExpression(pattern: #"&quot;mp4&quot;:\[1,\[(.*?)\]\]\]"#)
    nonisolated private static let pageFileRegex = try? NSRegularExpression(pattern: #"https:(?:(?!&quot;)[^"\s])+?(?:_(\d+))?\.mp4(?:\?(?:(?!&quot;)[^"\s])*)?"#)
    nonisolated private static let pageHLSRegex = try? NSRegularExpression(pattern: #"&quot;urls&quot;:\[0,\{&quot;hls&quot;:\[0,&quot;(https:(?:(?!&quot;)[^"\s])+?)&quot;"#)

    /// The signed MP4 files in the player's props (an Astro island, so HTML-escaped
    /// JSON), largest first. Older uploads have one file with no height suffix.
    /// Sites on the platform that list no files get the HLS URL: its CDN serves
    /// the `_TPL_` template itself as the master playlist.
    nonisolated static func pagePlayerFiles(html: String, pageURL: URL) -> [(height: Int, stream: CapturedStream)] {
        guard let listRegex = pageFileListRegex, let fileRegex = pageFileRegex,
              let list = firstRegexCapture(in: html, regexes: [listRegex], transform: { $0 }) else {
            guard let hlsRegex = pageHLSRegex,
                  let hls = firstRegexCapture(in: html, regexes: [hlsRegex], transform: { $0.decodingHTMLEntities() }),
                  let stream = capturedStream(url: hls, frameURL: pageURL.absoluteString, filterAds: false) else { return [] }
            return [(0, stream)]
        }
        let range = NSRange(list.startIndex..., in: list)
        return fileRegex.matches(in: list, range: range)
            .compactMap { match -> (height: Int, stream: CapturedStream)? in
                guard let urlRange = Range(match.range, in: list) else { return nil }
                let decoded = String(list[urlRange]).decodingHTMLEntities()
                guard let stream = capturedStream(url: decoded, frameURL: pageURL.absoluteString, filterAds: false) else { return nil }
                let height = Range(match.range(at: 1), in: list).flatMap { Int(list[$0]) } ?? 0
                return (height, stream)
            }
            .sorted { $0.height > $1.height }
    }

    nonisolated private static let pageVideoIdRegex = try? NSRegularExpression(pattern: #"video:\{id:"([A-Za-z0-9][A-Za-z0-9_-]{0,199})""#)
    nonisolated private static let videoBlockRegex = try? NSRegularExpression(
        pattern: #"<video\b([^>]*)>(.*?)</video>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    nonisolated private static let selfClosingVideoTagRegex = try? NSRegularExpression(
        pattern: #"<video\b([^>]*)>"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let sourceTagRegex = try? NSRegularExpression(
        pattern: #"<source\b([^>]*)>"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let htmlSrcAttrRegex = try? NSRegularExpression(
        pattern: #"(?:^|\s)src\s*=\s*["']([^"']+)["']"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let htmlTypeAttrRegex = try? NSRegularExpression(
        pattern: #"(?:^|\s)type\s*=\s*["']([^"']+)["']"#,
        options: [.caseInsensitive]
    )

    nonisolated private static func normalizedCandidateStreamURL(_ raw: String, relativeTo baseURL: URL? = nil) -> String {
        var value = raw
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .decodingHTMLEntities()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("//") {
            value = "https:" + value
        }
        if let baseURL, let resolved = URL(string: value, relativeTo: baseURL)?.absoluteURL {
            return resolved.absoluteString
        }
        return value
    }

    /// Direct media streams declared inside HTML `<video>` / `<source>` elements
    /// (for example WordPress Video.js / VideoPack embeds such as `justthegays.com`).
    nonisolated static func directVideoElementStreams(html: String, pageURL: URL) -> [CapturedStream] {
        var results: [CapturedStream] = []
        var seen = Set<String>()

        func considerAttributes(_ attrs: String) {
            let attrRange = NSRange(attrs.startIndex..., in: attrs)
            guard let srcMatch = htmlSrcAttrRegex?.firstMatch(in: attrs, range: attrRange),
                  srcMatch.numberOfRanges > 1,
                  let srcRange = Range(srcMatch.range(at: 1), in: attrs) else {
                return
            }
            let candidate = normalizedCandidateStreamURL(String(attrs[srcRange]), relativeTo: pageURL)
            guard isAllowedResolvedStreamURL(candidate),
                  let url = URL(string: candidate) else {
                return
            }
            let ext = url.pathExtension.lowercased()
            let hasMediaExt = ["mp4", "m3u8", "webm", "mov", "m4v"].contains(ext)
            var hasMediaType = false
            if let typeMatch = htmlTypeAttrRegex?.firstMatch(in: attrs, range: attrRange),
               typeMatch.numberOfRanges > 1,
               let typeRange = Range(typeMatch.range(at: 1), in: attrs) {
                let lowerType = attrs[typeRange].lowercased()
                hasMediaType = lowerType.hasPrefix("video/") || lowerType.contains("mpegurl")
            }
            guard hasMediaExt || hasMediaType,
                  let stream = capturedStream(url: candidate, frameURL: pageURL.absoluteString, filterAds: true),
                  seen.insert(stream.url).inserted else {
                return
            }
            results.append(stream)
        }

        let fullRange = NSRange(html.startIndex..., in: html)
        for match in videoBlockRegex?.matches(in: html, range: fullRange) ?? [] {
            if match.numberOfRanges > 1, let attrsRange = Range(match.range(at: 1), in: html) {
                considerAttributes(String(html[attrsRange]))
            }
            if match.numberOfRanges > 2, let bodyRange = Range(match.range(at: 2), in: html) {
                let body = String(html[bodyRange])
                let bodyRangeNS = NSRange(body.startIndex..., in: body)
                for sourceMatch in sourceTagRegex?.matches(in: body, range: bodyRangeNS) ?? [] {
                    if sourceMatch.numberOfRanges > 1, let srcAttrsRange = Range(sourceMatch.range(at: 1), in: body) {
                        considerAttributes(String(body[srcAttrsRange]))
                    }
                }
            }
        }
        for match in selfClosingVideoTagRegex?.matches(in: html, range: fullRange) ?? [] {
            if match.numberOfRanges > 1, let attrsRange = Range(match.range(at: 1), in: html) {
                considerAttributes(String(html[attrsRange]))
            }
        }

        return results
    }

    /// The id of the page's own video in its SvelteKit data (related videos come first).
    /// Newer scenes use `<digits>-<hash>`, older ones a plain slug; the playback route takes both.
    nonisolated static func pageVideoId(html: String) -> String? {
        guard let regex = pageVideoIdRegex else { return nil }
        return firstRegexCapture(in: html, regexes: [regex], transform: { $0 })
    }

    /// Runs in every frame. In the page it starts lazy (`data-src`) player frames;
    /// in every frame it reports what a player loads: a <video>'s source (DoodStream
    /// plays an MP4 directly) or an HLS playlist fetched by script (StreamWish-style).
    nonisolated static let browserCaptureScript = #"""
    (() => {
        if (window.__siphonCapture) return;
        window.__siphonCapture = true;
        const seen = new Set();
        const report = (url) => {
            if (typeof url !== 'string' || !/^https?:\/\//i.test(url) || seen.has(url)) return;
            seen.add(url);
            try {
                window.webkit.messageHandlers.siphonCapture.postMessage({ url, frame: location.href });
            } catch (_) {}
        };
        try {
            new PerformanceObserver((list) => list.getEntries().forEach((entry) => {
                if (/\.m3u8(?:[?#]|$)/i.test(entry.name)) report(entry.name);
            })).observe({ type: 'resource', buffered: true });
        } catch (_) {}
        setInterval(() => {
            document.querySelectorAll('video, video source').forEach((el) => report(el.currentSrc || el.src));
            if (window !== window.top) return;
            document.querySelectorAll('iframe[data-src]').forEach((frame) => {
                const source = frame.getAttribute('data-src');
                if (!frame.getAttribute('src') && /^https?:\/\//i.test(source)) frame.setAttribute('src', source);
            });
        }, 500);
    })();
    """#

    /// WebKit retains a script message handler; the session removes it when done.
    @MainActor
    final class BrowserCaptureMessageHandler: NSObject, WKScriptMessageHandler {
        private(set) var streams: [CapturedStream] = []

        func userContentController(_ _: WKUserContentController, didReceive message: WKScriptMessage) {
            guard streams.count < 32,
                  let body = message.body as? [String: Any],
                  let url = body["url"] as? String,
                  let frameURL = body["frame"] as? String,
                  let stream = YtdlpService.capturedStream(url: url, frameURL: frameURL),
                  !streams.contains(stream) else {
                return
            }
            streams.append(stream)
        }
    }

    final class BrowserCaptureNavigationDelegate: NSObject, WKNavigationDelegate {
        private let siteHost: String

        init(siteHost: String) {
            self.siteHost = siteHost
        }

        /// The page stays on its site. Frames load what a browser would (players,
        /// Cloudflare's widget, ads); popups are refused.
        nonisolated static func allowsNavigation(to url: URL?, isMainFrame: Bool?, siteHost: String) -> Bool {
            guard let isMainFrame, let scheme = url?.scheme?.lowercased() else { return false }
            guard isMainFrame else { return ["https", "http", "about", "data"].contains(scheme) }
            guard scheme == "https" || scheme == "http", let host = url?.host?.lowercased() else { return false }
            return host == siteHost || host.hasSuffix("." + siteHost)
        }

        func webView(
            _ _: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard Self.allowsNavigation(
                to: navigationAction.request.url,
                isMainFrame: navigationAction.targetFrame?.isMainFrame,
                siteHost: siteHost
            ) else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }

    /// Loads the page in Siphon's WebKit session and collects the streams its
    /// players load. Hidden while the session's clearance is valid. Cloudflare's
    /// check, or players that wait for a click, open the page in a window; Siphon
    /// never completes a check or presses play itself.
    private func captureBrowserStreams(
        pageURL: URL,
        siteHost: String,
        store: WKWebsiteDataStore,
        requestedAt: Date
    ) async throws -> BrowserCapture {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let messageHandler = BrowserCaptureMessageHandler()
        configuration.userContentController.add(messageHandler, name: "siphonCapture")
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.browserCaptureScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        ))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 800), configuration: configuration)
        let navigationDelegate = BrowserCaptureNavigationDelegate(siteHost: siteHost)
        webView.navigationDelegate = navigationDelegate
        webView.load(URLRequest(url: pageURL))

        var window: NSWindow?
        let windowDelegate = BrowserSessionWindowDelegate()
        defer {
            _ = navigationDelegate
            _ = windowDelegate
            configuration.userContentController.removeScriptMessageHandler(forName: "siphonCapture")
            webView.stopLoading()
            webView.navigationDelegate = nil
            window?.contentView = nil
            window?.delegate = nil
            window?.close()
        }

        var deadline = Date().addingTimeInterval(20)
        var firstStreamAt: Date?

        func presentWindow(reason: String) throws {
            guard window == nil else { return }
            guard mayOpenSessionWindow(for: siteHost, requestedAt: requestedAt) else {
                throw YtdlpError.downloadFailed(String(format: LanguageService.s("ytdlp_err_the_window_was_closed_so"), siteHost))
            }
            LoggerService.shared.log("[ProtectedSite] stage=capture-webkit result=\(reason); waiting for the user", level: .info)
            window = presentBrowserSessionWindow(
                webView,
                title: String(format: LanguageService.s("site_play_title"), pageURL.host ?? siteHost),
                delegate: windowDelegate
            )
            deadline = Date().addingTimeInterval(300)
        }

        while true {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 500_000_000)
            try Task.checkCancellation()

            if windowDelegate.didClose {
                recordSessionWindowClosed(for: siteHost)
                throw YtdlpError.downloadFailed(String(format: LanguageService.s("ytdlp_err_the_window_was_closed_before"), siteHost))
            }
            // Players start within a moment of each other; keep the order they started in.
            if !messageHandler.streams.isEmpty {
                let first = firstStreamAt ?? Date()
                firstStreamAt = first
                if Date().timeIntervalSince(first) >= 1.5 { break }
                continue
            }
            if Date() > deadline {
                guard window == nil else {
                    throw YtdlpError.downloadFailed(String(format: LanguageService.s("ytdlp_err_no_video_started_on_within"), siteHost))
                }
                try presentWindow(reason: "no-stream")
                continue
            }
            if let html = await boyfriendTVWebViewDocumentHTML(webView), isBoyfriendTVChallengeHTML(html) {
                try presentWindow(reason: "challenge")
            }
        }
        LoggerService.shared.log("[ProtectedSite] stage=capture-webkit result=streams count=\(messageHandler.streams.count)", level: .debug)
        return BrowserCapture(
            pageHTML: await boyfriendTVWebViewDocumentHTML(webView) ?? "",
            streams: messageHandler.streams
        )
    }

    /// These sites embed third-party players (DoodStream, StreamWish and similar
    /// hosts that rotate domains), often behind Cloudflare; yt-dlp supports neither.
    /// Siphon takes the stream a player loads in its WebKit session and probes it.
    private func resolvePlayerCaptureMediaInfo(
        url: String, site: PlayerCaptureSite, path: String, proxy: String?
    ) async throws -> MediaInfo {
        guard let pageURL = URL(string: url) else {
            throw YtdlpError.downloadFailed(String(format: LanguageService.s("ytdlp_err_unsupported_url"), site.name))
        }
        let capture: BrowserCapture
        var listedFormats: [MediaFormat]?
        if let loader = browserCaptureLoader {
            capture = try await loader(pageURL)
        } else if site.source != .player {
            let html = await fetchProtectedPageHTML(pageURL: pageURL, targetURL: url, rawCookies: nil, fallbackHost: site.host)
            var streams: [CapturedStream] = []
            // A blocked, timed-out or unreadable page is not a removed video.
            var pageFailed = html.isEmpty
            if site.source == .pageFiles {
                let files = Self.pagePlayerFiles(html: html, pageURL: pageURL)
                streams = files.map(\.stream)
                // One format per file, so a pick or resolution ceiling reaches the smaller ones.
                if files.count > 1, files.allSatisfy({ $0.height > 0 }) {
                    listedFormats = Self.protectedSiteFormats(from: files.map { ("\($0.height)p", $0.stream.url, $0.height) })
                }
            } else if let videoId = Self.pageVideoId(html: html),
                      let route = Self.siteRootURL(of: pageURL)?.appending(components: "api", "video", "playback") {
                if let playlist = try await gffPlaybackPlaylist(route: route, videoId: videoId, referer: url),
                   let stream = Self.capturedStream(url: playlist, frameURL: url) {
                    streams = [stream]
                } else {
                    pageFailed = true
                }
            } else {
                // Some domains share a site family name with the playback-route
                // platform while serving WordPress `<video><source>` markup directly.
                streams = Self.directVideoElementStreams(html: html, pageURL: pageURL)
            }
            // URLSession reports a cancel as URLError(.cancelled), which reads as "no playlist".
            try Task.checkCancellation()
            if pageFailed && streams.isEmpty {
                throw YtdlpError.downloadFailed(String(format: LanguageService.s("ytdlp_err_s_page_didn_t_load"), site.name))
            }
            if site.source == .playbackRoute, streams.isEmpty, processRunner is DefaultYtdlpProcessRunner {
                let requestedAt = Date()
                capture = try await withExclusiveWebKitSession(site: site.host) {
                    try await captureBrowserStreams(
                        pageURL: pageURL,
                        siteHost: site.host,
                        store: gayteamWebDataStore,
                        requestedAt: requestedAt
                    )
                }
            } else {
                capture = BrowserCapture(pageHTML: html, streams: streams)
            }
        } else {
            guard processRunner is DefaultYtdlpProcessRunner else { throw YtdlpError.cloudflareBlocked }
            let requestedAt = Date()
            capture = try await withExclusiveWebKitSession(site: site.host) {
                try await captureBrowserStreams(
                    pageURL: pageURL,
                    siteHost: site.host,
                    store: gayteamWebDataStore,
                    requestedAt: requestedAt
                )
            }
        }

        let title = Self.firstRegexCapture(in: capture.pageHTML, regexes: Self.ogTitleRegexes) { raw in
            var value = raw.decodingHTMLEntities().trimmingCharacters(in: .whitespacesAndNewlines)
            if value.lowercased().hasSuffix(" - " + site.host) { value = String(value.dropLast(site.host.count + 3)) }
            return value.isEmpty ? nil : value
        }
        let thumbnail = Self.protectedThumbnail(in: capture.pageHTML, regexes: Self.ogImageRegexes)

        // Direct files first (DoodStream serves the upload itself), in the order the
        // players started. HLS is the fallback: StreamWish-style hosts hide segments
        // behind a fake PNG header on an image CDN, which ffmpeg can't read.
        // ponytail: no segment unwrapping; add it if a site has only such players.
        let isHLS = { (stream: CapturedStream) in URL(string: stream.url)?.pathExtension.lowercased() == "m3u8" }
        // The GayForFans platform streams its scenes as HLS; its direct /media/ files are
        // ad banners, and yt-dlp reports no duration for them, so the check below can't tell.
        let isPlatformAd = { (stream: CapturedStream) in Self.isGFFMediaURL(stream.url) && !isHLS(stream) }
        let candidates = capture.streams.filter { !isPlatformAd($0) }
        var rejectedURLs = Set<String>()
        for stream in candidates.filter({ !isHLS($0) }) + candidates.filter(isHLS) {
            var args = [path, "--ignore-config", "--dump-json", "--no-playlist", "--no-warnings"]
            // The CDN of the GayForFans platform answers 403 to impersonated requests, so
            // its probe is built for the stream, not for the page that embeds it.
            appendSiteSpecificArgs(for: Self.isGFFMediaURL(stream.url) ? stream.url : stream.frameURL, to: &args)
            if let proxy, !proxy.isEmpty {
                args.append(contentsOf: ["--proxy", proxy])
            }
            args.append(contentsOf: ["--", stream.url])
            let parsed: MediaInfo?
            do {
                parsed = try await runCommand(args).data(using: .utf8).flatMap {
                    try? JSONDecoder().decode(MediaInfo.self, from: $0)
                }
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                parsed = nil
            }
            // An ad or a preview: the scene itself runs for many minutes.
            guard let parsed, (parsed.duration ?? .infinity) >= 60 else {
                rejectedURLs.insert(stream.url)
                LoggerService.shared.log("[ProtectedSite] stage=stream-probe result=rejected", level: .debug)
                continue
            }
            let validListedFormats = listedFormats?.filter { format in
                guard let manifestUrl = format.manifestUrl else { return true }
                return !rejectedURLs.contains(manifestUrl)
            }
            let resolvedFormats = (validListedFormats?.isEmpty == false) ? validListedFormats : parsed.formats
            var info = MediaInfo(
                id: url,
                title: title ?? parsed.title,
                thumbnail: thumbnail ?? parsed.thumbnail,
                duration: parsed.duration,
                uploader: site.name,
                formats: resolvedFormats,
                webpageUrl: stream.frameURL,
                originalUrl: stream.url,
                formatProtocol: stream.url.contains(".m3u8") ? "m3u8_native" : "https",
                manifestUrl: stream.url
            )
            info.fetchedAt = Date()
            return info
        }
        throw YtdlpError.downloadFailed(capture.streams.isEmpty
            ? String(format: LanguageService.s("ytdlp_err_s_players_didn_t_load"), site.name)
            : String(format: LanguageService.s("ytdlp_err_none_of_the_videos_s"), site.name))
    }

    private func isGayPornTubeURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "gayporntube.com" || host.hasSuffix(".gayporntube.com")
    }

    private func usesBrowserTransport(_ url: String) -> Bool {
        isBoyfriendTVURL(url) || isGayPornTubeURL(url) || isRecuURL(url)
    }

    // Let curl-impersonate supply a consistent TLS fingerprint and HTTP headers.
    // Hard-coded Chrome headers mixed with Safari/Firefox cookies are contradictory.
    private func refreshBrowserTransportIdentity(for url: String, args: inout [String]) {
        guard usesBrowserTransport(url), !isRecuURL(url) else { return }
        let optionEnd = args.firstIndex(of: "--") ?? args.count
        let options = Array(args[..<optionEnd])
        let suffix = Array(args[optionEnd...])
        let browser = options.firstIndex(of: "--cookies-from-browser").flatMap {
            $0 + 1 < options.count ? options[$0 + 1] : nil
        }
        let target: String
        switch browser {
        case "safari": target = "safari:macos"
        case "firefox": target = "firefox:macos"
        default: target = "chrome:macos"
        }
        var clean: [String] = []
        var index = 0
        while index < options.count {
            let arg = options[index]
            if index + 1 < options.count {
                let value = options[index + 1]
                if arg == "--user-agent" ||
                    (arg == "--add-header" && (value.lowercased().hasPrefix("sec-ch-ua") || value.lowercased().hasPrefix("user-agent:"))) {
                    index += 2
                    continue
                }
                if arg == "--extractor-args" && value.hasPrefix("generic:impersonate") {
                    index += 2
                    continue
                }
            }
            clean.append(arg)
            index += 1
        }
        clean.append(contentsOf: ["--extractor-args", "generic:impersonate=\(target)"])
        args = clean + suffix
    }

    private func isBoyfriendTVURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "boyfriend.tv" || host.hasSuffix(".boyfriend.tv") ||
               host == "boyfriendtv.com" || host.hasSuffix(".boyfriendtv.com") ||
               host == "bftv.tv" || host.hasSuffix(".bftv.tv")
    }

    nonisolated static func boyfriendTVAlternateURL(for urlString: String) -> String? {
        guard var components = URLComponents(string: urlString),
              let host = components.host?.lowercased() else {
            return nil
        }

        if host == "boyfriendtv.com" || host.hasSuffix(".boyfriendtv.com") {
            components.host = "www.boyfriend.tv"
        } else if host == "boyfriend.tv" || host.hasSuffix(".boyfriend.tv") {
            components.host = "www.boyfriendtv.com"
        } else {
            return nil
        }
        components.scheme = "https"
        return components.url?.absoluteString
    }

    nonisolated static func boyfriendTVCookieScope(for urlString: String) -> String? {
        let host = (URL(string: urlString)?.host ?? urlString).lowercased()
        if host == "boyfriend.tv" || host.hasSuffix(".boyfriend.tv") {
            return "boyfriend.tv"
        }
        if host == "boyfriendtv.com" || host.hasSuffix(".boyfriendtv.com") {
            return "boyfriendtv.com"
        }
        return nil
    }

    nonisolated static func shouldForwardBoyfriendTVRawCookies(
        from sourceURL: String,
        to destinationURL: String
    ) -> Bool {
        guard let sourceScope = boyfriendTVCookieScope(for: sourceURL),
              let destinationScope = boyfriendTVCookieScope(for: destinationURL) else {
            return false
        }
        return sourceScope == destinationScope
    }

    nonisolated static func boyfriendTVThumbnailReferer(for urlString: String) -> String? {
        switch boyfriendTVCookieScope(for: urlString) {
        case "boyfriend.tv":
            return "https://www.boyfriend.tv/"
        case "boyfriendtv.com":
            return "https://www.boyfriendtv.com/"
        default:
            return nil
        }
    }

    struct BoyfriendTVExtractedMedia {
        let streamURL: String
        let embedURL: String
        let title: String
        let thumbnailURL: String?
    }

    /// Markers of Cloudflare's challenge page itself. Not `/cdn-cgi/challenge-platform/`:
    /// Cloudflare also injects that bot-detection script into the real, playable page.
    private func isBoyfriendTVChallengeHTML(_ html: String) -> Bool {
        let lower = html.lowercased()
        return lower.contains("cf-chl-") ||
               lower.contains("_cf_chl_opt") ||
               lower.contains("challenge-error-text") ||
               lower.contains("<title>just a moment") ||
               lower.contains("cf-turnstile")
    }

    /// The members-only notice. Its element class is the same in every language; the
    /// link text is not ("Login", "Ingrese", ...).
    private func isBoyfriendTVLoginHTML(_ html: String) -> Bool {
        let lower = html.lowercased()
        return (lower.contains("to watch this video please") && lower.contains("login")) ||
               lower.range(of: #"class\s*=\s*["'][^"']*\bloginprotected\b"#, options: .regularExpression) != nil ||
               lower.contains("user has been banned")
    }

    nonisolated static func boyfriendTVCookies(from cookieHeader: String, for url: URL) -> [HTTPCookie] {
        guard boyfriendTVCookieScope(for: url.absoluteString) != nil else { return [] }
        return httpCookies(from: cookieHeader, for: url)
    }

    private func seedBoyfriendTVWebKitCookies(_ rawCookies: String?, for url: URL) async {
        guard let rawCookies, !rawCookies.isEmpty else { return }
        let cookies = Self.boyfriendTVCookies(from: rawCookies, for: url)
        guard !cookies.isEmpty else { return }

        await setWebKitCookies(cookies, in: boyfriendTVWebDataStore.httpCookieStore)
        LoggerService.shared.log(
            "[BoyfriendTV] stage=webkit-session cookies-seeded=\(cookies.count)",
            level: .debug
        )
    }

    /// The user's BoyfriendTV cookies from Safari. A sign-in made there with "Remember
    /// me" ticked is a persistent cookie Siphon can carry over, so no window is needed.
    /// Cloudflare's cookies stay out: they are bound to Safari's fingerprint, and
    /// WebKit gets its own.
    nonisolated static func boyfriendTVSessionCookies(from cookies: [HTTPCookie]) -> [HTTPCookie] {
        cookies.filter { cookie in
            let name = cookie.name.lowercased()
            let host = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return boyfriendTVCookieScope(for: host) != nil &&
                !name.hasPrefix("cf_") && !name.hasPrefix("__cf") && name != "_cfuvid"
        }
    }

    private func savedSafariSessionCookies() async -> [HTTPCookie] {
        let provider = safariCookiesProvider
        return await Task.detached {
            Self.boyfriendTVSessionCookies(from: provider())
        }.value
    }

    /// Safari's cookies that WebKit doesn't already hold under the same name on the
    /// same domain, so a stale Safari cookie can't replace a newer sign-in made in
    /// Siphon's window. The site's two domains keep separate sign-ins.
    nonisolated static func boyfriendTVCookiesToSeed(_ cookies: [HTTPCookie], existing: [HTTPCookie]) -> [HTTPCookie] {
        func key(_ cookie: HTTPCookie) -> String {
            "\(boyfriendTVCookieScope(for: cookie.domain) ?? cookie.domain)\n\(cookie.name)"
        }
        let existingKeys = Set(existing.map(key))
        return cookies.filter { !existingKeys.contains(key($0)) }
    }

    /// The site's own login page (the notice's Login link), returning to `pageURL` after sign-in.
    nonisolated static func boyfriendTVLoginURL(returningTo pageURL: URL) -> URL? {
        guard let login = siteRootURL(of: pageURL)?.appending(component: "login", directoryHint: .isDirectory),
              var components = URLComponents(url: login, resolvingAgainstBaseURL: false) else { return nil }
        // queryItems would leave `&` and `=` in the value unescaped.
        guard let returnTo = pageURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        components.percentEncodedQuery = "fw=\(returnTo)"
        return components.url
    }

    /// First path segment after any two-letter language prefix; nil on the home page.
    nonisolated static func boyfriendTVSection(ofPath path: String) -> String? {
        let segments = path.split(separator: "/")
        return (segments.first?.count == 2 ? segments.dropFirst() : segments[...]).first.map(String.init)
    }

    /// The numeric ID in a video page's path, which outlives language prefixes and slugs.
    nonisolated static func boyfriendTVVideoID(inPath path: String) -> String? {
        path.split(separator: "/").first { $0.allSatisfy(\.isNumber) }.map(String.init)
    }

    private func seedBoyfriendTVSafariSession() async {
        let store = boyfriendTVWebDataStore.httpCookieStore
        let cookies = Self.boyfriendTVCookiesToSeed(await savedSafariSessionCookies(), existing: await store.allCookies())
        guard !Task.isCancelled, !cookies.isEmpty else { return }
        for cookie in cookies {
            guard !Task.isCancelled else { return }
            await withCheckedContinuation { continuation in
                store.setCookie(cookie) {
                    continuation.resume()
                }
            }
        }
        LoggerService.shared.log("[BoyfriendTV] stage=webkit-session safari-cookies=\(cookies.count)", level: .debug)
    }

    /// WebKit gives a page script no deadline, and a page busy in its own
    /// script never answers. Waiting on one held the job, its site's WebKit
    /// session and the window; this gives up after `timeout` or on Stop.
    static let pageScriptTimeout: TimeInterval = 5

    func pageScriptResult<T: Sendable>(
        timeout: TimeInterval = YtdlpService.pageScriptTimeout,
        _ start: (@escaping @Sendable (T?) -> Void) -> Void
    ) async -> T? {
        let once = ResumeOnce<T?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                once.attach(continuation)
                start { once.resume($0) }
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { once.resume(nil) }
            }
        } onCancel: {
            once.resume(nil)
        }
    }

    private func boyfriendTVWebViewDocumentHTML(_ webView: WKWebView) async -> String? {
        await pageScriptResult { finish in
            webView.evaluateJavaScript("document.documentElement.outerHTML") { value, error in
                finish(error == nil ? value as? String : nil)
            }
        }
    }

    private func boyfriendTVWebViewRuntimeMediaURL(_ webView: WKWebView) async -> String? {
        let script = """
        (() => {
            const values = [];
            const seenValues = new Set();
            const push = (value) => {
                if (typeof value !== 'string' || value.length === 0 || seenValues.has(value)) return;
                seenValues.add(value);
                values.push(value);
            };

            document.querySelectorAll('video').forEach((video) => {
                push(video.currentSrc);
                push(video.src);
            });
            document.querySelectorAll('source').forEach((source) => {
                push(source.src);
                push(source.getAttribute('src'));
            });

            try {
                performance.getEntriesByType('resource').forEach((entry) => push(entry.name));
            } catch (_) {}

            const walk = (value, depth, visited) => {
                if (depth > 4 || value == null) return;
                if (typeof value === 'string') {
                    push(value);
                    return;
                }
                if (typeof value !== 'object' || visited.has(value)) return;
                visited.add(value);
                let keys = [];
                try { keys = Object.keys(value).slice(0, 128); } catch (_) { return; }
                for (const key of keys) {
                    try { walk(value[key], depth + 1, visited); } catch (_) {}
                    if (values.length >= 512) return;
                }
            };

            for (const key of ['playerConfig', 'videoPlayerData', 'sources', 'hlsAuto', 'hls']) {
                try { walk(window[key], 0, new Set()); } catch (_) {}
            }

            return values.slice(0, 512);
        })();
        """

        let values: [String]? = await pageScriptResult { finish in
            webView.evaluateJavaScript(script) { value, error in
                finish(error == nil ? value as? [String] : nil)
            }
        }

        for value in values ?? [] {
            if let validated = validatedBoyfriendTVStreamURL(value) {
                return validated
            }
        }
        return nil
    }

    private func boyfriendTVHTML(_ html: String, appendingRuntimeStream streamURL: String?) -> String {
        guard let streamURL,
              let validated = validatedBoyfriendTVStreamURL(streamURL),
              let data = try? JSONSerialization.data(withJSONObject: ["hlsAuto": validated]),
              let json = String(data: data, encoding: .utf8) else {
            return html
        }
        return html + "\n<script type=\"application/json\" data-siphon-runtime-media>\(json)</script>"
    }

    final class BoyfriendTVNavigationDelegate: NSObject, WKNavigationDelegate {
        /// The page may only navigate within BoyfriendTV (both domains). Frames may
        /// also load Cloudflare's challenge widget, which the challenge cannot
        /// complete without, the reCAPTCHA widget the sign-in form requires, and
        /// script-built `about:` frames, which fetch nothing.
        /// Popups and every other target are refused.
        nonisolated static func allowsNavigation(to url: URL?, isMainFrame: Bool?) -> Bool {
            guard let isMainFrame, let scheme = url?.scheme?.lowercased() else { return false }
            if !isMainFrame && scheme == "about" { return true }
            guard scheme == "https" || scheme == "http", let host = url?.host?.lowercased() else {
                return false
            }
            let isBoyfriendTV = ["boyfriend.tv", "boyfriendtv.com"].contains { host == $0 || host.hasSuffix("." + $0) }
            if isBoyfriendTV { return true }
            guard !isMainFrame, scheme == "https" else { return false }
            let isReCAPTCHA = ["www.google.com", "www.recaptcha.net"].contains(host) &&
                url?.pathComponents.dropFirst().first == "recaptcha"
            return isReCAPTCHA || host == "challenges.cloudflare.com"
        }

        func webView(
            _ _: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard Self.allowsNavigation(
                to: navigationAction.request.url,
                isMainFrame: navigationAction.targetFrame?.isMainFrame
            ) else {
                // Host and frame only: paths and queries can carry tokens.
                let url = navigationAction.request.url
                let frame = navigationAction.targetFrame.map { $0.isMainFrame ? "main" : "sub" } ?? "popup"
                LoggerService.shared.log(
                    "[ProtectedSite] stage=webkit-navigation refused frame=\(frame) scheme=\(url?.scheme ?? "none") host=\(url?.host ?? "none")",
                    level: .debug
                )
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }

    /// Executes BoyfriendTV's JavaScript challenge in a real browser engine.
    /// The website data store is non-persistent but shared across main/embed loads so
    /// short-lived Cloudflare clearance cookies can be reused during one app session.
    private func loadBoyfriendTVRenderedPage(_ url: URL, stage: String, rawCookies: String? = nil, browserSource: String?) async throws -> String? {
        guard (url.scheme == "https" || url.scheme == "http"),
              url.user == nil,
              url.password == nil,
              isBoyfriendTVURL(url.absoluteString) else {
            return nil
        }

        if let loader = boyfriendTVRenderedPageLoader {
            guard let rendered = try await loader(url) else { return nil }
            let runtimeStream = try await boyfriendTVRenderedStreamLoader?(url)
            let resolved = boyfriendTVHTML(rendered, appendingRuntimeStream: runtimeStream)
            let result: String
            if extractStreamURLFromHTML(resolved) != nil {
                result = "stream-found"
            } else if isBoyfriendTVChallengeHTML(resolved) {
                result = "challenge-page"
            } else if hasBoyfriendTVMediaData(resolved) {
                result = "player-found"
            } else {
                result = "page-ready"
            }
            LoggerService.shared.log("[ProtectedSite] stage=\(stage) result=\(result)", level: .debug)
            return resolved
        }

        guard processRunner is DefaultYtdlpProcessRunner else {
            return nil
        }
        let requestedAt = Date()
        return try await withExclusiveWebKitSession(site: "boyfriendtv") {
            try await renderBoyfriendTVPage(url, stage: stage, rawCookies: rawCookies, browserSource: browserSource, requestedAt: requestedAt)
        }
    }

    private func renderBoyfriendTVPage(_ url: URL, stage: String, rawCookies: String?, browserSource: String?, requestedAt: Date) async throws -> String? {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = boyfriendTVWebDataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        await seedBoyfriendTVWebKitCookies(rawCookies, for: url)
        // The download's own login source (e.g. the Safari extension), not only the global setting.
        if browserSource == "safari" {
            await seedBoyfriendTVSafariSession()
        }

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 760), configuration: configuration)
        let navigationDelegate = BoyfriendTVNavigationDelegate()
        webView.navigationDelegate = navigationDelegate
        // Keep WKWebView's native user-agent. Pretending to be Safari while running
        // inside WKWebView creates a contradictory JS/browser fingerprint and can
        // cause managed Cloudflare challenges to loop forever.
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        webView.load(request)
        var window: NSWindow?
        let windowDelegate = BrowserSessionWindowDelegate()
        defer {
            _ = navigationDelegate
            _ = windowDelegate
            webView.stopLoading()
            webView.navigationDelegate = nil
            window?.contentView = nil
            window?.delegate = nil
            window?.close()
        }

        var lastHTML: String?
        var settledPolls = 0
        // Hidden while no check is shown (the session's clearance is valid). A check
        // opens the page in a window: Cloudflare's managed challenge completes only in
        // a visible page, and any interactive step is the user's. Siphon never completes it.
        var deadline = Date().addingTimeInterval(20)
        var awaitingSignIn = false
        var reloadedFromHome = false
        var lastSignInPage = ""

        // False when the user closed a BoyfriendTV window after this job asked.
        func presentWindow(titleKey: String, result: String) -> Bool {
            let title = String(format: LanguageService.s(titleKey), url.host ?? "")
            if let window {
                if window.title != title { window.title = title }
                return true
            }
            guard mayOpenSessionWindow(for: "boyfriendtv", requestedAt: requestedAt) else { return false }
            LoggerService.shared.log("[ProtectedSite] stage=\(stage) result=\(result); waiting for the user", level: .info)
            window = presentBrowserSessionWindow(webView, title: title, delegate: windowDelegate)
            deadline = Date().addingTimeInterval(300)
            return true
        }

        while Date() < deadline, !windowDelegate.didClose {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 500_000_000)
            try Task.checkCancellation()

            guard let rendered = await boyfriendTVWebViewDocumentHTML(webView),
                  !rendered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }

            let runtimeStream = await boyfriendTVWebViewRuntimeMediaURL(webView)
            let resolved = boyfriendTVHTML(rendered, appendingRuntimeStream: runtimeStream)
            lastHTML = resolved

            if extractStreamURLFromHTML(resolved) != nil {
                // The sign-in window stays navigable; only the requested video may finish the job.
                // While a load is in flight, the URL and the document can belong to different pages.
                if awaitingSignIn {
                    guard !webView.isLoading else { continue }
                    if let videoID = Self.boyfriendTVVideoID(inPath: url.path),
                       Self.boyfriendTVVideoID(inPath: webView.url?.path ?? "") != videoID {
                        webView.load(request)
                        continue
                    }
                }
                LoggerService.shared.log("[ProtectedSite] stage=\(stage) result=stream-found", level: .debug)
                return resolved
            }

            if isBoyfriendTVChallengeHTML(resolved) {
                settledPolls = 0
                guard presentWindow(titleKey: "site_verification_title", result: "challenge") else { return resolved }
                continue
            }

            // Members-only, and this session isn't signed in. The sign-in is the user's, in
            // this window; the stream appearing after it closes the window.
            if isBoyfriendTVLoginHTML(resolved) {
                guard !webView.isLoading else { continue }
                if !awaitingSignIn {
                    LoggerService.shared.log("[ProtectedSite] stage=\(stage) result=login-page", level: .debug)
                }
                if resolved.lowercased().contains("user has been banned") { return resolved }
                settledPolls = 0
                guard presentWindow(titleKey: "site_sign_in_title", result: "login-page") else { return resolved }
                if !awaitingSignIn {
                    awaitingSignIn = true
                    deadline = Date().addingTimeInterval(300)
                    // The notice's Login link loads /login/ by XHR. Cloudflare checks that path but not
                    // video pages, so the XHR fails and the site shows a fake "500". As a page, the
                    // check runs in this window; after sign-in the site follows `fw` back to the video.
                    if let loginURL = Self.boyfriendTVLoginURL(returningTo: url) {
                        webView.load(URLRequest(url: loginURL))
                    }
                }
                reloadedFromHome = false
                continue
            }

            // Sign-in form and account pages stay open for the user. Only a landing on the
            // home page, where a finished sign-in may end up, returns to the video.
            if awaitingSignIn {
                settledPolls = 0
                _ = presentWindow(titleKey: "site_sign_in_title", result: "login-page") // undo the check's title
                guard let path = webView.url?.path else { continue }
                let section = Self.boyfriendTVSection(ofPath: path)
                if lastSignInPage != section ?? "home" {
                    // First segment only: deeper parts of account URLs can carry tokens.
                    lastSignInPage = section ?? "home"
                    LoggerService.shared.log("[ProtectedSite] stage=\(stage) sign-in page=\(lastSignInPage)", level: .debug)
                }
                if section == nil, !webView.isLoading, !reloadedFromHome {
                    reloadedFromHome = true
                    webView.load(request)
                }
                continue
            }

            if !webView.isLoading {
                settledPolls += 1
                if settledPolls >= 3 {
                    let result = hasBoyfriendTVMediaData(resolved) ? "player-ready" : "page-ready"
                    LoggerService.shared.log("[ProtectedSite] stage=\(stage) result=\(result)", level: .debug)
                    return resolved
                }
            }
        }

        let finalResult: String
        if windowDelegate.didClose {
            finalResult = "window-closed"
            recordSessionWindowClosed(for: "boyfriendtv")
        } else if let lastHTML {
            finalResult = isBoyfriendTVChallengeHTML(lastHTML) ? "challenge-timeout" : "page-timeout"
        } else {
            finalResult = "no-html"
        }
        LoggerService.shared.log("[ProtectedSite] stage=\(stage) result=\(finalResult)", level: .debug)
        // The last page may be the sign-in form, which the caller can't tell from a video page.
        if awaitingSignIn { throw YtdlpError.protectedSiteLoginRequired }
        return lastHTML
    }

    private func resolveBoyfriendTVMediaInfo(
        url: String,
        rawCookies: String? = nil,
        rawUserAgent: String? = nil,
        browserCookieSource: String? = nil
    ) async throws -> BoyfriendTVExtractedMedia? {
        let targetUrl = normalizeURLForYtdlp(url)
        guard let pageURL = URL(string: targetUrl) else { return nil }
        let effectiveBrowserSource =
            Self.validatedBrowserCookieSource(browserCookieSource) ?? configuredBrowserCookieSource()

        var pageCandidates: [URL] = [pageURL]
        if let alternateString = Self.boyfriendTVAlternateURL(for: targetUrl),
           let alternateURL = URL(string: alternateString),
           alternateURL != pageURL {
            pageCandidates.append(alternateURL)
        }
        var resolvedPageURL = pageURL
        var html = ""
        var safariCookieAccessDenied = deniedCookieSources.contains("safari")
        var sawChallenge = false
        var sawLoginPage = false
        var sawForbidden = false
        // A dump that never exits hides what the site answered, so WebKit gets its turn.
        var sawPageDumpStall = false
        // Unlike sawPageDumpStall, never cleared: a stalled transport stalls every later dump too.
        var pageDumpTransportStalled = false
        var sawUnauthorized = false
        var webKitChallengeTimedOut = false

        // Keep diagnostics categorical: page dumps and signed URLs contain secrets.
        func inspectPage(_ output: String, stage: String) -> String {
            let decoded = output.split(whereSeparator: \.isNewline).compactMap { line -> String? in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard let data = Data(base64Encoded: trimmed),
                      let text = String(data: data, encoding: .utf8) else { return nil }
                return text
            }.joined(separator: "\n")
            let hasStream = extractStreamURLFromHTML(decoded) != nil
            let challenge = !hasStream && isBoyfriendTVChallengeHTML(decoded)
            let login = !hasStream && isBoyfriendTVLoginHTML(decoded)
            sawChallenge = sawChallenge || challenge
            sawLoginPage = sawLoginPage || login
            let result: String
            if hasStream {
                result = "stream-found"
            } else if challenge {
                result = "challenge-page"
            } else if login {
                result = "login-page"
            } else if decoded.isEmpty {
                result = "no-html"
            } else {
                result = "no-stream"
            }
            LoggerService.shared.log("[ProtectedSite] stage=\(stage) result=\(result)", level: .debug)
            return decoded
        }

        func dumpPage(_ args: [String], stage: String) async throws -> String {
            if pageDumpTransportStalled {
                sawPageDumpStall = true
                return ""
            }
            var didRetry = false
            while true {
                try Task.checkCancellation()
                let output: String
                var commandFailed = false
                do {
                    // A page dump takes seconds; a stalled one must leave time for the later stages.
                    output = try await runMetadataCommand(args, timeout: min(45, metadataCommandTimeout))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    // A stalled transport is one stage's miss, not the job's: HTTP and WebKit still follow.
                    if case YtdlpError.downloadFailed(let message) = error, message == LanguageService.s("metadata_timed_out") {
                        LoggerService.shared.log("[ProtectedSite] stage=\(stage) result=timeout", level: .debug)
                        sawPageDumpStall = true
                        // A cookie run can hang on an unanswered Keychain prompt with the network fine.
                        if let index = args.firstIndex(of: "--cookies-from-browser"), index + 1 < args.count {
                            recordCookieDenial(browser: args[index + 1], url: args.last ?? targetUrl, errorOutput: message)
                        } else {
                            pageDumpTransportStalled = true
                        }
                        return ""
                    }
                    guard case YtdlpError.commandFailed(let failure) = error else {
                        LoggerService.shared.log("[ProtectedSite] stage=\(stage) result=process-failure", level: .debug)
                        throw error
                    }
                    output = failure
                    commandFailed = true
                }
                try Task.checkCancellation()
                // Classify only diagnostic lines, never URLs or base64 page content.
                let diagnostic = output.split(whereSeparator: \.isNewline)
                    .filter { $0.hasPrefix("ERROR:") || $0.hasPrefix("WARNING:") }
                    .joined(separator: "\n")
                    .replacingOccurrences(of: #"https?://\S+"#, with: "[URL]", options: .regularExpression)
                let lower = diagnostic.lowercased()
                let challenge = lower.contains("cloudflare") || lower.contains("captcha") || lower.contains("challenge") || lower.contains("turnstile")
                sawChallenge = sawChallenge || challenge
                sawForbidden = sawForbidden || lower.contains("403") || lower.contains("forbidden")
                sawUnauthorized = sawUnauthorized || lower.contains("http error 401")
                if args.contains("safari"), isSafariPermissionError(output) {
                    safariCookieAccessDenied = true
                    recordCookieDenial(browser: "safari", url: args.last ?? targetUrl, errorOutput: output)
                } else if commandFailed, isCookieFailureError(output),
                          let index = args.firstIndex(of: "--cookies-from-browser"), index + 1 < args.count {
                    // Like runCommand: the loops below skip this browser for the host from now on.
                    recordCookieDenial(browser: args[index + 1], url: args.last ?? targetUrl, errorOutput: output)
                }
                let html = inspectPage(output, stage: stage)
                let transient = isTransientServerError(lower) || lower.contains("timed out")
                let classification: String
                if challenge {
                    classification = "challenge"
                } else if transient {
                    classification = "transient"
                } else if lower.contains("401") {
                    classification = "http-401"
                } else if lower.contains("403") {
                    classification = "http-403"
                } else if lower.contains("unsupported url") {
                    classification = "unsupported-url"
                } else if diagnostic.isEmpty {
                    classification = "none"
                } else {
                    classification = "other"
                }
                LoggerService.shared.log("[ProtectedSite] stage=\(stage) yt-dlp=\(classification)", level: .debug)
                let challengePage = isBoyfriendTVChallengeHTML(html)
                if !didRetry && (challenge || challengePage || transient) && !hasBoyfriendTVMediaData(html) {
                    didRetry = true
                    LoggerService.shared.log("[ProtectedSite] Retrying transient page resolution once", level: .info)
                    continue
                }
                return html
            }
        }

        func fetchPage(_ request: URLRequest, stage: String) async throws -> String? {
            try Task.checkCancellation()
            do {
                let (data, response) = try await EgressBoundary.session.boundedData(for: request)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else { return nil }
                sawForbidden = sawForbidden || http.statusCode == 403
                sawUnauthorized = sawUnauthorized || http.statusCode == 401
                LoggerService.shared.log("[ProtectedSite] stage=\(stage) http=\(http.statusCode)", level: .debug)
                let page = inspectPage(data.base64EncodedString(), stage: stage)
                return http.statusCode == 200 ? page : nil
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                LoggerService.shared.log("[ProtectedSite] stage=\(stage) result=transport-failure", level: .debug)
                return nil
            }
        }

        let ytdlpBinary = resolvedYtdlpBinary

        // Try raw session cookies if provided (e.g. from browser extension)
        if let raw = rawCookies, !raw.isEmpty, let ytdlp = ytdlpBinary,
           let tempFile = createTempCookiesFileFromHeader(url: targetUrl, cookieHeader: raw) {
            defer { try? FileManager.default.removeItem(at: tempFile) }
            var rawArgs = [ytdlp.path, "--ignore-config", "--dump-pages", "--skip-download", "--no-playlist", "--cookies", tempFile.path]
            appendSiteSpecificArgs(for: targetUrl, to: &rawArgs)
            rawArgs.append("--")
            rawArgs.append(targetUrl)

            let rawHtml = try await dumpPage(rawArgs, stage: "main-session")
            if hasBoyfriendTVMediaData(rawHtml) { html = rawHtml }
        }

        // The user's own sign-in from Safari ("Remember me" makes it a saved cookie),
        // without Safari's Cloudflare cookies: those are bound to Safari's fingerprint,
        // and with them Cloudflare refuses yt-dlp (403). Without them this is the
        // anonymous request, plus the user's session.
        var safariSessionSignedOut = false
        if html.isEmpty, rawCookies?.isEmpty != false, effectiveBrowserSource == "safari",
           let ytdlp = ytdlpBinary, let scope = Self.boyfriendTVCookieScope(for: targetUrl) {
            let cookies = await savedSafariSessionCookies()
            try Task.checkCancellation()
            let header = cookies.filter { Self.boyfriendTVCookieScope(for: $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))) == scope }
                .map { "\($0.name)=\($0.value)" }
                .joined(separator: "; ")
            if !header.isEmpty, let tempFile = createTempCookiesFileFromHeader(url: targetUrl, cookieHeader: header) {
                defer { try? FileManager.default.removeItem(at: tempFile) }
                var args = [ytdlp.path, "--ignore-config", "--dump-pages", "--skip-download", "--no-playlist", "--cookies", tempFile.path]
                appendSiteSpecificArgs(for: targetUrl, rawUserAgent: rawUserAgent, to: &args)
                args.append(contentsOf: ["--", targetUrl])
                let page = try await dumpPage(args, stage: "main-safari-session")
                if hasBoyfriendTVMediaData(page) {
                    html = page
                } else {
                    // Safari isn't signed in, so its cookies via yt-dlp can't do better.
                    safariSessionSignedOut = sawLoginPage
                }
            }
        }

        // Only the selected browser: every other installed Chromium browser costs a
        // Keychain prompt, and Cloudflare treats each profile as a new client.
        let browsersToTry: [String?] = (effectiveBrowserSource.map { [$0] } ?? []) + [nil]

        if html.isEmpty, !safariSessionSignedOut, let ytdlp = ytdlpBinary {
            for candidatePage in pageCandidates {
                let candidateURL = candidatePage.absoluteString
                let isAlternate = candidateURL != targetUrl
                for browser in browsersToTry {
                    if let browserName = browser, isCookieDenied(browser: browserName, url: candidateURL) { continue }
                    var args = [ytdlp.path, "--ignore-config", "--dump-pages", "--skip-download", "--no-playlist"]
                    if let browserName = browser {
                        args.append(contentsOf: ["--cookies-from-browser", Self.cookiesFromBrowserArgument(for: browserName)])
                    }
                    appendSiteSpecificArgs(
                        for: candidateURL,
                        rawUserAgent: rawUserAgent,
                        to: &args
                    )
                    if rawUserAgent?.isEmpty != false, browser != nil {
                        refreshBrowserTransportIdentity(for: candidateURL, args: &args)
                    }
                    args.append("--")
                    args.append(candidateURL)

                    let stage = isAlternate ? "main-browser-alt" : "main-browser"
                    let browserHtml = try await dumpPage(args, stage: stage)
                    if hasBoyfriendTVMediaData(browserHtml) {
                        html = browserHtml
                        resolvedPageURL = candidatePage
                        break
                    }
                }
                // A login page means a members-only video that no browser session
                // here can play. The mirror and plain HTTP can't sign in either, so
                // go straight to Siphon's own (signed-in) WebKit session.
                if !html.isEmpty || sawLoginPage { break }
            }
        }

        // URLSession is a final transport fallback. Raw extension cookies are only
        // forwarded within the same BoyfriendTV cookie scope.
        if html.isEmpty && !sawLoginPage && (processRunner is DefaultYtdlpProcessRunner) {
            for candidatePage in pageCandidates {
                var request = URLRequest(url: candidatePage)
                request.timeoutInterval = 10.0
                let effectiveUA: String = {
                    let trimmed = rawUserAgent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !trimmed.isEmpty { return trimmed }
                    return effectiveBrowserSource == "safari"
                        ? Self.safariUserAgent
                        : "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
                }()
                request.setValue(effectiveUA, forHTTPHeaderField: "User-Agent")
                let pageBaseDomain = candidatePage.host?.lowercased().contains("boyfriendtv.com") == true
                    ? "https://www.boyfriendtv.com"
                    : "https://www.boyfriend.tv"
                request.setValue(pageBaseDomain + "/", forHTTPHeaderField: "Referer")
                request.setValue(pageBaseDomain, forHTTPHeaderField: "Origin")
                if let raw = rawCookies, !raw.isEmpty,
                   Self.shouldForwardBoyfriendTVRawCookies(from: targetUrl, to: candidatePage.absoluteString) {
                    request.setValue(raw, forHTTPHeaderField: "Cookie")
                }

                let stage = candidatePage == pageURL ? "main-http" : "main-http-alt"
                if let fetched = try await fetchPage(request, stage: stage),
                   hasBoyfriendTVMediaData(fetched) {
                    html = fetched
                    resolvedPageURL = candidatePage
                    break
                }
            }
        }

        // curl/yt-dlp/plain HTTP cannot execute a JavaScript challenge. WebKit is
        // the final network fallback so its post-challenge state is authoritative.
        // If the primary WebKit session itself times out on the challenge, do not
        // repeat the same fingerprint against mirror hosts and embeds.
        if html.isEmpty, (sawChallenge || sawForbidden || sawLoginPage || sawPageDumpStall) {
            for candidatePage in pageCandidates {
                let stage = candidatePage == pageURL ? "main-webkit" : "main-webkit-alt"
                let scopedCookies = rawCookies.flatMap { raw in
                    Self.shouldForwardBoyfriendTVRawCookies(
                        from: targetUrl,
                        to: candidatePage.absoluteString
                    ) ? raw : nil
                }
                guard let rendered = try await loadBoyfriendTVRenderedPage(
                    candidatePage,
                    stage: stage,
                    rawCookies: scopedCookies,
                    browserSource: effectiveBrowserSource
                ) else {
                    continue
                }

                if isBoyfriendTVChallengeHTML(rendered) {
                    webKitChallengeTimedOut = true
                    break
                }
                // Still the login page: sign-in in Siphon's window didn't finish. The
                // embeds need the same sign-in, so don't open more windows for them.
                // (A playable page can carry the login text in its scripts.)
                if extractStreamURLFromHTML(rendered) == nil, isBoyfriendTVLoginHTML(rendered) {
                    throw YtdlpError.protectedSiteLoginRequired
                }

                sawChallenge = false
                sawForbidden = false
                sawUnauthorized = false
                sawPageDumpStall = false
                html = rendered
                resolvedPageURL = candidatePage
                break
            }
        }

        // Extract Title
        var title = "BoyfriendTV Video"
        if let titleRange = html.range(of: "<title>(.*?)</title>", options: [.regularExpression, .caseInsensitive]) {
            let rawTitle = String(html[titleRange])
                .replacingOccurrences(of: "(?i)<title>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "(?i)</title>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "(?i)boyfriend\\.tv - ", with: "", options: .regularExpression)
                .replacingOccurrences(of: "(?i) - boyfriend\\.tv", with: "", options: .regularExpression)
                .replacingOccurrences(of: "(?i) \\| BoyFriendTV", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawTitle.isEmpty {
                title = rawTitle.decodingHTMLEntities()
            }
        }

        // Ads may precede the real player. Inspect all embeds, and only follow
        // BoyfriendTV embeds for this video rather than arbitrary iframe targets.
        var embedUrl: String? = nil
        var candidateEmbeds: [String] = []
        let videoID = Self.boyfriendPathVideoIdRegex.flatMap { regex -> String? in
            guard let match = regex.firstMatch(in: targetUrl, range: NSRange(targetUrl.startIndex..., in: targetUrl)) else { return nil }
            return (targetUrl as NSString).substring(with: match.range(at: 1))
        }
        let embedHTML = html.replacingOccurrences(of: "\\/", with: "/").decodingHTMLEntities()
        for regex in Self.boyfriendEmbedRegexes {
            for match in regex.matches(in: embedHTML, range: NSRange(embedHTML.startIndex..., in: embedHTML)) {
                let value = (embedHTML as NSString).substring(with: match.range(at: 1))
                guard let resolved = URL(string: value, relativeTo: resolvedPageURL)?.absoluteURL,
                      isBoyfriendTVURL(resolved.absoluteString), resolved.path.hasPrefix("/embed/"),
                      resolved.user == nil, resolved.password == nil,
                      resolved.scheme == "https" || resolved.scheme == "http" else { continue }
                let embedID = resolved.path.split(separator: "/").dropFirst().first.map(String.init)
                guard videoID == nil || embedID == videoID else { continue }
                let embed = resolved.absoluteString
                if !candidateEmbeds.contains(embed) { candidateEmbeds.append(embed) }
                if var alternate = URLComponents(url: resolved, resolvingAgainstBaseURL: false) {
                    alternate.host = Self.boyfriendTVCookieScope(for: embed) == "boyfriend.tv" ? "www.boyfriendtv.com" : "www.boyfriend.tv"
                    if let candidate = alternate.url?.absoluteString, !candidateEmbeds.contains(candidate) {
                        candidateEmbeds.append(candidate)
                    }
                }
            }
        }

        if let regex = Self.boyfriendVideoIdRegex,
           let match = regex.firstMatch(in: targetUrl, options: [], range: NSRange(location: 0, length: (targetUrl as NSString).length)),
           match.numberOfRanges > 1 {
            let videoId = (targetUrl as NSString).substring(with: match.range(at: 1))
            let defaultCom = "https://www.boyfriendtv.com/embed/\(videoId)/"
            let defaultTv = "https://www.boyfriend.tv/embed/\(videoId)/"
            if !candidateEmbeds.contains(defaultCom) { candidateEmbeds.append(defaultCom) }
            if !candidateEmbeds.contains(defaultTv) { candidateEmbeds.append(defaultTv) }
        }

        candidateEmbeds = candidateEmbeds.filter {
            guard let candidate = URL(string: $0), candidate.scheme == "https" || candidate.scheme == "http" else { return false }
            return isBoyfriendTVURL($0) && candidate.path.hasPrefix("/embed/") && candidate.user == nil && candidate.password == nil
        }
        LoggerService.shared.log("[ProtectedSite] stage=embed-discovery candidates=\(candidateEmbeds.count)", level: .debug)

        // Extract Thumbnail URL
        var thumbnailUrl: String? = nil
        if let posterRange = html.range(of: "property=\"og:image\"\\s+content=\"([^\"]+)\"", options: .regularExpression) ??
                              html.range(of: "\"thumbnailUrl\"\\s*:\\s*\"([^\"]+)\"", options: .regularExpression) ??
                              html.range(of: "poster=\"([^\"]+)\"", options: .regularExpression) {
            let rawPoster = String(html[posterRange])
            if let firstHttp = rawPoster.range(of: "http") {
                let candidate = String(rawPoster[firstHttp.lowerBound...])
                    .replacingOccurrences(of: "\"", with: "")
                    .replacingOccurrences(of: "\\/", with: "/")
                    .decodingHTMLEntities()
                    .components(separatedBy: " ").first ?? ""
                if candidate.hasPrefix("http") {
                    thumbnailUrl = candidate
                }
            }
        }

        // Stream URL extraction from main page
        var streamUrl = extractStreamURLFromHTML(html)

        // If stream URL is not found on main page, fetch candidate embed URL pages
        if streamUrl == nil && !candidateEmbeds.isEmpty {
            for embed in candidateEmbeds {
                if streamUrl != nil { break }
                if let ytdlp = ytdlpBinary {
                    if let raw = rawCookies, !raw.isEmpty,
                       Self.shouldForwardBoyfriendTVRawCookies(from: targetUrl, to: embed),
                       let tempFile = createTempCookiesFileFromHeader(url: embed, cookieHeader: raw) {
                        defer { try? FileManager.default.removeItem(at: tempFile) }
                        var rawEmbedArgs = [ytdlp.path, "--ignore-config", "--dump-pages", "--skip-download", "--no-playlist", "--cookies", tempFile.path]
                        appendSiteSpecificArgs(for: embed, rawUserAgent: rawUserAgent, to: &rawEmbedArgs)
                        rawEmbedArgs.append("--")
                        rawEmbedArgs.append(embed)

                        let embedHtml = try await dumpPage(rawEmbedArgs, stage: "embed-session")
                        if let extracted = extractStreamURLFromHTML(embedHtml) {
                            streamUrl = extracted
                            embedUrl = embed
                            break
                        }
                    }

                    for browser in browsersToTry {
                        if let browserName = browser, isCookieDenied(browser: browserName, url: embed) { continue }
                        var embedArgs = [ytdlp.path, "--ignore-config", "--dump-pages", "--skip-download", "--no-playlist"]
                        if let browserName = browser {
                            embedArgs.append(contentsOf: ["--cookies-from-browser", Self.cookiesFromBrowserArgument(for: browserName)])
                        }
                        appendSiteSpecificArgs(for: embed, rawUserAgent: rawUserAgent, to: &embedArgs)
                        if rawUserAgent?.isEmpty != false, browser != nil {
                            refreshBrowserTransportIdentity(for: embed, args: &embedArgs)
                        }
                        embedArgs.append("--")
                        embedArgs.append(embed)

                        let embedHtml = try await dumpPage(embedArgs, stage: "embed-browser")
                        if let extracted = extractStreamURLFromHTML(embedHtml) {
                            streamUrl = extracted
                            embedUrl = embed
                            break
                        }
                    }
                }

                // Cheap HTTP fallback before escalating this embed to WebKit.
                if streamUrl == nil, let embedPageURL = URL(string: embed), (processRunner is DefaultYtdlpProcessRunner) {
                    var embedRequest = URLRequest(url: embedPageURL)
                    embedRequest.timeoutInterval = 10.0
                    let effectiveUA: String = {
                        let trimmed = rawUserAgent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if !trimmed.isEmpty { return trimmed }
                        return effectiveBrowserSource == "safari"
                            ? Self.safariUserAgent
                            : "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
                    }()
                    embedRequest.setValue(effectiveUA, forHTTPHeaderField: "User-Agent")
                    let embedBaseDomain = embedPageURL.host?.lowercased().contains("boyfriendtv.com") == true
                        ? "https://www.boyfriendtv.com"
                        : "https://www.boyfriend.tv"
                    embedRequest.setValue(embedBaseDomain + "/", forHTTPHeaderField: "Referer")
                    embedRequest.setValue(embedBaseDomain, forHTTPHeaderField: "Origin")
                    if let raw = rawCookies, !raw.isEmpty,
                       Self.shouldForwardBoyfriendTVRawCookies(from: targetUrl, to: embed) {
                        embedRequest.setValue(raw, forHTTPHeaderField: "Cookie")
                    }

                    if let fetched = try await fetchPage(embedRequest, stage: "embed-http"),
                       let extracted = extractStreamURLFromHTML(fetched) {
                        streamUrl = extracted
                        embedUrl = embed
                        break
                    }
                }

                if streamUrl == nil, !webKitChallengeTimedOut, (sawChallenge || sawForbidden || sawPageDumpStall),
                   let embedPageURL = URL(string: embed) {
                    let scopedCookies = rawCookies.flatMap { raw in
                        Self.shouldForwardBoyfriendTVRawCookies(from: targetUrl, to: embed) ? raw : nil
                    }
                    if let rendered = try await loadBoyfriendTVRenderedPage(
                        embedPageURL,
                        stage: "embed-webkit",
                        rawCookies: scopedCookies,
                        browserSource: effectiveBrowserSource
                    ) {
                        if isBoyfriendTVChallengeHTML(rendered) {
                            webKitChallengeTimedOut = true
                            break
                        }
                        // Same as the page: one unfinished sign-in, not a window per embed.
                        if extractStreamURLFromHTML(rendered) == nil, isBoyfriendTVLoginHTML(rendered) {
                            throw YtdlpError.protectedSiteLoginRequired
                        }

                        sawChallenge = false
                        sawForbidden = false
                        sawUnauthorized = false
                        sawPageDumpStall = false
                        if let extracted = extractStreamURLFromHTML(rendered) {
                            streamUrl = extracted
                            embedUrl = embed
                            break
                        }
                    }
                }
            }
        }

        if let validStreamUrl = streamUrl {
            return BoyfriendTVExtractedMedia(streamURL: validStreamUrl, embedURL: embedUrl ?? targetUrl, title: title, thumbnailURL: thumbnailUrl)
        }

        if safariCookieAccessDenied && effectiveBrowserSource == "safari" {
            throw YtdlpError.safariCookiesFullDiskAccessRequired
        }
        try Task.checkCancellation()
        if sawChallenge {
            throw YtdlpError.cloudflareBlocked
        }
        if sawLoginPage || sawUnauthorized {
            if effectiveBrowserSource == nil && rawCookies?.isEmpty != false {
                throw YtdlpError.protectedSiteNeedsBrowserCookies
            }
            throw YtdlpError.protectedSiteLoginRequired
        }
        if sawForbidden {
            throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_the_protected_site_denied_access"))
        }
        // The generic yt-dlp fallback would stall on the same transport.
        if pageDumpTransportStalled {
            throw YtdlpError.downloadFailed(LanguageService.s("metadata_timed_out"))
        }
        LoggerService.shared.log("[ProtectedSite] stage=stream-resolution result=exhausted; falling back to yt-dlp", level: .warning)
        return nil
    }

    private func hasBoyfriendTVMediaData(_ html: String) -> Bool {
        // Shared login navigation/scripts can coexist with a playable full stream.
        // The stream parser excludes previews and thumbnails before accepting media.
        if extractStreamURLFromHTML(html) != nil { return true }
        let lower = html.lowercased()
        let isLoginProtected = lower.contains("loginprotected") ||
                               lower.contains("to watch this video please") ||
                               lower.contains("user has been banned")
        return !isLoginProtected && (
            html.contains("hlsAuto") || html.contains("videoPlayerData") ||
            html.contains("sources") || html.contains("playerConfig") ||
            html.contains("embedUrl") || html.contains("/embed/")
        )
    }

    // Bolt Performance Optimization: Pre-compile static NSRegularExpression patterns as `nonisolated private static let` constants to eliminate compilation and allocation overhead during high-frequency parsing.
    nonisolated private static let recuPlaylistRegexes: [NSRegularExpression] = [
        #"<source[^>]+src\s*=\s*["']([^"']+\.m3u8[^"']*)["']"#,
        #"(https?://[^\s"'<>]+\.m3u8[^\s"'<>]*)"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    nonisolated private static let boyfriendEmbedRegexes: [NSRegularExpression] = [
        #""embedUrl"\s*:\s*"([^"]+)""#,
        #"<iframe[^>]+(?:data-src|src)\s*=\s*["']([^"']+)["']"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let boyfriendVideoIdRegex = try? NSRegularExpression(pattern: "/videos/(\\d+)", options: .caseInsensitive)
    nonisolated private static let boyfriendPathVideoIdRegex = try? NSRegularExpression(pattern: "(?:^|/)(?:videos|embed|v)/(\\d+)", options: .caseInsensitive)
    nonisolated private static let galleryVideoSlugRegex = try? NSRegularExpression(pattern: "^/(?:playlist|album|galleries)/\\d+/video/([^/]+)", options: .caseInsensitive)
    nonisolated private static let singleVideoSlugRegex = try? NSRegularExpression(pattern: "^/video/([^/]+)", options: .caseInsensitive)

    nonisolated private static let boyfriendStreamRegexes: [NSRegularExpression] = [
        #"["']?(?:hlsAuto|hls|videoUrl|media|src|file|video_url)["']?\s*:\s*["']((?:https?:)?//[^"']+)["']"#,
        #"((?:https?:)?//(?:[a-z0-9-]+\.)*boyfriend(?:tv\.com|\.tv)/[^\s"'<>]+?\.(?:mp4|m3u8)(?:\?[^\s"'<>]*)?)(?=["'\s<>]|$)"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let gffTitleRegexes: [NSRegularExpression] = [
        "video_title\\s*:\\s*['\"]([^'\"]+)['\"]",
        "property=[\"']og:title[\"']\\s+content=[\"']([^\"']+)[\"']",
        "<title>(.*?)</title>",
        "<h1[^>]*>([^<]+)</h1>"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    // The player reads `data-playback` (a route that answers a POST with the
    // CDN playlist) and `data-duration` in seconds.
    nonisolated private static let gffPlaybackRegex = try? NSRegularExpression(
        pattern: #"data-playback=["']((?:https://(?:www\.)?gayforfans\.com)?/videos/[A-Za-z0-9_-]+/playback)["']"#
    )
    nonisolated private static let gffDurationRegex = try? NSRegularExpression(pattern: #"data-duration=["'](\d+)["']"#)

    nonisolated private static let gffThumbRegexes: [NSRegularExpression] = [
        "preview_url\\s*:\\s*['\"](https?://[^'\"]+)['\"]",
        "preview_url1\\s*:\\s*['\"](https?://[^'\"]+)['\"]",
        "property=[\"']og:image[\"']\\s+content=[\"'](https?://[^\"']+)[\"']",
        "poster=[\"'](https?://[^\"']+)[\"']",
        "\"thumbnailUrl\"\\s*:\\s*\"(https?://[^\"]+)\""
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let guywhTitleRegexes: [NSRegularExpression] = [
        "video_title\\s*:\\s*['\"]([^'\"]+)['\"]",
        "property=[\"']og:title[\"']\\s+content=[\"']([^\"']+)[\"']",
        "<h1[^>]*>([^<]+)</h1>",
        "<title>(.*?)</title>"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    nonisolated private static let guywhThumbRegexes: [NSRegularExpression] = [
        "preview_url\\s*:\\s*['\"](https?://[^'\"]+)['\"]",
        "preview_url1\\s*:\\s*['\"](https?://[^'\"]+)['\"]",
        "property=[\"']og:image[\"']\\s+content=[\"'](https?://[^\"']+)[\"']",
        "poster=[\"'](https?://[^\"']+)[\"']"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    nonisolated private static let guywhStreamRegexes: [NSRegularExpression] = [
        "video_url\\s*:\\s*['\"](https?://[^'\"]+)['\"]",
        "\"contentUrl\"\\s*:\\s*\"(https?://[^\"]+)\"",
        "video_alt_url\\s*:\\s*['\"](https?://[^'\"]+)['\"]",
        "<source[^>]+src=[\"'](https?://[^\"']+)[\"']"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let bestCamTitleRegexes: [NSRegularExpression] = [
        "property=[\"']og:title[\"']\\s+content=[\"']([^\"']+)[\"']",
        "<h1[^>]*>([^<]+)</h1>",
        "<title>(.*?)</title>"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let bestCamThumbRegexes: [NSRegularExpression] = [
        "property=[\"']og:image[\"']\\s+content=[\"'](https?://[^\"']+)[\"']",
        "preview_url\\s*:\\s*['\"](https?://[^'\"]+)[\"']",
        "poster=[\"'](https?://[^\"']+)[\"']"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let bestCamIframeRegexes: [NSRegularExpression] = [
        "abyssplayer\\.com/([a-zA-Z0-9_-]+)",
        "abyss\\.to/([a-zA-Z0-9_-]+)"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let guywhVideoIdRegexes: [NSRegularExpression] = [
        "/videos/(\\d+)",
        "video_id\\s*:\\s*['\"](\\d+)['\"]",
        "/embed/(\\d+)"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    nonisolated private static let starwankTitleRegexes: [NSRegularExpression] = [
        "property=[\"']og:title[\"']\\s+content=[\"']([^\"']+)[\"']",
        "video_title\\s*:\\s*['\"]([^'\"]+)['\"]",
        "<title>(.*?)</title>",
        "<h1[^>]*>([^<]+)</h1>"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let starwankThumbRegexes: [NSRegularExpression] = [
        "property=[\"']og:image[\"']\\s+content=[\"'](https?://[^\"']+)[\"']",
        "posterImage\\s*:\\s*['\"](https?://[^\"']+)[\"']",
        "preview_url\\s*:\\s*['\"](https?://[^\"']+)[\"']",
        "poster=[\"'](https?://[^\"']+)[\"']"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let starwankDurationRegexes: [NSRegularExpression] = [
        "property=[\"']video:duration[\"']\\s+content=[\"'](\\d+)[\"']",
        "property=[\"']og:duration[\"']\\s+content=[\"'](\\d+)[\"']",
        "duration\\s*:\\s*['\"]?(\\d+)['\"]?"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let starwankVideoIdRegexes: [NSRegularExpression] = [
        "(?:^|/)videos/(\\d+)",
        "video_id\\s*:\\s*['\"](\\d+)['\"]",
        "(?:^|/)embed/(\\d+)"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let starwankEmptyReferrerRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "empty_referrer_redirect\\s*:\\s*['\"](https?://[^'\"]+)['\"]", options: .caseInsensitive)
    }()

    nonisolated private static let pussyspaceTitleRegexes: [NSRegularExpression] = [
        "property=[\"']og:title[\"']\\s+content=[\"']([^\"']+)[\"']",
        "<title>([^<]+)</title>"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let pussyspaceThumbRegexes: [NSRegularExpression] = [
        "property=[\"']og:image[\"']\\s+content=[\"']([^\"']+)[\"']",
        "poster:\\s*[\"'](https?:[^\"']+)[\"']", // NOSONAR
        "poster=[\"'](https?:[^\"']+)[\"']"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let pussyspaceDurationRegexes: [NSRegularExpression] = [
        "property=[\"']video:duration[\"']\\s+content=[\"'](\\d+)[\"']",
        "property=[\"']og:duration[\"']\\s+content=[\"'](\\d+)[\"']"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let pussyspacePlayerTokenRegexes: [NSRegularExpression] = [
        "\\|([a-zA-Z0-9_-]{2,10})\\|([a-zA-Z0-9_-]{20,80})\\|multiShowPlayer\\|",
        "multiShowPlayer\\(['\"]([^'\"]+)['\"],\\s*['\"]([^'\"]+)['\"]\\)"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let pussyspaceFileRegexes: [NSRegularExpression] = [
        "file:\\s*[\"']([^\"']+)[\"']", // NOSONAR
        "<video[^>]+src=[\"']([^\"']+)[\"']",
        "<source[^>]+src=[\"']([^\"']+)[\"']"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    // Bolt Performance Optimization: Pre-compile static NSRegularExpression patterns to eliminate dynamic regex compilation and heap allocations during HTML metadata extraction and media stream resolution.
    nonisolated private static let ogTitleRegexes: [NSRegularExpression] = [
        #"<meta[^>]+property\s*=\s*["']og:title["'][^>]+content\s*=\s*["']([^"']+)["']"#,
        #"<meta[^>]+content\s*=\s*["']([^"']+)["'][^>]+property\s*=\s*["']og:title["']"#,
        #"<title[^>]*>(.*?)</title>"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive, .dotMatchesLineSeparators]) }

    nonisolated private static let ogImageRegexes: [NSRegularExpression] = [
        #"<meta[^>]+property\s*=\s*["']og:image["'][^>]+content\s*=\s*["']([^"']+)["']"#,
        #"<meta[^>]+content\s*=\s*["']([^"']+)["'][^>]+property\s*=\s*["']og:image["']"#,
        #"<video[^>]+poster\s*=\s*["']([^"']+)["']"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    nonisolated private static let htmlTagStripRegex = try? NSRegularExpression(pattern: #"<[^>]+>"#, options: [])

    nonisolated private static let starwankSourceBlockRegex = try? NSRegularExpression(
        pattern: "setAttribute\\(['\"]src['\"],\\s*['\"]([^'\"]+)['\"]\\)(?:(?!setAttribute\\(['\"]src).)*?setAttribute\\(['\"]title['\"],\\s*['\"]([^'\"]+)['\"]\\)",
        options: [.dotMatchesLineSeparators, .caseInsensitive]
    )

    nonisolated private static let starwankStandaloneRegex = try? NSRegularExpression(
        pattern: "setAttribute\\(['\"]src['\"],\\s*['\"]((?:https?:)?//[^'\"]+)['\"]\\)",
        options: .caseInsensitive
    )

    nonisolated private static let starwankKvsRegexes: [(regex: NSRegularExpression, defaultHeight: Int)] = [
        ("video_url_fhd\\s*:\\s*['\"]((?:https?:)?//[^'\"]+)['\"]", 1080),
        ("video_url\\s*:\\s*['\"]((?:https?:)?//[^'\"]+)['\"]", 720),
        ("video_alt_url2\\s*:\\s*['\"]((?:https?:)?//[^'\"]+)['\"]", 480),
        ("video_alt_url\\s*:\\s*['\"]((?:https?:)?//[^'\"]+)['\"]", 360)
    ].compactMap { pattern, height in
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        return (regex, height)
    }

    nonisolated private static let pussyspaceQualityRegex = try? NSRegularExpression(
        pattern: "\\[(\\d+)p\\]([^,\\[\\]]+)",
        options: .caseInsensitive
    )

    nonisolated private static let pussyspaceBufferRegex = try? NSRegularExpression(
        pattern: "(https?:[^\"'\\s<>]+reversebuffer[^\"'\\s<>]+)",
        options: .caseInsensitive
    )

    private func validatedBoyfriendTVStreamURL(_ rawValue: String) -> String? {
        var rawValue = rawValue
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .decodingHTMLEntities()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if rawValue.hasPrefix("//") {
            rawValue = "https:" + rawValue
        }

        guard let candidate = URL(string: rawValue),
              candidate.scheme?.lowercased() == "https",
              isBoyfriendTVURL(rawValue),
              candidate.user == nil,
              candidate.password == nil,
              ExternalDownloadTargetPolicy.isAllowed(candidate, resolveDNS: false),
              ["mp4", "m3u8"].contains(candidate.pathExtension.lowercased()) else {
            return nil
        }

        let pathParts = candidate.path.lowercased().split(separator: "/")
        if pathParts.contains(where: { ["ads", "ad", "advert", "preroll", "vast"].contains(String($0)) }) {
            return nil
        }

        let lowerValue = rawValue.lowercased()
        if lowerValue.contains("/pv/") ||
           lowerValue.contains("pv_") ||
           lowerValue.contains("/preview/") ||
           lowerValue.contains("preview_") ||
           lowerValue.contains("trailer") ||
           lowerValue.contains("teaser") ||
           lowerValue.contains("/thumbs/") ||
           lowerValue.contains("/thumb/") ||
           lowerValue.contains("cdn77-t.") ||
           lowerValue.contains("-t.boyfriend") ||
           lowerValue.hasSuffix(".jpg") ||
           lowerValue.hasSuffix(".jpeg") ||
           lowerValue.hasSuffix(".png") ||
           lowerValue.hasSuffix(".webp") {
            return nil
        }

        return rawValue
    }

    private func extractStreamURLFromHTML(_ html: String) -> String? {
        let html = html.replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .decodingHTMLEntities()
        for regex in Self.boyfriendStreamRegexes {
            let matches = regex.matches(in: html, options: [], range: NSRange(location: 0, length: (html as NSString).length))
            for match in matches where match.numberOfRanges > 1 {
                let rawValue = (html as NSString).substring(with: match.range(at: 1))
                if let validated = validatedBoyfriendTVStreamURL(rawValue) {
                    return validated
                }
            }
        }
        return nil
    }

    private func parseBoyfriendTVFormats(from streamURL: String) -> [MediaFormat]? {
        guard let range = streamURL.range(of: "multi=([^/]+)", options: .regularExpression) else {
            return [MediaFormat(formatId: "best", ext: "mp4", resolution: "1920x1080", formatNote: "HD")]
        }
        // Bolt Performance Optimization: Use Substring `split` and pre-parsed height tuple sorting to eliminate string/array allocations.
        let multiChunk = streamURL[range].dropFirst("multi=".count)
        let entries = multiChunk.split(separator: ",")
        var formats: [(format: MediaFormat, height: Int)] = []
        for entry in entries {
            let parts = entry.split(separator: ":")
            guard let resSub = parts.first, resSub.contains("x") else { continue }
            let dims = resSub.split(separator: "x")
            if dims.count == 2, let _ = Int(dims[0]), let h = Int(dims[1]) {
                let res = String(resSub)
                let fmt = MediaFormat(
                    formatId: "\(h)",
                    ext: "mp4",
                    resolution: res,
                    fps: 30,
                    vcodec: "h264",
                    acodec: "aac",
                    formatNote: "\(h)p"
                )
                formats.append((format: fmt, height: h))
            }
        }
        if formats.isEmpty { return nil }
        formats.sort(by: { $0.height > $1.height })
        return formats.map(\.format)
    }

    func resolveBoyfriendTVStreamURLForDownload(streamURL: String, options: DownloadOptions) -> String {
        // Signed HLS streams (e.g. containing /media=hls... or /key=...) use _TPL_.mp4 as the signed master playlist endpoint.
        // The security key is cryptographically bound to the exact URI path. Modifying any part of the path (such as
        // replacing _TPL_) breaks the token signature and returns HTTP 403 Forbidden ("x-message: Wrong key").
        // Passing the master playlist URL directly to yt-dlp allows it to parse the master playlist and download
        // the selected format using each stream's individually signed valid URL.
        if streamURL.contains("media=hls") || streamURL.contains("/key=") {
            return streamURL
        }

        guard streamURL.contains("_TPL_") || streamURL.contains("_TPL") else {
            return streamURL
        }

        var targetTag = "1080p"
        if let range = streamURL.range(of: "multi=([^/&]+)", options: .regularExpression) {
            // Bolt Performance Optimization: Use Substring `split` to avoid allocating intermediate String arrays.
            let multiChunk = streamURL[range].dropFirst("multi=".count)
            let entries = multiChunk.split(separator: ",")
            var tagMap: [(height: Int, tag: String)] = []
            for entry in entries {
                let parts = entry.split(separator: ":")
                let resSub = parts.first ?? ""
                let res = String(resSub)
                let tag = parts.count > 1 ? String(parts[1]) : res
                let h: Int? = {
                    if res.contains("x") {
                        let dims = resSub.split(separator: "x")
                        if dims.count == 2 { return Int(dims[1]) }
                    }
                    return Int(res.replacingOccurrences(of: "p", with: ""))
                }()
                if let height = h {
                    tagMap.append((height: height, tag: tag))
                }
            }
            tagMap.sort(by: { $0.height > $1.height })

            // Choose tag based on options
            if let chosenFormatId = options.selectedFormatId, let chosenHeight = Int(chosenFormatId) {
                if let match = tagMap.first(where: { $0.height == chosenHeight }) {
                    targetTag = match.tag
                }
            } else if let res = options.videoResolution {
                let desiredHeight: Int
                switch res {
                case .r2160p, .r1440p, .r1080p, .best: desiredHeight = 1080
                case .r720p: desiredHeight = 720
                case .r480p: desiredHeight = 480
                case .r360p: desiredHeight = 360
                case .r240p, .worst: desiredHeight = 240
                }
                if let match = tagMap.first(where: { $0.height <= desiredHeight }) ?? tagMap.last {
                    targetTag = match.tag
                }
            } else if let best = tagMap.first {
                targetTag = best.tag
            }
        }

        let cleanTag = targetTag.hasPrefix("_") ? String(targetTag.dropFirst()) : targetTag
        var resolved = streamURL
        if resolved.contains("_TPL_") {
            resolved = resolved.replacingOccurrences(of: "_TPL_", with: "_\(cleanTag)")
        } else if resolved.contains("_TPL") {
            resolved = resolved.replacingOccurrences(of: "_TPL", with: "_\(cleanTag)")
        }
        return resolved
    }

    // MARK: - Beeg Extractor

    private static let beegHost = "beeg.com"
    private static let beegStoreHost = "store.externulls.com"
    nonisolated private static let beegVideoHost = "video.beeg.com"
    private static let beegThumbsHost = "thumbs.externulls.com"

    nonisolated static func beegURL(host: String, pathComponents: [String] = []) -> URL? {
        var comp = URLComponents()
        comp.scheme = "https"
        comp.host = host
        var url = comp.url
        for c in pathComponents {
            url = url?.appendingPathComponent(c)
        }
        return url
    }

    private func isBeegURL(_ urlOrHost: String) -> Bool {
        Self.isBeegURL(urlOrHost)
    }

    nonisolated static func isBeegURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "beeg.com" || host.hasSuffix(".beeg.com")
    }

    struct BeegExtractedMedia: Sendable {
        let streamURL: String
        let pageURL: String
        let title: String
        let thumbnailURL: String?
        let duration: Int?
    }

    var beegMediaResolver: ((String) async throws -> BeegExtractedMedia?)?

    nonisolated private static let beegVideoIDRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:^|/)(?:video/|embed/(?:0/)?)?-?0*([1-9]\d*)"#
    )

    nonisolated static func extractBeegVideoID(from urlString: String) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        let path = url.path
        guard let regex = beegVideoIDRegex,
              let match = regex.firstMatch(in: path, options: [], range: NSRange(location: 0, length: (path as NSString).length)),
              match.numberOfRanges > 1 else { return nil }
        return (path as NSString).substring(with: match.range(at: 1))
    }

    nonisolated static func parseBeegFormats(from streamURL: String) -> [MediaFormat]? {
        guard let range = streamURL.range(of: "multi=([^/]+)", options: .regularExpression) else {
            return [MediaFormat(formatId: "best", ext: "mp4", resolution: "1920x1080", formatNote: "HD")]
        }
        let multiChunk = streamURL[range].dropFirst("multi=".count)
        let entries = multiChunk.split(separator: ",")
        var formats: [(format: MediaFormat, height: Int)] = []
        for entry in entries {
            let parts = entry.split(separator: ":")
            guard let resSub = parts.first, resSub.contains("x") else { continue }
            let dims = resSub.split(separator: "x")
            if dims.count == 2, let _ = Int(dims[0]), let h = Int(dims[1]) {
                let res = String(resSub)
                let note = parts.count > 1 ? String(parts[1]) : "\(h)p"
                let fmt = MediaFormat(
                    formatId: "\(h)",
                    ext: "mp4",
                    resolution: res,
                    fps: 30,
                    vcodec: "h264",
                    acodec: "aac",
                    formatNote: note
                )
                formats.append((format: fmt, height: h))
            }
        }
        if formats.isEmpty { return nil }
        formats.sort(by: { $0.height > $1.height })
        return formats.map(\.format)
    }

    /// The only stream URLs handed to yt-dlp: https on the video CDN host, no credentials.
    nonisolated static func isBeegStreamURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == beegVideoHost
            && url.user == nil && url.password == nil
    }

    /// play_url returns either an absolute URL or a path relative to the video CDN.
    nonisolated static func resolveBeegStreamURL(_ playText: String) -> String? {
        guard let base = beegURL(host: beegVideoHost),
              let url = URL(string: playText, relativeTo: base)?.absoluteURL,
              isBeegStreamURL(url) else { return nil }
        return url.absoluteString
    }

    func resolveBeegMediaInfo(url: String, proxy _: String? = nil) async throws -> BeegExtractedMedia? {
        if let custom = beegMediaResolver {
            return try await custom(url)
        }

        guard let videoID = Self.extractBeegVideoID(from: url) else {
            LoggerService.shared.log("Beeg: unable to extract numeric video ID from \(hostForLog(url))", level: .warning)
            return nil
        }

        let originURL = Self.beegURL(host: Self.beegHost)
        let originString = originURL?.absoluteString ?? ""
        let refererString = originURL?.appendingPathComponent("").absoluteString ?? ""

        guard let playURL = Self.beegURL(host: Self.beegStoreHost, pathComponents: ["video", "play_url", videoID]) else { return nil }
        var playRequest = URLRequest(url: playURL)
        playRequest.timeoutInterval = 15.0
        playRequest.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        playRequest.setValue(refererString, forHTTPHeaderField: "Referer")
        playRequest.setValue(originString, forHTTPHeaderField: "Origin")
        playRequest.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")

        let (playData, playResponse) = try await EgressBoundary.session.boundedData(for: playRequest)
        guard let httpPlayResp = playResponse as? HTTPURLResponse, (200...299).contains(httpPlayResp.statusCode),
              let playText = String(data: playData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !playText.isEmpty else {
            LoggerService.shared.log("Beeg: failed to fetch play_url for ID \(videoID)", level: .warning)
            return nil
        }

        guard let streamURL = Self.resolveBeegStreamURL(playText) else {
            LoggerService.shared.log("Beeg: play_url response for ID \(videoID) is not an https URL on the video CDN", level: .warning)
            return nil
        }

        var title = "Beeg Video \(videoID)"
        var duration: Int? = nil
        let thumbnailURL = Self.beegURL(host: Self.beegThumbsHost, pathComponents: ["videos", videoID, "0.webp"])?.absoluteString

        if let factsURL = Self.beegURL(host: Self.beegStoreHost, pathComponents: ["facts", "file", videoID]) {
            var factsRequest = URLRequest(url: factsURL)
            factsRequest.timeoutInterval = 15.0
            factsRequest.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
            factsRequest.setValue(refererString, forHTTPHeaderField: "Referer")
            factsRequest.setValue(originString, forHTTPHeaderField: "Origin")
            factsRequest.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")

            if let (factsData, factsResponse) = try? await EgressBoundary.session.boundedData(for: factsRequest),
               let httpFactsResp = factsResponse as? HTTPURLResponse, (200...299).contains(httpFactsResp.statusCode),
               let factsJSON = (try? JSONSerialization.jsonObject(with: factsData)) as? [String: Any],
               let fileObj = factsJSON["file"] as? [String: Any] {
                duration = fileObj["fl_duration"] as? Int
                if let dataArray = fileObj["data"] as? [[String: Any]] {
                    for item in dataArray {
                        if let col = item["cd_column"] as? String, col == "sf_name",
                           let val = item["cd_value"] as? String, !val.isEmpty {
                            title = val.trimmingCharacters(in: .whitespacesAndNewlines).decodingHTMLEntities()
                            break
                        }
                    }
                }
            }
        }

        return BeegExtractedMedia(
            streamURL: streamURL,
            pageURL: url,
            title: title,
            thumbnailURL: thumbnailURL,
            duration: duration
        )
    }

    // MARK: - Guywh / KVS Extractor

    private func isGuywhURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "guywh.com" || host.hasSuffix(".guywh.com")
    }

    struct GuywhExtractedMedia {
        let streamURL: String
        let embedURL: String
        let title: String
        let thumbnailURL: String?
        let duration: Double?
        let quality: String?
    }

    private func resolveGuywhMediaInfo(url: String, rawCookies: String? = nil) async -> GuywhExtractedMedia? {
        let targetUrl = normalizeURLForYtdlp(url)
        guard let pageURL = URL(string: targetUrl) else { return nil }

        var html = ""

        // 1. Try URLSession direct fetch with standard browser headers
        if processRunner is DefaultYtdlpProcessRunner {
            var request = URLRequest(url: pageURL)
            request.timeoutInterval = 10.0
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
            request.setValue("https://guywh.com/", forHTTPHeaderField: "Referer")
            request.setValue("https://guywh.com", forHTTPHeaderField: "Origin")
            if let raw = rawCookies, !raw.isEmpty {
                request.setValue(raw, forHTTPHeaderField: "Cookie")
            }

            if let (data, response) = try? await EgressBoundary.session.boundedData(for: request),
               let httpResponse = response as? HTTPURLResponse,
               (200...299).contains(httpResponse.statusCode),
               let fetched = String(data: data, encoding: .utf8) {
                html = fetched
            }
        }

        // 2. Fallback to yt-dlp dump-pages if direct fetch failed
        if html.isEmpty {
            let ytdlpBinary = resolvedYtdlpBinary
            if let ytdlp = ytdlpBinary {
                var dumpArgs = [ytdlp.path, "--ignore-config", "--dump-pages", "--skip-download", "--no-playlist"]
                appendSiteSpecificArgs(for: targetUrl, to: &dumpArgs)
                dumpArgs.append("--")
                dumpArgs.append(targetUrl)
                if let output = await dumpPagesOutput(dumpArgs) {
                    var chunks: [String] = []
                    for line in output.split(whereSeparator: \.isNewline) {
                        let trimmed = String(line).trimmingCharacters(in: .whitespaces)
                        if !trimmed.starts(with: "#") && !trimmed.starts(with: "[") && !trimmed.starts(with: "WARNING") && !trimmed.starts(with: "ERROR"),
                           let decodedData = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters),
                           let decodedString = String(decoding: decodedData, as: UTF8.self) as String?,
                           !decodedString.isEmpty {
                            chunks.append(decodedString)
                        }
                    }
                    if !chunks.isEmpty {
                        html = chunks.joined()
                    }
                }
            }
        }

        guard !html.isEmpty else { return nil }

        // Extract Title
        var title = "Guywh Video"
        for regex in Self.guywhTitleRegexes {
            if let match = regex.firstMatch(in: html, options: [], range: NSRange(location: 0, length: (html as NSString).length)),
               match.numberOfRanges > 1 {
                let rawTitle = (html as NSString).substring(with: match.range(at: 1))
                    .replacingOccurrences(of: "(?i) - guywh\\.com", with: "", options: .regularExpression)
                    .replacingOccurrences(of: "(?i)guywh\\.com - ", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .decodingHTMLEntities()
                if !rawTitle.isEmpty {
                    title = rawTitle
                    break
                }
            }
        }

        // Extract Thumbnail
        var thumbnailURL: String? = nil
        for regex in Self.guywhThumbRegexes {
            if let match = regex.firstMatch(in: html, options: [], range: NSRange(location: 0, length: (html as NSString).length)),
               match.numberOfRanges > 1 {
                let candidate = (html as NSString).substring(with: match.range(at: 1))
                    .replacingOccurrences(of: "\\/", with: "/")
                if candidate.hasPrefix("http") {
                    thumbnailURL = candidate
                    break
                }
            }
        }

        // Extract Stream URL & Quality
        var streamURL = Self.guywhStreamURL(in: html)
        var quality: String? = nil

        // Extract Quality Text if present
        if html.contains("video_url_fhd: '1'") || html.contains("video_url_fhd: 1") {
            quality = "1080p"
        } else if html.contains("video_url_hd: '1'") || html.contains("video_url_hd: 1") {
            quality = "720p"
        } else if let qMatch = html.range(of: "video_url_text\\s*:\\s*['\"]([^'\"]+)['\"]", options: .regularExpression) {
            let qStr = String(html[qMatch])
            if qStr.contains("1080") { quality = "1080p" }
            else if qStr.contains("720") { quality = "720p" }
            else if qStr.contains("480") { quality = "480p" }
            else if qStr.contains("360") { quality = "360p" }
        }

        // Extract Embed URL or generate standard embed URL
        var embedURL = targetUrl
        let targetAndHtml = targetUrl + "\n" + html
        let targetAndHtmlNs = targetAndHtml as NSString
        let targetAndHtmlRange = NSRange(location: 0, length: targetAndHtmlNs.length)
        for regex in Self.guywhVideoIdRegexes {
            if let match = regex.firstMatch(in: targetAndHtml, options: [], range: targetAndHtmlRange),
               match.numberOfRanges > 1 {
                let vidId = targetAndHtmlNs.substring(with: match.range(at: 1))
                embedURL = "https://guywh.com/embed/\(vidId)"
                break
            }
        }

        // If stream URL was not in main page, attempt embed page fetch
        if streamURL == nil, let embedPageURL = URL(string: embedURL), (processRunner is DefaultYtdlpProcessRunner) {
            var embedReq = URLRequest(url: embedPageURL)
            embedReq.timeoutInterval = 10.0
            embedReq.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
            embedReq.setValue("https://guywh.com/", forHTTPHeaderField: "Referer")
            if let (data, response) = try? await EgressBoundary.session.boundedData(for: embedReq),
               let httpResponse = response as? HTTPURLResponse,
               (200...299).contains(httpResponse.statusCode),
               let embedHtml = String(data: data, encoding: .utf8) {
                streamURL = Self.guywhStreamURL(in: embedHtml)
            }
        }

        guard let validStreamURL = streamURL else { return nil }

        return GuywhExtractedMedia(
            streamURL: validStreamURL,
            embedURL: embedURL,
            title: title,
            thumbnailURL: thumbnailURL,
            duration: nil,
            quality: quality
        )
    }

    /// The player's stream link, query included: the `v-acctoken` the page signs
    /// `video_url` with is what keeps `get_file` from answering 403.
    nonisolated static func guywhStreamURL(in html: String) -> String? {
        let range = NSRange(location: 0, length: (html as NSString).length)
        for regex in guywhStreamRegexes {
            for match in regex.matches(in: html, options: [], range: range) where match.numberOfRanges > 1 {
                let candidate = normalizedCandidateStreamURL((html as NSString).substring(with: match.range(at: 1)))
                if Self.isAllowedResolvedStreamURL(candidate) { return candidate }
            }
        }
        return nil
    }

    /// yt-dlp metadata for a direct MP4 link, loaded with `--load-info-json`.
    /// Guywh's `get_file` link redirects to `remote_control.php`, whose extension
    /// yt-dlp's generic extractor refuses as unsafe. Naming the MP4 here lets
    /// yt-dlp download it (following the redirect) without extracting, so no
    /// unsafe extension is allowed anywhere.
    nonisolated static func directMP4InfoJSON(streamURL: String, pageURL: String, title: String?) -> Data? {
        let fileName = URL(string: streamURL)?.deletingPathExtension().lastPathComponent ?? ""
        let id = fileName.isEmpty || fileName == "/" ? "video" : fileName
        let info: [String: Any] = [
            "id": id,
            "title": title ?? id,
            "url": streamURL,
            "ext": "mp4",
            "webpage_url": pageURL,
            "extractor": "generic",
            "extractor_key": "Generic"
        ]
        return try? JSONSerialization.data(withJSONObject: info)
    }

    // MARK: - GFF Extractor

    private func isGFFURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "gayforfans.com" || host.hasSuffix(".gayforfans.com")
    }

    /// The site's CDN (playlists and segments), reached directly or after the
    /// manifest redirect.
    nonisolated static func isGFFMediaURL(_ url: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        return host == "gff.network" || host.hasSuffix(".gff.network")
    }

    /// The `src` of the playback route's answer, when it is a public HLS playlist on the site's CDN.
    nonisolated static func gffPlaybackPlaylistURL(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let src = object["src"] as? String, isGFFMediaURL(src),
              let url = URL(string: src), url.scheme?.lowercased() == "https",
              url.path.lowercased().hasSuffix(".m3u8"),
              ExternalDownloadTargetPolicy.isAllowed(url, resolveDNS: false) else { return nil }
        return src
    }

    struct GFFExtractedMedia {
        let streamURL: String
        let embedURL: String
        let title: String
        let thumbnailURL: String?
        let duration: Double?
        let quality: String?
    }

    /// Reads title, poster, duration and the player manifest from a video page.
    nonisolated static func parseGFFPage(_ html: String, pageURL: String) -> GFFExtractedMedia? {
        let range = NSRange(html.startIndex..., in: html)
        func firstCapture(_ regex: NSRegularExpression?) -> String? {
            guard let match = regex?.firstMatch(in: html, range: range),
                  match.numberOfRanges > 1,
                  let captured = Range(match.range(at: 1), in: html) else { return nil }
            return String(html[captured])
        }
        guard let rawPlayback = firstCapture(gffPlaybackRegex),
              let pageBase = URL(string: pageURL),
              let playbackURL = URL(string: rawPlayback.decodingHTMLEntities(), relativeTo: pageBase)?.absoluteURL,
              playbackURL.scheme?.lowercased() == "https" else { return nil }
        let playback = playbackURL.absoluteString

        var title = "GayForFans Video"
        for regex in gffTitleRegexes {
            if let raw = firstCapture(regex) {
                let cleaned = raw
                    .replacingOccurrences(of: "(?i) \\| GayForFans$", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .decodingHTMLEntities()
                if !cleaned.isEmpty {
                    title = cleaned
                    break
                }
            }
        }
        let thumbnail = gffThumbRegexes.lazy.compactMap { firstCapture($0) }.first.map {
            $0.replacingOccurrences(of: "\\/", with: "/").decodingHTMLEntities()
        }
        return GFFExtractedMedia(
            streamURL: playback,
            embedURL: pageURL,
            title: title,
            thumbnailURL: thumbnail,
            duration: firstCapture(gffDurationRegex).flatMap(Double.init),
            quality: nil
        )
    }

    /// Asks a GayForFans-platform playback route for the CDN playlist. `native` is the path
    /// for Safari's built-in player: a playlist valid for 3 hours whose segments need no
    /// X-Chunk header (hls.js gets a 5-minute one that does). JustTheGays names the video
    /// in the body; GayForFans puts it in the route.
    /// Network failures (URLError) mean no playlist; a cancel propagates.
    private func gffPlaybackPlaylist(route: URL, videoId: String?, referer: String) async throws -> String? {
        var body: [String: Any] = ["native": true]
        body["videoId"] = videoId
        var request = URLRequest(url: route)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        // Cloudflare answers 403 to a non-browser user agent.
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await EgressBoundary.session.boundedData(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let playlist = Self.gffPlaybackPlaylistURL(data) else {
                LoggerService.shared.log("[GFF] Playback route returned HTTP \(status) without a CDN playlist", level: .warning)
                return nil
            }
            return playlist
        } catch let error as URLError {
            LoggerService.shared.log("[GFF] Playback request failed: \(error.localizedDescription)", level: .warning)
            return nil
        }
    }

    /// The site is public: one page request finds the player's playback route, so no
    /// browser cookie store (and its Keychain prompt) is ever read.
    private func resolveGFFMediaInfo(url: String) async throws -> GFFExtractedMedia? {
        let targetUrl = normalizeURLForYtdlp(url)
        // Mocked runners mean a test host: keep it off the network.
        guard processRunner is DefaultYtdlpProcessRunner, let pageURL = URL(string: targetUrl) else { return nil }
        LoggerService.shared.log("[GFF] Extracting media for: \(LoggerService.sanitizeURLForLog(targetUrl))", level: .info)

        // Cloudflare answers 403 to a non-browser user agent.
        let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
        var request = URLRequest(url: pageURL)
        request.timeoutInterval = 15
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let html: String
        do {
            let (data, response) = try await EgressBoundary.session.boundedData(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                LoggerService.shared.log("[GFF] Page request returned HTTP \(status)", level: .warning)
                return nil
            }
            html = String(decoding: data, as: UTF8.self)
        } catch let error as URLError {
            LoggerService.shared.log("[GFF] Page request failed: \(error.localizedDescription)", level: .warning)
            return nil
        }

        guard let media = Self.parseGFFPage(html, pageURL: targetUrl) else {
            LoggerService.shared.log("[GFF] No player playback route on the page", level: .warning)
            return nil
        }

        guard let playbackURL = URL(string: media.streamURL),
              let streamURL = try await gffPlaybackPlaylist(route: playbackURL, videoId: nil, referer: targetUrl) else { return nil }

        LoggerService.shared.log("[GFF] Successfully extracted stream: \(LoggerService.sanitizeURLForLog(streamURL))", level: .info)
        return GFFExtractedMedia(
            streamURL: streamURL,
            embedURL: media.embedURL,
            title: media.title,
            thumbnailURL: media.thumbnailURL,
            duration: media.duration,
            quality: nil
        )
    }

    // MARK: - BestCam / Abyss Extractor

    func isBestCamURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "bestcam.tv" || host.hasSuffix(".bestcam.tv") ||
               host == "abyssplayer.com" || host.hasSuffix(".abyssplayer.com") ||
               host == "abyss.to" || host.hasSuffix(".abyss.to")
    }

    struct BestCamSource: Sendable {
        let label: String
        let resId: Int
        let size: Int64
        let codec: String
        let path: String
        let url: String
    }

    struct BestCamExtractedMedia: Sendable {
        let streamURL: String
        let embedURL: String
        let title: String
        let thumbnailURL: String?
        let duration: Double?
        let encryptedFilename: String?
        let allSources: [BestCamSource]
    }

    enum BestCamStreamCipher {
        // Derives AES-256-CTR key hex via RFC 1321 MD5 required by BestCam/Abyss CDN protocol
        static func deriveKeyHex(from string: String) -> String {
            let data = Data(string.utf8)
            var padded = [UInt8](data)
            let bitLen = UInt64(data.count) * 8
            padded.append(0x80)
            while padded.count % 64 != 56 {
                padded.append(0)
            }
            withUnsafeBytes(of: bitLen.littleEndian) { padded.append(contentsOf: $0) }

            var a: UInt32 = 0x67452301
            var b: UInt32 = 0xefcdab89
            var c: UInt32 = 0x98badcfe
            var d: UInt32 = 0x10325476

            let s: [UInt32] = [
                7, 12, 17, 22,  7, 12, 17, 22,  7, 12, 17, 22,  7, 12, 17, 22,
                5,  9, 14, 20,  5,  9, 14, 20,  5,  9, 14, 20,  5,  9, 14, 20,
                4, 11, 16, 23,  4, 11, 16, 23,  4, 11, 16, 23,  4, 11, 16, 23,
                6, 10, 15, 21,  6, 10, 15, 21,  6, 10, 15, 21,  6, 10, 15, 21
            ]

            let k: [UInt32] = [
                0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee,
                0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
                0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be,
                0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
                0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa,
                0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
                0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
                0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
                0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c,
                0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
                0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05,
                0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
                0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039,
                0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
                0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1,
                0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391
            ]

            for chunkStart in stride(from: 0, to: padded.count, by: 64) {
                var m = [UInt32](repeating: 0, count: 16)
                for i in 0..<16 {
                    let o = chunkStart + i * 4
                    m[i] = UInt32(padded[o]) | (UInt32(padded[o + 1]) << 8) | (UInt32(padded[o + 2]) << 16) | (UInt32(padded[o + 3]) << 24)
                }
                var aa = a
                var bb = b
                var cc = c
                var dd = d
                for i in 0..<64 {
                    var f: UInt32 = 0
                    var g = 0
                    if i < 16 { f = (bb & cc) | ((~bb) & dd); g = i }
                    else if i < 32 { f = (dd & bb) | ((~dd) & cc); g = (5 * i + 1) % 16 }
                    else if i < 48 { f = bb ^ cc ^ dd; g = (3 * i + 5) % 16 }
                    else { f = cc ^ (bb | (~dd)); g = (7 * i) % 16 }
                    let temp = dd; dd = cc; cc = bb
                    let sum = aa &+ f &+ k[i] &+ m[g]
                    bb = bb &+ ((sum << s[i]) | (sum >> (32 - s[i])))
                    aa = temp
                }
                a = a &+ aa; b = b &+ bb; c = c &+ cc; d = d &+ dd
            }

            var res = [UInt8]()
            res.reserveCapacity(16)
            withUnsafeBytes(of: a.littleEndian) { res.append(contentsOf: $0) }
            withUnsafeBytes(of: b.littleEndian) { res.append(contentsOf: $0) }
            withUnsafeBytes(of: c.littleEndian) { res.append(contentsOf: $0) }
            withUnsafeBytes(of: d.littleEndian) { res.append(contentsOf: $0) }
            return res.map { String(format: "%02x", $0) }.joined()
        }
    }

    private func decryptAES256CTRData(data: Data, keyStr: String) -> Data? {
        let keyHex = BestCamStreamCipher.deriveKeyHex(from: keyStr)
        guard let keyData = keyHex.data(using: .ascii), keyData.count == 32 else { return nil }
        let ivData = keyData.prefix(16)

        var cryptor: CCCryptorRef?
        let createStatus = keyData.withUnsafeBytes { keyBytes in
            ivData.withUnsafeBytes { ivBytes in
                CCCryptorCreateWithMode(
                    CCOperation(kCCDecrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivBytes.baseAddress,
                    keyBytes.baseAddress,
                    32,
                    nil, 0, 0, 0,
                    &cryptor
                )
            }
        }
        guard createStatus == kCCSuccess, let ref = cryptor else { return nil }
        defer { CCCryptorRelease(ref) }

        let capacity = data.count
        var decryptedData = Data(count: capacity)
        var dataOutMoved = 0
        let updateStatus = data.withUnsafeBytes { inBytes in
            decryptedData.withUnsafeMutableBytes { outBytes in
                CCCryptorUpdate(
                    ref,
                    inBytes.baseAddress,
                    capacity,
                    outBytes.baseAddress,
                    capacity,
                    &dataOutMoved
                )
            }
        }
        guard updateStatus == kCCSuccess else { return nil }
        return decryptedData.prefix(dataOutMoved)
    }

    /// Runs one chunk through the cipher, growing `buffer` as needed.
    private nonisolated static func cryptorUpdate(_ cryptor: CCCryptorRef, _ input: Data, into buffer: inout Data) -> Data? {
        if buffer.count < input.count {
            buffer = Data(count: input.count)
        }
        var dataOutMoved = 0
        let status = input.withUnsafeBytes { inBytes in
            buffer.withUnsafeMutableBytes { outBytes in
                CCCryptorUpdate(cryptor, inBytes.baseAddress, input.count, outBytes.baseAddress, input.count, &dataOutMoved)
            }
        }
        return status == kCCSuccess ? buffer.prefix(dataOutMoved) : nil
    }

    /// Streams the file through the cipher off the main actor. Each chunk is
    /// released per iteration, so memory stays flat for multi-GB videos.
    nonisolated static func decryptBestCamFile(at fileURL: URL, filename: String) throws {
        let headerHandle = try FileHandle(forReadingFrom: fileURL)
        defer { try? headerHandle.close() }
        let header = try headerHandle.read(upToCount: 12) ?? Data()
        if header.count >= 8, header[4..<8] == Data("ftyp".utf8) { return }
        let keyHex = BestCamStreamCipher.deriveKeyHex(from: filename)
        guard let keyData = keyHex.data(using: .ascii), keyData.count == 32 else {
            throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_invalid_stream_decryption_key"))
        }
        let ivData = keyData.prefix(16)

        var cryptor: CCCryptorRef?
        let createStatus = keyData.withUnsafeBytes { keyBytes in
            ivData.withUnsafeBytes { ivBytes in
                CCCryptorCreateWithMode(
                    CCOperation(kCCDecrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivBytes.baseAddress,
                    keyBytes.baseAddress,
                    32,
                    nil, 0, 0, 0,
                    &cryptor
                )
            }
        }
        guard createStatus == kCCSuccess, let ref = cryptor else {
            throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_failed_to_initialize_stream_decryptor"))
        }
        defer { CCCryptorRelease(ref) }

        let tempOutputURL = ScratchDirectoryPolicy.siblingTempURL(beside: fileURL, extension: fileURL.pathExtension)
        guard FileManager.default.createFile(atPath: tempOutputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_failed_to_create_temporary_file"))
        }
        var replaced = false
        defer {
            if !replaced { try? FileManager.default.removeItem(at: tempOutputURL) }
        }
        guard let readHandle = try? FileHandle(forReadingFrom: fileURL),
              let writeHandle = try? FileHandle(forWritingTo: tempOutputURL) else {
            throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_failed_to_open_file_handles"))
        }
        defer {
            try? readHandle.close()
            try? writeHandle.close()
        }

        let chunkSize = 1024 * 1024
        var buffer = Data(count: chunkSize)

        do {
            var hasMoreData = true
            while hasMoreData {
                try Task.checkCancellation()
                hasMoreData = try autoreleasepool {
                    guard let chunk = try readHandle.read(upToCount: chunkSize), !chunk.isEmpty else { return false }
                    guard let decrypted = cryptorUpdate(ref, chunk, into: &buffer) else {
                        throw YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_stream_decryption_update_failed"))
                    }
                    try writeHandle.write(contentsOf: decrypted)
                    return true
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as YtdlpError {
            throw error
        } catch {
            throw YtdlpError.downloadFailed(key: "stream_decryption_io_failed", cause: error)
        }

        try? readHandle.close()
        try? writeHandle.close()
        let outputHandle = try FileHandle(forReadingFrom: tempOutputURL)
        defer { try? outputHandle.close() }
        let outputHeader = try outputHandle.read(upToCount: 12) ?? Data()
        guard outputHeader.count >= 8, outputHeader[4..<8] == Data("ftyp".utf8) else {
            throw YtdlpError.downloadFailed(LanguageService.s("media_integrity_failed"))
        }
        try Task.checkCancellation()
        _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tempOutputURL)
        replaced = true
    }

    func parseBestCamSources(from json: [String: Any]) -> [BestCamSource] {
        let mp4 = (json["mp4"] as? [String: Any]) ?? json
        let fristDatas = (mp4["fristDatas"] as? [[String: Any]])
            ?? (mp4["firstDatas"] as? [[String: Any]])
            ?? (mp4["frist_datas"] as? [[String: Any]])
            ?? (json["fristDatas"] as? [[String: Any]])
            ?? []

        func splitURLAndPath(fullUrl: String, fallbackPath: String? = nil) -> (url: String, path: String)? {
            guard Self.isAllowedResolvedStreamURL(fullUrl),
                  let u = URL(string: fullUrl),
                  let host = u.host,
                  let scheme = u.scheme?.lowercased() else {
                return nil
            }
            let portSuffix = u.port.map { ":\($0)" } ?? ""
            let base = "\(scheme)://\(host)\(portSuffix)"
            var p = u.path
            if p.hasPrefix("/") { p.removeFirst() }
            if !p.isEmpty {
                return (base, p)
            } else if let fallback = fallbackPath, !fallback.isEmpty {
                var fb = fallback
                if fb.hasPrefix("/") { fb.removeFirst() }
                return (base, fb)
            }
            return nil
        }

        var parsedSources: [BestCamSource] = []
        if let rawSources = mp4["sources"] as? [[String: Any]] {
            for raw in rawSources {
                let label = (raw["label"] as? String) ?? "720p"
                let resId = (raw["res_id"] as? Int) ?? 0
                var size = (raw["size"] as? Int64) ?? Int64((raw["size"] as? Int) ?? 0)
                var codec = (raw["codec"] as? String) ?? "h264"

                // Check direct path & url in raw source (Schema A)
                if let rawPath = raw["path"] as? String, !rawPath.isEmpty,
                   let rawUrl = raw["url"] as? String, !rawUrl.isEmpty {
                    guard Self.isAllowedResolvedStreamURL(rawUrl),
                          let parsed = URL(string: rawUrl),
                          let host = parsed.host,
                          let scheme = parsed.scheme?.lowercased() else {
                        continue
                    }
                    var path = rawPath
                    if path.hasPrefix("/") { path.removeFirst() }
                    let portSuffix = parsed.port.map { ":\($0)" } ?? ""
                    let sourceUrl = "\(scheme)://\(host)\(portSuffix)"
                    if parsed.path.count > 1 && path.isEmpty {
                        var pp = parsed.path
                        if pp.hasPrefix("/") { pp.removeFirst() }
                        path = pp
                    }
                    parsedSources.append(BestCamSource(
                        label: label,
                        resId: resId,
                        size: size,
                        codec: codec,
                        path: path,
                        url: sourceUrl
                    ))
                    continue
                }

                // Fall back to matching fristDatas by res_id or size (Schema B)
                let matchedFrist = fristDatas.first(where: {
                    if resId > 0, let fResId = $0["res_id"] as? Int, fResId == resId {
                        return true
                    }
                    return false
                }) ?? fristDatas.first(where: {
                    if size > 0 {
                        let fSize = ($0["size"] as? Int64) ?? Int64(($0["size"] as? Int) ?? 0)
                        return fSize == size
                    }
                    return false
                })

                if let matched = matchedFrist {
                    let fdUrl = (matched["url"] as? String) ?? (matched["path"] as? String) ?? ""
                    if let (base, p) = splitURLAndPath(fullUrl: fdUrl, fallbackPath: raw["path"] as? String) {
                        if size == 0 {
                            size = (matched["size"] as? Int64) ?? Int64((matched["size"] as? Int) ?? 0)
                        }
                        if codec.isEmpty, let c = matched["codec"] as? String {
                            codec = c
                        }
                        parsedSources.append(BestCamSource(
                            label: label,
                            resId: resId,
                            size: size,
                            codec: codec,
                            path: p,
                            url: base
                        ))
                    }
                }
            }
        }

        // If rawSources was empty or failed to parse, attempt direct extraction from fristDatas
        if parsedSources.isEmpty && !fristDatas.isEmpty {
            for fd in fristDatas {
                let resId = (fd["res_id"] as? Int) ?? 0
                let size = (fd["size"] as? Int64) ?? Int64((fd["size"] as? Int) ?? 0)
                let codec = (fd["codec"] as? String) ?? "h264"
                let fdUrl = (fd["url"] as? String) ?? (fd["path"] as? String) ?? ""
                guard let (base, p) = splitURLAndPath(fullUrl: fdUrl) else { continue }
                let label: String
                switch resId {
                case 1: label = "240p"
                case 2: label = "360p"
                case 3: label = "480p"
                case 4: label = "720p"
                case 5: label = "1080p"
                case 6: label = "2160p"
                default: label = resId > 0 ? "\(resId)p" : "720p"
                }
                parsedSources.append(BestCamSource(
                    label: label,
                    resId: resId,
                    size: size,
                    codec: codec,
                    path: p,
                    url: base
                ))
            }
        }

        parsedSources.sort { s1, s2 in
            if s1.resId != s2.resId {
                return s1.resId > s2.resId
            }
            return s1.size > s2.size
        }

        return parsedSources
    }

    func resolveBestCamMediaInfo(url: String, rawCookies: String? = nil, requestedFormat: String? = nil) async -> BestCamExtractedMedia? {
        let targetUrl = normalizeURLForYtdlp(url)
        guard let pageURL = URL(string: targetUrl) else { return nil }

        var title = "BestCam Video"
        var thumbnailURL: String? = nil
        var abyssSlug: String? = nil

        let host = (pageURL.host ?? "").lowercased()
        if host.contains("abyssplayer.com") || host.contains("abyss.to") {
            abyssSlug = pageURL.lastPathComponent
        } else {
            var html = ""
            if processRunner is DefaultYtdlpProcessRunner {
                var request = URLRequest(url: pageURL)
                request.timeoutInterval = 8.0
                request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
                request.setValue("https://bestcam.tv/", forHTTPHeaderField: "Referer")
                if let raw = rawCookies, !raw.isEmpty {
                    request.setValue(raw, forHTTPHeaderField: "Cookie")
                }
                if let (data, response) = try? await EgressBoundary.session.boundedData(for: request),
                   let httpResponse = response as? HTTPURLResponse,
                   (200...299).contains(httpResponse.statusCode),
                   let fetched = String(data: data, encoding: .utf8) {
                    html = fetched
                }
            }

            if html.isEmpty {
                let ytdlpBinary = resolvedYtdlpBinary
                if let ytdlp = ytdlpBinary {
                    var dumpArgs = [ytdlp.path, "--ignore-config", "--dump-pages", "--skip-download", "--no-playlist"]
                    appendSiteSpecificArgs(for: targetUrl, to: &dumpArgs)
                    dumpArgs.append("--")
                    dumpArgs.append(targetUrl)
                    if let output = await dumpPagesOutput(dumpArgs) {
                        var chunks: [String] = []
                        for line in output.split(whereSeparator: \.isNewline) {
                            let trimmed = String(line).trimmingCharacters(in: .whitespaces)
                            if !trimmed.starts(with: "#") && !trimmed.starts(with: "[") && !trimmed.starts(with: "WARNING") && !trimmed.starts(with: "ERROR"),
                               let decodedData = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters),
                               let decodedString = String(decoding: decodedData, as: UTF8.self) as String?,
                               !decodedString.isEmpty {
                                chunks.append(decodedString)
                            }
                        }
                        if !chunks.isEmpty {
                            html = chunks.joined()
                        }
                    }
                }
            }

            guard !html.isEmpty else { return nil }

            // Extract Title
            for regex in Self.bestCamTitleRegexes {
                if let match = regex.firstMatch(in: html, options: [], range: NSRange(location: 0, length: (html as NSString).length)),
                   match.numberOfRanges > 1 {
                    let rawTitle = (html as NSString).substring(with: match.range(at: 1))
                        .replacingOccurrences(of: "(?i) - bestcam\\.tv", with: "", options: .regularExpression)
                        .replacingOccurrences(of: "(?i)bestcam\\.tv - ", with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .decodingHTMLEntities()
                    if !rawTitle.isEmpty {
                        title = rawTitle
                        break
                    }
                }
            }

            // Extract Thumbnail
            for regex in Self.bestCamThumbRegexes {
                if let match = regex.firstMatch(in: html, options: [], range: NSRange(location: 0, length: (html as NSString).length)),
                   match.numberOfRanges > 1 {
                    let candidate = (html as NSString).substring(with: match.range(at: 1))
                        .replacingOccurrences(of: "\\/", with: "/")
                    if candidate.hasPrefix("http") {
                        thumbnailURL = candidate
                        break
                    }
                }
            }

            // Extract Abyss slug from iframe
            for regex in Self.bestCamIframeRegexes {
                if let match = regex.firstMatch(in: html, options: [], range: NSRange(location: 0, length: (html as NSString).length)),
                   match.numberOfRanges > 1 {
                    abyssSlug = (html as NSString).substring(with: match.range(at: 1))
                    break
                }
            }
        }

        guard let slug = abyssSlug, !slug.isEmpty else { return nil }
        let embedURL = "https://abyssplayer.com/\(slug)"

        var datasB64: String? = nil
        var infoJSON: [String: Any]? = nil

        guard let abyssPageURL = URL(string: embedURL) else { return nil }
        var abyssReq = URLRequest(url: abyssPageURL)
        abyssReq.timeoutInterval = 8.0
        abyssReq.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        abyssReq.setValue("https://bestcam.tv/", forHTTPHeaderField: "Referer")

        if let (data, response) = try? await EgressBoundary.session.boundedData(for: abyssReq),
           let httpResponse = response as? HTTPURLResponse,
           (200...299).contains(httpResponse.statusCode),
           let pageHtml = String(data: data, encoding: .utf8),
           let m = pageHtml.range(of: "const datas = \"([^\"]+)\"", options: .regularExpression) {
            let matched = String(pageHtml[m])
            datasB64 = matched.replacingOccurrences(of: "const datas = \"", with: "").replacingOccurrences(of: "\"", with: "")
        }

        if datasB64 == nil,
           let infoURL = URL(string: "https://abyssplayer.com/info/\(slug)") {
            var infoReq = URLRequest(url: infoURL)
            infoReq.timeoutInterval = 8.0
            infoReq.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
            infoReq.setValue("https://bestcam.tv/", forHTTPHeaderField: "Referer")
            infoReq.setValue("https://bestcam.tv/", forHTTPHeaderField: "x-referer")
            infoReq.setValue("1920x1080", forHTTPHeaderField: "x-client-screen")
            if let (data, response) = try? await EgressBoundary.session.boundedData(for: infoReq),
               let httpResponse = response as? HTTPURLResponse,
               (200...299).contains(httpResponse.statusCode),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                infoJSON = json
            }
        }

        if datasB64 == nil && infoJSON == nil {
            let ytdlpBinary = resolvedYtdlpBinary
            if let ytdlp = ytdlpBinary {
                var dumpArgs = [ytdlp.path, "--ignore-config", "--dump-pages", "--skip-download", "--no-playlist"]
                appendSiteSpecificArgs(for: embedURL, to: &dumpArgs)
                dumpArgs.append("--")
                dumpArgs.append(embedURL)
                if let output = await dumpPagesOutput(dumpArgs) {
                    for line in output.split(whereSeparator: \.isNewline) {
                        let trimmed = String(line).trimmingCharacters(in: .whitespaces)
                        if !trimmed.starts(with: "#") && !trimmed.starts(with: "[") && !trimmed.starts(with: "WARNING") && !trimmed.starts(with: "ERROR"),
                           let decodedData = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters),
                           let pageHtml = String(decoding: decodedData, as: UTF8.self) as String?,
                           !pageHtml.isEmpty,
                           let m = pageHtml.range(of: "const datas = \"([^\"]+)\"", options: .regularExpression) {
                            let matched = String(pageHtml[m])
                            datasB64 = matched.replacingOccurrences(of: "const datas = \"", with: "").replacingOccurrences(of: "\"", with: "")
                            break
                        }
                    }
                }
            }
        }

        var userIdVal: Any? = nil
        var md5IdVal: Any? = nil
        var mediaVal: String? = nil

        if let b64 = datasB64,
           let decodedData = Data(base64Encoded: b64),
           let latinStr = String(data: decodedData, encoding: .isoLatin1),
           let utf8Data = latinStr.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: utf8Data) as? [String: Any] {
            userIdVal = json["user_id"]
            md5IdVal = json["md5_id"]
            mediaVal = json["media"] as? String
        } else if let json = infoJSON {
            userIdVal = json["user_id"]
            md5IdVal = json["md5_id"]
            mediaVal = json["media"] as? String
        }

        guard let userId = userIdVal, let md5Id = md5IdVal, let mediaStr = mediaVal else {
            return nil
        }

        let keyStr = "\(userId):\(slug):\(md5Id)"
        let mediaBytes = Data(mediaStr.unicodeScalars.map { UInt8($0.value & 0xFF) })
        guard let decryptedData = decryptAES256CTRData(data: mediaBytes, keyStr: keyStr),
              let decryptedJson = try? JSONSerialization.jsonObject(with: decryptedData) as? [String: Any] else {
            return nil
        }

        let parsedSources = parseBestCamSources(from: decryptedJson)
        guard !parsedSources.isEmpty else { return nil }

        guard let chosenSource = (requestedFormat.flatMap { reqFmt in parsedSources.first(where: { $0.label.lowercased() == reqFmt.lowercased() }) } ?? parsedSources.first) else {
            return nil
        }

        let streamURL = "\(chosenSource.url)/\(chosenSource.path)"
        let encryptedFilename = chosenSource.path.components(separatedBy: "/").last

        if title == "BestCam Video", let t = (infoJSON?["title"] as? String) ?? (decryptedJson["title"] as? String), !t.isEmpty {
            title = t
        }
        if thumbnailURL == nil, let poster = (infoJSON?["poster"] as? String) ?? (decryptedJson["poster"] as? String), !poster.isEmpty {
            thumbnailURL = poster
        }

        return BestCamExtractedMedia(
            streamURL: streamURL,
            embedURL: embedURL,
            title: title,
            thumbnailURL: thumbnailURL,
            duration: nil,
            encryptedFilename: encryptedFilename,
            allSources: parsedSources
        )
    }

    /// `--dump-pages` prints every page it fetched even when extraction then
    /// fails with exit code 1, which is the usual case for these fallbacks.
    private func dumpPagesOutput(_ args: [String]) async -> String? {
        do {
            return try await runMetadataCommand(args)
        } catch YtdlpError.commandFailed(let output) {
            return output
        } catch {
            if !(error is CancellationError) {
                LoggerService.shared.log("[ProtectedSite] yt-dlp page dump failed: \(error.localizedDescription)", level: .debug)
            }
            return nil
        }
    }

    private func fetchProtectedPageHTML(
        pageURL: URL,
        targetURL: String,
        rawCookies: String?,
        fallbackHost: String
    ) async -> String {
        var html = ""

        if processRunner is DefaultYtdlpProcessRunner {
            var request = URLRequest(url: pageURL)
            request.timeoutInterval = 15.0
            request.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
                forHTTPHeaderField: "User-Agent"
            )
            request.setValue(
                "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                forHTTPHeaderField: "Accept"
            )
            request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            let scheme = pageURL.scheme ?? "https"
            request.setValue("\(scheme)://\(pageURL.host ?? fallbackHost)/", forHTTPHeaderField: "Referer")
            if let rawCookies, !rawCookies.isEmpty {
                request.setValue(rawCookies, forHTTPHeaderField: "Cookie")
            }

            if let (data, response) = try? await EgressBoundary.session.boundedData(for: request),
               let httpResponse = response as? HTTPURLResponse,
               (200...299).contains(httpResponse.statusCode),
               let fetched = String(data: data, encoding: .utf8) {
                html = fetched
            }
        }

        if html.isEmpty, let ytdlp = resolvedYtdlpBinary {
            var dumpArgs = [ytdlp.path, "--ignore-config", "--dump-pages", "--skip-download", "--no-playlist"]
            appendSiteSpecificArgs(for: targetURL, to: &dumpArgs)
            dumpArgs.append(contentsOf: ["--", targetURL])
            if let output = await dumpPagesOutput(dumpArgs) {
                let chunks = output.split(whereSeparator: \.isNewline).compactMap { line -> String? in
                    let trimmed = String(line).trimmingCharacters(in: .whitespaces)
                    guard !trimmed.starts(with: "#"),
                          !trimmed.starts(with: "["),
                          !trimmed.starts(with: "WARNING"),
                          !trimmed.starts(with: "ERROR"),
                          let decodedData = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters) else {
                        return nil
                    }
                    let decodedString = String(decoding: decodedData, as: UTF8.self)
                    return decodedString.isEmpty ? nil : decodedString
                }
                if !chunks.isEmpty {
                    html = chunks.joined()
                }
            }
        }

        return html
    }

    // Bolt Performance Optimization: Use native Swift Range slicing (`String(text[swiftRange])`) and
    // native UTF-16 character counting (`text.utf16.count`) instead of bridging to `NSString`
    // (`(text as NSString).length` and `nsText.substring(with:)`).
    // This eliminates temporary Objective-C object allocations on HTML media metadata extraction calls.
    nonisolated private static func firstRegexCapture(
        in text: String,
        regexes: [NSRegularExpression],
        transform: (String) -> String?
    ) -> String? {
        let range = NSRange(location: 0, length: text.utf16.count)
        for regex in regexes {
            if let match = regex.firstMatch(in: text, options: [], range: range),
               match.numberOfRanges > 1,
               let swiftRange = Range(match.range(at: 1), in: text),
               let value = transform(String(text[swiftRange])) {
                return value
            }
        }
        return nil
    }

    nonisolated private static func protectedThumbnail(
        in text: String,
        regexes: [NSRegularExpression]
    ) -> String? {
        firstRegexCapture(in: text, regexes: regexes) { raw in
            let candidate = raw.replacingOccurrences(of: "\\/", with: "/")
            return candidate.hasPrefix("http") ? candidate : nil
        }
    }

    nonisolated private static func protectedDuration(
        in text: String,
        regexes: [NSRegularExpression]
    ) -> Double? {
        firstRegexCapture(in: text, regexes: regexes) { raw in
            guard let value = Double(raw), value > 0 else { return nil }
            return raw
        }.flatMap(Double.init)
    }

    private func protectedPageContext(
        url: String,
        rawCookies: String?,
        fallbackHost: String
    ) async -> (targetURL: String, pageURL: URL, html: String)? {
        let targetURL = normalizeURLForYtdlp(url)
        guard let pageURL = URL(string: targetURL) else { return nil }
        let html = await fetchProtectedPageHTML(
            pageURL: pageURL,
            targetURL: targetURL,
            rawCookies: rawCookies,
            fallbackHost: fallbackHost
        )
        guard !html.isEmpty else { return nil }
        return (targetURL, pageURL, html)
    }

    // MARK: - Starwank Extractor

    struct ProtectedSiteSource: Equatable, Sendable {
        let label: String
        let url: String
        let height: Int
    }

    struct ProtectedSiteExtractedMedia: Equatable, Sendable {
        let streamURL: String
        let embedURL: String
        let title: String
        let thumbnailURL: String?
        let duration: Double?
        let allSources: [ProtectedSiteSource]
    }

    typealias StarwankSource = ProtectedSiteSource
    typealias StarwankExtractedMedia = ProtectedSiteExtractedMedia

    nonisolated private static func selectProtectedSiteSource(
        from sources: [ProtectedSiteSource],
        requestedFormat: String?
    ) -> ProtectedSiteSource? {
        guard let fallback = sources.first else { return nil }
        if let requested = requestedFormat?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
           let matched = sources.first(where: {
               $0.label.lowercased() == requested ||
               "\($0.height)p" == requested ||
               "\($0.height)" == requested ||
               $0.label.lowercased().contains(requested)
           }) {
            return matched
        }
        return fallback
    }

    nonisolated static func isStarwankURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "starwank.com" || host.hasSuffix(".starwank.com")
    }

    private func isStarwankURL(_ urlOrHost: String) -> Bool {
        Self.isStarwankURL(urlOrHost)
    }

    nonisolated static func parseStarwankMedia(html: String, targetUrl: String, requestedFormat: String? = nil) -> StarwankExtractedMedia? {
        let nsHtml = html as NSString
        let htmlRange = NSRange(location: 0, length: nsHtml.length)

        let title = Self.firstRegexCapture(in: html, regexes: starwankTitleRegexes) { raw in
            let cleaned = raw
                .replacingOccurrences(of: "(?i)\\s*-\\s*starwank(\\.com)?.*", with: "", options: .regularExpression)
                .replacingOccurrences(of: "(?i)^starwank(\\.com)?\\s*-\\s*", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .decodingHTMLEntities()
            guard !cleaned.isEmpty,
                  cleaned.lowercased() != "starwank",
                  cleaned.lowercased() != "starwank.com" else {
                return nil
            }
            return cleaned
        } ?? "StarWank Video"
        let thumbnailURL = Self.protectedThumbnail(in: html, regexes: starwankThumbRegexes)
        let duration = Self.protectedDuration(in: html, regexes: starwankDurationRegexes)

        // Embed URL
        var embedURL = targetUrl
        let targetAndHtml = targetUrl + "\n" + html
        let targetAndHtmlNs = targetAndHtml as NSString
        let targetAndHtmlRange = NSRange(location: 0, length: targetAndHtmlNs.length)
        for regex in starwankVideoIdRegexes {
            if let match = regex.firstMatch(in: targetAndHtml, options: [], range: targetAndHtmlRange),
               match.numberOfRanges > 1 {
                let vidId = targetAndHtmlNs.substring(with: match.range(at: 1))
                embedURL = "https://starwank.com/embed/\(vidId)"
                break
            }
        }

        // Parse sources
        var parsedSources: [StarwankSource] = []
        var seenUrls = Set<String>()

        // Pattern 1: Script block with setAttribute('src', ...) and setAttribute('title', ...)
        if let blockRegex = Self.starwankSourceBlockRegex {
            let matches = blockRegex.matches(in: html, options: [], range: htmlRange)
            for m in matches where m.numberOfRanges > 2 {
                let rawSrc = normalizedCandidateStreamURL(nsHtml.substring(with: m.range(at: 1)))
                let rawTitle = nsHtml.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.isAllowedResolvedStreamURL(rawSrc), seenUrls.insert(rawSrc).inserted else { continue }
                let height = Int(rawTitle.replacingOccurrences(of: "p", with: "", options: .caseInsensitive)) ?? 720
                let label = rawTitle.isEmpty ? "\(height)p" : rawTitle
                parsedSources.append(StarwankSource(label: label, url: rawSrc, height: height))
            }
        }

        // Pattern 2: Standalone setAttribute('src', ...) in JS if no block matched
        if parsedSources.isEmpty {
            if let standaloneRegex = Self.starwankStandaloneRegex {
                let matches = standaloneRegex.matches(in: html, options: [], range: htmlRange)
                for m in matches where m.numberOfRanges > 1 {
                    let rawSrc = normalizedCandidateStreamURL(nsHtml.substring(with: m.range(at: 1)))
                    guard Self.isAllowedResolvedStreamURL(rawSrc), seenUrls.insert(rawSrc).inserted else { continue }
                    let height: Int
                    if rawSrc.contains("1080") {
                        height = 1080
                    } else if rawSrc.contains("360") {
                        height = 360
                    } else if rawSrc.contains("480") {
                        height = 480
                    } else {
                        height = 720
                    }
                    parsedSources.append(StarwankSource(label: "\(height)p", url: rawSrc, height: height))
                }
            }

            // Pattern 3: KVS player config (video_url, video_alt_url, etc.)
            if parsedSources.isEmpty {
                for (regex, defaultHeight) in Self.starwankKvsRegexes {
                    for match in regex.matches(in: html, options: [], range: htmlRange) where match.numberOfRanges > 1 {
                        let rawSrc = normalizedCandidateStreamURL(nsHtml.substring(with: match.range(at: 1)))
                        if Self.isAllowedResolvedStreamURL(rawSrc), seenUrls.insert(rawSrc).inserted {
                            parsedSources.append(StarwankSource(label: "\(defaultHeight)p", url: rawSrc, height: defaultHeight))
                            break
                        }
                    }
                }
            }
        }

        // Sort sources by height descending (e.g. 720p, then 360p)
        parsedSources.sort { $0.height > $1.height }

        guard let chosenSource = Self.selectProtectedSiteSource(
            from: parsedSources,
            requestedFormat: requestedFormat
        ) else {
            return nil
        }

        return StarwankExtractedMedia(
            streamURL: chosenSource.url,
            embedURL: embedURL,
            title: title,
            thumbnailURL: thumbnailURL,
            duration: duration,
            allSources: parsedSources
        )
    }

    func resolveStarwankMediaInfo(url: String, rawCookies: String? = nil, requestedFormat: String? = nil, depth: Int = 0) async -> StarwankExtractedMedia? {
        guard depth < 3 else { return nil }
        guard let (targetUrl, pageURL, html) = await protectedPageContext(
            url: url,
            rawCookies: rawCookies,
            fallbackHost: "starwank.com"
        ) else {
            return nil
        }

        // If this was an embed page and it points to empty_referrer_redirect, follow it to get multi-quality options
        if pageURL.pathComponents.contains("embed"),
           let redirectMatch = Self.starwankEmptyReferrerRegex?.firstMatch(in: html, options: [], range: NSRange(location: 0, length: html.utf16.count)),
           redirectMatch.numberOfRanges > 1,
           let swiftRange = Range(redirectMatch.range(at: 1), in: html) {
            let redirectURL = String(html[swiftRange])
            if Self.isStarwankURL(redirectURL),
               !redirectURL.contains("embed/"),
               let fullMedia = await resolveStarwankMediaInfo(url: redirectURL, rawCookies: rawCookies, requestedFormat: requestedFormat, depth: depth + 1) {
                return fullMedia
            }
        }

        return Self.parseStarwankMedia(html: html, targetUrl: targetUrl, requestedFormat: requestedFormat)
    }

    // MARK: - Pussyspace Extractor

    typealias PussyspaceSource = ProtectedSiteSource
    typealias PussyspaceExtractedMedia = ProtectedSiteExtractedMedia

    nonisolated static func isPussyspaceURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "pussyspace.com" || host.hasSuffix(".pussyspace.com")
    }

    private func isPussyspaceURL(_ urlOrHost: String) -> Bool {
        Self.isPussyspaceURL(urlOrHost)
    }

    nonisolated static func parsePussyspaceMedia(html: String, targetUrl: String, requestedFormat: String? = nil, playerHtml: String? = nil) -> PussyspaceExtractedMedia? {
        let title = Self.firstRegexCapture(in: html, regexes: pussyspaceTitleRegexes) { raw in
            let cleaned = raw
                .replacingOccurrences(of: "(?i)\\s*(\\||&#124;)\\s*pussyspace.*$", with: "", options: .regularExpression)
                .replacingOccurrences(of: "(?i)(\\s+\\b(hd|straight|sex|video)\\b|\\s*\\(\\d+\\s*min\\))+\\s*$", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .decodingHTMLEntities()
            guard !cleaned.isEmpty,
                  cleaned.lowercased() != "pussyspace",
                  cleaned.lowercased() != "pussyspace.com" else {
                return nil
            }
            return cleaned
        } ?? "PussySpace Video"
        var thumbnailURL = Self.protectedThumbnail(in: html, regexes: pussyspaceThumbRegexes)
        let duration = Self.protectedDuration(in: html, regexes: pussyspaceDurationRegexes)

        // Parse sources from playerHtml or html
        let streamContent = playerHtml ?? html
        var parsedSources: [PussyspaceSource] = []
        var seenUrls = Set<String>()

        let streamNs = streamContent as NSString
        let streamRange = NSRange(location: 0, length: streamNs.length)

        if thumbnailURL == nil {
            thumbnailURL = Self.protectedThumbnail(in: streamContent, regexes: pussyspaceThumbRegexes)
        }

        // Pattern 1: Playerjs file:"..." with [720p]url,[480p]url or url.m3u8 or url.mp4
        for regex in pussyspaceFileRegexes {
            for match in regex.matches(in: streamContent, options: [], range: streamRange) where match.numberOfRanges > 1 {
                let fileRaw = normalizedCandidateStreamURL(streamNs.substring(with: match.range(at: 1)))

                if fileRaw.contains("[") && fileRaw.contains("p]") {
                    // Split qualities like [240p]url,[480p]url,[720p]url
                    if let qRegex = Self.pussyspaceQualityRegex {
                        let qMatches = qRegex.matches(in: fileRaw, options: [], range: NSRange(location: 0, length: (fileRaw as NSString).length))
                        for qm in qMatches where qm.numberOfRanges > 2 {
                            let hStr = (fileRaw as NSString).substring(with: qm.range(at: 1))
                            let rawUrl = normalizedCandidateStreamURL((fileRaw as NSString).substring(with: qm.range(at: 2)))
                            let height = Int(hStr) ?? 720
                            if Self.isAllowedResolvedStreamURL(rawUrl), seenUrls.insert(rawUrl).inserted {
                                parsedSources.append(PussyspaceSource(label: "\(height)p", url: rawUrl, height: height))
                            }
                        }
                    }
                } else if fileRaw.contains(" or ") {
                    // Split urls like "url1.m3u8 or url2.mp4"
                    let parts = fileRaw.components(separatedBy: " or ")
                    for part in parts {
                        let trimmed = normalizedCandidateStreamURL(part)
                        guard Self.isAllowedResolvedStreamURL(trimmed), seenUrls.insert(trimmed).inserted else { continue }
                        let isHls = trimmed.contains(".m3u8") || trimmed.contains("hls")
                        let height = isHls ? 1080 : 720
                        let label = isHls ? "HLS Auto" : "\(height)p"
                        parsedSources.append(PussyspaceSource(label: label, url: trimmed, height: height))
                    }
                } else if Self.isAllowedResolvedStreamURL(fileRaw) && seenUrls.insert(fileRaw).inserted {
                    let isHls = fileRaw.contains(".m3u8") || fileRaw.contains("hls")
                    let height = isHls ? 1080 : 720
                    let label = isHls ? "HLS Auto" : "\(height)p"
                    parsedSources.append(PussyspaceSource(label: label, url: fileRaw, height: height))
                }
                if !parsedSources.isEmpty { break }
            }
            if !parsedSources.isEmpty { break }
        }

        // Pattern 2: reversebuffer URLs directly in HTML/JS
        if parsedSources.isEmpty, let bufRegex = Self.pussyspaceBufferRegex {
            let matches = bufRegex.matches(in: streamContent, options: [], range: streamRange)
            for m in matches where m.numberOfRanges > 1 {
                let rawUrl = normalizedCandidateStreamURL(streamNs.substring(with: m.range(at: 1)))
                guard Self.isAllowedResolvedStreamURL(rawUrl), seenUrls.insert(rawUrl).inserted else { continue }
                let isHls = rawUrl.contains(".m3u8") || rawUrl.contains("hls")
                let height = isHls ? 1080 : 720
                let label = isHls ? "HLS Auto" : "\(height)p"
                parsedSources.append(PussyspaceSource(label: label, url: rawUrl, height: height))
            }
        }

        parsedSources.sort { $0.height > $1.height }

        guard let chosenSource = Self.selectProtectedSiteSource(
            from: parsedSources,
            requestedFormat: requestedFormat
        ) else {
            return nil
        }

        return PussyspaceExtractedMedia(
            streamURL: chosenSource.url,
            embedURL: targetUrl,
            title: title,
            thumbnailURL: thumbnailURL,
            duration: duration,
            allSources: parsedSources
        )
    }

    func resolvePussyspaceMediaInfo(url: String, rawCookies: String? = nil, requestedFormat: String? = nil) async -> PussyspaceExtractedMedia? {
        guard let (targetUrl, pageURL, html) = await protectedPageContext(
            url: url,
            rawCookies: rawCookies,
            fallbackHost: "www.pussyspace.com"
        ) else {
            return nil
        }

        // 3. Extract player endpoint token (type and id)
        var playerHtml: String? = nil
        let nsHtml = html as NSString
        let htmlRange = NSRange(location: 0, length: nsHtml.length)
        var playerType: String? = nil
        var playerId: String? = nil

        for regex in Self.pussyspacePlayerTokenRegexes {
            if let match = regex.firstMatch(in: html, options: [], range: htmlRange),
               match.numberOfRanges > 2 {
                playerType = nsHtml.substring(with: match.range(at: 1))
                playerId = nsHtml.substring(with: match.range(at: 2))
                break
            }
        }

        // 4. Fetch player payload via POST /get/player/{playerType}/
        if let type = playerType, let id = playerId,
           !type.isEmpty,
           type.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }),
           let host = pageURL.host,
           let playerURL = URL(string: "\(pageURL.scheme ?? "https")://\(host)/get/player/\(type)/") {
            var playerReq = URLRequest(url: playerURL)
            playerReq.httpMethod = "POST"
            playerReq.timeoutInterval = 15.0
            playerReq.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
            playerReq.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            playerReq.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
            playerReq.setValue(targetUrl, forHTTPHeaderField: "Referer")
            if let raw = rawCookies, !raw.isEmpty {
                playerReq.setValue(raw, forHTTPHeaderField: "Cookie")
            }
            let formAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            let encodedId = id.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? ""
            playerReq.httpBody = "id=\(encodedId)".data(using: .utf8)

            if let (data, response) = try? await EgressBoundary.session.boundedData(for: playerReq),
               let httpResponse = response as? HTTPURLResponse,
               (200...299).contains(httpResponse.statusCode),
               let fetchedPlayer = String(data: data, encoding: .utf8) {
                playerHtml = fetchedPlayer
            }
        }

        return Self.parsePussyspaceMedia(html: html, targetUrl: targetUrl, requestedFormat: requestedFormat, playerHtml: playerHtml)
    }

    func normalizeURLForYtdlp(_ urlString: String, depth: Int = 0) -> String {
        guard depth < 3 else { return urlString }
        guard var components = URLComponents(string: urlString) else { return urlString }
        if let nested = components.queryItems?.first(where: { ["url", "u", "redirect", "target"].contains($0.name.lowercased()) })?.value,
           isBoyfriendTVURL(nested) {
            return normalizeURLForYtdlp(nested, depth: depth + 1)
        }

        guard let host = components.host?.lowercased() else { return urlString }

        // 1. BoyfriendTV normalization
        if isBoyfriendTVURL(host) {
            components.scheme = "https"
            components.queryItems = components.queryItems?.filter { item in
                let name = item.name.lowercased()
                return !Self.trackingNamesGroupA.contains(name) && !Self.trackingPrefixes.contains { name.hasPrefix($0) }
            }
            if components.queryItems?.isEmpty == true { components.queryItems = nil }

            let path = components.path
            // Extract video ID from path or query across all language/subdomain variations
            let videoId: String? = {
                if let regex = Self.boyfriendPathVideoIdRegex,
                   let match = regex.firstMatch(in: path, options: [], range: NSRange(location: 0, length: (path as NSString).length)),
                   match.numberOfRanges > 1 {
                    return (path as NSString).substring(with: match.range(at: 1))
                }
                if let queryId = components.queryItems?.first(where: { ["id", "v", "video_id"].contains($0.name.lowercased()) })?.value,
                   queryId.allSatisfy(\.isNumber), !queryId.isEmpty {
                    return queryId
                }
                return nil
            }()

            let targetHost: String
            if host.contains("boyfriendtv.com") {
                targetHost = "www.boyfriendtv.com"
            } else if host.contains("boyfriend.tv") || host == "bftv.tv" || host.hasSuffix(".bftv.tv") {
                // bftv.tv mirrors boyfriend.tv with the same video IDs; one host keeps one code path.
                targetHost = "www.boyfriend.tv"
            } else {
                targetHost = host
            }
            if let id = videoId {
                return "https://\(targetHost)/videos/\(id)/"
            }

            components.host = targetHost
            return components.url?.absoluteString ?? components.string ?? urlString
        }

        // 2. Generic Tube / Gallery / Playlist URL normalization (e.g. /playlist/123/video/slug or /album/123/video/slug)
        let path = components.path
        if let regex = Self.galleryVideoSlugRegex,
           let match = regex.firstMatch(in: path, options: [], range: NSRange(location: 0, length: (path as NSString).length)),
           match.numberOfRanges > 1 {
            let videoSlug = (path as NSString).substring(with: match.range(at: 1))
            components.path = "/videos/\(videoSlug)/"
            return components.url?.absoluteString ?? components.string ?? urlString
        } else if host.contains("thisvid"),
                  let regex = Self.singleVideoSlugRegex,
                  let match = regex.firstMatch(in: path, options: [], range: NSRange(location: 0, length: (path as NSString).length)),
                  match.numberOfRanges > 1 {
            let videoSlug = (path as NSString).substring(with: match.range(at: 1))
            components.path = "/videos/\(videoSlug)/"
            return components.url?.absoluteString ?? components.string ?? urlString
        }

        // 3. xHamster normalization
        if isXHamsterURL(host) {
            components.scheme = "https"
            components.queryItems = components.queryItems?.filter { item in
                let name = item.name.lowercased()
                return !Self.trackingNamesGroupB.contains(name) && !Self.trackingPrefixes.contains { name.hasPrefix($0) }
            }
            if components.queryItems?.isEmpty == true { components.queryItems = nil }

            if host.hasSuffix("xhamster.com") {
                components.host = "xhamster.com"
            }
            return components.url?.absoluteString ?? components.string ?? urlString
        }

        // 4. Guywh normalization
        if isGuywhURL(host) {
            components.scheme = "https"
            return components.url?.absoluteString ?? components.string ?? urlString
        }

        // 5. Eporner normalization (map localized subdomains like pl.eporner.com, de.eporner.com to www.eporner.com so yt-dlp triggers its native Eporner extractor)
        if isEpornerURL(host) {
            components.scheme = "https"
            components.host = "www.eporner.com"
            return components.url?.absoluteString ?? components.string ?? urlString
        }

        // 6. GayForFans normalization
        if isGFFURL(host) {
            components.scheme = "https"
            components.queryItems = components.queryItems?.filter { item in
                let name = item.name.lowercased()
                return !Self.trackingNamesGroupA.contains(name) && !Self.trackingPrefixes.contains { name.hasPrefix($0) }
            }
            if components.queryItems?.isEmpty == true { components.queryItems = nil }
            return components.url?.absoluteString ?? components.string ?? urlString
        }

        // 7. BestCam normalization
        if isBestCamURL(host) {
            components.scheme = "https"
            return components.url?.absoluteString ?? components.string ?? urlString
        }

        // 8. Starwank normalization
        if isStarwankURL(host) {
            components.scheme = "https"
            components.queryItems = components.queryItems?.filter { item in
                let name = item.name.lowercased()
                return !Self.trackingNamesGroupB.contains(name) && !Self.trackingPrefixes.contains { name.hasPrefix($0) }
            }
            if components.queryItems?.isEmpty == true { components.queryItems = nil }
            return components.url?.absoluteString ?? components.string ?? urlString
        }

        // 9. Pussyspace normalization
        if isPussyspaceURL(host) {
            components.scheme = "https"
            components.queryItems = components.queryItems?.filter { item in
                let name = item.name.lowercased()
                return !Self.trackingNamesGroupB.contains(name) && !Self.trackingPrefixes.contains { name.hasPrefix($0) }
            }
            if components.queryItems?.isEmpty == true { components.queryItems = nil }
            return components.url?.absoluteString ?? components.string ?? urlString
        }

        return components.string ?? urlString
    }

    private func isEpornerURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "eporner.com" || host.hasSuffix(".eporner.com")
    }

    private func isXHamsterURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        let domains = ["xhamster.com", "xhamster.desi", "xhamster.one", "xhamster2.com", "xhamster3.com", "xhcdn.com", "ahcdn.com", "xhvid.com"]
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private func isThisVidURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        return host == "thisvid.com" || host.hasSuffix(".thisvid.com")
    }

    nonisolated static func isPornhubURL(_ urlOrHost: String) -> Bool {
        let host = (URL(string: urlOrHost)?.host ?? urlOrHost).lowercased()
        let domains = ["pornhub.com", "pornhubpremium.com", "phncdn.com"]
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    nonisolated static func isUnsafeExtensionError(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("the extracted extension") && lower.contains("is unusual")
    }

    /// `--replace-in-metadata` arguments that set `field` to `value` verbatim.
    nonisolated static func metadataReplacementArgs(field: String, value: String) -> [String] {
        // REPLACE is a Python re.sub template, where only a backslash is special.
        ["--replace-in-metadata", field, #"(?s)\A.*\Z"#, value.replacingOccurrences(of: #"\"#, with: #"\\"#)]
    }

    /// Completed scratch files that hold an HLS playlist. A stream link that
    /// redirects to a playlist makes yt-dlp's HTTP downloader save the playlist
    /// text as the media file, which every postprocessor then rejects.
    nonisolated static func savedHLSPlaylists(in directory: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let marker = Data("#EXTM3U".utf8)
        return files.filter { file in
            guard file.pathExtension != "part", let handle = try? FileHandle(forReadingFrom: file) else { return false }
            defer { try? handle.close() }
            return (try? handle.read(upToCount: marker.count)) == marker
        }
    }

    /// The stream link of the requested format in yt-dlp's info JSON, else of its best format.
    nonisolated static func streamURL(fromInfoJSON data: Data?, formatId: String?) -> String? {
        guard let data, let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let formats = info["formats"] as? [[String: Any]] ?? []
        let format = formats.first { $0["format_id"] as? String == formatId } ?? formats.last
        guard let link = (format?["url"] ?? info["url"]) as? String,
              let scheme = URL(string: link)?.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return link
    }

    /// Points the download at the stream link itself, where yt-dlp sees the HLS
    /// playlist. Format ids change with the new extraction, so the selection
    /// becomes a height ceiling; page URL and title stay those of the page.
    nonisolated static func argumentsForHLSStreamRetry(_ args: [String], streamURL: String, pageURL: String,
                                                       title: String?, maxHeight: Int?) -> [String] {
        guard let separator = args.lastIndex(of: "--"), separator + 1 < args.count else { return args }
        var options = Array(args[..<separator])
        if let index = options.firstIndex(of: "--load-info-json"), index + 1 < options.count {
            options.removeSubrange(index...index + 1)
        }
        let selector = maxHeight.map { "b[height<=\($0)]/b" } ?? "b"
        if let index = options.firstIndex(of: "-f"), index + 1 < options.count {
            options[index + 1] = selector
        } else {
            options += ["-f", selector]
        }
        options += ["--add-header", "Referer:\(pageURL)"]
        options += metadataReplacementArgs(field: "webpage_url", value: pageURL)
        if let title, !title.isEmpty {
            options += metadataReplacementArgs(field: "title", value: title)
        }
        return options + ["--", streamURL]
    }

    nonisolated static func argumentsWithoutThumbnailFlags(_ args: [String]) -> [String] {
        var result: [String] = []
        var index = args.startIndex
        while index < args.endIndex {
            let arg = args[index]
            if arg == "--" {
                result.append(contentsOf: args[index...])
                break
            }
            if arg == "--embed-thumbnail" || arg == "--write-thumbnail" {
                index += 1
            } else if arg == "--convert-thumbnails" {
                index += 2
            } else {
                result.append(arg)
                index += 1
            }
        }
        return result
    }

    nonisolated static func isPhantomJSError(_ errorTextOrError: Any) -> Bool {
        let text = String(describing: errorTextOrError).lowercased()
        return text.contains("phantomjs not found") || text.contains("phantomjs")
    }

    nonisolated private static let cloudflareErrorKeywords = [
        "cloudflare", "anti-bot", "captcha", "challenge", "turnstile"
    ]

    nonisolated private static let loginRequiredErrorKeywords = [
        "sign in", "private video", "login", "members-only", "http error 401"
    ]

    nonisolated private static let accessDeniedErrorKeywords = [
        "403", "forbidden"
    ]

    private func shouldRetryWithBrowserCookies(
        error: Error,
        url: String,
        usingBrowserCookies: Bool,
        forceBrowserCookies: Bool,
        browserCookieSource: String? = nil
    ) -> Bool {
        // Same browser choice as appendCookieArgs, so the retry really adds browser cookies.
        let selectedBrowser = browserCookieSource != nil
            ? Self.validatedBrowserCookieSource(browserCookieSource)
            : configuredBrowserCookieSource()
        guard !(error is CancellationError), !Task.isCancelled,
              usesBrowserTransport(url), !isEpornerURL(url),
              !usingBrowserCookies, !forceBrowserCookies,
              let browser = selectedBrowser, !isCookieDenied(browser: browser, url: url) else { return false }
        let message = Self.keywordMatchableErrorText(String(describing: error))
        return message.containsAny(["403", "401", "sign in", "login", "cloudflare", "challenge"])
    }

    private func mapSiteSpecificError(
        _ error: Error,
        url: String,
        browserCookieSource: String? = nil
    ) -> Error {
        let errString = "\(error)"
        let lowerErr = Self.keywordMatchableErrorText(errString)
        let configuredBrowser = Self.validatedBrowserCookieSource(browserCookieSource) ?? configuredBrowserCookieSource()

        if (configuredBrowser == "safari" || configuredBrowser == nil) && isSafariPermissionError(errString) {
            return YtdlpError.safariCookiesFullDiskAccessRequired
        }

        if Self.isPhantomJSError(errString) {
            return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_the_site_presented_an_anti"))
        }

        if isBoyfriendTVURL(url) {
            if let siteError = error as? YtdlpError {
                switch siteError {
                case .cloudflareBlocked, .protectedSiteLoginRequired, .protectedSiteNeedsBrowserCookies, .safariCookiesFullDiskAccessRequired, .downloadFailed:
                    return siteError
                default: break
                }
            }
            if lowerErr.containsAny(Self.cloudflareErrorKeywords) {
                return YtdlpError.cloudflareBlocked
            }
            if Self.isVideoUnavailableError(lowerErr) {
                return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_this_video_is_unavailable_private"))
            }
            if lowerErr.containsAny(Self.loginRequiredErrorKeywords) {
                if configuredBrowser == nil {
                    return YtdlpError.protectedSiteNeedsBrowserCookies
                } else {
                    return YtdlpError.protectedSiteLoginRequired
                }
            }
            if lowerErr.containsAny(Self.accessDeniedErrorKeywords) {
                return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_the_protected_site_denied_access_2"))
            }
            if lowerErr.contains("unsupported url") {
                return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_could_not_extract_a_media"))
            }
            return error
        }

        if isRecuURL(url) {
            if let siteError = error as? YtdlpError {
                switch siteError {
                case .cloudflareBlocked, .safariCookiesFullDiskAccessRequired, .downloadFailed:
                    return siteError
                default: break
                }
            }
            if lowerErr.containsAny(Self.cloudflareErrorKeywords) || lowerErr.containsAny(Self.accessDeniedErrorKeywords) {
                return YtdlpError.cloudflareBlocked
            }
            if lowerErr.contains("unsupported url") {
                return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_could_not_resolve_this_protected"))
            }
        }

        if isGayPornTubeURL(url) {
            if lowerErr.containsAny(Self.cloudflareErrorKeywords) {
                return YtdlpError.cloudflareBlocked
            }
            if lowerErr.contains("unsupported url") {
                return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_could_not_resolve_the_protected"))
            }
            if lowerErr.containsAny(Self.accessDeniedErrorKeywords) {
                return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_the_protected_site_denied_access_3"))
            }
        }

        if isGFFURL(url) {
            if lowerErr.containsAny(Self.cloudflareErrorKeywords) {
                return YtdlpError.cloudflareBlocked
            }
            if Self.isVideoUnavailableError(lowerErr) {
                return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_this_video_is_unavailable_private"))
            }
            if lowerErr.containsAny(Self.accessDeniedErrorKeywords) {
                return YtdlpError.cloudflareBlocked
            }
            return error
        }

        if isStarwankURL(url) {
            if lowerErr.containsAny(Self.cloudflareErrorKeywords) {
                return YtdlpError.cloudflareBlocked
            }
            if lowerErr.contains("unsupported url") {
                return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_could_not_resolve_this_starwank"))
            }
            if lowerErr.containsAny(Self.accessDeniedErrorKeywords) {
                return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_starwank_denied_access_http_the"))
            }
        }

        if isPussyspaceURL(url) {
            if lowerErr.containsAny(Self.cloudflareErrorKeywords) {
                return YtdlpError.cloudflareBlocked
            }
            if lowerErr.contains("unsupported url") {
                return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_could_not_resolve_this_pussyspace"))
            }
            if lowerErr.containsAny(Self.accessDeniedErrorKeywords) {
                return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_pussyspace_denied_access_http_the"))
            }
        }

        let parsedHost = (URL(string: url)?.host ?? url).lowercased()
        let isYouTube = parsedHost == "youtube.com" || parsedHost.hasSuffix(".youtube.com") || parsedHost == "youtu.be" || parsedHost.hasSuffix(".youtu.be")
        if isYouTube,
           lowerErr.containsAny(["403", "sign in", "login_required"]) || DefaultYtdlpProcessRunner.mentionsBot(errString),
           configuredBrowser == nil {
            return YtdlpError.downloadFailed(LanguageService.s("ytdlp_err_youtube_requires_authentication_or_browser"))
        }

        return error
    }

    /// Lowercased error text with URLs and the "[extractor] <id>:" prefix removed.
    /// Keyword checks must not match the video's own URL or slug: the generic id is
    /// the page slug (e.g. "gym-challenge-1403" would read as a 403 challenge).
    nonisolated static func keywordMatchableErrorText(_ text: String) -> String {
        text
            .replacingOccurrences(of: #"https?://[^\s\"]+"#, with: "[URL]", options: .regularExpression)
            .replacingOccurrences(of: #"(\[[\w:-]+\]) [^\s:]+:"#, with: "$1 [id]:", options: .regularExpression)
            .lowercased()
    }

    private func isRangeError(_ text: String) -> Bool {
        let lower = Self.keywordMatchableErrorText(text)
        if lower.range(of: #"\b416\b"#, options: .regularExpression) != nil || lower.contains("requested range not satisfiable") {
            return true
        }
        if lower.contains("byte range") || lower.contains("byte ranges") {
            return true
        }
        if lower.contains("range header not supported") ||
           lower.contains("range request not supported") ||
           lower.contains("does not support range") ||
           lower.contains("server does not support ranges") {
            return true
        }
        // Certain CDNs reject HTTP byte-range slicing with HTTP 500 Internal Server Error.
        // When chunking is active, stripping chunk size resolves the server error.
        if lower.contains("http error 500") || lower.contains("internal server error") {
            return true
        }
        return false
    }

    nonisolated static func isTransientNetworkError(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("http error 500") ||
               lower.contains("http error 502") ||
               lower.contains("http error 503") ||
               lower.contains("http error 504") ||
               lower.contains("internal server error") ||
               lower.contains("bad gateway") ||
               lower.contains("service unavailable") ||
               lower.contains("gateway timeout") ||
               lower.contains("connection refused") ||
               lower.contains("failed to establish a new connection") ||
               lower.contains("connection reset") ||
               lower.contains("no route to host") ||
               lower.contains("network is unreachable") ||
               lower.contains("operation timed out") ||
               lower.contains("read timed out") ||
               lower.contains("socket timed out") ||
               lower.contains("timed out") ||
               lower.contains("broken pipe") ||
               lower.contains("nodename nor servname provided") ||
               lower.contains("temporary failure in name resolution") ||
               lower.contains("remote end closed connection without response") ||
               lower.contains("connection aborted") ||
               lower.contains("connection closed") ||
               lower.contains("unexpected eof") ||
               lower.contains("tls handshake failed")
    }

    private func isTransientServerError(_ text: String) -> Bool {
        Self.isTransientNetworkError(text)
    }

    nonisolated static func removeImpersonation(from args: inout [String]) {
        var index = 0
        while index + 1 < args.count {
            if args[index] == "--extractor-args" && args[index + 1].hasPrefix("generic:impersonate") {
                args.removeSubrange(index...(index + 1))
            } else {
                index += 1
            }
        }
    }

    /// Whether `args` sets `option` as `--opt value`, `--opt=value` or its short form (`-N 16`, `-N16`).
    nonisolated static func setsOption(_ args: [String], _ option: String, short: String? = nil) -> Bool {
        args.contains { arg in
            arg == option || arg.hasPrefix(option + "=")
                || (short.map { arg == $0 || (arg.hasPrefix($0) && arg.dropFirst($0.count).first?.isNumber == true) } ?? false)
        }
    }

    /// The user's advanced arguments come earlier in `args`, and yt-dlp keeps an
    /// option's last value: a default the user already set is left out.
    nonisolated static func appendDefaultOption(_ option: String, _ value: String, short: String? = nil, to args: inout [String]) {
        if !setsOption(args, option, short: short) { args.append(contentsOf: [option, value]) }
    }

    /// A site's pacing limit wins over Siphon's default and the user's value alike.
    nonisolated static func capOption(_ option: String, _ value: String, short: String? = nil, in args: inout [String]) {
        if let index = args.lastIndex(of: option), index + 1 < args.count {
            args[index + 1] = value
        }
        // A short or `=` form (`-N 16`) escapes the in-place edit; a later value still wins.
        if setsOption(args.filter { $0 != option }, option, short: short) {
            args.append(contentsOf: [option, value])
        }
    }

    private func appendSiteSpecificArgs(for url: String, options: DownloadOptions? = nil, mediaInfo: MediaInfo? = nil, rawUserAgent: String? = nil, to args: inout [String]) {
        let lowerUrl = url.lowercased()
        let parsedHost = (URL(string: url)?.host ?? url).lowercased()
        let isYouTube = parsedHost == "youtube.com" || parsedHost.hasSuffix(".youtube.com") || parsedHost == "youtu.be" || parsedHost.hasSuffix(".youtu.be")
        let isThisVid = isThisVidURL(parsedHost)
        let isXHamster = isXHamsterURL(parsedHost)
        let isBoyfriendTV = isBoyfriendTVURL(parsedHost) ||
                            parsedHost == "cdn.boyfriend.tv" || parsedHost.hasSuffix(".boyfriend.tv") ||
                            parsedHost == "cdn.boyfriendtv.com" || parsedHost.hasSuffix(".boyfriendtv.com")
        let isRecu = isRecuURL(parsedHost)
        let isPrivacy = isPrivacyURL(parsedHost)
        let isBeeg = isBeegURL(parsedHost) || parsedHost == "video.beeg.com" || parsedHost.hasSuffix(".beeg.com")
        let isEporner = isEpornerURL(parsedHost)
        let isPornhub = Self.isPornhubURL(parsedHost) || Self.isPornhubURL(url)

        // Retries, socket timeouts & performance optimization flags
        // User arguments (earlier in `args`) win over these defaults; the site
        // pacing rules below still cap retries, workers and retry sleep.
        Self.appendDefaultOption("--retries", "10", short: "-R", to: &args)
        Self.appendDefaultOption("--fragment-retries", "10", to: &args)
        // yt-dlp retries immediately by default, so a 429/503 burst uses up
        // every retry in a second.
        if !Self.setsOption(args, "--retry-sleep") {
            args.append(contentsOf: ["--retry-sleep", "http:exp=1:20", "--retry-sleep", "fragment:exp=1:20"])
        }
        let isVPN = NetworkEnvironmentService.shared.isVPNActive
        let socketTimeout = isVPN ? "30" : "15"
        Self.appendDefaultOption("--socket-timeout", socketTimeout, to: &args)
        if !NetworkEnvironmentService.shared.supportsIPv6 && !args.contains("-4") && !args.contains("--force-ipv4") {
            args.append("--force-ipv4")
        }
        args.append("--no-mtime")

        let browserSource: String? = {
            if let idx = args.firstIndex(of: "--cookies-from-browser"), idx + 1 < args.count {
                return Self.validatedBrowserCookieSource(args[idx + 1])
            }
            return Self.validatedBrowserCookieSource(options?.browserCookieSource)
                ?? configuredBrowserCookieSource()
        }()
        let isSafari = browserSource == "safari"
        let isFirefox = browserSource == "firefox"

        if !isYouTube {
            if let exactUA = (rawUserAgent ?? options?.rawUserAgent)?.trimmingCharacters(in: .whitespacesAndNewlines), !exactUA.isEmpty {
                args.append(contentsOf: ["--user-agent", exactUA])
                args.append(contentsOf: ["--add-header", "Accept-Language:en-US,en;q=0.9"])
                if !isPornhub {
                    args.append(contentsOf: [
                        "--extractor-args",
                        "generic:impersonate=\(recuImpersonationTarget(rawUserAgent: exactUA, browserCookieSource: browserSource))"
                    ])
                }
            } else if isFirefox {
                // When recovery intentionally drops the raw browser UA, keep the
                // request fingerprint coherent with the explicit Firefox cookie source.
                args.append(contentsOf: ["--add-header", "Accept-Language:en-US,en;q=0.9"])
                if !isPornhub {
                    args.append(contentsOf: ["--extractor-args", "generic:impersonate=firefox:macos"])
                }
            } else if isSafari {
                let safariUA = Self.safariUserAgent
                Self.appendDefaultOption("--user-agent", safariUA, to: &args)
                args.append(contentsOf: ["--add-header", "Accept-Language:en-US,en;q=0.9"])
                if !isPornhub {
                    args.append(contentsOf: ["--extractor-args", isBoyfriendTV ? "generic:impersonate=safari" : "generic:impersonate"])
                }
            } else {
                // Common modern browser headers & Cloudflare extraction options
                let defaultUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
                let secChUa = "\"Chromium\";v=\"126\", \"Google Chrome\";v=\"126\", \"Not-A.Brand\";v=\"99\""

                // Anti-bot flags for Cloudflare & rate limits
                Self.appendDefaultOption("--user-agent", defaultUA, to: &args)
                args.append(contentsOf: ["--add-header", "Sec-Ch-Ua:\(secChUa)"])
                args.append(contentsOf: ["--add-header", "Sec-Ch-Ua-Mobile:?0"])
                args.append(contentsOf: ["--add-header", "Sec-Ch-Ua-Platform:\"macOS\""])
                args.append(contentsOf: ["--add-header", "Accept-Language:en-US,en;q=0.9"])
                if !isPornhub {
                    args.append(contentsOf: ["--extractor-args", isBoyfriendTV ? "generic:impersonate=chrome" : "generic:impersonate"])
                }
            }
            if isPornhub {
                Self.removeImpersonation(from: &args)
            }
        }

        let isFragmented: Bool
        if let info = mediaInfo, let opts = options {
            isFragmented = info.isSelectedFormatFragmented(options: opts)
        } else if let info = mediaInfo {
            isFragmented = info.isFragmented
        } else {
            isFragmented = lowerUrl.contains(".m3u8") ||
                lowerUrl.contains(".mpd") ||
                isBoyfriendTV ||
                isRecu ||
                isPrivacy ||
                isXHamster
        }

        // Universal baseline transport optimization:
        // 1. 10M HTTP chunking: enables multi-megabyte Range chunks across CDNs/hosts to bypass single-stream connection throttling.
        //    Safe because runDownloadProcess automatically catches Range-incompatible servers and retries as continuous stream.
        //    Excluded for Eporner CDNs which return HTTP 500 on chunk slicing.
        // 2. 64K buffer size: minimizes read/write syscall overhead compared to default 1KB/16KB buffers.
        // Signed, rate-limited segments should each use one request; splitting a
        // large segment into Range chunks consumes additional server allowance.
        if !isEporner && !isRecu && !isPrivacy {
            Self.appendDefaultOption("--http-chunk-size", "10M", to: &args)
        }
        Self.appendDefaultOption("--buffer-size", "64K", to: &args)

        // Adaptive rate-throttling recovery:
        // YouTube and ThisVid throttle video streams aggressively and require active rate monitoring & re-extraction.
        // Scoped specifically to prevent false-positive re-extractions on slow connections for other domains.
        if isYouTube || isThisVid {
            Self.appendDefaultOption("--throttled-rate", "100K", to: &args)
        }

        if isFragmented {
            Self.appendDefaultOption("--concurrent-fragments", "8", short: "-N", to: &args)
        }

        if isBoyfriendTV && !isSafari && !isFirefox {
            if let uaIdx = args.lastIndex(of: "--user-agent") {
                args[uaIdx + 1] = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
            } else {
                args.append(contentsOf: ["--user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"])
            }
        }
        if isBoyfriendTV {
            let baseDomain = (parsedHost.contains("boyfriendtv.com") || lowerUrl.contains("boyfriendtv.com")) ? "https://www.boyfriendtv.com" : "https://www.boyfriend.tv"
            args.append(contentsOf: ["--add-header", "Origin:\(baseDomain)"])
            args.append(contentsOf: ["--add-header", "Accept:*/*"])
            let referer = lowerUrl.contains("/embed/") ? url : "\(baseDomain)/"
            args.append(contentsOf: ["--add-header", "Referer:\(referer)"])
            // Native HLS honors -N (set below) and yt-dlp's encryption checks;
            // FFmpeg fetched one segment at a time. The live-HLS retry still
            // switches to FFmpeg when the native downloader cannot handle a stream.
            args.append(contentsOf: ["--hls-use-mpegts"])
        } else if isRecu {
            Self.appendCORSFetchHeaders(origin: "https://recu.me", referer: url, to: &args)
            // Recu's CDN serves about one segment per second per client and answers
            // parallel requests with 429, so extra fragment workers only add retries.
            Self.capOption("--concurrent-fragments", "1", short: "-N", in: &args)
        } else if isPrivacy {
            let origin = URL(string: url).flatMap { Self.siteRootURL(of: $0)?.absoluteString } ?? "https://privacy.com.br"
            Self.appendCORSFetchHeaders(origin: origin, referer: url, to: &args)
        } else if isGayPornTubeURL(url) {
            args.append(contentsOf: ["--add-header", "Referer:\(url)"])
            args.append(contentsOf: ["--add-header", "Origin:https://www.gayporntube.com"])
        } else if isXHamster {
            args.append(contentsOf: ["--add-header", "Referer:https://xhamster.com/"])
            args.append(contentsOf: ["--add-header", "Origin:https://xhamster.com"])
            args.append(contentsOf: ["--hls-use-mpegts"])
        } else if isBeeg {
            args.append(contentsOf: ["--add-header", "Referer:https://beeg.com/"])
            args.append(contentsOf: ["--add-header", "Origin:https://beeg.com"])
            args.append(contentsOf: ["--hls-use-mpegts"])
        } else if isThisVid {
            args.append(contentsOf: ["--add-header", "Referer:https://thisvid.com/"])
            args.append(contentsOf: ["--add-header", "Origin:https://thisvid.com"])
            if EgressBoundary.proxyURL == nil, Self.findAria2cPath() != nil {
                args.append(contentsOf: [
                    "--downloader", "aria2c",
                    "--downloader-args", "aria2c:-s 16 -x 16 -k 1M -j 16 --min-split-size=1M --summary-interval=1"
                ])
            }
        } else if isEporner {
            args.append(contentsOf: ["--add-header", "Referer:https://www.eporner.com/"])
            args.append(contentsOf: ["--add-header", "Origin:https://www.eporner.com"])
            if EgressBoundary.proxyURL == nil, Self.findAria2cPath() != nil {
                args.append(contentsOf: [
                    "--downloader", "aria2c",
                    "--downloader-args", "aria2c:-s 16 -x 16 -k 1M -j 16 --min-split-size=1M --summary-interval=1"
                ])
            }
        } else if isGuywhURL(parsedHost) || isGuywhURL(url) || parsedHost.contains("guywh") {
            if !isSafari {
                if let uaIdx = args.lastIndex(of: "--user-agent") {
                    args[uaIdx + 1] = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
                } else {
                    args.append(contentsOf: ["--user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"])
                }
            }
            args.append(contentsOf: ["--add-header", "Referer: https://guywh.com/"])
            args.append(contentsOf: ["--add-header", "Origin: https://guywh.com"])
            args.append(contentsOf: ["--add-header", "Accept: */*"])
        } else if isGFFURL(parsedHost) || isGFFURL(url) || parsedHost.contains("gayforfans") || Self.isGFFMediaURL(url) {
            // Cloudflare on cdn.gff.network answers 403 to every curl_cffi
            // fingerprint (Safari, Chrome, any target) and 200 to yt-dlp's
            // plain client, so GayForFans never impersonates.
            Self.removeImpersonation(from: &args)
            if !isSafari {
                if let uaIdx = args.lastIndex(of: "--user-agent") {
                    args[uaIdx + 1] = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
                } else {
                    args.append(contentsOf: ["--user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"])
                }
            }
            args.append(contentsOf: ["--add-header", "Referer: https://gayforfans.com/"])
            args.append(contentsOf: ["--add-header", "Origin: https://gayforfans.com"])
            args.append(contentsOf: ["--add-header", "Accept: */*"])
            // The CDN answers segment bursts with 503. Eight workers without
            // backoff exhaust retries and skip segments; four with backoff finish
            // a 28-minute video in about 30 s. A skipped segment is a broken file.
            Self.capOption("--concurrent-fragments", "4", short: "-N", in: &args)
            args.append(contentsOf: ["--retry-sleep", "http:exp=1:8",
                                     "--retry-sleep", "fragment:exp=1:8",
                                     "--abort-on-unavailable-fragments"])
        } else if isBestCamURL(parsedHost) || isBestCamURL(url) || parsedHost.contains("sssrr.org") || parsedHost.contains("abyssplayer") || parsedHost.contains("abyss.to") {
            if !isSafari {
                if let uaIdx = args.lastIndex(of: "--user-agent") {
                    args[uaIdx + 1] = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
                } else {
                    args.append(contentsOf: ["--user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"])
                }
            }
            args.append(contentsOf: ["--add-header", "Referer: https://abyssplayer.com/"])
            args.append(contentsOf: ["--add-header", "Origin: https://abyssplayer.com"])
            args.append(contentsOf: ["--add-header", "Accept: */*"])
        } else if isStarwankURL(parsedHost) || isStarwankURL(url) || parsedHost.contains("starwank") || parsedHost.contains("fapnado") {
            if !isSafari {
                if let uaIdx = args.lastIndex(of: "--user-agent") {
                    args[uaIdx + 1] = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
                } else {
                    args.append(contentsOf: ["--user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"])
                }
            }
            args.append(contentsOf: ["--add-header", "Referer: https://starwank.com/"])
            args.append(contentsOf: ["--add-header", "Origin: https://starwank.com"])
            args.append(contentsOf: ["--add-header", "Accept: */*"])
        } else if isPussyspaceURL(parsedHost) || isPussyspaceURL(url) || parsedHost.contains("pussyspace") {
            if !isSafari {
                if let uaIdx = args.lastIndex(of: "--user-agent") {
                    args[uaIdx + 1] = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
                } else {
                    args.append(contentsOf: ["--user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"])
                }
            }
            args.append(contentsOf: ["--add-header", "Referer: https://www.pussyspace.com/"])
            args.append(contentsOf: ["--add-header", "Origin: https://www.pussyspace.com"])
            args.append(contentsOf: ["--add-header", "Accept: */*"])
        } else if lowerUrl.contains(".m3u8") || lowerUrl.contains(".mpd") {
            args.append(contentsOf: ["--hls-use-mpegts"])
            if Self.requiresHlsVariantQuery(url) {
                // This CDN's relative variant links omit the master signature.
                args.append(contentsOf: ["--extractor-args", "generic:variant_query"])
                // Encryption may be declared only in a child playlist, not the master.
                args.append("--check-formats")
            }
        } else if parsedHost == "reddit.com" || parsedHost.hasSuffix(".reddit.com") || parsedHost == "redd.it" || parsedHost.hasSuffix(".redd.it") {
            // Reddit posts hand off to the embedded host's extractor (RedGifs,
            // Imgur, YouTube). A reddit.com Referer on that host's media request
            // makes the RedGifs CDN answer 403, and Reddit's own video needs none.
        } else if let components = URLComponents(string: url), let host = components.host, !host.isEmpty, !host.contains("\r"), !host.contains("\n") {
            // Universal Referer and Origin auto-injection for anti-hotlinking CDN protection
            let scheme = components.scheme ?? "https"
            let origin = "\(scheme)://\(host)"
            let referer = "\(origin)/"
            if !Self.setsOption(args, "--referer") && !args.contains(where: { $0.hasPrefix("Referer:") }) {
                args.append(contentsOf: ["--add-header", "Referer:\(referer)"])
            }
            if !args.contains("Origin:\(origin)") && !args.contains(where: { $0.hasPrefix("Origin:") }) {
                args.append(contentsOf: ["--add-header", "Origin:\(origin)"])
            }
        }
        // Single-file CDNs here throttle each connection. aria2c, when Homebrew
        // installed it, splits the file over four connections. Scoped to https
        // so HLS (recu, GayForFans, BoyfriendTV pacing) stays native; a failure
        // falls back to the native downloader (see disableAria2c).
        let singleFileSite = playerCaptureSite(for: url) != nil || isGuywhURL(url) || isBestCamURL(url) ||
            parsedHost.contains("abyss") || parsedHost.contains("sssrr.org") ||
            isStarwankURL(url) || isPussyspaceURL(url)
        // Not under the egress boundary: yt-dlp hands aria2c the proxy, credential
        // included, as `--all-proxy` in its argv, which other processes can read.
        if singleFileSite, EgressBoundary.proxyURL == nil, !args.contains("--downloader"), Self.findAria2cPath() != nil {
            args.append(contentsOf: [
                "--downloader", "https:aria2c",
                "--downloader-args", "aria2c:-s 4 -x 4 -k 1M --min-split-size=1M --summary-interval=1"
            ])
        }

        if usesBrowserTransport(url) && !isRecu {
            refreshBrowserTransportIdentity(for: url, args: &args)
            // Smaller request bursts and bounded exponential backoff for sensitive hosts.
            // HTTP retries keep the default: they resume a single-file download after
            // a read timeout on the media CDN, and the backoff below already paces them.
            Self.capOption("--fragment-retries", "3", in: &args)
            Self.capOption("--concurrent-fragments", "2", short: "-N", in: &args)
            args.append(contentsOf: ["--extractor-retries", "2",
                                     "--retry-sleep", "http:exp=1:8",
                                     "--retry-sleep", "fragment:exp=1:8",
                                     "--retry-sleep", "extractor:exp=1:8"])
        } else if isRecu {
            args.append(contentsOf: ["--extractor-retries", "2",
                                     "--retry-sleep", "http:exp=1:8",
                                     "--retry-sleep", "fragment:exp=1:8",
                                     "--retry-sleep", "extractor:exp=1:8"])
        }
    }

    nonisolated static func requiresHlsVariantQuery(_ url: String) -> Bool {
        guard let components = URLComponents(string: url),
              let host = components.host?.lowercased(),
              host.hasSuffix(".onlyfans.com"), components.path.lowercased().hasSuffix(".m3u8") else { return false }
        let names = Set(components.queryItems?.map(\.name) ?? [])
        return names.contains("Policy") && names.contains("Signature") && names.contains("Key-Pair-Id")
    }

    static let safariUserAgent: String = {
        let safariPlist = URL(fileURLWithPath: "/Applications/Safari.app/Contents/Info.plist")
        if let data = try? Data(contentsOf: safariPlist),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let version = plist["CFBundleShortVersionString"] as? String,
           !version.isEmpty {
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(version) Safari/605.1.15"
        }
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    }()

    static var hasFullDiskAccessOverride: Bool? = nil

    static var hasFullDiskAccess: Bool {
        if let override = hasFullDiskAccessOverride {
            return override
        }
        // Advisory probe, not a query of macOS's FDA toggle: it opens the Safari cookie
        // store itself. A missing file or a different running app identity can make it
        // inconclusive.
        var lastErrno: Int32 = 0
        for file in SafariCookieReader.cookieFiles {
            let fd = Darwin.open(file.path, O_RDONLY)
            if fd >= 0 {
                Darwin.close(fd)
                return true
            }
            // Keep a denial over a later "no such file" from the fallback path.
            if lastErrno == 0 || errno != ENOENT { lastErrno = errno }
        }

        LoggerService.shared.log("[Permissions] Full Disk Access check inconclusive or denied (lastErrno=\(lastErrno))", level: .debug)
        return false
    }

    private func isCookieFailureError(_ errorOutput: String) -> Bool {
        let lower = errorOutput.lowercased()
        if lower.hasPrefix("chromium cookies:") { return true }
        if lower.contains("extracted") && lower.contains("cookies") {
            return false
        }
        // A permission error alone can be the save folder, not the browser's cookie store.
        // The error carries the output path, so a title such as "Cookie Recipe" must not
        // count: name the store by its file (Chromium "Cookies", Firefox cookies.sqlite).
        let namesCookieStore = lower.range(of: #"cookies\.sqlite|[/\\]cookies(['"\\]|$)"#,
                                           options: .regularExpression) != nil
        return (namesCookieStore && (lower.contains("operation not permitted") || lower.contains("[errno 1]") ||
                                     lower.contains("permission denied"))) ||
               lower.contains("cookies.binarycookies") ||
               (lower.contains("could not find") && lower.contains("cookies database")) ||
               lower.contains("failed to decrypt") ||
               (lower.contains("unable to extract") && lower.contains("cookies"))
    }

    private func isSafariPermissionError(_ errorOutput: String) -> Bool {
        let lower = errorOutput.lowercased()
        // Only Safari's cookie file proves it: "safari" can come from the output path,
        // and a save-folder denial must not disable Safari cookies for every site.
        guard lower.contains("cookies.binarycookies") else { return false }
        return lower.contains("operation not permitted") ||
               lower.contains("[errno 1]") ||
               lower.contains("permission denied")
    }

    nonisolated static func isVideoUnavailableError(_ lowerErr: String) -> Bool {
        (lowerErr.contains("video is unavailable") ||
         lowerErr.contains("video unavailable") ||
         lowerErr.contains("video has been removed") ||
         lowerErr.contains("video removed") ||
         lowerErr.contains("404 not found") ||
         lowerErr.contains("page not found") ||
         lowerErr.contains("http error 404")) && !lowerErr.contains("cookie")
    }

    private func stripCookieArgs(from args: [String]) -> [String] {
        var cleanArgs = args
        if let idx = cleanArgs.firstIndex(of: "--cookies-from-browser") {
            cleanArgs.remove(at: idx)
            if idx < cleanArgs.count {
                cleanArgs.remove(at: idx)
            }
        }
        return cleanArgs
    }

    /// A metadata run that never exits (a stalled CDN, a hung extractor) held
    /// the job in Fetching, and its download slot, until the user pressed Stop.
    /// Only yt-dlp processes are bounded: a site window waiting for the user
    /// (Gayteam, BoyfriendTV sign-in) is not a process and keeps its own limits.
    var metadataCommandTimeout: TimeInterval = 120

    private func runMetadataCommand(_ args: [String], timeout: TimeInterval? = nil) async throws -> String {
        let runner = processRunner
        let timeout = timeout ?? metadataCommandTimeout
        struct TimedOut: Error {}
        do {
            return try await withThrowingTaskGroup(of: String.self) { group in
                // Cancelling the run's task stops its process (the runner's
                // cancellation handler terminates the process tree).
                group.addTask { try await runner.runCommand(args) }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    throw TimedOut()
                }
                defer { group.cancelAll() }
                guard let output = try await group.next() else { throw CancellationError() }
                return output
            }
        } catch is TimedOut {
            LoggerService.shared.log("yt-dlp metadata run exceeded \(Int(timeout)) s; stopped it", level: .warning)
            throw YtdlpError.downloadFailed(LanguageService.s("metadata_timed_out"))
        }
    }

    private func runTransportCommand(_ args: [String]) async throws -> String {
        do {
            return try await runMetadataCommand(args)
        } catch {
            try Task.checkCancellation()
            guard usesBrowserTransport(args.last ?? ""),
                  case YtdlpError.commandFailed(let output) = error,
                  isTransientServerError(output) else { throw error }
            LoggerService.shared.log("Retrying transient metadata transport failure once", level: .info)
            if processRunner is DefaultYtdlpProcessRunner {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            try Task.checkCancellation()
            return try await runMetadataCommand(args)
        }
    }

    private func runCommand(_ args: [String]) async throws -> String {
        let args = EgressBoundary.applying(to: args, downloaderPath: resolvedYtdlpBinary?.path)
        try Task.checkCancellation()
        do {
            return try await runTransportCommand(args)
        } catch let error as YtdlpError {
            try Task.checkCancellation()
            let output: String
            switch error {
            case .commandFailed(let message), .downloadFailed(let message): output = message
            default: throw error
            }
            if isCookieFailureError(output), let idx = args.firstIndex(of: "--cookies-from-browser"), idx + 1 < args.count {
                let browser = args[idx + 1]
                LoggerService.shared.log("Browser cookie access failed for '\(browser)' or database missing. Checking alternative browsers...", level: .info)
                if let urlArg = args.last {
                    recordCookieDenial(browser: browser, url: urlArg, errorOutput: output)
                }

                LoggerService.shared.log(
                    "Selected browser cookie source '\(browser)' is unavailable. Retrying without browser cookies; unrelated browser profiles will not be probed.",
                    level: .info
                )
                var cleanArgs = stripCookieArgs(from: args)
                refreshBrowserTransportIdentity(for: args.last ?? "", args: &cleanArgs)
                return try await runTransportCommand(cleanArgs)
            }
            throw error
        }
    }

    private func runDownloadProcess(
        args: [String],
        saveFolder: URL,
        processController: DownloadProcessController? = nil,
        onProgress: @escaping @Sendable (Double, String?, String?) -> Void,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadProcessResult {
        let signpost = Signposts.begin("Transfer")
        defer { Signposts.end("Transfer", signpost) }
        return try await processRunner.runDownloadProcess(
            args: args,
            saveFolder: saveFolder,
            processController: processController,
            onProgress: onProgress,
            onOutput: onOutput
        )
    }

    /// Tests resolve every Application Support path under a temporary folder.
    nonisolated private static let appSupportBaseOverride: URL? = NotificationService.isRunningTests
        ? UITestLaunchMode.isolatedRoot ?? FileManager.default.temporaryDirectory.appendingPathComponent("SiphonTestAppSupport", isDirectory: true)
        : nil

    nonisolated static func getAppSupportDirectory() -> URL {
        let appSupport = appSupportBaseOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let siphonDir = appSupport.appendingPathComponent("Siphon")

        if !FileManager.default.fileExists(atPath: siphonDir.path) {
            try? FileManager.default.createDirectory(at: siphonDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: siphonDir.path)

        return siphonDir
    }

    nonisolated static let sucuriUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    var sucuriCookieResolver: ((String) async -> (name: String, value: String)?)?

    private func resolveSucuriCookie(for url: String) async -> (name: String, value: String)? {
        guard let parsedURL = URL(string: url), let host = parsedURL.host?.lowercased() else { return nil }
        if let sucuriCookieResolver { return await sucuriCookieResolver(url) }
        let sucuriDomains = ["thisvid.com"]
        guard sucuriDomains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }

        var request = URLRequest(url: parsedURL)
        request.timeoutInterval = 10.0
        request.setValue(Self.sucuriUserAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, _) = try await EgressBoundary.session.boundedData(for: request)
            guard let htmlText = String(data: data, encoding: .utf8) else { return nil }

            if htmlText.contains("sucuri_cloudproxy_js"), let regex = Self.sucuriAssignmentRegex {
                let nsRange = NSRange(htmlText.startIndex..<htmlText.endIndex, in: htmlText)
                if let match = regex.firstMatch(in: htmlText, options: [], range: nsRange),
                   let range = Range(match.range(at: 1), in: htmlText) {
                    let b64Str = String(htmlText[range])
                    if let decodedData = Data(base64Encoded: b64Str),
                       let jsCode = String(data: decodedData, encoding: .utf8) {

                        var cookieName = ""
                        var cookieValue = ""

                        if let strRegex = Self.sucuriStringLiteralRegex {
                            let jsRange = NSRange(jsCode.startIndex..<jsCode.endIndex, in: jsCode)
                            let matches = strRegex.matches(in: jsCode, options: [], range: jsRange)

                            for match in matches {
                                var matchedStr = ""
                                if let range1 = Range(match.range(at: 1), in: jsCode) {
                                    matchedStr = String(jsCode[range1])
                                } else if let range2 = Range(match.range(at: 2), in: jsCode) {
                                    matchedStr = String(jsCode[range2])
                                }

                                if matchedStr.hasPrefix("sucuri_cloudproxy_uuid_") {
                                    cookieName = matchedStr.replacingOccurrences(of: "=", with: "")
                                } else if !matchedStr.hasPrefix(";") && !matchedStr.contains("path=") && !matchedStr.contains("max-age=") && !matchedStr.contains("domain=") && !matchedStr.isEmpty && matchedStr != "reload" && matchedStr != "location" && matchedStr != "cookie" && matchedStr != "document" && matchedStr != "href" {
                                    cookieValue += matchedStr
                                }
                            }
                        }

                        if !cookieName.isEmpty && !cookieValue.isEmpty {
                            return (cookieName, cookieValue)
                        }
                    }
                }
            }
        } catch {
            LoggerService.shared.log("Error resolving Sucuri cookie: \(error)", level: .error)
        }
        return nil
    }

    // Bolt Performance Optimization: Pre-compile tracking query parameter sets and prefixes to eliminate heap allocations on every URL normalization call.
    nonisolated private static let trackingPrefixes = ["utm_"]
    nonisolated private static let trackingNamesGroupA: Set<String> = ["fbclid", "gclid", "dclid", "msclkid", "igshid", "mc_cid", "mc_eid", "ref", "source"]
    nonisolated private static let trackingNamesGroupB: Set<String> = ["from", "promo", "ref", "source", "reftag"]

    // Bolt Performance Optimization: Pre-compile static NSRegularExpression patterns to eliminate repeated pattern compilation and heap allocations on every Sucuri Cloudproxy cookie resolution call.
    nonisolated private static let sucuriAssignmentRegex = try? NSRegularExpression(pattern: "S\\s*=\\s*'([^']+)'", options: [])
    nonisolated private static let sucuriStringLiteralRegex = try? NSRegularExpression(pattern: "\"([^\"]*)\"|'([^']*)'", options: [])

    // Bolt Performance Optimization: Pre-compile static NSRegularExpression to avoid compiling pattern and heap allocations on every validation call.
    nonisolated private static let timeFrameRegex = try? NSRegularExpression(pattern: #"^\d{1,2}(?::\d{2}){0,2}(?:\.\d+)?$|^\d+(?:\.\d+)?$"#, options: [])

    nonisolated static func isValidTimeFrame(_ time: String) -> Bool {
        guard let regex = timeFrameRegex else { return false }
        let nsRange = NSRange(time.startIndex..<time.endIndex, in: time)
        return regex.firstMatch(in: time, options: [], range: nsRange) != nil
    }

    nonisolated private static let safeFormatIdCharacters =
        CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "+/[]<>=,:_-."))

    nonisolated private static let safeSubtitleLanguageCharacters =
        CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))


    nonisolated static func isSafeFormatId(_ formatId: String) -> Bool {
        guard !formatId.isEmpty, !formatId.hasPrefix("-"), formatId.count <= 128 else { return false }
        return formatId.unicodeScalars.allSatisfy { safeFormatIdCharacters.contains($0) }
    }

    nonisolated static func isSafeSubtitleLanguage(_ lang: String) -> Bool {
        guard !lang.isEmpty, !lang.hasPrefix("-"), lang.count <= 32 else { return false }
        return lang.unicodeScalars.allSatisfy { safeSubtitleLanguageCharacters.contains($0) }
    }

    nonisolated static func sanitizeFilename(_ filename: String) -> String {
        MediaFileRules.sanitizeFilename(filename)
    }

    /// yt-dlp expands environment variables in `-o` before it substitutes fields and
    /// has no escape for `$`, so a field default is what keeps a `$` in a name literal.
    nonisolated static func literalOutputTemplateText(_ text: String) -> String {
        text.replacingOccurrences(of: "$", with: "%(siphon_unset|$)s")
    }

    /// Drops `-P/--paths` and `-o/--output` (with their values) from user
    /// arguments. Siphon sets both and only accepts output inside the save
    /// folder, so an override downloads fine but the job reports failure.
    static func removingOutputLocationArguments(_ arguments: [String]) -> [String] {
        // `--netrc-cmd` runs a command like `--exec`; `--alias` can re-create any
        // dropped option under a new name.
        removingRestrictedArguments(arguments, options: [
            "-P", "--paths", "-o", "--output", "--config-locations", "--exec", "--exec-before-download",
            "--netrc-cmd", "--alias", "--enable-file-urls"
        ])
    }

    /// yt-dlp short options that take a value. In a cluster such as `-fbest`,
    /// the rest of the token after one of these is its value, not more flags.
    private static let valueTakingShortOptions: Set<Character> = ["a", "f", "o", "O", "P", "S", "r", "R", "N", "I", "u", "p", "2", "t"]

    /// Long options whose separate value is often FFmpeg arguments starting with
    /// a dash. optparse takes the next token as the value regardless, so it is
    /// never a flag cluster. List only options that always take a value.
    private static let dashValueLongOptions: Set<String> = [
        "--postprocessor-args", "--ppa", "--downloader-args", "--external-downloader-args"
    ]

    private static func removingRestrictedArguments(_ arguments: [String], options: Set<String>) -> [String] {
        let restrictedShortOptions = Set(options.filter { !$0.hasPrefix("--") }.compactMap(\.last))
        var kept: [String] = []
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            let name = String(argument.prefix { $0 != "=" })
            // `--netrc` and `--no-config` are real options of their own, not abbreviations
            // of `--netrc-cmd` and `--no-config-locations`.
            var restricted = options.contains(name) || options.contains { option in
                option.hasPrefix("--") && name.count > 2 && name != "--netrc" && name != "--no-config" && option.hasPrefix(name)
            }
            let takesNextValue = dashValueLongOptions.contains(argument) && index + 1 < arguments.endIndex
            var hasAttachedValue = argument.contains("=")
            if !argument.hasPrefix("--"), argument.hasPrefix("-") {
                // optparse accepts clustered short flags, so `-qo FILE` is `-q -o FILE`.
                var letters = argument.dropFirst()
                while let letter = letters.popFirst() {
                    if restrictedShortOptions.contains(letter) {
                        restricted = true
                        hasAttachedValue = !letters.isEmpty
                        break
                    }
                    if valueTakingShortOptions.contains(letter) { break }
                }
            }
            if argument == "--" {
                // The job owns the sole end-of-options delimiter.
                index += 1
            } else if restricted {
                LoggerService.shared.log("Ignoring a restricted additional argument.", level: .warning)
                index += !hasAttachedValue && index + 1 < arguments.endIndex && (takesNextValue || !arguments[index + 1].hasPrefix("-")) ? 2 : 1
            } else {
                let next = takesNextValue ? index + 2 : index + 1
                kept.append(contentsOf: arguments[index..<next])
                index = next
            }
        }
        return kept
    }

    /// Starts the shared egress proxy and returns its URL. Logs and rethrows when
    /// it cannot start, so boundary-enforced work never runs unproxied.
    func egressProxyURL() async throws -> String {
        do {
            let port = try await EgressProxyServer.shared.start()
            return EgressProxyServer.shared.proxyURL(port: port)
        } catch {
            LoggerService.shared.log("Egress proxy failed to start; refusing to contact external target directly: \(error.localizedDescription)", level: .error)
            throw error
        }
    }

    /// Drops proxy and executable overrides from user arguments when the public-network
    /// boundary is active, including custom downloader/postprocessor command lines.
    /// Format choices go too: Siphon's own selector is the one EgressBoundary keeps
    /// to proxied protocols, and presets or aliases can expand to another `-f`.
    static func removingProxyArguments(_ arguments: [String]) -> [String] {
        removingRestrictedArguments(arguments, options: [
            "-f", "--format", "-t", "--preset-alias", "--alias",
            "--proxy", "--geo-verification-proxy", "--downloader", "--downloader-args",
            "--external-downloader", "--external-downloader-args", "--config-locations", "--no-config-locations",
            "--exec", "--exec-before-download", "--postprocessor-args", "--ppa",
            "--use-postprocessor", "--plugin-dirs", "--js-runtimes", "--remote-components", "--ffmpeg-location",
            "--enable-file-urls", "--load-info-json"
        ])
    }

    /// Splits like a shell; `isUnterminated` is true when a quote is still open at the end.
    nonisolated static func parseArgumentStringChecked(_ argString: String) -> (args: [String], isUnterminated: Bool) {
        var args: [String] = []
        var current = ""
        var quote: Character?
        var escaping = false
        var started = false
        for char in argString {
            if escaping {
                // Inside double quotes, retain backslashes before ordinary characters.
                if quote == "\"", char != "\"", char != "\\" { current.append("\\") }
                current.append(char)
                escaping = false
            } else if char == "\\", quote != "'" {
                escaping = true
                started = true
            } else if let activeQuote = quote {
                if char == activeQuote { quote = nil } else { current.append(char) }
            } else if char == "\"" || char == "'" {
                quote = char
                started = true
            } else if char.isWhitespace {
                if started { args.append(current); current = ""; started = false }
            } else {
                current.append(char)
                started = true
            }
        }
        if escaping { current.append("\\") }
        if started { args.append(current) }
        return (args, quote != nil)
    }

    func createTempCookiesFileFromHeader(url: String, cookieHeader: String) -> URL? {
        try? SecureCookieFile.create(url: url, rawCookies: cookieHeader).detach()
    }
}

enum YtdlpError: LocalizedError {
    /// A localized failure whose `key` text has one `%@` for the underlying cause.
    static func downloadFailed(key: String, cause: Error) -> YtdlpError {
        .downloadFailed(String(format: LanguageService.s(key), cause.localizedDescription))
    }

    case notFound
    case parseError
    case noDownloadableFormats
    case commandFailed(String)
    case downloadFailed(String)
    case tooManyRequests
    case subtitleError(String)
    case cloudflareBlocked
    case ffmpegInstallationFailed(String)
    case protectedSiteNeedsBrowserCookies
    case protectedSiteLoginRequired
    case safariCookiesFullDiskAccessRequired
    case securityViolation(String)

    var errorDescription: String? {
        switch self {
        case .notFound:
            return LanguageService.s("ytdlp_err_not_found")
        case .parseError:
            return LanguageService.s("ytdlp_err_parse")
        case .noDownloadableFormats:
            return LanguageService.s("no_downloadable_formats")
        case .commandFailed(let output):
            return String(format: LanguageService.s("ytdlp_err_command_failed"), output)
        case .downloadFailed(let output):
            return output.isEmpty ? LanguageService.s("ytdlp_err_download_failed") : output
        case .tooManyRequests:
            return LanguageService.s("ytdlp_err_too_many_requests")
        case .subtitleError(let output):
            return String(format: LanguageService.s("ytdlp_err_subtitle"), output)
        case .cloudflareBlocked:
            return LanguageService.s("ytdlp_err_cloudflare")
        case .ffmpegInstallationFailed(let path):
            return String(format: LanguageService.s("ytdlp_err_ffmpeg_install"), path)
        case .protectedSiteNeedsBrowserCookies:
            return LanguageService.s("ytdlp_err_needs_browser_cookies")
        case .protectedSiteLoginRequired:
            // BoyfriendTV only. Without "Remember me", Safari never saves the site's
            // login cookie to disk, so the sign-in happens in Siphon's window.
            return LanguageService.s("ytdlp_err_login_required")
        case .safariCookiesFullDiskAccessRequired:
            return LanguageService.s("safari_fda_required")
        case .securityViolation(let message):
            return String(format: LanguageService.s("ytdlp_err_security_violation"), message)
        }
    }
}

final class ThreadSafeDataBuffer: Sendable {
    private struct State {
        var data = Data()
        var isOverflow = false
    }

    private let state = Mutex(State())
    private let maxSize: Int

    var isOverflow: Bool { state.withLock { $0.isOverflow } }

    init(maxSize: Int = 32 * 1024 * 1024) {
        self.maxSize = maxSize
    }

    /// Returns `true` if the data was accepted, `false` if the buffer is full.
    @discardableResult
    func append(_ newBytes: Data) -> Bool {
        state.withLock { state in
            guard !state.isOverflow else { return false }
            if state.data.count + newBytes.count > maxSize {
                state.isOverflow = true
                return false
            }
            state.data.append(newBytes)
            return true
        }
    }

    func getString() -> String {
        // Lossy: one invalid byte in a description must not discard the whole JSON.
        state.withLock { String(decoding: $0.data, as: UTF8.self) }
    }
}

final class StreamBuffer: Sendable {
    private let buffer = Mutex(Data())

    // Bolt Performance Optimization: Process output lines using direct zero-copy Data byte slicing
    // and byte-level \r trimming without allocating intermediate Data objects.
    // Preserves Data capacity using removeAll(keepingCapacity: true) when all lines are consumed.
    func appendAndExtractLines(_ chunk: Data) -> [String] {
        buffer.withLock { buffer in
            buffer.append(chunk)
            var lines: [String] = []

            var searchStartIndex = buffer.startIndex
            // FFmpeg statistics end in carriage returns, without a newline.
            while let newlineIndex = buffer[searchStartIndex...].firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                var lineSlice = buffer[searchStartIndex..<newlineIndex]
                searchStartIndex = newlineIndex + 1

                while lineSlice.last == 0x0D { lineSlice = lineSlice.dropLast() }
                while lineSlice.first == 0x0D { lineSlice = lineSlice.dropFirst() }

                if !lineSlice.isEmpty {
                    lines.append(String(decoding: lineSlice, as: UTF8.self))
                }
            }

            if searchStartIndex == buffer.endIndex {
                buffer.removeAll(keepingCapacity: true)
            } else if searchStartIndex > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<searchStartIndex)
            }

            // Safety bound: If continuous stream chunk exceeds 512KB without newline, extract and clear to prevent memory growth
            if buffer.count > 512 * 1024 {
                var lineSlice = buffer[...]
                while lineSlice.last == 0x0D || lineSlice.last == 0x0A { lineSlice = lineSlice.dropLast() }
                while lineSlice.first == 0x0D || lineSlice.first == 0x0A { lineSlice = lineSlice.dropFirst() }
                if !lineSlice.isEmpty {
                    lines.append(String(decoding: lineSlice, as: UTF8.self))
                }
                buffer.removeAll(keepingCapacity: true)
            }

            return lines
        }
    }

    func flush() -> [String] {
        buffer.withLock { buffer in
            var lines: [String] = []
            if !buffer.isEmpty {
                var lineSlice = buffer[...]
                while lineSlice.last == 0x0D || lineSlice.last == 0x0A { lineSlice = lineSlice.dropLast() }
                while lineSlice.first == 0x0D || lineSlice.first == 0x0A { lineSlice = lineSlice.dropFirst() }
                if !lineSlice.isEmpty {
                    lines.append(String(decoding: lineSlice, as: UTF8.self))
                }
                buffer.removeAll(keepingCapacity: true)
            }
            return lines
        }
    }
}

final class ThreadSafeOutputState: Sendable {
    // Bolt Performance Optimization: Reuse static CharacterSet to avoid repeated allocations in high-frequency progress loops
    private static let quoteCharacterSet = CharacterSet(charactersIn: "\"\'")

    private struct State {
        var finalPaths: [String] = []
        var candidatePaths: [String] = []
        var errorText: String = ""
    }

    private let state = Mutex(State())

    func addFinalPath(_ path: String) {
        let cleaned = path.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: Self.quoteCharacterSet)
        guard !cleaned.isEmpty else { return }
        state.withLock { state in
            if !state.finalPaths.contains(cleaned) {
                state.finalPaths.append(cleaned)
            }
        }
    }

    func getFinalPaths() -> [String] {
        state.withLock { $0.finalPaths }
    }

    func addCandidatePath(_ newPath: String) {
        let cleaned = newPath.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: Self.quoteCharacterSet)
        guard !cleaned.isEmpty else { return }
        state.withLock { $0.candidatePaths.append(cleaned) }
    }

    func getCandidatePaths() -> [String] {
        state.withLock { $0.candidatePaths }
    }

    func appendError(_ text: String) {
        state.withLock { state in
            state.errorText += text
            // Bound error buffer to prevent unbounded memory growth during long-running error outputs.
            // utf8.count is O(1); count walks every character on each appended line.
            if state.errorText.utf8.count > 100_000 {
                state.errorText = String(decoding: state.errorText.utf8.suffix(50_000), as: UTF8.self)
            }
        }
    }

    func getErrorText() -> String {
        state.withLock { $0.errorText }
    }
}

/// Thread-safe continuation wrapper that prevents double-resume crashes.
/// If `process.run()` throws AND the terminationHandler fires, only the first
/// resume call will go through; subsequent calls are safely ignored.
/// Resumes a non-throwing continuation once, whichever of several sources
/// (result, deadline, cancellation) comes first, even before it is attached.
final class ResumeOnce<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, Never>?
        var result: T?
        var finished = false
    }

    private let state = Mutex(State())

    func attach(_ continuation: CheckedContinuation<T, Never>) {
        let finishedResult: T? = state.withLock { state in
            if state.finished, let result = state.result { return result }
            state.continuation = continuation
            return nil
        }
        if let finishedResult { continuation.resume(returning: finishedResult) }
    }

    func resume(_ value: T) {
        let waiting: CheckedContinuation<T, Never>? = state.withLock { state in
            guard !state.finished else { return nil }
            state.finished = true
            if state.continuation == nil { state.result = value }
            return state.continuation.take()
        }
        waiting?.resume(returning: value)
    }
}

final class SafeContinuation<T: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<T, Error>?>

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = Mutex(continuation)
    }

    func resume(returning value: T) {
        continuation.withLock { $0.take() }?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        continuation.withLock { $0.take() }?.resume(throwing: error)
    }
}

enum YtdlpUpdateError: LocalizedError {
    case alreadyInProgress
    case validationFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyInProgress:
            return "A yt-dlp update is already in progress."
        case .validationFailed(let reason):
            return "yt-dlp validation failed: \(reason)"
        }
    }
}

private extension String {
    func containsAny(_ keywords: [String]) -> Bool {
        keywords.contains { self.contains($0) }
    }
}
