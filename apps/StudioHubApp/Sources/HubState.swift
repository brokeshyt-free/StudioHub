import AppKit
import Darwin
import Foundation
import StudioContract

enum HubTab: String, CaseIterable, Identifiable, Sendable {
    case create
    case apps
    case models
    case test
    case settings
    case keys

    var id: String { rawValue }

    var title: String {
        switch self {
        case .create: return "Create"
        case .apps: return "Apps"
        case .models: return "Models"
        case .test: return "Test"
        case .settings: return "Settings"
        case .keys: return "Keys"
        }
    }

    var icon: String {
        switch self {
        case .create: return "sparkles"
        case .apps: return "square.grid.2x2"
        case .models: return "cpu"
        case .test: return "gauge.with.dots.needle.67percent"
        case .settings: return "slider.horizontal.3"
        case .keys: return "key.fill"
        }
    }
}

enum AutoPilotPhase: Equatable, Sendable {
    case idle
    case writing
    case waitingForReview
    case rendering
    case done
    case failed(String)

    var isActive: Bool {
        switch self {
        case .writing, .rendering: return true
        default: return false
        }
    }

    var label: String {
        switch self {
        case .idle: return "Ready"
        case .writing: return "1/2 · Writing script & shotlist (shakespeare-worker)…"
        case .waitingForReview: return "Paused for review — edit in Shakespeare or continue"
        case .rendering: return "2/2 · Rendering & checking video (video-worker)…"
        case .done: return "Complete · final.mp4 ready (0 GB RAM)"
        case .failed(let msg): return "Failed: \(msg)"
        }
    }
}

struct BenchmarkRecord: Identifiable, Sendable {
    let id = UUID()
    let timestamp: String
    let mode: String
    let combo: String
    let wallSec: Double
    let ramCapGB: Int
    let leaseCleared: Bool
    let passed: Bool
}

struct ComponentStatus: Identifiable, Sendable {
    let id: String
    let name: String
    let installed: Bool
    let detail: String
}

@MainActor
final class HubState: ObservableObject {
    @Published var activeTab: HubTab = .create
    @Published var settings: StudioSettings
    @Published var peekArt: Bool = false
    @Published var activeLease: GPULease?
    @Published var statusBanner: String?

    // Auto-Pilot (Create)
    @Published var projectID: String = "runaway_ramp_demo"
    @Published var title: String = "How Runaway Truck Ramps Work"
    @Published var summary: String = "Why runaway truck ramps use loose pea gravel and a 12-degree slope instead of flat concrete. Show a loaded semi entering fast at dusk, tires sinking deep into gravel, and rolling safely to a stop."
    @Published var stylePreset: String = "gritty_documentary_35mm"
    @Published var availableStyles: [StylePack] = StudioStyleCatalog.builtIn
    @Published var durationSec: Double = 15.0
    @Published var useLiveBackend: Bool = false
    @Published var pauseForReview: Bool = false
    @Published var phase: AutoPilotPhase = .idle
    @Published var createLog: String = ""
    @Published var createLiveState: StudioLiveState = StudioLiveState()
    @Published var latestReview: ReviewReport?
    @Published var reviewHistory: [ReviewReport] = []
    /// Text behind the Copy report button for the last Create run (empty until a run has ended).
    @Published var createRunReport: String = ""
    /// One line naming the places where the app stepped in during the last Create run.
    @Published var createRunSummary: String?
    /// What was changed when settings saved by an older build were reset (shown once).
    @Published var settingsResetNotes: [String] = []

    // Apps & Runtime
    @Published var components: [ComponentStatus] = []
    @Published var isInstallingRuntime: Bool = false
    @Published var isInstallingFFmpeg: Bool = false
    @Published var runtimeLog: String = ""

    // Models
    @Published var cachedModels: [String] = []
    @Published var incompleteDownloads: [IncompleteModelDownload] = []
    @Published var customModelID: String = ""
    @Published var isDownloadingModel: Bool = false
    @Published var downloadingModelID: String? = nil
    @Published var downloadStatus: ModelDownloadStatus? = nil
    @Published var needsRuntimeForDownload: Bool = false
    @Published var catalogCache: DiscoveredCatalogCache = DiscoveredCatalogCache()
    @Published var refreshingScopes: Set<String> = []
    @Published var lastRefreshReport: ModelRefreshReport?
    @Published var modelRefreshStatus: String?
    @Published var recommendationRequest: String = ""

    // Test & Benchmark
    @Published var isBenchmarking: Bool = false
    @Published var benchLog: String = ""
    @Published var benchLiveState: StudioLiveState = StudioLiveState()
    @Published var benchHistory: [BenchmarkRecord] = []
    /// Text behind the Copy report button for the last smoke test.
    @Published var benchRunReport: String = ""

    // API Keys (tracks presence only; never stores raw secret in memory after save)
    @Published var keyPresence: [String: Bool] = [:]
    @Published var keyDrafts: [String: String] = [:]

