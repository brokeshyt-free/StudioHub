import ShakespeareCore
import StudioContract
import StudioUI
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)
        let errColor = StudioAdaptiveColors.error(for: colorScheme)

        ZStack {
            StudioBackdropView(
                app: .shakespeare,
                isPaused: state.pauseArtDuringAI && (state.isRunning || state.activeLease != nil),
                peekArt: state.peekArt
            )

            if state.peekArt {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.25)) { state.peekArt = false }
                    }
            }

            HSplitView {
            // Left: Brief & Controls
            VStack(alignment: .leading, spacing: 12) {
                Text("Project Brief").font(.headline)
                TextField("Project ID", text: $state.projectID)
                    .textFieldStyle(.roundedBorder)
                TextField("Title", text: $state.title)
                    .textFieldStyle(.roundedBorder)
                Text("Topic").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $state.topic)
                    .font(.body)
                    .frame(height: 90)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(StudioAdaptiveColors.fieldSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.75))
                StudioStylePicker(
                    selection: $state.stylePreset,
                    styles: state.availableStyles,
                    favoriteIDs: state.favoriteStyles,
                    onToggleFavorite: { state.toggleFavoriteStyle($0) },
                    onReload: { state.reloadStyles() },
                    onOpenFolder: { state.openStylesFolder() }
                )
                HStack {
                    let total = Int(state.durationSec)
                    let label = total < 60 ? "\(total)s" : (total % 60 == 0 ? "\(total / 60)m" : "\(total / 60)m \(total % 60)s")
                    Text("Target: \(label)").font(.caption.monospacedDigit())
                    Slider(value: $state.durationSec, in: 4...600, step: 1)
                }

                Divider()
                let isZeroLocalGPU = state.backend == "cloud" || (state.backend == "server" && !OpenAICompatibleLLMBackend.isLocalServerURL(state.serverURL))
                Text(isZeroLocalGPU ? "Runtime (0 GB local GPU)" : "Runtime (<= \(state.ramCapGB) GB)").font(.headline)
                if state.backend == "mlx" && state.ramCapGB > 36 {
                    Label("Above 36 GB needs macOS wired limit (see Studio Hub → Models)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(warnColor)
                }
                Picker("Backend", selection: $state.backend) {
                    Text("Mock").tag("mock")
                    Text("MLX").tag("mlx")
                    Text("Cloud").tag("cloud")
                    Text("Server").tag("server")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: state.backend) { _, next in
                    state.syncModelForBackend(next)
                }

                TextField(state.backend == "cloud" ? "Cloud Model ID" : (state.backend == "server" ? "Server Model Name" : "HF Model ID"), text: $state.modelID)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())
                    .disabled(state.backend == "mock")

                if state.backend == "cloud" {
                    TextField("Provider (openrouter, openai, anthropic, gemini)", text: $state.cloudProvider)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                } else if state.backend == "server" {
                    TextField("Server URL (OpenAI-compatible)", text: $state.serverURL)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                }

                DisclosureGroup("Adapters & Anti-Slop") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            TextField("Writer LoRA (FTPO)", text: $state.writerLoRAPath).textFieldStyle(.roundedBorder).font(.caption2)
                            Button("…") { state.pickFile(title: "Select Writer LoRA") { state.writerLoRAPath = $0 } }
                        }
                        HStack {
                            TextField("Director LoRA (Sculta)", text: $state.directorLoRAPath).textFieldStyle(.roundedBorder).font(.caption2)
                            Button("…") { state.pickFile(title: "Select Director LoRA") { state.directorLoRAPath = $0 } }
                        }
                        HStack {
                            TextField("Antislop Profile (.json/.txt)", text: $state.antislopProfilePath).textFieldStyle(.roundedBorder).font(.caption2)
                            Button("…") { state.pickFile(title: "Select Antislop Profile") { state.antislopProfilePath = $0; state.updateSlopLint() } }
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)

                HStack {
                    Button(state.isRunning ? "Running..." : "Generate") {
                        state.generate()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.isRunning || state.isBlockedByVideoWorker)

                    if state.isRunning {
                        ProgressView().controlSize(.small)
                        Button("Stop") { state.stopWorker() }
                    }
                    Button("Reload") { state.loadProject() }
                }

                Divider()
                Text("Worker Log").font(.caption).foregroundStyle(.secondary)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(state.logs)
                                .font(.caption2.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                            Color.clear.frame(height: 1).id("log_bottom")
                        }
                    }
                    .onChange(of: state.logs) { _, _ in
                        proxy.scrollTo("log_bottom", anchor: .bottom)
                    }
                }
                .frame(maxHeight: .infinity)
                .padding(6)
                .background(StudioAdaptiveColors.fieldSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.75))
            }
            .padding()
            .frame(minWidth: 270, idealWidth: 300, maxWidth: 360)

            // Center: Script Editor + Live Writing Stream + Anti-Slop & Bug Monitor
            VStack(alignment: .leading, spacing: 10) {
                if state.liveState.hasContent {
                    StudioLiveStatusBanner(liveState: state.liveState, compact: true)
                }

                HStack(spacing: 8) {
                    Text("Narration Script").font(.headline)
                    if state.liveState.isStreamingText && state.liveState.activeChannel == .script {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("Writing live")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                    }
                    Spacer()
                    let report = state.slopReport
                    Label(
                        report.isClean ? "Clean (score \(report.score))" : "Slop \(report.score) (\(report.issues.count) issues)",
                        systemImage: report.isClean ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(report.isClean ? okColor : warnColor)
                    .font(.caption.bold())
                }

                if let fb = state.pendingFeedback {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Revision requested by Render.app: \(fb.shotID) (\(fb.reason.rawValue))")
                                .font(.caption.bold())
                            Text(fb.details).font(.caption2)
                        }
                        Spacer()
                        Button("Revise Shot") { state.reviseFromFeedback() }
                            .buttonStyle(.borderedProminent)
                            .disabled(state.isRunning || state.isBlockedByVideoWorker)
                    }
                    .padding(8)
                    .background(warnColor.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                let hasAuxLiveChannels = !state.liveState.beatsText.isEmpty
                    || !state.liveState.shotlistDraftText.isEmpty
                    || !state.liveState.revisionDraftText.isEmpty
                    || (state.liveState.isStreamingText && state.liveState.activeChannel != .script)
                if hasAuxLiveChannels {
                    StudioLiveWritingCard(
                        liveState: state.liveState,
                        maxHeight: state.isRunning && state.liveState.activeChannel != .script ? 185 : 135,
                        title: "Live Draft Stream"
                    )
                }

                TextEditor(text: $state.scriptText)
                    .font(.system(.body, design: .serif))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(StudioAdaptiveColors.fieldSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.75))
                    .onChange(of: state.scriptText) { _, _ in
                        state.updateSlopLint(throttled: state.isRunning)
                    }

                HStack(spacing: 16) {
                    Text("\(state.slopReport.wordCount) words").font(.caption).foregroundStyle(.secondary)
                    Text("\(state.slopReport.sentenceCount) sentences").font(.caption).foregroundStyle(.secondary)
                    Text(String(format: "Burstiness σ=%.1f", state.slopReport.sentenceLengthStdDev)).font(.caption).foregroundStyle(.secondary)
                    if let wpm = state.slopReport.estimatedWPM {
                        Text("\(Int(wpm)) WPM").font(.caption).foregroundStyle(.secondary)
                    }
                }

                if !state.liveState.issues.isEmpty {
                    StudioLiveIssuesCard(
                        issues: state.liveState.issues,
                        title: "Live Bugs Caught & Auto-Fixes",
                        maxHeight: 145
                    )
                }

                if !state.slopReport.issues.isEmpty {
                    List(state.slopReport.issues) { issue in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("[\(issue.category.rawValue)] \(issue.match)").font(.caption.bold())
                            Text(issue.message).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .background(StudioAdaptiveColors.subSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(height: state.liveState.issues.isEmpty ? 150 : 105)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding()
            .frame(minWidth: 360)

            // Right: Shot & Sculta Blockout Inspector
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Shotlist Inspector").font(.headline)
                    Spacer()
                    Button("Send to Render →") { state.sendToRender() }
                        .buttonStyle(.borderedProminent)
                        .disabled(state.shotlist == nil || state.isRunning || !state.validationErrors.isEmpty)
                }

                if !state.validationErrors.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(state.validationErrors.indices, id: \.self) { i in
                            let e = state.validationErrors[i]
                            Text("• [\(e.shotID ?? "root").\(e.field)] \(e.message)")
                                .font(.caption2)
                                .foregroundStyle(errColor)
                        }
                    }
                    .padding(6)
                    .background(errColor.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                if let list = state.shotlist {
                    List(list.shots, selection: $state.selectedShotID) { shot in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(shot.shotID).font(.caption.bold().monospaced())
                                Text(shot.motionMode.rawValue).font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(shot.frameCount)f").font(.caption2.monospaced())
                        }
                        .tag(shot.shotID)
                    }
                    .scrollContentBackground(.hidden)
                    .background(StudioAdaptiveColors.subSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(height: 160)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    if let shot = state.selectedShot {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Camera: \(Int(shot.blockout.camera.lensMM))mm · \(shot.blockout.camera.framing ?? "custom")")
                                    .font(.caption.bold())
                                Text("Sculta-Pipe").font(.caption).foregroundStyle(.secondary)
                                Text(shot.blockout.scultaCode ?? "(assets)")
                                    .font(.caption2.monospaced())
                                    .padding(6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(StudioAdaptiveColors.fieldSurface(for: colorScheme))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                Text("Surface Prompt (ControlNet)").font(.caption).foregroundStyle(.secondary)
                                Text(shot.controlnet.surfacePrompt).font(.caption2)
                                Text("Motion Prompt (Video)").font(.caption).foregroundStyle(.secondary)
                                Text(shot.motionPrompt).font(.caption2)
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("No Shotlist Yet", systemImage: "film", description: Text("Click Generate to create a script and shotlist.v1.json."))
                }
            }
            .padding()
            .frame(minWidth: 300, idealWidth: 340)
            }
            .studioGlass(tint: state.glassTint, cornerRadius: 16)
            .padding(14)
            .opacity(state.peekArt ? 0.0 : 1.0)
            .allowsHitTesting(!state.peekArt)
            .animation(.easeInOut(duration: 0.25), value: state.peekArt)
        }
        .onKeyPress(.escape) {
            if state.peekArt {
                withAnimation(.easeInOut(duration: 0.25)) { state.peekArt = false }
                return .handled
            }
            return .ignored
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Style Bible") { state.showStyleBibleSheet = true }
                Button("Models") {
                    state.refreshCachedModels()
                    state.showModelsSheet = true
                }
                StudioThemeToggle(appearance: $state.appearance) { next in
                    applyStudioAppearance(next)
                    state.updateAppearance(next)
                }
                Button(state.peekArt ? "Show UI" : "Peek Art") {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        state.peekArt.toggle()
                    }
                }
            }
            ToolbarItem(placement: .status) {
                HStack(spacing: 6) {
                    StudioAppIconView(app: .shakespeare, size: 20)
                    Circle()
                        .fill(state.activeLease == nil ? okColor : (state.isBlockedByVideoWorker ? errColor : warnColor))
                        .frame(width: 8, height: 8)
                    Text(state.statusMessage).font(.caption)
                }
            }
        }
        .sheet(isPresented: $state.showStyleBibleSheet) {
            StyleBibleSheet()
                .environmentObject(state)
        }
        .sheet(isPresented: $state.showModelsSheet) {
            ModelsSheet()
                .environmentObject(state)
        }
    }
}

