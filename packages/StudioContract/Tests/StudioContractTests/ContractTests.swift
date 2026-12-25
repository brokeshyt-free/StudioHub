import Foundation
import XCTest
@testable import StudioContract
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class ContractTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioContractTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private var repoRoot: URL {
        // packages/StudioContract/Tests/StudioContractTests/ContractTests.swift -> repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var leaseProbeURL: URL {
        let productsDir = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
        return productsDir.appendingPathComponent("lease-probe")
    }

    func testDecodeGoldenFixtures() throws {
        let examples = repoRoot.appendingPathComponent("schemas/examples", isDirectory: true)

        let ramp = try AtomicIO.readJSON(Shotlist.self, from: examples.appendingPathComponent("shotlist_ramp.v1.json"))
        XCTAssertEqual(ramp.schemaVersion, "1.0")
        XCTAssertEqual(ramp.shots.count, 3)
        XCTAssertEqual(ramp.shots.map(\.motionMode), [.keyframeI2V, .depthVideo, .stillParallax])
        for shot in ramp.shots {
            XCTAssertTrue(Shotlist.validFrameCounts.contains(shot.frameCount))
            XCTAssertEqual((shot.frameCount - 1) % 8, 0)
            XCTAssertEqual((shot.frameCount - 1) % 4, 0)
        }

        let product = try AtomicIO.readJSON(Shotlist.self, from: examples.appendingPathComponent("shotlist_product.v1.json"))
        XCTAssertEqual(product.shots.count, 1)
        XCTAssertEqual(product.shots[0].blockout.camera.lensMM, 85)

        let feedback = try AtomicIO.readJSON(RenderFeedback.self, from: examples.appendingPathComponent("feedback_sample.v1.json"))
        XCTAssertEqual(feedback.reason, .intersecting)

        let report = try AtomicIO.readJSON(RenderReport.self, from: examples.appendingPathComponent("render_report_sample.v1.json"))
        XCTAssertEqual(report.status, .complete)
        XCTAssertEqual(report.shots.first?.status, .ok)
    }

    func testSnapFrameCount() {
        XCTAssertEqual(Shotlist.snapFrameCount(durationSec: 2.0, fps: 24), 49)
        XCTAssertEqual(Shotlist.snapFrameCount(durationSec: 3.0, fps: 24), 73)
        XCTAssertEqual(Shotlist.snapFrameCount(durationSec: 4.0, fps: 24), 97)
        XCTAssertEqual(Shotlist.snapFrameCount(durationSec: 5.0, fps: 24), 121)
        XCTAssertEqual(Shotlist.snapFrameCount(durationSec: 10.0, fps: 24), 121)
    }

    func testLeaseMutualExclusionAndStaleHeartbeat() throws {
        let leaseURL = tempDir.appendingPathComponent("gpu.lease.json")
        let manager = LeaseManager(leaseURL: leaseURL, staleAfter: 10.0)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        let first = try manager.acquire(owner: .shakespeareWorker, projectID: "demo", pid: getpid(), now: t0)
        XCTAssertEqual(first.owner, .shakespeareWorker)

        XCTAssertThrowsError(
            try manager.acquire(owner: .videoWorker, projectID: "demo", pid: getpid(), now: t0.addingTimeInterval(2))
        ) { error in
            guard case LeaseError.busy = error else {
                return XCTFail("Expected LeaseError.busy, got \(error)")
            }
        }

        // Reject invalid memory cap > 44 GB.
        XCTAssertThrowsError(
            try manager.acquire(owner: .shakespeareWorker, projectID: "demo", memoryCapGB: 46.0, pid: getpid(), now: t0)
        )

        // After staleAfter elapses, video-worker takes over cleanly (up to 44 GB).
        let takeover = try manager.acquire(owner: .videoWorker, projectID: "demo", memoryCapGB: 44.0, pid: getpid(), now: t0.addingTimeInterval(15))
        XCTAssertEqual(takeover.owner, .videoWorker)
        XCTAssertEqual(takeover.memoryCapGB, 44.0)

        try manager.release(owner: .videoWorker, pid: getpid())
        XCTAssertNil(try manager.currentLease())
    }

    func testSettingsRoundTripAndClamping() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("studio-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.v1.json")

        var settings = StudioSettings(appearance: .dark, glassTint: .clear, pauseArtDuringAI: false, ramCapGB: 60)
        XCTAssertEqual(settings.ramCapGB, 44)
        XCTAssertEqual(settings.requiredWiredLimitMB, 45056)
        settings.stages.script.mode = .cloud
        XCTAssertEqual(settings.effectiveModeLabel, "Hybrid")

        try settings.save(to: url, notify: false)
        let loaded = StudioSettings.load(from: url)
        XCTAssertEqual(loaded, settings)

        var presetTest = StudioSettings()
        presetTest.applyPreset(.hybrid)
        XCTAssertEqual(presetTest.stages.script.mode, .cloud)
        XCTAssertEqual(presetTest.stages.texture.mode, .local)
        XCTAssertEqual(presetTest.stages.video.mode, .cloud)
        XCTAssertEqual(presetTest.effectivePreset, .hybrid)
        XCTAssertEqual(presetTest.stageSummary, "Cloud Script · Local Texture · Cloud Video")
        XCTAssertEqual(StudioModelCatalog.requiredEnvKey(forProvider: "openrouter"), "OPENROUTER_API_KEY")
        XCTAssertEqual(StudioModelCatalog.requiredEnvKey(forProvider: "fal"), "FAL_KEY")

        presetTest.toggleFavoriteStyle("blueprint_cad")
        XCTAssertEqual(presetTest.favoriteStyles.first, "blueprint_cad")
        presetTest.toggleFavoriteStyle("blueprint_cad")
        XCTAssertFalse(presetTest.favoriteStyles.contains("blueprint_cad"))
    }

    func testStyleCatalogFavoritesAndCommunityImport() throws {
        let builtIn = StudioStyleCatalog.builtIn
        XCTAssertEqual(builtIn.count, 30)
        XCTAssertEqual(Set(builtIn.map(\.id)).count, 30, "Built-in style IDs must be unique")
        XCTAssertEqual(Set(builtIn.map(\.name)).count, 30, "Built-in style names must be unique")
        XCTAssertNotNil(StudioStyleCatalog.resolve(id: "stickman_colored"))

        let stick = try XCTUnwrap(builtIn.first(where: { $0.id == "stickman_colored" }))
        XCTAssertEqual(stick.preferredPass, .lineart)
        let merged = stick.applyToSurfacePrompt("red semi truck")
        XCTAssertTrue(merged.hasPrefix("red semi truck,"))
        XCTAssertTrue(stick.applyToMotionPrompt("pan left").contains("pan left"))
        XCTAssertTrue(stick.applyNegativePrompt("blur").contains("blur"))

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("studio-styles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        // Community sdxl_prompt_styler / Fooocus format
        let communityJSON = """
        [
          { "name": "Retro Manga Test", "prompt": "manga ink {prompt}, crisp halftone", "negative_prompt": "color" }
        ]
        """
        try communityJSON.write(to: tmp.appendingPathComponent("community.json"), atomically: true, encoding: .utf8)

        // Native style.v1.json override
        let customPack = StylePack(
            id: "my_custom_look",
            name: "My Custom Look",
            category: .custom,
            surfaceTemplate: "{prompt}, custom oil look",
            preferredPass: .depth
        )
        try AtomicIO.writeJSON(customPack, to: tmp.appendingPathComponent("custom.json"))

        let all = StudioStyleCatalog.loadAll(customDirectory: tmp)
        XCTAssertEqual(all.count, 32)
        let imported = try XCTUnwrap(all.first(where: { $0.id == "retro_manga_test" }))
        XCTAssertEqual(imported.preferredPass, .lineart)
        XCTAssertTrue(imported.isCustom)
        XCTAssertNotNil(all.first(where: { $0.id == "my_custom_look" && $0.isCustom }))
    }

    func testWakeURLBuilder() {
        XCTAssertEqual(
            WakeSignal.url(for: .hub, projectID: "ramp")?.absoluteString,
            "brokesh-studiohub://open?project=ramp"
        )
        XCTAssertEqual(
            WakeSignal.url(for: .render, projectID: "ramp")?.absoluteString,
            "brokesh-renderagent://run?project=ramp"
        )
        XCTAssertEqual(
            WakeSignal.url(for: .shakespeare, projectID: "ramp")?.absoluteString,
            "brokesh-shakespeare://open?project=ramp"
        )
    }

    func testGenerationAndRenderOptionPresets() throws {
        let prose = GenerationOptions.proseDraft(promptCacheKey: "style_v1")
        XCTAssertTrue(prose.antislopEnabled)
        XCTAssertGreaterThan(prose.dryMultiplier, 0.0)
        XCTAssertNil(prose.gbnfGrammar)
        XCTAssertEqual(prose.kvBits, 8)
        XCTAssertEqual(prose.maxContextTokens, 16_384)

        let compiler = GenerationOptions.shotCompiler(grammar: "root ::= \"ok\"")
        XCTAssertFalse(compiler.antislopEnabled)
        XCTAssertEqual(compiler.dryMultiplier, 0.0)
        XCTAssertEqual(compiler.gbnfGrammar, "root ::= \"ok\"")
        XCTAssertLessThanOrEqual(compiler.temperature, 0.2)

        let roundTripURL = tempDir.appendingPathComponent("opts.json")
        try AtomicIO.writeJSON(compiler, to: roundTripURL)
        let decoded = try AtomicIO.readJSON(GenerationOptions.self, from: roundTripURL)
        XCTAssertEqual(decoded, compiler)

        let videoOpts = VideoRenderOptions()
        XCTAssertTrue(videoOpts.useQlipMLX)
        XCTAssertFalse(videoOpts.enableNAG, "the experimental avoid prompt is off unless switched on")
        XCTAssertTrue(videoOpts.evictTextEncoder)
        XCTAssertFalse(videoOpts.useSingleExpertLoRA)

        let paths = StudioPaths(appSupportRoot: tempDir, projectsRoot: tempDir)
        XCTAssertEqual(paths.scultaGrammarFile.lastPathComponent, "sculta.gbnf")
    }

    func testTwentyConsecutiveProcessHandoffs() throws {
        let leaseURL = tempDir.appendingPathComponent("handoff.lease.json")
        for i in 0..<20 {
            let owner = (i % 2 == 0) ? "shakespeare-worker" : "video-worker"
            let proc = Process()
            proc.executableURL = leaseProbeURL
            proc.arguments = ["--lease", leaseURL.path, "--owner", owner, "--project", "demo", "--hold-ms", "5"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0, "Handoff \(i) (\(owner)) failed")
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTAssertTrue(out.contains("ACQUIRED") && out.contains("RELEASED"), "Unexpected output: \(out)")
        }
        let manager = LeaseManager(leaseURL: leaseURL)
        XCTAssertNil(try manager.currentLease())
    }

    func testKillNineCrashRecoveryAndConcurrentBusy() throws {
        let leaseURL = tempDir.appendingPathComponent("crash.lease.json")
        let holder = Process()
        holder.executableURL = leaseProbeURL
        holder.arguments = ["--lease", leaseURL.path, "--owner", "shakespeare-worker", "--project", "demo", "--sleep-forever"]
        let outPipe = Pipe()
        holder.standardOutput = outPipe
        try holder.run()

        // Wait until holder prints ACQUIRED.
        let line = waitForLine(pipe: outPipe, timeoutSec: 3.0)
        XCTAssertTrue(line.hasPrefix("ACQUIRED"), "Holder did not acquire lease: \(line)")

        // While holder is alive, a second process must be rejected as BUSY.
        let challenger = Process()
        challenger.executableURL = leaseProbeURL
        challenger.arguments = ["--lease", leaseURL.path, "--owner", "video-worker", "--project", "demo"]
        let cPipe = Pipe()
        challenger.standardOutput = cPipe
        try challenger.run()
        challenger.waitUntilExit()
        XCTAssertEqual(challenger.terminationStatus, 1)
        let cOut = String(data: cPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertTrue(cOut.hasPrefix("BUSY"), "Expected BUSY, got: \(cOut)")

        // Kill holder with SIGKILL and confirm recovery in < 2 s.
        let start = Date()
        kill(holder.processIdentifier, SIGKILL)
        holder.waitUntilExit()

        let manager = LeaseManager(leaseURL: leaseURL, staleAfter: 60.0)
        let recovered = try manager.acquire(owner: .videoWorker, projectID: "demo")
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(recovered.owner, .videoWorker)
        XCTAssertLessThan(elapsed, 2.0)
        try manager.release(owner: .videoWorker)
    }

    private func waitForLine(pipe: Pipe, timeoutSec: TimeInterval) -> String {
        let handle = pipe.fileHandleForReading
        let deadline = Date().addingTimeInterval(timeoutSec)
        var buffer = Data()
        while Date() < deadline {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            if let str = String(data: buffer, encoding: .utf8), str.contains("\n") {
                return str.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return String(data: buffer, encoding: .utf8) ?? ""
    }

    func testReviewReportSignatureAndSettingsBackwardsCompat() throws {
        let v1 = ShotReviewVerdict(shotID: "sc01_sh02", passed: false, score: 3, source: .deterministic, reason: .blackFrame, details: "dark")
        let v2 = ShotReviewVerdict(shotID: "sc01_sh01", passed: false, score: 4, source: .vlm, reason: .wrongStyle, details: "mismatch")
        let v3 = ShotReviewVerdict(shotID: "sc01_sh03", passed: true, score: 9, source: .deterministic, details: "ok")
        let rA = ReviewReport(projectID: "p1", round: 1, passed: false, averageScore: 5.33, shots: [v1, v2, v3])
        let rB = ReviewReport(projectID: "p1", round: 2, passed: false, averageScore: 5.33, shots: [v2, v3, v1])
        XCTAssertEqual(rA.passedCount, 1)
        XCTAssertEqual(rA.failedShots.count, 2)
        XCTAssertEqual(rA.failureSignature, rB.failureSignature)
        XCTAssertEqual(rA.failureSignature, "sc01_sh01:wrong_style,sc01_sh02:black_frame")

        let fullData = try AtomicIO.makeEncoder().encode(StudioSettings())
        var rawObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: fullData) as? [String: Any])
        rawObj.removeValue(forKey: "review")
        let legacyJSON = try JSONSerialization.data(withJSONObject: rawObj)
        let decoded = try AtomicIO.makeDecoder().decode(StudioSettings.self, from: legacyJSON)
        XCTAssertTrue(decoded.review.autoReview)
        XCTAssertEqual(decoded.review.maxRounds, 3)
        XCTAssertEqual(decoded.review.minScore, 7)
        XCTAssertFalse(decoded.review.vlmReviewEnabled)

        let clampedJSON = Data("{\"max_rounds\":99,\"min_score\":0}".utf8)
        let clamped = try JSONDecoder().decode(ReviewSettings.self, from: clampedJSON)
        XCTAssertEqual(clamped.maxRounds, 10)
        XCTAssertEqual(clamped.minScore, 1)
    }

    func testLeaseManagerCurrentLiveLeaseFiltersDeadAndStale() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("lease-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let leaseURL = tmp.appendingPathComponent("gpu.lease.json")
        let manager = LeaseManager(leaseURL: leaseURL, staleAfter: 10.0)

        let active = try manager.acquire(owner: .videoWorker, projectID: "demo")
        XCTAssertFalse(manager.isStaleOrDead(active))
        XCTAssertTrue(manager.isStaleOrDead(active, now: active.heartbeatAt.addingTimeInterval(30.0)))
        XCTAssertNotNil(try manager.currentLiveLease())

        var dead = active
        dead.pid = 999_999
        try AtomicIO.writeJSON(dead, to: leaseURL)
        XCTAssertTrue(manager.isStaleOrDead(dead))
        XCTAssertNil(try manager.currentLiveLease())
    }

    func testStylePackApplyToSurfacePromptIsIdempotent() throws {
        let style = try XCTUnwrap(StudioStyleCatalog.builtIn.first)
        let once = style.applyToSurfacePrompt("a weathered steel cube on gravel")
        let twice = style.applyToSurfacePrompt(once)
        XCTAssertEqual(once, twice, "applyToSurfacePrompt must be idempotent when called repeatedly")
    }

    func testAudioSettingsDefaultsSuppressionAndClamping() throws {
        let defaults = AudioSettings()
        XCTAssertEqual(defaults.provider, .off)
        XCTAssertFalse(defaults.videoModelAudio)
        XCTAssertFalse(defaults.effectiveVideoModelAudio)
        XCTAssertEqual(VideoRenderOptions().generateAudio, false)

        // Enabling ElevenLabs must force effectiveVideoModelAudio to false even if videoModelAudio was true.
        let bothOn = AudioSettings(provider: .elevenlabs, videoModelAudio: true)
        XCTAssertTrue(bothOn.isElevenLabsEnabled)
        XCTAssertFalse(bothOn.effectiveVideoModelAudio)

        let nativeOnly = AudioSettings(provider: .off, videoModelAudio: true)
        XCTAssertTrue(nativeOnly.effectiveVideoModelAudio)

        let clampedJSON = Data("{\"speed\":3.0,\"stability\":-1.0,\"similarity_boost\":2.0,\"style\":5.0,\"voice_id\":\"\"}".utf8)
        let clamped = try JSONDecoder().decode(AudioSettings.self, from: clampedJSON)
        XCTAssertEqual(clamped.speed, 1.2)
        XCTAssertEqual(clamped.stability, 0.0)
        XCTAssertEqual(clamped.similarityBoost, 1.0)
        XCTAssertEqual(clamped.style, 1.0)
        XCTAssertEqual(clamped.voiceID, "JBFqnCBsd6RMkjVDRZzb")

        let fullData = try AtomicIO.makeEncoder().encode(StudioSettings())
        var rawObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: fullData) as? [String: Any])
        rawObj.removeValue(forKey: "audio")
        let legacyDecoded = try AtomicIO.makeDecoder().decode(StudioSettings.self, from: JSONSerialization.data(withJSONObject: rawObj))
        XCTAssertEqual(legacyDecoded.audio.provider, .off)
        XCTAssertFalse(legacyDecoded.audio.effectiveVideoModelAudio)

        XCTAssertEqual(StudioModelCatalog.requiredEnvKey(forProvider: "elevenlabs"), "ELEVENLABS_API_KEY")
        XCTAssertTrue(StudioModelCatalog.apiKeyNames.contains(where: { $0.env == "ELEVENLABS_API_KEY" }))
    }

    func testAll30BuiltInStylesAndCustomDropInLoader() throws {
        let builtIn = StudioStyleCatalog.builtIn
        XCTAssertEqual(builtIn.count, 30)
        XCTAssertEqual(Set(builtIn.map(\.id)).count, 30, "All 30 built-in style IDs must be unique")
        for s in builtIn {
            XCTAssertFalse(s.name.isEmpty)
            XCTAssertFalse(s.surfaceTemplate.isEmpty)
            XCTAssertGreaterThanOrEqual(s.depthWeight, 0)
            XCTAssertLessThanOrEqual(s.depthWeight, 2)
            XCTAssertGreaterThanOrEqual(s.lineartWeight, 0)
            XCTAssertLessThanOrEqual(s.lineartWeight, 2)
        }
        XCTAssertTrue(builtIn.contains(where: { $0.id == "stickman_colored" }))

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("styles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let customStyle = """
        {
          "schema_version": "style.v1",
          "id": "custom_blueprint_test",
          "name": "Custom Blueprint",
          "category": "custom",
          "writing_tone": "Ultra-crisp CAD breakdown.",
          "director_rules": "Show orthographic cross sections.",
          "surface_template": "{prompt}, crisp cyan blueprint technical drawing",
          "negative_prompt": "photo",
          "preferred_pass": "lineart",
          "default_fps": 30
        }
        """
        try customStyle.write(to: tmp.appendingPathComponent("custom.json"), atomically: true, encoding: .utf8)

        let communityArray = """
        [
          { "name": "Community Neon Ink", "prompt": "{prompt}, neon ink outlines", "negative_prompt": "blurry" }
        ]
        """
        try communityArray.write(to: tmp.appendingPathComponent("community.json"), atomically: true, encoding: .utf8)

        let loaded = StudioStyleCatalog.loadAll(customDirectory: tmp)
        XCTAssertGreaterThanOrEqual(loaded.count, 32)
        let foundCustom = try XCTUnwrap(StudioStyleCatalog.resolve(id: "custom_blueprint_test", customDirectory: tmp))
        XCTAssertTrue(foundCustom.isCustom)
        XCTAssertEqual(foundCustom.defaultFPS, 30)
        XCTAssertEqual(foundCustom.preferredPass, .lineart)
        XCTAssertNotNil(loaded.first(where: { $0.name == "Community Neon Ink" && $0.isCustom }))
    }

    func testExecutionPresetsLocalHybridCloud() {
        var s = StudioSettings()
        s.applyPreset(.local)
        XCTAssertEqual(s.effectivePreset, .local)
        XCTAssertEqual(s.stages.script.mode, .local)
        XCTAssertEqual(s.stages.texture.mode, .local)
        XCTAssertEqual(s.stages.video.mode, .local)

        s.applyPreset(.hybrid)
        XCTAssertEqual(s.effectivePreset, .hybrid)
        XCTAssertEqual(s.stages.script.mode, .cloud)
        XCTAssertEqual(s.stages.texture.mode, .local)
        XCTAssertEqual(s.stages.video.mode, .cloud)

        s.applyPreset(.cloud)
        XCTAssertEqual(s.effectivePreset, .cloud)
        XCTAssertEqual(s.stages.script.mode, .cloud)
        XCTAssertEqual(s.stages.texture.mode, .cloud)
        XCTAssertEqual(s.stages.video.mode, .cloud)
    }

    func testModelFilterEvaluatorStrictSuperiorityGate() {
        let existing = StudioModelCatalog.scriptModels
        let candidates: [ModelCatalogEntry] = [
            // 1. New #1 Accuracy (fits 44 GB) -> ACCEPT (.accuracy)
            ModelCatalogEntry(id: "mlx-community/Qwen4-35B-A3B-oQ6e-mtp", name: "Qwen4 oQ6e", estRAMGB: 41, note: "6-bit", runtimeHint: "mlx-vlm", accuracyScore: 96.0, efficiencyScore: 84.0),
            // 2. New #1 Efficiency with accuracy >= median (88) -> ACCEPT (.efficiency)
            ModelCatalogEntry(id: "mlx-community/gemma-4-26B-A4B-it-qat-OptiQ-4bit", name: "Gemma 4 OptiQ", estRAMGB: 16, note: "4-bit QAT", runtimeHint: "mlx-vlm", accuracyScore: 90.0, efficiencyScore: 95.5),
            // 3. Tiny weak model: huge efficiency (99) but accuracy 72 < median -> REJECT!
            ModelCatalogEntry(id: "mlx-community/TinyJunk-1B-4bit", name: "TinyJunk 1B", estRAMGB: 2, note: "tiny", runtimeHint: "mlx-lm", accuracyScore: 72.0, efficiencyScore: 99.0),
            // 4. Dominated middle-of-pack model (89, 85) dominated by Qwen4-4bit (92, 88) -> REJECT!
            ModelCatalogEntry(id: "mlx-community/MidModel-24B-4bit", name: "MidModel", estRAMGB: 18, note: "mid", runtimeHint: "mlx-lm", accuracyScore: 89.0, efficiencyScore: 85.0),
            // 5. Over 44 GB RAM ceiling even with 99 accuracy -> REJECT!
            ModelCatalogEntry(id: "mlx-community/Giant-120B-8bit", name: "Giant 120B", estRAMGB: 132, note: "too big", runtimeHint: "mlx-lm", accuracyScore: 99.0, efficiencyScore: 70.0),
            // 6. Duplicate existing ID -> REJECT!
            ModelCatalogEntry(id: "mlx-community/Qwen4-35B-A3B-4bit", name: "Dup", estRAMGB: 34, note: "dup", runtimeHint: "mlx-vlm", accuracyScore: 99.0, efficiencyScore: 99.0)
        ]

        let result = ModelFilterEvaluator.selectSuperiorLocalModels(
            candidates: candidates,
            existing: existing,
            field: .scriptLocal,
            maxRAMGB: 44
        )
        let appendedIDs = result.appended.map(\.id)
        XCTAssertEqual(appendedIDs.count, 2)
        XCTAssertTrue(appendedIDs.contains("mlx-community/Qwen4-35B-A3B-oQ6e-mtp"))
        XCTAssertTrue(appendedIDs.contains("mlx-community/gemma-4-26B-A4B-it-qat-OptiQ-4bit"))
        XCTAssertEqual(result.appended.first(where: { $0.id.contains("oQ6e") })?.upgradeReason, .accuracy)
        XCTAssertEqual(result.appended.first(where: { $0.id.contains("gemma-4-26B") })?.upgradeReason, .efficiency)
        XCTAssertEqual(result.rejected.count, 4)
        XCTAssertFalse(appendedIDs.contains("mlx-community/TinyJunk-1B-4bit"))
        XCTAssertFalse(appendedIDs.contains("mlx-community/Giant-120B-8bit"))
    }

    func testModelCatalogParsersAndCachePersistenceIdempotency() async throws {
        // 1. OpenRouter live parser filters out :free and unknown families, keeps superior verified upgrades.
        let openRouterJSON = """
        {
          "data": [
            {
              "id": "anthropic/claude-sonnet-5.5",
              "name": "Anthropic: Claude Sonnet 5.5",
              "context_length": 1000000,
              "pricing": { "prompt": "0.000003", "completion": "0.000015" },
              "architecture": { "modality": "text+image->text" },
              "supported_parameters": ["structured_outputs", "response_format"]
            },
            {
              "id": "deepseek/deepseek-v4.1-flash-1214",
              "name": "DeepSeek: DeepSeek V4.1 Flash 1214",
              "context_length": 131072,
              "pricing": { "prompt": "0.00000006", "completion": "0.00000014" },
              "architecture": { "modality": "text->text" },
              "supported_parameters": ["structured_outputs"]
            },
            {
              "id": "random/unverified-chat-7b",
              "name": "Random Chat 7B",
              "context_length": 65536,
              "pricing": { "prompt": "0.00000001", "completion": "0.00000001" },
              "architecture": { "modality": "text->text" },
              "supported_parameters": []
            },
            {
              "id": "anthropic/claude-sonnet-5.5:free",
              "name": "Free variant",
              "context_length": 1000000,
              "pricing": { "prompt": "0", "completion": "0" }
            }
          ]
        }
        """
        let orParsed = ModelCatalogUpdater.parseOpenRouterModels(data: Data(openRouterJSON.utf8))
        XCTAssertEqual(orParsed.script.count, 2)
        XCTAssertEqual(orParsed.vlm.count, 1)
        let orFiltered = ModelFilterEvaluator.selectSuperiorCloudModels(
            candidates: orParsed.script,
            existing: StudioModelCatalog.cloudScriptModels,
            field: .scriptCloud
        )
        XCTAssertEqual(orFiltered.appended.count, 2)
        XCTAssertTrue(orFiltered.appended.contains(where: { $0.id == "anthropic/claude-sonnet-5.5" && $0.upgradeReason == .accuracy }))
        XCTAssertTrue(orFiltered.appended.contains(where: { $0.id == "deepseek/deepseek-v4.1-flash-1214" && $0.upgradeReason == .efficiency }))

        // 2. Hugging Face mlx-community parser extracts RAM/MoE/MTP and rejects ASR + >44 GB models.
        let hfJSON = """
        [
          { "id": "mlx-community/Qwen4-35B-A3B-oQ4e-mtp", "downloads": 137000, "likes": 526, "pipeline_tag": "image-text-to-text", "tags": ["mlx"] },
          { "id": "mlx-community/Qwen4-35B-A3B-oQ6e-mtp", "downloads": 37500, "likes": 49, "pipeline_tag": "image-text-to-text", "tags": ["mlx"] },
          { "id": "mlx-community/Qwen3-ASR-1.7B-8bit", "downloads": 25000, "likes": 40, "pipeline_tag": "automatic-speech-recognition" },
          { "id": "mlx-community/Qwen4-110B-8bit", "downloads": 5000, "likes": 30, "pipeline_tag": "text-generation" }
        ]
        """
        let hfParsed = ModelCatalogUpdater.parseHuggingFaceModels(data: Data(hfJSON.utf8))
        let hfFiltered = ModelFilterEvaluator.selectSuperiorLocalModels(
            candidates: hfParsed.script,
            existing: StudioModelCatalog.scriptModels,
            field: .scriptLocal,
            maxRAMGB: 44
        )
        XCTAssertTrue(hfFiltered.appended.contains(where: { $0.id == "mlx-community/Qwen4-35B-A3B-oQ6e-mtp" }))
        XCTAssertFalse(hfFiltered.appended.contains(where: { $0.id.contains("ASR") || $0.id.contains("110B") }))

        // 3. ElevenLabs parser appends v4 & v4 Turbo while ignoring non-TTS models.
        let elJSON = """
        [
          { "model_id": "eleven_v4", "name": "Eleven v4", "can_do_text_to_speech": true, "languages": [{}, {}], "description": "Flagship expressive TTS" },
          { "model_id": "eleven_v4_turbo", "name": "Eleven v4 Turbo", "can_do_text_to_speech": true, "languages": [{}, {}], "token_cost_factor": 0.5 },
          { "model_id": "eleven_english_sts_v2", "name": "Speech to Speech", "can_do_text_to_speech": false }
        ]
        """
        let elParsed = ModelCatalogUpdater.parseElevenLabsModels(data: Data(elJSON.utf8))
        let elFiltered = ModelFilterEvaluator.selectSuperiorAudioModels(
            candidates: elParsed,
            existing: AudioSettings.presetModelEntries
        )
        XCTAssertEqual(Set(elFiltered.appended.map(\.id)), Set(["eleven_v4", "eleven_v4_turbo"]))

        // 4. Local file:// feed refresh + atomic persistence + 2nd refresh idempotency (0 duplicates).
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let feedJSON = """
        {
          "schema_version": "model_catalog.v1",
          "updated_at": "2026-12-19T00:00:00Z",
          "texture_cloud": [
            {
              "id": "fal-ai/z-image/turbo/controlnet",
              "provider": "fal",
              "name": "Z-Image Turbo ControlNet",
              "price_note": "$0.0065 /MP",
              "note": "Fast depth/canny ControlNet",
              "accuracy_score": 89.5,
              "efficiency_score": 96.5
            }
          ],
          "video_cloud": [
            {
              "id": "fal-ai/kling-video/o3/pro/image-to-video",
              "provider": "fal",
              "name": "Kling O3 Pro (I2V)",
              "price_note": "$0.112/s (audio off)",
              "note": "High motion fidelity, native audio off",
              "accuracy_score": 95.5,
              "efficiency_score": 82.0
            }
          ]
        }
        """
        let feedURL = tmp.appendingPathComponent("feed.json")
        try feedJSON.write(to: feedURL, atomically: true, encoding: .utf8)

        let updater = ModelCatalogUpdater()
        let first = await updater.refresh(scope: .textureCloud, existingCache: DiscoveredCatalogCache(), feedURLOverride: feedURL)
        XCTAssertEqual(first.appendedCount, 1)
        XCTAssertTrue(first.updatedCache.mergedCloudTextureModels().contains(where: { $0.id == "fal-ai/z-image/turbo/controlnet" }))

        let cacheURL = tmp.appendingPathComponent("catalog_cache.v1.json")
        try first.updatedCache.save(to: cacheURL, notify: false)
        let reloaded = DiscoveredCatalogCache.load(from: cacheURL)
        XCTAssertEqual(reloaded.appendedTextureCloud.count, 1)

        // Second refresh against identical feed must append 0 duplicates, and checkedCount == appendedCount + rejectedCount.
        let second = await updater.refresh(scope: .textureCloud, existingCache: reloaded, feedURLOverride: feedURL)
        XCTAssertEqual(second.appendedCount, 0)
        XCTAssertEqual(second.checkedCount, second.appendedCount + second.rejectedCount)
        XCTAssertEqual(second.updatedCache.mergedCloudTextureModels().count, reloaded.mergedCloudTextureModels().count)

        // 5. Eleven v4 effectiveSpeed locks WPM to 1.0x while v2/Flash preserve user speed.
        let v4 = AudioSettings(provider: .elevenlabs, modelID: "eleven_v4", speed: 1.2)
        let v4Turbo = AudioSettings(provider: .elevenlabs, modelID: "eleven_v4_turbo", speed: 0.8)
        let v2 = AudioSettings(provider: .elevenlabs, modelID: "eleven_multilingual_v2", speed: 1.15)
        XCTAssertTrue(v4.isElevenV4)
        XCTAssertTrue(v4Turbo.isElevenV4)
        XCTAssertFalse(v2.isElevenV4)
        XCTAssertEqual(v4.effectiveSpeed, 1.0, accuracy: 0.001)
        XCTAssertEqual(v4Turbo.effectiveSpeed, 1.0, accuracy: 0.001)
        XCTAssertEqual(v2.effectiveSpeed, 1.15, accuracy: 0.001)

        // 6. StudioSettings auto_refresh_models persists cleanly and defaults true when omitted in legacy files.
        var customSettings = StudioSettings(autoRefreshModels: false)
        let settingsURL = tmp.appendingPathComponent("settings.v1.json")
        try customSettings.save(to: settingsURL, notify: false)
        XCTAssertFalse(StudioSettings.load(from: settingsURL).autoRefreshModels)
        customSettings.autoRefreshModels = true
        try customSettings.save(to: settingsURL, notify: false)
        XCTAssertTrue(StudioSettings.load(from: settingsURL).autoRefreshModels)
    }

    func testModelComboRecommenderMemoryCapSweepAndBlockStreamer() {
        // Sweep every practical Apple Silicon RAM tier from 20 GB to 44 GB:
        // every local stage MUST strictly obey estRAM <= ramCapGB.
        for cap in [20, 24, 30, 36, 40, 44] {
            let input = ModelRecommendationInput(
                userRequest: "Explain how a mechanical differential gear works",
                ramCapGB: cap,
                preset: .local,
                balancePreference: .balanced
            )
            let rec = ModelComboRecommender.recommend(input: input)
            XCTAssertTrue(rec.fitsWithinRAMCap, "Cap \(cap) GB should fit cleanly")
            XCTAssertLessThanOrEqual(rec.peakRAMGB, cap, "Peak RAM exceeded \(cap) GB cap")
            XCTAssertLessThanOrEqual(rec.script.effectiveRAMGB, cap)
            XCTAssertLessThanOrEqual(rec.texture.effectiveRAMGB, cap)
            XCTAssertLessThanOrEqual(rec.video.effectiveRAMGB, cap)
            XCTAssertGreaterThan(rec.overallBalanceScore, 75.0)
            // Only local routes that really work today are offered.
            XCTAssertTrue(StudioModelCatalog.isWiredLocalTextureModel(rec.texture.modelID), "Cap \(cap): \(rec.texture.modelID)")
            XCTAssertEqual(rec.video.modelID, StudioModelCatalog.stillZoomVideoModelID, "Cap \(cap)")
            XCTAssertEqual(rec.video.effectiveRAMGB, 0)
        }

        // At 16 GB everything that is offered today fits: the zoom route needs no video AI.
        let tightWired = ModelComboRecommender.recommend(input: ModelRecommendationInput(
            userRequest: "Quick product showcase",
            ramCapGB: 16,
            preset: .local
        ))
        XCTAssertTrue(tightWired.fitsWithinRAMCap)
        XCTAssertEqual(tightWired.texture.modelID, "flux1-depth-canny-4bit")
        XCTAssertEqual(tightWired.video.modelID, StudioModelCatalog.stillZoomVideoModelID)

        // Scoring the full built-in catalog (including models that are not wired up yet):
        // at 16 GB local, script & texture fit, while smallest built-in local video (18 GB) flags Hybrid tip.
        let tight = ModelComboRecommender.recommend(input: ModelRecommendationInput(
            userRequest: "Quick product showcase",
            ramCapGB: 16,
            preset: .local,
            includeUnwiredLocalModels: true
        ))
        XCTAssertTrue(tight.script.fitsRAMCap)
        XCTAssertTrue(tight.texture.fitsRAMCap)
        XCTAssertFalse(tight.video.fitsRAMCap)
        XCTAssertFalse(tight.fitsWithinRAMCap)
        XCTAssertEqual(tight.recommendedAlternativePreset, .hybrid)
        XCTAssertNotNil(tight.hybridUpgradeHint)

        // Enabling BlockStreamer drops LTX-2.5 effective RAM from 36 GB -> 30 GB, fitting a 30 GB cap!
        let cinematic30 = ModelComboRecommender.recommend(input: ModelRecommendationInput(
            userRequest: "Cinematic 35mm photorealistic hero film shot at golden hour",
            ramCapGB: 30,
            preset: .local,
            balancePreference: .accuracy,
            blockStreamerEnabled: true,
            includeUnwiredLocalModels: true
        ))
        XCTAssertTrue(cinematic30.fitsWithinRAMCap)
        XCTAssertEqual(cinematic30.video.modelID, "ltx2.5")
        XCTAssertEqual(cinematic30.video.effectiveRAMGB, 30)
    }

    func testModelComboRecommenderRequestIntentAndRefreshedCatalog() throws {
        // Load curated benchmark feed (catalog/latest_models.v1.json) offline & deterministically through ModelFilterEvaluator.
        let feedURL = repoRoot.appendingPathComponent("catalog/latest_models.v1.json")
        let feed = try AtomicIO.readJSON(ModelCatalogFeed.self, from: feedURL)
        let cache = DiscoveredCatalogCache(
            appendedScriptLocal: ModelFilterEvaluator.selectSuperiorLocalModels(candidates: feed.scriptLocal, existing: StudioModelCatalog.scriptModels, field: .scriptLocal).appended,
            appendedTextureLocal: ModelFilterEvaluator.selectSuperiorLocalModels(candidates: feed.textureLocal, existing: StudioModelCatalog.textureModels, field: .textureLocal).appended,
            appendedVideoLocal: ModelFilterEvaluator.selectSuperiorLocalModels(candidates: feed.videoLocal, existing: StudioModelCatalog.videoModels, field: .videoLocal).appended,
            appendedScriptCloud: ModelFilterEvaluator.selectSuperiorCloudModels(candidates: feed.scriptCloud, existing: StudioModelCatalog.cloudScriptModels, field: .scriptCloud).appended,
            appendedTextureCloud: ModelFilterEvaluator.selectSuperiorCloudModels(candidates: feed.textureCloud, existing: StudioModelCatalog.cloudTextureModels, field: .textureCloud).appended,
            appendedVideoCloud: ModelFilterEvaluator.selectSuperiorCloudModels(candidates: feed.videoCloud, existing: StudioModelCatalog.cloudVideoModels, field: .videoCloud).appended,
            appendedVLMCritic: ModelFilterEvaluator.selectSuperiorCloudModels(candidates: feed.vlmCritic, existing: StudioModelCatalog.vlmCriticModels, field: .vlmCritic).appended,
            appendedAudioModels: ModelFilterEvaluator.selectSuperiorAudioModels(candidates: feed.audioElevenLabs, existing: AudioSettings.presetModelEntries).appended
        )
        XCTAssertGreaterThanOrEqual(cache.totalAppendedCount, 10)

        // 1. Fast 10-minute explainer in Cloud -> efficiency-biased, selects DeepSeek V4.1 Flash + Z-Image + Eleven v4 Turbo.
        let fastLong = ModelComboRecommender.recommend(
            input: ModelRecommendationInput(
                userRequest: "Fast lightweight 10-minute YouTube tutorial explainer on a budget",
                ramCapGB: 30,
                preset: .cloud,
                durationSec: 600,
                elevenLabsEnabled: true,
                vlmReviewEnabled: true
            ),
            catalog: cache
        )
        XCTAssertEqual(fastLong.intent, .fastDraft)
        XCTAssertGreaterThan(fastLong.efficiencyWeight, fastLong.accuracyWeight)
        XCTAssertEqual(fastLong.script.modelID, "deepseek/deepseek-v4.1-flash-1214")
        XCTAssertEqual(fastLong.texture.modelID, "fal-ai/z-image/turbo/controlnet")
        XCTAssertEqual(fastLong.audio.modelID, "eleven_v4_turbo")
        XCTAssertEqual(fastLong.vlmCritic.modelID, "google/gemini-4-hydrogen")
        XCTAssertEqual(fastLong.peakRAMGB, 0)

        // 2. Cinematic photoreal hero shot in Cloud -> accuracy-biased, selects Claude Sonnet 5.5 + Kling O3 Pro + Eleven v4.
        let cinematicCloud = ModelComboRecommender.recommend(
            input: ModelRecommendationInput(
                userRequest: "Cinematic 35mm photorealistic documentary hero shot with dramatic dusk storytelling voiceover",
                ramCapGB: 30,
                preset: .cloud,
                durationSec: 20,
                elevenLabsEnabled: true,
                vlmReviewEnabled: true
            ),
            catalog: cache
        )
        XCTAssertEqual(cinematicCloud.intent, .cinematicFidelity)
        XCTAssertGreaterThan(cinematicCloud.accuracyWeight, cinematicCloud.efficiencyWeight)
        XCTAssertEqual(cinematicCloud.script.modelID, "anthropic/claude-sonnet-5.5")
        XCTAssertEqual(cinematicCloud.video.modelID, "fal-ai/kling-video/o3/pro/image-to-video")
        XCTAssertEqual(cinematicCloud.audio.modelID, "eleven_v4")

        // 3. Stylized lineart / stickman in Cloud (baseline catalog) -> matches Canny outline ControlNet.
        let stickStyle = try XCTUnwrap(StudioStyleCatalog.resolve(id: "stickman_colored"))
        let lineartCloud = ModelComboRecommender.recommend(
            input: ModelRecommendationInput(
                userRequest: "Colored stickman anime explainer short",
                ramCapGB: 30,
                preset: .cloud,
                stylePack: stickStyle
            ),
            catalog: DiscoveredCatalogCache()
        )
        XCTAssertEqual(lineartCloud.intent, .stylizedLineart)
        XCTAssertEqual(lineartCloud.texture.modelID, "fal-ai/flux-control-lora-canny")

        // 4. Local 40 GB balanced with refreshed catalog promotes OptiQ MTP 4-bit + Z-Image Turbo 8-bit + LTX-2.5
        //    when the full catalog is scored (models without a working route included).
        let local40 = ModelComboRecommender.recommend(
            input: ModelRecommendationInput(
                userRequest: "How runaway truck ramps stop heavy trucks using gravel",
                ramCapGB: 40,
                preset: .local,
                balancePreference: .balanced,
                includeUnwiredLocalModels: true
            ),
            catalog: cache
        )
        XCTAssertTrue(local40.fitsWithinRAMCap)
        XCTAssertEqual(local40.script.modelID, "mlx-community/Qwen4-35B-A3B-oQ4e-mtp")
        XCTAssertEqual(local40.texture.modelID, "z-image-turbo-controlnet-8bit")
        XCTAssertEqual(local40.video.modelID, "ltx2.5")

        // 4b. The same request as the apps ask it: only routes that work today, even with a refreshed catalog.
        let local40Wired = ModelComboRecommender.recommend(
            input: ModelRecommendationInput(
                userRequest: "How runaway truck ramps stop heavy trucks using gravel",
                ramCapGB: 40,
                preset: .local,
                balancePreference: .balanced
            ),
            catalog: cache
        )
        XCTAssertTrue(local40Wired.fitsWithinRAMCap)
        XCTAssertTrue(StudioModelCatalog.isWiredLocalTextureModel(local40Wired.texture.modelID), local40Wired.texture.modelID)
        XCTAssertEqual(local40Wired.video.modelID, StudioModelCatalog.stillZoomVideoModelID)
        XCTAssertEqual(cache.selectableTextureModels().map(\.id), ["flux1-depth-canny-8bit", "flux1-depth-canny-4bit"])
        XCTAssertEqual(cache.selectableVideoModels().map(\.id), [StudioModelCatalog.stillZoomVideoModelID, "ltx2.3", "ltx2.3-q4"])
        XCTAssertEqual(cache.autoSelectableVideoModels().map(\.id), [StudioModelCatalog.stillZoomVideoModelID], "An AI video model is never switched on for the user before it has run on a real Mac")
        XCTAssertTrue(cache.mergedVideoModels().contains(where: { $0.id == "ltx2.5" }), "The full list is kept for later phases")

        // 4c. An AI video model the user picked by hand is kept: "Apply Suggested" and the
        //     automatic selection do not switch it back to the zoom.
        var handPicked = StudioSettings()
        handPicked.stages.video.mode = .local
        handPicked.stages.video.localModel = "ltx2.3-q4"
        let keptInput = ModelRecommendationInput.from(settings: handPicked, userRequest: "How runaway truck ramps stop heavy trucks using gravel")
        XCTAssertEqual(keptInput.keepLocalVideoModelID, "ltx2.3-q4")
        let kept = ModelComboRecommender.recommend(input: keptInput, catalog: cache)
        XCTAssertEqual(kept.video.modelID, "ltx2.3-q4")
        var afterApply = handPicked
        kept.apply(to: &afterApply)
        XCTAssertEqual(afterApply.stages.video.localModel, "ltx2.3-q4")
        // The zoom choice, and a model without a working route, are not "kept".
        XCTAssertNil(ModelRecommendationInput.from(settings: StudioSettings(), userRequest: "x").keepLocalVideoModelID)
        var unwired = StudioSettings()
        unwired.stages.video.localModel = "wan2.2-a14b"
        XCTAssertNil(ModelRecommendationInput.from(settings: unwired, userRequest: "x").keepLocalVideoModelID)

        // 4d. A model that needs two downloads (the LTX pack and its text encoder).
        XCTAssertEqual(StudioModelCatalog.requiredRepoIDs(for: "ltx2.3"), ["dgrauet/ltx-2.3-mlx-q8", "mlx-community/gemma-3-12b-it-4bit"])
        XCTAssertEqual(StudioModelCatalog.requiredRepoIDs(for: "ltx2.3-q4"), ["dgrauet/ltx-2.3-mlx-q4", "mlx-community/gemma-3-12b-it-4bit"])
        XCTAssertEqual(StudioModelCatalog.requiredRepoIDs(for: "flux1-depth-canny-8bit"), ["mflux-community/flux-1-dev-depth-mflux-q8"])
        XCTAssertEqual(StudioModelCatalog.requiredRepoIDs(for: "mlx-community/Qwen3-30B-A3B-4bit-DWQ"), ["mlx-community/Qwen3-30B-A3B-4bit-DWQ"])
        XCTAssertEqual(StudioModelCatalog.requiredRepoIDs(for: StudioModelCatalog.stillZoomVideoModelID), [])
        XCTAssertEqual(StudioModelCatalog.nextRepoToDownload(for: "ltx2.3", cachedRepoIDs: []), "dgrauet/ltx-2.3-mlx-q8")
        XCTAssertEqual(StudioModelCatalog.nextRepoToDownload(for: "ltx2.3", cachedRepoIDs: ["DGrauet/LTX-2.3-mlx-q8"]), "mlx-community/gemma-3-12b-it-4bit")
        XCTAssertNil(StudioModelCatalog.nextRepoToDownload(for: "ltx2.3", cachedRepoIDs: ["dgrauet/ltx-2.3-mlx-q8", "mlx-community/gemma-3-12b-it-4bit"]))
        XCTAssertFalse(StudioModelCatalog.isFullyDownloaded("ltx2.3", cachedRepoIDs: ["dgrauet/ltx-2.3-mlx-q8"]))
        XCTAssertTrue(StudioModelCatalog.isFullyDownloaded("ltx2.3-q4", cachedRepoIDs: ["dgrauet/ltx-2.3-mlx-q4", "mlx-community/gemma-3-12b-it-4bit"]))
        XCTAssertTrue(StudioModelCatalog.isFullyDownloaded(StudioModelCatalog.stillZoomVideoModelID, cachedRepoIDs: []), "the zoom has nothing to download")
        // The row in the Models tab is about the repo being downloaded, else the first one missing.
        XCTAssertEqual(StudioModelCatalog.activeDownloadRepoID(for: "ltx2.3", cachedRepoIDs: [], downloadingRepoID: nil), "dgrauet/ltx-2.3-mlx-q8")
        XCTAssertEqual(StudioModelCatalog.activeDownloadRepoID(for: "ltx2.3", cachedRepoIDs: ["dgrauet/ltx-2.3-mlx-q8"], downloadingRepoID: nil), "mlx-community/gemma-3-12b-it-4bit")
        XCTAssertEqual(StudioModelCatalog.activeDownloadRepoID(for: "ltx2.3", cachedRepoIDs: [], downloadingRepoID: "MLX-community/gemma-3-12b-it-4bit"), "mlx-community/gemma-3-12b-it-4bit")
        XCTAssertEqual(StudioModelCatalog.activeDownloadRepoID(for: "ltx2.3", cachedRepoIDs: [], downloadingRepoID: "someone/else"), "dgrauet/ltx-2.3-mlx-q8")
        XCTAssertEqual(StudioModelCatalog.activeDownloadRepoID(for: "ltx2.3", cachedRepoIDs: ["dgrauet/ltx-2.3-mlx-q8", "mlx-community/gemma-3-12b-it-4bit"], downloadingRepoID: nil), "dgrauet/ltx-2.3-mlx-q8")
        XCTAssertEqual(StudioModelCatalog.downloadPartsNote(for: "ltx2.3", cachedRepoIDs: ["dgrauet/ltx-2.3-mlx-q8"]), "Two downloads: dgrauet/ltx-2.3-mlx-q8 (done) + mlx-community/gemma-3-12b-it-4bit")
        XCTAssertNil(StudioModelCatalog.downloadPartsNote(for: "flux1-depth-canny-8bit", cachedRepoIDs: []))

        // 5. Local 44 GB Max Accuracy promotes OptiQ 6-bit MTP (41 GB) + FLUX 3 Klein (32 GB) + Wan 2.2 A14B (38 GB).
        let local44Max = ModelComboRecommender.recommend(
            input: ModelRecommendationInput(
                userRequest: "Cinematic 35mm photorealistic hero commercial",
                ramCapGB: 44,
                preset: .local,
                balancePreference: .accuracy,
                includeUnwiredLocalModels: true
            ),
            catalog: cache
        )
        XCTAssertTrue(local44Max.fitsWithinRAMCap)
        XCTAssertEqual(local44Max.script.modelID, "mlx-community/Qwen4-35B-A3B-oQ6e-mtp")
        XCTAssertEqual(local44Max.texture.modelID, "flux3-image-klein")
        XCTAssertEqual(local44Max.video.modelID, "wan2.2-a14b")

        // 6. Hybrid 30 GB runs Texture locally ($0) and Script + Video in Cloud.
        let hybrid30 = ModelComboRecommender.recommend(
            input: ModelRecommendationInput(
                userRequest: "Strict 3D mechanical cutaway showing exact gear ratios and 12-degree ramp physics",
                ramCapGB: 30,
                preset: .hybrid
            ),
            catalog: cache
        )
        XCTAssertEqual(hybrid30.intent, .technicalPrecision)
        XCTAssertEqual(hybrid30.script.mode, .cloud)
        XCTAssertEqual(hybrid30.texture.mode, .local)
        XCTAssertEqual(hybrid30.video.mode, .cloud)
        XCTAssertLessThanOrEqual(hybrid30.peakRAMGB, 30)
        XCTAssertTrue(hybrid30.video.modelID.contains("render-to-real") || hybrid30.video.modelID.contains("vace") || hybrid30.video.modelID.contains("kling"))
    }

    func testModelComboRecommenderApplyMatchAndSettingsPersistence() throws {
        var settings = StudioSettings(
            autoSelectBestModels: true,
            modelBalancePreference: .accuracy,
            ramCapGB: 30
        )
        settings.audio.provider = .elevenlabs
        settings.audio.videoModelAudio = true
        settings.review.vlmReviewEnabled = true

        let rec = ModelComboRecommender.recommend(
            input: ModelRecommendationInput.from(
                settings: settings,
                userRequest: "Cinematic dramatic storytelling",
                balancePreference: .accuracy,
                presetOverride: .hybrid
            )
        )
        rec.apply(to: &settings, applyModePreset: true)

        XCTAssertTrue(rec.matches(settings))
        XCTAssertEqual(settings.stages.script.mode, .cloud)
        XCTAssertEqual(settings.stages.texture.mode, .local)
        XCTAssertEqual(settings.stages.video.mode, .cloud)
        XCTAssertFalse(settings.audio.videoModelAudio, "ElevenLabs must keep videoModelAudio locked off")
        XCTAssertEqual(settings.audio.modelID, rec.audio.modelID)
        XCTAssertEqual(settings.review.vlmModel, rec.vlmCritic.modelID)

        // Persist & reload new settings fields.
        let url = tempDir.appendingPathComponent("settings_auto_select.v1.json")
        try settings.save(to: url, notify: false)
        let loaded = StudioSettings.load(from: url)
        XCTAssertTrue(loaded.autoSelectBestModels)
        XCTAssertEqual(loaded.modelBalancePreference, .accuracy)

        // Legacy settings fixture without auto_select_best_models must decode cleanly with safe defaults.
        let legacyURL = repoRoot.appendingPathComponent("schemas/examples/settings_sample.v1.json")
        let legacy = StudioSettings.load(from: legacyURL)
        XCTAssertFalse(legacy.autoSelectBestModels)
        XCTAssertEqual(legacy.modelBalancePreference, .auto)
    }

    func testDownloadRepoIDMappingCoversAllLocalModels() throws {
        // Every built-in local script, texture, and video model must map to a valid owner/repo Hugging Face ID.
        for model in StudioModelCatalog.scriptModels + StudioModelCatalog.textureModels + StudioModelCatalog.videoModels {
            let repo = StudioModelCatalog.downloadRepoID(for: model.id)
            let parts = repo.split(separator: "/")
            XCTAssertEqual(parts.count, 2, "Expected owner/repo for local model '\(model.id)', got '\(repo)'")
            XCTAssertFalse(parts[0].isEmpty)
            XCTAssertFalse(parts[1].isEmpty)
        }

        // Verify refreshed curated catalog entries also resolve to owner/repo IDs.
        let feedURL = repoRoot.appendingPathComponent("catalog/latest_models.v1.json")
        let feed = try AtomicIO.readJSON(ModelCatalogFeed.self, from: feedURL)
        for model in feed.scriptLocal + feed.textureLocal + feed.videoLocal {
            let repo = StudioModelCatalog.downloadRepoID(for: model.id)
            XCTAssertEqual(repo.split(separator: "/").count, 2, "Expected owner/repo for catalog model '\(model.id)', got '\(repo)'")
        }

        // Verify explicit alias mappings & pass-through behavior.
        XCTAssertEqual(StudioModelCatalog.downloadRepoID(for: "flux1-depth-canny-8bit"), "mflux-community/flux-1-dev-depth-mflux-q8")
        XCTAssertEqual(StudioModelCatalog.downloadRepoID(for: "ltx2.5"), "mlx-community/ltx-2.5-mlx-q8")
        XCTAssertEqual(StudioModelCatalog.downloadRepoID(for: "  mlx-community/Qwen4-35B-A3B-4bit  "), "mlx-community/Qwen4-35B-A3B-4bit")
    }

    func testModelDownloadEventParsingAndStatusTransitions() throws {
        var status = ModelDownloadStatus(repoID: "mlx-community/Qwen4-35B-A3B-4bit", phase: .preparing)

        // Ignore non-event noise lines completely.
        XCTAssertNil(ModelDownloadEvent.parse(line: "UserWarning: noisy huggingface warning"))
        XCTAssertNil(ModelDownloadEvent.parse(line: "Fetching 14 files: 21%|██| 3/14"))

        let progLine = #"STUDIO_DL {"event":"progress","repo":"mlx-community/Qwen4-35B-A3B-4bit","percent":42.5,"downloaded_bytes":14600000000,"total_bytes":34400000000,"completed_files":4,"total_files":14,"speed_bps":38200000,"eta_sec":518,"resuming":false}"#
        let progEvent = try XCTUnwrap(ModelDownloadEvent.parse(line: progLine))
        status = progEvent.applying(to: status)
        XCTAssertEqual(status.phase, .downloading)
        XCTAssertEqual(status.roundedPercent, 43)
        XCTAssertEqual(status.progressSummary, "14.6 GB of 34.4 GB · 38.2 MB/s · ~8m left")
        XCTAssertFalse(status.canResume)

        // A progress event must never push the bar to 100% (only `complete` does), and identical
        // rounded GB totals (e.g. 17.186 vs 17.190 GB) must display a finishing label instead.
        let tailLine = #"STUDIO_DL {"event":"progress","repo":"mlx-community/Qwen4-35B-A3B-4bit","percent":100.0,"downloaded_bytes":17186000000,"total_bytes":17190000000,"completed_files":5,"total_files":14,"speed_bps":0,"eta_sec":null,"resuming":false}"#
        status = try XCTUnwrap(ModelDownloadEvent.parse(line: tailLine)).applying(to: status)
        XCTAssertEqual(status.phase, .downloading)
        XCTAssertEqual(status.roundedPercent, 99)
        XCTAssertNil(status.etaSeconds, "Null eta_sec clears stale ETA")
        XCTAssertEqual(status.progressSummary, "Finishing up…")

        let verifyLine = #"STUDIO_DL {"event":"progress","repo":"mlx-community/Qwen4-35B-A3B-4bit","percent":99.9,"downloaded_bytes":17186000000,"total_bytes":17190000000,"completed_files":5,"total_files":14,"speed_bps":0,"eta_sec":null,"message":"Verifying downloaded files…"}"#
        status = try XCTUnwrap(ModelDownloadEvent.parse(line: verifyLine)).applying(to: status)
        XCTAssertEqual(status.progressSummary, "Verifying downloaded files…")

        // Without reset, progress stays monotonic; with reset=true, it drops back honestly.
        let lowerIgnored = #"STUDIO_DL {"event":"progress","repo":"mlx-community/Qwen4-35B-A3B-4bit","percent":60.0,"downloaded_bytes":10000000000,"total_bytes":17190000000,"speed_bps":0}"#
        status = try XCTUnwrap(ModelDownloadEvent.parse(line: lowerIgnored)).applying(to: status)
        XCTAssertEqual(status.roundedPercent, 99)

        let retryLine = #"STUDIO_DL {"event":"progress","repo":"mlx-community/Qwen4-35B-A3B-4bit","percent":62.0,"downloaded_bytes":10600000000,"total_bytes":17190000000,"speed_bps":0,"eta_sec":null,"reset":true,"message":"Re-downloading a damaged file…"}"#
        status = try XCTUnwrap(ModelDownloadEvent.parse(line: retryLine)).applying(to: status)
        XCTAssertEqual(status.roundedPercent, 62)
        XCTAssertEqual(status.progressSummary, "Re-downloading a damaged file… · 10.6 GB of 17.2 GB")

        let errLine = #"STUDIO_DL {"event":"error","repo":"mlx-community/Qwen4-35B-A3B-4bit","code":"network","percent":42.5,"downloaded_bytes":14600000000,"total_bytes":34400000000,"message":"Download not completed — internet connection was interrupted. Click Resume to continue."}"#
        let errEvent = try XCTUnwrap(ModelDownloadEvent.parse(line: errLine))
        status = errEvent.applying(to: status)
        XCTAssertEqual(status.phase, .failed)
        XCTAssertTrue(status.canResume)
        XCTAssertEqual(status.message, "Download not completed — internet connection was interrupted. Click Resume to continue.")

        let doneLine = #"STUDIO_DL {"event":"complete","repo":"mlx-community/Qwen4-35B-A3B-4bit","total_bytes":34400000000,"total_files":14}"#
        let doneEvent = try XCTUnwrap(ModelDownloadEvent.parse(line: doneLine))
        status = doneEvent.applying(to: status)
        XCTAssertEqual(status.phase, .completed)
        XCTAssertEqual(status.roundedPercent, 100)
        XCTAssertFalse(status.canResume)
    }

    func testModelCacheInspectorExcludesIncompleteDownloadsFromCached() throws {
        let fm = FileManager.default
        let modelsDir = tempDir.appendingPathComponent("models_cache_test", isDirectory: true)
        let hub = modelsDir.appendingPathComponent("hf/hub", isDirectory: true)
        try fm.createDirectory(at: hub, withIntermediateDirectories: true)

        // 1. Fully completed model with .studio_download_state.json
        let completeRepo = hub.appendingPathComponent("models--mlx-community--Complete-Model", isDirectory: true)
        let completeSnap = completeRepo.appendingPathComponent("snapshots/rev1", isDirectory: true)
        try fm.createDirectory(at: completeSnap, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: completeSnap.appendingPathComponent("config.json"))
        try Data(repeating: 1, count: 64).write(to: completeSnap.appendingPathComponent("model.safetensors"))
        let completeState = """
        {"repo_id":"mlx-community/Complete-Model","commit_hash":"rev1","status":"complete","downloaded_bytes":66,"total_bytes":66,"percent":100.0,"expected_files":["config.json","model.safetensors"]}
        """
        try Data(completeState.utf8).write(to: completeRepo.appendingPathComponent(ModelCacheInspector.stateFileName))

        // 2. Interrupted model with status="incomplete" (must NEVER be in completedModels!)
        //    Saved = the downloader's own resumable partial (500 bytes). The abandoned
        //    huggingface_hub temp file (700 bytes) is thrown away on Resume, so it must not count.
        let partialRepo = hub.appendingPathComponent("models--mlx-community--Partial-Model", isDirectory: true)
        let partialBlobs = partialRepo.appendingPathComponent("blobs", isDirectory: true)
        try fm.createDirectory(at: partialBlobs, withIntermediateDirectories: true)
        try Data(repeating: 2, count: 500).write(to: partialBlobs.appendingPathComponent("abc.studio-part"))
        try Data(repeating: 2, count: 700).write(to: partialBlobs.appendingPathComponent("def.0a1b2c3d.incomplete"))
        let partialState = """
        {"repo_id":"mlx-community/Partial-Model","commit_hash":"rev2","status":"incomplete","downloaded_bytes":1200,"total_bytes":2000,"percent":60.0,"error_message":"Download not completed."}
        """
        try Data(partialState.utf8).write(to: partialRepo.appendingPathComponent(ModelCacheInspector.stateFileName))

        // 3. Legacy sharded model missing shard 2 (must NEVER be in completedModels!)
        let legacyBroken = hub.appendingPathComponent("models--mlx-community--Legacy-Partial", isDirectory: true)
        let legacyBrokenSnap = legacyBroken.appendingPathComponent("snapshots/rev3", isDirectory: true)
        try fm.createDirectory(at: legacyBrokenSnap, withIntermediateDirectories: true)
        let indexJSON = #"{"weight_map":{"a":"model-00001-of-00002.safetensors","b":"model-00002-of-00002.safetensors"}}"#
        try Data(indexJSON.utf8).write(to: legacyBrokenSnap.appendingPathComponent("model.safetensors.index.json"))
        try Data(repeating: 3, count: 64).write(to: legacyBrokenSnap.appendingPathComponent("model-00001-of-00002.safetensors"))

        // 4. Legacy complete sharded model (both shards present, no .incomplete blobs)
        let legacyOK = hub.appendingPathComponent("models--mlx-community--Legacy-Complete", isDirectory: true)
        let legacyOKSnap = legacyOK.appendingPathComponent("snapshots/rev4", isDirectory: true)
        try fm.createDirectory(at: legacyOKSnap, withIntermediateDirectories: true)
        try Data(indexJSON.utf8).write(to: legacyOKSnap.appendingPathComponent("model.safetensors.index.json"))
        try Data(repeating: 4, count: 64).write(to: legacyOKSnap.appendingPathComponent("model-00001-of-00002.safetensors"))
        try Data(repeating: 5, count: 64).write(to: legacyOKSnap.appendingPathComponent("model-00002-of-00002.safetensors"))

        let scan = ModelCacheInspector.scan(modelsDirectory: modelsDir)
        XCTAssertEqual(scan.completedModels, ["mlx-community/Complete-Model", "mlx-community/Legacy-Complete"])
        XCTAssertEqual(scan.incompleteDownloads.map(\.repoID), ["mlx-community/Legacy-Partial", "mlx-community/Partial-Model"])

        let partialEntry = try XCTUnwrap(scan.incompleteDownloads.first(where: { $0.repoID == "mlx-community/Partial-Model" }))
        XCTAssertEqual(partialEntry.downloadedBytes, 500)
        XCTAssertEqual(partialEntry.roundedPercent, 25)
    }

    func testFinishedModelWithLeftoverTempFileIsCachedAndPercentNeverShows100Early() throws {
        let fm = FileManager.default
        let modelsDir = tempDir.appendingPathComponent("models_leftover_test", isDirectory: true)
        let hub = modelsDir.appendingPathComponent("hf/hub", isDirectory: true)

        // A finished model whose folder still holds a temp file from an earlier interrupted
        // attempt. This used to keep a fully downloaded model "incomplete" forever.
        let done = hub.appendingPathComponent("models--mlx-community--Finished-Model", isDirectory: true)
        let doneSnap = done.appendingPathComponent("snapshots/rev1", isDirectory: true)
        let doneBlobs = done.appendingPathComponent("blobs", isDirectory: true)
        try fm.createDirectory(at: doneSnap, withIntermediateDirectories: true)
        try fm.createDirectory(at: doneBlobs, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: doneSnap.appendingPathComponent("config.json"))
        try Data(repeating: 1, count: 64).write(to: doneSnap.appendingPathComponent("model.safetensors"))
        try Data(repeating: 9, count: 32).write(to: doneBlobs.appendingPathComponent("deadbeef.1a2b3c4d.incomplete"))
        let doneState = """
        {"repo_id":"mlx-community/Finished-Model","commit_hash":"rev1","status":"complete","downloaded_bytes":66,"total_bytes":66,"percent":100.0,"expected_files":["config.json","model.safetensors"]}
        """
        try Data(doneState.utf8).write(to: done.appendingPathComponent(ModelCacheInspector.stateFileName))

        // A download that was killed mid-way. Its last state file claimed 90%, but only 400 bytes
        // are really resumable (a finished blob + our partial file); the temp file is dead weight.
        let killed = hub.appendingPathComponent("models--mlx-community--Killed-Model", isDirectory: true)
        let killedBlobs = killed.appendingPathComponent("blobs", isDirectory: true)
        try fm.createDirectory(at: killedBlobs, withIntermediateDirectories: true)
        try Data(repeating: 2, count: 300).write(to: killedBlobs.appendingPathComponent("aaa"))
        try Data(repeating: 3, count: 100).write(to: killedBlobs.appendingPathComponent("bbb.studio-part"))
        try Data(repeating: 4, count: 500).write(to: killedBlobs.appendingPathComponent("ccc.5e6f7a8b.incomplete"))
        let killedState = """
        {"repo_id":"mlx-community/Killed-Model","commit_hash":"rev2","status":"in_progress","downloaded_bytes":900,"total_bytes":1000,"percent":90.0}
        """
        try Data(killedState.utf8).write(to: killed.appendingPathComponent(ModelCacheInspector.stateFileName))

        let scan = ModelCacheInspector.scan(modelsDirectory: modelsDir)
        XCTAssertEqual(scan.completedModels, ["mlx-community/Finished-Model"])
        XCTAssertEqual(scan.incompleteDownloads.map(\.repoID), ["mlx-community/Killed-Model"])
        let entry = try XCTUnwrap(scan.incompleteDownloads.first)
        XCTAssertEqual(entry.downloadedBytes, 400)
        XCTAssertEqual(entry.roundedPercent, 40)

        // 99.5–99.9% must never be displayed as 100% while a download is unfinished.
        XCTAssertEqual(ModelDownloadStatus(repoID: "a/b", phase: .downloading, percent: 99.7).roundedPercent, 99)
        XCTAssertEqual(ModelDownloadStatus(repoID: "a/b", phase: .completed, percent: 100).roundedPercent, 100)
        XCTAssertEqual(
            IncompleteModelDownload(repoID: "a/b", downloadedBytes: 999, totalBytes: 1000, percent: 99.9).roundedPercent,
            99
        )
    }

    func testSettledDownloadStatusIsHonestAfterPauseAndPrefersVerifiedCompletion() throws {
        let live = ModelDownloadStatus(
            repoID: "a/b", phase: .downloading, percent: 58.0,
            downloadedBytes: 580, totalBytes: 1000, speedBytesPerSec: 50
        )
        let onDisk = IncompleteModelDownload(repoID: "a/b", downloadedBytes: 430, totalBytes: 1000, percent: 43.0)

        // Pause: show what is really saved on disk (43%), not where the live bar was (58%).
        let paused = ModelDownloadStatus.settled(
            last: live, repoID: "a/b", exitCode: 130, wasCancelledByUser: true,
            isVerifiedCached: false, partial: onDisk, receivedEvent: true, rawOutputTail: ""
        )
        XCTAssertEqual(paused.phase, .paused)
        XCTAssertEqual(paused.downloadedBytes, 430)
        XCTAssertEqual(paused.roundedPercent, 43)
        XCTAssertEqual(paused.speedBytesPerSec, 0)
        XCTAssertTrue(paused.canResume)
        XCTAssertEqual(paused.message, "Download not completed. Click Resume to continue.")

        // Pause pressed in the very last instant, but the model verified: it is complete.
        let finished = ModelDownloadStatus.settled(
            last: live, repoID: "a/b", exitCode: 0, wasCancelledByUser: true,
            isVerifiedCached: true, partial: nil, receivedEvent: true, rawOutputTail: ""
        )
        XCTAssertEqual(finished.phase, .completed)
        XCTAssertEqual(finished.roundedPercent, 100)
        XCTAssertEqual(finished.downloadedBytes, 1000)
        XCTAssertFalse(finished.canResume)

        // The downloader died without reporting anything: plain-English message from its raw output.
        let failed = ModelDownloadStatus.settled(
            last: nil, repoID: "a/b", exitCode: 1, wasCancelledByUser: false,
            isVerifiedCached: false, partial: nil, receivedEvent: false,
            rawOutputTail: "ModuleNotFoundError: No module named 'huggingface_hub'"
        )
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertEqual(failed.message, "Downloader runtime is not installed yet. Open Apps and click Install Runtime.")

        // It died right after starting, without an error line: a failed download must not keep
        // saying "Checking model files…".
        let checking = ModelDownloadStatus(repoID: "a/b", phase: .preparing, message: "Checking model files…")
        let died = ModelDownloadStatus.settled(
            last: checking, repoID: "a/b", exitCode: 9, wasCancelledByUser: false,
            isVerifiedCached: false, partial: nil, receivedEvent: true, rawOutputTail: ""
        )
        XCTAssertEqual(died.phase, .failed)
        XCTAssertEqual(died.message, "Download not completed. Click Resume to try again.")
        XCTAssertTrue(died.canResume)

        // It was killed mid-download: the byte counts in its progress lines are not error codes.
        let killedTail = """
        STUDIO_DL {"event":"progress","repo":"a/b","percent":40.4,"downloaded_bytes":140404000,"total_bytes":347403429,"completed_files":3,"total_files":11,"speed_bps":21401000,"eta_sec":404,"resuming":false}
        """
        let killed = ModelDownloadStatus.settled(
            last: live, repoID: "a/b", exitCode: 9, wasCancelledByUser: false,
            isVerifiedCached: false, partial: onDisk, receivedEvent: true, rawOutputTail: killedTail
        )
        XCTAssertEqual(killed.phase, .failed)
        XCTAssertEqual(killed.message, "Download not completed. Click Resume to try again.")
        XCTAssertEqual(killed.roundedPercent, 43)
        XCTAssertTrue(killed.canResume)

        // The downloader's own error sentence is kept exactly as it is.
        var reported = live
        reported.phase = .failed
        reported.errorCode = "network"
        reported.message = "Download not completed — internet connection was interrupted. Click Resume to continue."
        let kept = ModelDownloadStatus.settled(
            last: reported, repoID: "a/b", exitCode: 1, wasCancelledByUser: false,
            isVerifiedCached: false, partial: onDisk, receivedEvent: true, rawOutputTail: killedTail
        )
        XCTAssertEqual(kept.phase, .failed)
        XCTAssertEqual(kept.message, reported.message)
        XCTAssertEqual(kept.errorCode, "network")

        // The downloader stopped by itself and said "paused" (for example the Mac was shutting down).
        var selfPaused = live
        selfPaused.phase = .paused
        let stopped = ModelDownloadStatus.settled(
            last: selfPaused, repoID: "a/b", exitCode: 130, wasCancelledByUser: false,
            isVerifiedCached: false, partial: onDisk, receivedEvent: true, rawOutputTail: ""
        )
        XCTAssertEqual(stopped.phase, .paused)
        XCTAssertEqual(stopped.roundedPercent, 43)
        XCTAssertTrue(stopped.canResume)

        // A failed delete never offers a Resume button.
        XCTAssertFalse(ModelDownloadStatus(repoID: "a/b", phase: .failed, errorCode: "delete_failed").canResume)
    }

    func testDeleteModelFreesSharedWeightsButKeepsOnesAnotherModelStillUses() throws {
        let fm = FileManager.default
        let modelsDir = tempDir.appendingPathComponent("models_delete_test", isDirectory: true)
        let hub = modelsDir.appendingPathComponent("hf/hub", isDirectory: true)
        let store = hub.appendingPathComponent("blobs", isDirectory: true)
        try fm.createDirectory(at: store, withIntermediateDirectories: true)
        try Data("1\n".utf8).write(to: store.appendingPathComponent(".huggingface-shared-blobs"))

        // Newer huggingface_hub keeps big files in one store shared by all models. Here the
        // weights are used only by Model-A, the tokenizer by both Model-A and Model-B.
        let weightsHash = String(repeating: "ab", count: 32)
        let tokenizerHash = String(repeating: "cd", count: 32)
        func addShared(_ hash: String, bytes: Int, refs: [String]) throws {
            let dir = store.appendingPathComponent(String(hash.prefix(2)), isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 7, count: bytes).write(to: dir.appendingPathComponent(hash))
            try Data((refs.joined(separator: "\n") + "\n").utf8).write(to: dir.appendingPathComponent(hash + ".refs"))
        }
        try addShared(weightsHash, bytes: 5000, refs: ["models--org--Model-A/blobs/etag_weights"])
        try addShared(tokenizerHash, bytes: 300, refs: [
            "models--org--Model-A/blobs/etag_tok",
            "models--org--Model-B/blobs/etag_tok"
        ])

        func addRepo(_ name: String, shared: [(etag: String, hash: String, file: String)], ownBytes: Int) throws -> URL {
            let repo = hub.appendingPathComponent("models--org--\(name)", isDirectory: true)
            let blobs = repo.appendingPathComponent("blobs", isDirectory: true)
            let snap = repo.appendingPathComponent("snapshots/rev1", isDirectory: true)
            try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
            try fm.createDirectory(at: snap, withIntermediateDirectories: true)
            try Data(repeating: 1, count: ownBytes).write(to: blobs.appendingPathComponent("etag_config"))
            try fm.createSymbolicLink(
                atPath: snap.appendingPathComponent("config.json").path,
                withDestinationPath: "../../blobs/etag_config"
            )
            for item in shared {
                try fm.createSymbolicLink(
                    atPath: blobs.appendingPathComponent(item.etag).path,
                    withDestinationPath: "../../blobs/\(item.hash.prefix(2))/\(item.hash)"
                )
                try fm.createSymbolicLink(
                    atPath: snap.appendingPathComponent(item.file).path,
                    withDestinationPath: "../../blobs/\(item.etag)"
                )
            }
            return repo
        }
        let repoA = try addRepo("Model-A", shared: [
            (etag: "etag_weights", hash: weightsHash, file: "model.safetensors"),
            (etag: "etag_tok", hash: tokenizerHash, file: "tokenizer.json")
        ], ownBytes: 40)
        let repoB = try addRepo("Model-B", shared: [
            (etag: "etag_tok", hash: tokenizerHash, file: "tokenizer.json")
        ], ownBytes: 60)

        let weightsPath = store.appendingPathComponent("ab/\(weightsHash)").path
        let tokenizerPath = store.appendingPathComponent("cd/\(tokenizerHash)").path
        XCTAssertEqual(try Data(contentsOf: repoA.appendingPathComponent("snapshots/rev1/model.safetensors")).count, 5000)

        // Deleting Model-A frees its own files AND the shared weights that only it used ...
        let first = try ModelCacheInspector.deleteModel(repoID: "org/Model-A", modelsDirectory: modelsDir)
        XCTAssertEqual(first.freedBytes, 5040)
        XCTAssertFalse(fm.fileExists(atPath: repoA.path))
        XCTAssertFalse(fm.fileExists(atPath: weightsPath))
        XCTAssertFalse(fm.fileExists(atPath: weightsPath + ".refs"))
        // ... but the tokenizer that Model-B still links to stays, and Model-B keeps working.
        XCTAssertTrue(fm.fileExists(atPath: tokenizerPath))
        XCTAssertEqual(try Data(contentsOf: repoB.appendingPathComponent("snapshots/rev1/tokenizer.json")).count, 300)

        // Deleting the last model that uses the tokenizer frees it too.
        let second = try ModelCacheInspector.deleteModel(repoID: "org/Model-B", modelsDirectory: modelsDir)
        XCTAssertEqual(second.freedBytes, 360)
        XCTAssertFalse(fm.fileExists(atPath: tokenizerPath))

        // Deleting something that is not there is harmless.
        XCTAssertEqual(try ModelCacheInspector.deleteModel(repoID: "org/Nope", modelsDirectory: modelsDir).freedBytes, 0)
    }

    func testDeleteModelIsRefusedWhileItsDownloadIsRunning() throws {
        let fm = FileManager.default
        let modelsDir = tempDir.appendingPathComponent("models_busy_test", isDirectory: true)
        let repo = modelsDir.appendingPathComponent("hf/hub/models--org--Busy-Model", isDirectory: true)
        try fm.createDirectory(at: repo.appendingPathComponent("blobs", isDirectory: true), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 10).write(to: repo.appendingPathComponent("blobs/abc.studio-part"))
        let lockPath = repo.appendingPathComponent(ModelCacheInspector.downloadLockFileName).path

        // The downloader holds this lock for as long as it runs.
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertTrue(ModelCacheInspector.isDownloadRunning(repoID: "org/Busy-Model", modelsDirectory: modelsDir))
        XCTAssertThrowsError(try ModelCacheInspector.deleteModel(repoID: "org/Busy-Model", modelsDirectory: modelsDir)) { error in
            XCTAssertEqual(error as? ModelDeleteError, .downloadInProgress)
        }
        XCTAssertTrue(fm.fileExists(atPath: repo.path))

        // Once the downloader has stopped, the model can be removed.
        _ = flock(fd, LOCK_UN)
        close(fd)
        XCTAssertFalse(ModelCacheInspector.isDownloadRunning(repoID: "org/Busy-Model", modelsDirectory: modelsDir))
        XCTAssertEqual(try ModelCacheInspector.deleteModel(repoID: "org/Busy-Model", modelsDirectory: modelsDir).freedBytes, 10)
        XCTAssertFalse(fm.fileExists(atPath: repo.path))
    }

    func testSimpleErrorFormattingAndVenvInspector() throws {
        let rawTraceback = """
        Traceback (most recent call last):
          File "/Users/x/site-packages/huggingface_hub/file_download.py", line 123
        requests.exceptions.ConnectionError: MaxRetryError
        """
        let clean = ModelDownloadErrorFormatter.simpleErrorMessage(fromRawOutput: rawTraceback)
        XCTAssertFalse(clean.contains("Traceback"))
        XCTAssertTrue(clean.lowercased().contains("not completed"))

        // A misspelled model name is "not found", even though Hugging Face's help text for that
        // error mentions gated repos. A really gated model still says "access required".
        let notFound = ModelDownloadErrorFormatter.simpleErrorMessage(fromRawOutput: """
        huggingface_hub.errors.RepositoryNotFoundError: 401 Client Error.
        Repository Not Found for url: https://huggingface.co/api/models/org/typo.
        If you are trying to access a private or gated repo, make sure you are authenticated.
        """)
        XCTAssertTrue(notFound.hasPrefix("Model not found"), notFound)
        let gated = ModelDownloadErrorFormatter.simpleErrorMessage(
            fromRawOutput: "huggingface_hub.errors.GatedRepoError: 403 Client Error. Access to model org/model is restricted."
        )
        XCTAssertTrue(gated.hasPrefix("Access required"), gated)

        // Digits inside progress lines, byte counts and speeds are not HTTP error codes
        // (the second line is a progress line whose beginning was cut off).
        let noise = ModelDownloadErrorFormatter.simpleErrorMessage(fromRawOutput: """
        ded_bytes":140404000,"total_bytes":347401429,"completed_files":3,"total_files":11,"speed_bps":21403000,"eta_sec":404,"resuming":false}
        STUDIO_DL {"event":"progress","repo":"a/b","percent":40.3,"downloaded_bytes":140404000,"total_bytes":347401429,"speed_bps":21403000,"eta_sec":429,"resuming":false}
        model.safetensors:  40%|####      | 403M/1.00G [00:10<00:15, 40.401MB/s]
        """)
        XCTAssertEqual(noise, "Download not completed. Click Resume to try again.")
        // Real codes, standing on their own, are still understood.
        let plain404 = ModelDownloadErrorFormatter.simpleErrorMessage(fromRawOutput: "HTTP Error 404: Not Found")
        XCTAssertTrue(plain404.hasPrefix("Model not found"), plain404)
        let tooMany = ModelDownloadErrorFormatter.simpleErrorMessage(fromRawOutput: "429 Client Error: Too Many Requests")
        XCTAssertTrue(tooMany.contains("rate limit"), tooMany)

        let tiktokenErr = ModelDownloadErrorFormatter.simpleWorkerError(
            fromLog: "ModuleNotFoundError: No module named 'tiktoken'",
            fallback: "Script failed"
        )
        XCTAssertTrue(tiktokenErr.contains("tiktoken"))
        XCTAssertTrue(tiktokenErr.contains("Update Runtime"))

        let fakeVenv = tempDir.appendingPathComponent("fake_venv", isDirectory: true)
        let sp = fakeVenv.appendingPathComponent("lib/python3.12/site-packages", isDirectory: true)
        try FileManager.default.createDirectory(at: sp.appendingPathComponent("tiktoken", isDirectory: true), withIntermediateDirectories: true)
        let missing = StudioVenvInspector.missingPackages(["tiktoken", "xgrammar"], inVenv: fakeVenv)
        XCTAssertEqual(missing, ["xgrammar"])
    }

    func testStudioJSONSchemasDefaultRAMCapAndTextOnlyCatalogPreference() throws {
        // 1. Both embedded xgrammar JSON Schemas must parse as valid JSON objects.
        let shotlistObj = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(StudioJSONSchemas.shotlistV1.utf8)) as? [String: Any]
        )
        XCTAssertEqual(shotlistObj["type"] as? String, "object")
        XCTAssertNotNil(shotlistObj["$defs"])

        let shotObj = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(StudioJSONSchemas.shotV1.utf8)) as? [String: Any]
        )
        XCTAssertEqual(shotObj["$ref"] as? String, "#/$defs/shot")
        XCTAssertNotNil(shotObj["$defs"])

        // 1b. Under JSON forcing the model must write the 3D scene: a real small-model run left it out
        // while it was optional, and the validator rejects a shot that has no scene.
        for (name, schema) in [("shotlistV1", shotlistObj), ("shotV1", shotObj)] {
            let defs = try XCTUnwrap(schema["$defs"] as? [String: Any], name)
            let blockout = try XCTUnwrap(defs["blockout"] as? [String: Any], name)
            let required = try XCTUnwrap(blockout["required"] as? [String], name)
            let properties = try XCTUnwrap(blockout["properties"] as? [String: Any], name)
            XCTAssertTrue(required.contains("sculta_code"), "\(name): the JSON rule must require the scene code")
            for key in required {
                XCTAssertNotNil(properties[key], "\(name): required '\(key)' is not a declared property")
            }
        }

        // 2. GenerationOptions backwards-compat decoding (legacy JSON missing jsonSchema / quantizedKVStart).
        let legacyOptsJSON = Data("""
        {"temperature":0.1,"maxTokens":2048,"kvBits":8,"maxContextTokens":8192,"dryMultiplier":0.0,"dryBase":1.75,"dryAllowedLength":2,"antislopEnabled":false}
        """.utf8)
        let decodedOpts = try JSONDecoder().decode(GenerationOptions.self, from: legacyOptsJSON)
        XCTAssertEqual(decodedOpts.quantizedKVStart, 512)
        XCTAssertNil(decodedOpts.jsonSchema)

        // 3. Default StudioSettings ramCapGB fits both default local script and video routes without sysctl.
        let defaults = StudioSettings()
        XCTAssertEqual(defaults.ramCapGB, 36)
        XCTAssertNil(defaults.requiredWiredLimitMB)
        let defaultScriptEntry = try XCTUnwrap(StudioModelCatalog.scriptModels.first(where: { $0.id == defaults.stages.script.localModel }))
        let defaultVideoEntry = try XCTUnwrap(StudioModelCatalog.selectableVideoModels.first(where: { $0.id == defaults.stages.video.localModel }))
        XCTAssertLessThanOrEqual(defaultScriptEntry.estRAMGB, defaults.ramCapGB)
        XCTAssertLessThanOrEqual(defaultVideoEntry.estRAMGB, defaults.ramCapGB)
        XCTAssertEqual(defaults.stages.video.localModel, StudioModelCatalog.stillZoomVideoModelID, "Default motion is the zoom route, which needs no video AI")
        XCTAssertTrue(StudioModelCatalog.isWiredLocalTextureModel(defaults.stages.texture.localModel))
        XCTAssertFalse(defaults.runtime.dry, "The four writing extras are off by default")
        XCTAssertFalse(defaults.runtime.antislop)
        XCTAssertFalse(defaults.runtime.promptCache)
        XCTAssertFalse(defaults.runtime.kv8)
        XCTAssertTrue(defaults.runtime.xgrammar, "JSON forcing stays on for the first shot-list try")
        XCTAssertEqual(defaults.settingsRevision, StudioSettings.currentRevision)

        // 4. Text-only MLX conversions (-text) use mlx-lm and estimate lower RAM than VLM builds.
        let hfJSON = """
        [
          { "id": "mlx-community/Qwen4-35B-A3B-4bit", "downloads": 50000, "likes": 120, "pipeline_tag": "image-text-to-text", "tags": ["mlx"] },
          { "id": "mlx-community/Qwen4-35B-A3B-4bit-text", "downloads": 20000, "likes": 80, "pipeline_tag": "text-generation", "tags": ["mlx"] }
        ]
        """
        let parsed = ModelCatalogUpdater.parseHuggingFaceModels(data: Data(hfJSON.utf8))
        let vlm = try XCTUnwrap(parsed.script.first(where: { $0.id == "mlx-community/Qwen4-35B-A3B-4bit" }))
        let textOnly = try XCTUnwrap(parsed.script.first(where: { $0.id == "mlx-community/Qwen4-35B-A3B-4bit-text" }))
        XCTAssertEqual(vlm.runtimeHint, "mlx-vlm")
        XCTAssertEqual(textOnly.runtimeHint, "mlx-lm")
        XCTAssertLessThan(textOnly.estRAMGB, vlm.estRAMGB)
    }

    func testLiveActivityWireParserAndStateAccumulation() throws {
        // 1. Wire encode & parse round-trip across all event kinds.
        let stageEv = StudioLiveEvent.stage(app: .shakespeare, stage: "draft", title: "Drafting script", detail: "120 words", progress: 0.35)
        let deltaEv = StudioLiveEvent.textDelta(app: .shakespeare, channel: .script, text: "Loose pea gravel ")
        let bugEv = StudioLiveEvent.issue(
            app: .shakespeare,
            severity: .warning,
            category: "slop",
            title: "Slop score 12",
            detail: "cliche: delve",
            suggestedFix: "Rewriting"
        )
        let fixEv = StudioLiveEvent.issue(
            app: .shakespeare,
            severity: .fixed,
            category: "slop",
            title: "Rewrite pass 1 cleaned script",
            detail: "Score dropped to 0"
        )
        let shotEv1 = StudioLiveEvent.shotUpdate(
            app: .render,
            shotID: "sc01_sh01",
            stage: "sculta",
            status: "running",
            detail: "3D ready",
            previewPath: "/tmp/preview.png",
            previewKind: .sculta
        )
        let shotEv2 = StudioLiveEvent.shotUpdate(
            app: .render,
            shotID: "sc01_sh01",
            stage: "texture",
            status: "ok",
            detail: "Keyframe ready",
            previewPath: "/tmp/keyframe_0001.png",
            previewKind: .keyframe,
            score: 9
        )

        let stageWire = try XCTUnwrap(stageEv.encodeWireLine())
        let deltaWire = try XCTUnwrap(deltaEv.encodeWireLine())
        let bugWire = try XCTUnwrap(bugEv.encodeWireLine())
        let fixWire = try XCTUnwrap(fixEv.encodeWireLine())
        let shot1Wire = try XCTUnwrap(shotEv1.encodeWireLine())
        let shot2Wire = try XCTUnwrap(shotEv2.encodeWireLine())

        XCTAssertEqual(StudioLiveEvent.parse(line: stageWire), stageEv)
        XCTAssertEqual(StudioLiveEvent.parse(line: shot2Wire), shotEv2)

        // 2. StudioLiveStreamParser handles split chunks, normal log lines, and interleaved stderr prefixes.
        let fullStream = "[1/4] Normal log line\n"
            + stageWire + "\n"
            + "Fetching 20 files: 100%|###|" + deltaWire + "\n"
            + bugWire + "\n"
            + fixWire + "\n"
            + shot1Wire + "\n"
            + shot2Wire

        var parser = StudioLiveStreamParser()
        var cleanLog = ""
        var parsedEvents: [StudioLiveEvent] = []
        // Feed in small irregular 17-byte chunks to verify line buffering.
        var idx = fullStream.startIndex
        while idx < fullStream.endIndex {
            let next = fullStream.index(idx, offsetBy: 17, limitedBy: fullStream.endIndex) ?? fullStream.endIndex
            let out = parser.ingest(String(fullStream[idx..<next]))
            cleanLog += out.logText
            parsedEvents.append(contentsOf: out.events)
            idx = next
        }
        let flushed = parser.flush()
        cleanLog += flushed.logText
        parsedEvents.append(contentsOf: flushed.events)

        XCTAssertFalse(cleanLog.contains(StudioLiveEvent.wirePrefix), "Wire JSON must never leak into human log")
        XCTAssertTrue(cleanLog.contains("[1/4] Normal log line\n"))
        XCTAssertTrue(cleanLog.contains("Fetching 20 files: 100%|###|\n"))
        XCTAssertEqual(parsedEvents.count, 6)

        // 3. StudioLiveState accumulates text, bug/fix counts, and per-shot preview revisions cleanly.
        var state = StudioLiveState()
        state.resetForNewRun(app: .shakespeare)
        for ev in parsedEvents {
            state.apply(ev)
        }
        XCTAssertEqual(state.scriptText, "Loose pea gravel ")
        XCTAssertEqual(state.caughtBugCount, 1)
        XCTAssertEqual(state.fixedBugCount, 1)
        XCTAssertEqual(state.orderedShots.count, 1)
        let shotState = try XCTUnwrap(state.shots["sc01_sh01"])
        XCTAssertEqual(shotState.previewRevision, 2)
        XCTAssertEqual(shotState.bestThumbnailPath, "/tmp/keyframe_0001.png")
        XCTAssertEqual(shotState.score, 9)
        XCTAssertEqual(state.globalPreviewRevision, 2)
        state.markFinished(succeeded: true)
        XCTAssertFalse(state.isActive)
        XCTAssertFalse(state.isStreamingText)
        XCTAssertEqual(state.progress, 1.0)
    }

    func testFlexibleISO8601DateDecodingAndSchemaOmission() throws {
        // LLM Shotlist schema must omit created_at so xgrammar never lets models invent malformed date strings.
        let schemaObj = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(StudioJSONSchemas.shotlistV1.utf8)) as? [String: Any]
        )
        let props = try XCTUnwrap(schemaObj["properties"] as? [String: Any])
        XCTAssertNil(props["created_at"], "Shotlist xgrammar schema must not include created_at")

        // AtomicIO decoder still gracefully accepts fractional ISO-8601, date-only, and standard ISO-8601 timestamps.
        let decoder = AtomicIO.makeDecoder()
        for dateStr in ["2026-12-22T12:34:56Z", "2026-12-22T12:34:56.789Z", "2026-12-22", "2026-12-22 12:34:56"] {
            let json = """
            {"schema_version":"1.0","project_id":"p","title":"T","fps":24,"resolution":{"width":704,"height":512},"created_at":"\(dateStr)","shots":[]}
            """
            let decoded = try decoder.decode(Shotlist.self, from: Data(json.utf8))
            XCTAssertNotNil(decoded.createdAt, "Failed to parse flexible date '\(dateStr)'")
        }
    }
}



