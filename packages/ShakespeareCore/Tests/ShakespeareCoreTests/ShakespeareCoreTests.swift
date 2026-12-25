import Foundation
import XCTest
@testable import ShakespeareCore
import StudioContract

final class ShakespeareCoreTests: XCTestCase {
    func testSlopLinterCatchesClichesAndStructure() {
        let linter = SlopLinter()
        let sloppy = "In a world where machines delve into a tapestry of gears, it is not just metal, but a crucial game-changer."
        let report = linter.analyze(sloppy)
        XCTAssertFalse(report.isClean)
        XCTAssertGreaterThanOrEqual(report.score, 9)
        XCTAssertTrue(report.issues.contains(where: { $0.category == .cliche }))
        XCTAssertTrue(report.issues.contains(where: { $0.category == .structure }))

        let clean = "Twelve degrees of loose gravel stops an eighty-thousand-pound rig. Tires sink fast. Barriers hold it straight."
        let cleanReport = linter.analyze(clean, durationSec: 8.0)
        XCTAssertTrue(cleanReport.isClean, "Expected clean, got issues: \(cleanReport.issues)")
    }

    func testSlopLinterFlagsLowBurstiness() {
        let linter = SlopLinter()
        let monotone = "The truck hits gravel. The wheels sink deep. The dust rises up. The driver holds tight."
        let report = linter.analyze(monotone)
        XCTAssertTrue(report.issues.contains(where: { $0.category == .burstiness }))
    }

    func testValidatorRejectsCameraLeakageInSurfacePrompt() {
        let validator = ShotlistValidator()
        let shot = Shot(
            shotID: "s1",
            beatID: "b1",
            narration: "Test line.",
            durationSec: 2.0,
            frameCount: 49,
            motionMode: .stillParallax,
            blockout: Blockout(
                unit: "m",
                scultaCode: "b = box(1,1,1)",
                assets: nil,
                camera: CameraSpec(lensMM: 35, eyeM: [3, 3, 3], targetM: [0, 0, 0], up: [0, 0, 1], rollDeg: nil, endEyeM: nil, endTargetM: nil, framing: nil),
                keyLight: nil,
                renderPasses: [.depth]
            ),
            controlnet: ControlNetSpec(
                stylePreset: nil,
                surfacePrompt: "rusty steel box, fisheye overhead view, overcast",
                negativePrompt: "",
                perObjectMaterials: nil,
                weights: ControlNetWeights(depth: 0.9, lineart: 0.7, denoise: 0.8),
                seed: 1,
                referenceShot: nil
            ),
            motionPrompt: "static",
            videoEngineOverride: nil
        )
        let list = Shotlist(projectID: "demo", title: "Demo", shots: [shot])
        let errors = validator.validate(list)
        XCTAssertTrue(errors.contains(where: { $0.field == "controlnet.surface_prompt" }))
    }

    func testScriptAgentEndToEndWithMockBackendAndOptionalSculta() async throws {
        let sculta = try? ScultaRunner.locate()
        let agent = ScriptAgent(backend: MockLLMBackend(injectSlopOnFirstDraft: true), sculta: sculta)
        // 30 s: longer than the short-clip limit, so the outline + rewrite path runs.
        let brief = ScriptBrief(projectID: "ramp_test", title: "Runaway Ramp", topic: "Pea gravel arrestor bed", targetDurationSec: 30)
        let output = try await agent.run(brief: brief)
        XCTAssertFalse(output.usedShortPath)
        XCTAssertEqual(output.rewritePassesUsed, 1, "Expected 1 rewrite pass after planted slop")
        XCTAssertTrue(output.slopReport.isClean)
        XCTAssertEqual(output.shotlist.shots.count, 2)
        XCTAssertTrue(output.fallbacks.isEmpty, "A clean run must not report any fallback: \(output.fallbacks)")
        XCTAssertTrue(output.failedAttempts.isEmpty)

        // Single-shot revision round-trip.
        let fb = RenderFeedback(
            schemaVersion: "1.0",
            projectID: "ramp_test",
            shotID: "sc01_sh01",
            reason: .intersecting,
            details: "truck overlaps ramp",
            suggestedFix: "raise truck Z",
            previewPath: nil,
            createdAt: Date()
        )
        let revised = try await agent.reviseShot(shotlist: output.shotlist, feedback: fb)
        XCTAssertEqual(revised.shots[0].blockout.camera.lensMM, 35)
        XCTAssertTrue(revised.shots[0].blockout.scultaCode?.contains("2.5") ?? false)
    }

