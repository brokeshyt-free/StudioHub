import Foundation
import XCTest
@testable import ShakespeareCore
import StudioContract

// MARK: - Test doubles

/// Replays scripted replies per pass (narration / shot list / revision). When a pass has no
/// scripted reply left, it answers like the mock backend and reports that the model stopped itself.
private final class ScriptedBackend: LLMBackend, @unchecked Sendable {
    enum Step {
        case reply(LLMReply)
        case fail(String)
    }

    enum Pass: Equatable {
        case narration
        case shotlist
        case revise
    }

    struct Call {
        let pass: Pass
        let system: String
        let prompt: String
        let options: GenerationOptions
    }

    private let lock = NSLock()
    private var narrationSteps: [Step]
    private var shotlistSteps: [Step]
    private var reviseSteps: [Step]
    private var recorded: [Call] = []
    private let inner: MockLLMBackend
    var identifier: String { "scripted-test" }

    init(narration: [Step] = [], shotlist: [Step] = [], revise: [Step] = [], injectSlop: Bool = false) {
        self.narrationSteps = narration
        self.shotlistSteps = shotlist
        self.reviseSteps = revise
        self.inner = MockLLMBackend(injectSlopOnFirstDraft: injectSlop)
    }

    var calls: [Call] { lock.withLock { recorded } }

    func calls(_ pass: Pass) -> [Call] {
        calls.filter { $0.pass == pass }
    }

    func generate(system: String, prompt: String, options: GenerationOptions) async throws -> String {
        try await generateReply(system: system, prompt: prompt, options: options, onToken: nil).text
    }

    func generateReply(
        system: String,
        prompt: String,
        options: GenerationOptions,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> LLMReply {
        let pass: Pass
        if system.contains("technical 3D director") {
            pass = .shotlist
        } else if system.hasPrefix("Return ONLY the fixed Shot v1 JSON") {
            pass = .revise
        } else {
            pass = .narration
        }
        let step: Step? = lock.withLock { () -> Step? in
            recorded.append(Call(pass: pass, system: system, prompt: prompt, options: options))
            switch pass {
            case .narration: return narrationSteps.isEmpty ? nil : narrationSteps.removeFirst()
            case .shotlist: return shotlistSteps.isEmpty ? nil : shotlistSteps.removeFirst()
            case .revise: return reviseSteps.isEmpty ? nil : reviseSteps.removeFirst()
            }
        }
        switch step {
        case .reply(let reply):
            onToken?(reply.text)
            return reply
        case .fail(let message):
            throw NSError(domain: "ScriptedBackend", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        case nil:
            let text = try await inner.generate(system: system, prompt: prompt, options: options)
            onToken?(text)
            return LLMReply(text: text, finishReason: .stop)
        }
    }
}

/// Collects log lines, live events and the two report callbacks of one run.
private final class RunCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var eventList: [StudioLiveEvent] = []
    private var lineList: [String] = []
    private var attemptList: [WriterAttemptReport] = []
    private var fallbackList: [WriterFallback] = []

    func add(_ event: StudioLiveEvent) { lock.withLock { eventList.append(event) } }
    func add(_ line: String) { lock.withLock { lineList.append(line) } }
    func add(_ attempt: WriterAttemptReport) { lock.withLock { attemptList.append(attempt) } }
    func add(_ fallback: WriterFallback) { lock.withLock { fallbackList.append(fallback) } }

    var events: [StudioLiveEvent] { lock.withLock { eventList } }
    var lines: [String] { lock.withLock { lineList } }
    var attempts: [WriterAttemptReport] { lock.withLock { attemptList } }
    var fallbacks: [WriterFallback] { lock.withLock { fallbackList } }
}

final class WriterSafetyNetTests: XCTestCase {

    // MARK: - Helpers

    /// What the MLX helper returns after it stops a reply that turned into blanks.
    private static func blankReply(_ visiblePrefix: String = "{\"schema_version\":\"1.0\",") -> LLMReply {
        LLMReply(
            text: visiblePrefix + String(repeating: " ", count: 200),
            finishReason: .blankRun,
            completionTokens: 208,
            blankRunChars: 200
        )
    }

    private static func encode(_ list: Shotlist) throws -> String {
        String(data: try AtomicIO.makeEncoder().encode(list), encoding: .utf8) ?? "{}"
    }

    private static func goodShot(id: String, code: String = "ramp = box(6.0, 20.0, 0.8) | align_z0(0)") -> Shot {
        Shot(
            shotID: id,
            beatID: "b01",
            narration: "Loose gravel stops the truck.",
            durationSec: 4.0,
            frameCount: 97,
            motionMode: .keyframeI2V,
            blockout: Blockout(
                scultaCode: code,
                camera: CameraSpec(lensMM: 35, eyeM: [10, -9, 3], targetM: [0, 1, 2.4]),
                renderPasses: [.depth, .lineart]
            ),
            controlnet: ControlNetSpec(surfacePrompt: "weathered red truck, grey gravel", negativePrompt: "text"),
            motionPrompt: "truck climbs slowly into gravel"
        )
    }

