import Foundation
#if canImport(Security) && os(macOS)
import Security
#endif

public enum StudioAppearance: String, Codable, Equatable, Sendable, CaseIterable {
    case system
    case light
    case dark
}

public enum GlassTint: String, Codable, Equatable, Sendable, CaseIterable {
    case balanced
    case clear
    case smoke

    public var displayName: String {
        switch self {
        case .balanced: return "Balanced"
        case .clear: return "Clear"
        case .smoke: return "Smoke"
        }
    }
}

public enum StageMode: String, Codable, Equatable, Sendable, CaseIterable {
    case local
    case cloud
    case server

    public var displayName: String {
        switch self {
        case .local: return "Local"
        case .cloud: return "Cloud"
        case .server: return "Server"
        }
    }
}

public struct StageConfig: Codable, Equatable, Sendable {
    public var mode: StageMode
    public var localModel: String
    public var cloudProvider: String?
    public var cloudModel: String?
    public var serverURL: String?
    public var serverModel: String?

    enum CodingKeys: String, CodingKey {
        case mode
        case localModel = "local_model"
        case cloudProvider = "cloud_provider"
        case cloudModel = "cloud_model"
        case serverURL = "server_url"
        case serverModel = "server_model"
    }

    public init(
        mode: StageMode = .local,
        localModel: String,
        cloudProvider: String? = nil,
        cloudModel: String? = nil,
        serverURL: String? = nil,
        serverModel: String? = nil
    ) {
        self.mode = mode
        self.localModel = localModel
        self.cloudProvider = cloudProvider
        self.cloudModel = cloudModel
        self.serverURL = serverURL
        self.serverModel = serverModel
    }
}

public struct StudioStages: Codable, Equatable, Sendable {
    public var script: StageConfig
    public var texture: StageConfig
    public var video: StageConfig

    public init(
        script: StageConfig = StageConfig(
            mode: .local,
            localModel: "mlx-community/Qwen4-35B-A3B-4bit",
            cloudProvider: "openrouter",
            cloudModel: "qwen/qwen3.5-plus",
            serverURL: "http://localhost:11434/v1",
            serverModel: "qwen4:35b"
        ),
        texture: StageConfig = StageConfig(
            mode: .local,
            localModel: "flux1-depth-canny-8bit",
            cloudProvider: "fal",
            cloudModel: "fal-ai/flux-control-lora-depth"
        ),
        video: StageConfig = StageConfig(
            mode: .local,
            localModel: StudioModelCatalog.stillZoomVideoModelID,
            cloudProvider: "fal",
            cloudModel: "fal-ai/ltx-2.3/image-to-video/fast"
        )
    ) {
        self.script = script
        self.texture = texture
        self.video = video
    }
}

public struct RuntimeSettings: Codable, Equatable, Sendable {
    public var dry: Bool
    public var antislop: Bool
    public var promptCache: Bool
    public var kv8: Bool
    public var xgrammar: Bool
    public var qlip: Bool
    public var nag: Bool
    public var blockStreamer: Bool
    public var singleExpertLoRA: Bool
    public var evictTextEncoder: Bool
    public var upscale2x: Bool

    enum CodingKeys: String, CodingKey {
        case dry
        case antislop
        case promptCache = "prompt_cache"
        case kv8
        case xgrammar
        case qlip
        case nag
        case blockStreamer = "block_streamer"
        case singleExpertLoRA = "single_expert_lora"
        case evictTextEncoder = "evict_text_encoder"
        case upscale2x = "upscale_2x"
    }

    /// The four writing extras (`dry`, `antislop`, `promptCache`, `kv8`) are off by default: a short
    /// clip does not need them and each one is another thing that can go wrong on a live model.
    /// They return to "on" one at a time after a clean run with each.
    public init(
        dry: Bool = false,
        antislop: Bool = false,
        promptCache: Bool = false,
        kv8: Bool = false,
        xgrammar: Bool = true,
        qlip: Bool = true,
        nag: Bool = false,
        blockStreamer: Bool = false,
        singleExpertLoRA: Bool = false,
        evictTextEncoder: Bool = true,
        upscale2x: Bool = true
    ) {
        self.dry = dry
        self.antislop = antislop
        self.promptCache = promptCache
        self.kv8 = kv8
        self.xgrammar = xgrammar
        self.qlip = qlip
        self.nag = nag
        self.blockStreamer = blockStreamer
        self.singleExpertLoRA = singleExpertLoRA
        self.evictTextEncoder = evictTextEncoder
        self.upscale2x = upscale2x
    }
}

public struct StudioSettings: Codable, Equatable, Sendable {
    public static let defaultFavoriteStyles: [String] = [
        "gritty_documentary_35mm",
        "stickman_colored",
        "cel_shaded_anime",
        "clean_3d_explainer"
    ]

    public var schemaVersion: String
    /// Bumped when saved settings must be brought in line with new defaults once (see `load`).
    public var settingsRevision: Int
    public var appearance: StudioAppearance
    public var glassTint: GlassTint
    public var pauseArtDuringAI: Bool
    public var autoRefreshModels: Bool
    public var autoSelectBestModels: Bool
    public var modelBalancePreference: ModelBalancePreference
    public var ramCapGB: Int
    public var favoriteStyles: [String]
    public var review: ReviewSettings
    public var audio: AudioSettings
    public var stages: StudioStages
    public var runtime: RuntimeSettings

