import Foundation
import ParlaCore

// parla-eval notes <folder> --route onDevice|provider
//   Each subfolder holds transcript.json and reference.md (written by a person, before reading the notes).
//   Writes notes.<route>.json, review.<route>.csv and stats.<route>.json beside them, or failed.<route>.txt.
//   A recording that already has any of these for the route is skipped: a sheet may hold a person's answers.
// parla-eval notes --score <folder>
//   Reads the filled sheets and prints the counts and the lane 15 gates, per arrangement, listing every
//   recording that has no usable sheet.
//
// The provider route takes everything from the environment (NoteEval.providerSettings), never settings.json
// and never Keychain. `--model` overrides the notes default.
//
// ponytail: no locking. Do not run two evaluations at once on the same folder; the exclusive-create writes
// only stop one run from overwriting the other's files, not from both spending model calls.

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
    private var count = 0, last: Error?
    func record(_ error: Error?) { lock.withLock { count += 1; if let error { last = error } } }
    var snapshot: (calls: Int, lastError: Error?) { lock.withLock { (count, last) } }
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
    var args = Array(arguments.dropFirst()) // the subcommand token only; a folder may be named "notes"
    func option(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        defer { args.removeSubrange(i...(i + 1)) }
        return args[i + 1]
    }
    let scoring = args.contains("--score")
    args.removeAll { $0 == "--score" }
    let route = option("--route"), model = option("--model")
    guard args.count == 1 else { return fail("usage: parla-eval notes <folder> --route onDevice|provider [--model id] | parla-eval notes --score <folder>") }
    let folder = URL(fileURLWithPath: args[0], isDirectory: true)
    guard let subfolders = try? recordings(folder) else { return fail("cannot read \(folder.path)") }
    return scoring ? score(subfolders) : await generate(subfolders, route: route, model: model)
}

private func score(_ subfolders: [URL]) -> Int32 {
    func exists(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }
    var scored: [String: [NoteEval.Recording]] = [:], missing: [String: [String]] = [:]
    for arrangement in NoteEval.arrangements {
        let files = subfolders.map { dir in ["review", "stats", "notes"].map { dir.appendingPathComponent("\($0).\(arrangement).\($0 == "review" ? "csv" : "json")") }
            + [dir.appendingPathComponent("failed.\(arrangement).txt")] }
        guard files.joined().contains(where: exists) else { continue } // this arrangement was never run
        for (dir, urls) in zip(subfolders, files) {
            let name = dir.lastPathComponent
            if let reason = try? String(contentsOf: urls[3], encoding: .utf8) {
                missing[arrangement, default: []].append("\(name): generation failed: \(reason.trimmingCharacters(in: .whitespacesAndNewlines))"); continue
            }
            guard exists(urls[0]) else { missing[arrangement, default: []].append("\(name): no review.\(arrangement).csv"); continue }
            do {
                let stats = try JSONDecoder().decode(NoteEval.Stats.self, from: Data(contentsOf: urls[1]))
                let reference = NoteEval.referenceLines(try String(contentsOf: dir.appendingPathComponent("reference.md"), encoding: .utf8))
                let sheet = try NoteEval.score(sheet: String(contentsOf: urls[0], encoding: .utf8), stats: stats, reference: reference)
                scored[arrangement, default: []].append(.init(name: name, sheet: sheet, stats: stats))
            } catch {
                missing[arrangement, default: []].append("\(name): \(urls[0].lastPathComponent) unreadable: \(error)")
            }
        }
    }
    let reported = NoteEval.arrangements.filter { scored[$0] != nil || missing[$0] != nil }
    guard !reported.isEmpty else { print("no review sheets found"); return 0 }
    // Two arrangements are compared only on the recordings both have.
    let shared = reported.count == 2 ? Set(scored[reported[0], default: []].map(\.name)).intersection(scored[reported[1], default: []].map(\.name)) : nil
    for arrangement in reported {
        var found = scored[arrangement, default: []]
        if let shared {
            let left = found.filter { !shared.contains($0.name) }
            found.removeAll { !shared.contains($0.name) }
            if !left.isEmpty { print("\(arrangement): left out, not in both arrangements: \(left.map(\.name).joined(separator: ", "))") }
        }
        print(NoteEval.report(arrangement: arrangement, recordings: found, missing: missing[arrangement, default: []]) + "\n")
    }
    return missing.values.joined().isEmpty ? 0 : 1
}

private func generate(_ subfolders: [URL], route: String?, model chosenModel: String?) async -> Int32 {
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
        do {
            let chosen = try NoteEval.providerSettings(env: env, model: chosenModel)
            if let notice = chosen.notice { FileHandle.standardError.write(Data("notes: \(notice)\n".utf8)) }
            (model, name) = try NoteModels.provider(settings: chosen.settings, env: env, credentials: CredentialStore(backend: NoKeychain()))
        } catch { return fail(String(describing: error)) }
        windowBytes = NoteGenerator.providerWindowBytes
    default:
        return fail("choose --route onDevice or --route provider")
    }
    let arrangement = route!
    var code: Int32 = 0
    for dir in subfolders {
        let label = dir.lastPathComponent
        let sheetURL = dir.appendingPathComponent("review.\(arrangement).csv")
        let outputs = ["notes.\(arrangement).json", "stats.\(arrangement).json", "review.\(arrangement).csv", "failed.\(arrangement).txt"]
        // lstat, so a dangling symlink counts as existing too.
        if let kept = outputs.first(where: { (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent($0).path)) != nil }) {
            print("\(label): kept, \(kept) exists"); continue
        }
        func failed(_ message: String) {
            print("\(label): \(message)"); code = 1
            try? Data((message + "\n").utf8).write(to: dir.appendingPathComponent("failed.\(arrangement).txt"), options: .withoutOverwriting)
        }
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
                // Kind and status only: a provider body or refusal text never reaches the file or the console.
                failed("no notes: " + NoteEval.failureSummary(lastModelError: log.snapshot.lastError, calls: log.snapshot.calls)); continue
            }
            let elapsed = started.duration(to: clock.now)
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            let stats = NoteEval.stats(document: document, transcript: transcript, modelCalls: log.snapshot.calls, seconds: seconds)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(document).write(to: dir.appendingPathComponent("notes.\(arrangement).json"), options: .withoutOverwriting)
            try encoder.encode(stats).write(to: dir.appendingPathComponent("stats.\(arrangement).json"), options: .withoutOverwriting)
            try Data(NoteEval.reviewSheet(document: document, transcript: transcript, reference: reference).utf8)
                .write(to: sheetURL, options: .withoutOverwriting)
            print("\(label): \(stats.items) items, \(stats.dropped) dropped, \(stats.incompleteWindows) incomplete windows, "
                + "\(stats.modelCalls) model calls, \(String(format: "%.1f", stats.seconds)) s")
        } catch {
            failed("skipped (\(error))")
        }
    }
    return code
}
