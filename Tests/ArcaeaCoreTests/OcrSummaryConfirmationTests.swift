import ArcaeaCore
@testable import ArcaeaData
import Combine
import JavaScriptCore
import UIKit
import XCTest

final class OcrSummaryConfirmationTests: XCTestCase {
    private let song = Song(id: 1, title: "Iconoclast", artist: "", pack: "Vicious Labyrinth", charts: [
        Chart(id: 59, songId: 1, difficulty: .ftr, level: "9", constant: 9.1, notes: 795, version: "", variant: nil)
    ])
    private let judgments = Judgments(pure: 792, shinyPure: 770, far: 3, lost: 0)

    private func fallback(_ changes: [String: Any] = [:]) throws -> OcrReading {
        let json: [String: Any] = ["chart": ["title": song.title, "pack": song.pack, "difficulty": "Future",
            "notes": 795, "sequence": 59], "score": 9_981_902, "pure": 792, "shinyPure": 770,
            "far": 3, "lost": 0, "clear": "cleared", "verification": "verified"]
        return try OcrReading.read(json: json.merging(changes) { _, replacement in replacement })
    }

    private func native(_ candidates: [OcrTextCandidate] = [], cleared: Bool? = nil) -> OcrReading {
        OcrCandidateFusion.resolve(candidates: candidates, regions: [:], songs: [song], cleared: cleared)
    }

    private func fused(_ changes: [String: Any] = [:], vision: OcrReading? = nil) throws -> OcrReading {
        try OcrCandidateFusion.fuse(native: vision ?? native(), fallback: fallback(changes), songs: [song], automatic: true)
    }

    func testCompleteFallbackCanBeConfirmedWithoutBecomingSystemVerifiedAcrossRestart() throws {
        let vision = native([OcrTextCandidate(field: .far, text: "8", confidence: 0.25)], cleared: true)
        let reading = try fused(["pure": NSNull(), "shinyPure": NSNull(), "clear": "unknown"], vision: vision)
        let restored = try OcrReading.read(json: reading.toJson())
        XCTAssertEqual(restored, reading)
        let summary = restored.reviewSummary(songs: [song])
        XCTAssertEqual(summary.match?.chart.id, 59)
        XCTAssertEqual(summary.score?.judgments, judgments)
        XCTAssertEqual(summary.score?.cleared, true)
        XCTAssertTrue(summary.issues.isEmpty)
        XCTAssertNil(restored.verifiedScore(localChart: song.charts[0]))
        var old = restored.toJson()
        var oldEvidence = try XCTUnwrap(old["evidence"] as? [String: Any])
        oldEvidence.removeValue(forKey: "blockingIssues")
        old["evidence"] = oldEvidence
        XCTAssertNil(try OcrReading.read(json: old).reviewSummary(songs: [song]).score)
    }

    func testMissingFieldsConflictingObservationsAndAmbiguityBlockSummary() throws {
        let overrides: [[String: Any]] = [["score": NSNull()], ["far": NSNull()], ["lost": NSNull()],
            ["clear": "unknown"], ["far": 7], ["pure": 791], ["shinyPure": 771],
            ["verification": "mismatch"], ["verification": "partial", "message": "存在多组满足得分公式的 Far / Lost 组合"],
            ["chart": ["title": song.title, "pack": song.pack, "difficulty": "Future", "notes": 794]],
            ["chart": ["title": song.title, "pack": song.pack, "difficulty": "Future", "notes": 795, "sequence": 60]]]
        for changes in overrides {
            let summary = try fused(changes).reviewSummary(songs: [song])
            XCTAssertNil(summary.score, "\(changes)")
            XCTAssertFalse(summary.issues.isEmpty, "\(changes)")
        }
        for field in [OcrRegionKind.score, .far, .lost] {
            let conflicting = native([OcrTextCandidate(field: field, text: "7", confidence: 0.95)])
            let summary = try fused(vision: conflicting).reviewSummary(songs: [song])
            XCTAssertNil(summary.score)
            XCTAssertTrue(summary.issues.contains { $0.description.contains(field.label) })
        }
        XCTAssertNil(try fused(vision: native(cleared: false)).reviewSummary(songs: [song]).score)
        let wrongDifficulty = native([OcrTextCandidate(field: .difficulty, text: "BEYOND", confidence: 0.96)])
        XCTAssertTrue(try fused(vision: wrongDifficulty).reviewSummary(songs: [song]).issues.contains(.chartConflict))
        let duplicate = Song(id: 2, title: song.title, artist: "", pack: song.pack, charts: [
            Chart(id: 60, songId: 2, difficulty: .ftr, level: "9", constant: 9.1, notes: 795, version: "", variant: nil)
        ])
        let noID = try fused(["chart": ["title": song.title, "pack": song.pack, "difficulty": "Future", "notes": 795]])
        XCTAssertNil(noID.reviewSummary(songs: [song, duplicate]).score)
    }

