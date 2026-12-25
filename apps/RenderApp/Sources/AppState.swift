import AppKit
import Foundation
import StudioContract

@MainActor
final class AppState: ObservableObject {
    @Published var projectID: String = "runaway_ramp_demo"
    @Published var shotlist: Shotlist?
    @Published var report: RenderReport?
    @Published var latestReview: ReviewReport?
    @Published var selectedShotID: String?

    @Published var backend: String = "mock" // "mock" or "live"
    @Published var textureMode: StageMode = .local
    @Published var textureLocalModel: String = "flux1-depth-canny-8bit"
    @Published var textureCloudModel: String = "fal-ai/flux-control-lora-depth"
    @Published var videoMode: StageMode = .local
    @Published var videoCloudModel: String = "fal-ai/ltx-2.3/image-to-video/fast"
    /// Local motion choice: the slow zoom, or the id of a local video model once one is wired up.
    @Published var videoLocalModel: String = StudioModelCatalog.stillZoomVideoModelID
    @Published var useQlipMLX: Bool = true
    @Published var enableNAG: Bool = false
    @Published var enableBlockStreamer: Bool = false
    @Published var useSingleExpertLoRA: Bool = false
    @Published var enableUpscale2x: Bool = true
    @Published var audioSettings: AudioSettings = AudioSettings()

    @Published var feedbackReason: FeedbackReason = .outOfFrame
    @Published var feedbackDetails: String = ""

    @Published var activeLease: GPULease?
    @Published var isRunning: Bool = false
    @Published var logs: String = ""
    @Published var statusMessage: String = "Idle (0 GB MLX RAM)"
    @Published var liveState: StudioLiveState = StudioLiveState()
    @Published var autoFollowLiveShot: Bool = true

    @Published var appearance: StudioAppearance = .system
    @Published var glassTint: GlassTint = .balanced
    @Published var pauseArtDuringAI: Bool = true
    @Published var ramCapGB: Int = 30
    @Published var peekArt: Bool = false

    private let paths = StudioPaths()
    private let leaseManager = LeaseManager()
    private var workerProcess: Process?
    private var pollTimer: Timer?
    private var liveStreamParser = StudioLiveStreamParser()

    init() {
        applySharedSettings()
        refreshLease()
        loadProject()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshLease()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: WakeSignal.notificationName,
            object: StudioWakeTarget.render.rawValue,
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
    }

    func applySharedSettings() {
        let s = StudioSettings.load(from: paths.settingsFile)
        appearance = s.appearance
        glassTint = s.glassTint
        pauseArtDuringAI = s.pauseArtDuringAI
        ramCapGB = s.ramCapGB
        textureMode = (s.stages.texture.mode == .cloud) ? .cloud : .local
        if !s.stages.texture.localModel.isEmpty {
            textureLocalModel = s.stages.texture.localModel
        }
        if let tm = s.stages.texture.cloudModel, !tm.isEmpty {
            textureCloudModel = tm
        }
        videoMode = (s.stages.video.mode == .cloud) ? .cloud : .local
        if let vm = s.stages.video.cloudModel, !vm.isEmpty {
            videoCloudModel = vm
        }
        if !s.stages.video.localModel.isEmpty {
            videoLocalModel = s.stages.video.localModel
        }
        useQlipMLX = s.runtime.qlip
        enableNAG = s.runtime.nag
        enableBlockStreamer = s.runtime.blockStreamer
        useSingleExpertLoRA = s.runtime.singleExpertLoRA
        enableUpscale2x = s.runtime.upscale2x
        audioSettings = s.audio
    }

    func updateAppearance(_ next: StudioAppearance) {
        appearance = next
        var s = StudioSettings.load(from: paths.settingsFile)
        s.appearance = next
        try? s.save(to: paths.settingsFile, notify: true)
    }

    var isBlockedByShakespeare: Bool {
        if backend == "live" && textureMode == .cloud && videoMode == .cloud {
            return false
        }
        return activeLease?.owner == .shakespeareWorker
    }

