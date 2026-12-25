import Foundation
#if canImport(Darwin)
import Darwin
#endif

// Run diagnostics shared by the workers (which write them) and the apps (which show and copy them).
// Everything here is plain data plus a plain-text formatter, so it can be tested without a Mac.

// MARK: - Writing step

/// One writing try that did not give a usable result, saved with everything needed to see why.
public struct WriterAttemptReport: Codable, Equatable, Sendable {
    /// Which pass: `narration`, `shotlist` or `revise`.
    public var step: String
    /// 1-based try number within that pass.
    public var attempt: Int
    /// What went wrong: `blank_run`, `repeat_run`, `empty`, `cut_off`, `invalid_json`,
    /// `invalid_shotlist` or `backend_error`.
    public var outcome: String
    /// One plain sentence describing the failure.
    public var detail: String
    public var finishReason: String
    public var completionTokens: Int?
    public var blankRunChars: Int
    public var maxTokens: Int
    public var maxContextTokens: Int
    public var temperature: Double
    public var jsonForcing: Bool
    public var dryMultiplier: Double
    public var antislopEnabled: Bool
    public var kvBits: Int?
    public var promptCacheUsed: Bool
    public var backend: String
    public var systemPrompt: String
    public var prompt: String
    /// The reply exactly as the model gave it (long replies keep their head and tail).
    public var rawReply: String
    public var rawReplyChars: Int
    /// Validation errors, when the reply decoded but was not a valid shot list.
    public var errors: [String]
    public var createdAt: Date

    enum CodingKeys: String, CodingKey {
        case step
        case attempt
        case outcome
        case detail
        case finishReason = "finish_reason"
        case completionTokens = "completion_tokens"
        case blankRunChars = "blank_run_chars"
        case maxTokens = "max_tokens"
        case maxContextTokens = "max_context_tokens"
        case temperature
        case jsonForcing = "json_forcing"
        case dryMultiplier = "dry_multiplier"
        case antislopEnabled = "antislop_enabled"
        case kvBits = "kv_bits"
        case promptCacheUsed = "prompt_cache_used"
        case backend
        case systemPrompt = "system_prompt"
        case prompt
        case rawReply = "raw_reply"
        case rawReplyChars = "raw_reply_chars"
        case errors
        case createdAt = "created_at"
    }

    public static let maxStoredReplyChars = 24_000
    public static let maxStoredPromptChars = 12_000

    public init(
        step: String,
        attempt: Int,
        outcome: String,
        detail: String,
        reply: LLMReply?,
        options: GenerationOptions,
        backend: String,
        systemPrompt: String,
        prompt: String,
        errors: [String] = [],
        createdAt: Date = Date()
    ) {
        self.step = step
        self.attempt = attempt
        self.outcome = outcome
        self.detail = detail
        self.finishReason = reply?.finishReason.rawValue ?? "none"
        self.completionTokens = reply?.completionTokens
        self.blankRunChars = reply?.blankRunChars ?? 0
        self.maxTokens = options.maxTokens
        self.maxContextTokens = options.maxContextTokens
        self.temperature = options.temperature
        self.jsonForcing = options.jsonSchema != nil || options.gbnfGrammar != nil
        self.dryMultiplier = options.dryMultiplier
        self.antislopEnabled = options.antislopEnabled
        self.kvBits = options.kvBits
        self.promptCacheUsed = options.promptCacheKey != nil
        self.backend = backend
        self.systemPrompt = Self.headTail(systemPrompt, limit: Self.maxStoredPromptChars)
        self.prompt = Self.headTail(prompt, limit: Self.maxStoredPromptChars)
        let raw = reply?.text ?? ""
        self.rawReply = Self.headTail(raw, limit: Self.maxStoredReplyChars)
        self.rawReplyChars = raw.count
        self.errors = errors
        self.createdAt = createdAt
    }

    /// Keeps the first two thirds and the last third of an over-long text.
    public static func headTail(_ text: String, limit: Int) -> String {
        guard text.count > limit, limit > 64 else { return text }
        let head = (limit * 2) / 3
        let tail = limit - head
        return "\(text.prefix(head))\n… [\(text.count - limit) characters left out] …\n\(text.suffix(tail))"
    }
}

/// A place where the app stepped in for the model so the run could carry on.
public struct WriterFallback: Codable, Equatable, Sendable {
    /// The narration could not be written by the model; the user's own text was used.
    public static let narrationFromTopic = "narration_from_topic"
    /// The narration was longer than the clip allows and was shortened at a sentence end.
    public static let narrationTrimmed = "narration_trimmed"
    /// The model gave no usable shot list; the app built a plain one from the narration.
    public static let appBuiltShotlist = "app_built_shotlist"
    /// One shot's 3D code stayed invalid and was replaced by a simple default scene.
    public static let defaultScene = "default_scene"
    /// One shot had invalid fields that the app corrected itself.
    public static let shotFieldsFixed = "shot_fields_fixed"
    /// One shot could not be corrected and was rebuilt as a plain shot from its narration.
    public static let plainShot = "plain_shot"

    public var kind: String
    public var shotID: String?
    public var detail: String

    enum CodingKeys: String, CodingKey {
        case kind
        case shotID = "shot_id"
        case detail
    }

    public init(kind: String, shotID: String? = nil, detail: String) {
        self.kind = kind
        self.shotID = shotID
        self.detail = detail
    }

    /// Short plain-words label for the live view and the log.
    public var label: String {
        switch kind {
        case Self.narrationFromTopic: return "Narration taken from your own text"
        case Self.narrationTrimmed: return "Narration shortened to fit the clip"
        case Self.appBuiltShotlist: return "Shot list built by the app"
        case Self.defaultScene: return "Default 3D scene used"
        case Self.shotFieldsFixed: return "Shot details corrected by the app"
        case Self.plainShot: return "Shot rebuilt by the app"
        default: return kind
        }
    }
}

/// Summary of one `shakespeare-worker generate` run, saved next to the shot list.
public struct WriterRunReport: Codable, Equatable, Sendable {
    public var schemaVersion: String
    public var projectID: String
    /// `ok`, `ok_with_fallbacks` or `failed`.
    public var status: String
    public var error: String?
    public var backend: String
    public var model: String
    public var durationSec: Double
    public var usedShortPath: Bool
    public var llmCalls: Int
    public var wallSec: Double
    public var memoryCapGB: Double
    public var runtime: RuntimeSettings
    public var libraryVersions: [String: String]
    public var shotCount: Int
    public var fallbacks: [WriterFallback]
    public var failedAttempts: [WriterAttemptReport]
    public var createdAt: Date

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case projectID = "project_id"
        case status
        case error
        case backend
        case model
        case durationSec = "duration_sec"
        case usedShortPath = "used_short_path"
        case llmCalls = "llm_calls"
        case wallSec = "wall_sec"
        case memoryCapGB = "memory_cap_gb"
        case runtime
        case libraryVersions = "library_versions"
        case shotCount = "shot_count"
        case fallbacks
        case failedAttempts = "failed_attempts"
        case createdAt = "created_at"
    }

    public init(
        schemaVersion: String = "1.0",
        projectID: String,
        status: String,
        error: String? = nil,
        backend: String,
        model: String,
        durationSec: Double,
        usedShortPath: Bool,
        llmCalls: Int,
        wallSec: Double,
        memoryCapGB: Double,
        runtime: RuntimeSettings,
        libraryVersions: [String: String] = [:],
        shotCount: Int,
        fallbacks: [WriterFallback] = [],
        failedAttempts: [WriterAttemptReport] = [],
        createdAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.projectID = projectID
        self.status = status
        self.error = error
        self.backend = backend
        self.model = model
        self.durationSec = durationSec
        self.usedShortPath = usedShortPath
        self.llmCalls = llmCalls
        self.wallSec = (wallSec * 10).rounded() / 10
        self.memoryCapGB = memoryCapGB
        self.runtime = runtime
        self.libraryVersions = libraryVersions
        self.shotCount = shotCount
        self.fallbacks = fallbacks
        self.failedAttempts = failedAttempts
        self.createdAt = createdAt
    }
}

