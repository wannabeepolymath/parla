import Foundation

/// Storage uses a language code, with a separate regional preference for Apple Speech.
/// Only a missing profile value inherits. A resolved nil means Auto-detect.
public enum DictationLanguage {
    public static let cloudCodes = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier).filter { $0.count == 2 })
    static let whisperCodes = Set(WhisperTranscriber.languages.map(\.code))

    public static func name(_ code: String?) -> String {
        guard let code else { return "Auto-detect" }
        return Locale(identifier: "en").localizedString(forLanguageCode: code)
            ?? WhisperTranscriber.languages.first { $0.code == code }?.name ?? code
    }

    public static func isKnown(_ code: String) -> Bool {
        whisperCodes.contains(code) || ((2...3).contains(code.utf8.count) && Locale.LanguageCode(code).isISOLanguage)
    }

    public static func code(forLocale locale: String) -> String? {
        Locale.Language(identifier: locale).languageCode?.identifier
    }

    public static func appleLocale(language: String?, preferred: String?) -> String {
        // SpeechTranscriber and AssetInventory use ICU locale identifiers (e.g. en_US).
        guard let language else { return "en_US" }
        if let preferred, code(forLocale: preferred) == language { return preferred }
        let expanded = Locale.Language(identifier: language).maximalIdentifier
        guard let region = Locale.Language(identifier: expanded).region else { return language }
        return language + "_" + region.identifier
    }
}

/// The same check backs the picker, engine readiness and admission, including Cloud fallback.
public enum DictationLanguageRefusal: Error, Equatable, Sendable, CustomStringConvertible {
    case englishOnly, smallEnglishOnly, profileEnglishOnly, whisper, cloud, parakeet

    static func check(_ engine: RecognitionEngine, language: String?, path: String) -> Self? {
        switch engine {
        case .whisper:
            if language != "en", ModelCatalog.isEnglishOnly(path: path) {
                return ModelCatalog.multilingualEquivalent(for: path)?.id == "small-q5_1" ? .smallEnglishOnly : .englishOnly
            }
            if let language, !DictationLanguage.whisperCodes.contains(language) { return .whisper }
            // The v3 vocabulary added Cantonese. Older models lack that token.
            if language == "yue", let model = ModelCatalog.model(atPath: path), !model.id.contains("v3") { return .whisper }
        case .cloud:
            if let language, !DictationLanguage.cloudCodes.contains(language) { return .cloud }
        case .parakeet:
            if let language, !ParakeetWire.filters.contains(language) { return .parakeet }
        case .appleSpeech, .invalid: break
        }
        return nil
    }

    public var description: String {
        switch self {
        case .englishOnly, .smallEnglishOnly:
            let name = self == .smallEnglishOnly ? "Small" : "Base"
            return "This Whisper model is English only. Choose English or use \(name) (Multilingual) in General."
        case .whisper: return "This Whisper model doesn’t support this language. Choose another language or model."
        case .profileEnglishOnly: return "This Whisper model is English only. Choose English or use a multilingual model in this profile."
        case .cloud: return "Cloud can't use this language. Choose another language or Auto-detect."
        case .parakeet: return "Parakeet doesn’t support this language. Choose another language or engine."
        }
    }
}
