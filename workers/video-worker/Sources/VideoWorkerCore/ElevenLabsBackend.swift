import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import StudioContract

public enum ElevenLabsError: Error, LocalizedError, Sendable {
    case missingAPIKey
    case invalidURL(String)
    case httpError(status: Int, body: String)
    case emptyAudio

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Missing ELEVENLABS_API_KEY. Save it in Studio Hub → Keys or export ELEVENLABS_API_KEY."
        case .invalidURL(let s):
            return "Invalid ElevenLabs URL: \(s)"
        case .httpError(let code, let body):
            return "ElevenLabs HTTP \(code): \(body.prefix(400))"
        case .emptyAudio:
            return "ElevenLabs returned empty audio data."
        }
    }
}

/// Pure-Swift ElevenLabs Text-to-Speech client (0 GB local GPU/RAM).
/// Calls `POST /v1/text-to-speech/{voice_id}?output_format=...` using `ELEVENLABS_API_KEY`
/// from environment or macOS Keychain.
public enum ElevenLabsClient {
    public static var baseURLString: String {
        if let custom = ProcessInfo.processInfo.environment["ELEVENLABS_BASE_URL"]?
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ ")),
           !custom.isEmpty {
            return custom
        }
        return "https://api.elevenlabs.io"
    }

    public static func resolveKey() throws -> String {
        guard let key = StudioKeychain.resolveSecret("ELEVENLABS_API_KEY"), !key.isEmpty else {
            throw ElevenLabsError.missingAPIKey
        }
        return key
    }

    public static func fileExtension(for outputFormat: String) -> String {
        let lower = outputFormat.lowercased()
        if lower.hasPrefix("pcm_") { return "pcm" }
        if lower.hasPrefix("ulaw_") || lower.hasPrefix("alaw_") { return "wav" }
        if lower.hasPrefix("opus_") { return "opus" }
        return "mp3"
    }

    public static func buildRequestBody(
        text: String,
        settings: AudioSettings,
        previousText: String? = nil,
        nextText: String? = nil
    ) -> [String: Any] {
        let voiceSettings: [String: Any]
        if settings.isElevenV4 {
            // Eleven v4 / v4 Turbo accept only stability and similarity_boost (no style/speed/speaker_boost).
            voiceSettings = [
                "stability": settings.stability,
                "similarity_boost": settings.similarityBoost
            ]
        } else {
            var full: [String: Any] = [
                "stability": settings.stability,
                "similarity_boost": settings.similarityBoost,
                "style": settings.style,
                "speed": settings.speed,
                "use_speaker_boost": settings.useSpeakerBoost
            ]
            // Eleven v3 accepts discrete stability tiers (0.0 / 0.5 / 1.0) cleanly.
            if settings.modelID.lowercased().hasPrefix("eleven_v3") {
                let s = settings.stability
                full["stability"] = (s < 0.25) ? 0.0 : (s < 0.75 ? 0.5 : 1.0)
            }
            voiceSettings = full
        }
        var body: [String: Any] = [
            "text": text,
            "model_id": settings.modelID,
            "voice_settings": voiceSettings
        ]
        if let prev = previousText?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
            body["previous_text"] = String(prev.suffix(500))
        }
        if let next = nextText?.trimmingCharacters(in: .whitespacesAndNewlines), !next.isEmpty {
            body["next_text"] = String(next.prefix(500))
        }
        return body
    }

    /// Synthesizes `text` into `destination` with up to 2 retries on 429/5xx/transient errors.
    public static func synthesize(
        text: String,
        settings: AudioSettings,
        previousText: String? = nil,
        nextText: String? = nil,
        to destination: URL,
        baseURLOverride: String? = nil,
        apiKeyOverride: String? = nil
    ) async throws {
        let key = try apiKeyOverride ?? resolveKey()
        let root = (baseURLOverride?.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))) ?? baseURLString
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        let encodedVoice = settings.voiceID.addingPercentEncoding(withAllowedCharacters: allowed) ?? settings.voiceID
        let encodedFmt = settings.outputFormat.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? settings.outputFormat
        let urlStr = "\(root)/v1/text-to-speech/\(encodedVoice)?output_format=\(encodedFmt)"
        guard let url = URL(string: urlStr) else {
            throw ElevenLabsError.invalidURL(urlStr)
        }

        let payload = buildRequestBody(text: text, settings: settings, previousText: previousText, nextText: nextText)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue(key, forHTTPHeaderField: "xi-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        var lastErr: Error?
        for attempt in 0...2 {
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let http = resp as? HTTPURLResponse
                let code = http?.statusCode ?? 0
                if (200...299).contains(code) {
                    guard !data.isEmpty else { throw ElevenLabsError.emptyAudio }
                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: destination, options: .atomic)
                    return
                }
                if (code == 429 || (500...599).contains(code)) && attempt < 2 {
                    let retryAfter = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                    let delaySec = min(30.0, retryAfter ?? Double((1 << attempt) * 2))
                    try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
                    continue
                }
                throw ElevenLabsError.httpError(status: code, body: String(data: data, encoding: .utf8) ?? "")
            } catch {
                lastErr = error
                if case ElevenLabsError.httpError(let c, _) = error, c != 429 && !(500...599).contains(c) {
                    throw error
                }
                if attempt == 2 { throw error }
                try? await Task.sleep(nanoseconds: UInt64((1 << attempt) * 2) * 1_000_000_000)
            }
        }
        throw lastErr ?? ElevenLabsError.emptyAudio
    }
}
