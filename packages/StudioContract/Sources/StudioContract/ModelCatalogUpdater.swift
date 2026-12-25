import Foundation

public enum ModelStageField: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case scriptLocal = "script_local"
    case scriptCloud = "script_cloud"
    case textureLocal = "texture_local"
    case textureCloud = "texture_cloud"
    case videoLocal = "video_local"
    case videoCloud = "video_cloud"
    case vlmCritic = "vlm_critic"
    case audioElevenLabs = "audio_elevenlabs"

    public var displayName: String {
        switch self {
        case .scriptLocal: return "Script Writer (Local)"
        case .scriptCloud: return "Script Writer (Cloud)"
        case .textureLocal: return "Image / Style Painter (Local)"
        case .textureCloud: return "Image / Style Painter (Cloud)"
        case .videoLocal: return "Video Animator (Local)"
        case .videoCloud: return "Video Animator (Cloud)"
        case .vlmCritic: return "AI Visual Critic"
        case .audioElevenLabs: return "ElevenLabs Voiceover"
        }
    }
}

public enum ModelRefreshScope: Equatable, Sendable {
    case all
    case scriptLocal
    case scriptCloud
    case scriptServer
    case textureLocal
    case textureCloud
    case videoLocal
    case videoCloud
    case vlmCritic
    case audioElevenLabs

    public var fields: Set<ModelStageField> {
        switch self {
        case .all:
            return Set(ModelStageField.allCases)
        case .scriptLocal: return [.scriptLocal]
        case .scriptCloud: return [.scriptCloud]
        case .scriptServer: return []
        case .textureLocal: return [.textureLocal]
        case .textureCloud: return [.textureCloud]
        case .videoLocal: return [.videoLocal]
        case .videoCloud: return [.videoCloud]
        case .vlmCritic: return [.vlmCritic]
        case .audioElevenLabs: return [.audioElevenLabs]
        }
    }
}

public struct ModelRejection: Equatable, Sendable {
    public let id: String
    public let field: ModelStageField
    public let reason: String

    public init(id: String, field: ModelStageField, reason: String) {
        self.id = id
        self.field = field
        self.reason = reason
    }
}

/// Persisted cache of superior models discovered via Auto-Refresh (`catalog_cache.v1.json`).
/// Built-in curated models remain unchanged and first; qualifying upgrades are strictly appended.
public struct DiscoveredCatalogCache: Codable, Equatable, Sendable {
    public var schemaVersion: String
    public var lastRefreshedAt: Date?
    public var appendedScriptLocal: [ModelCatalogEntry]
    public var appendedTextureLocal: [ModelCatalogEntry]
    public var appendedVideoLocal: [ModelCatalogEntry]
    public var appendedScriptCloud: [CloudModelEntry]
    public var appendedTextureCloud: [CloudModelEntry]
    public var appendedVideoCloud: [CloudModelEntry]
    public var appendedVLMCritic: [CloudModelEntry]
    public var appendedAudioModels: [AudioModelEntry]
    public var discoveredServerModels: [String]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case lastRefreshedAt = "last_refreshed_at"
        case appendedScriptLocal = "script_local"
        case appendedTextureLocal = "texture_local"
        case appendedVideoLocal = "video_local"
        case appendedScriptCloud = "script_cloud"
        case appendedTextureCloud = "texture_cloud"
        case appendedVideoCloud = "video_cloud"
        case appendedVLMCritic = "vlm_critic"
        case appendedAudioModels = "audio_elevenlabs"
        case discoveredServerModels = "server_models"
    }

    public init(
        schemaVersion: String = "model_catalog_cache.v1",
        lastRefreshedAt: Date? = nil,
        appendedScriptLocal: [ModelCatalogEntry] = [],
        appendedTextureLocal: [ModelCatalogEntry] = [],
        appendedVideoLocal: [ModelCatalogEntry] = [],
        appendedScriptCloud: [CloudModelEntry] = [],
        appendedTextureCloud: [CloudModelEntry] = [],
        appendedVideoCloud: [CloudModelEntry] = [],
        appendedVLMCritic: [CloudModelEntry] = [],
        appendedAudioModels: [AudioModelEntry] = [],
        discoveredServerModels: [String] = []
    ) {
        self.schemaVersion = schemaVersion
        self.lastRefreshedAt = lastRefreshedAt
        self.appendedScriptLocal = appendedScriptLocal
        self.appendedTextureLocal = appendedTextureLocal
        self.appendedVideoLocal = appendedVideoLocal
        self.appendedScriptCloud = appendedScriptCloud
        self.appendedTextureCloud = appendedTextureCloud
        self.appendedVideoCloud = appendedVideoCloud
        self.appendedVLMCritic = appendedVLMCritic
        self.appendedAudioModels = appendedAudioModels
        self.discoveredServerModels = discoveredServerModels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(String.self, forKey: .schemaVersion) ?? "model_catalog_cache.v1"
        self.lastRefreshedAt = try c.decodeIfPresent(Date.self, forKey: .lastRefreshedAt)
        self.appendedScriptLocal = try c.decodeIfPresent([ModelCatalogEntry].self, forKey: .appendedScriptLocal) ?? []
        self.appendedTextureLocal = try c.decodeIfPresent([ModelCatalogEntry].self, forKey: .appendedTextureLocal) ?? []
        self.appendedVideoLocal = try c.decodeIfPresent([ModelCatalogEntry].self, forKey: .appendedVideoLocal) ?? []
        self.appendedScriptCloud = try c.decodeIfPresent([CloudModelEntry].self, forKey: .appendedScriptCloud) ?? []
        self.appendedTextureCloud = try c.decodeIfPresent([CloudModelEntry].self, forKey: .appendedTextureCloud) ?? []
        self.appendedVideoCloud = try c.decodeIfPresent([CloudModelEntry].self, forKey: .appendedVideoCloud) ?? []
        self.appendedVLMCritic = try c.decodeIfPresent([CloudModelEntry].self, forKey: .appendedVLMCritic) ?? []
        self.appendedAudioModels = try c.decodeIfPresent([AudioModelEntry].self, forKey: .appendedAudioModels) ?? []
        self.discoveredServerModels = try c.decodeIfPresent([String].self, forKey: .discoveredServerModels) ?? []
    }

    public var totalAppendedCount: Int {
        appendedScriptLocal.count
            + appendedTextureLocal.count
            + appendedVideoLocal.count
            + appendedScriptCloud.count
            + appendedTextureCloud.count
            + appendedVideoCloud.count
            + appendedVLMCritic.count
            + appendedAudioModels.count
    }

    public func mergedScriptModels() -> [ModelCatalogEntry] {
        Self.mergeUnique(base: StudioModelCatalog.scriptModels, appended: appendedScriptLocal)
    }

    public func mergedTextureModels() -> [ModelCatalogEntry] {
        Self.mergeUnique(base: StudioModelCatalog.textureModels, appended: appendedTextureLocal)
    }

    public func mergedVideoModels() -> [ModelCatalogEntry] {
        Self.mergeUnique(base: StudioModelCatalog.videoModels, appended: appendedVideoLocal)
    }

    /// Local picture models to offer in pickers and automatic selection: only those the video
    /// worker can really run. Newly discovered models stay hidden until they are wired up.
    public func selectableTextureModels() -> [ModelCatalogEntry] {
        mergedTextureModels().filter { StudioModelCatalog.isWiredLocalTextureModel($0.id) }
    }

    /// Local video routes to offer in pickers: the FFmpeg zoom route plus every AI video model
    /// that is wired up (the LTX-2.3 packs).
    public func selectableVideoModels() -> [ModelCatalogEntry] {
        [StudioModelCatalog.stillZoomVideoEntry]
            + mergedVideoModels().filter { StudioModelCatalog.isWiredLocalVideoModel($0.id) }
    }

    /// Local video routes automatic selection may choose: the selectable ones that have made
    /// a clip on a real Mac (`StudioModelCatalog.autoSelectableVideoModelIDs`).
    public func autoSelectableVideoModels() -> [ModelCatalogEntry] {
        selectableVideoModels().filter { StudioModelCatalog.autoSelectableVideoModelIDs.contains($0.id.lowercased()) }
    }

    public func mergedCloudScriptModels() -> [CloudModelEntry] {
        Self.mergeUnique(base: StudioModelCatalog.cloudScriptModels, appended: appendedScriptCloud)
    }

    public func mergedCloudTextureModels() -> [CloudModelEntry] {
        Self.mergeUnique(base: StudioModelCatalog.cloudTextureModels, appended: appendedTextureCloud)
    }

    public func mergedCloudVideoModels() -> [CloudModelEntry] {
        Self.mergeUnique(base: StudioModelCatalog.cloudVideoModels, appended: appendedVideoCloud)
    }

    public func mergedVLMCriticModels() -> [CloudModelEntry] {
        Self.mergeUnique(base: StudioModelCatalog.vlmCriticModels, appended: appendedVLMCritic)
    }

    public func mergedAudioModels() -> [AudioModelEntry] {
        Self.mergeUnique(base: AudioSettings.presetModelEntries, appended: appendedAudioModels)
    }

    private static func mergeUnique<T: Identifiable>(base: [T], appended: [T]) -> [T] where T.ID == String {
        var seen = Set(base.map { $0.id.lowercased() })
        var out = base
        for item in appended {
            let key = item.id.lowercased()
            if seen.insert(key).inserted {
                out.append(item)
            }
        }
        return out
    }

    public static func load(from url: URL = StudioPaths().modelCatalogCacheFile) -> DiscoveredCatalogCache {
        guard FileManager.default.fileExists(atPath: url.path),
              let decoded = try? AtomicIO.readJSON(DiscoveredCatalogCache.self, from: url) else {
            return DiscoveredCatalogCache()
        }
        return decoded
    }

    public func save(to url: URL = StudioPaths().modelCatalogCacheFile, notify: Bool = true) throws {
        try AtomicIO.writeJSON(self, to: url)
        #if os(macOS)
        if notify {
            WakeSignal.postCatalogChanged()
        }
        #endif
    }
}

