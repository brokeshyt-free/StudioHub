import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import StudioContract

public enum CloudLLMError: Error, LocalizedError, Sendable {
    case missingAPIKey(envName: String, provider: String)
    case invalidEndpoint(String)
    case httpError(status: Int, body: String)
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let env, let provider):
            return "Missing \(env) for provider '\(provider)'. Save it in Studio Hub → Keys or export \(env)."
        case .invalidEndpoint(let url):
            return "Invalid LLM endpoint URL: '\(url)'."
        case .httpError(let status, let body):
            return "Cloud LLM HTTP \(status): \(body.prefix(400))"
        case .emptyResponse:
            return "Cloud LLM returned an empty response."
        }
    }
}

/// Pure-Swift HTTP LLM backend supporting OpenRouter, OpenAI, Gemini (OpenAI-compat),
/// Anthropic Messages API, and custom OpenAI-compatible local/remote servers (Ollama, LM Studio, vLLM, mlx_lm.server).
public struct OpenAICompatibleLLMBackend: LLMBackend {
    public let provider: String
    public let modelID: String
    public let apiKey: String?
    public let baseURL: String?
    public let maxRetries: Int

    public var identifier: String { "\(provider):\(modelID)" }

    public init(
        provider: String = "openrouter",
        modelID: String = "qwen/qwen3.5-plus",
        apiKey: String? = nil,
        baseURL: String? = nil,
        maxRetries: Int = 2
    ) {
        self.provider = provider.lowercased()
        self.modelID = modelID
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.maxRetries = max(0, maxRetries)
    }

