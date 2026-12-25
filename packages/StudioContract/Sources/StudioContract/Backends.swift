import Foundation

public struct GenerationOptions: Codable, Equatable, Sendable {
    public var temperature: Double
    public var maxTokens: Int
    public var seed: UInt64?
    /// KV cache quantization bits (default 8-bit; nil disables KV quantization).
    public var kvBits: Int?
    /// Token count at which KV cache quantization activates (default 512; avoids mlx default 5000).
    public var quantizedKVStart: Int
    /// Hard context window cap to prevent unbounded KV growth when KV quantization is disabled.
    public var maxContextTokens: Int
    /// DRY sampler multiplier (0 disables; enable only on free-text prose passes).
    public var dryMultiplier: Double
    public var dryBase: Double
    public var dryAllowedLength: Int
    /// Antislop backtracking sampler (enable only on free-text prose passes).
    public var antislopEnabled: Bool
    /// Optional GBNF grammar (used only when constraining raw non-JSON syntax like standalone Sculta-Pipe).
    public var gbnfGrammar: String?
    /// Optional JSON Schema string for structured decoding via xgrammar `compile_json_schema`.
    public var jsonSchema: String?
    /// Optional key for reusing a snapshot of the Style Bible / system prompt KV cache.
    public var promptCacheKey: String?
    /// Optional hot-swappable LoRA adapter path on the resident base model.
    public var loraAdapterPath: String?

    public init(
        temperature: Double = 0.7,
        maxTokens: Int = 2048,
        seed: UInt64? = nil,
        kvBits: Int? = 8,
        quantizedKVStart: Int = 512,
        maxContextTokens: Int = 16_384,
        dryMultiplier: Double = 0.0,
        dryBase: Double = 1.75,
        dryAllowedLength: Int = 2,
        antislopEnabled: Bool = false,
        gbnfGrammar: String? = nil,
        jsonSchema: String? = nil,
        promptCacheKey: String? = nil,
        loraAdapterPath: String? = nil
    ) {
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.seed = seed
        self.kvBits = kvBits
        self.quantizedKVStart = max(128, quantizedKVStart)
        self.maxContextTokens = maxContextTokens
        self.dryMultiplier = dryMultiplier
        self.dryBase = dryBase
        self.dryAllowedLength = dryAllowedLength
        self.antislopEnabled = antislopEnabled
        self.gbnfGrammar = gbnfGrammar
        self.jsonSchema = jsonSchema
        self.promptCacheKey = promptCacheKey
        self.loraAdapterPath = loraAdapterPath
    }

    enum CodingKeys: String, CodingKey {
        case temperature
        case maxTokens
        case seed
        case kvBits
        case quantizedKVStart
        case maxContextTokens
        case dryMultiplier
        case dryBase
        case dryAllowedLength
        case antislopEnabled
        case gbnfGrammar
        case jsonSchema
        case promptCacheKey
        case loraAdapterPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.temperature = try c.decode(Double.self, forKey: .temperature)
        self.maxTokens = try c.decode(Int.self, forKey: .maxTokens)
        self.seed = try c.decodeIfPresent(UInt64.self, forKey: .seed)
        self.kvBits = try c.decodeIfPresent(Int.self, forKey: .kvBits)
        self.quantizedKVStart = max(128, try c.decodeIfPresent(Int.self, forKey: .quantizedKVStart) ?? 512)
        self.maxContextTokens = try c.decode(Int.self, forKey: .maxContextTokens)
        self.dryMultiplier = try c.decode(Double.self, forKey: .dryMultiplier)
        self.dryBase = try c.decode(Double.self, forKey: .dryBase)
        self.dryAllowedLength = try c.decode(Int.self, forKey: .dryAllowedLength)
        self.antislopEnabled = try c.decode(Bool.self, forKey: .antislopEnabled)
        self.gbnfGrammar = try c.decodeIfPresent(String.self, forKey: .gbnfGrammar)
        self.jsonSchema = try c.decodeIfPresent(String.self, forKey: .jsonSchema)
        self.promptCacheKey = try c.decodeIfPresent(String.self, forKey: .promptCacheKey)
        self.loraAdapterPath = try c.decodeIfPresent(String.self, forKey: .loraAdapterPath)
    }

