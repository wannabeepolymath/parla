import SwiftUI
import ParlaCore

/// Desktop `Settings` through the desktop `SettingsStore`, as protected JSON in the app's own
/// Application Support (never the App Group). Keys go through `CredentialStore.shared`.
@MainActor final class AppSettings: ObservableObject {
    let store: SettingsStore
    @Published private(set) var current = Settings()
    @Published var error: String?
    init(root: URL) {
        store = SettingsStore(url: root.appendingPathComponent("settings.json"), credentials: .shared,
            atomicWrite: { try $0.write(to: $1, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) })
        reset()
    }
    /// Seeds a missing file, then reloads. iOS first run has no provider configured,
    /// so model cleanup starts off rather than failing every dictation.
    func reset() {
        if !FileManager.default.fileExists(atPath: store.url.path) {
            var first = Settings(); first.cleanupEnabled = false
            do { try store.save(first) } catch { self.error = "Could not create settings." }
        }
        reload()
    }
    func reload() { current = Self.normalized(store.load()); if let failure = store.lastError { error = "Settings could not be read: \(failure)" } }
    /// iOS moves the app container on update, so a saved catalog path follows today's models directory.
    nonisolated static func normalized(_ settings: Settings) -> Settings {
        var settings = settings
        if let path = settings.whisperModelPath, let model = ModelCatalog.model(atPath: path) { settings.whisperModelPath = ModelCatalog.path(for: model) }
        return settings
    }
    func update(_ body: (inout Settings) -> Void) {
        var next = current; body(&next)
        guard next != current else { return }
        do { try store.save(next) } catch { self.error = (error as? CredentialFailure)?.description ?? "Settings were not saved. Your previous settings are unchanged." }
        reload()
    }
    func binding<Value>(_ keyPath: WritableKeyPath<Settings, Value>) -> Binding<Value> {
        Binding(get: { self.current[keyPath: keyPath] }, set: { value in self.update { $0[keyPath: keyPath] = value } })
    }
}

/// The desktop core assembled for one iPhone dictation. No bundle ID or profile: iOS keyboards cannot learn the host app.
enum DictationEngine {
    /// The typed outcome, so a decode failure, an unready model and silence stay distinct.
    /// ponytail: the native outcome, not `RecognitionPassResult`, whose init is internal to ParlaCore.
    typealias Transcribe = ([Float]) async -> RecognitionNativeOutcome
    struct Outcome: Equatable {
        var raw: String
        var cleaned: String?
        var final: String
        var cleanupFailure: String?
    }
    /// 300 s of 16 kHz mono, the Android capture cap.
    static let maximumSamples = 300 * 16_000
    static let factory = RecognitionFactory(appleInstalledUse: { locale, operation in try await AppleSpeechSetup.installedUse(locale, operation) },
                                            languageHints: WhisperLanguageHints())

    /// Checked before the microphone opens so a missing model routes to Models, never to a key screen.
    static func recognitionIssue(_ settings: Settings) -> String? {
        switch RecognitionRequest(settings: settings).selection {
        case .whisper(let path): FileManager.default.fileExists(atPath: path) ? nil : "Download and select a speech model in Models before dictating."
        case .appleSpeech: nil
        // ponytail: iOS has no Cloud transcription; a Cloud engine read from settings is refused like Parakeet.
        case .parakeet, .cloud, .invalid: "Choose a speech model in Models before dictating."
        }
    }
    static func pipeline(_ settings: Settings, credentials: CredentialStore) -> Pipeline {
        Pipeline(outputSettings: settings, bundleID: nil, failureLogging: .contentFree) {
            try makeCleanupClient(settings: $0, env: [:], credentials: credentials, http: CleanupHTTP())
        }
    }

