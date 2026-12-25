import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum ModelDownloadPhase: String, Codable, Equatable, Sendable {
    case idle
    case preparing
    case downloading
    case paused
    case completed
    case failed

    public var isActive: Bool {
        self == .preparing || self == .downloading
    }
}

public struct ModelDownloadStatus: Equatable, Sendable {
    public var repoID: String
    public var phase: ModelDownloadPhase
    public var percent: Double
    public var downloadedBytes: Int64
    public var totalBytes: Int64
    public var completedFiles: Int
    public var totalFiles: Int
    public var speedBytesPerSec: Int64
    public var etaSeconds: Int?
    public var isResuming: Bool
    public var errorCode: String?
    public var message: String?

    public init(
        repoID: String,
        phase: ModelDownloadPhase = .idle,
        percent: Double = 0,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        completedFiles: Int = 0,
        totalFiles: Int = 0,
        speedBytesPerSec: Int64 = 0,
        etaSeconds: Int? = nil,
        isResuming: Bool = false,
        errorCode: String? = nil,
        message: String? = nil
    ) {
        self.repoID = repoID
        self.phase = phase
        self.percent = max(0.0, min(100.0, percent))
        self.downloadedBytes = max(0, downloadedBytes)
        self.totalBytes = max(0, totalBytes)
        self.completedFiles = max(0, completedFiles)
        self.totalFiles = max(0, totalFiles)
        self.speedBytesPerSec = max(0, speedBytesPerSec)
        self.etaSeconds = etaSeconds
        self.isResuming = isResuming
        self.errorCode = errorCode
        self.message = message
    }

    public var fractionCompleted: Double {
        max(0.0, min(1.0, percent / 100.0))
    }

    public var roundedPercent: Int {
        // "100%" is reserved for a finished download; 99.5–99.9 must not round up to it.
        percent >= 100.0 ? 100 : min(99, Int(percent.rounded()))
    }

    public var shortName: String {
        repoID.split(separator: "/").last.map(String.init) ?? repoID
    }

    public var canResume: Bool {
        guard phase == .paused || phase == .failed else { return false }
        switch errorCode {
        case "not_found", "invalid_repo", "missing_runtime", "delete_failed":
            return false
        default:
            return true
        }
    }

    public var progressSummary: String {
        switch phase {
        case .idle:
            return ""
        case .preparing:
            return message ?? "Checking model files…"
        case .downloading:
            var parts: [String] = []
            let activeMsg = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !activeMsg.isEmpty {
                parts.append(activeMsg)
            }
            if totalBytes > 0 {
                let doneLabel = Self.formatByteCount(downloadedBytes)
                let totalLabel = Self.formatByteCount(totalBytes)
                if downloadedBytes < totalBytes && doneLabel == totalLabel {
                    if activeMsg.isEmpty {
                        parts.append("Finishing up…")
                    }
                } else {
                    parts.append("\(doneLabel) of \(totalLabel)")
                }
            } else if totalFiles > 0 {
                parts.append("\(completedFiles) of \(totalFiles) files")
            } else if activeMsg.isEmpty {
                parts.append("Downloading…")
            }
            if speedBytesPerSec >= 1024 {
                parts.append("\(Self.formatByteCount(speedBytesPerSec))/s")
            }
            if let eta = etaSeconds, eta > 0 {
                parts.append(Self.formatETA(eta))
            }
            return parts.joined(separator: " · ")
        case .paused, .failed:
            if totalBytes > 0 && downloadedBytes > 0 {
                return "\(roundedPercent)% saved (\(Self.formatByteCount(downloadedBytes)) of \(Self.formatByteCount(totalBytes)))"
            }
            if downloadedBytes > 0 {
                return "\(Self.formatByteCount(downloadedBytes)) saved"
            }
            return ""
        case .completed:
            if totalBytes > 0 {
                return "\(Self.formatByteCount(totalBytes)) · Ready to use"
            }
            return "Ready to use"
        }
    }

    public static func formatByteCount(_ bytes: Int64) -> String {
        let b = Double(max(0, bytes))
        if b >= 1_000_000_000 {
            return String(format: "%.1f GB", b / 1_000_000_000)
        }
        if b >= 1_000_000 {
            let mb = b / 1_000_000
            return mb >= 100 ? String(format: "%.0f MB", mb) : String(format: "%.1f MB", mb)
        }
        if b >= 1_000 {
            return String(format: "%.0f KB", b / 1_000)
        }
        return "\(max(0, bytes)) B"
    }

