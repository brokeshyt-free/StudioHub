import AppKit
import Darwin
import Foundation
import ShakespeareCore
import StudioContract

@MainActor
final class AppState: ObservableObject {
    @Published var projectID: String = "runaway_ramp_demo"
    @Published var title: String = "How Runaway Truck Ramps Work"
    @Published var topic: String = "Why runaway truck ramps use loose pea gravel and a 12-degree slope instead of flat concrete."
    @Published var stylePreset: String = "gritty_documentary_35mm"
    @Published var availableStyles: [StylePack] = StudioStyleCatalog.builtIn
    @Published var favoriteStyles: [String] = StudioSettings.defaultFavoriteStyles
    @Published var styleBible: String = "Short, concrete sentences. Physical facts first. Zero cliches, zero rhetorical questions, no 'not just X, but Y' contrast tropes."
    @Published var durationSec: Double = 10.0

    @Published var backend: String = "mock" // "mock", "mlx", "cloud", or "server"
    @Published var modelID: String = "mlx-community/Qwen3-30B-A3B-4bit-DWQ"
    @Published var cloudProvider: String = "openrouter"
    @Published var serverURL: String = "http://localhost:11434/v1"
    @Published var writerLoRAPath: String = ""
    @Published var directorLoRAPath: String = ""
    @Published var antislopProfilePath: String = ""

    @Published var showStyleBibleSheet: Bool = false
    @Published var showModelsSheet: Bool = false
    @Published var cachedModels: [String] = []
    @Published var incompleteDownloads: [IncompleteModelDownload] = []
    @Published var customModelID: String = ""
    @Published var isDownloadingModel: Bool = false
    @Published var downloadingModelID: String? = nil
    @Published var downloadStatus: ModelDownloadStatus? = nil

    @Published var scriptText: String = ""
    @Published var slopReport: SlopReport = SlopLinter().analyze("")
    @Published var shotlist: Shotlist?
    @Published var selectedShotID: String?
    @Published var validationErrors: [ValidationErrorItem] = []
    @Published var pendingFeedback: RenderFeedback?

    @Published var activeLease: GPULease?
    @Published var isRunning: Bool = false
    @Published var logs: String = ""
    @Published var statusMessage: String = "Idle (0 GB MLX RAM)"
    @Published var liveState: StudioLiveState = StudioLiveState()

    @Published var appearance: StudioAppearance = .system
    @Published var glassTint: GlassTint = .balanced
    @Published var pauseArtDuringAI: Bool = true
    @Published var ramCapGB: Int = 36
    @Published var peekArt: Bool = false
    @Published var scriptModels: [ModelCatalogEntry] = StudioModelCatalog.scriptModels
    @Published var isRefreshingModels: Bool = false
    @Published var modelRefreshStatus: String?

    private let paths = StudioPaths()
    private let leaseManager = LeaseManager()
    private let validator = ShotlistValidator()
    private let catalogUpdater = ModelCatalogUpdater()
    private var workerProcess: Process?
    private var downloadProcess: Process?
    private var pollTimer: Timer?
    private var liveStreamParser = StudioLiveStreamParser()
    private var cachedVoiceSpeed: Double = 1.0
    private var lastLiveLintAt: Date = .distantPast
    private var downloadLineBuffer: String = ""
    private var downloadRawOutputTail: String = ""
    private var downloadCancelledByUser: Bool = false
    private var receivedDownloadEvent: Bool = false
    private var activeDownloadRunID: UUID?

