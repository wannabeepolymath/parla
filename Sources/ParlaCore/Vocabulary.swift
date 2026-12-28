import Foundation

#if os(macOS)
/// Likely names among the lines read from one window, best first.
public enum ScreenTerms {
    public static func select(_ lines: [String], known: (String) -> Bool) -> [String] {
        func humps(_ word: String) -> Int { zip(word, word.dropFirst()).filter { $0.isLowercase && $1.isUppercase }.count }
        var counts: [String: Int] = [:], order: [String] = []
        for chunk in lines.joined(separator: "\n").split(whereSeparator: \.isWhitespace) {
            guard !chunk.contains("…"), !chunk.contains("...") else { continue } // cut off by the window
            var word = chunk.replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .alphanumerics.inverted)
            if word.hasSuffix("'s") { word.removeLast(2) }
            guard DictionaryLearner.lengthRange.contains(word.count), DictionaryLearner.isWordlike(word),
                  word.first?.isUppercase == true, word != word.uppercased(), humps(word) <= 1 else { continue }
            if counts[word] == nil { order.append(word) }
            counts[word, default: 0] += 1
        }
        let ranked = order.filter { humps($0) == 1 || !known($0) }.enumerated().sorted {
            let a = counts[$0.element]!, b = counts[$1.element]!
            return a == b ? $0.offset < $1.offset : a > b
        }
        return Array(VocabularyHints.select(ranked.map(\.element), byteLimit: 256).prefix(20))
    }
}
#endif

/// The loaded model's prompt budget. Use it transiently; never store it.
public struct PromptBudget {
    public let capacity: Int              // whisper_n_text_ctx / 2 - 1
    public let count: (String) -> Int     // loaded model's tokenizer
    public init(capacity: Int, count: @escaping (String) -> Int) {
        self.capacity = capacity
        self.count = count
    }
}

/// Saved order is priority. UTF-8 bytes are the resource guard; with a
/// `PromptBudget`, the model's tokens decide which terms are retained.
public enum VocabularyHints {
    public static let maxHintBytes = 256
    public static let asrBytes = 2_048
    public static let cleanupBytes = 8_192

    public static func normalized(_ word: String) -> String {
        word.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Words recognition treats as the same term; `select` keeps only the first.
    public static func key(_ word: String) -> String { normalized(word).lowercased() }

    public static func select(_ words: [String], byteLimit: Int) -> [String] {
        var seen = Set<String>()
        var used = 0
        return words.compactMap { word in
            let word = normalized(word)
            guard !word.isEmpty, word.utf8.count <= maxHintBytes,
                  seen.insert(key(word)).inserted else { return nil }
            let cost = word.utf8.count + (used == 0 ? 0 : 2)
            guard used + cost <= byteLimit else { return nil }
            used += cost
            return word
        }
    }

    /// Byte admission, then token admission in priority order. A term that
    /// does not fit is skipped; later cheaper terms may still be admitted.
    // ponytail: recomputed per pass; memoize on (words, capacity) only if profiling shows it.
    public static func select(_ words: [String], budget: PromptBudget?) -> [String] {
        let candidates = select(words, byteLimit: asrBytes)
        guard let budget else { return candidates }
        var used = 0
        var selected: [String] = []
        for term in candidates {
            let cost = budget.count(selected.isEmpty ? term : ", " + term)
            if used + cost <= budget.capacity { selected.append(term); used += cost }
        }
        // Tokenization is not additive across the ", " boundaries.
        while !selected.isEmpty, budget.count(selected.joined(separator: ", ")) > budget.capacity { selected.removeLast() }
        return selected
    }

    public static func asrPrompt(_ words: [String], budget: PromptBudget? = nil) -> String? {
        let selected = select(words, budget: budget)
        return selected.isEmpty ? nil : selected.joined(separator: ", ")
    }
}

/// Exact, case-sensitive literals. Array order breaks equal-length ties.
public struct LiteralReplacement: Codable, Hashable, Sendable {
    public var source: String
    public var replacement: String
    public init(source: String = "", replacement: String = "") {
        self.source = source
        self.replacement = replacement
    }

