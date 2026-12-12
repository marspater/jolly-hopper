import SwiftUI
import QuickLookUI
import SiphonCore

final class QuickLookPreviewHelper: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate, @unchecked Sendable {
    static let shared = QuickLookPreviewHelper()
    private var currentURL: URL?
    private let lock = NSLock()

    @MainActor
    func preview(url: URL) {
        lock.lock()
        currentURL = url
        lock.unlock()

        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.makeKeyAndOrderFront(nil)
        panel.reloadData()
    }

    nonisolated func numberOfPreviewItems(in _: QLPreviewPanel?) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return currentURL != nil ? 1 : 0
    }

    nonisolated func previewPanel(_ _: QLPreviewPanel?, previewItemAt _: Int) -> QLPreviewItem? {
        lock.lock()
        defer { lock.unlock() }
        return (currentURL as NSURL?)
    }
}

struct DownloadListView: View {
    let downloads: [Download]
    let emptyMessage: String
    let emptyDetail: String
    var emptyIcon: String = "tray.fill"

    @EnvironmentObject var downloadManager: DownloadManager
    @EnvironmentObject var languageService: LanguageService
    @EnvironmentObject var appState: AppState
    @State private var scrollActivity = ListScrollActivity()
    /// Hosted here, not on the row: a row leaves this list when its status changes,
    /// which would close a sheet the user is still reading.
    @State private var sheetPresenter = DownloadRowSheetPresenter()

    var body: some View {
        Group {
            if downloads.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: SiphonTheme.spacing12) {
                        header
                        ForEach(downloads) { download in
                            DownloadRowView(download: download)
                        }
                    }
                    .padding(.horizontal, SiphonTheme.spacing24)
                    .padding(.vertical, SiphonTheme.spacing12)
                }
                .onScrollPhaseChange { _, phase in
                    scrollActivity.isScrolling = phase != .idle
                }
                .environment(\.listScrollActivity, scrollActivity)
                .environment(\.downloadRowSheetPresenter, sheetPresenter)
            }
        }
        .sheet(item: $sheetPresenter.sheet) { sheet in
            switch sheet.kind {
            case .log:
                DownloadLogSheet(download: sheet.download)
                    .environmentObject(languageService)
            case .diagnostics:
                DownloadDiagnosticsView(download: sheet.download)
                    .environmentObject(languageService)
            }
        }
    }

    /// The sidebar starts hidden, so the list names itself.
    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: SiphonTheme.spacing8) {
            Text(appState.selectedNavItem.title(lang: languageService))
                .font(.siphonWindowTitle)
                .foregroundColor(.primary)
            Text("\(downloads.count)")
                .font(.siphonSecondaryMonoMedium)
                .foregroundColor(.secondary)
                .contentTransition(.numericText(value: Double(downloads.count)))
                .animation(SiphonAnimation.fluidSpring, value: downloads.count)
            Spacer()
        }
        .padding(.horizontal, SiphonTheme.spacing4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var emptyState: some View {
        SiphonEmptyStateView(
            icon: emptyIcon,
            title: emptyMessage,
            message: emptyDetail,
            actionTitle: languageService.s("new_download")
        ) {
            appState.showAddDownloadSheet = true
        }
    }
}

struct DownloadRowView: View {
    @ObservedObject var download: Download
    @EnvironmentObject var downloadManager: DownloadManager
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var languageService: LanguageService
    @EnvironmentObject var updateChecker: UpdateChecker
    @Environment(\.colorScheme) private var colorScheme