// MARK: - Render step

/// The steps of a render, in the order they run.
public enum RenderStep: String, Codable, Equatable, Sendable, CaseIterable {
    case scene
    case guide
    case picture
    case motion
    case final
    case voice
    case review

    /// Plain-words name used in log lines and the report.
    public var label: String {
        switch self {
        case .scene: return "3D scene"
        case .guide: return "guide images"
        case .picture: return "picture"
        case .motion: return "motion"
        case .final: return "final video"
        case .voice: return "voice"
        case .review: return "review"
        }
    }
}

/// Ids of the routes a render step can take. Plain strings so the saved report stays readable.
public enum RenderRouteID {
    public static let sculta = "sculta"
    public static let defaultScene = "default-scene"
    public static let noScene = "no-3d-scene"
    public static let graphicsChip = "graphics-chip"
    public static let placeholder = "placeholder"
    public static let mflux = "mflux"
    public static let mfluxDepth = "mflux-depth"
    public static let mfluxOutline = "mflux-outline"
    public static let cloud = "cloud"
    public static let plainRender = "plain-3d-render"
    public static let zoom = "ffmpeg-zoom"
    public static let stillFrame = "still-frame"
    public static let videoAI = "video-ai"
    public static let ffmpeg = "ffmpeg"
    public static let elevenLabs = "elevenlabs"
    public static let reportOnly = "report-only"
    public static let mock = "mock"
    public static let cached = "cached"
    public static let off = "off"
    public static let none = "none"

    /// Plain-words name of a route id, for one-line summaries.
    public static func label(_ id: String) -> String {
        switch id {
        case sculta: return "sculta"
        case defaultScene: return "default scene"
        case noScene: return "no 3D scene"
        case graphicsChip: return "graphics chip"
        case placeholder: return "placeholder images"
        case mflux, mfluxDepth: return "FLUX.1 depth tool"
        case mfluxOutline: return "FLUX.1 outline tool"
        case cloud: return "cloud"
        case plainRender: return "plain 3D render"
        case zoom: return "slow zoom"
        case stillFrame: return "still picture"
        case videoAI: return "video AI"
        case ffmpeg: return "FFmpeg"
        case elevenLabs: return "ElevenLabs"
        case reportOnly: return "report only"
        case mock: return "mock"
        case cached: return "kept from the last render"
        case off: return "off"
        case Self.none: return "not possible"
        default: return id
        }
    }
}

/// Which route one render step takes, decided before the render starts.
public struct RenderRoute: Codable, Equatable, Sendable {
    public var step: RenderStep
    public var route: String
    /// One plain sentence: what is used and, for a fallback, why.
    public var detail: String
    /// True when this is not the route the settings asked for.
    public var isFallback: Bool

    enum CodingKeys: String, CodingKey {
        case step
        case route
        case detail
        case isFallback = "is_fallback"
    }

    public init(step: RenderStep, route: String, detail: String, isFallback: Bool = false) {
        self.step = step
        self.route = route
        self.detail = detail
        self.isFallback = isFallback
    }

    /// The single log line for this step.
    public var logLine: String {
        "[route] \(step.label): \(isFallback ? "FALLBACK - " : "")\(detail)"
    }
}

/// What the render was asked to do (after settings and command-line flags are combined).
public struct RenderRequest: Codable, Equatable, Sendable {
    /// `local`, `cloud` or `mock`.
    public var textureMode: String
    public var textureLocalModel: String
    public var textureCloudModel: String
    /// `local`, `cloud` or `mock`.
    public var videoMode: String
    /// `still-zoom` or the id of a local video model.
    public var videoLocalModel: String
    public var videoCloudModel: String
    public var upscale2x: Bool
    public var voiceover: Bool
    public var review: Bool
    public var memoryCapGB: Double

    enum CodingKeys: String, CodingKey {
        case textureMode = "texture_mode"
        case textureLocalModel = "texture_local_model"
        case textureCloudModel = "texture_cloud_model"
        case videoMode = "video_mode"
        case videoLocalModel = "video_local_model"
        case videoCloudModel = "video_cloud_model"
        case upscale2x = "upscale_2x"
        case voiceover
        case review
        case memoryCapGB = "memory_cap_gb"
    }

    public init(
        textureMode: String,
        textureLocalModel: String = StudioModelCatalog.defaultLocalTextureModelID,
        textureCloudModel: String = "",
        videoMode: String,
        videoLocalModel: String = StudioModelCatalog.stillZoomVideoModelID,
        videoCloudModel: String = "",
        upscale2x: Bool = true,
        voiceover: Bool = false,
        review: Bool = true,
        memoryCapGB: Double = 36
    ) {
        self.textureMode = textureMode.lowercased()
        self.textureLocalModel = textureLocalModel
        self.textureCloudModel = textureCloudModel
        self.videoMode = videoMode.lowercased()
        self.videoLocalModel = videoLocalModel
        self.videoCloudModel = videoCloudModel
        self.upscale2x = upscale2x
        self.voiceover = voiceover
        self.review = review
        self.memoryCapGB = memoryCapGB
    }

    /// True when neither the picture nor the motion step uses a real tool.
    public var isMock: Bool { textureMode == "mock" && videoMode == "mock" }

    /// True when the local motion choice is the zoom route (no video AI asked for).
    public var wantsZoomOnly: Bool {
        videoLocalModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == StudioModelCatalog.stillZoomVideoModelID
    }

    /// True when the motion step is asked to run a video AI model on this Mac.
    public var wantsLocalVideoAI: Bool {
        videoMode == "local" && !wantsZoomOnly
    }
}

