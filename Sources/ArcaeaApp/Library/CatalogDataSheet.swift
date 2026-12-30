import ArcaeaCore
import Foundation
import SwiftUI

@MainActor
struct CatalogDataSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var showsClearConfirmation = false

    var body: some View {
        NavigationStack {
            Form {
                Section("曲库") {
                    switch store.catalogState {
                    case .ready:
                        let songs = store.snapshot.songs
                        let chartCount = songs.reduce(0) { $0 + $1.charts.count }
                        LabeledContent("来源", value: store.snapshot.synced ? "已同步远端" : "内置曲库")
                        LabeledContent("曲库版本", value: store.snapshot.version)
                        LabeledContent("曲目 / 谱面", value: "\(songs.count) 首 / \(chartCount) 张")
                    case .loading:
                        ProgressView("正在读取曲库…")
                    case let .failed(message):
                        Text(message).foregroundStyle(Ink.color(Ink.dangerText))
                    }
                    LabeledContent("上次成功检查", value: store.lastCatalogCheck?.formatted(date: .abbreviated, time: .shortened) ?? "无成功记录")
                    Button("检查曲库更新") { Task { await store.checkCatalogUpdate() } }
                        .disabled(store.isCheckingCatalog || store.catalogState == .loading)
                    if store.isCheckingCatalog { ProgressView("正在检查…") }
                    if let message = store.catalogUpdateMessage { Text(message) }
                }
                .listRowBackground(Ink.color(Ink.surface))

                offlineCovers
            }
            .scrollContentBackground(.hidden)
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .navigationTitle("数据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .task { await store.refreshCoverCacheStats() }
    }

    private var offlineCovers: some View {
        let stats = store.coverCacheStats
        let formattedBytes = ByteCountFormatter.string(fromByteCount: stats.totalBytes, countStyle: .file)
        return Section("离线曲绘") {
            LabeledContent("已缓存曲绘", value: "\(stats.fileCount) 张（\(formattedBytes)）")
            if store.isClearingCoverCache {
                ProgressView("正在清理曲绘缓存…")
            } else if store.isCancellingPrecache {
                ProgressView("正在取消预缓存…")
            } else if store.isPrecaching {
                Button("取消", role: .cancel, action: store.cancelCoverPrecache)
            } else {
                Button("预缓存全部曲绘", action: store.startCoverPrecache)
                    .disabled(store.catalogState != .ready)
            }
            if let progress = store.precacheProgress {
                ProgressView(value: Double(progress.done), total: Double(max(1, progress.total))) {
                    Text("已处理 \(progress.done) / \(progress.total) 张（新下载 \(progress.downloaded) 张）")
                }
                if progress.cancelled { Text("已取消预缓存。") }
                if !progress.failedURLs.isEmpty {
                    if store.isPrecaching {
                        Text("\(progress.failed) 张未能缓存。")
                    } else if !store.isClearingCoverCache {
                        Button("仅重试失败的 \(progress.failed) 张", action: store.retryFailedCoverPrecache)
                    }
                }
            }
            Button("清理曲绘缓存", role: .destructive) { showsClearConfirmation = true }
                .disabled(store.isPrecaching || store.isClearingCoverCache || stats.fileCount == 0)
                .confirmationDialog("确认清理曲绘缓存？", isPresented: $showsClearConfirmation, titleVisibility: .visible) {
                    Button("清理曲绘缓存", role: .destructive) {
                        Task { await store.clearCoverCache() }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("清理后，再次查看曲绘时需要联网下载。")
                }
            if let message = store.coverCacheError {
                Text(message).foregroundStyle(Ink.color(Ink.dangerText))
            }
        }
        .listRowBackground(Ink.color(Ink.surface))
    }
}
