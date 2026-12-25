import Foundation

public struct ScultaResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var hasBooleanApproximate: Bool
    public var intersectingPairs: [String]
    public var disjointPairs: [String]

    public var isSuccess: Bool { exitCode == 0 && !hasBooleanApproximate }

    /// Concise error diagnostic extracted from `sculta --json` stdout (where strict errors are emitted)
    /// or stderr, falling back to `boolean_approximate` / exit status so repair prompts are never empty.
    public var errorSummary: String {
        if let data = stdout.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = obj["error"] as? String, !err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return err.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let errObj = obj["error"] as? [String: Any] {
                let msg = (errObj["message"] as? String) ?? (errObj["detail"] as? String) ?? (errObj["kind"] as? String)
                if let msg, !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let line = (errObj["line"] as? Int).map { " (line \($0))" } ?? ""
                    return msg.trimmingCharacters(in: .whitespacesAndNewlines) + line
                }
            }
            if let msg = obj["message"] as? String, !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return msg.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let errs = obj["errors"] as? [Any], !errs.isEmpty {
                let parts = errs.prefix(3).compactMap { item -> String? in
                    if let s = item as? String { return s }
                    if let d = item as? [String: Any] {
                        return (d["message"] as? String) ?? (d["error"] as? String)
                    }
                    return nil
                }
                if !parts.isEmpty { return parts.joined(separator: "; ") }
            }
            if let diags = obj["diagnostics"] as? [[String: Any]], !diags.isEmpty {
                let parts = diags.prefix(3).compactMap { $0["message"] as? String }
                if !parts.isEmpty { return parts.joined(separator: "; ") }
            }
        }
        let errTrim = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !errTrim.isEmpty {
            return String(errTrim.prefix(320))
        }
        let outTrim = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !outTrim.isEmpty {
            return String(outTrim.prefix(320))
        }
        if hasBooleanApproximate {
            return "Non-manifold / approximate boolean result (boolean_approximate=true); keep parts separate or overlap cuts cleanly."
        }
        return "exit \(exitCode)"
    }
}

public enum ScultaError: Error, LocalizedError, Sendable {
    case binaryNotFound
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "sculta CLI binary not found. Install pinned v0.4.7 via ./scripts/install-sculta.sh."
        case .executionFailed(let msg):
            return "sculta failed: \(msg)"
        }
    }
}

public struct ScultaRunner: Sendable {
    public let binaryURL: URL

    public init(binaryURL: URL) {
        self.binaryURL = binaryURL
    }

    public static func locate(explicitPath: String? = nil) throws -> ScultaRunner {
        let fm = FileManager.default
        if let explicitPath, fm.isExecutableFile(atPath: explicitPath) {
            return ScultaRunner(binaryURL: URL(fileURLWithPath: explicitPath))
        }
        let candidates = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/sculta").path,
            "/opt/homebrew/bin/sculta",
            "/usr/local/bin/sculta"
        ]
        for c in candidates where fm.isExecutableFile(atPath: c) {
            return ScultaRunner(binaryURL: URL(fileURLWithPath: c))
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let candidate = String(dir) + "/sculta"
                if fm.isExecutableFile(atPath: candidate) {
                    return ScultaRunner(binaryURL: URL(fileURLWithPath: candidate))
                }
            }
        }
        throw ScultaError.binaryNotFound
    }

    public func eval(
        code: String,
        outputMesh: URL? = nil,
        previewPNG: URL? = nil,
        previewSize: Int = 512,
        strict: Bool = true,
        critique: Bool = true
    ) throws -> ScultaResult {
        var args = ["eval", "--scene", "--json"]
        args.append(strict ? "--strict" : "--no-strict")
        if critique { args.append("--critique") }
        if let outputMesh {
            try FileManager.default.createDirectory(at: outputMesh.deletingLastPathComponent(), withIntermediateDirectories: true)
            args.append(contentsOf: ["--out", outputMesh.path])
        }
        if let previewPNG {
            try FileManager.default.createDirectory(at: previewPNG.deletingLastPathComponent(), withIntermediateDirectories: true)
            args.append(contentsOf: ["--render", previewPNG.path, "--size", String(previewSize), "--view", "iso"])
        }
        args.append("-")

        let (exitCode, stdout, stderr) = try run(arguments: args, stdin: code)
        var boolApprox = false
        var intersecting: [String] = []
        var disjoint: [String] = []

        if let data = stdout.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let approx = obj["boolean_approximate"] as? Bool {
                boolApprox = approx
            }
            if let contacts = obj["contacts"] as? [[String: Any]] {
                for c in contacts {
                    let kind = (c["kind"] as? String ?? c["status"] as? String ?? "").uppercased()
                    let a = c["a"] as? String ?? "?"
                    let b = c["b"] as? String ?? "?"
                    if kind == "INTERSECTING" { intersecting.append("\(a)<->\(b)") }
                    if kind == "DISJOINT" { disjoint.append("\(a)<->\(b)") }
                }
            }
        }

        return ScultaResult(
            exitCode: exitCode,
            stdout: stdout,
            stderr: stderr,
            hasBooleanApproximate: boolApprox,
            intersectingPairs: intersecting,
            disjointPairs: disjoint
        )
    }

    public func exportGBNF() throws -> String {
        let (code, stdout, stderr) = try run(arguments: ["spec", "--gbnf"], stdin: nil)
        guard code == 0, !stdout.isEmpty else {
            throw ScultaError.executionFailed(stderr.isEmpty ? "exit \(code)" : stderr)
        }
        return stdout
    }

    /// Installed version (for example "0.4.7"), or nil when the binary cannot be run.
    public func version() -> String? {
        guard let (code, stdout, _) = try? run(arguments: ["--version"], stdin: nil), code == 0 else { return nil }
        let text = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // "sculta 0.4.7" -> "0.4.7"
        return text.split(separator: " ").last.map(String.init) ?? text
    }

    private func run(arguments: [String], stdin: String?) throws -> (Int32, String, String) {
        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        if let stdin {
            let inPipe = Pipe()
            proc.standardInput = inPipe
            try proc.run()
            if let data = stdin.data(using: .utf8) {
                inPipe.fileHandleForWriting.write(data)
            }
            try? inPipe.fileHandleForWriting.close()
        } else {
            try proc.run()
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        return (
            proc.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
