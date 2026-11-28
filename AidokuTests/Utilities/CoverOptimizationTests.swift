//
//  CoverOptimizationTests.swift
//  AidokuTests
//
//  Created by Dokuha on 11/28/26.
//

@testable import Aidoku
import Foundation
import ImageIO
import Nuke
import Testing
import UIKit
import UniformTypeIdentifiers

struct CoverOptimizationTests {
    @Test("Oversized portrait and landscape covers downscale proportionally within max long edge")
    func downscalesOversizedImagesProportionally() throws {
        let portrait = makeOpaqueTestImage(width: 2400, height: 3600)
        let encodedPortrait = try #require(CoverImageOptimizer.optimize(portrait, preferHEIC: false))
        let decodedPortrait = try #require(decodeCGImage(from: encodedPortrait.data))
        #expect(decodedPortrait.height == 1600)
        #expect(abs(decodedPortrait.width - 1067) <= 1)

        let landscape = makeOpaqueTestImage(width: 3200, height: 1600)
        let encodedLandscape = try #require(CoverImageOptimizer.optimize(landscape, preferHEIC: false))
        let decodedLandscape = try #require(decodeCGImage(from: encodedLandscape.data))
        #expect(decodedLandscape.width == 1600)
        #expect(abs(decodedLandscape.height - 800) <= 1)
    }

    @Test("Covers smaller than max dimension are never upscaled")
    func doesNotUpscaleSmallerCovers() throws {
        let small = makeOpaqueTestImage(width: 600, height: 900)
        let encoded = try #require(CoverImageOptimizer.optimize(small))
        let decoded = try #require(decodeCGImage(from: encoded.data))
        #expect(decoded.width == 600)
        #expect(decoded.height == 900)
    }

