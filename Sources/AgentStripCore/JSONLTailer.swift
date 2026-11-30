import Foundation

/// Reads only the bytes appended to a file since the previous call.
/// An incomplete trailing line stays unread until its newline arrives.
public final class JSONLTailer {
    /// Bytes already read per file; saved so the next launch starts where this one stopped.
    public var offsets: [String: UInt64] = [:]
    private let chunkSize = 4 << 20

    public init() {}

    /// Returns complete new lines that contain at least one of `needles`.
    /// Matching runs on raw bytes, so lines that are skipped are never decoded; logs can be gigabytes.
    public func newLines(at path: String, containing needles: [String]) -> [Substring] {
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        var offset = offsets[path] ?? 0
        if size < offset { offset = 0 } // truncated or replaced
        guard size > offset else { return [] }
        try? handle.seek(toOffset: offset)

        let patterns = needles.map { Array($0.utf8) }
        var lines: [Substring] = []
        var pending = Data()
        var consumed = offset
        while true {
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            pending.append(chunk)
            guard let lastNewline = pending.lastIndex(of: 0x0A) else { continue }
            let completeCount = pending.distance(from: pending.startIndex, to: lastNewline) + 1
            consumed += UInt64(completeCount)
            pending.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let base = raw.baseAddress!
                var start = 0
                while start < completeCount {
                    let remaining = completeCount - start
                    let nl = memchr(base + start, 0x0A, remaining).map { UnsafeRawPointer($0) - base } ?? completeCount
                    let length = nl - start
                    if length > 0, patterns.contains(where: { p in
                        p.withUnsafeBytes { memmem(base + start, length, $0.baseAddress!, p.count) != nil }
                    }) {
                        let bytes = UnsafeRawBufferPointer(start: base + start, count: length)
                        lines.append(Substring(String(decoding: bytes, as: UTF8.self)))
                    }
                    start = nl + 1
                }
            }
            pending = Data(pending[pending.index(after: lastNewline)...])
        }
        offsets[path] = consumed
        return lines
    }

    public func forget(_ path: String) { offsets[path] = nil }
}

enum JSON {
    static func object(_ line: Substring) -> [String: Any]? {
        guard let data = line.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func object(file path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func int(_ value: Any?) -> Int {
        switch value {
        case let n as NSNumber: n.intValue
        case let s as String: Int(s) ?? 0
        default: 0
        }
    }

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber: n.doubleValue
        case let s as String: Double(s)
        default: nil
        }
    }
}

public enum ISODate {
    private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain = ISO8601DateFormatter()

    /// Accepts "…Z", "…+00:00", and any number of fractional digits.
    public static func parse(_ value: Any?) -> Date? {
        guard var s = value as? String, !s.isEmpty else { return nil }
        if let dot = s.firstIndex(of: ".") {
            var end = s.index(after: dot)
            while end < s.endIndex, s[end].isNumber { end = s.index(after: end) }
            let digits = s[s.index(after: dot)..<end]
            if digits.count > 3 {
                s.replaceSubrange(dot..<end, with: "." + digits.prefix(3))
            }
            return withFraction.date(from: s) ?? plain.date(from: s)
        }
        return plain.date(from: s)
    }
}

enum Files {
    static let fm = FileManager.default

    static func children(_ dir: String) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { !$0.hasPrefix(".") }.map { dir + "/" + $0 }
    }

    static func mtime(_ path: String) -> Date? {
        (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}
