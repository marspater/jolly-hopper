//
//  RecentDownloadRowView.swift
//  Siphon
//

import SwiftUI
import SiphonCore

struct RecentDownloadRowView: View {
    @ObservedObject var download: Download
    @EnvironmentObject var downloadManager: DownloadManager
    @EnvironmentObject var languageService: LanguageService
    @EnvironmentObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered: Bool = false
    @State private var primaryFileIsPresent: Bool?
    @State private var activationCount = 0

    init(download: Download) {
        self.download = download
    }

    var body: some View {
        HStack(alignment: .center, spacing: SiphonTheme.spacing12) {
            thumbnailView

            HStack(alignment: .center, spacing: SiphonTheme.spacing12) {
                metadataView
                formatPillsView
                    .fixedSize(horizontal: true, vertical: false)
                statusLabelView
                    .frame(width: 136, alignment: .trailing)
            }
            .accessibilityElement(children: .combine)

            // History uses folder + remove; live work uses the same trailing
            // column for Pause/Resume so actions stay aligned across states.
            HStack(spacing: SiphonTheme.spacing8) {
                Group {
                    if canRemoveFromHistory {
                        primaryActionView
                    } else {
                        Color.clear.accessibilityHidden(true)
                    }
                }
                .frame(width: 24, height: 24)
                Group {
                    if canRemoveFromHistory {
                        removeActionView
                    } else {
                        primaryActionView
                    }
                }
                .frame(width: 24, height: 24)
            }
        }
        .padding(.horizontal, SiphonTheme.spacing14)
        .padding(.vertical, 8)
        .background(
            SiphonTheme.cardBackground(cornerRadius: SiphonTheme.radiusCard, isHovered: isHovered)
        )
        .overlay(
            SiphonTheme.cardBorder(
                cornerRadius: SiphonTheme.radiusCard,
                isHovered: isHovered,
                accentColor: activeTint
            )
        )
        .siphonCardHover(isHovered: isHovered, tint: activeTint ?? .clear)
        .task(id: FilePresenceCheck(path: download.primaryFilePath, activation: activationCount)) {
            let path = download.primaryFilePath
            let present = await FilePresenceCheck.fileIsPresent(at: path)
            // A late answer must not overwrite a newer check or another file's state.
            guard !Task.isCancelled, download.primaryFilePath == path else { return }
            primaryFileIsPresent.storePresence(present)
        }
        .onChange(of: download.primaryFilePath) {
            // Another file: unknown until its check returns.
            primaryFileIsPresent = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            activationCount += 1
        }
        .onHover { hovering in
            withAnimation(SiphonAnimation.hoverSpring) {
                isHovered = hovering
            }
        }
        .onTapGesture(count: 2) {
            if download.status == .fileExists || primaryFileIsPresent != false {
                downloadManager.openDownload(download)
            }
        }
    }

    /// Only in-flight rows are tinted. Finished rows stay neutral (no colored
    /// border, no glow); the status label already says how they ended.
    private var activeTint: Color? {
        switch download.status {
        case .downloading, .fetching, .processing: return SiphonTheme.statusDownloading
        case .queued, .paused: return SiphonTheme.statusQueued
        case .completed, .failed, .stopped, .fileExists: return nil
        }
    }

    private var canRemoveFromHistory: Bool {
        switch download.status {
        case .completed, .failed, .stopped, .fileExists: return true
        default: return false
        }
    }

    // MARK: - Subviews

