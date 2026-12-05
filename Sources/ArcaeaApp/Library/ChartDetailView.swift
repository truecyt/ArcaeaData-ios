import ArcaeaCore
import SwiftUI

@MainActor
struct ChartDetailView: View {
    private struct EditorContext: Identifiable {
        let song: Song
        let chart: Chart
        let record: ScorePlay?
        var id: Int { chart.id }
    }

    let song: Song

    @EnvironmentObject private var store: AppStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var tabWidth: CGFloat = 90
    @State private var selectedChartID: Int
    @State private var editor: EditorContext?
    @State private var deletionPrompt: ScoreDeletionPrompt?
    @State private var goalChart: Chart?
    @State private var planError: String?

    private var currentSong: Song? {
        store.snapshot.songs.first { $0.charts.contains { $0.id == selectedChartID } }
            ?? store.snapshot.songs.first { $0.id == song.id }
    }

    init(song: Song, chartId: Int) {
        self.song = song
        let initial = song.charts.first { $0.id == chartId } ?? song.charts.first
        _selectedChartID = State(initialValue: initial?.id ?? chartId)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let chart = currentSong?.charts.first(where: { $0.id == selectedChartID }) {
                    banner(chart)
                    chartPicker
                    parameters(chart)
                    localScore(chart)
                    practicePlan(chart)
                } else {
                    Text("当前曲库未收录此谱面，已保存的成绩、收藏和目标仍可在本地查分与待练清单查看。")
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
            ScoreEditorSheet(song: context.song, chart: context.chart, record: context.record)
        }
        .sheet(item: $goalChart) { chart in
            PracticeGoalEditor(chart: chart, plan: store.plans[chart.id] ?? ChartPlan(), record: store.scores[chart.id])
        }
        .alert("无法更新练习计划", isPresented: Binding(get: { planError != nil }, set: { if !$0 { planError = nil } })) {
            Button("好", role: .cancel) { planError = nil }
        } message: { Text(planError ?? "") }
        .scoreDeletionConfirmation($deletionPrompt)
    }

    private func banner(_ chart: Chart) -> some View {
        let title = chart.displayTitle(in: currentSong ?? song)
        let pack = chart.displayPack(in: currentSong ?? song)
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
                Text(chart.displayArtist(in: currentSong ?? song))
                    .foregroundStyle(Ink.color(Ink.muted))
                if chart.variant != nil {
                    Text("归在「\((currentSong ?? song).title)」下")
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
        return (currentSong?.charts ?? []).lazy.filter { $0.variant == nil }.compactMap { covers.url(for: $0.id) }.first
    }

    private var chartPicker: some View {
        let standard = (currentSong?.charts ?? []).filter { $0.variant == nil }
        let alternatives = (currentSong?.charts ?? []).filter { $0.variant != nil }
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
                        chartButton(chart, title: chart.displayTitle(in: currentSong ?? song))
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
                if let record = store.records[chart.id] {
                    scoreRecord(record, chart: chart)
                } else {
                    if let historical = store.historicalClears[chart.id] {
                        HistoricalClearView(clear: historical)
                        Button("删除此谱面纪录", role: .destructive) {
                            deletionPrompt = ScoreDeletionPrompt(song: currentSong ?? song, chart: chart, record: nil)
                        }
                    }
                    editButton(chart, record: nil, title: "录入成绩")
                }
            }
        }
        .catalogCard()
    }

    private func scoreRecord(_ record: ScoreRecord, chart: Chart) -> some View {
        let shared = record.highScore == record.bestClear
        let historical = store.historicalClears[chart.id]
        return VStack(alignment: .leading, spacing: 10) {
            ScorePlayView(title: shared && historical == nil ? "最高分那局 · 最佳通关那局" : "最高分那局", play: record.highScore)
            editButton(chart, record: record.highScore, title: "更正这局最高分纪录")
            if !shared {
                Divider()
                ScorePlayView(title: historical == nil ? "最佳通关那局" : "有分数的最佳通关", play: record.bestClear)
                editButton(chart, record: record.bestClear, title: "更正这局通关纪录")
            }
            if let historical { HistoricalClearView(clear: historical) }
            Divider()
            editButton(chart, record: nil, title: "新增一局")
            Button("删除此谱面成绩", role: .destructive) {
                deletionPrompt = ScoreDeletionPrompt(song: currentSong ?? song, chart: chart, record: record.localScore)
            }.buttonStyle(.bordered).controlSize(.large)
        }
    }

    private func editButton(_ chart: Chart, record: ScorePlay?, title: String) -> some View {
        Button {
            editor = EditorContext(song: currentSong ?? song, chart: chart, record: record)
        } label: {
            Text(title)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }

    private func practicePlan(_ chart: Chart) -> some View {
        let plan = store.plans[chart.id] ?? ChartPlan()
        return VStack(alignment: .leading, spacing: 12) {
            Text("收藏与目标").font(.headline).accessibilityAddTraits(.isHeader)
            if store.scoresState == .ready {
                Button {
                    do { try store.setFavorite(chart: chart, favorite: !plan.favorite) }
                    catch { planError = error.localizedDescription }
                } label: {
                    Label(plan.favorite ? "取消收藏" : "收藏谱面", systemImage: plan.favorite ? "star.fill" : "star")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                Text(PracticePlanText.target(plan))
                if plan.hasTarget {
                    Text(PracticePlanText.status(PracticeGoals.status(plan: plan, chart: chart, record: store.scores[chart.id])))
                        .font(.subheadline.weight(.semibold))
                }
                Button { goalChart = chart } label: {
                    Label("目标与推分估算", systemImage: "chart.line.uptrend.xyaxis")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                if plan.hasTarget {
                    Button(role: .destructive) {
                        do { try store.clearTarget(chartID: chart.id) }
                        catch { planError = error.localizedDescription }
                    } label: {
                        Text("清除目标")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
                NavigationLink { PracticeListView() } label: {
                    Label("待练与收藏清单", systemImage: "star.square").frame(minHeight: 44)
                }
            } else {
                Text("请先恢复本机成绩库的读取，以查看收藏和目标。")
                    .foregroundStyle(Ink.color(Ink.muted))
            }
        }
        .catalogCard()
    }
}
