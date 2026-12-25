import Foundation
import ShakespeareCore
import StudioContract
#if canImport(Darwin)
import Darwin
#endif

/// Collects failed writing tries and fallbacks as they happen (the agent reports them from
/// whichever task is running), so the worker can save its report even when a run ends early.
final class WriterDiagnosticsCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var attemptList: [WriterAttemptReport] = []
    private var fallbackList: [WriterFallback] = []

    func add(_ attempt: WriterAttemptReport) {
        lock.withLock { attemptList.append(attempt) }
    }

    func add(_ fallback: WriterFallback) {
        lock.withLock { fallbackList.append(fallback) }
    }

    var attempts: [WriterAttemptReport] { lock.withLock { attemptList } }
    var fallbacks: [WriterFallback] { lock.withLock { fallbackList } }
}

@main
struct ShakespeareWorkerCLI {
    static func main() async {
        #if canImport(Darwin)
        setbuf(stdout, nil)
        #endif
        let args = CommandLine.arguments
        func arg(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }

        guard args.count >= 2 else {
            printUsage()
            exit(2)
        }

        let command = args[1]
        let requestedBackend = (arg("--backend") ?? "mock").lowercased()
        let projectsRoot = arg("--projects-root").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? StudioPaths.defaultProjectsRoot
        let appSupportRoot = arg("--app-support").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? StudioPaths.defaultAppSupportRoot
        let paths = StudioPaths(appSupportRoot: appSupportRoot, projectsRoot: projectsRoot)
        let savedSettings = StudioSettings.load(from: paths.settingsFile)
        let effectiveBackend: String
        if requestedBackend == "auto" {
            switch savedSettings.stages.script.mode {
            case .local: effectiveBackend = "mlx"
            case .cloud: effectiveBackend = "cloud"
            case .server: effectiveBackend = "server"
            }
        } else {
            effectiveBackend = (requestedBackend == "local") ? "mlx" : requestedBackend
        }

        let cloudProvider = (arg("--provider") ?? savedSettings.stages.script.cloudProvider ?? "openrouter").lowercased()
        let serverURL = arg("--server-url") ?? savedSettings.stages.script.serverURL ?? "http://localhost:11434/v1"
        let modelID: String
        if let explicit = arg("--model"), !explicit.isEmpty {
            modelID = explicit
        } else {
            switch effectiveBackend {
            case "cloud": modelID = savedSettings.stages.script.cloudModel ?? "qwen/qwen3.5-plus"
            case "server": modelID = savedSettings.stages.script.serverModel ?? "qwen4:35b"
            default: modelID = savedSettings.stages.script.localModel
            }
        }
        let memoryCapGB = min(44.0, max(4.0, Double(arg("--memory-cap") ?? "") ?? Double(savedSettings.ramCapGB)))
        let isLocalServer = (effectiveBackend == "server") && OpenAICompatibleLLMBackend.isLocalServerURL(serverURL)
        let needsGPULease = (effectiveBackend == "mlx" || effectiveBackend == "mock" || isLocalServer)
        let leaseManager = LeaseManager(leaseURL: paths.leaseFile)
        let writerLoRA = arg("--writer-lora")
        let directorLoRA = arg("--director-lora")
        let antislopProfile = arg("--antislop-profile")
        let styleBiblePath = arg("--style-bible")
        let scultaPath = arg("--sculta")
        let notify = args.contains("--notify")

        var runtime = savedSettings.runtime
        if args.contains("--no-dry") { runtime.dry = false }
        if args.contains("--no-antislop") { runtime.antislop = false }
        if args.contains("--no-prompt-cache") { runtime.promptCache = false }
        if args.contains("--no-kv8") { runtime.kv8 = false }
        if args.contains("--no-xgrammar") { runtime.xgrammar = false }

        let voiceSpeed = min(1.2, max(0.7, Double(arg("--voice-speed") ?? "") ?? savedSettings.audio.speed))
        let voiceEnabled = args.contains("--voice-enabled") || savedSettings.audio.isElevenLabsEnabled
        let videoAudioMuted = args.contains("--video-audio") ? false : !savedSettings.audio.effectiveVideoModelAudio

        var mlxBackendRef: MLXLMSubprocessBackend?
        var localServerBackendRef: OpenAICompatibleLLMBackend?
        let backend: LLMBackend
        switch effectiveBackend {
        case "mlx":
            let mlx = MLXLMSubprocessBackend(
                modelID: modelID,
                pythonURL: appSupportRoot.appendingPathComponent("venvs/bench/bin/python"),
                hfHomeURL: paths.modelsDirectory.appendingPathComponent("hf"),
                appSupportRoot: appSupportRoot,
                antislopProfilePath: antislopProfile,
                memoryCapGB: memoryCapGB
            )
            mlxBackendRef = mlx
            backend = mlx
            // Which library versions the writer runs on, as the installer recorded them.
            print(StudioLibrarySets.logLine([(label: "writer", name: "bench")], paths: paths))
            fflush(stdout)
        case "cloud":
            backend = OpenAICompatibleLLMBackend(provider: cloudProvider, modelID: modelID)
        case "server":
            let srv = OpenAICompatibleLLMBackend(provider: "server", modelID: modelID, baseURL: serverURL)
            if isLocalServer { localServerBackendRef = srv }
            backend = srv
        default:
            backend = MockLLMBackend(injectSlopOnFirstDraft: true)
        }
        defer { mlxBackendRef?.shutdown() }

        let sculta = try? ScultaRunner.locate(explicitPath: scultaPath)
        // Do NOT pass raw `sculta.gbnf` as top-level Shotlist JSON grammar (it blocks `{` at token 0);
        // ScriptAgent enforces StudioJSONSchemas.shotlistV1 / shotV1 via xgrammar compile_json_schema
        // whenever `runtime.xgrammar` is enabled, and `sculta --strict` validates `sculta_code`.
        let linter = antislopProfile.map { SlopLinter.load(profileURL: URL(fileURLWithPath: $0)) } ?? SlopLinter()
        let validator = ShotlistValidator(voiceSpeed: voiceSpeed, videoAudioMuted: videoAudioMuted)
        // Failed tries and fallbacks are collected as they happen, so the report can be saved
        // even when the run ends early.
        let diagnostics = WriterDiagnosticsCollector()
        let agent = ScriptAgent(
            backend: backend,
            linter: linter,
            validator: validator,
            sculta: sculta,
            onFailedAttempt: { diagnostics.add($0) },
            onFallback: { diagnostics.add($0) }
        )
        let mlxForReport = mlxBackendRef

        let cleanupLocalLLM: @Sendable () async -> Void = { [mlxBackendRef, localServerBackendRef] in
            mlxBackendRef?.shutdown()
            if let srv = localServerBackendRef {
                await srv.unloadLocalServerModel()
            }
        }

        switch command {
        case "generate":
            guard let projectID = arg("--project"),
                  let title = arg("--title"),
                  let topic = arg("--topic") else {
                fputs("Missing --project, --title, or --topic\n", stderr)
                exit(2)
            }
            let rawDuration = Double(arg("--duration") ?? "10") ?? 10.0
            let duration = min(ScriptAgent.maxDurationSec, max(ScriptAgent.minDurationSec, rawDuration))
            let stylePreset = arg("--style") ?? "gritty_documentary_35mm"
            let loadedBible = styleBiblePath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let brief = ScriptBrief(
                projectID: projectID,
                title: title,
                topic: topic,
                stylePreset: stylePreset,
                styleBible: (loadedBible?.isEmpty == false) ? loadedBible! : ScriptBrief(projectID: projectID, title: title, topic: topic).styleBible,
                targetDurationSec: duration,
                voiceSpeed: voiceSpeed,
                voiceEnabled: voiceEnabled,
                videoAudioMuted: videoAudioMuted,
                runtime: runtime,
                stylesDirectoryPath: paths.stylesDirectory.path
            )
            let startedAt = Date()
            let reportURL = paths.writerReportFile(projectID: projectID)
            do {
                try await withManagedGPULease(
                    enabled: needsGPULease,
                    leaseManager: leaseManager,
                    projectID: projectID,
                    memoryCapGB: memoryCapGB,
                    stage: "generate",
                    effectiveBackend: effectiveBackend,
                    onBeforeRelease: cleanupLocalLLM
                ) {
                    let output = try await agent.run(
                        brief: brief,
                        grammar: nil,
                        writerLoRA: writerLoRA,
                        directorLoRA: directorLoRA,
                        log: { msg in
                            print(msg)
                            fflush(stdout)
                        },
                        onEvent: { ev in
                            StudioLiveEvent.emitIfEnabled(ev)
                        }
                    )
                    let projectDir = paths.projectDirectory(id: projectID)
                    try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
                    try AtomicIO.writeJSON(output.shotlist, to: paths.shotlistFile(projectID: projectID))
                    try output.script.write(to: projectDir.appendingPathComponent("script.txt"), atomically: true, encoding: .utf8)
                    try AtomicIO.writeJSON(output.slopReport, to: projectDir.appendingPathComponent("slop_report.json"))

                    // The report is saved on every run: what the model wrote, where the app stepped in,
                    // and the raw reply of every try that failed.
                    let report = WriterRunReport(
                        projectID: projectID,
                        status: output.fallbacks.isEmpty ? "ok" : "ok_with_fallbacks",
                        backend: backend.identifier,
                        model: modelID,
                        durationSec: duration,
                        usedShortPath: output.usedShortPath,
                        llmCalls: output.llmCalls,
                        wallSec: Date().timeIntervalSince(startedAt),
                        memoryCapGB: memoryCapGB,
                        runtime: runtime,
                        libraryVersions: mlxForReport?.libraryVersions() ?? [:],
                        shotCount: output.shotlist.shots.count,
                        fallbacks: output.fallbacks,
                        failedAttempts: output.failedAttempts
                    )
                    try? AtomicIO.writeJSON(report, to: reportURL)
                    print("[report] Writing report saved: \(output.failedAttempts.count) failed tr\(output.failedAttempts.count == 1 ? "y" : "ies"), app stepped in \(output.fallbacks.count) time(s) -> \(reportURL.path)")
                    print("WROTE \(paths.shotlistFile(projectID: projectID).path)")
                    fflush(stdout)
                }
                if notify {
                    WakeSignal.post(target: .render, projectID: projectID)
                }
            } catch {
                let failedTries = diagnostics.attempts
                let report = WriterRunReport(
                    projectID: projectID,
                    status: "failed",
                    error: error.localizedDescription,
                    backend: backend.identifier,
                    model: modelID,
                    durationSec: duration,
                    usedShortPath: duration <= agent.shortClipMaxSec,
                    llmCalls: failedTries.count,
                    wallSec: Date().timeIntervalSince(startedAt),
                    memoryCapGB: memoryCapGB,
                    runtime: runtime,
                    libraryVersions: mlxForReport?.libraryVersions() ?? [:],
                    shotCount: 0,
                    fallbacks: diagnostics.fallbacks,
                    failedAttempts: failedTries
                )
                if (try? AtomicIO.writeJSON(report, to: reportURL)) != nil {
                    print("[report] Writing report saved (run failed) -> \(reportURL.path)")
                    fflush(stdout)
                }
                StudioLiveEvent.emitIfEnabled(.issue(
                    app: .shakespeare,
                    severity: .error,
                    category: "worker",
                    title: "Script generation failed",
                    detail: error.localizedDescription
                ))
                StudioLiveEvent.emitIfEnabled(.stage(
                    app: .shakespeare,
                    stage: "error",
                    title: "Script Generation Failed",
                    detail: error.localizedDescription
                ))
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                exit(1)
            }

        case "revise":
            guard let projectID = arg("--project") else {
                fputs("Missing --project\n", stderr)
                exit(2)
            }
            do {
                try await withManagedGPULease(
                    enabled: needsGPULease,
                    leaseManager: leaseManager,
                    projectID: projectID,
                    memoryCapGB: memoryCapGB,
                    stage: "revise",
                    effectiveBackend: effectiveBackend,
                    onBeforeRelease: cleanupLocalLLM
                ) {
                    let shotlistURL = paths.shotlistFile(projectID: projectID)
                    let feedbackURL = paths.feedbackFile(projectID: projectID)
                    let shotlist = try AtomicIO.readJSON(Shotlist.self, from: shotlistURL)
                    let feedback = try AtomicIO.readJSON(RenderFeedback.self, from: feedbackURL)
                    print("Revising shot \(feedback.shotID) (\(feedback.reason.rawValue))...")
                    fflush(stdout)

                    let revised = try await agent.reviseShot(
                        shotlist: shotlist,
                        feedback: feedback,
                        grammar: nil,
                        directorLoRA: directorLoRA,
                        voiceSpeed: voiceSpeed,
                        videoAudioMuted: videoAudioMuted,
                        runtime: runtime,
                        onEvent: { ev in
                            StudioLiveEvent.emitIfEnabled(ev)
                        }
                    )
                    try AtomicIO.writeJSON(revised, to: shotlistURL)
                    try? FileManager.default.removeItem(at: feedbackURL)
                    print("REVISED \(feedback.shotID) -> \(shotlistURL.path)")
                    fflush(stdout)
                }
                if notify {
                    WakeSignal.post(target: .render, projectID: projectID)
                }
            } catch {
                StudioLiveEvent.emitIfEnabled(.issue(
                    app: .shakespeare,
                    severity: .error,
                    category: "worker",
                    title: "Shot revision failed",
                    detail: error.localizedDescription
                ))
                StudioLiveEvent.emitIfEnabled(.stage(
                    app: .shakespeare,
                    stage: "error",
                    title: "Shot Revision Failed",
                    detail: error.localizedDescription
                ))
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                exit(1)
            }

        case "revise-all":
            guard let projectID = arg("--project") else {
                fputs("Missing --project\n", stderr)
                exit(2)
            }
            do {
                let (shouldNotify, failedAll): (Bool, Bool) = try await withManagedGPULease(
                    enabled: needsGPULease,
                    leaseManager: leaseManager,
                    projectID: projectID,
                    memoryCapGB: memoryCapGB,
                    stage: "revise-all",
                    effectiveBackend: effectiveBackend,
                    onBeforeRelease: cleanupLocalLLM
                ) {
                    let shotlistURL = paths.shotlistFile(projectID: projectID)
                    let reviewURL = paths.reviewReportFile(projectID: projectID)
                    let feedbackURL = paths.feedbackFile(projectID: projectID)
                    let shotlist = try AtomicIO.readJSON(Shotlist.self, from: shotlistURL)

                    var feedbacks: [RenderFeedback] = []
                    if FileManager.default.fileExists(atPath: reviewURL.path),
                       let review = try? AtomicIO.readJSON(ReviewReport.self, from: reviewURL) {
                        feedbacks = review.failedShots.map { $0.toFeedback(projectID: projectID) }
                    } else if FileManager.default.fileExists(atPath: feedbackURL.path),
                              let fb = try? AtomicIO.readJSON(RenderFeedback.self, from: feedbackURL) {
                        feedbacks = [fb]
                    }

                    guard !feedbacks.isEmpty else {
                        print("REVISED_ALL 0 shots (no failing shots found)")
                        fflush(stdout)
                        return (false, false)
                    }

                    let result = try await agent.reviseShots(
                        shotlist: shotlist,
                        feedbacks: feedbacks,
                        grammar: nil,
                        directorLoRA: directorLoRA,
                        voiceSpeed: voiceSpeed,
                        videoAudioMuted: videoAudioMuted,
                        runtime: runtime,
                        log: { msg in
                            print(msg)
                            fflush(stdout)
                        },
                        onEvent: { ev in
                            StudioLiveEvent.emitIfEnabled(ev)
                        }
                    )
                    try AtomicIO.writeJSON(result.shotlist, to: shotlistURL)
                    if result.failedIDs.isEmpty {
                        try? FileManager.default.removeItem(at: feedbackURL)
                    }
                    print("REVISED_ALL \(result.revisedIDs.count) shots (failed=\(result.failedIDs.count)) -> \(shotlistURL.path)")
                    fflush(stdout)
                    return (!result.revisedIDs.isEmpty, result.revisedIDs.isEmpty && !result.failedIDs.isEmpty)
                }
                if notify && shouldNotify {
                    WakeSignal.post(target: .render, projectID: projectID)
                }
                if failedAll {
                    exit(1)
                }
            } catch {
                StudioLiveEvent.emitIfEnabled(.issue(
                    app: .shakespeare,
                    severity: .error,
                    category: "worker",
                    title: "Batch shot revision failed",
                    detail: error.localizedDescription
                ))
                StudioLiveEvent.emitIfEnabled(.stage(
                    app: .shakespeare,
                    stage: "error",
                    title: "Batch Revision Failed",
                    detail: error.localizedDescription
                ))
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                exit(1)
            }

        default:
            printUsage()
            exit(2)
        }
    }

