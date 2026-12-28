import Foundation

/// Return a content-free fallback reason only for changes we can identify.
/// Use the language latched at recognition, not the destination's profile.
func cleanupMeaningFailure(source: String, cleaned: String, language: String?) -> String? {
    guard source != cleaned else { return nil }
    let english = language == "en"

    func tokens(_ text: String) -> [String] {
        // WER folds "one hundred" but leaves "a hundred" as two words.
        let expanded = english ? text.replacingOccurrences(
            of: #"(?i)\ba\s+(?=hundred\b|thousand\b|million\b|billion\b)"#,
            with: "one ", options: .regularExpression) : text
        // Separate digits even in unspaced scripts and expressions like 2pm.
        let spaced = expanded.replacingOccurrences(
            of: #"(?<=\p{L})(?=\p{Nd})|(?<=\p{Nd})(?=\p{L})"#, with: " ", options: .regularExpression)
        return english ? Eval.werTokens(spaced) : spaced.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    // Keep both the parts and the joined value of adjacent numbers. A phone
    // number may be dictated digit by digit and grouped differently on output.
    func runs(_ words: [String]) -> [[String]] {
        var result: [[String]] = []
        var run: [String] = []
        for word in words {
            if let first = word.unicodeScalars.first, first.properties.generalCategory == .decimalNumber {
                run.append(word)
            } else if !run.isEmpty {
                result.append(run)
                run = []
            }
        }
        if !run.isEmpty { result.append(run) }
        return result
    }

    let before = tokens(source), after = tokens(cleaned)
    let spoken = runs(before)
    let values = Set(spoken.flatMap { $0 + [$0.joined()] })
    // Dropping a superseded number is fine. Never match a substring of a
    // single number, e.g. changing 15 to 5.
    for run in runs(after) where !values.contains(run.joined()) && !run.allSatisfy(values.contains) {
        return "cleanup changed a number"
    }

    // Bare "no" can introduce a correction. Presence, not count, lets a
    // repeated false start collapse and "don't" become "do not".
    func negated(_ words: [String]) -> Bool {
        words.contains { $0 == "not" || $0 == "never" || $0 == "cannot" || $0.hasSuffix("n't") }
    }
    if english && negated(before) != negated(after) { return "cleanup changed a negation" }
    return nil
}
