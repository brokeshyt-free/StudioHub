import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import StudioContract

public enum FalError: Error, LocalizedError, Sendable {
    case missingAPIKey
    case invalidURL(String)
    case httpError(status: Int, body: String)
    case jobFailed(String)
    case timedOut
    case missingOutputURL(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Missing FAL_KEY. Save it in Studio Hub → Keys or export FAL_KEY."
        case .invalidURL(let s):
            return "Invalid fal.ai URL: \(s)"
        case .httpError(let code, let body):
            return "fal.ai HTTP \(code): \(body.prefix(400))"
        case .jobFailed(let msg):
            return "fal.ai job failed: \(msg)"
        case .timedOut:
            return "fal.ai job timed out after 10 minutes."
        case .missingOutputURL(let msg):
            return "fal.ai response missing media URL: \(msg.prefix(300))"
        }
    }
}

public enum FalClient {
    public static func resolveKey() throws -> String {
        guard let key = StudioKeychain.resolveSecret("FAL_KEY"), !key.isEmpty else {
            throw FalError.missingAPIKey
        }
        return key
    }

    public static func dataURI(for fileURL: URL, mimeType: String) throws -> String {
        let data = try Data(contentsOf: fileURL)
        if data.count > 10 * 1024 * 1024 {
            let mb = Double(data.count) / (1024 * 1024)
            print("    [fal] uploading \(fileURL.lastPathComponent) (\(String(format: "%.1f", mb)) MB)...")
            fflush(stdout)
        }
        return "data:\(mimeType);base64,\(data.base64EncodedString())"
    }

