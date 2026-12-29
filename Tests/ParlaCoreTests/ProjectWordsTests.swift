import XCTest
@testable import ParlaCore

final class ProjectWordsTests: XCTestCase {
    func testFileStemsAndDeclarations() {
        let names = ProjectWords.names(in: [
            ("TextRules.swift", "class HubModel {}\nfunc audioWorthTranscribing() {}"),
            ("index.ts", "export const useDictationStore = create()"),
            ("main.py", "def parse_wav_header(data): pass")
        ])
        XCTAssertEqual(names, ["HubModel", "TextRules", "audioWorthTranscribing", "parse_wav_header", "useDictationStore"])
    }

    func testLanguageFamiliesUseTheirOwnKeywords() {
        let names = ProjectWords.names(in: [
            ("main.kt", "fun readAudio() {}"),
            ("main.go", "type AudioFrame struct {}"),
            ("main.rs", "pub fn decode_pcm() {}"),
            ("main.tsx", "interface DictationProps {}"),
            ("main.jsx", "function DictationButton() {}"),
            ("main.js", "const pcm16 = 1"),
            ("main.py", "func wrongKeyword()")
        ])
        XCTAssertEqual(names, ["AudioFrame", "DictationButton", "DictationProps", "decode_pcm", "pcm16", "readAudio"])
    }

    func testDropsPlainShortPrivateAndLongNames() {
        let longest = "read" + String(repeating: "X", count: 36)
        let tooLong = longest + String(repeating: "x", count: 20)
        let names = ProjectWords.names(in: [
            ("index.swift", "func main() {}\nclass utils {}\nfunc value() {}\nfunc aBc() {}"),
            ("1234.swift", "class _HiddenName {}\nclass \(tooLong) {}\nclass \(longest) {}"),
            ("test.ts", "const wav2 = 0")
        ])
        XCTAssertEqual(names, [longest, "wav2"])
    }

    func testScanSkipsDependenciesHiddenPathsLinksUnsupportedAndOversizedFiles() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("project-words-\(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let project = root.appendingPathComponent("project")
        func write(_ path: String, _ text: String) throws {
            let file = root.appendingPathComponent(path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        for directory in ["node_modules", ".hidden", ".build", "build", "dist", "DerivedData", "Pods", "vendor", "target", ".git"] {
            try write("project/\(directory)/SkipMe.swift", "class IgnoredName {}")
        }
        try write("project/.hidden.py", "def hidden_name(): pass")
        try write("project/ConfigFile.json", "class JsonName {}")
        try write("outside/LinkedSource.swift", "class LinkedName {}")
        try manager.createSymbolicLink(at: project.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("outside"))
        try manager.createSymbolicLink(at: project.appendingPathComponent("link.swift"), withDestinationURL: root.appendingPathComponent("outside/LinkedSource.swift"))
        let boundary = "class AudioInput {}".padding(toLength: 512 * 1024, withPad: " ", startingAt: 0)
        try write("project/src/AudioSource.swift", boundary)
        try write("project/TooLarge.swift", " " + boundary.replacingOccurrences(of: "AudioInput", with: "OtherInput"))
        XCTAssertEqual(ProjectWords.scan(project), ["AudioInput", "AudioSource"])
        XCTAssertEqual(ProjectWords.scan(project.appendingPathComponent("link")), [])
    }

    func testRankingCountsStemsAndDeclarationsBreaksTiesAlphabeticallyAndCapsAtForty() {
        let extras = (10...59).map { "class Term\($0) {}" }.joined(separator: "\n")
        let files = [
            ("TwiceSeen.swift", "class OftenSeen {}\nclass BetaTerm {}\n\(extras)"),
            ("other.swift", "class OftenSeen {}\nclass TwiceSeen {}"),
            ("main.swift", "class OftenSeen {}\nclass AlphaTerm {}")
        ]
        let names = ProjectWords.names(in: files)
        XCTAssertEqual(names.count, 40)
        XCTAssertEqual(Array(names.prefix(4)), ["OftenSeen", "TwiceSeen", "AlphaTerm", "BetaTerm"])
        XCTAssertEqual(names.last, "Term45")
        XCTAssertEqual(ProjectWords.names(in: files), names)
        XCTAssertEqual(ProjectWords.names(in: files.reversed()), names)
    }

    func testNamesUsedMoreOftenComeFirst() {
        let names = ProjectWords.names(in: [
            ("main.swift", "class AlphaStore {}\nclass ZetaQueue {}"),
            ("other.swift", "let queue = ZetaQueue()\nfunc drain(_ queue: ZetaQueue) {}")
        ])
        XCTAssertEqual(names, ["ZetaQueue", "AlphaStore"])
    }

    func testAppendingRespectsExistingProfileSpellings() {
        var profile = DictationProfile()
        profile.dictionary = [" hubmodel ", "Parla"]
        let names = ProjectWords.names(in: [("HubModel.swift", "func audioWorthTranscribing() {}")])
        profile.dictionary += VocabularyImportPreview.newWords(names, excluding: profile.dictionary)
        XCTAssertEqual(profile.dictionary, [" hubmodel ", "Parla", "audioWorthTranscribing"])
        XCTAssertTrue(VocabularyImportPreview.newWords(names, excluding: profile.dictionary).isEmpty)
    }
}
