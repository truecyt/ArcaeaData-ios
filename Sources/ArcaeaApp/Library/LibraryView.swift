import ArcaeaCore
import SwiftUI

@MainActor
struct LibraryView: View {
    private enum Sheet: String, Identifiable {
        case filters, data
        var id: String { rawValue }
    }

    @EnvironmentObject private var store: AppStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var searchFocused: Bool
    @ScaledMetric(relativeTo: .subheadline) private var chartActionWidth: CGFloat = 170
    @State private var query = CatalogFilter.Query()
    @State private var sheet: Sheet?
    @State private var errorMessage: String?

    var body: some View {
        Group {
            switch store.catalogState {
            case .loading:
                ProgressView("正在读取曲库…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .failed(message):
                VStack(alignment: .leading, spacing: 12) {
                    Text("无法读取曲库").font(.headline)
                    Text(message).foregroundStyle(Ink.color(Ink.muted))
                    Button("重试", action: store.retryCatalog)
                }
                .frame(maxWidth: 680)
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                library
            }
        }
        .foregroundStyle(Ink.color(Ink.text))
        .background(Ink.color(Ink.background).ignoresSafeArea())
        .navigationTitle("Arcaea 曲库")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Ink.color(Ink.background), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                NavigationLink {
                    PracticeListView()
                } label: {
                    Label("待练", systemImage: "star.square")
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("数据") {
                    searchFocused = false
                    sheet = .data
                }
            }
        }
        .sheet(item: $sheet) { selected in
            switch selected {
            case .filters:
                LibraryFilterSheet(songs: store.snapshot.songs, query: $query)
            case .data:
                CatalogDataSheet()
            }
        }
        .alert("无法更新收藏", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private var library: some View {
        let songs = store.snapshot.songs
        let matches = CatalogFilter.filter(songs: songs, query: query)
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(summary(songs: songs, resultCount: matches.count))
                    .font(.subheadline)
                    .foregroundStyle(Ink.color(Ink.muted))
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    searchField
                    Button {
                        searchFocused = false
                        sheet = .filters
                    } label: {
                        Label("筛选", systemImage: query.hasFilters
                              ? "line.3.horizontal.decrease.circle.fill"
                              : "line.3.horizontal.decrease.circle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityValue(query.hasFilters ? "已启用" : "未启用")
                }
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if matches.isEmpty {
                        Text(songs.isEmpty ? "曲库暂无曲目" : "未找到符合条件的曲目")
                            .foregroundStyle(Ink.color(Ink.muted))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                    }
                    ForEach(matches, id: \.song.id) { match in
                        VStack(alignment: .leading, spacing: 0) {
                            NavigationLink {
                                ChartDetailView(song: match.song, chartId: initialChartID(for: match))
                            } label: {
                                LibrarySongCard(song: match.song, covers: store.snapshot.covers, cache: store.coverCache)
                            }
                            .buttonStyle(.plain)
                            LazyVGrid(columns: dynamicTypeSize.isAccessibilitySize ? [GridItem(.flexible())]
                                      : [GridItem(.adaptive(minimum: chartActionWidth), spacing: 8)], spacing: 4) {
                                ForEach(match.song.charts) { chart in
                                    chartActions(chart, song: match.song)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.bottom, 10)
                        }
                        .background(PackPalette.gradient(for: match.song.pack), in: RoundedRectangle(cornerRadius: 16))
                    }
                }
                .frame(maxWidth: 680)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func chartActions(_ chart: Chart, song: Song) -> some View {
        let favorite = store.plans[chart.id]?.favorite == true
        return HStack(spacing: 4) {
            NavigationLink {
                ChartDetailView(song: song, chartId: chart.id)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(chart.difficultyLabel).font(.subheadline.weight(.semibold))
                    if chart.variant != nil { Text(chart.displayTitle(in: song)).font(.caption) }
                }
                .foregroundStyle(chart.difficulty.color)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                do { try store.setFavorite(chart: chart, favorite: !favorite) }
                catch { errorMessage = error.localizedDescription }
            } label: {
                Image(systemName: favorite ? "star.fill" : "star")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.scoresState != .ready)
            .accessibilityLabel("\(favorite ? "取消收藏" : "收藏") \(chart.displayTitle(in: song)) \(chart.difficultyLabel)")
            .accessibilityValue(favorite ? "已收藏" : "未收藏")
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Ink.color(Ink.muted))
                .accessibilityHidden(true)
            TextField("曲名、曲师、曲包或谱面编号", text: $query.text)
                .accessibilityLabel("搜索曲库")
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit { searchFocused = false }
                .padding(.vertical, 6)
            if !query.text.isEmpty {
                Button {
                    query.text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Ink.color(Ink.muted))
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(Ink.color(Ink.surface), in: RoundedRectangle(cornerRadius: 12))
    }

    private func summary(songs: [Song], resultCount: Int) -> String {
        if query.hasFilters || !query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "找到 \(resultCount.formatted()) 首曲目"
        }
        let chartCount = songs.reduce(0) { $0 + $1.charts.count }
        return "\(songs.count.formatted()) 首曲目 · \(chartCount.formatted()) 张谱面"
    }

    private func initialChartID(for match: CatalogSearchMatch) -> Int {
        if let id = match.matchedChartId { return id }
        let song = match.song
        if query.hasFilters {
            var filters = query
            filters.text = ""
            // Reuse the catalog filter's chart rules without narrowing the detail's song.
            if let chart = song.charts.first(where: { chart in
                let candidate = Song(id: song.id, title: song.title, artist: song.artist, pack: song.pack, charts: [chart])
                return !CatalogFilter.filter(songs: [candidate], query: filters).isEmpty
            }) {
                return chart.id
            }
        }
        return song.charts.first(where: { $0.variant == nil })?.id ?? song.charts.first?.id ?? song.id
    }
}

private struct LibrarySongCard: View {
    let song: Song
    let covers: CoverIndex
    let cache: CoverImageCache

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var coverURL: String? {
        song.charts.lazy.filter { $0.variant == nil }.compactMap { covers.url(for: $0.id) }.first
    }

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
            CoverThumbnailView(title: song.title, pack: song.pack, url: coverURL, cache: cache, size: 72)
            VStack(alignment: .leading, spacing: 5) {
                Text(song.pack)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PackPalette.accent(for: song.pack))
                Text(song.title)
                    .font(.headline)
                    .foregroundStyle(Ink.color(Ink.text))
                Text(song.artist)
                    .font(.subheadline)
                    .foregroundStyle(Ink.color(Ink.muted))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }
}
