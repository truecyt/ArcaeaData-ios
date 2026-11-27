import ArcaeaCore
import SwiftUI
import UIKit

@MainActor
struct OcrRegionOverlayRepresentable: UIViewRepresentable {
    let image: UIImage
    let imported: OcrImportedImage
    @Binding var boxes: [OcrRegionKind: OcrRegionBox]
    @Binding var selected: OcrRegionKind
    @Binding var zoom: Float
    let resetID: Int
    var onWindowChanged: (UIWindow?) -> Void

    func makeUIView(context: Context) -> OcrRegionOverlayView {
        let view = OcrRegionOverlayView()
        applyCallbacks(to: view)
        return view
    }

    func updateUIView(_ view: OcrRegionOverlayView, context: Context) {
        applyCallbacks(to: view)
        view.configure(image: image, imageID: imported.fileURL, pixelWidth: imported.pixelWidth,
                       pixelHeight: imported.pixelHeight, boxes: boxes, selected: selected, resetID: resetID)
    }

    private func applyCallbacks(to view: OcrRegionOverlayView) {
        view.onBoxesChanged = { boxes = $0 }
        view.onSelectedChanged = { selected = $0 }
        view.onZoomChanged = { value in
            DispatchQueue.main.async { zoom = value }
        }
        view.onWindowChanged = onWindowChanged
    }
}
