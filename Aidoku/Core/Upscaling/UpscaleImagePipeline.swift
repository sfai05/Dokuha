//
//  UpscaleImagePipeline.swift
//  Aidoku
//
//  Created by Dokuha on 11/28/26.
//

import Foundation
import Nuke

extension ImagePipeline {
    nonisolated private static let readerUpscaleStorage = ReaderUpscaleStorage()

    private final class ReaderUpscaleStorage: @unchecked Sendable {
        private let lock = NSLock()
        private var pipeline: ImagePipeline?

        func get(fallback: () -> ImagePipeline) -> ImagePipeline {
            lock.lock()
            defer { lock.unlock() }
            return pipeline ?? fallback()
        }

        func set(_ pipeline: ImagePipeline?) {
            lock.lock()
            self.pipeline = pipeline
            lock.unlock()
        }
    }

    /// Dedicated image pipeline for upscaling reader pages without starving `ImagePipeline.shared` cover/thumbnail processing.
    nonisolated static var readerUpscale: ImagePipeline {
        get { readerUpscaleStorage.get { .shared } }
        set { readerUpscaleStorage.set(newValue) }
    }

    @discardableResult
    nonisolated static func configureReaderUpscale(
        sharing configuration: ImagePipeline.Configuration,
        delegate: (any ImagePipeline.Delegate)?
    ) -> ImagePipeline {
        var upscaleConfig = configuration
        upscaleConfig.imageDecodingQueue = TaskQueue(maxConcurrentOperationCount: 1)
        upscaleConfig.imageEncodingQueue = TaskQueue(maxConcurrentOperationCount: 1)
        upscaleConfig.imageProcessingQueue = TaskQueue(maxConcurrentOperationCount: 1)
        upscaleConfig.imageDecompressingQueue = TaskQueue(maxConcurrentOperationCount: 1)

        let pipeline = ImagePipeline(configuration: upscaleConfig, delegate: delegate)
        readerUpscaleStorage.set(pipeline)
        return pipeline
    }

    nonisolated static func readerPipeline(for request: ImageRequest) -> ImagePipeline {
        if request.processors.contains(where: { $0 is UpscaleProcessor }) {
            readerUpscale
        } else {
            .shared
        }
    }
}