/// Curated benchmark feed schema (`catalog/latest_models.v1.json`).
public struct ModelCatalogFeed: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let updatedAt: String
    public let scriptLocal: [ModelCatalogEntry]
    public let textureLocal: [ModelCatalogEntry]
    public let videoLocal: [ModelCatalogEntry]
    public let scriptCloud: [CloudModelEntry]
    public let textureCloud: [CloudModelEntry]
    public let videoCloud: [CloudModelEntry]
    public let vlmCritic: [CloudModelEntry]
    public let audioElevenLabs: [AudioModelEntry]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case updatedAt = "updated_at"
        case scriptLocal = "script_local"
        case textureLocal = "texture_local"
        case videoLocal = "video_local"
        case scriptCloud = "script_cloud"
        case textureCloud = "texture_cloud"
        case videoCloud = "video_cloud"
        case vlmCritic = "vlm_critic"
        case audioElevenLabs = "audio_elevenlabs"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decode(String.self, forKey: .schemaVersion)
        self.updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        self.scriptLocal = try c.decodeIfPresent([ModelCatalogEntry].self, forKey: .scriptLocal) ?? []
        self.textureLocal = try c.decodeIfPresent([ModelCatalogEntry].self, forKey: .textureLocal) ?? []
        self.videoLocal = try c.decodeIfPresent([ModelCatalogEntry].self, forKey: .videoLocal) ?? []
        self.scriptCloud = try c.decodeIfPresent([CloudModelEntry].self, forKey: .scriptCloud) ?? []
        self.textureCloud = try c.decodeIfPresent([CloudModelEntry].self, forKey: .textureCloud) ?? []
        self.videoCloud = try c.decodeIfPresent([CloudModelEntry].self, forKey: .videoCloud) ?? []
        self.vlmCritic = try c.decodeIfPresent([CloudModelEntry].self, forKey: .vlmCritic) ?? []
        self.audioElevenLabs = try c.decodeIfPresent([AudioModelEntry].self, forKey: .audioElevenLabs) ?? []
    }
}

public struct ModelRefreshReport: Equatable, Sendable {
    public let updatedCache: DiscoveredCatalogCache
    public let checkedCount: Int
    public let appendedCount: Int
    public let rejectedCount: Int
    public let appendedByField: [ModelStageField: [String]]
    public let rejections: [ModelRejection]
    public let sourcesQueried: [String]
    public let warnings: [String]

    public var summaryText: String {
        if checkedCount == 0 && !warnings.isEmpty {
            return "Refresh could not reach model feeds (\(warnings.first ?? "offline"))."
        }
        if appendedCount == 0 {
            return "Checked \(checkedCount) model\(checkedCount == 1 ? "" : "s") — dropdowns already have the top accuracy & efficiency models."
        }
        return "Checked \(checkedCount) models → appended \(appendedCount) superior upgrade\(appendedCount == 1 ? "" : "s") (\(rejectedCount) filtered out)."
    }
}

/// Pure, deterministic superiority filter that ensures ONLY models strictly better than existing
/// dropdown entries in domain accuracy or efficiency (without degrading below baseline quality floors)
/// are ever appended.
public enum ModelFilterEvaluator {
    private struct ScoredPoint {
        let accuracy: Double
        let efficiency: Double
    }