    @Test("Orientation is normalized to upright and EXIF/GPS metadata is stripped")
    func normalizesOrientationAndStripsMetadata() throws {
        let rawCGImage = try #require(makeOpaqueTestImage(width: 400, height: 200).cgImage)
        let rotatedImage = UIImage(cgImage: rawCGImage, scale: 1, orientation: .right)
        let encodedRotated = try #require(CoverImageOptimizer.optimize(rotatedImage, preferHEIC: false))
        let decodedRotated = try #require(decodeCGImage(from: encodedRotated.data))
        #expect(abs(decodedRotated.width - 200) <= 1)
        #expect(abs(decodedRotated.height - 400) <= 1)

        let rotatedProps = imageProperties(from: encodedRotated.data)
        let orientationValue = rotatedProps?[kCGImagePropertyOrientation as String] as? Int
        #expect(orientationValue == nil || orientationValue == 1)

        let imageWithMetadata = try makeJPEGDataWithExifAndGPS(cgImage: rawCGImage)
        let uiImageWithMetadata = try #require(UIImage(data: imageWithMetadata))
        let strippedEncoded = try #require(CoverImageOptimizer.optimize(uiImageWithMetadata))
        let strippedProps = imageProperties(from: strippedEncoded.data)
        let exifProps = strippedProps?[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiffProps = strippedProps?[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        #expect(strippedProps?[kCGImagePropertyGPSDictionary as String] == nil)
        #expect(exifProps?[kCGImagePropertyExifUserComment as String] == nil)
        #expect(tiffProps?[kCGImagePropertyTIFFMake as String] == nil)
        #expect(tiffProps?[kCGImagePropertyTIFFModel as String] == nil)
        #expect(tiffProps?[kCGImagePropertyTIFFSoftware as String] == nil)
    }

    @Test("Format encoding matches returned extension, preserves alpha PNG fallback, and shrinks size")
    func formatConsistencyAlphaPreservationAndCompression() throws {
        let artwork = makeGradientIllustrationImage(width: 1200, height: 1800)
        let rawPNGSize = try #require(artwork.pngData()).count

        let preferredEncoded = try #require(CoverImageOptimizer.optimize(artwork))
        let preferredUTI = try #require(imageSourceUTI(from: preferredEncoded.data))
        let expectedUTIs: [String: String] = [
            "heic": UTType.heic.identifier,
            "jpg": UTType.jpeg.identifier,
            "png": UTType.png.identifier
        ]
        #expect(preferredUTI == expectedUTIs[preferredEncoded.fileExtension])
        #expect(preferredEncoded.data.count < rawPNGSize)

        let jpegFallback = try #require(CoverImageOptimizer.optimize(artwork, preferHEIC: false))
        #expect(jpegFallback.fileExtension == "jpg")
        #expect(jpegFallback.data.prefix(2) == Data([0xFF, 0xD8]))
        #expect(jpegFallback.data.count < rawPNGSize)

        let translucent = makeTranslucentTestImage(width: 120, height: 180)
        let pngFallback = try #require(CoverImageOptimizer.optimize(translucent, preferHEIC: false))
        #expect(pngFallback.fileExtension == "png")
        #expect(pngFallback.data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        let decodedPNG = try #require(decodeCGImage(from: pngFallback.data))
        #expect(decodedPNG.alphaInfo != .none && decodedPNG.alphaInfo != .noneSkipFirst && decodedPNG.alphaInfo != .noneSkipLast)
    }

    @Test("CoverCacheManager removes Nuke caches and orphaned covers while preserving active custom covers")
    func clearsCachesAndOrphanedCoversWithoutDeletingReferencedCovers() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoverCacheTests-\(UUID().uuidString)", isDirectory: true)
        let docsDir = tempRoot.appendingPathComponent("Documents", isDirectory: true)
        let coversDir = docsDir.appendingPathComponent("Covers", isDirectory: true)
        let nukeDir = tempRoot.appendingPathComponent("NukeCache", isDirectory: true)
        try FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nukeDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let activeURL = coversDir.appendingPathComponent("active.heic")
        let orphanOneURL = coversDir.appendingPathComponent("orphan-1.png")
        let orphanTwoURL = coversDir.appendingPathComponent("orphan-2.heic")

        let activeData = Data("active-cover-bytes".utf8)
        let orphanOneData = Data(repeating: 0xAA, count: 128)
        let orphanTwoData = Data(repeating: 0xBB, count: 256)
        try activeData.write(to: activeURL)
        try orphanOneData.write(to: orphanOneURL)
        try orphanTwoData.write(to: orphanTwoURL)

        let referencedCovers: Set<String> = [
            "aidoku-image:///Covers/active.heic",
            "https://example.com/remote-cover.jpg",
            "aidoku-image:///Local/My%20Book/cover.png"
        ]

        let orphaned = CoverCacheManager.orphanedCoverFiles(
            referencedCoverURLs: referencedCovers,
            documentsDirectory: docsDir,
            minimumAge: 0
        )
        #expect(Set(orphaned.map(\.lastPathComponent)) == ["orphan-1.png", "orphan-2.heic"])
        #expect(
            CoverCacheManager.orphanedCoverCacheSize(
                referencedCoverURLs: referencedCovers,
                documentsDirectory: docsDir,
                minimumAge: 0
            ) == Int64(orphanOneData.count + orphanTwoData.count)
        )

        // Verify symlink-aliased documentsDirectory resolves cleanly without deleting referenced covers
        let docsSymlink = tempRoot.appendingPathComponent("DocumentsAlias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: docsSymlink, withDestinationURL: docsDir)
        let symlinkedOrphans = CoverCacheManager.orphanedCoverFiles(
            referencedCoverURLs: referencedCovers,
            documentsDirectory: docsSymlink,
            minimumAge: 0
        )
        #expect(Set(symlinkedOrphans.map(\.lastPathComponent)) == ["orphan-1.png", "orphan-2.heic"])

        // Backdate orphanOne so default minimumAge (60s) deletes aged orphans while skipping freshly written files
        let agedDate = Date().addingTimeInterval(-120)
        try (orphanOneURL as NSURL).setResourceValue(agedDate, forKey: .contentModificationDateKey)
        let agedOnly = CoverCacheManager.orphanedCoverFiles(
            referencedCoverURLs: referencedCovers,
            documentsDirectory: docsDir,
            minimumAge: 60
        )
        #expect(agedOnly.map(\.lastPathComponent) == ["orphan-1.png"])

        let dataCache = try DataCache(path: nukeDir)
        let cacheKey = "https://example.com/cached-cover.jpg"
        dataCache.storeData(Data("cached-bytes".utf8), for: cacheKey)
        dataCache.flush()
        #expect(dataCache.cachedData(for: cacheKey) != nil)

        let imageCache = Nuke.ImageCache()
        let request = ImageRequest(url: URL(string: cacheKey))
        let imageKey = ImageCacheKey(request: request)
        imageCache[imageKey] = ImageContainer(image: makeOpaqueTestImage(width: 20, height: 20))
        #expect(imageCache[imageKey] != nil)

        // First clear with default minimumAge protects fresh orphanTwo while removing aged orphanOne + Nuke caches
        let firstRemovedCount = CoverCacheManager.clearCoverCache(
            referencedCoverURLs: referencedCovers,
            dataCache: dataCache,
            imageCache: imageCache,
            documentsDirectory: docsDir,
            minimumAge: 60
        )
        dataCache.flush()

        #expect(firstRemovedCount == 1)
        #expect(FileManager.default.fileExists(atPath: activeURL.path))
        #expect((try? Data(contentsOf: activeURL)) == activeData)
        #expect(!FileManager.default.fileExists(atPath: orphanOneURL.path))
        #expect(FileManager.default.fileExists(atPath: orphanTwoURL.path))
        #expect(dataCache.cachedData(for: cacheKey) == nil)
        #expect(imageCache[imageKey] == nil)

        // Clear with minimumAge: 0 removes remaining orphanTwo while keeping referenced active.heic intact
        let secondRemovedCount = CoverCacheManager.clearCoverCache(
            referencedCoverURLs: referencedCovers,
            dataCache: dataCache,
            imageCache: imageCache,
            documentsDirectory: docsSymlink,
            minimumAge: 0
        )
        #expect(secondRemovedCount == 1)
        #expect(FileManager.default.fileExists(atPath: activeURL.path))
        #expect(!FileManager.default.fileExists(atPath: orphanTwoURL.path))
    }

    @Test("MangaMetadataService.writeCoverImage persists an optimized, downscaled cover matching its file extension")
    func metadataServiceWriteCoverImageOptimizesOutput() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MetadataCoverTests-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let oversized = makeGradientIllustrationImage(width: 2400, height: 3200)
        let written = try MangaMetadataService.writeCoverImage(oversized, documentsDirectory: tempRoot)

        #expect(written.aidokuURLString.hasPrefix("aidoku-image:///Covers/"))
        #expect(FileManager.default.fileExists(atPath: written.fileURL.path))
        let savedData = try Data(contentsOf: written.fileURL)
        let decoded = try #require(decodeCGImage(from: savedData))
        #expect(max(decoded.width, decoded.height) == 1600)
        #expect(abs(decoded.width - 1200) <= 1)
        #expect(written.aidokuURLString.hasSuffix(".\(written.fileURL.pathExtension)"))
    }
}

