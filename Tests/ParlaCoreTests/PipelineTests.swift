import XCTest
@testable import ParlaCore

final class PipelineTests: XCTestCase {
    /// Audio that clears transcript()'s min-audio floor (≥6400 samples, rms ≥1e-4).
    /// Anything shorter or quieter now returns nil before whisper, so tests about
    /// the text path have to hand it real-shaped audio.
    let speech = [Float](repeating: 0.1, count: 6_400)

    func makePipeline(transcript: String,
                      snippets: [String: String] = [:],
                      bundleID: String? = nil,
                      cleanup: @escaping (String, CleanupContext) async throws -> String)
    -> Pipeline {
        var settings = Settings()
        settings.dictionary = ["Kubernetes", "Daksh"]
        settings.snippets = snippets
        return Pipeline(
            transcribe: { _, prompt in
                XCTAssertEqual(prompt, "Kubernetes, Daksh")
                return transcript
            },
            cleanup: cleanup,
            settings: { settings },
            frontBundleID: { bundleID })
    }

    func testHappyPath() async {
        let p = makePipeline(transcript: "um hello") { t, _ in
            XCTAssertEqual(t, "um hello")
            return "Hello."
        }
        let out = await p.process(samples: speech)
        XCTAssertEqual(out, "Hello.")
    }

    // The destination hint has exactly ONE production caller — clean() — and the
    // caller was the broken half: it passed no bundle ID, so every dictation was
    // cleaned as `.unknown` while the PromptBuilder tests stayed green. Hence
    // this asserts through clean(), not through PromptBuilder.
    func testCleanPassesFrontBundleIDIntoCleanupContext() async {
        let p = makePipeline(transcript: "list the steps",
                             bundleID: "com.apple.Terminal") { _, ctx in
            XCTAssertEqual(ctx.category, .terminal)
            XCTAssertTrue(PromptBuilder.system(context: ctx).contains("literal command line"),
                          "the category must reach the prompt's tone hint")
            return "cleaned"
        }
        let result = await p.clean(transcript: "list the steps")
        XCTAssertEqual(result.text, "cleaned") // proves the cleanup closure ran at all
    }

    func testCleanupResultIsSanitized() async {
        let p = makePipeline(transcript: "um hello") { _, _ in "\"Cleaned.\"" }
        let out = await p.process(samples: speech)
        XCTAssertEqual(out, "Cleaned.")
    }

    func testCleanupFailureFallsBackToRawTranscript() async {
        let p = makePipeline(transcript: "raw words") { _, _ in
            throw CleanupError(description: "boom")
        }
        let out = await p.process(samples: speech)
        XCTAssertEqual(out, "raw words")
    }

    func testCleanReportsFailureOnThrow() async {
        let p = makePipeline(transcript: "raw words") { _, _ in
            throw CleanupError(description: "cleanup API 401", userMessage: "API key expired")
        }
        let result = await p.clean(transcript: "raw words")
        XCTAssertEqual(result.text, "raw words")
        XCTAssertEqual(result.failure, "API key expired")
    }

    func testCleanReportsSuccess() async {
        let p = makePipeline(transcript: "raw words") { t, _ in "Raw words." }
        let result = await p.clean(transcript: "raw words")
        XCTAssertEqual(result.text, "Raw words.")
        XCTAssertNil(result.failure)
    }

    func testEmptyTranscriptReturnsNil() async {
        let p = makePipeline(transcript: "  ") { t, _ in t }
        let out = await p.process(samples: speech)
        XCTAssertNil(out)
    }

    // The min-audio floor, asserted where it now lives — no model, no whisper.
    // It used to sit on the app's call site only, so parla-eval drove this same
    // Pipeline straight into whisper and got a content hallucination out of
    // eval/cases/syn-quiet.wav. Both halves of the floor are pinned: loud enough
    // but too short, and long enough but too quiet.
    func testNearSilenceIsNotTranscribed() async {
        let p = Pipeline(
            transcribe: { _, _ in
                XCTFail("near-silence must never reach whisper")
                return "Testosterone.swift,"
            },
            cleanup: { t, _ in t },
            settings: { Settings() },
            frontBundleID: { nil })
        recognitionAssertNil(await p.transcript(samples: [Float](repeating: 0.1, count: 6_399)))
        // syn-quiet.wav: 1.6s @16kHz at rms 8.3e-5.
        recognitionAssertNil(await p.transcript(samples: [Float](repeating: 8.3e-5, count: 25_600)))
        let out = await p.process(samples: [Float](repeating: 8.3e-5, count: 25_600))
        XCTAssertNil(out) // and nothing reaches cleanup either
    }

