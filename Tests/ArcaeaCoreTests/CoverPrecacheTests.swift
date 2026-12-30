import ArcaeaCore
import Foundation
import XCTest

final class CoverPrecacheTests: XCTestCase {
    private let base = CoverIndex.defaultBaseUrl
    private let image = Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TA8AAAAvAUAAAAcQ0f/+ByKi/wEA")!

    func testPrecacheSkipsCachedFilesAndCapsWorkersAtFour() async throws {
        let (cache, server) = try fixture()
        let urls = (0..<8).map { base + "\($0).webp" }
        for url in urls.prefix(2) {
            try image.write(to: await cache.diskFileURL(for: url))
        }
        let progress = ProgressLog()
        let job = Task {
            await cache.precache(urls: urls + [urls[0]], maxConcurrency: 12) { progress.append($0) }
        }
        await waitFor { server.started.count >= 4 }
        server.releaseAll()
        let result = await job.value
        XCTAssertEqual(result.done, 8)
        XCTAssertEqual(result.downloaded, 6)
        XCTAssertEqual(result.total, 8)
        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(server.peak, 4)
        XCTAssertEqual(Set(server.started), Set(urls.dropFirst(2)))
        XCTAssertEqual(progress.values.map(\.done), Array(0...8))
        XCTAssertEqual(progress.values.map(\.downloaded), progress.values.map(\.downloaded).sorted())

        for bulkOnly in [urls[0], urls[2]] {
            let file = await cache.diskFileURL(for: bulkOnly)
            try FileManager.default.removeItem(at: file)
            let afterRemoval = await cache.cachedCGImage(for: bulkOnly)
            XCTAssertNil(afterRemoval, "Bulk-only artwork should leave no memory entry after eviction")
        }
        let evicted = urls[3]
        let memoryImage = await cache.loadCGImage(for: evicted)
        XCTAssertNotNil(memoryImage)
        let file = await cache.diskFileURL(for: evicted)
        try FileManager.default.removeItem(at: file)
        let viewedImage = await cache.cachedCGImage(for: evicted)
        XCTAssertEqual(viewedImage?.width, 2)
        let repair = await cache.precache(urls: [evicted]) { _ in }
        XCTAssertEqual(repair.downloaded, 1)
        XCTAssertEqual(try Data(contentsOf: file), image)
    }

    func testCancelStopsSoleRequestsAndPreservesListWaiter() async throws {
        let (cache, server) = try fixture()
        let urls = (0..<12).map { base + "\($0).webp" }
        let thumbnail = Task { await cache.loadCGImage(for: urls[0]) }
        await waitFor { server.started.count == 1 }
        let progress = ProgressLog()
        let job = Task { await cache.precache(urls: urls) { progress.append($0) } }
        await waitFor { server.started.count == 4 }
        job.cancel()
        let result = await job.value
        await waitFor { server.stopped.count >= 3 }
        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(result.done, 0)
        XCTAssertEqual(result.downloaded, 0)
        XCTAssertEqual(server.started.count, 4)
        XCTAssertFalse(server.stopped.contains(urls[0]))
        server.releaseAll()
        let thumb = await thumbnail.value
        XCTAssertEqual(thumb?.width, 2)
        XCTAssertEqual(server.started.filter { $0 == urls[0] }.count, 1)
        try FileManager.default.removeItem(at: await cache.diskFileURL(for: urls[0]))
        let retainedThumbnail = await cache.cachedCGImage(for: urls[0])
        XCTAssertEqual(retainedThumbnail?.width, 2)
    }

