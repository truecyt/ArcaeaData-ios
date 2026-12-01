import ArcaeaCore
import Foundation
import XCTest

final class OcrEvidenceTests: XCTestCase {
    func testWeakVisualEvidenceCannotBecomeVerifiedThroughFormulaOrRestart() throws {
        let song = makeSong(notes: 1448)
        let reading = OcrCandidateFusion.resolve(candidates: candidates(far: [("1", 0.3)]),
            regions: regions, songs: [song], cleared: nil)
        XCTAssertNil(reading.verifiedScore(localChart: song.charts[0]))
        XCTAssertTrue(reading.evidence?.reviewFields.contains(.far) == true)
        let data = try JSONSerialization.data(withJSONObject: reading.toJson())
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let restored = try OcrReading.read(json: json)
        XCTAssertEqual(restored, reading)
        XCTAssertNil(restored.verifiedScore(localChart: song.charts[0]))
    }

    func testMultipleFormulaSolutionsRequireAllInvolvedNumericFields() {
        let song = makeSong(notes: 3000)
        var input = candidates(far: [("0", 0.99), ("1", 0.99)])
        input.removeAll { $0.field == .score }
        input.append(OcrTextCandidate(field: .score, text: "10000000", confidence: 0.99))
        let reading = OcrCandidateFusion.resolve(candidates: input, regions: regions, songs: [song], cleared: true)
        XCTAssertNil(reading.verifiedScore(localChart: song.charts[0]))
        XCTAssertTrue(Set([OcrRegionKind.score, .far, .lost]).isSubset(of: Set(reading.evidence?.reviewFields ?? [])))
    }

    func testUniqueStrongCandidatesUseIntegerFormulaAndPreserveUnknownClear() throws {
        let song = makeSong(notes: 1448)
        let reading = OcrCandidateFusion.resolve(candidates: candidates(far: [("1", 0.99)]),
            regions: regions, songs: [song], cleared: nil)
        let score = try XCTUnwrap(reading.verifiedScore(localChart: song.charts[0]))
        XCTAssertEqual(score.value, 9_997_915)
        XCTAssertEqual(score.judgments, Judgments(pure: 1447, shinyPure: 1369, far: 1, lost: 0))
        XCTAssertNil(score.cleared)
    }

    func testFallbackDisagreementCannotSilentlySelectFormulaValidDigits() {
        let song = makeSong(notes: 1448)
        let native = OcrCandidateFusion.resolve(candidates: candidates(far: [("1", 0.99)]),
            regions: regions, songs: [song], cleared: nil)
        let fallback = OcrReading(chart: native.chart, score: native.score, pure: native.pure,
            shinyPure: native.shinyPure, far: 9, lost: 0, verification: "partial")
        for automatic in [false, true] {
            let fused = OcrCandidateFusion.fuse(native: native, fallback: fallback, songs: [song], automatic: automatic)
            XCTAssertEqual(fused.far, 1)
            XCTAssertNil(fused.verifiedScore(localChart: song.charts[0]))
            XCTAssertTrue(fused.evidence?.reviewFields.contains(.far) == true)
        }
    }

    func testFormulaCannotDiscardConflictingStrongVisualCandidate() throws {
        let song = makeSong(notes: 1448)
        let reading = OcrCandidateFusion.resolve(candidates: candidates(far: [("1", 0.99), ("9", 0.96)]),
            regions: regions, songs: [song], cleared: nil)
        XCTAssertEqual(reading.far, 1)
        XCTAssertNil(reading.verifiedScore(localChart: song.charts[0]))
        XCTAssertTrue(reading.evidence?.reviewFields.contains(.far) == true)
        let restored = try OcrReading.read(json: reading.toJson())
        XCTAssertNil(restored.verifiedScore(localChart: song.charts[0]))
    }

    private var regions: [OcrRegionKind: OcrRegionBox] {
        OcrRegionBox.defaultBoxes(width: 1280, height: 720)
    }

    private func candidates(far: [(String, Float)]) -> [OcrTextCandidate] {
        [OcrTextCandidate(field: .title, text: "Breach of Faith", confidence: 0.99),
         OcrTextCandidate(field: .difficulty, text: "BEYOND 11", confidence: 0.99),
         OcrTextCandidate(field: .score, text: "09,997,915", confidence: 0.99),
         OcrTextCandidate(field: .lost, text: "0", confidence: 0.99)]
        + far.map { OcrTextCandidate(field: .far, text: $0.0, confidence: $0.1) }
    }

    private func makeSong(notes: Int) -> Song {
        Song(id: 1, title: "Breach of Faith", artist: "", pack: "Test", charts: [
            Chart(id: 471, songId: 1, difficulty: .byd, level: "11", constant: 11,
                  notes: notes, version: "", variant: nil)
        ])
    }
}
