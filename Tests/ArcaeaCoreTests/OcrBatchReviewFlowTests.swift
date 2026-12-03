import ArcaeaCore
import Combine
@testable import ArcaeaData
import UIKit
import XCTest

final class OcrBatchReviewFlowTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    @MainActor
    private func appStore() async throws -> AppStore {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BatchOfflineProtocol.self]
        let app = AppStore(catalogRepository: CatalogRepository(baselineDatabaseURL: root.appendingPathComponent("catalog.db"), syncRoot: root),
            scoresDatabaseURL: root.appendingPathComponent("scores.db"),
            coverCache: CoverImageCache(cacheDirectory: root.appendingPathComponent("covers"), session: URLSession(configuration: configuration)),
            catalogSync: CatalogSync(syncRoot: root, sessionConfiguration: configuration))
        await app.load()
        await app.catalogCheckTask?.value
        return app
    }

    private func output(_ filename: String) throws -> OcrRunOutput {
        let strong = !filename.contains("weak")
        let raw = try OcrReading.read(json: ["chart": ["title": "Iconoclast", "difficulty": "Future", "pack": "Vicious Labyrinth", "notes": 795, "sequence": 59],
            "score": 9_981_902, "pure": 792, "shinyPure": 770, "far": 3, "lost": 0, "clear": "cleared", "verification": "verified"])
        let reading = OcrReading(chart: raw.chart, score: raw.score, pure: raw.pure, shinyPure: raw.shinyPure,
            far: filename.contains("missing") ? nil : 3, lost: 0, cleared: true, verification: "verified",
            debugLog: String(repeating: "数据", count: 7_000), evidence: OcrReviewEvidence(engine: "sample", regions: [:],
                candidates: [], reviewFields: strong ? [] : [.far], reasons: [], isSufficient: strong, blockingIssues: []))
        return OcrRunOutput(reading: reading, consoleLines: [], elapsedMs: 3)
    }

    @MainActor
    private func append(_ names: [String], to flow: OcrFlowCoordinator, savingLastOriginalAt original: URL? = nil) async throws -> UUID {
        flow.beginImport()
        try await flow.waitForBatchWrites()
        for (index, name) in names.enumerated() {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 16), format: format).image { context in
                UIColor(white: CGFloat(index) / CGFloat(names.count), alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 24, height: 16))
            }
            let bytes = try XCTUnwrap(image.pngData())
            if let original, index == names.count - 1 { try bytes.write(to: original) }
            try await flow.appendBatchData(bytes, name: name + ".png")
        }
        return try XCTUnwrap(flow.batch?.id)
    }

    @MainActor
    func testAuxesiaSingleAndBatchKeepIndependentWinnersOnRetry() async throws {
        let app = try await appStore()
        let song = try XCTUnwrap(app.snapshot.songs.first { $0.charts.contains { $0.id == 44 } })
        let chart = try XCTUnwrap(song.charts.first { $0.id == 44 })
        XCTAssertEqual(chart.notes, 1_000)
        let matched = OcrChart(title: song.title, pack: song.pack, difficulty: chart.difficulty.label, notes: chart.notes, sequence: chart.id)
        let high = OcrReading(chart: matched, score: 9_980_950, pure: 997, shinyPure: 950, far: 2, lost: 1,
                              clearType: .clear, verification: "verified")
        let noBadge = try OcrReading.read(json: ["chart": matched.toJson(), "score": 9_970_950, "pure": 994, "shinyPure": 950,
            "far": 6, "lost": 0, "clear": "unknown", "verification": "verified", "reviewFlags": [],
            "observations": ["scores": [9_970_950], "pure": 994, "shinyPure": 950, "fars": [6], "losts": [0], "chartIDs": [44]]])
        let vision = OcrCandidateFusion.resolve(candidates: [], regions: [:], songs: [song], cleared: nil)
        let full = OcrCandidateFusion.fuse(native: vision, fallback: noBadge, songs: [song], automatic: true)
        XCTAssertNil(full.clearType)
        let restored = try OcrReading.read(json: full.toJson()).reviewSummary(songs: [song])
        XCTAssertEqual(restored.play?.clearType, .fullRecall)
        XCTAssertFalse(restored.systemVerified)
        let legacyPerfect = OcrReading(chart: matched, score: 10_000_950, pure: 1_000, shinyPure: 950, far: 0, lost: 0,
            cleared: true, verification: "verified")
        XCTAssertEqual(legacyPerfect.reviewSummary(songs: [song]).play?.clearType, .clear)
        let single = OcrFlowCoordinator(store: app, batchRoot: root.appendingPathComponent("single"))
        single.beginImport()
        try await single.waitForBatchWrites()
        single.resultState = .review(reading: high)
        single.confirmSummary(high, reviewID: single.reviewID)
        let first = try XCTUnwrap(app.records[44]?.highScore)
        XCTAssertEqual(first.clearType, .clear)
        let batch = OcrFlowCoordinator(store: app, batchRoot: root.appendingPathComponent("batch")) { image, _ in
            OcrRunOutput(reading: image.fileName.contains("high") ? high : full, consoleLines: [], elapsedMs: 1)
        }
        let batchID = try await append(["high", "full"], to: batch)
        batch.startBatchRecognition(batchID: batchID)
        await batch.waitForBatchRecognition()
        try await batch.selectVerifiedBatchRows(batchID: batchID, items: XCTUnwrap(batch.batch?.items))
        let weak = try XCTUnwrap(batch.batch?.items.last)
        XCTAssertEqual(batch.batchReview(weak).kind, .needsApproval)
        try await batch.selectBatchRow(batchID: batchID, item: weak, selected: true, approveWeak: true)
        let selected = try XCTUnwrap(batch.batch?.items)
        XCTAssertEqual(selected.map { $0.confirmedRecord?.highScore.clearType }, [.clear, .fullRecall])
        var legacy = try XCTUnwrap(selected.last)
        legacy.reading = OcrReading(chart: matched, score: 9_970_950, pure: 994, shinyPure: 950, far: 6, lost: 0, cleared: false, verification: "verified")
        legacy.confirmedRecord = ScoreRecord(chartID: 44, score: 9_970_950, updatedAt: 5, pure: 994, shinyPure: 950, far: 6, lost: 0, cleared: false)
        XCTAssertTrue(batch.batchReview(legacy).isSelected)
        XCTAssertEqual(batch.batchReview(legacy).kind, .approved)
        XCTAssertEqual(batch.batchReview(legacy).record, legacy.confirmedRecord)
        legacy.status = .review
        legacy.confirmedRecord = nil
        XCTAssertEqual(batch.batchReview(legacy).kind, .needsCorrection)
        try await batch.saveBatchSelection(batchID: batchID, items: selected)
        try await batch.saveBatchSelection(batchID: batchID, items: selected)
        XCTAssertEqual(app.history.count, 2)
        XCTAssertEqual(app.records[44]?.highScore, first)
        let bestClear = try XCTUnwrap(app.records[44]?.bestClear)
        XCTAssertEqual(bestClear.clearType, .fullRecall)
        XCTAssertEqual(bestClear.score, 9_970_950)
        XCTAssertEqual(bestClear.localScore.judgments, Judgments(pure: 994, shinyPure: 950, far: 6, lost: 0))
        XCTAssertEqual(app.localBest.entries.first?.record.value, 9_980_950)
        XCTAssertEqual(app.records[44]?.highScore.localScore.judgments, Judgments(pure: 997, shinyPure: 950, far: 2, lost: 1))
        batch.finish()

        let oldDirectory = root.appendingPathComponent("legacy")
        let oldStore = try OcrBatchStore(root: oldDirectory)
        try oldStore.create()
        let format = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
        let image = format.image { $0.fill(CGRect(x: 0, y: 0, width: 16, height: 16)) }
        var oldItem = try oldStore.append(data: XCTUnwrap(image.pngData()), suggestedName: "old.png").items[0]
        oldItem.status = .confirmed
        oldItem.confirmedRecord = ScoreRecord(chartID: 44, score: 10_000_950, updatedAt: 10, pure: 1000, shinyPure: 950, far: 0, lost: 0, clearType: .trackLost)
        XCTAssertThrowsError(try oldStore.saveItem(oldItem))
        oldItem.confirmedRecord = ScoreRecord(chartID: 44, score: 10_000_950, updatedAt: 10, pure: 1000, shinyPure: 950, far: 0, lost: 0, cleared: false)
        _ = try oldStore.saveItem(oldItem)
        let frozen = try oldStore.freezeConfirmation()
        XCTAssertEqual(frozen.contentFingerprint, "040683d10de142b1266cf76d07ddaaf4be27d7d9afca56f4a74b344efda7db7d")
        let resumed = try OcrBatchSession(root: oldDirectory, databaseURL: app.scoresDatabaseURL)
        _ = try await resumed.confirm(songs: [song])
        _ = try await resumed.confirm(songs: [song])
        try app.refreshLocalState()
        XCTAssertEqual(app.records[44]?.highScore.clearType, .trackLost)
        XCTAssertEqual(app.records[44]?.bestClear, bestClear)
        XCTAssertEqual(try ScoreStore(databaseURL: app.scoresDatabaseURL).batchReceipt(id: frozen.receiptID)?.contentFingerprint, frozen.contentFingerprint)
    }

    @MainActor
    func testMixedBatchRunsSeriallyAndOnlyExplicitSelectionWritesScores() async throws {
        let app = try await appStore()
        var calls: [String] = []
        var active = 0
        let directory = root.appendingPathComponent("batch")
        var flow = OcrFlowCoordinator(store: app, batchRoot: directory) { image, _ in
            active += 1
            defer { active -= 1 }
            XCTAssertEqual(active, 1)
            calls.append(image.fileName)
            await Task.yield()
            if image.fileName.contains("error") { throw URLError(.cannotDecodeContentData) }
            return try self.output(image.fileName)
        }
        let original = root.appendingPathComponent("reselected.png")
        let batchID = try await append(["strong", "weak", "missing", "error", "last"], to: flow, savingLastOriginalAt: original)
        flow.startBatchRecognition(batchID: batchID)
        await flow.waitForBatchRecognition()
        let rows = try XCTUnwrap(flow.batch?.items)
        XCTAssertEqual(calls, rows.map(\.fileName))
        XCTAssertEqual(rows.map { flow.batchReview($0).kind }, [.systemVerified, .needsApproval, .needsCorrection, .failed, .systemVerified])
        XCTAssertNil(flow.resultState)
        XCTAssertNil(flow.displayImage)
        try await flow.selectVerifiedBatchRows(batchID: batchID, items: rows)
        var current = try XCTUnwrap(flow.batch?.items)
        XCTAssertEqual(current.filter { $0.status == .confirmed }.map(\.id), [rows[0].id, rows[4].id])
        try await flow.selectBatchRow(batchID: batchID, item: current[4], selected: false)
        let unselected = try XCTUnwrap(flow.batch?.items[4])
        try await flow.selectBatchRow(batchID: batchID, item: unselected, selected: true)
        try await flow.openBatchItem(unselected.id, returningToOverview: true)
        let adjusted = OcrRegionBox(x: 0.2, y: 0.2, w: 0.25, h: 0.08)
        flow.boxes[.score] = adjusted
        try await flow.returnToBatchList()
        let adjustedRow = try XCTUnwrap(flow.batch?.items[4])
        XCTAssertEqual(adjustedRow.boxes[.score], adjusted)
        XCTAssertEqual(adjustedRow.reading?.score, 9_981_902)
        XCTAssertEqual(flow.batchReview(adjustedRow).kind, .needsCorrection)
        flow.restoreBatchItemID = adjustedRow.id
        try await flow.appendBatchFiles([original])
        let replaced = try XCTUnwrap(flow.batch?.items[4])
        XCTAssertNotEqual(replaced.imagePath, adjustedRow.imagePath)
        XCTAssertEqual(replaced.error, try XCTUnwrap(adjustedRow.error))
        XCTAssertEqual(replaced.boxes[.score], adjusted)
        XCTAssertEqual(replaced.reading?.score, 9_981_902)
        XCTAssertEqual(flow.batchReview(replaced).kind, .needsCorrection)
        try await flow.selectVerifiedBatchRows(batchID: batchID, items: [replaced])
        XCTAssertFalse(flow.batchReview(try XCTUnwrap(flow.batch?.items[4])).isSelected)
        let weak = current[1]
        let weakURL = try await flow.batchImageURL(batchID: batchID, itemID: weak.id)
        let weakSource = root.appendingPathComponent("weak-original.png")
        try FileManager.default.copyItem(at: weakURL.deletingLastPathComponent().appendingPathComponent(weak.sourcePath), to: weakSource)
        flow.finish()
        let snapshots = try OcrBatchStore(root: directory)
        var previousReview = weak
        previousReview.draft = .review(reading: try XCTUnwrap(weak.reading))
        try snapshots.saveItem(previousReview)
        try FileManager.default.removeItem(at: weakURL)
        flow = OcrFlowCoordinator(store: app, batchRoot: directory)
        flow.beginImport()
        try await flow.waitForBatchWrites()
        let missingImage = try XCTUnwrap(flow.batch?.items[1])
        XCTAssertEqual(missingImage.status, .failed)
        try await flow.openBatchItem(weak.id, returningToOverview: true)
        XCTAssertNil(flow.activeBatchItemID)
        XCTAssertNil(flow.resultState)
        XCTAssertNil(flow.displayImage)
        XCTAssertTrue(flow.showsBatchList)
        XCTAssertNotNil(flow.notice)
        XCTAssertEqual(flow.batch?.status, .paused)
        let retained = try XCTUnwrap(flow.batch?.items[1])
        XCTAssertEqual(retained.readingJSON, previousReview.readingJSON)
        XCTAssertEqual(retained.draftJSON, previousReview.draftJSON)
        XCTAssertFalse(flow.batchReview(retained).isSelected)
        XCTAssertTrue(try ScoreStore(databaseURL: app.scoresDatabaseURL).allScores().isEmpty)
        flow.restoreBatchItemID = weak.id
        try await flow.appendBatchFiles([weakSource])
        let restoredWeak = try XCTUnwrap(flow.batch?.items[1])
        XCTAssertEqual(flow.batchReview(restoredWeak).kind, .needsApproval)
        try await flow.selectBatchRow(batchID: batchID, item: restoredWeak, selected: true, approveWeak: true)
        var draft = flow.batchReview(rows[2]).draft
        let problems: [(String, String, [OcrReviewIssue], [OcrBatchField])] = [
            ("-1", "0", [.invalidCount(.far)], [.far]), ("3", "abc", [.invalidCount(.lost)], [.lost]),
            ("796", "800", [.invalidCount(.far), .invalidCount(.lost)], [.far, .lost]),
            ("500", "500", [.formula], [.score])
        ]
        for (far, lost, expectedIssues, fields) in problems {
            draft.far = far
            draft.lost = lost
            try await flow.editBatchRow(batchID: batchID, item: try XCTUnwrap(flow.batch?.items[2]), chartID: 59, draft: draft)
            let review = flow.batchReview(try XCTUnwrap(flow.batch?.items[2]))
            XCTAssertEqual(review.issues, expectedIssues)
            XCTAssertEqual(review.issues.map(OcrBatchField.init), fields)
            XCTAssertFalse(review.isSelected)
        }
        draft.far = "3"
        draft.lost = "0"
        try await flow.editBatchRow(batchID: batchID, item: try XCTUnwrap(flow.batch?.items[2]), chartID: 59, draft: draft, approve: true)
        current = try XCTUnwrap(flow.batch?.items)
        XCTAssertEqual(flow.batchReview(current[2]).kind, .approved)
        draft.far = ""
        try await flow.editBatchRow(batchID: batchID, item: current[2], chartID: 59, draft: draft)
        do {
            try await flow.selectBatchRow(batchID: batchID, item: current[2], selected: true)
            XCTFail("A stale row cannot revive a corrected selection")
        } catch {}
        current = try XCTUnwrap(flow.batch?.items)
        XCTAssertFalse(flow.batchReview(current[2]).isSelected)
        XCTAssertEqual(flow.batchReview(current[2]).draft.far, "")
        XCTAssertTrue(try ScoreStore(databaseURL: app.scoresDatabaseURL).allScores().isEmpty)
        let selected = current.filter { $0.status == .confirmed }
        try await flow.saveBatchSelection(batchID: batchID, items: selected)
        try await flow.saveBatchSelection(batchID: batchID, items: selected)
        XCTAssertEqual(app.scores[59]?.judgments, Judgments(pure: 792, shinyPure: 770, far: 3, lost: 0))
        XCTAssertEqual(app.history.count, 1)
        XCTAssertEqual(flow.batch?.items.map(\.status), [.saved, .saved, .review, .failed, .review])
        XCTAssertEqual(calls.count, 5)
        flow.finish()
        let legacyStore = try OcrBatchStore(root: root.appendingPathComponent("batch"))
        var legacy = try XCTUnwrap(legacyStore.load()?.items[3])
        legacy.status = .confirmed
        legacy.confirmedRecord = ScoreRecord(chartID: 59, score: 9_990_000, updatedAt: 1)
        try legacyStore.saveItem(legacy)
        let reopened = OcrFlowCoordinator(store: app, batchRoot: root.appendingPathComponent("batch"))
        reopened.beginImport()
        try await reopened.waitForBatchWrites()
        let restoredAdjustment = try XCTUnwrap(reopened.batch?.items[4])
        let review = reopened.batchReview(restoredAdjustment)
        XCTAssertEqual(review.kind, .needsCorrection)
        try await reopened.editBatchRow(batchID: batchID, item: restoredAdjustment, chartID: review.chartID, draft: review.draft, approve: true)
        XCTAssertTrue(reopened.batchReview(try XCTUnwrap(reopened.batch?.items[4])).isSelected)
        XCTAssertEqual(reopened.batchReview(legacy).kind, .needsCorrection)
        do {
            try await reopened.saveBatchSelection(batchID: batchID, items: [legacy])
            XCTFail("A legacy confirmed row with missing judgments and clear cannot be committed from the list")
        } catch {}
        XCTAssertEqual(app.history.count, 1)
        reopened.finish()
    }

    @MainActor
    func testPauseDropsLateResultAndReopenRetriesOnlyRequestedRow() async throws {
        let app = try await appStore()
        let directory = root.appendingPathComponent("batch")
        let entered = expectation(description: "second row enters recognizer")
        var release: CheckedContinuation<Void, Never>?
        let flow = OcrFlowCoordinator(store: app, batchRoot: directory) { image, progress in
            if image.fileName.contains("interrupt") {
                await withCheckedContinuation { continuation in
                    release = continuation
                    entered.fulfill()
                }
                progress("late progress")
            }
            return try self.output(image.fileName)
        }
        let batchID = try await append(["first", "interrupt", "last"], to: flow)
        flow.startBatchRecognition(batchID: batchID)
        await fulfillment(of: [entered], timeout: 8)
        Task { @MainActor in release?.resume() }
        try await flow.pauseBatch(dismiss: false)
        XCTAssertEqual(flow.batch?.items.map(\.status), [.review, .ready, .ready])
        XCTAssertNil(flow.batch?.items[1].reading)
        flow.finish()
        var attempts: [String] = []
        let reopened = OcrFlowCoordinator(store: app, batchRoot: directory) { image, _ in
            attempts.append(image.fileName)
            return try self.output(image.fileName)
        }
        reopened.beginImport()
        try await reopened.waitForBatchWrites()
        let last = try XCTUnwrap(reopened.batch?.items.last)
        reopened.startBatchRecognition(batchID: batchID, retry: last)
        await reopened.waitForBatchRecognition()
        XCTAssertEqual(attempts, [last.fileName])
        reopened.startBatchRecognition(batchID: batchID)
        await reopened.waitForBatchRecognition()
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(reopened.batch?.items.map(\.status), [.review, .review, .review])
        XCTAssertTrue(app.scores.isEmpty)
        reopened.finish()
    }

    @MainActor
    func testRapidInlineDraftsSurviveSwitchAndImmediateClose() async throws {
        let app = try await appStore()
        let directory = root.appendingPathComponent("batch")
        let flow = OcrFlowCoordinator(store: app, batchRoot: directory)
        let batchID = try await append(["first", "second"], to: flow)
        let rows = try XCTUnwrap(flow.batch?.items)
        let buffer = OcrBatchInlineDrafts()
        var first = OcrBatchInlineDrafts.Edit(chartID: 59, draft: ScoreDraft(record: nil, notes: 795))
        first.draft.score = "998"
        buffer.update(first, batchID: batchID, item: rows[0], coordinator: flow)
        let dismissed = expectation(description: "Close the overview with several pending edits")
        let dismissal = flow.$isPresented.dropFirst().filter { !$0 }.first().sink { _ in dismissed.fulfill() }
        var didContinue = false
        let observation = flow.$batch.sink { manifest in
            guard !didContinue, manifest?.items.first?.draftJSON != nil else { return }
            didContinue = true
            var second = first
            second.draft.score = "77"
            buffer.update(second, batchID: batchID, item: rows[1], coordinator: flow)
            first.draft.score = "9981902"
            first.draft.far = "3"
            buffer.update(first, batchID: batchID, item: rows[0], coordinator: flow)
            second.draft.lost = "2"
            buffer.update(second, batchID: batchID, item: rows[1], coordinator: flow)
            buffer.closeOverview(batchID: batchID, coordinator: flow)
        }
        await fulfillment(of: [dismissed], timeout: 5)
        observation.cancel()
        dismissal.cancel()
        XCTAssertFalse(flow.isPresented)
        XCTAssertFalse(buffer.hasPending)
        let reopened = OcrFlowCoordinator(store: app, batchRoot: directory)
        reopened.beginImport()
        try await reopened.waitForBatchWrites()
        let restored = try XCTUnwrap(reopened.batch?.items).map(reopened.batchReview)
        XCTAssertEqual(restored.map(\.draft.score), ["9981902", "77"])
        XCTAssertEqual(restored.map(\.draft.far), ["3", ""])
        XCTAssertEqual(restored.map(\.draft.lost), ["", "2"])
        XCTAssertEqual(restored.map(\.isSelected), [false, false])
        XCTAssertTrue(app.scores.isEmpty)
        reopened.finish()
    }

    @MainActor
    func testFailedInlineDraftCanRebaseOnRetryOrDiscardAndClose() async throws {
        let app = try await appStore()
        let directory = root.appendingPathComponent("batch")
        let flow = OcrFlowCoordinator(store: app, batchRoot: directory)
        let batchID = try await append(["draft"], to: flow)
        let original = try XCTUnwrap(flow.batch?.items.first)
        let buffer = OcrBatchInlineDrafts()
        var edited = OcrBatchInlineDrafts.Edit(chartID: 59, draft: ScoreDraft(record: nil, notes: 795))
        edited.draft.score = "998"
        try await flow.editBatchRow(batchID: batchID, item: original, chartID: 59, draft: edited.draft)
        edited.draft.score = "9981902"
        buffer.update(edited, batchID: batchID, item: original, coordinator: flow)
        try await flow.waitForBatchWrites()
        XCTAssertTrue(buffer.failed(original.id))
        XCTAssertEqual(buffer.edit(for: original.id)?.draft.score, "9981902")
        buffer.retry(batchID: batchID, item: try XCTUnwrap(flow.batch?.items.first), coordinator: flow)
        try await flow.waitForBatchWrites()
        XCTAssertFalse(buffer.hasPending)
        let accepted = try XCTUnwrap(flow.batch?.items.first)
        XCTAssertEqual(flow.batchReview(accepted).draft.score, "9981902")
        let manifest = directory.appendingPathComponent("active.json")
        let held = directory.appendingPathComponent("held.json")
        try FileManager.default.moveItem(at: manifest, to: held)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        edited.draft.far = "37"
        buffer.update(edited, batchID: batchID, item: accepted, coordinator: flow)
        try await flow.waitForBatchWrites()
        XCTAssertTrue(buffer.hasFailure)
        buffer.discardFailed(original.id)
        XCTAssertFalse(buffer.hasPending)
        buffer.closeOverview(batchID: batchID, coordinator: flow)
        XCTAssertFalse(flow.isPresented)
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.moveItem(at: held, to: manifest)
        let stored = try XCTUnwrap(OcrBatchStore(root: directory).load()?.items.first)
        XCTAssertEqual(stored, accepted)
        XCTAssertTrue(app.scores.isEmpty)
    }

    @MainActor
    func testManifestWriteFailureRetriesFinishedResultBeforeRecognizingRemainingRow() async throws {
        let app = try await appStore()
        let directory = root.appendingPathComponent("batch")
        let manifest = directory.appendingPathComponent("active.json")
        var attempts: [String] = []
        let flow = OcrFlowCoordinator(store: app, batchRoot: directory) { image, _ in
            attempts.append(image.fileName)
            if attempts.count == 2 {
                try FileManager.default.removeItem(at: manifest)
                try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
            }
            return try self.output(image.fileName)
        }
        let batchID = try await append(["first", "interrupted", "last"], to: flow)
        flow.startBatchRecognition(batchID: batchID)
        await flow.waitForBatchRecognition()
        XCTAssertTrue(flow.batchQueueNeedsRetry)
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(flow.batch?.items.map(\.status), [.review, .processing, .ready])
        XCTAssertEqual(flow.batch?.status, .running)
        XCTAssertNil(flow.batchProgress)
        OcrBatchInlineDrafts().closeOverview(batchID: batchID, coordinator: flow)
        XCTAssertFalse(flow.isPresented)
        flow.presentationDidDismiss()
        flow.beginImport()
        try await flow.waitForBatchWrites()
        XCTAssertTrue(flow.batchQueueNeedsRetry)
        XCTAssertEqual(flow.batch?.items.first?.reading?.score, 9_981_902)
        try FileManager.default.removeItem(at: manifest)
        flow.startBatchRecognition(batchID: batchID)
        await flow.waitForBatchRecognition()
        let persisted = try XCTUnwrap(OcrBatchStore(root: directory).load())
        XCTAssertEqual(attempts, persisted.items.map(\.fileName))
        XCTAssertEqual(persisted.items.map(\.status), [.review, .review, .review])
        XCTAssertTrue(app.scores.isEmpty)
        flow.finish()
    }

    @MainActor
    func testExplicitSkipAndSingleRetrySupersedeUnwrittenRecognitionResults() async throws {
        let app = try await appStore()
        let directory = root.appendingPathComponent("batch")
        let manifest = directory.appendingPathComponent("active.json")
        var attempts: [String] = []
        let flow = OcrFlowCoordinator(store: app, batchRoot: directory) { image, _ in
            attempts.append(image.fileName)
            if attempts.count <= 2 {
                try FileManager.default.removeItem(at: manifest)
                try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
            }
            return try self.output(image.fileName)
        }
        let batchID = try await append(["skip", "retry", "next"], to: flow)
        let rows = try XCTUnwrap(flow.batch?.items)
        flow.startBatchRecognition(batchID: batchID)
        await flow.waitForBatchRecognition()
        try FileManager.default.removeItem(at: manifest)
        try await flow.changeBatchItem(rows[0].id, action: "skip")
        flow.startBatchRecognition(batchID: batchID)
        await flow.waitForBatchRecognition()
        XCTAssertEqual(flow.batch?.items[0].status, .skipped)
        XCTAssertNil(flow.batch?.items[0].reading)
        let retry = try XCTUnwrap(flow.batch?.items[1])
        try FileManager.default.removeItem(at: manifest)
        flow.startBatchRecognition(batchID: batchID, retry: retry)
        await flow.waitForBatchRecognition()
        XCTAssertEqual(attempts, [rows[0].fileName, rows[1].fileName, rows[1].fileName])
        XCTAssertEqual(flow.batch?.items.map(\.status), [.skipped, .review, .ready])
        flow.startBatchRecognition(batchID: batchID)
        await flow.waitForBatchRecognition()
        XCTAssertEqual(flow.batch?.items.map(\.status), [.skipped, .review, .review])
        XCTAssertTrue(app.scores.isEmpty)
        flow.finish()
    }
}
