import AppKit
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
                app: .render,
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
            // Left: Project & Shot Queue
            VStack(alignment: .leading, spacing: 10) {
                Text("Project").font(.headline)
                HStack {
                    TextField("Project ID", text: $state.projectID)
                        .textFieldStyle(.roundedBorder)
                    Button("Load") { state.loadProject() }
                }

                Divider()
                Text(state.backend == "live" && state.textureMode == .cloud && state.videoMode == .cloud ? "Render Settings (0 GB local GPU)" : "Render Settings (<= \(state.ramCapGB) GB)").font(.headline)
                if state.backend == "live" && (state.textureMode == .local || state.videoMode == .local) && state.ramCapGB > 36 {
                    Label("Above 36 GB needs macOS wired limit (see Studio Hub → Models)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(warnColor)
                }
                Picker("Backend", selection: $state.backend) {
                    Text("Mock").tag("mock")
                    Text("Live").tag("live")
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if state.backend == "live" {
                    HStack {
                        Text("Texture").font(.caption).frame(width: 50, alignment: .leading)
                        Picker("Texture", selection: $state.textureMode) {
                            Text("Local").tag(StageMode.local)
                            Text("Cloud").tag(StageMode.cloud)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    Text(state.textureMode == .cloud ? state.textureCloudModel : state.textureLocalModel)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack {
                        Text("Video").font(.caption).frame(width: 50, alignment: .leading)
                        Picker("Video", selection: $state.videoMode) {
                            Text("Local").tag(StageMode.local)
                            Text("Cloud").tag(StageMode.cloud)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    if state.videoMode == .cloud {
                        Text(state.videoCloudModel)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                // Only motion choices that have a working route are offered.
                HStack(spacing: 6) {
                    Text("Motion").font(.caption).foregroundStyle(.secondary)
                    Picker("Motion", selection: $state.videoLocalModel) {
                        ForEach(StudioModelCatalog.selectableVideoModels) { entry in
                            Text(entry.name).tag(entry.id)
                        }
                        if !StudioModelCatalog.selectableVideoModels.contains(where: { $0.id == state.videoLocalModel }) {
                            Text(state.videoLocalModel).tag(state.videoLocalModel)
                        }
                    }
                    .labelsHidden()
                    .disabled(state.backend != "live" || state.videoMode != .local)
                }

                Group {
                    Toggle("M5 speed add-on (not connected yet)", isOn: $state.useQlipMLX)
                        .help("Has no effect in this version: the app has no tested hook for the qlip-mlx add-on.")
                    Toggle("Follow \"avoid\" prompts on LTX-2 (experimental)", isOn: $state.enableNAG)
                        .help("Steers each AI clip away from the things in the shot's negative prompt. The video program marks this as experimental (--nag).")
                    Toggle("Stream from SSD to save RAM", isOn: $state.enableBlockStreamer)
                        .help("Reads the LTX-2.3 model from disk block by block (--low-ram): much lower memory, a little slower. Switched on by itself when the model would not fit the memory limit.")
                    Toggle("Fast single-pass Wan 2.2 (not connected yet)", isOn: $state.useSingleExpertLoRA)
                        .help("Has no effect in this version: Wan 2.2 has no working video program yet.")
                    Toggle("2× sharper upscale", isOn: $state.enableUpscale2x)
                        .help("Doubles output resolution cleanly before export (Lanczos).")
                }
                .font(.caption)

                Label(
                    state.audioSettings.isElevenLabsEnabled
                        ? "Audio: ElevenLabs (video model muted)"
                        : (state.audioSettings.effectiveVideoModelAudio ? "Audio: Native video model" : "Audio: Off (video model muted)"),
                    systemImage: state.audioSettings.isElevenLabsEnabled ? "waveform" : "speaker.slash"
                )
                .font(.caption2)
                .foregroundStyle(.secondary)

                HStack {
                    Button(state.isRunning ? "Rendering..." : "Render All") {
                        state.renderAll()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.isRunning || state.shotlist == nil || state.isBlockedByShakespeare)

                    if state.isRunning {
                        ProgressView().controlSize(.small)
                        Button("Stop") { state.stopWorker() }
                    }
                    Button("Reveal Video") { state.openFinalVideoInFinder() }
                        .disabled(state.report?.finalVideoPath == nil)
                }

                Divider()
                HStack {
                    Text("Shot Queue").font(.headline)
                    Spacer()
                    if state.isRunning {
                        Toggle("Follow", isOn: $state.autoFollowLiveShot)
                            .toggleStyle(.checkbox)
                            .font(.caption2)
                            .help("Automatically switch previews to the shot currently rendering.")
                    } else if let rev = state.latestReview {
                        let failCount = rev.failedShots.count
                        Label(
                            failCount == 0 ? (rev.vlmUsed ? String(format: "AI critic %.1f/10", rev.averageScore) : "File check ok") : "\(failCount) issue\(failCount == 1 ? "" : "s")",
                            systemImage: failCount == 0 ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(failCount == 0 ? okColor : warnColor)
                    }
                }
                if let list = state.shotlist {
                    List(list.shots, selection: $state.selectedShotID) { shot in
                        let liveShot = state.liveState.shots[shot.shotID]
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(shot.shotID).font(.caption.bold().monospaced())
                                if let liveShot, !liveShot.stage.isEmpty {
                                    Text(StudioLiveShotsStrip.stageDisplayName(liveShot.stage))
                                        .font(.caption2)
                                        .foregroundStyle(liveShot.status == "running" ? Color.accentColor : Color.secondary)
                                        .lineLimit(1)
                                } else {
                                    Text("\(shot.motionMode.rawValue) · \(shot.frameCount)f")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if let liveShot {
                                if liveShot.status == "running" {
                                    ProgressView().controlSize(.mini)
                                } else if let score = liveShot.score {
                                    Text("\(score)/10")
                                        .font(.caption2.monospacedDigit().bold())
                                        .foregroundStyle(score >= 7 ? okColor : warnColor)
                                } else {
                                    Text(liveShot.status)
                                        .font(.caption2.bold())
                                        .foregroundStyle(
                                            (liveShot.status == "ok" || liveShot.status == "cached")
                                                ? okColor
                                                : (liveShot.status == "failed" ? errColor : Color.secondary)
                                        )
                                }
                            } else if let st = state.status(for: shot.shotID) {
                                Text(st.rawValue)
                                    .font(.caption2.bold())
                                    .foregroundStyle(st == .ok ? okColor : (st == .failed ? errColor : Color.secondary))
                            }
                        }
                        .tag(shot.shotID)
                    }
                    .scrollContentBackground(.hidden)
                    .background(StudioAdaptiveColors.subSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Text("No shotlist.v1.json found for '\(state.projectID)'.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            .padding()
            .frame(minWidth: 290, idealWidth: 320, maxWidth: 380)

            // Right: Live Status, Previews, Caught Issues, Feedback, Logs
            VStack(alignment: .leading, spacing: 10) {
                if state.isBlockedByShakespeare {
                    Label("Shakespeare.app is holding the GPU lease. Stop or finish drafting there before rendering.", systemImage: "lock.fill")
                        .font(.caption.bold())
                        .foregroundStyle(errColor)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(errColor.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                if state.liveState.hasContent {
                    StudioLiveStatusBanner(liveState: state.liveState, compact: true)
                }

                if let shot = state.selectedShot {
                    let liveShot = state.liveState.shots[shot.shotID]
                    let shotRev = liveShot?.previewRevision ?? 0
                    let refreshKey = "\(state.projectID)-\(shot.shotID)-\(shotRev)-\(state.liveState.globalPreviewRevision)-\(state.report?.totalWallSec ?? 0)-\(state.latestReview?.round ?? 0)"
                    HStack(spacing: 8) {
                        Text("Preview — \(shot.shotID)").font(.headline)
                        if let liveShot, !liveShot.stage.isEmpty {
                            Text(StudioLiveShotsStrip.stageDisplayName(liveShot.stage))
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.16), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                        if let score = liveShot?.score {
                            Text("AI critic \(score)/10")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background((score >= 7 ? okColor : warnColor).opacity(0.16), in: Capsule())
                                .foregroundStyle(score >= 7 ? okColor : warnColor)
                        }
                        Spacer()
                        if let detail = liveShot?.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    HStack(spacing: 10) {
                        PassPreview(title: "Sculta", url: state.imageURL(for: shot.shotID, filename: "preview.png"), refreshKey: refreshKey)
                        PassPreview(title: "Depth", url: state.imageURL(for: shot.shotID, filename: "depth.png"), refreshKey: refreshKey)
                        PassPreview(title: "Lineart", url: state.imageURL(for: shot.shotID, filename: "lineart.png"), refreshKey: refreshKey)
                        PassPreview(title: "Keyframe", url: state.imageURL(for: shot.shotID, filename: "keyframe_0001.png"), refreshKey: refreshKey)
                    }
                    .frame(height: 190)

                    Divider()
                    Text("Send Revision to Shakespeare").font(.subheadline.bold())
                    HStack {
                        Picker("Reason", selection: $state.feedbackReason) {
                            ForEach(FeedbackReason.allCases, id: \.self) { r in
                                Text(Self.displayLabel(for: r)).tag(r)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 195)

                        TextField("Details (e.g. raise truck Z by +0.2m)", text: $state.feedbackDetails)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                if !state.isRunning { state.sendRevisionToShakespeare() }
                            }

                        Button("← Send Revision") { state.sendRevisionToShakespeare() }
                            .disabled(state.isRunning)
                    }
                } else {
                    ContentUnavailableView("Select a Shot", systemImage: "video", description: Text("Load a project created by Shakespeare.app."))
                }

                if !state.liveState.issues.isEmpty {
                    StudioLiveIssuesCard(
                        issues: state.liveState.issues,
                        title: "Render, Video & QA Bugs Caught",
                        maxHeight: 140
                    )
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
                            Color.clear.frame(height: 1).id("render_log_bottom")
                        }
                    }
                    .onChange(of: state.logs) { _, _ in
                        proxy.scrollTo("render_log_bottom", anchor: .bottom)
                    }
                }
                .padding(6)
                .background(StudioAdaptiveColors.fieldSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.75))
            }
            .padding()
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
                    StudioAppIconView(app: .render, size: 20)
                    Circle()
                        .fill(state.activeLease == nil ? okColor : (state.isBlockedByShakespeare ? errColor : warnColor))
                        .frame(width: 8, height: 8)
                    Text(state.statusMessage).font(.caption)
                }
            }
        }
    }

    private static func displayLabel(for reason: FeedbackReason) -> String {
        switch reason {
        case .intersecting: return "Objects overlapping"
        case .disjoint: return "Parts floating / detached"
        case .outOfFrame: return "Subject out of frame"
        case .strictManifold: return "3D mesh geometry error"
        case .lowQuality: return "Low visual quality"
        case .renderError: return "Render or audio error"
        case .blackFrame: return "Black or dark clip"
        case .frozenMotion: return "Frozen / static motion"
        case .durationMismatch: return "Clip or voiceover length"
        case .resolutionMismatch: return "Wrong resolution"
        case .wrongStyle: return "Art style mismatch"
        case .visualArtifact: return "Visual glitch / artifact"
        case .badMotion: return "Awkward camera / motion"
        case .userEdit: return "Custom edit request"
        }
    }
}

private struct PassPreview: View {
    let title: String
    let url: URL
    let refreshKey: String

    @BrokeshViewState private var loadedImage: NSImage? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(StudioAdaptiveColors.subSurface(for: colorScheme))
                if let img = loadedImage {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .transition(.opacity)
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.75)
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(url.path)|\(refreshKey)") {
            loadedImage = NSImage(contentsOf: url)
        }
    }
}

// Use the property wrapper on Command Line Tools SDKs without SwiftUI macro plugins.
private typealias BrokeshViewState<Value> = SwiftUI.State<Value>
