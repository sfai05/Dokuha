//
//  SourceConcurrencyTests.swift
//  AidokuTests
//
//  Created by Dokuha on 11/28/26.
//

@testable import Aidoku
import AidokuRunner
import Foundation
import Nuke
import Testing
import UIKit

@Suite(.serialized)
struct SourceConcurrencyTests {
    @Test("Recommended concurrency limits reserve cooperative threads and foreground headroom across core counts")
    func recommendedLimitsReserveCooperativeThreads() {
        #expect(SourceConcurrencyLimiter.Limits.recommended(processorCount: 2) == .init(maxTotalConcurrent: 2, maxBulkSearchConcurrent: 1))
        #expect(SourceConcurrencyLimiter.Limits.recommended(processorCount: 4) == .init(maxTotalConcurrent: 2, maxBulkSearchConcurrent: 1))
        #expect(SourceConcurrencyLimiter.Limits.recommended(processorCount: 6) == .init(maxTotalConcurrent: 3, maxBulkSearchConcurrent: 2))
        #expect(SourceConcurrencyLimiter.Limits.recommended(processorCount: 8) == .init(maxTotalConcurrent: 4, maxBulkSearchConcurrent: 3))
        #expect(SourceConcurrencyLimiter.Limits.recommended(processorCount: 12) == .init(maxTotalConcurrent: 4, maxBulkSearchConcurrent: 3))

        for coreCount in [1, 2, 4, 6, 8, 12] {
            let limits = SourceConcurrencyLimiter.Limits.recommended(processorCount: coreCount)
            #expect(limits.maxTotalConcurrent >= 2)
            #expect(limits.maxTotalConcurrent > limits.maxBulkSearchConcurrent)
        }
    }

    @Test("Overlapping cancelled searches stay within global concurrency limits without deadlocking")
    @MainActor
    func overlappingCancelledSearchesNeverExceedGlobalLimitOrDeadlock() async throws {
        let limiter = SourceConcurrencyLimiter(limits: .init(maxTotalConcurrent: 3, maxBulkSearchConcurrent: 2))
        let coordinator = SourceExecutionCoordinator(limiter: limiter)
        let tracker = ConcurrencyMetricsTracker()
        let firstBatchStarted = DispatchSemaphore(value: 0)
        let releaseFirstBatch = DispatchSemaphore(value: 0)

        let sources = (0..<4).map { idx in
            let runner = BlockingMockSearchRunner(
                sourceKey: "s\(idx)",
                tracker: tracker,
                shouldBlock: { query in query == "first" },
                onBlockedStart: { firstBatchStarted.signal() },
                releaseSemaphore: releaseFirstBatch
            )
            return AidokuRunner.Source(
                key: "s\(idx)",
                name: "Source \(idx)",
                version: 1,
                contentRating: .safe,
                runner: runner
            )
        }

        let viewModel = SearchContentView.ViewModel(executionCoordinator: coordinator)
        viewModel.sources = sources

        // Start Search #1 which saturates both bulk-search permits with blocking Wasm-style waits.
        viewModel.search(query: "first", delay: false)
        let startedTwo = await waitForSemaphoreAsync(firstBatchStarted, count: 2, timeoutSeconds: 3)
        #expect(startedTwo)

        // Rapidly replace with Search #2 and Search #3 while Search #1 is still blocked inside the runner.
        viewModel.search(query: "second", delay: false)
        viewModel.search(query: "third", delay: false)

        // Meanwhile run a foreground request (e.g. tapping into MangaView) using reserved headroom.
        let foregroundValue = try await withTimeout(seconds: 3) {
            try await coordinator.runForeground {
                await tracker.recordForegroundRun {
                    "details-loaded"
                }
            }
        }
        #expect(foregroundValue == "details-loaded")

        // Unblock Search #1 so remaining permits drain for Search #3.
        for _ in 0..<4 {
            releaseFirstBatch.signal()
        }

        try await waitUntil(timeoutSeconds: 3) {
            !viewModel.isLoading && !viewModel.results.isEmpty
        }

        #expect(tracker.peakBulkConcurrent <= 2)
        #expect(tracker.peakTotalConcurrent <= 3)
        #expect(!viewModel.results.isEmpty)

        let returnedKeys = Set(
            viewModel.results.flatMap { $0.result.entries.map(\.key) }
        )
        #expect(!returnedKeys.isEmpty)
        #expect(returnedKeys.allSatisfy { $0.hasPrefix("third-") })
    }

