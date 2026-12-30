import Capacitor
import XCTest
@testable import SpeechRecognitionPlugin

private final class AsyncTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class AsyncTestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func awaitRelease() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if released {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let pending = waiters
        waiters = []
        lock.unlock()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class IdleWaiterRegistrationAwaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var pendingSignals = 0

    func waitForNext() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if pendingSignals > 0 {
                pendingSignals -= 1
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func signal() {
        lock.lock()
        if let waiter = waiters.first {
            waiters.removeFirst()
            lock.unlock()
            waiter.resume()
        } else {
            pendingSignals += 1
            lock.unlock()
        }
    }
}

final class SpeechRecognitionPluginTests: XCTestCase {
    func testLegacyOnDeviceRequirement_notRequiredWhenFlagDisabled() {
        XCTAssertEqual(
            LegacyOnDeviceRecognitionRequirement.evaluate(
                useOnDeviceRecognition: false,
                supportsOnDeviceRecognition: false
            ),
            .notRequired
        )
        XCTAssertEqual(
            LegacyOnDeviceRecognitionRequirement.evaluate(
                useOnDeviceRecognition: false,
                supportsOnDeviceRecognition: true
            ),
            .notRequired
        )
    }

    func testLegacyOnDeviceRequirement_requiredWhenSupported() {
        XCTAssertEqual(
            LegacyOnDeviceRecognitionRequirement.evaluate(
                useOnDeviceRecognition: true,
                supportsOnDeviceRecognition: true
            ),
            .required
        )
    }

    func testLegacyOnDeviceRequirement_unavailableWhenRequestedButNotSupported() {
        XCTAssertEqual(
            LegacyOnDeviceRecognitionRequirement.evaluate(
                useOnDeviceRecognition: true,
                supportsOnDeviceRecognition: false
            ),
            .unavailable
        )
    }

    func testLegacyOnDeviceRequirement_unavailableErrorMetadataMatchesAndroid() {
        XCTAssertEqual(
            LegacyOnDeviceRecognitionRequirement.unavailableErrorCode,
            "ON_DEVICE_RECOGNITION_UNAVAILABLE"
        )
        XCTAssertEqual(
            LegacyOnDeviceRecognitionRequirement.unavailableErrorMessage,
            "On-device speech recognition is not available on this device."
        )
    }

    func testOnDeviceAvailabilityRoute_modernWhenModernOSAndLegacyNotPreferred() {
        XCTAssertEqual(
            OnDeviceRecognitionAvailabilityResolver.route(
                preferLegacyRecognizer: false,
                modernPathSupportedOnOS: true
            ),
            .modern
        )
    }

    func testOnDeviceAvailabilityRoute_legacyWhenLegacyPreferredOnModernOS() {
        XCTAssertEqual(
            OnDeviceRecognitionAvailabilityResolver.route(
                preferLegacyRecognizer: true,
                modernPathSupportedOnOS: true
            ),
            .legacy
        )
    }

    func testOnDeviceAvailabilityRoute_legacyWhenModernOSUnsupported() {
        XCTAssertEqual(
            OnDeviceRecognitionAvailabilityResolver.route(
                preferLegacyRecognizer: false,
                modernPathSupportedOnOS: false
            ),
            .legacy
        )
    }

    func testOnDeviceAvailabilityRoute_legacyWhenLegacyPreferredOnOlderOS() {
        XCTAssertEqual(
            OnDeviceRecognitionAvailabilityResolver.route(
                preferLegacyRecognizer: true,
                modernPathSupportedOnOS: false
            ),
            .legacy
        )
    }

    func testLegacyOnDeviceAvailability_falseWhenRecognizerMissing() {
        XCTAssertFalse(
            OnDeviceRecognitionAvailabilityResolver.legacyAvailability(
                recognizerExists: false,
                supportsOnDeviceRecognition: true
            )
        )
    }

    func testLegacyOnDeviceAvailability_falseWhenOnDeviceUnsupported() {
        XCTAssertFalse(
            OnDeviceRecognitionAvailabilityResolver.legacyAvailability(
                recognizerExists: true,
                supportsOnDeviceRecognition: false
            )
        )
    }

