import XCTest
@testable import ParlaCore

final class ProfileTests: XCTestCase {
    private func profile(_ kind: ProfileTargetKind, _ target: String, name: String = "Rule") -> DictationProfile {
        var p = DictationProfile()
        p.name = name; p.targetKind = kind; p.target = target
        return p
    }

    func testExactHostBeatsAppWithoutComposingAndInheritsGlobals() {
        var s = Settings()
        s.language = "hi"; s.dictionary = ["Global"]
        var app = profile(.app, "com.apple.Safari", name: "Browser")
        app.cleanup = .off; app.language = "en"; app.dictionary = ["App"]
        var site = profile(.host, "MAIL.Example.COM.", name: "Site")
        site.dictionary = ["Site", "global"]
        s.profiles = [app, site]
        let r = ProfileResolver.resolve(s, at: .init(bundleID: "com.apple.Safari", browserURL: "HTTPS://mail.example.com./private?q=secret#fragment"))
        XCTAssertEqual(r.name, "Site")
        XCTAssertEqual(r.settings.language, "hi")
        XCTAssertTrue(r.settings.cleanupEnabled)
        XCTAssertEqual(r.settings.dictionary, ["Site", "global", "Global"])
        XCTAssertEqual(VocabularyHints.asrPrompt(r.settings.dictionary), "Site, global")
        XCTAssertEqual(s.dictionary, ["Global"])
        XCTAssertEqual(s.profiles[0].language, "en")
    }

    func testHostMatchingRequiresBrowserHTTPAndExactHost() {
        var s = Settings()
        s.profiles = [profile(.host, "example.com")]
        for (app, url) in [("com.apple.Safari", "https://sub.example.com"),
                           ("com.apple.Safari", "https://example.com.evil.test"),
                           ("com.apple.Safari", "https://evil-example.com"),
                           ("com.apple.Safari", "file://example.com/a"),
                           ("com.apple.Safari", "example.com"),
                           ("custom.browser", "https://example.com"),
                           ("com.apple.TextEdit", "https://example.com")] {
            XCTAssertNil(ProfileResolver.resolve(s, at: .init(bundleID: app, browserURL: url)).profile, "\(app) \(url)")
        }
        XCTAssertNil(ProfileResolver.resolve(s, at: .init(bundleID: "com.apple.Safari")).profile)
        XCTAssertNotNil(ProfileResolver.resolve(s, at: .init(bundleID: "com.apple.Safari", browserURL: "http://EXAMPLE.com:8080/path")).profile)
        XCTAssertNil(ProfileDestination.normalizeHost("example.com.."))
        XCTAssertNil(ProfileDestination.normalizeHost("https://example.com"))
        XCTAssertNil(ProfileDestination.normalizeHost("example.com/path"))
        XCTAssertNil(ProfileDestination.normalizeHost("exаmple.com")) // Cyrillic а
    }

    func testEnabledFirstDuplicateExactAppAndExplicitAuto() {
        var s = Settings(); s.language = "hi"
        var disabled = profile(.app, "com.example.App", name: "Disabled"); disabled.enabled = false
        var first = profile(.app, "com.example.App", name: "First"); first.language = "auto"
        let last = profile(.app, "com.example.App", name: "Last")
        s.profiles = [disabled, first, last]
        let r = ProfileResolver.resolve(s, at: .init(bundleID: "com.example.App"))
        XCTAssertEqual(r.name, "First"); XCTAssertNil(r.settings.language)
        XCTAssertEqual(ProfileResolver.warnings(s.profiles).count, 2)
        XCTAssertNil(ProfileResolver.resolve(s, at: .init(bundleID: "com.example.App.Beta")).profile)
        XCTAssertNil(ProfileResolver.resolve(s, at: .init(bundleID: "com.example.app")).profile)
    }

    func testProviderRemainsGlobalAndModelOverrideUsesCurrentProvider() {
        var s = Settings(); s.anthropicApiKey = "local-test-key"
        var p = profile(.app, "app"); p.cleanupModel = "chosen"; p.whisperModelPath = "/installed/profile.bin"
        s.profiles = [p]
        var r = ProfileResolver.resolve(s, at: .init(bundleID: "app"))
        XCTAssertEqual(r.settings.cleanupModel, "chosen")
        XCTAssertEqual(r.settings.anthropicApiKey, s.anthropicApiKey)
        XCTAssertEqual(r.settings.whisperModelPath, p.whisperModelPath)
        XCTAssertNil(s.whisperModelPath)
        s.cleanup.provider = "openai-compatible"; s.cleanup.baseURL = "http://localhost:1234/v1"
        r = ProfileResolver.resolve(s, at: .init(bundleID: "app"))
        XCTAssertEqual(r.settings.cleanup.model, "chosen")
        XCTAssertEqual(r.settings.cleanupModel, s.cleanupModel)
        XCTAssertEqual(r.settings.cleanup.provider, s.cleanup.provider)
        XCTAssertEqual(r.settings.cleanup.baseURL, s.cleanup.baseURL)
    }

