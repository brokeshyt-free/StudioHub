import Foundation

/// User-selectable bias between accuracy and efficiency when auto-selecting a pipeline combo.
public enum ModelBalancePreference: String, Codable, Equatable, Sendable, CaseIterable, Identifiable {
    case auto
    case balanced
    case accuracy
    case efficiency

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (From Request)"
        case .balanced: return "Balanced"
        case .accuracy: return "Max Accuracy"
        case .efficiency: return "Fast & Light"
        }
    }

    public var shortLabel: String {
        switch self {
        case .auto: return "Auto"
        case .balanced: return "Balanced"
        case .accuracy: return "Accuracy"
        case .efficiency: return "Fast"
        }
    }
}

/// High-level creative/technical intent inferred from the user's request, duration, and style.
public enum ModelRecommendationIntent: String, Codable, Equatable, Sendable, CaseIterable {
    case balancedStudio = "balanced_studio"
    case cinematicFidelity = "cinematic_fidelity"
    case technicalPrecision = "technical_precision"
    case stylizedLineart = "stylized_lineart"
    case fastDraft = "fast_draft"
    case longForm = "long_form"
    case expressiveNarration = "expressive_narration"

    public var displayName: String {
        switch self {
        case .balancedStudio: return "Balanced Studio"
        case .cinematicFidelity: return "Cinematic Fidelity"
        case .technicalPrecision: return "3D Technical Precision"
        case .stylizedLineart: return "Stylized / Lineart"
        case .fastDraft: return "Fast Draft & Iteration"
        case .longForm: return "Long-Form Throughput"
        case .expressiveNarration: return "Expressive Voice & Story"
        }
    }
}

/// Inputs driving deterministic model combination recommendation.
public struct ModelRecommendationInput: Equatable, Sendable {
    public var userRequest: String
    public var ramCapGB: Int
    public var preset: ExecutionPreset
    public var preserveStageModes: Bool
    public var scriptStageMode: StageMode?
    public var textureStageMode: StageMode?
    public var videoStageMode: StageMode?
    public var balancePreference: ModelBalancePreference
    public var durationSec: Double
    public var stylePack: StylePack?
    public var elevenLabsEnabled: Bool
    public var vlmReviewEnabled: Bool
    public var blockStreamerEnabled: Bool
    public var availableKeys: Set<String>
    /// When false (the default), local picture and video picks come only from models that have a
    /// working route in the video worker today. Set true to score the full built-in catalog.
    public var includeUnwiredLocalModels: Bool
    /// The AI video model the user picked by hand (nil when the choice is the zoom route). The
    /// app does not choose an AI video model by itself yet, but it does not take the user's
    /// own choice away either: with this set, the local video pick stays this model.
    public var keepLocalVideoModelID: String?

    public init(
        userRequest: String = "",
        ramCapGB: Int = 30,
        preset: ExecutionPreset = .local,
        preserveStageModes: Bool = false,
        scriptStageMode: StageMode? = nil,
        textureStageMode: StageMode? = nil,
        videoStageMode: StageMode? = nil,
        balancePreference: ModelBalancePreference = .auto,
        durationSec: Double = 15.0,
        stylePack: StylePack? = nil,
        elevenLabsEnabled: Bool = false,
        vlmReviewEnabled: Bool = false,
        blockStreamerEnabled: Bool = false,
        availableKeys: Set<String> = [],
        includeUnwiredLocalModels: Bool = false,
        keepLocalVideoModelID: String? = nil
    ) {
        self.userRequest = userRequest
        self.ramCapGB = min(44, max(16, ramCapGB))
        self.preset = preset
        self.preserveStageModes = preserveStageModes
        self.scriptStageMode = scriptStageMode
        self.textureStageMode = textureStageMode
        self.videoStageMode = videoStageMode
        self.balancePreference = balancePreference
        self.durationSec = max(4.0, durationSec)
        self.stylePack = stylePack
        self.elevenLabsEnabled = elevenLabsEnabled
        self.vlmReviewEnabled = vlmReviewEnabled
        self.blockStreamerEnabled = blockStreamerEnabled
        self.availableKeys = availableKeys
        self.includeUnwiredLocalModels = includeUnwiredLocalModels
        self.keepLocalVideoModelID = keepLocalVideoModelID
    }

    /// Convenience builder from active `StudioSettings` and creative context.
    public static func from(
        settings: StudioSettings,
        userRequest: String,
        durationSec: Double = 15.0,
        stylePack: StylePack? = nil,
        balancePreference: ModelBalancePreference = .auto,
        presetOverride: ExecutionPreset? = nil,
        preserveStageModes: Bool = true,
        availableKeys: Set<String> = []
    ) -> ModelRecommendationInput {
        let targetPreset = presetOverride ?? settings.effectivePreset
        let preserve = (presetOverride == nil) && preserveStageModes
        return ModelRecommendationInput(
            userRequest: userRequest,
            ramCapGB: settings.ramCapGB,
            preset: targetPreset,
            preserveStageModes: preserve,
            scriptStageMode: preserve ? settings.stages.script.mode : nil,
            textureStageMode: preserve ? settings.stages.texture.mode : nil,
            videoStageMode: preserve ? settings.stages.video.mode : nil,
            balancePreference: balancePreference,
            durationSec: durationSec,
            stylePack: stylePack,
            elevenLabsEnabled: settings.audio.isElevenLabsEnabled,
            vlmReviewEnabled: settings.review.vlmReviewEnabled,
            blockStreamerEnabled: settings.runtime.blockStreamer,
            availableKeys: availableKeys,
            keepLocalVideoModelID: StudioModelCatalog.localVideoSpec(for: settings.stages.video.localModel) != nil
                ? settings.stages.video.localModel
                : nil
        )
    }
}

/// Recommended model for a single pipeline stage, with score breakdown and runner-up trade-off.
public struct StageModelPick: Equatable, Sendable {
    public let stage: String
    public let mode: StageMode
    public let modelID: String
    public let provider: String?
    public let displayName: String
    public let estRAMGB: Int
    public let effectiveRAMGB: Int
    public let accuracyScore: Double
    public let efficiencyScore: Double
    public let balanceScore: Double
    public let fitsRAMCap: Bool
    public let priceNote: String?
    public let upgradeReason: ModelUpgradeReason?
    public let reason: String
    public let alternativeName: String?
    public let alternativeModelID: String?

