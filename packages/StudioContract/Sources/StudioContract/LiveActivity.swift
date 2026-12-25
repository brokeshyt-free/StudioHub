import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let studioLiveWriteLock = NSLock()

/// App/worker source emitting a live studio telemetry event.
public enum StudioLiveApp: String, Codable, Equatable, Sendable {
    case shakespeare
    case render
    case video
    case hub

    public var displayName: String {
        switch self {
        case .shakespeare: return "Shakespeare"
        case .render: return "Render"
        case .video: return "Video"
        case .hub: return "Studio Hub"
        }
    }
}

/// Live text stream channel shown while Shakespeare writes or revises.
public enum StudioLiveTextChannel: String, Codable, Equatable, Sendable, CaseIterable {
    case beats
    case script
    case shotlist
    case revision

    public var displayName: String {
        switch self {
        case .beats: return "Beats"
        case .script: return "Script"
        case .shotlist: return "Shotlist"
        case .revision: return "Revision"
        }
    }
}

/// Severity for a live caught bug, QA finding, warning, or fix confirmation.
public enum StudioLiveIssueSeverity: String, Codable, Equatable, Sendable {
    case info
    case warning
    case error
    case fixed
}

/// Event kind carried over the single-line `@@STUDIO_LIVE@@` wire protocol.
public enum StudioLiveEventKind: String, Codable, Equatable, Sendable {
    case stage
    case textReset = "text_reset"
    case textDelta = "text_delta"
    case textSnapshot = "text_snapshot"
    case issue
    case shotUpdate = "shot_update"
}

/// Preview artifact type emitted live as Render / Video finishes each stage.
public enum StudioLivePreviewKind: String, Codable, Equatable, Sendable {
    case sculta
    case depth
    case lineart
    case keyframe
    case keyframeLast = "keyframe_last"
    case clip
    case reviewMid = "review_mid"
    case finalVideo = "final_video"

    public var displayName: String {
        switch self {
        case .sculta: return "Sculta 3D"
        case .depth: return "Depth"
        case .lineart: return "Lineart"
        case .keyframe: return "Keyframe"
        case .keyframeLast: return "End Frame"
        case .clip: return "Clip"
        case .reviewMid: return "Review Frame"
        case .finalVideo: return "Final Video"
        }
    }
}

/// Structured live event emitted by `shakespeare-worker` and `video-worker` when
/// `STUDIO_LIVE_EVENTS=1` is set in the environment.
public struct StudioLiveEvent: Codable, Equatable, Sendable {
    public static let wirePrefix = "@@STUDIO_LIVE@@"

    public var kind: StudioLiveEventKind
    public var app: StudioLiveApp
    public var stage: String?
    public var title: String?
    public var detail: String?
    public var progress: Double?
    public var channel: StudioLiveTextChannel?
    public var text: String?
    public var severity: StudioLiveIssueSeverity?
    public var category: String?
    public var shotID: String?
    public var suggestedFix: String?
    public var status: String?
    public var previewPath: String?
    public var previewKind: StudioLivePreviewKind?
    public var score: Int?
    public var timestamp: String?

    public init(
        kind: StudioLiveEventKind,
        app: StudioLiveApp,
        stage: String? = nil,
        title: String? = nil,
        detail: String? = nil,
        progress: Double? = nil,
        channel: StudioLiveTextChannel? = nil,
        text: String? = nil,
        severity: StudioLiveIssueSeverity? = nil,
        category: String? = nil,
        shotID: String? = nil,
        suggestedFix: String? = nil,
        status: String? = nil,
        previewPath: String? = nil,
        previewKind: StudioLivePreviewKind? = nil,
        score: Int? = nil,
        timestamp: String? = nil
    ) {
        self.kind = kind
        self.app = app
        self.stage = stage
        self.title = title
        self.detail = detail
        self.progress = progress
        self.channel = channel
        self.text = text
        self.severity = severity
        self.category = category
        self.shotID = shotID
        self.suggestedFix = suggestedFix
        self.status = status
        self.previewPath = previewPath
        self.previewKind = previewKind
        self.score = score
        self.timestamp = timestamp
    }

    public static func stage(
        app: StudioLiveApp,
        stage: String,
        title: String,
        detail: String? = nil,
        shotID: String? = nil,
        progress: Double? = nil
    ) -> StudioLiveEvent {
        StudioLiveEvent(
            kind: .stage,
            app: app,
            stage: stage,
            title: title,
            detail: detail,
            progress: progress,
            shotID: shotID
        )
    }