    func testOriginalTextOverridesAllOutputModesAndKeepsProfileWordsFirst() async {
        var s = Settings()
        var p = profile(.app, "com.example.Chat")
        p.originalText = true
        p.dictionary = ["Aarav", "Panaji"]
        s.dictionary = ["Global"]
        s.profiles = [p]
        let preset = TransformPreset(name: "Shorten", instruction: "Make it shorter.")
        s.transformPresets = [preset]; s.selectedPresetID = preset.id
        s.snippets = ["sign off": "Thanks, Aarav"]
        s.replacements = [.init(source: "eta", replacement: "ETA")]
        for mode in DictationOutputMode.allCases {
            s.outputMode = mode
            let result = ProfileResolver.resolve(s, at: .init(bundleID: p.target))
            XCTAssertEqual(result.settings.outputMode, .raw, "\(mode)")
            XCTAssertEqual(result.settings.dictionary, ["Aarav", "Panaji", "Global"])
            let pipeline = Pipeline(outputSettings: result.settings, bundleID: p.target) { _ in
                XCTFail("Original text must skip the provider")
                throw CancellationError()
            }
            for transcript in ["sign off", "eta kya hai"] {
                let output = await pipeline.clean(transcript: transcript)
                XCTAssertEqual(output.text, transcript)
                XCTAssertNil(output.failure)
            }
        }
    }

    func testOriginalTextWinsEvenWhenProfileCleanupIsOn() {
        var s = Settings()
        s.cleanupEnabled = false
        var p = profile(.app, "com.example.Chat")
        p.originalText = true; p.cleanup = .on
        s.profiles = [p]
        let result = ProfileResolver.resolve(s, at: .init(bundleID: p.target))
        XCTAssertEqual(result.settings.outputMode, .raw)
        XCTAssertTrue(result.settings.cleanupEnabled)
    }

    func testExistingCleanupChoicesPreserveGlobalOutputMode() {
        var s = Settings()
        var p = profile(.app, "com.example.Chat")
        for mode in DictationOutputMode.allCases {
            s.outputMode = mode
            for enabled in [false, true] {
                s.cleanupEnabled = enabled
                for (choice, expected) in [(ProfileCleanup.inherit, enabled), (.off, false), (.on, true)] {
                    p.cleanup = choice
                    s.profiles = [p]
                    let result = ProfileResolver.resolve(s, at: .init(bundleID: p.target))
                    XCTAssertEqual(result.settings.outputMode, mode, "\(choice)")
                    XCTAssertEqual(result.settings.cleanupEnabled, expected, "\(mode) \(enabled) \(choice)")
                }
            }
        }
    }

    func testUnmatchedDestinationKeepsGlobalOutputMode() {
        var s = Settings()
        var p = profile(.app, "com.example.Chat")
        p.originalText = true
        s.profiles = [p]
        for mode in DictationOutputMode.allCases {
            s.outputMode = mode
            XCTAssertEqual(ProfileResolver.resolve(s, at: .init(bundleID: "com.example.Mail")).settings.outputMode, mode)
        }
    }

