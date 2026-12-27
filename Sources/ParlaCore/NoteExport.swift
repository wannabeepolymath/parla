import Foundation

/// Markdown for Copy and Export, plus the small text pieces the Notes page shares with it.
public enum NoteExport {
    /// Title, facts line, sections as `##`, then `## Transcript`. Every generated or user text is kept literal.
    public static func markdown(record: NoteRecord, document: NoteDocument?, transcript: NoteTranscript?,
                                timeZone: TimeZone = .current, device: String = "Mac") -> String {
        let plain = transcript.map { t in
            NoteTranscript(lines: t.lines.map { .init(id: $0.id, track: $0.track, start: $0.start, end: $0.end, text: literal($0.text),
                                                      audio: $0.audio, offset: $0.offset) },
                           gaps: t.gaps, approximate: t.approximate, speakers: t.speakers.map(literal)).plainText
        }
        return notes(record:record,document:document,transcript:transcript,timeZone:timeZone,device:device)
            + "\n## Transcript\n\n" + (plain ?? "") + "\n"
    }

    /// The notes part only: what Copy puts on the clipboard.
    public static func notes(record: NoteRecord, document: NoteDocument?, transcript: NoteTranscript?,
                             timeZone: TimeZone = .current, device: String = "Mac") -> String {
        var out = "# \(literal(record.title))\n\n" + [date(record.created,timeZone:timeZone),length(record.durationMs),
                                                       sources(record.sources),processed(document,device:device)]
            .compactMap { $0.map(literal) }.joined(separator:" · ") + "\n"
        let starts = Dictionary((transcript?.lines ?? []).map { ($0.id,$0.start) },uniquingKeysWith:{ a,_ in a })
        for section in visibleSections(document,starts:starts) {
            if let heading = section.heading,!heading.isEmpty { out += "\n## \(literal(heading))\n" }
            out += "\n" + section.items.map { item in
                let box = item.type == "task" ? (record.checked.contains(item.id) ? "[x] " : "[ ] ") : ""
                let extra = [item.owner,item.due].compactMap { $0 }.map(literal)
                let text = item.type == "quote" ? "“\(literal(item.text))”" : literal(item.text)
                return "- \(box)\(text)\(extra.isEmpty ? "" : " (\(extra.joined(separator:", ")))")\(start(item,starts).map { " [\(clock($0))]" } ?? "")"
            }.joined(separator:"\n") + "\n"
        }
        return out
    }

    /// One line of literal text: whitespace runs (newlines too) become one space, Markdown and HTML characters are
    /// backslash-escaped, and a leading block marker (`#`, `>`, `-`, `+`, `=`, `1.`) cannot start a block.
    public static func literal(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var out = "", digits = true
        for (index, c) in flat.enumerated() {
            if "\\`*_[]<>&|~".contains(c) || (index == 0 && "#>-+=".contains(c)) || (digits && index > 0 && ".)".contains(c)) {
                out.append("\\")
            }
            digits = digits && c.isASCII && c.isNumber
            out.append(c)
        }
        return out
    }

    /// Sections in kind order with their display heading (nil when the kind hides it). An item is kept only when every
    /// line it cites exists; a line citing nothing is kept only in edited notes, where a person added it. A section left
    /// with no items is omitted.
    public static func visibleSections(_ document: NoteDocument?, starts: [Int: Int64]) -> [(id: String, heading: String?, items: [NoteDocument.Item])] {
        guard let document else { return [] }
        let kind = NoteKind.named(document.kind)
        return document.sections.compactMap { section in
            let items = section.items.filter { (document.edited == true || !$0.lines.isEmpty) && $0.lines.allSatisfy { starts[$0] != nil } }
            guard !items.isEmpty else { return nil }
            let definition = kind?.sections.first { $0.id == section.id }
            return (section.id,definition.map { $0.showsHeading ? $0.heading : nil } ?? section.id,items)
        }
    }

    /// The start of the item's first cited line, in ms.
    public static func start(_ item: NoteDocument.Item, _ starts: [Int: Int64]) -> Int64? { item.lines.compactMap { starts[$0] }.min() }

    /// `m:ss`, the same clock as `NoteTranscript.plainText`.
    public static func clock(_ ms: Int64) -> String {
        let seconds = max(0,ms) / 1000
        return "\(seconds / 60):\(String(format:"%02d",Int(seconds % 60)))"
    }

    /// "38 sec", "42 min", "1 h 12 min".
    public static func length(_ ms: Int64) -> String {
        let seconds = max(0,ms) / 1000
        if seconds < 60 { return "\(seconds) sec" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    /// "Mic", "Zoom" or "Mic and Zoom".
    public static func sources(_ sources: [NoteRecord.Source]) -> String {
        let labels = sources.map { $0.kind == "microphone" ? "Mic" : $0.label }
        return labels.isEmpty ? "Mic" : labels.joined(separator:" and ")
    }

    /// Where the shown notes were written, from notes.json alone; nil without notes. No historical claim: a record's
    /// route is overwritten by later attempts, and notes.json does not record the provider, so it is never named.
    /// `device` names where on-device notes ran: "Mac" or "iPhone".
    public static func processed(_ document: NoteDocument?, device: String = "Mac") -> String? {
        document.map { ($0.route == "provider" ? "Notes written by your AI provider" : "Notes written on this \(device)") + ($0.edited == true ? ", edited by you" : "") }
    }

    /// "28 Nov 2026, 3:10 PM".
    public static func date(_ created: Int64, timeZone: TimeZone = .current) -> String {
        format(created,"d MMM yyyy, h:mm a",timeZone)
    }

    /// The title of a note processing left untitled: "Note, 28 Nov, 3:10 PM".
    public static func dateTitle(_ created: Int64, timeZone: TimeZone = .current) -> String {
        "Note, " + format(created,"d MMM, h:mm a",timeZone)
    }

    static func format(_ created: Int64, _ pattern: String, _ timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX"); formatter.timeZone = timeZone; formatter.dateFormat = pattern
        return formatter.string(from:Date(timeIntervalSince1970:Double(created) / 1_000_000_000))
    }
}
