import ArcaeaCore
@testable import ArcaeaData
import CryptoKit
import Foundation
import XCTest

final class CatalogSyncTests: XCTestCase {
    private var root: URL!
    private var sync: CatalogSync!
    private var repository: CatalogRepository!
    private var package: Package!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogProtocol.self]
        sync = CatalogSync(syncRoot: root, sessionConfiguration: configuration)
        repository = CatalogRepository(baselineDatabaseURL: root.appendingPathComponent("baseline.db"), syncRoot: root)
        package = try Package(in: root)
        CatalogProtocol.server.reset()
    }

    override func tearDownWithError() throws {
        CatalogProtocol.server.reset()
        try FileManager.default.removeItem(at: root)
    }

    func testValidSyncActivatesAndReusesUnchangedBlobsOnSecondUpdate() async throws {
        let firstCover = package.blob("coverIndex", in: root)
        try await activate()
        let snapshot = try repository.loadSnapshot()
        XCTAssertTrue(snapshot.synced)
        XCTAssertEqual(snapshot.version, "v1")
        XCTAssertEqual(snapshot.covers.baseUrl, "https://covers.truecyt.top/test-covers/")
        XCTAssertEqual(snapshot.covers.url(for: 42), snapshot.covers.baseUrl + "first.webp")
        XCTAssertEqual(snapshot.songs.first?.charts.first?.id, 42)
        XCTAssertEqual(try repository.activeWebCatalogData(), package.files["webCatalog"])
        XCTAssertEqual(try repository.activeJacketsFpData(), package.files["jacketsFp"])
        XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        package.version = "v2"
        package.files["coverIndex"] = Data("42\tsecond.webp".utf8)
        let secondCover = package.blob("coverIndex", in: root)
        try await activate()
        XCTAssertEqual(CatalogProtocol.server.paths, ["manifest.json", "coverIndex"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstCover.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondCover.path))

        package.version = "v3"
        package.files["coverIndex"] = Data("42\tthird.webp".utf8)
        try await activate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstCover.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondCover.path))
        XCTAssertTrue(try repository.loadSnapshot().covers.url(for: 42)?.hasSuffix("/third.webp") == true)
    }

    @MainActor
    func testStoreDefersActivationUntilOCRFinishesAndKeepsSilentFailureQuiet() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let store = AppStore(catalogRepository: repository, scoresDatabaseURL: root.appendingPathComponent("scores.db"),
                             coverCache: CoverImageCache(cacheDirectory: root.appendingPathComponent("covers"), session: session),
                             catalogSync: sync)
        await store.load()
        await store.catalogCheckTask?.value
        XCTAssertEqual(store.catalogState, .ready)
        XCTAssertFalse(store.snapshot.synced)
        XCTAssertNil(store.catalogUpdateMessage)
        XCTAssertNil(store.lastCatalogCheck)
        XCTAssertEqual(CatalogProtocol.server.paths, ["manifest.json"])
        await store.checkCatalogUpdate()
        XCTAssertTrue(store.catalogUpdateMessage?.contains("404") == true)
        XCTAssertNil(store.lastCatalogCheck)
        let oldVersion = store.snapshot.version
        let pinnedWebCatalog = try XCTUnwrap(store.snapshot.webCatalogData)
        let pinnedJackets = try XCTUnwrap(store.snapshot.jacketsFpData)
        XCTAssertNotEqual(pinnedWebCatalog, package.files["webCatalog"])
        XCTAssertNotEqual(pinnedJackets, package.files["jacketsFp"])
        store.isInOcrFlow = true
        try package.serve()
        await store.checkCatalogUpdate()
        XCTAssertEqual(try repository.loadSnapshot().version, "v1")
        XCTAssertEqual(store.snapshot.version, oldVersion)
        XCTAssertFalse(store.snapshot.synced)
        XCTAssertEqual(store.snapshot.webCatalogData, pinnedWebCatalog)
        XCTAssertEqual(store.snapshot.jacketsFpData, pinnedJackets)
        XCTAssertEqual(try repository.loadSnapshot().webCatalogData, package.files["webCatalog"])
        XCTAssertEqual(try repository.loadSnapshot().jacketsFpData, package.files["jacketsFp"])
        store.isInOcrFlow = false
        XCTAssertEqual(store.snapshot.version, "v1")
        XCTAssertTrue(store.snapshot.synced)
        XCTAssertEqual(store.snapshot.webCatalogData, package.files["webCatalog"])
        XCTAssertEqual(store.snapshot.jacketsFpData, package.files["jacketsFp"])
        XCTAssertEqual(store.snapshot.covers.baseUrl, "https://covers.truecyt.top/test-covers/")
        let status = await sync.status()
        let successfulCheck = try XCTUnwrap(status.lastCheckedAt)
        XCTAssertEqual(store.lastCatalogCheck, successfulCheck)

        CatalogProtocol.server.reset()
        await store.checkCatalogUpdate()
        XCTAssertTrue(store.catalogUpdateMessage?.contains("404") == true)
        XCTAssertEqual(store.lastCatalogCheck, successfulCheck)

        let relaunchedStore = AppStore(
            catalogRepository: repository,
            scoresDatabaseURL: root.appendingPathComponent("scores.db"),
            coverCache: CoverImageCache(cacheDirectory: root.appendingPathComponent("covers"), session: session),
            catalogSync: CatalogSync(syncRoot: root, sessionConfiguration: configuration)
        )
        await relaunchedStore.load()
        await relaunchedStore.catalogCheckTask?.value
        XCTAssertTrue(relaunchedStore.snapshot.synced)
        XCTAssertNil(relaunchedStore.catalogUpdateMessage)
        XCTAssertEqual(relaunchedStore.lastCatalogCheck, successfulCheck)
    }

    @MainActor
    func testStoreRetriesOnlyFailedCoversAndRefreshesCacheStats() async throws {
        package.files["coverIndex"] = Data("42\tcached.webp\n43\tnew.webp\n44\tmissing.webp\n45\tlater.webp".utf8)
        try await activate()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CatalogProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let directory = root.appendingPathComponent("covers")
        let store = AppStore(catalogRepository: repository, scoresDatabaseURL: root.appendingPathComponent("scores.db"),
                             coverCache: CoverImageCache(cacheDirectory: directory, session: session), catalogSync: sync)
        await store.load()
        await store.catalogCheckTask?.value
        let cache = store.coverCache
        let empty = CoverCacheStats(fileCount: 0, totalBytes: 0)
        let initial = await cache.cacheStats()
        XCTAssertEqual(initial, empty)
        try await cache.clearDiskCache()

        let image = try XCTUnwrap(Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TA8AAAAvAUAAAAcQ0f/+ByKi/wEA"))
        let cached = try XCTUnwrap(store.snapshot.covers.url(for: 42))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try image.write(to: await cache.diskFileURL(for: cached))
        CatalogProtocol.server.install { request in
            request.url?.lastPathComponent == "new.webp" ? Reply(200, data: image) : Reply(404)
        }
        store.startCoverPrecache()
        await waitForStore { !store.isPrecaching }
        let progress = try XCTUnwrap(store.precacheProgress)
        XCTAssertEqual(progress.done, 4)
        XCTAssertEqual(progress.downloaded, 1)
        XCTAssertEqual(progress.failed, 2)
        XCTAssertEqual(progress.failedURLs.sorted(), [cache.coversBaseUrl + "later.webp", cache.coversBaseUrl + "missing.webp"])
        XCTAssertEqual(CatalogProtocol.server.paths.sorted(), ["later.webp", "missing.webp", "new.webp"])
        XCTAssertEqual(store.coverCacheStats, CoverCacheStats(fileCount: 2, totalBytes: Int64(2 * image.count)))

        CatalogProtocol.server.install { _ in Reply(200, data: image) }
        store.retryFailedCoverPrecache()
        await waitForStore { !store.isPrecaching }
        let retry = try XCTUnwrap(store.precacheProgress)
        XCTAssertEqual(retry.total, 2)
        XCTAssertEqual(retry.downloaded, 2)
        XCTAssertTrue(retry.failedURLs.isEmpty)
        XCTAssertEqual(CatalogProtocol.server.paths.sorted(), ["later.webp", "missing.webp"])
        XCTAssertEqual(store.coverCacheStats, CoverCacheStats(fileCount: 4, totalBytes: Int64(4 * image.count)))

        await store.clearCoverCache()
        XCTAssertNil(store.coverCacheError)
        XCTAssertNil(store.precacheProgress)
        XCTAssertFalse(store.isClearingCoverCache)
        XCTAssertEqual(store.coverCacheStats, empty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @MainActor
    func testStoreDrainsOldBulkJobBeforeStartingNewCatalogCovers() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ControlledCoverProtocol.self]
        let session = URLSession(configuration: config)
        let image = try XCTUnwrap(Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TA8AAAAvAUAAAAcQ0f/+ByKi/wEA"))
        let server = CoverServer(image: image)
        ControlledCoverProtocol.register(server)
        defer {
            server.releaseAll()
            session.invalidateAndCancel()
            ControlledCoverProtocol.register(nil)
        }
        let cache = CoverImageCache(cacheDirectory: root.appendingPathComponent("covers"), session: session)
        let store = AppStore(catalogRepository: repository, scoresDatabaseURL: root.appendingPathComponent("scores.db"),
                             coverCache: cache, catalogSync: sync)
        await store.load()
        await store.catalogCheckTask?.value
        store.startCoverPrecache()
        await waitForStore { server.started.count == 4 }
        try package.serve()
        await store.checkCatalogUpdate()
        await waitForStore { !store.isPrecaching }
        XCTAssertTrue(store.snapshot.synced)
        XCTAssertEqual(server.started.count, 4)
        XCTAssertEqual(server.stopped.count, 4)
        XCTAssertNil(store.precacheProgress)

        store.startCoverPrecache()
        await waitForStore { server.started.count == 5 }
        XCTAssertEqual(server.started.last, "https://covers.truecyt.top/test-covers/first.webp")
        server.releaseAll()
        await waitForStore { !store.isPrecaching }
        XCTAssertEqual(store.precacheProgress?.downloaded, 1)
        XCTAssertLessThanOrEqual(server.peak, 4)
    }

    @MainActor
    private func waitForStore(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testRepairingCurrentGenerationPreservesPreviousGenerationBlobs() async throws {
        let firstCover = package.blob("coverIndex", in: root)
        let firstData = try XCTUnwrap(package.files["coverIndex"])
        try await activate()
        package.version = "v2"
        package.files["coverIndex"] = Data("42\tsecond.webp".utf8)
        try await activate()
        let secondCover = package.blob("coverIndex", in: root)
        var corrupt = try Data(contentsOf: secondCover)
        corrupt[0] ^= 1
        try corrupt.write(to: secondCover)

        try await activate()
        XCTAssertEqual(CatalogProtocol.server.paths, ["manifest.json", "coverIndex"])
        XCTAssertEqual(try Data(contentsOf: secondCover), package.files["coverIndex"])
        XCTAssertEqual(try Data(contentsOf: firstCover), firstData)
        XCTAssertEqual(try repository.loadSnapshot().version, "v2")

        package.version = "v3"
        package.files["coverIndex"] = Data("42\tthird.webp".utf8)
        try await activate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstCover.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondCover.path))
    }

    func testManifestAndBlobRequestsHaveDistinctTimeouts() async throws {
        try await activate()
        let requests = CatalogProtocol.server.requests
        XCTAssertEqual(requests.count, 5)
        XCTAssertEqual(requests.first?.timeoutInterval, 15)
        for blob in requests.dropFirst() {
            XCTAssertEqual(blob.timeoutInterval, 20, blob.url?.lastPathComponent ?? "blob")
        }
    }

    func test304ReturnsNotModifiedAndOmitsEtagWhenNoActiveManifest() async throws {
        try await activate()
        XCTAssertNil(CatalogProtocol.server.requests.first?.value(forHTTPHeaderField: "If-None-Match"))
        CatalogProtocol.server.install { _ in Reply(304) }
        let conditional = await sync.sync(manual: false)
        XCTAssertEqual(conditional, .notModified)
        XCTAssertEqual(CatalogProtocol.server.requests.first?.value(forHTTPHeaderField: "If-None-Match"), "\"v1\"")
        let status = await sync.status()
        XCTAssertNotNil(status.lastCheckedAt)
        XCTAssertEqual(status.etag, "\"v1\"")

        try package.serve()
        let manual = await sync.sync(manual: true)
        XCTAssertEqual(manual, .upToDate)
        XCTAssertNil(CatalogProtocol.server.requests.first?.value(forHTTPHeaderField: "If-None-Match"))

        // Preserve the file length while corrupting an ancillary asset.
        let blob = package.blob("jacketsFp", in: root)
        var corrupt = try Data(contentsOf: blob)
        corrupt[0] ^= 1
        try corrupt.write(to: blob)
        XCTAssertFalse(try repository.loadSnapshot().synced)
        XCTAssertNotEqual(try repository.activeWebCatalogData(), package.files["webCatalog"])
        XCTAssertNotEqual(try repository.activeJacketsFpData(), corrupt)
        let invalid = await sync.status()
        XCTAssertNil(invalid.activeManifest)
        XCTAssertNil(invalid.etag)
        try await activate()
        XCTAssertNil(CatalogProtocol.server.requests.first?.value(forHTTPHeaderField: "If-None-Match"))
        XCTAssertEqual(try Data(contentsOf: blob), package.files["jacketsFp"])

        try FileManager.default.removeItem(at: root.appendingPathComponent("active-manifest.json"))
        try await activate()
        XCTAssertNil(CatalogProtocol.server.requests.first?.value(forHTTPHeaderField: "If-None-Match"))
    }

    func testTamperedSha256RejectedAndPreservesPreviousCatalog() async throws {
        try await activate()
        package.version = "v2"
        var expected = try XCTUnwrap(package.files["catalogDb"])
        expected.append(0)
        package.files["catalogDb"] = expected
        var tampered = expected
        tampered[0] ^= 1
        try package.serve(replacing: ["catalogDb": Reply(200, data: tampered)])
        assertFailed(await sync.sync(manual: false))
        try assertPrevious()
    }

    func testCorruptCatalogDbFailingQuickCheckRejected() async throws {
        try await activate()
        package.files["catalogDb"] = Data("not a database".utf8)
        try package.serve()
        assertFailed(await sync.sync(manual: false))
        try assertPrevious()
    }

    func testOrphanChartExcludedFromSongJoinFailsPreflight() async throws {
        try await activate()
        let database = try SQLiteDatabase(path: root.appendingPathComponent("source.db").path, readOnly: false)
        try database.execute("INSERT INTO charts VALUES (43, 999, 'FTR', '9', -1, 0, 'v1', 2)")
        package.files["catalogDb"] = try Data(contentsOf: root.appendingPathComponent("source.db"))
        try package.serve()
        assertFailed(await sync.sync(manual: false))
        try assertPrevious()
    }

    func testInvalidIndexWebCatalogAndFingerprintRejectActivation() async throws {
        try await activate()
        for (key, text) in [("coverIndex", "42\t../x.webp"), ("webCatalog", #"{"songs":[{}]}"#),
                            ("webCatalog", #"{"version":"v2","songs":[]}"#), ("jacketsFp", "{")] {
            var invalid = package!
            invalid.files[key] = Data(text.utf8)
            try invalid.serve()
            assertFailed(await sync.sync(manual: true))
            try assertPrevious()
        }
    }

    func testHttpRedirectRejected() async throws {
        let redirect = Reply(302, headers: ["Location": "https://example.org/other"])
        for path in ["manifest.json", "catalogDb"] {
            try package.serve(replacing: [path: redirect])
            assertFailed(await sync.sync(manual: false))
            XCTAssertEqual(CatalogProtocol.server.paths.last, path)
            let status = await sync.status()
            XCTAssertNil(status.activeManifest)
        }
    }

    func testManualRetryDuringSilentCheckRunsItsOwnUnconditionalRequest() async throws {
        try await activate()
        let started = expectation(description: "Silent request started")
        let release = DispatchSemaphore(value: 0)
        let valid = try package.replies()
        CatalogProtocol.server.install { request in
            if request.value(forHTTPHeaderField: "If-None-Match") != nil {
                started.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return Reply(503)
            }
            return valid[request.url!.lastPathComponent] ?? Reply(404)
        }
        let silent = Task { await sync.sync(manual: false) }
        await fulfillment(of: [started], timeout: 5)
        let retry = Task { await sync.sync(manual: true) }
        release.signal()
        assertFailed(await silent.value)
        let result = await retry.value
        XCTAssertEqual(result, .upToDate)
        XCTAssertEqual(CatalogProtocol.server.paths, ["manifest.json", "manifest.json"])
    }

    func testManifestRejectsUntrustedCoversOriginAndPathTraversal() throws {
        for url in ["https://evil.example/low/", "http://127.0.0.1:4174/low/",
                    "https://covers.truecyt.top/low/?q=/", "https://covers.truecyt.top/low path/"] {
            XCTAssertThrowsError(try parse(package.json(overrides: ["coversBaseUrl": url])))
        }
        for field in [["path": "../catalog.db"], ["path": ".."], ["sha256": "AA"], ["bytes": 16 * 1024 * 1024 + 1]] as [[String: Any]] {
            var json = package.json()
            var files = try XCTUnwrap(json["files"] as? [String: [String: Any]])
            files["catalogDb"]?.merge(field) { _, new in new }
            json["files"] = files
            XCTAssertThrowsError(try parse(json))
        }
        for value in [["0": 2], ["1": 1], ["x": 2]] {
            XCTAssertThrowsError(try parse(package.json(overrides: ["variants": value])))
        }
        XCTAssertThrowsError(try parse(package.json(overrides: ["schemaVersion": 2])))
        XCTAssertThrowsError(try parse(package.json(overrides: ["catalogVersion": String(repeating: "v", count: 129)])))
        XCTAssertThrowsError(try parse(package.json(overrides: ["padding": String(repeating: " ", count: 256 * 1024)])))
        var minimal = package.json()
        minimal.removeValue(forKey: "coversBaseUrl")
        let defaults = try parse(minimal)
        XCTAssertEqual(defaults.coversBaseUrl, CatalogOrigin.defaultCoversBase)
        XCTAssertEqual(defaults.variants, SongVariants.defaultMap)
        XCTAssertEqual(defaults.publishedAt, "")
    }

    private func activate() async throws {
        try package.serve()
        let result = await sync.sync(manual: false)
        guard case let .updated(manifest) = result else { return XCTFail("Expected activation, got \(result)") }
        XCTAssertEqual(manifest.catalogVersion, package.version)
    }

    private func assertPrevious() throws {
        let snapshot = try repository.loadSnapshot()
        XCTAssertTrue(snapshot.synced)
        XCTAssertEqual(snapshot.version, "v1")
        XCTAssertEqual(snapshot.songs.first?.charts.first?.id, 42)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("staging").path).isEmpty)
    }

    private func assertFailed(_ result: CatalogSyncOutcome, file: StaticString = #filePath, line: UInt = #line) {
        guard case .failed = result else { return XCTFail("Expected failed, got \(result)", file: file, line: line) }
    }

    private func parse(_ object: [String: Any]) throws -> CatalogManifest {
        try CatalogManifestParser.parse(String(decoding: JSONSerialization.data(withJSONObject: object), as: UTF8.self))
    }
}

