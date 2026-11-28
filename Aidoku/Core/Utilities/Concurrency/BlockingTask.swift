//
//  BlockingTask.swift
//  Aidoku
//
//  Created by Skitty on 5/8/25.
//

import Foundation

final class BlockingTask<T>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var completed = false
    private var result: T?

    init(block: @escaping @Sendable () async -> T) {
        Task.detached(priority: .userInitiated) {
            let value = await block()
            self.lock.withLock {
                self.result = value
                self.completed = true
            }
            self.semaphore.signal()
        }
    }

    func get() -> T {
        let state = lock.withLock { (completed: completed, value: result) }
        if state.completed {
            return state.value!
        }

        semaphore.wait()
        // Fork: Re-signal so concurrent waiters never hang once the result is available
        semaphore.signal()

        return lock.withLock { result! }
    }
}

final class BlockingThrowingTask<T>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var outcome: Result<T, Error>?
    private var task: Task<Void, Never>?

    // Fork: Propagate cancellation token and timeout while polling caller Task cancellation in get()
    init(
        defaultTimeout: TimeInterval = 20,
        block: @escaping @Sendable () async throws -> T
    ) {
        let createdTask = Task(priority: .userInitiated) {
            let result: Result<T, Error>
            do {
                let value = try await SourceCancellationScope.withCancellation(defaultTimeout: defaultTimeout) {
                    try await block()
                }
                result = .success(value)
            } catch {
                result = .failure(error)
            }
            self.lock.withLock {
                self.outcome = result
                self.task = nil
            }
            self.semaphore.signal()
        }
        lock.withLock {
            if outcome == nil {
                task = createdTask
            }
        }
    }

    func get() throws -> T {
        if let outcome = lock.withLock({ outcome }) {
            return try outcome.get()
        }
        if Task.isCancelled {
            lock.withLock({ task })?.cancel()
            throw CancellationError()
        }

        while semaphore.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
            if let outcome = lock.withLock({ outcome }) {
                semaphore.signal()
                return try outcome.get()
            }
            if Task.isCancelled {
                lock.withLock({ task })?.cancel()
                throw CancellationError()
            }
        }
        semaphore.signal()

        return try lock.withLock { outcome! }.get()
    }
}
