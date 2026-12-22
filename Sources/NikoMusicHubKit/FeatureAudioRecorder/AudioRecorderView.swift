import AppKit
import SwiftUI

public struct AudioRecorderView: View {
    let context: ToolContext
    /// Owned by the feature session (`viewModel(for:)`), not by this view.
    @ObservedObject private var viewModel: AudioRecorderViewModel
    /// Persisted settings, observed so a max-duration change made in Settings
    /// reaches this (cached, never re-appearing) pane.
    @ObservedObject private var appSettings: AppSettingsObserver
    /// The app's Output Inbox, the source of the take list. Observed here so a
    /// new take re-renders the page; the view model does not republish it.
    @ObservedObject private var outputInbox: OutputInboxModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lastPersistedMaxDurationMinutes: Int?
    // NMH-142: the Record/Stop capsule is a custom `.plain` Button, so track
    // keyboard focus explicitly (NMH-133 pattern) for Full Keyboard Access.
    @FocusState private var filenameFocused: Bool
    @FocusState private var recordButtonFocused: Bool
    @Environment(\.hubToolIsActive) private var isActiveTool

    public init(context: ToolContext, viewModel: AudioRecorderViewModel) {
        self.context = context
        self.viewModel = viewModel
        self.appSettings = context.appSettings
        self.outputInbox = viewModel.outputInbox
        _lastPersistedMaxDurationMinutes = State(initialValue: viewModel.maxDurationMinutes)
    }

    public var body: some View {
        HubInspectorPage(
            header: { header },
            live: { liveSection },
            primary: { captureCard },
            list: { recordingsList },
            inspector: { inspectorGroups },
            action: { controlSection },
            cancelKey: HubPageKey("Stop", isEnabled: viewModel.isCaptureActive) {
                Task { await viewModel.stopRecording() }
            }
        )
        .onAppear {
            syncMaxDurationFromSettings()
            viewModel.onAppear()
        }
        // The pane stays mounted while another tool is shown: Space must not reach
        // the record button there.
        .onChange(of: isActiveTool) { _, active in
            if !active { recordButtonFocused = false }
        }
        .onChange(of: appSettings.settings.maxRecordingDurationMinutes) { _, _ in
            syncMaxDurationFromSettings()
        }
        .onChange(of: viewModel.maxDurationMinutes) { _, newValue in
            let normalized = RecordingDurationOptions.normalized(newValue)
            guard normalized != lastPersistedMaxDurationMinutes else { return }
            persistMaxDuration(minutes: newValue)
        }
    }

    @ViewBuilder
    private var liveSection: some View {
        permissionSection
        incompatibleSection
        errorSection
        handoffWarningSection
    }

    @ViewBuilder
    private var saveConfirmationBanner: some View {
        if viewModel.showSaveConfirmation, let url = viewModel.lastRecordedURL {
            VStack(alignment: .leading, spacing: HubDesignSystem.Spacing.inlineGap) {
                // Narrow-main-column adaptation: at the 1020pt minimum width
                // the recorder column is ~300pt, so the wide row reports its
                // genuine unconstrained ideal (fixedSize labels/buttons) and
                // ViewThatFits falls through to the stacked arrangement
                // instead of crushing the text and wrapping buttons tall.
                ViewThatFits(in: .horizontal) {
                    saveBannerWideRow(for: url)
                    saveBannerNarrowStack(for: url)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: HubToolLayout.maxContentWidth)
        }
    }

    @ViewBuilder
    private var handoffWarningSection: some View {
        if viewModel.showSaveConfirmation, viewModel.lastRecordedURL != nil,
           let warning = viewModel.handoffWarningMessage {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
                .font(HubDesignSystem.Typography.bodySmall())
                .foregroundStyle(HubDesignSystem.Colors.warning)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: HubToolLayout.maxContentWidth, alignment: .leading)
        }
    }

    private var saveStatusLabel: some View {
        Label("Recording saved", systemImage: "checkmark.circle.fill")
            .font(HubDesignSystem.Typography.body())
            .foregroundStyle(HubDesignSystem.Colors.success)
    }

    private func saveBannerRevealButton(for url: URL) -> some View {
        HubLabeledButton(
            icon: "folder",
            label: "Reveal",
            style: .secondary
        ) {
            context.fileActions.revealInFinder(url)
        }
    }

