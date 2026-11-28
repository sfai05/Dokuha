//
//  CoverImageOptimizer.swift
//  Aidoku
//
//  Created by Dokuha on 11/28/26.
//

import CoreData
import Foundation
import ImageIO
import Nuke
import UIKit
import UniformTypeIdentifiers

enum CoverImageOptimizer {
    struct EncodedCover: Sendable {
        let data: Data
        let fileExtension: String
    }

    static let defaultMaxPixelDimension: Int = 1600
    static let defaultCompressionQuality: CGFloat = 0.85

    /// Downscales oversized cover images, normalizes orientation, strips metadata, and compresses to HEIC (with JPEG/PNG fallback).
    static func optimize(
        _ image: UIImage,
        maxPixelDimension: Int = defaultMaxPixelDimension,
        compressionQuality: CGFloat = defaultCompressionQuality,
        preferHEIC: Bool = true
    ) -> EncodedCover? {
        let clampedQuality = min(max(compressionQuality, 0), 1)
        let maxEdge = max(1, maxPixelDimension)

        let sourcePixelWidth = max(1, (image.size.width * image.scale).rounded())
        let sourcePixelHeight = max(1, (image.size.height * image.scale).rounded())
        let targetSize = scaledPixelSize(
            width: sourcePixelWidth,
            height: sourcePixelHeight,
            maxEdge: maxEdge
        )
        let needsResize = targetSize.width != sourcePixelWidth || targetSize.height != sourcePixelHeight
        let alphaPresent = image.cgImage.map(hasAlpha) ?? true

        let cgImage: CGImage? = if needsResize || image.imageOrientation != .up || image.cgImage == nil {
            renderNormalizedCGImage(image, pixelSize: targetSize, opaque: !alphaPresent)
        } else {
            image.cgImage
        }

        if let cgImage, let encoded = encodeCGImage(
            cgImage,
            hasAlpha: alphaPresent,
            compressionQuality: clampedQuality,
            preferHEIC: preferHEIC
        ) {
            return encoded
        }

        if let normalized = renderNormalizedCGImage(image, pixelSize: targetSize, opaque: !alphaPresent),
           let encoded = encodeCGImage(
               normalized,
               hasAlpha: alphaPresent,
               compressionQuality: clampedQuality,
               preferHEIC: preferHEIC
           ) {
            return encoded
        }

        let fallbackImage = if needsResize || image.imageOrientation != .up {
            renderNormalizedImage(image, pixelSize: targetSize, opaque: !alphaPresent)
        } else {
            image
        }

        if preferHEIC, #available(iOS 17.0, *), let heicData = fallbackImage.heicData() {
            return EncodedCover(data: heicData, fileExtension: "heic")
        }
        if alphaPresent, let pngData = fallbackImage.pngData() {
            return EncodedCover(data: pngData, fileExtension: "png")
        }
        if let jpegData = fallbackImage.jpegData(compressionQuality: clampedQuality) {
            return EncodedCover(data: jpegData, fileExtension: "jpg")
        }
        if let pngData = fallbackImage.pngData() {
            return EncodedCover(data: pngData, fileExtension: "png")
        }
        return nil
    }
}

private extension CoverImageOptimizer {
    static func scaledPixelSize(width: CGFloat, height: CGFloat, maxEdge: Int) -> CGSize {
        let longEdge = max(width, height)
        guard longEdge > CGFloat(maxEdge), longEdge > 0 else {
            return CGSize(width: max(1, width), height: max(1, height))
        }
        let ratio = CGFloat(maxEdge) / longEdge
        return CGSize(
            width: max(1, (width * ratio).rounded()),
            height: max(1, (height * ratio).rounded())
        )
    }

    static func hasAlpha(_ cgImage: CGImage) -> Bool {
        switch cgImage.alphaInfo {
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
                true
            case .none, .noneSkipFirst, .noneSkipLast:
                false
            @unknown default:
                false
        }
    }

    static func renderNormalizedImage(_ image: UIImage, pixelSize: CGSize, opaque: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: pixelSize, format: format)
        return renderer.image { context in
            context.cgContext.interpolationQuality = .high
            image.draw(in: CGRect(origin: .zero, size: pixelSize))
        }
    }

    static func renderNormalizedCGImage(_ image: UIImage, pixelSize: CGSize, opaque: Bool) -> CGImage? {
        renderNormalizedImage(image, pixelSize: pixelSize, opaque: opaque).cgImage
    }

    private struct EncodeCandidate {
        let typeIdentifier: String
        let fileExtension: String
        let lossy: Bool
    }

    static func encodeCGImage(
        _ cgImage: CGImage,
        hasAlpha: Bool,
        compressionQuality: CGFloat,
        preferHEIC: Bool
    ) -> EncodedCover? {
        var candidates: [EncodeCandidate] = []
        if preferHEIC {
            candidates.append(.init(typeIdentifier: UTType.heic.identifier, fileExtension: "heic", lossy: true))
        }
        if hasAlpha {
            candidates.append(.init(typeIdentifier: UTType.png.identifier, fileExtension: "png", lossy: false))
        } else {
            candidates.append(.init(typeIdentifier: UTType.jpeg.identifier, fileExtension: "jpg", lossy: true))
        }
        if !hasAlpha {
            candidates.append(.init(typeIdentifier: UTType.png.identifier, fileExtension: "png", lossy: false))
        }

        for candidate in candidates {
            let outputData = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                outputData,
                candidate.typeIdentifier as CFString,
                1,
                nil
            ) else {
                continue
            }

            // Omit source metadata properties so EXIF/GPS/orientation tags are stripped.
            let properties: CFDictionary? = if candidate.lossy {
                [kCGImageDestinationLossyCompressionQuality: compressionQuality] as CFDictionary
            } else {
                nil
            }
            CGImageDestinationAddImage(destination, cgImage, properties)
            if CGImageDestinationFinalize(destination), outputData.length > 0 {
                return EncodedCover(data: outputData as Data, fileExtension: candidate.fileExtension)
            }
        }
        return nil
    }
}

