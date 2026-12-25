import Foundation

// MARK: - Shotlist v1

public struct Shotlist: Codable, Equatable, Sendable {
    public static let validFrameCounts: [Int] = [49, 73, 97, 121]

    public var schemaVersion: String
    public var projectID: String
    public var title: String
    public var stylePreset: String?
    public var fps: Int
    public var resolution: Resolution
    public var createdAt: Date?
    public var shots: [Shot]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case projectID = "project_id"
        case title
        case stylePreset = "style_preset"
        case fps
        case resolution
        case createdAt = "created_at"
        case shots
    }

    public init(
        schemaVersion: String = "1.0",
        projectID: String,
        title: String,
        stylePreset: String? = nil,
        fps: Int = 24,
        resolution: Resolution = Resolution(width: 704, height: 512),
        createdAt: Date? = Date(),
        shots: [Shot]
    ) {
        self.schemaVersion = schemaVersion
        self.projectID = projectID
        self.title = title
        self.stylePreset = stylePreset
        self.fps = fps
        self.resolution = resolution
        self.createdAt = createdAt
        self.shots = shots
    }

    /// Snaps any requested duration (seconds) to the nearest 8n+1 frame count (also 4n+1 for Wan 2.2).
    public static func snapFrameCount(durationSec: Double, fps: Int = 24) -> Int {
        let target = Int((durationSec * Double(fps)).rounded())
        return validFrameCounts.min(by: { abs($0 - target) < abs($1 - target) }) ?? 73
    }
}

public struct Resolution: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public enum MotionMode: String, Codable, Equatable, Sendable {
    case stillParallax = "still_parallax"
    case keyframeI2V = "keyframe_i2v"
    case depthVideo = "depth_video"
}

public enum VideoEngine: String, Codable, Equatable, Sendable, CaseIterable {
    case ltx23 = "ltx2.3"
    case ltx25 = "ltx2.5"
    case wan22_5b = "wan2.2-5b"
    case wan22_a14b = "wan2.2-a14b"
    case hunyuan15 = "hunyuan1.5"
}

public struct Shot: Codable, Equatable, Sendable, Identifiable {
    public var id: String { shotID }
    public var shotID: String
    public var beatID: String
    public var narration: String
    public var durationSec: Double
    public var frameCount: Int
    public var motionMode: MotionMode
    public var blockout: Blockout
    public var controlnet: ControlNetSpec
    public var motionPrompt: String
    public var videoEngineOverride: VideoEngine?

    enum CodingKeys: String, CodingKey {
        case shotID = "shot_id"
        case beatID = "beat_id"
        case narration
        case durationSec = "duration_sec"
        case frameCount = "frame_count"
        case motionMode = "motion_mode"
        case blockout
        case controlnet
        case motionPrompt = "motion_prompt"
        case videoEngineOverride = "video_engine_override"
    }

    public init(
        shotID: String,
        beatID: String,
        narration: String,
        durationSec: Double,
        frameCount: Int,
        motionMode: MotionMode,
        blockout: Blockout,
        controlnet: ControlNetSpec,
        motionPrompt: String,
        videoEngineOverride: VideoEngine? = nil
    ) {
        self.shotID = shotID
        self.beatID = beatID
        self.narration = narration
        self.durationSec = durationSec
        self.frameCount = frameCount
        self.motionMode = motionMode
        self.blockout = blockout
        self.controlnet = controlnet
        self.motionPrompt = motionPrompt
        self.videoEngineOverride = videoEngineOverride
    }
}

public enum RenderPass: String, Codable, Equatable, Sendable {
    case depth
    case lineart
    case normal
    case mask
}

public struct Blockout: Codable, Equatable, Sendable {
    public var unit: String
    public var scultaCode: String?
    public var assets: [AssetRef]?
    public var camera: CameraSpec
    public var keyLight: KeyLight?
    public var renderPasses: [RenderPass]

    enum CodingKeys: String, CodingKey {
        case unit
        case scultaCode = "sculta_code"
        case assets
        case camera
        case keyLight = "key_light"
        case renderPasses = "render_passes"
    }

    public init(
        unit: String = "m",
        scultaCode: String? = nil,
        assets: [AssetRef]? = nil,
        camera: CameraSpec,
        keyLight: KeyLight? = nil,
        renderPasses: [RenderPass] = [.depth, .lineart]
    ) {
        self.unit = unit
        self.scultaCode = scultaCode
        self.assets = assets
        self.camera = camera
        self.keyLight = keyLight
        self.renderPasses = renderPasses
    }
}

