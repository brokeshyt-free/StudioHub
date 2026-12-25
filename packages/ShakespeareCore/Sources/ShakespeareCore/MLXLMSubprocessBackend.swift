import Foundation
import StudioContract

/// Live MLX LLM backend running `scripts/mlx_generate.py --serve-jsonl` in a persistent
/// single-load worker session (loads weights once across beats, drafts, rewrites, chunks,
/// and `revise-all` shots, reclaiming 100% of Metal RAM on `shutdown()` / worker exit).
/// Falls back cleanly to single-shot `python -m mlx_lm generate` if the helper script is absent.
public final class MLXLMSubprocessBackend: LLMBackend, @unchecked Sendable {
    public let modelID: String
    public let pythonURL: URL
    public let hfHomeURL: URL
    public let appSupportRoot: URL
    public let antislopProfilePath: String?
    public let helperScriptURL: URL?
    public let memoryCapGB: Double
    public let usePersistentSession: Bool

    public var identifier: String { "mlx-lm:\(modelID)" }

    private let lock = NSLock()
    private var sessionProcess: Process?
    private var sessionIn: FileHandle?
    private var sessionOut: FileHandle?
    private var sessionScriptPath: String?

    public init(
        modelID: String = "mlx-community/Qwen3-30B-A3B-4bit-DWQ",
        pythonURL: URL = StudioPaths.defaultAppSupportRoot.appendingPathComponent("venvs/bench/bin/python"),
        hfHomeURL: URL = StudioPaths.defaultAppSupportRoot.appendingPathComponent("models/hf"),
        appSupportRoot: URL = StudioPaths.defaultAppSupportRoot,
        antislopProfilePath: String? = nil,
        helperScriptURL: URL? = nil,
        memoryCapGB: Double = 28.0,
        usePersistentSession: Bool = true
    ) {
        self.modelID = modelID
        self.pythonURL = pythonURL
        self.hfHomeURL = hfHomeURL
        self.appSupportRoot = appSupportRoot
        self.antislopProfilePath = antislopProfilePath
        self.helperScriptURL = helperScriptURL
        self.memoryCapGB = min(44.0, max(4.0, memoryCapGB))
        self.usePersistentSession = usePersistentSession
    }

    deinit {
        shutdown()
    }

    /// Cleanly terminates the persistent MLX subprocess so macOS reclaims 100% of Metal RAM.
    public func shutdown() {
        lock.lock()
        let proc = sessionProcess
        let inHandle = sessionIn
        sessionProcess = nil
        sessionIn = nil
        sessionOut = nil
        sessionScriptPath = nil
        lock.unlock()

        if let inHandle {
            if let bye = "{\"command\":\"shutdown\"}\n".data(using: .utf8) {
                try? inHandle.write(contentsOf: bye)
            }
            try? inHandle.close()
        }
        if let proc, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
    }

    public func generate(system: String, prompt: String, options: GenerationOptions) async throws -> String {
        try await generateStreaming(system: system, prompt: prompt, options: options, onToken: nil)
    }

