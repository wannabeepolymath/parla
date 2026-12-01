import Foundation

/// Lane 15: review sheets a person fills, and the counting over them. Pure: no model, no files, no judgement.
public enum NoteEval {
    public static let arrangements = ["onDevice", "provider"]
    public static let minimumRecordings = 10

    public struct Stats: Codable, Equatable, Sendable {
        public let items, dropped, incompleteWindows, modelCalls: Int
        public let seconds: Double
        public let transcriptBytes: Int // UTF-8 bytes of the line texts, independent of JSON formatting
        public init(items: Int, dropped: Int, incompleteWindows: Int, modelCalls: Int, seconds: Double, transcriptBytes: Int) {
            self.items = items; self.dropped = dropped; self.incompleteWindows = incompleteWindows
            self.modelCalls = modelCalls; self.seconds = seconds; self.transcriptBytes = transcriptBytes
        }
    }

    /// The answers on one filled sheet.
    public struct Sheet: Equatable, Sendable {
        public var supported = 0, partly = 0, notSupported = 0, unfilledItems = 0
        public var covered = 0, notCovered = 0, unfilledReference = 0
        public init(supported: Int = 0, partly: Int = 0, notSupported: Int = 0, unfilledItems: Int = 0,
                    covered: Int = 0, notCovered: Int = 0, unfilledReference: Int = 0) {
            self.supported = supported; self.partly = partly; self.notSupported = notSupported; self.unfilledItems = unfilledItems
            self.covered = covered; self.notCovered = notCovered; self.unfilledReference = unfilledReference
        }
        static func + (a: Sheet, b: Sheet) -> Sheet {
            Sheet(supported: a.supported + b.supported, partly: a.partly + b.partly, notSupported: a.notSupported + b.notSupported,
                  unfilledItems: a.unfilledItems + b.unfilledItems, covered: a.covered + b.covered,
                  notCovered: a.notCovered + b.notCovered, unfilledReference: a.unfilledReference + b.unfilledReference)
        }
    }

    public struct Recording: Sendable {
        public let name: String, sheet: Sheet, stats: Stats
        public init(name: String, sheet: Sheet, stats: Stats) { self.name = name; self.sheet = sheet; self.stats = stats }
    }

    public struct InvalidSheet: Error, CustomStringConvertible {
        public let description: String
    }

