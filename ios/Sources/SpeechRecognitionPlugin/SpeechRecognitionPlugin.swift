import AVFoundation
import Capacitor
import Foundation
import Speech

private enum PermissionState: String {
    case granted
    case denied
    case prompt
}

private enum ListeningReason: String {
    case userStart
    case userStop
    case forceStop
    case results
    case silence
    case error
    case unknown
}

// swiftlint:disable type_body_length
@objc(SpeechRecognitionPlugin)
public final class SpeechRecognitionPlugin: CAPPlugin, CAPBridgedPlugin {
    private let pluginVersion = "8.1.11"
    public let identifier = "SpeechRecognitionPlugin"
    public let jsName = "SpeechRecognition"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "available", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "isOnDeviceRecognitionAvailable", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "start", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "forceStop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getLastPartialResult", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setPTTState", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getSupportedLanguages", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "isListening", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "checkPermissions", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestPermissions", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getPluginVersion", returnType: CAPPluginReturnPromise)
    ]

    private let audioEngine = AVAudioEngine()
    private var lastAudioLevelEmitTime: CFTimeInterval = 0
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var speechRecognizer: SFSpeechRecognizer?
    private var modernRecognitionSession: (any ModernRecognitionSession)?
    private var activeCall: CAPPluginCall?
    private var currentOptions: RecognitionOptions?
    private var hasInstalledTap = false
    private var latestPartialMatches: [String] = []
    private var pttButtonHeld = false
    private var nextSessionId = 0
    private var activeSessionId: Int?
    private var pendingStopReason: ListeningReason?
    private var emittedStoppingSessionId: Int?
    private var accumulatedTranscript = ""
    private var pendingContinuousRestartSessionId: Int?
    private var continuousRestartWorkItem: DispatchWorkItem?
    private var stopFallbackWorkItem: DispatchWorkItem?
    private var deferredLegacyStopCalls: [CAPPluginCall] = []
    private var isMicrophoneListening = false
    private var isLegacyAudioSessionActive = false
    private var legacyAudioSessionGeneration = 0

    private let maxDefaultResults = 5
    private let continuousRestartDelay: TimeInterval = 0.1
    /// Backstop above the session's own bounded teardown (2 s + 1 s + 1 s worst case).
    private static let modernStopDeadlineSeconds: TimeInterval = 6

    @objc func available(_ call: CAPPluginCall) {
        let locale = Locale(identifier: call.getString("language") ?? Locale.current.identifier)
        let recognizer = SFSpeechRecognizer(locale: locale)
        call.resolve(["available": recognizer?.isAvailable ?? false])
    }

    @objc func isOnDeviceRecognitionAvailable(_ call: CAPPluginCall) {
        let locale = Locale(identifier: call.getString("language") ?? Locale.current.identifier)
        let preferLegacyRecognizer = call.getBool("preferLegacyRecognizer") ?? false
        let modernPathSupportedOnOS: Bool
        if #available(iOS 26.0, *) {
            modernPathSupportedOnOS = true
        } else {
            modernPathSupportedOnOS = false
        }

        switch OnDeviceRecognitionAvailabilityResolver.route(
            preferLegacyRecognizer: preferLegacyRecognizer,
            modernPathSupportedOnOS: modernPathSupportedOnOS
        ) {
        case .modern:
            if #available(iOS 26.0, *) {
                Task { @MainActor in
                    let isAvailable = await SpeechAnalyzerRecognitionSupport.supports(locale: locale)
                    call.resolve(["available": isAvailable])
                }
            } else {
                call.resolve(["available": false])
            }
        case .legacy:
            call.resolve([
                "available": OnDeviceRecognitionAvailabilityResolver.legacyAvailability(for: locale)
            ])
        }
    }

    @objc func start(_ call: CAPPluginCall) {
        if activeSessionId != nil || isRecognitionActive {
            call.reject("Speech recognition is already running.")
            return
        }

        guard isSpeechPermissionGranted else {
            call.reject("Missing speech recognition permission.")
            return
        }

        let contextualStrings = (call.getArray("contextualStrings", String.self) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let options = RecognitionOptions(
            language: call.getString("language") ?? Locale.current.identifier,
            maxResults: call.getInt("maxResults") ?? maxDefaultResults,
            partialResults: call.getBool("partialResults") ?? false,
            addPunctuation: call.getBool("addPunctuation") ?? false,
            contextualStrings: contextualStrings,
            useOnDeviceRecognition: call.getBool("useOnDeviceRecognition") ?? false,
            preferLegacyRecognizer: call.getBool("preferLegacyRecognizer") ?? false,
            continuousPTT: call.getBool("continuousPTT") ?? false,
            useDictationTranscriber: call.getString("iosTranscriber") == "dictation"
        )

        if options.continuousPTT && !options.partialResults {
            call.reject("continuousPTT requires partialResults: true.")
            return
        }

        let sessionId = activateNewSession(call: call, options: options)

        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            guard granted else {
                DispatchQueue.main.async {
                    guard self.activeSessionId == sessionId else {
                        return
                    }
                    self.emitErrorEvent(
                        code: "MICROPHONE_PERMISSION_DENIED",
                        message: "User denied microphone access.",
                        sessionId: sessionId
                    )
                    self.activeCall?.reject("User denied microphone access.")
                    self.activeCall = nil
                    self.finishSessionIfNeeded(sessionId: sessionId, reason: .error, errorCode: "MICROPHONE_PERMISSION_DENIED")
                }
                return
            }

            DispatchQueue.main.async {
                self.beginRecognition(call: call, options: options, sessionId: sessionId, restarting: false)
            }
        }
    }

    @objc func stop(_ call: CAPPluginCall) {
        guard let sessionId = activeSessionId else {
            resolveAfterClearingOrphanedModernSession(call)
            return
        }

        pendingStopReason = .userStop
        emitStoppingIfNeeded(sessionId: sessionId, reason: .userStop, errorCode: nil)
        rejectPendingStartCallIfNeeded(message: "Recognition stopped before final results were produced.")
        setMicrophoneListening(false)

        if let modernSession = modernRecognitionSession {
            stopModernSessionWithDeadline(modernSession) {
                self.finishSessionIfNeeded(sessionId: sessionId, reason: .userStop, errorCode: nil, sessionAlreadyStopped: true)
                call.resolve()
            }
            return
        }

        switch LegacyRecognitionStopStrategy.resolve(
            hasRecognitionRequest: recognitionRequest != nil,
            hasRecognitionTask: recognitionTask != nil
        ) {
        case .waitForFinalResult:
            endLegacyRecognitionCaptureForStop()
            scheduleStopFallbackFinish(sessionId: sessionId, reason: .userStop)
            deferLegacyStopCallResolution(call)
            return
        case .immediateCleanup:
            clearLegacyRecognitionResources()
            finishSessionIfNeeded(sessionId: sessionId, reason: .userStop, errorCode: nil, sessionAlreadyStopped: true)
        }
        call.resolve()
    }

    @objc func forceStop(_ call: CAPPluginCall) {
        guard let sessionId = activeSessionId else {
            resolveAfterClearingOrphanedModernSession(call)
            return
        }

        pendingStopReason = .forceStop
        emitStoppingIfNeeded(sessionId: sessionId, reason: .forceStop, errorCode: nil)
        rejectPendingStartCallIfNeeded(message: "Recognition force stopped before final results were produced.")
        setMicrophoneListening(false)

        if !latestPartialMatches.isEmpty || !accumulatedTranscriptText().isEmpty {
            emitPartialResultEvent(matches: latestPartialMatches, forced: true, includeAccumulatedText: true)
        }

        if let modernSession = modernRecognitionSession {
            stopModernSessionWithDeadline(modernSession) {
                self.finishSessionIfNeeded(sessionId: sessionId, reason: .forceStop, errorCode: nil, sessionAlreadyStopped: true)
                call.resolve()
            }
            return
        }

        clearLegacyRecognitionResources()
        finishSessionIfNeeded(sessionId: sessionId, reason: .forceStop, errorCode: nil, sessionAlreadyStopped: true)
        call.resolve()
    }

    @objc func getLastPartialResult(_ call: CAPPluginCall) {
        let text = currentTranscriptText()
        call.resolve([
            "available": !text.isEmpty,
            "text": text,
            "matches": latestPartialMatches
        ])
    }

    @objc func setPTTState(_ call: CAPPluginCall) {
        let held = call.getBool("held") ?? false
        pttButtonHeld = held
        if held {
            latestPartialMatches = []
            accumulatedTranscript = ""
            pendingStopReason = nil
            cancelPendingContinuousRestart()
        }
        call.resolve()
    }

    @objc func isListening(_ call: CAPPluginCall) {
        call.resolve(["listening": isMicrophoneListening])
    }

    @objc func getSupportedLanguages(_ call: CAPPluginCall) {
        let identifiers = SFSpeechRecognizer
            .supportedLocales()
            .map(\.identifier)
            .sorted()
        call.resolve(["languages": identifiers])
    }

    @objc override public func checkPermissions(_ call: CAPPluginCall) {
        call.resolve(["speechRecognition": permissionState.rawValue])
    }

    @objc override public func requestPermissions(_ call: CAPPluginCall) {
        SFSpeechRecognizer.requestAuthorization { status in
            switch status {
            case .authorized:
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    DispatchQueue.main.async {
                        let result: PermissionState = granted ? .granted : .denied
                        call.resolve(["speechRecognition": result.rawValue])
                    }
                }
            case .denied, .restricted:
                DispatchQueue.main.async {
                    call.resolve(["speechRecognition": PermissionState.denied.rawValue])
                }
            case .notDetermined:
                DispatchQueue.main.async {
                    call.resolve(["speechRecognition": PermissionState.prompt.rawValue])
                }
            @unknown default:
                DispatchQueue.main.async {
                    call.resolve(["speechRecognition": PermissionState.prompt.rawValue])
                }
            }
        }
    }

    @objc func getPluginVersion(_ call: CAPPluginCall) {
        call.resolve(["version": pluginVersion])
    }

    private func beginRecognition(call: CAPPluginCall?, options: RecognitionOptions, sessionId: Int, restarting: Bool) {
        Task { @MainActor in
            guard activeSessionId == sessionId else {
                return
            }

            let locale = Locale(identifier: options.language)
            if #available(iOS 26.0, *),
               options.useOnDeviceRecognition,
               !options.preferLegacyRecognizer,
               await SpeechAnalyzerRecognitionSupport.supports(locale: locale, kind: options.useDictationTranscriber ? .dictation : .speech) {
                // stop() may have run during the await above. It already rejected the pending start call,
                // so starting now would store a session no later stop() could clear.
                guard activeSessionId == sessionId else {
                    return
                }
                beginModernRecognition(call: call, options: options, locale: locale, sessionId: sessionId, restarting: restarting)
            } else {
                beginLegacyRecognition(call: call, options: options, locale: locale, sessionId: sessionId, restarting: restarting)
            }
        }
    }

    private func beginLegacyRecognition(
        call: CAPPluginCall?,
        options: RecognitionOptions,
        locale: Locale,
        sessionId: Int,
        restarting: Bool
    ) {
        guard activeSessionId == sessionId else {
            return
        }

        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            call?.reject("Unsupported locale: \(options.language)")
            emitErrorEvent(code: "UNSUPPORTED_LOCALE", message: "Unsupported locale: \(options.language)", sessionId: sessionId)
            activeCall = nil
            finishSessionIfNeeded(sessionId: sessionId, reason: .error, errorCode: "UNSUPPORTED_LOCALE")
            return
        }

        guard recognizer.isAvailable else {
            call?.reject("Speech recognizer is currently unavailable.")
            emitErrorEvent(code: "RECOGNIZER_UNAVAILABLE", message: "Speech recognizer is currently unavailable.", sessionId: sessionId)
            activeCall = nil
            finishSessionIfNeeded(sessionId: sessionId, reason: .error, errorCode: "RECOGNIZER_UNAVAILABLE")
            return
        }

        let onDeviceRequirement = LegacyOnDeviceRecognitionRequirement.evaluate(
            useOnDeviceRecognition: options.useOnDeviceRecognition,
            supportsOnDeviceRecognition: recognizer.supportsOnDeviceRecognition
        )

        if onDeviceRequirement == .unavailable {
            let message = LegacyOnDeviceRecognitionRequirement.unavailableErrorMessage
            call?.reject(message)
            emitErrorEvent(
                code: LegacyOnDeviceRecognitionRequirement.unavailableErrorCode,
                message: message,
                sessionId: sessionId
            )
            activeCall = nil
            finishSessionIfNeeded(
                sessionId: sessionId,
                reason: .error,
                errorCode: LegacyOnDeviceRecognitionRequirement.unavailableErrorCode
            )
            return
        }

        speechRecognizer = recognizer

        do {
            try configureAudioSession()
        } catch {
            call?.reject("Failed to configure audio session: \(error.localizedDescription)")
            emitErrorEvent(code: "AUDIO_SESSION_FAILED", message: error.localizedDescription, sessionId: sessionId)
            activeCall = nil
            finishSessionIfNeeded(sessionId: sessionId, reason: .error, errorCode: "AUDIO_SESSION_FAILED")
            return
        }

        let recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
        recognitionRequest.shouldReportPartialResults = options.partialResults

        if onDeviceRequirement == .required {
            // Honour `useOnDeviceRecognition` on the legacy path. Without this the
            // option has no effect here and the audio is sent to Apple's servers, even
            // though `SFSpeechRecognizer` has supported on-device recognition since
            // iOS 13. Verified on device: with this line, transcription keeps working
            // in airplane mode.
            if #available(iOS 13.0, *) {
                recognitionRequest.requiresOnDeviceRecognition = true
            }
        }
        if !options.contextualStrings.isEmpty {
            recognitionRequest.contextualStrings = options.contextualStrings
        }
        if #available(iOS 16.0, *) {
            recognitionRequest.addsPunctuation = options.addPunctuation
        }
        self.recognitionRequest = recognitionRequest

        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
            self?.emitAudioLevelIfNeeded(from: buffer, sessionId: sessionId)
        }
        hasInstalledTap = true

        audioEngine.prepare()

        do {
            try audioEngine.start()
            setMicrophoneListening(true)
            emitListeningState(state: "started", sessionId: sessionId, reason: restarting ? .results : .userStart, status: "started")
        } catch {
            call?.reject("Unable to start audio engine: \(error.localizedDescription)")
            emitErrorEvent(code: "AUDIO_ENGINE_START_FAILED", message: error.localizedDescription, sessionId: sessionId)
            activeCall = nil
            finishSessionIfNeeded(sessionId: sessionId, reason: .error, errorCode: "AUDIO_ENGINE_START_FAILED")
            return
        }

        if options.partialResults, let call {
            call.resolve()
            activeCall = nil
        }

        recognitionTask = recognizer.recognitionTask(with: recognitionRequest) { [weak self] result, error in
            guard let self else {
                return
            }

            DispatchQueue.main.async {
                guard self.activeSessionId == sessionId else {
                    return
                }

                if let result {
                    let matches = self.buildMatches(from: result, maxResults: options.maxResults)
                    self.latestPartialMatches = matches

                    if result.isFinal {
                        if self.prepareContinuousRestartIfNeeded(matches: matches, sessionId: sessionId) {
                            self.clearLegacyRecognitionResources()
                            self.setMicrophoneListening(false)
                            self.scheduleContinuousRestart(sessionId: sessionId)
                            return
                        }

                        if options.partialResults {
                            self.emitPartialResultEvent(
                                matches: matches,
                                includeAccumulatedText: !self.accumulatedTranscriptText().isEmpty
                            )
                        } else {
                            let startCall = self.activeCall
                            self.activeCall = nil
                            startCall?.resolve(["matches": matches])
                        }

                        self.finishSessionIfNeeded(
                            sessionId: sessionId,
                            reason: self.pendingStopReason ?? .results,
                            errorCode: nil
                        )
                    } else if options.partialResults {
                        self.emitPartialResultEvent(matches: matches)
                    }
                }

                if let error {
                    self.handleRecognitionError(error, sessionId: sessionId)
                }
            }
        }
    }

    private func activateNewSession(call: CAPPluginCall, options: RecognitionOptions) -> Int {
        nextSessionId += 1
        let sessionId = nextSessionId
        activeSessionId = sessionId
        activeCall = call
        currentOptions = options
        latestPartialMatches = []
        accumulatedTranscript = ""
        pendingStopReason = nil
        emittedStoppingSessionId = nil
        cancelPendingContinuousRestart()

        emitListeningState(
            state: "startingListening",
            sessionId: sessionId,
            reason: .userStart
        )
        return sessionId
    }

    @MainActor
    func startModernSessionForTesting(
        _ session: any ModernRecognitionSession,
        call: CAPPluginCall,
        partialResults: Bool = false
    ) -> Task<Void, Never>? {
        if activeSessionId != nil || isRecognitionActive {
            call.reject("Speech recognition is already running.")
            return nil
        }

        let options = RecognitionOptions(
            language: "en-US",
            maxResults: maxDefaultResults,
            partialResults: partialResults,
            addPunctuation: false,
            contextualStrings: [],
            useOnDeviceRecognition: true,
            preferLegacyRecognizer: false,
            continuousPTT: false,
            useDictationTranscriber: false
        )
        let sessionId = activateNewSession(call: call, options: options)
        return startModernRecognition(
            session: session,
            call: call,
            options: options,
            sessionId: sessionId,
            restarting: false
        )
    }

    @available(iOS 26.0, *)
    @MainActor
    private func beginModernRecognition(
        call: CAPPluginCall?,
        options: RecognitionOptions,
        locale: Locale,
        sessionId: Int,
        restarting: Bool
    ) {
        let session = SpeechAnalyzerRecognitionSession(
            locale: locale,
            maxResults: options.maxResults,
            includePartialResults: options.partialResults,
            contextualStrings: options.contextualStrings,
            transcriberKind: options.useDictationTranscriber ? .dictation : .speech
        )
        _ = startModernRecognition(
            session: session,
            call: call,
            options: options,
            sessionId: sessionId,
            restarting: restarting
        )
    }

    @discardableResult
    @MainActor
    private func startModernRecognition(
        session: any ModernRecognitionSession,
        call: CAPPluginCall?,
        options: RecognitionOptions,
        sessionId: Int,
        restarting: Bool
    ) -> Task<Void, Never> {
        modernRecognitionSession = session
        configureModernSessionHandlers(session, options: options, sessionId: sessionId, restarting: restarting)

        return Task { @MainActor [weak self, weak session] in
            guard let self, let session else {
                return
            }

            await ModernRecognitionStartRunner.run(
                session: session,
                isCurrent: { [weak self, weak session] in
                    guard let self, let session else {
                        return false
                    }
                    return self.isActiveUnstoppedModernSession(session, sessionId: sessionId)
                },
                onStartSucceeded: { [weak self] in
                    guard let self else {
                        return
                    }
                    if options.partialResults, let call, self.activeCall === call {
                        self.activeCall = nil
                        call.resolve()
                    }
                },
                onStartFailed: { [weak self] error in
                    guard let self else {
                        return
                    }
                    if let call, self.activeCall === call {
                        self.activeCall = nil
                        call.reject(error.localizedDescription)
                    }
                    self.emitErrorEvent(code: "MODERN_START_FAILED", message: error.localizedDescription, sessionId: sessionId)
                    self.finishSessionIfNeeded(sessionId: sessionId, reason: .error, errorCode: "MODERN_START_FAILED")
                }
            )
        }
    }

    @MainActor
    private func configureModernSessionHandlers(
        _ session: any ModernRecognitionSession,
        options: RecognitionOptions,
        sessionId: Int,
        restarting: Bool
    ) {
        session.onAudioLevel = { [weak self, weak session] level in
            guard let self, let session, self.isCurrentModernSession(session, sessionId: sessionId) else {
                return
            }
            self.notifyListeners("audioLevel", data: ["level": level])
        }

        session.onListeningStarted = { [weak self, weak session] in
            guard let self, let session, self.isCurrentModernSession(session, sessionId: sessionId) else {
                return
            }

            self.setMicrophoneListening(true)
            self.emitListeningState(state: "started", sessionId: sessionId, reason: restarting ? .results : .userStart, status: "started")
        }

        session.onListeningStopped = { [weak self, weak session] in
            guard let self, let session, self.isCurrentModernSession(session, sessionId: sessionId) else {
                return
            }

            if self.pendingContinuousRestartSessionId == sessionId {
                self.modernRecognitionSession = nil
                self.scheduleContinuousRestart(sessionId: sessionId)
                return
            }

            self.finishSessionIfNeeded(
                sessionId: sessionId,
                reason: self.pendingStopReason ?? .results,
                errorCode: nil,
                sessionAlreadyStopped: true
            )
        }

        session.onResult = { [weak self, weak session] matches, isFinal in
            guard let self, let session, self.isCurrentModernSession(session, sessionId: sessionId) else {
                return
            }

            self.handleModernResult(matches, isFinal: isFinal, options: options, sessionId: sessionId)
        }

        session.onError = { [weak self, weak session] error in
            guard let self, let session, self.isCurrentModernSession(session, sessionId: sessionId) else {
                return
            }

            self.handleRecognitionError(error, sessionId: sessionId)
        }
    }

    private func handleModernResult(_ matches: [String], isFinal: Bool, options: RecognitionOptions, sessionId: Int) {
        latestPartialMatches = matches

        if isFinal {
            if prepareContinuousRestartIfNeeded(matches: matches, sessionId: sessionId) {
                return
            }

            if options.partialResults {
                emitPartialResultEvent(
                    matches: matches,
                    includeAccumulatedText: !accumulatedTranscriptText().isEmpty
                )
            } else {
                let startCall = activeCall
                activeCall = nil
                startCall?.resolve(["matches": matches])
            }
            pendingStopReason = pendingStopReason ?? .results
        } else if options.partialResults {
            emitPartialResultEvent(matches: matches)
        }
    }

    private func isCurrentModernSession(_ session: any ModernRecognitionSession, sessionId: Int) -> Bool {
        (modernRecognitionSession as AnyObject?) === (session as AnyObject) && activeSessionId == sessionId
    }

    private func isActiveUnstoppedModernSession(_ session: any ModernRecognitionSession, sessionId: Int) -> Bool {
        isCurrentModernSession(session, sessionId: sessionId) &&
            pendingStopReason != .userStop &&
            pendingStopReason != .forceStop
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, options: [.defaultToSpeaker, .duckOthers])
        try session.setMode(.measurement)
        legacyAudioSessionGeneration = try AudioSessionOwnership.activate {
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        }
        isLegacyAudioSessionActive = true
    }

    /// `.duckOthers` keeps other apps' audio lowered until the session is released, so release it once a session ends.
    private func deactivateLegacyAudioSessionIfNeeded() {
        guard isLegacyAudioSessionActive else {
            return
        }

        AudioSessionOwnership.deactivateIfLatest(legacyAudioSessionGeneration) {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            } catch {
                // Ignore deactivation failures during cleanup.
            }
        }

        isLegacyAudioSessionActive = false
    }

    private func endLegacyRecognitionCaptureForStop() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }

        if hasInstalledTap {
            audioEngine.inputNode.removeTap(onBus: 0)
            hasInstalledTap = false
        }

        recognitionRequest?.endAudio()
    }

    private func clearLegacyRecognitionResources() {
        endLegacyRecognitionCaptureForStop()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        speechRecognizer = nil
    }

    private func scheduleStopFallbackFinish(sessionId: Int, reason: ListeningReason) {
        guard LegacyStopFallbackScheduling.shouldScheduleNewFallback(hasExistingFallback: stopFallbackWorkItem != nil) else {
            return
        }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else {
                return
            }
            self.finishSessionIfNeeded(sessionId: sessionId, reason: reason, errorCode: nil)
        }

        stopFallbackWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + RecognitionStopTiming.legacyStopFallbackTimeout,
            execute: workItem
        )
    }

    private func cancelPendingStopFallback() {
        stopFallbackWorkItem?.cancel()
        stopFallbackWorkItem = nil
    }

    private func finishSessionIfNeeded(
        sessionId: Int,
        reason: ListeningReason,
        errorCode: String?,
        sessionAlreadyStopped: Bool = false
    ) {
        guard activeSessionId == sessionId else {
            return
        }

        emitStoppingIfNeeded(sessionId: sessionId, reason: reason, errorCode: errorCode)

        activeSessionId = nil
        currentOptions = nil
        pendingStopReason = nil
        emittedStoppingSessionId = nil
        cancelPendingContinuousRestart()
        cancelPendingStopFallback()

        if let modernSession = modernRecognitionSession,
           !sessionAlreadyStopped {
            stopModernSessionWithDeadline(modernSession) {
                if (self.modernRecognitionSession as AnyObject?) === (modernSession as AnyObject) {
                    self.modernRecognitionSession = nil
                }
                self.finalizeFinishedSession(sessionId: sessionId, reason: reason, errorCode: errorCode)
            }
            return
        }

        if let modernSession = modernRecognitionSession,
           sessionAlreadyStopped,
           (modernRecognitionSession as AnyObject?) === (modernSession as AnyObject) {
            modernRecognitionSession = nil
        }

        finalizeFinishedSession(sessionId: sessionId, reason: reason, errorCode: errorCode)
    }

    /// stop()/forceStop() with no active session id: a modern session stored after its id was cleared
    /// would otherwise keep isRecognitionActive true and reject every start() until relaunch.
    private func resolveAfterClearingOrphanedModernSession(_ call: CAPPluginCall) {
        if let orphan = modernRecognitionSession {
            setMicrophoneListening(false)
            stopModernSessionWithDeadline(orphan) {
                if (self.modernRecognitionSession as AnyObject?) === (orphan as AnyObject) {
                    self.modernRecognitionSession = nil
                }
                call.resolve()
            }
            return
        }
        call.resolve()
    }

    /// Stops `session`, then runs `settle` exactly once: when the stop returns, or when
    /// `modernStopDeadline` passes first. COR-4381: a stop that never returned left `activeSessionId`
    /// set and rejected every later start(). `settle` must be safe for a stale session: callers guard
    /// on `activeSessionId == sessionId` and `modernRecognitionSession === session`.
    private func stopModernSessionWithDeadline(
        _ session: any ModernRecognitionSession,
        settle: @escaping @MainActor () -> Void
    ) {
        let once = ModernStopSettleOnce()
        let deadline = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.modernStopDeadlineSeconds * 1_000_000_000))
            guard !Task.isCancelled, once.claim() else {
                return
            }
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                SpeechAnalyzerTeardownLog.stopBackstopFired(deadline: Self.modernStopDeadlineSeconds)
            }
            #endif
            settle()
        }
        Task { @MainActor in
            await session.stop()
            deadline.cancel()
            guard once.claim() else {
                return
            }
            settle()
        }
    }

    private func rejectPendingStartCallIfNeeded(message: String) {
        guard let startCall = activeCall else {
            return
        }

        activeCall = nil
        startCall.reject(message)
    }

    private func handleRecognitionError(_ error: Error, sessionId: Int) {
        guard activeSessionId == sessionId else {
            return
        }

        if pendingContinuousRestartSessionId == sessionId, pendingStopReason == nil {
            return
        }

        if LegacySpeechRecognitionBenignStopError.isBenignAfterUserStop(error, isUserStop: pendingStopReason == .userStop) {
            finishSessionIfNeeded(sessionId: sessionId, reason: .userStop, errorCode: nil)
            return
        }

        let code = errorCode(for: error)
        emitErrorEvent(code: code, message: error.localizedDescription, sessionId: sessionId)

        if let startCall = activeCall, !(currentOptions?.partialResults ?? false) {
            activeCall = nil
            startCall.reject(error.localizedDescription)
        }

        finishSessionIfNeeded(sessionId: sessionId, reason: pendingStopReason ?? .error, errorCode: code)
    }


    private func emitAudioLevelIfNeeded(from buffer: AVAudioPCMBuffer, sessionId: Int) {
        let now = CACurrentMediaTime()
        guard AudioLevelMetering.shouldEmit(now: now, lastEmit: &lastAudioLevelEmitTime) else {
            return
        }
        let level = AudioLevelMetering.normalizedAudioLevel(from: buffer)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activeSessionId == sessionId else {
                return
            }
            self.notifyListeners("audioLevel", data: ["level": level])
        }
    }

    private func buildMatches(from result: SFSpeechRecognitionResult, maxResults: Int) -> [String] {
        var matches: [String] = []
        for transcription in result.transcriptions where matches.count < maxResults {
            matches.append(transcription.formattedString)
        }
        return matches
    }

    private func finalizeFinishedSession(sessionId: Int, reason: ListeningReason, errorCode: String?) {
        // A late finish for an older session must not reset state a newer session now owns.
        if activeSessionId == nil {
            clearLegacyRecognitionResources()
            deactivateLegacyAudioSessionIfNeeded()
            resetContinuousPTTState()
            setMicrophoneListening(false)
            resolveDeferredLegacyStopCalls()
        }
        notifyListeners("readyForNextSession", data: ["sessionId": sessionId])
        emitListeningState(state: "stopped", sessionId: sessionId, reason: reason, errorCode: errorCode, status: "stopped")
    }

    private func setMicrophoneListening(_ listening: Bool) {
        isMicrophoneListening = listening
    }

    private func deferLegacyStopCallResolution(_ call: CAPPluginCall) {
        deferredLegacyStopCalls.append(call)
    }

    private func resolveDeferredLegacyStopCalls() {
        let calls = deferredLegacyStopCalls
        deferredLegacyStopCalls = []
        for pendingCall in calls {
            pendingCall.resolve()
        }
    }

    private func prepareContinuousRestartIfNeeded(matches: [String], sessionId: Int) -> Bool {
        guard shouldRestartContinuousPTT(sessionId: sessionId) else {
            return false
        }

        if let text = matches.first?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            appendToAccumulatedTranscript(text)
        }

        pendingContinuousRestartSessionId = sessionId
        emitPartialResultEvent(matches: matches, isRestarting: true)
        latestPartialMatches = []
        return true
    }

    private func shouldRestartContinuousPTT(sessionId: Int) -> Bool {
        activeSessionId == sessionId &&
            currentOptions?.continuousPTT == true &&
            pttButtonHeld &&
            pendingStopReason == nil
    }

    private func scheduleContinuousRestart(sessionId: Int) {
        guard activeSessionId == sessionId, let options = currentOptions else {
            pendingContinuousRestartSessionId = nil
            return
        }

        cancelPendingContinuousRestart()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else {
                return
            }
            guard self.pendingContinuousRestartSessionId == sessionId,
                  self.shouldRestartContinuousPTT(sessionId: sessionId)
            else {
                self.pendingContinuousRestartSessionId = nil
                return
            }

            self.pendingContinuousRestartSessionId = nil
            self.beginRecognition(call: nil, options: options, sessionId: sessionId, restarting: true)
        }

        continuousRestartWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + continuousRestartDelay, execute: workItem)
    }

    private func cancelPendingContinuousRestart() {
        continuousRestartWorkItem?.cancel()
        continuousRestartWorkItem = nil
    }

    private func resetContinuousPTTState() {
        cancelPendingContinuousRestart()
        pendingContinuousRestartSessionId = nil
        accumulatedTranscript = ""
        latestPartialMatches = []
    }

    private func emitPartialResultEvent(
        matches: [String],
        isRestarting: Bool = false,
        forced: Bool = false,
        includeAccumulatedText: Bool = false
    ) {
        var payload: [String: Any] = [:]

        if !matches.isEmpty {
            payload["matches"] = matches
        }

        if includeAccumulatedText {
            let text = currentTranscriptText(currentMatches: matches)
            if !text.isEmpty {
                payload["accumulatedText"] = text
            }
        } else {
            let accumulated = accumulatedTranscriptText()
            if !accumulated.isEmpty {
                payload["accumulated"] = accumulated
            }
        }

        if isRestarting {
            payload["isRestarting"] = true
        }

        if forced {
            payload["forced"] = true
        }

        guard !payload.isEmpty else {
            return
        }

        notifyListeners("partialResults", data: payload)
    }

    private func appendToAccumulatedTranscript(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }

        if accumulatedTranscript.isEmpty {
            accumulatedTranscript = trimmed
        } else {
            accumulatedTranscript += " " + trimmed
        }
    }

    private func accumulatedTranscriptText() -> String {
        accumulatedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func currentTranscriptText(currentMatches: [String]? = nil) -> String {
        let accumulated = accumulatedTranscriptText()
        let current = (currentMatches ?? latestPartialMatches)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if accumulated.isEmpty {
            return current
        }
        if current.isEmpty {
            return accumulated
        }
        return accumulated + " " + current
    }

    private func emitListeningState(
        state: String,
        sessionId: Int,
        reason: ListeningReason,
        errorCode: String? = nil,
        status: String? = nil
    ) {
        var payload: [String: Any] = [
            "state": state,
            "sessionId": sessionId,
            "reason": reason.rawValue
        ]
        if let errorCode {
            payload["errorCode"] = errorCode
        }
        if let status {
            payload["status"] = status
        }
        notifyListeners("listeningState", data: payload)
    }

    private func emitStoppingIfNeeded(sessionId: Int, reason: ListeningReason, errorCode: String?) {
        guard emittedStoppingSessionId != sessionId else {
            return
        }

        emittedStoppingSessionId = sessionId
        emitListeningState(
            state: "stoppingListening",
            sessionId: sessionId,
            reason: reason,
            errorCode: errorCode
        )
    }

    private func emitErrorEvent(code: String, message: String, sessionId: Int) {
        notifyListeners("error", data: [
            "code": code,
            "message": message,
            "sessionId": sessionId
        ])
    }

    private func errorCode(for error: Error) -> String {
        let nsError = error as NSError
        let sanitizedDomain = nsError.domain
            .replacingOccurrences(of: "[^A-Za-z0-9]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            .uppercased()
        return sanitizedDomain.isEmpty ? "IOS_\(nsError.code)" : "\(sanitizedDomain)_\(nsError.code)"
    }

    private var isSpeechPermissionGranted: Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .notDetermined, .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private var isRecognitionActive: Bool {
        if activeSessionId != nil {
            return true
        }

        if audioEngine.isRunning || recognitionTask != nil {
            return true
        }

        if modernRecognitionSession != nil {
            return true
        }

        return false
    }

    private var permissionState: PermissionState {
        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        let micStatus = AVAudioSession.sharedInstance().recordPermission

        if speechStatus == .denied || speechStatus == .restricted || micStatus == .denied {
            return .denied
        }

        if speechStatus == .notDetermined || micStatus == .undetermined {
            return .prompt
        }

        return .granted
    }
}
// swiftlint:enable type_body_length

private struct RecognitionOptions {
    let language: String
    let maxResults: Int
    let partialResults: Bool
    let addPunctuation: Bool
    let contextualStrings: [String]
    let useOnDeviceRecognition: Bool
    /// Skip the modern (SpeechAnalyzer) path even when it is available.
    let preferLegacyRecognizer: Bool
    let continuousPTT: Bool
    /// iOS 26+ SpeechAnalyzer path only: use `DictationTranscriber` instead of `SpeechTranscriber`.
    let useDictationTranscriber: Bool
}

/// Which recognition path activated the shared AVAudioSession last, so a late teardown on one path
/// doesn't deactivate audio a newer session on either path now owns.
enum AudioSessionOwnership {
    private static let lock = NSLock()
    private static var latest = 0

    /// The lock guards only the generation counter, never an AVAudioSession call, so a hung setActive
    /// can't block the next start. Claiming after activation keeps "newest activation wins".
    static func activate(_ body: () throws -> Void) rethrows -> Int {
        try body()
        lock.lock(); defer { lock.unlock() }
        latest += 1
        return latest
    }

    /// The check-then-deactivate window is accepted: a rare lost activation beats a blocked main thread.
    static func deactivateIfLatest(_ generation: Int, _ body: () -> Void) {
        lock.lock()
        let isLatest = generation == latest
        lock.unlock()
        if isLatest {
            body()
        }
    }
}

/// One-shot claim shared by a session stop and its backstop deadline.
final class ModernStopSettleOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else {
            return false
        }
        claimed = true
        return true
    }
}