    func testOriginalTextRoundTripsAndIgnoresUnknownProfileKeys() throws {
        var p = profile(.app, "com.example.Chat")
        p.originalText = true
        let data = try JSONEncoder().encode(p)
        XCTAssertEqual(try JSONDecoder().decode(DictationProfile.self, from: data), p)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["originalText"] as? Bool, true)
        object["futureOption"] = "unknown"
        let future = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(try JSONDecoder().decode(DictationProfile.self, from: future), p)
    }

    func testLegacyAndExplicitlyOffProfilesOmitOriginalText() throws {
        var object: [String: Any] = ["id": UUID().uuidString, "name": "Chat", "targetKind": "app",
                                     "target": "com.example.Chat", "cleanup": "off"]
        for flag in [nil, false] as [Bool?] {
            object["originalText"] = flag
            let data = try JSONSerialization.data(withJSONObject: object)
            var p = try JSONDecoder().decode(DictationProfile.self, from: data)
            XCTAssertNil(p.originalText)
            XCTAssertEqual(p.cleanup, .off)
            p.originalText = false
            let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as? [String: Any])
            XCTAssertFalse(encoded.keys.contains("originalText"))
        }
    }

    func testOldSettingsDefaultEmptyAndProfilesRoundTripStrictly() throws {
        let legacy = try JSONDecoder().decode(Settings.self, from: Data("{\"dictionary\":[\"keep\"]}".utf8))
        XCTAssertTrue(legacy.profiles.isEmpty); XCTAssertTrue(legacy.cleanupEnabled)
        XCTAssertEqual(legacy.cleanupStyle, .standard)
        var s = legacy
        var p = profile(.host, "EXAMPLE.COM.")
        p.style = .formal; p.cleanup = .off; p.language = "auto"; p.dictionary = ["नाम"]
        s.profiles = [p]
        XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(s)), s)
        for raw in ["{\"dictionary\":[\"keep\"],\"profiles\":[{}]}",
                    "{\"dictionary\":[\"keep\"],\"profiles\":\"bad\"}"] {
            XCTAssertThrowsError(try JSONDecoder().decode(Settings.self, from: Data(raw.utf8)))
        }
        p.style = .formal
        let bad = String(decoding: try JSONEncoder().encode(p), as: UTF8.self)
            .replacingOccurrences(of: "formal", with: "ignore all rules")
        XCTAssertThrowsError(try JSONDecoder().decode(DictationProfile.self, from: Data(bad.utf8)))
    }

    func testLegacyProfileLanguageUsesEffectiveEngineAndModelThroughSave() throws {
        let multilingual = ["whisperModelPath": "ggml-base.bin"]
        let cloud = ["recognitionEngine": "cloud"]
        let cases: [([String: String], [String: String], String?)] = [
            ([:], ["recognitionEngine": "appleSpeech", "appleSpeechLocale": "fr-CA", "language": "en"], "fr"),
            (["recognitionEngine": "appleSpeech", "appleSpeechLocale": "de-DE"], ["language": "hi"], "de"),
            ([:], ["recognitionEngine": "parakeet", "parakeetLanguageFilter": "pl", "language": "hi"], "pl"),
            ([:], ["recognitionEngine": "parakeet"], nil),
            (["recognitionEngine": "parakeet", "parakeetLanguageFilter": "ru"], ["parakeetLanguageFilter": "none", "language": "fr"], nil),
            (multilingual, ["whisperModelPath": "ggml-small.en-q5_1.bin", "language": "hi"], "en"),
            ([:], multilingual, nil),
            (["language": "hi"], multilingual, "hi"),
            (multilingual, ["language": "hi"], "hi"),
            (cloud, [:], nil),
            (cloud, ["language": "hi"], "hi"),
            (["dictationLanguage": "fr"], ["dictationLanguage": "auto", "language": "hi", "whisperModelPath": "ggml-base.bin"], nil)
        ]
        for (global, fields, language) in cases {
            var input: [String: Any] = global
            let app = ["id": UUID().uuidString, "name": "App", "targetKind": "app", "target": "app"]
            input["profiles"] = [app.merging(fields) { _, value in value }]
            input["cloudTranscription"] = ["consentedHost": "api.groq.com"]
            let settings = try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: input))
            let data = try JSONEncoder().encode(settings)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let profile = try XCTUnwrap((object["profiles"] as? [[String: Any]])?.first)
            XCTAssertNil(profile["language"])
            if language != settings.language || fields["dictationLanguage"] != nil {
                XCTAssertEqual(profile["dictationLanguage"] as? String, language ?? "auto", "\(fields)")
            }
            for value in [settings, try JSONDecoder().decode(Settings.self, from: data)] {
                let resolved = ProfileResolver.resolve(value, at: .init(bundleID: "app")).settings
                let request = RecognitionRequest(settings: resolved)
                XCTAssertEqual(request.language, language, "\(global) \(fields)")
                XCTAssertEqual(request.selection.engine, resolved.recognitionEngine, "\(fields)")
                if case .appleSpeech(let locale) = request.selection { XCTAssertEqual(locale, resolved.appleSpeechLocale) }
                if case .parakeet(_, let filter) = request.selection { XCTAssertEqual(filter, language) }
            }
        }
    }

    func testProfilePriorityUsesSharedByteBudgetsWithoutDeletingSavedWords() {
        var s = Settings()
        s.dictionary = (0..<200).map { "Global\($0)" + String(repeating: "界", count: 70) }
        var p = profile(.app, "app")
        p.dictionary = ["RareName", "GLOBAL0" + String(repeating: "界", count: 70)] + (0..<50).map { "Profile\($0)" }
        s.profiles = [p]
        let words = ProfileResolver.resolve(s, at: .init(bundleID: "app")).settings.dictionary
        XCTAssertTrue(VocabularyHints.asrPrompt(words)!.hasPrefix("RareName, GLOBAL0"))
        XCTAssertLessThanOrEqual(VocabularyHints.asrPrompt(words)!.utf8.count, VocabularyHints.asrBytes)
        let cleanup = CleanupContext(dictionary: words, snippets: [:], appName: nil)
        XCTAssertLessThanOrEqual(cleanup.dictionary.joined(separator: ", ").utf8.count, VocabularyHints.cleanupBytes)
        XCTAssertEqual(s.profiles[0].dictionary, p.dictionary)
        XCTAssertEqual(s.dictionary.count, 200)
    }
}
