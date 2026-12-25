import ArcaeaCore
import Photos
import SwiftUI
import UIKit

@MainActor
struct Best50PreviewSheet: View {
    let friendID: String
    @Binding var hideFriendID: Bool

    private struct Request: Equatable {
        let friendID: String
        let hideFriendID: Bool
        let attempt: Int
    }

    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var poster: (request: Request, image: UIImage, file: URL)?
    @State private var generationError: String?
    @State private var attempt = 0
    @State private var isSaving = false
    @State private var status: String?

    var body: some View {
        let request = Request(friendID: friendID, hideFriendID: hideFriendID, attempt: attempt)
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Toggle("分享时隐藏好友 ID", isOn: $hideFriendID)
                        .disabled(isSaving)
                    if let poster, poster.request == request {
                        Image(uiImage: poster.image)
                            .resizable()
                            .scaledToFit()
                            .accessibilityLabel("Best 50 海报，2200 × 1814 像素")
                        Button(isSaving ? "正在保存…" : "保存相册") { Task { await save(poster.file) } }
                            .buttonStyle(.borderedProminent)
                            .disabled(isSaving)
                        ShareSheetButton(fileURL: poster.file) { status = $0 }
                            .frame(minHeight: 44)
                        if let status { Text(status).font(.subheadline) }
                    } else if let generationError {
                        Text(generationError).foregroundStyle(Ink.color(Ink.dangerText))
                        Button("重新生成") { attempt += 1 }
                    } else {
                        ProgressView("正在生成海报…")
                    }
                }
                .padding()
                .frame(maxWidth: .infinity)
            }
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .navigationTitle("Best 50 海报")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .task(id: request) {
                poster = nil
                generationError = nil
                status = nil
                do {
                    let file = try await store.generateBest50Image(friendID: request.friendID, hideFriendID: request.hideFriendID)
                    try Task.checkCancellation()
                    guard let image = UIImage(contentsOfFile: file.path) else {
                        generationError = "无法读取生成的 PNG 海报。"
                        return
                    }
                    poster = (request, image, file)
                } catch {
                    if !Task.isCancelled { generationError = error.localizedDescription }
                }
            }
        }
    }

    private func save(_ file: URL) async {
        guard !isSaving else { return }
        isSaving = true
        status = nil
        defer { isSaving = false }
        let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard permission == .authorized || permission == .limited else {
            status = "无法保存，请在系统设置中允许添加照片。"
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file, options: nil)
            }
            status = "海报已保存到相册。"
        } catch {
            status = "保存失败。\(error.localizedDescription)"
        }
    }
}
