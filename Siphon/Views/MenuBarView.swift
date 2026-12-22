import SwiftUI
import SiphonCore

struct MenuBarView: View {
    @EnvironmentObject var downloadManager: DownloadManager
    @EnvironmentObject var languageService: LanguageService
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.siphonRenderingCapabilities) private var renderingCapabilities

    private var showBorders: Bool {
        renderingCapabilities.increaseContrast
    }

    @FocusState private var isFieldFocused: Bool
    @State private var url: String = ""
    @State private var selectedType: String = "video"
    @State private var selectedPreset: String = "best_quality"
    @AppStorage("customPresets") private var customPresetsData: Data = Data()

    @State private var customPresets: [CustomPreset] = []
    @State private var pasteFeedback = TransientFeedbackState()
    @State private var isShowMainWindowHovered = false
    @State private var isQuitHovered = false

    var body: some View {
        VStack(spacing: SiphonTheme.spacing12) {
            // Hidden button for reliable Escape key handling across all macOS versions
            Button("") {
                MenuBarManager.shared.closePopover()
            }
            .keyboardShortcut(.escape, modifiers: [])
            .frame(width: 0, height: 0)
            .opacity(0)

            // Primary Download Flow Card
            VStack(spacing: SiphonTheme.spacing10) {
                urlInput
                formatAndPresetRow
                downloadButton
            }
            .padding(SiphonTheme.spacing12)
            .background(
                SiphonTheme.cardBackground(cornerRadius: SiphonTheme.radiusCard)
            )
            .clipShape(RoundedRectangle(cornerRadius: SiphonTheme.radiusCard, style: .continuous))
            .overlay(
                SiphonTheme.cardBorder(cornerRadius: SiphonTheme.radiusCard)
            )

            // Active Downloads Concise Rows
            if !downloadManager.downloadingDownloads.isEmpty {
                activeDownloadsSection
            }

            SiphonTheme.subtleDivider

            // Footer actions
            footer
        }
        .padding(SiphonTheme.spacing12)
        .frame(minWidth: 350, idealWidth: 370, maxWidth: 420)
        .siphonWindowBackground()
        .onAppear {
            customPresets = CustomPreset.loadAll(from: UITestLaunchMode.storage)
            reconcileSelectedPreset()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isFieldFocused = true
            }
        }
        .onChange(of: customPresetsData) { _, _ in
            customPresets = CustomPreset.loadAll(from: UITestLaunchMode.storage)
            reconcileSelectedPreset()
        }
        .onChange(of: selectedType) { _, newValue in
            if newValue == "audio" {
                selectedPreset = "audio_only"
            } else {
                selectedPreset = "best_quality"
            }
        }
    }

    // MARK: - URL Input

    private var urlInput: some View {
        HStack(spacing: SiphonTheme.spacing8) {
            Image(systemName: "link")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(isFieldFocused && appearsActive ? SiphonTheme.accentText : .secondary)
                .accessibilityHidden(true)

            TextField(languageService.s("url_hint"), text: $url)
                .textFieldStyle(.plain)
                .font(.siphonSecondary)
                .focused($isFieldFocused)
                .accessibilityLabel(languageService.s("video_url"))
                .onSubmit {
                    initiateDownload()
                }

            if !url.isEmpty {
                Button {
                    url = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary)
                        .accessibilityHidden(true)
                }
                .buttonStyle(.siphonIcon(size: 20))
                .help(languageService.s("clear"))
                .accessibilityLabel(languageService.s("clear"))
                .transition(.opacity)
            }

            Button {
                if let clipboard = NSPasteboard.general.string(forType: .string),
                   let found = DownloadURLValidator.extractURLs(from: clipboard).first {
                    url = found
                    pasteFeedback.show(languageService.s("pasted"), isSuccess: true, duration: 1.2)
                } else {
                    NSSound.beep()
                }
            } label: {
                Image(systemName: pasteFeedback.isShowing ? "checkmark" : "doc.on.clipboard")
                    .font(.system(size: 12, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundColor(pasteFeedback.isShowing ? SiphonTheme.statusCompletedText : .secondary)
                    .accessibilityHidden(true)
            }
            .buttonStyle(.siphonIcon(size: 20))
            .help(languageService.s("paste_from_clipboard"))
            .accessibilityLabel(pasteFeedback.isShowing ? languageService.s("pasted") : languageService.s("paste_from_clipboard"))
        }
        .animation(SiphonAnimation.snappySpring, value: url.isEmpty)
        .padding(.horizontal, SiphonTheme.spacing10)
        .padding(.vertical, SiphonTheme.spacing6)
        .background(
            SiphonTheme.fieldBackground(cornerRadius: SiphonTheme.radiusControl, isFocused: isFieldFocused && appearsActive)
        )
        .clipShape(RoundedRectangle(cornerRadius: SiphonTheme.radiusControl, style: .continuous))
        .overlay(
            SiphonTheme.fieldBorder(cornerRadius: SiphonTheme.radiusControl, isFocused: isFieldFocused && appearsActive)
        )
    }

    // MARK: - Format & Preset Unified Row

    private var formatAndPresetRow: some View {
        HStack(spacing: SiphonTheme.spacing8) {
            // Segmented format toggle (Video / Audio)
            SiphonSegmentedPicker(
                selection: $selectedType,
                options: [
                    ("video", languageService.s("video")),
                    ("audio", languageService.s("audio"))
                ],
                horizontalPadding: SiphonTheme.spacing10
            )

            Spacer()

            // Compact Preset Picker
            SiphonMenuPicker(
                selection: $selectedPreset,
                sections: [
                    (
                        header: languageService.s("standard"),
                        options: DownloadPreset.allCases
                            .filter { selectedType == "video" ? $0 != .audioOnly : $0 == .audioOnly }
                            .map { preset in (value: preset.rawValue, title: preset.title(lang: languageService)) }
                    ),
                    (
                        header: languageService.s("custom"),
                        options: customPresets
                            .filter { selectedType == "video" ? $0.fileType.isVideo : $0.fileType.isAudio }
                            .map { preset in (value: "custom_" + preset.id.uuidString, title: preset.name) }
                    )
                ]
            )
            .controlSize(.small)
            .accessibilityLabel(languageService.s("menubar_preset"))
        }
    }

    // MARK: - Download Button

    private var downloadButton: some View {
        Button {
            initiateDownload()
        } label: {
            HStack(spacing: SiphonTheme.spacing6) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityHidden(true)
                Text(languageService.s("download_btn"))
                    .font(.siphonSecondarySemibold)
                Spacer()
                Text("⏎")
                    .font(.siphonMetadataMonoMedium)
                    .opacity(0.8)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.siphonPrimary)
        .disabled(url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .accessibilityLabel(languageService.s("download_btn"))
    }

    // MARK: - Active Downloads Concise List

    private var activeDownloadsSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(languageService.s("menubar_active_downloads"))
                    .font(.siphonMicroSemibold)
                    .foregroundColor(.secondary)
                Spacer()
                Text("\(downloadManager.downloadingDownloads.count)")
                    .font(.siphonMicroMonoSemibold)
                    .foregroundColor(SiphonTheme.statusDownloadingText)
            }
            .padding(.horizontal, 2)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            ForEach(downloadManager.downloadingDownloads.prefix(3)) { download in
                MenuBarActiveDownloadRow(download: download)
            }
        }
    }

    private func reconcileSelectedPreset() {
        guard selectedPreset.hasPrefix("custom_") else { return }
        let idString = String(selectedPreset.dropFirst(7))
        if !customPresets.contains(where: { $0.id.uuidString == idString }) {
            selectedPreset = selectedType == "audio" ? "audio_only" : "best_quality"
        }
    }

    // MARK: - Actions & Submission

    private func initiateDownload() {
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanURL.isEmpty else { return }

        // validate() already adds https:// to a bare host.
        if case .valid(_, let resolved) = DownloadURLValidator.validate(cleanURL) {
            submitToManager(resolvedURL: resolved)
        } else {
            NSSound.beep()
        }
    }

    private func submitToManager(resolvedURL: String) {
        downloadManager.addDownload(
            url: resolvedURL,
            options: Self.downloadOptions(selectedPreset: selectedPreset, selectedType: selectedType, customPresets: customPresets, userDefaults: UITestLaunchMode.storage)
        )
        url = ""
        MenuBarManager.shared.closePopover()
    }

    /// Starts from the same Preferences as the Add sheet and the Home drop target
    /// (save folder, embedding, fallback policy, default arguments), then applies
    /// the chosen preset's format choices on top.
    static func downloadOptions(
        selectedPreset: String,
        selectedType: String,
        customPresets: [CustomPreset],
        userDefaults: UserDefaults = .standard
    ) -> DownloadOptions {
        // The menu bar picks its own preset; Preferences' selection must not leak in.
        var options = DownloadOptions.defaultFromPreferences(userDefaults: userDefaults, applyingSelectedCustomPreset: false)
        // A deleted custom preset falls back to the standard preset instead of dropping the URL.
        if selectedPreset.hasPrefix("custom_"),
           let preset = customPresets.first(where: { $0.id.uuidString == String(selectedPreset.dropFirst(7)) }) {
            applyFormat(fileType: preset.fileType, resolution: preset.videoResolution, videoCodec: preset.videoCodec, audioCodec: preset.audioCodec, to: &options)
            options.applyCustomPresetExtras(preset)
        } else {
            let preset = DownloadPreset(rawValue: selectedPreset) ?? (selectedType == "audio" ? .audioOnly : .bestQuality)
            applyFormat(fileType: preset.fileType, resolution: preset.videoResolution, videoCodec: preset.videoCodec, audioCodec: preset.audioCodec, to: &options)
        }
        return options
    }

    private static func applyFormat(
        fileType: MediaFileType,
        resolution: VideoResolution,
        videoCodec: VideoCodec,
        audioCodec: AudioCodec,
        to options: inout DownloadOptions
    ) {
        options.fileType = fileType
        options.videoResolution = fileType.isVideo ? resolution : nil
        options.audioQuality = fileType.isAudio ? .best : nil
        options.videoCodec = videoCodec
        options.audioCodec = audioCodec
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(alignment: .center, spacing: SiphonTheme.spacing8) {
            Button {
                MenuBarManager.shared.closePopover()
                MenuBarManager.shared.showMainWindow()
            } label: {
                HStack(spacing: SiphonTheme.spacing6) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 11, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(languageService.s("show_main_window"))
                        .font(.siphonMetadataMedium)
                        .lineLimit(1)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundColor(.primary)
                .padding(.horizontal, SiphonTheme.spacing10)
                .frame(height: 28)
                .background(
                    SiphonTheme.pillBackground(isSelected: false, isHovered: isShowMainWindowHovered)
                )
                .clipShape(Capsule())
                .overlay(
                    SiphonTheme.pillBorder(isSelected: false, isHovered: isShowMainWindowHovered, showBorders: showBorders)
                )
            }
            .buttonStyle(.bouncy)
            .help(languageService.s("show_main_window"))
            .onHover { hovering in
                withAnimation(SiphonAnimation.hoverSpring) {
                    isShowMainWindowHovered = hovering
                }
            }

            Spacer(minLength: 0)

            Button {
                NSApp.terminate(nil)
            } label: {
                HStack(spacing: SiphonTheme.spacing6) {
                    Image(systemName: "power")
                        .font(.system(size: 11, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(languageService.s("quit"))
                        .font(.siphonMetadataMedium)
                        .lineLimit(1)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundColor(SiphonTheme.statusFailedText)
                .padding(.horizontal, SiphonTheme.spacing10)
                .frame(height: 28)
                .background(
                    SiphonTheme.tintedPillBackground(
                        tint: SiphonTheme.statusFailed,
                        opacity: isQuitHovered ? SiphonTheme.Opacity.fillPillHover + SiphonTheme.Opacity.tintBadge : SiphonTheme.Opacity.tintBadge
                    )
                )
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(
                            SiphonTheme.statusFailed.opacity(showBorders ? SiphonTheme.Opacity.borderIncreaseContrast : SiphonTheme.Opacity.borderCallout),
                            lineWidth: showBorders ? 1.5 : 1
                        )
                )
            }
            .buttonStyle(.bouncy)
            .help(languageService.s("quit"))
            .onHover { hovering in
                withAnimation(SiphonAnimation.hoverSpring) {
                    isQuitHovered = hovering
                }
            }
        }
    }
}

#if DEBUG
#Preview("Idle") { MenuBarView().previewEnvironment().frame(width: 360, height: 420) }

#Preview("One active") {
    MenuBarView().previewEnvironment(downloads: [PreviewFixtures.download(.downloading, progress: 0.42)]).frame(width: 360, height: 420)
}

#Preview("Several active") {
    MenuBarView().previewEnvironment(downloads: PreviewFixtures.mixedQueue).frame(width: 360, height: 420)
}
#endif

/// Observes its download so percent, speed and ETA update live; the
/// manager only republishes on status changes.
private struct MenuBarActiveDownloadRow: View {
    @ObservedObject var download: Download

    var body: some View {
        HStack(spacing: 7) {
            SiphonSpinner(size: 9, color: SiphonTheme.statusDownloadingText, lineWidth: 1.6)
                .accessibilityHidden(true)

            Text(download.displayTitle)
                .font(.siphonMetadataMedium)
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            Text(download.displayProgress)
                .font(.siphonMicroMonoMedium)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: SiphonTheme.radiusSmall, style: .continuous)
                .fill(Color.primary.opacity(SiphonTheme.Opacity.fillPill))
        )
        .clipShape(RoundedRectangle(cornerRadius: SiphonTheme.radiusSmall, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(AccessibilityID.menuBarRow)
    }
}
