//
//  UpscaleImagePipeline.swift
//  Aidoku
//
//  Created by Dokuha on 11/28/26.
//

import AidokuRunner
import Foundation
import Nuke

extension ImagePipeline {
    nonisolated private static let readerUpscaleStorage = PipelineStorage()
    nonisolated private static let sourceInterceptorStorage = PipelineStorage()

    private final class PipelineStorage: @unchecked Sendable {
        private let lock = NSLock()
        private var pipeline: ImagePipeline?

        func get(fallback: () -> ImagePipeline) -> ImagePipeline {
            lock.withLock {
                pipeline ?? fallback()
            }
        }

        func set(_ pipeline: ImagePipeline?) {
            lock.withLock {
                self.pipeline = pipeline
            }
        }
    }

    /// Dedicated image pipeline for upscaling reader pages without starving `ImagePipeline.shared` cover/thumbnail processing.
    nonisolated static var readerUpscale: ImagePipeline {
        get { readerUpscaleStorage.get { .shared } }
        set { readerUpscaleStorage.set(newValue) }
    }

    /// Dedicated image pipeline for `CoverInterceptorProcessor` / `PageInterceptorProcessor` requests that call into Wasm sources.
    nonisolated static var sourceInterceptor: ImagePipeline {
        get { sourceInterceptorStorage.get { .shared } }
        set { sourceInterceptorStorage.set(newValue) }
    }

    @discardableResult
    nonisolated static func configureReaderUpscale(
        sharing configuration: ImagePipeline.Configuration,
        delegate: (any ImagePipeline.Delegate)?
    ) -> ImagePipeline {
        let pipeline = makeIsolatedPipeline(sharing: configuration, delegate: delegate)
        readerUpscaleStorage.set(pipeline)
        return pipeline
    }

    @discardableResult
    nonisolated static func configureSourceInterceptor(
        sharing configuration: ImagePipeline.Configuration,
        delegate: (any ImagePipeline.Delegate)?
    ) -> ImagePipeline {
        let pipeline = makeIsolatedPipeline(sharing: configuration, delegate: delegate)
        sourceInterceptorStorage.set(pipeline)
        return pipeline
    }

    nonisolated static func coverPipeline(for source: AidokuRunner.Source?) -> ImagePipeline {
        if source?.features.processesCovers == true {
            sourceInterceptor
        } else {
            .shared
        }
    }

    nonisolated static func readerPipeline(for request: ImageRequest) -> ImagePipeline {
        if request.processors.contains(where: { $0 is UpscaleProcessor }) {
            readerUpscale
        } else if request.processors.contains(where: { $0 is PageInterceptorProcessor }) {
            sourceInterceptor
        } else {
            .shared
        }
    }

    nonisolated private static func makeIsolatedPipeline(
        sharing configuration: ImagePipeline.Configuration,
        delegate: (any ImagePipeline.Delegate)?
    ) -> ImagePipeline {
        var isolatedConfig = configuration
        isolatedConfig.imageDecodingQueue = TaskQueue(maxConcurrentOperationCount: 1)
        isolatedConfig.imageEncodingQueue = TaskQueue(maxConcurrentOperationCount: 1)
        isolatedConfig.imageProcessingQueue = TaskQueue(maxConcurrentOperationCount: 1)
        isolatedConfig.imageDecompressingQueue = TaskQueue(maxConcurrentOperationCount: 1)
        return ImagePipeline(configuration: isolatedConfig, delegate: delegate)
    }
}
