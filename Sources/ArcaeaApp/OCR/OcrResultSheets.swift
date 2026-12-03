import ArcaeaCore
import SwiftUI
import UIKit

@MainActor
struct OcrResultSheets: View {
    @ObservedObject var coordinator: OcrFlowCoordinator
    @State private var choosesChart = false

    var body: some View {
        Group {
            if let state = coordinator.resultState {
                switch state {
                case let .review(reading):
                    review(reading)
                case .options:
                    options
                case let .failure(message):
                    failure(message)
                case let .editScore(chartId, reading, reviewTitle, _, _, _, _, _):
                    if let song = coordinator.sessionSnapshot.songs.first(where: { $0.charts.contains { $0.id == chartId } }),
                       let chart = song.charts.first(where: { $0.id == chartId }) {
                        ScoreEditorSheet(song: song, chart: chart, record: nil,
                                         initialDraft: ScoreDraft(returnState: state, notes: chart.notes),
                                         ocrActions: coordinator.scoreEditorActions(chartId: chartId, reading: reading,
                                                                                   reviewTitle: reviewTitle))
                            .id(coordinator.scoreEditorIdentity(chartID: chartId))
                    } else {
                        failure("当前识别曲库中没有此谱面，请重新选择。")
                    }
                }
            }
        }
        .sheet(isPresented: $choosesChart) {
            OcrChartPicker(songs: coordinator.sessionSnapshot.songs) { song, chart in
                let reading = currentReading
                choosesChart = false
                coordinator.editScore(song: song, chart: chart, reading: reading,
                                      reviewTitle: chart.displayTitle(in: song))
            }
        }
        .modifier(OcrAuxiliaryPresentation(coordinator: coordinator, isActive: !choosesChart))
    }

    private var currentReading: OcrReading? {
        switch coordinator.resultState {
        case let .some(.review(reading)): return reading
        case let .some(.editScore(_, reading, _, _, _, _, _, _)): return reading
        default: return nil
        }
    }

    private func review(_ reading: OcrReading) -> some View {
        let summary = reading.reviewSummary(songs: coordinator.sessionSnapshot.songs)
        let match = summary.match
        let reviewID = coordinator.reviewID
        let judgments = summary.score?.judgments
        return NavigationStack {
            List {
                Section("识别结果") {
                    VStack(alignment: .leading, spacing: 8) {
                        if let match {
                            Text(match.chart.displayTitle(in: match.song)).font(.headline)
                            Text("\(match.chart.displayPack(in: match.song)) · \(match.chart.difficultyLabel)")
                                .foregroundStyle(Ink.color(Ink.muted))
                        } else {
                            Text(reading.chart?.title ?? "未识别出曲名").font(.headline)
                            if let chart = reading.chart {
                                Text("\(chart.pack) · \(chart.difficulty)")
                                    .foregroundStyle(Ink.color(Ink.muted))
                            }
                        }
                        if let score = reading.score {
                            Text(formattedScore(score)).font(.title2.bold().monospacedDigit())
                        } else {
                            Text("分数待填写").foregroundStyle(Ink.color(Ink.muted))
                        }
                        Text("Pure \(number(reading.pure ?? judgments?.pure)) · 大 Pure \(number(reading.shinyPure ?? judgments?.shinyPure))")
                            .font(.subheadline.monospacedDigit())
                        Text("Far \(number(reading.far)) · Lost \(number(reading.lost))")
                            .font(.subheadline.monospacedDigit())
                        ClearBadge(type: summary.play?.clearType ?? reading.clearType ?? ClearType(cleared: reading.cleared))
                        if judgments != nil, reading.pure == nil || reading.shinyPure == nil {
                            Text("缺少的 Pure 判定已按分数与物量反算。")
                                .font(.footnote)
                        }
                    }
                    .listRowBackground(Ink.color(Ink.surface))
                }
                Section {
                    if summary.score != nil {
                        Label(summary.systemVerified ? "已通过本地曲库与识别证据复核" : "判定公式吻合，请核对摘要后确认。",
                              systemImage: summary.systemVerified ? "checkmark.circle" : "person.crop.circle")
                    } else {
                        ForEach(summary.issues, id: \.self) { issue in
                            Label(issue.description, systemImage: "exclamationmark.circle")
                                .foregroundStyle(Ink.color(Ink.dangerText))
                        }
                    }
                    Button("手动校对") {
                        if let match { coordinator.editScore(song: match.song, chart: match.chart, reading: reading) }
                        else { choosesChart = true }
                    }
                    Button("选择其他谱面") { choosesChart = true }
                }
                .listRowBackground(Ink.color(Ink.surface))
                Section("对照截图局部") {
                    ForEach([OcrRegionKind.score, .far, .lost], id: \.self) { field in
                        Button {
                            coordinator.showFieldPreview(field, reading: reading)
                        } label: {
                            Label("查看\(field.label)局部", systemImage: "viewfinder")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                    }
                }
                .listRowBackground(Ink.color(Ink.surface))
                OcrSourceActions(coordinator: coordinator, state: .review(reading: reading))
            }
            .ocrResultAppearance(title: "校对识别结果")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("结束", action: coordinator.finish) }
                if summary.score != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(coordinator.activeBatchItemID == nil ? "确认并保存" : "确认本张") {
                            coordinator.confirmSummary(reading, reviewID: reviewID)
                        }
                        .disabled(coordinator.isBatchBusy || coordinator.isExporting)
                    }
                }
            }
        }
    }

    private var options: some View {
        NavigationStack {
            Form {
                Section("识别设置") {
                    Picker("结算主题", selection: $coordinator.theme) {
                        ForEach(OcrFlowCoordinator.Theme.allCases) { theme in
                            Text(theme.label).tag(theme)
                        }
                    }
                    Toggle("启用日文识别", isOn: $coordinator.japanese)
                }
                .listRowBackground(Ink.color(Ink.surface))
                Section {
                    Button("开始自动识别", action: coordinator.recognizeAutomatically)
                }
                .listRowBackground(Ink.color(Ink.surface))
                OcrSourceActions(coordinator: coordinator, state: .options)
            }
            .ocrResultAppearance(title: "自动识别")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回框选") { coordinator.resultState = nil }
                }
                ToolbarItem(placement: .confirmationAction) { Button("结束", action: coordinator.finish) }
            }
        }
    }

    private func failure(_ message: String) -> some View {
        NavigationStack {
            List {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Ink.color(Ink.dangerText))
                }
                .listRowBackground(Ink.color(Ink.surface))
                Section {
                    Button("手动选择谱面录分") { choosesChart = true }
                    Button("自动识别选项", action: coordinator.openOptions)
                }
                .listRowBackground(Ink.color(Ink.surface))
                OcrSourceActions(coordinator: coordinator, state: .failure(message: message))
            }
            .ocrResultAppearance(title: "识别未完成")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("结束", action: coordinator.finish) }
            }
        }
    }

    private func number(_ value: Int?) -> String { value.map(String.init) ?? "—" }
}