private struct Package {
    var version = "v1"
    var files: [String: Data]

    init(in directory: URL) throws {
        let url = directory.appendingPathComponent("source.db")
        let db = try SQLiteDatabase(path: url.path, readOnly: false)
        try db.execute("CREATE TABLE songs (id INTEGER PRIMARY KEY, title TEXT, artist TEXT, pack TEXT)")
        try db.execute("CREATE TABLE charts (id INTEGER PRIMARY KEY, song_id INT, difficulty TEXT, level TEXT, constant REAL, notes INT, version TEXT, source_order INT)")
        try db.execute("INSERT INTO songs VALUES (1, 'Test', 'Artist', 'Pack')")
        try db.execute("INSERT INTO charts VALUES (42, 1, 'FTR', '9', 9.1, 100, 'v1', 1)")
        files = ["catalogDb": try Data(contentsOf: url), "coverIndex": Data("42\tfirst.webp".utf8),
                 "webCatalog": Data(#"{"version":"v1","songs":[{}]}"#.utf8), "jacketsFp": Data("{}".utf8)]
    }

    private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    func blob(_ key: String, in root: URL) -> URL {
        root.appendingPathComponent("blobs").appendingPathComponent(digest(files[key]!))
    }

    func json(overrides: [String: Any] = [:]) -> [String: Any] {
        var entries: [String: [String: Any]] = [:]
        for (key, data) in files { entries[key] = ["path": key, "bytes": data.count, "sha256": digest(data)] }
        let object: [String: Any] = ["schemaVersion": 1, "catalogVersion": version,
                                     "coversBaseUrl": "https://covers.truecyt.top/test-covers/", "files": entries]
        return object.merging(overrides) { _, new in new }
    }

    func replies() throws -> [String: Reply] {
        var replies = files.mapValues { Reply(200, data: $0) }
        replies["manifest.json"] = Reply(200, data: try JSONSerialization.data(withJSONObject: json()), headers: ["ETag": "\"\(version)\""])
        return replies
    }

    func serve(replacing overrides: [String: Reply] = [:]) throws {
        let responses = try replies().merging(overrides) { _, new in new }
        CatalogProtocol.server.install { request in
            guard let url = request.url, url.absoluteString == CatalogOrigin.production + url.lastPathComponent else { return Reply(403) }
            return responses[url.lastPathComponent] ?? Reply(404)
        }
    }
}

private struct Reply {
    let code: Int
    let data: Data
    let headers: [String: String]

    init(_ code: Int, data: Data = Data(), headers: [String: String] = [:]) {
        self.code = code
        self.data = data
        self.headers = headers
    }
}

private final class CatalogProtocol: URLProtocol {
    static let server = Server()

    final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var received: [URLRequest] = []
        private var handler: (URLRequest) -> Reply = { _ in Reply(404) }

        var requests: [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return received
        }

        var paths: [String] { requests.compactMap { $0.url?.lastPathComponent } }

        func reset() { install { _ in Reply(404) } }

        func install(_ handler: @escaping (URLRequest) -> Reply) {
            lock.lock()
            defer { lock.unlock() }
            self.handler = handler
            received = []
        }

        func reply(to request: URLRequest) -> Reply {
            lock.lock()
            received.append(request)
            let handler = self.handler
            lock.unlock()
            return handler(request)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let reply = Self.server.reply(to: request)
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.code, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.data.isEmpty { client?.urlProtocol(self, didLoad: reply.data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
