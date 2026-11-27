import CoreGraphics
import Foundation
import XCTest
@testable import ArcaeaCore

final class CoverImageCacheTests: XCTestCase {
    func testCachedLookupReadsWebPWithoutDownloading() async throws {
        let url = CoverIndex.defaultBaseUrl + "offline.webp"
        let (cache, directory, requests) = try makeCache(urls: [url])
        let fileURL = await cache.diskFileURL(for: url)

        let miss = await cache.cachedCGImage(for: url)
        XCTAssertNil(miss)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

        let webP = try XCTUnwrap(Data(base64Encoded: CoverProtocol.webPBase64))
        try webP.write(to: fileURL)
        let image = await cache.cachedCGImage(for: url)
        XCTAssertEqual(image?.width, 2)
        XCTAssertEqual(image?.height, 2)
        XCTAssertEqual(requests.count, 0)
    }

    func testLoadDoesNotPersistInvalidResponseAndRepairsCorruptCachedFile() async throws {
        let invalidURL = CoverIndex.defaultBaseUrl + "invalid.webp"
        let validURL = CoverIndex.defaultBaseUrl + "valid.webp"
        let (cache, _, requests) = try makeCache(urls: [invalidURL, validURL])
        let invalidFile = await cache.diskFileURL(for: invalidURL)
        let invalid = await cache.loadCGImage(for: invalidURL)
        XCTAssertNil(invalid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: invalidFile.path))

        let validFile = await cache.diskFileURL(for: validURL)
        try Data("corrupt".utf8).write(to: validFile)
        let result = await cache.loadCGImage(for: validURL)
        XCTAssertEqual(result?.width, 2)
        XCTAssertEqual(try Data(contentsOf: validFile), Data(base64Encoded: CoverProtocol.webPBase64))
        XCTAssertEqual(requests.count, 2)
    }

    func testLoadRejectsNonProductionCoverURLsBeforeStartingAnyRequest() async throws {
        let urls = [
            "https://example.com/disallowed.webp",
            "http://covers.truecyt.top/low/disallowed.webp",
            "https://covers.truecyt.top/catalog/manifest.json",
            "https://covers.truecyt.top/catalog/valid.webp",
            CoverIndex.defaultBaseUrl + "nested/valid.webp",
            CoverIndex.defaultBaseUrl + "%2E%2E%2Fvalid.webp",
            CoverIndex.defaultBaseUrl + "nested%5Cvalid.webp",
            CoverIndex.defaultBaseUrl + "valid.webp?format=webp",
            CoverIndex.defaultBaseUrl + "valid.webp#fragment",
            CoverIndex.defaultBaseUrl + "valid.json",
        ]
        let (cache, directory, requests) = try makeCache(urls: urls)
        for url in urls {
            let image = await cache.loadCGImage(for: url)
            XCTAssertNil(image, url)
        }
        XCTAssertEqual(requests.count, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testLoadAcceptsEncodedCoverIndexFilenames() async throws {
        let index = try CoverIndex.read(lines: [
            "1\t3rd Avenue.webp",
            "2\t#1f1e33.webp",
            "3\t+1(UNKNOWN)-NUMBER.webp",
            "4\tDesignant..webp",
        ])
        let urls = index.allUrls()
        let (cache, _, requests) = try makeCache(urls: urls)
        for url in urls {
            let image = await cache.loadCGImage(for: url)
            XCTAssertEqual(image?.width, 2, url)
        }
        XCTAssertEqual(requests.count, 4)
    }

    func testLoadDoesNotCacheAResponseFromOutsideCoverPath() async throws {
        let url = CoverIndex.defaultBaseUrl + "response.webp"
        let alteredResponseURL = try XCTUnwrap(URL(string: "https://covers.truecyt.top/catalog/response.webp"))
        let (cache, _, requests) = try makeCache(urls: [url], responseURL: alteredResponseURL)

        let image = await cache.loadCGImage(for: url)
        let fileURL = await cache.diskFileURL(for: url)
        XCTAssertEqual(requests.count, 1)
        XCTAssertNil(image)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    private func makeCache(
        urls: [String], responseURL: URL? = nil
    ) throws -> (CoverImageCache, URL, CoverRequests) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let requests = CoverRequests(responseURL: responseURL)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CoverProtocol.self]
        let session = URLSession(configuration: configuration)
        CoverProtocol.fixtures.register(urls, requests: requests)
        addTeardownBlock {
            session.invalidateAndCancel()
            CoverProtocol.fixtures.remove(urls)
            try FileManager.default.removeItem(at: directory)
        }
        return (CoverImageCache(cacheDirectory: directory, session: session), directory, requests)
    }
}

private final class CoverRequests: @unchecked Sendable {
    let responseURL: URL?
    private let lock = NSLock()
    private var started = 0

    init(responseURL: URL?) {
        self.responseURL = responseURL
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    func recordRequest() {
        lock.lock()
        defer { lock.unlock() }
        started += 1
    }
}

private final class CoverProtocol: URLProtocol {
    static let webPBase64 = "UklGRhwAAABXRUJQVlA4TA8AAAAvAUAAAAcQ0f/+ByKi/wEA"
    static let fixtures = Fixtures()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let requests = Self.fixtures[url.absoluteString],
              let response = HTTPURLResponse(
                url: requests.responseURL ?? url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
              ),
              let webP = Data(base64Encoded: Self.webPBase64) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        requests.recordRequest()
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: url.lastPathComponent == "invalid.webp" ? Data("invalid".utf8) : webP)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    final class Fixtures: @unchecked Sendable {
        private let lock = NSLock()
        private var byURL: [String: CoverRequests] = [:]

        subscript(url: String) -> CoverRequests? {
            lock.lock()
            defer { lock.unlock() }
            return byURL[url]
        }

        func register(_ urls: [String], requests: CoverRequests) {
            lock.lock()
            defer { lock.unlock() }
            for url in urls { byURL[url] = requests }
        }

        func remove(_ urls: [String]) {
            lock.lock()
            defer { lock.unlock() }
            for url in urls { byURL.removeValue(forKey: url) }
        }
    }
}
