import type { PermissionState, PluginListenerHandle } from '@capacitor/core';

/**
 * Permission map returned by `checkPermissions` and `requestPermissions`.
 *
 * On Android the state maps to the `RECORD_AUDIO` permission.
 * On iOS it combines speech recognition plus microphone permission.
 */
export interface SpeechRecognitionPermissionStatus {
  speechRecognition: PermissionState;
}

/**
 * Configure how the recognizer behaves when calling {@link SpeechRecognitionPlugin.start}.
 */
export interface SpeechRecognitionStartOptions {
  /**
   * Locale identifier such as `en-US`. When omitted the device language is used.
   */
  language?: string;
  /**
   * Maximum number of final matches returned by native APIs. Defaults to `5`.
   */
  maxResults?: number;
  /**
   * Prompt message shown inside the Android system dialog (ignored on iOS).
   */
  prompt?: string;
  /**
   * When `true`, Android shows the OS speech dialog instead of running inline recognition.
   * Defaults to `false`.
   */
  popup?: boolean;
  /**
   * Emits partial transcription updates through the `partialResults` listener while audio is captured.
   */
  partialResults?: boolean;
  /**
   * Enables native punctuation handling where supported (iOS 16+).
   */
  addPunctuation?: boolean;
  /**
   * Words or phrases that should be recognized more accurately by native speech APIs.
   *
   * On iOS, these are passed to `SFSpeechRecognitionRequest.contextualStrings`
   * when the plugin uses the legacy `SFSpeechRecognizer` path. That path is the
   * default on all iOS versions, the fallback below iOS 26, and still available on
   * iOS 26+ either by leaving `useOnDeviceRecognition` disabled or by setting
   * `preferLegacyRecognizer`, so contextual strings and on-device recognition can
   * be used together.
   *
   * On iOS 26+, when the plugin uses the `SpeechAnalyzer` path, the same strings
   * are passed through `AnalysisContext.contextualStrings` via
   * `SpeechAnalyzer.setContext(_:)`.
   *
   * Ignored by Android.
   */
  contextualStrings?: string[];
  /**
   * Opt in to the platform's newer on-device recognition path when available.
   *
   * On iOS 26+, this uses Apple's `SpeechAnalyzer` pipeline with `SpeechTranscriber`,
   * or with `DictationTranscriber` when `iosTranscriber` is `'dictation'`.
   * On recent Android versions, this uses the on-device `SpeechRecognizer` path.
   *
   * It is intentionally opt-in so existing apps keep the legacy flow unless they choose
   * to roll out the new behavior.
   * On iOS, leaving this disabled keeps `SFSpeechRecognizer` on every supported OS version.
   * On the legacy `SFSpeechRecognizer` path, enabling this rejects with
   * `ON_DEVICE_RECOGNITION_UNAVAILABLE` when on-device recognition is not supported for the locale.
   * On iOS 26+, enabling this without `preferLegacyRecognizer` uses the modern `SpeechAnalyzer` path
   * when available; otherwise recognition falls back to the legacy path with the same rejection rule.
   *
   * Use {@link SpeechRecognitionPlugin.isOnDeviceRecognitionAvailable} before enabling it in production.
   *
   * Platform SDK docs:
   * iOS: [Speech](https://developer.apple.com/documentation/speech),
   * [SpeechAnalyzer](https://developer.apple.com/documentation/speech/speechanalyzer),
   * [SpeechTranscriber](https://developer.apple.com/documentation/speech/speechtranscriber),
   * [DictationTranscriber](https://developer.apple.com/documentation/speech/dictationtranscriber)
   * Android: [SpeechRecognizer](https://developer.android.com/reference/android/speech/SpeechRecognizer)
   *
   * Defaults to `false`.
   */
  useOnDeviceRecognition?: boolean;
  /**
   * iOS 26+ only: choose which Apple transcriber the `SpeechAnalyzer` path uses.
   *
   * - `'speech'` uses `SpeechTranscriber` (default).
   * - `'dictation'` uses `DictationTranscriber` with the `progressiveShortDictation` preset,
   *   the model behind keyboard dictation. For apps that dictate into a text field it can give
   *   faster in-progress results and better punctuation and accuracy.
   *
   * Only applies when the `SpeechAnalyzer` path is in use (see `useOnDeviceRecognition`).
   * Ignored on Android, on web, on iOS versions below 26 and on the legacy `SFSpeechRecognizer` path.
   * Locale support is checked against the chosen transcriber when recognition starts.
   * Neither locale API takes this option: on the iOS 26+ path `isOnDeviceRecognitionAvailable`
   * checks `SpeechTranscriber` locales, and `getSupportedLanguages` lists `SFSpeechRecognizer` locales.
   *
   * Platform SDK docs:
   * iOS: [DictationTranscriber](https://developer.apple.com/documentation/speech/dictationtranscriber)
   *
   * Defaults to `'speech'`.
   */
  iosTranscriber?: 'speech' | 'dictation';
  /**
   * iOS only: skip the modern `SpeechAnalyzer` path even when it is available,
   * so that `useOnDeviceRecognition` applies to `SFSpeechRecognizer`
   * (`requiresOnDeviceRecognition`) instead.
   *
   * Useful on iOS 26 devices where the modern path starts and stops a session
   * without ever emitting `partialResults`.
   *
   * @default false
   * @since 8.1.11
   */
  preferLegacyRecognizer?: boolean;
  /**
   * Allow a number of milliseconds of silence before splitting the recognition session into segments.
   * Required to be greater than zero and currently supported on Android only.
   */
  allowForSilence?: number;
  /**
   * Android 13+: ask the recognizer for a segmented session (`EXTRA_SEGMENTED_SESSION`) of this many milliseconds,
   * which keeps listening across pauses until it ends or `stop()` is called. Google's recognizer ends it at that
   * length. Support depends on the recognizer: one that ignores it ends at the first pause, as without this option.
   *
   * Each finished segment is added to `accumulated` in a `partialResults` event without `matches`, and the next
   * segment's `matches` start afresh, so the transcript so far is `accumulated` followed by `matches[0]`. The session
   * ends with `endOfSegmentedSession`, after which `listeningState` reports `stopped`.
   *
   * On Android, `start()` rejects it without `partialResults: true`, with `popup` or with `continuousPTT`, on every
   * version. Android 12 and below have no segmented sessions, so there the session ends at the first pause, as
   * without this option. Ignored on iOS (whose recognizer already listens through pauses) and on web.
   * Off unless greater than zero.
   *
   * @since 8.6.0
   */
  keepListeningMs?: number;
  /**
   * EXPERIMENTAL: Keep a PTT session alive across silence by restarting recognition while the button stays held.
   *
   * This restart behavior is implemented for Android inline recognition and iOS native recognition.
   */
  continuousPTT?: boolean;
  /**
   * Suppresses the Android system beep when inline recognition starts or restarts.
   *
   * Uses a best-effort combination of an undocumented recognizer intent extra and
   * temporary notification/system stream volume muting. Some devices ignore the
   * intent extra; the volume fallback is the portable path.
   *
   * Defaults to `true` when `continuousPTT` is enabled.
   */
  muteRecognizerBeep?: boolean;
}

