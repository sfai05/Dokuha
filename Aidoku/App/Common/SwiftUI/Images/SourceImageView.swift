//
//  SourceImageView.swift
//  Aidoku
//
//  Created by Skitty on 4/26/25.
//

import AidokuRunner
import Nuke
import NukeUI
import SwiftUI

struct SourceImageView: View {
    var source: AidokuRunner.Source?

    let imageUrl: String
    var width: CGFloat?
    var height: CGFloat?
    var downsampleWidth: CGFloat?
    var contentMode: ContentMode = .fill
    var placeholder = "MangaPlaceholder"

    @State private var imageRequest: ImageRequest?
    // Fork: Track the source and URL key that produced imageRequest to avoid reloading on re-appear
    @State private var loadedImageKey: String?

    private var imageTaskId: String {
        "\(source?.key ?? "")|\(imageUrl)"
    }

    private var processors: [ImageProcessing] {
        var processors: [ImageProcessing] = []
        if let downsampleWidth {
            processors.append(DownsampleProcessor(width: downsampleWidth))
        }
        if let source, source.features.processesCovers {
            processors.append(CoverInterceptorProcessor(source: source))
        }
        return processors
    }

    var body: some View {
        LazyImage(
            request: imageRequest,
            transaction: .init(animation: .default)
        ) { state in
            if state.imageContainer?.type == .gif, let data = state.imageContainer?.data {
                GIFImage(
                    data: data,
                    contentMode: contentMode
                )
                    .frame(width: width, height: height)
                    .id(state.image != nil ? imageUrl : "placeholder") // ensures only opacity is animated
            } else {
                let result = if let image = state.image {
                    image
                } else {
                    Image(placeholder)
                }
                result
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .frame(width: width, height: height)
                    .id(state.image != nil ? imageUrl : "placeholder") // ensures only opacity is animated
            }
        }
        .processors(processors)
        // Fork: Isolate cover interceptors and cancel image request preparation cleanly on disappear
        .pipeline(ImagePipeline.coverPipeline(for: source))
        .task(id: imageTaskId) {
            let taskKey = imageTaskId
            if loadedImageKey == taskKey && imageRequest != nil {
                return
            }
            imageRequest = nil
            await loadImageRequest(url: imageUrl, taskKey: taskKey)
        }
    }

    func loadImageRequest(url: String, taskKey: String) async {
        let resolvedUrl = URL(string: url)
        let request: ImageRequest
        if let fileUrl = resolvedUrl?.toAidokuFileUrl() {
            request = ImageRequest(url: fileUrl)
        } else if let source, let resolvedUrl, !resolvedUrl.isFileURL {
            request = ImageRequest(
                urlRequest: await source.getModifiedImageRequest(url: resolvedUrl, context: nil),
                userInfo: [.processesKey: source.features.processesCovers]
            )
        } else {
            request = ImageRequest(url: resolvedUrl)
        }
        guard !Task.isCancelled else { return }
        loadedImageKey = taskKey
        imageRequest = request
    }
}