    func testLegacyOnDeviceAvailability_trueWhenOnDeviceSupported() {
        XCTAssertTrue(
            OnDeviceRecognitionAvailabilityResolver.legacyAvailability(
                recognizerExists: true,
                supportsOnDeviceRecognition: true
            )
        )
    }

    func testBeginRecognitionRouteAlignment_prefersModernOnlyWhenEligible() {
        let modernPathSupportedOnOS = true
        let preferLegacyRecognizer = false
        let useOnDeviceRecognition = true

        let availabilityRoute = OnDeviceRecognitionAvailabilityResolver.route(
            preferLegacyRecognizer: preferLegacyRecognizer,
            modernPathSupportedOnOS: modernPathSupportedOnOS
        )
        let beginRecognitionUsesModern =
            modernPathSupportedOnOS &&
            useOnDeviceRecognition &&
            !preferLegacyRecognizer

        XCTAssertEqual(availabilityRoute, .modern)
        XCTAssertTrue(beginRecognitionUsesModern)
    }

    func testLegacyRecognitionStopStrategy_waitsWhenTaskIsRunning() {
        XCTAssertEqual(
            LegacyRecognitionStopStrategy.resolve(hasRecognitionRequest: true, hasRecognitionTask: true),
            .waitForFinalResult
        )
    }

    func testLegacyRecognitionStopStrategy_immediateWhenNoTask() {
        XCTAssertEqual(
            LegacyRecognitionStopStrategy.resolve(hasRecognitionRequest: true, hasRecognitionTask: false),
            .immediateCleanup
        )
        XCTAssertEqual(
            LegacyRecognitionStopStrategy.resolve(hasRecognitionRequest: false, hasRecognitionTask: false),
            .immediateCleanup
        )
    }

    func testRecognitionStopTiming_legacyFallbackMatchesAndroidStopFallback() {
        XCTAssertEqual(RecognitionStopTiming.legacyStopFallbackTimeout, 2.0)
    }

    func testLegacyStopFallbackScheduling_skipsWhenFallbackAlreadyScheduled() {
        XCTAssertTrue(LegacyStopFallbackScheduling.shouldScheduleNewFallback(hasExistingFallback: false))
        XCTAssertFalse(LegacyStopFallbackScheduling.shouldScheduleNewFallback(hasExistingFallback: true))
    }

    func testLegacySpeechRecognitionBenignStopError_onlyForUserStop() {
        let noSpeech = NSError(domain: "kAFAssistantErrorDomain", code: 1110)
        let canceled = NSError(domain: "kLSRErrorDomain", code: 301)
        let other = NSError(domain: "kAFAssistantErrorDomain", code: 1100)

        XCTAssertTrue(LegacySpeechRecognitionBenignStopError.isBenignAfterUserStop(noSpeech, isUserStop: true))
        XCTAssertTrue(LegacySpeechRecognitionBenignStopError.isBenignAfterUserStop(canceled, isUserStop: true))
        XCTAssertFalse(LegacySpeechRecognitionBenignStopError.isBenignAfterUserStop(other, isUserStop: true))
        XCTAssertFalse(LegacySpeechRecognitionBenignStopError.isBenignAfterUserStop(noSpeech, isUserStop: false))
    }

    func testInFlightAudioBufferCounter_waitUntilIdleBlocksForPendingTapWork() async {
        let counter = InFlightAudioBufferCounter()
        counter.registerPendingWork()
        let idleReached = AsyncTestFlag()
        let registration = IdleWaiterRegistrationAwaiter()
        counter.idleWaiterRegistrationProbe.setHandler { registration.signal() }

        let waitRegistration = Task { await registration.waitForNext() }
        let idleTask = Task {
            await counter.waitUntilIdle()
            idleReached.set()
        }

        await waitRegistration.value
        XCTAssertFalse(idleReached.get())
        await counter.track {}

        await idleTask.value
        XCTAssertTrue(idleReached.get())
    }