    public static func textReset(
        app: StudioLiveApp = .shakespeare,
        channel: StudioLiveTextChannel,
        title: String,
        detail: String? = nil
    ) -> StudioLiveEvent {
        StudioLiveEvent(
            kind: .textReset,
            app: app,
            title: title,
            detail: detail,
            channel: channel
        )
    }

    public static func textDelta(
        app: StudioLiveApp = .shakespeare,
        channel: StudioLiveTextChannel,
        text: String
    ) -> StudioLiveEvent {
        StudioLiveEvent(
            kind: .textDelta,
            app: app,
            channel: channel,
            text: text
        )
    }

    public static func textSnapshot(
        app: StudioLiveApp = .shakespeare,
        channel: StudioLiveTextChannel,
        text: String,
        title: String? = nil
    ) -> StudioLiveEvent {
        StudioLiveEvent(
            kind: .textSnapshot,
            app: app,
            title: title,
            channel: channel,
            text: text
        )
    }

    public static func issue(
        app: StudioLiveApp,
        severity: StudioLiveIssueSeverity,
        category: String,
        title: String,
        detail: String,
        shotID: String? = nil,
        suggestedFix: String? = nil
    ) -> StudioLiveEvent {
        StudioLiveEvent(
            kind: .issue,
            app: app,
            title: title,
            detail: detail,
            severity: severity,
            category: category,
            shotID: shotID,
            suggestedFix: suggestedFix
        )
    }

    public static func shotUpdate(
        app: StudioLiveApp = .render,
        shotID: String,
        stage: String,
        status: String,
        detail: String? = nil,
        previewPath: String? = nil,
        previewKind: StudioLivePreviewKind? = nil,
        score: Int? = nil
    ) -> StudioLiveEvent {
        StudioLiveEvent(
            kind: .shotUpdate,
            app: app,
            stage: stage,
            detail: detail,
            shotID: shotID,
            status: status,
            previewPath: previewPath,
            previewKind: previewKind,
            score: score
        )
    }

    /// Encodes as a single wire line prefixed with `@@STUDIO_LIVE@@`.
    public func encodeWireLine() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return Self.wirePrefix + json
    }

    /// Parses a single wire line if it carries the `@@STUDIO_LIVE@@` prefix.
    public static func parse(line: String) -> StudioLiveEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(wirePrefix) else { return nil }
        let jsonStr = String(trimmed.dropFirst(wirePrefix.count))
        guard let data = jsonStr.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(StudioLiveEvent.self, from: data)
    }

    /// Emits this event to stdout when `STUDIO_LIVE_EVENTS=1` is enabled in the process environment.
    public static func emitIfEnabled(_ event: StudioLiveEvent) {
        guard ProcessInfo.processInfo.environment["STUDIO_LIVE_EVENTS"] == "1" else {
            return
        }
        var stamped = event
        if stamped.timestamp == nil {
            stamped.timestamp = Self.shortTimeString()
        }
        guard let wire = stamped.encodeWireLine(),
              let data = (wire + "\n").data(using: .utf8) else {
            return
        }
        studioLiveWriteLock.lock()
        defer { studioLiveWriteLock.unlock() }
        #if canImport(Darwin) || canImport(Glibc)
        fflush(stdout)
        #endif
        FileHandle.standardOutput.write(data)
    }

    private static func shortTimeString() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: Date())
    }
}

/// A live bug, QA finding, warning, or fix confirmation caught during script writing or rendering.
public struct StudioLiveIssue: Identifiable, Equatable, Sendable {
    public var id: String
    public var app: StudioLiveApp
    public var severity: StudioLiveIssueSeverity
    public var category: String
    public var shotID: String?
    public var title: String
    public var detail: String
    public var suggestedFix: String?
    public var timestamp: String

    public init(
        id: String = UUID().uuidString,
        app: StudioLiveApp,
        severity: StudioLiveIssueSeverity,
        category: String,
        shotID: String? = nil,
        title: String,
        detail: String,
        suggestedFix: String? = nil,
        timestamp: String = ""
    ) {
        self.id = id
        self.app = app
        self.severity = severity
        self.category = category
        self.shotID = shotID
        self.title = title
        self.detail = detail
        self.suggestedFix = suggestedFix
        self.timestamp = timestamp
    }
}

