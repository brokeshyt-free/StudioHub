import Foundation
import StudioContract

public struct MFluxBatchJob: Sendable {
    public let shot: Shot
    public let depthURL: URL
    public let lineartURL: URL?
    public let outputURL: URL
    public let options: TextureRenderOptions

    public init(shot: Shot, depthURL: URL, lineartURL: URL?, outputURL: URL, options: TextureRenderOptions) {
        self.shot = shot
        self.depthURL = depthURL
        self.lineartURL = lineartURL
        self.outputURL = outputURL
        self.options = options
    }
}

public enum FFmpegRunner {
    /// Maximum gentle last-frame freeze hold (`tpad`) when voiceover slightly outlasts visual clip.
    public static let maxVoiceOverrunPadSec: Double = 2.0

    public static func locate(binary: String = "ffmpeg", appSupportRoot: URL = StudioPaths.defaultAppSupportRoot) -> URL? {
        let fm = FileManager.default
        var candidates = [
            appSupportRoot.appendingPathComponent("bin/\(binary)").path,
            StudioPaths.defaultAppSupportRoot.appendingPathComponent("bin/\(binary)").path,
            "/opt/homebrew/bin/\(binary)",
            "/usr/local/bin/\(binary)",
            "/usr/bin/\(binary)"
        ]
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                candidates.append(String(dir) + "/\(binary)")
            }
        }
        for c in candidates where fm.isExecutableFile(atPath: c) {
            return URL(fileURLWithPath: c)
        }
        return nil
    }

    public static func locateFFprobe(appSupportRoot: URL = StudioPaths.defaultAppSupportRoot) -> URL? {
        locate(binary: "ffprobe", appSupportRoot: appSupportRoot)
    }

    /// Version of the installed FFmpeg (for example "7.1"), or nil when it is not installed.
    public static func version(appSupportRoot: URL = StudioPaths.defaultAppSupportRoot) -> String? {
        guard let (code, out, _) = capture(binary: "ffmpeg", args: ["-version"], appSupportRoot: appSupportRoot), code == 0 else {
            return nil
        }
        // First line: "ffmpeg version 7.1 Copyright (c) 2000-2024 the FFmpeg developers"
        let first = out.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? ""
        let words = first.split(separator: " ")
        if let i = words.firstIndex(of: "version"), i + 1 < words.count {
            return String(words[i + 1])
        }
        return first.isEmpty ? nil : first
    }

    private static let colorAndTimescaleArgs = [
        "-colorspace", "bt709",
        "-color_primaries", "bt709",
        "-color_trc", "bt709",
        "-video_track_timescale", "24000"
    ]

    public static func run(_ args: [String], appSupportRoot: URL = StudioPaths.defaultAppSupportRoot) throws {
        guard let bin = locate(appSupportRoot: appSupportRoot) else {
            throw NSError(domain: "VideoWorker", code: 20, userInfo: [NSLocalizedDescriptionKey: "ffmpeg not found. Open Studio Hub → Apps and click 'Install FFmpeg' (or 'Install Runtime')."])
        }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = args
        let err = Pipe()
        proc.standardError = err
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(data: errData, encoding: .utf8) ?? ""
            throw NSError(domain: "VideoWorker", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "ffmpeg failed: \(msg.suffix(400))"])
        }
    }

    /// Runs `ffmpeg` or `ffprobe` and returns `(exitCode, stdout, stderr)`.
    public static func capture(binary: String = "ffmpeg", args: [String], appSupportRoot: URL = StudioPaths.defaultAppSupportRoot) -> (Int32, String, String)? {
        guard let bin = locate(binary: binary, appSupportRoot: appSupportRoot) else { return nil }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = args
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        do {
            try proc.run()
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (
                proc.terminationStatus,
                String(data: outData, encoding: .utf8) ?? "",
                String(data: errData, encoding: .utf8) ?? ""
            )
        } catch {
            return nil
        }
    }

    public static func makeStillParallax(imageURL: URL, width: Int, height: Int, fps: Int, frameCount: Int, outputURL: URL) throws {
        // 4x Lanczos prescale eliminates FFmpeg zoompan integer-coordinate micro-jitter on slow zooms.
        let vf = "scale=\(width * 4):\(height * 4):flags=lanczos:force_original_aspect_ratio=increase,crop=\(width * 4):\(height * 4),zoompan=z='min(zoom+0.0008,1.08)':d=\(frameCount):x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':s=\(width)x\(height):fps=\(fps),setsar=1,format=yuv420p"
        try run([
            "-y", "-i", imageURL.path,
            "-vf", vf,
            "-frames:v", String(frameCount),
            "-c:v", "libx264", "-crf", "16", "-preset", "fast", "-pix_fmt", "yuv420p"
        ] + colorAndTimescaleArgs + [
            "-an", "-movflags", "+faststart",
            outputURL.path
        ])
    }

    /// Scales and centre-crops a picture so it fills a `width` x `height` frame exactly.
    public static func fitImage(inputURL: URL, width: Int, height: Int, outputURL: URL) throws {
        try run([
            "-y", "-i", inputURL.path,
            "-vf", "scale=\(width):\(height):flags=lanczos:force_original_aspect_ratio=increase,crop=\(width):\(height)",
            "-frames:v", "1",
            outputURL.path
        ])
    }

    public static func makeStaticClip(imageURL: URL, width: Int, height: Int, fps: Int, durationSec: Double, outputURL: URL) throws {
        try run([
            "-y", "-loop", "1", "-i", imageURL.path,
            "-t", String(format: "%.2f", max(0.5, durationSec)),
            "-vf", "scale=\(width):\(height):flags=lanczos,setsar=1,format=yuv420p",
            "-r", String(fps),
            "-c:v", "libx264", "-crf", "16", "-preset", "fast", "-pix_fmt", "yuv420p"
        ] + colorAndTimescaleArgs + [
            "-an", "-movflags", "+faststart",
            outputURL.path
        ])
    }

    /// Artifact-free 2x spatial upscale using FFmpeg Lanczos (unless STUDIO_UPSCALER_CMD is set).
    public static func upscale2x(inputURL: URL, outputURL: URL, keepAudio: Bool = false) throws {
        if let custom = ProcessInfo.processInfo.environment["STUDIO_UPSCALER_CMD"],
           FileManager.default.isExecutableFile(atPath: custom) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: custom)
            proc.arguments = [inputURL.path, outputURL.path]
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                throw NSError(domain: "VideoWorker", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "Custom upscaler exited with \(proc.terminationStatus)."])
            }
            return
        }
        let audioArgs = keepAudio ? ["-c:a", "aac", "-ar", "44100", "-ac", "2", "-b:a", "192k"] : ["-an"]
        try run([
            "-y", "-i", inputURL.path,
            "-vf", "scale=iw*2:ih*2:flags=lanczos,setsar=1,format=yuv420p",
            "-c:v", "libx264", "-crf", "16", "-preset", "fast", "-pix_fmt", "yuv420p"
        ] + colorAndTimescaleArgs + audioArgs + [
            "-movflags", "+faststart",
            outputURL.path
        ])
    }

    public static func concat(clips: [URL], outputURL: URL, keepAudio: Bool = false) throws {
        guard !clips.isEmpty else { return }
        let listURL = outputURL.deletingLastPathComponent().appendingPathComponent("concat_list.txt")
        let body = clips.map { "file '\($0.path.replacingOccurrences(of: "'", with: "'\\''"))'" }.joined(separator: "\n") + "\n"
        try body.write(to: listURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: listURL) }
        do {
            try run([
                "-y", "-f", "concat", "-safe", "0", "-i", listURL.path,
                "-c", "copy", "-movflags", "+faststart",
                outputURL.path
            ])
        } catch {
            // Graceful fallback when external/cloud clips have mismatched H.264 parameters.
            fputs("[ffmpeg] concat -c copy failed; falling back to normalized re-encode.\n", stderr)
            let audioArgs = keepAudio ? ["-c:a", "aac", "-ar", "44100", "-ac", "2", "-b:a", "192k"] : ["-an"]
            try run([
                "-y", "-f", "concat", "-safe", "0", "-i", listURL.path,
                "-c:v", "libx264", "-crf", "16", "-preset", "fast", "-pix_fmt", "yuv420p"
            ] + colorAndTimescaleArgs + audioArgs + [
                "-movflags", "+faststart",
                outputURL.path
            ])
        }
    }

    public static func packImageSequence(dir: URL, fps: Int, outputURL: URL) throws {
        let pattern = dir.appendingPathComponent("frame_%04d.png").path
        try run([
            "-y", "-framerate", String(fps), "-i", pattern,
            "-c:v", "libx264", "-crf", "18", "-preset", "fast", "-pix_fmt", "yuv420p",
            outputURL.path
        ])
    }

    /// Center-crops & scales cloud/external clips edge-to-edge (no black letterbox bars) with uniform timescale & bt709 tags.
    public static func conformClip(inputURL: URL, width: Int, height: Int, fps: Int, durationSec: Double, outputURL: URL, keepAudio: Bool = false) throws {
        let vf = "scale=\(width):\(height):flags=lanczos:force_original_aspect_ratio=increase,crop=\(width):\(height),fps=\(fps),setsar=1,format=yuv420p"
        let audioArgs = keepAudio ? ["-c:a", "aac", "-ar", "44100", "-ac", "2", "-b:a", "192k"] : ["-an"]
        try run([
            "-y", "-i", inputURL.path,
            "-t", String(format: "%.2f", max(0.5, durationSec)),
            "-vf", vf,
            "-c:v", "libx264", "-crf", "16", "-preset", "fast", "-pix_fmt", "yuv420p"
        ] + colorAndTimescaleArgs + audioArgs + [
            "-movflags", "+faststart",
            outputURL.path
        ])
    }

    /// Brings a clip made by a video model on this Mac to the frame size, frame rate and length
    /// of its shot, so it joins cleanly with the other clips. A longer clip is cut at the shot's
    /// length; a shorter one holds its last picture to the end. Returns the seconds of hold
    /// (0 when the clip was long enough).
    @discardableResult
    public static func fitClipToShot(
        inputURL: URL,
        width: Int,
        height: Int,
        fps: Int,
        durationSec: Double,
        outputURL: URL,
        keepAudio: Bool = false,
        appSupportRoot: URL = StudioPaths.defaultAppSupportRoot
    ) throws -> Double {
        let target = max(0.5, durationSec)
        let have = ClipQualityChecker.probe(clipURL: inputURL, appSupportRoot: appSupportRoot)?.durationSec ?? 0
        let hold = (have > 0 && have + 0.02 < target) ? (target - have) : 0
        var vf = "scale=\(width):\(height):flags=lanczos:force_original_aspect_ratio=increase,crop=\(width):\(height),fps=\(fps),setsar=1"
        if hold > 0 {
            // A little more than needed; `-t` below cuts the clip at exactly the shot's length.
            vf += String(format: ",tpad=stop_mode=clone:stop_duration=%.3f", hold + 0.25)
        }
        vf += ",format=yuv420p"
        var audioArgs = ["-an"]
        if keepAudio, ClipQualityChecker.probeAudio(mediaURL: inputURL, appSupportRoot: appSupportRoot) != nil {
            audioArgs = (hold > 0 ? ["-af", "apad"] : []) + ["-c:a", "aac", "-ar", "44100", "-ac", "2", "-b:a", "192k"]
        }
        try run([
            "-y", "-i", inputURL.path,
            "-t", String(format: "%.3f", target),
            "-vf", vf,
            "-c:v", "libx264", "-crf", "16", "-preset", "fast", "-pix_fmt", "yuv420p"
        ] + colorAndTimescaleArgs + audioArgs + [
            "-movflags", "+faststart",
            outputURL.path
        ], appSupportRoot: appSupportRoot)
        return hold
    }

    /// Muxes a synthesized voiceover onto a silent video clip with broadcast loudness leveling
    /// (`highpass=65Hz` + EBU R128 `-16 LUFS`). If the voiceover is slightly longer than the clip,
    /// gently holds the final video frame (`tpad` up to `maxVoiceOverrunPadSec`) so the narrator is
    /// never cut off mid-word. Returns `(extendedBySec, audioDurationSec)`.
    @discardableResult
    public static func muxVoiceover(
        videoURL: URL,
        audioURL: URL,
        outputURL: URL,
        appSupportRoot: URL = StudioPaths.defaultAppSupportRoot,
        normalizeLoudness: Bool = true
    ) throws -> (extendedSec: Double, audioDurationSec: Double?) {
        let vDur = ClipQualityChecker.probe(clipURL: videoURL, appSupportRoot: appSupportRoot)?.durationSec
        let aDur = ClipQualityChecker.probeAudio(mediaURL: audioURL, appSupportRoot: appSupportRoot)?.durationSec
        let afBase = normalizeLoudness ? "highpass=f=65,loudnorm=I=-16:TP=-1.5:LRA=11" : "anull"

        if let vDur, let aDur, aDur > vDur + 0.08 {
            let pad = min(maxVoiceOverrunPadSec, (aDur - vDur) + 0.08)
            try run([
                "-y",
                "-i", videoURL.path,
                "-i", audioURL.path,
                "-map", "0:v:0", "-map", "1:a:0",
                "-vf", String(format: "tpad=stop_mode=clone:stop_duration=%.3f,setsar=1,format=yuv420p", pad),
                "-c:v", "libx264", "-crf", "16", "-preset", "fast", "-pix_fmt", "yuv420p"
            ] + colorAndTimescaleArgs + [
                "-af", "\(afBase),apad",
                "-c:a", "aac", "-ar", "44100", "-ac", "2", "-b:a", "192k",
                "-shortest",
                "-movflags", "+faststart",
                outputURL.path
            ], appSupportRoot: appSupportRoot)
            return (pad, aDur)
        }

        try run([
            "-y",
            "-i", videoURL.path,
            "-i", audioURL.path,
            "-map", "0:v:0", "-map", "1:a:0",
            "-c:v", "copy",
            "-af", "\(afBase),apad",
            "-c:a", "aac", "-ar", "44100", "-ac", "2", "-b:a", "192k",
            "-shortest",
            "-movflags", "+faststart",
            outputURL.path
        ], appSupportRoot: appSupportRoot)
        return (0.0, aDur)
    }

    /// Attaches a matching silent 44.1 kHz stereo AAC track so clips without narration concat cleanly with voiced clips.
    public static func addSilentAudio(videoURL: URL, outputURL: URL) throws {
        try run([
            "-y",
            "-i", videoURL.path,
            "-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=44100",
            "-map", "0:v:0", "-map", "1:a:0",
            "-c:v", "copy",
            "-c:a", "aac", "-ar", "44100", "-ac", "2", "-b:a", "192k",
            "-shortest",
            "-movflags", "+faststart",
            outputURL.path
        ])
    }

    /// Extracts first, mid, and last PNG frames for visual review (384px wide, fast & lightweight).
    public static func extractReviewFrames(clipURL: URL, durationSec: Double, outDir: URL) -> [URL] {
        guard locate() != nil else { return [] }
        let dur = max(0.2, durationSec)
        let stamps: [(String, Double)] = [
            ("review_first.png", min(0.05, dur * 0.1)),
            ("review_mid.png", dur * 0.5),
            ("review_last.png", max(0.0, dur - 0.12))
        ]
        var extracted: [URL] = []
        for (name, ts) in stamps {
            let dst = outDir.appendingPathComponent(name)
            try? run([
                "-y", "-ss", String(format: "%.3f", ts), "-i", clipURL.path,
                "-frames:v", "1", "-vf", "scale=384:-2:flags=lanczos",
                dst.path
            ])
            if FileManager.default.isReadableFile(atPath: dst.path) {
                extracted.append(dst)
            }
        }
        return extracted
    }
}