    func testInFlightAudioBufferCounter_waitUntilIdleBlocksForInFlightWork() async {
        let counter = InFlightAudioBufferCounter()
        counter.registerPendingWork()
        let idleReached = AsyncTestFlag()
        let idleEarlyReached = AsyncTestFlag()
        let trackFinished = AsyncTestFlag()

        let registration = IdleWaiterRegistrationAwaiter()
        counter.idleWaiterRegistrationProbe.setHandler { registration.signal() }

        let waitFirstRegistration = Task { await registration.waitForNext() }
        let idleTask = Task {
            await counter.waitUntilIdle()
            idleReached.set()
        }

        let processingGate = AsyncTestGate()
        let processingStarted = Task {
            await counter.track {
                await processingGate.awaitRelease()
            }
            trackFinished.set()
        }

        await waitFirstRegistration.value
        XCTAssertFalse(idleReached.get())
        XCTAssertFalse(trackFinished.get())

        let waitSecondRegistration = Task { await registration.waitForNext() }
        let idleEarly = Task {
            await counter.waitUntilIdle()
            idleEarlyReached.set()
        }

        await waitSecondRegistration.value
        XCTAssertFalse(idleEarlyReached.get())

        processingGate.release()
        await processingStarted.value
        XCTAssertTrue(trackFinished.get())

        await idleTask.value
        await idleEarly.value
        XCTAssertTrue(idleReached.get())
        XCTAssertTrue(idleEarlyReached.get())
    }

    func testBeginRecognitionRouteAlignment_prefersLegacyWhenLegacyFlagSet() {
        let modernPathSupportedOnOS = true
        let preferLegacyRecognizer = true
        let useOnDeviceRecognition = true

        let availabilityRoute = OnDeviceRecognitionAvailabilityResolver.route(
            preferLegacyRecognizer: preferLegacyRecognizer,
            modernPathSupportedOnOS: modernPathSupportedOnOS
        )
        let beginRecognitionUsesModern =
            modernPathSupportedOnOS &&
            useOnDeviceRecognition &&
            !preferLegacyRecognizer

        XCTAssertEqual(availabilityRoute, .legacy)
        XCTAssertFalse(beginRecognitionUsesModern)
    }

    func testSpeechAnalyzerDeadline_returnsFalseWhenOperationNeverFinishes() async throws {
        guard #available(iOS 26.0, *) else {
            throw XCTSkip("SpeechAnalyzer needs iOS 26")
        }
        let neverReleased = AsyncTestGate()
        let timedOut = AsyncTestFlag()
        let started = ContinuousClock.now

        let finished = await SpeechAnalyzerDeadline.run(
            deadline: .milliseconds(200),
            onTimeout: { timedOut.set() },
            operation: { await neverReleased.awaitRelease() }
        )

        XCTAssertFalse(finished)
        XCTAssertTrue(timedOut.get())
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        neverReleased.release()
    }

    func testSpeechAnalyzerDeadline_returnsTrueWhenOperationFinishesInTime() async throws {
        guard #available(iOS 26.0, *) else {
            throw XCTSkip("SpeechAnalyzer needs iOS 26")
        }
        let timedOut = AsyncTestFlag()

        let finished = await SpeechAnalyzerDeadline.run(
            deadline: .seconds(5),
            onTimeout: { timedOut.set() },
            operation: {}
        )