/// Per-shot live render/QA status tracked while `video-worker` runs.
public struct StudioLiveShotState: Identifiable, Equatable, Sendable {
    public var id: String { shotID }
    public var shotID: String
    public var stage: String
    public var status: String // "running", "ok", "cached", "failed", "skipped"
    public var detail: String?
    public var score: Int?
    public var previews: [StudioLivePreviewKind: String]
    public var latestPreviewKind: StudioLivePreviewKind?
    public var previewRevision: Int

    public init(
        shotID: String,
        stage: String = "",
        status: String = "running",
        detail: String? = nil,
        score: Int? = nil,
        previews: [StudioLivePreviewKind: String] = [:],
        latestPreviewKind: StudioLivePreviewKind? = nil,
        previewRevision: Int = 0
    ) {
        self.shotID = shotID
        self.stage = stage
        self.status = status
        self.detail = detail
        self.score = score
        self.previews = previews
        self.latestPreviewKind = latestPreviewKind
        self.previewRevision = previewRevision
    }

    public var bestThumbnailPath: String? {
        for kind in [StudioLivePreviewKind.keyframe, .reviewMid, .sculta, .depth, .lineart, .keyframeLast] {
            if let path = previews[kind], !path.isEmpty {
                return path
            }
        }
        return nil
    }
}

/// Accumulated live state rendered by Shakespeare.app, Render.app, and StudioHub.app.
public struct StudioLiveState: Equatable, Sendable {
    public var isActive: Bool = false
    public var activeApp: StudioLiveApp? = nil
    public var currentStage: String = ""
    public var stageTitle: String = ""
    public var stageDetail: String = ""
    public var activeShotID: String? = nil
    public var progress: Double? = nil

    public var activeChannel: StudioLiveTextChannel = .script
    public var channelLabel: String = ""
    public var isStreamingText: Bool = false
    public var beatsText: String = ""
    public var scriptText: String = ""
    public var shotlistDraftText: String = ""
    public var revisionDraftText: String = ""

    public var issues: [StudioLiveIssue] = []
    public var shots: [String: StudioLiveShotState] = [:]
    public var shotOrder: [String] = []
    public var globalPreviewRevision: Int = 0
    public var latestPreviewPath: String? = nil
    public var latestPreviewLabel: String? = nil
    public var latestPreviewShotID: String? = nil

    public static let maxStoredIssues = 200
    public static let maxChannelChars = 64_000

    public init() {}

    public var hasContent: Bool {
        isActive
            || !stageTitle.isEmpty
            || !scriptText.isEmpty
            || !beatsText.isEmpty
            || !shotlistDraftText.isEmpty
            || !revisionDraftText.isEmpty
            || !issues.isEmpty
            || !shotOrder.isEmpty
    }

    public var orderedShots: [StudioLiveShotState] {
        shotOrder.compactMap { shots[$0] }
    }

    public var caughtBugCount: Int {
        issues.filter { $0.severity == .warning || $0.severity == .error }.count
    }

    public var fixedBugCount: Int {
        issues.filter { $0.severity == .fixed }.count
    }

    public func text(for channel: StudioLiveTextChannel) -> String {
        switch channel {
        case .beats: return beatsText
        case .script: return scriptText
        case .shotlist: return shotlistDraftText
        case .revision: return revisionDraftText
        }
    }

    public var activeText: String {
        text(for: activeChannel)
    }

    public mutating func resetForNewRun(app: StudioLiveApp? = nil) {
        self = StudioLiveState()
        self.isActive = true
        self.activeApp = app
    }

    public mutating func markFinished(succeeded: Bool) {
        isActive = false
        isStreamingText = false
        if succeeded && progress != nil {
            progress = 1.0
        }
    }

