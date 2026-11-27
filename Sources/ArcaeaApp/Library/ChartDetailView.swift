import ArcaeaCore
import SwiftUI

@MainActor
struct ChartDetailView: View {
    private struct EditorContext: Identifiable {
        let chart: Chart
        let record: LocalScore?
        var id: Int { chart.id }
    }

    let song: Song

    @EnvironmentObject private var store: AppStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var tabWidth: CGFloat = 90
    @State private var selectedChartID: Int
    @State private var editor: EditorContext?
    @State private var deletionPrompt: ScoreDeletionPrompt?

    init(song: Song, chartId: Int) {
        self.song = song
        let initial = song.charts.first { $0.id == chartId } ?? song.charts.first
        _selectedChartID = State(initialValue: initial?.id ?? chartId)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let chart = song.charts.first(where: { $0.id == selectedChartID }) {
                    banner(chart)
                    chartPicker
                    parameters(chart)
                    localScore(chart)
                } else {
                    Text("此曲目暂无谱面")
                        .foregroundStyle(Ink.color(Ink.muted))
                        .catalogCard()
                }
            }
            .frame(maxWidth: 680)
            .padding(16)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(Ink.color(Ink.text))
        .background(Ink.color(Ink.background).ignoresSafeArea())
        .navigationTitle("谱面详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Ink.color(Ink.background), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .sheet(item: $editor) { context in
            ScoreEditorSheet(song: song, chart: context.chart, record: context.record)
        }
        .scoreDeletionConfirmation($deletionPrompt)
    }

    private func banner(_ chart: Chart) -> some View {
        let title = chart.displayTitle(in: song)
        let pack = chart.displayPack(in: song)
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 14))
        return layout {
            CoverThumbnailView(title: title, pack: pack, url: coverURL(for: chart), cache: store.coverCache, size: 96)
            VStack(alignment: .leading, spacing: 5) {
                Text(pack)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PackPalette.accent(for: pack))
                Text(title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(chart.displayArtist(in: song))
                    .foregroundStyle(Ink.color(Ink.muted))
                if chart.variant != nil {
                    Text("归在「\(song.title)」下")
                        .font(.subheadline)
                        .foregroundStyle(Ink.color(Ink.muted))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PackPalette.gradient(for: pack), in: RoundedRectangle(cornerRadius: 16))
    }

    private func coverURL(for chart: Chart) -> String? {
        let covers = store.snapshot.covers
        if let exact = covers.url(for: chart.id) { return exact }
        guard chart.variant == nil else { return nil }
        return song.charts.lazy.filter { $0.variant == nil }.compactMap { covers.url(for: $0.id) }.first
    }

    private var chartPicker: some View {
        let standard = song.charts.filter { $0.variant == nil }
        let alternatives = song.charts.filter { $0.variant != nil }
        return VStack(alignment: .leading, spacing: 12) {
            if !standard.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: tabWidth), spacing: 8)], spacing: 8) {
                    ForEach(standard) { chart in
                        chartButton(chart, title: chart.difficultyLabel)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("难度")
            }
            if !alternatives.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("另名 BYD · 点击谱名切换")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Ink.color(Ink.muted))
                    ForEach(alternatives) { chart in
                        chartButton(chart, title: chart.displayTitle(in: song))
                    }
                }
            }
        }
    }

    private func chartButton(_ chart: Chart, title: String) -> some View {
        let selected = chart.id == selectedChartID
        return Button {
            selectedChartID = chart.id
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Ink.color(Ink.background) : chart.difficulty.color)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? chart.difficulty.color : Ink.color(Ink.surface),
                            in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func parameters(_ chart: Chart) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        return VStack(alignment: .leading, spacing: 12) {
            layout {
                metric("等级", value: chart.level)
                metric("定数", value: chart.constant.formatted(.number.precision(.fractionLength(1))))
                metric("物量", value: chart.notes.formatted())
            }
            Divider().overlay(Ink.color(Ink.line))
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("收录版本", value: chart.version)
                LabeledContent("谱面编号", value: String(chart.id))
            }
            .font(.subheadline)
            .foregroundStyle(Ink.color(Ink.muted))
        }
        .catalogCard()
    }

    private func metric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(Ink.color(Ink.muted))
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func localScore(_ chart: Chart) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("本地成绩")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            switch store.scoresState {
            case .loading:
                ProgressView("正在读取本地成绩…")
            case let .failed(message):
                Text("无法读取本地成绩。\(message)")
                    .foregroundStyle(Ink.color(Ink.dangerText))
                Button("重试", action: store.retryScores)
            case .ready:
                if let record = store.scores[chart.id] {
                    scoreRecord(record, chart: chart)
                } else {
                    editButton(chart, record: nil)
                }
            }
        }
        .catalogCard()
    }

    private func scoreRecord(_ record: LocalScore, chart: Chart) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        return VStack(alignment: .leading, spacing: 10) {
            layout {
                Text(formattedScore(record.value))
                    .font(.title2.bold().monospacedDigit())
                GradeIcon(score: record.value)
            }
            Text(ScoreDraft.ClearStatus(record.cleared).label)
                .font(.subheadline)
                .foregroundStyle(Ink.color(Ink.muted))
            JudgmentLabelsView(judgments: record.judgments ?? Judgments.infer(notes: chart.notes, score: record.value))

            layout {
                editButton(chart, record: record)
                Button(role: .destructive) {
                    deletionPrompt = ScoreDeletionPrompt(song: song, chart: chart, record: record)
                } label: {
                    Text("删除成绩")
                        .foregroundStyle(Ink.color(Ink.dangerText))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
    }

    private func editButton(_ chart: Chart, record: LocalScore?) -> some View {
        Button {
            editor = EditorContext(chart: chart, record: record)
        } label: {
            Text(record == nil ? "录入成绩" : "修改成绩")
                .foregroundStyle(Ink.color(Ink.background))
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }
}