    @State private var isHovering = false
    @State private var showLog = false
    @State private var recoveredArguments = ""
    @FocusState private var isRecoveredArgumentsFocused: Bool
    @State private var showDiagnostics = false
    @State private var errorCopyFeedback = TransientFeedbackState()
    @State private var showRawError = false
    /// nil until checked; unknown counts as present so actions don't flicker.
    @State private var primaryFileIsPresent: Bool?
    @State private var activationCount = 0
    @Environment(\.listScrollActivity) private var scrollActivity
    @Environment(\.downloadRowSheetPresenter) private var sheetPresenter

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 14) {
                thumbnailView

                VStack(alignment: .leading, spacing: 4) {
                    // Line 1: Title
                    Text(download.status == .fetching ? languageService.s("fetching") : download.displayTitle)
                        .accessibilityIdentifier(AccessibilityID.queueRowTitle)
                        .font(.siphonPrimarySemibold)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                        .help(download.displayTitle)

                    // Line 2: Subtitle (Domain • Quality • Format • Duration)
                    Text(download.formatSubtitle(lang: languageService))
                        .font(.siphonSecondaryMedium)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(download.formatSubtitle(lang: languageService))

                    // Line 3: Status / Progress / Metrics
                    if download.status == .downloading || download.status == .processing || download.status == .fetching {
                        HStack(spacing: 8) {
                            statusBadge

                            if download.status == .downloading {
                                HStack(spacing: 8) {
                                    let safePercent: Int = {
                                        if download.progress.isNaN { return 0 }
                                        if download.progress.isInfinite { return download.progress > 0 ? 100 : 0 }
                                        return Int(max(0.0, min(1.0, download.progress)) * 100)
                                    }()
                                    Text("\(safePercent)%")
                                        .font(.siphonSecondaryMonoSemibold)
                                        .foregroundColor(SiphonTheme.accentText)

                                    if let speed = download.speed, !speed.isEmpty {
                                        Text("•")
                                            .font(.siphonMetadata)
                                            .foregroundColor(.primary)
                                        Text(speed)
                                            .font(.siphonMetadataMonoMedium)
                                            .foregroundColor(.primary)
                                    }

                                    if let eta = download.eta, !eta.isEmpty {
                                        Text("•")
                                            .font(.siphonMetadata)
                                            .foregroundColor(.primary)
                                        Text("~\(eta)")
                                            .font(.siphonMetadataMonoMedium)
                                            .foregroundColor(.primary)
                                    }
                                }
                            }
                        }
                    } else if download.errorUXInfo(lang: languageService) != nil {
                        // A user stop carries no error; it falls through to the "Stopped" badge.
                        errorSection
                    } else if download.status == .fileExists {
                        // Conflict choices sit beside the badge, or under it when the row is narrow.
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: SiphonTheme.spacing8) {
                                statusBadge
                                fileExistsActions
                            }
                            VStack(alignment: .leading, spacing: SiphonTheme.spacing6) {
                                statusBadge
                                fileExistsActions
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            statusBadge

                            if download.status == .paused && download.progress > 0 {
                                Text("\(Int(max(0.0, min(1.0, download.progress)) * 100))%")
                                    .font(.siphonSecondaryMonoSemibold)
                                    .foregroundColor(SiphonTheme.statusForeground(for: .paused, colorScheme: colorScheme))
                            }

                            if download.hasPlayableOutput && primaryFileIsPresent == false {
                                Label(languageService.s("file_missing"), systemImage: "questionmark.folder")
                                    .font(.siphonMetadataMedium)
                                    .foregroundColor(.secondary)
                                    .help(languageService.s("file_missing_help"))
                            }
                        }
                    }
                }
                .frame(minHeight: 68, alignment: .topLeading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)

                Spacer(minLength: SiphonTheme.spacing8)

                actionButtons
                    .fixedSize()
                    .frame(minWidth: download.status == .fileExists ? 0 : 62, alignment: .trailing)
                    .padding(.top, 1)
                    .animation(SiphonAnimation.snappySpring, value: download.status)
            }
            if download.requiresAdvancedArgumentsReview { recoveredArgumentsSection }
        }
        .padding(SiphonTheme.spacing14)
        .background(
            SiphonTheme.cardBackground(cornerRadius: SiphonTheme.radiusCard, isHovered: isHovering)
        )
        .clipShape(RoundedRectangle(cornerRadius: SiphonTheme.radiusCard, style: .continuous))
        .overlay(
            SiphonTheme.cardBorder(cornerRadius: SiphonTheme.radiusCard, isHovered: isHovering)
        )
        .overlay(alignment: .bottom) {
            if download.status == .downloading || download.status == .processing {
                LinearProgressBar(value: max(0, min(1, download.progress)))
                    .padding(.horizontal, SiphonTheme.spacing14)
                    .padding(.bottom, SiphonTheme.spacing6)
                    .transition(.opacity)
            }
        }
        .siphonCardHover(isHovered: isHovering, tint: statusTint)
        .onHover { hovering in
            // Rows sliding under a still cursor would each lift and settle
            // mid-scroll; only an exit is taken while the list scrolls.
            guard !hovering || scrollActivity?.isScrolling != true else { return }
            withAnimation(SiphonAnimation.hoverSpring) {
                isHovering = hovering
            }
        }
        .onTapGesture(count: 2) {
            if download.status == .fileExists || primaryFileIsPresent != false {
                downloadManager.openDownload(download)
            }
        }
        .contextMenu {
            rowContextMenu
        }
        .sheet(isPresented: $showLog) {
            DownloadLogSheet(download: download)
                .environmentObject(languageService)
        }
        .sheet(isPresented: $showDiagnostics) {
            DownloadDiagnosticsView(download: download)
                .environmentObject(languageService)
        }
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
            // Files are usually moved or deleted in Finder, while Siphon is inactive.
            activationCount += 1
        }
    }

    private var recoveredArgumentsSection: some View {
        VStack(alignment: .leading, spacing: SiphonTheme.spacing8) {
            Label(languageService.s("recovery_arguments_warning"), systemImage: "exclamationmark.triangle")
                .font(.siphonSecondaryMedium)
                .fixedSize(horizontal: false, vertical: true)
            TextField(languageService.s("recovery_arguments_placeholder"), text: $recoveredArguments)
                .focused($isRecoveredArgumentsFocused)
                .font(.siphonSecondaryMonoMedium)
                .siphonField(isFocused: isRecoveredArgumentsFocused)
                .accessibilityLabel(languageService.s("recovery_arguments_placeholder"))
            HStack(spacing: SiphonTheme.spacing8) {
                Button(languageService.s("recovery_arguments_resume")) {
                    downloadManager.reviewRecoveredArguments(for: download, arguments: recoveredArguments)
                    recoveredArguments = ""
                }
                .disabled(recoveredArguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(languageService.s("recovery_arguments_continue")) {
                    downloadManager.reviewRecoveredArguments(for: download, arguments: nil)
                    recoveredArguments = ""
                }
            }
            .buttonStyle(.siphonSecondary)
            .controlSize(.small)
            .tint(nil)
        }
        .siphonCallout(tint: SiphonTheme.statusQueued)
    }

    private var errorSection: some View {
        Group {
            if let info = download.errorUXInfo(lang: languageService) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.siphonSecondary)
                            .foregroundColor(SiphonTheme.statusForeground(for: .failed, colorScheme: colorScheme))
                            .accessibilityHidden(true)
                        Text(info.headline)
                            .font(.siphonStandardSemibold)
                            .foregroundColor(SiphonTheme.statusForeground(for: .failed, colorScheme: colorScheme))
                            .lineLimit(1)
                            // The headline is the status itself: the description gives way first.
                            .layoutPriority(2)

                        Text("—")
                            .foregroundColor(SiphonTheme.statusForeground(for: .failed, colorScheme: colorScheme).opacity(0.55))

                        Text(info.description)
                            .font(.siphonSecondary)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .layoutPriority(1)
                    }

                    HStack(spacing: 8) {
                        switch info.actionType {
                        case .fixInSettings:
                            Button(languageService.s("fix_signin_error")) {
                                PreferencesWindowManager.shared.showPreferencesWindow(
                                    languageService: languageService,
                                    updateChecker: updateChecker,
                                    downloadManager: downloadManager,
                                    appState: appState,
                                    initialTab: .advanced
                                )
                            }
                            .buttonStyle(.siphonPrimary)
                            .controlSize(.small)

                        case .retry:
                            Button(languageService.s("retry")) {
                                downloadManager.retryDownload(download)
                            }
                            .buttonStyle(.siphonSecondary)
                            .controlSize(.small)
                            .tint(nil)
                            .disabled(download.requiresAdvancedArgumentsReview)

                        case .changeFolder:
                            Button(languageService.s("change_folder")) {
                                // Retry keeps the job's own folder, so changing the
                                // default folder in Settings would not help this job.
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = true
                                panel.canChooseFiles = false
                                panel.canCreateDirectories = true
                                panel.prompt = languageService.s("save")
                                panel.directoryURL = download.options.saveFolder
                                if panel.runModal() == .OK, let folder = panel.url {
                                    download.options.saveFolder = folder
                                    downloadManager.retryDownload(download)
                                }
                            }
                            .buttonStyle(.siphonSecondary)
                            .controlSize(.small)
                            .tint(nil)
                            .disabled(download.requiresAdvancedArgumentsReview)

                        case .noAction:
                            EmptyView()
                        }

                        Button {
                            withAnimation(SiphonAnimation.snappySpring) {
                                showRawError.toggle()
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(showRawError ? languageService.s("hide_details") : languageService.s("details"))
                                    .font(.siphonMetadataMedium)
                                Image(systemName: showRawError ? "chevron.up" : "chevron.down")
                                    .font(.siphonMicro)
                                    .accessibilityHidden(true)
                            }
                            .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(languageService.s(showRawError ? "a11y_expanded" : "a11y_collapsed"))
                    }

                    if showRawError {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(info.rawError)
                                .font(.siphonMetadataMono)
                                .foregroundColor(.secondary)
                                .lineLimit(6)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    SiphonTheme.controlBackground(cornerRadius: SiphonTheme.radiusSmall)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: SiphonTheme.radiusSmall, style: .continuous))
                                .overlay(
                                    SiphonTheme.controlBorder(cornerRadius: SiphonTheme.radiusSmall)
                                )

                            HStack {
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(info.rawError, forType: .string)
                                    errorCopyFeedback.show(languageService.s("copied"), isSuccess: true, duration: 1.5)
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: errorCopyFeedback.isShowing ? "checkmark" : "doc.on.doc")
                                            .font(.siphonMicro)
                                            .contentTransition(.symbolEffect(.replace))
                                            .accessibilityHidden(true)
                                        Text(errorCopyFeedback.isShowing ? languageService.s("copied") : languageService.s("copy_error"))
                                            .font(.siphonMicroMedium)
                                    }
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(errorCopyFeedback.isShowing ? SiphonTheme.statusCompletedText : SiphonTheme.accentText)
                                .help(languageService.s("copy_error"))
                                .accessibilityLabel(errorCopyFeedback.isShowing ? languageService.s("copied") : languageService.s("copy_error"))

                                Spacer()

                                Button {
                                    openLog()
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "doc.text")
                                            .font(.siphonMicro)
                                            .accessibilityHidden(true)
                                        Text(languageService.s("download_log"))
                                            .font(.siphonMicroMedium)
                                    }
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(.secondary)
                                .help(languageService.s("download_log"))
                                .accessibilityLabel(languageService.s("download_log"))
                            }
                            .padding(.horizontal, 2)
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private var thumbnailView: some View {
        Group {
            if canPreviewMedia {
                Button(action: previewMedia) {
                    thumbnailContent
                }
                .buttonStyle(.plain)
                .accessibilityLabel(thumbnailAccessibilityLabel)
                .accessibilityHint(languageService.s("thumbnail_preview_hint"))
            } else {
                thumbnailContent
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(thumbnailAccessibilityLabel)
            }
        }
        .frame(width: 120, height: 68)
        .overlay(
            RoundedRectangle(cornerRadius: SiphonTheme.radiusControl, style: .continuous)
                .stroke(Color.primary.opacity(SiphonTheme.Opacity.borderHairline), lineWidth: 1)
        )
        .help(canPreviewMedia ? languageService.s("click_to_quick_look") : "")
    }

    private var canPreviewMedia: Bool {
        download.hasPlayableOutput && download.primaryFilePath != nil && primaryFileIsPresent != false
    }

    private var thumbnailAccessibilityLabel: String {
        download.displayTitle.isEmpty
            ? languageService.s("thumbnail_media_preview")
            : String(format: languageService.s("thumbnail_accessibility_label"), download.displayTitle)
    }

    private var isHDRMedia: Bool {
        download.diagnostics.hdrSummary != nil || download.mediaInfo?.firstHDRSummary != nil
    }

    private func previewMedia() {
        guard canPreviewMedia, let path = download.primaryFilePath else { return }
        QuickLookPreviewHelper.shared.preview(url: path)
    }

    private var thumbnailContent: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let url = download.thumbnailURL, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                    ThumbnailImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        case .failure:
                            if let filePath = download.primaryFilePath {
                                FileThumbnailView(fileURL: filePath, isHDR: isHDRMedia)
                            } else {
                                thumbnailPlaceholder
                            }
                        case .empty:
                            // Rendering the file while the remote image loads costs a
                            // video decode per row that the remote image then replaces.
                            thumbnailPlaceholder
                        @unknown default:
                            thumbnailPlaceholder
                        }
                    }
                } else if let filePath = download.primaryFilePath {
                    FileThumbnailView(fileURL: filePath, isHDR: isHDRMedia)
                } else {
                    thumbnailPlaceholder
                }
            }
            .frame(width: 120, height: 68)
            .contentShape(Rectangle())
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: SiphonTheme.radiusControl, style: .continuous))

            // Hover play/quicklook overlay for completed files
            if canPreviewMedia, isHovering {
                ZStack {
                    Color.black.opacity(0.35)
                    Image(systemName: "eye.fill")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.white)
                        .shadow(radius: 3)
                        .accessibilityHidden(true)
                }
                .clipShape(RoundedRectangle(cornerRadius: SiphonTheme.radiusControl, style: .continuous))
                .transition(.opacity)
            }

            // HDR Badge tag on thumbnail if HDR detected
            if let hdr = download.diagnostics.hdrSummary ?? download.mediaInfo?.firstHDRSummary {
                VStack {
                    HStack {
                        let tagText = hdr.range(of: " • ").map { String(hdr[..<$0.lowerBound]) } ?? hdr
                        SiphonTagBadge(text: tagText.isEmpty ? "HDR" : tagText, isHdr: true)
                            .padding(SiphonTheme.spacing4)
                        Spacer()
                    }
                    Spacer()
                }
            }
        }
        .frame(width: 120, height: 68)
    }

    private var thumbnailPlaceholder: some View {
        Rectangle()
            .fill(Color.primary.opacity(SiphonTheme.Opacity.fillPlaceholder))
            .overlay {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 24))
                    .foregroundColor(.secondary.opacity(0.6))
                    .accessibilityHidden(true)
            }
    }