    public func generateStreaming(
        system: String,
        prompt: String,
        options: GenerationOptions,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String {
        try await generateReply(system: system, prompt: prompt, options: options, onToken: onToken).text
    }

    public func generateReply(
        system: String,
        prompt: String,
        options: GenerationOptions,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> LLMReply {
        guard FileManager.default.isExecutableFile(atPath: pythonURL.path) else {
            throw NSError(
                domain: "ShakespeareCore",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "mlx-lm python not found at \(pythonURL.path). Run ./scripts/setup-mac.sh first."]
            )
        }

        if let script = locateHelperScript() {
            if usePersistentSession {
                return try runViaPersistentSession(script: script, system: system, prompt: prompt, options: options, onToken: onToken)
            }
            let out = try runViaHelper(script: script, system: system, prompt: prompt, options: options)
            if !out.text.isEmpty { onToken?(out.text) }
            return out
        }
        let out = try runFallbackCLI(system: system, prompt: prompt, options: options)
        if !out.isEmpty { onToken?(out) }
        return LLMReply(text: out, finishReason: .unknown)
    }

    /// Installed versions of the Python libraries behind this backend (used in failure reports).
    /// Returns an empty dictionary when the runtime or helper script is missing.
    public func libraryVersions() -> [String: String] {
        guard FileManager.default.isExecutableFile(atPath: pythonURL.path),
              let script = locateHelperScript() else {
            return [:]
        }
        let proc = Process()
        proc.executableURL = pythonURL
        proc.arguments = [script.path, "--versions"]
        var env = ProcessInfo.processInfo.environment
        env["HF_HOME"] = hfHomeURL.path
        proc.environment = env
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        do {
            try proc.run()
        } catch {
            return [:]
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var out: [String: String] = [:]
        for (key, value) in json {
            out[key] = "\(value)"
        }
        return out
    }

    /// Builds a reply from the fields `mlx_generate.py` attaches to its final JSONL line.
    static func makeReply(text: String, fields: [String: Any]) -> LLMReply {
        let reason = (fields["finish_reason"] as? String).flatMap(LLMFinishReason.init(rawValue:)) ?? .unknown
        return LLMReply(
            text: text,
            finishReason: reason,
            completionTokens: fields["completion_tokens"] as? Int,
            blankRunChars: (fields["blank_run_chars"] as? Int) ?? 0
        )
    }

    private func locateHelperScript() -> URL? {
        let fm = FileManager.default
        if let helperScriptURL, fm.isReadableFile(atPath: helperScriptURL.path) {
            return helperScriptURL
        }
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let candidates = [
            exeDir.appendingPathComponent("mlx_generate.py"),
            appSupportRoot.appendingPathComponent("scripts/mlx_generate.py"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("scripts/mlx_generate.py")
        ]
        return candidates.first { fm.isReadableFile(atPath: $0.path) }
    }

    public func buildPayload(
        system: String,
        prompt: String,
        options: GenerationOptions,
        stream: Bool = false
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "model": modelID,
            "system": system,
            "prompt": prompt,
            "temperature": options.temperature,
            "max_tokens": options.maxTokens,
            "max_context_tokens": options.maxContextTokens,
            "quantized_kv_start": options.quantizedKVStart,
            "dry_multiplier": options.dryMultiplier,
            "dry_base": options.dryBase,
            "dry_allowed_length": options.dryAllowedLength,
            "antislop_enabled": options.antislopEnabled,
            "memory_cap_gb": memoryCapGB
        ]
        if stream { payload["stream"] = true }
        if let kvBits = options.kvBits { payload["kv_bits"] = kvBits }
        if let seed = options.seed { payload["seed"] = seed }
        if let schema = options.jsonSchema { payload["json_schema"] = schema }
        if let gbnf = options.gbnfGrammar { payload["gbnf_grammar"] = gbnf }
        if let lora = options.loraAdapterPath { payload["lora_adapter_path"] = lora }
        if let profile = antislopProfilePath { payload["antislop_profile_path"] = profile }
        if let cacheKey = options.promptCacheKey, !cacheKey.isEmpty {
            let safe = cacheKey.map { ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" }
            let cacheURL = appSupportRoot
                .appendingPathComponent("prompt_cache", isDirectory: true)
                .appendingPathComponent("\(String(safe)).safetensors")
            payload["prompt_cache_path"] = cacheURL.path
        }
        return payload
    }

    private func ensureSessionLocked(script: URL) throws -> (FileHandle, FileHandle) {
        if let proc = sessionProcess, proc.isRunning,
           let inH = sessionIn, let outH = sessionOut,
           sessionScriptPath == script.path {
            return (inH, outH)
        }
        if let old = sessionProcess, old.isRunning {
            old.terminate()
            old.waitUntilExit()
        }
        let proc = Process()
        proc.executableURL = pythonURL
        proc.arguments = [script.path, "--serve-jsonl"]
        var env = ProcessInfo.processInfo.environment
        env["HF_HOME"] = hfHomeURL.path
        env["MLX_LM_CACHE_LIMIT"] = "0"
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.standardError
        try proc.run()

        self.sessionProcess = proc
        self.sessionIn = inPipe.fileHandleForWriting
        self.sessionOut = outPipe.fileHandleForReading
        self.sessionScriptPath = script.path
        return (inPipe.fileHandleForWriting, outPipe.fileHandleForReading)
    }

    private static func readLine(from handle: FileHandle) -> Data? {
        var line = Data()
        while true {
            let chunk = (try? handle.read(upToCount: 1)) ?? Data()
            if chunk.isEmpty {
                return line.isEmpty ? nil : line
            }
            if chunk[0] == 0x0A { // '\n'
                return line
            }
            line.append(chunk)
        }
    }

    private func runViaPersistentSession(
        script: URL,
        system: String,
        prompt: String,
        options: GenerationOptions,
        onToken: (@Sendable (String) -> Void)? = nil
    ) throws -> LLMReply {
        let payload = buildPayload(system: system, prompt: prompt, options: options, stream: onToken != nil)
        var reqData = try JSONSerialization.data(withJSONObject: payload, options: [])
        reqData.append(0x0A)

        lock.lock()
        defer { lock.unlock() }

        let (inH, outH) = try ensureSessionLocked(script: script)
        try inH.write(contentsOf: reqData)

        var emittedAnyDelta = false
        while true {
            guard let replyData = Self.readLine(from: outH),
                  let json = try? JSONSerialization.jsonObject(with: replyData) as? [String: Any] else {
                // Session crashed mid-call; tear down and fall back cleanly to single-shot.
                if let proc = sessionProcess, proc.isRunning { proc.terminate() }
                sessionProcess = nil
                sessionIn = nil
                sessionOut = nil
                let fallback = try runViaHelper(script: script, system: system, prompt: prompt, options: options)
                if !emittedAnyDelta, !fallback.text.isEmpty { onToken?(fallback.text) }
                return fallback
            }
            if (json["ok"] as? Bool) == true {
                if let delta = json["delta"] as? String {
                    if !delta.isEmpty {
                        emittedAnyDelta = true
                        onToken?(delta)
                    }
                    continue
                }
                if let text = json["text"] as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !emittedAnyDelta, !trimmed.isEmpty {
                        onToken?(trimmed)
                    }
                    return Self.makeReply(text: trimmed, fields: json)
                }
            }
            let errMsg = (json["error"] as? String) ?? "Unknown mlx_generate.py session error"
            throw NSError(domain: "ShakespeareCore", code: 2, userInfo: [NSLocalizedDescriptionKey: "mlx_generate.py session failed: \(errMsg)"])
        }
    }

    /// Splits the helper's stderr into the text to show the user and the `[finish] {...}` line
    /// that one-shot mode prints to say how the reply ended.
    static func splitFinishLine(fromStderr stderr: String) -> (visible: String, fields: [String: Any]) {
        var fields: [String: Any] = [:]
        var kept: [Substring] = []
        for line in stderr.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[finish] "),
               let data = String(trimmed.dropFirst("[finish] ".count)).data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                fields = parsed
            } else {
                kept.append(line)
            }
        }
        return (kept.joined(separator: "\n"), fields)
    }

