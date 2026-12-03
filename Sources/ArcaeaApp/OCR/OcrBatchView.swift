import ArcaeaCore
import SwiftUI

@MainActor
final class OcrBatchChartLabels: ObservableObject {
    struct Entry {
        let title: String
        let difficulty: String
        let notes: Int
    }

    let entries: [Int: Entry]

    init(_ songs: [Song]) {
        entries = Dictionary(uniqueKeysWithValues: songs.flatMap { song in
            song.charts.map { chart in
                (chart.id, Entry(title: chart.displayTitle(in: song), difficulty: chart.difficultyLabel, notes: chart.notes))
            }
        })
    }
}

@MainActor
struct OcrBatchView: View {
    @ObservedObject var coordinator: OcrFlowCoordinator
    let batch: OcrBatch
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var drafts = OcrBatchInlineDrafts()
    @StateObject private var charts: OcrBatchChartLabels
    @State private var artwork = OcrBatchArtwork()
    @State private var expanded: OcrBatchExpansion?
    @State private var confirmsDiscard = false

    init(coordinator: OcrFlowCoordinator, batch: OcrBatch) {
        self.coordinator = coordinator
        self.batch = batch
        _charts = StateObject(wrappedValue: OcrBatchChartLabels(coordinator.sessionSnapshot.songs))
    }

    private var busy: Bool { coordinator.isBatchBusy || coordinator.isImporting || coordinator.isExporting }
    private var reviewLocked: Bool { busy || coordinator.batchProgress != nil || !coordinator.batchEditable }
    private var selected: [OcrBatchItem] { batch.items.filter { drafts.edit(for: $0.id) == nil && coordinator.batchReview($0).isSelected } }
    private var canStart: Bool {
        coordinator.batchQueueNeedsRetry || batch.items.contains { $0.status == .ready && $0.draftJSON == nil && $0.readingJSON == nil }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            controls
                            ForEach(Array((batch.status == .cancelled ? [] : batch.items).enumerated()), id: \.element.id) { index, item in
                                OcrBatchReviewRow(coordinator: coordinator, batchID: batch.id, item: item, index: index,
                                    review: coordinator.batchReview(item), charts: charts, drafts: drafts, artwork: artwork,
                                    wide: geometry.size.width >= 760 && !typeSize.isAccessibilitySize,
                                    locked: reviewLocked, expanded: $expanded, proxy: proxy)
                                    .padding(12)
                                    .background(Ink.color(Ink.surface), in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                        .padding()
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .navigationTitle("批量结算图")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if coordinator.batchEditable {
                    let rows = selected
                    Button("保存所选 \(rows.count) 张") {
                        coordinator.runBatchAction {
                            try await coordinator.saveBatchSelection(batchID: batch.id, items: rows)
                            if rows.contains(where: { $0.id == expanded?.id }) { expanded = nil }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(rows.isEmpty || reviewLocked || drafts.hasPending)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(.regularMaterial)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { drafts.closeOverview(batchID: batch.id, coordinator: coordinator) }
                    .disabled(busy || (coordinator.batchEditable && drafts.hasFailure))
                }
                if coordinator.batchEditable {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button("追加图片") { coordinator.showsBatchList = false }
                                .disabled(reviewLocked || drafts.hasPending || batch.items.count >= 20)
                            Button("取消并丢弃批次", role: .destructive) { confirmsDiscard = true }
                        } label: { Label("批次操作", systemImage: "ellipsis.circle") }
                        .disabled(busy)
                    }
                }
            }
            .alert("丢弃未保存的批次？", isPresented: $confirmsDiscard) {
                Button("保留", role: .cancel) {}
                Button("丢弃批次", role: .destructive) { coordinator.runBatchAction { try await coordinator.cancelBatch() } }
            } message: { Text("本批图片与校对草稿将删除。已保存的本机成绩会保留。") }
        }
    }

    @ViewBuilder private var controls: some View {
        if let progress = coordinator.batchProgress {
            if let current = batch.items.firstIndex(where: { $0.id == progress.itemID }) {
                Text("正在识别第 \(current + 1) 张 · 共 \(batch.items.count) 张").font(.headline)
            }
            ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total)))
            Text("本次已处理 \(progress.completed) / \(progress.total) 张 · \(progress.stage)").font(.subheadline)
            Button("暂停识别") { coordinator.runBatchAction { try await coordinator.pauseBatch(dismiss: false) } }
                .buttonStyle(.bordered)
                .disabled(busy)
        } else if coordinator.batchEditable {
            Text("\(batch.items.count) / 20 张 · \(ByteCountFormatter.string(fromByteCount: Int64(batch.totalBytes), countStyle: .binary)) / 96 MiB")
                .font(.subheadline).foregroundStyle(.secondary)
            if canStart {
                Button(batch.items.contains(where: { $0.status == .review || $0.status == .confirmed || $0.status == .saved || $0.status == .failed }) || coordinator.batchQueueNeedsRetry ? "继续识别" : "开始识别") {
                    expanded = nil
                    coordinator.startBatchRecognition(batchID: batch.id)
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy || drafts.hasPending)
            }
            if batch.items.contains(where: { coordinator.batchReview($0).canBulkSelect }) {
                Button("勾选尚未处理的已核验结果") {
                    coordinator.runBatchAction { try await coordinator.selectVerifiedBatchRows(batchID: batch.id, items: batch.items) }
                }
                .buttonStyle(.bordered)
                .disabled(busy || drafts.hasPending)
            }
            if busy { ProgressView("正在读取或保存…") }
            Text("同谱面分别保留最高分和最佳通关那局。成绩有变化时记录一次可撤销历史，其余图片可继续校对。")
                .font(.footnote).foregroundStyle(.secondary)
        } else if batch.status == .submitting {
            Text("上次保存尚待核对。可重试已冻结的选择，或返回校对。")
            Button("重试保存所选") { coordinator.runBatchAction { try await coordinator.confirmBatch() } }.disabled(busy)
            Button("返回校对") { coordinator.runBatchAction { try await coordinator.resumeBatchReview() } }.disabled(busy)
        } else {
            Text(batch.status == .saved ? "本批已完成" : "本批已取消").font(.headline)
            Button("导入下一批") { coordinator.showsBatchList = false }
        }
    }
}