/**
 * Raised whenever a partial transcription is produced.
 */
export interface SpeechRecognitionPartialResultEvent {
  /**
   * Current recognition matches when the native recognizer reports them.
   *
   * This can be omitted for forced or accumulated-only payloads.
   */
  matches?: string[];
  /**
   * Accumulated transcription from earlier continuous PTT cycles, or from the finished segments of a
   * `keepListeningMs` session.
   */
  accumulated?: string;
  /**
   * Final accumulated text including the current result.
   */
  accumulatedText?: string;
  /**
   * `true` when the plugin is restarting recognition inside a continuous PTT session.
   */
  isRestarting?: boolean;
  /**
   * `true` when the payload was emitted by `forceStop()`.
   */
  forced?: boolean;
}

/**
 * Raised whenever a segmented result is produced (Android only).
 */
export interface SpeechRecognitionSegmentResultEvent {
  matches: string[];
}

/**
 * Finite state values for the recognition session lifecycle.
 */
export type ListeningFiniteState = 'startingListening' | 'started' | 'stoppingListening' | 'stopped';

/**
 * Why a listening state transition happened.
 */
export type ListeningReason = 'userStart' | 'userStop' | 'forceStop' | 'results' | 'silence' | 'error' | 'unknown';

/**
 * Raised when the listening state changes.
 *
 * The original `status` field is preserved for backward compatibility and is present
 * on the binary `started` / `stopped` states.
 */