    public static func resolvedEndpoint(provider: String, baseURL: String?) -> String {
        if let custom = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            let trimmed = custom.hasSuffix("/") ? String(custom.dropLast()) : custom
            if trimmed.hasSuffix("/chat/completions") || trimmed.hasSuffix("/messages") {
                return trimmed
            }
            return trimmed + (provider.lowercased() == "anthropic" ? "/messages" : "/chat/completions")
        }
        switch provider.lowercased() {
        case "anthropic":
            return "https://api.anthropic.com/v1/messages"
        case "openai":
            return "https://api.openai.com/v1/chat/completions"
        case "gemini", "google":
            return "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"
        case "server":
            return "http://localhost:11434/v1/chat/completions"
        default:
            return "https://openrouter.ai/api/v1/chat/completions"
        }
    }

    /// Returns `true` when `urlString` targets the local Mac (e.g. local Ollama / LM Studio / mlx_lm.server).
    public static func isLocalServerURL(_ urlString: String?) -> Bool {
        let trimmed = (urlString ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let candidate = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard let host = URL(string: candidate)?.host?.lowercased(), !host.isEmpty else {
            return false
        }
        return host == "localhost"
            || host == "127.0.0.1"
            || host == "::1"
            || host == "0.0.0.0"
            || host.hasSuffix(".local")
    }

    /// Builds a best-effort Ollama unload request (`keep_alive: 0`) so unified RAM is reclaimed before video rendering.
    public static func ollamaUnloadRequest(baseURL: String?, modelID: String) -> URLRequest? {
        guard isLocalServerURL(baseURL) else { return nil }
        let trimmed = (baseURL ?? "http://localhost:11434/v1").trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.isEmpty ? "http://localhost:11434/v1" : (trimmed.contains("://") ? trimmed : "http://\(trimmed)")
        guard var comps = URLComponents(string: raw), comps.host != nil else { return nil }
        comps.path = "/api/generate"
        comps.query = nil
        comps.fragment = nil
        guard let url = comps.url else { return nil }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": modelID,
            "prompt": "",
            "keep_alive": 0
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    /// Unloads the active model from a local Ollama server (`keep_alive: 0`); silently ignored by other servers.
    public func unloadLocalServerModel() async {
        guard provider == "server",
              let req = Self.ollamaUnloadRequest(baseURL: baseURL, modelID: modelID) else {
            return
        }
        _ = try? await URLSession.shared.data(for: req)
    }

    public func buildRequest(system: String, prompt: String, options: GenerationOptions) throws -> URLRequest {
        let isAnthropic = (provider == "anthropic")
        let isServer = (provider == "server")
        let envName = StudioModelCatalog.requiredEnvKey(forProvider: provider) ?? "OPENROUTER_API_KEY"
        let resolvedKey = apiKey ?? (isServer ? StudioKeychain.resolveSecret("OPENAI_API_KEY") : StudioKeychain.resolveSecret(envName))

        if !isServer && (resolvedKey == nil || resolvedKey!.isEmpty) {
            throw CloudLLMError.missingAPIKey(envName: envName, provider: provider)
        }

        let endpointStr = Self.resolvedEndpoint(provider: provider, baseURL: baseURL)
        guard let url = URL(string: endpointStr) else {
            throw CloudLLMError.invalidEndpoint(endpointStr)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = options.maxTokens > 4096 ? 300 : 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if isAnthropic {
            request.setValue(resolvedKey!, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            var body: [String: Any] = [
                "model": modelID,
                "max_tokens": options.maxTokens,
                "temperature": options.temperature,
                "messages": [["role": "user", "content": prompt]]
            ]
            if !system.isEmpty {
                body["system"] = system
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else {
            if let key = resolvedKey, !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            if provider == "openrouter" {
                request.setValue("https://github.com/brokeshyt-free/StudioHub", forHTTPHeaderField: "HTTP-Referer")
                request.setValue("Studio Suite", forHTTPHeaderField: "X-Title")
            }
            var messages: [[String: String]] = []
            if !system.isEmpty {
                messages.append(["role": "system", "content": system])
            }
            messages.append(["role": "user", "content": prompt])

            var body: [String: Any] = [
                "model": modelID,
                "messages": messages,
                "temperature": options.temperature,
                "max_tokens": options.maxTokens
            ]
            if let seed = options.seed {
                body["seed"] = seed
            }
            // Request JSON mode on the Shot-Compiler pass when structured constraints are enabled.
            if options.jsonSchema != nil || options.gbnfGrammar != nil {
                body["response_format"] = ["type": "json_object"]
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        return request
    }

    /// Builds a multimodal chat request attaching local PNG/JPEG images as base64 data blocks.
    public func buildMultimodalRequest(
        system: String,
        prompt: String,
        imageURLs: [URL],
        options: GenerationOptions,
        jsonMode: Bool = true
    ) throws -> URLRequest {
        let isAnthropic = (provider == "anthropic")
        let isServer = (provider == "server")
        let envName = StudioModelCatalog.requiredEnvKey(forProvider: provider) ?? "OPENROUTER_API_KEY"
        let resolvedKey = apiKey ?? (isServer ? StudioKeychain.resolveSecret("OPENAI_API_KEY") : StudioKeychain.resolveSecret(envName))

        if !isServer && (resolvedKey == nil || resolvedKey!.isEmpty) {
            throw CloudLLMError.missingAPIKey(envName: envName, provider: provider)
        }

        let endpointStr = Self.resolvedEndpoint(provider: provider, baseURL: baseURL)
        guard let url = URL(string: endpointStr) else {
            throw CloudLLMError.invalidEndpoint(endpointStr)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        func mimeType(for file: URL) -> String {
            let ext = file.pathExtension.lowercased()
            if ext == "jpg" || ext == "jpeg" { return "image/jpeg" }
            if ext == "webp" { return "image/webp" }
            return "image/png"
        }

        if isAnthropic {
            request.setValue(resolvedKey!, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            var contentBlocks: [[String: Any]] = []
            for imgURL in imageURLs {
                if let data = try? Data(contentsOf: imgURL), !data.isEmpty {
                    contentBlocks.append([
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": mimeType(for: imgURL),
                            "data": data.base64EncodedString()
                        ]
                    ])
                }
            }
            contentBlocks.append(["type": "text", "text": prompt])
            var body: [String: Any] = [
                "model": modelID,
                "max_tokens": options.maxTokens,
                "temperature": options.temperature,
                "messages": [["role": "user", "content": contentBlocks]]
            ]
            if !system.isEmpty { body["system"] = system }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else {
            if let key = resolvedKey, !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            if provider == "openrouter" {
                request.setValue("https://github.com/brokeshyt-free/StudioHub", forHTTPHeaderField: "HTTP-Referer")
                request.setValue("Studio Suite", forHTTPHeaderField: "X-Title")
            }
            var parts: [[String: Any]] = [["type": "text", "text": prompt]]
            for imgURL in imageURLs {
                if let data = try? Data(contentsOf: imgURL), !data.isEmpty {
                    let uri = "data:\(mimeType(for: imgURL));base64,\(data.base64EncodedString())"
                    parts.append(["type": "image_url", "image_url": ["url": uri]])
                }
            }
            var messages: [[String: Any]] = []
            if !system.isEmpty {
                messages.append(["role": "system", "content": system])
            }
            messages.append(["role": "user", "content": parts])
            var body: [String: Any] = [
                "model": modelID,
                "messages": messages,
                "temperature": options.temperature,
                "max_tokens": options.maxTokens
            ]
            if jsonMode {
                body["response_format"] = ["type": "json_object"]
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    public func generate(system: String, prompt: String, options: GenerationOptions) async throws -> String {
        let request = try buildRequest(system: system, prompt: prompt, options: options)
        return try await execute(request: request)
    }

    public func generateStreaming(
        system: String,
        prompt: String,
        options: GenerationOptions,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String {
        guard let onToken, provider != "anthropic" else {
            let output = try await generate(system: system, prompt: prompt, options: options)
            if !output.isEmpty { onToken?(output) }
            return output
        }
        #if canImport(Darwin)
        var req = try buildRequest(system: system, prompt: prompt, options: options)
        if let bodyData = req.httpBody,
           var bodyObj = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] {
            bodyObj["stream"] = true
            req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)
        }
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            let httpResp = response as? HTTPURLResponse
            let status = httpResp?.statusCode ?? 0
            guard (200...299).contains(status) else {
                // Fall back to standard retryable execute() on HTTP error so retries & error details stay consistent.
                let fallback = try await generate(system: system, prompt: prompt, options: options)
                if !fallback.isEmpty { onToken(fallback) }
                return fallback
            }
            var accumulated = ""
            var batch = ""
            for try await rawLine in bytes.lines {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("data:") else { continue }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let data = payload.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let delta = choices.first?["delta"] as? [String: Any],
                      let content = delta["content"] as? String,
                      !content.isEmpty else {
                    continue
                }
                accumulated += content
                batch += content
                if batch.count >= 20 || content.contains("\n") {
                    onToken(batch)
                    batch = ""
                }
            }
            if !batch.isEmpty {
                onToken(batch)
            }
            let trimmed = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        } catch {
            // Fall back cleanly to standard retryable non-streaming request if SSE fails.
        }
        #endif
        let fallback = try await generate(system: system, prompt: prompt, options: options)
        if !fallback.isEmpty { onToken(fallback) }
        return fallback
    }

    public func generateWithImages(
        system: String,
        prompt: String,
        imageURLs: [URL],
        options: GenerationOptions = GenerationOptions(temperature: 0.1, maxTokens: 1024),
        jsonMode: Bool = true
    ) async throws -> String {
        let request = try buildMultimodalRequest(system: system, prompt: prompt, imageURLs: imageURLs, options: options, jsonMode: jsonMode)
        return try await execute(request: request)
    }

    private func retryDelayNanoseconds(attempt: Int, response: HTTPURLResponse?) -> UInt64 {
        if let raw = response?.value(forHTTPHeaderField: "Retry-After"),
           let sec = Double(raw.trimmingCharacters(in: .whitespaces)),
           sec > 0 {
            return UInt64(min(sec, 60.0) * 1_000_000_000)
        }
        let mult = UInt64(1 << min(attempt, 6))
        return mult * 1_500_000_000
    }

    private func execute(request: URLRequest) async throws -> String {
        let isAnthropic = (provider == "anthropic")
        var lastError: Error = CloudLLMError.emptyResponse

        for attempt in 0...maxRetries {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let httpResp = response as? HTTPURLResponse
                let status = httpResp?.statusCode ?? 0
                if (429 == status || (500...599).contains(status)) && attempt < maxRetries {
                    let delayNs = retryDelayNanoseconds(attempt: attempt, response: httpResp)
                    fputs("[cloud] \(provider) HTTP \(status), retrying in \(String(format: "%.1f", Double(delayNs) / 1e9))s...\n", stderr)
                    try? await Task.sleep(nanoseconds: delayNs)
                    continue
                }
                guard (200...299).contains(status) else {
                    let bodyStr = String(data: data, encoding: .utf8) ?? ""
                    throw CloudLLMError.httpError(status: status, body: bodyStr)
                }

                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw CloudLLMError.emptyResponse
                }

                if let usage = json["usage"] as? [String: Any] {
                    let inTok = (usage["prompt_tokens"] as? Int) ?? (usage["input_tokens"] as? Int) ?? 0
                    let outTok = (usage["completion_tokens"] as? Int) ?? (usage["output_tokens"] as? Int) ?? 0
                    fputs("[cloud] \(provider) model=\(modelID) in=\(inTok) out=\(outTok)\n", stderr)
                }

                if isAnthropic {
                    if let blocks = json["content"] as? [[String: Any]],
                       let text = blocks.compactMap({ $0["text"] as? String }).first,
                       !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return text.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    throw CloudLLMError.emptyResponse
                }

                if let choices = json["choices"] as? [[String: Any]],
                   let msg = choices.first?["message"] as? [String: Any],
                   let content = msg["content"] as? String,
                   !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return content.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                throw CloudLLMError.emptyResponse
            } catch {
                lastError = error
                if attempt == maxRetries { throw error }
                if case CloudLLMError.httpError(let status, _) = error, status != 429 && !(500...599).contains(status) {
                    throw error
                }
                if case CloudLLMError.missingAPIKey = error { throw error }
                let delayNs = retryDelayNanoseconds(attempt: attempt, response: nil)
                try? await Task.sleep(nanoseconds: delayNs)
            }
        }
        throw lastError
    }
}