    /// Free-text drafting preset: DRY + Antislop enabled, never constrained by GBNF/JSON.
    public static func proseDraft(
        promptCacheKey: String? = nil,
        loraAdapterPath: String? = nil,
        seed: UInt64? = nil,
        maxTokens: Int = 2048,
        maxContextTokens: Int = 16_384,
        quantizedKVStart: Int = 512
    ) -> GenerationOptions {
        GenerationOptions(
            temperature: 0.7,
            maxTokens: maxTokens,
            seed: seed,
            kvBits: 8,
            quantizedKVStart: quantizedKVStart,
            maxContextTokens: maxContextTokens,
            dryMultiplier: 0.8,
            dryBase: 1.75,
            dryAllowedLength: 2,
            antislopEnabled: true,
            gbnfGrammar: nil,
            jsonSchema: nil,
            promptCacheKey: promptCacheKey,
            loraAdapterPath: loraAdapterPath
        )
    }

    /// Structured Shot-Compiler preset: low temp + optional JSON Schema / GBNF, DRY/Antislop disabled.
    public static func shotCompiler(
        grammar: String? = nil,
        jsonSchema: String? = nil,
        promptCacheKey: String? = nil,
        loraAdapterPath: String? = nil,
        seed: UInt64? = nil,
        maxTokens: Int = 4096,
        maxContextTokens: Int = 16_384,
        quantizedKVStart: Int = 512
    ) -> GenerationOptions {
        GenerationOptions(
            temperature: 0.1,
            maxTokens: maxTokens,
            seed: seed,
            kvBits: 8,
            quantizedKVStart: quantizedKVStart,
            maxContextTokens: maxContextTokens,
            dryMultiplier: 0.0,
            dryBase: 1.75,
            dryAllowedLength: 2,
            antislopEnabled: false,
            gbnfGrammar: grammar,
            jsonSchema: jsonSchema,
            promptCacheKey: promptCacheKey,
            loraAdapterPath: loraAdapterPath
        )
    }
}

