import ArcaeaCore
import Foundation
import SwiftUI

@MainActor
final class AppStore: ObservableObject {
    enum LoadState: Equatable {
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var snapshot = CatalogSnapshot.empty
    @Published private(set) var scores: [Int: LocalScore] = [:]
    @Published private(set) var localBest = LocalBest.from(songs: [], scores: [:])
    @Published private(set) var catalogState: LoadState = .loading
    @Published private(set) var scoresState: LoadState = .loading

    let coverCache: CoverImageCache

    private let catalogRepository: CatalogRepository
    private let scoresDatabaseURL: URL
    private var scoreStore: ScoreStore?

    init(
        catalogRepository: CatalogRepository = CatalogRepository(),
        scoresDatabaseURL: URL = FilePaths.scoresDB,
        coverCache: CoverImageCache = CoverImageCache(cacheDirectory: FilePaths.coversCacheDir, session: .shared)
    ) {
        self.catalogRepository = catalogRepository
        self.scoresDatabaseURL = scoresDatabaseURL
        self.coverCache = coverCache
    }

    func load() {
        loadCatalog()
        loadScores()
    }

    func retryCatalog() {
        guard case .failed = catalogState else { return }
        catalogState = .loading
        loadCatalog()
    }

    func retryScores() {
        guard case .failed = scoresState else { return }
        scoresState = .loading
        loadScores()
    }

    func saveScore(chart: Chart, score: Int, judgments: Judgments?, cleared: Bool?) throws {
        guard let scoreStore else { throw ScoresUnavailable() }
        let updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        try scoreStore.save(chart: chart, score: score, judgments: judgments, cleared: cleared, updatedAt: updatedAt)
        scores[chart.id] = LocalScore(value: score, judgments: judgments, cleared: cleared, updatedAt: updatedAt)
        rebuildBest()
    }

    func deleteScore(chartId: Int) throws {
        guard let scoreStore else { throw ScoresUnavailable() }
        try scoreStore.delete(chartId: chartId)
        scores.removeValue(forKey: chartId)
        rebuildBest()
    }

    private func loadCatalog() {
        guard catalogState == .loading else { return }
        do {
            snapshot = try catalogRepository.loadSnapshot()
            rebuildBest()
            catalogState = .ready
        } catch {
            catalogState = .failed(error.localizedDescription)
        }
    }

    private func loadScores() {
        guard scoresState == .loading else { return }
        do {
            let store = try ScoreStore(databaseURL: scoresDatabaseURL)
            scores = try store.allScores()
            scoreStore = store
            rebuildBest()
            scoresState = .ready
        } catch {
            scoresState = .failed(error.localizedDescription)
        }
    }

    private func rebuildBest() {
        localBest = LocalBest.from(songs: snapshot.songs, scores: scores)
    }

    private struct ScoresUnavailable: LocalizedError {
        var errorDescription: String? { "本地成绩库暂不可用。" }
    }
}
