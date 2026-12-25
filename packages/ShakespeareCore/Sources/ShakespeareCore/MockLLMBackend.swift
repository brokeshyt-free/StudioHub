import Foundation
import StudioContract

/// Deterministic offline LLM backend for CI and Mac-less development.
public final class MockLLMBackend: LLMBackend, @unchecked Sendable {
    public let identifier = "mock-llm"
    public let injectSlopOnFirstDraft: Bool
    private let lock = NSLock()
    private var draftCalls = 0

    public init(injectSlopOnFirstDraft: Bool = true) {
        self.injectSlopOnFirstDraft = injectSlopOnFirstDraft
    }

    public func generate(system: String, prompt: String, options: GenerationOptions) async throws -> String {
        if prompt.hasPrefix("Revise ONLY this single Shot") || prompt.hasPrefix("Your previous Shot JSON was truncated") {
            return Self.revisedShotJSON()
        }
        if prompt.hasPrefix("project_id:")
            || prompt.hasPrefix("Repair these Shotlist")
            || prompt.hasPrefix("Fix this invalid JSON")
            || prompt.hasPrefix("Fix this Shotlist v1 JSON")
            || prompt.hasPrefix("Your previous Shotlist v1 JSON was truncated") {
            let pid = Self.extractLine("project_id:", in: prompt) ?? "demo_project"
            let title = Self.extractLine("title:", in: prompt) ?? "Demo Video"
            return Self.shotlistJSON(projectID: pid, title: title)
        }
        if prompt.hasPrefix("Create a ") && prompt.contains("-beat visual outline") {
            return "1. Wide ramp angle with gravel bed.\n2. Wheel meets loose gravel and sinks.\n3. Barriers hold the rig inside the lane."
        }
        if prompt.hasPrefix("Rewrite the narration") || prompt.hasPrefix("Rewrite the spoken narration") {
            return "Twelve degrees of loose pea gravel turns eighty thousand pounds of momentum into heat. Each tire sinks straight down. Concrete barriers keep the rig inside the lane."
        }

        let isFirst: Bool = lock.withLock {
            draftCalls += 1
            return draftCalls == 1
        }
        if injectSlopOnFirstDraft && isFirst {
            return "In a world where trucks lose brakes, let's delve into a tapestry of gravel. It is not just dirt, but a crucial game-changer."
        }
        if prompt.hasPrefix("Write the spoken narration for a ") {
            // Short clips ask for a line sized to the clip.
            return "Loose pea gravel stops a runaway truck fast. Each tire sinks deep."
        }
        return "Twelve degrees of loose pea gravel stops an eighty-thousand-pound truck fast. Each tire sinks into the bed. Side barriers keep the rig straight."
    }

    private static func extractLine(_ prefix: String, in text: String) -> String? {
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(prefix) {
                return trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func shotlistJSON(projectID: String, title: String) -> String {
        """
        {
          "schema_version": "1.0",
          "project_id": "\(projectID)",
          "title": "\(title)",
          "style_preset": "gritty_documentary_35mm",
          "fps": 24,
          "resolution": { "width": 704, "height": 512 },
          "created_at": "2026-12-16T00:00:00Z",
          "shots": [
            {
              "shot_id": "sc01_sh01",
              "beat_id": "b01",
              "narration": "Twelve degrees of loose pea gravel turns eighty thousand pounds of momentum into heat.",
              "duration_sec": 4.0,
              "frame_count": 97,
              "motion_mode": "keyframe_i2v",
              "blockout": {
                "unit": "m",
                "sculta_code": "ramp = box(6.0, 20.0, 0.8) | rot(12, 0, 0) | align_z0(0)\\ntruck = box(2.5, 9.0, 3.2) | move(0, 0, 2.2) | rot(12, 0, 0)",
                "camera": { "lens_mm": 35, "eye_m": [10.0, -9.0, 3.0], "target_m": [0.0, 1.0, 2.4], "up": [0, 0, 1], "framing": "three_quarter" },
                "key_light": { "azimuth_deg": 135, "elevation_deg": 32 },
                "render_passes": ["depth", "lineart", "mask"]
              },
              "controlnet": {
                "surface_prompt": "weathered red truck cab, brushed aluminum trailer, loose grey pea gravel, overcast daylight",
                "negative_prompt": "cartoon, plastic, watermark, text",
                "weights": { "depth": 0.9, "lineart": 0.75, "denoise": 0.8 },
                "seed": 1001
              },
              "motion_prompt": "truck climbs slowly into gravel kicking up fine dust; camera stays locked"
            },
            {
              "shot_id": "sc01_sh02",
              "beat_id": "b02",
              "narration": "Side barriers keep the rig inside the lane.",
              "duration_sec": 2.0,
              "frame_count": 49,
              "motion_mode": "still_parallax",
              "blockout": {
                "unit": "m",
                "sculta_code": "lane = box(6.0, 12.0, 0.3) | align_z0(0)\\nwall_l = box(0.6, 12.0, 1.2) | move(-3.3, 0, 0) | align_z0(0)",
                "camera": { "lens_mm": 35, "eye_m": [0.0, -10.0, 5.5], "target_m": [0.0, 1.0, 0.5], "up": [0, 0, 1], "framing": "high_wide" },
                "render_passes": ["depth", "lineart"]
              },
              "controlnet": {
                "surface_prompt": "concrete safety barrier next to raked pea gravel, muted overcast light",
                "negative_prompt": "cartoon, text, watermark",
                "weights": { "depth": 0.9, "lineart": 0.75, "denoise": 0.8 },
                "seed": 1002
              },
              "motion_prompt": "subtle slow push-in parallax"
            }
          ]
        }
        """
    }

    private static func revisedShotJSON() -> String {
        """
        {
          "shot_id": "sc01_sh01",
          "beat_id": "b01",
          "narration": "Twelve degrees of loose pea gravel turns eighty thousand pounds of momentum into heat.",
          "duration_sec": 4.0,
          "frame_count": 97,
          "motion_mode": "keyframe_i2v",
          "blockout": {
            "unit": "m",
            "sculta_code": "ramp = box(6.0, 20.0, 0.8) | rot(12, 0, 0) | align_z0(0)\\ntruck = box(2.5, 9.0, 3.2) | move(0, 0, 2.5) | rot(12, 0, 0)",
            "camera": { "lens_mm": 35, "eye_m": [11.0, -9.5, 3.2], "target_m": [0.0, 1.0, 2.6], "up": [0, 0, 1], "framing": "three_quarter" },
            "key_light": { "azimuth_deg": 135, "elevation_deg": 32 },
            "render_passes": ["depth", "lineart", "mask"]
          },
          "controlnet": {
            "surface_prompt": "weathered red truck cab, brushed aluminum trailer, loose grey pea gravel, overcast daylight",
            "negative_prompt": "cartoon, plastic, watermark, text",
            "weights": { "depth": 0.9, "lineart": 0.75, "denoise": 0.8 },
            "seed": 1001
          },
          "motion_prompt": "truck climbs slowly into gravel kicking up fine dust; camera stays locked"
        }
        """
    }
}