    /// Revision 1: writing extras off by default; unwired local picture/video models replaced.
    /// Revision 2: "avoid" prompts for LTX-2 (NAG) off by default. The video program lists that
    /// option as experimental, so it stays off until a clip has been made without it.
    public static let currentRevision: Int = 2

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case settingsRevision = "settings_revision"
        case appearance
        case glassTint = "glass_tint"
        case pauseArtDuringAI = "pause_art_during_ai"
        case autoRefreshModels = "auto_refresh_models"
        case autoSelectBestModels = "auto_select_best_models"
        case modelBalancePreference = "model_balance_preference"
        case ramCapGB = "ram_cap_gb"
        case favoriteStyles = "favorite_styles"
        case review
        case audio
        case stages
        case runtime
    }

    public init(
        schemaVersion: String = "settings.v1",
        settingsRevision: Int = StudioSettings.currentRevision,
        appearance: StudioAppearance = .system,
        glassTint: GlassTint = .balanced,
        pauseArtDuringAI: Bool = true,
        autoRefreshModels: Bool = true,
        autoSelectBestModels: Bool = false,
        modelBalancePreference: ModelBalancePreference = .auto,
        ramCapGB: Int = 36,
        favoriteStyles: [String] = StudioSettings.defaultFavoriteStyles,
        review: ReviewSettings = ReviewSettings(),
        audio: AudioSettings = AudioSettings(),
        stages: StudioStages = StudioStages(),
        runtime: RuntimeSettings = RuntimeSettings()
    ) {
        self.schemaVersion = schemaVersion
        self.settingsRevision = settingsRevision
        self.appearance = appearance
        self.glassTint = glassTint
        self.pauseArtDuringAI = pauseArtDuringAI
        self.autoRefreshModels = autoRefreshModels
        self.autoSelectBestModels = autoSelectBestModels
        self.modelBalancePreference = modelBalancePreference
        self.ramCapGB = min(44, max(16, ramCapGB))
        self.favoriteStyles = favoriteStyles
        self.review = review
        self.audio = audio
        self.stages = stages
        self.runtime = runtime
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decode(String.self, forKey: .schemaVersion)
        // Files written before revisions existed have no key: treat them as revision 0.
        self.settingsRevision = try c.decodeIfPresent(Int.self, forKey: .settingsRevision) ?? 0
        self.appearance = try c.decode(StudioAppearance.self, forKey: .appearance)
        self.glassTint = try c.decode(GlassTint.self, forKey: .glassTint)
        self.pauseArtDuringAI = try c.decode(Bool.self, forKey: .pauseArtDuringAI)
        self.autoRefreshModels = try c.decodeIfPresent(Bool.self, forKey: .autoRefreshModels) ?? true
        self.autoSelectBestModels = try c.decodeIfPresent(Bool.self, forKey: .autoSelectBestModels) ?? false
        self.modelBalancePreference = try c.decodeIfPresent(ModelBalancePreference.self, forKey: .modelBalancePreference) ?? .auto
        self.ramCapGB = min(44, max(16, try c.decode(Int.self, forKey: .ramCapGB)))
        self.favoriteStyles = try c.decodeIfPresent([String].self, forKey: .favoriteStyles) ?? Self.defaultFavoriteStyles
        self.review = try c.decodeIfPresent(ReviewSettings.self, forKey: .review) ?? ReviewSettings()
        self.audio = try c.decodeIfPresent(AudioSettings.self, forKey: .audio) ?? AudioSettings()
        self.stages = try c.decode(StudioStages.self, forKey: .stages)
        self.runtime = try c.decode(RuntimeSettings.self, forKey: .runtime)
    }

    public mutating func toggleFavoriteStyle(_ id: String) {
        if let idx = favoriteStyles.firstIndex(of: id) {
            favoriteStyles.remove(at: idx)
        } else {
            favoriteStyles.insert(id, at: 0)
        }
    }

    /// Brings settings saved by an older build in line with the current defaults. Returns the
    /// plain-words list of what changed (empty when the settings were already current).
    ///
    /// Revision 1 switches off the four writing extras and replaces a saved local picture or
    /// video model that has no working route yet. Revision 2 switches off the experimental
    /// "avoid" prompts for LTX-2. Each runs once: the revision number is stored, so anything
    /// the user switches back on afterwards stays on.
    @discardableResult
    public mutating func migrateToCurrentRevision() -> [String] {
        guard settingsRevision < Self.currentRevision else { return [] }
        var changes: [String] = []
        if settingsRevision < 1 {
            if runtime.dry { runtime.dry = false; changes.append("Avoid repeating phrases: off") }
            if runtime.antislop { runtime.antislop = false; changes.append("Block AI-sounding clichés: off") }
            if runtime.promptCache { runtime.promptCache = false; changes.append("Reuse prompt memory: off") }
            if runtime.kv8 { runtime.kv8 = false; changes.append("Compress writing memory: off") }
            if !StudioModelCatalog.isWiredLocalTextureModel(stages.texture.localModel) {
                changes.append("Local picture model \(stages.texture.localModel) is not available yet: using \(StudioModelCatalog.defaultLocalTextureModelID)")
                stages.texture.localModel = StudioModelCatalog.defaultLocalTextureModelID
            }
            if !StudioModelCatalog.isWiredLocalVideoModel(stages.video.localModel) {
                changes.append("Local video model \(stages.video.localModel) is not available yet: using the slow zoom on each picture")
                stages.video.localModel = StudioModelCatalog.stillZoomVideoModelID
            }
        }
        if settingsRevision < 2 {
            if runtime.nag { runtime.nag = false; changes.append("Follow \"avoid\" prompts on LTX-2: off (experimental in the video program)") }
        }
        settingsRevision = Self.currentRevision
        return changes
    }

    /// Loads `settings.v1.json` or returns defaults if absent or unreadable.
    /// Settings saved by an older build are migrated in memory (see `migrateToCurrentRevision`).
    /// Nothing is written here; the migrated values are stored the next time settings are saved.
    public static func load(from url: URL = StudioPaths().settingsFile) -> StudioSettings {
        loadReportingMigration(from: url).settings
    }

    /// Same as `load`, and also returns the plain-words list of what the migration changed so an
    /// app can tell the user once (and then save, which stores the new revision).
    public static func loadReportingMigration(
        from url: URL = StudioPaths().settingsFile
    ) -> (settings: StudioSettings, migrationNotes: [String], wasMigrated: Bool) {
        guard FileManager.default.fileExists(atPath: url.path),
              var decoded = try? AtomicIO.readJSON(StudioSettings.self, from: url) else {
            return (StudioSettings(), [], false)
        }
        decoded.ramCapGB = min(44, max(16, decoded.ramCapGB))
        let needsMigration = decoded.settingsRevision < Self.currentRevision
        let notes = needsMigration ? decoded.migrateToCurrentRevision() : []
        return (decoded, notes, needsMigration)
    }

    /// Saves atomically to `settings.v1.json` and optionally notifies sibling Studio apps.
    public func save(to url: URL = StudioPaths().settingsFile, notify: Bool = true) throws {
        var copy = self
        copy.ramCapGB = min(44, max(16, copy.ramCapGB))
        try AtomicIO.writeJSON(copy, to: url)
        #if os(macOS)
        if notify {
            WakeSignal.postSettingsChanged()
        }
        #endif
    }

    public var effectiveModeLabel: String {
        let modes: Set<StageMode> = [stages.script.mode, stages.texture.mode, stages.video.mode]
        if modes == [.local] { return "Local" }
        if modes == [.cloud] { return "Cloud" }
        if modes == [.server] { return "Server" }
        return "Hybrid"
    }

    public var effectivePreset: ExecutionPreset {
        if stages.script.mode == .local && stages.texture.mode == .local && stages.video.mode == .local {
            return .local
        }
        if stages.script.mode == .cloud && stages.texture.mode == .cloud && stages.video.mode == .cloud {
            return .cloud
        }
        return .hybrid
    }

    /// Compact summary of active per-stage modes (e.g. "Cloud Script · Local Texture · Cloud Video").
    public var stageSummary: String {
        "\(stages.script.mode.displayName) Script · \(stages.texture.mode.displayName) Texture · \(stages.video.mode.displayName) Video"
    }

    /// Applies a 1-click execution preset. `hybrid` keeps 3D/texture/FFmpeg local while sending
    /// the heavy Script LLM and Video DiT stages to cloud APIs.
    public mutating func applyPreset(_ preset: ExecutionPreset) {
        switch preset {
        case .local:
            stages.script.mode = .local
            stages.texture.mode = .local
            stages.video.mode = .local
        case .hybrid:
            stages.script.mode = .cloud
            stages.texture.mode = .local
            stages.video.mode = .cloud
        case .cloud:
            stages.script.mode = .cloud
            stages.texture.mode = .cloud
            stages.video.mode = .cloud
        }
    }

    /// Returns the required `iogpu.wired_limit_mb` sysctl ceiling when cap exceeds macOS default ~36 GB.
    public var requiredWiredLimitMB: Int? {
        ramCapGB > 36 ? ramCapGB * 1024 : nil
    }
}