/// What is really installed on this Mac, checked before the render starts.
public struct RenderEnvironment: Codable, Equatable, Sendable {
    public var scultaPath: String?
    public var scultaVersion: String?
    public var ffmpegPath: String?
    public var ffmpegVersion: String?
    public var ffprobePath: String?
    /// Name of the graphics chip the worker can draw with, or nil when it has none.
    public var graphicsDevice: String?
    /// Python of the picture tool's environment, when it exists and can be run.
    public var mfluxPython: String?
    public var mfluxVersion: String?
    /// The app's picture helper script, when found.
    public var mfluxHelper: String?
    /// True when the pre-packed weights of the chosen local picture model are complete on disk.
    public var pictureModelDownloaded: Bool
    /// True when the model the outline tool needs is on disk as well.
    public var outlineModelDownloaded: Bool
    /// Python of the video environment (`venvs/video`), when it exists and has the video
    /// program (ltx-2-mlx) in it. Checked only when a local AI video model is asked for.
    public var videoPython: String?
    /// Version of the video program (ltx-2-mlx) in that environment.
    public var videoProgramVersion: String?
    /// The app's video helper script, when found.
    public var videoHelper: String?
    /// True when the chosen local video model and its text encoder are complete on disk.
    public var videoModelDownloaded: Bool
    /// What is missing of the video model's files, as the start of a plain sentence
    /// ("the video model ... is not downloaded"). Nil when nothing is missing.
    public var videoProblem: String?
    /// True when a key for the cloud picture/video service is saved.
    public var cloudKeyPresent: Bool

    enum CodingKeys: String, CodingKey {
        case scultaPath = "sculta_path"
        case scultaVersion = "sculta_version"
        case ffmpegPath = "ffmpeg_path"
        case ffmpegVersion = "ffmpeg_version"
        case ffprobePath = "ffprobe_path"
        case graphicsDevice = "graphics_device"
        case mfluxPython = "mflux_python"
        case mfluxVersion = "mflux_version"
        case mfluxHelper = "mflux_helper"
        case pictureModelDownloaded = "picture_model_downloaded"
        case outlineModelDownloaded = "outline_model_downloaded"
        case videoPython = "video_python"
        case videoProgramVersion = "video_program_version"
        case videoHelper = "video_helper"
        case videoModelDownloaded = "video_model_downloaded"
        case videoProblem = "video_problem"
        case cloudKeyPresent = "cloud_key_present"
    }

    public init(
        scultaPath: String? = nil,
        scultaVersion: String? = nil,
        ffmpegPath: String? = nil,
        ffmpegVersion: String? = nil,
        ffprobePath: String? = nil,
        graphicsDevice: String? = nil,
        mfluxPython: String? = nil,
        mfluxVersion: String? = nil,
        mfluxHelper: String? = nil,
        pictureModelDownloaded: Bool = false,
        outlineModelDownloaded: Bool = false,
        videoPython: String? = nil,
        videoProgramVersion: String? = nil,
        videoHelper: String? = nil,
        videoModelDownloaded: Bool = false,
        videoProblem: String? = nil,
        cloudKeyPresent: Bool = false
    ) {
        self.scultaPath = scultaPath
        self.scultaVersion = scultaVersion
        self.ffmpegPath = ffmpegPath
        self.ffmpegVersion = ffmpegVersion
        self.ffprobePath = ffprobePath
        self.graphicsDevice = graphicsDevice
        self.mfluxPython = mfluxPython
        self.mfluxVersion = mfluxVersion
        self.mfluxHelper = mfluxHelper
        self.pictureModelDownloaded = pictureModelDownloaded
        self.outlineModelDownloaded = outlineModelDownloaded
        self.videoPython = videoPython
        self.videoProgramVersion = videoProgramVersion
        self.videoHelper = videoHelper
        self.videoModelDownloaded = videoModelDownloaded
        self.videoProblem = videoProblem
        self.cloudKeyPresent = cloudKeyPresent
    }

    /// Reads a saved report. Every field is optional on disk, so a report written by an older
    /// build (which did not have the video fields) still opens.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scultaPath = try c.decodeIfPresent(String.self, forKey: .scultaPath)
        scultaVersion = try c.decodeIfPresent(String.self, forKey: .scultaVersion)
        ffmpegPath = try c.decodeIfPresent(String.self, forKey: .ffmpegPath)
        ffmpegVersion = try c.decodeIfPresent(String.self, forKey: .ffmpegVersion)
        ffprobePath = try c.decodeIfPresent(String.self, forKey: .ffprobePath)
        graphicsDevice = try c.decodeIfPresent(String.self, forKey: .graphicsDevice)
        mfluxPython = try c.decodeIfPresent(String.self, forKey: .mfluxPython)
        mfluxVersion = try c.decodeIfPresent(String.self, forKey: .mfluxVersion)
        mfluxHelper = try c.decodeIfPresent(String.self, forKey: .mfluxHelper)
        pictureModelDownloaded = try c.decodeIfPresent(Bool.self, forKey: .pictureModelDownloaded) ?? false
        outlineModelDownloaded = try c.decodeIfPresent(Bool.self, forKey: .outlineModelDownloaded) ?? false
        videoPython = try c.decodeIfPresent(String.self, forKey: .videoPython)
        videoProgramVersion = try c.decodeIfPresent(String.self, forKey: .videoProgramVersion)
        videoHelper = try c.decodeIfPresent(String.self, forKey: .videoHelper)
        videoModelDownloaded = try c.decodeIfPresent(Bool.self, forKey: .videoModelDownloaded) ?? false
        videoProblem = try c.decodeIfPresent(String.self, forKey: .videoProblem)
        cloudKeyPresent = try c.decodeIfPresent(Bool.self, forKey: .cloudKeyPresent) ?? false
    }

    /// One short line listing each tool and whether it was found. The video program and the
    /// video model are listed only when `request` asks for a local AI video model: with the
    /// zoom route nothing looks for them, and "missing" would read like a fault.
    public func toolSummary(for request: RenderRequest? = nil) -> String {
        func item(_ name: String, _ found: Bool, _ extra: String?) -> String {
            let tail = (extra?.isEmpty == false) ? " \(extra!)" : ""
            return found ? "\(name)\(tail): found" : "\(name): missing"
        }
        var items = [
            item("sculta", scultaPath != nil, scultaVersion),
            item("FFmpeg", ffmpegPath != nil, ffmpegVersion),
            item("ffprobe", ffprobePath != nil, nil),
            item("graphics chip", graphicsDevice != nil, graphicsDevice.map { "(\($0))" }),
            item("picture tool (mflux)", mfluxPython != nil, mfluxVersion),
            "picture model: \(pictureModelDownloaded ? "downloaded" : "not downloaded")"
        ]
        if let request, request.wantsLocalVideoAI {
            items.append(item("video program (ltx-2-mlx)", videoPython != nil, videoProgramVersion))
            items.append("video model: \(videoModelDownloaded ? "downloaded" : "not downloaded")")
        }
        return items.joined(separator: " · ")
    }
}

/// The routes every step will take, plus the one thing that can stop a render before it starts.
public struct RenderPlan: Codable, Equatable, Sendable {
    public var routes: [RenderRoute]
    /// Set when no video can be made at all. The render stops with this one line.
    public var blocker: String?

    public init(routes: [RenderRoute], blocker: String? = nil) {
        self.routes = routes
        self.blocker = blocker
    }

    public func route(_ step: RenderStep) -> RenderRoute? {
        routes.first(where: { $0.step == step })
    }

    /// Route id of a step (`none` when the plan has no entry for it).
    public func routeID(_ step: RenderStep) -> String {
        route(step)?.route ?? RenderRouteID.none
    }

    public var fallbackCount: Int { routes.filter(\.isFallback).count }
}

/// Decides, from what is installed, which route each render step takes. No side effects.
public enum RenderPlanner {
    public static let missingFFmpegMessage =
        "FFmpeg is not installed, so no video can be made. Open Studio Hub, go to Apps and click Install FFmpeg."