enum CoverCacheManager {
    static let defaultOrphanMinimumAge: TimeInterval = 60

    static func referencedCoverURLs() async -> Set<String> {
        await CoreDataManager.shared.container.performBackgroundTask { context in
            Set(CoreDataManager.shared.getManga(context: context).compactMap(\.cover))
        }
    }

    static func evictCachedCover(at fileURL: URL) {
        ImagePipeline.shared.cache.removeCachedImage(for: ImageRequest(url: fileURL))
    }

    static func orphanedCoverFiles(
        referencedCoverURLs: Set<String>,
        documentsDirectory: URL = FileManager.default.documentDirectory,
        minimumAge: TimeInterval = defaultOrphanMinimumAge,
        now: Date = Date()
    ) -> [URL] {
        let coversDirectory = documentsDirectory.appendingPathComponent("Covers", isDirectory: true)
        guard FileManager.default.fileExists(atPath: coversDirectory.path) else {
            return []
        }

        let referencedPaths = Set(
            referencedCoverURLs.compactMap { coverURL in
                MangaMetadataService.managedCustomCoverFileURL(
                    for: coverURL,
                    documentsDirectory: documentsDirectory
                ).map(canonicalPath(for:))
            }
        )

        guard let enumerator = FileManager.default.enumerator(
            at: coversDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var orphaned: [URL] = []
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }
            if minimumAge > 0,
               let modifiedAt = values?.contentModificationDate,
               now.timeIntervalSince(modifiedAt) < minimumAge {
                continue
            }
            if !referencedPaths.contains(canonicalPath(for: fileURL)) {
                orphaned.append(fileURL)
            }
        }
        return orphaned
    }

    static func orphanedCoverCacheSize(
        referencedCoverURLs: Set<String>,
        documentsDirectory: URL = FileManager.default.documentDirectory,
        minimumAge: TimeInterval = defaultOrphanMinimumAge,
        now: Date = Date()
    ) -> Int64 {
        let keys: [URLResourceKey] = [
            .fileSizeKey,
            .totalFileSizeKey,
            .fileAllocatedSizeKey,
            .totalFileAllocatedSizeKey
        ]
        var total: Int64 = 0
        let files = orphanedCoverFiles(
            referencedCoverURLs: referencedCoverURLs,
            documentsDirectory: documentsDirectory,
            minimumAge: minimumAge,
            now: now
        )
        for fileURL in files {
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)) else { continue }
            total += Int64(
                values.fileSize
                    ?? values.totalFileSize
                    ?? values.fileAllocatedSize
                    ?? values.totalFileAllocatedSize
                    ?? 0
            )
        }
        return total
    }

    static func totalCoverCacheSize(
        dataCache: DataCache? = ImagePipeline.shared.configuration.dataCache as? DataCache,
        documentsDirectory: URL = FileManager.default.documentDirectory,
        minimumAge: TimeInterval = defaultOrphanMinimumAge,
        now: Date = Date()
    ) async -> Int64 {
        let nukeBytes = Int64(dataCache?.totalSize ?? 0)
        let referenced = await referencedCoverURLs()
        let orphanedBytes = orphanedCoverCacheSize(
            referencedCoverURLs: referenced,
            documentsDirectory: documentsDirectory,
            minimumAge: minimumAge,
            now: now
        )
        return nukeBytes + orphanedBytes
    }

    @discardableResult
    static func clearCoverCache(
        referencedCoverURLs: Set<String>,
        dataCache: DataCache?,
        imageCache: Nuke.ImageCache?,
        documentsDirectory: URL = FileManager.default.documentDirectory,
        minimumAge: TimeInterval = defaultOrphanMinimumAge,
        now: Date = Date()
    ) -> Int {
        dataCache?.removeAll()
        imageCache?.removeAll()

        var removedCount = 0
        let files = orphanedCoverFiles(
            referencedCoverURLs: referencedCoverURLs,
            documentsDirectory: documentsDirectory,
            minimumAge: minimumAge,
            now: now
        )
        for fileURL in files {
            do {
                try FileManager.default.removeItem(at: fileURL)
                removedCount += 1
            } catch {
                LogManager.logger.error("CoverCacheManager failed to remove orphaned cover: \(error.localizedDescription)")
            }
        }
        return removedCount
    }

    static func clearCoverCache() async {
        let referenced = await referencedCoverURLs()
        let dataCache = ImagePipeline.shared.configuration.dataCache as? DataCache
        let imageCache = ImagePipeline.shared.configuration.imageCache as? Nuke.ImageCache
        clearCoverCache(
            referencedCoverURLs: referenced,
            dataCache: dataCache,
            imageCache: imageCache
        )
    }

    private static func canonicalPath(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