@MainActor
private struct OcrSourceActions: View {
    @ObservedObject var coordinator: OcrFlowCoordinator
    let state: OcrReturnState

    var body: some View {
        Section("结算原图") {
            Button("查看原图") { coordinator.showsOriginal = true }
            Button(coordinator.isExporting ? "正在导出…" : "导出相册", action: coordinator.exportOriginal)
                .disabled(coordinator.isExporting)
            Button("调整识别框") { coordinator.editRegions(returningTo: state) }
            Button("诊断日志") { coordinator.showsDiagnostics = true }
        }
        .listRowBackground(Ink.color(Ink.surface))
    }
}

@MainActor
struct OcrChartPicker: View {
    let songs: [Song]
    var onChoose: (Song, Chart) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var matching: [(song: Song, charts: [Chart])] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return songs.compactMap { song in
            let charts = song.charts.filter { chart in
                text.isEmpty || [chart.displayTitle(in: song), chart.displayArtist(in: song), chart.displayPack(in: song),
                                 chart.difficultyLabel, String(chart.id)].contains { $0.localizedStandardContains(text) }
            }
            return charts.isEmpty ? nil : (song, charts)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(matching, id: \.song.id) { item in
                    Section(item.song.title) {
                        ForEach(item.charts) { chart in
                            Button {
                                onChoose(item.song, chart)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(chart.displayTitle(in: item.song))
                                        .foregroundStyle(Ink.color(Ink.text))
                                    Text("\(chart.difficultyLabel) · \(chart.notes) 物量")
                                        .foregroundStyle(chart.difficulty.color)
                                    Text(chart.displayPack(in: item.song))
                                        .font(.subheadline)
                                        .foregroundStyle(Ink.color(Ink.muted))
                                }
                            }
                            .listRowBackground(Ink.color(Ink.surface))
                        }
                    }
                }
                if matching.isEmpty {
                    Text("没有符合条件的谱面")
                        .foregroundStyle(Ink.color(Ink.muted))
                        .listRowBackground(Ink.color(Ink.surface))
                }
            }
            .searchable(text: $query, prompt: "曲名、曲包、难度或谱面编号")
            .ocrResultAppearance(title: "选择谱面")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
    }
}