        XCTAssertTrue(finished)
        XCTAssertFalse(timedOut.get())
    }

    func testModernStopSettleOnce_onlyOneOfStopAndBackstopSettles() async {
        let once = ModernStopSettleOnce()

        let winners = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<64 {
                group.addTask { once.claim() }
            }
            var count = 0
            for await won in group where won {
                count += 1
            }
            return count
        }

        XCTAssertEqual(winners, 1)
        XCTAssertFalse(once.claim())
    }

    func testSpeechAnalyzerPendingLocaleRelease_timeoutKeepsFenceArmedUntilCompletion() async throws {
        guard #available(iOS 26.0, *) else {
            throw XCTSkip("SpeechAnalyzer needs iOS 26")
        }
        let pendingRelease = SpeechAnalyzerPendingLocaleRelease()
        let releaseGate = AsyncTestGate()
        let tracked = pendingRelease.track {
            await releaseGate.awaitRelease()
        }

        XCTAssertTrue(pendingRelease.hasPending)
        let firstWait = await pendingRelease.waitForPending(deadline: .milliseconds(100))
        XCTAssertFalse(firstWait)
        XCTAssertTrue(pendingRelease.hasPending)

        let secondWait = await pendingRelease.waitForPending(deadline: .milliseconds(100))
        XCTAssertFalse(secondWait)
        XCTAssertTrue(pendingRelease.hasPending)

        releaseGate.release()
        await tracked.value

        XCTAssertFalse(pendingRelease.hasPending)
        let afterCompletion = await pendingRelease.waitForPending(deadline: .seconds(1))
        XCTAssertTrue(afterCompletion)
    }

    func testSpeechAnalyzerPendingLocaleRelease_completingOneTaskKeepsOtherInFlightTaskTracked() async throws {
        guard #available(iOS 26.0, *) else {
            throw XCTSkip("SpeechAnalyzer needs iOS 26")
        }
        let pendingRelease = SpeechAnalyzerPendingLocaleRelease()
        let slowGate = AsyncTestGate()
        let fastGate = AsyncTestGate()
        let slowTask = pendingRelease.track {
            await slowGate.awaitRelease()
        }
        let fastTask = pendingRelease.track {
            await fastGate.awaitRelease()
        }

        fastGate.release()
        await fastTask.value

        XCTAssertTrue(pendingRelease.hasPending)
        let waitWhileSlowRunning = await pendingRelease.waitForPending(deadline: .milliseconds(100))
        XCTAssertFalse(waitWhileSlowRunning)
        XCTAssertTrue(pendingRelease.hasPending)

        let finalWaitTask = Task {
            await pendingRelease.waitForPending(deadline: .seconds(2))
        }
        slowGate.release()
        await slowTask.value

        let finalWait = await finalWaitTask.value
        XCTAssertTrue(finalWait)
        XCTAssertFalse(pendingRelease.hasPending)
    }
}

final class SpeechRecognitionRegressionTests: XCTestCase {
    @MainActor
    func testModernStart_stopDuringPendingReleaseWaitThenRestartPreservesNewCallAndSettlesOldCallOnce() async throws {
        guard #available(iOS 26.0, *) else {
            throw XCTSkip("SpeechAnalyzer needs iOS 26")
        }
        let plugin = SpeechRecognitionPlugin()
        let errorEvents = RecordedEventListener()
        plugin.addEventListener("error", listener: errorEvents.call)

        let pendingRelease = SpeechAnalyzerPendingLocaleRelease()
        let releaseGate = AsyncTestGate()
        let tracked = pendingRelease.track { await releaseGate.awaitRelease() }
        let enteredA = AsyncTestGate()

        let sessionA = StubModernRecognitionSession {
            enteredA.release()
            let released = await pendingRelease.waitForPending(deadline: .milliseconds(80))
            if !released {
                throw SpeechAnalyzerRecognitionError.setupFailed(
                    "Previous speech recognition locale cleanup is still in progress."
                )
            }
        }
        let sessionB = StubModernRecognitionSession()
        let callA = RecordedPluginCall(id: "start-a", methodName: "start")
        let stopCallA = RecordedPluginCall(id: "stop-a", methodName: "stop")
        let callB = RecordedPluginCall(id: "start-b", methodName: "start")

        let startTaskA = plugin.startModernSessionForTesting(sessionA, call: callA.call, partialResults: false)
        await enteredA.awaitRelease()

        plugin.stop(stopCallA.call)
        await stopCallA.awaitSettlement()
        XCTAssertEqual(callA.rejectCount, 1)
        XCTAssertEqual(callA.resolveCount, 0)

        let startTaskB = plugin.startModernSessionForTesting(sessionB, call: callB.call, partialResults: false)
        await startTaskB?.value
        await startTaskA?.value

        XCTAssertEqual(callA.rejectCount, 1)
        XCTAssertEqual(callA.resolveCount, 0)
        XCTAssertEqual(errorEvents.count, 0)
        XCTAssertEqual(callB.resolveCount, 0)
        XCTAssertEqual(callB.rejectCount, 0)

        sessionB.onResult?(["hello from B"], true)
        XCTAssertEqual(callB.resolveCount, 1)
        XCTAssertEqual(callB.lastResolvedMatches, ["hello from B"])