    // Repetition-loop class output (see the ponytail ceiling in Pipeline.clean)
    // must never replace the raw transcript.
    func testDegenerateOutputFallsBackToRaw() async {
        let p = makePipeline(transcript: "hello there") { t, _ in
            String(repeating: t + " ", count: 30)
        }
        let result = await p.clean(transcript: "hello there")
        XCTAssertEqual(result.text, "hello there")
        XCTAssertEqual(result.failure, "cleanup returned invalid text")
    }

    // Pins the exact boundary: allowance = 2*raw + 200, failure strictly above it.
    func testLengthAllowanceBoundary() async {
        let raw = String(repeating: "a", count: 10) // allowance = 2*10 + 200 = 220

        let over = makePipeline(transcript: raw) { _, _ in String(repeating: "b", count: 221) }
        let overResult = await over.clean(transcript: raw)
        XCTAssertNotNil(overResult.failure)
        XCTAssertEqual(overResult.text, raw)

        let atLimit = makePipeline(transcript: raw) { _, _ in String(repeating: "b", count: 220) }
        let atResult = await atLimit.clean(transcript: raw)
        XCTAssertNil(atResult.failure)
        XCTAssertEqual(atResult.text.count, 220)
    }

    // Configured snippet expansions legitimately grow output — they raise the
    // allowance so a triggered expansion isn't misread as a repetition loop.
    func testSnippetExpansionsRaiseAllowance() async {
        let expansion = String(repeating: "x", count: 630)
        // Not a bare "cal one": that fast-paths past the LLM (and the allowance).
        let raw = "say cal one" // base allowance 2*11 + 200 = 222
        let p = makePipeline(transcript: raw,
                             snippets: ["cal one": expansion]) { _, _ in expansion }
        let result = await p.clean(transcript: raw)
        XCTAssertNil(result.failure) // 630 > 222, but ≤ 222 + 630
        XCTAssertEqual(result.text, expansion)
    }

    // literal_locked: the transcript IS the trigger, so expand it here and never
    // ask the model to do a substitution the code already knows.
    func testExactSnippetMatchSkipsCleanup() async {
        let p = makePipeline(transcript: "cal one",
                             snippets: ["cal one": "https://cal.com/daksh"]) { _, _ in
            XCTFail("exact snippet match must not reach the LLM")
            return "cleaned"
        }
        let result = await p.clean(transcript: "cal one")
        XCTAssertEqual(result.text, "https://cal.com/daksh")
        XCTAssertNil(result.failure)
    }

    // ASR punctuates and capitalizes as it pleases; the trigger must survive that.
    func testExactSnippetMatchIgnoresCaseAndPunctuation() async {
        let p = makePipeline(transcript: "cal one",
                             snippets: ["cal one": "URL"]) { _, _ in
            XCTFail("exact snippet match must not reach the LLM")
            return "cleaned"
        }
        for spoken in ["Cal one.", "CAL ONE!", "  cal, one  ", "Cal One?"] {
            let result = await p.clean(transcript: spoken)
            XCTAssertEqual(result.text, "URL", spoken)
        }
    }

    // Anything the trigger doesn't cover whole goes to the LLM as before —
    // embedded triggers are the prompt block's job, not the fast path's.
    func testNearMissDoesNotFastPath() async {
        let p = makePipeline(transcript: "x",
                             snippets: ["cal one": "URL"]) { t, _ in "cleaned:" + t }
        for spoken in ["send cal one", "cal one please", "cal two", "calone"] {
            let result = await p.clean(transcript: spoken)
            XCTAssertEqual(result.text, "cleaned:" + spoken, spoken)
        }
    }