    public static func plan(request: RenderRequest, environment env: RenderEnvironment) -> RenderPlan {
        var routes: [RenderRoute] = []
        var blocker: String?
        let hasSculta = env.scultaPath != nil
        let hasFFmpeg = env.ffmpegPath != nil
        let mock = request.isMock

        // 1. 3D scene
        if hasSculta {
            routes.append(RenderRoute(
                step: .scene,
                route: RenderRouteID.sculta,
                detail: "built by sculta\(env.scultaVersion.map { " \($0)" } ?? "")"
            ))
        } else if mock {
            routes.append(RenderRoute(step: .scene, route: RenderRouteID.placeholder, detail: "mock mode without sculta: no 3D scene is built"))
        } else {
            routes.append(RenderRoute(
                step: .scene,
                route: RenderRouteID.noScene,
                detail: "sculta is not installed, so no 3D scene can be built and each shot gets a plain placeholder picture. Apps > Install Runtime adds it.",
                isFallback: true
            ))
        }

        // 2. Guide images (depth and outline)
        if !hasSculta {
            routes.append(RenderRoute(
                step: .guide,
                route: RenderRouteID.placeholder,
                detail: "placeholder images (there is no 3D scene to draw from)",
                isFallback: !mock
            ))
        } else if let device = env.graphicsDevice {
            routes.append(RenderRoute(
                step: .guide,
                route: RenderRouteID.graphicsChip,
                detail: "depth and outline images drawn by the Mac's graphics chip (\(device))"
            ))
        } else {
            routes.append(RenderRoute(
                step: .guide,
                route: RenderRouteID.placeholder,
                detail: mock
                    ? "mock mode: placeholder images (no graphics chip available here)"
                    : "the graphics chip is not available to the worker, so placeholder guide images are used",
                isFallback: !mock
            ))
        }

        // 3. Picture
        switch request.textureMode {
        case "mock":
            routes.append(RenderRoute(step: .picture, route: RenderRouteID.mock, detail: "mock mode: the guide image is used as the picture"))
        case "cloud":
            if env.cloudKeyPresent {
                routes.append(RenderRoute(step: .picture, route: RenderRouteID.cloud, detail: "painted in the cloud by fal.ai (\(request.textureCloudModel))"))
            } else {
                routes.append(RenderRoute(
                    step: .picture,
                    route: RenderRouteID.plainRender,
                    detail: "no fal.ai key is saved under Keys, so the plain 3D render is used as the picture",
                    isFallback: true
                ))
            }
        default:
            let spec = StudioModelCatalog.localPictureSpec(for: request.textureLocalModel)
            let usedSpec = spec ?? StudioModelCatalog.localPictureSpec(for: StudioModelCatalog.defaultLocalTextureModelID)
            let repo = usedSpec?.repoID ?? "the FLUX.1 depth model"
            if env.mfluxPython == nil {
                routes.append(RenderRoute(
                    step: .picture,
                    route: RenderRouteID.plainRender,
                    detail: "the picture tool (mflux) is not installed, so the plain 3D render is used as the picture. Apps > Install Runtime adds it.",
                    isFallback: true
                ))
            } else if env.mfluxHelper == nil {
                routes.append(RenderRoute(
                    step: .picture,
                    route: RenderRouteID.plainRender,
                    detail: "the app's picture helper (mflux_texture.py) was not found, so the plain 3D render is used as the picture. Re-copy the app from the DMG.",
                    isFallback: true
                ))
            } else if !env.pictureModelDownloaded {
                routes.append(RenderRoute(
                    step: .picture,
                    route: RenderRouteID.plainRender,
                    detail: "the picture model is not downloaded yet, so the plain 3D render is used as the picture. Models > Image / Style Painter > Download gets it (\(repo)).",
                    isFallback: true
                ))
            } else {
                let bits = usedSpec.map { "\($0.quantize)-bit" } ?? "8-bit"
                let version = env.mfluxVersion.map { " \($0)" } ?? ""
                let outline = env.outlineModelDownloaded
                    ? "outline styles use its outline tool"
                    : "outline styles also use the depth tool (the outline tool's model is not downloaded)"
                let swapped = spec == nil
                    ? " \(request.textureLocalModel) has no working route yet, so FLUX.1 Depth is used instead."
                    : ""
                routes.append(RenderRoute(
                    step: .picture,
                    route: RenderRouteID.mflux,
                    detail: "painted by FLUX.1 through mflux\(version) (depth tool, \(bits)); \(outline).\(swapped)",
                    isFallback: spec == nil
                ))
            }
        }

        // 4. Motion
        switch request.videoMode {
        case "mock":
            routes.append(RenderRoute(step: .motion, route: RenderRouteID.mock, detail: "mock mode: a very short still clip per shot"))
        case "cloud":
            if env.cloudKeyPresent {
                routes.append(RenderRoute(step: .motion, route: RenderRouteID.cloud, detail: "made in the cloud by fal.ai (\(request.videoCloudModel))"))
            } else {
                routes.append(RenderRoute(
                    step: .motion,
                    route: RenderRouteID.zoom,
                    detail: "no fal.ai key is saved under Keys, so every shot gets the slow zoom on its picture (FFmpeg)",
                    isFallback: true
                ))
            }
        default:
            let zoomInstead = "so every shot gets the slow zoom on its picture (FFmpeg)"
            if request.wantsZoomOnly {
                routes.append(RenderRoute(step: .motion, route: RenderRouteID.zoom, detail: "slow zoom on each picture (FFmpeg); no video AI is used"))
            } else if let video = StudioModelCatalog.localVideoSpec(for: request.videoLocalModel) {
                if env.videoPython == nil {
                    routes.append(RenderRoute(
                        step: .motion,
                        route: RenderRouteID.zoom,
                        detail: "the video program (ltx-2-mlx) is not installed, \(zoomInstead). Apps > Install Runtime adds it.",
                        isFallback: true
                    ))
                } else if env.videoHelper == nil {
                    routes.append(RenderRoute(
                        step: .motion,
                        route: RenderRouteID.zoom,
                        detail: "the app's video helper (ltx_video.py) was not found, \(zoomInstead). Re-copy the app from the DMG.",
                        isFallback: true
                    ))
                } else if !env.videoModelDownloaded {
                    let what = env.videoProblem ?? "the video model is not completely downloaded"
                    routes.append(RenderRoute(
                        step: .motion,
                        route: RenderRouteID.zoom,
                        detail: "\(what), \(zoomInstead). Models > Video > Download gets it.",
                        isFallback: true
                    ))
                } else {
                    let version = env.videoProgramVersion.map { " \($0)" } ?? ""
                    routes.append(RenderRoute(
                        step: .motion,
                        route: RenderRouteID.videoAI,
                        detail: "\(video.label) through ltx-2-mlx\(version): one AI clip per shot, starting from its picture; a shot whose clip fails gets the slow zoom instead"
                    ))
                }
            } else {
                routes.append(RenderRoute(
                    step: .motion,
                    route: RenderRouteID.zoom,
                    detail: "\(request.videoLocalModel) has no working video program yet, \(zoomInstead)",
                    isFallback: true
                ))
            }
        }

        // 5. Final video
        if hasFFmpeg {
            let version = env.ffmpegVersion.map { " \($0)" } ?? ""
            routes.append(RenderRoute(
                step: .final,
                route: RenderRouteID.ffmpeg,
                detail: "FFmpeg\(version) joins the clips into final.mp4\(request.upscale2x ? ", with the 2x upscale" : "")"
            ))
        } else if mock {
            routes.append(RenderRoute(step: .final, route: RenderRouteID.mock, detail: "mock mode without FFmpeg: placeholder files, not a playable video"))
        } else {
            blocker = missingFFmpegMessage
            routes.append(RenderRoute(step: .final, route: RenderRouteID.none, detail: missingFFmpegMessage, isFallback: true))
        }

        // 6. Voice and review
        routes.append(RenderRoute(
            step: .voice,
            route: request.voiceover ? RenderRouteID.elevenLabs : RenderRouteID.off,
            detail: request.voiceover ? "ElevenLabs voiceover, added to each clip" : "off (silent video)"
        ))
        routes.append(RenderRoute(
            step: .review,
            route: request.review ? RenderRouteID.reportOnly : RenderRouteID.off,
            detail: request.review ? "each clip is checked and the result reported; nothing is rewritten or re-rendered" : "off"
        ))
        return RenderPlan(routes: routes, blocker: blocker)
    }
}

