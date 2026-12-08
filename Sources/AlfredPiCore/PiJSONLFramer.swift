import Foundation

/// Strict LF (`0x0A`, `\n`) byte-level JSONL framer.
///
/// Pi's RPC protocol specifies `\n` as the sole record delimiter. Generic line readers
/// split on Unicode line/paragraph separators (`U+2028` / `U+2029`), which can legally
/// appear inside JSON strings and corrupt frames. This framer operates purely on UTF-8 bytes
/// and splits exclusively on `0x0A` (stripping a single optional trailing `0x0D`).
public struct PiJSONLFramer: Sendable {
    private var buffer = Data()

    public init() {}

    /// Appends raw bytes from a pipe or socket and returns all complete UTF-8 line frames.
    public mutating func append(_ chunk: Data) -> [Data] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)

        var frames: [Data] = []
        var searchStart = buffer.startIndex

        while let newlineIdx = buffer[searchStart...].firstIndex(of: 0x0A) {
            var lineEnd = newlineIdx
            if lineEnd > searchStart {
                let prevIdx = buffer.index(before: lineEnd)
                if buffer[prevIdx] == 0x0D {
                    lineEnd = prevIdx
                }
            }
            if lineEnd > searchStart {
                frames.append(Data(buffer[searchStart..<lineEnd]))
            }
            searchStart = buffer.index(after: newlineIdx)
        }

        if searchStart > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<searchStart)
        }

        return frames
    }

    /// Flushes any remaining trailing bytes (e.g., on EOF without trailing LF).
    public mutating func flush() -> Data? {
        guard !buffer.isEmpty else { return nil }
        var remaining = buffer
        buffer.removeAll(keepingCapacity: false)
        if remaining.last == 0x0D {
            remaining.removeLast()
        }
        return remaining.isEmpty ? nil : remaining
    }

    /// Encodes a JSON value into a single LF-terminated JSONL frame.
    public static func encodeLine<T: Encodable>(_ value: T, encoder: JSONEncoder = JSONEncoder()) throws -> Data {
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }
}
