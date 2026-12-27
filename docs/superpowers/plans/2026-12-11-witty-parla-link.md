# Parla side of the Witty link — Implementation Plan

> Parla-side implementation merged (tasks 1–6); qualification with the external app is separate.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Parla serves a local socket that Witty connects to, sends its dictation states so Witty can draw them in the notch (hiding Parla's own pill while it does), shows a Download/Open Witty section, gets a Keys page for the same six providers Witty has, and syncs those keys with Witty.

**Architecture:** `ParlaCore/WittyLinkProtocol.swift` holds the message codec and line framer (pure, unit-tested). `Parla/WittyLink.swift` owns the listening socket, peer signature check and one connection at a time. `HUD.show(_:)` forwards each state to the link; when Witty has said `notch: true`, the pill stays hidden. Keys use the existing `CredentialStore` with the scopes AI Cleanup already uses.

**Tech Stack:** Swift / SwiftPM, XCTest (`Tests/ParlaCoreTests`, `Tests/ParlaTests`), AppKit + SwiftUI Hub.

**Spec:** `docs/superpowers/specs/2026-12-11-witty-parla-link-design.md` (same file in the Witty repo). Clickable design: `docs/superpowers/specs/witty-parla-link-design/index.html` (Parla Hub tab).

## Global Constraints

- Bundle IDs: Parla `io.github.wannabeepolymath.parla`, Witty `app.heywitty.witty`.
- Socket: `~/Library/Application Support/Parla/link.sock`; directory mode 0700, socket mode 0600; unlink a stale file before `bind`; one client at a time (a new verified client replaces the old).
- Protocol `v: 1`; one JSON object per line; max 16 KiB per line; unknown `t` ignored; other major `v` → close.
- Peer requirement: `anchor apple generic and certificate leaf[subject.OU] = "<own team ID>" and identifier "app.heywitty.witty"`; team ID read at runtime from Parla's own signature. Unsigned dev builds: link disabled (log once, no socket).
- Witty download URL: `https://github.com/wannabeepolymath/myApps/releases/tag/witty`.
- Parla never launches Witty. Without Witty, nothing in Parla changes.
- Never log or persist dictated text or key values from the link. Do not push.
- Tests: `swift test --filter <TestCase>` from the repo root.

## Review Focus

1. **Witty quits while Parla is mid-dictation** → Parla's pill reappears at once for the rest of that dictation; the text is still inserted. Test in Task 2.
2. **Two Parla instances (old copy + new) start** → the second fails `bind` on a live socket and runs without the link, no crash, no deleted socket. Test in Task 1.
3. **A local process that is not Witty connects** → closed before any state is sent. Test in Task 1.
4. **Witty sends `notch:false`** (its panel is open) mid-dictation → pill shows again from the next state. Test in Task 2.
5. **Parla's speech model is missing at launch** → `hello` says `ready:false, reason:"model"`, and flips to `ready:true` when the model finishes installing without a reconnect. Test in Task 3.

---

### Task 1: Protocol and socket server

**Files:**
- Create: `Sources/ParlaCore/WittyLinkProtocol.swift`
- Create: `Sources/Parla/WittyLink.swift`
- Modify: `Sources/Parla/main.swift` (start the link after the HUD exists)
- Test: `Tests/ParlaCoreTests/WittyLinkProtocolTests.swift`, `Tests/ParlaTests/WittyLinkTests.swift`

**Interfaces:**
- Produces (ParlaCore, `public`):
  - `enum WittyLinkMessage: Equatable { case hello(v: Int, notch: Bool); case notch(available: Bool); case share(on: Bool); case keyIndex([LinkKeyFingerprint]); case keyWant([String]); case keyPut(provider: String, key: String) }` — what Witty sends.
  - `enum ParlaLinkOutgoing: Equatable { case hello(ready: Bool, reason: String?); case state(String, text: String?); case share(on: Bool); case keyIndex([LinkKeyFingerprint]); case keyWant([String]); case keyPut(provider: String, key: String) }` with `func encoded() -> Data` (adds `\n`, `v: 1` on hello).
  - `struct LinkKeyFingerprint: Codable, Equatable { let p: String; let fp: String }` and `static func LinkKeyFingerprint.of(_ key: String) -> String` (first 16 lowercase hex of SHA-256, CryptoKit).
  - `struct LinkLineFramer { mutating func append(_ data: Data) throws -> [Data] }`, throws `LinkError.lineTooLong` past 16_384 bytes.
  - `static func WittyLinkMessage.decode(_ line: Data) -> WittyLinkMessage?`.
- Produces (Parla): `@MainActor final class WittyLink { static let shared; var isConnected: Bool; var wittyShowsNotch: Bool; var onMessage: (WittyLinkMessage) -> Void; func start(); func send(_ m: ParlaLinkOutgoing); init(socketPath:, verifier: LinkPeerVerifying) }` and `protocol LinkPeerVerifying { func verify(socket: Int32) -> Bool }` (live: `LOCAL_PEERTOKEN` audit token → `SecCodeCopyGuestWithAttributes` → `SecCodeCheckValidity`).

- [ ] **Step 1: Write the failing tests**

```swift
func testFingerprintIsFirst16HexOfSHA256() {
    XCTAssertEqual(LinkKeyFingerprint.of("abc"), "ba7816bf8f01cfea")
}
func testDecodesNotchAndIgnoresUnknown() {
    XCTAssertEqual(WittyLinkMessage.decode(Data(#"{"t":"notch","available":false}"#.utf8)), .notch(available: false))
    XCTAssertNil(WittyLinkMessage.decode(Data(#"{"t":"later"}"#.utf8)))
}
func testFramerRejectsOversizeLine() {
    var f = LinkLineFramer()
    XCTAssertThrowsError(try f.append(Data(repeating: 0x61, count: 16_385)))
}
func testStateEncodesWithoutTextWhenNil() {
    XCTAssertEqual(String(decoding: ParlaLinkOutgoing.state("transcribing", text: nil).encoded(), as: UTF8.self), #"{"s":"transcribing","t":"state"}"# + "\n")
}
// ParlaTests (temp socket path)
func testUnverifiedPeerIsClosedBeforeAnySend() { /* RejectingVerifier; client reads EOF, receives 0 bytes */ }
func testSecondServerOnLiveSocketDoesNotStealIt() { /* start A, start B on same path → B.isListening == false, A still accepts */ }
func testSocketFileIs0600AndDirectory0700() { /* stat both */ }
```

  Encode with `JSONEncoder` and `.sortedKeys` so the expected string above is stable.
- [ ] **Step 2: Run** `swift test --filter WittyLinkProtocolTests` and `swift test --filter WittyLinkTests` — FAIL.
- [ ] **Step 3: Implement.** Live-socket check before unlinking: try `connect`; only unlink when it fails with `ECONNREFUSED`/`ENOENT`. Read on a `DispatchSource`; hop to the main actor for callbacks. On a verified connection, send `hello` (Task 3 supplies `ready/reason`; until then `ready: true`).
- [ ] **Step 4: Run** both — PASS.
- [ ] **Step 5: Commit** "Witty link: socket server, framing, signature check"

### Task 2: Send dictation states; hide the pill while Witty draws them

**Files:**
- Modify: `Sources/Parla/HUD.swift` (`show(_:)` at ~303, `settle()`, `collapse`)
- Create: `Sources/ParlaCore/WittyLinkState.swift` (pure mapping)
- Test: `Tests/ParlaCoreTests/WittyLinkStateTests.swift`, `Tests/ParlaTests/HUDWittyForwardingTests.swift`

**Interfaces:**
- Consumes: `WittyLink.shared.send`, `.isConnected`, `.wittyShowsNotch` (Task 1).
- Produces: `public func linkState(for state: HUDState) -> (s: String, text: String?)?` mapping, exactly as the spec's table:
  - `.listening(command: false)` → `"listening"`, `.listening(command: true)` → `"command"`, `.handsFree` → `"handsFree"`, `.preview(t)` → `"preview", t`, `.speculativePreview(u)` → `"preview"` with the update's display text, `.transcribing` → `"transcribing"`, `.polishing` → `"polishing"`, `.done` → `"done"`, `.savedToHistory` → `"savedToHistory"`, `.cleanedInHistory` → `"cleanedInHistory"`, `.rawFallback(r)` → `"rawFallback", r`, `.cancelled` → `"cancelled"`, `.error(m)` → `"error", m`, `.notice(m)` → `"notice", m`; preview text trimmed to the last 200 characters.
  - HUD rule: when `isConnected && wittyShowsNotch`, `show(_:)` sends the state and leaves the panel ordered out (idle 44×10 pill hidden too). Otherwise unchanged behaviour. `settle()` sends `"idle"`. The canceled-capture undo UI always uses Parla's own pill.

- [ ] **Step 1: Write the failing tests**: `testEveryHUDStateMaps` (one assertion per case above), `testPreviewTrimmedTo200`, `testPillHiddenWhileWittyShowsNotch`, `testPillReturnsWhenWittyDisconnectsMidDictation` (connected → `.listening` hidden → disconnect → `.transcribing` makes panel visible), `testNotchFalseShowsPillFromNextState`, `testCanceledCaptureStillUsesPill`.
- [ ] **Step 2: Run** `swift test --filter WittyLinkStateTests` and `--filter HUDWittyForwardingTests` — FAIL.
- [ ] **Step 3: Implement** the mapping and the HUD hook (one guard at the top of `show(_:)` after the send; keep `isVisible`-dependent code paths the same).
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** "Send dictation states to Witty; hide the pill while Witty shows them"

### Task 3: Readiness in `hello`

**Files:**
- Create: `Sources/Parla/WittyLinkReadiness.swift`
- Modify: `Sources/Parla/WittyLink.swift` (send `hello` from readiness; resend on change)
- Test: `Tests/ParlaTests/WittyLinkReadinessTests.swift`

**Interfaces:**
- Produces: `struct WittyLinkReadiness: Equatable { let ready: Bool; let reason: String? }` and `static func evaluate(modelInstalled: Bool, micAllowed: Bool, accessibilityAllowed: Bool, safeStart: Bool, meetingActive: Bool) -> WittyLinkReadiness` — first failing check wins in this order: `safeStart` → `"safeStart"`, `!modelInstalled` → `"model"`, `!micAllowed || !accessibilityAllowed` → `"permissions"`, `meetingActive` → `"meeting"` (the spec's four reasons).
- Wire the inputs from the existing model installer, permission checks, Safe Start flag and `MeetingSessionOwner`; call `WittyLink.shared.readinessChanged()` whenever any of them changes; it sends a new `hello` only when the value differs.

- [ ] **Step 1: Write the failing tests**: one per reason in the order above, `testMicOrAccessibilityMissingIsPermissions`, `testAllGoodIsReady`, `testModelInstallFlipsReadyWithoutReconnect` (fake link counts two hellos).
- [ ] **Step 2: Run** `swift test --filter WittyLinkReadinessTests` — FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** "Tell Witty whether Parla is ready to dictate"

### Task 4: Hub → General: Witty section

**Files:**
- Modify: `Sources/Parla/Hub/HubPages.swift` (`GeneralPage`: new `HubSection("Witty")` at the end)
- Create: `Sources/Parla/WittyPresence.swift`
- Test: `Tests/ParlaTests/WittyPresenceTests.swift`

**Interfaces:**
- Produces: `enum WittyCard: Equatable { case notInstalled, installedNotRunning, linked, linkedNoNotch }` from `WittyPresence.card(installed: Bool, running: Bool, linked: Bool, notch: Bool)`; installed check excludes `~/.Trash` and read-only volumes (same rule as Witty's `ParlaPresence`).
- Copy (uses `HubRow` / `HubSection`):

| case | row title | detail | button |
|---|---|---|---|
| notInstalled | Witty | A voice helper that sees your screen. With Witty installed, your dictation shows in the Mac's notch. | Download Witty |
| installedNotRunning | Witty | Installed. Open Witty to show dictation in the notch. | Open Witty |
| linked | Witty | Connected. Your dictation shows in Witty's notch. | Open Witty |
| linkedNoNotch | Witty | Connected. Witty's panel is open, so Parla shows its own pill for now. | Open Witty |

  Hide the section when `ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 15` (Witty needs macOS 15; Parla runs on 13.3+).
- Open Witty is an explicit user click (`NSWorkspace.openApplication`, activates = true); Parla never opens Witty on its own.

- [ ] **Step 1: Write the failing tests**: `testTrashCopyIsNotInstalled`, one test per table row for `card(...)`.
- [ ] **Step 2: Run** `swift test --filter WittyPresenceTests` — FAIL.
- [ ] **Step 3: Implement** presence + section.
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** "Hub: Download / Open Witty"

### Task 5: Keys page with Witty's six providers

**Files:**
- Modify: `Sources/Parla/Hub/HubWindow.swift` (`HubPage.keys = "Keys"`, icon `key`, sidebar group with AI Cleanup, subtitle "API keys for cleanup, shared with Witty when linked")
- Create: `Sources/Parla/Hub/HubKeysView.swift`
- Modify: `Sources/ParlaCore/Credentials.swift` (add `static let deepgram` scope and the provider map)
- Test: `Tests/ParlaCoreTests/LinkProviderScopeTests.swift`

**Interfaces:**
- Produces (ParlaCore): `public enum LinkProvider: String, CaseIterable { case anthropic, openai, openrouter, deepinfra, google, deepgram; public var scope: CredentialScope }`:
  - `anthropic` → `.anthropic`
  - `openai` → `.compatible("https://api.openai.com/v1")`
  - `openrouter` → `.compatible("https://openrouter.ai/api/v1")`
  - `deepinfra` → `.compatible("https://api.deepinfra.com/v1/openai")`
  - `google` → `.compatible("https://generativelanguage.googleapis.com/v1beta/openai")`
  - `deepgram` → `CredentialScope(account: "deepgram", baseURL: "https://api.deepgram.com")`
- Each row: provider name, status ("Saved" / "Not set"), Paste/Replace via `CredentialStore.replace(_:scope:)`, Remove via `remove(_:)`. Never shows the value. Deepgram row detail: "Saved for Witty. Parla's own transcription stays on this Mac." (cloud transcription is out of scope).
- After any save, call `WittyKeySync.shared.localSaved(.provider)` (Task 6; no-op until then).

- [ ] **Step 1: Write the failing tests**: `testScopesMatchCleanupScopes` (each `LinkProvider.scope` equals what AI Cleanup resolves for the same base URL via `CredentialScope.compatible`), `testDeepgramAccountName`.
- [ ] **Step 2: Run** `swift test --filter LinkProviderScopeTests` — FAIL.
- [ ] **Step 3: Implement** the enum, page and view (match the design's Parla Hub → Keys page).
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** "Hub: Keys page for the providers Witty uses"

### Task 6: Key sync with Witty

**Files:**
- Create: `Sources/Parla/WittyKeySync.swift`
- Modify: `Sources/Parla/Hub/HubKeysView.swift` ("Share keys with Witty" switch, shown only when linked; conflict card; "Shared with Witty" badge)
- Test: `Tests/ParlaTests/WittyKeySyncTests.swift`

**Interfaces:**
- Consumes: `WittyLink` (Task 1), `LinkProvider`, `LinkKeyFingerprint.of` (Tasks 1, 5), `CredentialStore`.
- Produces: `@MainActor final class WittyKeySync { static let shared; private(set) var sharing: Bool; private(set) var conflicts: [LinkProvider]; func handle(_ m: WittyLinkMessage); func setSharing(_ on: Bool); func localSaved(_ p: LinkProvider); func resolve(_ p: LinkProvider, useParla: Bool) }`.
  - Witty owns consent: Parla starts sharing only after Witty sends `share {on:true}`; the Parla switch sends `share` back so both sides agree.
  - On `share on` and on reconnect while sharing: send `keyIndex` of saved providers (`read(_, interactive: false)`; skip ones that need a prompt).
  - On `keyIndex` from Witty: providers only Witty has → `keyWant`; only Parla has → `keyPut`; both, same fp → nothing; both, different fp → add to `conflicts`, copy nothing.
  - On `keyWant` → `keyPut` for each held key. On `keyPut` → `CredentialStore.replace`, then remove from `conflicts`.
  - Removals are sent as `keyRemove` with the removed key's fingerprint (added after this plan; see the spec).

- [ ] **Step 1: Write the failing tests**: `testNotSharingSendsNothing`, `testMissingKeysFlowBothWays`, `testDifferentFingerprintsBecomeConflictAndCopyNothing`, `testResolveUseParlaSendsKeyPut`, `testLocalSaveSendsKeyPutOnlyWhenSharing`, `testKeyPutNeverLogged` (capture `Diagnostics` output; assert key absent).
- [ ] **Step 2: Run** `swift test --filter WittyKeySyncTests` — FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** "Share API keys with Witty"

### Task 7: Whole-branch check

- [ ] Run `swift test`.
- [ ] Manual (gpt-6.1-sol computer use): team-signed builds of both apps from their plan branches; walk each row of the spec's situation table, including Witty quitting mid-dictation and Parla in Safe Start.
- [ ] Commit fixes; do not push.