struct FileThumbnailView: View {
    let fileURL: URL
    let isHDR: Bool
    @State private var thumbnailImage: NSImage?

    init(fileURL: URL, isHDR: Bool) {
        self.fileURL = fileURL
        self.isHDR = isHDR
        _thumbnailImage = State(initialValue: ThumbnailCache.images.object(forKey: fileURL as NSURL))
    }

    var body: some View {
        Group {
            if let image = thumbnailImage {
                thumbnail(image)
            } else {
                Rectangle()
                    .fill(Color.primary.opacity(SiphonTheme.Opacity.fillPlaceholder))
                    .overlay {
                        Image(systemName: "play.rectangle.fill")
                            .font(.system(size: 24))
                            .foregroundColor(.secondary.opacity(0.6))
                            .accessibilityHidden(true)
                    }
            }
        }
        .task(id: fileURL) {
            // A row keeps its identity when the job's file moves; show the new file.
            thumbnailImage = ThumbnailCache.images.object(forKey: fileURL as NSURL)
            await generateThumbnail()
        }
    }

    @ViewBuilder
    private func thumbnail(_ image: NSImage) -> some View {
        if isHDR {
            Image(nsImage: image)
                .resizable()
                .allowedDynamicRange(.constrainedHigh)
                .aspectRatio(contentMode: .fill)
        } else {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        }
    }