public struct MockTextureBackend: TextureBackend {
    public let identifier = "mock-controlnet"
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public func textureKeyframe(shot: Shot, depthURL: URL, lineartURL: URL?, outputURL: URL, options: TextureRenderOptions) async throws {
        if FileManager.default.fileExists(atPath: depthURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
            try FileManager.default.copyItem(at: depthURL, to: outputURL)
        } else {
            try MetalPassRenderer.writePlaceholderPNG(width: width, height: height, rgb: (180, 120, 90), to: outputURL)
        }
    }
}

/// Runs a tool, passes what it prints to stderr on to our own stderr as it comes (so the app's
/// log shows it live) and keeps the last part for error reports.
public enum ToolRunner {
    public struct Outcome: Sendable {
        public let exitCode: Int32
        /// The last part of what the tool printed to stderr.
        public let stderrTail: String

        public init(exitCode: Int32, stderrTail: String) {
            self.exitCode = exitCode
            self.stderrTail = stderrTail
        }
    }

    private final class TailBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private let limit: Int

        init(limit: Int) {
            self.limit = max(256, limit)
        }

        func append(_ chunk: Data) {
            lock.withLock {
                data.append(chunk)
                if data.count > limit {
                    data = Data(data.suffix(limit))
                }
            }
        }

