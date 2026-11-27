import ArcaeaCore
import SwiftUI

struct ScoreDeletionPrompt {
    let song: Song
    let chart: Chart
    let record: LocalScore

    var message: String {
        var title = chart.displayTitle(in: song)
        if chart.variant != nil { title += "\n归在「\(song.title)」下" }
        return "\(title)\n\(chart.difficultyLabel)\n当前分数 \(formattedScore(record.value))"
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
                Text(selected.message)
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
            try store.deleteScore(chartId: selected.chart.id)
            deletionError = nil
        } catch {
            deletionError = error.localizedDescription
        }
    }
}
