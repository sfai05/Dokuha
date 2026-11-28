//
//  SourceExecutionCoordinator.swift
//  Aidoku
//
//  Created by Dokuha on 11/28/26.
//

import AidokuRunner
import Foundation

/// Thread-safe cancellation token propagated across unstructured Tasks spawned inside source runners.
final class SourceRequestCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [UUID: @Sendable () -> Void] = [:]

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    /// Registers a cancellation handler and returns its identifier, or invokes it immediately and returns `nil` if already cancelled.
    @discardableResult
    func register(handler: @escaping @Sendable () -> Void) -> UUID? {
        let id = UUID()
        let invokeImmediately: Bool = lock.withLock {
            if cancelled {
                return true
            }
            handlers[id] = handler
            return false
        }
        if invokeImmediately {
            handler()
            return nil
        }
        return id
    }

    func unregister(_ id: UUID) {
        lock.withLock {
            _ = handlers.removeValue(forKey: id)
        }
    }

    func cancel() {
        let callbacks: [@Sendable () -> Void] = lock.withLock {
            guard !cancelled else { return [] }
            cancelled = true
            let values = Array(handlers.values)
            handlers.removeAll()
            return values
        }
        for callback in callbacks {
            callback()
        }
    }
}

/// Propagates cooperative task cancellation and default request timeouts across `AidokuRunner` and `WasmNet` blocking boundaries.
enum SourceCancellationScope {
    @TaskLocal static var current: SourceRequestCancellationToken?
    @TaskLocal static var defaultRequestTimeout: TimeInterval?

    nonisolated(nonsending) static func withCancellation<T>(
        defaultTimeout: TimeInterval? = nil,
        operation: () async throws -> T
    ) async throws -> T {
        let token = SourceRequestCancellationToken()
        return try await $current.withValue(token) {
            if let defaultTimeout {
                return try await $defaultRequestTimeout.withValue(defaultTimeout) {
                    try await withTaskCancellationHandler {
                        try Task.checkCancellation()
                        return try await operation()
                    } onCancel: {
                        token.cancel()
                    }
                }
            }
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await operation()
            } onCancel: {
                token.cancel()
            }
        }
    }
}

