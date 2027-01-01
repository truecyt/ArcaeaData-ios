import ArcaeaCore
import Foundation
import SwiftUI

@MainActor
final class AppStore: ObservableObject {
    let cloud = CloudStore()
    enum LoadState: Equatable {
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var snapshot = CatalogSnapshot.empty
    private struct CommittedLocalState {
        var records: [Int: ScoreRecord] = [:]
        var historicalClears: [Int: HistoricalClear] = [:]
        var scores: [Int: LocalScore] = [:]
        var plans: [Int: ChartPlan] = [:]
        var history: [ScoreHistoryVersion] = []
        var best = LocalBest.from(songs: [], scores: [:])
    }

    @Published private var committedLocalState = CommittedLocalState()
    var scores: [Int: LocalScore] { committedLocalState.scores }
    var records: [Int: ScoreRecord] { committedLocalState.records }
    var historicalClears: [Int: HistoricalClear] { committedLocalState.historicalClears }
    var plans: [Int: ChartPlan] { committedLocalState.plans }
    var history: [ScoreHistoryVersion] { committedLocalState.history }
    var localBest: LocalBest { committedLocalState.best }
    @Published private(set) var catalogState: LoadState = .loading
    @Published private(set) var scoresState: LoadState = .loading
    @Published private(set) var lastCatalogCheck: Date?
    @Published private(set) var catalogUpdateMessage: String?
    @Published private(set) var isCheckingCatalog = false
    @Published private(set) var precacheProgress: PrecacheProgress?
    @Published private(set) var isPrecaching = false
    @Published private(set) var isCancellingPrecache = false
    @Published private(set) var coverCacheStats = CoverCacheStats(fileCount: 0, totalBytes: 0)
    @Published private(set) var isClearingCoverCache = false
    @Published private(set) var coverCacheError: String?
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
    let scoresDatabaseURL: URL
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

    func saveScore(
        chart: Chart, score: Int, judgments: Judgments?, cleared: Bool?, source: ScoreHistorySource = .manual
    ) throws {
        try mutateLocalState { store in
            try store.save(chart: chart, score: score, judgments: judgments, cleared: cleared,
                           updatedAt: ScoreStore.currentTimestamp(), source: source)
        }
    }

    func deleteScore(chartId: Int) throws {
        try mutateLocalState { try $0.delete(chartId: chartId) }
    }

    func savePlay(chart: Chart, play: ScorePlay, correcting expected: ScorePlay? = nil, source: ScoreHistorySource = .manual) throws {
        try mutateLocalState { store in
            if let expected { try store.correct(chart: chart, expected: expected, replacement: play) }
            else { try store.addPlay(chart: chart, play: play, source: source) }
        }
    }

    func setFavorite(chart: Chart, favorite: Bool) throws {
        try mutateLocalState {
            try $0.setFavorite(chartID: chart.id, favorite: favorite, updatedAt: ScoreStore.currentTimestamp())
        }
    }

    func setTarget(
        chart: Chart, targetScore: Int? = nil, targetGrade: String? = nil, targetRating: Double? = nil
    ) throws {
        let current = snapshot.songs.lazy.flatMap(\.charts).first(where: { $0.id == chart.id }) ?? chart
        try mutateLocalState {
            try $0.setTarget(chart: current, score: targetScore, grade: targetGrade, rating: targetRating,
                             updatedAt: ScoreStore.currentTimestamp())
        }
    }

    func clearTarget(chartID: Int) throws {
        try mutateLocalState { try $0.clearTarget(chartID: chartID, updatedAt: ScoreStore.currentTimestamp()) }
    }

    func clearPlan(chartID: Int) throws {
        try mutateLocalState { try $0.removePlan(chartID: chartID) }
    }

    func readPracticeSyncState(identity: PracticeSyncIdentity) throws -> PracticeSyncRead {
        guard let scoreStore else { throw ScoresUnavailable() }
        return try scoreStore.readPracticeSyncState(identity: identity)
    }

    @discardableResult
    func acknowledgePracticeSync(
        context: PracticeSyncContext, plan: PracticeMergePlan, acceptedRevision: Int64
    ) throws -> PracticeSyncAcknowledgment {
        var result: PracticeSyncAcknowledgment?
        try mutateLocalState {
            result = try $0.acknowledgePracticeSync(context: context, plan: plan, acceptedRevision: acceptedRevision)
        }
        guard let result else { throw ScoresUnavailable() }
        return result
    }

    func historyDetail(id: Int64) throws -> ScoreHistoryDetail {
        guard let scoreStore else { throw ScoresUnavailable() }
        return try scoreStore.historyDetail(id: id)
    }

    func previewHistoryRestore(historyID: Int64) throws -> ScoreRestorePreview {
        try refreshLocalState()
        guard let scoreStore else { throw ScoresUnavailable() }
        return try scoreStore.previewRestore(historyID: historyID)
    }

    func restoreHistory(_ preview: ScoreRestorePreview, selectedChartIDs: Set<Int>? = nil, restorePlans: Bool? = nil) throws {
        try mutateLocalState {
            try $0.restore(preview, selectedChartIDs: selectedChartIDs, restorePlans: restorePlans)
        }
    }

