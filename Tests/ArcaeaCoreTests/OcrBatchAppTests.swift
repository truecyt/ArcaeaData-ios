import ArcaeaCore
@testable import ArcaeaData
import Foundation
import Combine
import CoreImage
import UIKit
import UniformTypeIdentifiers
import XCTest

final class OcrBatchAppTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    @MainActor
    func testFieldPreviewPreservesLiveDraftAndNativeBoxAcrossRestartAndRejectsOldItem() async throws {
        let app = try await makeApp()
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        try await coordinator.appendBatchData(imageData(.red), name: "first.png")
        try await coordinator.appendBatchData(imageData(.blue), name: "second.png")
        let ids = try XCTUnwrap(coordinator.batch?.items.map(\.id))
        try await coordinator.openBatchItem(ids[0])
        let song = try XCTUnwrap(app.snapshot.songs.first)
        let chart = try XCTUnwrap(song.charts.first)
        let nativeBox = OcrRegionBox(x: 0.2, y: 0.3, w: 0.4, h: 0.1)
        let evidence = OcrReviewEvidence(engine: "Apple Vision + WASM", regions: [.far: nativeBox],
            candidates: [], reviewFields: [.score, .far, .lost], reasons: ["视觉候选分歧"], isSufficient: false)
        let reading = OcrReading(score: 9_000_000, far: 7, lost: 2, verification: "unverified", evidence: evidence)
        coordinator.editScore(song: song, chart: chart, reading: reading)
        let identity = coordinator.scoreEditorIdentity(chartID: chart.id)
        let actions = coordinator.scoreEditorActions(chartId: chart.id, reading: reading, reviewTitle: nil)
        var draft = ScoreDraft(reading: reading, notes: chart.notes)
        draft.score = "9876543"
        draft.far = "16"
        draft.lost = "6"
        draft.clearStatus = .failed
        actions.showField?(.far, draft)
        let preview = try XCTUnwrap(coordinator.fieldPreview)
        XCTAssertEqual(preview.box, nativeBox)
        XCTAssertTrue(preview.usesNativeRegion)
        XCTAssertEqual(preview.itemID, ids[0])
        XCTAssertEqual(coordinator.scoreEditorIdentity(chartID: chart.id), identity)
        XCTAssertEqual(coordinator.resultState, ScoreDraft(reading: reading, notes: chart.notes)
            .returnState(chartId: chart.id, reading: reading, reviewTitle: nil))
        coordinator.fieldPreview = nil
        try await coordinator.waitForBatchWrites()
        try await coordinator.openBatchItem(ids[1])
        actions.showField?(.far, draft)
        XCTAssertNil(coordinator.fieldPreview)
        XCTAssertEqual(coordinator.activeBatchItemID, ids[1])
        try await coordinator.pauseBatch(dismiss: false)
        let reopened = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        reopened.beginImport()
        try await reopened.waitForBatchWrites()
        try await reopened.openBatchItem(ids[0])
        XCTAssertEqual(reopened.resultState, draft.returnState(chartId: chart.id, reading: reading, reviewTitle: nil))
        reopened.showFieldPreview(.far, reading: reading)
        XCTAssertEqual(reopened.fieldPreview?.box, nativeBox)
        XCTAssertTrue(app.scores.isEmpty)
        try await coordinator.pauseBatch(dismiss: true)
        try await reopened.pauseBatch(dismiss: true)
    }

    @MainActor
    func testFieldPreviewLoadsFrozenRegionAndDropsCancellation() async throws {
        let file = root.appendingPathComponent("preview.png")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 20, y: 0, width: 20, height: 20))
        }
        try XCTUnwrap(image.pngData()).write(to: file)
        let request = OcrFieldPreviewRequest(sessionID: UUID(), batchID: nil, itemID: nil, fileURL: file,
            field: .score, box: OcrRegionBox(x: 0.5, y: 0, w: 0.5, h: 1), usesNativeRegion: true)
        let crop = try await OcrFieldPreview.load(request)
        XCTAssertEqual(crop.width, 20)
        XCTAssertEqual(crop.height, 20)
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(bytes[2], 240)
        XCTAssertLessThan(bytes[0], 10)
        let pending = Task { try await OcrFieldPreview.load(request) }
        pending.cancel()
        do {
            _ = try await pending.value
            XCTFail("A closed preview must not return a late crop")
        } catch is CancellationError {
        }
    }

    @MainActor
    func testNormalCoordinatorStagesIndependentDraftsAndReopensPaused() async throws {
        let app = try await makeApp()
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        let first = try imageData(.red)
        let second = try imageData(.blue)
        try await coordinator.appendBatchData(first, name: "photo.png")
        let file = root.appendingPathComponent("file.png")
        try second.write(to: file)
        try await coordinator.appendBatchFiles([file])
        XCTAssertNil(coordinator.imported)
        XCTAssertEqual(coordinator.batch?.status, .paused)
        let ids = try XCTUnwrap(coordinator.batch?.items.map(\.id))
        try await coordinator.openBatchItem(ids[0])
        let song = try XCTUnwrap(app.snapshot.songs.first)
        let chart = try XCTUnwrap(song.charts.first)
        var draft = ScoreDraft(record: nil, notes: chart.notes)
        draft.score = "9800000"
        coordinator.editScore(song: song, chart: chart, reading: nil)
        coordinator.scoreEditorActions(chartId: chart.id, reading: nil, reviewTitle: nil).draftChanged?(draft)
        coordinator.boxes[.score] = OcrRegionBox(x: 0.1, y: 0.2, w: 0.3, h: 0.1)
        coordinator.backgroundBatch()
        let paused = expectation(description: "Background saves draft and pauses without OCR")
        let pausedSubscription = coordinator.$isBatchBusy.filter { !$0 }.first().sink { _ in paused.fulfill() }
        defer { pausedSubscription.cancel() }
        await fulfillment(of: [paused], timeout: 8)
        let reopened = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        reopened.beginImport()
        try await reopened.waitForBatchWrites()
        XCTAssertEqual(reopened.batch?.status, .paused)
        XCTAssertEqual(reopened.batch?.items[0].draft, draft.returnState(chartId: chart.id, reading: nil, reviewTitle: nil))
        XCTAssertEqual(reopened.batch?.items[0].boxes[.score]?.x, 0.1)
        XCTAssertNil(reopened.batch?.items[1].draft)
        XCTAssertTrue(app.scores.isEmpty)
        coordinator.finish()
        reopened.finish()
    }

    @MainActor
    func testEditorStagesBeforeSingleAtomicConfirmationAndUndoCannotReplay() async throws {
        let app = try await makeApp()
        let song = try XCTUnwrap(app.snapshot.songs.first)
        let chart = try XCTUnwrap(song.charts.first)
        try app.saveScore(chart: chart, score: 9_000_000, judgments: nil, cleared: nil)
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        try await coordinator.appendBatchData(imageData(.red), name: "one.png")
        try await coordinator.appendBatchData(imageData(.blue), name: "two.png")
        let ids = try XCTUnwrap(coordinator.batch?.items.map(\.id))
        for (index, id) in ids.enumerated() {
            try await coordinator.openBatchItem(id)
            var draft = ScoreDraft(record: nil, notes: chart.notes)
            draft.score = index == 0 ? "9800000" : "9700000"
            let editor = ScoreEditorSheet(song: song, chart: chart, record: nil,
                ocrActions: coordinator.scoreEditorActions(chartId: chart.id, reading: nil, reviewTitle: nil))
            XCTAssertThrowsError(try editor.saveDraft(draft, to: app))
            try await editor.saveDraftAwaitingStage(draft, to: app)
        }
        XCTAssertEqual(app.scores[chart.id]?.value, 9_000_000)
        XCTAssertEqual(app.history.count, 1)
        try await coordinator.confirmBatch()
        XCTAssertEqual(coordinator.batch?.status, .saved)
        XCTAssertEqual(app.scores[chart.id]?.value, 9_800_000)
        XCTAssertEqual(app.history.count, 2)
        try assertCommitted(app)
        let committed = app.scores
        let reopened = try await makeApp()
        XCTAssertEqual(reopened.scores, committed)
        try app.restoreHistory(app.previewHistoryRestore(historyID: XCTUnwrap(app.history.first?.id)))
        try await coordinator.confirmBatch()
        XCTAssertEqual(app.scores[chart.id]?.value, 9_000_000)
        try assertCommitted(app)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let poster = try await app.generateBest50Image(now: now)
        defer { try? FileManager.default.removeItem(at: poster) }
        let persistedScores = try ScoreStore(databaseURL: app.scoresDatabaseURL).allScores()
        let persistedBest = LocalBest.from(songs: app.snapshot.songs, scores: persistedScores)
        let reference = try await Best50Renderer.generatePNG(best: persistedBest, covers: app.snapshot.covers,
            coverCache: app.coverCache, gradeIconProvider: { GradeIcon.images[$0]?.cgImage },
            outputDirectory: root.appendingPathComponent("poster-reference"), now: now)
        XCTAssertEqual(try Data(contentsOf: poster), try Data(contentsOf: reference))
        coordinator.finish()
    }

    @MainActor
    func testStageWriteFailureKeepsEditorAndDoesNotWriteScores() async throws {
        let app = try await makeApp()
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        try await coordinator.appendBatchData(imageData(.red), name: "one.png")
        let item = try XCTUnwrap(coordinator.batch?.items.first)
        try await coordinator.openBatchItem(item.id)
        let song = try XCTUnwrap(app.snapshot.songs.first)
        let chart = try XCTUnwrap(song.charts.first)
        coordinator.editScore(song: song, chart: chart, reading: nil)
        try await coordinator.waitForBatchWrites()
        let manifest = batchRoot.appendingPathComponent("active.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        var draft = ScoreDraft(record: nil, notes: chart.notes)
        draft.score = "9800000"
        let editor = ScoreEditorSheet(song: song, chart: chart, record: nil,
            ocrActions: coordinator.scoreEditorActions(chartId: chart.id, reading: nil, reviewTitle: nil))
        do {
            try await editor.saveDraftAwaitingStage(draft, to: app)
            XCTFail("Stage must fail before advancing")
        } catch {}
        XCTAssertEqual(coordinator.activeBatchItemID, item.id)
        XCTAssertNotNil(coordinator.resultState)
        XCTAssertTrue(app.scores.isEmpty)
        XCTAssertTrue(app.history.isEmpty)
        try FileManager.default.removeItem(at: manifest)
        try await editor.saveDraftAwaitingStage(draft, to: app)
        XCTAssertNil(coordinator.activeBatchItemID)
        XCTAssertEqual(coordinator.batch?.items.first?.status, .confirmed)
        XCTAssertTrue(app.scores.isEmpty)
        try await coordinator.confirmBatch()
        XCTAssertEqual(app.scores[chart.id]?.value, 9_800_000)
        coordinator.finish()
    }

    @MainActor
    func testUnchangedConfirmationRetriesFailedLiveDraftAndBoxSaveBeforeAtomicCommit() async throws {
        let app = try await makeApp()
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        try await coordinator.appendBatchData(imageData(.red), name: "first.png")
        try await coordinator.appendBatchData(imageData(.blue), name: "next.png")
        let ids = try XCTUnwrap(coordinator.batch?.items.map(\.id))
        try await coordinator.openBatchItem(ids[0])
        let song = try XCTUnwrap(app.snapshot.songs.first)
        let chart = try XCTUnwrap(song.charts.first)
        coordinator.editScore(song: song, chart: chart, reading: nil)
        try await coordinator.waitForBatchWrites()
        let actions = coordinator.scoreEditorActions(chartId: chart.id, reading: nil, reviewTitle: nil)
        let editor = ScoreEditorSheet(song: song, chart: chart, record: nil, ocrActions: actions)
        var draft = ScoreDraft(record: nil, notes: chart.notes)
        draft.score = "9800000"
        let manifest = batchRoot.appendingPathComponent("active.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        actions.draftChanged?(draft)
        let box = OcrRegionBox(x: 0.1, y: 0.2, w: 0.3, h: 0.1)
        coordinator.boxes[.score] = box
        do {
            try await coordinator.waitForBatchWrites()
            XCTFail("Live autosave must observe the filesystem failure")
        } catch {}
        do {
            try await editor.saveDraftAwaitingStage(draft, to: app)
            XCTFail("Confirmation must still fail while the filesystem is blocked")
        } catch {}
        XCTAssertEqual(coordinator.activeBatchItemID, ids[0])
        XCTAssertTrue(app.scores.isEmpty)
        XCTAssertTrue(app.history.isEmpty)
        try FileManager.default.removeItem(at: manifest)
        try await editor.saveDraftAwaitingStage(draft, to: app)
        XCTAssertEqual(coordinator.activeBatchItemID, ids[1])
        XCTAssertEqual(coordinator.batch?.items[0].status, .confirmed)
        XCTAssertEqual(coordinator.batch?.items[0].draft,
            draft.returnState(chartId: chart.id, reading: nil, reviewTitle: nil))
        XCTAssertEqual(coordinator.batch?.items[0].boxes[.score], box)
        let persisted = try OcrBatchStore(root: batchRoot).load()
        XCTAssertEqual(persisted?.items[0].confirmedRecord?.score, 9_800_000)
        XCTAssertEqual(persisted?.items[0].boxes[.score], box)
        XCTAssertTrue(app.scores.isEmpty)
        XCTAssertTrue(app.history.isEmpty)
        try await coordinator.returnToBatchList()
        try await coordinator.changeBatchItem(ids[1], action: "skip")
        try await coordinator.confirmBatch()
        XCTAssertEqual(app.scores[chart.id]?.value, 9_800_000)
        XCTAssertEqual(app.history.count, 1)
        XCTAssertEqual(app.history.first?.source, .batchOCR)
        coordinator.finish()
    }

    @MainActor
    func testSameChartNextDraftChangesEditorIdentityWithoutDismissingResultPresentation() async throws {
        let app = try await makeApp()
        let song = try XCTUnwrap(app.snapshot.songs.first)
        let chart = try XCTUnwrap(song.charts.first)
        let producer = try OcrBatchStore(root: batchRoot)
        try producer.create()
        var first = try producer.append(data: imageData(.red), suggestedName: "first.png").items[0]
        var second = try producer.append(data: imageData(.blue), suggestedName: "second.png").items[1]
        var firstDraft = ScoreDraft(record: nil, notes: chart.notes)
        firstDraft.score = "9800000"
        var secondDraft = firstDraft
        secondDraft.score = "9700000"
        first.draft = firstDraft.returnState(chartId: chart.id, reading: nil, reviewTitle: nil)
        first.status = .review
        second.draft = secondDraft.returnState(chartId: chart.id, reading: nil, reviewTitle: nil)
        second.status = .review
        try producer.saveItem(first)
        try producer.saveItem(second)
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        try await coordinator.openBatchItem(first.id)
        let firstIdentity = coordinator.scoreEditorIdentity(chartID: chart.id)
        XCTAssertEqual(coordinator.resultState, first.draft)
        var observedStates: [OcrReturnState?] = []
        let observation = coordinator.$resultState.sink { observedStates.append($0) }
        defer { observation.cancel() }
        let firstActions = coordinator.scoreEditorActions(chartId: chart.id, reading: nil, reviewTitle: nil)
        let editor = ScoreEditorSheet(song: song, chart: chart, record: nil, ocrActions: firstActions)
        try await editor.saveDraftAwaitingStage(firstDraft, to: app)
        XCTAssertEqual(coordinator.activeBatchItemID, second.id)
        XCTAssertNotEqual(coordinator.scoreEditorIdentity(chartID: chart.id), firstIdentity)
        XCTAssertEqual(coordinator.resultState, second.draft)
        XCTAssertTrue(observedStates.allSatisfy { $0 != nil })
        firstActions.draftChanged?(firstDraft)
        try await coordinator.waitForBatchWrites()
        XCTAssertEqual(coordinator.batch?.items[1].draft, second.draft)
        XCTAssertTrue(app.scores.isEmpty)
        try await coordinator.pauseBatch(dismiss: false)
        coordinator.finish()
    }

    @MainActor
    func testCameraPixelGuardRejectsOverflowAndProductLimit() throws {
        XCTAssertThrowsError(try OcrFlowCoordinator.validateImageDimensions(width: Int.max, height: 2))
        XCTAssertThrowsError(try OcrFlowCoordinator.validateImageDimensions(width: 6_000, height: 4_001))
        XCTAssertThrowsError(try OcrFlowCoordinator.validateImageDimensions(width: 16_385, height: 1))
        XCTAssertNoThrow(try OcrFlowCoordinator.validateImageDimensions(width: 6_000, height: 4_000))
    }

    @MainActor
    func testUIKitCameraPathRejectsLargeProductBeforeFullSizeRendering() async throws {
        let app = try await makeApp()
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        let source = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to:
            CGRect(x: 0, y: 0, width: 6_000, height: 4_001))
        coordinator.importUIKitImage(UIImage(ciImage: source), suggestedName: "camera.jpg")
        XCTAssertFalse(coordinator.isImporting)
        XCTAssertNil(coordinator.imported)
        XCTAssertEqual(coordinator.notice, OcrImageNormalizer.ImportError.tooManyPixels.localizedDescription)
        coordinator.finish()
    }

    @MainActor
    func testProviderFilesCopyDuringCallbackAndPartialFailuresKeepAcceptedImages() async throws {
        let app = try await makeApp()
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        let bytes = try imageData(.red)
        coordinator.importProviders([provider(bytes, name: "one"), provider(Data("broken".utf8), name: "bad"),
                                     provider(bytes, name: "duplicate")])
        let done = expectation(description: "Serial providers settle")
        let subscription = coordinator.$isImporting.filter { !$0 }.first().sink { _ in done.fulfill() }
        defer { subscription.cancel() }
        await fulfillment(of: [done], timeout: 8)
        XCTAssertEqual(coordinator.batch?.items.count, 2)
        XCTAssertEqual(coordinator.batch?.items.last?.duplicateOf, coordinator.batch?.items.first?.id)
        XCTAssertEqual(coordinator.batch?.items.last?.status, .skipped)
        XCTAssertNotNil(coordinator.notice)
        XCTAssertNil(coordinator.imported)
        XCTAssertEqual(coordinator.batch?.status, .paused)
        XCTAssertTrue(app.scores.isEmpty)
        coordinator.finish()
    }

    @MainActor
    func testOnePhotoKeepsSingleEntryAndOnePhotoAppendsToExistingBatch() async throws {
        let app = try await makeApp()
        let single = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        single.beginImport()
        try await single.waitForBatchWrites()
        let preview = expectation(description: "Single photo opens normal region editor")
        let previewSubscription = single.$imported.compactMap { $0 }.first().sink { _ in preview.fulfill() }
        defer { previewSubscription.cancel() }
        try single.importProviders([provider(imageData(.red), name: "single")])
        await fulfillment(of: [preview], timeout: 8)
        XCTAssertNil(single.batch)
        XCTAssertNotNil(single.imported)
        single.finish()
        let queue = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        queue.beginImport()
        try await queue.waitForBatchWrites()
        try await queue.appendBatchData(imageData(.red), name: "first.png")
        try queue.importProviders([provider(imageData(.blue), name: "append")])
        let appended = expectation(description: "Single selected photo appends")
        let appendSubscription = queue.$isImporting.filter { !$0 }.first().sink { _ in appended.fulfill() }
        defer { appendSubscription.cancel() }
        await fulfillment(of: [appended], timeout: 8)
        XCTAssertEqual(queue.batch?.items.count, 2)
        XCTAssertNil(queue.imported)
        XCTAssertTrue(app.scores.isEmpty)
        queue.finish()
    }

    @MainActor
    func testProviderTimeoutReturnsAndNextIndependentReadRecovers() async throws {
        let stalled = NSItemProvider()
        stalled.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier,
            fileOptions: [], visibility: .all) { _ in Progress(totalUnitCount: 1) }
        do {
            _ = try await OcrProviderFileReader(timeoutInterval: 0.02).read(stalled)
            XCTFail("Provider must time out")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        let temporary = try await OcrProviderFileReader().read(provider(imageData(.green), name: "next"))
        defer { try? FileManager.default.removeItem(at: temporary) }
        XCTAssertFalse(try OcrBoundedFile.read(temporary, maximumBytes: OcrImageNormalizer.maxBytes).isEmpty)
    }

    @MainActor
    func testRepeatedAppendRespectsTwentySlotsAndFrozenConfirmationGuardsEdits() async throws {
        let app = try await makeApp()
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        let bytes = try imageData(.red)
        for index in 0..<20 { try await coordinator.appendBatchData(bytes, name: "\(index).png") }
        XCTAssertEqual(coordinator.batch?.items.count, 20)
        XCTAssertEqual(coordinator.batch?.items.filter { $0.status == .skipped }.count, 19)
        do {
            try await coordinator.appendBatchData(bytes, name: "overflow.png")
            XCTFail("Twenty-first item must fail")
        } catch {}
        try await coordinator.changeBatchItem(XCTUnwrap(coordinator.batch?.items.first?.id), action: "skip")
        try await coordinator.confirmBatch()
        XCTAssertEqual(coordinator.batch?.status, .saved)
        let savedID = try XCTUnwrap(coordinator.batch?.id)
        do {
            try await coordinator.changeBatchItem(XCTUnwrap(coordinator.batch?.items.first?.id), action: "retry")
            XCTFail("Saved content cannot change")
        } catch {}
        try await coordinator.confirmBatch()
        XCTAssertEqual(coordinator.batch?.id, savedID)
        XCTAssertTrue(app.scores.isEmpty)
        XCTAssertTrue(app.history.isEmpty)
        coordinator.finish()
    }

    @MainActor
    func testPickerSelectionContextExpiresAfterQueueCancellation() async throws {
        let app = try await makeApp()
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        try await coordinator.appendBatchData(imageData(.red), name: "first.png")
        coordinator.importPicker = .photos
        let session = coordinator.importSessionID
        XCTAssertTrue(coordinator.selectionIsCurrent(session: session))
        try await coordinator.cancelBatch()
        XCTAssertFalse(coordinator.selectionIsCurrent(session: session))
        coordinator.importPicker = nil
        coordinator.importPickerDidDismiss()
        coordinator.finish()
    }

    @MainActor
    func testFailureRetrySkipCancelAndMissingImageKeepDraftUsable() async throws {
        let app = try await makeApp()
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        try await coordinator.appendBatchData(imageData(.red), name: "one.png")
        let id = try XCTUnwrap(coordinator.batch?.items.first?.id)
        try await coordinator.openBatchItem(id)
        let song = try XCTUnwrap(app.snapshot.songs.first)
        let chart = try XCTUnwrap(song.charts.first)
        coordinator.editScore(song: song, chart: chart, reading: nil)
        try await coordinator.pauseBatch(dismiss: false)
        try await coordinator.changeBatchItem(id, action: "skip")
        XCTAssertEqual(coordinator.batch?.items.first?.status, .skipped)
        try await coordinator.changeBatchItem(id, action: "retry")
        XCTAssertEqual(coordinator.batch?.items.first?.status, .ready)
        let item = try XCTUnwrap(coordinator.batch?.items.first)
        let path = try batchRoot.appendingPathComponent(XCTUnwrap(coordinator.batch?.id).uuidString)
            .appendingPathComponent(item.imagePath)
        try FileManager.default.removeItem(at: path)
        coordinator.finish()
        let reopened = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        reopened.beginImport()
        try await reopened.waitForBatchWrites()
        XCTAssertEqual(reopened.batch?.items.first?.status, .failed)
        try await reopened.openBatchItem(id)
        XCTAssertNotNil(reopened.resultState)
        XCTAssertNil(reopened.displayImage)
        try await reopened.returnToBatchList()
        try await reopened.cancelBatch()
        XCTAssertEqual(reopened.batch?.status, .cancelled)
        do {
            try await reopened.openBatchItem(id)
            XCTFail("Cancelled batches cannot reopen")
        } catch {}
        XCTAssertTrue(app.scores.isEmpty)
        reopened.finish()
    }

    @MainActor
    func testPrecommitManifestFailureThroughCoordinatorNeverWritesSQL() async throws {
        let app = try await makeApp()
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        try await coordinator.appendBatchData(imageData(.red), name: "one.png")
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        try await coordinator.openBatchItem(XCTUnwrap(coordinator.batch?.items.first?.id))
        try await coordinator.stageBatchScore(chartID: chart.id,
            value: ScorePlay(score: 9_800_000, updatedAt: 42, clearType: .unknown), draft: nil)
        let manifest = batchRoot.appendingPathComponent("active.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        do {
            try await coordinator.confirmBatch()
            XCTFail("Freeze failure must stop SQL")
        } catch {}
        let disk = try ScoreStore(databaseURL: app.scoresDatabaseURL)
        XCTAssertNil(try disk.batchReceipt(id: XCTUnwrap(coordinator.batch?.id)))
        XCTAssertTrue(try disk.allScores().isEmpty)
        XCTAssertTrue(app.history.isEmpty)
        XCTAssertEqual(coordinator.batch?.status, .running)
        coordinator.finish()
    }

    @MainActor
    func testReopenReconcilesActualReceiptBeforeResolvingAnUnavailableChart() async throws {
        let app = try await makeApp()
        let producer = try OcrBatchStore(root: batchRoot)
        try producer.create()
        var item = try producer.append(data: imageData(.red), suggestedName: "one.png").items[0]
        let chart = Chart(id: 987_654_321, songId: 1, difficulty: .ftr, level: "9", constant: 9,
                          notes: 100, version: "1", variant: nil)
        item.confirmedRecord = ScoreRecord(chartID: chart.id, score: 9_800_000, updatedAt: 42)
        item.status = .confirmed
        try producer.saveItem(item)
        let frozen = try producer.freezeConfirmation()
        let disk = try ScoreStore(databaseURL: app.scoresDatabaseURL)
        _ = try disk.commitBatch(id: frozen.batchID, contentFingerprint: frozen.contentFingerprint,
            candidates: frozen.records.map { BatchScoreCandidate(chart: chart, record: $0) })
        let coordinator = OcrFlowCoordinator(store: app, batchRoot: batchRoot)
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        XCTAssertFalse(app.snapshot.songs.flatMap(\.charts).contains { $0.id == chart.id })
        XCTAssertEqual(coordinator.batch?.status, .saved)
        XCTAssertEqual(app.scores[chart.id]?.value, 9_800_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try producer.imageURL(itemID: item.id).path))
        try await coordinator.confirmBatch()
        XCTAssertEqual(app.history.count, 1)
        coordinator.finish()
    }

    @MainActor
    func testActorPreservesIndependentReadingsLogsAndEqualScoreJudgmentPolicy() async throws {
        let app = try await makeApp()
        let chart = try XCTUnwrap(app.snapshot.songs.first?.charts.first)
        let service = try OcrBatchSession(root: batchRoot, databaseURL: app.scoresDatabaseURL)
        let bytes = try imageData(.red)
        var first = try await service.append(data: bytes, name: "first.png").items[0]
        var second = try await service.append(data: imageData(.blue), name: "second.png").items[1]
        first.reading = try OcrReading.read(json: ["score": 10_000_000, "verification": "partial", "message": "one"])
        second.reading = try OcrReading.read(json: ["score": 9_000_000, "verification": "partial", "message": "two"])
        first.diagnostics = "first log"
        second.diagnostics = "second log"
        first.status = .confirmed
        second.status = .confirmed
        first.confirmedRecord = ScoreRecord(chartID: chart.id, score: 10_000_000, updatedAt: 11,
            pure: chart.notes, shinyPure: 0, far: 0, lost: 0, cleared: false)
        second.confirmedRecord = ScoreRecord(chartID: chart.id, score: 10_000_000, updatedAt: 22, cleared: true)
        _ = try await service.save(first)
        _ = try await service.save(second)
        let reopened = try OcrBatchSession(root: batchRoot, databaseURL: app.scoresDatabaseURL)
        let restored = try await reopened.load()
        XCTAssertEqual(restored?.items[0].reading, first.reading)
        XCTAssertEqual(restored?.items[1].reading, second.reading)
        XCTAssertEqual(restored?.items.map(\.diagnostics), ["first log", "second log"])
        _ = try await reopened.confirm(songs: app.snapshot.songs)
        try app.refreshLocalState()
        XCTAssertEqual(app.scores[chart.id]?.judgments, first.confirmedRecord?.localScore.judgments)
        XCTAssertEqual(app.scores[chart.id]?.cleared, false)
        XCTAssertEqual(app.records[chart.id]?.bestClear.clearType, .clear)
        XCTAssertEqual(app.scores[chart.id]?.updatedAt, 11)
        try assertCommitted(app)
    }

    private var batchRoot: URL { root.appendingPathComponent("batches") }

    @MainActor
    private func assertCommitted(_ app: AppStore) throws {
        let persisted = try ScoreStore(databaseURL: root.appendingPathComponent("scores.db")).readState()
        XCTAssertEqual(app.scores, persisted.scores)
        XCTAssertEqual(app.history, persisted.history)
        let expected = LocalBest.from(songs: app.snapshot.songs, scores: persisted.scores)
        XCTAssertEqual(app.localBest.entries, expected.entries)
        XCTAssertEqual(app.localBest.b50, expected.b50)
        XCTAssertEqual(app.localBest.b10, expected.b10)
        XCTAssertEqual(app.localBest.estimatedPtt, expected.estimatedPtt)
    }

    @MainActor
    private func imageData(_ color: UIColor) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20), format: format).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
        return try XCTUnwrap(image.pngData())
    }

    private func provider(_ bytes: Data, name: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = name
        provider.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier,
            fileOptions: [], visibility: .all) { completion in
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
                do {
                    try bytes.write(to: file)
                    completion(file, false, nil)
                    try? FileManager.default.removeItem(at: file)
                } catch { completion(nil, false, error) }
                return nil
            }
        return provider
    }

    @MainActor
    private func makeApp() async throws -> AppStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BatchOfflineProtocol.self]
        let app = AppStore(catalogRepository: CatalogRepository(
            baselineDatabaseURL: root.appendingPathComponent("catalog.db"), syncRoot: root),
            scoresDatabaseURL: root.appendingPathComponent("scores.db"),
            coverCache: CoverImageCache(cacheDirectory: root.appendingPathComponent("covers"),
                                        session: URLSession(configuration: configuration)),
            catalogSync: CatalogSync(syncRoot: root, sessionConfiguration: configuration))
        await app.load()
        await app.catalogCheckTask?.value
        XCTAssertEqual(app.catalogState, .ready)
        XCTAssertEqual(app.scoresState, .ready)
        return app
    }
}

final class BatchOfflineProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
