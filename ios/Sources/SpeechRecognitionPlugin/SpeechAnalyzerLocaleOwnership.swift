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

        let existingReservations = await backend.reservedLocales()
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
        pluginOwnedLocales.insert(target)
        return makeLease(for: target)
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

        let allReservedLocales = await backend.reservedLocales()
        guard activeLeases[target]?.isEmpty ?? true else {
            return
        }

        pluginOwnedLocales.remove(target)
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
    private(set) var isStarting = false
    private(set) var isStopRequested = false
    private var pendingReleaseToken: SpeechAnalyzerPendingLocaleRelease.PendingToken?

    init(pendingLocaleRelease: SpeechAnalyzerPendingLocaleRelease = .shared) {
        self.pendingLocaleRelease = pendingLocaleRelease
    }

    func markStopRequested() {
        isStopRequested = true
        stopSignal.markStopped()
    }

    func checkNotStopped() throws {
        if isStopRequested {
            throw CancellationError()
        }
    }

    func fencePendingStartupIfNeeded() {
        guard isStarting, pendingReleaseToken == nil else {
            return
        }
        pendingReleaseToken = pendingLocaleRelease.beginPending()
    }

    func finishPendingReleaseToken() {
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
        isStarting = true
        defer {
            isStarting = false
            finishPendingReleaseToken()
        }

        do {
            try checkNotStopped()
            try await body()
        } catch {
            await cleanup()
            finishPendingReleaseToken()
            throw error
        }
    }
}
