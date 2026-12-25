import Foundation
import StudioContract
import VideoWorkerCore
import XCTest
import simd

final class VideoWorkerTests: XCTestCase {
    private func makeSampleShot(
        id: String = "sc01_sh01",
        narration: String = "Twelve degrees of gravel stops the truck.",
        durationSec: Double = 2.0,
        frameCount: Int = 49,
        motionMode: MotionMode = .keyframeI2V
    ) -> Shot {
        Shot(
            shotID: id,
            beatID: "b01",
            narration: narration,
            durationSec: durationSec,
            frameCount: frameCount,
            motionMode: motionMode,
            blockout: Blockout(
                scultaCode: "b = box(2, 2, 1) | align_z0(0)",
                camera: CameraSpec(lensMM: 35, eyeM: [4, -4, 2], targetM: [0, 0, 0.5]),
                renderPasses: [.depth, .lineart]
            ),
            controlnet: ControlNetSpec(
                surfacePrompt: "weathered steel cube on gravel",
                negativePrompt: "cartoon, watermark"
            ),
            motionPrompt: "slow steady push in across the gravel bed"
        )
    }

    func testElevenLabsRequestBuilderAndV3StabilitySnapping() {
        XCTAssertEqual(ElevenLabsClient.fileExtension(for: "mp3_44100_128"), "mp3")
        XCTAssertEqual(ElevenLabsClient.fileExtension(for: "pcm_24000"), "pcm")
        XCTAssertEqual(ElevenLabsClient.fileExtension(for: "ulaw_8000"), "wav")
        XCTAssertEqual(ElevenLabsClient.fileExtension(for: "opus_48000_64"), "opus")

        let stdSettings = AudioSettings(
            provider: .elevenlabs,
            voiceID: "JBFqnCBsd6RMkjVDRZzb",
            modelID: "eleven_multilingual_v2",
            stability: 0.62,
            similarityBoost: 0.8,
            style: 0.15,
            speed: 1.1,
            useSpeakerBoost: true
        )
        let longPrev = String(repeating: "a", count: 700)
        let longNext = String(repeating: "b", count: 700)
        let body = ElevenLabsClient.buildRequestBody(
            text: "Hello world.",
            settings: stdSettings,
            previousText: longPrev,
            nextText: longNext
        )
        XCTAssertEqual(body["model_id"] as? String, "eleven_multilingual_v2")
        XCTAssertEqual((body["previous_text"] as? String)?.count, 500)
        XCTAssertEqual((body["next_text"] as? String)?.count, 500)
        let vs = body["voice_settings"] as? [String: Any]
        XCTAssertEqual(vs?["stability"] as? Double ?? -1, 0.62, accuracy: 0.001)
        XCTAssertEqual(vs?["speed"] as? Double ?? -1, 1.1, accuracy: 0.001)

        // Eleven v3 snaps stability cleanly to discrete tiers 0.0 / 0.5 / 1.0.
        let v3Low = AudioSettings(provider: .elevenlabs, modelID: "eleven_v3", stability: 0.1)
        let v3Mid = AudioSettings(provider: .elevenlabs, modelID: "eleven_v3", stability: 0.62)
        let v3High = AudioSettings(provider: .elevenlabs, modelID: "eleven_v3", stability: 0.9)
        XCTAssertEqual((ElevenLabsClient.buildRequestBody(text: "x", settings: v3Low)["voice_settings"] as? [String: Any])?["stability"] as? Double, 0.0)
        XCTAssertEqual((ElevenLabsClient.buildRequestBody(text: "x", settings: v3Mid)["voice_settings"] as? [String: Any])?["stability"] as? Double, 0.5)
        XCTAssertEqual((ElevenLabsClient.buildRequestBody(text: "x", settings: v3High)["voice_settings"] as? [String: Any])?["stability"] as? Double, 1.0)
    }

    func testNoDuplicateVideoAudioPayloadsAndLocalArgs() throws {
        let shot = makeSampleShot(durationSec: 4.0, frameCount: 97, motionMode: .keyframeI2V)
        let defaultOpts = VideoRenderOptions()
        XCTAssertFalse(defaultOpts.generateAudio)

        let falFast = FalVideoBackend(endpoint: "fal-ai/ltx-2.3/image-to-video/fast", width: 704, height: 512, fps: 24)
        let (ep1, pay1) = falFast.buildVideoPayload(shot: shot, firstURI: "data:image/png;base64,AA", lastURI: nil, depthVideoURI: nil, options: defaultOpts)
        XCTAssertEqual(ep1, "fal-ai/ltx-2.3/image-to-video/fast")
        XCTAssertEqual(pay1["generate_audio"] as? Bool, false, "Cloud LTX must default to generate_audio: false")

        var audioOnOpts = defaultOpts
        audioOnOpts.generateAudio = true
        let (_, payOn) = falFast.buildVideoPayload(shot: shot, firstURI: "data:image/png;base64,AA", lastURI: nil, depthVideoURI: nil, options: audioOnOpts)
        XCTAssertEqual(payOn["generate_audio"] as? Bool, true)

        // depth_video shot auto-routes to Wan 2.2 VACE A14B Depth when I2V endpoint is selected.
        let depthShot = makeSampleShot(durationSec: 3.0, frameCount: 73, motionMode: .depthVideo)
        let (epDepth, _) = falFast.buildVideoPayload(shot: depthShot, firstURI: "data:image/png;base64,AA", lastURI: nil, depthVideoURI: "data:video/mp4;base64,BB", options: defaultOpts)
        XCTAssertEqual(epDepth, "fal-ai/wan-22-vace-fun-a14b/depth")

        // Render-to-Real prefixes 3DREAL and respects generate_audio: false.
        let falR2R = FalVideoBackend(endpoint: "fal-ai/ltx-2.3-quality/render-to-real", width: 704, height: 512, fps: 24)
        let (_, payR2R) = falR2R.buildVideoPayload(shot: depthShot, firstURI: "data:image/png;base64,AA", lastURI: nil, depthVideoURI: "data:video/mp4;base64,BB", options: defaultOpts)
        XCTAssertTrue((payR2R["prompt"] as? String)?.hasPrefix("3DREAL ") == true)
        XCTAssertEqual(payR2R["generate_audio"] as? Bool, false)

        // The local video model gets no sound unless it is asked for (the job file's "audio").
        let tmp = FileManager.default.temporaryDirectory
        let spec = try XCTUnwrap(StudioModelCatalog.localVideoSpec(for: "ltx2.3"))
        let local = LTXVideoBackend(
            spec: spec,
            venvBin: tmp.appendingPathComponent("venvs/video/bin"),
            hfHome: tmp.appendingPathComponent("models/hf"),
            appSupportRoot: tmp,
            width: 704,
            height: 512,
            fps: 24,
            memoryCapGB: 30
        )
        let silentJob = local.jobDictionary(
            shot: shot,
            firstKeyframeURL: tmp.appendingPathComponent("k.png"),
            clipURL: tmp.appendingPathComponent("clip_model.mp4"),
            resultURL: tmp.appendingPathComponent("result.json"),
            options: defaultOpts
        )
        XCTAssertEqual(silentJob["audio"] as? Bool, false)
        let soundJob = local.jobDictionary(
            shot: shot,
            firstKeyframeURL: tmp.appendingPathComponent("k.png"),
            clipURL: tmp.appendingPathComponent("clip_model.mp4"),
            resultURL: tmp.appendingPathComponent("result.json"),
            options: audioOnOpts
        )
        XCTAssertEqual(soundJob["audio"] as? Bool, true)
    }