    func testTwoViableNativeSolutionsStillBlockWhenFallbackSelectsOne() throws {
        let input = [OcrTextCandidate(field: .title, text: song.title, confidence: 0.99),
            OcrTextCandidate(field: .difficulty, text: "FTR", confidence: 0.99),
            OcrTextCandidate(field: .score, text: "9981902", confidence: 0.99),
            OcrTextCandidate(field: .score, text: "9981901", confidence: 0.30),
            OcrTextCandidate(field: .far, text: "3", confidence: 0.99),
            OcrTextCandidate(field: .lost, text: "0", confidence: 0.99)]
        for candidates in [input, input.filter { $0.field == .score }] {
            let reading = try fused(vision: native(candidates, cleared: true))
            let summary = try OcrReading.read(json: reading.toJson()).reviewSummary(songs: [song])
            XCTAssertNil(summary.score)
            XCTAssertTrue(summary.issues.contains { $0.description.contains("多组") })
        }
    }

    func testIndependentShinyObservationResolvesTwoCrossEngineScores() throws {
        let weak = native([OcrTextCandidate(field: .title, text: song.title, confidence: 0.99),
            OcrTextCandidate(field: .difficulty, text: "FTR", confidence: 0.99),
            OcrTextCandidate(field: .score, text: "9981901", confidence: 0.40),
            OcrTextCandidate(field: .far, text: "3", confidence: 0.95),
            OcrTextCandidate(field: .lost, text: "0", confidence: 0.95)])
        XCTAssertTrue(try fused(vision: weak).reviewSummary(songs: [song]).issues.contains(.ambiguousNumbers))
        let readings: [String: Any] = ["scores": [9_981_902], "fars": [3], "losts": [0], "shinyPure": 770, "chartIDs": []]
        let resolved = try fused(["reviewFlags": [], "observations": readings], vision: weak)
        XCTAssertEqual(resolved.reviewSummary(songs: [song]).score?.judgments, judgments)
    }