public enum ExecutionPreset: String, Codable, Equatable, Sendable, CaseIterable, Identifiable {
    case local
    case hybrid
    case cloud

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .local: return "Local"
        case .hybrid: return "Hybrid"
        case .cloud: return "Cloud"
        }
    }
}

public enum ModelUpgradeReason: String, Codable, Equatable, Sendable {
    case accuracy
    case efficiency
    case both

    public var badgeLabel: String {
        switch self {
        case .accuracy: return "+Accuracy"
        case .efficiency: return "+Efficiency"
        case .both: return "+Accuracy & Efficiency"
        }
    }
}

public struct ModelCatalogEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let estRAMGB: Int
    public let note: String
    public let runtimeHint: String
    public let accuracyScore: Double
    public let efficiencyScore: Double
    public let upgradeReason: ModelUpgradeReason?
    public let benchmarkSource: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case estRAMGB = "est_ram_gb"
        case note
        case runtimeHint = "runtime_hint"
        case accuracyScore = "accuracy_score"
        case efficiencyScore = "efficiency_score"
        case upgradeReason = "upgrade_reason"
        case benchmarkSource = "benchmark_source"
    }

    public init(
        id: String,
        name: String,
        estRAMGB: Int,
        note: String,
        runtimeHint: String = "mlx-lm",
        accuracyScore: Double = 80,
        efficiencyScore: Double = 80,
        upgradeReason: ModelUpgradeReason? = nil,
        benchmarkSource: String? = nil
    ) {
        self.id = id
        self.name = name
        self.estRAMGB = estRAMGB
        self.note = note
        self.runtimeHint = runtimeHint
        self.accuracyScore = accuracyScore
        self.efficiencyScore = efficiencyScore
        self.upgradeReason = upgradeReason
        self.benchmarkSource = benchmarkSource
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.estRAMGB = try c.decode(Int.self, forKey: .estRAMGB)
        self.note = try c.decode(String.self, forKey: .note)
        self.runtimeHint = try c.decodeIfPresent(String.self, forKey: .runtimeHint) ?? "mlx-lm"
        self.accuracyScore = try c.decodeIfPresent(Double.self, forKey: .accuracyScore) ?? 80
        self.efficiencyScore = try c.decodeIfPresent(Double.self, forKey: .efficiencyScore) ?? 80
        self.upgradeReason = try c.decodeIfPresent(ModelUpgradeReason.self, forKey: .upgradeReason)
        self.benchmarkSource = try c.decodeIfPresent(String.self, forKey: .benchmarkSource)
    }

    public func withUpgradeReason(_ reason: ModelUpgradeReason?) -> ModelCatalogEntry {
        ModelCatalogEntry(
            id: id,
            name: name,
            estRAMGB: estRAMGB,
            note: note,
            runtimeHint: runtimeHint,
            accuracyScore: accuracyScore,
            efficiencyScore: efficiencyScore,
            upgradeReason: reason,
            benchmarkSource: benchmarkSource
        )
    }
}

