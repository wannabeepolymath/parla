import ParlaCore
import SwiftUI

/// The platform reports the same list for General, profile overrides and asset removal.
@MainActor private enum SupportedLocalesKey { static var cache: [String]? }

/// Saved choices stay visible even when the system can no longer prepare them.
struct AppleSpeechLocalePicker: View {
    let label: String
    @Binding var locale: String?
    var noneLabel: String?
    var forDictation = false
    @State private var supported: [String] = SupportedLocalesKey.cache ?? []

    var body: some View {
        Group {
            if supported.isEmpty && !forDictation {
                TextField(label, text: optBinding($locale), prompt: Text("en-US")).hubField().hubControl()
            } else {
                Picker(label, selection: $locale) {
                    if let noneLabel { Text(noneLabel).tag(Optional<String>.none) }
                    if forDictation { Text("Auto-detect").tag(Optional("auto")) }
                    Divider()
                    let choices = forDictation ? supported.filter { DictationLanguage.code(forLocale: $0) != "mul" } : supported
                    if let locale, locale != "auto", !choices.contains(locale) {
                        Text(localeDisplayName(locale)).tag(Optional(locale))
                    }
                    ForEach(choices, id: \.self) { Text(localeDisplayName($0)).tag(Optional($0)) }
                }
                .hubControl()
            }
        }
        .task {
            if let cached = SupportedLocalesKey.cache { supported = cached; return }
            let list = await AppleSpeechNative.supportedLocaleIdentifiers()
                .sorted { localeDisplayName($0).localizedCaseInsensitiveCompare(localeDisplayName($1)) == .orderedAscending }
            if !list.isEmpty { SupportedLocalesKey.cache = list }
            supported = list
        }
    }
}

/// The profile's nil selection inherits. Explicit Auto-detect must survive a save.
struct DictationLanguageRow: View {
    @ObservedObject var model: HubModel
    var profile: Binding<DictationProfile>?

    private static let cloud = choices(DictationLanguage.cloudCodes)
    private static let parakeet = choices(ParakeetWire.filters)
    private static func choices(_ codes: Set<String>) -> [(code: String, name: String)] {
        codes.map { (code: $0, name: DictationLanguage.name($0)) }.sorted { $0.name < $1.name }
    }

    var body: some View {
        let settings = profile.map { ProfileResolver.speechSettings(for: $0.wrappedValue, in: model.settings) } ?? model.settings
        let engine = settings.recognitionEngine
        let language = selection(settings)
        HubRow("Dictation language", detail: model.dictationLanguageDetail(for: settings)) {
            if engine == .appleSpeech {
                AppleSpeechLocalePicker(label: "Dictation language", locale: language,
                    noneLabel: profile == nil ? nil : "Same as global", forDictation: true)
            } else {
                let choices = engine == .cloud ? Self.cloud : engine == .parakeet ? Self.parakeet : WhisperTranscriber.languages
                Picker("Dictation language", selection: language) {
                    if profile != nil { Text("Same as global").tag(Optional<String>.none) }
                    Text("Auto-detect").tag(Optional("auto"))
                    Divider()
                    if let code = language.wrappedValue, code != "auto", !choices.contains(where: { $0.code == code }) {
                        Text(DictationLanguage.name(code)).tag(Optional(code))
                    }
                    ForEach(choices, id: \.code) { Text($0.name).tag(Optional($0.code)) }
                }
                .hubControl()
            }
        }
        if let warning = model.dictationLanguageWarning(for: settings) {
            HubNote(warning, warning: true).hubInset()
        }
    }

    private func selection(_ settings: ParlaCore.Settings) -> Binding<String?> {
        let apple = settings.recognitionEngine == .appleSpeech
        return Binding(get: {
            if let p = profile?.wrappedValue, p.language == nil,
               !(apple && p.appleSpeechLocale != nil),
               !(settings.recognitionEngine == .parakeet && p.parakeetLanguageFilter != nil) { return nil }
            guard let language = settings.language else { return "auto" }
            return apple ? DictationLanguage.appleLocale(language: language, preferred: settings.appleSpeechLocale) : language
        }, set: { choice in
            let locale = apple && choice != "auto" ? choice : nil
            let code = locale.flatMap(DictationLanguage.code(forLocale:)) ?? choice
            if let profile {
                var value = profile.wrappedValue
                value.language = code
                value.appleSpeechLocale = locale
                value.parakeetLanguageFilter = nil
                profile.wrappedValue = value
            } else {
                var value = model.settings
                value.language = code == "auto" ? nil : code
                value.appleSpeechLocale = locale
                value.parakeetLanguageFilter = nil
                model.settings = value
            }
        })
    }
}

/// Scalar cached projection only. All actions route to the app's one owner.
/// Rendered as card rows: setup status, then removing a language.
struct AppleSpeechControls: View {
    @ObservedObject var model: HubModel
    let settings: ParlaCore.Settings
    @State private var releaseLocale = ""

    private var working: Bool {
        [.checking, .waiting, .reserving, .downloading, .verifying, .stopping].contains(model.appleSpeechSnapshot.phase)
    }

    var body: some View {
        let chosen = DictationLanguage.appleLocale(language: settings.language, preferred: settings.appleSpeechLocale)
        let token = model.appleSpeechSnapshot.token
        HubRow("Language setup", detail: model.appleSpeechSnapshot.message) {
            HStack(spacing: 8) {
                if let fraction = model.appleSpeechSnapshot.progress?.fraction {
                    ProgressView(value: fraction).frame(width: 80)
                }
                if working {
                    Button("Cancel") { model.onAppleSpeechCancel(token) }.buttonStyle(HubButtonStyle())
                } else {
                    Button("Check Again") { model.onAppleSpeechAction(.recheck, chosen, token) }.buttonStyle(HubButtonStyle())
                    Button("Set Up") { model.onAppleSpeechAction(.prepare, chosen, token) }.buttonStyle(HubButtonStyle())
                }
            }
        }
        HubDivider()
        HubRow("Remove a downloaded language", detail: "Frees space for a language you no longer use") {
            HStack(spacing: 8) {
                AppleSpeechLocalePicker(label: "Language to remove", locale: Binding(
                    get: { releaseLocale.isEmpty ? nil : releaseLocale }, set: { releaseLocale = $0 ?? "" }), noneLabel: "Choose…")
                Button("Remove") { model.onAppleSpeechAction(.release, releaseLocale, token) }
                    .buttonStyle(HubButtonStyle())
                    .disabled(releaseLocale.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}