    func testBundledFallbackReportsObservedDigitsAndAmbiguousCombinations() throws {
        let file = try XCTUnwrap(Bundle.main.url(forResource: "recognize.js", withExtension: nil, subdirectory: "OCR"))
        var script = String(decoding: try OcrScriptSafety.protect(Data(contentsOf: file)), as: UTF8.self)
        let end = try XCTUnwrap(script.range(of: "})();", options: .backwards))
        script.insert(contentsOf: """
        window.region=arcaeaRegionEvidence; window.auto=arcaeaAutomaticEvidence; window.clear=arcaeaClearEvidence;
        window.match=(songs,titles)=>{Ae.songs=songs;return ut(titles,'Future',new Set([795]),
            {scoreCandidates:[9981902],judgmentCandidates:[{pure:792,far:3,lost:0}],jacketMatches:[]})};
        """, at: end.lowerBound)
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in XCTFail(exception?.toString() ?? "JavaScript failed") }
        context.evaluateScript("var window = {addEventListener() {}};" + script)
        context.evaluateScript("var sample={score:9981902,far:3,lost:0,pure:792,shinyPure:770,smallPure:22,chart:{notes:795}};")
        func result(_ call: String) throws -> [String: Any] {
            try XCTUnwrap(context.evaluateScript(call)?.toDictionary() as? [String: Any])
        }
        let region = try result("window.region(sample,[9981902,9981901],[3],[0],window.clear([],['FULL RECALL']),false)")
        XCTAssertEqual(region["clearType"] as? String, "fullRecall")
        XCTAssertNil(try result("window.clear(['Full Recall'], [])")["clearType"] as? String)
        XCTAssertNil(try result("window.clear([], ['FULL REC'])")["clearType"] as? String)
        XCTAssertTrue(try fused(["clearType": "pureMemory"]).reviewSummary(songs: [song]).issues.contains(.clearConflict))
        let failed = try fallback(["clear": "failed", "clearType": "trackLost"])
        XCTAssertNil(failed.verifiedScore(localChart: song.charts[0]))
        let failedSummary = failed.reviewSummary(songs: [song])
        XCTAssertNil(failedSummary.play)
        XCTAssertTrue(Set([OcrReviewIssue.clearConflict, .conflicting(.lost)]).isSubset(of: Set(failedSummary.issues)))
        var draft = ScoreDraft(reading: failed, notes: 795)
        XCTAssertThrowsError(try draft.validatedPlay()) { XCTAssertEqual($0 as? ScoreDraft.ValidationError, .clearConflict) }
        draft.clearStatus = .fullRecall
        XCTAssertEqual(try draft.validatedPlay().clearType, .fullRecall)
        let nativeClear = OcrCandidateFusion.resolve(candidates: [], regions: [:], songs: [song], cleared: true, clearType: .clear)
        XCTAssertTrue(try fused(["clearType": "fullRecall"], vision: nativeClear).reviewSummary(songs: [song]).issues.contains(.clearConflict))
        XCTAssertTrue(try fused(region).reviewSummary(songs: [song]).issues.contains(.ambiguousNumbers))
        let inferred = try result("window.auto({...sample,ocrLabels:{},judgmentCandidates:[],ocrClear:window.clear([],[])},sample.chart)")
        let missing = try fused(inferred).reviewSummary(songs: [song])
        XCTAssertTrue(Set([OcrReviewIssue.missing(.far), .missing(.lost), .clear]).isSubset(of: Set(missing.issues)))
        let noBadge = try result("window.auto({...sample,ocrLabels:sample,ocrScores:[9981902],judgmentCandidates:[sample],ocrClear:window.clear([],[])},sample.chart)")
        let proof = try fused(noBadge)
        XCTAssertEqual(try OcrReading.read(json: proof.toJson()).reviewSummary(songs: [song]).play?.clearType, .fullRecall)
        for absent in ["scores", "pure", "shinyPure", "fars", "losts"] {
            var incomplete = noBadge
            var observed = try XCTUnwrap(noBadge["observations"] as? [String: Any])
            if ["scores", "fars", "losts"].contains(absent) { observed[absent] = [Int]() }
            else { observed.removeValue(forKey: absent) }
            incomplete["observations"] = observed
            XCTAssertTrue(try fused(incomplete).reviewSummary(songs: [song]).issues.contains(.clear), absent)
        }
        let conflict = try result("window.auto({...sample,ocrLabels:{shinyPure:771},judgmentCandidates:[sample],ocrClear:window.clear([],['FULL RECALL'])},sample.chart)")
        XCTAssertTrue(try fused(conflict).reviewSummary(songs: [song]).issues.contains(.shinyPure))

