import Foundation
import StudioContract

/// Pure-Swift multimodal VLM reviewer that inspects rendered keyframes & sampled clip frames
/// against the Sculta 3D blockout preview, narration, style preset, and motion prompt.
public struct VisualReviewer: Sendable {
    public let backend: OpenAICompatibleLLMBackend
    public let minScore: Int

    public init(provider: String = "openrouter", modelID: String = "google/gemini-3-flash-preview", minScore: Int = 7) {
        self.backend = OpenAICompatibleLLMBackend(provider: provider, modelID: modelID, maxRetries: 1)
        self.minScore = min(10, max(1, minScore))
    }

    public func reviewShot(
        shot: Shot,
        styleName: String?,
        imageURLs: [URL]
    ) async throws -> ShotReviewVerdict {
        let existing = imageURLs.filter { FileManager.default.isReadableFile(atPath: $0.path) }
        guard !existing.isEmpty else {
            return ShotReviewVerdict(
                shotID: shot.shotID,
                passed: true,
                score: minScore,
                source: .vlm,
                details: "No review frames available for VLM inspection."
            )
        }

        let system = """
        You are a strict QA film director reviewing a generated AI video shot against its 3D blockout and brief.
        Return ONLY raw JSON (no markdown fences) with exact keys:
        {
          "passed": boolean,
          "score": integer (1 to 10),
          "reason": null | "out_of_frame" | "intersecting" | "wrong_style" | "visual_artifact" | "bad_motion" | "black_frame" | "frozen_motion" | "low_quality",
          "details": "concise 1-sentence diagnosis",
          "suggested_fix": null | "concrete single-shot JSON change to fix it (e.g. camera/sculta/surface_prompt/motion_prompt)"
        }
        Pass threshold: score >= \(minScore). Check: (1) subject matches 3D blockout framing/proportions, (2) matches requested art style, (3) free of severe warping/artifacts/gibberish text, (4) motion progresses naturally across frames.
        """

        let prompt = """
        shot_id: \(shot.shotID)
        style: \(styleName ?? shot.controlnet.stylePreset ?? "default")
        motion_mode: \(shot.motionMode.rawValue)
        duration_sec: \(shot.durationSec)
        narration: \(shot.narration)
        surface_prompt: \(shot.controlnet.surfacePrompt)
        motion_prompt: \(shot.motionPrompt)
        Attached images in order: \(existing.map(\.lastPathComponent).joined(separator: ", ")).
        """

        let raw = try await backend.generateWithImages(
            system: system,
            prompt: prompt,
            imageURLs: existing,
            options: GenerationOptions(temperature: 0.1, maxTokens: 512),
            jsonMode: true
        )
        return Self.parseVerdict(raw: raw, shotID: shot.shotID, minScore: minScore)
    }

    public static func parseVerdict(raw: String, shotID: String, minScore: Int = 7) -> ShotReviewVerdict {
        let cleaned = ScriptAgent.stripCodeFences(raw)
        guard let data = cleaned.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ShotReviewVerdict(
                shotID: shotID,
                passed: true,
                score: minScore,
                source: .vlm,
                details: "VLM returned non-JSON response; keeping deterministic verdict."
            )
        }
        let score = min(10, max(1, (obj["score"] as? Int) ?? Int(obj["score"] as? Double ?? Double(minScore))))
        let passedFlag = (obj["passed"] as? Bool) ?? (score >= minScore)
        let passed = passedFlag && score >= minScore
        let reasonStr = obj["reason"] as? String
        let reason: FeedbackReason? = reasonStr.flatMap { FeedbackReason(rawValue: $0) }
            ?? (passed ? nil : .visualArtifact)
        let details = (obj["details"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Reviewed by VLM."
        let fix = (obj["suggested_fix"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ShotReviewVerdict(
            shotID: shotID,
            passed: passed,
            score: score,
            source: .vlm,
            reason: passed ? nil : reason,
            details: details.isEmpty ? "Reviewed by VLM." : details,
            suggestedFix: (fix?.isEmpty == false) ? fix : nil
        )
    }
}
