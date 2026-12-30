import ArcaeaCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ScoreHistoryView: View {
    @EnvironmentObject private var store: AppStore
    @State private var request: ScoreRestoreRequest?
    @State private var document: ScoreBackupDocument?
    @State private var showsExporter = false
    @State private var showsImporter = false
    @State private var importTask: Task<Void, Never>?
    @State private var message: String?
    @State private var errorMessage: String?

    var body: some View {
        List {
            Section {
                Button(action: exportBackup) {
                    Label("导出本机备份", systemImage: "square.and.arrow.up")
                }
                Button { showsImporter = true } label: {
                    Label("从文件恢复备份", systemImage: "square.and.arrow.down")
                }
                .disabled(importTask != nil)
                if importTask != nil {
                    HStack {
                        ProgressView("正在读取备份…")
                        Spacer()
                        Button("取消") { importTask?.cancel() }
                    }
                }
                if let message { Text(message).foregroundStyle(Ink.color(Ink.muted)) }
            } header: {
                Text("本机备份")
            } footer: {
                Text("JSON 备份保存当前成绩、收藏与目标，最多 8 MiB。恢复前可查看影响，并保存可撤销版本。")
            }
            Section {
                if store.history.isEmpty {
                    Text("暂无历史版本。录分、OCR 保存、删除和恢复前会自动保存版本。")
                        .foregroundStyle(Ink.color(Ink.muted))
                }
                ForEach(store.history) { version in
                    Button { preview(version) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(HistoryRecordPresentation.date(version.createdAt)).font(.headline)
                            Text(HistoryRecordPresentation.source(version.source))
                            Text("原操作\(HistoryRecordPresentation.summary(version.summary))")
                                .font(.subheadline)
                                .foregroundStyle(Ink.color(Ink.muted))
                            Text(version.includesPlans ? "操作前成绩、收藏与目标" : "操作前成绩")
                                .font(.caption)
                                .foregroundStyle(Ink.color(Ink.muted))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("查看当前数据恢复到此版本的变化")
                }
            } header: {
                Text("成绩历史")
            } footer: {
                Text("保留最近 \(ScoreStore.historyLimit) 个操作前版本。恢复时可选择谱面，含计划的版本还可恢复收藏与目标。")
            }
        }
        .navigationTitle("历史与备份")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $request) { request in
            NavigationStack { ScoreRestoreReview(request: request) }
        }
        .fileExporter(isPresented: $showsExporter, document: document, contentType: .json,
                      defaultFilename: "ArcaeaData-backup") { result in
            switch result {
            case .success: message = "本机备份已导出。"
            case let .failure(error): show(error)
            }
            document = nil
        }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            switch result {
            case let .success(urls):
                if let url = urls.first { importBackup(url) }
            case let .failure(error): show(error)
            }
        }
        .alert("无法完成操作", isPresented: hasError) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .onAppear {
            do { try store.refreshLocalState() } catch { show(error) }
        }
        .onDisappear { importTask?.cancel() }
    }

    private var hasError: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    private func preview(_ version: ScoreHistoryVersion) {
        do {
            request = try ScoreRestoreRequest.history(version.id, store: store)
        } catch { show(error) }
    }

    private func exportBackup() {
        do {
            document = try ScoreBackupDocument(data: store.exportBackup())
            showsExporter = true
        } catch { show(error) }
    }

    private func importBackup(_ url: URL) {
        importTask?.cancel()
        importTask = Task {
            defer { importTask = nil }
            do {
                let reader = Task.detached(priority: .userInitiated) {
                    try ScoreBackupDocument.readBounded(from: url)
                }
                let data = try await withTaskCancellationHandler {
                    try await reader.value
                } onCancel: {
                    reader.cancel()
                }
                try Task.checkCancellation()
                request = try ScoreRestoreRequest.backup(data, store: store)
            } catch { show(error) }
        }
    }

    private func show(_ error: Error) {
        if error is CancellationError || (error as NSError).code == NSUserCancelledError { return }
        errorMessage = HistoryRecordPresentation.error(error)
    }
}

struct ScoreRestoreRequest: Identifiable {
    enum Action {
        case history(ScoreRestorePreview)
        case backup(ScoreBackupRestorePreview)
    }

    let id = UUID()
    let action: Action
    let version: ScoreHistoryVersion?
    let currentPlans: [Int: ChartPlan]
    let targetPlans: [Int: ChartPlan]?

    var diff: ScoreHistoryDiff {
        switch action {
        case let .history(preview): return preview.diff
        case let .backup(preview): return preview.diff
        }
    }