    /// Use the normal endpoint and Keychain scope, without any personal context or dictation metrics.
    static func testConnection(_ settings: Settings, credentials: CredentialStore, http: HTTPPosting = CleanupHTTP()) async -> String {
        guard !settings.usesAppleIntelligence else { return "Apple Intelligence runs on this iPhone." }
        do {
            let client = try makeCleanupClient(settings: settings, env: [:], credentials: credentials,
                                               http: http, usage: { _, _, _ in })
            let reply = try await client.clean(transcript: "hello world",
                                               context: CleanupContext(dictionary: [], snippets: [:], appName: nil))
            guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "The provider returned an empty response."
            }
            return "Connection works. The provider answered the test request."
        } catch let error as CleanupError where error.stopReason == .authentication {
            return "The provider rejected the key. Check it and save it again."
        } catch let error as CleanupError where error.statusCode == 429 {
            return "The provider is rate limiting requests. Try again later."
        } catch is CredentialFailure {
            return "Check the service address and save your API key again."
        } catch {
            return "Connection test failed. Check your connection, service address and model ID."
        }
    }
    /// Desktop floor first (no model load for silence). The handle derives the vocabulary prompt from its frozen request.
    static func recognize(_ samples: [Float], acquire: () async throws -> Transcribe) async throws -> String {
        if let skip = Pipeline.recognitionSkip(samples: samples) {
            throw ParlaError.message(skip == .minimumDuration ? "That recording was too short to transcribe." : "No speech was detected in that recording.")
        }
        let result = await (try await acquire())(samples)
        try Task.checkCancellation()
        switch result {
        case .canceled: throw CancellationError()
        case .completed(let payload):
            guard let text = Pipeline.transcriptProjection(payload.text) else { throw ParlaError.message("No speech was recognized in that recording.") }
            return text
        case .failed(.nativeDecode), .failed(.deadline), .failed(.appleSpeech), .failed(.parakeet):
            throw ParlaError.message("Speech recognition failed on this recording. Retry from History.")
        case .failed(.clientUnavailable), .failed(.preparationUnavailable), .failed(.unsupportedCapability):
            throw ParlaError.message("The speech model isn't ready. Open Models, then retry from History.")
        }
    }
    /// Never throws for cleanup: a failure keeps the raw text and carries the reason.
    static func finish(raw: String, pipeline: Pipeline) async -> Outcome {
        let (text, failure) = await pipeline.clean(transcript: raw)
        return Outcome(raw: raw, cleaned: failure == nil && pipeline.settings().outputMode != .raw ? text : nil, final: text, cleanupFailure: failure)
    }
    /// One handle per dictation, released when the closure is (Android parity: no idle resident model).
    static func localRecognizer(_ settings: Settings, operation: PendingOperation) async throws -> Transcribe {
        let handle: RecognitionHandle
        do { handle = try await factory.acquire(request: RecognitionRequest(settings: settings).onDevice, shouldAbort: { operation.shouldAbort }, operation: operation) }
        catch is CancellationError { throw CancellationError() }
        catch let refusal as AppleSpeechRefusal { throw ParlaError.message(refusal.message) }
        catch { throw ParlaError.message("The selected speech model is unavailable or failed verification. Open Models to download or select it.") }
        // The handle derives the same VocabularyHints prompt from its frozen request; Apple Speech refuses a manual one.
        return { samples in
            let result = await handle.recognize(samples, pass: .fullFinal, shouldAbort: { operation.shouldAbort })
            return result.canceled ? .canceled : result.native
        }
    }
}

