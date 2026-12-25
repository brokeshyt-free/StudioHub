import Foundation
import StudioContract

public struct ValidationErrorItem: Codable, Equatable, Sendable {
    public var shotID: String?
    public var field: String
    public var message: String

    public init(shotID: String? = nil, field: String, message: String) {
        self.shotID = shotID
        self.field = field
        self.message = message
    }
}

public struct ShotlistValidator: Sendable {
    /// Camera-angle / lens terms that must stay in `blockout.camera`, not leak into `controlnet.surface_prompt`.
    public static let forbiddenSurfaceCameraTerms: [String] = [
        "fisheye", "overhead view", "bird's eye", "birds eye", "top-down",
        "low angle", "low-angle", "high angle", "high-angle", "dutch tilt",
        "dutch angle", "wide shot", "wide-angle", "close-up", "closeup",
        "extreme close up", "aerial view", "drone shot", "telephoto lens",
        "35mm lens", "50mm lens", "85mm lens"
    ]

    /// Audio/speech cues that must stay out of `motion_prompt` when native video-model audio is muted.
    public static let forbiddenSilentVideoAudioTerms: [String] = [
        "background music", "sound effect", "sfx:", "narrator says",
        "voiceover says", "speaks aloud", "dialogue:", "loud soundtrack"
    ]

    public var voiceSpeed: Double
    public var videoAudioMuted: Bool

    public init(voiceSpeed: Double = 1.0, videoAudioMuted: Bool = true) {
        self.voiceSpeed = min(1.2, max(0.7, voiceSpeed))
        self.videoAudioMuted = videoAudioMuted
    }

    /// Most words of narration a shot of this length can carry before the voiceover is cut off.
    public static func maxNarrationWords(durationSec: Double, voiceSpeed: Double) -> Int {
        guard durationSec.isFinite, durationSec > 0 else { return 12 }
        return max(12, Int(ceil(durationSec * 3.8 * min(1.2, max(0.7, voiceSpeed)))))
    }

