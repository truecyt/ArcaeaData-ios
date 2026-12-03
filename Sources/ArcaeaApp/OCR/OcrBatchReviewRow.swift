import ArcaeaCore
import SwiftUI

enum OcrBatchField: Hashable {
    case score, far, lost, shinyPure, chart, clear

    init(_ issue: OcrReviewIssue) {
        switch issue {
        case .chart, .chartConflict, .ambiguousChart, .notes: self = .chart
        case .shinyPure: self = .shinyPure
        case .clear, .clearConflict: self = .clear
        case .pure: self = .far
        case let .missing(kind), let .conflicting(kind), let .invalidCount(kind):
            switch kind {
            case .title, .difficulty: self = .chart
            case .score: self = .score
            case .far: self = .far
            case .lost: self = .lost
            }
        case .ambiguousNumbers, .formula, .legacy: self = .score
        }
    }
}

struct OcrBatchExpansion {
    let id: UUID
    let editing: Bool
    let field: OcrBatchField?
    let token = UUID()
}

@MainActor
struct OcrBatchReviewRow: View {
    let coordinator: OcrFlowCoordinator
    let batchID: UUID
    let item: OcrBatchItem
    let index: Int
    let review: OcrBatchRowReview
    let charts: OcrBatchChartLabels
    @ObservedObject var drafts: OcrBatchInlineDrafts
    let artwork: OcrBatchArtwork
    let wide: Bool
    let locked: Bool
    @Binding var expanded: OcrBatchExpansion?
    let proxy: ScrollViewProxy
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showingLogs = false

