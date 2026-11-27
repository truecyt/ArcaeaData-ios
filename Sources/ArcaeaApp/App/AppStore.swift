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
    @Published private(set) var lastCatalogCheck: Date?
    @Published private(set) var catalogUpdateMessage: String?
    @Published private(set) var isCheckingCatalog = false
    @Published private(set) var precacheProgress: PrecacheProgress?
    @Published private(set) var isPrecaching = false
    @Published private(set) var isCancellingPrecache = false
    var isInOcrFlow = false {
        didSet {
            if !isInOcrFlow, let pendingSnapshot {
                self.pendingSnapshot = nil
                apply(pendingSnapshot)
            }
        }
    }

    private(set) var coverCache: CoverImageCache
    private(set) var catalogCheckTask: Task<Void, Never>?

    private let catalogRepository: CatalogRepository
    private let catalogSync: CatalogSync
    private let scoresDatabaseURL: URL
    private var scoreStore: ScoreStore?
    private var isLoadingCatalog = false
    private var checkingManually = false
    private var pendingSnapshot: CatalogSnapshot?
    private var precacheTask: Task<Void, Never>?
    private var precacheID: UUID?
    private var retiringCache: Task<Void, Never>?

    init(
        catalogRepository: CatalogRepository = CatalogRepository(),
        scoresDatabaseURL: URL = FilePaths.scoresDB,
        coverCache: CoverImageCache = CoverImageCache(cacheDirectory: FilePaths.coversCacheDir, session: .shared),
        catalogSync: CatalogSync = CatalogSync()
    ) {
        self.catalogRepository = catalogRepository
        self.scoresDatabaseURL = scoresDatabaseURL
        self.coverCache = coverCache
        self.catalogSync = catalogSync
    }

    func load() async {
        loadScores()
        await loadCatalog()
    }

    func retryCatalog() {
        guard case .failed = catalogState else { return }
        catalogState = .loading
        Task { await loadCatalog() }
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

    private func loadCatalog() async {
        guard catalogState == .loading, !isLoadingCatalog else { return }
        isLoadingCatalog = true
        defer { isLoadingCatalog = false }
        do {
            let local = try await readSnapshot()
            apply(local)
            catalogState = .ready
            beginCatalogCheck(manual: false)
        } catch {
            catalogState = .failed(error.localizedDescription)
        }
    }

    private func readSnapshot() async throws -> CatalogSnapshot {
        let repository = catalogRepository
        return try await Task.detached(priority: .utility) { try repository.loadSnapshot() }.value
    }

    private func apply(_ next: CatalogSnapshot) {
        cancelCoverPrecache()
        precacheID = nil
        precacheProgress = nil
        if coverCache.coversBaseUrl != next.covers.baseUrl {
            let old = coverCache
            coverCache = old.scoped(to: next.covers.baseUrl)
            let previous = retiringCache
            retiringCache = Task {
                await old.retire()
                await previous?.value
            }
        }
        snapshot = next
        rebuildBest()
    }

    func checkCatalogUpdate() async {
        if let task = catalogCheckTask {
            let alreadyManual = checkingManually
            await task.value
            if alreadyManual { return }
        }
        if catalogCheckTask == nil { beginCatalogCheck(manual: true) }
        await catalogCheckTask?.value
    }

    private func beginCatalogCheck(manual: Bool) {
        isCheckingCatalog = true
        checkingManually = manual
        if manual { catalogUpdateMessage = nil }
        catalogCheckTask = Task {
            if lastCatalogCheck == nil { lastCatalogCheck = await catalogSync.lastSuccessfulCheck() }
            let result = await catalogSync.sync(manual: manual)
            lastCatalogCheck = await catalogSync.lastSuccessfulCheck()
            switch result {
            case .notModified, .upToDate:
                if manual { catalogUpdateMessage = "曲库已是最新版本。" }
            case let .failed(message):
                if manual { catalogUpdateMessage = "检查失败。\(message)" }
            case .updated:
                do {
                    let updated = try await readSnapshot()
                    if isInOcrFlow {
                        pendingSnapshot = updated
                        if manual { catalogUpdateMessage = "已下载新曲库，结束识别后生效。" }
                    } else {
                        apply(updated)
                        catalogState = .ready
                        if manual { catalogUpdateMessage = "已更新至 \(updated.version)。" }
                    }
                } catch {
                    if manual { catalogUpdateMessage = "无法读取新曲库。\(error.localizedDescription)" }
                }
            }
            isCheckingCatalog = false
            checkingManually = false
            catalogCheckTask = nil
        }
    }

    func startCoverPrecache() {
        guard !isPrecaching, catalogState == .ready else { return }
        let urls = snapshot.covers.allUrls()
        let cache = coverCache
        let retiring = retiringCache
        let id = UUID()
        precacheID = id
        precacheProgress = nil
        isPrecaching = true
        precacheTask = Task {
            await retiring?.value
            let result = await cache.precache(urls: urls) { progress in
                Task { @MainActor in
                    guard self.precacheID == id, progress.done >= (self.precacheProgress?.done ?? 0) else { return }
                    self.precacheProgress = progress
                }
            }
            if precacheID == id { precacheProgress = result }
            precacheID = nil
            isCancellingPrecache = false
            isPrecaching = false
            precacheTask = nil
        }
    }

    func cancelCoverPrecache() {
        guard let precacheTask else { return }
        isCancellingPrecache = true
        precacheTask.cancel()
    }

    func generateBest50Image() async throws -> URL {
        let icons = GradeIcon.images.compactMapValues(\.cgImage)
        return try await Best50Renderer.generatePNG(best: localBest, covers: snapshot.covers, coverCache: coverCache,
                                                    gradeIconProvider: { icons[$0] }, outputDirectory: FilePaths.best50CacheDir,
                                                    now: Date())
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