    private func generateThumbnail() async {
        guard thumbnailImage == nil else { return }
        let url = fileURL
        if let image = await ImageUtilities.generateThumbnail(for: url) {
            ThumbnailCache.store(image, for: url)
            // The row may have moved to another file while this ran: keep the image cached, not shown.
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.thumbnailImage = image
            }
        }
    }
}

    private var statusBadge: some View {
        SiphonStatusBadge(
            status: download.status,
            title: download.status.title(lang: languageService),
            foregroundColor: badgeForegroundColor
        )
    }

    private var statusTint: Color {
        switch download.status {
        case .downloading, .fetching, .processing: return SiphonTheme.statusDownloading
        // Finished cards stay calm: no status-colored glow under them.
        case .completed, .failed, .stopped, .fileExists: return .clear
        case .queued, .paused: return SiphonTheme.statusQueued
        }
    }

    private var badgeForegroundColor: Color {
        SiphonTheme.statusForeground(for: download.status, colorScheme: colorScheme)
    }

    /// The trailing "More Actions" menu shared by every row state.
    private func moreActionsMenu<Items: View>(@ViewBuilder _ items: () -> Items) -> some View {
        Menu(content: items) {
            // Not accessibilityHidden: a button-style Menu takes its AX element
            // from the label, so hiding it drops the whole control.
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 17, weight: .regular))
                .foregroundColor(.secondary)
        }
        // The icon style draws the label as authored (secondary, not accent-tinted)
        // and gives the same hover and press feedback as the row's other icon buttons.
        .menuStyle(.button)
        .buttonStyle(.siphonIcon(size: 28))
        .menuIndicator(.hidden)
        .help(languageService.s("more_actions"))
        .accessibilityLabel(languageService.s("more_actions"))
        .accessibilityIdentifier(AccessibilityID.rowMore)
    }

    private var actionButtons: some View {
        HStack(spacing: SiphonTheme.spacing6) {
            if download.status == .failed && download.hasPlayableOutput,
               let path = download.primaryFilePath, primaryFileIsPresent != false {
                Button {
                    downloadManager.openFile(path)
                } label: {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .buttonStyle(.siphonIcon(size: 28))
                .foregroundColor(SiphonTheme.accentText)
                .help(languageService.s("play"))
                .accessibilityLabel(languageService.s("play"))
            }
            // Completed state: one visible contextual action + exhaustive More menu
            if download.status == .completed {
                if let path = download.primaryFilePath, primaryFileIsPresent != false {
                    Button {
                        downloadManager.openFile(path)
                    } label: {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .accessibilityHidden(true)
                    }
                    .buttonStyle(.siphonIcon(size: 28))
                    .foregroundColor(SiphonTheme.accentText)
                    .help(languageService.s("play"))
                    .accessibilityLabel(languageService.s("play"))
                }

                moreActionsMenu {
                    if download.filePaths.count > 1 {
                        Menu {
                            ForEach(download.filePaths, id: \.self) { chapter in
                                Button(chapter.lastPathComponent) {
                                    QuickLookPreviewHelper.shared.preview(url: chapter)
                                }
                            }
                        } label: {
                            Label(languageService.s("quick_look_chapters"), systemImage: "eye")
                        }

                        Menu {
                            ForEach(download.filePaths, id: \.self) { chapter in
                                Button(chapter.lastPathComponent) {
                                    downloadManager.openFile(chapter)
                                }
                            }
                        } label: {
                            Label(languageService.s("play_chapters"), systemImage: "play.fill")
                        }
                    } else if let path = download.primaryFilePath, primaryFileIsPresent != false {
                        Button {
                            QuickLookPreviewHelper.shared.preview(url: path)
                        } label: {
                            Label(languageService.s("quick_look"), systemImage: "eye")
                        }

                        Button {
                            downloadManager.openFile(path)
                        } label: {
                            Label(languageService.s("play"), systemImage: "play.fill")
                        }
                    }

                    if !download.filePaths.isEmpty {
                        Button {
                            downloadManager.showInFinder(download.filePaths)
                        } label: {
                            Label(languageService.s("show_in_finder"), systemImage: "folder")
                        }

                        Button {
                            NSPasteboard.general.clearContents()
                            let pathsString = download.filePathStrings.joined(separator: "\n")
                            NSPasteboard.general.setString(pathsString, forType: .string)
                        } label: {
                            Label(download.filePaths.count > 1 ? languageService.s("copy_all_paths") : languageService.s("copy_file_path"), systemImage: "doc.on.doc")
                        }
                    }

                    Button {
                        openDiagnostics()
                    } label: {
                        Label(languageService.s("view_diagnostics"), systemImage: "cpu")
                    }

                    Button {
                        appState.reopenInAddSheet(download)
                    } label: {
                        Label(languageService.s("redownload"), systemImage: "arrow.down.circle")
                    }

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(download.url, forType: .string)
                    } label: {
                        Label(languageService.s("copy_url"), systemImage: "link")
                    }

                    Button {
                        openLog()
                    } label: {
                        Label(languageService.s("log"), systemImage: "doc.text")
                    }

                    Divider()

                    Button(role: .destructive) {
                        downloadManager.removeDownload(download)
                    } label: {
                        Label(languageService.s("remove"), systemImage: "trash")
                    }
                    .accessibilityIdentifier(AccessibilityID.rowRemove)
                }
            }

            // Downloading / Fetching / Processing: one visible Pause action + More menu
            if download.status == .downloading || download.status == .fetching || download.status == .processing {
                Button {
                    downloadManager.pauseDownload(download)
                } label: {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .buttonStyle(.siphonIcon(size: 28))
                .foregroundColor(SiphonTheme.statusForeground(for: .queued, colorScheme: colorScheme))
                .help(languageService.s("pause"))
                .accessibilityLabel(languageService.s("pause"))
                .accessibilityIdentifier(AccessibilityID.rowPause)

                moreActionsMenu {
                    Button {
                        downloadManager.pauseDownload(download)
                    } label: {
                        Label(languageService.s("pause"), systemImage: "pause.fill")
                    }

                    Button {
                        downloadManager.stopDownload(download)
                    } label: {
                        Label(languageService.s("stop"), systemImage: "stop.fill")
                    }
                    .accessibilityIdentifier(AccessibilityID.rowCancel)

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(download.url, forType: .string)
                    } label: {
                        Label(languageService.s("copy_url"), systemImage: "link")
                    }

                    Button {
                        openLog()
                    } label: {
                        Label(languageService.s("log"), systemImage: "doc.text")
                    }
                }
            }

            // Queued state: Pause + Reorder + More Menu
            if download.status == .queued {
                Button {
                    downloadManager.pauseDownload(download)
                } label: {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .buttonStyle(.siphonIcon(size: 28))
                .foregroundColor(SiphonTheme.statusForeground(for: .queued, colorScheme: colorScheme))
                .help(languageService.s("pause"))
                .accessibilityLabel(languageService.s("pause"))
                .accessibilityIdentifier(AccessibilityID.rowPause)

                let canMoveUp = downloadManager.canMoveDownloadUp(download)
                let canMoveDown = downloadManager.canMoveDownloadDown(download)
                moreActionsMenu {
                    Button {
                        downloadManager.moveDownloadToTop(download)
                    } label: {
                        Label(languageService.s("move_to_top"), systemImage: "arrow.up.to.line")
                    }
                    .disabled(!canMoveUp)

                    Button {
                        downloadManager.moveDownloadUp(download)
                    } label: {
                        Label(languageService.s("move_up"), systemImage: "arrow.up")
                    }
                    .disabled(!canMoveUp)

                    Button {
                        downloadManager.moveDownloadDown(download)
                    } label: {
                        Label(languageService.s("move_down"), systemImage: "arrow.down")
                    }
                    .disabled(!canMoveDown)

                    Button {
                        downloadManager.moveDownloadToBottom(download)
                    } label: {
                        Label(languageService.s("move_to_bottom"), systemImage: "arrow.down.to.line")
                    }
                    .disabled(!canMoveDown)

                    Divider()

                    Button {
                        downloadManager.stopDownload(download)
                    } label: {
                        Label(languageService.s("stop"), systemImage: "stop.fill")
                    }
                    .accessibilityIdentifier(AccessibilityID.rowCancel)
                }
            }

            // Paused state: Resume + More Menu
            if download.status == .paused {
                Button {
                    downloadManager.resumeDownload(download)
                } label: {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .disabled(download.requiresAdvancedArgumentsReview)
                .buttonStyle(.siphonIcon(size: 28))
                .foregroundColor(SiphonTheme.accentText)
                .help(languageService.s("resume"))
                .accessibilityLabel(languageService.s("resume"))
                .accessibilityIdentifier(AccessibilityID.rowResume)

                moreActionsMenu {
                    Button {
                        downloadManager.resumeDownload(download)
                    } label: {
                        Label(languageService.s("resume"), systemImage: "play.fill")
                    }
                    .disabled(download.requiresAdvancedArgumentsReview)

                    Button {
                        downloadManager.stopDownload(download)
                    } label: {
                        Label(languageService.s("stop"), systemImage: "stop.fill")
                    }
                    .accessibilityIdentifier(AccessibilityID.rowCancel)

                    Divider()

                    Button(role: .destructive) {
                        downloadManager.removeDownload(download)
                    } label: {
                        Label(languageService.s("remove"), systemImage: "trash")
                    }
                    .accessibilityIdentifier(AccessibilityID.rowRemove)
                }
            }

            // Failed / Stopped state: Retry + More Menu
            if download.status == .failed || download.status == .stopped {
                Button {
                    downloadManager.retryDownload(download)
                } label: {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .disabled(download.requiresAdvancedArgumentsReview)
                .buttonStyle(.siphonIcon(size: 28))
                .foregroundColor(SiphonTheme.statusForeground(for: .queued, colorScheme: colorScheme))
                .help(languageService.s("retry"))
                .accessibilityLabel(languageService.s("retry"))
                .accessibilityIdentifier(AccessibilityID.rowRetry)

                moreActionsMenu {
                    Button {
                        downloadManager.retryDownload(download)
                    } label: {
                        Label(languageService.s("retry"), systemImage: "arrow.clockwise")
                    }
                    .disabled(download.requiresAdvancedArgumentsReview)

                    Button {
                        appState.reopenInAddSheet(download)
                    } label: {
                        Label(languageService.s("redownload"), systemImage: "arrow.down.circle")
                    }

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(download.url, forType: .string)
                    } label: {
                        Label(languageService.s("copy_url"), systemImage: "link")
                    }

                    Button {
                        openLog()
                    } label: {
                        Label(languageService.s("log"), systemImage: "doc.text")
                    }

                    Divider()

                    Button(role: .destructive) {
                        downloadManager.removeDownload(download)
                    } label: {
                        Label(languageService.s("remove"), systemImage: "trash")
                    }
                    .accessibilityIdentifier(AccessibilityID.rowRemove)
                }
            }

            // FileExists state: Reveal + More menu; the conflict choices sit under the badge.
            if download.status == .fileExists {
                Button {
                    downloadManager.revealExistingFile(for: download)
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundColor(.secondary)
                        .accessibilityHidden(true)
                }
                .buttonStyle(.siphonIcon(size: 28))
                .help(languageService.s("reveal_in_finder"))
                .accessibilityLabel(languageService.s("reveal_in_finder"))
                .accessibilityIdentifier(AccessibilityID.rowRevealExisting)

                moreActionsMenu {
                    Button {
                        downloadManager.resumeWithOverwrite(download)
                    } label: {
                        Label(languageService.s("overwrite"), systemImage: "square.and.arrow.down.on.square.fill")
                    }
                    .disabled(download.requiresAdvancedArgumentsReview)

                    Button {
                        downloadManager.resumeWithNewName(download)
                    } label: {
                        Label(languageService.s("download_new_name"), systemImage: "plus.square.on.square.fill")
                    }
                    .disabled(download.requiresAdvancedArgumentsReview)

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(download.url, forType: .string)
                    } label: {
                        Label(languageService.s("copy_url"), systemImage: "link")
                    }

                    Button {
                        downloadManager.stopDownload(download)
                    } label: {
                        Label(languageService.s("stop"), systemImage: "stop.fill")
                    }
                    .accessibilityIdentifier(AccessibilityID.rowCancel)

                    Divider()

                    Button(role: .destructive) {
                        downloadManager.removeDownload(download)
                    } label: {
                        Label(languageService.s("remove"), systemImage: "trash")
                    }
                    .accessibilityIdentifier(AccessibilityID.rowRemove)
                }
            }
        }
    }

    /// Download with new name / Overwrite for a `.fileExists` row, in the same
    /// compact button pair the error rows use. The non-destructive choice leads.
    private var fileExistsActions: some View {
        HStack(spacing: SiphonTheme.spacing8) {
            Button(languageService.s("download_new_name")) {
                downloadManager.resumeWithNewName(download)
            }
            .buttonStyle(.siphonPrimary)
            .controlSize(.small)
            .disabled(download.requiresAdvancedArgumentsReview)
            .help(languageService.s("download_new_name"))
            .accessibilityIdentifier(AccessibilityID.rowNewName)

            Button(languageService.s("overwrite")) {
                downloadManager.resumeWithOverwrite(download)
            }
            .buttonStyle(.siphonSecondary)
            .controlSize(.small)
            .tint(nil)
            .disabled(download.requiresAdvancedArgumentsReview)
            .help(languageService.s("overwrite"))
            .accessibilityIdentifier(AccessibilityID.rowOverwrite)
        }
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        if download.hasPlayableOutput {
            if download.filePaths.count > 1 {
                Menu {
                    ForEach(download.filePaths, id: \.self) { chapter in
                        Button(chapter.lastPathComponent) {
                            QuickLookPreviewHelper.shared.preview(url: chapter)
                        }
                    }
                } label: {
                    Label(languageService.s("quick_look_chapters"), systemImage: "eye")
                }

                Menu {
                    ForEach(download.filePaths, id: \.self) { chapter in
                        Button(chapter.lastPathComponent) {
                            downloadManager.openFile(chapter)
                        }
                    }
                } label: {
                    Label(languageService.s("play_chapters"), systemImage: "play.fill")
                }
            } else if let path = download.primaryFilePath, primaryFileIsPresent != false {
                Button {
                    QuickLookPreviewHelper.shared.preview(url: path)
                } label: {
                    Label(languageService.s("quick_look"), systemImage: "eye")
                }

                Button {
                    downloadManager.openFile(path)
                } label: {
                    Label(languageService.s("play"), systemImage: "play.fill")
                }
            }

            if !download.filePaths.isEmpty {
                Button {
                    downloadManager.showInFinder(download.filePaths)
                } label: {
                    Label(languageService.s("show_in_finder"), systemImage: "folder")
                }

                Button {
                    NSPasteboard.general.clearContents()
                    let pathsJoined = download.filePathStrings.joined(separator: "\n")
                    NSPasteboard.general.setString(pathsJoined, forType: .string)
                } label: {
                    Label(download.filePaths.count > 1 ? languageService.s("copy_all_paths") : languageService.s("copy_file_path"), systemImage: "doc.on.doc")
                }
            }

            Divider()
        }

        Button {
            openDiagnostics()
        } label: {
            Label(languageService.s("view_diagnostics"), systemImage: "cpu")
        }

        if download.status == .downloading || download.status == .fetching || download.status == .processing {
            Button {
                downloadManager.pauseDownload(download)
            } label: {
                Label(languageService.s("pause"), systemImage: "pause.fill")
            }

            Button {
                downloadManager.stopDownload(download)
            } label: {
                Label(languageService.s("stop"), systemImage: "stop.fill")
            }
            .accessibilityIdentifier(AccessibilityID.rowCancel)

            Divider()
        } else if download.status == .paused {
            Button {
                downloadManager.resumeDownload(download)
            } label: {
                Label(languageService.s("resume"), systemImage: "play.fill")
            }
            .disabled(download.requiresAdvancedArgumentsReview)

            Button {
                downloadManager.stopDownload(download)
            } label: {
                Label(languageService.s("stop"), systemImage: "stop.fill")
            }
            .accessibilityIdentifier(AccessibilityID.rowCancel)

            Divider()
        } else if download.status == .queued {
            let canMoveUp = downloadManager.canMoveDownloadUp(download)
            let canMoveDown = downloadManager.canMoveDownloadDown(download)
            Button {
                downloadManager.pauseDownload(download)
            } label: {
                Label(languageService.s("pause"), systemImage: "pause.fill")
            }

            Button {
                downloadManager.moveDownloadToTop(download)
            } label: {
                Label(languageService.s("move_to_top"), systemImage: "arrow.up.to.line")
            }
            .disabled(!canMoveUp)

            Button {
                downloadManager.moveDownloadUp(download)
            } label: {
                Label(languageService.s("move_up"), systemImage: "arrow.up")
            }
            .disabled(!canMoveUp)

            Button {
                downloadManager.moveDownloadDown(download)
            } label: {
                Label(languageService.s("move_down"), systemImage: "arrow.down")
            }
            .disabled(!canMoveDown)

            Button {
                downloadManager.moveDownloadToBottom(download)
            } label: {
                Label(languageService.s("move_to_bottom"), systemImage: "arrow.down.to.line")
            }
            .disabled(!canMoveDown)

            Divider()
        } else if download.status == .fileExists {
            Button {
                downloadManager.resumeWithOverwrite(download)
            } label: {
                Label(languageService.s("overwrite"), systemImage: "square.and.arrow.down.on.square.fill")
            }
            .disabled(download.requiresAdvancedArgumentsReview)

            Button {
                downloadManager.resumeWithNewName(download)
            } label: {
                Label(languageService.s("download_new_name"), systemImage: "plus.square.on.square.fill")
            }
            .disabled(download.requiresAdvancedArgumentsReview)

            Button {
                downloadManager.revealExistingFile(for: download)
            } label: {
                Label(languageService.s("show_in_finder"), systemImage: "folder")
            }

            Button {
                downloadManager.stopDownload(download)
            } label: {
                Label(languageService.s("stop"), systemImage: "stop.fill")
            }
            .accessibilityIdentifier(AccessibilityID.rowCancel)

            Divider()
        } else if download.status == .failed || download.status == .stopped {
            Button {
                downloadManager.retryDownload(download)
            } label: {
                Label(languageService.s("retry"), systemImage: "arrow.clockwise")
            }
            .disabled(download.requiresAdvancedArgumentsReview)

            Divider()
        }

        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(download.url, forType: .string)
        } label: {
            Label(languageService.s("copy_url"), systemImage: "link")
        }

        Button {
            openLog()
        } label: {
            Label(languageService.s("log"), systemImage: "doc.text")
        }

        Divider()

        Button(role: .destructive) {
            downloadManager.removeDownload(download)
        } label: {
            Label(languageService.s("remove"), systemImage: "trash")
        }
        .accessibilityIdentifier(AccessibilityID.rowRemove)
    }

    private func openLog() {
        if let sheetPresenter {
            sheetPresenter.sheet = DownloadRowSheet(download: download, kind: .log)
        } else {
            showLog = true
        }
    }

    private func openDiagnostics() {
        if let sheetPresenter {
            sheetPresenter.sheet = DownloadRowSheet(download: download, kind: .diagnostics)
        } else {
            showDiagnostics = true
        }
    }
}

