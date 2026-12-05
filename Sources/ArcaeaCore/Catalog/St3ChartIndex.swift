import Foundation

struct St3ChartIndex {
    private struct GameKey: Hashable {
        let songID: String
        let ratingClass: Int
    }

    private struct LocalKey: Hashable {
        let title: String
        let pack: String
        let difficulty: String

        init(title: String, pack: String, difficulty: String) {
            self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            self.pack = pack.trimmingCharacters(in: .whitespacesAndNewlines)
            self.difficulty = difficulty
        }
    }

    private struct WebCatalog: Decodable {
        struct WebChart: Decodable {
            let id: String
            let ratingClass: Int?
            let title: String?
            let difficulty: String
            let sequence: Int?
        }

        struct WebSong: Decodable {
            let songId: String?
            let title: String
            let pack: String
            let charts: [WebChart]
        }

        let songs: [WebSong]
    }

    private let charts: [GameKey: Chart]

    init(catalog: CatalogSnapshot) throws {
        guard let data = catalog.webCatalogData,
              let url = Bundle.main.url(forResource: "st3-chart-ids", withExtension: "json", subdirectory: "Catalog")
        else { throw St3Error.missingCatalog }
        let web = try JSONDecoder().decode(WebCatalog.self, from: data)
        let baseline = try JSONDecoder().decode([String: [String?]].self, from: Data(contentsOf: url))
        var gameKeys: [String: GameKey] = [:]
        for (songID, ids) in baseline {
            for (ratingClass, chartID) in ids.enumerated() {
                if let chartID { gameKeys[chartID] = GameKey(songID: songID, ratingClass: ratingClass) }
            }
        }
        var local: [LocalKey: [Chart]] = [:]
        for song in catalog.songs {
            for chart in song.charts {
                let key = LocalKey(title: chart.variant?.title ?? song.title, pack: chart.variant?.pack ?? song.pack,
                                   difficulty: chart.difficulty.label)
                local[key, default: []].append(chart)
            }
        }
        var matches: [GameKey: [Chart]] = [:]
        for song in web.songs {
            for chart in song.charts {
                let gameKey: GameKey
                if let songID = song.songId, let ratingClass = chart.ratingClass {
                    gameKey = GameKey(songID: songID, ratingClass: ratingClass)
                } else if let key = gameKeys[chart.id] {
                    gameKey = key
                } else { continue }
                let key = LocalKey(title: chart.title ?? song.title, pack: song.pack, difficulty: chart.difficulty)
                guard let candidates = local[key] else { continue }
                let resolved = candidates.count == 1 ? candidates : candidates.filter { $0.id == chart.sequence }
                if resolved.count == 1 { matches[gameKey, default: []].append(resolved[0]) }
            }
        }
        charts = matches.compactMapValues { $0.count == 1 ? $0[0] : nil }
    }

    func chart(songID: String, ratingClass: Int) -> Chart? {
        charts[GameKey(songID: songID, ratingClass: ratingClass)]
    }
}
