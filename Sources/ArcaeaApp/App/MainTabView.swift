import ArcaeaCore
import SwiftUI

@MainActor
struct MainTabView: View {
    var body: some View {
        TabView {
            Group {
                NavigationStack {
                    LibraryView()
                }
                .tabItem { Label("曲库", systemImage: "music.note.list") }

                NavigationStack {
                    LocalBestSummaryView()
                }
                .tabItem { Label("查分", systemImage: "chart.bar") }
            }
            .toolbarBackground(Ink.color(Ink.surface), for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
        }
    }
}

@MainActor
private struct LocalBestSummaryView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                switch store.scoresState {
                case .loading:
                    ProgressView("正在读取本地成绩…")
                case let .failed(message):
                    Text("无法读取本地成绩").font(.headline)
                    Text(message).foregroundStyle(Ink.color(Ink.muted))
                    Button("重试", action: store.retryScores)
                case .ready:
                    LabeledContent("已录谱面", value: store.localBest.recordedCount.formatted())
                }
            }
            .frame(maxWidth: 680)
            .padding()
            .frame(maxWidth: .infinity)
        }
        .background(Ink.color(Ink.background).ignoresSafeArea())
        .navigationTitle("本地查分")
    }
}