struct DownloadRowSheet: Identifiable {
    enum Kind { case log, diagnostics }
    let download: Download
    let kind: Kind
    /// Captured on the main actor: Identifiable's `id` is read from nonisolated code.
    let id: String

    @MainActor init(download: Download, kind: Kind) {
        self.download = download
        self.kind = kind
        id = "\(download.id)-\(kind)"
    }
}

struct DownloadLogSheet: View {
    @ObservedObject var download: Download
    @EnvironmentObject var languageService: LanguageService
    @Environment(\.dismiss) private var dismiss
    @State private var logCopyFeedback = TransientFeedbackState()

    private var logEntryCountText: String {
        let count = download.log.split(whereSeparator: \.isNewline).count
        return count == 1 ? languageService.s("log_entry_count_one") : String(format: languageService.s("log_entry_count"), count)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: SiphonTheme.spacing12) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(SiphonTheme.accentText)
                    .accessibilityHidden(true)

                Text(languageService.s("download_log"))
                    .font(.siphonWindowTitle)

                if !download.log.isEmpty {
                    SiphonTagBadge(
                        text: logEntryCountText,
                        tintColor: .secondary,
                        isMonospaced: true
                    )
                }

                Spacer()
            }
            .padding(.horizontal, SiphonTheme.spacing16)
            .padding(.top, SiphonTheme.spacing16)
            .padding(.bottom, SiphonTheme.spacing12)

            // Log Console Container
            ZStack {
                SiphonTheme.cardBackground(cornerRadius: SiphonTheme.radiusCard)
                    .overlay(SiphonTheme.cardBorder(cornerRadius: SiphonTheme.radiusCard))

                ReadOnlyLogView(
                    text: download.log.isEmpty ? languageService.s("no_log") : LoggerService.sanitizedDiagnosticExport(download.log),
                    fontSize: 11
                )
                .padding(SiphonTheme.spacing8)
            }
            .padding(.horizontal, SiphonTheme.spacing16)
            .padding(.bottom, SiphonTheme.spacing14)

            // Bottom Action Bar
            HStack(spacing: SiphonTheme.spacing10) {
                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(LoggerService.sanitizedDiagnosticExport(download.log), forType: .string)
                    logCopyFeedback.show(languageService.s("copied"), isSuccess: true, duration: 1.5)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: logCopyFeedback.isShowing ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                            .contentTransition(.symbolEffect(.replace))
                            .accessibilityHidden(true)
                        Text(logCopyFeedback.isShowing ? languageService.s("copied") : languageService.s("copy_log"))
                            .font(.siphonSecondaryMedium)
                    }
                    .foregroundColor(logCopyFeedback.isShowing ? SiphonTheme.statusCompletedText : .primary)
                }
                .buttonStyle(.siphonSecondary)
                .disabled(download.log.isEmpty)
                .help(languageService.s("copy_log"))
                .accessibilityLabel(logCopyFeedback.isShowing ? languageService.s("copied") : languageService.s("copy_log"))

                Spacer()

                Button(languageService.s("done")) {
                    dismiss()
                }
                .buttonStyle(.siphonPrimary)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, SiphonTheme.spacing16)
            .padding(.bottom, SiphonTheme.spacing16)
        }
        .frame(width: 640, height: 440)
        .siphonWindowBackground()
    }
}

