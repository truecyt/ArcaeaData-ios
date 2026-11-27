public enum SongVariants {
    private static let defaultPairs = [
        (519, 53),  // Axium Divergence
        (210, 42),  // Ignotus Afterburn
        (316, 317), // Last | Moment
        (314, 317), // Last | Eternity
        (207, 94),  // overdead.
        (183, 9),   // PRAGMATISM -RESURRECTION-
        (209, 58),  // Red and Blue and Green
        (208, 72),  // Singularity VVVIP
        (424, 115)  // Vicious [ANTi] Heroism
    ]

    public static let defaultMap: [Int: Int] = Dictionary(uniqueKeysWithValues: defaultPairs)

    public static func group(_ songs: [Song], variantToBase: [Int: Int] = defaultMap) -> [Song] {
        var chartsByID: [Int: (song: Song, chart: Chart)] = [:]
        for song in songs {
            for chart in song.charts {
                chartsByID[chart.id] = (song, chart)
            }
        }

        // Keep the Android order for default mappings with the same difficulty.
        let variantIDs = defaultPairs.map { $0.0 }
            + variantToBase.keys.filter { defaultMap[$0] == nil }.sorted()
        var movedIDs = Set<Int>()
        var variantsBySong: [Int: [Chart]] = [:]
        for variantID in variantIDs {
            guard let baseID = variantToBase[variantID],
                  let source = chartsByID[variantID],
                  let target = chartsByID[baseID],
                  source.song.id != target.song.id else { continue }

            let chart = source.chart
            let variant = ChartVariant(title: source.song.title, artist: source.song.artist, pack: source.song.pack)
            variantsBySong[target.song.id, default: []].append(
                Chart(id: chart.id, songId: chart.songId, difficulty: chart.difficulty, level: chart.level,
                      constant: chart.constant, notes: chart.notes, version: chart.version, variant: variant)
            )
            movedIDs.insert(variantID)
        }

        return songs.compactMap { song in
            let charts = song.charts.filter { !movedIDs.contains($0.id) } + (variantsBySong[song.id] ?? [])
            guard !charts.isEmpty else { return nil }
            return Song(id: song.id, title: song.title, artist: song.artist, pack: song.pack,
                        charts: charts.sorted { $0.difficulty.sortOrder < $1.difficulty.sortOrder })
        }
    }
}