public struct AssetRef: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var path: String
    public var dimensionsM: [Double]
    public var positionM: [Double]
    public var rotationDeg: [Double]
    public var endPositionM: [Double]?
    public var endRotationDeg: [Double]?

    enum CodingKeys: String, CodingKey {
        case id, path
        case dimensionsM = "dimensions_m"
        case positionM = "position_m"
        case rotationDeg = "rotation_deg"
        case endPositionM = "end_position_m"
        case endRotationDeg = "end_rotation_deg"
    }

    public init(
        id: String,
        path: String,
        dimensionsM: [Double],
        positionM: [Double],
        rotationDeg: [Double],
        endPositionM: [Double]? = nil,
        endRotationDeg: [Double]? = nil
    ) {
        self.id = id
        self.path = path
        self.dimensionsM = dimensionsM
        self.positionM = positionM
        self.rotationDeg = rotationDeg
        self.endPositionM = endPositionM
        self.endRotationDeg = endRotationDeg
    }
}

public struct CameraSpec: Codable, Equatable, Sendable {
    public var lensMM: Double
    public var eyeM: [Double]
    public var targetM: [Double]
    public var up: [Double]?
    public var rollDeg: Double?
    public var endEyeM: [Double]?
    public var endTargetM: [Double]?
    public var framing: String?

    enum CodingKeys: String, CodingKey {
        case lensMM = "lens_mm"
        case eyeM = "eye_m"
        case targetM = "target_m"
        case up
        case rollDeg = "roll_deg"
        case endEyeM = "end_eye_m"
        case endTargetM = "end_target_m"
        case framing
    }

    public init(
        lensMM: Double,
        eyeM: [Double],
        targetM: [Double],
        up: [Double]? = [0, 0, 1],
        rollDeg: Double? = nil,
        endEyeM: [Double]? = nil,
        endTargetM: [Double]? = nil,
        framing: String? = nil
    ) {
        self.lensMM = lensMM
        self.eyeM = eyeM
        self.targetM = targetM
        self.up = up
        self.rollDeg = rollDeg
        self.endEyeM = endEyeM
        self.endTargetM = endTargetM
        self.framing = framing
    }
}

public struct KeyLight: Codable, Equatable, Sendable {
    public var azimuthDeg: Double
    public var elevationDeg: Double

    enum CodingKeys: String, CodingKey {
        case azimuthDeg = "azimuth_deg"
        case elevationDeg = "elevation_deg"
    }

    public init(azimuthDeg: Double, elevationDeg: Double) {
        self.azimuthDeg = azimuthDeg
        self.elevationDeg = elevationDeg
    }
}

public struct ControlNetSpec: Codable, Equatable, Sendable {
    public var stylePreset: String?
    public var surfacePrompt: String
    public var negativePrompt: String
    public var perObjectMaterials: [String: String]?
    public var weights: ControlNetWeights
    public var seed: Int?
    public var referenceShot: String?

    enum CodingKeys: String, CodingKey {
        case stylePreset = "style_preset"
        case surfacePrompt = "surface_prompt"
        case negativePrompt = "negative_prompt"
        case perObjectMaterials = "per_object_materials"
        case weights
        case seed
        case referenceShot = "reference_shot"
    }

    public init(
        stylePreset: String? = nil,
        surfacePrompt: String,
        negativePrompt: String = "",
        perObjectMaterials: [String: String]? = nil,
        weights: ControlNetWeights = ControlNetWeights(depth: 0.9, lineart: 0.75, denoise: 0.8),
        seed: Int? = nil,
        referenceShot: String? = nil
    ) {
        self.stylePreset = stylePreset
        self.surfacePrompt = surfacePrompt
        self.negativePrompt = negativePrompt
        self.perObjectMaterials = perObjectMaterials
        self.weights = weights
        self.seed = seed
        self.referenceShot = referenceShot
    }
}

public struct ControlNetWeights: Codable, Equatable, Sendable {
    public var depth: Double
    public var lineart: Double
    public var denoise: Double

    public init(depth: Double, lineart: Double, denoise: Double) {
        self.depth = depth
        self.lineart = lineart
        self.denoise = denoise
    }
}

// MARK: - Feedback v1

public enum FeedbackReason: String, Codable, Equatable, Sendable, CaseIterable {
    case intersecting
    case disjoint
    case strictManifold = "strict_manifold"
    case outOfFrame = "out_of_frame"
    case lowQuality = "low_quality"
    case userEdit = "user_edit"
    case blackFrame = "black_frame"
    case frozenMotion = "frozen_motion"
    case durationMismatch = "duration_mismatch"
    case resolutionMismatch = "resolution_mismatch"
    case wrongStyle = "wrong_style"
    case visualArtifact = "visual_artifact"
    case badMotion = "bad_motion"
    case renderError = "render_error"
}

public struct RenderFeedback: Codable, Equatable, Sendable {
    public var schemaVersion: String
    public var projectID: String
    public var shotID: String
    public var reason: FeedbackReason
    public var details: String
    public var suggestedFix: String?
    public var previewPath: String?
    public var createdAt: Date

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case projectID = "project_id"
        case shotID = "shot_id"
        case reason
        case details
        case suggestedFix = "suggested_fix"
        case previewPath = "preview_path"
        case createdAt = "created_at"
    }

    public init(
        schemaVersion: String = "1.0",
        projectID: String,
        shotID: String,
        reason: FeedbackReason,
        details: String,
        suggestedFix: String? = nil,
        previewPath: String? = nil,
        createdAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.projectID = projectID
        self.shotID = shotID
        self.reason = reason
        self.details = details
        self.suggestedFix = suggestedFix
        self.previewPath = previewPath
        self.createdAt = createdAt
    }
}

