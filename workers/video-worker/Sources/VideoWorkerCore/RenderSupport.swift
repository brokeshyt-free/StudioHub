import Foundation
import ShakespeareCore
import StudioContract

/// Checks what is really installed before a render starts. The result feeds `RenderPlanner`,
/// which decides the route of every step.
public enum RenderProbe {
    public static func environment(
        request: RenderRequest,
        sculta: ScultaRunner?,
        appSupportRoot: URL,
        modelsDirectory: URL,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> RenderEnvironment {
        var env = RenderEnvironment()
        let fm = FileManager.default

        if let sculta {
            env.scultaPath = sculta.binaryURL.path
            env.scultaVersion = sculta.version()
        }
        if let ffmpeg = FFmpegRunner.locate(appSupportRoot: appSupportRoot) {
            env.ffmpegPath = ffmpeg.path
            env.ffmpegVersion = FFmpegRunner.version(appSupportRoot: appSupportRoot)
        }
        env.ffprobePath = FFmpegRunner.locateFFprobe(appSupportRoot: appSupportRoot)?.path
        env.graphicsDevice = MetalPassRenderer.deviceName()

        if request.textureMode == "local" {
            let mflux = MFluxTextureBackend(
                venvBin: appSupportRoot.appendingPathComponent("venvs/mflux/bin"),
                hfHome: modelsDirectory.appendingPathComponent("hf"),
                appSupportRoot: appSupportRoot,
                width: 16,
                height: 16,
                localModelID: request.textureLocalModel
            )
            env.mfluxHelper = MFluxTextureBackend.locateHelperScript(appSupportRoot: appSupportRoot)?.path
            if fm.isExecutableFile(atPath: mflux.pythonURL.path) {
                env.mfluxPython = mflux.pythonURL.path
                if env.mfluxHelper != nil {
                    let version = mflux.versions()["mflux"]
                    if version == "not installed" {
                        // The environment exists but mflux is not in it (its install failed).
                        env.mfluxPython = nil
                    } else {
                        env.mfluxVersion = version
                    }
                }
            }
            // The picture step never starts a large download in the middle of a render: the
            // weights must already be on disk (Models > Image / Style Painter > Download).
            let spec = MFluxTextureBackend.resolveModelSpec(localModelID: request.textureLocalModel)
            let onDisk = Set(ModelCacheInspector.scan(modelsDirectory: modelsDirectory).completedModels.map { $0.lowercased() })
            let allowDownload = processEnvironment["STUDIO_MFLUX_ALLOW_DOWNLOAD"] == "1"
            env.pictureModelDownloaded = allowDownload || onDisk.contains(spec.repoID.lowercased())
            env.outlineModelDownloaded = onDisk.contains("black-forest-labs/flux.1-dev")
                && onDisk.contains("instantx/flux.1-dev-controlnet-canny")
        }

        if request.wantsLocalVideoAI, let spec = StudioModelCatalog.localVideoSpec(for: request.videoLocalModel) {
            let video = LTXVideoBackend(
                spec: spec,
                venvBin: appSupportRoot.appendingPathComponent("venvs/video/bin"),
                hfHome: modelsDirectory.appendingPathComponent("hf"),
                appSupportRoot: appSupportRoot,
                width: 64,
                height: 64,
                fps: 24,
                memoryCapGB: request.memoryCapGB
            )
            env.videoHelper = LTXVideoBackend.locateHelperScript(appSupportRoot: appSupportRoot)?.path
            // Like the picture step, the video step never downloads in the middle of a render:
            // the model and its text encoder must already be on disk (Models > Video > Download).
            let onDisk = Set(ModelCacheInspector.scan(modelsDirectory: modelsDirectory).completedModels.map { $0.lowercased() })
            let missing = StudioModelCatalog.requiredRepoIDs(for: request.videoLocalModel).filter { !onDisk.contains($0.lowercased()) }
            env.videoModelDownloaded = missing.isEmpty
            if !missing.isEmpty {
                env.videoProblem = "the video model is not downloaded yet (missing: \(missing.joined(separator: ", ")))"
            }
            if fm.isExecutableFile(atPath: video.pythonURL.path) {
                if env.videoHelper == nil {
                    // The planner names the missing helper; the environment itself is there.
                    env.videoPython = video.pythonURL.path
                } else {
                    // One quick question to the helper: is the program in the environment, and
                    // is every file the program reads really there?
                    let check = video.checkModels()
                    if let version = check.programVersion {
                        env.videoPython = video.pythonURL.path
                        env.videoProgramVersion = version
                    }
                    if check.ran {
                        env.videoModelDownloaded = check.ok
                        env.videoProblem = check.ok ? nil : check.problems.joined(separator: "; ")
                    }
                }
            }
        }

        if request.textureMode == "cloud" || request.videoMode == "cloud" {
            env.cloudKeyPresent = (StudioKeychain.resolveSecret("FAL_KEY")?.isEmpty == false)
        }
        return env
    }
}

/// The picture used for a shot when no painted keyframe is available.
public enum PlainPicture {
    public static let scultaRender = "sculta-render"
    public static let depthImage = "depth-image"
    public static let placeholder = "placeholder"

