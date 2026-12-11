# Cloud transcription: known gaps and follow-ups

Written 2026-12-12 on branch `feat/cloud-transcription`, after the final review. The feature itself is described in `docs/features/cloud-transcription.md`.

## Open decision

Dictation started by an automation (`Sources/Parla/DictationInvocationHost.swift`, `RecognitionRequest(settings: snapshot)`) and the Hub's practice try-out (`Sources/Parla/Hub/Onboarding.swift`, `RecognitionRequest(settings: store.load())`) use Cloud when Cloud is selected, the same as ordinary dictation. To keep either local, use `.onDevice` on that request (one line each).

## Small known gaps

1. **Done:** a local or private-network Base URL with no saved key now uploads without an Authorization header.
   ~~**Keyless local servers always fall back.** Parla only uploads when a key is saved. A local OpenAI-compatible server that needs no key falls back to the local model on every dictation unless the user saves any text as the key. The docs say so. A real fix is an explicit "no key needed" option for that base URL.~~
2. **Done:** the decision is `CloudRecognition.Fallback.hudNotice(over:secure:)`, tested in `CloudRecognitionTests`.
   ~~**The fallback notice has no automated test.** `showCloudFallback` (shown only when the HUD is on `.done`, so errors and warnings aren't overwritten) is checked by hand only.~~
3. **Done:** the Base URL field applies on Return or focus loss, not per keystroke. Consent was already kept when the final host matches `consentedHost`.
   ~~**Editing the server address clears consent per keystroke.** Consent is bound to the host, so typing a new Base URL clears it and the user has to click **Allow…** again. Expected, but it could wait until editing ends.~~
4. **One Keychain message names the wrong feature.** `CleanupFactory.swift` says "Your API key needs to move to Keychain. Open AI Cleanup and click Refresh." even when the key is the Cloud transcription key.

By design, not a gap: the local fallback ignores the cloud prompt budget and uses the local model's own prompt rules.

## Bigger follow-ups

1. **Multi-language support.** Not designed yet. Needs a spec before code: language choice per profile, auto-detect versus fixed language for Cloud (`language` field) and local Whisper (multilingual models instead of `.en`), and how cleanup handles non-English text.
2. **Tier 1 items from `docs/research/clicky-dictation-improvements-2026-12-11.md`:**
   1. Dictionary words switch off Apple Intelligence cleanup. ✅ Done 2026-12-12: hints are admitted by size, shape and the locale's script; the full language check still covers transcript, selection, snippets and output.
   2. ✅ Done 2026-12-12. With History on or off, the HUD offers **Copy** for the latest undelivered dictation for up to 60 seconds. Secure and insertion-only runs are excluded.
   3. ✅ Done 2026-12-12. If microphone callbacks stop mid-dictation, Parla retries up to three times, then transcribes what it captured and shows a HUD notice.
   4. ✅ Done 2026-12-12. The idle HUD asks **Remember “X”?** with **Add** and **Dismiss**. Unanswered suggestions stay on the Dictionary page.
   5. ✅ Done 2026-12-12. The onboarding try-out takes the real push-to-talk hold (text only goes to the try-out field; Test stays as a fallback). Replay with Shortcuts › Practise Shortcut in the Hub.
3. **The rest of "all good things of Witty".** Tier 2 and Tier 3 items from the same research doc, picked one at a time with a spec each.
