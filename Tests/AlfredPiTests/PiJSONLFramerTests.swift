import Foundation
import Testing
@testable import AlfredPiCore

@Suite("PiJSONLFramer")
struct PiJSONLFramerTests {
    @Test("Splits standard LF-delimited frames across chunked reads")
    func splitsChunkedFrames() {
        var framer = PiJSONLFramer()
        let chunk1 = Data("{\"type\":\"a\"}\n{\"type\":".utf8)
        let chunk2 = Data("\"b\"}\r\n{\"type\":\"c\"}".utf8)

        let f1 = framer.append(chunk1)
        #expect(f1.count == 1)
        #expect(String(decoding: f1[0], as: UTF8.self) == "{\"type\":\"a\"}")

        let f2 = framer.append(chunk2)
        #expect(f2.count == 1)
        #expect(String(decoding: f2[0], as: UTF8.self) == "{\"type\":\"b\"}")

        let trailing = framer.flush()
        #expect(trailing != nil)
        #expect(String(decoding: trailing!, as: UTF8.self) == "{\"type\":\"c\"}")
    }

    @Test("Does NOT split on Unicode U+2028 or U+2029 line/paragraph separators")
    func preservesUnicodeSeparatorsInsideJSON() throws {
        var framer = PiJSONLFramer()
        let line = "{\"type\":\"message_update\",\"text\":\"hello\u{2028}world\u{2029}done\"}\n"
        let frames = framer.append(Data(line.utf8))

        #expect(frames.count == 1)
        let record = try PiRPCRecord.parse(lineData: frames[0])
        guard case .event(let type, let payload) = record else {
            Issue.record("Expected event record")
            return
        }
        #expect(type == "message_update")
        #expect(payload["text"]?.stringValue == "hello\u{2028}world\u{2029}done")
    }

    @Test("Handles multi-byte UTF-8 split across chunk boundaries")
    func handlesSplitUTF8() {
        var framer = PiJSONLFramer()
        let full = Data("{\"emoji\":\"🚀✨\"}\n".utf8)
        let splitIndex = 12 // mid-emoji byte sequence
        let part1 = full.subdata(in: 0..<splitIndex)
        let part2 = full.subdata(in: splitIndex..<full.count)

        #expect(framer.append(part1).isEmpty)
        let frames = framer.append(part2)
        #expect(frames.count == 1)
        #expect(String(decoding: frames[0], as: UTF8.self) == "{\"emoji\":\"🚀✨\"}")
    }
}