public struct CloudModelEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let provider: String
    public let name: String
    public let priceNote: String
    public let note: String
    public let accuracyScore: Double
    public let efficiencyScore: Double
    public let upgradeReason: ModelUpgradeReason?
    public let benchmarkSource: String?

    enum CodingKeys: String, CodingKey {
        case id
        case provider
        case name
        case priceNote = "price_note"
        case note
        case accuracyScore = "accuracy_score"
        case efficiencyScore = "efficiency_score"
        case upgradeReason = "upgrade_reason"
        case benchmarkSource = "benchmark_source"
    }

    public init(
        id: String,
        provider: String,
        name: String,
        priceNote: String,
        note: String,
        accuracyScore: Double = 80,
        efficiencyScore: Double = 80,
        upgradeReason: ModelUpgradeReason? = nil,
        benchmarkSource: String? = nil
    ) {
        self.id = id
        self.provider = provider
        self.name = name
        self.priceNote = priceNote
        self.note = note
        self.accuracyScore = accuracyScore
        self.efficiencyScore = efficiencyScore
        self.upgradeReason = upgradeReason
        self.benchmarkSource = benchmarkSource
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.provider = try c.decode(String.self, forKey: .provider)
        self.name = try c.decode(String.self, forKey: .name)
        self.priceNote = try c.decode(String.self, forKey: .priceNote)
        self.note = try c.decode(String.self, forKey: .note)
        self.accuracyScore = try c.decodeIfPresent(Double.self, forKey: .accuracyScore) ?? 80
        self.efficiencyScore = try c.decodeIfPresent(Double.self, forKey: .efficiencyScore) ?? 80
        self.upgradeReason = try c.decodeIfPresent(ModelUpgradeReason.self, forKey: .upgradeReason)
        self.benchmarkSource = try c.decodeIfPresent(String.self, forKey: .benchmarkSource)
    }

    public func withUpgradeReason(_ reason: ModelUpgradeReason?) -> CloudModelEntry {
        CloudModelEntry(
            id: id,
            provider: provider,
            name: name,
            priceNote: priceNote,
            note: note,
            accuracyScore: accuracyScore,
            efficiencyScore: efficiencyScore,
            upgradeReason: reason,
            benchmarkSource: benchmarkSource
        )
    }
}

public struct AudioModelEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let note: String
    public let accuracyScore: Double
    public let efficiencyScore: Double
    public let upgradeReason: ModelUpgradeReason?
    public let benchmarkSource: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case note
        case accuracyScore = "accuracy_score"
        case efficiencyScore = "efficiency_score"
        case upgradeReason = "upgrade_reason"
        case benchmarkSource = "benchmark_source"
    }

    public init(
        id: String,
        name: String,
        note: String,
        accuracyScore: Double = 80,
        efficiencyScore: Double = 80,
        upgradeReason: ModelUpgradeReason? = nil,
        benchmarkSource: String? = nil
    ) {
        self.id = id
        self.name = name
        self.note = note
        self.accuracyScore = accuracyScore
        self.efficiencyScore = efficiencyScore
        self.upgradeReason = upgradeReason
        self.benchmarkSource = benchmarkSource
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.note = try c.decode(String.self, forKey: .note)
        self.accuracyScore = try c.decodeIfPresent(Double.self, forKey: .accuracyScore) ?? 80
        self.efficiencyScore = try c.decodeIfPresent(Double.self, forKey: .efficiencyScore) ?? 80
        self.upgradeReason = try c.decodeIfPresent(ModelUpgradeReason.self, forKey: .upgradeReason)
        self.benchmarkSource = try c.decodeIfPresent(String.self, forKey: .benchmarkSource)
    }

    public func withUpgradeReason(_ reason: ModelUpgradeReason?) -> AudioModelEntry {
        AudioModelEntry(
            id: id,
            name: name,
            note: note,
            accuracyScore: accuracyScore,
            efficiencyScore: efficiencyScore,
            upgradeReason: reason,
            benchmarkSource: benchmarkSource
        )
    }
}

