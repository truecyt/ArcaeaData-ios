import ArcaeaCore
import Foundation
import XCTest

final class OcrReadingTests: XCTestCase {
    func testFindLocalHandlesNFKCAndSmartQuotesAndDisambiguatesByPackOrNotes() throws {
        let first = makeSong(id: 1, title: "Ｋｅｅｐ　‘Ｓｉｌｅｎｃｅ’", pack: "Event Pack", chartID: 11, notes: 100)
        let second = makeSong(id: 2, title: "Keep 'Silence'", pack: "Other Pack", chartID: 21, notes: 150)
        let songs = [first, second]
        let byPack = OcrChart(title: "  KEEP\t'SILENCE'\n", pack: "Ｅｖｅｎｔ　Ｐａｃｋ", difficulty: "future",
                              notes: 150, sequence: nil)
        XCTAssertEqual(byPack.findLocal(songs: songs)?.chart.id, 11)

        let byNotes = OcrChart(title: "Keep ’Silence’", pack: "Unrecognized", difficulty: "fTr",
                               notes: 150, sequence: nil)
        XCTAssertEqual(byNotes.findLocal(songs: songs)?.chart.id, 21)

        let samePack = makeSong(id: 3, title: "Keep 'Silence'", pack: "Event Pack", chartID: 31, notes: 150)
        XCTAssertEqual(byPack.findLocal(songs: songs + [samePack])?.chart.id, 31)
        let duplicate = makeSong(id: 4, title: "Keep 'Silence'", pack: "Event Pack", chartID: 41, notes: 150)
        XCTAssertNil(byPack.findLocal(songs: songs + [samePack, duplicate]))
        let bySequence = OcrChart(title: "Keep 'Silence'", pack: "Event Pack", difficulty: "FTR",
                                  notes: 150, sequence: 41)
        XCTAssertEqual(bySequence.findLocal(songs: songs + [samePack, duplicate])?.chart.id, 41)

        let variant = ChartVariant(title: "別の曲名", artist: "", pack: "Variant Pack")
        let variantSong = makeSong(id: 5, title: "Base title", pack: "Base Pack", chartID: 51, notes: 200,
                                   variant: variant)
        let variantChart = OcrChart(title: "別の曲名", pack: "Variant Pack", difficulty: "Future",
                                    notes: 200, sequence: 51)
        XCTAssertEqual(variantChart.findLocal(songs: [variantSong])?.chart.id, 51)
        XCTAssertNil(OcrChart(title: "Base title", pack: "Base Pack", difficulty: "Future", notes: 200,
                              sequence: 51).findLocal(songs: [variantSong]))

        let reading = try OcrReading.read(json: swanSongJSON())
        let swanSong = makeSong(id: 6, title: "Swan Song", pack: "Lucent Historia", chartID: 480, notes: 1225)
        XCTAssertEqual(reading.findLocal(songs: [swanSong])?.chart.id, 480)
    }

    func testVerifiedScoreAcceptsVerifiedAndRepairedOnlyWhenFormulaMatches() throws {
        let chart = makeSong(id: 1, title: "Swan Song", pack: "Lucent Historia", chartID: 480, notes: 1225).charts[0]
        for status in ["verified", "repaired"] {
            var json = swanSongJSON()
            json["verification"] = status
            let reading = try OcrReading.read(json: json)
            let score = try XCTUnwrap(reading.verifiedScore(localChart: chart))
            XCTAssertEqual(score.value, 9_845_922)
            XCTAssertEqual(score.judgments, Judgments(pure: 1190, shinyPure: 1025, far: 32, lost: 3))
            XCTAssertNil(score.cleared)
        }

        let invalidFields: [[String: Any]] = [
            ["score": 9_845_923], ["pure": 1191], ["shinyPure": 1026],
            ["verification": "partial"], ["far": 1226], ["lost": NSNull()], ["score": NSNull()],
            ["chart": ["title": "Swan Song", "pack": "Lucent Historia", "difficulty": "Future", "notes": 1226]],
            ["chart": NSNull()],
        ]
        for changed in invalidFields {
            let json = swanSongJSON().merging(changed) { _, replacement in replacement }
            XCTAssertNil(try OcrReading.read(json: json).verifiedScore(localChart: chart), "\(changed)")
        }

        var json = swanSongJSON()
        json["clear"] = "failed"
        XCTAssertEqual(try OcrReading.read(json: json).verifiedScore(localChart: chart)?.cleared, false)
        json["clear"] = "cleared"
        XCTAssertEqual(try OcrReading.read(json: json).verifiedScore(localChart: chart)?.cleared, true)
    }

