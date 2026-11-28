//
//  UpscaleProcessor.swift
//  Aidoku
//
//  Created by Skitty on 6/24/25.
//

import Nuke
import UIKit
import Vision

// MARK: - Fork: Synchronous upscaling processor respecting cooperative cancellation
struct UpscaleProcessor: ImageProcessing {
    let scaleFactor: CGFloat
    private let maxHeightProvider: @Sendable () -> Int
    private let isModelEnabled: @Sendable () -> Bool
    private let modelProvider: @Sendable () throws -> (any ImageProcessingModel)?
    private let isCancelled: @Sendable () -> Bool

    var identifier: String {
        "com.github.Aidoku/Aidoku/upscale"
    }

    @MainActor
    init() {
        self.init(scaleFactor: UIScreen.main.scale)
    }

    init(
        scaleFactor: CGFloat,
        maxHeightProvider: @escaping @Sendable () -> Int = {
            UserDefaults.standard.integer(forKey: "Reader.upscaleMaxHeight")
        },
        isModelEnabled: @escaping @Sendable () -> Bool = {
            ModelManager.shared.getEnabledModelFileName() != nil
        },
        modelProvider: @escaping @Sendable () throws -> (any ImageProcessingModel)? = {
            try ModelManager.shared.getEnabledModel()
        },
        isCancelled: @escaping @Sendable () -> Bool = {
            Task.isCancelled
        }
    ) {
        self.scaleFactor = scaleFactor
        self.maxHeightProvider = maxHeightProvider
        self.isModelEnabled = isModelEnabled
        self.modelProvider = modelProvider
        self.isCancelled = isCancelled
    }

    func process(_ image: PlatformImage) -> PlatformImage? {
        guard !isCancelled() else { return nil }
        guard let cgImage = image.cgImage else { return image }

        // ensure an upscaling model is enabled
        guard isModelEnabled() else {
            return image
        }

        // ensure image is smaller than max height
        let maxHeight = maxHeightProvider()
        guard cgImage.height < maxHeight else { return image }

        let model: any ImageProcessingModel
        do {
            guard let imageModel = try modelProvider() else {
                throw ProcessorError.invalidModel
            }
            model = imageModel
        } catch {
            LogManager.logger.error("Unable to load enabled upscaling model: \(error)")
            return image
        }

        guard let output = model.process(cgImage, isCancelled: isCancelled) else {
            if isCancelled() {
                return nil
            }
            LogManager.logger.error("Upscaling model failed to process image")
            return image
        }

        return PlatformImage(cgImage: output, scale: scaleFactor, orientation: image.imageOrientation)
    }

    enum ProcessorError: Error {
        case invalidModel
    }
}
