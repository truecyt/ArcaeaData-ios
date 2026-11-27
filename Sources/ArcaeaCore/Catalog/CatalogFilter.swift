import Foundation

public struct CatalogSearchMatch: Equatable, Sendable {
    public let song: Song
    public let matchedChartId: Int?

    public init(song: Song, matchedChartId: Int?) {
        self.song = song
        self.matchedChartId = matchedChartId
    }
}

public enum CatalogFilter {
    public struct Query: Equatable, Sendable {
        public var text: String
        public var difficulty: Difficulty?
        public var pack: String?
        public var version: String?

        public init(text: String = "", difficulty: Difficulty? = nil, pack: String? = nil, version: String? = nil) {
            self.text = text
            self.difficulty = difficulty
            self.pack = pack
            self.version = version
        }
    }

    public static func filter(songs: [Song], query: Query) -> [CatalogSearchMatch] {
        let text = normalize(query.text)
        let pack = normalize(query.pack ?? "")
        let version = normalize(query.version ?? "")

        func matchesFilters(_ chart: Chart, basePack: String) -> Bool {
            guard query.difficulty == nil || chart.difficulty == query.difficulty,
                  version.isEmpty || normalize(chart.version) == version else { return false }
            return pack.isEmpty || basePack == pack || chart.variant.map { normalize($0.pack) } == pack
        }

        if let id = Int(text) {
            for song in songs {
                guard let chart = song.charts.first(where: { $0.id == id }) else { continue }
                guard matchesFilters(chart, basePack: normalize(song.pack)) else { return [] }
                return [CatalogSearchMatch(song: song, matchedChartId: id)]
            }
        }

        return songs.compactMap { song in
            let basePack = normalize(song.pack)
            let eligible = song.charts.filter { matchesFilters($0, basePack: basePack) }
            guard !eligible.isEmpty else { return nil }

            if text.isEmpty {
                return CatalogSearchMatch(song: song, matchedChartId: nil)
            }

            let exactAliases = song.charts.filter { $0.variant.map { normalize($0.title) } == text }
            if !exactAliases.isEmpty {
                guard let chart = exactAliases.first(where: { matchesFilters($0, basePack: basePack) }) else {
                    return nil
                }
                return CatalogSearchMatch(song: song, matchedChartId: chart.id)
            }

            if [normalize(song.title), normalize(song.artist), basePack].contains(where: { $0.contains(text) }) {
                return CatalogSearchMatch(song: song, matchedChartId: nil)
            }

            if let chart = eligible.first(where: { $0.variant.map { normalize($0.title).contains(text) } == true }) {
                return CatalogSearchMatch(song: song, matchedChartId: chart.id)
            }

            guard eligible.contains(where: { chart in
                guard let variant = chart.variant else { return false }
                return normalize(variant.artist).contains(text) || normalize(variant.pack).contains(text)
            }) else { return nil }
            return CatalogSearchMatch(song: song, matchedChartId: nil)
        }
    }

    private static func normalize(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}
