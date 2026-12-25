import Foundation

public enum SlopCategory: String, Codable, Equatable, Sendable {
    case cliche
    case structure
    case burstiness
    case passiveVoice = "passive_voice"
    case rhetoricalQuestion = "rhetorical_question"
    case pacing
    case hedge
    case repetition
    case ttsFormat = "tts_format"
}

public struct SlopIssue: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var category: SlopCategory
    public var severity: Int // 1 = info, 2 = warn, 3 = high
    public var match: String
    public var message: String

    public init(id: String = UUID().uuidString, category: SlopCategory, severity: Int, match: String, message: String) {
        self.id = id
        self.category = category
        self.severity = severity
        self.match = match
        self.message = message
    }
}

public struct SlopReport: Codable, Equatable, Sendable {
    public var score: Int // 0 = clean, higher = sloppier
    public var wordCount: Int
    public var sentenceCount: Int
    public var sentenceLengthStdDev: Double
    public var estimatedWPM: Double?
    public var issues: [SlopIssue]

    /// Clean threshold scales gently with long-form scripts (<= 3 for short scripts under ~360 words).
    public var isClean: Bool { score <= max(3, wordCount / 120) }
}

public struct SlopLinter: Sendable {
    public var bannedPhrases: [String]
    public var targetWPMRange: ClosedRange<Double>

    public static let defaultBannedPhrases: [String] = [
        "delve", "tapestry", "testament", "in a world where", "moreover",
        "furthermore", "quietly", "seamlessly", "game-changer", "game changer",
        "realm of", "intricate", "symphony", "unleash", "elevate", "underscore",
        "underscores", "crucial", "pivotal", "ever-evolving", "at the end of the day",
        "beacon of", "bustling", "meticulous", "embark on a journey", "in conclusion",
        "needless to say", "it is worth noting", "dive deep", "let's dive", "unlock the"
    ]

    public static let hedgeWords: [String] = [
        "arguably", "perhaps", "seemingly", "somewhat", "virtually", "essentially"
    ]

    /// Patterns that break voice synthesis (ElevenLabs reads brackets/tags/markdown aloud or glitches).
    public static let ttsHazardPatterns: [(pattern: String, label: String)] = [
        ("(\\*\\*|__|`|(^|\\n)#{1,6}\\s)", "markdown formatting"),
        ("\\[(?:sfx|pause|beat|cut|music|sound|fade|vo|narrator)[^\\]]*\\]", "bracketed stage/SFX cue"),
        ("\\((?:pause|beat|laughs|sighs|sfx|music|whispers)[^\\)]*\\)", "parenthetical direction"),
        ("(?m)^\\s*(?:NARRATOR|VOICEOVER|VO|HOST|SFX)\\s*:", "speaker/SFX prefix")
    ]

    public init(
        bannedPhrases: [String] = SlopLinter.defaultBannedPhrases,
        targetWPMRange: ClosedRange<Double> = 120.0...170.0
    ) {
        self.bannedPhrases = bannedPhrases
        self.targetWPMRange = targetWPMRange
    }

    /// Loads additional model-specific phrases from an auto-antislop JSON array or newline-delimited file.
    public static func load(profileURL: URL) -> SlopLinter {
        guard let data = try? Data(contentsOf: profileURL) else { return SlopLinter() }
        if let list = try? JSONDecoder().decode([String].self, from: data) {
            return SlopLinter(bannedPhrases: Array(Set(defaultBannedPhrases + list.map { $0.lowercased() })))
        }
        if let text = String(data: data, encoding: .utf8) {
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
            return SlopLinter(bannedPhrases: Array(Set(defaultBannedPhrases + lines)))
        }
        return SlopLinter()
    }

