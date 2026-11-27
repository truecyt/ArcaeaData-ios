@testable import ArcaeaCore
import XCTest

final class BundledResourcesTests: XCTestCase {
    private struct ResourceExpectation {
        let directory: String
        let filename: String
        let exactBytes: Int?
    }

    func testInkThemeTokens() {
        XCTAssertEqual(Ink.background, 0x101321)
        XCTAssertEqual(Ink.surface, 0x1A2034)
        XCTAssertEqual(Ink.line, 0x36415D)
        XCTAssertEqual(Ink.text, 0xF5F2FF)
        XCTAssertEqual(Ink.muted, 0xB0B9D4)
        XCTAssertEqual(Ink.primary, 0xC5B8FF)
        XCTAssertEqual(Ink.aqua, 0x98E4ED)
        XCTAssertEqual(Ink.dangerText, 0xFFA4BF)
        XCTAssertEqual(Ink.overlayCanvas, 0x0B0E19)
        XCTAssertEqual(Ink.zoomPillBg, 0xD91A2034)
    }

    func testBundledResourcesExistWithExpectedSubdirectoriesAndSizes() throws {
        let expectations: [ResourceExpectation] = [
            // Catalog
            ResourceExpectation(directory: "Catalog", filename: "catalog-v2.db", exactBytes: 217_088),
            ResourceExpectation(directory: "Catalog", filename: "cover-index.tsv", exactBytes: 46_630),
            ResourceExpectation(directory: "Catalog", filename: "web-catalog.json", exactBytes: 309_786),
            ResourceExpectation(directory: "Catalog", filename: "catalog-variants.json", exactBytes: 122),

            // GradeIcons
            ResourceExpectation(directory: "GradeIcons", filename: "grade_ex_plus.png", exactBytes: 5_589),
            ResourceExpectation(directory: "GradeIcons", filename: "grade_ex.png", exactBytes: 4_667),
            ResourceExpectation(directory: "GradeIcons", filename: "grade_aa.png", exactBytes: 4_772),
            ResourceExpectation(directory: "GradeIcons", filename: "grade_a.png", exactBytes: 2_873),
            ResourceExpectation(directory: "GradeIcons", filename: "grade_b.png", exactBytes: 3_360),
            ResourceExpectation(directory: "GradeIcons", filename: "grade_c.png", exactBytes: 3_638),
            ResourceExpectation(directory: "GradeIcons", filename: "grade_d.png", exactBytes: 3_603),

            // OCR
            ResourceExpectation(directory: "OCR", filename: "index.html", exactBytes: 314),
            ResourceExpectation(directory: "OCR", filename: "recognize.js", exactBytes: 90_002),
            ResourceExpectation(directory: "OCR", filename: "worker.min.js", exactBytes: 111_307),
            ResourceExpectation(directory: "OCR", filename: "tesseract-core-lstm.wasm.js", exactBytes: 3_896_484),
            ResourceExpectation(directory: "OCR", filename: "eng.traineddata.gz", exactBytes: 2_952_873),
            ResourceExpectation(directory: "OCR", filename: "jpn.traineddata.gz", exactBytes: 2_030_256),
            ResourceExpectation(directory: "OCR", filename: "jackets-fp.json", exactBytes: 190_687),
            ResourceExpectation(directory: "OCR", filename: "tesseract-core-LICENSE", exactBytes: 11_358),
            ResourceExpectation(directory: "OCR", filename: "tesseract-LICENSE.md", exactBytes: 11_357),
        ]

        for item in expectations {
            let nsFilename = item.filename as NSString
            let fileExtension = nsFilename.pathExtension
            let resourceName = nsFilename.deletingPathExtension

            let url = try XCTUnwrap(
                Bundle.main.url(
                    forResource: resourceName,
                    withExtension: fileExtension.isEmpty ? nil : fileExtension,
                    subdirectory: item.directory
                ),
                "Missing bundled resource \(item.directory)/\(item.filename)"
            )

            XCTAssertEqual(url.lastPathComponent, item.filename)
            XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, item.directory)

            let data = try Data(contentsOf: url)
            if let exactBytes = item.exactBytes {
                XCTAssertEqual(
                    data.count,
                    exactBytes,
                    "Unexpected size for \(item.directory)/\(item.filename)"
                )
            } else {
                XCTAssertGreaterThan(data.count, 0)
            }
        }
    }
}