    public static func formatETA(_ seconds: Int) -> String {
        let s = max(1, seconds)
        if s < 60 { return "~\(s)s left" }
        let mins = s / 60
        if mins < 60 { return "~\(mins)m left" }
        let hrs = mins / 60
        let remMins = mins % 60
        return remMins == 0 ? "~\(hrs)h left" : "~\(hrs)h \(remMins)m left"
    }

    /// The status to show once the downloader process has ended (used by Studio Hub and Shakespeare).
    ///
    /// - A model that verified as fully downloaded is "completed", even if Pause was pressed in
    ///   the last instant.
    /// - Otherwise the saved amount comes from `partial` (what is really on disk and resumable),
    ///   never from the live progress bar, which can be ahead of it.
    public static func settled(
        last: ModelDownloadStatus?,
        repoID: String,
        exitCode: Int32,
        wasCancelledByUser: Bool,
        isVerifiedCached: Bool,
        partial: IncompleteModelDownload?,
        receivedEvent: Bool,
        rawOutputTail: String
    ) -> ModelDownloadStatus {
        var st = last ?? ModelDownloadStatus(repoID: repoID)
        st.speedBytesPerSec = 0

        if exitCode == 0 && isVerifiedCached {
            st.phase = .completed
            st.percent = 100.0
            if st.totalBytes > 0 { st.downloadedBytes = st.totalBytes }
            st.etaSeconds = 0
            st.errorCode = nil
            st.message = "Download complete."
            return st
        }

        st.etaSeconds = nil
        if let partial, partial.totalBytes > 0 {
            st.downloadedBytes = partial.downloadedBytes
            st.totalBytes = partial.totalBytes
            st.percent = partial.percent
        }
        st.percent = min(99.9, st.percent)

        // Paused: the Pause button, or the downloader itself said it stopped on request.
        if wasCancelledByUser || last?.phase == .paused {
            st.phase = .paused
            st.errorCode = "paused"
            st.message = "Download not completed. Click Resume to continue."
        } else {
            st.phase = .failed
            // Keep the downloader's own error sentence. If it ended without giving one (it
            // crashed or was killed), work out a plain sentence from whatever it printed —
            // never leave a stale "Checking model files…" on a failed download.
            let hasOwnErrorSentence = receivedEvent && last?.phase == .failed
                && !(st.message ?? "").isEmpty
            if !hasOwnErrorSentence {
                st.errorCode = nil
                st.message = ModelDownloadErrorFormatter.simpleErrorMessage(
                    fromRawOutput: rawOutputTail,
                    wasCancelled: false
                )
            }
        }
        return st
    }
}

public struct ModelDownloadEvent: Codable, Equatable, Sendable {
    public static let linePrefix = "STUDIO_DL "

    public let event: String
    public let repo: String?
    public let percent: Double?
    public let downloadedBytes: Int64?
    public let totalBytes: Int64?
    public let completedFiles: Int?
    public let totalFiles: Int?
    public let speedBPS: Int64?
    public let etaSec: Int?
    public let resuming: Bool?
    public let reset: Bool?
    public let code: String?
    public let message: String?

    enum CodingKeys: String, CodingKey {
        case event
        case repo
        case percent
        case downloadedBytes = "downloaded_bytes"
        case totalBytes = "total_bytes"
        case completedFiles = "completed_files"
        case totalFiles = "total_files"
        case speedBPS = "speed_bps"
        case etaSec = "eta_sec"
        case resuming
        case reset
        case code
        case message
    }