// MARK: - Render Report v1

public enum RenderStatus: String, Codable, Equatable, Sendable {
    case complete
    case partial
    case failed
}

public enum ShotStatus: String, Codable, Equatable, Sendable {
    case ok
    case failed
    case skipped
}

public struct RenderReport: Codable, Equatable, Sendable {
    public var schemaVersion: String
    public var projectID: String
    public var status: RenderStatus
    public var completedAt: Date
    public var finalVideoPath: String?
    public var peakRAMGB: Double?
    public var totalWallSec: Double?
    public var shots: [ShotReport]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case projectID = "project_id"
        case status
        case completedAt = "completed_at"
        case finalVideoPath = "final_video_path"
        case peakRAMGB = "peak_ram_gb"
        case totalWallSec = "total_wall_sec"
        case shots
    }

    public init(
        schemaVersion: String = "1.0",
        projectID: String,
        status: RenderStatus,
        completedAt: Date = Date(),
        finalVideoPath: String? = nil,
        peakRAMGB: Double? = nil,
        totalWallSec: Double? = nil,
        shots: [ShotReport]
    ) {
        self.schemaVersion = schemaVersion
        self.projectID = projectID
        self.status = status
        self.completedAt = completedAt
        self.finalVideoPath = finalVideoPath
        self.peakRAMGB = peakRAMGB
        self.totalWallSec = totalWallSec
        self.shots = shots
    }
}

public struct ShotReport: Codable, Equatable, Sendable, Identifiable {
    public var id: String { shotID }
    public var shotID: String
    public var status: ShotStatus
    public var engineUsed: String?
    public var peakRAMGB: Double?
    public var wallSec: Double?
    public var outputs: ShotOutputs?
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case shotID = "shot_id"
        case status
        case engineUsed = "engine_used"
        case peakRAMGB = "peak_ram_gb"
        case wallSec = "wall_sec"
        case outputs
        case error
    }

    public init(
        shotID: String,
        status: ShotStatus,
        engineUsed: String? = nil,
        peakRAMGB: Double? = nil,
        wallSec: Double? = nil,
        outputs: ShotOutputs? = nil,
        error: String? = nil
    ) {
        self.shotID = shotID
        self.status = status
        self.engineUsed = engineUsed
        self.peakRAMGB = peakRAMGB
        self.wallSec = wallSec
        self.outputs = outputs
        self.error = error
    }
}

public struct ShotOutputs: Codable, Equatable, Sendable {
    public var mesh: String?
    public var depth: String?
    public var lineart: String?
    public var normal: String?
    public var mask: String?
    public var keyframe: String?
    public var keyframeLast: String?
    public var depthSeqDir: String?
    public var audio: String?
    public var clip: String?

    enum CodingKeys: String, CodingKey {
        case mesh, depth, lineart, normal, mask, keyframe
        case keyframeLast = "keyframe_last"
        case depthSeqDir = "depth_seq_dir"
        case audio
        case clip
    }

    public init(
        mesh: String? = nil,
        depth: String? = nil,
        lineart: String? = nil,
        normal: String? = nil,
        mask: String? = nil,
        keyframe: String? = nil,
        keyframeLast: String? = nil,
        depthSeqDir: String? = nil,
        audio: String? = nil,
        clip: String? = nil
    ) {
        self.mesh = mesh
        self.depth = depth
        self.lineart = lineart
        self.normal = normal
        self.mask = mask
        self.keyframe = keyframe
        self.keyframeLast = keyframeLast
        self.depthSeqDir = depthSeqDir
        self.audio = audio
        self.clip = clip
    }
}

// MARK: - GPU Lease v1

public enum WorkerOwner: String, Codable, Equatable, Sendable {
    case shakespeareWorker = "shakespeare-worker"
    case videoWorker = "video-worker"
}

public struct GPULease: Codable, Equatable, Sendable {
    public var schemaVersion: String
    public var owner: WorkerOwner
    public var pid: Int32
    public var projectID: String
    public var startedAt: Date
    public var heartbeatAt: Date
    public var memoryCapGB: Double
    public var stage: String?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case owner
        case pid
        case projectID = "project_id"
        case startedAt = "started_at"
        case heartbeatAt = "heartbeat_at"
        case memoryCapGB = "memory_cap_gb"
        case stage
    }

    public init(
        schemaVersion: String = "1.0",
        owner: WorkerOwner,
        pid: Int32 = getpid(),
        projectID: String,
        startedAt: Date = Date(),
        heartbeatAt: Date = Date(),
        memoryCapGB: Double = 28.0,
        stage: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.owner = owner
        self.pid = pid
        self.projectID = projectID
        self.startedAt = startedAt
        self.heartbeatAt = heartbeatAt
        self.memoryCapGB = memoryCapGB
        self.stage = stage
    }
}
