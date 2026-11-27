import SwiftUI
import UIKit

@MainActor
struct ShareSheetButton: UIViewRepresentable {
    let fileURL: URL
    var report: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIButton {
        var config = UIButton.Configuration.tinted()
        config.title = "分享 PNG"
        config.image = UIImage(systemName: "square.and.arrow.up")
        config.imagePadding = 6
        let button = UIButton(configuration: config)
        button.addTarget(context.coordinator, action: #selector(Coordinator.share(_:)), for: .touchUpInside)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) { context.coordinator.parent = self }

    @MainActor
    final class Coordinator: NSObject {
        var parent: ShareSheetButton

        init(_ parent: ShareSheetButton) { self.parent = parent }

        @objc func share(_ sender: UIButton) {
            guard let window = sender.window, var presenter = window.rootViewController else {
                return parent.report("无法打开当前窗口的分享菜单。")
            }
            while let presented = presenter.presentedViewController { presenter = presented }
            guard !(presenter is UIActivityViewController) else { return }
            let sheet = UIActivityViewController(activityItems: [parent.fileURL], applicationActivities: nil)
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = sender
                popover.sourceRect = sender.bounds
            }
            sheet.completionWithItemsHandler = { [weak self] _, completed, _, error in
                Task { @MainActor in
                    if let error { self?.parent.report("分享失败。\(error.localizedDescription)") }
                    else if completed { self?.parent.report("海报已分享。") }
                }
            }
            presenter.present(sheet, animated: true)
        }
    }
}
