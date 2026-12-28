import Foundation

/// The production finalization boundary. Native probes and storage stay in the
/// caller; tests drive the same queue, recognition, cleanup and delivery order.
public enum DictationProcessing {
    public static func final<Context>(operation: PendingOperation, samples: [Float], window: StreamWindow?,
        prepare: () async -> RecognitionHandle?,
        fallback: () async -> RecognitionHandle? = { nil },
        unavailable: () async -> Void = {},
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        observed: ((RecognitionHandle, RecognitionFinalResult) -> Void)? = nil,
        recognized: (RecognitionHandle, String?) async -> Context?,
        clean: (Context) async -> (text: String, failure: String?),
        completed: (Context, String, String?) async -> Void) async {
        guard !operation.shouldAbort else { return }
        let started = now()
        let setup = operation.diagnostics?.begin(.finalizationSetup)
        let prepared = await prepare()
        setup?.end()
        guard !operation.shouldAbort else { return }
        operation.advance(.recognizing)
        var attempt: (handle: RecognitionHandle, result: RecognitionFinalResult)?
        if let handle = prepared {
            operation.diagnostics?.recognition(request: handle.request, resolved: true)
            let result = await handle.finalResult(samples: samples, window: window, shouldAbort: { operation.shouldAbort }, diagnostics: operation.diagnostics,
                                                  temporaryTerms: operation.temporaryTerms)
            if result.text != nil, (handle.client as? CloudRecognition)?.lastFallback != nil {
                operation.diagnostics?.update { $0.recognition?.fallbackEngine = .whisper }
            }
            attempt = (handle, result)
        }
        guard !operation.shouldAbort else { return }
        // The chosen engine never started, or it failed while a second wait is still reasonable.
        let retry = attempt.map { $0.result.engineFailed && now() - started < 30 } ?? (Pipeline.recognitionSkip(samples: samples) == nil)
        if retry, !Task.isCancelled {
            let deadline = attempt == nil ? .infinity : started + 90
            attempt = await second(operation: operation, samples: samples, fallback: fallback, expired: { now() >= deadline }) ?? attempt
            guard !operation.shouldAbort else { return }
        }
        guard let (handle, recognition) = attempt else { await unavailable(); return }
        observed?(handle, recognition)
        guard let context = await recognized(handle, recognition.text), !operation.shouldAbort else { return }
        operation.advance(.cleaning)
        let cleanup = operation.diagnostics?.begin(.cleanup)
        let result = await clean(context)
        cleanup?.end()
        // Pipeline deliberately catches failures and cancellation. Its raw/local
        // fallback does not grant a discarded operation delivery authority.
        guard !operation.shouldAbort else { return }
        await completed(context, result.text, result.failure)
    }
    /// One attempt with the fallback engine, or nil to keep the first engine's own outcome. The first engine has exited.
    private static func second(operation: PendingOperation, samples: [Float], fallback: () async -> RecognitionHandle?,
                               expired: @escaping () -> Bool) async -> (handle: RecognitionHandle, result: RecognitionFinalResult)? {
        var before: DiagnosticRecord?
        operation.diagnostics?.update { before = $0 }
        var won: (handle: RecognitionHandle, result: RecognitionFinalResult)?
        if let handle = await fallback(), !operation.shouldAbort {
            let result = await handle.finalResult(samples: samples, window: nil,
                shouldAbort: { operation.shouldAbort || expired() }, diagnostics: operation.diagnostics)
            if result.text != nil, !Task.isCancelled { won = (handle, result) }
        }
        if let before { operation.diagnostics?.recognitionFallback(won?.handle.request.selection.engine, before: before) }
        return won
    }
    public static func stream(operation: PendingOperation, handle: RecognitionHandle, samples: [Float],
                              pass: RecognitionHandle.Pass, sampleRange: Range<Int>? = nil, capturing: @escaping () -> Bool) async -> String? {
        guard !operation.shouldAbort, capturing() else { return nil }
        operation.advance(.recognizing)
        let result = await handle.recognize(samples, pass: pass, sampleRange: sampleRange, shouldAbort: { operation.shouldAbort || !capturing() }, diagnostics: operation.diagnostics,
                                            temporaryTerms: operation.temporaryTerms)
        return operation.shouldAbort || !capturing() ? nil : result.text
    }

    public static func command(operation: PendingOperation, handle: RecognitionHandle, samples: [Float]) async -> String? {
        guard !operation.shouldAbort else { return nil }
        operation.advance(.recognizing)
        return await handle.commandResult(samples: samples, shouldAbort: { operation.shouldAbort }, diagnostics: operation.diagnostics).text
    }

    public static func transform(operation: PendingOperation,
                                 request: () async throws -> String) async -> (text: String, failure: String?)? {
        guard !operation.shouldAbort else { return nil }
        operation.advance(.cleaning)
        let cleanup = operation.diagnostics?.begin(.cleanup); defer { cleanup?.end() }
        let result: (String, String?)
        do { result = (try await request(), nil) }
        catch { result = ("", IntentionalTransform.failureMessage(error)) }
        guard !operation.shouldAbort else { return nil }
        return result
    }

}

private extension RecognitionFinalResult {
    /// The engine itself failed and gave no text. A revoked pass doesn't count, except Parakeet's own time limit.
    var engineFailed: Bool {
        let pass: RecognitionPassResult?
        switch provenance {
        case .pass(let result): pass = result
        case .assembled(_, _, let tail, _): pass = tail
        case .skipped, .canceled: pass = nil
        }
        guard text == nil, let pass, case .failed(let reason) = pass.native else { return false }
        return !pass.canceled || reason == .deadline
    }
}
