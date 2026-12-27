import CryptoKit
import Foundation

/// One note's `notes.json`: sections of short items, each citing the transcript lines it came from.
/// Pure and store-free on purpose: iOS compiles this file without the meeting modules.
public struct NoteDocument: Codable, Equatable, Sendable {
    public struct Item: Codable, Equatable, Sendable {
        public let id: String            // first 16 hex of SHA-256 over "\(type)\n\(text)"
        public let type: String          // "point" | "task" | "quote" | "question" | "prose"
        public let text: String
        public let owner: String?
        public let due: String?
        public let lines: [Int]
        public init(type: String, text: String, owner: String?, due: String?, lines: [Int]) {
            self.id = Self.id(type: type, text: text)
            self.type = type; self.text = text; self.owner = owner; self.due = due; self.lines = lines
        }
        public static func id(type: String, text: String) -> String {
            SHA256.hash(data: Data("\(type)\n\(text)".utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        }
        // Explicit so a missing owner or due is written as null: the shared shape names every field.
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id); try c.encode(type, forKey: .type); try c.encode(text, forKey: .text)
            try c.encode(owner, forKey: .owner); try c.encode(due, forKey: .due); try c.encode(lines, forKey: .lines)
        }
    }
    public struct Section: Codable, Equatable, Sendable {
        public let id: String; public let items: [Item]
        public init(id: String, items: [Item]) { self.id = id; self.items = items }
    }
    public struct MissingWindow: Codable, Equatable, Sendable {
        public let start: Int64; public let end: Int64 // ms
        public init(start: Int64, end: Int64) { self.start = start; self.end = end }
    }
    public let kind: String, title: String, sections: [Section]
    public let route: String, model: String, generatedAt: Int64 // wall clock, nanoseconds since 1970, like NoteRecord.created
    public let dropped: Int, incompleteWindows: [MissingWindow]
    public let edited: Bool? // true once a person saved their own wording; otherwise nil
    public init(kind: String, title: String, sections: [Section], route: String, model: String, generatedAt: Int64,
                dropped: Int, incompleteWindows: [MissingWindow], edited: Bool? = nil) {
        self.kind = kind; self.title = title; self.sections = sections; self.route = route; self.model = model
        self.generatedAt = generatedAt; self.dropped = dropped; self.incompleteWindows = incompleteWindows
        self.edited = edited
    }
    // Explicit so notes nobody edited keep exactly the shared keys: `edited` is written only when true.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind); try c.encode(title, forKey: .title); try c.encode(sections, forKey: .sections)
        try c.encode(route, forKey: .route); try c.encode(model, forKey: .model); try c.encode(generatedAt, forKey: .generatedAt)
        try c.encode(dropped, forKey: .dropped); try c.encode(incompleteWindows, forKey: .incompleteWindows)
        if edited == true { try c.encode(true, forKey: .edited) }
    }
}
