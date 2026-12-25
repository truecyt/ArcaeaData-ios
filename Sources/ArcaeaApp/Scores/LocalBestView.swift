import ArcaeaCore
import SwiftUI

@MainActor
struct LocalBestView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var ocr: OcrFlowCoordinator
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var cloud: CloudStore { store.cloud }
    @State private var showsDeleteScores = false
    @State private var showsBest50 = false
    @AppStorage("best50.friendID") private var friendID = ""
    @State private var hideFriendID = false
    @State private var deletionPrompt: ScoreDeletionPrompt?

    private var isReady: Bool {
        store.catalogState == .ready && store.scoresState == .ready
    }

    var body: some View {
        List {
            if store.scoresState == .ready {
                NavigationLink {
                    PracticeListView()
                } label: {
                    Label("待练与收藏", systemImage: "star.square")
                }
                .bestListRow()
                NavigationLink {
                    ScoreHistoryView()
                } label: {
                    Label("历史与备份", systemImage: "clock.arrow.circlepath")
                }
                .bestListRow()
            }
            if isReady {
                metrics
                    .bestListRow()
                Button(action: ocr.beginImport) {
                    Label("导入结算图", systemImage: "photo.badge.plus")
                }
                .bestListRow()
                NavigationLink { St3ImportView() } label: {
                    Label("导入本地 st3", systemImage: "square.and.arrow.down")
                }
                .bestListRow()
                Text("Best 50")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .bestListRow()
                VStack(spacing: 10) {
                    TextField("好友 ID（选填，9 位数字）", text: Binding(
                        get: { friendID }, set: { friendID = String($0.prefix(24)) }
                    ))
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .privacySensitive()
                    Toggle("分享时隐藏好友 ID", isOn: $hideFriendID)
                }
                .bestListRow()
                Button { showsBest50 = true } label: {
                    Label("生成 Best 50 海报", systemImage: "photo")
                }
                .bestListRow()
                if store.scores.count > store.localBest.recordedCount {
                    let unavailableCount = store.scores.count - store.localBest.recordedCount
                    Text("另有 \(unavailableCount) 条本地成绩的谱面未收录于当前曲库。")
                        .font(.subheadline)
                        .foregroundStyle(Ink.color(Ink.muted))
                        .bestListRow()
                }
                if store.localBest.entries.isEmpty {
                    Text(store.scores.isEmpty && !store.historicalClears.isEmpty
                         ? "已保存 \(store.historicalClears.count) 张谱面的历史通关，分数未知，暂无可排名成绩。"
                         : store.scores.isEmpty ? "暂无本地成绩，可在谱面详情录入。" : "当前曲库中暂无可排名的成绩。")
                        .font(.subheadline)
                        .foregroundStyle(Ink.color(Ink.muted))
                        .catalogCard()
                        .bestListRow()
                }
                ForEach(Array(store.localBest.entries.enumerated()), id: \.element.id) { index, entry in
                    rankingRow(entry, rank: index + 1)
                }
            } else {
                loadStatus(store.scoresState, resource: "本地成绩", retry: store.retryScores)
                loadStatus(store.catalogState, resource: "曲库", retry: store.retryCatalog)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .frame(maxWidth: 712)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Ink.color(Ink.text))
        .background(Ink.color(Ink.background).ignoresSafeArea())
        .navigationTitle("本地查分")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: Int.self) { chartID in
            if let song = store.snapshot.songs.first(where: { song in
                song.charts.contains { $0.id == chartID }
            }) {
                ChartDetailView(song: song, chartId: chartID)
            } else {
                Text("当前曲库未收录此谱面")
            }
        }
        .toolbarBackground(Ink.color(Ink.background), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                NavigationLink {
                    CloudScoresView(cloud: cloud)
                } label: {
                    Text("网页成绩")
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                if isReady && (!store.scores.isEmpty || !store.historicalClears.isEmpty) {
                    Button("删除成绩") { showsDeleteScores = true }
                        .tint(Ink.color(Ink.dangerText))
                }
            }
        }
        .sheet(isPresented: $showsDeleteScores) {
            DeleteScoresSheet()
        }
        .sheet(isPresented: $showsBest50) {
            Best50PreviewSheet(friendID: friendID, hideFriendID: $hideFriendID)
        }
        .scoreDeletionConfirmation($deletionPrompt)
    }

    private var metrics: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        return VStack(alignment: .leading, spacing: 8) {
            layout {
                metric("表格估算 PTT", value: store.localBest.estimateText)
                metric("已录谱面", value: store.localBest.recordedCount.formatted())
            }
            Text("沿用 Excel 计分，通关加 0.2，前 10 名计两次。")
                .font(.subheadline)
                .foregroundStyle(Ink.color(Ink.muted))
        }
    }

    private func metric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(Ink.color(Ink.muted))
            Text(value)
                .font(.title2.bold().monospacedDigit())
        }
        .catalogCard()
        .accessibilityElement(children: .combine)
    }

    private func rankingRow(_ entry: RankedScore, rank: Int) -> some View {
        NavigationLink(value: entry.chart.id) {
            BestScoreCard(entry: entry, rank: rank, record: store.records[entry.id], historical: store.historicalClears[entry.id])
        }
        .bestListRow()
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                requestDeletion(entry)
            } label: {
                Label("删除成绩", systemImage: "trash")
            }
            .tint(.red)
        }
        .contextMenu {
            Button(role: .destructive) {
                requestDeletion(entry)
            } label: {
                Label("删除成绩", systemImage: "trash")
            }
        }
    }

    private func requestDeletion(_ entry: RankedScore) {
        guard let record = store.scores[entry.chart.id] else { return }
        deletionPrompt = ScoreDeletionPrompt(song: entry.song, chart: entry.chart, record: record)
    }

    @ViewBuilder
    private func loadStatus(_ state: AppStore.LoadState, resource: String, retry: @escaping () -> Void) -> some View {
        switch state {
        case .loading:
            ProgressView("正在读取\(resource)…")
                .catalogCard()
                .bestListRow()
        case let .failed(message):
            VStack(alignment: .leading, spacing: 8) {
                Text("无法读取\(resource)")
                    .font(.headline)
                    .foregroundStyle(Ink.color(Ink.dangerText))
                Text(message)
                    .foregroundStyle(Ink.color(Ink.muted))
                Button("重试", action: retry)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityLabel("重试读取\(resource)")
            }
            .catalogCard()
            .bestListRow()
        case .ready:
            EmptyView()
        }
    }
}