public enum StudioModelCatalog {
    public static let scriptModels: [ModelCatalogEntry] = [
        ModelCatalogEntry(id: "mlx-community/Qwen4-35B-A3B-4bit", name: "Qwen4-35B-A3B (4-bit)", estRAMGB: 34, note: "MoE 3B active · ~100 tok/s on M5 Pro · requires mlx-vlm", runtimeHint: "mlx-vlm", accuracyScore: 92, efficiencyScore: 88, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "mlx-community/Qwen3.6-35B-A3B-8bit", name: "Qwen3.6-35B-A3B (8-bit)", estRAMGB: 39, note: "MoE 8-bit near-lossless · 40+ GB cap", runtimeHint: "mlx-lm", accuracyScore: 91, efficiencyScore: 76, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "mlx-community/Qwen3.6-35B-A3B-4bit", name: "Qwen3.6-35B-A3B (4-bit)", estRAMGB: 22, note: "MoE 4-bit · fast fits 30 GB cap", runtimeHint: "mlx-lm", accuracyScore: 88, efficiencyScore: 91, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "mlx-community/Qwen3.8-27B-8bit", name: "Qwen3.8-27B (8-bit)", estRAMGB: 31, note: "Dense 27B 8-bit · strong prose nuance", runtimeHint: "mlx-lm", accuracyScore: 90, efficiencyScore: 70, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "mlx-community/Qwen3.8-27B-4bit", name: "Qwen3.8-27B (4-bit)", estRAMGB: 17, note: "Dense 27B 4-bit · balanced", runtimeHint: "mlx-lm", accuracyScore: 86, efficiencyScore: 84, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "mlx-community/gemma-4-31b-it-8bit", name: "Gemma 4 31B (8-bit)", estRAMGB: 35, note: "Dense 31B 8-bit · crisp writing · requires mlx-vlm", runtimeHint: "mlx-vlm", accuracyScore: 91, efficiencyScore: 68, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "mlx-community/gemma-4-31b-it-4bit", name: "Gemma 4 31B (4-bit)", estRAMGB: 20, note: "Dense 31B 4-bit · requires mlx-vlm", runtimeHint: "mlx-vlm", accuracyScore: 87, efficiencyScore: 82, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "mlx-community/gemma-4-26b-a4b-it-8bit", name: "Gemma 4 26B-A4B (8-bit)", estRAMGB: 30, note: "MoE 4B active 8-bit · requires mlx-vlm", runtimeHint: "mlx-vlm", accuracyScore: 89, efficiencyScore: 85, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "mlx-community/Qwen3-30B-A3B-4bit-DWQ", name: "Qwen3-30B-A3B (4-bit DWQ)", estRAMGB: 18, note: "MoE 3B active · proven 30 GB starter default", runtimeHint: "mlx-lm", accuracyScore: 85, efficiencyScore: 92, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "mlx-community/Mistral-Small-3.2-24B-Instruct-2506-4bit", name: "Mistral Small 3.2 24B (4-bit)", estRAMGB: 15, note: "Dense 24B · strong prose rhythm", runtimeHint: "mlx-lm", accuracyScore: 84, efficiencyScore: 87, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "mlx-community/Qwen3-14B-4bit", name: "Qwen3-14B (4-bit)", estRAMGB: 9, note: "Dense 14B · lightweight & fast", runtimeHint: "mlx-lm", accuracyScore: 80, efficiencyScore: 93, benchmarkSource: "Built-in baseline")
    ]

    public static let textureModels: [ModelCatalogEntry] = [
        ModelCatalogEntry(id: "flux1-depth-canny-8bit", name: "FLUX.1 Depth (8-bit)", estRAMGB: 24, note: "mflux · 18 GB download · sharpest geometry", runtimeHint: "mflux", accuracyScore: 88, efficiencyScore: 78, benchmarkSource: "Built-in baseline"),
        // The id says 4-bit for compatibility with saved settings. mflux publishes no 4-bit pack of
        // the depth model, so this choice downloads and runs the 6-bit pack (see `downloadRepoID`).
        ModelCatalogEntry(id: "flux1-depth-canny-4bit", name: "FLUX.1 Depth (6-bit, smaller)", estRAMGB: 16, note: "mflux · 13.8 GB download · lower memory", runtimeHint: "mflux", accuracyScore: 83, efficiencyScore: 90, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "flux3-image-klein", name: "FLUX 3 Image Klein", estRAMGB: 32, note: "High-detail next-gen texture pass · 36+ GB cap", runtimeHint: "mflux", accuracyScore: 93, efficiencyScore: 72, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "qwen-image-2.1-turbo", name: "Qwen Image 2.1 Turbo", estRAMGB: 26, note: "Fast prompt-faithful keyframe renderer", runtimeHint: "mflux", accuracyScore: 89, efficiencyScore: 86, benchmarkSource: "Built-in baseline")
    ]

    public static let videoModels: [ModelCatalogEntry] = [
        // The two LTX-2.3 packs run through ltx-2-mlx (see `localVideoSpec`). Download sizes are
        // the files the app fetches (measured on Hugging Face); the memory figures are the model
        // file plus working room, not measurements on a Mac.
        ModelCatalogEntry(id: "ltx2.3", name: "LTX-2.3 fast (8-bit)", estRAMGB: 30, note: "AI video from each picture · 37.8 GB download (29.8 GB model + 8.1 GB text encoder)", runtimeHint: "ltx-2-mlx", accuracyScore: 86, efficiencyScore: 78, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "ltx2.3-q4", name: "LTX-2.3 fast (4-bit, smaller)", estRAMGB: 21, note: "AI video from each picture · 28.6 GB download (20.5 GB model + 8.1 GB text encoder) · lower memory", runtimeHint: "ltx-2-mlx", accuracyScore: 82, efficiencyScore: 86, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "ltx2.5", name: "LTX-2.5 (Q8)", estRAMGB: 36, note: "Sharper motion · audio-capable (off by default) · 40 GB cap", runtimeHint: "ltx-2-mlx-swift", accuracyScore: 90, efficiencyScore: 82, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "wan2.2-5b", name: "Wan 2.2 TI2V-5B", estRAMGB: 18, note: "Lightweight video-only (no audio)", runtimeHint: "mlx-video", accuracyScore: 79, efficiencyScore: 92, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "wan2.2-a14b", name: "Wan 2.2 A14B (FP8 Dual-Expert)", estRAMGB: 38, note: "Top fidelity · video-only · 40–44 GB cap", runtimeHint: "mlx-video", accuracyScore: 92, efficiencyScore: 68, benchmarkSource: "Built-in baseline"),
        ModelCatalogEntry(id: "hunyuan1.5", name: "HunyuanVideo 1.5", estRAMGB: 36, note: "Cinematic motion · video-only · 40 GB cap", runtimeHint: "mlx-video", accuracyScore: 89, efficiencyScore: 74, benchmarkSource: "Built-in baseline")
    ]