    public static func parse(line: String) -> ModelDownloadEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(linePrefix) else { return nil }
        let jsonPart = String(trimmed.dropFirst(linePrefix.count))
        guard let data = jsonPart.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ModelDownloadEvent.self, from: data)
    }

    public func applying(to current: ModelDownloadStatus) -> ModelDownloadStatus {
        var next = current
        if let repo, !repo.isEmpty { next.repoID = repo }
        if let downloadedBytes { next.downloadedBytes = max(0, downloadedBytes) }
        if let totalBytes { next.totalBytes = max(0, totalBytes) }
        if let completedFiles { next.completedFiles = max(0, completedFiles) }
        if let totalFiles { next.totalFiles = max(0, totalFiles) }
        if let speedBPS { next.speedBytesPerSec = max(0, speedBPS) }
        if let etaSec { next.etaSeconds = etaSec }
        if let resuming { next.isResuming = resuming }
        if let code { next.errorCode = code }
        if let message { next.message = message }

        switch event {
        case "preparing":
            next.phase = .preparing
            if next.message == nil { next.message = "Checking model files…" }
        case "progress":
            next.phase = .downloading
            if let percent {
                // Only `complete` may move the bar to 100%; progress events cap at 99.9%.
                let clamped = max(0.0, min(99.9, percent))
                next.percent = (reset == true) ? clamped : max(next.percent, clamped)
            }
            if reset == true && speedBPS == nil {
                next.speedBytesPerSec = 0
            }
            next.etaSeconds = etaSec
            next.errorCode = nil
            if let message, !message.isEmpty {
                next.message = message
            } else {
                next.message = nil
            }
        case "complete":
            next.phase = .completed
            next.percent = 100.0
            if next.totalBytes > 0 { next.downloadedBytes = next.totalBytes }
            if next.totalFiles > 0 { next.completedFiles = next.totalFiles }
            next.speedBytesPerSec = 0
            next.etaSeconds = 0
            next.errorCode = nil
            next.message = "Download complete."
        case "paused":
            next.phase = .paused
            if let percent { next.percent = max(0.0, min(99.9, percent)) }
            next.speedBytesPerSec = 0
            next.etaSeconds = nil
            next.errorCode = "paused"
            if next.message == nil {
                next.message = "Download not completed. Click Resume to continue."
            }
        case "error":
            next.phase = .failed
            if let percent { next.percent = max(0.0, min(99.9, percent)) }
            next.speedBytesPerSec = 0
            next.etaSeconds = nil
            if next.message == nil || next.message?.isEmpty == true {
                next.message = "Download not completed. Click Resume to try again."
            }
        default:
            break
        }
        return next
    }
}

public struct IncompleteModelDownload: Identifiable, Equatable, Sendable {
    public var id: String { repoID }
    public let repoID: String
    public let downloadedBytes: Int64
    public let totalBytes: Int64
    public let percent: Double
    public let errorMessage: String?

    public init(
        repoID: String,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        percent: Double = 0,
        errorMessage: String? = nil
    ) {
        self.repoID = repoID
        self.downloadedBytes = max(0, downloadedBytes)
        self.totalBytes = max(0, totalBytes)
        self.percent = max(0.0, min(99.9, percent))
        self.errorMessage = errorMessage
    }

    public var shortName: String {
        repoID.split(separator: "/").last.map(String.init) ?? repoID
    }

    public var roundedPercent: Int {
        // An unfinished download never displays as 100%.
        min(99, Int(percent.rounded()))
    }

    public var progressLabel: String {
        if totalBytes > 0 {
            return "\(roundedPercent)% · \(ModelDownloadStatus.formatByteCount(downloadedBytes)) of \(ModelDownloadStatus.formatByteCount(totalBytes))"
        }
        if downloadedBytes > 0 {
            return "\(ModelDownloadStatus.formatByteCount(downloadedBytes)) saved"
        }
        return "Download not completed"
    }
}

public struct ModelCacheScanResult: Equatable, Sendable {
    public let completedModels: [String]
    public let incompleteDownloads: [IncompleteModelDownload]

    public init(completedModels: [String] = [], incompleteDownloads: [IncompleteModelDownload] = []) {
        self.completedModels = completedModels
        self.incompleteDownloads = incompleteDownloads
    }
}

