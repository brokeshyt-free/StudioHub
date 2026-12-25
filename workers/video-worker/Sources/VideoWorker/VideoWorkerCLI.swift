import Foundation
import ShakespeareCore
import StudioContract
import VideoWorkerCore
#if canImport(Darwin)
import Darwin
#endif

private struct ShotBatchState {
    let shot: Shot
    let shotDir: URL
    let startTime: Date
    var cacheHash: String = ""
    var isCached: Bool = false
    var outputs: ShotOutputs = ShotOutputs()
    var depthURL: URL?
    var lineartURL: URL?
    var lastDepthURL: URL?
    var lastLineartURL: URL?
    var depthSeqDir: URL?
    var keyframeURL: URL?
    var keyframeLastURL: URL?
    var rawClipURL: URL?
    var finalClipURL: URL?
    var voicedClipURL: URL?
    var voiceDurationSec: Double?
    var visualDurationSec: Double?
    var status: ShotStatus? // nil while still eligible for subsequent stages
    var error: String?
    var failureReason: FeedbackReason?
    // The route each step really took for this shot (saved in diagnostics/render_routes.json).
    var sceneRoute: String = RenderRouteID.none
    var guideRoute: String = RenderRouteID.none
    var pictureRoute: String = RenderRouteID.none
    var motionRoute: String = RenderRouteID.none
    /// The Sculta code that was really built (the default scene when the shot's own did not build).
    var builtScultaCode: String?
    /// True when a step fell back while running. Such a shot is not cached, so the next render tries again.
    var fellBack: Bool = false
    /// True when the 2x upscale failed and the clip kept its own size.
    var notUpscaled: Bool = false
    /// True when the voiceover could not be made and the shot stayed without a voice.
    var voiceFellBack: Bool = false
}

/// Collects the fallbacks of one render and says each one as it happens: one log line and one
/// labelled entry in the live view.
private final class RenderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [RenderFallback] = []

    func add(_ fallback: RenderFallback, app: StudioLiveApp = .render) {
        lock.withLock { list.append(fallback) }
        print(fallback.logLine)
        fflush(stdout)
        StudioLiveEvent.emitIfEnabled(.issue(
            app: app,
            severity: .warning,
            category: "fallback",
            title: "Fallback: \(fallback.step.label)\(fallback.shotID.map { " (\($0))" } ?? "")",
            detail: fallback.detail,
            shotID: fallback.shotID
        ))
    }

    var fallbacks: [RenderFallback] { lock.withLock { list } }
}

