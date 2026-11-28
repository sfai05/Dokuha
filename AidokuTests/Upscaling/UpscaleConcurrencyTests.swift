//
//  UpscaleConcurrencyTests.swift
//  AidokuTests
//
//  Created by Dokuha on 11/28/26.
//

@testable import Aidoku
import AidokuRunner
import CoreML
import Foundation
import Nuke
import Testing
import UIKit

@Suite(.serialized)
struct UpscaleConcurrencyTests {
    @Test("UpscaleProcessor completes without deadlocking when cooperative pool is saturated", arguments: [
        ReaderSettings.UpscaleQuality.fast,
        ReaderSettings.UpscaleQuality.best
    ])
    func noDeadlockWhenCooperativePoolIsSaturated(quality: ReaderSettings.UpscaleQuality) async throws {
        UpscaleTestURLProtocol.reset()
        let imageData = makeTestPNGData(width: 16, height: 16)
        UpscaleTestURLProtocol.setResponse(data: imageData)

        let model = MultiArrayModel(
            predictTile: { _ in
                try makePredictionArray(tileSize: 16, value: 0.8)
            },
            config: [
                "blockSize": 8,
                "shrinkSize": 0,
                "scale": 2,
                "tileOverlap": 2,
                "preserveGrayscale": true
            ],
            qualityProvider: { quality }
        )

        let (sharedPipeline, upscalePipeline) = makeTestPipelines()
        _ = sharedPipeline
        let previousUpscale = ImagePipeline.readerUpscale
        ImagePipeline.readerUpscale = upscalePipeline
        defer { ImagePipeline.readerUpscale = previousUpscale }

        let poolWidth = ProcessInfo.processInfo.activeProcessorCount
        let blockerCount = max(0, poolWidth - 1)
        let enteredGroup = DispatchGroup()
        let releaseSemaphore = DispatchSemaphore(value: 0)
        var blockerTasks: [Task<Void, Never>] = []
        var released = false

        for _ in 0..<blockerCount {
            enteredGroup.enter()
            blockerTasks.append(
                Task.detached {
                    enteredGroup.leave()
                    Self.blockCurrentThread(on: releaseSemaphore)
                }
            )
        }
        defer {
            if !released {
                for _ in 0..<blockerCount {
                    releaseSemaphore.signal()
                }
            }
        }

        if blockerCount > 0 {
            let entered = await waitForGroupAsync(enteredGroup, timeoutSeconds: 2)
            #expect(entered)
            // Let blocked tasks actually enter semaphore.wait() on the cooperative pool.
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let url = try #require(URL(string: "https://upscale-concurrency-test/page-\(quality.rawValue).png"))
        let processor = UpscaleProcessor(
            scaleFactor: 1,
            maxHeightProvider: { 2000 },
            isModelEnabled: { true },
            modelProvider: { model },
            isCancelled: { Task.isCancelled }
        )
        let request = ImageRequest(urlRequest: URLRequest(url: url), processors: [processor])
        let selectedPipeline = ImagePipeline.readerPipeline(for: request)
        #expect(selectedPipeline === upscalePipeline)

        let upscaledImage = try await withTimeout(seconds: 5) {
            async let imageResult = selectedPipeline.image(for: request)
            async let independentWork = Task { 42 }.value
            let (image, value) = try await (imageResult, independentWork)
            #expect(value == 42)
            return image
        }

        #expect(upscaledImage.cgImage?.width == 32)
        #expect(upscaledImage.cgImage?.height == 32)

        released = true
        for _ in 0..<blockerCount {
            releaseSemaphore.signal()
        }
        for task in blockerTasks {
            await task.value
        }
    }

    @Test("Slow reader upscaling on readerUpscale does not starve cover processing on ImagePipeline.shared")
    func coverProcessingNotStarvedByReaderUpscale() async throws {
        UpscaleTestURLProtocol.reset()
        let imageData = makeTestPNGData(width: 16, height: 16)
        UpscaleTestURLProtocol.setResponse(data: imageData)

        let upscaleStarted = DispatchSemaphore(value: 0)
        let allowUpscaleFinish = DispatchSemaphore(value: 0)
        let tileCounter = LockedCounter()

        let slowModel = MultiArrayModel(
            predictTile: { _ in
                if tileCounter.increment() == 1 {
                    upscaleStarted.signal()
                    _ = allowUpscaleFinish.wait(timeout: .now() + 5)
                }
                return try makePredictionArray(tileSize: 16, value: 0.6)
            },
            config: [
                "blockSize": 8,
                "shrinkSize": 0,
                "scale": 2,
                "tileOverlap": 0
            ],
            qualityProvider: { .fast }
        )

        let (sharedPipeline, upscalePipeline) = makeTestPipelines()
        let previousUpscale = ImagePipeline.readerUpscale
        ImagePipeline.readerUpscale = upscalePipeline
        defer {
            allowUpscaleFinish.signal()
            ImagePipeline.readerUpscale = previousUpscale
        }

        let pageUrl = try #require(URL(string: "https://upscale-concurrency-test/reader-page.png"))
        let processor = UpscaleProcessor(
            scaleFactor: 1,
            maxHeightProvider: { 2000 },
            isModelEnabled: { true },
            modelProvider: { slowModel },
            isCancelled: { Task.isCancelled }
        )
        let upscaleRequest = ImageRequest(urlRequest: URLRequest(url: pageUrl), processors: [processor])
        let upscaleTask = ImagePipeline.readerPipeline(for: upscaleRequest).imageTask(with: upscaleRequest)

        let didStart = await waitForSemaphoreAsync(upscaleStarted, timeoutSeconds: 5)
        #expect(didStart)

        let coverCount = 4
        let coverImages = try await withTimeout(seconds: 3) {
            try await withThrowingTaskGroup(of: UIImage.self) { group in
                for idx in 0..<coverCount {
                    let coverUrl = try #require(URL(string: "https://upscale-concurrency-test/cover-\(idx).png"))
                    let coverRequest = ImageRequest(
                        urlRequest: URLRequest(url: coverUrl),
                        processors: [await DownsampleProcessor(width: 8)]
                    )
                    group.addTask {
                        try await sharedPipeline.image(for: coverRequest)
                    }
                }
                var images: [UIImage] = []
                for try await image in group {
                    images.append(image)
                }
                return images
            }
        }
        #expect(coverImages.count == coverCount)

        allowUpscaleFinish.signal()
        let finishedPage = try await upscaleTask.image
        #expect(finishedPage.cgImage?.width == 32)
        #expect(sharedPipeline.cache.cachedImage(for: upscaleRequest) != nil)
    }

    @Test("Cancelling Nuke ImageTask stops MultiArrayModel before remaining tiles run", arguments: [
        ReaderSettings.UpscaleQuality.fast,
        ReaderSettings.UpscaleQuality.best
    ])
    func cancellationStopsMultiArrayModelEarly(quality: ReaderSettings.UpscaleQuality) async throws {
        UpscaleTestURLProtocol.reset()
        let imageData = makeTestPNGData(width: 24, height: 24)
        UpscaleTestURLProtocol.setResponse(data: imageData)

        let firstTileStarted = DispatchSemaphore(value: 0)
        let continueTile = DispatchSemaphore(value: 0)
        let tileCounter = LockedCounter()

        let model = MultiArrayModel(
            predictTile: { _ in
                let count = tileCounter.increment()
                if count == 1 {
                    firstTileStarted.signal()
                    _ = continueTile.wait(timeout: .now() + 5)
                }
                return try makePredictionArray(tileSize: 16, value: 0.5)
            },
            config: [
                "blockSize": 8,
                "shrinkSize": 0,
                "scale": 2,
                "tileOverlap": 2
            ],
            qualityProvider: { quality }
        )

        let (_, upscalePipeline) = makeTestPipelines()
        let url = try #require(URL(string: "https://upscale-concurrency-test/cancel-\(quality.rawValue).png"))
        let processor = UpscaleProcessor(
            scaleFactor: 1,
            maxHeightProvider: { 2000 },
            isModelEnabled: { true },
            modelProvider: { model },
            isCancelled: { Task.isCancelled }
        )
        let request = ImageRequest(urlRequest: URLRequest(url: url), processors: [processor])
        let task = upscalePipeline.imageTask(with: request)

        let startedFirst = await waitForSemaphoreAsync(firstTileStarted, timeoutSeconds: 5)
        #expect(startedFirst)

        task.cancel()
        // Wait briefly so cancellation propagates to the underlying TaskQueue operation before releasing tile 1.
        try await Task.sleep(nanoseconds: 50_000_000)
        continueTile.signal()

        do {
            _ = try await task.response
            Issue.record("Expected cancelled ImageTask to fail")
        } catch ImagePipeline.Error.cancelled {
            // expected
        } catch {
            Issue.record("Expected ImagePipeline.Error.cancelled, got \(error)")
        }

        #expect(tileCounter.value == 1)
    }

    @Test("UpscaleProcessor runs synchronously on MainActor without deadlocking")
    @MainActor
    func upscaleProcessorSafeOnMainActor() throws {
        let model = MultiArrayModel(
            predictTile: { _ in
                try makePredictionArray(tileSize: 16, value: 0.8)
            },
            config: [
                "blockSize": 8,
                "shrinkSize": 0,
                "scale": 2
            ],
            qualityProvider: { .fast }
        )
        let processor = UpscaleProcessor(
            scaleFactor: 2,
            maxHeightProvider: { 2000 },
            isModelEnabled: { true },
            modelProvider: { model },
            isCancelled: { false }
        )
        let inputImage = UIImage(cgImage: makeTestCGImage(width: 8, height: 8))
        let output = try #require(processor.process(inputImage))
        #expect(output.cgImage?.width == 16)
        #expect(output.cgImage?.height == 16)
        #expect(output.scale == 2)
    }

    @Test("MultiArrayModel handles shrinkSize, small images, preserveGrayscale false, and prediction failures cleanly")
    func multiArrayModelCorrectnessAndEdgeCases() throws {
        // Fast mode with shrinkSize > 0
        let shrinkModel = MultiArrayModel(
            predictTile: { _ in
                try makePredictionArray(tileSize: 12, value: 0.8)
            },
            config: [
                "blockSize": 8,
                "shrinkSize": 1,
                "scale": 2,
                "preserveGrayscale": false
            ],
            qualityProvider: { .fast }
        )
        let input = makeTestCGImage(width: 12, height: 12)
        let shrinkOutput = try #require(shrinkModel.process(input, isCancelled: { false }))
        #expect(shrinkOutput.width == 24)
        #expect(shrinkOutput.height == 24)

        // Small image (< blockSize) in Fast mode should not crash or wrap rows
        let smallFastModel = MultiArrayModel(
            predictTile: { _ in
                try makePredictionArray(tileSize: 16, value: 0.8)
            },
            config: [
                "blockSize": 8,
                "shrinkSize": 0,
                "scale": 2,
                "preserveGrayscale": true
            ],
            qualityProvider: { .fast }
        )
        let smallInput = makeTestCGImage(width: 5, height: 6)
        let smallFastOutput = try #require(smallFastModel.process(smallInput, isCancelled: { false }))
        #expect(smallFastOutput.width == 10)
        #expect(smallFastOutput.height == 12)

        // Best quality overlapping mode on small and multi-tile images
        let overlappingModel = MultiArrayModel(
            predictTile: { _ in
                try makePredictionArray(tileSize: 16, value: 0.8)
            },
            config: [
                "blockSize": 8,
                "shrinkSize": 0,
                "scale": 2,
                "tileOverlap": 2
            ],
            qualityProvider: { .best }
        )
        let smallOverlapOutput = try #require(overlappingModel.process(smallInput, isCancelled: { false }))
        #expect(smallOverlapOutput.width == 10)
        #expect(smallOverlapOutput.height == 12)

        let multiTileOutput = try #require(overlappingModel.process(input, isCancelled: { false }))
        #expect(multiTileOutput.width == 24)
        #expect(multiTileOutput.height == 24)

        // Prediction returning wrong shape or throwing falls back cleanly in UpscaleProcessor
        let wrongShapeModel = MultiArrayModel(
            predictTile: { _ in
                try makePredictionArray(tileSize: 4, value: 0.5)
            },
            config: [
                "blockSize": 8,
                "shrinkSize": 0,
                "scale": 2
            ],
            qualityProvider: { .fast }
        )
        #expect(wrongShapeModel.process(smallInput, isCancelled: { false }) == nil)

        enum FakeError: Error { case failed }
        let throwingModel = MultiArrayModel(
            predictTile: { _ in throw FakeError.failed },
            config: [
                "blockSize": 8,
                "shrinkSize": 0,
                "scale": 2
            ],
            qualityProvider: { .fast }
        )
        #expect(throwingModel.process(smallInput, isCancelled: { false }) == nil)

        let fallbackProcessor = UpscaleProcessor(
            scaleFactor: 1,
            maxHeightProvider: { 2000 },
            isModelEnabled: { true },
            modelProvider: { throwingModel },
            isCancelled: { false }
        )
        let originalUIImage = UIImage(cgImage: smallInput)
        let fallbackResult = fallbackProcessor.process(originalUIImage)
        #expect(fallbackResult === originalUIImage)
    }

    @Test("SearchContentView.ViewModel cancellation stops scheduling remaining sources")
    @MainActor
    func searchViewModelCancellationStopsEnqueuingRemainingSources() async throws {
        let initialStarted = DispatchSemaphore(value: 0)
        let releaseInitial = DispatchSemaphore(value: 0)
        let recorder = SearchCallRecorder(
            blockingSourceKeys: Set(["s0", "s1", "s2"]),
            onStartedBlocked: { initialStarted.signal() },
            releaseSemaphore: releaseInitial
        )

        let sources = (0..<6).map { idx in
            AidokuRunner.Source(
                key: "s\(idx)",
                name: "Source \(idx)",
                version: 1,
                contentRating: .safe,
                runner: MockSearchRunner(sourceKey: "s\(idx)", recorder: recorder)
            )
        }

        let viewModel = SearchContentView.ViewModel()
        viewModel.sources = sources
        viewModel.search(query: "one piece", delay: false)

        let startedAllInitial = await waitForSemaphoreAsync(initialStarted, count: 3, timeoutSeconds: 3)
        #expect(startedAllInitial)

        // Clearing search cancels the active search task before releasing the initial 3 sources.
        viewModel.search(query: "", delay: false)
        for _ in 0..<3 {
            releaseInitial.signal()
        }

        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(Set(recorder.startedKeys) == Set(["s0", "s1", "s2"]))
        #expect(recorder.startedKeys.count == 3)
        #expect(viewModel.isLoading == false)
    }
}

// MARK: - Test Helpers

private extension UpscaleConcurrencyTests {
    func makeTestPipelines() -> (shared: ImagePipeline, upscale: ImagePipeline) {
        let dataLoader = DataLoader(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [UpscaleTestURLProtocol.self]
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            return config
        }())

