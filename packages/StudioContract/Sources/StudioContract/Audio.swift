import Foundation

public enum AudioProvider: String, Codable, Equatable, Sendable, CaseIterable {
    case off
    case elevenlabs

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .elevenlabs: return "ElevenLabs"
        }
    }
}

/// Shared voiceover & video-model audio configuration persisted in `settings.v1.json`.
/// By default both ElevenLabs (opt-in) and native video-model audio are OFF so video models
/// (LTX-2.3 / LTX-2.5) never spend extra compute/RAM/credits generating duplicate audio.
public struct AudioSettings: Codable, Equatable, Sendable {
    public var provider: AudioProvider
    /// Whether to ask the video model itself to synthesize native audio (default: false).
    /// Always ignored/forced `false` when `provider == .elevenlabs` to avoid duplicate work.
    public var videoModelAudio: Bool
    public var voiceID: String
    public var modelID: String
    public var outputFormat: String
    public var stability: Double
    public var similarityBoost: Double
    public var style: Double
    public var speed: Double
    public var useSpeakerBoost: Bool

    enum CodingKeys: String, CodingKey {
        case provider
        case videoModelAudio = "video_model_audio"
        case voiceID = "voice_id"
        case modelID = "model_id"
        case outputFormat = "output_format"
        case stability
        case similarityBoost = "similarity_boost"
        case style
        case speed
        case useSpeakerBoost = "use_speaker_boost"
    }

    public static let presetVoices: [(id: String, name: String)] = [
        ("JBFqnCBsd6RMkjVDRZzb", "George (Warm Narrator)"),
        ("21m00Tcm4TlvDq8ikWAM", "Rachel (Calm, Clear)"),
        ("pNInz6obpgDQGcFmaJgB", "Adam (Deep, Documentary)"),
        ("EXAVITQu4vr4xnSDxMaL", "Sarah / Bella (Soft)"),
        ("ErXwobaYiN019PkySvjV", "Antoni (Well-Rounded)")
    ]

    public static let presetModels: [(id: String, name: String, note: String)] = [
        ("eleven_multilingual_v2", "Multilingual v2", "Balanced, lifelike narration (default)"),
        ("eleven_flash_v2_5", "Flash v2.5", "Fastest & 0.5× credit cost (great for 10-min scripts)"),
        ("eleven_v3", "Eleven v3", "Most expressive across 70+ languages")
    ]

    public static let presetModelEntries: [AudioModelEntry] = [
        AudioModelEntry(
            id: "eleven_multilingual_v2",
            name: "Multilingual v2",
            note: "Balanced, lifelike narration (default)",
            accuracyScore: 86,
            efficiencyScore: 78,
            benchmarkSource: "Built-in baseline"
        ),
        AudioModelEntry(
            id: "eleven_flash_v2_5",
            name: "Flash v2.5",
            note: "Fastest & 0.5× credit cost (great for 10-min scripts)",
            accuracyScore: 82,
            efficiencyScore: 93,
            benchmarkSource: "Built-in baseline"
        ),
        AudioModelEntry(
            id: "eleven_v3",
            name: "Eleven v3",
            note: "Most expressive across 70+ languages",
            accuracyScore: 91,
            efficiencyScore: 76,
            benchmarkSource: "Built-in baseline"
        )
    ]

    public static let outputFormats: [(id: String, label: String)] = [
        ("mp3_44100_128", "MP3 44.1 kHz · 128 kbps (default)"),
        ("mp3_44100_192", "MP3 44.1 kHz · 192 kbps (high)"),
        ("mp3_22050_32", "MP3 22.05 kHz · 32 kbps (compact)")
    ]

    public init(
        provider: AudioProvider = .off,
        videoModelAudio: Bool = false,
        voiceID: String = "JBFqnCBsd6RMkjVDRZzb",
        modelID: String = "eleven_multilingual_v2",
        outputFormat: String = "mp3_44100_128",
        stability: Double = 0.5,
        similarityBoost: Double = 0.75,
        style: Double = 0.0,
        speed: Double = 1.0,
        useSpeakerBoost: Bool = true
    ) {
        self.provider = provider
        self.videoModelAudio = videoModelAudio
        self.voiceID = voiceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "JBFqnCBsd6RMkjVDRZzb" : voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "eleven_multilingual_v2" : modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.outputFormat = outputFormat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "mp3_44100_128" : outputFormat.trimmingCharacters(in: .whitespacesAndNewlines)
        self.stability = min(1.0, max(0.0, stability))
        self.similarityBoost = min(1.0, max(0.0, similarityBoost))
        self.style = min(1.0, max(0.0, style))
        self.speed = min(1.2, max(0.7, speed))
        self.useSpeakerBoost = useSpeakerBoost
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let provider = try c.decodeIfPresent(AudioProvider.self, forKey: .provider) ?? .off
        let videoModelAudio = try c.decodeIfPresent(Bool.self, forKey: .videoModelAudio) ?? false
        let voiceID = try c.decodeIfPresent(String.self, forKey: .voiceID) ?? "JBFqnCBsd6RMkjVDRZzb"
        let modelID = try c.decodeIfPresent(String.self, forKey: .modelID) ?? "eleven_multilingual_v2"
        let outputFormat = try c.decodeIfPresent(String.self, forKey: .outputFormat) ?? "mp3_44100_128"
        let stability = try c.decodeIfPresent(Double.self, forKey: .stability) ?? 0.5
        let similarityBoost = try c.decodeIfPresent(Double.self, forKey: .similarityBoost) ?? 0.75
        let style = try c.decodeIfPresent(Double.self, forKey: .style) ?? 0.0
        let speed = try c.decodeIfPresent(Double.self, forKey: .speed) ?? 1.0
        let useSpeakerBoost = try c.decodeIfPresent(Bool.self, forKey: .useSpeakerBoost) ?? true
        self.init(
            provider: provider,
            videoModelAudio: videoModelAudio,
            voiceID: voiceID,
            modelID: modelID,
            outputFormat: outputFormat,
            stability: stability,
            similarityBoost: similarityBoost,
            style: style,
            speed: speed,
            useSpeakerBoost: useSpeakerBoost
        )
    }

    public var isElevenLabsEnabled: Bool { provider == .elevenlabs }

    /// Eleven v4 / v4 Turbo models support only `stability` and `similarity_boost` (no `speed` / `style` API fields).
    public var isElevenV4: Bool {
        modelID.lowercased().hasPrefix("eleven_v4")
    }

    /// Effective speaking pace used to budget script narration word counts.
    /// Locks to `1.0` for Eleven v4 models since `voice_settings.speed` is unsupported on v4.
    public var effectiveSpeed: Double {
        isElevenV4 ? 1.0 : speed
    }

    /// Effective flag passed to video backends. Strictly `false` whenever ElevenLabs is active
    /// so the video model never wastes GPU/API work synthesizing duplicate audio.
    public var effectiveVideoModelAudio: Bool {
        isElevenLabsEnabled ? false : videoModelAudio
    }
}
