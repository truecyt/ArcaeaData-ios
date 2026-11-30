import ArcaeaCore
import SwiftUI

struct PracticeListItem: Identifiable {
    let chartID: Int
    let plan: ChartPlan
    let song: Song?
    let chart: Chart?
    let record: LocalScore?
    var id: Int { chartID }
    var title: String {
        guard let chart, let song else { return "未收录谱面 #\(chartID)" }
        return chart.displayTitle(in: song)
    }
    var status: PracticeTargetStatus { PracticeGoals.status(plan: plan, chart: chart, record: record) }

    init(chartID: Int, plan: ChartPlan, songs: [Song], record: LocalScore?) {
        self.chartID = chartID
        self.plan = plan
        self.record = record
        song = songs.first { $0.charts.contains { $0.id == chartID } }
        chart = song?.charts.first { $0.id == chartID }
    }

    func matches(query: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return true }
        if text == String(chartID) || text == "#\(chartID)" { return true }
        guard let chart, let song else { return title.localizedCaseInsensitiveContains(text) }
        let candidate = Song(id: song.id, title: song.title, artist: song.artist, pack: song.pack, charts: [chart])
        return !CatalogFilter.filter(songs: [candidate], query: .init(text: text)).isEmpty
    }
}

enum PracticeListFilter: String, CaseIterable, Identifiable {
    case all, favorites, pending, achieved
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return "全部"
        case .favorites: return "收藏"
        case .pending: return "待练"
        case .achieved: return "已达成"
        }
    }

    func includes(_ item: PracticeListItem) -> Bool {
        switch self {
        case .all: return true
        case .favorites: return item.plan.favorite
        case .pending: return item.plan.hasTarget && item.status != .achieved
        case .achieved: return item.status == .achieved
        }
    }
}

@MainActor
struct PracticeListView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var query = ""
    @State private var filter = PracticeListFilter.all
    @State private var errorMessage: String?
    @State private var removal: PracticeListItem?

    private var items: [PracticeListItem] {
        store.plans.map { chartID, plan in
            PracticeListItem(chartID: chartID, plan: plan, songs: store.snapshot.songs, record: store.scores[chartID])
        }.filter { filter.includes($0) && $0.matches(query: query) }.sorted { $0.chartID < $1.chartID }
    }

    var body: some View {
        List {
            Section {
                NavigationLink {
                    PracticeSyncView(cloud: store.cloud)
                } label: {
                    Label("收藏与目标同步", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            Section {
                Picker("清单筛选", selection: $filter) {
                    ForEach(PracticeListFilter.allCases) { filter in Text(filter.label).tag(filter) }
                }
                .pickerStyle(.menu)
            }
            switch store.scoresState {
            case .loading:
                ProgressView("正在读取收藏与目标…")
            case let .failed(message):
                Text("无法读取本机清单。\(message)").foregroundStyle(Ink.color(Ink.dangerText))
                Button(action: store.retryScores) {
                    Text("重试")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
            case .ready:
                catalogStatus
                if items.isEmpty {
                    Text(store.plans.isEmpty ? "尚无收藏或目标。可在曲库收藏谱面，或在谱面详情设置目标。" : "没有符合当前筛选和搜索的谱面。")
                        .foregroundStyle(Ink.color(Ink.muted))
                }
                ForEach(items) { item in planRow(item) }
            }
        }
        .frame(maxWidth: 712)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scrollContentBackground(.hidden)
        .foregroundStyle(Ink.color(Ink.text))
        .background(Ink.color(Ink.background).ignoresSafeArea())
        .navigationTitle("待练与收藏")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "曲名、曲师、曲包或谱面编号")
        .alert("无法更新清单", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
        .confirmationDialog("移除此谱面的收藏和目标？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }), titleVisibility: .visible) {
            if let item = removal {
                Button("移除 #\(item.chartID) 的收藏和目标", role: .destructive) { remove(item) }
            }
            Button("取消", role: .cancel) { removal = nil }
        } message: { Text(removal?.title ?? "") }
    }

    @ViewBuilder
    private var catalogStatus: some View {
        switch store.catalogState {
        case .ready: EmptyView()
        case .loading: ProgressView("正在读取曲库，收藏和目标仍保留…")
        case let .failed(message):
            Text("无法读取曲库。\(message)").foregroundStyle(Ink.color(Ink.dangerText))
            Button(action: store.retryCatalog) {
                Text("重试曲库")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
    }

    private func planRow(_ item: PracticeListItem) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        return VStack(alignment: .leading, spacing: 10) {
            if let song = item.song, let chart = item.chart, store.catalogState == .ready {
                NavigationLink {
                    ChartDetailView(song: song, chartId: chart.id)
                } label: { summary(item) }
                .buttonStyle(.plain)
                layout {
                    Button {
                        do { try store.setFavorite(chart: chart, favorite: !item.plan.favorite) }
                        catch { errorMessage = error.localizedDescription }
                    } label: {
                        Label(item.plan.favorite ? "取消收藏" : "收藏", systemImage: item.plan.favorite ? "star.fill" : "star")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    removeButton(item)
                }
            } else {
                summary(item)
                if store.catalogState == .ready {
                    Text("当前曲库未收录此编号，可保留等待曲库更新，或移除本机计划。")
                        .font(.footnote).foregroundStyle(Ink.color(Ink.muted))
                }
                removeButton(item)
            }
        }
        .padding(.vertical, 6)
        .listRowBackground(Ink.color(Ink.surface))
    }

    private func summary(_ item: PracticeListItem) -> some View {
        let catalogReady = store.catalogState == .ready
        return VStack(alignment: .leading, spacing: 6) {
            Label(item.chart == nil && !catalogReady ? "谱面 #\(item.chartID)" : item.title,
                  systemImage: item.plan.favorite ? "star.fill" : "music.note")
                .font(.headline)
            Text(item.chart.map { "\($0.difficultyLabel) · #\(item.chartID)" } ?? "#\(item.chartID)")
                .font(.subheadline).foregroundStyle(Ink.color(Ink.muted))
            Text(PracticePlanText.target(item.plan)).font(.subheadline)
            Text(catalogReady || !item.plan.hasTarget ? PracticePlanText.status(item.status) : "读取曲库后显示达成状态")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(item.status == .achieved ? Ink.color(Ink.primary) : Ink.color(Ink.muted))
            if let record = item.record {
                Text("当前 \(formattedScore(record.value)) · \(PracticeFutureClear(record: record).label)")
                    .font(.subheadline.monospacedDigit())
            } else {
                Text("尚无实际成绩").font(.subheadline).foregroundStyle(Ink.color(Ink.muted))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func removeButton(_ item: PracticeListItem) -> some View {
        Button(role: .destructive) { removal = item } label: {
            Label("移除计划", systemImage: "trash")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("移除 \(item.title) 的收藏和目标")
    }

    private func remove(_ item: PracticeListItem) {
        do { try store.clearPlan(chartID: item.chartID); removal = nil }
        catch { removal = nil; errorMessage = error.localizedDescription }
    }
}
