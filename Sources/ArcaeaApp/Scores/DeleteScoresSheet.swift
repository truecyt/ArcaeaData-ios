import ArcaeaCore
import Foundation
import SwiftUI

struct ScoreDeletionSearch {
    struct Match: Identifiable {
        let song: Song
        let chart: Chart
        let record: LocalScore?

        var id: Int { chart.id }
    }

    let matches: [Match]
    let unavailableIDs: [Int]

    init(songs: [Song], scores: [Int: LocalScore], historicalClears: [Int: HistoricalClear] = [:], query: String) {
        let needle = Self.normalize(query)
        let exactID = needle.first == "#" ? Int(needle.dropFirst()) : Int(needle)
        var unavailable = Set(scores.keys).union(historicalClears.keys)
        matches = songs.flatMap { song in
            song.charts.compactMap { chart -> Match? in
                guard unavailable.remove(chart.id) != nil else { return nil }
                guard Self.chartMatches(chart, in: song, needle: needle, exactID: exactID) else { return nil }
                return Match(song: song, chart: chart, record: scores[chart.id])
            }
        }
        unavailableIDs = unavailable.filter { needle.isEmpty || $0 == exactID }.sorted()
    }

    private static func chartMatches(_ chart: Chart, in song: Song, needle: String, exactID: Int?) -> Bool {
        if needle.isEmpty { return true }
        if let exactID { return chart.id == exactID }

        return [
            song.title, chart.displayTitle(in: song),
            song.pack, chart.displayPack(in: song),
            chart.difficultyLabel, "\(chart.difficulty.label) \(chart.level)"
        ].contains { normalize($0).contains(needle) }
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

@MainActor
struct DeleteScoresSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var deletionPrompt: ScoreDeletionPrompt?

    var body: some View {
        let search = ScoreDeletionSearch(songs: store.snapshot.songs, scores: store.scores, historicalClears: store.historicalClears, query: query)
        NavigationStack {
            List {
                if search.matches.isEmpty && search.unavailableIDs.isEmpty {
                    Text(store.scores.isEmpty && store.historicalClears.isEmpty ? "暂无本地成绩" : "未找到符合条件的成绩")
                        .foregroundStyle(Ink.color(Ink.muted))
                        .listRowBackground(Ink.color(Ink.surface))
                }
                ForEach(search.matches) { item in
                    deletionRow(ScoreDeletionPrompt(song: item.song, chart: item.chart, record: item.record)) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.chart.displayTitle(in: item.song))
                                .font(.headline)
                            Text(item.chart.displayPack(in: item.song))
                                .font(.subheadline)
                                .foregroundStyle(Ink.color(Ink.muted))
                            Text(item.chart.difficultyLabel)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(item.chart.difficulty.color)
                            Text("谱面编号 \(String(item.chart.id)) · \(ScoreDeletionPrompt.scoreText(item.record))")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(Ink.color(Ink.muted))
                        }
                    }
                }
                if !search.unavailableIDs.isEmpty {
                    Section {
                        ForEach(search.unavailableIDs, id: \.self) { id in
                            deletionRow(ScoreDeletionPrompt(chartID: id, record: store.scores[id])) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("谱面 #\(String(id))")
                                        .font(.headline)
                                    Text(ScoreDeletionPrompt.scoreText(store.scores[id]))
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(Ink.color(Ink.muted))
                                }
                            }
                        }
                    } header: {
                        Text("当前曲库未收录")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .foregroundStyle(Ink.color(Ink.text))
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .navigationTitle("删除成绩")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "曲名、曲包、难度或谱面编号")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .toolbarBackground(Ink.color(Ink.background), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .scoreDeletionConfirmation($deletionPrompt)
    }

    private func deletionRow<Label: View>(
        _ prompt: ScoreDeletionPrompt,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button {
            deletionPrompt = prompt
        } label: {
            label()
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityHint("打开删除确认")
        .listRowBackground(Ink.color(Ink.surface))
    }
}
