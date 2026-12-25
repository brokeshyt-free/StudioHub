import Foundation
import StudioContract

/// Safety net for the writing step. Nothing in here needs a model: it turns whatever the model
/// managed to write into a shot list that passes every check, or builds a plain one from scratch.
///
/// The model still writes the Sculta scene code. These helpers only step in for a part that stays
/// invalid after the model's tries, and every use is reported as a `WriterFallback`.
public enum ShotlistRepair {
    /// A simple scene that `sculta eval --scene --strict` accepts (checked against sculta 0.4.7).
    public static let defaultSceneCode: String = [
        "ground = box(14.0, 14.0, 0.2) | align_z0(0)",
        "block = box(2.4, 2.4, 2.0) | on(ground)",
        "pillar = cyl(0.5, 3.0, segs=32) | move(3.2, 1.5, 0) | on(ground)"
    ].joined(separator: "\n")

    /// Camera that frames `defaultSceneCode` from a three-quarter view.
    public static var defaultCamera: CameraSpec {
        CameraSpec(lensMM: 35, eyeM: [9.0, -9.0, 5.0], targetM: [0.6, 0.4, 1.0], up: [0, 0, 1], framing: "three_quarter")
    }

    public static let defaultMotionPrompt = "slow steady push-in on the scene"
    public static let defaultNegativePrompt = "text, watermark, blurry, distorted"
    public static let defaultSurfacePrompt = "simple studio scene, matte surfaces, soft daylight"
    /// Length used when a shot has no usable duration.
    public static let defaultShotDurationSec: Double = 4.0
    /// Target length of one shot in an app-built shot list.
    public static let plainShotTargetSec: Double = 5.0

    // MARK: - Scene code line breaks