        let sharedPipeline = ImagePipeline {
            $0.dataLoader = dataLoader
            $0.dataCache = nil
            $0.imageCache = ImageCache()
        }

        let upscalePipeline = ImagePipeline.configureReaderUpscale(
            sharing: sharedPipeline.configuration,
            delegate: nil
        )
        return (sharedPipeline, upscalePipeline)
    }

    func makeTestCGImage(width: Int, height: Int, red: UInt8 = 40, green: UInt8 = 120, blue: UInt8 = 220) -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for idx in 0..<(width * height) {
            let offset = idx * 4
            bytes[offset] = red
            bytes[offset + 1] = green
            bytes[offset + 2] = blue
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
        return context.makeImage()!
    }

    func makeTestPNGData(width: Int, height: Int) -> Data {
        UIImage(cgImage: makeTestCGImage(width: width, height: height)).pngData()!
    }

    func makePredictionArray(tileSize: Int, value: Float32) throws -> MLMultiArray {
        let array = try MLMultiArray(
            shape: [1, 3, NSNumber(value: tileSize), NSNumber(value: tileSize)],
            dataType: .float32
        )
        let pointer = array.dataPointer.assumingMemoryBound(to: Float32.self)
        pointer.update(repeating: value, count: 3 * tileSize * tileSize)
        return array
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
                throw TimeoutError()
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    static func blockCurrentThread(on semaphore: DispatchSemaphore) {
        semaphore.wait()
    }

    func waitForSemaphoreAsync(_ semaphore: DispatchSemaphore, count: Int = 1, timeoutSeconds: TimeInterval) async -> Bool {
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

    func waitForGroupAsync(_ group: DispatchGroup, timeoutSeconds: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: group.wait(timeout: .now() + timeoutSeconds) == .success)
            }
        }
    }
}

