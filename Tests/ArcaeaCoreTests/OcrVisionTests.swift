import ArcaeaCore
@testable import ArcaeaData
import CoreGraphics
import Combine
import Darwin
import Foundation
import UIKit
import XCTest

final class OcrVisionTests: XCTestCase {
    @MainActor
    func testPrivateRepresentativeImagesCompareEnginesAndSaveThroughNormalImport() async throws {
        let bundle = Bundle(for: Self.self)
        guard let breach = bundle.url(forResource: "ocr-private-breach", withExtension: "png") else {
            throw XCTSkip("Private representative PNGs were not supplied to the test bundle")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VisionOfflineCatalogProtocol.self]
        let app = AppStore(catalogRepository: CatalogRepository(baselineDatabaseURL: root.appendingPathComponent("catalog.db"),
                syncRoot: root), scoresDatabaseURL: root.appendingPathComponent("scores.db"),
            catalogSync: CatalogSync(syncRoot: root, sessionConfiguration: configuration))
        await app.load()
        await app.catalogCheckTask?.value
        XCTAssertEqual(app.catalogState, .ready)
        let song = try XCTUnwrap(app.snapshot.songs.first { song in song.charts.contains { $0.id == 471 } })
        let chart = try XCTUnwrap(song.charts.first { $0.id == 471 })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var fixtures: [(name: String, url: URL, score: Int, far: Int, lost: Int)] = [
            ("breach", breach, 9_997_915, 1, 0)
        ]
        if let inkar = bundle.url(forResource: "ocr-private-inkar", withExtension: "png") {
            fixtures.append(("inkar", inkar, 9_622_403, 11, 12))
        }
        for fixture in fixtures {
            let imported = try await Task.detached {
                try OcrImageNormalizer().importImage(data: OcrBoundedFile.read(fixture.url,
                    maximumBytes: OcrImageNormalizer.maxBytes), suggestedName: "fixture.png", cacheDir: root,
                    now: Date(), removeExpired: false)
            }.value
            let boxes = OcrRegionBox.defaultBoxes(width: imported.pixelWidth, height: imported.pixelHeight)
            for pass in ["first", "repeat"] {
                let start = Date()
                do {
                    let reading = try await OcrVisionRecognizer().run(imported: imported, snapshot: app.snapshot,
                        regions: boxes, japanese: true)
                    record(fixture: fixture.name, engine: "Vision-\(pass)", reading: reading,
                        elapsed: Int64(Date().timeIntervalSince(start) * 1000), expected: (fixture.score, fixture.far, fixture.lost))
                    print("OCR_NATIVE fixture=\(fixture.name) pass=\(pass)\n\(reading.debugLog)")
                    XCTAssertEqual(reading.score, fixture.score, "\(fixture.name) Vision-\(pass) score")
                    if fixture.name == "breach" {
                        if let far = reading.far { XCTAssertEqual(far, fixture.far, "Breach returned Far") }
                        if let lost = reading.lost { XCTAssertEqual(lost, fixture.lost, "Breach returned Lost") }
                        if reading.far == nil || reading.lost == nil {
                            let evidence = try XCTUnwrap(reading.evidence)
                            XCTAssertEqual(reading.verification, "partial")
                            XCTAssertFalse(evidence.isSufficient)
                            if reading.far == nil { XCTAssertTrue(evidence.reviewFields.contains(.far)) }
                            if reading.lost == nil { XCTAssertTrue(evidence.reviewFields.contains(.lost)) }
                            XCTAssertNil(reading.verifiedScore(localChart: chart))
                        }
                    } else {
                        XCTAssertEqual(reading.far, fixture.far, "\(fixture.name) Vision-\(pass) Far")
                        XCTAssertEqual(reading.lost, fixture.lost, "\(fixture.name) Vision-\(pass) Lost")
                        XCTAssertEqual(reading.verification, "verified")
                        XCTAssertTrue(try XCTUnwrap(reading.evidence).isSufficient)
                    }
                } catch {
                    print("OCR_SAMPLE fixture=\(fixture.name) engine=Vision-\(pass) failed=true elapsedMs=\(Int(Date().timeIntervalSince(start) * 1000))")
                    XCTFail("\(fixture.name) Vision-\(pass) failed: \(error)")
                }
            }
            for automatic in [false, true] {
                let runner = OcrWebRunner()
                do {
                    let output = try await runner.run(imported: imported, snapshot: app.snapshot,
                        regions: automatic ? nil : boxes, theme: "auto", japanese: true, window: window, progress: { _ in })
                    record(fixture: fixture.name, engine: automatic ? "WASM-auto" : "WASM-regions", reading: output.reading,
                        elapsed: output.elapsedMs, expected: (fixture.score, fixture.far, fixture.lost))
                } catch {
                    print("OCR_SAMPLE fixture=\(fixture.name) engine=\(automatic ? "WASM-auto" : "WASM-regions") failed=true")
                }
            }
        }
        let defaultsName = "OcrVisionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let coordinator = OcrFlowCoordinator(store: app, defaults: defaults,
            batchRoot: root.appendingPathComponent("batches"))
        coordinator.beginImport()
        try await coordinator.waitForBatchWrites()
        defer {
            if let file = coordinator.imported?.fileURL { try? FileManager.default.removeItem(at: file) }
            coordinator.finish()
        }
        let imported = expectation(description: "Private PNG file reaches the normal region editor")
        let importSubscription = coordinator.$imported.compactMap { $0 }.first().sink { _ in imported.fulfill() }
        defer { importSubscription.cancel() }
        coordinator.importFile(breach)
        await fulfillment(of: [imported], timeout: 8)
        coordinator.setPresentationWindow(window)
        let reviewed = expectation(description: "Shared production pipeline reaches review")
        let reviewSubscription = coordinator.$resultState.compactMap { state -> OcrReading? in
            if case .review(let reading) = state { return reading }
            return nil
        }.first().sink { _ in reviewed.fulfill() }
        defer { reviewSubscription.cancel() }
        coordinator.recognizeRegions()
        await fulfillment(of: [reviewed], timeout: 220)
        guard case .review(let reading) = coordinator.resultState else {
            return XCTFail("Normal import must reach OCR review")
        }
        record(fixture: "breach", engine: "coordinator", reading: reading, elapsed: 0,
            expected: (9_997_915, 1, 0))
        XCTAssertEqual(reading.chart?.sequence, 471)
        XCTAssertEqual(reading.score, 9_997_915)
        XCTAssertEqual(reading.far, 1)
        XCTAssertEqual(reading.lost, 0)
        XCTAssertEqual(reading.verification, "partial")
        let evidence = try XCTUnwrap(reading.evidence)
        XCTAssertFalse(evidence.isSufficient)
        XCTAssertTrue(evidence.reviewFields.contains(.far))
        XCTAssertTrue(evidence.reviewFields.contains(.lost))
        XCTAssertNil(reading.verifiedScore(localChart: chart))
        XCTAssertEqual(chart.notes, 1448)
        coordinator.editScore(song: song, chart: chart, reading: reading)
        var draft = ScoreDraft(reading: reading, notes: chart.notes)
        draft.score = "9997915"
        draft.far = "1"
        draft.lost = "0"
        draft.shinyPure = "1369"
        draft.clearStatus = .cleared
        let editor = ScoreEditorSheet(song: song, chart: chart, record: nil,
            ocrActions: coordinator.scoreEditorActions(chartId: chart.id, reading: reading, reviewTitle: nil))
        try editor.saveDraft(draft, to: app)
        let stored = try ScoreStore(databaseURL: app.scoresDatabaseURL).allScores()[471]
        XCTAssertEqual(stored?.value, 9_997_915)
        XCTAssertEqual(stored?.judgments, Judgments(pure: 1447, shinyPure: 1369, far: 1, lost: 0))
        XCTAssertEqual(stored?.cleared, true)
        XCTAssertEqual(app.localBest.entries.first?.id, 471)
        XCTAssertEqual(app.history.first?.source, .ocr)
    }

    func testContextualJudgmentsRequireTheExpectedLabelAndSameRow() {
        let label = OcrVisionRecognizer.NumericRowObservation(text: "FAR", confidence: 0.9,
            bounds: CGRect(x: 0.1, y: 0.4, width: 0.3, height: 0.3))
        let number = OcrVisionRecognizer.NumericRowObservation(text: "11", confidence: 1,
            bounds: CGRect(x: 0.7, y: 0.4, width: 0.2, height: 0.3))
        let otherRow = OcrVisionRecognizer.NumericRowObservation(text: "12", confidence: 1,
            bounds: CGRect(x: 0.7, y: 0.02, width: 0.2, height: 0.2))
        let readings = OcrVisionRecognizer.contextualCandidates(field: .far,
            observations: [label, number, otherRow], valueMinX: 0.5)
        XCTAssertEqual(readings, [OcrTextCandidate(field: .far, text: "11", confidence: 0.9)])
        XCTAssertTrue(OcrVisionRecognizer.contextualCandidates(field: .lost,
            observations: [label, number], valueMinX: 0.5).isEmpty)
        let wrongLabel = OcrVisionRecognizer.NumericRowObservation(text: "LOST 0", confidence: 1,
            bounds: CGRect(x: 0.1, y: 0.4, width: 0.8, height: 0.3))
        XCTAssertTrue(OcrVisionRecognizer.contextualCandidates(field: .far,
            observations: [label, number, wrongLabel], valueMinX: 0.5).isEmpty)
        let combined = OcrVisionRecognizer.NumericRowObservation(text: "FAR 1", confidence: 1,
            bounds: CGRect(x: 0.1, y: 0.4, width: 0.8, height: 0.3))
        XCTAssertEqual(OcrVisionRecognizer.contextualCandidates(field: .far,
            observations: [combined], valueMinX: 0.5), [OcrTextCandidate(field: .far, text: "1", confidence: 1)])
    }

    func testExtremelyWideAndThinCropsStayWithin1280WithoutUpscaling() throws {
        let selected = OcrRegionBox(x: 0.4, y: 0.2, w: 0.2, h: 0.1)
        let expanded = OcrVisionRecognizer.contextualBox(selected)
        XCTAssertEqual(expanded.y, selected.y)
        XCTAssertEqual(expanded.h, selected.h)
        XCTAssertEqual(expanded.x + expanded.w, selected.x + selected.w, accuracy: 0.00001)
        for size in [(16384, 1), (1, 16384), (64, 2)] {
            let context = try XCTUnwrap(CGContext(data: nil, width: size.0, height: size.1,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            let image = try XCTUnwrap(context.makeImage())
            let crop = try XCTUnwrap(OcrVisionRecognizer.boundedCrop(image, box: OcrRegionBox(x: 0, y: 0, w: 1, h: 1)))
            XCTAssertLessThanOrEqual(max(crop.width, crop.height), 1280)
            XCTAssertLessThanOrEqual(crop.width, image.width)
            XCTAssertLessThanOrEqual(crop.height, image.height)
            let contextual = try XCTUnwrap(OcrVisionRecognizer.boundedCrop(image, box: expanded))
            XCTAssertLessThanOrEqual(max(contextual.width, contextual.height), 1280)
            XCTAssertLessThanOrEqual(contextual.width, image.width)
            XCTAssertLessThanOrEqual(contextual.height, image.height)
        }
    }

    func testTimeoutAndCancellationDiscardLateWorkerCompletion() async throws {
        for cancel in [false, true] {
            let operation = OcrVisionOperation<Int>()
            let started = expectation(description: "worker started")
            let released = expectation(description: "worker finished after cancellation")
            let gate = DispatchSemaphore(value: 0)
            let task = Task {
                try await operation.run(timeout: cancel ? 5 : 0.02) { _ in
                    started.fulfill()
                    gate.wait()
                    defer { released.fulfill() }
                    return 7
                }
            }
            await fulfillment(of: [started], timeout: 2)
            if cancel { task.cancel() }
            do {
                _ = try await task.value
                XCTFail("Cancelled or timed out work must not publish a result")
            } catch {
                if cancel { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? OcrVisionRecognizer.Failure, .timedOut) }
            }
            gate.signal()
            await fulfillment(of: [released], timeout: 2)
        }
    }

    private func record(fixture: String, engine: String, reading: OcrReading, elapsed: Int64, expected: (Int, Int, Int)) {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let correct = [reading.score == expected.0, reading.far == expected.1, reading.lost == expected.2].filter { $0 }.count
        let confidence = reading.evidence?.candidates.map(\.confidence).max() ?? 0
        let sufficient = reading.evidence.map { String($0.isSufficient) } ?? "legacy"
        print("OCR_SAMPLE fixture=\(fixture) engine=\(engine) chart=\(reading.chart?.sequence ?? -1) score=\(reading.score ?? -1) far=\(reading.far ?? -1) lost=\(reading.lost ?? -1) correct=\(correct)/3 confidenceMax=\(String(format: "%.2f", confidence)) verification=\(reading.verification) evidenceSufficient=\(sufficient) elapsedMs=\(elapsed) peakRSSMiB=\(String(format: "%.1f", Double(usage.ru_maxrss) / 1048576))")
    }
}

private final class VisionOfflineCatalogProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
