import Foundation
@preconcurrency import AVFoundation
import Speech
import os

#if compiler(>=6.2)

/// Which Apple transcriber module the SpeechAnalyzer path runs.
@available(iOS 26.0, *)
enum SpeechAnalyzerTranscriberKind: String {
    /// `SpeechTranscriber` (default).
    case speech
    /// `DictationTranscriber`, the model behind keyboard dictation.
    case dictation

    var isAvailable: Bool {
        switch self {
        case .speech: return SpeechTranscriber.isAvailable
        case .dictation: return true
        }
    }

    var supportedLocales: [Locale] {
        get async {
            switch self {
            case .speech: return await SpeechTranscriber.supportedLocales
            case .dictation: return await DictationTranscriber.supportedLocales
            }
        }
    }

    var installedLocales: [Locale] {
        get async {
            switch self {
            case .speech: return await SpeechTranscriber.installedLocales
            case .dictation: return await DictationTranscriber.installedLocales
            }
        }
    }
}

/// A transcriber module plus a uniform stream of `(text, isFinal)` results.
@available(iOS 26.0, *)
private enum SpeechAnalyzerTranscriber {
    case speech(SpeechTranscriber)
    case dictation(DictationTranscriber)

    init(kind: SpeechAnalyzerTranscriberKind, locale: Locale, includePartialResults: Bool) {
        switch kind {
        case .speech:
            let reportingOptions: Set<SpeechTranscriber.ReportingOption> = includePartialResults ? [.volatileResults] : []
            self = .speech(SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: reportingOptions,
                attributeOptions: []
            ))
        case .dictation:
            // Without partial results, drop volatile reporting so every word arrives in a final result.
            var preset = DictationTranscriber.Preset.progressiveShortDictation
            if !includePartialResults {
                preset.reportingOptions.remove(.volatileResults)
            }
            self = .dictation(DictationTranscriber(locale: locale, preset: preset))
        }
    }

    var module: any SpeechModule {
        switch self {
        case .speech(let transcriber): return transcriber
        case .dictation(let transcriber): return transcriber
        }
    }

    var results: AsyncThrowingStream<(text: String, isFinal: Bool), Error> {
        switch self {
        case .speech(let transcriber):
            return Self.stream(transcriber.results) { (String($0.text.characters), $0.isFinal) }
        case .dictation(let transcriber):
            return Self.stream(transcriber.results) { (String($0.text.characters), $0.isFinal) }
        }
    }

    /// One adapter for both result types, so cancellation and error forwarding stay identical.
    private static func stream<Results: AsyncSequence & Sendable>(
        _ results: Results,
        _ transform: @escaping @Sendable (Results.Element) -> (text: String, isFinal: Bool)
    ) -> AsyncThrowingStream<(text: String, isFinal: Bool), Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await result in results {
                        continuation.yield(transform(result))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@available(iOS 26.0, *)
enum SpeechAnalyzerRecognitionSupport {
    static func supports(locale: Locale, kind: SpeechAnalyzerTranscriberKind = .speech) async -> Bool {
        guard kind.isAvailable else {
            return false
        }

        let target = normalizedIdentifier(for: locale)
        let supportedLocales = await kind.supportedLocales
        return supportedLocales.contains { normalizedIdentifier(for: $0) == target }
    }

    static func supportedLanguageIdentifiers() async -> [String] {
        let modernLocales = await SpeechTranscriber.supportedLocales
        return modernLocales
            .map(normalizedIdentifier(for:))
            .sorted()
    }

    static func normalizedIdentifier(for locale: Locale) -> String {
        locale.identifier(.bcp47)
    }
}

@available(iOS 26.0, *)
enum SpeechAnalyzerRecognitionError: LocalizedError {
    case unavailable
    case unsupportedLocale(String)
    case setupFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Speech transcriber is not available on this device."
        case .unsupportedLocale(let language):
            return "Unsupported locale: \(language)"
        case .setupFailed(let message):
            return message
        }
    }
}