private struct TimeoutError: Error {}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

private final class SearchCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String] = []
    private let blockingSourceKeys: Set<String>
    private let onStartedBlocked: @Sendable () -> Void
    private let releaseSemaphore: DispatchSemaphore

    init(
        blockingSourceKeys: Set<String>,
        onStartedBlocked: @escaping @Sendable () -> Void,
        releaseSemaphore: DispatchSemaphore
    ) {
        self.blockingSourceKeys = blockingSourceKeys
        self.onStartedBlocked = onStartedBlocked
        self.releaseSemaphore = releaseSemaphore
    }

    var startedKeys: [String] {
        lock.lock()
        defer { lock.unlock() }
        return keys
    }

    func recordAndWaitIfNeeded(sourceKey: String) {
        lock.lock()
        keys.append(sourceKey)
        lock.unlock()

        if blockingSourceKeys.contains(sourceKey) {
            onStartedBlocked()
            _ = releaseSemaphore.wait(timeout: .now() + 3)
        }
    }
}

private final class MockSearchRunner: AidokuRunner.Runner {
    let features: AidokuRunner.SourceFeatures = .init()
    private let sourceKey: String
    private let recorder: SearchCallRecorder

    init(sourceKey: String, recorder: SearchCallRecorder) {
        self.sourceKey = sourceKey
        self.recorder = recorder
    }

    func getSearchMangaList(query: String?, page: Int, filters: [AidokuRunner.FilterValue]) async throws -> AidokuRunner.MangaPageResult {
        await Task.detached {
            self.recorder.recordAndWaitIfNeeded(sourceKey: self.sourceKey)
        }.value
        return .init(entries: [], hasNextPage: false)
    }

    func getMangaUpdate(manga: AidokuRunner.Manga, needsDetails: Bool, needsChapters: Bool) async throws -> AidokuRunner.Manga {
        manga
    }

    func getPageList(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) async throws -> [AidokuRunner.Page] {
        []
    }
}

private final class UpscaleTestURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var responseData = Data()

    static func reset() {
        lock.lock()
        responseData = Data()
        lock.unlock()
    }

    static func setResponse(data: Data) {
        lock.lock()
        responseData = data
        lock.unlock()
    }

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "upscale-concurrency-test"
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lock.lock()
        let data = Self.responseData
        Self.lock.unlock()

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
