import ArcaeaCore
import SwiftUI

@MainActor
struct CatalogDataSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("曲库") {
                    switch store.catalogState {
                    case .ready:
                        LabeledContent("来源", value: store.snapshot.synced ? "已同步远端" : "内置曲库")
                        LabeledContent("曲库版本", value: store.snapshot.version)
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

                Section("离线曲绘") {
                    if store.isCancellingPrecache {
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
                        if progress.failed > 0 { Text("\(progress.failed) 张未能缓存，可再次预缓存重试。") }
                        if progress.cancelled { Text("已取消预缓存。") }
                    }
                }
                .listRowBackground(Ink.color(Ink.surface))
            }
            .scrollContentBackground(.hidden)
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .navigationTitle("数据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}