    public init(
        stage: String,
        mode: StageMode,
        modelID: String,
        provider: String?,
        displayName: String,
        estRAMGB: Int,
        effectiveRAMGB: Int,
        accuracyScore: Double,
        efficiencyScore: Double,
        balanceScore: Double,
        fitsRAMCap: Bool,
        priceNote: String? = nil,
        upgradeReason: ModelUpgradeReason? = nil,
        reason: String,
        alternativeName: String? = nil,
        alternativeModelID: String? = nil
    ) {
        self.stage = stage
        self.mode = mode
        self.modelID = modelID
        self.provider = provider
        self.displayName = displayName
        self.estRAMGB = estRAMGB
        self.effectiveRAMGB = effectiveRAMGB
        self.accuracyScore = accuracyScore
        self.efficiencyScore = efficiencyScore
        self.balanceScore = balanceScore
        self.fitsRAMCap = fitsRAMCap
        self.priceNote = priceNote
        self.upgradeReason = upgradeReason
        self.reason = reason
        self.alternativeName = alternativeName
        self.alternativeModelID = alternativeModelID
    }
}

/// Complete, explainable model combination recommendation across every Studio stage.
public struct ModelComboRecommendation: Equatable, Sendable {
    public let intent: ModelRecommendationIntent
    public let balancePreference: ModelBalancePreference
    public let accuracyWeight: Double
    public let efficiencyWeight: Double
    public let detectedSignals: [String]
    public let ramCapGB: Int
    public let preset: ExecutionPreset
    public let script: StageModelPick
    public let texture: StageModelPick
    public let video: StageModelPick
    public let audio: StageModelPick
    public let vlmCritic: StageModelPick
    public let peakRAMGB: Int
    public let ramHeadroomGB: Int
    public let fitsWithinRAMCap: Bool
    public let overallBalanceScore: Double
    public let averageAccuracy: Double
    public let averageEfficiency: Double
    public let summaryHeadline: String
    public let hybridUpgradeHint: String?
    public let recommendedAlternativePreset: ExecutionPreset?

    /// Applies this recommendation directly onto `StudioSettings`, respecting active stage modes
    /// (unless `applyModePreset` is true, which switches stages to the recommendation's mode split).
    public func apply(to settings: inout StudioSettings, applyModePreset: Bool = false) {
        if applyModePreset {
            settings.stages.script.mode = script.mode
            settings.stages.texture.mode = texture.mode
            settings.stages.video.mode = video.mode
        }

        applyStage(script, to: &settings.stages.script)
        applyStage(texture, to: &settings.stages.texture)
        applyStage(video, to: &settings.stages.video)

        if settings.audio.isElevenLabsEnabled {
            settings.audio.modelID = audio.modelID
            settings.audio.videoModelAudio = false
        }
        if settings.review.vlmReviewEnabled {
            settings.review.vlmModel = vlmCritic.modelID
            if let provider = vlmCritic.provider, !provider.isEmpty {
                settings.review.vlmProvider = provider
            }
        }
    }

    private func applyStage(_ pick: StageModelPick, to stage: inout StageConfig) {
        switch pick.mode {
        case .local:
            stage.localModel = pick.modelID
        case .cloud:
            stage.cloudModel = pick.modelID
            if let provider = pick.provider, !provider.isEmpty {
                stage.cloudProvider = provider
            }
        case .server:
            if !pick.modelID.isEmpty {
                stage.serverModel = pick.modelID
            }
        }
    }

    /// Returns true if `settings` already matches all active stage picks of this recommendation.
    public func matches(_ settings: StudioSettings) -> Bool {
        let sOK: Bool = {
            switch script.mode {
            case .local: return settings.stages.script.mode == .local && settings.stages.script.localModel == script.modelID
            case .cloud: return settings.stages.script.mode == .cloud && settings.stages.script.cloudModel == script.modelID
            case .server: return settings.stages.script.mode == .server && (settings.stages.script.serverModel ?? "") == script.modelID
            }
        }()
        let tOK: Bool = {
            switch texture.mode {
            case .local: return settings.stages.texture.mode == .local && settings.stages.texture.localModel == texture.modelID
            case .cloud: return settings.stages.texture.mode == .cloud && settings.stages.texture.cloudModel == texture.modelID
            case .server: return settings.stages.texture.mode == .server
            }
        }()
        let vOK: Bool = {
            switch video.mode {
            case .local: return settings.stages.video.mode == .local && settings.stages.video.localModel == video.modelID
            case .cloud: return settings.stages.video.mode == .cloud && settings.stages.video.cloudModel == video.modelID
            case .server: return settings.stages.video.mode == .server
            }
        }()
        let aOK = !settings.audio.isElevenLabsEnabled || settings.audio.modelID == audio.modelID
        let cOK = !settings.review.vlmReviewEnabled || settings.review.vlmModel == vlmCritic.modelID
        return sOK && tOK && vOK && aOK && cOK
    }
}

/// Deterministic, offline recommender that finds the optimal accuracy-vs-efficiency model
/// combination for a user's unified memory cap, execution mode, and creative request.
public enum ModelComboRecommender {
    private struct IntentProfile {
        let intent: ModelRecommendationIntent
        let accuracyWeight: Double
        let efficiencyWeight: Double
        let needsStrict3D: Bool
        let prefersLineart: Bool
        let isLongForm: Bool
        let isBudgetOrFast: Bool
        let isCinematic: Bool
        let isExpressiveVoice: Bool
        let signals: [String]
    }