/// Global concurrency gate that keeps concurrent blocking Wasm source calls below Swift Concurrency's cooperative thread pool width.
actor SourceConcurrencyLimiter {
    enum PriorityKind: Sendable {
        case foreground
        case bulkSearch
    }

    struct Limits: Sendable, Equatable {
        let maxTotalConcurrent: Int
        let maxBulkSearchConcurrent: Int

        static func recommended(processorCount: Int = ProcessInfo.processInfo.activeProcessorCount) -> Self {
            let total = max(1, min(4, processorCount - 3))
            let bulk = max(1, min(3, processorCount - 4))
            let clampedTotal = max(total, bulk)
            return .init(
                maxTotalConcurrent: clampedTotal,
                maxBulkSearchConcurrent: min(bulk, clampedTotal)
            )
        }
    }

    private struct Waiter {
        let id: UUID
        let kind: PriorityKind
        let continuation: CheckedContinuation<Void, Error>
    }

    let limits: Limits

    private var activeTotal = 0
    private var activeBulkSearch = 0
    private var waiters: [Waiter] = []

    init(limits: Limits = .recommended()) {
        self.limits = limits
    }

    nonisolated var bulkSearchLimit: Int {
        limits.maxBulkSearchConcurrent
    }

    func activeCounts() -> (total: Int, bulkSearch: Int) {
        (total: activeTotal, bulkSearch: activeBulkSearch)
    }

    nonisolated(nonsending) func withPermit<T>(
        kind: PriorityKind,
        operation: () async throws -> T
    ) async throws -> T {
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await acquire(id: waiterId, kind: kind)
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterId)
            }
        }

        do {
            try Task.checkCancellation()
            let value = try await operation()
            await release(kind: kind)
            return value
        } catch {
            await release(kind: kind)
            throw error
        }
    }

    private func acquire(id: UUID, kind: PriorityKind) async throws {
        try Task.checkCancellation()
        if canGrant(kind) {
            grant(kind)
            return
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            if canGrant(kind) {
                grant(kind)
                continuation.resume()
                return
            }
            waiters.append(Waiter(id: id, kind: kind, continuation: continuation))
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release(kind: PriorityKind) {
        activeTotal = max(0, activeTotal - 1)
        if kind == .bulkSearch {
            activeBulkSearch = max(0, activeBulkSearch - 1)
        }
        drainWaiters()
    }

    private func canGrant(_ kind: PriorityKind) -> Bool {
        guard activeTotal < limits.maxTotalConcurrent else { return false }
        if kind == .bulkSearch {
            return activeBulkSearch < limits.maxBulkSearchConcurrent
        }
        return true
    }

    private func grant(_ kind: PriorityKind) {
        activeTotal += 1
        if kind == .bulkSearch {
            activeBulkSearch += 1
        }
    }

    private func drainWaiters() {
        while let index = waiters.firstIndex(where: { $0.kind == .foreground && canGrant($0.kind) }) {
            let waiter = waiters.remove(at: index)
            grant(waiter.kind)
            waiter.continuation.resume()
        }
        while let index = waiters.firstIndex(where: { canGrant($0.kind) }) {
            let waiter = waiters.remove(at: index)
            grant(waiter.kind)
            waiter.continuation.resume()
        }
    }
}

/// Coordinates global source execution limits and cooperative cancellation across searches and detail views.
final class SourceExecutionCoordinator: Sendable {
    static let shared = SourceExecutionCoordinator()

    @TaskLocal private static var isHoldingPermit = false

    let limiter: SourceConcurrencyLimiter

    init(limiter: SourceConcurrencyLimiter = SourceConcurrencyLimiter()) {
        self.limiter = limiter
    }

    var bulkSearchLimit: Int {
        limiter.bulkSearchLimit
    }

    nonisolated(nonsending) func runBulkSearch<T>(
        defaultTimeout: TimeInterval? = 20,
        operation: () async throws -> T
    ) async throws -> T {
        if Self.isHoldingPermit {
            return try await SourceCancellationScope.withCancellation(
                defaultTimeout: defaultTimeout,
                operation: operation
            )
        }
        return try await Self.$isHoldingPermit.withValue(true) {
            try await limiter.withPermit(kind: .bulkSearch) {
                try await SourceCancellationScope.withCancellation(
                    defaultTimeout: defaultTimeout,
                    operation: operation
                )
            }
        }
    }

    nonisolated(nonsending) func runForeground<T>(
        operation: () async throws -> T
    ) async throws -> T {
        if Self.isHoldingPermit {
            return try await SourceCancellationScope.withCancellation(
                defaultTimeout: nil,
                operation: operation
            )
        }
        return try await Self.$isHoldingPermit.withValue(true) {
            try await limiter.withPermit(kind: .foreground) {
                try await SourceCancellationScope.withCancellation(
                    defaultTimeout: nil,
                    operation: operation
                )
            }
        }
    }

    static func performNetworkRequest(
        sourceId: String,
        originalRequest: URLRequest
    ) async throws -> (Data, URLResponse) {
        let cancellationToken = SourceCancellationScope.current
        try Task.checkCancellation()
        if cancellationToken?.isCancelled == true {
            throw CancellationError()
        }

        var request = if let url = originalRequest.url {
            await AidokuRunner.Source.modify(url: url, request: originalRequest)
        } else {
            originalRequest
        }
        if let defaultTimeout = SourceCancellationScope.defaultRequestTimeout, request.timeoutInterval == 60 {
            request.timeoutInterval = defaultTimeout
        }

        try Task.checkCancellation()
        if cancellationToken?.isCancelled == true {
            throw CancellationError()
        }

        let dataTask = Task { [request] in
            try await URLSession.shared.data(for: request)
        }
        let cancelHandlerId = cancellationToken?.register {
            dataTask.cancel()
        }
        defer {
            if let cancelHandlerId {
                cancellationToken?.unregister(cancelHandlerId)
            }
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await withTaskCancellationHandler {
                try await dataTask.value
            } onCancel: {
                dataTask.cancel()
            }
        } catch {
            let isCancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            if !isCancelled {
                LogManager.logger.error("Error performing network request for \(sourceId): \(error)")
            }
            throw error
        }

        if
            let httpResponse = response as? HTTPURLResponse,
            CloudflareHandler.shared.shouldHandle(response: httpResponse, data: data)
        {
            try Task.checkCancellation()
            if cancellationToken?.isCancelled == true {
                throw CancellationError()
            }
            do {
                return try await performCloudflareChallenge(
                    request: request,
                    cancellationToken: cancellationToken
                )
            } catch let error as CloudflareHandler.HandleError {
                LogManager.logger.error("Failed to handle CloudFlare: \(error)")
                return (data, response)
            }
        }

        return (data, response)
    }

    private static func performCloudflareChallenge(
        request: URLRequest,
        cancellationToken: SourceRequestCancellationToken?
    ) async throws -> (Data, URLResponse) {
        let box = OneShotContinuationBox<(Data, URLResponse)>()
        var cancelHandlerId: UUID?
        if let cancellationToken {
            cancelHandlerId = cancellationToken.register {
                box.resolve(with: .failure(CancellationError()))
            }
            if cancelHandlerId == nil {
                throw CancellationError()
            }
        }
        defer {
            if let cancelHandlerId {
                cancellationToken?.unregister(cancelHandlerId)
            }
        }

        let challengeTask = Task {
            do {
                let result = try await CloudflareHandler.shared.handle(request: request)
                box.resolve(with: .success(result))
            } catch {
                box.resolve(with: .failure(error))
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
                box.install(continuation)
            }
        } onCancel: {
            challengeTask.cancel()
            box.resolve(with: .failure(CancellationError()))
        }
    }
}

private final class OneShotContinuationBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pendingResult: Result<T, Error>?
    private var consumed = false

    func install(_ continuation: CheckedContinuation<T, Error>) {
        let immediateResult: Result<T, Error>? = lock.withLock {
            if let pendingResult {
                consumed = true
                self.pendingResult = nil
                return pendingResult
            }
            self.continuation = continuation
            return nil
        }
        if let immediateResult {
            continuation.resume(with: immediateResult)
        }
    }

    func resolve(with result: Result<T, Error>) {
        let target: CheckedContinuation<T, Error>? = lock.withLock {
            guard !consumed, pendingResult == nil else { return nil }
            if let continuation {
                consumed = true
                self.continuation = nil
                return continuation
            }
            pendingResult = result
            return nil
        }
        target?.resume(with: result)
    }
}
