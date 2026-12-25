import Foundation
import StudioContract

public struct ScriptBrief: Codable, Equatable, Sendable {
    public var projectID: String
    public var title: String
    public var topic: String
    public var stylePreset: String
    public var styleBible: String
    public var targetDurationSec: Double
    /// Speaking speed configured for the Voice Agent (0.7–1.2×, default 1.0×).
    public var voiceSpeed: Double
    /// True when ElevenLabs voiceover is enabled so prose & shot narration target clean TTS phrasing.
    public var voiceEnabled: Bool
    /// True when native video-model audio is off so `motion_prompt` stays strictly visual.
    public var videoAudioMuted: Bool
    /// Shared script runtime switches (DRY, Antislop, prompt cache, 8-bit KV, XGrammar).
    public var runtime: RuntimeSettings
    /// Optional custom styles folder (e.g. from `--app-support/styles`).
    public var stylesDirectoryPath: String?

    public init(
        projectID: String,
        title: String,
        topic: String,
        stylePreset: String = "gritty_documentary_35mm",
        styleBible: String = "Short, concrete sentences. Physical facts first. Zero cliches or rhetorical questions.",
        targetDurationSec: Double = 10.0,
        voiceSpeed: Double = 1.0,
        voiceEnabled: Bool = false,
        videoAudioMuted: Bool = true,
        runtime: RuntimeSettings = RuntimeSettings(),
        stylesDirectoryPath: String? = nil
    ) {
        self.projectID = projectID
        self.title = title
        self.topic = topic
        self.stylePreset = stylePreset
        self.styleBible = styleBible
        self.targetDurationSec = targetDurationSec
        self.voiceSpeed = min(1.2, max(0.7, voiceSpeed))
        self.voiceEnabled = voiceEnabled
        self.videoAudioMuted = videoAudioMuted
        self.runtime = runtime
        self.stylesDirectoryPath = stylesDirectoryPath
    }
}

public struct AgentOutput: Codable, Equatable, Sendable {
    public var beats: String
    public var script: String
    public var slopReport: SlopReport
    public var rewritePassesUsed: Int
    public var shotlist: Shotlist
    public var validationWarnings: [String]
    /// Places where the app stepped in for the model (empty on a clean run).
    public var fallbacks: [WriterFallback]
    /// Every writing try that did not give a usable result, with the raw reply.
    public var failedAttempts: [WriterAttemptReport]
    /// Number of model calls made.
    public var llmCalls: Int
    /// True when the clip was short enough for the one-pass path.
    public var usedShortPath: Bool
}

public enum ScriptAgentError: Error, LocalizedError, Sendable {
    case invalidShotlistJSON(String)
    case validationFailed([ValidationErrorItem])

    public var errorDescription: String? {
        switch self {
        case .invalidShotlistJSON(let msg): return "Shot-Compiler returned invalid JSON: \(msg)"
        case .validationFailed(let items):
            return "Shotlist validation failed: " + items.map { "[\($0.shotID ?? "root").\($0.field)] \($0.message)" }.joined(separator: "; ")
        }
    }
}

/// Collects what happened during one writing run: failed tries, fallbacks and the call count.
final class WriterRunLog: @unchecked Sendable {
    private let lock = NSLock()
    private var attemptList: [WriterAttemptReport] = []
    private var fallbackList: [WriterFallback] = []
    private var callCount = 0
    private var backendDown: String?
    private var scultaNoteGiven = false
    private let onFailedAttempt: (@Sendable (WriterAttemptReport) -> Void)?
    private let onFallback: (@Sendable (WriterFallback) -> Void)?

    init(
        onFailedAttempt: (@Sendable (WriterAttemptReport) -> Void)?,
        onFallback: (@Sendable (WriterFallback) -> Void)?
    ) {
        self.onFailedAttempt = onFailedAttempt
        self.onFallback = onFallback
    }

    func countCall() {
        lock.withLock { callCount += 1 }
    }

    func add(_ attempt: WriterAttemptReport) {
        lock.withLock { attemptList.append(attempt) }
        onFailedAttempt?(attempt)
    }

    func add(_ fallback: WriterFallback) {
        lock.withLock { fallbackList.append(fallback) }
        onFallback?(fallback)
    }

    /// Remembers that the backend itself failed (cannot load, cannot connect), so later passes
    /// do not keep calling it.
    func markBackendDown(_ reason: String) {
        lock.withLock { if backendDown == nil { backendDown = reason } }
    }

    /// Returns true the first time it is called, so a note is given once per run.
    func shouldGiveScultaNote() -> Bool {
        lock.withLock {
            if scultaNoteGiven { return false }
            scultaNoteGiven = true
            return true
        }
    }

    var backendDownReason: String? { lock.withLock { backendDown } }
    var attempts: [WriterAttemptReport] { lock.withLock { attemptList } }
    var fallbacks: [WriterFallback] { lock.withLock { fallbackList } }
    var calls: Int { lock.withLock { callCount } }
}

public struct ScriptAgent: Sendable {
    public let backend: LLMBackend
    public let linter: SlopLinter
    public let validator: ShotlistValidator
    public let sculta: ScultaRunner?
    public let maxRewritePasses: Int
    /// Extra shot-list tries after the first one. The first try uses JSON forcing (when it is
    /// switched on); later tries do not, so a retry never repeats the same request.
    public let maxRepairPasses: Int
    /// Clips up to this length take the short path: one narration pass sized to the clip,
    /// no outline and no rewrite loop.
    public let shortClipMaxSec: Double
    /// Called with every writing try that did not give a usable result (also when `run` throws).
    public let onFailedAttempt: (@Sendable (WriterAttemptReport) -> Void)?
    /// Called each time the app steps in for the model.
    public let onFallback: (@Sendable (WriterFallback) -> Void)?

    public init(
        backend: LLMBackend,
        linter: SlopLinter = SlopLinter(),
        validator: ShotlistValidator = ShotlistValidator(),
        sculta: ScultaRunner? = nil,
        maxRewritePasses: Int = 2,
        maxRepairPasses: Int = 1,
        shortClipMaxSec: Double = 15.0,
        onFailedAttempt: (@Sendable (WriterAttemptReport) -> Void)? = nil,
        onFallback: (@Sendable (WriterFallback) -> Void)? = nil
    ) {
        self.backend = backend
        self.linter = linter
        self.validator = validator
        self.sculta = sculta
        self.maxRewritePasses = maxRewritePasses
        self.maxRepairPasses = maxRepairPasses
        self.shortClipMaxSec = shortClipMaxSec
        self.onFailedAttempt = onFailedAttempt
        self.onFallback = onFallback
    }

    public static let minDurationSec: Double = 4.0
    public static let maxDurationSec: Double = 600.0
    public static let chunkDurationSec: Double = 45.0

    /// Compact verified Sculta-Pipe syntax guide embedded in Shot-Compiler and Revision prompts.
    public static let scultaSyntaxGuide: String = """
    Sculta-Pipe syntax (Z-up meters, pipe `|`, `#` comments ONLY — NEVER `//` or `;`, NEVER invent functions like `cube`, `cylinder`, `translate`, or `rotate`):
    - Primitives: `box(sx, sy, sz)`, `cyl(r, h, segs=32)` (optional `axis=x|y|z`), `sphere(r)`, `cone(r1, r2, h)`
    - Transforms (piped with `|`): `move(x, y, z)`, `rot(rx, ry, rz)` (degrees), `scale(sx, sy, sz)`, `align_z0(z)`, `on(part_name)`
    - Booleans (optional): `add(other)`, `cut(other)` — prefer separate named lines (`part_a = ...`, `part_b = ...`) so strict manifold eval always passes.
    - Verified example (separate lines joined by `\\n` inside JSON string):
      ramp = box(6.0, 20.0, 0.8) | rot(12, 0, 0) | align_z0(0)
      wall_l = box(0.6, 20.0, 1.2) | move(-3.3, 0, 0) | align_z0(0)
      truck = box(2.5, 9.0, 3.2) | move(0, 0, 2.2) | rot(12, 0, 0)
    """

    /// The exact shape of a Shotlist v1 reply, shown to the Shot-Compiler as one worked line.
    ///
    /// JSON forcing only steers the keys while it is on. A retry without forcing, or a Mac where
    /// xgrammar is missing, has nothing but this text to learn the format from. The keys are in
    /// the order `StudioJSONSchemas` lists them, which the forcing rule follows strictly.
    public static func shotlistFormatGuide(
        projectID: String,
        title: String,
        stylePreset: String,
        fps: Int,
        exampleDurationSec: Double
    ) -> String {
        let safeFPS = [16, 24, 30].contains(fps) ? fps : 24
        let wholeSeconds = exampleDurationSec.isFinite ? Int(exampleDurationSec.rounded()) : 5
        let duration = max(2, min(5, wholeSeconds))
        let frames = Shotlist.snapFrameCount(durationSec: Double(duration), fps: safeFPS)
        let style = stylePreset.trimmingCharacters(in: .whitespacesAndNewlines)
        let styleField = style.isEmpty ? "" : "\"style_preset\":\(jsonQuoted(style)),"
        let root = "{\"schema_version\":\"1.0\",\"project_id\":\(jsonQuoted(projectID)),\"title\":\(jsonQuoted(title)),\(styleField)\"fps\":\(safeFPS),\"resolution\":{\"width\":704,\"height\":512},\"shots\":["
        let shot = #"{"shot_id":"sc01_sh01","beat_id":"b01","narration":"...","duration_sec":\#(duration),"frame_count":\#(frames),"motion_mode":"still_parallax","blockout":{"unit":"m","sculta_code":"...","camera":{"lens_mm":35,"eye_m":[9,-9,5],"target_m":[0,0,1]},"render_passes":["depth","lineart"]},"controlnet":{"surface_prompt":"...","negative_prompt":"...","weights":{"depth":0.9,"lineart":0.75,"denoise":0.8}},"motion_prompt":"..."}"#
        return """
        Shotlist v1 format: use exactly these keys in this order, one object per shot inside "shots", and replace every "..." with your own text.
        \(root)\(shot)]}
        - narration: the words spoken during this shot, taken from the Narration below.
        - motion_mode: "still_parallax", "keyframe_i2v" or "depth_video".
        - sculta_code: the 3D scene of this shot, its lines joined by \\n.
        - camera: eye_m is where the camera stands and target_m is the point it looks at (meters, Z up). They must differ, and the whole scene should be in view.
        - surface_prompt: materials, surfaces and light. negative_prompt: what must not appear. motion_prompt: what moves and how the camera moves.
        """
    }