    /// Acquires the GPU lease, runs a background 10s heartbeat loop (preventing 30s stale takeover),
    /// unloads local MLX/Ollama models BEFORE releasing the lease, and cleans up on both success and error.
    @MainActor
    private static func withManagedGPULease<T: Sendable>(
        enabled: Bool,
        leaseManager: LeaseManager,
        projectID: String,
        memoryCapGB: Double,
        stage: String,
        effectiveBackend: String,
        onBeforeRelease: @Sendable () async -> Void,
        body: @MainActor () async throws -> T
    ) async throws -> T {
        if enabled {
            _ = try leaseManager.acquire(owner: .shakespeareWorker, projectID: projectID, memoryCapGB: memoryCapGB, stage: stage)
        } else {
            print("[lease] Skipped GPU lease (backend=\(effectiveBackend), 0 GB local GPU)")
            fflush(stdout)
        }

        let heartbeatTask: Task<Void, Never>? = enabled ? Task.detached(priority: .utility) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { break }
                _ = try? leaseManager.heartbeat(owner: .shakespeareWorker)
            }
        } : nil

        do {
            let result = try await body()
            await onBeforeRelease()
            heartbeatTask?.cancel()
            if enabled { try? leaseManager.release(owner: .shakespeareWorker) }
            return result
        } catch {
            await onBeforeRelease()
            heartbeatTask?.cancel()
            if enabled { try? leaseManager.release(owner: .shakespeareWorker) }
            throw error
        }
    }

    static func printUsage() {
        fputs("""
        Usage:
          shakespeare-worker generate --project <id> --title <t> --topic <text> [--backend auto|mock|mlx|cloud|server] [--model <id>] [--provider <name>] [--server-url <url>] [--duration <sec>] [--voice-speed <0.7-1.2>] [--voice-enabled] [--video-audio] [--no-dry] [--no-antislop] [--no-prompt-cache] [--no-kv8] [--no-xgrammar] [--notify]
          shakespeare-worker revise --project <id> [--backend auto|mock|mlx|cloud|server] [--model <id>] [--provider <name>] [--server-url <url>] [--voice-speed <0.7-1.2>] [--no-kv8] [--no-xgrammar] [--notify]
          shakespeare-worker revise-all --project <id> [--backend auto|mock|mlx|cloud|server] [--model <id>] [--provider <name>] [--server-url <url>] [--voice-speed <0.7-1.2>] [--no-kv8] [--no-xgrammar] [--notify]
        """, stderr)
    }
}