@MainActor
struct OcrAuxiliaryPresentation: ViewModifier {
    @ObservedObject var coordinator: OcrFlowCoordinator
    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: Binding(get: { isActive && coordinator.showsOriginal }, set: { value in
                if !value && isActive { coordinator.showsOriginal = false }
            })) {
                OcrOriginalImageView(coordinator: coordinator)
            }
            .sheet(isPresented: Binding(get: { isActive && coordinator.showsDiagnostics }, set: { value in
                if !value && isActive { coordinator.showsDiagnostics = false }
            })) {
                OcrDiagnosticsSheet(report: coordinator.diagnostics)
            }
            .sheet(item: Binding(get: { isActive ? coordinator.fieldPreview : nil }, set: { value in
                if isActive { coordinator.fieldPreview = value }
            })) { request in
                OcrFieldPreview(request: request, isCurrent: {
                    coordinator.fieldPreview?.id == request.id && coordinator.importSessionID == request.sessionID &&
                        coordinator.batch?.id == request.batchID && coordinator.activeBatchItemID == request.itemID &&
                        coordinator.imported?.fileURL == request.fileURL
                })
                .id(request.id)
            }
            .alert("结算图", isPresented: Binding(get: {
                isActive && !coordinator.showsOriginal && !coordinator.showsDiagnostics && coordinator.fieldPreview == nil &&
                    !coordinator.isImportPickerPresented && !coordinator.showsFileImporter && coordinator.notice != nil
            }, set: { value in
                if !value && isActive { coordinator.notice = nil }
            })) {
                Button("好", role: .cancel) { coordinator.notice = nil }
            } message: {
                Text(coordinator.notice ?? "")
            }
    }
}

@MainActor
private struct OcrDiagnosticsSheet: View {
    let report: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(report.isEmpty ? "尚未运行识别。" : report)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .foregroundStyle(Ink.color(Ink.text))
            .navigationTitle("诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copied ? "已复制" : "复制日志") {
                        UIPasteboard.general.string = report
                        copied = true
                    }
                    .disabled(report.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

@MainActor
private struct OcrOriginalImageView: View {
    @ObservedObject var coordinator: OcrFlowCoordinator
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let image = coordinator.displayImage {
                    OcrZoomableImage(image: image)
                        .ignoresSafeArea(edges: .bottom)
                }
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("结算原图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(coordinator.isExporting ? "正在导出…" : "导出相册", action: coordinator.exportOriginal)
                        .disabled(coordinator.isExporting)
                }
            }
            .alert("结算图", isPresented: Binding(get: { coordinator.notice != nil }, set: { value in
                if !value { coordinator.notice = nil }
            })) {
                Button("好", role: .cancel) { coordinator.notice = nil }
            } message: {
                Text(coordinator.notice ?? "")
            }
        }
    }
}

@MainActor
struct OcrZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ImageScrollView {
        let view = ImageScrollView()
        view.imageView.image = image
        view.imageView.frame = CGRect(origin: .zero, size: image.size)
        view.contentSize = image.size
        return view
    }

    func updateUIView(_ uiView: ImageScrollView, context: Context) {}

    final class ImageScrollView: UIScrollView, UIScrollViewDelegate {
        let imageView = UIImageView()
        private var previousBounds = CGSize.zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            delegate = self
            backgroundColor = .black
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            addSubview(imageView)
            let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let image = imageView.image, bounds.width > 0, bounds.height > 0 else { return }
            if previousBounds != bounds.size {
                let factor = minimumZoomScale > 0 ? zoomScale / minimumZoomScale : 1
                let fit = min(bounds.width / image.size.width, bounds.height / image.size.height)
                minimumZoomScale = fit
                maximumZoomScale = fit * 6
                zoomScale = min(max(fit * factor, fit), maximumZoomScale)
                previousBounds = bounds.size
            }
            centerImage()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

        private func centerImage() {
            let horizontal = max(0, (bounds.width - contentSize.width) / 2)
            let vertical = max(0, (bounds.height - contentSize.height) / 2)
            let inset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
            if contentInset != inset { contentInset = inset }
        }

        @objc private func doubleTap(_ recognizer: UITapGestureRecognizer) {
            if zoomScale > minimumZoomScale * 1.01 {
                setZoomScale(minimumZoomScale, animated: true)
            } else {
                let scale = minimumZoomScale * 2.5
                let point = recognizer.location(in: imageView)
                let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
                zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                width: size.width, height: size.height), animated: true)
            }
        }
    }
}

private extension View {
    func ocrResultAppearance(title: String) -> some View {
        scrollContentBackground(.hidden)
            .foregroundStyle(Ink.color(Ink.text))
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}