        var text: String {
            lock.withLock { String(decoding: data, as: UTF8.self) }
        }
    }

    private struct HandleBox: @unchecked Sendable {
        let handle: FileHandle
    }

    public static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        tailLimit: Int = 6_000
    ) throws -> Outcome {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        if let environment { proc.environment = environment }
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()

        let tail = TailBuffer(limit: tailLimit)
        let reader = HandleBox(handle: errPipe.fileHandleForReading)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            while true {
                let chunk = reader.handle.availableData
                if chunk.isEmpty { break }
                FileHandle.standardError.write(chunk)
                tail.append(chunk)
            }
            finished.signal()
        }
        proc.waitUntilExit()
        // The tool has exited, so its end of the pipe is closed and the reader reaches the end.
        // The timeout only matters if a child the tool started is still holding the pipe open.
        _ = finished.wait(timeout: .now() + 5)
        return Outcome(exitCode: proc.terminationStatus, stderrTail: tail.text)
    }

    /// The last few non-empty lines of a tool's output, joined into one line for a short message.
    public static func lastLines(_ text: String, count: Int = 2, limit: Int = 280) -> String {
        let lines = text
            .split(whereSeparator: { $0.isNewline || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let joined = lines.suffix(max(1, count)).joined(separator: " | ")
        return joined.count > limit ? String(joined.suffix(limit)) : joined
    }
}

/// What the picture step loads for a local picture model.
public struct MFluxModelSpec: Equatable, Sendable {
    /// mflux bit level.
    public let quantize: Int
    public let steps: Int
    /// Pre-packed Hugging Face repo of that bit level (the one the Download button fetches).
    public let repoID: String
    /// False when the requested model has no working route and FLUX.1 Depth (8-bit) stands in.
    public let isRequestedModel: Bool

    public init(quantize: Int, steps: Int, repoID: String, isRequestedModel: Bool) {
        self.quantize = quantize
        self.steps = steps
        self.repoID = repoID
        self.isRequestedModel = isRequestedModel
    }
}

/// What `mflux_texture.py` reports for one picture.
public struct MFluxJobResult: Codable, Equatable, Sendable {
    public var output: String
    public var ok: Bool
    /// `depth` or `outline`: which mflux tool painted (or tried to paint) the picture.
    public var tool: String
    /// `api` (mflux loaded once inside the helper) or `cli` (mflux's own command, once per picture).
    public var via: String
    public var error: String?
    public var seconds: Double?

    public init(output: String, ok: Bool, tool: String, via: String, error: String? = nil, seconds: Double? = nil) {
        self.output = output
        self.ok = ok
        self.tool = tool
        self.via = via
        self.error = error
        self.seconds = seconds
    }
}

/// Result of one run of the picture helper over a batch of pictures.
public struct MFluxBatchOutcome: Sendable {
    public let results: [MFluxJobResult]
    public let exitCode: Int32
    public let stderrTail: String

    public init(results: [MFluxJobResult], exitCode: Int32, stderrTail: String) {
        self.results = results
        self.exitCode = exitCode
        self.stderrTail = stderrTail
    }

    public func result(for outputURL: URL) -> MFluxJobResult? {
        results.first(where: { $0.output == outputURL.path })
    }
}

/// Paints keyframes with FLUX.1 through mflux (runs `mflux_texture.py` inside `venvs/mflux`).
/// The depth image goes to mflux's depth tool. The outline image goes to its outline tool when
/// that tool's model is on disk; otherwise the helper uses the depth tool for those shots too.
public struct MFluxTextureBackend: TextureBackend {
    public let identifier = "mflux"
    public let venvBin: URL
    public let hfHome: URL
    public let appSupportRoot: URL
    public let width: Int
    public let height: Int
    public let memoryCapGB: Double
    public let localModelID: String
    /// True when the preflight found the outline tool's models on disk. Only then may an
    /// outline-style shot go to mflux's outline tool.
    public let useOutlineTool: Bool

    public init(
        venvBin: URL,
        hfHome: URL,
        appSupportRoot: URL,
        width: Int,
        height: Int,
        memoryCapGB: Double = 28.0,
        localModelID: String = "flux1-depth-canny-8bit",
        useOutlineTool: Bool = false
    ) {
        self.venvBin = venvBin
        self.hfHome = hfHome
        self.appSupportRoot = appSupportRoot
        self.width = width
        self.height = height
        self.memoryCapGB = min(44.0, max(4.0, memoryCapGB))
        self.localModelID = localModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "flux1-depth-canny-8bit"
            : localModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.useOutlineTool = useOutlineTool
    }

    public var pythonURL: URL { venvBin.appendingPathComponent("python") }

    /// Maps a Studio local picture model to the mflux bit level and pre-packed repo it loads.
    /// A model without a working route is replaced by FLUX.1 Depth (8-bit).
    public static func resolveModelSpec(localModelID: String) -> MFluxModelSpec {
        if let spec = StudioModelCatalog.localPictureSpec(for: localModelID) {
            return MFluxModelSpec(quantize: spec.quantize, steps: 20, repoID: spec.repoID, isRequestedModel: true)
        }
        let standIn = StudioModelCatalog.localPictureSpec(for: StudioModelCatalog.defaultLocalTextureModelID)
        return MFluxModelSpec(
            quantize: standIn?.quantize ?? 8,
            steps: 20,
            repoID: standIn?.repoID ?? "mflux-community/flux-1-dev-depth-mflux-q8",
            isRequestedModel: false
        )
    }

    /// One line of the job file that `mflux_texture.py --batch-jsonl` reads.
    public func jobDictionary(for job: MFluxBatchJob) -> [String: Any] {
        let spec = Self.resolveModelSpec(localModelID: localModelID)
        let wantsOutline = (job.options.preferredPass == .lineart && job.lineartURL != nil)
        var dict: [String: Any] = [
            "control_pass": wantsOutline ? "lineart" : "depth",
            "depth_image": job.depthURL.path,
            "prompt": job.shot.controlnet.surfacePrompt,
            "quantize": spec.quantize,
            "width": width,
            "height": height,
            "steps": spec.steps,
            "outline_strength": job.shot.controlnet.weights.lineart,
            "output": job.outputURL.path
        ]
        if let outline = job.lineartURL { dict["outline_image"] = outline.path }
        if let seed = job.shot.controlnet.seed { dict["seed"] = seed }
        if let lora = job.options.textureLoRA, !lora.isEmpty {
            dict["lora_path"] = lora
            dict["lora_scale"] = job.options.textureLoRAScale
        }
        return dict
    }

    /// Paints all pictures in one Python process, so the FLUX weights load once instead of once
    /// per shot. One failed picture does not stop the others: check `results` (and the files)
    /// to see which pictures were made. Throws only when the helper cannot be started at all.
    public func textureBatch(jobs: [MFluxBatchJob], useQlipMLX: Bool) throws -> MFluxBatchOutcome {
        guard !jobs.isEmpty else { return MFluxBatchOutcome(results: [], exitCode: 0, stderrTail: "") }
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: pythonURL.path) else {
            throw NSError(domain: "VideoWorker", code: 30, userInfo: [NSLocalizedDescriptionKey: "The picture tool is not installed (no Python at \(pythonURL.path)). Open Studio Hub, go to Apps and click Install Runtime."])
        }
        guard let helper = Self.locateHelperScript(appSupportRoot: appSupportRoot) else {
            throw NSError(domain: "VideoWorker", code: 31, userInfo: [NSLocalizedDescriptionKey: "The app's picture helper (mflux_texture.py) was not found. Re-copy the app from the DMG."])
        }

        var lines: [String] = []
        for job in jobs {
            let data = try JSONSerialization.data(withJSONObject: jobDictionary(for: job), options: [.sortedKeys])
            if let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        let stamp = UUID().uuidString
        let batchFile = fm.temporaryDirectory.appendingPathComponent("mflux-batch-\(stamp).jsonl")
        let resultsFile = fm.temporaryDirectory.appendingPathComponent("mflux-results-\(stamp).json")
        try (lines.joined(separator: "\n") + "\n").write(to: batchFile, atomically: true, encoding: .utf8)
        defer {
            try? fm.removeItem(at: batchFile)
            try? fm.removeItem(at: resultsFile)
        }

        var args = [
            helper.path,
            "--batch-jsonl", batchFile.path,
            "--results-json", resultsFile.path,
            "--memory-cap", String(format: "%.1f", memoryCapGB)
        ]
        if useQlipMLX { args.append("--use-qlip") }
        if useOutlineTool { args.append("--outline-tool") }
        var env = ProcessInfo.processInfo.environment
        env["HF_HOME"] = hfHome.path
        env["MLX_LM_CACHE_LIMIT"] = "0"
        if env["STUDIO_MFLUX_ALLOW_DOWNLOAD"] != "1" {
            // The weights are checked before the render starts. Offline, a file mflux still
            // misses ends in a clear error (and the plain-render fallback) instead of a silent
            // multi-gigabyte download in the middle of a render.
            env["HF_HUB_OFFLINE"] = "1"
        }
        let outcome = try ToolRunner.run(executable: pythonURL, arguments: args, environment: env)
        let results = (try? JSONDecoder().decode([MFluxJobResult].self, from: Data(contentsOf: resultsFile))) ?? []
        return MFluxBatchOutcome(results: results, exitCode: outcome.exitCode, stderrTail: outcome.stderrTail)
    }

    public func textureKeyframe(shot: Shot, depthURL: URL, lineartURL: URL?, outputURL: URL, options: TextureRenderOptions) async throws {
        let job = MFluxBatchJob(shot: shot, depthURL: depthURL, lineartURL: lineartURL, outputURL: outputURL, options: options)
        let outcome = try textureBatch(jobs: [job], useQlipMLX: options.useQlipMLX)
        let result = outcome.result(for: outputURL)
        guard result?.ok != false, FileManager.default.fileExists(atPath: outputURL.path) else {
            let reason = result?.error ?? ToolRunner.lastLines(outcome.stderrTail)
            throw NSError(domain: "VideoWorker", code: Int(outcome.exitCode == 0 ? 32 : outcome.exitCode), userInfo: [NSLocalizedDescriptionKey: "mflux did not make the picture: \(reason.isEmpty ? "exit \(outcome.exitCode)" : reason)"])
        }
    }

    /// Installed versions inside the picture tool's environment (`mflux`, `mlx`, `python`).
    /// Empty when the environment or the helper is missing.
    public func versions() -> [String: String] {
        guard FileManager.default.isExecutableFile(atPath: pythonURL.path),
              let helper = Self.locateHelperScript(appSupportRoot: appSupportRoot) else { return [:] }
        let proc = Process()
        proc.executableURL = pythonURL
        proc.arguments = [helper.path, "--versions"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return [:]
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var versions: [String: String] = [:]
        for (key, value) in json {
            versions[key] = "\(value)"
        }
        return versions
    }

    /// The picture helper script: next to the worker binary (inside the app), then in the app
    /// support folder, then in a source checkout.
    public static func locateHelperScript(appSupportRoot: URL) -> URL? {
        let fm = FileManager.default
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let candidates = [
            exeDir.appendingPathComponent("mflux_texture.py"),
            appSupportRoot.appendingPathComponent("scripts/mflux_texture.py"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("scripts/mflux_texture.py")
        ]
        return candidates.first { fm.isReadableFile(atPath: $0.path) }
    }
}

public struct MockVideoBackend: VideoBackend {
    public let identifier = "mock-video"
    public let width: Int
    public let height: Int
    public let fps: Int

    public init(width: Int, height: Int, fps: Int) {
        self.width = width
        self.height = height
        self.fps = fps
    }

    public func generateClip(shot: Shot, firstKeyframeURL: URL, lastKeyframeURL: URL?, depthSequenceDir: URL?, outputURL: URL, options: VideoRenderOptions) async throws {
        if FFmpegRunner.locate() != nil {
            try FFmpegRunner.makeStaticClip(imageURL: firstKeyframeURL, width: width, height: height, fps: fps, durationSec: min(shot.durationSec, 0.8), outputURL: outputURL)
        } else {
            try Data("MOCK_MP4_\(shot.shotID)".utf8).write(to: outputURL)
        }
    }
}

/// What `ltx_video.py --job` reports for one clip.
public struct LTXJobResult: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: String?
    public var seconds: Double?
    /// True when the model was read from disk block by block (the program's `--low-ram`).
    public var lowRAM: Bool?
    /// Peak memory of the video program for this clip, as the system reported it.
    public var peakMemoryGB: Double?

    enum CodingKeys: String, CodingKey {
        case ok
        case error
        case seconds
        case lowRAM = "low_ram"
        case peakMemoryGB = "peak_memory_gb"
    }

    public init(ok: Bool, error: String? = nil, seconds: Double? = nil, lowRAM: Bool? = nil, peakMemoryGB: Double? = nil) {
        self.ok = ok
        self.error = error
        self.seconds = seconds
        self.lowRAM = lowRAM
        self.peakMemoryGB = peakMemoryGB
    }
}

/// What `ltx_video.py --check` reports: is the video program there, are the model files there.
public struct LTXModelCheck: Equatable, Sendable {
    /// False when the helper could not be run at all (no Python, no helper, no answer).
    public let ran: Bool
    /// True when the video model and its text encoder are complete on disk.
    public let ok: Bool
    /// What is missing, in plain words.
    public let problems: [String]
    /// Versions inside the video environment (`ltx-pipelines-mlx`, `mlx`, `python`, ...).
    public let versions: [String: String]

    public init(ran: Bool, ok: Bool, problems: [String], versions: [String: String]) {
        self.ran = ran
        self.ok = ok
        self.problems = problems
        self.versions = versions
    }

    /// Version of the video program, or nil when it is not in the environment.
    public var programVersion: String? {
        guard let version = versions["ltx-pipelines-mlx"], !version.isEmpty, version != "not installed" else { return nil }
        return version
    }
}

/// Makes one AI video clip per shot with LTX-2.3, through ltx-2-mlx (runs `ltx_video.py` inside
/// `venvs/video`). The clip starts from the shot's picture and follows its motion prompt. The
/// model files must already be on disk (Models > Video > Download): a render never downloads.
///
/// Each clip is one run of the program, which loads the text encoder, frees it and then loads
/// the video model. After it, FFmpeg brings the clip to the shot's size, frame rate and length.
public struct LTXVideoBackend: VideoBackend {
    public let identifier = "ltx-2-mlx"
    public let spec: StudioModelCatalog.LocalVideoSpec
    public let venvBin: URL
    public let hfHome: URL
    public let appSupportRoot: URL
    public let width: Int
    public let height: Int
    public let fps: Int
    public let memoryCapGB: Double

    /// The longest clip asked of the model (5 seconds at 24 fps). A longer shot holds the
    /// clip's last picture for the rest of its length.
    public static let maxFrames = 121
    public static let minFrames = 9

    public init(
        spec: StudioModelCatalog.LocalVideoSpec,
        venvBin: URL,
        hfHome: URL,
        appSupportRoot: URL,
        width: Int,
        height: Int,
        fps: Int,
        memoryCapGB: Double = 30.0
    ) {
        self.spec = spec
        self.venvBin = venvBin
        self.hfHome = hfHome
        self.appSupportRoot = appSupportRoot
        self.width = width
        self.height = height
        self.fps = max(1, fps)
        self.memoryCapGB = min(44.0, max(4.0, memoryCapGB))
    }

    public var pythonURL: URL { venvBin.appendingPathComponent("python") }

    /// Frames to ask the model for: the shortest clip LTX can make (8n+1 frames) that covers
    /// the shot's length, up to `maxFrames`.
    public static func frameCount(forDurationSec durationSec: Double, fps: Int) -> Int {
        let exact = max(0.0, durationSec.isFinite ? durationSec : 0.0) * Double(max(1, fps))
        let needed = max(1, Int((exact - 1e-6).rounded(.up)))
        let onGrid = ((needed + 6) / 8) * 8 + 1
        return min(maxFrames, max(minFrames, onGrid))
    }

    /// The prompt for one clip: what moves and how the camera moves (the shot's motion prompt),
    /// then what the picture shows (its surface prompt). LTX's own prompt guide asks for one
    /// paragraph that names the action, the camera and the scene the clip starts from.
    public static func clipPrompt(for shot: Shot) -> String {
        let motion = shot.motionPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let scene = shot.controlnet.surfacePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scene.isEmpty else { return motion }
        guard !motion.isEmpty else { return scene }
        let endsSentence = motion.last.map { ".!?".contains($0) } ?? false
        let text = motion + (endsSentence ? " " : ". ") + scene
        return text.count > 900 ? String(text.prefix(900)) : text
    }

    /// Seconds of the shot that the model's clip covers; the rest (if any) holds the last picture.
    public static func coveredSeconds(forDurationSec durationSec: Double, fps: Int) -> Double {
        min(durationSec, Double(frameCount(forDurationSec: durationSec, fps: fps)) / Double(max(1, fps)))
    }

    /// The job file that `ltx_video.py --job` reads (tested directly in `VideoWorkerTests`).
    /// `ffmpegPath` is the app's FFmpeg: the video program runs `ffmpeg` to read the picture
    /// and to write the clip, and an app started from the Finder does not have it on PATH.
    public func jobDictionary(
        shot: Shot,
        firstKeyframeURL: URL,
        clipURL: URL,
        resultURL: URL,
        options: VideoRenderOptions,
        ffmpegPath: String? = nil
    ) -> [String: Any] {
        var job: [String: Any] = [
            "model": spec.packRepoID,
            "text_encoder": spec.textEncoderRepoID,
            "hf_home": hfHome.path,
            "prompt": Self.clipPrompt(for: shot),
            "image": firstKeyframeURL.path,
            "output": clipURL.path,
            "result": resultURL.path,
            "width": width,
            "height": height,
            "frames": Self.frameCount(forDurationSec: shot.durationSec, fps: fps),
            "fps": fps,
            "seed": shot.controlnet.seed ?? 42,
            "audio": options.generateAudio,
            // Switched on by hand here; the helper also switches it on by itself when the model
            // would not fit under the memory limit.
            "low_ram": options.enableBlockStreamer,
            "memory_cap_gb": memoryCapGB
        ]
        let avoid = shot.controlnet.negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if options.enableNAG && !avoid.isEmpty {
            job["nag"] = true
            job["negative_prompt"] = avoid
        }
        if let ffmpegPath, !ffmpegPath.isEmpty {
            job["ffmpeg"] = ffmpegPath
        }
        return job
    }

    public func generateClip(shot: Shot, firstKeyframeURL: URL, lastKeyframeURL: URL?, depthSequenceDir: URL?, outputURL: URL, options: VideoRenderOptions) async throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: pythonURL.path) else {
            throw NSError(domain: "VideoWorker", code: 40, userInfo: [NSLocalizedDescriptionKey: "The video program is not installed (no Python at \(pythonURL.path)). Open Studio Hub, go to Apps and click Install Runtime."])
        }
        guard let helper = Self.locateHelperScript(appSupportRoot: appSupportRoot) else {
            throw NSError(domain: "VideoWorker", code: 41, userInfo: [NSLocalizedDescriptionKey: "The app's video helper (ltx_video.py) was not found. Re-copy the app from the DMG."])
        }

        let stamp = UUID().uuidString
        let jobFile = fm.temporaryDirectory.appendingPathComponent("ltx-job-\(stamp).json")
        let resultFile = fm.temporaryDirectory.appendingPathComponent("ltx-result-\(stamp).json")
        // The model's own clip: its frame count and size are the model's, not yet the shot's.
        let modelClip = outputURL.deletingLastPathComponent().appendingPathComponent("clip_model.mp4")
        try? fm.removeItem(at: modelClip)
        defer {
            try? fm.removeItem(at: jobFile)
            try? fm.removeItem(at: resultFile)
            try? fm.removeItem(at: modelClip)
        }
        let job = jobDictionary(
            shot: shot,
            firstKeyframeURL: firstKeyframeURL,
            clipURL: modelClip,
            resultURL: resultFile,
            options: options,
            ffmpegPath: FFmpegRunner.locate(appSupportRoot: appSupportRoot)?.path
        )
        try JSONSerialization.data(withJSONObject: job, options: [.sortedKeys]).write(to: jobFile)

        var env = ProcessInfo.processInfo.environment
        env["HF_HOME"] = hfHome.path
        let outcome = try ToolRunner.run(executable: pythonURL, arguments: [helper.path, "--job", jobFile.path], environment: env)
        let result = try? JSONDecoder().decode(LTXJobResult.self, from: Data(contentsOf: resultFile))
        guard result?.ok == true, PlainPicture.fileHasContent(modelClip) else {
            var reason = result?.error ?? ToolRunner.lastLines(outcome.stderrTail)
            if reason.isEmpty { reason = "the video helper stopped with exit code \(outcome.exitCode)" }
            throw NSError(domain: "VideoWorker", code: 42, userInfo: [NSLocalizedDescriptionKey: reason])
        }

        try? fm.removeItem(at: outputURL)
        guard FFmpegRunner.locate(appSupportRoot: appSupportRoot) != nil else {
            try fm.moveItem(at: modelClip, to: outputURL)
            return
        }
        try FFmpegRunner.fitClipToShot(
            inputURL: modelClip,
            width: width,
            height: height,
            fps: fps,
            durationSec: shot.durationSec,
            outputURL: outputURL,
            keepAudio: options.generateAudio,
            appSupportRoot: appSupportRoot
        )
    }

    /// Asks the helper whether the video program is in the environment and whether the model
    /// files are complete on disk. Loads no model and takes about a second.
    public func checkModels() -> LTXModelCheck {
        let notRun = LTXModelCheck(ran: false, ok: false, problems: [], versions: [:])
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: pythonURL.path),
              let helper = Self.locateHelperScript(appSupportRoot: appSupportRoot) else { return notRun }
        let askFile = fm.temporaryDirectory.appendingPathComponent("ltx-check-\(UUID().uuidString).json")
        defer { try? fm.removeItem(at: askFile) }
        let ask: [String: Any] = [
            "model": spec.packRepoID,
            "text_encoder": spec.textEncoderRepoID,
            "hf_home": hfHome.path
        ]
        guard let askData = try? JSONSerialization.data(withJSONObject: ask, options: [.sortedKeys]),
              (try? askData.write(to: askFile)) != nil else { return notRun }

        let proc = Process()
        proc.executableURL = pythonURL
        proc.arguments = [helper.path, "--check", askFile.path]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return notRun
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        // The helper answers in JSON with exit code 0 (all there) or 1 (something is missing).
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return notRun }
        var versions: [String: String] = [:]
        for (key, value) in (json["versions"] as? [String: Any]) ?? [:] {
            versions[key] = "\(value)"
        }
        return LTXModelCheck(
            ran: true,
            ok: (json["ok"] as? Bool) ?? false,
            problems: (json["problems"] as? [String]) ?? [],
            versions: versions
        )
    }

    /// The video helper script: next to the worker binary (inside the app), then in the app
    /// support folder, then in a source checkout.
    public static func locateHelperScript(appSupportRoot: URL) -> URL? {
        let fm = FileManager.default
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let candidates = [
            exeDir.appendingPathComponent("ltx_video.py"),
            appSupportRoot.appendingPathComponent("scripts/ltx_video.py"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("scripts/ltx_video.py")
        ]
        return candidates.first { fm.isReadableFile(atPath: $0.path) }
    }
}