/// Teardown diagnostics. Stage names and elapsed milliseconds only, never transcript content.
@available(iOS 26.0, *)
enum SpeechAnalyzerTeardownLog {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "SpeechRecognition",
        category: "SpeechAnalyzerTeardown"
    )

    static func stage(_ name: String, since start: ContinuousClock.Instant) {
        logger.notice("teardown stage=\(name, privacy: .public) elapsedMs=\(elapsedMs(since: start), privacy: .public)")
    }

    static func deadlineFired(_ stage: String, deadline: Duration, since start: ContinuousClock.Instant) {
        logger.error("teardown deadline fired stage=\(stage, privacy: .public) deadline=\(String(describing: deadline), privacy: .public) elapsedMs=\(elapsedMs(since: start), privacy: .public)")
    }

    static func stopBackstopFired(deadline: TimeInterval) {
        logger.error("stop backstop fired deadline=\(deadline, privacy: .public)s")
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let parts = (ContinuousClock.now - start).components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}

/// The stage a teardown block is currently awaiting, readable from the deadline path.
@available(iOS 26.0, *)
private final class SpeechAnalyzerTeardownProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var current = "start"
    private var finalizedCleanly = true
    private var abandoned = false

    var stage: String {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    var didFinalizeCleanly: Bool {
        lock.lock(); defer { lock.unlock() }
        return finalizedCleanly
    }

    /// Returns false once the deadline path has taken over, so an abandoned worker starts no later stage.
    func enter(_ stage: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !abandoned else {
            return false
        }
        current = stage
        return true
    }

    func abandon() {
        lock.lock(); defer { lock.unlock() }
        abandoned = true
    }

    func markFinalizeFailed() {
        lock.lock(); defer { lock.unlock() }
        finalizedCleanly = false
    }
}

/// Resumes a continuation at most once, from whichever of work or timer finishes first.
@available(iOS 26.0, *)
final class SpeechAnalyzerDeadlineGate: @unchecked Sendable {
    private let lock = NSLock()
    private var decided = false

    /// `beforeResume` runs only when this call wins, ahead of the resume, so the timeout decision and
    /// whatever it must invalidate (the abandoned worker) are settled before the caller moves on.
    func resume(_ continuation: CheckedContinuation<Bool, Never>, with completed: Bool, beforeResume: (() -> Void)? = nil) {
        lock.lock()
        let first = !decided
        decided = true
        lock.unlock()
        if first {
            beforeResume?()
            continuation.resume(returning: completed)
        }
    }
}

@available(iOS 26.0, *)
enum SpeechAnalyzerDeadline {
    /// Runs `operation` and returns true if it finished within `deadline`, false if the timer won.
    /// The work runs in its own unstructured task on purpose: a task group would wait for a child that
    /// ignores cancellation, which is the hang this guards against. A timed-out operation is cancelled
    /// and abandoned, so it must only touch values it captured.
    static func run(deadline: Duration, onTimeout: (@Sendable () -> Void)? = nil, operation: @escaping @Sendable () async -> Void) async -> Bool {
        let gate = SpeechAnalyzerDeadlineGate()
        return await withCheckedContinuation { continuation in
            let work = Task {
                await operation()
                gate.resume(continuation, with: true)
            }
            Task {
                try? await Task.sleep(for: deadline)
                gate.resume(continuation, with: false, beforeResume: onTimeout)
                work.cancel()
            }
        }
    }
}

@available(iOS 26.0, *)
@MainActor
final class SpeechAnalyzerRecognitionSession: ModernRecognitionSession {
    typealias ResultHandler = @MainActor ([String], Bool) -> Void
    typealias VoidHandler = @MainActor () -> Void
    typealias ErrorHandler = @MainActor (Error) -> Void
    typealias AudioLevelHandler = @MainActor (Float) -> Void

    private static let microphoneTapBufferSize: AVAudioFrameCount = 2048
    /// Budget for draining in-flight audio, finalizing the analyzer and draining results. COR-4381:
    /// these awaits never returned on device, which left the plugin reporting "already running".
    static let teardownFinalizeDeadline: Duration = .seconds(2)
    /// Budget for `cancelAndFinishNow()` after the finalize deadline fires.
    static let teardownCancelDeadline: Duration = .seconds(1)
    /// Budget for releasing the reserved locales.
    static let teardownReleaseLocalesDeadline: Duration = .seconds(1)

