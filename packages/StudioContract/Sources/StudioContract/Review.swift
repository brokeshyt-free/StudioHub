import Foundation

public enum ReviewSource: String, Codable, Equatable, Sendable {
    case deterministic
    case vlm
    case combined
    case render
}

public struct ShotReviewVerdict: Codable, Equatable, Sendable, Identifiable {
    public var id: String { shotID }
    public var shotID: String
    public var passed: Bool
    public var score: Int // 0...10
    public var source: ReviewSource
    public var reason: FeedbackReason?
    public var details: String
    public var suggestedFix: String?
    public var checks: [String]

    enum CodingKeys: String, CodingKey {
        case shotID = "shot_id"
        case passed
        case score
        case source
        case reason
        case details
        case suggestedFix = "suggested_fix"
        case checks
    }

    public init(
        shotID: String,
        passed: Bool,
        score: Int,
        source: ReviewSource,
        reason: FeedbackReason? = nil,
        details: String,
        suggestedFix: String? = nil,
        checks: [String] = []
    ) {
        self.shotID = shotID
        self.passed = passed
        self.score = min(10, max(0, score))
        self.source = source
        self.reason = reason
        self.details = details
        self.suggestedFix = suggestedFix
        self.checks = checks
    }

    /// True when the AI critic looked at this clip. A file-only verdict gives every passing clip
    /// the same fixed score, so its number must not be shown as a mark for looks.
    public var judgesLooks: Bool {
        source == .vlm || source == .combined
    }

    /// Short label for a screen or log: a score only when the AI critic gave one.
    public var shortLabel: String {
        if judgesLooks {
            return passed ? "AI critic \(score)/10" : "AI critic flagged (\(score)/10)"
        }
        return passed ? "File check ok" : "File check flagged"
    }

    public func toFeedback(projectID: String, previewPath: String? = nil) -> RenderFeedback {
        RenderFeedback(
            projectID: projectID,
            shotID: shotID,
            reason: reason ?? .lowQuality,
            details: "Auto-review (score \(score)/10, \(source.rawValue)): \(details)",
            suggestedFix: suggestedFix,
            previewPath: previewPath
        )
    }
}

public struct ReviewReport: Codable, Equatable, Sendable, Identifiable {
    public var id: String { "\(projectID)-r\(round)-\(Int(createdAt.timeIntervalSince1970))" }
    public var schemaVersion: String
    public var projectID: String
    public var round: Int
    public var passed: Bool
    public var averageScore: Double
    public var minScoreThreshold: Int
    public var vlmUsed: Bool
    public var vlmModel: String?
    public var shots: [ShotReviewVerdict]
    public var createdAt: Date

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case projectID = "project_id"
        case round
        case passed
        case averageScore = "average_score"
        case minScoreThreshold = "min_score_threshold"
        case vlmUsed = "vlm_used"
        case vlmModel = "vlm_model"
        case shots
        case createdAt = "created_at"
    }

    public init(
        schemaVersion: String = "1.0",
        projectID: String,
        round: Int,
        passed: Bool,
        averageScore: Double,
        minScoreThreshold: Int = 7,
        vlmUsed: Bool = false,
        vlmModel: String? = nil,
        shots: [ShotReviewVerdict],
        createdAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.projectID = projectID
        self.round = max(1, round)
        self.passed = passed
        self.averageScore = (min(10.0, max(0.0, averageScore)) * 10).rounded() / 10
        self.minScoreThreshold = min(10, max(1, minScoreThreshold))
        self.vlmUsed = vlmUsed
        self.vlmModel = vlmModel
        self.shots = shots
        self.createdAt = createdAt
    }

    public var failedShots: [ShotReviewVerdict] {
        shots.filter { !$0.passed }
    }

    public var passedCount: Int {
        shots.filter(\.passed).count
    }

    /// Stable fingerprint of failed shots + reasons used to detect zero-progress loops.
    public var failureSignature: String {
        failedShots
            .sorted(by: { $0.shotID < $1.shotID })
            .map { "\($0.shotID):\($0.reason?.rawValue ?? "low_quality")" }
            .joined(separator: ",")
    }

    /// What a check without the AI critic looks at. It reads the clip files only.
    public static let fileCheckScope = "each clip plays, has the right size and length, and is not black"

    /// What a check without the AI critic cannot tell.
    public static let fileCheckLimit = "It does not judge how the pictures look."

    /// Name of the check for people: nobody looked at the pictures unless the AI critic ran.
    public var checkName: String {
        vlmUsed ? "AI critic check" : "File check"
    }

    /// One line for a screen: the count, and a score only when the AI critic gave one. Without
    /// the critic every passing clip gets the same fixed number, which says nothing about looks.
    public var shortSummary: String {
        let counts = "\(passedCount)/\(shots.count) clips passed"
        if vlmUsed {
            return "\(checkName) · \(counts) · average \(String(format: "%.1f", averageScore))/10"
        }
        return "\(checkName) · \(counts) · does not judge looks"
    }

    /// One or two sentences for a log or report: what was checked and how it went.
    public var plainSummary: String {
        let counts = "\(passedCount) of \(shots.count) clip\(shots.count == 1 ? "" : "s") passed"
        if vlmUsed {
            return "\(checkName): \(counts), average \(String(format: "%.1f", averageScore))/10."
        }
        return "\(checkName): \(counts) (\(Self.fileCheckScope)). \(Self.fileCheckLimit)"
    }
}

public struct ReviewSettings: Codable, Equatable, Sendable {
    public var autoReview: Bool
    public var maxRounds: Int
    public var minScore: Int
    public var vlmReviewEnabled: Bool
    public var vlmProvider: String
    public var vlmModel: String

    enum CodingKeys: String, CodingKey {
        case autoReview = "auto_review"
        case maxRounds = "max_rounds"
        case minScore = "min_score"
        case vlmReviewEnabled = "vlm_review_enabled"
        case vlmProvider = "vlm_provider"
        case vlmModel = "vlm_model"
    }

    public init(
        autoReview: Bool = true,
        maxRounds: Int = 3,
        minScore: Int = 7,
        vlmReviewEnabled: Bool = false,
        vlmProvider: String = "openrouter",
        vlmModel: String = "google/gemini-3-flash-preview"
    ) {
        self.autoReview = autoReview
        self.maxRounds = min(10, max(1, maxRounds))
        self.minScore = min(10, max(1, minScore))
        self.vlmReviewEnabled = vlmReviewEnabled
        self.vlmProvider = vlmProvider
        self.vlmModel = vlmModel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.autoReview = try c.decodeIfPresent(Bool.self, forKey: .autoReview) ?? true
        self.maxRounds = min(10, max(1, try c.decodeIfPresent(Int.self, forKey: .maxRounds) ?? 3))
        self.minScore = min(10, max(1, try c.decodeIfPresent(Int.self, forKey: .minScore) ?? 7))
        self.vlmReviewEnabled = try c.decodeIfPresent(Bool.self, forKey: .vlmReviewEnabled) ?? false
        self.vlmProvider = try c.decodeIfPresent(String.self, forKey: .vlmProvider) ?? "openrouter"
        self.vlmModel = try c.decodeIfPresent(String.self, forKey: .vlmModel) ?? "google/gemini-3-flash-preview"
    }
}