    /// Computes the optimal multi-stage model combination from the live merged catalog.
    public static func recommend(
        input: ModelRecommendationInput,
        catalog: DiscoveredCatalogCache = DiscoveredCatalogCache()
    ) -> ModelComboRecommendation {
        let profile = analyzeIntent(input: input)

        let scriptMode = resolvedStageMode(
            explicit: input.preserveStageModes ? input.scriptStageMode : nil,
            preset: input.preset,
            stage: "script"
        )
        let textureMode = resolvedStageMode(
            explicit: input.preserveStageModes ? input.textureStageMode : nil,
            preset: input.preset,
            stage: "texture"
        )
        let videoMode = resolvedStageMode(
            explicit: input.preserveStageModes ? input.videoStageMode : nil,
            preset: input.preset,
            stage: "video"
        )

        let scriptPick = pickScript(
            mode: scriptMode,
            input: input,
            profile: profile,
            localModels: catalog.mergedScriptModels(),
            cloudModels: catalog.mergedCloudScriptModels(),
            serverModels: catalog.discoveredServerModels
        )
        let texturePick = pickTexture(
            mode: textureMode,
            input: input,
            profile: profile,
            localModels: input.includeUnwiredLocalModels ? catalog.mergedTextureModels() : catalog.selectableTextureModels(),
            cloudModels: catalog.mergedCloudTextureModels()
        )
        var localVideoModels = input.includeUnwiredLocalModels ? catalog.mergedVideoModels() : catalog.autoSelectableVideoModels()
        if let keep = input.keepLocalVideoModelID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let handPicked = catalog.selectableVideoModels().first(where: { $0.id.lowercased() == keep }) {
            // The user's own choice of an AI video model stays; nothing else is weighed against it.
            localVideoModels = [handPicked]
        }
        let videoPick = pickVideo(
            mode: videoMode,
            input: input,
            profile: profile,
            localModels: localVideoModels,
            cloudModels: catalog.mergedCloudVideoModels()
        )
        let audioPick = pickAudio(
            profile: profile,
            models: catalog.mergedAudioModels()
        )
        let vlmPick = pickVLM(
            profile: profile,
            models: catalog.mergedVLMCriticModels()
        )

        let peakRAM = max(
            scriptPick.mode == .local ? scriptPick.effectiveRAMGB : 0,
            max(
                texturePick.mode == .local ? texturePick.effectiveRAMGB : 0,
                videoPick.mode == .local ? videoPick.effectiveRAMGB : 0
            )
        )
        let headroom = input.ramCapGB - peakRAM
        let fitsAll = scriptPick.fitsRAMCap && texturePick.fitsRAMCap && videoPick.fitsRAMCap

        let corePicks = [scriptPick, texturePick, videoPick]
        let avgAcc = corePicks.map(\.accuracyScore).reduce(0, +) / Double(corePicks.count)
        let avgEff = corePicks.map(\.efficiencyScore).reduce(0, +) / Double(corePicks.count)
        let overallBalance = corePicks.map(\.balanceScore).reduce(0, +) / Double(corePicks.count)

        let modeTag: String = {
            let modes: Set<StageMode> = [scriptPick.mode, texturePick.mode, videoPick.mode]
            if modes == [.local] { return "\(input.ramCapGB) GB Local" }
            if modes == [.cloud] { return "Cloud" }
            return "\(input.ramCapGB) GB Hybrid"
        }()

        let ramTag = peakRAM > 0 ? "\(peakRAM) GB peak" : "0 GB GPU"
        let headline = "\(profile.intent.displayName) · \(modeTag) · \(Int(overallBalance.rounded()))/100 score (\(ramTag))"

        let (hybridHint, altPreset) = buildUpgradeHint(
            input: input,
            profile: profile,
            fitsAll: fitsAll,
            scriptPick: scriptPick,
            videoPick: videoPick
        )

        return ModelComboRecommendation(
            intent: profile.intent,
            balancePreference: input.balancePreference,
            accuracyWeight: profile.accuracyWeight,
            efficiencyWeight: profile.efficiencyWeight,
            detectedSignals: profile.signals,
            ramCapGB: input.ramCapGB,
            preset: input.preset,
            script: scriptPick,
            texture: texturePick,
            video: videoPick,
            audio: audioPick,
            vlmCritic: vlmPick,
            peakRAMGB: peakRAM,
            ramHeadroomGB: headroom,
            fitsWithinRAMCap: fitsAll,
            overallBalanceScore: (overallBalance * 10).rounded() / 10,
            averageAccuracy: (avgAcc * 10).rounded() / 10,
            averageEfficiency: (avgEff * 10).rounded() / 10,
            summaryHeadline: headline,
            hybridUpgradeHint: hybridHint,
            recommendedAlternativePreset: altPreset
        )
    }

    /// Convenience helper for ShakespeareApp to select the best local MLX script model for a topic & RAM cap.
    public static func recommendLocalScriptModel(
        topic: String,
        ramCapGB: Int,
        durationSec: Double = 15.0,
        stylePack: StylePack? = nil,
        balancePreference: ModelBalancePreference = .auto,
        catalog: DiscoveredCatalogCache = DiscoveredCatalogCache()
    ) -> StageModelPick {
        let input = ModelRecommendationInput(
            userRequest: topic,
            ramCapGB: ramCapGB,
            preset: .local,
            balancePreference: balancePreference,
            durationSec: durationSec,
            stylePack: stylePack
        )
        return recommend(input: input, catalog: catalog).script
    }

    // MARK: - Effective RAM

    /// Accounts for LTX-2 BlockStreamer SSD layer streaming (~6 GB lower peak RAM on LTX-2.x).
    public static func effectiveLocalRAMGB(for entry: ModelCatalogEntry, blockStreamerEnabled: Bool) -> Int {
        guard blockStreamerEnabled else { return entry.estRAMGB }
        let id = entry.id.lowercased()
        if id.contains("ltx2.5") || id.contains("ltx2.3") || id.contains("ltx-2") {
            return max(12, entry.estRAMGB - 6)
        }
        return entry.estRAMGB
    }

    // MARK: - Intent Analysis

