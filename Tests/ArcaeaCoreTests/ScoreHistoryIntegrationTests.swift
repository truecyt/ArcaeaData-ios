import ArcaeaCore
@testable import ArcaeaData
import Combine
import Foundation
import UIKit
import XCTest

final class ScoreHistoryIntegrationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    @MainActor
    func testManualOCRDeletionAndRestoreReloadOneCommittedState() async throws {
        let app = try await makeApp()
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        try app.saveScore(chart: chart, score: 9_000_000, judgments: nil, cleared: nil)
        let first = try XCTUnwrap(app.scores[chart.id])
        try app.saveScore(chart: chart, score: 9_800_000, judgments: nil, cleared: false, source: .ocr)
        try app.deleteScore(chartId: chart.id)
        XCTAssertEqual(app.history.map(\.source), [.delete, .ocr, .manual])
        let preview = try app.previewHistoryRestore(historyID: XCTUnwrap(app.history.first?.id))
        XCTAssertEqual(preview.diff.added.first?.score, 9_800_000)
        try app.restoreHistory(preview)
        XCTAssertEqual(app.scores[chart.id]?.value, 9_800_000)
        XCTAssertEqual(app.scores[chart.id]?.cleared, false)
        try assertCommitted(app)
        let earlier = try app.previewHistoryRestore(historyID: app.history[2].id)
        try app.restoreHistory(earlier)
        XCTAssertEqual(app.scores[chart.id], first)
        try assertCommitted(app)
    }

    @MainActor
    func testScoreEditorForwardsManualAndOCRSourcesWithRecoverableFullRecords() async throws {
        let app = try await makeApp()
        let song = try XCTUnwrap(app.snapshot.songs.first)
        let chart = try XCTUnwrap(song.charts.first)
        var draft = ScoreDraft(record: nil, notes: chart.notes)
        let range = try XCTUnwrap(JudgmentRange.from(notes: chart.notes, far: 0, lost: 1))
        let manualValue = try XCTUnwrap(range.fromShinyPure(3))
        let correctedValue = try XCTUnwrap(range.fromShinyPure(4))
        draft.score = String(manualValue)
        draft.far = "0"
        draft.lost = "1"
        draft.shinyPure = "3"
        draft.clearStatus = .cleared
        let manualEditor = ScoreEditorSheet(song: song, chart: chart, record: nil)
        try manualEditor.saveDraft(draft, to: app)
        let manual = try XCTUnwrap(app.scores[chart.id])
        XCTAssertEqual(manual.value, manualValue)
        XCTAssertEqual(manual.judgments, range.fromScore(manualValue))
        XCTAssertEqual(manual.cleared, true)
        XCTAssertEqual(app.history.first?.source, .manual)

        let coordinator = OcrFlowCoordinator(store: app)
        let correctedEditor = ScoreEditorSheet(song: song, chart: chart, record: nil, initialDraft: draft,
            ocrActions: coordinator.scoreEditorActions(chartId: chart.id, reading: nil, reviewTitle: nil))
        draft.score = String(correctedValue)
        draft.shinyPure = "4"
        draft.clearStatus = .failed
        try correctedEditor.saveDraft(draft, to: app)
        let corrected = try XCTUnwrap(app.scores[chart.id])
        XCTAssertEqual(corrected.value, correctedValue)
        XCTAssertEqual(corrected.judgments, range.fromScore(correctedValue))
        XCTAssertEqual(corrected.cleared, false)
        XCTAssertEqual(app.history.map(\.source), [.ocr, .manual])
        let beforeCorrection = try app.historyDetail(id: XCTUnwrap(app.history.first?.id))
        XCTAssertEqual(beforeCorrection.scores.first?.localScore, manual)
        try assertCommitted(app)

        draft = ScoreDraft(record: nil, notes: chart.notes)
        draft.score = "9800000"
        try correctedEditor.saveDraft(draft, to: app)
        XCTAssertEqual(app.scores[chart.id], corrected)
        XCTAssertEqual(app.records[chart.id]?.bestClear.localScore, manual)
        XCTAssertEqual(app.history.map(\.source), [.ocr, .manual])
        let expected = try XCTUnwrap(app.records[chart.id]?.highScore)
        let repair = ScoreEditorSheet(song: song, chart: chart, record: expected)
        try repair.saveDraft(draft, to: app)
        XCTAssertEqual(app.scores[chart.id], manual)
        XCTAssertThrowsError(try repair.saveDraft(draft, to: app))
        try app.restoreHistory(app.previewHistoryRestore(historyID: XCTUnwrap(app.history.first?.id)))
        XCTAssertEqual(app.scores[chart.id], corrected)
        let reopened = try await makeApp()
        XCTAssertEqual(reopened.scores, app.scores)
        XCTAssertEqual(reopened.history, app.history)
        try assertCommitted(reopened)
    }

    @MainActor
    func testNoOpSaveKeepsDatabaseTimestampInPublishedState() async throws {
        let app = try await makeApp()
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        let external = try ScoreStore(databaseURL: databaseURL)
        try external.save(chart: chart, score: 9_000_000, judgments: nil, cleared: true, updatedAt: 1)
        try app.refreshLocalState()
        let original = app.scores[chart.id]
        try app.saveScore(chart: chart, score: 9_000_000, judgments: nil, cleared: true)
        XCTAssertEqual(app.scores[chart.id], original)
        XCTAssertEqual(app.scores[chart.id]?.updatedAt, 1)
        XCTAssertEqual(app.history.count, 1)
        try assertCommitted(app)
    }

    @MainActor
    func testStaleRestoreRefreshesScoresPlansAndHistoryBeforeReportingError() async throws {
        let app = try await makeApp()
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        try app.saveScore(chart: chart, score: 9_000_000, judgments: nil, cleared: false)
        let preview = try app.previewHistoryRestore(historyID: XCTUnwrap(app.history.first?.id))
        let external = try ScoreStore(databaseURL: databaseURL)
        try external.save(chart: chart, score: 9_800_000, judgments: nil, cleared: true, updatedAt: 123)
        try external.setFavorite(chartID: chart.id, favorite: true, updatedAt: 124)
        XCTAssertThrowsError(try app.restoreHistory(preview)) { error in
            guard let storeError = error as? ScoreStore.StoreError, case .stalePreview = storeError else {
                return XCTFail("Unexpected error \(error)")
            }
        }
        XCTAssertEqual(app.scores[chart.id]?.value, 9_800_000)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
        try assertCommitted(app)
        let fresh = try app.previewHistoryRestore(historyID: preview.historyID)
        XCTAssertEqual(fresh.diff.deleted.first?.score, 9_800_000)
        try app.restoreHistory(fresh)
        XCTAssertTrue(app.scores.isEmpty)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
    }

    @MainActor
    func testNormalRestorePreservesFreshPlansAndIndependentEditingFields() async throws {
        let app = try await makeApp()
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        try app.saveScore(chart: chart, score: 9_000_000, judgments: nil, cleared: false)
        let preview = try app.previewHistoryRestore(historyID: XCTUnwrap(app.history.first?.id))
        let external = try ScoreStore(databaseURL: databaseURL)
        try external.setTarget(chart: chart, score: 9_800_000, updatedAt: 1)
        try app.setFavorite(chart: chart, favorite: true)
        XCTAssertEqual(app.plans[chart.id]?.targetScore, 9_800_000)
        try external.setFavorite(chartID: chart.id, favorite: false, updatedAt: 2)
        try app.setTarget(chart: chart, targetGrade: "EX+")
        XCTAssertEqual(app.plans[chart.id]?.favorite, false)
        try app.restoreHistory(preview)
        XCTAssertEqual(app.plans[chart.id]?.targetGrade, "EX+")
        XCTAssertTrue(app.scores.isEmpty)
        try assertCommitted(app)
        try app.clearTarget(chartID: chart.id)
        XCTAssertNil(app.plans[chart.id])
        try app.setFavorite(chart: chart, favorite: true)
        try app.clearPlan(chartID: chart.id)
        XCTAssertNil(app.plans[chart.id])
    }

    @MainActor
    func testTargetValidationResolvesCurrentCatalogInsteadOfStaleDetailChart() async throws {
        let app = try await makeApp()
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        let stale = Chart(id: chart.id, songId: chart.songId, difficulty: chart.difficulty, level: chart.level,
                          constant: chart.constant, notes: chart.notes + 100, version: chart.version, variant: chart.variant)
        XCTAssertThrowsError(try app.setTarget(chart: stale, targetScore: 10_000_000 + chart.notes + 1))
        XCTAssertNil(app.plans[chart.id])
        try app.setTarget(chart: stale, targetScore: 10_000_000 + chart.notes)
        XCTAssertEqual(app.plans[chart.id]?.targetScore, 10_000_000 + chart.notes)
    }

    @MainActor
    func testSelectedBackupAndHistoryB50PredictionsMatchCommittedScores() async throws {
        let app = try await makeApp()
        let songs = app.snapshot.songs
        let chart = try XCTUnwrap(songs.first?.charts.first)
        let other = try XCTUnwrap(songs.lazy.flatMap(\.charts).first { $0.id != chart.id })
        try app.saveScore(chart: chart, score: 9_500_000, judgments: nil, cleared: false)
        try app.setFavorite(chart: chart, favorite: true)
        let original = try XCTUnwrap(app.records[chart.id])
        let recall = HistoricalClear(clearType: .fullRecall)
        let backup = ScoreBackup(scores: [], plans: [], historicalClears: [chart.id: recall, other.id: recall])
        let request = try ScoreRestoreRequest.backup(JSONEncoder().encode(backup), store: app)
        XCTAssertEqual(request.diff.changedChartIDs, [chart.id, other.id])
        let unchanged = request.b50Impact(songs: songs, selectedChartIDs: [other.id])
        XCTAssertEqual(unchanged.beforeEstimate, unchanged.afterEstimate)
        XCTAssertTrue(unchanged.rankChanges.isEmpty)
        let removal = request.b50Impact(songs: songs, selectedChartIDs: [chart.id])
        XCTAssertEqual(removal.beforeEstimate, app.localBest.estimatedPtt)
        XCTAssertEqual(removal.afterCount, 0)
        XCTAssertEqual(HistoryRecordPresentation.rankBadge(try XCTUnwrap(removal.rankChanges[chart.id])), "B50 #1 → 出榜")
        guard case let .backup(preview) = request.action else { return XCTFail("Expected backup preview") }
        try app.restoreBackup(preview, selectedChartIDs: [chart.id])
        XCTAssertTrue(app.records.isEmpty)
        XCTAssertEqual(app.historicalClears, [chart.id: recall])
        XCTAssertEqual(app.localBest.estimatedPtt, removal.afterEstimate)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
        try assertCommitted(app)

        let undoID = try XCTUnwrap(app.history.first?.id)
        try app.saveScore(chart: other, score: 9_000_000, judgments: nil, cleared: true)
        let otherRecord = try XCTUnwrap(app.records[other.id])
        let undo = try ScoreRestoreRequest.history(undoID, store: app)
        let addition = undo.b50Impact(songs: songs, selectedChartIDs: [chart.id])
        XCTAssertEqual(addition.rankChanges[chart.id]?.kind, .entered)
        XCTAssertEqual(addition.afterCount, 2)
        guard case let .history(history) = undo.action else { return XCTFail("Expected history preview") }
        try app.restoreHistory(history, selectedChartIDs: [chart.id])
        XCTAssertEqual(app.records, [chart.id: original, other.id: otherRecord])
        XCTAssertTrue(app.historicalClears.isEmpty)
        XCTAssertEqual(app.localBest.estimatedPtt, addition.afterEstimate)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
        try assertCommitted(app)
    }

    @MainActor
    func testReviewUsesScoresAtPreviewRevisionAndSupportsExplicitPlanSelection() async throws {
        let app = try await makeApp()
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        let external = try ScoreStore(databaseURL: databaseURL)
        let replacement = ScoreRecord(chartID: chart.id, score: 9_900_000, updatedAt: 2, cleared: true)
        let plan = ChartPlan(favorite: true, updatedAt: 3)
        let backup = ScoreBackup(scores: [replacement], plans: [ChartPlanRecord(chartID: chart.id, plan: plan)])
        let data = try JSONEncoder().encode(backup)
        var wroteBetweenReads = false
        let observation = app.objectWillChange.sink {
            guard !wroteBetweenReads else { return }
            wroteBetweenReads = true
            do {
                try external.save(chart: chart, score: 9_000_000, judgments: nil, cleared: false, updatedAt: 1)
            } catch { XCTFail("Interleaved write failed \(error)") }
        }
        defer { observation.cancel() }
        let request = try ScoreRestoreRequest.backup(data, store: app)
        XCTAssertTrue(wroteBetweenReads)
        XCTAssertTrue(app.scores.isEmpty)
        let impact = request.b50Impact(songs: app.snapshot.songs, selectedChartIDs: [chart.id])
        XCTAssertEqual(impact.beforeCount, 1)
        XCTAssertEqual(impact.beforeEstimate, LocalBest.from(songs: app.snapshot.songs, scores: try external.allScores()).estimatedPtt)
        XCTAssertGreaterThan(impact.afterEstimate, impact.beforeEstimate)
        guard case let .backup(preview) = request.action else { return XCTFail("Expected backup preview") }
        try app.restoreBackup(preview, selectedChartIDs: [chart.id], restorePlans: true)
        XCTAssertEqual(app.plans[chart.id], plan)
        XCTAssertEqual(app.localBest.estimatedPtt, impact.afterEstimate)
        let undo = try app.previewHistoryRestore(historyID: XCTUnwrap(app.history.first?.id))
        XCTAssertTrue(undo.restoresPlans)
        try app.restoreHistory(undo, restorePlans: false)
        XCTAssertEqual(app.plans[chart.id], plan)
        XCTAssertEqual(app.localBest.estimatedPtt, impact.beforeEstimate)
        try assertCommitted(app)
    }

    @MainActor
    func testFullBackupRestoreUndoUnknownRawRecordsAndColdReopen() async throws {
        let app = try await makeApp()
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        let original = ScoreRecord(chartID: chart.id, score: 9_000_000, updatedAt: 10,
                                   pure: 10, shinyPure: 3, far: 2, lost: 1, cleared: false)
        let unknown = ScoreRecord(chartID: 999_999, score: 10_001_000, updatedAt: 11, pure: 87, cleared: nil)
        let originalPlan = ChartPlan(favorite: true, targetGrade: "EX", updatedAt: 12)
        let originalData = try JSONEncoder().encode(ScoreBackup(scores: [original, unknown], plans: [
            ChartPlanRecord(chartID: chart.id, plan: originalPlan)
        ]))
        try app.restoreBackup(app.previewBackupRestore(data: originalData))
        let exported = try app.exportBackup()
        let replacement = try JSONEncoder().encode(ScoreBackup(scores: [], plans: [
            ChartPlanRecord(chartID: 999_999, plan: ChartPlan(favorite: true, updatedAt: 20))
        ]))
        let preview = try app.previewBackupRestore(data: replacement)
        XCTAssertEqual(preview.diff.deleted.count, 2)
        XCTAssertEqual(Set(preview.changedPlanIDs), Set([chart.id, 999_999]))
        try app.restoreBackup(preview)
        XCTAssertTrue(app.scores.isEmpty)
        XCTAssertNil(app.plans[chart.id])
        let undo = try app.previewHistoryRestore(historyID: XCTUnwrap(app.history.first?.id))
        XCTAssertTrue(undo.restoresPlans)
        try app.restoreHistory(undo)
        XCTAssertEqual(app.plans[chart.id], originalPlan)
        XCTAssertNil(app.plans[999_999])
        let raw = try JSONDecoder().decode(ScoreBackup.self, from: app.exportBackup())
        XCTAssertEqual(raw.scores, [original, unknown])
        XCTAssertEqual(raw.plans.first?.plan, originalPlan)
        XCTAssertEqual(try JSONDecoder().decode(ScoreBackup.self, from: exported), raw)
        let reopened = try await makeApp()
        XCTAssertEqual(reopened.scores, app.scores)
        XCTAssertEqual(reopened.plans, app.plans)
        XCTAssertEqual(reopened.history, app.history)
        try assertCommitted(reopened)
        let imageURL = try await reopened.generateBest50Image()
        defer { try? FileManager.default.removeItem(at: imageURL) }
        let image = try XCTUnwrap(UIImage(contentsOfFile: imageURL.path))
        XCTAssertEqual(image.size.width, 2_200)
        XCTAssertEqual(reopened.localBest.entries.first?.record, original.localScore)
    }

    @MainActor
    func testFullRestoreRejectsChangedPlansAndRefreshesVisibleState() async throws {
        let app = try await makeApp()
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        let data = try JSONEncoder().encode(ScoreBackup(scores: [], plans: []))
        let preview = try app.previewBackupRestore(data: data)
        let external = try ScoreStore(databaseURL: databaseURL)
        try external.setFavorite(chartID: chart.id, favorite: true, updatedAt: 1)
        XCTAssertThrowsError(try app.restoreBackup(preview))
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
        try assertCommitted(app)
    }

    @MainActor
    func testBackupReviewBindsCurrentPlansToPreviewWhenWriterRunsAfterAppRead() async throws {
        let app = try await makeApp()
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        try app.setFavorite(chart: chart, favorite: true)
        let cachedPlans = app.plans
        let external = try ScoreStore(databaseURL: databaseURL)
        let data = try JSONEncoder().encode(ScoreBackup(scores: [], plans: []))
        var wroteBetweenReads = false
        let observation = app.objectWillChange.sink {
            guard !wroteBetweenReads else { return }
            wroteBetweenReads = true
            do {
                try external.setTarget(chart: chart, score: 9_800_000, updatedAt: 123)
            } catch { XCTFail("Interleaved write failed \(error)") }
        }
        defer { observation.cancel() }

        let request = try ScoreRestoreRequest.backup(data, store: app)
        let confirmedPlans = try external.allPlans()
        XCTAssertTrue(wroteBetweenReads)
        XCTAssertEqual(app.plans, cachedPlans)
        XCTAssertNotEqual(cachedPlans, confirmedPlans)
        XCTAssertEqual(request.currentPlans, confirmedPlans)
        guard case let .backup(preview) = request.action else { return XCTFail("Expected backup preview") }
        XCTAssertEqual(preview.currentPlans, confirmedPlans)
        XCTAssertEqual(preview.currentPlanCount, confirmedPlans.count)
        XCTAssertEqual(preview.changedPlanIDs, [chart.id])
        try app.restoreBackup(preview)
        XCTAssertTrue(app.plans.isEmpty)
        XCTAssertEqual(preview.currentPlans, confirmedPlans)
        let recovery = try app.historyDetail(id: XCTUnwrap(app.history.first?.id))
        let recoveredPlans = Dictionary(uniqueKeysWithValues: try XCTUnwrap(recovery.plans).map { ($0.chartID, $0.plan) })
        XCTAssertEqual(recoveredPlans, request.currentPlans)
    }

    @MainActor
    func testHistoryReviewIncludingPlansBindsCurrentValuesToPreviewRevision() async throws {
        let app = try await makeApp()
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        try app.setFavorite(chart: chart, favorite: true)
        let targetPlans = app.plans
        let data = try JSONEncoder().encode(ScoreBackup(scores: [], plans: [
            ChartPlanRecord(chartID: chart.id, plan: ChartPlan(targetGrade: "EX", updatedAt: 99))
        ]))
        try app.restoreBackup(app.previewBackupRestore(data: data))
        let historyID = try XCTUnwrap(app.history.first?.id)
        let cachedPlans = app.plans
        let external = try ScoreStore(databaseURL: databaseURL)
        var wroteBetweenReads = false
        let observation = app.objectWillChange.sink {
            guard !wroteBetweenReads else { return }
            wroteBetweenReads = true
            do {
                try external.setTarget(chart: chart, score: 9_900_000, updatedAt: 123)
            } catch { XCTFail("Interleaved write failed \(error)") }
        }
        defer { observation.cancel() }

        let request = try ScoreRestoreRequest.history(historyID, store: app)
        let confirmedPlans = try external.allPlans()
        XCTAssertTrue(wroteBetweenReads)
        XCTAssertEqual(app.plans, cachedPlans)
        XCTAssertNotEqual(cachedPlans, confirmedPlans)
        XCTAssertEqual(request.currentPlans, confirmedPlans)
        guard case let .history(preview) = request.action else { return XCTFail("Expected history preview") }
        XCTAssertTrue(preview.restoresPlans)
        XCTAssertEqual(preview.currentPlans, confirmedPlans)
        XCTAssertEqual(preview.changedPlanIDs, [chart.id])
        try app.restoreHistory(preview)
        XCTAssertEqual(app.plans, targetPlans)
        XCTAssertEqual(preview.currentPlans, confirmedPlans)
        let recovery = try app.historyDetail(id: XCTUnwrap(app.history.first?.id))
        let recoveredPlans = Dictionary(uniqueKeysWithValues: try XCTUnwrap(recovery.plans).map { ($0.chartID, $0.plan) })
        XCTAssertEqual(recoveredPlans, request.currentPlans)
    }

    @MainActor
    func testFileImportAcceptsValidJSONRejectsOverflowAndCancellationWithoutWriting() async throws {
        let app = try await makeApp()
        let data = try JSONEncoder().encode(ScoreBackup(scores: [], plans: []))
        let file = root.appendingPathComponent("backup.json")
        try data.write(to: file)
        let preview = try app.previewBackupRestore(fileURL: file)
        XCTAssertTrue(preview.backup.scores.isEmpty)
        var exactLimit = data
        exactLimit.append(Data(repeating: 32, count: ScoreBackup.maximumBytes - data.count))
        try exactLimit.write(to: file)
        XCTAssertTrue(try app.previewBackupRestore(fileURL: file).backup.scores.isEmpty)
        try Data(repeating: 32, count: ScoreBackup.maximumBytes + 1).write(to: file)
        XCTAssertThrowsError(try app.previewBackupRestore(fileURL: file)) { error in
            guard let storeError = error as? ScoreStore.StoreError, case .backupTooLarge = storeError else {
                return XCTFail("Unexpected error \(error)")
            }
        }
        let cancelled = Task { @MainActor in try app.previewBackupRestore(fileURL: file) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled import should fail")
        } catch is CancellationError {
        }
        XCTAssertTrue(app.scores.isEmpty)
        XCTAssertTrue(app.history.isEmpty)
        try FileManager.default.removeItem(at: file)
    }

    @MainActor
    func testCorrectingLegacyPartialPlayPreservesKnownFieldsAndClearIcons() async throws {
        let app = try await makeApp()
        let song = try XCTUnwrap(app.snapshot.songs.first { $0.charts.contains { $0.id == 44 } })
        let chart = try XCTUnwrap(song.charts.first { $0.id == 44 })
        let partial = ScoreRecord(chartID: chart.id, score: 9_980_950, updatedAt: 55, pure: 997, far: 2)
        let backup = try JSONEncoder().encode(ScoreBackup(scores: [partial], plans: []))
        try app.restoreBackup(app.previewBackupRestore(data: backup))
        let previous = try XCTUnwrap(app.records[chart.id]?.highScore)
        var draft = ScoreDraft(play: previous, notes: chart.notes)
        XCTAssertEqual(draft.clearStatus, .unknown)
        draft.clearStatus = .cleared
        var impossible = draft
        impossible.score = "1"
        XCTAssertThrowsError(try ScoreEditorSheet(song: song, chart: chart, record: previous).saveDraft(impossible, to: app))
        XCTAssertEqual(app.records[chart.id]?.highScore, previous)
        var reachable = draft
        reachable.score = "9980951"
        XCTAssertEqual(try reachable.validatedPlay().localScore.judgments, Judgments(pure: 997, shinyPure: 951, far: 2, lost: 1))
        var scoreOnly = ScoreDraft(play: ScorePlay(score: 9_980_950, updatedAt: 55, clearType: .unknown), notes: chart.notes)
        scoreOnly.score = "1"
        XCTAssertEqual(try scoreOnly.validatedPlay().score, 1)
        try ScoreEditorSheet(song: song, chart: chart, record: previous).saveDraft(draft, to: app)
        let corrected = try XCTUnwrap(app.records[chart.id]?.highScore)
        XCTAssertEqual(corrected.pure, 997)
        XCTAssertEqual(corrected.far, 2)
        XCTAssertNil(corrected.shinyPure)
        XCTAssertNil(corrected.lost)
        XCTAssertEqual(corrected.clearType, .clear)

        let missingPure = ScoreRecord(chartID: chart.id, score: 9_980_951, updatedAt: 56, shinyPure: 950, far: 2, lost: 1, cleared: true)
        let oldBackup = try JSONEncoder().encode(ScoreBackup(scores: [missingPure], plans: []))
        try app.restoreBackup(app.previewBackupRestore(data: oldBackup))
        let oldPlay = try XCTUnwrap(app.records[chart.id]?.highScore)
        var backfill = ScoreDraft(play: oldPlay, notes: chart.notes)
        try backfill.backfillScore()
        XCTAssertEqual(backfill.score, "9980950")
        try ScoreEditorSheet(song: song, chart: chart, record: oldPlay).saveDraft(backfill, to: app)
        let repaired = try XCTUnwrap(app.records[chart.id]?.highScore)
        XCTAssertEqual(repaired.score, 9_980_950)
        XCTAssertEqual(repaired.localScore.judgments, Judgments(pure: 997, shinyPure: 950, far: 2, lost: 1))
        XCTAssertEqual(repaired.clearType, .clear)
        let inconsistent = ScorePlay(score: 9_980_951, updatedAt: 56, pure: 996, far: 2, lost: 1, clearType: .clear)
        var conflict = ScoreDraft(play: inconsistent, notes: chart.notes)
        conflict.score = "9980950"
        XCTAssertThrowsError(try conflict.validatedPlay())
        XCTAssertEqual(Set(ClearBadge.images.keys), Set([.pureMemory, .fullRecall, .clear, .trackLost]))
        for icon in ClearBadge.images.values { XCTAssertEqual(icon.cgImage?.width, 50) }
    }

    private var databaseURL: URL { root.appendingPathComponent("scores.db") }

    @MainActor
    private func makeApp() async throws -> AppStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HistoryOfflineProtocol.self]
        let app = AppStore(
            catalogRepository: CatalogRepository(baselineDatabaseURL: root.appendingPathComponent("baseline.db"),
                                                 syncRoot: root.appendingPathComponent("catalog")),
            scoresDatabaseURL: databaseURL,
            coverCache: CoverImageCache(cacheDirectory: root.appendingPathComponent("covers"),
                                        session: URLSession(configuration: configuration)),
            catalogSync: CatalogSync(syncRoot: root.appendingPathComponent("catalog"), sessionConfiguration: configuration)
        )
        await app.load()
        await app.catalogCheckTask?.value
        XCTAssertEqual(app.catalogState, .ready)
        XCTAssertEqual(app.scoresState, .ready)
        return app
    }

    @MainActor
    private func assertCommitted(_ app: AppStore) throws {
        let disk = try ScoreStore(databaseURL: databaseURL).readState()
        XCTAssertEqual(app.records, disk.records)
        XCTAssertEqual(app.historicalClears, disk.historicalClears)
        XCTAssertEqual(app.scores, disk.scores)
        XCTAssertEqual(app.plans, disk.plans)
        XCTAssertEqual(app.history, disk.history)
        let expected = LocalBest.from(songs: app.snapshot.songs, scores: disk.scores)
        XCTAssertEqual(app.localBest.entries, expected.entries)
        XCTAssertEqual(app.localBest.b50, expected.b50)
        XCTAssertEqual(app.localBest.b10, expected.b10)
        XCTAssertEqual(app.localBest.estimatedPtt, expected.estimatedPtt)
    }
}

private final class HistoryOfflineProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