/// Compact, xgrammar-compatible JSON Schemas for Shotlist v1 and single-Shot v1 structured decoding.
///
/// `blockout.sculta_code` is required here although the saved file format also accepts an asset list:
/// while it was optional, a model under JSON forcing could leave the 3D scene out altogether, and
/// the validator then rejected the shot ("Provide sculta_code or assets").
public enum StudioJSONSchemas {
    private static let sharedDefs = #"""
      "$defs": {
        "vec3": {
          "type": "array",
          "items": { "type": "number" },
          "minItems": 3,
          "maxItems": 3
        },
        "asset": {
          "type": "object",
          "additionalProperties": false,
          "required": ["id", "path", "dimensions_m", "position_m", "rotation_deg"],
          "properties": {
            "id": { "type": "string" },
            "path": { "type": "string" },
            "dimensions_m": { "$ref": "#/$defs/vec3" },
            "position_m": { "$ref": "#/$defs/vec3" },
            "rotation_deg": { "$ref": "#/$defs/vec3" },
            "end_position_m": { "$ref": "#/$defs/vec3" },
            "end_rotation_deg": { "$ref": "#/$defs/vec3" }
          }
        },
        "camera": {
          "type": "object",
          "additionalProperties": false,
          "required": ["lens_mm", "eye_m", "target_m"],
          "properties": {
            "lens_mm": { "type": "number" },
            "eye_m": { "$ref": "#/$defs/vec3" },
            "target_m": { "$ref": "#/$defs/vec3" },
            "up": { "$ref": "#/$defs/vec3" },
            "roll_deg": { "type": "number" },
            "end_eye_m": { "$ref": "#/$defs/vec3" },
            "end_target_m": { "$ref": "#/$defs/vec3" },
            "framing": { "type": "string" }
          }
        },
        "key_light": {
          "type": "object",
          "additionalProperties": false,
          "required": ["azimuth_deg", "elevation_deg"],
          "properties": {
            "azimuth_deg": { "type": "number" },
            "elevation_deg": { "type": "number" }
          }
        },
        "blockout": {
          "type": "object",
          "additionalProperties": false,
          "required": ["unit", "sculta_code", "camera", "render_passes"],
          "properties": {
            "unit": { "type": "string", "const": "m" },
            "sculta_code": { "type": "string" },
            "assets": { "type": "array", "items": { "$ref": "#/$defs/asset" } },
            "camera": { "$ref": "#/$defs/camera" },
            "key_light": { "$ref": "#/$defs/key_light" },
            "render_passes": {
              "type": "array",
              "minItems": 1,
              "items": { "type": "string", "enum": ["depth", "lineart", "normal", "mask"] }
            }
          }
        },
        "weights": {
          "type": "object",
          "additionalProperties": false,
          "required": ["depth", "lineart", "denoise"],
          "properties": {
            "depth": { "type": "number" },
            "lineart": { "type": "number" },
            "denoise": { "type": "number" }
          }
        },
        "controlnet": {
          "type": "object",
          "additionalProperties": false,
          "required": ["surface_prompt", "negative_prompt", "weights"],
          "properties": {
            "style_preset": { "type": "string" },
            "surface_prompt": { "type": "string" },
            "negative_prompt": { "type": "string" },
            "per_object_materials": { "type": "object", "additionalProperties": { "type": "string" } },
            "weights": { "$ref": "#/$defs/weights" },
            "seed": { "type": "integer" },
            "reference_shot": { "type": "string" }
          }
        },
        "shot": {
          "type": "object",
          "additionalProperties": false,
          "required": [
            "shot_id", "beat_id", "narration", "duration_sec", "frame_count",
            "motion_mode", "blockout", "controlnet", "motion_prompt"
          ],
          "properties": {
            "shot_id": { "type": "string" },
            "beat_id": { "type": "string" },
            "narration": { "type": "string" },
            "duration_sec": { "type": "number" },
            "frame_count": { "type": "integer", "enum": [49, 73, 97, 121] },
            "motion_mode": { "type": "string", "enum": ["still_parallax", "keyframe_i2v", "depth_video"] },
            "blockout": { "$ref": "#/$defs/blockout" },
            "controlnet": { "$ref": "#/$defs/controlnet" },
            "motion_prompt": { "type": "string" },
            "video_engine_override": {
              "type": "string",
              "enum": ["ltx2.3", "ltx2.5", "wan2.2-5b", "wan2.2-a14b", "hunyuan1.5"]
            }
          }
        }
      }
    """#

    /// Top-level Shotlist v1 JSON Schema for `ScriptAgent.run` (replaces raw `sculta.gbnf`).
    public static let shotlistV1: String = """
    {
      "type": "object",
      "additionalProperties": false,
      "required": ["schema_version", "project_id", "title", "fps", "resolution", "shots"],
      "properties": {
        "schema_version": { "type": "string", "const": "1.0" },
        "project_id": { "type": "string" },
        "title": { "type": "string" },
        "style_preset": { "type": "string" },
        "fps": { "type": "integer", "enum": [16, 24, 30] },
        "resolution": {
          "type": "object",
          "additionalProperties": false,
          "required": ["width", "height"],
          "properties": {
            "width": { "type": "integer" },
            "height": { "type": "integer" }
          }
        },
        "shots": {
          "type": "array",
          "minItems": 1,
          "items": { "$ref": "#/$defs/shot" }
        }
      },
    \(sharedDefs)
    }
    """

    /// Single-shot JSON Schema for `ScriptAgent.reviseShot` / `revise-all`.
    public static let shotV1: String = """
    {
      "$ref": "#/$defs/shot",
    \(sharedDefs)
    }
    """
}

public struct TextureRenderOptions: Codable, Equatable, Sendable {
    /// The "M5 speed add-on" switch (qlip-mlx). The picture helper has no tested hook for that
    /// add-on yet, so this changes nothing today; it never claims a speed-up.
    public var useQlipMLX: Bool
    /// Preferred ControlNet pass from the active style pack (`depth` or `lineart`).
    public var preferredPass: StylePass?
    /// Optional style LoRA path (local `.safetensors`) or remote URL (for `fal.ai`).
    public var textureLoRA: String?
    /// Scale for `textureLoRA` (default `0.8`).
    public var textureLoRAScale: Double

    public init(
        useQlipMLX: Bool = true,
        preferredPass: StylePass? = nil,
        textureLoRA: String? = nil,
        textureLoRAScale: Double = 0.8
    ) {
        self.useQlipMLX = useQlipMLX
        self.preferredPass = preferredPass
        self.textureLoRA = textureLoRA
        self.textureLoRAScale = textureLoRAScale
    }
}

public struct VideoRenderOptions: Codable, Equatable, Sendable {
    /// The "M5 speed add-on" switch (qlip-mlx). Not connected to any video program yet.
    public var useQlipMLX: Bool
    /// Steer each local LTX-2.3 clip away from the shot's negative prompt (ltx-2-mlx `--nag`,
    /// which the program marks as experimental). Used only when the shot has a negative prompt.
    public var enableNAG: Bool
    /// Read the LTX-2.3 model from disk block by block (ltx-2-mlx `--low-ram`): much lower
    /// memory, a little slower. The video helper also switches it on by itself when the model
    /// would not fit under the memory limit.
    public var enableBlockStreamer: Bool
    /// Wan 2.2 A14B single-expert LoRA. Not connected: Wan 2.2 has no working video program yet.
    public var useSingleExpertLoRA: Bool
    /// Not connected as a switch: ltx-2-mlx always unloads its text encoder before it makes frames.
    public var evictTextEncoder: Bool
    /// Run 2x spatial upscale on each clip before final FFmpeg assembly (e.g. 704x512 -> 1408x1024).
    public var enableUpscale2x: Bool
    /// Ask the video model to synthesize native audio (default: false — avoids duplicate work when using ElevenLabs).
    public var generateAudio: Bool

    public init(
        useQlipMLX: Bool = true,
        enableNAG: Bool = false,
        enableBlockStreamer: Bool = false,
        useSingleExpertLoRA: Bool = false,
        evictTextEncoder: Bool = true,
        enableUpscale2x: Bool = true,
        generateAudio: Bool = false
    ) {
        self.useQlipMLX = useQlipMLX
        self.enableNAG = enableNAG
        self.enableBlockStreamer = enableBlockStreamer
        self.useSingleExpertLoRA = useSingleExpertLoRA
        self.evictTextEncoder = evictTextEncoder
        self.enableUpscale2x = enableUpscale2x
        self.generateAudio = generateAudio
    }
}

/// How a model reply ended.
public enum LLMFinishReason: String, Codable, Equatable, Sendable {
    /// The model ended the reply itself.
    case stop
    /// The reply hit the token limit.
    case length
    /// Generation was stopped because the reply had turned into blanks.
    case blankRun = "blank_run"
    /// Generation was stopped because the reply was one short unit repeated over and over.
    case repeatRun = "repeat_run"
    /// The backend gave no information.
    case unknown

    /// True when the reply was stopped as runaway output (blanks or a stuck repeat).
    public var isRunaway: Bool {
        self == .blankRun || self == .repeatRun
    }
}

/// A model reply together with how it ended.
public struct LLMReply: Codable, Equatable, Sendable {
    public var text: String
    public var finishReason: LLMFinishReason
    public var completionTokens: Int?
    /// Number of blank characters in a row that made the backend stop the reply (0 otherwise).
    public var blankRunChars: Int

    public init(
        text: String,
        finishReason: LLMFinishReason = .unknown,
        completionTokens: Int? = nil,
        blankRunChars: Int = 0
    ) {
        self.text = text
        self.finishReason = finishReason
        self.completionTokens = completionTokens
        self.blankRunChars = blankRunChars
    }
}

public protocol LLMBackend: Sendable {
    var identifier: String { get }
    func generate(system: String, prompt: String, options: GenerationOptions) async throws -> String
    func generateStreaming(
        system: String,
        prompt: String,
        options: GenerationOptions,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String
    /// Same as `generateStreaming`, and also reports how the reply ended when the backend knows.
    func generateReply(
        system: String,
        prompt: String,
        options: GenerationOptions,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> LLMReply
}

public extension LLMBackend {
    func generateStreaming(
        system: String,
        prompt: String,
        options: GenerationOptions,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String {
        let output = try await generate(system: system, prompt: prompt, options: options)
        if !output.isEmpty {
            onToken?(output)
        }
        return output
    }

    func generateReply(
        system: String,
        prompt: String,
        options: GenerationOptions,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> LLMReply {
        let output = try await generateStreaming(system: system, prompt: prompt, options: options, onToken: onToken)
        return LLMReply(text: output, finishReason: .unknown)
    }
}

public protocol TextureBackend: Sendable {
    var identifier: String { get }
    func textureKeyframe(
        shot: Shot,
        depthURL: URL,
        lineartURL: URL?,
        outputURL: URL,
        options: TextureRenderOptions
    ) async throws
}

public protocol VideoBackend: Sendable {
    var identifier: String { get }
    func generateClip(
        shot: Shot,
        firstKeyframeURL: URL,
        lastKeyframeURL: URL?,
        depthSequenceDir: URL?,
        outputURL: URL,
        options: VideoRenderOptions
    ) async throws
}