    func testDefaultBoxesLandscapeAndRatioBucket() throws {
        XCTAssertEqual(OcrRegionBox.aspectRatioBucket(width: 1280, height: 905), "ratio_28")
        XCTAssertEqual(OcrRegionBox.aspectRatioBucket(width: 1521, height: 720), "ratio_42")
        for (width, height) in [(1280, 905), (1521, 720), (720, 1280)] {
            let boxes = OcrRegionBox.defaultBoxes(width: width, height: height)
            XCTAssertEqual(Set(boxes.keys), Set(OcrRegionKind.allCases))
            for box in boxes.values {
                XCTAssertGreaterThanOrEqual(box.x, 0)
                XCTAssertGreaterThanOrEqual(box.y, 0)
                XCTAssertGreaterThanOrEqual(box.w, 0.03)
                XCTAssertGreaterThanOrEqual(box.h, 0.025)
                XCTAssertLessThanOrEqual(box.x + box.w, 1.000001)
                XCTAssertLessThanOrEqual(box.y + box.h, 1.000001)
            }
            let json = OcrRegionBox.toJson(boxes)
            XCTAssertEqual(Set(json.keys), Set(["title", "difficulty", "score", "far", "lost"]))
            XCTAssertTrue(JSONSerialization.isValidJSONObject(json))
        }

        let landscape = OcrRegionBox.defaultBoxes(width: 1521, height: 720)
        let title = try XCTUnwrap(landscape[.title])
        XCTAssertEqual(title.x, 0.3189349, accuracy: 0.000001)
        XCTAssertEqual(title.y, 0.089375, accuracy: 0.000001)
        XCTAssertEqual(title.w, 0.3621302, accuracy: 0.000001)
        XCTAssertEqual(title.h, 0.106875, accuracy: 0.000001)
        let far = try XCTUnwrap(landscape[.far])
        XCTAssertEqual(far.x, 0.4978698, accuracy: 0.000001)
        XCTAssertEqual(far.y, 0.77, accuracy: 0.000001)
        XCTAssertEqual(far.w, 0.05218935, accuracy: 0.000001)
        XCTAssertEqual(far.h, 0.054, accuracy: 0.000001)
    }