    func testLongFormDurationChunkingAndRenumbering() async throws {
        let narration = "First sentence sets the scene. Second sentence adds friction details. Third sentence explains slope geometry. Fourth sentence closes the shot."
        let chunks = ScriptAgent.splitNarrationIntoChunks(narration, targetCount: 3)
        XCTAssertEqual(chunks.count, 3)

        let sculta = try? ScultaRunner.locate()
        let agent = ScriptAgent(backend: MockLLMBackend(injectSlopOnFirstDraft: false), sculta: sculta, maxRewritePasses: 0)
        let brief = ScriptBrief(
            projectID: "long_form_test",
            title: "Ten Minute Explainer",
            topic: "Long form test",
            targetDurationSec: ScriptAgent.maxDurationSec
        )
        let output = try await agent.run(brief: brief)
        XCTAssertGreaterThan(output.shotlist.shots.count, 2, "Expected multiple compiled chunks for 600s target")
        let ids = output.shotlist.shots.map(\.shotID)
        XCTAssertEqual(Set(ids).count, ids.count, "Merged shot IDs must be unique across chunks")
        XCTAssertTrue(ShotlistValidator().validate(output.shotlist).isEmpty)
    }

    func testVisualReviewerParseVerdictAndThresholds() {
        let rawJSON = """
        {"passed": true, "score": 8, "reason": null, "details": "Crisp framing.", "suggested_fix": null}
        """
        let pass = VisualReviewer.parseVerdict(raw: rawJSON, shotID: "s1", minScore: 7)
        XCTAssertTrue(pass.passed)
        XCTAssertEqual(pass.score, 8)
        XCTAssertNil(pass.reason)

        let fencedBelowThreshold = """
        ```json
        {"passed": true, "score": 6, "reason": "wrong_style", "details": "Too glossy.", "suggested_fix": "Add matte grain"}
        ```
        """
        let fail = VisualReviewer.parseVerdict(raw: fencedBelowThreshold, shotID: "s2", minScore: 7)
        XCTAssertFalse(fail.passed, "Score below minScore must fail even if passed flag is true")
        XCTAssertEqual(fail.reason, .wrongStyle)
        XCTAssertEqual(fail.suggestedFix, "Add matte grain")

        let garbage = VisualReviewer.parseVerdict(raw: "not json at all", shotID: "s3", minScore: 7)
        XCTAssertTrue(garbage.passed, "Non-JSON VLM output should fall back gracefully")
    }

    func testSlopLinterDetectsRepeatedFourGrams() {
        let text = "The steel truck rolls down the gravel ramp fast. Soon the steel truck rolls into loose rock. Again the steel truck rolls until it stops."
        let report = SlopLinter().analyze(text)
        XCTAssertTrue(report.issues.contains(where: { $0.category == .repetition }), "Expected repetition issue for 3x repeated 4-gram")
    }

    func testReviseShotsPreservesShotIDsInBatch() async throws {
        let sculta = try? ScultaRunner.locate()
        let agent = ScriptAgent(backend: MockLLMBackend(injectSlopOnFirstDraft: false), sculta: sculta, maxRewritePasses: 0)
        let brief = ScriptBrief(projectID: "batch_rev", title: "Batch", topic: "Batch fix", targetDurationSec: 12)
        let initial = try await agent.run(brief: brief)
        let targetIDs = initial.shotlist.shots.prefix(1).map(\.shotID)
        let feedbacks = targetIDs.map {
            RenderFeedback(projectID: "batch_rev", shotID: $0, reason: .blackFrame, details: "too dark", suggestedFix: "brighten key light")
        }
        let result = try await agent.reviseShots(shotlist: initial.shotlist, feedbacks: feedbacks)
        XCTAssertEqual(result.revisedIDs, targetIDs)
        XCTAssertTrue(result.failedIDs.isEmpty)
        XCTAssertEqual(result.shotlist.shots.map(\.shotID), initial.shotlist.shots.map(\.shotID))
    }