    public static func selectSuperiorLocalModels(
        candidates: [ModelCatalogEntry],
        existing: [ModelCatalogEntry],
        field: ModelStageField,
        maxRAMGB: Int = 44,
        minMargin: Double = 1.0,
        maxAdditions: Int = 4
    ) -> (appended: [ModelCatalogEntry], rejected: [ModelRejection]) {
        var working = existing
        var seenIDs = Set(existing.map { $0.id.lowercased() })
        var appended: [ModelCatalogEntry] = []
        var rejected: [ModelRejection] = []

        // Deduplicate candidates keeping highest combined score for identical IDs.
        let uniqueCandidates = deduplicateByID(candidates) { ($0.accuracyScore + $0.efficiencyScore) }
        // Rank strongest accuracy/efficiency candidates first so superior models win before near-clones.
        let ranked = uniqueCandidates.sorted { lhs, rhs in
            let lScore = max(lhs.accuracyScore, lhs.efficiencyScore) * 1.2 + (lhs.accuracyScore + lhs.efficiencyScore) * 0.5
            let rScore = max(rhs.accuracyScore, rhs.efficiencyScore) * 1.2 + (rhs.accuracyScore + rhs.efficiencyScore) * 0.5
            return lScore > rScore
        }

        for cand in ranked {
            let key = cand.id.lowercased()
            if seenIDs.contains(key) {
                rejected.append(ModelRejection(id: cand.id, field: field, reason: "already in dropdown"))
                continue
            }
            if cand.estRAMGB <= 0 || cand.estRAMGB > maxRAMGB {
                rejected.append(ModelRejection(id: cand.id, field: field, reason: "exceeds \(maxRAMGB) GB unified memory ceiling (\(cand.estRAMGB) GB)"))
                continue
            }
            if appended.count >= maxAdditions {
                rejected.append(ModelRejection(id: cand.id, field: field, reason: "exceeded per-refresh cap (\(maxAdditions))"))
                continue
            }
            let eval = evaluate(
                candidate: ScoredPoint(accuracy: cand.accuracyScore, efficiency: cand.efficiencyScore),
                against: working.map { ScoredPoint(accuracy: $0.accuracyScore, efficiency: $0.efficiencyScore) },
                minMargin: minMargin
            )
            switch eval {
            case .accept(let reason):
                let upgraded = cand.withUpgradeReason(reason)
                appended.append(upgraded)
                working.append(upgraded)
                seenIDs.insert(key)
            case .reject(let reason):
                rejected.append(ModelRejection(id: cand.id, field: field, reason: reason))
            }
        }
        return (appended, rejected)
    }

    public static func selectSuperiorCloudModels(
        candidates: [CloudModelEntry],
        existing: [CloudModelEntry],
        field: ModelStageField,
        minMargin: Double = 1.0,
        maxAdditions: Int = 4
    ) -> (appended: [CloudModelEntry], rejected: [ModelRejection]) {
        var working = existing
        var seenIDs = Set(existing.map { $0.id.lowercased() })
        var appended: [CloudModelEntry] = []
        var rejected: [ModelRejection] = []

        let uniqueCandidates = deduplicateByID(candidates) { ($0.accuracyScore + $0.efficiencyScore) }
        let ranked = uniqueCandidates.sorted { lhs, rhs in
            let lScore = max(lhs.accuracyScore, lhs.efficiencyScore) * 1.2 + (lhs.accuracyScore + lhs.efficiencyScore) * 0.5
            let rScore = max(rhs.accuracyScore, rhs.efficiencyScore) * 1.2 + (rhs.accuracyScore + rhs.efficiencyScore) * 0.5
            return lScore > rScore
        }

        for cand in ranked {
            let key = cand.id.lowercased()
            if seenIDs.contains(key) {
                rejected.append(ModelRejection(id: cand.id, field: field, reason: "already in dropdown"))
                continue
            }
            if appended.count >= maxAdditions {
                rejected.append(ModelRejection(id: cand.id, field: field, reason: "exceeded per-refresh cap (\(maxAdditions))"))
                continue
            }
            let eval = evaluate(
                candidate: ScoredPoint(accuracy: cand.accuracyScore, efficiency: cand.efficiencyScore),
                against: working.map { ScoredPoint(accuracy: $0.accuracyScore, efficiency: $0.efficiencyScore) },
                minMargin: minMargin
            )
            switch eval {
            case .accept(let reason):
                let upgraded = cand.withUpgradeReason(reason)
                appended.append(upgraded)
                working.append(upgraded)
                seenIDs.insert(key)
            case .reject(let reason):
                rejected.append(ModelRejection(id: cand.id, field: field, reason: reason))
            }
        }
        return (appended, rejected)
    }

    public static func selectSuperiorAudioModels(
        candidates: [AudioModelEntry],
        existing: [AudioModelEntry],
        minMargin: Double = 1.0,
        maxAdditions: Int = 3
    ) -> (appended: [AudioModelEntry], rejected: [ModelRejection]) {
        var working = existing
        var seenIDs = Set(existing.map { $0.id.lowercased() })
        var appended: [AudioModelEntry] = []
        var rejected: [ModelRejection] = []

        let uniqueCandidates = deduplicateByID(candidates) { ($0.accuracyScore + $0.efficiencyScore) }
        let ranked = uniqueCandidates.sorted { lhs, rhs in
            let lScore = max(lhs.accuracyScore, lhs.efficiencyScore) * 1.2 + (lhs.accuracyScore + lhs.efficiencyScore) * 0.5
            let rScore = max(rhs.accuracyScore, rhs.efficiencyScore) * 1.2 + (rhs.accuracyScore + rhs.efficiencyScore) * 0.5
            return lScore > rScore
        }

        for cand in ranked {
            let key = cand.id.lowercased()
            if seenIDs.contains(key) {
                rejected.append(ModelRejection(id: cand.id, field: .audioElevenLabs, reason: "already in dropdown"))
                continue
            }
            if appended.count >= maxAdditions {
                rejected.append(ModelRejection(id: cand.id, field: .audioElevenLabs, reason: "exceeded per-refresh cap (\(maxAdditions))"))
                continue
            }
            let eval = evaluate(
                candidate: ScoredPoint(accuracy: cand.accuracyScore, efficiency: cand.efficiencyScore),
                against: working.map { ScoredPoint(accuracy: $0.accuracyScore, efficiency: $0.efficiencyScore) },
                minMargin: minMargin
            )
            switch eval {
            case .accept(let reason):
                let upgraded = cand.withUpgradeReason(reason)
                appended.append(upgraded)
                working.append(upgraded)
                seenIDs.insert(key)
            case .reject(let reason):
                rejected.append(ModelRejection(id: cand.id, field: .audioElevenLabs, reason: reason))
            }
        }
        return (appended, rejected)
    }

    private enum Evaluation {
        case accept(ModelUpgradeReason)
        case reject(String)
    }

