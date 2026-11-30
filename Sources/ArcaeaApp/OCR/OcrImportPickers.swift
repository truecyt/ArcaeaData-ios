import ArcaeaCore
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct OcrImportView: View {
    @ObservedObject var coordinator: OcrFlowCoordinator

    var body: some View {
        NavigationStack {
            List {
                if let batch = coordinator.batch {
                    Section {
                        Text(batch.status == .saved ? "上一批成绩已保存" : "未完成批次 · \(batch.items.count) 张")
                        Button("查看批次清单") { coordinator.showsBatchList = true }
                    }
                }
                Section {
                    Button {
                        coordinator.importPicker = .photos
                    } label: {
                        Label("从相册选择", systemImage: "photo.on.rectangle")
                    }
                    Button {
                        coordinator.importPicker = .camera
                    } label: {
                        Label("拍摄结算图", systemImage: "camera")
                    }
                    .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
                    Button(action: coordinator.importClipboard) {
                        Label("从剪贴板导入图片", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        coordinator.showsFileImporter = true
                    } label: {
                        Label("从文件导入", systemImage: "folder")
                    }
                } footer: {
                    Text("相册、文件和拖入支持批量导入。每批最多 20 张，每张 16 MiB，原图与识别图片合计 96 MiB。图片须在 2400 万像素及单边 16384 像素以内。相机和剪贴板可直接校对单张。")
                }
                .disabled(coordinator.isImporting || coordinator.isBatchBusy || coordinator.batch?.status == .submitting)
                .listRowBackground(Ink.color(Ink.surface))
                if coordinator.isImporting {
                    ProgressView("正在准备图片…")
                        .listRowBackground(Ink.color(Ink.surface))
                }
            }
            .scrollContentBackground(.hidden)
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .navigationTitle("导入结算图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: coordinator.finish)
                        .disabled(coordinator.isImporting || coordinator.isBatchBusy)
                }
            }
        }
    }
}

@MainActor
struct OcrPhotoPicker: UIViewControllerRepresentable {
    var selectionLimit: Int
    var onProviders: ([NSItemProvider]) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = selectionLimit
        configuration.selection = .ordered
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var parent: OcrPhotoPicker
        init(parent: OcrPhotoPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !results.isEmpty else {
                parent.onCancel()
                return
            }
            parent.onProviders(results.map(\.itemProvider))
        }
    }
}

@MainActor
struct OcrCameraPicker: UIViewControllerRepresentable {
    var onImage: (UIImage) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var parent: OcrCameraPicker
        init(parent: OcrCameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard let image = info[.originalImage] as? UIImage else {
                parent.onCancel()
                return
            }
            parent.onImage(image)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.onCancel() }
    }
}
