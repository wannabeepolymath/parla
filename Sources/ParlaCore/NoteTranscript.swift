import Foundation

/// One note's `transcript.json`: numbered, timed lines, each tied to the audio piece it came from.
/// Pure and store-free on purpose: iOS compiles this file without the meeting modules.
public struct NoteTranscript: Codable, Equatable, Sendable {
    public struct Line: Codable, Equatable, Sendable {
        public let id: Int          // 1-based, in time order
        public let track: Int       // 0 = microphone, 1 = application
        public let start: Int64     // ms from the start of the recording
        public let end: Int64
        public let text: String
        public let audio: String    // what the line plays from: chunk id (Mac) or chunk file name (phones)
        public let offset: Int64    // ms into that audio piece
        public init(id: Int, track: Int, start: Int64, end: Int64, text: String, audio: String, offset: Int64) {
            self.id = id; self.track = track; self.start = start; self.end = end; self.text = text; self.audio = audio; self.offset = offset
        }
    }
    public struct Gap: Codable, Equatable, Sendable {
        public let track: Int, start: Int64, end: Int64? // nil: something is missing and its length is unknown
        public let measured: Bool? // true: the clocks show nothing was captured here, so there is nothing to retry
        public init(track: Int, start: Int64, end: Int64?, measured: Bool? = nil) {
            self.track = track; self.start = start; self.end = end; self.measured = measured
        }
        /// `measured` is written only when true, so every other gap keeps the bytes it always had.
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(track, forKey: .track)
            try container.encode(start, forKey: .start)
            try container.encodeIfPresent(end, forKey: .end)
            if measured == true { try container.encode(true, forKey: .measured) }
        }
    }
    /// 10 ms units from the start of the chunk's samples.
    public struct Cue: Equatable, Sendable {
        public let start: Int64, end: Int64, text: String
        public init(start: Int64, end: Int64, text: String) { self.start = start; self.end = end; self.text = text }
    }
    public struct Chunk: Equatable, Sendable {
        public let audio: String, track: Int
        public let start: Int64, duration: Int64   // ms; on the Mac the placed start (NoteTimeline) and frames / 16
        public let text: String?    // nil: silent, or no result
        public let cues: [Cue]?     // nil: engine gave no timing
        public let lost: Bool       // capture lost it (stage .unavailable or .interrupted) or recognition failed
        public init(audio: String, track: Int, start: Int64, duration: Int64, text: String?, cues: [Cue]?, lost: Bool) {
            self.audio = audio; self.track = track; self.start = start; self.duration = duration
            self.text = text; self.cues = cues; self.lost = lost
        }
    }
    public static let maximumLines = 20_000
    public let lines: [Line], gaps: [Gap], approximate: Bool, speakers: [String]
    public init(lines: [Line], gaps: [Gap], approximate: Bool, speakers: [String]) {
        self.lines = lines; self.gaps = gaps; self.approximate = approximate; self.speakers = speakers
    }

    /// Rules 1 to 7 of lane 04.
    public static func build(chunks: [Chunk], speakers: [String], measuredGaps: [Gap], approximate: Bool) -> NoteTranscript {
        typealias Draft = (start: Int64, end: Int64, track: Int, text: String, audio: String, offset: Int64)
        var drafts: [Draft] = [], gaps: [Gap] = []
        for chunk in chunks {
            if chunk.lost { // rule 4
                gaps.append(.init(track: chunk.track, start: chunk.start, end: chunk.duration > 0 ? chunk.start + chunk.duration : nil))
            } else if let cues = chunk.cues, !cues.isEmpty { // rule 1
                drafts += cues.map { (chunk.start + $0.start * 10, chunk.start + $0.end * 10, chunk.track, $0.text, chunk.audio, $0.start * 10) }
            } else if let text = chunk.text { // rule 2; rule 3 is the silent chunk that matches nothing here
                drafts.append((chunk.start, chunk.start + chunk.duration, chunk.track, text, chunk.audio, 0))
            }
        }
        // Rule 5: trim, drop blanks, order by (start, track) and keep input order for ties, number from 1.
        let ordered = drafts.map { d -> Draft in var d = d; d.text = d.text.trimmingCharacters(in: .whitespacesAndNewlines); return d }
            .filter { !$0.text.isEmpty }.enumerated()
            .sorted { ($0.element.start, $0.element.track, $0.offset) < ($1.element.start, $1.element.track, $1.offset) }.map(\.element)
        let lines = ordered.prefix(maximumLines).enumerated().map {
            Line(id: $0.offset + 1, track: $0.element.track, start: $0.element.start, end: $0.element.end,
                 text: $0.element.text, audio: $0.element.audio, offset: $0.element.offset)
        }
        if ordered.count > maximumLines { gaps.append(.init(track: 0, start: lines.last?.end ?? 0, end: nil)) }
        // Rule 6.
        let allGaps = (gaps + measuredGaps).enumerated()
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        return NoteTranscript(lines: Array(lines), gaps: allGaps, approximate: approximate, speakers: speakers)
    }

    /// "[12:04] You: text" per line (rule 7: no speaker when `speakers` is empty), for copy and export.
    public var plainText: String {
        lines.map { line in
            let seconds = line.start / 1000
            let speaker = speakers.indices.contains(line.track) ? speakers[line.track] + ": " : ""
            return "[\(seconds / 60):\(String(format: "%02d", Int(seconds % 60)))] \(speaker)\(line.text)"
        }.joined(separator: "\n")
    }
}
