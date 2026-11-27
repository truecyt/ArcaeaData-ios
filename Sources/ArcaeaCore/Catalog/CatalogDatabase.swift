import Foundation

public enum CatalogDatabase {
    static func verifiedSongs(from url: URL, variants: [Int: Int]) throws -> [Song] {
        let db = try SQLiteDatabase(path: url.path, readOnly: true)
        guard try db.quickCheck() else { throw InvalidRow(table: "database integrity") }
        let count = try db.query("SELECT COUNT(*) AS total FROM charts") { $0.int("total") }.first ?? nil
        let songs = try readSongs(from: url, variants: variants)
        let charts = songs.flatMap(\.charts)
        // Counting the underlying table also detects charts lost in the songs JOIN.
        guard !charts.isEmpty, charts.count == count,
              Set(charts.map(\.id)).count == charts.count,
              charts.allSatisfy({ $0.constant.isFinite && $0.constant > 0 && $0.notes > 0 }) else {
            throw InvalidRow(table: "charts")
        }
        return songs
    }

    public static func readSongs(from dbURL: URL, variants: [Int: Int] = SongVariants.defaultMap) throws -> [Song] {
        let db = try SQLiteDatabase(path: dbURL.path, readOnly: true)
        let rows = try db.query("""
            SELECT s.id AS song_id, s.title, s.artist, s.pack, c.id AS chart_id,
                   c.difficulty, c.level, c.constant, c.notes, c.version
            FROM songs AS s
            JOIN charts AS c ON c.song_id = s.id
            ORDER BY s.title COLLATE NOCASE, s.id, c.source_order
            """) { row -> (song: Song, chart: Chart) in
                guard let songID = row.int("song_id"),
                      let title = row.string("title"),
                      let artist = row.string("artist"),
                      let pack = row.string("pack"),
                      let chartID = row.int("chart_id"),
                      let code = row.string("difficulty"), let difficulty = Difficulty(rawValue: code),
                      let level = row.string("level"),
                      let constant = row.double("constant"),
                      let notes = row.int("notes"),
                      let version = row.string("version") else {
                    throw InvalidRow(table: "songs or charts")
                }

                return (
                    Song(id: songID, title: title, artist: artist, pack: pack, charts: []),
                    Chart(id: chartID, songId: songID, difficulty: difficulty, level: level,
                          constant: constant, notes: notes, version: version, variant: nil)
                )
            }

        var orderedSongs: [Song] = []
        var chartsBySong: [Int: [Chart]] = [:]
        for (song, chart) in rows {
            if chartsBySong[song.id] == nil {
                orderedSongs.append(song)
            }
            chartsBySong[song.id, default: []].append(chart)
        }
        let songs = orderedSongs.map { song in
            Song(id: song.id, title: song.title, artist: song.artist, pack: song.pack,
                 charts: chartsBySong[song.id] ?? [])
        }
        return SongVariants.group(songs, variantToBase: variants)
    }

    public static func readInfo(from dbURL: URL) throws -> [String: String] {
        let db = try SQLiteDatabase(path: dbURL.path, readOnly: true)
        let pairs = try db.query("SELECT key, value FROM catalog_info") { row -> (String, String) in
            guard let key = row.string("key"), let value = row.string("value") else {
                throw InvalidRow(table: "catalog_info")
            }
            return (key, value)
        }
        return Dictionary(pairs, uniquingKeysWith: { _, latest in latest })
    }

    private struct InvalidRow: LocalizedError {
        let table: String

        var errorDescription: String? { "Invalid row in the catalog table \(table)." }
    }
}