    @Test("Cancellation token propagates across actor boundary into unstructured Task")
    func cancellationTokenPropagatesThroughActorAndUnstructuredTask() async throws {
        let bridge = UnstructuredActorBridge()
        let started = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)
        let wasCancelled = LockedFlag()

        let outerTask = Task {
            try await SourceCancellationScope.withCancellation(defaultTimeout: 20) {
                try await bridge.runBlocking {
                    let token = SourceCancellationScope.current
                    let handlerId = token?.register {
                        wasCancelled.set(true)
                        released.signal()
                    }
                    started.signal()
                    // Emulate AidokuRunner.BlockingTask waiting on a semaphore inside an unstructured Task.
                    await Task.detached {
                        waitBlocking(released, timeoutSeconds: 5)
                    }.value
                    if let handlerId {
                        token?.unregister(handlerId)
                    }
                    if token?.isCancelled == true {
                        throw CancellationError()
                    }
                }
            }
        }

        let didStart = await waitForSemaphoreAsync(started, timeoutSeconds: 3)
        #expect(didStart)

        outerTask.cancel()

        let finishResult: Result<Void, Error> = try await withTimeout(seconds: 2) {
            do {
                try await outerTask.value
                return .success(())
            } catch {
                return .failure(error)
            }
        }

        switch finishResult {
            case .failure(is CancellationError):
                break
            case .failure(let error):
                Issue.record("Expected CancellationError, got \(error)")
            case .success:
                Issue.record("Expected outerTask to throw CancellationError")
        }