    private let locale: Locale
    private let maxResults: Int
    private let includePartialResults: Bool
    private let transcriberKind: SpeechAnalyzerTranscriberKind
    private let contextualStrings: [String]
    private let processingActor = SpeechAnalyzerAudioProcessingActor()
    private let modelManager = SpeechAnalyzerModelManager()
    private let startupLifecycle = SpeechAnalyzerStartupLifecycle()

    private lazy var audioEngine = AVAudioEngine()
    private var transcriber: SpeechAnalyzerTranscriber?
    private var analyzer: SpeechAnalyzer?
    private var analyzerInputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzerFormat: AVAudioFormat?
    private var resultTask: Task<Void, Never>?
    private let inFlightAudioBuffers = InFlightAudioBufferCounter()
    private var hasInstalledTap = false
    private var isTearingDown = false
    private var sharedTeardownTask: Task<Void, Never>?
    private var isAudioSessionActive = false
    private var audioSessionGeneration = 0

    var onListeningStarted: VoidHandler?
    var onListeningStopped: VoidHandler?
    var onResult: ResultHandler?
    var onError: ErrorHandler?
    var onAudioLevel: AudioLevelHandler?
    /// Touched from the audio tap thread for emit throttling; only this session writes it.
    nonisolated(unsafe) private var lastAudioLevelEmitTime: CFTimeInterval = 0

    var isRunning: Bool {
        audioEngine.isRunning || resultTask != nil || isTearingDown
    }

    init(
        locale: Locale,
        maxResults: Int,
        includePartialResults: Bool,
        contextualStrings: [String] = [],
        transcriberKind: SpeechAnalyzerTranscriberKind = .speech
    ) {
        self.locale = locale
        self.maxResults = maxResults
        self.includePartialResults = includePartialResults
        self.transcriberKind = transcriberKind
        self.contextualStrings = contextualStrings
    }

    func start() async throws {
        try await startupLifecycle.runStartup {
            guard transcriberKind.isAvailable else {
                throw SpeechAnalyzerRecognitionError.unavailable
            }

            guard await SpeechAnalyzerRecognitionSupport.supports(locale: locale, kind: transcriberKind) else {
                throw SpeechAnalyzerRecognitionError.unsupportedLocale(
                    SpeechAnalyzerRecognitionSupport.normalizedIdentifier(for: locale)
                )
            }
            try startupLifecycle.checkNotStopped()

            let transcriber = SpeechAnalyzerTranscriber(
                kind: transcriberKind,
                locale: locale,
                includePartialResults: includePartialResults
            )

            self.transcriber = transcriber
            try await modelManager.ensureModel(
                for: transcriber.module,
                kind: transcriberKind,
                locale: locale,
                lifecycle: startupLifecycle
            )
            try startupLifecycle.checkNotStopped()

            let modules: [any SpeechModule] = [transcriber.module]
            guard let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
                throw SpeechAnalyzerRecognitionError.setupFailed("Unable to determine a compatible analyzer format.")
            }
            try startupLifecycle.checkNotStopped()

            analyzerFormat = bestFormat

            let analyzer = SpeechAnalyzer(modules: modules)
            self.analyzer = analyzer

            if !contextualStrings.isEmpty {
                let analysisContext = AnalysisContext()
                analysisContext.contextualStrings[.general] = contextualStrings
                try await analyzer.setContext(analysisContext)
                try startupLifecycle.checkNotStopped()
            }

            let (inputSequence, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
            analyzerInputContinuation = inputContinuation

            try await analyzer.start(inputSequence: inputSequence)
            try startupLifecycle.checkNotStopped()
            try configureAudioSession()
            try startAudioStreaming()
            startResultTask(for: transcriber)
            onListeningStarted?()
        } cleanup: {
            await self.cleanUpAbortedStartup()
        }
    }

    func stop() async {
        startupLifecycle.markStopRequested()
        if !(await startupLifecycle.waitForStartupCleanup(deadline: Self.teardownReleaseLocalesDeadline)) {
            // The startup task may never resume. Reclaim any resources it already installed.
            await cleanUpAbortedStartup()
        }
        await requestTeardown(notifyStopped: true, callerIsResultTask: false)
    }

