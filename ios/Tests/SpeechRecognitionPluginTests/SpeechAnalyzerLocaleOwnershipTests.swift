import Foundation
import XCTest
@testable import SpeechRecognitionPlugin

@available(iOS 26.0, macOS 26.0, *)
actor StubLocaleBackend: SpeechAnalyzerLocaleBackend {
    private var reserved: [Locale]
    private(set) var releaseCount = 0
    private var onFirstReserve: (@Sendable () async -> Void)?

    private let onRelease: (@Sendable () async -> Void)?

    init(
        initialReserved: [Locale] = [],
        onFirstReserve: (@Sendable () async -> Void)? = nil,
        onRelease: (@Sendable () async -> Void)? = nil
    ) {
        self.reserved = initialReserved
        self.onFirstReserve = onFirstReserve
        self.onRelease = onRelease
    }

    func reservedLocales() async -> [Locale] {
        reserved
    }

    nonisolated func normalizedIdentifier(for locale: Locale) -> String {
        locale.identifier(.bcp47)
    }

    func reserve(locale: Locale) async throws {
        let hook = onFirstReserve
        onFirstReserve = nil
        if !reserved.contains(locale) {
            reserved.append(locale)
        }
        await hook?()
    }

    func release(reservedLocale locale: Locale) async {
        await onRelease?()
        releaseCount += 1
        let target = normalizedIdentifier(for: locale)
        reserved.removeAll { normalizedIdentifier(for: $0) == target }
    }
}

@MainActor
private final class SuspendedAnalyzer {
    let starting = AsyncTestGate()
    let resume = AsyncTestGate()
    private(set) var cancellations = 0

    func start() async {
        starting.release()
        await resume.awaitRelease() // Native start may ignore cancellation.
    }

    func cancelAndFinishNow() {
        cancellations += 1
    }
}

@available(iOS 26.0, *)
final class SpeechAnalyzerHostLocaleStartupTests: XCTestCase {
    @MainActor
    func testStopDuringHungAnalyzerStartWithHostLocaleCleansUpBeforeReplacement() async throws {
        let locale = Locale(identifier: "en-US")
        let backend = StubLocaleBackend(initialReserved: [locale])
        let ownership = SpeechAnalyzerLocaleOwnership(backend: backend)
        let pending = SpeechAnalyzerPendingLocaleRelease()
        let lifecycle = SpeechAnalyzerStartupLifecycle(pendingLocaleRelease: pending)
        let analyzer = SuspendedAnalyzer()
        var installedAnalyzer: SuspendedAnalyzer?

        func cleanup() {
            installedAnalyzer?.cancelAndFinishNow()
            installedAnalyzer = nil
        }

        let startup = Task { @MainActor in
            try await lifecycle.runStartup {
                let lease = try await lifecycle.acquireLocale(locale, using: ownership)
                XCTAssertNil(lease)
                installedAnalyzer = analyzer
                await analyzer.start()
                try lifecycle.checkNotStopped()
            } cleanup: { cleanup() }
        }
        await analyzer.starting.awaitRelease()
        let start = ContinuousClock.now
        await lifecycle.stopStartup(deadline: .milliseconds(20)) { cleanup() }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        XCTAssertNil(installedAnalyzer)
        XCTAssertEqual(analyzer.cancellations, 1)
        let ready = await pending.waitForPending(deadline: .zero)
        XCTAssertTrue(ready)
        let replacement = try await ownership.acquire(locale: locale)
        XCTAssertNil(replacement)
        analyzer.resume.release()
        do {
            try await startup.value
            XCTFail("Stopped analyzer must not resume listening")
        } catch is CancellationError {}
        XCTAssertEqual(analyzer.cancellations, 1)
        let releases = await backend.releaseCount
        XCTAssertEqual(releases, 0)
    }

    @MainActor
    func testHostLocaleStartupReturningBeforeDeadlineCancelsOnlyOnce() async throws {
        let locale = Locale(identifier: "en-US")
        let backend = StubLocaleBackend(initialReserved: [locale])
        let ownership = SpeechAnalyzerLocaleOwnership(backend: backend)
        let pending = SpeechAnalyzerPendingLocaleRelease()
        let lifecycle = SpeechAnalyzerStartupLifecycle(pendingLocaleRelease: pending)
        let analyzer = SuspendedAnalyzer()
        let startup = Task { @MainActor in
            try await lifecycle.runStartup {
                _ = try await lifecycle.acquireLocale(locale, using: ownership)
                await analyzer.start()
                try lifecycle.checkNotStopped()
            } cleanup: {
                analyzer.cancelAndFinishNow()
            }
        }
        await analyzer.starting.awaitRelease()
        lifecycle.markStopRequested()
        XCTAssertTrue(pending.hasPending)
        analyzer.resume.release()
        await lifecycle.stopStartup(deadline: .seconds(1)) {
            XCTFail("Startup already handled cancellation")
        }
        do {
            try await startup.value
            XCTFail("Stopped analyzer must not resume listening")
        } catch is CancellationError {}
        XCTAssertFalse(pending.hasPending)
        XCTAssertEqual(analyzer.cancellations, 1)
        let releases = await backend.releaseCount
        XCTAssertEqual(releases, 0)
    }
}

