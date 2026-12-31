import Foundation

/// Abstraction over Apple's `AssetInventory` locale reservation APIs so per-locale ownership
/// and concurrent startup/teardown races can be tested deterministically.
@available(iOS 26.0, macOS 26.0, *)
protocol SpeechAnalyzerLocaleBackend: Sendable {
    func reservedLocales() async -> [Locale]
    func reserve(locale: Locale) async throws
    func release(reservedLocale locale: Locale) async
    func normalizedIdentifier(for locale: Locale) -> String
}

/// Coordinates app-wide SpeechAnalyzer locale reservations across sessions using per-locale leases.
///
/// `AssetInventory` reservations are app-wide, so an aborted startup must never release a locale
/// while another active session holds a lease on that locale, nor release a reservation created
/// outside the plugin. When the last plugin lease for a plugin-owned locale is released, the
/// underlying `AssetInventory.release(reservedLocale:)` is called.
@available(iOS 26.0, macOS 26.0, *)
actor SpeechAnalyzerLocaleOwnership {
    struct Lease: Hashable, Sendable {
        let normalizedLocale: String
        fileprivate let token: UInt64
    }

    private let backend: any SpeechAnalyzerLocaleBackend
    private var nextToken: UInt64 = 0
    private var activeLeases: [String: Set<UInt64>] = [:]
    private var pluginOwnedLocales = Set<String>()
    private var inFlightReserves: [String: Int] = [:]
    private var releasing = Set<String>()
    private var releaseGeneration: [String: UInt64] = [:]

    struct CleanupInProgress: LocalizedError {
        var errorDescription: String? { "Previous speech recognition locale cleanup is still in progress." }
    }

    init(backend: any SpeechAnalyzerLocaleBackend) {
        self.backend = backend
    }

    func activeLeaseCount(for normalizedLocale: String) -> Int {
        activeLeases[normalizedLocale]?.count ?? 0
    }

    func acquire(locale: Locale) async throws -> Lease? {
        let target = backend.normalizedIdentifier(for: locale)
        if pluginOwnedLocales.contains(target) {
            return makeLease(for: target)
        }

        // An abandoned reserve can resume and start releasing after the successor's
        // global wait. Never reuse a snapshot taken across that native release.
        guard !releasing.contains(target) else { throw CleanupInProgress() }
        let generation = releaseGeneration[target]
        let existingReservations = await backend.reservedLocales()
        guard generation == releaseGeneration[target] else { throw CleanupInProgress() }
        if pluginOwnedLocales.contains(target) {
            return makeLease(for: target)
        }

        let alreadyReserved = existingReservations.contains {
            backend.normalizedIdentifier(for: $0) == target
        }
        if alreadyReserved {
            if (inFlightReserves[target] ?? 0) > 0 {
                pluginOwnedLocales.insert(target)
                return makeLease(for: target)
            }
            // Reserved outside the plugin (e.g. by the host app): reuse without taking ownership.
            return nil
        }

        inFlightReserves[target, default: 0] += 1
        defer { decrementInFlightReserve(for: target) }

        try await backend.reserve(locale: locale)
        if generation != releaseGeneration[target] {
            // A concurrent lease may have been fully released while reserve was suspended.
            // Only adopt our late result if the reservation still exists.
            try await verifyLateReservation(for: target)
        }
        pluginOwnedLocales.insert(target)
        return makeLease(for: target)
    }

    private func verifyLateReservation(for target: String) async throws {
        guard !releasing.contains(target) else { throw CleanupInProgress() }
        let generation = releaseGeneration[target]
        let reservations = await backend.reservedLocales()
        guard generation == releaseGeneration[target],
              reservations.contains(where: { backend.normalizedIdentifier(for: $0) == target }) else {
            throw CleanupInProgress()
        }
    }

    func release(_ lease: Lease) async {
        let target = lease.normalizedLocale
        guard var tokens = activeLeases[target], tokens.remove(lease.token) != nil else {
            return
        }

        if !tokens.isEmpty {
            activeLeases[target] = tokens
            return
        }

        activeLeases.removeValue(forKey: target)
        guard pluginOwnedLocales.contains(target) else {
            return
        }

        let generation = releaseGeneration[target]
        let allReservedLocales = await backend.reservedLocales()
        guard generation == releaseGeneration[target],
              activeLeases[target] == nil, pluginOwnedLocales.remove(target) != nil else {
            return
        }

        releasing.insert(target)
        releaseGeneration[target, default: 0] &+= 1
        defer { releasing.remove(target) }
        for locale in allReservedLocales where backend.normalizedIdentifier(for: locale) == target {
            await backend.release(reservedLocale: locale)
        }
    }

    private func decrementInFlightReserve(for target: String) {
        guard let count = inFlightReserves[target] else {
            return
        }
        if count <= 1 {
            inFlightReserves.removeValue(forKey: target)
        } else {
            inFlightReserves[target] = count - 1
        }
    }

    private func makeLease(for normalizedLocale: String) -> Lease {
        let token = nextToken
        nextToken &+= 1
        activeLeases[normalizedLocale, default: []].insert(token)
        return Lease(normalizedLocale: normalizedLocale, token: token)
    }
}