    var changedPlanIDs: [Int] {
        switch action {
        case let .history(preview): return preview.changedPlanIDs
        case let .backup(preview): return preview.changedPlanIDs
        }
    }

    var restoresPlans: Bool { targetPlans != nil }
    var hasChanges: Bool { !diff.isEmpty || !changedPlanIDs.isEmpty }

    func b50Impact(songs: [Song], selectedChartIDs: Set<Int>) -> ScoreHistoryB50Impact {
        let before: [Int: LocalScore]
        switch action {
        case let .history(preview): before = preview.currentScores
        case let .backup(preview): before = preview.currentScores
        }
        var after = before
        for record in diff.added where selectedChartIDs.contains(record.chartID) {
            after[record.chartID] = record.localScore
        }
        for change in diff.modified where selectedChartIDs.contains(change.chartID) {
            after[change.chartID] = change.after.localScore
        }
        for record in diff.deleted where selectedChartIDs.contains(record.chartID) {
            after.removeValue(forKey: record.chartID)
        }
        return ScoreHistoryB50Impact.compute(songs: songs, before: before, after: after)
    }

    @MainActor
    static func history(_ id: Int64, store: AppStore) throws -> ScoreRestoreRequest {
        let preview = try store.previewHistoryRestore(historyID: id)
        let detail = try store.historyDetail(id: id)
        return ScoreRestoreRequest(action: .history(preview), version: detail.version, currentPlans: preview.currentPlans,
                                   targetPlans: detail.plans.map { Dictionary(uniqueKeysWithValues: $0.map { ($0.chartID, $0.plan) }) })
    }

    @MainActor
    static func backup(_ data: Data, store: AppStore) throws -> ScoreRestoreRequest {
        let preview = try store.previewBackupRestore(data: data)
        return ScoreRestoreRequest(action: .backup(preview), version: nil, currentPlans: preview.currentPlans,
                                   targetPlans: Dictionary(uniqueKeysWithValues: preview.backup.plans.map { ($0.chartID, $0.plan) }))
    }
}

