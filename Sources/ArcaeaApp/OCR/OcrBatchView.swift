import ArcaeaCore
import SwiftUI

@MainActor
struct OcrBatchView: View {
    @ObservedObject var coordinator: OcrFlowCoordinator
    let batch: OcrBatch
    @State private var confirmsDiscard = false
    @State private var confirmsSave = false

    private var confirmed: [OcrBatchItem] { batch.items.filter { $0.status == .confirmed } }
    private var canConfirm: Bool {
        !batch.items.isEmpty && batch.items.allSatisfy { $0.status == .confirmed || $0.status == .skipped }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(summary)
                    Text("\(batch.items.count) / 20 张 · \(ByteCountFormatter.string(fromByteCount: Int64(batch.totalBytes), countStyle: .binary)) / 96 MiB")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if coordinator.isBatchBusy || coordinator.isImporting { ProgressView("正在保存或读取，请稍候…") }
                }
                ForEach(Array(batch.items.enumerated()), id: \.element.id) { index, item in
                    Section("第 \(index + 1) 张") {
                        Text(item.fileName)
                        Text(item.status.label).foregroundStyle(.secondary)
                        if let record = item.confirmedRecord {
                            Text("谱面 #\(record.chartID) · \(formattedScore(record.score))")
                        }
                        if let error = item.error { Text(error).font(.footnote).foregroundStyle(.orange) }
                        if coordinator.batchEditable, item.duplicateOf == nil {
                            Button(item.draft == nil ? "框选或校对" : "继续校对草稿") {
                                coordinator.runBatchAction { try await coordinator.openBatchItem(item.id) }
                            }
                            Button("重试识别") {
                                coordinator.runBatchAction {
                                    try await coordinator.changeBatchItem(item.id, action: "retry")
                                    try await coordinator.openBatchItem(item.id)
                                }
                            }
                            Button("重选相同原图") {
                                coordinator.restoreBatchItemID = item.id
                                coordinator.showsFileImporter = true
                            }
                            Button("跳过本张") {
                                coordinator.runBatchAction { try await coordinator.changeBatchItem(item.id, action: "skip") }
                            }
                            Button("移除本张", role: .destructive) {
                                coordinator.runBatchAction { try await coordinator.changeBatchItem(item.id, action: "remove") }
                            }
                        }
                    }
                }
                if coordinator.batchEditable {
                    Section {
                        Button("追加图片") { coordinator.showsBatchList = false }
                            .disabled(batch.items.count >= 20)
                        if let next = batch.items.first(where: { $0.status == .ready || $0.status == .review }) {
                            Button("开始逐张处理") {
                                coordinator.runBatchAction { try await coordinator.openBatchItem(next.id) }
                            }
                        }
                        Button("核对并统一保存") { confirmsSave = true }.disabled(!canConfirm)
                        Button("暂停并关闭") {
                            coordinator.runBatchAction { try await coordinator.pauseBatch(dismiss: true) }
                        }
                        Button("取消并丢弃批次", role: .destructive) { confirmsDiscard = true }
                    }
                } else if batch.status == .submitting {
                    Section {
                        Text("提交内容已冻结。可重试保存，或在核对数据库凭据后返回校对。")
                        Button("重试统一保存") { coordinator.runBatchAction { try await coordinator.confirmBatch() } }
                        Button("返回校对") { coordinator.runBatchAction { try await coordinator.resumeBatchReview() } }
                    }
                } else {
                    Button("导入下一批") { coordinator.showsBatchList = false }
                }
            }
            .disabled(coordinator.isBatchBusy || coordinator.isImporting || coordinator.isExporting)
            .navigationTitle("批量结算图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: coordinator.finish)
                        .disabled(coordinator.isBatchBusy || coordinator.isImporting)
                }
            }
            .alert("丢弃未保存的批次？", isPresented: $confirmsDiscard) {
                Button("保留", role: .cancel) {}
                Button("丢弃批次", role: .destructive) { coordinator.runBatchAction { try await coordinator.cancelBatch() } }
            } message: {
                Text("将删除本批图片与校对草稿。已保存的本机成绩不受影响。")
            }
            .alert("统一保存本批成绩？", isPresented: $confirmsSave) {
                Button("继续校对", role: .cancel) {}
                Button("确认保存") { coordinator.runBatchAction { try await coordinator.confirmBatch() } }
            } message: {
                Text("已确认 \(confirmed.count) 张，涉及 \(Set(confirmed.compactMap { $0.confirmedRecord?.chartID }).count) 张谱面，跳过 \(batch.items.filter { $0.status == .skipped }.count) 张。同谱面取本机与本批最高分。同分保留本机完整判定，缺失时补第一份完整判定，通关优先于未通关和未知。低分不补充高分判定。全部成绩一次写入，并保存可撤销历史。")
            }
        }
    }

    private var summary: String {
        switch batch.status {
        case .paused: return "批次已保存在本机，点击开始后逐张处理。"
        case .running: return "逐张校对后统一保存成绩。"
        case .submitting: return "正在等待核对保存凭据。"
        case .saved: return "本批已完成统一保存。详情、Best 50 与海报已刷新。"
        case .cancelled: return "本批已取消。"
        }
    }
}

private extension OcrBatchItemStatus {
    var label: String {
        switch self {
        case .ready: return "等待开始"
        case .processing: return "正在识别"
        case .review: return "等待校对"
        case .confirmed: return "已确认，等待统一保存"
        case .skipped: return "已跳过"
        case .failed: return "处理失败，可校对、重试或跳过"
        case .saved: return "已保存"
        }
    }
}