    /// `text` as a JSON string literal, quotes included.
    static func jsonQuoted(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes]),
              let array = String(data: data, encoding: .utf8),
              array.count >= 2 else {
            return "\"\""
        }
        return String(array.dropFirst().dropLast())
    }

    /// Everything one run needs to pass around between its passes.
    private struct RunContext: Sendable {
        let brief: ScriptBrief
        let targetFPS: Int
        let voiceSpeed: Double
        let runLog: WriterRunLog
        let log: (@Sendable (String) -> Void)?
        let onEvent: (@Sendable (StudioLiveEvent) -> Void)?

        /// Records a place where the app stepped in, and labels it in the log and the live view.
        func fallback(_ item: WriterFallback) {
            runLog.add(item)
            let shot = item.shotID.map { " (\($0))" } ?? ""
            log?("[fallback] writer: \(item.label)\(shot) — \(item.detail)")
            onEvent?(.issue(
                app: .shakespeare,
                severity: .warning,
                category: "fallback",
                title: item.label,
                detail: item.detail,
                shotID: item.shotID
            ))
        }
    }

    /// What one model call gave back.
    private enum AskResult {
        /// Visible text (thinking removed). It may still turn out to be invalid JSON.
        case text(String, LLMReply)
        /// The reply cannot be used at all: blanks, a stuck repeat, or nothing.
        case unusable(kind: String, detail: String)
        /// The backend itself failed (could not load the model, could not connect, ...).
        case backendError(String)
    }

    /// Why a reply cannot be used at all, or nil when it has usable text.
    public static func replyProblem(_ reply: LLMReply) -> (kind: String, detail: String)? {
        switch reply.finishReason {
        case .blankRun:
            return ("blank_run", "The reply turned into blanks (\(reply.blankRunChars) in a row) and was stopped.")
        case .repeatRun:
            return ("repeat_run", "The reply got stuck repeating the same few characters and was stopped.")
        case .stop, .length, .unknown:
            break
        }
        if visibleText(reply.text).isEmpty {
            return ("empty", "The model returned an empty reply.")
        }
        return nil
    }

    /// True when a reply that failed to decode was cut off by the token limit while still writing
    /// real content. Only then is a higher limit worth trying; a blank run or a reply the model
    /// ended itself would just run longer.
    public static func wasCutOffMidContent(_ reply: LLMReply, json: String) -> Bool {
        switch reply.finishReason {
        case .length:
            return true
        case .unknown:
            return isLikelyTruncatedJSON(json)
        case .stop, .blankRun, .repeatRun:
            return false
        }
    }

    /// One model call. Failures that make the reply unusable are recorded here; the caller
    /// records replies that have text but turn out to be invalid.
    private func ask(
        step: String,
        attempt: Int,
        system: String,
        prompt: String,
        options: GenerationOptions,
        channel: StudioLiveTextChannel,
        ctx: RunContext
    ) async -> AskResult {
        ctx.runLog.countCall()
        do {
            let reply = try await backend.generateReply(
                system: system,
                prompt: prompt,
                options: options,
                onToken: Self.tokenSink(channel: channel, onEvent: ctx.onEvent)
            )
            if let problem = Self.replyProblem(reply) {
                recordFailedTry(
                    step: step, attempt: attempt, outcome: problem.kind, detail: problem.detail,
                    reply: reply, options: options, system: system, prompt: prompt, errors: [], ctx: ctx
                )
                return .unusable(kind: problem.kind, detail: problem.detail)
            }
            return .text(Self.visibleText(reply.text), reply)
        } catch {
            let message = error.localizedDescription
            recordFailedTry(
                step: step, attempt: attempt, outcome: "backend_error", detail: message,
                reply: nil, options: options, system: system, prompt: prompt, errors: [], ctx: ctx
            )
            // Without JSON forcing there is nothing left to remove: the backend itself is failing
            // (model will not load, server unreachable), so later passes should not keep calling it.
            // With JSON forcing on, the caller first tries once more without it.
            if options.jsonSchema == nil && options.gbnfGrammar == nil {
                ctx.runLog.markBackendDown(message)
            }
            return .backendError(message)
        }
    }

    private func recordFailedTry(
        step: String,
        attempt: Int,
        outcome: String,
        detail: String,
        reply: LLMReply?,
        options: GenerationOptions,
        system: String,
        prompt: String,
        errors: [String],
        ctx: RunContext
    ) {
        ctx.runLog.add(WriterAttemptReport(
            step: step,
            attempt: attempt,
            outcome: outcome,
            detail: detail,
            reply: reply,
            options: options,
            backend: backend.identifier,
            systemPrompt: system,
            prompt: prompt,
            errors: errors
        ))
        let forcing = (options.jsonSchema != nil || options.gbnfGrammar != nil) ? ", JSON forcing on" : ""
        ctx.log?("[try] \(step) try \(attempt) failed (\(outcome)\(forcing)): \(detail)")
    }

    public func run(
        brief: ScriptBrief,
        grammar: String? = nil,
        writerLoRA: String? = nil,
        directorLoRA: String? = nil,
        log: (@Sendable (String) -> Void)? = nil,
        onEvent: (@Sendable (StudioLiveEvent) -> Void)? = nil
    ) async throws -> AgentOutput {
        let targetDuration = min(Self.maxDurationSec, max(Self.minDurationSec, brief.targetDurationSec))
        let voiceSpeed = min(1.2, max(0.7, brief.voiceSpeed))
        let isShort = targetDuration <= shortClipMaxSec
        let beatCount = max(3, min(30, Int((targetDuration / 20.0).rounded())))
        let targetWords = max(8, Int((targetDuration * 2.4 * voiceSpeed).rounded()))
        let hardMaxWords = ShotlistValidator.maxNarrationWords(durationSec: targetDuration, voiceSpeed: voiceSpeed)
        let beatMaxTokens = max(512, min(2048, beatCount * 120))
        let beatMaxContext = min(16_384, max(4096, beatMaxTokens + 2048))
        // Short clips get a narration budget sized to the clip instead of the long-form minimum.
        let proseMaxTokens = isShort
            ? max(256, min(1024, targetWords * 8 + 128))
            : max(768, min(8192, Int(ceil(Double(targetWords) * 2.5)) + 256))
        let proseMaxContext = min(16_384, max(4096, proseMaxTokens * 2 + 2048))

        let customStylesDir = brief.stylesDirectoryPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? StudioPaths().stylesDirectory
        let stylePack = StudioStyleCatalog.resolve(id: brief.stylePreset, customDirectory: customStylesDir)
        let toneLine = (stylePack?.writingTone.isEmpty == false) ? "\nStyle tone (\(stylePack!.name)): \(stylePack!.writingTone)" : ""
        let targetFPS: Int = {
            if let f = stylePack?.defaultFPS, [16, 24, 30].contains(f) { return f }
            return 24
        }()

        let runLog = WriterRunLog(onFailedAttempt: onFailedAttempt, onFallback: onFallback)
        let ctx = RunContext(
            brief: brief,
            targetFPS: targetFPS,
            voiceSpeed: voiceSpeed,
            runLog: runLog,
            log: log,
            onEvent: onEvent
        )

        let voiceRules = """
        Voiceover compliance (TTS-ready):
        - Output clean spoken sentences ONLY — no markdown (**bold**, *italics*, # headers, backticks), no bracketed cues ([SFX], [pause], (beat)), and no speaker labels (NARRATOR:, VO:).
        - Use natural punctuation (periods, commas, em-dashes) for breath cadence at \(String(format: "%.2f", voiceSpeed))× speaking speed.
        - Spell out ambiguous symbols cleanly so narration sounds natural when read aloud.
        """

        let proseSystem = """
        You are a sharp documentary scriptwriter. Follow the Style Bible strictly:
        \(brief.styleBible)\(toneLine)
        \(voiceRules)
        """
        let proseCacheKey = brief.runtime.promptCache ? "prose_\(brief.projectID)" : nil
        var beatOpts = GenerationOptions.proseDraft(
            promptCacheKey: proseCacheKey,
            loraAdapterPath: writerLoRA,
            maxTokens: beatMaxTokens,
            maxContextTokens: beatMaxContext
        )
        var proseOpts = GenerationOptions.proseDraft(
            promptCacheKey: proseCacheKey,
            loraAdapterPath: writerLoRA,
            maxTokens: proseMaxTokens,
            maxContextTokens: proseMaxContext
        )
        if !brief.runtime.dry {
            beatOpts.dryMultiplier = 0.0
            proseOpts.dryMultiplier = 0.0
        }
        if !brief.runtime.antislop {
            beatOpts.antislopEnabled = false
            proseOpts.antislopEnabled = false
        }
        if !brief.runtime.kv8 {
            beatOpts.kvBits = nil
            proseOpts.kvBits = nil
        }

        if let stylePack {
            log?("[style] Active: \(stylePack.name) (\(stylePack.id), pass=\(stylePack.preferredPass.rawValue), fps=\(targetFPS))")
        }

        var beats = ""
        var script: String
        var report: SlopReport
        var passes = 0

        if isShort {
            // Short path: one narration pass sized to the clip. No outline, no rewrite loop.
            log?("[1/3] Writing narration in one pass (~\(Int(targetDuration.rounded()))s clip, about \(targetWords) words, max \(proseMaxTokens) tokens)...")
            onEvent?(.stage(
                app: .shakespeare,
                stage: "draft",
                title: "Writing Narration",
                detail: "One pass sized to the clip · about \(targetWords) words · \(stylePack?.name ?? brief.stylePreset)",
                progress: 0.25
            ))
            onEvent?(.textReset(app: .shakespeare, channel: .script, title: "Narration"))
            let written = await writeNarration(
                system: proseSystem,
                prompt: """
                Write the spoken narration for a \(Int(targetDuration.rounded()))-second clip: about \(targetWords) words, \(hardMaxWords) at most.
                Title: \(brief.title)
                Topic: \(brief.topic)
                Output ONLY the sentences to be spoken, with nothing before or after them.
                """,
                options: proseOpts,
                maxWords: hardMaxWords,
                ctx: ctx
            )
            script = ShotlistRepair.cleanSpokenText(written)
            if ShotlistRepair.wordCount(script) > hardMaxWords {
                let before = ShotlistRepair.wordCount(script)
                script = ShotlistRepair.trimToWordBudget(script, maxWords: hardMaxWords)
                ctx.fallback(WriterFallback(
                    kind: WriterFallback.narrationTrimmed,
                    detail: "The narration had \(before) words; a \(Int(targetDuration.rounded()))-second clip carries at most \(hardMaxWords). It was shortened to \(ShotlistRepair.wordCount(script)) words at a sentence end."
                ))
            }
            onEvent?(.textSnapshot(app: .shakespeare, channel: .script, text: script, title: "Narration"))

            // Style findings are notes on a short clip, never a reason to rewrite or stop.
            report = linter.analyze(script, durationSec: targetDuration, voiceSpeed: voiceSpeed)
            Self.emitStyleNotes(report, onEvent: onEvent)
            if report.issues.isEmpty {
                log?("[2/3] Narration ready (\(report.wordCount) words, no style notes).")
            } else {
                log?("[2/3] Narration ready (\(report.wordCount) words). \(report.issues.count) style note(s), not blocking.")
            }
        } else {
            log?("[1/4] Generating \(beatCount)-beat sheet (~\(Int(targetDuration))s, ~\(targetWords)w @ \(String(format: "%.2f", voiceSpeed))× voice)...")
            onEvent?(.stage(
                app: .shakespeare,
                stage: "beats",
                title: "Outlining \(beatCount)-Beat Sheet",
                detail: "~\(Int(targetDuration))s · ~\(targetWords) words · \(stylePack?.name ?? brief.stylePreset)",
                progress: 0.12
            ))
            onEvent?(.textReset(app: .shakespeare, channel: .beats, title: "Beat Sheet Outline"))
            if case .text(let outline, _) = await ask(
                step: "beats",
                attempt: 1,
                system: proseSystem,
                prompt: "Create a \(beatCount)-beat visual outline for: \(brief.title). Topic: \(brief.topic). Total ~\(Int(targetDuration))s.",
                options: beatOpts,
                channel: .beats,
                ctx: ctx
            ) {
                beats = outline
            } else {
                log?("[1/4] No usable outline; writing the narration straight from the topic.")
            }
            onEvent?(.textSnapshot(app: .shakespeare, channel: .beats, text: beats, title: "Beat Sheet Outline"))

            log?("[2/4] Drafting narration (free text, DRY=\(brief.runtime.dry), Antislop=\(brief.runtime.antislop), max \(proseMaxTokens) tokens)...")
            onEvent?(.stage(
                app: .shakespeare,
                stage: "draft",
                title: "Writing Narration Script",
                detail: "Free-text prose · target ~\(targetWords) words",
                progress: 0.30
            ))
            onEvent?(.textReset(app: .shakespeare, channel: .script, title: "Narration Draft"))
            let draftPrompt = beats.isEmpty
                ? "Write tight spoken narration (~\(targetWords) words) for: \(brief.title). Topic: \(brief.topic)."
                : "Turn these beats into tight spoken narration (~\(targetWords) words):\n\(beats)"
            script = await writeNarration(
                system: proseSystem,
                prompt: draftPrompt,
                options: proseOpts,
                maxWords: hardMaxWords,
                ctx: ctx
            )
            onEvent?(.textSnapshot(app: .shakespeare, channel: .script, text: script, title: "Narration Draft"))

            report = linter.analyze(script, durationSec: targetDuration, voiceSpeed: voiceSpeed)
            Self.emitSlopReportEvents(report, passLabel: "Draft", onEvent: onEvent)
            var bestScript = script
            var bestReport = report
            while !bestReport.isClean && passes < maxRewritePasses && runLog.backendDownReason == nil {
                let prevScore = bestReport.score
                let prevIssueCount = bestReport.issues.count
                passes += 1
                log?("[2/4] Slop score \(bestReport.score) (\(bestReport.issues.count) issues) -> rewrite pass \(passes)...")
                onEvent?(.stage(
                    app: .shakespeare,
                    stage: "rewrite",
                    title: "Fixing \(bestReport.issues.count) Script Issue\(bestReport.issues.count == 1 ? "" : "s") (Rewrite \(passes)/\(maxRewritePasses))",
                    detail: "Slop score \(bestReport.score) -> cleaning phrasing & TTS pacing",
                    progress: 0.35 + (Double(passes) * 0.10)
                ))
                onEvent?(.textReset(app: .shakespeare, channel: .script, title: "Narration Rewrite Pass \(passes)"))
                let summary = bestReport.issues.map { "- [\($0.category.rawValue)] \($0.message)" }.joined(separator: "\n")
                guard case .text(let candidate, _) = await ask(
                    step: "rewrite",
                    attempt: passes,
                    system: proseSystem,
                    prompt: """
                    Rewrite the spoken narration below fixing ONLY these issues while keeping all physical facts and target length (~\(targetWords) words).
                    Output ONLY raw spoken sentences: no title, no "Revised:" header, no markdown (**bold**, bullets, # headings), and no [SFX] or speaker tags.
                    Issues to fix:
                    \(summary)

                    Draft:
                    \(bestScript)
                    """,
                    options: proseOpts,
                    channel: .script,
                    ctx: ctx
                ) else {
                    // A rewrite that gives nothing usable is not worth repeating: keep the best draft.
                    log?("[2/4] Rewrite pass \(passes) gave nothing usable -> keeping the best draft.")
                    onEvent?(.textSnapshot(app: .shakespeare, channel: .script, text: bestScript, title: "Kept Best Draft (Score \(bestReport.score))"))
                    break
                }
                let candidateReport = linter.analyze(candidate, durationSec: targetDuration, voiceSpeed: voiceSpeed)
                if candidateReport.isClean || candidateReport.score <= bestReport.score {
                    bestScript = candidate
                    bestReport = candidateReport
                    onEvent?(.textSnapshot(app: .shakespeare, channel: .script, text: bestScript, title: "Narration Rewrite Pass \(passes)"))
                    if bestReport.isClean || bestReport.score < prevScore {
                        let resolved = max(0, prevIssueCount - bestReport.issues.count)
                        onEvent?(.issue(
                            app: .shakespeare,
                            severity: .fixed,
                            category: "slop_fix",
                            title: bestReport.isClean ? "Script cleaned on rewrite \(passes)" : "Improved script on rewrite \(passes)",
                            detail: "Slop score \(prevScore) -> \(bestReport.score) (\(resolved) issue\(resolved == 1 ? "" : "s") resolved)"
                        ))
                    }
                    if !bestReport.isClean {
                        Self.emitSlopReportEvents(bestReport, passLabel: "Rewrite \(passes)", onEvent: onEvent)
                    }
                } else {
                    log?("[2/4] Rewrite pass \(passes) regressed (score \(candidateReport.score) > best \(bestReport.score)) -> keeping best draft.")
                    onEvent?(.textSnapshot(app: .shakespeare, channel: .script, text: bestScript, title: "Kept Best Draft (Score \(bestReport.score))"))
                    onEvent?(.issue(
                        app: .shakespeare,
                        severity: .info,
                        category: "slop_keep",
                        title: "Kept cleaner draft after rewrite \(passes)",
                        detail: "Rewrite scored \(candidateReport.score) vs existing best \(bestReport.score); reverted to cleaner draft."
                    ))
                }
            }
            script = bestScript
            report = bestReport
        }

        let targetChunks = max(1, Int(ceil(targetDuration / Self.chunkDurationSec)))
        let narrationChunks = Self.splitNarrationIntoChunks(script, targetCount: targetChunks)
        let chunkSec = targetDuration / Double(narrationChunks.count)
        let stepTag = isShort ? "[3/3]" : "[3/4]"

        if narrationChunks.count == 1 {
            log?("\(stepTag) Compiling shotlist.v1.json (low-temp Shot-Compiler)...")
        } else {
            log?("\(stepTag) Compiling shotlist.v1.json in \(narrationChunks.count) chunks (~\(Int(chunkSec))s each)...")
        }
        onEvent?(.stage(
            app: .shakespeare,
            stage: "compile",
            title: "Compiling Shotlist & 3D Blockouts",
            detail: narrationChunks.count == 1 ? "Structured Shotlist v1 JSON + Sculta geometry" : "\(narrationChunks.count) chunks (~\(Int(chunkSec))s each)",
            progress: 0.62
        ))

        let directorStyleNote: String
        if let stylePack, !stylePack.directorRules.isEmpty {
            directorStyleNote = "\n- Visual style: \(stylePack.name) (preferred ControlNet pass: \(stylePack.preferredPass.rawValue)). Include \"\(stylePack.preferredPass.rawValue)\" in blockout.render_passes.\n- Style direction: \(stylePack.directorRules)"
        } else {
            directorStyleNote = ""
        }
        let silentVideoRule = brief.videoAudioMuted
            ? "\n- Video-model audio is MUTED: keep motion_prompt strictly visual (physical movement & camera motion only — NEVER mention sound effects, music, or dialogue)."
            : ""
        let shotCountRule = isShort
            ? "\n- This is a short clip: use 1 to \(max(1, Int(ceil(targetDuration / 3.0)))) shots whose duration_sec values add up to about \(Int(targetDuration.rounded())) seconds."
            : ""

        let formatGuide = Self.shotlistFormatGuide(
            projectID: brief.projectID,
            title: brief.title,
            stylePreset: brief.stylePreset,
            fps: targetFPS,
            exampleDurationSec: min(chunkSec, 5.0)
        )

        let compilerSystem = """
        You are a technical 3D director. Convert the approved narration into a strict Shotlist v1 JSON object.
        Rules:
        - Output ONLY a single compact raw JSON object (no markdown fences, no commentary).
        - Each shot duration_sec must be in (0, 15] (prefer 2–5s for keyframe_i2v / depth_video).
        - frame_count must be one of 49, 73, 97, 121 (8n+1) aligned with duration_sec * \(targetFPS) fps.
        - Per-shot narration must be clean spoken text (no markdown, no [SFX]/stage cues) fitting duration_sec at \(String(format: "%.2f", voiceSpeed))× speed (<= ~\(String(format: "%.1f", 2.8 * voiceSpeed)) words/sec).
        - blockout.unit must be "m" and sculta_code must be concise valid Z-up Sculta-Pipe (2–8 short lines per shot).
        - Omit optional fields (assets, per_object_materials, reference_shot, video_engine_override) unless needed.
        - Keep camera/lens terms strictly in blockout.camera, NEVER inside controlnet.surface_prompt.
        - Put action/movement in motion_prompt, separate from surface_prompt.\(silentVideoRule)\(shotCountRule)\(directorStyleNote)

        \(formatGuide)

        \(Self.scultaSyntaxGuide)
        """
        // Short clips get a shot-list budget sized to the clip (about two shots for five seconds).
        let chunkMaxTokens: Int = isShort
            ? max(1536, min(4096, 512 + 640 * max(1, Int(ceil(targetDuration / 3.0)))))
            : max(3072, min(6144, Int(ceil(chunkSec * 200.0))))
        let chunkMaxContext = min(14_336, max(6144, chunkMaxTokens + 4096))
        var compilerOpts = GenerationOptions.shotCompiler(
            grammar: brief.runtime.xgrammar ? grammar : nil,
            jsonSchema: brief.runtime.xgrammar ? StudioJSONSchemas.shotlistV1 : nil,
            promptCacheKey: brief.runtime.promptCache ? "director_\(brief.projectID)" : nil,
            loraAdapterPath: directorLoRA,
            maxTokens: chunkMaxTokens,
            maxContextTokens: chunkMaxContext
        )
        if !brief.runtime.kv8 { compilerOpts.kvBits = nil }

        let activeValidator = ShotlistValidator(voiceSpeed: voiceSpeed, videoAudioMuted: brief.videoAudioMuted)

        var mergedShots: [Shot] = []
        var allWarnings: [String] = []
        var baseShotlist: Shotlist?
        var globalShotIdx = 0
        var previousShotContext: String?

        for (chunkIdx, chunkText) in narrationChunks.enumerated() {
            let chunkTag = narrationChunks.count > 1 ? " [chunk \(chunkIdx + 1)/\(narrationChunks.count)]" : ""
            if narrationChunks.count > 1 {
                log?("\(stepTag) Compiling chunk \(chunkIdx + 1)/\(narrationChunks.count)...")
            }
            let (chunkList, chunkWarnings) = await compileChunk(
                narration: chunkText,
                chunkIndex: chunkIdx,
                chunkCount: narrationChunks.count,
                chunkDurationSec: chunkSec,
                previousShotContext: previousShotContext,
                system: compilerSystem,
                options: compilerOpts,
                validator: activeValidator,
                chunkTag: chunkTag,
                ctx: ctx
            )
            if baseShotlist == nil { baseShotlist = chunkList }
            allWarnings.append(contentsOf: chunkWarnings)
            if let last = chunkList.shots.last {
                previousShotContext = "Previous chunk ended with: \(last.narration.prefix(120)) | motion: \(last.motionPrompt.prefix(80))"
            }
            if narrationChunks.count == 1 {
                mergedShots.append(contentsOf: chunkList.shots)
            } else {
                for var shot in chunkList.shots {
                    globalShotIdx += 1
                    shot.shotID = String(format: "sc%02d_sh%03d", chunkIdx + 1, globalShotIdx)
                    mergedShots.append(shot)
                }
            }
        }

        var finalShotlist = baseShotlist ?? Shotlist(projectID: brief.projectID, title: brief.title, fps: targetFPS, shots: [])
        finalShotlist.projectID = brief.projectID
        finalShotlist.title = brief.title
        finalShotlist.createdAt = finalShotlist.createdAt ?? Date()
        if !brief.stylePreset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalShotlist.stylePreset = brief.stylePreset
        }
        finalShotlist.shots = mergedShots

        // Every chunk was validated or repaired above, so this should find nothing. If it ever
        // does, finish with a plain shot list instead of ending the run without one.
        let finalErrors = activeValidator.validate(finalShotlist)
        if !finalErrors.isEmpty {
            let first = finalErrors.first.map { "[\($0.shotID ?? "root").\($0.field)] \($0.message)" } ?? ""
            finalShotlist = appBuiltShotlist(
                narration: script,
                durationSec: targetDuration,
                reason: "The merged shot list still had \(finalErrors.count) problem(s) (\(first)).",
                shotIDPrefix: "sc01_sh",
                ctx: ctx
            )
            finalShotlist.createdAt = Date()
        } else {
            // Hold the clip to the length that was asked for. The model is told the total, but
            // nothing held it to that: a 14-second request came back as 16 seconds.
            var fitted = finalShotlist
            let fit = ShotlistRepair.fitTotalDuration(
                &fitted.shots,
                targetSec: targetDuration,
                fps: fitted.fps,
                voiceSpeed: voiceSpeed
            )
            let asked = ShotlistRepair.secondsText(targetDuration)
            if fit.changed, activeValidator.validate(fitted).isEmpty {
                finalShotlist = fitted
                var note = "The shots added up to \(ShotlistRepair.secondsText(fit.beforeSec)) s, but \(asked) s was asked for. The app scaled the shot lengths to fit"
                if abs(fit.afterSec - targetDuration) > 0.05 {
                    note += " as far as the rules allow (now \(ShotlistRepair.secondsText(fit.afterSec)) s)"
                }
                note += "."
                log?("[note] \(note)")
                allWarnings.append(note)
                onEvent?(.issue(
                    app: .shakespeare,
                    severity: .info,
                    category: "clip_length",
                    title: "Shot lengths fitted to \(asked) s",
                    detail: note
                ))
            } else if abs(fit.beforeSec - targetDuration) > ShotlistRepair.durationTolerance(targetSec: targetDuration) {
                let note = "The shots add up to \(ShotlistRepair.secondsText(fit.beforeSec)) s, but \(asked) s was asked for. Their lengths could not be changed without breaking a rule, so the clip keeps the length the model wrote."
                log?("[note] \(note)")
                allWarnings.append(note)
            }
        }

        let fallbacks = runLog.fallbacks
        let doneTag = isShort ? "[3/3]" : "[4/4]"
        if fallbacks.isEmpty {
            log?("\(doneTag) Validated \(finalShotlist.shots.count) shots cleanly.")
            onEvent?(.issue(
                app: .shakespeare,
                severity: .info,
                category: "validated",
                title: "Validated \(finalShotlist.shots.count) shot\(finalShotlist.shots.count == 1 ? "" : "s") cleanly",
                detail: "Script & Shotlist v1 passed schema, TTS, and 3D checks."
            ))
        } else {
            log?("\(doneTag) Shot list ready: \(finalShotlist.shots.count) shot(s). The app stepped in \(fallbacks.count) time(s); see the [fallback] lines above.")
        }
        onEvent?(.stage(
            app: .shakespeare,
            stage: "done",
            title: fallbacks.isEmpty ? "Script & Shotlist Ready" : "Script & Shotlist Ready (app stepped in \(fallbacks.count)×)",
            detail: "\(finalShotlist.shots.count) shot\(finalShotlist.shots.count == 1 ? "" : "s") validated",
            progress: 1.0
        ))
        return AgentOutput(
            beats: beats,
            script: script,
            slopReport: report,
            rewritePassesUsed: passes,
            shotlist: finalShotlist,
            validationWarnings: allWarnings,
            fallbacks: fallbacks,
            failedAttempts: runLog.attempts,
            llmCalls: runLog.calls,
            usedShortPath: isShort
        )
    }

    /// Writes the narration. A reply that is blank, stuck or empty gets one more try with the
    /// long style instructions removed; after that (or when the backend itself fails) the
    /// user's own topic text is used so the run can carry on.
    private func writeNarration(
        system: String,
        prompt: String,
        options: GenerationOptions,
        maxWords: Int,
        ctx: RunContext
    ) async -> String {
        var sys = system
        var opts = options
        var lastProblem = ctx.runLog.backendDownReason ?? "no reply"
        tries: for attempt in 1...2 {
            if ctx.runLog.backendDownReason != nil { break }
            switch await ask(step: "narration", attempt: attempt, system: sys, prompt: prompt, options: opts, channel: .script, ctx: ctx) {
            case .text(let text, _):
                return text
            case .unusable(_, let detail):
                lastProblem = detail
                sys = "You write short spoken narration for video. Output only the sentences to be spoken."
                opts.temperature = 0.4
                opts.dryMultiplier = 0.0
                opts.antislopEnabled = false
                opts.promptCacheKey = nil
                if attempt == 1 {
                    ctx.onEvent?(.textReset(app: .shakespeare, channel: .script, title: "Narration (second try)"))
                }
            case .backendError(let message):
                lastProblem = message
                ctx.runLog.markBackendDown(message)
                break tries
            }
        }
        let source = ctx.brief.topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ctx.brief.title : ctx.brief.topic
        let text = ShotlistRepair.trimToWordBudget(ShotlistRepair.cleanSpokenText(source), maxWords: maxWords)
        ctx.fallback(WriterFallback(
            kind: WriterFallback.narrationFromTopic,
            detail: "The writer model gave no usable narration (\(Self.oneLine(lastProblem, limit: 200))). Your own text is used as the narration instead."
        ))
        return text
    }

    private static func tokenSink(
        channel: StudioLiveTextChannel,
        onEvent: (@Sendable (StudioLiveEvent) -> Void)?
    ) -> (@Sendable (String) -> Void)? {
        guard let onEvent else { return nil }
        return { delta in
            onEvent(.textDelta(app: .shakespeare, channel: channel, text: delta))
        }
    }

    private static func emitSlopReportEvents(
        _ report: SlopReport,
        passLabel: String,
        onEvent: (@Sendable (StudioLiveEvent) -> Void)?
    ) {
        guard let onEvent else { return }
        if report.issues.isEmpty {
            onEvent(.issue(
                app: .shakespeare,
                severity: .fixed,
                category: "slop_clean",
                title: "\(passLabel) passed Anti-Slop & TTS checks",
                detail: "Score \(report.score) · \(report.wordCount) words · σ=\(String(format: "%.1f", report.sentenceLengthStdDev))"
            ))
            return
        }
        // Emit up to 10 concrete issues per pass so the user sees exact caught bugs without flooding the list.
        for issue in report.issues.prefix(10) {
            onEvent(.issue(
                app: .shakespeare,
                severity: issue.severity >= 3 ? .error : .warning,
                category: issue.category.rawValue,
                title: "[\(issue.category.rawValue)] \(issue.match)",
                detail: issue.message
            ))
        }
        if report.issues.count > 10 {
            onEvent(.issue(
                app: .shakespeare,
                severity: .warning,
                category: "slop",
                title: "+\(report.issues.count - 10) more writing issue(s)",
                detail: "Total slop score \(report.score) across \(report.issues.count) findings."
            ))
        }
    }

    /// Short-clip version of the style report: findings are shown as notes and never block.
    private static func emitStyleNotes(
        _ report: SlopReport,
        onEvent: (@Sendable (StudioLiveEvent) -> Void)?
    ) {
        guard let onEvent else { return }
        for issue in report.issues.prefix(6) {
            onEvent(.issue(
                app: .shakespeare,
                severity: .info,
                category: "style_note",
                title: "Style note: \(issue.match)",
                detail: issue.message
            ))
        }
        if report.issues.count > 6 {
            onEvent(.issue(
                app: .shakespeare,
                severity: .info,
                category: "style_note",
                title: "+\(report.issues.count - 6) more style note(s)",
                detail: "Notes only. Short clips are not rewritten."
            ))
        }
    }

    /// Checks every shot's Sculta code with the real `sculta`. If `sculta` itself cannot be run,
    /// the check is skipped for the rest of the run with one note instead of ending the run.
    private func sceneProblems(
        in shotlist: Shotlist,
        emitOverlapWarnings: Bool,
        ctx: RunContext
    ) -> (errors: [ValidationErrorItem], warnings: [String]) {
        guard let sculta else { return ([], []) }
        var errors: [ValidationErrorItem] = []
        var warnings: [String] = []
        for shot in shotlist.shots {
            guard let code = shot.blockout.scultaCode,
                  !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            do {
                let res = try sculta.eval(code: code, strict: true, critique: true)
                if !res.isSuccess {
                    errors.append(.init(
                        shotID: shot.shotID,
                        field: "blockout.sculta_code",
                        message: "sculta strict eval failed (exit \(res.exitCode)): \(res.errorSummary)"
                    ))
                }
                if !res.intersectingPairs.isEmpty {
                    warnings.append("\(shot.shotID): sculta intersecting \(res.intersectingPairs.joined(separator: ", "))")
                    if emitOverlapWarnings {
                        ctx.onEvent?(.issue(
                            app: .shakespeare,
                            severity: .warning,
                            category: "sculta",
                            title: "Overlapping 3D parts",
                            detail: "Intersecting: \(res.intersectingPairs.joined(separator: ", "))",
                            shotID: shot.shotID
                        ))
                    }
                }
            } catch {
                if ctx.runLog.shouldGiveScultaNote() {
                    ctx.log?("[note] Could not run sculta (\(error.localizedDescription)); 3D code is not checked in this run.")
                }
                return (errors, warnings)
            }
        }
        return (errors, warnings)
    }

    /// A plain shot list built from the narration alone, recorded as a fallback.
    private func appBuiltShotlist(
        narration: String,
        durationSec: Double,
        reason: String,
        shotIDPrefix: String,
        ctx: RunContext
    ) -> Shotlist {
        let list = ShotlistRepair.plainShotlist(
            projectID: ctx.brief.projectID,
            title: ctx.brief.title,
            stylePreset: ctx.brief.stylePreset,
            narration: narration,
            totalDurationSec: durationSec,
            fps: ctx.targetFPS,
            voiceSpeed: ctx.voiceSpeed,
            shotIDPrefix: shotIDPrefix
        )
        ctx.fallback(WriterFallback(
            kind: WriterFallback.appBuiltShotlist,
            detail: "\(reason) The app built a plain shot list from the narration: \(list.shots.count) shot(s), a simple default 3D scene and a slow zoom."
        ))
        return list
    }

    /// Finishes a shot list the model wrote but could not get fully valid: a shot whose 3D code
    /// does not run gets the default scene, out-of-range fields are corrected, and a shot that
    /// still fails is rebuilt as a plain shot. Never throws and always returns a valid list.
    private func finishWithoutModel(
        _ candidate: Shotlist,
        narration: String,
        chunkDurationSec: Double,
        validator activeValidator: ShotlistValidator,
        ctx: RunContext
    ) -> Shotlist {
        var list = candidate
        _ = ShotlistRepair.normalizeRoot(&list, projectID: ctx.brief.projectID, title: ctx.brief.title, fps: ctx.targetFPS)
        guard !list.shots.isEmpty else {
            return appBuiltShotlist(
                narration: narration,
                durationSec: chunkDurationSec,
                reason: "The model's shot list had no shots.",
                shotIDPrefix: "sc01_sh",
                ctx: ctx
            )
        }

        // 1. 3D code that does not run: that shot gets the default scene.
        let sceneCheck = sceneProblems(in: list, emitOverlapWarnings: false, ctx: ctx)
        for problem in sceneCheck.errors {
            guard let sid = problem.shotID, let i = list.shots.firstIndex(where: { $0.shotID == sid }) else { continue }
            list.shots[i].blockout.scultaCode = ShotlistRepair.defaultSceneCode
            list.shots[i].blockout.camera = ShotlistRepair.defaultCamera
            list.shots[i].blockout.assets = nil
            ctx.fallback(WriterFallback(
                kind: WriterFallback.defaultScene,
                shotID: sid,
                detail: "The 3D code the model wrote for this shot did not run (\(Self.oneLine(problem.message, limit: 180))). A simple default scene is used for this shot."
            ))
        }

        // 2. Fields outside their allowed range: corrected in place, everything valid is kept.
        for i in list.shots.indices {
            let (fixed, changes) = ShotlistRepair.fixShot(
                list.shots[i],
                fps: list.fps,
                voiceSpeed: ctx.voiceSpeed,
                videoAudioMuted: ctx.brief.videoAudioMuted,
                title: ctx.brief.title
            )
            if !changes.isEmpty {
                list.shots[i] = fixed
                ctx.fallback(WriterFallback(
                    kind: WriterFallback.shotFieldsFixed,
                    shotID: fixed.shotID,
                    detail: "Corrected by the app: \(changes.joined(separator: ", "))."
                ))
            }
        }

        // 3. Anything still failing: rebuild that shot as a plain shot from its narration.
        var remaining = activeValidator.validate(list)
        if !remaining.isEmpty {
            let badIDs = Set(remaining.compactMap(\.shotID))
            for i in list.shots.indices where badIDs.contains(list.shots[i].shotID) {
                let old = list.shots[i]
                let reason = remaining.first(where: { $0.shotID == old.shotID }).map { "[\($0.field)] \($0.message)" } ?? "a check failed"
                list.shots[i] = ShotlistRepair.plainShot(
                    shotID: old.shotID,
                    beatID: old.beatID.isEmpty ? String(format: "b%02d", i + 1) : old.beatID,
                    narration: old.narration,
                    durationSec: old.durationSec,
                    fps: list.fps,
                    title: ctx.brief.title,
                    voiceSpeed: ctx.voiceSpeed,
                    seed: 1001 + i
                )
                ctx.fallback(WriterFallback(
                    kind: WriterFallback.plainShot,
                    shotID: old.shotID,
                    detail: "This shot still failed a check (\(Self.oneLine(reason, limit: 180))). It was rebuilt as a plain shot: its narration over the default scene with a slow zoom."
                ))
            }
            remaining = activeValidator.validate(list)
        }
        if !remaining.isEmpty {
            let first = remaining.first.map { "[\($0.shotID ?? "root").\($0.field)] \($0.message)" } ?? ""
            return appBuiltShotlist(
                narration: narration,
                durationSec: chunkDurationSec,
                reason: "The model's shot list could not be corrected (\(Self.oneLine(first, limit: 180))).",
                shotIDPrefix: "sc01_sh",
                ctx: ctx
            )
        }
        return list
    }

    /// Writes the shot list for one chunk of narration. Each retry removes something instead of
    /// repeating: the first try uses JSON forcing (when it is on), later tries do not, and when
    /// no try gives a clean shot list the app finishes it without the model. Never throws.
    private func compileChunk(
        narration: String,
        chunkIndex: Int,
        chunkCount: Int,
        chunkDurationSec: Double,
        previousShotContext: String?,
        system: String,
        options: GenerationOptions,
        validator activeValidator: ShotlistValidator,
        chunkTag: String,
        ctx: RunContext
    ) async -> (Shotlist, [String]) {
        let brief = ctx.brief
        let log = ctx.log
        let onEvent = ctx.onEvent
        var compilerPrompt = """
        project_id: \(brief.projectID)
        title: \(brief.title)
        style_preset: \(brief.stylePreset)
        fps: \(ctx.targetFPS)
        resolution: 704x512
        target_chunk_duration_sec: \(Int(chunkDurationSec.rounded()))
        voice_speed: \(String(format: "%.2f", brief.voiceSpeed))
        """
        if chunkCount > 1 {
            compilerPrompt += "\nchunk: \(chunkIndex + 1)/\(chunkCount)"
        }
        if let prev = previousShotContext, !prev.isEmpty {
            compilerPrompt += "\nprevious_shot_context: \(prev)"
        }
        compilerPrompt += "\nNarration:\n\(narration)"

        let basePrompt = compilerPrompt
        var attemptOpts = options
        let totalTries = 1 + max(0, maxRepairPasses)
        var best: (list: Shotlist, errors: [ValidationErrorItem])?
        var lastProblem = ctx.runLog.backendDownReason.map { "the writer model is not available: \($0)" } ?? "no reply"
        var triesMade = 0

        tries: for attempt in 1...totalTries {
            if ctx.runLog.backendDownReason != nil { break }
            if attempt > 1 {
                // Each retry removes something: from the second try on, no JSON forcing.
                attemptOpts.jsonSchema = nil
                attemptOpts.gbnfGrammar = nil
            }
            triesMade = attempt
            let forcing = attemptOpts.jsonSchema != nil || attemptOpts.gbnfGrammar != nil
            let passTitle = attempt == 1
                ? "Shotlist JSON\(chunkTag)"
                : "Shotlist try \(attempt)/\(totalTries), no JSON forcing\(chunkTag)"
            onEvent?(.textReset(app: .shakespeare, channel: .shotlist, title: passTitle))
            let nextStep = attempt < totalTries
                ? "Next: try \(attempt + 1) without JSON forcing."
                : "Next: the app finishes the shot list itself."

            let raw: String
            let reply: LLMReply
            switch await ask(step: "shotlist", attempt: attempt, system: system, prompt: compilerPrompt, options: attemptOpts, channel: .shotlist, ctx: ctx) {
            case .text(let text, let rep):
                raw = text
                reply = rep
            case .unusable(let kind, let detail):
                lastProblem = detail
                onEvent?(.issue(
                    app: .shakespeare,
                    severity: .error,
                    category: kind,
                    title: "Shot list try \(attempt) gave nothing usable\(chunkTag)",
                    detail: detail,
                    suggestedFix: nextStep
                ))
                onEvent?(.stage(
                    app: .shakespeare,
                    stage: "repair",
                    title: attempt < totalTries ? "Trying Again Without JSON Forcing (\(attempt + 1)/\(totalTries))" : "Finishing The Shot List Without The Model",
                    detail: detail,
                    progress: 0.78
                ))
                // The same request again, with the token limit unchanged: a blank run or an
                // empty reply is never a reason to let the model write for longer.
                compilerPrompt = basePrompt
                continue tries
            case .backendError(let message):
                lastProblem = message
                onEvent?(.issue(
                    app: .shakespeare,
                    severity: .error,
                    category: "backend_error",
                    title: "Shot list try \(attempt) failed to run\(chunkTag)",
                    detail: message,
                    suggestedFix: (attempt == 1 && forcing && attempt < totalTries) ? nextStep : "Next: the app finishes the shot list itself."
                ))
                if attempt == 1 && forcing && attempt < totalTries {
                    // The failure may come from the JSON forcing itself: one more try without it.
                    compilerPrompt = basePrompt
                    continue tries
                }
                ctx.runLog.markBackendDown(message)
                break tries
            }

            let cleaned = Self.extractJSONObject(from: raw)
            onEvent?(.textSnapshot(app: .shakespeare, channel: .shotlist, text: cleaned, title: passTitle))

            var shotlist: Shotlist
            do {
                guard let data = cleaned.data(using: .utf8) else {
                    throw ScriptAgentError.invalidShotlistJSON("Response was not valid UTF-8")
                }
                shotlist = try AtomicIO.makeDecoder().decode(Shotlist.self, from: data)
            } catch {
                let cutOff = Self.wasCutOffMidContent(reply, json: cleaned)
                let decodeReason = Self.describeDecodeFailure(error, raw: cleaned, reply: reply, maxTokens: attemptOpts.maxTokens)
                lastProblem = decodeReason
                recordFailedTry(
                    step: "shotlist", attempt: attempt, outcome: cutOff ? "cut_off" : "invalid_json", detail: decodeReason,
                    reply: reply, options: attemptOpts, system: system, prompt: compilerPrompt, errors: [], ctx: ctx
                )
                onEvent?(.issue(
                    app: .shakespeare,
                    severity: .error,
                    category: "json",
                    title: cutOff ? "Shotlist JSON truncated\(chunkTag)" : "Malformed Shotlist JSON\(chunkTag)",
                    detail: decodeReason,
                    suggestedFix: nextStep
                ))
                if attempt < totalTries {
                    onEvent?(.stage(
                        app: .shakespeare,
                        stage: "repair",
                        title: cutOff
                            ? "Re-Compiling Compact Shotlist (\(attempt + 1)/\(totalTries))"
                            : "Repairing Invalid Shotlist JSON (\(attempt + 1)/\(totalTries))",
                        detail: decodeReason,
                        progress: 0.78
                    ))
                }
                if cutOff {
                    // Cut off while still writing real content: the one case where a higher limit helps.
                    attemptOpts.maxTokens = min(8192, max(attemptOpts.maxTokens + 1024, attemptOpts.maxTokens * 3 / 2))
                    attemptOpts.maxContextTokens = max(attemptOpts.maxContextTokens, attemptOpts.maxTokens + 4096)
                    compilerPrompt = """
                    Your previous Shotlist v1 JSON was truncated mid-output before closing.
                    Produce a more concise Shotlist v1 JSON that finishes cleanly: keep sculta_code to 3–6 short lines per shot, omit optional fields (assets, per_object_materials, reference_shot, video_engine_override), and keep prompts crisp.
                    \(basePrompt)
                    """
                } else {
                    compilerPrompt = """
                    Fix this Shotlist v1 JSON decode error and return ONLY the complete valid Shotlist v1 JSON object.
                    Decode error: \(decodeReason)

                    Previous JSON:
                    \(cleaned)
                    """
                }
                continue tries
            }

            // Line breaks spelled out as "\n" text inside scene code are read as line breaks:
            // the real sculta rejects any backslash. The code itself is not changed.
            let unescaped = ShotlistRepair.unescapeSceneCode(in: &shotlist)
            if !unescaped.isEmpty {
                log?("[note] Scene code line breaks came as \\n text in \(unescaped.joined(separator: ", ")); read as real line breaks.")
            }

            var errors = activeValidator.validate(shotlist)
            let sceneCheck = sceneProblems(in: shotlist, emitOverlapWarnings: true, ctx: ctx)
            errors.append(contentsOf: sceneCheck.errors)

            if errors.isEmpty {
                if attempt > 1 {
                    onEvent?(.issue(
                        app: .shakespeare,
                        severity: .fixed,
                        category: "repair",
                        title: "Shotlist repair succeeded\(chunkTag)",
                        detail: "Try \(attempt) gave a clean shot list."
                    ))
                }
                return (shotlist, sceneCheck.warnings)
            }

            let firstSummary = errors.first.map { "[\($0.shotID ?? "root").\($0.field)] \($0.message)" } ?? ""
            lastProblem = "\(errors.count) problem(s), first: \(firstSummary)"
            recordFailedTry(
                step: "shotlist", attempt: attempt, outcome: "invalid_shotlist", detail: lastProblem,
                reply: reply, options: attemptOpts, system: system, prompt: compilerPrompt,
                errors: errors.map { "[\($0.shotID ?? "root").\($0.field)] \($0.message)" }, ctx: ctx
            )
            if best == nil || errors.count <= best!.errors.count {
                best = (shotlist, errors)
            }
            for err in errors.prefix(8) {
                let isSculta = err.field == "blockout.sculta_code"
                onEvent?(.issue(
                    app: .shakespeare,
                    severity: .error,
                    category: isSculta ? "sculta" : "schema",
                    title: isSculta ? "3D Sculta geometry bug" : "[\(err.field)] validation bug",
                    detail: err.message,
                    shotID: err.shotID,
                    suggestedFix: nextStep
                ))
            }
            if attempt < totalTries {
                onEvent?(.stage(
                    app: .shakespeare,
                    stage: "repair",
                    title: "Fixing \(errors.count) Shotlist/3D Bug\(errors.count == 1 ? "" : "s") (\(attempt + 1)/\(totalTries))",
                    detail: errors.first?.message ?? "Repairing Shotlist v1",
                    shotID: errors.first?.shotID,
                    progress: 0.80 + (Double(attempt - 1) * 0.06)
                ))
                let errText = errors.map { "- [\($0.shotID ?? "root").\($0.field)] \($0.message)" }.joined(separator: "\n")
                let hasScultaErr = errors.contains(where: { $0.field == "blockout.sculta_code" })
                let scultaHint = hasScultaErr
                    ? "\nFor sculta_code fixes: use ONLY simple separate named lines with box(sx,sy,sz), cyl(r,h,segs=32), sphere(r), cone(r1,r2,h) piped via | move(x,y,z) | rot(rx,ry,rz) | align_z0(z) | on(part). No // comments, no semicolons, no boolean cut/add if simple primitives suffice."
                    : ""
                compilerPrompt = "Repair these Shotlist v1 errors and return ONLY valid JSON:\n\(errText)\(scultaHint)\n\nJSON:\n\(cleaned)"
            }
        }

        // No try gave a clean shot list: finish without the model instead of ending the run.
        onEvent?(.stage(
            app: .shakespeare,
            stage: "repair",
            title: "Finishing The Shot List Without The Model\(chunkTag)",
            detail: Self.oneLine(lastProblem, limit: 200),
            progress: 0.9
        ))
        let prefix = chunkCount > 1 ? String(format: "sc%02d_sh", chunkIndex + 1) : "sc01_sh"
        if let best {
            log?("[shotlist]\(chunkTag) No clean shot list after \(triesMade) tr\(triesMade == 1 ? "y" : "ies"); the app corrects what the model wrote.")
            let finished = finishWithoutModel(
                best.list,
                narration: narration,
                chunkDurationSec: chunkDurationSec,
                validator: activeValidator,
                ctx: ctx
            )
            return (finished, [])
        }
        let reason = triesMade == 0
            ? "The writer model is not available (\(Self.oneLine(lastProblem, limit: 160)))."
            : "The model gave no usable shot list in \(triesMade) tr\(triesMade == 1 ? "y" : "ies") (last problem: \(Self.oneLine(lastProblem, limit: 160)))."
        let built = appBuiltShotlist(
            narration: narration,
            durationSec: chunkDurationSec,
            reason: reason,
            shotIDPrefix: prefix,
            ctx: ctx
        )
        return (built, [])
    }

    /// Text with thinking blocks removed. Unlike `stripThinkingBlocks`, a reply that is nothing
    /// but thinking gives an empty string, so it is treated as an empty reply.
    public static func visibleText(_ text: String) -> String {
        var cleaned = text
        for pattern in thinkingBlockPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                cleaned = regex.stringByReplacingMatches(
                    in: cleaned,
                    range: NSRange(cleaned.startIndex..., in: cleaned),
                    withTemplate: ""
                )
            }
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Like `describeJSONDecodeError`, but says so when the model itself ended the reply early
    /// (so nobody reads it as "hit the token limit").
    static func describeDecodeFailure(_ error: Error, raw: String, reply: LLMReply, maxTokens: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if reply.finishReason == .stop, !trimmed.isEmpty, isLikelyTruncatedJSON(trimmed) {
            let tail = String(trimmed.suffix(90)).replacingOccurrences(of: "\n", with: " ")
            return "The model ended its reply before the JSON was complete (\(trimmed.count) chars); ended with: ...\(tail)"
        }
        return describeJSONDecodeError(error, raw: raw, maxTokens: maxTokens)
    }

    /// Squeezes a message onto one line and shortens it for labels.
    static func oneLine(_ text: String, limit: Int) -> String {
        let flat = text.split(whereSeparator: { $0.isNewline }).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    /// Splits narration into up to `targetCount` balanced chunks preferring sentence boundaries.
    public static func splitNarrationIntoChunks(_ text: String, targetCount: Int) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard targetCount > 1, !trimmed.isEmpty else { return [trimmed] }

        var sentences: [String] = []
        var current = ""
        for ch in trimmed {
            current.append(ch)
            if ch == "." || ch == "!" || ch == "?" || ch.isNewline {
                let s = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { sentences.append(s) }
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { sentences.append(tail) }

        if sentences.count <= 1 {
            let words = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard words.count > 1 else { return [trimmed] }
            let count = min(targetCount, words.count)
            let base = words.count / count
            let rem = words.count % count
            var out: [String] = []
            var idx = 0
            for i in 0..<count {
                let len = base + (i < rem ? 1 : 0)
                out.append(words[idx..<(idx + len)].joined(separator: " "))
                idx += len
            }
            return out
        }

        let count = min(targetCount, sentences.count)
        if count >= sentences.count { return sentences }
        let totalChars = sentences.reduce(0) { $0 + $1.count }
        let ideal = max(1, totalChars / count)
        var chunks: [String] = []
        var bucket: [String] = []
        var bucketChars = 0

        for (i, s) in sentences.enumerated() {
            let remainingSentences = sentences.count - i
            let remainingBuckets = count - chunks.count
            let neededAfterCurrent = remainingBuckets - 1
            if !bucket.isEmpty && neededAfterCurrent > 0 && remainingSentences >= neededAfterCurrent && (bucketChars + s.count > ideal || remainingSentences == neededAfterCurrent) {
                chunks.append(bucket.joined(separator: " "))
                bucket = []
                bucketChars = 0
            }
            bucket.append(s)
            bucketChars += s.count + 1
        }
        if !bucket.isEmpty {
            chunks.append(bucket.joined(separator: " "))
        }
        return chunks.isEmpty ? [trimmed] : chunks
    }

    /// Revises only the single shot referenced in `feedback`, running schema + Sculta strict validation
    /// with up to `maxRepairPasses` retries, and preserves `shot_id`.
    public func reviseShot(
        shotlist: Shotlist,
        feedback: RenderFeedback,
        grammar: String? = nil,
        directorLoRA: String? = nil,
        voiceSpeed: Double = 1.0,
        videoAudioMuted: Bool = true,
        runtime: RuntimeSettings = RuntimeSettings(),
        onEvent: (@Sendable (StudioLiveEvent) -> Void)? = nil
    ) async throws -> Shotlist {
        guard let idx = shotlist.shots.firstIndex(where: { $0.shotID == feedback.shotID }) else {
            return shotlist
        }
        let targetShot = shotlist.shots[idx]
        onEvent?(.stage(
            app: .shakespeare,
            stage: "revise",
            title: "Revising \(targetShot.shotID) (\(feedback.reason.rawValue))",
            detail: feedback.details,
            shotID: targetShot.shotID
        ))
        onEvent?(.issue(
            app: .shakespeare,
            severity: .warning,
            category: feedback.reason.rawValue,
            title: "Feedback from Render on \(targetShot.shotID)",
            detail: feedback.details,
            shotID: targetShot.shotID,
            suggestedFix: feedback.suggestedFix
        ))
        let shotJSON = String(data: try AtomicIO.makeEncoder().encode(targetShot), encoding: .utf8) ?? "{}"
        var opts = GenerationOptions.shotCompiler(
            grammar: runtime.xgrammar ? grammar : nil,
            jsonSchema: runtime.xgrammar ? StudioJSONSchemas.shotV1 : nil,
            promptCacheKey: runtime.promptCache ? "revise_\(shotlist.projectID)" : nil,
            loraAdapterPath: directorLoRA,
            maxTokens: 1536,
            maxContextTokens: 4096
        )
        if !runtime.kv8 { opts.kvBits = nil }
        let activeValidator = ShotlistValidator(voiceSpeed: voiceSpeed, videoAudioMuted: videoAudioMuted)
        let muteHint = videoAudioMuted ? " Keep motion_prompt strictly visual (no audio/SFX cues)." : ""
        var prompt = """
        Revise ONLY this single Shot v1 JSON to fix feedback. Keep shot_id as "\(targetShot.shotID)".
        Keep narration clean spoken English (no markdown or [SFX] tags) fitting duration_sec at \(String(format: "%.2f", voiceSpeed))× speed.\(muteHint)
        Reason: \(feedback.reason.rawValue)
        Details: \(feedback.details)
        Suggested fix: \(feedback.suggestedFix ?? "none")
        Shot JSON:
        \(shotJSON)
        """
        let baseRevisePrompt = prompt
        var lastErrors: [ValidationErrorItem] = []

        for attempt in 0...maxRepairPasses {
            let revTitle = attempt == 0
                ? "Revising \(targetShot.shotID)"
                : "Repairing \(targetShot.shotID) (\(attempt)/\(maxRepairPasses))"
            onEvent?(.textReset(app: .shakespeare, channel: .revision, title: revTitle))
            if attempt > 0 {
                // Each retry removes something: from the second try on, no JSON forcing.
                opts.jsonSchema = nil
                opts.gbnfGrammar = nil
            }
            let reply = try await backend.generateReply(
                system: "Return ONLY the fixed Shot v1 JSON object.\n\n\(Self.scultaSyntaxGuide)",
                prompt: prompt,
                options: opts,
                onToken: Self.tokenSink(channel: .revision, onEvent: onEvent)
            )
            let unusable = Self.replyProblem(reply)
            let cleaned = Self.extractJSONObject(from: Self.visibleText(reply.text))
            onEvent?(.textSnapshot(app: .shakespeare, channel: .revision, text: cleaned, title: revTitle))
            var revised: Shot
            do {
                if let unusable {
                    throw ScriptAgentError.invalidShotlistJSON(unusable.detail)
                }
                guard let data = cleaned.data(using: .utf8) else {
                    throw ScriptAgentError.invalidShotlistJSON("Revision response was not valid UTF-8")
                }
                revised = try AtomicIO.makeDecoder().decode(Shot.self, from: data)
            } catch {
                // Raise the limit only for a reply cut off mid-content, never after blanks or nothing.
                let truncated = unusable == nil && Self.wasCutOffMidContent(reply, json: cleaned)
                let decodeReason = unusable?.detail
                    ?? Self.describeDecodeFailure(error, raw: cleaned, reply: reply, maxTokens: opts.maxTokens)
                onEvent?(.issue(
                    app: .shakespeare,
                    severity: .error,
                    category: unusable?.kind ?? "json",
                    title: truncated ? "Shot revision JSON truncated" : "Invalid JSON during \(targetShot.shotID) revision",
                    detail: decodeReason,
                    shotID: targetShot.shotID
                ))
                if attempt == maxRepairPasses {
                    throw ScriptAgentError.invalidShotlistJSON("\(decodeReason)\nPreview: \(Self.headTailPreview(cleaned))")
                }
                if truncated {
                    opts.maxTokens = min(3072, opts.maxTokens + 768)
                    opts.maxContextTokens = max(opts.maxContextTokens, opts.maxTokens + 2560)
                    prompt = "Your previous Shot JSON was truncated. Return a compact Shot v1 JSON object (3–6 lines of sculta_code):\n\(baseRevisePrompt)"
                } else if unusable != nil {
                    prompt = baseRevisePrompt
                } else {
                    prompt = "Revise ONLY this single Shot v1 JSON — previous response failed to decode (\(decodeReason)). Fix it:\n\(cleaned)"
                }
                continue
            }
            // Never allow the LLM to mutate shot_id (prevents duplicate IDs across multi-chunk shotlists).
            revised.shotID = targetShot.shotID
            // Line breaks spelled out as "\n" text inside scene code are read as line breaks.
            if let code = revised.blockout.scultaCode {
                revised.blockout.scultaCode = ShotlistRepair.unescapedSceneCode(code)
            }

            var updated = shotlist
            updated.shots[idx] = revised
            var errs = activeValidator.validate(updated)
            // If sculta itself cannot be run, the 3D code is left unchecked instead of failing the revision.
            if let sculta, let code = revised.blockout.scultaCode, !code.isEmpty,
               let res = try? sculta.eval(code: code, strict: true, critique: true) {
                if !res.isSuccess {
                    errs.append(.init(shotID: revised.shotID, field: "blockout.sculta_code", message: "sculta strict eval failed (exit \(res.exitCode)): \(res.errorSummary)"))
                }
            }
            if errs.isEmpty {
                onEvent?(.issue(
                    app: .shakespeare,
                    severity: .fixed,
                    category: "revise",
                    title: "Revised \(targetShot.shotID) cleanly",
                    detail: "Resolved \(feedback.reason.rawValue) and passed schema + 3D validation.",
                    shotID: targetShot.shotID
                ))
                return updated
            }
            lastErrors = errs
            for err in errs.prefix(6) {
                onEvent?(.issue(
                    app: .shakespeare,
                    severity: .error,
                    category: err.field == "blockout.sculta_code" ? "sculta" : "schema",
                    title: "[\(err.field)] revision check failed",
                    detail: err.message,
                    shotID: err.shotID ?? targetShot.shotID
                ))
            }
            if attempt < maxRepairPasses {
                let errText = errs.map { "- [\($0.shotID ?? "root").\($0.field)] \($0.message)" }.joined(separator: "\n")
                prompt = "Revise ONLY this single Shot v1 JSON — repair these errors and keep shot_id \"\(targetShot.shotID)\":\n\(errText)\n\nJSON:\n\(cleaned)"
            }
        }
        throw ScriptAgentError.validationFailed(lastErrors)
    }

    /// Revises multiple shots sequentially inside one worker session (loads local MLX weights once).
    public func reviseShots(
        shotlist: Shotlist,
        feedbacks: [RenderFeedback],
        grammar: String? = nil,
        directorLoRA: String? = nil,
        voiceSpeed: Double = 1.0,
        videoAudioMuted: Bool = true,
        runtime: RuntimeSettings = RuntimeSettings(),
        log: (@Sendable (String) -> Void)? = nil,
        onEvent: (@Sendable (StudioLiveEvent) -> Void)? = nil
    ) async throws -> (shotlist: Shotlist, revisedIDs: [String], failedIDs: [String]) {
        var current = shotlist
        var revisedIDs: [String] = []
        var failedIDs: [String] = []
        var seen = Set<String>()
        for (i, fb) in feedbacks.enumerated() {
            guard seen.insert(fb.shotID).inserted else { continue }
            guard current.shots.contains(where: { $0.shotID == fb.shotID }) else { continue }
            log?("[revise-all] Fixing \(fb.shotID) (\(fb.reason.rawValue))...")
            onEvent?(.stage(
                app: .shakespeare,
                stage: "revise",
                title: "Auto-Fixing Shot \(i + 1)/\(feedbacks.count): \(fb.shotID)",
                detail: "\(fb.reason.rawValue): \(fb.details)",
                shotID: fb.shotID,
                progress: Double(i) / Double(max(1, feedbacks.count))
            ))
            do {
                current = try await reviseShot(
                    shotlist: current,
                    feedback: fb,
                    grammar: grammar,
                    directorLoRA: directorLoRA,
                    voiceSpeed: voiceSpeed,
                    videoAudioMuted: videoAudioMuted,
                    runtime: runtime,
                    onEvent: onEvent
                )
                revisedIDs.append(fb.shotID)
            } catch {
                log?("[revise-all] WARN: could not revise \(fb.shotID): \(error.localizedDescription)")
                onEvent?(.issue(
                    app: .shakespeare,
                    severity: .error,
                    category: "revise",
                    title: "Could not auto-fix \(fb.shotID)",
                    detail: error.localizedDescription,
                    shotID: fb.shotID
                ))
                failedIDs.append(fb.shotID)
            }
        }
        onEvent?(.stage(
            app: .shakespeare,
            stage: "done",
            title: "Revised \(revisedIDs.count) Shot\(revisedIDs.count == 1 ? "" : "s")",
            detail: failedIDs.isEmpty ? "All flagged shots updated cleanly." : "\(failedIDs.count) shot(s) still need manual review.",
            progress: 1.0
        ))
        return (current, revisedIDs, failedIDs)
    }

    /// Removes chain-of-thought blocks emitted by reasoning models (Qwen `<think>...</think>`,
    /// Gemma 4 `<|channel>...<channel|>`, `<|thought|>...<|thought|>`, `<thought>...</thought>`).
    static let thinkingBlockPatterns: [String] = [
        "<think>[\\s\\S]*?</think>",
        "<\\|channel>[\\s\\S]*?<channel\\|>",
        "<\\|thought\\|>[\\s\\S]*?<\\|thought\\|>",
        "<thought>[\\s\\S]*?</thought>"
    ]

    public static func stripThinkingBlocks(_ text: String) -> String {
        var cleaned = text
        for pattern in thinkingBlockPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                cleaned = regex.stringByReplacingMatches(
                    in: cleaned,
                    range: NSRange(cleaned.startIndex..., in: cleaned),
                    withTemplate: ""
                )
            }
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }

    public static func stripCodeFences(_ text: String) -> String {
        var s = stripThinkingBlocks(text)
        if s.hasPrefix("```") {
            if let nl = s.firstIndex(of: "\n") {
                s = String(s[s.index(after: nl)...])
            }
            if s.hasSuffix("```") {
                s = String(s.dropLast(3))
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extracts the outermost balanced `{ ... }` JSON object from model output, ignoring any leading
    /// preamble or trailing text after the matching closing brace while respecting JSON string escapes.
    public static func extractJSONObject(from text: String) -> String {
        let s = stripCodeFences(text)
        guard let start = s.firstIndex(of: "{") else {
            return s
        }
        var depth = 0
        var inString = false
        var escaped = false
        var idx = start
        while idx < s.endIndex {
            let ch = s[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(s[start...idx])
                    }
                }
            }
            idx = s.index(after: idx)
        }
        // Unclosed object (truncated output): return from `{` onward so truncation detection flags it.
        return String(s[start...])
    }

    /// Returns true if a JSON string appears cut off before closing its top-level `{ ... }` object.
    public static func isLikelyTruncatedJSON(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") else { return false }
        var depth = 0
        var inString = false
        var escaped = false
        for ch in trimmed {
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return false
                    }
                }
            }
        }
        return depth > 0 || inString
    }

    /// Formats a Swift `DecodingError` (or truncation) into a concise human- and LLM-readable diagnosis.
    public static func describeJSONDecodeError(_ error: Error, raw: String, maxTokens: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "Model returned an empty response."
        }
        if isLikelyTruncatedJSON(trimmed) {
            let tail = String(trimmed.suffix(90)).replacingOccurrences(of: "\n", with: " ")
            return "Truncated mid-JSON (\(trimmed.count) chars, hit max_tokens=\(maxTokens)); ended with: ...\(tail)"
        }
        if let decErr = error as? DecodingError {
            func pathStr(_ path: [CodingKey]) -> String {
                let joined = path.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
                return joined.isEmpty ? "root" : joined
            }
            switch decErr {
            case .keyNotFound(let key, let ctx):
                return "Missing key '\(key.stringValue)' at \(pathStr(ctx.codingPath)) (\(trimmed.count) chars)"
            case .typeMismatch(let type, let ctx):
                return "Type mismatch for \(type) at \(pathStr(ctx.codingPath)): \(ctx.debugDescription)"
            case .valueNotFound(let type, let ctx):
                return "Null/missing \(type) at \(pathStr(ctx.codingPath)): \(ctx.debugDescription)"
            case .dataCorrupted(let ctx):
                let detail = ctx.underlyingError?.localizedDescription ?? ctx.debugDescription
                return "Invalid JSON at \(pathStr(ctx.codingPath)): \(detail) (\(trimmed.count) chars)"
            @unknown default:
                return decErr.localizedDescription
            }
        }
        return "\(error.localizedDescription) (\(trimmed.count) chars)"
    }

    private static func headTailPreview(_ text: String) -> String {
        if text.count <= 360 { return text }
        return "\(text.prefix(180)) ... [\(text.count) chars total] ... \(text.suffix(180))"
    }
}