    /// `snippets` expand in the same pass, so replacements never touch an
    /// expansion. Unlike replacements they ignore case and a trailing `.,!?;:`,
    /// and a Han, kana or Thai edge needs no word boundary (no spaces there).
    public static func apply(_ rules: [Self], snippets: [String: String] = [:], to text: String) -> String {
        // No bound for the existing ordinary policy.
        try! write(rules, snippets: snippets, to: text, maximumBytes: nil)
    }

    public static func boundedApply(_ rules: [Self], to text: String, maximumBytes: Int) throws -> String {
        try write(rules, snippets: [:], to: text, maximumBytes: maximumBytes)
    }

    /// Han, kana or Thai: scripts written without spaces between words.
    static func unspaced(_ text: String) -> Bool {
        text.range(of: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Thai}]"#, options: .regularExpression) != nil
    }

    private static func write(_ rules: [Self], snippets: [String: String], to text: String, maximumBytes: Int?) throws -> String {
        let triggers = snippets.sorted { $0.key < $1.key }.map { trigger, value in
            var source = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            while let last = source.last, ".,!?;:".contains(last) { source.removeLast() }
            return (source: source.trimmingCharacters(in: .whitespacesAndNewlines), replacement: value, snippet: true)
        }
        let ordered = (triggers + rules.map { (source: $0.source, replacement: $0.replacement, snippet: false) }).enumerated().filter { !$0.element.source.isEmpty }.sorted {
            let a = $0.element.source.count, b = $1.element.source.count
            return a == b ? $0.offset < $1.offset : a > b
        }.map(\.element)
        // Marks and connector punctuation are word constituents too (e.g. Hindi
        // vowel signs, decomposed accents, and identifier underscores).
        func isWord(_ character: Character) -> Bool {
            character.unicodeScalars.contains {
                CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
                    || $0.properties.generalCategory == .connectorPunctuation
            }
        }
        var result = "", bytes = 0
        func append(_ value: String) throws {
            if let maximumBytes {
                guard value.utf8.count <= maximumBytes - bytes else { throw CleanupError(description: "Too long to preview") }
            }
            bytes += value.utf8.count
            result += value
        }
        // Character by character, so a miss fails on its first differing character.
        func end(of rule: (source: String, replacement: String, snippet: Bool), at cursor: String.Index) -> String.Index? {
            var i = cursor
            for c in rule.source {
                guard i < text.endIndex, rule.snippet ? text[i].lowercased() == c.lowercased() : text[i] == c else { return nil }
                i = text.index(after: i)
            }
            return i
        }
        func bounded(_ edge: Character, snippet: Bool) -> Bool { isWord(edge) && !(snippet && unspaced(String(edge))) }
        var cursor = text.startIndex
        while cursor < text.endIndex {
            var found: (end: String.Index, replacement: String)?
            for rule in ordered {
                guard let end = end(of: rule, at: cursor) else { continue }
                let leftOK = !bounded(rule.source.first!, snippet: rule.snippet) || cursor == text.startIndex
                    || !isWord(text[text.index(before: cursor)])
                let rightOK = !bounded(rule.source.last!, snippet: rule.snippet) || end == text.endIndex || !isWord(text[end])
                if leftOK && rightOK { found = (end, rule.replacement); break }
            }
            if let found {
                try append(found.replacement)
                cursor = found.end
            } else {
                try append(String(text[cursor]))
                cursor = text.index(after: cursor)
            }
        }
        return result
    }
}

public enum LocalVocabulary {
    /// Snippets are locked, whole-utterance or mid-sentence: replacements never touch expansions.
    public static func finalize(_ text: String, settings: Settings) -> String {
        Pipeline.snippetExpansion(transcript: text, snippets: settings.snippets)
            ?? LiteralReplacement.apply(settings.replacements, snippets: settings.snippets, to: text)
    }
}
