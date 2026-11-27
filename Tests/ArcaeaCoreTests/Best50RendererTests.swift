import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import ArcaeaCore

final class Best50RendererTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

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
            XCTAssertEqual(try rgb(poster, 60 + x, 346 + y), expected, "first chart")
            XCTAssertEqual(try rgb(poster, 1580 + x, 200 + y), expected, "featured chart")
        }
        XCTAssertEqual(try rgb(poster, 1800, 478), 0x727CB0) // Rank 10, top edge
        XCTAssertEqual(try rgb(poster, 200, 620), Ink.line)  // Rank 11, top edge
    }

    func testCachedArtworkIsCroppedAndDrawnUpright() async throws {
        let (directory, cache) = try makeFixture()
        let (best, covers) = try populatedBest()
        // Lossless 8x4 WebP. The center is red over blue, with magenta side bands.
        let bytes = try XCTUnwrap(Data(base64Encoded: "UklGRiwAAABXRUJQVlA4TB8AAAAvB8AAABcQ8y8gKPJ/tPkPj0BIQCT/ZP98juh/3CECAA=="))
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

    private func makeFixture() throws -> (URL, CoverImageCache) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let covers = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ForbiddenPosterNetwork.self]
        let session = URLSession(configuration: config)
        addTeardownBlock {
            session.invalidateAndCancel()
            try FileManager.default.removeItem(at: directory)
        }
        return (directory, CoverImageCache(cacheDirectory: covers, session: session))
    }

    private func populatedBest() throws -> (LocalBest, CoverIndex) {
        let alias = ChartVariant(title: "Beyond Alias", artist: "", pack: "Final Verdict")
        let charts = (1...12).map {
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