public enum ModelDownloadErrorFormatter {
    /// Converts raw subprocess output (stdout/stderr) into a concise, plain-English error message
    /// with zero Python tracebacks, ANSI codes, or cryptic exit codes.
    public static func simpleErrorMessage(fromRawOutput raw: String, wasCancelled: Bool = false) -> String {
        if wasCancelled {
            return "Download not completed. Click Resume to continue."
        }
        // The downloader's own progress lines are full of byte counts and speeds. They say
        // nothing about what went wrong, and a "404" inside one of them is not an error code.
        let lower = raw
            .split(whereSeparator: \.isNewline)
            .filter { !isDownloaderEventLine($0) }
            .joined(separator: "\n")
            .lowercased()
        let hasCode: (String) -> Bool = { containsStandaloneNumber($0, in: lower) }
        // "Not found" is checked before "gated": Hugging Face's not-found help text mentions gated
        // repos, which used to turn a misspelled model name into "Access required".
        if lower.contains("repositorynotfound") || lower.contains("repository not found")
            || lower.contains("entrynotfound") || hasCode("404") {
            return "Model not found on Hugging Face. Check the model name. Private models also need HF_TOKEN in Keys."
        }
        if hasCode("403") || lower.contains("gated") || lower.contains("restricted") {
            return "Access required for this model. Accept its terms on Hugging Face and save HF_TOKEN in Keys."
        }
        if hasCode("401") || lower.contains("unauthorized") || lower.contains("invalid token") {
            return "Hugging Face token was rejected. Check HF_TOKEN in the Keys tab."
        }
        if hasCode("429") || lower.contains("too many requests") || lower.contains("rate limit") {
            return "Hugging Face rate limit reached. Wait a moment and click Resume."
        }
        if lower.contains("no space left on device") || lower.contains("disk full") || lower.contains("enospc") {
            return "Not enough disk space on your Mac to finish this download."
        }
        if lower.contains("permission denied") {
            return "Permission denied while saving model files."
        }
        if lower.contains("no module named") || (lower.contains("huggingface_hub") && lower.contains("not found")) {
            return "Downloader runtime is not installed yet. Open Apps and click Install Runtime."
        }
        if lower.contains("connection") || lower.contains("timeout") || lower.contains("timed out")
            || lower.contains("name resolution") || lower.contains("offline") || lower.contains("network")
            || lower.contains("dns error") || lower.contains("failed to lookup address") {
            return "Download not completed — internet connection was interrupted. Click Resume to continue."
        }
        return "Download not completed. Click Resume to try again."
    }

    /// One of the downloader's own `STUDIO_DL {…}` lines — also when its beginning was cut off,
    /// because the apps only keep the last few thousand characters of output.
    static func isDownloaderEventLine(_ line: Substring) -> Bool {
        if line.contains("STUDIO_DL ") {
            return true
        }
        return ["\"total_bytes\"", "\"total_files\"", "\"eta_sec\"", "\"resuming\""].contains { line.contains($0) }
    }

    /// True when `number` stands on its own in `text` ("404 Client Error", "status=404"), not
    /// inside a byte count, speed, percentage or ratio ("140404000", "403M/1.2G", "40.403", "404/900").
    static func containsStandaloneNumber(_ number: String, in text: String) -> Bool {
        let glued: (Character) -> Bool = { $0.isLetter || $0.isNumber || $0 == "%" || $0 == "/" }
        var searchRange = text.startIndex..<text.endIndex
        while let found = text.range(of: number, range: searchRange) {
            var standsAlone = true
            if found.lowerBound > text.startIndex {
                let beforeIndex = text.index(before: found.lowerBound)
                let before = text[beforeIndex]
                if glued(before) {
                    standsAlone = false
                } else if before == ".", beforeIndex > text.startIndex,
                          text[text.index(before: beforeIndex)].isNumber {
                    standsAlone = false  // the decimals of "40.403"
                }
            }
            if standsAlone, found.upperBound < text.endIndex {
                let after = text[found.upperBound]
                let afterNext = text.index(after: found.upperBound)
                if glued(after) {
                    standsAlone = false
                } else if after == ".", afterNext < text.endIndex, text[afterNext].isNumber {
                    standsAlone = false  // the whole part of "403.5"
                }
            }
            if standsAlone {
                return true
            }
            searchRange = found.upperBound..<text.endIndex
        }
        return false
    }

    /// Extracts a concise, plain-English error line from worker logs (e.g. missing tiktoken/xgrammar).
    public static func simpleWorkerError(fromLog log: String, fallback: String) -> String {
        let lower = log.lowercased()
        // The package name and the "missing" wording must be on the same line: a log can mention
        // xgrammar in one place and say that something else is "not installed" in another.
        let missingWords = ["no module", "not available", "not installed", "not found"]
        for line in lower.split(whereSeparator: { $0.isNewline }) {
            guard missingWords.contains(where: { line.contains($0) }) else { continue }
            if line.contains("tiktoken") {
                return "Missing 'tiktoken' package. Open Apps and click Update Runtime."
            }
            if line.contains("xgrammar") {
                return "Missing 'xgrammar' package. Open Apps and click Update Runtime."
            }
        }
        if lower.contains("no space left on device") {
            return "Not enough disk space on your Mac."
        }
        let lines = log.components(separatedBy: .newlines).reversed()
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("ERROR:") {
                let msg = String(trimmed.dropFirst("ERROR:".count)).trimmingCharacters(in: .whitespaces)
                if !msg.isEmpty && !msg.contains("Traceback") {
                    return msg.count > 180 ? String(msg.prefix(177)) + "…" : msg
                }
            }
        }
        return fallback
    }
}