    func testSlopLinterTTSHazardsAndVoiceSpeedScaling() {
        let dirty = "VO: **Look closely** [SFX: metal clang] as the ramp rises (pause)."
        let rep = SlopLinter().analyze(dirty)
        XCTAssertTrue(rep.issues.contains(where: { $0.category == .ttsFormat }), "Expected tts_format issues for markdown/SFX/VO tags")

        // 32 words in 10s = 192 WPM: too fast at 1.0x (max 170), valid at 1.2x (max 204).
        let thirtyTwoWords = Array(repeating: "gravel", count: 32).joined(separator: " ") + "."
        let normalSpeed = SlopLinter().analyze(thirtyTwoWords, durationSec: 10.0, voiceSpeed: 1.0)
        let fastSpeed = SlopLinter().analyze(thirtyTwoWords, durationSec: 10.0, voiceSpeed: 1.2)
        XCTAssertTrue(normalSpeed.issues.contains(where: { $0.category == .pacing }))
        XCTAssertFalse(fastSpeed.issues.contains(where: { $0.category == .pacing }))
    }

    func testShotlistValidatorCrossAgentCompliance() {
        let badShot = Shot(
            shotID: "sc01_sh01",
            beatID: "b01",
            narration: "VO: **Watch** [SFX: boom] " + Array(repeating: "word", count: 35).joined(separator: " "),
            durationSec: 12.0,
            frameCount: 49,
            motionMode: .keyframeI2V,
            blockout: Blockout(
                scultaCode: "b = box(1, 1, 1)",
                camera: CameraSpec(lensMM: 35, eyeM: [3, -3, 2], targetM: [0, 0, 0.5]),
                renderPasses: [.depth]
            ),
            controlnet: ControlNetSpec(surfacePrompt: "matte steel", negativePrompt: "blurry"),
            motionPrompt: "truck slides while loud background music plays"
        )
        let list = Shotlist(projectID: "sync_check", title: "Sync", fps: 24, shots: [badShot])
        let errs = ShotlistValidator(voiceSpeed: 1.0, videoAudioMuted: true).validate(list)
        XCTAssertTrue(errs.contains(where: { $0.field == "frame_count" }), "Expected frame_count vs duration_sec mismatch")
        XCTAssertTrue(errs.contains(where: { $0.field == "narration" && $0.message.contains("Remove") }), "Expected TTS hazard check")
        XCTAssertTrue(errs.contains(where: { $0.field == "motion_prompt" && $0.message.contains("muted") }), "Expected silent-video motion_prompt check")

        // When native video audio is explicitly enabled, audio cues in motion_prompt are allowed.
        let unmutedErrs = ShotlistValidator(voiceSpeed: 1.0, videoAudioMuted: false).validate(list)
        XCTAssertFalse(unmutedErrs.contains(where: { $0.field == "motion_prompt" }))

        // Per-shot narration overflow on a short 2s clip (22 words > max 12 at 1.0x) must be caught.
        let overflowShot = Shot(
            shotID: "sc01_sh02",
            beatID: "b01",
            narration: Array(repeating: "gravel", count: 22).joined(separator: " ") + ".",
            durationSec: 2.0,
            frameCount: 49,
            motionMode: .keyframeI2V,
            blockout: badShot.blockout,
            controlnet: badShot.controlnet,
            motionPrompt: "camera pushes smoothly over the bed"
        )
        let overflowErrs = ShotlistValidator(voiceSpeed: 1.0, videoAudioMuted: true).validate(
            Shotlist(projectID: "overflow_check", title: "Overflow", fps: 24, shots: [overflowShot])
        )
        XCTAssertTrue(overflowErrs.contains(where: { $0.field == "narration" && $0.message.contains("words") }), "Expected per-shot word-budget overflow check")
    }

