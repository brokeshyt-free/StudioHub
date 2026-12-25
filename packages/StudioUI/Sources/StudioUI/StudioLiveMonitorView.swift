#if os(macOS)
import AppKit
import StudioContract
import SwiftUI

/// Live activity status banner showing what app/stage is currently running, progress, and caught/fixed bug counts.
public struct StudioLiveStatusBanner: View {
    public let liveState: StudioLiveState
    public var compact: Bool

    @Environment(\.colorScheme) private var colorScheme

    public init(liveState: StudioLiveState, compact: Bool = false) {
        self.liveState = liveState
        self.compact = compact
    }

    public var body: some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)
        let errColor = StudioAdaptiveColors.error(for: colorScheme)
        let isError = liveState.currentStage == "error"
        let isDone = !liveState.isActive && liveState.currentStage == "done"

        VStack(alignment: .leading, spacing: compact ? 5 : 6) {
            HStack(spacing: 8) {
                if liveState.isActive {
                    ProgressView()
                        .controlSize(.mini)
                } else if isError {
                    Image(systemName: "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(errColor)
                } else if isDone {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(okColor)
                } else {
                    Image(systemName: "waveform.path.ecg")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }

                if let app = liveState.activeApp {
                    Text(app.displayName)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(appAccent(for: app).opacity(0.18), in: Capsule())
                        .foregroundStyle(appAccent(for: app))
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(liveState.stageTitle.isEmpty ? (liveState.isActive ? "Working…" : "Idle") : liveState.stageTitle)
                        .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                        .lineLimit(1)
                    if !liveState.stageDetail.isEmpty {
                        Text(liveState.stageDetail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(compact ? 1 : 2)
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: 5) {
                    if liveState.isStreamingText {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 6, height: 6)
                            Text("Writing live")
                                .font(.caption2.weight(.semibold))
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                    }

                    if liveState.caughtBugCount > 0 {
                        let n = liveState.caughtBugCount
                        let hasError = liveState.issues.contains { $0.severity == .error }
                        let badgeColor = hasError ? errColor : warnColor
                        Label("\(n) caught", systemImage: "ladybug.fill")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(badgeColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(badgeColor)
                    }

                    if liveState.fixedBugCount > 0 {
                        Label("\(liveState.fixedBugCount) fixed", systemImage: "checkmark.seal.fill")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(okColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(okColor)
                    }
                }
            }

            if let prog = liveState.progress, liveState.isActive {
                ProgressView(value: min(1.0, max(0.0, prog)), total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(isError ? errColor : Color.accentColor)
            }
        }
        .padding(compact ? 8 : 10)
        .background(
            StudioAdaptiveColors.subSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.75)
        )
    }

    private func appAccent(for app: StudioLiveApp) -> Color {
        switch app {
        case .shakespeare: return Color.accentColor
        case .render: return Color.purple
        case .video: return Color.indigo
        case .hub: return Color.teal
        }
    }
}

/// Live token-by-token writing viewer for Shakespeare's beats, narration script, shotlist JSON, and shot revisions.
public struct StudioLiveWritingCard: View {
    public let liveState: StudioLiveState
    public var maxHeight: CGFloat
    public var title: String

    @BrokeshViewState private var pinnedChannel: StudioLiveTextChannel? = nil
    @Environment(\.colorScheme) private var colorScheme

    public init(liveState: StudioLiveState, maxHeight: CGFloat = 175, title: String = "Live Writing") {
        self.liveState = liveState
        self.maxHeight = maxHeight
        self.title = title
    }

    private var availableChannels: [StudioLiveTextChannel] {
        StudioLiveTextChannel.allCases.filter { ch in
            ch == liveState.activeChannel || !liveState.text(for: ch).isEmpty
        }
    }

    private var displayedChannel: StudioLiveTextChannel {
        if let pinned = pinnedChannel, availableChannels.contains(pinned) {
            return pinned
        }
        return liveState.activeChannel
    }

    private var displayedText: String {
        liveState.text(for: displayedChannel)
    }

    private var isLiveChannelStreaming: Bool {
        liveState.isStreamingText && displayedChannel == liveState.activeChannel
    }

    public var body: some View {
        let ch = displayedChannel
        let text = displayedText
        let streamingThis = isLiveChannelStreaming

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "pencil.and.outline")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.caption.weight(.semibold))

                HStack(spacing: 4) {
                    ForEach(availableChannels, id: \.self) { channel in
                        let selected = (channel == ch)
                        let streamingChannel = liveState.isStreamingText && channel == liveState.activeChannel
                        Button {
                            if channel == liveState.activeChannel {
                                pinnedChannel = nil
                            } else {
                                pinnedChannel = channel
                            }
                        } label: {
                            HStack(spacing: 3) {
                                if streamingChannel {
                                    Circle()
                                        .fill(Color.accentColor)
                                        .frame(width: 5, height: 5)
                                }
                                Text(channel.displayName)
                                    .font(.caption2.weight(selected ? .semibold : .medium))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                selected
                                    ? Color.accentColor.opacity(0.20)
                                    : StudioAdaptiveColors.pillMutedBg(for: colorScheme),
                                in: Capsule()
                            )
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer()

                if streamingThis {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(liveState.channelLabel.isEmpty ? "Streaming…" : liveState.channelLabel)
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                    }
                } else if !text.isEmpty {
                    Text(Self.metricSummary(for: text, channel: ch))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if text.isEmpty {
                            Text(streamingThis ? "Waiting for first token…" : "No live output in \(ch.displayName) yet.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Text(streamingThis ? (text + " ▍") : text)
                                .font(font(for: ch))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        Color.clear.frame(height: 1).id("live_writing_bottom")
                    }
                }
                .onChange(of: text.count) { _, _ in
                    if streamingThis {
                        proxy.scrollTo("live_writing_bottom", anchor: .bottom)
                    }
                }
            }
            .frame(minHeight: 72, maxHeight: maxHeight)
            .padding(8)
            .background(
                StudioAdaptiveColors.fieldSurface(for: colorScheme),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.75)
            )
        }
        .onChange(of: liveState.activeChannel) { _, _ in
            // Follow the worker automatically when it advances to a new writing stage.
            if liveState.isStreamingText {
                pinnedChannel = nil
            }
        }
    }

    private func font(for channel: StudioLiveTextChannel) -> Font {
        switch channel {
        case .script:
            return .system(.callout, design: .serif)
        case .shotlist, .revision:
            return .caption2.monospaced()
        case .beats:
            return .caption
        }
    }

    private static func metricSummary(for text: String, channel: StudioLiveTextChannel) -> String {
        switch channel {
        case .shotlist, .revision:
            let kb = Double(text.utf8.count) / 1024.0
            return kb >= 1.0 ? String(format: "%.1f KB", kb) : "\(text.count) chars"
        case .beats, .script:
            let words = text.split { $0.isWhitespace || $0.isNewline }.count
            return "\(words) words"
        }
    }
}