    /// Non-blank lines of `reference.md`; headings skipped, a leading "- " or "* " removed.
    public static func referenceLines(_ markdown: String) -> [String] {
        markdown.split(whereSeparator: \.isNewline).compactMap { raw in
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") { return nil }
            if line.hasPrefix("- ") || line.hasPrefix("* ") { line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            return line.isEmpty ? nil : line
        }
    }

    public static func stats(document: NoteDocument, transcript: NoteTranscript, modelCalls: Int, seconds: Double) -> Stats {
        Stats(items: document.sections.reduce(0) { $0 + $1.items.count }, dropped: document.dropped,
              incompleteWindows: document.incompleteWindows.count, modelCalls: modelCalls, seconds: seconds,
              transcriptBytes: transcript.lines.reduce(0) { $0 + $1.text.utf8.count })
    }

    /// One row per item, then a block with one row per reference line. Judgement columns are left empty.
    public static func reviewSheet(document: NoteDocument, transcript: NoteTranscript, reference: [String]) -> String {
        let text = Dictionary(transcript.lines.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        var rows = [["section", "text", "cited", "supported", "comment"]]
        for section in document.sections {
            for item in section.items {
                let extra = [item.owner.map { "owner: \($0)" }, item.due.map { "due: \($0)" }].compactMap { $0 }
                let cited = item.lines.map { "L\($0): \(text[$0] ?? "")" }.joined(separator: "\n")
                rows.append([section.id, item.text + (extra.isEmpty ? "" : " (\(extra.joined(separator: ", ")))"), cited, "", ""])
            }
        }
        rows.append([])
        rows.append(["reference", "covered"])
        rows += reference.map { [$0, ""] }
        return rows.map { $0.map(quoted).joined(separator: ",") }.joined(separator: "\n") + "\n"
    }

    private static func quoted(_ field: String) -> String { "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    /// RFC 4180: quoted fields may hold commas, quotes ("") and newlines. Accepts CRLF from spreadsheet apps.
    static func rows(_ csv: String) throws -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = "", quoted = false, wasQuoted = false
        var chars = csv.replacingOccurrences(of: "\r\n", with: "\n").makeIterator(), pending: Character? = nil
        while let c = pending ?? chars.next() {
            pending = nil
            if quoted {
                if c == "\"" {
                    if let next = chars.next() { if next == "\"" { field.append("\"") } else { quoted = false; pending = next } }
                    else { quoted = false }
                } else { field.append(c) }
            } else if c == "\"", field.isEmpty, !wasQuoted { quoted = true; wasQuoted = true }
            else if c == "," { row.append(field); field = ""; wasQuoted = false }
            else if c == "\n" { row.append(field); rows.append(row); row = []; field = ""; wasQuoted = false }
            else { field.append(c) }
        }
        if quoted { throw InvalidSheet(description: "a quoted field is never closed") }
        if !field.isEmpty || !row.isEmpty || wasQuoted { row.append(field); rows.append(row) }
        return rows
    }

    /// Counts a filled sheet. Blank answers are unfilled; anything but yes / partly / no (or yes / no) is refused.
    public static func score(sheet csv: String) throws -> Sheet {
        var sheet = Sheet(), inReference = false
        for (index, row) in try rows(csv).enumerated() {
            if row.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) || index == 0 { continue }
            if row.first == "reference", row.count >= 2, row[1] == "covered" { inReference = true; continue }
            let answer = (row.count > (inReference ? 1 : 3) ? row[inReference ? 1 : 3] : "").trimmingCharacters(in: .whitespaces).lowercased()
            switch (inReference, answer) {
            case (false, ""): sheet.unfilledItems += 1
            case (false, "yes"): sheet.supported += 1
            case (false, "partly"): sheet.partly += 1
            case (false, "no"): sheet.notSupported += 1
            case (true, ""): sheet.unfilledReference += 1
            case (true, "yes"): sheet.covered += 1
            case (true, "no"): sheet.notCovered += 1
            default:
                throw InvalidSheet(description: "row \(index + 1): \"\(answer)\" is not \(inReference ? "yes or no" : "yes, partly or no")")
            }
        }
        return sheet
    }

    /// Lane 15 gates (a proposal, S5), judged only on ten or more recordings whose sheets are complete.
    public static func report(arrangement: String, recordings: [Recording]) -> String {
        let total = recordings.map(\.sheet).reduce(Sheet(), +)
        let judged = total.supported + total.partly + total.notSupported
        let referenced = total.covered + total.notCovered
        let incomplete = recordings.filter { $0.stats.incompleteWindows > 0 }.count
        func share(_ n: Int, _ d: Int) -> String { d == 0 ? "–" : String(format: "%.1f%%", Double(n) * 100 / Double(d)) }
        var out = ["\(arrangement) — \(recordings.count) recording\(recordings.count == 1 ? "" : "s")",
                   "  items: \(judged) judged, \(total.unfilledItems) unfilled",
                   "  supported \(share(total.supported, judged))  partly \(share(total.partly, judged))  not \(share(total.notSupported, judged))",
                   "  reference lines covered \(share(total.covered, referenced)) (\(total.covered) of \(referenced); \(total.unfilledReference) unfilled)",
                   "  recordings with an incomplete window: \(incomplete) of \(recordings.count)"]
        out += recordings.map { "  \($0.name): dropped \($0.stats.dropped), \(String(format: "%.1f", $0.stats.seconds)) s to notes" }
        let unfilled = total.unfilledItems + total.unfilledReference
        if recordings.count < minimumRecordings {
            out.append("  gates: not enough recordings (\(recordings.count) of \(minimumRecordings))")
        } else if unfilled > 0 {
            out.append("  gates: not judged: \(unfilled) rows unfilled")
        } else {
            // Integer comparisons: a share exactly at the limit must not flip on rounding.
            func gate(_ name: String, coverage: Int) -> String {
                let pass = total.supported * 100 >= 95 * judged && total.notSupported * 100 <= judged
                    && total.covered * 100 >= coverage * referenced && incomplete * 10 <= recordings.count
                return "  \(name): \(pass ? "pass" : "fail")"
            }
            out.append(gate("release notes", coverage: 80))
            if arrangement == "onDevice" { out.append(gate("on-device default", coverage: 70)) }
        }
        return out.joined(separator: "\n")
    }
}