    private func cleanUpAbortedStartup() async {
        if hasInstalledTap {
            if audioEngine.isRunning {
                audioEngine.stop()
            }
            audioEngine.inputNode.removeTap(onBus: 0)
            hasInstalledTap = false
        }

        let drainingTask = resultTask
        resultTask = nil
        drainingTask?.cancel()

        let analyzer = self.analyzer
        let inputContinuation = analyzerInputContinuation
        inputContinuation?.finish()
        analyzerInputContinuation = nil
        self.analyzer = nil
        analyzerFormat = nil
        transcriber = nil

        if let analyzer {
            _ = await SpeechAnalyzerDeadline.run(deadline: Self.teardownCancelDeadline) {
                await analyzer.cancelAndFinishNow()
            }
        }

        let manager = modelManager
        if await manager.hasReservedLocales() {
            _ = await SpeechAnalyzerPendingLocaleRelease.shared.trackAndWait(
                deadline: Self.teardownReleaseLocalesDeadline
            ) {
                await manager.releaseLocales()
            }
        }

        deactivateAudioSessionIfNeeded()
    }

    private func requestTeardown(notifyStopped: Bool, callerIsResultTask: Bool) async {
        if let sharedTeardownTask {
            if !callerIsResultTask {
                await sharedTeardownTask.value
            }
            return
        }

        guard audioEngine.isRunning || resultTask != nil || hasInstalledTap || isTearingDown else {
            return
        }

        let task = Task { @MainActor in
            await self.performTeardown(notifyStopped: notifyStopped, callerIsResultTask: callerIsResultTask)
        }
        sharedTeardownTask = task
        await task.value
        sharedTeardownTask = nil
    }