        releaseGate.release()
        await tracked.value
    }

    @MainActor
    func testModernStart_staleSuccessAfterStopStopsSupersededSessionAndPreservesNewCall() async {
        let plugin = SpeechRecognitionPlugin()
        let enteredA = AsyncTestGate()
        let releaseStartA = AsyncTestGate()

        let sessionA = StubModernRecognitionSession {
            enteredA.release()
            await releaseStartA.awaitRelease()
        }
        let sessionB = StubModernRecognitionSession()
        let callA = RecordedPluginCall(id: "start-a", methodName: "start")
        let stopCallA = RecordedPluginCall(id: "stop-a", methodName: "stop")
        let callB = RecordedPluginCall(id: "start-b", methodName: "start")

        let startTaskA = plugin.startModernSessionForTesting(sessionA, call: callA.call, partialResults: true)
        await enteredA.awaitRelease()

        plugin.stop(stopCallA.call)
        await stopCallA.awaitSettlement()
        XCTAssertEqual(callA.rejectCount, 1)
        XCTAssertEqual(callA.resolveCount, 0)
        XCTAssertEqual(sessionA.stopCallCount, 1)

        let startTaskB = plugin.startModernSessionForTesting(sessionB, call: callB.call, partialResults: false)
        await startTaskB?.value

        releaseStartA.release()
        await startTaskA?.value

        XCTAssertEqual(callA.resolveCount, 0)
        XCTAssertEqual(callA.rejectCount, 1)
        XCTAssertEqual(sessionA.stopCallCount, 2)

        sessionB.onResult?(["still active"], true)
        XCTAssertEqual(callB.resolveCount, 1)
        XCTAssertEqual(callB.lastResolvedMatches, ["still active"])
    }

    @MainActor
    func testModernStart_activeFailureRejectsCallOnceAndEmitsError() async {
        let plugin = SpeechRecognitionPlugin()
        let errorEvents = RecordedEventListener()
        plugin.addEventListener("error", listener: errorEvents.call)

        let sessionA = StubModernRecognitionSession {
            throw NSError(
                domain: "SpeechRecognitionTest",
                code: 42,
                userInfo: [NSLocalizedDescriptionKey: "boom"]
            )
        }
        let sessionB = StubModernRecognitionSession()
        let callA = RecordedPluginCall(id: "start-a", methodName: "start")
        let callB = RecordedPluginCall(id: "start-b", methodName: "start")

        let startTaskA = plugin.startModernSessionForTesting(sessionA, call: callA.call, partialResults: false)
        await startTaskA?.value

        XCTAssertEqual(callA.rejectCount, 1)
        XCTAssertEqual(callA.resolveCount, 0)
        XCTAssertEqual(errorEvents.count, 1)
        XCTAssertEqual(errorEvents.lastCode, "MODERN_START_FAILED")

        let startTaskB = plugin.startModernSessionForTesting(sessionB, call: callB.call, partialResults: false)
        await startTaskB?.value
        sessionB.onResult?(["recovered"], true)
        XCTAssertEqual(callB.resolveCount, 1)
        XCTAssertEqual(callB.lastResolvedMatches, ["recovered"])
    }

    func testSpeechAnalyzerPendingLocaleRelease_expiredWaitersDrainWhileReleaseRemainsPending() async throws {
        guard #available(iOS 26.0, *) else {
            throw XCTSkip("SpeechAnalyzer needs iOS 26")
        }
        let pendingRelease = SpeechAnalyzerPendingLocaleRelease()
        let releaseGate = AsyncTestGate()
        let tracked = pendingRelease.track { await releaseGate.awaitRelease() }
        let probeCounter = DeinitCounter()

        let timedOutResults = await runBoundedWaits(
            count: 100,
            deadline: .milliseconds(10),
            pendingRelease: pendingRelease,
            probeCounter: probeCounter
        )
        XCTAssertEqual(timedOutResults.count, 100)
        XCTAssertTrue(timedOutResults.allSatisfy { !$0 })

        let cancelledResults = await runCancelledWaits(
            count: 20,
            pendingRelease: pendingRelease,
            probeCounter: probeCounter
        )
        XCTAssertEqual(cancelledResults.count, 20)
        XCTAssertTrue(cancelledResults.allSatisfy { !$0 })

        XCTAssertTrue(pendingRelease.hasPending)
        XCTAssertEqual(pendingRelease.activeWaiterCount, 0)
        XCTAssertEqual(probeCounter.liveCount, 0)

        releaseGate.release()
        await tracked.value

        XCTAssertFalse(pendingRelease.hasPending)
        XCTAssertEqual(pendingRelease.activeWaiterCount, 0)
        let afterRelease = await pendingRelease.waitForPending(deadline: .seconds(1))
        XCTAssertTrue(afterRelease)
    }

    func testSpeechAnalyzerPendingLocaleRelease_trackAndWaitDrainsWaiterOnTimeout() async throws {
        guard #available(iOS 26.0, *) else {
            throw XCTSkip("SpeechAnalyzer needs iOS 26")
        }
        let pendingRelease = SpeechAnalyzerPendingLocaleRelease()
        let releaseGate = AsyncTestGate()
        let probeCounter = DeinitCounter()

        let completed = await WaiterTaskLocal.$probe.withValue(TaskLifetimeProbe(counter: probeCounter)) {
            await pendingRelease.trackAndWait(deadline: .milliseconds(15)) {
                await releaseGate.awaitRelease()
            }
        }

        XCTAssertFalse(completed)
        XCTAssertTrue(pendingRelease.hasPending)
        XCTAssertEqual(pendingRelease.activeWaiterCount, 0)
        XCTAssertEqual(probeCounter.liveCount, 0)

        releaseGate.release()
        let afterRelease = await pendingRelease.waitForPending(deadline: .seconds(1))
        XCTAssertTrue(afterRelease)
        XCTAssertFalse(pendingRelease.hasPending)
    }
}