    // MARK: Local models that have a working route today

    /// Local "video model" that needs no video AI: a slow FFmpeg zoom on each painted picture.
    public static let stillZoomVideoModelID = "still-zoom"
    /// Catalog entry for the zoom route. It is not model weights: nothing to download, no AI memory.
    public static let stillZoomVideoEntry = ModelCatalogEntry(
        id: stillZoomVideoModelID,
        name: "Slow zoom on each picture (FFmpeg)",
        estRAMGB: 0,
        note: "No video AI needed · nothing to download · fastest",
        runtimeHint: "ffmpeg",
        accuracyScore: 70,
        efficiencyScore: 99,
        benchmarkSource: "Built-in baseline"
    )
    /// Local picture model used when a saved choice is not wired up.
    public static let defaultLocalTextureModelID = "flux1-depth-canny-8bit"

    /// Local picture models the video worker can really run (through mflux).
    public static let wiredLocalTextureModelIDs: Set<String> = [
        "flux1-depth-canny-8bit",
        "flux1-depth-canny-4bit"
    ]

    /// Local video routes the video worker can really run: the zoom route and the LTX-2.3 packs
    /// (through ltx-2-mlx). The other AI video models in `videoModels` are listed for later:
    /// no working program for them is installed yet.
    public static let wiredLocalVideoModelIDs: Set<String> = [
        stillZoomVideoModelID,
        "ltx2.3",
        "ltx2.3-q4"
    ]

    /// Local video routes that automatic model selection may switch on. An AI video model
    /// joins this list only after it has made a clip on a real Mac; until then it is offered
    /// in the pickers but never chosen for the user.
    public static let autoSelectableVideoModelIDs: Set<String> = [
        stillZoomVideoModelID
    ]

    /// The text encoder every LTX-2.3 pack needs (Gemma 3 12B, 4-bit, 8.1 GB). It is a separate
    /// Hugging Face repo, downloaded together with the pack.
    public static let ltxTextEncoderRepoID = "mlx-community/gemma-3-12b-it-4bit"

    /// What the video step loads for a wired local AI video model.
    public struct LocalVideoSpec: Equatable, Sendable {
        /// Hugging Face repo of the model pack (the repo the Download button fetches first).
        public let packRepoID: String
        /// Hugging Face repo of the text encoder the model needs.
        public let textEncoderRepoID: String
        /// Short name for log lines, e.g. "LTX-2.3 fast (8-bit)".
        public let label: String

        public init(packRepoID: String, textEncoderRepoID: String, label: String) {
            self.packRepoID = packRepoID
            self.textEncoderRepoID = textEncoderRepoID
            self.label = label
        }
    }

    /// The pack and text encoder of a wired local AI video model. Nil for the zoom route and
    /// for a model that has no working route.
    public static func localVideoSpec(for localID: String) -> LocalVideoSpec? {
        let id = localID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard id != stillZoomVideoModelID, wiredLocalVideoModelIDs.contains(id) else { return nil }
        let label = videoModels.first(where: { $0.id == id })?.name ?? id
        return LocalVideoSpec(packRepoID: downloadRepoID(for: id), textEncoderRepoID: ltxTextEncoderRepoID, label: label)
    }

    /// Every Hugging Face repo that must be on disk before a local model choice can run, in
    /// download order. One repo for most models; an LTX-2.3 pack also needs its text encoder.
    /// Empty for a choice that is not model weights (the zoom route).
    public static func requiredRepoIDs(for localID: String) -> [String] {
        guard needsModelDownload(localID) else { return [] }
        if let video = localVideoSpec(for: localID) {
            return [video.packRepoID, video.textEncoderRepoID]
        }
        return [downloadRepoID(for: localID)]
    }

    /// The next repo to download for a local model choice: the first required one that is not
    /// in `cachedRepoIDs` (names compared without regard to case). Nil when all are on disk.
    public static func nextRepoToDownload(for localID: String, cachedRepoIDs: [String]) -> String? {
        let cached = Set(cachedRepoIDs.map { $0.lowercased() })
        return requiredRepoIDs(for: localID).first { !cached.contains($0.lowercased()) }
    }

    /// True when every repo a local model choice needs is in `cachedRepoIDs`.
    public static func isFullyDownloaded(_ localID: String, cachedRepoIDs: [String]) -> Bool {
        nextRepoToDownload(for: localID, cachedRepoIDs: cachedRepoIDs) == nil
    }

    /// The repo a model's row in the Models tab is about right now: the one being downloaded
    /// (when it belongs to this model), else the first one still missing, else its main repo.
    public static func activeDownloadRepoID(for localID: String, cachedRepoIDs: [String], downloadingRepoID: String?) -> String {
        if let downloading = downloadingRepoID?.lowercased(),
           let match = requiredRepoIDs(for: localID).first(where: { $0.lowercased() == downloading }) {
            return match
        }
        return nextRepoToDownload(for: localID, cachedRepoIDs: cachedRepoIDs) ?? downloadRepoID(for: localID)
    }

    /// One line naming the downloads of a model that needs more than one, with "(done)" after
    /// each that is on disk. Nil for a model with a single download.
    public static func downloadPartsNote(for localID: String, cachedRepoIDs: [String]) -> String? {
        let required = requiredRepoIDs(for: localID)
        guard required.count > 1 else { return nil }
        let cached = Set(cachedRepoIDs.map { $0.lowercased() })
        let parts = required.map { cached.contains($0.lowercased()) ? "\($0) (done)" : $0 }
        let count = required.count == 2 ? "Two" : "\(required.count)"
        return "\(count) downloads: " + parts.joined(separator: " + ")
    }