    private static func evaluate(
        candidate c: ScoredPoint,
        against existing: [ScoredPoint],
        minMargin: Double
    ) -> Evaluation {
        guard !existing.isEmpty else {
            return .accept(.both)
        }
        let bestAcc = existing.map(\.accuracy).max() ?? 0
        let bestEff = existing.map(\.efficiency).max() ?? 0
        let minAccFloor = existing.map(\.accuracy).min() ?? 0
        let minEffFloor = existing.map(\.efficiency).min() ?? 0
        let medianAcc = median(existing.map(\.accuracy))

        if c.accuracy < minAccFloor {
            return .reject(String(format: "accuracy %.1f below baseline floor %.1f", c.accuracy, minAccFloor))
        }
        if c.efficiency < minEffFloor {
            return .reject(String(format: "efficiency %.1f below baseline floor %.1f", c.efficiency, minEffFloor))
        }
        if existing.contains(where: { $0.accuracy >= c.accuracy && $0.efficiency >= c.efficiency }) {
            return .reject("dominated by existing model")
        }

        let frontier = paretoFrontier(existing)
        let beatsBestAcc = c.accuracy >= bestAcc + minMargin
        // Efficiency-only upgrades must maintain at least median domain accuracy so tiny weak models never sneak in.
        let beatsBestEff = (c.efficiency >= bestEff + minMargin) && (c.accuracy >= medianAcc)
        let dominatesFrontier = frontier.contains {
            c.accuracy >= $0.accuracy + minMargin && c.efficiency >= $0.efficiency + minMargin
        }

        if beatsBestAcc && beatsBestEff {
            return .accept(.both)
        }
        if beatsBestAcc {
            return .accept(.accuracy)
        }
        if beatsBestEff {
            return .accept(.efficiency)
        }
        if dominatesFrontier {
            return .accept(.both)
        }
        if c.efficiency >= bestEff + minMargin && c.accuracy < medianAcc {
            return .reject(String(format: "faster/cheaper but accuracy %.1f below stage median %.1f", c.accuracy, medianAcc))
        }
        return .reject("does not beat current accuracy or efficiency frontier")
    }

    private static func paretoFrontier(_ points: [ScoredPoint]) -> [ScoredPoint] {
        points.filter { p in
            !points.contains { other in
                (other.accuracy >= p.accuracy && other.efficiency >= p.efficiency)
                    && (other.accuracy > p.accuracy || other.efficiency > p.efficiency)
            }
        }
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }

    private static func deduplicateByID<T: Identifiable>(
        _ items: [T],
        score: (T) -> Double
    ) -> [T] where T.ID == String {
        var bestByKey: [String: T] = [:]
        var order: [String] = []
        for item in items {
            let key = item.id.lowercased()
            if let existing = bestByKey[key] {
                if score(item) > score(existing) {
                    bestByKey[key] = item
                }
            } else {
                bestByKey[key] = item
                order.append(key)
            }
        }
        return order.compactMap { bestByKey[$0] }
    }
}

/// Fetches latest model listings from the curated Studio benchmark manifest plus live public
/// OpenRouter, Hugging Face (`mlx-community`), ElevenLabs, and local server APIs, then filters
/// strictly for accuracy or efficiency upgrades before appending to dropdown catalogs.
public struct ModelCatalogUpdater: Sendable {
    public static let defaultFeedURL = URL(
        string: "https://raw.githubusercontent.com/brokeshyt-free/StudioHub/main/catalog/latest_models.v1.json"
    )!

    public let timeoutSeconds: TimeInterval

    public init(timeoutSeconds: TimeInterval = 12) {
        self.timeoutSeconds = timeoutSeconds
    }

