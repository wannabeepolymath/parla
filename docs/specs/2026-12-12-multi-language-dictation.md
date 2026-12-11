# Multi-language dictation

General → Speech recognition has one **Dictation language** picker. New installs start in English. Profiles add **Same as global**. Resolve once when capture starts, including dictation from Witty.
On upgrade, derive each global and profile choice from the active engine’s model, locale, filter or language hint. Keep the old Apple Intelligence cleanup locale until the global language changes. Save the choice under `dictationLanguage` only, with `"auto"` for **Auto-detect**.

| Engine | Fixed language | Auto-detect |
| --- | --- | --- |
| Cloud | Send the two-letter ISO 639-1 code in `language`. Server support varies. | Omit the field. Check the saved Whisper model separately for local fallback. |
| Whisper | Pin the decoder. Only English works with an English-only model. | Use multilingual detection and retry. |
| Apple Speech | Use the chosen regional locale. Check support and require explicit setup as today. | Use English (United States) and show the fallback before setup. |
| Parakeet | Use the v3 model’s script filter for one of its 25 languages. Refuse other choices. | Run unfiltered. This model reports no detected language. |

Use the engine’s actual language list, including saved or inherited choices that need attention. Explain incompatible selections in the Hub and refuse them at recognition. Witty uses its existing model-readiness signal.

- “This Whisper model is English only. Choose English or use Base (Multilingual) in General.” Offer the matching Base or Small model in the existing **Whisper model** section, with **Download** and **Use**. Never start a download on a language change.
- “Apple Speech can’t auto-detect. It will use English (United States).”
- “Parakeet filters by writing system. Auto-detect allows all 25 supported languages.”
- “Parakeet doesn’t support this language. Choose another language or engine.”

Ordinary cleanup keeps the transcript’s language. Apple Intelligence uses the capture language for locale, dictionary script and output checks. With detection, use confident source-text evidence. On unsupported or uncertain input keep the original transcript. Remove the separate cleanup locale control.

Out of scope are translation presets, new engines, provider-specific language discovery, new Witty messages and changes to the backend.