    /// A stand-in for the `sculta` binary: rejects any code that calls `cube(` or contains a
    /// backslash (the real sculta 0.4.7 answers "unexpected character '\'"), accepts the rest.
    private func makeFakeSculta() throws -> ScultaRunner {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-sculta-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sculta")
        let script = """
        #!/bin/sh
        code=$(cat)
        if printf '%s' "$code" | grep -q 'cube('; then
          printf '%s\\n' '{"ok":false,"error":"unknown function cube on line 1"}'
          exit 1
        fi
        if printf '%s' "$code" | grep -qF '\\'; then
          printf '%s\\n' '{"ok":false,"error":"line 1: unexpected character"}'
          exit 1
        fi
        printf '%s\\n' '{"ok":true}'
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return ScultaRunner(binaryURL: url)
    }

    private func shortBrief(_ id: String, seconds: Double = 5, topic: String = "Pea gravel arrestor bed stops a runaway truck.") -> ScriptBrief {
        ScriptBrief(projectID: id, title: "Runaway Ramp", topic: topic, targetDurationSec: seconds)
    }

    // MARK: - Blank replies and retries

    func testBlankRunOnFirstShotlistTryRetriesWithoutJSONForcingAndSameTokenLimit() async throws {
        let backend = ScriptedBackend(shotlist: [.reply(Self.blankReply())])
        let collector = RunCollector()
        let agent = ScriptAgent(
            backend: backend,
            onFailedAttempt: { collector.add($0) },
            onFallback: { collector.add($0) }
        )
        let output = try await agent.run(
            brief: shortBrief("blank_retry"),
            log: { collector.add($0) },
            onEvent: { collector.add($0) }
        )

        let tries = backend.calls(.shotlist)
        XCTAssertEqual(tries.count, 2, "A blank reply gets exactly one more try")
        XCTAssertNotNil(tries[0].options.jsonSchema, "Try 1 uses JSON forcing")
        XCTAssertNil(tries[1].options.jsonSchema, "Try 2 must remove JSON forcing")
        XCTAssertNil(tries[1].options.gbnfGrammar)
        XCTAssertEqual(tries[1].options.maxTokens, tries[0].options.maxTokens, "Blanks are never a reason to raise the token limit")
        XCTAssertEqual(tries[1].options.maxContextTokens, tries[0].options.maxContextTokens)
        XCTAssertEqual(tries[1].prompt, tries[0].prompt, "After blanks the same request is sent again, not a 'repair' of blanks")

        XCTAssertEqual(output.shotlist.shots.count, 2, "Try 2 gave the model's own shot list")
        XCTAssertTrue(output.fallbacks.isEmpty, "The model recovered, so the app did not step in: \(output.fallbacks)")
        XCTAssertEqual(output.failedAttempts.count, 1)
        let failed = try XCTUnwrap(output.failedAttempts.first)
        XCTAssertEqual(failed.step, "shotlist")
        XCTAssertEqual(failed.attempt, 1)
        XCTAssertEqual(failed.outcome, "blank_run")
        XCTAssertEqual(failed.finishReason, "blank_run")
        XCTAssertEqual(failed.blankRunChars, 200)
        XCTAssertTrue(failed.jsonForcing)
        XCTAssertEqual(failed.backend, "scripted-test")
        XCTAssertTrue(failed.rawReply.hasPrefix("{\"schema_version\""))
        XCTAssertEqual(output.llmCalls, 3)
        XCTAssertTrue(output.usedShortPath)

        XCTAssertEqual(collector.attempts, output.failedAttempts, "onFailedAttempt gets every failed try")
        XCTAssertTrue(collector.fallbacks.isEmpty)
        XCTAssertTrue(collector.lines.contains(where: { $0.hasPrefix("[try] shotlist try 1 failed (blank_run, JSON forcing on)") }), "\(collector.lines)")
        XCTAssertTrue(collector.events.contains(where: { $0.kind == .issue && $0.category == "blank_run" && $0.severity == .error }))
        XCTAssertTrue(collector.events.contains(where: { $0.kind == .issue && $0.category == "repair" && $0.severity == .fixed }))
    }

    func testCutOffMidContentRaisesTokenLimitButEarlyStopDoesNot() async throws {
        let cut = "{\"schema_version\":\"1.0\",\"project_id\":\"cut\",\"shots\":[{\"shot_id\":\"s1\",\"mo"

        // Hit the token limit while still writing real content: the limit goes up for try 2.
        let lengthBackend = ScriptedBackend(shotlist: [.reply(LLMReply(text: cut, finishReason: .length, completionTokens: 1792))])
        let lengthOut = try await ScriptAgent(backend: lengthBackend).run(brief: shortBrief("cut_length"))
        let lengthTries = lengthBackend.calls(.shotlist)
        XCTAssertEqual(lengthTries.count, 2)
        XCTAssertGreaterThan(lengthTries[1].options.maxTokens, lengthTries[0].options.maxTokens)
        XCTAssertTrue(lengthTries[1].prompt.hasPrefix("Your previous Shotlist v1 JSON was truncated"))
        XCTAssertNil(lengthTries[1].options.jsonSchema)
        XCTAssertEqual(lengthOut.failedAttempts.first?.outcome, "cut_off")
        XCTAssertTrue(lengthOut.fallbacks.isEmpty)

        // The model ended the reply itself with the JSON unfinished: more tokens would not help.
        let stopBackend = ScriptedBackend(shotlist: [.reply(LLMReply(text: cut, finishReason: .stop, completionTokens: 40))])
        let stopOut = try await ScriptAgent(backend: stopBackend).run(brief: shortBrief("cut_stop"))
        let stopTries = stopBackend.calls(.shotlist)
        XCTAssertEqual(stopTries.count, 2)
        XCTAssertEqual(stopTries[1].options.maxTokens, stopTries[0].options.maxTokens)
        XCTAssertTrue(stopTries[1].prompt.hasPrefix("Fix this Shotlist v1 JSON decode error"))
        let stopFailed = try XCTUnwrap(stopOut.failedAttempts.first)
        XCTAssertEqual(stopFailed.outcome, "invalid_json")
        XCTAssertTrue(stopFailed.detail.contains("ended its reply before the JSON was complete"), stopFailed.detail)
        XCTAssertFalse(stopFailed.detail.contains("max_tokens"), "Must not blame the token limit when the model stopped itself")
    }

    func testBlankNarrationGetsOneSimplerTryThenTheUsersOwnText() async throws {
        // One blank reply: the second try uses the short instructions and succeeds.
        let recovering = ScriptedBackend(narration: [.reply(Self.blankReply(""))])
        let recovered = try await ScriptAgent(backend: recovering).run(brief: shortBrief("narr_retry"))
        let narrationTries = recovering.calls(.narration)
        XCTAssertEqual(narrationTries.count, 2)
        XCTAssertTrue(narrationTries[0].system.contains("documentary scriptwriter"))
        XCTAssertTrue(narrationTries[1].system.hasPrefix("You write short spoken narration"))
        XCTAssertEqual(narrationTries[1].options.maxTokens, narrationTries[0].options.maxTokens)
        XCTAssertEqual(narrationTries[1].options.dryMultiplier, 0.0)
        XCTAssertFalse(narrationTries[1].options.antislopEnabled)
        XCTAssertTrue(recovered.script.contains("pea gravel"))
        XCTAssertTrue(recovered.fallbacks.isEmpty)
        XCTAssertEqual(recovered.failedAttempts.map(\.step), ["narration"])

        // Two blank replies: the user's own text becomes the narration and the run carries on.
        let stuck = ScriptedBackend(narration: [.reply(Self.blankReply("")), .reply(LLMReply(text: "", finishReason: .stop))])
        let collector = RunCollector()
        let topic = "Pea gravel arrestor bed stops a runaway truck."
        let out = try await ScriptAgent(backend: stuck).run(
            brief: shortBrief("narr_topic", topic: topic),
            log: { collector.add($0) },
            onEvent: { collector.add($0) }
        )
        XCTAssertEqual(stuck.calls(.narration).count, 2)
        XCTAssertEqual(out.script, topic)
        XCTAssertEqual(out.fallbacks.map(\.kind), [WriterFallback.narrationFromTopic])
        XCTAssertEqual(out.failedAttempts.map(\.outcome), ["blank_run", "empty"])
        XCTAssertEqual(stuck.calls(.shotlist).count, 1, "The shot list is still written by the model")
        XCTAssertTrue(collector.lines.contains(where: { $0.hasPrefix("[fallback] writer: Narration taken from your own text") }), "\(collector.lines)")
        XCTAssertTrue(collector.events.contains(where: { $0.kind == .issue && $0.category == "fallback" && $0.severity == .warning }))
        XCTAssertTrue(collector.events.contains(where: { $0.kind == .stage && $0.stage == "done" && ($0.title ?? "").contains("app stepped in") }))
    }

    // MARK: - Finishing without the model

    func testTwoFailedShotlistTriesGiveAnAppBuiltShotlist() async throws {
        let backend = ScriptedBackend(shotlist: [
            .reply(Self.blankReply()),
            .reply(LLMReply(text: "Sure! Here is the shot list you asked for.", finishReason: .stop))
        ])
        let collector = RunCollector()
        let realSculta = try? ScultaRunner.locate()
        let agent = ScriptAgent(backend: backend, sculta: realSculta, onFallback: { collector.add($0) })
        let brief = shortBrief("app_built", seconds: 5)
        let output = try await agent.run(brief: brief, log: { collector.add($0) }, onEvent: { collector.add($0) })

        XCTAssertEqual(backend.calls(.shotlist).count, 2, "Two tries, then the app finishes the job")
        XCTAssertEqual(output.llmCalls, 3)
        XCTAssertEqual(output.failedAttempts.map(\.outcome), ["blank_run", "invalid_json"])
        XCTAssertEqual(output.fallbacks.map(\.kind), [WriterFallback.appBuiltShotlist])
        XCTAssertEqual(collector.fallbacks, output.fallbacks)

        XCTAssertFalse(output.shotlist.shots.isEmpty)
        XCTAssertTrue(ShotlistValidator().validate(output.shotlist).isEmpty)
        XCTAssertEqual(output.shotlist.projectID, "app_built")
        XCTAssertEqual(output.shotlist.title, "Runaway Ramp")
        XCTAssertEqual(output.shotlist.stylePreset, brief.stylePreset)
        XCTAssertEqual(output.shotlist.shots.reduce(0) { $0 + $1.durationSec }, 5.0, accuracy: 0.5)
        for shot in output.shotlist.shots {
            XCTAssertEqual(shot.motionMode, .stillParallax)
            XCTAssertEqual(shot.blockout.scultaCode, ShotlistRepair.defaultSceneCode)
            XCTAssertFalse(shot.narration.isEmpty)
            XCTAssertTrue(output.script.contains(shot.narration), "Shot narration must come from the narration text")
        }
        if let realSculta {
            for shot in output.shotlist.shots {
                let res = try realSculta.eval(code: shot.blockout.scultaCode ?? "", strict: true, critique: true)
                XCTAssertTrue(res.isSuccess, "Default scene must pass real sculta: \(res.errorSummary)")
            }
        }

        XCTAssertTrue(collector.lines.contains(where: { $0.hasPrefix("[fallback] writer: Shot list built by the app") }), "\(collector.lines)")
        XCTAssertTrue(collector.lines.contains(where: { $0.contains("The app stepped in 1 time(s)") }))
        XCTAssertFalse(collector.lines.contains(where: { $0.contains("Validated") && $0.contains("cleanly") }))
        let labelled = collector.events.filter { $0.kind == .issue && $0.category == "fallback" }
        XCTAssertEqual(labelled.count, 1)
        XCTAssertEqual(labelled.first?.title, "Shot list built by the app")
    }

    func testBackendFailureUsesTopicTextAndMakesNoFurtherCalls() async throws {
        let backend = ScriptedBackend(narration: [.fail("Model type qwen4_moe not supported.")])
        let topic = "**Runaway ramps** stop trucks. [SFX: gravel] A bed of loose gravel does the work."
        let output = try await ScriptAgent(backend: backend).run(brief: shortBrief("backend_down", seconds: 8, topic: topic))

        XCTAssertEqual(backend.calls.count, 1, "A backend that cannot run is not called again")
        XCTAssertEqual(output.llmCalls, 1)
        XCTAssertEqual(output.fallbacks.map(\.kind), [WriterFallback.narrationFromTopic, WriterFallback.appBuiltShotlist])
        XCTAssertEqual(output.script, "Runaway ramps stop trucks. A bed of loose gravel does the work.")
        XCTAssertTrue(ShotlistValidator().validate(output.shotlist).isEmpty)
        XCTAssertFalse(output.shotlist.shots.isEmpty)
        let failed = try XCTUnwrap(output.failedAttempts.first)
        XCTAssertEqual(output.failedAttempts.count, 1)
        XCTAssertEqual(failed.outcome, "backend_error")
        XCTAssertEqual(failed.finishReason, "none")
        XCTAssertTrue(failed.detail.contains("qwen4_moe"))
        XCTAssertTrue(output.fallbacks[0].detail.contains("qwen4_moe"))
    }

    func testBackendErrorWithJSONForcingGetsOneTryWithoutIt() async throws {
        // The failure may come from the JSON forcing itself (a grammar library problem).
        let backend = ScriptedBackend(shotlist: [.fail("'mlx.core.Dtype' object is not callable")])
        let output = try await ScriptAgent(backend: backend).run(brief: shortBrief("forcing_error"))
        let tries = backend.calls(.shotlist)
        XCTAssertEqual(tries.count, 2)
        XCTAssertNotNil(tries[0].options.jsonSchema)
        XCTAssertNil(tries[1].options.jsonSchema)
        XCTAssertEqual(output.shotlist.shots.count, 2)
        XCTAssertTrue(output.fallbacks.isEmpty)
        XCTAssertEqual(output.failedAttempts.map(\.outcome), ["backend_error"])

        // Failing again without JSON forcing: nothing left to remove, the app builds the list.
        let dead = ScriptedBackend(shotlist: [.fail("load failed"), .fail("load failed")])
        let deadOut = try await ScriptAgent(backend: dead).run(brief: shortBrief("forcing_error_twice"))
        XCTAssertEqual(dead.calls(.shotlist).count, 2)
        XCTAssertEqual(deadOut.fallbacks.map(\.kind), [WriterFallback.appBuiltShotlist])
        XCTAssertTrue(ShotlistValidator().validate(deadOut.shotlist).isEmpty)
    }

    func testInvalidFieldsFromTheModelAreCorrectedAndValidPartsKept() async throws {
        var bad = Self.goodShot(id: "sc01_sh01")
        bad.narration = "**Watch** the truck sink [SFX: crunch] " + Array(repeating: "gravel", count: 40).joined(separator: " ") + "."
        bad.frameCount = 50
        bad.blockout.camera.lensMM = 5
        bad.controlnet.surfacePrompt = "red truck, fisheye low angle, overcast"
        bad.motionPrompt = "truck sinks while background music swells"
        let good = Self.goodShot(id: "sc01_sh02", code: "lane = box(6.0, 12.0, 0.3) | align_z0(0)")
        let json = try Self.encode(Shotlist(projectID: "fix_fields", title: "Runaway Ramp", shots: [bad, good]))
        let reply = LLMReply(text: json, finishReason: .stop)

        let backend = ScriptedBackend(shotlist: [.reply(reply), .reply(reply)])
        // Two 4-second shots for an 8-second clip, so the clip-length fit has nothing to change.
        let output = try await ScriptAgent(backend: backend).run(brief: shortBrief("fix_fields", seconds: 8))

        XCTAssertEqual(backend.calls(.shotlist).count, 2)
        XCTAssertTrue(backend.calls(.shotlist)[1].prompt.hasPrefix("Repair these Shotlist v1 errors"))
        XCTAssertEqual(output.failedAttempts.map(\.outcome), ["invalid_shotlist", "invalid_shotlist"])
        XCTAssertFalse(output.failedAttempts[0].errors.isEmpty)
        XCTAssertEqual(output.fallbacks.map(\.kind), [WriterFallback.shotFieldsFixed], "Only the broken shot is touched: \(output.fallbacks)")
        XCTAssertEqual(output.fallbacks.first?.shotID, "sc01_sh01")
        XCTAssertTrue(ShotlistValidator().validate(output.shotlist).isEmpty)

        XCTAssertEqual(output.shotlist.shots.map(\.shotID), ["sc01_sh01", "sc01_sh02"])
        let fixed = output.shotlist.shots[0]
        XCTAssertEqual(fixed.frameCount, 97)
        XCTAssertEqual(fixed.blockout.camera.lensMM, 12)
        XCTAssertEqual(fixed.blockout.camera.eyeM, [10, -9, 3], "A valid camera position is kept")
        XCTAssertEqual(fixed.blockout.scultaCode, bad.blockout.scultaCode, "The model's 3D code is kept")
        XCTAssertEqual(fixed.motionMode, .keyframeI2V)
        XCTAssertTrue(fixed.narration.hasPrefix("Watch the truck sink gravel"))
        XCTAssertLessThanOrEqual(ShotlistRepair.wordCount(fixed.narration), ShotlistValidator.maxNarrationWords(durationSec: 4, voiceSpeed: 1))
        XCTAssertEqual(fixed.controlnet.surfacePrompt, "red truck, overcast")
        XCTAssertFalse(fixed.motionPrompt.lowercased().contains("music"))
        XCTAssertEqual(output.shotlist.shots[1], good, "A shot that was already valid is not changed")
    }

    func testShotWith3DCodeThatDoesNotRunGetsTheDefaultScene() async throws {
        let sculta = try makeFakeSculta()
        let broken = Self.goodShot(id: "sc01_sh01", code: "block = cube(2, 2, 2)")
        let fine = Self.goodShot(id: "sc01_sh02", code: "lane = box(6.0, 12.0, 0.3) | align_z0(0)")
        let json = try Self.encode(Shotlist(projectID: "default_scene", title: "Runaway Ramp", shots: [broken, fine]))
        let reply = LLMReply(text: json, finishReason: .stop)

        let backend = ScriptedBackend(shotlist: [.reply(reply), .reply(reply)])
        let collector = RunCollector()
        let output = try await ScriptAgent(backend: backend, sculta: sculta).run(
            brief: shortBrief("default_scene", seconds: 8),
            log: { collector.add($0) },
            onEvent: { collector.add($0) }
        )

        XCTAssertEqual(backend.calls(.shotlist).count, 2)
        let repairPrompt = backend.calls(.shotlist)[1].prompt
        XCTAssertTrue(repairPrompt.contains("unknown function cube"), "The model is told what sculta said")
        XCTAssertTrue(repairPrompt.contains("For sculta_code fixes"))
        XCTAssertEqual(output.fallbacks.map(\.kind), [WriterFallback.defaultScene])
        XCTAssertEqual(output.fallbacks.first?.shotID, "sc01_sh01")
        XCTAssertEqual(output.shotlist.shots[0].blockout.scultaCode, ShotlistRepair.defaultSceneCode)
        XCTAssertEqual(output.shotlist.shots[0].blockout.camera, ShotlistRepair.defaultCamera)
        XCTAssertEqual(output.shotlist.shots[0].narration, broken.narration, "Only the 3D scene is replaced")
        XCTAssertEqual(output.shotlist.shots[0].motionMode, .keyframeI2V)
        XCTAssertEqual(output.shotlist.shots[1], fine, "The shot whose 3D code runs keeps the model's scene")
        for shot in output.shotlist.shots {
            XCTAssertTrue(try sculta.eval(code: shot.blockout.scultaCode ?? "").isSuccess)
        }
        XCTAssertTrue(collector.lines.contains(where: { $0.hasPrefix("[fallback] writer: Default 3D scene used (sc01_sh01)") }), "\(collector.lines)")
        XCTAssertTrue(collector.events.contains(where: { $0.kind == .issue && $0.category == "fallback" && $0.shotID == "sc01_sh01" }))
    }

    func testModelFixes3DCodeOnSecondTryWithoutAnyFallback() async throws {
        let sculta = try makeFakeSculta()
        let broken = Self.goodShot(id: "sc01_sh01", code: "block = cube(2, 2, 2)")
        let json = try Self.encode(Shotlist(projectID: "model_fix", title: "Runaway Ramp", shots: [broken]))
        // Try 1 has bad 3D code; try 2 is answered by the mock with a valid shot list.
        let backend = ScriptedBackend(shotlist: [.reply(LLMReply(text: json, finishReason: .stop))])
        let output = try await ScriptAgent(backend: backend, sculta: sculta).run(brief: shortBrief("model_fix"))
        XCTAssertEqual(backend.calls(.shotlist).count, 2)
        XCTAssertTrue(output.fallbacks.isEmpty)
        XCTAssertEqual(output.failedAttempts.map(\.outcome), ["invalid_shotlist"])
        XCTAssertEqual(output.shotlist.shots.count, 2)
    }

    func testMissingScultaBinaryDoesNotEndTheRun() async throws {
        let missing = ScultaRunner(binaryURL: URL(fileURLWithPath: "/nonexistent/dir/sculta"))
        let collector = RunCollector()
        let output = try await ScriptAgent(backend: MockLLMBackend(injectSlopOnFirstDraft: false), sculta: missing).run(
            brief: shortBrief("no_sculta"),
            log: { collector.add($0) }
        )
        XCTAssertEqual(output.shotlist.shots.count, 2)
        XCTAssertTrue(output.fallbacks.isEmpty)
        XCTAssertEqual(collector.lines.filter { $0.hasPrefix("[note] Could not run sculta") }.count, 1, "\(collector.lines)")
    }

    // MARK: - Short path

    func testShortClipTakesOnePassWithStyleFindingsAsNotes() async throws {
        let backend = ScriptedBackend(injectSlop: true)
        let collector = RunCollector()
        let output = try await ScriptAgent(backend: backend).run(
            brief: shortBrief("short_path", seconds: 10),
            log: { collector.add($0) },
            onEvent: { collector.add($0) }
        )

        XCTAssertTrue(output.usedShortPath)
        XCTAssertEqual(output.llmCalls, 2, "One narration pass and one shot-list pass")
        XCTAssertEqual(backend.calls(.narration).count, 1)
        XCTAssertEqual(backend.calls(.shotlist).count, 1)
        XCTAssertEqual(output.rewritePassesUsed, 0)
        XCTAssertTrue(output.beats.isEmpty)
        XCTAssertTrue(output.script.contains("tapestry"), "The narration is kept as written; style findings do not trigger a rewrite")
        XCTAssertFalse(output.slopReport.issues.isEmpty)
        XCTAssertTrue(output.fallbacks.isEmpty)
        XCTAssertEqual(output.shotlist.shots.count, 2)

        let narrationCall = backend.calls(.narration)[0]
        XCTAssertTrue(narrationCall.prompt.hasPrefix("Write the spoken narration for a 10-second clip: about 24 words, 38 at most."))
        XCTAssertEqual(narrationCall.options.maxTokens, 320, "Sized to the clip (24 words), not the long-form minimum")
        let shotlistCall = backend.calls(.shotlist)[0]
        XCTAssertEqual(shotlistCall.options.maxTokens, 3072)
        XCTAssertTrue(shotlistCall.system.contains("This is a short clip: use 1 to 4 shots"))

        let events = collector.events
        XCTAssertFalse(events.contains(where: { $0.kind == .stage && ($0.stage == "beats" || $0.stage == "rewrite") }))
        let notes = events.filter { $0.kind == .issue && $0.category == "style_note" }
        XCTAssertFalse(notes.isEmpty)
        XCTAssertTrue(notes.allSatisfy { $0.severity == .info }, "Style findings on a short clip are notes, not errors")
        XCTAssertFalse(events.contains(where: { $0.kind == .issue && $0.category == "cliche" }))
        XCTAssertTrue(collector.lines.contains(where: { $0.hasPrefix("[1/3] Writing narration in one pass") }))
        XCTAssertTrue(collector.lines.contains(where: { $0.hasPrefix("[2/3] Narration ready") && $0.contains("style note(s), not blocking") }))
        XCTAssertTrue(collector.lines.contains(where: { $0.hasPrefix("[3/3] Validated 2 shots cleanly") }))

        // A five-second clip gets an even smaller budget.
        let five = ScriptedBackend()
        _ = try await ScriptAgent(backend: five).run(brief: shortBrief("short_five", seconds: 5))
        XCTAssertEqual(five.calls(.narration)[0].options.maxTokens, 256)
        XCTAssertEqual(five.calls(.shotlist)[0].options.maxTokens, 1792)
        XCTAssertTrue(five.calls(.shotlist)[0].system.contains("use 1 to 2 shots"))
    }

    func testShortPathLimitAndOverlongNarrationIsTrimmed() async throws {
        // 15 s is still short; 16 s takes the outline + rewrite path.
        let atLimit = try await ScriptAgent(backend: ScriptedBackend()).run(brief: shortBrief("limit_15", seconds: 15))
        XCTAssertTrue(atLimit.usedShortPath)
        let above = ScriptedBackend()
        let aboveOut = try await ScriptAgent(backend: above).run(brief: shortBrief("limit_16", seconds: 16))
        XCTAssertFalse(aboveOut.usedShortPath)
        XCTAssertEqual(above.calls(.narration).count, 2, "Outline + narration")
        XCTAssertFalse(aboveOut.beats.isEmpty)

        // A narration far too long for five seconds is shortened at a sentence end and labelled.
        let long = (1...12).map { "Sentence number \($0) adds four more words." }.joined(separator: " ")
        let wordy = ScriptedBackend(narration: [.reply(LLMReply(text: long, finishReason: .stop))])
        let out = try await ScriptAgent(backend: wordy).run(brief: shortBrief("wordy", seconds: 5))
        let budget = ShotlistValidator.maxNarrationWords(durationSec: 5, voiceSpeed: 1)
        XCTAssertLessThanOrEqual(ShotlistRepair.wordCount(out.script), budget)
        XCTAssertTrue(out.script.hasSuffix("."))
        XCTAssertTrue(long.hasPrefix(out.script), "Trimming keeps whole sentences from the start")
        XCTAssertEqual(out.fallbacks.map(\.kind), [WriterFallback.narrationTrimmed])
    }

    // MARK: - Revision

    func testReviseShotDropsJSONForcingOnRetryAndRaisesLimitOnlyWhenCutOff() async throws {
        let initial = try await ScriptAgent(backend: MockLLMBackend(injectSlopOnFirstDraft: false)).run(brief: shortBrief("revise_base"))
        let feedback = RenderFeedback(projectID: "revise_base", shotID: "sc01_sh01", reason: .blackFrame, details: "too dark")

        let blank = ScriptedBackend(revise: [.reply(Self.blankReply("{"))])
        let revised = try await ScriptAgent(backend: blank).reviseShot(shotlist: initial.shotlist, feedback: feedback)
        let blankTries = blank.calls(.revise)
        XCTAssertEqual(blankTries.count, 2)
        XCTAssertNotNil(blankTries[0].options.jsonSchema)
        XCTAssertNil(blankTries[1].options.jsonSchema)
        XCTAssertEqual(blankTries[1].options.maxTokens, blankTries[0].options.maxTokens)
        XCTAssertEqual(blankTries[1].prompt, blankTries[0].prompt)
        XCTAssertTrue(revised.shots[0].blockout.scultaCode?.contains("2.5") ?? false)

        let cut = ScriptedBackend(revise: [.reply(LLMReply(text: "{\"shot_id\":\"sc01_sh01\",\"narr", finishReason: .length))])
        _ = try await ScriptAgent(backend: cut).reviseShot(shotlist: initial.shotlist, feedback: feedback)
        let cutTries = cut.calls(.revise)
        XCTAssertEqual(cutTries.count, 2)
        XCTAssertEqual(cutTries[0].options.maxTokens, 1536)
        XCTAssertEqual(cutTries[1].options.maxTokens, 2304)
        XCTAssertTrue(cutTries[1].prompt.hasPrefix("Your previous Shot JSON was truncated"))
    }

    // MARK: - Reply rules

    func testReplyProblemVisibleTextAndCutOffRules() {
        XCTAssertEqual(ScriptAgent.visibleText("<think>plan the answer</think>\n Hello there. "), "Hello there.")
        XCTAssertEqual(ScriptAgent.visibleText("<think>only thinking</think>"), "", "A reply that is only thinking has no visible text")

        XCTAssertEqual(ScriptAgent.replyProblem(LLMReply(text: "  \n\t ", finishReason: .stop))?.kind, "empty")
        XCTAssertEqual(ScriptAgent.replyProblem(LLMReply(text: "<think>hm</think>", finishReason: .stop))?.kind, "empty")
        let blank = ScriptAgent.replyProblem(LLMReply(text: "{", finishReason: .blankRun, blankRunChars: 200))
        XCTAssertEqual(blank?.kind, "blank_run")
        XCTAssertTrue(blank?.detail.contains("200") ?? false)
        XCTAssertEqual(ScriptAgent.replyProblem(LLMReply(text: "ab ab ab ab", finishReason: .repeatRun))?.kind, "repeat_run")
        XCTAssertNil(ScriptAgent.replyProblem(LLMReply(text: "Fine.", finishReason: .length)))
        XCTAssertNil(ScriptAgent.replyProblem(LLMReply(text: "Fine.")))

        let cut = "{\"shots\":[{\"shot_id\":\"s1\",\"mo"
        XCTAssertTrue(ScriptAgent.wasCutOffMidContent(LLMReply(text: cut, finishReason: .length), json: cut))
        XCTAssertTrue(ScriptAgent.wasCutOffMidContent(LLMReply(text: cut, finishReason: .unknown), json: cut), "Backends that give no reason fall back to the shape of the JSON")
        XCTAssertFalse(ScriptAgent.wasCutOffMidContent(LLMReply(text: cut, finishReason: .stop), json: cut))
        XCTAssertFalse(ScriptAgent.wasCutOffMidContent(LLMReply(text: cut, finishReason: .blankRun), json: cut))
        XCTAssertFalse(ScriptAgent.wasCutOffMidContent(LLMReply(text: cut, finishReason: .repeatRun), json: cut))
        XCTAssertFalse(ScriptAgent.wasCutOffMidContent(LLMReply(text: "{\"a\":1}", finishReason: .unknown), json: "{\"a\":1}"))

        XCTAssertTrue(LLMFinishReason.blankRun.isRunaway)
        XCTAssertTrue(LLMFinishReason.repeatRun.isRunaway)
        XCTAssertFalse(LLMFinishReason.length.isRunaway)
    }

    func testMLXReplyFieldsAndFinishLineParsing() {
        let reply = MLXLMSubprocessBackend.makeReply(
            text: "{",
            fields: ["ok": true, "finish_reason": "blank_run", "completion_tokens": 212, "blank_run_chars": 200]
        )
        XCTAssertEqual(reply.text, "{")
        XCTAssertEqual(reply.finishReason, .blankRun)
        XCTAssertEqual(reply.completionTokens, 212)
        XCTAssertEqual(reply.blankRunChars, 200)

        XCTAssertEqual(MLXLMSubprocessBackend.makeReply(text: "x", fields: [:]).finishReason, .unknown, "An older helper sends no reason")
        XCTAssertEqual(MLXLMSubprocessBackend.makeReply(text: "x", fields: ["finish_reason": "brand_new"]).finishReason, .unknown)

        let stderr = "[backend] mlx-lm model=demo\n[finish] {\"finish_reason\": \"length\", \"completion_tokens\": 512, \"blank_run_chars\": 0}\n[guard] note"
        let split = MLXLMSubprocessBackend.splitFinishLine(fromStderr: stderr)
        XCTAssertEqual(split.visible, "[backend] mlx-lm model=demo\n[guard] note", "The [finish] line is for the app, not for the user's log")
        XCTAssertEqual(MLXLMSubprocessBackend.makeReply(text: "t", fields: split.fields).finishReason, .length)
        XCTAssertEqual(MLXLMSubprocessBackend.makeReply(text: "t", fields: split.fields).completionTokens, 512)

        let none = MLXLMSubprocessBackend.splitFinishLine(fromStderr: "plain line\n")
        XCTAssertEqual(none.visible, "plain line\n")
        XCTAssertTrue(none.fields.isEmpty)
    }

    // MARK: - Repair helpers

    func testFixShotClearsEveryRuleTheValidatorChecks() {
        let broken = Shot(
            shotID: "s1",
            beatID: "b1",
            narration: "VO: **Watch** [SFX: boom] (pause) " + Array(repeating: "word", count: 80).joined(separator: " "),
            durationSec: 40.0,
            frameCount: 50,
            motionMode: .keyframeI2V,
            blockout: Blockout(
                unit: "cm",
                scultaCode: "   ",
                assets: [AssetRef(id: "a1", path: "a.obj", dimensionsM: [1, -1, 1], positionM: [0, 0], rotationDeg: [0, 0, 0])],
                camera: CameraSpec(lensMM: 500, eyeM: [1, 1], targetM: [0, 0, 0]),
                renderPasses: []
            ),
            controlnet: ControlNetSpec(
                surfacePrompt: "Fisheye overhead view, close-up",
                negativePrompt: "",
                weights: ControlNetWeights(depth: 3, lineart: -1, denoise: 2)
            ),
            motionPrompt: "SFX: bang, background music"
        )
        let list = Shotlist(projectID: "fix_all", title: "Fix All", shots: [broken])
        let before = ShotlistValidator().validate(list)
        let brokenFields = Set(before.map(\.field))
        for field in ["duration_sec", "frame_count", "narration", "motion_prompt", "blockout.unit", "blockout.assets.a1",
                      "blockout.camera.lens_mm", "blockout.camera", "blockout.render_passes",
                      "controlnet.surface_prompt", "controlnet.weights"] {
            XCTAssertTrue(brokenFields.contains(field), "Test shot should break \(field); broke \(brokenFields.sorted())")
        }

        let (fixed, changes) = ShotlistRepair.fixShot(broken, fps: 24, voiceSpeed: 1.0, videoAudioMuted: true, title: "Fix All")
        XCTAssertFalse(changes.isEmpty)
        let after = ShotlistValidator().validate(Shotlist(projectID: "fix_all", title: "Fix All", shots: [fixed]))
        XCTAssertTrue(after.isEmpty, "Still failing: \(after)")
        XCTAssertEqual(fixed.shotID, "s1")
        XCTAssertEqual(fixed.durationSec, 15)
        XCTAssertEqual(fixed.motionMode, .stillParallax, "Too long for a video model, so it becomes a slow zoom")
        XCTAssertEqual(fixed.blockout.scultaCode, ShotlistRepair.defaultSceneCode)
        XCTAssertNil(fixed.blockout.assets)
        XCTAssertEqual(fixed.blockout.camera, ShotlistRepair.defaultCamera, "The default scene comes with the camera that frames it")
        XCTAssertTrue(fixed.narration.hasPrefix("Watch word word"))

        // No scene at all (no code, no assets) is reported as the whole scene missing, and fixed the same way.
        var empty = Self.goodShot(id: "empty")
        empty.blockout.scultaCode = nil
        XCTAssertTrue(ShotlistValidator().validate(Shotlist(projectID: "p", title: "T", shots: [empty])).contains(where: { $0.field == "blockout" }))
        let (filled, filledChanges) = ShotlistRepair.fixShot(empty, fps: 24, voiceSpeed: 1.0, videoAudioMuted: true, title: "T")
        XCTAssertEqual(filled.blockout.scultaCode, ShotlistRepair.defaultSceneCode)
        XCTAssertEqual(filledChanges, ["3D scene (none given, default scene used)"])

        // An out-of-range lens on an otherwise valid camera is clamped, the position is kept.
        var wideLens = Self.goodShot(id: "lens")
        wideLens.blockout.camera.lensMM = 500
        let (clamped, lensChanges) = ShotlistRepair.fixShot(wideLens, fps: 24, voiceSpeed: 1.0, videoAudioMuted: true, title: "T")
        XCTAssertEqual(clamped.blockout.camera.lensMM, 300)
        XCTAssertEqual(clamped.blockout.camera.eyeM, [10, -9, 3])
        XCTAssertEqual(lensChanges, ["camera lens"])

        // A shot that is already valid is returned unchanged with nothing reported.
        let good = Self.goodShot(id: "ok")
        let (same, noChanges) = ShotlistRepair.fixShot(good, fps: 24, voiceSpeed: 1.0, videoAudioMuted: true, title: "T")
        XCTAssertEqual(same, good)
        XCTAssertTrue(noChanges.isEmpty, "\(noChanges)")
    }

    func testTextHelpersKeepSentencesWholeAndCleanSpokenText() {
        XCTAssertEqual(
            ShotlistRepair.sentences(in: "The bed is 2.5 m deep. Tires sink fast! Does it hold? Yes"),
            ["The bed is 2.5 m deep.", "Tires sink fast!", "Does it hold?", "Yes"],
            "A full stop inside a number does not end a sentence"
        )
        XCTAssertEqual(
            ShotlistRepair.cleanSpokenText("NARRATOR: **Twelve degrees** of gravel.\n- [SFX: crunch] Tires sink. (pause)\n# Barriers hold `fast`."),
            "Twelve degrees of gravel. Tires sink. Barriers hold fast."
        )
        XCTAssertEqual(ShotlistRepair.cleanSpokenText("\"Gravel stops the truck.\""), "Gravel stops the truck.")
        XCTAssertTrue(SlopLinter.findTTSHazards(in: ShotlistRepair.cleanSpokenText("VO: __Look__ [music swells] (beat) ok")).isEmpty)

        let text = "One two three. Four five six seven. Eight nine."
        XCTAssertEqual(ShotlistRepair.trimToWordBudget(text, maxWords: 9), text)
        XCTAssertEqual(ShotlistRepair.trimToWordBudget(text, maxWords: 8), "One two three. Four five six seven.")
        XCTAssertEqual(ShotlistRepair.trimToWordBudget(text, maxWords: 3), "One two three.")
        XCTAssertEqual(ShotlistRepair.trimToWordBudget("One two, three four five.", maxWords: 2), "One two.", "A sentence that does not fit is cut at the limit and closed")
        XCTAssertEqual(ShotlistRepair.trimToWordBudget("", maxWords: 5), "")

        XCTAssertEqual(ShotlistRepair.cleanSurfacePrompt("rusty steel box, fisheye overhead view, overcast"), "rusty steel box, overcast")
        XCTAssertEqual(ShotlistRepair.cleanMotionPrompt("background music", videoAudioMuted: true), ShotlistRepair.defaultMotionPrompt)
        XCTAssertEqual(ShotlistRepair.cleanMotionPrompt("truck rolls, background music", videoAudioMuted: false), "truck rolls, background music")
    }

    func testPlainShotlistIsValidForShortMediumAndLongClips() {
        let narration = "Twelve degrees of loose pea gravel stops an eighty-thousand-pound truck fast. Each tire sinks into the bed at 2.5 meters. Side barriers keep the rig straight."
        for total in [5.0, 15.0, 45.0, 600.0] {
            let list = ShotlistRepair.plainShotlist(
                projectID: "plain",
                title: "Runaway Ramp",
                stylePreset: "gritty_documentary_35mm",
                narration: narration,
                totalDurationSec: total,
                fps: 24,
                voiceSpeed: 1.0
            )
            let errors = ShotlistValidator().validate(list)
            XCTAssertTrue(errors.isEmpty, "\(Int(total))s: \(errors)")
            XCTAssertFalse(list.shots.isEmpty)
            XCTAssertEqual(list.shots.reduce(0) { $0 + $1.durationSec }, total, accuracy: max(0.5, total * 0.02), "\(Int(total))s")
            XCTAssertTrue(list.shots.allSatisfy { $0.motionMode == .stillParallax && $0.durationSec <= 15 && $0.durationSec >= 1 })
            XCTAssertEqual(Set(list.shots.map(\.shotID)).count, list.shots.count)
            XCTAssertEqual(list.stylePreset, "gritty_documentary_35mm")
        }

        // Fifteen seconds and three sentences: one sentence per shot, in order.
        let three = ShotlistRepair.plainShotlist(projectID: "p", title: "T", stylePreset: "", narration: narration, totalDurationSec: 15, fps: 24, voiceSpeed: 1.0)
        XCTAssertEqual(three.shots.map(\.shotID), ["sc01_sh01", "sc01_sh02", "sc01_sh03"])
        XCTAssertEqual(three.shots.map(\.narration).joined(separator: " "), narration)
        XCTAssertNil(three.stylePreset)

        // No narration at all still gives a valid (silent) shot list.
        let silent = ShotlistRepair.plainShotlist(projectID: "p", title: "T", stylePreset: "x", narration: "", totalDurationSec: 5, fps: 99, voiceSpeed: 1.0)
        XCTAssertTrue(ShotlistValidator().validate(silent).isEmpty)
        XCTAssertEqual(silent.fps, 24)
        XCTAssertEqual(silent.shots.count, 1)
    }

    func testDefaultSceneRunsInRealScultaWhenInstalled() throws {
        guard let sculta = try? ScultaRunner.locate() else {
            throw XCTSkip("sculta is not installed on this machine")
        }
        let res = try sculta.eval(code: ShotlistRepair.defaultSceneCode, strict: true, critique: true)
        XCTAssertTrue(res.isSuccess, "Default scene must pass sculta --strict: \(res.errorSummary)")
    }

    func testNormalizeRootFixesAppOwnedFieldsAndDuplicateIDs() {
        var list = Shotlist(
            schemaVersion: "2.0",
            projectID: "model_made_this_up",
            title: " ",
            fps: 25,
            resolution: Resolution(width: 700, height: 500),
            shots: [Self.goodShot(id: "s1"), Self.goodShot(id: "s1"), Self.goodShot(id: "")]
        )
        let changes = ShotlistRepair.normalizeRoot(&list, projectID: "real_project", title: "Real Title", fps: 30)
        XCTAssertFalse(changes.isEmpty)
        XCTAssertEqual(list.schemaVersion, "1.0")
        XCTAssertEqual(list.projectID, "real_project")
        XCTAssertEqual(list.title, "Real Title")
        XCTAssertEqual(list.fps, 30)
        XCTAssertEqual(list.resolution, Resolution(width: 704, height: 512))
        XCTAssertEqual(list.shots.map(\.shotID), ["s1", "s1_2", "shot_03"])
        XCTAssertTrue(ShotlistValidator().validate(list).isEmpty)
    }

    // MARK: - Format shown to the model

    /// The one-line example inside the format guide.
    private func exampleLine(of guide: String) throws -> String {
        try XCTUnwrap(guide.split(separator: "\n").first(where: { $0.hasPrefix("{\"schema_version\"") }).map(String.init))
    }

    /// Asserts that `keys` appear in this order in `text`, searching from `start`.
    private func assertKeyOrder(
        _ keys: [String],
        in text: String,
        from start: String.Index,
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var cursor = start
        for key in keys {
            guard let range = text.range(of: "\"\(key)\":", range: cursor..<text.endIndex) else {
                XCTFail("\(label): \"\(key)\" is missing or out of order", file: file, line: line)
                return
            }
            cursor = range.upperBound
        }
    }

    func testFormatGuideIsAShotlistTheAppAccepts() throws {
        let title = "He said \"stop\" \\ now / then"
        for fps in [16, 24, 30] {
            for seconds in [2.0, 4.0, 5.0, 45.0] {
                let guide = ScriptAgent.shotlistFormatGuide(
                    projectID: "demo_1", title: title, stylePreset: "gritty_documentary_35mm", fps: fps, exampleDurationSec: seconds
                )
                // What a model does with the example: every "..." becomes its own text.
                let filled = try exampleLine(of: guide)
                    .replacingOccurrences(of: "\"narration\":\"...\"", with: "\"narration\":\"Loose gravel stops the truck.\"")
                    .replacingOccurrences(of: "\"sculta_code\":\"...\"", with: "\"sculta_code\":\(ScriptAgent.jsonQuoted(ShotlistRepair.defaultSceneCode))")
                    .replacingOccurrences(of: "\"surface_prompt\":\"...\"", with: "\"surface_prompt\":\"grey gravel, red truck, overcast light\"")
                    .replacingOccurrences(of: "\"negative_prompt\":\"...\"", with: "\"negative_prompt\":\"text, watermark\"")
                    .replacingOccurrences(of: "\"motion_prompt\":\"...\"", with: "\"motion_prompt\":\"truck sinks slowly into the gravel\"")
                XCTAssertFalse(filled.contains("\"...\""), "The only placeholders are the five text fields")

                let list = try AtomicIO.makeDecoder().decode(Shotlist.self, from: Data(filled.utf8))
                XCTAssertEqual(list.projectID, "demo_1")
                XCTAssertEqual(list.title, title, "Quotes and backslashes in the title survive")
                XCTAssertEqual(list.stylePreset, "gritty_documentary_35mm")
                XCTAssertEqual(list.fps, fps)
                XCTAssertEqual(list.shots.count, 1)
                let shot = try XCTUnwrap(list.shots.first)
                XCTAssertEqual(shot.durationSec, min(5, seconds))
                XCTAssertEqual(shot.frameCount, Shotlist.snapFrameCount(durationSec: shot.durationSec, fps: fps))
                XCTAssertEqual(shot.blockout.scultaCode, ShotlistRepair.defaultSceneCode)
                let errors = ShotlistValidator().validate(list)
                XCTAssertTrue(errors.isEmpty, "fps \(fps), \(seconds)s: \(errors)")
            }
        }

        // No style: the key is left out instead of being written empty.
        let plain = ScriptAgent.shotlistFormatGuide(projectID: "p", title: "T", stylePreset: "  ", fps: 24, exampleDurationSec: 5)
        XCTAssertFalse(plain.contains("style_preset"))
        // A frame rate the format does not allow never reaches the example.
        let oddRate = ScriptAgent.shotlistFormatGuide(projectID: "p", title: "T", stylePreset: "", fps: 25, exampleDurationSec: 5)
        XCTAssertTrue(oddRate.contains("\"fps\":24"))
    }

    func testFormatGuideKeysFollowTheOrderOfTheJSONRule() throws {
        let guide = ScriptAgent.shotlistFormatGuide(projectID: "p", title: "T", stylePreset: "s", fps: 24, exampleDurationSec: 5)
        let example = try exampleLine(of: guide)
        let schema = StudioJSONSchemas.shotlistV1
        // JSON forcing accepts keys only in the order the rule lists them, so the example must match.
        let groups: [(def: String?, keys: [String])] = [
            (nil, ["schema_version", "project_id", "title", "style_preset", "fps", "resolution", "shots"]),
            ("shot", ["shot_id", "beat_id", "narration", "duration_sec", "frame_count", "motion_mode", "blockout", "controlnet", "motion_prompt"]),
            ("blockout", ["unit", "sculta_code", "camera", "render_passes"]),
            ("camera", ["lens_mm", "eye_m", "target_m"]),
            ("controlnet", ["surface_prompt", "negative_prompt", "weights"]),
            ("weights", ["depth", "lineart", "denoise"])
        ]
        for group in groups {
            let label = group.def ?? "root"
            assertKeyOrder(group.keys, in: example, from: example.startIndex, "example, \(label)")
            var start = schema.startIndex
            if let def = group.def {
                // A definition opens on its own line; a use of it is a one-line "$ref".
                start = try XCTUnwrap(schema.range(of: "\"\(def)\": {\n")?.upperBound, "definition of \(def)")
            }
            assertKeyOrder(group.keys, in: schema, from: start, "JSON rule, \(label)")
        }
    }

    func testShotCompilerPromptShowsTheFormatOnTheTryWithoutJSONForcing() async throws {
        // Try 1 turns into blanks. Try 2 runs without JSON forcing and has only the prompt to go by.
        let backend = ScriptedBackend(shotlist: [.reply(Self.blankReply())])
        _ = try await ScriptAgent(backend: backend).run(brief: shortBrief("format_shown"))
        let tries = backend.calls(.shotlist)
        XCTAssertEqual(tries.count, 2)
        XCTAssertNotNil(tries.first?.options.jsonSchema)
        XCTAssertNil(tries.last?.options.jsonSchema)
        for call in tries {
            XCTAssertTrue(call.system.contains("\"project_id\":\"format_shown\",\"title\":\"Runaway Ramp\""), call.system)
            XCTAssertTrue(call.system.contains("\"duration_sec\":5,\"frame_count\":121"), call.system)
            XCTAssertTrue(call.system.contains("\"sculta_code\":\"...\""), call.system)
        }
    }

    // MARK: - Scene code line breaks

    func testSceneCodeLineBreaksWrittenAsTextAreRead() {
        let real = "ramp = box(6.0, 20.0, 0.8) | align_z0(0)\ntruck = box(2.5, 9.0, 3.2) | on(ramp)"
        XCTAssertEqual(ShotlistRepair.unescapedSceneCode(real), real, "Code without a backslash is not touched")
        XCTAssertEqual(ShotlistRepair.unescapedSceneCode("ramp = box(6.0, 20.0, 0.8) | align_z0(0)\\ntruck = box(2.5, 9.0, 3.2) | on(ramp)"), real)
        XCTAssertEqual(ShotlistRepair.unescapedSceneCode("ramp = box(6.0, 20.0, 0.8) | align_z0(0)\\\\ntruck = box(2.5, 9.0, 3.2) | on(ramp)"), real, "Escaped twice")
        XCTAssertEqual(ShotlistRepair.unescapedSceneCode("ramp = box(6.0, 20.0, 0.8) | align_z0(0)\\r\\ntruck = box(2.5, 9.0, 3.2) | on(ramp)"), real, "One line break, not two")
        XCTAssertEqual(ShotlistRepair.unescapedSceneCode("a = box(1, 1, 1)\\n\\tb = box(1, 1, 1)"), "a = box(1, 1, 1)\n b = box(1, 1, 1)")
        XCTAssertEqual(ShotlistRepair.unescapedSceneCode("next = box(1, 1, 1)\\nnorth = box(1, 1, 1)"), "next = box(1, 1, 1)\nnorth = box(1, 1, 1)", "Names that start with n keep their letter")
        XCTAssertEqual(ShotlistRepair.unescapedSceneCode("a = box(1, 1, 1) \\ b"), "a = box(1, 1, 1) \\ b", "Any other backslash is left for sculta to report")
    }

    func testModelSceneWithLineBreaksAsTextIsUsedWithoutARetry() async throws {
        let sculta = try makeFakeSculta()
        let escaped = "ramp = box(6.0, 20.0, 0.8) | align_z0(0)\\ntruck = box(2.5, 9.0, 3.2) | on(ramp)"
        XCTAssertFalse(try sculta.eval(code: escaped).isSuccess, "The stand-in rejects a backslash, like the real sculta")
        let shot = Self.goodShot(id: "sc01_sh01", code: escaped)
        let json = try Self.encode(Shotlist(projectID: "line_breaks", title: "Runaway Ramp", shots: [shot]))
        let backend = ScriptedBackend(shotlist: [.reply(LLMReply(text: json, finishReason: .stop))])
        let collector = RunCollector()
        let output = try await ScriptAgent(backend: backend, sculta: sculta).run(
            brief: shortBrief("line_breaks"),
            log: { collector.add($0) },
            onEvent: { collector.add($0) }
        )

        XCTAssertEqual(backend.calls(.shotlist).count, 1, "No retry is needed")
        XCTAssertTrue(output.fallbacks.isEmpty, "The model's own scene is used: \(output.fallbacks)")
        XCTAssertTrue(output.failedAttempts.isEmpty)
        let code = try XCTUnwrap(output.shotlist.shots.first?.blockout.scultaCode)
        XCTAssertEqual(code, "ramp = box(6.0, 20.0, 0.8) | align_z0(0)\ntruck = box(2.5, 9.0, 3.2) | on(ramp)")
        XCTAssertTrue(collector.lines.contains(where: { $0.hasPrefix("[note] Scene code line breaks came as \\n text in sc01_sh01") }), "\(collector.lines)")
    }

    // MARK: - Clip length

    private static func timedShot(_ id: String, _ seconds: Double, mode: MotionMode = .stillParallax, narration: String = "Loose gravel stops the truck.") -> Shot {
        var shot = goodShot(id: id)
        shot.durationSec = seconds
        shot.frameCount = Shotlist.snapFrameCount(durationSec: seconds, fps: 24)
        shot.motionMode = mode
        shot.narration = narration
        return shot
    }

    private static func total(_ shots: [Shot]) -> Double {
        shots.reduce(0.0) { $0 + $1.durationSec }
    }

    func testShotLengthsAreScaledToTheClipLengthThatWasAskedFor() {
        // The first run on a real Mac: 14 s asked for, six shots that added up to 16 s.
        var shots = [3.0, 2.5, 3.0, 2.5, 2.5, 2.5].enumerated().map { Self.timedShot("s\($0.offset + 1)", $0.element) }
        let fit = ShotlistRepair.fitTotalDuration(&shots, targetSec: 14, fps: 24, voiceSpeed: 1)
        XCTAssertTrue(fit.changed)
        XCTAssertEqual(fit.beforeSec, 16, accuracy: 0.0001)
        XCTAssertEqual(fit.afterSec, 14, accuracy: 0.0001)
        XCTAssertEqual(Self.total(shots), 14, accuracy: 0.0001)
        XCTAssertEqual(shots.count, 6, "No shot is dropped")
        for shot in shots {
            XCTAssertGreaterThanOrEqual(shot.durationSec, 1.0)
            XCTAssertLessThan(shot.durationSec, 3.0, "Every shot got shorter")
            XCTAssertEqual(shot.durationSec * 10, (shot.durationSec * 10).rounded(), accuracy: 0.0001, "Lengths are whole tenths of a second")
            XCTAssertEqual(shot.frameCount, Shotlist.snapFrameCount(durationSec: shot.durationSec, fps: 24))
        }
        XCTAssertGreaterThan(shots[0].durationSec, shots[1].durationSec, "Longer shots stay longer")
        let list = Shotlist(projectID: "fit", title: "Fit", shots: shots)
        XCTAssertTrue(ShotlistValidator().validate(list).isEmpty)

        // Growing works the same way.
        var short = (1...3).map { Self.timedShot("g\($0)", 2.0) }
        let grown = ShotlistRepair.fitTotalDuration(&short, targetSec: 12, fps: 24, voiceSpeed: 1)
        XCTAssertTrue(grown.changed)
        XCTAssertEqual(Self.total(short), 12, accuracy: 0.0001)
        XCTAssertEqual(short.map(\.durationSec), [4.0, 4.0, 4.0])
        XCTAssertEqual(short.map(\.frameCount), [97, 97, 97])
    }

    func testShotLengthsCloseToTheClipLengthAreLeftAlone() {
        XCTAssertEqual(ShotlistRepair.durationTolerance(targetSec: 14), 0.5, accuracy: 0.0001)
        XCTAssertEqual(ShotlistRepair.durationTolerance(targetSec: 120), 3.6, accuracy: 0.0001)

        var shots = [5.0, 4.9, 4.5].enumerated().map { Self.timedShot("s\($0.offset + 1)", $0.element) }
        let original = shots
        let fit = ShotlistRepair.fitTotalDuration(&shots, targetSec: 14, fps: 24, voiceSpeed: 1)
        XCTAssertFalse(fit.changed, "14.4 s for a 14 s clip is close enough")
        XCTAssertEqual(shots, original)

        var none: [Shot] = []
        XCTAssertFalse(ShotlistRepair.fitTotalDuration(&none, targetSec: 14, fps: 24, voiceSpeed: 1).changed)
        var odd = [Self.timedShot("s1", 5.0)]
        XCTAssertFalse(ShotlistRepair.fitTotalDuration(&odd, targetSec: .nan, fps: 24, voiceSpeed: 1).changed)
        XCTAssertFalse(ShotlistRepair.fitTotalDuration(&odd, targetSec: 0, fps: 24, voiceSpeed: 1).changed)

        XCTAssertEqual(ShotlistRepair.secondsText(14), "14")
        XCTAssertEqual(ShotlistRepair.secondsText(4.5), "4.5")
        XCTAssertEqual(ShotlistRepair.secondsText(15.96), "16")
    }

    func testClipLengthFitKeepsEveryShotInsideTheRules() {
        // A shot with 30 words needs 7.9 s at normal speed: it is not cut below that, the others give way.
        let thirty = (1...30).map { "word\($0)" }.joined(separator: " ") + "."
        var shots = [
            Self.timedShot("talky", 8.0, narration: thirty),
            Self.timedShot("a", 4.0),
            Self.timedShot("b", 4.0)
        ]
        let fit = ShotlistRepair.fitTotalDuration(&shots, targetSec: 12, fps: 24, voiceSpeed: 1)
        XCTAssertTrue(fit.changed)
        XCTAssertEqual(Self.total(shots), 12, accuracy: 0.0001)
        XCTAssertEqual(shots[0].durationSec, 7.9, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(30, ShotlistValidator.maxNarrationWords(durationSec: shots[0].durationSec, voiceSpeed: 1))
        XCTAssertTrue(ShotlistValidator().validate(Shotlist(projectID: "fit", title: "Fit", shots: shots)).isEmpty)

        // A video-model shot is not stretched past what its longest frame count covers (8.5 s at 24 fps).
        var moving = [
            Self.timedShot("m1", 4.0, mode: .keyframeI2V),
            Self.timedShot("still", 4.0)
        ]
        _ = ShotlistRepair.fitTotalDuration(&moving, targetSec: 22, fps: 24, voiceSpeed: 1)
        XCTAssertEqual(moving[0].durationSec, 8.5, accuracy: 0.0001)
        XCTAssertEqual(moving[1].durationSec, 13.5, accuracy: 0.0001)
        XCTAssertEqual(moving[0].frameCount, 121)
        XCTAssertTrue(ShotlistValidator().validate(Shotlist(projectID: "fit", title: "Fit", shots: moving)).isEmpty)

        // A length nothing can reach: the shots go as far as the rules allow and say how far.
        var one = [Self.timedShot("only", 2.0)]
        let capped = ShotlistRepair.fitTotalDuration(&one, targetSec: 40, fps: 24, voiceSpeed: 1)
        XCTAssertTrue(capped.changed)
        XCTAssertEqual(capped.afterSec, 15, accuracy: 0.0001)
        var tiny = (1...4).map { Self.timedShot("t\($0)", 3.0) }
        let halved = ShotlistRepair.fitTotalDuration(&tiny, targetSec: 2, fps: 24, voiceSpeed: 1)
        XCTAssertEqual(halved.afterSec, 6, accuracy: 0.0001, "No shot is cut below half its own length")
        XCTAssertEqual(tiny.map(\.durationSec), [1.5, 1.5, 1.5, 1.5])
        var brief = (1...4).map { Self.timedShot("u\($0)", 1.4) }
        let floor = ShotlistRepair.fitTotalDuration(&brief, targetSec: 1, fps: 24, voiceSpeed: 1)
        XCTAssertEqual(floor.afterSec, 4, accuracy: 0.0001, "No shot goes below one second")

        // One shot that cannot shrink does not squeeze its neighbour to a sliver.
        let sixteen = (1...16).map { "word\($0)" }.joined(separator: " ") + "."
        var pair = [Self.timedShot("full", 4.0, narration: sixteen), Self.timedShot("free", 4.0)]
        let stopped = ShotlistRepair.fitTotalDuration(&pair, targetSec: 5, fps: 24, voiceSpeed: 1)
        XCTAssertEqual(pair.map(\.durationSec), [4.0, 2.0])
        XCTAssertEqual(stopped.afterSec, 6, accuracy: 0.0001)
    }

    func testWriterRunHoldsTheClipToTheAskedLength() async throws {
        // Six valid shots that add up to 16 s for a 14 s clip, as the model wrote on a real run.
        let shots = [3.0, 2.5, 3.0, 2.5, 2.5, 2.5].enumerated().map {
            Self.timedShot(String(format: "sc01_sh%02d", $0.offset + 1), $0.element)
        }
        let json = try Self.encode(Shotlist(projectID: "fit_run", title: "Runaway Ramp", shots: shots))
        let backend = ScriptedBackend(shotlist: [.reply(LLMReply(text: json, finishReason: .stop))])
        let collector = RunCollector()
        let output = try await ScriptAgent(backend: backend).run(
            brief: shortBrief("fit_run", seconds: 14),
            log: { collector.add($0) },
            onEvent: { collector.add($0) }
        )

        XCTAssertEqual(output.shotlist.shots.count, 6)
        XCTAssertEqual(Self.total(output.shotlist.shots), 14, accuracy: 0.0001)
        XCTAssertTrue(output.fallbacks.isEmpty, "Re-timing is a note, not a fallback")
        XCTAssertEqual(backend.calls(.shotlist).count, 1, "No extra model call")
        XCTAssertEqual(
            collector.lines.filter { $0.hasPrefix("[note] The shots added up to 16 s, but 14 s was asked for. The app scaled the shot lengths to fit.") }.count,
            1,
            "\(collector.lines)"
        )
        XCTAssertTrue(collector.events.contains(where: { $0.kind == .issue && $0.category == "clip_length" && $0.severity == .info }))
        XCTAssertTrue(output.validationWarnings.contains(where: { $0.contains("14 s was asked for") }))

        // A list that already fits gets no note.
        let fitting = [5.0, 4.5, 4.5].enumerated().map {
            Self.timedShot(String(format: "sc01_sh%02d", $0.offset + 1), $0.element)
        }
        let fittingJSON = try Self.encode(Shotlist(projectID: "fit_ok", title: "Runaway Ramp", shots: fitting))
        let quiet = RunCollector()
        let same = try await ScriptAgent(backend: ScriptedBackend(shotlist: [.reply(LLMReply(text: fittingJSON, finishReason: .stop))])).run(
            brief: shortBrief("fit_ok", seconds: 14),
            log: { quiet.add($0) }
        )
        XCTAssertEqual(same.shotlist.shots.map(\.durationSec), [5.0, 4.5, 4.5])
        XCTAssertFalse(quiet.lines.contains(where: { $0.contains("was asked for") }), "\(quiet.lines)")
    }
}