    func testScriptAgentPropagatesRuntimeSettingsVoiceSpeedAndCustomStyle() async throws {
        final class RecordingBackend: LLMBackend, @unchecked Sendable {
            let inner = MockLLMBackend(injectSlopOnFirstDraft: false)
            var calls: [(system: String, prompt: String, options: GenerationOptions)] = []
            var identifier: String { "recording-mock" }
            func generate(system: String, prompt: String, options: GenerationOptions) async throws -> String {
                calls.append((system, prompt, options))
                return try await inner.generate(system: system, prompt: prompt, options: options)
            }
        }

        let tmpStyles = FileManager.default.temporaryDirectory.appendingPathComponent("agent-styles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpStyles, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpStyles) }
        let styleJSON = """
        {
          "schema_version": "style.v1",
          "id": "custom_sync_style",
          "name": "Custom Sync Style",
          "writing_tone": "SYNC_TONE_MARKER",
          "director_rules": "SYNC_DIRECTOR_MARKER",
          "surface_template": "{prompt}, ink style",
          "preferred_pass": "lineart",
          "default_fps": 30
        }
        """
        try styleJSON.write(to: tmpStyles.appendingPathComponent("sync.json"), atomically: true, encoding: .utf8)

        let recorder = RecordingBackend()
        let runtimeOff = RuntimeSettings(dry: false, antislop: false, promptCache: false, kv8: false, xgrammar: false)
        let brief = ScriptBrief(
            projectID: "sync_agent_test",
            title: "Sync Test",
            topic: "Cross-agent verification",
            stylePreset: "custom_sync_style",
            targetDurationSec: 30.0,
            voiceSpeed: 1.15,
            voiceEnabled: true,
            videoAudioMuted: true,
            runtime: runtimeOff,
            stylesDirectoryPath: tmpStyles.path
        )
        let agent = ScriptAgent(backend: recorder, maxRewritePasses: 0)
        _ = try await agent.run(brief: brief, grammar: "root ::= \"x\"")

        XCTAssertGreaterThanOrEqual(recorder.calls.count, 3)
        let proseCall = recorder.calls[1]
        XCTAssertEqual(proseCall.options.dryMultiplier, 0.0)
        XCTAssertFalse(proseCall.options.antislopEnabled)
        XCTAssertNil(proseCall.options.kvBits)
        XCTAssertNil(proseCall.options.promptCacheKey)
        XCTAssertTrue(proseCall.system.contains("SYNC_TONE_MARKER"))
        XCTAssertTrue(proseCall.system.contains("1.15×"))

        let compilerCall = recorder.calls[2]
        XCTAssertNil(compilerCall.options.gbnfGrammar, "xgrammar=false must omit grammar")
        XCTAssertNil(compilerCall.options.kvBits, "kv8=false must disable kvBits")
        XCTAssertTrue(compilerCall.system.contains("SYNC_DIRECTOR_MARKER"))
        XCTAssertTrue(compilerCall.system.contains("MUTED"))
        XCTAssertTrue(compilerCall.prompt.contains("fps: 30"))
        XCTAssertTrue(compilerCall.prompt.contains("voice_speed: 1.15"))
    }

    func testMLXPayloadFallbackCLILocalServerUnloadAndDynamicSizing() async throws {
        // 1. MLXLMSubprocessBackend fallback CLI omits --max-kv-size when kvBits > 0 and passes --quantized-kv-start.
        let mlx = MLXLMSubprocessBackend(modelID: "mlx-community/Qwen4-35B-A3B-4bit", memoryCapGB: 36)
        let quantOpts = GenerationOptions.shotCompiler(
            jsonSchema: StudioJSONSchemas.shotlistV1,
            maxTokens: 2048,
            maxContextTokens: 8192,
            quantizedKVStart: 512
        )
        let quantArgs = mlx.buildFallbackCLIArguments(system: "sys", prompt: "usr", options: quantOpts)
        XCTAssertTrue(quantArgs.contains("--kv-bits"))
        XCTAssertTrue(quantArgs.contains("--quantized-kv-start"))
        XCTAssertFalse(quantArgs.contains("--max-kv-size"), "Must omit --max-kv-size when --kv-bits is active")

        var fp16Opts = quantOpts
        fp16Opts.kvBits = nil
        let fp16Args = mlx.buildFallbackCLIArguments(system: "sys", prompt: "usr", options: fp16Opts)
        XCTAssertFalse(fp16Args.contains("--kv-bits"))
        XCTAssertTrue(fp16Args.contains("--max-kv-size"))

        let payload = mlx.buildPayload(system: "sys", prompt: "usr", options: quantOpts)
        XCTAssertEqual(payload["quantized_kv_start"] as? Int, 512)
        XCTAssertEqual(payload["json_schema"] as? String, StudioJSONSchemas.shotlistV1)
        XCTAssertNil(payload["gbnf_grammar"])

        // 2. Local server detection, Ollama keep_alive=0 unload request, and jsonSchema response_format.
        XCTAssertTrue(OpenAICompatibleLLMBackend.isLocalServerURL("http://localhost:11434/v1"))
        XCTAssertTrue(OpenAICompatibleLLMBackend.isLocalServerURL("http://127.0.0.1:1234/v1"))
        XCTAssertTrue(OpenAICompatibleLLMBackend.isLocalServerURL(nil))
        XCTAssertFalse(OpenAICompatibleLLMBackend.isLocalServerURL("https://gpu-box.example.com/v1"))

        let unloadReq = try XCTUnwrap(OpenAICompatibleLLMBackend.ollamaUnloadRequest(baseURL: "http://localhost:11434/v1", modelID: "qwen4:35b"))
        XCTAssertEqual(unloadReq.url?.absoluteString, "http://localhost:11434/api/generate")
        let unloadBody = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(unloadReq.httpBody)) as? [String: Any])
        XCTAssertEqual(unloadBody["model"] as? String, "qwen4:35b")
        XCTAssertEqual(unloadBody["keep_alive"] as? Int, 0)
        XCTAssertNil(OpenAICompatibleLLMBackend.ollamaUnloadRequest(baseURL: "https://remote.example.com/v1", modelID: "qwen4:35b"))