    func testLocalVideoJobFileNamesTheModelThePictureAndTheLength() throws {
        let tmp = URL(fileURLWithPath: "/tmp/studio-support")
        let spec = try XCTUnwrap(StudioModelCatalog.localVideoSpec(for: "ltx2.3-q4"))
        XCTAssertEqual(spec.packRepoID, "dgrauet/ltx-2.3-mlx-q4")
        XCTAssertEqual(spec.textEncoderRepoID, "mlx-community/gemma-3-12b-it-4bit")
        let backend = LTXVideoBackend(
            spec: spec,
            venvBin: tmp.appendingPathComponent("venvs/video/bin"),
            hfHome: tmp.appendingPathComponent("models/hf"),
            appSupportRoot: tmp,
            width: 704,
            height: 512,
            fps: 24,
            memoryCapGB: 30
        )
        XCTAssertEqual(backend.identifier, "ltx-2-mlx")
        XCTAssertEqual(backend.pythonURL.path, "/tmp/studio-support/venvs/video/bin/python")

        // A still-picture shot is animated too: the job only needs its picture and its length.
        var shot = makeSampleShot(durationSec: 2.5, frameCount: 49, motionMode: .stillParallax)
        shot.controlnet.seed = 7
        let plain = backend.jobDictionary(
            shot: shot,
            firstKeyframeURL: URL(fileURLWithPath: "/p/renders/sc01_sh01/keyframe_0001.png"),
            clipURL: URL(fileURLWithPath: "/p/renders/sc01_sh01/clip_model.mp4"),
            resultURL: URL(fileURLWithPath: "/tmp/result.json"),
            options: VideoRenderOptions(enableNAG: false, enableBlockStreamer: false, generateAudio: false)
        )
        XCTAssertEqual(plain["model"] as? String, "dgrauet/ltx-2.3-mlx-q4")
        XCTAssertEqual(plain["text_encoder"] as? String, "mlx-community/gemma-3-12b-it-4bit")
        XCTAssertEqual(plain["hf_home"] as? String, "/tmp/studio-support/models/hf")
        XCTAssertEqual(plain["prompt"] as? String, "slow steady push in across the gravel bed. weathered steel cube on gravel", "what moves, then what the picture shows")
        XCTAssertEqual(plain["image"] as? String, "/p/renders/sc01_sh01/keyframe_0001.png")
        XCTAssertEqual(plain["output"] as? String, "/p/renders/sc01_sh01/clip_model.mp4")
        XCTAssertEqual(plain["result"] as? String, "/tmp/result.json")
        XCTAssertEqual(plain["width"] as? Int, 704)
        XCTAssertEqual(plain["height"] as? Int, 512)
        XCTAssertEqual(plain["fps"] as? Int, 24)
        XCTAssertEqual(plain["frames"] as? Int, 65, "2.5 s at 24 fps is 60 frames; the next size LTX makes is 65")
        XCTAssertEqual(plain["seed"] as? Int, 7)
        XCTAssertEqual(plain["audio"] as? Bool, false)
        XCTAssertEqual(plain["low_ram"] as? Bool, false)
        XCTAssertEqual(plain["memory_cap_gb"] as? Double, 30)
        XCTAssertNil(plain["nag"], "the experimental avoid prompt is off unless switched on")
        XCTAssertNil(plain["negative_prompt"])
        XCTAssertNil(plain["ffmpeg"])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(plain))