    /// Submits a job to the fal.ai Queue API (with retries on 429/5xx/transient errors),
    /// polls status until COMPLETED (tolerating transient network blips), and returns the decoded JSON payload.
    public static func submitAndWait(endpoint: String, payload: [String: Any], label: String) async throws -> [String: Any] {
        let key = try resolveKey()
        let cleanEndpoint = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let submitStr = "https://queue.fal.run/\(cleanEndpoint)"
        guard let submitURL = URL(string: submitStr) else {
            throw FalError.invalidURL(submitStr)
        }

        var req = URLRequest(url: submitURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue("Key \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        print("    [fal] submitting \(label) -> \(cleanEndpoint)")
        fflush(stdout)

        var submitData = Data()
        var submitCode = 0
        var lastSubmitErr: Error?
        for attempt in 0...2 {
            do {
                let (d, resp) = try await URLSession.shared.data(for: req)
                submitData = d
                submitCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200...299).contains(submitCode) { break }
                if (submitCode == 429 || (500...599).contains(submitCode)) && attempt < 2 {
                    try? await Task.sleep(nanoseconds: UInt64(1 << attempt) * 2_000_000_000)
                    continue
                }
                throw FalError.httpError(status: submitCode, body: String(data: d, encoding: .utf8) ?? "")
            } catch {
                lastSubmitErr = error
                if case FalError.httpError(let c, _) = error, c != 429 && !(500...599).contains(c) {
                    throw error
                }
                if attempt == 2 { throw error }
                try? await Task.sleep(nanoseconds: UInt64(1 << attempt) * 2_000_000_000)
            }
        }
        guard (200...299).contains(submitCode) else {
            throw lastSubmitErr ?? FalError.httpError(status: submitCode, body: String(data: submitData, encoding: .utf8) ?? "")
        }

        guard let submitJSON = try JSONSerialization.jsonObject(with: submitData) as? [String: Any] else {
            throw FalError.jobFailed("Non-JSON submit response")
        }

        // If the endpoint responded synchronously with media directly, return immediately.
        if submitJSON["images"] != nil || submitJSON["video"] != nil || submitJSON["image"] != nil {
            return submitJSON
        }

        guard let statusURLStr = submitJSON["status_url"] as? String,
              let responseURLStr = submitJSON["response_url"] as? String,
              let statusURL = URL(string: statusURLStr),
              let responseURL = URL(string: responseURLStr) else {
            throw FalError.jobFailed("Missing status_url/response_url in queue response")
        }

        let deadline = Date().addingTimeInterval(600)
        var lastStatus = ""
        var consecutivePollErrors = 0
        while Date() < deadline {
            var sReq = URLRequest(url: statusURL)
            sReq.httpMethod = "GET"
            sReq.timeoutInterval = 60
            sReq.setValue("Key \(key)", forHTTPHeaderField: "Authorization")

            do {
                let (sData, sResp) = try await URLSession.shared.data(for: sReq)
                consecutivePollErrors = 0
                let sCode = (sResp as? HTTPURLResponse)?.statusCode ?? 0
                if (200...299).contains(sCode),
                   let sJSON = try? JSONSerialization.jsonObject(with: sData) as? [String: Any],
                   let status = sJSON["status"] as? String {
                    if status != lastStatus {
                        lastStatus = status
                        print("    [fal] \(label): \(status)")
                        fflush(stdout)
                    }
                    if status == "COMPLETED" {
                        break
                    }
                    if status == "FAILED" || status == "CANCELLED" {
                        let errMsg = (sJSON["error"] as? String) ?? String(data: sData, encoding: .utf8) ?? status
                        throw FalError.jobFailed(errMsg)
                    }
                }
            } catch {
                if case FalError.jobFailed = error { throw error }
                consecutivePollErrors += 1
                fputs("    [fal] poll warning (\(consecutivePollErrors)/5): \(error.localizedDescription)\n", stderr)
                if consecutivePollErrors >= 5 { throw error }
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }

        guard lastStatus == "COMPLETED" else {
            throw FalError.timedOut
        }

        var rReq = URLRequest(url: responseURL)
        rReq.httpMethod = "GET"
        rReq.timeoutInterval = 120
        rReq.setValue("Key \(key)", forHTTPHeaderField: "Authorization")
        let (rData, rResp) = try await URLSession.shared.data(for: rReq)
        let rCode = (rResp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(rCode) else {
            throw FalError.httpError(status: rCode, body: String(data: rData, encoding: .utf8) ?? "")
        }
        guard let resultJSON = try JSONSerialization.jsonObject(with: rData) as? [String: Any] else {
            throw FalError.jobFailed("Non-JSON result response")
        }
        return resultJSON
    }

    public static func downloadFile(from urlString: String, to destination: URL) async throws {
        guard let url = URL(string: urlString) else {
            throw FalError.invalidURL(urlString)
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 300
        var lastErr: Error?
        for attempt in 0...1 {
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard (200...299).contains(code) else {
                    throw FalError.httpError(status: code, body: "Failed to download media from \(urlString)")
                }
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: destination, options: .atomic)
                return
            } catch {
                lastErr = error
                if attempt == 1 { throw error }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        if let lastErr { throw lastErr }
    }
}

/// Cloud ControlNet keyframe backend via fal.ai (default: `fal-ai/flux-control-lora-depth`).
public struct FalTextureBackend: TextureBackend {
    public let endpoint: String
    public let width: Int
    public let height: Int

    public var identifier: String { "fal:\(endpoint)" }

    public init(endpoint: String, width: Int, height: Int) {
        self.endpoint = endpoint
        self.width = width
        self.height = height
    }

    /// Pure endpoint & JSON payload builder (tested directly in `VideoWorkerTests`).
    public func buildTexturePayload(
        shot: Shot,
        controlURI: String,
        options: TextureRenderOptions
    ) -> (endpoint: String, isCanny: Bool, payload: [String: Any]) {
        let wantsLineart = (options.preferredPass == .lineart)
        let effectiveEndpoint: String
        if wantsLineart && endpoint.lowercased() == "fal-ai/flux-control-lora-depth" {
            effectiveEndpoint = "fal-ai/flux-control-lora-canny"
        } else {
            effectiveEndpoint = endpoint
        }
        let isCanny = effectiveEndpoint.lowercased().contains("canny") || wantsLineart
        let strength = isCanny ? shot.controlnet.weights.lineart : shot.controlnet.weights.depth

        var payload: [String: Any]
        if effectiveEndpoint.lowercased().contains("z-image") {
            payload = [
                "prompt": shot.controlnet.surfacePrompt,
                "image_url": controlURI,
                "control_method": isCanny ? "canny" : "depth",
                "control_scale": max(0.0, min(2.0, strength)),
                "image_size": ["width": width, "height": height],
                "num_inference_steps": 8,
                "num_images": 1,
                "output_format": "png"
            ]
        } else {
            payload = [
                "prompt": shot.controlnet.surfacePrompt,
                "control_lora_image_url": controlURI,
                "control_lora_strength": max(0.0, min(2.0, strength)),
                "image_size": ["width": width, "height": height],
                "num_inference_steps": 28,
                "guidance_scale": 3.5,
                "num_images": 1,
                "output_format": "png"
            ]
        }
        if let seed = shot.controlnet.seed {
            payload["seed"] = seed
        }
        if let lora = options.textureLoRA, !lora.isEmpty {
            payload["loras"] = [["path": lora, "scale": options.textureLoRAScale]]
        }
        return (effectiveEndpoint, isCanny, payload)
    }

    public func textureKeyframe(
        shot: Shot,
        depthURL: URL,
        lineartURL: URL?,
        outputURL: URL,
        options: TextureRenderOptions
    ) async throws {
        let wantsLineart = (options.preferredPass == .lineart)
        let isCannyPreview = endpoint.lowercased().contains("canny") || wantsLineart
        let controlFile = (isCannyPreview && lineartURL != nil) ? lineartURL! : depthURL
        let controlURI = try FalClient.dataURI(for: controlFile, mimeType: "image/png")
        let built = buildTexturePayload(shot: shot, controlURI: controlURI, options: options)

        let result = try await FalClient.submitAndWait(endpoint: built.endpoint, payload: built.payload, label: "\(shot.shotID) texture")
        if let images = result["images"] as? [[String: Any]], let urlStr = images.first?["url"] as? String {
            try await FalClient.downloadFile(from: urlStr, to: outputURL)
            return
        }
        if let image = result["image"] as? [String: Any], let urlStr = image["url"] as? String {
            try await FalClient.downloadFile(from: urlStr, to: outputURL)
            return
        }
        throw FalError.missingOutputURL("\(result.keys)")
    }
}

/// Cloud video motion backend via fal.ai supporting LTX-2.3, LTX-2.5, LTX-2.3 Render-to-Real,
/// and Wan 2.2 VACE A14B Depth. Automatically conforms downloaded clips to (width, height, fps, duration)
/// when `ffmpeg` is available so cloud clips concatenate cleanly with local `still_parallax` shots.
public struct FalVideoBackend: VideoBackend {
    public let endpoint: String
    public let width: Int
    public let height: Int
    public let fps: Int

    public var identifier: String { "fal:\(endpoint)" }

    public init(endpoint: String, width: Int, height: Int, fps: Int) {
        self.endpoint = endpoint
        self.width = width
        self.height = height
        self.fps = fps
    }

    /// Pure endpoint & JSON payload builder (tested directly in `VideoWorkerTests`).
    public func buildVideoPayload(
        shot: Shot,
        firstURI: String,
        lastURI: String?,
        depthVideoURI: String?,
        options: VideoRenderOptions
    ) -> (endpoint: String, payload: [String: Any]) {
        let lower = endpoint.lowercased()
        let isRenderToReal = lower.contains("render-to-real")
        let isWanDepth = lower.contains("vace") && lower.contains("depth")
        let effectiveEndpoint: String
        if shot.motionMode == .depthVideo && depthVideoURI != nil && !isRenderToReal && !isWanDepth {
            effectiveEndpoint = "fal-ai/wan-22-vace-fun-a14b/depth"
        } else {
            effectiveEndpoint = endpoint
        }

        let effLower = effectiveEndpoint.lowercased()
        var payload: [String: Any]
        if effLower.contains("render-to-real"), let depthURI = depthVideoURI {
            let prompt = shot.motionPrompt.uppercased().hasPrefix("3DREAL")
                ? shot.motionPrompt
                : "3DREAL \(shot.motionPrompt)"
            payload = [
                "prompt": prompt,
                "video_url": depthURI,
                "image_url": firstURI,
                "num_frames": shot.frameCount,
                "fps": fps,
                "intensity": "strong-v2",
                "enable_detail_refine": false,
                "generate_audio": options.generateAudio
            ]
        } else if effLower.contains("vace") && effLower.contains("depth"), let depthURI = depthVideoURI {
            payload = [
                "prompt": shot.motionPrompt,
                "video_url": depthURI,
                "first_frame_url": firstURI,
                "preprocess": false,
                "num_frames": shot.frameCount,
                "frames_per_second": fps,
                "match_input_num_frames": true,
                "match_input_frames_per_second": true
            ]
            if let lastURI { payload["last_frame_url"] = lastURI }
            if !shot.controlnet.negativePrompt.isEmpty {
                payload["negative_prompt"] = shot.controlnet.negativePrompt
            }
        } else if effLower.contains("kling-video") {
            let klingDur = shot.durationSec <= 6.0 ? "5" : "10"
            payload = [
                "prompt": shot.motionPrompt,
                "image_url": firstURI,
                "duration": klingDur,
                "generate_audio": options.generateAudio
            ]
            if let lastURI { payload["end_image_url"] = lastURI }
            if !shot.controlnet.negativePrompt.isEmpty {
                payload["negative_prompt"] = shot.controlnet.negativePrompt
            }
        } else {
            // LTX-2.3 / LTX-2.5 I2V (and compatible endpoints): even duration >= 6s.
            let isPro = effLower.contains("/pro")
            let isLTX23 = effLower.contains("ltx-2.3")
            let maxDur = isPro ? 10 : 20
            let rawSec = max(6, min(maxDur, Int(ceil(shot.durationSec / 2.0) * 2.0)))
            let resolvedFPS = (isLTX23 && rawSec > 10) ? 25 : ((fps == 24 || fps == 25 || fps == 48 || fps == 50) ? fps : 24)
            let resolvedRes = isLTX23 ? "1080p" : "720p"

            payload = [
                "prompt": shot.motionPrompt,
                "image_url": firstURI,
                "duration": rawSec,
                "resolution": resolvedRes,
                "aspect_ratio": "auto",
                "fps": resolvedFPS,
                "generate_audio": options.generateAudio
            ]
            if let lastURI { payload["end_image_url"] = lastURI }
        }
        return (effectiveEndpoint, payload)
    }

    public func generateClip(
        shot: Shot,
        firstKeyframeURL: URL,
        lastKeyframeURL: URL?,
        depthSequenceDir: URL?,
        outputURL: URL,
        options: VideoRenderOptions
    ) async throws {
        let firstURI = try FalClient.dataURI(for: firstKeyframeURL, mimeType: "image/png")
        let lastURI = try lastKeyframeURL.map { try FalClient.dataURI(for: $0, mimeType: "image/png") }
        var depthURI: String?
        if let seqDir = depthSequenceDir {
            let lower = endpoint.lowercased()
            let needsDepthVideo = (shot.motionMode == .depthVideo) || lower.contains("render-to-real") || (lower.contains("vace") && lower.contains("depth"))
            if needsDepthVideo {
                let depthMP4 = outputURL.deletingLastPathComponent().appendingPathComponent("depth_seq.mp4")
                try FFmpegRunner.packImageSequence(dir: seqDir, fps: fps, outputURL: depthMP4)
                depthURI = try FalClient.dataURI(for: depthMP4, mimeType: "video/mp4")
            }
        }

        let (effectiveEndpoint, payload) = buildVideoPayload(
            shot: shot,
            firstURI: firstURI,
            lastURI: lastURI,
            depthVideoURI: depthURI,
            options: options
        )

        let result = try await FalClient.submitAndWait(endpoint: effectiveEndpoint, payload: payload, label: "\(shot.shotID) video")
        guard let videoObj = result["video"] as? [String: Any],
              let videoURLStr = videoObj["url"] as? String else {
            throw FalError.missingOutputURL("\(result.keys)")
        }

        let downloaded = outputURL.deletingLastPathComponent().appendingPathComponent("clip_cloud_raw.mp4")
        try await FalClient.downloadFile(from: videoURLStr, to: downloaded)

        // Conform resolution, fps, and duration so mixed local/cloud clips concat seamlessly.
        if FFmpegRunner.locate() != nil {
            try FFmpegRunner.conformClip(
                inputURL: downloaded,
                width: width,
                height: height,
                fps: fps,
                durationSec: shot.durationSec,
                outputURL: outputURL,
                keepAudio: options.generateAudio
            )
            try? FileManager.default.removeItem(at: downloaded)
        } else {
            try? FileManager.default.removeItem(at: outputURL)
            try FileManager.default.moveItem(at: downloaded, to: outputURL)
        }
    }
}
