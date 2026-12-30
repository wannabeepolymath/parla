package dev.parla.android

import java.util.UUID

/** The Accessibility disclosure text the user must have agreed to. Bump whenever that disclosure changes what it covers. */
const val CURRENT_A11Y_CONSENT = 2

data class Settings(
    val onboarded: Boolean = false,
    val accessibilityConsentGranted: Boolean = false,
    /** Disclosure version behind [accessibilityConsentGranted]. Data saved before versioning (1.3.1) reads as 1. */
    val accessibilityConsentVersion: Int = 1,
    /** A ProviderCatalog id. Each provider keeps its own saved address/model in [providers]. */
    val provider: String = "anthropic",
    val providers: Map<String, ProviderConfig> = emptyMap(),
    val backups: List<CleanupBackup> = emptyList(),
    /** Digest of the reviewed chain; empty or stale means backups are off. */
    val backupReview: String = "",
    /** A catalog id, or [SpeechModel.IMPORTED_ID] for the user's own unverified model file. */
    val localModel: String = "base.en",
    /** Draft text while recording; off by default (see PreviewPolicy). */
    val previewEnabled: Boolean = false,
    val language: String = "auto",
    val style: String = "standard",
    val cleanupEnabled: Boolean = true,
    val outputMode: String = "cleanup",
    val selectedPresetID: String = "",
    val noHistory: Boolean = false,
    val recoveryAudioEnabled: Boolean = true,
    val recoveryAudioDays: Int = 7,
    val historyLimit: Int = 50,
    val bubbleSize: Float = .85f,
    val bubbleOpacity: Float = .8f,
    /** Side edge the control sticks to; false = left. */
    val bubbleRight: Boolean = false,
    val bubbleY: Int = 280,
    val bubbleDocked: Boolean = true,
    /** Desktop keepLastOriginalEnabled: last original in RAM for 30 s, independent of history. */
    val keepLastOriginal: Boolean = true,
    /** Desktop scratchpadDictionaryAlternativesEnabled. */
    val scratchpadSpelling: Boolean = false,
    /** Per-app nearby-text grants: package → reviewed NearbyText.signature. Empty = off everywhere. */
    val nearbyText: Map<String, String> = emptyMap(),
    /** S1: wall-clock ms when the user accepted the one-time recording notice; null asks again. */
    val notesAcknowledgedAt: Long? = null,
    /** "provider" sends transcript text to the configured provider to write notes; "off" keeps the transcript only. */
    val notesRoute: String = "off",
)
/** Consent counts only for the disclosure currently shown; an older agreement re-prompts. */
fun Settings.accessibilityConsentCurrent(required: Int = CURRENT_A11Y_CONSENT) = accessibilityConsentGranted && accessibilityConsentVersion == required
/** Agree records the version shown; No thanks keeps the old version, so it never upgrades a stale agreement. */
fun Settings.withAccessibilityConsent(granted: Boolean) =
    copy(accessibilityConsentGranted = granted, accessibilityConsentVersion = if (granted) CURRENT_A11Y_CONSENT else accessibilityConsentVersion)
data class Snippet(val id: String = UUID.randomUUID().toString(), val trigger: String, val expansion: String)
data class LiteralReplacement(val source: String, val replacement: String)
data class TransformPreset(val id: String = UUID.randomUUID().toString(), val name: String, val kind: String = "rewrite", val instruction: String = "", val targetLanguage: String = "",
    /** Mac localPreserveSourceLanguage: a rewrite asks the provider to keep the text's language. Ignored for translations. */
    val preserveSourceLanguage: Boolean = false) {
    fun validate() {
        require(name.trim().toByteArray().size in 1..120) { "Enter a short preset name (up to 120 English characters; fewer for some languages)." }
        require(kind in setOf("rewrite", "translation"))
        require((if (kind == "rewrite") instruction.trim() else targetLanguage.trim()).toByteArray().size in 1..(if (kind == "rewrite") 8192 else 120)) { "Enter rewrite instructions or a language to translate into. Shorten the text if it is too long." }
    }
    val intent get() = if (kind == "translation") "Translate the source text into this explicitly chosen target language: ${targetLanguage.trim()}. Preserve its meaning." else instruction.trim()
}
internal const val ROMAN_HINGLISH = "Roman Hinglish"

