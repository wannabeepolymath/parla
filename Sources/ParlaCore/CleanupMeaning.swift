import Foundation

private let changedNumber = "cleanup changed a number"
private let changedNegation = "cleanup changed a negation"

extension HUDState {
    public func updateCleanupFailures(_ streak: inout (reason: String, count: Int)?) {
        if self == .done { streak = nil }
        guard case .rawFallback(let reason) = self, reason != changedNumber, reason != changedNegation else { return }
        streak = (reason, streak.flatMap { $0.reason == reason ? $0.count + 1 : nil } ?? 1)
    }
}

// These words make a digit comparison ambiguous. Never convert them into values.
private let numberWords = [
    "zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen",
    "twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million|billion",
    "first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth|thirteenth|fourteenth|fifteenth",
    "sixteenth|seventeenth|eighteenth|nineteenth|twentieth|thirtieth|fortieth|fiftieth|sixtieth|seventieth|eightieth|ninetieth|hundredth|thousandth",
    "oh|half|quarter|dozen|couple|pair|double|triple|twice|noon|midnight",
    "January|February|March|April|May|June|July|August|September|October|November|December"
].joined(separator: "|")

func cleanupMeaningFailure(source: String, cleaned: String, language: String?, localOutputs: [String] = []) -> String? {
    guard source != cleaned else { return nil }
    func contains(_ text: String, _ pattern: String) -> Bool {
        text.range(of: "\\b(?:\(pattern))\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }
    func values(_ text: String) -> [String] {
        text.matches(of: #/\p{Nd}+(?:[.,]\p{Nd}+)*/#).map { match in
            let digits = match.output.map { $0.wholeNumberValue.map(String.init) ?? "." }.joined(separator: "")
            var groups = digits.split(separator: ".")
            let fraction = groups.count > 1 && groups.last?.count != 3 ? groups.removeLast() : ""
            let integer = groups.joined(separator: "").drop { $0 == "0" }
            let last = fraction.lastIndex { $0 != "0" }
            return "\(integer).\(last.map { fraction[...$0] } ?? "")"
        }
    }
    let before = values(source)
    if !before.isEmpty {
        let body = cleaned.replacingOccurrences(of: #"(?m)^\p{Nd}+(?:[.,]\p{Nd}+)*[.)] "#, with: "", options: .regularExpression)
        let allowed = Set(localOutputs.flatMap(values))
        let after = values(body).filter { !allowed.contains($0) }
        // "5k" may become "5,000": a scale suffix makes the comparison ambiguous too.
        if before.count == after.count, before.sorted() != after.sorted(),
           source.range(of: #"\p{Nd}[kKmMbB]\b"#, options: .regularExpression) == nil,
           language != "en" || !contains(source, numberWords) { return changedNumber }
    }
    guard language == "en" else { return nil }
    let strong = #"not|\p{L}*n['’‘]t|dont|cant|wont|isnt|arent|wasnt|werent|doesnt|didnt|wouldnt|shouldnt|couldnt|havent|hasnt|hadnt|never|cannot"#
    let broad = strong + "|no|nah|nope|none|nothing|nobody|nowhere|neither|nor|without"
    if contains(cleaned, broad) { return contains(source, broad) ? nil : changedNegation }
    let correction = #"actually|sorry|scratch\W+that|i\W+mean|wait|rather|instead|correction"#
    return contains(source, strong) && !contains(source, correction) ? changedNegation : nil
}
