import AppKit
import StudioContract
import StudioUI
import SwiftUI

struct CreateTabView: View {
    @EnvironmentObject private var state: HubState
    @Environment(\.colorScheme) private var colorScheme

    private static func formatDuration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let m = seconds / 60
        let s = seconds % 60
        return s == 0 ? "\(m)m" : "\(m)m \(s)s"
    }

    var body: some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)

        VStack(alignment: .leading, spacing: 14) {
            if !state.settingsResetNotes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("Your saved settings were reset once for this version", systemImage: "arrow.counterclockwise.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(warnColor)
                        Spacer()
                        Button("OK") { state.dismissSettingsResetNote() }
                            .controlSize(.small)
                    }
                    ForEach(state.settingsResetNotes, id: \.self) { note in
                        Text("• \(note)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("The writing extras can be switched back on under Settings.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .studioGlass(tint: state.settings.glassTint, cornerRadius: 14)
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-Pilot").font(.title2.bold())
                        Text(state.useLiveBackend ? "Active: \(state.settings.effectiveModeLabel) (\(state.settings.stageSummary))" : "Mock mode (offline, $0). Switch to Live to run your \(state.settings.effectiveModeLabel) config.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("Run", selection: $state.useLiveBackend) {
                        Text("Mock").tag(false)
                        Text("Live (\(state.settings.effectiveModeLabel))").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 215)
                }

                if state.useLiveBackend && !state.missingKeysForActiveMode.isEmpty {
                    HStack {
                        Image(systemName: "key.fill").foregroundStyle(warnColor)
                        Text("Missing API key(s): \(state.missingKeysForActiveMode.joined(separator: ", "))")
                            .font(.caption)
                        Spacer()
                        Button("Open Keys") { state.activeTab = .keys }
                            .controlSize(.small)
                    }
                    .padding(8)
                    .background(warnColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                }

                HStack(spacing: 10) {
                    TextField("Project ID", text: $state.projectID)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 190)
                    TextField("Title", text: $state.title)
                        .textFieldStyle(.roundedBorder)
                }

                TextEditor(text: $state.summary)
                    .font(.body)
                    .frame(height: 110)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(
                        StudioAdaptiveColors.fieldSurface(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.85)
                    )

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Duration: \(Self.formatDuration(Int(state.durationSec)))")
                                .font(.caption.monospacedDigit())
                            Slider(value: $state.durationSec, in: 4...600, step: 1).frame(width: 170)
                        }
                        HStack(spacing: 4) {
                            ForEach([5, 15, 60, 180, 300, 600], id: \.self) { sec in
                                Button(Self.formatDuration(sec)) {
                                    state.durationSec = Double(sec)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .tint(Int(state.durationSec) == sec ? Color.accentColor : Color.secondary)
                            }
                        }
                    }
                    StudioStylePicker(
                        selection: $state.stylePreset,
                        styles: state.availableStyles,
                        favoriteIDs: state.settings.favoriteStyles,
                        onToggleFavorite: { state.toggleFavoriteStyle($0) },
                        onReload: { state.reloadStyles() },
                        onOpenFolder: { state.openStylesFolder() }
                    )
                }

                VStack(alignment: .leading, spacing: 8) {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                        GridRow {
                            Toggle("Pause before rendering", isOn: $state.pauseForReview)
                                .font(.caption)
                                .help("Stop after writing the script so you can edit it in Shakespeare before generating video.")
                            Toggle("ElevenLabs voiceover", isOn: Binding(
                                get: { state.settings.audio.isElevenLabsEnabled },
                                set: { on in
                                    state.settings.audio.provider = on ? .elevenlabs : .off
                                    if on { state.settings.audio.videoModelAudio = false }
                                    state.persistSettings()
                                }
                            ))
                            .font(.caption)
                            .help("Generates narration with ElevenLabs and automatically mutes built-in video-model audio so nothing is generated twice.")
                        }
                        GridRow {
                            Toggle("Check finished clips (report only)", isOn: $state.settings.review.autoReview)
                                .font(.caption)
                                .help("Checks finished clips for black frames, freezes, or wrong length (free, on your Mac) and reports what it finds. Nothing is rewritten or rendered again.")
                                .onChange(of: state.settings.review.autoReview) { _, _ in state.persistSettings() }
                            Toggle("AI visual critic (paid)", isOn: $state.settings.review.vlmReviewEnabled)
                                .font(.caption)
                                .disabled(!state.settings.review.autoReview)
                                .help("Sends screenshots of each finished shot to a vision AI to check style, framing, and glitches. Optional — uses your cloud API key.")
                                .onChange(of: state.settings.review.vlmReviewEnabled) { _, _ in state.persistSettings() }
                        }
                    }
                    if state.settings.review.autoReview {
                        HStack(spacing: 16) {
                            Stepper(
                                "Pass score: \(state.settings.review.minScore)/10",
                                value: $state.settings.review.minScore,
                                in: 5...9
                            )
                            .font(.caption.monospacedDigit())
                            .onChange(of: state.settings.review.minScore) { _, _ in state.persistSettings() }
                        }
                        .foregroundStyle(Color.secondary)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: state.settings.review.autoReview)

                // Live request-aware model suggestion bar
                let rec = state.currentRecommendation
                let alreadyOptimal = rec.matches(state.settings)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "wand.and.stars")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                        Text("Suggested for this request:")
                            .font(.caption.weight(.semibold))
                        Text("\(rec.intent.displayName) · \(Int(rec.overallBalanceScore.rounded()))/100")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                        Text(rec.peakRAMGB > 0 ? "~\(rec.peakRAMGB)/\(rec.ramCapGB) GB" : "0 GB GPU")
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background((rec.fitsWithinRAMCap ? okColor : warnColor).opacity(0.16), in: Capsule())
                            .foregroundStyle(rec.fitsWithinRAMCap ? okColor : warnColor)
                        Spacer()
                        if alreadyOptimal {
                            Label("Optimal Active", systemImage: "checkmark.circle.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(okColor)
                        } else {
                            Button {
                                state.applyRecommendedCombo()
                            } label: {
                                Label("Apply Suggested", systemImage: "sparkles")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        if let altPreset = rec.recommendedAlternativePreset {
                            Button("Use \(altPreset.displayName)") {
                                state.applyRecommendedCombo(presetOverride: altPreset)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Button("Tune") {
                            state.activeTab = .models
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Text("\(rec.script.displayName) → \(rec.texture.displayName) → \(rec.video.displayName)\(state.settings.audio.isElevenLabsEnabled ? " + \(rec.audio.displayName)" : "")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let hint = rec.hybridUpgradeHint {
                        Text(hint)
                            .font(.caption2)
                            .foregroundStyle(warnColor)
                    }
                }
                .padding(10)
                .background(
                    StudioAdaptiveColors.subSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.85)
                )

                HStack(spacing: 10) {
                    Button {
                        state.startAutoPilot()
                    } label: {
                        Label(state.phase.isActive ? "Running…" : "Generate Video", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(state.phase.isActive || state.isBenchmarking)

                    if state.phase == .waitingForReview {
                        Button("Open in Shakespeare") { state.openSiblingApp(.shakespeare) }
                            .buttonStyle(.bordered)
                        Button("Continue to Render") { state.continueAfterReview() }
                            .buttonStyle(.borderedProminent)
                    }

                    if state.phase.isActive {
                        Button("Stop") { state.stopActiveRun() }
                            .buttonStyle(.bordered)
                    }

                    if state.phase == .done {
                        Button("Reveal final.mp4") { state.revealFinalVideo() }
                            .buttonStyle(.bordered)
                    }

                    if !state.createRunReport.isEmpty && !state.phase.isActive {
                        Button {
                            state.copyToClipboard(state.createRunReport, label: "run report")
                        } label: {
                            Label("Copy report", systemImage: "doc.on.clipboard")
                        }
                        .buttonStyle(.bordered)
                        .help("Copies what each step of this run did, including any failed writing tries and steps that fell back, ready to paste into a chat.")
                    }

                    Spacer()
                    HStack(spacing: 6) {
                        if state.phase.isActive {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(state.phase.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(state.phase == .done ? okColor : Color.secondary)
                    }
                }

                if let steppedIn = state.createRunSummary, !state.phase.isActive {
                    Label(steppedIn, systemImage: "arrow.triangle.branch")
                        .font(.caption)
                        .foregroundStyle(warnColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
            .studioGlass(tint: state.settings.glassTint)

            // Quick open sibling apps
            HStack(spacing: 12) {
                Button {
                    state.openSiblingApp(.shakespeare)
                } label: {
                    Label("Open Shakespeare", systemImage: "pencil.line")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    state.openSiblingApp(.render)
                } label: {
                    Label("Open Render", systemImage: "film.stack")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    state.openFolder(state.paths.projectDirectory(id: state.sanitizedProjectID))
                } label: {
                    Label("Project Folder", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .padding(12)
            .studioGlass(tint: state.settings.glassTint, cornerRadius: 14)

            if state.createLiveState.hasContent {
                StudioLiveUnifiedPanel(
                    liveState: state.createLiveState,
                    glassTint: state.settings.glassTint,
                    compact: false,
                    title: "Live Studio Activity"
                )
            }

            if let review = state.latestReview {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(
                            review.passed ? "\(review.checkName) passed" : "\(review.checkName) flagged \(review.failedShots.count) shot\(review.failedShots.count == 1 ? "" : "s")",
                            systemImage: review.passed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.headline)
                        .foregroundStyle(review.passed ? okColor : warnColor)
                        Spacer()
                        Text("Report only · \(review.shortSummary)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }
                    ForEach(review.shots) { shot in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: shot.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(shot.passed ? okColor : StudioAdaptiveColors.error(for: colorScheme))
                                .font(.caption)
                            Text(shot.shotID)
                                .font(.caption.bold().monospaced())
                                .frame(width: 78, alignment: .leading)
                            // A score out of ten is shown only when the AI critic gave it.
                            Text(shot.judgesLooks ? "\(shot.score)/10" : (shot.passed ? "ok" : "flagged"))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(shot.passed ? okColor : warnColor)
                                .frame(width: 36, alignment: .leading)
                            Text(shot.details)
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .studioGlass(tint: state.settings.glassTint, cornerRadius: 14)
            }

            if !state.createLog.isEmpty {
                StudioLogBox(title: "Auto-Pilot Log", text: state.createLog, height: 180)
            }
        }
    }
}

struct AppsTabView: View {
    @EnvironmentObject private var state: HubState
    @Environment(\.colorScheme) private var colorScheme
    private let ramPresets = [30, 36, 40, 44]

    private var appItems: [ComponentStatus] {
        state.components.filter { $0.id == "shakespeare" || $0.id == "render" }
    }

    private var runtimeItems: [ComponentStatus] {
        state.components.filter { $0.id != "shakespeare" && $0.id != "render" }
    }

    var body: some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)
        let allRuntimeReady = !runtimeItems.isEmpty && runtimeItems.allSatisfy(\.installed)

        VStack(alignment: .leading, spacing: 14) {
            // Card 1: Native Studio Suite Apps
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Studio Suite Apps").font(.title3.bold())
                        Text("Detected \(state.physicalRAMGB) GB unified memory · Native Apple Silicon SwiftUI apps.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        state.refreshComponents()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                // Active Hub app card
                HStack(spacing: 12) {
                    StudioAppIconView(app: .hub, size: 46)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("StudioHub.app").font(.callout.weight(.semibold))
                            Text("Running")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(okColor.opacity(0.16), in: Capsule())
                                .foregroundStyle(okColor)
                        }
                        Text("Master auto-pilot director, shared model manager, runtime installer & Keychain hub.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(10)
                .background(
                    StudioAdaptiveColors.subSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.75)
                )

                ForEach(appItems) { item in
                    let isShakespeare = item.id == "shakespeare"
                    let appKind: AppWallpaper = isShakespeare ? .shakespeare : .render
                    HStack(spacing: 12) {
                        StudioAppIconView(app: appKind, size: 46)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.name).font(.callout.weight(.semibold))
                                Text(item.installed ? "Installed" : "App not found")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background((item.installed ? okColor : warnColor).opacity(0.16), in: Capsule())
                                    .foregroundStyle(item.installed ? okColor : warnColor)
                            }
                            Text(isShakespeare
                                 ? "Anti-slop script editor, slop linter & Sculta shotlist compiler."
                                 : "Sculta 3D blockout, Metal depth/lineart passes, ControlNet & video renderer.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if item.installed {
                            Button("Open") {
                                state.openSiblingApp(isShakespeare ? .shakespeare : .render)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        } else {
                            Button("Open /Applications") {
                                state.openFolder(URL(fileURLWithPath: "/Applications"))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(10)
                    .background(
                        StudioAdaptiveColors.subSurface(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.75)
                    )
                }
            }
            .padding(16)
            .studioGlass(tint: state.settings.glassTint)

            // Card 2: Standalone Local Runtime & Dependencies
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Local Runtime & Tools").font(.headline)
                            Text(allRuntimeReady ? "All Ready" : "Setup Needed")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background((allRuntimeReady ? okColor : warnColor).opacity(0.16), in: Capsule())
                                .foregroundStyle(allRuntimeReady ? okColor : warnColor)
                        }
                        Text("Installs standalone uv, Sculta v0.4.7, static arm64 ffmpeg + ffprobe, and Python 3.12 MLX/HF venvs — no Homebrew or Xcode CLT needed.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if state.isInstallingRuntime || state.isInstallingFFmpeg {
                        ProgressView().controlSize(.small)
                        Button("Cancel") {
                            state.cancelRuntimeInstall()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button {
                            state.installRuntime(includeMFlux: true)
                        } label: {
                            Label(allRuntimeReady ? "Update Runtime" : "Install Runtime", systemImage: "arrow.down.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

                VStack(spacing: 6) {
                    ForEach(runtimeItems) { item in
                        HStack(spacing: 10) {
                            Image(systemName: item.installed ? "checkmark.circle.fill" : "circle.dashed")
                                .foregroundStyle(item.installed ? okColor : warnColor)
                                .font(.callout)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name).font(.caption.weight(.semibold))
                                Text(item.detail).font(.caption2).foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                            if item.id == "ffmpeg" && !item.installed {
                                Button {
                                    state.installFFmpegOnly()
                                } label: {
                                    HStack(spacing: 4) {
                                        if state.isInstallingFFmpeg {
                                            ProgressView().controlSize(.mini)
                                        }
                                        Text(state.isInstallingFFmpeg ? "Installing…" : "Install FFmpeg")
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(state.isInstallingRuntime || state.isInstallingFFmpeg)
                            } else {
                                Text(item.installed ? "Ready" : "Missing")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background((item.installed ? okColor : Color.secondary).opacity(0.14), in: Capsule())
                                    .foregroundStyle(item.installed ? okColor : Color.secondary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            StudioAdaptiveColors.subSurface(for: colorScheme),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        state.openFolder(state.paths.modelsDirectory)
                    } label: {
                        Label("Models Cache Folder", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        state.openFolder(state.paths.binDirectory)
                    } label: {
                        Label("Runtime Binaries Folder", systemImage: "terminal")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()
                    Text("\(state.cachedModels.count) model\(state.cachedModels.count == 1 ? "" : "s") cached locally")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
            .studioGlass(tint: state.settings.glassTint)

            // Card 3: Unified Memory Cap (16–44 GB)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Unified Memory Cap: \(state.settings.ramCapGB) GB").font(.headline)
                        Text("Peak = largest single active stage (~\(state.estimatedPeakRAMGB) GB active / \(state.settings.ramCapGB) GB cap).")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    ForEach(ramPresets, id: \.self) { gb in
                        Button("\(gb) GB") {
                            state.setRAMCap(gb)
                        }
                        .buttonStyle(.bordered)
                        .tint(state.settings.ramCapGB == gb ? Color.accentColor : Color.secondary)
                        .controlSize(.small)
                    }
                }
                Slider(
                    value: Binding(
                        get: { Double(state.settings.ramCapGB) },
                        set: { state.setRAMCap(Int($0)) }
                    ),
                    in: 16...44,
                    step: 1
                )
                if let cmd = state.wiredLimitCommand {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(warnColor)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Extra Mac step needed above 36 GB")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(warnColor)
                            Text("Run once in Terminal after reboot to raise macOS wired GPU limit to \(state.settings.ramCapGB) GB:")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(cmd)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button("Copy Command") { state.copyToClipboard(cmd, label: "Terminal command") }
                            .controlSize(.small)
                    }
                    .padding(10)
                    .background(warnColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(16)
            .studioGlass(tint: state.settings.glassTint)

            if !state.runtimeLog.isEmpty {
                StudioLogBox(title: "Installer Log", text: state.runtimeLog, height: 190)
            }
        }
    }
}

struct ModelsTabView: View {
    @EnvironmentObject private var state: HubState
    @Environment(\.colorScheme) private var colorScheme
    private let presets = [30, 36, 40, 44]

    var body: some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)

        VStack(alignment: .leading, spacing: 14) {
            // 1-Click Preset Card
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Execution Mode: \(state.settings.effectiveModeLabel)").font(.headline)
                        Text(state.settings.stageSummary).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("Preset", selection: Binding(
                        get: { state.settings.effectivePreset },
                        set: { state.applyPreset($0) }
                    )) {
                        ForEach(ExecutionPreset.allCases) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 225)
                }
                Text("Hybrid preset runs Sculta 3D, Metal passes, ControlNet texture, and FFmpeg locally ($0), sending only Script LLM and Video to cloud APIs.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .studioGlass(tint: state.settings.glassTint)

            // Smart Auto-Select & Request-Aware Model Advisor Card
            let rec = state.currentRecommendation
            let alreadyApplied = rec.matches(state.settings)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Image(systemName: "wand.and.stars")
                                .foregroundStyle(Color.accentColor)
                            Text("Smart Model Auto-Select").font(.headline)
                            Text("\(Int(rec.overallBalanceScore.rounded()))/100 · \(rec.intent.displayName)")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.16), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                        Text("Balances accuracy (\(Int((rec.accuracyWeight * 100).rounded()))%) and efficiency (\(Int((rec.efficiencyWeight * 100).rounded()))%) within your \(rec.ramCapGB) GB cap and adapts to your request.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("Auto on cap/mode", isOn: $state.settings.autoSelectBestModels)
                        .font(.caption)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .help("Automatically re-selects the best balanced combo whenever you change Memory Limit, Execution Mode, or Refresh Models.")
                        .onChange(of: state.settings.autoSelectBestModels) { _, enabled in
                            if enabled {
                                state.applyRecommendedCombo(announce: false)
                            } else {
                                state.persistSettings()
                            }
                        }

                    Button {
                        state.applyRecommendedCombo()
                    } label: {
                        Label(alreadyApplied ? "Optimal Active" : "Auto-Select Best Combo", systemImage: alreadyApplied ? "checkmark.circle.fill" : "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    TextField("Describe what you want to make (leave blank to use Create brief)…", text: $state.recommendationRequest)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    if !state.recommendationRequest.isEmpty {
                        Button("Clear") { state.recommendationRequest = "" }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    Picker("Balance", selection: $state.settings.modelBalancePreference) {
                        ForEach(ModelBalancePreference.allCases) { pref in
                            Text(pref.shortLabel).tag(pref)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 265)
                    .onChange(of: state.settings.modelBalancePreference) { _, _ in
                        if state.settings.autoSelectBestModels {
                            state.applyRecommendedCombo(announce: false)
                        } else {
                            state.persistSettings()
                        }
                    }
                }

                // Quick request presets for instant comparison
                HStack(spacing: 6) {
                    Text("Try request:").font(.caption2).foregroundStyle(.secondary)
                    ForEach([
                        ("Cinematic 35mm", "Cinematic 35mm photorealistic documentary hero shot with dramatic dusk lighting"),
                        ("Strict 3D CAD", "Strict 3D mechanical cutaway showing exact gear ratios and 12-degree ramp physics"),
                        ("Fast 10m Explainer", "Fast lightweight 10-minute YouTube tutorial explainer on a budget"),
                        ("Anime / Stickman", "Stylized anime and colored stickman lineart comedy short")
                    ], id: \.0) { label, sample in
                        Button(label) {
                            state.recommendationRequest = sample
                            if state.settings.autoSelectBestModels {
                                state.applyRecommendedCombo(announce: false)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    Spacer()
                    Text(rec.peakRAMGB > 0 ? "Peak: ~\(rec.peakRAMGB)/\(rec.ramCapGB) GB (\(max(0, rec.ramHeadroomGB)) GB free)" : "Peak: 0 GB local GPU")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(rec.fitsWithinRAMCap ? okColor : warnColor)
                }

                // Detected signals + per-stage recommendations
                HStack(spacing: 5) {
                    ForEach(rec.detectedSignals, id: \.self) { sig in
                        Text(sig)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(StudioAdaptiveColors.pillMutedBg(for: colorScheme), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    recommendationRow(rec.script, icon: "pencil.line", title: "1. Script")
                    recommendationRow(rec.texture, icon: "paintbrush", title: "2. Texture")
                    recommendationRow(rec.video, icon: "film", title: "3. Video")
                    if state.settings.audio.isElevenLabsEnabled {
                        recommendationRow(rec.audio, icon: "waveform", title: "4. Voiceover")
                    }
                    if state.settings.review.vlmReviewEnabled {
                        recommendationRow(rec.vlmCritic, icon: "eye", title: "5. Vision QA")
                    }
                }
                .padding(10)
                .background(
                    StudioAdaptiveColors.subSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.75)
                )

                if let hint = rec.hybridUpgradeHint {
                    HStack(spacing: 8) {
                        Image(systemName: "lightbulb.fill")
                            .foregroundStyle(warnColor)
                            .font(.caption)
                        Text(hint)
                            .font(.caption2)
                            .foregroundStyle(.primary)
                        Spacer()
                        if let altPreset = rec.recommendedAlternativePreset {
                            Button("Apply as \(altPreset.displayName)") {
                                state.applyRecommendedCombo(presetOverride: altPreset)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(8)
                    .background(warnColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(16)
            .studioGlass(tint: state.settings.glassTint)

            // Auto-Refresh Superior Models Card
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Smart Model Refresh").font(.headline)
                            if state.catalogCache.totalAppendedCount > 0 {
                                Text("+\(state.catalogCache.totalAppendedCount) added")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(okColor.opacity(0.16), in: Capsule())
                                    .foregroundStyle(okColor)
                            }
                        }
                        Text("Fetches latest models and appends ONLY those that beat your current dropdown in accuracy or efficiency (≤ 44 GB local).")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("Auto-refresh", isOn: $state.settings.autoRefreshModels)
                        .font(.caption)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .help("Automatically checks for higher-accuracy or more efficient models on launch.")
                        .onChange(of: state.settings.autoRefreshModels) { _, _ in state.persistSettings() }

                    if state.catalogCache.totalAppendedCount > 0 {
                        Button("Reset Added") {
                            state.resetDiscoveredModels()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(state.isRefreshingAnyModel)
                    }

                    Button {
                        state.refreshModels(scope: .all, scopeKey: "all")
                    } label: {
                        HStack(spacing: 5) {
                            if state.isRefreshing("all") {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(state.isRefreshing("all") ? "Checking…" : "Refresh All")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(state.isRefreshingAnyModel)
                }

                if let status = state.modelRefreshStatus {
                    HStack(spacing: 6) {
                        Image(systemName: (state.lastRefreshReport?.appendedCount ?? 0) > 0 ? "sparkles" : "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle((state.lastRefreshReport?.appendedCount ?? 0) > 0 ? okColor : Color.secondary)
                        Text(status)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if let report = state.lastRefreshReport, !report.sourcesQueried.isEmpty {
                            Spacer()
                            Text("Sources: \(report.sourcesQueried.joined(separator: " · "))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(16)
            .studioGlass(tint: state.settings.glassTint)

            // RAM Cap Card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Memory Limit for Local AI: \(state.settings.ramCapGB) GB").font(.headline)
                        Text("Only applies when running models on your Mac. Cloud models use 0 GB.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    ForEach(presets, id: \.self) { gb in
                        Button("\(gb) GB") {
                            state.setRAMCap(gb)
                        }
                        .buttonStyle(.bordered)
                        .tint(state.settings.ramCapGB == gb ? Color.accentColor : Color.secondary)
                        .controlSize(.small)
                    }
                }
                Slider(
                    value: Binding(
                        get: { Double(state.settings.ramCapGB) },
                        set: { state.setRAMCap(Int($0)) }
                    ),
                    in: 16...44,
                    step: 1
                )
                if let cmd = state.wiredLimitCommand {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(warnColor)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Extra Mac step needed above 36 GB")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(warnColor)
                            Text("macOS normally caps AI/graphics memory at ~36 GB to keep your Mac responsive. To use \(state.settings.ramCapGB) GB locally, open Terminal and run this command once (it asks for your Mac password and resets when you restart):")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(cmd)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button("Copy Command") { state.copyToClipboard(cmd, label: "Terminal command") }
                            .controlSize(.small)
                    }
                    .padding(10)
                    .background(warnColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(16)
            .studioGlass(tint: state.settings.glassTint)

            // Script Stage
            stageCard(
                title: "1. Script Writer",
                stage: $state.settings.stages.script,
                catalog: state.scriptModels,
                cloudCatalog: state.cloudScriptModels,
                allowServer: true,
                scopeKey: "script",
                localScope: .scriptLocal,
                cloudScope: .scriptCloud,
                serverScope: .scriptServer
            )

            // Texture Stage
            stageCard(
                title: "2. Image / Style Painter",
                stage: $state.settings.stages.texture,
                catalog: state.textureModels,
                cloudCatalog: state.cloudTextureModels,
                allowServer: false,
                scopeKey: "texture",
                localScope: .textureLocal,
                cloudScope: .textureCloud,
                serverScope: nil
            )

            // Video Stage
            VStack(alignment: .leading, spacing: 6) {
                stageCard(
                    title: "3. Video Animator",
                    stage: $state.settings.stages.video,
                    catalog: state.videoModels,
                    cloudCatalog: state.cloudVideoModels,
                    allowServer: false,
                    scopeKey: "video",
                    localScope: .videoLocal,
                    cloudScope: .videoCloud,
                    serverScope: nil
                )
                HStack(spacing: 6) {
                    Image(systemName: state.settings.audio.effectiveVideoModelAudio ? "speaker.wave.2" : "speaker.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(state.settings.audio.isElevenLabsEnabled
                         ? "Built-in sound on models like LTX-2.3 / 2.5 is OFF automatically while ElevenLabs voiceover is enabled."
                         : (state.settings.audio.effectiveVideoModelAudio
                            ? "Built-in video-model sound is ON (change in Settings → Voiceover & Audio)."
                            : "Built-in sound on models like LTX-2.3 / 2.5 is OFF by default — no duplicate work. Change in Settings → Voiceover & Audio."))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)
            }

            // Custom HF Download & Local Cache Manager
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Download Hugging Face Model").font(.headline)
                        Text("Downloads into ~/Library/Application Support/StudioPipeline/models/hf (shared across Studio Hub, Shakespeare & Render).")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        state.openFolder(state.paths.modelsDirectory)
                    } label: {
                        Label("Open Cache", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    TextField("mlx-community/Qwen4-35B-A3B-4bit", text: $state.customModelID)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                    if state.isDownloadingModel {
                        Button("Pause") {
                            state.pauseModelDownload()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        let target = state.customModelID.trimmingCharacters(in: .whitespaces).isEmpty
                            ? state.settings.stages.script.localModel
                            : state.customModelID
                        let hasPartial = state.incompleteDownload(for: target) != nil
                        Button {
                            state.downloadModel(target)
                        } label: {
                            Label(hasPartial ? "Resume" : "Download", systemImage: hasPartial ? "play.fill" : "arrow.down.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

                if state.needsRuntimeForDownload {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(warnColor)
                        Text("Hugging Face downloader isn't installed yet. Install the standalone runtime once to enable 1-click downloads.")
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Spacer()
                        Button("Install Runtime Now") {
                            state.activeTab = .apps
                            state.installRuntime(includeMFlux: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(warnColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                }

                if let dlStatus = state.downloadStatus {
                    downloadProgressCard(dlStatus)
                }

                let listedIncomplete = state.incompleteDownloads.filter { item in
                    let activeMatch = state.isDownloadingModel
                        && state.downloadingModelID?.lowercased() == item.repoID.lowercased()
                    return !activeMatch
                }
                if !listedIncomplete.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Incomplete Downloads (\(listedIncomplete.count))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(warnColor)
                            Text("Not added to cache until 100% complete")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        ForEach(listedIncomplete) { item in
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(warnColor)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.repoID)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text("Download not completed · \(item.progressLabel)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button {
                                    state.resumeDownload(item.repoID)
                                } label: {
                                    Label("Resume", systemImage: "play.fill")
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                                .disabled(state.isDownloadingModel)
                                Button {
                                    state.deleteCachedModel(item.repoID)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .help("Remove incomplete files for \(item.repoID)")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                warnColor.opacity(0.10),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                        }
                    }
                }

                if !state.cachedModels.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Cached Locally (\(state.cachedModels.count))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Refresh List") { state.refreshCachedModels() }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                        ForEach(state.cachedModels, id: \.self) { modelID in
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(okColor)
                                Text(modelID)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button {
                                    state.deleteCachedModel(modelID)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .help("Delete cached weights for \(modelID)")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                StudioAdaptiveColors.subSurface(for: colorScheme),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                        }
                    }
                }
            }
            .padding(16)
            .studioGlass(tint: state.settings.glassTint)
        }
    }

    @ViewBuilder
    private func downloadProgressCard(_ status: ModelDownloadStatus) -> some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)
        let errColor = StudioAdaptiveColors.error(for: colorScheme)

        let accent: Color = {
            switch status.phase {
            case .completed: return okColor
            case .paused: return warnColor
            case .failed: return errColor
            default: return Color.accentColor
            }
        }()

        let iconName: String = {
            switch status.phase {
            case .completed: return "checkmark.circle.fill"
            case .paused: return "pause.circle.fill"
            case .failed: return "exclamationmark.triangle.fill"
            default: return "arrow.down.circle.fill"
            }
        }()

        let titleText: String = {
            switch status.phase {
            case .preparing:
                return status.isResuming ? "Resuming \(status.shortName)…" : "Preparing \(status.shortName)…"
            case .downloading:
                return status.isResuming ? "Resuming \(status.shortName)" : "Downloading \(status.shortName)"
            case .paused:
                return "Download not completed · \(status.shortName)"
            case .failed:
                return "Download not completed · \(status.shortName)"
            case .completed:
                return "Download complete · \(status.shortName)"
            case .idle:
                return status.shortName
            }
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .foregroundStyle(accent)
                    .font(.callout)
                Text(titleText)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if status.phase == .downloading || status.phase == .completed || status.percent > 0 {
                    Text("\(status.roundedPercent)%")
                        .font(.caption.monospacedDigit().bold())
                        .foregroundStyle(accent)
                }
                if !status.phase.isActive {
                    Button {
                        state.dismissDownloadStatus()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                }
            }

            if status.phase == .preparing && status.percent <= 0 {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(accent)
            } else if status.phase != .idle {
                ProgressView(value: status.fractionCompleted, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(accent)
            }

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if status.phase == .failed || status.phase == .paused {
                        Text(status.message ?? "Download not completed.")
                            .font(.caption)
                            .foregroundStyle(.primary)
                        if !status.progressSummary.isEmpty {
                            Text(status.progressSummary)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(status.progressSummary)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if status.phase.isActive {
                    Button("Pause") {
                        state.pauseModelDownload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else if status.phase == .paused || status.phase == .failed {
                    if status.errorCode == "gated" || status.errorCode == "auth" {
                        Button("Open Keys") {
                            state.activeTab = .keys
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    if status.canResume {
                        Button {
                            state.resumeDownload(status.repoID)
                        } label: {
                            Label("Resume", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(state.isDownloadingModel)
                    }
                    if status.downloadedBytes > 0 || state.incompleteDownload(for: status.repoID) != nil {
                        Button {
                            state.deleteCachedModel(status.repoID)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Remove incomplete files")
                    }
                }
            }
        }
        .padding(12)
        .background(
            (status.phase == .failed || status.phase == .paused)
                ? accent.opacity(0.11)
                : StudioAdaptiveColors.subSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    (status.phase == .failed || status.phase == .paused || status.phase == .completed)
                        ? accent.opacity(0.32)
                        : StudioAdaptiveColors.subBorder(for: colorScheme),
                    lineWidth: 0.85
                )
        )
    }

    private func stageCard(
        title: String,
        stage: Binding<StageConfig>,
        catalog: [ModelCatalogEntry],
        cloudCatalog: [CloudModelEntry],
        allowServer: Bool,
        scopeKey: String,
        localScope: ModelRefreshScope,
        cloudScope: ModelRefreshScope,
        serverScope: ModelRefreshScope?
    ) -> some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)
        let errColor = StudioAdaptiveColors.error(for: colorScheme)
        let modes: [StageMode] = allowServer ? [.local, .cloud, .server] : [.local, .cloud]
        let activeScope: ModelRefreshScope = {
            switch stage.wrappedValue.mode {
            case .local: return localScope
            case .cloud: return cloudScope
            case .server: return serverScope ?? localScope
            }
        }()
        let activeKey = "\(scopeKey)-\(stage.wrappedValue.mode.rawValue)"
        let refreshing = state.isRefreshing(activeKey)
        let addedInCurrentMode: Int = {
            switch stage.wrappedValue.mode {
            case .local: return catalog.filter { $0.upgradeReason != nil }.count
            case .cloud: return cloudCatalog.filter { $0.upgradeReason != nil }.count
            case .server: return state.catalogCache.discoveredServerModels.count
            }
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(title).font(.headline)
                if addedInCurrentMode > 0 {
                    Text("+\(addedInCurrentMode) new")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(okColor.opacity(0.16), in: Capsule())
                        .foregroundStyle(okColor)
                }
                Spacer()
                Button {
                    state.refreshModels(scope: activeScope, scopeKey: activeKey)
                } label: {
                    HStack(spacing: 4) {
                        if refreshing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text("Refresh")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(refreshing)
                .help("Fetch latest \(stage.wrappedValue.mode.displayName.lowercased()) models for \(title) and append only upgrades with higher accuracy or efficiency.")

                Picker("Mode", selection: stage.mode) {
                    ForEach(modes, id: \.self) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: allowServer ? 215 : 148)
                .onChange(of: stage.wrappedValue.mode) { _, _ in state.persistSettings() }
            }

            if stage.wrappedValue.mode == .local {
                let selectedLocal = stage.wrappedValue.localModel
                // Most choices are one Hugging Face repo. An LTX-2.3 pack is two (the pack and its
                // text encoder): the row then follows the repo being downloaded or still missing.
                let resolvedRepo = state.activeDownloadRepo(for: selectedLocal)
                let cached = state.isModelCached(selectedLocal)
                let partial = state.incompleteDownload(for: resolvedRepo)
                let statusForThis: ModelDownloadStatus? = {
                    guard let st = state.downloadStatus,
                          st.repoID.lowercased() == resolvedRepo.lowercased() else { return nil }
                    return st
                }()
                let finishingThis = state.isDownloadingModel
                    && state.downloadingModelID?.lowercased() == resolvedRepo.lowercased()
                    && statusForThis?.phase == .completed
                let downloadingThis = state.isDownloadingModel
                    && state.downloadingModelID?.lowercased() == resolvedRepo.lowercased()
                    && !finishingThis

                HStack(spacing: 8) {
                    Text("Model").font(.caption).foregroundStyle(.secondary)
                    Picker("Model", selection: stage.localModel) {
                        ForEach(catalog) { entry in
                            let fits = entry.estRAMGB <= state.settings.ramCapGB
                            let badge = entry.upgradeReason.map { " · ★ \($0.badgeLabel)" } ?? ""
                            let size = entry.estRAMGB > 0 ? " · ~\(entry.estRAMGB) GB" : ""
                            Text("\(entry.name)\(size)\(fits ? "" : " (over cap)")\(badge)")
                                .tag(entry.id)
                        }
                        if !catalog.contains(where: { $0.id == selectedLocal }) {
                            Text("Custom: \(selectedLocal)").tag(selectedLocal)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: stage.wrappedValue.localModel) { _, _ in state.persistSettings() }

                    if !StudioModelCatalog.needsModelDownload(selectedLocal) {
                        Label("Nothing to download", systemImage: "checkmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(okColor)
                    } else if downloadingThis {
                        Text("\(statusForThis?.roundedPercent ?? 0)%")
                            .font(.caption.monospacedDigit().bold())
                            .foregroundStyle(Color.accentColor)
                        Button("Pause") { state.pauseModelDownload() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    } else if finishingThis {
                        Label("Finishing…", systemImage: "checkmark.circle")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(okColor)
                    } else if cached {
                        Label("Cached", systemImage: "checkmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(okColor)
                        Button {
                            state.deleteCachedModel(selectedLocal)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Remove cached weights for \(resolvedRepo)")
                    } else if let partial {
                        Text(partial.totalBytes > 0 ? "\(partial.roundedPercent)% saved" : "Incomplete")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(warnColor)
                        Button {
                            state.resumeDownload(selectedLocal)
                        } label: {
                            Label("Resume", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(state.isDownloadingModel)
                        .help("Resume downloading \(resolvedRepo)")
                        Button {
                            state.deleteCachedModel(resolvedRepo)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Remove incomplete files for \(resolvedRepo)")
                    } else {
                        Button {
                            state.downloadModel(selectedLocal)
                        } label: {
                            Label("Download", systemImage: "arrow.down.circle")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(state.isDownloadingModel)
                        .help("Download \(resolvedRepo) into local StudioPipeline Hugging Face cache")
                    }
                }

                if downloadingThis, let st = statusForThis {
                    VStack(alignment: .leading, spacing: 4) {
                        if st.phase == .preparing && st.percent <= 0 {
                            ProgressView()
                                .progressViewStyle(.linear)
                        } else {
                            ProgressView(value: st.fractionCompleted, total: 1.0)
                                .progressViewStyle(.linear)
                        }
                        HStack {
                            Text(st.progressSummary)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(st.roundedPercent)%")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .padding(8)
                    .background(
                        StudioAdaptiveColors.subSurface(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                } else if let st = statusForThis, (st.phase == .failed || st.phase == .paused) {
                    let bannerColor = (st.phase == .failed) ? errColor : warnColor
                    HStack(spacing: 8) {
                        Image(systemName: st.phase == .failed ? "exclamationmark.triangle.fill" : "pause.circle.fill")
                            .font(.caption)
                            .foregroundStyle(bannerColor)
                        Text(st.message ?? "Download not completed.")
                            .font(.caption2)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Spacer()
                        if st.canResume {
                            Button("Resume") { state.resumeDownload(selectedLocal) }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                                .disabled(state.isDownloadingModel)
                        }
                    }
                    .padding(8)
                    .background(bannerColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if let entry = catalog.first(where: { $0.id == selectedLocal }) {
                    HStack(spacing: 6) {
                        Text("\(entry.note) · [\(entry.runtimeHint)] · Acc \(Int(entry.accuracyScore.rounded())) · Eff \(Int(entry.efficiencyScore.rounded()))")
                            .font(.caption)
                            .foregroundStyle(entry.estRAMGB <= state.settings.ramCapGB ? Color.secondary : warnColor)
                        if let reason = entry.upgradeReason {
                            Text(reason.badgeLabel)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(okColor.opacity(0.16), in: Capsule())
                                .foregroundStyle(okColor)
                        }
                    }
                }
                if let parts = StudioModelCatalog.downloadPartsNote(for: selectedLocal, cachedRepoIDs: state.cachedModels) {
                    Text(parts)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                } else if resolvedRepo != selectedLocal {
                    Text("HF weights repo: \(resolvedRepo)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            } else if stage.wrappedValue.mode == .cloud {
                HStack(spacing: 8) {
                    Text("Preset").font(.caption).foregroundStyle(.secondary)
                    Picker("Preset", selection: Binding(
                        get: { stage.wrappedValue.cloudModel ?? "" },
                        set: { selected in
                            stage.wrappedValue.cloudModel = selected
                            if let match = cloudCatalog.first(where: { $0.id == selected }) {
                                stage.wrappedValue.cloudProvider = match.provider
                            }
                            state.persistSettings()
                        }
                    )) {
                        ForEach(cloudCatalog) { entry in
                            let badge = entry.upgradeReason.map { " · ★ \($0.badgeLabel)" } ?? ""
                            Text("\(entry.name) · \(entry.priceNote)\(badge)").tag(entry.id)
                        }
                        if let current = stage.wrappedValue.cloudModel, !current.isEmpty,
                           !cloudCatalog.contains(where: { $0.id == current }) {
                            Text("Custom: \(current)").tag(current)
                        }
                    }
                    .labelsHidden()
                }

                HStack {
                    TextField("Provider", text: Binding(
                        get: { stage.wrappedValue.cloudProvider ?? "" },
                        set: { stage.wrappedValue.cloudProvider = $0; state.persistSettings() }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 120)
                    TextField("Cloud Model / Endpoint ID", text: Binding(
                        get: { stage.wrappedValue.cloudModel ?? "" },
                        set: { stage.wrappedValue.cloudModel = $0; state.persistSettings() }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())

                    if let envKey = StudioModelCatalog.requiredEnvKey(forProvider: stage.wrappedValue.cloudProvider) {
                        let ok = state.keyPresence[envKey] == true || StudioKeychain.resolveSecret(envKey) != nil
                        Label(ok ? "Key OK" : "Need \(envKey)", systemImage: ok ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(ok ? okColor : warnColor)
                    }
                }

                if let entry = cloudCatalog.first(where: { $0.id == stage.wrappedValue.cloudModel }) {
                    HStack(spacing: 6) {
                        Text("\(entry.note) · Acc \(Int(entry.accuracyScore.rounded())) · Eff \(Int(entry.efficiencyScore.rounded()))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let reason = entry.upgradeReason {
                            Text(reason.badgeLabel)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(okColor.opacity(0.16), in: Capsule())
                                .foregroundStyle(okColor)
                        }
                    }
                }
            } else {
                HStack {
                    TextField("Server URL (OpenAI-compatible)", text: Binding(
                        get: { stage.wrappedValue.serverURL ?? "http://localhost:11434/v1" },
                        set: { stage.wrappedValue.serverURL = $0; state.persistSettings() }
                    )).textFieldStyle(.roundedBorder)
                    TextField("Model name", text: Binding(
                        get: { stage.wrappedValue.serverModel ?? "" },
                        set: { stage.wrappedValue.serverModel = $0; state.persistSettings() }
                    )).textFieldStyle(.roundedBorder)
                }
                if !state.catalogCache.discoveredServerModels.isEmpty {
                    HStack(spacing: 8) {
                        Text("Discovered").font(.caption).foregroundStyle(.secondary)
                        Picker("Discovered Server Models", selection: Binding(
                            get: { stage.wrappedValue.serverModel ?? "" },
                            set: { stage.wrappedValue.serverModel = $0; state.persistSettings() }
                        )) {
                            ForEach(state.catalogCache.discoveredServerModels, id: \.self) { mid in
                                Text(mid).tag(mid)
                            }
                        }
                        .labelsHidden()
                    }
                }
            }
        }
        .padding(16)
        .studioGlass(tint: state.settings.glassTint)
    }

    private func recommendationRow(_ pick: StageModelPick, icon: String, title: String) -> some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(Color.accentColor)
                .frame(width: 16)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                    Text(pick.displayName)
                        .font(.caption.weight(.medium))
                    Text(pick.mode == .local ? "~\(pick.effectiveRAMGB) GB" : (pick.priceNote ?? pick.mode.displayName))
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background((pick.fitsRAMCap ? okColor : warnColor).opacity(0.16), in: Capsule())
                        .foregroundStyle(pick.fitsRAMCap ? okColor : warnColor)
                    if let reason = pick.upgradeReason {
                        Text(reason.badgeLabel)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(okColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(okColor)
                    }
                    Spacer()
                    Text("Acc \(Int(pick.accuracyScore.rounded())) · Eff \(Int(pick.efficiencyScore.rounded()))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Text(pick.reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    if let alt = pick.alternativeName {
                        Spacer()
                        Text(alt)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }
}

struct TestTabView: View {
    @EnvironmentObject private var state: HubState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)
        let errColor = StudioAdaptiveColors.error(for: colorScheme)

        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Test & Benchmark").font(.title3.bold())
                Text("Runs shakespeare-worker then stage-batched video-worker in an isolated temp folder and verifies GPU lease reclamation (0 GB on exit).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Active config: \(state.settings.effectiveModeLabel) (\(state.settings.stageSummary))")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)

                if !state.missingKeysForActiveMode.isEmpty {
                    HStack {
                        Image(systemName: "key.fill").foregroundStyle(warnColor)
                        Text("Live test needs: \(state.missingKeysForActiveMode.joined(separator: ", "))")
                            .font(.caption)
                        Spacer()
                        Button("Open Keys") { state.activeTab = .keys }
                            .controlSize(.small)
                    }
                    .padding(8)
                    .background(warnColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                }

                HStack(spacing: 10) {
                    Button(state.isBenchmarking ? "Running…" : "Run Mock Smoke Test") {
                        state.runSmokeBenchmark(live: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.isBenchmarking || state.phase.isActive)

                    Button("Run Live \(state.settings.effectiveModeLabel) Test") {
                        state.runSmokeBenchmark(live: true)
                    }
                    .buttonStyle(.bordered)
                    .disabled(state.isBenchmarking || state.phase.isActive)

                    if state.isBenchmarking {
                        Button("Stop") { state.stopActiveRun() }
                    }

                    if !state.benchRunReport.isEmpty && !state.isBenchmarking {
                        Button {
                            state.copyToClipboard(state.benchRunReport, label: "test report")
                        } label: {
                            Label("Copy report", systemImage: "doc.on.clipboard")
                        }
                        .buttonStyle(.bordered)
                        .help("Copies what each step of the last smoke test did, ready to paste into a chat.")
                    }
                }
            }
            .padding(18)
            .studioGlass(tint: state.settings.glassTint)

            if state.benchLiveState.hasContent {
                StudioLiveUnifiedPanel(
                    liveState: state.benchLiveState,
                    glassTint: state.settings.glassTint,
                    compact: true,
                    title: "Live Smoke Test Activity"
                )
            }

            if !state.benchHistory.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Run History").font(.headline)
                    ForEach(state.benchHistory) { rec in
                        HStack {
                            Image(systemName: rec.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(rec.passed ? okColor : errColor)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(rec.combo).font(.caption.weight(.semibold))
                                Text("\(rec.timestamp) · \(rec.mode) · cap \(rec.ramCapGB) GB · lease cleared: \(rec.leaseCleared ? "yes" : "no")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(String(format: "%.1fs", rec.wallSec))
                                .font(.caption.monospacedDigit().bold())
                        }
                        .padding(.vertical, 3)
                        Divider().opacity(0.4)
                    }
                }
                .padding(16)
                .studioGlass(tint: state.settings.glassTint)
            }

            if !state.benchLog.isEmpty {
                StudioLogBox(title: "Benchmark Output", text: state.benchLog, height: 220)
            }
        }
    }
}

struct SettingsTabView: View {
    @EnvironmentObject private var state: HubState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)

        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Appearance & Glass").font(.headline)
                    HStack {
                        Text("Theme").font(.caption)
                        Spacer()
                        Picker("Theme", selection: $state.settings.appearance) {
                            Text("System").tag(StudioAppearance.system)
                            Text("Light").tag(StudioAppearance.light)
                            Text("Dark").tag(StudioAppearance.dark)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 205)
                        .onChange(of: state.settings.appearance) { _, next in
                            applyStudioAppearance(next)
                            state.persistSettings()
                        }
                    }
                    HStack {
                        Text("Glass tint").font(.caption)
                        Spacer()
                        Picker("Glass tint", selection: $state.settings.glassTint) {
                            ForEach(GlassTint.allCases, id: \.self) { t in
                                Text(t.displayName).tag(t)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 205)
                        .onChange(of: state.settings.glassTint) { _, _ in state.persistSettings() }
                    }
                    Toggle("Pause background motion during AI runs", isOn: $state.settings.pauseArtDuringAI)
                        .font(.caption)
                        .onChange(of: state.settings.pauseArtDuringAI) { _, _ in state.persistSettings() }
                    Toggle("Auto-select best models when RAM cap or mode changes", isOn: $state.settings.autoSelectBestModels)
                        .font(.caption)
                        .onChange(of: state.settings.autoSelectBestModels) { _, enabled in
                            if enabled {
                                state.applyRecommendedCombo(announce: false)
                            } else {
                                state.persistSettings()
                            }
                        }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .studioGlass(tint: state.settings.glassTint)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Script Writing").font(.headline)
                    runtimeToggle("Avoid repeating phrases", subtitle: "Stops the writer from looping the same words (DRY sampler).", $state.settings.runtime.dry)
                    runtimeToggle("Block AI-sounding clichés", subtitle: "Filters out generic phrases like \"delve\" or \"not just X, but Y\" (Antislop).", $state.settings.runtime.antislop)
                    runtimeToggle("Reuse prompt memory", subtitle: "Keeps shared instructions cached so multi-shot scripts write faster.", $state.settings.runtime.promptCache)
                    runtimeToggle("Compress writing memory", subtitle: "Cuts RAM used during long 10-minute scripts (8-bit KV cache).", $state.settings.runtime.kv8)
                    runtimeToggle("Force valid shotlist format", subtitle: "Prevents broken JSON or 3D scene code while writing (XGrammar).", $state.settings.runtime.xgrammar)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .studioGlass(tint: state.settings.glassTint)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Video Rendering").font(.headline)
                Text("Performance and memory tweaks that keep visual quality intact.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(alignment: .top, spacing: 24) {
                    VStack(alignment: .leading, spacing: 8) {
                        runtimeToggle("M5 speed add-on (not connected yet)", subtitle: "Has no effect in this version: the app has no tested hook for the qlip-mlx add-on.", $state.settings.runtime.qlip)
                        runtimeToggle("Follow \"avoid\" prompts on LTX-2 (experimental)", subtitle: "Steers each AI clip away from the things in the shot's negative prompt. The video program marks this as experimental (--nag), so it is off by default.", $state.settings.runtime.nag)
                        runtimeToggle("Stream from SSD to save RAM", subtitle: "Reads the LTX-2.3 model from disk block by block (--low-ram): much lower memory, a little slower. Switched on by itself when the model would not fit your memory limit.", $state.settings.runtime.blockStreamer)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        runtimeToggle("Fast single-pass Wan 2.2 (not connected yet)", subtitle: "Has no effect in this version: Wan 2.2 has no working video program yet.", $state.settings.runtime.singleExpertLoRA)
                        runtimeToggle("Free text memory before video (always on)", subtitle: "The video program always unloads its text reader before it makes frames, so this switch changes nothing.", $state.settings.runtime.evictTextEncoder)
                        runtimeToggle("2× sharper upscale", subtitle: "Doubles output resolution cleanly (e.g., 704×512 → 1408×1024) before export.", $state.settings.runtime.upscale2x)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .studioGlass(tint: state.settings.glassTint)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("AI Visual Quality Check (Optional)").font(.headline)
                    Spacer()
                    let vlmRefreshing = state.isRefreshing("vlm")
                    Button {
                        state.refreshModels(scope: .vlmCritic, scopeKey: "vlm")
                    } label: {
                        HStack(spacing: 4) {
                            if vlmRefreshing {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text("Refresh Vision Models")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vlmRefreshing)
                    .help("Fetch latest vision models and append only upgrades with better critique accuracy or cost efficiency.")
                }
                Text("Basic checks (black frames, frozen video, wrong length) always run for free on your Mac. Turn on \"AI visual critic (paid)\" on the Create tab if you also want an AI to inspect screenshots for style and glitches (uses your cloud key from Keys).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    HStack {
                        Text("Provider").font(.caption)
                        Picker("Provider", selection: $state.settings.review.vlmProvider) {
                            Text("OpenRouter").tag("openrouter")
                            Text("OpenAI").tag("openai")
                            Text("Gemini").tag("gemini")
                            Text("Anthropic").tag("anthropic")
                            Text("Local Server").tag("server")
                        }
                        .labelsHidden()
                        .frame(width: 130)
                        .onChange(of: state.settings.review.vlmProvider) { _, _ in state.persistSettings() }
                    }
                    HStack {
                        Text("Preset").font(.caption)
                        Picker("Vision Preset", selection: Binding(
                            get: { state.settings.review.vlmModel },
                            set: { selected in
                                state.settings.review.vlmModel = selected
                                if let match = state.vlmCriticModels.first(where: { $0.id == selected }) {
                                    state.settings.review.vlmProvider = match.provider
                                }
                                state.persistSettings()
                            }
                        )) {
                            ForEach(state.vlmCriticModels) { m in
                                let badge = m.upgradeReason.map { " · ★ \($0.badgeLabel)" } ?? ""
                                Text("\(m.name) · \(m.priceNote)\(badge)").tag(m.id)
                            }
                            if !state.vlmCriticModels.contains(where: { $0.id == state.settings.review.vlmModel }) {
                                Text("Custom: \(state.settings.review.vlmModel)").tag(state.settings.review.vlmModel)
                            }
                        }
                        .labelsHidden()
                    }
                    HStack {
                        Text("Model ID").font(.caption)
                        TextField("google/gemini-3-flash-preview", text: $state.settings.review.vlmModel)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospaced())
                            .onSubmit { state.persistSettings() }
                            .onChange(of: state.settings.review.vlmModel) { _, _ in state.persistSettings() }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .studioGlass(tint: state.settings.glassTint)

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Voiceover & Audio").font(.headline)
                    Spacer()
                    Picker("Voiceover Provider", selection: $state.settings.audio.provider) {
                        ForEach(AudioProvider.allCases, id: \.self) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 195)
                    .onChange(of: state.settings.audio.provider) { _, next in
                        if next == .elevenlabs {
                            state.settings.audio.videoModelAudio = false
                        }
                        state.persistSettings()
                    }
                }

                Toggle("Let video models make their own sound", isOn: Binding(
                    get: { state.settings.audio.effectiveVideoModelAudio },
                    set: { val in
                        state.settings.audio.videoModelAudio = val
                        state.persistSettings()
                    }
                ))
                .font(.caption)
                .disabled(state.settings.audio.isElevenLabsEnabled)

                Text(state.settings.audio.isElevenLabsEnabled
                     ? "Automatically OFF while ElevenLabs is selected — models like LTX-2.3 and LTX-2.5 only generate silent video so you don't waste time, RAM, or credits on duplicate sound."
                     : "Keep OFF for faster, silent video (recommended if you'll add voiceover or music later). Turn ON only if you want built-in sound from models like LTX-2.3 / 2.5.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if state.settings.audio.isElevenLabsEnabled {
                    Divider()
                    let hasKey = state.keyPresence["ELEVENLABS_API_KEY"] == true
                    HStack(spacing: 8) {
                        Label(
                            hasKey ? "ELEVENLABS_API_KEY saved in Keychain" : "ELEVENLABS_API_KEY not saved yet",
                            systemImage: hasKey ? "lock.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(hasKey ? okColor : warnColor)
                        if !hasKey {
                            Button("Open Keys Tab") { state.activeTab = .keys }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                        Spacer()
                        Text("Runs in cloud · 0 GB Mac RAM · cached per shot")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 14) {
                        HStack {
                            Text("Voice preset").font(.caption)
                            Picker("Voice preset", selection: $state.settings.audio.voiceID) {
                                ForEach(AudioSettings.presetVoices, id: \.id) { v in
                                    Text(v.name).tag(v.id)
                                }
                                if !AudioSettings.presetVoices.contains(where: { $0.id == state.settings.audio.voiceID }) {
                                    Text("Custom").tag(state.settings.audio.voiceID)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 190)
                            .onChange(of: state.settings.audio.voiceID) { _, _ in state.persistSettings() }
                        }
                        HStack {
                            Text("Voice ID").font(.caption)
                            TextField("JBFqnCBsd6RMkjVDRZzb", text: $state.settings.audio.voiceID)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption.monospaced())
                                .help("Paste any ElevenLabs voice ID (including your own cloned voices).")
                                .onSubmit { state.persistSettings() }
                                .onChange(of: state.settings.audio.voiceID) { _, _ in state.persistSettings() }
                        }
                    }

                    HStack(spacing: 12) {
                        HStack(spacing: 6) {
                            Text("Model").font(.caption)
                            Picker("Model", selection: $state.settings.audio.modelID) {
                                ForEach(state.audioModels) { m in
                                    let badge = m.upgradeReason.map { " · ★ \($0.badgeLabel)" } ?? ""
                                    Text("\(m.name) — \(m.note)\(badge)").tag(m.id)
                                }
                                if !state.audioModels.contains(where: { $0.id == state.settings.audio.modelID }) {
                                    Text("Custom: \(state.settings.audio.modelID)").tag(state.settings.audio.modelID)
                                }
                            }
                            .labelsHidden()
                            .onChange(of: state.settings.audio.modelID) { _, _ in state.persistSettings() }

                            let audioRefreshing = state.isRefreshing("audio")
                            Button {
                                state.refreshModels(scope: .audioElevenLabs, scopeKey: "audio")
                            } label: {
                                if audioRefreshing {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(audioRefreshing)
                            .help("Check for newer ElevenLabs TTS models that beat current voice accuracy or latency/credit efficiency.")
                        }
                        HStack {
                            Text("Quality").font(.caption)
                            Picker("Quality", selection: $state.settings.audio.outputFormat) {
                                ForEach(AudioSettings.outputFormats, id: \.id) { f in
                                    Text(f.label).tag(f.id)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 210)
                            .onChange(of: state.settings.audio.outputFormat) { _, _ in state.persistSettings() }
                        }
                    }

                    let isV4 = state.settings.audio.isElevenV4
                    HStack(spacing: 18) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(isV4 ? "Speed: 1.00× (v4 native)" : String(format: "Speed: %.2f×", state.settings.audio.speed)).font(.caption2.monospacedDigit())
                            Slider(value: $state.settings.audio.speed, in: 0.7...1.2, step: 0.05)
                                .disabled(isV4)
                                .help(isV4 ? "Eleven v4 controls pacing via punctuation & audio tags rather than a speed slider." : "Speaking pace. 1.0× is normal speed.")
                                .onChange(of: state.settings.audio.speed) { _, _ in state.persistSettings() }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: "Stability: %.2f", state.settings.audio.stability)).font(.caption2.monospacedDigit())
                            Slider(value: $state.settings.audio.stability, in: 0.0...1.0, step: 0.05)
                                .help("Higher = steadier, calmer tone. Lower = more expressive and varied.")
                                .onChange(of: state.settings.audio.stability) { _, _ in state.persistSettings() }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: "Similarity: %.2f", state.settings.audio.similarityBoost)).font(.caption2.monospacedDigit())
                            Slider(value: $state.settings.audio.similarityBoost, in: 0.0...1.0, step: 0.05)
                                .help("Higher = sticks closer to the original reference voice.")
                                .onChange(of: state.settings.audio.similarityBoost) { _, _ in state.persistSettings() }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(isV4 ? "Style: n/a (v4)" : String(format: "Style: %.2f", state.settings.audio.style)).font(.caption2.monospacedDigit())
                            Slider(value: $state.settings.audio.style, in: 0.0...1.0, step: 0.05)
                                .disabled(isV4)
                                .help(isV4 ? "Eleven v4 controls expressiveness via Stability and [audio tags]." : "Adds extra dramatic emphasis. Keep at 0.0 for natural narration.")
                                .onChange(of: state.settings.audio.style) { _, _ in state.persistSettings() }
                        }
                    }

                    Toggle("Speaker boost (clearer, punchier voice)", isOn: $state.settings.audio.useSpeakerBoost)
                        .font(.caption)
                        .disabled(isV4)
                        .onChange(of: state.settings.audio.useSpeakerBoost) { _, _ in state.persistSettings() }

                    if isV4 {
                        Text("Eleven v4 / v4 Turbo use Stability & Similarity Boost (Speed, Style & Speaker Boost apply to Multilingual v2 / Flash v2.5 / v3).")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .studioGlass(tint: state.settings.glassTint)
            .animation(.easeInOut(duration: 0.22), value: state.settings.audio.provider)

            StudioLogBox(title: "Raw settings.v1.json (shared with Shakespeare & Render)", text: state.settingsJSONPreview, height: 150)
        }
    }

    private func runtimeToggle(_ title: String, subtitle: String? = nil, _ binding: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Toggle(title, isOn: binding)
                .font(.caption)
                .onChange(of: binding.wrappedValue) { _, _ in state.persistSettings() }
            if let subtitle {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 20)
            }
        }
    }
}

struct KeysTabView: View {
    @EnvironmentObject private var state: HubState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        VStack(alignment: .leading, spacing: 10) {
            Text("API Keys (macOS Keychain)").font(.title3.bold())
            Text("Keys are stored exclusively in your macOS Keychain under com.brokesh.studiopipeline and are never written to settings.v1.json.")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(StudioModelCatalog.apiKeyNames, id: \.env) { item in
                let saved = state.keyPresence[item.env] == true
                let draftEmpty = (state.keyDrafts[item.env] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.label).font(.callout.weight(.medium))
                        Text(item.env).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    }
                    .frame(width: 190, alignment: .leading)

                    if saved {
                        Label("Saved in Keychain", systemImage: "lock.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(okColor)
                        Spacer()
                        Button("Remove") { state.deleteKey(item.env) }
                            .controlSize(.small)
                    } else {
                        SecureField("Paste key…", text: Binding(
                            get: { state.keyDrafts[item.env] ?? "" },
                            set: { state.keyDrafts[item.env] = $0 }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            if !draftEmpty { state.saveKey(item.env) }
                        }
                        Button("Save") { state.saveKey(item.env) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(draftEmpty)
                    }
                }
                .padding(.vertical, 4)
                Divider().opacity(0.4)
            }
        }
        .padding(18)
        .studioGlass(tint: state.settings.glassTint)
    }
}

private struct StudioLogBox: View {
    let title: String
    let text: String
    let height: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(text)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                        Color.clear.frame(height: 1).id("box_bottom")
                    }
                }
                .frame(height: height)
                .onChange(of: text) { _, _ in
                    proxy.scrollTo("box_bottom", anchor: .bottom)
                }
            }
        }
        .padding(14)
        .background(
            StudioAdaptiveColors.fieldSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.85)
        )
    }
}