// Match the Mac and iPhone starter. A saved copy is an ordinary editable rewrite.
internal fun LocalData.useRomanHinglish(): LocalData {
    if (presets.any { it.name.trim().equals(ROMAN_HINGLISH, ignoreCase = true) }) return this
    val preset = TransformPreset(name = ROMAN_HINGLISH, instruction =
        "Preserve every spoken word and every Hindi-English switch in its original order. " +
        "Write Hindi words in natural everyday Roman Hindi. " +
        "Preserve English words, technical terms, names, numbers and negations. " +
        "Do not translate, summarize, correct grammar or remove words. " +
        "Add only light punctuation. Return the transcript alone.")
    return copy(presets = presets + preset,
        settings = settings.copy(outputMode = "selectedPreset", selectedPresetID = preset.id))
}

data class AppProfile(val id: String = UUID.randomUUID().toString(), val name: String, val target: String, val enabled: Boolean = true, val cleanup: String = "inherit", val style: String = "", val language: String = "", val localModel: String = "", val cleanupModel: String = "", val vocabulary: List<String> = emptyList()) {
    fun validate() {
        require(name.isNotBlank() && Regex("[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)+").matches(target)) { "Enter a name and an app package name, such as com.whatsapp." }
        require(cleanup in setOf("inherit", "on", "off") && style in setOf("", "standard", "conversational", "formal"))
        require(vocabulary.all { it.toByteArray().size <= 256 }) { "A priority word is too long. Shorten it and try again." }
        require(language.isEmpty() || language == "auto" || language in SpeechLanguages.codes) { "Enter a supported language code, such as en, or auto to detect it." }
        require(localModel.isEmpty() || ModelCatalog.all.any { it.id == localModel })
    }
}
/** app: target package (local only), model: speech model ID, latencyMs: recording end to text ready, cleanupModel/tokens: provider-reported usage. Optional; empty/0/null = unknown. */
data class HistoryEntry(val id: String = UUID.randomUUID().toString(), val createdAt: Long = System.currentTimeMillis(), val raw: String, val text: String, val note: String = "", val durationMs: Long = 0, val revision: Long = 0, val app: String = "", val model: String = "", val latencyMs: Long = 0,
    val cleanupModel: String = "", val inputTokens: Int? = null, val outputTokens: Int? = null)
data class LocalData(val settings: Settings = Settings(), val dictionary: List<String> = emptyList(), val snippets: List<Snippet> = emptyList(), val history: List<HistoryEntry> = emptyList(), val replacements: List<LiteralReplacement> = emptyList(), val presets: List<TransformPreset> = emptyList(), val profiles: List<AppProfile> = emptyList()) {
    /** The profile [forApp] applies: first enabled exact package match. */
    fun profileFor(packageName: String?): AppProfile? = profiles.firstOrNull { it.enabled && it.target == packageName }
    fun forApp(packageName: String?): LocalData {
        val p = profileFor(packageName) ?: return this
        return copy(settings = settings.copy(cleanupEnabled = when(p.cleanup) { "on" -> true; "off" -> false; else -> settings.cleanupEnabled }, style = p.style.ifEmpty { settings.style }, language = p.language.ifEmpty { settings.language }, localModel = p.localModel.ifEmpty { settings.localModel }, providers = if(p.cleanupModel.isEmpty()) settings.providers else settings.providers + (settings.provider to settings.active.copy(model = p.cleanupModel))), dictionary = p.vocabulary + dictionary)
    }
}
/** [contextual]: nearby text was sent, so the result is for this insertion only (history keeps the original). */
data class CleanupResult(val text: String, val warning: String? = null, val usage: CleanupUsage? = null, val contextual: Boolean = false)
enum class Phase { IDLE, RECORDING, PROCESSING, ERROR }
/** [draft]: preview text while recording only. It is displayed, never delivered. */
data class DictationStatus(val phase: Phase = Phase.IDLE, val message: String = "Ready when you are", val level: Float = 0f, val draft: String = "")
