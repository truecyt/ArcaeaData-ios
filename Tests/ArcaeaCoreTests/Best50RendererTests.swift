import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import ArcaeaCore
@testable import ArcaeaData

final class Best50RendererTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testFriendIDFormattingPreservesLeadingZerosAndOmitsBlankLabels() {
        XCTAssertNil(Best50Renderer.formattedFriendID(" \n "))
        XCTAssertEqual(Best50Renderer.formattedFriendID("001234567"), "001 234 567")
        XCTAssertEqual(Best50Renderer.formattedFriendID(" 001 23 4567 "), "001 234 567")
        XCTAssertEqual(Best50Renderer.formattedFriendID(" 1234 "), "1234")
    }

    @MainActor
    func testHiddenFriendIDProducesSamePNGAsEmptyIDAndCanBeShownAgain() async throws {
        let (_, cache) = try makeFixture()
        let app = AppStore(coverCache: cache)
        let savedID = "001234567"
        let date = Date()
        func render(_ id: String, hidden: Bool = false) async throws -> Data {
            let file = try await app.generateBest50Image(now: date, friendID: id, hideFriendID: hidden)
            defer { try? FileManager.default.removeItem(at: file) }
            XCTAssertFalse(file.lastPathComponent.contains(savedID))
            return try Data(contentsOf: file)
        }

        let visible = try await render(savedID)
        let hidden = try await render(savedID, hidden: true)
        let empty = try await render("")
        let restored = try await render(savedID)
        XCTAssertNotEqual(visible, hidden)
        XCTAssertEqual(hidden, empty)
        XCTAssertEqual(restored, visible)
    }

    func testEmptyBest50ProducesValid2200x1814PNG() async throws {
        let (directory, cache) = try makeFixture()
        let file = try await Best50Renderer.generatePNG(
            best: .from(songs: [], scores: [:]), covers: .empty, coverCache: cache,
            gradeIconProvider: { _ in nil }, outputDirectory: directory, now: now
        )
        XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL.path, directory.standardizedFileURL.path)
        XCTAssertEqual(file.pathExtension, "png")
        let bytes = try Data(contentsOf: file)
        XCTAssertEqual(Array(bytes.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
        let poster = try decode(file)
        XCTAssertEqual(poster.width, 2200)
        XCTAssertEqual(poster.height, 1814)
        // Sample opaque panel interiors in image coordinates measured from the top.
        XCTAssertEqual(try rgb(poster, 1600, 240), 0x202943)
        XCTAssertEqual(try rgb(poster, 75, 400), 0x202943)
        XCTAssertEqual(try rgb(poster, 2132, 1730), 0x171E33)
        // Kotlin Random(50) puts a star at (1029.05, 60.82), well clear of all labels.
        let starRed = try rgb(poster, 1029, 61) >> 16
        let backgroundRed = try rgb(poster, 1034, 61) >> 16
        XCTAssertGreaterThan(starRed, backgroundRed + 40)
        // A second vertical flip while drawing text puts the heading below its y=160 baseline.
        let headerSamples = try stride(from: 103, to: 154, by: 10).flatMap { y in
            try stride(from: 55, to: 300, by: 10).map { x in try rgb(poster, x, y) }
        }
        XCTAssertGreaterThan(headerSamples.filter { $0 == Ink.text }.count, 15)
    }

    func testPopulatedBest50OfflineUsesPlaceholderAndFormatsScore() async throws {
        let (directory, cache) = try makeFixture()
        let (best, covers) = try populatedBest()
        let file = try await Best50Renderer.generatePNG(
            best: best, covers: covers, coverCache: cache, gradeIconProvider: { _ in nil },
            outputDirectory: directory, now: now
        )
        let poster = try decode(file)
        XCTAssertEqual(poster.width, 2200)
        XCTAssertEqual(poster.height, 1814)
        XCTAssertEqual(Best50Renderer.scoreText(9_845_922), "09'845'922")
        let placeholder = try XCTUnwrap(ArtworkPlaceholder.renderCGImage(
            title: "Beyond Alias", pack: "Final Verdict", size: CGSize(width: 104, height: 104)
        ))
        for (x, y) in [(8, 20), (25, 67), (51, 51), (59, 60), (74, 51)] {
            let expected = try rgb(placeholder, x, y)
            // Gradient dithering may change a channel by one at a different canvas origin.
            for (left, top) in [(60, 346), (1580, 200)] {
                let actual = try rgb(poster, left + x, top + y)
                for shift in [0, 8, 16] {
                    XCTAssertLessThanOrEqual(abs(Int((actual >> shift) & 255) - Int((expected >> shift) & 255)), 2)
                }
            }
        }
        XCTAssertEqual(try rgb(poster, 1800, 478), 0x727CB0) // Rank 10, top edge
        XCTAssertEqual(try rgb(poster, 200, 620), Ink.line)  // Rank 11, top edge
    }

    func testReportListsUniqueMissingCoversInRankOrderOnlyForRankedCharts() async throws {
        let (directory, cache) = try makeFixture()
        let (best, _) = try populatedBest(count: 51)
        let covers = try CoverIndex.read(lines: [
            "51\toutside.webp", "50\tlast.webp", "2\tcached.webp", "1\tshared.webp", "3\tshared.webp"
        ])
        let cached = try XCTUnwrap(covers.url(for: 2))
        try coverFixture().write(to: await cache.diskFileURL(for: cached))
        let last = try XCTUnwrap(covers.url(for: 50))
        try Data("corrupt".utf8).write(to: await cache.diskFileURL(for: last))

        let output = try await Best50Renderer.generatePNGWithReport(
            best: best, covers: covers, coverCache: cache, gradeIconProvider: { _ in nil },
            outputDirectory: directory, now: now
        )
        XCTAssertEqual(output.missingCoverURLs, [try XCTUnwrap(covers.url(for: 1)), last])
        XCTAssertEqual(try decode(output.fileURL).width, 2200)
    }

    @MainActor
    func testTargetedFetchFillsCacheAndRedrawReportsNoMissingCovers() async throws {
        let (directory, cache) = try makeFixture(protocolClass: ControlledCoverProtocol.self)
        let (best, covers) = try populatedBest(count: 3)
        let bytes = try coverFixture()
        let server = CoverServer(image: bytes)
        ControlledCoverProtocol.register(server)
        defer { ControlledCoverProtocol.register(nil) }
        server.releaseAll()
        let cached = try XCTUnwrap(covers.url(for: 2))
        try bytes.write(to: await cache.diskFileURL(for: cached))
        func render() async throws -> Best50RenderOutput {
            try await Best50Renderer.generatePNGWithReport(
                best: best, covers: covers, coverCache: cache, gradeIconProvider: { _ in nil },
                outputDirectory: directory, now: now
            )
        }

        let first = try await render()
        XCTAssertTrue(server.started.isEmpty)
        let expected = try [1, 3].map { try XCTUnwrap(covers.url(for: $0)) }
        XCTAssertEqual(first.missingCoverURLs, expected)
        let app = AppStore(coverCache: cache)
        let result = await app.fetchMissingCovers(first.missingCoverURLs) { _ in }
        XCTAssertEqual(result.downloaded, 2)
        XCTAssertEqual(app.coverCacheStats.fileCount, 3)
        let redrawn = try await render()
        XCTAssertEqual(server.started.sorted(), expected)
        XCTAssertTrue(redrawn.missingCoverURLs.isEmpty)
        XCTAssertNotEqual(redrawn.fileURL, first.fileURL)
        XCTAssertEqual(try rgb(decode(redrawn.fileURL), 80, 368), 0xFF0000)
    }

    func testCachedArtworkIsCroppedAndDrawnUpright() async throws {
        let (directory, cache) = try makeFixture()
        let (best, covers) = try populatedBest()
        let bytes = try coverFixture()
        let coverURL = try XCTUnwrap(covers.url(for: 1))
        let cachedFile = await cache.diskFileURL(for: coverURL)
        try bytes.write(to: cachedFile)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let icon = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let file = try await Best50Renderer.generatePNG(
            best: best, covers: covers, coverCache: cache, gradeIconProvider: { $0 == "EX" ? icon : nil },
            outputDirectory: directory, now: now
        )
        let poster = try decode(file)
        XCTAssertEqual(try rgb(poster, 80, 368), 0xFF0000)
        XCTAssertEqual(try rgb(poster, 80, 428), 0x0000FF)
        XCTAssertEqual(try rgb(poster, 413, 378), 0xFF0000)
        XCTAssertEqual(try rgb(poster, 413, 396), 0x0000FF)
    }

    func testFullBest50DrawsAllFiveFinalRowCovers() async throws {
        let (directory, cache) = try makeFixture()
        let (best, covers) = try populatedBest(count: 50)
        XCTAssertEqual(best.entries.count, 50)
        let bytes = try coverFixture()
        // Only ranks 46 through 50 have this distinctive cached artwork.
        for id in 46...50 {
            let url = try XCTUnwrap(covers.url(for: id))
            let file = await cache.diskFileURL(for: url)
            try bytes.write(to: file)
        }
        let file = try await Best50Renderer.generatePNG(
            best: best, covers: covers, coverCache: cache, gradeIconProvider: { _ in nil },
            outputDirectory: directory, now: now
        )
        let poster = try decode(file)
        XCTAssertEqual(poster.width, 2200)
        XCTAssertEqual(poster.height, 1814)
        // Tenth-row cards begin at y=1614. Sample the center of both color bands.
        for (column, x) in [112, 536, 960, 1384, 1808].enumerated() {
            XCTAssertEqual(try rgb(poster, x, 1650), 0xFF0000, "rank \(46 + column)")
            XCTAssertEqual(try rgb(poster, x, 1702), 0x0000FF, "rank \(46 + column)")
        }
    }

    func testExpiredCacheFilesPrunedAfter24Hours() async throws {
        let (directory, cache) = try makeFixture()
        let old = directory.appendingPathComponent("old.png")
        let recent = directory.appendingPathComponent("recent.png")
        for (file, age) in [(old, 25), (recent, 23)] {
            try Data().write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-Double(age) * 3600)],
                                                  ofItemAtPath: file.path)
        }
        let file = try await Best50Renderer.generatePNG(
            best: .from(songs: [], scores: [:]), covers: .empty, coverCache: cache,
            gradeIconProvider: { _ in nil }, outputDirectory: directory, now: now
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    private func makeFixture(protocolClass: URLProtocol.Type = ForbiddenPosterNetwork.self) throws -> (URL, CoverImageCache) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let covers = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolClass]
        let session = URLSession(configuration: config)
        addTeardownBlock {
            session.invalidateAndCancel()
            try FileManager.default.removeItem(at: directory)
        }
        return (directory, CoverImageCache(cacheDirectory: covers, session: session))
    }

    private func coverFixture() throws -> Data {
        // Lossless 80x40 WebP. The center is red over blue, with magenta side bands.
        try XCTUnwrap(Data(base64Encoded: "UklGRjYAAABXRUJQVlA4TCkAAAAvT8AJABcQ8y8gKPJ/tPkPj0BN20ZQSZZkaX7z3RbR/wmga+R4exgfAAA="))
    }

    private func populatedBest(count: Int = 12) throws -> (LocalBest, CoverIndex) {
        let alias = ChartVariant(title: "Beyond Alias", artist: "", pack: "Final Verdict")
        let charts = (1...count).map {
            Chart(id: $0, songId: 1, difficulty: $0 == 1 ? .byd : .ftr, level: "10", constant: 10,
                  notes: 1417, version: "", variant: $0 == 1 ? alias : nil)
        }
        let song = Song(id: 1, title: "Base Title", artist: "", pack: "Base", charts: charts)
        let score = LocalScore(value: 9_845_922, judgments: nil, cleared: nil, updatedAt: 1)
        let scores = Dictionary(uniqueKeysWithValues: charts.map { ($0.id, score) })
        let covers = try CoverIndex.read(lines: charts.map { "\($0.id)\tcover-\($0.id).webp" })
        return (.from(songs: [song], scores: scores), covers)
    }

    private func decode(_ url: URL) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func rgb(_ image: CGImage, _ x: Int, _ y: Int) throws -> UInt32 {
        let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let p = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return UInt32(p[0]) << 16 | UInt32(p[1]) << 8 | UInt32(p[2])
    }
}

private final class ForbiddenPosterNetwork: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTFail("Offline poster started a network request")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