    // Only snippets whose trigger was spoken reach the provider, matched by the
    // same case/punctuation folding as the exact-match fast path.
    func testOnlySpokenSnippetsReachTheProvider() async {
        let snippets = ["my address": "1 Main Street", "cal one": "URL", "sign off": "Best, Sam"]
        var sent: [[String: String]] = []
        let p = makePipeline(transcript: "x", snippets: snippets) { t, ctx in sent.append(ctx.snippets); return t }
        for spoken in ["please send it to my address", "Please send it to My Address.", "send it to my address, then cal one"] {
            _ = await p.clean(transcript: spoken)
        }
        _ = await p.clean(transcript: "please send it to myaddress")
        _ = await p.clean(transcript: "nothing to expand here")
        XCTAssertEqual(sent, [["my address": "1 Main Street"], ["my address": "1 Main Street"],
                              ["my address": "1 Main Street", "cal one": "URL"], [:], [:]])
    }

    func testRepeatedSnippetExpansionsRaiseAllowancePerOccurrence() async {
        let expansion = String(repeating: "x", count: 260)
        let cleaned = expansion + expansion
        let p = makePipeline(transcript: "cal one and cal one",
                             snippets: ["cal one": expansion]) { _, _ in cleaned }
        let result = await p.clean(transcript: "cal one and cal one")
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.text, cleaned)
    }

    func testUnusedSnippetDoesNotRaiseAllowance() async {
        let expansion = String(repeating: "x", count: 630)
        let p = makePipeline(transcript: "hello", // base allowance 2*5 + 200 = 210
                             snippets: ["cal one": expansion]) { _, _ in expansion }
        let result = await p.clean(transcript: "hello")
        XCTAssertEqual(result.text, "hello")
        XCTAssertNotNil(result.failure)
    }

    // The ceiling only catches runaway expansion. A model that ANSWERS or
    // summarises the transcript comes back far shorter, and that was typed
    // straight over the user's words.
    func testDrasticallyShorterOutputFallsBackToRaw() async {
        let raw = String(repeating: "word ", count: 30) // 150 chars
        let p = makePipeline(transcript: raw) { _, _ in "Sure!" }
        let result = await p.clean(transcript: raw)
        XCTAssertEqual(result.text, raw)
        XCTAssertEqual(result.failure, "cleanup returned truncated text")
    }

    // Heavy but legitimate filler removal must NOT trip the floor — this is the
    // exact case cleanup exists for.
    func testHeavyFillerRemovalSurvivesTheFloor() async {
        let raw = "um so like you know the thing is basically that I think we should "
            + "probably just go ahead and ship it on friday I guess"  // 129 chars
        let cleaned = "We should ship it on Friday."                    // 28 chars, 21%
        let p = makePipeline(transcript: raw) { _, _ in cleaned }
        let result = await p.clean(transcript: raw)
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.text, cleaned)
    }

    // Short utterances shrink by large ratios all the time ("um, yeah" -> "Yeah.")
    // so the floor deliberately does not apply to them.
    func testShortTranscriptExemptFromFloor() async {
        let p = makePipeline(transcript: "um yeah ok sure") { _, _ in "OK." }
        let result = await p.clean(transcript: "um yeah ok sure")
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.text, "OK.")
    }

    // A bare quote pair sanitizes to nothing — success with empty text would
    // pass swapPlan's non-empty check upstream, so it must report failure here.
    func testSanitizedToEmptyFallsBackToRaw() async {
        let p = makePipeline(transcript: "raw words") { _, _ in "\"\"" }
        let result = await p.clean(transcript: "raw words")
        XCTAssertEqual(result.text, "raw words")
        XCTAssertEqual(result.failure, "cleanup returned no text")
    }

    // Cleanup off or failed: a trigger spoken inside a sentence still expands;
    // the rest stays byte-for-byte.
    func testMidSentenceSnippetsExpandLocallyWhenCleanupIsOffOrFails() async {
        let snippets = ["my address": "1 Main Street", "address": "WRONG", "sign off": "Best, Sam"]
        let expand = { self.local($0, snippets) }
        XCTAssertEqual(expand("Please send it to My Address, then sign off."), "Please send it to 1 Main Street, then Best, Sam.")
        XCTAssertEqual(expand("“my address” — thanks"), "“1 Main Street” — thanks")
        for text in ["Nothing to expand here.", "please send it to myaddress", "  spaced\tout  "] {
            XCTAssertEqual(expand(text), text)
            XCTAssertEqual(Pipeline.spokenSnippets(transcript: text, snippets: snippets), [:])
        }
        XCTAssertEqual(Pipeline.spokenSnippets(transcript: "sign-off now", snippets: snippets), ["sign off": "Best, Sam"])
        XCTAssertEqual(expand("sign-off now"), "sign-off now")
        var settings = Settings(); settings.snippets = snippets
        settings.replacements = [.init(source: "send", replacement: "mail")]
        for fail in [true, false] {
            let p = Pipeline(transcribe: { _, _ in nil }, cleanup: { t, _ in if fail { throw URLError(.timedOut) }; return "cleaned " + t },
                             settings: { settings }, frontBundleID: { nil })
            let result = await p.clean(transcript: "send it to my address")
            XCTAssertEqual(result.text, fail ? "mail it to 1 Main Street" : "cleaned mail it to my address")
        }
        settings.cleanupEnabled = false
        let off = await Pipeline(transcribe: { _, _ in nil }, cleanup: { _, _ in XCTFail("off"); return "" },
                                 settings: { settings }, frontBundleID: { nil }).clean(transcript: "send it to my address")
        XCTAssertEqual(off.text, "mail it to 1 Main Street")
        settings.outputMode = .raw
        let raw = await Pipeline(transcribe: { _, _ in nil }, cleanup: { _, _ in "" },
                                 settings: { settings }, frontBundleID: { nil }).clean(transcript: "send it to my address")
        XCTAssertEqual(raw.text, "send it to my address")
    }

    // Han, kana and Thai have no spaces between words: their triggers match
    // anywhere. Space-delimited triggers still need word boundaries.
    func testSnippetsInUnspacedScriptsMatchWithoutWordBoundaries() {
        let cases: [(text: String, trigger: String, expanded: String?)] = [
            ("请发送到地址谢谢", "地址", "请发送到<A>谢谢"),
            ("荷物はマイ住所に送ってください", "マイ住所", "荷物は<A>に送ってください"),
            ("กรุณาส่งไปที่อยู่ของฉันครับ", "ที่อยู่ของฉัน", "กรุณาส่งไป<A>ครับ"),
            ("スーパーで買い物", "スーパー", "<A>で買い物"),
            ("住所はmy addressです", "my address", nil),
            ("Let's party tonight", "art", nil),
            ("art住所に送って", "art", nil),
            ("請求書を送ってください", "住所", nil),
        ]
        for c in cases {
            XCTAssertEqual(Pipeline.spokenSnippets(transcript: c.text, snippets: [c.trigger: "<A>"]).isEmpty, c.expanded == nil, c.text)
            XCTAssertEqual(local(c.text, [c.trigger: "<A>"]), c.expanded ?? c.text, c.text)
        }
    }

    private func local(_ text: String, _ snippets: [String: String], _ replacements: [LiteralReplacement] = []) -> String {
        var s = Settings(); s.snippets = snippets; s.replacements = replacements
        return LocalVocabulary.finalize(text, settings: s)
    }

    // Local expansion is literal: case-insensitive, whole words, no number folding.
    func testSnippetsExpandLocallyOnlyAsWholeLiteralWords() {
        let cases: [(text: String, trigger: String, expanded: String)] = [
            // a. identifiers
            ("print sig_value now", "sig", "print sig_value now"),
            ("add my sig", "sig", "add my <A>"),
            // b. C vs C++
            ("I use C++ daily", "C++", "I use <A> daily"),
            ("I use C daily", "C", "I use <A> daily"),
            // c. number and ordinal spelling
            ("take the second one", "two", "take the second one"),
            ("on the 2nd floor", "second", "on the 2nd floor"),
            ("take 2 of these", "two", "take 2 of these"),
            ("take two of these", "two", "take <A> of these"),
            // d. sentence boundaries
            ("It was twenty. One more.", "twenty one", "It was twenty. One more."),
            ("It was twenty. One more.", "21", "It was twenty. One more."),
            // e. unspaced scripts still match inside words
            ("cat住所", "住所", "cat<A>"),
            ("请发送到地址谢谢", "地址", "请发送到<A>谢谢"),
            ("art住所に送って", "art", "art住所に送って"),
            // realistic valid input
            ("please add my address.", "my address", "please add <A>."),
            ("Please add My Address, thanks", "my address", "Please add <A>, thanks"),
            ("please add my address, thanks", "My address.", "please add <A>, thanks"),
            ("send it to my, uh, address", "my address", "send it to my, uh, address"),
        ]
        for c in cases {
            XCTAssertEqual(local(c.text, [c.trigger: "<A>"]), c.expanded, "\(c.trigger) in \(c.text)")
        }
        // b. "+" is not a letter, digit or underscore, so the decided boundary
        // rule still lets "C" expand before "++".
        XCTExpectFailure("C before ++ is not refused by the letter/digit/underscore boundary") {
            XCTAssertEqual(local("I use C++ daily", ["C": "<A>"]), "I use C++ daily")
        }
        // One pass with replacements: the longest wins, and replacements never touch an expansion.
        XCTAssertEqual(local("send it to my address", ["my address": "send box"], [.init(source: "send", replacement: "mail")]), "mail it to send box")
        XCTAssertEqual(local("my address", ["my address": "1 Main Street"]), "1 Main Street")
    }

    // The provider list is a loose superset of local expansion: it may include
    // a folded spelling, never miss a strict match.
    func testSpokenSnippetsIncludeEveryLocalMatchAndLooseSpellings() {
        let snippets = ["sig": "S", "C": "C1", "C++": "C2", "two": "2", "twenty one": "21w", "21": "21d", "$420": "money",
                        "住所": "addr", "my address": "1 Main", "sign off": "Best"]
        for text in ["add my sig", "I use C++ daily", "I use C daily", "take two of these", "cat住所", "please add My Address.",
                     "It costs $420 for 21 people", "It was twenty. One more.", "it was twenty two", "nothing here", "sign-off now"] {
            let spoken = Pipeline.spokenSnippets(transcript: text, snippets: snippets)
            for (trigger, value) in snippets where local(text, [trigger: "\u{1}"]).contains("\u{1}") {
                XCTAssertEqual(spoken[trigger], value, "\(trigger) in \(text)")
            }
        }
        // g. A written amount and a number both count, written or spoken; the
        // folded "twenty one" == "21" is an accepted over-inclusion.
        XCTAssertEqual(Set(Pipeline.spokenSnippets(transcript: "It costs $420 for 21 people", snippets: snippets).keys), ["$420", "21", "twenty one"])
        XCTAssertEqual(Set(Pipeline.spokenSnippets(transcript: "four hundred and twenty dollars for twenty one people", snippets: snippets).keys), ["$420", "21", "twenty one"])
        XCTAssertEqual(Pipeline.spokenSnippets(transcript: "Please use cal twenty. One more time.", snippets: ["one more": "x"]).keys.sorted(), ["one more"])
        XCTAssertEqual(Pipeline.spokenSnippets(transcript: "nothing here", snippets: snippets), [:])
    }

    // f. Matching stays roughly linear in the transcript.
    func testLongTranscriptWithLongTriggerStaysFast() {
        let words = ["alpha", "beta", "gamma", "delta", "seven", "twenty", "one", "the", "and", "my"]
        let text = (0..<1000).map { words[$0 % words.count] }.joined(separator: " ")
        let trigger = (0..<100).map { words[($0 * 3) % words.count] }.joined(separator: " ")
        let start = Date()
        _ = local(text, [trigger: "X"])
        _ = Pipeline.spokenSnippets(transcript: text, snippets: [trigger: "X"])
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
    }
}
