import Foundation

public struct CatalogSnapshot: Sendable {
    public static let empty = CatalogSnapshot(songs: [], covers: .empty, version: "", synced: false, publishedAt: nil)

    public let songs: [Song]
    public let covers: CoverIndex
    public let version: String
    public let synced: Bool
    public let publishedAt: String?

    public init(songs: [Song], covers: CoverIndex, version: String, synced: Bool, publishedAt: String?) {
        self.songs = songs
        self.covers = covers
        self.version = version
        self.synced = synced
        self.publishedAt = publishedAt
    }
}

public struct CatalogRepository {
    private static let baselineLock = NSLock()

    private let bundle: Bundle
    private let baselineDatabaseURL: URL
    private let packages: CatalogPackageStore

    public init(bundle: Bundle = .main, baselineDatabaseURL: URL = FilePaths.catalogBaselineDB,
                syncRoot: URL = FilePaths.catalogSyncRoot) {
        self.bundle = bundle
        self.baselineDatabaseURL = baselineDatabaseURL
        packages = CatalogPackageStore(root: syncRoot)
    }

    public func loadSnapshot() throws -> CatalogSnapshot {
        if let active = packages.readActive() { return active.contents.snapshot }
        let database = try resource("catalog-v2", fileExtension: "db")
        let webCatalog = try resource("web-catalog", fileExtension: "json")
        let version = try JSONDecoder().decode(Version.self, from: Data(contentsOf: webCatalog)).version
        let coverIndex = try resource("cover-index", fileExtension: "tsv")
        let lines = try String(contentsOf: coverIndex, encoding: .utf8).components(separatedBy: .newlines)
        let covers = try CoverIndex.read(lines: lines)

        let songs = try loadBaseline(from: database)
        return CatalogSnapshot(songs: songs, covers: covers, version: version, synced: false, publishedAt: nil)
    }

    public func activeWebCatalogData() throws -> Data {
        if let active = packages.readActive() { return active.contents.webCatalog }
        return try Data(contentsOf: resource("web-catalog", fileExtension: "json"))
    }

    public func activeJacketsFpData() throws -> Data {
        if let active = packages.readActive() { return active.contents.jacketsFp }
        return try Data(contentsOf: resource("jackets-fp", fileExtension: "json", directory: "OCR"))
    }

    private func loadBaseline(from bundledURL: URL) throws -> [Song] {
        Self.baselineLock.lock()
        defer { Self.baselineLock.unlock() }

        let bundledDB = try Data(contentsOf: bundledURL)
        if (try? Data(contentsOf: baselineDatabaseURL)) != bundledDB {
            try FileManager.default.createDirectory(
                at: baselineDatabaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try bundledDB.write(to: baselineDatabaseURL, options: .atomic)
        }
        try FilePaths.excludeFromBackup(baselineDatabaseURL)
        return try CatalogDatabase.readSongs(from: baselineDatabaseURL)
    }

    private func resource(_ name: String, fileExtension suffix: String, directory: String = "Catalog") throws -> URL {
        guard let url = bundle.url(forResource: name, withExtension: suffix, subdirectory: directory) else {
            throw MissingResource(filename: "\(name).\(suffix)")
        }
        return url
    }

    private struct Version: Decodable {
        let version: String
    }

    private struct MissingResource: LocalizedError {
        let filename: String

        var errorDescription: String? { "Missing bundled catalog resource \(filename)." }
    }
}
