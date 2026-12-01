import Foundation
import ParlaCore

// parla-eval notes <folder> --route onDevice|provider
//   Each subfolder holds transcript.json and reference.md (written by a person, before reading the notes).
//   Writes notes.<route>.json, review.<route>.csv and stats.<route>.json beside them. A review sheet that
//   already exists is kept, never overwritten: it may hold a person's answers.
// parla-eval notes --score <folder>
//   Reads the filled sheets and prints the counts and the lane 15 gates, per arrangement.
//
// The provider route reads the provider, model and base URL from settings.json and the key only from the
// environment (ANTHROPIC_API_KEY, or the variable named by cleanup.apiKeyEnvVar). Never Keychain.

/// A credential backend with nothing in it, so a command-line run can never reach Keychain.
private struct NoKeychain: CredentialBackend {
    func status(_ scope: CredentialScope) -> CredentialStatus { .missing }
    func read(_ scope: CredentialScope, interactive: Bool) -> CredentialRead { .missing }
    func add(_ value: String, scope: CredentialScope, interactive: Bool) -> CredentialMutation { .denied }
    func update(_ value: String, scope: CredentialScope, interactive: Bool) -> CredentialMutation { .denied }
    func delete(_ scope: CredentialScope) -> CredentialMutation { .denied }
}

private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0, last: String?
    func record(_ error: Error?) { lock.withLock { count += 1; if let error { last = String(describing: error) } } }
    var snapshot: (calls: Int, lastError: String?) { lock.withLock { (count, last) } }
}

private func fail(_ message: String) -> Int32 {
    FileHandle.standardError.write(Data("notes: \(message)\n".utf8))
    return 2
}

private func recordings(_ folder: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
}

func runNotes(_ arguments: [String]) async -> Int32 {
    var args = arguments.filter { $0 != "notes" }
    func option(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        defer { args.removeSubrange(i...(i + 1)) }
        return args[i + 1]
    }
    let scoring = args.contains("--score")
    args.removeAll { $0 == "--score" }
    let route = option("--route")
    guard args.count == 1 else { return fail("usage: parla-eval notes <folder> --route onDevice|provider | parla-eval notes --score <folder>") }
    let folder = URL(fileURLWithPath: args[0], isDirectory: true)
    guard let subfolders = try? recordings(folder) else { return fail("cannot read \(folder.path)") }
    return scoring ? score(subfolders) : await generate(subfolders, route: route)
}

private func score(_ subfolders: [URL]) -> Int32 {
    var printed = false
    defer { if !printed { print("no review sheets found") } }
    for arrangement in NoteEval.arrangements {
        var found: [NoteEval.Recording] = []
        for dir in subfolders {
            let sheetURL = dir.appendingPathComponent("review.\(arrangement).csv")
            guard let csv = try? String(contentsOf: sheetURL, encoding: .utf8) else { continue }
            do {
                let stats = try JSONDecoder().decode(NoteEval.Stats.self,
                                                     from: Data(contentsOf: dir.appendingPathComponent("stats.\(arrangement).json")))
                found.append(.init(name: dir.lastPathComponent, sheet: try NoteEval.score(sheet: csv), stats: stats))
            } catch {
                return fail("\(dir.lastPathComponent), \(arrangement): \(error)")
            }
        }
        if !found.isEmpty { printed = true; print(NoteEval.report(arrangement: arrangement, recordings: found) + "\n") }
    }
    return 0
}

private func generate(_ subfolders: [URL], route: String?) async -> Int32 {
    let model: NoteModel, name: String, windowBytes: Int
    switch route {
    case "onDevice":
        guard let onDevice = NoteModels.onDevice() else {
            return fail("Apple Intelligence is not available on this Mac: "
                + (LocalCleanupNative.availability([])?.message ?? "unknown reason") + " Use --route provider, or run on a Mac that has it.")
        }
        (model, name, windowBytes) = (onDevice, "Apple Intelligence", NoteGenerator.onDeviceWindowBytes)
    case "provider":
        let env = ProcessInfo.processInfo.environment
        let credentials = CredentialStore(backend: NoKeychain())
        var settings = SettingsStore(credentials: credentials).load()
        settings.notesRoute = "provider" // this run only; settings.json is never written
        let variable = settings.cleanup.provider == "openai-compatible" ? settings.cleanup.apiKeyEnvVar : "ANTHROPIC_API_KEY"
        if let variable, (env[variable] ?? "").isEmpty {
            return fail("set \(variable) in the environment; the command line never reads Keychain.")
        }
        do { (model, name) = try NoteModels.provider(settings: settings, env: env, credentials: credentials) }
        catch { return fail(String(describing: error)) }
        windowBytes = NoteGenerator.providerWindowBytes
    default:
        return fail("choose --route onDevice or --route provider")
    }
    let arrangement = route!
    var code: Int32 = 0
    for dir in subfolders {
        let label = dir.lastPathComponent
        let sheetURL = dir.appendingPathComponent("review.\(arrangement).csv")
        if FileManager.default.fileExists(atPath: sheetURL.path) { print("\(label): kept, review.\(arrangement).csv exists"); continue }
        do {
            let transcript = try JSONDecoder().decode(NoteTranscript.self, from: Data(contentsOf: dir.appendingPathComponent("transcript.json")))
            let reference = NoteEval.referenceLines(try String(contentsOf: dir.appendingPathComponent("reference.md"), encoding: .utf8))
            let log = CallLog()
            let counted: NoteModel = { system, user in
                do { let reply = try await model(system, user); log.record(nil); return reply }
                catch { log.record(error); throw error }
            }
            let clock = ContinuousClock(), started = clock.now
            let document: NoteDocument
            do {
                document = try await NoteGenerator.generate(transcript: transcript, kinds: NoteKind.all, fixedKind: nil, windowBytes: windowBytes,
                    route: arrangement, modelName: name, now: Int64(Date().timeIntervalSince1970 * 1_000_000_000), model: counted)
            } catch {
                // Provider errors arrive already redacted by NoteModels; nothing here prints a key.
                print("\(label): no notes (\(error)); last model error: \(log.snapshot.lastError ?? "none")"); code = 1; continue
            }
            let elapsed = started.duration(to: clock.now)
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            let stats = NoteEval.stats(document: document, transcript: transcript, modelCalls: log.snapshot.calls, seconds: seconds)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(document).write(to: dir.appendingPathComponent("notes.\(arrangement).json"))
            try encoder.encode(stats).write(to: dir.appendingPathComponent("stats.\(arrangement).json"))
            try Data(NoteEval.reviewSheet(document: document, transcript: transcript, reference: reference).utf8)
                .write(to: sheetURL, options: .withoutOverwriting)
            print("\(label): \(stats.items) items, \(stats.dropped) dropped, \(stats.incompleteWindows) incomplete windows, "
                + "\(stats.modelCalls) model calls, \(String(format: "%.1f", stats.seconds)) s")
        } catch {
            print("\(label): skipped (\(error))"); code = 1
        }
    }
    return code
}
