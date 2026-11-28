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
                    Text("在游戏分享菜单中点复制，再回到这里从剪贴板导入。也支持相册、相机和文件中的单张 16 MB 以内图片。导入后可调整曲名、等级、分数、Far 和 Lost 五个识别区域。")
                }
                .disabled(coordinator.isImporting)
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
                    Button("取消", action: coordinator.finish)
                }
            }
        }
    }
}

@MainActor
struct OcrPhotoPicker: UIViewControllerRepresentable {
    var onReadStarted: () -> Void
    var onResult: (Result<(Data, String), Error>) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = 1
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
            guard let provider = results.first?.itemProvider else {
                parent.onCancel()
                return
            }
            let completion = parent.onResult
            parent.onReadStarted()
            let type = provider.registeredTypeIdentifiers.first { identifier in
                UTType(identifier)?.conforms(to: .image) == true
            } ?? UTType.image.identifier
            let suggestedName = provider.suggestedName
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                let result: Result<(Data, String), Error>
                do {
                    if let error { throw error }
                    guard let url else { throw OcrImageNormalizer.ImportError.invalidImage }
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    guard let size, size <= OcrImageNormalizer.maxBytes else {
                        throw OcrImageNormalizer.ImportError.fileTooLarge
                    }
                    let data = try Data(contentsOf: url)
                    guard data.count <= OcrImageNormalizer.maxBytes else {
                        throw OcrImageNormalizer.ImportError.fileTooLarge
                    }
                    result = .success((data, suggestedName ?? url.lastPathComponent))
                } catch {
                    result = .failure(error)
                }
                Task { @MainActor in completion(result) }
            }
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