    public static func isWiredLocalTextureModel(_ id: String) -> Bool {
        wiredLocalTextureModelIDs.contains(id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public static func isWiredLocalVideoModel(_ id: String) -> Bool {
        wiredLocalVideoModelIDs.contains(id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// False for local choices that are not model weights (nothing to download or cache).
    public static func needsModelDownload(_ localID: String) -> Bool {
        localID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != stillZoomVideoModelID
    }

    /// What the picture step loads for a wired local picture model: the mflux bit level and the
    /// pre-packed Hugging Face repo of that level. It is the repo the Download button fetches
    /// (`downloadRepoID`), so a downloaded model is exactly the one the picture step uses.
    /// Returns nil for a model that has no working route.
    public static func localPictureSpec(for localID: String) -> (quantize: Int, repoID: String)? {
        let id = localID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard wiredLocalTextureModelIDs.contains(id) else { return nil }
        let repo = downloadRepoID(for: id)
        // Pre-packed mflux repos end in "-q<bits>".
        guard let tail = repo.split(separator: "-").last, tail.hasPrefix("q"), let bits = Int(tail.dropFirst()) else {
            return nil
        }
        return (bits, repo)
    }

    /// Built-in local picture models offered in pickers (wired ones only).
    public static var selectableTextureModels: [ModelCatalogEntry] {
        textureModels.filter { isWiredLocalTextureModel($0.id) }
    }

    /// Built-in local video routes offered in pickers: the zoom route plus any wired AI model.
    public static var selectableVideoModels: [ModelCatalogEntry] {
        [stillZoomVideoEntry] + videoModels.filter { isWiredLocalVideoModel($0.id) }
    }

    public static let cloudScriptModels: [CloudModelEntry] = [
        CloudModelEntry(id: "deepseek/deepseek-v4-flash", provider: "openrouter", name: "DeepSeek V4 Flash", priceNote: "$0.09/$0.18 /1M", note: "Ultra-budget · fast iteration", accuracyScore: 84, efficiencyScore: 94, benchmarkSource: "Built-in baseline"),
        CloudModelEntry(id: "qwen/qwen3.5-plus", provider: "openrouter", name: "Qwen 3.5 Plus", priceNote: "$0.30/$1.80 /1M", note: "Balanced default · strong JSON & 3D scene code", accuracyScore: 89, efficiencyScore: 87, benchmarkSource: "Built-in baseline"),
        CloudModelEntry(id: "deepseek/deepseek-v4-pro", provider: "openrouter", name: "DeepSeek V4 Pro", priceNote: "$0.90/$1.50 /1M", note: "Strong spatial coding & reasoning", accuracyScore: 91, efficiencyScore: 84, benchmarkSource: "Built-in baseline"),
        CloudModelEntry(id: "google/gemini-3-flash-preview", provider: "openrouter", name: "Gemini 3 Flash", priceNote: "~$0.25/$1.50 /1M", note: "Fast, large context", accuracyScore: 88, efficiencyScore: 89, benchmarkSource: "Built-in baseline"),
        CloudModelEntry(id: "anthropic/claude-sonnet-4.6", provider: "openrouter", name: "Claude Sonnet 4.6", priceNote: "$3/$15 /1M", note: "Best natural writing ($0.30 cached in)", accuracyScore: 94, efficiencyScore: 72, benchmarkSource: "Built-in baseline"),
        CloudModelEntry(id: "claude-sonnet-4-6", provider: "anthropic", name: "Claude Sonnet 4.6 (Direct)", priceNote: "$3/$15 /1M", note: "Direct Anthropic API (no OpenRouter fee)", accuracyScore: 94, efficiencyScore: 73, benchmarkSource: "Built-in baseline")
    ]

    public static let cloudTextureModels: [CloudModelEntry] = [
        CloudModelEntry(id: "fal-ai/flux-control-lora-depth", provider: "fal", name: "FLUX Control LoRA Depth", priceNote: "$0.04 /MP", note: "Follows 3D depth pass", accuracyScore: 89, efficiencyScore: 84, benchmarkSource: "Built-in baseline"),
        CloudModelEntry(id: "fal-ai/flux-control-lora-canny", provider: "fal", name: "FLUX Control LoRA Canny", priceNote: "$0.04 /MP", note: "Follows 3D outline/lineart pass", accuracyScore: 88, efficiencyScore: 84, benchmarkSource: "Built-in baseline")
    ]

    public static let cloudVideoModels: [CloudModelEntry] = [
        CloudModelEntry(id: "fal-ai/ltx-2.3/image-to-video/fast", provider: "fal", name: "LTX-2.3 Fast (I2V)", priceNote: "from $0.04/s", note: "Budget · 1080p · optional audio (off by default) · 6–20s", accuracyScore: 83, efficiencyScore: 94, benchmarkSource: "Built-in baseline"),
        CloudModelEntry(id: "fal-ai/ltx-2.3-quality/render-to-real", provider: "fal", name: "LTX-2.3 Render-to-Real", priceNote: "$0.0024 /MP", note: "Best 3D lock · uses 3D blockout video + first frame", accuracyScore: 90, efficiencyScore: 91, benchmarkSource: "Built-in baseline"),
        CloudModelEntry(id: "lightricks/ltx-2.5/image-to-video/fast", provider: "fal", name: "LTX-2.5 Fast (I2V)", priceNote: "$0.09/s (720p)", note: "Higher fidelity · optional audio (off by default)", accuracyScore: 88, efficiencyScore: 85, benchmarkSource: "Built-in baseline"),
        CloudModelEntry(id: "lightricks/ltx-2.5/image-to-video/pro", provider: "fal", name: "LTX-2.5 Pro (I2V)", priceNote: "$0.12/s (720p)", note: "Top LTX fidelity · optional audio (off by default) · 6/8/10s", accuracyScore: 91, efficiencyScore: 79, benchmarkSource: "Built-in baseline"),
        CloudModelEntry(id: "fal-ai/wan-22-vace-fun-a14b/depth", provider: "fal", name: "Wan 2.2 VACE A14B Depth", priceNote: "$0.10/s", note: "Video-only · follows 3D depth sequence + start/end frame", accuracyScore: 92, efficiencyScore: 81, benchmarkSource: "Built-in baseline")
    ]

    public static let vlmCriticModels: [CloudModelEntry] = [
        CloudModelEntry(id: "google/gemini-3-flash-preview", provider: "openrouter", name: "Gemini 3 Flash (Vision)", priceNote: "~$0.25/$1.50 /1M", note: "Fast multimodal frame critic (default)", accuracyScore: 88, efficiencyScore: 91, benchmarkSource: "Built-in baseline"),
        CloudModelEntry(id: "anthropic/claude-sonnet-4.6", provider: "openrouter", name: "Claude Sonnet 4.6 (Vision)", priceNote: "$3/$15 /1M", note: "High-precision framing & artifact inspection", accuracyScore: 93, efficiencyScore: 72, benchmarkSource: "Built-in baseline")
    ]

    public static func requiredEnvKey(forProvider provider: String?) -> String? {
        switch (provider ?? "").lowercased() {
        case "openrouter": return "OPENROUTER_API_KEY"
        case "anthropic": return "ANTHROPIC_API_KEY"
        case "openai": return "OPENAI_API_KEY"
        case "gemini", "google": return "GEMINI_API_KEY"
        case "fal", "fal.ai": return "FAL_KEY"
        case "replicate": return "REPLICATE_API_TOKEN"
        case "elevenlabs": return "ELEVENLABS_API_KEY"
        default: return nil
        }
    }

    public static let apiKeyNames: [(env: String, label: String)] = [
        ("OPENROUTER_API_KEY", "OpenRouter"),
        ("ANTHROPIC_API_KEY", "Anthropic (Claude)"),
        ("GEMINI_API_KEY", "Google Gemini"),
        ("OPENAI_API_KEY", "OpenAI"),
        ("FAL_KEY", "fal.ai (Texture / Video)"),
        ("ELEVENLABS_API_KEY", "ElevenLabs (Voiceover TTS)"),
        ("REPLICATE_API_TOKEN", "Replicate"),
        ("HF_TOKEN", "Hugging Face (gated models)")
    ]

    /// Maps local texture/video stage aliases (e.g. `flux1-depth-canny-8bit`, `ltx2.5`) to
    /// downloadable Hugging Face MLX repositories; passes `owner/repo` IDs through unchanged.
    public static func downloadRepoID(for localID: String) -> String {
        let trimmed = localID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("/") { return trimmed }
        switch trimmed.lowercased() {
        case "flux1-depth-canny-8bit":
            return "mflux-community/flux-1-dev-depth-mflux-q8"
        case "flux1-depth-canny-4bit":
            return "mflux-community/flux-1-dev-depth-mflux-q6"
        case "z-image-turbo-controlnet-8bit":
            return "mflux-community/z-image-turbo-mflux-q8"
        case "flux3-image-klein":
            return "black-forest-labs/FLUX.1-Depth-dev"
        case "qwen-image-2.1-turbo":
            return "mflux-community/z-image-turbo-mflux-q8"
        case "ltx2.5", "ltx-2.5-mlx-q8":
            return "mlx-community/ltx-2.5-mlx-q8"
        case "ltx2.3", "ltx-2.3-22b-distilled-int8":
            return "dgrauet/ltx-2.3-mlx-q8"
        case "ltx2.3-q4":
            return "dgrauet/ltx-2.3-mlx-q4"
        case "wan2.2-5b", "wan-2.2-ti2v-5b":
            return "Wan-AI/Wan2.2-TI2V-5B"
        case "wan2.2-a14b", "wan-2.2-a14b-fp8-dual":
            return "Wan-AI/Wan2.2-I2V-A14B"
        case "hunyuan1.5", "hunyuanvideo-1.5":
            return "tencent/HunyuanVideo-1.5"
        default:
            return trimmed
        }
    }
}

public enum StudioKeychain {
    private static let service = "com.brokesh.studiopipeline"

    public static func hasKey(_ account: String) -> Bool {
        read(account) != nil
    }

    /// Reads an API key from the process environment first, falling back to macOS Keychain.
    public static func resolveSecret(_ envName: String) -> String? {
        if let fromEnv = ProcessInfo.processInfo.environment[envName]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !fromEnv.isEmpty {
            return fromEnv
        }
        return read(envName)
    }

    /// Returns a dictionary of all API keys currently saved in macOS Keychain for injecting into worker processes.
    public static func environmentOverrides() -> [String: String] {
        var result: [String: String] = [:]
        for item in StudioModelCatalog.apiKeyNames {
            if let secret = read(item.env), !secret.isEmpty {
                result[item.env] = secret
            }
        }
        return result
    }

    public static func read(_ account: String) -> String? {
        #if canImport(Security) && os(macOS)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
        #else
        return nil
        #endif
    }

    @discardableResult
    public static func save(_ value: String, for account: String) -> Bool {
        #if canImport(Security) && os(macOS)
        guard let data = value.data(using: .utf8) else { return false }
        delete(account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
        #else
        return false
        #endif
    }

    @discardableResult
    public static func delete(_ account: String) -> Bool {
        #if canImport(Security) && os(macOS)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
        #else
        return false
        #endif
    }
}
