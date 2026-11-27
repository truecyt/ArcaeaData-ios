import ArcaeaCore
import SwiftUI

struct CoverThumbnailView: View {
    let title: String
    let pack: String
    let url: String?
    let cache: CoverImageCache
    let size: CGFloat

    @State private var loaded: (url: String, image: CGImage)?

    var body: some View {
        ZStack {
            if let loaded, loaded.url == url {
                Image(decorative: loaded.image, scale: 1, orientation: .up)
                    .resizable()
                    .scaledToFill()
            } else {
                Canvas { context, size in
                    context.withCGContext {
                        ArtworkPlaceholder.draw(in: $0, bounds: CGRect(origin: .zero, size: size), title: title, pack: pack)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
        .task(id: url) {
            guard let url, loaded?.url != url else { return }
            let image = await cache.loadCGImage(for: url)
            guard !Task.isCancelled, let image else { return }
            loaded = (url, image)
        }
    }
}