    /// Makes the plain picture at `outputURL` and returns which source it came from. Tries, in
    /// order: sculta's own shaded render of the scene, the depth image the graphics chip drew,
    /// and a neutral grey placeholder (which always works).
    public static func make(
        sculta: ScultaRunner?,
        scultaCode: String?,
        depthURL: URL?,
        depthIsReal: Bool,
        width: Int,
        height: Int,
        shotDir: URL,
        outputURL: URL
    ) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: shotDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: outputURL)

        if let sculta, let code = scultaCode, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let renderURL = shotDir.appendingPathComponent("plain_render.png")
            try? fm.removeItem(at: renderURL)
            // sculta renders a square picture; ask for one large enough to fill the frame.
            let size = max(1024, 2 * max(width, height))
            _ = try? sculta.eval(code: code, previewPNG: renderURL, previewSize: size, strict: false, critique: false)
            if fileHasContent(renderURL) {
                // Crop it to the frame so every later step sees a picture of the right shape.
                if FFmpegRunner.locate() != nil,
                   (try? FFmpegRunner.fitImage(inputURL: renderURL, width: width, height: height, outputURL: outputURL)) != nil,
                   fileHasContent(outputURL) {
                    return scultaRender
                }
                try? fm.removeItem(at: outputURL)
                if (try? fm.copyItem(at: renderURL, to: outputURL)) != nil {
                    return scultaRender
                }
            }
        }

        if depthIsReal, let depthURL, fileHasContent(depthURL) {
            try? fm.removeItem(at: outputURL)
            if (try? fm.copyItem(at: depthURL, to: outputURL)) != nil {
                return depthImage
            }
        }

        try? fm.removeItem(at: outputURL)
        try MetalPassRenderer.writePlaceholderPNG(width: width, height: height, rgb: (170, 174, 180), to: outputURL)
        return placeholder
    }

    /// Plain-words name of a source, for log lines.
    public static func describe(_ source: String) -> String {
        switch source {
        case scultaRender: return "the plain 3D render of the scene"
        case depthImage: return "the grey depth image of the scene"
        default: return "a plain grey placeholder"
        }
    }

    /// True when the file exists and is not empty.
    public static func fileHasContent(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else { return false }
        return size > 0
    }
}

public enum CameraSafety {
    /// True when the renderer can use this camera: three finite numbers each for eye, target and
    /// up, and an eye that is not on the target.
    public static func isUsable(_ cam: CameraSpec) -> Bool {
        func ok(_ v: [Double]) -> Bool { v.count == 3 && !v.contains(where: { !$0.isFinite }) }
        guard ok(cam.eyeM), ok(cam.targetM), cam.eyeM != cam.targetM else { return false }
        if let up = cam.up, !ok(up) { return false }
        if let end = cam.endEyeM, !ok(end) { return false }
        if let end = cam.endTargetM, !ok(end) { return false }
        return cam.lensMM.isFinite && cam.lensMM > 0
    }
}
