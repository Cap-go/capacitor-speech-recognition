import Foundation

/// Tracks in-flight `releaseLocales()` work across sessions. Locale reservations are app-wide, so a
/// replacement session must wait (bounded) for any pending release before inspecting or reusing
/// `AssetInventory.reservedLocales`. Entries stay tracked until their own task finishes so a timed-out
/// wait never disarms the fence for later starts, and timed-out or cancelled waiters unregister
/// immediately instead of staying suspended on the underlying release task.
@available(iOS 26.0, macOS 26.0, *)
final class SpeechAnalyzerPendingLocaleRelease: @unchecked Sendable {
    static let shared = SpeechAnalyzerPendingLocaleRelease()
    static let defaultWaitDeadline: Duration = .seconds(1)

    struct PendingToken: Sendable {
        fileprivate let id: UInt64
    }

    private struct WaiterEntry {
        let targetID: UInt64?
        var state: WaiterState
        var expired = false
    }

    private enum WaiterState {
        case armed
        case waiting(CheckedContinuation<Bool, Never>)
        case resolved(Bool)
    }

    private let lock = NSLock()
    private var nextID: UInt64 = 0
    private var pendingIDs = Set<UInt64>()
    private var nextWaiterID: UInt64 = 0
    private var waiters: [UInt64: WaiterEntry] = [:]
    private var beforeRegisterWaiterHook: (@Sendable () async -> Void)?

    internal var beforeRegisterWaiterForTesting: (@Sendable () async -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return beforeRegisterWaiterHook
        }
        set {
            lock.lock()
            beforeRegisterWaiterHook = newValue
            lock.unlock()
        }
    }

    var hasPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !pendingIDs.isEmpty
    }

    var activeWaiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiters.count
    }

    /// Registers a pending release synchronously before `stop()` settles.
    /// Call `finishPending(_:)` once cleanup finishes (or no cleanup is needed).
    func beginPending() -> PendingToken {
        lock.lock()
        let id = nextID
        nextID &+= 1
        pendingIDs.insert(id)
        lock.unlock()
        return PendingToken(id: id)
    }

    /// Completes a token previously created with `beginPending()`. Idempotent.
    func finishPending(_ token: PendingToken) {
        complete(token.id)
    }

    @discardableResult
    func track(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        startTracked(operation).task
    }

    func trackAndWait(deadline: Duration, _ operation: @escaping @Sendable () async -> Void) async -> Bool {
        let tracked = startTracked(operation)
        return await wait(for: tracked.id, deadline: deadline)
    }

    func waitForPending(deadline: Duration) async -> Bool {
        await wait(for: nil, deadline: deadline)
    }

    func wait(for token: PendingToken, deadline: Duration) async -> Bool {
        await wait(for: token.id, deadline: deadline)
    }

    private func startTracked(_ operation: @escaping @Sendable () async -> Void) -> (id: UInt64, task: Task<Void, Never>) {
        lock.lock()
        let id = nextID
        nextID &+= 1
        pendingIDs.insert(id)
        lock.unlock()

        let trackedTask = Task.detached { [weak self] in
            defer { self?.complete(id) }
            await operation()
        }
        return (id: id, task: trackedTask)
    }

    private enum BeginWaitResult {
        case satisfied
        case cancelled
        case waiter(UInt64)
    }

    private func beginWait(for targetID: UInt64?) -> BeginWaitResult {
        lock.lock()
        defer { lock.unlock() }
        if isSatisfiedLocked(targetID: targetID) {
            return .satisfied
        }
        if Task.isCancelled {
            return .cancelled
        }
        let waiterID = nextWaiterID
        nextWaiterID &+= 1
        waiters[waiterID] = WaiterEntry(targetID: targetID, state: .armed)
        return .waiter(waiterID)
    }

    private func wait(for targetID: UInt64?, deadline: Duration) async -> Bool {
        let waiterID: UInt64
        switch beginWait(for: targetID) {
        case .satisfied:
            return true
        case .cancelled:
            return false
        case .waiter(let id):
            waiterID = id
        }

        let timeoutTask = Task.detached { [weak self] in
            do {
                try await Task.sleep(for: deadline)
            } catch {
                return
            }
            self?.cancelWaiter(waiterID)
        }

        if let hook = beforeRegisterWaiterForTesting {
            await hook()
        }

        let completed = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                self.registerWaiter(waiterID, continuation: continuation)
            }
        } onCancel: {
            timeoutTask.cancel()
            self.cancelWaiter(waiterID)
        }
        timeoutTask.cancel()
        return completed
    }

    private func isSatisfiedLocked(targetID: UInt64?) -> Bool {
        if let targetID {
            return !pendingIDs.contains(targetID)
        }
        return pendingIDs.isEmpty
    }

    private func registerWaiter(_ waiterID: UInt64, continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        let immediateResult = transitionWaiterToWaitingLocked(waiterID, continuation: continuation)
        lock.unlock()

        if let immediateResult {
            continuation.resume(returning: immediateResult)
        }
    }

    private func transitionWaiterToWaitingLocked(
        _ waiterID: UInt64,
        continuation: CheckedContinuation<Bool, Never>
    ) -> Bool? {
        guard let entry = waiters[waiterID] else {
            return false
        }

        switch entry.state {
        case .resolved(false), .waiting:
            waiters.removeValue(forKey: waiterID)
            return false
        case .armed, .resolved(true):
            if isSatisfiedLocked(targetID: entry.targetID) {
                waiters.removeValue(forKey: waiterID)
                return true
            }
            if entry.expired || Task.isCancelled {
                waiters.removeValue(forKey: waiterID)
                return false
            }
            waiters[waiterID] = WaiterEntry(targetID: entry.targetID, state: .waiting(continuation))
            return nil
        }
    }

    private func cancelWaiter(_ waiterID: UInt64) {
        lock.lock()
        let continuationToResume: CheckedContinuation<Bool, Never>?
        switch waiters[waiterID]?.state {
        case .armed:
            waiters[waiterID]?.expired = true
            waiters[waiterID]?.state = .resolved(false)
            continuationToResume = nil
        case .waiting(let stored):
            waiters.removeValue(forKey: waiterID)
            continuationToResume = stored
        case .resolved(true):
            waiters[waiterID]?.expired = true
            continuationToResume = nil
        case .resolved(false), .none:
            continuationToResume = nil
        }
        lock.unlock()

        continuationToResume?.resume(returning: false)
    }

    private func complete(_ id: UInt64) {
        lock.lock()
        guard pendingIDs.remove(id) != nil else {
            lock.unlock()
            return
        }
        var continuationsToResume: [CheckedContinuation<Bool, Never>] = []
        let satisfiedWaiters = waiters.filter { isSatisfiedLocked(targetID: $0.value.targetID) }
        for (waiterID, entry) in satisfiedWaiters {
            switch entry.state {
            case .armed:
                waiters[waiterID]?.state = .resolved(true)
            case .waiting(let continuation):
                waiters.removeValue(forKey: waiterID)
                continuationsToResume.append(continuation)
            case .resolved:
                break
            }
        }
        lock.unlock()

        for continuation in continuationsToResume {
            continuation.resume(returning: true)
        }
    }
}
