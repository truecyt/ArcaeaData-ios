import ArcaeaCore
import SwiftUI

struct ScoreDeletionPrompt {
    let chartID: Int
    let message: String

    init(song: Song, chart: Chart, record: LocalScore?) {
        chartID = chart.id
        var title = chart.displayTitle(in: song)
        if chart.variant != nil { title += "\n归在「\(song.title)」下" }
        message = "\(title)\n\(chart.difficultyLabel)\n" + Self.scoreText(record)
    }

    init(chartID: Int, record: LocalScore?) {
        self.chartID = chartID
        message = "谱面 #\(chartID)\n当前曲库未收录\n" + Self.scoreText(record)
    }

    static func scoreText(_ record: LocalScore?) -> String {
        record.map { "当前分数 \(formattedScore($0.value))" } ?? "仅有历史通关，分数未知"
    }
}

extension View {
    @MainActor
    func scoreDeletionConfirmation(_ prompt: Binding<ScoreDeletionPrompt?>) -> some View {
        modifier(ScoreDeletionConfirmation(prompt: prompt))
    }
}

@MainActor
private struct ScoreDeletionConfirmation: ViewModifier {
    @EnvironmentObject private var store: AppStore
    @Binding var prompt: ScoreDeletionPrompt?
    @State private var deletionError: String?

    private var isPresented: Binding<Bool> {
        Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })
    }

    func body(content: Content) -> some View {
        content
            .alert("删除成绩", isPresented: isPresented, presenting: prompt) { selected in
                Button("删除成绩", role: .destructive) { delete(selected) }
                Button("取消", role: .cancel) {}
            } message: { selected in
                Text("\(selected.message)\n将一并删除该谱面的最高分和最佳通关纪录。可从成绩历史撤销。")
            }
            .safeAreaInset(edge: .bottom) {
                if let deletionError {
                    HStack(alignment: .top) {
                        Label("删除成绩失败。\(deletionError)", systemImage: "exclamationmark.circle")
                            .foregroundStyle(Ink.color(Ink.dangerText))
                        Spacer()
                        Button("关闭") { self.deletionError = nil }
                    }
                    .font(.subheadline)
                    .padding()
                    .frame(maxWidth: .infinity)
                    .background(Ink.color(Ink.surface))
                }
            }
    }

    private func delete(_ selected: ScoreDeletionPrompt) {
        do {
            try store.deleteScore(chartId: selected.chartID)
            deletionError = nil
        } catch {
            deletionError = error.localizedDescription
        }
    }
}