        // The switches: the avoid prompt (only with something to avoid) and reading from disk.
        let switched = backend.jobDictionary(
            shot: shot,
            firstKeyframeURL: URL(fileURLWithPath: "/p/k.png"),
            clipURL: URL(fileURLWithPath: "/p/c.mp4"),
            resultURL: URL(fileURLWithPath: "/tmp/r.json"),
            options: VideoRenderOptions(enableNAG: true, enableBlockStreamer: true, generateAudio: true)
        )
        XCTAssertEqual(switched["nag"] as? Bool, true)
        XCTAssertNil(switched["ffmpeg"])
        // The app's FFmpeg is named in the job, so the video program finds it.
        let withTool = backend.jobDictionary(
            shot: shot,
            firstKeyframeURL: URL(fileURLWithPath: "/p/k.png"),
            clipURL: URL(fileURLWithPath: "/p/c.mp4"),
            resultURL: URL(fileURLWithPath: "/tmp/r.json"),
            options: VideoRenderOptions(),
            ffmpegPath: "/Users/me/Library/Application Support/StudioPipeline/bin/ffmpeg"
        )
        XCTAssertEqual(withTool["ffmpeg"] as? String, "/Users/me/Library/Application Support/StudioPipeline/bin/ffmpeg")
        XCTAssertEqual(switched["negative_prompt"] as? String, "cartoon, watermark")
        XCTAssertEqual(switched["low_ram"] as? Bool, true)
        XCTAssertEqual(switched["audio"] as? Bool, true)
        var nothingToAvoid = shot
        nothingToAvoid.controlnet.negativePrompt = "  "
        nothingToAvoid.controlnet.seed = nil
        let noAvoid = backend.jobDictionary(
            shot: nothingToAvoid,
            firstKeyframeURL: URL(fileURLWithPath: "/p/k.png"),
            clipURL: URL(fileURLWithPath: "/p/c.mp4"),
            resultURL: URL(fileURLWithPath: "/tmp/r.json"),
            options: VideoRenderOptions(enableNAG: true)
        )
        XCTAssertNil(noAvoid["nag"])
        XCTAssertEqual(noAvoid["seed"] as? Int, 42)

        // The prompt: the motion alone when there is no scene text, and no doubled full stop.
        var motionOnly = shot
        motionOnly.controlnet.surfacePrompt = "  "
        XCTAssertEqual(LTXVideoBackend.clipPrompt(for: motionOnly), "slow steady push in across the gravel bed")
        var sentence = shot
        sentence.motionPrompt = "The truck sinks into the gravel."
        XCTAssertEqual(LTXVideoBackend.clipPrompt(for: sentence), "The truck sinks into the gravel. weathered steel cube on gravel")
        var sceneOnly = shot
        sceneOnly.motionPrompt = ""
        XCTAssertEqual(LTXVideoBackend.clipPrompt(for: sceneOnly), "weathered steel cube on gravel")
        var long = shot
        long.controlnet.surfacePrompt = String(repeating: "gravel ", count: 400)
        XCTAssertEqual(LTXVideoBackend.clipPrompt(for: long).count, 900)

        // Frames: the shortest clip LTX makes (8n+1) that covers the shot, at most 121.
        XCTAssertEqual(LTXVideoBackend.frameCount(forDurationSec: 2.0, fps: 24), 49)
        XCTAssertEqual(LTXVideoBackend.frameCount(forDurationSec: 2.04, fps: 24), 49)
        XCTAssertEqual(LTXVideoBackend.frameCount(forDurationSec: 2.1, fps: 24), 57)
        XCTAssertEqual(LTXVideoBackend.frameCount(forDurationSec: 3.0, fps: 24), 73)
        XCTAssertEqual(LTXVideoBackend.frameCount(forDurationSec: 5.0, fps: 24), 121)
        XCTAssertEqual(LTXVideoBackend.frameCount(forDurationSec: 9.0, fps: 24), 121)
        XCTAssertEqual(LTXVideoBackend.frameCount(forDurationSec: 0.1, fps: 24), 9)
        XCTAssertEqual(LTXVideoBackend.frameCount(forDurationSec: .nan, fps: 24), 9)
        XCTAssertEqual(LTXVideoBackend.frameCount(forDurationSec: 4.0, fps: 30), 121)
        XCTAssertEqual(LTXVideoBackend.coveredSeconds(forDurationSec: 2.5, fps: 24), 2.5, accuracy: 0.001)
        XCTAssertEqual(LTXVideoBackend.coveredSeconds(forDurationSec: 9.0, fps: 24), 121.0 / 24.0, accuracy: 0.001)

