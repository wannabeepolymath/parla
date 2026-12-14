# Witty × Parla link — design

Shared spec. The same file lives in both repos (Witty: `clicky/`, Parla: `wisper/`); change both together.
Clickable design: `docs/superpowers/specs/witty-parla-link-design/index.html` (open it in a browser; the scenario picker at the top switches states).

## Decisions (owner, 2026-12-11)

1. **fn is the dictation key in both apps.** Hold fn to dictate, fn+Space for hands-free (Parla's existing bindings).
2. **Parla does all dictation.** Witty has no dictation of its own. Every Witty dictation feature and its code is removed.
3. **Witty shows Parla's dictation in the notch** while both run, using Witty's existing compact dictation look. Parla's pill stays hidden then.
4. **Witty opens Parla** in the background when Parla is installed and not running. **Parla never opens Witty**; it only offers an Open Witty button.
5. **Witty → Settings → Dictation is one Parla card** (no language, no dictionary). Shortcuts shows one read-only Dictate row.
6. **Download links both ways:** Witty offers Download Parla, Parla offers Download Witty.
7. **API keys sync** between the two apps when both are installed.
8. **Parla supports the same provider keys as Witty** for dictation: OpenAI, Anthropic, OpenRouter, DeepInfra, Deepgram, Google AI Studio. Composio stays Witty-only.

## What each app does, per situation

| On this Mac | fn does | Witty Dictation card | Parla General → Witty |
|---|---|---|---|
| Both, linked | Parla dictates; Witty notch shows it | "Dictating with Parla" · In use · Open Parla | "Connected to Witty" |
| Both, Parla not running | Witty launches Parla; a press meanwhile shows "Starting Parla…" | "Starting Parla…" (on launch failure: "Couldn't open Parla" + Open Parla) | — |
| Both, Parla not ready (no model, no permission, Safe Start) | Notch: "Finish setting up Parla" + Open Parla | "Finish setting up Parla" · Open Parla | "Connected to Witty, not dictating yet" |
| Witty + old Parla (no link) | Parla dictates with its own pill | "Update Parla" · Update | — |
| Both, Witty not running | Parla dictates with its own pill | — | "Witty is installed but not open" · Open Witty |
| Only Witty | Notch: "Dictation needs Parla" + Get Parla | "Dictation needs Parla" · Download Parla | — |
| Only Parla | Parla as today | — | "Show your dictation in the notch" · Download Witty… (macOS 15+ only) |

Download URLs: Parla `https://github.com/wannabeepolymath/parla/releases/latest`; Witty `https://github.com/wannabeepolymath/myApps/releases/tag/witty`.

## The link

- **Transport:** a Unix domain stream socket that Parla listens on at `~/Library/Application Support/Parla/link.sock`. Directory mode `0700`, socket mode `0600`. Parla removes a stale socket file at start. No network, no port.
- **Who connects:** Witty. It connects at launch, when `NSWorkspace.didLaunchApplicationNotification` reports Parla, and retries every 2 s for 10 s after launching Parla itself. No polling otherwise.
- **Peer check (both sides, before reading any message):** get the peer's audit token with `getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN)`, make a `SecCode` from it, and check it against the requirement
  `anchor apple generic and certificate leaf[subject.OU] = "<own team ID>" and identifier "<peer bundle ID>"`.
  Own team ID comes from the app's own signature at runtime (`SecCodeCopySelf` → `kSecCodeInfoTeamIdentifier`); nothing is hard-coded. Bundle IDs: Witty `app.heywitty.witty`, Parla `io.github.wannabeepolymath.parla`. An unsigned or mismatched peer is closed silently. Debug builds only: `PARLA_LINK_ALLOW_UNSIGNED=1` skips the check.
- **Framing:** one JSON object per line, UTF-8, max 16 KiB per line; a longer line closes the connection. Unknown `t` values are ignored (forward compatible).
- **Version:** `v: 1`. A peer with a different major version gets no messages beyond `hello`; Witty shows "Update Parla" (or Parla shows nothing).

### Messages

Parla → Witty

| `t` | fields | when |
|---|---|---|
| `hello` | `v`, `ready: Bool`, `reason?: "model" \| "permissions" \| "safeStart" \| "meeting"` | on connect, and whenever `ready`/`reason` changes |
| `state` | `s`, `text?` | every HUD state change while Witty's notch is available |

`s` values map 1:1 from Parla's `HUDState`: `listening`, `command`, `handsFree`, `preview` (+`text`), `transcribing`, `polishing`, `done`, `savedToHistory`, `cleanedInHistory`, `rawFallback` (+`text` = reason), `cancelled`, `error` (+`text`), `notice` (+`text`), `idle`.
`speculativePreview` is sent as `preview` with its text. Canceled-capture Undo/Copy/Discard is **not** sent: it has buttons and stays in Parla's pill.

Witty → Parla

| `t` | fields | when |
|---|---|---|
| `hello` | `v`, `notch: Bool` | on connect |
| `notch` | `available: Bool` | notch hidden (full-screen app, locked screen, display without notch surface) or back |

Both directions (key sharing, see below): `share`, `keyIndex`, `keyWant`, `keyPut`.

### What Witty shows (existing `notch.activity(.dictation, …)` API)

| Parla state | Witty notch |
|---|---|
| `listening` / `command` | title "Dictating" / "Command", `indicator: .dictationDashes`, recording |
| `handsFree` | "Dictating (hands-free)", recording |
| `preview` | "Dictating" with `detail: text` (the existing taller layout) |
| `transcribing` | "Transcribing" |
| `polishing` | "Cleaning up" |
| `done`, `idle` | clear the dictation notice |
| `savedToHistory`, `cleanedInHistory` | `.activityCustomStatus` "Saved to Parla's history", dismiss |
| `rawFallback`, `error`, `notice` | `.activityCustomStatus` with the text, dismiss |
| `cancelled` | clear |
| socket closes while a state other than `idle`/`done` is shown | "Parla stopped", then Witty relaunches Parla |

Parla hides its pill while a verified Witty is connected **and** last said `notch: true`. Otherwise the pill behaves as today.

## Key sharing

- **Providers and where each app stores them**

| id | Witty (backend Keychain account) | Parla (`CredentialScope`) |
|---|---|---|
| `anthropic` | existing row | `.anthropic` |
| `openai` | existing row | `compatible("https://api.openai.com/v1")` |
| `openrouter` | existing row | `compatible("https://openrouter.ai/api/v1")` |
| `deepinfra` | existing row | `compatible("https://api.deepinfra.com/v1/openai")` |
| `google` | existing row | `compatible("https://generativelanguage.googleapis.com/v1beta/openai")` |
| `deepgram` | existing row | new `CredentialScope(account: "deepgram", baseURL: "https://api.deepgram.com")` |

- **Consent:** off until the owner agrees. Witty asks once, the first time the apps link: "Use the same keys in Witty and Parla?" (Share keys / Not now). Each app has a "Share keys with …" switch; flipping either sends `share {on}` and the other mirrors it. Witty sends `share {on}` after every `hello`; until it arrives Parla treats sharing as off for that connection.
- **Exchange:** values never travel until needed.
  1. With sharing on, each side sends `keyIndex {items: [{p, fp}]}`: provider id and the first 16 hex chars of SHA-256 of the key.
  2. Each side sends `keyWant {p: [ids]}` for providers the peer has and it lacks; the peer answers one `keyPut {p, key}` per id.
  3. Same provider, different `fp`: nothing is copied. Both apps show "Witty and Parla have different <Provider> keys" with Use Witty's / Use Parla's; the chosen side sends `keyPut`.
  4. A later save in either app sends `keyPut` straight away, so the newest save wins.
  5. The receiver stores every `keyPut` it gets.
  6. A key removed in either app while linked and sharing sends `{"t":"keyRemove","p":"openai","fp":"…"}` with the removed
     key's fingerprint; the receiver removes its copy only when it holds that same key, and never sends it back. A removal
     while the apps aren't linked isn't remembered: the next index brings the key back. Witty keeps a key whose row
     switch is off out of all of this (`witty.parla.unsharedKeys`).
- **Saving a received key:** through each app's normal save path. Witty: `PUT /local/keys` (checks the key with the provider; a rejected key is not stored, and the sender's row shows "Witty rejected this key"). Parla: `CredentialStore.replace`. A received key never changes which provider Parla's cleanup uses; on Witty, the existing rule applies (roles move only when the brain's provider has no key).
- Keys never appear in logs, diagnostics, crash reports, settings files or notifications.

