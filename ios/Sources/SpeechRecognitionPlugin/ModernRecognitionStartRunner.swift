import Foundation

@MainActor
protocol ModernRecognitionSession: AnyObject {
    var onListeningStarted: (@MainActor () -> Void)? { get set }
    var onListeningStopped: (@MainActor () -> Void)? { get set }
    var onResult: (@MainActor ([String], Bool) -> Void)? { get set }
    var onError: (@MainActor (Error) -> Void)? { get set }
    var onAudioLevel: (@MainActor (Float) -> Void)? { get set }

    func start() async throws
    func stop() async
}

/// Runs a modern session start and guards both completion paths against staleness.
@MainActor
enum ModernRecognitionStartRunner {
    static func run(
        session: any ModernRecognitionSession,
        isCurrent: @escaping @MainActor () -> Bool,
        onStartSucceeded: @escaping @MainActor () -> Void,
        onStartFailed: @escaping @MainActor (Error) -> Void
    ) async {
        guard isCurrent() else {
            return
        }

        do {
            try await session.start()
            guard isCurrent() else {
                await session.stop()
                return
            }
            onStartSucceeded()
        } catch {
            guard isCurrent() else {
                return
            }
            onStartFailed(error)
        }
    }
}
