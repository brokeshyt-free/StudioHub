import Foundation
import StudioContract

/// Deterministic, CPU-only ($0) clip quality checker using `ffprobe` and `ffmpeg`.
public enum ClipQualityChecker {
    public struct ProbeInfo: Equatable, Sendable {
        public let width: Int
        public let height: Int
        public let durationSec: Double

        public init(width: Int, height: Int, durationSec: Double) {
            self.width = width
            self.height = height
            self.durationSec = durationSec
        }
    }

    public struct AudioProbeInfo: Equatable, Sendable {
        public let codec: String
        public let sampleRate: Int
        public let channels: Int
        public let durationSec: Double

        public init(codec: String, sampleRate: Int, channels: Int, durationSec: Double) {
            self.codec = codec
            self.sampleRate = sampleRate
            self.channels = channels
            self.durationSec = durationSec
        }
    }

    public static func probe(clipURL: URL, appSupportRoot: URL = StudioPaths.defaultAppSupportRoot) -> ProbeInfo? {
        guard let (code, stdout, _) = FFmpegRunner.capture(
            binary: "ffprobe",
            args: [
                "-v", "error",
                "-select_streams", "v:0",
                "-show_entries", "stream=width,height,duration:format=duration",
                "-of", "json",
                clipURL.path
            ],
            appSupportRoot: appSupportRoot
        ), code == 0,
              let data = stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]],
              let first = streams.first,
              let w = first["width"] as? Int,
              let h = first["height"] as? Int else {
            return nil
        }
        let streamDur = (first["duration"] as? String).flatMap(Double.init)
        let fmtDur = ((json["format"] as? [String: Any])?["duration"] as? String).flatMap(Double.init)
        return ProbeInfo(width: w, height: h, durationSec: streamDur ?? fmtDur ?? 0.0)
    }

    /// Probes the first audio stream of a media file (video or standalone `.mp3`/`.wav`).
    public static func probeAudio(mediaURL: URL, appSupportRoot: URL = StudioPaths.defaultAppSupportRoot) -> AudioProbeInfo? {
        guard let (code, stdout, _) = FFmpegRunner.capture(
            binary: "ffprobe",
            args: [
                "-v", "error",
                "-select_streams", "a:0",
                "-show_entries", "stream=codec_name,sample_rate,channels,duration:format=duration",
                "-of", "json",
                mediaURL.path
            ],
            appSupportRoot: appSupportRoot
        ), code == 0,
              let data = stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]],
              let first = streams.first else {
            return nil
        }
        let codec = (first["codec_name"] as? String) ?? "unknown"
        let sr = (first["sample_rate"] as? String).flatMap(Int.init) ?? (first["sample_rate"] as? Int) ?? 0
        let ch = (first["channels"] as? Int) ?? 0
        let streamDur = (first["duration"] as? String).flatMap(Double.init)
        let fmtDur = ((json["format"] as? [String: Any])?["duration"] as? String).flatMap(Double.init)
        return AudioProbeInfo(codec: codec, sampleRate: sr, channels: ch, durationSec: streamDur ?? fmtDur ?? 0.0)
    }

    /// Measures `mean_volume:` in dB using FFmpeg's `volumedetect` filter (returns nil if unreadable).
    public static func detectMeanVolumeDB(mediaURL: URL, appSupportRoot: URL = StudioPaths.defaultAppSupportRoot) -> Double? {
        guard let (code, _, stderr) = FFmpegRunner.capture(
            binary: "ffmpeg",
            args: ["-i", mediaURL.path, "-vn", "-af", "volumedetect", "-f", "null", "-"],
            appSupportRoot: appSupportRoot
        ), code == 0 else {
            return nil
        }
        for line in stderr.split(separator: "\n") {
            guard let range = line.range(of: "mean_volume:") else { continue }
            let after = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            if let token = after.split(whereSeparator: { $0.isWhitespace }).first,
               let val = Double(token), val.isFinite {
                return val
            }
        }
        return nil
    }

    /// Sums `black_duration:` or `freeze_duration:` matches in ffmpeg filter stderr output.
    public static func sumFilterDurations(stderr: String, key: String) -> Double {
        var total = 0.0
        for line in stderr.split(separator: "\n") {
            guard let range = line.range(of: key) else { continue }
            let after = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            let token = after.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "|" }).first
            if let t = token, let val = Double(t), val.isFinite {
                total += val
            }
        }
        return total
    }

    /// Parses total duration from ffmpeg `blackdetect` or `freezedetect` stderr, including
    /// intervals that start and remain active through EOF (when `freezedetect` emits
    /// `freeze_start:` without a closing `freeze_duration:` line).
    public static func totalFilterDuration(
        stderr: String,
        startKey: String,
        durationKey: String,
        clipDurationSec: Double
    ) -> Double {
        func extractDouble(from line: Substring, after key: String) -> Double? {
            guard let range = line.range(of: key) else { return nil }
            let after = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            guard let token = after.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "|" }).first,
                  let val = Double(token), val.isFinite else {
                return nil
            }
            return val
        }

        var total = 0.0
        var openStart: Double?
        for line in stderr.split(separator: "\n") {
            if let s = extractDouble(from: line, after: startKey) {
                openStart = s
            }
            if let d = extractDouble(from: line, after: durationKey) {
                total += d
                openStart = nil
            }
        }
        if let s = openStart {
            total += max(0.0, clipDurationSec - s)
        }
        return min(clipDurationSec, max(0.0, total))
    }

    public static func evaluate(
        shot: Shot,
        clipURL: URL?,
        expectedWidth: Int,
        expectedHeight: Int,
        isMock: Bool,
        minScore: Int,
        appSupportRoot: URL = StudioPaths.defaultAppSupportRoot,
        expectAudio: Bool = false,
        voiceDurationSec: Double? = nil,
        visualDurationSec: Double? = nil
    ) -> ShotReviewVerdict {
        let fm = FileManager.default
        guard let clipURL,
              let attrs = try? fm.attributesOfItem(atPath: clipURL.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize > 0 else {
            return ShotReviewVerdict(
                shotID: shot.shotID,
                passed: false,
                score: 0,
                source: .deterministic,
                reason: .renderError,
                details: "Missing or empty clip.mp4.",
                suggestedFix: "Simplify sculta_code and prompts so the shot renders cleanly.",
                checks: ["file_missing"]
            )
        }

        var checks = ["file_ok"]
        if isMock {
            if expectAudio, FFmpegRunner.locateFFprobe(appSupportRoot: appSupportRoot) != nil {
                guard probeAudio(mediaURL: clipURL, appSupportRoot: appSupportRoot) != nil else {
                    return ShotReviewVerdict(
                        shotID: shot.shotID,
                        passed: false,
                        score: 2,
                        source: .deterministic,
                        reason: .renderError,
                        details: "Expected audio stream is missing in voiced clip.",
                        suggestedFix: "Verify ElevenLabs synthesis and ffmpeg audio muxing.",
                        checks: checks + ["audio_missing"]
                    )
                }
                checks.append("audio_ok")
            }
            // In mock mode clips are intentionally short (0.5–0.8s) or placeholder bytes.
            return ShotReviewVerdict(
                shotID: shot.shotID,
                passed: true,
                score: max(minScore, 9),
                source: .deterministic,
                details: "Mock clip verified (\(fileSize) bytes).",
                checks: checks + ["mock_ok"]
            )
        }

        guard let info = probe(clipURL: clipURL, appSupportRoot: appSupportRoot) else {
            return ShotReviewVerdict(
                shotID: shot.shotID,
                passed: false,
                score: 1,
                source: .deterministic,
                reason: .renderError,
                details: "clip.mp4 could not be probed by ffprobe (corrupt or unreadable stream).",
                suggestedFix: "Re-render with simplified motion_prompt and verified keyframe.",
                checks: checks + ["probe_failed"]
            )
        }
        checks.append("probe_ok")

        if info.width != expectedWidth || info.height != expectedHeight {
            return ShotReviewVerdict(
                shotID: shot.shotID,
                passed: false,
                score: 4,
                source: .deterministic,
                reason: .resolutionMismatch,
                details: "Expected \(expectedWidth)x\(expectedHeight), got \(info.width)x\(info.height).",
                suggestedFix: "Ensure shot matches shotlist resolution and aspect ratio.",
                checks: checks + ["resolution_mismatch"]
            )
        }
        checks.append("resolution_ok")

        // Account for gentle last-frame tpad hold (up to +2.0s) when voiceover slightly outlasts the visual clip.
        let baseVisualDur = visualDurationSec ?? shot.durationSec
        if let vDur = voiceDurationSec, vDur > baseVisualDur + FFmpegRunner.maxVoiceOverrunPadSec + 0.05 {
            let overflow = vDur - baseVisualDur
            let trimWords = max(3, Int((overflow * 2.5).rounded()))
            return ShotReviewVerdict(
                shotID: shot.shotID,
                passed: false,
                score: 5,
                source: .deterministic,
                reason: .durationMismatch,
                details: String(format: "Voiceover (%.2fs) exceeds clip duration (%.2fs) by %.2fs.", vDur, baseVisualDur, overflow),
                suggestedFix: "Trim narration by ~\(trimWords) words or increase duration_sec to \(String(format: "%.1f", min(15.0, ceil(vDur))))s so ElevenLabs audio fits cleanly.",
                checks: checks + ["audio_overflow"]
            )
        }

        let targetDur: Double
        if let vDur = voiceDurationSec, vDur > shot.durationSec {
            targetDur = min(shot.durationSec + FFmpegRunner.maxVoiceOverrunPadSec, vDur)
        } else {
            targetDur = shot.durationSec
        }
        let drift = abs(info.durationSec - targetDur)
        if drift > 0.65 {
            return ShotReviewVerdict(
                shotID: shot.shotID,
                passed: false,
                score: 5,
                source: .deterministic,
                reason: .durationMismatch,
                details: String(format: "Clip duration %.2fs differs from target %.2fs by %.2fs.", info.durationSec, targetDur, drift),
                suggestedFix: "Adjust frame_count (49/73/97/121) to better match duration_sec.",
                checks: checks + ["duration_mismatch"]
            )
        }
        checks.append("duration_ok")

        // Audio stream & loudness verification when voiceover/audio is expected.
        if expectAudio {
            guard probeAudio(mediaURL: clipURL, appSupportRoot: appSupportRoot) != nil else {
                return ShotReviewVerdict(
                    shotID: shot.shotID,
                    passed: false,
                    score: 2,
                    source: .deterministic,
                    reason: .renderError,
                    details: "Voiced clip is missing its audio stream.",
                    suggestedFix: "Verify ElevenLabs synthesis and ffmpeg audio muxing.",
                    checks: checks + ["audio_missing"]
                )
            }
            if !shot.narration.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let meanDB = detectMeanVolumeDB(mediaURL: clipURL, appSupportRoot: appSupportRoot),
               meanDB < -65.0 {
                return ShotReviewVerdict(
                    shotID: shot.shotID,
                    passed: false,
                    score: 3,
                    source: .deterministic,
                    reason: .renderError,
                    details: String(format: "Narration audio track is nearly silent (mean %.1f dB).", meanDB),
                    suggestedFix: "Check ElevenLabs voice ID and narration text for unpronounceable symbols.",
                    checks: checks + ["audio_silent"]
                )
            }
            checks.append("audio_ok")
        }

        // Black frame detection
        if info.durationSec > 0.2,
           let (bCode, _, bErr) = FFmpegRunner.capture(
               binary: "ffmpeg",
               args: ["-i", clipURL.path, "-vf", "blackdetect=d=0.1:pix_th=0.05", "-an", "-f", "null", "-"],
               appSupportRoot: appSupportRoot
           ), bCode == 0 {
            let blackSec = totalFilterDuration(
                stderr: bErr,
                startKey: "black_start:",
                durationKey: "black_duration:",
                clipDurationSec: info.durationSec
            )
            let ratio = blackSec / info.durationSec
            if ratio >= 0.60 {
                return ShotReviewVerdict(
                    shotID: shot.shotID,
                    passed: false,
                    score: 2,
                    source: .deterministic,
                    reason: .blackFrame,
                    details: "\(Int(ratio * 100))% of clip is near-black.",
                    suggestedFix: "Brighten surface_prompt lighting mood and add an explicit key_light elevation.",
                    checks: checks + ["black_frame"]
                )
            }
            checks.append("luma_ok")
        }

        // Frozen clip detection on dynamic motion modes (excludes intentional trailing tpad voiceover holds)
        if shot.motionMode != .stillParallax && info.durationSec >= 1.0,
           let (fCode, _, fErr) = FFmpegRunner.capture(
               binary: "ffmpeg",
               args: ["-i", clipURL.path, "-vf", "freezedetect=n=0.002:d=0.4", "-an", "-f", "null", "-"],
               appSupportRoot: appSupportRoot
           ), fCode == 0 {
            let freezeSec = totalFilterDuration(
                stderr: fErr,
                startKey: "freeze_start:",
                durationKey: "freeze_duration:",
                clipDurationSec: info.durationSec
            )
            let intentionalHoldSec = max(0.0, info.durationSec - baseVisualDur)
            let visualFreezeSec = max(0.0, freezeSec - intentionalHoldSec)
            let ratio = visualFreezeSec / max(0.2, min(info.durationSec, baseVisualDur))
            if ratio >= 0.85 {
                return ShotReviewVerdict(
                    shotID: shot.shotID,
                    passed: false,
                    score: 4,
                    source: .deterministic,
                    reason: .frozenMotion,
                    details: "\(Int(min(1.0, ratio) * 100))% of clip is static on a \(shot.motionMode.rawValue) shot.",
                    suggestedFix: "Strengthen motion_prompt action verbs and add camera end_eye_m displacement.",
                    checks: checks + ["frozen_motion"]
                )
            }
            checks.append("motion_ok")
        }

        return ShotReviewVerdict(
            shotID: shot.shotID,
            passed: true,
            score: max(minScore, 9),
            source: .deterministic,
            details: String(format: "%dx%d, %.2fs — passed all technical checks.", info.width, info.height, info.durationSec),
            checks: checks
        )
    }

    /// Deterministic FNV-1a 64-bit hex digest (no CryptoKit dependency; identical on macOS & Linux).
    public static func fnv1aHex(_ string: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }
}