export interface SpeechRecognitionListeningEvent {
  /**
   * Finite state of the recognition session.
   */
  state?: ListeningFiniteState;
  /**
   * Unique identifier for the current listening session.
   */
  sessionId?: number;
  /**
   * Why this state transition occurred.
   */
  reason?: ListeningReason;
  /**
   * Error code when the transition is caused by an error.
   */
  errorCode?: string;
  /**
   * Backward-compatible binary state used by earlier releases.
   */
  status?: 'started' | 'stopped';
}

/**
 * Raised whenever native recognition reports an error.
 */
export interface SpeechRecognitionErrorEvent {
  code: string;
  message: string;
  sessionId: number;
}

/**
 * Live microphone level while recognition is active.
 *
 * `level` is normalized to `0..1` for easy waveform / meter UI.
 *
 * Emitted on iOS and Android only. Web accepts listener registration but does not emit events.
 */
export interface SpeechRecognitionAudioLevelEvent {
  level: number;
}

/**
 * Emitted after native resources have been torn down and the plugin is ready for another session.
 * On iOS, if a teardown step times out, a new start can be attempted while native cleanup finishes, though a subsequent on-device (`SpeechAnalyzer`) start may still reject while locale cleanup (`releaseLocales()`) remains pending.
 */
export interface SpeechRecognitionReadyEvent {
  sessionId: number;
}

export interface SpeechRecognitionAvailability {
  available: boolean;
}

export interface SpeechRecognitionMatches {
  matches?: string[];
}

export interface SpeechRecognitionLanguages {
  languages: string[];
}

export interface SpeechRecognitionListening {
  listening: boolean;
}

/**
 * Options for {@link SpeechRecognitionPlugin.forceStop}.
 */
export interface ForceStopOptions {
  /**
   * Android only: timeout in milliseconds before forcing stop via destroy/recreate.
   *
   * On iOS, the current session is stopped immediately and this value is ignored.
   *
   * Defaults to `1500`.
   */
  timeout?: number;
}

/**
 * Result from {@link SpeechRecognitionPlugin.getLastPartialResult}.
 */
export interface LastPartialResult {
  /**
   * Whether a partial result is currently cached.
   */
  available: boolean;
  /**
   * The most recent transcript text known to the native recognizer.
   */
  text: string;
  /**
   * All current match alternatives when available.
   */
  matches?: string[];
}

/**
 * Options for {@link SpeechRecognitionPlugin.setPTTState}.
 */
export interface PTTStateOptions {
  /**
   * Whether the PTT button is currently held.
   */
  held: boolean;
  /**
   * When set, updates whether Android should suppress the recognizer start beep for the active session.
   *
   * Beep suppression is best-effort and device-specific; see {@link SpeechRecognitionStartOptions.muteRecognizerBeep}.
   */
  mute?: boolean;
}