        #expect(wasCancelled.value == true)
    }

    @Test("Foreground permits preempt queued bulk searches and use dedicated headroom")
    func foregroundPriorityPreemptsQueuedBulkSearchesAndUsesDedicatedHeadroom() async throws {
        let limiter = SourceConcurrencyLimiter(limits: .init(maxTotalConcurrent: 3, maxBulkSearchConcurrent: 2))
        let coordinator = SourceExecutionCoordinator(limiter: limiter)

        let bulk1Started = AsyncSignal()
        let bulk2Started = AsyncSignal()
        let bulk3Started = AsyncSignal()
        let releaseBulk = AsyncGate()

        let bulk1 = Task {
            try await coordinator.runBulkSearch {
                await bulk1Started.signal()
                await releaseBulk.wait()
            }
        }
        let bulk2 = Task {
            try await coordinator.runBulkSearch {
                await bulk2Started.signal()
                await releaseBulk.wait()
            }
        }
        await bulk1Started.wait()
        await bulk2Started.wait()

        // Bulk search #3 must queue behind the bulk limit (2/2) even though total limit is 3.
        let bulk3 = Task {
            try await coordinator.runBulkSearch {
                await bulk3Started.signal()
            }
        }

        // A foreground call uses the reserved 3rd slot immediately without waiting for bulk #1/#2.
        let fastForeground = try await withTimeout(seconds: 2) {
            try await coordinator.runForeground { "immediate-ok" }
        }
        #expect(fastForeground == "immediate-ok")
        #expect(await bulk3Started.isSignaled == false)

        // Now saturate the 3rd total slot with a held foreground call and test wakeup priority.
        let heldFgStarted = AsyncSignal()
        let releaseHeldFg = AsyncGate()
        let heldFg = Task {
            try await coordinator.runForeground {
                await heldFgStarted.signal()
                await releaseHeldFg.wait()
            }
        }
        await heldFgStarted.wait()

        // Queue another bulk waiter and a foreground waiter while 3/3 slots are busy (2 bulk + 1 foreground).
        let wakeupOrder = WakeupOrderRecorder()
        let queuedBulkStarted = AsyncSignal()
        let queuedFgStarted = AsyncSignal()

        let queuedBulk = Task {
            try await coordinator.runBulkSearch {
                await wakeupOrder.record("bulk")
                await queuedBulkStarted.signal()
            }
        }
        // Let queuedBulk enter the waiter queue before queuedForeground so FIFO alone would wake bulk first.
        try await Task.sleep(nanoseconds: 30_000_000)

        let queuedForeground = Task {
            try await coordinator.runForeground {
                await wakeupOrder.record("foreground")
                await queuedFgStarted.signal()
            }
        }
        try await Task.sleep(nanoseconds: 30_000_000)

        // Release the held foreground call while the 2 bulk permits remain occupied -> foreground waiter must wake first.
        await releaseHeldFg.open()
        try await withTimeout(seconds: 2) {
            await queuedFgStarted.wait()
            try await heldFg.value
            try await queuedForeground.value
        }

        let orderBeforeBulkRelease = await wakeupOrder.snapshot()
        #expect(orderBeforeBulkRelease == ["foreground"])
        #expect(await queuedBulkStarted.isSignaled == false)

        // Release remaining bulk tasks and clean up.
        await releaseBulk.open()
        try await withTimeout(seconds: 2) {
            try await bulk1.value
            try await bulk2.value
            try await bulk3.value
            try await queuedBulk.value
        }

        let finalCounts = await limiter.activeCounts()
        #expect(finalCounts == (total: 0, bulkSearch: 0))
    }

    @Test("Cancelling a queued waiter throws CancellationError without leaking a permit")
    func cancellingQueuedWaiterDoesNotLeakPermit() async throws {
        let limiter = SourceConcurrencyLimiter(limits: .init(maxTotalConcurrent: 1, maxBulkSearchConcurrent: 1))
        let coordinator = SourceExecutionCoordinator(limiter: limiter)

        let firstStarted = AsyncSignal()
        let releaseFirst = AsyncGate()

        let firstTask = Task {
            try await coordinator.runForeground {
                await firstStarted.signal()
                await releaseFirst.wait()
            }
        }
        await firstStarted.wait()

        let waiterTask = Task {
            try await coordinator.runBulkSearch {
                Issue.record("Cancelled waiter should never execute operation")
            }
        }
        // Allow waiterTask to enqueue on limiter.
        try await Task.sleep(nanoseconds: 40_000_000)
        waiterTask.cancel()

        do {
            _ = try await withTimeout(seconds: 2) {
                try await waiterTask.value
            }
            Issue.record("Expected cancelled waiter to throw")
        } catch is CancellationError {
            // expected
        }

        await releaseFirst.open()
        try await firstTask.value

        let countsAfter = await limiter.activeCounts()
        #expect(countsAfter == (total: 0, bulkSearch: 0))

        let nextValue = try await withTimeout(seconds: 2) {
            try await coordinator.runBulkSearch { 99 }
        }
        #expect(nextValue == 99)
    }

    @Test("Reentrant coordinator calls reuse the caller permit without deadlocking")
    func reentrantCallDoesNotDeadlock() async throws {
        let limiter = SourceConcurrencyLimiter(limits: .init(maxTotalConcurrent: 1, maxBulkSearchConcurrent: 1))
        let coordinator = SourceExecutionCoordinator(limiter: limiter)

        let result = try await withTimeout(seconds: 2) {
            try await coordinator.runBulkSearch {
                try await coordinator.runForeground { 123 }
            }
        }
        #expect(result == 123)

        let counts = await limiter.activeCounts()
        #expect(counts == (total: 0, bulkSearch: 0))
    }

    @Test("SearchContentView.ViewModel handles delayed vs immediate same-query races cleanly")
    @MainActor
    func searchViewModelSameQueryAndDelayedRaceHandling() async throws {
        let coordinator = SourceExecutionCoordinator(
            limiter: SourceConcurrencyLimiter(limits: .init(maxTotalConcurrent: 2, maxBulkSearchConcurrent: 2))
        )
        let callCounter = QueryCallCounter()

        let source = AidokuRunner.Source(
            key: "fast",
            name: "Fast",
            version: 1,
            contentRating: .safe,
            runner: FastCountingRunner(sourceKey: "fast", counter: callCounter)
        )

        let viewModel = SearchContentView.ViewModel(executionCoordinator: coordinator)
        viewModel.sources = [source]

        // Case (a): immediate search followed immediately by delayed duplicate (SwiftUI .onChange) does not cancel or sleep 3s.
        viewModel.search(query: "Alpha", delay: false)
        viewModel.search(query: "Alpha", delay: true)

        try await waitUntil(timeoutSeconds: 1.5) {
            !viewModel.isLoading && viewModel.results.count == 1
        }
        #expect(callCounter.count(for: "Alpha") == 1)

        // Case (b): delayed search followed by immediate commit upgrades immediately without sleeping 3s.
        viewModel.search(query: "Beta", delay: true)
        viewModel.search(query: "Beta", delay: false)

        try await waitUntil(timeoutSeconds: 1.5) {
            !viewModel.isLoading
                && viewModel.results.first?.result.entries.first?.key == "Beta-0"
        }
        #expect(callCounter.count(for: "Beta") == 1)

        // Case (c): re-searching an already completed query leaves isLoading false without re-fetching.
        viewModel.search(query: "Beta", delay: false)
        #expect(viewModel.isLoading == false)
        #expect(callCounter.count(for: "Beta") == 1)
    }

    @Test("Blocked CoverInterceptorProcessor on sourceInterceptor does not starve ImagePipeline.shared covers")
    @MainActor
    func coverInterceptorPipelineIsolation() async throws {
        SourceInterceptorTestURLProtocol.reset()
        SourceInterceptorTestURLProtocol.setResponse(data: makeTestPNGData(width: 12, height: 16))

        let dataLoader = DataLoader(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [SourceInterceptorTestURLProtocol.self]
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            return config
        }())

        let sharedPipeline = ImagePipeline {
            $0.dataLoader = dataLoader
            $0.dataCache = nil
            $0.imageCache = ImageCache()
        }
        let interceptorPipeline = ImagePipeline.configureSourceInterceptor(
            sharing: sharedPipeline.configuration,
            delegate: nil
        )

        let previousShared = ImagePipeline.shared
        let previousInterceptor = ImagePipeline.sourceInterceptor
        ImagePipeline.shared = sharedPipeline
        ImagePipeline.sourceInterceptor = interceptorPipeline
        defer {
            ImagePipeline.shared = previousShared
            ImagePipeline.sourceInterceptor = previousInterceptor
        }

        let startedCover = DispatchSemaphore(value: 0)
        let releaseCover = DispatchSemaphore(value: 0)

        let interceptorSource = AidokuRunner.Source(
            key: "cover-interceptor",
            name: "Cover Interceptor",
            version: 1,
            contentRating: .safe,
            runner: InterceptingCoverRunner(
                startedSemaphore: startedCover,
                releaseSemaphore: releaseCover
            )
        )
        defer {
            releaseCover.signal()
        }

        let normalSource = AidokuRunner.Source(
            key: "normal",
            name: "Normal",
            version: 1,
            contentRating: .safe,
            runner: TestableSourceRunner()
        )

        #expect(ImagePipeline.coverPipeline(for: normalSource) === sharedPipeline)
        #expect(ImagePipeline.coverPipeline(for: interceptorSource) === interceptorPipeline)

        let pageInterceptorRequest = ImageRequest(
            url: URL(string: "https://source-concurrency-test/page.png")!,
            processors: [PageInterceptorProcessor(source: normalSource, pageContext: nil)]
        )
        #expect(ImagePipeline.readerPipeline(for: pageInterceptorRequest) === interceptorPipeline)

        // Start a blocked intercepted cover load on sourceInterceptor.
        let interceptedUrl = try #require(URL(string: "https://source-concurrency-test/intercepted.png"))
        let interceptedRequest = ImageRequest(
            urlRequest: URLRequest(url: interceptedUrl),
            processors: [CoverInterceptorProcessor(source: interceptorSource)],
            userInfo: [.processesKey: true]
        )
        let interceptedTask = interceptorPipeline.imageTask(with: interceptedRequest)

        let didStart = await waitForSemaphoreAsync(startedCover, timeoutSeconds: 3)
        #expect(didStart)

        // Normal DownsampleProcessor covers on sharedPipeline must still finish promptly.
        let normalCovers = try await withTimeout(seconds: 3) {
            try await withThrowingTaskGroup(of: UIImage.self) { group in
                for idx in 0..<4 {
                    let coverUrl = try #require(URL(string: "https://source-concurrency-test/normal-\(idx).png"))
                    let request = ImageRequest(
                        urlRequest: URLRequest(url: coverUrl),
                        processors: [await DownsampleProcessor(width: 8)]
                    )
                    group.addTask {
                        try await sharedPipeline.image(for: request)
                    }
                }
                var images: [UIImage] = []
                for try await image in group {
                    images.append(image)
                }
                return images
            }
        }
        #expect(normalCovers.count == 4)

        releaseCover.signal()
        let finishedIntercepted = try await withTimeout(seconds: 3) {
            try await interceptedTask.image
        }
        #expect(finishedIntercepted.size.width > 0)
    }

    @Test("BlockingThrowingTask honours Task cancellation and supports concurrent get callers")
    func blockingThrowingTaskRespectsTaskCancellationAndConcurrentGet() async throws {
        let tokenCancelled = LockedFlag()
        let started = DispatchSemaphore(value: 0)
        let unblockWork = DispatchSemaphore(value: 0)
        defer {
            unblockWork.signal()
        }

        let cancelledTask = Task {
            let bridge = BlockingThrowingTask<Int>(defaultTimeout: 20) {
                let token = SourceCancellationScope.current
                let handlerId = token?.register {
                    tokenCancelled.set(true)
                    unblockWork.signal()
                }
                started.signal()
                await Task.detached {
                    waitBlocking(unblockWork, timeoutSeconds: 5)
                }.value
                if let handlerId {
                    token?.unregister(handlerId)
                }
                if token?.isCancelled == true {
                    throw CancellationError()
                }
                return 42
            }
            return try bridge.get()
        }

        let didStart = await waitForSemaphoreAsync(started, timeoutSeconds: 3)
        #expect(didStart)

        cancelledTask.cancel()

        do {
            _ = try await withTimeout(seconds: 2) {
                try await cancelledTask.value
            }
            Issue.record("Expected cancelled BlockingThrowingTask to throw CancellationError")
        } catch is CancellationError {
            // expected
        }
        #expect(tokenCancelled.value == true)

        let releaseValue = DispatchSemaphore(value: 0)
        let sharedBridge = BlockingThrowingTask<String>(defaultTimeout: 5) {
            await Task.detached {
                waitBlocking(releaseValue, timeoutSeconds: 5)
            }.value
            return "shared-result"
        }

        let firstWaiter = Task.detached {
            try sharedBridge.get()
        }
        let secondWaiter = Task.detached {
            try sharedBridge.get()
        }

        try await Task.sleep(nanoseconds: 50_000_000)
        releaseValue.signal()

        let pair = try await withTimeout(seconds: 2) {
            (try await firstWaiter.value, try await secondWaiter.value)
        }
        #expect(pair.0 == "shared-result")
        #expect(pair.1 == "shared-result")
    }

    @Test("Updating search filters during debounce clears results from previous query")
    @MainActor
    func updateFiltersDuringDebounceDoesNotMixStaleQueryResults() async throws {
        let coordinator = SourceExecutionCoordinator(
            limiter: SourceConcurrencyLimiter(limits: .init(maxTotalConcurrent: 2, maxBulkSearchConcurrent: 2))
        )
        let counter = QueryCallCounter()

        let sourceA = AidokuRunner.Source(
            key: "src-a",
            name: "Source A",
            version: 1,
            contentRating: .safe,
            runner: FastCountingRunner(sourceKey: "src-a", counter: counter)
        )
        let sourceB = AidokuRunner.Source(
            key: "src-b",
            name: "Source B",
            version: 1,
            contentRating: .safe,
            runner: FastCountingRunner(sourceKey: "src-b", counter: counter)
        )

        let viewModel = SearchContentView.ViewModel(executionCoordinator: coordinator)
        viewModel.sources = [sourceA, sourceB]

        viewModel.search(query: "Alpha", delay: false)
        try await waitUntil(timeoutSeconds: 2) {
            !viewModel.isLoading && viewModel.results.count == 2
        }

        // Start a delayed search for "Beta", then trigger filter update before the 3s debounce completes.
        viewModel.search(query: "Beta", delay: true)
        viewModel.updateFilters([.multiselect(id: "sources", included: ["src-a"], excluded: [])])

        try await waitUntil(timeoutSeconds: 2) {
            !viewModel.isLoading && viewModel.results.count == 1
        }

        #expect(viewModel.results.count == 1)
        #expect(viewModel.results.first?.source.key == "src-a")
        #expect(viewModel.results.first?.result.entries.first?.key == "Beta-0")
    }

    @Test("Cancelled MangaView.ViewModel fetchDetails leaves initialDataLoaded false so reappear can reload")
    @MainActor
    func mangaViewModelResetsFetchedDetailsOnCancellationAndAllowsReload() async throws {
        let started = AsyncSignal()
        let release = AsyncGate()
        let runner = CancellableMangaDetailRunner(started: started, release: release)
        let source = AidokuRunner.Source(
            key: "detail-cancel-test",
            name: "Detail Cancel Test",
            version: 1,
            contentRating: .safe,
            runner: runner
        )
        let initialManga = AidokuRunner.Manga(
            sourceKey: source.key,
            key: "cancelled-manga-\(UUID().uuidString)",
            title: "Initial Title"
        )
        let viewModel = MangaView.ViewModel(source: source, manga: initialManga)

        let cancelledFetch = Task { @MainActor in
            await viewModel.fetchDetails()
        }
        await started.wait()
        cancelledFetch.cancel()
        await release.open()
        await cancelledFetch.value

        #expect(viewModel.initialDataLoaded == false)

        await viewModel.fetchDetails()
        #expect(viewModel.initialDataLoaded == true)
        #expect(viewModel.manga.title == "Loaded Title")
        #expect(viewModel.chapters.count == 1)
    }
}

