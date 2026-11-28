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

        return lock.withLock { result! }
    }
}

final class BlockingThrowingTask<T>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var outcome: Result<T, Error>?

    init(block: @escaping @Sendable () async throws -> T) {
        Task.detached(priority: .userInitiated) {
            let result: Result<T, Error>
            do {
                result = .success(try await block())
            } catch {
                result = .failure(error)
            }
            self.lock.withLock {
                self.outcome = result
            }
            self.semaphore.signal()
        }
    }

    func get() throws -> T {
        if let outcome = lock.withLock({ outcome }) {
            return try outcome.get()
        }

        semaphore.wait()

        return try lock.withLock { outcome! }.get()
    }
}