    private func saveBannerOpenButton(for url: URL) -> some View {
        HubLabeledButton(
            icon: "arrow.up.forward.app",
            label: "Open",
            style: .secondary
        ) {
            NSWorkspace.shared.open(url)
        }
    }

    private var saveBannerDismissButton: some View {
        HubLabeledButton(
            icon: "xmark",
            label: "Dismiss",
            style: .ghost
        ) {
            viewModel.dismissSaveConfirmation()
        }
    }

    private func saveBannerWideRow(for url: URL) -> some View {
        HStack(spacing: HubDesignSystem.Spacing.controlGap) {
            saveStatusLabel
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 8)

            saveBannerRevealButton(for: url)
                .fixedSize(horizontal: true, vertical: false)

            saveBannerOpenButton(for: url)
                .fixedSize(horizontal: true, vertical: false)

            saveBannerDismissButton
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func saveBannerNarrowStack(for url: URL) -> some View {
        VStack(alignment: .leading, spacing: HubDesignSystem.Spacing.inlineGap) {
            saveStatusLabel

            HStack(spacing: HubDesignSystem.Spacing.controlGap) {
                saveBannerRevealButton(for: url)
                saveBannerOpenButton(for: url)
            }

            saveBannerDismissButton
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        ToolHeaderBlock(
            title: "Audio Recorder",
            statusText: statusText,
            statusColor: statusColor
        )
    }

    private var captureCard: some View {
        VStack(alignment: .center, spacing: HubDesignSystem.Spacing.controlGap) {
            if viewModel.showSaveConfirmation, viewModel.lastRecordedURL != nil {
                saveConfirmationBanner
            } else {
                RecorderTimeLabel(meter: viewModel.meter, isRecording: viewModel.isRecording)
            }
            // Reference rule: live surfaces are hidden at rest — the level
            // meter only appears while a recording is actually running.
            if viewModel.isRecording {
                RecorderMeterSection(meter: viewModel.meter, isRecording: viewModel.isRecording)
            }
            if let message = viewModel.captureStartupMessage {
                Text(message)
                    .font(HubDesignSystem.Typography.bodySmall())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(viewModel.showSaveConfirmation
                 ? (viewModel.lastRecordedURL?.lastPathComponent ?? viewModel.proposedFilename)
                 : viewModel.proposedFilename)
                .font(HubDesignSystem.Typography.caption())
                .foregroundStyle(HubDesignSystem.Palette.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(HubDesignSystem.Spacing.cardPadding)
        .hubCard(cornerRadius: HubDesignSystem.Radius.card)
    }

    private var filenameDisplay: some View {
        TextField(viewModel.proposedFilename, text: $viewModel.filenameOverride)
            .textFieldStyle(.plain)
            .font(HubDesignSystem.Typography.bodySmall())
            .focused($filenameFocused)
            .hubInspectorRow()
            .overlay {
                if filenameFocused {
                    RoundedRectangle(cornerRadius: HubDesignSystem.Radius.row, style: .continuous)
                        .strokeBorder(HubDesignSystem.Palette.focus, lineWidth: 2)
                }
            }
            .accessibilityLabel("Recording filename")
            .disabled(viewModel.isCaptureActive)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }

    private var controlSection: some View {
        ZStack {
            Button {
                toggleRecording()
            } label: {
                HStack(spacing: 8) {
                    if viewModel.isCaptureActive {
                        Circle()
                            .fill(HubDesignSystem.Palette.danger)
                            .frame(width: 10, height: 10)
                            .animation(
                                reduceMotion ? nil : .easeInOut(duration: 0.8).repeatForever(autoreverses: true),
                                value: viewModel.isRecording
                            )
                    }
                    Label(
                        viewModel.isCaptureActive ? "Stop" : "Record",
                        systemImage: viewModel.isCaptureActive ? "stop.fill" : "record.circle"
                    )
                    .font(HubDesignSystem.Typography.body())
                    .fontWeight(.semibold)
                }
                .foregroundStyle(HubDesignSystem.Palette.canvas)
                .frame(maxWidth: .infinity)
                .frame(height: HubDesignSystem.Size.buttonMinHeight)
                .padding(.horizontal, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // NMH-142 (K11): FKA pattern from the BPM tap pad (NMH-029) — Tab
            // lands here with a visible ring, Space toggles recording. Handling the
            // key consumes it so the Button does not fire twice.
            .focusable()
            .focusEffectDisabled()
            .focused($recordButtonFocused)
            .onKeyPress(.space) {
                guard isActiveTool else { return .ignored }
                return .handledAfterViewUpdate { toggleRecording() }
            }
            .background {
                RoundedRectangle(cornerRadius: HubDesignSystem.Radius.button, style: .continuous)
                    .fill(viewModel.isCaptureActive ? HubDesignSystem.Palette.danger : HubDesignSystem.Palette.indicator)
            }
            .overlay {
                if recordButtonFocused {
                    RoundedRectangle(cornerRadius: HubDesignSystem.Radius.button, style: .continuous)
                        .strokeBorder(HubDesignSystem.Palette.focus, lineWidth: 2)
                }
            }
            .disabled(viewModel.recordingState == .stopping)
            .accessibilityLabel(viewModel.isCaptureActive ? "Stop recording" : "Start recording")

        }
    }

    /// Shared Record/Stop toggle for the capsule Button action and the FKA
    /// Space handler (NMH-142) — one path so both stay in sync.
    private func toggleRecording() {
        if viewModel.isCaptureActive {
            Task { await viewModel.stopRecording() }
        } else {
            Task { await viewModel.startRecording() }
        }
    }

    @ViewBuilder
    private var inspectorGroups: some View {
        HubInspectorGroup("Filename") {
            filenameDisplay
        }
        HubInspectorGroup("Max duration") {
            HubStepSlider(
                "Max duration",
                selection: $viewModel.maxDurationMinutes,
                steps: RecordingDurationOptions.supportedMinutes,
                label: RecordingDurationOptions.chipLabel(for:),
                help: RecordingDurationOptions.label(for:)
            )
            .disabled(viewModel.isCaptureActive)
            .opacity(viewModel.isCaptureActive ? 0.45 : 1)
        }
    }

    private var recordingsList: some View {
        ToolOutputShelf(
            title: "Recordings",
            items: viewModel.recentOutputs,
            emptyText: "No recordings yet",
            subtitle: { recordingSubtitle(for: $0) },
            onReveal: { context.fileActions.revealInFinder($0.fileURL) },
            onOpen: { NSWorkspace.shared.open($0.fileURL) }
        )
    }

    private func recordingSubtitle(for item: OutputInboxItem) -> String? {
        var parts: [String] = []
        if let durationText = item.metadata["duration"], let label = Self.durationLabel(for: durationText) {
            parts.append(label)
        }
        parts.append(HubRelativeTime.string(for: item.createdAt))
        return parts.joined(separator: " · ")
    }

    /// A damaged or hand-edited inbox store can hold "nan", "inf", huge or
    /// negative values; `Int(_:)` traps on the first three.
    static func durationLabel(for durationText: String) -> String? {
        guard let duration = TimeInterval(durationText),
              duration.isFinite, duration >= 0, duration < Double(Int.max) else { return nil }
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    @ViewBuilder
    private var errorSection: some View {
        if case .error(let error) = viewModel.recordingState {
            errorCard(for: error)
                .frame(maxWidth: HubToolLayout.maxContentWidth)
        }
    }

    @ViewBuilder
    private var permissionSection: some View {
        if viewModel.recordingState == .permissionNeeded {
            VStack(alignment: .leading, spacing: 12) {
                Label(
                    viewModel.savedRecordingIsSilent ? "Recording Is Silent" : "Permission Required",
                    systemImage: "lock.shield"
                )
                    .font(HubDesignSystem.Typography.sectionTitle())
                    .foregroundStyle(HubDesignSystem.Colors.danger)

                if viewModel.savedRecordingIsSilent {
                    Text("The recording was saved, but it is silent. If audio was playing, macOS may be blocking system-audio capture.")
                        .font(HubDesignSystem.Typography.bodySmall())
                        .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("Audio Recorder captures your Mac's system audio (not your microphone). In System Settings, enable Niko Music Hub under Screen & System Audio Recording.")
                    .font(HubDesignSystem.Typography.bodySmall())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: HubDesignSystem.Spacing.controlGap) {
                    HubLabeledButton(
                        icon: "lock.shield",
                        label: "Open Settings",
                        style: .secondary
                    ) {
                        SystemPrivacySettings.openSystemAudioRecordingSettings()
                    }

                    HubLabeledButton(
                        icon: "arrow.clockwise",
                        label: "Try Again",
                        style: .primary
                    ) {
                        Task { await viewModel.startRecording() }
                    }
                }
            }
            .padding(12)
            .hubCard(cornerRadius: HubDesignSystem.Radius.row, state: .warning)
            .frame(maxWidth: HubToolLayout.maxContentWidth)
        }
    }

    @ViewBuilder
    private var incompatibleSection: some View {
        if case .incompatibleMacOS(let version) = viewModel.recordingState {
            VStack(alignment: .leading, spacing: 12) {
                Label("macOS Too Old", systemImage: "laptopcomputer")
                    .font(HubDesignSystem.Typography.sectionTitle())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)

                Text("Audio Recorder requires macOS 14.2 or later. This Mac has \(version).")
                    .font(HubDesignSystem.Typography.bodySmall())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: HubDesignSystem.Spacing.controlGap) {
                    HubLabeledButton(
                        icon: "xmark",
                        label: "Dismiss",
                        style: .secondary
                    ) {
                        viewModel.dismissError()
                    }
                }
            }
            .padding(12)
            .hubCard(cornerRadius: HubDesignSystem.Radius.row, state: .disabled)
            .frame(maxWidth: HubToolLayout.maxContentWidth)
        }
    }

    @ViewBuilder
    private func errorCard(for error: RecorderError) -> some View {
        let card = Self.cardFor(error, keptTake: viewModel.keptPartialTakeURL)
        StandardErrorCard(card: card) { action in
            switch action {
            case .tryAgain:
                Task { await viewModel.startRecording() }
            case .openSystemSettings:
                SystemPrivacySettings.openSystemAudioRecordingSettings()
            case .revealInFinder:
                // NMH-043: the write-error card's Show Output Folder action
                // reveals the output folder; it must not fall through to break.
                // A kept partial take is revealed itself.
                context.fileActions.revealInFinder(
                    viewModel.keptPartialTakeURL ?? appSettings.settings.outputFolder.url
                )
            case .dismiss:
                viewModel.dismissError()
            case .openHubSettingsHelpers, .installHelperTools, .chooseToolPath, .openTerminal, .clearHistory:
                break
            }
        }
    }

    static func keptTakeSentence(_ url: URL?) -> String {
        guard let url else { return "" }
        return " The audio recorded before the error was kept as “\(url.lastPathComponent)”. It may be incomplete."
    }

    static func cardFor(_ error: RecorderError, keptTake: URL?) -> AppErrorCard {
        let keptTakeSentence = keptTakeSentence(keptTake)
        let showKeptTake = keptTake.map { _ in
            AppErrorCard.RecoveryAction(label: "Show Kept Take", style: .secondary, action: .revealInFinder)
        }
        switch error {
        case .permissionDenied:
            return AppErrorCard(
                category: .permission,
                label: "Permission Required",
                icon: "lock.shield",
                body: "Audio Recorder captures your Mac's system audio (not your microphone). In System Settings, enable Niko Music Hub under Screen & System Audio Recording.",
                recoveryActions: [
                    AppErrorCard.RecoveryAction(
                        label: "Open System Audio Recording Settings",
                        style: .secondary,
                        action: .openSystemSettings
                    ),
                    AppErrorCard.RecoveryAction(label: "Try Again", style: .primary, action: .tryAgain)
                ]
            )
        case .permissionRestricted:
            return AppErrorCard(
                category: .permission,
                label: "Recording Restricted",
                icon: "exclamationmark.shield",
                body: "System audio recording is restricted on this device (MDM or parental controls).",
                recoveryActions: [
                    AppErrorCard.RecoveryAction(label: "Dismiss", style: .secondary, action: .dismiss)
                ]
            )
        case .apiError(let message):
            return AppErrorCard(
                category: .permission,
                label: "Audio Capture Failed",
                icon: "waveform.badge.xmark",
                body: message + keptTakeSentence,
                recoveryActions: [showKeptTake].compactMap { $0 } + [
                    AppErrorCard.RecoveryAction(label: "Open System Settings", style: .secondary, action: .openSystemSettings),
                    AppErrorCard.RecoveryAction(label: "Try Again", style: .primary, action: .tryAgain)
                ]
            )
        case .writeError:
            return AppErrorCard(
                category: .conversionFile,
                label: "Could Not Save Recording",
                icon: "externaldrive.badge.xmark",
                body: "Check available disk space. The output folder may be full or on a read-only volume." + keptTakeSentence,
                recoveryActions: [
                    showKeptTake
                        ?? AppErrorCard.RecoveryAction(label: "Show Output Folder", style: .secondary, action: .revealInFinder),
                    AppErrorCard.RecoveryAction(label: "Try Again", style: .primary, action: .tryAgain)
                ]
            )
        case .outputRefused(let message):
            return AppErrorCard(
                category: .conversionFile,
                label: "Output Folder Not Allowed",
                icon: "folder.badge.minus",
                body: message,
                recoveryActions: [
                    AppErrorCard.RecoveryAction(label: "Dismiss", style: .secondary, action: .dismiss)
                ]
            )
        case .settingsUnreadable:
            return AppErrorCard(
                category: .conversionFile,
                label: "Settings Couldn’t Be Read",
                icon: "gearshape.trianglebadge.exclamationmark",
                body: error.errorDescription ?? "",
                recoveryActions: [
                    AppErrorCard.RecoveryAction(label: "Try Again", style: .primary, action: .tryAgain),
                    AppErrorCard.RecoveryAction(label: "Dismiss", style: .secondary, action: .dismiss)
                ]
            )
        case .verificationFailed:
            return AppErrorCard(
                category: .conversionFile,
                label: "Recording Verification Failed",
                icon: "checkmark.shield",
                body: "The recorded file could not be verified. It may be corrupted." + keptTakeSentence,
                recoveryActions: [showKeptTake].compactMap { $0 } + [
                    AppErrorCard.RecoveryAction(label: "Try Again", style: .primary, action: .tryAgain)
                ]
            )
        case .noAudioCaptured:
            return AppErrorCard(
                category: .conversionFile,
                label: "No Audio Received",
                icon: "waveform.badge.exclamationmark",
                body: "The recorder did not receive system audio. Start playback in another app, then try again. If audio is already playing, check its output device." + keptTakeSentence,
                recoveryActions: [showKeptTake].compactMap { $0 } + [
                    AppErrorCard.RecoveryAction(label: "Try Again", style: .primary, action: .tryAgain)
                ]
            )
        case .incompatibleMacOS(let minimum, let current):
            return AppErrorCard(
                category: .permission,
                label: "macOS Too Old",
                icon: "laptopcomputer",
                body: "Audio Recorder requires macOS \(minimum) or later. This Mac has \(current).",
                recoveryActions: [
                    AppErrorCard.RecoveryAction(label: "Dismiss", style: .secondary, action: .dismiss)
                ]
            )
        }
    }

    private var statusText: String {
        switch viewModel.recordingState {
        case .idle:
            return ""
        case .permissionNeeded:
            return viewModel.savedRecordingIsSilent ? "Recording is silent" : "Permission required"
        case .incompatibleMacOS(let version):
            return "macOS \(version) not supported"
        case .starting:
            return "Starting…"
        case .recording:
            return "Recording…"
        case .reconnecting:
            return "Reconnecting audio…"
        case .stopping:
            return "Stopping…"
        case .error(let error):
            return Self.cardFor(error, keptTake: nil).label
        }
    }

    private var statusColor: Color {
        switch viewModel.recordingState {
        case .idle:
            return HubDesignSystem.Palette.textSecondary
        case .permissionNeeded, .incompatibleMacOS:
            return HubDesignSystem.Colors.warning
        case .starting, .reconnecting:
            return HubDesignSystem.Colors.warning
        case .recording, .stopping:
            return HubDesignSystem.Colors.success
        case .error:
            return HubDesignSystem.Colors.danger
        }
    }

    private func persistMaxDuration(minutes: Int) {
        let normalized = RecordingDurationOptions.normalized(minutes)
        let previous = lastPersistedMaxDurationMinutes ?? normalized
        do {
            try context.settingsStore.updateSettings { settings in
                settings.maxRecordingDurationMinutes = normalized
            }
            lastPersistedMaxDurationMinutes = normalized
        } catch {
            context.diagnostics.scoped(to: .recorder).log(.error, "Failed to persist max recording duration: \(error)")
            viewModel.maxDurationMinutes = previous
        }
    }

    private func syncMaxDurationFromSettings() {
        let normalized = RecordingDurationOptions.normalized(appSettings.settings.maxRecordingDurationMinutes)
        guard viewModel.maxDurationMinutes != normalized else { return }
        viewModel.maxDurationMinutes = normalized
        lastPersistedMaxDurationMinutes = normalized
    }
}

/// The time of the take. It observes the meter itself, so a tick redraws this label and not the page.
private struct RecorderTimeLabel: View {
    @ObservedObject var meter: RecorderMeterModel
    let isRecording: Bool

    // Bare display type — a timer is not a bounded object, so no card (DS:
    // "cards only for bounded objects").
    var body: some View {
        Text(formattedTime)
            .font(HubDesignSystem.Typography.readout())
            .monospacedDigit()
            .foregroundStyle(isRecording ? HubDesignSystem.Palette.textPrimary : HubDesignSystem.Palette.textTertiary)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    private var formattedTime: String {
        let seconds = meter.elapsedSeconds
        return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
    }
}

/// The level of the take. It observes the meter itself, so a level redraws this meter and not the page.
private struct RecorderMeterSection: View {
    @ObservedObject var meter: RecorderMeterModel
    let isRecording: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        RecorderLevelMeterView(
            peaks: meterPeaks,
            progress: Double(meter.level?.peak ?? 0),
            isEnabled: isRecording
        )
        .frame(maxWidth: .infinity)
        .opacity(isRecording ? 1 : 0.35)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: meter.level?.peak)
    }

    private static let meterShape: [Double] = [
        0.10, 0.24, 0.52, 0.80, 0.58, 0.36, 0.62, 0.90,
        0.76, 0.48, 0.28, 0.18,
    ]

    private var meterPeaks: [Double] {
        let peak = Double(meter.level?.peak ?? 0)
        guard peak > 0 else {
            return Self.meterShape.map { $0 * 0.08 }
        }
        return Self.meterShape.enumerated().map { index, value in
            let pulse = 0.62 + (Double(index % 4) * 0.11)
            return min(max(value * peak * pulse, 0.03), 1)
        }
    }
}

/// The recording level meter: a peak-bar strip with a progress line, on a card.
private struct RecorderLevelMeterView: View {
    @Environment(\.layoutDirection) private var layoutDirection

    let peaks: [Double]
    let progress: Double
    let isEnabled: Bool

    var body: some View {
        meter
            .padding(6)
            .hubCard(
                cornerRadius: HubDesignSystem.Radius.row,
                state: isEnabled ? .normal : .disabled
            )
    }

    private var meter: some View {
        GeometryReader { geometry in
            Group {
                if normalizedPeaks.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform.slash")
                            .font(.system(size: 13, weight: .medium))
                        Text("No waveform")
                            .font(HubDesignSystem.Typography.caption())
                    }
                    .foregroundStyle(HubDesignSystem.Palette.textTertiary)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                } else {
                    ZStack(alignment: .leading) {
                        Canvas { context, size in
                            drawPeaks(context: &context, size: size)
                        }

                        if clampedProgress > 0 {
                            let x = clampedProgress * geometry.size.width
                            Rectangle()
                                .fill(HubDesignSystem.Palette.accent.opacity(0.9))
                                .frame(width: 2)
                                .offset(x: layoutDirection == .rightToLeft ? geometry.size.width - x : x)
                        }
                    }
                    // Canvas and offset(x:) use physical origin; keep leading as left.
                    .flipsForRightToLeftLayoutDirection(false)
                }
            }
            .contentShape(Rectangle())
        }
        .frame(height: 44)
    }

    private var normalizedPeaks: [Double] {
        peaks.map { min(max($0.isFinite ? $0 : 0, 0), 1) }
    }

    private var clampedProgress: CGFloat {
        CGFloat(min(max(progress.isFinite ? progress : 0, 0), 1))
    }

    private func drawPeaks(context: inout GraphicsContext, size: CGSize) {
        let values = normalizedPeaks
        guard !values.isEmpty else { return }

        let barWidth = size.width / CGFloat(values.count)
        let midY = size.height / 2
        for (index, peak) in values.enumerated() {
            let height = CGFloat(peak) * size.height * 0.78
            let x = layoutDirection == .rightToLeft
                ? size.width - (CGFloat(index) + 1) * barWidth
                : CGFloat(index) * barWidth
            let rect = CGRect(
                x: x + barWidth * 0.15,
                y: midY - height / 2,
                width: max(barWidth * 0.7, 1),
                height: max(height, 1)
            )
            // A bar counts as played only once its end edge is reached, so progress 0 lights no bars.
            let played = Double(index + 1) <= Double(clampedProgress) * Double(values.count)
            context.fill(
                Path(roundedRect: rect, cornerSize: CGSize(width: 1.5, height: 1.5)),
                with: .color(played ? HubDesignSystem.Palette.accent : HubDesignSystem.Palette.accent.opacity(0.62))
            )
        }
    }
}