    private func startResultTask(for transcriber: SpeechAnalyzerTranscriber) {
        resultTask = Task { [weak self] in
            guard let self else { return }

            do {
                for try await result in transcriber.results {
                    let transcript = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !transcript.isEmpty else {
                        continue
                    }

                    onResult?(Array([transcript].prefix(maxResults)), result.isFinal)
                }

                await requestTeardown(notifyStopped: true, callerIsResultTask: true)
            } catch is CancellationError {
                await requestTeardown(notifyStopped: false, callerIsResultTask: true)
            } catch {
                await requestTeardown(notifyStopped: false, callerIsResultTask: true)
                onError?(error)
            }
        }
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.duckOthers, .allowBluetoothHFP])
        audioSessionGeneration = try AudioSessionOwnership.activate {
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        }
        isAudioSessionActive = true
    }


    private func startAudioStreaming() throws {
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(
            onBus: 0,
            bufferSize: Self.microphoneTapBufferSize,
            format: inputFormat
        ) { [weak self] buffer, _ in
            guard let self, let bufferCopy = buffer.copy() as? AVAudioPCMBuffer else {
                return
            }

            // Throttle on the tap thread first so we skip RMS/log and MainActor
            // hops when emitting faster than ~15 Hz.
            let now = CACurrentMediaTime()
            if AudioLevelMetering.shouldEmit(now: now, lastEmit: &self.lastAudioLevelEmitTime) {
                let level = AudioLevelMetering.normalizedAudioLevel(from: bufferCopy)
                Task { @MainActor [weak self] in
                    self?.onAudioLevel?(level)
                }
            }

            let sendableBuffer = SpeechAnalyzerSendablePCMBuffer(buffer: bufferCopy)
            self.inFlightAudioBuffers.registerPendingWork()
            Task { @MainActor in
                var processingError: Error?
                await self.inFlightAudioBuffers.track {
                    do {
                        try await self.processAudioBuffer(sendableBuffer)
                    } catch {
                        processingError = error
                    }
                }

                if let processingError {
                    self.onError?(processingError)
                    await self.requestTeardown(notifyStopped: false, callerIsResultTask: false)
                }
            }
        }

        hasInstalledTap = true
        audioEngine.prepare()
        try audioEngine.start()
    }

    private func processAudioBuffer(_ buffer: SpeechAnalyzerSendablePCMBuffer) async throws {
        guard let analyzerInputContinuation, let analyzerFormat else {
            throw SpeechAnalyzerRecognitionError.setupFailed("Analyzer input is not ready.")
        }

        let analyzerInput = try await processingActor.makeAnalyzerInput(
            from: buffer,
            analyzerFormat: analyzerFormat
        )

        guard let continuation = self.analyzerInputContinuation else {
            return
        }

        continuation.yield(analyzerInput)
    }

    private func performTeardown(notifyStopped: Bool, callerIsResultTask: Bool) async {
        if isTearingDown {
            return
        }

        isTearingDown = true
        let clock = ContinuousClock()
        let teardownStart = clock.now

        if audioEngine.isRunning {
            audioEngine.stop()
        }

        if hasInstalledTap {
            audioEngine.inputNode.removeTap(onBus: 0)
            hasInstalledTap = false
        }
        SpeechAnalyzerTeardownLog.stage("engineStopped", since: teardownStart)

        // Everything the bounded block touches is captured here, so a block that outlives its
        // deadline cannot reach session state that a later start() may own.
        let analyzer = self.analyzer
        let inputContinuation = analyzerInputContinuation
        let drainingTask = resultTask
        let audioBuffers = inFlightAudioBuffers
        let progress = SpeechAnalyzerTeardownProgress()
        resultTask = nil

        // abandon() and stage entry share one lock and abandon() runs before the timeout path resumes, so
        // a stage is either entered before the timeout (then cancelAndFinishNow() below intentionally
        // overlaps it) or never entered.
        let finishedInTime = await SpeechAnalyzerDeadline.run(
            deadline: Self.teardownFinalizeDeadline,
            onTimeout: { progress.abandon() },
            operation: {
                guard progress.enter("waitUntilIdle") else {
                    return
                }
                await audioBuffers.waitUntilIdle()
                SpeechAnalyzerTeardownLog.stage("waitUntilIdle", since: teardownStart)

                guard progress.enter("finalizeAndFinishThroughEndOfInput") else {
                    return
                }

                inputContinuation?.finish()
                do {
                    try await analyzer?.finalizeAndFinishThroughEndOfInput()
                } catch {
                    // Best-effort shutdown. The plugin still needs native cleanup to succeed.
                    progress.markFinalizeFailed()
                    await analyzer?.cancelAndFinishNow()
                }
                SpeechAnalyzerTeardownLog.stage("finalizeAndFinishThroughEndOfInput", since: teardownStart)

                if let drainingTask {
                    guard progress.enter("drainResults") else {
                        return
                    }
                    if !progress.didFinalizeCleanly {
                        drainingTask.cancel()
                    }
                    if !callerIsResultTask {
                        _ = await drainingTask.value
                    }
                    SpeechAnalyzerTeardownLog.stage("drainResults", since: teardownStart)
                }
            }
        )

        if !finishedInTime {
            SpeechAnalyzerTeardownLog.deadlineFired(progress.stage, deadline: Self.teardownFinalizeDeadline, since: teardownStart)
            inputContinuation?.finish()
            drainingTask?.cancel()
            let cancelled = await SpeechAnalyzerDeadline.run(deadline: Self.teardownCancelDeadline) {
                await analyzer?.cancelAndFinishNow()
            }
            if cancelled {
                SpeechAnalyzerTeardownLog.stage("cancelAndFinishNow", since: teardownStart)
            } else {
                SpeechAnalyzerTeardownLog.deadlineFired("cancelAndFinishNow", deadline: Self.teardownCancelDeadline, since: teardownStart)
            }
        }

        // Input stayed open through the bounded drain so queued buffers were still submitted. Clearing
        // it here stops any late buffer from submitting.
        inputContinuation?.finish()
        analyzerInputContinuation = nil
        self.analyzer = nil
        analyzerFormat = nil
        transcriber = nil

        let manager = modelManager
        let released = await SpeechAnalyzerPendingLocaleRelease.shared.trackAndWait(
            deadline: Self.teardownReleaseLocalesDeadline
        ) {
            await manager.releaseLocales()
        }
        if released {
            SpeechAnalyzerTeardownLog.stage("releaseLocales", since: teardownStart)
        } else {
            SpeechAnalyzerTeardownLog.deadlineFired("releaseLocales", deadline: Self.teardownReleaseLocalesDeadline, since: teardownStart)
        }

        deactivateAudioSessionIfNeeded()

        isTearingDown = false
        SpeechAnalyzerTeardownLog.stage("done", since: teardownStart)

        if notifyStopped {
            onListeningStopped?()
        }
    }

    private func deactivateAudioSessionIfNeeded() {
        guard isAudioSessionActive else {
            return
        }

        // A late teardown must not deactivate audio that a newer session has since activated.
        AudioSessionOwnership.deactivateIfLatest(audioSessionGeneration) {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            } catch {
                // Ignore deactivation failures during cleanup.
            }
        }

        isAudioSessionActive = false
    }
}