private struct StyleBibleSheet: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Style Bible — \(state.projectID)").font(.headline)
            Text("Voice rules, pacing, forbidden tropes, and 1–2 short human reference lines. Saved to style_bible.txt and cached in the prompt KV snapshot.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $state.styleBible)
                .font(.body)
                .frame(minHeight: 220)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    state.saveStyleBible()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(width: 560, height: 360)
    }
}

private struct ModelsSheet: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)
        let errColor = StudioAdaptiveColors.error(for: colorScheme)

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Local MLX Models (Shared Cache)").font(.headline)
                Spacer()
                Button {
                    state.autoSelectBestScriptModel()
                } label: {
                    Label("Auto-Pick Best", systemImage: "wand.and.stars")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Auto-select the best accuracy/efficiency MLX script model for your topic, duration, and \(state.ramCapGB) GB RAM cap.")

                Button {
                    state.refreshScriptModels()
                } label: {
                    HStack(spacing: 4) {
                        if state.isRefreshingModels {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(state.isRefreshingModels ? "Checking…" : "Refresh Latest")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(state.isRefreshingModels)
                .help("Fetch latest MLX script models and append only upgrades with higher accuracy or efficiency (≤ 44 GB).")
            }
            Text("Stored in ~/Library/Application Support/StudioPipeline/models/hf — never bundled inside the .dmg.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let status = state.modelRefreshStatus {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            let bestPick = state.recommendedLocalScriptPick
            Text("Recommended (≤ \(state.ramCapGB) GB cap · Best match: \(bestPick.displayName))").font(.subheadline.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(state.scriptModels) { item in
                        let isCached = state.cachedModels.contains { $0.lowercased() == item.id.lowercased() }
                        let partial = state.incompleteDownload(for: item.id)
                        let finishingThis = state.isDownloadingModel
                            && state.downloadingModelID?.lowercased() == item.id.lowercased()
                            && state.downloadStatus?.phase == .completed
                        let downloadingThis = state.isDownloadingModel
                            && state.downloadingModelID?.lowercased() == item.id.lowercased()
                            && !finishingThis
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.id).font(.caption.monospaced().bold())
                                    if item.id == bestPick.modelID {
                                        Text("Best Fit")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.2), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    if let reason = item.upgradeReason {
                                        Text(reason.badgeLabel)
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(okColor.opacity(0.16), in: Capsule())
                                            .foregroundStyle(okColor)
                                    }
                                }
                                Text("~\(item.estRAMGB) GB · \(item.note) · Acc \(Int(item.accuracyScore.rounded())) · Eff \(Int(item.efficiencyScore.rounded()))")
                                    .font(.caption2)
                                    .foregroundStyle(item.estRAMGB <= state.ramCapGB ? Color.secondary : warnColor)
                            }
                            Spacer()
                            if downloadingThis {
                                Text("\(state.downloadStatus?.roundedPercent ?? 0)%")
                                    .font(.caption.monospacedDigit().bold())
                                    .foregroundStyle(Color.accentColor)
                                Button("Pause") { state.cancelDownload() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            } else if finishingThis {
                                Text("Finishing…")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(okColor)
                            } else if isCached {
                                Button("Use") {
                                    state.modelID = item.id
                                    state.backend = "mlx"
                                    dismiss()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            } else if partial != nil {
                                Button("Resume") { state.resumeDownload(item.id) }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(state.isDownloadingModel)
                            } else {
                                Button("Download") { state.downloadModel(item.id) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(state.isDownloadingModel)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .frame(maxHeight: 200)

            HStack {
                TextField("Custom Hugging Face repo ID", text: $state.customModelID)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())
                if state.isDownloadingModel {
                    Button("Pause") { state.cancelDownload() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    let hasPartial = state.incompleteDownload(for: state.customModelID) != nil
                    Button(hasPartial ? "Resume" : "Download") { state.downloadModel(state.customModelID) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(state.customModelID.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            if let dl = state.downloadStatus {
                let accent: Color = {
                    switch dl.phase {
                    case .completed: return okColor
                    case .paused: return warnColor
                    case .failed: return errColor
                    default: return Color.accentColor
                    }
                }()
                let cardTitle: String = {
                    if dl.errorCode == "delete_failed" { return "Not removed · \(dl.shortName)" }
                    switch dl.phase {
                    case .completed: return "Download complete · \(dl.shortName)"
                    case .failed, .paused: return "Download not completed · \(dl.shortName)"
                    default: return dl.isResuming ? "Resuming \(dl.shortName)" : "Downloading \(dl.shortName)"
                    }
                }()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(cardTitle)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Spacer()
                        if dl.phase == .downloading || dl.phase == .completed || dl.percent > 0 {
                            Text("\(dl.roundedPercent)%")
                                .font(.caption.monospacedDigit().bold())
                                .foregroundStyle(accent)
                        }
                    }
                    if dl.phase == .preparing && dl.percent <= 0 {
                        ProgressView().progressViewStyle(.linear).tint(accent)
                    } else if dl.phase != .idle {
                        ProgressView(value: dl.fractionCompleted, total: 1.0)
                            .progressViewStyle(.linear)
                            .tint(accent)
                    }
                    HStack {
                        Text((dl.phase == .failed || dl.phase == .paused) ? (dl.message ?? "Download not completed.") : dl.progressSummary)
                            .font(.caption2)
                            .foregroundStyle((dl.phase == .failed || dl.phase == .paused) ? Color.primary : Color.secondary)
                        Spacer()
                        if dl.canResume && !state.isDownloadingModel {
                            Button("Resume") { state.resumeDownload(dl.repoID) }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                        }
                        if !dl.phase.isActive {
                            Button("Dismiss") { state.dismissDownloadStatus() }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }
                }
                .padding(10)
                .background(
                    (dl.phase == .failed || dl.phase == .paused) ? accent.opacity(0.11) : StudioAdaptiveColors.fieldSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }

            let listedIncomplete = state.incompleteDownloads.filter { item in
                !(state.isDownloadingModel && state.downloadingModelID?.lowercased() == item.repoID.lowercased())
            }
            if !listedIncomplete.isEmpty {
                Text("Incomplete (\(listedIncomplete.count)) — not cached yet").font(.caption.bold()).foregroundStyle(warnColor)
                ForEach(listedIncomplete) { item in
                    HStack {
                        Text("\(item.repoID) · \(item.progressLabel)")
                            .font(.caption2.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("Resume") { state.resumeDownload(item.repoID) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .disabled(state.isDownloadingModel)
                        Button {
                            state.deleteCachedModel(item.repoID)
                        } label: {
                            Image(systemName: "trash").font(.caption2)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }

            if !state.cachedModels.isEmpty {
                Text("Cached (\(state.cachedModels.count))").font(.subheadline.bold())
                List(state.cachedModels, id: \.self) { id in
                    HStack {
                        Text(id).font(.caption2.monospaced())
                        Spacer()
                        Button("Select") {
                            state.modelID = id
                            state.backend = "mlx"
                        }
                        .font(.caption2)
                        Button {
                            state.deleteCachedModel(id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption2)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                .frame(height: 85)
            }

            HStack {
                Button("Refresh") { state.refreshCachedModels() }
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(width: 640, height: 560)
    }
}