    func exportBackup() throws -> Data {
        guard let scoreStore else { throw ScoresUnavailable() }
        return try scoreStore.encodeBackup()
    }

    func previewBackupRestore(data: Data) throws -> ScoreBackupRestorePreview {
        try refreshLocalState()
        guard let scoreStore else { throw ScoresUnavailable() }
        return try scoreStore.previewBackupRestore(data: data)
    }

    func previewBackupRestore(fileURL: URL) throws -> ScoreBackupRestorePreview {
        try previewBackupRestore(data: ScoreBackupDocument.readBounded(from: fileURL))
    }

    func restoreBackup(_ preview: ScoreBackupRestorePreview, selectedChartIDs: Set<Int>? = nil, restorePlans: Bool? = nil) throws {
        try mutateLocalState {
            try $0.restoreBackup(preview, selectedChartIDs: selectedChartIDs, restorePlans: restorePlans)
        }
    }

    func previewSt3Import(fileURL: URL) async throws -> St3ImportPreview {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
        let report = try await St3Parser.parse(fileURL: fileURL, catalog: snapshot)
        try Task.checkCancellation()
        let url = scoresDatabaseURL
        return try await Task.detached(priority: .userInitiated) {
            try ScoreStore(databaseURL: url).previewSt3Import(report)
        }.value
    }

    func commitSt3Import(_ preview: St3ImportPreview) async throws {
        let url = scoresDatabaseURL
        try await Task.detached(priority: .userInitiated) {
            try ScoreStore(databaseURL: url).commitSt3Import(preview)
        }.value
        try refreshLocalState()
    }

    func refreshLocalState() throws {
        guard let scoreStore else { throw ScoresUnavailable() }
        let state = try scoreStore.readState()
        committedLocalState = CommittedLocalState(
            records: state.records, historicalClears: state.historicalClears, scores: state.scores, plans: state.plans, history: state.history,
            best: LocalBest.from(songs: snapshot.songs, scores: state.scores)
        )
        scoresState = .ready
    }

    private func mutateLocalState(_ mutation: (ScoreStore) throws -> Void) throws {
        guard let scoreStore else { throw ScoresUnavailable() }
        do {
            try mutation(scoreStore)
            try refreshLocalState()
        } catch {
            do {
                try refreshLocalState()
            } catch {
                scoresState = .failed(error.localizedDescription)
            }
            throw error
        }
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

    func refreshCoverCacheStats() async {
        coverCacheStats = await coverCache.cacheStats()
    }

    func clearCoverCache() async {
        guard !isClearingCoverCache else { return }
        isClearingCoverCache = true
        defer { isClearingCoverCache = false }
        coverCacheError = nil
        cancelCoverPrecache()
        await precacheTask?.value
        await retiringCache?.value
        precacheProgress = nil
        do {
            try await coverCache.clearDiskCache()
        } catch {
            coverCacheError = "清理曲绘缓存失败。\(error.localizedDescription)"
        }
        await refreshCoverCacheStats()
    }

    func startCoverPrecache() {
        beginCoverPrecache(urls: snapshot.covers.allUrls())
    }

    func retryFailedCoverPrecache() {
        guard let urls = precacheProgress?.failedURLs, !urls.isEmpty else { return }
        beginCoverPrecache(urls: urls)
    }

    private func beginCoverPrecache(urls: [String]) {
        guard !isPrecaching, !isClearingCoverCache, catalogState == .ready else { return }
        let cache = coverCache
        let retiring = retiringCache
        let id = UUID()
        precacheID = id
        precacheProgress = nil
        coverCacheError = nil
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
            if !isClearingCoverCache { await refreshCoverCacheStats() }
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

    func fetchMissingCovers(
        _ urls: [String], onProgress: @Sendable (PrecacheProgress) -> Void
    ) async -> PrecacheResult {
        await retiringCache?.value
        let result = await coverCache.precache(urls: urls, onProgress: onProgress)
        await refreshCoverCacheStats()
        return result
    }

    func generateBest50Image(now: Date = Date(), friendID: String = "", hideFriendID: Bool = false) async throws -> URL {
        try await generateBest50Poster(now: now, friendID: friendID, hideFriendID: hideFriendID).fileURL
    }

    func generateBest50Poster(
        now: Date = Date(), friendID: String = "", hideFriendID: Bool = false
    ) async throws -> Best50RenderOutput {
        let icons = GradeIcon.images.compactMapValues(\.cgImage)
        return try await Best50Renderer.generatePNGWithReport(
            best: localBest, covers: snapshot.covers, coverCache: coverCache, gradeIconProvider: { icons[$0] },
            outputDirectory: FilePaths.best50CacheDir, now: now, friendID: friendID, hideFriendID: hideFriendID
        )
    }

    private func loadScores() {
        guard scoresState == .loading else { return }
        do {
            let store = try ScoreStore(databaseURL: scoresDatabaseURL)
            scoreStore = store
            try refreshLocalState()
        } catch {
            scoresState = .failed(error.localizedDescription)
        }
    }

    private func rebuildBest() {
        var next = committedLocalState
        next.best = LocalBest.from(songs: snapshot.songs, scores: next.scores)
        committedLocalState = next
    }

    private struct ScoresUnavailable: LocalizedError {
        var errorDescription: String? { "本地成绩库暂不可用。" }
    }
}
