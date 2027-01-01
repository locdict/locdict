import Foundation
import Synchronization

/// Thrown when an operation did not finish within its time limit.
struct DeadlineExceeded: Error, Equatable {}

/// Waits for a number of seconds. Injected so tests do not depend on real time.
public typealias Sleeper = @Sendable (TimeInterval) async throws -> Void

/// The real clock.
public let realSleep: Sleeper = { seconds in
    try await Task.sleep(for: .seconds(seconds))
}

/// Runs `operation` and returns its result, unless it takes longer than `seconds`.
///
/// On timeout the operation is cancelled and `DeadlineExceeded` is thrown right away. The caller
/// does not wait for the operation to react: an engine that hangs must not hang the dictation.
func withDeadline<T: Sendable>(
    seconds: TimeInterval,
    sleep: @escaping Sleeper,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = Race<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            let work = Task {
                do {
                    race.finish(.success(try await operation()))
                } catch {
                    race.finish(.failure(error))
                }
            }
            let timer = Task {
                do {
                    try await sleep(seconds)
                    race.finish(.failure(DeadlineExceeded()))
                } catch {
                    // The timer was cancelled because the race is over.
                }
            }
            race.begin(continuation, tasks: [AnyCancellableTask(work), AnyCancellableTask(timer)])
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

/// A task that can be cancelled without knowing its result type.
private struct AnyCancellableTask: Sendable {
    let cancel: @Sendable () -> Void

    init<Success: Sendable, Failure: Error>(_ task: Task<Success, Failure>) {
        cancel = { task.cancel() }
    }
}

/// Delivers the first result to the waiting caller and cancels everything else.
private final class Race<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, any Error>?
        var tasks: [AnyCancellableTask] = []
        var early: Result<T, any Error>?
        var finished = false
    }

    private let state = Mutex(State())

    func begin(_ continuation: CheckedContinuation<T, any Error>, tasks: [AnyCancellableTask]) {
        let early: Result<T, any Error>? = state.withLock { state in
            if let early = state.early {
                state.finished = true
                return early
            }
            if state.finished { return nil }
            state.continuation = continuation
            state.tasks = tasks
            return nil
        }
        if let early {
            tasks.forEach { $0.cancel() }
            continuation.resume(with: early)
        }
    }

    func finish(_ result: Result<T, any Error>) {
        let (continuation, tasks): (CheckedContinuation<T, any Error>?, [AnyCancellableTask]) = state.withLock { state in
            guard !state.finished else { return (nil, []) }
            guard let continuation = state.continuation else {
                // A result before `begin`: keep it until the caller is waiting.
                if state.early == nil { state.early = result }
                return (nil, [])
            }
            state.finished = true
            state.continuation = nil
            let tasks = state.tasks
            state.tasks = []
            return (continuation, tasks)
        }
        tasks.forEach { $0.cancel() }
        continuation?.resume(with: result)
    }
}
