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
                Text("保留最近 \(ScoreStore.historyLimit) 个操作前版本。普通成绩历史恢复保留当前收藏与目标，备份恢复的撤销同时恢复计划。")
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
    @State private var showsConfirmation = false
    @State private var errorMessage: String?
    @State private var invalidated = false

    init(request: ScoreRestoreRequest) {
        _request = State(initialValue: request)
    }

    var body: some View {
        List {
            Section {
                if let version = request.version {
                    Text(HistoryRecordPresentation.date(version.createdAt))
                    Text("恢复到\(HistoryRecordPresentation.source(version.source))前的版本。")
                }
                Text(impact)
                Text("以下变化由当前数据对比准备恢复的版本。确认前请检查新增、修改与删除明细。")
                    .foregroundStyle(Ink.color(Ink.muted))
                if invalidated {
                    Button("重新预览") { refreshPreview() }
                }
                Button("确认恢复", role: .destructive) { showsConfirmation = true }
                    .disabled(invalidated || !request.hasChanges)
                if !request.hasChanges { Text("当前数据与此版本一致。") }
            }
            if !request.diff.added.isEmpty {
                Section("新增成绩 \(request.diff.added.count)") {
                    ForEach(request.diff.added, id: \.chartID) { record in
                        recordView(record, title: "恢复后")
                    }
                }
            }
            if !request.diff.modified.isEmpty {
                Section("修改成绩 \(request.diff.modified.count)") {
                    ForEach(request.diff.modified, id: \.chartID) { change in
                        VStack(alignment: .leading, spacing: 12) {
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
                        recordView(record, title: "将删除当前成绩")
                    }
                }
            }
            if request.restoresPlans && !request.changedPlanIDs.isEmpty {
                Section("收藏与目标变更 \(request.changedPlanIDs.count)") {
                    ForEach(request.changedPlanIDs, id: \.self) { chartID in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(chartTitle(chartID)).font(.headline)
                            Text("当前 \(planText(request.currentPlans[chartID]))")
                            Text("恢复后 \(planText(request.targetPlans?[chartID]))")
                        }
                    }
                }
            }
        }
        .navigationTitle("恢复预览")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        .confirmationDialog("确认恢复此版本？", isPresented: $showsConfirmation, titleVisibility: .visible) {
            Button("恢复", role: .destructive) { restore() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(impact + "恢复前将自动保存当前状态，可在历史中撤销。")
        }
        .alert("无法恢复", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var impact: String {
        let scores = "将\(HistoryRecordPresentation.summary(request.diff.summary))。"
        return scores + (request.restoresPlans
            ? "同时恢复收藏与目标，变更 \(request.changedPlanIDs.count) 张谱面。"
            : "当前收藏与目标保留。")
    }

    private func recordView(_ record: ScoreRecord, title: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline).foregroundStyle(Ink.color(Ink.muted))
            Text(chartTitle(record.chartID)).font(.headline)
            HStack {
                Text(formattedScore(record.score)).monospacedDigit()
                GradeIcon(score: record.score)
            }
            if let judgments = record.localScore.judgments {
                JudgmentLabelsView(judgments: judgments)
                Text("大 Pure \(judgments.shinyPure)").font(.subheadline.monospacedDigit())
            } else {
                ForEach(HistoryRecordPresentation.partialJudgments(record), id: \.self) { text in
                    Text(text).font(.subheadline.monospacedDigit())
                }
            }
            Text(HistoryRecordPresentation.clearText(record))
            Text("成绩时间 \(HistoryRecordPresentation.date(record.updatedAt))")
                .font(.caption).foregroundStyle(Ink.color(Ink.muted))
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
            invalidated = false
        } catch {
            errorMessage = HistoryRecordPresentation.error(error)
        }
    }

    private func restore() {
        do {
            switch request.action {
            case let .history(preview): try store.restoreHistory(preview)
            case let .backup(preview): try store.restoreBackup(preview)
            }
            dismiss()
        } catch {
            invalidated = true
            errorMessage = HistoryRecordPresentation.error(error)
        }
    }
}

enum HistoryRecordPresentation {
    static func partialJudgments(_ record: ScoreRecord) -> [String] {
        ["Pure \(record.pure.map(String.init) ?? "未记录")",
         "大 Pure \(record.shinyPure.map(String.init) ?? "未记录")",
         "Far \(record.far.map(String.init) ?? "未记录")",
         "Lost \(record.lost.map(String.init) ?? "未记录")"]
    }

    static func clearText(_ record: ScoreRecord) -> String {
        switch record.cleared {
        case true?: return "已通关"
        case false?: return "未通关"
        case nil: return "通关状态未知"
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
