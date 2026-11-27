import ArcaeaCore
import Foundation
import XCTest

final class CatalogTests: XCTestCase {
    func testBundledCatalogCountsAndLastVariantsMerge() throws {
        let songs = try bundledSongs()
        XCTAssertEqual(songs.count, 559)
        XCTAssertEqual(songs.flatMap(\.charts).count, 1_862)
        XCTAssertEqual(Set(songs.map(\.pack)).count, 64)

        let last = try XCTUnwrap(songs.first { $0.title == "Last" })
        XCTAssertEqual(last.charts.map(\.id), [1304, 1305, 317, 316, 314])
        let moment = try XCTUnwrap(last.charts.first { $0.id == 316 })
        XCTAssertEqual(moment.variant?.title, "Last | Moment")
        XCTAssertEqual(moment.songId, 324)
        XCTAssertEqual(last.charts.first { $0.id == 314 }?.variant?.title, "Last | Eternity")
        XCTAssertFalse(songs.contains { ["Last | Moment", "Last | Eternity", "Axium Divergence"].contains($0.title) })

        let axium = try XCTUnwrap(songs.first { $0.title == "Axium Crisis" })
        XCTAssertEqual(axium.charts.first { $0.id == 519 }?.variant?.title, "Axium Divergence")
        XCTAssertNotNil(try CatalogDatabase.readInfo(from: resource("catalog-v2", "db"))["source_sha256"])
    }

    func testSearchByAliasAndExactChartIdReturnsMatchedChartId() throws {
        let songs = try bundledSongs()
        let alias = CatalogFilter.filter(songs: songs, query: .init(text: "  laST  | MOMENT "))
        XCTAssertEqual(alias.map(\.song.title), ["Last"])
        XCTAssertEqual(alias.first?.matchedChartId, 316)

        var query = CatalogFilter.Query(text: "519", difficulty: .byd, pack: " vicious LABYRINTH ", version: "V6.13.0")
        let id = CatalogFilter.filter(songs: songs, query: query)
        XCTAssertEqual(id.map(\.song.title), ["Axium Crisis"])
        XCTAssertEqual(id.first?.matchedChartId, 519)

        query.version = "v1.5.0"
        XCTAssertTrue(CatalogFilter.filter(songs: songs, query: query).isEmpty)
        query.text = "Axium Divergence"
        XCTAssertTrue(CatalogFilter.filter(songs: songs, query: query).isEmpty)
        query.text = "Axium Crisis"
        XCTAssertTrue(CatalogFilter.filter(songs: songs, query: query).isEmpty)

        query = .init(text: "Last | Moment", difficulty: .ftr)
        XCTAssertTrue(CatalogFilter.filter(songs: songs, query: query).isEmpty)
        query = .init()
        XCTAssertEqual(CatalogFilter.filter(songs: songs, query: query).map(\.song), songs)
    }

    func testVariantAndBasePacksFilterAgainstMatchingChart() throws {
        let base = Chart(id: 11, songId: 1, difficulty: .ftr, level: "9", constant: 9.0,
                         notes: 200, version: "v1", variant: nil)
        let alternate = Chart(id: 22, songId: 2, difficulty: .byd, level: "10", constant: 10.0,
                              notes: 300, version: "v2", variant: nil)
        let songs = SongVariants.group([
            Song(id: 1, title: "Base", artist: "First Artist", pack: "First Pack", charts: [base]),
            Song(id: 2, title: "Alternate", artist: "Second Artist", pack: "Second Pack", charts: [alternate])
        ], variantToBase: [22: 11])

        for pack in ["First Pack", "Second Pack"] {
            let query = CatalogFilter.Query(text: "Alternate", difficulty: .byd, pack: pack, version: "v2")
            XCTAssertEqual(CatalogFilter.filter(songs: songs, query: query).first?.matchedChartId, 22)
        }
        let query = CatalogFilter.Query(difficulty: .ftr, pack: "Second Pack")
        XCTAssertTrue(CatalogFilter.filter(songs: songs, query: query).isEmpty)
    }

    func testCoverIndexValidationAndSpaceEncoding() throws {
        let index = try CoverIndex.read(lines: [
            "2\tInfinity Heaven.webp",
            "3\t+#[雪]~*.webp",
            "4\tInfinity Heaven.webp"
        ], baseUrl: "https://covers.truecyt.top/low")
        let infinity = "https://covers.truecyt.top/low/Infinity%20Heaven.webp"
        let special = "https://covers.truecyt.top/low/%2B%23%5B%E9%9B%AA%5D%7E*.webp"
        XCTAssertEqual(index.url(for: 2), infinity)
        XCTAssertEqual(index.url(for: 3), special)
        XCTAssertEqual(index.allUrls(), [infinity, special])
        XCTAssertNil(index.url(for: 1))

        for line in ["1\t../evil.webp", "1\tfoo/bar.webp", "1\tfoo\\bar.webp", "1\tcover.png",
                     "1\tfile\t.webp", "bad\tcover.webp"] {
            XCTAssertThrowsError(try CoverIndex.read(lines: [line]), line)
        }
        XCTAssertThrowsError(try CoverIndex.read(lines: ["1\tfirst.webp", "1\tsecond.webp"]))
        XCTAssertTrue(CoverIndex.empty.allUrls().isEmpty)

        let content = try String(contentsOf: resource("cover-index", "tsv"), encoding: .utf8)
        let bundled = try CoverIndex.read(lines: content.components(separatedBy: .newlines))
        let ids = try bundledSongs().flatMap(\.charts).map(\.id)
        XCTAssertEqual(ids.compactMap { bundled.url(for: $0) }.count, 1_862)
    }

    func testRepositoryRefreshesChangedBaselineAndExcludesItFromBackup() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        let baseline = directory.appendingPathComponent("catalog").appendingPathComponent("catalog-v2.db")
        let repository = CatalogRepository(baselineDatabaseURL: baseline, syncRoot: directory.appendingPathComponent("sync"))
        let initial = try repository.loadSnapshot()
        XCTAssertEqual(initial.songs.count, 559)
        XCTAssertEqual(initial.version, "7.3.0-workbook-3")
        XCTAssertFalse(initial.synced)
        XCTAssertNil(initial.publishedAt)

        let bundledDB = try Data(contentsOf: resource("catalog-v2", "db"))
        XCTAssertEqual(try Data(contentsOf: baseline), bundledDB)
        var outdatedDB = bundledDB
        outdatedDB[outdatedDB.startIndex] ^= 0xFF
        try outdatedDB.write(to: baseline, options: .atomic)

        let restored = try repository.loadSnapshot()
        XCTAssertEqual(restored.songs, initial.songs)
        XCTAssertEqual(try Data(contentsOf: baseline), bundledDB)
        XCTAssertEqual(try baseline.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertNotNil(restored.covers.url(for: 316))
        XCTAssertTrue(CatalogSnapshot.empty.songs.isEmpty)
    }

    private func bundledSongs() throws -> [Song] {
        try CatalogDatabase.readSongs(from: resource("catalog-v2", "db"), variants: SongVariants.defaultMap)
    }

    private func resource(_ name: String, _ type: String) throws -> URL {
        try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: type, subdirectory: "Catalog"))
    }
}