/// Explicit Prepare and per-use checks for Apple's on-device SpeechAnalyzer assets.
enum AppleSpeechSetup {
    static func installedUse(_ locale: String, _ operation: PendingOperation?) async throws -> AppleSpeechLease {
        let observation = try await AppleSpeechNative.assets.observe(locale)
        try observation.validateInstalled()
        guard observation.reserved.contains(locale) else { throw AppleSpeechRefusal.reservationUnavailable }
        return AppleSpeechLease(operation: operation ?? PendingOperation(name: "Apple Speech recognition")) {}
    }
    static func prepare(_ locale: String, assets: AppleSpeechAssets = AppleSpeechNative.assets, progress: @escaping (Double?) -> Void) async throws {
        let observation = try await assets.observe(locale)
        try observation.validate()
        if !observation.reserved.contains(locale) {
            guard observation.reserved.count < observation.capacity else { throw AppleSpeechRefusal.capacity }
            do {
                guard try await assets.reserve(locale) else { throw AppleSpeechRefusal.reservationUnavailable }
            } catch {
                // Capacity may change between observation and reserve; retain a useful recovery message.
                if let latest = try? await assets.observe(locale), latest.reserved.count >= latest.capacity { throw AppleSpeechRefusal.capacity }
                throw error
            }
        }
        if let installation = try await assets.installation(locale) { try await installation.download { progress($0.fraction) } }
        let ready = try await assets.observe(locale)
        try ready.validateInstalled()
        guard ready.reserved.contains(locale) else { throw AppleSpeechRefusal.reservationUnavailable }
    }
    static func canRelease(busy: Bool, preparing: Bool) -> Bool { !busy && !preparing }
}

/// Both completion POSTs and optional /models GETs use the same bounded, redirect-refusing transport.
struct CleanupHTTP: HTTPPosting {
    static let maximumResponseBytes = 256 * 1024
    var configuration: () -> URLSessionConfiguration = { .ephemeral }
    var limit: TimeInterval = 15
    func post(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let transfer = CleanupTransfer()
        var request = request; request.timeoutInterval = min(limit, request.timeoutInterval)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { transfer.start(request, configuration: configuration(), continuation: $0) }
        } onCancel: { transfer.cancel() }
    }
}

/// Notes send a whole transcript window and may wait a minute for the reply: the same transfer (no redirects,
/// cookies or caches, 256 KiB reply cap) with 90 seconds instead of 15.
struct NotesHTTP: HTTPPosting {
    var configuration: () -> URLSessionConfiguration = { .ephemeral }
    func post(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await CleanupHTTP(configuration: configuration, limit: NoteModels.providerTimeout).post(request)
    }
}

final class CleanupTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private var response: HTTPURLResponse?
    private var body = Data()
    private var failure: Error?
    private var cancelled = false
    func start(_ request: URLRequest, configuration: URLSessionConfiguration, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
        configuration.httpShouldSetCookies = false; configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil; configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = request.timeoutInterval; configuration.timeoutIntervalForResource = request.timeoutInterval
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        let task = lock.withLock {
            self.continuation = continuation
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            self.session = session
            let task = session.dataTask(with: request); self.task = task
            if cancelled { task.cancel() }
            return task
        }
        task.resume()
    }
    func cancel() {
        let task = lock.withLock { cancelled = true; return self.task }
        task?.cancel()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        failure = URLError(.httpTooManyRedirects); completionHandler(nil); task.cancel()
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        self.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, response.expectedContentLength <= Int64(CleanupHTTP.maximumResponseBytes) else {
            failure = URLError(.dataLengthExceedsMaximum); completionHandler(.cancel); return
        }
        self.response = response; completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, data.count <= CleanupHTTP.maximumResponseBytes - body.count else {
            failure = URLError(.dataLengthExceedsMaximum); dataTask.cancel(); return
        }
        body.append(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if failure == nil { failure = error }
        session.finishTasksAndInvalidate()
    }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        let continuation = lock.withLock { self.task = nil; self.session = nil; defer { self.continuation = nil }; return self.continuation }
        defer { body = Data() }
        if lock.withLock({ cancelled }) { continuation?.resume(throwing: CancellationError()) }
        else if let error = failure ?? error { continuation?.resume(throwing: error) }
        else if let response { continuation?.resume(returning: (body, response)) }
        else { continuation?.resume(throwing: URLError(.badServerResponse)) }
    }
}