    private func runViaHelper(script: URL, system: String, prompt: String, options: GenerationOptions) throws -> LLMReply {
        let payload = buildPayload(system: system, prompt: prompt, options: options)
        let reqData = try JSONSerialization.data(withJSONObject: payload, options: [])
        let proc = Process()
        proc.executableURL = pythonURL
        proc.arguments = [script.path]
        var env = ProcessInfo.processInfo.environment
        env["HF_HOME"] = hfHomeURL.path
        env["MLX_LM_CACHE_LIMIT"] = "0"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        inPipe.fileHandleForWriting.write(reqData)
        try? inPipe.fileHandleForWriting.close()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let rawStderr = String(data: errData, encoding: .utf8) ?? ""
        let (stderr, finishFields) = Self.splitFinishLine(fromStderr: rawStderr)
        if !stderr.isEmpty, let visible = stderr.data(using: .utf8) {
            FileHandle.standardError.write(visible)
        }
        guard proc.terminationStatus == 0 else {
            throw NSError(
                domain: "ShakespeareCore",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "mlx_generate.py failed (exit \(proc.terminationStatus)): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"]
            )
        }
        return Self.makeReply(text: stdout.trimmingCharacters(in: .whitespacesAndNewlines), fields: finishFields)
    }

    public func buildFallbackCLIArguments(system: String, prompt: String, options: GenerationOptions) -> [String] {
        let combinedPrompt = "\(system)\n\n\(prompt)"
        var args = [
            "-m", "mlx_lm", "generate",
            "--model", modelID,
            "--prompt", combinedPrompt,
            "--max-tokens", String(options.maxTokens),
            "--temp", String(format: "%.2f", options.temperature),
            "--verbose", "false"
        ]
        if let kvBits = options.kvBits, kvBits > 0 {
            // Omit --max-kv-size when kv_bits is enabled to avoid RotatingKVCache Quantization NYI.
            args.append(contentsOf: [
                "--kv-bits", String(kvBits),
                "--quantized-kv-start", String(options.quantizedKVStart)
            ])
        } else {
            args.append(contentsOf: ["--max-kv-size", String(options.maxContextTokens)])
        }
        if let seed = options.seed {
            args.append(contentsOf: ["--seed", String(seed)])
        }
        if let lora = options.loraAdapterPath, !lora.isEmpty {
            args.append(contentsOf: ["--adapter-path", lora])
        }
        return args
    }

    private func runFallbackCLI(system: String, prompt: String, options: GenerationOptions) throws -> String {
        let args = buildFallbackCLIArguments(system: system, prompt: prompt, options: options)

        let proc = Process()
        proc.executableURL = pythonURL
        proc.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["HF_HOME"] = hfHomeURL.path
        env["MLX_LM_CACHE_LIMIT"] = "0"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""
        guard proc.terminationStatus == 0 else {
            throw NSError(
                domain: "ShakespeareCore",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "mlx_lm failed (exit \(proc.terminationStatus)): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"]
            )
        }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