private extension CoverOptimizationTests {
    func makeOpaqueTestImage(width: Int, height: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    func makeGradientIllustrationImage(width: Int, height: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { context in
            let cgContext = context.cgContext
            let colors = [
                UIColor(red: 0.14, green: 0.22, blue: 0.48, alpha: 1).cgColor,
                UIColor(red: 0.86, green: 0.42, blue: 0.31, alpha: 1).cgColor,
                UIColor(red: 0.96, green: 0.85, blue: 0.56, alpha: 1).cgColor
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0, 0.55, 1]
            ) {
                cgContext.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: width, y: height),
                    options: []
                )
            }
            for step in 0..<8 {
                let inset = CGFloat(step * 48)
                UIColor(
                    red: 0.1 + CGFloat(step) * 0.1,
                    green: 0.25,
                    blue: 0.9 - CGFloat(step) * 0.08,
                    alpha: 0.45
                ).setFill()
                cgContext.fillEllipse(
                    in: CGRect(
                        x: inset,
                        y: inset * 1.3,
                        width: CGFloat(width) * 0.65,
                        height: CGFloat(width) * 0.65
                    )
                )
            }
        }
        return UIImage(cgImage: image.cgImage!, scale: 1, orientation: .up)
    }

    func makeTranslucentTestImage(width: Int, height: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.image { context in
            UIColor.systemPink.withAlphaComponent(0.5).setFill()
            context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        }
    }

    func decodeCGImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    func imageSourceUTI(from data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceGetType(source) as String?
    }

    func imageProperties(from data: Data) -> [String: Any]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
    }

    func makeJPEGDataWithExifAndGPS(cgImage: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        )
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Canon",
                kCGImagePropertyTIFFModel: "EOS",
                kCGImagePropertyTIFFSoftware: "Scanner"
            ],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "secret-comment"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 35.6762]
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
