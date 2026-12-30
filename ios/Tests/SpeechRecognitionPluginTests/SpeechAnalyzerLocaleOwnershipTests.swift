import Foundation
import XCTest
@testable import SpeechRecognitionPlugin

@available(iOS 26.0, macOS 26.0, *)
actor StubLocaleBackend: SpeechAnalyzerLocaleBackend {
    private var reserved: [Locale]
    private(set) var releaseCount = 0

    init(initialReserved: [Locale] = []) {
        self.reserved = initialReserved
    }

    func reservedLocales() async -> [Locale] {
        reserved
    }

    nonisolated func normalizedIdentifier(for locale: Locale) -> String {
        locale.identifier(.bcp47)
    }

    func reserve(locale: Locale) async throws {
        reserved.append(locale)
    }

    func release(reservedLocale locale: Locale) async {
        releaseCount += 1
        let target = normalizedIdentifier(for: locale)
        reserved.removeAll { normalizedIdentifier(for: $0) == target }
    }
}

@available(iOS 26.0, *)
final class SpeechAnalyzerStartupEdgeCaseTests: XCTestCase {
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
        lifecycle.fencePendingStartupIfNeeded()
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