    let physicalRAMGB: Int = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))
    let paths = StudioPaths()
    private let leaseManager: LeaseManager
    private let catalogUpdater = ModelCatalogUpdater()
    private var activeProcess: Process?
    private var downloadProcess: Process?
    private var runtimeProcess: Process?
    private var pollTimer: Timer?
    private var isReloadingSettings: Bool = false
    private var stoppedByUser: Bool = false
    /// Identifies the Create run in progress, so a run that was stopped cannot touch a newer one.
    private var createRunID = UUID()
    private var createRunStartedAt: Date?
    /// The step the Create run is in, `writing` or `render` (named in the report when it fails).
    private var createRunStep: String = "writing"
    private var downloadLineBuffer: String = ""
    private var downloadRawOutputTail: String = ""
    private var downloadCancelledByUser: Bool = false
    private var receivedDownloadEvent: Bool = false
    private var activeDownloadRunID: UUID?

    init() {
        let p = StudioPaths()
        self.leaseManager = LeaseManager(leaseURL: p.leaseFile)
        let loaded = StudioSettings.loadReportingMigration(from: p.settingsFile)
        var initial = loaded.settings
        let firstRun = !FileManager.default.fileExists(atPath: p.settingsFile.path)
        if firstRun {
            initial.ramCapGB = StudioInstall.initialCap()
        }
        self.settings = initial
        self.catalogCache = DiscoveredCatalogCache.load(from: p.modelCatalogCacheFile)
        if loaded.wasMigrated {
            // Settings saved by an older build were reset to this build's defaults. Store the new
            // revision now so the reset happens once, and keep what changed for a one-time note.
            try? loaded.settings.save(to: p.settingsFile, notify: true)
            self.settingsResetNotes = loaded.migrationNotes
        }
        refreshLease()
        refreshComponents()
        refreshCachedModels()
        refreshKeyPresence()
        reloadStyles()

        if firstRun {
            activeTab = .apps
            statusBanner = physicalRAMGB < 16
                ? "This Mac has less than 16 GB of memory. Avoid heavy local models."
                : "Welcome to Brokesh. Install Runtime here, then choose a writing model in Models."
            if settings.autoSelectBestModels {
                applyRecommendedCombo(announce: false)
            } else {
                persistSettings()
            }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshLease()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: WakeSignal.settingsChangedNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reloadSettingsFromDisk()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: WakeSignal.catalogChangedNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reloadCatalogCacheFromDisk()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: WakeSignal.notificationName,
            object: StudioWakeTarget.hub.rawValue,
            queue: .main
        ) { [weak self] note in
            let pid = note.userInfo?["project_id"] as? String
            Task { @MainActor in
                if let pid { self?.projectID = pid }
                self?.refreshLease()
            }
        }

        // Auto-refresh superior models quietly on launch when enabled and cache is stale (> 6h).
        if settings.autoRefreshModels {
            let stale = catalogCache.lastRefreshedAt.map { Date().timeIntervalSince($0) > 6 * 3600 } ?? true
            if stale {
                Task { @MainActor [weak self] in
                    await self?.performModelRefresh(scope: .all, scopeKey: "all", silent: true)
                }
            }
        }
    }

    var isAnyAIRunning: Bool {
        phase.isActive || isBenchmarking || activeLease != nil
    }

    func reloadStyles() {
        availableStyles = StudioStyleCatalog.loadAll(customDirectory: paths.stylesDirectory)
    }

    func toggleFavoriteStyle(_ id: String) {
        settings.toggleFavoriteStyle(id)
        persistSettings()
    }

    func openStylesFolder() {
        try? FileManager.default.createDirectory(at: paths.stylesDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(paths.stylesDirectory)
    }

    var isBackdropPaused: Bool {
        settings.pauseArtDuringAI && isAnyAIRunning
    }

    var sanitizedProjectID: String {
        let lower = projectID.lowercased().map { ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" }
        let s = String(lower).trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
        return s.isEmpty ? "studio_project" : s
    }

    var settingsJSONPreview: String {
        guard let data = try? AtomicIO.makeEncoder().encode(settings),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    var wiredLimitCommand: String? {
        guard let mb = settings.requiredWiredLimitMB else { return nil }
        return "sudo sysctl iogpu.wired_limit_mb=\(mb)"
    }

    func handleIncomingURL(_ url: URL) {
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let pid = comps.queryItems?.first(where: { $0.name == "project" })?.value,
           !pid.isEmpty {
            projectID = pid
        }
    }

    func persistSettings() {
        guard !isReloadingSettings else { return }
        do {
            try settings.save(to: paths.settingsFile, notify: true)
        } catch {
            statusBanner = "Failed to save settings: \(error.localizedDescription)"
        }
    }

    private func reloadSettingsFromDisk() {
        isReloadingSettings = true
        let fresh = StudioSettings.load(from: paths.settingsFile)
        if fresh != settings {
            settings = fresh
        }
        isReloadingSettings = false
    }

    func applyPreset(_ preset: ExecutionPreset) {
        settings.applyPreset(preset)
        if settings.autoSelectBestModels {
            applyRecommendedCombo(presetOverride: preset, announce: false)
        } else {
            persistSettings()
        }
    }

    func setRAMCap(_ gb: Int) {
        let clamped = min(44, max(16, gb))
        guard settings.ramCapGB != clamped else { return }
        settings.ramCapGB = clamped
        if settings.autoSelectBestModels {
            applyRecommendedCombo(announce: false)
        } else {
            persistSettings()
        }
    }

    var missingKeysForActiveMode: [String] {
        var missing: [String] = []
        let stages = [settings.stages.script, settings.stages.texture, settings.stages.video]
        for st in stages where st.mode == .cloud {
            if let env = StudioModelCatalog.requiredEnvKey(forProvider: st.cloudProvider),
               StudioKeychain.resolveSecret(env) == nil,
               !missing.contains(env) {
                missing.append(env)
            }
        }
        if settings.audio.isElevenLabsEnabled,
           StudioKeychain.resolveSecret("ELEVENLABS_API_KEY") == nil,
           !missing.contains("ELEVENLABS_API_KEY") {
            missing.append("ELEVENLABS_API_KEY")
        }
        if settings.review.autoReview && settings.review.vlmReviewEnabled,
           let vlmEnv = StudioModelCatalog.requiredEnvKey(forProvider: settings.review.vlmProvider),
           StudioKeychain.resolveSecret(vlmEnv) == nil,
           !missing.contains(vlmEnv) {
            missing.append(vlmEnv)
        }
        return missing
    }

    func scriptWorkerArgs(command: String, projectID pid: String, useLive: Bool, extra: [String] = []) -> [String] {
        var args = [command, "--project", pid, "--memory-cap", String(settings.ramCapGB)]
        if !useLive {
            args.append(contentsOf: ["--backend", "mock"])
        } else {
            let st = settings.stages.script
            switch st.mode {
            case .local:
                args.append(contentsOf: ["--backend", "mlx", "--model", st.localModel])
            case .cloud:
                let provider = st.cloudProvider ?? "openrouter"
                let model = st.cloudModel ?? "qwen/qwen3.5-plus"
                args.append(contentsOf: ["--backend", "cloud", "--provider", provider, "--model", model])
            case .server:
                let url = st.serverURL ?? "http://localhost:11434/v1"
                let model = st.serverModel ?? "qwen4:35b"
                args.append(contentsOf: ["--backend", "server", "--server-url", url, "--model", model])
            }
        }
        if !settings.runtime.dry { args.append("--no-dry") }
        if !settings.runtime.antislop { args.append("--no-antislop") }
        if !settings.runtime.promptCache { args.append("--no-prompt-cache") }
        if !settings.runtime.kv8 { args.append("--no-kv8") }
        if !settings.runtime.xgrammar { args.append("--no-xgrammar") }
        args.append(contentsOf: ["--voice-speed", String(format: "%.2f", settings.audio.effectiveSpeed)])
        if settings.audio.isElevenLabsEnabled { args.append("--voice-enabled") }
        if settings.audio.effectiveVideoModelAudio { args.append("--video-audio") }
        args.append(contentsOf: extra)
        return args
    }

    func videoWorkerArgs(projectID pid: String, useLive: Bool, extra: [String] = []) -> [String] {
        var args = ["render", "--project", pid, "--memory-cap", String(settings.ramCapGB)]
        if !useLive {
            args.append(contentsOf: ["--backend", "mock"])
        } else {
            let tex = settings.stages.texture
            let vid = settings.stages.video
            args.append(contentsOf: [
                "--backend", "live",
                "--texture-mode", tex.mode.rawValue,
                "--video-mode", vid.mode.rawValue,
                "--engine", vid.localModel
            ])
            if tex.mode == .local, !tex.localModel.isEmpty {
                args.append(contentsOf: ["--local-texture-model", tex.localModel])
            }
            if tex.mode == .cloud, let m = tex.cloudModel, !m.isEmpty {
                args.append(contentsOf: ["--texture-model", m])
            }
            if vid.mode == .cloud, let m = vid.cloudModel, !m.isEmpty {
                args.append(contentsOf: ["--video-model", m])
            }
            let audio = settings.audio
            args.append(contentsOf: ["--audio-provider", audio.provider.rawValue])
            if audio.isElevenLabsEnabled {
                args.append(contentsOf: [
                    "--elevenlabs-voice", audio.voiceID,
                    "--elevenlabs-model", audio.modelID,
                    "--elevenlabs-format", audio.outputFormat,
                    "--elevenlabs-speed", String(format: "%.2f", audio.effectiveSpeed),
                    "--elevenlabs-stability", String(format: "%.2f", audio.stability),
                    "--elevenlabs-similarity", String(format: "%.2f", audio.similarityBoost),
                    "--elevenlabs-style", String(format: "%.2f", audio.style)
                ])
                if !audio.useSpeakerBoost { args.append("--no-speaker-boost") }
            } else if audio.effectiveVideoModelAudio {
                args.append("--video-audio")
            }
        }
        if !settings.runtime.qlip { args.append("--no-qlip") }
        if !settings.runtime.nag { args.append("--no-nag") }
        if settings.runtime.blockStreamer { args.append("--block-streamer") }
        if settings.runtime.singleExpertLoRA { args.append("--single-expert-lora") }
        if !settings.runtime.evictTextEncoder { args.append("--no-evict-text-encoder") }
        if !settings.runtime.upscale2x { args.append("--no-upscale") }
        args.append(contentsOf: extra)
        return args
    }

    func refreshLease() {
        let next = try? leaseManager.currentLiveLease()
        if next != activeLease {
            activeLease = next
        }
    }

    var estimatedPeakRAMGB: Int {
        let sRam: Int = {
            guard settings.stages.script.mode == .local else { return 0 }
            return scriptModels.first(where: { $0.id == settings.stages.script.localModel })?.estRAMGB ?? 0
        }()
        let tRam: Int = {
            guard settings.stages.texture.mode == .local else { return 0 }
            return textureModels.first(where: { $0.id == settings.stages.texture.localModel })?.estRAMGB ?? 0
        }()
        let vRam: Int = {
            guard settings.stages.video.mode == .local else { return 0 }
            guard let entry = videoModels.first(where: { $0.id == settings.stages.video.localModel }) else { return 0 }
            return ModelComboRecommender.effectiveLocalRAMGB(for: entry, blockStreamerEnabled: settings.runtime.blockStreamer)
        }()
        return max(sRam, max(tRam, vRam))
    }

    func copyToClipboard(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        statusBanner = "Copied \(label) to clipboard."
    }

    // MARK: - Component & Binary Discovery

    func locateWorker(_ name: String) -> URL? {
        let fm = FileManager.default
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)"),
            StudioInstall.location("Shakespeare.app").appendingPathComponent("Contents/Helpers/\(name)"),
            StudioInstall.location("Render.app").appendingPathComponent("Contents/Helpers/\(name)"),
            paths.binDirectory.appendingPathComponent(name),
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/\(name)")
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    func locateHelperScript(_ name: String) -> URL? {
        let fm = FileManager.default
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)"),
            StudioInstall.location("StudioHub.app").appendingPathComponent("Contents/Helpers/\(name)"),
            paths.scriptsDirectory.appendingPathComponent(name)
        ]
        return candidates.first { fm.isReadableFile(atPath: $0.path) }
    }

    private func locateExecutable(_ name: String) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates = [
            paths.binDirectory.appendingPathComponent(name),
            home.appendingPathComponent(".local/bin/\(name)"),
            home.appendingPathComponent(".cargo/bin/\(name)"),
            URL(fileURLWithPath: "/opt/homebrew/bin/\(name)"),
            URL(fileURLWithPath: "/usr/local/bin/\(name)")
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    func refreshComponents() {
        let fm = FileManager.default
        let shakespeareApp = StudioInstall.app("Shakespeare.app") != nil
        let renderApp = StudioInstall.app("Render.app") != nil
        let uvBin = locateExecutable("uv")
        let scultaBin = locateExecutable("sculta")
        let ffmpegBin = locateExecutable("ffmpeg")
        let ffprobeBin = locateExecutable("ffprobe")
        let ffmpegOK = (ffmpegBin != nil && ffprobeBin != nil)
        let benchVenv = paths.venvsDirectory.appendingPathComponent("bench", isDirectory: true)
        let benchPythonOK = fm.isExecutableFile(atPath: benchVenv.appendingPathComponent("bin/python").path)
        let missingBenchPackages = benchPythonOK
            ? StudioVenvInspector.missingPackages(["huggingface_hub", "tiktoken", "xgrammar"], inVenv: benchVenv)
            : ["huggingface_hub", "tiktoken", "xgrammar"]
        let benchOK = benchPythonOK && missingBenchPackages.isEmpty
        let mfluxOK = fm.isExecutableFile(atPath: paths.venvsDirectory.appendingPathComponent("mflux/bin/python").path)
        // The video program (ltx-2-mlx) lives in its own environment; only the LTX-2.3 choices need it.
        let videoVenv = paths.venvsDirectory.appendingPathComponent("video", isDirectory: true)
        let videoOK = fm.isExecutableFile(atPath: videoVenv.appendingPathComponent("bin/python").path)
            && StudioVenvInspector.missingPackages(["ltx_pipelines_mlx"], inVenv: videoVenv).isEmpty

        let ffmpegDetail: String = {
            if let ff = ffmpegBin, ffprobeBin != nil {
                return "Ready (\(ff.path))"
            } else if ffmpegBin != nil {
                return "ffmpeg found, missing ffprobe — click Install FFmpeg"
            } else {
                return "Downloads static Apple Silicon ffmpeg + ffprobe (no Homebrew needed)"
            }
        }()

        let benchDetail: String = {
            if benchOK {
                return "Ready (hf, mlx-lm, mlx-vlm, tiktoken, xgrammar)"
            } else if benchPythonOK {
                return "Missing \(missingBenchPackages.joined(separator: ", ")) — click Install Runtime"
            } else {
                return "Created automatically by Install Runtime"
            }
        }()

        components = [
            ComponentStatus(id: "shakespeare", name: "Shakespeare.app", installed: shakespeareApp, detail: StudioInstall.app("Shakespeare.app")?.path ?? "Place Shakespeare.app beside StudioHub.app"),
            ComponentStatus(id: "render", name: "Render.app", installed: renderApp, detail: StudioInstall.app("Render.app")?.path ?? "Place Render.app beside StudioHub.app"),
            ComponentStatus(id: "uv", name: "uv (Standalone Python 3.12)", installed: uvBin != nil, detail: uvBin.map { "Ready (\($0.path))" } ?? "Installed automatically by Install Runtime"),
            ComponentStatus(id: "sculta", name: "sculta v0.4.7 (3D Blockout CLI)", installed: scultaBin != nil, detail: scultaBin.map { "Ready (\($0.path))" } ?? "Installed automatically by Install Runtime"),
            ComponentStatus(id: "ffmpeg", name: "ffmpeg + ffprobe (Video & QA)", installed: ffmpegOK, detail: ffmpegDetail),
            ComponentStatus(id: "bench", name: "LLM & Downloader Venv (mlx + tiktoken + xgrammar)", installed: benchOK, detail: benchDetail),
            ComponentStatus(id: "mflux", name: "ControlNet Texture Venv (mflux)", installed: mfluxOK, detail: mfluxOK ? "Ready (venvs/mflux)" : "Created automatically by Install Runtime"),
            ComponentStatus(id: "video", name: "AI Video Program (ltx-2-mlx)", installed: videoOK, detail: videoOK ? "Ready (venvs/video)" : "Added by Install Runtime. Only the LTX-2.3 choices in Models > Video need it.")
        ]
    }

    func openSiblingApp(_ target: StudioWakeTarget) {
        let appName: String
        switch target {
        case .shakespeare: appName = "Shakespeare.app"
        case .render: appName = "Render.app"
        case .hub: appName = "StudioHub.app"
        }
        let appURL = StudioInstall.location("\(appName)")
        if let schemeURL = WakeSignal.url(for: target, projectID: sanitizedProjectID),
           NSWorkspace.shared.urlForApplication(toOpen: schemeURL) != nil {
            NSWorkspace.shared.open(schemeURL)
            return
        }
        if FileManager.default.fileExists(atPath: appURL.path) {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] _, err in
                Task { @MainActor in
                    if let err {
                        self?.statusBanner = "Could not open \(appName): \(err.localizedDescription)"
                    } else if let pid = self?.sanitizedProjectID {
                        WakeSignal.post(target: target, projectID: pid)
                    }
                }
            }
        } else {
            statusBanner = "\(appName) was not found. Keep all three Brokesh apps together."
        }
    }

    func openFolder(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    func installRuntime(includeMFlux: Bool = true) {
        guard !isInstallingRuntime, !isInstallingFFmpeg else { return }
        guard let script = locateHelperScript("install-runtime.sh") else {
            let msg = "install-runtime.sh not found in app bundle. Extract the complete Brokesh folder again."
            runtimeLog = msg + "\n"
            statusBanner = msg
            return
        }
        isInstallingRuntime = true
        needsRuntimeForDownload = false
        runtimeLog = "==> Running standalone runtime installer (uv + sculta + ffmpeg/ffprobe + Python venvs)…\n"
        statusBanner = "Installing runtime (uv, sculta, ffmpeg & Python venvs)…"
        var args = [script.path]
        // The picture tool and the video program each get their own environment, installed
        // from the exact library versions listed in the app (nothing newer).
        if includeMFlux { args.append(contentsOf: ["--with-mflux", "--with-video"]) }
        Task {
            let code = await runStreamingProcess(
                executable: URL(fileURLWithPath: "/bin/bash"),
                arguments: args,
                slot: .runtime,
                onChunk: { [weak self] chunk in self?.runtimeLog += chunk }
            )
            self.isInstallingRuntime = false
            self.runtimeLog += (code == 0) ? "\nRuntime installation complete.\n" : "\nInstaller exited with code \(code).\n"
            self.refreshComponents()
            self.refreshCachedModels()
            self.statusBanner = (code == 0)
                ? "Runtime installed! uv, sculta, ffmpeg, and Hugging Face downloader are ready."
                : "Runtime installer finished with errors (exit \(code)) — see Installer Log."
        }
    }

    func installFFmpegOnly() {
        guard !isInstallingRuntime, !isInstallingFFmpeg else { return }
        guard let script = locateHelperScript("install-runtime.sh") else {
            let msg = "install-runtime.sh not found in app bundle."
            runtimeLog = msg + "\n"
            statusBanner = msg
            return
        }
        isInstallingFFmpeg = true
        runtimeLog = "==> Installing static macOS ffmpeg + ffprobe…\n"
        statusBanner = "Installing static macOS ffmpeg & ffprobe…"
        Task {
            let code = await runStreamingProcess(
                executable: URL(fileURLWithPath: "/bin/bash"),
                arguments: [script.path, "--ffmpeg-only"],
                slot: .runtime,
                onChunk: { [weak self] chunk in self?.runtimeLog += chunk }
            )
            self.isInstallingFFmpeg = false
            self.runtimeLog += (code == 0) ? "\nffmpeg & ffprobe installed.\n" : "\nffmpeg installer exited with code \(code).\n"
            self.refreshComponents()
            self.statusBanner = (code == 0)
                ? "Installed ffmpeg + ffprobe into StudioPipeline/bin."
                : "FFmpeg install failed (exit \(code)) — see Installer Log."
        }
    }

    func cancelRuntimeInstall() {
        runtimeProcess?.terminate()
        runtimeProcess = nil
        isInstallingRuntime = false
        isInstallingFFmpeg = false
        runtimeLog += "\nStopped by user.\n"
        statusBanner = "Runtime installation cancelled."
    }

    // MARK: - Models

    var scriptModels: [ModelCatalogEntry] { catalogCache.mergedScriptModels() }
    /// Local picture and video choices are limited to the ones that have a working route today.
    var textureModels: [ModelCatalogEntry] { catalogCache.selectableTextureModels() }
    var videoModels: [ModelCatalogEntry] { catalogCache.selectableVideoModels() }
    var cloudScriptModels: [CloudModelEntry] { catalogCache.mergedCloudScriptModels() }
    var cloudTextureModels: [CloudModelEntry] { catalogCache.mergedCloudTextureModels() }
    var cloudVideoModels: [CloudModelEntry] { catalogCache.mergedCloudVideoModels() }
    var vlmCriticModels: [CloudModelEntry] { catalogCache.mergedVLMCriticModels() }
    var audioModels: [AudioModelEntry] { catalogCache.mergedAudioModels() }
    var isRefreshingAnyModel: Bool { !refreshingScopes.isEmpty }

    var activeStylePack: StylePack? {
        availableStyles.first(where: { $0.id == stylePreset })
    }

    var effectiveRecommendationRequest: String {
        let custom = recommendationRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        return "\(title) \(summary)".trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var currentRecommendation: ModelComboRecommendation {
        let keys = Set(keyPresence.filter(\.value).keys)
        let input = ModelRecommendationInput.from(
            settings: settings,
            userRequest: effectiveRecommendationRequest,
            durationSec: durationSec,
            stylePack: activeStylePack,
            balancePreference: settings.modelBalancePreference,
            preserveStageModes: true,
            availableKeys: keys
        )
        return ModelComboRecommender.recommend(input: input, catalog: catalogCache)
    }

    func applyRecommendedCombo(presetOverride: ExecutionPreset? = nil, announce: Bool = true) {
        let keys = Set(keyPresence.filter(\.value).keys)
        let input = ModelRecommendationInput.from(
            settings: settings,
            userRequest: effectiveRecommendationRequest,
            durationSec: durationSec,
            stylePack: activeStylePack,
            balancePreference: settings.modelBalancePreference,
            presetOverride: presetOverride,
            preserveStageModes: presetOverride == nil,
            availableKeys: keys
        )
        let rec = ModelComboRecommender.recommend(input: input, catalog: catalogCache)
        rec.apply(to: &settings, applyModePreset: presetOverride != nil)
        persistSettings()
        if announce {
            let ramDesc = rec.peakRAMGB > 0 ? "\(rec.peakRAMGB) GB peak" : "0 GB GPU"
            statusBanner = "Auto-selected \(rec.intent.displayName): \(rec.script.displayName) → \(rec.texture.displayName) → \(rec.video.displayName) (\(ramDesc))."
        }
    }

    func isRefreshing(_ scopeKey: String) -> Bool {
        refreshingScopes.contains(scopeKey) || refreshingScopes.contains("all")
    }

    func reloadCatalogCacheFromDisk() {
        let fresh = DiscoveredCatalogCache.load(from: paths.modelCatalogCacheFile)
        if fresh != catalogCache {
            catalogCache = fresh
        }
    }

    func refreshModels(scope: ModelRefreshScope = .all, scopeKey: String = "all") {
        guard !refreshingScopes.contains(scopeKey), !refreshingScopes.contains("all") else { return }
        Task { @MainActor [weak self] in
            await self?.performModelRefresh(scope: scope, scopeKey: scopeKey, silent: false)
        }
    }

    func performModelRefresh(scope: ModelRefreshScope, scopeKey: String, silent: Bool) async {
        refreshingScopes.insert(scopeKey)
        if !silent {
            modelRefreshStatus = "Checking latest models against accuracy & efficiency baselines…"
        }
        let snapshot = catalogCache
        let serverURL = settings.stages.script.serverURL
        let report = await catalogUpdater.refresh(
            scope: scope,
            existingCache: snapshot,
            serverURL: serverURL,
            maxLocalRAMGB: 44
        )
        refreshingScopes.remove(scopeKey)
        catalogCache = report.updatedCache
        lastRefreshReport = report
        modelRefreshStatus = report.summaryText
        try? report.updatedCache.save(to: paths.modelCatalogCacheFile, notify: true)
        if settings.autoSelectBestModels && report.appendedCount > 0 {
            applyRecommendedCombo(announce: false)
        }
        if !silent || report.appendedCount > 0 {
            statusBanner = report.summaryText
        }
    }

    func resetDiscoveredModels() {
        catalogCache = DiscoveredCatalogCache()
        lastRefreshReport = nil
        modelRefreshStatus = "Reset to built-in curated model baselines."
        try? catalogCache.save(to: paths.modelCatalogCacheFile, notify: true)
        statusBanner = modelRefreshStatus
    }

    func refreshCachedModels() {
        let scan = ModelCacheInspector.scan(modelsDirectory: paths.modelsDirectory)
        cachedModels = scan.completedModels
        incompleteDownloads = scan.incompleteDownloads
    }

    /// True when every Hugging Face repo this choice needs is on disk (an LTX-2.3 pack needs
    /// two: the pack and its text encoder).
    func isModelCached(_ localOrRepoID: String) -> Bool {
        StudioModelCatalog.isFullyDownloaded(localOrRepoID, cachedRepoIDs: cachedModels)
    }

    /// The repo a model's row is about right now: the one being downloaded, else the first one
    /// still missing, else its main repo.
    func activeDownloadRepo(for localOrRepoID: String) -> String {
        StudioModelCatalog.activeDownloadRepoID(
            for: localOrRepoID,
            cachedRepoIDs: cachedModels,
            downloadingRepoID: isDownloadingModel ? downloadingModelID : nil
        )
    }

    func incompleteDownload(for localOrRepoID: String) -> IncompleteModelDownload? {
        let target = StudioModelCatalog.downloadRepoID(for: localOrRepoID).lowercased()
        return incompleteDownloads.first { $0.repoID.lowercased() == target }
    }

    func deleteCachedModel(_ localOrRepoID: String) {
        let repo = StudioModelCatalog.downloadRepoID(for: localOrRepoID)
        if isDownloadingModel && downloadingModelID?.lowercased() == repo.lowercased() {
            statusBanner = "Pause the download of \(repo) before removing it."
            return
        }
        do {
            let outcome = try ModelCacheInspector.deleteModel(repoID: repo, modelsDirectory: paths.modelsDirectory)
            statusBanner = outcome.freedBytes > 0
                ? "Removed \(repo) — freed \(ModelDownloadStatus.formatByteCount(outcome.freedBytes))."
                : "Removed files for \(repo)."
        } catch ModelDeleteError.downloadInProgress {
            statusBanner = "\(repo) is downloading in another Studio window. Pause it there before removing it."
            return
        } catch {
            statusBanner = "Could not remove \(repo)."
        }
        if !isDownloadingModel && downloadStatus?.repoID.lowercased() == repo.lowercased() {
            downloadStatus = nil
        }
        refreshCachedModels()
    }

    func dismissDownloadStatus() {
        guard !isDownloadingModel else { return }
        downloadStatus = nil
    }

    private func resolveDownloadCommand(repoID: String) -> (executable: URL, arguments: [String], usesStructuredHelper: Bool)? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        // 1. Preferred: structured `hf_download.py` helper for byte-accurate progress, strict verification, and Resume.
        if let helper = locateHelperScript("hf_download.py") {
            let pyCandidates: [URL] = [
                paths.venvsDirectory.appendingPathComponent("bench/bin/python"),
                paths.venvsDirectory.appendingPathComponent("mflux/bin/python")
            ]
            if let py = pyCandidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) {
                return (py, ["-u", helper.path, repoID], true)
            }
            if let uvBin = locateExecutable("uv") {
                return (
                    uvBin,
                    ["run", "--quiet", "--with", "huggingface_hub", helper.path, repoID],
                    true
                )
            }
        }

        // 2. Fallback: direct `hf` / `huggingface-cli` or `uv` if helper script is absent.
        let excludeArgs = [
            "--exclude", "*.bin",
            "--exclude", "*.pt",
            "--exclude", "*.msgpack",
            "--exclude", "*.h5",
            "--exclude", "*.onnx"
        ]
        let cliCandidates: [URL] = [
            paths.venvsDirectory.appendingPathComponent("bench/bin/hf"),
            paths.venvsDirectory.appendingPathComponent("bench/bin/huggingface-cli"),
            paths.venvsDirectory.appendingPathComponent("mflux/bin/hf"),
            paths.venvsDirectory.appendingPathComponent("mflux/bin/huggingface-cli"),
            paths.binDirectory.appendingPathComponent("hf"),
            paths.binDirectory.appendingPathComponent("huggingface-cli"),
            home.appendingPathComponent(".local/bin/hf"),
            home.appendingPathComponent(".local/bin/huggingface-cli"),
            URL(fileURLWithPath: "/opt/homebrew/bin/hf"),
            URL(fileURLWithPath: "/opt/homebrew/bin/huggingface-cli"),
            URL(fileURLWithPath: "/usr/local/bin/hf"),
            URL(fileURLWithPath: "/usr/local/bin/huggingface-cli")
        ]
        if let cli = cliCandidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) {
            return (cli, ["download", repoID] + excludeArgs, false)
        }
        if let uvBin = locateExecutable("uv") {
            return (
                uvBin,
                ["tool", "run", "--from", "huggingface_hub", "hf", "download", repoID] + excludeArgs,
                false
            )
        }

        return nil
    }

    func downloadModel(_ localOrRepoID: String) {
        let raw = localOrRepoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !isDownloadingModel else { return }
        // A choice that needs more than one repo downloads them one after the other: this
        // call takes the first one that is still missing.
        let repoID = StudioModelCatalog.nextRepoToDownload(for: raw, cachedRepoIDs: cachedModels)
            ?? StudioModelCatalog.downloadRepoID(for: raw)

        guard let cmd = resolveDownloadCommand(repoID: repoID) else {
            needsRuntimeForDownload = true
            let msg = "Downloader runtime isn't installed yet. Click 'Install Runtime Now' to set it up."
            downloadStatus = ModelDownloadStatus(
                repoID: repoID,
                phase: .failed,
                errorCode: "missing_runtime",
                message: msg
            )
            statusBanner = msg
            return
        }

        let existingPartial = incompleteDownload(for: repoID)
        let runID = UUID()
        activeDownloadRunID = runID
        needsRuntimeForDownload = false
        isDownloadingModel = true
        downloadingModelID = repoID
        downloadLineBuffer = ""
        downloadRawOutputTail = ""
        downloadCancelledByUser = false
        receivedDownloadEvent = false
        downloadStatus = ModelDownloadStatus(
            repoID: repoID,
            phase: .preparing,
            percent: existingPartial?.percent ?? 0,
            downloadedBytes: existingPartial?.downloadedBytes ?? 0,
            totalBytes: existingPartial?.totalBytes ?? 0,
            isResuming: existingPartial != nil,
            message: existingPartial != nil ? "Resuming download…" : "Checking model files…"
        )
        let shortName = repoID.split(separator: "/").last.map(String.init) ?? repoID
        statusBanner = existingPartial != nil ? "Resuming \(shortName)…" : "Downloading \(shortName)…"

        Task {
            guard self.activeDownloadRunID == runID, !self.downloadCancelledByUser else { return }
            let code = await runStreamingProcess(
                executable: cmd.executable,
                arguments: cmd.arguments,
                slot: .download,
                onChunk: { [weak self] chunk in
                    guard let self, self.activeDownloadRunID == runID else { return }
                    self.consumeDownloadChunk(chunk)
                }
            )
            guard self.activeDownloadRunID == runID else { return }
            self.flushDownloadLineBuffer()
            let wasCancelled = self.downloadCancelledByUser
            self.isDownloadingModel = false
            self.downloadingModelID = nil
            self.refreshCachedModels()

            let verifiedCached = self.isModelCached(repoID)
            let updatedPartial = self.incompleteDownload(for: repoID)

            let settled = ModelDownloadStatus.settled(
                last: self.downloadStatus,
                repoID: repoID,
                exitCode: code,
                wasCancelledByUser: wasCancelled,
                isVerifiedCached: verifiedCached,
                partial: updatedPartial,
                receivedEvent: self.receivedDownloadEvent,
                rawOutputTail: self.downloadRawOutputTail
            )
            self.downloadStatus = settled
            switch settled.phase {
            case .completed:
                if let next = StudioModelCatalog.nextRepoToDownload(for: raw, cachedRepoIDs: self.cachedModels),
                   next.lowercased() != repoID.lowercased() {
                    // This choice needs another repo too (an LTX-2.3 pack and its text encoder).
                    self.downloadModel(raw)
                    let nextName = next.split(separator: "/").last.map(String.init) ?? next
                    self.statusBanner = "Downloaded \(shortName). Now downloading \(nextName), which this model also needs…"
                } else {
                    self.statusBanner = "Downloaded \(shortName)."
                }
            case .paused:
                self.statusBanner = "Download paused — click Resume anytime."
            default:
                self.statusBanner = settled.message ?? "Download not completed."
            }
        }
    }

    func resumeDownload(_ localOrRepoID: String) {
        downloadModel(localOrRepoID)
    }

    func pauseModelDownload() {
        guard isDownloadingModel else { return }
        downloadCancelledByUser = true
        if var st = downloadStatus, st.phase.isActive {
            st.message = "Pausing download…"
            downloadStatus = st
        }
        statusBanner = "Pausing download…"
        guard let proc = downloadProcess else {
            isDownloadingModel = false
            downloadingModelID = nil
            if var st = downloadStatus, st.phase.isActive {
                st.phase = .paused
                st.errorCode = "paused"
                st.message = "Download not completed. Click Resume to continue."
                downloadStatus = st
            }
            return
        }
        let pid = proc.processIdentifier
        let runID = activeDownloadRunID
        proc.terminate()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self,
                  self.activeDownloadRunID == runID,
                  self.downloadCancelledByUser,
                  let running = self.downloadProcess,
                  running.processIdentifier == pid,
                  running.isRunning else {
                return
            }
            kill(pid, SIGKILL)
        }
    }

    func cancelModelDownload() {
        pauseModelDownload()
    }

    private func consumeDownloadChunk(_ chunk: String) {
        let normalized = chunk.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        downloadRawOutputTail += normalized
        if downloadRawOutputTail.count > 4_000 {
            downloadRawOutputTail = String(downloadRawOutputTail.suffix(3_000))
        }
        downloadLineBuffer += normalized
        while let newlineIdx = downloadLineBuffer.firstIndex(of: "\n") {
            let line = String(downloadLineBuffer[..<newlineIdx])
            downloadLineBuffer.removeSubrange(...newlineIdx)
            handleDownloadLine(line)
        }
    }

    private func flushDownloadLineBuffer() {
        let remaining = downloadLineBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        downloadLineBuffer = ""
        if !remaining.isEmpty {
            handleDownloadLine(remaining)
        }
    }

    private func handleDownloadLine(_ line: String) {
        guard let event = ModelDownloadEvent.parse(line: line) else { return }
        receivedDownloadEvent = true
        let base = downloadStatus ?? ModelDownloadStatus(repoID: event.repo ?? downloadingModelID ?? "")
        downloadStatus = event.applying(to: base)
    }

    // MARK: - API Keys (Keychain only)

    func refreshKeyPresence() {
        var map: [String: Bool] = [:]
        for item in StudioModelCatalog.apiKeyNames {
            map[item.env] = StudioKeychain.hasKey(item.env)
        }
        keyPresence = map
    }

    func saveKey(_ env: String) {
        let val = (keyDrafts[env] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !val.isEmpty else { return }
        if StudioKeychain.save(val, for: env) {
            keyDrafts[env] = ""
            keyPresence[env] = true
            statusBanner = "Saved \(env) to macOS Keychain."
        } else {
            statusBanner = "Failed to save \(env) to Keychain."
        }
    }

    func deleteKey(_ env: String) {
        _ = StudioKeychain.delete(env)
        keyDrafts[env] = ""
        keyPresence[env] = false
        statusBanner = "Removed \(env) from macOS Keychain."
    }

    // MARK: - Auto-Pilot Orchestrator

    /// What a Create run was started with. Kept for the whole run so both steps and the report
    /// use the same project and mode even if the fields on screen are edited meanwhile.
    private struct CreateRunInputs {
        var projectID: String = ""
        var title: String = ""
        var topic: String = ""
        var style: String = ""
        var durationSec: Double = 0
        var live: Bool = false
    }

    private var createRunInputs = CreateRunInputs()

    func startAutoPilot() {
        guard !phase.isActive, !isBenchmarking else { return }
        persistSettings()
        projectID = sanitizedProjectID
        createLog = ""
        createRunReport = ""
        createRunSummary = nil
        createLiveState.resetForNewRun(app: .shakespeare)
        createLiveState.stageTitle = "Starting Auto-Pilot…"
        latestReview = nil
        reviewHistory = []
        stoppedByUser = false
        let runID = UUID()
        createRunID = runID
        createRunStartedAt = Date()
        createRunStep = "writing"
        createRunInputs = CreateRunInputs(
            projectID: sanitizedProjectID,
            title: title,
            topic: summary,
            style: stylePreset,
            durationSec: durationSec,
            live: useLiveBackend
        )
        Task {
            await runWriteStage(runID: runID)
            finishCreateRun(runID: runID)
        }
    }

    func continueAfterReview() {
        guard phase == .waitingForReview else { return }
        stoppedByUser = false
        let runID = createRunID
        Task {
            await runRenderStage(runID: runID)
            finishCreateRun(runID: runID)
        }
    }

    func stopActiveRun() {
        stoppedByUser = true
        activeProcess?.terminate()
        activeProcess = nil
        if phase.isActive {
            phase = .failed("Stopped by user")
            createLiveState.markFinished(succeeded: false)
        }
        if isBenchmarking {
            isBenchmarking = false
            benchLiveState.markFinished(succeeded: false)
        }
        refreshLease()
    }

    private func runWriteStage(runID: UUID) async {
        let run = createRunInputs
        createRunStep = "writing"
        guard let sw = locateWorker("shakespeare-worker") else {
            phase = .failed("shakespeare-worker binary not found in the Brokesh apps folder")
            createLiveState.markFinished(succeeded: false)
            return
        }
        phase = .writing
        let args = scriptWorkerArgs(
            command: "generate",
            projectID: run.projectID,
            useLive: run.live,
            extra: [
                "--title", run.title,
                "--topic", run.topic,
                "--style", run.style,
                "--duration", String(format: "%.1f", run.durationSec)
            ]
        )
        let label = run.live ? settings.stages.script.mode.displayName : "Mock"
        createLog += "==> [1/2] shakespeare-worker (\(label), cap \(settings.ramCapGB) GB)\n"
        let code = await runStreamingProcess(
            executable: sw,
            arguments: args,
            enableLiveEvents: true,
            onChunk: { [weak self] chunk in self?.createLog += chunk },
            onLiveEvent: { [weak self] event in self?.createLiveState.apply(event) }
        )
        refreshLease()
        guard runID == createRunID, !stoppedByUser else { return }
        guard code == 0 else {
            let cleanErr = ModelDownloadErrorFormatter.simpleWorkerError(
                fromLog: createLog,
                fallback: "Script generation failed"
            )
            phase = .failed(cleanErr)
            statusBanner = cleanErr
            createLiveState.markFinished(succeeded: false)
            return
        }
        createLog += "==> shakespeare-worker exited (0 GB Metal RAM reclaimed).\n"
        if pauseForReview {
            phase = .waitingForReview
            createLiveState.markFinished(succeeded: true)
            return
        }
        // When the app had to write the text itself and the render would spend money, wait for
        // the user instead of spending it on a stand-in script.
        if run.live {
            let writer = RunReportBuilder.gather(paths: paths, projectID: run.projectID, since: createRunStartedAt).writer
            if let reason = RunReportBuilder.paidStepPauseReason(writer: writer, settings: settings) {
                createLog += "==> Paused before the render: \(reason)\n"
                statusBanner = reason
                phase = .waitingForReview
                createLiveState.markFinished(succeeded: true)
                return
            }
        }
        await runRenderStage(runID: runID)
    }

    /// Renders once. The check at the end only reports what it found: nothing is rewritten or
    /// rendered again.
    private func runRenderStage(runID: UUID) async {
        let run = createRunInputs
        createRunStep = "render"
        guard let vw = locateWorker("video-worker") else {
            phase = .failed("video-worker binary not found in the Brokesh apps folder")
            createLiveState.markFinished(succeeded: false)
            return
        }
        // Results left by an earlier render must not be read as this one's.
        let fbURL = paths.feedbackFile(projectID: run.projectID)
        let revURL = paths.reviewReportFile(projectID: run.projectID)
        try? FileManager.default.removeItem(at: fbURL)
        try? FileManager.default.removeItem(at: revURL)

        phase = .rendering
        var extraArgs: [String] = ["--min-score", String(settings.review.minScore)]
        if !settings.review.autoReview {
            extraArgs.append("--no-review")
        } else if run.live && settings.review.vlmReviewEnabled {
            extraArgs.append(contentsOf: [
                "--vlm-review",
                "--vlm-provider", settings.review.vlmProvider,
                "--vlm-model", settings.review.vlmModel
            ])
        }

        let args = videoWorkerArgs(projectID: run.projectID, useLive: run.live, extra: extraArgs)
        let modeDesc = run.live ? "\(settings.stages.texture.mode.displayName) tex / \(settings.stages.video.mode.displayName) vid" : "Mock"
        createLog += "\n==> [2/2] video-worker (\(modeDesc), cap \(settings.ramCapGB) GB)\n"
        let code = await runStreamingProcess(
            executable: vw,
            arguments: args,
            enableLiveEvents: true,
            onChunk: { [weak self] chunk in self?.createLog += chunk },
            onLiveEvent: { [weak self] event in self?.createLiveState.apply(event) }
        )
        refreshLease()
        guard runID == createRunID, !stoppedByUser else { return }

        let review = try? AtomicIO.readJSON(ReviewReport.self, from: revURL)
        if let review {
            latestReview = review
            reviewHistory.append(review)
        }

        guard code == 0 else {
            let cleanErr = ModelDownloadErrorFormatter.simpleWorkerError(
                fromLog: createLog,
                fallback: "Video rendering failed"
            )
            phase = .failed(cleanErr)
            statusBanner = cleanErr
            createLiveState.markFinished(succeeded: false)
            return
        }

        if let review {
            // Without the AI critic this is a check of the clip files; it shows no score for looks.
            if review.passed {
                createLog += "==> \(review.plainSummary)\n"
            } else {
                let count = review.failedShots.count
                createLog += "==> \(review.checkName) flagged \(count) shot\(count == 1 ? "" : "s"). \(review.plainSummary) This is a report only: nothing was rewritten or rendered again.\n"
            }
        }
        createLog += "==> video-worker exited (0 GB Metal RAM reclaimed).\n"
        phase = .done
        createLiveState.markFinished(succeeded: true)
    }

    /// Builds the text behind the Copy report button from what the workers saved and stores it
    /// in the project folder. Runs at the end of every Create run, however it ended.
    private func finishCreateRun(runID: UUID) {
        guard runID == createRunID else { return }
        let run = createRunInputs
        let end: RunEnd
        if stoppedByUser {
            end = .stoppedByUser
        } else {
            switch phase {
            case .waitingForReview:
                end = .pausedForReview
            case .failed(let reason):
                end = .failed(step: createRunStep, reason: reason)
            default:
                end = .finished
            }
        }
        let reports = RunReportBuilder.gather(paths: paths, projectID: run.projectID, since: createRunStartedAt)
        let text = RunReportBuilder.text(
            RunReportBuilder.Context(
                projectID: run.projectID,
                title: run.title,
                topic: run.topic,
                durationSec: run.durationSec,
                style: run.style,
                live: run.live,
                end: end,
                settings: settings,
                build: StudioSystemInfo.buildStamp(bundleURL: Bundle.main.bundleURL),
                system: StudioSystemInfo.machineLine(),
                log: createLog
            ),
            reports: reports
        )
        createRunReport = text
        createRunSummary = RunReportBuilder.fallbackSummary(reports)
        RunReportBuilder.save(text, to: paths.runReportFile(projectID: run.projectID))
    }

    func dismissSettingsResetNote() {
        settingsResetNotes = []
    }

    func revealFinalVideo() {
        let url = paths.projectDirectory(id: sanitizedProjectID).appendingPathComponent("renders/final.mp4")
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            openFolder(paths.projectDirectory(id: sanitizedProjectID))
        }
    }

    // MARK: - Test & Benchmark

    func runSmokeBenchmark(live: Bool) {
        guard !isBenchmarking, !phase.isActive else { return }
        guard let sw = locateWorker("shakespeare-worker"),
              let vw = locateWorker("video-worker") else {
            benchLog = "ERROR: Worker binaries not found. Install StudioHub/Shakespeare/Render first.\n"
            return
        }
        persistSettings()
        stoppedByUser = false
        isBenchmarking = true
        benchRunReport = ""
        let modeLabel = live ? settings.effectiveModeLabel : "Mock"
        let voiceTag = (live && settings.audio.isElevenLabsEnabled) ? " · ElevenLabs" : ""
        benchLog = "==> Starting \(modeLabel.uppercased()) combo smoke test (\(live ? settings.stageSummary : "offline")\(voiceTag), cap \(settings.ramCapGB) GB)…\n"
        benchLiveState.resetForNewRun(app: .shakespeare)
        benchLiveState.stageTitle = "Starting \(modeLabel) smoke test…"
        let start = Date()
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("studio-bench-\(UUID().uuidString)")
        let cap = settings.ramCapGB
        let scriptModel = settings.stages.script.mode == .cloud ? (settings.stages.script.cloudModel ?? "cloud") : settings.stages.script.localModel
        let texModel = settings.stages.texture.mode == .cloud ? (settings.stages.texture.cloudModel ?? "cloud") : settings.stages.texture.localModel
        let vidModel = settings.stages.video.mode == .cloud ? (settings.stages.video.cloudModel ?? "cloud") : settings.stages.video.localModel
        let swArgs = scriptWorkerArgs(
            command: "generate",
            projectID: "smoke",
            useLive: live,
            extra: [
                "--title", "Smoke Test",
                "--topic", "A steel cube sliding down a 12-degree ramp.",
                "--duration", "6",
                "--projects-root", tmpRoot.path
            ]
        )
        let vwArgs = videoWorkerArgs(projectID: "smoke", useLive: live, extra: ["--projects-root", tmpRoot.path])

        Task {
            defer { try? FileManager.default.removeItem(at: tmpRoot) }
            let swCode = await runStreamingProcess(
                executable: sw,
                arguments: swArgs,
                enableLiveEvents: true,
                onChunk: { [weak self] chunk in self?.benchLog += chunk },
                onLiveEvent: { [weak self] event in self?.benchLiveState.apply(event) }
            )
            let vwCode: Int32
            if swCode == 0 && !self.stoppedByUser {
                vwCode = await runStreamingProcess(
                    executable: vw,
                    arguments: vwArgs,
                    enableLiveEvents: true,
                    onChunk: { [weak self] chunk in self?.benchLog += chunk },
                    onLiveEvent: { [weak self] event in self?.benchLiveState.apply(event) }
                )
            } else {
                vwCode = self.stoppedByUser ? -1 : 1
            }

            let wall = (Date().timeIntervalSince(start) * 10).rounded() / 10
            let cleared = ((try? self.leaseManager.currentLiveLease()) == nil)
            let reviewURL = tmpRoot.appendingPathComponent("smoke/review_report.v1.json")
            let review = try? AtomicIO.readJSON(ReviewReport.self, from: reviewURL)
            let reviewOK = review?.passed ?? true
            let passed = (!self.stoppedByUser && swCode == 0 && vwCode == 0 && cleared && reviewOK)
            let shortScript = scriptModel.split(separator: "/").last.map(String.init) ?? scriptModel
            let shortTex = texModel.split(separator: "/").last.map(String.init) ?? texModel
            let shortVid = vidModel.split(separator: "/").last.map(String.init) ?? vidModel
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm:ss"
            let rec = BenchmarkRecord(
                timestamp: fmt.string(from: Date()),
                mode: modeLabel,
                combo: "\(shortScript) · \(shortTex) · \(shortVid)\(voiceTag)",
                wallSec: wall,
                ramCapGB: cap,
                leaseCleared: cleared,
                passed: passed
            )
            self.benchHistory.insert(rec, at: 0)
            let scoreNote = review.map { " · \($0.shortSummary)" } ?? ""
            self.benchLog += "\n==> \(passed ? "PASS" : "FAIL") · \(wall)s\(scoreNote) · lease cleared: \(cleared)\n"

            // The report is built now, while the temporary project folder still exists.
            let benchEnd: RunEnd
            if self.stoppedByUser {
                benchEnd = .stoppedByUser
            } else if swCode != 0 {
                benchEnd = .failed(
                    step: "writing",
                    reason: ModelDownloadErrorFormatter.simpleWorkerError(fromLog: self.benchLog, fallback: "Script generation failed")
                )
            } else if vwCode != 0 {
                benchEnd = .failed(
                    step: "render",
                    reason: ModelDownloadErrorFormatter.simpleWorkerError(fromLog: self.benchLog, fallback: "Video rendering failed")
                )
            } else {
                benchEnd = .finished
            }
            let benchPaths = StudioPaths(appSupportRoot: self.paths.appSupportRoot, projectsRoot: tmpRoot)
            self.benchRunReport = RunReportBuilder.text(
                RunReportBuilder.Context(
                    projectID: "smoke",
                    title: "Smoke Test",
                    topic: "A steel cube sliding down a 12-degree ramp.",
                    durationSec: 6,
                    live: live,
                    end: benchEnd,
                    settings: self.settings,
                    build: StudioSystemInfo.buildStamp(bundleURL: Bundle.main.bundleURL),
                    system: StudioSystemInfo.machineLine(),
                    log: self.benchLog
                ),
                reports: RunReportBuilder.gather(paths: benchPaths, projectID: "smoke")
            )
            self.benchLiveState.markFinished(succeeded: passed)
            self.isBenchmarking = false
            self.refreshLease()
        }
    }

    // MARK: - Subprocess Helper

    private enum ProcessSlot: Sendable {
        case worker
        case runtime
        case download
        case utility
    }

    @MainActor
    private final class LiveStreamParserBox {
        var parser = StudioLiveStreamParser()
    }

    private func runStreamingProcess(
        executable: URL,
        arguments: [String],
        slot: ProcessSlot = .worker,
        enableLiveEvents: Bool = false,
        onChunk: @escaping @MainActor @Sendable (String) -> Void,
        onLiveEvent: (@MainActor @Sendable (StudioLiveEvent) -> Void)? = nil
    ) async -> Int32 {
        let hfPath = paths.modelsDirectory.appendingPathComponent("hf").path
        let binPath = paths.binDirectory.path
        let home = FileManager.default.homeDirectoryForCurrentUser
        let localBin = home.appendingPathComponent(".local/bin").path
        let cargoBin = home.appendingPathComponent(".cargo/bin").path
        let keychainEnv = StudioKeychain.environmentOverrides()
        let streamBox = enableLiveEvents ? LiveStreamParserBox() : nil

        try? FileManager.default.createDirectory(
            at: paths.modelsDirectory.appendingPathComponent("hf", isDirectory: true),
            withIntermediateDirectories: true
        )

        return await withCheckedContinuation { continuation in
            let proc = Process()
            proc.executableURL = executable
            proc.arguments = arguments
            var env = ProcessInfo.processInfo.environment
            env["HF_HOME"] = hfPath
            env["HF_HUB_DISABLE_UPDATE_CHECK"] = "1"
            env["MLX_LM_CACHE_LIMIT"] = "0"
            env["PYTHONUNBUFFERED"] = "1"
            if enableLiveEvents {
                env["STUDIO_LIVE_EVENTS"] = "1"
            }
            env["PATH"] = "\(binPath):\(localBin):\(cargoBin):/opt/homebrew/bin:/usr/local/bin:\(env["PATH"] ?? "/usr/bin:/bin")"
            for (k, v) in keychainEnv {
                env[k] = v
            }
            proc.environment = env

            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                let str = String(decoding: data, as: UTF8.self)
                if !str.isEmpty {
                    Task { @MainActor in
                        if let box = streamBox {
                            let parsed = box.parser.ingest(str)
                            if !parsed.logText.isEmpty { onChunk(parsed.logText) }
                            for ev in parsed.events { onLiveEvent?(ev) }
                        } else {
                            onChunk(str)
                        }
                    }
                }
            }
            proc.terminationHandler = { p in
                let code = p.terminationStatus
                let pid = p.processIdentifier
                pipe.fileHandleForReading.readabilityHandler = nil
                let tail = pipe.fileHandleForReading.readDataToEndOfFile()
                let tailStr = tail.isEmpty ? "" : String(decoding: tail, as: UTF8.self)
                Task { @MainActor [weak self] in
                    if let box = streamBox {
                        if !tailStr.isEmpty {
                            let parsed = box.parser.ingest(tailStr)
                            if !parsed.logText.isEmpty { onChunk(parsed.logText) }
                            for ev in parsed.events { onLiveEvent?(ev) }
                        }
                        let flushed = box.parser.flush()
                        if !flushed.logText.isEmpty { onChunk(flushed.logText) }
                        for ev in flushed.events { onLiveEvent?(ev) }
                    } else if !tailStr.isEmpty {
                        onChunk(tailStr)
                    }
                    switch slot {
                    case .worker:
                        if self?.activeProcess?.processIdentifier == pid { self?.activeProcess = nil }
                    case .runtime:
                        if self?.runtimeProcess?.processIdentifier == pid { self?.runtimeProcess = nil }
                    case .download:
                        if self?.downloadProcess?.processIdentifier == pid { self?.downloadProcess = nil }
                    case .utility:
                        break
                    }
                    self?.refreshLease()
                    continuation.resume(returning: code)
                }
            }
            do {
                try proc.run()
                switch slot {
                case .worker: self.activeProcess = proc
                case .runtime: self.runtimeProcess = proc
                case .download: self.downloadProcess = proc
                case .utility: break
                }
                self.refreshLease()
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                Task { @MainActor in
                    onChunk("Launch failed: \(error.localizedDescription)\n")
                    continuation.resume(returning: -1)
                }
            }
        }
    }
}
