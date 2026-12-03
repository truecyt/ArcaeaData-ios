import ArcaeaCore
import SwiftUI

@MainActor
struct OcrBatchInlineInspector: View {
    let coordinator: OcrFlowCoordinator
    let batchID: UUID
    let item: OcrBatchItem
    let review: OcrBatchRowReview
    let charts: OcrBatchChartLabels
    @ObservedObject var drafts: OcrBatchInlineDrafts
    let artwork: OcrBatchArtwork
    let wide: Bool
    let locked: Bool
    let expansion: OcrBatchExpansion
    let proxy: ScrollViewProxy
    let changeMode: () -> Void
    let close: () -> Void
    @FocusState private var focus: OcrBatchField?
    @State private var pickChart = false
    @State private var previewPath: String?

    private struct Anchor: Hashable {
        let id: UUID
        let field: OcrBatchField
    }

    private var edit: OcrBatchInlineDrafts.Edit { drafts.edit(for: item.id) ?? .init(chartID: review.chartID, draft: review.draft) }
    private var entry: OcrBatchChartLabels.Entry? { edit.chartID.flatMap { charts.entries[$0] } }

    var body: some View {
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 16)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
        layout {
            VStack(alignment: .leading, spacing: 8) {
                OcrBatchPicture(coordinator: coordinator, artwork: artwork, batchID: batchID, item: item, thumbnail: false) { image in
                    OcrZoomableImage(image: image)
                        .accessibilityLabel("结算原图，可双击或捏合缩放")
                        .onAppear { previewPath = item.imagePath }
                        .onDisappear { if previewPath == item.imagePath { previewPath = nil } }
                } placeholder: { failed in
                    if failed { Text("原图无法读取，请在本张操作中重选相同原图。").font(.footnote) }
                    else { ProgressView("正在读取原图…") }
                }
                .id(item.imagePath)
                .frame(maxWidth: .infinity)
                .frame(height: wide ? 225 : 180)
                .background(Color.black, in: RoundedRectangle(cornerRadius: 6))
                Text("双击或捏合放大原图").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 12) {
                if expansion.editing { editor }
                else {
                    if wide {
                        Text(entry.map { "\($0.title) · \($0.difficulty)" } ?? "谱面待填写").font(.headline)
                        Text("分数 \(Int(edit.draft.score).map(formattedScore) ?? edit.draft.score)\nFAR \(edit.draft.far) · LOST \(edit.draft.lost) · \(edit.draft.clearStatus.label)")
                            .font(.subheadline.monospacedDigit())
                    }
                    if review.kind == .needsApproval {
                        Text("谱面、判定与分数吻合。请对照原图核对读数与通关状态。")
                            .font(.subheadline)
                        Button("认可并勾选") {
                            coordinator.runBatchAction {
                                try await coordinator.selectBatchRow(batchID: batchID, item: item, selected: true, approveWeak: true)
                                close()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(previewPath != item.imagePath || drafts.hasPending || locked)
                    }
                    Button("修改读数或谱面", action: changeMode).disabled(locked)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $pickChart) {
            OcrChartPicker(songs: coordinator.sessionSnapshot.songs) { _, chart in
                var next = edit
                next.chartID = chart.id
                next.draft = ScoreDraft(returnState: next.draft.returnState(chartId: chart.id, reading: nil, reviewTitle: nil), notes: chart.notes)
                update(next)
                pickChart = false
            }
        }
        .task(id: expansion.token) {
            guard let field = expansion.field else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            proxy.scrollTo(Anchor(id: item.id, field: field), anchor: .center)
            switch field {
            case .chart: focus = nil; pickChart = true
            case .clear: focus = nil
            default: focus = field
            }
        }
        .toolbar {
            if focus != nil {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成输入") { focus = nil }
                }
            }
        }
    }

    @ViewBuilder private var editor: some View {
        Button {
            focus = nil
            pickChart = true
        } label: {
            Label(entry.map { "\($0.title) · \($0.difficulty) · \($0.notes) 物量" } ?? "选择谱面", systemImage: "music.note.list")
                .multilineTextAlignment(.leading)
        }
        .id(Anchor(id: item.id, field: .chart))
        .disabled(locked)
        number("分数", \.score, .score)
        number("FAR", \.far, .far)
        number("LOST", \.lost, .lost)
        number("大 Pure（选填）", \.shinyPure, .shinyPure)
        VStack(alignment: .leading, spacing: 4) {
            Text("通关状态").font(.subheadline)
            Picker("通关状态", selection: binding(\.clearStatus)) {
                ForEach(ScoreDraft.ClearStatus.allCases.filter { $0 != .automatic }, id: \.self) { value in
                    Text(value.label).tag(value)
                }
            }
            .pickerStyle(.menu)
            .padding(.horizontal, 4)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
        }
        .id(Anchor(id: item.id, field: .clear))
        .disabled(locked)
        let issue = coordinator.batchDraftIssue(chartID: edit.chartID, draft: edit.draft)
        if let issue { Text(issue).font(.footnote).foregroundStyle(.orange) }
        Button("确认校对并勾选") {
            focus = nil
            let value = edit
            coordinator.runBatchAction {
                try await coordinator.editBatchRow(batchID: batchID, item: item, chartID: value.chartID, draft: value.draft, approve: true)
                close()
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(issue != nil || (review.kind == .needsApproval && previewPath != item.imagePath) || drafts.hasPending || locked)
    }

    private func number(_ title: String, _ path: WritableKeyPath<ScoreDraft, String>, _ field: OcrBatchField) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline)
            TextField(title, text: binding(path), prompt: Text("待填写"))
                .keyboardType(.numberPad)
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .focused($focus, equals: field)
                .disabled(locked)
        }
        .id(Anchor(id: item.id, field: field))
    }

    private func binding<Value: Equatable>(_ path: WritableKeyPath<ScoreDraft, Value>) -> Binding<Value> {
        Binding(get: { edit.draft[keyPath: path] }, set: { value in
            var next = edit
            guard next.draft[keyPath: path] != value else { return }
            next.draft[keyPath: path] = value
            update(next)
        })
    }

    private func update(_ next: OcrBatchInlineDrafts.Edit) {
        drafts.update(next, batchID: batchID, item: item, coordinator: coordinator)
    }
}
