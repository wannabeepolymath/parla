import XCTest
@testable import ParlaCore

final class NoteTranscriptTests: XCTestCase {
    private typealias T = NoteTranscript
    private func chunk(_ audio: String = "a", track: Int = 0, start: Int64 = 0, duration: Int64 = 30_000, text: String? = nil,
                       cues: [T.Cue]? = nil, lost: Bool = false) -> T.Chunk {
        T.Chunk(audio: audio, track: track, start: start, duration: duration, text: text, cues: cues, lost: lost)
    }
    private func build(_ chunks: [T.Chunk], speakers: [String] = [], gaps: [T.Gap] = []) -> T {
        T.build(chunks: chunks, speakers: speakers, measuredGaps: gaps, approximate: true)
    }

    func testCuesBecomeLinesWithChunkOffsets() {
        let t = build([chunk("c1", start: 30_000, text: "hello", cues: [.init(start: 250, end: 400, text: "hello")])])
        XCTAssertEqual(t.lines, [.init(id: 1, track: 0, start: 32_500, end: 34_000, text: "hello", audio: "c1", offset: 2_500)])
        XCTAssertTrue(t.gaps.isEmpty); XCTAssertTrue(t.approximate)
    }

    func testTextWithoutCuesSpansTheChunk() {
        let t = build([chunk("c1", start: 60_000, duration: 12_000, text: "whole chunk")])
        XCTAssertEqual(t.lines, [.init(id: 1, track: 0, start: 60_000, end: 72_000, text: "whole chunk", audio: "c1", offset: 0)])
    }

    func testTwoTracksInterleaveByStartThenTrack() {
        let t = build([
            chunk("app", track: 1, start: 0, text: "others first"),
            chunk("mic", track: 0, start: 0, text: "you", cues: [.init(start: 0, end: 100, text: "you first"), .init(start: 100, end: 200, text: "you later")]),
        ], speakers: ["You", "Others"])
        XCTAssertEqual(t.lines.map(\.id), [1, 2, 3])
        XCTAssertEqual(t.lines.map(\.text), ["you first", "others first", "you later"])
        XCTAssertEqual(t.lines.map(\.track), [0, 1, 0])
    }

    func testLostChunkBecomesGapAndNoLine() {
        let t = build([chunk("x", track: 1, start: 30_000, duration: 15_000, text: "never shown", lost: true)])
        XCTAssertTrue(t.lines.isEmpty)
        XCTAssertEqual(t.gaps, [.init(track: 1, start: 30_000, end: 45_000)])
    }

    func testLostChunkWithoutFramesHasOpenEndedGap() {
        let t = build([chunk("x", start: 90_000, duration: 0, lost: true)])
        XCTAssertEqual(t.gaps, [.init(track: 0, start: 90_000, end: nil)])
    }

    func testSilentChunkYieldsNothing() {
        let t = build([chunk("quiet")])
        XCTAssertTrue(t.lines.isEmpty); XCTAssertTrue(t.gaps.isEmpty)
    }

    func testWhitespaceCuesDropped() {
        let t = build([chunk(text: "kept", cues: [.init(start: 0, end: 10, text: " \n "), .init(start: 10, end: 20, text: "  kept  ")]),
                       chunk("b", start: 30_000, text: "\t")])
        XCTAssertEqual(t.lines.map(\.text), ["kept"]); XCTAssertEqual(t.lines.first?.id, 1)
    }

    func testLineCapAddsOpenGap() {
        let cues = (0..<(T.maximumLines + 5)).map { T.Cue(start: Int64($0) * 10, end: Int64($0) * 10 + 5, text: "line \($0)") }
        let t = build([chunk(text: "many", cues: cues)])
        XCTAssertEqual(t.lines.count, T.maximumLines)
        XCTAssertEqual(t.lines.last?.id, T.maximumLines)
        XCTAssertEqual(t.lines.last?.end, Int64(T.maximumLines - 1) * 100 + 50)
        XCTAssertEqual(t.gaps, [.init(track: 0, start: Int64(T.maximumLines - 1) * 100 + 50, end: nil)])
    }

    func testPlainTextFormat() {
        let cue = [T.Cue(start: 3_200, end: 3_400, text: "hello")]
        XCTAssertEqual(build([chunk(text: "hello", cues: cue)], speakers: ["You", "Others"]).plainText, "[0:32] You: hello")
        XCTAssertEqual(build([chunk(text: "hello", cues: cue)]).plainText, "[0:32] hello")
        XCTAssertEqual(build([chunk(start: 724_000, text: "later")]).plainText, "[12:04] later")
    }

    func testFixtureTranscriptCases() throws {
        struct Cue: Decodable { let start: Int64, end: Int64, text: String }
        struct Chunk: Decodable { let audio: String, track: Int, start: Int64, duration: Int64, text: String?, cues: [Cue]?, lost: Bool }
        struct Case: Decodable {
            let name: String, speakers: [String], approximate: Bool, measuredGaps: [T.Gap], chunks: [Chunk]
            let expected: T, plainText: String
        }
        struct Fixture: Decodable { let version: Int, transcriptCases: [Case] }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: root.appendingPathComponent("fixtures/notes-v1.json")))
        XCTAssertEqual(fixture.version, 1); XCTAssertFalse(fixture.transcriptCases.isEmpty)
        for c in fixture.transcriptCases {
            let built = T.build(chunks: c.chunks.map {
                T.Chunk(audio: $0.audio, track: $0.track, start: $0.start, duration: $0.duration, text: $0.text,
                        cues: $0.cues?.map { T.Cue(start: $0.start, end: $0.end, text: $0.text) }, lost: $0.lost)
            }, speakers: c.speakers, measuredGaps: c.measuredGaps, approximate: c.approximate)
            XCTAssertEqual(built, c.expected, c.name)
            XCTAssertEqual(built.plainText, c.plainText, c.name)
        }
    }

    func testOldTranscriptWithoutMeasuredReencodesUnchanged() throws {
        let bytes = Data(#"{"approximate":true,"gaps":[{"end":30000,"start":0,"track":0},{"start":30000,"track":1}],"lines":[],"speakers":[]}"#.utf8)
        let transcript = try JSONDecoder().decode(T.self, from: bytes)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(transcript), bytes)
    }

    func testGapWritesMeasuredOnlyWhenTrue() throws {
        let gap = T.Gap(track: 1, start: 500, end: 2_500, measured: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let bytes = try encoder.encode(gap)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), #"{"end":2500,"measured":true,"start":500,"track":1}"#)
        XCTAssertEqual(try JSONDecoder().decode(T.Gap.self, from: bytes).measured, true)
        let unmeasured = T.Gap(track: 1, start: 500, end: 2_500, measured: false)
        XCTAssertEqual(String(decoding: try encoder.encode(unmeasured), as: UTF8.self), #"{"end":2500,"start":500,"track":1}"#)
    }

    func testCodableRoundTrip() throws {
        let t = build([chunk("c1", text: "hi", cues: [.init(start: 0, end: 50, text: "hi")]),
                       chunk("c2", track: 1, start: 30_000, duration: 0, lost: true)],
                      speakers: ["You", "Others"], gaps: [.init(track: 0, start: 5, end: 9)])
        XCTAssertEqual(try JSONDecoder().decode(T.self, from: JSONEncoder().encode(t)), t)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(t)) as? [String: Any]).keys
        XCTAssertEqual(Set(keys), ["lines", "gaps", "approximate", "speakers"])
    }
}
