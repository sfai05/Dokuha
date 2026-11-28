//
//  ImageModel.swift
//  Aidoku
//
//  Created by Skitty on 6/25/25.
//

import CoreML

// MARK: - Fork: Synchronous CoreML model interface with cancellation check
protocol ImageProcessingModel: Sendable {
    init?(model: MLModel, config: [String: Any])
    func process(_ image: CGImage, isCancelled: () -> Bool) -> CGImage?
}

extension ImageProcessingModel {
    func process(_ image: CGImage) -> CGImage? {
        process(image, isCancelled: { Task.isCancelled })
    }
}