    public mutating func apply(_ event: StudioLiveEvent) {
        activeApp = event.app
        switch event.kind {
        case .stage:
            isActive = (event.stage != "done" && event.stage != "error")
            currentStage = event.stage ?? currentStage
            if let title = event.title { stageTitle = title }
            stageDetail = event.detail ?? ""
            if let sid = event.shotID { activeShotID = sid }
            if let prog = event.progress { progress = max(0.0, min(1.0, prog)) }
            if event.stage == "done" || event.stage == "error" {
                isStreamingText = false
            }

        case .textReset:
            let ch = event.channel ?? .script
            activeChannel = ch
            channelLabel = event.title ?? ch.displayName
            if let detail = event.detail, !detail.isEmpty {
                stageDetail = detail
            }
            isStreamingText = true
            setText("", for: ch)

        case .textDelta:
            let ch = event.channel ?? activeChannel
            activeChannel = ch
            isStreamingText = true
            if let delta = event.text, !delta.isEmpty {
                appendText(delta, to: ch)
            }

        case .textSnapshot:
            let ch = event.channel ?? activeChannel
            activeChannel = ch
            if let title = event.title { channelLabel = title }
            isStreamingText = false
            setText(event.text ?? "", for: ch)

        case .issue:
            let item = StudioLiveIssue(
                app: event.app,
                severity: event.severity ?? .warning,
                category: event.category ?? "check",
                shotID: event.shotID,
                title: event.title ?? "Issue detected",
                detail: event.detail ?? "",
                suggestedFix: event.suggestedFix,
                timestamp: event.timestamp ?? ""
            )
            issues.append(item)
            if issues.count > Self.maxStoredIssues {
                issues.removeFirst(issues.count - Self.maxStoredIssues)
            }

        case .shotUpdate:
            guard let sid = event.shotID, !sid.isEmpty else { return }
            if shots[sid] == nil {
                shotOrder.append(sid)
                shots[sid] = StudioLiveShotState(shotID: sid)
            }
            var st = shots[sid]!
            if let stage = event.stage, !stage.isEmpty { st.stage = stage }
            if let status = event.status, !status.isEmpty { st.status = status }
            if let detail = event.detail { st.detail = detail }
            if let score = event.score { st.score = score }
            if let path = event.previewPath, !path.isEmpty {
                let pKind = event.previewKind ?? .keyframe
                st.previews[pKind] = path
                st.latestPreviewKind = pKind
                st.previewRevision += 1
                globalPreviewRevision += 1
                if pKind != .clip && pKind != .finalVideo {
                    latestPreviewPath = path
                    latestPreviewLabel = "\(sid) · \(pKind.displayName)"
                    latestPreviewShotID = sid
                }
            }
            shots[sid] = st
            if event.status == "running" {
                activeShotID = sid
            }
        }
    }

    private mutating func setText(_ value: String, for channel: StudioLiveTextChannel) {
        let bounded = value.count > Self.maxChannelChars ? String(value.suffix(Self.maxChannelChars)) : value
        switch channel {
        case .beats: beatsText = bounded
        case .script: scriptText = bounded
        case .shotlist: shotlistDraftText = bounded
        case .revision: revisionDraftText = bounded
        }
    }

    private mutating func appendText(_ delta: String, to channel: StudioLiveTextChannel) {
        let next = text(for: channel) + delta
        setText(next, for: channel)
    }
}

/// Incremental line-buffered parser that strips `@@STUDIO_LIVE@@` JSON events from worker
/// stdout/stderr chunks while preserving all normal human-readable log lines verbatim.
public struct StudioLiveStreamParser: Sendable {
    private var buffer: String = ""

    public init() {}

    public mutating func ingest(_ chunk: String) -> (logText: String, events: [StudioLiveEvent]) {
        guard !chunk.isEmpty else { return ("", []) }
        buffer += chunk
        var logOut = ""
        var events: [StudioLiveEvent] = []

        while let nl = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<nl])
            buffer.removeSubrange(...nl)
            let extracted = Self.extractLine(line, appendNewline: true)
            if !extracted.log.isEmpty {
                logOut += extracted.log
            }
            if let ev = extracted.event {
                events.append(ev)
            }
        }
        return (logOut, events)
    }

    public mutating func flush() -> (logText: String, events: [StudioLiveEvent]) {
        guard !buffer.isEmpty else { return ("", []) }
        let rem = buffer
        buffer = ""
        let extracted = Self.extractLine(rem, appendNewline: false)
        if let ev = extracted.event {
            return (extracted.log, [ev])
        }
        return (extracted.log, [])
    }

    private static func extractLine(_ line: String, appendNewline: Bool) -> (log: String, event: StudioLiveEvent?) {
        if let range = line.range(of: StudioLiveEvent.wirePrefix) {
            let candidate = String(line[range.lowerBound...])
            if let ev = StudioLiveEvent.parse(line: candidate) {
                let before = String(line[..<range.lowerBound])
                let cleanBefore = before.trimmingCharacters(in: .whitespacesAndNewlines)
                let log = cleanBefore.isEmpty ? "" : (appendNewline ? before + "\n" : before)
                return (log, ev)
            }
        }
        return (appendNewline ? line + "\n" : line, nil)
    }
}