    /// Returns TTS-breaking tokens found in spoken narration text (markdown, stage cues, speaker prefixes).
    public static func findTTSHazards(in text: String) -> [(label: String, match: String)] {
        var found: [(String, String)] = []
        let nsRange = NSRange(text.startIndex..., in: text)
        for item in ttsHazardPatterns {
            if let regex = try? NSRegularExpression(pattern: item.pattern, options: [.caseInsensitive]) {
                for m in regex.matches(in: text, range: nsRange) {
                    if let r = Range(m.range, in: text) {
                        found.append((item.label, String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)))
                    }
                }
            }
        }
        return found
    }

    public func analyze(_ text: String, durationSec: Double? = nil, voiceSpeed: Double = 1.0) -> SlopReport {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SlopReport(score: 0, wordCount: 0, sentenceCount: 0, sentenceLengthStdDev: 0, estimatedWPM: nil, issues: [])
        }

        let lower = trimmed.lowercased()
        var issues: [SlopIssue] = []

        // 1. Cliché words / phrases (word-boundary regex).
        for phrase in bannedPhrases.sorted() {
            let escaped = NSRegularExpression.escapedPattern(for: phrase)
            if let regex = try? NSRegularExpression(pattern: "\\b\(escaped)\\b", options: [.caseInsensitive]) {
                let matches = regex.matches(in: lower, range: NSRange(lower.startIndex..., in: lower))
                for _ in matches {
                    issues.append(SlopIssue(
                        category: .cliche,
                        severity: 3,
                        match: phrase,
                        message: "Overused LLM phrase '\(phrase)'. Replace with a concrete detail."
                    ))
                }
            }
        }

        // 2. Structural tell: "not just X, but Y" / "isn't just X — it's Y".
        if let regex = try? NSRegularExpression(pattern: "\\b(?:not|isn't|is not|aren't|doesn't|didn't)\\s+just\\b[^.!?\\n]{1,80}\\b(?:but|it's|it is)\\b", options: [.caseInsensitive]) {
            let matches = regex.matches(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed))
            for m in matches {
                if let range = Range(m.range, in: trimmed) {
                    issues.append(SlopIssue(
                        category: .structure,
                        severity: 2,
                        match: String(trimmed[range]),
                        message: "Avoid the 'not just X, but Y' contrast trope."
                    ))
                }
            }
        }

        // 3. Hedge words.
        var hedgeCount = 0
        for hedge in Self.hedgeWords {
            if let regex = try? NSRegularExpression(pattern: "\\b\(hedge)\\b", options: [.caseInsensitive]) {
                let count = regex.numberOfMatches(in: lower, range: NSRange(lower.startIndex..., in: lower))
                hedgeCount += count
            }
        }
        let wordCount = trimmed.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        let hedgeLimit = max(2, wordCount / 150)
        if hedgeCount >= hedgeLimit {
            issues.append(SlopIssue(
                category: .hedge,
                severity: 1,
                match: "\(hedgeCount) hedges",
                message: "Too many hedge words (\(hedgeCount), limit \(hedgeLimit) for \(wordCount) words). State physical facts directly."
            ))
        }

        // 3b. Repeated 4-gram detection (catches LLM looping on long scripts).
        let normWords = lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        if normWords.count >= 12 {
            var counts: [String: Int] = [:]
            for i in 0...(normWords.count - 4) {
                let gram = normWords[i..<(i + 4)].joined(separator: " ")
                counts[gram, default: 0] += 1
            }
            for (gram, c) in counts.sorted(by: { $0.key < $1.key }) where c >= 3 {
                issues.append(SlopIssue(
                    category: .repetition,
                    severity: 2,
                    match: gram,
                    message: "Phrase '\(gram)' repeats \(c) times. Vary phrasing."
                ))
            }
        }

        // 3c. Voice-agent TTS compliance (no markdown, stage cues, or speaker labels).
        for hazard in Self.findTTSHazards(in: trimmed) {
            issues.append(SlopIssue(
                category: .ttsFormat,
                severity: 2,
                match: hazard.match,
                message: "Remove \(hazard.label) ('\(hazard.match)') so the voice agent reads clean spoken words only."
            ))
        }

        // 4. Sentences, word counts, and burstiness.
        let rawSentences = trimmed.components(separatedBy: CharacterSet(charactersIn: ".!?"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let sentenceLengths = rawSentences.map { Double($0.split(whereSeparator: \.isWhitespace).count) }
        let stdDev = Self.standardDeviation(sentenceLengths)

        if sentenceLengths.count >= 4 && stdDev < 2.2 {
            issues.append(SlopIssue(
                category: .burstiness,
                severity: 2,
                match: String(format: "std=%.1f", stdDev),
                message: "Uniform sentence cadence (std dev \(String(format: "%.1f", stdDev)) words). Mix short punchy lines with longer ones."
            ))
        }

        // 5. Rhetorical question overuse.
        let questionCount = trimmed.filter { $0 == "?" }.count
        if questionCount >= 2 && Double(questionCount) / Double(max(1, rawSentences.count)) > 0.35 {
            issues.append(SlopIssue(
                category: .rhetoricalQuestion,
                severity: 2,
                match: "\(questionCount) questions",
                message: "Heavy rhetorical-question density (\(questionCount) of \(rawSentences.count) sentences)."
            ))
        }

        // 6. Simple passive-voice heuristic.
        if let passiveRegex = try? NSRegularExpression(pattern: "\\b(?:is|are|was|were|been|being)\\s+[a-z]+(?:ed|en)\\b", options: [.caseInsensitive]) {
            let passiveCount = passiveRegex.numberOfMatches(in: lower, range: NSRange(lower.startIndex..., in: lower))
            if rawSentences.count >= 3 && Double(passiveCount) / Double(rawSentences.count) > 0.45 {
                issues.append(SlopIssue(
                    category: .passiveVoice,
                    severity: 1,
                    match: "\(passiveCount) passive",
                    message: "High passive-voice ratio (\(passiveCount)/\(rawSentences.count)). Prefer active verbs."
                ))
            }
        }

        // 7. Spoken pacing (WPM vs duration, scaled by voice agent speaking speed).
        let clampedSpeed = min(1.2, max(0.7, voiceSpeed))
        let minWPM = targetWPMRange.lowerBound * clampedSpeed
        let maxWPM = targetWPMRange.upperBound * clampedSpeed
        var wpm: Double?
        if let durationSec, durationSec > 0.5, wordCount > 0 {
            let computed = Double(wordCount) / (durationSec / 60.0)
            wpm = (computed * 10).rounded() / 10
            if computed > maxWPM {
                issues.append(SlopIssue(
                    category: .pacing,
                    severity: 2,
                    match: "\(Int(computed)) WPM",
                    message: "Too fast for narration (\(Int(computed)) WPM vs max \(Int(maxWPM)) WPM at \(String(format: "%.2f", clampedSpeed))× speed). Trim words or increase duration."
                ))
            } else if computed < minWPM && wordCount >= 4 {
                issues.append(SlopIssue(
                    category: .pacing,
                    severity: 1,
                    match: "\(Int(computed)) WPM",
                    message: "Slow narration pacing (\(Int(computed)) WPM vs min \(Int(minWPM)) WPM at \(String(format: "%.2f", clampedSpeed))× speed)."
                ))
            }
        }

        let score = issues.reduce(0) { $0 + $1.severity }
        return SlopReport(
            score: score,
            wordCount: wordCount,
            sentenceCount: rawSentences.count,
            sentenceLengthStdDev: (stdDev * 100).rounded() / 100,
            estimatedWPM: wpm,
            issues: issues
        )
    }

    private static func standardDeviation(_ values: [Double]) -> Double {
        guard values.count > 1 else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + pow($1 - mean, 2) } / Double(values.count)
        return sqrt(variance)
    }
}