    private static func analyzeIntent(input: ModelRecommendationInput) -> IntentProfile {
        let text = input.userRequest.lowercased()

        let cinematicTerms = [
            "cinematic", "photoreal", "photorealistic", "35mm", "film", "movie",
            "commercial", "hero shot", "high quality", "best quality", "max quality",
            "ultra", "realistic", "dramatic", "dusk", "golden hour", "noir", "documentary",
            "highest accuracy", "maximum accuracy", "hyperreal"
        ]
        let technicalTerms = [
            "3d", "cad", "blueprint", "mechanical", "slope", "angle", "physics",
            "architecture", "architectural", "proportion", "engineering", "product demo",
            "diagram", "explainer", "cutaway", "isometric", "gear", "engine", "ramp",
            "gravel", "bridge", "siphon", "differential", "strict"
        ]
        let stylizedTerms = [
            "stickman", "anime", "comic", "manga", "whiteboard", "sketch", "doodle",
            "vector", "cartoon", "2d", "chalkboard", "pixel", "watercolor", "lineart",
            "cel shaded", "cel-shaded", "illustration", "flat"
        ]
        let fastTerms = [
            "fast", "quick", "draft", "prototype", "test", "cheap", "budget",
            "shorts", "reel", "reels", "tiktok", "social", "batch", "low ram",
            "lightweight", "efficient", "efficiency", "speed", "lowest cost", "save money"
        ]
        let longFormTerms = [
            "10 min", "10-min", "10m", "5 min", "5-min", "5m", "3 min", "3-min",
            "long form", "long-form", "youtube", "lecture", "tutorial", "essay",
            "multi-chapter", "chapter", "deep dive", "full episode"
        ]
        let voiceTerms = [
            "voiceover", "voice-over", "narration", "narrator", "storytelling",
            "story", "dialogue", "emotional", "dramatic voice", "audiobook",
            "podcast", "multilingual", "hindi", "spanish", "french", "japanese", "accent"
        ]

        let hasCinematicText = containsAny(text, terms: cinematicTerms)
        let hasTechnicalText = containsAny(text, terms: technicalTerms)
        let hasStylizedText = containsAny(text, terms: stylizedTerms)
        let hasFastText = containsAny(text, terms: fastTerms)
        let hasLongFormText = containsAny(text, terms: longFormTerms)
        let hasVoiceText = containsAny(text, terms: voiceTerms)

        let styleCat = input.stylePack?.category
        let prefersLineart = hasStylizedText ||
            input.stylePack?.preferredPass == .lineart ||
            styleCat == .stickmanMinimal ||
            styleCat == .animeComic
        let needsStrict3D = hasTechnicalText || styleCat == .threeDTechnical
        let isCinematic = hasCinematicText || styleCat == .cinemaRealism
        let isLongForm = input.durationSec >= 180 || hasLongFormText
        let isBudgetOrFast = hasFastText
        let isExpressiveVoice = hasVoiceText || (input.elevenLabsEnabled && isCinematic)

        // Pick dominant intent for clear human explanation & automatic accuracy/efficiency weights.
        let intent: ModelRecommendationIntent
        var wAcc: Double
        var wEff: Double

        if isBudgetOrFast && !hasCinematicText {
            intent = .fastDraft
            wAcc = 0.34
            wEff = 0.66
        } else if isLongForm && !hasCinematicText {
            intent = .longForm
            wAcc = 0.42
            wEff = 0.58
        } else if hasCinematicText && !hasFastText {
            intent = .cinematicFidelity
            wAcc = 0.72
            wEff = 0.28
        } else if needsStrict3D && !hasStylizedText {
            intent = .technicalPrecision
            wAcc = 0.62
            wEff = 0.38
        } else if prefersLineart && !hasCinematicText {
            intent = .stylizedLineart
            wAcc = 0.46
            wEff = 0.54
        } else if hasVoiceText && input.elevenLabsEnabled {
            intent = .expressiveNarration
            wAcc = 0.66
            wEff = 0.34
        } else if isCinematic {
            intent = .cinematicFidelity
            wAcc = 0.64
            wEff = 0.36
        } else {
            intent = .balancedStudio
            wAcc = 0.62
            wEff = 0.38
        }

        // Apply explicit balance override when user selected a non-Auto profile.
        switch input.balancePreference {
        case .auto:
            break
        case .balanced:
            wAcc = 0.64
            wEff = 0.36
        case .accuracy:
            wAcc = 0.88
            wEff = 0.12
        case .efficiency:
            wAcc = 0.28
            wEff = 0.72
        }

        var signals: [String] = []
        if isCinematic { signals.append("cinematic") }
        if needsStrict3D { signals.append("3D geometry lock") }
        if prefersLineart { signals.append("lineart/2D") }
        if isLongForm { signals.append("long-form (\(formatDuration(Int(input.durationSec))))") }
        if isBudgetOrFast { signals.append("speed/budget") }
        if isExpressiveVoice { signals.append("expressive narration") }
        if input.blockStreamerEnabled { signals.append("SSD BlockStreamer") }
        signals.append("\(input.ramCapGB) GB cap")
        if signals.count == 1 {
            signals.insert("balanced default", at: 0)
        }

        return IntentProfile(
            intent: intent,
            accuracyWeight: wAcc,
            efficiencyWeight: wEff,
            needsStrict3D: needsStrict3D,
            prefersLineart: prefersLineart,
            isLongForm: isLongForm,
            isBudgetOrFast: isBudgetOrFast,
            isCinematic: isCinematic,
            isExpressiveVoice: isExpressiveVoice,
            signals: signals
        )
    }

    private static func resolvedStageMode(
        explicit: StageMode?,
        preset: ExecutionPreset,
        stage: String
    ) -> StageMode {
        if let explicit { return explicit }
        switch preset {
        case .local:
            return .local
        case .cloud:
            return .cloud
        case .hybrid:
            // Studio Hybrid keeps Sculta 3D + Metal + ControlNet Texture local ($0)
            // and runs Script LLM + Video DiT on Cloud APIs.
            return stage == "texture" ? .local : .cloud
        }
    }

    // MARK: - Core Composite Balance Formula

    /// Combines weighted accuracy/efficiency with a harmonic balance term so balanced requests
    /// prefer true sweet-spot models rather than lopsided extremes.
    private static func coreScore(accuracy: Double, efficiency: Double, wAcc: Double, wEff: Double) -> Double {
        let linear = wAcc * accuracy + wEff * efficiency
        let denom = accuracy + efficiency
        let harmonic = denom > 0 ? (2.0 * accuracy * efficiency) / denom : linear
        // Stronger harmonic balance pull when weights are near 50/50, weaker when user asks for extreme accuracy/speed.
        let balanceFactor = max(0.0, 1.0 - abs(wAcc - wEff) * 1.4) * 0.24
        return (1.0 - balanceFactor) * linear + balanceFactor * harmonic
    }

    /// Efficiency-scaled local memory stability adjustment: rewards headroom inside `ramCapGB` and
    /// gently avoids crossing macOS's 36 GB default wired limit unless higher accuracy justifies it.
    private static func localMemoryAdjustment(
        effectiveRAM: Int,
        ramCapGB: Int,
        wAcc: Double
    ) -> Double {
        let wEff = 1.0 - wAcc
        let headroom = ramCapGB - effectiveRAM
        var adj = 0.0
        if headroom >= 4 {
            adj += 2.2 * wEff
        } else if headroom >= 2 {
            adj += 1.2 * wEff
        } else if headroom == 0 {
            adj -= 0.8 * wEff
        }
        // Only penalize crossing 36 GB when efficiency matters; Max Accuracy on 40-44 GB can take it cleanly.
        if effectiveRAM > 36 && wAcc < 0.80 {
            adj -= wEff * 2.4
        }
        return adj
    }

    // MARK: - Per-Stage Pickers