// MARK: - Test Helpers

private extension SourceConcurrencyTests {
    func makeTestPNGData(width: Int, height: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for idx in 0..<(width * height) {
            let offset = idx * 4
            bytes[offset] = 60
            bytes[offset + 1] = 140
            bytes[offset + 2] = 210
            bytes[offset + 3] = 255
        }
        let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return UIImage(cgImage: context.makeImage()!).pngData()!
    }

    func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw SourceTestTimeoutError()
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    @MainActor
    func waitUntil(timeoutSeconds: TimeInterval, condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline {
                throw SourceTestTimeoutError()
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func waitForSemaphoreAsync(
        _ semaphore: DispatchSemaphore,
        count: Int = 1,
        timeoutSeconds: TimeInterval
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = DispatchTime.now() + timeoutSeconds
                let timedOut = (0..<count).contains { _ in
                    semaphore.wait(timeout: deadline) != .success
                }
                continuation.resume(returning: !timedOut)
            }
        }
    }
}

private struct SourceTestTimeoutError: Error {}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var value: Bool {
        lock.withLock { flag }
    }

    func set(_ newValue: Bool) {
        lock.withLock {
            flag = newValue
        }
    }
}

private func waitBlocking(_ semaphore: DispatchSemaphore, timeoutSeconds: TimeInterval) {
    _ = semaphore.wait(timeout: .now() + timeoutSeconds)
}

