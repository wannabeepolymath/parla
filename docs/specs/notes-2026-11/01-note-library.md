# Lane 01 — Note library (core)

Wave 1 · Risk: Low · Depends on: nothing

## Goal

A folder-per-note store that lists, creates, updates and removes notes. Pure Foundation, no
capture, no model calls, so it is shared with iOS later.

## Decisions

- **Folder per note, no index file.** `list()` scans the `notes/` directory. `// ponytail:` a
  directory scan is fine to about a thousand notes; add an index when listing is measurably slow.
- **`Codable` JSON for these files.** The meeting ledger avoids `JSONDecoder` because a decoded
  ledger row carries file authority. These files carry none: they are derived, and a bad one costs
  a regenerate. Every read is size-capped before decoding.
- **Atomic replace** with `Data.write(to:options:.atomic)`.
- **The old single meeting slot is adopted in place.** If `Application Support/Parla/meeting-session`
  holds a session, the app (lane 02) creates a note whose `legacyRecording` is true. Nothing moves
  on disk: the ledger binds its root directory identity (`Ledger.root`).

## Files owned

- `Sources/ParlaCore/NoteLibrary.swift` (new)
- `Tests/ParlaCoreTests/NoteLibraryTests.swift` (new)
- `fixtures/notes-v1.json` (new: `"version": 1` and `record`, one example `note.json`)

## Constraints found in the code

- The recording store accepts a root at most 12 path components deep
  (`MeetingStorageProfile.pathComponents`) and creates only the last two missing directories.
  `create` must therefore make `notes/<id>/` itself; the store makes `recording/`.
- The store refuses to open if its root holds any file it does not expect
  (`MeetingSessionStore` audit). Nothing from this lane may ever be written inside `recording/`,
  including temporary files.

## Interface

```swift
public struct NoteRecord: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case recording, saved, transcribing, writing, ready, failed }
    public struct Source: Codable, Equatable, Sendable { public let label: String; public let kind: String } // "microphone" | "application"
    public let id: UUID
    public let created: Int64            // wall clock, nanoseconds since 1970
    public var title: String             // "" until the first notes pass names it
    public var titleEdited: Bool
    public var durationMs: Int64
    public var sources: [Source]
    public var kind: String              // lane 06 id; "" until known
    public var kindChosen: String?       // set when the user picks a kind
    public var status: Status
    public var failure: String?          // short user-facing reason when status == .failed
    public var failedStep: String?       // "transcript" | "notes"; what Retry re-runs
    public var route: String             // "onDevice" | "provider" | "off"
    public var continues: UUID?          // previous part of a long recording
    public var checked: [String]         // ids of ticked task items
    public var audioKept: Bool           // Mac: a copy of the ledger's keep flag, which wins. Phones: the flag itself
    public var audioExpires: Int64?      // wall clock ns; nil when kept or already gone
    public var legacyRecording: Bool
    public var schema: Int               // 1
}

public struct NoteLibrary: Sendable {
    public enum Failure: Error, Equatable { case missing, tooLarge, unreadable, exists }
    public static let recordBytes = 65_536, transcriptBytes = 2_097_152, notesBytes = 524_288
    public init(root: URL, legacyRecordingRoot: URL?)
    public func create(_ record: NoteRecord) throws
    public func list() throws -> (notes: [NoteRecord], unreadable: Int)   // newest first
    public func load(_ id: UUID) throws -> NoteRecord
    @discardableResult public func update(_ id: UUID, _ change: (inout NoteRecord) -> Void) throws -> NoteRecord
    public func recordingRoot(_ id: UUID) throws -> URL
    public func readTranscript(_ id: UUID) throws -> Data?
    public func writeTranscript(_ id: UUID, _ data: Data) throws
    public func readNotes(_ id: UUID) throws -> Data?
    public func writeNotes(_ id: UUID, _ data: Data, keepPrevious: Bool) throws  // true only on a kind switch: old file becomes notes.previous.json
    public func restorePreviousNotes(_ id: UUID) throws -> Bool  // swaps notes.json and notes.previous.json
    public func remove(_ id: UUID) throws
}
```

## Behaviour

- `create` makes `notes/<id>/` with mode `0700` and writes `note.json`. An existing folder throws
  `.exists`.
- `list` returns every folder whose name is a UUID and whose `note.json` decodes within
  `recordBytes`. Others are counted in `unreadable` and left alone.
- `update` loads, applies the change, writes atomically and returns the new record. The `id`,
  `created` and `schema` fields cannot change.
- `recordingRoot` returns `notes/<id>/recording`, or `legacyRecordingRoot` when
  `legacyRecording` is true.
- `write*` refuses data over its cap with `.tooLarge` and leaves the existing file untouched.
- `remove` deletes the whole note folder. **The caller must already have finished the recording
  store's own delete** (lane 02). A legacy note removes only its `notes/<id>/` folder.

## Tests first

`NoteLibraryTests`:

- `testCreateThenListReturnsNewestFirst` — three records with increasing `created`; `list().notes`
  ids are in reverse order.
- `testCreateTwiceThrowsExists`.
- `testUpdatePersistsAndKeepsIdentity` — a change that sets `title` is visible after a fresh
  `NoteLibrary(root:)`; an attempt to change `created` inside the closure is ignored.
- `testOversizedTranscriptIsRefusedAndOldFileKept` — write 10 bytes, then
  `transcriptBytes + 1` bytes throws `.tooLarge`; reading returns the 10 bytes.
- `testUnreadableFolderIsCountedNotThrown` — a folder with garbage `note.json` gives
  `unreadable == 1` and does not appear in `notes`.
- `testWriteNotesKeepsPreviousOnlyWhenAskedAndRestoreSwaps`.
- `testRecordMatchesFixture` — the fixture's `record` decodes and re-encodes to an equal JSON value.
- `testRecordingRootUsesLegacyRootWhenFlagged`.
- `testRemoveDeletesFolder` and `testRemoveMissingThrowsMissing`.

## Acceptance

All tests in `NoteLibraryTests` pass. No other target changes. Nothing in the app uses the type yet.