struct LinearProgressBar: View {
    let value: Double

    // Bug #3 fix: Guard against NaN to prevent SwiftUI layout crash
    var safeValue: Double {
        value.isNaN ? 0 : max(0, min(1, value))
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                // Liquid glass track
                SiphonTheme.tintedPillBackground(
                    tint: .primary,
                    opacity: 0.08
                )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.14), Color.clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.5
                            )
                    )

                // Glowing progress fill
                Capsule()
                    .fill(SiphonTheme.primaryGradient)
                    .frame(width: max(0, geometry.size.width * CGFloat(safeValue)))
                    .shadow(color: SiphonTheme.accent.opacity(0.35), radius: 3, y: 1)
                    .animation(SiphonAnimation.snappySpring, value: safeValue)
            }
        }
        .frame(height: 5)
        .clipShape(Capsule())
    }
}

/// Whether a download list is scrolling. Deliberately not observable: rows
/// read it only inside hover callbacks, so a scroll never re-renders them.
@MainActor
final class ListScrollActivity {
    var isScrolling = false
}

extension EnvironmentValues {
    @Entry var listScrollActivity: ListScrollActivity?
    @Entry var downloadRowSheetPresenter: DownloadRowSheetPresenter?
}

/// One per list, passed by reference: a closure in the environment would
/// invalidate every row on each update. Rows only write `sheet`.
@MainActor @Observable
final class DownloadRowSheetPresenter {
    var sheet: DownloadRowSheet?
}