    private static func pickScript(
        mode: StageMode,
        input: ModelRecommendationInput,
        profile: IntentProfile,
        localModels: [ModelCatalogEntry],
        cloudModels: [CloudModelEntry],
        serverModels: [String]
    ) -> StageModelPick {
        if mode == .server {
            let chosen = serverModels.first ?? "qwen4:35b"
            return StageModelPick(
                stage: "script",
                mode: .server,
                modelID: chosen,
                provider: nil,
                displayName: chosen,
                estRAMGB: 0,
                effectiveRAMGB: 0,
                accuracyScore: 86,
                efficiencyScore: 88,
                balanceScore: 87,
                fitsRAMCap: true,
                reason: "Uses active local OpenAI-compatible server model (0 GB managed by Studio lease)."
            )
        }

        if mode == .cloud {
            let scored: [(CloudModelEntry, Double, String)] = cloudModels.map { m in
                let id = m.id.lowercased()
                var bonus = 0.0
                var tags: [String] = []
                if profile.isCinematic || profile.isExpressiveVoice {
                    if id.contains("claude-sonnet") {
                        bonus += 3.5
                        tags.append("top anti-slop prose")
                    }
                }
                if profile.needsStrict3D {
                    if id.contains("deepseek-v4-pro") || id.contains("qwen3.5-plus") || id.contains("claude-sonnet-5.5") || id.contains("deepseek-v4.1-flash") {
                        bonus += 2.0
                        tags.append("strong Sculta 3D JSON")
                    }
                }
                if profile.isBudgetOrFast || profile.isLongForm {
                    if id.contains("flash") {
                        bonus += 2.8
                        tags.append("high-speed low-cost multi-shot")
                    }
                }
                // Key-affinity gentle nudge: avoid direct Anthropic if only OpenRouter key is saved.
                if m.provider == "anthropic" && !input.availableKeys.contains("ANTHROPIC_API_KEY") {
                    bonus -= 1.5
                } else if m.provider == "openrouter" && input.availableKeys.contains("OPENROUTER_API_KEY") {
                    bonus += 0.6
                }

                let score = clampScore(coreScore(
                    accuracy: m.accuracyScore,
                    efficiency: m.efficiencyScore,
                    wAcc: profile.accuracyWeight,
                    wEff: profile.efficiencyWeight
                ) + bonus)
                let reason = buildCloudReason(entry: m, tags: tags, profile: profile)
                return (m, score, reason)
            }
            let sorted = scored.sorted { lhs, rhs in
                if abs(lhs.1 - rhs.1) > 0.05 { return lhs.1 > rhs.1 }
                return lhs.0.accuracyScore > rhs.0.accuracyScore
            }
            let winner = sorted[0]
            let alt = sorted.dropFirst().first(where: { $0.0.name != winner.0.name })
            return StageModelPick(
                stage: "script",
                mode: .cloud,
                modelID: winner.0.id,
                provider: winner.0.provider,
                displayName: winner.0.name,
                estRAMGB: 0,
                effectiveRAMGB: 0,
                accuracyScore: winner.0.accuracyScore,
                efficiencyScore: winner.0.efficiencyScore,
                balanceScore: round1(winner.1),
                fitsRAMCap: true,
                priceNote: winner.0.priceNote,
                upgradeReason: winner.0.upgradeReason,
                reason: winner.2,
                alternativeName: alt.map { formatCloudAlt($0.0, vs: winner.0) },
                alternativeModelID: alt?.0.id
            )
        }

        // Local Script LLM (strict RAM cap filter)
        let eligible = localModels.filter { $0.estRAMGB <= input.ramCapGB }
        let pool = eligible.isEmpty ? [localModels.min(by: { $0.estRAMGB < $1.estRAMGB })!].compactMap { $0 } : eligible
        let fits = !eligible.isEmpty

        let scored: [(ModelCatalogEntry, Double, String)] = pool.map { m in
            let id = m.id.lowercased()
            var bonus = localMemoryAdjustment(effectiveRAM: m.estRAMGB, ramCapGB: input.ramCapGB, wAcc: profile.accuracyWeight)
            var tags: [String] = []
            if id.contains("a3b") || id.contains("a4b") {
                if profile.isLongForm || profile.isBudgetOrFast || profile.needsStrict3D {
                    bonus += 2.0
                    tags.append("fast MoE tok/s")
                } else {
                    bonus += 0.8
                }
            }
            if id.contains("mtp") {
                bonus += 1.4
                tags.append("MTP speedup")
            }
            if (profile.isCinematic || profile.isExpressiveVoice) && (id.contains("qwen4") || id.contains("oq6") || id.contains("gemma-4-31b") || id.contains("mistral")) {
                bonus += 1.8
                tags.append("strong prose nuance")
            }
            if profile.needsStrict3D && (id.contains("qwen4") || id.contains("qwen3.6") || id.contains("qwen3.8")) {
                bonus += 1.5
                tags.append("reliable Sculta JSON")
            }

            let score = clampScore(coreScore(
                accuracy: m.accuracyScore,
                efficiency: m.efficiencyScore,
                wAcc: profile.accuracyWeight,
                wEff: profile.efficiencyWeight
            ) + bonus)
            let reason = buildLocalReason(entry: m, effectiveRAM: m.estRAMGB, ramCapGB: input.ramCapGB, fits: fits, tags: tags)
            return (m, score, reason)
        }

        let sorted = scored.sorted { lhs, rhs in
            if abs(lhs.1 - rhs.1) > 0.05 { return lhs.1 > rhs.1 }
            return lhs.0.accuracyScore > rhs.0.accuracyScore
        }
        let winner = sorted[0]
        let alt = sorted.dropFirst().first
        return StageModelPick(
            stage: "script",
            mode: .local,
            modelID: winner.0.id,
            provider: nil,
            displayName: winner.0.name,
            estRAMGB: winner.0.estRAMGB,
            effectiveRAMGB: winner.0.estRAMGB,
            accuracyScore: winner.0.accuracyScore,
            efficiencyScore: winner.0.efficiencyScore,
            balanceScore: round1(winner.1),
            fitsRAMCap: fits,
            upgradeReason: winner.0.upgradeReason,
            reason: winner.2,
            alternativeName: alt.map { formatLocalAlt($0.0, effectiveRAM: $0.0.estRAMGB, vs: winner.0) },
            alternativeModelID: alt?.0.id
        )
    }