        context.evaluateScript("""
        var makeSong=(id,title)=>({id:String(id),title,aliases:[],artist:'',pack:'Test',charts:[
          {id:'c'+id,sequence:id,difficulty:'Future',level:'9',notes:795}]});
        var songs=[makeSong(59,'Iconoclast'),makeSong(60,'Different')];
        var tied=window.match(songs,[]), named=window.match(songs,['Iconoclast']);
        var chart=songs[0].charts[0], clear=window.clear([],['FULL RECALL']);
        """)
        for choices in ["tied", "named"] {
            for call in ["window.region({...sample,chart},[9981902],[3],[0],clear,false,\(choices),chart,'Future','9')",
                "window.auto({...sample,ocrLabels:{},ocrClear:clear,judgmentCandidates:[sample],candidates:\(choices),ocrDifficulty:'Future'},chart)"] {
                let output = try result(call)
                XCTAssertEqual(try fused(output).reviewSummary(songs: [song]).score == nil, choices == "tied", call)
                let identified = native([OcrTextCandidate(field: .title, text: song.title, confidence: 0.99),
                    OcrTextCandidate(field: .difficulty, text: "FTR", confidence: 0.99)])
                XCTAssertNotNil(try fused(output, vision: identified).reviewSummary(songs: [song]).score)
            }
        }
        for texts in ["['TRACK LOST','FULL RECALL']", "['TRACK LOST / FULL RECALL']"] {
            for call in ["window.region(sample,[9981902],[3],[0],window.clear([],\(texts)),false)",
                "window.auto({...sample,ocrLabels:{},judgmentCandidates:[sample],ocrClear:window.clear([],\(texts))},chart)"] {
                XCTAssertTrue(try fused(result(call)).reviewSummary(songs: [song]).issues.contains(.clearConflict))
            }
        }
        context.evaluateScript("""
        songs[0].charts.push({...chart,id:'c61',sequence:61,difficulty:'Beyond'});
        var siblings=window.match([songs[0]],['Iconoclast']);
        """)
        for difficulty in ["null", "'Future'"] {
            for call in ["window.region({...sample,chart},[9981902],[3],[0],clear,false,siblings,chart,\(difficulty),null)",
                "window.auto({...sample,ocrLabels:{},judgmentCandidates:[sample],ocrClear:clear,candidates:siblings,ocrDifficulty:\(difficulty)},chart)"] {
                XCTAssertEqual(try fused(result(call)).reviewSummary(songs: [song]).issues.contains(.ambiguousChart), difficulty == "null")
            }
        }
    }

    @MainActor
    func testSingleAndBatchConfirmOnceForTheDisplayedReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BatchOfflineProtocol.self]
        let app = AppStore(catalogRepository: CatalogRepository(baselineDatabaseURL: root.appendingPathComponent("catalog.db"), syncRoot: root),
            scoresDatabaseURL: root.appendingPathComponent("scores.db"), catalogSync: CatalogSync(syncRoot: root, sessionConfiguration: config))
        await app.load()
        await app.catalogCheckTask?.value
        let reading = try fused(["clear": "unknown"], vision: OcrCandidateFusion.resolve(candidates: [], regions: [:],
            songs: [song], cleared: true, clearType: .fullRecall))
        let single = OcrFlowCoordinator(store: app, batchRoot: root.appendingPathComponent("batches"))
        single.beginImport()
        try await single.waitForBatchWrites()
        single.resultState = .review(reading: reading)
        let singleID = single.reviewID
        XCTAssertTrue(app.scores.isEmpty)
        single.confirmSummary(reading, reviewID: singleID)
        single.confirmSummary(reading, reviewID: singleID)
        XCTAssertEqual(app.scores[59]?.judgments, judgments)
        XCTAssertEqual(app.scores[59]?.cleared, true)
        XCTAssertEqual(app.records[59]?.highScore.clearType, .fullRecall)
        XCTAssertEqual(app.history.count, 1)

        let batch = OcrFlowCoordinator(store: app, batchRoot: root.appendingPathComponent("batches"))
        batch.beginImport()
        try await batch.waitForBatchWrites()
        for color in [UIColor.red, .blue] {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 16)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
            }
            try await batch.appendBatchData(XCTUnwrap(image.pngData()), name: "sample.png")
        }
        let ids = try XCTUnwrap(batch.batch?.items.map(\.id))
        try await batch.openBatchItem(ids[0])
        let blocked = try fused(["pure": 789])
        batch.resultState = .review(reading: blocked)
        batch.confirmSummary(blocked, reviewID: batch.reviewID)
        XCTAssertNil(batch.batch?.items[0].confirmedRecord)
        let higher = try fused(["score": 9_981_903, "shinyPure": 771])
        batch.resultState = .review(reading: higher)
        let firstID = batch.reviewID
        let staged = expectation(description: "Summary stages the first item and advances")
        let sub = batch.$isBatchBusy.dropFirst().filter { !$0 }.first().sink { _ in staged.fulfill() }
        defer { sub.cancel() }
        batch.confirmSummary(higher, reviewID: firstID)
        batch.confirmSummary(higher, reviewID: firstID)
        await fulfillment(of: [staged], timeout: 8)
        XCTAssertEqual(batch.batch?.items[0].confirmedRecord?.score, 9_981_903)
        XCTAssertEqual(batch.activeBatchItemID, ids[1])
        batch.resultState = .review(reading: higher)
        batch.confirmSummary(higher, reviewID: firstID)
        XCTAssertFalse(batch.isBatchBusy)
        XCTAssertNil(batch.batch?.items[1].confirmedRecord)
        XCTAssertEqual(app.scores[59]?.value, 9_981_902)
        XCTAssertEqual(app.history.count, 1)
        try await batch.changeBatchItem(ids[1], action: "skip")
        try await batch.confirmBatch()
        try await batch.confirmBatch()
        XCTAssertEqual(app.scores[59]?.value, 9_981_903)
        XCTAssertEqual(app.history.count, 2)
        batch.finish()
    }
}