public enum ModelCacheInspector {
    public static let stateFileName = ".studio_download_state.json"

    private struct PersistedDownloadState: Decodable {
        let repoID: String?
        let commitHash: String?
        let status: String?
        let downloadedBytes: Int64?
        let totalBytes: Int64?
        let percent: Double?
        let expectedFiles: [String]?
        let errorMessage: String?

        enum CodingKeys: String, CodingKey {
            case repoID = "repo_id"
            case commitHash = "commit_hash"
            case status
            case downloadedBytes = "downloaded_bytes"
            case totalBytes = "total_bytes"
            case percent
            case expectedFiles = "expected_files"
            case errorMessage = "error_message"
        }
    }

    private struct SafetensorsIndex: Decodable {
        let weightMap: [String: String]?

        enum CodingKeys: String, CodingKey {
            case weightMap = "weight_map"
        }
    }

    private static let weightExtensions: Set<String> = ["safetensors", "gguf", "npz", "mlx"]

    /// Scans `<modelsDirectory>/hf/hub` and strictly separates 100% completed models from
    /// incomplete / interrupted downloads so partial downloads are never shown as cached.
    public static func scan(modelsDirectory: URL) -> ModelCacheScanResult {
        let fm = FileManager.default
        let hub = modelsDirectory.appendingPathComponent("hf/hub", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(atPath: hub.path) else {
            return ModelCacheScanResult()
        }

        var completed: [String] = []
        var incomplete: [IncompleteModelDownload] = []

        for folder in entries where folder.hasPrefix("models--") {
            let repoDir = hub.appendingPathComponent(folder, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: repoDir.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            let fallbackRepoID = parseRepoID(fromCacheFolderName: folder)
            let stateURL = repoDir.appendingPathComponent(stateFileName, isDirectory: false)
            let persisted: PersistedDownloadState? = {
                guard let data = try? Data(contentsOf: stateURL) else { return nil }
                return try? JSONDecoder().decode(PersistedDownloadState.self, from: data)
            }()
            let repoID = persisted?.repoID.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackRepoID
            let hasIncompleteBlobs = directoryHasIncompleteBlobs(repoDir)

            if let persisted {
                let status = (persisted.status ?? "").lowercased()
                // The downloader only writes "complete" after checking every expected file, so a
                // leftover temp file from an earlier interrupted attempt must not veto it.
                if status == "complete" && verifyPersistedComplete(repoDir: repoDir, state: persisted) {
                    completed.append(repoID)
                } else {
                    // Show what Resume will really continue from: the bytes on disk, not the
                    // last number a killed download happened to report.
                    let diskBytes = resumableBytesOnDisk(repoDir)
                    let totalBytes = persisted.totalBytes ?? 0
                    let savedBytes = totalBytes > 0 ? min(diskBytes, totalBytes) : diskBytes
                    let pct: Double = {
                        if totalBytes > 0 {
                            return min(99.9, (Double(savedBytes) / Double(totalBytes)) * 100.0)
                        }
                        return min(99.9, persisted.percent ?? 0.0)
                    }()
                    incomplete.append(IncompleteModelDownload(
                        repoID: repoID,
                        downloadedBytes: savedBytes,
                        totalBytes: totalBytes,
                        percent: pct,
                        errorMessage: persisted.errorMessage ?? "Download not completed."
                    ))
                }
            } else {
                // Legacy or externally cached repo without `.studio_download_state.json`.
                // Its expected file list is unknown, so a leftover temp file still counts as
                // "maybe unfinished" here; pressing Resume checks it properly and clears it.
                if !hasIncompleteBlobs && verifyLegacySnapshotComplete(repoDir: repoDir) {
                    completed.append(repoID)
                } else {
                    let diskBytes = resumableBytesOnDisk(repoDir)
                    incomplete.append(IncompleteModelDownload(
                        repoID: repoID,
                        downloadedBytes: diskBytes,
                        totalBytes: 0,
                        percent: 0,
                        errorMessage: "Download not completed."
                    ))
                }
            }
        }

        return ModelCacheScanResult(
            completedModels: completed.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending },
            incompleteDownloads: incomplete.sorted { $0.repoID.localizedCaseInsensitiveCompare($1.repoID) == .orderedAscending }
        )
    }

    public static func parseRepoID(fromCacheFolderName folder: String) -> String {
        let stripped = folder.hasPrefix("models--") ? String(folder.dropFirst("models--".count)) : folder
        if let range = stripped.range(of: "--") {
            return stripped.replacingCharacters(in: range, with: "/")
        }
        return stripped
    }

    private static func directoryHasIncompleteBlobs(_ repoDir: URL) -> Bool {
        let blobsDir = repoDir.appendingPathComponent("blobs", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: blobsDir.path) else {
            return false
        }
        return items.contains { $0.hasSuffix(".incomplete") }
    }

    private static func resolvedFileSize(_ url: URL) -> Int64? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let resolved = url.resolvingSymlinksInPath()
        guard let attrs = try? fm.attributesOfItem(atPath: resolved.path),
              let size = attrs[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }

    private static func verifyPersistedComplete(repoDir: URL, state: PersistedDownloadState) -> Bool {
        let snapshotsDir = repoDir.appendingPathComponent("snapshots", isDirectory: true)
        let targetSnap: URL? = {
            if let commit = state.commitHash, !commit.isEmpty {
                let candidate = snapshotsDir.appendingPathComponent(commit, isDirectory: true)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
            return firstSnapshotDirectory(in: repoDir)
        }()
        guard let snapDir = targetSnap else { return false }

        if let expected = state.expectedFiles, !expected.isEmpty {
            for rel in expected {
                let fileURL = snapDir.appendingPathComponent(rel, isDirectory: false)
                guard resolvedFileSize(fileURL) != nil else {
                    return false
                }
            }
            return true
        }
        return verifyLegacySnapshotComplete(repoDir: repoDir)
    }

    private static func firstSnapshotDirectory(in repoDir: URL) -> URL? {
        let fm = FileManager.default
        let snapshotsDir = repoDir.appendingPathComponent("snapshots", isDirectory: true)
        let refMain = repoDir.appendingPathComponent("refs/main", isDirectory: false)
        if let sha = (try? String(contentsOf: refMain, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !sha.isEmpty {
            let candidate = snapshotsDir.appendingPathComponent(sha, isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
        }
        guard let subs = try? fm.contentsOfDirectory(atPath: snapshotsDir.path) else { return nil }
        for sub in subs.sorted() where !sub.hasPrefix(".") {
            let candidate = snapshotsDir.appendingPathComponent(sub, isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    private static func verifyLegacySnapshotComplete(repoDir: URL) -> Bool {
        let fm = FileManager.default
        guard let snapDir = firstSnapshotDirectory(in: repoDir) else { return false }

        // If a sharded safetensors index exists, EVERY referenced shard must exist and be non-empty.
        let indexURL = snapDir.appendingPathComponent("model.safetensors.index.json", isDirectory: false)
        if fm.fileExists(atPath: indexURL.path),
           let data = try? Data(contentsOf: indexURL),
           let idx = try? JSONDecoder().decode(SafetensorsIndex.self, from: data),
           let weightMap = idx.weightMap,
           !weightMap.isEmpty {
            let shards = Set(weightMap.values)
            for shard in shards {
                let shardURL = snapDir.appendingPathComponent(shard, isDirectory: false)
                guard let sz = resolvedFileSize(shardURL), sz > 0 else {
                    return false
                }
            }
            return true
        }

        // Otherwise, verify at least one non-empty model weight file exists inside the snapshot tree.
        guard let enumerator = fm.enumerator(
            at: snapDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        for case let fileURL as URL in enumerator {
            let ext = fileURL.pathExtension.lowercased()
            if weightExtensions.contains(ext) {
                if let sz = resolvedFileSize(fileURL), sz > 0 {
                    return true
                }
            }
        }
        return false
    }

    /// Bytes on disk that Resume can continue from: finished blobs plus the downloader's own
    /// partial files. huggingface_hub's `.incomplete` temp files are skipped, because it throws
    /// them away instead of resuming them.
    private static func resumableBytesOnDisk(_ repoDir: URL) -> Int64 {
        let fm = FileManager.default
        let blobsDir = repoDir.appendingPathComponent("blobs", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(atPath: blobsDir.path) else {
            return 0
        }
        var total: Int64 = 0
        for item in items where !item.hasPrefix(".") && !item.hasSuffix(".incomplete") {
            let fileURL = blobsDir.appendingPathComponent(item, isDirectory: false)
            if let sz = resolvedFileSize(fileURL) {
                total += sz
            }
        }
        return total
    }

    // MARK: - Deleting a model

    public static let downloadLockFileName = ".studio_download.lock"
    private static let sharedStoreMarkerName = ".huggingface-shared-blobs"

    public static func cacheFolderName(forRepoID repoID: String) -> String {
        "models--" + repoID.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "--")
    }

    /// True while a downloader process is working on this model (it holds the download lock).
    public static func isDownloadRunning(repoID: String, modelsDirectory: URL) -> Bool {
        let repoDir = modelsDirectory
            .appendingPathComponent("hf/hub", isDirectory: true)
            .appendingPathComponent(cacheFolderName(forRepoID: repoID), isDirectory: true)
        return downloadLockIsHeld(repoDir)
    }

    /// Removes a model and gives its disk space back.
    ///
    /// Newer huggingface_hub versions keep the big weight files in a store shared by all models
    /// (`hub/blobs/<2 hex>/<hash>`) and only put links inside the model's own folder, so removing
    /// just that folder freed almost nothing. This also removes the shared files the model
    /// pointed at, but only those that no other model still links to.
    @discardableResult
    public static func deleteModel(repoID: String, modelsDirectory: URL) throws -> ModelDeleteOutcome {
        let fm = FileManager.default
        let hub = modelsDirectory.appendingPathComponent("hf/hub", isDirectory: true)
        let repoDir = hub.appendingPathComponent(cacheFolderName(forRepoID: repoID), isDirectory: true)
        guard fm.fileExists(atPath: repoDir.path) else {
            return ModelDeleteOutcome(freedBytes: 0)
        }
        if downloadLockIsHeld(repoDir) {
            throw ModelDeleteError.downloadInProgress
        }

        // Note what this model links to before its links are gone.
        let storeDir = hub.appendingPathComponent("blobs", isDirectory: true)
        let sharedTargets = sharedStoreTargets(ofRepo: repoDir, storeDir: storeDir)
        var freed = regularFileBytes(in: repoDir)

        do {
            try fm.removeItem(at: repoDir)
        } catch {
            throw ModelDeleteError.couldNotRemove
        }

        if !sharedTargets.isEmpty, isSupportedSharedStore(storeDir) {
            var stillUsed = Set<String>()
            for other in repoFolders(in: hub) {
                stillUsed.formUnion(sharedStoreTargets(ofRepo: other, storeDir: storeDir))
            }
            for target in sharedTargets.sorted() where !stillUsed.contains(target) {
                freed += removeSharedBlobIfUnused(target, hub: hub, storeDir: storeDir)
            }
        }
        return ModelDeleteOutcome(freedBytes: freed)
    }

    private static func downloadLockIsHeld(_ repoDir: URL) -> Bool {
        let path = repoDir.appendingPathComponent(downloadLockFileName, isDirectory: false).path
        let fd = open(path, O_RDWR)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    private static func lstatInfo(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    private static func isRegularFile(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFREG
    }

    /// Size of the real files inside a folder (links are not followed, so nothing is counted twice).
    private static func regularFileBytes(in directory: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(atPath: directory.path) else {
            return 0
        }
        var total: Int64 = 0
        while let relative = enumerator.nextObject() as? String {
            let path = directory.appendingPathComponent(relative).path
            if let info = lstatInfo(path), isRegularFile(info) {
                total += Int64(info.st_size)
            }
        }
        return total
    }

    private static func isSupportedSharedStore(_ storeDir: URL) -> Bool {
        let marker = storeDir.appendingPathComponent(sharedStoreMarkerName, isDirectory: false)
        guard let text = try? String(contentsOf: marker, encoding: .utf8) else { return false }
        return text == "1\n"
    }

    private static func repoFolders(in hub: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: hub.path)) ?? []
        return names
            .filter { $0.hasPrefix("models--") || $0.hasPrefix("datasets--") || $0.hasPrefix("spaces--") }
            .map { hub.appendingPathComponent($0, isDirectory: true) }
    }

    /// The shared-store file a repo blob links to (`<hub>/blobs/<2 hex>/<64 hex>`), if it is such a link.
    private static func sharedStoreTarget(ofBlob blobURL: URL, storeDir: URL) -> String? {
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: blobURL.path) else {
            return nil
        }
        let resolved = URL(fileURLWithPath: destination, relativeTo: blobURL.deletingLastPathComponent())
            .standardizedFileURL
        let name = resolved.lastPathComponent
        let prefixDir = resolved.deletingLastPathComponent()
        let isLowerHex: (Character) -> Bool = { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
        guard prefixDir.deletingLastPathComponent().path == storeDir.standardizedFileURL.path,
              prefixDir.lastPathComponent.count == 2,
              name.count == 64,
              name.hasPrefix(prefixDir.lastPathComponent),
              name.allSatisfy(isLowerHex) else {
            return nil
        }
        return resolved.path
    }

    private static func sharedStoreTargets(ofRepo repoDir: URL, storeDir: URL) -> Set<String> {
        let blobsDir = repoDir.appendingPathComponent("blobs", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: blobsDir.path)) ?? []
        var targets = Set<String>()
        for name in names {
            let blobURL = blobsDir.appendingPathComponent(name, isDirectory: false)
            if let target = sharedStoreTarget(ofBlob: blobURL, storeDir: storeDir) {
                targets.insert(target)
            }
        }
        return targets
    }

    /// huggingface_hub lists every link to a shared file in `<file>.refs` before it makes the link
    /// visible. Checking it under the file's lock catches a link created after our own scan.
    private static func manifestHasLiveReference(storePath: String, hub: URL, storeDir: URL) -> Bool {
        guard let text = try? String(contentsOfFile: storePath + ".refs", encoding: .utf8) else {
            return false
        }
        for line in text.split(whereSeparator: \.isNewline) {
            let relative = String(line)
            if relative.hasPrefix("/") || relative.components(separatedBy: "/").contains("..") {
                continue
            }
            let candidate = hub.appendingPathComponent(relative, isDirectory: false)
            if sharedStoreTarget(ofBlob: candidate, storeDir: storeDir) == storePath {
                return true
            }
        }
        return false
    }

    /// Deletes one shared file if nothing links to it anymore. Returns the bytes freed.
    private static func removeSharedBlobIfUnused(_ storePath: String, hub: URL, storeDir: URL) -> Int64 {
        // huggingface_hub's own per-file lock: a download that is linking this very file right
        // now holds it, and then the file is simply left alone.
        let fd = open(storePath + ".lock", O_WRONLY | O_CREAT | O_NOFOLLOW, 0o666)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var locked = false
        for _ in 0..<5 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                locked = true
                break
            }
            usleep(20_000)
        }
        guard locked else { return 0 }
        defer { _ = flock(fd, LOCK_UN) }

        if manifestHasLiveReference(storePath: storePath, hub: hub, storeDir: storeDir) {
            return 0
        }
        guard let info = lstatInfo(storePath), isRegularFile(info) else { return 0 }
        guard unlink(storePath) == 0 else { return 0 }
        _ = unlink(storePath + ".refs")
        return Int64(info.st_size)
    }
}

public struct ModelDeleteOutcome: Equatable, Sendable {
    /// Disk space given back: the model's own files plus shared weight files nothing else uses.
    public let freedBytes: Int64

    public init(freedBytes: Int64) {
        self.freedBytes = max(0, freedBytes)
    }
}

public enum ModelDeleteError: Error, Equatable, Sendable {
    /// A download of this model is running right now. Pause it first.
    case downloadInProgress
    case couldNotRemove
}

public enum StudioVenvInspector {
    /// Checks which required Python packages are missing from a venv's site-packages directory
    /// without spawning a Python subprocess.
    public static func missingPackages(_ packages: [String], inVenv venvURL: URL) -> [String] {
        let fm = FileManager.default
        let libDir = venvURL.appendingPathComponent("lib", isDirectory: true)
        guard let pythonDirs = try? fm.contentsOfDirectory(atPath: libDir.path) else {
            return packages
        }
        var sitePackagesDirs: [URL] = []
        for entry in pythonDirs where entry.hasPrefix("python") {
            let sp = libDir
                .appendingPathComponent(entry, isDirectory: true)
                .appendingPathComponent("site-packages", isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: sp.path, isDirectory: &isDir), isDir.boolValue {
                sitePackagesDirs.append(sp)
            }
        }
        guard !sitePackagesDirs.isEmpty else { return packages }

        return packages.filter { pkg in
            let normalized = pkg.replacingOccurrences(of: "-", with: "_")
            for sp in sitePackagesDirs {
                let dirPath = sp.appendingPathComponent(normalized, isDirectory: true).path
                let pyFilePath = sp.appendingPathComponent("\(normalized).py", isDirectory: false).path
                if fm.fileExists(atPath: dirPath) || fm.fileExists(atPath: pyFilePath) {
                    return false
                }
            }
            return true
        }
    }
}
