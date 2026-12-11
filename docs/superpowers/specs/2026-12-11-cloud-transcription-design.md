# Cloud transcription engine — design

**Date:** 2026-12-11 · **Status:** approved by owner (option B) · **Plan:** `docs/superpowers/plans/2026-12-11-cloud-transcription.md`

## Why

The owner finds Witty's dictation (the HeyClicky rebuild) much more accurate than Parla's, even for English. Witty streams audio to cloud recognizers (Gemini Live, else Deepgram nova-3). The owner's Parla runs `ggml-base.en`, the smallest local model, even though `large-v3-turbo` is downloaded. Parla already has what makes Witty feel live: windowed local recognition, a live HUD preview, and frozen heads for long dictations. What it lacks is a stronger recognizer. Option B adds one, optional and off by default, and keeps Parla on-device-first.

## Goals

- A fourth speech engine, **Cloud**, that uploads the finished recording on key release to an OpenAI-compatible `POST {baseURL}/audio/transcriptions` endpoint and uses the returned text as the final transcript.
- Defaults: base URL `https://api.groq.com/openai/v1`, model `whisper-large-v3-turbo`. Any compatible provider (OpenAI, a local server) works by changing these two fields.
- The API key is stored in Keychain under the same `CredentialScope.compatible(baseURL)` as cleanup, so an existing Groq cleanup key is reused automatically.
- Falls back to the local Whisper model when the upload cannot produce text, and tells the user it did.
- The live HUD preview keeps working, using a local Whisper model, while the final text comes from the cloud.
- Explicit consent before audio first leaves the Mac. README privacy text updated.

## Non-goals

- Streaming audio during capture (Deepgram/Gemini WebSocket). Revisit only if release-to-text latency is measured as a problem.
- Cloud recognition for meetings, file import, history retry, guided templates or command mode. These keep their current engines.
- A Cloud choice in per-app profiles (profiles inherit the global engine).
- Multi-language changes. Those are a separate plan; Cloud passes the existing `language` setting through.

## Anti-goals (failure even if it "works")

- Audio uploaded without the user having turned Cloud on and confirmed.
- A dictation lost or left empty because the network failed. Local fallback must always run.
- An API key written to `settings.json`, logs or diagnostics.
- Uploading after the user cancelled.

## Approaches considered

1. **Upload on release (chosen).** It uses Parla's existing recording, HTTP seam (`HTTPPosting`), Keychain scopes and cleanup-provider conventions. Expected latency is upload plus well under a second on Groq. About 2–3 days.
2. **Stream while talking (Deepgram nova-3 WebSocket).** This gives the most Witty-like feel, but largely duplicates Parla's existing live preview against a cloud service. It needs a new key type and reconnect/endpointing logic. About 1–2 weeks.
3. **Cloud by default.** Rejected: it changes Parla's identity and adds cost and key setup to first run.

## Decided behaviour

- `RecognitionEngine.cloud` with `RecognitionSelection.cloud(baseURL:model:)`. The selection is `.invalid` unless `settings.cloudTranscription.consentedHost` equals the canonical host of `baseURL` (consent is per host; a legacy `consented: true` with no host is not consent).
- The upload is a 16 kHz mono 16-bit PCM WAV of the final samples. Multipart fields: `file`, `model`, `response_format=json`, `temperature=0`, optional `language` (the effective Whisper language code when not nil), and optional `prompt` (dictionary hints via the existing `VocabularyHints` selection, capped by a 200-token budget).
- Request timeout is 15 s, matching the cleanup clients.
- Recordings whose WAV would exceed 24 MB (≈ 12.5 min) skip the upload and go straight to local.
- The fallback covers a network error, timeout, non-200 response, unparseable body, missing key or oversize recording. It recognizes the same samples with the local Whisper model at `settings.whisperModelPath`. Cancellation never uploads and never falls back.
- After a fallback the HUD shows a notice at the end of that dictation: `"Cloud unavailable — used the local model"`. With HTTP 401/403 it shows `"Cloud key rejected — used the local model"`.
- Live preview: when the engine is Cloud and preview is on, the separate preview model (`recognitionPreviewModelID`) is used. If none is set, the Hub defaults it to the installed catalog model.
- Hub: the engine picker gets **"Cloud (Groq, OpenAI…)"**. Choosing it opens a confirmation: "Parla will send each recording to `<host>` for transcription. If the cloud is unavailable, Parla uses your local model." The two buttons are **Use Cloud** and **Cancel**. Under the picker are the base URL, the model, and the key field with its status.

## Left to the builder

The view layout details, internal naming beyond the plan's interfaces, and the exact README wording within the facts above.