## Edge cases

1. Parla launches or quits while the other app is mid-dictation: the recording belongs to Parla; if Parla dies, it is lost, Witty shows "Parla stopped" and relaunches Parla.
2. Witty quits while Parla records: the socket closes; Parla shows its pill at once, in the current state.
3. "Installed" means a Launch Services hit for the bundle ID whose path is not in the Trash and not on a mounted read-only volume.
4. Password field focused: Parla refuses as today; the notch shows Parla's error text.
5. Older Witty (fn+Control dictation) next to new Parla: double dictation. Only updating Witty fixes it; Parla's Witty card says "Update Witty" when a Witty `hello` reports a lower `v`.
6. Two Mac user accounts: each has its own socket file, so nothing crosses users.
7. Parla source builds are not team-signed, so they never link outside Debug builds.

## Open decisions (the plans use these defaults)

1. Witty keeps a minimal fn listener only to show "Dictation needs Parla" when Parla is missing. (Alternative: no listener.)
2. Screen handoff loses its dictation recorder (typed input only) and the tour's dictation practice step is removed.
3. Parla uses OpenAI, OpenRouter, DeepInfra and Google keys for cleanup through their OpenAI-compatible endpoints. Cloud transcription with Deepgram or Gemini in Parla is a separate, later plan; this one only stores and syncs those keys.
4. The busy notch: a Parla dictation replaces whatever compact notice Witty shows, but never opens over an expanded Witty panel (text input or reply); then Parla's pill shows instead (`notch: false`).