/// A place where a render step fell back while running (the plan's route did not work out).
public struct RenderFallback: Codable, Equatable, Sendable {
    public var step: RenderStep
    public var shotID: String?
    /// One plain sentence: what failed and what was used instead.
    public var detail: String
    /// The last lines the failing tool printed, when there are any.
    public var toolOutput: String?

    enum CodingKeys: String, CodingKey {
        case step
        case shotID = "shot_id"
        case detail
        case toolOutput = "tool_output"
    }

    public static let maxToolOutputChars = 1_600

    public init(step: RenderStep, shotID: String? = nil, detail: String, toolOutput: String? = nil) {
        self.step = step
        self.shotID = shotID
        self.detail = detail
        let trimmed = toolOutput?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            self.toolOutput = trimmed.count > Self.maxToolOutputChars ? "… " + String(trimmed.suffix(Self.maxToolOutputChars)) : trimmed
        } else {
            self.toolOutput = nil
        }
    }

    /// The single log line for this fallback.
    public var logLine: String {
        "[fallback] \(step.label)\(shotID.map { " (\($0))" } ?? ""): \(detail)"
    }
}

/// The routes one shot really took.
public struct ShotRouteRecord: Codable, Equatable, Sendable {
    public var shotID: String
    public var scene: String
    public var guide: String
    public var picture: String
    public var motion: String
    /// `ok`, `failed` or `skipped`.
    public var status: String

    enum CodingKeys: String, CodingKey {
        case shotID = "shot_id"
        case scene
        case guide
        case picture
        case motion
        case status
    }

    public init(
        shotID: String,
        scene: String = RenderRouteID.none,
        guide: String = RenderRouteID.none,
        picture: String = RenderRouteID.none,
        motion: String = RenderRouteID.none,
        status: String = "ok"
    ) {
        self.shotID = shotID
        self.scene = scene
        self.guide = guide
        self.picture = picture
        self.motion = motion
        self.status = status
    }
}

/// Saved by the video worker next to the render report: what was installed, which route each
/// step was meant to take, and which routes each shot really took.
public struct RenderRouteReport: Codable, Equatable, Sendable {
    public var schemaVersion: String
    public var projectID: String
    public var request: RenderRequest
    public var environment: RenderEnvironment
    public var planned: [RenderRoute]
    public var shots: [ShotRouteRecord]
    public var fallbacks: [RenderFallback]
    /// `complete`, `partial`, `failed` or `blocked`.
    public var status: String
    public var finalVideo: String?
    public var error: String?
    public var wallSec: Double
    public var createdAt: Date

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case projectID = "project_id"
        case request
        case environment
        case planned
        case shots
        case fallbacks
        case status
        case finalVideo = "final_video"
        case error
        case wallSec = "wall_sec"
        case createdAt = "created_at"
    }

    public init(
        schemaVersion: String = "1.0",
        projectID: String,
        request: RenderRequest,
        environment: RenderEnvironment,
        planned: [RenderRoute],
        shots: [ShotRouteRecord] = [],
        fallbacks: [RenderFallback] = [],
        status: String,
        finalVideo: String? = nil,
        error: String? = nil,
        wallSec: Double = 0,
        createdAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.projectID = projectID
        self.request = request
        self.environment = environment
        self.planned = planned
        self.shots = shots
        self.fallbacks = fallbacks
        self.status = status
        self.finalVideo = finalVideo
        self.error = error
        self.wallSec = (wallSec * 10).rounded() / 10
        self.createdAt = createdAt
    }
}

// MARK: - Copy report

/// Everything the Copy report button puts on the clipboard, gathered by the app.
public struct RunReportInput: Sendable {
    /// Build stamp of the app (commit and date), when the app has one.
    public var build: String?
    /// One line about the Mac: system version, chip, memory.
    public var system: String?
    public var projectID: String
    public var title: String
    public var topic: String
    public var durationSec: Double
    public var style: String
    public var settings: StudioSettings?
    /// One line saying how the run ended.
    public var outcome: String
    public var writer: WriterRunReport?
    public var routes: RenderRouteReport?
    public var render: RenderReport?
    public var review: ReviewReport?
    public var logTail: [String]
    /// Log lines that say how a step was set up or why it changed course, from anywhere in the log.
    public var logNotes: [String]

    public init(
        build: String? = nil,
        system: String? = nil,
        projectID: String,
        title: String = "",
        topic: String = "",
        durationSec: Double = 0,
        style: String = "",
        settings: StudioSettings? = nil,
        outcome: String,
        writer: WriterRunReport? = nil,
        routes: RenderRouteReport? = nil,
        render: RenderReport? = nil,
        review: ReviewReport? = nil,
        logTail: [String] = [],
        logNotes: [String] = []
    ) {
        self.build = build
        self.system = system
        self.projectID = projectID
        self.title = title
        self.topic = topic
        self.durationSec = durationSec
        self.style = style
        self.settings = settings
        self.outcome = outcome
        self.writer = writer
        self.routes = routes
        self.render = render
        self.review = review
        self.logTail = logTail
        self.logNotes = logNotes
    }
}

/// Turns the saved run diagnostics into one plain-text report that can be pasted into a chat.
public enum RunReportFormatter {
    /// Characters of a failed reply shown per try (the full reply stays in `writer_report.json`).
    public static let replySnippetChars = 700
    public static let maxLogLines = 60
    public static let maxLogNotes = 40
    public static let maxFailedTries = 6

