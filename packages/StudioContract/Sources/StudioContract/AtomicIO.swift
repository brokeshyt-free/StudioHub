import Foundation

public enum AtomicIO {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            if let numeric = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: numeric)
            }
            let raw = try container.decode(String.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Self.parseFlexibleISO8601(raw) {
                return parsed
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected ISO-8601 date string, got '\(raw)'"
            )
        }
        return decoder
    }

    private static func parseFlexibleISO8601(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFrac.date(from: raw) { return d }

        let isoStd = ISO8601DateFormatter()
        isoStd.formatOptions = [.withInternetDateTime]
        if let d = isoStd.date(from: raw) { return d }

        let isoDate = ISO8601DateFormatter()
        isoDate.formatOptions = [.withFullDate]
        if let d = isoDate.date(from: raw) { return d }

        let fallback = DateFormatter()
        fallback.locale = Locale(identifier: "en_US_POSIX")
        fallback.timeZone = TimeZone(secondsFromGMT: 0)
        for fmt in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
            fallback.dateFormat = fmt
            if let d = fallback.date(from: raw) { return d }
        }
        return nil
    }

    /// Writes JSON to a sibling temporary file and atomically replaces `url`.
    public static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let data = try makeEncoder().encode(value)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        do {
            try data.write(to: tmp, options: [])
            if rename(tmp.path, url.path) != 0 {
                let code = errno
                try? fm.removeItem(at: tmp)
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(code),
                    userInfo: [NSLocalizedDescriptionKey: "rename(\(tmp.path) -> \(url.path)) failed: \(String(cString: strerror(code)))"]
                )
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }

    public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let data = try Data(contentsOf: url)
        return try makeDecoder().decode(type, from: data)
    }
}
