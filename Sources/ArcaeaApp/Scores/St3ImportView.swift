import ArcaeaCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct St3ImportView: View {
    @EnvironmentObject private var store: AppStore
    @State private var showsPicker = false
    @State private var preview: St3ImportPreview?
    @State private var catalogVersion: String?
    @State private var reader: Task<Void, Never>?
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        List {
            Section {
                Button(preview == nil ? "选择 st3 文件" : "重新选择文件") { showsPicker = true }
                    .disabled(reader != nil || saving)
                if reader != nil { ProgressView("正在读取并匹配谱面…") }
                if let message { Text(message) }
            } footer: {
                Text("选择游戏导出的本地 SQLite 文件，支持无后缀的 st3。文件上限为 64 MiB。")
            }
            if let preview {
                Section("文件预览") {
                    LabeledContent("scores 记录", value: String(preview.report.scoreCount))
                    LabeledContent("cleartypes 记录", value: String(preview.report.clearCount))
                    LabeledContent("已匹配且可导入", value: String(preview.report.scores.count + preview.report.clears.count - preview.rejectedScoreCount))
                    LabeledContent("未匹配记录", value: String(preview.report.unmatchedCount))
                    LabeledContent("异常记录", value: String(preview.report.invalidCount + preview.rejectedScoreCount))
                }
                Section {
                    LabeledContent("将新增", value: "\(preview.summary.added) 张谱面")
                    LabeledContent("将提升或补全", value: "\(preview.summary.modified) 张谱面")
                    LabeledContent("已有相同或更好纪录", value: "\(preview.skippedChartCount) 张谱面")
                } header: { Text("合并到本机") } footer: {
                    Text("同一谱面的最高分和历史最佳通关分别择优。仅有历史通关时，该局显示为分数未知。")
                }
                if !preview.issues.isEmpty {
                    Section("导入提示（最多 50 条）") {
                        ForEach(Array(preview.issues.enumerated()), id: \.offset) { item in Text(item.element) }
                    }
                }
                Section {
                    Button("确认导入") { commit(preview) }
                        .disabled(saving || preview.summary.added + preview.summary.modified == 0)
                    if saving { ProgressView("正在保存…") }
                } footer: { Text("导入后可在「历史与备份」撤销本次变更。") }
            }
        }
        .navigationTitle("导入 st3")
        .fileImporter(isPresented: $showsPicker, allowedContentTypes: [.data, .item]) { result in
            switch result {
            case let .success(url): read(url)
            case let .failure(error):
                if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription }
            }
        }
        .onDisappear { reader?.cancel() }
    }

    private func read(_ url: URL) {
        preview = nil
        message = nil
        catalogVersion = store.snapshot.version
        reader = Task {
            defer { reader = nil }
            do {
                let result = try await store.previewSt3Import(fileURL: url)
                try Task.checkCancellation()
                preview = result
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    private func commit(_ result: St3ImportPreview) {
        guard !saving else { return }
        guard catalogVersion == store.snapshot.version else {
            preview = nil
            message = "曲库已更新，请重新选择文件并核对预览。"
            return
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.commitSt3Import(result)
                message = "已新增 \(result.summary.added) 张、更新 \(result.summary.modified) 张谱面的纪录。"
            } catch ScoreStore.StoreError.stalePreview {
                message = "本地成绩已变化，请重新选择文件并核对预览。"
            } catch { message = error.localizedDescription }
            preview = nil
        }
    }
}