@available(iOS 26.0, *)
private func runBoundedWaits(
    count: Int,
    deadline: Duration,
    pendingRelease: SpeechAnalyzerPendingLocaleRelease,
    probeCounter: DeinitCounter
) async -> [Bool] {
    await withTaskGroup(of: Bool.self) { group in
        for _ in 0..<count {
            group.addTask {
                await WaiterTaskLocal.$probe.withValue(TaskLifetimeProbe(counter: probeCounter)) {
                    await pendingRelease.waitForPending(deadline: deadline)
                }
            }
        }
        var results: [Bool] = []
        results.reserveCapacity(count)
        for await value in group {
            results.append(value)
        }
        return results
    }
}

@available(iOS 26.0, *)
private func runCancelledWaits(
    count: Int,
    pendingRelease: SpeechAnalyzerPendingLocaleRelease,
    probeCounter: DeinitCounter
) async -> [Bool] {
    let tasks = (0..<count).map { _ in
        Task {
            await WaiterTaskLocal.$probe.withValue(TaskLifetimeProbe(counter: probeCounter)) {
                await pendingRelease.waitForPending(deadline: .seconds(30))
            }
        }
    }
    let deadline = ContinuousClock.now + .seconds(2)
    while pendingRelease.activeWaiterCount < count && ContinuousClock.now < deadline {
        await Task.yield()
    }
    for task in tasks {
        task.cancel()
    }
    var results: [Bool] = []
    results.reserveCapacity(count)
    for task in tasks {
        results.append(await task.value)
    }
    return results
}

private final class DeinitCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var live = 0

    var liveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return live
    }

    func increment() {
        lock.lock()
        live += 1
        lock.unlock()
    }

    func decrement() {
        lock.lock()
        live -= 1
        lock.unlock()
    }
}

private final class TaskLifetimeProbe: Sendable {
    private let counter: DeinitCounter

    init(counter: DeinitCounter) {
        self.counter = counter
        counter.increment()
    }

    deinit {
        counter.decrement()
    }
}

private enum WaiterTaskLocal {
    @TaskLocal static var probe: TaskLifetimeProbe?
}