@main
struct VideoWorkerCLI {
    static func main() async {
        #if canImport(Darwin)
        setbuf(stdout, nil)
        #endif
        let args = CommandLine.arguments
        func arg(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }

        guard args.count >= 2, args[1] == "render", let projectID = arg("--project") else {
            fputs("Usage: video-worker render --project <id> [--backend mock|live] [--texture-mode local|cloud|mock] [--local-texture-model <id>] [--texture-model <id>] [--video-mode local|cloud|mock] [--video-model <id>] [--engine still-zoom|ltx2.3|ltx2.3-q4] [--memory-cap <gb>] [--no-qlip] [--no-nag] [--no-upscale] [--no-evict-text-encoder] [--block-streamer] [--single-expert-lora] [--audio-provider off|elevenlabs] [--elevenlabs-voice <id>] [--elevenlabs-model <id>] [--elevenlabs-format <fmt>] [--elevenlabs-speed <0.7-1.2>] [--elevenlabs-stability <0-1>] [--elevenlabs-similarity <0-1>] [--elevenlabs-style <0-1>] [--no-speaker-boost] [--video-audio] [--shot <id>] [--force] [--no-review] [--review-round <n>] [--min-score <1-10>] [--vlm-review] [--vlm-provider <p>] [--vlm-model <m>] [--notify]\n", stderr)
            exit(2)
        }

        let projectsRoot = arg("--projects-root").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? StudioPaths.defaultProjectsRoot
        let appSupportRoot = arg("--app-support").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? StudioPaths.defaultAppSupportRoot
        let paths = StudioPaths(appSupportRoot: appSupportRoot, projectsRoot: projectsRoot)
        let savedSettings = StudioSettings.load(from: paths.settingsFile)

        let backendMode = (arg("--backend") ?? "mock").lowercased()
        let isGlobalMock = (backendMode == "mock")
        let defaultTexMode = isGlobalMock ? "mock" : savedSettings.stages.texture.mode.rawValue
        let defaultVidMode = isGlobalMock ? "mock" : savedSettings.stages.video.mode.rawValue
        let textureMode = (arg("--texture-mode") ?? defaultTexMode).lowercased()
        let videoMode = (arg("--video-mode") ?? defaultVidMode).lowercased()
        let isMock = (textureMode == "mock" && videoMode == "mock")

        let textureLocalModel = arg("--local-texture-model") ?? savedSettings.stages.texture.localModel
        let textureCloudModel = arg("--texture-model") ?? savedSettings.stages.texture.cloudModel ?? "fal-ai/flux-control-lora-depth"
        let videoCloudModel = arg("--video-model") ?? savedSettings.stages.video.cloudModel ?? "fal-ai/ltx-2.3/image-to-video/fast"

        // The local motion choice is either the zoom route ("still-zoom", no video AI) or a video model.
        let videoLocalModel = (arg("--engine") ?? savedSettings.stages.video.localModel)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Only part of the cache key now (kept so clips cached by earlier builds stay valid).
        let engine = VideoEngine(rawValue: videoLocalModel) ?? .ltx23
        let memoryCapGB = min(44.0, max(4.0, Double(arg("--memory-cap") ?? "") ?? Double(savedSettings.ramCapGB)))
        let needsGPULease = (textureMode == "local" || videoMode == "local" || isGlobalMock)
        let onlyShot = arg("--shot")
        let forceRender = args.contains("--force")
        let runReview = !args.contains("--no-review")
        let reviewRound = max(1, Int(arg("--review-round") ?? "1") ?? 1)
        let minScore = min(10, max(1, Int(arg("--min-score") ?? "") ?? savedSettings.review.minScore))
        let enableVLMReview = args.contains("--vlm-review")
        let vlmProvider = (arg("--vlm-provider") ?? savedSettings.review.vlmProvider).lowercased()
        let vlmModel = arg("--vlm-model") ?? savedSettings.review.vlmModel
        let notify = args.contains("--notify")
        let scultaPath = arg("--sculta")
        let hasFFmpeg = FFmpegRunner.locate(appSupportRoot: appSupportRoot) != nil
        let stageTotal = runReview ? "E" : "D"

        let savedAudio = savedSettings.audio
        let rawAudioProvider = arg("--audio-provider")?.lowercased() ?? (isGlobalMock ? "off" : savedAudio.provider.rawValue)
        let audioProvider = AudioProvider(rawValue: rawAudioProvider) ?? .off
        let audioSettings = AudioSettings(
            provider: audioProvider,
            videoModelAudio: args.contains("--video-audio") || (!isGlobalMock && savedAudio.videoModelAudio),
            voiceID: arg("--elevenlabs-voice") ?? savedAudio.voiceID,
            modelID: arg("--elevenlabs-model") ?? savedAudio.modelID,
            outputFormat: arg("--elevenlabs-format") ?? savedAudio.outputFormat,
            stability: Double(arg("--elevenlabs-stability") ?? "") ?? savedAudio.stability,
            similarityBoost: Double(arg("--elevenlabs-similarity") ?? "") ?? savedAudio.similarityBoost,
            style: Double(arg("--elevenlabs-style") ?? "") ?? savedAudio.style,
            speed: Double(arg("--elevenlabs-speed") ?? "") ?? savedAudio.speed,
            useSpeakerBoost: args.contains("--no-speaker-boost") ? false : savedAudio.useSpeakerBoost
        )
        let effectiveVideoAudio = audioSettings.effectiveVideoModelAudio
        if audioSettings.isElevenLabsEnabled {
            print("[audio] ElevenLabs enabled (voice=\(audioSettings.voiceID), model=\(audioSettings.modelID)) — native video-model audio disabled (no duplicate work)")
            fflush(stdout)
        } else if !effectiveVideoAudio {
            print("[audio] Native video-model audio disabled (silent video; 0 duplicate audio compute)")
            fflush(stdout)
        }

        let leaseManager = LeaseManager(leaseURL: paths.leaseFile)

        let useQlip = !args.contains("--no-qlip") && savedSettings.runtime.qlip
        let texOpts = TextureRenderOptions(useQlipMLX: useQlip)
        let vidOpts = VideoRenderOptions(
            useQlipMLX: useQlip,
            enableNAG: !args.contains("--no-nag") && savedSettings.runtime.nag,
            enableBlockStreamer: args.contains("--block-streamer") || savedSettings.runtime.blockStreamer,
            useSingleExpertLoRA: args.contains("--single-expert-lora") || savedSettings.runtime.singleExpertLoRA,
            evictTextEncoder: !args.contains("--no-evict-text-encoder") && savedSettings.runtime.evictTextEncoder,
            enableUpscale2x: !args.contains("--no-upscale") && savedSettings.runtime.upscale2x,
            generateAudio: effectiveVideoAudio
        )

        // What the render was asked to do. The preflight below turns it into one route per step.
        let request = RenderRequest(
            textureMode: textureMode,
            textureLocalModel: textureLocalModel,
            textureCloudModel: textureCloudModel,
            videoMode: videoMode,
            videoLocalModel: videoLocalModel,
            videoCloudModel: videoCloudModel,
            upscale2x: vidOpts.enableUpscale2x,
            voiceover: audioSettings.isElevenLabsEnabled,
            review: runReview,
            memoryCapGB: memoryCapGB
        )
        let recorder = RenderRecorder()
        var environment = RenderEnvironment()
        var plan = RenderPlan(routes: [])
        var shotRecords: [ShotRouteRecord] = []
        var routeReportSaved = false
        let routeReportURL = paths.renderRoutesFile(projectID: projectID)

        let startAll = Date()

        /// Saves diagnostics/render_routes.json: what was installed, the planned routes, the routes
        /// each shot really took and every fallback.
        func saveRouteReport(status: String, finalVideo: String?, error: String?) {
            let report = RenderRouteReport(
                projectID: projectID,
                request: request,
                environment: environment,
                planned: plan.routes,
                shots: shotRecords,
                fallbacks: recorder.fallbacks,
                status: status,
                finalVideo: finalVideo,
                error: error,
                wallSec: Date().timeIntervalSince(startAll)
            )
            if (try? AtomicIO.writeJSON(report, to: routeReportURL)) != nil {
                routeReportSaved = true
            }
        }

        do {
            if needsGPULease {
                _ = try leaseManager.acquire(owner: .videoWorker, projectID: projectID, memoryCapGB: memoryCapGB, stage: "init")
            } else {
                print("[lease] Skipped GPU lease (texture=\(textureMode), video=\(videoMode), 0 GB local GPU)")
                fflush(stdout)
            }
            let heartbeatTask: Task<Void, Never>? = needsGPULease ? Task.detached(priority: .utility) {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    guard !Task.isCancelled else { break }
                    _ = try? leaseManager.heartbeat(owner: .videoWorker)
                }
            } : nil
            defer {
                heartbeatTask?.cancel()
                if needsGPULease { try? leaseManager.release(owner: .videoWorker) }
            }

            let shotlist = try AtomicIO.readJSON(Shotlist.self, from: paths.shotlistFile(projectID: projectID))
            let projectDir = paths.projectDirectory(id: projectID)
            let rendersDir = projectDir.appendingPathComponent("renders", isDirectory: true)
            try FileManager.default.createDirectory(at: rendersDir, withIntermediateDirectories: true)

            let sculta = try? ScultaRunner.locate(explicitPath: scultaPath)
            let width = shotlist.resolution.width
            let height = shotlist.resolution.height
            let fps = shotlist.fps

            // Preflight: check what is really installed and say, in one line per step, which
            // route that step takes. A step whose tool is missing gets its fallback route here,
            // before any work starts.
            environment = RenderProbe.environment(
                request: request,
                sculta: sculta,
                appSupportRoot: appSupportRoot,
                modelsDirectory: paths.modelsDirectory
            )
            plan = RenderPlanner.plan(request: request, environment: environment)
            print("==> Checking what is installed")
            print("[installed] \(environment.toolSummary(for: request))")
            // Which library versions the local AI steps run on, as the installer recorded them.
            var librarySets: [(label: String, name: String)] = []
            if textureMode == "local" && environment.mfluxPython != nil { librarySets.append((label: "pictures", name: "mflux")) }
            if request.wantsLocalVideoAI && environment.videoPython != nil { librarySets.append((label: "video", name: "video")) }
            if !librarySets.isEmpty {
                print(StudioLibrarySets.logLine(librarySets, paths: paths))
            }
            for route in plan.routes {
                print(route.logLine)
            }
            fflush(stdout)
            StudioLiveEvent.emitIfEnabled(.stage(
                app: .render,
                stage: "preflight",
                title: plan.fallbackCount == 0 ? "Checked Tools · All Routes Ready" : "Checked Tools · \(plan.fallbackCount) Step\(plan.fallbackCount == 1 ? "" : "s") On A Fallback Route",
                detail: plan.routes.filter { $0.step == .picture || $0.step == .motion }.map { "\($0.step.label): \($0.route)" }.joined(separator: " · "),
                progress: 0.05
            ))
            for route in plan.routes where route.isFallback {
                StudioLiveEvent.emitIfEnabled(.issue(
                    app: .render,
                    severity: .warning,
                    category: "fallback",
                    title: "Fallback route: \(route.step.label)",
                    detail: route.detail
                ))
            }
            if let blocker = plan.blocker {
                throw NSError(domain: "VideoWorker", code: 21, userInfo: [NSLocalizedDescriptionKey: blocker])
            }
            let plannedPicture = plan.routeID(.picture)
            let plannedMotion = plan.routeID(.motion)
            let plannedGuide = plan.routeID(.guide)

            let allStyles = StudioStyleCatalog.loadAll(customDirectory: paths.stylesDirectory)
            func resolveStyle(for shot: Shot) -> StylePack? {
                guard let key = (shot.controlnet.stylePreset ?? shotlist.stylePreset)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                    !key.isEmpty else { return nil }
                let lower = key.lowercased()
                return allStyles.first(where: { $0.id.lowercased() == lower || $0.name.lowercased() == lower })
            }

            let hashEncoder = JSONEncoder()
            hashEncoder.outputFormatting = [.sortedKeys]
            // The planned picture and motion routes are part of the cache key, so a clip made on a
            // fallback route is not reused once the real tool is installed.
            let globalCacheSalt = [
                textureMode, textureLocalModel, textureCloudModel, videoMode, videoCloudModel,
                engine.rawValue, "\(width)x\(height)@\(fps)",
                "\(texOpts.useQlipMLX)", "\(vidOpts.useQlipMLX)", "\(vidOpts.enableNAG)",
                "\(vidOpts.enableBlockStreamer)", "\(vidOpts.useSingleExpertLoRA)",
                "\(vidOpts.enableUpscale2x)", "\(vidOpts.generateAudio)", "\(isMock)",
                videoLocalModel, plannedPicture, plannedMotion
            ].joined(separator: "|")

            func computeCacheHash(for shot: Shot, stylePack: StylePack?) -> String {
                // Exclude narration from visual clip hash so voiceover edits do not trigger video re-renders.
                var visualShot = shot
                visualShot.narration = ""
                let shotJSON = (try? String(data: hashEncoder.encode(visualShot), encoding: .utf8)) ?? shot.shotID
                let styleJSON = stylePack.flatMap { try? String(data: hashEncoder.encode($0), encoding: .utf8) } ?? ""
                return ClipQualityChecker.fnv1aHex(shotJSON + "\n" + styleJSON + "\n" + globalCacheSalt)
            }

            // Backends exist only for the routes the plan chose. A nil backend means that step
            // runs without one (plain 3D render for the picture, FFmpeg zoom for the motion).
            let mfluxBackend: MFluxTextureBackend? = (plannedPicture == RenderRouteID.mflux)
                ? MFluxTextureBackend(
                    venvBin: appSupportRoot.appendingPathComponent("venvs/mflux/bin"),
                    hfHome: paths.modelsDirectory.appendingPathComponent("hf"),
                    appSupportRoot: appSupportRoot,
                    width: width,
                    height: height,
                    memoryCapGB: memoryCapGB,
                    localModelID: textureLocalModel,
                    useOutlineTool: environment.outlineModelDownloaded
                )
                : nil
            let textureBackend: TextureBackend?
            switch plannedPicture {
            case RenderRouteID.cloud:
                textureBackend = FalTextureBackend(endpoint: textureCloudModel, width: width, height: height)
            case RenderRouteID.mock:
                textureBackend = MockTextureBackend(width: width, height: height)
            default:
                textureBackend = nil
            }

            // Set when a video AI model on this Mac makes the clips. It then animates every
            // shot from its picture, whatever motion mode the script gave the shot.
            let localVideoSpec = (plannedMotion == RenderRouteID.videoAI)
                ? StudioModelCatalog.localVideoSpec(for: videoLocalModel)
                : nil
            let localVideoAI = (localVideoSpec != nil)
            let videoBackend: VideoBackend?
            switch plannedMotion {
            case RenderRouteID.videoAI:
                videoBackend = localVideoSpec.map { spec in
                    LTXVideoBackend(
                        spec: spec,
                        venvBin: appSupportRoot.appendingPathComponent("venvs/video/bin"),
                        hfHome: paths.modelsDirectory.appendingPathComponent("hf"),
                        appSupportRoot: appSupportRoot,
                        width: width,
                        height: height,
                        fps: fps,
                        memoryCapGB: memoryCapGB
                    )
                }
            case RenderRouteID.cloud:
                videoBackend = FalVideoBackend(endpoint: videoCloudModel, width: width, height: height, fps: fps)
            case RenderRouteID.mock:
                videoBackend = MockVideoBackend(width: width, height: height, fps: fps)
            default:
                videoBackend = nil
            }
            let pictureLabel = mfluxBackend?.identifier ?? textureBackend?.identifier ?? plannedPicture
            let motionLabel = videoBackend?.identifier ?? plannedMotion

            let fm = FileManager.default
            var cachedCount = 0
            var states: [ShotBatchState] = shotlist.shots.map { shot in
                let shotDir = rendersDir.appendingPathComponent(shot.shotID, isDirectory: true)
                var st = ShotBatchState(
                    shot: shot,
                    shotDir: shotDir,
                    startTime: Date()
                )
                if let onlyShot, shot.shotID != onlyShot {
                    st.status = .skipped
                    return st
                }
                let stylePack = resolveStyle(for: shot)
                let hash = computeCacheHash(for: shot, stylePack: stylePack)
                st.cacheHash = hash
                if !forceRender {
                    let clipURL = shotDir.appendingPathComponent("clip.mp4")
                    let hashURL = shotDir.appendingPathComponent("shot_hash.txt")
                    if let savedHash = try? String(contentsOf: hashURL, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       savedHash == hash,
                       let attrs = try? fm.attributesOfItem(atPath: clipURL.path),
                       let sz = (attrs[.size] as? NSNumber)?.int64Value,
                       sz > 0 {
                        st.isCached = true
                        st.status = .ok
                        st.finalClipURL = clipURL
                        st.sceneRoute = RenderRouteID.cached
                        st.guideRoute = RenderRouteID.cached
                        st.pictureRoute = RenderRouteID.cached
                        st.motionRoute = RenderRouteID.cached
                        st.outputs.clip = "renders/\(shot.shotID)/clip.mp4"
                        if fm.fileExists(atPath: shotDir.appendingPathComponent("scene.glb").path) { st.outputs.mesh = "renders/\(shot.shotID)/scene.glb" }
                        if fm.fileExists(atPath: shotDir.appendingPathComponent("depth.png").path) { st.outputs.depth = "renders/\(shot.shotID)/depth.png" }
                        if fm.fileExists(atPath: shotDir.appendingPathComponent("lineart.png").path) { st.outputs.lineart = "renders/\(shot.shotID)/lineart.png" }
                        if fm.fileExists(atPath: shotDir.appendingPathComponent("normal.png").path) { st.outputs.normal = "renders/\(shot.shotID)/normal.png" }
                        if fm.fileExists(atPath: shotDir.appendingPathComponent("mask.png").path) { st.outputs.mask = "renders/\(shot.shotID)/mask.png" }
                        if fm.fileExists(atPath: shotDir.appendingPathComponent("keyframe_0001.png").path) { st.outputs.keyframe = "renders/\(shot.shotID)/keyframe_0001.png" }
                        if fm.fileExists(atPath: shotDir.appendingPathComponent("keyframe_last.png").path) { st.outputs.keyframeLast = "renders/\(shot.shotID)/keyframe_last.png" }
                        cachedCount += 1
                        print("    \(shot.shotID) cached (unchanged)")
                        fflush(stdout)
                        let cachedKF = shotDir.appendingPathComponent("keyframe_0001.png")
                        let cachedPrev = shotDir.appendingPathComponent("preview.png")
                        StudioLiveEvent.emitIfEnabled(.shotUpdate(
                            app: .render,
                            shotID: shot.shotID,
                            stage: "Cached",
                            status: "cached",
                            detail: "Unchanged (reused)",
                            previewPath: fm.fileExists(atPath: cachedKF.path) ? cachedKF.path : (fm.fileExists(atPath: cachedPrev.path) ? cachedPrev.path : nil),
                            previewKind: fm.fileExists(atPath: cachedKF.path) ? .keyframe : .sculta
                        ))
                    }
                }
                return st
            }
            if cachedCount > 0 {
                print("[cache] Reusing \(cachedCount)/\(states.filter { $0.status != .skipped }.count) unchanged shot(s)")
                fflush(stdout)
            }

            /// Makes the plain picture for a shot whose painted keyframe is not available, and
            /// records which picture was used. `reason` is nil when the route line already said why.
            func usePlainPicture(_ i: Int, reason: String?, toolOutput: String? = nil) {
                let shot = states[i].shot
                let keyframeURL = states[i].shotDir.appendingPathComponent("keyframe_0001.png")
                do {
                    let source = try PlainPicture.make(
                        sculta: sculta,
                        scultaCode: states[i].builtScultaCode,
                        depthURL: states[i].depthURL,
                        depthIsReal: states[i].guideRoute == RenderRouteID.graphicsChip,
                        width: width,
                        height: height,
                        shotDir: states[i].shotDir,
                        outputURL: keyframeURL
                    )
                    states[i].keyframeURL = keyframeURL
                    states[i].keyframeLastURL = nil
                    states[i].outputs.keyframe = "renders/\(shot.shotID)/keyframe_0001.png"
                    states[i].pictureRoute = RenderRouteID.plainRender
                    if let reason {
                        states[i].fellBack = true
                        recorder.add(RenderFallback(
                            step: .picture,
                            shotID: shot.shotID,
                            detail: "\(reason); \(PlainPicture.describe(source)) is used as the picture",
                            toolOutput: toolOutput
                        ))
                    } else {
                        print("    \(shot.shotID) picture: \(PlainPicture.describe(source))")
                        fflush(stdout)
                    }
                    StudioLiveEvent.emitIfEnabled(.shotUpdate(
                        app: .render,
                        shotID: shot.shotID,
                        stage: "Stage B · Plain 3D Render",
                        status: "running",
                        detail: "Using \(PlainPicture.describe(source))",
                        previewPath: keyframeURL.path,
                        previewKind: .keyframe
                    ))
                } catch {
                    states[i].status = .failed
                    states[i].error = "No picture could be made for this shot: \(error.localizedDescription)"
                    states[i].failureReason = .renderError
                    StudioLiveEvent.emitIfEnabled(.shotUpdate(
                        app: .render,
                        shotID: shot.shotID,
                        stage: "Stage B Failed",
                        status: "failed",
                        detail: states[i].error
                    ))
                    fputs("    FAIL B \(shot.shotID): \(error.localizedDescription)\n", stderr)
                }
            }

            /// Frames of a zoom clip: the shot's own length, so the finished video is as long as asked.
            func zoomFrameCount(for shot: Shot) -> Int {
                isMock ? 12 : max(12, Int((shot.durationSec * Double(fps)).rounded()))
            }

            // Stage-batched execution: run all Stage A -> all Stage B -> all Stage C -> all Stage D (-> E review)
            // so heavy diffusion/video models never thrash against each other shot-by-shot.
            let activeShotCount = max(1, states.filter { $0.status == nil }.count)
            print("==> [Stage A/\(stageTotal)] 3D scenes (Sculta) & guide images for active shots (cap=\(Int(memoryCapGB)) GB)")
            fflush(stdout)
            StudioLiveEvent.emitIfEnabled(.stage(
                app: .render,
                stage: "stage_a",
                title: "Stage A · 3D Geometry & Metal Passes",
                detail: "\(activeShotCount) shot\(activeShotCount == 1 ? "" : "s") · cap \(Int(memoryCapGB)) GB",
                progress: 0.12
            ))
            var stageADone = 0
            for i in states.indices where states[i].status == nil {
                let shot = states[i].shot
                let shotDir = states[i].shotDir
                StudioLiveEvent.emitIfEnabled(.shotUpdate(
                    app: .render,
                    shotID: shot.shotID,
                    stage: "Stage A · Sculta 3D",
                    status: "running",
                    detail: "Building geometry & depth/lineart passes"
                ))
                do {
                    try FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)
                    if needsGPULease { _ = try? leaseManager.heartbeat(owner: .videoWorker, stage: "A:\(shot.shotID)") }
                    let objURL = shotDir.appendingPathComponent("scene.obj")
                    let glbURL = shotDir.appendingPathComponent("scene.glb")
                    let previewURL = shotDir.appendingPathComponent("preview.png")
                    // A mesh left by an earlier render must not pass for this run's scene.
                    try? fm.removeItem(at: objURL)

                    var camera = shot.blockout.camera
                    let code = (shot.blockout.scultaCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                    // 1. The 3D scene. A shot whose own code does not build gets the simple default
                    //    scene; if even that cannot be built the shot carries on with a placeholder.
                    if code.isEmpty {
                        states[i].sceneRoute = RenderRouteID.none
                    } else if let sculta {
                        var built: String?
                        var problem = ""
                        do {
                            let res = try sculta.eval(code: code, outputMesh: objURL, previewPNG: previewURL, strict: true, critique: true)
                            if res.isSuccess {
                                built = code
                                _ = try? sculta.eval(code: code, outputMesh: glbURL, strict: true, critique: false)
                                states[i].outputs.mesh = "renders/\(shot.shotID)/scene.glb"
                                if !res.intersectingPairs.isEmpty {
                                    StudioLiveEvent.emitIfEnabled(.issue(
                                        app: .render,
                                        severity: .warning,
                                        category: "intersecting",
                                        title: "Overlapping 3D parts on \(shot.shotID)",
                                        detail: "Intersecting: \(res.intersectingPairs.joined(separator: ", "))",
                                        shotID: shot.shotID
                                    ))
                                }
                            } else {
                                problem = "sculta strict eval failed (exit \(res.exitCode)): \(res.errorSummary)"
                                let fb = RenderFeedback(
                                    projectID: projectID,
                                    shotID: shot.shotID,
                                    reason: .strictManifold,
                                    details: problem,
                                    suggestedFix: "Simplify boolean or adjust part offsets so geometry is watertight."
                                )
                                let fbURL = paths.feedbackFile(projectID: projectID)
                                if !fm.fileExists(atPath: fbURL.path) {
                                    try? AtomicIO.writeJSON(fb, to: fbURL)
                                }
                                StudioLiveEvent.emitIfEnabled(.issue(
                                    app: .render,
                                    severity: .error,
                                    category: "strict_manifold",
                                    title: "3D Geometry Error on \(shot.shotID)",
                                    detail: fb.details,
                                    shotID: shot.shotID,
                                    suggestedFix: fb.suggestedFix
                                ))
                            }
                        } catch {
                            problem = "sculta could not be run: \(error.localizedDescription)"
                        }

                        if built == nil {
                            try? fm.removeItem(at: objURL)
                            let shortProblem = problem.count > 200 ? String(problem.prefix(200)) + "…" : problem
                            let standIn = ShotlistRepair.defaultSceneCode
                            if let res = try? sculta.eval(code: standIn, outputMesh: objURL, previewPNG: previewURL, strict: true, critique: false),
                               res.isSuccess {
                                built = standIn
                                camera = ShotlistRepair.defaultCamera
                                states[i].sceneRoute = RenderRouteID.defaultScene
                                recorder.add(RenderFallback(
                                    step: .scene,
                                    shotID: shot.shotID,
                                    detail: "this shot's 3D code did not build (\(shortProblem)); the simple default scene is used instead"
                                ))
                            } else {
                                states[i].sceneRoute = RenderRouteID.noScene
                                recorder.add(RenderFallback(
                                    step: .scene,
                                    shotID: shot.shotID,
                                    detail: "this shot's 3D code did not build (\(shortProblem)) and the default scene could not be built either; a placeholder picture is used"
                                ))
                            }
                            states[i].fellBack = true
                        } else {
                            states[i].sceneRoute = RenderRouteID.sculta
                        }
                        states[i].builtScultaCode = built
                        if built != nil, fm.fileExists(atPath: previewURL.path) {
                            StudioLiveEvent.emitIfEnabled(.shotUpdate(
                                app: .render,
                                shotID: shot.shotID,
                                stage: "Stage A · Sculta Done",
                                status: "running",
                                detail: "3D mesh + preview ready",
                                previewPath: previewURL.path,
                                previewKind: .sculta
                            ))
                        }
                    } else {
                        // sculta is not installed. The route line said so once; nothing more per shot.
                        states[i].sceneRoute = isMock ? RenderRouteID.placeholder : RenderRouteID.noScene
                    }
                    let haveMesh = fm.fileExists(atPath: objURL.path)

                    // 2. Guide images (depth and outline). When the graphics chip cannot draw them,
                    //    placeholder images keep the shot going.
                    if !CameraSafety.isUsable(camera) {
                        camera = ShotlistRepair.defaultCamera
                        states[i].fellBack = true
                        recorder.add(RenderFallback(
                            step: .guide,
                            shotID: shot.shotID,
                            detail: "this shot's camera values cannot be used; the default camera is used instead"
                        ))
                    }
                    var stageAPasses = shot.blockout.renderPasses
                    // The picture step always needs a depth image.
                    if !stageAPasses.contains(.depth) {
                        stageAPasses.append(.depth)
                    }
                    if let sp = resolveStyle(for: shot),
                       sp.preferredPass == .lineart,
                       !stageAPasses.contains(.lineart) {
                        stageAPasses.append(.lineart)
                    }
                    var rendered: RenderedPasses
                    if haveMesh || isMock {
                        do {
                            rendered = try MetalPassRenderer.render(
                                objURL: objURL,
                                camera: camera,
                                width: width,
                                height: height,
                                passes: stageAPasses,
                                outDir: shotDir,
                                allowPlaceholder: isMock
                            )
                        } catch {
                            rendered = try MetalPassRenderer.writePlaceholders(width: width, height: height, passes: stageAPasses, outDir: shotDir)
                            if plannedGuide == RenderRouteID.graphicsChip {
                                // The plan expected the graphics chip to draw these: say that it did not.
                                states[i].fellBack = true
                                recorder.add(RenderFallback(
                                    step: .guide,
                                    shotID: shot.shotID,
                                    detail: "the graphics chip could not draw this shot's guide images (\(error.localizedDescription)); placeholder images are used"
                                ))
                            }
                        }
                    } else {
                        rendered = try MetalPassRenderer.writePlaceholders(width: width, height: height, passes: stageAPasses, outDir: shotDir)
                    }
                    states[i].guideRoute = rendered.usedMetal ? RenderRouteID.graphicsChip : RenderRouteID.placeholder
                    states[i].depthURL = rendered.depth ?? shotDir.appendingPathComponent("depth.png")
                    states[i].lineartURL = rendered.lineart
                    if let depthURL = rendered.depth {
                        states[i].outputs.depth = "renders/\(shot.shotID)/depth.png"
                        StudioLiveEvent.emitIfEnabled(.shotUpdate(
                            app: .render,
                            shotID: shot.shotID,
                            stage: "Stage A · Depth Pass",
                            status: "running",
                            detail: rendered.usedMetal ? "Metal GPU pass" : "Guide pass",
                            previewPath: depthURL.path,
                            previewKind: .depth
                        ))
                    }
                    if let lineartURL = rendered.lineart {
                        states[i].outputs.lineart = "renders/\(shot.shotID)/lineart.png"
                        StudioLiveEvent.emitIfEnabled(.shotUpdate(
                            app: .render,
                            shotID: shot.shotID,
                            stage: "Stage A · Lineart Pass",
                            status: "running",
                            detail: rendered.usedMetal ? "Metal GPU pass" : "Guide pass",
                            previewPath: lineartURL.path,
                            previewKind: .lineart
                        ))
                    }
                    if rendered.normal != nil { states[i].outputs.normal = "renders/\(shot.shotID)/normal.png" }
                    if rendered.mask != nil { states[i].outputs.mask = "renders/\(shot.shotID)/mask.png" }

                    // 3. Extra guide images that only a video model uses (an end frame, a depth
                    //    sequence). The zoom route needs neither, and a failure here is not fatal:
                    //    the video step then runs without them.
                    //    The video model on this Mac starts from the first picture alone.
                    let feedsVideoModel = (videoBackend != nil) && !localVideoAI && shot.motionMode != .stillParallax && (haveMesh || isMock)
                    let hasEndCamera = (camera.endEyeM != nil || camera.endTargetM != nil)
                    if feedsVideoModel && hasEndCamera && shot.motionMode == .keyframeI2V {
                        let endCam = MetalPassRenderer.interpolatedCamera(camera, t: 1.0)
                        if let endRendered = try? MetalPassRenderer.render(
                            objURL: objURL,
                            camera: endCam,
                            width: width,
                            height: height,
                            passes: stageAPasses.filter { $0 == .depth || $0 == .lineart },
                            outDir: shotDir,
                            fileSuffix: "_last",
                            allowPlaceholder: isMock
                        ) {
                            states[i].lastDepthURL = endRendered.depth
                            states[i].lastLineartURL = endRendered.lineart
                        }
                    }

                    if feedsVideoModel && shot.motionMode == .depthVideo {
                        let seqDir = shotDir.appendingPathComponent("depth_seq", isDirectory: true)
                        let seqFrames = isMock ? min(shot.frameCount, 8) : shot.frameCount
                        if (try? MetalPassRenderer.renderSequence(
                            objURL: objURL,
                            camera: camera,
                            width: width,
                            height: height,
                            frameCount: seqFrames,
                            depthDir: seqDir,
                            allowPlaceholder: isMock
                        )) != nil {
                            states[i].depthSeqDir = seqDir
                            states[i].outputs.depthSeqDir = "renders/\(shot.shotID)/depth_seq"
                            print("    \(shot.shotID) [\(shot.motionMode.rawValue)] depth_seq (\(seqFrames)f)")
                        } else {
                            print("    \(shot.shotID) [\(shot.motionMode.rawValue)] no depth sequence (could not be drawn)")
                        }
                    } else {
                        print("    \(shot.shotID) [\(shot.motionMode.rawValue)] scene=\(states[i].sceneRoute) guide=\(states[i].guideRoute)")
                    }
                    fflush(stdout)
                    stageADone += 1
                    StudioLiveEvent.emitIfEnabled(.stage(
                        app: .render,
                        stage: "stage_a",
                        title: "Stage A · 3D Geometry & Metal Passes",
                        detail: "\(stageADone)/\(activeShotCount) shot\(activeShotCount == 1 ? "" : "s") ready",
                        shotID: shot.shotID,
                        progress: 0.12 + (0.18 * Double(stageADone) / Double(activeShotCount))
                    ))
                } catch {
                    states[i].status = .failed
                    states[i].error = error.localizedDescription
                    if states[i].failureReason == nil {
                        states[i].failureReason = .renderError
                        StudioLiveEvent.emitIfEnabled(.issue(
                            app: .render,
                            severity: .error,
                            category: "stage_a",
                            title: "Stage A failed on \(shot.shotID)",
                            detail: error.localizedDescription,
                            shotID: shot.shotID
                        ))
                    }
                    StudioLiveEvent.emitIfEnabled(.shotUpdate(
                        app: .render,
                        shotID: shot.shotID,
                        stage: "Stage A Failed",
                        status: "failed",
                        detail: error.localizedDescription
                    ))
                    fputs("    FAIL A \(shot.shotID): \(error.localizedDescription)\n", stderr)
                }
            }

            print("==> [Stage B/\(stageTotal)] Pictures (\(pictureLabel))")
            fflush(stdout)
            StudioLiveEvent.emitIfEnabled(.stage(
                app: .render,
                stage: "stage_b",
                title: "Stage B · ControlNet Keyframe Texturing",
                detail: pictureLabel,
                progress: 0.34
            ))
            if let mfluxBackend {
                // Local FLUX through mflux: every picture in one Python process, so the weights
                // load once. A picture that is not made falls back to the plain 3D render.
                var batchJobs: [MFluxBatchJob] = []
                var jobMeta: [(stateIndex: Int, isLast: Bool, outputURL: URL, relPath: String)] = []
                for i in states.indices where states[i].status == nil {
                    let rawShot = states[i].shot
                    let stylePack = resolveStyle(for: rawShot)
                    let shot = stylePack?.applying(to: rawShot) ?? rawShot
                    var shotTexOpts = texOpts
                    if let stylePack {
                        shotTexOpts.preferredPass = stylePack.preferredPass
                        shotTexOpts.textureLoRA = stylePack.textureLoRA
                        shotTexOpts.textureLoRAScale = stylePack.textureLoRAScale
                    }
                    let shotDir = states[i].shotDir
                    let keyframeURL = shotDir.appendingPathComponent("keyframe_0001.png")
                    // The helper keeps an existing file, so a picture from an earlier render must go first.
                    try? fm.removeItem(at: keyframeURL)
                    let depthForCN = states[i].depthURL ?? shotDir.appendingPathComponent("depth.png")
                    batchJobs.append(MFluxBatchJob(
                        shot: shot,
                        depthURL: depthForCN,
                        lineartURL: states[i].lineartURL,
                        outputURL: keyframeURL,
                        options: shotTexOpts
                    ))
                    jobMeta.append((i, false, keyframeURL, "renders/\(shot.shotID)/keyframe_0001.png"))
                    StudioLiveEvent.emitIfEnabled(.shotUpdate(
                        app: .render,
                        shotID: rawShot.shotID,
                        stage: "Stage B · Texturing",
                        status: "running",
                        detail: "FLUX.1 through mflux (\(textureLocalModel))"
                    ))
                    if let lastDepthURL = states[i].lastDepthURL {
                        let outLast = shotDir.appendingPathComponent("keyframe_last.png")
                        try? fm.removeItem(at: outLast)
                        batchJobs.append(MFluxBatchJob(
                            shot: shot,
                            depthURL: lastDepthURL,
                            lineartURL: states[i].lastLineartURL,
                            outputURL: outLast,
                            options: shotTexOpts
                        ))
                        jobMeta.append((i, true, outLast, "renders/\(shot.shotID)/keyframe_last.png"))
                    }
                }
                if !batchJobs.isEmpty {
                    if needsGPULease { _ = try? leaseManager.heartbeat(owner: .videoWorker, stage: "B:batch(\(batchJobs.count))") }
                    var outcome: MFluxBatchOutcome?
                    var startProblem: String?
                    do {
                        outcome = try mfluxBackend.textureBatch(jobs: batchJobs, useQlipMLX: texOpts.useQlipMLX)
                    } catch {
                        startProblem = error.localizedDescription
                    }
                    var painted = 0
                    for meta in jobMeta {
                        let i = meta.stateIndex
                        let sid = states[i].shot.shotID
                        let result = outcome?.result(for: meta.outputURL)
                        let made = PlainPicture.fileHasContent(meta.outputURL) && (result?.ok ?? true)
                        if meta.isLast {
                            // The end frame is only an extra for a video model: without it the shot carries on.
                            if made {
                                states[i].keyframeLastURL = meta.outputURL
                                states[i].outputs.keyframeLast = meta.relPath
                                StudioLiveEvent.emitIfEnabled(.shotUpdate(
                                    app: .render,
                                    shotID: sid,
                                    stage: "Stage B · End Frame",
                                    status: "running",
                                    detail: "End keyframe textured",
                                    previewPath: meta.outputURL.path,
                                    previewKind: .keyframeLast
                                ))
                            }
                            continue
                        }
                        if made {
                            painted += 1
                            states[i].keyframeURL = meta.outputURL
                            states[i].outputs.keyframe = meta.relPath
                            states[i].pictureRoute = (result?.tool == "outline") ? RenderRouteID.mfluxOutline : RenderRouteID.mfluxDepth
                            StudioLiveEvent.emitIfEnabled(.shotUpdate(
                                app: .render,
                                shotID: sid,
                                stage: "Stage B · Textured",
                                status: "running",
                                detail: "Keyframe painted (\(result?.tool ?? "depth") tool)",
                                previewPath: meta.outputURL.path,
                                previewKind: .keyframe
                            ))
                        } else {
                            let why: String
                            if let startProblem {
                                why = "the picture tool could not be started (\(startProblem))"
                            } else if let message = result?.error, !message.isEmpty {
                                why = "mflux did not make this picture (\(message.count > 220 ? String(message.prefix(220)) + "…" : message))"
                            } else if let outcome, outcome.exitCode != 0 {
                                why = "mflux stopped with exit code \(outcome.exitCode) before this picture was made (\(ToolRunner.lastLines(outcome.stderrTail)))"
                            } else {
                                why = "mflux finished without making this picture"
                            }
                            usePlainPicture(i, reason: why, toolOutput: outcome?.stderrTail)
                        }
                    }
                    print("    [mflux] Painted \(painted) of \(jobMeta.filter { !$0.isLast }.count) picture(s) in one model load")
                    fflush(stdout)
                }
            } else if let textureBackend {
                var stageBDone = 0
                let stageBTotal = max(1, states.filter { $0.status == nil }.count)
                for i in states.indices where states[i].status == nil {
                    let rawShot = states[i].shot
                    let stylePack = resolveStyle(for: rawShot)
                    let shot = stylePack?.applying(to: rawShot) ?? rawShot
                    var shotTexOpts = texOpts
                    if let stylePack {
                        shotTexOpts.preferredPass = stylePack.preferredPass
                        shotTexOpts.textureLoRA = stylePack.textureLoRA
                        shotTexOpts.textureLoRAScale = stylePack.textureLoRAScale
                    }
                    let shotDir = states[i].shotDir
                    StudioLiveEvent.emitIfEnabled(.shotUpdate(
                        app: .render,
                        shotID: shot.shotID,
                        stage: "Stage B · Texturing",
                        status: "running",
                        detail: textureBackend.identifier
                    ))
                    do {
                        if needsGPULease { _ = try? leaseManager.heartbeat(owner: .videoWorker, stage: "B:\(shot.shotID)") }
                        let keyframeURL = shotDir.appendingPathComponent("keyframe_0001.png")
                        let depthForCN = states[i].depthURL ?? shotDir.appendingPathComponent("depth.png")
                        try await textureBackend.textureKeyframe(
                            shot: shot,
                            depthURL: depthForCN,
                            lineartURL: states[i].lineartURL,
                            outputURL: keyframeURL,
                            options: shotTexOpts
                        )
                        states[i].keyframeURL = keyframeURL
                        states[i].outputs.keyframe = "renders/\(shot.shotID)/keyframe_0001.png"
                        states[i].pictureRoute = plannedPicture
                        StudioLiveEvent.emitIfEnabled(.shotUpdate(
                            app: .render,
                            shotID: shot.shotID,
                            stage: "Stage B · Textured",
                            status: "running",
                            detail: stylePack.map { "\($0.name) (\($0.preferredPass.rawValue))" } ?? "Keyframe textured",
                            previewPath: keyframeURL.path,
                            previewKind: .keyframe
                        ))

                        // The end frame is only an extra for a video model: if it fails the shot carries on.
                        if let lastDepthURL = states[i].lastDepthURL {
                            let outLast = shotDir.appendingPathComponent("keyframe_last.png")
                            if (try? await textureBackend.textureKeyframe(
                                shot: shot,
                                depthURL: lastDepthURL,
                                lineartURL: states[i].lastLineartURL,
                                outputURL: outLast,
                                options: shotTexOpts
                            )) != nil {
                                states[i].keyframeLastURL = outLast
                                states[i].outputs.keyframeLast = "renders/\(shot.shotID)/keyframe_last.png"
                                StudioLiveEvent.emitIfEnabled(.shotUpdate(
                                    app: .render,
                                    shotID: shot.shotID,
                                    stage: "Stage B · End Frame",
                                    status: "running",
                                    detail: "End keyframe textured",
                                    previewPath: outLast.path,
                                    previewKind: .keyframeLast
                                ))
                            }
                        }
                        let styleTag = stylePack.map { " [\($0.id)/\($0.preferredPass.rawValue)]" } ?? ""
                        print("    \(shot.shotID) textured\(states[i].keyframeLastURL != nil ? " x2" : "")\(styleTag)")
                        fflush(stdout)
                        stageBDone += 1
                        StudioLiveEvent.emitIfEnabled(.stage(
                            app: .render,
                            stage: "stage_b",
                            title: "Stage B · ControlNet Keyframe Texturing",
                            detail: "\(stageBDone)/\(stageBTotal) keyframe\(stageBTotal == 1 ? "" : "s") ready",
                            shotID: shot.shotID,
                            progress: 0.34 + (0.20 * Double(stageBDone) / Double(stageBTotal))
                        ))
                    } catch {
                        // The picture service failed for this shot: carry on with the plain 3D render.
                        usePlainPicture(i, reason: "\(textureBackend.identifier) did not make this picture (\(error.localizedDescription))")
                    }
                }
            } else {
                // The plan chose the plain 3D render for every shot (the route line said why).
                for i in states.indices where states[i].status == nil {
                    usePlainPicture(i, reason: nil)
                }
            }

            print("==> [Stage C/\(stageTotal)] Motion (\(motionLabel))")
            fflush(stdout)
            let stageCTotal = max(1, states.filter { $0.status == nil && $0.keyframeURL != nil }.count)
            var stageCDone = 0
            // A video model that fails twice in a row (out of memory, say) would fail the same
            // way on every later shot, after loading for a minute or more each time. So after two
            // failures in a row the remaining shots take the zoom without another try.
            var videoModelFailuresInARow = 0
            let videoModelGiveUpAfter = 2
            StudioLiveEvent.emitIfEnabled(.stage(
                app: .video,
                stage: "stage_c",
                title: "Stage C · Video Motion Generation",
                detail: "\(motionLabel) · \(stageCTotal) shot\(stageCTotal == 1 ? "" : "s")",
                progress: 0.56
            ))
            for i in states.indices where states[i].status == nil {
                let rawShot = states[i].shot
                let shot = resolveStyle(for: rawShot)?.applying(to: rawShot) ?? rawShot
                let shotDir = states[i].shotDir
                guard let keyframeURL = states[i].keyframeURL else {
                    // No picture reached this step (should not happen: every picture has a fallback).
                    states[i].status = .failed
                    states[i].error = states[i].error ?? "No picture was made for this shot."
                    states[i].failureReason = .renderError
                    continue
                }
                // A video model on this Mac animates every shot. Other routes animate the shots
                // the script marked as moving and give still shots the zoom.
                let useVideoModel = (videoBackend != nil) && (localVideoAI || !(shot.motionMode == .stillParallax && hasFFmpeg))
                let modelFrames = LTXVideoBackend.frameCount(forDurationSec: shot.durationSec, fps: fps)
                StudioLiveEvent.emitIfEnabled(.shotUpdate(
                    app: .video,
                    shotID: shot.shotID,
                    stage: "Stage C · Generating Video",
                    status: "running",
                    detail: localVideoAI
                        ? "AI video · \(modelFrames) frames · \(localVideoSpec?.label ?? "video model")"
                        : "\(shot.motionMode.rawValue) · \(shot.frameCount)f"
                ))
                do {
                    if needsGPULease { _ = try? leaseManager.heartbeat(owner: .videoWorker, stage: "C:\(shot.shotID)") }
                    let rawClipURL = shotDir.appendingPathComponent("clip_raw.mp4")
                    try? fm.removeItem(at: rawClipURL)

                    /// The slow zoom on the picture. If FFmpeg's zoom filter fails, a plain still clip is used.
                    func makeZoomClip() throws {
                        do {
                            try FFmpegRunner.makeStillParallax(
                                imageURL: keyframeURL,
                                width: width,
                                height: height,
                                fps: fps,
                                frameCount: zoomFrameCount(for: shot),
                                outputURL: rawClipURL
                            )
                            states[i].motionRoute = RenderRouteID.zoom
                        } catch {
                            try? fm.removeItem(at: rawClipURL)
                            try FFmpegRunner.makeStaticClip(
                                imageURL: keyframeURL,
                                width: width,
                                height: height,
                                fps: fps,
                                durationSec: isMock ? 0.5 : shot.durationSec,
                                outputURL: rawClipURL
                            )
                            states[i].motionRoute = RenderRouteID.stillFrame
                            states[i].fellBack = true
                            recorder.add(RenderFallback(
                                step: .motion,
                                shotID: shot.shotID,
                                detail: "the zoom could not be made (\(error.localizedDescription)); a still clip of the picture is used"
                            ), app: .video)
                        }
                    }

                    let clipStart = Date()
                    if useVideoModel, localVideoAI, videoModelFailuresInARow >= videoModelGiveUpAfter {
                        states[i].fellBack = true
                        recorder.add(RenderFallback(
                            step: .motion,
                            shotID: shot.shotID,
                            detail: "the video model failed on the \(videoModelGiveUpAfter) shots before this one, so it was not tried again; the slow zoom on the picture is used instead"
                        ), app: .video)
                        try makeZoomClip()
                    } else if let videoBackend, useVideoModel {
                        do {
                            if localVideoAI {
                                print("    \(shot.shotID) making an AI clip (\(modelFrames) frames, \(ShotlistRepair.secondsText(shot.durationSec)) s shot)…")
                                fflush(stdout)
                            }
                            try await videoBackend.generateClip(
                                shot: shot,
                                firstKeyframeURL: keyframeURL,
                                lastKeyframeURL: states[i].keyframeLastURL,
                                depthSequenceDir: states[i].depthSeqDir,
                                outputURL: rawClipURL,
                                options: vidOpts
                            )
                            states[i].motionRoute = plannedMotion
                            videoModelFailuresInARow = 0
                            if localVideoAI {
                                let covered = LTXVideoBackend.coveredSeconds(forDurationSec: shot.durationSec, fps: fps)
                                if covered + 0.05 < shot.durationSec {
                                    print("    \(shot.shotID) note: the video model makes at most \(ShotlistRepair.secondsText(covered)) s per clip; this \(ShotlistRepair.secondsText(shot.durationSec)) s shot holds the clip's last picture for the rest.")
                                    fflush(stdout)
                                }
                            }
                        } catch {
                            guard hasFFmpeg else { throw error }
                            // The video step failed for this shot: the slow zoom keeps the video going.
                            videoModelFailuresInARow += 1
                            states[i].fellBack = true
                            recorder.add(RenderFallback(
                                step: .motion,
                                shotID: shot.shotID,
                                detail: "\(videoBackend.identifier) did not make this clip (\(error.localizedDescription)); the slow zoom on the picture is used instead"
                            ), app: .video)
                            try makeZoomClip()
                        }
                    } else {
                        try makeZoomClip()
                    }
                    states[i].rawClipURL = rawClipURL
                    if localVideoAI {
                        print("    \(shot.shotID) motion done (\(states[i].motionRoute)) in \(Int(Date().timeIntervalSince(clipStart).rounded()))s")
                    } else {
                        print("    \(shot.shotID) motion done (\(states[i].motionRoute))")
                    }
                    fflush(stdout)
                    stageCDone += 1
                    StudioLiveEvent.emitIfEnabled(.shotUpdate(
                        app: .video,
                        shotID: shot.shotID,
                        stage: "Stage C · Video Ready",
                        status: "running",
                        detail: states[i].motionRoute == RenderRouteID.zoom ? "Slow zoom clip made" : "Motion clip generated",
                        previewPath: rawClipURL.path,
                        previewKind: .clip
                    ))
                    StudioLiveEvent.emitIfEnabled(.stage(
                        app: .video,
                        stage: "stage_c",
                        title: "Stage C · Video Motion Generation",
                        detail: "\(stageCDone)/\(stageCTotal) clip\(stageCTotal == 1 ? "" : "s") rendered",
                        shotID: shot.shotID,
                        progress: 0.56 + (0.20 * Double(stageCDone) / Double(stageCTotal))
                    ))
                } catch {
                    states[i].status = .failed
                    states[i].error = error.localizedDescription
                    states[i].failureReason = .renderError
                    StudioLiveEvent.emitIfEnabled(.issue(
                        app: .video,
                        severity: .error,
                        category: "video",
                        title: "Video motion failed on \(shot.shotID)",
                        detail: error.localizedDescription,
                        shotID: shot.shotID
                    ))
                    StudioLiveEvent.emitIfEnabled(.shotUpdate(
                        app: .video,
                        shotID: shot.shotID,
                        stage: "Stage C Failed",
                        status: "failed",
                        detail: error.localizedDescription
                    ))
                    fputs("    FAIL C \(shot.shotID): \(error.localizedDescription)\n", stderr)
                }
            }

            print("==> [Stage D/\(stageTotal)] Upscale & assembly (upscale2x=\(vidOpts.enableUpscale2x))")
            fflush(stdout)
            StudioLiveEvent.emitIfEnabled(.stage(
                app: .video,
                stage: "stage_d",
                title: "Stage D · Upscale & Assembly",
                detail: vidOpts.enableUpscale2x ? "2× Lanczos spatial upscale + concat" : "Assembling clips",
                progress: 0.78
            ))
            for i in states.indices where states[i].status == nil {
                let shot = states[i].shot
                let shotDir = states[i].shotDir
                guard let rawClipURL = states[i].rawClipURL else { continue }
                StudioLiveEvent.emitIfEnabled(.shotUpdate(
                    app: .video,
                    shotID: shot.shotID,
                    stage: vidOpts.enableUpscale2x ? "Stage D · Upscaling 2×" : "Stage D · Finalizing",
                    status: "running",
                    detail: vidOpts.enableUpscale2x ? "Lanczos 2× upscale" : "Preparing clip"
                ))
                do {
                    let finalClipURL = shotDir.appendingPathComponent("clip.mp4")
                    var upscaled = false
                    if vidOpts.enableUpscale2x && hasFFmpeg {
                        if needsGPULease { _ = try? leaseManager.heartbeat(owner: .videoWorker, stage: "D:\(shot.shotID)") }
                        do {
                            try FFmpegRunner.upscale2x(inputURL: rawClipURL, outputURL: finalClipURL, keepAudio: vidOpts.generateAudio)
                            try? fm.removeItem(at: rawClipURL)
                            upscaled = true
                        } catch {
                            // The upscale is a finishing touch: without it the clip is used at its own size.
                            states[i].fellBack = true
                            states[i].notUpscaled = true
                            recorder.add(RenderFallback(
                                step: .final,
                                shotID: shot.shotID,
                                detail: "the 2x upscale failed (\(error.localizedDescription)); the clip is used at its original size"
                            ), app: .video)
                        }
                    }
                    if !upscaled {
                        try? fm.removeItem(at: finalClipURL)
                        try fm.moveItem(at: rawClipURL, to: finalClipURL)
                    }
                    states[i].finalClipURL = finalClipURL
                    states[i].outputs.clip = "renders/\(shot.shotID)/clip.mp4"
                    states[i].status = .ok
                    let hashURL = shotDir.appendingPathComponent("shot_hash.txt")
                    if states[i].fellBack {
                        // Not cached: the next render tries the real route again.
                        try? fm.removeItem(at: hashURL)
                    } else if !states[i].cacheHash.isEmpty {
                        try? states[i].cacheHash.write(to: hashURL, atomically: true, encoding: .utf8)
                    }
                    StudioLiveEvent.emitIfEnabled(.shotUpdate(
                        app: .video,
                        shotID: shot.shotID,
                        stage: "Stage D · Ready",
                        status: "ok",
                        detail: upscaled ? "2× upscaled clip ready" : "Clip ready",
                        previewPath: finalClipURL.path,
                        previewKind: .clip
                    ))
                } catch {
                    states[i].status = .failed
                    states[i].error = error.localizedDescription
                    states[i].failureReason = .renderError
                    StudioLiveEvent.emitIfEnabled(.issue(
                        app: .video,
                        severity: .error,
                        category: "upscale",
                        title: "Upscale failed on \(shot.shotID)",
                        detail: error.localizedDescription,
                        shotID: shot.shotID
                    ))
                    StudioLiveEvent.emitIfEnabled(.shotUpdate(
                        app: .video,
                        shotID: shot.shotID,
                        stage: "Stage D Failed",
                        status: "failed",
                        detail: error.localizedDescription
                    ))
                    fputs("    FAIL D \(shot.shotID): \(error.localizedDescription)\n", stderr)
                }
            }

            // Optional per-shot ElevenLabs voiceover (0 GB local GPU, cached independently via voice_hash.txt).
            var clips: [URL] = []
            if audioSettings.isElevenLabsEnabled {
                print("==> [Stage D+] ElevenLabs voiceover TTS (voice=\(audioSettings.voiceID), model=\(audioSettings.modelID), 0 GB local GPU)")
                fflush(stdout)
                StudioLiveEvent.emitIfEnabled(.stage(
                    app: .video,
                    stage: "audio",
                    title: "Stage D+ · ElevenLabs Voiceover",
                    detail: "Voice \(audioSettings.voiceID) · 0 GB local GPU",
                    progress: 0.84
                ))
                let audioJSON = (try? String(data: hashEncoder.encode(audioSettings), encoding: .utf8)) ?? audioSettings.voiceID
                let ext = ElevenLabsClient.fileExtension(for: audioSettings.outputFormat)
                for i in states.indices where states[i].status == .ok {
                    guard let clipURL = states[i].finalClipURL else { continue }
                    let shot = states[i].shot
                    let shotDir = states[i].shotDir
                    let narration = shot.narration.trimmingCharacters(in: .whitespacesAndNewlines)
                    let voicedURL = shotDir.appendingPathComponent("clip_voiced.mp4")
                    states[i].visualDurationSec = ClipQualityChecker.probe(clipURL: clipURL, appSupportRoot: appSupportRoot)?.durationSec

                    if narration.isEmpty {
                        if hasFFmpeg {
                            do {
                                try FFmpegRunner.addSilentAudio(videoURL: clipURL, outputURL: voicedURL)
                                states[i].voicedClipURL = voicedURL
                                clips.append(voicedURL)
                            } catch {
                                fputs("    WARN AUDIO \(shot.shotID): failed to add silent track: \(error.localizedDescription)\n", stderr)
                                StudioLiveEvent.emitIfEnabled(.issue(
                                    app: .video,
                                    severity: .warning,
                                    category: "audio",
                                    title: "Silent audio track skipped on \(shot.shotID)",
                                    detail: error.localizedDescription,
                                    shotID: shot.shotID
                                ))
                                clips.append(clipURL)
                            }
                        } else {
                            clips.append(clipURL)
                        }
                        continue
                    }

                    let prevNarration: String? = (i > 0) ? states[i - 1].shot.narration : nil
                    let nextNarration: String? = (i + 1 < states.count) ? states[i + 1].shot.narration : nil
                    let voiceHash = ClipQualityChecker.fnv1aHex([narration, audioJSON, prevNarration ?? "", nextNarration ?? ""].joined(separator: "\n"))
                    let voiceURL = shotDir.appendingPathComponent("voice.\(ext)")
                    let voiceHashURL = shotDir.appendingPathComponent("voice_hash.txt")
                    let voiceCached: Bool = {
                        guard !forceRender,
                              let saved = try? String(contentsOf: voiceHashURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                              saved == voiceHash,
                              let attrs = try? fm.attributesOfItem(atPath: voiceURL.path),
                              let sz = (attrs[.size] as? NSNumber)?.int64Value,
                              sz > 0 else { return false }
                        return true
                    }()

                    do {
                        if voiceCached {
                            print("    \(shot.shotID) voice cached")
                            fflush(stdout)
                        } else {
                            StudioLiveEvent.emitIfEnabled(.shotUpdate(
                                app: .video,
                                shotID: shot.shotID,
                                stage: "Stage D+ · Voiceover",
                                status: "running",
                                detail: "Synthesizing ElevenLabs narration"
                            ))
                            try await ElevenLabsClient.synthesize(
                                text: narration,
                                settings: audioSettings,
                                previousText: prevNarration,
                                nextText: nextNarration,
                                to: voiceURL
                            )
                            try? voiceHash.write(to: voiceHashURL, atomically: true, encoding: .utf8)
                            print("    \(shot.shotID) voice synthesized (voice.\(ext))")
                            fflush(stdout)
                        }
                        states[i].outputs.audio = "renders/\(shot.shotID)/voice.\(ext)"
                        if hasFFmpeg {
                            let muxInfo = try FFmpegRunner.muxVoiceover(
                                videoURL: clipURL,
                                audioURL: voiceURL,
                                outputURL: voicedURL,
                                appSupportRoot: appSupportRoot
                            )
                            states[i].voicedClipURL = voicedURL
                            states[i].voiceDurationSec = muxInfo.audioDurationSec
                            if muxInfo.extendedSec > 0.05 {
                                let msg = "Held final frame +\(String(format: "%.2f", muxInfo.extendedSec))s so voiceover finishes cleanly"
                                print("    \(shot.shotID) \(msg.lowercased())")
                                fflush(stdout)
                                StudioLiveEvent.emitIfEnabled(.issue(
                                    app: .video,
                                    severity: .info,
                                    category: "audio_sync",
                                    title: "Extended \(shot.shotID) for voiceover",
                                    detail: msg,
                                    shotID: shot.shotID
                                ))
                            }
                            clips.append(voicedURL)
                        } else {
                            clips.append(clipURL)
                        }
                    } catch {
                        // The voice could not be made for this shot. The picture clip is fine, so it
                        // stays in the video without a voice instead of the whole shot being dropped.
                        states[i].voiceFellBack = true
                        states[i].voiceDurationSec = nil
                        recorder.add(RenderFallback(
                            step: .voice,
                            shotID: shot.shotID,
                            detail: "the voiceover could not be made (\(error.localizedDescription)); this shot stays in the video without a voice"
                        ), app: .video)
                        try? fm.removeItem(at: voicedURL)
                        if hasFFmpeg, (try? FFmpegRunner.addSilentAudio(videoURL: clipURL, outputURL: voicedURL)) != nil {
                            // A silent track keeps this clip joinable with the voiced clips.
                            states[i].voicedClipURL = voicedURL
                            clips.append(voicedURL)
                        } else {
                            clips.append(clipURL)
                        }
                    }
                }
            } else {
                // Collect clips in original shotlist order (mix of cached + newly rendered shots).
                clips = states.compactMap { st in
                    st.status == .ok ? st.finalClipURL : nil
                }
            }

            let reports: [ShotReport] = states.map { st in
                switch st.status {
                case .skipped:
                    return ShotReport(shotID: st.shot.shotID, status: .skipped)
                case .ok:
                    let wall = st.isCached ? 0.0 : (Date().timeIntervalSince(st.startTime) * 100).rounded() / 100
                    // The route the motion step really took for this shot.
                    let engineTag = st.isCached ? RenderRouteID.cached : st.motionRoute
                    return ShotReport(
                        shotID: st.shot.shotID,
                        status: .ok,
                        engineUsed: engineTag,
                        wallSec: wall,
                        outputs: st.outputs
                    )
                case .failed, .none:
                    return ShotReport(shotID: st.shot.shotID, status: .failed, error: st.error ?? "Unknown error")
                }
            }
            let hadFailure = states.contains { $0.status == .failed }
            shotRecords = states.filter { $0.status != .skipped }.map { st in
                ShotRouteRecord(
                    shotID: st.shot.shotID,
                    scene: st.sceneRoute,
                    guide: st.guideRoute,
                    picture: st.pictureRoute,
                    motion: st.motionRoute,
                    status: st.status == .ok ? "ok" : "failed"
                )
            }

            var finalRel: String?
            if !clips.isEmpty {
                let finalURL = rendersDir.appendingPathComponent("final.mp4")
                if hasFFmpeg {
                    let wantsAudio = audioSettings.isElevenLabsEnabled || vidOpts.generateAudio
                    do {
                        try FFmpegRunner.concat(clips: clips, outputURL: finalURL, keepAudio: wantsAudio)
                    } catch {
                        let joinProblem = error.localizedDescription
                        let shortProblem = joinProblem.count > 220 ? String(joinProblem.suffix(220)) : joinProblem
                        try? fm.removeItem(at: finalURL)
                        if clips.count == 1 {
                            // One clip needs no joining: it is the final video as it is.
                            try fm.copyItem(at: clips[0], to: finalURL)
                            recorder.add(RenderFallback(
                                step: .final,
                                detail: "FFmpeg could not write final.mp4 (\(shortProblem)); the single clip is used as the final video"
                            ), app: .video)
                        } else if wantsAudio {
                            // Clips whose sound tracks do not match cannot be joined: join the pictures alone.
                            try FFmpegRunner.concat(clips: clips, outputURL: finalURL, keepAudio: false)
                            recorder.add(RenderFallback(
                                step: .final,
                                detail: "the clips could not be joined with their sound (\(shortProblem)); final.mp4 was joined without sound"
                            ), app: .video)
                        } else {
                            throw error
                        }
                    }
                } else {
                    try Data("MOCK_FINAL_MP4".utf8).write(to: finalURL)
                }
                finalRel = "renders/final.mp4"
                print("ASSEMBLED \(finalURL.path)")
                fflush(stdout)
                StudioLiveEvent.emitIfEnabled(.stage(
                    app: .video,
                    stage: "stage_d",
                    title: "Assembled final.mp4",
                    detail: "\(clips.count) clip\(clips.count == 1 ? "" : "s") combined",
                    progress: runReview ? 0.89 : 1.0
                ))
            }

            let status: RenderStatus = !hadFailure ? .complete : (clips.isEmpty ? .failed : .partial)
            let totalWall = (Date().timeIntervalSince(startAll) * 100).rounded() / 100
            let report = RenderReport(
                projectID: projectID,
                status: status,
                finalVideoPath: finalRel,
                totalWallSec: totalWall,
                shots: reports
            )
            try AtomicIO.writeJSON(report, to: paths.renderReportFile(projectID: projectID))
            print("REPORT \(status.rawValue) (\(totalWall)s)")
            fflush(stdout)

            // Save which route every step really took, and say in one line how many fell back.
            saveRouteReport(
                status: status.rawValue,
                finalVideo: finalRel,
                error: status == .failed ? (states.first(where: { $0.status == .failed })?.error ?? "No shot could be rendered.") : nil
            )
            let plannedFallbacks = plan.fallbackCount
            let runFallbacks = recorder.fallbacks.count
            if plannedFallbacks + runFallbacks > 0 {
                print("[report] \(plannedFallbacks) step\(plannedFallbacks == 1 ? "" : "s") planned on a fallback route, \(runFallbacks) fallback\(runFallbacks == 1 ? "" : "s") while rendering. Details: \(routeReportURL.path)")
            } else {
                print("[report] Every step took its normal route. Details: \(routeReportURL.path)")
            }
            fflush(stdout)

            var reviewFailed = false
            if runReview {
                // Without the AI critic this step only reads the clip files. It cannot tell how a
                // picture looks, so it is named a file check and shows no score out of ten.
                let criticOn = enableVLMReview && !isMock
                if criticOn {
                    print("==> [Stage E/\(stageTotal)] Check with the AI critic (round=\(reviewRound), pass score=\(minScore))")
                } else {
                    print("==> [Stage E/\(stageTotal)] File check of each clip (round=\(reviewRound)). \(ReviewReport.fileCheckLimit)")
                }
                fflush(stdout)
                StudioLiveEvent.emitIfEnabled(.stage(
                    app: .video,
                    stage: "review",
                    title: criticOn ? "Stage E · AI critic check (Round \(reviewRound))" : "Stage E · File check (Round \(reviewRound))",
                    detail: "Checking that \(ReviewReport.fileCheckScope)\(criticOn ? "; then the AI critic looks at the pictures" : ". \(ReviewReport.fileCheckLimit)")",
                    progress: 0.92
                ))
                let scale = (vidOpts.enableUpscale2x && hasFFmpeg) ? 2 : 1
                var verdicts: [ShotReviewVerdict] = []
                var vlmActuallyUsed = false

                for st in states where st.status != .skipped {
                    if st.status != .ok {
                        let failVerdict = ShotReviewVerdict(
                            shotID: st.shot.shotID,
                            passed: false,
                            score: 0,
                            source: .render,
                            reason: st.failureReason ?? .renderError,
                            details: st.error ?? "Shot failed during render.",
                            suggestedFix: "Simplify sculta_code and prompts so the shot renders cleanly.",
                            checks: ["render_failed"]
                        )
                        verdicts.append(failVerdict)
                        StudioLiveEvent.emitIfEnabled(.shotUpdate(
                            app: .video,
                            shotID: st.shot.shotID,
                            stage: "Render failed",
                            status: "failed",
                            detail: failVerdict.details
                        ))
                        continue
                    }

                    // The clip is judged against what was really made for this shot: a zoom on a
                    // still picture is not expected to move like a video model's clip, a clip whose
                    // upscale was skipped keeps its own size, and a shot whose voice fell back is
                    // not expected to carry narration.
                    let motionUsed = st.isCached ? plannedMotion : st.motionRoute
                    var reviewShot = st.shot
                    if motionUsed == RenderRouteID.zoom || motionUsed == RenderRouteID.stillFrame {
                        reviewShot.motionMode = .stillParallax
                    } else if motionUsed == RenderRouteID.videoAI && reviewShot.motionMode == .stillParallax {
                        // A video model made this clip, so a clip that does not move is reported.
                        reviewShot.motionMode = .keyframeI2V
                    }
                    let shotScale = st.notUpscaled ? 1 : scale
                    let clipToCheck = st.voicedClipURL ?? st.finalClipURL
                    var verdict = ClipQualityChecker.evaluate(
                        shot: reviewShot,
                        clipURL: clipToCheck,
                        expectedWidth: width * shotScale,
                        expectedHeight: height * shotScale,
                        isMock: isMock,
                        minScore: minScore,
                        appSupportRoot: appSupportRoot,
                        expectAudio: (audioSettings.isElevenLabsEnabled || vidOpts.generateAudio) && hasFFmpeg && !st.voiceFellBack,
                        voiceDurationSec: st.voiceDurationSec,
                        visualDurationSec: st.visualDurationSec
                    )

                    if !isMock && hasFFmpeg, let clipURL = clipToCheck {
                        _ = FFmpegRunner.extractReviewFrames(clipURL: clipURL, durationSec: st.shot.durationSec, outDir: st.shotDir)
                        let midURL = st.shotDir.appendingPathComponent("review_mid.png")
                        if fm.fileExists(atPath: midURL.path) {
                            StudioLiveEvent.emitIfEnabled(.shotUpdate(
                                app: .video,
                                shotID: st.shot.shotID,
                                stage: "Stage E · Inspecting Frame",
                                status: "running",
                                detail: "Extracted mid-clip review frame",
                                previewPath: midURL.path,
                                previewKind: .reviewMid
                            ))
                        }
                    }

                    if verdict.passed && enableVLMReview && !isMock {
                        let candidateImages = [
                            st.shotDir.appendingPathComponent("preview.png"),
                            st.shotDir.appendingPathComponent("keyframe_0001.png"),
                            st.shotDir.appendingPathComponent("review_mid.png"),
                            st.shotDir.appendingPathComponent("review_last.png")
                        ]
                        do {
                            let reviewer = VisualReviewer(provider: vlmProvider, modelID: vlmModel, minScore: minScore)
                            let vlm = try await reviewer.reviewShot(
                                shot: st.shot,
                                styleName: resolveStyle(for: st.shot)?.name,
                                imageURLs: candidateImages
                            )
                            vlmActuallyUsed = true
                            verdict = ShotReviewVerdict(
                                shotID: st.shot.shotID,
                                passed: verdict.passed && vlm.passed,
                                score: min(verdict.score, vlm.score),
                                source: .combined,
                                reason: vlm.passed ? verdict.reason : vlm.reason,
                                details: vlm.details,
                                suggestedFix: vlm.suggestedFix,
                                checks: verdict.checks + [vlm.passed ? "vlm_ok" : "vlm_flagged"]
                            )
                        } catch {
                            fputs("    [review] WARN VLM skipped for \(st.shot.shotID): \(error.localizedDescription)\n", stderr)
                            StudioLiveEvent.emitIfEnabled(.issue(
                                app: .video,
                                severity: .warning,
                                category: "vlm",
                                title: "AI visual critic skipped on \(st.shot.shotID)",
                                detail: error.localizedDescription,
                                shotID: st.shot.shotID
                            ))
                        }
                    }
                    verdicts.append(verdict)
                    StudioLiveEvent.emitIfEnabled(.shotUpdate(
                        app: .video,
                        shotID: st.shot.shotID,
                        stage: verdict.shortLabel,
                        status: verdict.passed ? "ok" : "failed",
                        detail: verdict.details,
                        // A score is passed on only when the AI critic gave it.
                        score: verdict.judgesLooks ? verdict.score : nil
                    ))
                    if verdict.passed {
                        StudioLiveEvent.emitIfEnabled(.issue(
                            app: .video,
                            severity: .fixed,
                            category: "qa_pass",
                            title: verdict.judgesLooks ? "\(st.shot.shotID) passed the AI critic (\(verdict.score)/10)" : "\(st.shot.shotID) passed the file check",
                            detail: verdict.details,
                            shotID: st.shot.shotID
                        ))
                    } else {
                        StudioLiveEvent.emitIfEnabled(.issue(
                            app: .video,
                            severity: .error,
                            category: verdict.reason?.rawValue ?? "qa",
                            title: "\(verdict.judgesLooks ? "AI critic" : "File check") flagged \(st.shot.shotID): \(verdict.reason?.rawValue ?? "low_quality")\(verdict.judgesLooks ? " (\(verdict.score)/10)" : "")",
                            detail: verdict.details,
                            shotID: st.shot.shotID,
                            suggestedFix: verdict.suggestedFix
                        ))
                    }
                }

                let avgScore = verdicts.isEmpty ? 0.0 : Double(verdicts.map(\.score).reduce(0, +)) / Double(verdicts.count)
                let allPassed = !verdicts.isEmpty && verdicts.allSatisfy(\.passed)
                let reviewReport = ReviewReport(
                    projectID: projectID,
                    round: reviewRound,
                    passed: allPassed,
                    averageScore: avgScore,
                    minScoreThreshold: minScore,
                    vlmUsed: vlmActuallyUsed,
                    vlmModel: vlmActuallyUsed ? vlmModel : nil,
                    shots: verdicts
                )
                try AtomicIO.writeJSON(reviewReport, to: paths.reviewReportFile(projectID: projectID))
                reviewFailed = !allPassed

                if let firstFail = reviewReport.failedShots.first {
                    let fbURL = paths.feedbackFile(projectID: projectID)
                    if !fm.fileExists(atPath: fbURL.path) {
                        let previewRel = states.first(where: { $0.shot.shotID == firstFail.shotID })?.outputs.keyframe
                        try? AtomicIO.writeJSON(firstFail.toFeedback(projectID: projectID, previewPath: previewRel), to: fbURL)
                    }
                }
                print("REVIEW round=\(reviewRound) passed=\(reviewReport.passed) · \(reviewReport.plainSummary)")
                fflush(stdout)
                StudioLiveEvent.emitIfEnabled(.stage(
                    app: .video,
                    stage: "done",
                    title: reviewReport.passed
                        ? (reviewReport.vlmUsed ? "Render Finished · AI critic passed (\(String(format: "%.1f", avgScore))/10)" : "Render Finished · File check passed")
                        : "Render Finished · \(reviewReport.failedShots.count) Shot(s) Flagged",
                    detail: "\(reviewReport.passedCount)/\(reviewReport.shots.count) shots passed · \(String(format: "%.1f", totalWall))s",
                    progress: 1.0
                ))
            } else {
                StudioLiveEvent.emitIfEnabled(.stage(
                    app: .video,
                    stage: "done",
                    title: status == .complete ? "Render Complete" : "Render Finished (\(status.rawValue))",
                    detail: "\(String(format: "%.1f", totalWall))s",
                    progress: 1.0
                ))
            }

            if notify || hadFailure || reviewFailed {
                WakeSignal.post(target: .shakespeare, projectID: projectID)
            }
            if status == .failed { exit(1) }
        } catch {
            if !routeReportSaved {
                // The render stopped before its routes were saved: save what is known, with the reason.
                saveRouteReport(
                    status: plan.blocker != nil ? "blocked" : "failed",
                    finalVideo: nil,
                    error: error.localizedDescription
                )
            }
            StudioLiveEvent.emitIfEnabled(.issue(
                app: .video,
                severity: .error,
                category: "worker",
                title: "Video worker failed",
                detail: error.localizedDescription
            ))
            StudioLiveEvent.emitIfEnabled(.stage(
                app: .video,
                stage: "error",
                title: "Render Failed",
                detail: error.localizedDescription
            ))
            fputs("ERROR: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