/// Live scrollable list of caught bugs, QA findings, warnings, and auto-fix confirmations (newest first).
public struct StudioLiveIssuesCard: View {
    public let issues: [StudioLiveIssue]
    public var title: String
    public var maxHeight: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    public init(issues: [StudioLiveIssue], title: String = "Live Checks & Bugs Caught", maxHeight: CGFloat = 150) {
        self.issues = issues
        self.title = title
        self.maxHeight = maxHeight
    }

    public var body: some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)
        let errColor = StudioAdaptiveColors.error(for: colorScheme)
        let caughtCount = issues.filter { $0.severity == .warning || $0.severity == .error }.count
        let fixedCount = issues.filter { $0.severity == .fixed }.count

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: caughtCount > 0 ? "ladybug.fill" : "checkmark.shield.fill")
                    .font(.caption)
                    .foregroundStyle(caughtCount > 0 ? warnColor : okColor)
                Text(title)
                    .font(.caption.weight(.semibold))
                Spacer()
                if caughtCount > 0 {
                    Text("\(caughtCount) caught")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(issues.contains { $0.severity == .error } ? errColor : warnColor)
                }
                if fixedCount > 0 {
                    Text("\(fixedCount) fixed")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(okColor)
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(issues.reversed())) { item in
                        issueRow(item, okColor: okColor, warnColor: warnColor, errColor: errColor)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(minHeight: 56, maxHeight: maxHeight)
            .padding(6)
            .background(
                StudioAdaptiveColors.fieldSurface(for: colorScheme),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.75)
            )
        }
    }

    private func issueRow(
        _ item: StudioLiveIssue,
        okColor: Color,
        warnColor: Color,
        errColor: Color
    ) -> some View {
        let color: Color = {
            switch item.severity {
            case .error: return errColor
            case .warning: return warnColor
            case .fixed: return okColor
            case .info: return Color.secondary
            }
        }()
        let icon: String = {
            switch item.severity {
            case .error: return "xmark.octagon.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .fixed: return "checkmark.circle.fill"
            case .info: return "info.circle.fill"
            }
        }()

        return HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(color)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(item.app.displayName)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(StudioAdaptiveColors.pillMutedBg(for: colorScheme), in: Capsule())
                    Text(item.category.uppercased())
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(color.opacity(0.16), in: Capsule())
                        .foregroundStyle(color)
                    if let sid = item.shotID, !sid.isEmpty {
                        Text(sid)
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !item.timestamp.isEmpty {
                        Text(item.timestamp)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Text(item.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                if !item.detail.isEmpty {
                    Text(item.detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let fix = item.suggestedFix, !fix.isEmpty {
                    Text("Fix: \(fix)")
                        .font(.caption2)
                        .foregroundStyle(item.severity == .fixed ? okColor : Color.accentColor)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            color.opacity(item.severity == .info ? 0.05 : 0.09),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
    }
}

/// Live horizontal strip of per-shot render progress and auto-refreshing thumbnails.
public struct StudioLiveShotsStrip: View {
    public let shots: [StudioLiveShotState]
    public var activeShotID: String?
    public var selectedShotID: String?
    public var onSelect: ((String) -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    public init(
        shots: [StudioLiveShotState],
        activeShotID: String? = nil,
        selectedShotID: String? = nil,
        onSelect: ((String) -> Void)? = nil
    ) {
        self.shots = shots
        self.activeShotID = activeShotID
        self.selectedShotID = selectedShotID
        self.onSelect = onSelect
    }

    public var body: some View {
        let okColor = StudioAdaptiveColors.success(for: colorScheme)
        let warnColor = StudioAdaptiveColors.warning(for: colorScheme)
        let errColor = StudioAdaptiveColors.error(for: colorScheme)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "film.stack")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                Text("Live Shots (\(shots.count))")
                    .font(.caption.weight(.semibold))
                Spacer()
                let doneCount = shots.filter { $0.status == "ok" || $0.status == "cached" }.count
                let failCount = shots.filter { $0.status == "failed" }.count
                Text("\(doneCount)/\(shots.count) ready\(failCount > 0 ? " · \(failCount) failed" : "")")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(failCount > 0 ? errColor : Color.secondary)
            }

            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 10) {
                    ForEach(shots) { shot in
                        let isSelected = (shot.shotID == selectedShotID)
                        let isActive = (shot.shotID == activeShotID && shot.status == "running")
                        shotCard(
                            shot,
                            isSelected: isSelected,
                            isActive: isActive,
                            okColor: okColor,
                            warnColor: warnColor,
                            errColor: errColor
                        )
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func shotCard(
        _ shot: StudioLiveShotState,
        isSelected: Bool,
        isActive: Bool,
        okColor: Color,
        warnColor: Color,
        errColor: Color
    ) -> some View {
        let borderColor: Color = {
            if isSelected || isActive { return Color.accentColor }
            if shot.status == "failed" { return errColor.opacity(0.65) }
            return StudioAdaptiveColors.subBorder(for: colorScheme)
        }()

        return VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topTrailing) {
                StudioLiveThumbnailView(
                    path: shot.bestThumbnailPath,
                    revision: shot.previewRevision
                )
                .frame(width: 144, height: 81)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                if let kind = shot.latestPreviewKind, kind != .clip, kind != .finalVideo {
                    Text(kind.displayName)
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(4)
                }
            }

            HStack(spacing: 4) {
                if shot.status == "running" {
                    ProgressView().controlSize(.mini)
                } else if shot.status == "ok" || shot.status == "cached" {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(okColor)
                } else if shot.status == "failed" {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(errColor)
                } else {
                    Image(systemName: "minus.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Text(shot.shotID)
                    .font(.caption2.monospaced().bold())
                    .lineLimit(1)

                Spacer(minLength: 2)

                if let score = shot.score {
                    Text("\(score)/10")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(score >= 7 ? okColor : warnColor)
                }
            }

            Text(Self.stageDisplayName(shot.stage))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if let detail = shot.detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(7)
        .frame(width: 158, alignment: .leading)
        .background(
            StudioAdaptiveColors.subSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(borderColor, lineWidth: (isSelected || isActive) ? 1.5 : 0.75)
        )
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onTapGesture {
            onSelect?(shot.shotID)
        }
    }

    public static func stageDisplayName(_ raw: String) -> String {
        switch raw {
        case "sculta": return "Stage A · Sculta 3D"
        case "texture": return "Stage B · Keyframe"
        case "video": return "Stage C · Video"
        case "upscale": return "Stage D · Upscale"
        case "audio": return "Stage D+ · Voice"
        case "review": return "Stage E · Clip check"
        case "cache": return "Cached"
        case "done": return "Complete"
        default: return raw.isEmpty ? "Queued" : raw.capitalized
        }
    }
}

/// Live-reloading local file thumbnail that retains the last loaded image if temporary files are cleaned up after smoke tests.
private struct StudioLiveThumbnailView: View {
    let path: String?
    let revision: Int

    @BrokeshViewState private var image: NSImage? = nil
    @BrokeshViewState private var loadedPath: String? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(StudioAdaptiveColors.fieldSurface(for: colorScheme))
            if let img = image {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .transition(.opacity)
            } else {
                Image(systemName: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: "\(path ?? "")|\(revision)") {
            guard let path, !path.isEmpty else {
                image = nil
                loadedPath = nil
                return
            }
            if let fresh = NSImage(contentsOfFile: path) {
                image = fresh
                loadedPath = path
            } else if loadedPath != path {
                // Keep the last rendered preview if the same temp file was cleaned up after completion;
                // clear only if pointing at a brand new unreadable path.
                image = nil
                loadedPath = nil
            }
        }
    }
}

/// Combined glass live activity panel used in StudioHub (Auto-Pilot & Smoke Test) showing live writing,
/// live shot previews, and all caught bugs/fixes across Shakespeare, Render, and Video.
public struct StudioLiveUnifiedPanel: View {
    public let liveState: StudioLiveState
    public var glassTint: GlassTint
    public var compact: Bool
    public var title: String

    @BrokeshViewState private var isExpanded: Bool = true

    public init(
        liveState: StudioLiveState,
        glassTint: GlassTint = .balanced,
        compact: Bool = false,
        title: String = "Live Studio Monitor"
    ) {
        self.liveState = liveState
        self.glassTint = glassTint
        self.compact = compact
        self.title = title
    }

    private var hasAnyWriting: Bool {
        !liveState.beatsText.isEmpty
            || !liveState.scriptText.isEmpty
            || !liveState.shotlistDraftText.isEmpty
            || !liveState.revisionDraftText.isEmpty
            || liveState.isStreamingText
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            HStack(spacing: 8) {
                Image(systemName: liveState.isActive ? "dot.radiowaves.left.and.right" : "eye.fill")
                    .font(.caption)
                    .foregroundStyle(liveState.isActive ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.headline)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Label(isExpanded ? "Collapse" : "Expand", systemImage: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            StudioLiveStatusBanner(liveState: liveState, compact: compact)

            if isExpanded {
                if hasAnyWriting {
                    StudioLiveWritingCard(
                        liveState: liveState,
                        maxHeight: compact ? 135 : 175,
                        title: "Shakespeare Live Output"
                    )
                }

                if !liveState.orderedShots.isEmpty {
                    StudioLiveShotsStrip(
                        shots: liveState.orderedShots,
                        activeShotID: liveState.activeShotID
                    )
                }

                if !liveState.issues.isEmpty {
                    StudioLiveIssuesCard(
                        issues: liveState.issues,
                        title: "Live Bugs Caught & Fixes",
                        maxHeight: compact ? 125 : 155
                    )
                }
            }
        }
        .padding(compact ? 12 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioGlass(tint: glassTint, cornerRadius: 14)
    }
}
#endif

// Use the property wrapper on Command Line Tools SDKs without SwiftUI macro plugins.
private typealias BrokeshViewState<Value> = SwiftUI.State<Value>
