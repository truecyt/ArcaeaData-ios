import ArcaeaCore
import SwiftUI
import UIKit

actor OcrBatchArtwork {
    private let thumbnails = NSCache<NSURL, CGImage>()

    init() { thumbnails.countLimit = 20 }

    func image(at url: URL, thumbnail: Bool) throws -> CGImage {
        try Task.checkCancellation()
        if thumbnail, let cached = thumbnails.object(forKey: url as NSURL) { return cached }
        guard let image = OcrImageNormalizer().decodeDisplayCGImage(from: url, maxEdge: thumbnail ? 192 : 2400) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try Task.checkCancellation()
        if thumbnail { thumbnails.setObject(image, forKey: url as NSURL) }
        return image
    }
}

@MainActor
struct OcrBatchPicture<Loaded: View, Placeholder: View>: View {
    let coordinator: OcrFlowCoordinator
    let artwork: OcrBatchArtwork
    let batchID: UUID
    let item: OcrBatchItem
    let thumbnail: Bool
    @ViewBuilder let loaded: (UIImage) -> Loaded
    @ViewBuilder let placeholder: (Bool) -> Placeholder
    @State private var picture: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let picture { loaded(picture) }
            else { placeholder(failed) }
        }
        .task(id: item.imagePath) {
            picture = nil
            failed = false
            do {
                let url = try await coordinator.batchImageURL(batchID: batchID, itemID: item.id)
                let image = try await artwork.image(at: url, thumbnail: thumbnail)
                try Task.checkCancellation()
                picture = UIImage(cgImage: image)
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