/// Thread-safe stop signal shared between a session's MainActor lifecycle and async startup steps.
/// Marking stopped cancels any active cancellable step so an aborted startup does not self-deadlock
/// waiting on its own pending-release fence token.
@available(iOS 26.0, macOS 26.0, *)
final class SpeechAnalyzerStartupStopSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var cancelCurrentStep: (@Sendable () -> Void)?

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func throwIfStopped() throws {
        if isStopped {
            throw CancellationError()
        }
    }

    func markStopped() {
        lock.lock()
        stopped = true
        let cancel = cancelCurrentStep
        cancelCurrentStep = nil
        lock.unlock()
        cancel?()
    }

    func runCancellable<T: Sendable>(
        _ operation: @escaping @Sendable () async -> T
    ) async throws -> T {
        let task = Task { await operation() }
        let alreadyStopped = lock.withLock { () -> Bool in
            if stopped {
                return true
            }
            cancelCurrentStep = { task.cancel() }
            return false
        }
        if alreadyStopped {
            task.cancel()
            throw CancellationError()
        }

        defer {
            lock.withLock {
                cancelCurrentStep = nil
            }
        }

        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        try throwIfStopped()
        return result
    }
}

/// Tracks in-flight SpeechAnalyzer startup so `stop()` can synchronously arm a pending-release
/// fence before returning, and every thrown startup exit runs cleanup and finishes that token.
@available(iOS 26.0, macOS 26.0, *)
@MainActor
final class SpeechAnalyzerStartupLifecycle {
    let stopSignal = SpeechAnalyzerStartupStopSignal()
    private let pendingLocaleRelease: SpeechAnalyzerPendingLocaleRelease
    private var needsStartupCleanup = false
    private(set) var isStopRequested = false
    private var pendingReleaseToken: SpeechAnalyzerPendingLocaleRelease.PendingToken?

    init(pendingLocaleRelease: SpeechAnalyzerPendingLocaleRelease = .shared) {
        self.pendingLocaleRelease = pendingLocaleRelease
    }

    /// Enter the reservation phase on the same actor as stop, after installation and the
    /// previous release wait. A stop before this point prevents acquisition altogether.
    func acquireLocale(
        _ locale: Locale,
        using ownership: SpeechAnalyzerLocaleOwnership
    ) async throws -> SpeechAnalyzerLocaleOwnership.Lease? {
        try checkNotStopped()
        // Even a host-owned reservation (no lease) can lead to a suspended setContext or
        // start with an installed analyzer. Keep the cleanup deadline through startup.
        needsStartupCleanup = true
        return try await ownership.acquire(locale: locale)
    }

    func markStopRequested() {
        guard !isStopRequested else { return }
        isStopRequested = true
        stopSignal.markStopped()
        if needsStartupCleanup {
            pendingReleaseToken = pendingLocaleRelease.beginPending()
        }
    }

    /// Stop must not depend on a native startup await ever returning. Only retire our
    /// provisional token here. Actual releases remain tracked until they finish.
    func stopStartup(deadline: Duration, onTimeout: () async -> Void) async {
        markStopRequested()
        guard let token = pendingReleaseToken else { return }
        let completed = await pendingLocaleRelease.wait(for: token, deadline: deadline)
        finishPendingReleaseToken()
        if !completed {
            await onTimeout()
        }
    }

    func checkNotStopped() throws {
        if isStopRequested {
            throw CancellationError()
        }
    }

    private func finishPendingReleaseToken() {
        guard let token = pendingReleaseToken else {
            return
        }
        pendingReleaseToken = nil
        pendingLocaleRelease.finishPending(token)
    }

    func runStartup(
        _ body: () async throws -> Void,
        cleanup: () async -> Void
    ) async throws {
        defer {
            needsStartupCleanup = false
            finishPendingReleaseToken()
        }

        do {
            try checkNotStopped()
            try await body()
        } catch {
            await cleanup()
            throw error
        }
    }
}