private struct BestScoreCard: View {
    let entry: RankedScore
    let rank: Int
    let record: ScoreRecord?
    let historical: HistoricalClear?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        return layout {
            Text("#\(rank)")
                .font(.headline.monospacedDigit())
                .foregroundStyle(Ink.color(Ink.primary))
                .accessibilityLabel("第 \(rank) 名")
            VStack(alignment: .leading, spacing: 6) {
                Text(entry.chart.displayTitle(in: entry.song))
                    .font(.headline)
                Text(entry.chart.difficultyLabel)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(entry.chart.difficulty.color)
                if let record {
                    HStack {
                        Text(historical == nil && record.highScore == record.bestClear ? "最高分 · 最佳通关" : "最高分那局")
                        ClearBadge(type: record.highScore.clearType)
                    }.font(.subheadline)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { scoreAndGrade }
                    VStack(alignment: .leading, spacing: 4) { scoreAndGrade }
                }
                Text("单曲评级 \(entry.rating.formatted(.number.precision(.fractionLength(4))))")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Ink.color(Ink.muted))
                JudgmentLabelsView(judgments: entry.record.judgments)
                if let historical {
                    HistoricalClearView(clear: historical)
                } else if let record, record.highScore != record.bestClear {
                    HStack {
                        Text("最佳通关那局")
                        ClearBadge(type: record.bestClear.clearType)
                        Text(formattedScore(record.bestClear.score)).monospacedDigit()
                    }.font(.subheadline)
                }
            }
        }
        .catalogCard()
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }

    private var scoreAndGrade: some View {
        Group {
            Text(formattedScore(entry.record.value))
                .font(.title3.bold().monospacedDigit())
            GradeIcon(score: entry.record.value)
        }
    }
}

private extension View {
    func bestListRow() -> some View {
        listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}