private actor UnstructuredActorBridge {
    func runBlocking(
        _ work: @escaping @Sendable () async throws -> Void
    ) async throws {
        // Mirror AidokuRunner.BlockingTask launching an unstructured Task inside an actor.
        try await Task {
            try await work()
        }.value
    }
}

private actor AsyncSignal {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isSignaled: Bool {
        signaled
    }

    func signal() {
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        guard !signaled else { return }
        await withCheckedContinuation { continuation in
            if signaled {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { continuation in
            if opened {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

private actor WakeupOrderRecorder {
    private var entries: [String] = []

    func record(_ label: String) {
        entries.append(label)
    }

    func snapshot() -> [String] {
        entries
    }
}

private final class ConcurrencyMetricsTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var currentBulk = 0
    private var currentTotal = 0
    private var maxBulk = 0
    private var maxTotal = 0

    var peakBulkConcurrent: Int {
        lock.withLock { maxBulk }
    }

    var peakTotalConcurrent: Int {
        lock.withLock { maxTotal }
    }

    func beginBulk() {
        lock.withLock {
            currentBulk += 1
            currentTotal += 1
            maxBulk = max(maxBulk, currentBulk)
            maxTotal = max(maxTotal, currentTotal)
        }
    }

    func endBulk() {
        lock.withLock {
            currentBulk = max(0, currentBulk - 1)
            currentTotal = max(0, currentTotal - 1)
        }
    }

    func recordForegroundRun<T>(_ work: @Sendable () async -> T) async -> T {
        lock.withLock {
            currentTotal += 1
            maxTotal = max(maxTotal, currentTotal)
        }
        defer {
            lock.withLock {
                currentTotal = max(0, currentTotal - 1)
            }
        }
        return await work()
    }
}

private final class BlockingMockSearchRunner: AidokuRunner.Runner {
    let features: AidokuRunner.SourceFeatures = .init()
    private let sourceKey: String
    private let tracker: ConcurrencyMetricsTracker
    private let shouldBlock: @Sendable (String) -> Bool
    private let onBlockedStart: @Sendable () -> Void
    private let releaseSemaphore: DispatchSemaphore

    init(
        sourceKey: String,
        tracker: ConcurrencyMetricsTracker,
        shouldBlock: @escaping @Sendable (String) -> Bool,
        onBlockedStart: @escaping @Sendable () -> Void,
        releaseSemaphore: DispatchSemaphore
    ) {
        self.sourceKey = sourceKey
        self.tracker = tracker
        self.shouldBlock = shouldBlock
        self.onBlockedStart = onBlockedStart
        self.releaseSemaphore = releaseSemaphore
    }

    func getSearchMangaList(query: String?, page: Int, filters: [AidokuRunner.FilterValue]) async throws -> AidokuRunner.MangaPageResult {
        let query = query ?? ""
        tracker.beginBulk()
        defer { tracker.endBulk() }

        if shouldBlock(query) {
            await Task {
                onBlockedStart()
                await Task.detached {
                    waitBlocking(self.releaseSemaphore, timeoutSeconds: 5)
                }.value
            }.value
        }

        let manga = AidokuRunner.Manga(
            sourceKey: sourceKey,
            key: "\(query)-\(sourceKey)",
            title: "Result \(query)"
        )
        return .init(entries: [manga], hasNextPage: false)
    }

    func getMangaUpdate(manga: AidokuRunner.Manga, needsDetails: Bool, needsChapters: Bool) async throws -> AidokuRunner.Manga {
        manga
    }

    func getPageList(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) async throws -> [AidokuRunner.Page] {
        []
    }
}

private final class QueryCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func increment(for query: String) {
        lock.withLock {
            counts[query, default: 0] += 1
        }
    }

    func count(for query: String) -> Int {
        lock.withLock {
            counts[query, default: 0]
        }
    }
}

private final class FastCountingRunner: AidokuRunner.Runner {
    let features: AidokuRunner.SourceFeatures = .init()
    private let sourceKey: String
    private let counter: QueryCallCounter

    init(sourceKey: String, counter: QueryCallCounter) {
        self.sourceKey = sourceKey
        self.counter = counter
    }

    func getSearchMangaList(query: String?, page: Int, filters: [AidokuRunner.FilterValue]) async throws -> AidokuRunner.MangaPageResult {
        let query = query ?? ""
        counter.increment(for: query)
        let manga = AidokuRunner.Manga(sourceKey: sourceKey, key: "\(query)-0", title: query)
        return .init(entries: [manga], hasNextPage: false)
    }

    func getMangaUpdate(manga: AidokuRunner.Manga, needsDetails: Bool, needsChapters: Bool) async throws -> AidokuRunner.Manga {
        manga
    }

    func getPageList(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) async throws -> [AidokuRunner.Page] {
        []
    }
}

private final class InterceptingCoverRunner: AidokuRunner.Runner {
    let features: AidokuRunner.SourceFeatures = .init(processesCovers: true)
    private let startedSemaphore: DispatchSemaphore
    private let releaseSemaphore: DispatchSemaphore

    init(startedSemaphore: DispatchSemaphore, releaseSemaphore: DispatchSemaphore) {
        self.startedSemaphore = startedSemaphore
        self.releaseSemaphore = releaseSemaphore
    }

    func getSearchMangaList(query: String?, page: Int, filters: [AidokuRunner.FilterValue]) async throws -> AidokuRunner.MangaPageResult {
        .init(entries: [], hasNextPage: false)
    }

    func getMangaUpdate(manga: AidokuRunner.Manga, needsDetails: Bool, needsChapters: Bool) async throws -> AidokuRunner.Manga {
        manga
    }

    func getPageList(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) async throws -> [AidokuRunner.Page] {
        []
    }

    func processCoverImage(response: Response) async throws -> AidokuRunner.PlatformImage? {
        startedSemaphore.signal()
        await Task.detached {
            waitBlocking(self.releaseSemaphore, timeoutSeconds: 5)
        }.value
        return nil
    }

    func store<T: Sendable>(value _: T) async throws -> Int32 {
        1
    }

    func remove(value _: Int32) async throws {}
}

private final class SourceInterceptorTestURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var responseData = Data()

    static func reset() {
        lock.withLock {
            responseData = Data()
        }
    }

    static func setResponse(data: Data) {
        lock.withLock {
            responseData = data
        }
    }

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "source-concurrency-test"
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let data = Self.lock.withLock { Self.responseData }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "image/png"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class CancellableMangaDetailRunner: AidokuRunner.Runner {
    let features: AidokuRunner.SourceFeatures = .init()
    private let started: AsyncSignal
    private let release: AsyncGate

    init(started: AsyncSignal, release: AsyncGate) {
        self.started = started
        self.release = release
    }

    func getSearchMangaList(query: String?, page: Int, filters: [AidokuRunner.FilterValue]) async throws -> AidokuRunner.MangaPageResult {
        .init(entries: [], hasNextPage: false)
    }

    func getMangaUpdate(manga: AidokuRunner.Manga, needsDetails: Bool, needsChapters: Bool) async throws -> AidokuRunner.Manga {
        await started.signal()
        await release.wait()
        try Task.checkCancellation()
        return AidokuRunner.Manga(
            sourceKey: manga.sourceKey,
            key: manga.key,
            title: "Loaded Title",
            chapters: [
                AidokuRunner.Chapter(key: "ch-1", title: "Chapter 1", chapterNumber: 1)
            ]
        )
    }

    func getPageList(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) async throws -> [AidokuRunner.Page] {
        []
    }
}
