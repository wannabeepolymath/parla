import Foundation

public enum VocabularyTransferError: LocalizedError {
    case invalid(String)
    public var errorDescription: String? {
        if case .invalid(let message) = self { return message }
        return nil
    }
}

/// Intentionally separate from Settings: no credentials, provider, or device fields.
public struct VocabularyDocument: Codable, Equatable, Sendable {
    public let format: String
    public let version: Int
    public var words: [String]
    public var snippets: [String: String]
    public var replacements: [LiteralReplacement]
    public static let maxFileBytes = 1_048_576
    public static let maxEntries = 10_000
    public static let maxTextBytes = 65_536

    public init(settings: Settings) {
        format = "parla-vocabulary"
        version = 1
        words = settings.dictionary
        snippets = settings.snippets
        replacements = settings.replacements
    }

    public var isEmpty: Bool { words.isEmpty && snippets.isEmpty && replacements.isEmpty }

    /// Read one extra byte so both import formats can detect an oversized file.
    public static func readImportData(from url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try file.read(upToCount: maxFileBytes + 1) ?? Data()
    }

    public static func wordListText(from url: URL) throws -> String {
        guard url.pathExtension.lowercased() == "txt" else {
            throw VocabularyTransferError.invalid("Choose a plain text file ending in .txt.")
        }
        let data = try readImportData(from: url)
        guard data.count <= maxFileBytes else { throw VocabularyTransferError.invalid("Choose a text file no larger than 1 MB.") }
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw VocabularyTransferError.invalid("Save the file as UTF-8 plain text and try again.")
        }
        return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= Self.maxFileBytes else { throw VocabularyTransferError.invalid("This file is too large (over 1 MB).") }
        return data
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxFileBytes else { throw VocabularyTransferError.invalid("This file is too large (over 1 MB).") }
        // Reject settings dumps and accidental extra fields rather than silently
        // accepting a credentials-bearing object as a vocabulary document.
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == Set(["format", "version", "words", "snippets", "replacements"]) else {
            throw VocabularyTransferError.invalid("This is a settings file. Choose an exported vocabulary file.")
        }
        if let rules = object["replacements"] as? [[String: Any]],
           rules.contains(where: { Set($0.keys) != Set(["source", "replacement"]) }) {
            throw VocabularyTransferError.invalid("This file isn’t a Parla vocabulary file.")
        }
        let document = try JSONDecoder().decode(Self.self, from: data)
        try document.validate()
        return document
    }

    private func validate() throws {
        guard format == "parla-vocabulary", version == 1 else {
            throw VocabularyTransferError.invalid("This file isn’t a Parla vocabulary file.")
        }
        guard words.count + snippets.count + replacements.count <= Self.maxEntries else {
            throw VocabularyTransferError.invalid("This file has more than 10,000 entries.")
        }
        if let word = words.first(where: { !Self.wordFits($0) }) {
            throw VocabularyTransferError.invalid("The word “\(Self.label(word))” is empty or too long.")
        }
        if let trigger = snippets.keys.sorted().first(where: { !Self.snippetFits(trigger: $0, expansion: snippets[$0]!) }) {
            throw VocabularyTransferError.invalid("The snippet “\(Self.label(trigger))” is empty or too long.")
        }
        if let rule = replacements.first(where: { !Self.replacementFits($0) }) {
            throw VocabularyTransferError.invalid("The replacement “\(Self.label(rule.source))” is empty or too long.")
        }
    }

    // Per-entry limits, shared by export, import and the Hub editors.
    public static func wordFits(_ word: String) -> Bool {
        !VocabularyHints.normalized(word).isEmpty && word.utf8.count <= VocabularyHints.maxHintBytes
    }
    public static func snippetFits(trigger: String, expansion: String) -> Bool {
        !trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && trigger.utf8.count <= VocabularyHints.maxHintBytes && expansion.utf8.count <= maxTextBytes
    }
    public static func replacementFits(_ rule: LiteralReplacement) -> Bool {
        !rule.source.isEmpty && rule.source.utf8.count <= VocabularyHints.maxHintBytes
            && rule.replacement.utf8.count <= maxTextBytes
    }
    private static func label(_ text: String) -> String { text.count > 24 ? text.prefix(24) + "…" : text }

    public func applying(to settings: Settings) -> Settings {
        var next = settings
        next.dictionary = words
        next.snippets = snippets
        next.replacements = replacements
        return next
    }
}

public enum VocabularyImportMode { case merge, replace }

public struct VocabularyImportPreview {
    public let incoming: VocabularyDocument
    public let original: VocabularyDocument
    public let duplicateWords: Int
    public var conflicts: Int { conflictKeys.count }
    public let conflictKeys: [String]

    public init(data: Data, settings: Settings) throws {
        var document = try VocabularyDocument.decode(data)
        var seen = Set<String>()
        let count = document.words.count
        document.words = document.words.map(VocabularyHints.normalized).filter { seen.insert(VocabularyHints.key($0)).inserted }
        duplicateWords = count - document.words.count
        let original = VocabularyDocument(settings: settings)
        self.original = original
        // One source per rule is unambiguous in the transfer UI. Duplicate source
        // rules in manually edited settings still have deterministic first-wins semantics.
        guard Set(document.replacements.map(\.source)).count == document.replacements.count else {
            throw VocabularyTransferError.invalid("This file has the same replacement twice.")
        }
        let words = Set(original.words.map(VocabularyHints.key))
        // Snippets collide when dictation hears them alike (Pipeline.snippetExpansion's key).
        var spoken = Set(original.snippets.keys.map(Eval.normalizeForWER))
        let rules = Dictionary(original.replacements.map { ($0.source, $0.replacement) }, uniquingKeysWith: { a, _ in a })
        conflictKeys = document.words.filter { words.contains(VocabularyHints.key($0)) }.map { "Word: " + $0 }
            // Includes snippets in this file that sound like an earlier one in it.
            + document.snippets.keys.sorted().filter { !spoken.insert(Eval.normalizeForWER($0)).inserted }.map { "Snippet: " + $0 }
            + document.replacements.filter { rules[$0.source] != nil }.map { "Replacement: " + $0.source }
        incoming = document
    }

    public static func newWords(_ incoming: [String], excluding existing: [String]) -> [String] {
        var seen = Set(existing.map(VocabularyHints.key))
        return incoming.filter { seen.insert(VocabularyHints.key($0)).inserted }
    }

    public func result(mode: VocabularyImportMode) -> VocabularyDocument {
        guard mode == .merge else { return incoming }
        var result = original
        result.words += Self.newWords(incoming.words, excluding: original.words)
        var spoken = Set(result.snippets.keys.map(Eval.normalizeForWER))
        for trigger in incoming.snippets.keys.sorted() where spoken.insert(Eval.normalizeForWER(trigger)).inserted {
            result.snippets[trigger] = incoming.snippets[trigger]
        }
        var sources = Set(result.replacements.map(\.source))
        result.replacements += incoming.replacements.filter { sources.insert($0.source).inserted }
        return result
    }
}