private final class RecordedPluginCall: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = 0
    private var rejected = 0
    private var resolvedMatches: [String]?
    private let settledGate = AsyncTestGate()
    let call: CAPPluginCall

    var resolveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return resolved
    }

    var rejectCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return rejected
    }

    var lastResolvedMatches: [String]? {
        lock.lock()
        defer { lock.unlock() }
        return resolvedMatches
    }

    init(id: String, methodName: String) {
        let holder = WeakRecordedCallBox()
        self.call = CAPPluginCall(
            callbackId: id,
            methodName: methodName,
            options: [:],
            success: { result, _ in
                holder.target?.recordResolve(result?.data?["matches"] as? [String])
            },
            error: { _ in
                holder.target?.recordReject()
            }
        )
        holder.target = self
    }

    func awaitSettlement() async {
        await settledGate.awaitRelease()
    }

    private func recordResolve(_ matches: [String]?) {
        lock.lock()
        resolved += 1
        resolvedMatches = matches
        lock.unlock()
        settledGate.release()
    }

    private func recordReject() {
        lock.lock()
        rejected += 1
        lock.unlock()
        settledGate.release()
    }
}

private final class WeakRecordedCallBox: @unchecked Sendable {
    weak var target: RecordedPluginCall?
}

private final class RecordedEventListener: @unchecked Sendable {
    private let lock = NSLock()
    private var codes: [String] = []
    let call: CAPPluginCall

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return codes.count
    }

    var lastCode: String? {
        lock.lock()
        defer { lock.unlock() }
        return codes.last
    }

    init() {
        let holder = WeakEventListenerBox()
        self.call = CAPPluginCall(
            callbackId: "error-listener",
            methodName: "addListener",
            options: ["eventName": "error"],
            success: { result, _ in
                let code = result?.data?["code"] as? String ?? ""
                holder.target?.record(code)
            },
            error: { _ in }
        )
        holder.target = self
    }

    private func record(_ code: String) {
        lock.lock()
        codes.append(code)
        lock.unlock()
    }
}

private final class WeakEventListenerBox: @unchecked Sendable {
    weak var target: RecordedEventListener?
}

@MainActor
private final class StubModernRecognitionSession: ModernRecognitionSession {
    var onListeningStarted: (@MainActor () -> Void)?
    var onListeningStopped: (@MainActor () -> Void)?
    var onResult: (@MainActor ([String], Bool) -> Void)?
    var onError: (@MainActor (Error) -> Void)?
    var onAudioLevel: (@MainActor (Float) -> Void)?

    private let onStart: () async throws -> Void
    private(set) var stopCallCount = 0

    init(onStart: @escaping () async throws -> Void = {}) {
        self.onStart = onStart
    }

    func start() async throws {
        try await onStart()
    }

    func stop() async {
        stopCallCount += 1
    }
}

@available(iOS 26.0, *)
final class SpeechAnalyzerStartupAndLocaleTests: XCTestCase {
    func testLocaleOwnership_protectsSuccessorAndHostOwnedLocales() async throws {
        let locale = Locale(identifier: "en-US")
        let backend = StubLocaleBackend()
        let ownership = SpeechAnalyzerLocaleOwnership(backend: backend)

        let leaseA = try await ownership.acquire(locale: locale)
        let leaseB = try await ownership.acquire(locale: locale)
        XCTAssertNotNil(leaseA)
        XCTAssertNotNil(leaseB)
        let activeBoth = await ownership.activeLeaseCount(for: "en-US")
        XCTAssertEqual(activeBoth, 2)

        if let leaseA { await ownership.release(leaseA) }
        let releasesA = await backend.releaseCount
        let reservedA = await backend.reservedLocales()
        XCTAssertEqual(releasesA, 0)
        XCTAssertEqual(reservedA.count, 1)
        if let leaseB { await ownership.release(leaseB) }
        let releasesB = await backend.releaseCount
        let reservedB = await backend.reservedLocales()
        XCTAssertEqual(releasesB, 1)
        XCTAssertTrue(reservedB.isEmpty)
        let hostBackend = StubLocaleBackend(initialReserved: [locale])
        let hostLease = try await SpeechAnalyzerLocaleOwnership(backend: hostBackend).acquire(locale: locale)
        XCTAssertNil(hostLease)
        let hostReleases = await hostBackend.releaseCount
        XCTAssertEqual(hostReleases, 0)
    }