    private static func pickTexture(
        mode: StageMode,
        input: ModelRecommendationInput,
        profile: IntentProfile,
        localModels: [ModelCatalogEntry],
        cloudModels: [CloudModelEntry]
    ) -> StageModelPick {
        if mode == .cloud {
            let scored: [(CloudModelEntry, Double, String)] = cloudModels.map { m in
                let id = m.id.lowercased()
                var bonus = 0.0
                var tags: [String] = []
                if profile.prefersLineart {
                    if id.contains("canny") {
                        bonus += 4.2
                        tags.append("matches LINE/outline style")
                    } else if id.contains("z-image") {
                        bonus += 2.6
                        tags.append("crisp fast edges")
                    }
                } else if profile.needsStrict3D || input.stylePack?.preferredPass == .depth {
                    if id.contains("depth") {
                        bonus += 3.0
                        tags.append("locks 3D depth geometry")
                    } else if id.contains("z-image") {
                        bonus += 2.2
                        tags.append("fast depth/canny ControlNet")
                    }
                }
                if profile.isBudgetOrFast || profile.isLongForm {
                    if id.contains("z-image") || id.contains("turbo") {
                        bonus += 2.5
                        tags.append("6× lower cost per keyframe")
                    }
                }

                let score = clampScore(coreScore(
                    accuracy: m.accuracyScore,
                    efficiency: m.efficiencyScore,
                    wAcc: profile.accuracyWeight,
                    wEff: profile.efficiencyWeight
                ) + bonus)
                return (m, score, buildCloudReason(entry: m, tags: tags, profile: profile))
            }
            let sorted = scored.sorted { lhs, rhs in
                if abs(lhs.1 - rhs.1) > 0.05 { return lhs.1 > rhs.1 }
                return lhs.0.accuracyScore > rhs.0.accuracyScore
            }
            let winner = sorted[0]
            let alt = sorted.dropFirst().first
            return StageModelPick(
                stage: "texture",
                mode: .cloud,
                modelID: winner.0.id,
                provider: winner.0.provider,
                displayName: winner.0.name,
                estRAMGB: 0,
                effectiveRAMGB: 0,
                accuracyScore: winner.0.accuracyScore,
                efficiencyScore: winner.0.efficiencyScore,
                balanceScore: round1(winner.1),
                fitsRAMCap: true,
                priceNote: winner.0.priceNote,
                upgradeReason: winner.0.upgradeReason,
                reason: winner.2,
                alternativeName: alt.map { formatCloudAlt($0.0, vs: winner.0) },
                alternativeModelID: alt?.0.id
            )
        }

        // Local ControlNet Texture
        let eligible = localModels.filter { $0.estRAMGB <= input.ramCapGB }
        let pool = eligible.isEmpty ? [localModels.min(by: { $0.estRAMGB < $1.estRAMGB })!].compactMap { $0 } : eligible
        let fits = !eligible.isEmpty

        let scored: [(ModelCatalogEntry, Double, String)] = pool.map { m in
            let id = m.id.lowercased()
            var bonus = localMemoryAdjustment(effectiveRAM: m.estRAMGB, ramCapGB: input.ramCapGB, wAcc: profile.accuracyWeight)
            var tags: [String] = []
            if profile.needsStrict3D {
                if id.contains("depth-canny") {
                    bonus += 2.6
                    tags.append("strict Depth/Canny lock")
                } else if id.contains("z-image") {
                    bonus += 2.2
                    tags.append("8-step Depth/Canny ControlNet")
                }
            }
            if profile.isCinematic && id.contains("flux3-image-klein") {
                bonus += 3.2
                tags.append("highest keyframe detail")
            }
            if (profile.isLongForm || profile.isBudgetOrFast || profile.prefersLineart) && (id.contains("z-image") || id.contains("turbo") || id.contains("4bit")) {
                bonus += 2.4
                tags.append("fast batched keyframes")
            }

            let score = clampScore(coreScore(
                accuracy: m.accuracyScore,
                efficiency: m.efficiencyScore,
                wAcc: profile.accuracyWeight,
                wEff: profile.efficiencyWeight
            ) + bonus)
            return (m, score, buildLocalReason(entry: m, effectiveRAM: m.estRAMGB, ramCapGB: input.ramCapGB, fits: fits, tags: tags))
        }

        let sorted = scored.sorted { lhs, rhs in
            if abs(lhs.1 - rhs.1) > 0.05 { return lhs.1 > rhs.1 }
            return lhs.0.accuracyScore > rhs.0.accuracyScore
        }
        let winner = sorted[0]
        let alt = sorted.dropFirst().first
        return StageModelPick(
            stage: "texture",
            mode: .local,
            modelID: winner.0.id,
            provider: nil,
            displayName: winner.0.name,
            estRAMGB: winner.0.estRAMGB,
            effectiveRAMGB: winner.0.estRAMGB,
            accuracyScore: winner.0.accuracyScore,
            efficiencyScore: winner.0.efficiencyScore,
            balanceScore: round1(winner.1),
            fitsRAMCap: fits,
            upgradeReason: winner.0.upgradeReason,
            reason: winner.2,
            alternativeName: alt.map { formatLocalAlt($0.0, effectiveRAM: $0.0.estRAMGB, vs: winner.0) },
            alternativeModelID: alt?.0.id
        )
    }