@MainActor
private struct ScoreRestoreReview: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var request: ScoreRestoreRequest
    @State private var selectedChartIDs: Set<Int>
    @State private var restorePlansOverride: Bool?
    @State private var showsConfirmation = false
    @State private var errorMessage: String?
    @State private var invalidated = false

    init(request: ScoreRestoreRequest) {
        _request = State(initialValue: request)
        _selectedChartIDs = State(initialValue: request.diff.changedChartIDs)
    }

    var body: some View {
        let impact = request.b50Impact(songs: store.snapshot.songs, selectedChartIDs: selectedChartIDs)
        List {
            overview(impact)
            if !request.diff.added.isEmpty {
                Section("新增成绩 \(request.diff.added.count)") {
                    ForEach(request.diff.added, id: \.chartID) { record in
                        chartRow(record.chartID, impact: impact) {
                            recordView(record, title: "恢复后")
                        }
                    }
                }
            }
            if !request.diff.modified.isEmpty {
                Section("修改成绩 \(request.diff.modified.count)") {
                    ForEach(request.diff.modified, id: \.chartID) { change in
                        chartRow(change.chartID, impact: impact) {
                            recordView(change.before, title: "当前")
                            Divider()
                            recordView(change.after, title: "恢复后")
                        }
                    }
                }
            }
            if !request.diff.deleted.isEmpty {
                Section("删除成绩 \(request.diff.deleted.count)") {
                    ForEach(request.diff.deleted, id: \.chartID) { record in
                        chartRow(record.chartID, impact: impact) {
                            recordView(record, title: "选中后删除当前成绩")
                        }
                    }
                }
            }
            if !request.diff.historicalChanges.isEmpty {
                Section("分数未知的历史通关变更") {
                    ForEach(request.diff.historicalChanges, id: \.chartID) { change in
                        chartRow(change.chartID, impact: impact) {
                            Text(chartTitle(change.chartID)).font(.headline)
                            Text("当前：\(change.before?.clearType.displayName ?? "无此记录")")
                            Text("恢复后：\(change.after?.clearType.displayName ?? "无此记录")")
                        }
                    }
                }
            }
            if request.restoresPlans && !request.changedPlanIDs.isEmpty {
                Section(restorePlans ? "收藏与目标变更 \(request.changedPlanIDs.count)" : "收藏与目标（未选）") {
                    ForEach(request.changedPlanIDs, id: \.self) { chartID in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(chartTitle(chartID)).font(.headline)
                            Text("当前 \(planText(request.currentPlans[chartID]))")
                            Text("版本中 \(planText(request.targetPlans?[chartID]))")
                        }
                    }
                }
            }
        }
        .navigationTitle("恢复预览")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        .confirmationDialog("确认\(restoreTitle)？", isPresented: $showsConfirmation, titleVisibility: .visible) {
            Button(restoreTitle, role: .destructive) { restore() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(confirmationMessage)
        }
        .alert("无法恢复", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var allSelected: Bool { selectedChartIDs == request.diff.changedChartIDs }

    private var restorePlans: Bool {
        request.restoresPlans && (restorePlansOverride ?? allSelected)
    }

    private var hasPlanChanges: Bool { restorePlans && !request.changedPlanIDs.isEmpty }

    private var restoreTitle: String {
        if selectedChartIDs.isEmpty {
            return hasPlanChanges ? "仅恢复收藏与目标" : "恢复所选谱面"
        }
        if allSelected && hasPlanChanges { return "恢复全部成绩与计划" }
        if allSelected && request.changedPlanIDs.isEmpty { return "恢复全部成绩变更" }
        return hasPlanChanges
            ? "恢复所选 \(selectedChartIDs.count) 张谱面及全部计划"
            : "仅恢复所选 \(selectedChartIDs.count) 张谱面"
    }

    private var confirmationMessage: String {
        var message = ""
        if !selectedChartIDs.isEmpty {
            let deletions = request.diff.deleted.filter { selectedChartIDs.contains($0.chartID) }.count
            message = "将更新 \(selectedChartIDs.count) 张谱面"
            message += deletions > 0 ? "，其中 \(deletions) 张将删除当前分数。" : "。"
        }
        message += hasPlanChanges ? "将恢复 \(request.changedPlanIDs.count) 张谱面的收藏与目标。" : "保留当前收藏与目标。"
        return message + "恢复前将自动保存当前状态，可在历史中撤销。"
    }

    private func overview(_ impact: ScoreHistoryB50Impact) -> some View {
        Section {
            if let version = request.version {
                Text(HistoryRecordPresentation.date(version.createdAt))
                Text("所选版本：\(HistoryRecordPresentation.source(version.source))前")
            }
            if !request.diff.isEmpty {
                Text("版本差异：\(HistoryRecordPresentation.summary(request.diff.summary))")
                HStack {
                    Text("已选 \(selectedChartIDs.count) / \(request.diff.changedChartIDs.count) 张谱面")
                    if request.diff.changedChartIDs.count > 1 {
                        Spacer()
                        Button("全选") { selectedChartIDs = request.diff.changedChartIDs }
                            .disabled(allSelected)
                        Button("取消全选") { selectedChartIDs.removeAll() }
                            .disabled(selectedChartIDs.isEmpty)
                    }
                }
                .buttonStyle(.borderless)
                .font(.subheadline)
            }
            Text(HistoryRecordPresentation.b50Summary(impact))
                .font(.subheadline.monospacedDigit())
            if request.restoresPlans && !request.changedPlanIDs.isEmpty {
                Toggle("恢复全部收藏与目标（\(request.changedPlanIDs.count) 张）", isOn: Binding(
                    get: { restorePlans }, set: { restorePlansOverride = $0 }
                ))
            }
            if invalidated {
                Button("重新预览") { refreshPreview() }
            }
            Button(restoreTitle, role: .destructive) { showsConfirmation = true }
                .disabled(invalidated || (selectedChartIDs.isEmpty && !hasPlanChanges))
            if !request.hasChanges { Text("当前数据与此版本一致。") }
        }
    }

    private func chartRow<Content: View>(
        _ chartID: Int, impact: ScoreHistoryB50Impact, @ViewBuilder content: () -> Content
    ) -> some View {
        let selected = selectedChartIDs.contains(chartID)
        return Button {
            if selected {
                selectedChartIDs.remove(chartID)
            } else {
                selectedChartIDs.insert(chartID)
            }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 8) {
                    if let delta = impact.rankChanges[chartID] {
                        Text(HistoryRecordPresentation.rankBadge(delta))
                            .font(.caption.bold().monospacedDigit())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                    }
                    content()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(selected ? "已选" : "未选")
    }

    private func recordView(_ record: ScoreRecord, title: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline).foregroundStyle(Ink.color(Ink.muted))
            Text(chartTitle(record.chartID)).font(.headline)
            ScorePlayView(title: "最高分那局", play: record.highScore)
            Text("成绩时间 \(HistoryRecordPresentation.date(record.updatedAt))")
                .font(.caption).foregroundStyle(Ink.color(Ink.muted))
            if record.highScore != record.bestClear {
                ScorePlayView(title: "有分数的最佳通关", play: record.bestClear)
                Text("成绩时间 \(HistoryRecordPresentation.date(record.bestClear.updatedAt))")
                    .font(.caption).foregroundStyle(Ink.color(Ink.muted))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func chartTitle(_ chartID: Int) -> String {
        for song in store.snapshot.songs {
            if let chart = song.charts.first(where: { $0.id == chartID }) {
                return "\(chart.displayTitle(in: song)) · \(chart.difficulty.rawValue) #\(chartID)"
            }
        }
        return "当前曲库未收录谱面 #\(chartID)"
    }

    private func planText(_ plan: ChartPlan?) -> String {
        guard let plan else { return "无收藏与目标" }
        var values = [plan.favorite ? "已收藏" : "未收藏"]
        if let score = plan.targetScore { values.append("目标分数 \(formattedScore(score))") }
        if let grade = plan.targetGrade { values.append("目标等级 \(grade)") }
        if let rating = plan.targetRating { values.append("目标评级 \(rating.formatted())") }
        return values.joined(separator: "，")
    }

    private func refreshPreview() {
        do {
            switch request.action {
            case let .history(preview): request = try .history(preview.historyID, store: store)
            case let .backup(preview): request = try .backup(JSONEncoder().encode(preview.backup), store: store)
            }
            selectedChartIDs = request.diff.changedChartIDs
            restorePlansOverride = nil
            invalidated = false
        } catch {
            errorMessage = HistoryRecordPresentation.error(error)
        }
    }

    private func restore() {
        let selection: Set<Int>? = allSelected ? nil : selectedChartIDs
        do {
            switch request.action {
            case let .history(preview):
                try store.restoreHistory(preview, selectedChartIDs: selection, restorePlans: restorePlans)
            case let .backup(preview):
                try store.restoreBackup(preview, selectedChartIDs: selection, restorePlans: restorePlans)
            }
            dismiss()
        } catch {
            invalidated = true
            errorMessage = HistoryRecordPresentation.error(error)
        }
    }
}

enum HistoryRecordPresentation {
    static func b50Summary(_ impact: ScoreHistoryB50Impact) -> String {
        let before = impact.beforeCount == 0 ? "—" : formatEstimatedPtt(impact.beforeEstimate)
        let after = impact.afterCount == 0 ? "—" : formatEstimatedPtt(impact.afterEstimate)
        return "预估 PTT \(before) → \(after) · B50 名次变动 \(impact.rankChanges.count) 张"
    }

    static func rankBadge(_ delta: ScoreHistoryB50RankDelta) -> String {
        switch (delta.beforeRank, delta.afterRank) {
        case let (nil, after?): return "B50 新进 #\(after)"
        case let (before?, nil): return "B50 #\(before) → 出榜"
        case let (before?, after?):
            let sign = after < before ? "+" : ""
            return "B50 #\(before) → #\(after) (\(sign)\(before - after))"
        case (nil, nil): return ""
        }
    }

    static func date(_ timestamp: Int64) -> String {
        Date(timeIntervalSince1970: Double(timestamp) / 1_000).formatted(date: .abbreviated, time: .standard)
    }

    static func summary(_ summary: ScoreChangeSummary) -> String {
        "新增 \(summary.added)、修改 \(summary.modified)、删除 \(summary.deleted) 条成绩"
    }

    static func source(_ source: ScoreHistorySource) -> String {
        switch source {
        case .manual: return "手动录分"
        case .ocr: return "OCR 保存"
        case .batchOCR: return "批量 OCR 保存"
        case .st3Import: return "本地 st3 导入"
        case .delete: return "删除成绩"
        case .historyRestore: return "历史恢复"
        case .backupRestore: return "本机备份恢复"
        }
    }

    static func error(_ error: Error) -> String {
        guard let storeError = error as? ScoreStore.StoreError else { return error.localizedDescription }
        switch storeError {
        case .stalePreview: return "本地数据已变化。当前数据已重新读取，请重新预览后恢复。"
        case .historyNotFound: return "此版本已超出保留范围，请选择其他版本。"
        case .invalidBackup: return "备份格式、版本或内容无效，请选择本 App 导出的本机备份。"
        case .backupTooLarge: return "备份超过 8 MiB 或每类 20,000 条记录的上限。"
        default: return error.localizedDescription
        }
    }
}