    public func validate(_ shotlist: Shotlist) -> [ValidationErrorItem] {
        var errors: [ValidationErrorItem] = []

        if shotlist.schemaVersion != "1.0" {
            errors.append(.init(field: "schema_version", message: "Expected '1.0', got '\(shotlist.schemaVersion)'."))
        }
        if shotlist.projectID.isEmpty {
            errors.append(.init(field: "project_id", message: "project_id cannot be empty."))
        }
        if ![16, 24, 30].contains(shotlist.fps) {
            errors.append(.init(field: "fps", message: "fps must be 16, 24, or 30."))
        }
        if shotlist.resolution.width % 16 != 0 || shotlist.resolution.height % 16 != 0 {
            errors.append(.init(field: "resolution", message: "width and height must be multiples of 16."))
        }
        if shotlist.shots.isEmpty {
            errors.append(.init(field: "shots", message: "At least one shot is required."))
        }

        var seenIDs = Set<String>()
        for shot in shotlist.shots {
            let sid = shot.shotID
            if !seenIDs.insert(sid).inserted {
                errors.append(.init(shotID: sid, field: "shot_id", message: "Duplicate shot_id '\(sid)'."))
            }
            if !shot.durationSec.isFinite || shot.durationSec <= 0 || shot.durationSec > 15 {
                errors.append(.init(shotID: sid, field: "duration_sec", message: "duration_sec must be finite and in (0, 15]."))
            }
            if !Shotlist.validFrameCounts.contains(shot.frameCount) {
                errors.append(.init(shotID: sid, field: "frame_count", message: "frame_count \(shot.frameCount) must be one of \(Shotlist.validFrameCounts) (8n+1)."))
            } else if shot.motionMode != .stillParallax && shot.durationSec.isFinite && shotlist.fps > 0 {
                // Ensure frame_count is not wildly shorter than duration_sec for dynamic video backends.
                let frameDur = Double(shot.frameCount) / Double(shotlist.fps)
                if shot.durationSec > frameDur + 3.5 {
                    errors.append(.init(shotID: sid, field: "frame_count", message: "frame_count \(shot.frameCount) at \(shotlist.fps) fps (~\(String(format: "%.1f", frameDur))s) is too short for duration_sec \(String(format: "%.1f", shot.durationSec))s; increase frame_count or split shot."))
                }
            }

            // Voice-agent narration compliance: no markdown/stage cues, and word count fits duration_sec.
            let narration = shot.narration.trimmingCharacters(in: .whitespacesAndNewlines)
            if !narration.isEmpty {
                for hazard in SlopLinter.findTTSHazards(in: narration) {
                    errors.append(.init(shotID: sid, field: "narration", message: "Remove \(hazard.label) ('\(hazard.match)') from narration for clean voiceover synthesis."))
                }
                let words = narration.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
                let maxWords = Self.maxNarrationWords(durationSec: shot.durationSec, voiceSpeed: voiceSpeed)
                if shot.durationSec.isFinite && shot.durationSec > 0 && words > maxWords {
                    errors.append(.init(shotID: sid, field: "narration", message: "Narration has \(words) words for a \(String(format: "%.1f", shot.durationSec))s shot (max ~\(maxWords) at \(String(format: "%.2f", voiceSpeed))× speed); trim words or extend duration so voiceover is not cut off."))
                }
            }

            // Video-agent motion_prompt compliance.
            let motion = shot.motionPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if motion.isEmpty {
                errors.append(.init(shotID: sid, field: "motion_prompt", message: "motion_prompt cannot be empty."))
            } else if videoAudioMuted {
                let lowerMotion = motion.lowercased()
                for cue in Self.forbiddenSilentVideoAudioTerms where lowerMotion.contains(cue) {
                    errors.append(.init(shotID: sid, field: "motion_prompt", message: "Remove audio cue '\(cue)' from motion_prompt; video-model audio is muted (keep motion_prompt purely visual)."))
                }
            }

            let blk = shot.blockout
            if blk.unit != "m" {
                errors.append(.init(shotID: sid, field: "blockout.unit", message: "blockout.unit must be 'm'."))
            }
            let hasSculta = !(blk.scultaCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasAssets = !(blk.assets ?? []).isEmpty
            if !hasSculta && !hasAssets {
                errors.append(.init(shotID: sid, field: "blockout", message: "Provide sculta_code or assets."))
            }
            if let assets = blk.assets {
                for a in assets {
                    if a.dimensionsM.count != 3 || a.dimensionsM.contains(where: { !$0.isFinite || $0 <= 0 }) {
                        errors.append(.init(shotID: sid, field: "blockout.assets.\(a.id)", message: "dimensions_m must be 3 positive numbers."))
                    }
                    if a.positionM.count != 3 || a.rotationDeg.count != 3 {
                        errors.append(.init(shotID: sid, field: "blockout.assets.\(a.id)", message: "position_m and rotation_deg must have 3 elements."))
                    }
                }
            }
            if !blk.camera.lensMM.isFinite || blk.camera.lensMM < 12 || blk.camera.lensMM > 300 {
                errors.append(.init(shotID: sid, field: "blockout.camera.lens_mm", message: "lens_mm must be in [12, 300]."))
            }
            if blk.camera.eyeM.count != 3 || blk.camera.targetM.count != 3 {
                errors.append(.init(shotID: sid, field: "blockout.camera", message: "eye_m and target_m must be 3D vectors."))
            } else if blk.camera.eyeM == blk.camera.targetM {
                errors.append(.init(shotID: sid, field: "blockout.camera", message: "eye_m and target_m cannot be identical."))
            }
            if blk.renderPasses.isEmpty {
                errors.append(.init(shotID: sid, field: "blockout.render_passes", message: "render_passes cannot be empty."))
            }
            let surface = shot.controlnet.surfacePrompt.lowercased()
            if surface.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append(.init(shotID: sid, field: "controlnet.surface_prompt", message: "surface_prompt cannot be empty."))
            }
            for term in Self.forbiddenSurfaceCameraTerms where surface.contains(term) {
                errors.append(.init(shotID: sid, field: "controlnet.surface_prompt", message: "Remove camera/lens term '\(term)' from surface_prompt; specify framing in blockout.camera instead."))
            }
            let w = shot.controlnet.weights
            if w.depth < 0 || w.depth > 2 || w.lineart < 0 || w.lineart > 2 || w.denoise < 0 || w.denoise > 1 {
                errors.append(.init(shotID: sid, field: "controlnet.weights", message: "weights out of valid range."))
            }
        }
        return errors
    }
}