    private static func pickVideo(
        mode: StageMode,
        input: ModelRecommendationInput,
        profile: IntentProfile,
        localModels: [ModelCatalogEntry],
        cloudModels: [CloudModelEntry]
    ) -> StageModelPick {
        if mode == .cloud {
            let scored: [(CloudModelEntry, Double, String)] = cloudModels.map { m in
                let id = m.id.lowercased()
                var bonus = 0.0
                var tags: [String] = []
                if profile.needsStrict3D {
                    if id.contains("render-to-real") || id.contains("vace") || id.contains("depth") {
                        bonus += 4.2
                        tags.append("follows 3D blockout depth")
                    }
                }
                if profile.isCinematic {
                    if id.contains("kling-video/o3/pro") || id.contains("ltx-2.5/image-to-video/pro") {
                        bonus += 3.2
                        tags.append("top cinematic I2V motion")
                    } else if id.contains("kling-video/o3/standard") {
                        bonus += 1.6
                    }
                }
                if profile.isBudgetOrFast || profile.isLongForm {
                    if id.contains("ltx-2.3") || id.contains("o3/standard") {
                        bonus += 2.6
                        tags.append("low $/sec for multi-shot runs")
                    }
                }
                if input.elevenLabsEnabled && (id.contains("kling-video/o3") || id.contains("wan-22") || id.contains("ltx-2")) {
                    tags.append("audio-off ready")
                }

                let score = clampScore(coreScore(
                    accuracy: m.accuracyScore,
                    efficiency: m.efficiencyScore,
                    wAcc: profile.accuracyWeight,
                    wEff: profile.efficiencyWeight
                ) + bonus)
                return (m, score, buildCloudReason(entry: m, tags: tags, profile: profile))
            }
            let sorted = scored.sorted { lhs, rhs in
                if abs(lhs.1 - rhs.1) > 0.05 { return lhs.1 > rhs.1 }
                return lhs.0.accuracyScore > rhs.0.accuracyScore
            }
            let winner = sorted[0]
            let alt = sorted.dropFirst().first
            return StageModelPick(
                stage: "video",
                mode: .cloud,
                modelID: winner.0.id,
                provider: winner.0.provider,
                displayName: winner.0.name,
                estRAMGB: 0,
                effectiveRAMGB: 0,
                accuracyScore: winner.0.accuracyScore,
                efficiencyScore: winner.0.efficiencyScore,
                balanceScore: round1(winner.1),
                fitsRAMCap: true,
                priceNote: winner.0.priceNote,
                upgradeReason: winner.0.upgradeReason,
                reason: winner.2,
                alternativeName: alt.map { formatCloudAlt($0.0, vs: winner.0) },
                alternativeModelID: alt?.0.id
            )
        }

        // Local Video DiT
        let withEffRAM = localModels.map { ($0, effectiveLocalRAMGB(for: $0, blockStreamerEnabled: input.blockStreamerEnabled)) }
        let eligible = withEffRAM.filter { $0.1 <= input.ramCapGB }
        let pool = eligible.isEmpty ? [withEffRAM.min(by: { $0.1 < $1.1 })!].compactMap { $0 } : eligible
        let fits = !eligible.isEmpty

        let scored: [(ModelCatalogEntry, Int, Double, String)] = pool.map { (m, effRAM) in
            let id = m.id.lowercased()
            var bonus = localMemoryAdjustment(effectiveRAM: effRAM, ramCapGB: input.ramCapGB, wAcc: profile.accuracyWeight)
            var tags: [String] = []
            if effRAM < m.estRAMGB {
                tags.append("BlockStreamer -\(m.estRAMGB - effRAM) GB")
            }
            if profile.isCinematic {
                if id.contains("wan2.2-a14b") {
                    bonus += 3.2
                    tags.append("top dual-expert fidelity")
                } else if id.contains("hunyuan1.5") {
                    bonus += 2.6
                    tags.append("cinematic motion")
                } else if id.contains("ltx2.5") {
                    bonus += 2.2
                    tags.append("high motion fidelity")
                }
            }
            if profile.isBudgetOrFast || profile.isLongForm || profile.prefersLineart {
                if id.contains("ltx2.3") || id.contains("wan2.2-5b") {
                    bonus += 2.5
                    tags.append("fast clip throughput")
                }
            }
            if input.elevenLabsEnabled && (id.contains("wan2.2") || id.contains("hunyuan")) {
                bonus += 0.8
                tags.append("native silent video")
            }

            let score = clampScore(coreScore(
                accuracy: m.accuracyScore,
                efficiency: m.efficiencyScore,
                wAcc: profile.accuracyWeight,
                wEff: profile.efficiencyWeight
            ) + bonus)
            return (m, effRAM, score, buildLocalReason(entry: m, effectiveRAM: effRAM, ramCapGB: input.ramCapGB, fits: fits, tags: tags))
        }

        let sorted = scored.sorted { lhs, rhs in
            if abs(lhs.2 - rhs.2) > 0.05 { return lhs.2 > rhs.2 }
            return lhs.0.accuracyScore > rhs.0.accuracyScore
        }
        let winner = sorted[0]
        let alt = sorted.dropFirst().first
        return StageModelPick(
            stage: "video",
            mode: .local,
            modelID: winner.0.id,
            provider: nil,
            displayName: winner.0.name,
            estRAMGB: winner.0.estRAMGB,
            effectiveRAMGB: winner.1,
            accuracyScore: winner.0.accuracyScore,
            efficiencyScore: winner.0.efficiencyScore,
            balanceScore: round1(winner.2),
            fitsRAMCap: fits,
            upgradeReason: winner.0.upgradeReason,
            reason: winner.3,
            alternativeName: alt.map { formatLocalAlt($0.0, effectiveRAM: $0.1, vs: winner.0) },
            alternativeModelID: alt?.0.id
        )
    }

    private static func pickAudio(
        profile: IntentProfile,
        models: [AudioModelEntry]
    ) -> StageModelPick {
        let scored: [(AudioModelEntry, Double, String)] = models.map { m in
            let id = m.id.lowercased()
            var bonus = 0.0
            var tags: [String] = []
            if profile.isLongForm || profile.isBudgetOrFast {
                if id.contains("turbo") || id.contains("flash") {
                    bonus += 4.0
                    tags.append("low-latency long-form TTS")
                }
            }
            if profile.isExpressiveVoice || profile.isCinematic {
                if id == "eleven_v4" || id == "eleven_v3" {
                    bonus += 4.0
                    tags.append("expressive storytelling prosody")
                }
            }
            let score = clampScore(coreScore(
                accuracy: m.accuracyScore,
                efficiency: m.efficiencyScore,
                wAcc: profile.accuracyWeight,
                wEff: profile.efficiencyWeight
            ) + bonus)
            let tagText = tags.isEmpty ? "balanced voice quality & speed" : tags.joined(separator: " · ")
            let reason = "\(tagText) (Acc \(Int(m.accuracyScore.rounded())) · Eff \(Int(m.efficiencyScore.rounded())))."
            return (m, score, reason)
        }
        let sorted = scored.sorted { lhs, rhs in
            if abs(lhs.1 - rhs.1) > 0.05 { return lhs.1 > rhs.1 }
            return lhs.0.accuracyScore > rhs.0.accuracyScore
        }
        let winner = sorted[0]
        let alt = sorted.dropFirst().first
        return StageModelPick(
            stage: "audio",
            mode: .cloud,
            modelID: winner.0.id,
            provider: "elevenlabs",
            displayName: winner.0.name,
            estRAMGB: 0,
            effectiveRAMGB: 0,
            accuracyScore: winner.0.accuracyScore,
            efficiencyScore: winner.0.efficiencyScore,
            balanceScore: round1(winner.1),
            fitsRAMCap: true,
            upgradeReason: winner.0.upgradeReason,
            reason: winner.2,
            alternativeName: alt.map { "Alt: \($0.0.name)" },
            alternativeModelID: alt?.0.id
        )
    }