extension Bool? {
    /// Stores the primary file's presence only when it changes what a row
    /// shows: unknown and present look the same, and every state write
    /// re-places all rows of a lazy list.
    mutating func storePresence(_ present: Bool?) {
        if (present == false) != (self == false) {
            self = present
        }
    }
}

/// What a row's presence check depends on; a change cancels the check in flight.
struct FilePresenceCheck: Equatable {
    var path: URL?
    var activation = 0

    /// Off the main thread: on an unreachable network share this blocks until
    /// the mount times out. GCD rather than a detached task, so a hung share
    /// cannot exhaust the cooperative pool.
    static func fileIsPresent(
        at path: URL?,
        probe: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) async -> Bool? {
        guard let path else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: probe(path.path))
            }
        }
    }
}

/// Decoded, downsampled thumbnails. Rows in a lazy list are rebuilt as they
/// scroll back into view; without this each one refetched its image and
/// decoded it at full size on the main thread mid-scroll.
enum ThumbnailCache {
    // NSCache is thread-safe; images are decoded off the main thread.
    nonisolated(unsafe) static let images: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 300
        cache.totalCostLimit = 128 * 1024 * 1024
        return cache
    }()

    /// Caches `image` at its decoded size, so the cost limit bounds memory
    /// rather than the image count alone.
    static func store(_ image: NSImage, for url: URL) {
        let pixels = image.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0
        images.setObject(image, forKey: url as NSURL, cost: max(pixels, 1) * 4)
    }

    /// Decodes off the main thread at no more than 480 px, enough for the
    /// largest thumbnail slot on a 2x display.
    nonisolated static func decoded(_ data: Data) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 480
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