@available(iOS 26.0, *)
private struct AssetInventoryLocaleBackend: SpeechAnalyzerLocaleBackend {
    func reservedLocales() async -> [Locale] {
        await AssetInventory.reservedLocales
    }

    func reserve(locale: Locale) async throws {
        try await AssetInventory.reserve(locale: locale)
    }

    func release(reservedLocale locale: Locale) async {
        await AssetInventory.release(reservedLocale: locale)
    }

    func normalizedIdentifier(for locale: Locale) -> String {
        SpeechAnalyzerRecognitionSupport.normalizedIdentifier(for: locale)
    }
}

@available(iOS 26.0, *)
private extension SpeechAnalyzerLocaleOwnership {
    static let shared = SpeechAnalyzerLocaleOwnership(
        backend: AssetInventoryLocaleBackend()
    )
}

@available(iOS 26.0, *)
private actor SpeechAnalyzerModelManager {
    private let localeOwnership: SpeechAnalyzerLocaleOwnership
    private let pendingLocaleRelease: SpeechAnalyzerPendingLocaleRelease
    private var heldLeases: [SpeechAnalyzerLocaleOwnership.Lease] = []

    init(
        localeOwnership: SpeechAnalyzerLocaleOwnership = .shared,
        pendingLocaleRelease: SpeechAnalyzerPendingLocaleRelease = .shared
    ) {
        self.localeOwnership = localeOwnership
        self.pendingLocaleRelease = pendingLocaleRelease
    }

    func ensureModel(
        for module: any SpeechModule,
        kind: SpeechAnalyzerTranscriberKind,
        locale: Locale,
        lifecycle: SpeechAnalyzerStartupLifecycle
    ) async throws {
        let stopSignal = lifecycle.stopSignal
        try stopSignal.throwIfStopped()
        guard await SpeechAnalyzerRecognitionSupport.supports(locale: locale, kind: kind) else {
            throw SpeechAnalyzerRecognitionError.unsupportedLocale(
                SpeechAnalyzerRecognitionSupport.normalizedIdentifier(for: locale)
            )
        }
        try stopSignal.throwIfStopped()

        let installedLocales = await kind.installedLocales
        try stopSignal.throwIfStopped()
        let target = SpeechAnalyzerRecognitionSupport.normalizedIdentifier(for: locale)
        let hasInstalledModel = installedLocales.contains {
            SpeechAnalyzerRecognitionSupport.normalizedIdentifier(for: $0) == target
        }

        if !hasInstalledModel,
           let installer = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try stopSignal.throwIfStopped()
            try await installer.downloadAndInstall()
        }

        try await reserveLocaleIfNeeded(locale, lifecycle: lifecycle)
    }

    func hasReservedLocales() -> Bool {
        !heldLeases.isEmpty
    }

    func releaseLocales() async {
        let leases = heldLeases
        heldLeases.removeAll()
        for lease in leases {
            await localeOwnership.release(lease)
        }
    }

    private func reserveLocaleIfNeeded(
        _ locale: Locale,
        lifecycle: SpeechAnalyzerStartupLifecycle
    ) async throws {
        let stopSignal = lifecycle.stopSignal
        try stopSignal.throwIfStopped()
        let waitStart = ContinuousClock.now
        let waitDeadline = SpeechAnalyzerPendingLocaleRelease.defaultWaitDeadline
        let releaseRegistry = pendingLocaleRelease
        let pendingReleased = try await stopSignal.runCancellable {
            await releaseRegistry.waitForPending(deadline: waitDeadline)
        }
        guard pendingReleased else {
            SpeechAnalyzerTeardownLog.deadlineFired("pendingReleaseLocales", deadline: waitDeadline, since: waitStart)
            throw SpeechAnalyzerLocaleOwnership.CleanupInProgress()
        }
        if let lease = try await lifecycle.acquireLocale(locale, using: localeOwnership) {
            heldLeases.append(lease)
        }
    }
}