    public func refresh(
        scope: ModelRefreshScope = .all,
        existingCache: DiscoveredCatalogCache,
        serverURL: String? = nil,
        maxLocalRAMGB: Int = 44,
        feedURLOverride: URL? = nil
    ) async -> ModelRefreshReport {
        var nextCache = existingCache
        let targetFields = scope.fields

        var scriptLocalCands: [ModelCatalogEntry] = []
        var textureLocalCands: [ModelCatalogEntry] = []
        var videoLocalCands: [ModelCatalogEntry] = []
        var scriptCloudCands: [CloudModelEntry] = []
        var textureCloudCands: [CloudModelEntry] = []
        var videoCloudCands: [CloudModelEntry] = []
        var vlmCands: [CloudModelEntry] = []
        var audioCands: [AudioModelEntry] = []
        var sources: [String] = []
        var warnings: [String] = []

        let resolvedFeedURL: URL = {
            if let feedURLOverride { return feedURLOverride }
            if let envStr = ProcessInfo.processInfo.environment["STUDIO_CATALOG_FEED_URL"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !envStr.isEmpty,
               let url = URL(string: envStr) {
                return url
            }
            return Self.defaultFeedURL
        }()

        // Fetch all enabled sources concurrently so Refresh All completes in one network RTT.
        let wantsServer = (scope == .scriptServer || (scope == .all && serverURL != nil))
        let resolvedServerURL: URL? = {
            guard wantsServer,
                  let raw = serverURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            let normalized = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            let endpoint = normalized.hasSuffix("/models") ? normalized : "\(normalized)/models"
            return URL(string: endpoint)
        }()
        let wantsFeed = !targetFields.isEmpty
        let wantsOpenRouter = targetFields.contains(.scriptCloud) || targetFields.contains(.vlmCritic)
        let wantsHF = targetFields.contains(.scriptLocal) || targetFields.contains(.textureLocal)
        let elKey = targetFields.contains(.audioElevenLabs) ? StudioKeychain.resolveSecret("ELEVENLABS_API_KEY") : nil
        let hfToken = wantsHF ? StudioKeychain.resolveSecret("HF_TOKEN") : nil

        async let serverFetch: (models: [String], warning: String?) = {
            guard let url = resolvedServerURL else { return ([], nil) }
            do {
                let data = try await self.fetchData(from: url)
                return (Self.parseServerModels(data: data), nil)
            } catch {
                return ([], scope == .scriptServer ? "Server unreachable: \(error.localizedDescription)" : nil)
            }
        }()

        async let feedFetch: (feed: ModelCatalogFeed?, warning: String?) = {
            guard wantsFeed else { return (nil, nil) }
            do {
                let data = try await self.fetchData(from: resolvedFeedURL)
                return (try Self.parseBenchmarkManifest(data: data), nil)
            } catch {
                return (nil, "Benchmark feed: \(error.localizedDescription)")
            }
        }()

        async let openRouterFetch: (script: [CloudModelEntry], vlm: [CloudModelEntry], ok: Bool, warning: String?) = {
            guard wantsOpenRouter, let url = URL(string: "https://openrouter.ai/api/v1/models") else {
                return ([], [], false, nil)
            }
            do {
                let data = try await self.fetchData(from: url)
                let parsed = Self.parseOpenRouterModels(data: data)
                return (parsed.script, parsed.vlm, true, nil)
            } catch {
                return ([], [], false, "OpenRouter API: \(error.localizedDescription)")
            }
        }()

        async let hfFetch: (script: [ModelCatalogEntry], texture: [ModelCatalogEntry], ok: Bool, warnings: [String]) = {
            guard wantsHF else { return ([], [], false, []) }
            let hfHeaders: [String: String] = hfToken.map { ["Authorization": "Bearer \($0)"] } ?? [:]
            let latestURL = URL(string: "https://huggingface.co/api/models?author=mlx-community&sort=lastModified&direction=-1&limit=40")!
            let popularURL = URL(string: "https://huggingface.co/api/models?author=mlx-community&sort=downloads&direction=-1&limit=40")!

            async let r1: Result<Data, Error> = {
                do { return .success(try await self.fetchData(from: latestURL, headers: hfHeaders)) }
                catch { return .failure(error) }
            }()
            async let r2: Result<Data, Error> = {
                do { return .success(try await self.fetchData(from: popularURL, headers: hfHeaders)) }
                catch { return .failure(error) }
            }()

            var sOut: [ModelCatalogEntry] = []
            var tOut: [ModelCatalogEntry] = []
            var okAny = false
            var errs: [String] = []
            for res in await [r1, r2] {
                switch res {
                case .success(let data):
                    let parsed = Self.parseHuggingFaceModels(data: data)
                    okAny = true
                    sOut.append(contentsOf: parsed.script)
                    tOut.append(contentsOf: parsed.texture)
                case .failure(let err):
                    errs.append("Hugging Face API: \(err.localizedDescription)")
                }
            }
            return (sOut, tOut, okAny, errs)
        }()

        async let elFetch: (models: [AudioModelEntry], ok: Bool, warning: String?) = {
            guard let apiKey = elKey, let url = URL(string: "https://api.elevenlabs.io/v1/models") else {
                return ([], false, nil)
            }
            do {
                let data = try await self.fetchData(from: url, headers: ["xi-api-key": apiKey])
                return (Self.parseElevenLabsModels(data: data), true, nil)
            } catch {
                return ([], false, "ElevenLabs API: \(error.localizedDescription)")
            }
        }()

        let (serverRes, feedRes, orRes, hfRes, elRes) = await (serverFetch, feedFetch, openRouterFetch, hfFetch, elFetch)

        if !serverRes.models.isEmpty {
            nextCache.discoveredServerModels = serverRes.models
            sources.append("Local Server")
        }
        if let w = serverRes.warning { warnings.append(w) }

        if let feed = feedRes.feed {
            sources.append("Studio Benchmark Feed")
            if targetFields.contains(.scriptLocal) { scriptLocalCands.append(contentsOf: feed.scriptLocal) }
            if targetFields.contains(.textureLocal) { textureLocalCands.append(contentsOf: feed.textureLocal) }
            if targetFields.contains(.videoLocal) { videoLocalCands.append(contentsOf: feed.videoLocal) }
            if targetFields.contains(.scriptCloud) { scriptCloudCands.append(contentsOf: feed.scriptCloud) }
            if targetFields.contains(.textureCloud) { textureCloudCands.append(contentsOf: feed.textureCloud) }
            if targetFields.contains(.videoCloud) { videoCloudCands.append(contentsOf: feed.videoCloud) }
            if targetFields.contains(.vlmCritic) { vlmCands.append(contentsOf: feed.vlmCritic) }
            if targetFields.contains(.audioElevenLabs) { audioCands.append(contentsOf: feed.audioElevenLabs) }
        }
        if let w = feedRes.warning { warnings.append(w) }

        if orRes.ok {
            sources.append("OpenRouter Live API")
            if targetFields.contains(.scriptCloud) { scriptCloudCands.append(contentsOf: orRes.script) }
            if targetFields.contains(.vlmCritic) { vlmCands.append(contentsOf: orRes.vlm) }
        }
        if let w = orRes.warning { warnings.append(w) }

        if hfRes.ok {
            sources.append("Hugging Face mlx-community")
            if targetFields.contains(.scriptLocal) { scriptLocalCands.append(contentsOf: hfRes.script) }
            if targetFields.contains(.textureLocal) { textureLocalCands.append(contentsOf: hfRes.texture) }
        }
        warnings.append(contentsOf: hfRes.warnings)

        if elRes.ok {
            sources.append("ElevenLabs Live API")
            audioCands.append(contentsOf: elRes.models)
        }
        if let w = elRes.warning { warnings.append(w) }

        // Evaluate every unique candidate strictly against existing baseline + already-appended entries.
        var appendedByField: [ModelStageField: [String]] = [:]
        var allRejections: [ModelRejection] = []
        var totalAppended = 0

        if targetFields.contains(.scriptLocal) && !scriptLocalCands.isEmpty {
            let res = ModelFilterEvaluator.selectSuperiorLocalModels(
                candidates: scriptLocalCands,
                existing: nextCache.mergedScriptModels(),
                field: .scriptLocal,
                maxRAMGB: maxLocalRAMGB
            )
            if !res.appended.isEmpty {
                nextCache.appendedScriptLocal.append(contentsOf: res.appended)
                appendedByField[.scriptLocal] = res.appended.map(\.name)
                totalAppended += res.appended.count
            }
            allRejections.append(contentsOf: res.rejected)
        }

        if targetFields.contains(.textureLocal) && !textureLocalCands.isEmpty {
            let res = ModelFilterEvaluator.selectSuperiorLocalModels(
                candidates: textureLocalCands,
                existing: nextCache.mergedTextureModels(),
                field: .textureLocal,
                maxRAMGB: maxLocalRAMGB
            )
            if !res.appended.isEmpty {
                nextCache.appendedTextureLocal.append(contentsOf: res.appended)
                appendedByField[.textureLocal] = res.appended.map(\.name)
                totalAppended += res.appended.count
            }
            allRejections.append(contentsOf: res.rejected)
        }

        if targetFields.contains(.videoLocal) && !videoLocalCands.isEmpty {
            let res = ModelFilterEvaluator.selectSuperiorLocalModels(
                candidates: videoLocalCands,
                existing: nextCache.mergedVideoModels(),
                field: .videoLocal,
                maxRAMGB: maxLocalRAMGB
            )
            if !res.appended.isEmpty {
                nextCache.appendedVideoLocal.append(contentsOf: res.appended)
                appendedByField[.videoLocal] = res.appended.map(\.name)
                totalAppended += res.appended.count
            }
            allRejections.append(contentsOf: res.rejected)
        }

        if targetFields.contains(.scriptCloud) && !scriptCloudCands.isEmpty {
            let res = ModelFilterEvaluator.selectSuperiorCloudModels(
                candidates: scriptCloudCands,
                existing: nextCache.mergedCloudScriptModels(),
                field: .scriptCloud
            )
            if !res.appended.isEmpty {
                nextCache.appendedScriptCloud.append(contentsOf: res.appended)
                appendedByField[.scriptCloud] = res.appended.map(\.name)
                totalAppended += res.appended.count
            }
            allRejections.append(contentsOf: res.rejected)
        }

        if targetFields.contains(.textureCloud) && !textureCloudCands.isEmpty {
            let res = ModelFilterEvaluator.selectSuperiorCloudModels(
                candidates: textureCloudCands,
                existing: nextCache.mergedCloudTextureModels(),
                field: .textureCloud
            )
            if !res.appended.isEmpty {
                nextCache.appendedTextureCloud.append(contentsOf: res.appended)
                appendedByField[.textureCloud] = res.appended.map(\.name)
                totalAppended += res.appended.count
            }
            allRejections.append(contentsOf: res.rejected)
        }

        if targetFields.contains(.videoCloud) && !videoCloudCands.isEmpty {
            let res = ModelFilterEvaluator.selectSuperiorCloudModels(
                candidates: videoCloudCands,
                existing: nextCache.mergedCloudVideoModels(),
                field: .videoCloud
            )
            if !res.appended.isEmpty {
                nextCache.appendedVideoCloud.append(contentsOf: res.appended)
                appendedByField[.videoCloud] = res.appended.map(\.name)
                totalAppended += res.appended.count
            }
            allRejections.append(contentsOf: res.rejected)
        }

        if targetFields.contains(.vlmCritic) && !vlmCands.isEmpty {
            let res = ModelFilterEvaluator.selectSuperiorCloudModels(
                candidates: vlmCands,
                existing: nextCache.mergedVLMCriticModels(),
                field: .vlmCritic
            )
            if !res.appended.isEmpty {
                nextCache.appendedVLMCritic.append(contentsOf: res.appended)
                appendedByField[.vlmCritic] = res.appended.map(\.name)
                totalAppended += res.appended.count
            }
            allRejections.append(contentsOf: res.rejected)
        }

        if targetFields.contains(.audioElevenLabs) && !audioCands.isEmpty {
            let res = ModelFilterEvaluator.selectSuperiorAudioModels(
                candidates: audioCands,
                existing: nextCache.mergedAudioModels()
            )
            if !res.appended.isEmpty {
                nextCache.appendedAudioModels.append(contentsOf: res.appended)
                appendedByField[.audioElevenLabs] = res.appended.map(\.name)
                totalAppended += res.appended.count
            }
            allRejections.append(contentsOf: res.rejected)
        }

        let totalChecked = totalAppended + allRejections.count
        nextCache.lastRefreshedAt = Date()

        return ModelRefreshReport(
            updatedCache: nextCache,
            checkedCount: totalChecked,
            appendedCount: totalAppended,
            rejectedCount: allRejections.count,
            appendedByField: appendedByField,
            rejections: allRejections,
            sourcesQueried: sources,
            warnings: warnings
        )
    }

    private func fetchData(from url: URL, headers: [String: String] = [:]) async throws -> Data {
        if url.isFileURL {
            return try Data(contentsOf: url)
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSeconds)
        req.setValue("StudioPipeline/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(
                domain: "ModelCatalogUpdater",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )
        }
        return data
    }