@available(iOS 26.0, *)
final class SpeechAnalyzerStartupEdgeCaseTests: XCTestCase {
    @MainActor
    func testStopDuringDownloadAllowsImmediateReplacementAndPreventsLateReservation() async throws {
        let pending = SpeechAnalyzerPendingLocaleRelease()
        let lifecycle = SpeechAnalyzerStartupLifecycle(pendingLocaleRelease: pending)
        let ownership = SpeechAnalyzerLocaleOwnership(backend: StubLocaleBackend())
        let locale = Locale(identifier: "en-US")
        let downloading = AsyncTestGate()
        let installed = AsyncTestGate()
        var cleanedUp = false

        let startup = Task { @MainActor in
            try await lifecycle.runStartup {
                downloading.release()
                await installed.awaitRelease() // downloadAndInstall() ignores cancellation.
                _ = try await lifecycle.acquireLocale(locale, using: ownership)
            } cleanup: {
                cleanedUp = true
            }
        }
        await downloading.awaitRelease()
        lifecycle.markStopRequested()
        XCTAssertFalse(pending.hasPending)
        let ready = await pending.waitForPending(deadline: .zero)
        XCTAssertTrue(ready)
        let replacement = try await ownership.acquire(locale: locale)
        installed.release()
        do {
            try await startup.value
            XCTFail("Stopped download must not acquire a lease")
        } catch is CancellationError {}
        XCTAssertTrue(cleanedUp)
        let active = await ownership.activeLeaseCount(for: "en-US")
        XCTAssertEqual(active, 1)
        if let replacement { await ownership.release(replacement) }
    }

    @MainActor
    func testHungReservationDetachesAtDeadlineAndLateCleanupPreservesReplacement() async throws {
        let pending = SpeechAnalyzerPendingLocaleRelease()
        let lifecycle = SpeechAnalyzerStartupLifecycle(pendingLocaleRelease: pending)
        let locale = Locale(identifier: "en-US")
        let reserving = AsyncTestGate()
        let resume = AsyncTestGate()
        let backend = StubLocaleBackend(onFirstReserve: {
            reserving.release()
            await resume.awaitRelease()
        })
        let ownership = SpeechAnalyzerLocaleOwnership(backend: backend)
        var lease: SpeechAnalyzerLocaleOwnership.Lease?
        let startup = Task { @MainActor in
            try await lifecycle.runStartup {
                lease = try await lifecycle.acquireLocale(locale, using: ownership)
                try lifecycle.checkNotStopped()
            } cleanup: {
                if let lease { await ownership.release(lease) }
            }
        }
        await reserving.awaitRelease()
        lifecycle.markStopRequested()
        XCTAssertTrue(pending.hasPending)
        var timedOut = false
        await lifecycle.stopStartup(deadline: .milliseconds(20)) { timedOut = true }
        XCTAssertTrue(timedOut)
        lifecycle.markStopRequested() // Repeated stops cannot re-arm an abandoned startup.
        let ready = await pending.waitForPending(deadline: .zero)
        XCTAssertTrue(ready)
        let replacement = try await ownership.acquire(locale: locale)
        XCTAssertNotNil(replacement)
        resume.release()
        do {
            try await startup.value
            XCTFail("Stopped reservation must abort after returning")
        } catch is CancellationError {}
        let releases = await backend.releaseCount
        let active = await ownership.activeLeaseCount(for: "en-US")
        XCTAssertEqual(releases, 0)
        XCTAssertEqual(active, 1)
        XCTAssertFalse(pending.hasPending)
        if let replacement { await ownership.release(replacement) }
        let finalReleases = await backend.releaseCount
        XCTAssertEqual(finalReleases, 1)
    }

    func testLateReserveDoesNotResurrectAnAlreadyReleasedLease() async throws {
        let reserving = AsyncTestGate()
        let resume = AsyncTestGate()
        let backend = StubLocaleBackend(onFirstReserve: {
            reserving.release()
            await resume.awaitRelease()
        })
        let ownership = SpeechAnalyzerLocaleOwnership(backend: backend)
        let locale = Locale(identifier: "en-US")
        let first = Task { try await ownership.acquire(locale: locale) }
        await reserving.awaitRelease()
        let replacement = try await ownership.acquire(locale: locale)
        XCTAssertNotNil(replacement)
        if let replacement { await ownership.release(replacement) }
        resume.release()
        do {
            _ = try await first.value
            XCTFail("The delayed native return must not create a lease for a released locale")
        } catch is SpeechAnalyzerLocaleOwnership.CleanupInProgress {}
        let active = await ownership.activeLeaseCount(for: "en-US")
        XCTAssertEqual(active, 0)
    }