    public static func text(_ input: RunReportInput) -> String {
        var out: [String] = []
        out.append("=== Studio run report ===")
        out.append("Build: \(nonEmpty(input.build) ?? "unknown (not a packaged build)")")
        if let system = nonEmpty(input.system) { out.append("Mac: \(system)") }
        var project = "Project: \(input.projectID)"
        if let title = nonEmpty(input.title) { project += " · \"\(oneLine(title, limit: 80))\"" }
        if input.durationSec > 0 { project += " · \(trimNumber(input.durationSec)) s" }
        if let style = nonEmpty(input.style) { project += " · style \(style)" }
        out.append(project)
        if let topic = nonEmpty(input.topic) { out.append("Topic: \(oneLine(topic, limit: 240))") }
        out.append("Result: \(oneLine(input.outcome, limit: 400))")

        if let settings = input.settings {
            out.append("")
            out.append("-- Settings --")
            out.append(contentsOf: settingsLines(settings))
        }

        out.append("")
        out.append("-- Writing step --")
        if let writer = input.writer {
            out.append(contentsOf: writerLines(writer))
        } else {
            out.append("No writing report was saved for this run.")
        }

        out.append("")
        out.append("-- Render step --")
        if input.routes == nil && input.render == nil {
            out.append("The render step did not run (or saved no report).")
        }
        if let routes = input.routes {
            out.append(contentsOf: routeLines(routes))
        }
        if let render = input.render {
            out.append(contentsOf: renderLines(render, routes: input.routes))
        }
        if let review = input.review {
            out.append(contentsOf: reviewLines(review))
        }

        if !input.logNotes.isEmpty {
            out.append("")
            out.append("-- Notes from the log --")
            for line in input.logNotes.prefix(maxLogNotes) {
                out.append(oneLine(line, limit: 300))
            }
            if input.logNotes.count > maxLogNotes {
                out.append("(+\(input.logNotes.count - maxLogNotes) more notes in the full log)")
            }
        }

        if !input.logTail.isEmpty {
            out.append("")
            out.append("-- Last log lines --")
            for line in input.logTail.suffix(maxLogLines) {
                out.append(oneLine(line, limit: 300))
            }
        }
        out.append("=== end of report ===")
        return out.joined(separator: "\n")
    }

    // MARK: Sections

    static func settingsLines(_ s: StudioSettings) -> [String] {
        func stage(_ name: String, _ c: StageConfig) -> String {
            switch c.mode {
            case .local: return "\(name): Local · \(c.localModel)"
            case .cloud: return "\(name): Cloud · \(c.cloudProvider ?? "?") · \(c.cloudModel ?? "?")"
            case .server: return "\(name): Server · \(c.serverURL ?? "?") · \(c.serverModel ?? "?")"
            }
        }
        func onOff(_ value: Bool) -> String { value ? "on" : "off" }
        let r = s.runtime
        return [
            stage("Writer", s.stages.script),
            stage("Picture", s.stages.texture),
            stage("Motion", s.stages.video),
            "Memory limit: \(s.ramCapGB) GB",
            "Writing extras: avoid-repeating \(onOff(r.dry)) · cliché filter \(onOff(r.antislop)) · prompt memory \(onOff(r.promptCache)) · memory compression \(onOff(r.kv8)) · JSON forcing \(onOff(r.xgrammar))",
            "Auto-check: \(onOff(s.review.autoReview)) (reports only) · AI visual critic \(onOff(s.review.vlmReviewEnabled)) · Voiceover \(onOff(s.audio.isElevenLabsEnabled)) · 2x upscale \(onOff(r.upscale2x))"
        ]
    }

    static func writerLines(_ w: WriterRunReport) -> [String] {
        var out: [String] = []
        out.append("Status: \(w.status) · \(w.llmCalls) model call\(w.llmCalls == 1 ? "" : "s") · \(trimNumber(w.wallSec)) s · \(w.usedShortPath ? "short path" : "long path") · \(w.shotCount) shot\(w.shotCount == 1 ? "" : "s")")
        out.append("Model: \(w.model) (\(w.backend)) · memory limit \(trimNumber(w.memoryCapGB)) GB")
        if !w.libraryVersions.isEmpty {
            let libs = w.libraryVersions.sorted(by: { $0.key < $1.key }).map { "\($0.key) \($0.value)" }.joined(separator: ", ")
            out.append("Libraries: \(libs)")
        }
        if let error = nonEmpty(w.error) {
            out.append("Error: \(oneLine(error, limit: 400))")
        }
        if w.fallbacks.isEmpty {
            out.append("App stepped in: no")
        } else {
            out.append("App stepped in (\(w.fallbacks.count)):")
            for f in w.fallbacks {
                out.append("  - \(f.label)\(f.shotID.map { " (\($0))" } ?? ""): \(oneLine(f.detail, limit: 320))")
            }
        }
        if w.failedAttempts.isEmpty {
            out.append("Failed tries: none")
        } else {
            out.append("Failed tries (\(w.failedAttempts.count)):")
            for (i, a) in w.failedAttempts.prefix(maxFailedTries).enumerated() {
                var head = "  \(i + 1). \(a.step) try \(a.attempt): \(a.outcome)"
                head += " · JSON forcing \(a.jsonForcing ? "on" : "off") · limit \(a.maxTokens) tokens · ended: \(a.finishReason)"
                if let tokens = a.completionTokens { head += " after \(tokens) tokens" }
                out.append(head)
                out.append("     \(oneLine(a.detail, limit: 320))")
                for err in a.errors.prefix(4) {
                    out.append("     check: \(oneLine(err, limit: 240))")
                }
                if a.errors.count > 4 { out.append("     (+\(a.errors.count - 4) more checks failed)") }
                if a.rawReplyChars > 0 {
                    out.append("     reply (\(a.rawReplyChars) chars): \(visibleSnippet(a.rawReply, limit: replySnippetChars))")
                } else {
                    out.append("     reply: none")
                }
            }
            if w.failedAttempts.count > maxFailedTries {
                out.append("  (+\(w.failedAttempts.count - maxFailedTries) more; all of them are in diagnostics/writer_report.json)")
            }
        }
        return out
    }

    static func routeLines(_ r: RenderRouteReport) -> [String] {
        var out: [String] = []
        out.append("Installed: \(r.environment.toolSummary(for: r.request))")
        out.append("Planned routes:")
        for route in r.planned {
            out.append("  \(route.step.label): \(route.isFallback ? "FALLBACK - " : "")\(oneLine(route.detail, limit: 300))")
        }
        if r.fallbacks.isEmpty {
            out.append("Fell back while running: no")
        } else {
            out.append("Fell back while running (\(r.fallbacks.count)):")
            for f in r.fallbacks {
                out.append("  - \(f.step.label)\(f.shotID.map { " (\($0))" } ?? ""): \(oneLine(f.detail, limit: 320))")
                if let tool = f.toolOutput {
                    for line in tool.split(whereSeparator: { $0.isNewline }).suffix(8) {
                        out.append("      | \(oneLine(String(line), limit: 220))")
                    }
                }
            }
        }
        if !r.shots.isEmpty {
            out.append("Shots:")
            for s in r.shots {
                out.append("  \(s.shotID): \(s.status) · scene \(s.scene) · guide \(s.guide) · picture \(s.picture) · motion \(s.motion)")
            }
        }
        if let error = nonEmpty(r.error) {
            out.append("Render error: \(oneLine(error, limit: 400))")
        }
        return out
    }