    func testRegionBoxClampPreservesMinimumSizeAndSerializesXYWH() throws {
        let box = OcrRegionBox(x: -0.2, y: 1.4, w: 2, h: 0).clamped()
        XCTAssertEqual(box.x, 0)
        XCTAssertEqual(box.y, 0.975, accuracy: 0.000001)
        XCTAssertEqual(box.w, 1)
        XCTAssertEqual(box.h, 0.025)
        let json = box.toJson()
        XCTAssertEqual(Set(json.keys), Set(["x", "y", "w", "h"]))
        let encoded = try JSONSerialization.data(withJSONObject: json)
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: NSNumber])
        XCTAssertEqual(decoded["x"]?.floatValue, 0)
        XCTAssertEqual(try XCTUnwrap(decoded["y"]?.floatValue), 0.975, accuracy: 0.000001)
    }

    func testReadingJsonPreservesTriStateAndIgnoresNonnumericJudgments() throws {
        for clear in ["cleared", "failed", "unknown"] {
            var json = swanSongJSON()
            json["clear"] = clear
            let reading = try OcrReading.read(json: json)
            let serialized = reading.toJson()
            let data = try JSONSerialization.data(withJSONObject: serialized)
            let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(try OcrReading.read(json: decoded), reading)
            switch clear {
            case "cleared": XCTAssertEqual(reading.cleared, true)
            case "failed": XCTAssertEqual(reading.cleared, false)
            default:
                XCTAssertNil(reading.cleared)
                XCTAssertNil(serialized["clear"])
            }
        }

        var json = swanSongJSON()
        json["score"] = "9845922"
        json["far"] = true
        json["lost"] = NSNull()
        json["shinyPure"] = 1025.75
        let reading = try OcrReading.read(json: json)
        XCTAssertNil(reading.score)
        XCTAssertNil(reading.far)
        XCTAssertNil(reading.lost)
        XCTAssertEqual(reading.shinyPure, 1025)
        XCTAssertThrowsError(try OcrReading.read(json: [:]))
        XCTAssertThrowsError(try OcrReading.read(json: ["verification": "partial", "chart": ["title": "Only title"]]))

        let optionalStrings = try OcrReading.read(json: ["verification": "partial", "message": true, "debugLog": 123])
        XCTAssertEqual(optionalStrings.message, "true")
        XCTAssertEqual(optionalStrings.debugLog, "123")
    }

    func testOcrReturnStateJsonRoundTrip() throws {
        let reading = try OcrReading.read(json: swanSongJSON())
        let states: [OcrReturnState] = [
            .review(reading: reading),
            .editScore(chartId: 480, reading: reading, reviewTitle: "校对 Swan Song", scoreText: "9 845",
                       farText: "32", lostText: "", shinyText: "1025", clearedIndex: 0),
            .editScore(chartId: 480, reading: nil, reviewTitle: nil, scoreText: "", farText: "", lostText: "3",
                       shinyText: "", clearedIndex: 1),
            .editScore(chartId: 480, reading: reading, reviewTitle: nil, scoreText: "9845922", farText: "32",
                       lostText: "3", shinyText: "", clearedIndex: 2),
            .failure(message: "无法确认本局分数"),
            .options,
        ]
        for state in states {
            let json = state.toJson()
            let data = try JSONSerialization.data(withJSONObject: json)
            let raw = String(decoding: data, as: UTF8.self)
            XCTAssertEqual(OcrReturnState.fromJson(raw), state)
        }

        XCTAssertNil(OcrReturnState.fromJson(nil))
        XCTAssertNil(OcrReturnState.fromJson("  \n"))
        XCTAssertNil(OcrReturnState.fromJson("{"))
        XCTAssertNil(OcrReturnState.fromJson(#"{"kind":"unknown"}"#))
        XCTAssertNil(OcrReturnState.fromJson(#"{"kind":"review"}"#))
        XCTAssertNil(OcrReturnState.fromJson(#"{"kind":"edit_score","chartId":0}"#))
        XCTAssertEqual(OcrReturnState.fromJson(#"{"kind":"edit_score","chartId":480}"#),
                       .editScore(chartId: 480, reading: nil, reviewTitle: nil, scoreText: "", farText: "",
                                  lostText: "", shinyText: "", clearedIndex: 0))
        XCTAssertEqual(OcrReturnState.fromJson(#"{"kind":"edit_score","chartId":"480.9","scoreText":123}"#),
                       .editScore(chartId: 480, reading: nil, reviewTitle: nil, scoreText: "123", farText: "",
                                  lostText: "", shinyText: "", clearedIndex: 0))
        XCTAssertNil(OcrReturnState.fromJson(#"{"kind":"edit_score","chartId":480,"reviewTitle":123}"#))
    }

    func testDiagnosticsCapsLogsAndDescribesLocalMapping() throws {
        XCTAssertEqual(OcrDiagnostics.clampLog("  short log  "), "  short log  ")
        for character in ["a", "😀"] {
            let clamped = OcrDiagnostics.clampLog(String(repeating: character, count: 12_001))
            XCTAssertLessThanOrEqual(clamped.utf16.count, OcrDiagnostics.maxLogChars)
            XCTAssertTrue(clamped.hasSuffix("\n…(truncated)"))
            XCTAssertFalse(clamped.contains("�"))
        }
        let report = OcrDiagnostics.buildReport(appVersion: "0.1.0", osVersion: "16.4", deviceModel: "iPhone",
                                                mode: "region", theme: "default", japanese: false, fileName: "result.png",
                                                fileBytes: 1234, dimensions: (width: 1521, height: 720), elapsedMs: 250,
                                                outcome: "verified", jsLog: "  engine output\n", consoleLines: ["worker ready"])
        XCTAssertEqual(report, """
        [Arcaea OCR Log]
        app=v0.1.0 ios=16.4 device=iPhone
        mode=region theme=default jpn=false elapsed=250ms outcome=verified
        image=result.png 1521x720 1234B

        [OCR Engine]
        engine output

        [WebView Console]
        worker ready
        """)

        let reading = try OcrReading.read(json: swanSongJSON())
        let song = makeSong(id: 1, title: "Swan Song", pack: "Lucent Historia", chartID: 480, notes: 1225)
        let mapped = OcrDiagnostics.appendLocalMapping(baseLog: report, catalogVersion: "1", catalogSynced: true,
                                                       reading: reading, matched: (song, song.charts[0]),
                                                       verified: reading.verifiedScore(localChart: song.charts[0]))
        XCTAssertTrue(mapped.contains("[iOS Mapping]\ncatalog=1 (synced)"))
        XCTAssertTrue(mapped.contains("localMatch=#480 Swan Song [FTR 9+, n=1225]"))
        XCTAssertTrue(mapped.contains("verifiedScore=OK score=9845922 P=1190(SP=1025) F=32 L=3 cleared=null"))
        let missing = OcrDiagnostics.appendLocalMapping(baseLog: "", catalogVersion: " ", catalogSynced: false,
                                                        reading: reading, matched: nil, verified: nil)
        XCTAssertTrue(missing.contains("catalog=? (bundled)"))
        XCTAssertTrue(missing.contains("localMatch=NONE (webChart=Swan Song / Future / pack=Lucent Historia / n=1225)"))
        XCTAssertTrue(missing.contains("verifiedScore=NULL verify=verified webNotes=1225 localNotes=null"))
    }

    private func makeSong(id: Int, title: String, pack: String, chartID: Int, notes: Int,
                          variant: ChartVariant? = nil) -> Song {
        let chart = Chart(id: chartID, songId: id, difficulty: .ftr, level: "9+", constant: 9.9,
                          notes: notes, version: "", variant: variant)
        return Song(id: id, title: title, artist: "", pack: pack, charts: [chart])
    }

    private func swanSongJSON() -> [String: Any] {
        [
            "chart": ["title": "Swan Song", "pack": "Lucent Historia", "difficulty": "Future", "notes": 1225, "sequence": 480],
            "score": 9_845_922, "pure": 1190, "shinyPure": 1025, "far": 32, "lost": 3,
            "verification": "verified", "message": "", "debugLog": "fixture log",
        ]
    }
}