export interface SpeechRecognitionPlugin {
  /**
   * Checks whether the native speech recognition service is usable on the current device.
   */
  available(): Promise<SpeechRecognitionAvailability>;
  /**
   * Checks whether on-device speech recognition is available for the selected locale.
   *
   * This is the capability check you should use before enabling `useOnDeviceRecognition`.
   * On iOS, the result depends on which recognizer path `start()` will use:
   *
   * - When `preferLegacyRecognizer` is `false` (default) on iOS 26+, this checks the modern
   *   `SpeechAnalyzer` path.
   * - On older iOS versions, or when `preferLegacyRecognizer` is `true`, this checks
   *   `SFSpeechRecognizer.supportsOnDeviceRecognition` for the legacy path.
   *
   * Pass the same `preferLegacyRecognizer` value here and in `start()` so the availability
   * check matches the route that recognition will take.
   *
   * Platform SDK docs:
   * iOS: [Speech](https://developer.apple.com/documentation/speech)
   * Android: [SpeechRecognizer](https://developer.android.com/reference/android/speech/SpeechRecognizer)
   */
  isOnDeviceRecognitionAvailable(
    options?: Pick<SpeechRecognitionStartOptions, 'language' | 'preferLegacyRecognizer'>,
  ): Promise<SpeechRecognitionAvailability>;
  /**
   * Begins capturing audio and transcribing speech.
   *
   * When `partialResults` is `true`, the returned promise resolves immediately and updates are
   * streamed through the `partialResults` listener until the session ends.
   *
   * The default path keeps the legacy recognizer behavior for backward compatibility.
   * Pass `useOnDeviceRecognition: true` only after checking
   * {@link SpeechRecognitionPlugin.isOnDeviceRecognitionAvailable}.
   */
  start(options?: SpeechRecognitionStartOptions): Promise<SpeechRecognitionMatches>;
  /**
   * Stops listening and tears down native resources.
   *
   * On iOS, if a teardown step times out, the promise can resolve while native cleanup is still finishing.
   */
  stop(): Promise<void>;
  /**
   * Force stops the current session.
   *
   * On Android, this first tries a normal stop and then falls back to destroy/recreate after `timeout`.
   * On iOS, the current session is stopped immediately.
   *
   * If a partial transcript is cached, it is emitted through the `partialResults` listener with `forced: true`.
   */
  forceStop(options?: ForceStopOptions): Promise<void>;
  /**
   * Gets the last cached partial transcription result.
   */
  getLastPartialResult(): Promise<LastPartialResult>;
  /**
   * Updates the current push-to-talk button state.
   *
   * Use this together with `continuousPTT` or with a custom hold-to-talk flow.
   */
  setPTTState(options: PTTStateOptions): Promise<void>;
  /**
   * Gets the locales supported by the underlying recognizer.
   *
   * Android 13+ devices no longer expose this list; in that case `languages` is empty.
   */
  getSupportedLanguages(): Promise<SpeechRecognitionLanguages>;
  /**
   * Returns whether the plugin is actively listening for speech.
   */
  isListening(): Promise<SpeechRecognitionListening>;
  /**
   * Gets the current permission state.
   */
  checkPermissions(): Promise<SpeechRecognitionPermissionStatus>;
  /**
   * Requests the microphone + speech recognition permissions.
   */
  requestPermissions(): Promise<SpeechRecognitionPermissionStatus>;
  /**
   * Returns the native plugin version bundled with this package.
   *
   * Useful when reporting issues to confirm that native and JS versions match.
   */
  getPluginVersion(): Promise<{ version: string }>;
  /**
   * Listen for segmented session completion events (Android only).
   */
  addListener(eventName: 'endOfSegmentedSession', listenerFunc: () => void): Promise<PluginListenerHandle>;
  /**
   * Listen for segmented recognition results (Android only).
   */
  addListener(
    eventName: 'segmentResults',
    listenerFunc: (event: SpeechRecognitionSegmentResultEvent) => void,
  ): Promise<PluginListenerHandle>;
  /**
   * Listen for partial transcription updates emitted while `partialResults` is enabled.
   */
  addListener(
    eventName: 'partialResults',
    listenerFunc: (event: SpeechRecognitionPartialResultEvent) => void,
  ): Promise<PluginListenerHandle>;
  /**
   * Listen for changes to the native listening state.
   */
  addListener(
    eventName: 'listeningState',
    listenerFunc: (event: SpeechRecognitionListeningEvent) => void,
  ): Promise<PluginListenerHandle>;
  /**
   * Listen for recognition errors.
   */
  addListener(
    eventName: 'error',
    listenerFunc: (event: SpeechRecognitionErrorEvent) => void,
  ): Promise<PluginListenerHandle>;
  /**
   * Listen for live microphone input level while recognition is active.
   *
   * Emits roughly 10 to 20 times per second with a normalized `0..1` level.
   * No events are emitted when recognition is idle.
   *
   * iOS and Android only. Web accepts listener registration but does not emit events.
   */
  addListener(
    eventName: 'audioLevel',
    listenerFunc: (event: SpeechRecognitionAudioLevelEvent) => void,
  ): Promise<PluginListenerHandle>;
  /**
   * Listen for the recognizer becoming ready for another session.
   */
  addListener(
    eventName: 'readyForNextSession',
    listenerFunc: (event: SpeechRecognitionReadyEvent) => void,
  ): Promise<PluginListenerHandle>;
  /**
   * Removes every registered listener.
   */
  removeAllListeners(): Promise<void>;
}
