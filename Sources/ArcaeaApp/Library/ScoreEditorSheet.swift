import ArcaeaCore
import SwiftUI

struct OcrScoreEditorActions {
    let showOriginal: (ScoreDraft) -> Void
    let exportOriginal: (ScoreDraft) -> Void
    let editRegions: (ScoreDraft) -> Void
    let showDiagnostics: (ScoreDraft) -> Void
    let cancel: (ScoreDraft) -> Void
    let saved: () -> Void
    var stage: ((ScorePlay, ScoreDraft) async throws -> Void)? = nil
    var draftChanged: ((ScoreDraft) -> Void)? = nil
    var showField: ((OcrRegionKind, ScoreDraft) -> Void)? = nil
    var evidence: OcrReviewEvidence? = nil
}

@MainActor
struct ScoreEditorSheet: View {
    private enum Field: Hashable {
        case score, far, lost, shinyPure
    }

    let song: Song
    let chart: Chart
    let record: ScorePlay?
    let ocrActions: OcrScoreEditorActions?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var store: AppStore
    @FocusState private var focusedField: Field?
    @State private var draft: ScoreDraft
    @State private var actionError: String?
    @State private var isSaving = false

    init(song: Song, chart: Chart, record: ScorePlay?, initialDraft: ScoreDraft? = nil,
         ocrActions: OcrScoreEditorActions? = nil) {
        self.song = song
        self.chart = chart
        self.record = record
        self.ocrActions = ocrActions
        _draft = State(initialValue: initialDraft ?? ScoreDraft(play: record, notes: chart.notes))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(chart.displayTitle(in: song))
                            .font(.headline)
                        Text("\(chart.displayArtist(in: song)) · \(chart.displayPack(in: song))")
                            .foregroundStyle(Ink.color(Ink.muted))
                        Text(chart.difficultyLabel)
                            .foregroundStyle(chart.difficulty.color)
                        if chart.variant != nil {
                            Text("归在「\(song.title)」下")
                                .foregroundStyle(Ink.color(Ink.muted))
                        }
                    }
                    .listRowBackground(Ink.color(Ink.surface))
                }

                if let ocrActions {
                    OcrFieldReviewNotice(evidence: ocrActions.evidence, draft: draft)
                }

                Section("成绩") {
                    Group {
                        numberField("分数", value: $draft.score, field: .score)
                        Picker("通关状态", selection: $draft.clearStatus) {
                            ForEach(ScoreDraft.ClearStatus.allCases.filter { ocrActions == nil || $0 != .automatic }, id: \.self) { status in
                                Text(status.label).tag(status)
                            }
                        }
                    }
                    .listRowBackground(Ink.color(Ink.surface))
                }

                Section {
                    Group {
                        numberField("Far", value: $draft.far, field: .far)
                        numberField("Lost", value: $draft.lost, field: .lost)
                        numberField("大 Pure（选填）", value: $draft.shinyPure, field: .shinyPure)
                        Button("按判定回填分数", action: backfillScore)
                    }
                    .listRowBackground(Ink.color(Ink.surface))
                } header: {
                    Text("判定")
                } footer: {
                    if let record, record.localScore.judgments == nil, [record.pure, record.shinyPure, record.far, record.lost].contains(where: { $0 != nil }) {
                        Text("此局仅有部分判定。只修改通关时保留已存各项；重新填写 Far 和 Lost 可校验完整判定。原 Pure：\(record.pure.map(String.init) ?? "未记录")。")
                    } else { Text("Far 和 Lost 可同时留空。大 Pure 留空时，回填使用 0。") }
                }

                if let range = try? draft.judgmentRange() {
                    Section("判定预览") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("合法分数 \(formattedScore(range.scores.lowerBound)) ~ \(formattedScore(range.scores.upperBound))")
                            if let judgments = draft.preview(in: range) {
                                Text("大 Pure \(judgments.shinyPure) · 小 Pure \(judgments.smallPure)")
                                    .foregroundStyle(Ink.color(JudgmentColors.pure))
                            }
                        }
                        .font(.subheadline.monospacedDigit())
                        .listRowBackground(Ink.color(Ink.surface))
                    }
                }

                if let error = validationMessage {
                    Section {
                        Label(error, systemImage: "exclamationmark.circle")
                            .foregroundStyle(Ink.color(Ink.dangerText))
                            .listRowBackground(Ink.color(Ink.surface))
                    }
                }

                if let ocrActions {
                    Section("结算原图") {
                        Group {
                            Button("查看原图") { ocrActions.showOriginal(draft) }
                            Button("导出相册") { ocrActions.exportOriginal(draft) }
                            Button("调整识别框") { ocrActions.editRegions(draft) }
                            Button("诊断日志") { ocrActions.showDiagnostics(draft) }
                        }
                        .listRowBackground(Ink.color(Ink.surface))
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .navigationTitle(record == nil ? "录入成绩" : "修改成绩")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if let ocrActions { ocrActions.cancel(draft) }
                        else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "正在保存…" : (ocrActions?.stage == nil ? "保存" : "确认本张"), action: save)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { focusedField = nil }
                }
            }
        }
        .disabled(isSaving)
        .onChange(of: draft) { value in ocrActions?.draftChanged?(value) }
        .onDisappear { ocrActions?.draftChanged?(draft) }
        .alert("无法完成操作", isPresented: showingActionError, presenting: actionError) { _ in
            Button("好", role: .cancel) {}
        } message: { error in
            Text(error)
        }
    }

    private func numberField(_ title: String, value: Binding<String>, field: Field) -> some View {
        let largeType = dynamicTypeSize.isAccessibilitySize
        let layout = largeType
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Text(title)
                .accessibilityHidden(true)
            TextField(title, text: value, prompt: Text("输入"))
                .keyboardType(.numberPad)
                .multilineTextAlignment(largeType ? .leading : .trailing)
                .focused($focusedField, equals: field)
                .monospacedDigit()
            if let region = previewRegion(field), let showField = ocrActions?.showField {
                Button {
                    focusedField = nil
                    showField(region, draft)
                } label: {
                    Label("局部", systemImage: "viewfinder")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("查看\(title)截图局部")
            }
        }
    }

    private func previewRegion(_ field: Field) -> OcrRegionKind? {
        switch field {
        case .score: return .score
        case .far: return .far
        case .lost: return .lost
        case .shinyPure: return nil
        }
    }

    private var showingActionError: Binding<Bool> {
        Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })
    }

    private var validationMessage: String? {
        guard draft.hasInput else { return nil }
        do {
            _ = try draft.validatedPlay()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func backfillScore() {
        focusedField = nil
        do {
            try draft.backfillScore()
        } catch {
            actionError = error.localizedDescription
        }
    }

    func saveDraft(_ draft: ScoreDraft, to store: AppStore) throws {
        guard ocrActions?.stage == nil else { throw OcrBatchStore.Failure.invalidItem }
        let play = try draft.validatedPlay(updatedAt: record?.updatedAt ?? ScoreStore.currentTimestamp())
        try store.savePlay(chart: chart, play: play, correcting: record, source: ocrActions == nil ? .manual : .ocr)
    }

    func saveDraftAwaitingStage(_ draft: ScoreDraft, to store: AppStore) async throws {
        if let stage = ocrActions?.stage {
            try await stage(draft.validatedPlay(), draft)
        } else {
            try saveDraft(draft, to: store)
        }
    }

    private func save() {
        guard !isSaving else { return }
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            do {
                try await saveDraftAwaitingStage(draft, to: store)
                if let ocrActions { ocrActions.saved() }
                else { dismiss() }
            } catch {
                actionError = error.localizedDescription
                focusedField = nil
            }
        }
    }
}
