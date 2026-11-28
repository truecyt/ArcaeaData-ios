public struct LocalBest: Sendable {
    public let entries: [RankedScore]
    public let recordedCount: Int
    public let b50: Double
    public let b10: Double
    public let estimatedPtt: Double
    public let estimateText: String

    private init(entries: [RankedScore], recordedCount: Int) {
        self.entries = entries
        self.recordedCount = recordedCount
        let ratings = entries.map(\.rating)
        let sum50 = ratings.reduce(0, +)
        let sum10 = ratings.prefix(10).reduce(0, +)
        b50 = sum50 / 50
        b10 = sum10 / 10
        estimatedPtt = (sum50 + sum10) / 60
        estimateText = entries.isEmpty ? "—" : formatEstimatedPtt(estimatedPtt)
    }

    public static func from(songs: [Song], scores: [Int: LocalScore]) -> LocalBest {
        let ranked = songs.flatMap { song in
            song.charts.compactMap { chart -> RankedScore? in
                guard let record = scores[chart.id], chart.constant.isFinite else { return nil }
                let rating = Potential.playRating(
                    constant: chart.constant,
                    score: Int64(record.value),
                    cleared: record.cleared
                )
                guard rating.isFinite else { return nil }
                return RankedScore(song: song, chart: chart, record: record, rating: rating)
            }
        }.sorted {
            if $0.rating == $1.rating {
                return $0.chart.id < $1.chart.id
            }
            return $0.rating > $1.rating
        }
        return LocalBest(entries: Array(ranked.prefix(50)), recordedCount: ranked.count)
    }
}
