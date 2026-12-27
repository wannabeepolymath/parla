# Cloud transcription

Optional. Speech recognition stays on this Mac unless you pick **Cloud (Groq, OpenAI…)** as the engine in General → Speech recognition.

## How it works

When you finish a dictation, Parla sends the recording (16 kHz mono WAV) to `POST {Base URL}/audio/transcriptions` on an OpenAI-compatible server and types the text it returns. A compatible local Whisper model can show a live preview while you talk.

**Dictation language** in General or the active profile controls each request. A fixed language sends its two-letter ISO 639-1 code in the `language` field. **Auto-detect** omits the field. Your server determines which languages and detection modes it supports. Ordinary cleanup asks the model to keep the speaker’s language.

Defaults: Base URL `https://api.groq.com/openai/v1`, model `whisper-large-v3-turbo`. Groq needs an API key.

## Consent

Choosing Cloud shows **Send recordings to the cloud?**, naming the server's host. Nothing is uploaded until you click **Use Cloud**; **Cancel** keeps your previous engine. Consent is per server host: Parla remembers the host you agreed to. If the Base URL later points to a different host (from the Hub or by editing settings.json), Parla asks again: until you click **Allow…** and agree, Cloud is not used and dictation asks you to fix the engine.

## Fallback

Cloud can work without a compatible local model. For **Auto-detect** or languages other than English, download and select a multilingual Whisper model in General to enable local fallback. Parla warns when the current model and language are incompatible.

With a compatible local model, if the cloud can’t answer (network error, timeout after 15 seconds, a server error, or a recording over about 12 minutes), Parla transcribes the same audio with your local Whisper model and the pill says:

- **Cloud unavailable — used the local model**
- **Cloud key rejected — used the local model** (no key saved, or the server answered 401 or 403)

On-device engines have their own second attempt, which never uses Cloud: see "When the chosen engine fails" in apple-speech-batch.md.

A canceled dictation is never uploaded or sent to the fallback. File import and templates always need a local engine.

## Privacy

- Each recording is sent to the Base URL's server for transcription. What the provider keeps is up to its own policy. Parla's own local recovery and history settings apply as usual.
- The API key is stored only in Keychain, for that exact base URL. It is never written to settings.json, logs or diagnostics. If AI Cleanup uses the same base URL, it shares the same key.
- The Data & Privacy page says whether recognition is on this Mac or in the cloud.

## Other servers

Change **Base URL** and **Model** in General, then save the key for that server.

| Server | Base URL | Model |
|---|---|---|
| Groq (default) | `https://api.groq.com/openai/v1` | `whisper-large-v3-turbo` |
| OpenAI | `https://api.openai.com/v1` | `whisper-1` or `gpt-4o-transcribe` |
| Local server (any OpenAI-compatible `/audio/transcriptions`) | e.g. `http://localhost:8000/v1` | whatever the server serves |

A key is optional for a server on this Mac or your local network (`localhost`, `127.x.x.x`, `::1`, a `.local` name, or a `10.x`, `172.16–31.x` or `192.168.x` address): with no key saved, Parla uploads without one. Any other server needs a saved key, and a saved key is always sent. With a local server, audio stays on your machine or network. Settings live under `cloudTranscription` (`baseURL`, `model`, `consentedHost`) in settings.json.
