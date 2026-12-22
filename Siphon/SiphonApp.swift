import os
import SwiftUI
import CryptoKit
@preconcurrency import UserNotifications
import SiphonCore

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var downloadManager: DownloadManager?
    /// True when macOS opened the app as a login item ("Start in background" applies only then).
    @MainActor static private(set) var launchedAsLoginItem = false
    @MainActor static private var hasFinishedLaunching = false
    @MainActor static private var launchAction: (() -> Void)?

    /// Runs `action` once `launchedAsLoginItem` is known: the first window can appear before that.
    @MainActor static func afterLaunch(_ action: @escaping () -> Void) {
        if hasFinishedLaunching { action() } else { launchAction = action }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The launch event is current here (not yet in willFinishLaunching); login items carry keyAELaunchedAsLogInItem.
        let event = NSAppleEventManager.shared().currentAppleEvent
        Self.launchedAsLoginItem = event?.eventID == kAEOpenApplication &&
            event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        Self.hasFinishedLaunching = true
        Self.launchAction?()
        Self.launchAction = nil

        NotificationService.shared.setup()
        guard !NotificationService.isRunningTests else { return }
        Task.detached(priority: .utility) { UpdateInstaller.detachStaleUpdateImages() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(cleanupRecoveryBackups(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        cleanupRecoveryBackups(notification)
    }

    @MainActor @objc private func cleanupRecoveryBackups(_ _: Notification) {
        if UpdateInstaller.pruneRecoveryBackupsOnLaunch() {
            NSWorkspace.shared.notificationCenter.removeObserver(self,
                name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        }
    }

    @MainActor
    func handleApplicationWillTerminate(bypassTestGuard: Bool = false) {
        NSWorkspace.shared.notificationCenter.removeObserver(self,
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        guard bypassTestGuard || !NotificationService.isRunningTests else { return }
        downloadManager?.handleAppTermination()
    }

    func applicationWillTerminate(_: Notification) {
        handleApplicationWillTerminate(bypassTestGuard: false)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            // Leave the accessory policy "Start in background" set, or the window has no Dock icon or menu bar.
            sender.setActivationPolicy(.regular)
            for window in sender.windows where window.canBecomeMain {
                if window.isMiniaturized {
                    window.deminiaturize(nil)
                }
                window.makeKeyAndOrderFront(nil)
            }
        }
        return true
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        NotificationService.shared.userNotificationCenter(center, willPresent: notification, withCompletionHandler: completionHandler)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        NotificationService.shared.userNotificationCenter(center, didReceive: response, withCompletionHandler: completionHandler)
    }
}

/// A parsed `siphon://` link. Carries only the browser identifier and user agent,
/// never cookies or other credentials.
enum DeepLinkRoute: Equatable {
    case download(url: String?, isFastDownload: Bool, userAgent: String?, browserSource: String?)
    /// Any other host: bring the app forward and do nothing else.
    case other

    init(_ url: URL) {
        let host = url.host?.lowercased()
        guard host == "download" || host == "fast-download" else {
            self = .other
            return
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        func value(_ name: String) -> String? { items?.first(where: { $0.name == name })?.value }
        self = .download(
            url: value("url"),
            isFastDownload: host == "fast-download",
            userAgent: value("ua"),
            browserSource: value("browser")
        )
    }
}

@main
struct SiphonApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var downloadManager = UITestLaunchMode.makeDownloadManager()
    @StateObject private var appState = UITestLaunchMode.makeAppState()
    @StateObject private var languageService = LanguageService()
    @StateObject private var updateChecker = UpdateChecker()
    @AppStorage("startInBackground", store: UITestLaunchMode.defaults) private var startInBackground: Bool = false
    @AppStorage(UserDefaultsKeys.theme, store: UITestLaunchMode.defaults) private var theme: String = "system"
    @Environment(\.openWindow) private var openWindow
    @State private var hasAppliedBackgroundMode = false
    /// A deep link in this launch keeps "Start in background" from closing the window it needs.
    @State private var hasHandledDeepLink = false
    @State private var firstRenderSignpost: OSSignpostIntervalState? = Signposts.begin("Main window first render")

    init() {
        UITestLaunchMode.disableAppKitAutosave()
        GeistFontRegistrar.registerFonts()
        if !NotificationService.isRunningTests {
            CookieManager.purgeOrphanedTempCookieFiles()
            // Before any recovered job can restart against the same partial file.
            let support = YtdlpService.getAppSupportDirectory()
            DownloadProcessController.reapOrphanedProcesses(
                executablePaths: ["yt-dlp", "ffmpeg", "ffprobe"].map { support.appendingPathComponent($0) }
                    + ["ffmpeg", "ffprobe"].compactMap { Bundle.main.url(forResource: $0, withExtension: nil) }
            )
        }
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
                .environmentObject(downloadManager)
                .environmentObject(appState)
                .environmentObject(languageService)
                .environmentObject(updateChecker)
                .onAppear {
                    if let firstRenderSignpost {
                        Signposts.end("Main window first render", firstRenderSignpost)
                        self.firstRenderSignpost = nil
                    }
                    appDelegate.downloadManager = downloadManager
                    SiphonTheme.applyTheme(theme)
                    applyBackgroundModeIfNeeded()
                }
                .onChange(of: theme) { _, newTheme in
                    SiphonTheme.applyTheme(newTheme)
                }
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .defaultAppStorage(UITestLaunchMode.storage)
        }
        .defaultSize(width: 980, height: 620)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(String(format: languageService.s("about_app"), "Siphon")) {
                    PreferencesWindowManager.shared.showPreferencesWindow(
                        languageService: languageService,
                        updateChecker: updateChecker,
                        downloadManager: downloadManager,
                        appState: appState,
                        initialTab: .about
                    )
                }
            }
            CommandGroup(replacing: .newItem) {
                Button(languageService.s("new_download") + "…") {
                    AddDownloadWindowManager.shared.showAddDownloadWindow(downloadManager: downloadManager, appState: appState, languageService: languageService, updateChecker: updateChecker)
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            CommandGroup(replacing: .appSettings) {
                Button(languageService.s("settings") + "…") {
                    PreferencesWindowManager.shared.showPreferencesWindow(
                        languageService: languageService,
                        updateChecker: updateChecker,
                        downloadManager: downloadManager,
                        appState: appState
                    )
                }
                .keyboardShortcut(",", modifiers: .command)

                Button(languageService.s("update_ytdlp")) {
                    Task {
                        await appState.updateYtdlp(
                            using: downloadManager.ytdlpService,
                            activeExecutionCount: downloadManager.activeExecutionCount,
                            languageService: languageService
                        )
                    }
                }
                .disabled(appState.isUpdatingYtdlp || downloadManager.activeExecutionCount > 0)
            }
        }
    }

    private func applyBackgroundModeIfNeeded() {
        guard !hasAppliedBackgroundMode else { return }
        DispatchQueue.main.async {
            AppDelegate.afterLaunch {
                hasAppliedBackgroundMode = true
                if startInBackground, AppDelegate.launchedAsLoginItem, !hasHandledDeepLink {
                    NSApp.setActivationPolicy(.accessory)
                    for window in NSApp.windows where window.canBecomeMain {
                        window.close()
                    }
                } else {
                    NSApp.setActivationPolicy(.regular)
                }
            }
        }
    }

    private func handleIncomingURL(_ url: URL) {
        guard Self.isAppDeepLink(url) else { return }

        hasHandledDeepLink = true
        NSApp.setActivationPolicy(.regular)
        NSApp.bringToFront()

        switch DeepLinkRoute(url) {
        case .other:
            bringMainWindowsForward()
        case let .download(videoUrl, isFastDownload, rawUserAgent, rawBrowserSource):
            // Fast downloads each start their own job; interactive links share one sheet.
            // Taken before validation: even an invalid new link supersedes a pending one.
            let generation = isFastDownload ? nil : appState.beginInteractiveLink()
            guard let target = Self.externalDownloadTarget(from: videoUrl) else {
                rejectExternalTarget(videoUrl)
                return
            }
            admitExternalDownload(
                target,
                generation: generation,
                isFastDownload: isFastDownload,
                rawUserAgent: rawUserAgent,
                rawBrowserSource: rawBrowserSource
            )
        }
    }

    static func confirmCookieFastDownload(host: String, browser: String, languageService: LanguageService) -> Bool {
        let defaults = UITestLaunchMode.storage
        var approvedHosts = defaults.stringArray(forKey: UserDefaultsKeys.fastDownloadApprovedHosts) ?? []
        if approvedHosts.contains(host) { return true }
        let alert = NSAlert()
        alert.messageText = String(format: languageService.s("fast_download_cookie_title"), host)
        alert.informativeText = String(format: languageService.s("fast_download_cookie_body"),
                                       SupportedBrowser(rawValue: browser)?.displayName ?? browser)
        alert.addButton(withTitle: languageService.s("download"))
        alert.addButton(withTitle: languageService.s("cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(format: languageService.s("fast_download_cookie_always"), host)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        if alert.suppressionButton?.state == .on {
            approvedHosts.append(host)
            defaults.set(approvedHosts, forKey: UserDefaultsKeys.fastDownloadApprovedHosts)
        }
        return true
    }

    /// Only the main window: Settings, Debug Log and Add Download keep their own state.
    private func bringMainWindowsForward() {
        let mainWindows = NSApp.windows.filter { $0.identifier == NSUserInterfaceItemIdentifier("SiphonMainWindow") }
        if mainWindows.isEmpty {
            openWindow(id: "main")
            return
        }
        for window in mainWindows {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// Schemes are case-insensitive (RFC 3986), and macOS opens `SIPHON://` here too.
    static func isAppDeepLink(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "siphon"
    }

    /// Syntax check only; the public-network boundary is checked by `admitExternalDownload`.
    static func externalDownloadTarget(from rawValue: String?) -> (raw: String, url: URL)? {
        guard let raw = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.contains("\r") && !raw.contains("\n") && !raw.contains("\0"),
              let normalized = DownloadURLValidator.normalizedWebURL(raw),
              let url = URL(string: normalized),
              let host = url.host, !host.isEmpty else { return nil }
        return (normalized, url)
    }

    /// An in-app alert, so the user sees it with notifications off. It names no host,
    /// because any web page can choose that text.
    private func rejectExternalTarget(_ rawValue: String?) {
        LoggerService.shared.log(
            "Rejected external download target outside the public network boundary: \(LoggerService.sanitizeURLForLog(rawValue ?? "<missing>"))",
            level: .warning
        )
        appState.externalLinkRejected = true
        bringMainWindowsForward()
    }

    private func admitExternalDownload(
        _ target: (raw: String, url: URL),
        generation: Int?,
        isFastDownload: Bool,
        rawUserAgent: String?,
        rawBrowserSource: String?
    ) {
        // The target policy resolves DNS, which can block for seconds on a slow
        // or unreachable resolver. Keep that off the main actor.
        Task { @MainActor in
            let targetURL = target.url
            let isAllowed = await Task.detached(priority: .userInitiated) {
                ExternalDownloadTargetPolicy.isAllowed(targetURL)
            }.value
            // First, so an older link's failure never reads as the newer link failing.
            if let generation, !appState.isCurrentInteractiveLink(generation) {
                LoggerService.shared.log("Ignored an external download link superseded by a newer one.", level: .info)
                return
            }
            guard isAllowed else {
                rejectExternalTarget(target.raw)
                return
            }
            acceptExternalDownload(
                rawVideoUrl: target.raw,
                targetURL: target.url,
                isFastDownload: isFastDownload,
                rawUserAgent: rawUserAgent,
                rawBrowserSource: rawBrowserSource
            )
        }
    }

    private func acceptExternalDownload(
        rawVideoUrl: String,
        targetURL: URL,
        isFastDownload: Bool,
        rawUserAgent: String?,
        rawBrowserSource: String?
    ) {
        // Never accept browser credential values through a custom URL. The extension
        // sends only a browser identifier; Siphon asks yt-dlp to read that browser's
        // cookie store directly, preserving the browser's original cookie metadata.
        let sanitizedBrowserSource = AppState.normalizedBrowserCookieSource(rawBrowserSource)
        let sanitizedUserAgent: String? = {
            guard let userAgent = rawUserAgent?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !userAgent.isEmpty,
                  userAgent.count <= 1024,
                  !userAgent.contains("\r"),
                  !userAgent.contains("\n"),
                  !userAgent.contains("\0") else { return nil }
            return userAgent
        }()

        // First, so the Add Download window opened below ends up in front.
        bringMainWindowsForward()

        if isFastDownload {
            // Any web page can open a fast-download link, so reading browser cookies
            // for a host needs the user's consent once. Without a browser in the link,
            // yt-dlp still reads the configured default, so that counts too.
            if let browser = sanitizedBrowserSource ?? downloadManager.ytdlpService.configuredBrowserCookieSource(),
               !Self.confirmCookieFastDownload(host: targetURL.host?.lowercased() ?? "", browser: browser, languageService: languageService) {
                return
            }
            // Hand the session straight to the job. Going through AppState's shared
            // deep-link state would overwrite the session and external-target marker
            // of an Add Download sheet that is still open.
            downloadManager.quickDownload(
                url: rawVideoUrl,
                rawCookies: nil,
                rawUserAgent: sanitizedUserAgent,
                browserCookieSource: sanitizedBrowserSource,
                enforcePublicNetworkBoundary: true
            )
            appState.selectedNavItem = .downloading
            appState.showAddDownloadSheet = false
        } else {
            appState.setBrowserSession(
                for: targetURL,
                rawCookies: nil,
                rawUserAgent: sanitizedUserAgent,
                browserCookieSource: sanitizedBrowserSource
            )
            appState.setExternalTarget(rawVideoUrl)
            appState.urlToDownload = rawVideoUrl
            // Open the window here rather than through `showAddDownloadSheet`: only a live
            // ContentView observes that flag, and none may exist after the DNS check (window
            // closed meanwhile), which would drop the link and leave the flag stuck at true.
            AddDownloadWindowManager.shared.showAddDownloadWindow(downloadManager: downloadManager, appState: appState, languageService: languageService, updateChecker: updateChecker)
        }
    }
}