    static func renderLines(_ render: RenderReport, routes: RenderRouteReport?) -> [String] {
        var out: [String] = []
        var line = "Render status: \(render.status.rawValue)"
        if let wall = render.totalWallSec { line += " · \(trimNumber(wall)) s" }
        if let final = render.finalVideoPath { line += " · \(final)" } else { line += " · no final video" }
        out.append(line)
        for shot in render.shots where shot.status == .failed {
            out.append("  \(shot.shotID) failed: \(oneLine(shot.error ?? "no reason recorded", limit: 320))")
        }
        if routes == nil {
            for shot in render.shots where shot.status == .ok {
                out.append("  \(shot.shotID): ok · \(shot.engineUsed ?? "?")")
            }
        }
        return out
    }

    static func reviewLines(_ review: ReviewReport) -> [String] {
        var out: [String] = []
        // "Reports only": a flagged clip is listed here, nothing is rewritten or rendered again.
        if review.vlmUsed {
            out.append("AI critic check (reports only): \(review.passedCount)/\(review.shots.count) passed · average \(trimNumber(review.averageScore))/10")
        } else {
            out.append("File check (reports only): \(review.passedCount)/\(review.shots.count) clips passed. It checks that \(ReviewReport.fileCheckScope). \(ReviewReport.fileCheckLimit)")
        }
        for shot in review.failedShots {
            let mark = shot.judgesLooks ? "\(shot.score)/10, " : ""
            out.append("  \(shot.shotID) flagged (\(mark)\(shot.reason?.rawValue ?? "no reason")): \(oneLine(shot.details, limit: 240))")
        }
        return out
    }

    // MARK: Text helpers

    /// Shows a reply on one line with its blanks made visible: line breaks become `⏎`, tabs `⇥`,
    /// and a long run of spaces becomes `[N spaces]`. Over-long text keeps its start and end.
    public static func visibleSnippet(_ text: String, limit: Int) -> String {
        var out = ""
        var spaces = 0
        func flushSpaces() {
            if spaces >= 6 {
                out += "[\(spaces) spaces]"
            } else if spaces > 0 {
                out += String(repeating: " ", count: spaces)
            }
            spaces = 0
        }
        for ch in text {
            if ch == " " {
                spaces += 1
                continue
            }
            flushSpaces()
            switch ch {
            // In Swift a CR+LF pair is one character, so it is listed as well.
            case "\n", "\r\n": out += "⏎"
            case "\r": break
            case "\t": out += "⇥"
            default: out.append(ch)
            }
        }
        flushSpaces()
        guard out.count > limit, limit > 64 else { return out }
        let head = (limit * 2) / 3
        let tail = limit - head
        return "\(out.prefix(head)) … [\(out.count - limit) characters left out] … \(out.suffix(tail))"
    }

    static func oneLine(_ text: String, limit: Int) -> String {
        let flat = text.split(whereSeparator: { $0.isNewline }).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    static func nonEmpty(_ text: String?) -> String? {
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// 5.0 -> "5", 5.25 -> "5.3" (one decimal at most).
    static func trimNumber(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }
}

// MARK: - Building the report in the app

/// The reports the workers saved for one run of a project.
public struct RunReports: Sendable {
    public var writer: WriterRunReport?
    public var routes: RenderRouteReport?
    public var render: RenderReport?
    public var review: ReviewReport?

    public init(
        writer: WriterRunReport? = nil,
        routes: RenderRouteReport? = nil,
        render: RenderReport? = nil,
        review: ReviewReport? = nil
    ) {
        self.writer = writer
        self.routes = routes
        self.render = render
        self.review = review
    }

    /// True when the render step recorded a finished video.
    public var hasFinalVideo: Bool {
        if let path = routes?.finalVideo, !path.isEmpty { return true }
        if let path = render?.finalVideoPath, !path.isEmpty { return true }
        return false
    }
}

/// How a run started from the app came to an end.
public enum RunEnd: Equatable, Sendable {
    /// Every step that was started ended normally.
    case finished
    /// The writing step finished and the app waits for the user before it renders.
    case pausedForReview
    case stoppedByUser
    /// A step ended with an error. `step` is `writing` or `render`; `reason` is the short line
    /// the app shows.
    case failed(step: String, reason: String)
}

/// Gathers the saved reports of a run and turns them into the Copy report text. Used by the
/// apps; kept here so it can be tested without a Mac.
public enum RunReportBuilder {
    /// Reads the reports saved for a project. A report file last written before `since` belongs
    /// to an earlier run and is left out, so an old result is never shown as this run's.
    public static func gather(paths: StudioPaths, projectID: String, since: Date? = nil) -> RunReports {
        func isFromThisRun(_ url: URL) -> Bool {
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            guard let since else { return true }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate] as? Date else {
                return true
            }
            // Some disks store file times in whole seconds, so allow one second of slack.
            return modified.timeIntervalSince(since) > -1
        }
        func read<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
            guard isFromThisRun(url) else { return nil }
            return try? AtomicIO.readJSON(type, from: url)
        }
        return RunReports(
            writer: read(WriterRunReport.self, paths.writerReportFile(projectID: projectID)),
            routes: read(RenderRouteReport.self, paths.renderRoutesFile(projectID: projectID)),
            render: read(RenderReport.self, paths.renderReportFile(projectID: projectID)),
            review: read(ReviewReport.self, paths.reviewReportFile(projectID: projectID))
        )
    }

    /// Short notes naming every place where the app stepped in for a model or a tool, in running
    /// order. Empty when every step did what the settings asked for.
    public static func fallbackNotes(_ reports: RunReports) -> [String] {
        var notes: [String] = []
        if let writer = reports.writer {
            var kinds: [String] = []
            for item in writer.fallbacks where !kinds.contains(item.kind) {
                kinds.append(item.kind)
            }
            for kind in kinds {
                let items = writer.fallbacks.filter { $0.kind == kind }
                let shots = items.filter { $0.shotID != nil }.count
                notes.append(shots > 1 ? "\(items[0].label) (\(shots) shots)" : items[0].label)
            }
        }
        if let routes = reports.routes {
            for route in routes.planned where route.isFallback {
                notes.append("\(route.step.label): \(RenderRouteID.label(route.route))")
            }
            for step in RenderStep.allCases {
                let items = routes.fallbacks.filter { $0.step == step }
                guard !items.isEmpty else { continue }
                let shots = items.filter { $0.shotID != nil }.count
                let scope = shots > 0 ? " (\(shots) shot\(shots == 1 ? "" : "s"))" : ""
                notes.append("\(step.label) fell back while running\(scope)")
            }
        }
        return notes
    }

    /// One line for the app's screen saying where the app stepped in, or nil when it did not.
    public static func fallbackSummary(_ reports: RunReports) -> String? {
        let notes = fallbackNotes(reports)
        return notes.isEmpty ? nil : "App stepped in: " + notes.joined(separator: " · ")
    }

    /// The `Result:` line of the report.
    public static func outcomeLine(end: RunEnd, live: Bool, reports: RunReports) -> String {
        let prefix = live ? "" : "Mock run (no AI models were used). "
        let notes = fallbackNotes(reports)
        let steppedIn = notes.isEmpty ? "" : " App stepped in: " + notes.joined(separator: "; ") + "."
        switch end {
        case .stoppedByUser:
            return prefix + "Stopped by you before it finished."
        case .pausedForReview:
            return prefix + "The writing step finished; the run is paused before the render." + steppedIn
        case .failed(let step, let reason):
            return prefix + "Stopped in the \(step) step: \(reason)"
        case .finished:
            let video = reports.hasFinalVideo
                ? "Finished with a video (final.mp4)."
                : "Finished, but no final video was recorded."
            return prefix + video + (notes.isEmpty ? " No step fell back." : steppedIn)
        }
    }