    private static func pickVLM(
        profile: IntentProfile,
        models: [CloudModelEntry]
    ) -> StageModelPick {
        let scored: [(CloudModelEntry, Double, String)] = models.map { m in
            let id = m.id.lowercased()
            var bonus = 0.0
            var tags: [String] = []
            if profile.isCinematic && id.contains("claude-sonnet") {
                bonus += 2.5
                tags.append("strict composition QA")
            } else if (profile.isLongForm || profile.isBudgetOrFast) && id.contains("gemini") {
                bonus += 2.5
                tags.append("fast low-cost frame audit")
            }
            let score = clampScore(coreScore(
                accuracy: m.accuracyScore,
                efficiency: m.efficiencyScore,
                wAcc: profile.accuracyWeight,
                wEff: profile.efficiencyWeight
            ) + bonus)
            return (m, score, buildCloudReason(entry: m, tags: tags, profile: profile))
        }
        let sorted = scored.sorted { lhs, rhs in
            if abs(lhs.1 - rhs.1) > 0.05 { return lhs.1 > rhs.1 }
            return lhs.0.accuracyScore > rhs.0.accuracyScore
        }
        let winner = sorted[0]
        let alt = sorted.dropFirst().first
        return StageModelPick(
            stage: "vlm",
            mode: .cloud,
            modelID: winner.0.id,
            provider: winner.0.provider,
            displayName: winner.0.name,
            estRAMGB: 0,
            effectiveRAMGB: 0,
            accuracyScore: winner.0.accuracyScore,
            efficiencyScore: winner.0.efficiencyScore,
            balanceScore: round1(winner.1),
            fitsRAMCap: true,
            priceNote: winner.0.priceNote,
            upgradeReason: winner.0.upgradeReason,
            reason: winner.2,
            alternativeName: alt.map { formatCloudAlt($0.0, vs: winner.0) },
            alternativeModelID: alt?.0.id
        )
    }

    // MARK: - Hints & Formatting Helpers

    private static func buildUpgradeHint(
        input: ModelRecommendationInput,
        profile: IntentProfile,
        fitsAll: Bool,
        scriptPick: StageModelPick,
        videoPick: StageModelPick
    ) -> (String?, ExecutionPreset?) {
        if !fitsAll {
            return (
                "Your \(input.ramCapGB) GB cap is below the smallest local video model (\(videoPick.displayName) needs ~\(videoPick.effectiveRAMGB) GB). Switch to Hybrid (local ControlNet + cloud Script/Video) or raise cap to ≥ \(videoPick.effectiveRAMGB) GB.",
                .hybrid
            )
        }
        if input.preset == .local && input.ramCapGB <= 20 && (profile.isCinematic || input.balancePreference == .accuracy) {
            return (
                "At \(input.ramCapGB) GB local RAM, Hybrid mode keeps ControlNet local ($0) while unlocking higher-accuracy cloud Script & Video models.",
                .hybrid
            )
        }
        if input.preset == .local && !input.blockStreamerEnabled && input.ramCapGB >= 30 && input.ramCapGB < 36 && profile.isCinematic {
            return (
                "Tip: Turning on SSD BlockStreamer in Settings lets LTX-2.5 (Q8) fit inside a \(input.ramCapGB) GB cap.",
                nil
            )
        }
        if scriptPick.effectiveRAMGB > 36 || videoPick.effectiveRAMGB > 36 {
            return (
                "Uses > 36 GB peak local RAM — run the macOS wired-memory command in Models once per boot.",
                nil
            )
        }
        return (nil, nil)
    }

    private static func buildLocalReason(
        entry: ModelCatalogEntry,
        effectiveRAM: Int,
        ramCapGB: Int,
        fits: Bool,
        tags: [String]
    ) -> String {
        let fitPart = fits
            ? "Fits \(ramCapGB) GB cap (~\(effectiveRAM) GB, \(ramCapGB - effectiveRAM) GB free)"
            : "Lowest available local RAM (~\(effectiveRAM) GB vs \(ramCapGB) GB cap)"
        let extra = tags.isEmpty ? "" : " · \(tags.joined(separator: ", "))"
        return "\(fitPart)\(extra) · Acc \(Int(entry.accuracyScore.rounded())) / Eff \(Int(entry.efficiencyScore.rounded()))."
    }

    private static func buildCloudReason(
        entry: CloudModelEntry,
        tags: [String],
        profile: IntentProfile
    ) -> String {
        let focus = tags.isEmpty
            ? "Best \(profile.intent.displayName.lowercased()) balance (\(entry.priceNote))"
            : "\(tags.joined(separator: ", ")) (\(entry.priceNote))"
        return "\(focus) · Acc \(Int(entry.accuracyScore.rounded())) / Eff \(Int(entry.efficiencyScore.rounded()))."
    }

    private static func formatLocalAlt(_ alt: ModelCatalogEntry, effectiveRAM: Int, vs winner: ModelCatalogEntry) -> String {
        let dAcc = Int((alt.accuracyScore - winner.accuracyScore).rounded())
        let dEff = Int((alt.efficiencyScore - winner.efficiencyScore).rounded())
        if dAcc > 0 {
            return "Alt: \(alt.name) (+\(dAcc) Acc, ~\(effectiveRAM) GB)"
        }
        if dEff > 0 {
            return "Alt: \(alt.name) (+\(dEff) Eff, ~\(effectiveRAM) GB)"
        }
        return "Alt: \(alt.name) (~\(effectiveRAM) GB)"
    }

    private static func formatCloudAlt(_ alt: CloudModelEntry, vs winner: CloudModelEntry) -> String {
        let dAcc = Int((alt.accuracyScore - winner.accuracyScore).rounded())
        let dEff = Int((alt.efficiencyScore - winner.efficiencyScore).rounded())
        if dAcc > 0 {
            return "Alt: \(alt.name) (+\(dAcc) Acc, \(alt.priceNote))"
        }
        if dEff > 0 {
            return "Alt: \(alt.name) (+\(dEff) Eff, \(alt.priceNote))"
        }
        return "Alt: \(alt.name) (\(alt.priceNote))"
    }

    private static func containsAny(_ text: String, terms: [String]) -> Bool {
        for term in terms {
            if term.contains(" ") || term.contains("-") {
                if text.contains(term) { return true }
            } else {
                // Word-boundary check so short tokens like "3d" or "2d" don't match unrelated words.
                if let _ = text.range(of: "\\b\(NSRegularExpression.escapedPattern(for: term))\\b", options: .regularExpression) {
                    return true
                }
            }
        }
        return false
    }

    private static func clampScore(_ value: Double) -> Double {
        min(100.0, max(0.0, value))
    }

    private static func round1(_ value: Double) -> Double {
        (value * 10.0).rounded() / 10.0
    }

    private static func formatDuration(_ sec: Int) -> String {
        if sec < 60 { return "\(sec)s" }
        let m = sec / 60
        let s = sec % 60
        return s == 0 ? "\(m)m" : "\(m)m \(s)s"
    }
}