@available(iOS 26.0, *)
private struct SpeechAnalyzerSendablePCMBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

@available(iOS 26.0, *)
private actor SpeechAnalyzerAudioProcessingActor {
    private let converter = SpeechAnalyzerBufferConverter()

    func makeAnalyzerInput(
        from buffer: SpeechAnalyzerSendablePCMBuffer,
        analyzerFormat: AVAudioFormat
    ) throws -> AnalyzerInput {
        let convertedBuffer = try converter.convertBuffer(buffer.buffer, to: analyzerFormat)
        return AnalyzerInput(buffer: convertedBuffer)
    }
}

@available(iOS 26.0, *)
private final class SpeechAnalyzerBufferConverter: @unchecked Sendable {
    private var converter: AVAudioConverter?

    func convertBuffer(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let inputFormat = buffer.format
        guard inputFormat != format else {
            return buffer
        }

        if converter == nil || converter?.outputFormat != format {
            converter = AVAudioConverter(from: inputFormat, to: format)
            converter?.primeMethod = .none
        }

        guard let converter else {
            throw SpeechAnalyzerRecognitionError.setupFailed("Failed to create audio converter.")
        }

        let sampleRateRatio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let scaledFrameLength = Double(buffer.frameLength) * sampleRateRatio
        let frameCapacity = AVAudioFrameCount(scaledFrameLength.rounded(.up))

        guard let conversionBuffer = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat,
            frameCapacity: frameCapacity
        ) else {
            throw SpeechAnalyzerRecognitionError.setupFailed("Failed to create conversion buffer.")
        }

        var conversionError: NSError?

        final class BufferState: @unchecked Sendable {
            var hasSuppliedBuffer = false
        }

        let bufferState = BufferState()
        let status = converter.convert(to: conversionBuffer, error: &conversionError) { _, statusPointer in
            defer {
                bufferState.hasSuppliedBuffer = true
            }

            statusPointer.pointee = bufferState.hasSuppliedBuffer ? .noDataNow : .haveData
            return bufferState.hasSuppliedBuffer ? nil : buffer
        }

        if status == .error {
            throw conversionError ?? SpeechAnalyzerRecognitionError.setupFailed("Audio conversion failed.")
        }

        return conversionBuffer
    }
}

#else

enum SpeechAnalyzerRecognitionSupport {
    static func supports(locale _: Locale) async -> Bool {
        false
    }

    static func supportedLanguageIdentifiers() async -> [String] {
        []
    }

    static func normalizedIdentifier(for locale: Locale) -> String {
        locale.identifier
    }
}

enum SpeechAnalyzerRecognitionError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        "Speech analyzer requires a newer Apple SDK."
    }
}

@MainActor
final class SpeechAnalyzerRecognitionSession: NSObject, ModernRecognitionSession {
    typealias ResultHandler = @MainActor ([String], Bool) -> Void
    typealias VoidHandler = @MainActor () -> Void
    typealias ErrorHandler = @MainActor (Error) -> Void
    typealias AudioLevelHandler = @MainActor (Float) -> Void

    var isRunning = false
    var onListeningStarted: VoidHandler?
    var onListeningStopped: VoidHandler?
    var onResult: ResultHandler?
    var onError: ErrorHandler?
    var onAudioLevel: AudioLevelHandler?

    init(locale _: Locale, maxResults _: Int, includePartialResults _: Bool, contextualStrings _: [String] = []) {}

    func start() async throws {
        throw SpeechAnalyzerRecognitionError.unavailable
    }

    func stop() async {
        isRunning = false
    }
}

#endif
