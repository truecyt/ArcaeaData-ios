import CoreGraphics
import Foundation
import XCTest
@testable import ArcaeaCore

final class CoverImageCacheTests: XCTestCase {
    func testCachedLookupReadsWebPWithoutDownloading() async throws {
        let (cache, directory) = try makeCache()
        let url = CoverIndex.defaultBaseUrl + "valid.webp"
        let fileURL = await cache.diskFileURL(for: url)

        let miss = await cache.cachedCGImage(for: url)
        XCTAssertNil(miss)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

        let webP = try XCTUnwrap(Data(base64Encoded: CoverProtocol.webPBase64))
        try webP.write(to: fileURL)
        let image = await cache.cachedCGImage(for: url)
        XCTAssertEqual(image?.width, 2)
        XCTAssertEqual(image?.height, 2)
    }

    func testLoadDoesNotPersistInvalidResponseAndRepairsCorruptCachedFile() async throws {
        let (cache, _) = try makeCache()
        let invalidURL = CoverIndex.defaultBaseUrl + "invalid.webp"
        let invalidFile = await cache.diskFileURL(for: invalidURL)
        let invalid = await cache.loadCGImage(for: invalidURL)
        XCTAssertNil(invalid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: invalidFile.path))

        let validURL = CoverIndex.defaultBaseUrl + "valid.webp"
        let validFile = await cache.diskFileURL(for: validURL)
        try Data("corrupt".utf8).write(to: validFile)
        let result = await cache.loadCGImage(for: validURL)
        XCTAssertEqual(result?.width, 2)
        XCTAssertEqual(try Data(contentsOf: validFile), Data(base64Encoded: CoverProtocol.webPBase64))
    }

    func testLoadRejectsNonProductionCoverURL() async throws {
        let (cache, _) = try makeCache()
        for url in ["https://example.com/valid.webp", "http://covers.truecyt.top/low/valid.webp"] {
            let image = await cache.loadCGImage(for: url)
            XCTAssertNil(image)
        }
    }

    private func makeCache() throws -> (CoverImageCache, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CoverProtocol.self]
        let session = URLSession(configuration: configuration)
        return (CoverImageCache(cacheDirectory: directory, session: session), directory)
    }
}

private final class CoverProtocol: URLProtocol {
    static let webPBase64 = "UklGRhwAAABXRUJQVlA4TA8AAAAvAUAAAAcQ0f/+ByKi/wEA"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil),
              let webP = Data(base64Encoded: Self.webPBase64) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: url.lastPathComponent == "valid.webp" ? webP : Data("invalid".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