    @MainActor
    func testStartupLifecycle_fencesAbortedStartupAndCleansUpStaleThrow() async throws {
        let locale = Locale(identifier: "en-US")
        let pending = SpeechAnalyzerPendingLocaleRelease()
        let backend = StubLocaleBackend()
        let ownership = SpeechAnalyzerLocaleOwnership(backend: backend)
        let lifecycle = SpeechAnalyzerStartupLifecycle(pendingLocaleRelease: pending)
        let reservedGate = AsyncTestGate()
        let resumeGate = AsyncTestGate()
        var heldLease: SpeechAnalyzerLocaleOwnership.Lease?

        let session = StubModernRecognitionSession {
            try await lifecycle.runStartup {
                heldLease = try await ownership.acquire(locale: locale)
                reservedGate.release()
                await resumeGate.awaitRelease()
                throw SpeechAnalyzerRecognitionError.setupFailed("format failed")
            } cleanup: {
                guard let lease = heldLease else { return }
                heldLease = nil
                _ = await pending.trackAndWait(deadline: .seconds(1)) { await ownership.release(lease) }
            }
        }
        let startTask = Task { @MainActor in
            await ModernRecognitionStartRunner.run(
                session: session,
                isCurrent: { !lifecycle.isStopRequested },
                onStartSucceeded: { XCTFail("Aborted startup must not succeed") },
                onStartFailed: { _ in XCTFail("Stale error must be suppressed after cleanup") }
            )
        }
        await reservedGate.awaitRelease()
        lifecycle.markStopRequested()
        lifecycle.fencePendingStartupIfNeeded()
        XCTAssertTrue(pending.hasPending)

        let waitB = Task { await pending.waitForPending(deadline: .seconds(2)) }
        resumeGate.release()
        await startTask.value
        let waited = await waitB.value
        XCTAssertTrue(waited)
        XCTAssertFalse(pending.hasPending)
        let remaining = await backend.reservedLocales()
        XCTAssertTrue(remaining.isEmpty)
    }

    @MainActor
    func testStartupLifecycle_cleansUpCurrentThrownExitBeforePropagating() async throws {
        let locale = Locale(identifier: "en-US")
        let pending = SpeechAnalyzerPendingLocaleRelease()
        let backend = StubLocaleBackend()
        let ownership = SpeechAnalyzerLocaleOwnership(backend: backend)
        let lifecycle = SpeechAnalyzerStartupLifecycle(pendingLocaleRelease: pending)
        var heldLease: SpeechAnalyzerLocaleOwnership.Lease?
        do {
            try await lifecycle.runStartup {
                heldLease = try await ownership.acquire(locale: locale)
                throw SpeechAnalyzerRecognitionError.setupFailed("context failed")
            } cleanup: {
                if let lease = heldLease {
                    heldLease = nil
                    await ownership.release(lease)
                }
            }
            XCTFail("Expected startup error to propagate")
        } catch {
            let remaining = await backend.reservedLocales()
            XCTAssertTrue(remaining.isEmpty)
        }
    }

    func testPendingLocaleRelease_expiredResolvedWaiterDoesNotRearmWithoutTimer() async {
        let pending = SpeechAnalyzerPendingLocaleRelease()
        let firstGate = AsyncTestGate()
        let secondGate = AsyncTestGate()
        let firstTask = pending.track { await firstGate.awaitRelease() }
        pending.beforeRegisterWaiterForTesting = {
            firstGate.release()
            await firstTask.value
            try? await Task.sleep(for: .milliseconds(80))
            pending.track { await secondGate.awaitRelease() }
        }
        let started = ContinuousClock.now
        let result = await pending.waitForPending(deadline: .milliseconds(25))
        XCTAssertFalse(result)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        XCTAssertEqual(pending.activeWaiterCount, 0)
        XCTAssertTrue(pending.hasPending)

        pending.beforeRegisterWaiterForTesting = nil
        secondGate.release()
        let afterSecond = await pending.waitForPending(deadline: .seconds(1))
        XCTAssertTrue(afterSecond)
        XCTAssertFalse(pending.hasPending)
    }
}