    // MARK: - Pure Parsers (Unit-Tested Offline)

    public static func parseBenchmarkManifest(data: Data) throws -> ModelCatalogFeed {
        try JSONDecoder().decode(ModelCatalogFeed.self, from: data)
    }

    /// Parses live OpenRouter `/api/v1/models` JSON into scored candidates for Script Writer & VLM Critic.
    public static func parseOpenRouterModels(data: Data) -> (script: [CloudModelEntry], vlm: [CloudModelEntry]) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            return ([], [])
        }
        var script: [CloudModelEntry] = []
        var vlm: [CloudModelEntry] = []

        for item in list {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            let lower = id.lowercased()
            // Skip free/router/batch/beta variants that are unstable for production JSON shotlists.
            if lower.contains(":free") || lower.contains(":batch") || lower.contains(":extended")
                || lower.contains(":nitro") || lower.contains(":floor") || lower.hasPrefix("openrouter/") {
                continue
            }
            let ctx = (item["context_length"] as? Int) ?? 0
            guard ctx >= 32_768 else { continue }

            let pricing = item["pricing"] as? [String: Any]
            let promptPerTok = Double((pricing?["prompt"] as? String) ?? "") ?? (pricing?["prompt"] as? Double) ?? -1
            let compPerTok = Double((pricing?["completion"] as? String) ?? "") ?? (pricing?["completion"] as? Double) ?? -1
            guard promptPerTok > 0, compPerTok > 0 else { continue }

            let promptPerM = promptPerTok * 1_000_000.0
            let compPerM = compPerTok * 1_000_000.0
            let blended = promptPerM * 0.65 + compPerM * 0.35
            // Log-calibrated cost efficiency matching built-in scores:
            // ~$0.12 -> ~95, ~$0.80 -> ~87, ~$7.20 -> ~72
            let effScore = min(98.5, max(50.0, 96.0 - 11.5 * log10(max(0.05, blended / 0.10))))

            let supported = (item["supported_parameters"] as? [String]) ?? []
            let hasStructured = supported.contains("structured_outputs") || supported.contains("response_format")

            let baseAcc = openRouterFamilyAccuracy(modelIDLower: lower, hasStructuredOutputs: hasStructured, contextLength: ctx)
            guard baseAcc > 0 else { continue }

            let rawName = (item["name"] as? String) ?? id
            let cleanName = rawName.components(separatedBy: ": ").last ?? rawName
            let priceNote = String(format: "$%.2f/$%.2f /1M", promptPerM, compPerM)
            let ctxLabel = ctx >= 1_000_000 ? "\(ctx / 1_000_000)M ctx" : "\(ctx / 1000)k ctx"
            let note = "\(ctxLabel)\(hasStructured ? " · structured JSON" : "") · live OpenRouter"

            script.append(CloudModelEntry(
                id: id,
                provider: "openrouter",
                name: cleanName,
                priceNote: priceNote,
                note: note,
                accuracyScore: baseAcc,
                efficiencyScore: (effScore * 10).rounded() / 10,
                benchmarkSource: "OpenRouter Live API"
            ))

            let arch = item["architecture"] as? [String: Any]
            let modality = (arch?["modality"] as? String)?.lowercased() ?? ""
            let inputMods = (arch?["input_modalities"] as? [String])?.map { $0.lowercased() } ?? []
            let supportsVision = modality.contains("image") || inputMods.contains("image")
            if supportsVision {
                vlm.append(CloudModelEntry(
                    id: id,
                    provider: "openrouter",
                    name: "\(cleanName) (Vision)",
                    priceNote: priceNote,
                    note: "Multimodal vision · \(ctxLabel) · live OpenRouter",
                    accuracyScore: min(99.0, baseAcc - 0.5),
                    efficiencyScore: (effScore * 10).rounded() / 10,
                    benchmarkSource: "OpenRouter Live API"
                ))
            }
        }
        return (script, vlm)
    }

    /// Conservative family-prior accuracy estimator for live OpenRouter models.
    /// Unknown or unbenchmarked community fine-tunes return 0 so they never bypass the quality gate.
    private static func openRouterFamilyAccuracy(
        modelIDLower lower: String,
        hasStructuredOutputs: Bool,
        contextLength: Int
    ) -> Double {
        let structuredBonus = hasStructuredOutputs ? 1.0 : -2.0
        let ctxBonus = contextLength >= 256_000 ? 0.5 : 0.0

        if lower.hasPrefix("anthropic/claude-opus-5") || lower.hasPrefix("anthropic/claude-sonnet-5.5") {
            return min(98.5, 96.5 + structuredBonus + ctxBonus)
        }
        if lower.hasPrefix("anthropic/claude-sonnet-5") {
            return min(97.5, 95.5 + structuredBonus + ctxBonus)
        }
        if lower.hasPrefix("anthropic/claude-sonnet-4.6") || lower.hasPrefix("anthropic/claude-opus-4") {
            return min(95.0, 93.5 + structuredBonus)
        }
        if lower.hasPrefix("openai/gpt-6") {
            return min(98.0, 95.5 + structuredBonus + ctxBonus)
        }
        if lower.hasPrefix("openai/gpt-5") && !lower.contains("mini") && !lower.contains("nano") {
            return min(95.5, 93.5 + structuredBonus)
        }
        if lower.hasPrefix("google/gemini-4") {
            let isPro = lower.contains("pro") || lower.contains("neon") || lower.contains("ultra")
            return min(97.5, (isPro ? 95.0 : 91.5) + structuredBonus + ctxBonus)
        }
        if lower.hasPrefix("deepseek/deepseek-v4.1-flash") || lower.hasPrefix("deepseek/deepseek-v5") {
            return min(95.0, (lower.contains("v5") ? 94.0 : 89.5) + structuredBonus)
        }
        if lower.hasPrefix("deepseek/deepseek-v4.1") {
            return min(96.0, 93.5 + structuredBonus)
        }
        if lower.hasPrefix("qwen/qwen4") {
            return min(95.5, (lower.contains("max") || lower.contains("plus") ? 93.0 : 90.0) + structuredBonus)
        }
        return 0
    }

    /// Parses live Hugging Face `/api/models` JSON (`author=mlx-community`) into scored local MLX candidates.
    public static func parseHuggingFaceModels(data: Data) -> (script: [ModelCatalogEntry], texture: [ModelCatalogEntry]) {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return ([], [])
        }
        var script: [ModelCatalogEntry] = []
        var texture: [ModelCatalogEntry] = []

        for item in list {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            let lower = id.lowercased()
            let downloads = (item["downloads"] as? Int) ?? 0
            let likes = (item["likes"] as? Int) ?? 0
            // Require basic community verification so untested 0-download uploads never appear.
            guard downloads >= 500 || likes >= 15 else { continue }

            let pipelineTag = (item["pipeline_tag"] as? String)?.lowercased() ?? ""
            let tags = (item["tags"] as? [String])?.map { $0.lowercased() } ?? []

            // Skip speech/audio/embedding/reranker repos.
            if lower.contains("asr") || lower.contains("whisper") || lower.contains("tts")
                || lower.contains("embed") || lower.contains("rerank") || lower.contains("heretic")
                || lower.contains("2bit") || lower.contains("2.6bit") || lower.contains("3bit") {
                continue
            }

            // Detect mflux-compatible ControlNet / FLUX / Qwen-Image texture repos.
            if (lower.contains("flux") || lower.contains("qwen-image") || lower.contains("z-image"))
                && (lower.contains("controlnet") || lower.contains("depth") || lower.contains("canny") || lower.contains("klein") || lower.contains("mflux")) {
                let is8 = lower.contains("8bit") || lower.contains("fp8")
                let ram = lower.contains("klein") ? (is8 ? 36 : 24) : (is8 ? 24 : 16)
                let acc: Double = lower.contains("flux-3") || lower.contains("flux3") ? (is8 ? 94.5 : 91.0) : (is8 ? 88.5 : 84.0)
                let eff: Double = is8 ? 79.0 : 91.5
                let shortName = id.split(separator: "/").last.map(String.init) ?? id
                texture.append(ModelCatalogEntry(
                    id: id,
                    name: shortName,
                    estRAMGB: ram,
                    note: "Live mlx-community texture · \(downloads) downloads",
                    runtimeHint: "mflux",
                    accuracyScore: acc,
                    efficiencyScore: eff,
                    benchmarkSource: "Hugging Face mlx-community"
                ))
                continue
            }

            // Text / multimodal instruct LLMs for Script Writer.
            let isLLM = pipelineTag.isEmpty || pipelineTag == "text-generation" || pipelineTag == "image-text-to-text"
            guard isLLM else { continue }
            guard let parsed = estimateLocalMLXSpecs(repoID: id, pipelineTag: pipelineTag, tags: tags) else { continue }

            let shortName = id.split(separator: "/").last.map(String.init) ?? id
            let quantNote = parsed.hasMTP ? "MTP + \(parsed.quantLabel)" : parsed.quantLabel
            let archNote = parsed.activeParamsB > 0
                ? String(format: "MoE %.0fB active · %@", parsed.activeParamsB, quantNote)
                : String(format: "Dense %.0fB · %@", parsed.totalParamsB, quantNote)
            script.append(ModelCatalogEntry(
                id: id,
                name: shortName,
                estRAMGB: parsed.estRAMGB,
                note: "\(archNote) · \(downloads) downloads · requires \(parsed.runtimeHint)",
                runtimeHint: parsed.runtimeHint,
                accuracyScore: parsed.accuracyScore,
                efficiencyScore: parsed.efficiencyScore,
                benchmarkSource: "Hugging Face mlx-community"
            ))
        }
        return (script, texture)
    }

    private struct LocalMLXSpecs {
        let totalParamsB: Double
        let activeParamsB: Double
        let estRAMGB: Int
        let quantLabel: String
        let hasMTP: Bool
        let runtimeHint: String
        let accuracyScore: Double
        let efficiencyScore: Double
    }

    private static func estimateLocalMLXSpecs(repoID: String, pipelineTag: String, tags: [String]) -> LocalMLXSpecs? {
        let lower = repoID.lowercased()

        // Extract total params (e.g. 35b, 26b, 31b, 27b, 14b) and optional MoE active params (a3b, a4b).
        guard let totalB = firstDoubleMatch(in: lower, pattern: #"(?:^|[-_/])(\d+(?:\.\d+)?)b(?:[-_/]|$)"#) else {
            return nil
        }
        let activeB = firstDoubleMatch(in: lower, pattern: #"(?:^|[-_/])a(\d+(?:\.\d+)?)b(?:[-_/]|$)"#) ?? 0

        let bitsPerParam: Double
        let quantLabel: String
        let quantAccBonus: Double
        let quantEffBonus: Double

        if lower.contains("8bit") || lower.contains("mxfp8") || lower.contains("oq8") || lower.contains("fp8") {
            bitsPerParam = 8.5
            quantLabel = "8-bit"
            quantAccBonus = 3.0
            quantEffBonus = -9.0
        } else if lower.contains("6bit") || lower.contains("oq6") {
            bitsPerParam = 6.5
            quantLabel = "6-bit OptiQ"
            quantAccBonus = 2.5
            quantEffBonus = -3.0
        } else if lower.contains("oq4") || lower.contains("optiq-4") || lower.contains("dwq") || lower.contains("qat-4") || lower.contains("qat-optiq-4") {
            bitsPerParam = 4.4
            quantLabel = lower.contains("optiq") || lower.contains("oq4") ? "OptiQ 4-bit" : "4-bit DWQ/QAT"
            quantAccBonus = 1.2
            quantEffBonus = 5.5
        } else if lower.contains("4bit") || lower.contains("mxfp4") || lower.contains("q4_0") {
            bitsPerParam = 4.3
            quantLabel = "4-bit"
            quantAccBonus = 0.0
            quantEffBonus = 4.0
        } else {
            return nil
        }

        let hasMTP = lower.contains("-mtp") || lower.contains("_mtp")
        let estRAM = Int(ceil((totalB * (bitsPerParam / 8.0)) * 1.18 + 2.5))

        // Conservative family accuracy prior; unrecognized families return nil so random fine-tunes are ignored.
        let familyBase: Double
        let needsVLM: Bool
        if lower.contains("qwen4.5") || lower.contains("qwen-4.5") {
            familyBase = 94.5
            needsVLM = true
        } else if lower.contains("qwen4") || lower.contains("qwen-4") {
            familyBase = 92.2
            needsVLM = true
        } else if lower.contains("qwen3.8") || lower.contains("qwen3.9") {
            familyBase = 88.5
            needsVLM = false
        } else if lower.contains("qwen3.6") {
            familyBase = 88.0
            needsVLM = false
        } else if lower.contains("gemma-4") || lower.contains("gemma4") {
            familyBase = totalB >= 30 ? 88.5 : 88.0
            needsVLM = true
        } else if lower.contains("deepseek-v4.1") || lower.contains("deepseek-v5") {
            familyBase = 92.0
            needsVLM = false
        } else if lower.contains("mistral-small-3.2") || lower.contains("mistral-small-4") {
            familyBase = lower.contains("small-4") ? 90.0 : 84.5
            needsVLM = false
        } else {
            return nil
        }

        let isTextOnlyBuild = lower.contains("-text") || lower.contains("_text") || lower.contains("text-only")
            || (pipelineTag == "text-generation" && !tags.contains("mlx-vlm"))
        let runtimeHint = (!isTextOnlyBuild && (needsVLM || pipelineTag == "image-text-to-text" || tags.contains("mlx-vlm"))) ? "mlx-vlm" : "mlx-lm"
        let adjustedRAM = (needsVLM && isTextOnlyBuild) ? max(6, estRAM - 2) : estRAM

        let sizeAdjust: Double = totalB >= 30 ? 0.8 : (totalB >= 24 ? 0.0 : (totalB >= 14 ? -3.0 : -8.0))
        let acc = min(98.5, max(50.0, familyBase + sizeAdjust + quantAccBonus + (hasMTP ? 0.6 : 0.0)))

        // Efficiency: MoE active-parameter ratio + low RAM + MTP speculative speed boost.
        let moeBonus: Double = (activeB > 0 && activeB <= 4.5) ? 10.5 : (activeB > 0 ? 6.0 : 0.0)
        let ramPenalty: Double = Double(adjustedRAM) * 0.42
        let mtpSpeedBonus: Double = hasMTP ? 4.5 : 0.0
        let eff = min(98.5, max(50.0, 91.5 + moeBonus + quantEffBonus + mtpSpeedBonus - ramPenalty))

        return LocalMLXSpecs(
            totalParamsB: totalB,
            activeParamsB: activeB,
            estRAMGB: adjustedRAM,
            quantLabel: quantLabel,
            hasMTP: hasMTP,
            runtimeHint: runtimeHint,
            accuracyScore: (acc * 10).rounded() / 10,
            efficiencyScore: (eff * 10).rounded() / 10
        )
    }

    /// Parses live ElevenLabs `/v1/models` JSON into scored TTS candidates.
    public static func parseElevenLabsModels(data: Data) -> [AudioModelEntry] {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        var results: [AudioModelEntry] = []
        for item in list {
            guard let id = item["model_id"] as? String, !id.isEmpty,
                  (item["can_do_text_to_speech"] as? Bool) == true else {
                continue
            }
            let lower = id.lowercased()
            let name = (item["name"] as? String) ?? id
            let langs = (item["languages"] as? [[String: Any]])?.count ?? 1
            let costFactor = (item["token_cost_factor"] as? Double) ?? 1.0

            let acc: Double
            let eff: Double
            if lower.contains("eleven_v4_turbo") {
                acc = 93.0
                eff = 95.0
            } else if lower.contains("eleven_v4") {
                acc = 96.5
                eff = 82.0
            } else if lower.contains("eleven_v5") {
                acc = 98.0
                eff = lower.contains("turbo") || lower.contains("flash") ? 96.0 : 85.0
            } else if lower.contains("eleven_v3") {
                acc = 91.0
                eff = 76.0
            } else if lower.contains("flash") {
                acc = 82.0
                eff = costFactor <= 0.6 ? 93.0 : 88.0
            } else {
                acc = 84.0
                eff = 78.0
            }

            let note = (item["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let shortNote = (note?.isEmpty == false ? String(note!.prefix(88)) : "\(langs)+ languages · live ElevenLabs API")
            results.append(AudioModelEntry(
                id: id,
                name: name,
                note: shortNote,
                accuracyScore: acc,
                efficiencyScore: eff,
                benchmarkSource: "ElevenLabs Live API"
            ))
        }
        return results
    }

    /// Parses OpenAI-compatible `/v1/models` (Ollama / LM Studio / vLLM) response.
    public static func parseServerModels(data: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap { $0["id"] as? String }.filter { !$0.isEmpty }.sorted()
    }

    private static func firstDoubleMatch(in text: String, pattern: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Double(text[range])
    }
}