    func testLateNativeReleaseCannotBeMistakenForHostReservation() async throws {
        let releasing = AsyncTestGate()
        let resume = AsyncTestGate()
        let backend = StubLocaleBackend(onRelease: {
            releasing.release()
            await resume.awaitRelease()
        })
        let ownership = SpeechAnalyzerLocaleOwnership(backend: backend)
        let locale = Locale(identifier: "en-US")
        let first = try await ownership.acquire(locale: locale)
        let lease = try XCTUnwrap(first)
        let cleanup = Task { await ownership.release(lease) }
        await releasing.awaitRelease()
        do {
            _ = try await ownership.acquire(locale: locale)
            XCTFail("A pending native release must not look like a host-owned reservation")
        } catch is SpeechAnalyzerLocaleOwnership.CleanupInProgress {}
        resume.release()
        await cleanup.value
        let replacement = try await ownership.acquire(locale: locale)
        XCTAssertNotNil(replacement)
        if let replacement { await ownership.release(replacement) }
    }

    @MainActor
    func testAbandoningStartupDoesNotRetireTrackedRelease() async throws {
        let pending = SpeechAnalyzerPendingLocaleRelease()
        let lifecycle = SpeechAnalyzerStartupLifecycle(pendingLocaleRelease: pending)
        let ownership = SpeechAnalyzerLocaleOwnership(backend: StubLocaleBackend())
        let reserved = AsyncTestGate()
        let resume = AsyncTestGate()
        let locale = Locale(identifier: "en-US")
        var held: SpeechAnalyzerLocaleOwnership.Lease?
        let startup = Task { @MainActor in
            try await lifecycle.runStartup {
                held = try await lifecycle.acquireLocale(locale, using: ownership)
                reserved.release()
                await resume.awaitRelease()
                try lifecycle.checkNotStopped()
            } cleanup: {
                if let held { await ownership.release(held) }
            }
        }
        await reserved.awaitRelease()
        lifecycle.markStopRequested()
        let realRelease = pending.beginPending()
        var timedOut = false
        await lifecycle.stopStartup(deadline: .milliseconds(20)) { timedOut = true }
        XCTAssertTrue(timedOut)
        XCTAssertTrue(pending.hasPending)
        pending.finishPending(realRelease)
        XCTAssertFalse(pending.hasPending)
        let replacement = try await ownership.acquire(locale: locale)
        resume.release()
        do {
            try await startup.value
            XCTFail("Abandoned startup must not succeed")
        } catch is CancellationError {}
        let active = await ownership.activeLeaseCount(for: "en-US")
        XCTAssertEqual(active, 1)
        if let replacement { await ownership.release(replacement) }
    }

    @MainActor
    func testStartupStopSignal_cancelsInFlightPendingWaitWithoutSelfDeadlock() async {
        let pending = SpeechAnalyzerPendingLocaleRelease()
        let lifecycle = SpeechAnalyzerStartupLifecycle(pendingLocaleRelease: pending)
        let blockerToken = pending.beginPending()

        let waitTask = Task { @MainActor in
            try? await lifecycle.runStartup {
                _ = try await lifecycle.stopSignal.runCancellable {
                    await pending.waitForPending(deadline: .seconds(5))
                }
            } cleanup: {}
        }

        let waitDeadline = ContinuousClock.now + .seconds(2)
        while pending.activeWaiterCount == 0 && ContinuousClock.now < waitDeadline {
            await Task.yield()
        }
        XCTAssertEqual(pending.activeWaiterCount, 1)

        let started = ContinuousClock.now
        lifecycle.markStopRequested()
        await waitTask.value
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))

        pending.finishPending(blockerToken)
        XCTAssertFalse(pending.hasPending)
        XCTAssertEqual(pending.activeWaiterCount, 0)
    }

    func testPendingLocaleRelease_expiredResolvedWaiterReturnsTrueWhenStillSatisfied() async {
        let pending = SpeechAnalyzerPendingLocaleRelease()
        let token = pending.beginPending()

        pending.beforeRegisterWaiterForTesting = {
            pending.finishPending(token)
            try? await Task.sleep(for: .milliseconds(80))
        }

        let result = await pending.waitForPending(deadline: .milliseconds(25))
        pending.beforeRegisterWaiterForTesting = nil
        XCTAssertTrue(result)
        XCTAssertEqual(pending.activeWaiterCount, 0)
        XCTAssertFalse(pending.hasPending)
    }
}