    var selectedShot: Shot? {
        guard let shotlist else { return nil }
        if let selectedShotID, let m = shotlist.shots.first(where: { $0.shotID == selectedShotID }) { return m }
        return shotlist.shots.first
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

    func loadProject() {
        shotlist = try? AtomicIO.readJSON(Shotlist.self, from: paths.shotlistFile(projectID: projectID))
        report = try? AtomicIO.readJSON(RenderReport.self, from: paths.renderReportFile(projectID: projectID))
        latestReview = try? AtomicIO.readJSON(ReviewReport.self, from: paths.reviewReportFile(projectID: projectID))
        if selectedShotID == nil { selectedShotID = shotlist?.shots.first?.shotID }
    }

    func renderAll() {
        guard !isRunning, shotlist != nil else { return }
        refreshLease()
        if isBlockedByShakespeare {
            appendLog("Blocked: shakespeare-worker holds gpu.lease.json. Wait or stop it in Shakespeare.app first.")
            return
        }
        var args = [
            "render",
            "--project", projectID,
            "--backend", backend,
            "--engine", videoLocalModel,
            "--memory-cap", String(ramCapGB)
        ]
        if backend == "live" {
            args.append(contentsOf: [
                "--texture-mode", textureMode.rawValue,
                "--video-mode", videoMode.rawValue
            ])
            if textureMode == .local, !textureLocalModel.isEmpty {
                args.append(contentsOf: ["--local-texture-model", textureLocalModel])
            }
            if textureMode == .cloud, !textureCloudModel.isEmpty {
                args.append(contentsOf: ["--texture-model", textureCloudModel])
            }
            if videoMode == .cloud, !videoCloudModel.isEmpty {
                args.append(contentsOf: ["--video-model", videoCloudModel])
            }
            args.append(contentsOf: ["--audio-provider", audioSettings.provider.rawValue])
            if audioSettings.isElevenLabsEnabled {
                args.append(contentsOf: [
                    "--elevenlabs-voice", audioSettings.voiceID,
                    "--elevenlabs-model", audioSettings.modelID,
                    "--elevenlabs-format", audioSettings.outputFormat,
                    "--elevenlabs-speed", String(format: "%.2f", audioSettings.effectiveSpeed),
                    "--elevenlabs-stability", String(format: "%.2f", audioSettings.stability),
                    "--elevenlabs-similarity", String(format: "%.2f", audioSettings.similarityBoost),
                    "--elevenlabs-style", String(format: "%.2f", audioSettings.style)
                ])
                if !audioSettings.useSpeakerBoost { args.append("--no-speaker-boost") }
            } else if audioSettings.effectiveVideoModelAudio {
                args.append("--video-audio")
            }
        }
        let sharedSettings = StudioSettings.load(from: paths.settingsFile)
        if !useQlipMLX { args.append("--no-qlip") }
        if !enableNAG { args.append("--no-nag") }
        if enableBlockStreamer { args.append("--block-streamer") }
        if useSingleExpertLoRA { args.append("--single-expert-lora") }
        if !sharedSettings.runtime.evictTextEncoder { args.append("--no-evict-text-encoder") }
        if !enableUpscale2x { args.append("--no-upscale") }
        if !sharedSettings.review.autoReview {
            args.append("--no-review")
        } else {
            args.append(contentsOf: ["--min-score", String(sharedSettings.review.minScore)])
            if backend == "live" && sharedSettings.review.vlmReviewEnabled {
                args.append(contentsOf: [
                    "--vlm-review",
                    "--vlm-provider", sharedSettings.review.vlmProvider,
                    "--vlm-model", sharedSettings.review.vlmModel
                ])
            }
        }
        runWorker(arguments: args)
    }

    func stopWorker() {
        guard let proc = workerProcess, proc.isRunning else { return }
        appendLog("Stopping video-worker (pid \(proc.processIdentifier))...")
        proc.terminate()
    }

    func sendRevisionToShakespeare() {
        guard let shot = selectedShot else { return }
        let details = feedbackDetails.trimmingCharacters(in: .whitespacesAndNewlines)
        let fb = RenderFeedback(
            projectID: projectID,
            shotID: shot.shotID,
            reason: feedbackReason,
            details: details.isEmpty ? "Requested revision from Render.app." : details
        )
        do {
            try AtomicIO.writeJSON(fb, to: paths.feedbackFile(projectID: projectID))
            if let proc = workerProcess, proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
            try? leaseManager.release(owner: .videoWorker)
            refreshLease()
            WakeSignal.post(target: .shakespeare, projectID: projectID)
            if let url = WakeSignal.url(for: .shakespeare, projectID: projectID),
               NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
                NSWorkspace.shared.open(url)
            } else {
                let appURL = StudioInstall.location("Shakespeare.app")
                if FileManager.default.fileExists(atPath: appURL.path) {
                    NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
                }
            }
            feedbackDetails = ""
            appendLog("Sent feedback for \(shot.shotID) to Shakespeare.app.")
        } catch {
            appendLog("Failed to write feedback: \(error.localizedDescription)")
        }
    }

    func openFinalVideoInFinder() {
        let url = paths.projectDirectory(id: projectID).appendingPathComponent("renders/final.mp4")
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(paths.projectDirectory(id: projectID))
        }
    }

    func imageURL(for shotID: String, filename: String) -> URL {
        paths.projectDirectory(id: projectID)
            .appendingPathComponent("renders/\(shotID)/\(filename)")
    }

    func status(for shotID: String) -> ShotStatus? {
        report?.shots.first(where: { $0.shotID == shotID })?.status
    }

    private func locateWorker() -> URL? {
        let fm = FileManager.default
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/video-worker"),
            StudioInstall.location("StudioHub.app").appendingPathComponent("Contents/Helpers/video-worker"),
            paths.binDirectory.appendingPathComponent("video-worker"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/video-worker")
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    private func runWorker(arguments: [String]) {
        guard let bin = locateWorker() else {
            appendLog("ERROR: video-worker binary not found inside Contents/Helpers, StudioHub.app, or ~/.local/bin.")
            return
        }
        isRunning = true
        statusMessage = "Running video-worker (\(backend))..."
        logs = "[\(backend)] \(bin.lastPathComponent) \(arguments.joined(separator: " "))\n"
        liveStreamParser = StudioLiveStreamParser()
        liveState.resetForNewRun(app: .render)
        liveState.stageTitle = "Starting video-worker (\(backend))…"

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
        if event.kind == .shotUpdate,
           autoFollowLiveShot,
           let sid = event.shotID,
           !sid.isEmpty,
           (event.status == "running" || event.previewPath != nil) {
            selectedShotID = sid
        }
    }

    private func appendLog(_ text: String, newline: Bool = true) {
        logs += newline ? "\(text)\n" : text
    }
}