    /// Sculta has no use for a backslash and rejects one ("unexpected character '\'"), so `\n`,
    /// `\r` or `\t` spelled out as text inside scene code can only be a line break or a tab that
    /// was escaped once too often in the JSON string. Returns the code with those turned back
    /// into real line breaks and spaces; code without a backslash comes back unchanged.
    public static func unescapedSceneCode(_ code: String) -> String {
        guard code.contains("\\") else { return code }
        var s = code
        let rules: [(pattern: String, replacement: String)] = [
            ("(?:\\\\+r)?\\\\+n|\\\\+r", "\n"),
            ("\\\\+t", " ")
        ]
        for rule in rules {
            if let regex = try? NSRegularExpression(pattern: rule.pattern, options: []) {
                s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: rule.replacement)
            }
        }
        return s
    }

    /// Applies `unescapedSceneCode` to every shot. Returns the ids of the shots it changed.
    public static func unescapeSceneCode(in list: inout Shotlist) -> [String] {
        var changed: [String] = []
        for i in list.shots.indices {
            guard let code = list.shots[i].blockout.scultaCode else { continue }
            let fixed = unescapedSceneCode(code)
            if fixed != code {
                list.shots[i].blockout.scultaCode = fixed
                changed.append(list.shots[i].shotID)
            }
        }
        return changed
    }

    // MARK: - Text

    public static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    /// Removes everything a voice would read aloud by mistake (markdown, stage cues, speaker
    /// labels) and returns the text as one line of plain spoken sentences.
    public static func cleanSpokenText(_ text: String) -> String {
        var s = text
        for item in SlopLinter.ttsHazardPatterns {
            if let regex = try? NSRegularExpression(pattern: item.pattern, options: [.caseInsensitive]) {
                s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
            }
        }
        // Leftover markdown markers and list bullets at the start of lines.
        if let bullets = try? NSRegularExpression(pattern: "(?m)^\\s*(?:[-*•]|\\d{1,2}[.)])\\s+", options: []) {
            s = bullets.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        s = s.replacingOccurrences(of: "*", with: "")
        s = s.replacingOccurrences(of: "`", with: "")
        s = s.replacingOccurrences(of: "#", with: "")
        s = closeUpPunctuation(collapseWhitespace(s))
        // A reply wrapped whole in quotes: keep what is inside.
        let quotePairs: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("'", "'")]
        for (open, close) in quotePairs where s.count >= 2 && s.first == open && s.last == close {
            let inner = String(s.dropFirst().dropLast())
            if !inner.contains(open) && !inner.contains(close) {
                s = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // If any hazard survived (overlapping patterns), drop the characters they are made of.
        if !SlopLinter.findTTSHazards(in: s).isEmpty {
            s = String(s.filter { !"[]()_".contains($0) })
            s = closeUpPunctuation(collapseWhitespace(s))
        }
        return s
    }

    static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// Removes the space a deleted marker or cue leaves in front of punctuation ("fast ." -> "fast.").
    static func closeUpPunctuation(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: " +([.,!?;:])", options: []) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1")
    }

    /// Splits text into sentences, keeping the closing punctuation on each.
    /// A full stop only ends a sentence when a space (or the end) follows, so "2.5 m" stays whole.
    public static func sentences(in text: String) -> [String] {
        var out: [String] = []
        var current = ""
        let chars = Array(text)
        for (i, ch) in chars.enumerated() {
            current.append(ch)
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            let endsHere: Bool
            if ch.isNewline {
                endsHere = true
            } else if ch == "." || ch == "!" || ch == "?" {
                endsHere = next == nil || next!.isWhitespace || next == "\"" || next == "”" || next == "'"
            } else {
                endsHere = false
            }
            if endsHere {
                let s = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if s.contains(where: { $0.isLetter || $0.isNumber }) {
                    out.append(s)
                    current = ""
                }
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if tail.contains(where: { $0.isLetter || $0.isNumber }) {
            out.append(tail)
        }
        return out
    }

    /// Shortens text to at most `maxWords` words, ending at a sentence end when one fits.
    public static func trimToWordBudget(_ text: String, maxWords: Int) -> String {
        let limit = max(1, maxWords)
        let flat = collapseWhitespace(text)
        guard wordCount(flat) > limit else { return flat }
        var kept: [String] = []
        var used = 0
        for sentence in sentences(in: flat) {
            let n = wordCount(sentence)
            if used + n > limit { break }
            kept.append(sentence)
            used += n
        }
        if !kept.isEmpty {
            return kept.joined(separator: " ")
        }
        // Not even the first sentence fits: cut it at the word limit and close it.
        let words = flat.split(separator: " ").prefix(limit).map(String.init)
        var cut = words.joined(separator: " ")
        while let last = cut.last, ",;:—–-(".contains(last) || last.isWhitespace {
            cut.removeLast()
        }
        if let last = cut.last, !".!?".contains(last) {
            cut.append(".")
        }
        return cut
    }

    /// Removes camera and lens wording, which belongs in `blockout.camera`, from a surface prompt.
    public static func cleanSurfacePrompt(_ text: String) -> String {
        var s = text
        for _ in 0..<3 {
            var changed = false
            for term in ShotlistValidator.forbiddenSurfaceCameraTerms {
                if s.range(of: term, options: [.caseInsensitive]) != nil {
                    s = s.replacingOccurrences(of: term, with: " ", options: [.caseInsensitive])
                    changed = true
                }
            }
            if !changed { break }
        }
        return tidyPromptPunctuation(s)
    }

    /// Removes sound and speech cues from a motion prompt when the video model's audio is off.
    public static func cleanMotionPrompt(_ text: String, videoAudioMuted: Bool) -> String {
        var s = text
        if videoAudioMuted {
            for _ in 0..<3 {
                var changed = false
                for cue in ShotlistValidator.forbiddenSilentVideoAudioTerms {
                    if s.range(of: cue, options: [.caseInsensitive]) != nil {
                        s = s.replacingOccurrences(of: cue, with: " ", options: [.caseInsensitive])
                        changed = true
                    }
                }
                if !changed { break }
            }
        }
        s = tidyPromptPunctuation(s)
        return s.contains(where: { $0.isLetter }) ? s : defaultMotionPrompt
    }

    static func tidyPromptPunctuation(_ text: String) -> String {
        var s = collapseWhitespace(text)
        for (bad, good) in [(" ,", ","), (",,", ","), (", ,", ","), (" .", "."), (" ;", ";")] {
            while s.contains(bad) {
                s = s.replacingOccurrences(of: bad, with: good)
            }
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: " ,;:-—"))
    }

    /// A surface prompt made from what the clip is about, used when the model gave none.
    /// (The style's surface template is applied later by the video worker.)
    public static func surfacePrompt(title: String, narration: String) -> String {
        let subject = collapseWhitespace(narration.isEmpty ? title : narration)
        let base = cleanSurfacePrompt(String(subject.prefix(200)))
        return base.contains(where: { $0.isLetter }) ? base : defaultSurfacePrompt
    }

    // MARK: - Plain shots built by the app

    /// One shot that passes every check: the given narration over the default scene.
    public static func plainShot(
        shotID: String,
        beatID: String,
        narration: String,
        durationSec: Double,
        fps: Int,
        title: String,
        voiceSpeed: Double,
        seed: Int
    ) -> Shot {
        let duration = clampDuration(durationSec)
        let spoken = trimToWordBudget(
            cleanSpokenText(narration),
            maxWords: ShotlistValidator.maxNarrationWords(durationSec: duration, voiceSpeed: voiceSpeed)
        )
        return Shot(
            shotID: shotID,
            beatID: beatID,
            narration: spoken,
            durationSec: duration,
            frameCount: Shotlist.snapFrameCount(durationSec: duration, fps: fps),
            motionMode: .stillParallax,
            blockout: Blockout(
                unit: "m",
                scultaCode: defaultSceneCode,
                assets: nil,
                camera: defaultCamera,
                keyLight: KeyLight(azimuthDeg: 135, elevationDeg: 35),
                renderPasses: [.depth, .lineart]
            ),
            controlnet: ControlNetSpec(
                surfacePrompt: surfacePrompt(title: title, narration: spoken),
                negativePrompt: defaultNegativePrompt,
                weights: ControlNetWeights(depth: 0.9, lineart: 0.75, denoise: 0.8),
                seed: seed
            ),
            motionPrompt: defaultMotionPrompt
        )
    }

    /// A complete shot list built from the narration alone: about one shot per five seconds,
    /// the narration shared out between them, each over the default scene with a slow zoom.
    public static func plainShotlist(
        projectID: String,
        title: String,
        stylePreset: String,
        narration: String,
        totalDurationSec: Double,
        fps: Int,
        voiceSpeed: Double,
        shotIDPrefix: String = "sc01_sh"
    ) -> Shotlist {
        let total = max(1.0, totalDurationSec.isFinite ? totalDurationSec : defaultShotDurationSec)
        let spoken = cleanSpokenText(narration)
        let sentenceList = sentences(in: spoken)
        let minShots = max(1, Int(ceil(total / 15.0)))
        let wanted = max(minShots, Int((total / plainShotTargetSec).rounded()))
        let shotCount = max(minShots, min(wanted, max(1, sentenceList.count)))
        let perShot = (total / Double(shotCount) * 10).rounded() / 10
        let parts = shareOut(sentences: sentenceList, fallbackText: spoken, into: shotCount)

        var shots: [Shot] = []
        for i in 0..<shotCount {
            shots.append(plainShot(
                shotID: String(format: "%@%02d", shotIDPrefix, i + 1),
                beatID: String(format: "b%02d", i + 1),
                narration: parts[i],
                durationSec: perShot,
                fps: fps,
                title: title,
                voiceSpeed: voiceSpeed,
                seed: 1001 + i
            ))
        }
        let preset = stylePreset.trimmingCharacters(in: .whitespacesAndNewlines)
        return Shotlist(
            projectID: projectID,
            title: title,
            stylePreset: preset.isEmpty ? nil : preset,
            fps: [16, 24, 30].contains(fps) ? fps : 24,
            resolution: Resolution(width: 704, height: 512),
            createdAt: Date(),
            shots: shots
        )
    }

    /// Shares sentences out over `count` shots in order, as evenly as their lengths allow.
    static func shareOut(sentences: [String], fallbackText: String, into count: Int) -> [String] {
        guard count > 0 else { return [] }
        var units = sentences
        if units.count < count {
            // Fewer sentences than shots: share out the words instead.
            units = fallbackText.split(separator: " ").map(String.init)
        }
        guard !units.isEmpty else { return Array(repeating: "", count: count) }
        var out: [String] = []
        let base = units.count / count
        let extra = units.count % count
        var index = 0
        for i in 0..<count {
            let take = base + (i < extra ? 1 : 0)
            out.append(units[index..<min(units.count, index + take)].joined(separator: " "))
            index += take
        }
        return out
    }

    static func clampDuration(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return defaultShotDurationSec }
        return min(15.0, max(1.0, value))
    }

    // MARK: - Clip length

    /// What `fitTotalDuration` did.
    public struct DurationFit: Equatable, Sendable {
        /// The shot lengths added up, before the fit (seconds).
        public var beforeSec: Double
        /// The shot lengths added up, after the fit (seconds).
        public var afterSec: Double
        /// True when at least one shot length was changed.
        public var changed: Bool

        public init(beforeSec: Double, afterSec: Double, changed: Bool) {
            self.beforeSec = beforeSec
            self.afterSec = afterSec
            self.changed = changed
        }
    }

    /// How far the shot lengths may add up away from the clip length that was asked for before
    /// the app re-times them: half a second, or 3% on a long clip.
    public static func durationTolerance(targetSec: Double) -> Double {
        max(0.5, targetSec * 0.03)
    }

    /// Makes the shot lengths add up to the clip length that was asked for. The model is told
    /// the total, but nothing held it to that (a 14-second request came back as 16 seconds).
    ///
    /// Every shot is stretched or shortened by the same factor. No shot goes below one second
    /// or half its own length, above fifteen seconds, below what its narration needs, or (for
    /// a video-model shot) above what the longest frame count covers, so a list that passed the
    /// checks still passes them. When those limits stop the fit short, `afterSec` says how far
    /// it got. Frame counts follow the new lengths. A list already within `durationTolerance`
    /// is left alone.
    public static func fitTotalDuration(
        _ shots: inout [Shot],
        targetSec: Double,
        fps: Int,
        voiceSpeed: Double
    ) -> DurationFit {
        let before = shots.reduce(0.0) { $0 + ($1.durationSec.isFinite ? $1.durationSec : 0) }
        let unchanged = DurationFit(beforeSec: before, afterSec: before, changed: false)
        guard !shots.isEmpty, targetSec.isFinite, targetSec > 0 else { return unchanged }
        guard !shots.contains(where: { !$0.durationSec.isFinite || $0.durationSec <= 0 }) else { return unchanged }
        guard abs(before - targetSec) > durationTolerance(targetSec: targetSec) else { return unchanged }

        let safeFPS = [16, 24, 30].contains(fps) ? fps : 24
        let speed = min(1.2, max(0.7, voiceSpeed))
        let longestFrames = Double(Shotlist.validFrameCounts.max() ?? 121)

        // Work in tenths of a second so the result adds up exactly.
        var lowest: [Int] = []
        var highest: [Int] = []
        for shot in shots {
            let words = wordCount(shot.narration)
            // `maxNarrationWords` allows 12 words at any length, then length × 3.8 × speed.
            let narrationNeeds = words > 12 ? Double(words) / (3.8 * speed) : 0
            // Halving a shot is the most the fit may do to it; one shot must not pay for all the others.
            var low = max(1.0, narrationNeeds, shot.durationSec * 0.5)
            var high = 15.0
            if shot.motionMode != .stillParallax {
                high = min(high, longestFrames / Double(safeFPS) + 3.5)
            }
            // A shot already outside these limits keeps its own length as the limit.
            low = min(low, shot.durationSec)
            high = max(high, shot.durationSec)
            var lowTenths = Int((low * 10).rounded(.up))
            var highTenths = Int((high * 10).rounded(.down))
            if lowTenths > highTenths {
                lowTenths = Int((shot.durationSec * 10).rounded())
                highTenths = lowTenths
            }
            lowest.append(lowTenths)
            highest.append(highTenths)
        }

        let wanted = Int((targetSec * 10).rounded())
        let goal = min(highest.reduce(0, +), max(lowest.reduce(0, +), wanted))

        // Share the goal out in proportion to the current lengths. A shot that would pass one of
        // its limits is pinned there and the rest share what is left.
        var value = shots.map { $0.durationSec * 10 }
        var pinned = [Bool](repeating: false, count: shots.count)
        for _ in shots.indices {
            var pinnedSum = 0.0
            var freeSum = 0.0
            for i in shots.indices {
                if pinned[i] { pinnedSum += value[i] } else { freeSum += value[i] }
            }
            guard freeSum > 0 else { break }
            let factor = (Double(goal) - pinnedSum) / freeSum
            var hitLimit = false
            for i in shots.indices where !pinned[i] {
                let scaled = value[i] * factor
                if scaled < Double(lowest[i]) {
                    value[i] = Double(lowest[i])
                    pinned[i] = true
                    hitLimit = true
                } else if scaled > Double(highest[i]) {
                    value[i] = Double(highest[i])
                    pinned[i] = true
                    hitLimit = true
                }
            }
            if !hitLimit {
                for i in shots.indices where !pinned[i] { value[i] *= factor }
                break
            }
        }

        // Round to tenths, then give what rounding left over to the longest shot that has room.
        var tenths = shots.indices.map { min(highest[$0], max(lowest[$0], Int(value[$0].rounded()))) }
        var leftover = goal - tenths.reduce(0, +)
        var rounds = 0
        while leftover != 0, rounds < 20_000 {
            rounds += 1
            let step = leftover > 0 ? 1 : -1
            let roomy = tenths.indices.filter { step > 0 ? tenths[$0] < highest[$0] : tenths[$0] > lowest[$0] }
            guard let pick = roomy.max(by: { tenths[$0] < tenths[$1] }) else { break }
            tenths[pick] += step
            leftover -= step
        }

        var changed = false
        for i in shots.indices {
            let newLength = Double(tenths[i]) / 10.0
            if abs(newLength - shots[i].durationSec) > 0.0001 {
                shots[i].durationSec = newLength
                shots[i].frameCount = Shotlist.snapFrameCount(durationSec: newLength, fps: safeFPS)
                changed = true
            }
        }
        let after = shots.reduce(0.0) { $0 + $1.durationSec }
        return DurationFit(beforeSec: before, afterSec: after, changed: changed)
    }

    /// A length in seconds for a log line: "14", "4.5".
    public static func secondsText(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }

    // MARK: - Correcting a shot the model wrote

    /// Puts every field of a shot the validator checks back inside its allowed range, keeping
    /// everything that was already valid. Returns the shot and a plain-words list of what changed.
    /// (Whether the Sculta code itself runs is checked separately with the real `sculta`.)
    public static func fixShot(
        _ shot: Shot,
        fps: Int,
        voiceSpeed: Double,
        videoAudioMuted: Bool,
        title: String
    ) -> (shot: Shot, changes: [String]) {
        var s = shot
        var changes: [String] = []
        let safeFPS = [16, 24, 30].contains(fps) ? fps : 24

        if s.shotID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            s.shotID = "shot"
            changes.append("shot id")
        }

        let duration = clampDuration(s.durationSec)
        if duration != s.durationSec {
            s.durationSec = duration
            changes.append("length")
        }

        if !Shotlist.validFrameCounts.contains(s.frameCount) {
            s.frameCount = Shotlist.snapFrameCount(durationSec: s.durationSec, fps: safeFPS)
            changes.append("frame count")
        }
        if s.motionMode != .stillParallax {
            // A video model cannot make a clip much longer than its frame count covers.
            let longest = Shotlist.validFrameCounts.max() ?? 121
            if s.durationSec > Double(s.frameCount) / Double(safeFPS) + 3.5 {
                if s.durationSec <= Double(longest) / Double(safeFPS) + 3.5 {
                    s.frameCount = longest
                    changes.append("frame count")
                } else {
                    s.motionMode = .stillParallax
                    changes.append("motion (too long for a video model, shown as a slow zoom)")
                }
            }
        }

        let spoken = cleanSpokenText(s.narration)
        if spoken != s.narration.trimmingCharacters(in: .whitespacesAndNewlines) {
            changes.append("narration formatting")
        }
        let budget = ShotlistValidator.maxNarrationWords(durationSec: s.durationSec, voiceSpeed: voiceSpeed)
        let fitted = trimToWordBudget(spoken, maxWords: budget)
        if fitted != spoken {
            changes.append("narration length")
        }
        s.narration = fitted

        let motion = cleanMotionPrompt(s.motionPrompt, videoAudioMuted: videoAudioMuted)
        if motion != s.motionPrompt.trimmingCharacters(in: .whitespacesAndNewlines) {
            changes.append("motion prompt")
        }
        s.motionPrompt = motion

        if s.blockout.unit != "m" {
            s.blockout.unit = "m"
            changes.append("scene unit")
        }
        if let assets = s.blockout.assets {
            let good = assets.filter { a in
                a.dimensionsM.count == 3
                    && !a.dimensionsM.contains(where: { !$0.isFinite || $0 <= 0 })
                    && a.positionM.count == 3
                    && a.rotationDeg.count == 3
            }
            if good.count != assets.count {
                s.blockout.assets = good.isEmpty ? nil : good
                changes.append("scene assets")
            }
        }
        let hasCode = !(s.blockout.scultaCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAssets = !(s.blockout.assets ?? []).isEmpty
        if !hasCode && !hasAssets {
            s.blockout.scultaCode = defaultSceneCode
            s.blockout.camera = defaultCamera
            changes.append("3D scene (none given, default scene used)")
        }

        var camera = s.blockout.camera
        if !camera.lensMM.isFinite {
            camera.lensMM = 35
            changes.append("camera lens")
        } else if camera.lensMM < 12 || camera.lensMM > 300 {
            camera.lensMM = min(300, max(12, camera.lensMM))
            changes.append("camera lens")
        }
        let vectorsOK = camera.eyeM.count == 3 && camera.targetM.count == 3
            && !camera.eyeM.contains(where: { !$0.isFinite })
            && !camera.targetM.contains(where: { !$0.isFinite })
        if !vectorsOK || camera.eyeM == camera.targetM {
            let lens = camera.lensMM
            camera = defaultCamera
            camera.lensMM = lens
            changes.append("camera position")
        }
        s.blockout.camera = camera

        if s.blockout.renderPasses.isEmpty {
            s.blockout.renderPasses = [.depth, .lineart]
            changes.append("render passes")
        }

        var surface = cleanSurfacePrompt(s.controlnet.surfacePrompt)
        if !surface.contains(where: { $0.isLetter }) {
            surface = surfacePrompt(title: title, narration: s.narration)
        }
        if surface != s.controlnet.surfacePrompt.trimmingCharacters(in: .whitespacesAndNewlines) {
            changes.append("surface prompt")
        }
        s.controlnet.surfacePrompt = surface

        let w = s.controlnet.weights
        let fixedWeights = ControlNetWeights(
            depth: w.depth.isFinite ? min(2, max(0, w.depth)) : 0.9,
            lineart: w.lineart.isFinite ? min(2, max(0, w.lineart)) : 0.75,
            denoise: w.denoise.isFinite ? min(1, max(0, w.denoise)) : 0.8
        )
        if fixedWeights != w {
            s.controlnet.weights = fixedWeights
            changes.append("control weights")
        }

        return (s, changes)
    }

    /// Sets the fields the app owns on the shot list itself and makes shot ids unique.
    /// Returns a plain-words list of what changed.
    public static func normalizeRoot(
        _ list: inout Shotlist,
        projectID: String,
        title: String,
        fps: Int
    ) -> [String] {
        var changes: [String] = []
        if list.schemaVersion != "1.0" {
            list.schemaVersion = "1.0"
            changes.append("schema version")
        }
        if list.projectID != projectID, !projectID.isEmpty {
            list.projectID = projectID
        }
        if list.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            list.title = title
        }
        if ![16, 24, 30].contains(list.fps) {
            list.fps = [16, 24, 30].contains(fps) ? fps : 24
            changes.append("frame rate")
        }
        let res = list.resolution
        if res.width <= 0 || res.height <= 0 || res.width % 16 != 0 || res.height % 16 != 0 {
            list.resolution = Resolution(width: 704, height: 512)
            changes.append("resolution")
        }
        var seen = Set<String>()
        for i in list.shots.indices {
            var id = list.shots[i].shotID.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.isEmpty { id = String(format: "shot_%02d", i + 1) }
            var candidate = id
            var n = 2
            while !seen.insert(candidate).inserted {
                candidate = "\(id)_\(n)"
                n += 1
            }
            if candidate != list.shots[i].shotID {
                list.shots[i].shotID = candidate
                changes.append("duplicate shot id")
            }
        }
        return changes
    }
}