    init() {
        applySharedSettings()
        reloadModelCatalog()
        refreshLease()
        loadProject()
        refreshCachedModels()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshLease()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: WakeSignal.notificationName,
            object: StudioWakeTarget.shakespeare.rawValue,
            queue: .main
        ) { [weak self] note in
            let pid = note.userInfo?["project_id"] as? String
            Task { @MainActor in
                if let pid { self?.projectID = pid }
                self?.loadProject()
                self?.refreshLease()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: WakeSignal.settingsChangedNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.applySharedSettings()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: WakeSignal.catalogChangedNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reloadModelCatalog()
            }
        }
    }

    func reloadModelCatalog() {
        let cache = DiscoveredCatalogCache.load(from: paths.modelCatalogCacheFile)
        scriptModels = cache.mergedScriptModels()
    }

    func refreshScriptModels() {
        guard !isRefreshingModels else { return }
        isRefreshingModels = true
        modelRefreshStatus = "Checking latest MLX script models…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            let cache = DiscoveredCatalogCache.load(from: self.paths.modelCatalogCacheFile)
            let report = await self.catalogUpdater.refresh(
                scope: .scriptLocal,
                existingCache: cache,
                maxLocalRAMGB: 44
            )
            try? report.updatedCache.save(to: self.paths.modelCatalogCacheFile, notify: true)
            self.scriptModels = report.updatedCache.mergedScriptModels()
            self.modelRefreshStatus = report.summaryText
            self.isRefreshingModels = false
        }
    }

    var recommendedLocalScriptPick: StageModelPick {
        let cache = DiscoveredCatalogCache.load(from: paths.modelCatalogCacheFile)
        let style = availableStyles.first(where: { $0.id == stylePreset })
        let prompt = "\(title) \(topic)".trimmingCharacters(in: .whitespacesAndNewlines)
        return ModelComboRecommender.recommendLocalScriptModel(
            topic: prompt,
            ramCapGB: ramCapGB,
            durationSec: durationSec,
            stylePack: style,
            catalog: cache
        )
    }

    func autoSelectBestScriptModel() {
        let pick = recommendedLocalScriptPick
        backend = "mlx"
        modelID = pick.modelID
        var s = StudioSettings.load(from: paths.settingsFile)
        s.stages.script.mode = .local
        s.stages.script.localModel = pick.modelID
        try? s.save(to: paths.settingsFile, notify: true)
        modelRefreshStatus = "Auto-selected \(pick.displayName) (~\(pick.estRAMGB) GB · Acc \(Int(pick.accuracyScore.rounded())) / Eff \(Int(pick.efficiencyScore.rounded())))."
    }

    func applySharedSettings() {
        let s = StudioSettings.load(from: paths.settingsFile)
        appearance = s.appearance
        glassTint = s.glassTint
        pauseArtDuringAI = s.pauseArtDuringAI
        ramCapGB = s.ramCapGB
        cachedVoiceSpeed = s.audio.effectiveSpeed
        favoriteStyles = s.favoriteStyles
        reloadStyles()
        cloudProvider = s.stages.script.cloudProvider ?? "openrouter"
        serverURL = s.stages.script.serverURL ?? "http://localhost:11434/v1"
        switch s.stages.script.mode {
        case .local:
            backend = "mlx"
        case .cloud:
            backend = "cloud"
        case .server:
            backend = "server"
        }
        syncModelForBackend(backend, from: s)
    }

    func syncModelForBackend(_ next: String, from settings: StudioSettings? = nil) {
        let s = settings ?? StudioSettings.load(from: paths.settingsFile)
        switch next {
        case "cloud":
            if let cm = s.stages.script.cloudModel, !cm.isEmpty { modelID = cm }
            if let cp = s.stages.script.cloudProvider, !cp.isEmpty { cloudProvider = cp }
        case "server":
            if let sm = s.stages.script.serverModel, !sm.isEmpty { modelID = sm }
            if let su = s.stages.script.serverURL, !su.isEmpty { serverURL = su }
        default:
            if !s.stages.script.localModel.isEmpty { modelID = s.stages.script.localModel }
        }
    }

    func updateAppearance(_ next: StudioAppearance) {
        appearance = next
        var s = StudioSettings.load(from: paths.settingsFile)
        s.appearance = next
        try? s.save(to: paths.settingsFile, notify: true)
    }

    func reloadStyles() {
        availableStyles = StudioStyleCatalog.loadAll(customDirectory: paths.stylesDirectory)
    }

    func toggleFavoriteStyle(_ id: String) {
        var s = StudioSettings.load(from: paths.settingsFile)
        s.toggleFavoriteStyle(id)
        favoriteStyles = s.favoriteStyles
        try? s.save(to: paths.settingsFile, notify: true)
    }

    func openStylesFolder() {
        try? FileManager.default.createDirectory(at: paths.stylesDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(paths.stylesDirectory)
    }

    var isBlockedByVideoWorker: Bool {
        if backend == "cloud" { return false }
        if backend == "server" && !OpenAICompatibleLLMBackend.isLocalServerURL(serverURL) { return false }
        return activeLease?.owner == .videoWorker
    }

    var selectedShot: Shot? {
        guard let shotlist else { return nil }
        if let selectedShotID, let match = shotlist.shots.first(where: { $0.shotID == selectedShotID }) {
            return match
        }
        return shotlist.shots.first
    }

    private var activeLinter: SlopLinter {
        let trimmed = antislopProfilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return SlopLinter() }
        return SlopLinter.load(profileURL: URL(fileURLWithPath: trimmed))
    }

    func handleIncomingURL(_ url: URL) {
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let pid = comps.queryItems?.first(where: { $0.name == "project" })?.value,
           !pid.isEmpty {
            projectID = pid
            loadProject()
        }
    }

    func refreshLease() {
        let next = try? leaseManager.currentLiveLease()
        if next != activeLease {
            activeLease = next
        }
        if !isRunning {
            let nextMsg: String
            if let lease = activeLease {
                nextMsg = "Lease held by \(lease.owner.rawValue) (pid \(lease.pid))"
            } else {
                nextMsg = "Idle (0 GB MLX RAM)"
            }
            if nextMsg != statusMessage {
                statusMessage = nextMsg
            }
        }
    }

    func updateSlopLint(throttled: Bool = false) {
        if throttled {
            let now = Date()
            if now.timeIntervalSince(lastLiveLintAt) < 0.35 {
                return
            }
            lastLiveLintAt = now
        } else {
            lastLiveLintAt = Date()
        }
        slopReport = activeLinter.analyze(scriptText, durationSec: durationSec, voiceSpeed: cachedVoiceSpeed)
    }

    func loadProject() {
        let dir = paths.projectDirectory(id: projectID)
        let bibleURL = dir.appendingPathComponent("style_bible.txt")
        if let bible = try? String(contentsOf: bibleURL, encoding: .utf8), !bible.isEmpty {
            styleBible = bible
        }
        let scriptURL = dir.appendingPathComponent("script.txt")
        if let text = try? String(contentsOf: scriptURL, encoding: .utf8) {
            scriptText = text
            updateSlopLint()
        }
        if let list = try? AtomicIO.readJSON(Shotlist.self, from: paths.shotlistFile(projectID: projectID)) {
            shotlist = list
            title = list.title
            if let sp = list.stylePreset { stylePreset = sp }
            validationErrors = validator.validate(list)
            if selectedShotID == nil { selectedShotID = list.shots.first?.shotID }
        } else {
            shotlist = nil
            validationErrors = []
        }
        pendingFeedback = try? AtomicIO.readJSON(RenderFeedback.self, from: paths.feedbackFile(projectID: projectID))
    }

    func saveStyleBible() {
        let dir = paths.projectDirectory(id: sanitizedProjectID)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try styleBible.write(to: dir.appendingPathComponent("style_bible.txt"), atomically: true, encoding: .utf8)
            appendLog("Saved style_bible.txt for '\(sanitizedProjectID)'.")
        } catch {
            appendLog("Failed to save style bible: \(error.localizedDescription)")
        }
    }

    func pickFile(title: String, assign: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            assign(url.path)
        }
    }

    func refreshCachedModels() {
        let scan = ModelCacheInspector.scan(modelsDirectory: paths.modelsDirectory)
        cachedModels = scan.completedModels
        incompleteDownloads = scan.incompleteDownloads
    }

    func incompleteDownload(for localOrRepoID: String) -> IncompleteModelDownload? {
        let target = StudioModelCatalog.downloadRepoID(for: localOrRepoID).lowercased()
        return incompleteDownloads.first { $0.repoID.lowercased() == target }
    }

    func deleteCachedModel(_ localOrRepoID: String) {
        let repo = StudioModelCatalog.downloadRepoID(for: localOrRepoID)
        if isDownloadingModel && downloadingModelID?.lowercased() == repo.lowercased() {
            return
        }
        do {
            try ModelCacheInspector.deleteModel(repoID: repo, modelsDirectory: paths.modelsDirectory)
        } catch {
            // Only use the status card when no other download is currently showing in it.
            if !isDownloadingModel {
                let inUse = (error as? ModelDeleteError) == .downloadInProgress
                downloadStatus = ModelDownloadStatus(
                    repoID: repo,
                    phase: .failed,
                    errorCode: "delete_failed",
                    message: inUse
                        ? "This model is downloading in another Studio window. Pause it there before removing it."
                        : "Could not remove \(repo)."
                )
            }
            refreshCachedModels()
            return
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

    private func locateHelperScript(_ name: String) -> URL? {
        let fm = FileManager.default
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)"),
            StudioInstall.location("StudioHub.app").appendingPathComponent("Contents/Helpers/\(name)"),
            paths.scriptsDirectory.appendingPathComponent(name)
        ]
        return candidates.first { fm.isReadableFile(atPath: $0.path) }
    }

    private func resolveDownloadCommand(repoID: String) -> (executable: URL, arguments: [String])? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        if let helper = locateHelperScript("hf_download.py") {
            let pyCandidates: [URL] = [
                paths.venvsDirectory.appendingPathComponent("bench/bin/python"),
                paths.venvsDirectory.appendingPathComponent("mflux/bin/python")
            ]
            if let py = pyCandidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) {
                return (py, ["-u", helper.path, repoID])
            }
            let uvCandidates: [URL] = [
                paths.binDirectory.appendingPathComponent("uv"),
                home.appendingPathComponent(".local/bin/uv"),
                home.appendingPathComponent(".cargo/bin/uv"),
                URL(fileURLWithPath: "/opt/homebrew/bin/uv"),
                URL(fileURLWithPath: "/usr/local/bin/uv")
            ]
            if let uvBin = uvCandidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) {
                return (uvBin, ["run", "--quiet", "--with", "huggingface_hub", helper.path, repoID])
            }
        }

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
            return (cli, ["download", repoID] + excludeArgs)
        }
        let uvCandidates: [URL] = [
            paths.binDirectory.appendingPathComponent("uv"),
            home.appendingPathComponent(".local/bin/uv"),
            home.appendingPathComponent(".cargo/bin/uv"),
            URL(fileURLWithPath: "/opt/homebrew/bin/uv"),
            URL(fileURLWithPath: "/usr/local/bin/uv")
        ]
        if let uvBin = uvCandidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) {
            return (uvBin, ["tool", "run", "--from", "huggingface_hub", "hf", "download", repoID] + excludeArgs)
        }
        return nil
    }

    func downloadModel(_ repoID: String) {
        let raw = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !isDownloadingModel else { return }
        let trimmed = StudioModelCatalog.downloadRepoID(for: raw)
        guard let cmd = resolveDownloadCommand(repoID: trimmed) else {
            downloadStatus = ModelDownloadStatus(
                repoID: trimmed,
                phase: .failed,
                errorCode: "missing_runtime",
                message: "Downloader runtime isn't installed yet. Open Studio Hub → Apps and click Install Runtime."
            )
            return
        }

        try? FileManager.default.createDirectory(
            at: paths.modelsDirectory.appendingPathComponent("hf", isDirectory: true),
            withIntermediateDirectories: true
        )

        let existingPartial = incompleteDownload(for: trimmed)
        let runID = UUID()
        activeDownloadRunID = runID
        isDownloadingModel = true
        downloadingModelID = trimmed
        downloadLineBuffer = ""
        downloadRawOutputTail = ""
        downloadCancelledByUser = false
        receivedDownloadEvent = false
        downloadStatus = ModelDownloadStatus(
            repoID: trimmed,
            phase: .preparing,
            percent: existingPartial?.percent ?? 0,
            downloadedBytes: existingPartial?.downloadedBytes ?? 0,
            totalBytes: existingPartial?.totalBytes ?? 0,
            isResuming: existingPartial != nil,
            message: existingPartial != nil ? "Resuming download…" : "Checking model files…"
        )

        let proc = Process()
        proc.executableURL = cmd.executable
        proc.arguments = cmd.arguments
        let home = FileManager.default.homeDirectoryForCurrentUser
        var env = ProcessInfo.processInfo.environment
        env["HF_HOME"] = paths.modelsDirectory.appendingPathComponent("hf").path
        env["HF_HUB_DISABLE_UPDATE_CHECK"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        env["PATH"] = "\(paths.binDirectory.path):\(home.appendingPathComponent(".local/bin").path):\(home.appendingPathComponent(".cargo/bin").path):/opt/homebrew/bin:/usr/local/bin:\(env["PATH"] ?? "/usr/bin:/bin")"
        for (k, v) in StudioKeychain.environmentOverrides() {
            env[k] = v
        }
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            let chunk = String(decoding: data, as: UTF8.self)
            if !chunk.isEmpty {
                Task { @MainActor in
                    guard let self, self.activeDownloadRunID == runID else { return }
                    self.consumeDownloadChunk(chunk)
                }
            }
        }
        proc.terminationHandler = { [weak self] p in
            let code = p.terminationStatus
            pipe.fileHandleForReading.readabilityHandler = nil
            let tail = pipe.fileHandleForReading.readDataToEndOfFile()
            let tailStr = tail.isEmpty ? "" : String(decoding: tail, as: UTF8.self)
            Task { @MainActor in
                guard let self, self.activeDownloadRunID == runID else { return }
                if !tailStr.isEmpty { self.consumeDownloadChunk(tailStr) }
                self.flushDownloadLineBuffer()
                let wasCancelled = self.downloadCancelledByUser
                self.downloadProcess = nil
                self.isDownloadingModel = false
                self.downloadingModelID = nil
                self.refreshCachedModels()

                let verifiedCached = self.cachedModels.contains { $0.lowercased() == trimmed.lowercased() }
                let updatedPartial = self.incompleteDownload(for: trimmed)

                let settled = ModelDownloadStatus.settled(
                    last: self.downloadStatus,
                    repoID: trimmed,
                    exitCode: code,
                    wasCancelledByUser: wasCancelled,
                    isVerifiedCached: verifiedCached,
                    partial: updatedPartial,
                    receivedEvent: self.receivedDownloadEvent,
                    rawOutputTail: self.downloadRawOutputTail
                )
                self.downloadStatus = settled
                if settled.phase == .completed {
                    self.modelID = trimmed
                }
            }
        }
        do {
            try proc.run()
            downloadProcess = proc
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            isDownloadingModel = false
            downloadingModelID = nil
            downloadStatus = ModelDownloadStatus(
                repoID: trimmed,
                phase: .failed,
                message: "Could not start the downloader. Check Studio Hub → Apps."
            )
        }
    }

    func resumeDownload(_ repoID: String) {
        downloadModel(repoID)
    }

    func cancelDownload() {
        guard isDownloadingModel else { return }
        downloadCancelledByUser = true
        if var st = downloadStatus, st.phase.isActive {
            st.message = "Pausing download…"
            downloadStatus = st
        }
        guard let proc = downloadProcess else {
            isDownloadingModel = false
            downloadingModelID = nil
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

    func generate() {
        guard !isRunning else { return }
        refreshLease()
        if isBlockedByVideoWorker {
            appendLog("Blocked: video-worker holds gpu.lease.json. Wait or stop Render.app first.")
            return
        }
        saveStyleBible()
        var args = [
            "generate",
            "--project", sanitizedProjectID,
            "--title", title,
            "--topic", topic,
            "--style", stylePreset,
            "--duration", String(format: "%.1f", durationSec),
            "--backend", backend,
            "--model", modelID,
            "--memory-cap", String(ramCapGB),
            "--style-bible", paths.projectDirectory(id: sanitizedProjectID).appendingPathComponent("style_bible.txt").path
        ]
        if backend == "cloud", !cloudProvider.trimmingCharacters(in: .whitespaces).isEmpty {
            args.append(contentsOf: ["--provider", cloudProvider.trimmingCharacters(in: .whitespaces)])
        }
        if backend == "server", !serverURL.trimmingCharacters(in: .whitespaces).isEmpty {
            args.append(contentsOf: ["--server-url", serverURL.trimmingCharacters(in: .whitespaces)])
        }
        if !writerLoRAPath.trimmingCharacters(in: .whitespaces).isEmpty {
            args.append(contentsOf: ["--writer-lora", writerLoRAPath.trimmingCharacters(in: .whitespaces)])
        }
        if !directorLoRAPath.trimmingCharacters(in: .whitespaces).isEmpty {
            args.append(contentsOf: ["--director-lora", directorLoRAPath.trimmingCharacters(in: .whitespaces)])
        }
        if !antislopProfilePath.trimmingCharacters(in: .whitespaces).isEmpty {
            args.append(contentsOf: ["--antislop-profile", antislopProfilePath.trimmingCharacters(in: .whitespaces)])
        }
        let shared = StudioSettings.load(from: paths.settingsFile)
        if !shared.runtime.dry { args.append("--no-dry") }
        if !shared.runtime.antislop { args.append("--no-antislop") }
        if !shared.runtime.promptCache { args.append("--no-prompt-cache") }
        if !shared.runtime.kv8 { args.append("--no-kv8") }
        if !shared.runtime.xgrammar { args.append("--no-xgrammar") }
        args.append(contentsOf: ["--voice-speed", String(format: "%.2f", shared.audio.effectiveSpeed)])
        if shared.audio.isElevenLabsEnabled { args.append("--voice-enabled") }
        if shared.audio.effectiveVideoModelAudio { args.append("--video-audio") }
        runWorker(arguments: args)
    }

    func reviseFromFeedback() {
        guard !isRunning, pendingFeedback != nil else { return }
        refreshLease()
        if isBlockedByVideoWorker {
            appendLog("Blocked: video-worker holds gpu.lease.json.")
            return
        }
        let shared = StudioSettings.load(from: paths.settingsFile)
        var args = [
            "revise",
            "--project", sanitizedProjectID,
            "--backend", backend,
            "--model", modelID,
            "--memory-cap", String(ramCapGB),
            "--voice-speed", String(format: "%.2f", shared.audio.effectiveSpeed)
        ]
        if backend == "cloud", !cloudProvider.trimmingCharacters(in: .whitespaces).isEmpty {
            args.append(contentsOf: ["--provider", cloudProvider.trimmingCharacters(in: .whitespaces)])
        }
        if backend == "server", !serverURL.trimmingCharacters(in: .whitespaces).isEmpty {
            args.append(contentsOf: ["--server-url", serverURL.trimmingCharacters(in: .whitespaces)])
        }
        if !directorLoRAPath.trimmingCharacters(in: .whitespaces).isEmpty {
            args.append(contentsOf: ["--director-lora", directorLoRAPath.trimmingCharacters(in: .whitespaces)])
        }
        if !shared.runtime.kv8 { args.append("--no-kv8") }
        if !shared.runtime.xgrammar { args.append("--no-xgrammar") }
        if shared.audio.effectiveVideoModelAudio { args.append("--video-audio") }
        runWorker(arguments: args)
    }

    func stopWorker() {
        guard let proc = workerProcess, proc.isRunning else { return }
        appendLog("Stopping shakespeare-worker (pid \(proc.processIdentifier))...")
        proc.terminate()
    }

    func sendToRender() {
        guard let shotlist else { return }
        do {
            try saveEdits(shotlist)
            if let proc = workerProcess, proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
            try? leaseManager.release(owner: .shakespeareWorker)
            refreshLease()
            WakeSignal.post(target: .render, projectID: sanitizedProjectID)
            if let url = WakeSignal.url(for: .render, projectID: sanitizedProjectID),
               NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
                NSWorkspace.shared.open(url)
            } else {
                let appURL = StudioInstall.location("Render.app")
                if FileManager.default.fileExists(atPath: appURL.path) {
                    NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
                }
            }
            appendLog("Handed off '\(sanitizedProjectID)' to Render.app.")
        } catch {
            appendLog("Handoff error: \(error.localizedDescription)")
        }
    }

    private func saveEdits(_ list: Shotlist) throws {
        let dir = paths.projectDirectory(id: sanitizedProjectID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try scriptText.write(to: dir.appendingPathComponent("script.txt"), atomically: true, encoding: .utf8)
        try styleBible.write(to: dir.appendingPathComponent("style_bible.txt"), atomically: true, encoding: .utf8)
        try AtomicIO.writeJSON(list, to: paths.shotlistFile(projectID: sanitizedProjectID))
    }

    private var sanitizedProjectID: String {
        let lower = projectID.lowercased().map { ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" }
        let s = String(lower).trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
        return s.isEmpty ? "demo_project" : s
    }

    private func locateWorker() -> URL? {
        let fm = FileManager.default
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/shakespeare-worker"),
            StudioInstall.location("StudioHub.app").appendingPathComponent("Contents/Helpers/shakespeare-worker"),
            paths.binDirectory.appendingPathComponent("shakespeare-worker"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/shakespeare-worker")
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    private func runWorker(arguments: [String]) {
        guard let bin = locateWorker() else {
            appendLog("ERROR: shakespeare-worker binary not found inside Contents/Helpers, StudioHub.app, or ~/.local/bin.")
            return
        }
        projectID = sanitizedProjectID
        isRunning = true
        statusMessage = "Running shakespeare-worker (\(backend))..."
        logs = "[\(backend)] \(bin.lastPathComponent) \(arguments.joined(separator: " "))\n"
        liveStreamParser = StudioLiveStreamParser()
        liveState.resetForNewRun(app: .shakespeare)
        liveState.stageTitle = "Starting shakespeare-worker (\(backend))…"

        let proc = Process()
        proc.executableURL = bin
        proc.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let localBin = home.appendingPathComponent(".local/bin").path
        let cargoBin = home.appendingPathComponent(".cargo/bin").path
        env["HF_HOME"] = paths.modelsDirectory.appendingPathComponent("hf").path
        env["MLX_LM_CACHE_LIMIT"] = "0"
        env["PYTHONUNBUFFERED"] = "1"
        env["STUDIO_LIVE_EVENTS"] = "1"
        env["PATH"] = "\(paths.binDirectory.path):\(localBin):\(cargoBin):/opt/homebrew/bin:/usr/local/bin:\(env["PATH"] ?? "/usr/bin:/bin")"
        for (k, v) in StudioKeychain.environmentOverrides() {
            env[k] = v
        }
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            let chunk = String(decoding: data, as: UTF8.self)
            if !chunk.isEmpty {
                Task { @MainActor in
                    self?.consumeWorkerChunk(chunk)
                }
            }
        }

        proc.terminationHandler = { [weak self] p in
            let code = p.terminationStatus
            pipe.fileHandleForReading.readabilityHandler = nil
            let tail = pipe.fileHandleForReading.readDataToEndOfFile()
            let tailStr = tail.isEmpty ? "" : String(decoding: tail, as: UTF8.self)
            Task { @MainActor in
                if !tailStr.isEmpty { self?.consumeWorkerChunk(tailStr) }
                self?.flushWorkerStream()
                self?.workerProcess = nil
                self?.isRunning = false
                self?.liveState.markFinished(succeeded: code == 0)
                self?.appendLog("Worker exited with code \(code) (Metal RAM reclaimed).")
                self?.refreshLease()
                self?.loadProject()
            }
        }

        do {
            try proc.run()
            workerProcess = proc
            refreshLease()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            isRunning = false
            liveState.markFinished(succeeded: false)
            appendLog("Launch failed: \(error.localizedDescription)")
        }
    }

    private func consumeWorkerChunk(_ chunk: String) {
        let parsed = liveStreamParser.ingest(chunk)
        if !parsed.logText.isEmpty {
            appendLog(parsed.logText, newline: false)
        }
        for ev in parsed.events {
            applyLiveEvent(ev)
        }
    }

    private func flushWorkerStream() {
        let parsed = liveStreamParser.flush()
        if !parsed.logText.isEmpty {
            appendLog(parsed.logText, newline: false)
        }
        for ev in parsed.events {
            applyLiveEvent(ev)
        }
    }

    private func applyLiveEvent(_ event: StudioLiveEvent) {
        liveState.apply(event)
        if event.kind == .stage, !liveState.stageTitle.isEmpty {
            statusMessage = liveState.stageTitle
        }
        if (event.kind == .textReset || event.kind == .textDelta || event.kind == .textSnapshot),
           event.channel == .script {
            scriptText = liveState.scriptText
            if event.kind == .textSnapshot {
                updateSlopLint(throttled: false)
            }
        }
    }

    private func appendLog(_ text: String, newline: Bool = true) {
        logs += newline ? "\(text)\n" : text
    }
}