    func testClearRemovesMemoryAndTopLevelCoversOnly() async throws {
        let (cache, server) = try fixture()
        let url = base + "cached.webp"
        let file = await cache.diskFileURL(for: url)
        let directory = file.deletingLastPathComponent()
        let unrelated = directory.appendingPathComponent("active.tmp")
        let folder = directory.appendingPathComponent("folder.webp", isDirectory: true)
        let nested = folder.appendingPathComponent("nested.webp")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try image.write(to: nested)
        try image.write(to: unrelated)
        server.releaseAll()
        let result = await cache.precache(urls: [url]) { _ in }
        XCTAssertEqual(result.downloaded, 1)
        let before = await cache.cacheStats()
        XCTAssertEqual(before, CoverCacheStats(fileCount: 1, totalBytes: Int64(image.count)))
        let thumbnail = await cache.cachedCGImage(for: url)
        XCTAssertNotNil(thumbnail)

        try await cache.clearDiskCache()
        let after = await cache.cacheStats()
        let cleared = await cache.cachedCGImage(for: url)
        XCTAssertEqual(after, CoverCacheStats(fileCount: 0, totalBytes: 0))
        XCTAssertNil(cleared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), image)
        XCTAssertEqual(try Data(contentsOf: nested), image)
    }

    func testClearCancelsPendingDownloadsAndAllowsFreshRequests() async throws {
        let (cache, server) = try fixture()
        let urls = (0..<6).map { base + "\($0).webp" }
        let thumbnail = Task { await cache.loadCGImage(for: urls[0]) }
        await waitFor { server.started.count == 1 }
        let job = Task { await cache.precache(urls: urls) { _ in } }
        await waitFor { server.started.count == 4 }
        try await cache.clearDiskCache()
        await waitFor { server.stopped.count == 4 }
        server.releaseAll()
        let result = await job.value
        let cancelledThumbnail = await thumbnail.value
        XCTAssertNil(cancelledThumbnail)
        XCTAssertTrue(result.cancelled)
        XCTAssertTrue(result.failedURLs.isEmpty)
        XCTAssertEqual(server.started.count, 4)
        let stats = await cache.cacheStats()
        XCTAssertEqual(stats, CoverCacheStats(fileCount: 0, totalBytes: 0))
        let fresh = await cache.loadCGImage(for: urls[0])
        XCTAssertEqual(fresh?.width, 2)
        XCTAssertEqual(server.started.count, 5)
    }

    func testActiveDirectoryRestrictsRequestsAndResponses() async throws {
        let active = "https://covers.truecyt.top/current/"
        let (cache, server) = try fixture(baseUrl: active)
        server.releaseAll()
        let disallowed = await cache.loadCGImage(for: base + "old.webp")
        XCTAssertNil(disallowed)
        let nested = await cache.loadCGImage(for: active + "nested%2Ffile.webp")
        XCTAssertNil(nested)
        XCTAssertTrue(server.started.isEmpty)
        let valid = await cache.loadCGImage(for: active + "valid.webp")
        XCTAssertEqual(valid?.width, 2)
        server.responseOverride = URL(string: base + "old.webp")
        let forged = await cache.loadCGImage(for: active + "bad.webp")
        XCTAssertNil(forged)
        XCTAssertEqual(server.started.count, 2)
    }

    private func fixture(baseUrl: String = CoverIndex.defaultBaseUrl) throws -> (CoverImageCache, CoverServer) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let server = CoverServer(image: image)
        ControlledCoverProtocol.register(server)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ControlledCoverProtocol.self]
        let session = URLSession(configuration: config)
        addTeardownBlock {
            server.releaseAll()
            session.invalidateAndCancel()
            ControlledCoverProtocol.register(nil)
            try FileManager.default.removeItem(at: directory)
        }
        return (CoverImageCache(cacheDirectory: directory, session: session, coversBaseUrl: baseUrl), server)
    }

    private func waitFor(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(5)
        while !predicate() && Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(predicate(), file: file, line: line)
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let queue = DispatchQueue(label: "cover.precache.progress")
    private var recorded: [PrecacheProgress] = []
    func append(_ value: PrecacheProgress) { queue.sync { recorded.append(value) } }
    var values: [PrecacheProgress] { queue.sync { recorded } }
}

final class CoverServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "cover.precache.fixture")
    private let image: Data
    private var pending: [ObjectIdentifier: ControlledCoverProtocol] = [:]
    private var requests: [String] = []
    private var cancellations: [String] = []
    private var maximum = 0
    private var released = false
    private var responseURL: URL?

    init(image: Data) { self.image = image }
    var started: [String] { queue.sync { requests } }
    var stopped: [String] { queue.sync { cancellations } }
    var peak: Int { queue.sync { maximum } }
    var responseOverride: URL? {
        get { queue.sync { responseURL } }
        set { queue.sync { responseURL = newValue } }
    }

    func start(_ instance: ControlledCoverProtocol) {
        queue.async {
            self.requests.append(instance.request.url!.absoluteString)
            self.pending[ObjectIdentifier(instance)] = instance
            self.maximum = max(self.maximum, self.pending.count)
            if self.released { self.reply(instance) }
        }
    }

    func stop(_ instance: ControlledCoverProtocol) {
        queue.async {
            if self.pending.removeValue(forKey: ObjectIdentifier(instance)) != nil {
                self.cancellations.append(instance.request.url!.absoluteString)
            }
        }
    }

    func releaseAll() {
        queue.sync {
            released = true
            for instance in Array(pending.values) { reply(instance) }
        }
    }

    private func reply(_ instance: ControlledCoverProtocol) {
        pending.removeValue(forKey: ObjectIdentifier(instance))
        let response = HTTPURLResponse(url: responseURL ?? instance.request.url!, statusCode: 200,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        instance.client?.urlProtocol(instance, didReceive: response, cacheStoragePolicy: .notAllowed)
        instance.client?.urlProtocol(instance, didLoad: image)
        instance.client?.urlProtocolDidFinishLoading(instance)
    }
}

final class ControlledCoverProtocol: URLProtocol {
    private static let queue = DispatchQueue(label: "cover.precache.registry")
    private static var fixture: CoverServer?
    private var server: CoverServer?

    static func register(_ server: CoverServer?) { queue.sync { fixture = server } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        server = Self.queue.sync { Self.fixture }
        guard let server else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        server.start(self)
    }
    override func stopLoading() { server?.stop(self) }
}