        // What the helper reports back.
        let made = try JSONDecoder().decode(LTXJobResult.self, from: Data(#"{"ok":true,"error":null,"seconds":93.4,"low_ram":true,"peak_memory_gb":22.5,"command":["python"]}"#.utf8))
        XCTAssertEqual(made, LTXJobResult(ok: true, error: nil, seconds: 93.4, lowRAM: true, peakMemoryGB: 22.5))
        let failed = try JSONDecoder().decode(LTXJobResult.self, from: Data(#"{"ok":false,"error":"ltx-2-mlx stopped with exit code 1: out of memory","seconds":12.0,"low_ram":false,"command":null}"#.utf8))
        XCTAssertFalse(failed.ok)
        XCTAssertEqual(failed.error, "ltx-2-mlx stopped with exit code 1: out of memory")

        let check = LTXModelCheck(ran: true, ok: true, problems: [], versions: ["ltx-pipelines-mlx": "0.19.0", "mlx": "0.32.5"])
        XCTAssertEqual(check.programVersion, "0.19.0")
        XCTAssertNil(LTXModelCheck(ran: true, ok: false, problems: [], versions: ["ltx-pipelines-mlx": "not installed"]).programVersion)

        // Without the video environment nothing can be asked, and making a clip says why.
        let empty = LTXVideoBackend(
            spec: spec,
            venvBin: URL(fileURLWithPath: "/nonexistent/venvs/video/bin"),
            hfHome: tmp,
            appSupportRoot: URL(fileURLWithPath: "/nonexistent"),
            width: 704,
            height: 512,
            fps: 24
        )
        XCTAssertFalse(empty.checkModels().ran)
    }

    func testClipFromTheVideoModelIsFittedToTheShotsSizeAndLength() throws {
        guard FFmpegRunner.locate() != nil, FFmpegRunner.locateFFprobe() != nil else {
            throw XCTSkip("ffmpeg/ffprobe not installed")
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vw-fit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // A clip as the model writes it: 65 frames at 24 fps (2.7 s), at the model's own size.
        let modelClip = tmp.appendingPathComponent("clip_model.mp4")
        try FFmpegRunner.run(["-y", "-f", "lavfi", "-i", "testsrc2=s=320x192:r=24", "-frames:v", "65", "-c:v", "libx264", "-pix_fmt", "yuv420p", modelClip.path])

        // Longer than the shot: cut at the shot's length, scaled and cropped to the frame.
        let cut = tmp.appendingPathComponent("cut.mp4")
        let noHold = try FFmpegRunner.fitClipToShot(inputURL: modelClip, width: 352, height: 256, fps: 24, durationSec: 2.5, outputURL: cut)
        XCTAssertEqual(noHold, 0)
        let cutInfo = try XCTUnwrap(ClipQualityChecker.probe(clipURL: cut))
        XCTAssertEqual(cutInfo.width, 352)
        XCTAssertEqual(cutInfo.height, 256)
        XCTAssertEqual(cutInfo.durationSec, 2.5, accuracy: 0.06)

        // Shorter than the shot: the last picture is held, so the clip is as long as asked and
        // the file check accepts it as a moving clip of the right length.
        let held = tmp.appendingPathComponent("held.mp4")
        let hold = try FFmpegRunner.fitClipToShot(inputURL: modelClip, width: 352, height: 256, fps: 24, durationSec: 4.0, outputURL: held)
        XCTAssertEqual(hold, 4.0 - 65.0 / 24.0, accuracy: 0.06)
        let heldInfo = try XCTUnwrap(ClipQualityChecker.probe(clipURL: held))
        XCTAssertEqual(heldInfo.durationSec, 4.0, accuracy: 0.06)
        let shot = makeSampleShot(durationSec: 4.0, frameCount: 97, motionMode: .keyframeI2V)
        let verdict = ClipQualityChecker.evaluate(shot: shot, clipURL: held, expectedWidth: 352, expectedHeight: 256, isMock: false, minScore: 7)
        XCTAssertTrue(verdict.passed, verdict.details)

        // With sound asked for and a clip that has none, the fitted clip simply has none.
        let quiet = tmp.appendingPathComponent("quiet.mp4")
        try FFmpegRunner.fitClipToShot(inputURL: modelClip, width: 352, height: 256, fps: 24, durationSec: 2.0, outputURL: quiet, keepAudio: true)
        XCTAssertNil(ClipQualityChecker.probeAudio(mediaURL: quiet))

        // With sound in the clip, it is kept and padded with the held picture.
        let withSound = tmp.appendingPathComponent("model_sound.mp4")
        try FFmpegRunner.run(["-y", "-f", "lavfi", "-i", "testsrc2=s=320x192:r=24", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100", "-frames:v", "49", "-shortest", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", withSound.path])
        let loud = tmp.appendingPathComponent("loud.mp4")
        try FFmpegRunner.fitClipToShot(inputURL: withSound, width: 352, height: 256, fps: 24, durationSec: 3.0, outputURL: loud, keepAudio: true)
        XCTAssertNotNil(ClipQualityChecker.probeAudio(mediaURL: loud))
        XCTAssertEqual(try XCTUnwrap(ClipQualityChecker.probe(clipURL: loud)).durationSec, 3.0, accuracy: 0.08)
    }

    func testMetalLookAtOverheadNoNaNAndCombinedEdges() {
        // Straight-down overhead camera along Z axis previously produced NaN via cross(up, z) == 0.
        let overhead = MetalPassRenderer.lookAtRH(
            eye: SIMD3<Float>(0, 0, 10),
            target: SIMD3<Float>(0, 0, 0),
            up: SIMD3<Float>(0, 0, 1)
        )
        for col in 0..<4 {
            let v = overhead[col]
            XCTAssertTrue(v.x.isFinite && v.y.isFinite && v.z.isFinite && v.w.isFinite, "Overhead lookAtRH must not contain NaN")
        }

        // Combined Depth + Normal + Mask edges detect creases on flat depth & part boundaries.
        let w = 16, h = 16
        let flatDepth = [UInt8](repeating: 180, count: w * h * 4)
        var normal = [UInt8](repeating: 128, count: w * h * 4)
        var mask = [UInt8](repeating: 64, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                if x >= 8 {
                    normal[i] = 250; normal[i + 1] = 128; normal[i + 2] = 128
                }
                if y >= 10 {
                    mask[i] = 255; mask[i + 1] = 80; mask[i + 2] = 80
                }
            }
        }
        let edges = MetalPassRenderer.combinedEdges(depthRGBA: flatDepth, normalRGBA: normal, maskRGBA: mask, width: w, height: h)
        // Normal seam at x=7..8, y=4 must be dark (< 128).
        XCTAssertLessThan(edges[(4 * w + 7) * 4], 128, "Expected normal crease edge")
        // Mask seam at y=9..10, x=3 must be black (0).
        XCTAssertEqual(edges[(9 * w + 3) * 4], 0, "Expected mask silhouette edge")
    }

    func testFilterDurationParserHandlesUnclosedEOFFreeze() {
        let eofFrozen = "[freezedetect @ 0x1] lavfi.freezedetect.freeze_start: 0\n"
        XCTAssertEqual(
            ClipQualityChecker.totalFilterDuration(
                stderr: eofFrozen,
                startKey: "freeze_start:",
                durationKey: "freeze_duration:",
                clipDurationSec: 2.0
            ),
            2.0,
            accuracy: 0.001
        )
        let mixed = """
        [freezedetect @ 0x1] lavfi.freezedetect.freeze_start: 0.2
        [freezedetect @ 0x1] lavfi.freezedetect.freeze_duration: 0.5
        [freezedetect @ 0x1] lavfi.freezedetect.freeze_end: 0.7
        [freezedetect @ 0x1] lavfi.freezedetect.freeze_start: 1.5
        """
        XCTAssertEqual(
            ClipQualityChecker.totalFilterDuration(
                stderr: mixed,
                startKey: "freeze_start:",
                durationKey: "freeze_duration:",
                clipDurationSec: 2.0
            ),
            1.0,
            accuracy: 0.001
        )
    }

    func testClipQualityCheckerAndVoiceoverMuxingWithRealFFmpeg() throws {
        guard FFmpegRunner.locate() != nil, FFmpegRunner.locateFFprobe() != nil else {
            throw XCTSkip("ffmpeg/ffprobe not installed")
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vw-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let shot = makeSampleShot(durationSec: 2.0, frameCount: 49, motionMode: .keyframeI2V)

        // 1. Black frame clip -> fails with .blackFrame
        let blackMP4 = tmp.appendingPathComponent("black.mp4")
        try FFmpegRunner.run(["-y", "-f", "lavfi", "-i", "color=c=black:s=320x240:r=24:d=2.0", "-c:v", "libx264", "-pix_fmt", "yuv420p", blackMP4.path])
        let vBlack = ClipQualityChecker.evaluate(shot: shot, clipURL: blackMP4, expectedWidth: 320, expectedHeight: 240, isMock: false, minScore: 7)
        XCTAssertFalse(vBlack.passed)
        XCTAssertEqual(vBlack.reason, .blackFrame)

        // 2. Frozen static clip on dynamic shot -> fails with .frozenMotion
        let staticMP4 = tmp.appendingPathComponent("static.mp4")
        try FFmpegRunner.run(["-y", "-f", "lavfi", "-i", "color=c=blue:s=320x240:r=24:d=2.0", "-c:v", "libx264", "-pix_fmt", "yuv420p", staticMP4.path])
        let vFrozen = ClipQualityChecker.evaluate(shot: shot, clipURL: staticMP4, expectedWidth: 320, expectedHeight: 240, isMock: false, minScore: 7)
        XCTAssertFalse(vFrozen.passed)
        XCTAssertEqual(vFrozen.reason, .frozenMotion)

        // 3. Animated valid clip -> passes, wrong resolution -> .resolutionMismatch, wrong duration -> .durationMismatch
        let goodMP4 = tmp.appendingPathComponent("good.mp4")
        try FFmpegRunner.run(["-y", "-f", "lavfi", "-i", "testsrc2=s=320x240:r=24:d=2.0", "-c:v", "libx264", "-pix_fmt", "yuv420p", goodMP4.path])
        let vGood = ClipQualityChecker.evaluate(shot: shot, clipURL: goodMP4, expectedWidth: 320, expectedHeight: 240, isMock: false, minScore: 7)
        XCTAssertTrue(vGood.passed, "Expected valid animated clip to pass, got: \(vGood.details)")
        XCTAssertGreaterThanOrEqual(vGood.score, 9)

        let vBadRes = ClipQualityChecker.evaluate(shot: shot, clipURL: goodMP4, expectedWidth: 640, expectedHeight: 480, isMock: false, minScore: 7)
        XCTAssertEqual(vBadRes.reason, .resolutionMismatch)

        let longShot = makeSampleShot(durationSec: 5.0, frameCount: 121)
        let vBadDur = ClipQualityChecker.evaluate(shot: longShot, clipURL: goodMP4, expectedWidth: 320, expectedHeight: 240, isMock: false, minScore: 7)
        XCTAssertEqual(vBadDur.reason, .durationMismatch)

        // 4. Review frame extraction produces 3 PNGs
        let frames = FFmpegRunner.extractReviewFrames(clipURL: goodMP4, durationSec: 2.0, outDir: tmp)
        XCTAssertEqual(frames.count, 3)

        // 5. Voiceover muxing (shorter audio -> fast -c:v copy + loudnorm + audio QA passes)
        let shortTone = tmp.appendingPathComponent("tone_short.mp3")
        try FFmpegRunner.run(["-y", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100:duration=1.2", "-c:a", "libmp3lame", shortTone.path])
        let voicedShort = tmp.appendingPathComponent("voiced_short.mp4")
        let muxShort = try FFmpegRunner.muxVoiceover(videoURL: goodMP4, audioURL: shortTone, outputURL: voicedShort)
        XCTAssertEqual(muxShort.extendedSec, 0.0, accuracy: 0.01)
        let audioInfo = try XCTUnwrap(ClipQualityChecker.probeAudio(mediaURL: voicedShort))
        XCTAssertEqual(audioInfo.sampleRate, 44100)
        XCTAssertEqual(audioInfo.channels, 2)
        let vVoiced = ClipQualityChecker.evaluate(shot: shot, clipURL: voicedShort, expectedWidth: 320, expectedHeight: 240, isMock: false, minScore: 7, expectAudio: true, voiceDurationSec: muxShort.audioDurationSec, visualDurationSec: 2.0)
        XCTAssertTrue(vVoiced.passed, "Voiced clip should pass audio QA: \(vVoiced.details)")
        XCTAssertTrue(vVoiced.checks.contains("audio_ok"))

        // 6. Voiceover slightly longer than video (3.0s on 2.0s clip) -> tpad holds final frame without chopping narrator!
        let longTone = tmp.appendingPathComponent("tone_long.mp3")
        try FFmpegRunner.run(["-y", "-f", "lavfi", "-i", "sine=frequency=520:sample_rate=44100:duration=3.0", "-c:a", "libmp3lame", longTone.path])
        let voicedExtended = tmp.appendingPathComponent("voiced_ext.mp4")
        let muxExt = try FFmpegRunner.muxVoiceover(videoURL: goodMP4, audioURL: longTone, outputURL: voicedExtended)
        XCTAssertGreaterThan(muxExt.extendedSec, 0.9, "Expected tpad to extend clip so voiceover is not chopped")
        let extProbe = try XCTUnwrap(ClipQualityChecker.probe(clipURL: voicedExtended))
        XCTAssertGreaterThanOrEqual(extProbe.durationSec, 2.95)
        let vExt = ClipQualityChecker.evaluate(shot: shot, clipURL: voicedExtended, expectedWidth: 320, expectedHeight: 240, isMock: false, minScore: 7, expectAudio: true, voiceDurationSec: muxExt.audioDurationSec, visualDurationSec: 2.0)
        XCTAssertTrue(vExt.passed, "Clean tpad extension should pass Stage E QA: \(vExt.details)")

        // 7. Severe voiceover overflow (>2.0s over visual clip) -> Stage E flags durationMismatch for auto-revision!
        let vOverflow = ClipQualityChecker.evaluate(shot: shot, clipURL: voicedExtended, expectedWidth: 320, expectedHeight: 240, isMock: false, minScore: 7, expectAudio: true, voiceDurationSec: 5.0, visualDurationSec: 2.0)
        XCTAssertFalse(vOverflow.passed)
        XCTAssertEqual(vOverflow.reason, .durationMismatch)
        XCTAssertTrue(vOverflow.checks.contains("audio_overflow"))

        // 8. Silent audio track on narrated shot -> Stage E flags audio_silent!
        let silentVoiced = tmp.appendingPathComponent("voiced_silent.mp4")
        try FFmpegRunner.addSilentAudio(videoURL: goodMP4, outputURL: silentVoiced)
        let vSilent = ClipQualityChecker.evaluate(shot: shot, clipURL: silentVoiced, expectedWidth: 320, expectedHeight: 240, isMock: false, minScore: 7, expectAudio: true)
        XCTAssertFalse(vSilent.passed)
        XCTAssertTrue(vSilent.checks.contains("audio_silent"))

        // 9. ConformClip edge-to-edge crop + concat with audio preserved
        let conformed = tmp.appendingPathComponent("conformed.mp4")
        try FFmpegRunner.conformClip(inputURL: goodMP4, width: 256, height: 256, fps: 24, durationSec: 1.5, outputURL: conformed)
        let cProbe = try XCTUnwrap(ClipQualityChecker.probe(clipURL: conformed))
        XCTAssertEqual(cProbe.width, 256)
        XCTAssertEqual(cProbe.height, 256)

        let concatOut = tmp.appendingPathComponent("concat.mp4")
        try FFmpegRunner.concat(clips: [voicedShort, silentVoiced], outputURL: concatOut, keepAudio: true)
        XCTAssertNotNil(ClipQualityChecker.probe(clipURL: concatOut))
        XCTAssertNotNil(ClipQualityChecker.probeAudio(mediaURL: concatOut))
    }

    func testFalKlingO3PayloadRespectsAudioOff() {
        let shot = makeSampleShot(durationSec: 4.0, frameCount: 97, motionMode: .keyframeI2V)
        let backend = FalVideoBackend(
            endpoint: "fal-ai/kling-video/o3/pro/image-to-video",
            width: 704,
            height: 512,
            fps: 24
        )
        let silent = backend.buildVideoPayload(
            shot: shot,
            firstURI: "data:image/png;base64,AAA",
            lastURI: "data:image/png;base64,BBB",
            depthVideoURI: nil,
            options: VideoRenderOptions(generateAudio: false)
        )
        XCTAssertEqual(silent.endpoint, "fal-ai/kling-video/o3/pro/image-to-video")
        XCTAssertEqual(silent.payload["generate_audio"] as? Bool, false)
        XCTAssertEqual(silent.payload["duration"] as? String, "5")
        XCTAssertEqual(silent.payload["end_image_url"] as? String, "data:image/png;base64,BBB")
    }

    func testElevenLabsV4PayloadOmitsUnsupportedSpeedAndStyle() {
        let v4 = AudioSettings(provider: .elevenlabs, modelID: "eleven_v4", stability: 0.6, similarityBoost: 0.85, style: 0.4, speed: 1.15, useSpeakerBoost: true)
        let body = ElevenLabsClient.buildRequestBody(text: "Runaway truck ramp.", settings: v4)
        XCTAssertEqual(body["model_id"] as? String, "eleven_v4")
        let vs = body["voice_settings"] as? [String: Any]
        XCTAssertEqual(vs?["stability"] as? Double ?? -1, 0.6, accuracy: 0.001)
        XCTAssertEqual(vs?["similarity_boost"] as? Double ?? -1, 0.85, accuracy: 0.001)
        XCTAssertNil(vs?["speed"], "Eleven v4 must omit unsupported speed field")
        XCTAssertNil(vs?["style"], "Eleven v4 must omit unsupported style field")
        XCTAssertNil(vs?["use_speaker_boost"], "Eleven v4 must omit unsupported use_speaker_boost field")

        let v4Turbo = AudioSettings(provider: .elevenlabs, modelID: "eleven_v4_turbo", stability: 0.45, similarityBoost: 0.75)
        let turboVS = ElevenLabsClient.buildRequestBody(text: "Fast narration.", settings: v4Turbo)["voice_settings"] as? [String: Any]
        XCTAssertEqual(turboVS?.count, 2)
    }

    func testMFluxLocalModelResolutionAndFalZImageTexturePayload() {
        // The two wired local picture models load mflux's pre-packed FLUX.1 Depth weights.
        let q8 = MFluxTextureBackend.resolveModelSpec(localModelID: "flux1-depth-canny-8bit")
        XCTAssertEqual(q8.quantize, 8)
        XCTAssertEqual(q8.steps, 20)
        XCTAssertEqual(q8.repoID, "mflux-community/flux-1-dev-depth-mflux-q8")
        XCTAssertTrue(q8.isRequestedModel)

        // mflux publishes no 4-bit pack of this model, so the smaller choice loads the 6-bit one.
        let small = MFluxTextureBackend.resolveModelSpec(localModelID: "flux1-depth-canny-4bit")
        XCTAssertEqual(small.quantize, 6)
        XCTAssertEqual(small.repoID, "mflux-community/flux-1-dev-depth-mflux-q6")
        XCTAssertTrue(small.isRequestedModel)

        // A model without a working local route is replaced by FLUX.1 Depth (8-bit), and says so.
        for id in ["z-image-turbo-controlnet-8bit", "qwen-image-2.1-turbo"] {
            let standIn = MFluxTextureBackend.resolveModelSpec(localModelID: id)
            XCTAssertEqual(standIn.quantize, 8, id)
            XCTAssertEqual(standIn.repoID, "mflux-community/flux-1-dev-depth-mflux-q8", id)
            XCTAssertFalse(standIn.isRequestedModel, id)
        }

        let shot = makeSampleShot(durationSec: 3.0, frameCount: 73, motionMode: .keyframeI2V)
        let zFal = FalTextureBackend(endpoint: "fal-ai/z-image/turbo/controlnet", width: 704, height: 512)
        let zBuilt = zFal.buildTexturePayload(shot: shot, controlURI: "data:image/png;base64,ZZZ", options: TextureRenderOptions(preferredPass: .lineart))
        XCTAssertEqual(zBuilt.endpoint, "fal-ai/z-image/turbo/controlnet")
        XCTAssertEqual(zBuilt.payload["control_method"] as? String, "canny")
        XCTAssertEqual(zBuilt.payload["num_inference_steps"] as? Int, 8)
        XCTAssertEqual(zBuilt.payload["image_url"] as? String, "data:image/png;base64,ZZZ")

        // Existing FLUX Control LoRA Depth still auto-routes to Canny on lineart styles (zero regression).
        let fluxFal = FalTextureBackend(endpoint: "fal-ai/flux-control-lora-depth", width: 704, height: 512)
        let fluxBuilt = fluxFal.buildTexturePayload(shot: shot, controlURI: "data:image/png;base64,FFF", options: TextureRenderOptions(preferredPass: .lineart))
        XCTAssertEqual(fluxBuilt.endpoint, "fal-ai/flux-control-lora-canny")
        XCTAssertEqual(fluxBuilt.payload["control_lora_image_url"] as? String, "data:image/png;base64,FFF")
    }

    func testMFluxJobFileNamesBothGuideImagesAndTheChosenBits() {
        let tmp = FileManager.default.temporaryDirectory
        let backend = MFluxTextureBackend(
            venvBin: tmp.appendingPathComponent("venvs/mflux/bin"),
            hfHome: tmp.appendingPathComponent("hf"),
            appSupportRoot: tmp,
            width: 704,
            height: 512,
            localModelID: "flux1-depth-canny-4bit"
        )
        XCTAssertEqual(backend.identifier, "mflux")
        XCTAssertFalse(backend.useOutlineTool)
        XCTAssertEqual(backend.pythonURL.path, tmp.appendingPathComponent("venvs/mflux/bin/python").path)

        let shot = makeSampleShot()
        let depth = tmp.appendingPathComponent("depth.png")
        let outline = tmp.appendingPathComponent("lineart.png")
        let out = tmp.appendingPathComponent("keyframe_0001.png")

        // A depth-style shot asks for the depth tool; the outline image still travels along.
        let depthJob = backend.jobDictionary(for: MFluxBatchJob(shot: shot, depthURL: depth, lineartURL: outline, outputURL: out, options: TextureRenderOptions()))
        XCTAssertEqual(depthJob["control_pass"] as? String, "depth")
        XCTAssertEqual(depthJob["depth_image"] as? String, depth.path)
        XCTAssertEqual(depthJob["outline_image"] as? String, outline.path)
        XCTAssertEqual(depthJob["quantize"] as? Int, 6)
        XCTAssertEqual(depthJob["steps"] as? Int, 20)
        XCTAssertEqual(depthJob["width"] as? Int, 704)
        XCTAssertEqual(depthJob["height"] as? Int, 512)
        XCTAssertEqual(depthJob["prompt"] as? String, shot.controlnet.surfacePrompt)
        XCTAssertEqual(depthJob["output"] as? String, out.path)
        XCTAssertEqual(depthJob["outline_strength"] as? Double ?? -1, shot.controlnet.weights.lineart, accuracy: 0.0001)
        XCTAssertNil(depthJob["lora_path"])
        XCTAssertNil(depthJob["seed"])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(depthJob))

        // An outline style with an outline image asks for the outline pass and carries its LoRA.
        let styled = TextureRenderOptions(preferredPass: .lineart, textureLoRA: "/tmp/style.safetensors", textureLoRAScale: 0.65)
        let outlineJob = backend.jobDictionary(for: MFluxBatchJob(shot: shot, depthURL: depth, lineartURL: outline, outputURL: out, options: styled))
        XCTAssertEqual(outlineJob["control_pass"] as? String, "lineart")
        XCTAssertEqual(outlineJob["lora_path"] as? String, "/tmp/style.safetensors")
        XCTAssertEqual(outlineJob["lora_scale"] as? Double ?? -1, 0.65, accuracy: 0.0001)

        // An outline style without an outline image falls back to the depth pass.
        let noOutline = backend.jobDictionary(for: MFluxBatchJob(shot: shot, depthURL: depth, lineartURL: nil, outputURL: out, options: styled))
        XCTAssertEqual(noOutline["control_pass"] as? String, "depth")
        XCTAssertNil(noOutline["outline_image"])

        // Results are matched to pictures by their output path.
        let outcome = MFluxBatchOutcome(
            results: [MFluxJobResult(output: out.path, ok: false, tool: "depth", via: "api", error: "out of memory", seconds: 3)],
            exitCode: 1,
            stderrTail: ""
        )
        XCTAssertEqual(outcome.result(for: out)?.error, "out of memory")
        XCTAssertNil(outcome.result(for: depth))
    }

    func testToolRunnerKeepsTheToolsLastWordsAndExitCode() throws {
        let outcome = try ToolRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo first line >&2; echo; echo 'last words' >&2; exit 3"]
        )
        XCTAssertEqual(outcome.exitCode, 3)
        XCTAssertTrue(outcome.stderrTail.contains("first line"))
        XCTAssertEqual(ToolRunner.lastLines(outcome.stderrTail, count: 1), "last words")
        XCTAssertEqual(ToolRunner.lastLines("a\n\n  b  \r\nc\n"), "b | c")
        XCTAssertEqual(ToolRunner.lastLines(""), "")
        XCTAssertEqual(ToolRunner.lastLines(String(repeating: "x", count: 500), limit: 40).count, 40)
    }

    func testVideoHelperLookupAndCameraCheck() throws {
        // The video helper is found in the app support folder's scripts (where Update Runtime copies it).
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("vw-helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        try Data("# helper".utf8).write(to: support.appendingPathComponent("scripts/ltx_video.py"))
        XCTAssertEqual(LTXVideoBackend.locateHelperScript(appSupportRoot: support)?.lastPathComponent, "ltx_video.py")

        XCTAssertTrue(CameraSafety.isUsable(CameraSpec(lensMM: 35, eyeM: [4, -4, 2], targetM: [0, 0, 0.5])))
        XCTAssertFalse(CameraSafety.isUsable(CameraSpec(lensMM: 35, eyeM: [0, 0, 1], targetM: [0, 0, 1])), "eye on target")
        XCTAssertFalse(CameraSafety.isUsable(CameraSpec(lensMM: 35, eyeM: [4, -4], targetM: [0, 0, 0.5])), "two numbers")
        XCTAssertFalse(CameraSafety.isUsable(CameraSpec(lensMM: 35, eyeM: [4, .nan, 2], targetM: [0, 0, 0.5])), "not a number")
        XCTAssertFalse(CameraSafety.isUsable(CameraSpec(lensMM: 0, eyeM: [4, -4, 2], targetM: [0, 0, 0.5])), "zero lens")
        XCTAssertFalse(CameraSafety.isUsable(CameraSpec(lensMM: 35, eyeM: [4, -4, 2], targetM: [0, 0, 0.5], endEyeM: [1, .infinity, 1])), "bad end position")
    }

    func testPlainPictureFallsBackFromDepthImageToPlaceholder() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vw-plain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let out = tmp.appendingPathComponent("keyframe_0001.png")

        // No sculta and no real depth image: the grey placeholder, which always works.
        let source = try PlainPicture.make(sculta: nil, scultaCode: nil, depthURL: nil, depthIsReal: false, width: 64, height: 48, shotDir: tmp, outputURL: out)
        XCTAssertEqual(source, PlainPicture.placeholder)
        XCTAssertTrue(PlainPicture.fileHasContent(out))

        // A depth image the graphics chip drew is used before the placeholder...
        let depth = tmp.appendingPathComponent("depth.png")
        try MetalPassRenderer.writePlaceholderPNG(width: 64, height: 48, rgb: (10, 200, 10), to: depth)
        let fromDepth = try PlainPicture.make(sculta: nil, scultaCode: nil, depthURL: depth, depthIsReal: true, width: 64, height: 48, shotDir: tmp, outputURL: out)
        XCTAssertEqual(fromDepth, PlainPicture.depthImage)
        XCTAssertEqual(try Data(contentsOf: out), try Data(contentsOf: depth))

        // ...but a placeholder depth image is not passed off as a picture of the scene.
        let notReal = try PlainPicture.make(sculta: nil, scultaCode: nil, depthURL: depth, depthIsReal: false, width: 64, height: 48, shotDir: tmp, outputURL: out)
        XCTAssertEqual(notReal, PlainPicture.placeholder)
        XCTAssertFalse(PlainPicture.fileHasContent(tmp.appendingPathComponent("missing.png")))
        XCTAssertFalse(PlainPicture.describe(PlainPicture.scultaRender).isEmpty)

        // The frame fitter crops any picture to the frame's exact size.
        guard FFmpegRunner.locate() != nil, FFmpegRunner.locateFFprobe() != nil else { return }
        let square = tmp.appendingPathComponent("square.png")
        try MetalPassRenderer.writePlaceholderPNG(width: 256, height: 256, rgb: (120, 130, 140), to: square)
        let fitted = tmp.appendingPathComponent("fitted.png")
        try FFmpegRunner.fitImage(inputURL: square, width: 176, height: 128, outputURL: fitted)
        let probe = try XCTUnwrap(ClipQualityChecker.probe(clipURL: fitted))
        XCTAssertEqual(probe.width, 176)
        XCTAssertEqual(probe.height, 128)
        XCTAssertNotNil(FFmpegRunner.version())
    }
}