    private var edit: OcrBatchInlineDrafts.Edit { drafts.edit(for: item.id) ?? .init(chartID: review.chartID, draft: review.draft) }
    private var entry: OcrBatchChartLabels.Entry? { edit.chartID.flatMap { charts.entries[$0] } }
    private var selectable: Bool { review.kind == .systemVerified || review.kind == .approved }
    private var editable: Bool { item.duplicateOf == nil && item.status != .saved && item.status != .skipped }
    private var blocksAction: Bool { locked || drafts.hasPending }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(alignment: .top))
            layout {
                thumbnail
                VStack(alignment: .leading, spacing: 3) {
                    Text("第 \(index + 1) 张 · \(status)").font(.caption).foregroundStyle(.secondary)
                    Text(entry?.title ?? review.detectedChart?.title ?? item.fileName).font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(entry?.difficulty ?? review.detectedChart?.difficulty ?? "谱面待识别").font(.subheadline)
                }
                if item.status != .saved, coordinator.batchEditable, item.duplicateOf == nil {
                    options.disabled(blocksAction)
                }
            }
            if review.kind != .waiting && review.kind != .skipped {
                let draft = edit.draft
                let score = Int(draft.score).map(formattedScore) ?? text(draft.score)
                Text("分数 \(score) · FAR \(text(draft.far)) · LOST \(text(draft.lost))")
                    .font(.subheadline.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
                ClearBadge(type: draft.clearStatus == .automatic ? (try? draft.validatedPlay().clearType) ?? .unknown : draft.clearStatus.type)
            }
            if let error = item.error { Text(error).font(.footnote).foregroundStyle(.orange) }
            if drafts.failed(item.id) {
                Button("草稿尚未写入，重试暂存") { drafts.retry(batchID: batchID, item: item, coordinator: coordinator) }
                    .disabled(locked)
                Button("放弃本张未暂存的输入", role: .destructive) { drafts.discardFailed(item.id) }.disabled(locked)
            }
            if editable && coordinator.batchEditable && coordinator.batchProgress == nil {
                if review.kind == .needsCorrection {
                    ForEach(review.issues, id: \.self) { issue in
                        Button { open(editing: true, field: OcrBatchField(issue)) } label: {
                            Label(issue.description, systemImage: "exclamationmark.circle")
                                .multilineTextAlignment(.leading).font(.subheadline)
                        }
                        .disabled(locked)
                    }
                }
                actions
                if let expansion = expanded, expansion.id == item.id {
                    OcrBatchInlineInspector(coordinator: coordinator, batchID: batchID, item: item, review: review,
                        charts: charts, drafts: drafts, artwork: artwork, wide: wide, locked: locked,
                        expansion: expansion, proxy: proxy, changeMode: { open(editing: true) }, close: { expanded = nil })
                }
            }
            if showingLogs && !item.diagnostics.isEmpty {
                Text(item.diagnostics).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
    }

    private func text(_ value: String) -> String { value.isEmpty ? "待填写" : value }

    private var status: String {
        if drafts.edit(for: item.id) != nil { return drafts.failed(item.id) ? "草稿待暂存" : "正在暂存校对" }
        switch review.kind {
        case .waiting: return item.status == .processing ? "正在识别" : "等待识别"
        case .systemVerified: return review.isSelected ? "已核验 · 已勾选" : "已核验"
        case .needsApproval: return "证据偏弱，待对照原图"
        case .needsCorrection: return "待校对"
        case .approved: return review.isSelected ? "人工已确认 · 已勾选" : "人工已确认"
        case .failed: return "识别失败"
        case .skipped: return item.duplicateOf == nil ? "已跳过" : "重复图片 · 已跳过"
        case .saved: return "已保存"
        }
    }

    @ViewBuilder private var actions: some View {
        if selectable {
            Button {
                coordinator.runBatchAction { try await coordinator.selectBatchRow(batchID: batchID, item: item, selected: !review.isSelected) }
            } label: {
                Label(review.isSelected ? "取消勾选" : "勾选本张", systemImage: review.isSelected ? "checkmark.square.fill" : "square")
            }
            .disabled(blocksAction)
        }
        if expanded?.id == item.id {
            Button("收起原图与校对") { expanded = nil }.disabled(locked)
        } else if review.kind == .needsApproval {
            Button("对照原图") { open(editing: false) }.buttonStyle(.bordered).disabled(locked)
        } else if review.kind != .waiting {
            Button(review.kind == .needsCorrection || review.kind == .failed ? "展开原图与校对" : "查看原图与读数") {
                open(editing: review.kind == .needsCorrection || review.kind == .failed)
            }.disabled(locked)
        }
    }

    private func open(editing: Bool, field: OcrBatchField? = nil) {
        expanded = OcrBatchExpansion(id: item.id, editing: editing, field: field)
    }

    private var thumbnail: some View {
        OcrBatchPicture(coordinator: coordinator, artwork: artwork, batchID: batchID, item: item, thumbnail: true) { image in
            Image(uiImage: image).resizable().scaledToFit()
        } placeholder: { _ in Image(systemName: "photo").foregroundStyle(.secondary) }
        .id(item.imagePath)
        .frame(width: 68, height: 48)
        .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 5))
        .accessibilityHidden(true)
    }

    private var options: some View {
        Menu {
            if editable {
                Button("手动校对") { open(editing: true) }
                Button("调整五个识别框") {
                    coordinator.runBatchAction { try await coordinator.openBatchItem(item.id, returningToOverview: true) }
                }
            }
            Button("仅重新识别本张") {
                expanded = nil
                coordinator.startBatchRecognition(batchID: batchID, retry: item)
            }
            Button("重选相同原图") {
                coordinator.restoreBatchItemID = item.id
                coordinator.showsFileImporter = true
            }
            if !item.diagnostics.isEmpty { Button(showingLogs ? "收起日志" : "诊断日志") { showingLogs.toggle() } }
            if editable {
                Button("跳过本张") { coordinator.runBatchAction { try await coordinator.changeBatchItem(item.id, action: "skip") } }
            }
            Button("移除本张", role: .destructive) { coordinator.runBatchAction { try await coordinator.changeBatchItem(item.id, action: "remove") } }
        } label: {
            Label("第 \(index + 1) 张操作", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
        }
    }
}