    /// When the writer could only carry on with text the app built itself and the next steps
    /// cost money, returns the sentence explaining why the run waits for the user. Nil otherwise.
    public static func paidStepPauseReason(writer: WriterRunReport?, settings: StudioSettings) -> String? {
        guard let writer else { return nil }
        let serious = [WriterFallback.narrationFromTopic, WriterFallback.appBuiltShotlist]
        guard let first = writer.fallbacks.first(where: { serious.contains($0.kind) }) else { return nil }
        var paid: [String] = []
        if settings.stages.texture.mode == .cloud { paid.append("cloud pictures") }
        if settings.stages.video.mode == .cloud { paid.append("cloud video") }
        if settings.audio.isElevenLabsEnabled { paid.append("ElevenLabs voiceover") }
        guard !paid.isEmpty else { return nil }
        return "\(first.label), and the render uses paid services (\(paid.joined(separator: ", "))). "
            + "The run is paused so nothing is spent without your say. Press Continue to render it anyway."
    }

    /// The last lines of a worker log, without empty lines. A run of progress-bar updates is
    /// kept as its last update only, so the bars do not push the useful lines out.
    public static func lastLines(of log: String, count: Int = RunReportFormatter.maxLogLines) -> [String] {
        var lines: [String] = []
        var lastWasProgress = false
        for piece in log.split(whereSeparator: { $0.isNewline }) {
            let line = piece.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let isProgress = line.contains("%|") && line.contains("|")
            if isProgress, lastWasProgress, !lines.isEmpty {
                lines[lines.count - 1] = line
            } else {
                lines.append(line)
            }
            lastWasProgress = isProgress
        }
        return Array(lines.suffix(max(0, count)))
    }

    /// Starts of the log lines that say how a step was set up or why it changed course: which
    /// library ran the model, whether JSON forcing was really switched on, guards, fallbacks.
    static let noteMarkers = [
        "NOTE:", "ERROR", "WARNING", "Traceback", "[backend]", "[sampler]", "[guard]", "[fallback]", "[session]", "[vlm]", "[note]",
        "[libraries]", "[video]"
    ]

    /// The note lines of a worker log, in order and without repeats, wherever they are in the
    /// log. The last lines of a long log can miss them; these are the ones worth keeping.
    public static func noteLines(of log: String) -> [String] {
        var seen = Set<String>()
        var notes: [String] = []
        for piece in log.split(whereSeparator: { $0.isNewline }) {
            let line = piece.trimmingCharacters(in: .whitespaces)
            guard noteMarkers.contains(where: { line.hasPrefix($0) }) else { continue }
            guard seen.insert(line).inserted else { continue }
            notes.append(line)
        }
        return notes
    }

    /// Everything the app knows about a run, besides the saved reports.
    public struct Context: Sendable {
        public var projectID: String
        public var title: String
        public var topic: String
        public var durationSec: Double
        public var style: String
        public var live: Bool
        public var end: RunEnd
        public var settings: StudioSettings?
        public var build: String?
        public var system: String?
        public var log: String

        public init(
            projectID: String,
            title: String = "",
            topic: String = "",
            durationSec: Double = 0,
            style: String = "",
            live: Bool,
            end: RunEnd,
            settings: StudioSettings? = nil,
            build: String? = nil,
            system: String? = nil,
            log: String = ""
        ) {
            self.projectID = projectID
            self.title = title
            self.topic = topic
            self.durationSec = durationSec
            self.style = style
            self.live = live
            self.end = end
            self.settings = settings
            self.build = build
            self.system = system
            self.log = log
        }
    }

    /// The full report text for a run whose reports have been gathered.
    public static func text(_ context: Context, reports: RunReports) -> String {
        RunReportFormatter.text(RunReportInput(
            build: context.build,
            system: context.system,
            projectID: context.projectID,
            title: context.title,
            topic: context.topic,
            durationSec: context.durationSec,
            style: context.style,
            settings: context.settings,
            outcome: outcomeLine(end: context.end, live: context.live, reports: reports),
            writer: reports.writer,
            routes: reports.routes,
            render: reports.render,
            review: reports.review,
            logTail: lastLines(of: context.log),
            logNotes: noteLines(of: context.log)
        ))
    }

    /// Saves the report text next to the other diagnostics. Returns false when it could not.
    @discardableResult
    public static func save(_ text: String, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url, options: [.atomic])
            return true
        } catch {
            return false
        }
    }
}

/// What "Install Runtime" recorded about the libraries of each Python environment. The
/// installer installs every environment from a lock file (exact versions) and then saves one
/// line saying whether the installed set matches it.
public enum StudioLibrarySets {
    public static let statusFileName = "installed.status.txt"

    /// The saved line for one environment (`bench`, `mflux` or `video`), for example
    /// "matches bench.lock.txt (84 libraries)". Nil when the environment was installed by an
    /// older build that did not pin library versions, or was never installed.
    public static func status(environment name: String, paths: StudioPaths) -> String? {
        let url = paths.venvsDirectory
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent(statusFileName, isDirectory: false)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let line = text.split(whereSeparator: { $0.isNewline }).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? nil : (line.count > 300 ? String(line.prefix(300)) + "…" : line)
    }

    /// One `[libraries]` log line for the environments a step runs on. It reaches the run
    /// report, so a pasted report says whether the tested library versions were in use.
    public static func logLine(_ environments: [(label: String, name: String)], paths: StudioPaths) -> String {
        let parts = environments.map { item -> String in
            let state = status(environment: item.name, paths: paths)
                ?? "no record of the installed versions (Install Runtime in Studio Hub > Apps installs the tested set)"
            return "\(item.label): \(state)"
        }
        return "[libraries] " + parts.joined(separator: " · ")
    }
}

/// Facts about the app build and the Mac it runs on, for the first lines of the report.
public enum StudioSystemInfo {
    /// File the build script puts into each app: the commit and the build date.
    public static let buildStampFileName = "studio_build.txt"

    /// The build stamp of an app bundle, or nil for a build that has none (a developer build).
    public static func buildStamp(bundleURL: URL) -> String? {
        let url = bundleURL
            .appendingPathComponent("Contents/Resources", isDirectory: true)
            .appendingPathComponent(buildStampFileName, isDirectory: false)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let line = raw.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(120))
    }

    /// One line about this machine: system version, chip and installed memory.
    public static func machineLine() -> String {
        var parts: [String] = []
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
        parts.append("macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
        #else
        parts.append("system \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
        #endif
        if let chip = chipName() { parts.append(chip) }
        let memoryGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())
        parts.append("\(memoryGB) GB memory")
        return parts.joined(separator: " · ")
    }

    /// Name of the processor ("Apple M5 Pro"), when the system tells it.
    public static func chipName() -> String? {
        #if canImport(Darwin)
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        let name = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
        #else
        return nil
        #endif
    }
}