    /// Signed poster links (Recu's) expire, so a finished download falls back to its file.
    @ViewBuilder
    private var fileThumbnail: some View {
        if let filePath = download.primaryFilePath, primaryFileIsPresent != false {
            DownloadRowView.FileThumbnailView(
                fileURL: filePath,
                isHDR: download.diagnostics.hdrSummary != nil || download.mediaInfo?.firstHDRSummary != nil
            )
                .frame(width: 54, height: 36)
        } else {
            Image(systemName: "play.rectangle.fill")
                .font(.system(size: 16))
                .foregroundColor(.secondary.opacity(0.6))
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var thumbnailView: some View {
        ZStack {
            RoundedRectangle(cornerRadius: SiphonTheme.radiusSmall, style: .continuous)
                .fill(Color.primary.opacity(SiphonTheme.Opacity.fillPlaceholder))
                .frame(width: 54, height: 36)

            if let thumb = download.thumbnailURL {
                ThumbnailImage(url: thumb) { image in
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 54, height: 36)
                        .clipped()
                } placeholder: {
                    fileThumbnail
                }
            } else {
                fileThumbnail
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: SiphonTheme.radiusSmall, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: SiphonTheme.radiusSmall, style: .continuous)
                .stroke(Color.primary.opacity(SiphonTheme.Opacity.borderHairline), lineWidth: 1)
        )
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var metadataView: some View {
        VStack(alignment: .leading, spacing: 3) {
            let displayTitle = download.displayTitle
            Text(displayTitle)
                .font(.siphonSecondaryMedium)
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(displayTitle)

            HStack(spacing: 6) {
                if download.sourceDomain == "YouTube" {
                    Circle()
                        .fill(SiphonTheme.sourceYouTube)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
                Text(download.sourceDomain)
                    .font(.siphonMetadata)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(download.sourceDomain)
            }
        }
        .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
        .layoutPriority(1)
    }

    @ViewBuilder
    private var formatPillsView: some View {
        HStack(spacing: 4) {
            SiphonTagBadge(text: download.options.fileType.rawValue, isMonospaced: true)

            if let res = download.options.videoResolution {
                let resText: String = {
                    switch res {
                    case .r2160p: return "4K"
                    case .r1440p: return "1440p"
                    case .r1080p: return "1080p"
                    case .r720p: return "720p"
                    case .r480p: return "480p"
                    case .r360p: return "360p"
                    case .r240p: return "240p"
                    case .best: return languageService.s("res_best")
                    case .worst: return languageService.s("res_worst")
                    }
                }()
                SiphonTagBadge(text: resText, isMonospaced: true)
            }
        }
    }

    @ViewBuilder
    private var statusLabelView: some View {
        switch download.status {
        case .downloading:
            let rawProgress = download.progress
            let safeProgress = rawProgress.isNaN ? 0.0 : max(0.0, min(1.0, rawProgress))
            let percentText = "\(Int(safeProgress * 100))%"

            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 4) {
                    Text(languageService.s("downloading"))
                        .font(.siphonMetadataMedium)
                        .foregroundColor(SiphonTheme.statusForeground(for: .downloading, colorScheme: colorScheme))
                    Text(percentText)
                        .font(.siphonMetadataMonoSemibold)
                        .foregroundColor(.primary)
                }

                LinearProgressBar(value: safeProgress)
                    .frame(width: 80)
                    .accessibilityHidden(true)
            }
        case .fetching, .processing:
            HStack(spacing: 6) {
                Text(download.status.title(lang: languageService))
                    .font(.siphonMetadataMedium)
                    .foregroundColor(SiphonTheme.statusForeground(for: download.status, colorScheme: colorScheme))
                    .lineLimit(1)
                SiphonSpinner(size: 12, color: SiphonTheme.statusForeground(for: download.status, colorScheme: colorScheme), lineWidth: 1.8)
                    .frame(width: 14, height: 14)
                    .accessibilityHidden(true)
            }
        case .queued:
            statusLabel(languageService.s("queued"), icon: "clock.fill", status: .queued)
        case .paused:
            statusLabel(download.status.title(lang: languageService), icon: "pause.circle.fill", status: .paused)
        case .completed:
            statusLabel(languageService.s("completed"), icon: "checkmark.circle.fill", status: .completed)
        case .failed:
            statusLabel(languageService.s("failed"), icon: "exclamationmark.circle.fill", status: .failed)
        case .stopped:
            statusLabel(download.status.title(lang: languageService), icon: "stop.circle.fill", status: .stopped)
        case .fileExists:
            statusLabel(download.status.title(lang: languageService), icon: "doc.on.doc.fill", status: .fileExists)
        }
    }

    private func statusLabel(_ text: String, icon: String, status: DownloadStatus) -> some View {
        let color = SiphonTheme.statusForeground(for: status, colorScheme: colorScheme)
        return HStack(spacing: 6) {
            Text(text)
                .font(.siphonMetadataMedium)
                .foregroundColor(color)
                .lineLimit(1)
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundColor(color)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var primaryActionView: some View {
        if download.requiresAdvancedArgumentsReview {
            Button {
                // Open the page that lists this job and its review callout.
                switch download.status {
                case .failed, .stopped: appState.selectedNavItem = .failed
                case .fileExists, .completed: appState.selectedNavItem = .recent
                default: appState.selectedNavItem = .queued
                }
            } label: {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 14))
                    .foregroundStyle(SiphonTheme.statusQueuedText)
                    .accessibilityHidden(true)
            }
            .buttonStyle(.siphonIcon(size: 24))
            .help(languageService.s("recovery_arguments_review"))
            .accessibilityLabel(languageService.s("recovery_arguments_review"))
        } else {
        switch download.status {
        case .downloading, .fetching, .processing:
            // Pause keeps partial data, matching the Downloading list; Stop
            // stays in the Downloading list's More menu.
            Button {
                downloadManager.pauseDownload(download)
            } label: {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(SiphonTheme.statusQueuedText)
                    .accessibilityHidden(true)
            }
            .buttonStyle(.siphonIcon(size: 24))
            .help(languageService.s("pause"))
            .accessibilityLabel(languageService.s("pause"))
        case .paused:
            Button {
                downloadManager.resumeDownload(download)
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(SiphonTheme.accentText)
                    .accessibilityHidden(true)
            }
            .buttonStyle(.siphonIcon(size: 24))
            .help(languageService.s("resume"))
            .accessibilityLabel(languageService.s("resume"))
        case .completed where download.primaryFilePath != nil && primaryFileIsPresent != false:
            revealButton { downloadManager.showInFinder(download.filePaths) }
        case .failed where download.hasPlayableOutput && primaryFileIsPresent != false:
            revealButton { downloadManager.showInFinder(download.filePaths) }
        case .fileExists:
            revealButton { downloadManager.revealExistingFile(for: download) }
        default:
            Color.clear.accessibilityHidden(true)
        }
        }
    }

    private func revealButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "folder")
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
        }
        .buttonStyle(.siphonIcon(size: 24))
        .help(languageService.s("reveal_in_finder"))
        .accessibilityLabel(languageService.s("reveal_in_finder"))
    }

    @ViewBuilder
    private var removeActionView: some View {
        if canRemoveFromHistory {
            Button {
                downloadManager.removeDownload(download)
            } label: {
                Image(systemName: "xmark.circle")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
            }
            .buttonStyle(.siphonIcon(size: 24))
            .help(languageService.s("remove_from_history"))
            .accessibilityLabel(languageService.s("remove_from_history_short"))
            .accessibilityHint(languageService.s("remove_from_history"))
        } else {
            Color.clear.accessibilityHidden(true)
        }
    }
}

#if DEBUG
#Preview("No thumbnail") {
    RecentDownloadRowView(download: PreviewFixtures.download(.completed)).previewEnvironment().padding()
}

#Preview("With thumbnail") {
    // A file URL, so the preview makes no network request.
    let thumbnail = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
    return RecentDownloadRowView(download: PreviewFixtures.download(.completed, thumbnail: thumbnail)).previewEnvironment().padding()
}
#endif