#if DEBUG
#Preview("Every state") {
    ScrollView {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(PreviewFixtures.lifecycle, id: \.0) { label, download in
                Text(label).font(.siphonMetadataMedium)
                DownloadRowView(download: download)
            }
        }
        .padding()
    }
    .frame(width: 720, height: 800)
    .previewEnvironment()
}

#Preview("List, empty") {
    DownloadListView(downloads: [], emptyMessage: "Nothing here", emptyDetail: "Add a link to begin")
        .previewEnvironment()
}

#Preview("List, populated, dark") {
    DownloadListView(downloads: PreviewFixtures.mixedQueue, emptyMessage: "", emptyDetail: "")
        .previewEnvironment()
        .preferredColorScheme(.dark)
}
#endif

/// `AsyncImage` for thumbnail URLs from site metadata. Loads through
/// `DownloadExecutor.fetchThumbnailData`, so target, body size and pixel
/// dimensions are checked before anything is decoded.
struct ThumbnailImage<Content: View>: View {
    let url: URL?
    let content: (AsyncImagePhase) -> Content
    @State private var phase: AsyncImagePhase
    /// The URL `phase` belongs to. Each state write re-places every row of a
    /// lazy list, so a row whose image is already shown writes nothing.
    @State private var phaseURL: URL?

    init(url: URL?, @ViewBuilder content: @escaping (AsyncImagePhase) -> Content) {
        self.url = url
        self.content = content
        let cached = url.flatMap { ThumbnailCache.images.object(forKey: $0 as NSURL) }
        _phase = State(initialValue: cached.map { .success(Image(nsImage: $0)) } ?? .empty)
        _phaseURL = State(initialValue: cached == nil ? nil : url)
    }

    init<I: View, P: View>(
        url: URL?,
        @ViewBuilder content: @escaping (Image) -> I,
        @ViewBuilder placeholder: @escaping () -> P
    ) where Content == _ConditionalContent<I, P> {
        self.init(url: url) { phase in
            if let image = phase.image {
                content(image)
            } else {
                placeholder()
            }
        }
    }

    var body: some View {
        content(phase)
            .task(id: url) {
                guard phaseURL != url || (url == nil && phase.image != nil) else { return }
                guard let url else {
                    phase = .empty
                    phaseURL = nil
                    return
                }
                if let cached = ThumbnailCache.images.object(forKey: url as NSURL) {
                    phase = .success(Image(nsImage: cached))
                    phaseURL = url
                    return
                }
                if phase.image != nil {
                    phase = .empty
                }
                let data = await DownloadExecutor.fetchThumbnailData(from: url)
                let image = await Task.detached(priority: .utility) { data.flatMap(ThumbnailCache.decoded) }.value
                guard !Task.isCancelled else { return }
                if let image {
                    ThumbnailCache.store(image, for: url)
                    phase = .success(Image(nsImage: image))
                } else {
                    phase = .failure(URLError(.cannotDecodeContentData))
                }
                phaseURL = url
            }
    }
}