        let serverBackend = OpenAICompatibleLLMBackend(provider: "server", modelID: "qwen4:35b", baseURL: "http://localhost:11434/v1")
        let chatReq = try serverBackend.buildRequest(system: "sys", prompt: "usr", options: quantOpts)
        let chatBody = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(chatReq.httpBody)) as? [String: Any])
        let respFmt = try XCTUnwrap(chatBody["response_format"] as? [String: String])
        XCTAssertEqual(respFmt["type"], "json_object")

        // 3. ScriptAgent uses Shotlist/Shot JSON Schemas, tight dynamic sizing, and reviseShot promptCacheKey.
        final class CaptureBackend: LLMBackend, @unchecked Sendable {
            let inner = MockLLMBackend(injectSlopOnFirstDraft: false)
            var calls: [GenerationOptions] = []
            var identifier: String { "capture-mock" }
            func generate(system: String, prompt: String, options: GenerationOptions) async throws -> String {
                calls.append(options)
                return try await inner.generate(system: system, prompt: prompt, options: options)
            }
        }

        let cap = CaptureBackend()
        let agent = ScriptAgent(backend: cap, maxRewritePasses: 0)
        // Prompt-memory reuse is off by default; switch it on here to check the cache keys.
        let cacheOn = RuntimeSettings(promptCache: true)
        let brief = ScriptBrief(projectID: "opt_test", title: "Opt Test", topic: "Short test", targetDurationSec: 30.0, runtime: cacheOn)
        let output = try await agent.run(brief: brief, grammar: nil)
        XCTAssertGreaterThanOrEqual(cap.calls.count, 3)

        let beatOpts = cap.calls[0]
        let proseOpts = cap.calls[1]
        let compilerOpts = cap.calls[2]
        XCTAssertLessThanOrEqual(beatOpts.maxTokens, 1024)
        XCTAssertLessThan(beatOpts.maxContextTokens, 16_384)
        XCTAssertEqual(beatOpts.promptCacheKey, "prose_opt_test")
        XCTAssertEqual(beatOpts.promptCacheKey, proseOpts.promptCacheKey)
        XCTAssertEqual(compilerOpts.promptCacheKey, "director_opt_test")
        XCTAssertNil(compilerOpts.gbnfGrammar, "Must not pass raw sculta.gbnf as top-level Shotlist grammar")
        XCTAssertEqual(compilerOpts.jsonSchema, StudioJSONSchemas.shotlistV1)
        XCTAssertLessThan(compilerOpts.maxContextTokens, 16_384)

        let fb = RenderFeedback(projectID: "opt_test", shotID: output.shotlist.shots[0].shotID, reason: .blackFrame, details: "dark")
        _ = try await agent.reviseShot(shotlist: output.shotlist, feedback: fb, grammar: nil, runtime: cacheOn)
        let reviseOpts = try XCTUnwrap(cap.calls.last)
        XCTAssertEqual(reviseOpts.jsonSchema, StudioJSONSchemas.shotV1)
        XCTAssertEqual(reviseOpts.promptCacheKey, "revise_opt_test")
        XCTAssertEqual(reviseOpts.maxTokens, 1536)
        XCTAssertEqual(reviseOpts.maxContextTokens, 4096)

        // 4. With default settings the four writing extras stay off on every call.
        let plain = CaptureBackend()
        let plainAgent = ScriptAgent(backend: plain, maxRewritePasses: 0)
        let plainOut = try await plainAgent.run(
            brief: ScriptBrief(projectID: "opt_default", title: "Opt Default", topic: "Short test", targetDurationSec: 30.0)
        )
        _ = try await plainAgent.reviseShot(
            shotlist: plainOut.shotlist,
            feedback: RenderFeedback(projectID: "opt_default", shotID: plainOut.shotlist.shots[0].shotID, reason: .blackFrame, details: "dark")
        )
        XCTAssertGreaterThanOrEqual(plain.calls.count, 4)
        for (i, opts) in plain.calls.enumerated() {
            XCTAssertNil(opts.promptCacheKey, "call \(i): prompt-memory reuse must be off by default")
            XCTAssertNil(opts.kvBits, "call \(i): memory compression must be off by default")
            XCTAssertEqual(opts.dryMultiplier, 0.0, "call \(i): avoid-repeating must be off by default")
            XCTAssertFalse(opts.antislopEnabled, "call \(i): the cliché filter must be off by default")
        }
    }

    func testStripThinkingBlocksForQwenAndGemma4() {
        let qwenProse = """
        <think>
        **Plan:** Count words carefully. Make sure **markdown** is removed.
        NARRATOR: draft scratchpad.
        </think>
        A steel block drops onto the oiled ramp and accelerates across twelve degrees of slope.
        """
        let cleanedProse = ScriptAgent.stripThinkingBlocks(qwenProse)
        XCTAssertFalse(cleanedProse.contains("<think>"))
        XCTAssertFalse(cleanedProse.contains("**"))
        XCTAssertEqual(cleanedProse, "A steel block drops onto the oiled ramp and accelerates across twelve degrees of slope.")

        let report = SlopLinter().analyze(cleanedProse, durationSec: 6.0, voiceSpeed: 1.0)
        XCTAssertTrue(report.isClean, "Cleaned prose should pass SlopLinter without false thinking-tag penalties: \(report.issues)")

        let gemmaJSON = "<|channel>thought\nBuild valid JSON.<channel|>\n```json\n{\"ok\":true}\n```"
        XCTAssertEqual(ScriptAgent.stripCodeFences(gemmaJSON), "{\"ok\":true}")
    }

    func testScriptAgentEmitsLiveStreamingAndCaughtBugEvents() async throws {
        final class StreamingMockBackend: LLMBackend, @unchecked Sendable {
            let inner = MockLLMBackend(injectSlopOnFirstDraft: true)
            var identifier: String { "streaming-mock" }

            func generate(system: String, prompt: String, options: GenerationOptions) async throws -> String {
                try await inner.generate(system: system, prompt: prompt, options: options)
            }

            func generateStreaming(
                system: String,
                prompt: String,
                options: GenerationOptions,
                onToken: (@Sendable (String) -> Void)?
            ) async throws -> String {
                let full = try await inner.generate(system: system, prompt: prompt, options: options)
                if let onToken {
                    let step = max(1, full.count / 4)
                    var idx = full.startIndex
                    while idx < full.endIndex {
                        let next = full.index(idx, offsetBy: step, limitedBy: full.endIndex) ?? full.endIndex
                        onToken(String(full[idx..<next]))
                        idx = next
                    }
                }
                return full
            }
        }

        final class EventCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [StudioLiveEvent] = []

            func append(_ event: StudioLiveEvent) {
                lock.lock()
                storage.append(event)
                lock.unlock()
            }

            var events: [StudioLiveEvent] {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }

        let collector = EventCollector()
        let agent = ScriptAgent(backend: StreamingMockBackend(), sculta: nil)
        let brief = ScriptBrief(projectID: "live_stream_test", title: "Live Test", topic: "Pea gravel arrestor bed", targetDurationSec: 30)
        let output = try await agent.run(brief: brief, onEvent: { collector.append($0) })

        let events = collector.events
        XCTAssertTrue(events.contains(where: { $0.kind == .stage && $0.stage == "beats" }))
        XCTAssertTrue(events.contains(where: { $0.kind == .stage && $0.stage == "draft" }))
        XCTAssertTrue(events.contains(where: { $0.kind == .stage && $0.stage == "compile" }))
        XCTAssertTrue(events.contains(where: { $0.kind == .stage && $0.stage == "done" }))
        XCTAssertTrue(events.contains(where: { $0.kind == .textDelta && $0.channel == .script }))
        XCTAssertTrue(events.contains(where: { $0.kind == .textDelta && $0.channel == .shotlist }))
        XCTAssertTrue(
            events.contains(where: { $0.kind == .issue && ($0.severity == .warning || $0.severity == .error) }),
            "Expected caught slop issue event on first sloppy draft"
        )
        XCTAssertTrue(
            events.contains(where: { $0.kind == .issue && $0.category == "slop_fix" && $0.severity == .fixed }),
            "Expected slop_fix confirmation event after rewrite pass"
        )

        var state = StudioLiveState()
        state.resetForNewRun(app: .shakespeare)
        for ev in events {
            state.apply(ev)
        }
        XCTAssertEqual(state.scriptText, output.script)
        XCTAssertGreaterThanOrEqual(state.caughtBugCount, 1)
        XCTAssertGreaterThanOrEqual(state.fixedBugCount, 1)
        XCTAssertFalse(state.isActive)

        // Verify MLX payload includes stream=true only when streaming is requested.
        let mlx = MLXLMSubprocessBackend(modelID: "mlx-community/Qwen4-35B-A3B-4bit", memoryCapGB: 36)
        let streamPayload = mlx.buildPayload(system: "sys", prompt: "usr", options: .proseDraft(), stream: true)
        let batchPayload = mlx.buildPayload(system: "sys", prompt: "usr", options: .proseDraft(), stream: false)
        XCTAssertEqual(streamPayload["stream"] as? Bool, true)
        XCTAssertNil(batchPayload["stream"])
    }

    func testJSONExtractionTruncationRecoveryAndRewriteRegressionGuard() async throws {
        // 1. Balanced JSON extractor strips leading/trailing chatter while preserving braces inside strings.
        let noisy = "Here is the JSON:\n{\"a\":\"hello } world\",\"b\":{\"c\":1}}\nHope this helps!"
        XCTAssertEqual(ScriptAgent.extractJSONObject(from: noisy), "{\"a\":\"hello } world\",\"b\":{\"c\":1}}")
        XCTAssertFalse(ScriptAgent.isLikelyTruncatedJSON(ScriptAgent.extractJSONObject(from: noisy)))

        let truncated = "{\"schema_version\":\"1.0\",\"shots\":[{\"shot_id\":\"shot_01\",\"frame_count\":121,\"mo"
        XCTAssertTrue(ScriptAgent.isLikelyTruncatedJSON(truncated))
        let diag = ScriptAgent.describeJSONDecodeError(
            ScriptAgentError.invalidShotlistJSON("eof"),
            raw: truncated,
            maxTokens: 3072
        )
        XCTAssertTrue(diag.contains("Truncated mid-JSON"))
        XCTAssertTrue(diag.contains("max_tokens=3072"))

        // 2. End-to-end guard: rewrite regression keeps cleaner draft AND truncated Shot-Compiler auto-bumps maxTokens.
        final class FaultyMockBackend: LLMBackend, @unchecked Sendable {
            let inner = MockLLMBackend(injectSlopOnFirstDraft: false)
            private let lock = NSLock()
            private var rewriteCall = 0
            private var compilerCall = 0
            var compilerMaxTokensSeen: [Int] = []
            var identifier: String { "faulty-mock" }

            func generate(system: String, prompt: String, options: GenerationOptions) async throws -> String {
                // Step 1: Beats
                if prompt.contains("beat visual outline") {
                    return try await inner.generate(system: system, prompt: prompt, options: options)
                }
                // Step 2: Initial narration has 2 slop issues (score 6 > 3), then rewrite pass makes it WORSE (score 18+)!
                if prompt.contains("Turn these beats into tight spoken narration") {
                    return "A heavy truck hits loose gravel fast. Moreover, it is crucial that the tires sink deep into the bed. The ramp slows the rig."
                }
                if prompt.contains("Rewrite the spoken narration") {
                    lock.withLock {
                        rewriteCall += 1
                    }
                    return "VO: **Revised:** [SFX: rumble] In a world where trucks delve into a tapestry of gravel, it is not just rock, but a game-changer."
                }
                // Step 3: Shot-Compiler truncates on attempt 0, succeeds on attempt 1 with bumped maxTokens!
                let idx = lock.withLock { () -> Int in
                    compilerCall += 1
                    compilerMaxTokensSeen.append(options.maxTokens)
                    return compilerCall
                }
                if idx == 1 {
                    return "{\"schema_version\":\"1.0\",\"project_id\":\"rec_test\",\"shots\":[{\"shot_id\":\"s1\",\"mo"
                }
                let valid = try await inner.generate(system: system, prompt: prompt, options: options)
                return valid + "\nDone! All shots compiled."
            }
        }

        let faulty = FaultyMockBackend()
        let agent = ScriptAgent(backend: faulty, sculta: nil, maxRewritePasses: 1, maxRepairPasses: 2)
        let brief = ScriptBrief(projectID: "rec_test", title: "Recovery Test", topic: "Gravel ramp", targetDurationSec: 30.0)
        let output = try await agent.run(brief: brief)

        // Rewrite pass ran, regressed, and ScriptAgent kept the cleaner score-6 draft instead!
        XCTAssertEqual(output.rewritePassesUsed, 1)
        XCTAssertFalse(output.script.contains("**Revised:**"))
        XCTAssertFalse(output.script.contains("tapestry"))
        XCTAssertTrue(output.script.contains("heavy truck hits loose gravel"))

        // Shot-Compiler bumped maxTokens after truncation and recovered cleanly (stripping trailing chatter).
        XCTAssertEqual(faulty.compilerMaxTokensSeen.count, 2)
        XCTAssertGreaterThan(faulty.compilerMaxTokensSeen[1], faulty.compilerMaxTokensSeen[0])
        XCTAssertEqual(output.shotlist.shots.count, 2)
        XCTAssertNotNil(output.shotlist.createdAt)
    }

    func testScultaErrorSummaryAndSyntaxGuideEmbedding() {
        let jsonErr = ScultaResult(
            exitCode: 1,
            stdout: #"{"ok":false,"error":"unknown function 'cube' on line 1"}"#,
            stderr: "",
            hasBooleanApproximate: false,
            intersectingPairs: [],
            disjointPairs: []
        )
        XCTAssertEqual(jsonErr.errorSummary, "unknown function 'cube' on line 1")

        let nestedErr = ScultaResult(
            exitCode: 1,
            stdout: #"{"error":{"message":"unexpected token ';'","line":2}}"#,
            stderr: "",
            hasBooleanApproximate: false,
            intersectingPairs: [],
            disjointPairs: []
        )
        XCTAssertEqual(nestedErr.errorSummary, "unexpected token ';' (line 2)")

        let approxErr = ScultaResult(
            exitCode: 0,
            stdout: "",
            stderr: "",
            hasBooleanApproximate: true,
            intersectingPairs: [],
            disjointPairs: []
        )
        XCTAssertFalse(approxErr.isSuccess)
        XCTAssertTrue(approxErr.errorSummary.contains("boolean_approximate"))

        XCTAssertTrue(ScriptAgent.scultaSyntaxGuide.contains("box(sx, sy, sz)"))
        XCTAssertTrue(ScriptAgent.scultaSyntaxGuide.contains("align_z0"))
        XCTAssertTrue(ScriptAgent.scultaSyntaxGuide.contains("cyl(r, h, segs=32)"))
    }
}



